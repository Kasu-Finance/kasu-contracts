# Batch 2026-11, stage KSU — KASU token, price contract, locking fixes

Branch `batch/s-ksu` (from `batch/2026-11`). Items F10 (price part), F11, F14, F15, F16, plus the new
token and the token rewiring. Storage layout is append-only everywhere; slots below were checked
with `forge inspect <C> storageLayout`.

## 1. New token `src/token/KASU.sol`

- **What:** "Kasu" / "KASU" / 18 decimals. OpenZeppelin v5 `ERC20 + ERC20Permit + ERC20Burnable`, not
  upgradeable. `TOTAL_SUPPLY = 1,000,000,000e18` minted once in the constructor to `recipient` (zero
  reverts `ConfigurationAddressZero`). No owner, mint, pause, blacklist or votes. `KSU.sol` untouched.
- **Deployment:** `scripts/deploy/deployKasuToken.ts` deploys through CreateX
  `0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed`, `deployCreate3(salt, initCode)`. Only a minimal interface is
  vendored (`vendor/createx/ICreateX.sol`); no new dependency.
  - Pinned identity (`scripts/_utils/kasuCreate3.ts`): deployer `0x2e202f7A4D5F670D76921aA44B94940bAa87d8F9`,
    salt `0x2e202f7a4d5f670d76921aa44b94940baa87d8f90003004be37eb60b00000000`, expected address
    `0xCa506b64bD6bba01BA5f166B6d8DB99b8415ca50`. Choosing another mined pair is a change of these three
    constants together (the tests below then fail until the expected address matches).
  - Salt layout: deployer (20 bytes) ‖ `0x00` ‖ 11 mined bytes. The deployer prefix makes the salt
    permissioned (CreateX hashes it for any other sender, so it lands elsewhere). `0x00` keeps the chain id out
    of the guarded salt `keccak256(bytes32(deployer) ‖ salt)`, so the address is the same on every chain
    (`0x01` would bind it to one chain; `test_create3_chainBoundFlagWouldChangeTheAddress`).
  - **Must be identical on every chain:** the CreateX address, the deployer, the salt.
    **May differ:** the bytecode (e.g. a bridged implementation), the constructor arguments, the recipient.
  - **Key custody:** the deployer key decides what is deployed at this address on any chain where nothing is
    deployed there yet; it stays a high-value key until every target chain has its KASU.
  - Script checks, all before sending anything (also with `PREDICT_ONLY=true`): the pinned constants derive
    the pinned address; the signer is the pinned deployer (any other account is refused); CreateX has code on
    the chain; `CreateX.computeCreate3Address(guardedSalt)` equals the pinned address. Then a `staticCall` and
    the deployment must return it; afterwards metadata, `totalSupply == 1e27` and
    `balanceOf(recipient) == totalSupply` are asserted. If code already exists there, it only checks.
- **Storage/ABI:** new contract.
- **Tests:** `test/unit/token/KASUTest.sol` — metadata, exact supply to recipient, zero recipient, no
  mint/owner/pause/votes selectors, transfer, burn, burnFrom (allowance), permit + replay; CREATE3 through
  `test/shared/CreateXCreate3Mock.sol` (a test double of CreateX's guard + CREATE3 written from its docs —
  the real bytecode is not available offline): address equals the script's formula, does not depend on
  recipient, bytecode (a stand-in bridged contract) or chain id, another account cannot take it; the double
  etched at the real CreateX address deploys from the pinned deployer with the pinned salt to
  `0xCa506b64…ca50`. `test/scripts/kasuCreate3.test.ts` (`npm run test:scripts`) runs the script's own
  derivation and pins the same salt → address pair and the intermediate guarded salt.

## 2. Price contract (F10) `src/core/KsuPriceManual.sol`

- **Change:** the full deployment's price proxy runs a test implementation; the price-fix batch (`S-pricefirst.md`)
  replaces it with the role-gated contract below.
