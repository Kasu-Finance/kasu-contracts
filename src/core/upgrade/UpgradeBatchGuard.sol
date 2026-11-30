// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "../Constants.sol";

/* ========== MINIMAL VIEWS (stable across the old and the new implementations) ========== */

interface IGuardController {
    function paused() external view returns (bool);
    function lendingPoolRegistry() external view returns (address);
    function hasLendingPoolRole(address lendingPool, bytes32 role, address account) external view returns (bool);
}

interface IGuardLendingPoolManager {
    function isLendingPool(address lendingPool) external view returns (bool);
    function kasuController() external view returns (address);
}

interface IGuardClearingCoordinator {
    function nextLendingPoolClearingEpoch(address lendingPool) external view returns (uint256);
    function lendingPoolClearingStatus(address lendingPool, uint256 epoch) external view returns (uint8);
}

interface IGuardSystemVariables {
    function currentEpochNumber() external view returns (uint256);
    function isClearingTime() external view returns (bool);
    function performanceFee() external view returns (uint256);
    function performanceFeeForEpoch(address pool, address tranche, uint256 epoch) external view returns (uint256);
    function feeRates() external view returns (uint256 ecosystemFeeRate, uint256 protocolFeeRate);
    function priceUpdateEpoch() external view returns (uint256);
    function ksuEpochTokenPrice() external view returns (uint256);
}

interface IGuardLendingPool {
    function lendingPoolTranches() external view returns (address[] memory);
    function pendingPool() external view returns (address);
    function totalSupply() external view returns (uint256);
    function userOwedAmount() external view returns (uint256);
}

interface IGuardPendingPool {
    function totalPendingDepositAmount() external view returns (uint256);
}

interface IGuardClaimableAssets {
    function totalClaimableAssets() external view returns (uint256);
}

interface IGuardERC20 {
    function balanceOf(address account) external view returns (uint256);
}

interface IGuardKSULocking {
    function canDistributeFees() external view returns (bool);
    function activeFeeShares() external view returns (uint256);
    function MIN_FEE_LOCK_RKSU() external view returns (uint256);
}

interface IGuardTranche {
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function userActiveShares(address user) external view returns (uint256);
    function isTrancheUser(address user) external view returns (bool);
    function trancheUserCount() external view returns (uint256);
}

interface IGuardUserManager {
    function isUserActiveInTranche(address user, address tranche) external view returns (bool);
}

interface IGuardFixedTermDeposit {
    struct Lock {
        address user;
        uint16 fixedTermDepositConfigId;
        uint32 epochLockNumber;
        uint32 epochUnlockNumber;
        bool withdrawRequested;
        uint256 trancheShares;
    }

    function lendingPoolFixedTermDepositIds(address lendingPool) external view returns (uint256[] memory);
    function lendingPoolFixedTermDeposit(address lendingPool, uint256 id) external view returns (Lock memory);
    function configIdTranche(address lendingPool, uint256 configId) external view returns (address);
}

interface IGuardExternalTVL {
    function totalSupply() external view returns (uint256);
    function externalTVLOfPool(address pool) external view returns (uint256);
}

interface IGuardKsuPrice {
    function ksuTokenPrice() external view returns (uint256);
}

interface IGuardBeacon {
    function implementation() external view returns (address);
}

/**
 * @title Upgrade batch guard.
 * @notice Stateless view checks that an upgrade Safe batch calls as its first and its last step, so the whole
 * MultiSend reverts when a rollout gate does not hold. Holds no funds, no roles and no storage; deployed once per
 * chain, never behind a proxy.
 * @dev Every argument comes from the batch calldata, which the batch builder derives from live state and the signers
 * review. Each failing gate reverts with its own error. The EVM gives a contract no read of another contract's
 * storage, so a transparent proxy's implementation slot is checked through `probes` (a call whose exact result only
 * the new implementation gives); beacons are checked exactly through `implementation()`.
 */
