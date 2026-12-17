import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { assertLockedNetworkClean, CHAIN_CONFIGS, getChainConfig } from '../../scripts/_config/chains';
import { assertNoOverrides, FIXED_VARS, REFUSED_VARS } from '../../scripts/_config/lockedNetwork';
import { poolsToCheck } from '../../scripts/_utils/forkPools';
import { namedDeployer, resolvePhase1Admin } from '../../scripts/_utils/phaseAdmin';

const ROOT = path.join(__dirname, '..', '..');
const LOCKED = ['base-eurc', 'base-usdt'];
const OPEN = Object.keys(CHAIN_CONFIGS).filter((n) => !LOCKED.includes(n));
const CLASSIFIED = [...REFUSED_VARS, ...Object.keys(FIXED_VARS)];
const STRAY = '0x00000000000000000000000000000000000000aa';

/** Runs `fn` with exactly this environment; returns the names `fn` read from process.env. */
function withEnv<T>(env: NodeJS.ProcessEnv, fn: () => T): { result: T; read: Set<string> } {
    const real = process.env;
    const read = new Set<string>();
    process.env = new Proxy({ ...env } as NodeJS.ProcessEnv, {
        get: (target, name) => {
            if (typeof name === 'string') read.add(name);
            return target[name as string];
        },
    });
    try {
        return { result: fn(), read };
    } finally {
        process.env = real;
    }
}

describe('locked networks take their settings from chains.ts only', () => {
    it('are exactly the networks with expectedDeployer', () => {
        assert.deepEqual(Object.keys(CHAIN_CONFIGS).filter((n) => CHAIN_CONFIGS[n].expectedDeployer), LOCKED);
    });

    for (const network of LOCKED) {
        for (const v of CLASSIFIED) {
            it(`${network}: refuses ${v}`, () => {
                const refusal = new RegExp(`${network}: remove ${v} .*from the shell`);
                assert.throws(() => assertLockedNetworkClean(network, { [v]: STRAY }), refusal);
                assert.throws(() => withEnv({ [v]: STRAY }, () => getChainConfig(network)), refusal);
                assert.doesNotThrow(() => withEnv({ [v]: '' }, () => getChainConfig(network)), 'empty = not set');
            });
        }
        it(`${network}: accepts a fixed variable only when it equals the config`, () => {
            const safe = CHAIN_CONFIGS[network].kasuMultisig;
            const same = { DEPLOYMENT_MODE: 'lite', IS_TESTNET: 'false', DEPLOY_MOCK_USDC: 'false', NEW_PROXY_ADMIN_OWNER: safe.toLowerCase() };
            assert.doesNotThrow(() => assertLockedNetworkClean(network, same));
            for (const v of ['DEPLOY_MOCK_USDC', 'DEPLOY_SYSTEM_VARIABLES_TESTABLE', 'DEPLOY_UPDATES', 'USDC_IS_MOCK'])
                assert.throws(() => assertLockedNetworkClean(network, { [v]: 'true' }), new RegExp(`remove ${v} \\(only false`));
            assert.throws(() => assertLockedNetworkClean(network, { DEPLOYMENT_MODE: 'full' }), /only lite is accepted/);
        });
        it(`${network}: getChainConfig returns the chains.ts entry`, () => {
            assert.deepEqual(withEnv({}, () => getChainConfig(network)).result, CHAIN_CONFIGS[network]);
        });
        it(`${network}: the read-only checks look at the expected deployer, whatever the environment says`, async () => {
            const { result } = withEnv({ DEPLOYER_ADDRESS: STRAY, ADMIN_ADDRESS: STRAY }, () => [
                namedDeployer(network),
                resolvePhase1Admin(network),
            ]);
            assert.deepEqual(await Promise.all(result), [CHAIN_CONFIGS[network].expectedDeployer, CHAIN_CONFIGS[network].expectedDeployer]);
        });
    }

    it('names every variable and every env file that sets it, never a value', () => {
        const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'kasu-locked-'));
        fs.writeFileSync(path.join(dir, '.xdc.env'), `KASU_MULTISIG=${STRAY}\n`);
        fs.writeFileSync(path.join(dir, '.base.env'), `KASU_MULTISIG=${STRAY}\nPROTOCOL_FEE_CLAIMER=0xbb\n`);
        fs.writeFileSync(path.join(dir, '.base.env.example'), `KASU_MULTISIG=${STRAY}\n`);
        const env = { KASU_MULTISIG: STRAY, PROTOCOL_FEE_CLAIMER: '0xcc' };
        assert.throws(
            () => assertNoOverrides('base-usdt', CHAIN_CONFIGS['base-usdt'], env, dir),
            (e: Error) => {
                assert.match(e.message, /nothing sent/);
                assert.match(e.message, /remove KASU_MULTISIG from scripts\/_env\/\.base\.env and scripts\/_env\/\.xdc\.env$/m);
                assert.match(e.message, /remove PROTOCOL_FEE_CLAIMER from the shell and scripts\/_env\/\.base\.env$/m);
                assert.ok(!/0xaa|0xbb|0xcc|00aa/.test(e.message));
                return true;
            },
        );
    });

    it('leaves every other network as it was', () => {
        const all = Object.fromEntries(CLASSIFIED.map((v) => [v, STRAY]));
        for (const network of [...OPEN, 'some-new-chain']) assert.doesNotThrow(() => assertLockedNetworkClean(network, all));
        for (const network of OPEN) {
            const { DEPLOYMENT_MODE, ...env } = all;
            const c = withEnv(env, () => getChainConfig(network)).result;
            assert.deepEqual(c, {
                ...CHAIN_CONFIGS[network],
                wrappedNativeAddress: STRAY,
                usdcAddress: STRAY,
                nexeraIdSigner: STRAY,
                kasuMultisig: STRAY,
                poolManagerMultisig: STRAY,
                poolAdminMultisig: STRAY,
                protocolFeeClaimer: STRAY,
                lendingPoolAddresses: [STRAY],
            });
            assert.deepEqual(withEnv({}, () => getChainConfig(network)).result, CHAIN_CONFIGS[network]);
        }
    });

    // A new override in getChainConfig must be added to lockedNetwork.ts too.
    it('getChainConfig reads no variable that is not classified', () => {
        const env = { WRAPPED_NATIVE_ADDRESS: STRAY };
        for (const network of [...Object.keys(CHAIN_CONFIGS), 'some-new-chain']) {
            const e = LOCKED.includes(network) ? {} : env;
            const unclassified = [...withEnv(e, () => getChainConfig(network)).read].filter((v) => !CLASSIFIED.includes(v));
            assert.deepEqual(unclassified, [], network);
        }
        const source = fs.readFileSync(path.join(ROOT, 'scripts/_config/chains.ts'), 'utf8');
        const named = [...source.matchAll(/env\.([A-Z][A-Z0-9_]+)/g)].map((m) => m[1]);
        assert.ok(named.includes('KASU_MULTISIG'));
        assert.deepEqual(named.filter((v) => !CLASSIFIED.includes(v)), []);
    });
});

