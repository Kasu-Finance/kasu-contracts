# Batch 2026-11, stage ROLLOUT: share return, batch guard, per-chain Safe batches

Branch `batch/s-rollout`, on top of the merged stages (K1, CLEARING, FEES, FIXEDTERM, KSU, LOYALTY, SMALL,
SCRIPTS). This stage changes no behaviour of the other stages' contracts. It adds:

- (A) a one-shot `FixedTermDeposit` implementation for Base that returns orphaned custody shares;
- (B) a stateless on-chain guard that the Safe batch calls first and last;
- (C) the TypeScript tooling that builds, checks and rehearses the batch for the three live deployments.

The design goal: a mistake makes the whole batch revert. It does not leave a half-applied upgrade, and it does
not depend on a person remembering a check.

## A. Share return (Base only)

**Defect.** One fixed-term tranche on Base holds tranche shares in `FixedTermDeposit` custody that no live
lock accounts for. Its custody balance is above Σ live lock shares, and no function can release the excess to
its beneficial owner.

**Fix.** `src/core/lendingPool/recovery/FixedTermDepositShareReturn.sol` is
`FixedTermDeposit` plus `ProxyAdminOnly`. It adds exactly one external function, `returnOrphanedShares()`, and no
storage. The lender, the tranche and the amount are constructor immutables (`SHARE_RETURN_LENDER`,
`SHARE_RETURN_TRANCHE`, `SHARE_RETURN_AMOUNT`). A zero lender or tranche reverts `ConfigurationAddressZero`; a
zero amount reverts `ShareReturnExceedsExcess(0, 0)`.

The function:

1. Is `onlyProxyAdmin`, so it can run only inside `ProxyAdmin.upgradeAndCall`. A transparent proxy never forwards
   its admin's calls, and the bare implementation has no admin.
2. Uses the inherited `verifyTranche` and `verifyClearingNotPending` modifiers. The lending pool is
   `tranche.asset()`.
3. Computes `excess = balance − Σ live lock shares of the tranche` through the contract's own views, and reverts
   `ShareReturnExceedsExcess(amount, excess)` unless `amount ≤ excess`.
4. Transfers exactly `amount` to the lender, then asserts `balance ≥ Σ live locks`
   (`ShareReturnCustodyShort`).
5. Calls `syncTrancheUser(lender)` on the tranche, which lists the lender and sets the UserManager record and
   count, and then requires `isTrancheUser(lender)` (`ShareReturnLenderNotListed`).
6. Requires `userActiveShares(lender) ≥ balanceOf(lender) + lender's locked shares` (`ShareReturnNotBacked`):
   the returned shares must be backed by the lender's own beneficial position.
7. Emits `OrphanedSharesReturned(lendingPool, tranche, lender, shares, excess)`.

The batch uses it as an adjacent pair:
`upgradeAndCall(FTD, temporary, returnOrphanedShares())`, then `upgradeAndCall(FTD, final, "")`. The temporary
code is never live outside one transaction. A second run reverts, because the excess is then 0.
`FixedTermDeposit` itself is unchanged; no view was added to it.

**Storage / ABI.** The proxy's layout is identical:
`node scripts/storage/checkIdenticalLayout.js` compares `forge inspect` output and reports 10 variables,
identical, nothing appended. `test_layout_identicalStateThroughTheTemporaryImplementation` reads every piece of
state through both implementations. The final `FixedTermDeposit` ABI is unchanged; only the temporary
implementation has the new function, event and errors.

**Tests** (`test/unit/core/FixedTermDepositShareReturnTest.sol`, 15):

- returns exactly the excess and registers the lender (event, list, flag, count);
- the lender can withdraw afterwards through a normal clearing;
- a smaller amount; live locks still end in full;
- more than the excess reverts the whole `upgradeAndCall`;
- a second run reverts; locked shares are never taken;
- a wrong lender (not backed) reverts;
- a pending clearing reverts; another tranche with no excess reverts;
- unusable by anyone else (users, the Kasu admin and the ProxyAdmin owner get `CallerNotProxyAdmin`; the
  implementation called directly reverts);
- zero constructor inputs; the pinned lock slot; layout identity.

## B. `UpgradeBatchGuard`

`src/core/upgrade/UpgradeBatchGuard.sol` is a plain contract: no proxy, no storage (checked by
`checkIdenticalLayout.js`), no funds, no roles. It is deployed once per chain. It has two views, and the batch
calls them as its first and last steps. Every gate reverts with its own error, which reverts the whole MultiSend.

