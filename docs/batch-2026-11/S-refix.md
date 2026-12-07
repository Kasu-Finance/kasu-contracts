# Batch 2026-11 — stage REFIX (defects the re-audit found in the batch)

Branch `batch/s-refix`, on top of every code stage (`035fd3e`). Contracts touched: `ClaimableAssets` (shared by
`LendingPool` and `PendingPool`), `LendingPool`, `PendingPool`, `FixedTermDeposit`, `FeeManager`, `KSULocking`,
`KSULockingLite`, `UserManager`, their interfaces.

## REFIX-1 — held payouts are always backed by cash, on every path (regression from F2)

**Defect.** F2 replaced the strict withdrawal transfer with pay-or-hold, which removed the only thing that stopped the
forced paths (`PendingPool.forceAcceptWithdrawalRequest` → `LendingPool.acceptWithdrawal`, and
`LendingPool.forceImmediateWithdrawal`) from paying more than the pool's available funds: the pool manager could hold
a payout with no cash behind it (a failed transfer for lack of balance was caught as a blocked payout) or pay out cash
held for another lender, after which `availableFunds()` underflowed and `doClearing`, `payOwedFees` and every path
reading it reverted (re-audit N1, N2, N3).

**Invariant.** For each contract that holds lender payouts (`LendingPool`, `PendingPool`):
`asset.balanceOf(contract) >= totalClaimableAssets` at all times, and no outflow can spend held cash. For
`LendingPool` additionally `totalSupply() >= userOwedAmount` (booked availability never negative) and
`cash == totalSupply() - userOwedAmount + totalClaimableAssets` (exact; more only after a donation).

**Fix — enforced in one place.**
- `ClaimableAssets` now tracks the total held (`totalClaimableAssets()`, incremented on every hold, decremented on every
  claim) and owns the cash check: `_freeAssetBalance() = balance − total held` (never reverts). Every outflow of the
  underlying asset from either pool goes through one of `_payOrHoldAssets`, `_transferFreeAssets`,
  `_approveFreeAssets` (each reverts `InsufficientFreeAssets(amount, freeAssets)` when the amount exceeds the free
  balance) or `_claimHeldAssets` (the held amount itself). A payout is checked before the transfer is tried, so a hold
  can only be created for cash that is there and not held for anyone else.
- `LendingPool._freeFunds()` is the one free-cash function: `min(max(totalSupply − userOwedAmount, 0),
  _freeAssetBalance())`. `availableFunds()`, the step-5 draw, `payOwedFees`, `withdrawFirstLossCapital` and both
  withdrawal paths use it. It never reverts (the kUSD price feed reads it); the `min` with the real free balance only
  binds if the books and the cash ever disagree, and then in the safe direction.
- Withdrawal paths: `acceptWithdrawal` (clearing and forced) and `forceImmediateWithdrawal` redeem through
  `_redeemFromFreeFunds`, which checks `tranche.previewRedeem(shares) <= _freeFunds()` **before** any share or pool
  token is burned and reverts `WithdrawalExceedsAvailableFunds(assetAmount, availableAmount)` otherwise (`redeem`
  returns exactly `previewRedeem` in the same state). The operator rule of `docs/fixed-term-deposits.md` §7 (a forced
  withdrawal above the available funds reverts: repay first) holds again, on both forced paths.

**Every path checked** (outflows of the underlying asset in `src/`):

| Contract | Path | Guard now |
|---|---|---|
| LendingPool | `acceptWithdrawal` (step 4 and `forceAcceptWithdrawalRequest`) | free funds before burn; pay-or-hold cash check |
| LendingPool | `forceImmediateWithdrawal` | free funds before burn; `_transferFreeAssets` |
| LendingPool | step-5 draw `_draw` | `_freeFunds`; `_transferFreeAssets` |
| LendingPool | fees `_payFees` (from `payOwedFees` and `repayOwedFunds`) | `_freeFunds` cap (payOwedFees); `_approveFreeAssets` |
| LendingPool | `withdrawFirstLossCapital` (stopped pool) | free funds; `_transferFreeAssets` |
| LendingPool | `repayLoss` (cash in, then pulled by the tranche) | `_approveFreeAssets` |
| LendingPool | `claimAssets` | the held balance itself, total decremented |
| PendingPool | rejected-deposit refund in step 4 | pay-or-hold cash check |
| PendingPool | `cancelDepositRequest` | `_transferFreeAssets` |
| PendingPool | deposit acceptance (allowance pulled by `LendingPool.acceptDeposit`) | `_approveFreeAssets` |
| PendingPool | `claimAssets` | the held balance itself, total decremented |