contract UpgradeBatchGuard {
    /* ========== TYPES ========== */

    /// @notice The deployment the batch upgrades. `lendingPools` must be every pool the manager registered.
    struct Deployment {
        address controller;
        address lendingPoolManager;
        address clearingCoordinator;
        address systemVariables;
        address[] lendingPools;
    }

    /// @notice Holders a tranche must have after the active-tranche migration, in the order of the pools and their
    /// tranches.
    struct TrancheHolders {
        address tranche;
        address[] holders;
    }

    /// @notice A beacon and the implementation it must point to.
    struct BeaconImplementation {
        address beacon;
        address implementation;
    }

    /// @notice A call whose outcome (success or revert) and exact return or revert data hash are expected.
    struct Probe {
        address target;
        bytes data;
        bool expectRevert;
        bytes32 resultHash;
    }

    /// @notice A pool role an account must hold after the batch.
    struct RoleCheck {
        address lendingPool;
        bytes32 role;
        address account;
    }

    /// @notice Post-conditions of the batch.
    /// @custom:member userManager UserManager proxy.
    /// @custom:member fixedTermDeposit FixedTermDeposit proxy.
    /// @custom:member externalTVL KasuPoolExternalTVL proxy.
    /// @custom:member ksuPrice KsuPrice proxy; zero skips the price check (Lite deployments).
    /// @custom:member expectedKsuPrice Price the KsuPrice proxy must answer when `ksuPrice` is set.
    /// @custom:member holders Every tranche of every pool, in order, with its holders.
    /// @custom:member exactCustodyTranches Tranches whose FixedTermDeposit balance must equal Σ live lock shares.
    /// @custom:member beacons Beacons and their expected implementations.
    /// @custom:member probes Calls that only the new implementations answer this way.
    /// @custom:member roles Pool roles that must still count after the registry check.
    /// @custom:member expectPaused Pause state the system must end in.
    /// @custom:member underlyingAsset The pools' asset, for the held-claims check.
    /// @custom:member ksuLocking KSULocking proxy whose fee routing is checked; zero skips the check (Lite).
    struct PostConditions {
        address userManager;
        address fixedTermDeposit;
        address externalTVL;
        address ksuPrice;
        uint256 expectedKsuPrice;
        TrancheHolders[] holders;
        address[] exactCustodyTranches;
        BeaconImplementation[] beacons;
        Probe[] probes;
        RoleCheck[] roles;
        bool expectPaused;
        address underlyingAsset;
        address ksuLocking;
    }

    /* ========== ERRORS ========== */

    error EmptyPoolList();
    error NotALendingPool(address lendingPool);
    error DuplicateLendingPool(address lendingPool);
    error PoolMidClearing(address lendingPool, uint256 epoch, uint8 status);
    error ClearingTime(uint256 epoch);
    error PauseStateUnexpected(bool expectedPaused);
    error PerformanceFeeAboveCap(address lendingPool, address tranche, uint256 fee, uint256 cap);
    error ExternalTVLMismatch(uint256 totalSupply, uint256 sumOfPools);
    error RegistryNotSet(address registry, address expected);
    error RegistryNotPointingBack(address controller, address expected);
    error KsuPriceUnexpected(uint256 price, uint256 expected);
    error KsuPriceOutOfRange(uint256 price);
    error KsuEpochPriceUnexpected(uint256 epoch, uint256 snapshotPrice, uint256 expected);
    error TrancheListMismatch(uint256 index, address tranche, address expected);
    error TrancheHolderCountMismatch(address tranche, uint256 count, uint256 expected);
    error TrancheHolderNotRecorded(address tranche, address holder);
    error TrancheHoldersNotSorted(address tranche, address holder);
    error TrancheSharesMismatch(address tranche, uint256 sumOfHolders, uint256 totalSupply);
    error FixedTermCustodyShort(address tranche, uint256 balance, uint256 locked);
    error FixedTermCustodyNotExact(address tranche, uint256 balance, uint256 locked);
    error UnknownCustodyTranche(address tranche);
    error BeaconImplementationMismatch(address beacon, address implementation, address expected);
    error ProbeFailed(uint256 index, address target);
    error LendingPoolRoleMissing(address lendingPool, bytes32 role, address account);
    error EcosystemFeeRateNotZero(uint256 ecosystemFeeRate);
    error OwedAboveSupply(address lendingPool, uint256 userOwedAmount, uint256 totalSupply);
    error LendingPoolCashShort(address lendingPool, uint256 balance, uint256 freeBooked, uint256 held);
    error PendingPoolCashShort(address pendingPool, uint256 balance, uint256 held, uint256 pendingDeposits);
    error FeeRoutingInconsistent(bool canDistributeFees, uint256 activeFeeShares);

    /* ========== CHECKS ========== */

    /**
     * @notice First step of the batch.
     * @dev Gates: every listed pool is registered and none is mid-clearing (the status of its next clearing epoch is
     * `UNINITIALIZED`); not clearing time; the pause state is the expected one (Base: paused before the batch, for the
     * token migration); the global performance fee is at most `MAX_PERFORMANCE_FEE`; the ecosystem fee rate (the share of
     * fees routed to lockers) is 0.
     * @param deployment Deployment the batch upgrades.
     * @param expectPaused Whether the system must be paused.
     */
    function checkBefore(Deployment calldata deployment, bool expectPaused) external view {
        _checkPools(deployment);
        _checkNotClearingTime(deployment.systemVariables);
        _checkPaused(deployment.controller, expectPaused);
        uint256 fee = IGuardSystemVariables(deployment.systemVariables).performanceFee();
        if (fee > MAX_PERFORMANCE_FEE) revert PerformanceFeeAboveCap(address(0), address(0), fee, MAX_PERFORMANCE_FEE);
        _checkEcosystemFeeRate(deployment.systemVariables);
    }

    /**
     * @notice Last step of the batch.
     * @dev Gates: the pool gates of `checkBefore` again; the lending pool registry is set and points back; the fee
     * resolves for every pool and tranche within the cap; the external TVL total is the sum over the pools; every
     * tranche's holders are listed and recorded and add up to its supply (the active-tranche migration is complete);
     * fixed term custody covers the live locks (exactly, where asked); the beacons point to the new implementations and
     * the probes answer as only the new implementations do; the pool roles still count; the price contract answers the
     * expected price inside the usable range, and the current epoch's price snapshot, if taken, is that price (Base);
     * the ecosystem fee rate is 0; every pool's cash backs its books (owed amount at most the supply, asset balance at
     * least the booked free funds plus the claims it holds) and every pending pool's asset balance covers the claims it
     * holds plus the pending deposits; KSULocking's `canDistributeFees()` answers its own rule (Base); the pause state
     * is the expected one.
     * @param deployment Deployment the batch upgrades.
     * @param post Post-conditions.
     */
    function checkAfter(Deployment calldata deployment, PostConditions calldata post) external view {
        _checkPools(deployment);
        _checkNotClearingTime(deployment.systemVariables);
        _checkRegistry(deployment);
        _checkPerformanceFees(deployment);
        _checkExternalTVL(deployment, post.externalTVL);
        _checkHolders(deployment, post);
        _checkCustody(deployment, post);
        _checkBeacons(post.beacons);
        _checkProbes(post.probes);
        _checkRoles(deployment.controller, post.roles);
        if (post.ksuPrice != address(0)) _checkKsuPrice(deployment.systemVariables, post);
        _checkEcosystemFeeRate(deployment.systemVariables);
        _checkCash(deployment, post.underlyingAsset);
        if (post.ksuLocking != address(0)) _checkFeeRouting(post.ksuLocking);
        _checkPaused(deployment.controller, post.expectPaused);
    }

    /* ========== GATES ========== */

    function _checkPools(Deployment calldata deployment) private view {
        uint256 count = deployment.lendingPools.length;
        if (count == 0) revert EmptyPoolList();
        IGuardLendingPoolManager manager = IGuardLendingPoolManager(deployment.lendingPoolManager);
        IGuardClearingCoordinator coordinator = IGuardClearingCoordinator(deployment.clearingCoordinator);
        for (uint256 i; i < count; ++i) {
            address pool = deployment.lendingPools[i];
            for (uint256 j; j < i; ++j) {
                if (deployment.lendingPools[j] == pool) revert DuplicateLendingPool(pool);
            }
            if (!manager.isLendingPool(pool)) revert NotALendingPool(pool);
            uint256 epoch = coordinator.nextLendingPoolClearingEpoch(pool);
            uint8 status = coordinator.lendingPoolClearingStatus(pool, epoch);
            // 0 = ClearingStatus.UNINITIALIZED: the pool's next clearing has not started. A pool whose next clearing
            // epoch is behind the current epoch passes: such a clearing runs late, and a late clearing applies interest
            // and the fixed-term step only (ClearingCoordinator: no priorities, no acceptance), so it reads no loyalty
            // level.
            if (status != 0) revert PoolMidClearing(pool, epoch, status);
        }
    }

    function _checkNotClearingTime(address systemVariables) private view {
        IGuardSystemVariables sv = IGuardSystemVariables(systemVariables);
        if (sv.isClearingTime()) revert ClearingTime(sv.currentEpochNumber());
    }

    function _checkPaused(address controller, bool expectPaused) private view {
        if (IGuardController(controller).paused() != expectPaused) revert PauseStateUnexpected(expectPaused);
    }

    function _checkRegistry(Deployment calldata deployment) private view {
        address registry = IGuardController(deployment.controller).lendingPoolRegistry();
        if (registry != deployment.lendingPoolManager) revert RegistryNotSet(registry, deployment.lendingPoolManager);
        address controller = IGuardLendingPoolManager(registry).kasuController();
        if (controller != deployment.controller) revert RegistryNotPointingBack(controller, deployment.controller);
    }

    function _checkPerformanceFees(Deployment calldata deployment) private view {
        IGuardSystemVariables sv = IGuardSystemVariables(deployment.systemVariables);
        uint256 fee = sv.performanceFee();
        if (fee > MAX_PERFORMANCE_FEE) revert PerformanceFeeAboveCap(address(0), address(0), fee, MAX_PERFORMANCE_FEE);
        uint256 epoch = sv.currentEpochNumber();
        for (uint256 i; i < deployment.lendingPools.length; ++i) {
            address pool = deployment.lendingPools[i];
            address[] memory tranches = IGuardLendingPool(pool).lendingPoolTranches();
            for (uint256 j; j < tranches.length; ++j) {
                fee = sv.performanceFeeForEpoch(pool, tranches[j], epoch);
                if (fee > MAX_PERFORMANCE_FEE) {
                    revert PerformanceFeeAboveCap(pool, tranches[j], fee, MAX_PERFORMANCE_FEE);
                }
            }
        }
    }

    function _checkExternalTVL(Deployment calldata deployment, address externalTVL) private view {
        IGuardExternalTVL tvl = IGuardExternalTVL(externalTVL);
        uint256 sum;
        for (uint256 i; i < deployment.lendingPools.length; ++i) {
            sum += tvl.externalTVLOfPool(deployment.lendingPools[i]);
        }
        uint256 totalSupply = tvl.totalSupply();
        if (totalSupply != sum) revert ExternalTVLMismatch(totalSupply, sum);
    }

    function _checkHolders(Deployment calldata deployment, PostConditions calldata post) private view {
        IGuardUserManager userManager = IGuardUserManager(post.userManager);
        uint256 k;
        for (uint256 i; i < deployment.lendingPools.length; ++i) {
            address[] memory tranches = IGuardLendingPool(deployment.lendingPools[i]).lendingPoolTranches();
            for (uint256 j; j < tranches.length; ++j) {
                if (k >= post.holders.length) revert TrancheListMismatch(k, address(0), tranches[j]);
                TrancheHolders calldata entry = post.holders[k];
                if (entry.tranche != tranches[j]) revert TrancheListMismatch(k, entry.tranche, tranches[j]);
                _checkTrancheHolders(userManager, entry);
                ++k;
            }
        }
        if (k != post.holders.length) revert TrancheListMismatch(k, post.holders[k].tranche, address(0));
    }

    function _checkTrancheHolders(IGuardUserManager userManager, TrancheHolders calldata entry) private view {
        IGuardTranche tranche = IGuardTranche(entry.tranche);
        uint256 count = tranche.trancheUserCount();
        if (count != entry.holders.length) {
            revert TrancheHolderCountMismatch(entry.tranche, count, entry.holders.length);
        }
        uint256 sum;
        for (uint256 h; h < entry.holders.length; ++h) {
            address holder = entry.holders[h];
            // strictly ascending: no holder counted twice
            if (h > 0 && holder <= entry.holders[h - 1]) revert TrancheHoldersNotSorted(entry.tranche, holder);
            uint256 shares = tranche.userActiveShares(holder);
            if (
                shares == 0 || !tranche.isTrancheUser(holder)
                    || !userManager.isUserActiveInTranche(holder, entry.tranche)
            ) {
                revert TrancheHolderNotRecorded(entry.tranche, holder);
            }
            sum += shares;
        }
        uint256 totalSupply = tranche.totalSupply();
        if (sum != totalSupply) revert TrancheSharesMismatch(entry.tranche, sum, totalSupply);
    }

    function _checkCustody(Deployment calldata deployment, PostConditions calldata post) private view {
        IGuardFixedTermDeposit ftd = IGuardFixedTermDeposit(post.fixedTermDeposit);
        uint256 exactFound;
        for (uint256 i; i < deployment.lendingPools.length; ++i) {
            address pool = deployment.lendingPools[i];
            address[] memory tranches = IGuardLendingPool(pool).lendingPoolTranches();
            uint256[] memory locked = new uint256[](tranches.length);
            uint256[] memory ids = ftd.lendingPoolFixedTermDepositIds(pool);
            for (uint256 l; l < ids.length; ++l) {
                IGuardFixedTermDeposit.Lock memory lock = ftd.lendingPoolFixedTermDeposit(pool, ids[l]);
                address lockTranche = ftd.configIdTranche(pool, lock.fixedTermDepositConfigId);
                for (uint256 j; j < tranches.length; ++j) {
                    if (tranches[j] == lockTranche) {
                        locked[j] += lock.trancheShares;
                        break;
                    }
                }
            }
            for (uint256 j; j < tranches.length; ++j) {
                uint256 balance = IGuardTranche(tranches[j]).balanceOf(address(ftd));
                if (balance < locked[j]) revert FixedTermCustodyShort(tranches[j], balance, locked[j]);
                if (_contains(post.exactCustodyTranches, tranches[j])) {
                    ++exactFound;
                    if (balance != locked[j]) revert FixedTermCustodyNotExact(tranches[j], balance, locked[j]);
                }
            }
        }
        // every tranche asked to be exact must belong to a listed pool (no silently skipped entry)
        if (exactFound != post.exactCustodyTranches.length) {
            for (uint256 e; e < post.exactCustodyTranches.length; ++e) {
                if (!_isPoolTranche(deployment, post.exactCustodyTranches[e])) {
                    revert UnknownCustodyTranche(post.exactCustodyTranches[e]);
                }
            }
            revert UnknownCustodyTranche(address(0));
        }
    }

    function _checkBeacons(BeaconImplementation[] calldata beacons) private view {
        for (uint256 i; i < beacons.length; ++i) {
            address implementation = IGuardBeacon(beacons[i].beacon).implementation();
            if (implementation != beacons[i].implementation) {
                revert BeaconImplementationMismatch(beacons[i].beacon, implementation, beacons[i].implementation);
            }
        }
    }

    function _checkProbes(Probe[] calldata probes) private view {
        for (uint256 i; i < probes.length; ++i) {
            Probe calldata probe = probes[i];
            (bool success, bytes memory result) = probe.target.staticcall(probe.data);
            if (success == probe.expectRevert || keccak256(result) != probe.resultHash) {
                revert ProbeFailed(i, probe.target);
            }
        }
    }

    function _checkRoles(address controller, RoleCheck[] calldata roles) private view {
        for (uint256 i; i < roles.length; ++i) {
            RoleCheck calldata r = roles[i];
            if (!IGuardController(controller).hasLendingPoolRole(r.lendingPool, r.role, r.account)) {
                revert LendingPoolRoleMissing(r.lendingPool, r.role, r.account);
            }
        }
    }

    /// @dev D-1: the snapshot (`ksuEpochTokenPrice`) prices every loyalty level of its epoch and cannot be retaken
    /// within the epoch. If this epoch's snapshot was taken (`priceUpdateEpoch == currentEpochNumber`) it must be the
    /// expected price; a snapshot not taken yet will come from the price contract, which answers the expected price.
    function _checkKsuPrice(address systemVariables, PostConditions calldata post) private view {
        uint256 price = IGuardKsuPrice(post.ksuPrice).ksuTokenPrice();
        if (price != post.expectedKsuPrice) revert KsuPriceUnexpected(price, post.expectedKsuPrice);
        if (price < KSU_PRICE_MIN || price > KSU_PRICE_MAX) revert KsuPriceOutOfRange(price);
        IGuardSystemVariables sv = IGuardSystemVariables(systemVariables);
        uint256 epoch = sv.currentEpochNumber();
        if (sv.priceUpdateEpoch() == epoch) {
            uint256 snapshot = sv.ksuEpochTokenPrice();
            if (snapshot != post.expectedKsuPrice) {
                revert KsuEpochPriceUnexpected(epoch, snapshot, post.expectedKsuPrice);
            }
        }
    }

    /// @dev Fee sharing to lockers stays off through the batch: with a rate of 0 no fee reaches KSULocking.
    function _checkEcosystemFeeRate(address systemVariables) private view {
        (uint256 ecosystemFeeRate,) = IGuardSystemVariables(systemVariables).feeRates();
        if (ecosystemFeeRate != 0) revert EcosystemFeeRateNotZero(ecosystemFeeRate);
    }

    /// @dev REFIX-1 invariants. Lending pool: the owed amount is at most the pool token supply (booked free funds never
    /// negative), and the asset balance covers the booked free funds plus the claims held for lenders (exact unless
    /// someone donated). Pending pool: the asset balance covers the claims it holds plus every pending deposit.
    function _checkCash(Deployment calldata deployment, address asset) private view {
        IGuardERC20 token = IGuardERC20(asset);
        for (uint256 i; i < deployment.lendingPools.length; ++i) {
            address pool = deployment.lendingPools[i];
            uint256 supply = IGuardLendingPool(pool).totalSupply();
            uint256 owed = IGuardLendingPool(pool).userOwedAmount();
            if (owed > supply) revert OwedAboveSupply(pool, owed, supply);
            uint256 held = IGuardClaimableAssets(pool).totalClaimableAssets();
            uint256 balance = token.balanceOf(pool);
            if (balance < supply - owed + held) revert LendingPoolCashShort(pool, balance, supply - owed, held);

            address pendingPool = IGuardLendingPool(pool).pendingPool();
            held = IGuardClaimableAssets(pendingPool).totalClaimableAssets();
            uint256 pending = IGuardPendingPool(pendingPool).totalPendingDepositAmount();
            balance = token.balanceOf(pendingPool);
            if (balance < held + pending) revert PendingPoolCashShort(pendingPool, balance, held, pending);
        }
    }

    /// @dev FeeManager routes the ecosystem fee on `canDistributeFees()`; KSULocking must answer it by its own rule
    /// (active fee shares at least `MIN_FEE_LOCK_RKSU`). Only the new KSULocking answers at all.
    function _checkFeeRouting(address ksuLocking) private view {
        IGuardKSULocking locking = IGuardKSULocking(ksuLocking);
        bool canDistribute = locking.canDistributeFees();
        uint256 active = locking.activeFeeShares();
        if (canDistribute != (active >= locking.MIN_FEE_LOCK_RKSU())) {
            revert FeeRoutingInconsistent(canDistribute, active);
        }
    }

    /* ========== HELPERS ========== */

    function _contains(address[] calldata list, address item) private pure returns (bool) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == item) return true;
        }
        return false;
    }

    function _isPoolTranche(Deployment calldata deployment, address tranche) private view returns (bool) {
        for (uint256 i; i < deployment.lendingPools.length; ++i) {
            address[] memory tranches = IGuardLendingPool(deployment.lendingPools[i]).lendingPoolTranches();
            for (uint256 j; j < tranches.length; ++j) {
                if (tranches[j] == tranche) return true;
            }
        }
        return false;
    }
}