`checkBefore(Deployment, bool expectPaused)` checks:

| Gate | Error |
|---|---|
| the pool list is non-empty, has no duplicates, and every entry is a registered pool | `EmptyPoolList`, `DuplicateLendingPool`, `NotALendingPool` |
| no pool is mid-clearing: the status of its next clearing epoch is `UNINITIALIZED` (a clearing that started and did not end blocks, even after the window) | `PoolMidClearing(pool, epoch, status)` |
| not clearing time | `ClearingTime(epoch)` |
| the pause state is the expected one (Base: paused; Lite: running) | `PauseStateUnexpected(paused)` |
| global performance fee ≤ `MAX_PERFORMANCE_FEE` | `PerformanceFeeAboveCap` |
| ecosystem fee rate (`SystemVariables.feeRates()`, the share routed to lockers) is 0 | `EcosystemFeeRateNotZero(rate)` |

The pending gate is not `isLendingPoolClearingPending`: a clearing that is overdue but has not started passes.
Nothing of it is in flight, so the upgrade cannot cut through it, and it later runs on the new code.

`checkAfter(Deployment, PostConditions)` repeats the pool and timing gates, then checks:

| Gate | Error |
|---|---|
| `lendingPoolRegistry()` is the manager and the manager's `kasuController()` points back | `RegistryNotSet`, `RegistryNotPointingBack` |
| global and per-pool, per-tranche performance fees ≤ cap | `PerformanceFeeAboveCap` |
| `KasuPoolExternalTVL.totalSupply()` = Σ over registered pools | `ExternalTVLMismatch` |
| UserManager migration complete: the post-conditions list the tranches in pool order; per tranche, the holder count equals the users array, holders are strictly ascending, each has shares, is listed and is recorded active, and Σ shares = `totalSupply` | `TrancheListMismatch`, `TrancheHolderCountMismatch`, `TrancheHoldersNotSorted`, `TrancheHolderNotRecorded`, `TrancheSharesMismatch` |
| fixed-term custody ≥ Σ live locks per tranche, and exactly equal where the builder asks | `FixedTermCustodyShort`, `FixedTermCustodyNotExact`, `UnknownCustodyTranche` |
| beacons point at exactly the new implementations | `BeaconImplementationMismatch` |
| probes: a static call per proxy whose exact answer (or exact revert data) only the new implementation gives; also `UserLoyaltyRewards.totalUnclaimedRewards() == 0` (stage REWARDS) | `ProbeFailed(index, target)` |
| pool roles that held before still hold | `LendingPoolRoleMissing` |
| Base: price equals the price read at the build block (the batch does not touch it) and lies within `[KSU_PRICE_MIN, KSU_PRICE_MAX]`; probe: the proxy still runs `KsuPriceManual` | `KsuPriceUnexpected`, `KsuPriceOutOfRange`, `ProbeFailed` |
| ecosystem fee rate is still 0 | `EcosystemFeeRateNotZero(rate)` |
| Base: if the current epoch's KSU price snapshot is taken (`priceUpdateEpoch() == currentEpochNumber()`), it is the expected price (S-final D-1) | `KsuEpochPriceUnexpected(epoch, snapshot, expected)` |
| every lending pool: `userOwedAmount ≤ totalSupply`, and its asset balance covers the free booked cash plus the claims it holds (`balance ≥ totalSupply − userOwedAmount + totalClaimableAssets()`) | `OwedAboveSupply(pool, owed, supply)`, `LendingPoolCashShort(pool, balance, freeBooked, held)` |
| every pending pool: its asset balance covers the claims it holds plus the pending deposits (`balance ≥ totalClaimableAssets() + totalPendingDepositAmount()`) | `PendingPoolCashShort(pendingPool, balance, held, pendingDeposits)` |
| Base: `KSULocking.canDistributeFees()` answers its own rule (`activeFeeShares ≥ MIN_FEE_LOCK_RKSU`), which is what FeeManager routes on; only the new KSULocking answers at all | `FeeRoutingInconsistent(canDistribute, active)` |
| pause state | `PauseStateUnexpected` |

**Decisions not in the brief.**

- *Initializer versions.* These live in the OZ v5 namespaced slot, and another contract cannot read that slot.
  The builder reads them off-chain before writing the batch (Controller 1, UserManager 2,
  KSULockBonus 0 or 1 on every chain, KSULocking 1). On-chain, the `reinitializer(n)` numbers already make each initializer run
  at most once.