In the clearing, step 3 bounds the withdrawal budget by `availableFunds()` and F3 caps step 4 at that budget, so the
new check never fires on a consistent pool. `FeeManager.emitFees` and `LendingPoolTranche.repayLoss` pull exactly the
amount approved; no other contract has an allowance on either pool's cash. `PendingPool` never reads its cash
otherwise; each refund/acceptance is bounded by its own deposit NFT, which is part of `totalPendingDepositAmount`.

**Storage.** Append-only. `LendingPool`: `uint256 _totalClaimableAssetsAmount` after `_performanceFeeSnapshots` (new
last slot). `PendingPool`: `uint256 _totalClaimableAssetsAmount` after `_claimableAssets` (new last slot). Both start
at 0 on upgrade, which is exact: the claimable mappings ship in the same release (no hold can exist before it).
Checked with `forge inspect ... storageLayout` against the base: every existing slot unchanged, one slot added at the
end of each. Test-only `LendingPoolPreFees` (legacy copy for mid-flight upgrade tests) got a placeholder for the
snapshot slot and the counter at the same slot as the current implementation.

**ABI (additions and one visibility change).**
- `LendingPool`, `PendingPool` (`IClaimableAssets`): `totalClaimableAssets() view`; error
  `InsufficientFreeAssets(uint256,uint256)` (`0x8737f4c8`).
- `ILendingPool`: error `WithdrawalExceedsAvailableFunds(uint256,uint256)` (`0x734688d3`).
- `LendingPool.availableFunds()` is `external` instead of `public` (same selector and ABI entry) and now never
  reverts.
- `docs/KasuErrorCodes.json`: both selectors added.

**Tests.**
- `test/unit/core/ClearingClaimableAssetsTest.sol` (full stack): `test_forceAccept_aboveCash_revertsBeforeBurn`
  (case a, nothing burned or held, the pool keeps clearing and the borrower repays),
  `test_forceAccept_aboveCash_blockedLender_reverts`, `test_forceAccept_withinCash_paysOrHolds` (backed hold, the held
  cash cannot back a second acceptance), `test_forceAccept_cannotSpendHeldCash` (case b),
  `test_forceImmediateWithdrawal_cannotSpendHeldCash` (N2; within the free part it works; clearing, repayment and the
  held claim afterwards), `test_pendingPool_heldRefundTotal`; each asserts the invariant (`_assertHeldBacked`).
  Low level: `test_unbackedPayout_revertsNotHeld`, `test_heldCash_notSpentForAnotherLender`,
  `test_assetWithoutCode_reverts` (was `..._isFailure`: an asset without code has no readable balance, so nothing can
  be held for it any more); the mock tokens got a `balanceOf`.
- Fuzz suite: property GL-34 extended (Σ held == tracked total, cash ≥ held, `totalSupply ≥ userOwedAmount`,
  `availableFunds()` never reverts and never counts held cash, for both pools); the forced-path handlers treat
  `WithdrawalExceedsAvailableFunds` as an expected revert; regressions
  `test_regression_GL34_forceAcceptAboveCashReverts` and `test_regression_GL34_forceImmediateCannotSpendHeldCash`.
- All regression tests above fail on the base code with the checks removed (verified: underflow panic in the
  property / no revert where one is required).

## REFIX-2 — automatic fixed-term locks and the minimum

