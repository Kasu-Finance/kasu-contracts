import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { AbiCoder, getAddress, keccak256, toUtf8Bytes } from 'ethers';
import { bookEntries, CONSTRUCTOR, CreatedKind, creationArgs, creationCodeOf, CreationReader, describeArgs } from '../../scripts/_utils/creationArgs';
import { rollbackTarget } from '../../scripts/deploy/kycRollback';

const ROOT = path.join(__dirname, '..', '..');
const a = (s: string) => getAddress('0x' + keccak256(toUtf8Bytes(s)).slice(26));
const [PROXY, IMPL, DEPLOYER, SAFE] = ['proxy', 'impl', 'deployer', 'safe'].map(a);
const CODE = '6080604052';
const encode = (kind: CreatedKind, values: string[]) => AbiCoder.defaultAbiCoder().encode([...CONSTRUCTOR[kind]], values);

/** A chain where `PROXY` was created at block 5000 by a transaction with this input. */
function chain(input: string, created = PROXY) {
    const windows: [number, number][] = [];
    const reader: CreationReader = {
        getBlockNumber: async () => 9000,
        getLogs: async (f) => {
            windows.push([f.fromBlock, f.toBlock]);
            return f.fromBlock <= 5000 && f.toBlock >= 5000 ? [{ transactionHash: '0xcreate' }, { transactionHash: '0xupgrade' }] : [];
        },
        getTransaction: async (h) => (h === '0xcreate' ? { data: input } : null),
        getTransactionReceipt: async (h) => (h === '0xcreate' ? { contractAddress: created } : null),
    };
    return { reader, windows };
}

describe('constructor arguments from the creation transaction', () => {
    it('proxy: takes the init data and the first owner, not today\'s', async () => {
        const init = '0x8129fc1c';
        const encoded = encode('TransparentUpgradeableProxy', [IMPL, DEPLOYER, init]);
        const { reader, windows } = chain(`0x${CODE}${encoded.slice(2)}`);
        const r = await creationArgs(reader, 'TransparentUpgradeableProxy', PROXY, 100, CODE);
        assert.equal(r.encoded, encoded.slice(2));
        assert.deepEqual(r.values, [IMPL, DEPLOYER, init]);
        assert.deepEqual(windows, [[101, 9000]]);
        assert.match(describeArgs('TransparentUpgradeableProxy', r).join('\n'), /init data: 0x8129fc1c, 4 bytes/);
    });
    it('beacon: implementation and first owner', async () => {
        const encoded = encode('UpgradeableBeacon', [IMPL, DEPLOYER]);
        const r = await creationArgs(chain(`0x${CODE}${encoded.slice(2)}`).reader, 'UpgradeableBeacon', PROXY, 100, `0x${CODE}`);
        assert.deepEqual(r.values, [IMPL, DEPLOYER]);
        assert.ok(!r.encoded.includes(SAFE.slice(2).toLowerCase()));
    });
    it('refuses a transaction that did not create the contract, other code, stray bytes, and no event', async () => {
        const encoded = encode('UpgradeableBeacon', [IMPL, DEPLOYER]).slice(2);
        const run = (c: { reader: CreationReader }, start = 100) => creationArgs(c.reader, 'UpgradeableBeacon', PROXY, start, CODE);
        await assert.rejects(run(chain(`0x${CODE}${encoded}`, SAFE)), /did not create it/);
        await assert.rejects(run(chain(`0x6001${encoded}`)), /not created with/);
        await assert.rejects(run(chain(`0x${CODE}${encoded}00`)), /unexpected constructor arguments/);
        await assert.rejects(run(chain(`0x${CODE}${encoded}`), 6000), /returned no event of/);
    });
    it('a node that leaves the creation event out: an error, never arguments to submit', async () => {
        const encoded = encode('UpgradeableBeacon', [IMPL, DEPLOYER]).slice(2);
        const { reader } = chain(`0x${CODE}${encoded}`);
        // the later upgrade is then the first event; its transaction created nothing, or (factory) something else
        for (const contractAddress of [null, SAFE]) {
            const gap: CreationReader = {
                ...reader,
                getLogs: async () => [{ transactionHash: '0xupgrade' }],
                getTransaction: async () => ({ data: `0x${CODE}${encoded}` }),
                getTransactionReceipt: async () => ({ contractAddress }),
            };
            await assert.rejects(creationArgs(gap, 'UpgradeableBeacon', PROXY, 100, CODE), /0xupgrade did not create it/);
        }
    });
    it('knows the creation code of both contracts, and picks them from the book by type', () => {
        const info = JSON.parse(fs.readFileSync(path.join(ROOT, 'node_modules/@openzeppelin/upgrades-core/artifacts/build-info-v5.json'), 'utf8'));
        for (const name of ['transparent/TransparentUpgradeableProxy.sol:TransparentUpgradeableProxy', 'beacon/UpgradeableBeacon.sol:UpgradeableBeacon'])
            assert.ok(creationCodeOf(info, `@openzeppelin/contracts/proxy/${name}`).length > 1000);
        const entry = (proxyType: string) => ({ address: PROXY, implementation: IMPL, proxyType });
        const book = { network: 'x', startBlock: 1, USDC: { address: SAFE }, A: entry('TransparentProxy'), B: entry('BeaconProxy') };
        assert.deepEqual(bookEntries(book, 'TransparentProxy').map((e) => e.name), ['A']);
        assert.deepEqual(bookEntries(book, 'BeaconProxy').map((e) => e.name), ['B']);
        assert.throws(() => bookEntries({ network: 'x' } as never, 'BeaconProxy'), /no BeaconProxy/);
    });
});

describe('rotateKycSigner: what the rollback batch restores', () => {
    const ZERO = '0x' + '0'.repeat(40);
    const [NEW, OLD, LEGACY] = ['new', 'old', 'legacy'].map(a);
    const at = (locked: boolean, current: string, override?: string) => rollbackTarget({ locked, current, target: NEW, override, legacySigner: LEGACY });

    it('a locked network that already uses the book signer (or none) gets no rollback', () => {
        assert.equal(at(true, NEW), undefined);
        assert.equal(at(true, ZERO), undefined);
        assert.equal(at(true, OLD)?.signer, OLD);
    });
    it('the other networks keep the old behaviour', () => {
        assert.equal(at(false, NEW)?.signer, LEGACY);
        assert.equal(at(false, ZERO)?.signer, LEGACY);
        assert.equal(at(false, OLD)?.signer, OLD);
        assert.equal(at(false, OLD, SAFE)?.signer, SAFE);
    });
    it('rotateKycSigner writes the rollback file only when there is a target', () => {
        const source = fs.readFileSync(path.join(ROOT, 'scripts/deploy/rotateKycSigner.ts'), 'utf8');
        assert.match(source, /locked: lockedChain !== undefined,/);
        assert.match(source, /const rollbackBatch = rollback && buildBatch\(/);
        assert.match(source, /if \(rollbackBatch\) fs\.writeFileSync\(rollbackPath/);
        assert.equal(source.match(/rollbackPath,/g)?.length, 1);
    });
});
