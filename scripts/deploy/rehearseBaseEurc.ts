/**
 * Fork rehearsal of the whole Base EURC deployment, in the exact order of the runbook (ops/plans/eurc-chain-runbook.md
 * in the workspace repo), as the REAL deployer from its real nonce, without its key (anvil impersonation through
 * FORK_DEPLOYER, refused off a local node):
 *
 *   deploy_1 → alignEpochAnchor → epochGate → deployKycSigner → setKycSignerDirect → deploy_2 → smoke (pre-handover)
 *   → epochGate → deploy_3 → epochGate → smoke → validateDeployment → pool batches A–C built by
 *   buildBaseEurcPoolBatch.ts and executed from the impersonated Safes → checkEurcPoolSetup → smoke with the pool
 *   → EURC token/flow fork test
 *
 * Usage:
 *   ROLLOUT_FORK_SOURCE_URL=https://mainnet.base.org \
 *     npx ts-node --transpile-only scripts/deploy/rehearseBaseEurc.ts 0x<deployer>
 *
 * The fork writes .openzeppelin/base-eurc-addresses.json and, through the upgrades plugin, may touch the shared OZ
 * manifest .openzeppelin/base.json. Both are fork state: the book is moved to scripts/deploy/out/ at the end and the
 * manifest is restored byte for byte, also on failure. Refuses to run when a base-eurc book already exists (after the
 * real deployment there is nothing left to rehearse).
 * Env: ROLLOUT_FORK_PORT (default 8547), ROLLOUT_FORK_ATTACH=1 (use a node already on that port).
 */
import fs from 'fs';
import path from 'path';
import { spawnSync } from 'child_process';
import { Contract } from 'ethers';
import { CHAIN_CONFIGS } from '../_config/chains';
import { EurcPoolPlan } from './eurcPoolBatchLib';
import { LendingPoolFactory__factory } from '../../typechain-types';
import { fail, LOCAL, ROOT, run, startFork, stopFork } from '../rollout/forkTools';

const NETWORK = 'base-eurc';

