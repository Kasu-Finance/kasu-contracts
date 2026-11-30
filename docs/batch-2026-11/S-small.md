# Batch 2026-11 — stage SMALL: access and isolation (F9, F17, lending pool registry, admin leads)

Branch `batch/s-small`, on top of `batch/2026-11` with stages CLEARING and K1 merged. Contracts touched:
`LendingPoolManager` (+ `ILendingPoolManager`), `KasuController` (+ `IKasuController`, new
`ILendingPoolRegistry`), `KasuPoolExternalTVL`, `SystemVariables`, `UserManager` (+ `IUserManager`, see
"Shared proxy-admin guard"), `Constants.sol`; new `src/shared/access/ProxyAdminOnly.sol`. Not touched:
`LendingPool`, `FixedTermDeposit`, `scripts/deploy_1.ts`.

## F9 — `repayOwedFunds` pulls from the caller only

**Fix.** Repayments are pulled from `msg.sender`. The three-argument signature is kept (off-chain callers use
it); the function reverts with `RepaymentAddressNotCaller(repaymentAddress, caller)` unless
`repaymentAddress == msg.sender`.

**Other pulls checked.** Every asset `transferFrom` in `src/` pulls from `msg.sender`. The remaining
non-caller `from` cases move tranche shares between Kasu's own contracts (`PendingPool._requestWithdrawal`,
`FixedTermDeposit._lockFixTermDeposit`, `LendingPool._applyFixedRateInterests`), behind
`LendingPoolTranche.transferFrom … onlyAllowed` with tranche `approve` disabled, or come from the fixed,
admin-configured KSU bonus source (`KSULocking._bonusKSU`). No change needed.

## F17 — external TVL is isolated per pool

**Fix.** Each pool's amount is capped at `MAX_EXTERNAL_TVL_PER_POOL = type(uint128).max` on every increase
(`mintExternalTVL`, `setExternalTVL`, `setExternalTVLBatch`); error `ExternalTVLAboveMaximum(pool, amount,
maximum)`. With fewer than `2^128` pools the shared ERC1155Supply total cannot overflow, so one pool's value
cannot affect updates for other pools. Decreases are never capped.

New `clearUnregisteredExternalTVL(pool)` (Kasu admin, `whenNotPaused`): burns the whole amount held under an
address that is not a registered lending pool (`PoolIsRegistered` otherwise) and emits `ExternalTVLSet(pool,
old, 0)`. Since pool roles now count only for registered pools, such an amount could otherwise never be
removed from `totalSupply()`.

**DefiLlama adapter.** No change: `externalTVLOfPool`, `poolId`, `balanceOf`, `totalSupply` and
`ExternalTVLSet` are unchanged.

**Pre-upgrade check (rollout scripts, every chain).** `KasuPoolExternalTVL.totalSupply()` must equal the sum of
`externalTVLOfPool(pool)` over the pools registered in `LendingPoolManager`, and every per-pool amount must be
at most `MAX_EXTERNAL_TVL_PER_POOL`. A difference is an amount under an address that is not a registered pool:
after the upgrade no funds manager can change it, it still counts in `totalSupply()` (and in the head-room the
cap relies on), and anything off-chain that reads `totalSupply()` would count it. If the check fails, add
`clearUnregisteredExternalTVL(<address>)` from the Kasu multisig to the batch, after the controller upgrade.

## Lending pool roles count for registered pools only

