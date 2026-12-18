/**
 * The guards of the locked stacks are really called: each test runs the real script function with one check failing and
 * expects it to stop. Nothing here leaves the in-process hardhat network.
 */
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { getAddress, Interface, keccak256, toUtf8Bytes, Wallet } from 'ethers';
import hre from 'hardhat';
import { CHAIN_CONFIGS } from '../../scripts/_config/chains';
import * as accounts from '../../scripts/_modules/getAccounts';
import * as files from '../../scripts/_utils/deploymentFileFactory';
import * as gate from '../../scripts/_utils/epochGateLib';
import * as networkEnv from '../../scripts/_utils/networkEnv';
import * as context from '../../scripts/deploy/poolBatchContext';
import * as lib from '../../scripts/deploy/poolBatchLib';
import { buildPoolBatch } from '../../scripts/deploy/buildPoolBatch';
import { GLOBAL_ROLE, poolRoleId } from '../../scripts/deploy/roleHolders';
import * as source from '../../scripts/_utils/secondSource';
import { checkPoolSetup } from '../../scripts/smokeTests/checkPoolSetup';
import { main as deploy3 } from '../../scripts/deploy_3';

const ROOT = path.join(__dirname, '..', '..');
const LOCKED = ['base-eurc', 'base-usdt'];
const a = (s: string) => getAddress('0x' + keccak256(toUtf8Bytes(s)).slice(26));
const PUBLIC = 'https://mainnet.base.org';

let undo: (() => void)[] = [];
function patch<T extends object, K extends keyof T>(target: T, key: K, value: unknown) {
    const own = Object.getOwnPropertyDescriptor(target, key);
    Object.defineProperty(target, key, { value, configurable: true, enumerable: true, writable: true });
    undo.push(() => (own ? Object.defineProperty(target, key, own) : delete target[key]));
}
function setEnv(name: string, value: string | undefined) {
    const before = process.env[name];
    undo.push(() => (before === undefined ? delete process.env[name] : (process.env[name] = before)));
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
}
const stop = (message: string) => async () => {
    throw new Error(message);
};