async function main() {
    const deployer = process.argv[2] ?? fail('usage: rehearseBaseEurc.ts <deployer address>');
    if (!/^0x[0-9a-fA-F]{40}$/.test(deployer)) fail(`not an address: ${deployer}`);
    const source = process.env.ROLLOUT_FORK_SOURCE_URL ?? fail('ROLLOUT_FORK_SOURCE_URL not set');
    const chain = CHAIN_CONFIGS[NETWORK];
    const book = path.join(ROOT, '.openzeppelin', `${NETWORK}-addresses.json`);
    if (fs.existsSync(book)) fail(`${book} exists: the deployment is real (or a rehearsal left it), nothing to rehearse`);
    const manifest = path.join(ROOT, '.openzeppelin', 'base.json');
    const manifestBackup = fs.readFileSync(manifest);
    const outDir = path.join(__dirname, 'out');
    fs.mkdirSync(outDir, { recursive: true });

    const { anvil, provider } = await startFork(source, chain.chainId);
    const env: NodeJS.ProcessEnv = {
        ...process.env,
        BASE_RPC_URL: LOCAL,
        FORK_DEPLOYER: deployer,
        DEPLOYER_ADDRESS: deployer,
        ADMIN_ADDRESS: deployer,
        VERIFY_SOURCE: 'false', // never submit fork addresses to the explorer
    };
    delete env.ROLLOUT_FORK_SOURCE_URL;
    const hh = (script: string, label: string, extra: NodeJS.ProcessEnv = {}) =>
        run('npx', ['hardhat', '--network', NETWORK, 'run', script], { ...env, ...extra }, label);
    try {
        const startNonce = await provider.getTransactionCount(deployer);
        const forkBlock = await provider.getBlockNumber();
        console.log(`fork block ${forkBlock}, deployer ${deployer} nonce ${startNonce}`);

        hh('scripts/deploy_1.ts', '1. deploy_1 (18 proxies and beacons, Lite)');
        hh('scripts/deploy/alignEpochAnchor.ts', '2. align the epoch anchor (number only)');
        hh('scripts/admin/epochGate.ts', '3. EPOCH GATE (after the anchor)');
        hh('scripts/deploy/deployKycSigner.ts', '4. deploy KasuKycSigner', { DEPLOY_WRITE_ADDRESSES: 'true' });
        hh('scripts/deploy/setKycSignerDirect.ts', '5. allow list -> KasuKycSigner (replaces the placeholder)');
        hh('scripts/deploy_2.ts', '6. deploy_2 (roles to the Safes)');
        hh('scripts/admin/epochGate.ts', '7. EPOCH GATE (before the handover)');
        hh('scripts/deploy_3.ts', '8. deploy_3 (ownership to the Kasu Safe, deployer admin revoked)');
        hh('scripts/admin/epochGate.ts', '9. EPOCH GATE (after the handover)');
        hh('scripts/smokeTests/validateDeploymentComplete.ts', '10. smoke test');
        hh('scripts/admin/validateDeployment.ts', '11. validateDeployment (bytecode + state)', { AUTO_VERIFY: 'false' });

        const b = JSON.parse(fs.readFileSync(book, 'utf8'));
        const contracts = Object.keys(b).filter((k) => !['network', 'startBlock', 'deployment', 'USDC'].includes(k));
        console.log(`\naddress book: ${contracts.length} contracts (${contracts.join(', ')})`);
        console.log(`deployer nonce ${startNonce} -> ${await provider.getTransactionCount(deployer)}`);

        // Pool set-up batches A–C exactly as the Safes will sign them (a throwaway test pool on the fork).
        const planPath = path.join(outDir, 'rehearsal-eurc-pool-plan.json');
        const plan: EurcPoolPlan = {
            pools: [
                {
                    poolName: 'Rehearsal EURC',
                    poolSymbol: 'rEURC',
                    targetExcessLiquidityPercentage: '0',
                    minExcessLiquidityPercentage: '0',
                    tranches: [
                        { ratio: '1000', interestRate: '2500000000000000', minDepositAmount: '10000000', maxDepositAmount: '1000000000000' },
                        { ratio: '2000', interestRate: '2000000000000000', minDepositAmount: '10000000', maxDepositAmount: '1000000000000' },
                        { ratio: '7000', interestRate: '1500000000000000', minDepositAmount: '10000000', maxDepositAmount: '1000000000000' },
                    ],
                    drawRecipient: chain.poolManagerMultisig,
                    desiredDrawAmount: '0',
                },
            ],
        };
        fs.writeFileSync(planPath, JSON.stringify(plan, null, 2));
        const batchFile = (x: string) => path.join(outDir, `base-eurc-batch-${x}.json`);
        hh('scripts/deploy/buildBaseEurcPoolBatch.ts', '12a. build batch A (createPool, epoch gate first)', { EURC_POOL_PLAN: planPath, BATCH: 'A' });
        hh('scripts/deploy/forkExecuteSafeBatch.ts', '12a. execute batch A from the pool admin Safe', { BATCH_FILE: batchFile('A') });
        const poolCreatedTopic = LendingPoolFactory__factory.createInterface().getEvent('PoolCreated')!.topicHash;
        const created = await provider.getLogs({ address: b.LendingPoolFactory.address, topics: [poolCreatedTopic], fromBlock: forkBlock + 1, toBlock: 'latest' }); // local blocks only: no upstream log query
        if (created.length !== 1) fail(`expected one PoolCreated log, got ${created.length}`);
        const poolAddress: string = '0x' + created[0].topics[1].slice(26);
        const tranches: string[] = await new Contract(poolAddress, ['function lendingPoolTranches() view returns (address[])'], provider).lendingPoolTranches();
        plan.pools[0].address = poolAddress;
        plan.pools[0].fixedTerm = [
            { tranche: tranches[tranches.length - 1], epochLockDuration: 52, epochInterestRate: '1500000000000000', whitelistedOnly: true, allowlist: [chain.poolManagerMultisig] },
        ];
        fs.writeFileSync(planPath, JSON.stringify(plan, null, 2));
        hh('scripts/deploy/buildBaseEurcPoolBatch.ts', '12b. build batch B (pool roles on the EURC controller)', { EURC_POOL_PLAN: planPath, BATCH: 'B' });
        hh('scripts/deploy/forkExecuteSafeBatch.ts', '12b. execute batch B from the pool admin Safe', { BATCH_FILE: batchFile('B') });
        hh('scripts/deploy/buildBaseEurcPoolBatch.ts', '12c. build batch C (12-month fixed term + allowlist)', { EURC_POOL_PLAN: planPath, BATCH: 'C' });
        hh('scripts/deploy/forkExecuteSafeBatch.ts', '12c. execute batch C from the pool manager Safe', { BATCH_FILE: batchFile('C') });
        hh('scripts/smokeTests/checkEurcPoolSetup.ts', '12d. read-back of batches A–C', { EURC_POOL_PLAN: planPath, LENDING_POOL_ADDRESSES: poolAddress });
        hh('scripts/smokeTests/validateDeploymentComplete.ts', '12e. smoke test with the pool', { LENDING_POOL_ADDRESSES: poolAddress });

        console.log('\n=== 13. EURC token checks and lend / clearing / withdraw on the fork (forge)');
        const r = spawnSync(
            'forge',
            ['test', '--mc', 'BaseEurcTokenForkTest', '-vv'],
            {
                cwd: ROOT,
                stdio: 'inherit',
                env: {
                    ...process.env,
                    FORK: '1',
                    EURC_FORK_URL: LOCAL,
                    EURC_LPM: b.LendingPoolManager.address,
                    EURC_CONTROLLER: b.KasuController.address,
                    EURC_ALLOWLIST: b.KasuAllowList.address,
                    EURC_CLEARING: b.ClearingCoordinator.address,
                    EURC_SV: b.SystemVariables.address,
                    EURC_USER_MANAGER: b.UserManager.address,
                    EURC_KASU_SAFE: chain.kasuMultisig,
                    EURC_POOL_ADMIN_SAFE: chain.poolAdminMultisig,
                    EURC_POOL_MANAGER_SAFE: chain.poolManagerMultisig,
                },
            },
        );
        if (r.status !== 0) fail('EURC fork test failed');
        console.log('\nREHEARSAL PASSED');
    } finally {
        stopFork(anvil);
        if (fs.existsSync(book)) {
            const kept = path.join(outDir, `rehearsal-${NETWORK}-addresses.json`);
            fs.renameSync(book, kept);
            console.log(`fork address book moved to ${path.relative(ROOT, kept)}`);
        }
        fs.writeFileSync(manifest, manifestBackup);
        // Fork batch files must never be mistaken for real ones (a rehearsal pool can get the real pool's address).
        for (const x of ['A', 'B', 'C']) {
            const f = path.join(outDir, `base-eurc-batch-${x}.json`);
            if (fs.existsSync(f)) fs.renameSync(f, path.join(outDir, `rehearsal-base-eurc-batch-${x}.json`));
        }
        const counts = path.join(outDir, 'base-eurc-batch-C.counts.json');
        if (fs.existsSync(counts)) fs.rmSync(counts);
    }
}

main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
