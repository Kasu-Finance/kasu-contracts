// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/interfaces/IERC4626.sol";
import "../../src/core/interfaces/lendingPool/ILendingPool.sol";
import "../../src/core/interfaces/lendingPool/ILendingPoolManager.sol";
import "../../src/core/interfaces/lendingPool/ILendingPoolTranche.sol";
import "../../src/core/interfaces/lendingPool/IFixedTermDeposit.sol";
import "../../src/core/interfaces/clearing/IClearingCoordinator.sol";
import "../../src/core/interfaces/ISystemVariables.sol";
import "../../src/core/interfaces/IUserManager.sol";
import "../../src/core/Constants.sol";

interface IFeeBatchController {
    function hasLendingPoolRole(address lendingPool, bytes32 role, address account) external view returns (bool);
}

interface IFeeBatchPool {
    function firstLossCapital() external view returns (uint256);
}

/**
 * @dev Fork rehearsal of the December 2026 tranche performance fee Safe batches
 * (`scripts/admin/safe-batches/*-tranche-performance-fees-2026-12.json`), before the Kasu multisig signs them.
 *
 * The test reads the batch file from disk and executes its transactions exactly as listed from the impersonated Safe,
 * then clears epoch 131 (the epoch the batch is executed in: still charged the old fee) and epoch 132 (the first epoch
 * of the new fees) on the live pools, base interest and every fixed-term lock, and replays both clearings on a
 * snapshot taken before the batch (the counterfactual). Every action runs on forge's own copy of the fork.
 *
 * Each clearing runs as kasu-clearing runs it (the pool's ROLE_POOL_CLEARING_MANAGER, 100% junior override), in
 * stages so that every step can be checked against the chain: the first call books the base interest only (fixed-term
 * batch 0, priority batch 0), then one call per fixed-term lock, then the rest of the clearing.
 *
 * Skipped unless `FORK=1`. RPC (never logged): `FEE_BATCH_BASE_FORK_URL` (Base), `FEE_BATCH_XDC_FORK_URL` (XDC, only
 * https://rpc.primenumbers.xyz/ or https://rpc.ankr.com/xdc). A chain whose variable is unset is skipped. The fork is taken
 * `FEE_BATCH_FORK_LAG` (default 10) blocks behind the head.
 */
