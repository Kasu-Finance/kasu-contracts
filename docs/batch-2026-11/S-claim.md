# Batch 2026-11 — stage CLAIM (who can receive held assets)

Branch `batch/s-claim`, on top of `batch/2026-11`. Contracts touched: `LendingPoolManager`, `ILendingPoolManager`;
NatSpec only in `LendingPool`, `PendingPool`, `IClaimableAssets`. Background: `S-clearing.md` (F2, held payouts) and
`S-refix.md` (REFIX-1, held payouts backed by cash).

## Owner ruling

1. A lender claims held assets to its own address only.
2. Only the Kasu multisig can pay a lender's held assets to another address.

## Change

**Before.** `LendingPoolManager.claimAssets(lendingPool, recipient)` paid the caller's held balances to any recipient
the caller named.

**After.**

- `claimAssets(address lendingPool) returns (uint256 claimedAmount)` — `whenNotPaused`, `validLendingPool`. Pays the
  caller's held withdrawal payouts (lending pool) and held deposit refunds (pending pool) to the caller. Reverts with
  `NoAssetsToClaim(lendingPool, caller)` if nothing is held. There is no lender entry point that takes a recipient.
- `redirectHeldAssets(address lendingPool, address user, address recipient) returns (uint256 redirectedAmount)` —
  `whenNotPaused`, `onlyAdmin` (`ROLE_KASU_ADMIN`), `validLendingPool`. Pays both held balances of `user` to
  `recipient`, clears them, and emits `HeldAssetsRedirected(lendingPool, user, recipient, amount)` from the manager.
  Checks, in order and before any state change: `ConfigurationAddressZero()` for a zero recipient;
  `InvalidHeldAssetsRecipient(lendingPool, recipient)` if the recipient is a protocol contract (list under
  Decisions); `NoAssetsToClaim(lendingPool, user)` if nothing is
  held.
- Both go through one private helper (`_payHeldAssets`), which calls the unchanged pool functions
  `LendingPool.claimAssets(user, recipient)` / `PendingPool.claimAssets(user, recipient)` (`onlyLendingPoolManager`).
  Those keep emitting `HeldAssetsClaimed(user, recipient, amount)` per pool, with the same checks-effects-interactions
  order and the same strict transfer: a failed transfer reverts and keeps the balance.

**Who holds `ROLE_KASU_ADMIN`.** `ROLE_KASU_ADMIN` is `0x00`, the controller's default admin role, checked with
`hasRole` (`onlyAdmin`, the modifier other Kasu-admin functions use, e.g.
`updateTrancheInterestRateChangeEpochDelay`, `KasuController.pause`). Pool roles are per-pool derived roles
(`hasLendingPoolRole`) and never imply it. `deploy_2.ts` grants it to `chains.ts` `kasuMultisig`, `deploy_3.ts`
revokes it from the deployer, and the smoke test `validateDeploymentComplete.ts` checks both. The pool admin and pool
manager multisigs hold only pool-level roles.

## Decisions

- **Separate manager event.** The pools' `HeldAssetsClaimed(user, recipient, amount)` shows `recipient != user` on a
  redirect, but it comes from the pool and does not say the Kasu admin moved the funds, and a redirect to the user's own
  address would look like a claim. `HeldAssetsRedirected` is emitted by the manager only on the admin path, once per
  call with the total, so monitoring can alert on it directly.
- **Paused.** The redirect is `whenNotPaused`, like the claim: the pause stops every asset movement through the
  manager, and nothing about a redirect needs to run during a pause (the balance stays held and backed).
- **Nothing held.** The redirect reverts with `NoAssetsToClaim`, like the lender's claim at the manager. A Safe
  transaction that names the wrong lender or pool then fails visibly instead of succeeding with no effect. (The pool
  functions still return 0 when nothing is held; only the manager reverts.)
