import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { AbiCoder, getCreateAddress, Interface, keccak256 } from 'ethers';
import {
    checkPriceFixSteps,
    DEFAULT_ADMIN_ROLE,
    netRoleHolders,
    PINNED_KSU_PRICE,
    PriceFixInputs,
    priceFixBatchJson,
    priceFixSteps,
    renderPriceFixSummary,
    postFixSnapshotCheck,
    snapshotChecks,
    validatePriceFixInputs,
} from '../../scripts/rollout/priceFixLib';
import {
    buildProbes,
    checkDeployedCoverage,
    CONTRACTS,
    encodeCall,
    gasRefusal,
    implementationContract,
    mainBatchSnapshotError,
    KSU_PRICE_MAX,
    KSU_PRICE_MIN,
    PRE_UPGRADED,
    requiredImplementations,
    ROLE_KSU_PRICE_SETTER,
    UNCHANGED_DEPLOYED,
    upgradeTargets,
} from '../../scripts/rollout/upgradeBatchLib';
import { artifactCodeHashes } from '../../scripts/rollout/bytecodeBaseline';

// Run: npm run test:scripts (compiles first: the ABI checks read the hardhat artifacts)
const ROOT = path.resolve(__dirname, '..', '..');
const D = '0x2e202f7A4D5F670D76921aA44B94940bAa87d8F9';
const addr = (n: number) => getCreateAddress({ from: D, nonce: n });

function abiOf(name: string): any[] {
    if (name === 'ProxyAdmin')
        return JSON.parse(
            fs.readFileSync(
                path.join(
                    ROOT,
                    'node_modules/@openzeppelin/contracts/build/contracts/ProxyAdmin.json',
                ),
                'utf8',
            ),
        ).abi;
    const [source, contract] = name.split(':');
    return JSON.parse(
        fs.readFileSync(
            path.join(ROOT, 'artifacts', source, `${contract}.json`),
            'utf8',
        ),
    ).abi;
}

function fixture(o: Partial<PriceFixInputs> = {}): PriceFixInputs {
    return {
        network: 'base',
        chainId: 8453n,
        block: 1000,
        safe: addr(1),
        controller: addr(2),
        ksuPrice: addr(3),
        proxyAdmin: addr(4),
        liveImplementation: addr(5),
        implementation: addr(6),
        livePrice: 2n * 10n ** 18n,
        systemVariables: addr(7),
        ...o,
    };
}

