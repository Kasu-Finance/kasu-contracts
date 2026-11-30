// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Actor} from "./Actor.sol";
import {Clamp} from "./utils/Clamp.sol";
import {Deployer} from "./utils/Deployer.sol";
import {vm} from "./utils/Hevm.sol";
import {Math} from "./utils/Math.sol";
import {StringUtils} from "./utils/StringUtils.sol";

import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

import {BlocklistUSDC} from "./harness/BlocklistUSDC.sol";
import {LendingPoolTrancheHarness} from "./harness/LendingPoolTrancheHarness.sol";
import {PendingPoolBudgetHarness} from "./harness/PendingPoolBudgetHarness.sol";
import {ManualKsuPrice} from "../shared/ManualKsuPrice.sol";
import {MockERC20Permit} from "../shared/MockERC20Permit.sol";
import {WETH9} from "../shared/MockWeth.sol";

import {KasuController} from "../../src/shared/access/KasuController.sol";
import {IKasuController} from "../../src/shared/interfaces/IKasuController.sol";
import {
    ROLE_SWAPPER,
    ROLE_LENDING_POOL_CREATOR,
    ROLE_POOL_FUNDS_MANAGER,
    ROLE_POOL_MANAGER,
    ROLE_POOL_CLEARING_MANAGER,
    ROLE_PROTOCOL_FEE_CLAIMER
} from "../../src/shared/access/Roles.sol";
import {SystemVariables, SystemVariablesSetup} from "../../src/core/SystemVariables.sol";
import {ISystemVariables} from "../../src/core/interfaces/ISystemVariables.sol";
import {IKsuPrice} from "../../src/core/interfaces/IKsuPrice.sol";
import {KSULocking} from "../../src/locking/KSULocking.sol";
import {IKSULocking, UserLock} from "../../src/locking/interfaces/IKSULocking.sol";
import {UserLoyaltyRewards} from "../../src/core/UserLoyaltyRewards.sol";
import {IUserLoyaltyRewards, LoyaltyEpochRewardRateInput} from "../../src/core/interfaces/IUserLoyaltyRewards.sol";
import {UserManager} from "../../src/core/UserManager.sol";
import {IUserManager, ActiveTrancheMigrationPool} from "../../src/core/interfaces/IUserManager.sol";
import {FixedTermDeposit} from "../../src/core/lendingPool/FixedTermDeposit.sol";
import {
    IFixedTermDeposit,
    UserLendingPoolFixedTermDeposit,
    FixedTermDepositConfig
} from "../../src/core/interfaces/lendingPool/IFixedTermDeposit.sol";
import {Swapper} from "../../src/core/Swapper.sol";
import {ISwapper} from "../../src/core/interfaces/ISwapper.sol";
import {IWETH9} from "../../vendor/weth/IWETH9.sol";
import {LendingPoolManager} from "../../src/core/lendingPool/LendingPoolManager.sol";
import {ILendingPoolManager} from "../../src/core/interfaces/lendingPool/ILendingPoolManager.sol";
import {FeeManager} from "../../src/core/FeeManager.sol";
import {IFeeManager} from "../../src/core/interfaces/IFeeManager.sol";
import {KasuAllowList} from "../../src/core/KasuAllowList.sol";
import {IKasuAllowList} from "../../src/core/interfaces/IKasuAllowList.sol";
import {AcceptedRequestsCalculation} from "../../src/core/clearing/AcceptedRequestsCalculation.sol";
import {IAcceptedRequestsCalculation} from "../../src/core/interfaces/clearing/IAcceptedRequestsCalculation.sol";
import {ClearingCoordinator} from "../../src/core/clearing/ClearingCoordinator.sol";
import {IClearingCoordinator, ClearingStatus} from "../../src/core/interfaces/clearing/IClearingCoordinator.sol";
import {PendingPool} from "../../src/core/lendingPool/PendingPool.sol";
import {
    IPendingPool,
    DepositNftDetails,
    WithdrawalNftDetails
} from "../../src/core/interfaces/lendingPool/IPendingPool.sol";
import {LendingPool} from "../../src/core/lendingPool/LendingPool.sol";
import {LendingPoolFactory} from "../../src/core/lendingPool/LendingPoolFactory.sol";
import {
    ILendingPoolFactory,
    CreatePoolConfig,
    CreateTrancheConfig,
    LendingPoolDeployment
} from "../../src/core/interfaces/lendingPool/ILendingPoolFactory.sol";
import {UserRequestIds} from "../../src/core/lendingPool/UserRequestIds.sol";

