# Batch 2026-11, stage PRICEFIRST: the Base price contract, on its own, before the upgrade batch

Branch `batch/s-pricefirst` (from `batch/2026-11`). Base only; XDC is out of scope (it runs `KsuPriceLite`, unchanged).

## Why

The Base `KsuPrice` proxy runs a test implementation; this batch replaces it with the role-gated contract
`KsuPriceManual` (stage KSU, `S-ksu.md` §2), which has price bounds and roles.
This was planned as steps 11–12 of the large upgrade batch. Owner ruling: ship it on its own, first. The order is
fixed: **price contract first, then the upgrade batch.**

Owner rulings applied:

- keep today's price: the batch writes the constant `PINNED_KSU_PRICE` = 2e18 (`priceFixLib.ts`), and the builder
  refuses to build unless the proxy answers exactly that price;
- no account is granted `ROLE_KSU_PRICE_SETTER`, and the builders refuse to build while any account holds it. After the
  batch only the Kasu multisig changes the price.

## What the batch does

One Safe transaction from the Kasu multisig `0xC3128d734563E0d034d3ea177129657408C09D35`: two calls in one
MultiSendCallOnly (operation 1, DELEGATECALL to MultiSendCallOnly; S-final D-1 added the second call):

| # | To | Call |
|---|---|---|
| 1 | KsuPrice ProxyAdmin `0xc4B6a977013a5D07e249dc0307ECBbd1a03aFB9c` | `upgradeAndCall(KsuPrice 0x221a54CbbD5f490Bd8e77CF36acBA4B1304E5c1b, <KsuPriceManual implementation>, initializePrice(2000000000000000000))` |
| 2 | SystemVariables | `updateKsuEpochTokenPrice()` |

Selectors: `upgradeAndCall(address,address,bytes)` `0x9623609d`; `initializePrice(uint256)` `0x767707eb`.

Call 2 takes the execution epoch's price snapshot from the fixed contract in the same transaction, so no snapshot of
that epoch can come from the previous contract afterwards. If the snapshot was already taken this epoch, call 2 does
nothing (it never reverts), which is why the builder checks the snapshot first (below).

After it:

- nobody holds `ROLE_KSU_PRICE_SETTER`, so `setKsuTokenPrice` reverts for every caller;
- the Kasu multisig (`ROLE_KASU_ADMIN`) sets the price with `resetKsuTokenPrice`, to any value in `[1e12, 1e24]`;
- `initializePrice` can never run again (the initializer version is 1), and the bare implementation is disabled.

If a price source is decided later, a setter can be granted in its own Safe transaction. The contract then limits it
to one update a day and at most 20% of the current price.

Nothing else is upgraded. The rest of the system keeps running its live code, which only reads `ksuTokenPrice()`. The
weekly epoch calls (`SystemVariables.updateKsuEpochTokenPrice()`, `UserManager.batchCalculateUserLoyaltyLevels`) are
permissionless and need no role.

## Checks answered before building (live Base, read-only)

- **Proxy admin.** The proxy's ERC-1967 admin is `0xc4B6…FB9c`, an OZ v5 ProxyAdmin (`UPGRADE_INTERFACE_VERSION` =
  `5.0.0`) owned by the Safe.
- **Reset afterwards.** `resetKsuTokenPrice` needs `ROLE_KASU_ADMIN` (`0x00`), which the Safe holds on the live
  controller. `KsuPriceManual` checks roles with `controller.hasRole(bytes32,address)`, which the live controller
  answers. No controller upgrade is needed.
- **No setter.** `ROLE_KSU_PRICE_SETTER` (`0x6184ce43…6e51`) has no holder. The controller is not enumerable, so the
  builder replays every `RoleGranted`/`RoleRevoked` log for the role since the controller's deployment block, and
  calls `hasRole` for every account ever granted it.
- **Nothing else needs upgrading.** The batch touches only the price proxy.

## Storage layout

| Slot | `ManualKsuPrice` | `KsuPriceManual` | Live, before the batch |
|---|---|---|---|
| 0 | `_ksuTokenPrice` (uint256) | `_ksuTokenPrice` (uint256) | `2e18` (= `ksuTokenPrice()`) |
| 1 | — | `lastPriceUpdate` (uint256) | `0` |
| OZ v5 Initializable (`0xf0c57e16…c6a00`) | — | `_initialized`, `_initializing` | `0` |

