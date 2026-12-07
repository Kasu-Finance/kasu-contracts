# Batch 2026-11, stage FINAL: last fixes before signing

Branch `batch/s-final` (from `batch/2026-11`). Base and XDC unless stated. This stage answers the last review's items;
each section says what the behaviour is now and how it is tested.

## D-1 — the epoch price snapshot and the price fix

**Behaviour.** `SystemVariables.updateKsuEpochTokenPrice()` is permissionless and takes one snapshot per epoch; every
loyalty level of that epoch is computed from it, and it cannot be retaken within the epoch. The snapshot must come from
the fixed price contract.

- **The price-fix batch is now two calls in one MultiSend** (`S-pricefirst.md`): the upgrade of the price proxy, then
  `updateKsuEpochTokenPrice()`. The second call takes the execution epoch's snapshot from the fixed contract in the
  same transaction. It never reverts: when the snapshot is already taken it does nothing, so the batch cannot be
  blocked by someone else taking the snapshot first.
- **The price-fix builder checks the snapshot before writing the batch** (`snapshotChecks` in `priceFixLib.ts`):
  - not taken this epoch: builds (call 2 takes it);
  - taken at the pinned price: builds (call 2 changes nothing);
  - taken at another price: refuses, and prints the remedy: wait for the next epoch boundary (the time is printed) and
    rebuild; or rebuild with `PRICE_FIX_ACCEPT_SNAPSHOT_EPOCH=<epoch>` to execute the price fix anyway. The
    acknowledgement counts for that one epoch only, and the summary states that the upgrade batch cannot run until the
    next epoch;
  - a snapshot epoch after the current epoch (a broken clock or a wrong contract): refuses.
- **The upgrade batch refuses a wrong snapshot of its execution epoch**, in two places:
  - its builder (`mainBatchSnapshotError` in `upgradeBatchLib.ts`) refuses to write the batch, with the same remedy;
  - its guard: `UpgradeBatchGuard.checkAfter` reverts `KsuEpochPriceUnexpected(epoch, snapshot, expected)` when the
    current epoch's snapshot is taken at a price other than the expected one. Every Base part runs it (single batch,
    and both parts of the split, which all carry the price in their post-conditions); Lite skips it (no price contract
    in the post-conditions).
- **Rehearsal.** `rehearsePriceFix.ts` fails unless, after execution, the execution epoch's snapshot exists and is the
  pinned price; `PriceFixForkTest.test_priceFix_executionEpochSnapshotIsPinned` asserts the same on the fork.

**Owner steps.** Build and execute the price fix as in `S-pricefirst.md`. The upgrade batch can follow in a later epoch,
or in the same epoch when the price fix's second call took the snapshot. If any builder refuses on the snapshot, wait
for the next epoch boundary and rebuild.

- **Acknowledged snapshot.** A build with `PRICE_FIX_ACCEPT_SNAPSHOT_EPOCH=<epoch>` records `acceptedSnapshotEpoch` in
  `base-price-fix.inputs.json`. The rehearsal then accepts a snapshot other than 2e18 for exactly that epoch, still
  requires the price contract to answer 2e18 (and the fork tests still check the implementation), and prints that the
  upgrade batch waits for the next epoch boundary. For any other epoch it refuses as before.
- **Do not reset the price in the epoch the upgrade batch runs.** The upgrade batch expects the price read at its
  build. A `resetKsuTokenPrice` after the epoch's snapshot was taken makes the build expect the new price while the
  snapshot holds the old one, so the guard reverts `KsuEpochPriceUnexpected` until the next boundary (nothing executes
  and the Safe nonce is not used; execute after the boundary).

**Tests.** `UpgradeBatchGuardTest`: snapshot taken at the expected price passes; not taken this epoch passes whatever it
held; taken at another price reverts; Lite skips. `priceFixBatch.test.ts`: the two calls, their order and targets, the
snapshot gate in every case above (including an acknowledgement for a different epoch), the upgrade-batch side, and the
summary.

## D-2 — automatic fixed-term locks judge the request-time minimum

