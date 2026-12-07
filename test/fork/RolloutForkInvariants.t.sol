// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC721/extensions/IERC721Enumerable.sol";
import "../../src/core/interfaces/IUserManager.sol";
import "../../src/core/interfaces/lendingPool/ILendingPool.sol";
import "../../src/core/interfaces/lendingPool/ILendingPoolTranche.sol";
import "../../src/core/interfaces/lendingPool/IPendingPool.sol";
import "../../src/core/interfaces/lendingPool/IFixedTermDeposit.sol";
import "../../src/core/lendingPool/UserRequestIds.sol";

interface IRolloutBeacon {
    function implementation() external view returns (address);
}

interface IRolloutPool {
    function firstLossCapital() external view returns (uint256);
    function userOwedAmount() external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
    function lendingPoolInfo() external view returns (LendingPoolInfo memory);
}

interface IRolloutControllerPaused {
    function paused() external view returns (bool);
}

interface IRolloutKsuLocking {
    function ksuToken() external view returns (address);
    function totalSupply() external view returns (uint256);
    function legacyKsuToken() external view returns (address);
    function eligibleRKSUForFees() external view returns (uint256);
    function activeFeeShares() external view returns (uint256);
    function canDistributeFees() external view returns (bool);
}

interface IRolloutKsuPrice {
    function ksuTokenPrice() external view returns (uint256);
}

/**
 * @dev The 2026-11 upgrade batch, rehearsed: state invariants of the fuzz suite (test/fizz, GL-NN) evaluated on an anvil
 * fork after the whole batch ran from the impersonated Safe. Run by `scripts/rollout/rehearseUpgradeBatch.ts`.
 *
 * Skipped unless `FORK=1`. `ROLLOUT_FORK_URL`: the rehearsal anvil. `ROLLOUT_PRE_BLOCK`: the fork's block before the
 * batch. `ROLLOUT_EXPECTATIONS`: the flat JSON (under scripts/rollout/out) the rehearsal writes from the builder's inputs.
 *
 * Strict after the batch: GL-01, GL-02, GL-03 (the migration makes them exact), GL-08 (custody; exact where the builder
 * asked), every implementation slot and beacon equal to the batch's new implementation, the pause state, and on Base
 * the KASU wiring. GL-04 to GL-07 (pool and pending-pool accounting, which the batch must not touch) must hold after
 * the batch wherever they held before it: the live chain is not a fuzz harness, so a pre-existing difference is
 * reported, not blamed on the batch.
 */
