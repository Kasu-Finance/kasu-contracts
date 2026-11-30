// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/access/IAccessControl.sol";
import "../_utils/LockingTestUtils.sol";
import "../../shared/SigUtilsERC20.sol";
import "../../../src/locking/KSULockBonus.sol";
import "../../../src/locking/interfaces/IKSULocking.sol";
import "../../../src/core/Constants.sol";
import "../../../src/shared/access/Roles.sol";

contract KSULockingTest is LockingTestUtils {
    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();

        vm.prank(admin);
        _KSULocking.setCanSetFeeRecipient(admin, true);
    }

    function test_addLockPeriod_WhenNotAdmin_ShouldRevert() public {
        hoax(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN)
        );
        _KSULocking.addLockPeriod(lockPeriod30, lockMultiplier30, ksuBonusMultiplier30);
    }

    function testAddLockPeriod_WhenExists_ShouldRevert() public {
        vm.expectRevert(abi.encodeWithSelector(IKSULocking.LockPeriodAlreadyExists.selector, lockPeriod30));
        vm.prank(admin);
        _KSULocking.addLockPeriod(lockPeriod30, lockMultiplier30, ksuBonusMultiplier30);
    }

    function test_setFeeRecipient() public {
        // ARRANGE
        address feeRecipientSetter = address(0xFEEeEeeEEEEeeEEEeeEEeeEEEeEeeeEeEeeeeEEe);
        uint256 aliceLockAmount = 100 ether;
        _lock(alice, aliceLockAmount, lockPeriod720);

        // ASSERT
        assertFalse(_KSULocking.isFeeRecipientEnabled(alice));
        assertEq(_KSULocking.eligibleRKSUForFees(), 0);

        // ACT / ASSERT

        vm.startPrank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN)
        );
        _KSULocking.setCanSetFeeRecipient(feeRecipientSetter, true);

        startHoax(feeRecipientSetter);
        vm.expectRevert(abi.encodeWithSelector(IKSULocking.AddressCannotSetFeeRecipient.selector, feeRecipientSetter));
        _KSULocking.enableFeesForUser(alice);

        vm.expectRevert(abi.encodeWithSelector(IKSULocking.AddressCannotSetFeeRecipient.selector, feeRecipientSetter));
        _KSULocking.disableFeesForUser(alice);

        vm.startPrank(admin);
        _KSULocking.setCanSetFeeRecipient(feeRecipientSetter, true);

        vm.startPrank(feeRecipientSetter);
        _KSULocking.enableFeesForUser(alice);

        // ASSERT
        assertTrue(_KSULocking.isFeeRecipientEnabled(alice));
        assertEq(_KSULocking.eligibleRKSUForFees(), aliceLockAmount);

        // ACT
        vm.startPrank(feeRecipientSetter);
        _KSULocking.disableFeesForUser(alice);

        // ASSERT
        assertFalse(_KSULocking.isFeeRecipientEnabled(alice));
        assertEq(_KSULocking.eligibleRKSUForFees(), 0);
    }

    function test_emitFees() public {
        // ARRANGE
        uint256 rewardAmount = 100 * 1e6;

        // Need eligible holders for emitFees to succeed (M-01 fix)
        _lock(alice, 50 ether, lockPeriod30);
        vm.prank(admin);
        _KSULocking.enableFeesForUser(alice);
        // fees go only to fee shares that are active (past the warm-up) at the emission (REFIX-4)
        skip(8 days);

        // ACT / ASSERT
        vm.startPrank(admin);
        mockUsdc.approve(address(_KSULocking), rewardAmount);
        vm.expectEmit(true, false, false, true, address(_KSULocking));
        emit IKSULocking.FeesEmitted(address(admin), rewardAmount);
        deal(address(mockUsdc), admin, rewardAmount, true);
        _KSULocking.emitFees(rewardAmount);
        vm.stopPrank();

        // ASSERT
        assertEq(mockUsdc.balanceOf(address(_KSULocking)), rewardAmount);

        vm.startPrank(alice);
        deal(address(mockUsdc), alice, rewardAmount, true);
        vm.expectRevert(abi.encodeWithSelector(IKSULocking.AddressCannotEmitFees.selector, alice));
        _KSULocking.emitFees(rewardAmount);
    }

    function test_lockDetails() public {
        // ACT
        LockPeriodDetails memory lockPeriodDetails30 = _KSULocking.lockDetails(lockPeriod30);
        LockPeriodDetails memory lockPeriodDetails180 = _KSULocking.lockDetails(lockPeriod180);
        LockPeriodDetails memory lockPeriodDetails360 = _KSULocking.lockDetails(lockPeriod360);
        LockPeriodDetails memory lockPeriodDetails720 = _KSULocking.lockDetails(lockPeriod720);

        // ASSERT
        assertEq(lockPeriodDetails30.rKSUMultiplier, lockMultiplier30);
        assertEq(lockPeriodDetails30.ksuBonusMultiplier, ksuBonusMultiplier30);
        assertEq(lockPeriodDetails30.isActive, true);

        assertEq(lockPeriodDetails180.rKSUMultiplier, lockMultiplier180);
        assertEq(lockPeriodDetails180.ksuBonusMultiplier, ksuBonusMultiplier180);
        assertEq(lockPeriodDetails180.isActive, true);

        assertEq(lockPeriodDetails360.rKSUMultiplier, lockMultiplier360);
        assertEq(lockPeriodDetails360.ksuBonusMultiplier, ksuBonusMultiplier360);
        assertEq(lockPeriodDetails360.isActive, true);

        assertEq(lockPeriodDetails720.rKSUMultiplier, lockMultiplier720);
        assertEq(lockPeriodDetails720.ksuBonusMultiplier, ksuBonusMultiplier720);
        assertEq(lockPeriodDetails720.isActive, true);
    }

    function test_lock() public {
        // ARRANGE
        uint256 aliceLockAmount = 100 ether;

        // ACT / ASSERT
        uint256 aliceExpectedRksuAmount = aliceLockAmount * lockMultiplier30 / FULL_PERCENT;
        startHoax(alice);
        _ksu.approve(address(_KSULocking), aliceLockAmount);
        vm.expectEmit(true, true, true, true, address(_KSULocking));
        emit IKSULocking.UserLocked(address(alice), 0, lockPeriod30, aliceLockAmount, 0 ether, aliceExpectedRksuAmount);
        deal(address(_ksu), alice, aliceLockAmount, true);
        _KSULocking.lock(aliceLockAmount, lockPeriod30);

        // ASSERT
        assertEq(_ksu.balanceOf(address(_KSULocking)), aliceLockAmount);
        assertEq(_KSULocking.balanceOf(alice), aliceExpectedRksuAmount);
    }

    function test_lock_testReverts() public {
        // ARRANGE
        uint256 aliceLockAmount = 100 ether;

        startHoax(alice);
        _ksu.approve(address(_KSULocking), aliceLockAmount);
        deal(address(_ksu), alice, aliceLockAmount, true);

        // ACT / ASSERT

        vm.expectRevert(abi.encodeWithSelector(IKSULocking.LockPeriodNotSupported.selector, lockPeriod30 + 1));
        _KSULocking.lock(aliceLockAmount, lockPeriod30 + 1);

        vm.expectRevert(abi.encodeWithSelector(IKSULocking.LockAmountShouldBeMoreThanZero.selector));
        _KSULocking.lock(0, lockPeriod30);
    }

    function test_lockWithPermit() public {
        // ARRANGE
        SigUtilsERC20 sigUtilsERC20 = new SigUtilsERC20(_ksu.DOMAIN_SEPARATOR());

        uint256 lockAmount = 100 ether;
        uint256 deadline = 1 days;
        uint256 userPrivateKey = 0xA11CE;
        address user = vm.addr(userPrivateKey);
        deal(address(_ksu), user, 1000 ether, true);

        // ACT
        SigUtilsERC20.Permit memory permit = SigUtilsERC20.Permit({
            owner: user, spender: address(_KSULocking), value: lockAmount, nonce: _ksu.nonces(user), deadline: deadline
        });

        bytes32 digest = sigUtilsERC20.getTypedDataHash(permit);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userPrivateKey, digest);

        hoax(user);
        _KSULocking.lockWithPermit(
            lockAmount, lockPeriod30, ERC20PermitPayload({value: lockAmount, deadline: deadline, v: v, r: r, s: s})
        );

        // ASSERT
        assertEq(_ksu.balanceOf(address(_KSULocking)), lockAmount);
        assertEq(_KSULocking.balanceOf(user), lockAmount * lockMultiplier30 / FULL_PERCENT);
    }

    function test_lockWithBonusKSU() public {
        // ARRANGE
        _KSULockBonus = _deployKSULockBonus();
        vm.prank(admin);
        _KSULocking.setKSULockBonus(address(_KSULockBonus));
        _addBonusKSU(1000 ether);

        // ACT / ASSERT
        uint256 aliceLockAmount = 100 ether;
        uint256 expectedAliceBaseKSULockAmount = 100 ether;
        uint256 expectedAliceBonusKSULockAmount = 10 ether;

        uint256 aliceExpectedLockedRKSUAmount =
            (expectedAliceBaseKSULockAmount + expectedAliceBonusKSULockAmount) * lockMultiplier180 / FULL_PERCENT;

        vm.startPrank(alice);
        _ksu.approve(address(_KSULocking), aliceLockAmount);
        vm.expectEmit(true, true, true, true, address(_KSULocking));
        emit IKSULocking.UserLocked(
            address(alice),
            0,
            lockPeriod180,
            expectedAliceBaseKSULockAmount,
            expectedAliceBonusKSULockAmount,
            aliceExpectedLockedRKSUAmount
        );
        deal(address(_ksu), alice, aliceLockAmount, true);
        _KSULocking.lock(aliceLockAmount, lockPeriod180);
        vm.stopPrank();

        uint256 bobLockAmount = 200 ether;
        uint256 expectedBobBaseKSULockAmount = 200 ether;
        uint256 expectedBobBonusKSULockAmount = 50 ether;

        uint256 bobExpectedLockedRKSUAmount =
            (expectedBobBaseKSULockAmount + expectedBobBonusKSULockAmount) * lockMultiplier360 / FULL_PERCENT;
        vm.startPrank(bob);
        _ksu.approve(address(_KSULocking), bobLockAmount);
        vm.expectEmit(true, true, true, true, address(_KSULocking));
        emit IKSULocking.UserLocked(
            address(bob),
            0,
            lockPeriod360,
            expectedBobBaseKSULockAmount,
            expectedBobBonusKSULockAmount,
            bobExpectedLockedRKSUAmount
        );
        deal(address(_ksu), bob, bobLockAmount, true);
        _KSULocking.lock(bobLockAmount, lockPeriod360);
        vm.stopPrank();

        // ASSERT

        assertEq(_KSULocking.balanceOf(alice), aliceExpectedLockedRKSUAmount);

        assertEq(
            _ksu.balanceOf(address(_KSULocking)),
            expectedBobBaseKSULockAmount + expectedBobBonusKSULockAmount + expectedAliceBaseKSULockAmount
                + expectedAliceBonusKSULockAmount
        );
        assertEq(_KSULocking.balanceOf(bob), bobExpectedLockedRKSUAmount);
    }

    function test_lockRewards() public {
        // ARRANGE
        uint256 rewardAmount = 100 * 1e6;
        uint256 aliceLockAmount = 200 ether;

        vm.prank(admin);
        _KSULocking.enableFeesForUser(alice);

        _lock(alice, aliceLockAmount, lockPeriod30);
        _warmUpLocks();
        _emitFees(rewardAmount);

        // ASSERT
        assertEq(_ksu.balanceOf(address(_KSULocking)), aliceLockAmount);
        assertEq(mockUsdc.balanceOf(address(_KSULocking)), rewardAmount);

        // ACT
        vm.startPrank(alice);
        vm.expectEmit();
        emit IKSULocking.FeesClaimed(address(alice), rewardAmount);
        _KSULocking.claimFees();
        vm.stopPrank();

        // ASSERT
        assertApproxEqAbs(mockUsdc.balanceOf(address(_KSULocking)), 0, 1);
        assertApproxEqAbs(mockUsdc.balanceOf(address(alice)), rewardAmount, 1);
    }

    function test_lockRewardsForTwoUsersOneDeposit() public {
        // ARRANGE
        uint256 rewardAmount = 100 * 1e6;
        uint256 aliceLockAmount = 100 ether;
        uint256 bobLockAmount = 300 ether;

        vm.startPrank(admin);
        _KSULocking.enableFeesForUser(alice);
        _KSULocking.enableFeesForUser(bob);

        _lock(alice, aliceLockAmount, lockPeriod30);
        _lock(bob, bobLockAmount, lockPeriod30);
        _lock(carol, 100 ether, lockPeriod30);
        _warmUpLocks();
        _emitFees(rewardAmount);

        // ACT
        _claimFees(alice);
        _claimFees(bob);

        // ASSERT
        assertApproxEqAbs(mockUsdc.balanceOf(address(alice)), 25 * 1e6, 1);
        assertApproxEqAbs(mockUsdc.balanceOf(address(bob)), 75 * 1e6, 1);
        assertEq(mockUsdc.balanceOf(address(carol)), 0);
    }

    function test_lockRewardsForTwoUsersMultipleDepositsAndUserJoiningLater() public {
        // ARRANGE
        uint256 reward1Amount = 100 * 1e6;
        uint256 aliceLockAmountDeposit1 = 100 ether;
        uint256 bobLockAmountDeposit1 = 300 ether;

        vm.startPrank(admin);
        _KSULocking.enableFeesForUser(alice);
        _KSULocking.enableFeesForUser(bob);

        _lock(alice, aliceLockAmountDeposit1, lockPeriod30);
        _lock(bob, bobLockAmountDeposit1, lockPeriod30);
        _lock(carol, 100 ether, lockPeriod30);
        _warmUpLocks();
        _emitFees(reward1Amount);

        uint256 reward2Amount = 1000 * 1e6;
        uint256 aliceLockAmountDeposit2 = 200 ether;
        uint256 bobLockAmountDeposit2 = 200 ether;

        vm.startPrank(admin);
        _KSULocking.enableFeesForUser(carol);

        _lock(alice, aliceLockAmountDeposit2, lockPeriod30);
        _lock(bob, bobLockAmountDeposit2, lockPeriod30);
        _lock(carol, 100 ether, lockPeriod30);
        _warmUpLocks();
        _emitFees(reward2Amount);

        // ACT
        vm.prank(alice);
        _KSULocking.claimFees();
        vm.prank(bob);
        _KSULocking.claimFees();
        vm.prank(carol);
        _KSULocking.claimFees();

        // ASSERT
        assertApproxEqAbs(mockUsdc.balanceOf(address(alice)), 25 * 1e6 + 300 * 1e6, 1);
        assertApproxEqAbs(mockUsdc.balanceOf(address(bob)), 75 * 1e6 + 500 * 1e6, 1);
        assertApproxEqAbs(mockUsdc.balanceOf(address(carol)), 200 * 1e6, 1);
    }

    function test_unlock1() public {
        // ARRANGE
        uint256 reward1Amount = 100 * 1e6;
        uint256 aliceLockAmountDeposit1 = 100 ether;

        uint256 lockId = _lock(alice, aliceLockAmountDeposit1, lockPeriod30);
        vm.prank(admin);
        _KSULocking.enableFeesForUser(alice);
        _warmUpLocks();
        _emitFees(reward1Amount);

        skip(lockPeriod30);

        // ACT / ASSERT
        vm.startPrank(alice);

        UserLock memory aliceLock = _KSULocking.userLock(alice, lockId);
        uint256 aliceRKsu = _KSULocking.balanceOf(alice);

        vm.expectRevert(abi.encodeWithSelector(IKSULocking.UnlockAmountShouldBeMoreThanZero.selector));
        _KSULocking.unlock(0, lockId);

        vm.expectRevert(
            abi.encodeWithSelector(
                IKSULocking.UserUnlockAmountTooHigh.selector, lockId, aliceLock.amount, aliceLock.amount + 1
            )
        );
        _KSULocking.unlock(aliceLock.amount + 1, lockId);

        // do full unlock
        vm.expectEmit(true, true, false, true, address(_KSULocking));
        emit IKSULocking.UserUnlocked(address(alice), lockId, aliceLock.amount, aliceRKsu);
        _KSULocking.unlock(aliceLock.amount, lockId);

        vm.expectRevert(abi.encodeWithSelector(IKSULocking.InvalidUserDeposit.selector, lockId));
        _KSULocking.unlock(aliceLock.amount, lockId);
        vm.stopPrank();
    }

    function test_unlockWhenNotExpired_ShouldRevert() public {
        // ARRANGE
        uint256 aliceLockAmountDeposit = 100 ether;

        uint256 lockId = _lock(alice, aliceLockAmountDeposit, lockPeriod30);

        // ACT / ASSERT
        uint256 aliceUnlockAmount = 80 ether;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IKSULocking.DepositLocked.selector, lockId));
        _KSULocking.unlock(aliceUnlockAmount, 0);
    }

    function test_unlockForTwoUsers() public {
        // ARRANGE
        uint256 reward1Amount = 100 * 1e6;
        uint256 aliceLockAmountDeposit = 100 ether;
        uint256 bobLockAmountDeposit = 300 ether;

        _lock(alice, aliceLockAmountDeposit, lockPeriod30);
        _lock(bob, bobLockAmountDeposit, lockPeriod30);
        vm.startPrank(admin);
        _KSULocking.enableFeesForUser(alice);
        _KSULocking.enableFeesForUser(bob);
        vm.stopPrank();
        _warmUpLocks();
        _emitFees(reward1Amount);

        skip(lockPeriod30);

        // ACT
        _unlock(alice, 80 ether, 0);
        _unlock(bob, 220 ether, 0);

        // ASSERT
        assertApproxEqAbs(_KSULocking.balanceOf(alice), 20 ether * lockMultiplier30 / FULL_PERCENT, 1);
        assertApproxEqAbs(_KSULocking.balanceOf(bob), 80 ether * lockMultiplier30 / FULL_PERCENT, 1);
    }

    function test_rewards() public {
        // ARRANGE
        vm.startPrank(admin);
        _KSULocking.enableFeesForUser(alice);
        _KSULocking.enableFeesForUser(bob);

        uint256 reward1Amount = 100 * 1e6;
        uint256 aliceLockAmountDeposit1 = 100 ether;
        uint256 bobLockAmountDeposit1 = 300 ether;

        _lock(alice, aliceLockAmountDeposit1, lockPeriod30);
        _lock(bob, bobLockAmountDeposit1, lockPeriod30);
        _warmUpLocks();
        _emitFees(reward1Amount);

        uint256 reward2Amount = 50 * 1e6;
        uint256 aliceLockAmountDeposit2 = 200 ether;
        uint256 bobLockAmountDeposit2 = 200 ether;

        // ACT
        _lock(alice, aliceLockAmountDeposit2, lockPeriod30);
        _lock(bob, bobLockAmountDeposit2, lockPeriod30);
        _warmUpLocks();
        _emitFees(reward2Amount);

        // ASSERT
        vm.startPrank(alice);
        assertApproxEqAbs(_KSULocking.rewards(alice), 25 * 1e6 + 1875 * 1e4, 1);
        vm.stopPrank();
        vm.startPrank(bob);
        assertApproxEqAbs(_KSULocking.rewards(bob), 75 * 1e6 + 3125 * 1e4, 1);
        vm.stopPrank();
    }

    function test_emergencyWithdraw() public {
        // ARRANGE
        uint256 alice_lockId_1 = _lock(alice, 100 ether, lockPeriod30);
        uint256 alice_lockId_2 = _lock(alice, 200 ether, lockPeriod30);
        uint256 bob_lockId_1 = _lock(bob, 300 ether, lockPeriod30);
        uint256 bob_lockId_2 = _lock(bob, 200 ether, lockPeriod30);
        uint256 carol_lockId_1 = _lock(carol, 50 ether, lockPeriod30);
        uint256 david_lockId_1 = _lock(david, 500 ether, lockPeriod30);

        // ACT
        EmergencyWithdrawInput[] memory emergencyWithdrawInput = new EmergencyWithdrawInput[](4);

        emergencyWithdrawInput[0] = EmergencyWithdrawInput(alice, alice_lockId_1, 40 ether);
        emergencyWithdrawInput[1] = EmergencyWithdrawInput(alice, alice_lockId_2, 100 ether);
        emergencyWithdrawInput[3] = EmergencyWithdrawInput(bob, bob_lockId_2, 100 ether);
        emergencyWithdrawInput[2] = EmergencyWithdrawInput(david, david_lockId_1, 500 ether);

        vm.prank(admin);
        _KSULocking.emergencyWithdraw(emergencyWithdrawInput, user10);

        // ASSERT
        assertEq(_ksu.balanceOf(user10), 740 ether);

        assertEq(_ksu.balanceOf(address(_KSULocking)), 610 ether);

        assertEq(_KSULocking.userLock(alice, alice_lockId_1).amount, 60 ether);
        assertEq(_KSULocking.userLock(alice, alice_lockId_2).amount, 100 ether);
        assertEq(_KSULocking.userLock(bob, bob_lockId_1).amount, 300 ether);
        assertEq(_KSULocking.userLock(bob, bob_lockId_2).amount, 100 ether);
        assertEq(_KSULocking.userLock(carol, carol_lockId_1).amount, 50 ether);
        assertEq(_KSULocking.userLock(david, david_lockId_1).amount, 0);
    }

    function test_rKSU_NonTransferrable() public {
        // ARRANGE
        uint256 aliceLockAmount = 100 ether;

        _lock(alice, aliceLockAmount, lockPeriod30);

        // ACT / ASSERT
        vm.expectRevert(abi.encodeWithSelector(NonTransferable.selector));
        _KSULocking.transfer(alice, 1);

        vm.expectRevert(abi.encodeWithSelector(NonTransferable.selector));
        _KSULocking.approve(alice, 1);

        vm.expectRevert(abi.encodeWithSelector(NonTransferable.selector));
        _KSULocking.transferFrom(alice, bob, 1);
    }
}