**Choice.** The automatic lock compares the accepted part with the minimum the request was checked against, not with
the tranche's live minimum. Before, a minimum changed between the request and the clearing changed the outcome: raised
above the request, a fully accepted fixed-term request became flexible; set to 0, every pending fixed-term request
became flexible.

- **Storage (append-only).** `PendingPool` appends `mapping(uint256 dNftId => uint256) _fixedTermMinimumPerDeposit`
  after its last variable. `requestDeposit` records the minimum it checked, for fixed-term requests only; a top-up of the
  same request records the minimum of its own check (the latest). The entry is deleted with the request.
- **ABI.** `IFixedTermDeposit.lockFixedTermDepositAutomatically` gains a seventh parameter, the request minimum. It is
  callable only by the pool's pending pool, and both are upgraded in the same batch; the new selector means a
  mismatched pair fails closed instead of misreading an argument.
- **Behaviour.**
  - 0 recorded (a request made before the upgrade): no floor, as under the old code. A pro-rata acceptance can then
    create one small lock per such request (one per request, bounded as before the batch). The builder's facts show
    the pending deposits before signing; keep that fact in the signing summary.
  - otherwise: the accepted part (valued with `previewMint`) below the recorded minimum is skipped (the shares stay
    flexible, `FixedTermDepositAutoLockSkipped` carries the recorded minimum); at or above it, it locks.
  - a minimum change in the middle of a clearing (between step-4 batches) changes nothing for the requests still to be
    processed: lenders of one clearing are treated alike.
- **Size.** PendingPool after the change: see the size table below.

**L-FT1 (pro-rata dilution).** Kept as a documented rule: the floor applies to the accepted part, so a request
accepted pro-rata below its request-time minimum is skipped, for every lender alike, whoever caused the
oversubscription. A diluted honest request and a dust lock cannot be told apart on chain, and the floor exists to bound
the number of locks per unit of capital. The lender can still lock the flexible shares by hand against the live
minimum. Dropping the floor is an owner decision (open question below).

**L-FT2 (manual lock of exactly the minimum).** The manual floor now values the shares with `previewMint` (rounded up),
like the automatic one, so the shares a deposit of exactly the minimum minted can be locked by hand (with
`convertToAssets` they read minimum − 1 and reverted).

**Tests** (`FixedTermDepositEpochAndStopTest`): minimum removed after the request still locks; minimum raised after the
request still locks; minimum lowered after the request keeps the request-time floor (and the manual lock then works);
minimum changed between step-4 batches; a top-up records the latest checked minimum; a request without a recorded
minimum gets no floor; the pending pool records the minimum only for fixed-term requests and deletes it with the request
(storage slot read); pro-rata dilution; manual lock of an exact-minimum position; the manual boundary under
`previewMint`. The legacy test copy of the previous FixedTermDeposit gains a seven-argument adapter so the mid-lock
upgrade tests run behind the new pending pool.

## L-FEE1 — no locking call for a zero ecosystem fee

**Behaviour.** `FeeManager` calls `KSULocking.emitFees` only when the ecosystem fee amount is not 0 (and fees can be
distributed). With fee sharing off (rate 0, the state on every deployment), fee emission and the clearing's fee payment
no longer depend on KSULocking's emitter flag or on that call succeeding. `activateMaturedFeeShares` still runs first.
The Lite fee manager never calls KSULocking: no change.

**Off-chain note.** `KSULocking.FeesEmitted(feeManager, 0)` is no longer emitted for a zero fee. Indexers that store
`FeesEmitted` entities (the subgraph) stop seeing zero-amount entries; totals are unchanged, as those entries added 0.

**Tests** (`FeeManagerTest`): rate 0 with the emitter flag off emits with no call to KSULocking; rate 0 with
`KSULocking.emitFees` reverting emits; rate non-zero with the flag off still reverts (unchanged); a real clearing with
rate 0 pays its fees with the flag off and with `emitFees` reverting. KSULocking's pause is the global controller pause,
which also stops the FeeManager, so "locking paused alone" is not a reachable state; the reverting mock covers it.

