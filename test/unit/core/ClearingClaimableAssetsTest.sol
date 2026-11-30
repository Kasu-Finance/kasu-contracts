// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../_utils/LendingPoolTestUtils.sol";
import "../../../src/core/lendingPool/ClaimableAssets.sol";

/// @notice F2 — a clearing payout that reverts must not stop clearing. The failed amount is held as a claimable
/// balance in the contract that holds the funds. The lender claims it later to its own address; only the Kasu admin
/// can pay it to another address (S-claim).
contract ClearingClaimableAssetsTest is LendingPoolTestUtils {
    event AssetsHeldForClaim(address indexed user, uint256 amount);
    event HeldAssetsClaimed(address indexed user, address indexed recipient, uint256 amount);
    event HeldAssetsRedirected(
        address indexed lendingPool, address indexed user, address indexed recipient, uint256 amount
    );

    /// @dev A fresh address with no role and no balance, which the Kasu admin redirects held assets to.
    address internal constant FRESH_RECIPIENT = address(0xF2E5);

    LendingPoolDeployment internal lpd;
    ILendingPool internal pool;
    IPendingPool internal pendingPool;
    address internal senior;

    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();
        __lendingPool_setUp();

        lpd = _createDefaultLendingPool();
        pool = ILendingPool(lpd.lendingPool);
        pendingPool = IPendingPool(lpd.pendingPool);
        senior = lpd.tranches[2];

        // 0% interest so amounts stay exact
        vm.prank(admin);
        lendingPoolManager.updateTrancheInterestRateChangeEpochDelay(lpd.lendingPool, 0);
        vm.startPrank(poolManagerAccount);
        for (uint256 i; i < 3; ++i) {
            lendingPoolManager.updateTrancheInterestRate(lpd.lendingPool, lpd.tranches[i], 0);
        }
        vm.stopPrank();
    }

    // ――――――――――――――――――――――――――― helpers ―――――――――――――――――――――――――――

    function _config(uint256 drawAmount, uint256 maxExcess) internal pure returns (ClearingConfiguration memory cfg) {
        uint256[] memory ratios = new uint256[](3);
        ratios[2] = 100_00;
        cfg = ClearingConfiguration(drawAmount, ratios, maxExcess, 0);
    }

    /// @dev Moves into the clearing window of the current epoch and computes the loyalty levels.
    function _prepareClearing() internal {
        uint256 clearingStart = systemVariables.nextEpochStartTimestamp() - 1 days;
        if (block.timestamp < clearingStart + 1) vm.warp(clearingStart + 1);
        userManager.batchCalculateUserLoyaltyLevels(100);
    }

    /// @dev Runs the full clearing of the current epoch (call `_prepareClearing` first).
    function _runClearing(ClearingConfiguration memory cfg) internal {
        uint256 epoch = systemVariables.currentEpochNumber();
        _doClearing(poolClearingManagerAccount, lpd.lendingPool, epoch, type(uint256).max, type(uint256).max, cfg, true);
    }

    function _clear(ClearingConfiguration memory cfg) internal {
        _prepareClearing();
        _runClearing(cfg);
    }

    function _nextEpoch() internal {
        vm.warp(systemVariables.nextEpochStartTimestamp() + 1);
    }

    function _blockTransfersTo(address user) internal {
        vm.mockCallRevert(address(mockUsdc), abi.encodeWithSelector(IERC20.transfer.selector, user), "Blacklisted");
    }

    /// @dev Alice and Bob each hold 100k in the senior tranche; the borrower drew and repaid, so the pool holds
    /// 200k of cash and owes nothing.
    function _seedSenior() internal {
        _requestDeposit(alice, lpd.lendingPool, senior, 100_000e6);
        _requestDeposit(bob, lpd.lendingPool, senior, 100_000e6);
        _clear(_config(200_000e6, 100_00));
        _nextEpoch();
        _repayOwedFunds(poolFundsManagerAccount, poolFundsManagerAccount, lpd.lendingPool, 200_000e6);
        assertEq(pool.availableFunds(), 200_000e6, "seeded");
        assertEq(pool.userOwedAmount(), 0, "nothing owed");
    }

    function _withdrawAll(address user) internal returns (uint256 wNftId) {
        uint256 shares = IERC20(senior).balanceOf(user);
        return _requestWithdrawal(user, lpd.lendingPool, senior, shares);
    }

    // ――――――――――――――――――――――― withdrawal payout ―――――――――――――――――――――――

    function test_withdrawalPayoutBlocked_heldAndClearingFinishes() public {
        _seedSenior();
        _withdrawAll(alice);
        _withdrawAll(bob);
        _blockTransfersTo(alice);

        _prepareClearing();
        vm.expectEmit(true, false, false, true, lpd.lendingPool);
        emit AssetsHeldForClaim(alice, 100_000e6);
        _runClearing(_config(0, 100_00));

        assertFalse(clearingCoordinator.isLendingPoolClearingPending(lpd.lendingPool), "clearing ended");
        // accounting exactly as if the transfer had succeeded
        assertEq(IERC20(senior).balanceOf(alice) + IERC20(senior).balanceOf(lpd.pendingPool), 0, "shares burned");
        assertEq(ILendingPoolTranche(senior).userActiveShares(alice), 0, "active shares removed");
        assertEq(pool.totalSupply(), 0, "pool tokens burned");
        assertEq(pool.availableFunds(), 0, "held payout is not available");
        // funds held for alice, bob paid
        assertEq(pool.claimableAssets(alice), 100_000e6, "held for alice");
        assertEq(lendingPoolManager.userClaimableAssets(lpd.lendingPool, alice), 100_000e6, "manager view");
        assertEq(mockUsdc.balanceOf(bob), 100_000e6, "bob paid");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), 100_000e6, "cash kept for alice");
    }

    function test_withdrawalPayoutBlocked_heldFundsCannotBeDrawn() public {
        _seedSenior();
        _withdrawAll(alice);
        _blockTransfersTo(alice);

        // draw everything step 3 leaves: bob's 100k. Alice's held 100k stays out of reach.
        _clear(_config(100_000e6, 100_00));

        assertEq(pool.claimableAssets(alice), 100_000e6, "held for alice");
        assertEq(pool.availableFunds(), 0, "nothing else available");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), 100_000e6, "only the held payout remains");
        assertEq(mockUsdc.balanceOf(poolFundsManagerAccount), 100_000e6, "draw paid");

        // a further draw cannot touch the held funds
        vm.expectRevert(abi.encodeWithSelector(ILendingPool.DrawAmountCantBeGreaterThanAvailableAmount.selector, 1, 0));
        _drawFunds(lpd.lendingPool, 1);
    }

    function test_withdrawalPayoutReturnsFalse_held() public {
        _seedSenior();
        _withdrawAll(alice);
        vm.mockCall(address(mockUsdc), abi.encodeWithSelector(IERC20.transfer.selector, alice), abi.encode(false));

        _clear(_config(0, 100_00));

        assertEq(pool.claimableAssets(alice), 100_000e6, "false return is a failed payout");
    }

    // ――――――――――――――――――――――――――― claim ―――――――――――――――――――――――――――

    function test_claim_toOwnAddressAfterUnblock() public {
        _seedSenior();
        _withdrawAll(alice);
        _blockTransfersTo(alice);
        _clear(_config(0, 100_00));
        vm.clearMockedCalls();

        vm.expectEmit(true, true, false, true, lpd.lendingPool);
        emit HeldAssetsClaimed(alice, alice, 100_000e6);
        vm.prank(alice);
        uint256 claimed = lendingPoolManager.claimAssets(lpd.lendingPool);

        assertEq(claimed, 100_000e6);
        assertEq(mockUsdc.balanceOf(alice), 100_000e6, "alice paid");
        assertEq(pool.claimableAssets(alice), 0, "balance cleared");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), pool.availableFunds(), "only bob's position remains");
    }

    /// The lender cannot name a recipient: the manager has no claim entry point that takes one.
    function test_claim_lenderCannotNameRecipient() public {
        _seedSenior();
        _withdrawAll(alice);
        _blockTransfersTo(alice);
        _clear(_config(0, 100_00));

        // the former two-argument entry point no longer exists: the call hits no function and reverts
        vm.prank(alice);
        (bool success,) = address(lendingPoolManager)
            .call(abi.encodeWithSignature("claimAssets(address,address)", lpd.lendingPool, carol));
        assertFalse(success, "no claim with a recipient");
        assertEq(mockUsdc.balanceOf(carol), 0, "nothing paid to the named address");
        assertEq(pool.claimableAssets(alice), 100_000e6, "balance kept");

        // the only lender entry point pays the caller
        assertEq(ILendingPoolManager.claimAssets.selector, bytes4(keccak256("claimAssets(address)")), "claim signature");
        vm.clearMockedCalls();
        vm.expectEmit(true, true, false, true, lpd.lendingPool);
        emit HeldAssetsClaimed(alice, alice, 100_000e6);
        vm.prank(alice);
        lendingPoolManager.claimAssets(lpd.lendingPool);
        assertEq(mockUsdc.balanceOf(alice), 100_000e6, "paid to the caller");
        assertEq(mockUsdc.balanceOf(carol), 0, "nothing paid elsewhere");
    }

    function test_claim_failedTransferRevertsAndKeepsBalance() public {
        _seedSenior();
        _withdrawAll(alice);
        _blockTransfersTo(alice);
        _clear(_config(0, 100_00));

        // still blocked: the claim itself is strict
        vm.prank(alice);
        vm.expectRevert(bytes("Blacklisted"));
        lendingPoolManager.claimAssets(lpd.lendingPool);
        assertEq(pool.claimableAssets(alice), 100_000e6, "balance kept");
    }

    function test_claim_onlyOwnBalance_andNothingToClaimReverts() public {
        _seedSenior();
        _withdrawAll(alice);
        _blockTransfersTo(alice);
        _clear(_config(0, 100_00));

        // bob cannot take alice's balance; he has nothing of his own
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolManager.NoAssetsToClaim.selector, lpd.lendingPool, bob));
        lendingPoolManager.claimAssets(lpd.lendingPool);
        assertEq(pool.claimableAssets(alice), 100_000e6);

        // claiming twice
        vm.clearMockedCalls();
        vm.prank(alice);
        lendingPoolManager.claimAssets(lpd.lendingPool);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolManager.NoAssetsToClaim.selector, lpd.lendingPool, alice));
        lendingPoolManager.claimAssets(lpd.lendingPool);
    }

    function test_claim_poolFunctionsOnlyLendingPoolManager() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolErrors.OnlyLendingPoolManager.selector));
        pool.claimAssets(alice, alice);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolErrors.OnlyLendingPoolManager.selector));
        pendingPool.claimAssets(alice, alice);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolErrors.OnlyLendingPoolManager.selector));
        pool.claimAssets(alice, admin);
    }

    function test_claim_invalidLendingPoolReverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolErrors.InvalidLendingPool.selector, address(0xdead)));
        lendingPoolManager.claimAssets(address(0xdead));
    }

    function test_claim_whenPausedReverts() public {
        _seedSenior();
        _withdrawAll(alice);
        _blockTransfersTo(alice);
        _clear(_config(0, 100_00));

        vm.prank(admin);
        KasuController(address(kasuController)).pause();

        vm.clearMockedCalls();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSignature("EnforcedPause()"));
        lendingPoolManager.claimAssets(lpd.lendingPool);
        assertEq(pool.claimableAssets(alice), 100_000e6);
    }

    // ――――――――――――――――――――――――― deposit refund ―――――――――――――――――――――――――

    function test_depositRefundBlocked_heldInPendingPool() public {
        _requestDeposit(carol, lpd.lendingPool, senior, 50_000e6);
        _blockTransfersTo(carol);

        _prepareClearing();
        vm.expectEmit(true, false, false, true, lpd.pendingPool);
        emit AssetsHeldForClaim(carol, 50_000e6);
        // nothing owed and no draw, so no excess is allowed: nothing is accepted and the request is rejected
        _runClearing(_config(0, 0));

        assertFalse(clearingCoordinator.isLendingPoolClearingPending(lpd.lendingPool), "clearing ended");
        assertEq(pendingPool.balanceOf(carol), 0, "dNFT burned");
        assertEq(PendingPool(lpd.pendingPool).totalPendingDepositAmount(), 0, "pending total reduced");
        assertEq(pendingPool.claimableAssets(carol), 50_000e6, "refund held");
        assertEq(mockUsdc.balanceOf(lpd.pendingPool), 50_000e6, "cash kept for carol");

        vm.clearMockedCalls();
        vm.prank(carol);
        uint256 claimed = lendingPoolManager.claimAssets(lpd.lendingPool);
        assertEq(claimed, 50_000e6);
        assertEq(mockUsdc.balanceOf(carol), 50_000e6);
        assertEq(mockUsdc.balanceOf(lpd.pendingPool), 0);
    }

    function test_claim_paysBothPoolsAtOnce() public {
        _seedSenior();
        _withdrawAll(alice);
        _requestDeposit(alice, lpd.lendingPool, senior, 20_000e6);
        _blockTransfersTo(alice);
        // nothing accepted for deposits (no excess), the withdrawal is paid from cash
        _clear(_config(0, 0));

        uint256 lpHeld = pool.claimableAssets(alice);
        uint256 ppHeld = pendingPool.claimableAssets(alice);
        assertGt(lpHeld, 0, "withdrawal held");
        assertEq(ppHeld, 20_000e6, "refund held");

        vm.clearMockedCalls();
        uint256 aliceBefore = mockUsdc.balanceOf(alice);
        vm.prank(alice);
        uint256 claimed = lendingPoolManager.claimAssets(lpd.lendingPool);
        assertEq(claimed, lpHeld + ppHeld);
        assertEq(mockUsdc.balanceOf(alice) - aliceBefore, lpHeld + ppHeld);
        assertEq(pool.claimableAssets(alice) + pendingPool.claimableAssets(alice), 0, "both cleared");
    }

    /// @dev A user-initiated cancel is not part of a clearing and stays strict.
    function test_cancelDepositRequest_staysStrict() public {
        uint256 dNftId = _requestDeposit(carol, lpd.lendingPool, senior, 50_000e6);
        _blockTransfersTo(carol);

        vm.prank(carol);
        vm.expectRevert(bytes("Blacklisted"));
        lendingPoolManager.cancelDepositRequest(lpd.lendingPool, dNftId);

        assertEq(pendingPool.claimableAssets(carol), 0, "nothing held");
        assertEq(pendingPool.ownerOf(dNftId), carol, "request still open");
    }

    /// @dev forceImmediateWithdrawal is not part of a clearing and stays strict.
    function test_forceImmediateWithdrawal_staysStrict() public {
        _seedSenior();
        uint256 shares = IERC20(senior).balanceOf(alice);
        _blockTransfersTo(alice);

        vm.prank(poolManagerAccount);
        vm.expectRevert(bytes("Blacklisted"));
        lendingPoolManager.forceImmediateWithdrawal(lpd.lendingPool, senior, alice, shares);
        assertEq(pool.claimableAssets(alice), 0);
    }

    // ―――――――――――――――― REFIX-1: held payouts always backed by cash ――――――――――――――――

    /// @dev Pool cash and booked availability agree, and held cash is never part of the available funds.
    function _assertHeldBacked() internal {
        uint256 cash = mockUsdc.balanceOf(lpd.lendingPool);
        uint256 held = pool.totalClaimableAssets();
        assertGe(cash, held, "pool cash below held payouts");
        assertGe(pool.totalSupply(), pool.userOwedAmount(), "booked availability underflows");
        assertEq(cash, pool.totalSupply() - pool.userOwedAmount() + held, "cash = available + held");
        assertEq(pool.availableFunds(), pool.totalSupply() - pool.userOwedAmount(), "available = booked");
        assertGe(mockUsdc.balanceOf(lpd.pendingPool), pendingPool.totalClaimableAssets(), "pending cash below held");
    }

    /// @dev After `_seedSenior` the borrower draws 150k in a clearing: 50k of cash is left, alice and bob hold 100k
    /// each. Then alice requests to withdraw everything.
    function _seedSeniorShortOfCash() internal returns (uint256 wNftId) {
        _seedSenior();
        _clear(_config(150_000e6, 100_00));
        assertEq(pool.availableFunds(), 50_000e6, "50k available");
        _nextEpoch();
        wNftId = _withdrawAll(alice);
    }

    /// @dev Alice's 100k payout is held in a clearing (blocked), bob's 100k stays, then the borrower draws 60k:
    /// cash is 140k, of which 100k is held for alice and 40k is available.
    function _seedHeldThenDraw() internal {
        _seedSenior();
        _withdrawAll(alice);
        _blockTransfersTo(alice);
        _clear(_config(0, 100_00));
        assertEq(pool.claimableAssets(alice), 100_000e6, "held for alice");
        _nextEpoch();
        _clear(_config(60_000e6, 100_00));
        assertEq(pool.availableFunds(), 40_000e6, "40k available");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), 140_000e6, "140k cash");
        _assertHeldBacked();
    }

    /// REGRESSION (re-audit N1/N3, case a): a forced acceptance above the pool cash used to burn the shares and hold
    /// a payout with no cash behind it (the transfer failed for lack of balance and was caught); the next clearing
    /// then reverted on the `availableFunds()` underflow. Now it reverts before any share is burned.
    function test_forceAccept_aboveCash_revertsBeforeBurn() public {
        uint256 wNftId = _seedSeniorShortOfCash();
        uint256 shares = IERC20(senior).balanceOf(lpd.pendingPool);
        uint256 supplyBefore = pool.totalSupply();

        vm.prank(poolManagerAccount);
        vm.expectRevert(
            abi.encodeWithSelector(ILendingPool.WithdrawalExceedsAvailableFunds.selector, 100_000e6, 50_000e6)
        );
        lendingPoolManager.forceAcceptWithdrawalRequest(lpd.lendingPool, wNftId, shares);

        assertEq(pool.totalClaimableAssets(), 0, "nothing held");
        assertEq(pool.totalSupply(), supplyBefore, "nothing burned");
        assertEq(IERC20(senior).balanceOf(lpd.pendingPool), shares, "request untouched");
        _assertHeldBacked();

        // the pool keeps clearing (this epoch's clearing pays alice what is available) and the borrower can repay
        _clear(_config(0, 100_00));
        _repayOwedFunds(poolFundsManagerAccount, poolFundsManagerAccount, lpd.lendingPool, 1_000e6);
        _assertHeldBacked();
    }

    /// Same, with the lender blocked: the blocked transfer must not turn an unbacked payout into a held claim.
    function test_forceAccept_aboveCash_blockedLender_reverts() public {
        uint256 wNftId = _seedSeniorShortOfCash();
        uint256 shares = IERC20(senior).balanceOf(lpd.pendingPool);
        _blockTransfersTo(alice);

        vm.prank(poolManagerAccount);
        vm.expectRevert(
            abi.encodeWithSelector(ILendingPool.WithdrawalExceedsAvailableFunds.selector, 100_000e6, 50_000e6)
        );
        lendingPoolManager.forceAcceptWithdrawalRequest(lpd.lendingPool, wNftId, shares);
        assertEq(pool.claimableAssets(alice), 0, "nothing held");
    }

    /// A forced acceptance within the available funds still works, and a blocked lender's payout is held, backed.
    function test_forceAccept_withinCash_paysOrHolds() public {
        uint256 wNftId = _seedSeniorShortOfCash();
        uint256 quarterShares = IERC20(senior).balanceOf(lpd.pendingPool) / 4;
        _blockTransfersTo(alice);

        vm.prank(poolManagerAccount);
        lendingPoolManager.forceAcceptWithdrawalRequest(lpd.lendingPool, wNftId, quarterShares); // 25k
        assertEq(pool.claimableAssets(alice), 25_000e6, "held");
        assertEq(pool.totalClaimableAssets(), 25_000e6, "total held");
        assertEq(pool.availableFunds(), 25_000e6, "available reduced by the payout");
        _assertHeldBacked();

        // the held 25k cannot back a second acceptance beyond the 25k still free
        vm.prank(poolManagerAccount);
        vm.expectRevert(
            abi.encodeWithSelector(ILendingPool.WithdrawalExceedsAvailableFunds.selector, 50_000e6, 25_000e6)
        );
        lendingPoolManager.forceAcceptWithdrawalRequest(lpd.lendingPool, wNftId, quarterShares * 2);

        vm.clearMockedCalls();
        vm.prank(poolManagerAccount);
        lendingPoolManager.forceAcceptWithdrawalRequest(lpd.lendingPool, wNftId, quarterShares); // 25k paid
        assertEq(pool.availableFunds(), 0);
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), 25_000e6, "only the held payout is left");
        _assertHeldBacked();
    }

    /// REGRESSION (re-audit N1/N3, case b): a forced acceptance used to pay out cash held for another (blocked)
    /// lender.
    function test_forceAccept_cannotSpendHeldCash() public {
        _seedHeldThenDraw();
        _nextEpoch();
        uint256 wNftId = _withdrawAll(bob);
        uint256 shares = IERC20(senior).balanceOf(lpd.pendingPool);

        vm.prank(poolManagerAccount);
        vm.expectRevert(
            abi.encodeWithSelector(ILendingPool.WithdrawalExceedsAvailableFunds.selector, 100_000e6, 40_000e6)
        );
        lendingPoolManager.forceAcceptWithdrawalRequest(lpd.lendingPool, wNftId, shares);

        assertEq(mockUsdc.balanceOf(lpd.lendingPool), 140_000e6, "held cash untouched");
        _assertHeldBacked();

        // alice can still claim in full
        vm.clearMockedCalls();
        vm.prank(alice);
        lendingPoolManager.claimAssets(lpd.lendingPool);
        assertEq(mockUsdc.balanceOf(alice), 100_000e6);
    }

    /// REGRESSION (re-audit N2): forceImmediateWithdrawal used to pay out cash held for another (blocked) lender,
    /// after which `availableFunds()` underflowed and every clearing and repayment path reverted.
    function test_forceImmediateWithdrawal_cannotSpendHeldCash() public {
        _seedHeldThenDraw();
        uint256 shares = IERC20(senior).balanceOf(bob);
        uint256 supplyBefore = pool.totalSupply();

        vm.prank(poolManagerAccount);
        vm.expectRevert(
            abi.encodeWithSelector(ILendingPool.WithdrawalExceedsAvailableFunds.selector, 100_000e6, 40_000e6)
        );
        lendingPoolManager.forceImmediateWithdrawal(lpd.lendingPool, senior, bob, shares);

        assertEq(IERC20(senior).balanceOf(bob), shares, "no share burned");
        assertEq(pool.totalSupply(), supplyBefore, "no pool token burned");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), 140_000e6, "held cash untouched");
        _assertHeldBacked();

        // within the free 40k it still works
        vm.prank(poolManagerAccount);
        lendingPoolManager.forceImmediateWithdrawal(lpd.lendingPool, senior, bob, shares * 2 / 5);
        assertEq(mockUsdc.balanceOf(bob), 40_000e6);
        assertEq(pool.availableFunds(), 0);
        _assertHeldBacked();

        // the pool keeps clearing, the borrower repays, alice claims
        _nextEpoch();
        _clear(_config(0, 100_00));
        _repayOwedFunds(poolFundsManagerAccount, poolFundsManagerAccount, lpd.lendingPool, 10_000e6);
        vm.clearMockedCalls();
        vm.prank(alice);
        lendingPoolManager.claimAssets(lpd.lendingPool);
        assertEq(mockUsdc.balanceOf(alice), 100_000e6);
        _assertHeldBacked();
    }

    /// The pending pool's held refunds are excluded the same way: the total follows holds and claims.
    function test_pendingPool_heldRefundTotal() public {
        _requestDeposit(carol, lpd.lendingPool, senior, 50_000e6);
        _requestDeposit(bob, lpd.lendingPool, senior, 30_000e6);
        _blockTransfersTo(carol);
        _clear(_config(0, 0)); // nothing accepted: carol's refund held, bob refunded
        assertEq(pendingPool.totalClaimableAssets(), 50_000e6);
        assertEq(mockUsdc.balanceOf(lpd.pendingPool), 50_000e6);
        assertEq(mockUsdc.balanceOf(bob), 30_000e6);
        vm.prank(admin);
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, carol, david);
        assertEq(mockUsdc.balanceOf(david), 50_000e6);
        assertEq(pendingPool.totalClaimableAssets(), 0);
        assertEq(mockUsdc.balanceOf(lpd.pendingPool), 0);
    }

    // ―――――――――――――――――― S-claim: Kasu admin redirect of held assets ――――――――――――――――――

    /// @dev Alice's 100k withdrawal payout is held in the lending pool and her 20k deposit refund in the pending
    /// pool; bob keeps a 100k position. Transfers to alice stay blocked.
    function _seedHeldInBothPools() internal returns (uint256 lpHeld, uint256 ppHeld) {
        _seedSenior();
        _withdrawAll(alice);
        _requestDeposit(alice, lpd.lendingPool, senior, 20_000e6);
        _blockTransfersTo(alice);
        _clear(_config(0, 0));
        lpHeld = pool.claimableAssets(alice);
        ppHeld = pendingPool.claimableAssets(alice);
        assertEq(lpHeld, 100_000e6, "withdrawal held");
        assertEq(ppHeld, 20_000e6, "refund held");
        _assertHeldBacked();
    }

    function test_redirect_kasuAdminPaysBothBalancesToRecipient() public {
        (uint256 lpHeld, uint256 ppHeld) = _seedHeldInBothPools();
        uint256 availableBefore = pool.availableFunds();
        uint256 lpCashBefore = mockUsdc.balanceOf(lpd.lendingPool);
        uint256 ppCashBefore = mockUsdc.balanceOf(lpd.pendingPool);

        vm.expectEmit(true, true, false, true, lpd.lendingPool);
        emit HeldAssetsClaimed(alice, FRESH_RECIPIENT, lpHeld);
        vm.expectEmit(true, true, false, true, lpd.pendingPool);
        emit HeldAssetsClaimed(alice, FRESH_RECIPIENT, ppHeld);
        vm.expectEmit(true, true, true, true, address(lendingPoolManager));
        emit HeldAssetsRedirected(lpd.lendingPool, alice, FRESH_RECIPIENT, lpHeld + ppHeld);
        vm.prank(admin);
        uint256 redirected = lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, FRESH_RECIPIENT);

        assertEq(redirected, lpHeld + ppHeld, "returned amount");
        assertEq(mockUsdc.balanceOf(FRESH_RECIPIENT), lpHeld + ppHeld, "recipient paid both balances");
        assertEq(pool.claimableAssets(alice), 0, "pool balance cleared");
        assertEq(pendingPool.claimableAssets(alice), 0, "pending balance cleared");
        assertEq(lendingPoolManager.userClaimableAssets(lpd.lendingPool, alice), 0, "manager view cleared");
        assertEq(pool.totalClaimableAssets(), 0, "pool total held");
        assertEq(pendingPool.totalClaimableAssets(), 0, "pending total held");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), lpCashBefore - lpHeld, "pool cash");
        assertEq(mockUsdc.balanceOf(lpd.pendingPool), ppCashBefore - ppHeld, "pending cash");
        assertEq(pool.availableFunds(), availableBefore, "available funds unchanged");
        _assertHeldBacked();

        // the lender has nothing left to claim, and a second redirect has nothing to pay
        vm.clearMockedCalls();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolManager.NoAssetsToClaim.selector, lpd.lendingPool, alice));
        lendingPoolManager.claimAssets(lpd.lendingPool);
    }

    /// Only one lender's balances move; another lender's held balance stays.
    function test_redirect_onlyTheNamedLender() public {
        _seedSenior();
        _withdrawAll(alice);
        _withdrawAll(bob);
        _blockTransfersTo(alice);
        _blockTransfersTo(bob);
        _clear(_config(0, 100_00));
        assertEq(pool.totalClaimableAssets(), 200_000e6);

        vm.prank(admin);
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, FRESH_RECIPIENT);

        assertEq(mockUsdc.balanceOf(FRESH_RECIPIENT), 100_000e6);
        assertEq(pool.claimableAssets(bob), 100_000e6, "bob's balance untouched");
        assertEq(pool.totalClaimableAssets(), 100_000e6, "total held = bob's");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), 100_000e6, "bob's cash stays");
        _assertHeldBacked();
    }

    function test_redirect_notKasuAdminReverts() public {
        (uint256 lpHeld, uint256 ppHeld) = _seedHeldInBothPools();
        address[6] memory callers =
            [lendingPoolAdminAccount, poolManagerAccount, poolFundsManagerAccount, alice, bob, address(0xBAD)];

        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(
                abi.encodeWithSelector(
                    IAccessControl.AccessControlUnauthorizedAccount.selector, callers[i], ROLE_KASU_ADMIN
                )
            );
            lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, callers[i]);
        }

        assertEq(pool.claimableAssets(alice), lpHeld, "pool balance kept");
        assertEq(pendingPool.claimableAssets(alice), ppHeld, "pending balance kept");
    }

    /// The pool admin really holds the pool-level admin role, and still cannot redirect.
    function test_redirect_poolRolesAreNotKasuAdmin() public {
        assertTrue(kasuController.hasLendingPoolRole(lpd.lendingPool, ROLE_POOL_ADMIN, lendingPoolAdminAccount));
        assertTrue(kasuController.hasLendingPoolRole(lpd.lendingPool, ROLE_POOL_MANAGER, poolManagerAccount));
        assertFalse(kasuController.hasRole(ROLE_KASU_ADMIN, lendingPoolAdminAccount));
        assertFalse(kasuController.hasRole(ROLE_KASU_ADMIN, poolManagerAccount));
        assertTrue(kasuController.hasRole(ROLE_KASU_ADMIN, admin));
    }

    function test_redirect_zeroRecipientReverts() public {
        _seedHeldInBothPools();
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSignature("ConfigurationAddressZero()"));
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, address(0));
    }

    /// Nothing held: the redirect reverts with `NoAssetsToClaim`, like the lender's claim.
    function test_redirect_nothingHeldReverts() public {
        _seedSenior();
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolManager.NoAssetsToClaim.selector, lpd.lendingPool, alice));
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, FRESH_RECIPIENT);

        // the zero recipient is rejected first, even with nothing held
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSignature("ConfigurationAddressZero()"));
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, address(0));
    }

    function test_redirect_invalidLendingPoolReverts() public {
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolErrors.InvalidLendingPool.selector, address(0xdead)));
        lendingPoolManager.redirectHeldAssets(address(0xdead), alice, FRESH_RECIPIENT);
    }

    function test_redirect_whenPausedReverts() public {
        (uint256 lpHeld,) = _seedHeldInBothPools();
        vm.prank(admin);
        KasuController(address(kasuController)).pause();

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSignature("EnforcedPause()"));
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, FRESH_RECIPIENT);
        assertEq(pool.claimableAssets(alice), lpHeld, "balance kept");

        vm.prank(admin);
        KasuController(address(kasuController)).unpause();
        vm.prank(admin);
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, FRESH_RECIPIENT);
        assertEq(pool.claimableAssets(alice), 0, "redirected after unpause");
    }

    /// A failed redirect transfer reverts and keeps both balances (the transfer is strict).
    function test_redirect_failedTransferRevertsAndKeepsBalance() public {
        (uint256 lpHeld, uint256 ppHeld) = _seedHeldInBothPools();
        _blockTransfersTo(FRESH_RECIPIENT);

        vm.prank(admin);
        vm.expectRevert(bytes("Blacklisted"));
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, FRESH_RECIPIENT);
        assertEq(pool.claimableAssets(alice), lpHeld);
        assertEq(pendingPool.claimableAssets(alice), ppHeld);
        assertEq(pool.totalClaimableAssets(), lpHeld);
        assertEq(pendingPool.totalClaimableAssets(), ppHeld);
    }

    /// End to end: the payout to a blocked lender fails in clearing and is held; the lender's own claim still reverts
    /// because the asset blocks the lender; the Kasu admin redirects to a fresh address, which is paid.
    function test_redirect_blockedLenderEndToEnd() public {
        _seedSenior();
        _withdrawAll(alice);
        _withdrawAll(bob);
        _blockTransfersTo(alice);

        _prepareClearing();
        vm.expectEmit(true, false, false, true, lpd.lendingPool);
        emit AssetsHeldForClaim(alice, 100_000e6);
        _runClearing(_config(0, 100_00));
        assertFalse(clearingCoordinator.isLendingPoolClearingPending(lpd.lendingPool), "clearing ended");
        assertEq(mockUsdc.balanceOf(bob), 100_000e6, "bob paid");
        assertEq(pool.claimableAssets(alice), 100_000e6, "held for alice");
        _assertHeldBacked();

        vm.prank(alice);
        vm.expectRevert(bytes("Blacklisted"));
        lendingPoolManager.claimAssets(lpd.lendingPool);
        assertEq(pool.claimableAssets(alice), 100_000e6, "still held after the failed claim");

        vm.prank(admin);
        uint256 redirected = lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, FRESH_RECIPIENT);

        assertEq(redirected, 100_000e6);
        assertEq(mockUsdc.balanceOf(FRESH_RECIPIENT), 100_000e6, "fresh address paid");
        assertEq(mockUsdc.balanceOf(alice), 0, "nothing reached the blocked address");
        assertEq(pool.claimableAssets(alice), 0);
        assertEq(pool.totalClaimableAssets(), 0);
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), 0, "pool emptied exactly");
        _assertHeldBacked();
    }

    /// Redirecting to the user itself (once the asset unblocked it) is the same as the user's claim.
    function test_redirect_toTheUserItself() public {
        (uint256 lpHeld, uint256 ppHeld) = _seedHeldInBothPools();
        vm.clearMockedCalls();
        uint256 aliceBefore = mockUsdc.balanceOf(alice);
        vm.prank(admin);
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, alice);
        assertEq(mockUsdc.balanceOf(alice) - aliceBefore, lpHeld + ppHeld);
        _assertHeldBacked();
    }

    // A recipient that is a protocol contract (this pool's contracts, any registered lending pool, the manager, the
    // fixed term deposit contract, the clearing coordinator) is rejected before any state changes: the assets would
    // be stranded there.

    function _expectInvalidRecipientRevert(address recipient) internal {
        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(ILendingPoolManager.InvalidHeldAssetsRecipient.selector, lpd.lendingPool, recipient)
        );
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, recipient);
    }

    function test_redirect_toProtocolContractReverts() public {
        (uint256 lpHeld, uint256 ppHeld) = _seedHeldInBothPools();
        uint256 lpCash = mockUsdc.balanceOf(lpd.lendingPool);
        uint256 ppCash = mockUsdc.balanceOf(lpd.pendingPool);

        _expectInvalidRecipientRevert(lpd.lendingPool);
        _expectInvalidRecipientRevert(lpd.pendingPool);
        _expectInvalidRecipientRevert(address(lendingPoolManager));
        _expectInvalidRecipientRevert(address(fixedTermDeposit));
        _expectInvalidRecipientRevert(address(clearingCoordinator));
        for (uint256 i; i < lpd.tranches.length; ++i) {
            _expectInvalidRecipientRevert(lpd.tranches[i]);
        }

        assertEq(pool.claimableAssets(alice), lpHeld, "pool balance kept");
        assertEq(pendingPool.claimableAssets(alice), ppHeld, "pending balance kept");
        assertEq(pool.totalClaimableAssets(), lpHeld, "pool total held kept");
        assertEq(pendingPool.totalClaimableAssets(), ppHeld, "pending total held kept");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), lpCash, "pool cash kept");
        assertEq(mockUsdc.balanceOf(lpd.pendingPool), ppCash, "pending cash kept");
        _assertHeldBacked();

        // a valid recipient still works afterwards
        vm.prank(admin);
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, FRESH_RECIPIENT);
        assertEq(mockUsdc.balanceOf(FRESH_RECIPIENT), lpHeld + ppHeld);
    }

    /// Any registered lending pool is rejected, not only the one the assets are held in.
    function test_redirect_toAnotherRegisteredLendingPoolReverts() public {
        (uint256 lpHeld, uint256 ppHeld) = _seedHeldInBothPools();
        LendingPoolDeployment memory other = _createDefaultLendingPool();

        _expectInvalidRecipientRevert(other.lendingPool);
        assertEq(pool.claimableAssets(alice), lpHeld, "pool balance kept");
        assertEq(pendingPool.claimableAssets(alice), ppHeld, "pending balance kept");
        assertEq(mockUsdc.balanceOf(other.lendingPool), 0, "other pool received nothing");
    }

    /// Partial failure: the lending-pool part pays, the pending-pool part reverts. The whole call reverts and nothing
    /// moves, for the lender's claim and for the redirect.
    function test_claim_partialFailureRevertsWhole() public {
        (uint256 lpHeld, uint256 ppHeld) = _seedHeldInBothPools();
        vm.clearMockedCalls();
        vm.mockCallRevert(
            address(mockUsdc), abi.encodeWithSelector(IERC20.transfer.selector, alice, ppHeld), "Blacklisted"
        );
        uint256 aliceBefore = mockUsdc.balanceOf(alice);
        uint256 lpCash = mockUsdc.balanceOf(lpd.lendingPool);
        uint256 ppCash = mockUsdc.balanceOf(lpd.pendingPool);

        vm.prank(alice);
        vm.expectRevert(bytes("Blacklisted"));
        lendingPoolManager.claimAssets(lpd.lendingPool);

        assertEq(mockUsdc.balanceOf(alice), aliceBefore, "nothing paid");
        assertEq(pool.claimableAssets(alice), lpHeld, "pool balance kept");
        assertEq(pendingPool.claimableAssets(alice), ppHeld, "pending balance kept");
        assertEq(pool.totalClaimableAssets(), lpHeld, "pool total kept");
        assertEq(pendingPool.totalClaimableAssets(), ppHeld, "pending total kept");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), lpCash, "pool cash kept");
        assertEq(mockUsdc.balanceOf(lpd.pendingPool), ppCash, "pending cash kept");
    }

    function test_redirect_partialFailureRevertsWhole() public {
        (uint256 lpHeld, uint256 ppHeld) = _seedHeldInBothPools();
        vm.mockCallRevert(
            address(mockUsdc), abi.encodeWithSelector(IERC20.transfer.selector, FRESH_RECIPIENT, ppHeld), "Blacklisted"
        );
        uint256 lpCash = mockUsdc.balanceOf(lpd.lendingPool);
        uint256 ppCash = mockUsdc.balanceOf(lpd.pendingPool);

        vm.prank(admin);
        vm.expectRevert(bytes("Blacklisted"));
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, FRESH_RECIPIENT);

        assertEq(mockUsdc.balanceOf(FRESH_RECIPIENT), 0, "nothing paid");
        assertEq(pool.claimableAssets(alice), lpHeld, "pool balance kept");
        assertEq(pendingPool.claimableAssets(alice), ppHeld, "pending balance kept");
        assertEq(pool.totalClaimableAssets(), lpHeld, "pool total kept");
        assertEq(pendingPool.totalClaimableAssets(), ppHeld, "pending total kept");
        assertEq(mockUsdc.balanceOf(lpd.lendingPool), lpCash, "pool cash kept");
        assertEq(mockUsdc.balanceOf(lpd.pendingPool), ppCash, "pending cash kept");
    }

    /// The recipient checks come before the held-balance check: zero first, then the protocol contracts.
    function test_redirect_recipientChecksOrder() public {
        _seedSenior();
        _expectInvalidRecipientRevert(lpd.lendingPool);
        _expectInvalidRecipientRevert(address(lendingPoolManager));
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSignature("ConfigurationAddressZero()"));
        lendingPoolManager.redirectHeldAssets(lpd.lendingPool, alice, address(0));
    }
}

