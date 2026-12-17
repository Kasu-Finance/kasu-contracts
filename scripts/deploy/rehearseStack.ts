/**
 * Fork rehearsal of one or more extra Base stacks (base-eurc, base-usdt; scripts/_config/assetStacks.ts) on ONE local
 * fork, in the exact order of the runbooks (ops/plans/eurc-chain-runbook.md, usdt-chain-runbook.md in the workspace
 * repo), as the REAL deployer from its real nonce, without its key (anvil impersonation through FORK_DEPLOYER, refused
 * off a local node). For each stack, in the order given:
 *
 *   refusals (wrong deployer, wrong node, stray overrides) → deploy_1 → refusals (epoch gate and deploy_3 before the anchor)
 *   → alignEpochAnchor → epochGate → deployKycSigner → setKycSignerDirect → deploy_2 → epochGate → deploy_3 → epochGate
 *   → smoke → validateDeployment → dry run of the explorer verification → pool batches A–C built by buildPoolBatch.ts and executed from the impersonated Safes
 *   → read-back → refusals (a stranger with a pool role, terms that differ from the plan) → smoke with the pool → refusals (batches against another stack's contracts) → token/flow fork test
 *
 * With several stacks, the earlier ones are checked again at the end, and no proxy, beacon or signer may be in two address books.
 *
 * Usage:
 *   ROLLOUT_FORK_SOURCE_URL=https://mainnet.base.org \
 *     npx ts-node --transpile-only scripts/deploy/rehearseStack.ts 0x<deployer> base-usdt
 *   ... rehearseStack.ts 0x<deployer> base-eurc base-usdt      (EURC first, then USDT from the same deployer)
 *
 * The fork writes .openzeppelin/<network>-addresses.json and, through the upgrades plugin, may touch the shared OZ
 * manifest .openzeppelin/base.json. Both are fork state: the books are moved to scripts/deploy/out/ at the end and the
 * manifest is restored byte for byte, also on failure. Refuses to run when a book of a stack to rehearse already exists
 * (after the real deployment there is nothing left to rehearse); a sibling that is really deployed keeps its book.
 * Env: ROLLOUT_FORK_PORT (default 8547), ROLLOUT_FORK_ATTACH=1 (use a node already on that port).
 */
import fs from 'fs';
import path from 'path';
import { spawnSync } from 'child_process';
import { Contract, getAddress, Interface, JsonRpcProvider } from 'ethers';
import { ASSET_STACKS, AssetStack, getAssetStack } from '../_config/assetStacks';
import { CHAIN_CONFIGS } from '../_config/chains';
import { IFACE, PoolPlan, ROLE } from './poolBatchLib';
import { LendingPoolFactory__factory } from '../../typechain-types';
import { ANVIL_ACCOUNT_0, fail, LOCAL, ROOT, run, sendAs, startFork, stopFork } from '../rollout/forkTools';
import { poolRoleId } from './roleHolders';

const OUT_DIR = path.join(__dirname, 'out');
const bookPath = (network: string) => path.join(ROOT, '.openzeppelin', `${network}-addresses.json`);
const batchPath = (network: string, x: string) => path.join(OUT_DIR, `${network}-batch-${x}.json`);
const readBook = (network: string) => JSON.parse(fs.readFileSync(bookPath(network), 'utf8'));

// Raw RPC: ethers caches getTransactionCount until the event loop turns, which a spawnSync in between prevents.
const nonceOf = async (provider: JsonRpcProvider, address: string) =>
    Number(await provider.send('eth_getTransactionCount', [address, 'latest']));

type Hardhat = (script: string, label: string, extra?: NodeJS.ProcessEnv) => void;
type Refusal = (script: string, label: string, expected: RegExp, extra?: NodeJS.ProcessEnv) => void;