**The truth, from the code.** The fixed-term stage's doc was wrong: the automatic lock had no minimum. A deposit
request holds at least the tranche minimum when it is made (`PendingPool.requestDeposit`; the minimum can also be raised
after the request), but step 4 accepts every request pro-rata (F3 allocation, `A·(c+d)/T − A·c/T`) and splits it over
target tranches, so the part accepted into the fixed-term tranche — the shares `lockFixedTermDepositAutomatically`
receives — can be any amount down to one unit. `test_autoLock_partialAcceptanceBelowMinimum_skipped` reproduces it:
on the base code a 100k request under a 50k minimum, 10% accepted, created a 10k lock.

**Fix, at request time.** `verifyFixedTermDepositParameters` (called by `PendingPool.requestDeposit` and by the manual
lock) reverts `FixedTermDepositNoMinimum(lendingPool, tranche)` when the tranche minimum is 0, so a lender asking for a
fixed term on a tranche without a floor is refused up front instead of quietly ending flexible. The manual lock keeps
its order of checks (a stopped pool still reverts `LendingPoolIsStopped` first).

**Fix, at clearing (backstop).** `lockFixedTermDepositAutomatically` skips the lock, without reverting, when the accepted shares are worth less
than the tranche's minimum deposit amount, or when that minimum is 0 (fail closed, as the manual path), exactly like
zero-share locks are skipped. The shares stay with the lender as flexible shares and
`FixedTermDepositAutoLockSkipped(user, lendingPool, tranche, configId, trancheShares, lockAssets, minDepositAmount)`
is emitted. The value is `tranche.previewMint(shares)` (the asset amount the shares were minted for, rounded up), so a
deposit of exactly the minimum is not lost to rounding (`convertToAssets` can return minimum − 1 with the tranche's
12-decimal offset). A stopped pool still reverts `LendingPoolIsStopped` first (unchanged; the path is unreachable
there anyway).

**Superseded in part by S-final (D-2).** The automatic floor is no longer the tranche's *live* minimum: the pending
pool records the minimum each fixed-term request was checked against, and the automatic lock compares the accepted
part with that recorded minimum. A minimum changed between the request and the clearing (raised, lowered, or set to
0) no longer changes whether the request locks; a request made before the upgrade has no recorded minimum and gets
no floor (the old behaviour). The manual floor now also uses `previewMint` (S-final L-FT2). See `S-final.md`.

**Resulting bound.** Every lock, manual or automatic, is now worth at least the minimum `M` when created, and its
shares sit in custody for the term, so capital `C` (valued at lock time) backs at most `C / M` live locks — the same
bound as manual locks (`S-fixedterm.md`: ≈ 81k gas of step 1 per lock per clearing, so ≤ `81k × C / M`). Locks created
before the upgrade are not touched.

**Storage.** None. **ABI.** Event `IFixedTermDeposit.FixedTermDepositAutoLockSkipped(address indexed, address indexed,
address indexed, uint256, uint256, uint256, uint256)` added. Behaviour change: a fixed-term deposit accepted below the
minimum, or whose tranche minimum was set to 0 after the request, ends as a flexible position (product rule to state
in the lender docs: a fixed term accepted only in part, below the minimum, becomes flexible); off-chain code that assumes "accepted fixed-term
deposit ⇒ lock" should index the new event.

**Tests** (`test/unit/core/FixedTermDepositEpochAndStopTest.sol`): `test_autoLock_partialAcceptanceBelowMinimum_skipped`
(fails on the base code), `test_autoLock_partialAcceptanceAboveMinimum_locks`, `test_autoLock_exactMinimum_locks`,
`test_autoLock_floorBoundary` (minimum − 1 skipped with the exact event, minimum locks),
`test_request_fixedTermWithZeroMinimum_rejected` (and a flexible request on the same tranche still works),
`test_autoLock_minimumRemovedAfterRequest_skipped` (replaced in S-final by `..._stillLocks`);
existing `test_stop_automaticLockReverts` and `test_autoLock_zeroShares_noLockNoRevert` unchanged and passing.

