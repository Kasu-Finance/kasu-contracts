/**
 * Which node a locked network (chains.ts `expectedDeployer`: base-eurc, base-usdt) may talk to. A fork has the same
 * chain id as Base, so without this a deployment against a forgotten local fork would pass every step.
 *
 *   - A node on this machine or in a private network is refused, unless FORK_DEPLOYER is set (fork rehearsal).
 *   - With FORK_DEPLOYER set, only a node on this machine is accepted.
 *   - Any other node must have a fresh latest block (a stopped fork or a stuck node does not).
 *
 * hardhat.config.ts runs the URL check for every command and the block check before the first request of every script;
 * getAccounts runs the URL check too. Only the host is ever printed: the rest of the URL may hold an API key.
 */
import { promises as dns } from 'dns';
import { BlockList, isIP } from 'net';
import { isLocalNodeUrl } from '../_utils/localNode';
import { CHAIN_CONFIGS } from './chains';

export const MAX_BLOCK_AGE_SECONDS = 5 * 60;

const PRIVATE = new BlockList();
for (const [net, bits] of [
    ['0.0.0.0', 8],
    ['10.0.0.0', 8],
    ['100.64.0.0', 10],
    ['127.0.0.0', 8],
    ['169.254.0.0', 16],
    ['172.16.0.0', 12],
    ['192.168.0.0', 16],
] as const)
    PRIVATE.addSubnet(net, bits, 'ipv4');
PRIVATE.addSubnet('::', 127, 'ipv6'); // unspecified and loopback
PRIVATE.addSubnet('fc00::', 7, 'ipv6');
PRIVATE.addSubnet('fe80::', 10, 'ipv6');

function isPrivateAddress(ip: string): boolean {
    const mapped = /^::ffff:([0-9a-f]+):([0-9a-f]+)$/i.exec(ip); // IPv4 inside IPv6, as URL writes it
    if (mapped) {
        const n = parseInt(mapped[1], 16) * 65536 + parseInt(mapped[2], 16);
        return isPrivateAddress([n >>> 24, (n >>> 16) & 255, (n >>> 8) & 255, n & 255].join('.'));
    }
    if (/^::ffff:\d+\./i.test(ip)) return isPrivateAddress(ip.slice(7));
    return PRIVATE.check(ip, isIP(ip) === 6 ? 'ipv6' : 'ipv4');
}

/** Host name of the URL without brackets or a trailing dot; '' when the URL does not parse. */
function hostname(url: string | undefined): string {
    try {
        return new URL(url ?? '').hostname.replace(/^\[|\]$/g, '').replace(/\.$/, '').toLowerCase();
    } catch {
        return '';
    }
}

/** Host of an RPC URL for messages and comparisons; '' when it does not parse. */
export const rpcHost = hostname;

export function isPrivateHost(host: string): boolean {
    if (isIP(host)) return isPrivateAddress(host);
    return !host.includes('.') || /\.(localhost|local|lan|internal|home|home\.arpa)$/.test(host);
}

const isLocked = (network: string) => Boolean(CHAIN_CONFIGS[network]?.expectedDeployer);

function refuse(network: string, why: string): never {
    throw new Error(`${network}: RPC REFUSED, nothing sent. ${why}`);
}

/** The URL check; does nothing on a network that is not locked. */
export function assertLockedRpcUrl(
    network: string,
    url: string | undefined,
    env: NodeJS.ProcessEnv = process.env,
): void {
    if (!isLocked(network)) return;
    const host = hostname(url) || '(no valid URL)';
    if (env.FORK_DEPLOYER) {
        if (!isLocalNodeUrl(url))
            refuse(network, `FORK_DEPLOYER is for a local fork only, and the RPC host is ${host}. Unset FORK_DEPLOYER.`);
        return;
    }
    if (!hostname(url) || isPrivateHost(host))
        refuse(
            network,
            `The RPC host ${host} is this machine or a private network, so it is a fork and not Base. ` +
                'Fix BASE_RPC_URL (the shell or scripts/_env/); a fork rehearsal sets FORK_DEPLOYER.',
        );
}

export type RawProvider = { request(args: { method: string; params?: unknown[] }): Promise<unknown> };
type Lookup = (host: string) => Promise<string[]>;
const resolve: Lookup = async (host) => (await dns.lookup(host, { all: true })).map((a) => a.address);

/**
 * The URL check plus, off a fork rehearsal, where the host name points and the age of the latest block. Prints the host.
 * Does nothing on a network that is not locked.
 */
export async function assertLockedRpc(
    network: string,
    url: string | undefined,
    provider: RawProvider,
    env: NodeJS.ProcessEnv = process.env,
    nowSeconds: number = Date.now() / 1000,
    lookup: Lookup = resolve,
): Promise<void> {
    if (!isLocked(network)) return;
    assertLockedRpcUrl(network, url, env);
    const host = hostname(url);
    if (env.FORK_DEPLOYER) {
        console.log(`RPC host (${network}): ${host}, LOCAL FORK (FORK_DEPLOYER is set), not Base`);
        return;
    }
    // a name that does not resolve here fails on the request below
    const addresses = isIP(host) ? [] : await lookup(host).catch(() => []);
    if (addresses.some(isPrivateAddress))
        refuse(network, `The RPC host ${host} points at this machine or a private network, so it is a fork and not Base.`);
    const block = (await provider.request({ method: 'eth_getBlockByNumber', params: ['latest', false] })) as {
        number?: string;
        timestamp?: string;
    } | null;
    const age = Math.round(nowSeconds - Number(block?.timestamp ?? NaN));
    if (!(Math.abs(age) <= MAX_BLOCK_AGE_SECONDS))
        refuse(
            network,
            `The latest block of the RPC host ${host} is ${Number.isNaN(age) ? 'unreadable' : `${age} s old`} ` +
                `(limit ${MAX_BLOCK_AGE_SECONDS} s): a stopped fork, a stuck node, or a wrong clock on this machine.`,
        );
    console.log(`RPC host (${network}): ${host}, latest block ${Number(block!.number)}, ${age} s old`);
}
