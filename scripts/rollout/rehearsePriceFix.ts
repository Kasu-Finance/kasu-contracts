/**
 * Rehearses the Base price-fix batch on a local anvil fork, end to end, and checks the result:
 *
 *   1. starts anvil forking ROLLOUT_FORK_SOURCE_URL, else BASE_RPC_URL, else https://mainnet.base.org (never printed);
 *   2. deploys `KsuPriceManual` on the fork from anvil's first unlocked account (`ROLLOUT_PRICE_FIX=1
 *      deployImplementations.ts`, with its bytecode check);
 *   3. runs `buildPriceFixBatch.ts` against the fork (every off-chain gate, the eth_call simulations, the files);
 *   4. executes the exact Safe Transaction Builder JSON (two calls) through the real Kasu Safe as one MultiSend
 *      (`execViaSafe`: `approveHash` by `threshold` owners, `execTransaction` DELEGATECALL to MultiSendCallOnly,
 *      `ExecutionSuccess`, the builder's safeTxHash), then requires the current epoch's snapshot to be the pinned price;
 *   5. runs `test/fork/PriceFixFork.t.sol` with FORK=1 against the fork: implementation, pinned price, storage layout
 *      before and after, nobody can set the price, only the Kasu multisig resets it, the epoch price snapshot and the
 *      loyalty batch of the live UserManager, and no second initializePrice.
 *
 *   [ROLLOUT_FORK_SOURCE_URL=...] npx ts-node scripts/rollout/rehearsePriceFix.ts
 *
 * Output goes to scripts/rollout/out/rehearsal-price-fix/ (gitignored). `applyPriceFixOnFork` is also used by the
 * upgrade-batch rehearsal, which needs the price fix in place first.
 */
import fs from 'fs';
import path from 'path';
import { Contract, JsonRpcProvider } from 'ethers';
import { CHAIN_CONFIGS } from '../_config/chains';
import { PINNED_KSU_PRICE, postFixSnapshotCheck } from './priceFixLib';
import {
    ANVIL_ACCOUNT_0,
    execViaSafe,
    fail,
    LOCAL,
    ROOT,
    run,
    startFork,
    stopFork,
} from './forkTools';

type Hardhat = (
    script: string,
    extra: NodeJS.ProcessEnv,
    label: string,
) => void;

/**
 * Deploys the KsuPriceManual implementation on the fork, builds the price-fix batch against it and executes it
 * through the real Kasu Safe. Returns the builder's inputs (as written to `base-price-fix.inputs.json`).
 */
export async function applyPriceFixOnFork(
    provider: JsonRpcProvider,
    hardhat: Hardhat,
    outDir: string,
): Promise<any> {
    const chain = CHAIN_CONFIGS.base;
    hardhat(
        'scripts/rollout/deployImplementations.ts',
        { ROLLOUT_PRICE_FIX: '1', ROLLOUT_FORK_DEPLOYER: ANVIL_ACCOUNT_0 },
        'deploy KsuPriceManual on the fork',
    );
    hardhat(
        'scripts/rollout/buildPriceFixBatch.ts',
        {},
        'build the price-fix batch',
    );
    const inputs = JSON.parse(
        fs.readFileSync(
            path.join(outDir, 'base-price-fix.inputs.json'),
            'utf8',
        ),
    );
    const batch = JSON.parse(
        fs.readFileSync(path.join(outDir, 'base-price-fix.safe.json'), 'utf8'),
    );
    if (batch.transactions.length !== 2)
        fail(
            `base-price-fix.safe.json has ${batch.transactions.length} transactions, expected 2`,
        );
    console.log(
        '\n=== base-price-fix.safe.json: two calls through the Kasu Safe (one MultiSend)',
    );
    await execViaSafe(
        provider,
        chain.kasuMultisig,
        batch.transactions,
        'price fix',
        inputs.signing,
    );
    // D-1: after the fix, the price contract answers the pinned price and the execution epoch's snapshot is the
    // pinned price, or the different one the build acknowledged for exactly this epoch
    const sv = new Contract(
        inputs.systemVariables,
        [
            'function ksuEpochTokenPrice() view returns (uint256)',
            'function priceUpdateEpoch() view returns (uint256)',
            'function currentEpochNumber() view returns (uint256)',
        ],
        provider,
    );
    const price = new Contract(
        inputs.ksuPrice,
        ['function ksuTokenPrice() view returns (uint256)'],
        provider,
    );
    const check = postFixSnapshotCheck({
        currentEpoch: BigInt(await sv.currentEpochNumber()),
        priceUpdateEpoch: BigInt(await sv.priceUpdateEpoch()),
        ksuEpochTokenPrice: BigInt(await sv.ksuEpochTokenPrice()),
        proxyPrice: BigInt(await price.ksuTokenPrice()),
        acceptedSnapshotEpoch:
            inputs.acceptedSnapshotEpoch === undefined
                ? undefined
                : BigInt(inputs.acceptedSnapshotEpoch),
    });
    if (check.error) fail(check.error);
    console.log(`price fix: ${check.note}`);
    return inputs;
}

