// npx ts-node --transpile-only scripts/recovery/k1/repairBatchLib.test.ts   (no network)
import test from 'node:test';
import assert from 'node:assert';
import fs from 'fs';
import path from 'path';
import {
    buildMigrationArg,
    checkImmutables,
    checkTranche,
    classifyTranche,
    codeEmbedsAddress,
    enabledFromFeeLogs,
    expectedUserManagerContract,
    extractImmutables,
    findDuplicates,
    immutableNamesFromAst,
    matchesArtifact,
    maskImmutables,
    Snapshot,
    sortAddresses,
    staleFeeRecipients,
    stripMetadata,
    wordToAddress,
} from './repairBatchLib';

const A = '0x00000000000000000000000000000000000000aa';
const B = '0x00000000000000000000000000000000000000Bb';
const C = '0x0000000000000000000000000000000000000Ccc';
const POOL = '0x1000000000000000000000000000000000000001';
const T0 = '0x2000000000000000000000000000000000000001';
const T1 = '0x2000000000000000000000000000000000000002';

test('item 4: duplicates and ascending order', () => {
    assert.deepStrictEqual(
        findDuplicates([A, B, A.toUpperCase().replace('0X', '0x')]),
        [A],
    );
    assert.deepStrictEqual(sortAddresses([C, A, B]), [A, B, C]);
    assert.throws(() => sortAddresses([A, B, A]), /duplicate/);
});

// A synthetic snapshot in the shape the builder writes to the gitignored out/ directory (no real addresses).
const fixture: Snapshot = JSON.parse(
    fs.readFileSync(
        path.join(__dirname, 'fixtures', 'synthetic-active-tranches.json'),
        'utf8',
    ),
);

test('item 2: migration argument covers every pool and tranche, entries sorted', () => {
    const snapshot = fixture;
    assert.deepStrictEqual(buildMigrationArg(snapshot), [
        {
            lendingPool: POOL,
            tranches: [
                { tranche: T0, holders: [A, B, C] },
                { tranche: T1, holders: [] },
            ],
        },
    ]);
    assert.throws(
        () =>
            buildMigrationArg({
                ...snapshot,
                pairs: [
                    ...snapshot.pairs,
                    { lendingPool: POOL, tranche: T0, user: A },
                ],
            }),
        /duplicate/,
    );
    assert.throws(
        () =>
            buildMigrationArg({
                ...snapshot,
                pairs: [
                    ...snapshot.pairs,
                    { lendingPool: POOL, tranche: T0, user: B },
                ],
            }),
        /duplicate/,
        'a user is either a holder or listed without shares',
    );
    assert.throws(
        () =>
            buildMigrationArg({
                ...snapshot,
                pairs: [{ lendingPool: POOL, tranche: B, user: A }],
            }),
        /not in the pool list/,
    );
    assert.throws(
        () =>
            buildMigrationArg({
                ...snapshot,
                pairs: [{ lendingPool: A, tranche: T0, user: A }],
            }),
        /is not in/,
    );
});

test('item 2: candidates split into holders and listed users without shares', () => {
    assert.deepStrictEqual(
        classifyTranche({
            candidates: [
                { user: C, shares: 5n },
                { user: B, shares: 0n },
                { user: A, shares: 1n },
                { user: T1, shares: 0n },
                { user: C, shares: 5n },
            ],
            trancheUsersArray: [B, C],
        }),
        { holders: [A, C], listedWithoutShares: [B] },
        'an unlisted user without shares is dropped; repeats count once',
    );
});

test('items 2, 4, 7: per-tranche execution-time conditions', () => {
    const ok = {
        tranche: T0,
        totalSupply: 30n,
        holders: [
            { user: A, shares: 10n },
            { user: B, shares: 20n },
        ],
        listedWithoutShares: [] as { user: string; shares: bigint }[],
        trancheUsersArray: [B],
        isPendingLossMint: false,
    };
    assert.deepStrictEqual(
        checkTranche(ok),
        [],
        'a missing array entry is re-listed by the migration',
    );
    assert.match(
        checkTranche({ ...ok, totalSupply: 31n }).join(),
        /totalSupply/,
    );
    assert.match(
        checkTranche({
            ...ok,
            holders: [...ok.holders, { user: C, shares: 0n }],
        }).join(),
        /holds nothing/,
    );
    assert.deepStrictEqual(
        checkTranche({
            ...ok,
            listedWithoutShares: [{ user: C, shares: 0n }],
            trancheUsersArray: [B, C],
        }),
        [],
        'a listed user without shares is removed by the migration',
    );
    assert.match(
        checkTranche({
            ...ok,
            listedWithoutShares: [{ user: C, shares: 0n }],
        }).join(),
        /is not listed/,
    );
    assert.match(
        checkTranche({
            ...ok,
            listedWithoutShares: [{ user: C, shares: 3n }],
            trancheUsersArray: [B, C],
        }).join(),
        /holds 3/,
    );
    assert.match(
        checkTranche({ ...ok, trancheUsersArray: [B, B] }).join(),
        /duplicates/,
    );
    assert.match(
        checkTranche({ ...ok, trancheUsersArray: [B, C] }).join(),
        /missing from the input/,
    );
    assert.match(
        checkTranche({ ...ok, isPendingLossMint: true }).join(),
        /loss mint pending/,
    );
});

