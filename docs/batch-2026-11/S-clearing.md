# Batch 2026-11 — stage CLEARING (step 4 robustness: F2, F3)

Branch `batch/s-clearing`. Contracts touched: `PendingPool` (with `AcceptedRequestsExecution`), `LendingPool`,
`LendingPoolManager`. New files: `src/core/lendingPool/ClaimableAssets.sol`,
`src/core/interfaces/lendingPool/IClaimableAssets.sol`.

## F2 — a payout that reverts no longer stops clearing

**Defect.** A payout to a lender that failed during step 4 reverted the whole batch.

**Fix.** A new stateless abstract contract `ClaimableAssets` (inherited by `LendingPool` and `PendingPool`):

- `_payOrHoldAssets(user, amount)` tries the transfer to the lender. If it fails, the amount is added to the
  lender's claimable balance in the contract that holds the funds and `AssetsHeldForClaim(user, amount)` is
  emitted; processing continues. The caller books the payout first (shares burned, pool tokens burned,
  pending totals reduced) exactly as for a successful transfer, so the held amount is outside every pool total.
- `_tryTransferAssets` is the only caught call: a low-level `call` to the underlying asset's `transfer`,
  with SafeERC20's success rules (no revert, and `true` returned, or no return data from a contract). It copies
  at most 32 bytes of return data (no return-data bomb). Gas: see below.
- `_claimHeldAssets(user, recipient)` pays the whole balance, checks-effects-interactions (balance deleted and
  event emitted before the strict transfer; a failed claim reverts and keeps the balance).
- Lender entry point: `LendingPoolManager.claimAssets(lendingPool)` (`whenNotPaused`, `validLendingPool`). It
  pays both the lending pool and the pending pool balances of `msg.sender` to `msg.sender` and reverts with
  `NoAssetsToClaim(lendingPool, user)` if both are zero. Only the Kasu admin can pay held assets to another
  address (`redirectHeldAssets`, see `S-claim.md`; this stage first shipped a lender-chosen recipient, which
  S-claim removed). The pool functions `claimAssets(user, recipient)` are `onlyLendingPoolManager`.

**Gas (the caller must not be able to turn a payout into a held balance).** Two checks, both reverting with
`AssetTransferOutOfGas()`:
1. Gas floor (primary): the transfer is attempted only if at least `MIN_PAYOUT_GAS = 150_000` gas is left. A
   proxied stablecoin transfer with a blocklist check costs at most about 60k (delegatecall, cold reads, a
   zero-to-non-zero balance write, the event); the callee gets at least 63/64 of the gas left, so it has more than
   twice what it needs whatever gas limit the caller chose, and the hold bookkeeping (≤ 22.1k write plus an event)
   also fits. A failure past the floor therefore comes from the token or the recipient.
2. Post-call check (second line): a failed call with `gasleft() <= gasBefore / 63` reverts. This alone is not
   sufficient for a token behind a proxy: each nested frame keeps 1/64 back, so an out-of-gas failure inside the
   implementation leaves about `gasBefore / 32` and passes the check. The floor is what covers that case.

A held payout is booked exactly like a paid one, so it changes no share, price or total of anyone else and gives
the lender no advantage. Clearing callers need at least the floor of gas left at each payout; a batch sent with
less reverts as a whole and can be resent with more gas.

**Where the funds are held, and why they are excluded.**

| Push inside a clearing transaction | Contract | Rule now |
|---|---|---|
| Withdrawal payout, `LendingPool.acceptWithdrawal` (step 4) | `LendingPool` | pay or hold |
| Rejected-deposit refund, `PendingPool._rejectDepositRequest` → `_returnDepositRequest(..., true)` (step 4) | `PendingPool` | pay or hold |
| Draw to the draw recipient (step 5) | `LendingPool` | strict (protocol) |
| Fees to `FeeManager` / `KSULocking` (`payOwedFees`) | `LendingPool` | strict (protocol) |
| Deposit acceptance `PendingPool` → `LendingPool` (step 4) | both | strict (protocol) |
| Tranche-share transfers in step 1 / auto lock (`FixedTermDeposit`) | tranche token | Kasu's own token, no blocklist; unchanged |

No interest or fee is paid to users in a clearing transaction (KSU fees are pulled with `KSULocking.claimFees`).
`LendingPool.availableFunds()` is `totalSupply() - userOwedAmount` and the draw and fee paths use it, never the
cash balance; the payout's pool tokens are burned before the hold, so held cash is in no total.
`PendingPool` never reads its cash balance; `totalPendingDepositAmount` is reduced before the hold. The new
property GL-34 checks `cash(pool) >= availableFunds + Σ held` and `cash(pendingPool) >= pendingDeposits + Σ held`.

