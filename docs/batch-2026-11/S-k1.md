# Batch 2026-11, stage K1: active-tranche accounting (F4, F5, F6)

Branch `batch/s-k1`, from `batch/2026-11` (`release-candidate` 18bc1c4 + fuzz suite), with
`fix/user-active-tranche-count-underflow` merged in. Contracts touched: `UserManager` (and so
`UserManagerLite`), `LendingPoolTranche`, `IUserManager`, `ILendingPoolTranche`. Scripts touched:
`deploy_1.ts`, `_utils/deployFactory.ts`, `recovery/k1/*`, new `storage/*`.

## F4: a zero-share redeem evicts another lender from the tranche users array

**Defect.** `removeUserActiveShares(user, 0)` for a user holding nothing re-ran the leave path and
swap-and-popped `_trancheUsers[_userArrayIndex[user]]` (index 0 for a non-member), so whoever sat at
index 0 left the list and received no loss tokens afterwards; `forceImmediateWithdrawal` passes zero
through unchecked.

**Fix.** A zero-share removal is a no-op. Every path decides membership with one check,
`_isTrancheUser` (the slot at the user's recorded index holds the user): a leaving user who is not
listed emits `TrancheUserNotInArray` and evicts nobody; a deposit never pushes a listed user twice; a
deposit or partial removal re-lists a holder who is missing (`TrancheUserRestored`). The array can
therefore only ever lose a user whose `userActiveShares` reached zero. `forceImmediateWithdrawal` itself
is unchanged (a zero-share call is now harmless; rejecting it would add a revert path to batch tooling
for no gain).

**Storage / ABI.** Tranche layout unchanged. New views `isTrancheUser(address)`,
`trancheUserCount()`; new permissionless `syncTrancheUser(address)` (blocked while a loss mint is
pending); events `TrancheUserNotInArray`, `TrancheUserRestored`, `TrancheUserRemoved`.

**Tests.** `UserActiveTrancheCountTest`: `test_zeroShareForcedWithdrawal_*` (3, incl. a non-holder with
another lender at index 0), `test_partialForcedWithdrawals_holderStaysListed`,
`testFuzz_forcedWithdrawals_listAndCountsFollowShares` (random deposits and zero/partial/full forced
withdrawals; list == holders, counts == tranches held), `test_exitWhileNotListed_doesNotEvictOthers`,
`test_depositWhileNotListed_relistsOnce`, `test_depositWhileListedWithZeroShares_noDoublePush`,
`test_syncTrancheUser_*`, `test_lossReceipts_afterRepair_eachHolderOnce`. Fuzz suite regressions:
`test_regression_GL02_GL03_zeroShareForcedWithdrawal`, `test_regression_GL17_fullExitAfterZeroShareForcedWithdrawal`,
`test_regression_GL20_zeroShareForcedWithdrawalKeepsLossTokens`.

## F5: a stored count below the real one reverts the lender's last exit and the whole clearing

**Defect.** `UserManager._userActiveTrancheCount[user]--` underflowed (Panic 0x11) when the count was
already below the number of tranches the user held, which reverted `doClearing` for the pool.

**Fix.** The bare counter is retired in place. `UserManager` keeps a per-(user, tranche) flag plus a
count maintained beside it; one private setter (`_setUserActiveInTranche`) owns both and the KSU fee
toggles. Add and remove are idempotent per pair, so double counting is impossible. A removal for a pair
that is not recorded emits `RemovalForInactiveTranche` and returns: it never reverts a clearing.
Self-heal: deposit and partial removal re-assert the record, so a missed flag heals on the user's next
interaction. Permissionless repairs only move state towards on-chain truth:
`syncUserActiveTranche(user, pool, tranche)` (reads `userActiveShares`),
`LendingPoolTranche.syncTrancheUser(user)` (fixes the array and the record through the tranche-side
`syncUserActiveTrancheFromTranche`, no call back into the tranche), and `syncUserFees(user)` (aligns KSU
fee eligibility with the count; repairs users the retired counter left fee-enabled after leaving).

**Upgrade / backfill.** The new records start empty, so the upgrade must backfill them in the same call.
`migrateActiveTranches(ActiveTrancheMigrationPool[])` does that and proves completeness on-chain: for
each pool it requires every tranche in on-chain order; for each tranche it requires the entries strictly
ascending (no duplicates), each either a holder (shares) or a user the users array lists without shares,
syncs each entry through the tranche (a holder is recorded and re-listed, a listed user without shares
is removed), then requires Σ`userActiveShares` == `totalSupply` and `trancheUserCount` == number of
holders. An entry with no shares that is not listed reverts. Any drift between snapshot and execution
reverts the upgrade itself. Batch order: tranche beacon `upgradeTo`, then
`ProxyAdmin.upgradeAndCall(UserManager, impl, migrateActiveTranches(...))`, then `syncUserFees` for stale
fee recipients (Base).

**Storage / ABI.** Slot 7 kept as `__deprecatedUserActiveTrancheCount` with
`@custom:oz-renamed-from _userActiveTrancheCount`; appended slot 8 `_isUserActiveInTranche`, slot 9
`_activeTrancheCount`. Added: `userActiveTrancheCount`, `isUserActiveInTranche`,
`syncUserActiveTranche`, `syncUserActiveTrancheFromTranche`, `syncUserFees`, `migrateActiveTranches`;
events `UserActiveTrancheUpdated`, `RemovalForInactiveTranche`, `ActiveTranchesMigrated`; errors
`CallerNotProxyAdmin`, `ActiveTrancheMigrationIncomplete`, `ActiveTrancheMigrationHolderWithoutShares`;
structs `ActiveTrancheHolders`, `ActiveTrancheMigrationPool`. `add/removeUserActiveTranche` keep their
signatures.

**Tests.** `UserActiveTrancheCountTest`: `test_acceptWithdrawal_unrecordedPosition_emitsAndDoesNotRevert`,
`test_addUserActiveTranche_isIdempotentPerTranche`, `test_syncUserActiveTranche_*`,
`test_deposit_healsMissingRecord`, `test_partialRemoval_healsMissingListingAndRecord`,
`test_syncUserFees_*`, `test_migrateActiveTranches_*` (backfill + re-list + fees; empty pools; missing
holder; duplicate and unsorted holders; unlisted entry without shares; listed entry without shares
removed and the migration succeeds; listed entry without shares omitted; such an entry standing in for a
missing holder; tranche list mismatch; unknown pool; pending loss mint; each failure leaves the old implementation in place).
Fuzz suite: `test_regression_K1_unrecordedPairDoesNotBlockClearing`; new handlers
`um_syncUserActiveTranche`, `um_syncUserFees`, `tranche_syncTrancheUser`. Fork replay
(`FORK=1`, skipped offline): `ActiveTrancheMigrationForkTest` upgrades through the migration from the
snapshot the builder writes (`K1_SNAPSHOT`, default `scripts/recovery/k1/out/base-active-tranches.json`)
and proves it accepts the live holder snapshot. Its earlier clearing replays were retired: they installed
only the tranche and UserManager code, which is not what ships. Clearing after the real batch on live
state is covered by `PostRolloutSmokeForkTest` and `RolloutForkInvariantsTest`.

## F6: `reinitialize` had no access check; fresh deployments sat uninitialized

**Defect.** `UserManager.reinitialize(address[],uint256[])` (`reinitializer(2)`) let any account set any
user's count on a proxy still at version 1, and `deploy_1.ts` deployed every proxy uninitialized and
initialized it in a later transaction.

**Fix.** `reinitialize` is removed (the live proxies are at version 2, so it was dead code there). The
only new entry point, `migrateActiveTranches`, is `reinitializer(3)` and `onlyProxyAdmin`
(`msg.sender == ERC1967Utils.getAdmin()`): a transparent proxy forwards nothing from its admin except
`upgradeToAndCall`, so it runs only inside `ProxyAdmin.upgradeAndCall`, once. The implementation contract
cannot be initialized (`_disableInitializers`). `deploy_1.ts` now deploys `UserManager` after
`LendingPoolManager` and runs `initialize(lendingPoolManager)` in the proxy constructor
(`deployTransparentProxy(..., initializerArgs)`), then asserts version 1 and the stored
`LendingPoolManager`. Other proxies in `deploy_1.ts` keep their two-step initialization (outside this
stage; see open questions).

**ABI.** Removed `reinitialize(address[],uint256[])` (never read off-chain).

**Tests.** `test_reinitialize_removed`, `test_initialize_onlyOnce`,
`test_migrateActiveTranches_notCallableDirectly` (random caller, ProxyAdmin owner, and the ProxyAdmin
itself via the proxy), `test_migrateActiveTranches_implementationNotCallable`,
`test_migrateActiveTranches_onlyOnce`. Fuzz suite: `test_regression_GL16_noOpenReinitializer`; the
`um_reinitialize` handler now tries both entry points from an actor and GL-03 fails if either succeeds.
`deploy_1.ts` was run end to end on the in-process hardhat network (Lite mode): the assertion passed.

## K-1 review round 2 (`ops/plans/kasu-clearing-underflow-k1.md` §12)

| # | Item | Done |
|---|---|---|
| 1 | Builder: contract type per chain, constructor addresses | `expectedUserManagerContract`, `matchesArtifact` (runtime code vs compiled artifact, immutables and metadata masked), `checkImmutables` (each immutable == deployment address, and embedded in the live implementation) |
| 2 | Execution-time completeness | in-contract: `migrateActiveTranches` reverts the upgrade on any drift; builder pre-checks the same conditions (`checkTranche`) |
| 3 | Self-heal on deposit and removal | Solidity, see F5 |
| 4 | Duplicates, pool list | contract: sorted entries + count check; builder: pools enumerated from `PoolCreated`, holders from each tranche's `Deposit` owners plus its users array read from storage (`classifyTranche`), array checked for duplicates and entries outside the input (`checkTranche`). No dedupe path: a duplicate makes the migration revert |
| 5 | Stale KSU fee recipients | `syncUserFees`; builder replays `FeesEnabledForUser`/`FeesDisabledForUser`, appends `syncUserFees` for enabled users holding nothing and prints their count and rKSU share. Not run (offline) |
| 6 | OZ upgrade validation | `@custom:oz-renamed-from`; `scripts/storage/checkStorageLayout.js` (forge layouts vs `test/storage-layout/18bc1c4`) and `scripts/storage/validateUpgradeAgainstManifest.js` (upgrades-core, default options, every manifest layout): all pass; both fail when the annotation is removed |
| 7 | Pending loss mint, fork simulation | builder fails on `isPendingLossMint`, and simulates the whole batch from the Safe on `SIMULATION_RPC_URL` with post-state checks before writing |
| 8 | Gas | tranche-side `syncUserActiveTrancheFromTranche`; the migration calls the tranche once per holder |
| 9 | One flag owner, event name | `_setUserActiveInTranche`; `RemovalForInactiveTranche` with repair NatSpec. The §10 monitoring spec in the ops plan still names `UserActiveTrancheCountUnderflow` and the old batch shape |

## Commands

```bash
forge test                                                      # default profile
FOUNDRY_PROFILE=fuzz forge test --match-contract FoundryTester  # fuzz replay
node scripts/storage/checkStorageLayout.js                      # append-only vs 18bc1c4
npx hardhat compile && node scripts/storage/validateUpgradeAgainstManifest.js
node --test scripts/storage/checkStorageLayout.test.js
npx ts-node --transpile-only scripts/recovery/k1/repairBatchLib.test.ts
```

## Snapshot

The builder (`scripts/recovery/k1/buildActiveTrancheRepairBatch.ts`) generates the snapshot at the
current block and writes it, with the Safe batch, to `scripts/recovery/k1/out/` (gitignored). Both list
lender addresses and positions and are never committed. The unit tests use the synthetic
`scripts/recovery/k1/fixtures/synthetic-active-tranches.json`.

## Rollout rules

- Generate the snapshot, sign and execute between clearing windows (after Thursday's clearing, before
  the next Tuesday). Between the snapshot and execution: no clearing, no `forceImmediateWithdrawal` or
  `batchForceWithdrawals`, no loss report (a pending loss mint blocks `syncTrancheUser`). Any of these
  changes the holder set or the supply and reverts the migration.
- Never split the beacon upgrade from the UserManager upgrade: they go in one MultiSend, beacon first.
  UserManager first: `syncTrancheUser` does not exist on the old tranche and the migration reverts. Beacon
  alone: the new tranche calls `addUserActiveTranche` on every deposit and partial exit, which inflates
  the retired counter until the UserManager upgrade retires it.
- On a revert, nothing changes on-chain (the whole MultiSend reverts). Rebuild the batch from a fresh
  snapshot and re-sign; never retry the same batch.

## Decisions not in the brief

- The backfill moved from N separate Safe calls into `migrateActiveTranches` inside `upgradeAndCall`,
  because that is the only way to make the completeness check revert the upgrade itself rather than a
  later batch step, and it keeps the new state from ever being visible un-backfilled.
- Holders must be strictly ascending: without it, a duplicate holder can stand in for a missing one and
  still match the supply sum and the array count.
- A user the users array lists without shares (old `deposit` listed a first-time receiver whose mint
  rounded to zero shares) is removed by the migration when the input names it. It must be named: an
  unnamed one breaks the count, and a named user without shares who is not listed reverts, so neither can
  hide a missing holder. `syncTrancheUser` cannot clean such an entry beforehand: it does not exist on the
  old tranche, and on the new tranche it calls a function the old UserManager lacks.