async function main() {
    const chain = CHAIN_CONFIGS.base;
    const source =
        process.env.ROLLOUT_FORK_SOURCE_URL ??
        process.env.BASE_RPC_URL ??
        'https://mainnet.base.org';
    const outDir = path.join(__dirname, 'out', 'rehearsal-price-fix');
    fs.rmSync(outDir, { recursive: true, force: true });
    fs.mkdirSync(outDir, { recursive: true });
    const { anvil, provider } = await startFork(source, chain.chainId);
    try {
        const env: NodeJS.ProcessEnv = {
            ...process.env,
            BASE_RPC_URL: LOCAL,
            ROLLOUT_OUT_DIR: outDir,
        };
        delete env.ROLLOUT_FORK_SOURCE_URL;
        const hardhat: Hardhat = (script, extra, label) =>
            run(
                'npx',
                ['hardhat', '--network', 'base', 'run', script],
                { ...env, ...extra },
                label,
            );
        const preBlock = await provider.getBlockNumber();
        console.log(`fork of Base at block ${preBlock}`);
        const inputs = await applyPriceFixOnFork(provider, hardhat, outDir);

        const book = JSON.parse(
            fs.readFileSync(
                path.join(ROOT, '.openzeppelin', 'base-addresses.json'),
                'utf8',
            ),
        );
        const expectations = path.join(outDir, 'price-fix-expectations.json');
        fs.writeFileSync(
            expectations,
            JSON.stringify(
                {
                    ksuPrice: inputs.ksuPrice,
                    proxyAdmin: inputs.proxyAdmin,
                    mockImplementation: inputs.liveImplementation,
                    implementation: inputs.implementation,
                    price: PINNED_KSU_PRICE.toString(),
                    safe: inputs.safe,
                    controller: inputs.controller,
                    systemVariables: book.SystemVariables.address,
                    userManager: book.UserManager.address,
                    // 0 = none: the fork test then requires the pinned snapshot
                    acceptedSnapshotEpoch: String(
                        inputs.acceptedSnapshotEpoch ?? 0,
                    ),
                },
                null,
                2,
            ),
        );
        run(
            'forge',
            // one thread: parallel forks of the one local anvil can stall it until the reads time out
            ['test', '--mc', 'PriceFixForkTest', '-vv', '--threads', '1'],
            {
                ...env,
                FOUNDRY_PROFILE: 'fuzz',
                FORK: '1',
                ROLLOUT_FORK_URL: LOCAL,
                ROLLOUT_PRE_BLOCK: String(preBlock),
                ROLLOUT_EXPECTATIONS: expectations,
            },
            'price-fix fork checks',
        );
        console.log(`\nprice-fix rehearsal passed; files in ${outDir}`);
    } finally {
        stopFork(anvil);
    }
}

if (require.main === module)
    main().catch((error) => {
        console.error(error instanceof Error ? error.message : error);
        process.exitCode = 1;
    });