describe('the guards of the locked stacks are called', function () {
    this.timeout(60_000); // the in-process node starts on first use
    let dir: string;
    beforeEach(() => {
        dir = fs.mkdtempSync(path.join(os.tmpdir(), 'kasu-guards-'));
        patch(console, 'log', () => undefined);
        patch(console, 'error', () => undefined);
        setEnv('FORK_DEPLOYER', undefined);
        // never the machine's own env files
        patch(networkEnv, 'loadNetworkEnvNonSigner', () => undefined);
        patch(networkEnv, 'readNetworkEnv', () => ({}));
        patch(networkEnv, 'networkSignerKeys', () => ({ DEPLOYER_KEY: '', ADMIN_KEY: '', ALICE_KEY: '', BOB_KEY: '' }));
    });
    afterEach(() => {
        for (const u of undo.reverse()) u();
        undo = [];
        fs.rmSync(dir, { recursive: true, force: true });
    });
    const onNetwork = (network: string, url: string | undefined = PUBLIC) => {
        patch(hre.network, 'name', network);
        patch(hre.network.config as { url?: string }, 'url', url);
    };

    for (const network of LOCKED) {
        it(`${network}: getAccounts refuses signers that are not the expected deployer`, async () => {
            onNetwork(network);
            await assert.rejects(accounts.getAccounts(network), /DEPLOYER GUARD FAILED, nothing sent/);
        });
        it(`${network}: getAccounts refuses a local node without FORK_DEPLOYER`, async () => {
            onNetwork(network, 'http://127.0.0.1:8545');
            await assert.rejects(accounts.getAccounts(network), /RPC REFUSED, nothing sent/);
        });
        it(`${network}: deploy_3 stops at a failed epoch gate, before any transaction`, async () => {
            onNetwork(network);
            const file = path.join(dir, 'book.json');
            fs.writeFileSync(file, JSON.stringify({ network, KasuController: { address: a('controller') } }));
            patch(files, 'getDeploymentFilePath', () => ({ folderPath: dir, filePath: file }));
            let used = 0;
            const signer = new Proxy(new Wallet(keccak256(toUtf8Bytes('throwaway'))), {
                get: (t, k) => {
                    if (k === 'getAddress') return async () => CHAIN_CONFIGS[network].expectedDeployer;
                    if (k !== 'then') used++;
                    return Reflect.get(t, k);
                },
            });
            patch(accounts, 'getAccounts', async () => [signer, signer]);
            let asked: unknown[] = [];
            patch(gate, 'enforceEpochGate', async (_p: unknown, ...rest: unknown[]) => {
                asked = rest;
                throw new Error('gate says no');
            });
            await assert.rejects(deploy3(), /gate says no/);
            assert.deepEqual(asked, [network, 'deploy_3']);
            assert.equal(used, 0, 'the signer was used before the gate');
        });

        describe(`${network}: pool batches`, () => {
            const plan: lib.PoolPlan = {
                pools: [
                    {
                        poolName: 'Guard test',
                        poolSymbol: 'GT',
                        targetExcessLiquidityPercentage: '0',
                        minExcessLiquidityPercentage: '0',
                        tranches: [{ ratio: '10000', interestRate: '1', minDepositAmount: '1', maxDepositAmount: '2' }],
                        drawRecipient: a('borrower'),
                        desiredDrawAmount: '0',
                        address: a('pool'),
                    },
                ],
            };
            const book = { network, KasuController: { address: a('controller') }, LendingPoolManager: { address: a('manager') }, FixedTermDeposit: { address: a('ftd') } };
            let written: string[];
            const output: string[] = [];
            const setup = (others: Record<string, lib.Book> = {}) => {
                onNetwork(network);
                setEnv('BATCH', 'A');
                patch(hre.ethers.provider, 'getNetwork', async () => ({ chainId: 8453n }));
                patch(context, 'loadPoolBatchContext', () => ({
                    stack: { network, symbol: 'X', label: 'X', tokenForkTest: '' },
                    cfg: CHAIN_CONFIGS[network],
                    safes: { poolAdmin: CHAIN_CONFIGS[network].poolAdminMultisig, poolManager: CHAIN_CONFIGS[network].poolManagerMultisig },
                    plan,
                    book,
                    others,
                }));
                patch(gate, 'enforceEpochGate', async () => undefined);
                patch(context, 'assertStackIdentity', async () => undefined);
                written = [];
                output.length = 0;
                patch(fs, 'writeFileSync', (f: string) => void written.push(path.basename(f)));
                patch(console, 'log', (...x: unknown[]) => void output.push(x.join(' ')));
            };
            const batchA = `${network}-batch-A.json`;

            it('a batch is written when every check passes, with the draw recipient in plain sight', async () => {
                setup();
                await buildPoolBatch();
                assert.deepEqual(written, [batchA]);
                assert.match(output.join('\n'), new RegExp(`DRAW RECIPIENTS[\\s\\S]*>>> ${a('borrower')}  Guard test`));
            });
            it('batch A stops at a failed epoch gate', async () => {
                setup();
                patch(gate, 'enforceEpochGate', stop('gate says no'));
                await assert.rejects(buildPoolBatch(), /gate says no/);
                assert.deepEqual(written, []);
            });
            it('the builder refuses a target in another deployment\'s book', async () => {
                setup({ base: { LendingPoolManager: { address: a('manager') } } });
                await assert.rejects(buildPoolBatch(), /is a base contract/);
                assert.deepEqual(written, []);
            });
            it('the builder stops when the book is not this stack', async () => {
                setup();
                patch(context, 'assertStackIdentity', stop('not this stack'));
                await assert.rejects(buildPoolBatch(), /not this stack/);
                assert.deepEqual(written, []);
            });
            it('the read-back reads the role events of the whole life of the stack, and fails when a read fails', async () => {
                setup();
                (book as lib.Book).startBlock = 100;
                patch(source, 'openSecondSource', async () => undefined);
                undo.push(() => delete (book as lib.Book).startBlock);
                const asked: unknown[] = [];
                patch(hre.ethers.provider, 'getBlockNumber', async () => 15_000);
                patch(hre.ethers.provider, 'getLogs', async (f: { address: string; fromBlock: number; toBlock: number; topics?: unknown }) => {
                    asked.push([f.address, f.fromBlock, f.toBlock, f.topics]);
                    if (f.fromBlock > 101) throw new Error('connection reset');
                    return [];
                });
                await assert.rejects(checkPoolSetup(), /connection reset/);
                assert.deepEqual(asked, [
                    [a('controller'), 101, 10_100, undefined],
                    [a('controller'), 10_101, 15_000, undefined],
                ]);
            });
            describe('the read-back uses what the events say', () => {
                const EVENTS = new Interface([
                    'event RoleGranted(bytes32 indexed role, address indexed account, address indexed sender)',
                    'event RoleRevoked(bytes32 indexed role, address indexed account, address indexed sender)',
                ]);
                const CALLS = new Interface([
                    'function name() view returns (string)',
                    'function symbol() view returns (string)',
                    'function poolConfiguration() view returns (((uint256,uint256,uint256,uint256)[], address, uint256, uint256, uint256, uint256))',
                    'function hasLendingPoolRole(address,bytes32,address) view returns (bool)',
                    'function hasRole(bytes32,address) view returns (bool)',
                    'function lendingPoolFixedTermDepositConfigCount(address) view returns (uint256)',
                ]);
                const c = CHAIN_CONFIGS[network];
                const managerRole = poolRoleId(a('pool'), lib.ROLE.ROLE_POOL_MANAGER);
                const planned: [string, string][] = [
                    [GLOBAL_ROLE.ROLE_KASU_ADMIN, c.kasuMultisig],
                    [GLOBAL_ROLE.ROLE_LENDING_POOL_FACTORY, a('factory')],
                    [GLOBAL_ROLE.ROLE_LENDING_POOL_CREATOR, c.poolAdminMultisig],
                    [GLOBAL_ROLE.ROLE_PROTOCOL_FEE_CLAIMER, c.protocolFeeClaimer],
                    ...lib
                        .expectedPoolRoles({ poolAdmin: c.poolAdminMultisig, poolManager: c.poolManagerMultisig })
                        .map((r): [string, string] => [poolRoleId(a('pool'), lib.ROLE[r.role]), r.account]),
                ];
                /** The whole read-back on a pool set up as planned, plus `extra` events; `held`: more roles the contract reports. */
                const readBack = async (extra: [string, string, string][] = [], held: [string, string][] = [], seen: { first?: boolean; second?: boolean } = {}) => {
                    setup();
                    patch(context, 'loadPoolBatchContext', () => ({
                        stack: { network, symbol: 'X', label: 'X', tokenForkTest: '' },
                        cfg: { ...c, lendingPoolAddresses: [a('pool')] },
                        safes: { poolAdmin: c.poolAdminMultisig, poolManager: c.poolManagerMultisig },
                        plan,
                        book: { ...book, startBlock: 100, LendingPoolFactory: { address: a('factory') } },
                        others: {},
                    }));
                    const log = (name: string, role: string, who: string, index: number) => ({
                        ...EVENTS.encodeEventLog(name, [role, who, a('sender')]),
                        transactionHash: '0xt',
                        index,
                        logIndex: index,
                    });
                    const grants = planned.map(([role, who], i) => log('RoleGranted', role, who, i));
                    const more = extra.map(([name, role, who], i) => log(name, role, who, 100 + i));
                    const pinned: unknown[] = [];
                    // the second RPC, behind fetch; `seen.x === false`: that node leaves `extra` out
                    setEnv('BASE_CHECK_RPC_URL', 'https://8.8.8.8');
                    const block = (tag: unknown) => ({ number: '0xc8', hash: `0xh${tag}`, timestamp: `0x${Math.round(Date.now() / 1000).toString(16)}` });
                    patch(globalThis, 'fetch', async (_u: string, init: { body: string }) => {
                        const { method, params } = JSON.parse(init.body);
                        if (method === 'eth_getLogs') pinned.push(Number(params[0].toBlock));
                        const result = method === 'eth_getLogs' ? [...grants, ...(seen.second === false ? [] : more)] : block(params[0]);
                        return new Response(JSON.stringify({ result }));
                    });
                    patch(hre.network.provider, 'request', async (r: { params: unknown[] }) => block(r.params[0]));
                    let head = 200;
                    patch(hre.ethers.provider, 'getBlockNumber', async () => head++); // a second call would get another block
                    patch(hre.ethers.provider, 'getLogs', async (f: { toBlock: number }) => {
                        pinned.push(f.toBlock);
                        return [...grants, ...(seen.first === false ? [] : more)];
                    });
                    const has = new Set([...planned, ...held].map(([role, who]) => `${role}:${getAddress(who)}`));
                    patch(hre.ethers.provider, 'call', async (tx: { data: string; blockTag?: unknown }) => {
                        pinned.push(Number(tx.blockTag));
                        const call = CALLS.parseTransaction(tx)!;
                        const answers: Record<string, () => unknown> = {
                            name: () => 'Guard test',
                            symbol: () => 'GT',
                            poolConfiguration: () => [[[10000, 1, 1, 2]], a('borrower'), 0, 0, 0, 0],
                            hasLendingPoolRole: () => true,
                            hasRole: () => has.has(`${call.args[0]}:${call.args[1]}`),
                            lendingPoolFixedTermDepositConfigCount: () => 0,
                        };
                        return CALLS.encodeFunctionResult(call.name, [answers[call.name]()]);
                    });
                    const errors: string[] = [];
                    patch(console, 'error', (x: string) => void errors.push(x));
                    const before = process.exitCode;
                    process.exitCode = 0;
                    try {
                        await checkPoolSetup();
                        assert.deepEqual([...new Set(pinned)], [200], 'a read at another block');
                        return { exit: process.exitCode, errors: errors.join('\n') };
                    } finally {
                        process.exitCode = before;
                    }
                };

                it('passes with the planned holders', async () => {
                    assert.deepEqual(await readBack(), { exit: 0, errors: '' });
                });
                it('fails on a holder nobody planned', async () => {
                    const r = await readBack([['RoleGranted', managerRole, a('stranger')]], [[managerRole, a('stranger')]]);
                    assert.equal(r.exit, 1);
                    assert.match(r.errors, new RegExp(`ROLE_POOL_MANAGER: extra holder ${a('stranger')}`));
                });
                it('fails when one of the two RPCs leaves the stranger out', async () => {
                    const stranger: [string, string, string][] = [['RoleGranted', managerRole, a('stranger')]];
                    await assert.rejects(readBack(stranger, [], { first: false }), /THE TWO RPCS DISAGREE/);
                    for (const u of undo.reverse()) u();
                    undo = [];
                    await assert.rejects(readBack(stranger, [], { second: false }), /THE TWO RPCS DISAGREE/);
                });
                it('fails when the contract contradicts the events: the node left a grant out', async () => {
                    const gone: [string, string, string][] = [
                        ['RoleGranted', managerRole, a('stranger')],
                        ['RoleRevoked', managerRole, a('stranger')],
                    ];
                    assert.equal((await readBack(gone)).exit, 0);
                    for (const u of undo.reverse()) u();
                    undo = [];
                    const r = await readBack(gone, [[managerRole, a('stranger')]]);
                    assert.equal(r.exit, 1);
                    assert.match(r.errors, /incomplete event read: .* the contract says otherwise/);
                });
            });
            it('the read-back stops when the book is not this stack', async () => {
                setup();
                patch(context, 'assertStackIdentity', stop('not this stack'));
                await assert.rejects(checkPoolSetup(), /not this stack/);
            });
        });
    }

    it('FORK_DEPLOYER signs on a local node only, on every network', async () => {
        for (const network of [...LOCKED, 'base', 'xdc'])
            for (const url of [PUBLIC, 'http://192.168.1.5:8545', undefined]) {
                onNetwork(network, url);
                if (url === undefined) delete (hre.network.config as { url?: string }).url;
                setEnv('FORK_DEPLOYER', CHAIN_CONFIGS['base-eurc'].expectedDeployer);
                await assert.rejects(accounts.getAccounts(network), /FORK_DEPLOYER is for a local fork only/, `${network} ${url}`);
            }
    });

    it('a signer key in the shell never signs', async () => {
        for (const u of undo.reverse()) u(); // the real networkSignerKeys
        undo = [];
        const shell = keccak256(toUtf8Bytes('throwaway-shell'));
        for (const v of networkEnv.SIGNER_KEY_VARS) setEnv(v, shell);
        for (const network of [...LOCKED, 'base', 'xdc']) {
            assert.deepEqual(Object.values(networkEnv.networkSignerKeys(network, dir)), ['', '', '', ''], network);
            assert.deepEqual(networkEnv.hardhatNetworkAccounts(network, dir), [], network);
        }
        patch(networkEnv, 'loadNetworkEnvNonSigner', () => undefined);
        patch(networkEnv, 'networkSignerKeys', () => ({ DEPLOYER_KEY: '', ADMIN_KEY: '', ALICE_KEY: '', BOB_KEY: '' }));
        const signers = await accounts.getAccounts('base');
        const addresses = await Promise.all(signers.slice(0, 4).map((s) => s.getAddress()));
        assert.ok(!addresses.includes(new Wallet(shell).address));
    });

    it('deployImplementations signs through getAccounts', () => {
        const source = fs.readFileSync(path.join(ROOT, 'scripts/rollout/deployImplementations.ts'), 'utf8');
        assert.match(source, /\(await getAccounts\(network\)\)\[0\]/);
        assert.ok(!/getSigners\(/.test(source));
    });
});

describe('epoch gate: does the asset have a blacklist', () => {
    const rpc = (e: unknown) => ({ call: async () => Promise.reject(e), resolveName: async (n: string) => n }) as never;
    const ask = (e: unknown) => gate.assetBlacklisted(rpc(e), a('asset'), a('receiver'));
    const err = (message: string, extra: object = {}) => Object.assign(new Error(message), extra);

    it('only an empty contract revert means no', async () => {
        assert.equal(await ask(err('execution reverted', { code: 3 })), undefined); // hardhat provider on Base
        assert.equal(await ask(err('execution reverted', { code: 3, data: '0x' })), undefined);
        const wrapped = err('missing revert data', { code: 'CALL_EXCEPTION', data: null, info: { error: { code: 3, message: 'execution reverted' } } });
        assert.equal(await ask(wrapped), undefined); // plain ethers
    });
    it('every other failure is thrown', async () => {
        for (const e of [
            err('Too Many Requests error received from mainnet.base.org', { code: -32005 }),
            err('timeout', { code: 'TIMEOUT' }),
            err('header not found', { code: -32000 }),
            err('could not decode result data', { code: 'BAD_DATA', value: '0x' }),
            err('execution reverted: paused', { code: 3, data: '0x08c379a0' }),
            err('execution reverted', { code: 3, data: '0x12345678' }),
            err('missing revert data', { code: 'CALL_EXCEPTION', data: null, info: { error: { code: -32005, message: 'rate limit' } } }),
        ])
            await assert.rejects(ask(e), (x: Error) => x === e, e.message);
    });

    describe('against chains.ts', () => {
        let output: string[];
        const run = async (network: string, answer: 'false' | 'true' | 'none') => {
            patch(files, 'getDeploymentFilePath', (n: string) => ({ folderPath: '', filePath: path.join(dir, `${n}.json`) }));
            for (const n of [network, 'base'])
                fs.writeFileSync(path.join(dir, `${n}.json`), JSON.stringify({ network: n, SystemVariables: { address: a(`${n}-sv`) }, USDC: { address: a('asset') } }));
            const word = (v: string | bigint) => '0x' + BigInt(v).toString(16).padStart(64, '0');
            const provider = {
                getNetwork: async () => ({ chainId: 8453n }),
                getBlock: async () => ({ number: 1, timestamp: 1_800_000_000 }),
                resolveName: async (n: string) => n,
                call: async (tx: { to: string }) => {
                    if (getAddress(tx.to) !== a('asset')) return word(1n);
                    if (answer === 'none') throw Object.assign(new Error('execution reverted'), { code: 3 });
                    return word(answer === 'true' ? 1n : 0n);
                },
            } as never;
            output = [];
            patch(console, 'log', () => undefined);
            patch(console, 'error', (x: string) => void output.push(x));
            return gate.runEpochGate(provider, network, 'base');
        };
        let dir: string;
        beforeEach(() => void (dir = fs.mkdtempSync(path.join(os.tmpdir(), 'kasu-gate-'))));
        afterEach(() => {
            for (const u of undo.reverse()) u();
            undo = [];
            fs.rmSync(dir, { recursive: true, force: true });
        });

        it('base-eurc needs a real answer', async () => {
            assert.equal(CHAIN_CONFIGS['base-eurc'].assetHasBlacklist, true);
            assert.equal(await run('base-eurc', 'false'), true);
            assert.equal(await run('base-eurc', 'none'), false);
            assert.match(output.join('\n'), /has a blacklist, the chain says otherwise/);
            assert.equal(await run('base-eurc', 'true'), false);
            assert.match(output.join('\n'), /is blacklisted on the asset/);
        });
        it('base-usdt must have none', async () => {
            assert.equal(await run('base-usdt', 'none'), true);
            assert.equal(await run('base-usdt', 'false'), false);
            assert.match(output.join('\n'), /has no blacklist, the chain says otherwise/);
        });
        it('every network with an epoch reference says whether its asset has one', () => {
            for (const [n, c] of Object.entries(CHAIN_CONFIGS)) if (c.epochReferenceNetwork) assert.equal(typeof c.assetHasBlacklist, 'boolean', n);
        });
    });
});