abstract contract TranchePerformanceFeeBatchForkBase is Test {
    uint256 internal constant OLD_FEE = 10_00;
    uint256 internal constant SET_EPOCH = 131;
    uint256 internal constant START_EPOCH = 132;
    uint256 internal constant SHARE_OFFSET = 1e12; // LendingPoolTranche._decimalsOffset() == 12
    uint256 internal constant TRANCHE_USERS_SLOT = 6; // LendingPoolTranche._trancheUsers (forge inspect)
    uint256 internal constant POOLS = 4; // three Apxium pools in the batch + one untouched pool

    struct ChainSetup {
        string name;
        string urlEnv;
        uint256 chainId;
        string batchFile;
        address safe;
        address sv;
        address lpm;
        address clearing;
        address ftd;
        address userManager;
        address controller;
        address asset;
        address[POOLS] pools; // index 3 = the untouched pool
        address[POOLS] clearers;
        string[POOLS] poolNames;
    }

    struct TrancheRec {
        address tranche;
        uint256 balanceBefore;
        uint256 rate;
        uint256 feeRate;
        uint256 gross;
        uint256 fee;
        uint256 credit; // InterestApplied: what the tranche's lenders are credited
        bool balanceChecked; // the tranche's pool-token balance moved by exactly `credit`
    }

    struct LockRec {
        uint256 id;
        address user;
        address tranche;
        uint256 trancheIdx;
        uint256 lockEpoch;
        uint256 unlockEpoch;
        uint256 fixedRate;
        uint256 baseRate;
        uint256 feeRate;
        uint256 shares;
        bool applied;
        int256 gross;
        int256 fee;
        int256 userDiff;
        int256 sharesDiff;
        uint256 redeemed; // claw-back: pool tokens redeemed from the tranche
        uint256 valueBefore; // lock value before the clearing
        uint256 valueAfter; // lock value after its own fixed-rate step
        uint256 fixedGross; // floor(backed-out balance x fixed rate)
        uint256 fixedNet; // fixedGross - floor(fixedGross x fee)
        bool stateChecked; // tranche assets and supply after the step read back from the chain
    }

    struct PoolState {
        uint256 feesOwed;
        uint256 userOwed;
        uint256 supply;
        uint256 cash;
        uint256 flc;
        uint256[] trBal;
        uint256[] trSupply;
        uint256[] lockShares;
        address[] users;
        uint256[] userTranche;
        uint256[] userShares;
    }

    struct EpochRec {
        address pool;
        uint256 epoch;
        TrancheRec[] tr;
        LockRec[] locks;
        int256 feesFromEvents;
        int256 userFromEvents;
        uint256 paidToPost;
        uint256 paidTotal;
        uint256 feesOwedBefore;
        PoolState post; // after step 1 (base interest and every lock), before any request is processed
        PoolState end; // after the whole clearing
    }

    struct Run {
        EpochRec[POOLS][2] recs; // [epoch 131, epoch 132][pool]
        EpochRec[] backlog; // epochs the untouched pool is behind on
        uint256 backlogCount;
    }

    struct Sim {
        bool applied;
        int256 gross;
        int256 fee;
        int256 userDiff;
        int256 sharesDiff;
        uint256 redeemed;
        uint256 ta;
        uint256 ts;
        uint256 fixedGross;
    }

    ChainSetup internal c;
    bool internal enabled;

    function _chain() internal pure virtual returns (ChainSetup memory);

    function setUp() public {
        c = _chain();
        string memory url = vm.envOr(c.urlEnv, string(""));
        if (!vm.envOr("FORK", false) || bytes(url).length == 0) {
            vm.skip(true);
            return;
        }
        enabled = true;
        // the latest block a few blocks back: load-balanced public RPCs answer "block not found" at the very head
        uint256 head = vm.createFork(url);
        vm.selectFork(head);
        uint256 lag = vm.envOr("FEE_BATCH_FORK_LAG", uint256(10));
        vm.createSelectFork(url, block.number - lag);
        assertEq(block.chainid, c.chainId, "fork chain id");
        console2.log("chain", c.name, "fork block", block.number);
        for (uint256 p; p < POOLS; ++p) {
            assertTrue(
                IFeeBatchController(c.controller)
                    .hasLendingPoolRole(c.pools[p], keccak256("ROLE_POOL_CLEARING_MANAGER"), c.clearers[p]),
                "clearer lacks ROLE_POOL_CLEARING_MANAGER"
            );
        }
    }

    // ============================================================ tests

    /// The batch file, executed exactly as listed: nine calls to that chain's SystemVariables, all succeed, each
    /// schedules its fee from epoch 132; the same call from a non-admin reverts.
    function test_batchFile_executesAsListed() public {
        _checkBeforeBatch();
        _executeBatch();
    }

    /// Right after the batch: epoch 131 still resolves the old fee, 132 the new one, the pending views report the
    /// change, and an untouched pool resolves the global fee for 131 and 132.
    function test_views_afterBatch() public {
        _executeBatch();
        ISystemVariables sv = ISystemVariables(c.sv);
        for (uint256 p; p < 3; ++p) {
            address[] memory trs = _tranches(c.pools[p]);
            for (uint256 i; i < trs.length; ++i) {
                uint256 expected = _newFee(i);
                assertEq(sv.performanceFeeFor(c.pools[p], trs[i]), OLD_FEE, "epoch 131 still charges the old fee");
                assertEq(sv.performanceFeeForEpoch(c.pools[p], trs[i], SET_EPOCH), OLD_FEE, "fee for epoch 131");
                assertEq(sv.performanceFeeForEpoch(c.pools[p], trs[i], START_EPOCH), expected, "fee for epoch 132");
                assertEq(sv.performanceFeeForEpoch(c.pools[p], trs[i], START_EPOCH + 10), expected, "fee later");
                (bool isPending, uint256 fee, bool isSet, uint256 startEpoch) = sv.pendingTranchePerformanceFee(trs[i]);
                assertTrue(isPending, "pending");
                assertEq(fee, expected, "pending fee");
                assertTrue(isSet, "pending is a set, not a clear");
                assertEq(startEpoch, START_EPOCH, "pending start epoch");
                (uint256 at131, bool set131) = sv.tranchePerformanceFeeAt(trs[i], SET_EPOCH);
                assertFalse(set131, "no tranche override in epoch 131");
                assertEq(at131, 0);
                (uint256 at132, bool set132) = sv.tranchePerformanceFeeAt(trs[i], START_EPOCH);
                assertTrue(set132, "tranche override from epoch 132");
                assertEq(at132, expected);
            }
        }
        address[] memory untouched = _tranches(c.pools[3]);
        for (uint256 i; i < untouched.length; ++i) {
            assertEq(sv.performanceFeeForEpoch(c.pools[3], untouched[i], SET_EPOCH), OLD_FEE, "untouched 131");
            assertEq(sv.performanceFeeForEpoch(c.pools[3], untouched[i], START_EPOCH), OLD_FEE, "untouched 132");
            (bool isPending,,,) = sv.pendingTranchePerformanceFee(untouched[i]);
            assertFalse(isPending, "untouched: nothing pending");
        }
        assertEq(sv.performanceFeeAt(START_EPOCH), OLD_FEE, "global fee unchanged");
    }

    /// Clearings of epoch 131 and 132 on every pool, with the batch and without it (counterfactual).
    function test_clearings_withAndWithoutBatch() public {
        uint256 snap = vm.snapshot();
        Run memory withBatch = _run(true);
        vm.revertTo(snap);
        Run memory without = _run(false);

        _compare(withBatch, without);
        _logRun(withBatch, without);
    }

    // ============================================================ the batch

    function _checkBeforeBatch() internal {
        ISystemVariables sv = ISystemVariables(c.sv);
        assertEq(sv.currentEpochNumber(), SET_EPOCH, "the batch is rehearsed in epoch 131");
        for (uint256 p; p < POOLS; ++p) {
            address[] memory trs = _tranches(c.pools[p]);
            for (uint256 i; i < trs.length; ++i) {
                assertEq(sv.performanceFeeForEpoch(c.pools[p], trs[i], SET_EPOCH), OLD_FEE, "today's fee is 10%");
                assertEq(sv.performanceFeeForEpoch(c.pools[p], trs[i], START_EPOCH), OLD_FEE, "nothing pending");
            }
        }
    }

    /// Executes the batch file as listed, from the impersonated Safe, and checks every call.
    function _executeBatch() internal {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/scripts/admin/safe-batches/", c.batchFile));
        assertEq(vm.parseUint(vm.parseJsonString(json, ".chainId")), block.chainid, "batch chain id");
        assertEq(vm.parseJsonAddress(json, ".meta.createdFromSafeAddress"), c.safe, "batch Safe");

        uint256 n;
        while (vm.keyExists(json, string.concat(".transactions[", vm.toString(n), "]"))) {
            ++n;
        }
        assertEq(n, 9, "nine transactions");

        bool[3][3] memory covered;
        for (uint256 k; k < n; ++k) {
            (address to, bytes memory data, address tranche, uint256 fee) = _batchTx(json, k);
            assertEq(to, c.sv, "every call targets SystemVariables");
            if (k == 0) {
                (bool okOther,) = to.call(data);
                assertFalse(okOther, "a non-admin cannot set the fee");
                vm.prank(makeAddr("notTheKasuSafe"));
                (okOther,) = to.call(data);
                assertFalse(okOther, "a non-admin cannot set the fee");
            }

            (uint256 p, uint256 idx) = _locate(tranche);
            assertFalse(covered[p][idx], "a tranche is set twice");
            covered[p][idx] = true;
            assertEq(fee, _newFee(idx), "fee by tranche level");

            vm.recordLogs();
            vm.prank(c.safe);
            (bool ok,) = to.call(data);
            assertTrue(ok, "batch call reverted");
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(logs.length, 1, "one event per call");
            assertEq(logs[0].emitter, c.sv);
            assertEq(logs[0].topics[0], ISystemVariables.TranchePerformanceFeeScheduled.selector, "event");
            assertEq(address(uint160(uint256(logs[0].topics[1]))), tranche, "event tranche");
            (uint256 evFee, bool isSet, uint256 startEpoch) = abi.decode(logs[0].data, (uint256, bool, uint256));
            assertEq(evFee, fee, "event fee");
            assertTrue(isSet, "event isSet");
            assertEq(startEpoch, START_EPOCH, "event start epoch");
        }
        for (uint256 p; p < 3; ++p) {
            for (uint256 i; i < 3; ++i) {
                assertTrue(covered[p][i], "a tranche of the three pools is missing from the batch");
            }
        }
    }

    /// One transaction of the batch file: target, calldata built from `contractMethod` + `contractInputsValues`.
    function _batchTx(string memory json, uint256 k)
        internal
        returns (address to, bytes memory data, address tranche, uint256 fee)
    {
        string memory base = string.concat(".transactions[", vm.toString(k), "]");
        to = vm.parseJsonAddress(json, string.concat(base, ".to"));
        assertEq(vm.parseJsonString(json, string.concat(base, ".value")), "0", "value");
        string memory name = vm.parseJsonString(json, string.concat(base, ".contractMethod.name"));
        assertFalse(vm.parseJsonBool(json, string.concat(base, ".contractMethod.payable")), "payable");
        assertFalse(vm.keyExists(json, string.concat(base, ".contractMethod.inputs[2]")), "two inputs");
        string memory in0 = string.concat(base, ".contractMethod.inputs[0]");
        string memory in1 = string.concat(base, ".contractMethod.inputs[1]");
        assertEq(vm.parseJsonString(json, string.concat(in0, ".name")), "tranche");
        assertEq(vm.parseJsonString(json, string.concat(in1, ".name")), "fee");
        string memory sig = string.concat(
            name,
            "(",
            vm.parseJsonString(json, string.concat(in0, ".type")),
            ",",
            vm.parseJsonString(json, string.concat(in1, ".type")),
            ")"
        );
        tranche = vm.parseAddress(vm.parseJsonString(json, string.concat(base, ".contractInputsValues.tranche")));
        fee = vm.parseUint(vm.parseJsonString(json, string.concat(base, ".contractInputsValues.fee")));
        data = abi.encodeWithSelector(bytes4(keccak256(bytes(sig))), tranche, fee);
        assertEq(
            data, abi.encodeCall(ISystemVariables.setTranchePerformanceFee, (tranche, fee)), "calldata != interface"
        );
    }

    function _locate(address tranche) internal view returns (uint256 p, uint256 idx) {
        address pool = IERC4626(tranche).asset();
        for (p = 0; p < 3; ++p) {
            if (c.pools[p] == pool) {
                address[] memory trs = _tranches(pool);
                require(trs.length == 3, "three tranches");
                for (idx = 0; idx < 3; ++idx) {
                    if (trs[idx] == tranche) return (p, idx);
                }
            }
        }
        revert("tranche of an unexpected pool");
    }

    // ============================================================ one scenario

    function _run(bool withBatch) internal returns (Run memory r) {
        if (withBatch) _executeBatch();
        ISystemVariables sv = ISystemVariables(c.sv);
        IClearingCoordinator cc = IClearingCoordinator(c.clearing);

        // epoch 131, in its clearing window; the untouched pool clears its backlog late first
        _toWindowOf(SET_EPOCH);
        r.backlog = new EpochRec[](8);
        while (cc.nextLendingPoolClearingEpoch(c.pools[3]) < SET_EPOCH) {
            uint256 e = cc.nextLendingPoolClearingEpoch(c.pools[3]);
            r.backlog[r.backlogCount++] = _clear(3, e, withBatch);
        }
        for (uint256 p; p < POOLS; ++p) {
            assertEq(cc.nextLendingPoolClearingEpoch(c.pools[p]), SET_EPOCH, "pool not due for epoch 131");
            r.recs[0][p] = _clear(p, SET_EPOCH, withBatch);
        }

        // epoch 132, in its clearing window
        vm.warp(sv.nextEpochStartTimestamp() + 1 hours);
        vm.roll(block.number + 1);
        _toWindowOf(START_EPOCH);
        for (uint256 p; p < POOLS; ++p) {
            r.recs[1][p] = _clear(p, START_EPOCH, withBatch);
        }
    }

    function _toWindowOf(uint256 epoch) internal {
        ISystemVariables sv = ISystemVariables(c.sv);
        assertEq(sv.currentEpochNumber(), epoch, "warp: wrong epoch");
        if (!sv.isClearingTime()) {
            vm.warp(sv.nextEpochStartTimestamp() - sv.clearingPeriodLength() + 1 hours);
            vm.roll(block.number + 1);
        }
        assertTrue(sv.isClearingTime(), "not in the clearing window");
        IUserManager um = IUserManager(c.userManager);
        for (uint256 i; i < 50 && !um.areUserEpochLoyaltyLevelProcessed(epoch); ++i) {
            um.batchCalculateUserLoyaltyLevels(10_000);
        }
        assertTrue(um.areUserEpochLoyaltyLevelProcessed(epoch), "loyalty levels");
    }

    function _expectedFee(uint256 p, uint256 idx, uint256 epoch, bool withBatch) internal pure returns (uint256) {
        if (withBatch && p < 3 && epoch >= START_EPOCH) return _newFee(idx);
        return OLD_FEE;
    }

    function _newFee(uint256 idx) internal pure returns (uint256) {
        if (idx == 0) return 20_00;
        if (idx == 1) return 17_00;
        if (idx == 2) return 15_00;
        revert("no fourth tranche level in the batch");
    }

    // ============================================================ one clearing, staged and checked

    function _clear(uint256 p, uint256 epoch, bool withBatch) internal returns (EpochRec memory rec) {
        address pool = c.pools[p];
        address[] memory trs = _tranches(pool);
        rec.pool = pool;
        rec.epoch = epoch;
        rec.feesOwedBefore = ILendingPool(pool).feesOwedAmount();
        rec.tr = new TrancheRec[](trs.length);
        uint256[] memory supplyBefore = new uint256[](trs.length);
        for (uint256 i; i < trs.length; ++i) {
            rec.tr[i].tranche = trs[i];
            rec.tr[i].balanceBefore = ILendingPool(pool).balanceOf(trs[i]);
            supplyBefore[i] = IERC20(trs[i]).totalSupply();
            rec.tr[i].feeRate = _expectedFee(p, i, epoch, withBatch);
        }
        rec.locks = _readLocks(pool, trs, epoch);

        // call 1: base interest only (fixed-term batch 0, priority batch 0)
        Vm.Log[] memory logs = _doClearing(p, epoch, 0, 0);
        _checkBase(rec, logs, supplyBefore);
        uint256 paid = _paidFees(logs, pool);
        rec.paidTotal += paid;

        // one call per fixed-term lock
        for (uint256 k; k < rec.locks.length; ++k) {
            assertEq(
                uint256(IClearingCoordinator(c.clearing).lendingPoolClearingStatus(pool, epoch)),
                uint256(ClearingStatus.STEP1_PENDING),
                "fixed-term step not pending"
            );
            LockRec memory lock = rec.locks[k];
            lock.baseRate = rec.tr[lock.trancheIdx].rate;
            lock.feeRate = rec.tr[lock.trancheIdx].feeRate;
            lock.valueBefore =
                _convertToAssets(lock.shares, rec.tr[lock.trancheIdx].balanceBefore, supplyBefore[lock.trancheIdx]);
            Sim memory s = _simLock(lock, pool);
            logs = _doClearing(p, epoch, 1, 0);
            _checkLock(rec, lock, s, logs);
            paid = _paidFees(logs, pool);
            rec.paidTotal += paid;
        }
        rec.paidToPost = rec.paidTotal;
        rec.post = _state(pool, trs, rec.locks);

        // the rest of the clearing (requests, draw 0, fees paid)
        for (uint256 i; i < 10 && _status(pool, epoch) != ClearingStatus.ENDED; ++i) {
            logs = _doClearing(p, epoch, type(uint256).max, type(uint256).max);
            rec.paidTotal += _paidFees(logs, pool);
        }
        assertEq(uint256(_status(pool, epoch)), uint256(ClearingStatus.ENDED), "clearing did not end");
        rec.end = _state(pool, trs, rec.locks);

        // pool level: fees owed + fees paid moved by exactly the sum of the accrual fees
        int256 booked = int256(ILendingPool(pool).feesOwedAmount()) - int256(rec.feesOwedBefore) + int256(rec.paidTotal);
        assertEq(booked, rec.feesFromEvents, "fees booked != sum of accrual fees");
    }

    function _status(address pool, uint256 epoch) internal view returns (ClearingStatus) {
        return IClearingCoordinator(c.clearing).lendingPoolClearingStatus(pool, epoch);
    }

    function _doClearing(uint256 p, uint256 epoch, uint256 ftBatch, uint256 priorityBatch)
        internal
        returns (Vm.Log[] memory logs)
    {
        uint256 n = _tranches(c.pools[p]).length;
        uint256[] memory ratios = new uint256[](n);
        ratios[0] = FULL_PERCENT;
        vm.recordLogs();
        vm.prank(c.clearers[p]);
        ILendingPoolManager(c.lpm)
            .doClearing(
                c.pools[p],
                epoch,
                ftBatch,
                priorityBatch,
                type(uint256).max,
                ClearingConfiguration(0, ratios, 0, 0),
                true
            );
        logs = vm.getRecordedLogs();
    }

    function _paidFees(Vm.Log[] memory logs, address pool) internal pure returns (uint256 paid) {
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].emitter == pool && logs[k].topics[0] == ILendingPool.PaidFees.selector) {
                paid += abi.decode(logs[k].data, (uint256));
            }
        }
    }

    /// Base step: every tranche gets its snapshot; gross == balance x rate, fee == gross x fee rate, the lenders'
    /// credit == gross - fee, and the tranche's pool-token balance moved by exactly that credit.
    function _checkBase(EpochRec memory rec, Vm.Log[] memory logs, uint256[] memory supplyBefore) internal {
        PoolConfiguration memory cfg = ILendingPool(rec.pool).poolConfiguration();
        ISystemVariables sv = ISystemVariables(c.sv);
        for (uint256 i; i < rec.tr.length; ++i) {
            TrancheRec memory t = rec.tr[i];
            t.rate = cfg.tranches[i].interestRate;
            (uint256 snap, bool isSet) = ILendingPool(rec.pool).performanceFeeSnapshot(t.tranche, rec.epoch);
            assertTrue(isSet, "no fee snapshot");
            assertEq(snap, t.feeRate, "snapshot != expected fee");
            assertEq(sv.performanceFeeForEpoch(rec.pool, t.tranche, rec.epoch), t.feeRate, "resolved != expected");

            uint256 found;
            uint256 applied;
            for (uint256 k; k < logs.length; ++k) {
                Vm.Log memory log = logs[k];
                if (log.emitter != rec.pool || log.topics.length < 3) continue;
                if (address(uint160(uint256(log.topics[1]))) != t.tranche) continue;
                if (log.topics[0] == ILendingPool.TrancheInterestAccrued.selector) {
                    assertEq(uint256(log.topics[2]), rec.epoch, "event epoch");
                    uint256 feeRate;
                    (t.gross, feeRate, t.fee) = abi.decode(log.data, (uint256, uint256, uint256));
                    assertEq(feeRate, t.feeRate, "event fee rate");
                    ++found;
                } else if (log.topics[0] == ILendingPool.InterestApplied.selector) {
                    assertEq(uint256(log.topics[2]), rec.epoch, "event epoch");
                    t.credit = abi.decode(log.data, (uint256));
                    ++applied;
                }
            }
            if (t.balanceBefore == 0) {
                assertEq(found + applied, 0, "an empty tranche books no interest");
                continue;
            }
            assertEq(found, 1, "one base accrual per tranche");
            assertEq(applied, 1, "one InterestApplied per tranche");
            assertEq(t.gross, t.balanceBefore * t.rate / INTEREST_RATE_FULL_PERCENT, "base gross");
            assertEq(t.fee, t.gross * t.feeRate / FULL_PERCENT, "base fee != gross x fee rate");
            assertEq(t.credit, t.gross - t.fee, "lenders' credit != gross - fee");
            rec.feesFromEvents += int256(t.fee);
            rec.userFromEvents += int256(t.credit);
            // no share minted or burned in this call: the balance moved by the interest only
            if (IERC20(t.tranche).totalSupply() == supplyBefore[i]) {
                assertEq(
                    ILendingPool(rec.pool).balanceOf(t.tranche) - t.balanceBefore, t.credit, "tranche balance credit"
                );
                t.balanceChecked = true;
            }
        }
    }

    function _readLocks(address pool, address[] memory trs, uint256 epoch) internal view returns (LockRec[] memory) {
        IFixedTermDeposit ftd = IFixedTermDeposit(c.ftd);
        uint256[] memory ids = ftd.lendingPoolFixedTermDepositIds(pool);
        LockRec[] memory locks = new LockRec[](ids.length);
        for (uint256 j; j < ids.length; ++j) {
            // processed from the last index down to 0
            uint256 id = ids[ids.length - 1 - j];
            UserLendingPoolFixedTermDeposit memory d = ftd.lendingPoolFixedTermDeposit(pool, id);
            LockRec memory l = locks[j];
            l.id = id;
            l.user = d.user;
            l.lockEpoch = d.epochLockNumber;
            l.unlockEpoch = d.epochUnlockNumber;
            l.shares = d.trancheShares;
            (address tranche, uint64 rate,,) = _config(pool, d.fixedTermDepositConfigId);
            l.tranche = tranche;
            l.fixedRate = rate;
            l.applied = d.epochLockNumber < epoch && epoch <= d.epochUnlockNumber;
            for (uint256 i; i < trs.length; ++i) {
                if (trs[i] == tranche) l.trancheIdx = i;
            }
            require(trs[l.trancheIdx] == tranche, "lock tranche");
        }
        return locks;
    }

    function _config(address pool, uint256 configId) internal view returns (address, uint64, uint16, uint8) {
        (bool ok, bytes memory ret) =
            c.ftd.staticcall(abi.encodeCall(IFixedTermDeposit.lendingPoolFixedTermConfig, (pool, configId)));
        require(ok, "config");
        return abi.decode(ret, (address, uint64, uint16, uint8));
    }

    function _convertToAssets(uint256 shares, uint256 ta, uint256 ts) internal pure returns (uint256) {
        return shares * (ta + 1) / (ts + SHARE_OFFSET);
    }

    /// LendingPool._applyFixedRateInterests replayed on the live tranche state, with OZ ERC4626 rounding
    /// (convertToAssets / previewDeposit floor, previewWithdraw ceil, decimals offset 12).
    function _simLock(LockRec memory l, address pool) internal view returns (Sim memory s) {
        uint256 ta = ILendingPool(pool).balanceOf(l.tranche);
        uint256 ts = IERC20(l.tranche).totalSupply();
        require(
            IFixedTermDeposit(c.ftd).lendingPoolFixedTermDeposit(pool, l.id).trancheShares == l.shares, "lock moved"
        );
        s.ta = ta;
        s.ts = ts;
        if (!l.applied || l.fixedRate == l.baseRate) return s;
        uint256 assets = _convertToAssets(l.shares, ta, ts);
        if (assets == 0) return s;
        uint256 f = l.feeRate;
        uint256 before = assets * INTEREST_RATE_FULL_PERCENT
            / (INTEREST_RATE_FULL_PERCENT + l.baseRate * (FULL_PERCENT - f) / FULL_PERCENT);
        uint256 fx = before * l.fixedRate / INTEREST_RATE_FULL_PERCENT;
        uint256 bs = before * l.baseRate / INTEREST_RATE_FULL_PERCENT;
        s.fixedGross = fx;
        if (fx > bs) {
            uint256 d = fx - bs;
            uint256 fee = d * f / FULL_PERCENT;
            uint256 u = d - fee;
            if (u == 0) return s;
            uint256 shares = u * (ts + SHARE_OFFSET) / (ta + 1);
            s.applied = true;
            s.gross = int256(d);
            s.fee = int256(fee);
            s.userDiff = int256(u);
            s.sharesDiff = int256(shares);
            s.ta = ta + u;
            s.ts = ts + shares;
        } else if (fx < bs) {
            uint256 d = bs - fx;
            uint256 fee = d * f / FULL_PERCENT;
            uint256 u = d - fee;
            uint256 sw = (u * (ts + SHARE_OFFSET) + ta) / (ta + 1); // ceil
            if (sw == 0) return s;
            s.redeemed = sw * (ta + 1) / (ts + SHARE_OFFSET);
            s.applied = true;
            s.gross = -int256(d);
            s.fee = -int256(fee);
            s.userDiff = -int256(u);
            s.sharesDiff = -int256(sw);
            s.ta = ta - s.redeemed;
            s.ts = ts - sw;
        }
    }

    /// Fixed-rate step of one lock: the events equal the replay exactly, fee == |gross| x fee rate with the sign of
    /// gross, the lock's shares moved by the shares minted / burned, and the lender's result for the epoch is the
    /// fixed gross net of the tranche fee.
    function _checkLock(EpochRec memory rec, LockRec memory l, Sim memory s, Vm.Log[] memory logs) internal {
        uint256 diffEvents;
        uint256 accrualEvents;
        for (uint256 k; k < logs.length; ++k) {
            Vm.Log memory log = logs[k];
            if (log.emitter != rec.pool) continue;
            if (log.topics[0] == ILendingPool.FixedInterestDiffApplied.selector) {
                assertEq(address(uint160(uint256(log.topics[1]))), l.user, "diff user");
                assertEq(address(uint160(uint256(log.topics[2]))), l.tranche, "diff tranche");
                assertEq(uint256(log.topics[3]), rec.epoch, "diff epoch");
                (l.sharesDiff, l.userDiff) = abi.decode(log.data, (int256, int256));
                ++diffEvents;
            } else if (log.topics[0] == ILendingPool.TrancheFixedInterestDiffAccrued.selector) {
                assertEq(address(uint160(uint256(log.topics[1]))), l.tranche, "accrual tranche");
                assertEq(uint256(log.topics[2]), rec.epoch, "accrual epoch");
                assertEq(address(uint160(uint256(log.topics[3]))), l.user, "accrual user");
                uint256 feeRate;
                (l.gross, feeRate, l.fee) = abi.decode(log.data, (int256, uint256, int256));
                assertEq(feeRate, l.feeRate, "fixed-rate step fee rate != the tranche's fee for the epoch");
                uint256 absGross = uint256(l.gross < 0 ? -l.gross : l.gross);
                int256 expected = int256(absGross * feeRate / FULL_PERCENT);
                assertEq(l.fee, l.gross < 0 ? -expected : expected, "diff fee != |gross| x fee rate, signed");
                ++accrualEvents;
            }
        }
        assertEq(diffEvents, s.applied ? 1 : 0, "FixedInterestDiffApplied count");
        assertEq(accrualEvents, s.applied ? 1 : 0, "TrancheFixedInterestDiffAccrued count");
        assertEq(l.gross, s.gross, "fixed gross != replay");
        assertEq(l.fee, s.fee, "fixed fee != replay");
        assertEq(l.userDiff, s.userDiff, "fixed lender diff != replay");
        assertEq(l.sharesDiff, s.sharesDiff, "fixed shares diff != replay");
        assertEq(l.userDiff, l.gross - l.fee, "lender diff != gross - fee");
        l.redeemed = s.redeemed;
        l.fixedGross = s.fixedGross;
        l.fixedNet = s.fixedGross - s.fixedGross * l.feeRate / FULL_PERCENT;
        rec.feesFromEvents += l.fee;
        rec.userFromEvents += l.userDiff;

        // the tranche moved exactly as replayed (read back whenever no request has been processed yet)
        ClearingStatus st = _status(rec.pool, rec.epoch);
        if (st == ClearingStatus.STEP1_PENDING || st == ClearingStatus.STEP2_PENDING) {
            assertEq(ILendingPool(rec.pool).balanceOf(l.tranche), s.ta, "tranche assets != replay");
            assertEq(IERC20(l.tranche).totalSupply(), s.ts, "tranche supply != replay");
            l.stateChecked = true;
        }
        if (l.unlockEpoch > rec.epoch) {
            assertEq(
                int256(IFixedTermDeposit(c.ftd).lendingPoolFixedTermDeposit(rec.pool, l.id).trancheShares),
                int256(l.shares) + l.sharesDiff,
                "lock shares"
            );
        }

        l.valueAfter = _convertToAssets(uint256(int256(l.shares) + l.sharesDiff), s.ta, s.ts);
        if (s.applied || (l.applied && l.fixedRate == l.baseRate)) {
            _checkLockResult(l);
        }
    }

    /// The lender's result for the epoch (lock value after its fixed-rate step - lock value before the clearing)
    /// equals fixedGross - floor(fixedGross x fee) within LOCK_TOLERANCE units of the token (see the rehearsal
    /// notes for the rounding terms).
    function _checkLockResult(LockRec memory l) internal pure {
        if (l.fixedRate == l.baseRate) return;
        uint256 result = l.valueAfter - l.valueBefore;
        uint256 dist = result > l.fixedNet ? result - l.fixedNet : l.fixedNet - result;
        require(dist <= LOCK_TOLERANCE, "lock result != fixed gross x (1 - fee)");
    }

    uint256 internal constant LOCK_TOLERANCE = 3;

    // ============================================================ state

    function _state(address pool, address[] memory trs, LockRec[] memory locks)
        internal
        view
        returns (PoolState memory s)
    {
        s.feesOwed = ILendingPool(pool).feesOwedAmount();
        s.userOwed = ILendingPool(pool).userOwedAmount();
        s.supply = ILendingPool(pool).totalSupply();
        s.cash = IERC20(c.asset).balanceOf(pool);
        s.flc = IFeeBatchPool(pool).firstLossCapital();
        s.trBal = new uint256[](trs.length);
        s.trSupply = new uint256[](trs.length);
        uint256 users;
        for (uint256 i; i < trs.length; ++i) {
            s.trBal[i] = ILendingPool(pool).balanceOf(trs[i]);
            s.trSupply[i] = IERC20(trs[i]).totalSupply();
            users += ILendingPoolTranche(trs[i]).trancheUserCount();
        }
        s.lockShares = new uint256[](locks.length);
        for (uint256 k; k < locks.length; ++k) {
            s.lockShares[k] = IFixedTermDeposit(c.ftd).lendingPoolFixedTermDeposit(pool, locks[k].id).trancheShares;
        }
        s.users = new address[](users);
        s.userTranche = new uint256[](users);
        s.userShares = new uint256[](users);
        uint256 u;
        for (uint256 i; i < trs.length; ++i) {
            uint256 n = ILendingPoolTranche(trs[i]).trancheUserCount();
            uint256 base = uint256(keccak256(abi.encode(TRANCHE_USERS_SLOT)));
            for (uint256 j; j < n; ++j) {
                address user = address(uint160(uint256(vm.load(trs[i], bytes32(base + j)))));
                require(ILendingPoolTranche(trs[i]).isTrancheUser(user), "tranche users slot");
                s.users[u] = user;
                s.userTranche[u] = i;
                s.userShares[u] = ILendingPoolTranche(trs[i]).userActiveShares(user);
                ++u;
            }
        }
    }

    function _tranches(address pool) internal view returns (address[] memory) {
        return ILendingPool(pool).lendingPoolInfo().trancheAddresses;
    }

    // ============================================================ with vs without

    function _compare(Run memory w, Run memory wo) internal {
        // the untouched pool's backlog is identical
        assertEq(w.backlogCount, wo.backlogCount, "backlog");
        for (uint256 b; b < w.backlogCount; ++b) {
            _assertSameEpoch(w.backlog[b], wo.backlog[b]);
        }
        for (uint256 p; p < POOLS; ++p) {
            // epoch 131: identical with and without the batch
            _assertSameEpoch(w.recs[0][p], wo.recs[0][p]);
            if (p == 3) {
                // untouched pool: epoch 132 identical too
                _assertSameEpoch(w.recs[1][p], wo.recs[1][p]);
            } else {
                _assertFeeExplainsDifference(w.recs[1][p], wo.recs[1][p]);
            }
        }
    }

    function _assertSameEpoch(EpochRec memory a, EpochRec memory b) internal {
        assertEq(a.epoch, b.epoch);
        for (uint256 i; i < a.tr.length; ++i) {
            assertEq(a.tr[i].feeRate, b.tr[i].feeRate, "same: fee rate");
            assertEq(a.tr[i].balanceBefore, b.tr[i].balanceBefore, "same: balance");
            assertEq(a.tr[i].gross, b.tr[i].gross, "same: gross");
            assertEq(a.tr[i].fee, b.tr[i].fee, "same: fee");
            assertEq(a.tr[i].credit, b.tr[i].credit, "same: credit");
        }
        assertEq(a.locks.length, b.locks.length, "same: locks");
        for (uint256 k; k < a.locks.length; ++k) {
            assertEq(a.locks[k].gross, b.locks[k].gross, "same: lock gross");
            assertEq(a.locks[k].fee, b.locks[k].fee, "same: lock fee");
            assertEq(a.locks[k].userDiff, b.locks[k].userDiff, "same: lock diff");
            assertEq(a.locks[k].sharesDiff, b.locks[k].sharesDiff, "same: lock shares");
            assertEq(a.locks[k].valueAfter, b.locks[k].valueAfter, "same: lock value");
        }
        assertEq(a.paidTotal, b.paidTotal, "same: fees paid");
        _assertSameState(a.post, b.post);
        _assertSameState(a.end, b.end);
    }

    function _assertSameState(PoolState memory a, PoolState memory b) internal {
        assertEq(a.feesOwed, b.feesOwed, "feesOwed");
        assertEq(a.userOwed, b.userOwed, "userOwed");
        assertEq(a.supply, b.supply, "supply");
        assertEq(a.cash, b.cash, "cash");
        assertEq(a.flc, b.flc, "first loss capital");
        assertEq(a.trBal, b.trBal, "tranche balance");
        assertEq(a.trSupply, b.trSupply, "tranche supply");
        assertEq(a.lockShares, b.lockShares, "lock shares");
        assertEq(a.users, b.users, "tranche users");
        assertEq(a.userShares, b.userShares, "user shares");
    }

    /// Epoch 132 of a pool in the batch: per tranche, (credit without) - (credit with) == (fee with) - (fee without);
    /// then every field of the state after step 1 differs from the counterfactual by exactly what the fee difference
    /// explains, and the rest of the clearing moves both the same way in shares.
    function _assertFeeExplainsDifference(EpochRec memory w, EpochRec memory wo) internal {
        int256[] memory trDelta = new int256[](w.tr.length); // expected tranche balance difference, with - without
        int256[] memory trShares = new int256[](w.tr.length); // expected tranche supply difference
        for (uint256 i; i < w.tr.length; ++i) {
            assertEq(w.tr[i].balanceBefore, wo.tr[i].balanceBefore, "132: same balance before");
            assertEq(w.tr[i].gross, wo.tr[i].gross, "132: same gross");
            assertEq(wo.tr[i].feeRate, OLD_FEE, "132 without the batch: old fee");
            assertEq(
                int256(wo.tr[i].credit) - int256(w.tr[i].credit),
                int256(w.tr[i].fee) - int256(wo.tr[i].fee),
                "credit difference != fee difference"
            );
            trDelta[i] = int256(w.tr[i].credit) - int256(wo.tr[i].credit);
        }
        assertEq(w.locks.length, wo.locks.length, "132: locks");
        for (uint256 k; k < w.locks.length; ++k) {
            LockRec memory a = w.locks[k];
            LockRec memory b = wo.locks[k];
            assertEq(a.id, b.id, "132: lock order");
            assertEq(a.shares, b.shares, "132: lock shares before");
            assertEq(a.valueBefore, b.valueBefore, "132: lock value before");
            int256 topUpA = a.userDiff > 0 ? a.userDiff : -int256(a.redeemed);
            int256 topUpB = b.userDiff > 0 ? b.userDiff : -int256(b.redeemed);
            trDelta[a.trancheIdx] += topUpA - topUpB;
            trShares[a.trancheIdx] += a.sharesDiff - b.sharesDiff;
        }

        PoolState memory x = w.post;
        PoolState memory y = wo.post;
        int256 feeDelta = w.feesFromEvents - wo.feesFromEvents;
        int256 paidDelta = int256(w.paidToPost) - int256(wo.paidToPost);
        assertEq(
            int256(x.feesOwed) + int256(w.paidToPost) - int256(y.feesOwed) - int256(wo.paidToPost),
            feeDelta,
            "fees owed + paid: difference != fee difference"
        );
        assertEq(
            int256(x.userOwed) - int256(y.userOwed),
            w.userFromEvents - wo.userFromEvents + paidDelta,
            "user owed: difference != credit difference + fees paid difference"
        );
        assertEq(int256(x.cash) - int256(y.cash), -paidDelta, "cash: difference != fees paid difference");
        assertEq(x.flc, y.flc, "first loss capital");
        int256 supplyDelta;
        for (uint256 i; i < w.tr.length; ++i) {
            assertEq(int256(x.trBal[i]) - int256(y.trBal[i]), trDelta[i], "tranche balance difference");
            assertEq(int256(x.trSupply[i]) - int256(y.trSupply[i]), trShares[i], "tranche supply difference");
            supplyDelta += trDelta[i];
        }
        assertEq(int256(x.supply) - int256(y.supply), supplyDelta, "pool supply difference");
        for (uint256 k; k < w.locks.length; ++k) {
            // a lock that ends in this epoch is deleted in step 1 (its shares go back to the user, then to a priority
            // withdrawal when one was requested): its record reads 0 in both; the user-shares check below covers it
            int256 expectedLock =
                w.locks[k].unlockEpoch <= w.epoch ? int256(0) : w.locks[k].sharesDiff - wo.locks[k].sharesDiff;
            assertEq(int256(x.lockShares[k]) - int256(y.lockShares[k]), expectedLock, "lock shares difference");
        }
        assertEq(x.users, y.users, "tranche users");
        for (uint256 u; u < x.users.length; ++u) {
            int256 expected;
            for (uint256 k; k < w.locks.length; ++k) {
                if (w.locks[k].user == x.users[u] && w.locks[k].trancheIdx == x.userTranche[u]) {
                    expected += w.locks[k].sharesDiff - wo.locks[k].sharesDiff;
                }
            }
            assertEq(int256(x.userShares[u]) - int256(y.userShares[u]), expected, "user shares difference");
        }

        // the rest of the clearing (requests) moves shares the same way in both
        assertEq(w.end.users, wo.end.users, "end: tranche users");
        for (uint256 i; i < w.tr.length; ++i) {
            assertEq(
                int256(w.end.trSupply[i]) - int256(x.trSupply[i]),
                int256(wo.end.trSupply[i]) - int256(y.trSupply[i]),
                "requests moved different shares"
            );
        }
    }

    // ============================================================ log

    function _logRun(Run memory w, Run memory wo) internal view {
        console2.log("");
        console2.log("==== %s, fork block %s", c.name, vm.toString(block.number));
        for (uint256 b; b < w.backlogCount; ++b) {
            console2.log(
                "backlog: %s epoch %s cleared late first (same with and without)",
                c.poolNames[3],
                vm.toString(w.backlog[b].epoch)
            );
        }
        for (uint256 p; p < POOLS; ++p) {
            for (uint256 e; e < 2; ++e) {
                _logEpoch(c.poolNames[p], w.recs[e][p], wo.recs[e][p]);
            }
        }
    }

    function _logEpoch(string memory name, EpochRec memory w, EpochRec memory wo) internal pure {
        console2.log("");
        console2.log(string.concat("-- ", name, ", epoch ", vm.toString(w.epoch), "  (with batch | without)"));
        console2.log("tranche | balance before | rate/epoch | gross | fee rate | fee | lender credit");
        for (uint256 i; i < w.tr.length; ++i) {
            TrancheRec memory a = w.tr[i];
            TrancheRec memory b = wo.tr[i];
            console2.log(
                string.concat(
                    _level(i),
                    " | ",
                    _amt(a.balanceBefore),
                    " | ",
                    _pct(a.rate),
                    " | ",
                    _amt(a.gross),
                    " | ",
                    _bps(a.feeRate),
                    " | ",
                    _bps(b.feeRate),
                    " | ",
                    string.concat(_amt(a.fee), " | ", _amt(b.fee), " | ", _amt(a.credit), " | ", _amt(b.credit))
                )
            );
        }
        if (w.locks.length > 0) {
            console2.log(
                "lock id | tranche | epochs | value before | fixed/base | fixed gross | diff gross | diff fee | diff to lender | lock result | fixed net"
            );
        }
        for (uint256 k; k < w.locks.length; ++k) {
            console2.log(_lockLine(w.locks[k], "with"));
            console2.log(_lockLine(wo.locks[k], "without"));
        }
        console2.log(
            string.concat(
                "pool fees booked ",
                _samt(w.feesFromEvents),
                " | ",
                _samt(wo.feesFromEvents),
                "; fees paid ",
                _amt(w.paidTotal),
                " | ",
                _amt(wo.paidTotal)
            )
        );
    }

    function _lockLine(LockRec memory l, string memory tag) internal pure returns (string memory) {
        string memory head = string.concat(
            vm.toString(l.id),
            " ",
            tag,
            " | ",
            _level(l.trancheIdx),
            " | ",
            vm.toString(l.lockEpoch),
            "-",
            vm.toString(l.unlockEpoch),
            l.applied ? "" : " (not a fixed-rate epoch)",
            " | ",
            _amt(l.valueBefore),
            " | ",
            _pct(l.fixedRate),
            "/",
            _pct(l.baseRate)
        );
        return string.concat(
            head,
            " | ",
            _amt(l.fixedGross),
            " | ",
            _samt(l.gross),
            " | ",
            _samt(l.fee),
            " | ",
            _samt(l.userDiff),
            " | ",
            _samt(int256(l.valueAfter) - int256(l.valueBefore)),
            " | ",
            _amt(l.fixedNet)
        );
    }

    function _level(uint256 i) internal pure returns (string memory) {
        if (i == 0) return "Junior";
        if (i == 1) return "Mezzanine";
        if (i == 2) return "Senior (Upper Mezz)";
        return string.concat("tranche ", vm.toString(i));
    }

    /// 6-decimal token amount
    function _amt(uint256 v) internal pure returns (string memory) {
        string memory frac = vm.toString(v % 1e6);
        while (bytes(frac).length < 6) frac = string.concat("0", frac);
        return string.concat(vm.toString(v / 1e6), ".", frac);
    }

    function _samt(int256 v) internal pure returns (string memory) {
        return v < 0 ? string.concat("-", _amt(uint256(-v))) : _amt(uint256(v));
    }

    /// FULL_PERCENT fee as a percentage
    function _bps(uint256 v) internal pure returns (string memory) {
        string memory frac = vm.toString(v % 100);
        if (bytes(frac).length < 2) frac = string.concat("0", frac);
        return string.concat(vm.toString(v / 100), ".", frac, "%");
    }

    /// INTEREST_RATE_FULL_PERCENT rate as a percentage with 4 decimals
    function _pct(uint256 v) internal pure returns (string memory) {
        uint256 x = v / 1e10; // 1e18 = 100% -> units of 1e-6 %
        string memory frac = vm.toString(x % 1e6);
        while (bytes(frac).length < 6) frac = string.concat("0", frac);
        return string.concat(vm.toString(x / 1e6), ".", frac, "%");
    }
}

