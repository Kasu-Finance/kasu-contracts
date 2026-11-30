// node --test scripts/storage/checkIdenticalLayout.test.js
'use strict';

const test = require('node:test');
const assert = require('node:assert');
const {
    identicalLayoutErrors,
    statelessErrors,
} = require('./checkIdenticalLayout');

const types = {
    t_address: { encoding: 'inplace', label: 'address', numberOfBytes: '20' },
    t_uint256: { encoding: 'inplace', label: 'uint256', numberOfBytes: '32' },
};
const v = (label, slot, type, offset = 0) => ({
    label,
    slot: String(slot),
    offset,
    type,
});
const layout = (...storage) => ({ storage, types });

test('identical layouts pass', () => {
    const a = layout(v('a', 0, 't_address'), v('b', 1, 't_uint256'));
    assert.deepStrictEqual(identicalLayoutErrors(a, a), []);
});

test('an appended variable fails (a temporary implementation adds nothing)', () => {
    const a = layout(v('a', 0, 't_address'), v('x', 1, 't_uint256'));
    const b = layout(v('a', 0, 't_address'));
    assert.match(identicalLayoutErrors(a, b).join(), /2 variables, expected 1/);
});

test('a moved, renamed or retyped variable fails', () => {
    const b = layout(v('a', 0, 't_address'), v('b', 1, 't_uint256'));
    assert.match(
        identicalLayoutErrors(
            layout(v('a', 0, 't_address'), v('b', 2, 't_uint256')),
            b,
        ).join(),
        /slot 2\+0 vs 1\+0/,
    );
    assert.match(
        identicalLayoutErrors(
            layout(v('a', 0, 't_address'), v('c', 1, 't_uint256')),
            b,
        ).join(),
        /#1: c vs b/,
    );
    assert.match(
        identicalLayoutErrors(
            layout(v('a', 0, 't_address'), v('b', 1, 't_address')),
            b,
        ).join(),
        /b: type differs/,
    );
});

test('stateless contracts declare nothing', () => {
    assert.deepStrictEqual(statelessErrors(layout()), []);
    assert.match(
        statelessErrors(layout(v('a', 0, 't_address'))).join(),
        /declares a at slot 0/,
    );
});
