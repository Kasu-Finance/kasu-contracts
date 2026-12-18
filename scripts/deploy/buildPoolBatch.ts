/**
 * Builds one pool set-up Safe batch of an extra Base stack (base-eurc, base-usdt) from a plan file. Refuses any `to`
 * that is not the stack's contract from .openzeppelin/<network>-addresses.json, that belongs to another deployment's
 * book (Base USDC, the sibling stack, ...), or a book whose contracts do not lend the stack's token on chain.
 *
 *   USDT_POOL_PLAN=<plan.json> BATCH=A npx hardhat --network base-usdt run scripts/deploy/buildPoolBatch.ts
 *   EURC_POOL_PLAN=<plan.json> BATCH=A npx hardhat --network base-eurc run scripts/deploy/buildBaseEurcPoolBatch.ts
 *
 *   A  createPool                         pool admin Safe   → LendingPoolManager   (epoch gate runs first)
 *   B  grantLendingPoolRole × 3 per pool  pool admin Safe   → KasuController
 *   C  fixed term + allowlist             pool manager Safe → LendingPoolManager
 *
 * Writes scripts/deploy/out/<network>-batch-<A|B|C>.json (Safe Transaction Builder). Sends nothing.
 * After all three: scripts/smokeTests/checkPoolSetup.ts (checkEurcPoolSetup.ts).
 */
import fs from 'fs';
import path from 'path';
import hre from 'hardhat';
import { Contract, getAddress } from 'ethers';
import { enforceEpochGate } from '../_utils/epochGateLib';
import {
    assertBatchTargets,
    bookAddress,
    buildBatchA,
    buildBatchB,
    buildBatchC,
    safeBatchFile,
    SafeTx,
} from './poolBatchLib';
import { assertStackIdentity, loadPoolBatchContext } from './poolBatchContext';

const OUT_DIR = path.join(__dirname, 'out');

/** `only`: the one network this entry point accepts (default: any stack in assetStacks.ts). */
export async function buildPoolBatch(only?: string) {
    const ctx = loadPoolBatchContext(hre.network.name, only);
    const { stack, cfg, safes, plan, book, others } = ctx;
    const batch = (process.env.BATCH ?? '').toUpperCase();
    if (!['A', 'B', 'C'].includes(batch)) throw new Error('BATCH must be A, B or C');

    const chainId = Number((await hre.ethers.provider.getNetwork()).chainId);
    if (chainId !== cfg.chainId) throw new Error(`connected to chain ${chainId}, not ${cfg.name} ${cfg.chainId}`);
    const lpm = bookAddress(book, 'LendingPoolManager');
    const controller = bookAddress(book, 'KasuController');

    let txs: SafeTx[];
    let safe: string;
    let allowed: string[];
    let extra: Record<string, unknown> = {};
    if (batch === 'A') {
        await enforceEpochGate(hre.ethers.provider, stack.network, 'batch A (createPool)');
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
    await assertStackIdentity(hre.ethers.provider, ctx);

    fs.mkdirSync(OUT_DIR, { recursive: true });
    const out = path.join(OUT_DIR, `${stack.network}-batch-${batch}.json`);
    const description =
        `${stack.label} batch ${batch}, ${txs.length} call(s). Every target checked against the ${stack.network} address book: ` +
        `${allowed.join(', ')}.`;
    fs.writeFileSync(out, JSON.stringify(safeBatchFile(`${stack.network}: pool set-up batch ${batch}`, description, safe, txs, Date.now()), null, 2));
    if (batch === 'C') fs.writeFileSync(path.join(OUT_DIR, `${stack.network}-batch-C.counts.json`), JSON.stringify(extra, null, 2));

    console.log(`\nbatch ${batch}: ${txs.length} call(s), Safe ${getAddress(safe)}`);
    console.log(`  every to = ${allowed.join(', ')} (from the ${stack.network} book)`);
    console.log(`  ${stack.symbol} KasuController (book): ${controller}`);
    console.log(`  ${stack.symbol} LendingPoolManager (book): ${lpm}`);
    if (batch === 'A') {
        console.log('\n  DRAW RECIPIENTS: pool funds drawn for the borrower go here. Nothing can check them but you, against');
        console.log('  the signed facility documents:');
        for (const p of plan.pools) console.log(`    >>> ${getAddress(p.drawRecipient)}  ${p.poolName} (${p.poolSymbol})`);
        console.log('');
    }
    if (batch === 'C') console.log(`  fixed-term config counts before: ${JSON.stringify(extra)}`);
    console.log(`  written: ${path.relative(process.cwd(), out)}`);
}

if (require.main === module) {
    buildPoolBatch().catch((e) => {
        console.error(e);
        process.exitCode = 1;
    });
}