- *Implementation slots of transparent proxies.* Another contract cannot read these either, so the guard checks
  them through the probes, and it checks the beacons exactly. The rehearsal reads every slot exactly.
- *External TVL.* This is a post-check only. Before the batch, an unregistered holder cannot be cleared: the
  clear function exists only on the new implementation.
- *Price contract fixed first.* The Base `KsuPrice` proxy is moved to `KsuPriceManual` by its own, earlier Safe
  batch (`S-pricefirst.md`). This batch does not touch it. The builder requires the proxy on `KsuPriceManual` as
  compiled here (controller immutable checked) at initializer version 1, the price in range, and no holder of
  `ROLE_KSU_PRICE_SETTER` (role logs since the controller's deployment, and `hasRole`). The guard re-checks the price
  and the contract at the end (`PRE_UPGRADED` in `upgradeBatchLib.ts`). Only a Kasu multisig reset can change the
  price; one between the build and the execution makes the post-check revert the batch, which is then rebuilt.
- *Epoch price snapshot.* Superseded by S-final D-1: the guard now refuses a batch whose execution epoch already has
  a snapshot at a price other than the expected one. A snapshot not yet taken passes (it will be taken from the fixed
  price contract).

**Tests.**

- `UpgradeBatchGuardTest` (51 after S-final): mocks, each gate passing and failing.
- `UpgradeBatchGuardIntegrationTest` (9): against the real contracts, covering a consistent deployment, a paused
  system, clearing time, a pool left at `STEP4_PENDING`, a missing holder, external TVL, the ecosystem fee rate,
  and the held-claims and fee-routing views.
- `LiteKSULockBonusUpgradeTest` (3): the Lite bonus step on the previous implementation, at version 0 and at
  version 1; only the new code answers the probe.

**Fee sharing to lockers stays off.** All three deployments run with `feeRates() = (0, 10000)` today. The guard
refuses to start or finish a batch with a non-zero ecosystem rate, and the builder refuses to write one. The
FeeManager ↔ KSULocking side is checked in two places: the guard calls `canDistributeFees()` on the new KSULocking,
and the builder checks that the new FeeManager's `_ksuLocking` immutable is the KSULocking proxy (the guard cannot
read immutables). FeeManager has no view that only its new code answers, so its implementation slot is checked by
the builder before signing and by the rehearsal after execution.

**What the cash gates prove in this batch.** S-final replaced the earlier free-cash gate (which read a saturating
view and could not fire) with the real cash invariant above, read from the pools' books and token balances. On a
consistent deployment the lending pool side holds with equality (no held claims exist before the batch) and every
pending pool on Base holds nothing; a donation above the books passes.

## C. Batch builders (`scripts/rollout/`)

The tooling extends the K-1 builder pattern. The K-1 chain reads moved to `scripts/recovery/k1/chainReads.ts`,
and the K-1 builder now uses them with no change in behaviour. `checkImmutables` gained exact-word comparisons
and a "not in the live implementation" list.

| File | Role |
|---|---|
| `upgradeBatchLib.ts` | Pure logic: targets per variant, constructor arguments, expected immutables, the canonical sequence, order rules, encoding, probes, validation, summary. |
| `chainState.ts` | Live reads: proxy admins, implementation slots, initializer versions, the old-token lock scan (information only), fixed-term custody, the Safe (version, owners, threshold, nonce, MultiSendCallOnly), the bonus allowance report. |
| `deployImplementations.ts` | Deploys the new implementations, the guard and (Base) the temporary implementation; writes `out/<network>-implementations.json`. The share amount is read live as the tranche's excess. |
| `buildUpgradeBatch.ts`, `buildBaseBatch.ts`, `buildXdcAuddBatch.ts`, `buildXdcUsdcBatch.ts` | The builder and its per-chain entry points. |
| `buildPreliminaries.ts` | Base preliminaries, kept outside the batch. |
| `rehearseUpgradeBatch.ts`, `test/fork/RolloutForkInvariants.t.sol` | The fork rehearsal. |

The builder reads live state through hardhat's network: the RPC URL comes from `BASE_RPC_URL` or `XDC_RPC_URL`
and is never printed. It never reads a `.env*` file and deploys nothing. It writes nothing unless every check
below passes.

1. The network matches the entry point, `chains.ts` gives the expected variant, and the chain id matches.
2. Every implementation has code, is not already live, and is the expected contract and variant as compiled
   here (bytecode with immutables and metadata masked).
