// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../_utils/LendingPoolTestUtils.sol";
import "./legacy/FixedTermDepositLegacy.sol";

/**
 * @notice Batch 2026-11, stage FIXEDTERM: stopped pools (F1), the fixed-rate epoch rule (F7) and the manual lock
 * floor (F8: no zero-share locks, no lock worth less than the tranche's minimum deposit).
 * One-tranche pool, base rate 0.1% per epoch, fixed rate 0.2% per epoch: every paid clearing mints premium shares to
 * the lock, so "paid" is observable as an increase of the lender's total shares (free + locked).
 */
contract FixedTermDepositEpochAndStopTest is LendingPoolTestUtils {
    uint256 internal constant BASE_RATE = INTEREST_RATE_FULL_PERCENT / 1000;
    uint256 internal constant FIXED_RATE = BASE_RATE * 2;
    uint256 internal constant DEPOSIT = 100_000 * 1e6;
    uint256 internal constant POOL_MIN_DEPOSIT = 1e6;

    address internal pool;
    address internal tranche;

    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();
        __lendingPool_setUp();

        skip(1 weeks);
        (pool, tranche) = _createPool("FT1", "FT1");
    }

    // ――――――――――――――――――――――――――――――――― helpers ―――――――――――――――――――――――――――――――――

    function _createPool(string memory name, string memory symbol) internal returns (address, address) {
        CreateTrancheConfig[] memory tranches = new CreateTrancheConfig[](1);
        tranches[0] = CreateTrancheConfig(100_00, BASE_RATE, POOL_MIN_DEPOSIT, type(uint256).max);
        LendingPoolDeployment memory lpd = _createLendingPoolFromConfig(
            CreatePoolConfig({
                poolName: name,
                poolSymbol: symbol,
                targetExcessLiquidityPercentage: 0,
                minExcessLiquidityPercentage: 0,
                tranches: tranches,
                poolAdmin: lendingPoolAdminAccount,
                drawRecipient: poolFundsManagerAccount,
                desiredDrawAmount: 0
            })
        );
        return (lpd.lendingPool, lpd.tranches[0]);
    }

    function _addConfig(uint256 duration) internal returns (uint256 configId) {
        vm.prank(poolManagerAccount);
        configId = lendingPoolManager.addLendingPoolTrancheFixedTermDeposit(pool, tranche, duration, FIXED_RATE, false);
    }

    function _isStopped(address lendingPool) internal view returns (bool) {
        return LendingPool(lendingPool).isLendingPoolStopped();
    }

    function _toNextEpoch() internal {
        vm.warp(systemVariables.nextEpochStartTimestamp() + 1 hours);
    }

    function _toClearingWindow() internal {
        uint256 windowStart = systemVariables.nextEpochStartTimestamp() - 12 hours;
        if (block.timestamp < windowStart) vm.warp(windowStart);
    }

    /// @dev Runs the whole clearing of the current epoch for `lendingPool` (accepting every deposit while running).
    function _clear(address lendingPool) internal returns (uint256 epoch) {
        _toClearingWindow();
        epoch = systemVariables.currentEpochNumber();
        _clearEpoch(lendingPool, epoch, type(uint256).max);
    }

    /// @dev While the pool runs, everything it holds is drawn (excess liquidity is a share of the owed amount, so
    /// deposits are accepted only against a draw). A stopped pool clears with its zeroed default configuration.
    function _clearEpoch(address lendingPool, uint256 epoch, uint256 ftBatch) internal {
        if (systemVariables.isClearingTime() && !userManager.areUserEpochLoyaltyLevelProcessed(epoch)) {
            userManager.batchCalculateUserLoyaltyLevels(type(uint256).max);
        }
        uint256[] memory ratios = new uint256[](1);
        ratios[0] = 100_00;
        bool stopped = _isStopped(lendingPool);
        uint256 draw = stopped ? 0 : clearingCoordinator.lendingPoolMaxDrawAmount(lendingPool);
        _doClearing(
            poolClearingManagerAccount,
            lendingPool,
            epoch,
            ftBatch,
            type(uint256).max,
            type(uint256).max,
            ClearingConfiguration(draw, ratios, 0, 0),
            !stopped
        );
    }

    /// @dev Repays everything owed and stops the pool (outside a pending clearing).
    function _repayAndStop(address lendingPool) internal {
        uint256 owed = ILendingPool(lendingPool).userOwedAmount() + ILendingPool(lendingPool).feesOwedAmount();
        if (owed > 0) _repayOwedFunds(poolFundsManagerAccount, poolFundsManagerAccount, lendingPool, owed);
        _stop(poolManagerAccount, lendingPool);
    }

    function _lockShares(address lendingPool, uint256 id) internal view returns (uint256) {
        return fixedTermDeposit.lendingPoolFixedTermDeposit(lendingPool, id).trancheShares;
    }

    function _lockExists(address lendingPool, uint256 id) internal view returns (bool) {
        return fixedTermDeposit.lendingPoolFixedTermDeposit(lendingPool, id).user != address(0);
    }

    /// @dev All tranche shares the user owns: free plus locked in `ids`.
    function _totalShares(address user, uint256[] memory ids) internal view returns (uint256 total) {
        total = ILendingPoolTranche(tranche).balanceOf(user);
        for (uint256 i; i < ids.length; ++i) {
            UserLendingPoolFixedTermDeposit memory d = fixedTermDeposit.lendingPoolFixedTermDeposit(pool, ids[i]);
            if (d.user == user) total += d.trancheShares;
        }
    }

    function _ids(uint256 id) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    function _fundFlexible(address user) internal {
        _requestDeposit(user, pool, tranche, DEPOSIT);
    }

    function _lockAllManually(address user, uint256 configId) internal returns (uint256 id) {
        uint256 shares = ILendingPoolTranche(tranche).balanceOf(user);
        vm.recordLogs();
        vm.prank(user);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, shares, configId);
        id = _lastLockedId();
    }

    function _lastLockedId() internal returns (uint256) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == IFixedTermDeposit.FixedTermDepositLocked.selector) {
                return uint256(logs[i - 1].topics[3]);
            }
        }
        revert("no lock");
    }

    function _custodyMatchesLocks(address lendingPool, address tranche_) internal view returns (bool) {
        uint256[] memory ids = fixedTermDeposit.lendingPoolFixedTermDepositIds(lendingPool);
        uint256 sum;
        for (uint256 i; i < ids.length; ++i) {
            sum += _lockShares(lendingPool, ids[i]);
        }
        return ILendingPoolTranche(tranche_).balanceOf(address(fixedTermDeposit)) == sum;
    }

    // ――――――――――――――――――――――――――― F7: one epoch rule ―――――――――――――――――――――――――――

    /// A manual lock made during epoch E (before E's clearing) is not paid by clearing E, is paid by clearings
    /// E+1 .. E+D, and is released by clearing E+D: exactly D fixed-rate epochs.
    function test_manualLockBeforeClearing_paidExactlyDuration() public {
        uint256 configId = _addConfig(3);
        _fundFlexible(alice);
        _clear(pool);
        _toNextEpoch();

        uint256 lockEpoch = systemVariables.currentEpochNumber();
        uint256 id = _lockAllManually(alice, configId);
        UserLendingPoolFixedTermDeposit memory lock = fixedTermDeposit.lendingPoolFixedTermDeposit(pool, id);
        assertEq(lock.epochLockNumber, lockEpoch);
        assertEq(lock.epochUnlockNumber, lockEpoch + 3);

        uint256 paid;
        for (uint256 k; k <= 4; ++k) {
            uint256 before = _totalShares(alice, _ids(id));
            uint256 epoch = _clear(pool);
            bool wasPaid = _totalShares(alice, _ids(id)) > before;
            if (wasPaid) ++paid;
            assertEq(wasPaid, epoch > lockEpoch && epoch <= lockEpoch + 3, "paid outside the locked epochs");
            assertEq(_lockExists(pool, id), epoch < lockEpoch + 3, "lock not released at its unlock epoch");
            _toNextEpoch();
        }
        assertEq(paid, 3);
    }

    /// A manual lock made in the clearing window after the epoch's clearing ended is locked for the whole of the
    /// next epoch: it is paid from the next clearing on, D times.
    function test_manualLockAfterClearing_paidExactlyDuration() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        uint256 lockEpoch = _clear(pool);
        uint256 id = _lockAllManually(alice, configId);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDeposit(pool, id).epochLockNumber, lockEpoch);

        uint256 paid;
        for (uint256 k; k < 3; ++k) {
            _toNextEpoch();
            uint256 before = _totalShares(alice, _ids(id));
            _clear(pool);
            if (_totalShares(alice, _ids(id)) > before) ++paid;
        }
        assertEq(paid, 2);
        assertFalse(_lockExists(pool, id));
    }

    /// An automatic lock is created in step 4 of clearing E (after step 1), starts at E and is paid E+1 .. E+D.
    function test_autoLock_paidExactlyDuration() public {
        uint256 configId = _addConfig(2);
        _requestFixedTermDeposit(alice, pool, tranche, DEPOSIT, configId);
        uint256 lockEpoch = _clear(pool);
        uint256[] memory ids = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool);
        assertEq(ids.length, 1);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDeposit(pool, ids[0]).epochLockNumber, lockEpoch);

        uint256 paid;
        for (uint256 k; k < 3; ++k) {
            _toNextEpoch();
            uint256 before = _totalShares(alice, ids);
            _clear(pool);
            if (_totalShares(alice, ids) > before) ++paid;
        }
        assertEq(paid, 2);
        assertFalse(_lockExists(pool, ids[0]));
    }

    /// A fixed-term deposit request carried over to a later clearing (its own epoch's clearing ran late and only
    /// applied interest) starts its lock at the clearing that accepts it, so it still gets its full term.
    function test_autoLock_carriedOverRequest_startsAtAcceptingClearing() public {
        uint256 configId = _addConfig(2);
        _requestFixedTermDeposit(alice, pool, tranche, DEPOSIT, configId);
        uint256 requestEpoch = systemVariables.currentEpochNumber();

        // the clearing of the request epoch runs late: interest only, requests stay pending
        _toNextEpoch();
        _clearEpoch(pool, requestEpoch, type(uint256).max);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);

        uint256 acceptEpoch = _clear(pool);
        uint256[] memory ids = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool);
        assertEq(ids.length, 1);
        UserLendingPoolFixedTermDeposit memory lock = fixedTermDeposit.lendingPoolFixedTermDeposit(pool, ids[0]);
        assertEq(lock.epochLockNumber, acceptEpoch);
        assertEq(lock.epochUnlockNumber, acceptEpoch + 2);

        uint256 paid;
        for (uint256 k; k < 3; ++k) {
            _toNextEpoch();
            uint256 before = _totalShares(alice, ids);
            _clear(pool);
            if (_totalShares(alice, ids) > before) ++paid;
        }
        assertEq(paid, 2);
    }

    struct FuzzRun {
        uint256 duration;
        uint256 kind;
        uint256 stopAfter;
        uint256 id;
        uint256 createdAt;
        uint256 paid;
        uint256 fullEpochs;
        bool stopped;
        bool lockAliveAtStop;
    }

    /// Property (F7): for any lock, the clearings that pay the fixed rate are exactly the epochs the lock was held
    /// for the whole of: it existed at the epoch's start and still exists at the epoch's clearing. Without a stop
    /// that is exactly `duration` epochs. With a stop (F1) nothing is paid from the stop on.
    /// Kinds: 0 automatic (created in clearing step 4), 1 manual mid-epoch before the clearing, 2 manual in the
    /// clearing window after the clearing.
    function testFuzz_fixedRateEpochsEqualFullEpochsLocked(uint8 durationSeed, uint8 kindSeed, uint8 stopSeed) public {
        FuzzRun memory r;
        r.duration = 1 + uint256(durationSeed) % 5;
        r.kind = uint256(kindSeed) % 3;
        // 0: never stop; otherwise stop after `stopAfter - 1` clearings that follow the lock
        r.stopAfter = uint256(stopSeed) % (r.duration + 2);
        uint256 configId = _addConfig(r.duration);

        _fundFlexible(bob); // another lender in the tranche
        if (r.kind == 0) {
            _requestFixedTermDeposit(alice, pool, tranche, DEPOSIT, configId);
            _clear(pool);
            r.id = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool)[0];
            r.createdAt = block.timestamp;
        } else {
            _fundFlexible(alice);
            _clear(pool);
            if (r.kind == 1) _toNextEpoch();
            r.createdAt = block.timestamp;
            r.id = _lockAllManually(alice, configId);
        }

        for (uint256 k = 1; k <= r.duration + 2; ++k) {
            if (r.stopAfter == k) {
                r.lockAliveAtStop = _lockExists(pool, r.id);
                _repayAndStop(pool);
                r.stopped = true;
            }
            // kind 1 locked mid-epoch: that epoch's clearing comes first
            if (k > 1 || r.kind != 1) _toNextEpoch();
            _toClearingWindow();
            uint256 epoch = systemVariables.currentEpochNumber();
            bool full = _lockExists(pool, r.id) && r.createdAt < systemVariables.epochStartTimestamp(epoch);
            uint256 before = _totalShares(alice, _ids(r.id));
            _clearEpoch(pool, epoch, type(uint256).max);
            bool wasPaid = _totalShares(alice, _ids(r.id)) > before;

            assertEq(wasPaid, full && !r.stopped, "fixed rate paid for an epoch not locked in full, or after stop");
            if (full && !r.stopped) ++r.fullEpochs;
            if (wasPaid) ++r.paid;
            assertTrue(_custodyMatchesLocks(pool, tranche), "custody != sum of lock shares");
        }

        assertEq(r.paid, r.fullEpochs);
        if (!r.stopped || !r.lockAliveAtStop) {
            assertEq(r.paid, r.duration, "lock not paid exactly its duration");
        }
        assertFalse(_lockExists(pool, r.id), "lock outlived its unlock epoch");
        if (r.stopped) {
            assertEq(ILendingPool(pool).userOwedAmount() + ILendingPool(pool).feesOwedAmount(), 0);
        }
    }

    // ――――――――――――――――――――― F7: locks that predate the upgrade ―――――――――――――――――――――

    struct UpgradeRun {
        uint256 bobId; // automatic, made by clearing E1
        uint256 carolId; // manual, made mid E1 (legacy already paid E1)
        uint256 aliceId; // manual, made mid E2, before the upgrade and before clearing E2
        uint256 e2;
        bool[8] bobPaid;
        bool[8] carolPaid;
        bool[8] alicePaid;
        uint256 bobFinal;
        uint256 carolFinal;
        uint256 aliceFinal;
    }

    /// @dev Each test proxy has its own ProxyAdmin (OZ v5), owned by the shared `proxyAdmin` contract.
    function _upgradeFixedTermDeposit(address implementation) internal {
        address ftdAdmin = address(uint160(uint256(vm.load(address(fixedTermDeposit), ERC1967Utils.ADMIN_SLOT))));
        vm.prank(address(proxyAdmin));
        ProxyAdmin(ftdAdmin).upgradeAndCall(ITransparentUpgradeableProxy(address(fixedTermDeposit)), implementation, "");
    }

    function _runClearingsAfterUpgradePoint(UpgradeRun memory r, uint256 count) internal {
        for (uint256 k; k < count; ++k) {
            if (k > 0) _toNextEpoch();
            uint256 b = _totalShares(bob, _ids(r.bobId));
            uint256 c = _totalShares(carol, _ids(r.carolId));
            uint256 a = _totalShares(alice, _ids(r.aliceId));
            _clear(pool);
            r.bobPaid[k] = _totalShares(bob, _ids(r.bobId)) > b;
            r.carolPaid[k] = _totalShares(carol, _ids(r.carolId)) > c;
            r.alicePaid[k] = _totalShares(alice, _ids(r.aliceId)) > a;
        }
        r.bobFinal = ILendingPoolTranche(tranche).balanceOf(bob);
        r.carolFinal = ILendingPoolTranche(tranche).balanceOf(carol);
        r.aliceFinal = ILendingPoolTranche(tranche).balanceOf(alice);
    }

    /// Locks created by the old implementation keep every payment still due under the old schedule after the
    /// upgrade (same clearings, same amounts), except the one the old code paid wrongly: a manual lock made during
    /// an epoch whose clearing has not run yet is no longer paid for that partial epoch. That lock is still paid
    /// its full duration.
    function test_upgradeMidLock_liveLocksKeepTheirSchedule() public {
        uint256 duration = 3;
        // run the old implementation behind the live proxy
        FixedTermDepositLegacy legacyImpl = new FixedTermDepositLegacy(systemVariables);
        FixedTermDeposit newImpl = new FixedTermDeposit(systemVariables);
        _upgradeFixedTermDeposit(address(legacyImpl));

        uint256 configId = _addConfig(duration);
        UpgradeRun memory r;

        _fundFlexible(alice);
        _fundFlexible(carol);
        _clear(pool); // E0
        _toNextEpoch(); // E1
        _requestFixedTermDeposit(bob, pool, tranche, DEPOSIT, configId);
        r.carolId = _lockAllManually(carol, configId); // mid E1
        _clear(pool); // E1: legacy pays carol for E1; bob's lock is created
        r.bobId = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool)[1];
        assertEq(fixedTermDeposit.lendingPoolFixedTermDeposit(pool, r.bobId).user, bob);
        _toNextEpoch(); // E2
        r.e2 = systemVariables.currentEpochNumber();
        r.aliceId = _lockAllManually(alice, configId); // mid E2

        uint256 snapshot = vm.snapshot();

        // A: the old implementation continues
        UpgradeRun memory legacyRun;
        (legacyRun.bobId, legacyRun.carolId, legacyRun.aliceId) = (r.bobId, r.carolId, r.aliceId);
        _runClearingsAfterUpgradePoint(legacyRun, duration + 2);

        vm.revertTo(snapshot);

        // B: upgrade now (mid-lock for all three), then the same clearings
        _upgradeFixedTermDeposit(address(newImpl));
        UpgradeRun memory upgradedRun;
        (upgradedRun.bobId, upgradedRun.carolId, upgradedRun.aliceId) = (r.bobId, r.carolId, r.aliceId);
        _runClearingsAfterUpgradePoint(upgradedRun, duration + 2);

        for (uint256 k; k < duration + 2; ++k) {
            assertEq(upgradedRun.bobPaid[k], legacyRun.bobPaid[k], "auto lock schedule changed");
            assertEq(upgradedRun.carolPaid[k], legacyRun.carolPaid[k], "manual lock schedule changed");
            // alice: the clearing of her lock epoch (k = 0) is the only difference
            assertEq(upgradedRun.alicePaid[k], k == 0 ? false : legacyRun.alicePaid[k], "alice schedule");
        }
        assertTrue(legacyRun.alicePaid[0], "legacy paid the partial lock epoch");

        // bob and carol end with the same shares (alice's one fewer premium moves the share price by rounding only)
        // tolerance: one asset unit's worth of shares (shares carry 12 more decimals than the asset)
        assertApproxEqAbs(upgradedRun.bobFinal, legacyRun.bobFinal, 1e12);
        assertApproxEqAbs(upgradedRun.carolFinal, legacyRun.carolFinal, 1e12);
        assertLt(upgradedRun.aliceFinal, legacyRun.aliceFinal);

        // after the upgrade point: bob E2 .. E1 + D (D, his whole term), carol E2 .. E1 + D (D; the E1 payment
        // made before the upgrade stands), alice E3 .. E2 + D (D, where the old code paid D + 1)
        uint256 bobCount;
        uint256 carolCount;
        uint256 aliceCount;
        uint256 aliceLegacyCount;
        for (uint256 k; k < duration + 2; ++k) {
            if (upgradedRun.bobPaid[k]) ++bobCount;
            if (upgradedRun.carolPaid[k]) ++carolCount;
            if (upgradedRun.alicePaid[k]) ++aliceCount;
            if (legacyRun.alicePaid[k]) ++aliceLegacyCount;
        }
        assertEq(bobCount, duration);
        assertEq(carolCount, duration);
        assertEq(aliceCount, duration);
        assertEq(aliceLegacyCount, duration + 1);
    }

    // ――――――――――――――――――――――――――――― F1: stopped pool ―――――――――――――――――――――――――――――

    function _poolWithAutoLock(uint256 duration) internal returns (uint256 id) {
        uint256 configId = _addConfig(duration);
        _fundFlexible(bob);
        _requestFixedTermDeposit(alice, pool, tranche, DEPOSIT, configId);
        _clear(pool);
        id = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool)[0];
    }

    /// After stop, clearings book no interest and the lock's shares do not move; interest applied before the stop
    /// stands.
    function test_stop_noInterestAfterStop() public {
        uint256 id = _poolWithAutoLock(4);
        _toNextEpoch();
        _clear(pool); // paid
        uint256 sharesAtStop = _lockShares(pool, id);
        _repayAndStop(pool);

        for (uint256 k; k < 2; ++k) {
            _toNextEpoch();
            uint256 supplyBefore = ILendingPoolTranche(tranche).totalSupply();
            uint256 assetsBefore = ILendingPool(pool).balanceOf(tranche);
            _clear(pool);
            assertEq(ILendingPool(pool).userOwedAmount() + ILendingPool(pool).feesOwedAmount(), 0);
            assertEq(_lockShares(pool, id), sharesAtStop);
            assertEq(ILendingPoolTranche(tranche).totalSupply(), supplyBefore);
            assertEq(ILendingPool(pool).balanceOf(tranche), assetsBefore);
        }
        assertTrue(_custodyMatchesLocks(pool, tranche));
    }

    /// The lending pool itself refuses to apply a fixed-rate difference once stopped.
    function test_stop_applyFixedRateInterests_isNoop() public {
        _poolWithAutoLock(4);
        _repayAndStop(pool);
        uint256 supplyBefore = ILendingPoolTranche(tranche).totalSupply();
        vm.prank(address(fixedTermDeposit));
        ILendingPool(pool).applyFixedRateInterests(alice, tranche, 1_000 * 1e6, FIXED_RATE, 99);
        assertEq(ILendingPoolTranche(tranche).totalSupply(), supplyBefore);
        assertEq(ILendingPool(pool).userOwedAmount() + ILendingPool(pool).feesOwedAmount(), 0);
    }

    function test_stop_manualLockReverts() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        _clear(pool);
        _repayAndStop(pool);
        _toNextEpoch();

        vm.prank(alice);
        vm.expectRevert(ILendingPoolErrors.LendingPoolIsStopped.selector);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 1e6, configId);
    }

    function test_stop_automaticLockReverts() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        _clear(pool);
        _repayAndStop(pool);

        vm.prank(ILendingPool(pool).pendingPool());
        vm.expectRevert(ILendingPoolErrors.LendingPoolIsStopped.selector);
        fixedTermDeposit.lockFixedTermDepositAutomatically(alice, pool, tranche, 1e6, configId, 0, POOL_MIN_DEPOSIT);
    }

    /// The lender exits for exactly the locked shares, with no penalty; custody stays equal to the live locks.
    function test_stop_lenderExit_exactShares() public {
        uint256 id = _poolWithAutoLock(4);
        _toNextEpoch();
        _clear(pool);
        _repayAndStop(pool);
        _toNextEpoch();

        uint256 locked = _lockShares(pool, id);
        uint256 balanceBefore = ILendingPoolTranche(tranche).balanceOf(alice);
        uint256 activeBefore = ILendingPoolTranche(tranche).userActiveShares(alice);

        vm.expectEmit(true, true, true, true, address(fixedTermDeposit));
        emit IFixedTermDeposit.FixedTermDepositEnded(pool, id);
        vm.prank(alice);
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, id, 0);

        assertEq(ILendingPoolTranche(tranche).balanceOf(alice), balanceBefore + locked);
        assertEq(ILendingPoolTranche(tranche).userActiveShares(alice), activeBefore);
        assertFalse(_lockExists(pool, id));
        assertEq(ILendingPoolTranche(tranche).balanceOf(address(fixedTermDeposit)), 0);

        // the shares are free: the lender can request a normal withdrawal
        _requestWithdrawal(alice, pool, tranche, balanceBefore + locked);
    }

    function test_stop_lenderExit_wrongIndexHint() public {
        uint256 configId = _addConfig(4);
        _fundFlexible(alice);
        _fundFlexible(bob);
        _clear(pool);
        uint256 aliceId = _lockAllManually(alice, configId);
        uint256 bobId = _lockAllManually(bob, configId);
        _repayAndStop(pool);

        vm.prank(alice);
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, aliceId, 7);
        assertFalse(_lockExists(pool, aliceId));
        assertTrue(_lockExists(pool, bobId));
        assertTrue(_custodyMatchesLocks(pool, tranche));

        vm.prank(bob);
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, bobId, 0);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);
        assertEq(ILendingPoolTranche(tranche).balanceOf(address(fixedTermDeposit)), 0);
    }

    function test_stop_lenderExit_notStopped_reverts() public {
        uint256 id = _poolWithAutoLock(4);
        vm.prank(alice);
        vm.expectRevert(ILendingPoolErrors.LendingPoolIsNotStopped.selector);
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, id, 0);
    }

    function test_stop_lenderExit_notOwner_reverts() public {
        uint256 id = _poolWithAutoLock(4);
        _repayAndStop(pool);
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IFixedTermDeposit.InvalidLendingPoolFixedTermDepositUser.selector, pool, id, bob)
        );
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, id, 0);
    }

    function test_stop_lenderExit_unknownId_reverts() public {
        _poolWithAutoLock(4);
        _repayAndStop(pool);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IFixedTermDeposit.InvalidFixedTermDepositId.selector, pool, 5));
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, 5, 0);
    }

    function test_stop_lenderExit_onlyThroughManager() public {
        uint256 id = _poolWithAutoLock(4);
        _repayAndStop(pool);
        vm.prank(alice);
        vm.expectRevert(ILendingPoolErrors.OnlyLendingPoolManager.selector);
        fixedTermDeposit.exitStoppedPoolFixedTermDeposit(alice, pool, id, 0);
    }

    function test_stop_lenderExit_whenPaused_reverts() public {
        uint256 id = _poolWithAutoLock(4);
        _repayAndStop(pool);
        vm.prank(admin);
        KasuController(address(kasuController)).pause();
        vm.prank(alice);
        vm.expectRevert();
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, id, 0);
    }

    /// The exit is refused only while step 1 of a clearing is half processed (it would move a lock the step has
    /// not reached yet); before the step starts and after it ends it works, even when the clearing is overdue.
    function test_stop_lenderExit_blockedOnlyDuringStep1() public {
        uint256 configId = _addConfig(6);
        _fundFlexible(alice);
        _fundFlexible(bob);
        _fundFlexible(carol);
        _clear(pool);
        uint256 aliceId = _lockAllManually(alice, configId);
        uint256 bobId = _lockAllManually(bob, configId);
        uint256 carolId = _lockAllManually(carol, configId);
        _repayAndStop(pool);

        // overdue clearing: the pool's clearing is pending, step 1 not started -> exit allowed
        _toNextEpoch();
        _toNextEpoch();
        assertTrue(clearingCoordinator.isLendingPoolClearingPending(pool));
        vm.prank(carol);
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, carolId, 2);
        uint256 overdueEpoch = clearingCoordinator.nextLendingPoolClearingEpoch(pool);

        // step 1 half processed (batch of one out of two)
        _clearEpoch(pool, overdueEpoch, 1);
        assertEq(
            uint256(fixedTermDeposit.fixedTermDepositsClearingPerEpochStatus(pool, overdueEpoch)),
            uint256(TaskStatus.PENDING)
        );
        vm.prank(alice);
        vm.expectRevert(ILendingPoolErrors.ClearingIsPending.selector);
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, aliceId, 0);

        // step 1 finished (the late clearing ends right after it)
        _clearEpoch(pool, overdueEpoch, 1);
        vm.prank(alice);
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, aliceId, 0);
        vm.prank(bob);
        lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, bobId, 0);
        assertEq(ILendingPoolTranche(tranche).balanceOf(address(fixedTermDeposit)), 0);
    }

    /// A lock that matures in a stopped pool is released at its unlock clearing for exactly its shares; a requested
    /// withdrawal becomes a priority withdrawal request as before.
    function test_stop_maturedLock_releasedWithoutPremium() public {
        uint256 id = _poolWithAutoLock(2);
        vm.prank(alice);
        lendingPoolManager.requestFixedTermDepositWithdrawal(pool, id);
        _toNextEpoch();
        _clear(pool); // paid once
        _repayAndStop(pool);
        uint256 locked = _lockShares(pool, id);
        uint256 assetsLocked = ILendingPoolTranche(tranche).convertToAssets(locked);
        uint256 usdcBefore = mockUsdc.balanceOf(alice);

        _toNextEpoch();
        _clear(pool); // unlock epoch: step 1 releases the lock into a priority withdrawal, step 4 pays it
        assertFalse(_lockExists(pool, id));
        assertEq(ILendingPoolTranche(tranche).balanceOf(address(fixedTermDeposit)), 0);
        assertEq(ILendingPoolTranche(tranche).balanceOf(alice), 0);
        // paid at the stop-time share price: nothing accrued after the stop
        assertApproxEqAbs(mockUsdc.balanceOf(alice), usdcBefore + assetsLocked, 1);
        assertEq(ILendingPool(pool).userOwedAmount() + ILendingPool(pool).feesOwedAmount(), 0);
    }

    /// `stop` does not touch the locks: its gas does not depend on how many there are (same pool and state,
    /// one lock against sixty).
    function test_stop_gasIndependentOfLockCount() public {
        uint256 configId = _addConfig(8);
        _fundFlexible(alice);
        _clear(pool);
        uint256 minShares = ILendingPoolTranche(tranche).previewWithdraw(POOL_MIN_DEPOSIT);
        vm.prank(alice);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, minShares, configId);
        uint256 owed = ILendingPool(pool).userOwedAmount() + ILendingPool(pool).feesOwedAmount();
        _repayOwedFunds(poolFundsManagerAccount, poolFundsManagerAccount, pool, owed);

        uint256 snapshot = vm.snapshot();
        uint256 gasOneLock = _stopGas();
        vm.revertTo(snapshot);

        vm.startPrank(alice);
        for (uint256 i; i < 59; ++i) {
            lendingPoolManager.lockDepositForFixedTerm(pool, tranche, minShares, configId);
        }
        vm.stopPrank();
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 60);
        uint256 gasSixtyLocks = _stopGas();

        assertEq(gasSixtyLocks, gasOneLock);
    }

    function _stopGas() internal returns (uint256 used) {
        vm.prank(poolManagerAccount);
        uint256 g = gasleft();
        lendingPoolManager.stopLendingPool(pool);
        used = g - gasleft();
        assertTrue(_isStopped(pool));
    }

    // ―――――――――――――――――――――――――― F8: zero-share and dust locks ――――――――――――――――――――――――――

    function test_manualLock_zeroShares_reverts() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        _clear(pool);
        _toNextEpoch();

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IFixedTermDeposit.FixedTermDepositZeroShares.selector, pool));
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 0, configId);

        // a lender without shares cannot add a lock either
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(IFixedTermDeposit.FixedTermDepositZeroShares.selector, pool));
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 0, configId);

        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);
    }

    /// An automatic lock of zero shares (a dust acceptance rounding down) creates nothing and does not revert, so
    /// it can never stop a clearing.
    function test_autoLock_zeroShares_noLockNoRevert() public {
        uint256 configId = _addConfig(2);
        vm.prank(ILendingPool(pool).pendingPool());
        fixedTermDeposit.lockFixedTermDepositAutomatically(alice, pool, tranche, 0, configId, 0, POOL_MIN_DEPOSIT);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);
    }

    // ―――――――――――――――――― REFIX-2: automatic locks and the minimum ――――――――――――――――――

    event FixedTermDepositAutoLockSkipped(
        address indexed user,
        address indexed lendingPool,
        address indexed tranche,
        uint256 configId,
        uint256 trancheShares,
        uint256 lockAssets,
        uint256 minDepositAmount
    );

    function _autoLockSkippedFor(address user) internal returns (bool) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(fixedTermDeposit)
                    && logs[i].topics[0] == FixedTermDepositAutoLockSkipped.selector
                    && logs[i].topics[1] == bytes32(uint256(uint160(user)))
            ) return true;
        }
        return false;
    }

    function _setMinimum(uint256 minimum) internal {
        vm.prank(poolManagerAccount);
        lendingPoolManager.updateMinimumDepositAmount(pool, tranche, minimum);
    }

    /// @dev Clears the current epoch drawing exactly `draw` (no excess liquidity: deposits are accepted only against
    /// the draw).
    function _clearWithDraw(uint256 draw) internal {
        _toClearingWindow();
        uint256 epoch = systemVariables.currentEpochNumber();
        if (!userManager.areUserEpochLoyaltyLevelProcessed(epoch)) {
            userManager.batchCalculateUserLoyaltyLevels(type(uint256).max);
        }
        uint256[] memory ratios = new uint256[](1);
        ratios[0] = 100_00;
        _doClearing(
            poolClearingManagerAccount,
            pool,
            epoch,
            type(uint256).max,
            type(uint256).max,
            type(uint256).max,
            ClearingConfiguration(draw, ratios, 0, 0),
            true
        );
    }

    /// The re-audit lead, established on the code: a request holds at least the minimum when it is made, but step 4
    /// accepts it pro-rata, so the accepted part (and therefore the automatic lock) can be worth far less than the
    /// minimum. Before REFIX-2 this created a 10k lock under a 50k minimum. Now no lock is created, the accepted
    /// shares stay with the lender unlocked, the rest is refunded and the clearing finishes.
    function test_autoLock_partialAcceptanceBelowMinimum_skipped() public {
        uint256 configId = _addConfig(2);
        _setMinimum(50_000e6);
        _requestFixedTermDeposit(alice, pool, tranche, DEPOSIT, configId); // 100k, above the minimum
        _requestDeposit(bob, pool, tranche, DEPOSIT); // 100k flexible
        uint256 aliceCashBefore = mockUsdc.balanceOf(alice);

        vm.recordLogs();
        _clearWithDraw(20_000e6); // 10% of the requests is accepted
        assertTrue(_autoLockSkippedFor(alice), "skip event");

        assertFalse(clearingCoordinator.isLendingPoolClearingPending(pool), "clearing finished");
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0, "no lock below the minimum");
        uint256 aliceShares = ILendingPoolTranche(tranche).balanceOf(alice);
        assertApproxEqAbs(ILendingPoolTranche(tranche).convertToAssets(aliceShares), 10_000e6, 1, "accepted part");
        assertApproxEqAbs(mockUsdc.balanceOf(alice) - aliceCashBefore, 90_000e6, 1, "rest refunded");
        assertTrue(_custodyMatchesLocks(pool, tranche));
    }

    /// A partial acceptance at or above the minimum still locks automatically.
    function test_autoLock_partialAcceptanceAboveMinimum_locks() public {
        uint256 configId = _addConfig(2);
        _setMinimum(50_000e6);
        _requestFixedTermDeposit(alice, pool, tranche, DEPOSIT, configId);
        _requestDeposit(bob, pool, tranche, DEPOSIT);

        _clearWithDraw(120_000e6); // 60% accepted: alice 60k
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1, "lock created");
        uint256 id = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool)[0];
        assertApproxEqAbs(ILendingPoolTranche(tranche).convertToAssets(_lockShares(pool, id)), 60_000e6, 1);
    }

    /// A deposit of exactly the minimum, fully accepted, locks: the share conversion's rounding does not drop it.
    function test_autoLock_exactMinimum_locks() public {
        uint256 configId = _addConfig(2);
        _setMinimum(DEPOSIT);
        _requestFixedTermDeposit(alice, pool, tranche, DEPOSIT, configId);
        _requestDeposit(bob, pool, tranche, DEPOSIT); // a second lender moves the share price off 1:1 next epoch
        _clear(pool);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1, "first lock");

        _toNextEpoch();
        _requestFixedTermDeposit(carol, pool, tranche, DEPOSIT, configId); // exactly the minimum, at a price > 1
        _clear(pool);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 2, "exact-minimum lock");
    }

    /// Direct calls from the pending pool: the floor uses the asset amount the shares were minted for, against the
    /// minimum the pending pool passes (the request-time minimum), whatever the live minimum is.
    function test_autoLock_floorBoundary() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        _clear(pool);
        _toNextEpoch();
        _clear(pool); // interest: the share price is above 1
        _setMinimum(1_000_000e6); // the live minimum plays no part

        uint256 below = ILendingPoolTranche(tranche).previewDeposit(10_000e6 - 1);
        assertLt(ILendingPoolTranche(tranche).previewMint(below), 10_000e6);
        vm.expectEmit(true, true, true, true, address(fixedTermDeposit));
        emit FixedTermDepositAutoLockSkipped(
            alice, pool, tranche, configId, below, ILendingPoolTranche(tranche).previewMint(below), 10_000e6
        );
        vm.prank(ILendingPool(pool).pendingPool());
        fixedTermDeposit.lockFixedTermDepositAutomatically(alice, pool, tranche, below, configId, 0, 10_000e6);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0, "below the minimum: skipped");

        uint256 atMinimum = ILendingPoolTranche(tranche).previewDeposit(10_000e6);
        assertGe(ILendingPoolTranche(tranche).previewMint(atMinimum), 10_000e6);
        vm.prank(ILendingPool(pool).pendingPool());
        fixedTermDeposit.lockFixedTermDepositAutomatically(alice, pool, tranche, atMinimum, configId, 0, 10_000e6);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1, "at the minimum: locked");
        assertTrue(_custodyMatchesLocks(pool, tranche));
    }

    /// A tranche with no minimum configured gets no automatic lock (fail closed, like manual locks), and no revert.
    /// S1: a fixed-term request into a tranche with no minimum is refused at request time; a flexible request is not.
    function test_request_fixedTermWithZeroMinimum_rejected() public {
        uint256 configId = _addConfig(2);
        _setMinimum(0);
        deal(address(mockUsdc), alice, DEPOSIT, true);
        vm.startPrank(alice);
        mockUsdc.approve(address(lendingPoolManager), DEPOSIT);
        vm.expectRevert(abi.encodeWithSelector(IFixedTermDeposit.FixedTermDepositNoMinimum.selector, pool, tranche));
        lendingPoolManager.requestDeposit(pool, tranche, DEPOSIT, "", configId, "");
        vm.stopPrank();

        uint256 dNftId = _requestDeposit(alice, pool, tranche, DEPOSIT);
        assertGt(dNftId, 0, "flexible request still accepted");
    }

    // ―――――――――――――――――― D-2: the request-time minimum decides, not the live one ――――――――――――――――――

    /// The minimum removed (set to 0) after the request: the request was checked against 100k, is fully accepted, and
    /// locks. Before D-2 a zero live minimum turned every pending fixed-term request into a flexible position.
    function test_autoLock_minimumRemovedAfterRequest_stillLocks() public {
        uint256 configId = _addConfig(2);
        _setMinimum(DEPOSIT);
        _requestFixedTermDeposit(alice, pool, tranche, DEPOSIT, configId);
        _setMinimum(0);
        vm.recordLogs();
        _clear(pool);
        assertFalse(_autoLockSkippedFor(alice), "no skip");
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1, "locked");
        assertTrue(_custodyMatchesLocks(pool, tranche));
    }

    /// The minimum raised above the request after it was made (the judge's example: 1,000 requested under 100, minimum
    /// raised to 1,001): the lender keeps the fixed term.
    function test_autoLock_minimumRaisedAfterRequest_stillLocks() public {
        uint256 configId = _addConfig(2);
        _setMinimum(100e6);
        _requestFixedTermDeposit(alice, pool, tranche, 1_000e6, configId);
        _setMinimum(1_001e6);
        vm.recordLogs();
        _clear(pool);
        assertFalse(_autoLockSkippedFor(alice), "no skip");
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1, "locked");
        uint256 id = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool)[0];
        assertApproxEqAbs(ILendingPoolTranche(tranche).convertToAssets(_lockShares(pool, id)), 1_000e6, 1);
    }

    /// The minimum lowered after the request: the dust floor stays the request-time one (a partial acceptance worth
    /// less than it is skipped, although it is above the new live minimum). The lender can still lock it by hand
    /// against the live minimum.
    function test_autoLock_minimumLoweredAfterRequest_requestFloorApplies() public {
        uint256 configId = _addConfig(2);
        _setMinimum(50_000e6);
        _requestFixedTermDeposit(alice, pool, tranche, DEPOSIT, configId);
        _requestDeposit(bob, pool, tranche, DEPOSIT);
        _setMinimum(1_000e6);
        vm.recordLogs();
        _clearWithDraw(20_000e6); // alice 10k accepted: above 1k, below the 50k her request was checked against
        assertTrue(_autoLockSkippedFor(alice), "skip event");
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);

        _toNextEpoch();
        _lockAllManually(alice, configId);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1, "manual lock at the live minimum");
    }

    /// Lenders of one clearing are treated alike: a minimum change between two step-4 batches of the same clearing
    /// changes nothing for the requests still to be processed.
    function test_autoLock_minimumChangedMidClearing_lendersTreatedAlike() public {
        uint256 configId = _addConfig(2);
        _setMinimum(10_000e6);
        _requestFixedTermDeposit(alice, pool, tranche, 20_000e6, configId);
        _requestFixedTermDeposit(bob, pool, tranche, 20_000e6, configId);
        _toClearingWindow();
        uint256 epoch = systemVariables.currentEpochNumber();
        userManager.batchCalculateUserLoyaltyLevels(type(uint256).max);
        uint256[] memory ratios = new uint256[](1);
        ratios[0] = 100_00;
        ClearingConfiguration memory cfg = ClearingConfiguration(40_000e6, ratios, 0, 0);
        // step 4 one request at a time
        _doClearing(poolClearingManagerAccount, pool, epoch, type(uint256).max, type(uint256).max, 1, cfg, true);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1, "first lender locked");
        assertTrue(clearingCoordinator.isLendingPoolClearingPending(pool), "mid-clearing");
        _setMinimum(30_000e6);
        _doClearing(poolClearingManagerAccount, pool, epoch, type(uint256).max, type(uint256).max, 1, cfg, true);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 2, "second lender locked too");
    }

    /// A top-up of the same request after the minimum was raised is checked against the raised minimum, which then
    /// becomes the request's floor.
    function test_autoLock_topUpRecordsTheLatestCheckedMinimum() public {
        uint256 configId = _addConfig(2);
        _setMinimum(10_000e6);
        _requestFixedTermDeposit(alice, pool, tranche, 20_000e6, configId);
        _setMinimum(50_000e6);
        _requestFixedTermDeposit(alice, pool, tranche, 40_000e6, configId); // the same dNFT, 60k in total
        _requestDeposit(bob, pool, tranche, 60_000e6);
        vm.recordLogs();
        _clearWithDraw(80_000e6); // two thirds accepted: alice 40k, below the 50k of her latest check
        assertTrue(_autoLockSkippedFor(alice), "judged against the latest checked minimum");
    }

    /// A request made before the upgrade carries no recorded minimum: no floor applies, as under the old code.
    function test_autoLock_requestWithoutRecordedMinimum_noFloor() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        _clear(pool);
        _setMinimum(1_000_000e6);
        uint256 dust = ILendingPoolTranche(tranche).previewDeposit(1e6);
        vm.prank(ILendingPool(pool).pendingPool());
        fixedTermDeposit.lockFixedTermDepositAutomatically(alice, pool, tranche, dust, configId, 0, 0);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1, "locked without a floor");
        assertTrue(_custodyMatchesLocks(pool, tranche));
    }

    /// The pending pool records the checked minimum only for fixed-term requests, and deletes it with the request.
    function test_pendingPool_recordsRequestMinimum_onlyForFixedTerm() public {
        uint256 configId = _addConfig(2);
        _setMinimum(10_000e6);
        uint256 ft = _requestFixedTermDeposit(alice, pool, tranche, 20_000e6, configId);
        uint256 flex = _requestDeposit(bob, pool, tranche, 20_000e6);
        address pp = ILendingPool(pool).pendingPool();
        assertEq(uint256(vm.load(pp, _requestMinimumSlot(ft))), 10_000e6, "fixed-term request records the minimum");
        assertEq(uint256(vm.load(pp, _requestMinimumSlot(flex))), 0, "flexible request records nothing");
        _cancelDepositRequest(alice, pool, ft);
        assertEq(uint256(vm.load(pp, _requestMinimumSlot(ft))), 0, "deleted with the request");
    }

    /// `_fixedTermMinimumPerDeposit` slot (`forge inspect PendingPool storageLayout`: appended after
    /// `_totalClaimableAssetsAmount`, slot 15). A wrong slot fails the first assertion of the test above.
    uint256 internal constant REQUEST_MINIMUM_MAPPING_SLOT = 16;

    function _requestMinimumSlot(uint256 dNftId) internal pure returns (bytes32) {
        return keccak256(abi.encode(dNftId, REQUEST_MINIMUM_MAPPING_SLOT));
    }

    // ―――――――――――――――――― L-FT1: pro-rata dilution below the request-time minimum ――――――――――――――――――

    /// The dust floor applies to the accepted part, so a pro-rata acceptance below the request-time minimum is skipped
    /// for every lender alike, whoever caused the oversubscription; the same request accepted at or above that
    /// minimum locks. A large request in the same group locks its own (larger) accepted part.
    function test_autoLock_proRataDilution_sameRuleForEveryLender() public {
        uint256 configId = _addConfig(2);
        _setMinimum(10_000e6);
        _requestFixedTermDeposit(alice, pool, tranche, 20_000e6, configId);
        _requestFixedTermDeposit(bob, pool, tranche, 380_000e6, configId);
        vm.recordLogs();
        _clearWithDraw(100_000e6); // 25% accepted: alice 5k (skipped), bob 95k (locked)
        assertTrue(_autoLockSkippedFor(alice), "small request diluted below its minimum: skipped");
        assertFalse(_autoLockSkippedFor(bob), "large request locked");
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1);
        assertTrue(_custodyMatchesLocks(pool, tranche));
    }

    // ―――――――――――――――――― L-FT2: a manual lock of exactly the minimum ――――――――――――――――――

    /// The shares a deposit of exactly the minimum minted can be locked by hand: the manual floor rounds the value up,
    /// as the automatic one does (with `convertToAssets` it read minimum - 1 and reverted).
    function test_manualLock_exactMinimumPosition_locks() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(bob);
        _clear(pool);
        _toNextEpoch();
        _clear(pool); // interest: the share price is above 1
        _toNextEpoch();
        _setMinimum(MIN_LOCK);
        _requestDeposit(alice, pool, tranche, MIN_LOCK);
        _clear(pool);
        _toNextEpoch();
        uint256 shares = ILendingPoolTranche(tranche).balanceOf(alice);
        assertEq(ILendingPoolTranche(tranche).convertToAssets(shares), MIN_LOCK - 1, "rounds down below the minimum");
        _lockAllManually(alice, configId);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1, "locked");
    }

    /// Gas of clearing step 1 per lock, with many small real locks (1 USDC of shares each): the bound the operator
    /// sizes `fixedTermDepositBatchSize` with.
    function test_step1Gas_manySmallLocks() public {
        uint256 locks = 100;
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        _clear(pool);

        uint256 oneUsdcOfShares = ILendingPoolTranche(tranche).previewWithdraw(1e6);
        vm.startPrank(alice);
        for (uint256 i; i < locks; ++i) {
            lendingPoolManager.lockDepositForFixedTerm(pool, tranche, oneUsdcOfShares, configId);
        }
        vm.stopPrank();

        // clearing 1: every lock is paid (premium minted into the lock)
        _toNextEpoch();
        _toClearingWindow();
        uint256 epoch = systemVariables.currentEpochNumber();
        vm.prank(address(clearingCoordinator));
        ILendingPool(pool).applyInterests(epoch);
        vm.prank(address(clearingCoordinator));
        uint256 g = gasleft();
        fixedTermDeposit.applyFixedTermInterests(pool, epoch, locks);
        uint256 perLockPaid = (g - gasleft()) / locks;
        uint256[] memory ids = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool);
        assertGt(_lockShares(pool, ids[0]), oneUsdcOfShares, "lock not paid");

        // clearing 2: every lock is paid and released at maturity
        _toNextEpoch();
        _toClearingWindow();
        epoch = systemVariables.currentEpochNumber();
        vm.prank(address(clearingCoordinator));
        ILendingPool(pool).applyInterests(epoch);
        vm.prank(address(clearingCoordinator));
        g = gasleft();
        fixedTermDeposit.applyFixedTermInterests(pool, epoch, locks);
        uint256 perLockReleased = (g - gasleft()) / locks;

        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);
        emit log_named_uint("step-1 gas per paid lock", perLockPaid);
        emit log_named_uint("step-1 gas per paid and released lock", perLockReleased);
        assertLt(perLockPaid, 150_000);
        assertLt(perLockReleased, 200_000);
    }

    uint256 internal constant MIN_LOCK = 1_000 * 1e6;

    function _setMinimumDeposit(uint256 amount) internal {
        vm.prank(poolManagerAccount);
        lendingPoolManager.updateMinimumDepositAmount(pool, tranche, amount);
    }

    function _belowMinimum(uint256 lockAssets) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            IFixedTermDeposit.FixedTermDepositBelowMinimum.selector, pool, tranche, MIN_LOCK, lockAssets
        );
    }

    /// The smallest share amount whose rounded-up value (`previewMint`) reaches the minimum locks; one share-wei less
    /// reverts with its rounded-up value.
    function test_manualLock_minimumBoundary() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        _clear(pool);
        _toNextEpoch();
        _clear(pool); // a second interest booking moves the share price off 1:1
        _toNextEpoch();
        _setMinimumDeposit(MIN_LOCK);

        ILendingPoolTranche t = ILendingPoolTranche(tranche);
        // the smallest s with ceil(s * assets / shares) >= MIN_LOCK
        uint256 atMinimum = t.previewDeposit(MIN_LOCK - 1) + 1;
        assertGe(t.previewMint(atMinimum), MIN_LOCK);
        uint256 belowAssets = t.previewMint(atMinimum - 1);
        assertLt(belowAssets, MIN_LOCK);

        vm.prank(alice);
        vm.expectRevert(_belowMinimum(belowAssets));
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, atMinimum - 1, configId);

        vm.prank(alice);
        vm.expectRevert(_belowMinimum(t.previewMint(1)));
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 1, configId);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);

        vm.recordLogs();
        vm.prank(alice);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, atMinimum, configId);
        uint256 id = _lastLockedId();
        assertEq(_lockShares(pool, id), atMinimum);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 1);
    }

    /// The floor also applies when the lock is the lender's whole position: a position below the minimum cannot be
    /// locked (otherwise withdrawing down to dust and locking the rest would rebuild the dust route).
    function test_manualLock_wholePositionBelowMinimum_reverts() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        _clear(pool);
        _toNextEpoch();
        uint256 minimum = 2 * DEPOSIT;
        vm.prank(poolManagerAccount);
        lendingPoolManager.updateMinimumDepositAmount(pool, tranche, minimum);

        uint256 whole = ILendingPoolTranche(tranche).balanceOf(alice);
        uint256 wholeAssets = ILendingPoolTranche(tranche).previewMint(whole);
        assertLt(wholeAssets, minimum);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                IFixedTermDeposit.FixedTermDepositBelowMinimum.selector, pool, tranche, minimum, wholeAssets
            )
        );
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, whole, configId);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);
    }

    /// Dust and zero-share locks created by the old implementation (which had no floor) keep running after the
    /// upgrade: they are processed by step 1, released at maturity with exactly their shares, and custody holds.
    function test_preUpgradeDustLocks_releasedAtMaturity() public {
        uint256 duration = 2;
        FixedTermDepositLegacy legacyImpl = new FixedTermDepositLegacy(systemVariables);
        FixedTermDeposit newImpl = new FixedTermDeposit(systemVariables);
        _upgradeFixedTermDeposit(address(legacyImpl));

        uint256 configId = _addConfig(duration);
        _fundFlexible(alice);
        _clear(pool);
        _toNextEpoch();
        _setMinimumDeposit(MIN_LOCK);
        uint256 aliceBefore = ILendingPoolTranche(tranche).balanceOf(alice);

        vm.startPrank(alice);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 0, configId);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 1, configId);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 1e6, configId);
        vm.stopPrank();
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 3);

        _upgradeFixedTermDeposit(address(newImpl));

        // the new code refuses a new dust lock (one share-wei is worth one asset unit, rounded up)
        vm.prank(alice);
        vm.expectRevert(_belowMinimum(ILendingPoolTranche(tranche).previewMint(1)));
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 1, configId);

        for (uint256 k; k < duration + 1; ++k) {
            if (k > 0) _toNextEpoch();
            _clear(pool);
            assertTrue(_custodyMatchesLocks(pool, tranche), "custody");
        }

        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);
        assertEq(ILendingPoolTranche(tranche).balanceOf(address(fixedTermDeposit)), 0);
        // the dust locks earn no premium worth a share-wei more than they held: alice gets back what she locked
        assertGe(ILendingPoolTranche(tranche).balanceOf(alice), aliceBefore);
    }

    /// A pre-upgrade dust lock in a pool that is then stopped exits through the lender exit with exactly its shares.
    function test_preUpgradeDustLocks_exitAfterStop() public {
        FixedTermDepositLegacy legacyImpl = new FixedTermDepositLegacy(systemVariables);
        FixedTermDeposit newImpl = new FixedTermDeposit(systemVariables);
        _upgradeFixedTermDeposit(address(legacyImpl));

        uint256 configId = _addConfig(8);
        _fundFlexible(alice);
        _clear(pool);
        _toNextEpoch();
        _setMinimumDeposit(MIN_LOCK);

        vm.startPrank(alice);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 0, configId);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, 1, configId);
        vm.stopPrank();
        uint256[] memory ids = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool);

        _upgradeFixedTermDeposit(address(newImpl));
        _clear(pool);
        _toNextEpoch();
        _repayAndStop(pool);

        for (uint256 i; i < ids.length; ++i) {
            uint256 locked = _lockShares(pool, ids[i]);
            uint256 before = ILendingPoolTranche(tranche).balanceOf(alice);
            vm.prank(alice);
            lendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, ids[i], 0);
            assertEq(ILendingPoolTranche(tranche).balanceOf(alice), before + locked);
            assertFalse(_lockExists(pool, ids[i]));
        }
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);
        assertEq(ILendingPoolTranche(tranche).balanceOf(address(fixedTermDeposit)), 0);
    }

    /// Fail closed: with the tranche minimum configured as zero there is no floor, so a manual lock reverts.
    function test_manualLock_zeroMinimum_reverts() public {
        uint256 configId = _addConfig(2);
        _fundFlexible(alice);
        _clear(pool);
        _toNextEpoch();
        _setMinimumDeposit(0);

        uint256 whole = ILendingPoolTranche(tranche).balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IFixedTermDeposit.FixedTermDepositNoMinimum.selector, pool, tranche));
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, whole, configId);
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositsCount(pool), 0);
    }
}
