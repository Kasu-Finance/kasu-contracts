# Batch 2026-11, stage REWARDS: no loyalty credit carries over the token switch

Branch `batch/s-rewards` (from `batch/2026-11`). Contracts touched: `UserLoyaltyRewards` only. Scripts:
`scripts/rollout/upgradeBatchLib.ts`, `buildUpgradeBatch.ts`, `buildPreliminaries.ts`. Storage baseline:
`test/storage-layout/18bc1c4/renames.json`.

## The defect

On Base the batch upgrades `UserLoyaltyRewards` with no initializer and a new `_ksuToken` immutable (KASU instead of
the old KSU). Its storage carried over, so `userRewards[user]` and `totalUnclaimedRewards` credited before the switch
(in old-KSU terms) would have stayed claimable in KASU once the contract was funded. The fix must hold whatever was
credited before the batch, and must not make the batch depend on a pre-batch value: a pre-batch
`totalUnclaimedRewards == 0` gate would let anyone able to accrue a credit block the batch.

## The fix: retired slots, appended ledger

The new implementation stops reading the pre-switch ledger.

- Slot 51 `totalUnclaimedRewards` is renamed `__deprecatedTotalUnclaimedRewards` and slot 53 `userRewards` is renamed
  `__deprecatedUserRewards` (both `private`, same type and slot, with `@custom:oz-renamed-from`). Nothing in `src/`
  reads or writes them.
- Two variables are appended after `epochEmittedRewards` (slot 58): `userRewards` (slot 59) and
  `totalUnclaimedRewards` (slot 60), both `public`. Every credit path (`emitUserLoyaltyReward` from the user manager,
  `emitUserLoyaltyRewardBatch`, both through `_creditReward`), `claimReward`, the views and the events use these.
- The public ABI is unchanged: `userRewards(address)` and `totalUnclaimedRewards()` keep their selectors and now
  answer from the new ledger. Events are unchanged.

Credits from before the token switch are not carried over. Right after the upgrade every `userRewards(user)` and
`totalUnclaimedRewards()` is 0, whatever anyone did before the batch, and `claimReward` pays nothing until a new credit
exists. Old KSU still held by the contract stays there (the old token is abandoned; no withdraw function, as before).

### Why this design and not an era index

An era/generation index bumped by a `ProxyAdminOnly` migration in `upgradeAndCall` would also work, but it is safe
only if that call is made: a plain `upgrade` (the batch step today is `upgradeAndCall(ULR, impl, "")`) would leave old
credits claimable. The appended ledger needs no call, no initializer version and no batch change. Every deployment
that runs this code, by construction, cannot read a credit made by an earlier implementation. Its cost: a later token
switch would need the same treatment again. That is acceptable, because a different stable or reward token is a new
deployment by policy.

The epoch caps need no reset. `maxRewardPerUserPerEpoch`, `maxEpochTotalReward` and `epochEmittedRewards` are new in
this batch (not in the deployed 18bc1c4 layout), so they start at 0 on Base. Until the owner sets the caps after the
batch, the user manager path credits nothing and admin batches revert `RewardCapsNotSet`. The carried-over
`maxRewardPerUserPerBatch` / `maxBatchTotalReward`, `loyaltyEpochRewardRates` and `doEmitRewards` are configuration,
not balances.

### Other deployments

- **XDC AUDD, XDC USDC:** the batch upgrades their rewards proxy to `UserLoyaltyRewardsLite`. Every function there is
  `pure`: it reads no storage, credits nothing and pays nothing. Nothing changes and nothing can carry over.
- **Fresh full deployments** (`deploy_1.ts`) use only the appended ledger. The retired slots stay 0
  (`test_tokenSwitch_freshProxyUsesOnlyTheAppendedStorage`).

## Storage layout

| Slot | 18bc1c4 (deployed) | This implementation |
|---|---|---|
| 0–49 | `__gap` | `__gap` |
| 50 | `_userManager`, `doEmitRewards` | same |
| 51 | `totalUnclaimedRewards` | `__deprecatedTotalUnclaimedRewards` (never read) |
| 52 | `loyaltyEpochRewardRates` | same |
| 53 | `userRewards` | `__deprecatedUserRewards` (never read) |
| 54, 55 | `maxRewardPerUserPerBatch`, `maxBatchTotalReward` | same |
| 56, 57, 58 | — | `maxRewardPerUserPerEpoch`, `maxEpochTotalReward`, `epochEmittedRewards` (stage LOYALTY) |
| 59 | — | `userRewards` |
| 60 | — | `totalUnclaimedRewards` |

`test/storage-layout/18bc1c4/renames.json` allows exactly these two renames. `checkStorageLayout.js` checks the
`@custom:oz-renamed-from` annotation in the source: 8 baseline variables kept, 5 appended.

## Rollout

- **Post-check.** Every probe list gets `UserLoyaltyRewards.totalUnclaimedRewards() = 0` (Lite:
  `UserLoyaltyRewardsLite.totalUnclaimedRewards() = 0`). The single Base batch, both parts of a split batch and the
  Lite batches all carry it. The guard's `checkAfter` therefore reverts the whole batch unless the claimable total is
  exactly 0 right after the upgrade. No guard change was needed: the probe mechanism already makes the exact check,
  and it depends on no pre-batch value. With this implementation the answer is 0 whatever was credited before, so
  nobody outside can block the batch. The probe asserts that nothing is claimable after the upgrade; that the new
  implementation is in place is proven by the `MAX_EPOCH_REWARD_CAP` probe and the builder's bytecode check. Between
  the two parts of a split batch, nothing can credit: the epoch caps are 0.
