import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {
    AbiCoder,
    getCreateAddress,
    Interface,
    keccak256,
    TypedDataEncoder,
} from 'ethers';
import {
    checkImmutables,
    ImmutableReferences,
} from '../../scripts/recovery/k1/repairBatchLib';
import {
    approvedHashSignatures,
    BatchInputs,
    buildProbes,
    buildSteps,
    checkInitializerVersions,
    checkOrder,
    checkSplit,
    chooseMultiSendCallOnly,
    constructorArgs,
    LOCAL_CHAIN_IDS,
    MULTISEND_CALL_ONLY_CODEHASH,
    CONTRACTS,
    encodeCall,
    encodeSteps,
    expectedImmutables,
    forkExpectations,
    FRAGMENTS,
    holdersAfterMigration,
    implementationContract,
    KSU_PRICE_MAX,
    KSU_PRICE_MIN,
    MAX_EPOCH_REWARD_CAP,
    MAX_EXTERNAL_TVL_PER_POOL,
    MAX_PERFORMANCE_FEE,
    multiSendCalldata,
    multiSendPayload,
    openOldTokenLocks,
    parseForceCancels,
    postCheckExpectsPaused,
    preliminaryBatchJson,
    PROBE_FRAGMENTS,
    renderSummary,
    requiredImplementations,
    safeBatchJson,
    safeTxHash,
    splitSteps,
    Step,
    unregisteredExternalTVL,
    upgradeTargets,
    validateInputs,
    variantFor,
} from '../../scripts/rollout/upgradeBatchLib';
import {
    checkDeployedCoverage,
    DEPLOYED_CONTRACTS,
    UNCHANGED_DEPLOYED,
} from '../../scripts/rollout/upgradeBatchLib';
import { artifactCodeHashes } from '../../scripts/rollout/bytecodeBaseline';

// Run: npm run test:scripts (compiles first: the ABI checks read the hardhat artifacts)
const ROOT = path.resolve(__dirname, '..', '..');
const D = '0x2e202f7A4D5F670D76921aA44B94940bAa87d8F9';
const addr = (n: number) => getCreateAddress({ from: D, nonce: n });