function hardhatFor(network: string, env: NodeJS.ProcessEnv): { hh: Hardhat; refused: Refusal; expectLine: Refusal } {
    const args = (script: string) => ['hardhat', '--network', network, 'run', script];
    return {
        hh: (script, label, extra = {}) => run('npx', args(script), { ...env, ...extra }, `${network}: ${label}`),
        // The script must fail AND say why: a crash for another reason is not a refusal.
        refused: (script, label, expected, extra = {}) => {
            console.log(`\n=== ${network}: REFUSAL: ${label}`);
            const r = spawnSync('npx', args(script), { cwd: ROOT, env: { ...env, ...extra }, encoding: 'utf8' });
            const output = `${r.stdout}\n${r.stderr}`;
            if (r.status === 0) fail(`${label}: the script did not refuse\n${output}`);
            const line = output.split('\n').find((l) => expected.test(l));
            if (!line) fail(`${label}: failed, but not with ${expected}\n${output}`);
            console.log(`  refused as expected (exit ${r.status}): ${line.trim()}`);
        },
        // The script must pass AND print the line.
        expectLine: (script, label, expected, extra = {}) => {
            console.log(`\n=== ${network}: ${label}`);
            const r = spawnSync('npx', args(script), { cwd: ROOT, env: { ...env, ...extra }, encoding: 'utf8' });
            console.log(r.stdout);
            if (r.status !== 0 || !r.stdout.split('\n').some((l) => expected.test(l))) fail(`${label}: no ${expected}\n${r.stderr}`);
        },
    };
}