**Fix.** `KasuController` stores the lending pool registry (the `LendingPoolManager` proxy, whose
`isLendingPool(pool)` is true exactly for pools created through `createPool`), and `hasLendingPoolRole`
returns `hasRole(...) && registry.isLendingPool(pool)`. Every pool-scoped check goes through it
(`KasuAccessControllable.onlyLendingPoolRole/_checkLendingPoolRole` in `LendingPoolManager` and
`KasuPoolExternalTVL`, and the controller's own `onlyPoolAdminOrFactory`). The factory's grants during
`createPool` are unaffected (the factory role short-circuits; the manager registers the pool before
`createPool` returns). Until a registry is set, `hasLendingPoolRole` is false for every pool (fails closed).
`revokeLendingPoolRole` / `renounceLendingPoolRole` still act on the raw role.

**How the registry is set — never in a separate transaction:**
- Fresh deployment: `initialize(admin, factory, lendingPoolRegistry)` (new third argument). The manager proxy
  must exist first (its constructor takes the controller), which `deploy_1.ts` already does; its call needs
  the extra argument in the scripts pass.
- Live proxies (version 1): `initializeLendingPoolRegistry(lendingPoolRegistry)`, `reinitializer(2)` +
  `onlyProxyAdmin`, so it runs only inside `ProxyAdmin.upgradeAndCall(controllerProxy, newImpl,
  initializeLendingPoolRegistry(LPM proxy))`, whoever owns the ProxyAdmin. Nobody else can call it, and it
  runs once. If a chain's controller is not at version 1, the call reverts in the fork rehearsal.
- There is no setter afterwards; a set registry is never replaced.

**Self-check at set time.** The candidate must be a contract that answers `isLendingPool(controller)` with
`false` and `kasuController()` with this controller's address (new view on `LendingPoolManager`, returning its
immutable controller). A wrong address — another contract, a contract without these views, the manager of
another deployment — reverts with `InvalidLendingPoolRegistry` instead of disabling every pool role. Calls are
raw `staticcall`s reading at most 32 bytes. Ordering: the `LendingPoolManager` implementation that has
`kasuController()` must be live before the controller upgrade in the same batch.

**Rollout post-check.** `lendingPoolRegistry()` equals the chain's `LendingPoolManager` proxy, and
`hasLendingPoolRole(pool, role, safe)` is true for each live pool's manager / clearing Safes.

**Lite.** XDC AUDD and XDC USDC use the same contracts; same steps.

**Storage.** `KasuController` had no own state (OZ v5 upgradeable bases use ERC-7201 namespaces); the new
`_lendingPoolRegistry` takes slot 0. Baselines for `KasuController` and `KasuPoolExternalTVL` (from the
untouched 18bc1c4 sources) added to `test/storage-layout/18bc1c4/`; `scripts/storage/checkStorageLayout.js`
passes.

**Gas.** One extra `STATICCALL` per pool-role check, only when the raw role is held.

### Shared proxy-admin guard

The `onlyProxyAdmin` modifier and its error moved from `UserManager` into
`src/shared/access/ProxyAdminOnly.sol` (stateless abstract contract), now inherited by `UserManager` and
`KasuController`. `CallerNotProxyAdmin(address)` moved from `IUserManager` to `ProxyAdminOnly`; the selector
and `UserManager`'s ABI are unchanged, storage unchanged (checked by the layout script).

## Admin-action leads

| Lead | Decision |
|---|---|
| `updateLendingPoolWithdrawalConfiguration` had no `whenNotPaused` | **Done**, and on the three sibling fixed-term setters (`addLendingPoolTrancheFixedTermDeposit`, `updateLendingPoolTrancheFixedInterestStatus`, `updateFixedTermDepositAllowlist`), matching every other pool-manager setter. |
| `requestEpochsInAdvance` unbounded | **Done** in `LendingPoolManager` (the only caller): at most `MAX_WITHDRAWAL_REQUEST_EPOCHS_IN_ADVANCE = 52` (one year of weekly epochs; live configs use 1); error `WithdrawalRequestEpochsInAdvanceTooHigh(value, maximum)`. A window longer than a particular lock's term only removes that lock's priority withdrawal (the lock still ends at unlock): accepted pool-manager trust. |
| `SystemVariables.setMaxTrancheInterestRate` unbounded | **Done**: at most `INTEREST_RATE_FULL_PERCENT` (100 % per epoch), `InvalidConfiguration`. A sanity bound only, not a business limit (the default is 5 % per epoch). Mirrored in `test/shared/SystemVariablesTestable.sol`. |
| Target / minimum excess liquidity percentage | **Accepted.** Percentages of the owed amount, so above 100 % is legitimate; `minimum ≤ target` is enforced; an absurd value only affects that pool's own clearing and is reversible by the same pool manager. |
| Tranche ratios, `setFeeRates`, loyalty reward rates | Already bounded. |
| `KSULocking.addLockPeriod` multipliers | Not changed (locking stage). |
| Performance fee setter / cap | Not touched (next stage). |
| Interest-rate change delays | Delays, not rates; admin trust. |

