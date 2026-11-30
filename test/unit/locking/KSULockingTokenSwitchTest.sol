// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "../_utils/LockingTestUtils.sol";
import "../../shared/LegacyKSULocking.sol";
import "../../../src/locking/KSULockBonus.sol";
import "../../../src/locking/interfaces/IKSULocking.sol";

/**
 * @notice Token switch of a live KSULocking proxy (stage LOCKSWITCH). State before the switch is created with the
 * implementation live before the batch (`LegacyKSULocking`, 18bc1c4), as on Base. A holder of the old
 * token opens locks of every kind before the switch; afterwards none of them can obtain the new token, and none has
 * any rKSU, fee, loyalty or bonus effect. The switch is one call of constant cost, whatever locks exist.
 */
contract KSULockingTokenSwitchTest is LockingTestUtils {
    address internal holder = address(0xA11CE5);

    /// @dev A lock period with a 0 rKSU multiplier.
    uint256 internal constant ZERO_PERIOD = 1 days;

    LegacyKSULocking internal legacy;
    KSULocking internal locking;
    MockERC20Permit internal kasu;

    function setUp() public {
        vm.warp(1_700_000_000);
        __baseTestUtils_setUp();
        __locking_setUp();

        address proxy = _newLegacyProxy();
        legacy = LegacyKSULocking(proxy);
        locking = KSULocking(proxy);
        kasu = new MockERC20Permit("Kasu", "KASU", 18);
    }

    /* ========== helpers ========== */

    function _newLegacyProxy() internal returns (address proxy) {
        proxy = address(
            new TransparentUpgradeableProxy(address(new LegacyKSULocking(_kasuController)), address(proxyAdmin), "")
        );
        LegacyKSULocking l = LegacyKSULocking(proxy);
        vm.startPrank(admin);
        l.initialize(_ksu, mockUsdc);
        l.addLockPeriod(lockPeriod30, lockMultiplier30, ksuBonusMultiplier30);
        l.addLockPeriod(lockPeriod180, lockMultiplier180, ksuBonusMultiplier180);
        l.addLockPeriod(lockPeriod360, lockMultiplier360, ksuBonusMultiplier360);
        l.addLockPeriod(lockPeriod720, lockMultiplier720, ksuBonusMultiplier720);
        l.addLockPeriod(ZERO_PERIOD, 0, 0);
        l.setCanEmitFees(admin, true);
        l.setCanSetFeeRecipient(admin, true);
        vm.stopPrank();
    }

    function _proxyAdminOf(address proxy) internal view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
    }

    function _upgradeAndCall(address proxy, address impl, bytes memory data) internal {
        ProxyAdmin perProxyAdmin = _proxyAdminOf(proxy);
        vm.prank(address(proxyAdmin));
        perProxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(proxy), impl, data);
    }

    function _switchToken(address proxy) internal {
        _upgradeAndCall(
            proxy, address(new KSULocking(_kasuController)), abi.encodeCall(KSULocking.migrateKsuToken, (kasu))
        );
    }

    function _legacyLock(address proxy, address user, uint256 amount, uint256 period) internal returns (uint256 id) {
        deal(address(_ksu), user, _ksu.balanceOf(user) + amount, true);
        vm.startPrank(user);
        _ksu.approve(proxy, amount);
        id = LegacyKSULocking(proxy).lock(amount, period);
        vm.stopPrank();
    }

    function _kasuLock(address user, uint256 amount, uint256 period) internal returns (uint256 id) {
        deal(address(kasu), user, kasu.balanceOf(user) + amount, true);
        vm.startPrank(user);
        kasu.approve(address(locking), amount);
        id = locking.lock(amount, period);
        vm.stopPrank();
    }

    function _enableFees(address user) internal {
        vm.prank(admin);
        locking.enableFeesForUser(user);
    }

    function _emit(uint256 amount) internal {
        deal(address(mockUsdc), admin, amount, true);
        vm.startPrank(admin);
        mockUsdc.approve(address(locking), amount);
        locking.emitFees(amount);
        vm.stopPrank();
    }

    function _pause() internal {
        vm.prank(admin);
        KasuController(address(_kasuController)).pause();
    }

    function _unpause() internal {
        vm.prank(admin);
        KasuController(address(_kasuController)).unpause();
    }

    /// @dev The holder's locks of every kind on the old code: ids 0..5.
    function _holderLocksOfEveryKind() internal returns (uint256 remaining, uint256 legacyRKSU) {
        address p = address(legacy);
        vm.prank(admin);
        legacy.enableFeesForUser(holder);

        _legacyLock(p, holder, 100 ether, ZERO_PERIOD); // 0: zero multiplier, 0 rKSU
        _legacyLock(p, holder, 19, lockPeriod30); // 1: below the rounding floor, 0 rKSU
        _legacyLock(p, holder, 100 ether, lockPeriod30); // 2: partial unlock leaves 19 wei, 0 rKSU
        _legacyLock(p, holder, 1_000 ether, lockPeriod720); // 3: max period with rKSU
        skip(lockPeriod30);
        vm.prank(holder);
        legacy.unlock(100 ether - 19, 2);
        _legacyLock(p, holder, 3, lockPeriod720); // 4: tiny, 3 wei of rKSU
        vm.roll(block.number + 1);
        _legacyLock(p, holder, 50 ether, lockPeriod180); // 5: one block before the switch, with rKSU

        remaining = 100 ether + 19 + 19 + 1_000 ether + 3 + 50 ether;
        legacyRKSU = 1_000 ether + 3 + 12.5 ether;
        assertEq(legacy.totalSupply(), legacyRKSU);
        assertEq(legacy.eligibleRKSUForFees(), legacyRKSU);
        assertEq(_ksu.balanceOf(p), remaining);
    }

    /* ========== (a) no pre-switch lock pays the new token; (b) no effect ========== */

    function test_preSwitchLocksOfEveryKind_neverPayKasu_andCountForNothing() public {
        (uint256 remaining, uint256 legacyRKSU) = _holderLocksOfEveryKind();

        // not paused: the switch does not depend on it
        assertFalse(KasuController(address(_kasuController)).paused());
        _switchToken(address(locking));

        // (b) everything derived from the old locks counts for nothing, before any of them is touched
        assertEq(locking.ksuToken(), address(kasu));
        assertEq(locking.legacyKsuToken(), address(_ksu));
        assertEq(locking.legacyRKSUSupply(), legacyRKSU);
        assertEq(locking.totalSupply(), 0);
        assertEq(locking.balanceOf(holder), 0);
        assertEq(locking.rKSUBalanceAt(holder, block.timestamp - 1), 0);
        assertEq(locking.rKSUBalanceAt(holder, block.timestamp + 30 days), 0);
        assertEq(locking.userTotalDeposits(holder), 0);
        assertEq(locking.eligibleRKSUForFees(), 0);
        assertEq(locking.activeFeeShares(), 0);
        assertFalse(locking.canDistributeFees());
        (uint256 active, uint256 warming) = locking.userFeeShares(holder);
        assertEq(active + warming, 0);
        for (uint256 id; id < 6; ++id) {
            assertTrue(locking.isLegacyLock(holder, id));
            assertEq(locking.lockFeeShares(holder, id), 0);
        }
        assertFalse(locking.isLegacyLock(holder, 6));

        // a real user locks in the new token
        _kasuLock(bob, 10_000 ether, lockPeriod30);
        assertEq(locking.totalSupply(), 500 ether);
        assertEq(kasu.balanceOf(address(locking)), 10_000 ether);

        // (a) the holder unlocks everything: old token back, no new token, the new-token principal untouched
        skip(lockPeriod720);
        vm.startPrank(holder);
        for (uint256 id; id < 6; ++id) {
            uint256 amount = locking.userLock(holder, id).amount;
            if (amount == 0) continue;
            vm.expectEmit(true, true, true, true, address(locking));
            emit IKSULocking.LegacyLockWithdrawn(holder, id, address(_ksu), amount, holder);
            locking.unlock(amount, id);
        }
        vm.stopPrank();
        assertEq(kasu.balanceOf(holder), 0);
        assertEq(_ksu.balanceOf(holder), remaining + (100 ether - 19));
        assertEq(_ksu.balanceOf(address(locking)), 0);
        assertEq(kasu.balanceOf(address(locking)), 10_000 ether);
        assertEq(locking.legacyRKSUSupply(), 0);
        assertEq(locking.totalSupply(), 500 ether);
        assertEq(locking.balanceOf(holder), 0);
        assertEq(locking.userTotalDeposits(holder), 0);
        assertEq(locking.eligibleRKSUForFees(), 0);

        // nothing more to take
        vm.startPrank(holder);
        vm.expectRevert(abi.encodeWithSelector(IKSULocking.InvalidUserDeposit.selector, 3));
        locking.unlock(1, 3);
        vm.expectRevert(stdError.indexOOBError); // no such lock id, as before
        locking.unlock(1, 6);
        vm.stopPrank();

        // the honest user is paid in full
        vm.prank(bob);
        locking.unlock(10_000 ether, 0);
        assertEq(kasu.balanceOf(bob), 10_000 ether);
    }

    function test_legacyLock_cannotOverdraw_andKeepsItsLockPeriod() public {
        uint256 id = _legacyLock(address(legacy), holder, 1_000 ether, lockPeriod720);
        _switchToken(address(locking));
        _kasuLock(bob, 5_000 ether, lockPeriod30);

        vm.startPrank(holder);
        vm.expectRevert(abi.encodeWithSelector(IKSULocking.DepositLocked.selector, id));
        locking.unlock(1, id);
        skip(lockPeriod720);
        vm.expectRevert(
            abi.encodeWithSelector(IKSULocking.UserUnlockAmountTooHigh.selector, id, 1_000 ether, 1_000 ether + 1)
        );
        locking.unlock(1_000 ether + 1, id);
        // partial unlock: the remainder stays a legacy lock
        locking.unlock(400 ether, id);
        assertTrue(locking.isLegacyLock(holder, id));
        locking.unlock(600 ether, id);
        vm.stopPrank();
        assertEq(_ksu.balanceOf(holder), 1_000 ether);
        assertEq(kasu.balanceOf(holder), 0);
        assertEq(kasu.balanceOf(address(locking)), 5_000 ether);
    }

    function test_legacyLock_emergencyWithdraw_paysOldToken_evenWhilePaused() public {
        uint256 id = _legacyLock(address(legacy), carol, 70 ether, lockPeriod360);
        _switchToken(address(locking));
        _kasuLock(bob, 100 ether, lockPeriod30);
        _pause();

        EmergencyWithdrawInput[] memory input = new EmergencyWithdrawInput[](1);
        input[0] = EmergencyWithdrawInput(carol, id, 70 ether);
        vm.prank(admin);
        locking.emergencyWithdraw(input, carol);
        assertEq(_ksu.balanceOf(carol), 70 ether);
        assertEq(kasu.balanceOf(address(locking)), 100 ether);
        assertEq(locking.userLock(carol, id).amount, 0);
    }

    function test_afterSwitch_oldTokenCannotBeLocked_andOwnerUnlockIsPauseGated() public {
        uint256 id = _legacyLock(address(legacy), holder, 10 ether, lockPeriod30);
        _switchToken(address(locking));

        // the contract only pulls the new token now
        deal(address(_ksu), holder, 1 ether, true);
        vm.startPrank(holder);
        _ksu.approve(address(locking), 1 ether);
        vm.expectRevert();
        locking.lock(1 ether, lockPeriod30);
        vm.stopPrank();

        skip(lockPeriod30);
        _pause();
        vm.prank(holder);
        vm.expectRevert();
        locking.unlock(10 ether, id);
        _unpause();
        vm.prank(holder);
        locking.unlock(10 ether, id);
        assertEq(_ksu.balanceOf(holder), 11 ether);
    }

    function test_settledHolder_newLocksAreCurrent_oldLocksStayLegacy() public {
        _holderLocksOfEveryKind();
        _switchToken(address(locking));

        // the holder's first call settles: the new lock gets id 6 and is paid in the new token
        deal(address(kasu), holder, 20 ether, true);
        vm.startPrank(holder);
        kasu.approve(address(locking), 20 ether);
        vm.expectEmit(true, false, false, true, address(locking));
        emit IKSULocking.LegacyStateSettled(holder, 6, 1_000 ether + 3 + 12.5 ether, 0);
        uint256 id = locking.lock(20 ether, lockPeriod30);
        vm.stopPrank();
        assertEq(id, 6);
        assertFalse(locking.isLegacyLock(holder, 6));
        assertTrue(locking.isLegacyLock(holder, 5));
        assertEq(locking.balanceOf(holder), 1 ether);
        assertEq(locking.totalSupply(), 1 ether);
        assertEq(locking.legacyRKSUSupply(), 0);
        assertEq(locking.userTotalDeposits(holder), 20 ether);
        // the balance history never held the legacy rKSU, not even for times before the switch
        assertEq(locking.rKSUBalanceAt(holder, block.timestamp - 1), 0);
        assertEq(locking.rKSUBalanceAt(holder, 1), 0);

        skip(lockPeriod720);
        vm.startPrank(holder);
        locking.unlock(20 ether, 6);
        locking.unlock(1_000 ether, 3);
        vm.stopPrank();
        assertEq(kasu.balanceOf(holder), 20 ether);
        assertEq(locking.totalSupply(), 0);
        assertEq(locking.userTotalDeposits(holder), 0);
    }

    function test_lockInTheSwitchBlock_beforeIsLegacy_afterIsCurrent() public {
        // same block: a lock just before the switch is a legacy lock, one just after is a new-token lock
        _legacyLock(address(legacy), holder, 10 ether, lockPeriod30);
        _switchToken(address(locking));
        uint256 id = _kasuLock(holder, 10 ether, lockPeriod30);
        assertEq(id, 1);
        assertTrue(locking.isLegacyLock(holder, 0));
        assertFalse(locking.isLegacyLock(holder, 1));
        skip(lockPeriod30);
        vm.startPrank(holder);
        locking.unlock(10 ether, 0);
        locking.unlock(10 ether, 1);
        vm.stopPrank();
        assertEq(_ksu.balanceOf(holder), 10 ether);
        assertEq(kasu.balanceOf(holder), 10 ether);
    }

    /* ========== (b) fees and loyalty ========== */

    function test_preSwitchRKSU_getsNoFeeShare() public {
        _holderLocksOfEveryKind();
        _switchToken(address(locking));
        _enableFees(holder); // already enabled: no-op
        skip(30 days);
        locking.activateMaturedFeeShares();
        assertFalse(locking.canDistributeFees());
        deal(address(mockUsdc), admin, 1e6, true);
        vm.startPrank(admin);
        mockUsdc.approve(address(locking), 1e6);
        vm.expectRevert(IKSULocking.NoEligibleFeeRecipients.selector);
        locking.emitFees(1e6);
        vm.stopPrank();

        // a new-token lock takes the whole emission; the holder nothing
        _enableFees(bob);
        _kasuLock(bob, 100 ether, lockPeriod720);
        _warmUpLocks();
        _emit(10e6);
        assertEq(locking.rewards(holder), 0);
        assertApproxEqAbs(locking.rewards(bob), 10e6, 1);
    }

    function test_feesAccruedBeforeTheSwitch_stayClaimable_andStopGrowing() public {
        vm.prank(admin);
        legacy.enableFeesForUser(alice);
        _legacyLock(address(legacy), alice, 100 ether, lockPeriod720);
        // fees emitted on the old code, not yet booked to alice
        deal(address(mockUsdc), admin, 10e6, true);
        vm.startPrank(admin);
        mockUsdc.approve(address(legacy), 10e6);
        legacy.emitFees(10e6);
        vm.stopPrank();
        assertEq(legacy.rewards(alice), 10e6);

        _switchToken(address(locking));
        assertEq(locking.rewards(alice), 10e6);

        // new emissions go to new-token locks only
        _enableFees(bob);
        _kasuLock(bob, 100 ether, lockPeriod720);
        _warmUpLocks();
        _emit(20e6);
        assertEq(locking.rewards(alice), 10e6);

        vm.prank(alice);
        assertEq(locking.claimFees(), 10e6);
        vm.prank(bob);
        uint256 bobEarned = locking.claimFees();
        assertApproxEqAbs(bobEarned, 20e6, 1);
        assertEq(mockUsdc.balanceOf(address(locking)), 30e6 - 10e6 - bobEarned);
        assertEq(locking.rewards(alice), 0);
    }

    function test_feesAccruedBeforeTheSwitch_bookedWhenDisabledFirst() public {
        vm.prank(admin);
        legacy.enableFeesForUser(alice);
        _legacyLock(address(legacy), alice, 100 ether, lockPeriod720);
        deal(address(mockUsdc), admin, 5e6, true);
        vm.startPrank(admin);
        mockUsdc.approve(address(legacy), 5e6);
        legacy.emitFees(5e6);
        vm.stopPrank();

        _switchToken(address(locking));
        vm.prank(admin);
        locking.disableFeesForUser(alice);
        assertEq(locking.rewards(alice), 5e6);
        vm.prank(alice);
        assertEq(locking.claimFees(), 5e6);
    }

    function test_loyaltyReads_ignorePreSwitchRKSU() public {
        // fixed timestamps: under via_ir a `block.timestamp` read after `skip` may be cached, which would turn the
        // historical reads below into current ones
        uint256 tLock = 1_700_000_000;
        uint256 tSwitch = tLock + 1 hours;
        uint256 tSettle = tSwitch + 1 hours;
        uint256 tKasuLock = tSettle + 1 hours;
        uint256 tEnd = tKasuLock + 1 hours;

        vm.warp(tLock);
        _legacyLock(address(legacy), holder, 1_000 ether, lockPeriod720);
        vm.warp(tSwitch);
        _switchToken(address(locking));
        vm.warp(tSettle);
        // UserManager reads rKSUBalanceAt (loyalty level) and balanceOf (junior-tranche right)
        assertEq(locking.rKSUBalanceAt(holder, tLock), 0);
        assertEq(locking.rKSUBalanceAt(holder, tSwitch), 0);
        assertEq(locking.balanceOf(holder), 0);
        // still zero after the holder settles by claiming
        vm.prank(holder);
        locking.claimFees();
        assertEq(locking.balanceOf(holder), 0);
        assertEq(locking.totalSupply(), 0);
        // a later lock in the new token starts the history from zero: every earlier time reads 0
        vm.warp(tKasuLock);
        _kasuLock(holder, 1_000 ether, lockPeriod30);
        vm.warp(tEnd);
        assertEq(locking.rKSUBalanceAt(holder, tLock), 0);
        assertEq(locking.rKSUBalanceAt(holder, tSwitch), 0);
        assertEq(locking.rKSUBalanceAt(holder, tSettle), 0);
        assertEq(locking.rKSUBalanceAt(holder, tKasuLock - 1), 0);
        assertEq(locking.rKSUBalanceAt(holder, tKasuLock), 50 ether);
        assertEq(locking.balanceOf(holder), 50 ether);
    }

    /* ========== bonus ========== */

    function test_bonusAfterSwitch_paidInKasu_onlyToNewLocks() public {
        _legacyLock(address(legacy), holder, 100 ether, lockPeriod180);
        _switchToken(address(locking));

        KSULockBonus bonus = KSULockBonus(
            address(
                new TransparentUpgradeableProxy(
                    address(new KSULockBonus()),
                    address(proxyAdmin),
                    abi.encodeCall(KSULockBonus.initialize, (address(locking), IERC20(address(kasu))))
                )
            )
        );
        vm.prank(admin);
        locking.setKSULockBonus(address(bonus));
        deal(address(kasu), address(bonus), 1_000 ether, true);
        deal(address(_ksu), address(bonus), 1_000 ether, true); // old token sent there is never paid out

        _kasuLock(bob, 100 ether, lockPeriod180);
        assertEq(locking.userLock(bob, 0).amount, 110 ether);
        assertEq(kasu.balanceOf(address(bonus)), 990 ether);
        assertEq(_ksu.balanceOf(address(bonus)), 1_000 ether);

        skip(lockPeriod180);
        vm.prank(holder);
        locking.unlock(100 ether, 0);
        assertEq(kasu.balanceOf(holder), 0);
        assertEq(_ksu.balanceOf(holder), 100 ether);
    }

    /* ========== (c)/(d) the switch: constant cost, nothing to list, nothing to block it ========== */

    function test_switchCost_doesNotDependOnLockCount() public {
        address few = _newLegacyProxy();
        _legacyLock(few, holder, 1_000 ether, lockPeriod720);

        address many = _newLegacyProxy();
        for (uint256 u; u < 30; ++u) {
            address user = address(uint160(0xB000 + u));
            for (uint256 i; i < 10; ++i) {
                uint256 period = i % 3 == 0 ? ZERO_PERIOD : (i % 3 == 1 ? lockPeriod30 : lockPeriod720);
                _legacyLock(many, user, i % 2 == 0 ? 7 : 1 ether + i, period);
            }
        }
        _legacyLock(many, holder, 1_000 ether, lockPeriod720);

        address implFew = address(new KSULocking(_kasuController));
        address implMany = address(new KSULocking(_kasuController));
        bytes memory data = abi.encodeCall(KSULocking.migrateKsuToken, (kasu));

        uint256 g0 = gasleft();
        _upgradeAndCall(few, implFew, data);
        uint256 gasFew = g0 - gasleft();
        g0 = gasleft();
        _upgradeAndCall(many, implMany, data);
        uint256 gasMany = g0 - gasleft();

        assertApproxEqAbs(gasMany, gasFew, 2_000, "switch cost depends on the open locks");
        assertLt(gasMany, 200_000);
        assertEq(KSULocking(many).totalSupply(), 0);
        assertEq(KSULocking(many).ksuToken(), address(kasu));
    }

    function test_switch_worksPausedOrNot_andWithDonations() public {
        _holderLocksOfEveryKind();
        // the old token sent to the contract does not matter
        deal(address(_ksu), holder, _ksu.balanceOf(holder) + 1, true);
        vm.prank(holder);
        _ksu.transfer(address(locking), 1);
        _pause();
        _switchToken(address(locking));
        assertEq(locking.ksuToken(), address(kasu));
        _unpause();

        address other = _newLegacyProxy();
        _legacyLock(other, holder, 5 ether, ZERO_PERIOD);
        _upgradeAndCall(
            other, address(new KSULocking(_kasuController)), abi.encodeCall(KSULocking.migrateKsuToken, (kasu))
        );
        assertEq(KSULocking(other).ksuToken(), address(kasu));
    }

    function test_switch_refusals() public {
        address impl = address(new KSULocking(_kasuController));

        // same token / zero token
        vm.expectRevert(IKSULocking.KsuTokenMigrationNotAllowed.selector);
        _upgradeAndCall(address(locking), impl, abi.encodeCall(KSULocking.migrateKsuToken, (_ksu)));
        vm.expectRevert(ConfigurationAddressZero.selector);
        _upgradeAndCall(address(locking), impl, abi.encodeCall(KSULocking.migrateKsuToken, (ERC20Permit(address(0)))));

        // a proxy that already ran this implementation (fee shares and balance history may exist): refused
        vm.expectRevert(IKSULocking.KsuTokenMigrationNotAllowed.selector);
        _upgradeAndCall(address(_KSULocking), impl, abi.encodeCall(KSULocking.migrateKsuToken, (kasu)));

        // only through upgradeAndCall: a proxy on the new code without the call, then a direct call, even by the admin
        address plain = _newLegacyProxy();
        _upgradeAndCall(plain, address(new KSULocking(_kasuController)), "");
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IKSULocking.OnlyProxyAdmin.selector, admin));
        KSULocking(plain).migrateKsuToken(kasu);

        // once
        _switchToken(address(locking));
        vm.prank(admin);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        locking.migrateKsuToken(kasu);
        MockERC20Permit other = new MockERC20Permit("Other", "OTH", 18);
        address impl2 = address(new KSULocking(_kasuController));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        _upgradeAndCall(address(locking), impl2, abi.encodeCall(KSULocking.migrateKsuToken, (other)));
    }

    /// @dev The Base builder reads these slots before the switch (`KSU_LOCKING_SLOTS` in `upgradeBatchLib.ts`).
    function test_storageSlots_matchTheRolloutBuilder() public {
        assertEq(address(uint160(uint256(vm.load(address(locking), bytes32(uint256(50)))))), address(_ksu));
        assertEq(uint256(vm.load(address(locking), bytes32(uint256(64)))), 0);
        _switchToken(address(locking));
        assertEq(address(uint160(uint256(vm.load(address(locking), bytes32(uint256(50)))))), address(kasu));
        assertEq(uint256(vm.load(address(locking), bytes32(uint256(64)))), locking.lastActivatedDay());
        assertGt(locking.lastActivatedDay(), 0);
    }

    function test_noSwitch_freshDeployment_hasNoLegacyState() public {
        KSULocking fresh = KSULocking(address(_KSULocking));
        assertEq(fresh.legacyKsuToken(), address(0));
        _lock(alice, 100 ether, lockPeriod30);
        assertFalse(fresh.isLegacyLock(alice, 0));
        assertEq(fresh.balanceOf(alice), 5 ether);
        assertEq(fresh.totalSupply(), 5 ether);
        assertEq(fresh.userTotalDeposits(alice), 100 ether);
        skip(lockPeriod30);
        _unlockAll(alice, 0);
        assertEq(_ksu.balanceOf(alice), 100 ether);
    }

    /* ========== fuzz: whatever was locked before, the new token only pays new locks ========== */

    function testFuzz_preSwitchLocks_neverReachNewToken(uint256 seed) public {
        address[3] memory users = [holder, alice, carol];
        uint256[5] memory periods = [ZERO_PERIOD, lockPeriod30, lockPeriod180, lockPeriod360, lockPeriod720];
        uint256 n = 1 + seed % 12;
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            address user = users[r % 3];
            if (r % 7 == 0) {
                vm.prank(admin);
                legacy.enableFeesForUser(user);
            }
            _legacyLock(address(legacy), user, 1 + (r >> 8) % 1e21, periods[(r >> 4) % 5]);
            if ((r >> 16) % 3 == 0) skip((r >> 24) % 40 days);
        }
        // partial unlocks on the old code where the period is over
        skip(31 days);
        for (uint256 k; k < 3; ++k) {
            address user = users[k];
            for (uint256 id; id < 12; ++id) {
                (bool ok, bytes memory ret) =
                    address(legacy).staticcall(abi.encodeCall(LegacyKSULocking.userLock, (user, id)));
                if (!ok) break;
                UserLock memory l = abi.decode(ret, (UserLock));
                if (l.amount > 1 && l.startTime + l.lockPeriod <= block.timestamp && (seed >> id) % 2 == 0) {
                    vm.prank(user);
                    legacy.unlock(l.amount / 2, id);
                }
            }
        }
        uint256 oldHeld = _ksu.balanceOf(address(locking));

        _switchToken(address(locking));
        assertEq(locking.totalSupply(), 0);
        assertEq(locking.eligibleRKSUForFees(), 0);

        _kasuLock(bob, 1_000 ether, lockPeriod30);
        skip(lockPeriod720 + 1);

        uint256 paidOld;
        for (uint256 k; k < 3; ++k) {
            address user = users[k];
            uint256 before = _ksu.balanceOf(user);
            for (uint256 id; id < 12; ++id) {
                (bool ok, bytes memory ret) =
                    address(locking).staticcall(abi.encodeCall(KSULocking.userLock, (user, id)));
                if (!ok) break;
                UserLock memory l = abi.decode(ret, (UserLock));
                if (l.amount == 0) continue;
                assertTrue(locking.isLegacyLock(user, id));
                vm.prank(user);
                locking.unlock(l.amount, id);
            }
            paidOld += _ksu.balanceOf(user) - before;
            assertEq(kasu.balanceOf(user), 0);
            assertEq(locking.balanceOf(user), 0);
            assertEq(locking.rewards(user), 0);
        }
        assertEq(paidOld, oldHeld);
        assertEq(kasu.balanceOf(address(locking)), 1_000 ether);
        assertEq(locking.totalSupply(), 50 ether);
        assertEq(locking.legacyRKSUSupply(), 0);
    }
}