/// @notice Deploys the full Base (non-Lite) Kasu stack exactly as test/unit/_utils/LendingPoolTestUtils.sol
///         does, with one 3-tranche pool (junior, mezzanine, senior) and two fixed-term configs.
///         The fuzz contract itself holds every admin and pool-operator role; lenders are Actor contracts.
abstract contract Base is StringUtils, Clamp, Deployer, Math {
    // ―――――――――――――――――――――――――― Constants ――――――――――――――――――――――――――

    string[] internal ACTOR_LABELS = ["Alice", "Bob", "Carol", "Dave"];
    uint256 internal constant N_TRANCHES = 3;
    uint256 internal constant EPOCH = 7 days;
    uint256 internal constant CLEARING_PERIOD = 1 days;
    uint256 internal constant MIN_DEPOSIT = 10 * 1e6;
    uint256 internal constant MAX_DEPOSIT = 1_000_000 * 1e6;
    uint256 internal constant FT_RATE_UP = 3_000_000_000_000_000; // 0.30 %/epoch on mezzanine (base 0.20 %)
    uint256 internal constant FT_RATE_DOWN = 1_000_000_000_000_000; // 0.10 %/epoch on senior (base 0.15 %)
    address internal constant BORROWER = address(0xB0BB0);
    address internal constant PROXY_OWNER = address(0xAD1);
    address internal constant FEE_RECEIVER = address(0xFEE);
    address internal constant CLAIM_SINK = address(0xC1A1); // a recipient a lender names for held payouts

    // ―――――――――――――――――――――――――― Ghosts ――――――――――――――――――――――――――

    struct Ghosts {
        // lifecycle
        bool stopped;
        bool reinitCalled; // an open (re)initializer or migration entry point succeeded for a non-admin caller
        uint256 lockCountAtStop;
        // clearing bookkeeping
        uint256 lastNormalEndedEpoch; // last epoch whose clearing ran steps 2-4 and ENDED
        bool anyNormalEnded;
        int256 cumFeesBookedSigned; // fees booked during clearing (base + fixed-rate diff, signed)
        int256 cumUserInterest; // user interest booked during clearing
        uint256 maxPerfFee; // highest performance fee seen
        uint256 clearingCalls;
        // step-4 withdrawal budget
        uint256 step4Epoch;
        bool step4Measuring;
        uint256 step4PaidBefore;
        uint256 step4Budget;
        uint256 maxStep4Overpay;
        // step-4 deposit budget (F3: accepted deposits must equal the step-3 result exactly)
        uint256 step4DepositsAccepted;
        uint256 step4DepositMismatches;
        // stopped-pool fixed interest
        uint256 owedAfterStop; // max userOwedAmount + feesOwedAmount observed after stop
        // fixed-term premium for the lock epoch
        uint256 premiumInLockEpochCount;
        // liveness
        uint256 clearingBlockedByRecipient;
        uint256 clearingDrawReverted;
        uint256 clearingPanics;
        bytes4 lastClearingRevert;
        uint256 clearingOtherReverts;
        uint256 clearingLossMintBlocked;
        uint256 fullExitPanics;
        // KSU fee distribution
        uint256 jitCaptureCount;
        // D-2 (S-final): automatic fixed-term locks judge the request-time minimum
        uint256 ftLockBelowRequestMin; // GL-39: a lock created by clearing worth less than every request-time minimum of its lender
        uint256 ftNoLockDespiteMin; // GL-39: shares worth the request-time minimum stayed free, no lock
        uint256 ecoFeeDespiteZeroRate; // GL-40: ecosystem share reached KSULocking while the ecosystem rate was 0
        uint256 ftMinChangedLocks; // coverage: locks made while the live minimum differed from the request-time one
        uint256 ftMinChanges; // coverage: minimum changes while a fixed-term request is pending
        uint256 feeToInactiveShares; // GL-37: fees routed or credited without active fee shares at the emission
        uint256 loyaltyRKSUViolations; // GL-38: a level from rKSU not held at the window opening, or a wrong history
        // loss tokens
        uint256 lossTokenMismatch;
        // waterfall
        uint256 waterfallViolations;
        // lock creation
        uint256 zeroShareLocks;
        uint256 locksAfterStop;
        // share price
        uint256 priceDrops;
        // performance fee per (tranche, epoch) (GL-36; measured only where `logsEnabled`, i.e. under Foundry)
        bool logsEnabled;
        uint256 feeChecksRun;
        uint256 feeSnapshotMismatches;
    }

    Ghosts internal ghosts;

    // per-actor lender accounting
    mapping(address => uint256) internal ghostSent; // assets sent into deposit requests
    mapping(address => uint256) internal ghostRefunded; // assets returned by the PendingPool
    mapping(address => int256) internal ghostInterest; // interest credited during clearing (signed)
    mapping(address => uint256) internal ghostRedemptions; // count of redemptions (rounding slack)

    // D-2 ghosts: per lender, the lowest request-time minimum of the fixed-term requests since the lender last had no
    // pending deposit (stored +1, 0 = none), and the sole pending fixed-term request (if it is the only deposit NFT)
    struct FtReq {
        bool sole; // exactly one pending deposit NFT, a fixed-term one
        uint256 nftId;
        uint256 minAtRequest;
        address tranche;
        uint256 cfg;
    }
    mapping(address => FtReq) internal ftReq;
    mapping(address => uint256) internal ftReqMinLowPlus1;
    mapping(address => uint256) internal rKsuSince; // timestamp the actor's rKSU last became non-zero
    // GL-38: the actor's rKSU balance after every lock / unlock, kept independently of the contract's history
    mapping(address => uint256[]) internal ghostRksuTimes;
    mapping(address => uint256[]) internal ghostRksuBalances;
    // held payouts (F2) the actor claimed to an address that is not an actor
    mapping(address => uint256) internal ghostLpClaimedAway;
    mapping(address => uint256) internal ghostPpClaimedAway;
    // per-call step-4 measurement (kept in storage to stay within the legacy-codegen stack limit)
    uint256 internal mLpPaidBefore;
    uint256 internal mPendingBefore;
    uint256 internal mPpPaidBefore;

    // loss snapshots: tranche => lossId => actor => active shares at registration
    mapping(address => mapping(uint256 => mapping(address => uint256))) internal lossSnap;
    mapping(address => uint256[]) internal trackedLosses;

    // ―――――――――――――――――――――――――― Actors ――――――――――――――――――――――――――

    address[] internal actors;
    address internal actor;
    address internal admin;
    uint256 internal t0; // epoch 0 start

    modifier asActor() virtual {
        vm.startPrank(actor);
        _;
        vm.stopPrank();
    }

    modifier asAdmin() virtual {
        _;
    }

    // ―――――――――――――――――――――――― Contracts ―――――――――――――――――――――――――

    BlocklistUSDC internal usdc;
    MockERC20Permit internal ksu;
    KasuController internal controller;
    ManualKsuPrice internal ksuPrice;
    SystemVariables internal sv;
    KSULocking internal ksuLocking;
    UserLoyaltyRewards internal ulr;
    UserManager internal um;
    FixedTermDeposit internal ftd;
    LendingPoolManager internal lpm;
    FeeManager internal feeManager;
    KasuAllowList internal allowList;
    ClearingCoordinator internal cc;
    LendingPoolFactory internal factory;

    LendingPool internal pool;
    PendingPoolBudgetHarness internal pp;
    address[] internal tranches;
    uint256 internal ftConfigUp; // mezzanine, premium
    uint256 internal ftConfigDown; // senior, negative premium

    // ―――――――――――――――――――――――――― Setup ―――――――――――――――――――――――――――

    function _proxy(address impl) private returns (address) {
        return address(new TransparentUpgradeableProxy(impl, PROXY_OWNER, ""));
    }

    function setup() internal {
        admin = address(this);
        t0 = block.timestamp;

        usdc = new BlocklistUSDC();
        ksu = new MockERC20Permit("KSU", "KSU", 18);

        controller = KasuController(_proxy(address(new KasuController())));
        ksuPrice = ManualKsuPrice(_proxy(address(new ManualKsuPrice())));
        ksuPrice.setKsuTokenPrice(2e18);

        // system variables (same values as LendingPoolTestUtils._deploySystemVariables)
        sv = SystemVariables(_proxy(address(new SystemVariables(IKsuPrice(address(ksuPrice)), controller))));
        {
            SystemVariablesSetup memory s;
            s.initialEpochStartTimestamp = block.timestamp;
            s.clearingPeriodLength = CLEARING_PERIOD;
            s.performanceFee = 10_00;
            s.loyaltyThresholds = new uint256[](2);
            s.loyaltyThresholds[0] = 1_00;
            s.loyaltyThresholds[1] = 3_00;
            s.ecosystemFeeRate = 50_00;
            s.protocolFeeRate = 50_00;
            s.protocolFeeReceiver = FEE_RECEIVER;
            sv.initialize(s);
        }

        ksuLocking = KSULocking(_proxy(address(new KSULocking(controller))));

        ulr = UserLoyaltyRewards(_proxy(address(new UserLoyaltyRewards(IKsuPrice(address(ksuPrice)), ksu, controller))));
        um = UserManager(
            _proxy(
                address(
                    new UserManager(
                        ISystemVariables(address(sv)),
                        IKSULocking(address(ksuLocking)),
                        IUserLoyaltyRewards(address(ulr))
                    )
                )
            )
        );
        ulr.initialize(address(um), true);

        ftd = FixedTermDeposit(_proxy(address(new FixedTermDeposit(ISystemVariables(address(sv))))));

        Swapper swapper = new Swapper(controller);
        WETH9 weth = new WETH9();
        lpm = LendingPoolManager(
            payable(_proxy(
                    address(
                        new LendingPoolManager(
                            IFixedTermDeposit(address(ftd)),
                            address(usdc),
                            controller,
                            IWETH9(address(weth)),
                            ISwapper(address(swapper))
                        )
                    )
                ))
        );
        um.initialize(address(lpm));

        feeManager = FeeManager(
            _proxy(
                address(
                    new FeeManager(
                        address(usdc),
                        ISystemVariables(address(sv)),
                        controller,
                        IKSULocking(address(ksuLocking)),
                        ILendingPoolManager(address(lpm))
                    )
                )
            )
        );

        allowList = KasuAllowList(_proxy(address(new KasuAllowList(controller))));
        allowList.initialize(address(lpm), address(0xC0FFEE));

        IAcceptedRequestsCalculation arc =
            IAcceptedRequestsCalculation(_proxy(address(new AcceptedRequestsCalculation())));

        cc = ClearingCoordinator(
            _proxy(
                address(
                    new ClearingCoordinator(
                        ISystemVariables(address(sv)),
                        IUserManager(address(um)),
                        IFixedTermDeposit(address(ftd)),
                        ILendingPoolManager(address(lpm))
                    )
                )
            )
        );
        ftd.initialize(ILendingPoolManager(address(lpm)), IClearingCoordinator(address(cc)));

        UpgradeableBeacon ppBeacon = new UpgradeableBeacon(
            address(
                new PendingPoolBudgetHarness(
                    ISystemVariables(address(sv)),
                    address(usdc),
                    ILendingPoolManager(address(lpm)),
                    IUserManager(address(um)),
                    IClearingCoordinator(address(cc)),
                    arc,
                    IFixedTermDeposit(address(ftd))
                )
            ),
            PROXY_OWNER
        );
        UpgradeableBeacon lpBeacon = new UpgradeableBeacon(
            address(
                new LendingPool(
                    ISystemVariables(address(sv)),
                    address(lpm),
                    IClearingCoordinator(address(cc)),
                    IFeeManager(address(feeManager)),
                    IFixedTermDeposit(address(ftd)),
                    address(usdc)
                )
            ),
            PROXY_OWNER
        );
        UpgradeableBeacon trBeacon = new UpgradeableBeacon(
            address(
                new LendingPoolTrancheHarness(
                    IUserManager(address(um)), address(ftd), ILendingPoolManager(address(lpm)), address(usdc)
                )
            ),
            PROXY_OWNER
        );
        factory = LendingPoolFactory(
            _proxy(
                address(
                    new LendingPoolFactory(
                        address(ppBeacon),
                        address(lpBeacon),
                        address(trBeacon),
                        controller,
                        address(lpm),
                        ISystemVariables(address(sv))
                    )
                )
            )
        );

        controller.initialize(admin, address(factory), address(lpm));
        lpm.initialize(
            factory, IKasuAllowList(address(allowList)), IUserManager(address(um)), IClearingCoordinator(address(cc))
        );
        controller.grantRole(ROLE_SWAPPER, address(lpm));
        controller.grantRole(ROLE_PROTOCOL_FEE_CLAIMER, admin);

        // KSU locking (same lock periods as LockingTestUtils)
        ksuLocking.initialize(ksu, usdc);
        ksuLocking.addLockPeriod(30 days, 5_00, 0);
        ksuLocking.addLockPeriod(180 days, 25_00, 10_00);
        ksuLocking.setCanEmitFees(address(feeManager), true);
        ksuLocking.setCanSetFeeRecipient(address(um), true);

        {
            LoyaltyEpochRewardRateInput[] memory r = new LoyaltyEpochRewardRateInput[](2);
            r[0] = LoyaltyEpochRewardRateInput(1, 38329912069265);
            r[1] = LoyaltyEpochRewardRateInput(2, 19164956034632);
            ulr.setRewardRatesPerLoyaltyLevel(r);
        }

        // pool (same as LendingPoolTestUtils._createDefaultLendingPool)
        controller.grantRole(ROLE_LENDING_POOL_CREATOR, admin);
        {
            CreateTrancheConfig[] memory t = new CreateTrancheConfig[](3);
            t[0] = CreateTrancheConfig(10_00, 2500000000000000, MIN_DEPOSIT, MAX_DEPOSIT);
            t[1] = CreateTrancheConfig(20_00, 2000000000000000, MIN_DEPOSIT, MAX_DEPOSIT);
            t[2] = CreateTrancheConfig(70_00, 1500000000000000, MIN_DEPOSIT, MAX_DEPOSIT);
            CreatePoolConfig memory c =
                CreatePoolConfig("Fuzz Lending Pool", "FLP", 10_00, 0, t, admin, BORROWER, 600_000 * 1e6);
            LendingPoolDeployment memory d = lpm.createPool(c);
            pool = LendingPool(d.lendingPool);
            pp = PendingPoolBudgetHarness(d.pendingPool);
            tranches = d.tranches;
        }
        controller.grantLendingPoolRole(address(pool), ROLE_POOL_FUNDS_MANAGER, admin);
        controller.grantLendingPoolRole(address(pool), ROLE_POOL_MANAGER, admin);
        controller.grantLendingPoolRole(address(pool), ROLE_POOL_CLEARING_MANAGER, admin);

        // fixed-term configs: a positive premium (mezzanine) and a negative one (senior)
        ftConfigUp = lpm.addLendingPoolTrancheFixedTermDeposit(address(pool), tranches[1], 2, FT_RATE_UP, false);
        ftConfigDown = lpm.addLendingPoolTrancheFixedTermDeposit(address(pool), tranches[2], 2, FT_RATE_DOWN, false);

        // accounting taps on the mock stablecoin
        usdc.setTaps(address(pool), address(pp), address(ksuLocking), address(feeManager));
        for (uint256 i; i < tranches.length; ++i) {
            usdc.setTranche(tranches[i]);
        }

        ghosts.maxPerfFee = sv.performanceFee();

        setupActors();
    }

    function setupActors() internal {
        for (uint256 i; i < ACTOR_LABELS.length; i++) {
            address a = address(new Actor());
            actors.push(a);
            vm.label(a, ACTOR_LABELS[i]);
            allowList.allowUser(a);
            usdc.setTracked(a, true);
        }
        actor = actors[0];
    }

    // ――――――――――――――――――――――――― Helpers ――――――――――――――――――――――――――

    /// @dev GL-38: record the actor's rKSU balance after a lock or unlock.
    function recordRksu(address a) internal {
        ghostRksuTimes[a].push(block.timestamp);
        ghostRksuBalances[a].push(ksuLocking.balanceOf(a));
    }

    /// @dev GL-38: the actor's rKSU balance at the end of `ts`, from the ghost history (actors start with none).
    function ghostRksuAt(address a, uint256 ts) internal view returns (uint256) {
        uint256[] storage times = ghostRksuTimes[a];
        for (uint256 i = times.length; i > 0; --i) {
            if (times[i - 1] <= ts) return ghostRksuBalances[a][i - 1];
        }
        return 0;
    }

    function toActor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function toTranche(uint256 seed) internal view returns (address) {
        return tranches[seed % tranches.length];
    }

    function umCount(address user) internal view returns (uint256) {
        return um.userActiveTrancheCount(user);
    }

    function realTrancheCount(address user) internal view returns (uint256 n) {
        for (uint256 i; i < tranches.length; ++i) {
            if (LendingPoolTrancheHarness(tranches[i]).userActiveShares(user) > 0) n++;
        }
    }

    function actorValue(address a) internal view returns (uint256 v) {
        for (uint256 i; i < tranches.length; ++i) {
            v += LendingPoolTrancheHarness(tranches[i]).userActiveAssets(a);
        }
    }

    /// @dev Withdrawal payouts held for the actor by the LendingPool (F2), including those already claimed away.
    function lpHeld(address a) internal view returns (uint256) {
        return pool.claimableAssets(a) + ghostLpClaimedAway[a];
    }

    /// @dev Deposit refunds held for the actor by the PendingPool (F2), including those already claimed away.
    function ppHeld(address a) internal view returns (uint256) {
        return pp.claimableAssets(a) + ghostPpClaimedAway[a];
    }

    /// @dev Everything the LendingPool paid to or holds for lenders.
    function lpPaidOrHeldTotal() internal view returns (uint256 total) {
        total = usdc.lpToLenders();
        for (uint256 i; i < actors.length; ++i) {
            total += lpHeld(actors[i]);
        }
    }

    /// @dev Everything the PendingPool refunded to or holds for lenders.
    function ppPaidOrHeldTotal() internal view returns (uint256 total) {
        total = usdc.ppToLenders();
        for (uint256 i; i < actors.length; ++i) {
            total += ppHeld(actors[i]);
        }
    }

    function actorPendingDeposits(address a) internal view returns (uint256 total) {
        uint256 n = pp.balanceOf(a);
        for (uint256 i; i < n; ++i) {
            uint256 id = pp.tokenOfOwnerByIndex(a, i);
            if (UserRequestIds.isDepositNft(id)) total += pp.trancheDepositNftDetails(id).assetAmount;
        }
    }

    function clearingPending() internal view returns (bool) {
        return cc.isLendingPoolClearingPending(address(pool));
    }

    function warpTo(uint256 ts) internal {
        if (ts > block.timestamp) {
            vm.roll(block.number + (ts - block.timestamp) / 12 + 1);
            vm.warp(ts);
        }
    }

    function revertSelector(bytes memory err) internal pure returns (bytes4 sel) {
        if (err.length >= 4) {
            assembly {
                sel := mload(add(err, 0x20))
            }
        }
    }
}