## ABI changes

- `LendingPoolManager.repayOwedFunds`: same signature; reverts unless `repaymentAddress == msg.sender`.
- `LendingPoolManager.kasuController()` (new view). Errors `RepaymentAddressNotCaller(address,address)`,
  `WithdrawalRequestEpochsInAdvanceTooHigh(uint256,uint256)`. Fixed-term setters revert while paused.
- `KasuController.initialize(address,address,address)` replaces `initialize(address,address)` (only used at
  deployment); new `initializeLendingPoolRegistry(address)`, `lendingPoolRegistry()`, event
  `LendingPoolRegistrySet(address indexed)`, errors `LendingPoolRegistryAlreadySet(address)`,
  `InvalidLendingPoolRegistry(address)`, `CallerNotProxyAdmin(address)`; `hasLendingPoolRole` is false for
  unregistered pools.
- `KasuPoolExternalTVL`: `MAX_EXTERNAL_TVL_PER_POOL()`, `clearUnregisteredExternalTVL(address)`, errors
  `ExternalTVLAboveMaximum(address,uint256,uint256)`, `PoolIsRegistered(address)`.
- `SystemVariables.setMaxTrancheInterestRate`: reverts above `INTEREST_RATE_FULL_PERCENT`.

Nothing removed or renamed that the subgraph, SDK or backend read; regenerate SDK ABIs so the new errors decode.

## Off-chain changes required

- kasu-clearing "Repay owed funds" card: the "Repay From" field must be the connected account (prefill it and
  make it read-only, or drop it and pass the connected address); any other value reverts after the upgrade.
  Ship in the same release window; before the upgrade confirm per pool that the Safe that sends repayments
  holds the repayment asset.
- Deploy scripts (scripts pass): `KasuController.initialize` third argument; upgrade batches call
  `initializeLendingPoolRegistry` through `upgradeAndCall`, after the `LendingPoolManager` upgrade; the
  external-TVL pre-check above.

## Tests

`test/unit/core/AccessIsolationTest.sol` (22 tests + 3 inherited utility tests):
- F9: pulling from another account (with or without the role) reverts and leaves balance, allowance and owed
  amount unchanged; caller without the role reverts; the caller pays from itself.
- Registry: a raw role on an unregistered address authorises neither `hasLendingPoolRole`,
  `KasuPoolExternalTVL` nor `LendingPoolManager`; a pool admin of an unregistered key cannot grant; per-pool
  separation; a pool created after the registry gets its grants and manager calls. Through a real OZ 5.0.2
  `TransparentUpgradeableProxy` + `ProxyAdmin` on a version-1 controller (`test/shared/KasuControllerV1Harness.sol`):
  fails closed before the upgrade; the atomic `upgradeAndCall` sets it and keeps existing roles; carol, the
  Kasu admin and the ProxyAdmin owner calling directly get `CallerNotProxyAdmin`, the ProxyAdmin itself
  `ProxyDeniedAdminAccess`; a second upgrade cannot set it again (`InvalidInitialization`); an already-set
  registry is never replaced; an EOA, a contract without the views, another deployment's manager, a registry
  that claims the controller is a pool, and zero are all rejected, each attempt rolling back. Initialization
  with a wrong registry or zero reverts.
- F17: a pool cannot exceed the cap while another pool still increases to its own cap (set, mint, batch);
  burning and lowering at the cap; fuzz over two pools; an amount under an address that stops being a
  registered pool is cleared only by the Kasu admin, never for a registered pool.
- Admin leads: `requestEpochsInAdvance` 52 accepted, 53 and `uint128.max` rejected; the four fixed-term
  setters revert while paused and work after unpause.

`SystemVariablesMockTest.test_setMaxTrancheInterestRate_atMostFullPercent`. `UserActiveTrancheCountTest`
proxy-admin tests use the moved error. The fuzz suite has no repro for F9/F17; its setup passes the registry
to `initialize`, and its replays stay green.