3. Every immutable equals the address book: constructor-fixed addresses resolve through their roles, and must
   also be embedded in the live implementation. There are deliberate exceptions:
   - On Base, `UserLoyaltyRewards._ksuToken` is KASU.
   - `KsuPriceManual._controller` is new (checked by the price-fix batch, and again here on the live implementation).
   - The share-return values are exact words.
   - `MAX_REWARD_EPOCH_RATE` is an exact word.
4. The contracts the batch does not upgrade run the source compiled here. A mismatch is an error unless it is
   named in `ACK_UNCHANGED_MISMATCH`. Which contracts these are is not a judgement: see "Changed versus unchanged"
   below.
5. The Safe owns every ProxyAdmin and beacon the batch calls, and the initializer versions are the expected ones.
6. The holder snapshot is regenerated with the K-1 reads and checks (including no pending loss mint).
7. The global fee is at or below the cap, and the ecosystem fee rate is 0.
8. Fixed-term custody covers the locks in every tranche. Tranches with no excess, and the share-return tranche,
   are passed to the guard as exact.
9. The share return equals the live excess, and is backed now: the lender's active shares cover the shares it
   holds, the returned shares and its live locks (the condition `returnOrphanedShares` checks after the transfer).
10. Locks taken in the current epoch must be acknowledged exactly, in `ACK_CURRENT_EPOCH_LOCKS`.
11. Fixed-term tranches with a zero minimum deposit must be acknowledged, in `ACK_ZERO_MIN_TRANCHES`.
12. External TVL: every unit of supply is accounted for by a logged holder. Holders that are not registered
    pools get a `clearUnregisteredExternalTVL` call.
13. Every pool role ever granted (`LendingPoolRoleGranted` logs) that still holds now is passed to the guard to
    re-check. Revoked and renounced grants drop out at the live read.
14. On Base:
    - the system is paused;
    - KASU (the pinned CREATE3 address) has no code yet;
    - the price-fix batch ran: `KsuPrice` is `KsuPriceManual` at version 1, the price is within bounds, and no account
      holds the setter role;
    - KSULocking holds the old KSU (slot 50) and never ran the new code (`lastActivatedDay`, slot 64, is 0), which
      `migrateKsuToken` requires; open locks are not read (`S-lockswitch.md`);
    - fee recipients left over by the retired counter are listed for `syncUserFees`.
15. The order rules hold (`checkOrder`).
16. `checkBefore` passes in an `eth_call` against the live chain.
17. On every chain, the `KSULockBonus` proxy is at version 0 or 1. At version 1, the builder lists the proxy's
    `Initialized` logs and every ERC-20 `Approval` it granted, with the allowance still standing, in the summary.
    An allowance is the token's state: the upgrade cannot revoke it, so the owner sees it before signing.

The outputs are `out/<network>-upgrade-batch.safe.json` (Safe Transaction Builder), `.summary.txt` and
`.inputs.json`, all gitignored. `createdAt` is the build block's timestamp, so two runs at one block write the
same files.

