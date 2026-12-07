# Batch 2026-11, stage LOYALTY — KSU price use in loyalty and rewards

Branch `batch/s-loyalty`. Items F13, F12 and the reward-cap part of F10. Contracts touched: `UserManager`
(and so `UserManagerLite`), `UserLoyaltyRewards`, `UserLoyaltyRewardsLite`, `IUserLoyaltyRewards`, `Constants.sol`,
`KsuPriceManual` (constants only, same values and bytecode semantics). Not touched: `SystemVariables`,
`LendingPool`, `ClearingCoordinator`.

## Shared rule: the usable price range

`Constants.sol` gains `KSU_PRICE_MIN = 1e12` and `KSU_PRICE_MAX = 1e24` (0.000001 to 1,000,000 USD, 18 decimals);
`KsuPriceManual.MIN_KSU_PRICE` / `MAX_KSU_PRICE` now point at them (values unchanged). A KSU price outside this range
(zero, or any value a snapshot written before the bounded price contract may hold) is **unusable**: it gives
every user loyalty level 0 and credits no loyalty reward. Nothing reverts on it.

## 1. F13 — clearing must not depend on the KSU price

- **Defect:** `UserManager._rKSUInUSDC` multiplied the rKSU balance by the epoch price with checked arithmetic, so a
  huge stored price reverted the loyalty batch, and `ClearingCoordinator` waits for that batch: no pool cleared.
- **Fix:**
  - `_userLoyaltyLevel` returns level 0 (deposits still returned) when the price is unusable, before any price maths.
  - `_rKSUInUSDC` is `Math.mulDiv(rKSU, price, 1e30)`: at a usable price the result is at most `rKSU / 1e6`, so it
    cannot overflow for any rKSU amount; same floor as the old two divisions.
  - The deposit ratio is `Math.mulDiv(rKSUInUSDC, FULL_PERCENT, deposit)` (cannot overflow, see above).
  - `UserLoyaltyRewards` computes the reward with `Math.tryMul` + `Math.mulDiv`; an unusable price gives 0, an amount
    whose product overflows saturates and is then capped (section 3). The user manager path never reverts on a
    price, an amount or a cap.
- **Level rule for an unusable price (decided):** level 0 for everyone, including users with rKSU and no deposit
  (formerly the top level). Rationale: with no trustworthy price, rKSU has no measurable value; level 0 is the
  conservative choice and gives all requests equal priority. It is the "no rKSU value" rule made explicit so that a
  zero loyalty threshold or a zero deposit cannot lift anyone.
- **Other price readers on the clearing path:**
  - `SystemVariables.updateKsuEpochTokenPrice` / `_updateKsuTokenPrice`: only stores `ksuTokenPrice()`; no
    arithmetic, so no value reverts it. Not changed. On Base the source is `KsuPriceManual`, whose getter is a plain
    storage read. I did **not** wrap the call in `try/catch` in `UserManager`: a caller could then pick a gas limit
    that makes only the inner call fail and leave a stale snapshot for the epoch (griefing); a revert of the price
    contract is an operational fault the multisig fixes, not a value an outsider controls.
  - `UserLoyaltyRewards`: see above.
  - `KsuPrice.sol` (Chainsight oracle) is not deployed anywhere (S-ksu §2); not changed.
- **Storage/ABI:** none for this item.
- **Tests:** `UserManagerMockTest`: `test_F13_batch_unusableSnapshotGivesLevelZeroAndNeverReverts` (0, 1,
  MIN-1, MAX+1, `type(uint256).max`, with `type(uint256).max` rKSU and an rKSU-only user),
  `test_F13_batch_maxPriceAndMaxRKSUDoesNotRevert`, `testFuzz_F13_batch_neverRevertsOnPrice`.
  `UserLoyaltyRewardsMockTest`: `test_F13_emitUserLoyaltyReward_unusablePriceCreditsNothingAndNeverReverts`,
  `test_F13_emitUserLoyaltyReward_hugeAmountDoesNotRevert`, `testFuzz_emitUserLoyaltyReward_neverRevertsAndStaysBounded`.
  Fuzz suite: `test_regression_F13_extremeKsuPriceDoesNotBlockClearing` (real contracts: snapshot at
  `type(uint256).max`, an rKSU holder with a level the epoch before; the batch and the whole clearing complete,
  level 0, nothing emitted). Before the fix this reverted with an arithmetic panic in the batch.

## 2. F12 — one price per epoch

