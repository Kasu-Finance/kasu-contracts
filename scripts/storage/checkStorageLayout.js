#!/usr/bin/env node
/**
 * Upgrade-safety check of the storage layout of upgradeable contracts against a committed baseline.
 *
 *   node scripts/storage/checkStorageLayout.js [baselineDir]      (default: test/storage-layout/18bc1c4)
 *
 * The baseline directory holds one `forge inspect <Contract> storage-layout --json` output per contract, taken at the
 * deployed (or reference) commit; the file name is the contract name. For every baseline contract the script runs
 * `forge inspect` on the working tree and fails (exit 1) unless the new layout is an append-only extension:
 *   - every baseline variable is still at the same slot and offset, with the same type (compared structurally,
 *     ignoring compiler AST ids) and size;
 *   - a variable may only change its label if `renames.json` in the baseline directory allows that exact rename and
 *     the new declaration carries `@custom:oz-renamed-from <old label>` in the source;
 *   - every new variable sits after the last baseline slot;
 *   - the one type change allowed: a struct that is a mapping value may gain members after its last one (each value
 *     has its own hashed slot range, so nothing follows it); its existing members keep label, slot, offset and type.
 * Pure helpers are exported for unit tests (`scripts/storage/checkStorageLayout.test.js`).
 */
'use strict';

const { execFileSync } = require('child_process');
const fs = require('fs');
const path = require('path');

/** Removes compiler AST ids (`t_struct(Foo)1234_storage` -> `t_struct(Foo)_storage`). */
function normalizeTypeId(typeId) {
    return typeId.replace(/\)(\d+)/g, ')');
}

/** A structural description of a type, independent of AST ids. */
function describeType(typeId, types, seen = new Set()) {
    const t = types[typeId];
    if (!t) return normalizeTypeId(typeId);
    const base = `${normalizeTypeId(typeId)}|${t.encoding}|${t.numberOfBytes}`;
    if (seen.has(typeId)) return base;
    const next = new Set(seen).add(typeId);
    const parts = [base];
    if (t.key) parts.push(`key:${describeType(t.key, types, next)}`);
    if (t.value) parts.push(`value:${describeType(t.value, types, next)}`);
    if (t.base) parts.push(`base:${describeType(t.base, types, next)}`);
    if (t.members) {
        parts.push(
            'members:[' +
                t.members
                    .map(
                        (m) =>
                            `${m.label}@${m.slot}+${m.offset}:${describeType(
                                m.type,
                                types,
                                next,
                            )}`,
                    )
                    .join(',') +
                ']',
        );
    }
    return parts.join(';');
}

/**
 * True if `afterId` keeps every byte of `beforeId` where it was. Equal descriptions always are; besides that, a mapping
 * may change only its value type, and a struct stored as a mapping value may append members (nothing is laid out
 * after it). A struct held in place (a variable, an array element or a struct member) must stay identical.
 */
function compatibleType(
    beforeId,
    afterId,
    beforeTypes,
    afterTypes,
    asMappingValue = false,
) {
    if (
        describeType(beforeId, beforeTypes) ===
        describeType(afterId, afterTypes)
    )
        return true;
    const b = beforeTypes[beforeId];
    const a = afterTypes[afterId];
    if (!b || !a || b.encoding !== a.encoding) return false;
    if (b.encoding === 'mapping') {
        return (
            describeType(b.key, beforeTypes) ===
                describeType(a.key, afterTypes) &&
            compatibleType(b.value, a.value, beforeTypes, afterTypes, true)
        );
    }
    if (!asMappingValue || !b.members || !a.members) return false;
    if (normalizeTypeId(beforeId) !== normalizeTypeId(afterId)) return false;
    if (a.members.length < b.members.length) return false;
    let lastSlot = -1n;
    for (let i = 0; i < b.members.length; ++i) {
        const mb = b.members[i];
        const ma = a.members[i];
        if (
            mb.label !== ma.label ||
            mb.slot !== ma.slot ||
            mb.offset !== ma.offset
        )
            return false;
        if (!compatibleType(mb.type, ma.type, beforeTypes, afterTypes, false))
            return false;
        const size = BigInt(beforeTypes[mb.type]?.numberOfBytes ?? 32);
        const end = BigInt(mb.slot) + (size + 31n) / 32n - 1n;
        if (end > lastSlot) lastSlot = end;
    }
    return a.members
        .slice(b.members.length)
        .every((m) => BigInt(m.slot) > lastSlot);
}

