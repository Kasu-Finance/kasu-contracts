# Batch 2026-11 — stage FIXEDTERM (stopped pools and fixed-term locks: F1, F7, F8)

Branch `batch/s-fixedterm`, on top of the K1 and CLEARING stages (both kept as merged). Contracts touched:
`FixedTermDeposit`, `LendingPool`, `LendingPoolManager`, `IFixedTermDeposit`, `ILendingPoolManager`; new
`src/core/interfaces/lendingPool/ILendingPoolStoppable.sol`. No storage variable added anywhere.

## The epoch rule (F7), stated once

> The clearing of epoch `t` pays the fixed rate to a lock only if `epochLockNumber < t <= epochUnlockNumber`.

A clearing of epoch `t` runs in the clearing window at the end of epoch `t` and books that epoch's interest.
Step 1 (fixed-term interest) runs before step 4 (deposit acceptance), and a manual lock cannot be made while
the pool's clearing is pending. So:

| Lock | `epochLockNumber` | Paid by clearings | Full epochs locked |
|---|---|---|---|
| Automatic, created in step 4 of clearing `E` | `E` (the epoch being cleared) | `E+1 .. E+D` | `E+1 .. E+D` |
| Manual, made during epoch `N` before clearing `N` | `N` | `N+1 .. N+D` | `N+1 .. N+D` |
| Manual, made in the window of `N` after clearing `N` | `N` | `N+1 .. N+D` | `N+1 .. N+D` |

Every lock is paid exactly `D = epochLockDuration` times, for the epochs it was locked for the whole of; it is
released by clearing `epochUnlockNumber`. The upper bound `t <= epochUnlockNumber` is already implied by the release at
maturity; it is kept in the check so the rule is complete in one place.

**Automatic locks start at the clearing epoch.** `lockFixedTermDepositAutomatically` now takes the lock epoch
from `ClearingCoordinator.nextLendingPoolClearingEpoch(pool)` (the epoch whose step 4 is running) instead of the
deposit request's epoch. They are equal for every request accepted in its own epoch's clearing; for a request
carried over to a later clearing the lock now starts when it is accepted and gets its full D epochs. The parameter
stays in the ABI and is ignored.

**Locks created before the upgrade.** Nothing is stored per lock that the rule needs beyond
`epochLockNumber` and `epochUnlockNumber`, which every live lock already has, so no migration. For every live
lock whose lock epoch has already been cleared (all automatic locks, and every manual lock older than the last
clearing) the remaining schedule is identical to the old code: same clearings, same amounts. The only lock the
rule treats differently is a manual lock made during the epoch in which the upgrade lands, before that epoch's
clearing: it gets its D full epochs under the rule above. Payments already made stay. See "Rollout rules".

## F1 — a stopped pool stops paying fixed-term interest

**Rule.** A stopped pool books no fixed-term interest and accepts no new lock; lenders can take their locked shares
out.

**Fix.**
- `LendingPool.applyFixedRateInterests` returns without effect in a stopped pool (the pool is the authority for
  money), and `FixedTermDeposit.applyFixedTermInterests` reads the stop flag once per batch and does not call it.
  Base interest was already zero after `stop`. So from `stop` on, no interest of any kind is booked and no shares
  move between lenders. Matured locks are still released at their unlock clearing for exactly their shares (a
  requested withdrawal still becomes a priority withdrawal request).
- **Last partial period.** Interest applied by clearings completed before `stop` stands; nothing is paid for the
  epoch in which the pool is stopped or after (its clearing books zero base and zero fixed interest). This is the
  rule base interest already followed.
- New locks: `_lockFixTermDeposit` (both paths) reverts `LendingPoolIsStopped`. The automatic path is unreachable
  there anyway (`acceptDeposit` is `lendingPoolShouldNotBeStopped`).
- **Lender exit.** `LendingPoolManager.exitStoppedPoolFixedTermDeposit(pool, id, arrayIndexHint)` (`whenNotPaused`,
  `validLendingPool`) → `FixedTermDeposit.exitStoppedPoolFixedTermDeposit(user, pool, id, hint)`
  (`onlyLendingPoolManager`, lock must exist and belong to the caller, pool must be stopped). Returns exactly
  `lock.trancheShares`, no penalty, then the lender can request a normal withdrawal. It is refused only while step 1
  of the pool's current clearing (`nextLendingPoolClearingEpoch`) is half processed (`PENDING`), because removing a
  lock swaps another lock into the slot that step iterates. It works while the clearing is merely overdue, so the
  exit does not depend on the operator running clearings.