- **Defect:** levels used the epoch snapshot but `UserLoyaltyRewards.emitUserLoyaltyReward` read the live
  `ksuTokenPrice()`, so the reward depended on when the batch call landed; the admin batch also fell back to the
  live price when given 0.
- **Fix:**
  - `batchCalculateUserLoyaltyLevels` first calls `updateKsuEpochTokenPrice()` (unchanged), then reads
    `ksuEpochTokenPrice()` — the snapshot, which that call guarantees is the current epoch's — and uses it for every
    level and passes it to the rewards contract with each user: `emitUserLoyaltyReward(..., ksuEpochTokenPrice)`.
    The rewards contract no longer reads the price contract at all.
  - **Snapshot not yet written:** the batch writes it (first call of the epoch, anyone may trigger it), so the batch
    never runs without the current epoch's snapshot; from then on the price is fixed for the epoch.
  - The view `userLoyaltyLevel` keeps `ksuEpochTokenPriceFresh()`: before the snapshot exists it previews with the
    price the snapshot would take if written now; after, the snapshot. It is not read on-chain (clearing reads
    `calculatedUserEpochLoyaltyLevel`, the stored result of the batch).
  - `emitUserLoyaltyRewardBatch` (admin backfill): the price is mandatory and must be usable;
    `KsuPriceOutOfRange(price)` otherwise. No live fallback. SystemVariables only keeps the latest snapshot, so for
    a past epoch the admin states that epoch's price explicitly.
- **ABI:** `emitUserLoyaltyReward(address,uint256,uint256,uint256)` is replaced by
  `emitUserLoyaltyReward(address,uint256,uint256,uint256,uint256)` (only `UserManager` calls it; the event is
  unchanged). New error `KsuPriceOutOfRange(uint256)`. `emitUserLoyaltyRewardBatch(…, 0)` now reverts.
- **Tests:** `test_F12_emitUserLoyaltyReward_usesPassedEpochPriceNotLivePrice`,
  `test_F12_batch_priceOutOfRangeReverts`, `test_emitUserLoyaltyRewardBatch_zeroPriceReverts_livePriceNeverUsed`
  (replaces `…_currentTokenPrice`), `test_F12_batch_usesEpochSnapshotForLevelAndReward` (UserManager reads the
  snapshot, not the fresh/live value, and forwards it), `test_userLoyaltyLevel_viewUsesFreshPriceAndHandlesUnusable`.
  Fuzz suite: `test_regression_F12_rewardUsesEpochSnapshotNotLivePrice` (live price falls 1000x mid-batch; the
  rest of the epoch is still paid at the snapshot).

## 3. Reward cap (F10, "uncapped reward")

- **Defect:** the user manager path divided by the price with no cap at all; the admin batch's
  `maxRewardPerUserPerBatch` was only checked per row, so the same user in several rows got several capped amounts.
- **Fix:**
  - New per-epoch caps, set by `setEpochRewardCaps(perUser, perEpoch)` (`ROLE_KASU_ADMIN`; `perEpoch <=
    MAX_EPOCH_REWARD_CAP = 1e27` = the KASU supply, `perUser <= perEpoch`, else `InvalidConfiguration`; event
    `EpochRewardCapsUpdated`).
    - `maxRewardPerUserPerEpoch`: most one `emitUserLoyaltyReward` call (one user, one epoch) can credit.
    - `maxEpochTotalReward`: most that can be credited for one epoch by **both** paths together, tracked in
      `epochEmittedRewards[epoch]`.
  - User manager path: the reward is cut to the per-user cap and to the epoch's remaining room — never reverted.
    A cut emits `UserLoyaltyRewardCapped(user, epoch, uncapped, credited)`. Caps at 0 (the state right after the
    upgrade) credit nothing: fail closed.
  - Admin batch: rows must be ordered by user address (`BatchNotSortedByUser`), so the per-user cap is applied to the
    sum of a user's rows; the batch cap as before; each row also counts against the epoch cap
    (`EpochCapExceeded(epoch, total, cap)` reverts — an admin call, not a clearing step). All three caps must be set
    (`RewardCapsNotSet`). Sums saturate, so oversize inputs give the cap error, not a panic.
  - Token balance: emission only credits `userRewards`/`totalUnclaimedRewards`; no transfer and no balance read on
    the clearing path. `claimReward` already pays at most the balance. Rewards may exceed the balance (an unfunded
    contract accrues owed KASU); I did not clamp emission to the balance, because that would silently and
    permanently forfeit lenders' rewards whenever funding lags. With the caps, the owed amount grows by at most
    `maxEpochTotalReward` per epoch.
