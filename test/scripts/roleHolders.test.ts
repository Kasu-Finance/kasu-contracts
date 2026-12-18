import assert from 'node:assert/strict';
import { getAddress, Interface, keccak256, toUtf8Bytes } from 'ethers';
import { ROLE } from '../../scripts/deploy/poolBatchLib';
import { checkRoleHolders, GLOBAL_ROLE, poolRoleId, replayRoles, RoleLog } from '../../scripts/deploy/roleHolders';

const a = (s: string) => getAddress('0x' + keccak256(toUtf8Bytes(s)).slice(26));
const [POOL, OTHER_POOL, SAFE, STRANGER] = ['pool', 'other-pool', 'safe', 'stranger'].map(a);
const I = new Interface([
    'event RoleGranted(bytes32 indexed role, address indexed account, address indexed sender)',
    'event RoleRevoked(bytes32 indexed role, address indexed account, address indexed sender)',
    'event LendingPoolRoleGranted(address indexed lendingPool, bytes32 indexed role, address indexed account)',
    'event LendingPoolRoleRevoked(address indexed lendingPool, bytes32 indexed role, address indexed account)',
    'event LendingPoolRoleRenounced(address indexed lendingPool, bytes32 indexed role, address indexed account)',
    'event Paused(address account)',
]);
const log = (name: string, ...args: string[]): RoleLog => I.encodeEventLog(name, args);
const granted = (roleId: string, who: string) => log('RoleGranted', roleId, who, SAFE);
const revoked = (roleId: string, who: string) => log('RoleRevoked', roleId, who, SAFE);
const poolGrant = (pool: string, role: string, who: string) => [granted(poolRoleId(pool, role), who), log('LendingPoolRoleGranted', pool, role, who)];

const MANAGER = ROLE.ROLE_POOL_MANAGER;
const expected = [
    { roleId: GLOBAL_ROLE.ROLE_KASU_ADMIN, account: SAFE },
    { roleId: poolRoleId(POOL, MANAGER), account: SAFE },
];
const base = [granted(GLOBAL_ROLE.ROLE_KASU_ADMIN, SAFE), ...poolGrant(POOL, MANAGER, SAFE), log('Paused', SAFE)];
const check = (logs: RoleLog[]) => checkRoleHolders(replayRoles(logs, [POOL]), expected, [POOL]).join('\n');

describe('role holders rebuilt from the controller events', () => {
    it('passes with exactly the planned holders', () => assert.equal(check(base), ''));
    it('finds a stranger with a pool role', () => {
        assert.match(check([...base, ...poolGrant(POOL, MANAGER, STRANGER)]), new RegExp(`ROLE_POOL_MANAGER: extra holder ${STRANGER}`));
    });
    it('finds one granted through plain grantRole, which emits no LendingPoolRole event', () => {
        assert.match(check([...base, granted(poolRoleId(POOL, ROLE.ROLE_POOL_FUNDS_MANAGER), STRANGER)]), /ROLE_POOL_FUNDS_MANAGER: extra holder/);
    });
    it('finds extra holders of global roles and of roles nobody can name', () => {
        for (const [name, roleId] of Object.entries(GLOBAL_ROLE))
            assert.match(check([...base, granted(roleId, STRANGER)]), new RegExp(`${name}: extra holder ${STRANGER}`));
        assert.match(check([...base, granted(a('x').padEnd(66, '0'), STRANGER)]), /unknown role .*: extra holder/);
    });
    it('accepts a role that was granted and then revoked or renounced, and sees a new grant after that', () => {
        const id = poolRoleId(POOL, MANAGER);
        const gone = [...base, ...poolGrant(POOL, MANAGER, STRANGER), revoked(id, STRANGER), log('LendingPoolRoleRenounced', POOL, MANAGER, STRANGER)];
        assert.equal(check(gone), '');
        assert.match(check([...gone, ...poolGrant(POOL, MANAGER, STRANGER)]), /extra holder/);
    });
    it('does not judge the roles of a pool outside the plan', () => {
        assert.equal(check([...base, ...poolGrant(OTHER_POOL, MANAGER, STRANGER)]), '');
    });
    it('fails on an incomplete read', () => {
        assert.match(check([]), /incomplete event read/);
        assert.match(check(base.slice(1)), /no event grants/);
        assert.throws(() => check([...base, log('LendingPoolRoleGranted', POOL, MANAGER, STRANGER)]), /incomplete event read/);
        assert.throws(() => check([...base, log('LendingPoolRoleRevoked', POOL, MANAGER, SAFE)]), /incomplete event read/);
    });
});
