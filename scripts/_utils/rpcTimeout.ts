/**
 * HTTP timeout (ms) for the live networks in hardhat.config.ts. Hardhat's default of 20 s is shorter than a slow
 * `eth_getLogs` window on the XDC RPC or through a local fork node that is still fetching from upstream; the read-only
 * batch builders then die with `HeadersTimeoutError` part-way through their scan. RPC_TIMEOUT_MS overrides the default.
 */
export const DEFAULT_RPC_TIMEOUT_MS = 120_000;

/** The largest delay a Node timer accepts (2^31 - 1 ms); anything larger fires after 1 ms instead. */
export const MAX_RPC_TIMEOUT_MS = 2_147_483_647;

export function rpcTimeoutMs(env: NodeJS.ProcessEnv = process.env): number {
    const raw = env.RPC_TIMEOUT_MS;
    if (raw === undefined || raw === '') return DEFAULT_RPC_TIMEOUT_MS;
    const ms = Number(raw);
    if (!Number.isInteger(ms) || ms < 1_000 || ms > MAX_RPC_TIMEOUT_MS)
        throw new Error(
            `RPC_TIMEOUT_MS must be an integer from 1000 to ${MAX_RPC_TIMEOUT_MS}, got ${raw}`,
        );
    return ms;
}
