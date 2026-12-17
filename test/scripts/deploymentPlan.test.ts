import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { getCreateAddress } from 'ethers';
import {
    INITIALIZABLE_SLOT,
    assertNonce,
    assertPlannedAddress,
    deploymentSteps,
    evaluateInitVersions,
    parseInitializedVersion,
    planAddresses,
    planToMap,
    requiredInitializedProxies,
    resolveInitialEpochStart,
    secondsToNextEpochBoundary,
    assertClearOfEpochBoundary,
    assertNoAddressOverrides,
    resolveKsuInitialPrice,
} from '../../scripts/_utils/deploymentPlan';
import {
    NEVER_COMPILED_TEST_CONTRACTS,
    TEST_ONLY_CONTRACTS,
    assertTestMocksAllowed,
} from '../../scripts/_utils/testMockPolicy';

const DEPLOYER = '0x2e202f7A4D5F670D76921aA44B94940bAa87d8F9';
const ROOT = path.join(__dirname, '..', '..');

describe('deployment plan (scripts/_utils/deploymentPlan.ts)', () => {
    it('predicts the last transaction of every step from the deployer nonce', () => {
        const plan = planAddresses(DEPLOYER, 5, [{ name: 'A' }, { name: 'B' }, { name: 'C', txs: 3 }]);
        assert.deepEqual(
            plan.map((p) => p.startNonce),
            [5, 7, 9],
        );
        assert.equal(plan[0].address, getCreateAddress({ from: DEPLOYER, nonce: 6 }));
        assert.equal(plan[1].address, getCreateAddress({ from: DEPLOYER, nonce: 8 }));
        assert.equal(plan[2].address, getCreateAddress({ from: DEPLOYER, nonce: 11 }));
        assert.equal(planToMap(plan).B, plan[1].address);
    });

    it('rejects duplicate names and bad transaction counts', () => {
        assert.throws(() => planAddresses(DEPLOYER, 0, [{ name: 'A' }, { name: 'A' }]), /twice/);
        assert.throws(() => planAddresses(DEPLOYER, 0, [{ name: 'A', txs: 0 }]), /invalid tx count/);
    });

    it('fails closed when the nonce or an address differs from the plan', () => {
        assert.doesNotThrow(() => assertNonce('A', 3, 3));
        assert.throws(() => assertNonce('A', 3, 4), /plan broken/);
        const a = getCreateAddress({ from: DEPLOYER, nonce: 1 });
        const b = getCreateAddress({ from: DEPLOYER, nonce: 2 });
        assert.doesNotThrow(() => assertPlannedAddress('A', a, a.toLowerCase()));
        assert.throws(() => assertPlannedAddress('A', a, b), /predicted/);
    });

    it('orders the controller after the manager and the price before SystemVariables, in both modes', () => {
        for (const mode of ['full', 'lite'] as const) {
            const names = deploymentSteps({ mode, deployMockUsdc: true }).map((s) => s.name);
            assert.equal(new Set(names).size, names.length);
            assert.ok(names.indexOf('LendingPoolManager') < names.indexOf('KasuController'));
            assert.ok(names.indexOf('KsuPrice') < names.indexOf('SystemVariables'));
            assert.equal(names.includes('KSU'), mode === 'full');
            assert.equal(names.includes('KSULockBonus'), mode === 'full');
            assert.ok(names.includes('USDC'));
        }
        const noMock = deploymentSteps({ mode: 'lite', deployMockUsdc: false }).map((s) => s.name);
        assert.ok(!noMock.includes('USDC'));
    });

    it('every required-initialized proxy is part of the plan', () => {
        for (const mode of ['full', 'lite'] as const) {
            for (const deployMockUsdc of [true, false]) {
                const options = { mode, deployMockUsdc };
                const names = new Set(deploymentSteps(options).map((s) => s.name));
                for (const name of requiredInitializedProxies(options)) {
                    assert.ok(names.has(name), `${name} (${mode}) is not deployed by the plan`);
                }
            }
        }
    });
});

describe('initializer state checks', () => {
    it('reads the version from the low 64 bits of the Initializable slot', () => {
        assert.equal(INITIALIZABLE_SLOT.length, 66);
        assert.equal(parseInitializedVersion('0x' + '00'.repeat(32)), 0n);
        assert.equal(parseInitializedVersion('0x' + '00'.repeat(31) + '01'), 1n);
        assert.equal(parseInitializedVersion('0x' + '00'.repeat(23) + 'ff'.repeat(8)), (1n << 64n) - 1n);
        // the initializing flag lives in bit 64 and does not leak into the version
        assert.equal(parseInitializedVersion('0x' + '00'.repeat(22) + '01' + '00'.repeat(7) + '02'), 2n);
    });

    it('flags a proxy at version 0 and a proxy missing from the deployment', () => {
        const checks = evaluateInitVersions(['A', 'B', 'C'], { A: 1n, B: 0n });
        assert.deepEqual(
            checks.map((c) => c.passed),
            [true, false, false],
        );
        assert.match(checks[1].message, /NOT initialized/);
        assert.match(checks[2].message, /not in the deployment/);
    });
});