contract BaseTranchePerformanceFeeBatchForkTest is TranchePerformanceFeeBatchForkBase {
    function _chain() internal pure override returns (ChainSetup memory s) {
        s.name = "Base";
        s.urlEnv = "FEE_BATCH_BASE_FORK_URL";
        s.chainId = 8453;
        s.batchFile = "base-tranche-performance-fees-2026-12.json";
        s.safe = 0xC3128d734563E0d034d3ea177129657408C09D35;
        s.sv = 0x193Bb02A24F5562b58fEB86550e6f09Bb6c41f69;
        s.lpm = 0xE1Be322323a412579b4A09fB08ff4bfcA12096B5;
        s.clearing = 0x2cF12A6d91fa4bEB5a4C17589a03e78F88f57DE2;
        s.ftd = 0x757AB3139E09Beb9cCdf59762aD00825EfAE5ED3;
        s.userManager = 0x5Dc8D315a80fd99AbEF0f327B9a52a3FBC3C93f3;
        s.controller = 0xb0D7Eb2D5036fB85A231D0E243a5b723BA5D2868;
        s.asset = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913; // USDC
        s.pools = [
            0xc987350716Fe4a7d674C3591c391D29eBA26B8Ce, // Taxation Funding (Tax Pay)
            0xc347a9e4AEC8c8d11a149d2907Deb2bF23b81C6F, // Professional Fee Funding
            0x03F93C8cAa9A82e000d35673ba34a4C0E6e117A2, // Whole Ledger Funding
            0xB6DeAb2f712eFC9DF8c1E949b194BEE12F9C04FE // Payment Finance (untouched)
        ];
        s.clearers = [
            0x7adf999af5E0617257014C94888cf98c4584E5E9, // pool admin Safe
            0x7adf999af5E0617257014C94888cf98c4584E5E9,
            0x7adf999af5E0617257014C94888cf98c4584E5E9,
            0x156aea25b5C62210Ea42F0A08791253688705eC9 // InvoiceMate Safe
        ];
        s.poolNames = ["Tax Pay", "Professional Fee", "Whole Ledger", "Payment Finance (untouched)"];
    }
}

