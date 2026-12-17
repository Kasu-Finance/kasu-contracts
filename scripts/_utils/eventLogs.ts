/**
 * The one way the checks of the locked stacks read events (checkPoolSetup, verifyProxies, verifyBeacons, checkRpc).
 * Public RPCs limit eth_getLogs in different ways: some refuse it, some allow 10 or 100 blocks at a time, some have no
 * old blocks. So:
 *
 *   - the window starts at LOG_CHUNK (default 10,000 blocks) and is halved whenever the node calls it too wide; the
 *     smaller window is kept for the next reads from the same provider;
 *   - a rate limit, or a node a few blocks behind, is waited out a bounded number of times;
 *   - every block of the range is asked for exactly once, or the read fails. No events in the whole range is a failure
 *     too: the contracts read here always have some.
 *
 * NOT detected here: a node that answers one window with too few events, or none, without an error. The role check
 * therefore compares two RPCs (secondSource.ts); creationArgs.ts checks the transaction it finds.
 */
import { isRangeLimitError } from '../recovery/k1/logWindows';

export const DEFAULT_LOG_CHUNK = 10_000;
/** More requests than this for one read: the RPC is not fit for it (at 10 blocks a time, a month takes 130,000). */
export const MAX_REQUESTS = 5_000;
/** Waits between attempts after a rate limit. Hardhat's own provider has then already retried for about 25 s. */
const WAITS_MS = [2_000, 5_000, 10_000];

export type LogFilter = { address: string; topics?: string[] };
export type LogProvider<T> = { getLogs(f: LogFilter & { fromBlock: number; toBlock: number }): Promise<readonly T[]> };
type Sleep = (ms: number) => Promise<unknown>;

/** This RPC cannot give the events. The message is for the operator. */
export class NotEnoughHistory extends Error {
    constructor(
        readonly why: string,
        rpcVariable = 'BASE_RPC_URL',
        /** The node itself allows too few blocks per request, so another LOG_CHUNK cannot help. */
        readonly nodeLimit = false,
    ) {
        super(
            `This RPC does not serve enough event history: ${why}\n` +
                `Nothing was checked or submitted. Use another RPC (${rpcVariable})` +
                (nodeLimit ? '. ' : ', or set LOG_CHUNK to the number of blocks it allows per eth_getLogs. ') +
                'Test an RPC with scripts/smokeTests/checkRpc.ts.',
        );
        this.name = 'NotEnoughHistory';
    }
}

type RpcError = { code?: unknown; message?: unknown; data?: unknown; error?: RpcError; info?: { error?: RpcError } };

/** Codes and texts of an error and of the RPC error ethers wraps in it. */
function parts(e: unknown): { codes: number[]; text: string } {
    const err = e as RpcError | undefined;
    const all = [err, err?.error, err?.info?.error].filter((x): x is RpcError => Boolean(x));
    return {
        codes: all.map((x) => Number(x.code)),
        text: all.flatMap((x) => [x.message, x.data]).filter((x) => typeof x === 'string').join(' ').toLowerCase(),
    };
}

export type Refusal = 'behind' | 'too wide' | 'rate limit' | 'no history' | 'other';

/** What the node's refusal of an eth_getLogs means. Wordings as answered by public Base RPCs on 2026-12-17. */
export function classifyRefusal(e: unknown): Refusal {
    const { codes, text } = parts(e);
    if (/beyond (the )?current head/.test(text)) return 'behind';
    if (
        isRangeLimitError(e) ||
        /ranges? over [\d,]+ blocks|up to an? [\d,]+ block range|maximum block range|range (is )?too (large|wide|big)|limited to an? [\d,]+|more than [\d,]+ results|response size/.test(text)
    )
        return 'too wide';
    if (/archive|pruned|missing trie node|history (is )?not available/.test(text)) return 'no history';
    if (codes.some((c) => c === 429 || c === -32005 || c === -32011) || /too many requests|rate limit|request limit|compute units/.test(text))
        return 'rate limit';
    return 'other';
}

/** The node's own words, without links. */
function words(e: unknown): string {
    return String((e as RpcError)?.message ?? e).replace(/https?:\/\/\S+/g, '(link)').slice(0, 200);
}

export function logChunk(env: NodeJS.ProcessEnv = process.env): number {
    const chunk = Number(env.LOG_CHUNK || DEFAULT_LOG_CHUNK);
    if (!Number.isInteger(chunk) || chunk < 1) throw new Error(`LOG_CHUNK must be a whole number of blocks, got ${env.LOG_CHUNK}`);
    return chunk;
}

