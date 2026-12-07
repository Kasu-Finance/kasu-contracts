/**
 * Chunked eth_getLogs that survives RPCs whose nodes disagree on the largest block range. The XDC RPC
 * (rpc.primenumbers.xyz) is load-balanced across nodes: some serve 10,000 blocks, others refuse more than about 1,000
 * with -32062 "Block range is too large" (or -32012 "exceeded max allowed range"), so a fixed window fails at random.
 *
 * Every block of [from, to] is still read exactly once: a window the node refuses for its size is retried, then split in
 * two halves, each read the same way (down to one block). Any other error is thrown unchanged.
 */

/** True only for a node refusing the size of the block range (never for other errors). */
export function isRangeLimitError(e: unknown): boolean {
    const err = e as {
        code?: unknown;
        error?: { code?: unknown; message?: unknown };
        message?: unknown;
    };
    const codes = [err?.code, err?.error?.code].map((c) => Number(c));
    if (codes.includes(-32062) || codes.includes(-32012)) return true;
    const text = `${err?.message ?? ''} ${
        err?.error?.message ?? ''
    }`.toLowerCase();
    return (
        text.includes('block range is too large') ||
        text.includes('exceeded max allowed range') ||
        text.includes('block range too large') ||
        text.includes('range is too wide')
    );
}

export async function getLogsInWindows<T>(
    fetch: (fromBlock: number, toBlock: number) => Promise<T[]>,
    from: number,
    to: number,
    chunk: number,
    retriesPerWindow = 2,
): Promise<T[]> {
    if (!Number.isInteger(chunk) || chunk < 1)
        throw new Error(`invalid log chunk ${chunk}`);
    const logs: T[] = [];
    const read = async (start: number, end: number): Promise<void> => {
        for (let attempt = 0; ; ++attempt) {
            try {
                logs.push(...(await fetch(start, end)));
                return;
            } catch (e) {
                if (!isRangeLimitError(e)) throw e;
                if (attempt < retriesPerWindow) continue; // another node may serve it
                if (start === end) throw e;
                const mid = start + Math.floor((end - start) / 2);
                await read(start, mid);
                await read(mid + 1, end);
                return;
            }
        }
    };
    for (let start = from; start <= to; start += chunk) {
        await read(start, Math.min(to, start + chunk - 1));
    }
    return logs;
}