// ――――――――――――――――――――― low-level payout behaviour ―――――――――――――――――――――

/// @dev Every holder holds a large balance: the mocks below only model how `transfer` fails, and the payout path
/// reads the paying contract's balance first (REFIX-1: a payout must be backed by cash not held for anyone else).
abstract contract LargeBalanceMock {
    function balanceOf(address) external pure returns (uint256) {
        return 1e30;
    }
}

contract RevertingToken is LargeBalanceMock {
    function transfer(address, uint256) external pure returns (bool) {
        revert("blocked");
    }
}

contract GasBurningToken is LargeBalanceMock {
    function transfer(address, uint256) external pure returns (bool) {
        while (true) {}
        return true;
    }
}

/// @dev Reverts with a huge revert reason: the caller must not copy it.
contract ReturnBombToken is LargeBalanceMock {
    function transfer(address, uint256) external pure returns (bool) {
        assembly {
            revert(0, 200000)
        }
    }
}

contract NoReturnToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }
}

contract ShortReturnToken is LargeBalanceMock {
    function transfer(address, uint256) external pure {
        assembly {
            mstore(0, 0x0100000000000000000000000000000000000000000000000000000000000000)
            return(0, 1)
        }
    }
}

/// @dev Stablecoin-like implementation (blocklist check, balance writes) used behind `DelegatingProxy`.
contract BlocklistTokenImpl {
    mapping(address => uint256) public balanceOf;
    mapping(address => bool) public blocked;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setBlocked(address account, bool isBlocked) external {
        blocked[account] = isBlocked;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(!blocked[msg.sender] && !blocked[to], "blocked");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev Minimal delegating proxy, as in front of USDC: a nested frame that keeps 1/64 of the gas back.
contract DelegatingProxy {
    address internal immutable _impl;

    constructor(address impl) {
        _impl = impl;
    }

    fallback() external {
        address impl = _impl;
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
            return(0, returndatasize())
        }
    }
}

contract ClaimableAssetsHarness is ClaimableAssets {
    mapping(address => uint256) internal _held;
    uint256 internal _heldTotal;

    constructor(address asset) AssetFunctionsBase(asset) {}

    function claimAssets(address user, address recipient) external returns (uint256) {
        return _claimHeldAssets(user, recipient);
    }

    function pay(address user, uint256 amount) external {
        _payOrHoldAssets(user, amount);
    }

    function minPayoutGas() external pure returns (uint256) {
        return MIN_PAYOUT_GAS;
    }

    function _claimableAssetsStorage() internal view override returns (mapping(address => uint256) storage) {
        return _held;
    }

    function _totalClaimableAssets() internal view override returns (uint256) {
        return _heldTotal;
    }

    function _setTotalClaimableAssets(uint256 total) internal override {
        _heldTotal = total;
    }
}

contract ClaimableAssetsLowLevelTest is Test {
    address internal constant USER = address(0xBEEF);

    function test_revertingToken_heldWithoutRevert() public {
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(new RevertingToken()));
        h.pay(USER, 5);
        assertEq(h.claimableAssets(USER), 5);
    }

    function test_returnBomb_heldCheaply() public {
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(new ReturnBombToken()));
        uint256 gasBefore = gasleft();
        h.pay(USER, 5);
        uint256 used = gasBefore - gasleft();
        assertEq(h.claimableAssets(USER), 5);
        // copying 200 KB of return data (another ~95k gas of memory) would cost far more than this
        assertLt(used, 2_000_000, "return data was not copied");
    }

    function test_noReturnToken_success() public {
        NoReturnToken token = new NoReturnToken();
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(token));
        token.mint(address(h), 5);
        h.pay(USER, 5);
        assertEq(h.claimableAssets(USER), 0);
        assertEq(token.balanceOf(USER), 5);
    }

    function test_shortReturnData_isFailure() public {
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(new ShortReturnToken()));
        h.pay(USER, 5);
        assertEq(h.claimableAssets(USER), 5);
    }

    /// @dev An asset without code has no readable balance, so no payout can be backed: the payout reverts before the
    /// transfer and nothing is held (REFIX-1). Before, it was held without any cash behind it.
    function test_assetWithoutCode_reverts() public {
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(0x1234));
        vm.expectRevert();
        h.pay(USER, 5);
        assertEq(h.claimableAssets(USER), 0);
        assertEq(h.totalClaimableAssets(), 0);
    }

    /// @dev REFIX-1: a payout above the contract's balance is never held without cash behind it.
    function test_unbackedPayout_revertsNotHeld() public {
        BlocklistTokenImpl token = new BlocklistTokenImpl();
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(token));
        token.mint(address(h), 4);
        vm.expectRevert(abi.encodeWithSelector(IClaimableAssets.InsufficientFreeAssets.selector, 5, 4));
        h.pay(USER, 5);
        assertEq(h.totalClaimableAssets(), 0);
    }

    /// @dev REFIX-1: cash held for one lender cannot pay (or back a hold for) another lender; the total follows every
    /// hold and claim.
    function test_heldCash_notSpentForAnotherLender() public {
        BlocklistTokenImpl token = new BlocklistTokenImpl();
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(token));
        address other = address(0xCAFE);
        token.mint(address(h), 10);
        token.setBlocked(USER, true);
        h.pay(USER, 7); // held
        assertEq(h.claimableAssets(USER), 7);
        assertEq(h.totalClaimableAssets(), 7);

        vm.expectRevert(abi.encodeWithSelector(IClaimableAssets.InsufficientFreeAssets.selector, 4, 3));
        h.pay(other, 4); // would be paid from the held 7
        h.pay(other, 3); // the free part only
        assertEq(token.balanceOf(other), 3);
        assertEq(token.balanceOf(address(h)), 7);

        h.claimAssets(USER, other);
        assertEq(h.totalClaimableAssets(), 0);
        assertEq(token.balanceOf(address(h)), 0);
    }

    function test_zeroAmount_noCallNoHold() public {
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(new RevertingToken()));
        h.pay(USER, 0);
        assertEq(h.claimableAssets(USER), 0);
    }

    /// @dev A transfer that runs out of gas reverts the payout instead of being recorded as failed, so the caller
    /// of the clearing cannot turn payouts into held balances by choosing a low gas limit.
    function test_outOfGas_reverts() public {
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(new GasBurningToken()));
        vm.expectRevert(IClaimableAssets.AssetTransferOutOfGas.selector);
        h.pay{gas: 500_000}(USER, 5);
        assertEq(h.claimableAssets(USER), 0);
    }

    /// @dev Below the gas floor no transfer is attempted and nothing is held.
    function test_gasFloor_revertsBelowFloor() public {
        NoReturnToken token = new NoReturnToken();
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(token));
        token.mint(address(h), 5);
        uint256 floor = h.minPayoutGas();
        vm.expectRevert(IClaimableAssets.AssetTransferOutOfGas.selector);
        h.pay{gas: floor - 1}(USER, 5);
        assertEq(h.claimableAssets(USER), 0);
        assertEq(token.balanceOf(USER), 0);
    }

    /// @dev Proxied token (nested frame): for every caller gas limit, the payout is either made or the call reverts;
    /// a gas-starved payout is never held.
    function test_proxiedToken_gasStarvedPayoutNeverHeld() public {
        BlocklistTokenImpl impl = new BlocklistTokenImpl();
        DelegatingProxy proxy = new DelegatingProxy(address(impl));
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(proxy));
        BlocklistTokenImpl(address(proxy)).mint(address(h), 1e30);

        uint256 paid;
        uint256 reverted;
        for (uint256 g = 20_000; g <= 400_000; g += 2_500) {
            address recipient = address(uint160(0x10000 + g)); // fresh recipient: cold, zero-to-non-zero write
            (bool ok,) = address(h).call{gas: g}(abi.encodeCall(ClaimableAssetsHarness.pay, (recipient, 5)));
            assertEq(h.claimableAssets(recipient), 0, "gas-starved payout held");
            if (ok) {
                assertEq(BlocklistTokenImpl(address(proxy)).balanceOf(recipient), 5, "succeeded without paying");
                ++paid;
            } else {
                ++reverted;
            }
        }
        assertGt(paid, 0);
        assertGt(reverted, 0);
    }

    /// @dev Proxied token with a real recipient failure and enough gas: the payout is held, not reverted.
    function test_proxiedToken_blockedRecipientHeld() public {
        BlocklistTokenImpl impl = new BlocklistTokenImpl();
        DelegatingProxy proxy = new DelegatingProxy(address(impl));
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(proxy));
        BlocklistTokenImpl(address(proxy)).mint(address(h), 5);
        vm.store(address(proxy), keccak256(abi.encode(USER, uint256(1))), bytes32(uint256(1))); // blocked[USER]

        h.pay{gas: 300_000}(USER, 5);
        assertEq(h.claimableAssets(USER), 5);
    }

    function test_claim_revertsOnFailedTransferAndKeepsBalance() public {
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(new RevertingToken()));
        h.pay(USER, 5);
        vm.expectRevert(bytes("blocked"));
        h.claimAssets(USER, USER);
        assertEq(h.claimableAssets(USER), 5);
    }

    function test_claim_nothingHeldReturnsZero() public {
        ClaimableAssetsHarness h = new ClaimableAssetsHarness(address(new RevertingToken()));
        assertEq(h.claimAssets(USER, address(0)), 0);
    }
}
