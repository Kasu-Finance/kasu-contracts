/**
 * Read-back after the pool batches A–C of an extra Base stack (base-eurc, base-usdt). Per plan pool, on the stack's
 * own KasuController from its address book (proved on chain to be the stack's): hasLendingPoolRole for every expected
 * grant (pool admin Safe: ROLE_POOL_ADMIN, ROLE_POOL_CLEARING_MANAGER; pool manager Safe: ROLE_POOL_MANAGER,
 * ROLE_POOL_FUNDS_MANAGER), and no other holder of a pool role or a global role, from the controller's events since the
 * stack's deployment (LOG_CHUNK: blocks per eth_getLogs, default 10000; a failed or incomplete read fails the check);
 * on the pool: everything batch A set (draw recipient, tranche ratios, rates and limits, ...); on FixedTermDeposit: the
 * config count moved by exactly the plan's configs (the count before comes from <network>-batch-C.counts.json, else
 * 0), each config's tranche, rate, lock and whitelist flag, and every allowlist entry. Also requires the pool in
 * chains.ts lendingPoolAddresses so the smoke test validates its roles (on a local fork FORK_LENDING_POOL_ADDRESSES
 * counts too). Any miss = exit 1. Sends nothing.
 *
 *   USDT_POOL_PLAN=<plan.json> npx hardhat --network base-usdt run scripts/smokeTests/checkPoolSetup.ts
 *   EURC_POOL_PLAN=<plan.json> npx hardhat --network base-eurc run scripts/smokeTests/checkEurcPoolSetup.ts
 */
import fs from 'fs';
import path from 'path';
import hre from 'hardhat';
import { Contract, getAddress } from 'ethers';
import { bookAddress, checkPoolState, expectedPoolRoles, PoolConfigState, PoolState, ROLE, roleKey } from '../deploy/poolBatchLib';
import { poolsToCheck } from '../_utils/forkPools';
import { assertStackIdentity, loadPoolBatchContext, PoolBatchContext } from '../deploy/poolBatchContext';
import { checkRoleHolders, ExpectedHolder, GLOBAL_ROLE, poolRoleId, replayRoles } from '../deploy/roleHolders';
import { getLogsInWindows } from '../recovery/k1/logWindows';

const POOL_ABI = [
    'function name() view returns (string)',
    'function symbol() view returns (string)',
    'function poolConfiguration() view returns (((uint256 ratio,uint256 interestRate,uint256 minDepositAmount,uint256 maxDepositAmount)[] tranches, address drawRecipient, uint256 desiredDrawAmount, uint256 trancheInterestChangeEpochDelay, uint256 targetExcessLiquidityPercentage, uint256 minimumExcessLiquidityPercentage))',
];

async function readPoolConfig(pool: string): Promise<PoolConfigState> {
    const c = new Contract(pool, POOL_ABI, hre.ethers.provider);
    const cfg = await c.poolConfiguration();
    return {
        poolName: await c.name(),
        poolSymbol: await c.symbol(),
        drawRecipient: cfg.drawRecipient,
        desiredDrawAmount: cfg.desiredDrawAmount,
        targetExcessLiquidityPercentage: cfg.targetExcessLiquidityPercentage,
        minExcessLiquidityPercentage: cfg.minimumExcessLiquidityPercentage,
        tranches: cfg.tranches,
    };
}

/** Role holders the plan and chains.ts do not know, over the plan's pools and every global role. */
async function checkHolders(ctx: PoolBatchContext, controller: string): Promise<string[]> {
    const { cfg, safes, book } = ctx;
    const startBlock = Number(book.startBlock);
    if (!(startBlock > 0)) throw new Error(`no startBlock in the ${ctx.stack.network} address book: cannot read the role events`);
    const latest = await hre.ethers.provider.getBlockNumber();
    const logs = await getLogsInWindows(
        (fromBlock, toBlock) => hre.ethers.provider.getLogs({ address: controller, fromBlock, toBlock }),
        startBlock + 1, // the book's startBlock is the head before deploy_1's first transaction
        latest,
        Number(process.env.LOG_CHUNK ?? 10_000),
    );
    const pools = ctx.plan.pools.flatMap((p) => (p.address ? [getAddress(p.address)] : []));
    const entries = replayRoles(logs, pools);
    const expected: ExpectedHolder[] = [
        { roleId: GLOBAL_ROLE.ROLE_KASU_ADMIN, account: cfg.kasuMultisig },
        { roleId: GLOBAL_ROLE.ROLE_LENDING_POOL_FACTORY, account: bookAddress(book, 'LendingPoolFactory') },
        { roleId: GLOBAL_ROLE.ROLE_LENDING_POOL_CREATOR, account: cfg.poolAdminMultisig },
        { roleId: GLOBAL_ROLE.ROLE_PROTOCOL_FEE_CLAIMER, account: cfg.protocolFeeClaimer },
        ...pools.flatMap((p) => expectedPoolRoles(safes).map((r) => ({ roleId: poolRoleId(p, ROLE[r.role]), account: r.account }))),
    ];
    const problems = checkRoleHolders(entries, expected, pools);
    // the replay must agree with the contract, or logs are missing
    const c = new Contract(controller, ['function hasRole(bytes32,address) view returns (bool)'], hre.ethers.provider);
    for (const e of entries)
        if ((await c.hasRole(e.roleId, e.account)) !== e.holds)
            problems.push(`incomplete event read: ${e.label} for ${e.account} is ${e.holds ? 'held' : 'not held'} by the events, the contract says otherwise`);
    console.log(`\nrole holders from ${logs.length} controller events, blocks ${startBlock + 1} to ${latest}:`);
    for (const e of entries.filter((x) => x.holds)) console.log(`  ${e.label} → ${e.account}`);
    return problems;
}