- **Bounded stop.** `stop` does not touch the locks (settlement is lazy: per lock by the lender, or at maturity in
  the batched step 1). Test: `stop` gas with 1 and with 60 locks is the same.
- **Custody.** Every path that removes a lock transfers exactly its stored shares, and in a stopped pool no path
  changes them, so `balanceOf(FixedTermDeposit) == Σ live lock shares` holds (asserted after every clearing in the
  property test and by fuzz property GL-08).

**Lite mode.** There is no Lite variant of `LendingPool` or `FixedTermDeposit`: both modes deploy the same
contracts (`deploy_1.ts`), so the same rules apply everywhere.

## F8 — a floor on manual locks

**Rule.** Every lock in the step-1 array must carry real capital, so the per-clearing loop grows only in
proportion to locked money.

**Fix.** `lockFixedTermDepositManually` (the only target of `LendingPoolManager.lockDepositForFixedTerm`, so the
manager entry is covered by the same check, and so is any future caller) reverts, in this order:
- `LendingPoolIsStopped` in a stopped pool (checked first, so a stopped pool, whose minimum `stop` sets to 0,
  keeps its own error);
- `FixedTermDepositZeroShares(lendingPool)` for zero shares;
- `FixedTermDepositNoMinimum(lendingPool, tranche)` when the tranche's minimum deposit is configured as 0 (fail
  closed: no floor, no manual lock);
- `FixedTermDepositBelowMinimum(lendingPool, tranche, minDepositAmount, lockAssets)` when
  `convertToAssets(trancheShares)` is below the tranche's configured minimum deposit
  (`LendingPool.trancheConfigurationDepositLimits`, the same value a deposit request must meet).

The floor is checked at lock time and applies to the lock as a whole, also when it is the lender's entire
flexible position: a position whose value has fallen below the minimum (after withdrawals or a loss) cannot be
locked. Allowing a
"whole position below the minimum" exception would reopen the route: a position can be withdrawn down to dust
and then locked, and repeated over positions. So the rule is strict.

The automatic path creates no lock for zero shares and returns without reverting (a dust acceptance must never
stop a clearing). The claim made here at first, that the deposit minimum already bounds automatic locks, was wrong:
step 4 accepts requests pro-rata, so an automatic lock could be worth far less than the minimum. Stage REFIX
(`S-refix.md`, REFIX-2) adds the floor to the automatic path (skip, never revert).

