/**
 * Rehearses the 2026-11 upgrade batch of one deployment on a local anvil fork, end to end:
 *
 *   1. starts anvil forking ROLLOUT_FORK_SOURCE_URL (never printed; anvil runs silent);
 *   2. Base: if the fork's KsuPrice still runs the pre-fix contract, applies the price-fix batch first (`rehearsePriceFix.ts`:
 *      the order is fixed, price fix before the upgrade batch); then runs the preliminaries on the fork from the
 *      impersonated Safes (force-cancel if FORCE_CANCEL is set, then the pause);
 *   3. implementations: copies ROLLOUT_IMPLEMENTATIONS (the real deployed set) or deploys a fresh set on the fork from
 *      anvil's first unlocked account;
 *   4. runs the chain's builder against the fork (every off-chain gate, the guard pre-check, the files);
 *   5. executes the exact Safe Transaction Builder JSON (each part, in order) through the real Safe: the MultiSend
 *      payload as the Transaction Builder encodes it, `approveHash` by `threshold` owners (v = 1 signatures),
 *      `execTransaction` DELEGATECALL to the chain's MultiSendCallOnly; requires `ExecutionSuccess`, the builder's
 *      safeTxHash, and gas (used and estimated) within 80% of min(per-transaction cap, block gas limit), recorded in
 *      `gas.json` (L-G5: headroom for state that grows before execution). On a failure the fork is reverted and
 *      the calls are replayed one by one from the impersonated Safe, only to name the failing call;
 *   6. runs `admin/validateDeployment.ts` with STATE_ONLY=true against the fork;
 *   7. runs `test/fork/RolloutForkInvariants.t.sol` (fuzz-suite invariants that make sense on live state).
 *
 *   ROLLOUT_FORK_SOURCE_URL=... [ROLLOUT_IMPLEMENTATIONS=path] [Base: SHARE_RETURN_LENDER, SHARE_RETURN_TRANCHE,
 *     FORCE_CANCEL] npx ts-node scripts/rollout/rehearseUpgradeBatch.ts base
 *
 * Output goes to scripts/rollout/out/rehearsal-<network>/ (gitignored). Differences from the real execution: owners
 * approve on-chain (`approveHash`) instead of signing off-chain, and the fork has no other transactions in between.
 * ROLLOUT_TX_GAS_CAP overrides the per-transaction cap (default 16,777,216, EIP-7825).
 */
import fs from 'fs';
import path from 'path';
import { keccak256 } from 'ethers';
import { CHAIN_CONFIGS } from '../_config/chains';
import {
    ANVIL_ACCOUNT_0,
    execViaSafe,
    fail,
    gasRecord,
    LOCAL,
    ROOT,
    run,
    sendAs,
    startFork,
    stopFork,
} from './forkTools';
import { KSU_PRICE_MOCK_CODE_HASH } from './priceFixLib';
import { applyPriceFixOnFork } from './rehearsePriceFix';
import { BatchInputs, DEPLOYMENTS, forkExpectations } from './upgradeBatchLib';