contract XdcAuddTranchePerformanceFeeBatchForkTest is TranchePerformanceFeeBatchForkBase {
    function _chain() internal pure override returns (ChainSetup memory s) {
        s.name = "XDC AUDD";
        s.urlEnv = "FEE_BATCH_XDC_FORK_URL";
        s.chainId = 50;
        s.batchFile = "xdc-audd-tranche-performance-fees-2026-12.json";
        s.safe = 0x1E9ed74140DA7B81a1612AA5df33F98Eb5Ea0B4D;
        s.sv = 0x34d17c9DD1f31Fb34757DE923EC083601d0eDFFe;
        s.lpm = 0xa46143db92aBe5bB1f61d13d8C1cCd50fc40Ca10;
        s.clearing = 0xAF0a66953Eba1c5353eB7425b398B213Bb2c6121;
        s.ftd = 0xD498baBCF8D0eC89E129fB874DAB9e4C35cD2a52;
        s.userManager = 0x9b57dF89e59235f0481A5Fae942302c8831e1B81;
        s.controller = 0xe81D1C0E031da0E357928ED19aA1EbF6A2f5C904;
        s.asset = 0x9fe4E6321eEB7c4bc537570F015e4734b15002B8; // AUDD
        s.pools = [
            0x20F42FB45f91657aCf9528b99a5a16d0229C7800, // Taxation Funding (Tax Pay)
            0x3b7cb493Aa22f731DB2ab424D918e7375E00F6A9, // Whole Ledger Funding
            0xEDa50C91a8c4CA8A83652b8542c0b3BD00A71fad, // Professional Fee Funding
            0xE5dc5328c8690A164AAC611a22DD74541fB138d8 // Designated Purpose (untouched)
        ];
        s.clearers = [
            0x880Aa2d6eEC5bD573059444cF1b3C09658f8c112, // pool admin Safe
            0x880Aa2d6eEC5bD573059444cF1b3C09658f8c112,
            0x880Aa2d6eEC5bD573059444cF1b3C09658f8c112,
            0x880Aa2d6eEC5bD573059444cF1b3C09658f8c112
        ];
        s.poolNames = ["Tax Pay", "Whole Ledger", "Professional Fee", "Designated Purpose (untouched)"];
    }
}
