import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { CHAIN_CONFIGS } from '../../scripts/_config/chains';
import { assertLockedRpc, assertLockedRpcUrl, MAX_BLOCK_AGE_SECONDS, RawProvider } from '../../scripts/_config/lockedRpc';

const ROOT = path.join(__dirname, '..', '..');
const LOCKED = ['base-eurc', 'base-usdt'];
const PUBLIC = 'https://mainnet.base.org';
const FORK = { FORK_DEPLOYER: CHAIN_CONFIGS['base-eurc'].expectedDeployer };
const NOW = 1_800_000_000;
const publicDns = async () => ['8.8.8.8'];
const blockAt = (timestamp: number | undefined): RawProvider => ({
    request: async () => (timestamp === undefined ? null : { number: '0x64', timestamp: `0x${timestamp.toString(16)}` }),
});

/** What `fn` printed. */
async function printed(fn: () => Promise<void>): Promise<string> {
    const real = console.log;
    const lines: string[] = [];
    console.log = (...a: unknown[]) => void lines.push(a.join(' '));
    try {
        await fn();
    } finally {
        console.log = real;
    }
    return lines.join('\n');
}

describe('locked networks: which node they may talk to', () => {
    for (const network of LOCKED) {
        it(`${network}: refuses a node on this machine or in a private network`, () => {
            for (const host of [
                'localhost', '127.0.0.1', '127.1', '0.0.0.0', '10.1.2.3', '172.16.0.1', '172.31.9.9', '192.168.1.5', '169.254.1.1',
                '100.64.0.1', '[::1]', '[::]', '[fd00::1]', '[fe80::1]', '[::ffff:127.0.0.1]', '[::ffff:192.168.0.9]', 'anvil', 'node.local',
                'node.internal', 'box.lan', 'fork.localhost', 'localhost.',
            ])
                assert.throws(() => assertLockedRpcUrl(network, `http://${host}:8545/`, {}), /RPC REFUSED, nothing sent/, host);
            for (const bad of [undefined, '', 'not a url']) assert.throws(() => assertLockedRpcUrl(network, bad, {}), /RPC REFUSED/);
        });
        it(`${network}: accepts a public node`, () => {
            for (const url of [PUBLIC, 'https://base.example.com/v2/abc', 'https://172.32.0.1', 'https://8.8.8.8', 'https://[2606:4700::1]'])
                assert.doesNotThrow(() => assertLockedRpcUrl(network, url, {}), url);
        });
        it(`${network}: a rehearsal (FORK_DEPLOYER) runs on this machine and nowhere else`, async () => {
            assert.doesNotThrow(() => assertLockedRpcUrl(network, 'http://127.0.0.1:8547', FORK));
            assert.throws(() => assertLockedRpcUrl(network, PUBLIC, FORK), /FORK_DEPLOYER is for a local fork only/);
            assert.throws(() => assertLockedRpcUrl(network, 'http://192.168.1.5:8545', FORK), /FORK_DEPLOYER is for a local fork only/);
            // an old fork block is normal there
            const out = await printed(() => assertLockedRpc(network, 'http://127.0.0.1:8547', blockAt(1), FORK, NOW, publicDns));
            assert.match(out, /127\.0\.0\.1, LOCAL FORK/);
        });
        it(`${network}: refuses a latest block that is old, in the future or missing`, async () => {
            for (const t of [NOW - MAX_BLOCK_AGE_SECONDS - 5, NOW + MAX_BLOCK_AGE_SECONDS + 5, undefined])
                await assert.rejects(assertLockedRpc(network, PUBLIC, blockAt(t), {}, NOW, publicDns), /RPC REFUSED.*latest block/);
        });
        it(`${network}: refuses a public name that points at a private address`, async () => {
            const lookup = async () => ['10.0.0.7'];
            await assert.rejects(assertLockedRpc(network, 'https://rpc.example.com', blockAt(NOW), {}, NOW, lookup), /points at this machine/);
        });
        it(`${network}: prints and reports the host, never the rest of the URL`, async () => {
            const url = 'https://someuser:somepass@rpc.example.com/v2/abc123?token=zzz';
            const out = await printed(() => assertLockedRpc(network, url, blockAt(NOW - 3), {}, NOW, publicDns));
            assert.match(out, /rpc\.example\.com, latest block 100, 3 s old/);
            const refusal = await assertLockedRpc(network, url, blockAt(1), {}, NOW, publicDns).then(
                () => '',
                (e: Error) => e.message,
            );
            assert.match(refusal, /rpc\.example\.com/);
            for (const text of [out, refusal]) assert.ok(!/abc123|someuser|somepass|zzz/.test(text));
        });
    }

    it('leaves every other network alone', async () => {
        const never: RawProvider = { request: async () => assert.fail('asked the node') };
        for (const n of Object.keys(CHAIN_CONFIGS).filter((x) => !LOCKED.includes(x))) {
            assert.doesNotThrow(() => assertLockedRpcUrl(n, 'http://127.0.0.1:8545', {}));
            assert.equal(await printed(() => assertLockedRpc(n, 'http://127.0.0.1:8545', never, {}, NOW, publicDns)), '');
        }
    });

    it('hardhat.config.ts runs both checks, so every script gets them', () => {
        const config = fs.readFileSync(path.join(ROOT, 'hardhat.config.ts'), 'utf8');
        assert.match(config, /extendEnvironment\(\(hre\) => \{\s*assertLockedNetworkClean\(hre\.network\.name\);\s*assertLockedRpcUrl\(hre\.network\.name,/);
        assert.match(config, /extendProvider\(async \(provider, hardhatConfig, network\) => \{\s*await assertLockedRpc\(network,/);
    });

    // A node opened past hardhat would skip the check. These are local or simulation only.
    it('no new script opens a node of its own', () => {
        const files = (dir: string): string[] =>
            fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) => {
                const full = path.join(dir, e.name);
                return e.isDirectory() ? files(full) : /\.(ts|js)$/.test(e.name) ? [full] : [];
            });
        const found = files(path.join(ROOT, 'scripts'))
            .filter((f) => /new (?:\w+\.)*(?:JsonRpc|WebSocket|Alchemy|Infura|Fallback)Provider\(|getDefaultProvider\(/.test(fs.readFileSync(f, 'utf8')))
            .map((f) => path.relative(ROOT, f))
            .sort();
        assert.deepEqual(found, KNOWN_PROVIDERS);
    });
});

const KNOWN_PROVIDERS = [
    'scripts/_modules/getAccounts.ts', // FORK_DEPLOYER, local node only
    'scripts/deploy/deployKasuToken.ts', // KASU_FORK_IMPERSONATE, refused on a locked network
    'scripts/deploy/forkExecuteSafeBatch.ts', // local node only
    'scripts/dev/_repl/kasu_repl.ts', // developer console, not on the deploy path
    'scripts/recovery/k1/buildActiveTrancheRepairBatch.ts', // SIMULATION_RPC_URL, simulation
    'scripts/rollout/deployImplementations.ts', // ROLLOUT_FORK_DEPLOYER, refused on a locked network
    'scripts/rollout/forkTools.ts', // 127.0.0.1
];
