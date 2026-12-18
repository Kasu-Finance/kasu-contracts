/**
 * Role events from two independent RPCs (pool check on base-eurc and base-usdt). One RPC can leave events out without an
 * error (a backend that lags, or has gaps), and then a stranger's role grant is simply not there. So the same range is
 * read from a second RPC, on another host, and every event must be in both answers.
 *
 * What this does not cover: both RPCs leaving out the same event, or one provider behind two domains.
 */
import { assertLockedRpc, assertLockedRpcUrl, RawProvider, rpcHost } from '../_config/lockedRpc';
import { LogFilter, LogProvider, NotEnoughHistory, readEvents, waitForBlock } from './eventLogs';
import { isIP } from 'net';
import { isLocalNodeUrl } from './localNode';
import { rpcTimeoutMs } from './rpcTimeout';

/** Served 30 days of events on 2026-12-17, 10,000 blocks at a time. BASE_CHECK_RPC_URL replaces it. */
export const DEFAULT_CHECK_RPC_URL = 'https://base-rpc.publicnode.com';

export type EventLog = { transactionHash: string; index: number; topics: readonly string[]; data: string };
export type ChainReader = RawProvider & LogProvider<EventLog>;

const hex = (n: number) => `0x${n.toString(16)}`;

/** A plain JSON-RPC reader whose errors never contain the URL (it may hold a key). Reads only: it has no signer. */
export class HttpReader implements ChainReader {
    #url: string;
    constructor(url: string) {
        this.#url = url;
    }

    async request({ method, params = [] }: { method: string; params?: unknown[] }): Promise<unknown> {
        const response = await fetch(this.#url, {
            method: 'POST',
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
            redirect: 'error',
            signal: AbortSignal.timeout(rpcTimeoutMs()),
        }).catch((e: Error) => {
            throw new Error(`${method}: no answer (${e.name})`);
        });
        const body = await response.json().catch(() => undefined);
        if (body?.error) throw Object.assign(new Error(String(body.error.message)), { code: body.error.code, data: body.error.data });
        if (!response.ok || body?.result === undefined)
            throw Object.assign(new Error(`${method}: HTTP ${response.status} without a result`), { code: response.status });
        return body.result;
    }

    async getLogs(f: LogFilter & { fromBlock: number; toBlock: number }): Promise<EventLog[]> {
        const logs = await this.request({ method: 'eth_getLogs', params: [{ ...f, fromBlock: hex(f.fromBlock), toBlock: hex(f.toBlock) }] });
        // not a list: readEvents refuses it
        return Array.isArray(logs) ? logs.map((l) => ({ ...l, index: Number(l.logIndex) })) : (logs as EventLog[]);
    }

    async getNetwork(): Promise<{ chainId: bigint }> {
        return { chainId: BigInt((await this.request({ method: 'eth_chainId' })) as string) };
    }

    async getBlock(tag: 'latest'): Promise<{ number: number; timestamp: number } | null> {
        const b = (await this.request({ method: 'eth_getBlockByNumber', params: [tag, false] })) as { number: string; timestamp: string } | null;
        return b && { number: Number(b.number), timestamp: Number(b.timestamp) };
    }
}

/** What tells providers apart: the last two labels of the host name, or the whole IP address. */
function providerOf(url: string | undefined): string {
    const host = rpcHost(url);
    return isIP(host) ? host : host.split('.').slice(-2).join('.');
}

/**
 * The second RPC, held to the same rules as the first (lockedRpc.ts) and of another provider (providerOf). undefined only in a fork
 * rehearsal, where no second node has the fork's blocks: FORK_DEPLOYER set, the network URL on this machine, AND that node
 * says it is anvil (a local tunnel to a real node does not).
 */