- **Fix:** `KsuPriceManual implements IKsuPrice`, price at slot 0 (same as the mock; upgrade in place keeps
  it), `lastPriceUpdate` appended at slot 1, controller as an immutable.
  It does **not** inherit `KasuAccessControllable`: that base has a 50-slot `__gap` that would take slot 0.
  Roles are checked against the controller directly.
  - `setKsuTokenPrice` — new role `ROLE_KSU_PRICE_SETTER` (`Roles.sol`). At most one update per
    `MIN_UPDATE_INTERVAL = 1 day`, each within ±`MAX_PRICE_CHANGE = 20%` of the current price, and inside
    the absolute range. Requires a set price.
  - `resetKsuTokenPrice` — `ROLE_KASU_ADMIN` (Kasu multisig), absolute range only: moves larger than the
    setter step. Restarts the setter's interval.
  - `initializePrice(price)` — `initializer`, callable only in the proxy constructor or by the proxy admin
    (i.e. inside `ProxyAdmin.upgradeAndCall`; same gate as `KSULockBonus.initialize`). Sets the price within
    the range and `lastPriceUpdate = now`. The upgrade of an existing proxy **must** use it, so whatever price
    the proxy held before the upgrade is overwritten in the same call and the setter cannot step from it in
    that block.
  - Range `[MIN_KSU_PRICE, MAX_KSU_PRICE] = [1e12, 1e24]` (0.000001 to 1,000,000 USD, 18 decimals); zero is
    impossible.
  - Why these bounds: a stolen setter key moves the price at most 20 %/day (≈ ×0.21 or ×3.6 in a week), so
    rewards cannot jump in one transaction and the multisig has days to revoke; the multisig keeps an escape
    hatch for real market moves. All constants: changing them needs an upgrade (no extra admin surface).
  - Role choice: `SystemVariables.updateKsuEpochTokenPrice()` (permissionless) only *reads*
    `ksuTokenPrice()`; no existing role fits the setter, so it is a new role. No account holds it (owner ruling,
    `S-pricefirst.md`); only the Kasu multisig moves the price, with `resetKsuTokenPrice`.
- **`deploy_1.ts`:** full mode deploys `KsuPriceManual(controller)` behind the `KsuPrice` proxy; with
  `KSU_INITIAL_PRICE` the proxy constructor runs `initializePrice` (unset → price 0 → no loyalty rewards, a
  warning is printed; the admin can `resetKsuTokenPrice` later). `hardhat.config.ts` no longer compiles
  `test/shared/ManualKsuPrice.sol`, so no script can get a factory for the mock;
  `validateDeployment.ts` now expects `KsuPriceManual` behind `KsuPrice` on full chains.
- **Why `src/core/KsuPrice.sol` is not used:** it reads a Chainsight oracle
  (`oracle.readAsUint256(sender)`) and needs a live KSU price feed. KSU has no market and no feed, and the
  deploy script never deployed it. It stays in the tree for when a feed
  exists (its decimals and update rate must be checked before it is used).
- **Storage/ABI:** price proxy slot 0 unchanged, slot 1 added. ABI: `setKsuTokenPrice(uint256)` kept (now
  role-gated), added `initializePrice`, `resetKsuTokenPrice`, `lastPriceUpdate`, constants, `KsuTokenPriceSet`
  event, 5 errors (incl. `OnlyProxyAdmin`). Initializable storage is namespaced (no slot clash).
- **Tests:** `test/unit/core/KsuPriceManualTest.sol` — an outsider sets 1 wei on the mock proxy, then
  `upgradeAndCall(initializePrice(2e18))` overwrites it and restarts the interval; setter right after the
  upgrade reverts; strangers and the Kasu admin cannot call `initializePrice`; only once; out-of-range price
  reverts the upgrade; fresh proxy with init data; implementation disabled; reset restarts the interval;
  setter role-gated; ±20 % accepted, +20 %+1 / −20 %−1 / 1 wei rejected; interval; admin without the setter
  role rejected; range on both paths; unset price; admin-only reset; fuzz that a setter update never leaves
  ±20 %.

## 3. Token rewiring

### (a) `KSULocking.migrateKsuToken(ERC20Permit)` — `reinitializer(2)`

- Callable only when `msg.sender == ERC1967Utils.getAdmin()`. A transparent proxy never forwards its admin's
  calls to the implementation, so this can only run inside `ProxyAdmin.upgradeAndCall`. Even the Kasu admin
  calling it directly reverts `OnlyProxyAdmin`.
