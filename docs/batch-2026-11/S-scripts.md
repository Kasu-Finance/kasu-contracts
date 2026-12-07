# Stage S-scripts: deployment scripts are atomic and current

Scope: TypeScript only (`scripts/`, `test/scripts/`). No Solidity, no storage and no ABI change.

## 1. Every proxy initializes atomically

**Defect.** `deploy_1.ts` deployed proxies uninitialized and called `initialize` in later transactions. On a fresh
chain anyone could front-run an open `initialize` (controller admin, LendingPoolManager wiring, SystemVariables, ...).

**Fix.** Every initializable proxy is now created with its initializer in the proxy constructor
(`deployTransparentProxy(..., initializerArgs)`, the path added by the earlier stages). The circular references are
resolved from scripts alone by **address prediction**: a proxy made by the deployer EOA lives at
`CREATE(deployer, nonce)`, and the order of the deployer's transactions is fixed, so every address is known before the
first transaction (`scripts/_utils/deploymentPlan.ts`, `planAddresses`). Each step is two transactions
(implementation, proxy; a beacon is implementation, beacon). To keep the order fixed, `deployFactory` now always
sends its own implementation transaction on a new deployment (`redeployImplementation: 'always'`).
Before each step the script asserts the deployer nonce equals the plan, and after each step that the address equals the
prediction; any difference aborts the run. Nothing can be left open by an abort, because no proxy ever exists
uninitialized. Upgrade runs (`DEPLOY_UPDATES`, existing file) use the file's addresses and skip prediction.

**Controller / manager ordering constraint.** `KasuController.initialize(admin, factory, registry)` verifies that the
registry has code and answers `kasuController() == controller`; the `LendingPoolManager` implementation takes the
controller as an immutable. Resolution: the manager implementation and proxy are deployed first, built with the
controller's *predicted* address (the immutable only needs an address, not code); the controller proxy is deployed
next, at exactly that address, with the manager as registry. If the prediction were wrong, the controller's own
registry check (`kasuController() == address(this)`) reverts, so the failure is closed, not open. The same technique
closes the other cycles (LendingPoolManager <-> UserManager, FixedTermDeposit <-> ClearingCoordinator, manager <->
factory/allow list). No Solidity change was needed.

Order: KSU, USDC (local mock only), KSULocking, KsuPrice, SystemVariables (reads the price while initializing),
FixedTermDeposit, UserLoyaltyRewards, Swapper, LendingPoolManager, KasuController, UserManager, FeeManager,
KasuAllowList, ClearingCoordinator, AcceptedRequestsCalculation, beacons (LendingPool, PendingPool,
LendingPoolTranche), LendingPoolFactory, KSULockBonus, KasuPoolExternalTVL.

| Proxy | Initialization | Modes |
|---|---|---|
| KSU | `initialize(admin)` in constructor | full |
| USDC (MockUSDC) | `initialize()` in constructor | local only |
| KSULocking | `initialize(KSU, USDC)` in constructor | full (Lite has no initializer) |
| KsuPrice | full: `KsuPriceManual.initializePrice(price)` in constructor; Lite: `KsuPriceLite`, no initializer | both |
| SystemVariables | `initialize(setup)` in constructor | both |
| FixedTermDeposit | `initialize(LPM, ClearingCoordinator)` | both |
| UserLoyaltyRewards | full: `initialize(UserManager, true)`; Lite: none | both |
| LendingPoolManager | `initialize(factory, allowList, UserManager, ClearingCoordinator)` | both |
| KasuController | `initialize(admin, factory, LPM)` | both |
| UserManager / UserManagerLite | `initialize(LPM)` | both |
| KasuAllowList | `initialize(LPM, signer)` | both |
| KasuPoolExternalTVL | `initialize(baseURI)` | both |
| KSULockBonus | `initialize(KSULocking, KSU)` | full |
| Swapper, FeeManager, ClearingCoordinator, AcceptedRequestsCalculation, LendingPoolFactory | no initializer exists | both |
| Beacons LendingPool, PendingPool, LendingPoolTranche | implementations have `_disableInitializers`; the factory initializes each pool/tranche in the same transaction as it creates it | both |

Other deployment paths audited: `deploy_2.ts`, `deploy_3.ts` deploy nothing; `deployKasuToken.ts` (CREATE3, KASU is
not a proxy), `deployKycSigner.ts` (plain contract), `upgrade/*` (implementations only, no proxy).

Decisions not in the brief:
- `KSU_INITIAL_PRICE` is now **required** for a full deployment (local networks default to `0.1`). Without it the
  KsuPrice proxy would have been deployed without init data (initializer version 0, price 0).
- `DEPLOYMENT_MODE=full|lite` can now override the mode on local networks only (needed to run full mode locally;
  `getChainConfig`). Real chains cannot be overridden.
- Local runs need `WRAPPED_NATIVE_ADDRESS` (any non-zero address; it is only an immutable), as before.

## 2. Signatures are current

`deploy_1.ts` uses `KasuController.initialize(admin, factory, registry)`, `KsuPriceManual.initializePrice`,
`KSULockBonus.initialize` and `UserManager.initialize` in the proxy constructors. `npx hardhat compile` is clean and
`tsc --noEmit` reports no error in any file touched.

Full fresh deployments on a local hardhat node (`hardhat node`, `--network localhost`), both modes, each followed by
`deploy_2.ts`, `deploy_3.ts`, the smoke test and `admin/validateDeployment.ts` (explorer verification off):

