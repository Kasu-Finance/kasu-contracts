/**
 * Read-back after the Base EURC pool batches A–C (runbook §3). Per plan pool, on the EURC KasuController from the
 * base-eurc address book: hasLendingPoolRole for every expected grant (pool admin Safe: ROLE_POOL_ADMIN,
 * ROLE_POOL_CLEARING_MANAGER; pool manager Safe: ROLE_POOL_MANAGER, ROLE_POOL_FUNDS_MANAGER); on FixedTermDeposit: the
 * config count moved by exactly the plan's configs (the count before comes from base-eurc-batch-C.counts.json, else
 * 0), each config's tranche, and every allowlist entry. Also requires the pool in chains.ts lendingPoolAddresses so
 * the smoke test validates its roles (LENDING_POOL_ADDRESSES counts too, for a fork rehearsal). Any miss = exit 1. Sends nothing.
 *
 *   EURC_POOL_PLAN=<plan.json> npx hardhat --network base-eurc run scripts/smokeTests/checkEurcPoolSetup.ts
 */
import fs from 'fs';
import path from 'path';
import hre from 'hardhat';
import { Contract, getAddress } from 'ethers';
import { getChainConfig } from '../_config/chains';
import { getDeploymentFilePath } from '../_utils/deploymentFileFactory';
import { readAddressBook } from '../_utils/deploymentRecovery';
import { Book, bookAddress, checkPoolState, EurcPoolPlan, expectedPoolRoles, PoolState, ROLE, roleKey } from '../deploy/eurcPoolBatchLib';

const NETWORK = 'base-eurc';

async function main() {
    if (hre.network.name !== NETWORK) throw new Error(`run with --network ${NETWORK}`);
    const planPath = process.env.EURC_POOL_PLAN ?? '';
    if (!planPath || !fs.existsSync(planPath)) throw new Error('EURC_POOL_PLAN must point at the plan JSON');
    const plan: EurcPoolPlan = JSON.parse(fs.readFileSync(planPath, 'utf-8'));
    const cfg = getChainConfig(NETWORK);
    const safes = { poolAdmin: cfg.poolAdminMultisig, poolManager: cfg.poolManagerMultisig };
    const book = (readAddressBook(getDeploymentFilePath(NETWORK).filePath) ?? {}) as Book;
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
            'function configIdTranche(address,uint256) view returns (address)',
            'function fixedTermDepositsAllowlist(address,uint256,address) view returns (bool)',
        ],
        hre.ethers.provider,
    );
    const countsFile = path.join(__dirname, '..', 'deploy', 'out', 'base-eurc-batch-C.counts.json');
    const before: Record<string, string> = fs.existsSync(countsFile) ? JSON.parse(fs.readFileSync(countsFile, 'utf-8')) : {};
    // The smoke test validates pool roles for chains.ts lendingPoolAddresses, or LENDING_POOL_ADDRESSES when set.
    const envPools = (process.env.LENDING_POOL_ADDRESSES ?? '').split(',').map((x) => x.trim()).filter(Boolean);
    const listed = new Set([...cfg.lendingPoolAddresses, ...envPools].map((a) => getAddress(a)));

    console.log(`\nEURC pool set-up read-back — controller ${controllerAddr} (base-eurc book)`);
    const misses: string[] = [];
    for (const p of plan.pools) {
        if (!p.address) {
            misses.push(`${p.poolName}: no pool address in the plan`);
            continue;
        }
        const pool = getAddress(p.address);
        const state: PoolState = { roles: {}, configCount: 0n, configTranche: {}, allowlisted: {} };
        for (const r of expectedPoolRoles(safes)) {
            state.roles[roleKey(r.role, r.account)] = await controller.hasLendingPoolRole(pool, ROLE[r.role], r.account);
            console.log(`  ${state.roles[roleKey(r.role, r.account)] ? 'ok  ' : 'MISS'} ${pool} ${r.role} → ${getAddress(r.account)}`);
        }
        state.configCount = await ftd.lendingPoolFixedTermDepositConfigCount(pool);
        const countBefore = BigInt(before[pool] ?? '0');
        let id = countBefore + 1n;
        for (const f of p.fixedTerm ?? []) {
            if (id <= state.configCount) {
                state.configTranche[id.toString()] = await ftd.configIdTranche(pool, id);
                for (const u of f.allowlist) {
                    state.allowlisted[`${id}:${getAddress(u)}`] = await ftd.fixedTermDepositsAllowlist(pool, id, u);
                }
            }
            id++;
        }
        console.log(`       ${pool} fixed-term configs: ${countBefore} before, ${state.configCount} now, plan ${(p.fixedTerm ?? []).length}`);
        misses.push(...checkPoolState(p, safes, state, countBefore));
        if (!listed.has(pool)) misses.push(`${pool}: not in chains.ts base-eurc lendingPoolAddresses nor LENDING_POOL_ADDRESSES (the smoke test would skip its roles)`);
    }

    if (misses.length > 0) {
        console.error('\nEURC POOL SET-UP CHECK FAILED:');
        for (const m of misses) console.error(`  - ${m}`);
        process.exitCode = 1;
        return;
    }
    console.log('\nEURC POOL SET-UP CHECK PASSED');
}

main().catch((e) => {
    console.error(e);
    process.exitCode = 1;
});
