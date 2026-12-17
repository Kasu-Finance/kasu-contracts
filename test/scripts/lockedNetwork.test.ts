import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import ts from 'typescript';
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

    // Read by a dependency or by the rehearsal path, so no scan of our scripts would miss them in the list.
    it('refuse the upgrades plugin manifest folder and the unguarded fork signers', () => {
        for (const network of LOCKED)
            for (const v of ['MANIFEST_DEFAULT_DIR', 'ROLLOUT_FORK_DEPLOYER', 'KASU_FORK_IMPERSONATE'])
                assert.throws(() => assertLockedNetworkClean(network, { [v]: STRAY }), new RegExp(`remove ${v} from the shell`));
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
    DRY_RUN: 'verifyProxies, verifyBeacons: print and submit nothing',
    ETHERSCAN_API_KEY: 'explorer verification',
    BEACON_PROXY_ADDRESSES: 'explorer verification',
    BASE_RPC_URL: 'which node; checked by lockedRpc.ts',
    BASE_CHECK_RPC_URL: 'second node of the pool check; checked by lockedRpc.ts and secondSource.ts',
    XDC_RPC_URL: 'another chain',
    PLUME_RPC_URL: 'another chain',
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
    'admin/verifyProxies',
    'admin/verifyBeacons',
    'lendingPools/createLendingPools',
    'lendingPools/grantAllPoolRoles',
    'lendingPools/grantLendingPoolRole',
    'smokeTests/validateDeploymentComplete',
    'smokeTests/checkPoolSetup',
    'smokeTests/checkEurcPoolSetup',
    'smokeTests/checkRpc',
]
    .map((f) => path.join(ROOT, 'scripts', `${f}.ts`))
    .concat(path.join(ROOT, 'hardhat.config.ts'));

/** The files and every script module they import, directly or not. */
function withImports(files: string[], seen = new Set<string>()): Set<string> {
    for (const f of files) {
        if (seen.has(f)) continue;
        seen.add(f);
        const targets = [...fs.readFileSync(f, 'utf8').matchAll(/(?:from\s+|import\s+|import\(\s*|require\(\s*)['"](\.[^'"]+)['"]/g)]
            .map((m) => path.resolve(path.dirname(f), `${m[1]}.ts`))
            .filter((t) => t.startsWith(path.join(ROOT, 'scripts')) && fs.existsSync(t));
        withImports(targets, seen);
    }
    return seen;
}

const code = (f: string) => fs.readFileSync(f, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '').replace(/^\s*\/\/.*$/gm, '');

type EnvReads = { names: string[]; opaque: string[] };

/** Helpers that take a variable's name; a call with anything but a literal hides the name. */
const ENV_HELPER = /^(resolveBooleanEnv|requireEnv\w*|optionalEnv|list)$/;

/**
 * Every use of the environment in a file: `names` read as `process.env.NAME`, `env.NAME` or through a helper, and
 * `opaque` for every other use (bracketed, destructured, passed on, `process` itself handed around), as source text.
 */
function envReads(file: string, text = fs.readFileSync(file, 'utf8')): EnvReads {
    const source = ts.createSourceFile(file, text, ts.ScriptTarget.Latest, true);
    const out: EnvReads = { names: [], opaque: [] };
    const isEnv = (n: ts.Node): boolean =>
        (ts.isPropertyAccessExpression(n) && n.name.text === 'env' && /^(globalThis\.|global\.)?process$/.test(n.expression.getText())) ||
        (ts.isIdentifier(n) && n.text === 'env' && !isDeclaredName(n));
    // a property, parameter or variable called env is not a read of it
    const isDeclaredName = (n: ts.Identifier): boolean => {
        const p = n.parent;
        return (
            (ts.isPropertyAccessExpression(p) && p.name === n) ||
            ((ts.isParameter(p) || ts.isVariableDeclaration(p) || ts.isPropertyAssignment(p) || ts.isPropertySignature(p)) && p.name === n)
        );
    };
    const opaque = (n: ts.Node) => out.opaque.push(n.getText().replace(/\s+/g, ' ').slice(0, 90));
    const visit = (n: ts.Node): void => {
        if (isEnv(n)) {
            const p = n.parent;
            if (ts.isPropertyAccessExpression(p) && p.expression === n) out.names.push(p.name.text);
            else opaque(p);
            return;
        }
        if (ts.isIdentifier(n) && n.text === 'process' && !isDeclaredName(n)) {
            const p = n.parent;
            if (!(ts.isPropertyAccessExpression(p) && (p.expression === n || p.name === n))) opaque(p);
        }
        if (ts.isCallExpression(n) && ts.isIdentifier(n.expression) && ENV_HELPER.test(n.expression.text)) {
            const arg = n.arguments[0];
            if (arg && ts.isStringLiteralLike(arg)) out.names.push(arg.text);
            else opaque(n);
        }
        ts.forEachChild(n, visit);
    };
    visit(source);
    return out;
}

/** The only places that may use the environment without naming the variable, and why each one is safe. */
const DEFAULT_PARAM = { 'env: NodeJS.ProcessEnv = process.env': 'default of a parameter tests replace; the body reads env.NAME, scanned as a name' };
const LITERAL_CALLS = 'the name comes from calls with a literal, scanned as a name';
const OPAQUE_ALLOWED: Record<string, Record<string, string>> = {
    'scripts/_config/chains.ts': { ...DEFAULT_PARAM, 'assertNoOverrides(networkName, config, env)': 'hands it to the refusal itself' },
    'scripts/_config/lockedNetwork.ts': { ...DEFAULT_PARAM, 'env[v]': 'the refusal, over REFUSED_VARS and FIXED_VARS' },
    'scripts/_config/lockedRpc.ts': { ...DEFAULT_PARAM, 'assertLockedRpcUrl(network, url, env)': 'hands it to the URL check, which reads env.FORK_DEPLOYER' },
    'scripts/_utils/env.ts': { 'process.env[name]': LITERAL_CALLS, 'requireEnv(name)': LITERAL_CALLS },
    'scripts/_utils/eventLogs.ts': DEFAULT_PARAM,
    'scripts/_utils/forkPools.ts': DEFAULT_PARAM,
    'scripts/_utils/secondSource.ts': {
        ...DEFAULT_PARAM,
        'assertLockedRpc(network, url, reader, env)': 'the RPC check itself, for the second node',
        'assertLockedRpcUrl(network, firstUrl, env)': 'the RPC check itself, before a fork rehearsal skips the second node',
    },
    'scripts/_utils/localNode.ts': DEFAULT_PARAM,
    'scripts/_utils/networkEnv.ts': {
        ...DEFAULT_PARAM,
        'env[k]': 'loads a network file into the environment, before the refusal looks at it',
        'env[v]': 'legacySignerKeys, a comparison over plain objects',
    },
    'scripts/_utils/rpcTimeout.ts': DEFAULT_PARAM,
    'scripts/deploy/poolBatchContext.ts': { 'process.env[planVar]': '<SYMBOL>_POOL_PLAN, the plan file the operator names' },
    'scripts/deploy_1.ts': { 'process.env[name]': LITERAL_CALLS },
    'scripts/rollout/buildUpgradeBatch.ts': { 'process.env[name]': LITERAL_CALLS },
};

describe('every variable on the deploy path has a decision', () => {
    it('is refused, fixed or listed as harmless', () => {
        const undecided: string[] = [];
        for (const f of withImports(ENTRY_POINTS))
            for (const v of envReads(f).names) if (!CLASSIFIED.includes(v) && !(v in ALLOWED)) undecided.push(`${path.relative(ROOT, f)}: ${v}`);
        assert.deepEqual(undecided, []);
    });
    it('is read by its name: any other use of process.env is on the short list', () => {
        const found: Record<string, string[]> = {};
        for (const f of withImports(ENTRY_POINTS)) {
            const { opaque } = envReads(f);
            if (opaque.length > 0) found[path.relative(ROOT, f)] = [...new Set(opaque)].sort();
        }
        const allowed = Object.fromEntries(Object.entries(OPAQUE_ALLOWED).map(([f, uses]) => [f, Object.keys(uses).sort()]));
        assert.deepEqual(found, allowed);
    });
    it('the scan sees every way to read a variable', () => {
        const of = (text: string) => envReads('x.ts', text);
        assert.deepEqual(of('const a = process.env.KASU_A ?? env.KASU_B;'), { names: ['KASU_A', 'KASU_B'], opaque: [] });
        assert.deepEqual(of("requireEnv('KASU_C'); // process.env[x]"), { names: ['KASU_C'], opaque: [] });
        for (const text of [
            "process.env['KASU_A'];",
            'process.env[name];',
            'const { KASU_A } = process.env;',
            'const { KASU_A: x = 1 } = process.env;',
            'const e = process.env;',
            'const e = { ...process.env };',
            'Object.keys(process.env);',
            'f(process.env);',
            'function f(e = process.env) {}',
            'const { env } = process;',
            "process['env'].KASU_A;",
            'const p = process;',
            'globalThis.process.env[x];',
            'requireEnv(name);',
            'env[name];',
        ])
            assert.equal(of(text).opaque.length > 0, true, text);
    });
    it('DEPLOYER_ADDRESS and ADMIN_ADDRESS never reach a signing script', () => {
        for (const f of withImports(ENTRY_POINTS)) {
            const reads = envReads(f).names.some((v) => /^(DEPLOYER|ADMIN)_ADDRESS$/.test(v));
            // verifyBeacons signs nothing, and reads it on the other networks only
            if (reads) assert.ok(['scripts/_utils/phaseAdmin.ts', 'scripts/admin/verifyBeacons.ts'].includes(path.relative(ROOT, f)), f);
            if (/phaseAdmin'/.test(code(f)))
                assert.match(path.relative(ROOT, f), /^scripts\/(smokeTests\/validateDeploymentComplete|admin\/validateDeployment)\.ts$/);
        }
    });
    it('hardhat.config.ts and getAccounts run the refusal', () => {
        assert.match(code(path.join(ROOT, 'hardhat.config.ts')), /extendEnvironment\(\(hre\) => \{\s*assertLockedNetworkClean\(hre\.network\.name\);/);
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