describe('price fix: the batch', () => {
    it('is two calls: upgradeAndCall(KsuPrice, impl, initializePrice(2e18)), then updateKsuEpochTokenPrice(); no role grant', () => {
        const i = fixture();
        const steps = priceFixSteps(i);
        assert.deepEqual(
            steps.map((s) => s.id),
            ['upgrade:KsuPrice', 'snapshot:SystemVariables'],
        );
        assert.deepEqual(checkPriceFixSteps(steps, i), []);
        const json = priceFixBatchJson(i, steps, 1);
        assert.equal(json.chainId, '8453');
        assert.equal(json.meta.createdFromSafeAddress, i.safe);
        assert.equal(json.transactions.length, 2);
        const [up, snap] = json.transactions;
        assert.equal(up.value, '0');
        assert.equal(up.to, i.proxyAdmin);
        const call = new Interface(abiOf('ProxyAdmin')).decodeFunctionData(
            'upgradeAndCall',
            up.data,
        );
        assert.deepEqual([call[0], call[1]], [i.ksuPrice, i.implementation]);
        const manual = new Interface(abiOf(CONTRACTS.KsuPriceManual));
        assert.equal(
            manual.decodeFunctionData('initializePrice', call[2])[0],
            PINNED_KSU_PRICE,
        );
        assert.equal(PINNED_KSU_PRICE, 2n * 10n ** 18n);
        assert.equal(snap.value, '0');
        assert.equal(snap.to, i.systemVariables);
        const sv = new Interface(abiOf(CONTRACTS.SystemVariables));
        assert.equal(
            snap.data,
            sv.encodeFunctionData('updateKsuEpochTokenPrice', []),
        );
        // no grantRole anywhere in the batch
        assert.ok(
            json.transactions.every((t) => !t.data.startsWith('0x2f2ff15d')),
        );
    });

    it('the content is enforced: two steps in order, through the ProxyAdmin, the pinned price, the snapshot call', () => {
        const i = fixture();
        const [step, snap] = priceFixSteps(i);
        assert.match(
            checkPriceFixSteps(
                [step, snap, { ...step, id: 'grantPriceSetter' }],
                i,
            ).join(),
            /exactly \[upgrade:KsuPrice, snapshot:SystemVariables\]/,
        );
        assert.match(
            checkPriceFixSteps([step], i).join(),
            /exactly \[upgrade:KsuPrice, snapshot:SystemVariables\]/,
        );
        assert.match(
            checkPriceFixSteps([snap, step], i).join(),
            /after the upgrade/,
        );
        assert.match(
            checkPriceFixSteps([{ ...step, to: addr(99) }, snap], i).join(),
            /through the KsuPrice ProxyAdmin/,
        );
        assert.match(
            checkPriceFixSteps([step, { ...snap, to: addr(99) }], i).join(),
            /SystemVariables.updateKsuEpochTokenPrice\(\)/,
        );
        assert.match(
            checkPriceFixSteps(
                [
                    {
                        ...step,
                        args: [
                            step.args[0],
                            step.args[1],
                            encodeCall('initializePrice', [3n * 10n ** 18n]),
                        ],
                    },
                    snap,
                ],
                i,
            ).join(),
            /initializePrice\(PINNED_KSU_PRICE\)/,
        );
    });

    it('the epoch snapshot gate (D-1): not taken or pinned builds; a wrong one refuses unless this exact epoch is acknowledged', () => {
        const base = {
            currentEpoch: 128n,
            priceUpdateEpoch: 128n,
            ksuEpochTokenPrice: PINNED_KSU_PRICE,
            nextEpochStart: 1_700_000_000n,
        };
        // taken at the pinned price: builds, call 2 is a no-op
        let r = snapshotChecks(base);
        assert.deepEqual(r.errors, []);
        assert.match(r.facts.join(), /call 2 changes nothing/);
        // not taken yet: builds, call 2 takes it
        r = snapshotChecks({
            ...base,
            priceUpdateEpoch: 127n,
            ksuEpochTokenPrice: 10n ** 24n,
        });
        assert.deepEqual(r.errors, []);
        assert.match(r.facts.join(), /not taken yet .*call 2 takes it/);
        // taken at another price: refused, with the remedy
        const wrong = { ...base, ksuEpochTokenPrice: 10n ** 24n };
        r = snapshotChecks(wrong);
        assert.equal(r.errors.length, 1);
        assert.match(r.errors[0], /already taken at 1000000000000000000000000/);
        assert.match(
            r.errors[0],
            /Wait for the next epoch boundary \(2023-11-14T22:13:20.000Z\)/,
        );
        assert.match(r.errors[0], /PRICE_FIX_ACCEPT_SNAPSHOT_EPOCH=128/);
        // an acknowledgement for another epoch does not count
        assert.equal(snapshotChecks(wrong, 127n).errors.length, 1);
        assert.equal(snapshotChecks(wrong, 129n).errors.length, 1);
        // acknowledged for exactly this epoch: builds, and the summary says what it means
        r = snapshotChecks(wrong, 128n);
        assert.deepEqual(r.errors, []);
        assert.match(r.facts.join(), /ACKNOWLEDGED.*upgrade batch cannot run/);
        // a clock that is off refuses
        assert.match(
            snapshotChecks({ ...base, priceUpdateEpoch: 129n }).errors.join(),
            /after the current epoch/,
        );
    });

    it('the acknowledgement is reported for exactly the acknowledged epoch, and only when it was needed', () => {
        const wrong = {
            currentEpoch: 128n,
            priceUpdateEpoch: 128n,
            ksuEpochTokenPrice: 10n ** 24n,
            nextEpochStart: 1_700_000_000n,
        };
        assert.equal(snapshotChecks(wrong, 128n).acceptedSnapshotEpoch, 128n);
        assert.equal(snapshotChecks(wrong).acceptedSnapshotEpoch, undefined);
        assert.equal(
            snapshotChecks(wrong, 127n).acceptedSnapshotEpoch,
            undefined,
        );
        // a clean snapshot needs no acknowledgement, so none is recorded even if one was passed
        assert.equal(
            snapshotChecks(
                { ...wrong, ksuEpochTokenPrice: PINNED_KSU_PRICE },
                128n,
            ).acceptedSnapshotEpoch,
            undefined,
        );
    });

    it('the check after execution: pinned snapshot, or the acknowledged one of exactly this epoch; the proxy price always 2e18', () => {
        const ok = {
            currentEpoch: 128n,
            priceUpdateEpoch: 128n,
            ksuEpochTokenPrice: PINNED_KSU_PRICE,
            proxyPrice: PINNED_KSU_PRICE,
        };
        assert.equal(postFixSnapshotCheck(ok).error, undefined);
        assert.match(postFixSnapshotCheck(ok).note, /the pinned price/);
        const wrong = { ...ok, ksuEpochTokenPrice: 10n ** 24n };
        assert.match(
            postFixSnapshotCheck(wrong).error ?? '',
            /expected 2000000000000000000/,
        );
        assert.match(
            postFixSnapshotCheck({ ...wrong, acceptedSnapshotEpoch: 127n })
                .error ?? '',
            /acknowledged epoch 127, not this one/,
        );
        const acked = postFixSnapshotCheck({
            ...wrong,
            acceptedSnapshotEpoch: 128n,
        });
        assert.equal(acked.error, undefined);
        assert.match(
            acked.note,
            /acknowledged at build time.*must wait for the next epoch boundary/,
        );
        // the acknowledgement never excuses the proxy price or a missing snapshot
        assert.match(
            postFixSnapshotCheck({
                ...wrong,
                acceptedSnapshotEpoch: 128n,
                proxyPrice: 10n ** 24n,
            }).error ?? '',
            /price contract answers/,
        );
        assert.match(
            postFixSnapshotCheck({
                ...ok,
                priceUpdateEpoch: 127n,
                acceptedSnapshotEpoch: 128n,
            }).error ?? '',
            /has no snapshot/,
        );
    });

    it('the upgrade batch side of D-1: a snapshot taken this epoch at another price refuses the build', () => {
        const s = {
            currentEpoch: 130n,
            priceUpdateEpoch: 130n,
            ksuEpochTokenPrice: PINNED_KSU_PRICE,
            nextEpochStart: 1_700_000_000n,
            price: PINNED_KSU_PRICE,
        };
        assert.equal(mainBatchSnapshotError(s), undefined);
        assert.equal(
            mainBatchSnapshotError({
                ...s,
                priceUpdateEpoch: 129n,
                ksuEpochTokenPrice: 1n,
            }),
            undefined,
        );
        assert.match(
            mainBatchSnapshotError({ ...s, ksuEpochTokenPrice: 1n }) ?? '',
            /snapshot of epoch 130 is 1, not the price 2000000000000000000.*Wait for the next epoch boundary/,
        );
    });

    it('the rehearsal gas threshold (L-G5): 80% of min(cap, block limit), on the larger of used and estimate', () => {
        const cap = 16_777_216n;
        let g = gasRefusal({
            used: 1n,
            estimate: 1n,
            cap,
            blockLimit: 30_000_000n,
        });
        assert.equal(g.limit, cap);
        assert.equal(g.threshold, (cap * 80n) / 100n);
        assert.equal(g.error, undefined);
        g = gasRefusal({
            used: g.threshold,
            estimate: 1n,
            cap,
            blockLimit: 30_000_000n,
        });
        assert.equal(g.error, undefined);
        g = gasRefusal({
            used: 1n,
            estimate: (cap * 80n) / 100n + 1n,
            cap,
            blockLimit: 30_000_000n,
        });
        assert.match(g.error ?? '', /above 80% of the limit 16777216/);
        // a block limit below the cap binds
        g = gasRefusal({
            used: 9_000_000n,
            estimate: 1n,
            cap,
            blockLimit: 10_000_000n,
        });
        assert.equal(g.limit, 10_000_000n);
        assert.match(g.error ?? '', /threshold 8000000/);
    });

    it('the pinned price: the batch writes the constant, and a different live price refuses the build', () => {
        assert.deepEqual(validatePriceFixInputs(fixture()), []);
        for (const livePrice of [
            KSU_PRICE_MIN,
            KSU_PRICE_MAX,
            PINNED_KSU_PRICE + 1n,
            PINNED_KSU_PRICE - 1n,
            0n,
        ])
            assert.match(
                validatePriceFixInputs(fixture({ livePrice })).join('\n'),
                /not the pinned price 2000000000000000000: refusing to build/,
            );
        // the step never depends on the live read
        const a = priceFixSteps(fixture({ livePrice: KSU_PRICE_MAX }));
        assert.deepEqual(a, priceFixSteps(fixture()));
        assert.ok(
            PINNED_KSU_PRICE >= KSU_PRICE_MIN &&
                PINNED_KSU_PRICE <= KSU_PRICE_MAX,
        );
    });

    it('validation: Base only, addresses, distinct roles', () => {
        const cases: [Partial<PriceFixInputs>, RegExp][] = [
            [{ network: 'xdc' }, /Base-only/],
            [{ chainId: 50n }, /not Base/],
            [{ implementation: addr(5) }, /already the live one/],
            [{ implementation: addr(1) }, /share one address/],
            [{ systemVariables: addr(3) }, /share one address/],
            [
                { proxyAdmin: '0x0000000000000000000000000000000000000000' },
                /proxyAdmin is not an address/,
            ],
        ];
        for (const [o, re] of cases)
            assert.match(validatePriceFixInputs(fixture(o)).join('\n'), re);
    });

    it('setter holders from the role logs: the last event per account decides, in block and log order', () => {
        const ev = (
            kind: 'grant' | 'revoke',
            n: number,
            block: number,
            logIndex = 0,
        ) => ({ kind, account: addr(n), block, logIndex });
        assert.deepEqual(netRoleHolders([]), []);
        assert.deepEqual(netRoleHolders([ev('grant', 1, 10)]), [addr(1)]);
        assert.deepEqual(
            netRoleHolders([ev('grant', 1, 10), ev('revoke', 1, 11)]),
            [],
        );
        // out of order on input; grant after revoke in the same block by log index
        assert.deepEqual(
            netRoleHolders([
                ev('grant', 1, 12, 5),
                ev('revoke', 1, 12, 2),
                ev('grant', 1, 10),
                ev('grant', 2, 10),
                ev('revoke', 2, 20),
            ]),
            [addr(1)],
        );
        // addresses compared case-insensitively
        assert.deepEqual(
            netRoleHolders([
                {
                    kind: 'grant',
                    account: addr(3).toLowerCase(),
                    block: 1,
                    logIndex: 0,
                },
                { kind: 'revoke', account: addr(3), block: 2, logIndex: 0 },
            ]),
            [],
        );
    });

    it('summary: the pinned price, the MultiSend, no setter, and the snapshot check after execution', () => {
        const i = fixture();
        const s = renderPriceFixSummary(
            i,
            priceFixSteps(i),
            {
                safeVersion: '1.3.0',
                nonce: 9n,
                multiSendCallOnly: addr(40),
                operation: 1,
                payloadHash: '0x' + '11'.repeat(32),
                safeTxHash: '0x' + '22'.repeat(32),
            },
            ['fact one'],
        );
        assert.match(s, /initializePrice\(2000000000000000000\)/);
        assert.match(s, /updateKsuEpochTokenPrice\(\)/);
        assert.match(s, /Price written: +2000000000000000000/);
        assert.match(s, /two calls in one MultiSend/);
        assert.match(s, /DELEGATECALL, operation 1/);
        assert.match(s, new RegExp(`MultiSendCallOnly|${addr(40)}`));
        assert.match(s, /nobody holds ROLE_KSU_PRICE_SETTER/);
        assert.match(s, new RegExp(`SystemVariables ${addr(7)}`));
        assert.match(s, /priceUpdateEpoch\(\) = currentEpochNumber\(\)/);
        assert.match(s, /safeTxHash +0x2222/);
        assert.match(s, /MultiSend payload +keccak256 0x1111/);
        assert.match(s, /nonce 9/);
        assert.match(s, /fact one/);
    });

    it('the role constants match the Solidity sources', () => {
        assert.equal(
            ROLE_KSU_PRICE_SETTER,
            keccak256(Buffer.from('ROLE_KSU_PRICE_SETTER')),
        );
        const roles = fs.readFileSync(
            path.join(ROOT, 'src/shared/access/Roles.sol'),
            'utf8',
        );
        assert.match(roles, /ROLE_KASU_ADMIN = 0x00;/);
        assert.match(
            roles,
            /ROLE_KSU_PRICE_SETTER = keccak256\("ROLE_KSU_PRICE_SETTER"\);/,
        );
        assert.equal(DEFAULT_ADMIN_ROLE, '0x' + '0'.repeat(64));
        assert.ok(
            new Interface(abiOf(CONTRACTS.KsuPriceManual)).getFunction(
                'resetKsuTokenPrice(uint256)',
            ),
        );
    });
});

