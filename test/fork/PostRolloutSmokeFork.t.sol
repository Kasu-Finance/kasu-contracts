// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import "@openzeppelin/contracts/interfaces/IERC4626.sol";
import "../../src/core/interfaces/lendingPool/ILendingPool.sol";
import "../../src/core/interfaces/lendingPool/ILendingPoolManager.sol";
import "../../src/core/interfaces/ISystemVariables.sol";
import "../../src/core/interfaces/IUserManager.sol";
import "../../src/locking/interfaces/IKSULocking.sol";

interface ISmokeController {
    function paused() external view returns (bool);
}

interface ISmokeAllowList {
    function allowUser(address user) external;
}

interface ISmokeClearing {
    function nextLendingPoolClearingEpoch(address lendingPool) external view returns (uint256);
}

interface ISmokeTranche {
    function balanceOf(address) external view returns (uint256);
    function userActiveShares(address) external view returns (uint256);
    function asset() external view returns (address);
}

/**
 * @dev Real-life smoke on a fork AFTER the 2026-11 upgrade batch (and, on Base, after the KASU deployment): the lender
 * and operator paths the batch must leave working. Bounded on purpose; the strict end-state checks are in
 * `RolloutForkInvariants.t.sol`. Every action runs on forge's own copy of the fork (nothing is written to the node).
 *
 * Skipped unless `FORK=1`. Inputs (env): `SMOKE_FORK_URL` (the post-batch anvil); `SMOKE_CONTROLLER`, `SMOKE_LPM`,
 * `SMOKE_ALLOWLIST`, `SMOKE_CLEARING`, `SMOKE_SV`, `SMOKE_USER_MANAGER`, `SMOKE_KASU_SAFE` (ROLE_KASU_ADMIN, allow-lists
 * the test lender), `SMOKE_ASSET` (the pool's underlying token), `SMOKE_POOL` and `SMOKE_CLEARING_SAFE` (a pool and its ROLE_POOL_CLEARING_MANAGER holder),
 * `SMOKE_ASSET_BALANCE_SLOT` (optional: the balance mapping slot of a token `deal` cannot find, e.g. FiatToken v2.2 = 9),
 * Base only: `SMOKE_SHARE_LENDER`, `SMOKE_SHARE_TRANCHE`, `SMOKE_FUNDS_SAFE` (the share-return lender withdraws through
 * a clearing; the pool's ROLE_POOL_FUNDS_MANAGER repays the excess it is paid from),
 * `SMOKE_KASU`, `SMOKE_KSU_LOCKING` (lock and unlock KASU).
 */