**What the signers compare.** The summary prints, per Safe transaction, the safeTxHash for the nonce it will
use (the Safe's next nonce, or `SAFE_NONCE`), the keccak of the MultiSend payload, and the MultiSendCallOnly it
targets (picked by the Safe's `VERSION()` among the canonical deployments with code on the chain;
`ROLLOUT_MULTISEND_CALL_ONLY` overrides). The payload is encoded as the Transaction Builder encodes it, and the
hash derivation is unit-tested against an independent EIP-712 encoder. A different hash on a device means a
different transaction, nonce or MultiSend contract: do not sign.

Before building, check which MultiSendCallOnly the Safe UI uses for the Kasu Safe on each chain. For Safe 1.3.0
two canonical addresses exist (the default and the eip155 deployment); the builder takes the first with code, and if
the UI uses the other one, the hashes differ. Set `ROLLOUT_MULTISEND_CALL_ONLY` to the UI's address in that case.

**Facts for the owner (Base).** The summary lists, read at the build block:

- `UserLoyaltyRewards.totalUnclaimedRewards` before the batch: old-KSU credits, not carried over and never
  claimable after the switch (stage REWARDS, `S-rewards.md`). Information only; the post-check probe requires the
  claimable total to be exactly 0 right after the upgrade.
- The old-token balances of `UserLoyaltyRewards`, `KSULockBonus` and `KSULocking`. The batch returns none of it; the
  last one stays and pays out legacy locks, in the old token only, to their owners (`S-lockswitch.md`). The rest stays
  in those contracts.
- That rewards of the epochs cleared between the batch and the reward caps transaction are not paid later.
- The fixed-term locks taken in the current epoch, which are paid from the next epoch.
- That the share return is backed.

### Changed versus unchanged

Every contract in a deployment's address book is either upgraded by the batch or left on its code, and the rule is
mechanical: a contract is upgraded exactly when its compiled runtime code (metadata stripped, same compiler
settings) differs from 18bc1c4. `test/bytecode-baseline/18bc1c4.json` holds the 18bc1c4 hashes (generated by
`scripts/rollout/bytecodeBaseline.ts` from an export of that commit), and a unit test fails if a changed contract is
not an upgrade target of its chain, if an unchanged one is upgraded or missing from the unchanged list, or if a
non-upgradeable contract (`KasuKycSigner`) changed. As merged:

| Contract | Base (full) | XDC AUDD, XDC USDC (Lite) |
|---|---|---|
| LendingPoolManager, KasuController, KasuPoolExternalTVL, SystemVariables, LendingPool, PendingPool, LendingPoolTranche, UserManager, UserLoyaltyRewards, FixedTermDeposit, KSULockBonus | changed: upgraded | changed: upgraded (Lite UserManager and rewards) |
| KSULocking | changed: upgraded (`migrateKsuToken`) | `KSULockingLite` changed (it gained `canDistributeFees`, `activateMaturedFeeShares`, `rKSUBalanceAt`): plain upgrade |
| FeeManager | changed: upgraded, with KSULocking | `ProtocolFeeManagerLite` unchanged: stays |
| KsuPrice | `KsuPriceManual`, new: upgraded **before** this batch by the price-fix batch (`S-pricefirst.md`); checked here | `KsuPriceLite` unchanged: stays |
| ClearingCoordinator, AcceptedRequestsCalculation, LendingPoolFactory, KasuAllowList, Swapper | unchanged: stay | unchanged: stay |
| KSU (old token, Base only) | unchanged: stays | — |
| KasuKycSigner (not a proxy) | unchanged | unchanged |

FeeManager is a transparent proxy on every chain, so its upgrade changes no address: the pools and the beacons keep
pointing at the same FeeManager proxy, and nothing has to be repointed.

**Rule from the regression-fix stage (`S-refix.md`): KSULocking before or with FeeManager and UserManager.** The new
FeeManager calls `activateMaturedFeeShares` and `canDistributeFees`, which only the new KSULocking has; with the new
KSULocking and the old FeeManager, one fresh lock makes every fee emission revert for seven days (every clearing's
`payOwedFees` and every `repayOwedFunds`). The new UserManager's loyalty step reads `rKSUBalanceAt`. In the single
batch all three land in one atomic transaction, FeeManager directly after KSULocking. In the split (below), KSULocking
and FeeManager are in the same atomic part, and the system stays paused from part 1 (which upgrades UserManager) until
part 2 has upgraded both; fee emission is `whenNotPaused` on both contracts, and each part's guard refuses the
clearing window.

### Canonical sequence

All steps run in one Safe transaction from the Kasu multisig.

| # | Call | Chains |
|---|---|---|
| 1 | `guard.checkBefore` | all |
| 2 | `LendingPoolManager` upgrade | all |
| 3 | `KasuController` `upgradeAndCall(initializeLendingPoolRegistry(LPM))` | all |
| 4 | `KasuPoolExternalTVL` upgrade | all |
| 5 | `SystemVariables` upgrade | all |
| 6 | Beacons: `LendingPool`, then `PendingPool`, then `LendingPoolTranche` | all |
| 7 | `UserManager` `upgradeAndCall(migrateActiveTranches(snapshot))` | all |
| 8 | `UserLoyaltyRewards` upgrade (directly after 7) | all |
| 9 | `syncUserFees(u)` for each stale fee recipient | Base |
| 10 | removed by stage LOCKSWITCH: no per-lock call; the token switch makes every open lock a legacy lock (`S-lockswitch.md`); `checkOrder` rejects `oldTokenLock` | — |
| 11–12 | moved out: the price-fix batch upgrades `KsuPrice` before this batch; no setter role is granted (`S-pricefirst.md`) | — |
| 13 | `KSULockBonus` `upgradeAndCall(initialize(KSULocking, KASU))` | Base |
| 14 | `KSULocking` `upgradeAndCall(migrateKsuToken(KASU))`; never a plain upgrade on Base (the switch would then be refused for ever) | Base |
| 14a | `FeeManager` upgrade (no initializer) | Base |
| 15 | `setKSULockBonus(bonus)` | Base |
| 16 | `FixedTermDeposit`: temporary + `returnOrphanedShares()`, then final | Base |
| 16 | `FixedTermDeposit` upgrade | Lite |
| 17 | `KSULockBonus` upgrade, no initializer call (stays uninitialized; probe `ksuLocking() == 0`) | Lite |
| 17a | `KSULocking` upgrade to the new `KSULockingLite` (probe `canDistributeFees() == false`) | Lite |
| 18 | `clearUnregisteredExternalTVL(p)` for each unregistered holder (if any) | Lite |
| 19 | `guard.checkAfter`: still paused (Base); running (Lite) | all, no Base external TVL clear |
| 20 | `unpause` | Base, no external TVL clear |
| 19 | `unpause`, then `clearUnregisteredExternalTVL`, then `guard.checkAfter` (unpaused) | Base with a clear |

On Lite, `KsuPrice` and `FeeManager` run Lite contracts that did not change and are bytecode-checked, not
upgraded; `KSULocking` runs `KSULockingLite`, which changed and is upgraded plainly (no initializer, no state). `KSULockBonus` runs the full contract on every chain; Lite has no token to give it, so it is moved
to the new code, whose initializer only the proxy admin can call, and is left uninitialized.

`checkOrder` encodes each stage note's rule and is unit-tested against every reordering. The rules:

- LPM before Controller: the registry self-check calls the new manager.
- Controller before external TVL: pool roles count only once the registry is set.
- SystemVariables before the LendingPool beacon.
- Tranche beacon before the UserManager migration.
- UserManager and UserLoyaltyRewards adjacent.
- No per-lock old-token withdrawal at all (`oldTokenLock` is rejected; `S-lockswitch.md`).
- Base KSULocking is upgraded once, by `upgradeAndCall` with `migrateKsuToken(token ≠ 0)` calldata, never plainly.
- Bonus before locking.
- KSULocking before FeeManager, and FeeManager before the unpause.
- The share-return pair adjacent, and after the UserManager and tranche upgrades.
- Unpause after every upgrade.

### Split Base batch (only if one transaction does not fit)

`ROLLOUT_SPLIT=1` builds the Base batch as two Safe transactions, `…part1.safe.json` and `…part2.safe.json`,
with consecutive nonces. Use it only if the rehearsal shows that the single transaction exceeds the chain's
per-transaction gas cap. The system stays paused from the first to the end of the second.

- **Part 1, the money paths (atomic):** `checkBefore` (paused) → steps 2 to 9 → the share-return pair (16) →
  `checkAfter` with every core gate and the price, still paused, without the KASU probes.
- **Part 2, the KASU wiring and fee routing (atomic):** `checkBefore` (paused) → steps 13 to 15 (with 14a) →
  `checkAfter` with every gate of the single batch, still paused → `unpause`. Part 1's post-check leaves out the
  KASU and fee-routing gates (their contracts are not upgraded yet).

What must stay atomic: the UserManager migration with the rewards upgrade, and the share-return pair (part 1);
the bonus with the locking upgrade and `setKSULockBonus`, and
KSULocking with FeeManager (part 2). The split is refused when an external TVL clear is needed, because the clear needs the
system running: build the single batch then. `checkSplit` requires that the two parts concatenated obey every
order rule of the single batch, that part 1 touches no KASU wiring and does not unpause, and that part 2 holds
only the KASU wiring.

Between the parts, the new UserManager runs against the old KSULocking. Everything that would reach the new-only
`rKSUBalanceAt` (the `userLoyaltyLevel` view; `batchCalculateUserLoyaltyLevels`, which needs clearing time) reverts and
writes nothing. Part 2's `checkBefore` refuses the clearing window: if part 2 is not executed before the window
starts, the system simply stays paused until the window ends, and part 2 runs then.

### Base preliminaries (not in the batch)

These run with `PRELIMINARY=<step> npx hardhat --network base run scripts/rollout/buildPreliminaries.ts`, in
this order:

1. `force-cancel`: the Pool Manager Safe's `forceCancelWithdrawalRequest`. The input is
   `FORCE_CANCEL=pool:wNftId[,…]`, and the step checks the role and that the request exists. The call is
   `whenNotPaused`, so it goes before the pause.
2. `pause`: the Kasu Safe's `KasuController.pause()`. Use `PRELIMINARY=pause`.
3. `lock-scan` (informational, no transaction; not needed for safety since `S-lockswitch.md`): lists the open locks
   on the old token (`UserLocked` events, then `userLock`), for the owner to see and announce. It is not an input and
   the builder does not scan: the switch makes every open lock a legacy lock, paid out only in the old token.

Then build the batch from the paused state, outside the clearing window.

Optional, any time before the batch: `stop-rewards`, the Kasu Safe's
`UserLoyaltyRewards.setDoEmitRewards(false)` (`PRELIMINARY=stop-rewards`). It stops new loyalty credits on the live
code. It is not needed for safety: the new code never pays a credit made before the batch. Re-enabling takes
`setDoEmitRewards(true)` from the Kasu Safe, and after the batch the clearing path also needs non-zero epoch reward
caps (`setEpochRewardCaps`). See `S-rewards.md`.

### Not in the batch

- **Reward caps (`setEpochRewardCaps`).** Following the brief, the caps stay at 0 until the epoch price
  snapshot is confirmed to come from the new price contract, so the UserManager path credits nothing until
  then. The summary says so.
- **Performance fee changes.** None are made.

### Conflicts between notes

1. **Reward caps.** LOYALTY (upgrade notes) says to set them in the same batch; the brief says not to. I
   followed the brief.
2. **KSULockBonus before KSULocking.** The brief lists locking first. The KSU note requires bonus first,
   because the new locking calls `sendBonus`, which only the new bonus has. I followed the KSU note.
3. **Timing.** FIXEDTERM says to execute in the clearing window after the epoch's clearings ended. LOYALTY says
   outside the clearing window, which the guard enforces (`!isClearingTime`). I followed LOYALTY. The FIXEDTERM
   pre-signing check is kept as a gate: locks taken in the current epoch must be acknowledged one by one, and
   they are paid from the next epoch.
4. **Unpause vs. post-checks.** The brief puts post-checks before the unpause; the KSU note says other calls
   that need the system unpaused go after the unpause. The batch follows the brief unless an external TVL clear
   is needed (it is `whenNotPaused`); in that case the post-check runs last, on the unpaused system.

### Rehearsal

```
ROLLOUT_FORK_SOURCE_URL=… [ROLLOUT_IMPLEMENTATIONS=…] npx ts-node scripts/rollout/rehearseUpgradeBatch.ts <base|xdc|xdc-usdc>
```

On Base, it also needs `SHARE_RETURN_LENDER`, `SHARE_RETURN_TRANCHE`, and optionally `FORCE_CANCEL`. If the fork's
`KsuPrice` still runs the pre-fix contract, the rehearsal applies the price-fix batch first (`rehearsePriceFix.ts`), as
the real order requires.

The rehearsal:

1. Starts a silent anvil fork.
2. Runs the preliminaries through the real Safes, the same way as step 5 (owners approve on the fork).
3. Deploys the implementations on the fork, or copies the real set.
4. Runs the builder.
5. Executes each Safe Transaction Builder file (one, or two when split), in order, through the real Kasu Safe:
   - the MultiSend payload encoded as the Transaction Builder encodes it, wrapped in `multiSend(bytes)`;
   - `getTransactionHash` must equal the builder's derivation and the summary's safeTxHash;
   - `threshold` owners call `approveHash` (impersonated), giving v = 1 signatures sorted by owner;
   - `execTransaction` DELEGATECALL to MultiSendCallOnly, which must emit `ExecutionSuccess`;
   - the estimate and the gas used must fit min(per-transaction cap 16,777,216, block gas limit);
     `ROLLOUT_TX_GAS_CAP` overrides the cap.

   If a file fails, the fork is reverted to before it and the same calls are replayed one by one from the
   impersonated Safe, only to name the failing call. The rehearsal then fails.
6. Runs `validateDeployment.ts` with `STATE_ONLY=true`, on a read-only copy of the book with the KASU entry
   (`ADDRESS_BOOK`; the `KSU` role now resolves to `KASU` when the book has it).
7. Runs `RolloutForkInvariantsTest` with `FORK=1`:
   - after the batch, strictly: GL-01/02/03 (holders), GL-08 (custody), every implementation slot and beacon,
     the end state (unpaused; on Base, KASU wiring, no rKSU, the build-time price);
   - GL-04 to GL-07 (pool and pending-pool accounting) must hold after the batch wherever they held at the
     pre-batch block.

**Not verified here (no network in this stage).** None of the following has run yet:

- the builders, the preliminaries and the upgrade-batch rehearsal against live state or a fork (only the price-fix
  path of `deployImplementations.ts` and its rehearsal have run on a fork, `S-pricefirst.md`);
- `RolloutForkInvariantsTest`, which compiles and skips without `FORK=1`.

These are the specific assumptions they rest on:

- **Live state.**
  - The live proxies' initializer versions.
  - Whether the unchanged contracts' live code matches today's compile; the XDC notes report compiler-setting
    drift, so an `ACK_UNCHANGED_MISMATCH` decision may be needed.
  - The actual sets of stale fee recipients, unregistered external TVL and current-epoch
    locks.
  - The live excess.
- **Batch size.**
  - The batch's real gas against the per-transaction cap on each chain (the rehearsal measures it).
  - Whether the Safe UI accepts a MultiSend of this size.
- **Execution.**
  - The rehearsal's owners approve on-chain (`approveHash`) instead of signing off-chain; the hash they approve
    is the one the devices show.
  - The canonical MultiSendCallOnly addresses having code on each chain (checked live; overridable).
- **Tools.** anvil serving historical state of its own fork blocks for the pre-batch comparison.

### Tests and checks

- `test/scripts/upgradeBatch.test.ts` (33, offline, in `npm run test:scripts`):
  - every called function and probe exists with that signature in the compiled ABIs;
  - the mirrored constants equal the source;
  - the exact sequences for Base and Lite, plus every order rule;
  - decoding of each call;
  - guard arguments and probes;
  - validation failures;
  - constructor arguments and expected immutables;
  - scans and preliminaries;
  - the split: part membership, its order rules, its refusals and its post-conditions;
  - the MultiSend packing, the safeTxHash against `TypedDataEncoder`, and the approved-hash signatures;
  - every deployed contract against the 18bc1c4 bytecode baseline, and the FeeManager and Lite KSULocking steps.
- `test/scripts/priceFixBatch.test.ts` (10): the price-fix batch and how this batch treats the already upgraded
  `KsuPrice` (`S-pricefirst.md`).
- `scripts/storage/checkIdenticalLayout.test.js` (4); `scripts/storage/checkStorageLayout.test.js` (10).
- `test/unit/core/UpgradeBatchGuardTest.sol`, `UpgradeBatchGuardIntegrationTest.sol`, `LiteKSULockBonusUpgradeTest.sol`.

### Storage baselines

`test/storage-layout/18bc1c4/` now also holds the layouts of KSULocking, KSULockingLite, PendingPool, FeeManager,
FixedTermDeposit, KSULockBonus, LendingPoolManager and UserLoyaltyRewardsLite, generated with `forge inspect` from an
unmodified export of 18bc1c4, so the append-only check covers every contract the batch upgrades. KSULocking: the 14
deployed variables keep their slots, the batch's 9 follow them (the regression-fix stage removed a never-deployed
variable, which moved only batch-only slots). The checker accepts one more case, unit-tested: a struct stored as a
mapping value may gain members after its last one (each value has its own hashed slot range); PendingPool's
per-epoch acceptance struct does exactly this. A struct held in place must stay identical.

