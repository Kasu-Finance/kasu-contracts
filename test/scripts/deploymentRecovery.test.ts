import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { getCreateAddress } from 'ethers';
import {
    classifyAddressBook,
    moveAsideAborted,
    partialBookMessage,
    readAddressBook,
    writeDeploymentMeta,
} from '../../scripts/_utils/deploymentRecovery';
import { assertBeforeSend } from '../../scripts/_utils/deploymentPlan';
import {
    compareImmutables,
    compareStorageWiring,
    finalPhaseForbiddenAdmins,
    resolveRole,
} from '../../scripts/_utils/deploymentWiring';

const D = '0x2e202f7A4D5F670D76921aA44B94940bAa87d8F9';
const addr = (n: number) => getCreateAddress({ from: D, nonce: n });

describe('address book after a failed run', () => {
    it('classifies empty, partial and live books', () => {
        assert.equal(classifyAddressBook({ network: 'x', startBlock: 1 }).state, 'empty');
        const inProgress = {
            network: 'x',
            KSU: { address: addr(1) },
            deployment: { status: 'in-progress', deployer: D, firstNonce: 3 },
        };
        const c = classifyAddressBook(inProgress);
        assert.equal(c.state, 'partial');
        assert.match(c.reason, /never completed/);
        // an old-style book with contracts but without the core ones is partial, a full one is live
        assert.equal(classifyAddressBook({ KSU: { address: addr(1) } }).state, 'partial');
        const live = { KasuController: { address: addr(1) }, LendingPoolManager: { address: addr(2) } };
        assert.equal(classifyAddressBook(live).state, 'live');
        assert.equal(
            classifyAddressBook({ ...live, deployment: { status: 'complete', deployer: D, firstNonce: 0 } }).state,
            'live',
        );
    });

    it('refuses with a message that says what to do', () => {
        const m = partialBookMessage('/x/.openzeppelin/base-addresses.json', 'started and never completed');
        assert.match(m, /Refusing to run on top of a partial deployment/);
        assert.match(m, /Move the file aside/);
    });

    it('moves the partial book aside under a clear name, never overwriting', () => {
        const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'kasu-book-'));
        const file = path.join(dir, 'local-addresses.json');
        fs.writeFileSync(file, JSON.stringify({ network: 'local' }));
        writeDeploymentMeta(file, { status: 'in-progress', deployer: D, firstNonce: 7 });
        assert.equal(classifyAddressBook(readAddressBook(file)!).state, 'partial');

        const moved = moveAsideAborted(file, '42');
        assert.equal(path.basename(moved), 'local-addresses.aborted-42.json');
        assert.ok(!fs.existsSync(file));
        assert.equal(readAddressBook(file), undefined); // the next run starts clean, with no live book

        fs.writeFileSync(file, '{}');
        const again = moveAsideAborted(file, '42');
        assert.notEqual(again, moved);
        assert.ok(fs.existsSync(moved) && fs.existsSync(again));
    });
});

describe('assertBeforeSend', () => {
    const base = { name: 'X', deployer: D, startNonce: 5, planned: addr(6), latestNonce: 5, pendingNonce: 5 };
    it('passes only at the planned nonce with nothing pending and the planned address', () => {
        assert.doesNotThrow(() => assertBeforeSend(base));
        assert.throws(() => assertBeforeSend({ ...base, latestNonce: 6, pendingNonce: 6 }), /plan broken/);
        assert.throws(() => assertBeforeSend({ ...base, pendingNonce: 6 }), /plan broken/);
        assert.throws(() => assertBeforeSend({ ...base, planned: addr(7) }), /predicted/);
    });
});

describe('phase-1 admin is forbidden after handover', () => {
    const multisig = '0x1E9ed74140DA7B81a1612AA5df33F98Eb5Ea0B4D';
    const admin = '0x70997970C51812dc3A010C7d01b50e0d17dc79C8';
    it('lists the admin that deploy_3 revokes, the deployer and retired admins, never the multisig', () => {
        const out = finalPhaseForbiddenAdmins({ multisig, admin, deployer: D, revoked: [admin, multisig.toLowerCase()] });
        assert.deepEqual(out, [admin, D]);
        assert.deepEqual(finalPhaseForbiddenAdmins({ multisig }), []);
        assert.deepEqual(finalPhaseForbiddenAdmins({ multisig, admin: multisig }), []);
    });
});