async function main() {
    const network =
        process.argv[2] ??
        fail('usage: rehearseUpgradeBatch.ts <base|base-eurc|base-usdt|xdc|xdc-usdc>');
    const deployment =
        DEPLOYMENTS[network] ?? fail(`no upgrade batch for ${network}`);
    const chain =
        CHAIN_CONFIGS[network] ?? fail(`no chain config for ${network}`);
    const source =
        process.env.ROLLOUT_FORK_SOURCE_URL ??
        fail('ROLLOUT_FORK_SOURCE_URL not set');
    const outDir = path.join(__dirname, 'out', `rehearsal-${network}`);
    fs.rmSync(outDir, { recursive: true, force: true });
    fs.mkdirSync(outDir, { recursive: true });

    const { anvil, provider } = await startFork(source, chain.chainId);
    try {
        // both Base stacks share BASE_RPC_URL, both XDC stacks XDC_RPC_URL (hardhat.config.ts)
        const rpcVar = chain.chainId === 8453 ? 'BASE_RPC_URL' : 'XDC_RPC_URL';
        const env: NodeJS.ProcessEnv = {
            ...process.env,
            [rpcVar]: LOCAL,
            ROLLOUT_OUT_DIR: outDir,
            // base-eurc, base-usdt: a local node is accepted only with the impersonated deployer
            ...(chain.expectedDeployer ? { FORK_DEPLOYER: chain.expectedDeployer } : {}),
        };
        delete env.ROLLOUT_FORK_SOURCE_URL;
        const hardhat = (
            script: string,
            extra: NodeJS.ProcessEnv,
            label: string,
        ) =>
            run(
                'npx',
                ['hardhat', '--network', network, 'run', script],
                { ...env, ...extra },
                label,
            );

        // --- 2. Base: the price fix first (if the fork does not have it yet), then the preliminaries
        if (deployment.variant === 'full') {
            const book = JSON.parse(
                fs.readFileSync(
                    path.join(ROOT, '.openzeppelin', 'base-addresses.json'),
                    'utf8',
                ),
            );
            const slot: string = await provider.getStorage(
                book.KsuPrice.address,
                '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc',
            );
            const priceImpl = '0x' + slot.slice(26);
            if (
                keccak256(await provider.getCode(priceImpl)) ===
                KSU_PRICE_MOCK_CODE_HASH
            )
                await applyPriceFixOnFork(provider, hardhat, outDir);
            else
                console.log(
                    'KsuPrice no longer runs the pre-fix contract: no price fix on the fork',
                );
            if (process.env.FORCE_CANCEL) {
                hardhat(
                    'scripts/rollout/buildPreliminaries.ts',
                    { PRELIMINARY: 'force-cancel' },
                    'force-cancel batch',
                );
                const b = JSON.parse(
                    fs.readFileSync(
                        path.join(outDir, 'base-force-cancel.safe.json'),
                        'utf8',
                    ),
                );
                await execViaSafe(
                    provider,
                    chain.poolManagerMultisig,
                    b.transactions,
                    'force-cancel',
                );
            }
            hardhat(
                'scripts/rollout/buildPreliminaries.ts',
                { PRELIMINARY: 'pause' },
                'pause batch',
            );
            const b = JSON.parse(
                fs.readFileSync(
                    path.join(outDir, 'base-pause.safe.json'),
                    'utf8',
                ),
            );
            await execViaSafe(
                provider,
                chain.kasuMultisig,
                b.transactions,
                'pause',
            );
            hardhat(
                'scripts/rollout/buildPreliminaries.ts',
                { PRELIMINARY: 'lock-scan' },
                'old-token lock scan (informational)',
            );
        }

        // --- 3. implementations
        const implFile = path.join(outDir, `${network}-implementations.json`);
        if (process.env.ROLLOUT_IMPLEMENTATIONS)
            fs.copyFileSync(process.env.ROLLOUT_IMPLEMENTATIONS, implFile);
        else
            hardhat(
                'scripts/rollout/deployImplementations.ts',
                chain.expectedDeployer ? {} : { ROLLOUT_FORK_DEPLOYER: ANVIL_ACCOUNT_0 },
                'deploy implementations on the fork',
            );

        // --- 4. build
        const entry = {
            base: 'buildBaseBatch.ts',
            'base-eurc': 'buildBaseEurcBatch.ts',
            'base-usdt': 'buildBaseUsdtBatch.ts',
            xdc: 'buildXdcAuddBatch.ts',
            'xdc-usdc': 'buildXdcUsdcBatch.ts',
        }[network]!;
        hardhat(`scripts/rollout/${entry}`, {}, 'build the batch');

        // --- 5. execute the exact Safe JSON through the real Safe, each part in order
        const inputs = JSON.parse(
            fs.readFileSync(
                path.join(outDir, `${network}-upgrade-batch.inputs.json`),
                'utf8',
            ),
        );
        const preBlock = await provider.getBlockNumber();
        for (const [i, file] of (inputs.batchFiles as string[]).entries()) {
            const batch = JSON.parse(
                fs.readFileSync(path.join(outDir, file), 'utf8'),
            );
            console.log(
                `\n=== ${file}: ${
                    batch.transactions.length
                } calls through the Kasu Safe (fork block ${await provider.getBlockNumber()})`,
            );
            const snap: string = await provider.send('evm_snapshot', []);
            try {
                await execViaSafe(
                    provider,
                    chain.kasuMultisig,
                    batch.transactions,
                    file,
                    inputs.signing?.[i],
                );
            } catch (e) {
                // diagnostic only: replay call by call to name the failing call, then fail
                await provider.send('evm_revert', [snap]);
                console.error(
                    `${
                        (e as Error).message
                    }\n=== diagnostic: the same calls one by one from the impersonated Safe`,
                );
                await sendAs(
                    provider,
                    chain.kasuMultisig,
                    batch.transactions,
                    `${file} (diagnostic)`,
                );
                throw e;
            }
        }

        fs.writeFileSync(
            path.join(outDir, 'gas.json'),
            JSON.stringify(gasRecord, null, 2),
        );

        // --- 6. state-only validation
        const book = JSON.parse(
            fs.readFileSync(
                path.join(ROOT, '.openzeppelin', `${network}-addresses.json`),
                'utf8',
            ),
        );
        // the book gains its KASU entry when the token launches; the rehearsal's read-only copy has it already
        const bookCopy = path.join(
            outDir,
            `${network}-addresses.rehearsal.json`,
        );
        fs.writeFileSync(
            bookCopy,
            JSON.stringify(
                inputs.full
                    ? { ...book, KASU: { address: inputs.full.kasu } }
                    : book,
                null,
                2,
            ),
        );
        hardhat(
            'scripts/admin/validateDeployment.ts',
            { STATE_ONLY: 'true', ADDRESS_BOOK: bookCopy },
            'validateDeployment (STATE_ONLY)',
        );

        // --- 7. fork invariants
        const revived: BatchInputs = {
            ...inputs,
            chainId: BigInt(inputs.chainId),
            globalFee: BigInt(inputs.globalFee),
            full: inputs.full && {
                ...inputs.full,
                ksuPrice: BigInt(inputs.full.ksuPrice),
            },
        };
        const expectations = path.join(outDir, 'fork-expectations.json');
        fs.writeFileSync(
            expectations,
            JSON.stringify(
                forkExpectations(
                    revived,
                    book.USDC?.address ?? chain.usdcAddress,
                ),
                null,
                2,
            ),
        );
        run(
            'forge',
            // one thread: parallel forks of the one local anvil can stall it until the reads time out
            [
                'test',
                '--mc',
                'RolloutForkInvariantsTest',
                '-vv',
                '--threads',
                '1',
            ],
            {
                ...env,
                FOUNDRY_PROFILE: 'fuzz',
                FORK: '1',
                ROLLOUT_FORK_URL: LOCAL,
                ROLLOUT_PRE_BLOCK: String(preBlock),
                ROLLOUT_EXPECTATIONS: expectations,
            },
            'fork invariants',
        );
        console.log(`\nrehearsal of ${network} passed; files in ${outDir}`);
    } finally {
        stopFork(anvil);
    }
}

main().catch((error) => {
    console.error(error instanceof Error ? error.message : error);
    process.exitCode = 1;
});