/** `only`: the one network this entry point accepts (default: any stack in assetStacks.ts). */
export async function checkPoolSetup(only?: string) {
    const ctx = loadPoolBatchContext(hre.network.name, only);
    const { stack, cfg, safes, plan, book } = ctx;
    await assertStackIdentity(hre.ethers.provider, ctx);
    const controllerAddr = bookAddress(book, 'KasuController');
    const controller = new Contract(
        controllerAddr,
        ['function hasLendingPoolRole(address,bytes32,address) view returns (bool)'],
        hre.ethers.provider,
    );
    const ftd = new Contract(
        bookAddress(book, 'FixedTermDeposit'),
        [
            'function lendingPoolFixedTermDepositConfigCount(address) view returns (uint256)',
            'function lendingPoolFixedTermConfig(address,uint256) view returns ((address tranche,uint64 epochInterestRate,uint16 epochLockDuration,uint8 fixedTermDepositStatus))',
            'function fixedTermDepositsAllowlist(address,uint256,address) view returns (bool)',
        ],
        hre.ethers.provider,
    );
    const countsFile = path.join(__dirname, '..', 'deploy', 'out', `${stack.network}-batch-C.counts.json`);
    const before: Record<string, string> = fs.existsSync(countsFile) ? JSON.parse(fs.readFileSync(countsFile, 'utf-8')) : {};
    // The smoke test validates pool roles for the same list.
    const url = (hre.network.config as { url?: string }).url;
    const listed = new Set(poolsToCheck(cfg.lendingPoolAddresses, url).map((a) => getAddress(a)));

    console.log(`\n${stack.symbol} pool set-up read-back — controller ${controllerAddr} (${stack.network} book)`);
    const misses: string[] = await checkHolders(ctx, controllerAddr);
    for (const p of plan.pools) {
        if (!p.address) {
            misses.push(`${p.poolName}: no pool address in the plan`);
            continue;
        }
        const pool = getAddress(p.address);
        const state: PoolState = { pool: await readPoolConfig(pool), roles: {}, configCount: 0n, config: {}, allowlisted: {} };
        console.log(`\n  ${pool} ${state.pool.poolName}: draw recipient ${state.pool.drawRecipient}`);
        for (const r of expectedPoolRoles(safes)) {
            state.roles[roleKey(r.role, r.account)] = await controller.hasLendingPoolRole(pool, ROLE[r.role], r.account);
            console.log(`  ${state.roles[roleKey(r.role, r.account)] ? 'ok  ' : 'MISS'} ${pool} ${r.role} → ${getAddress(r.account)}`);
        }
        state.configCount = await ftd.lendingPoolFixedTermDepositConfigCount(pool);
        const countBefore = BigInt(before[pool] ?? '0');
        let id = countBefore + 1n;
        for (const f of p.fixedTerm ?? []) {
            if (id <= state.configCount) {
                const c = await ftd.lendingPoolFixedTermConfig(pool, id);
                state.config[id.toString()] = {
                    tranche: c.tranche,
                    epochInterestRate: c.epochInterestRate,
                    epochLockDuration: c.epochLockDuration,
                    status: c.fixedTermDepositStatus,
                };
                for (const u of f.allowlist) {
                    state.allowlisted[`${id}:${getAddress(u)}`] = await ftd.fixedTermDepositsAllowlist(pool, id, u);
                }
            }
            id++;
        }
        console.log(`       ${pool} fixed-term configs: ${countBefore} before, ${state.configCount} now, plan ${(p.fixedTerm ?? []).length}`);
        misses.push(...checkPoolState(p, safes, state, countBefore));
        if (!listed.has(pool)) misses.push(`${pool}: not in chains.ts ${stack.network} lendingPoolAddresses (the smoke test would skip its roles)`);
    }

    if (misses.length > 0) {
        console.error(`\n${stack.symbol} POOL SET-UP CHECK FAILED:`);
        for (const m of misses) console.error(`  - ${m}`);
        process.exitCode = 1;
        return;
    }
    console.log(`\n${stack.symbol} POOL SET-UP CHECK PASSED`);
}

if (require.main === module) {
    checkPoolSetup().catch((e) => {
        console.error(e);
        process.exitCode = 1;
    });
}