describe('KSU initial price', () => {
    it('is required off-chain-local, defaults locally, and is validated', () => {
        assert.throws(() => resolveKsuInitialPrice(undefined, false), /required/);
        assert.throws(() => resolveKsuInitialPrice('  ', false), /required/);
        assert.equal(resolveKsuInitialPrice(undefined, true), '0.1');
        assert.equal(resolveKsuInitialPrice('0.25', false), '0.25');
        assert.throws(() => resolveKsuInitialPrice('abc', true), /not a decimal/);
        assert.throws(() => resolveKsuInitialPrice('-1', true), /not a decimal/);
        assert.throws(() => resolveKsuInitialPrice('1.0000000000000000001', true), /not a decimal/);
    });
});

describe('initial epoch start', () => {
    const WEEK = 7 * 24 * 3600;
    const CANONICAL = 1717653600;
    it('defaults to four days before the chain time when no anchor is configured', () => {
        assert.deepEqual(resolveInitialEpochStart(undefined, 2_000_000_000), {
            timestamp: 2_000_000_000 - 4 * 24 * 3600,
            needsAnchorMigration: false,
        });
    });
    it('uses an anchor inside the last week as is', () => {
        const now = CANONICAL + 3 * 24 * 3600;
        assert.deepEqual(resolveInitialEpochStart(CANONICAL, now), { timestamp: CANONICAL, needsAnchorMigration: false });
        assert.deepEqual(resolveInitialEpochStart(CANONICAL, CANONICAL), { timestamp: CANONICAL, needsAnchorMigration: false });
    });
    it('starts an older anchor at its latest boundary, same start times, and asks for the migration', () => {
        // 2026-12-10 14:00 UTC (a Thursday after 06:00): boundary = that Thursday 06:00 UTC
        const now = 1796911200;
        const r = resolveInitialEpochStart(CANONICAL, now);
        assert.equal(r.needsAnchorMigration, true);
        assert.equal((r.timestamp - CANONICAL) % WEEK, 0, 'same start time as the canonical anchor');
        assert.ok(r.timestamp <= now && r.timestamp + WEEK > now, 'inside the window initialize accepts');
        assert.equal(new Date(r.timestamp * 1000).toISOString(), '2026-12-10T06:00:00.000Z');
    });
    it('is exact at a boundary and one second before it', () => {
        const boundary = CANONICAL + 100 * WEEK;
        assert.equal(resolveInitialEpochStart(CANONICAL, boundary).timestamp, boundary);
        assert.equal(resolveInitialEpochStart(CANONICAL, boundary - 1).timestamp, boundary - WEEK);
    });
    it('refuses an anchor in the future', () => {
        assert.throws(() => resolveInitialEpochStart(CANONICAL + 1, CANONICAL), /after the chain/);
    });
});

