import assert from 'node:assert/strict';
import { acceptedWindow, classifyRefusal, logChunk, LogFilter, MAX_REQUESTS, readEvents } from '../../scripts/_utils/eventLogs';
import { checkRpc, RpcReader } from '../../scripts/smokeTests/checkRpc';

const ADDRESS = '0xb0D7Eb2D5036fB85A231D0E243a5b723BA5D2868';
const PLAIN = /does not serve enough event history[\s\S]*Use another RPC \(BASE_RPC_URL\), or set LOG_CHUNK/;
const ONLY_ANOTHER = /does not serve enough event history(?![\s\S]*LOG_CHUNK)[\s\S]*Use another RPC \(BASE_RPC_URL\)\. Test/;
const err = (message: string, extra: object = {}) => Object.assign(new Error(message), extra);
const tooMany = () => err('Too Many Requests error received from mainnet.base.org', { code: -32005 });
const limit10 = () => err('You can make eth_getLogs requests with up to a 10 block range.', { code: -32600 });
type F = LogFilter & { fromBlock: number; toBlock: number };

/** A node with one event (its block number) in every block; `refuse` may throw for a call. */
function node(refuse: (f: F, call: number) => void = () => undefined, answer?: (f: F) => unknown) {
    const calls: [number, number][] = [];
    const getLogs = async (f: F) => {
        calls.push([f.fromBlock, f.toBlock]);
        refuse(f, calls.length);
        if (answer) return answer(f) as number[];
        return Array.from({ length: f.toBlock - f.fromBlock + 1 }, (_, i) => f.fromBlock + i);
    };
    return { getLogs, calls };
}
const every = (from: number, to: number) => Array.from({ length: to - from + 1 }, (_, i) => from + i);

