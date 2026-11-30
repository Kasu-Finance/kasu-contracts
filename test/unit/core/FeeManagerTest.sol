// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../_utils/LendingPoolTestUtils.sol";

contract FeeManagerTest is LendingPoolTestUtils {
    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();
        __lendingPool_setUp();
    }

    function test_FeeManager() public {
        // ARRANGE
        vm.startPrank(admin);
        kasuController.grantRole(ROLE_PROTOCOL_FEE_CLAIMER, alice);

        systemVariables.setProtocolFeeReceiver(bob);
        uint256 ksuLockingBalanceBeforeFees = mockUsdc.balanceOf(address(_KSULocking));

        vm.mockCall(
            address(lendingPoolManager), abi.encodeCall(ILendingPoolManager.isLendingPool, (alice)), abi.encode(true)
        );

        // ACT1
        uint256 feeAmount = 1000 * 1e6;
        deal(address(mockUsdc), alice, feeAmount, true);
        _approve(mockUsdc, alice, address(feeManager), feeAmount);

        vm.startPrank(alice);
        feeManager.emitFees(feeAmount);

        // ASSERT1 - M-01 fix: no eligible rKSU holders, so all fees go to protocol
        assertEq(ksuLockingBalanceBeforeFees, 0);
        assertEq(mockUsdc.balanceOf(address(_KSULocking)), 0, "No fees to KSULocking when no eligible holders");
        assertEq(mockUsdc.balanceOf(address(feeManager)), feeAmount, "All fees go to protocol");

        // ACT2
        feeManager.claimProtocolFees();

        // ASSERT2
        assertEq(mockUsdc.balanceOf(address(feeManager)), 0);
        assertEq(mockUsdc.balanceOf(address(bob)), feeAmount);

        // ACT3 & ASSERT3

        vm.startPrank(bob);
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolErrors.InvalidLendingPool.selector, bob));
        feeManager.emitFees(feeAmount);
    }

    // ---------- REFIX-4: the ecosystem share goes to lockers only when active fee shares are >= the minimum ----------

    function _emitAsPool(uint256 feeAmount) internal {
        vm.mockCall(
            address(lendingPoolManager), abi.encodeCall(ILendingPoolManager.isLendingPool, (alice)), abi.encode(true)
        );
        deal(address(mockUsdc), alice, feeAmount, true);
        _approve(mockUsdc, alice, address(feeManager), feeAmount);
        vm.prank(alice);
        feeManager.emitFees(feeAmount);
    }

    function _enableFees(address user) internal {
        vm.startPrank(admin);
        _KSULocking.setCanSetFeeRecipient(admin, true);
        _KSULocking.enableFeesForUser(user);
        vm.stopPrank();
    }

    function _protocolFees() internal view returns (uint256) {
        return FeeManager(address(feeManager)).totalProtocolFeeAmount();
    }

    function test_REFIX4_onlyWarmingLock_ecosystemFeeIsProtocolFee() public {
        _enableFees(bob);
        _lock(bob, 100 ether, lockPeriod30);
        assertGt(_KSULocking.eligibleRKSUForFees(), 0, "warming shares are eligible but not active");
        _emitAsPool(1000e6);
        assertEq(mockUsdc.balanceOf(address(_KSULocking)), 0, "nothing routed to a warming lock");
        assertEq(_protocolFees(), 1000e6, "the whole fee is protocol fee");

        // after the warm-up the lock shares only fees emitted while it is active
        _warmUpLocks();
        _emitAsPool(1000e6);
        uint256 routed = mockUsdc.balanceOf(address(_KSULocking));
        assertGt(routed, 0, "routed once active");
        assertEq(_protocolFees(), 2000e6 - routed);
        assertEq(_KSULocking.rewards(bob), routed, "bob gets only the fee emitted while active");
    }

    function test_REFIX4_maturedSharesActivatedByFeeManager_routed() public {
        _enableFees(bob);
        _lock(bob, 100 ether, lockPeriod30);
        _warmUpLocks();
        assertEq(KSULocking(address(_KSULocking)).activeFeeShares(), 0, "matured but not activated yet");
        _emitAsPool(1000e6);
        assertGt(mockUsdc.balanceOf(address(_KSULocking)), 0, "the FeeManager activates matured shares first");
    }

    function test_REFIX4_dustActiveShares_ecosystemFeeIsProtocolFee() public {
        _enableFees(bob);
        _lock(bob, 100 ether, lockPeriod30); // 5 rKSU
        skip(lockPeriod30);
        _unlock(bob, 90 ether, 0); // 0.5 rKSU left
        _KSULocking.activateMaturedFeeShares();
        assertEq(KSULocking(address(_KSULocking)).activeFeeShares(), 0.5 ether);
        assertFalse(_KSULocking.canDistributeFees());
        _emitAsPool(1000e6);
        assertEq(mockUsdc.balanceOf(address(_KSULocking)), 0);
        assertEq(_protocolFees(), 1000e6);
    }

    // ---------- L-FEE1: with an ecosystem fee of 0, KSULocking.emitFees is never called ----------

    /// Fee sharing off, an active fee-share holder (so `canDistributeFees()` is true), and FeeManager no longer an
    /// allowed emitter: emission still succeeds, the whole fee is protocol fee, and KSULocking.emitFees is not called.
    function _activeLockerAndFeeSharingOff() internal {
        _enableFees(bob);
        _lock(bob, 100 ether, lockPeriod30);
        _warmUpLocks();
        _KSULocking.activateMaturedFeeShares();
        assertTrue(_KSULocking.canDistributeFees(), "setup: fees could be distributed");
        vm.startPrank(admin);
        systemVariables.setFeeRates(0, FULL_PERCENT);
        _KSULocking.setCanEmitFees(address(feeManager), false);
        vm.stopPrank();
    }

    function test_LFEE1_rateZero_emitterFlagOff_noLockingCall() public {
        _activeLockerAndFeeSharingOff();
        vm.expectCall(address(_KSULocking), abi.encodeWithSelector(IKSULocking.emitFees.selector), 0);
        _emitAsPool(1000e6);
        assertEq(_protocolFees(), 1000e6, "the whole fee is protocol fee");
        assertEq(mockUsdc.balanceOf(address(_KSULocking)), 0);
    }

    /// Whatever KSULocking.emitFees would do (here: revert for any reason), it is not reached with a zero amount.
    function test_LFEE1_rateZero_lockingEmitReverting_emissionSucceeds() public {
        _activeLockerAndFeeSharingOff();
        vm.mockCallRevert(
            address(_KSULocking), abi.encodeWithSelector(IKSULocking.emitFees.selector), abi.encode("unreachable")
        );
        _emitAsPool(1000e6);
        assertEq(_protocolFees(), 1000e6);
    }

    /// Contrast: with fee sharing on, the emitter flag still matters (unchanged behaviour).
    function test_LFEE1_rateNonZero_emitterFlagOff_reverts() public {
        _activeLockerAndFeeSharingOff();
        vm.prank(admin);
        systemVariables.setFeeRates(50_00, 50_00);
        vm.mockCall(
            address(lendingPoolManager), abi.encodeCall(ILendingPoolManager.isLendingPool, (alice)), abi.encode(true)
        );
        deal(address(mockUsdc), alice, 1000e6, true);
        _approve(mockUsdc, alice, address(feeManager), 1000e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IKSULocking.AddressCannotEmitFees.selector, address(feeManager)));
        feeManager.emitFees(1000e6);
    }

    /// A real clearing (interest applied, owed fees paid through `payOwedFees`) with fee sharing off succeeds while
    /// FeeManager is not an allowed emitter, and also while KSULocking.emitFees would revert.
    function test_LFEE1_clearing_rateZero_emitterFlagOff_and_lockingReverting() public {
        _activeLockerAndFeeSharingOff();
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        _depositFirstLossCapital(poolFundsManagerAccount, lpd.lendingPool, 1_000e6);
        _requestDeposit(alice, lpd.lendingPool, lpd.tranches[2], 10_000e6);
        _clearAll(lpd, 9_000e6);
        assertGt(ILendingPool(lpd.lendingPool).totalSupply(), 1_000e6, "setup: the deposit was accepted");
        uint256 feesBefore = _protocolFees();

        _clearAll(lpd, 0);
        assertGt(_protocolFees(), feesBefore, "fees were paid as protocol fee");

        vm.mockCallRevert(
            address(_KSULocking), abi.encodeWithSelector(IKSULocking.emitFees.selector), abi.encode("unreachable")
        );
        feesBefore = _protocolFees();
        _clearAll(lpd, 0);
        assertGt(_protocolFees(), feesBefore, "fees were paid as protocol fee");
    }

    function _clearAll(LendingPoolDeployment memory lpd, uint256 drawAmount) internal {
        uint256 epoch = clearingCoordinator.nextLendingPoolClearingEpoch(lpd.lendingPool);
        vm.warp(systemVariables.epochStartTimestamp(epoch + 1) - 1 hours);
        assertTrue(systemVariables.isClearingTime(), "setup: clearing time");
        userManager.batchCalculateUserLoyaltyLevels(type(uint256).max);
        uint256[] memory ratios = new uint256[](lpd.tranches.length);
        ratios[lpd.tranches.length - 1] = 100_00;
        _doClearing(
            poolClearingManagerAccount,
            lpd.lendingPool,
            epoch,
            type(uint256).max,
            type(uint256).max,
            ClearingConfiguration(drawAmount, ratios, 100_00, 0),
            true
        );
        skip(2 hours);
    }
}