### ABI and storage changes in this stage

- **Contracts.** New contracts only. `UpgradeBatchGuard.PostConditions` gained `underlyingAsset` and `ksuLocking`;
  the guard gained `EcosystemFeeRateNotZero`, `FeeRoutingInconsistent`, and (S-final) `KsuEpochPriceUnexpected`,
  `OwedAboveSupply`, `LendingPoolCashShort`, `PendingPoolCashShort`. `FixedTermDepositShareReturn` adds `returnOrphanedShares()`, three
  public immutable getters (`SHARE_RETURN_LENDER`, `SHARE_RETURN_TRANCHE`, `SHARE_RETURN_AMOUNT`; the batch's
  probe checks that the final implementation no longer answers the last one), an event and four errors, and lives only inside the pair. `UpgradeBatchGuard` is new. No
  existing contract's ABI or storage changes.
- **Scripts.**
  - `deploymentWiring.resolveRole('KSU')` prefers a `KASU` book entry.
  - `validateDeployment.ts` accepts `ADDRESS_BOOK`.
  - `chainReads.getLogsChunked` accepts a filter with no address (the bonus `Approval` scan).
  - `checkStorageLayout.js` accepts members appended to a struct that is a mapping value.
  - `foundry.toml` can read `scripts/rollout/out`.
