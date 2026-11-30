#!/usr/bin/env node
/**
 * OpenZeppelin upgrade-safety check, offline: compares the storage layout of the contracts compiled here with every
 * layout of the same contract recorded in the network manifests (`.openzeppelin/base.json`, `unknown-50.json` = XDC
 * AUDD and XDC USDC), using `@openzeppelin/upgrades-core` with default options, i.e. no `unsafeSkipStorageCheck` and
 * no `unsafeAllowRenames`. A retired variable is accepted only through `@custom:oz-renamed-from`.
 *
 *   npx hardhat compile && node scripts/storage/validateUpgradeAgainstManifest.js
 *
 * Exits 1 on any incompatible layout. Reads `cache_hardhat/validations.json`, written by the hardhat-upgrades plugin
 * on compile.
 */
'use strict';

const fs = require('fs');
const path = require('path');
const core = require('@openzeppelin/upgrades-core');

const root = path.resolve(__dirname, '..', '..');

/** [manifest, contract name in the manifest layout, fully qualified name compiled here] */
const CHECKS = [
    ['base.json', 'UserManager', 'src/core/UserManager.sol:UserManager'],
    ['base.json', 'LendingPoolTranche', 'src/core/lendingPool/LendingPoolTranche.sol:LendingPoolTranche'],
    ['unknown-50.json', 'UserManager', 'src/core/UserManagerLite.sol:UserManagerLite'],
    ['unknown-50.json', 'LendingPoolTranche', 'src/core/lendingPool/LendingPoolTranche.sol:LendingPoolTranche'],
    ['base.json', 'SystemVariables', 'src/core/SystemVariables.sol:SystemVariables'],
    ['base.json', 'LendingPool', 'src/core/lendingPool/LendingPool.sol:LendingPool'],
    ['unknown-50.json', 'SystemVariables', 'src/core/SystemVariables.sol:SystemVariables'],
    ['unknown-50.json', 'LendingPool', 'src/core/lendingPool/LendingPool.sol:LendingPool'],
];

function main() {
    const validationsFile = path.join(root, 'cache_hardhat', 'validations.json');
    if (!fs.existsSync(validationsFile)) throw new Error('run `npx hardhat compile` first');
    const data = JSON.parse(fs.readFileSync(validationsFile, 'utf8'));

    let failed = false;
    for (const [manifestFile, layoutContract, fqn] of CHECKS) {
        const run = data.log.find((r) => r[fqn]);
        if (!run) throw new Error(`${fqn} not in the validations cache`);
        const updated = core.getStorageLayout(data, core.getContractVersion(run, fqn));

        const manifest = JSON.parse(fs.readFileSync(path.join(root, '.openzeppelin', manifestFile), 'utf8'));
        const entries = Object.values(manifest.impls).filter((e) => {
            const storage = e.layout.storage ?? [];
            return storage.some((s) => s.contract === layoutContract);
        });
        if (!entries.length) throw new Error(`${manifestFile}: no recorded layout for ${layoutContract}`);
        for (const entry of entries) {
            const report = core.getStorageUpgradeReport(entry.layout, updated, core.withValidationDefaults({}));
            const label = `${manifestFile} ${layoutContract} @ ${entry.address} -> ${fqn}`;
            if (report.ok) {
                console.log(`ok   ${label}`);
            } else {
                failed = true;
                console.error(`FAIL ${label}\n${report.explain()}`);
            }
        }
    }
    if (failed) process.exit(1);
}

main();