- Superseded by stage LOCKSWITCH (`S-lockswitch.md`). The first version required rKSU supply 0, no fee
  eligibility and the pause, and left locks that minted 0 rKSU to an off-chain scan plus one `emergencyWithdraw`
  per lock in the batch. Now the switch is one call of constant cost that nobody outside can make fail: every lock
  open at the switch becomes a legacy lock, paid out only in the old token; rKSU minted before it counts for nothing;
  USDC fees accrued before it stay claimable. It reverts `KsuTokenMigrationNotAllowed` only for the same token or
  a proxy that already ran the new code (`lastActivatedDay` set). No scan, no per-lock call, no pause requirement.
- Added view `ksuToken()`.

### (b) `KSULockBonus`

- **Defect (F11):** the initializer was open and granted an unlimited allowance.
- **Fix:** `initialize(address ksuLocking, IERC20 ksuToken)` (same signature, now `reinitializer(2)`, so a
  proxy whose previous implementation was already initialized can still be initialized once) reverts
  `OnlyProxyAdmin`
  unless it runs in the proxy constructor (proxy has no code yet — fresh deployments pass init data, see
  `deploy_1.ts` / `deployFactory.ts` `initializerArgs`) or `msg.sender` is the proxy admin (live proxy,
  through `upgradeAndCall`). It no longer grants any allowance: it stores `ksuLocking` and `ksuToken`
  (slots 0 and 1; the contract had no state before). `sendBonus(requested)` — only `ksuLocking` — transfers
  `min(requested, balance)`. `KSULocking._bonusKSU` calls it and counts the KSU that actually arrived
  (balance difference, capped at the request); an unset bonus address or a zero request skips the call.
- **Tests:** `KSULockingBatchFixesTest` — anyone / the admin EOA cannot initialize a live proxy; a proxy
  whose old implementation a stranger initialized is still initialized by the batch `upgradeAndCall`, and
  never again;
  `upgradeAndCall` initializes once; constructor init works and blocks later calls; the implementation cannot
  be initialized; no allowance exists; exact pulls 10 → 5 → 0 as the balance runs out; `sendBonus` only from
  locking; unset bonus gives no bonus.

### (c) `UserLoyaltyRewards`

The token is a constructor immutable, so pointing at KASU is a new implementation built
with `UserLoyaltyRewards(ksuPriceProxy, KASU, controller)` and an upgrade of the proxy. Reward maths are
untouched (F12/F13 are a later stage). Superseded by stage REWARDS (`S-rewards.md`): rewards credited before the
switch are not carried over (the new code keeps its ledger in appended storage and never reads the old one), so
nothing is paid in KASU for them. Old KSU held by the contract is stranded (no withdraw function).

### Safe call sequence (for the batch builder)

All by the Kasu multisig (owner of every per-proxy ProxyAdmin, holder of `ROLE_KASU_ADMIN`). The KASU
address is known before it exists (pinned in the script).

The price contract is not part of this sequence: the Base `KsuPrice` proxy is moved to `KsuPriceManual` earlier, by
its own Safe transaction, and no account is granted `ROLE_KSU_PRICE_SETTER` (`S-pricefirst.md`).

Steps 2 and 3.1 below are superseded by stage LOCKSWITCH (`S-lockswitch.md`): no lock scan, no `emergencyWithdraw`
in the batch, and `migrateKsuToken` does not need the pause (the batch still runs paused for the other stages).

0. EOA, beforehand: deploy implementations `KSULockBonus()`, `KSULocking(controller)`,
   `UserLoyaltyRewards(ksuPriceProxy, KASU, controller)`. Read-only: the
   KSULocking proxy's initialized version is 1 (`reinitializer(2)` needs < 2); note `UserLoyaltyRewards`
   `totalUnclaimedRewards` for the owner.
1. Safe transaction: `KasuController.pause()`. From here no lock can be opened.
2. Off-chain, after 1 is final: the open-lock scan of §3a. Expected result: `totalSupply() == 0`,
   `eligibleRKSUForFees() == 0` and no lock with a remaining amount; any lock found goes into step 3.1.
3. One Safe MultiSend, **before KASU is deployed** (so no KASU allowance can exist on the bonus proxy), in
   this order:
   1. for each lock found in step 2: `KSULocking.emergencyWithdraw([{user, lockId, amount}], user)`
   2. `ProxyAdmin(KSULockBonus).upgradeAndCall(KSULockBonusProxy, newBonusImpl,
      initialize(KSULockingProxy, KASU))`
   3. `ProxyAdmin(KSULocking).upgradeAndCall(KSULockingProxy, newLockingImpl, migrateKsuToken(KASU))` —
      reverts unless paused and empty
   4. `KSULocking.setKSULockBonus(KSULockBonusProxy)` (no-op if already set)
   5. `ProxyAdmin(UserLoyaltyRewards).upgradeAndCall(ULRProxy, newULRImpl, "")`
   6. `KasuController.unpause()` — last; other stages' calls that need the system unpaused go after it
   Any failed check reverts the whole MultiSend; the system then stays paused until it is fixed.