**Bound.** With minimum deposit `M`, capital `C` (valued at lock time) can hold at most `C / M` manual locks. Step 1 costs about
**81k gas per lock** for a paying clearing and **92k per lock** when the lock is also released at maturity
(measured in `test_step1Gas_manySmallLocks`, 100 locks with real premium minted into each; a requested withdrawal
adds the priority-withdrawal request on top). So the extra step-1 gas per clearing is at most about
`81k × C / M`, for the `epochLockDuration` clearings of the term; e.g. `M` = 1,000 units bounds it at 81k gas per
1,000 units locked. Step 1 is batched by `fixedTermDepositBatchSize`, so a clearing never needs to fit all locks in
one transaction (at 30M gas, ~250 locks per batch with a wide margin). A tranche configured with minimum 0 accepts
no manual lock at all, so the bound always holds; tranches offering fixed-term configs need a non-zero minimum for
manual locks to work (rollout check below). `stop` and the lender exit do not iterate the array (the exit's
index search runs only when the caller's hint is wrong).

**Locks created before the upgrade** below the floor are not touched: they keep running, are paid (a dust lock's
premium rounds to almost nothing), are released at maturity with exactly their shares, and can exit a stopped pool
(`test_preUpgradeDustLocks_*`).

## Fee interaction (next stage)

The three fee reads in `LendingPool._applyFixedRateInterests` now go through one private hook,
`_fixedRatePerformanceFee(tranche, epoch)`, which returns `SystemVariables.performanceFee()` as before. The next
stage returns the fee snapshotted for (tranche, epoch) there without touching the calculation. (Passing the fee as a
parameter instead hits stack-too-deep in the non-IR fuzz profile.) No other fee read changed; values unchanged.

## Storage / ABI

- Storage: none added, none moved (`FixedTermDeposit`, `LendingPool`, `LendingPoolManager`).
- Added: `FixedTermDeposit.exitStoppedPoolFixedTermDeposit(address,address,uint256,uint256)`,
  `LendingPoolManager.exitStoppedPoolFixedTermDeposit(address,uint256,uint256)` (and in both interfaces); error
  `IFixedTermDeposit.FixedTermDepositZeroShares(address)`, error
  `IFixedTermDeposit.FixedTermDepositBelowMinimum(address,address,uint256,uint256)`, error
  `IFixedTermDeposit.FixedTermDepositNoMinimum(address,address)`; interface `ILendingPoolStoppable` (declares the
  existing public getter `isLendingPoolStopped()`).
- Behaviour, same ABI: `lockFixedTermDepositAutomatically` ignores its `epochNumber` argument;
  `applyFixedRateInterests` is a no-op in a stopped pool; manual locks revert for zero shares, below the tranche
  minimum deposit, when that minimum is 0, and in a stopped pool (checked first).
  The exit emits the existing `FixedTermDepositEnded(pool, id)`; off-chain code that reads `FixedTermDepositLocked`
  should note that `epochLockStart` of an automatic lock is now the accepting clearing's epoch.
- `docs/KasuErrorCodes.json`: `FixedTermDepositZeroShares(address)` (`0x7202c982`) and
  `FixedTermDepositBelowMinimum(address,address,uint256,uint256)` (`0xf1c81390`) and
  `FixedTermDepositNoMinimum(address,address)` (`0xed56a23e`) added.

## Tests

`test/unit/core/FixedTermDepositEpochAndStopTest.sol` (one-tranche pool, fixed 0.2% vs base 0.1% per epoch):
- F7: `test_manualLockBeforeClearing_paidExactlyDuration`, `test_manualLockAfterClearing_paidExactlyDuration`,
  `test_autoLock_paidExactlyDuration`, `test_autoLock_carriedOverRequest_startsAtAcceptingClearing`.
- F7 property: `testFuzz_fixedRateEpochsEqualFullEpochsLocked` (256 runs; duration 1–5, automatic / manual
  mid-epoch / manual after the clearing, optional stop at any point): at every clearing, paid ⇔ the lock existed at
  the epoch's start and still exists and the pool is not stopped; total paid = full epochs locked = duration when no
  stop cuts it; custody = Σ lock shares after every clearing; the lock never outlives its unlock epoch.
- F7 upgrade: `test_upgradeMidLock_liveLocksKeepTheirSchedule` runs the pre-batch implementation
  (`test/unit/core/legacy/FixedTermDepositLegacy.sol`, the 18bc1c4 code renamed) behind the proxy, creates an
  automatic lock, a manual lock already paid for its lock epoch, and a manual lock made before its epoch's
  clearing, then compares (snapshot / revert) the old implementation continuing against an upgrade at that point:
  the first two keep the same schedule and amounts; the third loses only the partial-epoch payment and is paid D.
- F1: `test_stop_noInterestAfterStop`, `test_stop_applyFixedRateInterests_isNoop`, `test_stop_manualLockReverts`,
  `test_stop_automaticLockReverts`, `test_stop_lenderExit_exactShares`, `test_stop_lenderExit_wrongIndexHint`,
  `test_stop_lenderExit_notStopped_reverts`, `_notOwner_reverts`, `_unknownId_reverts`, `_onlyThroughManager`,
  `_whenPaused_reverts`, `test_stop_lenderExit_blockedOnlyDuringStep1` (overdue clearing allowed, half-processed
  step 1 refused, finished step 1 allowed), `test_stop_maturedLock_releasedWithoutPremium` (paid out at the
  stop-time price), `test_stop_gasIndependentOfLockCount` (1 vs 60 locks, identical gas).
- F8: `test_manualLock_zeroShares_reverts`, `test_autoLock_zeroShares_noLockNoRevert`,
  `test_manualLock_minimumBoundary` (shares worth minimum − 1 and one share-wei revert with the exact error; the
  smallest share amount worth the minimum locks), `test_manualLock_wholePositionBelowMinimum_reverts`, `test_manualLock_zeroMinimum_reverts` (running pool, minimum
  0: reverts; `test_stop_manualLockReverts` keeps asserting `LendingPoolIsStopped` with the stopped pool's 0
  minimum),
  `test_preUpgradeDustLocks_releasedAtMaturity` and `test_preUpgradeDustLocks_exitAfterStop` (zero-share and dust
  locks made by the old implementation, then upgrade: refused anew, processed, released or exited with exactly their
  shares, custody holds), `test_step1Gas_manySmallLocks`.
- Fuzz suite: `test_repro_GL09_GL12_manualLock` → `test_regression_GL09_GL12_manualLock` (zero-share lock reverts;
  the mid-epoch lock is not paid by its own epoch's clearing and is paid by the next); `test_repro_GL10_GL11_stoppedPool`
  → `test_regression_GL10_GL11_stoppedPool` (lock reverts, nothing booked after stop, lender exits for exactly the
  lock shares, GL-08 custody). New handler `lpm_exitStoppedPoolFixedTermDeposit` (asserts the exit returns exactly
  the lock shares). Two replayed sequences called locks that now revert (a zero-share lock in
  `test_repro_GL24_feeChangeMidClearing`, a lock after stop in `test_regression_GL20_...`): the GL-20 one now
  asserts the exact `LendingPoolIsStopped` revert. In GL-24 the zero-share lock only served to split step 1 into two batches
  around the fee change; it is replaced by a real lock of a small flexible position added at the start, so the
  repro still breaks GL-24 for the next stage.
- Existing `FixedTermDepositTest` passes with one change, the tranches of its two pools with manual locks get a minimum deposit of 1 (was 0), which
  manual locks now require (its manual lock is made after the clearing, so its schedule is
  the same under the new rule).

Commands: `forge test` (351 passed, 1 skipped), `FOUNDRY_PROFILE=fuzz forge test --match-contract FoundryTester`
(all 19 green). Storage: `forge inspect` layouts of `FixedTermDeposit` and the 18bc1c4 copy are identical;
`LendingPool` and `LendingPoolManager` gained no state variable.

## Decisions not in the brief

- Automatic locks start at the clearing epoch (see F7) rather than the request's epoch.
- The lender exit is a new entry point rather than releasing every lock inside `stop` or in the next clearing:
  `stop` stays O(1) and lenders do not wait for the operator. Matured locks are still released by step 1.
- The exit ignores `withdrawRequested`; the lender requests a normal withdrawal with the returned shares.
- The exit is allowed while a clearing is overdue, refused only while step 1 is half processed.
- The step-1 loop body moved into `_processFixedTermDeposit` (same logic) to fit the stop flag under the non-IR stack
  limit of the fuzz profile; the stop flag is read once per batch, not per lock.
- The manual-lock floor reuses the tranche minimum deposit rather than a new per-config minimum (no storage, one
  setting for operators); it is strict, with no whole-position exception (see F8).
- The lender exit keeps `whenNotPaused`: pause freezes every state change, and the exit moves only
  non-transferable shares, so nothing is lost by waiting.
- `docs/fixed-term-deposits.md` updated (lock start, paid epochs, stopped pool, exit, lock floor).

## Rollout rules

- Upgrade `FixedTermDeposit`, the `LendingPool` beacon and `LendingPoolManager` in **one Safe batch** (any order is
  safe on its own, one batch avoids a window with mixed rules).
- Execute it **outside any clearing**, in the clearing window **after the epoch's clearings have ended** for every
  pool (no step 1 `PENDING`). Then no live lock's schedule changes: manual locks made in that window are on the
  same schedule under both codes.
- Pre-signing check: list live manual locks (`FixedTermDepositLocked` from `lockDepositForFixedTerm`) with
  `epochLockNumber == currentEpochNumber()` whose pool's clearing for that epoch has not ended. Under the rule above
  the list is empty; if not, those locks (only) are paid from the next epoch instead of the current partial one.
- Pre-signing check: every tranche with a fixed-term config has a non-zero minimum deposit; otherwise manual locks
  there revert `FixedTermDepositNoMinimum` after the upgrade.
- Operations: in a stopped pool, finish any step 1 that was started (the lender exit is refused while it is
  half processed).