Proof:

- `forge inspect ManualKsuPrice storageLayout`: one variable, `_ksuTokenPrice`, uint256, slot 0, offset 0.
  `forge inspect src/core/KsuPriceManual.sol:KsuPriceManual storageLayout`: `_ksuTokenPrice` uint256 slot 0 offset 0,
  `lastPriceUpdate` uint256 slot 1 offset 0. Initializable state is in the OZ v5 namespaced slot, outside the linear
  layout; `_controller` is an immutable (code, not storage).
- The pre-fix implementation's code hash is pinned in `priceFixLib.ts`. Its runtime code reads and writes storage only
  at slot `0x00` and makes no external call. The builder refuses any other code at the live implementation.
- `cast storage` on the live proxy: slot 0 = `0x…1bc16d674ec80000` (2e18), slot 1 = 0, the Initializable slot = 0.
  The builder re-reads all three at build time and refuses if slot 0 is not the price answered or the other two are
  not zero. The fork test reads them before and after the batch. After it, slot 0 is 2e18, slot 1 is
  `lastPriceUpdate` (the execution time) and the initializer version is 1.

## Owner steps

1. Deploy the implementation (owner's key; anyone may deploy it, it is inert until the Safe points the proxy at it):
   `ROLLOUT_PRICE_FIX=1 npx hardhat --network base run scripts/rollout/deployImplementations.ts`.
   It deploys `KsuPriceManual(<KasuController>)` and checks it against the source compiled here (bytecode with metadata
   and immutables masked, and the controller immutable). Only then does it write
   `scripts/rollout/out/base-price-fix-implementations.json`.
2. Build the batch: `npx hardhat --network base run scripts/rollout/buildPriceFixBatch.ts`. The RPC must serve
   `eth_getLogs` from the controller's deployment block. The scan uses 10,000-block windows by default (about 4,500
   requests on Base today); with an RPC that serves wider ranges, set `LOG_CHUNK` (for example `LOG_CHUNK=5000000`).
   It writes `base-price-fix.safe.json`, `.summary.txt` and
   `.inputs.json` in `scripts/rollout/out/`, and refuses unless every check holds:
   - the proxy runs the expected pre-fix contract (exact code hash), is uninitialized, slot 0 = the price it answers,
     slot 1 = 0;
   - the proxy answers exactly 2e18;
   - the ProxyAdmin is OZ v5 and owned by the Safe;
   - the implementation is `KsuPriceManual` as compiled here with the live controller;
   - the Safe holds `ROLE_KASU_ADMIN`;
   - no account holds `ROLE_KSU_PRICE_SETTER`;
   - each call succeeds as an `eth_call` from the Safe now;
   - **the epoch snapshot (D-1).** If the current epoch's snapshot is not taken yet, call 2 takes it: fine. If it is
     taken at 2e18: fine (call 2 changes nothing). If it is taken at any other price, the builder refuses and prints
     the remedy: wait for the next epoch boundary (it prints the time) and rebuild; or, to run the price fix anyway in
     this epoch, rebuild with `PRICE_FIX_ACCEPT_SNAPSHOT_EPOCH=<that epoch number>`. That acknowledgement counts for
     that one epoch only, and the upgrade batch still cannot run until the next epoch (its builder and its guard refuse
     a wrong snapshot of the execution epoch).
3. Check: run the rehearsal on a fork of the current block,
   `npx ts-node scripts/rollout/rehearsePriceFix.ts` (forks `ROLLOUT_FORK_SOURCE_URL`, else `BASE_RPC_URL`, else the public
   Base RPC; `ROLLOUT_FORK_PORT` sets the anvil port). Read the summary: two calls in one MultiSend, the price
   written, the MultiSend payload hash, the safeTxHash. The rehearsal fails unless, after execution, the price
   contract answers 2e18 and the epoch's snapshot exists and is 2e18; a build that acknowledged a different snapshot
   of exactly this epoch (recorded in `base-price-fix.inputs.json`) passes with that snapshot, and the rehearsal
   prints that the upgrade batch waits for the next epoch boundary. The MultiSendCallOnly it uses must carry the
   pinned runtime code (also for a `ROLLOUT_MULTISEND_CALL_ONLY` override).