4. KASU deployer EOA: `deployKasuToken.ts` with `KASU_RECIPIENT`.
5. Funding (recipient): KASU to `KSULockBonus` and `UserLoyaltyRewards` as decided.

Steps 3.2 and 3.3 do not call KASU, so they work before it exists. The new `KSULocking` calls
`sendBonus`, which only the new `KSULockBonus` has — keep 3.2 before 3.3. The pause stops the whole system
(lending pools too) between steps 1 and 3.6, so run 1–3 back to back.

## 4. F14 `lockWithPermit` front-run

- **Defect:** anyone can submit the user's permit first; the permit call then reverts and the user's lock
  reverts with it.
- **Fix:** `try permit(...) {} catch {}`, then `_lock` uses the allowance. If neither the permit nor an earlier
  approval gave enough allowance, the transfer reverts with the token's `ERC20InsufficientAllowance` — no new
  error needed. (The OpenZeppelin-recommended pattern.)
- **Tests:** front-run permit still locks; corrupted permit with no allowance reverts; permit below the amount
  reverts.

## 5. F15 reward-debt rounding

- **Defect:** accruals and debt both rounded down, so after balance changes the claims could exceed the USDC
  held by 1 unit per rounding event; the last `claimFees` reverted.
- **Fix:** reward debt `Math.mulDiv(..., Ceil)`; accruals round down; the active-share accrual saturates at 0
  (`accrued > debt ? accrued - debt : 0`), which also removes the legacy-debt underflow lead in `rewards`.
  Per emission, `Σ floor(user share) ≤ fees`; rounding dust stays in the contract.
- **Tests:** `testFuzz_F15_solvencyInvariant` (random locks, emissions, claims, unlocks, time; after every
  step `claimable + paid + held ≤ received` and `paid + balance == received`; at the end everyone claims);
  `test_F15_claimsNeverExceedFees_lastClaimerCanClaim`; fuzz suite: `test_regression_GL25_GL26_*` (both
  counterexamples now hold) and `testFuzz_GL25_GL26_ksuRounding` (the probe as a forge fuzz test).
  `LockingWorkflowTest.testCase1` expectations moved by 3–4 units per user in the protocol's favour; 9
  units of dust remain (asserted ≤ 10).

## 6. F16 fee capture by dust or late locks (owner ruling: the simple option)

- **Defect:** the fee index had no minimum and no time weight: a 20-wei lock that was the only eligible stake
  took the whole ecosystem fee; a lock made one block before `emitFees` took a full share of fees that
  accrued earlier.
- **Fix (constants, both justified below):**
  - `MIN_FEE_LOCK_RKSU = 1e18`: a lock earns fees only if it minted ≥ 1 rKSU (20 KSU for 30 days, 1 KSU for
    720 days). Its *fee shares* = its rKSU (reduced with partial unlocks); a smaller lock has 0 fee shares
    (it still gets rKSU for loyalty). 1 rKSU is the fuzz property's dust line (GL-27) and is far below any
    real lock.
  - `FEE_WARMUP_PERIOD = 7 days`: a lock's fee shares become active at the first day boundary ≥ lock + 7
    days. Epochs are weekly and fees are emitted at clearing, so a lock must exist for a full epoch before it
    shares a fee.
  - Fee shares maturing on the same day sit in one day bucket. Each mutative call first activates the
    buckets of the days that passed, recording the fee index for each non-empty day; users settle lazily
    from that index. Gas: at most `MAX_ACTIVATION_DAYS = 90` days per call (~200 k gas worst case, ~7 days
    normally); `activateMaturedFeeShares()` lets anyone catch up after a long idle period. A user's own
    warming list holds at most one entry per maturity day (≤ ~9 entries). Buckets cannot be spammed: only a
    lock adds one, and every lock call first activates the days that passed, so non-empty unactivated
    buckets span at most ~8 days.
  - Superseded by stage REFIX (`S-refix.md`, REFIX-4): when active fee shares are below 1 rKSU, `emitFees`
    reverts `NoEligibleFeeRecipients` and the FeeManager, which checks the same rule (`canDistributeFees`)
    after activating matured shares, keeps the ecosystem fee as a protocol fee. Nothing is held; the
    `undistributedFees` variable and the `FeesHeld` event of the first version (which held the fee and paid it to
    the next lock to become active, letting a warming lock capture it) are deleted.
  - Semantics change: `eligibleRKSUForFees` is now the fee shares (active + warming, dust excluded) of
    fee-enabled users, not their rKSU balance (the FeeManager no longer reads it; see REFIX-4). Fuzz property GL-29
    is redefined accordingly: `eligibleRKSUForFees == Σ_enabled (active + warming)`, `≤ Σ_enabled rKSU`,
    `activeFeeShares == Σ_enabled active` once activation has caught up, and
    `Σ rewards ≤ USDC held`.
  - `FeesEmitted(amount)` reports the amount received and distributed.
  - Enable/disable: shares follow the flag; re-enabling after maturity counts at once, without back pay;
    enabling during warm-up waits for maturity. Emergency withdrawal of a warming lock removes its warming
    shares.
