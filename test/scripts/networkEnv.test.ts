import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import * as dotenv from 'dotenv';
import { computeAddress, keccak256, toUtf8Bytes } from 'ethers';
import {
    hardhatNetworkAccounts,
    legacySignerKeys,
    loadNetworkEnvNonSigner,
    networkSignerKeys,
} from '../../scripts/_utils/networkEnv';
import { checkDeployerGuard } from '../../scripts/_utils/deployerGuard';

// Throwaway keys derived at run time (no key material in the source).
const k = (label: string) => keccak256(toUtf8Bytes(`throwaway-${label}`));
const DIR = fs.mkdtempSync(path.join(os.tmpdir(), 'kasu-env-'));
function write(network: string, lines: string[]) {
    fs.writeFileSync(path.join(DIR, `.${network}.env`), lines.join('\n') + '\n');
}

// The hardhat.config.ts accounts function before the fix: dotenv.config's `parsed` of the network's own file.
function legacyHardhatAccounts(network: string): string[] {
    const p = path.join(DIR, `.${network}.env`);
    if (!fs.existsSync(p)) return [];
    const parsed = dotenv.parse(fs.readFileSync(p));
    const out: string[] = [];
    if (parsed.DEPLOYER_KEY) out.push(parsed.DEPLOYER_KEY);
    if (parsed.ADMIN_KEY && parsed.ADMIN_KEY !== parsed.DEPLOYER_KEY) out.push(parsed.ADMIN_KEY);
    return out;
}

describe('network env: signer keys come only from the network file', () => {
    before(() => {
        fs.writeFileSync(path.join(DIR, '.env'), 'ETHERSCAN_API_KEY=x\n');
        // As on the owner's machine: .base.env carries only DEPLOYER_KEY.
        write('base', [`DEPLOYER_KEY=${k('base-deployer')}`, 'BASE_RPC_URL=https://base.example']);
        write('xdc', [`DEPLOYER_KEY=${k('base-deployer')}`, `ADMIN_KEY=${k('xdc-admin')}`]);
        write('xdc-usdc', [`DEPLOYER_KEY=${k('base-deployer')}`, `ADMIN_KEY=${k('xdc-admin')}`]);
        write('base-eurc', [`DEPLOYER_KEY=${k('eurc')}`]); // ADMIN_KEY line left out
    });
    after(() => fs.rmSync(DIR, { recursive: true, force: true }));

    it('hardhat accounts are unchanged for every network', () => {
        for (const n of ['base', 'xdc', 'xdc-usdc', 'base-eurc', 'plume']) {
            assert.deepEqual(hardhatNetworkAccounts(n, DIR), legacyHardhatAccounts(n), n);
        }
    });

    it('base, xdc and xdc-usdc resolve the same keys as before when their files carry their own keys', () => {
        for (const n of ['base', 'xdc', 'xdc-usdc']) {
            const before = legacySignerKeys(n, DIR);
            const now = networkSignerKeys(n, DIR);
            assert.equal(now.DEPLOYER_KEY, before.DEPLOYER_KEY, `${n} deployer`);
            if (n !== 'base') assert.equal(now.ADMIN_KEY, before.ADMIN_KEY, `${n} admin`);
        }
    });

    it('base-eurc no longer takes DEPLOYER_KEY from .base.env or ADMIN_KEY from .xdc.env', () => {
        const before = legacySignerKeys('base-eurc', DIR, {}, ['base', 'base-eurc', 'xdc', 'xdc-usdc', 'plume']);
        assert.equal(before.DEPLOYER_KEY, k('base-deployer')); // the leak the review reproduced
        assert.equal(before.ADMIN_KEY, k('xdc-admin'));
        const now = networkSignerKeys('base-eurc', DIR);
        assert.equal(now.DEPLOYER_KEY, k('eurc'));
        assert.equal(now.ADMIN_KEY, '');
    });

    it('base-usdt has no keys without its own file: nothing leaks from .base.env or .base-eurc.env', () => {
        assert.deepEqual(networkSignerKeys('base-usdt', DIR), { DEPLOYER_KEY: '', ADMIN_KEY: '', ALICE_KEY: '', BOB_KEY: '' });
        assert.deepEqual(hardhatNetworkAccounts('base-usdt', DIR), []);
    });

    it('a key in the shell environment is ignored', () => {
        const before = process.env.DEPLOYER_KEY;
        process.env.DEPLOYER_KEY = k('shell');
        try {
            assert.equal(networkSignerKeys('base-eurc', DIR).DEPLOYER_KEY, k('eurc'));
        } finally {
            if (before === undefined) delete process.env.DEPLOYER_KEY;
            else process.env.DEPLOYER_KEY = before;
        }
    });

    it('non-signer variables still load first-wins; signer keys never reach the environment', () => {
        const env: NodeJS.ProcessEnv = { BASE_RPC_URL: 'https://shell.example' };
        loadNetworkEnvNonSigner('base', DIR, env);
        assert.equal(env.BASE_RPC_URL, 'https://shell.example');
        assert.equal(env.DEPLOYER_KEY, undefined);
        const env2: NodeJS.ProcessEnv = {};
        loadNetworkEnvNonSigner('base', DIR, env2);
        assert.equal(env2.BASE_RPC_URL, 'https://base.example');
    });
});

describe('deployer guard', () => {
    const expected = computeAddress(k('eurc'));
    const other = computeAddress(k('base-deployer'));
    it('is a no-op without an expected deployer', () => {
        assert.deepEqual(checkDeployerGuard({ network: 'base', deployer: other, admin: other }), []);
    });
    it('passes and prints when deployer = admin = expected', () => {
        const lines = checkDeployerGuard({ network: 'base-eurc', expectedDeployer: expected, deployer: expected, admin: expected });
        assert.ok(lines.some((l) => l.includes(`deployer (signer 0): ${expected}`)));
        assert.ok(lines.some((l) => l.includes('OK')));
    });
    it('refuses another deployer, another admin, a missing admin, or a disagreeing env file', () => {
        const base = { network: 'base-eurc', expectedDeployer: expected };
        assert.throws(() => checkDeployerGuard({ ...base, deployer: other, admin: expected }), /deployer .* is not/);
        assert.throws(() => checkDeployerGuard({ ...base, deployer: expected, admin: other }), /admin .* is not/);
        assert.throws(() => checkDeployerGuard({ ...base, deployer: expected }), /ADMIN_KEY missing/);
        assert.throws(
            () => checkDeployerGuard({ ...base, deployer: expected, admin: expected, envExpectedDeployer: other }),
            /differs from chains.ts/,
        );
    });
});
