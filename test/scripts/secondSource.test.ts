import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { assertSameEvents, ChainReader, DEFAULT_CHECK_RPC_URL, EventLog, HttpReader, openSecondSource, readConfirmedEvents } from '../../scripts/_utils/secondSource';
import { checkAgreement } from '../../scripts/smokeTests/checkRpc';

const ROOT = path.join(__dirname, '..', '..');
const ADDRESS = '0xb0D7Eb2D5036fB85A231D0E243a5b723BA5D2868';
const FIRST = 'https://mainnet.base.org';
const SECOND = 'https://8.8.8.8/key123'; // an address, so the tests ask no DNS
const LOCAL = 'http://127.0.0.1:8545';
type Opts = { hide?: (block: number) => boolean; head?: number; hash?: string; alter?: (l: EventLog) => EventLog; age?: number; client?: string; fail?: string };

/** A node with one event in every 1,000th block. */
function node(o: Opts = {}) {
    const asked: [number, number][] = [];
    const reader: ChainReader = {
        request: async ({ method, params }) => {
            if (method === 'web3_clientVersion') return o.client ?? 'Geth/v1';
            const tag = params![0] as string;
            const n = tag === 'latest' ? (o.head ?? 1e9) : Number(tag);
            if (n > (o.head ?? 1e9)) return null;
            return { number: `0x${n.toString(16)}`, hash: o.hash ?? `0xh${n}`, timestamp: `0x${Math.round(Date.now() / 1000 - (o.age ?? 0)).toString(16)}` };
        },
        getLogs: async (f) => {
            if (o.fail) throw new Error(o.fail);
            asked.push([f.fromBlock, f.toBlock]);
            const out: EventLog[] = [];
            for (let b = Math.ceil(f.fromBlock / 1000) * 1000; b <= f.toBlock; b += 1000)
                if (!o.hide?.(b)) out.push({ transactionHash: `0xt${b}`, index: 1, topics: ['0xgrant', `0x${b}`], data: '0x' });
            return out.map(o.alter ?? ((l) => l));
        },
    };
    return { ...reader, asked };
}