function abiOf(name: string): any[] {
    if (name === 'ProxyAdmin' || name === 'UpgradeableBeacon')
        return JSON.parse(
            fs.readFileSync(
                path.join(
                    ROOT,
                    'node_modules/@openzeppelin/contracts/build/contracts',
                    `${name}.json`,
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

const pools = [addr(100), addr(101)];
const tranches = [addr(110), addr(111), addr(112)];
const holders = [addr(120), addr(121), addr(122)];

function fixture(
    variant: 'full' | 'lite',
    overrides: Partial<BatchInputs> = {},
): BatchInputs {
    const impls: Record<string, string> = {};
    requiredImplementations(variant).forEach(
        (k, i) => (impls[k] = addr(200 + i)),
    );
    const proxyAdmins: Record<string, string> = {};
    upgradeTargets(variant).forEach(
        (t, i) => t.kind === 'proxy' && (proxyAdmins[t.key] = addr(300 + i)),
    );
    const network = variant === 'full' ? 'base' : 'xdc';
    return {
        network,
        variant,
        safe: addr(1),
        chainId: variant === 'full' ? 8453n : 50n,
        block: 123,
        addresses: {
            controller: addr(10),
            lendingPoolManager: addr(11),
            clearingCoordinator: addr(12),
            systemVariables: addr(13),
            fixedTermDeposit: addr(14),
            externalTVL: addr(15),
            userManager: addr(16),
            userLoyaltyRewards: addr(17),
            lendingPoolBeacon: addr(18),
            pendingPoolBeacon: addr(19),
            trancheBeacon: addr(20),
            underlyingAsset: addr(24),
            ksuLocking: addr(22),
            ksuLockBonus: addr(23),
            ...(variant === 'full'
                ? { ksuPrice: addr(21), feeManager: addr(25) }
                : {}),
        },
        proxyAdmins,
        implementations: impls,
        pools,
        migration: [
            {
                lendingPool: pools[0],
                tranches: [
                    { tranche: tranches[0], holders: [holders[0], holders[1]] },
                    { tranche: tranches[1], holders: [] },
                ],
            },
            {
                lendingPool: pools[1],
                tranches: [{ tranche: tranches[2], holders: [holders[2]] }],
            },
        ],
        holdersAfter: [
            { tranche: tranches[0], holders: [holders[0], holders[1]] },
            { tranche: tranches[1], holders: [] },
            { tranche: tranches[2], holders: [holders[2]] },
        ],
        exactCustodyTranches: [tranches[0]],
        staleFeeUsers: variant === 'full' ? [addr(130)] : [],
        roleChecks: [
            {
                lendingPool: pools[0],
                role: keccak256(Buffer.from('ROLE_POOL_ADMIN')),
                account: addr(2),
            },
        ],
        tvlClears: [],
        globalFee: 10_00n,
        full:
            variant === 'full'
                ? {
                      kasu: addr(40),
                      ksuPrice: 10n ** 17n,
                      oldKsu: addr(42),
                      shareReturn: {
                          lender: addr(43),
                          tranche: tranches[0],
                          amount: 77n,
                      },
                  }
                : undefined,
        ...overrides,
    };
}

const ids = (steps: Step[]) => steps.map((s) => s.id);

describe('upgrade batch: deployments and variants', () => {
    it('targets exactly the live deployments and the prepared Base stacks, Plume never', () => {
        assert.equal(variantFor('base'), 'full');
        assert.equal(variantFor('base-eurc'), 'lite');
        assert.equal(variantFor('base-usdt'), 'lite');
        assert.equal(variantFor('xdc'), 'lite');
        assert.equal(variantFor('xdc-usdc'), 'lite');
        assert.throws(() => variantFor('plume'), /no upgrade batch/);
    });

    it('Lite runs the Lite UserManager, rewards and locking, leaves the Lite price and fee manager alone, closes the bonus proxy', () => {
        const lite = upgradeTargets('lite');
        assert.equal(
            lite.find((t) => t.key === 'UserManager')!.contract,
            CONTRACTS.UserManagerLite,
        );
        assert.equal(
            lite.find((t) => t.key === 'UserLoyaltyRewards')!.contract,
            CONTRACTS.UserLoyaltyRewardsLite,
        );
        assert.ok(!lite.some((t) => t.key === 'KsuPrice'));
        assert.ok(!lite.some((t) => t.key === 'FeeManager'));
        assert.equal(
            lite.find((t) => t.key === 'KSULocking')!.contract,
            CONTRACTS.KSULockingLite,
        );
        const bonus = lite.find((t) => t.key === 'KSULockBonus')!;
        assert.equal(bonus.contract, CONTRACTS.KSULockBonus);
        assert.deepEqual(bonus.versionsBefore, [0, 1]);
        assert.equal(bonus.versionAfter, undefined);
        assert.ok(
            !requiredImplementations('lite').includes(
                'FixedTermDepositShareReturn',
            ),
        );
        assert.ok(
            requiredImplementations('full').includes(
                'FixedTermDepositShareReturn',
            ),
        );
        assert.equal(
            implementationContract('full', 'UserManager'),
            CONTRACTS.UserManager,
        );
    });
});

describe('upgrade batch: ABI and constants agree with the Solidity sources', () => {
    it('every called function exists with this exact signature', () => {
        for (const [name, { abi, f }] of Object.entries({
            ...FRAGMENTS,
            ...PROBE_FRAGMENTS,
        })) {
            const wanted = new Interface([f]).fragments[0] as any;
            const iface = new Interface(abiOf(abi));
            const found = iface.getFunction(wanted.format('sighash'));
            assert.ok(
                found,
                `${name}: ${wanted.format('sighash')} not in ${abi}`,
            );
        }
    });

    it('the OnlyLendingPoolManager probe error exists on FixedTermDeposit', () => {
        assert.ok(
            new Interface(abiOf(CONTRACTS.FixedTermDeposit)).getError(
                'OnlyLendingPoolManager()',
            ),
        );
    });

    it('mirrored constants equal the source', () => {
        const src = (f: string) => fs.readFileSync(path.join(ROOT, f), 'utf8');
        assert.match(
            src('src/core/Constants.sol'),
            /MAX_PERFORMANCE_FEE = 50_00;/,
        );
        assert.equal(MAX_PERFORMANCE_FEE, 5000n);
        assert.match(
            src('src/core/Constants.sol'),
            /KSU_PRICE_MIN = KSU_PRICE_MULTIPLIER \/ 1e6;/,
        );
        assert.match(
            src('src/core/Constants.sol'),
            /KSU_PRICE_MAX = KSU_PRICE_MULTIPLIER \* 1e6;/,
        );
        assert.equal(KSU_PRICE_MIN, 10n ** 12n);
        assert.equal(KSU_PRICE_MAX, 10n ** 24n);
        assert.match(
            src('src/core/UserLoyaltyRewards.sol'),
            /MAX_EPOCH_REWARD_CAP = 1_000_000_000e18;/,
        );
        assert.equal(MAX_EPOCH_REWARD_CAP, 10n ** 27n);
        assert.match(
            src('src/token/KasuPoolExternalTVL.sol'),
            /MAX_EXTERNAL_TVL_PER_POOL = type\(uint128\).max;/,
        );
        assert.equal(MAX_EXTERNAL_TVL_PER_POOL, 2n ** 128n - 1n);
    });
});

describe('upgrade batch: canonical order', () => {
    it('Base: the full sequence, guard first, post-check then unpause last', () => {
        const steps = buildSteps(fixture('full'));
        assert.deepEqual(ids(steps), [
            'guard:before',
            'upgrade:LendingPoolManager',
            'upgrade:KasuController',
            'upgrade:KasuPoolExternalTVL',
            'upgrade:SystemVariables',
            'upgrade:LendingPool',
            'upgrade:PendingPool',
            'upgrade:LendingPoolTranche',
            'upgrade:UserManager',
            'upgrade:UserLoyaltyRewards',
            'syncUserFees',
            'upgrade:KSULockBonus',
            'upgrade:KSULocking',
            'upgrade:FeeManager',
            'setKSULockBonus',
            'shareReturn:in',
            'shareReturn:out',
            'guard:after',
            'unpause',
        ]);
        assert.deepEqual(checkOrder(steps, 'full'), []);
        assert.equal(postCheckExpectsPaused(fixture('full')), true);
    });

    it('Base with an external TVL clear: unpause, clear, then the post-check on the unpaused system', () => {
        const inputs = fixture('full', { tvlClears: [addr(150)] });
        const steps = buildSteps(inputs);
        assert.deepEqual(ids(steps).slice(-4), [
            'shareReturn:out',
            'unpause',
            'tvlClear',
            'guard:after',
        ]);
        assert.deepEqual(checkOrder(steps, 'full'), []);
        assert.equal(postCheckExpectsPaused(inputs), false);
    });

    it('Lite: no pause, no KASU wiring, a plain FixedTermDeposit upgrade', () => {
        const steps = buildSteps(fixture('lite', { tvlClears: [addr(150)] }));
        assert.deepEqual(ids(steps), [
            'guard:before',
            'upgrade:LendingPoolManager',
            'upgrade:KasuController',
            'upgrade:KasuPoolExternalTVL',
            'upgrade:SystemVariables',
            'upgrade:LendingPool',
            'upgrade:PendingPool',
            'upgrade:LendingPoolTranche',
            'upgrade:UserManager',
            'upgrade:UserLoyaltyRewards',
            'upgrade:FixedTermDeposit',
            'upgrade:KSULockBonus',
            'upgrade:KSULocking',
            'tvlClear',
            'guard:after',
        ]);
        assert.deepEqual(checkOrder(steps, 'lite'), []);
        // the bonus upgrade calls no initializer
        const inputs = fixture('lite');
        const tx = encodeSteps(buildSteps(inputs)).find(
            (t) => t.to === inputs.proxyAdmins.KSULockBonus,
        )!;
        const call = new Interface(abiOf('ProxyAdmin')).decodeFunctionData(
            'upgradeAndCall',
            tx.data,
        );
        assert.deepEqual(
            [call[0], call[1], call[2]],
            [
                inputs.addresses.ksuLockBonus,
                inputs.implementations.KSULockBonus,
                '0x',
            ],
        );
        assert.match(
            checkOrder(
                buildSteps(inputs).filter(
                    (s) => s.id !== 'upgrade:KSULockBonus',
                ),
                'lite',
            ).join(),
            /missing step upgrade:KSULockBonus/,
        );
    });

    it('every stage rule catches a reordering', () => {
        const base = buildSteps(fixture('full'));
        const move = (from: string, to: string) => {
            const s = [...base];
            const [x] = s.splice(
                s.findIndex((y) => y.id === from),
                1,
            );
            s.splice(
                s.findIndex((y) => y.id === to),
                0,
                x,
            );
            return s;
        };
        const cases: [Step[], RegExp][] = [
            [
                move('upgrade:KasuController', 'upgrade:LendingPoolManager'),
                /LendingPoolManager must come before upgrade:KasuController/,
            ],
            [
                move('upgrade:LendingPool', 'upgrade:SystemVariables'),
                /SystemVariables must come before upgrade:LendingPool/,
            ],
            [
                move('upgrade:UserManager', 'upgrade:LendingPoolTranche'),
                /LendingPoolTranche must come before upgrade:UserManager/,
            ],
            [
                move('upgrade:KSULocking', 'upgrade:KSULockBonus'),
                /KSULockBonus must come before upgrade:KSULocking/,
            ],
            [
                move('upgrade:FeeManager', 'upgrade:KSULocking'),
                /upgrade:KSULocking must come before upgrade:FeeManager/,
            ],
            [
                move('shareReturn:in', 'upgrade:UserManager'),
                /upgrade:UserManager must come before shareReturn:in/,
            ],
            [
                move('unpause', 'shareReturn:in'),
                /shareReturn:out must come before unpause|ends with the guard post-check/,
            ],
            [
                move('syncUserFees', 'upgrade:UserManager'),
                /upgrade:UserManager must come before syncUserFees/,
            ],
            [
                move(
                    'upgrade:UserLoyaltyRewards',
                    'upgrade:LendingPoolManager',
                ),
                /must follow upgrade:UserManager directly/,
            ],
            [base.slice(1), /pre-check must be the first step/],
            [
                [
                    ...base.slice(0, 1),
                    { ...base[1], id: 'oldTokenLock' },
                    ...base.slice(1),
                ],
                /oldTokenLock: no per-lock withdrawal belongs in the batch/,
            ],
            [
                base.filter((s) => s.id !== 'shareReturn:out'),
                /missing step shareReturn:out/,
            ],
            [
                base.filter((s) => s.id !== 'upgrade:FeeManager'),
                /missing step upgrade:FeeManager/,
            ],
            [
                [
                    ...base.slice(0, 1),
                    { ...base[1], id: 'upgrade:KsuPrice' },
                    ...base.slice(1),
                ],
                /upgrade:KsuPrice belongs to the price-fix batch/,
            ],
            [
                [
                    ...base.slice(0, 1),
                    { ...base[1], id: 'grantPriceSetter' },
                    ...base.slice(1),
                ],
                /grantPriceSetter: no account is granted ROLE_KSU_PRICE_SETTER/,
            ],
            ...[
                '0x',
                encodeCall('migrateKsuToken', [
                    '0x0000000000000000000000000000000000000000',
                ]),
            ].map(
                (data) =>
                    [
                        base.map((s) =>
                            s.id === 'upgrade:KSULocking'
                                ? { ...s, args: [s.args[0], s.args[1], data] }
                                : s,
                        ),
                        /upgrade:KSULocking must call migrateKsuToken\(KASU\) in the same upgradeAndCall/,
                    ] as [Step[], RegExp],
            ),
            [
                base.map((s) =>
                    s.id === 'upgrade:KSULocking'
                        ? { ...s, call: 'upgradeTo', args: [s.args[1]] }
                        : s,
                ),
                /upgrade:KSULocking must call migrateKsuToken/,
            ],
            [
                [
                    ...base.slice(0, 1),
                    base.find((s) => s.id === 'upgrade:KSULocking')!,
                    ...base.slice(1),
                ],
                /upgrade:KSULocking must appear once/,
            ],
        ];
        for (const [steps, expected] of cases)
            assert.match(checkOrder(steps, 'full').join('\n'), expected);
        // the temporary implementation never stays live outside the pair
        const split = [...base];
        const [out] = split.splice(
            split.findIndex((s) => s.id === 'shareReturn:out'),
            1,
        );
        split.splice(
            split.findIndex((s) => s.id === 'shareReturn:in'),
            0,
            out,
        );
        assert.match(
            checkOrder(split, 'full').join('\n'),
            /shareReturn:out must follow shareReturn:in directly/,
        );
        // Lite must not carry Base-only steps
        const lite = buildSteps(fixture('lite'));
        assert.match(
            checkOrder(
                [
                    ...lite.slice(0, -1),
                    base.find((s) => s.id === 'unpause')!,
                    lite[lite.length - 1],
                ],
                'lite',
            ).join(),
            /neither pause/,
        );
    });
});

describe('upgrade batch: encoding', () => {
    it('each call targets the right contract with the right calldata', () => {
        const inputs = fixture('full');
        const steps = buildSteps(inputs);
        const txs = encodeSteps(steps);
        const pa = new Interface(abiOf('ProxyAdmin'));
        const um = steps.findIndex((s) => s.id === 'upgrade:UserManager');
        assert.equal(txs[um].to, inputs.proxyAdmins.UserManager);
        const call = pa.decodeFunctionData('upgradeAndCall', txs[um].data);
        assert.equal(call[0], inputs.addresses.userManager);
        assert.equal(call[1], inputs.implementations.UserManager);
        const mig = new Interface(
            abiOf(CONTRACTS.UserManager),
        ).decodeFunctionData('migrateActiveTranches', call[2]);
        assert.equal(mig[0].length, 2);
        assert.deepEqual([...mig[0][0][1][0][1]], [holders[0], holders[1]]);

        const sr = steps.findIndex((s) => s.id === 'shareReturn:in');
        const srCall = pa.decodeFunctionData('upgradeAndCall', txs[sr].data);
        assert.equal(
            srCall[1],
            inputs.implementations.FixedTermDepositShareReturn,
        );
        assert.equal(
            srCall[2],
            new Interface(
                abiOf(CONTRACTS.FixedTermDepositShareReturn),
            ).encodeFunctionData('returnOrphanedShares'),
        );
        const out = pa.decodeFunctionData('upgradeAndCall', txs[sr + 1].data);
        assert.equal(out[1], inputs.implementations.FixedTermDeposit);
        assert.equal(out[2], '0x');

        const bonus = steps.findIndex((s) => s.id === 'upgrade:KSULockBonus');
        const b = pa.decodeFunctionData('upgradeAndCall', txs[bonus].data);
        const init = new Interface(
            abiOf(CONTRACTS.KSULockBonus),
        ).decodeFunctionData('initialize', b[2]);
        assert.deepEqual(
            [init[0], init[1]],
            [inputs.addresses.ksuLocking, inputs.full!.kasu],
        );

        const lpBeacon = steps.findIndex((s) => s.id === 'upgrade:LendingPool');
        assert.equal(txs[lpBeacon].to, inputs.addresses.lendingPoolBeacon);
        assert.equal(
            new Interface(abiOf('UpgradeableBeacon')).decodeFunctionData(
                'upgradeTo',
                txs[lpBeacon].data,
            )[0],
            inputs.implementations.LendingPool,
        );
        assert.ok(txs.every((t) => t.value === '0'));
    });

    it('the guard calls decode as the guard ABI and carry the post-conditions', () => {
        const inputs = fixture('full');
        const steps = buildSteps(inputs);
        const txs = encodeSteps(steps);
        const guard = new Interface(abiOf(CONTRACTS.UpgradeBatchGuard));
        assert.equal(txs[0].to, inputs.implementations.UpgradeBatchGuard);
        const before = guard.decodeFunctionData('checkBefore', txs[0].data);
        assert.deepEqual([...before[0].lendingPools], pools);
        assert.equal(before[1], true);
        const after = guard.decodeFunctionData(
            'checkAfter',
            txs[steps.length - 2].data,
        );
        assert.equal(after[1].expectPaused, true);
        assert.equal(after[1].ksuPrice, inputs.addresses.ksuPrice);
        assert.equal(after[1].expectedKsuPrice, inputs.full!.ksuPrice);
        // the batch neither upgrades the price contract (the price-fix batch did) nor grants any role
        assert.ok(
            !steps.some(
                (s) =>
                    s.id === 'upgrade:KsuPrice' ||
                    s.id === 'grantPriceSetter' ||
                    encodeSteps([s])[0].data.startsWith('0x2f2ff15d') ||
                    (s.call === 'upgradeAndCall' &&
                        s.args[0] === inputs.addresses.ksuPrice),
            ),
        );
        assert.equal(after[1].holders.length, 3);
        assert.deepEqual([...after[1].exactCustodyTranches], [tranches[0]]);
        assert.equal(
            after[1].beacons[2].implementation,
            inputs.implementations.LendingPoolTranche,
        );
        assert.equal(after[1].probes.length, buildProbes(inputs).length);
        // Lite: no price check, ends unpaused
        const lite = fixture('lite');
        const liteTx = encodeSteps(buildSteps(lite));
        const liteAfter = guard.decodeFunctionData(
            'checkAfter',
            liteTx[liteTx.length - 1].data,
        );
        assert.equal(
            liteAfter[1].ksuPrice,
            '0x0000000000000000000000000000000000000000',
        );
        assert.equal(liteAfter[1].expectPaused, false);
        assert.equal(
            guard.decodeFunctionData('checkBefore', liteTx[0].data)[1],
            false,
        );
    });

    it('probes expect exactly the new implementations’ answers', () => {
        const inputs = fixture('full');
        const probes = buildProbes(inputs);
        const coder = AbiCoder.defaultAbiCoder();
        const byLabel = (s: string) =>
            probes.find((p) => p.label.startsWith(s))!;
        assert.equal(
            byLabel('KasuController.lendingPoolRegistry').resultHash,
            keccak256(
                coder.encode(
                    ['address'],
                    [inputs.addresses.lendingPoolManager],
                ),
            ),
        );
        assert.equal(
            byLabel('SystemVariables.performanceFeeAt').resultHash,
            keccak256(coder.encode(['uint256'], [inputs.globalFee])),
        );
        assert.equal(
            byLabel('KSULocking.ksuToken').resultHash,
            keccak256(coder.encode(['address'], [inputs.full!.kasu])),
        );
        // S-lockswitch: pre-switch locks pay only the old token, and nothing derived from them counts
        const locking = new Interface(abiOf(CONTRACTS.KSULocking));
        const legacyToken = byLabel('KSULocking.legacyKsuToken');
        assert.equal(legacyToken.target, inputs.addresses.ksuLocking);
        assert.equal(
            legacyToken.data,
            locking.encodeFunctionData('legacyKsuToken'),
        );
        assert.equal(
            legacyToken.resultHash,
            keccak256(coder.encode(['address'], [inputs.full!.oldKsu])),
        );
        for (const [label, fn] of [
            ['KSULocking.totalSupply() = 0', 'totalSupply'],
            ['KSULocking.eligibleRKSUForFees() = 0', 'eligibleRKSUForFees'],
            ['KSULocking.activeFeeShares() = 0', 'activeFeeShares'],
        ]) {
            const p = byLabel(label);
            assert.equal(p.target, inputs.addresses.ksuLocking);
            assert.equal(p.data, locking.encodeFunctionData(fn));
            assert.equal(p.expectRevert, false);
            assert.equal(
                p.resultHash,
                keccak256(coder.encode(['uint256'], [0n])),
            );
        }
        // the batch holds no per-lock call at all (and the encoder no longer knows emergencyWithdraw)
        assert.ok(!buildSteps(inputs).some((st) => st.id === 'oldTokenLock'));
        assert.ok(!('emergencyWithdraw' in FRAGMENTS));
        const exit = byLabel(
            'FixedTermDeposit.exitStoppedPoolFixedTermDeposit',
        );
        assert.equal(exit.expectRevert, true);
        assert.equal(
            exit.resultHash,
            keccak256(
                new Interface(
                    abiOf(CONTRACTS.FixedTermDeposit),
                ).encodeErrorResult('OnlyLendingPoolManager', []),
            ),
        );
        assert.equal(
            byLabel('FixedTermDeposit has no SHARE_RETURN_AMOUNT').resultHash,
            keccak256('0x'),
        );
        // the claimable rewards total is exactly 0 right after the upgrade, in every part of a Base batch and on Lite
        for (const part of ['all', 'part1', 'part2'] as const) {
            const claimable = buildProbes(inputs, part).find((p) =>
                p.label.startsWith(
                    'UserLoyaltyRewards.totalUnclaimedRewards() = 0',
                ),
            )!;
            assert.equal(claimable.target, inputs.addresses.userLoyaltyRewards);
            assert.equal(claimable.expectRevert, false);
            assert.equal(
                claimable.data,
                new Interface(
                    abiOf(CONTRACTS.UserLoyaltyRewards),
                ).encodeFunctionData('totalUnclaimedRewards'),
            );
            assert.equal(
                claimable.resultHash,
                keccak256(coder.encode(['uint256'], [0n])),
            );
        }
        const liteClaimable = buildProbes(fixture('lite')).find((p) =>
            p.label.startsWith(
                'UserLoyaltyRewardsLite.totalUnclaimedRewards() = 0',
            ),
        )!;
        assert.equal(
            liteClaimable.resultHash,
            keccak256(coder.encode(['uint256'], [0n])),
        );
        // Lite: rewards probe is the Lite one, no KSU probes, and the bonus proxy is closed but never initialized
        const lite = buildProbes(fixture('lite'));
        assert.ok(
            lite.some((p) => p.label.startsWith('UserLoyaltyRewardsLite')),
        );
        assert.ok(!lite.some((p) => p.label.startsWith('KSULocking.')));
        const bonus = lite.find((p) =>
            p.label.startsWith('KSULockBonus.ksuLocking() = 0x0'),
        )!;
        assert.equal(bonus.target, fixture('lite').addresses.ksuLockBonus);
        assert.equal(
            bonus.data,
            new Interface(abiOf(CONTRACTS.KSULockBonus)).encodeFunctionData(
                'ksuLocking',
            ),
        );
        assert.equal(
            bonus.resultHash,
            keccak256(
                coder.encode(
                    ['address'],
                    ['0x0000000000000000000000000000000000000000'],
                ),
            ),
        );
    });

    it('Safe JSON and summary: chain, Safe, every call; the summary says the reward caps are not set', () => {
        const inputs = fixture('full');
        const steps = buildSteps(inputs);
        const json = safeBatchJson(inputs, steps, 1);
        assert.equal(json.chainId, '8453');
        assert.equal(json.meta.createdFromSafeAddress, inputs.safe);
        assert.equal(json.transactions.length, steps.length);
        const signing = {
            part: 'all' as const,
            multiSendCallOnly: addr(60),
            safeVersion: '1.4.1',
            nonce: 7n,
            payloadHash: '0x' + '11'.repeat(32),
            safeTxHash: '0x' + '22'.repeat(32),
        };
        const summary = renderSummary(
            inputs,
            [{ part: 'all', steps, signing }],
            { notes: [], facts: ['totalUnclaimedRewards = 5'] },
        );
        assert.match(summary, /NOT in this batch/);
        assert.match(summary, /Reward caps \(setEpochRewardCaps\)/);
        assert.match(summary, /not paid later/);
        assert.match(
            summary,
            new RegExp(`${steps.length}\\. KasuController.unpause`),
        );
        assert.match(summary, /safeTxHash +0x2222/);
        assert.match(summary, /nonce 7/);
        assert.match(
            summary,
            /Facts for the owner[\s\S]*totalUnclaimedRewards = 5/,
        );
        assert.doesNotMatch(
            renderSummary(
                fixture('lite'),
                [{ part: 'all', steps: buildSteps(fixture('lite')) }],
                { notes: [] },
            ),
            /Reward caps/,
        );
    });
});

describe('upgrade batch: input validation', () => {
    it('a consistent fixture passes', () => {
        assert.deepEqual(validateInputs(fixture('full')), []);
        assert.deepEqual(validateInputs(fixture('lite')), []);
    });

    it('rejects each inconsistency', () => {
        const cases: [Partial<BatchInputs>, RegExp][] = [
            [{ variant: 'lite' }, /base is not a lite deployment/],
            [{ globalFee: 50_01n }, /above the cap/],
            [{ pools: [pools[0]] }, /migration pools differ/],
            [{ pools: [pools[0], pools[0]] }, /listed twice/],
            [{ exactCustodyTranches: [addr(999)] }, /not a pool tranche/],
            [{ tvlClears: [pools[0]] }, /clear for registered pool/],
            [{ holdersAfter: [] }, /post-check tranches differ/],
            [{ proxyAdmins: {} }, /no ProxyAdmin for LendingPoolManager/],
        ];
        for (const [o, re] of cases)
            assert.match(validateInputs(fixture('full', o)).join('\n'), re);
        const f = fixture('full');
        f.implementations.LendingPool = f.implementations.PendingPool;
        assert.match(validateInputs(f).join(), /share one address/);
        const p = fixture('full');
        p.full!.ksuPrice = KSU_PRICE_MAX + 1n;
        assert.match(validateInputs(p).join(), /KSU price .* outside/);
        const q = fixture('full');
        q.full!.ksuPrice = KSU_PRICE_MIN - 1n;
        assert.match(validateInputs(q).join(), /KSU price .* outside/);
        const k = fixture('full');
        k.full!.oldKsu = k.full!.kasu;
        assert.match(validateInputs(k).join(), /KASU equals the old KSU/);
        const m = fixture('full');
        m.full!.oldKsu = '';
        assert.match(validateInputs(m).join(), /old KSU address missing/);
        const s = fixture('full');
        s.full!.shareReturn.tranche = addr(999);
        assert.match(
            validateInputs(s).join(),
            /share return tranche is not a tranche/,
        );
        assert.match(
            validateInputs(
                fixture('lite', { full: fixture('full').full }),
            ).join(),
            /Lite deployments take no KASU/,
        );
        assert.match(
            validateInputs(fixture('full', { full: undefined })).join(),
            /Base needs/,
        );
    });
});

describe('upgrade batch: implementations', () => {
    const book: Record<string, { address: string }> = {};
    [
        'FixedTermDeposit',
        'KasuController',
        'Swapper',
        'KsuPrice',
        'SystemVariables',
        'LendingPoolManager',
        'ClearingCoordinator',
        'FeeManager',
        'UserManager',
        'AcceptedRequestsCalculation',
        'KSULocking',
        'UserLoyaltyRewards',
        'KSU',
    ].forEach((k, i) => (book[k] = { address: addr(500 + i) }));
    const ctx = {
        book,
        usdc: addr(600),
        wrappedNative: addr(601),
        kasu: addr(602),
        shareReturn: { lender: addr(603), tranche: addr(604), amount: 9n },
    };

    it('constructor arguments come from the book', () => {
        assert.deepEqual(constructorArgs('full', 'LendingPoolManager', ctx), [
            book.FixedTermDeposit.address,
            addr(600),
            book.KasuController.address,
            addr(601),
            book.Swapper.address,
        ]);
        assert.deepEqual(constructorArgs('full', 'UserLoyaltyRewards', ctx), [
            book.KsuPrice.address,
            addr(602),
            book.KasuController.address,
        ]);
        assert.deepEqual(
            constructorArgs('lite', 'UserLoyaltyRewards', ctx),
            [],
        );
        assert.deepEqual(
            constructorArgs('full', 'FixedTermDepositShareReturn', ctx),
            [book.SystemVariables.address, addr(603), addr(604), 9n],
        );
        assert.equal(constructorArgs('full', 'PendingPool', ctx).length, 7);
        for (const v of ['full', 'lite'] as const)
            for (const k of requiredImplementations(v))
                constructorArgs(v, k, ctx);
        assert.throws(
            () =>
                constructorArgs('full', 'UserLoyaltyRewards', {
                    ...ctx,
                    kasu: undefined,
                }),
            /KASU address/,
        );
        assert.throws(
            () => constructorArgs('full', 'LendingPool', { ...ctx, book: {} }),
            /missing from the address book/,
        );
    });

    it('expected immutables: roles, words, and what the live code may not embed', () => {
        const ulr = expectedImmutables(
            'full',
            'UserLoyaltyRewards',
            ['MAX_REWARD_EPOCH_RATE', '_ksuPrice', '_ksuToken', '_controller'],
            ctx,
        );
        assert.equal(ulr.expected._ksuToken, addr(602));
        assert.deepEqual(ulr.notInLive, ['_ksuToken']);
        assert.equal(
            BigInt(ulr.expectedWords.MAX_REWARD_EPOCH_RATE),
            5n * 10n ** 16n,
        );
        const sr = expectedImmutables(
            'full',
            'FixedTermDepositShareReturn',
            [
                '_systemVariables',
                'SHARE_RETURN_LENDER',
                'SHARE_RETURN_TRANCHE',
                'SHARE_RETURN_AMOUNT',
            ],
            ctx,
        );
        assert.equal(
            sr.expected._systemVariables,
            book.SystemVariables.address,
        );
        assert.equal(BigInt(sr.expectedWords.SHARE_RETURN_AMOUNT), 9n);
        assert.deepEqual(sr.notInLive.sort(), [
            'SHARE_RETURN_AMOUNT',
            'SHARE_RETURN_LENDER',
            'SHARE_RETURN_TRANCHE',
        ]);
        assert.deepEqual(
            expectedImmutables('full', 'KsuPrice', ['_controller'], ctx)
                .notInLive,
            ['_controller'],
        );
        assert.match(
            expectedImmutables(
                'full',
                'LendingPool',
                ['_mystery'],
                ctx,
            ).errors.join(),
            /no expected value/,
        );
    });

    it('checkImmutables compares words exactly and skips the live check where told', () => {
        const word = (hex: string) => hex.replace(/^0x/, '').padStart(64, '0');
        const lender = addr(603);
        const code = '0x' + 'aa' + word(lender) + word('0x09');
        const refs: ImmutableReferences = {
            '1': [{ start: 1, length: 32 }],
            '2': [{ start: 33, length: 32 }],
        };
        const idToName = {
            '1': 'SHARE_RETURN_LENDER',
            '2': 'SHARE_RETURN_AMOUNT',
        };
        const base = {
            label: 'X',
            newCode: code,
            liveCode: '0x',
            refs,
            idToName,
            expected: { SHARE_RETURN_LENDER: lender },
        };
        assert.deepEqual(
            checkImmutables({
                ...base,
                expectedWords: { SHARE_RETURN_AMOUNT: '0x09' },
                notInLive: ['SHARE_RETURN_LENDER'],
            }),
            [],
        );
        assert.match(
            checkImmutables({
                ...base,
                expectedWords: { SHARE_RETURN_AMOUNT: '0x0a' },
                notInLive: ['SHARE_RETURN_LENDER'],
            }).join(),
            /SHARE_RETURN_AMOUNT is 0x0+9, expected 0x0+a/,
        );
        assert.match(
            checkImmutables({
                ...base,
                expectedWords: { SHARE_RETURN_AMOUNT: '0x09' },
            }).join(),
            /SHARE_RETURN_LENDER/,
        );
    });

    it('initializer versions before and after', () => {
        assert.deepEqual(
            checkInitializerVersions(
                'full',
                {
                    KasuController: 1,
                    UserManager: 2,
                    KSULockBonus: 1,
                    KSULocking: 1,
                },
                'before',
            ),
            [],
        );
        assert.deepEqual(
            checkInitializerVersions(
                'full',
                {
                    KasuController: 1,
                    UserManager: 2,
                    KSULockBonus: 0,
                    KSULocking: 1,
                },
                'before',
            ),
            [],
        );
        assert.match(
            checkInitializerVersions(
                'full',
                {
                    KasuController: 2,
                    UserManager: 2,
                    KSULockBonus: 0,
                    KSULocking: 1,
                },
                'before',
            ).join(),
            /KasuController: initializer version 2 before the batch, expected 1/,
        );
        assert.match(
            checkInitializerVersions('lite', {}, 'before').join(),
            /UserManager: initializer version not read/,
        );
        assert.deepEqual(
            checkInitializerVersions(
                'lite',
                { KasuController: 2, UserManager: 3 },
                'after',
            ),
            [],
        );
    });
});

describe('upgrade batch: scans and preliminaries', () => {
    it('holders after the migration: per tranche, sorted, in pool order', () => {
        const out = holdersAfterMigration({
            network: 'x',
            snapshotBlock: 1,
            pools: [
                { lendingPool: pools[0], tranches: [tranches[0], tranches[1]] },
            ],
            pairs: [
                {
                    lendingPool: pools[0],
                    tranche: tranches[0],
                    user: holders[2],
                },
                {
                    lendingPool: pools[0],
                    tranche: tranches[0],
                    user: holders[0],
                },
            ],
            listedWithoutShares: [
                {
                    lendingPool: pools[0],
                    tranche: tranches[1],
                    user: holders[1],
                },
            ],
        });
        assert.equal(out.length, 2);
        assert.deepEqual(out[1].holders, []);
        assert.ok(BigInt(out[0].holders[0]) < BigInt(out[0].holders[1]));
    });

    it('old-token locks: only those with an amount, sorted; a duplicate fails', () => {
        const open = openOldTokenLocks([
            { user: holders[1], lockId: 2n, amount: 0n },
            { user: holders[1], lockId: 1n, amount: 3n },
            { user: holders[0], lockId: 7n, amount: 1n },
        ]);
        assert.equal(open.length, 2);
        assert.ok(open.every((l) => l.amount > 0n));
        assert.throws(
            () =>
                openOldTokenLocks([
                    { user: holders[0], lockId: 1n, amount: 1n },
                    { user: holders[0].toLowerCase(), lockId: 1n, amount: 1n },
                ]),
            /twice/,
        );
    });

    it('external TVL: only unregistered holders with an amount are cleared', () => {
        assert.deepEqual(
            unregisteredExternalTVL(
                [
                    { pool: pools[0], amount: 5n },
                    { pool: addr(150), amount: 2n },
                    { pool: addr(151), amount: 0n },
                ],
                pools,
            ),
            [addr(150)],
        );
    });

    it('force-cancel input and the preliminary Safe JSON', () => {
        assert.deepEqual(parseForceCancels(`${pools[0]}:12`), [
            { lendingPool: pools[0], wNftId: 12n },
        ]);
        assert.throws(() => parseForceCancels(''), /no force-cancel/);
        assert.throws(() => parseForceCancels(`${pools[0]}`), /pool:wNftId/);
        assert.throws(
            () => parseForceCancels(`${pools[0]}:1,${pools[0]}:1`),
            /twice/,
        );
        const j = preliminaryBatchJson({
            chainId: 8453n,
            safe: addr(1),
            name: 'n',
            description: 'd',
            calls: [{ to: addr(10), call: 'pause', args: [] }],
            createdAt: 1,
        });
        assert.equal(
            j.transactions[0].data,
            new Interface(abiOf(CONTRACTS.KasuController)).encodeFunctionData(
                'pause',
            ),
        );
        const stop = preliminaryBatchJson({
            chainId: 8453n,
            safe: addr(1),
            name: 'n',
            description: 'd',
            calls: [{ to: addr(11), call: 'setDoEmitRewards', args: [false] }],
            createdAt: 1,
        });
        assert.equal(
            stop.transactions[0].data,
            new Interface(
                abiOf(CONTRACTS.UserLoyaltyRewards),
            ).encodeFunctionData('setDoEmitRewards', [false]),
        );
    });

    it('fork expectations are flat and complete', () => {
        const e = forkExpectations(fixture('full'), addr(600));
        assert.equal(e.proxies.length, e.proxyImpls.length);
        assert.equal(
            e.proxies.length,
            upgradeTargets('full').filter((t) => t.kind === 'proxy').length,
        );
        assert.equal(e.holderUsers.length, 3);
        assert.equal(e.exactCount, 1);
        assert.equal(e.full, true);
        assert.equal(e.expectedKsuPrice, (10n ** 17n).toString());
        assert.ok(!('priceSetter' in e));
        assert.ok(!e.proxies.includes(fixture('full').addresses.ksuPrice!));
    });
});

describe('upgrade batch: two-part split (Base)', () => {
    it('part 1 holds the money paths, part 2 the KASU wiring and the unpause; the concatenation obeys every rule', () => {
        const inputs = fixture('full');
        const { part1, part2 } = splitSteps(inputs);
        assert.deepEqual(checkSplit(part1, part2), []);
        assert.deepEqual(ids(part2), [
            'guard:before',
            'upgrade:KSULockBonus',
            'upgrade:KSULocking',
            'upgrade:FeeManager',
            'setKSULockBonus',
            'guard:after',
            'unpause',
        ]);
        assert.ok(
            ids(part1).includes('shareReturn:in') &&
                ids(part1).includes('upgrade:UserManager'),
        );
        assert.equal(ids(part1)[ids(part1).length - 1], 'guard:after');
        const guard = new Interface(abiOf(CONTRACTS.UpgradeBatchGuard));
        const [t1] = encodeSteps([part1[part1.length - 1]]);
        const p1 = guard.decodeFunctionData('checkAfter', t1.data)[1];
        assert.equal(p1.expectPaused, true);
        // fee routing is checked only once KSULocking and FeeManager are new (part 2)
        assert.equal(
            p1.ksuLocking,
            '0x0000000000000000000000000000000000000000',
        );
        assert.equal(p1.underlyingAsset, inputs.addresses.underlyingAsset);
        // the price contract was fixed before the batch: part 1 checks the price and the contract too
        assert.equal(p1.ksuPrice, inputs.addresses.ksuPrice);
        assert.equal(p1.expectedKsuPrice, inputs.full!.ksuPrice);
        assert.equal(p1.probes.length, buildProbes(inputs, 'part1').length);
        assert.ok(
            buildProbes(inputs, 'part1').every(
                (p) => !p.label.startsWith('KSU'),
            ),
        );
        assert.ok(
            buildProbes(inputs, 'part1').some((p) =>
                p.label.startsWith('KsuPriceManual.MAX_KSU_PRICE'),
            ),
        );
        // no probe requires any holder of the setter role
        assert.ok(
            buildProbes(inputs).every((p) => !p.label.includes('hasRole')),
        );
        const [t2] = encodeSteps([part2[part2.length - 2]]);
        const p2 = guard.decodeFunctionData('checkAfter', t2.data)[1];
        assert.equal(p2.ksuPrice, inputs.addresses.ksuPrice);
        assert.equal(p2.ksuLocking, inputs.addresses.ksuLocking);
        assert.equal(p2.expectPaused, true);
    });

    it('refuses Lite, an external TVL clear, and a part that crosses the line', () => {
        assert.throws(() => splitSteps(fixture('lite')), /only the Base batch/);
        assert.throws(
            () => splitSteps(fixture('full', { tvlClears: [addr(150)] })),
            /cannot clear external TVL/,
        );
        const { part1, part2 } = splitSteps(fixture('full'));
        const moved = part2.find((s) => s.id === 'upgrade:KSULockBonus')!;
        assert.match(
            checkSplit(
                [...part1.slice(0, -1), moved, part1[part1.length - 1]],
                part2.filter((s) => s !== moved),
            ).join(),
            /part 1 must not touch/,
        );
        assert.match(
            checkSplit(part1, part2.slice(0, -1)).join(),
            /part 2 must start with the guard/,
        );
    });
});

/** MultiSendCallOnly runtime code as read on chain (canonical Safe deployments), for the pinning tests. */
const MSCO_130 = [
    '0x60806040526004361061001e5760003560e01c80638d80ff0a14610023575b600080fd',
    '5b6100dc6004803603602081101561003957600080fd5b81019080803590602001906401',
    '0000000081111561005657600080fd5b82018360208201111561006857600080fd5b8035',
    '906020019184600183028401116401000000008311171561008a57600080fd5b91908080',
    '601f01602080910402602001604051908101604052809392919081815260200183838082',
    '8437600081840152601f19601f8201169050808301925050505050505091929192905050',
    '506100de565b005b805160205b8181101561015f578083015160f81c6001820184015160',
    '601c60158301850151603584018601516055850187016000856000811461012857600181',
    '146101385761013d565b6000808585888a5af1915061013d565b600080fd5b5060008114',
    '1561014c57600080fd5b82605501870196505050505050506100e3565b50505056fea264',
    '697066735822122035246402746c96964495cae5b36461fd44dfb89f8e6cf6f6b8d60c0a',
    'a89f414864736f6c63430007060033',
].join('');
const MSCO_141 = [
    '0x60806040526004361061001e5760003560e01c80638d80ff0a14610023575b600080fd',
    '5b6100dc6004803603602081101561003957600080fd5b81019080803590602001906401',
    '0000000081111561005657600080fd5b82018360208201111561006857600080fd5b8035',
    '906020019184600183028401116401000000008311171561008a57600080fd5b91908080',
    '601f01602080910402602001604051908101604052809392919081815260200183838082',
    '8437600081840152601f19601f8201169050808301925050505050505091929192905050',
    '506100de565b005b805160205b8181101561015f578083015160f81c6001820184015160',
    '601c60158301850151603584018601516055850187016000856000811461012857600181',
    '146101385761013d565b6000808585888a5af1915061013d565b600080fd5b5060008114',
    '1561014c57600080fd5b82605501870196505050505050506100e3565b50505056fea264',
    '69706673582212208d297bb003abee230b5dfb38774688f37a6fbb97a82a21728e8049b2',
    'acb9b73564736f6c63430007060033',
].join('');

describe('upgrade batch: MultiSendCallOnly pinning', () => {
    const a = '0x40A2aCCbd92BCA938b02010E17A5b8929b49130D';
    const b = '0xA1dabEF33b3B82c7814B6D82A79e50F4AC44102B';
    it('the pinned hashes are the hashes of the real code', () => {
        assert.equal(
            keccak256(MSCO_130),
            MULTISEND_CALL_ONLY_CODEHASH['1.3.0'],
        );
        assert.equal(
            keccak256(MSCO_141),
            MULTISEND_CALL_ONLY_CODEHASH['1.4.1'],
        );
    });
    it('picks the first candidate with code, and requires its code hash off a local node', () => {
        assert.deepEqual(
            chooseMultiSendCallOnly(
                '1.3.0',
                [
                    { address: a, code: '0x' },
                    { address: b, code: MSCO_130 },
                ],
                8453n,
            ),
            { address: b },
        );
        assert.match(
            chooseMultiSendCallOnly(
                '1.3.0',
                [{ address: a, code: '0x' }],
                8453n,
            ).error ?? '',
            /no MultiSendCallOnly for Safe 1.3.0 has code/,
        );
    });
    it('an override (or any candidate) with other code is refused on Base and XDC, and a wrong version too', () => {
        const other = '0x6080604052';
        for (const chainId of [8453n, 50n])
            assert.match(
                chooseMultiSendCallOnly(
                    '1.3.0',
                    [{ address: a, code: other }],
                    chainId,
                ).error ?? '',
                /is not MultiSendCallOnly 1.3.0: runtime code hash/,
            );
        assert.match(
            chooseMultiSendCallOnly(
                '1.3.0',
                [{ address: a, code: MSCO_141 }],
                8453n,
            ).error ?? '',
            /is not MultiSendCallOnly 1.3.0/,
        );
        assert.match(
            chooseMultiSendCallOnly(
                '9.9.9',
                [{ address: a, code: MSCO_130 }],
                8453n,
            ).error ?? '',
            /no pinned MultiSendCallOnly code for Safe 9.9.9/,
        );
    });
    it('a local development node accepts any code (no Safe deployments there)', () => {
        for (const chainId of LOCAL_CHAIN_IDS)
            assert.deepEqual(
                chooseMultiSendCallOnly(
                    '1.3.0',
                    [{ address: a, code: '0x6080604052' }],
                    chainId,
                ),
                { address: a },
            );
    });
});

describe('upgrade batch: Safe execution encoding', () => {
    it('MultiSend payload is the Transaction Builder packing', () => {
        const txs = [
            { to: addr(1), value: '0', data: '0xabcdef' },
            { to: addr(2), value: '5', data: '0x' },
        ];
        const p = multiSendPayload(txs);
        const one = (to: string, value: bigint, data: string) =>
            '00' +
            to.slice(2).toLowerCase() +
            value.toString(16).padStart(64, '0') +
            ((data.length - 2) / 2).toString(16).padStart(64, '0') +
            data.slice(2);
        assert.equal(
            p,
            '0x' + one(addr(1), 0n, '0xabcdef') + one(addr(2), 5n, '0x'),
        );
        assert.equal(
            new Interface(['function multiSend(bytes)']).decodeFunctionData(
                'multiSend',
                multiSendCalldata(p),
            )[0],
            p,
        );
    });

    it('safeTxHash equals the EIP-712 SafeTx hash (independent derivation), DELEGATECALL and CALL', () => {
        const input = {
            chainId: 8453n,
            safe: addr(1),
            to: addr(60),
            data: '0x8d80ff0a00',
            nonce: 42n,
        };
        const eip712 = (operation: number) =>
            TypedDataEncoder.hash(
                { chainId: input.chainId, verifyingContract: input.safe },
                {
                    SafeTx: [
                        { name: 'to', type: 'address' },
                        { name: 'value', type: 'uint256' },
                        { name: 'data', type: 'bytes' },
                        { name: 'operation', type: 'uint8' },
                        { name: 'safeTxGas', type: 'uint256' },
                        { name: 'baseGas', type: 'uint256' },
                        { name: 'gasPrice', type: 'uint256' },
                        { name: 'gasToken', type: 'address' },
                        { name: 'refundReceiver', type: 'address' },
                        { name: 'nonce', type: 'uint256' },
                    ],
                },
                {
                    to: input.to,
                    value: 0,
                    data: input.data,
                    operation,
                    safeTxGas: 0,
                    baseGas: 0,
                    gasPrice: 0,
                    gasToken: '0x0000000000000000000000000000000000000000',
                    refundReceiver:
                        '0x0000000000000000000000000000000000000000',
                    nonce: input.nonce,
                },
            );
        const expected = eip712(1);
        assert.equal(safeTxHash(input), expected);
        assert.equal(safeTxHash({ ...input, operation: 1 }), expected);
        assert.notEqual(safeTxHash({ ...input, nonce: 43n }), expected);
        assert.equal(safeTxHash({ ...input, operation: 0 }), eip712(0));
        assert.notEqual(eip712(0), expected);
    });

    it('approved-hash signatures: r = owner, s = 0, v = 1, sorted by owner', () => {
        const [a, b] = [addr(3), addr(4)].sort((x, y) =>
            BigInt(x) < BigInt(y) ? -1 : 1,
        );
        const sig = approvedHashSignatures([b, a]);
        assert.equal(sig.length, 2 + 2 * 65 * 2);
        assert.equal(
            sig.slice(2, 66),
            a.slice(2).toLowerCase().padStart(64, '0'),
        );
        assert.equal(sig.slice(66, 130), '0'.repeat(64));
        assert.equal(sig.slice(130, 132), '01');
        assert.equal(
            sig.slice(132, 196),
            b.slice(2).toLowerCase().padStart(64, '0'),
        );
    });
});

describe('upgrade batch: deployed contracts against 18bc1c4', () => {
    const baseline = JSON.parse(
        fs.readFileSync(
            path.join(ROOT, 'test/bytecode-baseline/18bc1c4.json'),
            'utf8',
        ),
    );
    const current = artifactCodeHashes(ROOT);

    it('every deployed contract whose code changed is upgraded on its chain; the rest is on the unchanged list', () => {
        assert.deepEqual(checkDeployedCoverage('full', baseline, current), []);
        assert.deepEqual(checkDeployedCoverage('lite', baseline, current), []);
        // the merged batch changes FeeManager (Base) and KSULockingLite (XDC): both upgraded
        assert.notEqual(
            baseline[CONTRACTS.FeeManager],
            current[CONTRACTS.FeeManager],
        );
        assert.notEqual(
            baseline[CONTRACTS.KSULockingLite],
            current[CONTRACTS.KSULockingLite],
        );
        assert.ok(upgradeTargets('full').some((t) => t.key === 'FeeManager'));
        assert.ok(
            upgradeTargets('lite').some(
                (t) =>
                    t.key === 'KSULocking' &&
                    t.contract === CONTRACTS.KSULockingLite,
            ),
        );
        assert.ok(UNCHANGED_DEPLOYED.lite.includes('FeeManager'));
    });

    it('the deployed-contract list is exactly the contracts of each address book', () => {
        for (const [network, variant] of [
            ['base', 'full'],
            ['xdc', 'lite'],
            ['xdc-usdc', 'lite'],
        ] as const) {
            const book = JSON.parse(
                fs.readFileSync(
                    path.join(ROOT, `.openzeppelin/${network}-addresses.json`),
                    'utf8',
                ),
            );
            const inBook = Object.entries(book)
                .filter(
                    ([k, v]) =>
                        k !== 'USDC' &&
                        typeof v === 'object' &&
                        v !== null &&
                        'address' in (v as object),
                )
                .map(([k]) => k)
                .sort();
            const listed = Object.entries(DEPLOYED_CONTRACTS)
                .filter(([, c]) => c[variant])
                .map(([k]) => k)
                .sort();
            assert.deepEqual(listed, inBook, network);
        }
    });

    it('a changed contract missing from the targets fails, and so does an unchanged one that is upgraded', () => {
        const fqn = DEPLOYED_CONTRACTS.Swapper.full!;
        assert.match(
            checkDeployedCoverage('full', baseline, {
                ...current,
                [fqn]: '0x' + '00'.repeat(32),
            }).join(),
            /Swapper .* changed since 18bc1c4 but is not upgraded/,
        );
        const fm = CONTRACTS.FeeManager;
        assert.match(
            checkDeployedCoverage(
                'full',
                { ...baseline, [fm]: current[fm] },
                current,
            ).join(),
            /FeeManager did not change but is upgraded/,
        );
        const kyc = DEPLOYED_CONTRACTS.KasuKycSigner.full!;
        assert.match(
            checkDeployedCoverage('lite', baseline, {
                ...current,
                [kyc]: '0x' + '11'.repeat(32),
            }).join(),
            /KasuKycSigner changed but is not upgradeable/,
        );
    });

    it('Base FeeManager: plain upgrade right after KSULocking, constructor from the book', () => {
        const inputs = fixture('full');
        const steps = buildSteps(inputs);
        const i = ids(steps).indexOf('upgrade:FeeManager');
        assert.equal(ids(steps)[i - 1], 'upgrade:KSULocking');
        const tx = encodeSteps([steps[i]])[0];
        const call = new Interface(abiOf('ProxyAdmin')).decodeFunctionData(
            'upgradeAndCall',
            tx.data,
        );
        assert.deepEqual(
            [call[0], call[1], call[2]],
            [
                inputs.addresses.feeManager,
                inputs.implementations.FeeManager,
                '0x',
            ],
        );
        // Lite: the KSULockingLite probe answers only on the new code
        const lite = buildProbes(fixture('lite')).find((p) =>
            p.label.startsWith('KSULockingLite.canDistributeFees'),
        )!;
        assert.equal(lite.target, fixture('lite').addresses.ksuLocking);
        assert.equal(
            lite.data,
            new Interface(abiOf(CONTRACTS.KSULockingLite)).encodeFunctionData(
                'canDistributeFees',
            ),
        );
    });
});