contract RolloutForkInvariantsTest is Test {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    string private json;
    string private url;
    uint256 private preBlock;
    address[] private pools;
    address[] private tranches;
    address[] private holderTranches;
    address[] private holderUsers;

    function setUp() public {
        if (!vm.envOr("FORK", false)) {
            vm.skip(true);
            return;
        }
        url = vm.envString("ROLLOUT_FORK_URL");
        preBlock = vm.envUint("ROLLOUT_PRE_BLOCK");
        json = vm.readFile(vm.envString("ROLLOUT_EXPECTATIONS"));
        pools = vm.parseJsonAddressArray(json, ".pools");
        tranches = vm.parseJsonAddressArray(json, ".tranches");
        holderTranches = vm.parseJsonAddressArray(json, ".holderTranches");
        holderUsers = vm.parseJsonAddressArray(json, ".holderUsers");
        require(holderTranches.length == holderUsers.length, "expectations: holder arrays differ");
        vm.createSelectFork(url);
    }

    // ――――――――――――――――――――――― strict after the batch ―――――――――――――――――――――――

    /// GL-01 Σ userActiveShares of the holders == totalSupply; GL-02 the users array is exactly the holders.
    function test_rollout_GL01_GL02_trancheHolders() public {
        for (uint256 i; i < tranches.length; ++i) {
            ILendingPoolTranche tr = ILendingPoolTranche(tranches[i]);
            uint256 sum;
            uint256 count;
            for (uint256 h; h < holderUsers.length; ++h) {
                if (holderTranches[h] != tranches[i]) continue;
                uint256 shares = tr.userActiveShares(holderUsers[h]);
                assertGt(shares, 0, "GL-02 a listed holder has no active shares");
                assertTrue(tr.isTrancheUser(holderUsers[h]), "GL-02 holder not in the tranche users array");
                sum += shares;
                ++count;
            }
            assertEq(sum, IERC20(tranches[i]).totalSupply(), "GL-01 sum of holder shares != tranche totalSupply");
            assertEq(tr.trancheUserCount(), count, "GL-02 users array length != holders");
        }
    }

    /// GL-03 the UserManager records every holder in every tranche it holds, and the count is exact.
    function test_rollout_GL03_activeTrancheCount() public {
        IUserManager um = IUserManager(vm.parseJsonAddress(json, ".userManager"));
        for (uint256 h; h < holderUsers.length; ++h) {
            assertTrue(um.isUserActiveInTranche(holderUsers[h], holderTranches[h]), "GL-03 holder not recorded");
            uint256 real;
            for (uint256 k; k < holderUsers.length; ++k) {
                if (holderUsers[k] == holderUsers[h]) ++real;
            }
            assertEq(um.userActiveTrancheCount(holderUsers[h]), real, "GL-03 active tranche count != real count");
        }
    }

    /// GL-08 FixedTermDeposit custody covers Σ live lock shares per tranche (exactly where the builder asked).
    function test_rollout_GL08_fixedTermCustody() public {
        IFixedTermDeposit ftd = IFixedTermDeposit(vm.parseJsonAddress(json, ".fixedTermDeposit"));
        address[] memory exact = vm.parseJsonUint(json, ".exactCount") == 0
            ? new address[](0)
            : vm.parseJsonAddressArray(json, ".exactTranches");
        for (uint256 i; i < tranches.length; ++i) {
            address pool = IERC4626Like(tranches[i]).asset();
            uint256[] memory ids = ftd.lendingPoolFixedTermDepositIds(pool);
            uint256 locked;
            for (uint256 k; k < ids.length; ++k) {
                UserLendingPoolFixedTermDeposit memory d = ftd.lendingPoolFixedTermDeposit(pool, ids[k]);
                assertTrue(d.user != address(0), "GL-08 listed fixed-term id has no lock");
                if (ftd.configIdTranche(pool, d.fixedTermDepositConfigId) == tranches[i]) locked += d.trancheShares;
            }
            uint256 balance = IERC20(tranches[i]).balanceOf(address(ftd));
            assertGe(balance, locked, "GL-08 FTD custody < sum of lock shares");
            for (uint256 e; e < exact.length; ++e) {
                if (exact[e] == tranches[i]) assertEq(balance, locked, "GL-08 FTD custody != sum of lock shares");
            }
        }
    }

    /// Every proxy and beacon runs exactly the batch's new implementation (the temporary one is gone).
    function test_rollout_implementations() public {
        address[] memory proxies = vm.parseJsonAddressArray(json, ".proxies");
        address[] memory impls = vm.parseJsonAddressArray(json, ".proxyImpls");
        for (uint256 i; i < proxies.length; ++i) {
            address live = address(uint160(uint256(vm.load(proxies[i], IMPLEMENTATION_SLOT))));
            assertEq(live, impls[i], "proxy implementation slot != new implementation");
        }
        address[] memory beacons = vm.parseJsonAddressArray(json, ".beacons");
        address[] memory beaconImpls = vm.parseJsonAddressArray(json, ".beaconImpls");
        for (uint256 i; i < beacons.length; ++i) {
            assertEq(IRolloutBeacon(beacons[i]).implementation(), beaconImpls[i], "beacon != new implementation");
        }
    }

    /// The system ends unpaused; on Base the locking runs on KASU with no rKSU left and the price is the one the price-fix
    /// batch left (read at the build block).
    function test_rollout_endState() public {
        assertFalse(IRolloutControllerPaused(vm.parseJsonAddress(json, ".controller")).paused(), "system still paused");
        if (!vm.parseJsonBool(json, ".full")) return;
        IRolloutKsuLocking locking = IRolloutKsuLocking(vm.parseJsonAddress(json, ".ksuLocking"));
        assertEq(locking.ksuToken(), vm.parseJsonAddress(json, ".kasu"), "KSULocking not on KASU");
        assertEq(locking.totalSupply(), 0, "rKSU left after the token migration");
        // S-lockswitch: every pre-switch lock pays only the old token; nothing derived from it counts
        assertEq(locking.legacyKsuToken(), vm.parseJsonAddress(json, ".oldKsu"), "legacy token != old KSU");
        assertEq(locking.eligibleRKSUForFees(), 0, "fee eligibility carried over the switch");
        assertEq(locking.activeFeeShares(), 0, "fee shares carried over the switch");
        assertFalse(locking.canDistributeFees(), "fees would reach a pre-switch lock");
        assertEq(
            IRolloutKsuPrice(vm.parseJsonAddress(json, ".ksuPrice")).ksuTokenPrice(),
            vm.parseJsonUint(json, ".expectedKsuPrice"),
            "price != the build-time price"
        );
    }

    // ―――――――――――――――――― held before ⇒ holds after ――――――――――――――――――

    /// GL-04 pool supply == FLC + Σ tranche balances; GL-05 pool cash >= supply − owed; GL-06/07 pending-pool escrow.
    function test_rollout_GL04_to_GL07_heldBeforeHoldAfter() public {
        uint256 fork = vm.activeFork();
        vm.createSelectFork(url, preBlock);
        bool[] memory before = _poolInvariants();
        vm.selectFork(fork);
        bool[] memory afterBatch = _poolInvariants();
        for (uint256 i; i < before.length; ++i) {
            if (!before[i]) {
                console.log("held false before the batch (not blamed on it): pool %s, invariant %s", i / 4, 4 + i % 4);
                continue;
            }
            assertTrue(afterBatch[i], "a pool invariant that held before the batch fails after it");
        }
    }

    function _poolInvariants() internal view returns (bool[] memory ok) {
        ok = new bool[](pools.length * 4);
        for (uint256 p; p < pools.length; ++p) {
            IRolloutPool pool = IRolloutPool(pools[p]);
            LendingPoolInfo memory info = pool.lendingPoolInfo();
            uint256 sum = pool.firstLossCapital();
            for (uint256 i; i < info.trancheAddresses.length; ++i) {
                sum += pool.balanceOf(info.trancheAddresses[i]);
            }
            ok[p * 4] = pool.totalSupply() == sum && pool.balanceOf(address(pool)) == pool.firstLossCapital();
            IERC20 asset = IERC20(vm.parseJsonAddress(json, ".underlyingAsset"));
            uint256 owed = pool.userOwedAmount();
            ok[p * 4 + 1] = pool.totalSupply() < owed || asset.balanceOf(address(pool)) >= pool.totalSupply() - owed;
            (ok[p * 4 + 2], ok[p * 4 + 3]) = _pendingEscrow(info, asset);
        }
    }

    function _pendingEscrow(LendingPoolInfo memory info, IERC20 asset) internal view returns (bool gl06, bool gl07) {
        IPendingPool pp = IPendingPool(info.pendingPool);
        uint256 n = IERC721Enumerable(info.pendingPool).totalSupply();
        uint256 dSum;
        uint256[] memory wSum = new uint256[](info.trancheAddresses.length);
        for (uint256 i; i < n; ++i) {
            uint256 id = IERC721Enumerable(info.pendingPool).tokenByIndex(i);
            if (UserRequestIds.isDepositNft(id)) {
                dSum += pp.trancheDepositNftDetails(id).assetAmount;
            } else {
                WithdrawalNftDetails memory w = pp.trancheWithdrawalNftDetails(id);
                for (uint256 k; k < info.trancheAddresses.length; ++k) {
                    if (info.trancheAddresses[k] == w.tranche) wSum[k] += w.sharesAmount;
                }
            }
        }
        gl06 = pp.totalPendingDepositAmount() == dSum && asset.balanceOf(info.pendingPool) >= dSum;
        gl07 = true;
        for (uint256 k; k < info.trancheAddresses.length; ++k) {
            if (IERC20(info.trancheAddresses[k]).balanceOf(info.pendingPool) != wSum[k]) gl07 = false;
        }
    }
}

interface IERC4626Like {
    function asset() external view returns (address);
}