/**
 * Compares two `forge inspect storage-layout --json` outputs.
 * @param {object} before baseline layout
 * @param {object} after new layout
 * @param {Record<string,string>} allowedRenames old label -> new label
 * @param {(newLabel: string, oldLabel: string) => boolean} hasRenameAnnotation source check for a rename
 * @returns {string[]} the errors (empty when compatible)
 */
function compareLayouts(
    before,
    after,
    allowedRenames = {},
    hasRenameAnnotation = () => false,
) {
    const errors = [];
    const key = (v) => `${v.slot}:${v.offset}`;
    const afterBySlot = new Map(after.storage.map((v) => [key(v), v]));
    let lastBaselineSlot = -1n;

    for (const v of before.storage) {
        const slot = BigInt(v.slot);
        const size = BigInt(before.types[v.type].numberOfBytes);
        const end = slot + (size + 31n) / 32n - 1n;
        if (end > lastBaselineSlot) lastBaselineSlot = end;

        const w = afterBySlot.get(key(v));
        if (!w) {
            errors.push(
                `${v.label} (slot ${v.slot}, offset ${v.offset}) is gone or moved`,
            );
            continue;
        }
        if (w.label !== v.label) {
            if (allowedRenames[v.label] !== w.label) {
                errors.push(
                    `${v.label} at slot ${v.slot} was renamed to ${w.label} without an allowed rename`,
                );
            } else if (!hasRenameAnnotation(w.label, v.label)) {
                errors.push(
                    `${w.label} lacks "@custom:oz-renamed-from ${v.label}"`,
                );
            }
        }
        const tb = describeType(v.type, before.types);
        const ta = describeType(w.type, after.types);
        if (!compatibleType(v.type, w.type, before.types, after.types))
            errors.push(
                `${v.label} at slot ${v.slot} changed type: ${tb} -> ${ta}`,
            );
    }

    const baselineKeys = new Set(before.storage.map(key));
    for (const w of after.storage) {
        if (baselineKeys.has(key(w))) continue;
        if (BigInt(w.slot) <= lastBaselineSlot) {
            errors.push(
                `new variable ${w.label} at slot ${w.slot} is not appended after slot ${lastBaselineSlot}`,
            );
        }
    }
    return errors;
}

/** True if the source declares `newLabel` right after a `@custom:oz-renamed-from oldLabel` NatSpec line. */
function sourceHasRenameAnnotation(source, newLabel, oldLabel) {
    const re = new RegExp(
        `@custom:oz-renamed-from\\s+${oldLabel}\\b[^;]*?\\b${newLabel}\\s*;`,
        's',
    );
    return re.test(source);
}

function main() {
    const root = path.resolve(__dirname, '..', '..');
    const baselineDir = path.resolve(
        root,
        process.argv[2] ?? 'test/storage-layout/18bc1c4',
    );
    const renamesFile = path.join(baselineDir, 'renames.json');
    const renames = fs.existsSync(renamesFile)
        ? JSON.parse(fs.readFileSync(renamesFile, 'utf8'))
        : {};

    let failed = false;
    for (const file of fs
        .readdirSync(baselineDir)
        .filter((f) => f.endsWith('.json') && f !== 'renames.json')) {
        const contract = file.replace(/\.json$/, '');
        const before = JSON.parse(
            fs.readFileSync(path.join(baselineDir, file), 'utf8'),
        );
        const after = JSON.parse(
            execFileSync(
                'forge',
                ['inspect', contract, 'storage-layout', '--json'],
                {
                    cwd: root,
                    env: {
                        ...process.env,
                        FOUNDRY_PROFILE: process.env.FOUNDRY_PROFILE ?? 'fuzz',
                    },
                    encoding: 'utf8',
                    maxBuffer: 64 * 1024 * 1024,
                },
            ),
        );
        const rename = renames[contract] ?? {};
        const sources = (rename.sources ?? [])
            .map((s) => fs.readFileSync(path.join(root, s), 'utf8'))
            .join('\n');
        const errors = compareLayouts(
            before,
            after,
            rename.labels ?? {},
            (n, o) => sourceHasRenameAnnotation(sources, n, o),
        );
        if (errors.length) {
            failed = true;
            console.error(`FAIL ${contract}`);
            for (const e of errors) console.error(`  - ${e}`);
        } else {
            const added = after.storage.length - before.storage.length;
            console.log(
                `ok   ${contract}: ${before.storage.length} baseline variables kept, ${added} appended`,
            );
        }
    }
    if (failed) process.exit(1);
}

module.exports = {
    normalizeTypeId,
    describeType,
    compatibleType,
    compareLayouts,
    sourceHasRenameAnnotation,
};

if (require.main === module) main();
