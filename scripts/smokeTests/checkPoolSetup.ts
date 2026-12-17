/**
 * Read-back after the pool batches A–C of an extra Base stack (base-eurc, base-usdt). Per plan pool, on the stack's
 * own KasuController from its address book (proved on chain to be the stack's): hasLendingPoolRole for every expected
 * grant (pool admin Safe: ROLE_POOL_ADMIN, ROLE_POOL_CLEARING_MANAGER; pool manager Safe: ROLE_POOL_MANAGER,
 * ROLE_POOL_FUNDS_MANAGER), and no other holder of a pool role or a global role, from the controller's events since the
 * stack's deployment. One RPC can leave an event out without an error, so the events are read from a second RPC on another
 * host too (BASE_CHECK_RPC_URL, default in scripts/_utils/secondSource.ts), and any difference fails the check;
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
import { readEvents } from '../_utils/eventLogs';
import { ChainReader, HttpReader, openSecondSource, readConfirmedEvents } from '../_utils/secondSource';

const POOL_ABI = [
    'function name() view returns (string)',
    'function symbol() view returns (string)',
    'function poolConfiguration() view returns (((uint256 ratio,uint256 interestRate,uint256 minDepositAmount,uint256 maxDepositAmount)[] tranches, address drawRecipient, uint256 desiredDrawAmount, uint256 trancheInterestChangeEpochDelay, uint256 targetExcessLiquidityPercentage, uint256 minimumExcessLiquidityPercentage))',
];

async function readPoolConfig(pool: string, blockTag: number): Promise<PoolConfigState> {
    const c = new Contract(pool, POOL_ABI, hre.ethers.provider);
    const cfg = await c.poolConfiguration({ blockTag });
    return {
        poolName: await c.name({ blockTag }),
        poolSymbol: await c.symbol({ blockTag }),
        drawRecipient: cfg.drawRecipient,
        desiredDrawAmount: cfg.desiredDrawAmount,
        targetExcessLiquidityPercentage: cfg.targetExcessLiquidityPercentage,
        minExcessLiquidityPercentage: cfg.minimumExcessLiquidityPercentage,
        tranches: cfg.tranches,
    };
}

/** The network's own RPC. */
const firstSource: ChainReader = {
    request: (a) => hre.network.provider.request(a),
    getLogs: (f) => hre.ethers.provider.getLogs(f),
};

/**
 * Role holders the plan and chains.ts do not know, over the plan's pools and every global role, at `block`. The events
 * must be the same on both RPCs; `second` is undefined only in a fork rehearsal (openSecondSource).
 */
async function checkHolders(ctx: PoolBatchContext, controller: string, block: number, second: ChainReader | undefined): Promise<string[]> {
    const { cfg, safes, book } = ctx;
    const startBlock = Number(book.startBlock);
    if (!(startBlock > 0)) throw new Error(`no startBlock in the ${ctx.stack.network} address book: cannot read the role events`);
    // the book's startBlock is the head before deploy_1's first transaction
    const range = [{ address: controller }, startBlock + 1, block] as const;
    const logs = second ? await readConfirmedEvents(firstSource, second, ...range) : await readEvents(firstSource, ...range);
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
        if ((await c.hasRole(e.roleId, e.account, { blockTag: block })) !== e.holds)
            problems.push(`incomplete event read: ${e.label} for ${e.account} is ${e.holds ? 'held' : 'not held'} by the events, the contract says otherwise`);
    console.log(`\nrole holders from ${logs.length} controller events (${second ? 'the same on both RPCs' : 'one node, local fork'}), blocks ${startBlock + 1} to ${block}:`);
    for (const e of entries.filter((x) => x.holds)) console.log(`  ${e.label} → ${e.account}`);
    return problems;
}

/** `only`: the one network this entry point accepts (default: any stack in assetStacks.ts). */
export async function checkPoolSetup(only?: string) {
    const ctx = loadPoolBatchContext(hre.network.name, only);
    const { stack, cfg, safes, plan, book } = ctx;
    // everything below is read at this one block
    const block = await hre.ethers.provider.getBlockNumber();
    const blockTag = block;
    const url = (hre.network.config as { url?: string }).url;
    const second = await openSecondSource(stack.network, url, firstSource, (u) => new HttpReader(u));
    await assertStackIdentity(hre.ethers.provider, ctx, block);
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
    const listed = new Set(poolsToCheck(cfg.lendingPoolAddresses, url).map((a) => getAddress(a)));

    console.log(`\n${stack.symbol} pool set-up read-back at block ${block} — controller ${controllerAddr} (${stack.network} book)`);
    const misses: string[] = await checkHolders(ctx, controllerAddr, block, second);
    for (const p of plan.pools) {
        if (!p.address) {
            misses.push(`${p.poolName}: no pool address in the plan`);
            continue;
        }
        const pool = getAddress(p.address);
        const state: PoolState = { pool: await readPoolConfig(pool, block), roles: {}, configCount: 0n, config: {}, allowlisted: {} };
        console.log(`\n  ${pool} ${state.pool.poolName}: draw recipient ${state.pool.drawRecipient}`);
        for (const r of expectedPoolRoles(safes)) {
            state.roles[roleKey(r.role, r.account)] = await controller.hasLendingPoolRole(pool, ROLE[r.role], r.account, { blockTag });
            console.log(`  ${state.roles[roleKey(r.role, r.account)] ? 'ok  ' : 'MISS'} ${pool} ${r.role} → ${getAddress(r.account)}`);
        }
        state.configCount = await ftd.lendingPoolFixedTermDepositConfigCount(pool, { blockTag });
        const countBefore = BigInt(before[pool] ?? '0');
        let id = countBefore + 1n;
        for (const f of p.fixedTerm ?? []) {
            if (id <= state.configCount) {
                const c = await ftd.lendingPoolFixedTermConfig(pool, id, { blockTag });
                state.config[id.toString()] = {
                    tranche: c.tranche,
                    epochInterestRate: c.epochInterestRate,
                    epochLockDuration: c.epochLockDuration,
                    status: c.fixedTermDepositStatus,
                };
                for (const u of f.allowlist) {
                    state.allowlisted[`${id}:${getAddress(u)}`] = await ftd.fixedTermDepositsAllowlist(pool, id, u, { blockTag });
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
    console.log(`\n${stack.symbol} POOL SET-UP CHECK PASSED${second ? '' : ' (local fork, one node)'}`);
}

if (require.main === module) {
    checkPoolSetup().catch((e) => {
        console.error(e);
        process.exitCode = 1;
    });
}
