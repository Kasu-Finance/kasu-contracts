/**
 * True only for a node on this machine (http(s)://127.0.0.1 or localhost). Fork-only signing paths (impersonated
 * accounts signed by the node itself) refuse to run against anything else.
 */
export function isLocalNodeUrl(url: string | undefined): boolean {
    if (!url) return false;
    try {
        const u = new URL(url);
        return (
            (u.protocol === 'http:' || u.protocol === 'https:') &&
            (u.hostname === '127.0.0.1' || u.hostname === 'localhost')
        );
    } catch {
        return false;
    }
}

/**
 * Why a fork-only impersonated signing path (e.g. `KASU_FORK_IMPERSONATE=1`) must refuse to run, or undefined when it
 * may: the node must be local, and the run must not write the shared address book (`DEPLOY_WRITE_ADDRESSES=true`), so
 * a fork address never lands in `.openzeppelin/<network>-addresses.json`.
 */
export function forkImpersonationRefusal(
    flag: string,
    url: string | undefined,
    env: NodeJS.ProcessEnv = process.env,
): string | undefined {
    if (!isLocalNodeUrl(url))
        return `${flag} is for a local fork only: the network URL is not 127.0.0.1 or localhost`;
    if (env.DEPLOY_WRITE_ADDRESSES === 'true')
        return `${flag} refuses DEPLOY_WRITE_ADDRESSES=true: a fork run never writes the shared address book`;
    return undefined;
}
