// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../_utils/LendingPoolTestUtils.sol";
import "./legacy/LendingPoolPreFees.sol";
import "./legacy/SystemVariablesPreFees.sol";

/**
 * @notice Batch 2026-11, stage FEES: the per-(tranche, epoch) fee snapshot in LendingPool, the fee charged by a
 * clearing (in time, late, or with a change made during it), the accrual events, and the upgrade from the
 * implementations without the mechanism.
 * Three-tranche pool (junior 0.3%, mezzanine 0.2%, senior 0.1% per epoch). Alice locks junior shares at a premium
 * (0.5%), Bob mezzanine shares at a discount (0.1%), Carol senior shares at a premium (0.15%); David stays flexible in
 * every tranche. So every clearing books base interest in three tranches, two top-ups and one claw-back.
 */
contract PerformanceFeeClearingTest is LendingPoolTestUtils {
    uint256 internal constant JR_RATE = INTEREST_RATE_FULL_PERCENT * 3 / 1000;
    uint256 internal constant MZ_RATE = INTEREST_RATE_FULL_PERCENT * 2 / 1000;
    uint256 internal constant SR_RATE = INTEREST_RATE_FULL_PERCENT / 1000;
    uint256 internal constant GLOBAL = 10_00;
    uint256 internal constant LOCK_EPOCHS = 8;

    address internal pool;
    address[3] internal tr;
    uint256[3] internal rate;
    uint256[] internal lockIds;

    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();
        __lendingPool_setUp();
        skip(1 weeks);

        rate = [JR_RATE, MZ_RATE, SR_RATE];
        CreateTrancheConfig[] memory tranches = new CreateTrancheConfig[](3);
        tranches[0] = CreateTrancheConfig(10_00, JR_RATE, 1e6, type(uint256).max);
        tranches[1] = CreateTrancheConfig(20_00, MZ_RATE, 1e6, type(uint256).max);
        tranches[2] = CreateTrancheConfig(70_00, SR_RATE, 1e6, type(uint256).max);
        LendingPoolDeployment memory lpd = _createLendingPoolFromConfig(
            CreatePoolConfig({
                poolName: "FEES",
                poolSymbol: "FEES",
                targetExcessLiquidityPercentage: 0,
                minExcessLiquidityPercentage: 0,
                tranches: tranches,
                poolAdmin: lendingPoolAdminAccount,
                drawRecipient: poolFundsManagerAccount,
                desiredDrawAmount: 0
            })
        );
        pool = lpd.lendingPool;
        tr = [lpd.tranches[0], lpd.tranches[1], lpd.tranches[2]];
    }

    // ――――――――――――――――――――――――――――――――― helpers ―――――――――――――――――――――――――――――――――

    function _lp() internal view returns (LendingPool) {
        return LendingPool(pool);
    }

    function _toNextEpoch() internal {
        vm.warp(systemVariables.nextEpochStartTimestamp() + 1 hours);
    }

    function _toClearingWindow() internal {
        uint256 windowStart = systemVariables.nextEpochStartTimestamp() - 12 hours;
        if (block.timestamp < windowStart) vm.warp(windowStart);
    }

    function _status(uint256 epoch) internal view returns (ClearingStatus) {
        return clearingCoordinator.lendingPoolClearingStatus(pool, epoch);
    }

    /// @dev One doClearing call for `epoch` (in its window or late), accepting every deposit.
    function _clearingCall(uint256 epoch, uint256 ftBatch) internal {
        if (
            epoch == systemVariables.currentEpochNumber() && systemVariables.isClearingTime()
                && !userManager.areUserEpochLoyaltyLevelProcessed(epoch)
        ) {
            userManager.batchCalculateUserLoyaltyLevels(type(uint256).max);
        }
        uint256[] memory ratios = new uint256[](3);
        ratios[0] = 10_00;
        ratios[1] = 20_00;
        ratios[2] = 70_00;
        _doClearing(
            poolClearingManagerAccount,
            pool,
            epoch,
            ftBatch,
            type(uint256).max,
            type(uint256).max,
            ClearingConfiguration(clearingCoordinator.lendingPoolMaxDrawAmount(pool), ratios, 100_00, 0),
            true
        );
    }

    /// @dev Runs the clearing of `epoch` to the end, one fixed-term lock per call, checking the fee accounting of
    /// every call.
    function _clearChecked(uint256 epoch) internal {
        while (_status(epoch) != ClearingStatus.ENDED) {
            _checkedCall(epoch, 1);
        }
    }

    /// @dev Clearing of the current epoch in its window.
    function _clearNow() internal returns (uint256 epoch) {
        _toClearingWindow();
        epoch = systemVariables.currentEpochNumber();
        _clearChecked(epoch);
    }

    function _lockAll(address user, address tranche, uint256 configId) internal returns (uint256 id) {
        uint256 shares = ILendingPoolTranche(tranche).balanceOf(user);
        vm.recordLogs();
        vm.prank(user);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, shares, configId);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == IFixedTermDeposit.FixedTermDepositLocked.selector) {
                return uint256(logs[i - 1].topics[3]);
            }
        }
        revert("no lock");
    }

    /// @dev Deposits, one clearing, then the three locks. Leaves the test in the next epoch, before its clearing.
    function _fundAndLock() internal {
        _requestDeposit(alice, pool, tr[0], 10_000e6);
        _requestDeposit(bob, pool, tr[1], 20_000e6);
        _requestDeposit(carol, pool, tr[2], 70_000e6);
        _requestDeposit(david, pool, tr[0], 1_000e6);
        _requestDeposit(david, pool, tr[1], 2_000e6);
        _requestDeposit(david, pool, tr[2], 7_000e6);
        _clearNow();

        vm.startPrank(poolManagerAccount);
        uint256 cJr = lendingPoolManager.addLendingPoolTrancheFixedTermDeposit(
            pool, tr[0], LOCK_EPOCHS, INTEREST_RATE_FULL_PERCENT * 5 / 1000, false
        );
        uint256 cMz = lendingPoolManager.addLendingPoolTrancheFixedTermDeposit(
            pool, tr[1], LOCK_EPOCHS, INTEREST_RATE_FULL_PERCENT / 1000, false
        );
        uint256 cSr = lendingPoolManager.addLendingPoolTrancheFixedTermDeposit(
            pool, tr[2], LOCK_EPOCHS, INTEREST_RATE_FULL_PERCENT * 15 / 10000, false
        );
        vm.stopPrank();

        lockIds.push(_lockAll(alice, tr[0], cJr));
        lockIds.push(_lockAll(bob, tr[1], cMz));
        lockIds.push(_lockAll(carol, tr[2], cSr));
        _toNextEpoch();
    }

    // ――――――――――――――――――――――― per-call fee accounting check ―――――――――――――――――――――――

    struct CallTotals {
        int256 feesFromEvents;
        int256 feesExact; // sum of gross x fee / FULL_PERCENT without per-event rounding, scaled by FULL_PERCENT
        uint256 events;
        uint256 paid;
        uint256 baseEvents;
    }

    /// @dev One doClearing call, then: every accrual event of the call charges the snapshot of (tranche, epoch),
    /// which is the fee `SystemVariables` resolves for that epoch; its fee is exactly gross x fee / FULL_PERCENT; the
    /// base gross is the tranche balance x the tranche rate; and the fees the call booked (change of `feesOwedAmount`
    /// plus fees paid out) equal the sum of the event fees, which is the sum of gross x snapshot fee within one unit
    /// per accrual.
    function _checkedCall(uint256 epoch, uint256 ftBatch) internal returns (CallTotals memory t) {
        uint256 feesOwedBefore = _lp().feesOwedAmount();
        uint256[3] memory balBefore;
        for (uint256 i; i < 3; ++i) {
            balBefore[i] = _lp().balanceOf(tr[i]);
        }

        vm.recordLogs();
        _clearingCall(epoch, ftBatch);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        for (uint256 k; k < logs.length; ++k) {
            Vm.Log memory log = logs[k];
            if (log.emitter != pool) continue;
            bytes32 topic = log.topics[0];
            if (topic == ILendingPool.TrancheInterestAccrued.selector) {
                address tranche = address(uint160(uint256(log.topics[1])));
                assertEq(uint256(log.topics[2]), epoch, "event epoch");
                (uint256 gross, uint256 feeRate, uint256 fee) = abi.decode(log.data, (uint256, uint256, uint256));
                _checkRate(tranche, epoch, feeRate);
                assertEq(fee, gross * feeRate / FULL_PERCENT, "base fee != gross x fee");
                uint256 i = _trancheIdx(tranche);
                assertEq(gross, balBefore[i] * rate[i] / INTEREST_RATE_FULL_PERCENT, "base gross");
                t.feesFromEvents += int256(fee);
                t.feesExact += int256(gross * feeRate);
                ++t.events;
                ++t.baseEvents;
            } else if (topic == ILendingPool.TrancheFixedInterestDiffAccrued.selector) {
                address tranche = address(uint160(uint256(log.topics[1])));
                assertEq(uint256(log.topics[2]), epoch, "event epoch");
                (int256 gross, uint256 feeRate, int256 fee) = abi.decode(log.data, (int256, uint256, int256));
                _checkRate(tranche, epoch, feeRate);
                uint256 absGross = uint256(gross < 0 ? -gross : gross);
                int256 expected = int256(absGross * feeRate / FULL_PERCENT);
                assertEq(fee, gross < 0 ? -expected : expected, "diff fee != gross x fee");
                t.feesFromEvents += fee;
                t.feesExact += gross * int256(feeRate);
                ++t.events;
            } else if (topic == ILendingPool.PaidFees.selector) {
                t.paid += abi.decode(log.data, (uint256));
            }
        }

        int256 booked = int256(_lp().feesOwedAmount()) - int256(feesOwedBefore) + int256(t.paid);
        assertEq(booked, t.feesFromEvents, "fees booked != sum of accrual fees");
        int256 diff = booked * int256(FULL_PERCENT) - t.feesExact;
        if (diff < 0) diff = -diff;
        assertLe(uint256(diff), t.events * FULL_PERCENT, "fees booked != sum gross x snapshot fee");
    }

    function _checkRate(address tranche, uint256 epoch, uint256 feeRate) internal {
        (uint256 snap, bool isSet) = _lp().performanceFeeSnapshot(tranche, epoch);
        assertTrue(isSet, "no snapshot");
        assertEq(feeRate, snap, "event fee != snapshot");
        assertEq(feeRate, systemVariables.performanceFeeForEpoch(pool, tranche, epoch), "snapshot != resolved fee");
    }

    function _trancheIdx(address tranche) internal view returns (uint256) {
        for (uint256 i; i < 3; ++i) {
            if (tr[i] == tranche) return i;
        }
        revert("unknown tranche");
    }

    // ――――――――――――――――――――――――――――― snapshot, resolution ―――――――――――――――――――――――――――――

    /// Each tranche is charged its resolved fee, the snapshot holds it, and the events carry it.
    function test_clearing_chargesResolvedFeePerTranche() public {
        _fundAndLock();
        vm.startPrank(admin);
        systemVariables.setPoolPerformanceFee(pool, 20_00);
        systemVariables.setTranchePerformanceFee(tr[0], 0);
        systemVariables.setTranchePerformanceFee(tr[2], 35_00);
        vm.stopPrank();

        uint256 e1 = _clearNow(); // set during e1: e1 is still charged the global fee
        for (uint256 i; i < 3; ++i) {
            (uint256 fee, bool isSet) = _lp().performanceFeeSnapshot(tr[i], e1);
            assertTrue(isSet);
            assertEq(fee, GLOBAL);
        }

        _toNextEpoch();
        uint256 e2 = _clearNow();
        uint256[3] memory expected = [uint256(0), 20_00, 35_00];
        for (uint256 i; i < 3; ++i) {
            (uint256 fee,) = _lp().performanceFeeSnapshot(tr[i], e2);
            assertEq(fee, expected[i]);
        }
    }

    /// A tranche with no balance still gets its snapshot, so every cleared epoch has one per tranche.
    function test_snapshot_writtenForEmptyTranche() public {
        _requestDeposit(alice, pool, tr[2], 10_000e6);
        uint256 e = _clearNow();
        assertEq(_lp().balanceOf(tr[0]), 0);
        (uint256 fee, bool isSet) = _lp().performanceFeeSnapshot(tr[0], e);
        assertTrue(isSet);
        assertEq(fee, GLOBAL);
        (, isSet) = _lp().performanceFeeSnapshot(tr[0], e + 1);
        assertFalse(isSet);
    }

    // ――――――――――――――――――――――― F18: a change during a clearing ―――――――――――――――――――――――

    struct State {
        uint256 feesOwed;
        uint256 userOwed;
        uint256 supply;
        uint256 cash;
        uint256[3] trancheBalance;
        uint256[3] lockShares;
        uint256[4] userShares;
    }

    function _state() internal view returns (State memory s) {
        s.feesOwed = _lp().feesOwedAmount();
        s.userOwed = _lp().userOwedAmount();
        s.supply = _lp().totalSupply();
        s.cash = mockUsdc.balanceOf(pool);
        for (uint256 i; i < 3; ++i) {
            s.trancheBalance[i] = _lp().balanceOf(tr[i]);
            if (i < lockIds.length) {
                s.lockShares[i] = fixedTermDeposit.lendingPoolFixedTermDeposit(pool, lockIds[i]).trancheShares;
            }
        }
        address[4] memory users = [alice, bob, carol, david];
        for (uint256 u; u < 4; ++u) {
            for (uint256 i; i < 3; ++i) {
                s.userShares[u] += ILendingPoolTranche(tr[i]).userActiveShares(users[u]);
            }
        }
    }

    function _assertSameState(State memory a, State memory b) internal {
        assertEq(a.feesOwed, b.feesOwed, "feesOwed");
        assertEq(a.userOwed, b.userOwed, "userOwed");
        assertEq(a.supply, b.supply, "supply");
        assertEq(a.cash, b.cash, "cash");
        for (uint256 i; i < 3; ++i) {
            assertEq(a.trancheBalance[i], b.trancheBalance[i], "tranche balance");
            assertEq(a.lockShares[i], b.lockShares[i], "lock shares");
        }
        for (uint256 u; u < 4; ++u) {
            assertEq(a.userShares[u], b.userShares[u], "user shares");
        }
    }

    /// @dev kind 0: global, 1: pool override, 2: tranche override (on the discount tranche), 3: clear overrides set
    /// earlier. The change lands after the clearing's first transaction (base interest booked, one fixed-term lock
    /// processed) and before the rest of step 1.
    function _changeMidClearing(uint256 kind) internal {
        vm.startPrank(admin);
        if (kind == 0) {
            systemVariables.setPerformanceFee(2_35);
        } else if (kind == 1) {
            systemVariables.setPoolPerformanceFee(pool, 2_35);
        } else if (kind == 2) {
            systemVariables.setTranchePerformanceFee(tr[1], 2_35);
        } else {
            systemVariables.clearPoolPerformanceFee(pool);
            systemVariables.clearTranchePerformanceFee(tr[1]);
        }
        vm.stopPrank();
    }

    function _runChangeDuringClearing(uint256 kind) internal {
        _fundAndLock();
        if (kind == 3) {
            vm.startPrank(admin);
            systemVariables.setPoolPerformanceFee(pool, 30_00);
            systemVariables.setTranchePerformanceFee(tr[1], 45_00);
            vm.stopPrank();
            _clearNow();
            _toNextEpoch();
        }
        _toClearingWindow();
        uint256 e = systemVariables.currentEpochNumber();

        _checkedCall(e, 1);
        assertEq(uint8(_status(e)), uint8(ClearingStatus.STEP1_PENDING), "step 1 must be split");

        uint256 snapshot = vm.snapshot();
        _clearChecked(e);
        State memory withoutChange = _state();
        vm.revertTo(snapshot);

        _changeMidClearing(kind);
        _clearChecked(e);
        _assertSameState(_state(), withoutChange);

        // and the change is charged from the next epoch
        _toNextEpoch();
        uint256 e2 = _clearNow();
        (uint256 fee,) = _lp().performanceFeeSnapshot(tr[1], e2);
        assertEq(fee, kind == 3 ? GLOBAL : 2_35);
    }

    function test_F18_globalChangeDuringClearing_noEffect() public {
        _runChangeDuringClearing(0);
    }

    function test_F18_poolOverrideDuringClearing_noEffect() public {
        _runChangeDuringClearing(1);
    }

    function test_F18_trancheOverrideDuringClearing_noEffect() public {
        _runChangeDuringClearing(2);
    }

    function test_F18_clearOverridesDuringClearing_noEffect() public {
        _runChangeDuringClearing(3);
    }

    /// The snapshot is the second line: even if the resolved fee could change during the clearing (simulated by
    /// mocking SystemVariables), the fixed-rate steps keep the fee the base step charged.
    function test_snapshot_fixedRateStepIgnoresLiveFee() public {
        _fundAndLock();
        _toClearingWindow();
        uint256 e = systemVariables.currentEpochNumber();
        _checkedCall(e, 1);

        uint256 snapshot = vm.snapshot();
        while (_status(e) != ClearingStatus.ENDED) _clearingCall(e, 1);
        State memory expected = _state();
        vm.revertTo(snapshot);

        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.performanceFeeForEpoch.selector),
            abi.encode(uint256(45_00))
        );
        while (_status(e) != ClearingStatus.ENDED) _clearingCall(e, 1);
        vm.clearMockedCalls();
        _assertSameState(_state(), expected);
    }

    // ――――――――――――――――――――――――――――― late clearing ―――――――――――――――――――――――――――――

    /// A clearing that runs late charges the fee of the epoch it clears, not the fee of the wall-clock epoch.
    function test_backlog_chargesTheClearedEpochFee() public {
        _fundAndLock();
        uint256 e = systemVariables.currentEpochNumber();
        // e is not cleared in its window; during e + 1 the fee is changed (in force from e + 2)
        _toNextEpoch();
        vm.prank(admin);
        systemVariables.setTranchePerformanceFee(tr[1], 40_00);
        vm.prank(admin);
        systemVariables.setPerformanceFee(20_00);
        _toNextEpoch(); // e + 2: both changes in force now
        assertEq(systemVariables.performanceFeeFor(pool, tr[1]), 40_00);

        _clearChecked(e); // late, interest only
        _clearChecked(e + 1); // late, interest only
        uint256 e2 = _clearNow();
        assertEq(e2, e + 2);

        for (uint256 i; i < 3; ++i) {
            (uint256 f0,) = _lp().performanceFeeSnapshot(tr[i], e);
            (uint256 f1,) = _lp().performanceFeeSnapshot(tr[i], e + 1);
            (uint256 f2,) = _lp().performanceFeeSnapshot(tr[i], e + 2);
            assertEq(f0, GLOBAL);
            assertEq(f1, GLOBAL);
            assertEq(f2, i == 1 ? 40_00 : 20_00);
        }
    }

    // ――――――――――――――――――――――――――――― property ―――――――――――――――――――――――――――――

    /// forge-config: default.fuzz.runs = 48
    /// Property: for every clearing call, under any schedule of global / pool / tranche changes (made at any time,
    /// including between the transactions of one clearing) and with late clearings, the fees booked equal the sum
    /// over the accruals of gross interest x the snapshot fee of (tranche, epoch), and the snapshot is the fee in
    /// force for the cleared epoch (checked in `_checkedCall`). The cleared epoch's fee never depends on changes made
    /// during or after it.
    function testFuzz_feesBookedEqualGrossTimesSnapshotFee(uint256 seed) public {
        _fundAndLock();
        for (uint256 round; round < 6; ++round) {
            uint256 r = uint256(keccak256(abi.encode(seed, round)));
            _randomChange(r);
            if ((r >> 40) % 4 == 0) {
                // skip this epoch's clearing: it runs late, in the next round
                _randomChange(r >> 80);
                _toNextEpoch();
                continue;
            }
            _toClearingWindow();
            uint256 target = clearingCoordinator.nextLendingPoolClearingEpoch(pool);
            while (target <= systemVariables.currentEpochNumber()) {
                while (_status(target) != ClearingStatus.ENDED) {
                    _checkedCall(target, 1 + (r >> 120) % 2);
                    _randomChange(uint256(keccak256(abi.encode(r, target, _lp().feesOwedAmount()))));
                }
                target = clearingCoordinator.nextLendingPoolClearingEpoch(pool);
            }
            _toNextEpoch();
        }
    }

    function _randomChange(uint256 r) internal {
        uint256 action = r % 8;
        uint256 fee = (r >> 8) % (MAX_PERFORMANCE_FEE + 1);
        address tranche = tr[(r >> 32) % 3];
        vm.startPrank(admin);
        if (action == 0) systemVariables.setPerformanceFee(fee);
        else if (action == 1) systemVariables.setPoolPerformanceFee(pool, fee);
        else if (action == 2) systemVariables.clearPoolPerformanceFee(pool);
        else if (action == 3 || action == 4) systemVariables.setTranchePerformanceFee(tranche, fee);
        else if (action == 5) systemVariables.clearTranchePerformanceFee(tranche);
        vm.stopPrank();
    }

    // ――――――――――――――――――――――― upgrade from the previous implementations ―――――――――――――――――――――――

    function _upgradeSystemVariables(address implementation) internal {
        address svAdmin = address(uint160(uint256(vm.load(address(systemVariables), ERC1967Utils.ADMIN_SLOT))));
        vm.prank(address(proxyAdmin));
        ProxyAdmin(svAdmin).upgradeAndCall(ITransparentUpgradeableProxy(address(systemVariables)), implementation, "");
    }

    function _upgradePoolBeacon(address implementation) internal {
        address beacon = address(uint160(uint256(vm.load(pool, ERC1967Utils.BEACON_SLOT))));
        vm.prank(admin);
        UpgradeableBeacon(beacon).upgradeTo(implementation);
    }

    /// @dev Pool and system variables run the implementations without the mechanism.
    function _runLegacy() internal {
        _upgradeSystemVariables(address(new SystemVariablesPreFees(ksuPrice, kasuController)));
        _upgradePoolBeacon(
            address(
                new LendingPoolPreFees(
                    systemVariables,
                    address(lendingPoolManager),
                    clearingCoordinator,
                    feeManager,
                    fixedTermDeposit,
                    address(mockUsdc)
                )
            )
        );
    }

    function _upgradeToNew() internal {
        _upgradeSystemVariables(address(new SystemVariables(ksuPrice, kasuController)));
        _upgradePoolBeacon(
            address(
                new LendingPool(
                    systemVariables,
                    address(lendingPoolManager),
                    clearingCoordinator,
                    feeManager,
                    fixedTermDeposit,
                    address(mockUsdc)
                )
            )
        );
    }

    /// @dev Clears whatever is due up to and including the current epoch (late ones first), one lock per call.
    function _clearAllDue() internal {
        _toClearingWindow();
        uint256 target = clearingCoordinator.nextLendingPoolClearingEpoch(pool);
        while (target <= systemVariables.currentEpochNumber()) {
            while (_status(target) != ClearingStatus.ENDED) _clearingCall(target, 1);
            target = clearingCoordinator.nextLendingPoolClearingEpoch(pool);
        }
    }

    /// @dev Same clearings on both sides of a snapshot: the old implementations continuing, and an upgrade at that
    /// point. With no override and no fee change the results are identical to the unit.
    function _compareUpgradeAt(uint256 epochsAfter) internal {
        uint256 snapshot = vm.snapshot();
        for (uint256 k; k < epochsAfter; ++k) {
            _clearAllDue();
            _toNextEpoch();
        }
        _clearAllDue();
        State memory legacy = _state();
        vm.revertTo(snapshot);

        _upgradeToNew();
        assertEq(systemVariables.performanceFee(), GLOBAL, "global fee kept by the upgrade");
        for (uint256 k; k < epochsAfter; ++k) {
            _clearAllDue();
            _toNextEpoch();
        }
        _clearAllDue();
        _assertSameState(_state(), legacy);
    }

    /// Upgrade between clearings while fixed-term locks run (premium and discount).
    function test_upgrade_midLock_identicalToLegacy() public {
        _runLegacy();
        _fundAndLock();
        _clearAllDue();
        _toNextEpoch();
        _compareUpgradeAt(3);
    }

    /// Upgrade while clearings are overdue: the backlog is cleared by the new code with the same result.
    function test_upgrade_midBacklog_identicalToLegacy() public {
        _runLegacy();
        _fundAndLock();
        _toNextEpoch();
        _toNextEpoch(); // two epochs overdue
        assertLt(clearingCoordinator.nextLendingPoolClearingEpoch(pool), systemVariables.currentEpochNumber());
        _compareUpgradeAt(2);
    }

    /// Upgrade inside a clearing: the old code booked the base interest (no snapshot), the new code runs the rest of
    /// step 1 with the fallback (the fee resolved for that epoch), with the same result.
    function test_upgrade_midClearing_identicalToLegacy() public {
        _runLegacy();
        _fundAndLock();
        _toClearingWindow();
        uint256 e = systemVariables.currentEpochNumber();
        _clearingCall(e, 1);
        assertEq(uint8(_status(e)), uint8(ClearingStatus.STEP1_PENDING));
        _compareUpgradeAt(2);

        // the upgraded run (kept by `_compareUpgradeAt`): no snapshot for e, which the old code started; snapshots
        // from e + 1 on
        for (uint256 i; i < 3; ++i) {
            (, bool isSet) = _lp().performanceFeeSnapshot(tr[i], e);
            assertFalse(isSet);
            (, isSet) = _lp().performanceFeeSnapshot(tr[i], e + 1);
            assertTrue(isSet);
        }
    }

    /// A live fee above the cap, set with the old instant setter before the upgrade, keeps being charged exactly as
    /// the old code charges it, and cannot be set again after the upgrade.
    function test_upgrade_liveFeeAboveCap_keepsBeingCharged() public {
        _runLegacy();
        vm.prank(admin);
        SystemVariablesPreFees(address(systemVariables)).setPerformanceFee(60_00);
        _fundAndLock();
        _clearAllDue();
        _toNextEpoch();

        uint256 snapshot = vm.snapshot();
        _clearAllDue();
        _toNextEpoch();
        _clearAllDue();
        State memory legacy = _state();
        vm.revertTo(snapshot);

        _upgradeToNew();
        uint256 e = systemVariables.currentEpochNumber();
        assertEq(systemVariables.performanceFee(), 60_00, "above-cap fee kept by the upgrade");
        vm.prank(admin);
        vm.expectRevert(InvalidConfiguration.selector);
        systemVariables.setPerformanceFee(60_00);

        _clearAllDue();
        _toNextEpoch();
        _clearAllDue();
        _assertSameState(_state(), legacy);
        for (uint256 i; i < 3; ++i) {
            (uint256 fee, bool isSet) = _lp().performanceFeeSnapshot(tr[i], e + 1);
            assertTrue(isSet);
            assertEq(fee, 60_00, "charged at the live fee");
        }
    }

    /// The upgrade does not change the fee of any epoch: earlier epochs and the current one resolve to the global
    /// fee in force at the upgrade, and the first change after it starts in the next epoch.
    function test_upgrade_feeOfPastEpochsUnchanged() public {
        _runLegacy();
        _fundAndLock();
        _clearAllDue();
        _toNextEpoch();
        uint256 e = systemVariables.currentEpochNumber();
        _upgradeToNew();
        for (uint256 k; k <= e; ++k) {
            assertEq(systemVariables.performanceFeeForEpoch(pool, tr[1], k), GLOBAL);
        }
        vm.prank(admin);
        systemVariables.setPerformanceFee(30_00);
        assertEq(systemVariables.performanceFeeForEpoch(pool, tr[1], e), GLOBAL);
        assertEq(systemVariables.performanceFeeForEpoch(pool, tr[1], e + 1), 30_00);
    }
}