## Guard gates

- **L-G6 (next clearing epoch == current): not added.** A late clearing (target epoch before the current one) applies
  interest and releases fixed-term locks, then goes straight to the end, skipping the priority and acceptance steps
  (`ClearingCoordinator.doClearing`, the past-clearing-time branches). It reads no loyalty level and accepts no request,
  so a pool behind is not unsafe for the batch; only the pool's clearing manager moves the next clearing epoch, so an
  outsider cannot trip it either. A pool may be behind by design, and such a gate would then block the batch. The
  guard's pool check carries a comment saying so, and `test_pools_clearingBacklogPasses` pins it.
- **L-G4 and L-G3: the real cash invariant.** The earlier free-cash gate read a saturating view and could not fire. It
  is replaced by:
  - per lending pool: `userOwedAmount ≤ totalSupply` (`OwedAboveSupply`) and
    `balance ≥ totalSupply − userOwedAmount + totalClaimableAssets()` (`LendingPoolCashShort`);
  - per pending pool: `balance ≥ totalClaimableAssets() + totalPendingDepositAmount()` (`PendingPoolCashShort`).

  A donation above the books passes. The guard stays stateless (views only) and every part of the split runs the same
  `checkAfter`. Errors `FreeCashUnavailable` and `HeldClaimsAboveBalance` are removed (they existed only in this batch's
  new guard).

**Tests** (`UpgradeBatchGuardTest`, 51): owed above supply, lending pool short, a donation above passes, pending pool
held plus pending deposits (each side), clearing backlog passes.

## Rollout builder

- **MultiSendCallOnly pinned.** The Safe DELEGATECALLs MultiSendCallOnly, so the builder and the rehearsals require its
  runtime code hash (Safe 1.3.0 and 1.4.1, `MULTISEND_CALL_ONLY_CODEHASH` in `upgradeBatchLib.ts`) for every candidate,
  the `ROLLOUT_MULTISEND_CALL_ONLY` override included, on any network but a local development node.