## REFIX-3 — a token that burns all gas when it refuses a transfer

**Decision.** The gas guard stays as it is (`MIN_PAYOUT_GAS` floor plus the post-call `gasBefore / 63` check). If an
asset refused a transfer by consuming all forwarded gas (`assert`, `INVALID`, an unbounded loop), its payouts would
revert instead of being held: step 4 would stop on that lender, as before F2. It would not create an unbacked hold or
move anyone's cash. Operational fallback in that case: the pool manager removes the request from the batch
(`forceCancelWithdrawalRequest` outside a pending clearing; user-requested deposits are refunded strictly on cancel).

**What the repo knows.** Assets (from `scripts/_config/chains.ts`): Base USDC `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`;
XDC AUDD `0x9fe4e6321eeb7c4bc537570f015e4734b15002b8`; XDC USDC `0xfa2958cb79b0491cc627c1557f441ef849ca8eb1`. The repo
holds no token source, ABI or test of their blocklist; tests model the blocklist as a `require`-style revert
(`test/fizz/harness/BlocklistUSDC.sol`, `mockCallRevert`). Base USDC is Circle's FiatToken behind `FiatTokenProxy`, whose
published implementation rejects blacklisted parties with `require` (a revert with a reason, small gas) — this is from
general knowledge, not from the repo, and must be confirmed like the other two.

**To check on-chain before rollout (each of the three assets):**
1. Current implementation address: EIP-1967 slot `0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc`,
   and for a Circle `FiatTokenProxy` the legacy slot
   `0x7050c9e0f4ca769c69bd3a8ef740bc37934f8e2c036e5a723fd8ee048ed3f8c3`; record it.
2. Verified source of that implementation: the `transfer` path (blacklist/blocklist/freeze modifier, pause check, any
   hook) refuses with `require`/`revert`/custom error, never `assert`, `invalid()`, or a loop. Note the result per token.
3. Fork simulation (Anvil; XDC via `https://rpc.primenumbers.xyz/`): make an address blocked (the token's blacklister
   function, impersonated, or a storage write), then `transfer` to it from a funded account with 1,000,000 gas.
   Expected: revert with non-empty data and gas used well under 100k. A revert that uses (almost) all of the gas
   means the guard would revert payouts for that asset: report before rollout.
4. Same simulation with the sender blocked (the pool itself), and with the token paused, if the token has a pause.
5. Who can upgrade the token implementation (issuer admin): any later upgrade can change this; add the implementation
   address to monitoring and repeat 2–3 after a change.

## REFIX-4 — a warming lock captured ecosystem fees (regression from the KSU stage)

Added to the brief by the coordinator (re-audit slice B, `feemanager|emitfees|fee-eligibility-check-mismatch`).

**Defect.** `FeeManager.emitFees` sent the ecosystem share to `KSULocking` whenever `eligibleRKSUForFees() > 0`,
which since the KSU stage counts warming fee shares; `KSULocking` then held fees emitted while no share was active and
paid them to the next lock to become active, so a lock still in its warm-up captured fees that the protocol keeps
when nobody is eligible.

**Pre-batch behaviour kept.** Before the batch, `FeeManager` routed the ecosystem share to `KSULocking` only when
`eligibleRKSUForFees() > 0` (any fee-enabled rKSU, distributed at once) and otherwise added it to
`totalProtocolFeeAmount`. Now "eligible" means "active fee shares ≥ `MIN_FEE_LOCK_RKSU` at the emission"; when that
is false the ecosystem share is a protocol fee, exactly as before when nobody was eligible.