describe('price fix: the upgrade batch after it', () => {
    it('KsuPrice is pre-upgraded on Base: not a target, not deployed again, still checked as KsuPriceManual v1', () => {
        assert.ok(!upgradeTargets('full').some((t) => t.key === 'KsuPrice'));
        assert.ok(!requiredImplementations('full').includes('KsuPrice'));
        assert.deepEqual(
            PRE_UPGRADED.full.map((p) => [p.key, p.contract, p.version]),
            [['KsuPrice', CONTRACTS.KsuPriceManual, 1]],
        );
        assert.deepEqual(PRE_UPGRADED.lite, []);
        assert.equal(
            implementationContract('full', 'KsuPrice'),
            CONTRACTS.KsuPriceManual,
        );
    });

    it('a pre-upgraded contract must have changed, and must be neither a target nor on the unchanged list', () => {
        const baseline = JSON.parse(
            fs.readFileSync(
                path.join(ROOT, 'test/bytecode-baseline/18bc1c4.json'),
                'utf8',
            ),
        );
        const current = artifactCodeHashes(ROOT);
        assert.deepEqual(checkDeployedCoverage('full', baseline, current), []);
        assert.match(
            checkDeployedCoverage(
                'full',
                {
                    ...baseline,
                    [CONTRACTS.KsuPriceManual]:
                        current[CONTRACTS.KsuPriceManual],
                },
                current,
            ).join(),
            /KsuPrice did not change but an earlier batch upgrades it/,
        );
        UNCHANGED_DEPLOYED.full.push('KsuPrice');
        try {
            assert.match(
                checkDeployedCoverage('full', baseline, current).join(),
                /KsuPrice is upgraded by an earlier batch/,
            );
        } finally {
            UNCHANGED_DEPLOYED.full.pop();
        }
    });

    it('every Base post-check part re-checks the price contract, and no probe needs a setter holder', () => {
        const inputs: any = {
            variant: 'full',
            globalFee: 0n,
            addresses: {
                controller: addr(10),
                lendingPoolManager: addr(11),
                externalTVL: addr(12),
                systemVariables: addr(13),
                userManager: addr(14),
                userLoyaltyRewards: addr(15),
                fixedTermDeposit: addr(16),
                ksuLocking: addr(17),
                ksuLockBonus: addr(18),
                ksuPrice: addr(19),
            },
            full: { kasu: addr(20), oldKsu: addr(21) },
        };
        const coder = AbiCoder.defaultAbiCoder();
        for (const part of ['all', 'part1', 'part2'] as const) {
            const probes = buildProbes(inputs, part);
            assert.ok(
                probes.every(
                    (p) =>
                        !p.label.includes('ROLE_KSU_PRICE_SETTER') &&
                        !p.label.includes('hasRole'),
                ),
            );
            const max = probes.find((p) =>
                p.label.startsWith('KsuPriceManual.MAX_KSU_PRICE'),
            )!;
            assert.equal(max.target, addr(19));
            assert.equal(
                max.resultHash,
                keccak256(coder.encode(['uint256'], [KSU_PRICE_MAX])),
            );
        }
    });
});
