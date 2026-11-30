# Batch 2026-11, stage LOCKSWITCH: no lock from before the token switch ever pays the new token

Branch `batch/s-lockswitch` (from `batch/2026-11` @ 98e865f). Contracts touched: `KSULocking`, `IKSULocking` (two
events). Rollout: `upgradeBatchLib.ts`, `buildUpgradeBatch.ts`, `buildPreliminaries.ts` (doc), the fork invariants.
Supersedes `S-ksu.md` §3a (the migration's preconditions) and step 10 of `S-rollout.md`.

## Defect

`_withdrawUserLockId` paid a lock's principal in whatever token the contract held at the time of the unlock.
`migrateKsuToken` refused only while rKSU or fee eligibility existed, so a lock that minted no rKSU (a zero-multiplier
period, an amount below the rounding floor, the remainder of a partial unlock) survived the switch unseen and could
later be unlocked 1:1 in KASU, paid from other lockers' KASU. Closing such locks depended on an off-chain scan being
complete and on one `emergencyWithdraw` call per lock inside the batch; an open rKSU lock also made the migration
revert.

The same class, checked: rKSU balances and the rKSU balance history read by loyalty, the old fee-eligibility total and
reward debts, fee shares, bonus entitlements and lock ids. All are handled below.

## Design chosen: an in-place boundary, cleared lazily per user (option B)

At the switch the contract records the old token (`legacyKsuToken`), the rKSU in existence (`legacyRKSUSupply`) and
the fee index; it resets the old fee-eligibility total. Nothing else is touched and nothing is iterated:

- **Legacy locks.** Every lock open at the switch is a legacy lock. A user's legacy state is cleared once, by the
  user's first call after the switch (`_settleLegacy`, run before anything else in `lock`, `lockWithPermit`, `unlock`,
  `claimFees`, `emergencyWithdraw`, `enableFeesForUser`, `disableFeesForUser`). It records the user's lock count
  then: lock ids below it are legacy for ever. A user not cleared yet has only legacy locks (any new lock clears first).
- **Payout.** A legacy lock pays out only in the old token, by its owner (`unlock`, after its period, `whenNotPaused`
  as before) or by the admin (`emergencyWithdraw`). It never touches rKSU, fee shares or the new-token total.
  `LegacyLockWithdrawn(user, lockId, legacyKsuToken, amount, receiver)` is emitted; the existing `UserUnlocked` /
  `EmergencyWithdraw` report 0 rKSU burned.
- **rKSU.** `balanceOf` is 0 for a user not cleared yet; `totalSupply` leaves out `legacyRKSUSupply`. Clearing burns
  the user's legacy rKSU outside the balance history (the history never held it) and lowers `legacyRKSUSupply` by the
  same amount. Invariant: `legacyRKSUSupply == Σ raw rKSU of users not cleared yet`, so `totalSupply` is exactly the
  rKSU of new-token locks. `rKSUBalanceAt` returns `balanceOf` for a user with no history (0 before clearing) and the
  history after it (its first entry is the 0 held before the first new lock). rKSU does not transfer.
- **Loyalty.** `UserManager` reads only `rKSUBalanceAt` (levels) and `balanceOf` (junior-tranche right): both exclude
  legacy rKSU. Loyalty credits made before the switch are dropped by stage REWARDS.
- **Fees.** Fee shares exist only for locks opened by the new implementation. On Base the upgrade and the switch are
  one call (`upgradeAndCall(migrateKsuToken)`), and the switch refuses a proxy that ever ran the new implementation
  (`lastActivatedDay != 0`; the previous implementation never wrote that slot), so no pre-switch lock has a fee share,
  a warming bucket or a balance history. The old eligibility total is reset to 0. USDC fees accrued before the switch
  are booked at clearing with the old formula at the fee index of the switch (`legacyRKSU × index / 1e24 − debt`),
  shown by `rewards` before that, and stay claimable; nothing emitted after the switch reaches legacy rKSU.
- **Bonus.** A bonus is paid at lock time only; there is no stored entitlement. After the switch the bonus contract
  pays KASU (stage KSU); old KSU sent to it is never paid out.