**Fix — one rule, defined once.** `KSULocking._canDistributeFees()` (`activeFeeShares >= MIN_FEE_LOCK_RKSU`), exposed
as `canDistributeFees()`. `FeeManager.emitFees` calls `KSULocking.activateMaturedFeeShares()` and then
`canDistributeFees()`; `KSULocking.emitFees` activates and reverts `NoEligibleFeeRecipients` when the rule is false
(the check moved before the token pull). The hold path is removed: `_updatePoolRewards` only adds the new fee to the
index of the shares active now; the `undistributedFees` variable and the `FeesHeld` event, added by the KSU stage of
this batch and never deployed, are deleted. Fees therefore only ever reach fee shares that were active at their emission; a
warming lock, a dust lock or an unlock cannot change where an emission goes except by being active.
`eligibleRKSUForFees` keeps its meaning (active + warming) but no longer decides routing. `KSULockingLite` implements
the two new functions as no-ops (`canDistributeFees() == false`); `ProtocolFeeManagerLite` overrides `emitFees` and is
unaffected.

**Rollout order.** The new `FeeManager` calls two functions the deployed `KSULocking` does not have: upgrade
`KSULocking` before (or in the same batch as) `FeeManager` on Base, or every clearing's `payOwedFees` reverts.

**Storage.** `undistributedFees` (batch-only, slot 63, never deployed) deleted: the batch's later `KSULocking`
variables move up one slot (`activeFeeShares` 63 … `_lockFeeShares` 70, `_rKSUCheckpoints` 71); the deployed layout
(18bc1c4, slots 0–62) is unchanged and every batch variable still comes after it. **ABI.** `IKSULocking` −
`undistributedFees()` and event `FeesHeld` (both batch-only, never deployed); + `canDistributeFees() view`,
`activateMaturedFeeShares()` (already on `KSULocking`, now on the interface and on `KSULockingLite`). Behaviour:
`KSULocking.emitFees` reverts when active fee shares are below the minimum (was: held).

**Tests.** Fuzz suite: property GL-37 (an emission reaches KSULocking only with ≥ 1 rKSU active, nothing is held, no
lender without active fee shares is credited), measured on every clearing call; regressions
`test_regression_GL37_lockInPeriodWithoutActiveLockGetsNoEarlierFees` (replaces the old GL-28 "held for next emission"
test: the fee is a protocol fee, the lock later gets only what is emitted while it is active) and
`test_regression_GL37_lockJustBeforeEmissionGetsNothing` (a lock made just before an emission while another is active
gets nothing; also checks the earlier warming period did not leave a held fee for the active lock). Both fail on the
base code. Unit (`KSULockingBatchFixesTest`): `test_F16_lateLock_emissionRefused_nothingHeld`,
`test_F16_activeSharesBelowMinimum_emissionRefused`, `test_F16_noFeesFromBeforeActivation`; the solvency fuzz test
emits under the FeeManager's rule. `KSULockingTest.test_emitFees` warms the lock up first. `FeeManagerTest`:
`test_REFIX4_onlyWarmingLock_ecosystemFeeIsProtocolFee`, `test_REFIX4_maturedSharesActivatedByFeeManager_routed`,
`test_REFIX4_dustActiveShares_ecosystemFeeIsProtocolFee`.

Fee sharing to lockers is switched off by configuration and is out of scope of this batch.

**Manager side of REFIX-1.** The slice-B findings `lendingpoolmanager|forceacceptwithdrawalrequest|unbacked-held-claim`
and `lendingpoolmanager|forceimmediatewithdrawal|held-assets-spent` are the same defects as N1/N2: the manager
functions only forward to `PendingPool.forceAcceptWithdrawalRequest` / `LendingPool.forceImmediateWithdrawal`, where
the check now lives; the REFIX-1 regression tests call through `LendingPoolManager`.

## REFIX-5 — one KSU stake gave two addresses a loyalty level in the same epoch (pre-existing)

Added to the brief by the coordinator (re-audit slice C, `ksulocking|unlock|one-stake-two-loyalty-levels`).

**Defect.** `UserManager.batchCalculateUserLoyaltyLevels` runs during the clearing window, in batches of any size
chosen by anyone, and read the live `KSULocking.balanceOf(user)`. rKSU is minted on `lock` and burned on `unlock`,
both open during the window. So: A's level is computed, A unlocks (lock period over), the same KSU is locked from B,
and B is processed later in the same epoch with the same stake — two levels and two loyalty rewards from one stake.

