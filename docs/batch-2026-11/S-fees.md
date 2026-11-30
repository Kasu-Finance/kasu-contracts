# Batch 2026-11 — stage FEES (flexible performance fees, the next-epoch rule, F18)

Branch `batch/s-fees`. Contracts touched: `SystemVariables`, `ISystemVariables`, `LendingPool`, `ILendingPool`,
`Constants.sol`. Not touched: PendingPool, FixedTermDeposit, LendingPoolManager, UserManager, clearing step 4, KSU
locking, the token.

## The rule

> **The interest a tranche earns in epoch E is charged with `SystemVariables.performanceFeeForEpoch(pool, tranche, E)`:
> the tranche override in force in E, else the pool override in force in E, else the global fee in force in E.
> Every change — global, pool or tranche, set or clear — starts in epoch `currentEpochNumber() + 1` and has no
> effect on any earlier epoch.**

- A change made during epoch N (also in N's clearing window) is first charged on the interest of epoch N + 1.
- The fee of an epoch is fixed once that epoch has started. A clearing can only target an epoch that has started,
  so nothing done during a clearing can change the fee of the epoch it clears.
- **Late clearing (backlog).** The clearing of epoch E charges the fee of E whenever it runs, never the fee of the
  wall-clock epoch (`test_backlog_chargesTheClearedEpochFee`).
- One pending change per key: changing a key again before its pending change starts replaces it. There is no
  separate cancel. To undo a pending change, restate the value in force now: the global fee or the override in force,
  or a clear if the override is unset now. Clearing an override does not "cancel a pending set" in general: if an
  earlier override is in force, a clear also removes that override from N + 1.

## 1. Resolution chain and storage (`SystemVariables`)

Each key (global; each pool; each tranche) keeps an append-only list of `PerformanceFeeCheckpoint
{uint64 startEpoch; uint16 fee; bool isSet}`, one entry per change, start epochs strictly increasing. A change
overwrites the last entry if it starts at `current + 1` (the pending one), else it is pushed. Reading epoch E takes
the last entry with `startEpoch <= E` (last entry first, else binary search; ~10k gas at 300 entries). An override
with `isSet = false` falls through; `isSet = true` with fee 0 is a real 0%.

The global fee keeps its slot: `performanceFee` is renamed `_performanceFee` (same slot 54,
`@custom:oz-renamed-from performanceFee`). It is the global fee before the first scheduled change. Only
`initialize` writes it. With no checkpoint every epoch resolves to it, so on upgrade day every epoch resolves to
the fee in force at the upgrade.

Setters, all `onlyAdmin` (`ROLE_KASU_ADMIN`): `setPerformanceFee` (now scheduled), `setPoolPerformanceFee`,
`clearPoolPerformanceFee`, `setTranchePerformanceFee`, `clearTranchePerformanceFee`. Zero addresses revert
`ConfigurationAddressZero`. Tranche overrides are keyed by the tranche address and not checked against the pool's
tranches; admin tooling reads back `performanceFeeFor(pool, tranche)` after every set.

Views: `performanceFee()` (kept: the global fee in force now), `performanceFeeFor(pool, tranche)`,
`performanceFeeForEpoch(pool, tranche, epoch)`, `performanceFeeAt(epoch)`, `poolPerformanceFeeAt` /
`tranchePerformanceFeeAt` (`(fee, isSet)`), `pendingPerformanceFee()` → `(isPending, fee, startEpoch)` and
`pendingPoolPerformanceFee` / `pendingTranchePerformanceFee` → `(isPending, fee, isSet, startEpoch)`. A pending
view reports a change only if it differs from the value in force now: a restated value is not pending.

## 2. Fee cap

`MAX_PERFORMANCE_FEE = 50_00` in `src/core/Constants.sol`, enforced on all five setters and in `initialize`
(`InvalidConfiguration`). It must stay at most `FULL_PERCENT`: above 100% the clearing's `FULL_PERCENT - fee` and
`interest - fee` underflow (`test_cap_atMostFullPercent`). A live fee above the cap at the upgrade is not touched:
it keeps being charged exactly as before, but cannot be restated; only a value within the cap can be set
(`test_cap_liveFeeAboveCap`, `test_upgrade_liveFeeAboveCap_keepsBeingCharged`).

## 3. Snapshot per (tranche, epoch) (`LendingPool`) — F18

**Defect.** The fixed-rate step of a clearing read the live fee, while the base step had booked the epoch's
interest at the fee of the clearing's first transaction. A fee change between the two transactions mis-charged
every fixed-term lock of that clearing.

**Fix.** (1) The next-epoch rule: no change can apply to the epoch being cleared. (2) `_applyTrancheInterest`
resolves the fee once per tranche, writes it to `_performanceFeeSnapshots[tranche][epoch]` (also for an empty
tranche) and uses it. Every fixed-rate read (back-calculation, top-up fee, claw-back fee) returns the snapshot.

**Fallback.** Only an epoch whose base step ran under the previous implementation has no snapshot (an upgrade
inside a clearing). The fixed-rate step then uses `performanceFeeForEpoch` of that epoch, which equals the fee the
old base step charged unless the fee was changed with the old instant setter in between. The rollout gates exclude
that case.

**Views and events.** `LendingPool.performanceFeeSnapshot(tranche, epoch)` → `(fee, isSet)`.
`TrancheInterestAccrued(tranche indexed, epoch indexed, grossInterest, feeRate, feeAmount)` per tranche from the
base step, and `TrancheFixedInterestDiffAccrued(tranche indexed, epoch indexed, user indexed, int grossInterestDiff,
feeRate, int feeAmountDiff)` per lock from the fixed-rate step (negative for a claw-back). Existing events are
unchanged and still emitted.

## 4. Equivalence with the current behaviour

Rounding is unchanged: the base fee is `interestAmount * feeRate / FULL_PERCENT` and the fixed-rate formulas are
the same expressions; only the source of the rate moved. With no override and no fee change the rate is
`_performanceFee` everywhere, the value the old code read from the same slot. The upgrade tests run the previous
implementations on the same proxy and beacon and compare the full state (fees owed, users owed, supply, cash, tranche
balances, lock shares, user shares) with the upgraded run: `test_upgrade_midLock_identicalToLegacy`,
`test_upgrade_midBacklog_identicalToLegacy`, `test_upgrade_midClearing_identicalToLegacy`,
`test_upgrade_liveFeeAboveCap_keepsBeingCharged`. Identical to the unit.

Pre-upgrade history is not reconstructed: `performanceFeeForEpoch` for an epoch before the upgrade returns the fee
in force at the upgrade. No money path reads those epochs.

## 5. Lite deployments

There is no Lite variant of `SystemVariables` or `LendingPool`; both modes deploy the same contracts, so the rule,
overrides, cap and snapshot are identical. `ProtocolFeeManagerLite` (downstream of the fee) is unchanged.

## Storage / ABI

- `SystemVariables`: slot 54 renamed `performanceFee` → `_performanceFee` (allowed in
  `test/storage-layout/18bc1c4/renames.json`); appended `_performanceFeeCheckpoints`,
  `_poolPerformanceFeeCheckpoints`, `_tranchePerformanceFeeCheckpoints` (slots 66–68).
- `LendingPool`: appended `_performanceFeeSnapshots` (slot 17).
- `node scripts/storage/checkStorageLayout.js` and `validateUpgradeAgainstManifest.js` (now also covering
  `SystemVariables` and `LendingPool`): all ok.
- ABI added — `SystemVariables`: the four override setters/clearers, `performanceFeeFor`, `performanceFeeForEpoch`,
  `performanceFeeAt`, `poolPerformanceFeeAt`, `tranchePerformanceFeeAt`, the three pending views; events
  `PerformanceFeeScheduled`, `PoolPerformanceFeeScheduled`, `TranchePerformanceFeeScheduled`. `LendingPool`:
  `performanceFeeSnapshot`; events `TrancheInterestAccrued`, `TrancheFixedInterestDiffAccrued`.
- ABI kept, behaviour changed: `performanceFee()` is the global fee in force this epoch; `setPerformanceFee` takes
  effect next epoch and reverts above the cap. `PerformanceFeeUpdated(fee)` is still emitted, at scheduling time
  (up to one epoch before the fee is charged); `PerformanceFeeScheduled` carries the start epoch.

## Tests

- `PerformanceFeeScheduleTest`: resolution, next-epoch rule for every setter, pending views (including restated
  values), cap (including the `FULL_PERCENT` guard and a live fee above the cap), access, zero addresses, events,
  and a model-based fuzz of the schedule.
- `PerformanceFeeClearingTest`: every clearing call checks each accrual event against the snapshot and the resolved
  fee, and fees booked = Σ ⌊gross × snapshot fee / 10 000⌋. F18 for the global setter and both overrides, the
  snapshot alone protecting the fixed-rate step, backlog, a fuzz property, and the upgrade tests above.
- Fuzz suite: GL-24 regressions for the global setter and both overrides; new property GL-36 (fees booked match the
  snapshot), Foundry only because it reads logs; GL-24 runs on every engine.

## Sizes

| Contract | Before | After | Margin |
|---|---|---|---|
| `LendingPool` | 19,716 | 20,213 | 4,363 |
| `SystemVariables` | 6,432 | 9,521 | 15,055 |
| `PendingPool` (not touched) | 23,079 | 23,079 | 1,497 |

## Rollout rules

1. **No pool mid-clearing at the upgrade.** The batch reverts unless, for every pool on the chain,
   `lendingPoolClearingStatus(pool, nextLendingPoolClearingEpoch(pool))` is `UNINITIALIZED`. The batch builder stage
   enforces this on-chain. (An upgrade inside a clearing after an old-style fee change would leave that clearing
   unrecoverable without another upgrade.)
2. **`SystemVariables` is upgraded before, or with, the `LendingPool` beacon, in the same batch.** The new
   `LendingPool` calls `performanceFeeForEpoch`, which the old `SystemVariables` lacks. The rehearsal checks that
   `performanceFeeForEpoch(pool, tranche, current)` answers for every pool and tranche after the batch.
3. **Cap pre-check aborts the batch script.** The script reads `performanceFee()` per chain and aborts if it is
   above `MAX_PERFORMANCE_FEE`, so the decision is made before signing.
4. **No fee change until the off-chain work has shipped.** No `set*` or `clear*PerformanceFee` call after the
   upgrade until the subgraph indexes the `*Scheduled` and accrual events, the SDK exposes the per-tranche fee, and
   the app reads it per pool and tranche. Until then every app shows one global fee.