- **L-SR1 (share-return backing).** The lender's shares in open withdrawal requests sit in the pending pool but are
  still the lender's. The one-off share-return implementation now counts them with the balance and the live locks
  (`FixedTermDepositShareReturn`, via the pending pool's withdrawal NFTs in that tranche), and so does the builder's
  backing check (`pendingWithdrawalShares` in `chainState.ts`), which lists them in its facts. Tests: a wrong lender
  whose own shares are all in a withdrawal request is refused; the right lender with an open request passes.
- **L-G5 (lock counts and gas).** The builder lists, per pool, the live fixed-term locks the batch reads and the
  configurations open to every lender (`fixedTermLockLoad`), and says whether locks can still be added before execution
  (not while the system is paused). The rehearsals refuse a batch transaction whose gas (the larger of used and
  estimated) exceeds 80% of min(per-transaction cap, block gas limit) (`gasRefusal`, `GAS_REFUSAL_PERCENT`), print the
  threshold, and write `gas.json`. Fork numbers: see the private notes; the full upgrade rehearsal needs the
  share-return inputs.

## Remaining review leads

| Lead | Verdict |
|---|---|
| L-FEE2 (token switch keeps old fee-recipient flags) | agree; document for the token launch: before the ecosystem rate leaves 0, run `syncUserFees` on every user enabled but not active. No value moves while the rate is 0 |
| L-FEE3 (matured shares active at once on enable) | agree; document for the token launch; no value while the rate is 0 |
| L-G1 (the guard cannot prove the pool list complete) | agree; document: the builder takes the list from the factory's pool-creation events and states the count in the Safe description |
| L-G2 (guard inputs come from calldata) | agree; document: the builder takes them from the address book and the signers check the summary |
| L-TS1 (junior rKSU right checked at request time only) | agree; fixed in the builder: it reads the rule and refuses while it is on (remedy: force-cancel those requests or switch the rule off) |
| L-TS2 (`userLock` still returns the legacy rKSU amount) | agree; document for the SDK, UI and subgraph: not live rKSU |
| L-RW1 (epoch reward cap filled in user-list order) | agree; deferred to the token launch (owner): decide pro-rata or carry-over before any cap is set; caps are 0 |
| L-PO1 (strict refund on cancel paths) | accept: no loss |

## Owner decisions

- L-FT1: keep the dust floor on pro-rata acceptance, as built.
- The gas refusal margin stays at 80% of the limit.
- L-RW1: deferred to the token launch.

## Fuzz properties GL-27 and GL-28 (re-expressed)

The final-code campaigns flagged GL-27 and GL-28; both were defects of the properties, not of the contracts. They now
measure at the emission, as GL-37 does, and are marked HOLD:

- **GL-27** (no fee to a dust-sized set): the harness token records, at the moment a fee reaches KSULocking inside
  `emitFees` (after the activation and the eligibility check, on the divisor the emission credits), whether fewer than
  1 rKSU of fee shares were active. The old ghost read the stake before the calling handler, which a clearing that
  enables fees before it emits makes stale.
- **GL-28** (no just-in-time capture): a lender credited by an emission has held rKSU since at least
  `FEE_WARMUP_PERIOD` before it. The old ghost compared the lock time with the start of the cleared epoch, which flags a
  lock that matured before a late clearing ran. Design note: a late clearing can pay an older epoch's fee to a lock
  that matured before the clearing ran; the contract keys on the emission time by design.

The campaign's replays are regression tests in `test/fizz/FoundryTester.sol`
(`test_regression_final_medusa_GL27_*`, `test_regression_final_medusa_GL28_*`, `test_regression_final_echidna_GL28_*`):
each checks that a fee was really emitted and that GL-27, GL-28 and GL-37 hold. GL-33 (a pending loss mint blocks
clearing step 1 until anyone mints) stays known behaviour, pinned by `test_repro_GL33_pendingLossMintBlocksClearing`.

## Rehearsal and checks

Run 2026-11-21 on this branch.

- Price-fix rehearsal (`rehearsePriceFix.ts`) on an anvil fork of Base at block 60212931 (epoch 128, snapshot already
  2e18): the builder wrote two calls in one MultiSend (Safe 1.3.0, nonce 25, operation 1); the Safe executed it with
  gas used 163,289 (estimate 165,314; refusal threshold 13,421,772); the execution epoch's snapshot is the pinned price;
  `PriceFixForkTest` 7 of 7.
- The full upgrade-batch rehearsal was not run: it needs the share-return inputs and the owner's implementation set.
- `forge test`: 52 suites, 666 passed, 0 failed, 4 skipped (the fork suites without `FORK=1`).
- `FOUNDRY_PROFILE=fuzz forge test --match-contract FoundryTester`: 31 passed (29 + 2), no property changed.
- `npm run test:scripts`: 71 passing.
- After the review round (GL-27/GL-28, MultiSend pinning, acknowledged snapshot): see the next list.
- `node scripts/storage/checkStorageLayout.js`: every contract ok (PendingPool: 15 baseline kept, 3 appended);
  `checkIdenticalLayout.js`: ok; their unit tests: 14 of 14.
- `forge fmt` and `prettier` on the touched files.
- `forge build --sizes`: PendingPool 23,505 B runtime (margin 1,071 B, +117 B in this stage); every other production
  contract has more than 3,900 B of margin. Over the limit: test harnesses only.

After the review round (2026-11-21):

- `forge test`: 52 suites, 669 passed, 0 failed, 4 skipped.
- `FOUNDRY_PROFILE=fuzz forge test --match-contract FoundryTester`: 34 passed (32 + 2): the 31 before plus the three
  GL-27/GL-28 regressions; GL-27 and GL-28 re-expressed (above), no other property changed.
- `npm run test:scripts`: 77 passing.
- Storage checks unchanged: all 16 ok, identical layout ok, unit tests 14 of 14.
- Price-fix rehearsal again on a Base fork (block 60242153): MultiSendCallOnly code hash checked, same safeTxHash, gas
  163,289, snapshot pinned, `PriceFixForkTest` 7 of 7.
