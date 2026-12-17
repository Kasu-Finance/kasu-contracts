import { isLocalNodeUrl } from './localNode';

/**
 * Pools a check must cover: those of chains.ts plus, on a local fork only, `FORK_LENDING_POOL_ADDRESSES` (comma
 * separated), the throwaway pool of a rehearsal. Refused on any other node.
 */
export function poolsToCheck(
    configured: string[],
    url: string | undefined,
    env: NodeJS.ProcessEnv = process.env,
): string[] {
    const fork = (env.FORK_LENDING_POOL_ADDRESSES ?? '').split(',').map((a) => a.trim()).filter(Boolean);
    if (fork.length > 0 && !isLocalNodeUrl(url)) {
        throw new Error('FORK_LENDING_POOL_ADDRESSES is for a local fork only: the network URL is not 127.0.0.1 or localhost');
    }
    return [...configured, ...fork];
}