/** Variables the deploy path reads that cannot change what is deployed, who gets power, or what a gate compares. */
const ALLOWED: Record<string, string> = {
    FORK_DEPLOYER: 'local node only, and the deployer guard still applies',
    FORK_LENDING_POOL_ADDRESSES: 'local node only, read-only checks',
    DEPLOYER_ADDRESS: 'read-only checks, ignored on a locked network',
    ADMIN_ADDRESS: 'read-only checks, ignored on a locked network',
    DEPLOY_WRITE_ADDRESSES: 'whether the address book is written',
    VERIFY_SOURCE: 'explorer verification on or off',
    AUTO_VERIFY: 'explorer verification on or off',
    STATE_ONLY: 'validateDeployment without the bytecode comparison',
    DEBUG: 'output',
    BATCH: 'which batch to build',
    RPC_TIMEOUT_MS: 'RPC timeout',
    TENDERLY_ACCESS_KEY: 'simulation',
    TENDERLY_ACCOUNT_ID: 'simulation',
    TENDERLY_PROJECT_SLUG: 'simulation',
    ROLLOUT_OUT_DIR: 'output folder',
    ROLLOUT_SPLIT: 'Base batch only, refused on Lite',
    ROLLOUT_MULTISEND_CALL_ONLY: 'code hash pinned per Safe version',
    SAFE_NONCE: 'Safe nonce for the printed hash',
    LOG_CHUNK: 'log query size',
    ROLLOUT_FORK_DEPLOYER: 'local node only',
    ROLLOUT_PRICE_FIX: 'Base only',
    SHARE_RETURN_LENDER: 'Full batch only',
    SHARE_RETURN_TRANCHE: 'Full batch only',
    NEW_USER_MANAGER_IMPL: 'required input of the repair batch, checked against the compiled contract',
    NEW_TRANCHE_IMPL: 'required input of the repair batch, checked against the compiled contract',
    ACK_UNCHANGED_MISMATCH: 'upgrade batch: accepts findings by exact name or address',
    ACK_CURRENT_EPOCH_LOCKS: 'upgrade batch: accepts findings by exact name or address',
    ACK_ZERO_MIN_TRANCHES: 'upgrade batch: accepts findings by exact name or address',
    SIMULATION_RPC_URL: 'simulation',
    LENDING_POOL_ADDRESS: 'required input: the pool to act on',
};