```
lite: deploy_1 exit 0 ("Deployment state verified"), deploy_2 0, deploy_3 0
      validateDeployment: 14/14 state checks, "17 bytecode OK, 1 mismatch, 1 unknown, 0 state check failures"
full: deploy_1 exit 0, deploy_2 0, deploy_3 0
      validateDeployment: 20/20 state checks, "19 bytecode OK, 1 mismatch, 1 unknown, 0 state check failures"
      (KSU price set 0.1e18, KSULockBonus version 2, all other full-mode initializers version 1)
smoke: 2 failures in both modes, both local-environment artefacts (no pool admin multisig configured, and the local
       deployer is also the protocol fee receiver); every new state check passes.
```
The one bytecode mismatch and one unknown in `validateDeployment` are the local test contracts
(SystemVariablesTestable, MockUSDC), whose artifacts the production comparison does not know.

## 3. No test mock is ever deployed on a real chain

`MockUSDC` and `SystemVariablesTestable` are compiled from `test/shared/` by `hardhat.config.ts` for local use.
`scripts/_utils/testMockPolicy.ts` `assertTestMocksAllowed` runs in `deploy_1.ts` before any deployment and throws
for every network except `localhost` and `hardhat`, so `DEPLOY_MOCK_USDC=true` or
`DEPLOY_SYSTEM_VARIABLES_TESTABLE=true` cannot deploy a mock on a real chain. `ManualKsuPrice` (a test price contract) is
not compiled for scripts at all. The state checks also probe a live chain: `USDC.test_mock()` succeeding or
`SystemVariables.startClearing()` succeeding (eth_call) fails the check. Dev scripts under `scripts/dev` only attach
to existing mocks and already refuse non-local networks. Offline tests assert all of this, including that no script
deploys any contract whose source lives only under `test/`.

## 4. Post-deploy checks (`scripts/_utils/deploymentState.ts`)

Used by `deploy_1.ts` (fails the run), `admin/validateDeployment.ts` (new `STATE CHECKS` section, sets the exit code)
and `smokeTests/validateDeploymentComplete.ts` (rows in the global results): no proxy that has an initializer is at
version 0 (per mode table above); `KasuController.lendingPoolRegistry()` is the LendingPoolManager and the manager's
`kasuController()` is the controller; UserManager bound to the LendingPoolManager; KsuPrice is `KsuPriceManual` with a
price inside the range on full (probe `MAX_KSU_PRICE`, which the open mock lacks) or the zero-price Lite contract;
`ROLE_KASU_ADMIN` held by the expected admins and not by the forbidden ones (deployer, retired admins);
`ROLE_LENDING_POOL_FACTORY` on the factory; no test mock on a non-local chain.

## 5. Tests

`npm run test:scripts` (now compiles first): 25 passing (`test/scripts/deploymentPlan.test.ts`: nonce and address prediction, fail-closed
asserts, step ordering and required-initializer coverage in both modes, version-slot parsing, price resolution, mock
policy and source scans; plus the existing `kasuCreate3` tests).

## 6. Recovery, pinned nonces, wiring read-back

- **Failed run.** A fresh deployment marks its address book `in-progress` and `complete` at the end. On any failure the
  book is renamed `<network>-addresses.aborted-<block>.json` and the script prints what happened and what to do; a later
  run refuses a book that is still `in-progress` (or lacks the controller and manager) with a clear message, and replaces
  an empty one. Tests: `deploymentRecovery.test.ts`; also run end to end on a local node (abort, clean re-run, refusal).
- **Pinned nonces.** Every deployment transaction carries an explicit nonce (implementation `n`, proxy or beacon
  `n+1`), the deployer must have no pending transactions at the start, and nonce, pending nonce and predicted address are
  asserted before each send and the address again after it. A stray transaction makes the send fail with "nonce too low"
  before anything is deployed. Test: `pinnedNonce.test.ts` injects a transaction mid-run on the in-process hardhat
  network and checks that nothing exists at the planned or any shifted address.
- **Admin check.** The validators forbid `ROLE_KASU_ADMIN` for the phase-1 admin account (`ADMIN_ADDRESS`, else signer 1)
  that `deploy_3` revokes, plus the deployer and retired admins, never the multisig (`finalPhaseForbiddenAdmins`).
- **Wiring read-back** (`deploymentWiring.ts`, `wiringReader.ts`). For every proxy and beacon, each address-typed
  constructor immutable (read from the implementation code at the compiler's immutable offsets) must equal the
  deployment's own address for that role, and the values the initializers wrote (LendingPoolManager, FixedTermDeposit,
  KasuAllowList, UserManager, UserLoyaltyRewards, KSULocking by storage layout; KSULockBonus by getters) must too. Local
  runs: 66 checks (lite), 84 (full), all pass. It applies to any deployment, including one made by the earlier two-step
  script. Read-only against an existing address file (the file is never created or changed):
  `STATE_ONLY=true ADMIN_ADDRESS=0x... npx hardhat --network base run scripts/admin/validateDeployment.ts`.
  It reports a mismatch where an implementation's bytecode differs from the compiled artifact (for example an
  implementation not yet upgraded), so expect red there until the batch upgrade has landed.
- `KSU_INITIAL_PRICE` is range-checked (0.000001 to 1000000) before the first transaction.