describe('wiring read-back comparison', () => {
    const book = {
        KasuController: { address: addr(1) },
        LendingPoolManager: { address: addr(2) },
        UserManager: { address: addr(3) },
        LendingPoolFactory: { address: addr(4) },
        KasuAllowList: { address: addr(5) },
        ClearingCoordinator: { address: addr(6) },
        FixedTermDeposit: { address: addr(7) },
        Swapper: { address: addr(8) },
        USDC: { address: addr(9) },
    };
    const ctx = { book, wrappedNative: addr(10) };
    const contract = (n: string) => `contract ${n}`;

    it('accepts immutables that are the deployment\'s own addresses', () => {
        const checks = compareImmutables(
            'LendingPoolManager',
            [
                { name: '_controller', value: addr(1), typeString: contract('IKasuController') },
                { name: '_fixedTermDeposit', value: addr(7), typeString: contract('IFixedTermDeposit') },
                { name: '_underlyingAsset', value: addr(9), typeString: contract('IERC20') },
                { name: '_weth', value: addr(10), typeString: contract('IWETH9') },
                { name: '_swapper', value: addr(8), typeString: contract('ISwapper') },
                { name: 'MAX_REWARD_EPOCH_RATE', value: '0x' + '00'.repeat(31) + '05', typeString: 'uint256' },
            ],
            ctx,
        );
        assert.equal(checks.length, 5);
        assert.ok(checks.every((c) => c.passed), JSON.stringify(checks));
    });

    it('fails a foreign address, an unknown address immutable and an unresolvable role', () => {
        const [foreign] = compareImmutables(
            'FeeManager',
            [{ name: '_controller', value: addr(99), typeString: contract('IKasuController') }],
            ctx,
        );
        assert.equal(foreign.passed, false);
        assert.match(foreign.message, /expected the deployment's KasuController/);
        const [unknown] = compareImmutables(
            'X',
            [{ name: '_mystery', value: addr(1), typeString: 'address' }],
            ctx,
        );
        assert.equal(unknown.passed, false);
        assert.match(unknown.message, /no expected role/);
        const [noRole] = compareImmutables(
            'X',
            [{ name: '_weth', value: addr(10), typeString: contract('IWETH9') }],
            { book },
        );
        assert.equal(noRole.passed, false);
    });

    it('compares the values the initializers wrote (a front-run initialization shows up)', () => {
        const good = compareStorageWiring(
            'LendingPoolManager',
            {
                _lendingPoolFactory: addr(4),
                _kasuAllowList: addr(5),
                _userManager: addr(3),
                _clearingCoordinator: addr(6),
            },
            'lite',
            ctx,
        );
        assert.equal(good.length, 4);
        assert.ok(good.every((c) => c.passed));
        const bad = compareStorageWiring(
            'LendingPoolManager',
            { _lendingPoolFactory: addr(4), _kasuAllowList: addr(5), _userManager: addr(77), _clearingCoordinator: undefined },
            'lite',
            ctx,
        );
        assert.deepEqual(bad.map((c) => c.passed), [true, true, false, false]);
        // full-only wiring is not required in lite
        assert.equal(compareStorageWiring('KSULocking', {}, 'lite', ctx).length, 0);
        assert.equal(compareStorageWiring('KSULocking', {}, 'full', ctx).length, 2);
        assert.equal(resolveRole('USDC', { book: {}, usdc: addr(9) }), addr(9));
    });
});

describe('KSULockBonus getter expectations (deploymentState.bonusGetterExpectations)', () => {
    // eslint-disable-next-line @typescript-eslint/no-var-requires
    const { bonusGetterExpectations } = require('../../scripts/_utils/deploymentState');
    const book = {
        KSU: { address: '0x5D9b878744dbe721a3f33A60a6b102E289CeADBA' },
        KSULocking: { address: '0xB145C061684C701c2C018A3f322aa14F5A553CE1' },
    };
    const expected = (b: object, getter: string) =>
        bonusGetterExpectations({ book: b }).find((e: { getter: string }) => e.getter === getter).expected;

    it('expects the old KSU while the book has no KASU entry', () => {
        assert.equal(expected(book, 'ksuToken'), book.KSU.address);
        assert.equal(expected(book, 'ksuLocking'), book.KSULocking.address);
    });

    it('expects KASU once the book has it (the 2026-11 batch initializes the bonus with KASU)', () => {
        const kasu = '0xCa506b64bD6bba01BA5f166B6d8DB99b8415ca50';
        assert.equal(expected({ ...book, KASU: { address: kasu } }, 'ksuToken'), kasu);
    });
});
