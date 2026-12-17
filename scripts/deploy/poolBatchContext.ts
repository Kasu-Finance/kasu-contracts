/**
 * What the pool batch builder and its read-back both start from: the stack, its plan file, its address book, every
 * other deployment's book, and the proof that the book really is this stack's. Reads only.
 */
import fs from 'fs';
import { Contract, Provider, getAddress } from 'ethers';
import { AssetStack, getAssetStack, otherDeployments } from '../_config/assetStacks';
import { CHAIN_CONFIGS, ChainConfig, getChainConfig } from '../_config/chains';
import { getDeploymentFilePath } from '../_utils/deploymentFileFactory';
import { readAddressBook } from '../_utils/deploymentRecovery';
import { Book, bookAddress, checkStackIdentity, PoolPlan, Safes } from './poolBatchLib';

const IMPLEMENTATION_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';

export type PoolBatchContext = {
    stack: AssetStack;
    cfg: ChainConfig;
    safes: Safes;
    plan: PoolPlan;
    book: Book;
    /** Books of the other deployments, by network. A stack that is not deployed yet has none. */
    others: Record<string, Book>;
};

export function loadPoolBatchContext(network: string, only?: string): PoolBatchContext {
    if (only !== undefined && network !== only) throw new Error(`run with --network ${only}`);
    const stack = getAssetStack(network);
    const planVar = `${stack.symbol}_POOL_PLAN`;
    const planPath = process.env[planVar] ?? '';
    if (!planPath || !fs.existsSync(planPath)) throw new Error(`${planVar} must point at the plan JSON`);
    const cfg = getChainConfig(network);
    const others: Record<string, Book> = {};
    for (const n of otherDeployments(network)) {
        const b = readAddressBook(getDeploymentFilePath(n).filePath);
        if (b) others[n] = b as Book;
    }
    return {
        stack,
        cfg,
        safes: { poolAdmin: cfg.poolAdminMultisig, poolManager: cfg.poolManagerMultisig },
        plan: JSON.parse(fs.readFileSync(planPath, 'utf-8')),
        book: (readAddressBook(getDeploymentFilePath(network).filePath) ?? {}) as Book,
        others,
    };
}

/**
 * Throws unless the book's LendingPoolManager and KasuController are, on chain, one stack lending this stack's token.
 * This is what keeps the sibling stack out when its address book is not in the checkout (not deployed, or deployed and
 * not committed yet). `blockTag`: the block to read at (default latest).
 */
export async function assertStackIdentity(provider: Provider, ctx: PoolBatchContext, blockTag?: number): Promise<void> {
    const { network } = ctx.stack;
    const lpm = bookAddress(ctx.book, 'LendingPoolManager');
    const implementation = getAddress('0x' + (await provider.getStorage(lpm, IMPLEMENTATION_SLOT, blockTag)).slice(26));
    const problems = checkStackIdentity(network, ctx.book, {
        asset: CHAIN_CONFIGS[network].usdcAddress, // never an env override
        managerController: await new Contract(lpm, ['function kasuController() view returns (address)'], provider).kasuController({ blockTag }),
        managerCode: await provider.getCode(implementation, blockTag),
    });
    if (problems.length > 0) throw new Error(`the ${network} address book is not the ${ctx.stack.label} stack:\n  - ${problems.join('\n  - ')}`);
}