- **Storage:** appended after `isFeeRecipientEnabled` (slot 62): `activeFeeShares` 63,
  `lastActivatedDay` 64, `_maturingFeeShares` 65, `_accumulatedRewardsPerShareAtDay` 66,
  `_userActiveFeeShares` 67, `_userWarmingDays` 68, `_userWarmingFeeShares` 69, `_lockFeeShares` 70 (stage REFIX
  deleted the never-deployed `undistributedFees` that sat at 63).
  Locks made before this implementation have no fee shares; the migration requires that none exist.
- **Tests:** fuzz suite `test_regression_GL27_dustLockGetsNoFees` (the old repro: no fee reaches the dust
  lock) (the held-fee regression and unit tests were replaced in stage REFIX); unit: dust lock has no shares
  and alone cannot receive an emission; dust next to a real lock gets nothing; 1 rKSU boundary; lock one block
  before emission takes nothing; exact activation second; partial unlock; emergency withdrawal of a warming lock; disable/enable during and after
  warm-up; 400-day idle with capped activation; `rewards()` view equals the claim. Existing tests that emit
  right after locking now warm up first (`_warmUpLocks()`); `PerformanceFeeTest` asserts that Bob's 6-day-old
  lock gets no share of that clearing.

## ABI changes (all additive except semantics noted)

- `KSULocking`: + `migrateKsuToken` (no pause requirement since S-lockswitch), `ksuToken`, `userFeeShares`, `lockFeeShares`,
  `activateMaturedFeeShares`, `activeFeeShares`, `lastActivatedDay`,
  `MIN_FEE_LOCK_RKSU`, `FEE_WARMUP_PERIOD`, `MAX_ACTIVATION_DAYS`. `IKSULocking` + event
  `KsuTokenMigrated`, errors `OnlyProxyAdmin`, `KsuTokenMigrationNotAllowed`. Changed meaning:
  `eligibleRKSUForFees` (fee shares), `rewards` (warm-up, rounding).
- `KSULockBonus`: + `sendBonus`, `ksuLocking`, `ksuToken`, `IKSULockBonus` errors; no allowance any more;
  `initialize` is `reinitializer(2)`.
- `KsuPriceManual`: new (see §2). `Roles.sol`: + `ROLE_KSU_PRICE_SETTER`.
- `KASU`: new.

## Decisions not in the brief

- Fee eligibility is per lock and by day buckets (not per epoch), so `KSULocking` needs no `SystemVariables`
  dependency and no constructor change.
- `KsuPriceManual` does not use `KasuAccessControllable` (storage gap at slot 0).
- `deploy_1.ts` initializes `KSULockBonus` atomically and only in full mode (Lite has no token to give).
  Full mode still deploys the old upgradeable `KSU` for a fresh chain; a new full chain would need KASU
  wired in instead (outside this stage).
- Deployment scripts (`deploy_1.ts`, `deployKasuToken.ts`) were not run (no network). `hardhat compile`
  (cached solc) and `tsc --noEmit` pass for every touched script; the remaining `tsc` errors are older ones in
  untouched files.
- `test_F16_warmupBoundary_*` uses explicit times: under `via_ir` a test function can read a cached
  `block.timestamp` after `vm.warp`.