const ENTRY_POINTS = [
    'deploy_1',
    'deploy_2',
    'deploy_3',
    'deploy/alignEpochAnchor',
    'deploy/deployKycSigner',
    'deploy/setKycSignerDirect',
    'deploy/rotateKycSigner',
    'deploy/buildPoolBatch',
    'deploy/buildBaseEurcPoolBatch',
    'rollout/buildBaseEurcBatch',
    'rollout/buildBaseUsdtBatch',
    'rollout/deployImplementations',
    'recovery/k1/buildActiveTrancheRepairBatch',
    'admin/epochGate',
    'admin/validateDeployment',
    'admin/transferAllProxyAdminOwnership',
    'lendingPools/createLendingPools',
    'lendingPools/grantAllPoolRoles',
    'lendingPools/grantLendingPoolRole',
    'smokeTests/validateDeploymentComplete',
    'smokeTests/checkPoolSetup',
    'smokeTests/checkEurcPoolSetup',
].map((f) => path.join(ROOT, 'scripts', `${f}.ts`));

/** The files and every script module they import, directly or not. */
function withImports(files: string[], seen = new Set<string>()): Set<string> {
    for (const f of files) {
        if (seen.has(f)) continue;
        seen.add(f);
        const targets = [...fs.readFileSync(f, 'utf8').matchAll(/from\s+['"](\.[^'"]+)['"]/g)]
            .map((m) => path.resolve(path.dirname(f), `${m[1]}.ts`))
            .filter((t) => t.startsWith(path.join(ROOT, 'scripts')) && fs.existsSync(t));
        withImports(targets, seen);
    }
    return seen;
}

const code = (f: string) => fs.readFileSync(f, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '').replace(/^\s*\/\/.*$/gm, '');

describe('every variable on the deploy path has a decision', () => {
    it('is refused, fixed or listed as harmless', () => {
        const undecided: string[] = [];
        for (const f of withImports(ENTRY_POINTS)) {
            const names = [...code(f).matchAll(/(?:\benv\.|(?:resolveBooleanEnv|requireEnv\w*|optionalEnv|list)\(\s*')([A-Z][A-Z0-9_]+)/g)].map((m) => m[1]);
            for (const v of names) if (!CLASSIFIED.includes(v) && !(v in ALLOWED)) undecided.push(`${path.relative(ROOT, f)}: ${v}`);
        }
        assert.deepEqual(undecided, []);
    });
    it('DEPLOYER_ADDRESS and ADMIN_ADDRESS never reach a signing script', () => {
        for (const f of withImports(ENTRY_POINTS)) {
            const reads = /env\.(DEPLOYER|ADMIN)_ADDRESS/.test(code(f));
            if (reads) assert.equal(path.relative(ROOT, f), 'scripts/_utils/phaseAdmin.ts');
            if (/phaseAdmin'/.test(code(f)))
                assert.match(path.relative(ROOT, f), /^scripts\/(smokeTests\/validateDeploymentComplete|admin\/validateDeployment)\.ts$/);
        }
    });
    it('hardhat.config.ts and getAccounts run the refusal', () => {
        assert.match(code(path.join(ROOT, 'hardhat.config.ts')), /extendEnvironment\(\(hre\) => assertLockedNetworkClean\(hre\.network\.name\)\)/);
        const getAccounts = code(path.join(ROOT, 'scripts/_modules/getAccounts.ts'));
        assert.ok(getAccounts.indexOf('assertLockedNetworkClean(networkName)') > getAccounts.indexOf('loadNetworkEnvNonSigner(networkName)'));
        assert.ok(getAccounts.indexOf('assertLockedNetworkClean(networkName)') < getAccounts.indexOf('await resolveSigners(networkName)'));
    });
});

describe('FORK_LENDING_POOL_ADDRESSES', () => {
    it('adds pools on a local node and is refused elsewhere', () => {
        const env = { FORK_LENDING_POOL_ADDRESSES: '0x1, 0x2' };
        assert.deepEqual(poolsToCheck(['0x0'], 'http://127.0.0.1:8547', env), ['0x0', '0x1', '0x2']);
        assert.throws(() => poolsToCheck([], 'https://mainnet.base.org', env), /local fork only/);
        assert.deepEqual(poolsToCheck(['0x0'], 'https://mainnet.base.org', { FORK_LENDING_POOL_ADDRESSES: '' }), ['0x0']);
    });
});