describe('test mocks are never deployed on a real chain', () => {
    it('refuses mocks outside localhost and hardhat', () => {
        for (const network of ['base', 'base-eurc', 'base-usdt', 'xdc', 'xdc-usdc', 'base-sepolia', 'plume', 'anything']) {
            assert.throws(
                () => assertTestMocksAllowed(network, { mockUsdc: true, systemVariablesTestable: false }),
                /Refusing to deploy/,
            );
            assert.throws(
                () => assertTestMocksAllowed(network, { mockUsdc: false, systemVariablesTestable: true }),
                /SystemVariablesTestable/,
            );
            assert.doesNotThrow(() =>
                assertTestMocksAllowed(network, { mockUsdc: false, systemVariablesTestable: false }),
            );
        }
        for (const network of ['localhost', 'hardhat']) {
            assert.doesNotThrow(() => assertTestMocksAllowed(network, { mockUsdc: true, systemVariablesTestable: true }));
        }
    });

    const sources = (dir: string): string[] =>
        fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) => {
            const full = path.join(dir, e.name);
            if (e.isDirectory()) return e.name === 'node_modules' ? [] : sources(full);
            return /\.(ts|js)$/.test(e.name) ? [full] : [];
        });

    it('hardhat compiles exactly the allowed test sources, never the open price mock', () => {
        const config = fs.readFileSync(path.join(ROOT, 'hardhat.config.ts'), 'utf8');
        const compiled = [...config.matchAll(/'test',\s*'shared',\s*'([A-Za-z]+\.sol)'/g)].map((m) => m[1]).sort();
        assert.deepEqual(compiled, ['DependenciesFix.sol', 'MockUSDC.sol', 'SystemVariablesTestable.sol']);
        for (const name of NEVER_COMPILED_TEST_CONTRACTS) {
            assert.ok(!config.includes(`'${name}.sol'`), `${name} must not be compiled for scripts`);
        }
    });

    it('only deploy_1.ts, behind the policy, can deploy a test-only contract', () => {
        const forbidden = [...TEST_ONLY_CONTRACTS, ...NEVER_COMPILED_TEST_CONTRACTS];
        for (const file of sources(path.join(ROOT, 'scripts'))) {
            const rel = path.relative(ROOT, file);
            const text = fs.readFileSync(file, 'utf8');
            const deploys =
                /(deployProxy|deployTransparentProxy|deployBeacon|getContractFactory|deployBeaconChecked)\(\s*['"]([A-Za-z]+)['"]/g;
            for (const m of text.matchAll(deploys)) {
                if (!forbidden.includes(m[2] as never)) continue;
                assert.equal(rel, 'scripts/deploy_1.ts', `${rel} deploys ${m[2]}`);
                assert.ok(!(NEVER_COMPILED_TEST_CONTRACTS as readonly string[]).includes(m[2]), `${rel} deploys ${m[2]}`);
            }
            if (rel === 'scripts/deploy_1.ts') {
                assert.match(text, /assertTestMocksAllowed\(/);
                assert.ok(text.indexOf('assertTestMocksAllowed(') < text.indexOf("'MockUSDC'"));
            }
            if (rel === 'scripts/_utils/testMockPolicy.ts') continue;
            for (const name of NEVER_COMPILED_TEST_CONTRACTS) {
                assert.ok(!text.includes(`${name}__factory`) && !text.includes(`'${name}'`), `${rel} references ${name}`);
            }
        }
    });

    it('no script deploys any contract that lives under test/', () => {
        const testContracts = new Set<string>();
        const walk = (dir: string) => {
            for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
                const full = path.join(dir, e.name);
                if (e.isDirectory()) walk(full);
                else if (e.name.endsWith('.sol')) {
                    for (const m of fs.readFileSync(full, 'utf8').matchAll(/^(?:abstract\s+)?contract\s+(\w+)/gm)) {
                        testContracts.add(m[1]);
                    }
                }
            }
        };
        walk(path.join(ROOT, 'test'));
        const srcContracts = new Set<string>();
        const walkSrc = (dir: string) => {
            for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
                const full = path.join(dir, e.name);
                if (e.isDirectory()) walkSrc(full);
                else if (e.name.endsWith('.sol')) {
                    for (const m of fs.readFileSync(full, 'utf8').matchAll(/^(?:abstract\s+)?contract\s+(\w+)/gm)) {
                        srcContracts.add(m[1]);
                    }
                }
            }
        };
        walkSrc(path.join(ROOT, 'src'));
        const allowedLocal = new Set<string>(TEST_ONLY_CONTRACTS);
        for (const file of sources(path.join(ROOT, 'scripts'))) {
            const text = fs.readFileSync(file, 'utf8');
            const re = /(?:deployProxy|deployTransparentProxy|deployBeacon|getContractFactory)\(\s*(?:\w+,\s*)?['"]([A-Za-z]+)['"]/g;
            for (const m of text.matchAll(re)) {
                const name = m[1];
                if (testContracts.has(name) && !srcContracts.has(name)) {
                    assert.ok(allowedLocal.has(name), `${file} deploys test contract ${name}`);
                }
            }
        }
    });
});

describe('epoch boundary and address-override guards', () => {
    const CANONICAL = 1717653600; // Thu 06:00 UTC
    const WEEK = 7 * 24 * 3600;
    const boundary = CANONICAL + 130 * WEEK;
    it('counts seconds to the next Thursday 06:00 UTC', () => {
        assert.equal(secondsToNextEpochBoundary(CANONICAL, boundary - 60), 60);
        assert.equal(secondsToNextEpochBoundary(CANONICAL, boundary), WEEK);
    });
    it('refuses within 30 minutes before the boundary, allows outside it', () => {
        assert.throws(() => assertClearOfEpochBoundary(CANONICAL, boundary - 30 * 60, 'deploy_1'), /refusing within 30 min/);
        assert.throws(() => assertClearOfEpochBoundary(CANONICAL, boundary - 1, 'deploy_1'), /refusing/);
        assert.doesNotThrow(() => assertClearOfEpochBoundary(CANONICAL, boundary - 31 * 60, 'deploy_1'));
        assert.doesNotThrow(() => assertClearOfEpochBoundary(CANONICAL, boundary, 'deploy_1'));
        assert.doesNotThrow(() => assertClearOfEpochBoundary(CANONICAL, boundary + 60, 'deploy_1'));
    });
    it('refuses USDC_ADDRESS, NEXERA_ID_SIGNER or WRAPPED_NATIVE_ADDRESS overrides', () => {
        assert.doesNotThrow(() => assertNoAddressOverrides('base-eurc', {}));
        assert.doesNotThrow(() => assertNoAddressOverrides('base-eurc', { USDC_ADDRESS: '' }));
        for (const network of ['base-eurc', 'base-usdt']) {
            for (const v of ['USDC_ADDRESS', 'NEXERA_ID_SIGNER', 'WRAPPED_NATIVE_ADDRESS']) {
                assert.throws(() => assertNoAddressOverrides(network, { [v]: '0x1' }), new RegExp(`${network}: ${v}`));
            }
        }
    });
});