contract PostRolloutSmokeForkTest is Test {
    address private controller;
    ILendingPoolManager private lpm;
    address private allowList;
    ISmokeClearing private clearing;
    ISystemVariables private sv;
    address private userManager;
    address private kasuSafe;
    address private pool;
    address private clearingSafe;
    IERC20 private asset;
    address private lender = makeAddr("smokeLender");

    function setUp() public {
        if (!vm.envOr("FORK", false)) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(vm.envString("SMOKE_FORK_URL"));
        controller = vm.envAddress("SMOKE_CONTROLLER");
        lpm = ILendingPoolManager(vm.envAddress("SMOKE_LPM"));
        allowList = vm.envAddress("SMOKE_ALLOWLIST");
        clearing = ISmokeClearing(vm.envAddress("SMOKE_CLEARING"));
        sv = ISystemVariables(vm.envAddress("SMOKE_SV"));
        userManager = vm.envAddress("SMOKE_USER_MANAGER");
        kasuSafe = vm.envAddress("SMOKE_KASU_SAFE");
        pool = vm.envAddress("SMOKE_POOL");
        clearingSafe = vm.envAddress("SMOKE_CLEARING_SAFE");
        asset = IERC20(vm.envAddress("SMOKE_ASSET"));
    }

    // ---------------------------------------------------------------- helpers

    function _fund(address to, uint256 amount) private {
        uint256 slot = vm.envOr("SMOKE_ASSET_BALANCE_SLOT", type(uint256).max);
        if (slot == type(uint256).max) {
            deal(address(asset), to, asset.balanceOf(to) + amount);
        } else {
            vm.store(address(asset), keccak256(abi.encode(to, slot)), bytes32(asset.balanceOf(to) + amount));
        }
        assertGe(asset.balanceOf(to), amount, "funding failed");
    }

    function _warp(uint256 ts) private {
        vm.warp(ts);
        vm.roll(block.number + 1);
    }

    /// The first tranche open to a deposit, and an amount within its limits.
    function _depositTarget() private view returns (address tranche, uint256 amount) {
        PoolConfiguration memory cfg = ILendingPool(pool).poolConfiguration();
        address[] memory tranches = ILendingPool(pool).lendingPoolInfo().trancheAddresses;
        for (uint256 i; i < tranches.length; ++i) {
            TrancheConfig memory t = cfg.tranches[i];
            if (t.maxDepositAmount == 0) continue;
            amount = t.minDepositAmount > 1_000 * 10 ** _decimals() ? t.minDepositAmount : 1_000 * 10 ** _decimals();
            if (amount > t.maxDepositAmount) amount = t.maxDepositAmount;
            return (tranches[i], amount);
        }
        revert("no tranche open to deposits");
    }

    function _decimals() private view returns (uint256) {
        (bool ok, bytes memory ret) = address(asset).staticcall(abi.encodeWithSignature("decimals()"));
        require(ok, "decimals");
        return abi.decode(ret, (uint8));
    }

    function _requestDeposit(address tranche, uint256 amount) private returns (uint256 dNft) {
        vm.prank(kasuSafe);
        ISmokeAllowList(allowList).allowUser(lender);
        _fund(lender, amount);
        vm.startPrank(lender);
        asset.approve(address(lpm), amount);
        dNft = lpm.requestDeposit(pool, tranche, amount, "", 0, "");
        vm.stopPrank();
    }

    /// One full clearing of `pool` by its clearing manager, as kasu-clearing runs it (100% junior override).
    function _clear(uint256 drawAmount) private returns (bool ok, bytes memory ret, uint256 target) {
        if (clearing.nextLendingPoolClearingEpoch(pool) > sv.currentEpochNumber()) {
            _warp(sv.nextEpochStartTimestamp() + 1 hours);
        }
        if (!sv.isClearingTime()) _warp(sv.nextEpochStartTimestamp() - sv.clearingPeriodLength() + 1 hours);
        IUserManager(userManager).batchCalculateUserLoyaltyLevels(10_000);
        uint256 n = ILendingPool(pool).lendingPoolInfo().trancheAddresses.length;
        uint256[] memory ratios = new uint256[](n);
        ratios[0] = 10_000;
        target = clearing.nextLendingPoolClearingEpoch(pool);
        vm.prank(clearingSafe);
        (ok, ret) = address(lpm)
            .call(
                abi.encodeCall(
                    ILendingPoolManager.doClearing,
                    (
                        pool,
                        target,
                        type(uint256).max,
                        type(uint256).max,
                        type(uint256).max,
                        ClearingConfiguration(drawAmount, ratios, 0, 0),
                        true
                    )
                )
            );
    }

    // ---------------------------------------------------------------- tests

    function test_smoke_systemRunning() public {
        assertFalse(ISmokeController(controller).paused(), "the batch leaves the system running");
    }

    function test_smoke_depositRequestAndCancel() public {
        (address tranche, uint256 amount) = _depositTarget();
        uint256 dNft = _requestDeposit(tranche, amount);
        address pendingPool = ILendingPool(pool).pendingPool();
        assertEq(IERC721(pendingPool).ownerOf(dNft), lender, "dNFT minted to the lender");
        assertEq(asset.balanceOf(lender), 0, "deposit pulled");
        vm.prank(lender);
        lpm.cancelDepositRequest(pool, dNft);
        assertEq(asset.balanceOf(lender), amount, "cancel refunds in full");
        vm.expectRevert();
        IERC721(pendingPool).ownerOf(dNft);
    }

    function test_smoke_claimAssetsWithNothingHeldReverts() public {
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolManager.NoAssetsToClaim.selector, pool, lender));
        vm.prank(lender);
        lpm.claimAssets(pool);
    }

    /// A deposit request, the share-return lender's withdrawal of the returned shares (Base, when it is this pool),
    /// then one full clearing of the pool by its clearing manager.
    function test_smoke_fullClearing() public {
        (address tranche, uint256 amount) = _depositTarget();
        uint256 dNft = _requestDeposit(tranche, amount);

        address shareLender = vm.envOr("SMOKE_SHARE_LENDER", address(0));
        address shareTranche = vm.envOr("SMOKE_SHARE_TRANCHE", address(0));
        uint256 wNft;
        uint256 returned;
        uint256 heldBefore;
        if (shareLender != address(0)) {
            // a configured share lender is always exercised: a tranche of another pool is a configuration error
            assertEq(ISmokeTranche(shareTranche).asset(), pool, "SMOKE_SHARE_TRANCHE is not a tranche of SMOKE_POOL");
            returned = ISmokeTranche(shareTranche).balanceOf(shareLender);
            assertGt(returned, 0, "the share-return lender holds the returned shares");
            vm.prank(shareLender);
            wNft = lpm.requestWithdrawal(pool, shareTranche, returned);
            emit log_named_uint("share-return lender withdrawal request, shares", returned);
            heldBefore = _held(shareLender);
        }

        (bool ok, bytes memory ret, uint256 target) = _clear(amount);
        if (!ok) {
            emit log_named_bytes("clearing revert data", ret);
        }
        assertTrue(ok, "full clearing after the batch");
        emit log_named_uint("cleared epoch", target);
        assertGt(clearing.nextLendingPoolClearingEpoch(pool), target, "the pool moved past the cleared epoch");
        address pendingPool = ILendingPool(pool).pendingPool();
        (bool stillPending,) = pendingPool.staticcall(abi.encodeWithSignature("ownerOf(uint256)", dNft));
        uint256 shares = ISmokeTranche(tranche).userActiveShares(lender);
        uint256 refunded = asset.balanceOf(lender) + lpm.userClaimableAssets(pool, lender);
        emit log_named_string("deposit request after clearing", stillPending ? "still pending" : "settled");
        emit log_named_uint("lender tranche shares", shares);
        emit log_named_uint("lender refunded or held for claim", refunded);
        // the clearing draws exactly the deposit into the junior tranche (100% ratio): it must become shares
        assertFalse(stillPending, "the deposit request is settled");
        assertGt(shares, 0, "the deposit is accepted into the tranche");
        assertEq(refunded, 0, "nothing refunded: the whole deposit was drawn");
        if (shareLender == address(0)) return;

        _payReturnedShares(shareLender, shareTranche, returned, wNft, heldBefore);
    }

    /// The share-return lender's request after clearing 1. Settled: the lender must already be paid. Pending (it waits
    /// for excess): the funds manager repays the owed fees plus enough excess and the next epoch's clearing pays it.
    function _payReturnedShares(
        address shareLender,
        address shareTranche,
        uint256 returned,
        uint256 wNft,
        uint256 heldBefore
    ) private {
        address pendingPool = ILendingPool(pool).pendingPool();
        (bool wPending,) = pendingPool.staticcall(abi.encodeWithSignature("ownerOf(uint256)", wNft));
        emit log_named_string("share-return withdrawal after clearing 1", wPending ? "still pending" : "settled");
        if (!wPending) {
            emit log_named_uint("paid to the share-return lender (assets)", _held(shareLender) - heldBefore);
            assertGt(_held(shareLender), heldBefore, "the lender is paid in the first clearing");
        } else {
            // withdrawals are paid from pool excess only: the funds manager repays the owed fees plus enough excess,
            // then the next epoch's clearing accepts the request
            uint256 value = IERC4626(shareTranche).convertToAssets(returned);
            emit log_named_uint("value of the returned shares (assets)", value);
            _repayExcess(2 * value);
            uint256 before = _held(shareLender);
            (bool ok,, uint256 target) = _clear(0);
            assertTrue(ok, "second clearing");
            emit log_named_uint("cleared epoch (2)", target);
            (wPending,) = pendingPool.staticcall(abi.encodeWithSignature("ownerOf(uint256)", wNft));
            emit log_named_string("share-return withdrawal after clearing 2", wPending ? "still pending" : "settled");
            emit log_named_uint("paid to the share-return lender (assets)", _held(shareLender) - before);
            assertGt(_held(shareLender), before, "the lender is paid");
            assertFalse(wPending, "the returned shares are withdrawn through a normal clearing");
        }
    }

    function _held(address user) private view returns (uint256) {
        return asset.balanceOf(user) + lpm.userClaimableAssets(pool, user);
    }

    /// The pool's funds manager repays the owed fees plus `excess`.
    function _repayExcess(uint256 excess) private {
        address fundsSafe = vm.envAddress("SMOKE_FUNDS_SAFE");
        uint256 repay = ILendingPool(pool).feesOwedAmount() + excess;
        _fund(fundsSafe, repay);
        vm.startPrank(fundsSafe);
        asset.approve(address(lpm), repay);
        lpm.repayOwedFunds(pool, repay, fundsSafe);
        vm.stopPrank();
    }

    function test_smoke_kasuLockAndUnlock() public {
        address kasu = vm.envOr("SMOKE_KASU", address(0));
        if (block.chainid == 8453) assertTrue(kasu != address(0), "SMOKE_KASU is required on Base");
        else if (kasu == address(0)) return; // Lite: no token
        IKSULocking locking = IKSULocking(vm.envAddress("SMOKE_KSU_LOCKING"));
        (bool okT, bytes memory tok) = address(locking).staticcall(abi.encodeWithSignature("ksuToken()"));
        assertTrue(okT, "ksuToken()");
        assertEq(abi.decode(tok, (address)), kasu, "locking runs on KASU");
        uint256[5] memory candidates = [uint256(30 days), 90 days, 180 days, 360 days, 720 days];
        uint256 period;
        for (uint256 i; i < candidates.length; ++i) {
            if (locking.lockDetails(candidates[i]).isActive) {
                period = candidates[i];
                break;
            }
        }
        assertGt(period, 0, "no active lock period");
        address locker = makeAddr("smokeLocker");
        uint256 amount = 1_000e18;
        vm.prank(kasuSafe);
        IERC20(kasu).transfer(locker, amount);
        vm.startPrank(locker);
        IERC20(kasu).approve(address(locking), amount);
        uint256 id = locking.lock(amount, period);
        vm.stopPrank();
        assertEq(IERC20(kasu).balanceOf(locker), 0, "KASU locked");
        assertGt(IERC20(address(locking)).balanceOf(locker), 0, "rKSU minted");
        emit log_named_uint("lock period (days)", period / 1 days);
        _warp(block.timestamp + period + 1);
        vm.prank(locker);
        locking.unlock(amount, id);
        assertGe(IERC20(kasu).balanceOf(locker), amount, "KASU back after the lock period");
        assertEq(IERC20(address(locking)).balanceOf(locker), 0, "rKSU burned");
    }
}