async function rehearseStack(stack: AssetStack, deployer: string, provider: JsonRpcProvider, env: NodeJS.ProcessEnv) {
    const { network, symbol } = stack;
    const chain = CHAIN_CONFIGS[network];
    const { hh, refused, expectLine } = hardhatFor(network, env);
    const book = bookPath(network);
    const planVar = `${symbol}_POOL_PLAN`;
    // base-eurc runs its documented entry points, the other stacks the generic ones
    const builder = network === 'base-eurc' ? 'scripts/deploy/buildBaseEurcPoolBatch.ts' : 'scripts/deploy/buildPoolBatch.ts';
    const checker = network === 'base-eurc' ? 'scripts/smokeTests/checkEurcPoolSetup.ts' : 'scripts/smokeTests/checkPoolSetup.ts';

    // a value meant for another network (any env file reaches every network) must stop the script before it sends
    const strayOverride = (script: string, name: string, value: string = ANVIL_ACCOUNT_0, extra: NodeJS.ProcessEnv = {}) =>
        refused(script, `${path.basename(script, '.ts')} with a stray ${name}`, new RegExp(`${network}: remove ${name} from the shell`), { ...extra, [name]: value });

    const startNonce = await nonceOf(provider, deployer);
    const forkBlock = Number(await provider.send('eth_blockNumber', []));
    console.log(`\n######## ${network}: fork block ${forkBlock}, deployer ${deployer} nonce ${startNonce}`);

    const strangerNonce = await nonceOf(provider, ANVIL_ACCOUNT_0);
    refused('scripts/deploy_1.ts', 'deploy_1 with a wrong deployer', /DEPLOYER GUARD FAILED, nothing sent/, {
        FORK_DEPLOYER: ANVIL_ACCOUNT_0,
        DEPLOYER_ADDRESS: ANVIL_ACCOUNT_0,
        ADMIN_ADDRESS: ANVIL_ACCOUNT_0,
    });
    refused('scripts/deploy_1.ts', 'deploy_1 on a local node that is not declared a rehearsal', /RPC REFUSED, nothing sent.*127\.0\.0\.1/, { FORK_DEPLOYER: '' });
    refused('scripts/deploy_1.ts', 'deploy_1 with FORK_DEPLOYER and a public node', /RPC REFUSED, nothing sent.*FORK_DEPLOYER is for a local fork only/, {
        BASE_RPC_URL: 'https://mainnet.base.org',
    });
    strayOverride('scripts/deploy_1.ts', 'MANIFEST_DEFAULT_DIR', OUT_DIR);
    strayOverride('scripts/deploy_1.ts', 'USDC_ADDRESS', CHAIN_CONFIGS.base.usdcAddress);
    strayOverride('scripts/deploy_1.ts', 'KASU_MULTISIG');
    strayOverride('scripts/deploy_1.ts', 'PROTOCOL_FEE_CLAIMER');
    if (fs.existsSync(book)) fail('a refused deploy_1 wrote an address book');
    if ((await nonceOf(provider, deployer)) !== startNonce || (await nonceOf(provider, ANVIL_ACCOUNT_0)) !== strangerNonce)
        fail('a refused deploy_1 sent a transaction');

    hh('scripts/deploy_1.ts', '1. deploy_1 (18 proxies and beacons, Lite)');
    const afterDeploy1 = await nonceOf(provider, deployer);
    refused('scripts/admin/epochGate.ts', 'epoch gate before the anchor is aligned', /EPOCH GATE FAILED: currentEpochNumber/);
    refused('scripts/deploy_3.ts', 'deploy_3 before the anchor is aligned', /epoch gate failed against base; nothing sent/);
    strayOverride('scripts/deploy/alignEpochAnchor.ts', 'KASU_MULTISIG');
    if ((await nonceOf(provider, deployer)) !== afterDeploy1) fail('a refused deploy_3 or alignEpochAnchor sent a transaction');

    hh('scripts/deploy/alignEpochAnchor.ts', '2. align the epoch anchor (number only)');
    hh('scripts/admin/epochGate.ts', '3. EPOCH GATE (after the anchor)');
    const afterAnchor = await nonceOf(provider, deployer);
    strayOverride('scripts/admin/epochGate.ts', 'EPOCH_REFERENCE_NETWORK', network); // would compare the stack with itself
    strayOverride('scripts/deploy/deployKycSigner.ts', 'KYC_SIGNER_KEY_ADDRESS');
    if ((await nonceOf(provider, deployer)) !== afterAnchor) fail('a refused deployKycSigner sent a transaction');
    hh('scripts/deploy/deployKycSigner.ts', '4. deploy KasuKycSigner', { DEPLOY_WRITE_ADDRESSES: 'true' });
    hh('scripts/deploy/setKycSignerDirect.ts', '5. allow list -> KasuKycSigner (replaces the placeholder)');
    const beforeRoles = await nonceOf(provider, deployer);
    strayOverride('scripts/deploy_2.ts', 'KASU_MULTISIG');
    strayOverride('scripts/deploy_2.ts', 'PROTOCOL_FEE_CLAIMER');
    strayOverride('scripts/deploy_3.ts', 'KASU_MULTISIG');
    if ((await nonceOf(provider, deployer)) !== beforeRoles) fail('a refused deploy_2 or deploy_3 sent a transaction');
    hh('scripts/deploy_2.ts', '6. deploy_2 (roles to the Safes)');
    hh('scripts/admin/epochGate.ts', '7. EPOCH GATE (before the handover)');
    hh('scripts/deploy_3.ts', '8. deploy_3 (ownership to the Kasu Safe, deployer admin revoked)');
    hh('scripts/admin/epochGate.ts', '9. EPOCH GATE (after the handover)');
    hh('scripts/smokeTests/validateDeploymentComplete.ts', '10. smoke test');
    hh('scripts/admin/validateDeployment.ts', '11. validateDeployment (bytecode + state)', { AUTO_VERIFY: 'false' });

    const b = readBook(network);
    const contracts = Object.keys(b).filter((k) => !['network', 'startBlock', 'deployment', 'USDC'].includes(k));
    console.log(`\naddress book: ${contracts.length} contracts`);
    for (const k of contracts) console.log(`  ${k.padEnd(28)}${b[k].address}`);
    console.log(`deployer nonce ${startNonce} -> ${await nonceOf(provider, deployer)}`);

    // the explorer verification of the real run, up to the submission: the constructor arguments are found for every one
    for (const [script, type, what] of [
        ['scripts/admin/verifyProxies.ts', 'TransparentProxy', 'proxies'],
        ['scripts/admin/verifyBeacons.ts', 'BeaconProxy', 'beacons'],
    ]) {
        const count = contracts.filter((k) => b[k].proxyType === type).length;
        expectLine(script, `11b. dry run of ${path.basename(script)}`, new RegExp(`^DRY RUN: ${count} ${what}, nothing submitted`), { DRY_RUN: 'true' });
    }

    // a signer rotation prepared now has nothing to roll back to: never the signer of the older chains
    const kycBatch = (x: string) => path.join(__dirname, 'safe-batches', `${network}-kyc-signer-${x}.json`);
    if (fs.existsSync(kycBatch('rotate')) || fs.existsSync(kycBatch('rollback'))) fail(`${network} KYC signer batches exist already`);
    try {
        expectLine('scripts/deploy/rotateKycSigner.ts', '11c. rotateKycSigner writes no rollback batch', /^Rollback target: none/);
        if (!fs.existsSync(kycBatch('rotate')) || fs.existsSync(kycBatch('rollback'))) fail('expected a rotate batch and no rollback batch');
    } finally {
        for (const x of ['rotate', 'rollback']) fs.rmSync(kycBatch(x), { force: true });
    }

    // Pool set-up batches A–C exactly as the Safes will sign them (a throwaway test pool on the fork).
    const planPath = path.join(OUT_DIR, `rehearsal-${symbol.toLowerCase()}-pool-plan.json`);
    const plan: PoolPlan = {
        pools: [
            {
                poolName: `Rehearsal ${symbol}`,
                poolSymbol: `r${symbol}`,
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
    const writePlan = () => fs.writeFileSync(planPath, JSON.stringify(plan, null, 2));
    const batch = (x: string, what: string) => {
        hh(builder, `12${x.toLowerCase()}. build batch ${x} (${what})`, { [planVar]: planPath, BATCH: x });
        hh('scripts/deploy/forkExecuteSafeBatch.ts', `12${x.toLowerCase()}. execute batch ${x} from its Safe`, { BATCH_FILE: batchPath(network, x) });
    };
    writePlan();
    for (const name of ['KASU_MULTISIG', 'PROTOCOL_FEE_CLAIMER', 'POOL_ADMIN_MULTISIG'])
        strayOverride(builder, name, ANVIL_ACCOUNT_0, { [planVar]: planPath, BATCH: 'A' });
    if (fs.existsSync(batchPath(network, 'A'))) fail('a refused batch was written');
    batch('A', 'createPool, epoch gate first');
    const poolCreatedTopic = LendingPoolFactory__factory.createInterface().getEvent('PoolCreated')!.topicHash;
    const created = await provider.getLogs({ address: b.LendingPoolFactory.address, topics: [poolCreatedTopic], fromBlock: forkBlock + 1, toBlock: 'latest' }); // local blocks only: no upstream log query
    if (created.length !== 1) fail(`expected one PoolCreated log, got ${created.length}`);
    const poolAddress: string = '0x' + created[0].topics[1].slice(26);
    const tranches: string[] = await new Contract(poolAddress, ['function lendingPoolTranches() view returns (address[])'], provider).lendingPoolTranches();
    plan.pools[0].address = poolAddress;
    plan.pools[0].fixedTerm = [
        { tranche: tranches[tranches.length - 1], epochLockDuration: 52, epochInterestRate: '1500000000000000', whitelistedOnly: true, allowlist: [chain.poolManagerMultisig] },
    ];
    writePlan();
    batch('B', `pool roles on the ${symbol} controller`);
    batch('C', '12-month fixed term + allowlist');
    hh(checker, '12d. read-back of batches A–C', { [planVar]: planPath, FORK_LENDING_POOL_ADDRESSES: poolAddress });
    // The read-back must fail on a role nobody planned, however it was granted, and on any other terms.
    const checkerEnv = { [planVar]: planPath, FORK_LENDING_POOL_ADDRESSES: poolAddress };
    const plainGrant = new Interface(['function grantRole(bytes32 role, address account)']);
    for (const [how, from, data] of [
        ['grantLendingPoolRole', chain.poolAdminMultisig, IFACE.encodeFunctionData('grantLendingPoolRole', [poolAddress, ROLE.ROLE_POOL_MANAGER, ANVIL_ACCOUNT_0])],
        ['plain grantRole', chain.kasuMultisig, plainGrant.encodeFunctionData('grantRole', [poolRoleId(poolAddress, ROLE.ROLE_POOL_FUNDS_MANAGER), ANVIL_ACCOUNT_0])],
    ]) {
        const snapshot: string = await provider.send('evm_snapshot', []);
        await sendAs(provider, from, [{ to: b.KasuController.address, data }], how);
        refused(checker, `read-back with a stranger holding a pool role (${how})`, new RegExp(`extra holder ${ANVIL_ACCOUNT_0}`, 'i'), checkerEnv);
        await provider.send('evm_revert', [snapshot]);
    }
    const otherPlan = path.join(OUT_DIR, `rehearsal-${symbol.toLowerCase()}-other-plan.json`);
    const [pool] = plan.pools;
    const [term] = pool.fixedTerm!;
    for (const [what, expected, changed] of [
        ['rate', /epoch interest rate \d+, the plan says 7/, { ...pool, fixedTerm: [{ ...term, epochInterestRate: '7' }] }],
        ['lock', /lock \(epochs\) 52, the plan says 26/, { ...pool, fixedTerm: [{ ...term, epochLockDuration: 26 }] }],
        ['whitelist flag', /status WHITELISTED_ONLY, the plan says EVERYONE/, { ...pool, fixedTerm: [{ ...term, whitelistedOnly: false }] }],
        ['draw recipient', /draw recipient .*, the plan says/, { ...pool, drawRecipient: ANVIL_ACCOUNT_0 }],
    ] as [string, RegExp, typeof pool][]) {
        fs.writeFileSync(otherPlan, JSON.stringify({ pools: [changed] }));
        refused(checker, `read-back with another ${what} in the plan`, expected, { ...checkerEnv, [planVar]: otherPlan });
    }
    fs.rmSync(otherPlan);
    hh('scripts/smokeTests/validateDeploymentComplete.ts', '12e. smoke test with the pool', { FORK_LENDING_POOL_ADDRESSES: poolAddress });

    // A book holding another stack's manager and controller (a copy-paste slip) must never become a batch: with the
    // other stack's book present, and with it missing (sibling not deployed, or deployed and not committed).
    const ownBook = fs.readFileSync(book);
    for (const other of ['base', ...siblings(network)]) {
        if (!fs.existsSync(bookPath(other))) {
            console.log(`\n=== ${network}: ${other} has no address book (not deployed): nothing to swap in`);
            continue;
        }
        const foreign = readBook(other);
        const swapped = { ...b, KasuController: foreign.KasuController, LendingPoolManager: foreign.LendingPoolManager };
        const hidden = `${bookPath(other)}.hidden`;
        try {
            fs.writeFileSync(book, JSON.stringify(swapped, null, 4));
            for (const x of ['B', 'C']) {
                fs.rmSync(batchPath(network, x), { force: true });
                refused(builder, `batch ${x} against the ${other} contracts`, new RegExp(`is a ${other} contract`), { [planVar]: planPath, BATCH: x });
            }
            fs.renameSync(bookPath(other), hidden);
            // (an address can also be in a retired network's book: Base USDC's manager address exists on Plume too)
            const withoutBook = new RegExp(`does not lend ${chain.usdcAddress}|is a [a-z-]+ contract`);
            for (const x of ['B', 'C'])
                refused(builder, `batch ${x} against the ${other} contracts, ${other} book missing`, withoutBook, { [planVar]: planPath, BATCH: x });
            if (['B', 'C'].some((x) => fs.existsSync(batchPath(network, x)))) fail('a refused batch was written');
        } finally {
            if (fs.existsSync(hidden)) fs.renameSync(hidden, bookPath(other));
            fs.writeFileSync(book, ownBook);
        }
    }

    console.log(`\n=== ${network}: 13. ${symbol} token checks and lend / clearing / withdraw on the fork (forge)`);
    const r = spawnSync('forge', ['test', '--mc', stack.tokenForkTest, '-vv'], {
        cwd: ROOT,
        stdio: 'inherit',
        env: {
            ...process.env,
            FORK: '1',
            [`${symbol}_FORK_URL`]: LOCAL,
            [`${symbol}_TOKEN`]: chain.usdcAddress,
            [`${symbol}_LPM`]: b.LendingPoolManager.address,
            [`${symbol}_CONTROLLER`]: b.KasuController.address,
            [`${symbol}_ALLOWLIST`]: b.KasuAllowList.address,
            [`${symbol}_CLEARING`]: b.ClearingCoordinator.address,
            [`${symbol}_SV`]: b.SystemVariables.address,
            [`${symbol}_USER_MANAGER`]: b.UserManager.address,
            [`${symbol}_FEE_MANAGER`]: b.FeeManager.address,
            [`${symbol}_FEE_RECEIVER`]: chain.protocolFeeReceiver,
            [`${symbol}_KASU_SAFE`]: chain.kasuMultisig,
            [`${symbol}_POOL_ADMIN_SAFE`]: chain.poolAdminMultisig,
            [`${symbol}_POOL_MANAGER_SAFE`]: chain.poolManagerMultisig,
        },
    });
    if (r.status !== 0) fail(`${symbol} fork test failed`);
    return poolAddress;
}

/** The other extra stacks on Base. */
function siblings(network: string): string[] {
    return Object.keys(ASSET_STACKS).filter((n) => n !== network);
}

/**
 * No proxy, beacon or KasuKycSigner may be in two books on Base. Implementations may: the upgrades plugin points a proxy
 * at an identical implementation already in the shared manifest (same bytecode, same constructor arguments, so only
 * contracts that know nothing of their stack). Those are listed, and must be the same contract in both books.
 */
function assertSeparateStacks(networks: string[]) {
    const contracts = new Map<string, string>();
    const implementations = new Map<string, { network: string; key: string }>();
    for (const n of networks) {
        for (const [key, v] of Object.entries(readBook(n)) as [string, { address?: string; implementation?: string }][]) {
            if (key === 'USDC' || !v?.address) continue; // the asset, not a Kasu contract
            const address = getAddress(v.address);
            const seen = contracts.get(address);
            if (seen) fail(`${key} ${address} is in the ${seen} and the ${n} address books`);
            contracts.set(address, n);
            if (!v.implementation) continue;
            const implementation = getAddress(v.implementation);
            const first = implementations.get(implementation);
            if (!first) implementations.set(implementation, { network: n, key });
            else if (first.key !== key) fail(`${implementation} is ${first.key} on ${first.network} and ${key} on ${n}`);
            else console.log(`  shared implementation: ${key} ${implementation} (${first.network}, ${n})`);
        }
    }
    console.log(`${networks.join(', ')}: ${contracts.size} proxies, beacons and signers, none shared`);
}

export async function rehearse(deployerArg: string | undefined, networks: string[]) {
    const deployer = deployerArg ?? fail('usage: <deployer address> <network> [<network> ...]');
    if (!/^0x[0-9a-fA-F]{40}$/.test(deployer)) fail(`not an address: ${deployer}`);
    if (networks.length === 0 || new Set(networks).size !== networks.length) fail('name each network to rehearse once');
    const stacks = networks.map(getAssetStack);
    const source = process.env.ROLLOUT_FORK_SOURCE_URL ?? fail('ROLLOUT_FORK_SOURCE_URL not set');
    for (const n of networks)
        if (fs.existsSync(bookPath(n))) fail(`${bookPath(n)} exists: the deployment is real (or a rehearsal left it), nothing to rehearse`);
    const manifest = path.join(ROOT, '.openzeppelin', 'base.json');
    const manifestBackup = fs.readFileSync(manifest);
    fs.mkdirSync(OUT_DIR, { recursive: true });

    const { anvil, provider } = await startFork(source, CHAIN_CONFIGS.base.chainId);
    const env: NodeJS.ProcessEnv = {
        ...process.env,
        BASE_RPC_URL: LOCAL,
        FORK_DEPLOYER: deployer,
        DEPLOYER_ADDRESS: deployer,
        ADMIN_ADDRESS: deployer,
        VERIFY_SOURCE: 'false', // never submit fork addresses to the explorer
    };
    delete env.ROLLOUT_FORK_SOURCE_URL;
    try {
        const pools: Record<string, string> = {};
        for (const s of stacks) pools[s.network] = await rehearseStack(s, deployer, provider, env);
        console.log('\n=== the stacks on Base are separate');
        assertSeparateStacks(['base', ...Object.keys(ASSET_STACKS).filter((n) => fs.existsSync(bookPath(n)))]);
        // the later deployments left the earlier ones alone
        for (const n of networks.slice(0, -1)) {
            const { hh } = hardhatFor(n, env);
            hh('scripts/admin/epochGate.ts', '14. EPOCH GATE again, after the later stacks');
            hh('scripts/smokeTests/validateDeploymentComplete.ts', '14. smoke test again', { FORK_LENDING_POOL_ADDRESSES: pools[n] });
            hh('scripts/admin/validateDeployment.ts', '14. validateDeployment again', { AUTO_VERIFY: 'false' });
        }
        console.log(`\nREHEARSAL PASSED (${networks.join(', then ')})`);
    } finally {
        stopFork(anvil);
        fs.writeFileSync(manifest, manifestBackup);
        for (const n of networks) {
            if (fs.existsSync(bookPath(n))) {
                const kept = path.join(OUT_DIR, `rehearsal-${n}-addresses.json`);
                fs.renameSync(bookPath(n), kept);
                console.log(`fork address book moved to ${path.relative(ROOT, kept)}`);
            }
            // Fork batch files must never be mistaken for real ones (a rehearsal pool can get the real pool's address).
            for (const x of ['A', 'B', 'C'])
                if (fs.existsSync(batchPath(n, x))) fs.renameSync(batchPath(n, x), path.join(OUT_DIR, `rehearsal-${n}-batch-${x}.json`));
            fs.rmSync(path.join(OUT_DIR, `${n}-batch-C.counts.json`), { force: true });
        }
    }
}

if (require.main === module) {
    rehearse(process.argv[2], process.argv.slice(3)).catch((error) => {
        console.error(error);
        process.exitCode = 1;
    });
}