Outside clearing: `acceptWithdrawal` is also reached by `forceAcceptWithdrawalRequest` (pool manager, not during
clearing), which therefore also holds instead of reverting. `cancelDepositRequest` (the lender's own transaction)
and `forceImmediateWithdrawal` stay strict.

**Storage.** `LendingPool`: `mapping(address => uint256) _claimableAssets` appended after `nextLossId`
(slot 16). `PendingPool`: the same mapping appended after `_totalUserTranchePendingDepositAmount` (slot 14).
Each lives in the contract that holds the funds, so the claim never moves funds between contracts.
`ClaimableAssets` declares no state; inheriting it does not move any slot (verified with
`forge inspect ... storageLayout`: every existing slot identical, only the new mapping added; `LendingPoolManager`
unchanged).

**ABI (additions only).**
- `LendingPool`, `PendingPool` (and `ILendingPool`, `IPendingPool` via `IClaimableAssets`):
  `claimableAssets(address) view`, `claimAssets(address user, address recipient)`,
  events `AssetsHeldForClaim(address indexed user, uint256 amount)`,
  `HeldAssetsClaimed(address indexed user, address indexed recipient, uint256 amount)`,
  error `AssetTransferOutOfGas()`.
- `LendingPoolManager`: `claimAssets(address lendingPool)` (S-claim; first `claimAssets(address,address)`),
  `userClaimableAssets(address lendingPool, address user) view`, error `NoAssetsToClaim(address,address)`.
- `docs/KasuErrorCodes.json` gained the two error selectors.
- Existing events are unchanged: `WithdrawalAccepted` / `WithdrawalRequestAccepted` / `DepositRequestRejected`
  still report the booked amounts; off-chain code that assumes "accepted = transferred" should also index
  `AssetsHeldForClaim`.

**Tests.**
- `test/unit/core/ClearingClaimableAssetsTest.sol` (full stack, blocked transfers via `mockCallRevert`):
  payout held and clearing ends with accounting identical to a paid withdrawal; held funds cannot be drawn;
  `false` return is a failure; claim to own address after unblock; failed claim reverts and keeps the balance;
  nothing to claim / second claim / other lender reverts (S-claim tests: `S-claim.md`);
  pool claim functions only via the manager; invalid pool; paused; deposit refund held in the pending pool;
  one claim pays both pools; cancel and `forceImmediateWithdrawal` stay strict.
- `ClaimableAssetsLowLevelTest` (same file): reverting token, 200 KB revert-data bomb (not copied), no-return
  token, short return data, asset without code, zero amount, single-frame out-of-gas reverts, below the gas floor
  reverts, a proxied token swept over caller gas limits 20k–400k (every call pays or reverts, none holds), a
  proxied token with a blocked recipient is held, claim failure.
- Fuzz suite: `test_regression_GL13_blockedRecipientDoesNotStopClearing`,
  `test_regression_GL13_blockedDepositRefundDoesNotStopClearing`; new handler `lpm_claimAssets` and
  properties GL-34 (held payouts backed) and the ghost accounting now counts held and claimed-away amounts as
  paid (GL-15, GL-23, interest credit).

## F3 — step 4 never pays more than step 3 accepted

**Defect.** Step 4 could pay or accept slightly more than step 3 accepted (rounding), on both the withdrawal and
the deposit side.

**Fix — withdrawals.** The per-priority running total that FV-01 introduced for the dust fallback is now a hard cap
for every request: if a request's asset value would cross the priority's step-3 amount, its shares are reduced to
`convertToShares(budget left)` (both conversions round down, so the payout is at most the budget left). The last
requests of the priority absorb the rounding; their unaccepted shares stay pending in the wNFT for the next
epoch. Step 3 produces withdrawal budgets per priority (over all tranches), not per tranche, so the cap is per
priority, which also bounds the batch total.

**Fix — deposits.** Exact, order-independent allocation per request group (request tranche, priority):
the request's total is `floor(A·(c+d)/T) − floor(A·c/T)` (A = group accepted, T = group requested, c = amount
already processed, d = this request), which telescopes to exactly A, is within one unit of pro-rata and never
exceeds d. That total is split over target tranches toward each tranche's pro-rata running target, with any
rounding remainder placed in the first tranche that still has room; no tranche ever exceeds its step-3 amount,
so at the end every tranche receives exactly its amount. A request is shorted by at most one unit in total
(refunded) and its per-tranche split is within a few units of pro-rata. The old full-acceptance branch is
subsumed (A = T accepts every request in full).

**Storage.** Two members appended to the `AcceptedRequestsExecutionEpoch` struct (stored only as a mapping value
in `PendingPool`, so existing members keep their slots): `depositAmountProcessed[trancheIndex][priority]` and
`depositAmountAccepted[trancheIndex][priority][targetTrancheIndex]`. No top-level variable added.

**ABI.** None.

**Tests.**
- `test/unit/core/ClearingStep4BudgetTest.sol`: `testFuzz_deposits_acceptExactlyStep3` (2000 runs; random
  groups, dust and large amounts, random step-3 split and batch sizes: per-tranche totals equal step 3 exactly,
  each request ≤ its amount and within one unit of pro-rata, refunded iff not fully accepted);
  `testFuzz_withdrawals_neverExceedBudget` (2000 runs; random prices, acceptance and price drift: paid ≤ budget,
  never more shares than pro-rata, dust-only shortfall without drift); fixed cases for full acceptance, the
  over-accept lead, nothing accepted, and price drift.
- Fuzz suite: `test_regression_GL14_drawSucceedsAfterStep4` (the draw of exactly what step 3 left now
  succeeds), `test_regression_property_GL15_step4WithinBudget`, `test_regression_GL18_step4WithinCash`, and new
  property GL-35 (step-4 accepted deposits equal the step-3 amount, measured from the pending total and refunds).
- Existing unit tests `ClearingTest.test_applyInterests` and `ClearingTest2` pinned the old round-up results to
  the wei; their tolerance for deposit-derived balances is widened to one asset unit (two for two balances in
  `ClearingTest`), with a comment.

## Decisions not in the brief

- Claims go through `LendingPoolManager` (like `claimRepaidLoss`) so the system pause applies; the pools'
  `claimAssets` are manager-only.
- One `claimAssets` call pays both the lending-pool and the pending-pool balances.
- A zero payout is skipped (no transfer, no hold).
- Withdrawals: step-4 payouts sum to at most the step-3 amount (short by rounding dust), not exactly equal; exact
  equality is not reachable with integer shares, and the low side is the safe one for the draw and the cash.
  Deposits match step 3 exactly.
- `forceAcceptWithdrawalRequest` inherits pay-or-hold because it shares `acceptWithdrawal`.