- **Storage (append-only, after `maxBatchTotalReward`):** `maxRewardPerUserPerEpoch`, `maxEpochTotalReward`,
  `epochEmittedRewards` (slots 56–58). `UserLoyaltyRewards` was not in the layout baseline; I added
  `test/storage-layout/18bc1c4/UserLoyaltyRewards.json` (its source and `KasuAccessControllable` are unchanged since
  18bc1c4, so it is today's layout without the three new slots). `node scripts/storage/checkStorageLayout.js`: all
  six contracts ok (`UserLoyaltyRewards`: 8 kept, 3 appended; `UserManager`/`Lite` unchanged by this stage).
- **ABI added:** `maxRewardPerUserPerEpoch()`, `maxEpochTotalReward()`, `epochEmittedRewards(uint256)`,
  `MAX_EPOCH_REWARD_CAP()`, `setEpochRewardCaps(uint256,uint256)`, events `EpochRewardCapsUpdated`,
  `UserLoyaltyRewardCapped`, errors `EpochCapExceeded`, `BatchNotSortedByUser`, `KsuPriceOutOfRange`.
  `PerUserCapExceeded` now reports the user's running sum within the batch.
- **Tests:** `test_F10_emitUserLoyaltyReward_perUserCapCutsReward`, `…_epochCapBoundsEpoch`,
  `…_capsUnsetCreditNothing`, `test_emitUserLoyaltyReward_priceRangeBoundsInclusive`,
  `test_emitUserLoyaltyReward_disabledIsNoop`, `test_setEpochRewardCaps` (bounds, access, event),
  `test_F10_batch_perUserCapSumsRowsOfOneUser`, `…_unsortedRowsRevert`, `…_epochCapSharedWithUserManagerPath`,
  `…_epochCapUnsetReverts`, `…_hugeAmountRevertsWithCapError`, plus the fuzz property above.

## 4. Who can make an emission happen

| Function | Caller | Note |
|---|---|---|
| `UserLoyaltyRewards.emitUserLoyaltyReward` | `UserManager` only (`OnlyUserManager`) | `test_emitUserLoyaltyReward_onlyUserManager` (outsider, admin) |
| `UserManager.batchCalculateUserLoyaltyLevels` | anyone, clearing window only | each (user, epoch) once, by the processed index |
| `UserLoyaltyRewards.emitUserLoyaltyRewardBatch` | `ROLE_KASU_ADMIN` | explicit price, capped |
| `SystemVariables.updateKsuEpochTokenPrice` | anyone | writes once per epoch |
| `UserLoyaltyRewards.claimReward` | the user, own rewards | pays at most the balance |

The open batch is the documented design (the clearing bot or anyone must be able to unblock clearing). It is safe
now because an outsider controls neither what nor how much is paid: every user is processed exactly once per epoch,
at the one price snapshot of the epoch, and within the per-user and per-epoch caps. What remains is choice of
**timing within the clearing window**, which only matters through the user's own balances (rKSU is locked for at
least the lock period, so it cannot be borrowed for the call) and through **when the snapshot is taken** — see the
open question below.

## Upgrade notes

`UserManager` and `UserLoyaltyRewards` must be upgraded **in one Safe batch, outside the clearing window**: the new
`UserManager` calls the 5-argument `emitUserLoyaltyReward`, which the old rewards implementation lacks, and the
new rewards implementation no longer has the 4-argument one. In the same batch: `setEpochRewardCaps(perUser,
perEpoch)` from the Kasu multisig (until then the user manager path credits nothing). The admin batch tooling must
sort rows by user and always pass a price.

## Open questions for the reviewer

1. Values of `maxRewardPerUserPerEpoch` / `maxEpochTotalReward` for Base (owner decision; the existing 1,000 KSU
   batch caps are a different knob).
2. The epoch snapshot is taken by the first `updateKsuEpochTokenPrice` call of the epoch, at a time any caller can
   choose; with the bounded price that is at most ±20% per day from the setter. Pinning it (e.g. only the batch may
   write it) would touch `SystemVariables` and was left out.
3. The fixed `1e12` decimals factor (6-decimal asset) is unchanged; the full deployment is Base USDC only.

## Verification

`forge build` clean; `forge test`: 473 passed, 0 failed, 1 skipped (40 suites);
`FOUNDRY_PROFILE=fuzz forge test --match-contract FoundryTester`: 23 passed. Sizes (`--sizes`, ci profile):
`UserManager` 11,055 B, `UserLoyaltyRewards` 4,280 B; no contract within 1 KB of the limit (closest:
`PendingPool`, 1,497 B margin, untouched).
