// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import "../_utils/LockingTestUtils.sol";
import "../../shared/SigUtilsERC20.sol";
import "../../../src/locking/KSULockBonus.sol";
import "../../shared/LegacyKSULockBonus.sol";
import "../../../src/locking/interfaces/IKSULocking.sol";
import "../../../src/locking/interfaces/IKSULockBonus.sol";
import "../../../src/core/Constants.sol";

/**
 * @notice November 2026 batch, stage KSU: F14 (permit front-run), F15 (reward-debt rounding), F16 (fee capture by
 * dust and late locks) and KSULockBonus initialization and exact pulls (3b).
 */
contract KSULockingBatchFixesTest is LockingTestUtils {
    KSULocking internal locking;

    uint256 internal constant WARMUP = 7 days;

    function setUp() public {
        vm.warp(1_700_000_000); // a realistic timestamp: day boundaries matter
        __baseTestUtils_setUp();
        __locking_setUp();
        locking = KSULocking(address(_KSULocking));

        vm.startPrank(admin);
        locking.setCanSetFeeRecipient(admin, true);
        locking.enableFeesForUser(alice);
        locking.enableFeesForUser(bob);
        locking.enableFeesForUser(carol);
        vm.stopPrank();
    }

    /* ========== helpers ========== */

    function _proxyAdminOf(address proxy) internal view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
    }

    /// @dev The per-proxy ProxyAdmin is owned by the test `proxyAdmin` contract.
    function _upgradeAndCall(address proxy, address impl, bytes memory data) internal {
        ProxyAdmin perProxyAdmin = _proxyAdminOf(proxy);
        vm.prank(address(proxyAdmin));
        perProxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(proxy), impl, data);
    }

    function _sumRewards() internal view returns (uint256 sum) {
        sum = locking.rewards(alice) + locking.rewards(bob) + locking.rewards(carol) + locking.rewards(david);
    }

    /* ========== F14: lockWithPermit front-run ========== */

    function _signPermit(uint256 key, uint256 value, uint256 deadline)
        internal
        returns (ERC20PermitPayload memory payload)
    {
        address owner = vm.addr(key);
        SigUtilsERC20 sigUtils = new SigUtilsERC20(_ksu.DOMAIN_SEPARATOR());
        SigUtilsERC20.Permit memory permit = SigUtilsERC20.Permit({
            owner: owner, spender: address(locking), value: value, nonce: _ksu.nonces(owner), deadline: deadline
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, sigUtils.getTypedDataHash(permit));
        payload = ERC20PermitPayload({value: value, deadline: deadline, v: v, r: r, s: s});
    }

    function test_F14_lockWithPermit_frontRunPermit_stillLocks() public {
        uint256 key = 0xA11CE;
        address user = vm.addr(key);
        deal(address(_ksu), user, 100 ether, true);
        ERC20PermitPayload memory p = _signPermit(key, 100 ether, block.timestamp + 1 days);

        // attacker submits the permit first
        vm.prank(bob);
        IERC20Permit(address(_ksu)).permit(user, address(locking), p.value, p.deadline, p.v, p.r, p.s);

        vm.prank(user);
        locking.lockWithPermit(100 ether, lockPeriod30, p);
        assertEq(_ksu.balanceOf(address(locking)), 100 ether);
        assertEq(locking.balanceOf(user), 5 ether);
    }

    function test_F14_lockWithPermit_badPermitAndNoAllowance_reverts() public {
        uint256 key = 0xA11CE;
        address user = vm.addr(key);
        deal(address(_ksu), user, 100 ether, true);
        ERC20PermitPayload memory p = _signPermit(key, 100 ether, block.timestamp + 1 days);
        p.s = bytes32(uint256(p.s) ^ 1); // corrupt

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(locking), 0, 100 ether)
        );
        locking.lockWithPermit(100 ether, lockPeriod30, p);
    }

    function test_F14_lockWithPermit_permitBelowAmount_reverts() public {
        uint256 key = 0xA11CE;
        address user = vm.addr(key);
        deal(address(_ksu), user, 100 ether, true);
        ERC20PermitPayload memory p = _signPermit(key, 50 ether, block.timestamp + 1 days);

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientAllowance.selector, address(locking), 50 ether, 100 ether
            )
        );
        locking.lockWithPermit(100 ether, lockPeriod30, p);
    }

    /* ========== F15: rounding in the protocol's favour ========== */

    function test_F15_claimsNeverExceedFees_lastClaimerCanClaim() public {
        // the shape of the fuzz counterexample: odd balances, odd fees, balance changes between emissions
        _lock(alice, 5561954647638088944612343 % 1e24 + 20 ether, lockPeriod30);
        _lock(bob, 79228162514264337593543950335 % 1e24 + 20 ether, lockPeriod180);
        _lock(carol, 248822386137 + 20 ether, lockPeriod30);
        _warmUpLocks();
        uint32[3] memory fees = [uint32(3146), 676840, 1837389592];
        for (uint256 k; k < 3; ++k) {
            _emitFees(fees[k]);
            if (k == 1) _claimFees(alice);
            _lock(k == 0 ? alice : k == 1 ? bob : carol, 7 ether + k, lockPeriod30);
            _warmUpLocks();
        }
        _claimFees(alice);
        _claimFees(bob);
        _claimFees(carol);
        assertEq(_sumRewards(), 0);
        uint256 received = uint256(fees[0]) + fees[1] + fees[2];
        uint256 paid = mockUsdc.balanceOf(alice) + mockUsdc.balanceOf(bob) + mockUsdc.balanceOf(carol);
        assertLe(paid, received);
        assertEq(mockUsdc.balanceOf(address(locking)), received - paid);
    }

    /// @dev Solvency invariant over random sequences: claimable + paid <= received, and the contract holds the rest.
    function testFuzz_F15_solvencyInvariant(uint256 seed) public {
        address[3] memory users = [alice, bob, carol];
        uint256 received;
        uint256 paid;
        for (uint256 step; step < 24; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            address user = users[r % 3];
            uint256 action = (r >> 8) % 5;
            if (action == 0) {
                _lock(user, ((r >> 16) % 1_000_000 ether) + 1, (r >> 80) % 2 == 0 ? lockPeriod30 : lockPeriod180);
            } else if (action == 1 && _canEmit()) {
                uint256 fee = ((r >> 16) % 1e12) + 1;
                _emitFees(fee);
                received += fee;
            } else if (action == 2) {
                paid += _claimFees(user);
            } else if (action == 3) {
                skip((r >> 16) % 40 days);
            } else if (action == 4) {
                uint256 locks = _lockCount(user);
                if (locks > 0) {
                    uint256 id = (r >> 16) % locks;
                    UserLock memory l = locking.userLock(user, id);
                    if (l.amount > 0 && block.timestamp >= l.startTime + l.lockPeriod) {
                        _unlock(user, ((r >> 40) % l.amount) + 1, id);
                    }
                }
            }

            uint256 owed = _sumRewards();
            assertLe(owed + paid, received, "paid + claimable <= received");
            assertLe(owed, mockUsdc.balanceOf(address(locking)), "claimable <= held");
            assertEq(paid + mockUsdc.balanceOf(address(locking)), received, "books");
        }
        // everyone can claim everything
        for (uint256 i; i < 3; ++i) {
            paid += _claimFees(users[i]);
        }
        assertLe(paid, received);
    }

    /// @dev The FeeManager's rule (REFIX-4): emit only when fee shares active now are at least the minimum.
    function _canEmit() internal returns (bool) {
        locking.activateMaturedFeeShares();
        return locking.canDistributeFees();
    }

    function _lockCount(address user) internal view returns (uint256 n) {
        while (true) {
            try locking.userLock(user, n) returns (UserLock memory) {
                ++n;
            } catch {
                return n;
            }
        }
    }

    /* ========== F16: dust and late locks ========== */

    function test_F16_dustLock_hasNoFeeShares() public {
        // 19 KSU for 30 days = 0.95 rKSU < 1 rKSU
        _lock(alice, 19 ether, lockPeriod30);
        assertEq(locking.balanceOf(alice), 0.95 ether);
        assertEq(locking.lockFeeShares(alice, 0), 0);
        assertEq(locking.eligibleRKSUForFees(), 0);

        // with nobody eligible the FeeManager would not emit, and a direct emitter is refused
        _warmUpLocks();
        deal(address(mockUsdc), admin, 1e6, true);
        vm.startPrank(admin);
        mockUsdc.approve(address(locking), 1e6);
        vm.expectRevert(IKSULocking.NoEligibleFeeRecipients.selector);
        locking.emitFees(1e6);
        vm.stopPrank();
    }

    function test_F16_dustLockNextToRealLock_getsNothing() public {
        _lock(alice, 19 ether, lockPeriod30); // dust
        _lock(bob, 100 ether, lockPeriod30); // 5 rKSU
        _warmUpLocks();
        _emitFees(100e6);
        assertEq(locking.rewards(alice), 0);
        assertEq(locking.rewards(bob), 100e6);
    }

    function test_F16_minimumLockSize_isExactlyOneRKSU() public {
        _lock(alice, 20 ether, lockPeriod30); // exactly 1 rKSU
        assertEq(locking.lockFeeShares(alice, 0), 1 ether);
        _lock(alice, 20 ether - 1, lockPeriod30); // just below
        assertEq(locking.lockFeeShares(alice, 1), 0);
    }

    /// REFIX-4: with only a warming lock, an emission is refused (FeeManager keeps the fee as a protocol fee) and
    /// nothing is held for the lock; after the warm-up the lock shares only fees emitted while it is active.
    function test_F16_lateLock_emissionRefused_nothingHeld() public {
        _lock(alice, 100 ether, lockPeriod30);
        assertFalse(locking.canDistributeFees(), "only warming shares");
        deal(address(mockUsdc), admin, 100e6, true);
        vm.startPrank(admin);
        mockUsdc.approve(address(locking), 100e6);
        vm.expectRevert(IKSULocking.NoEligibleFeeRecipients.selector);
        locking.emitFees(100e6);
        vm.stopPrank();
        assertEq(locking.rewards(alice), 0);
        assertEq(mockUsdc.balanceOf(address(locking)), 0, "nothing held");

        _warmUpLocks();
        locking.activateMaturedFeeShares();
        assertTrue(locking.canDistributeFees(), "active after the warm-up");
        _emitFees(50e6);
        assertEq(locking.rewards(alice), 50e6, "only the fee emitted while active");
        assertEq(_claimFees(alice), 50e6);
    }

    function test_F16_lateLockJustBeforeEmission_doesNotTakeEarlierFees() public {
        _lock(alice, 100 ether, lockPeriod30);
        _warmUpLocks();
        // bob locks 100x alice's size one block before the emission
        _lock(bob, 10_000 ether, lockPeriod30);
        _emitFees(100e6);
        assertEq(locking.rewards(alice), 100e6, "the old lock takes the whole emission");
        assertEq(locking.rewards(bob), 0, "the late lock takes nothing");

        // after the warm-up bob shares new fees pro rata
        _warmUpLocks();
        _emitFees(101e6);
        assertApproxEqAbs(locking.rewards(alice), 101e6, 1);
        assertApproxEqAbs(locking.rewards(bob), 100e6, 1);
    }

    function test_F16_warmupBoundary_isFirstDayStartAfterSevenDays() public {
        // lock at 13:00 on some day: shares become active at the start of the day after lock + 7 days
        uint256 dayStart = (block.timestamp / 1 days + 1) * 1 days;
        vm.warp(dayStart + 13 hours);
        _lock(carol, 100 ether, lockPeriod30); // need a mature holder for emissions to distribute
        // explicit times: via-IR may cache block.timestamp inside one test function
        uint256 lockTime = dayStart + 13 hours + 8 days;
        vm.warp(lockTime);
        _lock(alice, 100 ether, lockPeriod30);
        assertEq(locking.userLock(alice, 0).startTime, lockTime);
        uint256 activeAt = (lockTime + WARMUP + 1 days - 1) / 1 days * 1 days; // ceil to a day start

        vm.warp(activeAt - 1);
        _emitFees(10e6);
        assertEq(locking.rewards(alice), 0, "one second before activation");
        (uint256 active, uint256 warming) = locking.userFeeShares(alice);
        assertEq(active, 0);
        assertEq(warming, 5 ether);

        vm.warp(activeAt);
        assertGe(activeAt, lockTime + WARMUP);
        assertLt(activeAt - 1 days, lockTime + WARMUP);
        _emitFees(10e6);
        assertEq(locking.rewards(alice), 5e6, "active from the day start after lock + 7 days");
    }

    function test_F16_partialUnlock_reducesFeeShares() public {
        _lock(alice, 100 ether, lockPeriod30);
        _lock(bob, 100 ether, lockPeriod30);
        skip(lockPeriod30);
        _unlock(alice, 60 ether, 0);
        assertEq(locking.lockFeeShares(alice, 0), 2 ether);
        assertEq(locking.eligibleRKSUForFees(), 7 ether);
        assertEq(locking.activeFeeShares(), 7 ether);
        _emitFees(70e6);
        assertEq(locking.rewards(alice), 20e6);
        assertEq(locking.rewards(bob), 50e6);
    }

    /// REFIX-4: active fee shares below the minimum (dust left by a partial unlock) cannot take an emission.
    function test_F16_activeSharesBelowMinimum_emissionRefused() public {
        _lock(alice, 100 ether, lockPeriod30); // 5 rKSU
        skip(lockPeriod30);
        // leave 0.5 rKSU of active shares
        _unlock(alice, 90 ether, 0);
        assertEq(locking.activeFeeShares(), 0.5 ether);
        assertGt(locking.eligibleRKSUForFees(), 0, "eligible but below the minimum");
        assertFalse(locking.canDistributeFees());
        deal(address(mockUsdc), admin, 10e6, true);
        vm.startPrank(admin);
        mockUsdc.approve(address(locking), 10e6);
        vm.expectRevert(IKSULocking.NoEligibleFeeRecipients.selector);
        locking.emitFees(10e6);
        vm.stopPrank();
        assertEq(mockUsdc.balanceOf(address(locking)), 0, "nothing held");
        assertEq(locking.rewards(alice), 0);
    }

    /// REFIX-4: a lock made while no lock is active, and later a second lock that becomes active, share only fees
    /// emitted after they became active; a lock made just before an emission while another is active gets nothing.
    function test_F16_noFeesFromBeforeActivation() public {
        _lock(alice, 100 ether, lockPeriod30); // the only lock, warming
        assertFalse(_canEmit(), "nothing would be routed while alice warms");
        _warmUpLocks();
        _lock(bob, 100 ether, lockPeriod30); // just before the emission
        _emitFees(30e6);
        assertEq(locking.rewards(alice), 30e6);
        assertEq(locking.rewards(bob), 0, "bob was warming at the emission");
        _warmUpLocks();
        _emitFees(20e6);
        assertEq(locking.rewards(alice), 40e6);
        assertEq(locking.rewards(bob), 10e6, "bob shares only the emission after his activation");
    }

    /// REFIX-5: rKSU balance history used for loyalty levels.
    function test_REFIX5_rKSUBalanceAt_tracksLockUnlockAndEmergencyWithdrawal() public {
        assertEq(locking.rKSUBalanceAt(alice, vm.getBlockTimestamp() - 1), 0, "no history: current balance");
        uint256 t0 = vm.getBlockTimestamp();
        _lock(alice, 100 ether, lockPeriod30); // 5 rKSU
        assertEq(locking.rKSUBalanceAt(alice, t0 - 1), 0);
        skip(lockPeriod30);
        uint256 t1 = vm.getBlockTimestamp();
        _lock(alice, 100 ether, lockPeriod30); // +5 rKSU
        skip(1 days);
        assertEq(locking.rKSUBalanceAt(alice, t0), 5 ether, "end of the lock second");
        assertEq(locking.rKSUBalanceAt(alice, t1 - 1), 5 ether);
        assertEq(locking.rKSUBalanceAt(alice, t1), 10 ether);

        uint256 t2 = vm.getBlockTimestamp();
        _unlock(alice, 100 ether, 0);
        skip(1 hours);
        assertEq(locking.rKSUBalanceAt(alice, t2 - 1), 10 ether);
        assertEq(locking.rKSUBalanceAt(alice, t2), 5 ether);

        uint256 t3 = vm.getBlockTimestamp();
        EmergencyWithdrawInput[] memory input = new EmergencyWithdrawInput[](1);
        input[0] = EmergencyWithdrawInput(alice, 1, 100 ether);
        vm.prank(admin);
        locking.emergencyWithdraw(input, admin);
        skip(1);
        assertEq(locking.rKSUBalanceAt(alice, t3 - 1), 5 ether);
        assertEq(locking.rKSUBalanceAt(alice, t3), 0);
        assertEq(locking.rKSUBalanceAt(alice, vm.getBlockTimestamp() + 1 weeks), 0, "now or later: current balance");
        assertEq(locking.rKSUBalanceAt(bob, t1), 0, "other users untouched");
    }

    /// REFIX-5: a partial unlock is recorded; times before the first lock read 0 through the key-0 entry.
    function test_REFIX5_rKSUBalanceAt_partialUnlock() public {
        _lock(alice, 100 ether, lockPeriod30);
        skip(lockPeriod30 + 1);
        uint256 before = vm.getBlockTimestamp() - 1;
        _unlock(alice, 50 ether, 0);
        assertEq(locking.rKSUBalanceAt(alice, 0), 0, "nothing before the first lock");
        assertEq(locking.rKSUBalanceAt(alice, before), 5 ether);
        assertEq(locking.rKSUBalanceAt(alice, vm.getBlockTimestamp()), 2.5 ether);
    }

    function test_F16_emergencyWithdrawOfWarmingLock_removesWarmingShares() public {
        _lock(alice, 100 ether, lockPeriod30);
        _lock(bob, 100 ether, lockPeriod30);
        EmergencyWithdrawInput[] memory input = new EmergencyWithdrawInput[](1);
        input[0] = EmergencyWithdrawInput(alice, 0, 100 ether);
        vm.prank(admin);
        locking.emergencyWithdraw(input, admin);
        assertEq(locking.eligibleRKSUForFees(), 5 ether);
        (uint256 active, uint256 warming) = locking.userFeeShares(alice);
        assertEq(active + warming, 0);

        _warmUpLocks();
        assertEq(locking.activeFeeShares(), 0, "not activated until a call");
        locking.activateMaturedFeeShares();
        assertEq(locking.activeFeeShares(), 5 ether, "only bob's shares mature");
        _emitFees(10e6);
        assertEq(locking.rewards(bob), 10e6);
        assertEq(locking.rewards(alice), 0);
    }

    function test_F16_disableDuringWarmup_thenEnable() public {
        _lock(alice, 100 ether, lockPeriod30);
        _lock(bob, 100 ether, lockPeriod30);
        vm.prank(admin);
        locking.disableFeesForUser(alice);
        assertEq(locking.eligibleRKSUForFees(), 5 ether);

        _warmUpLocks();
        _emitFees(10e6);
        assertEq(locking.rewards(bob), 10e6);
        assertEq(locking.rewards(alice), 0);

        // re-enable after maturity: alice's matured shares count at once, without back pay
        vm.prank(admin);
        locking.enableFeesForUser(alice);
        assertEq(locking.activeFeeShares(), 10 ether);
        assertEq(locking.rewards(alice), 0);
        _emitFees(10e6);
        assertEq(locking.rewards(alice), 5e6);
        assertEq(locking.rewards(bob), 15e6);
    }

    function test_F16_enableDuringWarmup_waitsForMaturity() public {
        vm.prank(admin);
        locking.disableFeesForUser(alice);
        _lock(alice, 100 ether, lockPeriod30);
        _lock(bob, 100 ether, lockPeriod30);
        _warmUpLocks();
        _lock(david, 100 ether, lockPeriod30); // fee-disabled, warming
        vm.prank(admin);
        locking.enableFeesForUser(alice);
        vm.prank(admin);
        locking.enableFeesForUser(david);
        _emitFees(10e6);
        assertEq(locking.rewards(alice), 5e6);
        assertEq(locking.rewards(bob), 5e6);
        assertEq(locking.rewards(david), 0, "enabled while warming: no share yet");
        _warmUpLocks();
        _emitFees(15e6);
        assertEq(locking.rewards(david), 5e6);
    }

    function test_F16_manyLocksOneDay_oneWarmingEntry_andActivationCapped() public {
        for (uint256 i; i < 5; ++i) {
            _lock(alice, 100 ether, lockPeriod30);
        }
        (, uint256 warming) = locking.userFeeShares(alice);
        assertEq(warming, 25 ether);

        // a long idle period: activation is capped per call, catch-up is open to anyone
        uint256 startDay = locking.lastActivatedDay();
        skip(400 days);
        locking.activateMaturedFeeShares();
        assertEq(locking.lastActivatedDay(), startDay + locking.MAX_ACTIVATION_DAYS());
        assertEq(locking.activeFeeShares(), 25 ether);
        for (uint256 i; i < 4; ++i) {
            locking.activateMaturedFeeShares();
        }
        assertEq(locking.lastActivatedDay(), block.timestamp / 1 days);
        _emitFees(10e6);
        assertEq(locking.rewards(alice), 10e6);
    }

    function test_F16_rewardsView_matchesClaim() public {
        _lock(alice, 100 ether, lockPeriod30);
        _lock(bob, 300 ether, lockPeriod30);
        _warmUpLocks();
        _emitFees(40e6);
        _lock(alice, 200 ether, lockPeriod180); // warming, and settles alice
        _warmUpLocks();
        _emitFees(100e6);
        uint256 viewed = locking.rewards(alice);
        assertEq(_claimFees(alice), viewed);
        assertEq(locking.rewards(alice), 0);
    }

    /* ========== 3a: token migration ========== */

    // The token switch is covered by `KSULockingTokenSwitchTest` (stage LOCKSWITCH): it runs from state made by the
    // implementation live before the batch, as on Base; this proxy runs the new implementation from the start.

    /* ========== 3b: KSULockBonus ========== */

    function test_lockBonus_initialize_byAnyoneOnLiveProxy_reverts() public {
        address proxy = address(new TransparentUpgradeableProxy(address(new KSULockBonus()), address(proxyAdmin), ""));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IKSULockBonus.OnlyProxyAdmin.selector, alice));
        KSULockBonus(proxy).initialize(alice, IERC20(address(_ksu)));
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IKSULockBonus.OnlyProxyAdmin.selector, admin));
        KSULockBonus(proxy).initialize(alice, IERC20(address(_ksu)));
    }

    function test_lockBonus_initialize_viaUpgradeAndCall() public {
        address proxy = address(new TransparentUpgradeableProxy(address(new KSULockBonus()), address(proxyAdmin), ""));
        _upgradeAndCall(
            proxy,
            address(new KSULockBonus()),
            abi.encodeCall(KSULockBonus.initialize, (address(locking), IERC20(address(_ksu))))
        );
        assertEq(KSULockBonus(proxy).ksuLocking(), address(locking));
        assertEq(address(KSULockBonus(proxy).ksuToken()), address(_ksu));

        // once only
        address impl2 = address(new KSULockBonus());
        vm.expectRevert();
        _upgradeAndCall(proxy, impl2, abi.encodeCall(KSULockBonus.initialize, (alice, IERC20(address(_ksu)))));
    }

    function test_lockBonus_legacyInitializedByStranger_batchStillInitializes() public {
        // the live proxy runs the old implementation, whose open initializer a stranger calls before the batch
        address proxy =
            address(new TransparentUpgradeableProxy(address(new LegacyKSULockBonus()), address(proxyAdmin), ""));
        vm.prank(alice);
        LegacyKSULockBonus(proxy).initialize(alice, IERC20(address(_ksu)));
        assertEq(_ksu.allowance(proxy, alice), type(uint256).max);

        _upgradeAndCall(
            proxy,
            address(new KSULockBonus()),
            abi.encodeCall(KSULockBonus.initialize, (address(locking), IERC20(address(_ksu))))
        );
        assertEq(KSULockBonus(proxy).ksuLocking(), address(locking));
        assertEq(address(KSULockBonus(proxy).ksuToken()), address(_ksu));

        // no further initialization, by anyone
        vm.prank(alice);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        KSULockBonus(proxy).initialize(alice, IERC20(address(_ksu)));
    }

    function test_lockBonus_initialize_inProxyConstructor() public {
        _KSULockBonus = _deployKSULockBonus();
        assertEq(_KSULockBonus.ksuLocking(), address(locking));
        vm.prank(alice);
        vm.expectRevert();
        _KSULockBonus.initialize(alice, IERC20(address(_ksu)));
    }

    function test_lockBonus_implementationCannotBeInitialized() public {
        KSULockBonus impl = new KSULockBonus();
        vm.expectRevert();
        impl.initialize(alice, IERC20(address(_ksu)));
    }

    function test_lockBonus_noAllowance_exactPulls() public {
        _KSULockBonus = _deployKSULockBonus();
        vm.prank(admin);
        locking.setKSULockBonus(address(_KSULockBonus));
        _addBonusKSU(15 ether);
        assertEq(_ksu.allowance(address(_KSULockBonus), address(locking)), 0, "no allowance granted");

        // 100 KSU for 180 days requests 10 KSU of bonus
        _lock(alice, 100 ether, lockPeriod180);
        assertEq(locking.userLock(alice, 0).amount, 110 ether);
        assertEq(_ksu.balanceOf(address(_KSULockBonus)), 5 ether);

        // the next request is capped by the remaining balance
        _lock(bob, 100 ether, lockPeriod180);
        assertEq(locking.userLock(bob, 0).amount, 105 ether);
        assertEq(_ksu.balanceOf(address(_KSULockBonus)), 0);

        // and then there is no bonus
        _lock(carol, 100 ether, lockPeriod180);
        assertEq(locking.userLock(carol, 0).amount, 100 ether);
    }

    function test_lockBonus_sendBonus_onlyLocking() public {
        _KSULockBonus = _deployKSULockBonus();
        _addBonusKSU(15 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IKSULockBonus.OnlyKSULocking.selector, alice));
        _KSULockBonus.sendBonus(1 ether);
    }

    function test_lockBonus_unset_noBonus() public {
        _lock(alice, 100 ether, lockPeriod180);
        assertEq(locking.userLock(alice, 0).amount, 100 ether);
    }
}