- **Builder fact.** The summary still prints the pre-batch `totalUnclaimedRewards`, now described as old-KSU credits
  that are not carried over. It is information only, never a gate.
- **Optional preliminary `stop-rewards`** (`PRELIMINARY=stop-rewards … buildPreliminaries.ts`) writes a Kasu Safe
  batch with `UserLoyaltyRewards.setDoEmitRewards(false)`. See the owner steps below.

### Owner steps (Base)

1. Optional, any time before the batch: execute `base-stop-rewards.safe.json`
   (`setDoEmitRewards(false)` from the Kasu Safe). It stops new loyalty credits on the live code. It is not needed
   for safety, because the new code never pays a credit made before the batch, but it stops the old ledger from
   growing in the meantime. Building it fails if rewards are already stopped.
2. Re-enabling takes `setDoEmitRewards(true)` from the Kasu Safe (`ROLE_KASU_ADMIN`). The flag survives the upgrade.
   After the batch, the clearing path also credits nothing until `setEpochRewardCaps(perUser, perEpoch)` sets
   non-zero caps. That step stays outside the batch, after the epoch price snapshot comes from the new price
   contract (S-rollout, "Not in the batch"). With a split batch, do not call `setEpochRewardCaps` until both parts
   have executed: a credit between the parts would make part 2's post-check fail.
3. Funding the rewards contract in KASU is needed only for credits made after the batch. No old credit needs to be
   honoured, and none can be.

**Off-chain readers.** The claimable balance is `userRewards(user)` / `totalUnclaimedRewards()`; the SDK already reads
it. The subgraph's lifetime sum of `UserLoyaltyRewardsEmitted` (shown as "lifetime" rewards) will mix credits from
before and after the switch. It is display only; restarting it at the batch block is an owner decision.

## Tests

- `test/unit/core/UserLoyaltyRewardsTokenSwitchTest.sol` (7 new tests, including 1 fuzz; forge lists 8 with the inherited `test_baseUtils`). The proxy runs a test copy of the
  18bc1c4 implementation (`test/unit/core/legacy/UserLoyaltyRewardsLegacy.sol`). Before the switch, credits come
  through both old paths, the contract is funded in old KSU and one user makes a partial claim. Then a plain
  `upgradeAndCall(…, "")` to the new code, funded in KASU:
  - no user can claim an old credit (full or partial), and no event or transfer happens;
  - the views and the batch probe show 0;
  - the retired slots keep their values, untouched by later credits and claims;
  - configuration carries over;
  - new credits through both paths accrue, are claimable exactly and total correctly (checked in the appended slots);
  - partial funding pays only new credits;
  - large credits made in the blocks right before the batch neither block the upgrade or its probe nor pay anything,
    and the account later claims only a capped new credit;
  - `setDoEmitRewards(false)` before the batch survives it, and re-enabling needs the admin plus the epoch caps;
  - a fresh proxy never writes the retired slots;
  - fuzz: whatever was credited before, a claim after the switch pays nothing.
- `test/scripts/upgradeBatch.test.ts`: the probe is in every part (full: `all`, `part1`, `part2`) and on Lite, with
  the exact calldata and result hash. The `stop-rewards` Safe call encodes `setDoEmitRewards(false)`.
- The existing reward tests (`UserLoyaltyRewardsMockTest`, `UserManager*Test`) and the fuzz suite's reward
  regressions (`test_regression_F12_*`, `F13`) run unchanged. They read the public getters, which now answer from the
  new ledger. The fuzz suite has no invariant over the reward ledger, so none needed changing.

## Same question, other contracts whose token changes (report)

- **`KSULocking`.** The locking contract's token switch is covered in `S-lockswitch.md`.
- **`KSULocking` fee debts** (`_rewards`, `_rewardDebt`, the fee index). These are USDC, not KSU. They stay
  claimable after the switch, which is correct.
- **`KSULockBonus`.** It had no state before. Any old-KSU balance is stranded, and the new code holds and pays only
  KASU. The old implementation's old-KSU allowance (if it was initialized) is on the abandoned token. Nothing carries
  over.
- **`KsuPriceManual`.** `initializePrice` overwrites the price inside `upgradeAndCall` (S-ksu §2). Nothing carries
  over.
- **`SystemVariables.ksuEpochTokenPrice`.** The current epoch's snapshot may still hold the old price after the batch.
  It is a price, not a balance, and with the epoch caps at 0 it credits nothing. The caps are set only once the
  snapshot comes from the new contract (S-rollout).
- **`UserManager`.** Loyalty levels are per-epoch records, not balances. After the migration rKSU is 0, so levels
  start again from new locks.

## Contract sizes

`UserLoyaltyRewards` runtime 4,280 bytes (initcode 4,713). No production contract is within 1 KB of the 24,576-byte
runtime limit; the closest is `PendingPool` at 23,388 runtime (1,188 spare; 24,116 is its initcode), unchanged here.

## ABI and storage changes

- `UserLoyaltyRewards`: no ABI change. Storage: 2 renames in place (retired), 2 variables appended (slots 59, 60).
- Scripts: the `setDoEmitRewards` call fragment; the `totalUnclaimedRewards` / `liteTotalUnclaimedRewards` probe
  fragments; one probe per variant; the `stop-rewards` preliminary; the builder's wording for the pre-batch total.