- **Recipient = the user.** Allowed; it equals the user's own claim, for when the asset unblocks the user.
- **Recipient = a protocol contract: rejected** (coordinator ruling). Rejected recipients: the lending pool
  manager, the fixed term deposit contract, the clearing coordinator, any registered lending pool, and the pending
  pool and tranches of the pool the assets are held in. The free-cash accounting would stay consistent (the held
  total drops by exactly the amount paid; the receiving contract's cash would simply exceed its books), but the
  assets would be stranded there. Not covered: the pending pool and tranches of another pool, because the manager
  keeps no reverse lookup from those addresses to their pool and a probe of an arbitrary recipient is not a cheap,
  reliable check. The Safe transaction must still be reviewed for the recipient.

## Storage

None. No state variable added, removed or moved in any contract.

## ABI change — action for off-chain teams (subgraph, SDK, apps, backend)

The claim path ships in this batch for the first time, so no deployed contract changes; the change is against the
earlier batch stages.

- **Removed:** `LendingPoolManager.claimAssets(address lendingPool, address recipient)` (selector of
  `claimAssets(address,address)`).
- **Added:** `LendingPoolManager.claimAssets(address lendingPool) returns (uint256)`. Apps call it with the pool only;
  funds go to the connected wallet. Do not offer a recipient field.
- **Added:** `LendingPoolManager.redirectHeldAssets(address lendingPool, address user, address recipient)
  returns (uint256)` — Kasu multisig only (a Safe transaction, not an app action).
- **Added event:** `LendingPoolManager.HeldAssetsRedirected(address indexed lendingPool, address indexed user,
  address indexed recipient, uint256 amount)`. The subgraph should index it next to the pools'
  `HeldAssetsClaimed`; the backend should alert on it.
- **Unchanged:** `userClaimableAssets(lendingPool, user)`, the pools' `claimableAssets`, `totalClaimableAssets`,
  `AssetsHeldForClaim`, `HeldAssetsClaimed`, error `NoAssetsToClaim(address,address)`.
- **Added error:** `LendingPoolManager.InvalidHeldAssetsRecipient(address lendingPool, address recipient)`, selector
  `0xd53befa5` (added to `docs/KasuErrorCodes.json`).

## Tests

`test/unit/core/ClearingClaimableAssetsTest.sol`:

- Lender claim: `test_claim_toOwnAddressAfterUnblock`; `test_claim_lenderCannotNameRecipient` (a call with the old
  two-argument selector reverts and pays nobody; the claim pays the caller); existing failed-transfer, nothing to
  claim, second claim, invalid pool, paused, both-pools, pending-refund tests moved to the one-argument claim.
- Redirect: `test_redirect_kasuAdminPaysBothBalancesToRecipient` (both balances paid, both cleared, both totals and
  `availableFunds` right, events `HeldAssetsClaimed` ×2 and `HeldAssetsRedirected`);
  `test_redirect_onlyTheNamedLender`; `test_redirect_notKasuAdminReverts` (pool admin, pool manager, pool funds
  manager, the lender, another lender, a random address); `test_redirect_poolRolesAreNotKasuAdmin`;
  `test_redirect_zeroRecipientReverts`; `test_redirect_nothingHeldReverts`; `test_redirect_invalidLendingPoolReverts`;
  `test_redirect_whenPausedReverts`; `test_redirect_failedTransferRevertsAndKeepsBalance`;
  `test_redirect_toTheUserItself`; `test_pendingPool_heldRefundTotal` (now redirects).
- Atomicity: `test_claim_partialFailureRevertsWhole`, `test_redirect_partialFailureRevertsWhole` — the lending-pool
  part pays and the pending-pool part reverts; the whole call reverts, both balances, totals and cash unchanged.
- `test_claim_poolFunctionsOnlyLendingPoolManager` pins `OnlyLendingPoolManager()` for the pool functions.
- End to end: `test_redirect_blockedLenderEndToEnd` — the payout fails in clearing and is held, the lender's own claim
  still reverts on the blocked transfer, the Kasu admin redirects to a fresh address, which is paid; the pool ends
  empty with nothing held.
- Protocol-contract recipients: `test_redirect_toProtocolContractReverts` — the lending pool, the pending pool, the
  manager, the fixed term deposit contract, the clearing coordinator and each of the three tranches revert with
  `InvalidHeldAssetsRecipient`; `test_redirect_toAnotherRegisteredLendingPoolReverts` — another registered pool too; both held balances, both totals
  and both cash balances are unchanged; a valid recipient works afterwards. `test_redirect_recipientChecksOrder` —
  with nothing held the recipient checks still fire first, the zero check before the others.

Fuzz suite (`test/fizz`): handler `lpm_claimAssets(actorSeed)` claims to the actor only and asserts the actor received
exactly the held amount and the outside sink nothing; new handler `lpm_redirectHeldAssets(actorSeed)` (the fuzz
contract holds `ROLE_KASU_ADMIN`) pays to the outside sink and feeds the claimed-away ghosts; new handler
`lpm_redirectHeldAssetsAsLender` asserts a lender's redirect never succeeds and moves nothing; new handler
`lpm_redirectHeldAssetsToProtocol` asserts a redirect to the pool, pending pool, a tranche, the manager, the fixed
term deposit contract or the clearing coordinator never succeeds and moves nothing.
`test_regression_GL13_blockedRecipientDoesNotStopClearing` now checks the blocked lender's own claim reverts, another
lender cannot redirect, the Kasu admin cannot redirect to any protocol contract, and the Kasu admin's redirect pays
the sink.
