// node --test scripts/storage/checkStorageLayout.test.js
'use strict';

const test = require('node:test');
const assert = require('node:assert');
const {
    compareLayouts,
    sourceHasRenameAnnotation,
    normalizeTypeId,
} = require('./checkStorageLayout');

const types = {
    t_address: { encoding: 'inplace', label: 'address', numberOfBytes: '20' },
    t_uint256: { encoding: 'inplace', label: 'uint256', numberOfBytes: '32' },
    't_mapping(t_address,t_uint256)': {
        encoding: 'mapping',
        key: 't_address',
        value: 't_uint256',
        label: 'mapping(address => uint256)',
        numberOfBytes: '32',
    },
    't_struct(S)12_storage': {
        encoding: 'inplace',
        label: 'struct S',
        numberOfBytes: '32',
        members: [{ label: 'a', slot: '0', offset: 0, type: 't_uint256' }],
    },
};

function layout(vars, extraTypes = {}) {
    return {
        storage: vars.map(([label, slot, type, offset = 0]) => ({
            label,
            slot: String(slot),
            offset,
            type,
        })),
        types: { ...types, ...extraTypes },
    };
}

const base = layout([
    ['a', 0, 't_address'],
    ['m', 1, 't_mapping(t_address,t_uint256)'],
    ['s', 2, 't_struct(S)12_storage'],
]);

test('identical layout is compatible', () => {
    assert.deepStrictEqual(compareLayouts(base, base), []);
});

test('AST ids are ignored', () => {
    const after = layout(
        [
            ['a', 0, 't_address'],
            ['m', 1, 't_mapping(t_address,t_uint256)'],
            ['s', 2, 't_struct(S)99_storage'],
        ],
        { 't_struct(S)99_storage': types['t_struct(S)12_storage'] },
    );
    assert.deepStrictEqual(compareLayouts(base, after), []);
    assert.strictEqual(
        normalizeTypeId('t_struct(S)99_storage'),
        't_struct(S)_storage',
    );
});

test('appending is compatible, inserting is not', () => {
    const appended = layout([
        ['a', 0, 't_address'],
        ['m', 1, 't_mapping(t_address,t_uint256)'],
        ['s', 2, 't_struct(S)12_storage'],
        ['n', 3, 't_uint256'],
    ]);
    assert.deepStrictEqual(compareLayouts(base, appended), []);

    const inserted = layout([
        ['a', 0, 't_address'],
        ['n', 1, 't_uint256'],
        ['m', 2, 't_mapping(t_address,t_uint256)'],
        ['s', 3, 't_struct(S)12_storage'],
    ]);
    assert.ok(compareLayouts(base, inserted).length > 0);
});

test('a retyped variable fails', () => {
    const after = layout([
        ['a', 0, 't_uint256'],
        ['m', 1, 't_mapping(t_address,t_uint256)'],
        ['s', 2, 't_struct(S)12_storage'],
    ]);
    assert.match(compareLayouts(base, after).join(), /changed type/);
});

test('a changed struct member fails', () => {
    const after = layout(
        [
            ['a', 0, 't_address'],
            ['m', 1, 't_mapping(t_address,t_uint256)'],
            ['s', 2, 't_struct(S)13_storage'],
        ],
        {
            't_struct(S)13_storage': {
                encoding: 'inplace',
                label: 'struct S',
                numberOfBytes: '32',
                members: [
                    { label: 'a', slot: '0', offset: 0, type: 't_address' },
                ],
            },
        },
    );
    assert.match(compareLayouts(base, after).join(), /changed type/);
});