describe('reading events over public RPCs (scripts/_utils/eventLogs.ts)', () => {
    let waits: number[];
    const sleep = async (ms: number) => void waits.push(ms);
    const realLog = console.log;
    beforeEach(() => {
        waits = [];
        console.log = () => undefined;
    });
    afterEach(() => void (console.log = realLog));
    const read = (n: { getLogs: (f: F) => Promise<number[]> }, from: number, to: number, o = {}) =>
        readEvents(n, { address: ADDRESS }, from, to, { chunk: 10_000, sleep, ...o });

    it('429, then ok: waits and reads every block once', async () => {
        const n = node((_f, call) => {
            if (call <= 2) throw tooMany();
        });
        assert.deepEqual(await read(n, 100, 12_000), every(100, 12_000));
        assert.deepEqual(waits, [2_000, 5_000]);
    });
    it('429 forever: gives up after a few attempts, in plain words', async () => {
        const n = node(() => {
            throw tooMany();
        });
        await assert.rejects(read(n, 100, 200), PLAIN);
        assert.equal(n.calls.length, 4);
    });
    it('range limit at 10: halves down, reads every block once, and remembers the window', async () => {
        const n = node((f) => {
            if (f.toBlock - f.fromBlock + 1 > 10) throw limit10();
        });
        assert.deepEqual(await read(n, 1, 500), every(1, 500));
        const before = n.calls.length;
        assert.deepEqual(await read(n, 501, 509), every(501, 509));
        assert.ok(n.calls.length - before <= 2, 'started wide again');
    });
    it('range limit at 10 over a long history: refuses at once instead of sending thousands of requests', async () => {
        const n = node((f) => {
            if (f.toBlock - f.fromBlock + 1 > 10) throw limit10();
        });
        await assert.rejects(read(n, 1, 10 * MAX_REQUESTS + 1), ONLY_ANOTHER);
        await assert.rejects(read(node(), 1, 10 * MAX_REQUESTS + 1, { chunk: 10 }), PLAIN); // LOG_CHUNK is the limit here, not the node
        assert.ok(n.calls.length < 20);
    });
    it('a silent empty answer is a failure, never an empty result', async () => {
        await assert.rejects(read(node(undefined, () => []), 1, 25_000), /returned no event of 0xb0D7[\s\S]*Use another RPC/);
        await assert.rejects(read(node(undefined, () => []), 1, 25_000, { firstOnly: true }), PLAIN);
        await assert.rejects(read(node(undefined, () => null), 1, 10), PLAIN);
        await assert.rejects(read(node(), 10, 9), PLAIN);
    });
    it('a window that fails in the middle loses the whole read', async () => {
        const n = node((f) => {
            if (f.fromBlock > 10_000) throw tooMany();
        });
        await assert.rejects(read(n, 1, 30_000), PLAIN);
    });
    it('no old blocks: plain words; any other error: unchanged', async () => {
        await assert.rejects(read(node(() => { throw err('Archive requests require a personal token. Get one at: https://x.example/key'); }), 1, 9), (e: Error) => {
            assert.match(e.message, PLAIN);
            assert.ok(!e.message.includes('x.example'));
            return true;
        });
        const boom = err('connection reset');
        await assert.rejects(read(node(() => { throw boom; }), 1, 9), (e) => e === boom);
    });
    it('firstOnly stops at the first window with an event', async () => {
        const n = node(undefined, (f) => (f.toBlock >= 15_000 ? [15_000] : []));
        assert.deepEqual(await read(n, 1, 90_000, { firstOnly: true }), [15_000]);
        assert.equal(n.calls.length, 2);
    });
    it('knows the wordings of the public Base RPCs', () => {
        for (const [e, want] of [
            [tooMany(), 'rate limit'],
            [err('request limit reached', { code: -32011 }), 'rate limit'],
            [err('Your app has exceeded its compute units per second capacity.', { code: 429 }), 'rate limit'],
            [err('could not coalesce error', { error: { code: 429, message: 'x' } }), 'rate limit'],
            [limit10(), 'too wide'],
            [err('ranges over 100 blocks are not supported on free plan', { code: 35 }), 'too wide'],
            [err('exceed maximum block range: 50000', { code: -32701 }), 'too wide'],
            [err('invalid params', { code: -32602, data: 'Block range too large: maximum 10000 blocks without an access key.' }), 'too wide'],
            [err('query returned more than 10000 results', { code: -32005 }), 'too wide'],
            [err('Block range is too large', { code: -32062 }), 'too wide'],
            [err('block range extends beyond current head block: requested 9, head 8', { code: -32602 }), 'behind'],
            [err('Archive requests require a personal token.', { code: -32602 }), 'no history'],
            [err('execution reverted', { code: 3 }), 'other'],
            [undefined, 'other'],
        ] as const)
            assert.equal(classifyRefusal(e), want, (e as Error)?.message);
    });
    it('LOG_CHUNK sets the first window', () => {
        assert.equal(logChunk({}), 10_000);
        assert.equal(logChunk({ LOG_CHUNK: '' }), 10_000);
        assert.equal(logChunk({ LOG_CHUNK: '9' }), 9);
        for (const bad of ['0', '-1', 'x', '1.5']) assert.throws(() => logChunk({ LOG_CHUNK: bad }), /LOG_CHUNK must be/);
    });

    describe('checkRpc: the preflight', () => {
        const HEAD = 70_000_000;
        const run = async (getLogs: (f: F) => Promise<unknown>, chainId = 8453n) => {
            const lines: string[] = [];
            const provider = {
                request: async () => assert.fail('not used'),
                getLogs,
                getNetwork: async () => ({ chainId }),
                getBlock: async () => ({ number: HEAD, timestamp: 1_000 }),
            } as unknown as RpcReader;
            await checkRpc(provider, { host: 'rpc.example.com', chainId: 8453, controller: ADDRESS, busyToken: '0xtoken', nowSeconds: 1_003, chunk: 10_000, sleep }, (l) => lines.push(l));
            return lines.join('\n');
        };
        it('passes and says which window works', async () => {
            const n = node((f) => {
                if (f.toBlock - f.fromBlock + 1 > 3_000) throw limit10();
            });
            const out = await run(n.getLogs);
            assert.match(out, /host: +rpc\.example\.com\nchain id: +8453\nlatest block: +70000000, 3 s old\neth_getLogs: +works, 2500 blocks per request/);
            assert.match(out, /30 days back is served/);
        });
        it('fails on 429 forever, 10 blocks, no history, empty answers and another chain', async () => {
            await assert.rejects(run(node(() => { throw tooMany(); }).getLogs), PLAIN);
            await assert.rejects(run(node((f) => { if (f.toBlock - f.fromBlock + 1 > 10) throw limit10(); }).getLogs), ONLY_ANOTHER);
            await assert.rejects(run(node((f) => { if (f.fromBlock < HEAD - 100_000) throw err('Archive requests require a token'); }).getLogs), PLAIN);
            await assert.rejects(run(node(undefined, () => []).getLogs), PLAIN);
            await assert.rejects(run(node(undefined, (f) => (f.fromBlock < HEAD - 100_000 ? [] : [1])).getLogs), /empty list at block 68704000/);
            await assert.rejects(run(node().getLogs, 1n), /expected chain 8453/);
        });
        it('acceptedWindow halves to one block and then fails', async () => {
            await assert.rejects(acceptedWindow(node(() => { throw limit10(); }), { address: ADDRESS }, 100, 8, sleep), ONLY_ANOTHER);
        });
    });
});