test('item 1: contract per chain', () => {
    assert.strictEqual(expectedUserManagerContract('base'), 'UserManager');
    assert.strictEqual(expectedUserManagerContract('xdc'), 'UserManagerLite');
    assert.strictEqual(
        expectedUserManagerContract('xdc-usdc'),
        'UserManagerLite',
    );
    assert.strictEqual(
        expectedUserManagerContract('base-eurc'),
        'UserManagerLite',
    );
    assert.strictEqual(
        expectedUserManagerContract('base-usdt'),
        'UserManagerLite',
    );
    assert.throws(() => expectedUserManagerContract('plume'));
});

// a tiny "runtime code": 4 bytes of code, one 32-byte immutable at offset 4, then 2 bytes of CBOR metadata + length
const word = (a: string) => '0'.repeat(24) + a.slice(2).toLowerCase();
const refs = { '7': [{ start: 4, length: 32 }] };
const artifact = '0x6080604a' + '00'.repeat(32) + 'a1b2' + '0002';

test('item 1: bytecode identity with immutables and metadata masked', () => {
    const deployed = '0x6080604a' + word(A) + 'ffff' + '0002';
    assert.ok(matchesArtifact(deployed, artifact, refs));
    assert.ok(
        !matchesArtifact(
            '0x6080604b' + word(A) + 'ffff' + '0002',
            artifact,
            refs,
        ),
        'different code',
    );
    assert.strictEqual(stripMetadata('0x6080' + 'abcd' + '0002'), '6080');
    assert.strictEqual(
        maskImmutables(deployed, refs).slice(8, 72),
        '0'.repeat(64),
    );
    assert.deepStrictEqual(extractImmutables(deployed, refs), {
        '7': '0x' + word(A),
    });
    assert.strictEqual(wordToAddress('0x' + word(A)), A);
    assert.throws(() => wordToAddress('0x' + 'f'.repeat(64)), /not an address/);
    assert.throws(
        () =>
            extractImmutables('0x' + word(A) + word(B), {
                '1': [
                    { start: 0, length: 32 },
                    { start: 32, length: 32 },
                ],
            }),
        /inconsistent/,
    );
});

test('item 1: constructor-fixed addresses must equal the deployment and the live implementation', () => {
    const newCode = '0x6080604a' + word(A) + 'ffff0002';
    const liveCode = '0x60aa' + word(A) + '00';
    const base = {
        label: 'X',
        newCode,
        liveCode,
        refs,
        idToName: { '7': '_userManager' },
        expected: { _userManager: A },
    };
    assert.deepStrictEqual(checkImmutables(base), []);
    assert.match(
        checkImmutables({ ...base, expected: { _userManager: B } }).join(),
        /expected/,
    );
    assert.match(
        checkImmutables({ ...base, liveCode: '0x60aa' + word(B) }).join(),
        /live implementation does not embed/,
    );
    assert.match(
        checkImmutables({ ...base, expected: {} }).join(),
        /no expected value/,
    );
    assert.match(checkImmutables({ ...base, idToName: {} }).join(), /no name/);
    assert.ok(codeEmbedsAddress(liveCode, A));
});

test('immutable names from the AST', () => {
    const sources = {
        'a.sol': {
            ast: {
                nodeType: 'SourceUnit',
                nodes: [
                    {
                        nodeType: 'VariableDeclaration',
                        id: 7,
                        name: '_userManager',
                        mutability: 'immutable',
                    },
                    {
                        nodeType: 'VariableDeclaration',
                        id: 8,
                        name: 'x',
                        mutability: 'mutable',
                    },
                ],
            },
        },
    };
    assert.deepStrictEqual(immutableNamesFromAst(sources), {
        '7': '_userManager',
    });
});

test('item 5: stale fee recipients', () => {
    const enabled = enabledFromFeeLogs([
        { user: A, enabled: true },
        { user: B, enabled: true },
        { user: B, enabled: false },
        { user: C, enabled: true },
    ]);
    assert.deepStrictEqual(enabled.sort(), [A, C.toLowerCase()].sort());
    assert.deepStrictEqual(staleFeeRecipients(enabled, [C]), [A]);
});

// With compiled hardhat artifacts present, the type check must tell the full UserManager from UserManagerLite.
test('item 1: UserManager and UserManagerLite artifacts are told apart', (t) => {
    const dir = path.join(
        __dirname,
        '..',
        '..',
        '..',
        'artifacts',
        'build-info',
    );
    if (!fs.existsSync(dir)) {
        t.skip('run `npx hardhat compile` first');
        return;
    }
    let full: any;
    let lite: any;
    for (const f of fs.readdirSync(dir)) {
        const out = JSON.parse(
            fs.readFileSync(path.join(dir, f), 'utf8'),
        ).output;
        full ??= out.contracts['src/core/UserManager.sol']?.UserManager;
        lite ??= out.contracts['src/core/UserManagerLite.sol']?.UserManagerLite;
    }
    assert.ok(full && lite);
    const code = (c: any) => '0x' + c.evm.deployedBytecode.object;
    const r = (c: any) => c.evm.deployedBytecode.immutableReferences;
    assert.ok(matchesArtifact(code(lite), code(lite), r(lite)));
    assert.ok(!matchesArtifact(code(full), code(lite), r(lite)));
    assert.ok(!matchesArtifact(code(lite), code(full), r(full)));
});