describe('the role events come from two independent RPCs (scripts/_utils/secondSource.ts)', () => {
    let waits: number[];
    const realLog = console.log;
    let printed: string[];
    beforeEach(() => {
        waits = [];
        printed = [];
        console.log = (x: string) => void printed.push(x);
    });
    afterEach(() => void (console.log = realLog));
    const read = (x: Opts, y: Opts) =>
        readConfirmedEvents(node(x), node(y), { address: ADDRESS }, 1, 30_000, { chunk: 10_000, sleep: async (ms) => void waits.push(ms) });

    it('equal answers pass, whatever the window of each node', async () => {
        assert.equal((await read({}, {})).length, 30);
    });
    it('one window silently empty on the first or on the second RPC fails', async () => {
        const gap = { hide: (b: number) => b > 10_000 && b <= 20_000 };
        await assert.rejects(read(gap, {}), /THE TWO RPCS DISAGREE[\s\S]*20 and 30 events[\s\S]*0xt11000, log 1: .* first RPC/);
        await assert.rejects(read({}, gap), /THE TWO RPCS DISAGREE[\s\S]*30 and 20 events[\s\S]*0xt11000, log 1: .* second RPC/);
    });
    it('one event missing on either side fails', async () => {
        const one = { hide: (b: number) => b === 17_000 };
        await assert.rejects(read(one, {}), /DISAGREE[\s\S]*0xt17000/);
        await assert.rejects(read({}, one), /DISAGREE[\s\S]*0xt17000/);
    });
    it('compares transaction, log index, topics and data', () => {
        const l: EventLog = { transactionHash: '0xA', index: 1, topics: ['0x1', '0x2'], data: '0x' };
        assert.doesNotThrow(() => assertSameEvents([l], [{ ...l, transactionHash: '0xa' }]));
        for (const other of [{ transactionHash: '0xb' }, { index: 2 }, { topics: ['0x1', '0x3'] }, { data: '0x01' }])
            assert.throws(() => assertSameEvents([l], [{ ...l, ...other }]), /DISAGREE/, JSON.stringify(other));
        assert.throws(() => assertSameEvents([l, l], [l]), /same event twice/);
    });
    it('a second RPC behind the pinned block is waited for a bounded time, then fails', async () => {
        await assert.rejects(read({}, { head: 29_999 }), /THE SECOND RPC FAILED.*has not reached block 30000/);
        assert.equal(waits.length, 3);
    });
    it('another chain at the pinned block fails; so does a second RPC that errors', async () => {
        await assert.rejects(read({}, { hash: '0xother' }), /NOT ON THE SAME CHAIN[\s\S]*reorg[\s\S]*run it again first; if it repeats, one of the RPCs is wrong/);
        await assert.rejects(read({}, { fail: 'up to a 10 block range' }), /Use another RPC \(BASE_CHECK_RPC_URL\)\. Test/);
        await assert.rejects(read({}, { fail: 'boom' }), /THE SECOND RPC FAILED.*boom/);
        await assert.rejects(read({}, { fail: 'rate limit' }), /Use another RPC \(BASE_CHECK_RPC_URL\)/);
    });
    it('checkRpc compares the two RPCs, now and 30 days ago', async () => {
        const all = (hide?: (b: number) => boolean) => node({ hide });
        const head = 3_000_000; // both compared ranges end on an event
        await checkAgreement(all(), all(), ADDRESS, head);
        await assert.rejects(checkAgreement(all(), all((b) => b < head), ADDRESS, head), /empty list at block 1704000/);
    });

    for (const network of ['base-eurc', 'base-usdt'])
        describe(`${network}: which second RPC`, () => {
            const open = (env: NodeJS.ProcessEnv, firstUrl = FIRST, o: Opts = {}, first: Opts = {}) => {
                const urls: string[] = [];
                return openSecondSource(network, firstUrl, node(first), (u) => (urls.push(u), node(o)), env).then((r) => ({ r, urls }));
            };
            it('the default and BASE_CHECK_RPC_URL; the key in the URL is never printed', async () => {
                assert.deepEqual((await open({})).urls, [DEFAULT_CHECK_RPC_URL]);
                assert.deepEqual((await open({ BASE_CHECK_RPC_URL: SECOND })).urls, [SECOND]);
                assert.ok(!printed.join().includes('key123'));
            });
            it('refuses the host of the first RPC, also with another path, port or case', async () => {
                await assert.rejects(open({}, DEFAULT_CHECK_RPC_URL), /must be another provider/);
                await assert.rejects(open({ BASE_CHECK_RPC_URL: 'https://MAINNET.base.org:443/other' }), /must be another provider/);
            });
            it('refuses another host of the same provider; another provider passes', async () => {
                for (const first of ['https://base.publicnode.com', 'https://BASE.PublicNode.com./x', 'https://publicnode.com'])
                    await assert.rejects(open({}, first), /must be another provider[\s\S]*Set BASE_CHECK_RPC_URL/, first);
                await assert.rejects(open({ BASE_CHECK_RPC_URL: SECOND }, 'https://8.8.8.8:8545'), /must be another provider/);
                assert.ok((await open({}, 'https://gateway.tenderly.co/public/base')).r);
                assert.ok((await open({ BASE_CHECK_RPC_URL: SECOND }, 'https://1.1.8.8')).r, 'IP addresses are compared whole');
            });
            it('holds it to the rules of the first: no local or private node, no stale node', async () => {
                for (const url of [LOCAL, 'http://10.0.0.5:8545', 'nonsense'])
                    await assert.rejects(open({ BASE_CHECK_RPC_URL: url }), /RPC REFUSED/, url);
                await assert.rejects(open({ BASE_CHECK_RPC_URL: SECOND }, FIRST, { age: 3600 }), /RPC REFUSED/);
            });
            it('is skipped, and says so, only with FORK_DEPLOYER on a local anvil', async () => {
                const env = { FORK_DEPLOYER: '0x1' };
                assert.deepEqual(await open(env, LOCAL, {}, { client: 'anvil/v1.2' }), { r: undefined, urls: [] });
                assert.match(printed.join(), /SECOND RPC SKIPPED/);
                await assert.rejects(open(env, FIRST, {}, { client: 'anvil/v1.2' }), /FORK_DEPLOYER is for a local fork only/);
                await assert.rejects(open(env, LOCAL, {}, { client: 'Geth/v1' }), /not an anvil fork/);
                assert.ok((await open({}, FIRST)).r, 'skipped without FORK_DEPLOYER');
            });
        });

    it('HttpReader: never shows the URL in an error, and keeps the code of an RPC error', async () => {
        const real = globalThis.fetch;
        try {
            const reader = new HttpReader(SECOND);
            globalThis.fetch = (async () => { throw new TypeError(`failed ${SECOND}`); }) as typeof fetch;
            await assert.rejects(reader.getNetwork(), (e: Error) => !e.message.includes('key123'));
            globalThis.fetch = (async () => new Response(JSON.stringify({ error: { code: -32005, message: 'slow down' } }), { status: 429 })) as typeof fetch;
            await assert.rejects(reader.getLogs({ address: ADDRESS, fromBlock: 1, toBlock: 2 }), { code: -32005 });
            globalThis.fetch = (async () => new Response('busy', { status: 429 })) as typeof fetch;
            await assert.rejects(reader.getLogs({ address: ADDRESS, fromBlock: 1, toBlock: 2 }), { code: 429 });
        } finally {
            globalThis.fetch = real;
        }
    });
    it('HttpReader is opened through openSecondSource only, so no script skips its checks', () => {
        const uses = (fs.readdirSync(path.join(ROOT, 'scripts'), { recursive: true }) as string[])
            .filter((f) => f.endsWith('.ts'))
            .filter((f) => fs.readFileSync(path.join(ROOT, 'scripts', f), 'utf8').includes('new HttpReader('))
            .sort();
        assert.deepEqual(uses, ['smokeTests/checkPoolSetup.ts', 'smokeTests/checkRpc.ts']);
        for (const f of uses) assert.match(fs.readFileSync(path.join(ROOT, 'scripts', f), 'utf8'), /openSecondSource\([\s\S]{0,200}new HttpReader\(/);
    });
});