4. Sign: load `base-price-fix.safe.json` in the Safe Transaction Builder. It holds two transactions, so the Safe
   executes them through MultiSendCallOnly (operation 1). The device must show the summary's safeTxHash for the Safe's
   next nonce (`SAFE_NONCE` overrides). A different hash: do not sign.
5. Right after execution, check: `SystemVariables.priceUpdateEpoch()` = `currentEpochNumber()` and
   `ksuEpochTokenPrice()` = 2e18.
6. Afterwards: the upgrade batch is built as in `S-rollout.md`; its builder now requires this state, and refuses
   while the current epoch's snapshot holds a price other than the fixed one. Executing the price fix in an earlier
   epoch than the upgrade batch is the simplest order; executing both in the same epoch is fine when the price fix's
   call 2 took the snapshot.

## Undoing it

Moving the proxy back to the previous contract is not an option. The control is `KsuPrice.resetKsuTokenPrice(price)`
from the Kasu multisig, to any value in `[1e12, 1e24]`.

## The upgrade batch after this one

- `KsuPrice` is no longer an upgrade target on Base, and its implementation is no longer deployed with the others. It is
  listed in `PRE_UPGRADED` (`upgradeBatchLib.ts`): the bytecode-baseline rule accepts it as changed because an earlier
  batch upgrades it, and refuses it on the target or unchanged lists.
- The builder (`checkPriceFixed` in `chainState.ts`) requires:
  - the live implementation is `KsuPriceManual` as compiled here, with the controller immutable;
  - the initializer version is 1;
  - the price is within bounds;
  - no account holds `ROLE_KSU_PRICE_SETTER` (the same log scan).

  `KSU_LAUNCH_PRICE` and `KSU_PRICE_SETTER` are gone.
- Steps 11–12 are removed, and `checkOrder` rejects them if they reappear. The guard's end-state checks stay, with no
  contract change:
  - the price equals the price read at the build block and lies within bounds (`checkAfter`);
  - every Base part, including the split's part 1, probes `MAX_KSU_PRICE() = 1e24` (the proxy runs `KsuPriceManual`).

  No check requires a setter holder.
- With no setter, only a Kasu multisig reset can change the price between the build and the execution. Such a reset
  makes the post-check revert the batch: rebuild then.
- The upgrade-batch rehearsal applies the price fix on its fork first when the fork still runs the pre-fix contract.
- The old path (price upgraded inside the big batch) is removed, not kept as an alternative.

## Rehearsal

The run below predates S-final (one direct call, no snapshot call); S-final records its own rehearsal.

`npx ts-node scripts/rollout/rehearsePriceFix.ts`, run 2026-11-20 on an anvil fork of Base at block 60098337 (an
archive RPC from the environment):

