/**
 * Who holds which role on a KasuController, rebuilt from its events. AccessControl has no list of holders, and
 * hasLendingPoolRole only answers for an account one already thinks of: a stranger with a pool role never shows up there.
 * Every grant, also one made with plain `grantRole` on a pool role's id, emits OpenZeppelin's RoleGranted, so that event
 * is the source; the LendingPoolRole* events are read too and must tell the same story. Pure functions.
 */
import { AbiCoder, getAddress, id, Interface, keccak256, ZeroHash } from 'ethers';

const CONTROLLER_EVENTS = new Interface([
    'event RoleGranted(bytes32 indexed role, address indexed account, address indexed sender)',
    'event RoleRevoked(bytes32 indexed role, address indexed account, address indexed sender)',
    'event LendingPoolRoleGranted(address indexed lendingPool, bytes32 indexed role, address indexed account)',
    'event LendingPoolRoleRevoked(address indexed lendingPool, bytes32 indexed role, address indexed account)',
    'event LendingPoolRoleRenounced(address indexed lendingPool, bytes32 indexed role, address indexed account)',
]);

export const GLOBAL_ROLE = {
    ROLE_KASU_ADMIN: ZeroHash,
    ROLE_LENDING_POOL_FACTORY: id('ROLE_LENDING_POOL_FACTORY'),
    ROLE_LENDING_POOL_CREATOR: id('ROLE_LENDING_POOL_CREATOR'),
    ROLE_PROTOCOL_FEE_CLAIMER: id('ROLE_PROTOCOL_FEE_CLAIMER'),
    ROLE_SWAPPER: id('ROLE_SWAPPER'),
    ROLE_KSU_PRICE_SETTER: id('ROLE_KSU_PRICE_SETTER'),
} as const;

const POOL_ROLE_NAMES = Object.fromEntries(
    ['ROLE_POOL_ADMIN', 'ROLE_POOL_CLEARING_MANAGER', 'ROLE_POOL_MANAGER', 'ROLE_POOL_FUNDS_MANAGER'].map((n) => [id(n), n]),
);

/** AccessControl id of a pool role (KasuController._getLendingPoolRole). */
export function poolRoleId(pool: string, role: string): string {
    return keccak256(AbiCoder.defaultAbiCoder().encode(['address', 'bytes32'], [pool, role]));
}

export type RoleLog = { topics: readonly string[]; data: string };
/** One (role, account) pair that was ever granted, and whether the events say it still holds. */
export type RoleEntry = { roleId: string; label: string; account: string; holds: boolean };

/**
 * Replays the controller's logs (all of them, in order). `pools` are the pools to name besides those the events mention.
 * Throws when the two event families disagree: logs are missing.
 */
export function replayRoles(logs: readonly RoleLog[], pools: string[]): RoleEntry[] {
    const labels = new Map<string, string>(Object.entries(GLOBAL_ROLE).map(([name, roleId]) => [roleId, name]));
    for (const p of pools)
        for (const [role, name] of Object.entries(POOL_ROLE_NAMES)) labels.set(poolRoleId(p, role), `${getAddress(p)} ${name}`);
    const entries = new Map<string, RoleEntry>();
    const key = (roleId: string, account: string) => `${roleId}:${getAddress(account)}`;
    for (const log of logs) {
        const e = CONTROLLER_EVENTS.parseLog(log);
        if (!e) continue;
        if (e.name === 'RoleGranted' || e.name === 'RoleRevoked') {
            const entry = { roleId: e.args.role, label: '', account: getAddress(e.args.account), holds: e.name === 'RoleGranted' };
            entries.set(key(e.args.role, e.args.account), entry);
            continue;
        }
        const roleId = poolRoleId(e.args.lendingPool, e.args.role);
        labels.set(roleId, `${getAddress(e.args.lendingPool)} ${POOL_ROLE_NAMES[e.args.role] ?? e.args.role}`);
        // emitted right after the OpenZeppelin event, or alone when the call changed nothing
        const entry = entries.get(key(roleId, e.args.account));
        if (Boolean(entry?.holds) !== (e.name === 'LendingPoolRoleGranted'))
            throw new Error(`incomplete event read: ${e.name} for ${e.args.account} without its RoleGranted or RoleRevoked`);
    }
    return [...entries.values()].map((e) => ({ ...e, label: labels.get(e.roleId) ?? `unknown role ${e.roleId}` }));
}

export type ExpectedHolder = { roleId: string; account: string };

/**
 * Compares the replay with what must be. `checkedPools`: only these pools' roles are judged (others may exist), plus
 * every global role and every role nobody can name. A missing expected holder means a missing role or an incomplete read.
 */
export function checkRoleHolders(entries: RoleEntry[], expected: ExpectedHolder[], checkedPools: string[]): string[] {
    const want = new Set(expected.map((e) => `${e.roleId}:${getAddress(e.account)}`));
    const problems: string[] = [];
    const held = new Set<string>();
    for (const e of entries.filter((x) => x.holds)) {
        const k = `${e.roleId}:${e.account}`;
        held.add(k);
        const pool = /^(0x[0-9a-fA-F]{40}) /.exec(e.label)?.[1];
        if (pool && !checkedPools.some((p) => getAddress(p) === pool)) continue;
        if (!want.has(k)) problems.push(`${e.label}: extra holder ${e.account}`);
    }
    for (const k of want) if (!held.has(k)) problems.push(`no event grants ${k.replace(':', ' to ')}: role missing or incomplete event read`);
    return problems;
}