**Fix — read the balance at one instant per epoch.** All users of an epoch are processed only inside the window
(`isClearingTime`), so the smallest sound rule is to read every user's rKSU as it was just before the window opened:
`T = nextEpochStartTimestamp − clearingPeriodLength − 1`. At one instant a unit of rKSU belongs to one address
(rKSU does not transfer), so it can be counted once per epoch whatever happens during the window.
- `KSULocking` keeps a per-user balance history (`Checkpoints.Trace208`, keyed by timestamp), written in an `_update`
  override on every mint and burn (lock, unlock, emergency withdrawal — the only paths). The first change after the
  upgrade also writes the balance held before it under key 0, so earlier times read correctly; a user with no history
  has not changed balance since the upgrade, and the view returns the live balance.
- New view `rKSUBalanceAt(user, timestamp)` (live balance for `timestamp >= block.timestamp`).
- `UserManager._userLoyaltyLevel` uses `rKSUBalanceAt(user, T)` (T added to the in-memory parameters struct). The view
  `userLoyaltyLevel` outside the window has `T` in the future and therefore reads the live balance, as before.
- Not changed: `hasUserRKSU` / `canUserDepositInJuniorTranche` (a deposit right, not a per-epoch reward) and the
  fee-recipient sync.

**What a legitimate user gives up.** KSU locked (or added) during the clearing window counts from the next epoch's
level, not this one; outside the window nothing changes. A user who unlocks or re-locks during the window keeps this
epoch's level (they held the rKSU when the window opened) and is measured on the new balance from the next epoch.
Cost: the first rKSU change of a user after the upgrade writes two checkpoint slots, later changes one (about 22–44 k
gas per lock/unlock).

**Rollout order.** The new `UserManager` calls `rKSUBalanceAt`: upgrade `KSULocking` first (or in the same batch). The
history starts at the `KSULocking` upgrade; nothing to migrate. `KSULockingLite.rKSUBalanceAt` returns 0
(`UserManagerLite` never reads it).

**Storage.** `KSULocking` + `_rKSUCheckpoints` at slot 71 (appended after `_lockFeeShares`). `UserManager`: none.
**ABI.** `KSULocking` / `IKSULocking` / `KSULockingLite` + `rKSUBalanceAt(address,uint256)`. Behaviour: the loyalty
level of an epoch reads the rKSU held before the window.

**Tests.** Fuzz suite: property GL-38, measured on every loyalty batch call — for every actor, the contract's history
at `T` equals an independent ghost history kept by the lock/unlock handlers, and an actor without rKSU at `T` has level
0 for that epoch; regression `test_regression_GL38_oneStakeTwoLoyaltyLevels` (the reported attack: Bob gets no level
in that epoch and his stake counts from the next; Alice gets none next epoch) — fails on the base code. Unit:
`KSULockingBatchFixesTest.test_REFIX5_rKSUBalanceAt_tracksLockUnlockAndEmergencyWithdrawal`,
`test_REFIX5_rKSUBalanceAt_partialUnlock`; `UserManagerMockTest.test_userLoyaltyLevel_readsRKSUBeforeClearingWindow`
(live balance 5 rKSU, none at `T` → level 0). The mock suites for `UserManager` now mock `rKSUBalanceAt` and the two
epoch-time getters.

## Decisions not in the brief

- One error for both forced paths and the first-loss-capital withdrawal: `WithdrawalExceedsAvailableFunds`; the cash
  backstop inside `ClaimableAssets` has its own `InsufficientFreeAssets`, which a consistent pool never reaches.
- `availableFunds()` is capped by the real free balance (not only "totalSupply − owed, saturating"), so no reader can
  ever be told that held cash is available.
- The repay and loss-repayment approvals also go through `_approveFreeAssets` (always pass: the cash just arrived), so
  the rule "every outflow is checked" has no exception to remember.
- Minimum 0 skips automatic locks (fail closed), matching manual locks; the fixed-term stage's rollout gate already
  requires a non-zero minimum on fixed-term tranches.