- `KsuPriceManual` was deployed on the fork at `0xA16171eEA9291700b843D82B29911804f5d8215d` (anvil account 0, so the
  address depends on the nonce; the real address is the owner's). Its constructor argument is the KasuController
  `0xb0D7…2868`, and the bytecode and immutable check passed.
- The builder passed every check and wrote one direct call:
  - Safe 1.3.0, nonce 25;
  - safeTxHash `0x8c92c7f789e58a9785fe0952623ca72802298c5f89ede204de64b8a66fd13849`;
  - to the ProxyAdmin `0xc4B6…FB9c`, operation 0;
  - data keccak `0xc290600a8edbcec781177e27d58eafcb7e9ae5137b1b905049377b627fb17d3b`.

  Facts it read: `ROLE_KSU_PRICE_SETTER` has never been granted since the controller's deployment block 15486216;
  the epoch snapshot was 2e18 at epoch 128 (the current epoch).
- It was executed through the real Safe: the threshold owners call `approveHash`, then `execTransaction` (CALL). The
  Safe emitted `ExecutionSuccess`; gas used 143,312 (estimate 147,046). The Safe's `getTransactionHash` equals the
  builder's safeTxHash.
- `PriceFixForkTest`, 6 of 6 passed:
  - `implementationAndPriceKept`: the slot now holds the new implementation, and held the previous contract before;
    the price is 2e18 before and after;
  - `storageLayout`: before, slot 0 = 2e18, slot 1 = 0, Initializable = 0; after, slot 0 = 2e18, slot 1 =
    `lastPriceUpdate` > 0, version 1;
  - `nobodyCanSetPrice`: the Safe holds no setter role; an outsider and the Safe both revert
    `AccessControlUnauthorizedAccount`, right after the batch and one day later;
  - `onlySafeResets`: an outsider cannot reset; the Safe resets to 10× and back, and a reset to 0 reverts
    `KsuPriceOutOfRange`;
  - `initializePriceOnlyOnce`: `upgradeAndCall(…, initializePrice)` by the Safe, a direct call, and a call on the bare
    implementation all revert `InvalidInitialization`;
  - `epochSnapshotAndLoyaltyBatch`, on the live (not yet upgraded) SystemVariables and UserManager, all called by an
    arbitrary account:
    - at the next epoch, `updateKsuEpochTokenPrice()` snapshots 2e18 from the new contract;
    - a Safe reset inside the epoch leaves the snapshot alone;
    - in the clearing window, `batchCalculateUserLoyaltyLevels(500)` runs;
    - the following epoch snapshots the reset price.
- A separate fork check: after the Safe granted `ROLE_KSU_PRICE_SETTER` to one address on the fork, the builder refused
  ("ROLE_KSU_PRICE_SETTER is held by 0x…bEEF: no account may hold it") and wrote no file.

The rehearsal runs the fork tests on one thread. Parallel forge forks of the single local anvil stalled it until reads
timed out. That happened twice with the same batch result: the batch itself executed each time.

The full upgrade-batch rehearsal was not run here: it needs the share-return inputs and the owner's real implementation
set. Its code now applies the price fix on its fork first.

## Files

- `scripts/rollout/`:
  - `priceFixLib.ts`: pure logic (inputs, the pinned price, the step, the role-log replay, JSON, summary);
  - `buildPriceFixBatch.ts`: live checks and outputs;
  - `rehearsePriceFix.ts`;
  - `forkTools.ts`: fork helpers shared by both rehearsals, including the Safe execution of a MultiSend batch or a single
    direct call. It stops anvil with SIGKILL: anvil can ignore SIGTERM, and a live child kept the rehearsal from
    exiting. Both rehearsals run their fork suite on one thread;
  - `deployImplementations.ts`: `ROLLOUT_PRICE_FIX=1`; the fork signer only for a local node URL;
  - `chainState.ts`: `readPriceProxy`, `ksuPriceSetterHolders`, `checkPriceFixed`;
  - `upgradeBatchLib.ts`: `safeTxHash` takes the operation;
  - `buildUpgradeBatch.ts`, `rehearseUpgradeBatch.ts`.
- `test/fork/PriceFixFork.t.sol` (skipped without `FORK=1`); `test/fork/RolloutForkInvariants.t.sol` (the end state
  reads the build-time price).
- `test/scripts/priceFixBatch.test.ts`, `test/scripts/upgradeBatch.test.ts`.

No Solidity contract under `src/` changed; no ABI or storage change.

## Tests and checks

Run 2026-11-20 on this branch:

- `forge test` (default profile): 48 suites, 611 passed, 0 failed, 3 skipped. The skipped ones are the three fork
  suites, which need `FORK=1`: `PriceFixForkTest`, `RolloutForkInvariantsTest`, `K1ClearingUnderflowForkTest` (since renamed `ActiveTrancheMigrationForkTest`).
- `PriceFixForkTest` on the fork: 6 of 6 (above).
- `npm run test:scripts`: 68 passing, of which `priceFixBatch.test.ts` 10 and `upgradeBatch.test.ts` 33.
- `node scripts/storage/checkStorageLayout.js`: all 16 baseline contracts ok; `checkIdenticalLayout.js`: ok; their unit
  tests (`node --test`): 14 of 14.
- `forge fmt --check` on the changed Solidity files and `prettier --check` on the changed TypeScript: clean.