export async function openSecondSource<R extends RawProvider>(
    network: string,
    firstUrl: string | undefined,
    first: RawProvider,
    open: (url: string) => R,
    env: NodeJS.ProcessEnv = process.env,
): Promise<R | undefined> {
    if (env.FORK_DEPLOYER) {
        assertLockedRpcUrl(network, firstUrl, env);
        const client = String(await first.request({ method: 'web3_clientVersion' }));
        if (!isLocalNodeUrl(firstUrl) || !/^anvil/i.test(client))
            throw new Error('FORK_DEPLOYER is set, but the node is not an anvil fork on this machine: the second RPC is never skipped on a real node');
        console.log('SECOND RPC SKIPPED: local fork rehearsal (FORK_DEPLOYER), the events come from one node only');
        return undefined;
    }
    const url = env.BASE_CHECK_RPC_URL || DEFAULT_CHECK_RPC_URL;
    if (providerOf(url) === providerOf(firstUrl))
        throw new Error(
            `The second RPC must be another provider, and ${rpcHost(firstUrl)} and ${rpcHost(url)} are both ${providerOf(url)}. ` +
                'Set BASE_CHECK_RPC_URL (or BASE_RPC_URL) to an RPC of another provider.',
        );
    const reader = open(url);
    try {
        await assertLockedRpc(network, url, reader, env);
    } catch (e) {
        throw secondFailed(e);
    }
    return reader;
}

function secondFailed(e: unknown): Error {
    if (e instanceof NotEnoughHistory) return new NotEnoughHistory(e.why, 'BASE_CHECK_RPC_URL', e.nodeLimit);
    return new Error(`THE SECOND RPC FAILED (BASE_CHECK_RPC_URL), so the events are not confirmed: ${(e as Error)?.message ?? e}`);
}

const keyOf = (l: EventLog) => [l.transactionHash, l.index, l.topics.join(), l.data].join('|').toLowerCase();

/** Throws unless both lists hold exactly the same events, by transaction, log index, topics and data. */
export function assertSameEvents(first: readonly EventLog[], second: readonly EventLog[]): void {
    const [a, b] = [first, second].map((logs) => new Set(logs.map(keyOf)));
    const missing = (from: Set<string>, logs: readonly EventLog[], which: string) =>
        logs.filter((l) => !from.has(keyOf(l))).map((l) => `  - transaction ${l.transactionHash}, log ${l.index}: not the same in the ${which} RPC, or missing there`);
    const problems = [...missing(a, second, 'first'), ...missing(b, first, 'second')];
    if (a.size !== first.length || b.size !== second.length) problems.push('  - an RPC returned the same event twice');
    if (problems.length > 0)
        throw new Error(
            `THE TWO RPCS DISAGREE, so one of them leaves events out (${first.length} and ${second.length} events):\n${problems.join('\n')}\n` +
                'Run it again in a few minutes; if it stays, use another RPC for one of them.',
        );
}

/** Both nodes have the block, and it is the same one: same chain, and neither is behind it. */
export async function assertSameBlock(first: RawProvider, second: RawProvider, block: number, sleep?: (ms: number) => Promise<unknown>): Promise<void> {
    const a = await waitForBlock(first, block, sleep);
    const b = await waitForBlock(second, block, sleep).catch((e) => {
        throw secondFailed(e);
    });
    if (a !== b)
        throw new Error(
            `THE TWO RPCS ARE NOT ON THE SAME CHAIN: block ${block} is ${a} on the first and ${b} on the second. ` +
                'A reorg near the head can cause this too: run it again first; if it repeats, one of the RPCs is wrong.',
        );
}

/** The events of the filter in [from, to] that both RPCs return. Any difference or failure throws. */
export async function readConfirmedEvents(
    first: ChainReader,
    second: ChainReader,
    filter: LogFilter,
    from: number,
    to: number,
    o: { chunk?: number; sleep?: (ms: number) => Promise<unknown> } = {},
): Promise<EventLog[]> {
    await assertSameBlock(first, second, to, o.sleep);
    const a = await readEvents(first, filter, from, to, o);
    const b = await readEvents(second, filter, from, to, o).catch((e) => {
        throw secondFailed(e);
    });
    assertSameEvents(a, b);
    return a;
}