test('a removed variable fails', () => {
    const after = layout([
        ['a', 0, 't_address'],
        ['s', 2, 't_struct(S)12_storage'],
    ]);
    assert.match(compareLayouts(base, after).join(), /m \(slot 1/);
});

test('renames need the allow-list and the source annotation', () => {
    const renamed = layout([
        ['a', 0, 't_address'],
        ['__deprecatedM', 1, 't_mapping(t_address,t_uint256)'],
        ['s', 2, 't_struct(S)12_storage'],
    ]);
    assert.match(
        compareLayouts(base, renamed).join(),
        /without an allowed rename/,
    );
    assert.match(
        compareLayouts(
            base,
            renamed,
            { m: '__deprecatedM' },
            () => false,
        ).join(),
        /oz-renamed-from/,
    );
    assert.deepStrictEqual(
        compareLayouts(base, renamed, { m: '__deprecatedM' }, () => true),
        [],
    );
});

test('source annotation detection', () => {
    const src = `
    /// @dev Retired.
    /// @custom:oz-renamed-from _userActiveTrancheCount
    mapping(address user => uint256) private __deprecatedUserActiveTrancheCount;`;
    assert.ok(
        sourceHasRenameAnnotation(
            src,
            '__deprecatedUserActiveTrancheCount',
            '_userActiveTrancheCount',
        ),
    );
    assert.ok(
        !sourceHasRenameAnnotation(
            src,
            '__deprecatedUserActiveTrancheCount',
            '_other',
        ),
    );
    assert.ok(
        !sourceHasRenameAnnotation(
            'mapping(address => uint256) private x;',
            'x',
            '_userActiveTrancheCount',
        ),
    );
});

test('a struct that is a mapping value may append members; in place it may not', () => {
    const before = {
        't_struct(E)1_storage': {
            encoding: 'inplace',
            label: 'struct E',
            numberOfBytes: '64',
            members: [
                { label: 'x', slot: '0', offset: 0, type: 't_uint256' },
                { label: 'y', slot: '1', offset: 0, type: 't_address' },
            ],
        },
        't_mapping(t_uint256,t_struct(E)1_storage)': {
            encoding: 'mapping',
            key: 't_uint256',
            value: 't_struct(E)1_storage',
            label: 'mapping(uint256 => struct E)',
            numberOfBytes: '32',
        },
    };
    const grown = (members) => ({
        't_struct(E)2_storage': {
            encoding: 'inplace',
            label: 'struct E',
            numberOfBytes: String(32 * members.length),
            members,
        },
        't_mapping(t_uint256,t_struct(E)2_storage)': {
            encoding: 'mapping',
            key: 't_uint256',
            value: 't_struct(E)2_storage',
            label: 'mapping(uint256 => struct E)',
            numberOfBytes: '32',
        },
    });
    const x = { label: 'x', slot: '0', offset: 0, type: 't_uint256' };
    const y = { label: 'y', slot: '1', offset: 0, type: 't_address' };
    const z = { label: 'z', slot: '2', offset: 0, type: 't_uint256' };
    const b = layout(
        [['e', 0, 't_mapping(t_uint256,t_struct(E)1_storage)']],
        before,
    );

    // appended member: compatible
    const ok = layout(
        [['e', 0, 't_mapping(t_uint256,t_struct(E)2_storage)']],
        grown([x, y, z]),
    );
    assert.deepStrictEqual(compareLayouts(b, ok), []);
    // inserted member: not
    const ins = layout(
        [['e', 0, 't_mapping(t_uint256,t_struct(E)2_storage)']],
        grown([x, { ...z, slot: '1' }, { ...y, slot: '2' }]),
    );
    assert.match(compareLayouts(b, ins).join(), /changed type/);
    // retyped member: not
    const ret = layout(
        [['e', 0, 't_mapping(t_uint256,t_struct(E)2_storage)']],
        grown([x, { ...y, type: 't_uint256' }, z]),
    );
    assert.match(compareLayouts(b, ret).join(), /changed type/);
    // the same struct held in place: appending would shift the next variable, so it fails
    const inPlace = layout([['e', 0, 't_struct(E)1_storage']], before);
    const inPlaceGrown = layout(
        [['e', 0, 't_struct(E)2_storage']],
        grown([x, y, z]),
    );
    assert.match(compareLayouts(inPlace, inPlaceGrown).join(), /changed type/);
});

test('the struct relaxation stops at arrays, inline nesting and direct variables', () => {
    const member = (label, slot, type) => ({
        label,
        slot: String(slot),
        offset: 0,
        type,
    });
    const struct = (id, n) => ({
        [`t_struct(E)${id}_storage`]: {
            encoding: 'inplace',
            label: 'struct E',
            numberOfBytes: String(32 * n),
            members: [
                member('x', 0, 't_uint256'),
                member('y', 1, 't_uint256'),
                member('z', 2, 't_uint256'),
            ].slice(0, n),
        },
    });
    const mapping = (value) => ({
        [`t_mapping(t_uint256,${value})`]: {
            encoding: 'mapping',
            key: 't_uint256',
            value,
            label: 'mapping',
            numberOfBytes: '32',
        },
    });
    const dynArray = (id) => ({
        [`t_array(t_struct(E)${id}_storage)dyn_storage`]: {
            encoding: 'dynamic_array',
            base: `t_struct(E)${id}_storage`,
            label: 'struct E[]',
            numberOfBytes: '32',
        },
    });
    const fixedArray = (id, n) => ({
        [`t_array(t_struct(E)${id}_storage)2_storage`]: {
            encoding: 'inplace',
            base: `t_struct(E)${id}_storage`,
            label: 'struct E[2]',
            numberOfBytes: String(64 * n),
        },
    });
    const outer = (id, n) => ({
        [`t_struct(O)${id}_storage`]: {
            encoding: 'inplace',
            label: 'struct O',
            numberOfBytes: String(32 * (n + 1)),
            members: [
                member('e', 0, `t_struct(E)${id}_storage`),
                member('w', n, 't_uint256'),
            ],
        },
    });
    const pair = (typeOf, extra) => [
        layout([['v', 0, typeOf(1)]], extra(1, 2)),
        layout([['v', 0, typeOf(2)]], extra(2, 3)),
    ];
    const cases = {
        'mapping(k => E[])': pair(
            (id) =>
                `t_mapping(t_uint256,t_array(t_struct(E)${id}_storage)dyn_storage)`,
            (id, n) => ({
                ...struct(id, n),
                ...dynArray(id),
                ...mapping(`t_array(t_struct(E)${id}_storage)dyn_storage`),
            }),
        ),
        'E[] as a variable': pair(
            (id) => `t_array(t_struct(E)${id}_storage)dyn_storage`,
            (id, n) => ({ ...struct(id, n), ...dynArray(id) }),
        ),
        'mapping(k => E[2])': pair(
            (id) =>
                `t_mapping(t_uint256,t_array(t_struct(E)${id}_storage)2_storage)`,
            (id, n) => ({
                ...struct(id, n),
                ...fixedArray(id, n),
                ...mapping(`t_array(t_struct(E)${id}_storage)2_storage`),
            }),
        ),
        'mapping(k => O) with E inline in O': pair(
            (id) => `t_mapping(t_uint256,t_struct(O)${id}_storage)`,
            (id, n) => ({
                ...struct(id, n),
                ...outer(id, n),
                ...mapping(`t_struct(O)${id}_storage`),
            }),
        ),
        'E as a variable': pair(
            (id) => `t_struct(E)${id}_storage`,
            (id, n) => struct(id, n),
        ),
    };
    for (const [name, [before, after]] of Object.entries(cases))
        assert.match(
            compareLayouts(before, after).join(),
            /changed type/,
            name,
        );
    // and the accepted case, for contrast: E grown as a mapping value, also under a second mapping
    const [b2, a2] = pair(
        (id) =>
            `t_mapping(t_uint256,t_mapping(t_uint256,t_struct(E)${id}_storage))`,
        (id, n) => ({
            ...struct(id, n),
            ...mapping(`t_struct(E)${id}_storage`),
            ...mapping(`t_mapping(t_uint256,t_struct(E)${id}_storage)`),
        }),
    );
    assert.deepStrictEqual(compareLayouts(b2, a2), []);
});
