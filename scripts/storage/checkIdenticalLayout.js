#!/usr/bin/env node
/**
 * Identity check of storage layouts for one-shot implementations that run on a live proxy for a single call.
 *
 *   node scripts/storage/checkIdenticalLayout.js
 *
 * A temporary implementation must read and write the proxy's storage exactly as the final one does, so its layout must
 * be IDENTICAL (same variables, same order, slots, offsets and types; nothing appended). A stateless helper must have
 * no storage at all. Fails (exit 1) otherwise. Pure helpers are tested by `checkIdenticalLayout.test.js`.
 */
'use strict';

const { execFileSync } = require('child_process');
const path = require('path');
const { describeType } = require('./checkStorageLayout');

/** [temporary, final]: the temporary layout must equal the final one. */
const IDENTICAL = [['FixedTermDepositShareReturn', 'FixedTermDeposit']];
/** Contracts that must declare no storage. */
const STATELESS = ['UpgradeBatchGuard'];

function identicalLayoutErrors(a, b) {
    const errors = [];
    if (a.storage.length !== b.storage.length)
        errors.push(
            `${a.storage.length} variables, expected ${b.storage.length}`,
        );
    const n = Math.min(a.storage.length, b.storage.length);
    for (let i = 0; i < n; ++i) {
        const x = a.storage[i];
        const y = b.storage[i];
        if (x.label !== y.label) errors.push(`#${i}: ${x.label} vs ${y.label}`);
        if (x.slot !== y.slot || x.offset !== y.offset)
            errors.push(
                `${x.label}: slot ${x.slot}+${x.offset} vs ${y.slot}+${y.offset}`,
            );
        if (describeType(x.type, a.types) !== describeType(y.type, b.types))
            errors.push(`${x.label}: type differs`);
    }
    return errors;
}

function statelessErrors(layout) {
    return layout.storage.map((v) => `declares ${v.label} at slot ${v.slot}`);
}

function inspect(contract) {
    return JSON.parse(
        execFileSync('forge', ['inspect', contract, 'storage-layout', '--json'], {
            cwd: path.resolve(__dirname, '..', '..'),
            env: {
                ...process.env,
                FOUNDRY_PROFILE: process.env.FOUNDRY_PROFILE ?? 'fuzz',
            },
            encoding: 'utf8',
            maxBuffer: 64 * 1024 * 1024,
        }),
    );
}

function main() {
    let failed = false;
    const report = (label, errors, okText) => {
        if (errors.length) {
            failed = true;
            console.error(`FAIL ${label}`);
            for (const e of errors) console.error(`  - ${e}`);
        } else console.log(`ok   ${label}: ${okText}`);
    };
    for (const [temp, final] of IDENTICAL) {
        const a = inspect(temp);
        report(
            `${temp} = ${final}`,
            identicalLayoutErrors(a, inspect(final)),
            `${a.storage.length} variables, identical`,
        );
    }
    for (const c of STATELESS)
        report(c, statelessErrors(inspect(c)), 'no storage');
    if (failed) process.exit(1);
}

module.exports = { identicalLayoutErrors, statelessErrors };

if (require.main === module) main();
