/**
 * Builds one Base EURC pool set-up Safe batch (runbook §3) from a plan file, refusing any `to` that is not the EURC
 * contract from .openzeppelin/base-eurc-addresses.json (or that belongs to another deployment's book).
 *
 *   EURC_POOL_PLAN=<plan.json> BATCH=A npx hardhat --network base-eurc run scripts/deploy/buildBaseEurcPoolBatch.ts
 *
 *   A  createPool                         pool admin Safe   → EURC LendingPoolManager   (epoch gate runs first)
 *   B  grantLendingPoolRole × 3 per pool  pool admin Safe   → EURC KasuController
 *   C  fixed term + allowlist             pool manager Safe → EURC LendingPoolManager
 *
 * Writes scripts/deploy/out/base-eurc-batch-<A|B|C>.json (Safe Transaction Builder). Sends nothing.
 * After all three: scripts/smokeTests/checkEurcPoolSetup.ts.
 */
import fs from 'fs';
import path from 'path';
import hre from 'hardhat';
import { Contract, getAddress } from 'ethers';
import { getChainConfig } from '../_config/chains';
import { getDeploymentFilePath } from '../_utils/deploymentFileFactory';
import { readAddressBook } from '../_utils/deploymentRecovery';
import { enforceEpochGate } from '../_utils/epochGateLib';
import {
    assertBatchTargets,
    Book,
    bookAddress,
    buildBatchA,
    buildBatchB,
    buildBatchC,
    EurcPoolPlan,
    safeBatchFile,
    SafeTx,
} from './eurcPoolBatchLib';

const NETWORK = 'base-eurc';
const OTHER_BOOKS = ['base', 'base-sepolia', 'xdc', 'xdc-usdc', 'plume'];
export const OUT_DIR = path.join(__dirname, 'out');

async function main() {
    if (hre.network.name !== NETWORK) throw new Error(`run with --network ${NETWORK}`);
    const batch = (process.env.BATCH ?? '').toUpperCase();
    if (!['A', 'B', 'C'].includes(batch)) throw new Error('BATCH must be A, B or C');
    const planPath = process.env.EURC_POOL_PLAN ?? '';
    if (!planPath || !fs.existsSync(planPath)) throw new Error('EURC_POOL_PLAN must point at the plan JSON');
    const plan: EurcPoolPlan = JSON.parse(fs.readFileSync(planPath, 'utf-8'));

    const chainId = Number((await hre.ethers.provider.getNetwork()).chainId);
    if (chainId !== 8453) throw new Error(`connected to chain ${chainId}, not Base 8453`);
    const cfg = getChainConfig(NETWORK);
    const safes = { poolAdmin: cfg.poolAdminMultisig, poolManager: cfg.poolManagerMultisig };
    const book = (readAddressBook(getDeploymentFilePath(NETWORK).filePath) ?? {}) as Book;
    const others: Record<string, Book> = {};
    for (const n of OTHER_BOOKS) {
        const b = readAddressBook(getDeploymentFilePath(n).filePath);
        if (b) others[n] = b as Book;
    }
    const lpm = bookAddress(book, 'LendingPoolManager');
    const controller = bookAddress(book, 'KasuController');

    let txs: SafeTx[];
    let safe: string;
    let allowed: string[];
    let extra: Record<string, unknown> = {};
    if (batch === 'A') {
        await enforceEpochGate(hre.ethers.provider, NETWORK, 'batch A (createPool)');
        txs = buildBatchA(plan, book, safes);
        safe = safes.poolAdmin;
        allowed = [lpm];
    } else if (batch === 'B') {
        txs = buildBatchB(plan, book, safes);
        safe = safes.poolAdmin;
        allowed = [controller];
    } else {
        const ftd = new Contract(
            bookAddress(book, 'FixedTermDeposit'),
            ['function lendingPoolFixedTermDepositConfigCount(address) view returns (uint256)'],
            hre.ethers.provider,
        );
        const counts: Record<string, bigint> = {};
        for (const p of plan.pools) {
            const pool = getAddress(p.address ?? '');
            counts[pool] = await ftd.lendingPoolFixedTermDepositConfigCount(pool);
        }
        txs = buildBatchC(plan, book, counts);
        safe = safes.poolManager;
        allowed = [lpm];
        extra = Object.fromEntries(Object.entries(counts).map(([k, v]) => [k, v.toString()]));
    }

    assertBatchTargets(txs, allowed, others);

    fs.mkdirSync(OUT_DIR, { recursive: true });
    const out = path.join(OUT_DIR, `base-eurc-batch-${batch}.json`);
    const description =
        `Base EURC batch ${batch}, ${txs.length} call(s). Every target checked against the base-eurc address book: ` +
        `${allowed.join(', ')}.`;
    fs.writeFileSync(out, JSON.stringify(safeBatchFile(`base-eurc: pool set-up batch ${batch}`, description, safe, txs, Date.now()), null, 2));
    if (batch === 'C') fs.writeFileSync(path.join(OUT_DIR, 'base-eurc-batch-C.counts.json'), JSON.stringify(extra, null, 2));

    console.log(`\nbatch ${batch}: ${txs.length} call(s), Safe ${getAddress(safe)}`);
    console.log(`  every to = ${allowed.join(', ')} (from the base-eurc book)`);
    console.log(`  EURC KasuController (book): ${controller}`);
    console.log(`  EURC LendingPoolManager (book): ${lpm}`);
    if (batch === 'C') console.log(`  fixed-term config counts before: ${JSON.stringify(extra)}`);
    console.log(`  written: ${path.relative(process.cwd(), out)}`);
}

main().catch((e) => {
    console.error(e);
    process.exitCode = 1;
});