/** Hash of the block, waiting a bounded time for a node that does not have it yet. */
export async function waitForBlock(
    node: { request(a: { method: string; params?: unknown[] }): Promise<unknown> },
    block: number,
    sleep: Sleep = (ms) => new Promise((r) => setTimeout(r, ms)),
): Promise<string> {
    for (let attempt = 0; ; attempt++) {
        const b = (await node.request({ method: 'eth_getBlockByNumber', params: [`0x${block.toString(16)}`, false] })) as { hash?: string } | null;
        if (b?.hash) return b.hash.toLowerCase();
        if (attempt === WAITS_MS.length) throw new Error(`the node has not reached block ${block} after ${attempt + 1} attempts`);
        console.log(`  the node does not have block ${block} yet, next attempt in ${WAITS_MS[attempt] / 1000} s`);
        await sleep(WAITS_MS[attempt]);
    }
}

const windows = new WeakMap<object, number>();
const wait: Sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** One eth_getLogs, with the waits. `tooWide`: the node wants a smaller window, which is the caller's to choose. */
async function ask<T>(provider: LogProvider<T>, f: LogFilter & { fromBlock: number; toBlock: number }, sleep: Sleep) {
    for (let attempt = 0; ; attempt++) {
        try {
            const logs = await provider.getLogs(f);
            if (!Array.isArray(logs)) throw new NotEnoughHistory('eth_getLogs answered without a list of events.');
            return { logs: logs as T[] };
        } catch (e) {
            const refusal = classifyRefusal(e);
            if (refusal === 'too wide') return { tooWide: e };
            if (refusal === 'no history') throw new NotEnoughHistory(`it has no events as old as block ${f.fromBlock} (${words(e)}).`);
            if (refusal === 'other') throw e;
            if (attempt === WAITS_MS.length)
                throw new NotEnoughHistory(`it kept refusing eth_getLogs, ${attempt + 1} attempts (${words(e)}).`);
            console.log(`  eth_getLogs: ${refusal === 'behind' ? 'the node is behind' : 'rate limited'}, next attempt in ${WAITS_MS[attempt] / 1000} s`);
            await sleep(WAITS_MS[attempt]);
        }
    }
}

/**
 * All events of the filter in [from, to], in the order the node gives them; with `firstOnly`, up to the end of the first window that has any.
 * Throws NotEnoughHistory when the RPC refuses any part of it or returns nothing at all, and any other error unchanged.
 * The list is what this one node answered: see the note on silent gaps at the top.
 */
export async function readEvents<T>(
    provider: LogProvider<T>,
    filter: LogFilter,
    from: number,
    to: number,
    o: { firstOnly?: boolean; chunk?: number; sleep?: Sleep } = {},
): Promise<T[]> {
    const chunk = o.chunk ?? logChunk();
    let window = Math.min(chunk, windows.get(provider) ?? chunk);
    const out: T[] = [];
    let requests = 0;
    for (let start = from; start <= to; ) {
        const needed = requests + (o.firstOnly ? 1 : Math.ceil((to - start + 1) / window));
        if (needed > MAX_REQUESTS)
            throw new NotEnoughHistory(`at ${window} blocks per eth_getLogs, blocks ${from} to ${to} take more than ${MAX_REQUESTS} requests.`, undefined, window < chunk);
        const end = Math.min(to, start + window - 1);
        const r = await ask(provider, { ...filter, fromBlock: start, toBlock: end }, o.sleep ?? wait);
        requests++;
        if (r.logs === undefined) {
            if (end === start) throw new NotEnoughHistory(`it refuses even one block per eth_getLogs (${words(r.tooWide)}).`, undefined, true);
            window = Math.floor((end - start + 1) / 2);
            windows.set(provider, window);
            continue;
        }
        out.push(...r.logs);
        if (o.firstOnly && out.length > 0) return out;
        start = end + 1;
    }
    if (out.length === 0)
        throw new NotEnoughHistory(`it returned no event of ${filter.address} in blocks ${from} to ${to}, where there must be some.`);
    return out;
}

/** The window the node accepts, from `chunk` down by halves, for the blocks ending at `to`. Reads only. */
export async function acceptedWindow<T>(provider: LogProvider<T>, filter: LogFilter, to: number, chunk = logChunk(), sleep: Sleep = wait): Promise<number> {
    for (let window = chunk; ; window = Math.floor(window / 2)) {
        const r = await ask(provider, { ...filter, fromBlock: to - window + 1, toBlock: to }, sleep);
        if (r.logs !== undefined) return window;
        if (window === 1) throw new NotEnoughHistory(`it refuses even one block per eth_getLogs (${words(r.tooWide)}).`, undefined, true);
    }
}