- **`userTotalDeposits`.** Now the total of new-token locks (0 for a user not cleared yet). The storage variable is
  renamed `_userTotalDeposits` (same slot; `renames.json` + `@custom:oz-renamed-from`), and the getter is a function
  with the same selector.
- **`migrateKsuToken`.** Only the proxy admin (inside `upgradeAndCall`), `reinitializer(2)`, reverts
  `KsuTokenMigrationNotAllowed` only for the same token or a proxy that already ran the new code. No rKSU check, no
  fee check, no pause check: no other account can make it fail, and its cost does not depend on locks.

Why it holds for any lock of any kind, size or period, opened at any time before the switch, paused or not: the
classification is "existed before the switch" (the user's lock count at clearing, and clearing precedes any new lock),
not anything a lock's size or rKSU says. A lock opened in the same block before the switch is legacy; one after it
pulls the new token and is current (`test_lockInTheSwitchBlock_beforeIsLegacy_afterIsCurrent`).

### Why not a fresh locking deployment (option A)

A new proxy bound to KASU is also safe by construction, but it costs more for nothing: the new `UserManager` and
`FeeManager` implementations would embed a different locking address; the new proxy starts with no fee-recipient
flags, so every lender would have to be re-synced (lender-count-dependent batch steps, or a window with wrong
flags); roles (`setCanEmitFees`, `setCanSetFeeRecipient`), the four lock periods and `setKSULockBonus` must be
re-set; and every off-chain consumer (subgraph data source and start block, SDK chain config, backend, UI address
list) must move to the new address, and the rKSU token address changes. Option B keeps every address, needs no extra
batch step, and its only per-user work is paid by that user. B is airtight for the reasons above, so A is rejected.

## Storage (KSULocking, append-only)

| Slot | Variable | Note |
|---|---|---|
| 54 | `_userTotalDeposits` | renamed from `userTotalDeposits`, same type |
| 72 | `_legacyKsuToken` | new |
| 73 | `_legacyRKSUSupply` | new |
| 74 | `_legacyAccumulatedRewardsPerShare` | new |
| 75 | `_legacyLockCountPlusOne` | new mapping |

`node scripts/storage/checkStorageLayout.js`: KSULocking 14 baseline variables kept (one allowed rename), 13 appended.
The checker is unchanged; the rename is allowed in `test/storage-layout/18bc1c4/renames.json`.

## ABI

- `KSULocking` added: `legacyKsuToken()`, `legacyRKSUSupply()`, `isLegacyLock(address,uint256)`.
- `IKSULocking` added events: `LegacyStateSettled(address indexed user, uint256 legacyLocks, uint256 rKSUBurned,
  uint256 feesBooked)`, `LegacyLockWithdrawn(address indexed user, uint256 indexed lockId, address indexed
  legacyKsuToken, uint256 amount, address receiver)`.
- Changed meaning (same selectors): `balanceOf`, `totalSupply` and `rKSUBalanceAt` exclude pre-switch rKSU;
  `userTotalDeposits` excludes legacy locks; `rewards` includes pre-switch fees not booked yet; `migrateKsuToken`
  preconditions as above. `UserUnlocked` / `EmergencyWithdraw` of a legacy lock report 0 rKSU burned.
- Nothing removed. `KSULockingLite` is unchanged by this stage.

## Rollout

The Base batch (single transaction) is now:

| # | Call |
|---|---|
| 1 | `guard.checkBefore` (paused) |
| 2–8 | LendingPoolManager, KasuController (+ registry), KasuPoolExternalTVL, SystemVariables, beacons, UserManager (+ migration), UserLoyaltyRewards |
| 9 | `syncUserFees(u)` per stale fee recipient |
| 10 | — (removed: no per-lock call) |
| 13 | `KSULockBonus` `upgradeAndCall(initialize(KSULocking, KASU))` |
| 14 | `KSULocking` `upgradeAndCall(migrateKsuToken(KASU))` — constant cost |
| 14a | `FeeManager` upgrade |
| 15 | `setKSULockBonus(bonus)` |
| 16 | `FixedTermDeposit` temporary + `returnOrphanedShares()`, then final |
| 19 | `guard.checkAfter` (paused) |
| 20 | `unpause` |

(With an external TVL clear: `unpause`, the clear, then `checkAfter`, as before. The split puts 13–15 in part 2.)

- `FullInputs.oldTokenLocks` is replaced by `oldKsu` (the token the live KSULocking holds). `buildSteps` emits no
  `emergencyWithdraw`; `checkOrder` rejects an `oldTokenLock` step; the `emergencyWithdraw` fragment is gone.
- Builder (Base): no lock scan. It requires KSULocking slot 50 = the book's KSU and slot 64 (`lastActivatedDay`) = 0
  (`KSU_LOCKING_SLOTS`, pinned by `test_storageSlots_matchTheRolloutBuilder`); it reports the pre-switch rKSU supply,
  eligibility and the old KSU held, as information.
- New post-check probes (Base, part 2 / single): `legacyKsuToken() == old KSU`, `totalSupply() == 0`,
  `eligibleRKSUForFees() == 0`, `activeFeeShares() == 0`, besides `ksuToken() == KASU` and the guard's own fee-routing
  gate (`canDistributeFees()` consistent with `activeFeeShares`). These prove on-chain that the new code is live with
  the old token recorded as legacy and that no pre-switch rKSU or fee share counts. (a) and (c)/(d) are properties of
  the code (constant-cost switch, payout by lock classification), covered by the tests below.
- `RolloutForkInvariantsTest.test_rollout_endState` also checks the legacy token, eligibility, active shares and
  `canDistributeFees() == false`; `forkExpectations` carries `oldKsu`.
- `PRELIMINARY=lock-scan` stays, as information only. The pause preliminary stays: the batch runs paused for the
  other stages (the guard requires it on Base), not for lock safety.
- **Never upgrade KSULocking on Base without the switch.** The upgrade and `migrateKsuToken` must be the same
  `upgradeAndCall`. If the new code ever ran without it, anyone could start the fee-share day clock
  (`activateMaturedFeeShares` writes `lastActivatedDay`) and the switch would be refused for ever. `checkOrder` refuses
  a Base batch whose `upgrade:KSULocking` step is not one `upgradeAndCall` with `migrateKsuToken(token ≠ 0)` calldata,
  or appears twice (script tests cover a plain upgrade, empty calldata, a zero token and a duplicate).
- **Settlement cost, once per address.** `_settleLegacy` runs on each address's first state-changing call after the
  switch, including lenders that never locked: `UserManager`'s `enableFeesForUser` / `disableFeesForUser` on a
  tranche change during clearing pay it then, roughly 30–40k gas per lender, once (a zero-to-nonzero write of the
  lock count plus a few no-op writes). It cannot revert and cannot be inflated (one per address, KYC'd lenders only
  reach it through clearing). The writes are kept as they are, without a skip for already-zero values.
- XDC AUDD / XDC USDC: Lite deployments run `KSULockingLite` (no token, every lock function a no-op, `balanceOf` 0);
  nothing here changes Lite code, steps or probes. Their batches are unaffected.

## Live facts (Base, read-only, block 60133404)

KSULocking `totalSupply` 0, `eligibleRKSUForFees` 0, fee index (slot 57) 0, USDC balance 0, old-KSU balance 0 (no
open lock), slots 63–64 and 71–74 zero, not paused. So no USDC fee debt exists today; the design keeps any that
appears before the batch claimable. Live lock periods: 30 d (5%, no bonus), 180 d (25%, 10%), 360 d (50%, 25%),
720 d (100%, 70%); no zero-multiplier period exists today (the tests also cover one).

## Off-chain consumers (not changed here)

No address changes. What must change for display:

- `kasu-subgraph` (`src/ksuLocking.ts`, `subgraph.yaml`): it builds per-lock and per-user rKSU and locked totals from
  `UserLocked` / `UserUnlocked` and has no `EmergencyWithdraw` handler. After the switch it must handle
  `KsuTokenMigrated` (mark locks open then as legacy, drop their rKSU from totals), `LegacyStateSettled` and
  `LegacyLockWithdrawn` (old-token payouts), and index `EmergencyWithdraw`.
- `kasu-sdk` (`services/Locking/locking.ts`): loyalty ratio and lock lists come from the subgraph's `rKSUAmount`;
  legacy locks must be shown as old-token locks with no rKSU (`isLegacyLock`), and the ABI needs the new views/events.
- `kasu-ui` (`features/locking/*`, developer docs `ksu-locking-and-loyalty.md`, `smart-contracts.md`): show legacy
  locks as old-token locks withdrawable in the old token; update the docs.
- `kasu-backend` (`schema/kasu-subgraph.graphql`): follows the subgraph schema.
- `userLock(user, id).rKSUAmount` keeps the pre-switch rKSU of a legacy lock (also after a partial legacy unlock),
  while `UserUnlocked` / `EmergencyWithdraw` of that lock report 0 burned. Nothing on-chain reads it; consumers must
  treat a legacy lock's rKSU as 0 (`isLegacyLock`) rather than read `rKSUAmount`.
- rKSU `totalSupply()` is not the sum of `Transfer` events until every pre-switch holder has settled: legacy mints stay
  in the log until the settlement burn (`Transfer` to zero, then `LegacyStateSettled`). The difference is
  `legacyRKSUSupply()`. An indexer that sums transfers must subtract it, or read `totalSupply()`.

## Tests

`test/unit/locking/KSULockingTokenSwitchTest.sol` (state made by `test/shared/LegacyKSULocking.sol`, an unchanged copy
of the 18bc1c4 implementation, as the live Base proxy holds it):

- every kind of lock by the old-token holder (zero multiplier, 19 wei, partial-unlock remainder, 720 d with rKSU, 3 wei
  of rKSU, one block before the switch), switch while not paused: no rKSU, history, deposits, eligibility or fee share
  counts; each unlock pays only the old token; the new-token principal is untouched; nothing more can be taken;
- overdraw and lock period of a legacy lock; partial unlock stays legacy;
- admin emergency withdrawal of a legacy lock pays the old token, also while paused; owner unlock is pause-gated;
  the old token can no longer be locked;
- a cleared holder's new lock is current (next id), its old locks stay legacy, history has no legacy rKSU;
- same block: before the switch legacy, after it current;
- no fee share for pre-switch rKSU (emission refused while only legacy rKSU exists; a new lock takes the whole
  emission); pre-switch fees stay claimable (booked lazily or on disable) and stop growing;
- loyalty reads (`rKSUBalanceAt`, `balanceOf`) are 0 for pre-switch rKSU before and after clearing;
- bonus after the switch is KASU and only for new locks;
- the switch costs the same with 1 or 301 open locks (~gas bound asserted), works paused or not and with donations;
- refusals: same/zero token, a proxy that ran the new code, direct call, second call;
- a deployment without a switch has no legacy state; slots 50/64 match the builder;
- fuzz `testFuzz_preSwitchLocks_neverReachNewToken`: random pre-switch locks and partial unlocks by three users;
  afterwards the old token paid equals the old token held, no new token reaches them, nothing counts.

Stateful suite `test/fizz/lockswitch/` (`KSULockingSwitchFuzzTester`, Echidna/Medusa entry; Foundry runner
`KSULockingSwitchFoundryTester`): the proxy starts on `LegacyKSULocking`; four actors lock (also with permit, every
period including a zero multiplier), unlock and partially unlock, claim, are enabled/disabled for fees by the setter,
are withdrawn by the admin to a separate receiver, while fees are emitted, time moves and the system is paused and
unpaused; at a point the fuzzer picks the switch runs, and the same actors carry on (plus legacy unlocks). After every
call: SW-1 the new token held covers current locks (none held before the switch); SW-2 the old token held covers legacy
locks; SW-3 every address holds exactly the new token accounted for (no legacy lock ever pays it); SW-4
`legacyRKSUSupply` equals the rKSU the not-yet-settled actors held at the switch, and those read 0; SW-5 `totalSupply`
never reverts and equals the sum of balances; SW-6 the USDC held covers every `rewards()`; SW-7 the switch never
fails. Each withdrawal also checks in the handler that it moved only the right token. Mutation check: paying a legacy
lock in the current token, dropping the settlement from `_lock`, or not lowering `legacyRKSUSupply` at settlement each
fail the suite within seconds.

`test/fork/KSULockingSwitchFork.t.sol` (skipped unless `FORK=1`): on a Base fork, a holder of the old token opens 44
locks of every live kind on the live code, then the batch's bonus and locking calls run from the real ProxyAdmin
owner; same assertions, plus the gas bound.

`KSULockingBatchFixesTest`: the stage-KSU migration tests are replaced by the suite above (they migrated a proxy that
ran the new code from the start, which the switch now refuses).

`test/scripts/upgradeBatch.test.ts`: the Base sequence without `oldTokenLock`, its rejection, the new probes (target,
calldata, expected answer), `oldKsu` validation, the split's part 2.

## Results

Run 2026-11-21 on this branch after merging `batch/2026-11` (stage REWARDS included):

- `forge test` (default profile): 52 suites, 646 passed, 0 failed, 4 skipped (the fork suites without `FORK=1`:
  `PriceFixForkTest`, `RolloutForkInvariantsTest`, `K1ClearingUnderflowForkTest` (since renamed `ActiveTrancheMigrationForkTest`), `KSULockingSwitchForkTest`).
  `KSULockingTokenSwitchTest` 19 (17 tests + 2 utility stubs; fuzz 256 runs), `KSULockingBatchFixesTest` 31 (its 9
  stage-KSU migration tests removed, see above), `KSULockingSwitchFoundryTester` 2 (invariant 32 runs × 60 calls in
  this profile, plus the smoke sequence).
- `FOUNDRY_PROFILE=fuzz forge test --match-contract FoundryTester`: 31 passed (the protocol `FoundryTester` 29, the
  switch runner 2; the invariant 1,000 runs × 100 calls, 0 reverts). Four more seeds (`--fuzz-seed` 0x1, 0x2a, 0xbeef,
  0x5eed5), 1,000 × 100 each: all pass. In total 500,000 handler calls with every property checked after each.
  Echidna and Medusa were not run here (crytic-compile is not installed on this machine); `medusa.json` targets the
  suite.
- `KSULockingSwitchForkTest` on an anvil fork of Base (block 60142495, before the merge): 1 of 1. The switch with 44
  old-token locks on live state cost 90,303 gas (the `upgradeAndCall`).
- `node scripts/storage/checkStorageLayout.js`: all 16 baseline contracts ok (KSULocking: 14 kept with one allowed
  rename, 13 appended); `checkIdenticalLayout.js` ok; checker unit tests 14 of 14.
- `npm run test:scripts`: 68 passing. `tsc --noEmit`: the same 5 errors as the base commit, none in touched files.
- `forge fmt --check` on the touched Solidity files and `prettier --check` on the touched TypeScript: clean.
  `test/shared/LegacyKSULocking.sol`: the contract body is byte-identical to 18bc1c4's `KSULocking`.
- Sizes (`forge build --sizes`): `KSULocking` 15,574 B (margin 9,002). No production contract within 500 B of 24,576
  (closest: `PendingPool` 23,388 B, margin 1,188, untouched).
- Not run: the full upgrade-batch rehearsal (needs the share-return inputs and the owner's implementation set, as
  noted in `S-pricefirst.md`); the builder's new reads (slots 50 and 64) were checked by hand on live Base.

## Owner steps

- The old KSU token proxy (its ProxyAdmin is owned by the Kasu multisig) must not be upgraded to code with transfer
  hooks; legacy payouts assume a plain ERC20.

## Owner decisions

1. **Keep the address (option B).** Recommended and implemented. Off-chain display must learn legacy locks (above).
2. **Legacy locks stay open to their owners, in the old token.** Implemented: owners unlock after their period; the
   admin can still `emergencyWithdraw` them (old token). The alternative, stranding them, has no benefit.
3. **Pause before the batch** stays (other stages need it); it is no longer a safety condition for locks.
