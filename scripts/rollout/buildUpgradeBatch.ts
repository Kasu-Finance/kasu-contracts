/**
 * Builds the 2026-11 upgrade batch of one deployment as a Safe Transaction Builder JSON plus a human-readable summary.
 * Run through the per-chain entry points (`buildBaseBatch.ts`, `buildXdcAuddBatch.ts`, `buildXdcUsdcBatch.ts`).
 *
 * Reads live state at run time from the network hardhat was started with (the RPC URL comes from the environment
 * through `hardhat.config.ts`; it is never printed and no `.env*` file is read here). Deploys nothing: implementation
 * addresses come from `out/<network>-implementations.json`, written by `deployImplementations.ts`.
 *
 * Refuses to write anything unless every off-chain gate passes:
 *  - the network is the expected deployment and variant; every implementation is the right contract as compiled here
 *    and embeds exactly the constructor-fixed addresses of the address book (and of the live implementation);
 *  - the Safe owns every ProxyAdmin and beacon; the initializer versions are the ones the batch expects;
 *  - the contracts the batch does not upgrade are the source compiled here (or acknowledged);
 *  - the active-tranche snapshot is consistent (K-1 checks), fixed term custody covers the live locks, the global
 *    performance fee is within the cap, the guard's pre-check passes against the live chain now;
 *  - Base: the system is paused, KASU has no code yet, KSULocking holds the old KSU and never ran the new code (the
 *    token switch needs that, nothing else: no lock is listed or closed), the share return equals the live excess of
 *    its tranche and is backed (held, locked and pending-withdrawal shares included), the price-fix batch already ran
 *    (KsuPrice is `KsuPriceManual` at initializer version 1, price in range, no holder of the setter role), and this
 *    epoch's price snapshot, if taken, is that price (D-1).
 * The on-chain guard repeats the state gates at execution, as the first and last calls of the batch.
 */
import hre from 'hardhat';
import { getChainConfig } from '../_config/chains';
import { EXPECTED_KASU_ADDRESS } from '../_utils/kasuCreate3';
import {
    collectActiveTrancheSnapshot,
    fail,
    getLogsChunked,
    slotAddress,
} from '../recovery/k1/chainReads';
import {
    buildMigrationArg,
    checkTranche,
    enabledFromFeeLogs,
    staleFeeRecipients,
} from '../recovery/k1/repairBatchLib';
import {
    bonusAllowanceReport,
    bookAddress,
    checkImplementation,
    checkPriceFixed,
    checkUnchanged,
    deploymentAddresses,
    fixedTermCustody,
    fixedTermLockLoad,
    implementationContext,
    initializerVersion,
    jsonWithBigints,
    liveImplementation,
    loadBook,
    loadImplementations,
    pendingWithdrawalShares,
    safeInfo,
    upgradeAdmins,
    writeOut,
} from './chainState';
import {
    BatchInputs,
    BatchPart,
    buildSteps,
    checkSplit,
    checkInitializerVersions,
    checkOrder,
    deploymentArg,
    DEPLOYMENTS,
    encodeCall,
    FullInputs,
    holdersAfterMigration,
    MAX_PERFORMANCE_FEE,
    multiSendCalldata,
    multiSendPayload,
    POOL_ROLES,
    renderSummary,
    RoleCheck,
    safeBatchJson,
    safeTxHash,
    SigningInfo,
    splitSteps,
    Step,
    unregisteredExternalTVL,
    upgradeTargets,
    UpgradeKey,
    validateInputs,
    Variant,
    KSU_LOCKING_SLOTS,
    mainBatchSnapshotError,
} from './upgradeBatchLib';

const list = (name: string) =>
    (process.env[name] ?? '')
        .split(',')
        .map((s) => s.trim())
        .filter(Boolean);

export async function buildUpgradeBatch(
    expectedNetwork: keyof typeof DEPLOYMENTS & string,
): Promise<BatchInputs> {
    const { ethers } = hre;
    const network = hre.network.name;
    if (network !== expectedNetwork)
        fail(`this builder is for ${expectedNetwork}, hardhat runs ${network}`);
    const deployment = DEPLOYMENTS[network];
    const variant: Variant = deployment.variant;
    const chain = getChainConfig(network);
    if (chain.deploymentMode !== variant)
        fail(
            `chains.ts says ${network} is ${chain.deploymentMode}, expected ${variant}`,
        );
    const provider = ethers.provider;
    const chainId = (await provider.getNetwork()).chainId;
    if (Number(chainId) !== chain.chainId)
        fail(`connected to chain ${chainId}, expected ${chain.chainId}`);
    const block = await provider.getBlockNumber();
    const safe = chain.kasuMultisig;
    const book = loadBook(network);
    const startBlock = Number(book.startBlock ?? 0);
    const addresses = deploymentAddresses(book, variant);
    const implFile = loadImplementations(network, variant);
    const impl = implFile.implementations;
    const errors: string[] = [];
    /** Facts the owner must see in the summary (no gate; decisions or information). */
    const facts: string[] = [];
    const split = process.env.ROLLOUT_SPLIT === '1';
    if (split && variant !== 'full')
        fail('ROLLOUT_SPLIT is for the Base batch only');
    const blockTimestamp = (await provider.getBlock(block))!.timestamp;

    // --- deployment: the controller says it is paused only on Base (the pause is a separate, earlier transaction)
    const controller = new ethers.Contract(
        addresses.controller,
        [
            'function paused() view returns (bool)',
            'function hasLendingPoolRole(address,bytes32,address) view returns (bool)',
        ],
        provider,
    );
    const paused: boolean = await controller.paused();
    if (variant === 'full' && !paused)
        errors.push(
            'Base must be paused before the batch (PRELIMINARY=pause scripts/rollout/buildPreliminaries.ts first)',
        );
    if (variant === 'lite' && paused)
        errors.push(
            `${network} is paused: the Lite batch expects a running system`,
        );

    // --- Base inputs: KASU, launch price, price setter, share return
    let full: FullInputs | undefined;
    if (variant === 'full') {
        const kasu = implFile.kasu ?? EXPECTED_KASU_ADDRESS;
        if (kasu.toLowerCase() !== EXPECTED_KASU_ADDRESS.toLowerCase())
            errors.push(
                `implementations file KASU ${kasu} is not the pinned ${EXPECTED_KASU_ADDRESS}`,
            );
        if ((await provider.getCode(kasu)) !== '0x')
            errors.push(
                'KASU already has code: the batch is built for the order "batch first, then KASU"',
            );
        // the price contract must already be fixed (price-fix batch first): the batch only re-checks it
        const priceFixed = await checkPriceFixed({
            book,
            controller: addresses.controller,
            fromBlock: startBlock,
            toBlock: block,
        });
        errors.push(...priceFixed.errors);
        // D-1: this epoch's price snapshot, if taken, must be the price (it prices every loyalty level of the epoch and
        // cannot be retaken); the guard's post-check repeats this at execution
        const snapSv = new ethers.Contract(
            addresses.systemVariables,
            [
                'function ksuEpochTokenPrice() view returns (uint256)',
                'function priceUpdateEpoch() view returns (uint256)',
                'function currentEpochNumber() view returns (uint256)',
                'function nextEpochStartTimestamp() view returns (uint256)',
            ],
            provider,
        );
        const snapshotIssue = mainBatchSnapshotError({
            currentEpoch: BigInt(await snapSv.currentEpochNumber()),
            priceUpdateEpoch: BigInt(await snapSv.priceUpdateEpoch()),
            ksuEpochTokenPrice: BigInt(await snapSv.ksuEpochTokenPrice()),
            nextEpochStart: BigInt(await snapSv.nextEpochStartTimestamp()),
            price: priceFixed.price,
        });
        if (snapshotIssue) errors.push(snapshotIssue);
        // L-TS1: the junior-tranche rKSU right is checked only at request time, so with the flag on a junior request
        // made on the old rKSU would still be accepted after the token switch
        const juniorOnlyWithRksu: boolean = await new ethers.Contract(
            addresses.systemVariables,
            [
                'function userCanOnlyDepositToJuniorTrancheWhenHeHasRKSU() view returns (bool)',
            ],
            provider,
        ).userCanOnlyDepositToJuniorTrancheWhenHeHasRKSU();
        if (juniorOnlyWithRksu)
            errors.push(
                'the junior-tranche rKSU rule is on: junior requests made on the old rKSU would be accepted after the ' +
                    'switch. Force-cancel those requests in the preliminary batch, or switch the rule off, and rebuild',
            );
        else
            facts.push(
                'junior-tranche rKSU rule off: no request depends on the old rKSU',
            );
        facts.push(
            `KSU price ${priceFixed.price} (KsuPriceManual, fixed by the price-fix batch); no account holds ` +
                'ROLE_KSU_PRICE_SETTER. The post-check requires the build-time price: a Kasu multisig reset before ' +
                'execution reverts the batch (rebuild then).',
        );
        const sr =
            implFile.shareReturn ??
            fail('implementations file has no share return');
        // S-lockswitch: the switch is one call of constant cost; it needs the old token in place and a proxy that never
        // ran the new code (`lastActivatedDay` unset). Open locks are not read: they cannot change the batch.
        const oldKsuAddress = ethers.getAddress(bookAddress(book, 'KSU'));
        const lockingToken = slotAddress(
            await provider.getStorage(
                addresses.ksuLocking!,
                KSU_LOCKING_SLOTS.ksuToken,
            ),
        );
        if (lockingToken.toLowerCase() !== oldKsuAddress.toLowerCase())
            errors.push(
                `KSULocking holds token ${lockingToken}, not the old KSU ${oldKsuAddress}`,
            );
        const lastActivatedDay = BigInt(
            await provider.getStorage(
                addresses.ksuLocking!,
                KSU_LOCKING_SLOTS.lastActivatedDay,
            ),
        );
        if (lastActivatedDay !== 0n)
            errors.push(
                `KSULocking.lastActivatedDay slot is ${lastActivatedDay}: the proxy already ran the new code, migrateKsuToken would revert`,
            );
        const locking = new ethers.Contract(
            addresses.ksuLocking!,
            [
                'function totalSupply() view returns (uint256)',
                'function eligibleRKSUForFees() view returns (uint256)',
            ],
            provider,
        );
        facts.push(
            `rKSU supply before the switch ${await locking.totalSupply()}, eligible for fees ` +
                `${await locking.eligibleRKSUForFees()}: both count for nothing after it (post-check: 0).`,
        );
        // S-rewards: rewards credited before the switch are not carried over (the new code never reads them); old KSU
        // left in these contracts is stranded
        const oldKsu = new ethers.Contract(
            bookAddress(book, 'KSU'),
            ['function balanceOf(address) view returns (uint256)'],
            provider,
        );
        const ulr = new ethers.Contract(
            addresses.userLoyaltyRewards,
            ['function totalUnclaimedRewards() view returns (uint256)'],
            provider,
        );
        const lockingOld = BigInt(
            await oldKsu.balanceOf(addresses.ksuLocking!),
        );
        facts.push(
            `UserLoyaltyRewards.totalUnclaimedRewards before the batch = ${await ulr.totalUnclaimedRewards()} (old-KSU credits: ` +
                'not carried over, never claimable after the switch; the post-check requires the claimable total to be 0).',
            `old KSU held by UserLoyaltyRewards: ${await oldKsu.balanceOf(
                addresses.userLoyaltyRewards,
            )} (stranded: no withdraw function)`,
            `old KSU held by KSULockBonus: ${await oldKsu.balanceOf(
                addresses.ksuLockBonus!,
            )} (stranded: the new code pays only in KASU)`,
            `old KSU held by KSULocking: ${lockingOld}; it stays there and pays out legacy locks (old token only) to their ` +
                'owners on unlock',
        );
        full = {
            kasu,
            ksuPrice: priceFixed.price,
            oldKsu: oldKsuAddress,
            shareReturn: {
                lender: ethers.getAddress(sr.lender),
                tranche: ethers.getAddress(sr.tranche),
                amount: BigInt(sr.amount),
            },
        };
    }
    const ctx = implementationContext(
        network,
        book,
        full ? { kasu: full.kasu, shareReturn: full.shareReturn } : {},
    );

    // --- implementations: right contract, right immutables, not live yet
    for (const t of upgradeTargets(variant)) {
        const live = await liveImplementation(bookAddress(book, t.key), t.kind);
        errors.push(
            ...(await checkImplementation({
                variant,
                key: t.key,
                impl: impl[t.key]!,
                live,
                ctx,
            })),
        );
    }
    errors.push(
        ...(await checkImplementation({
            variant,
            key: 'UpgradeBatchGuard',
            impl: impl.UpgradeBatchGuard!,
            ctx,
        })),
    );
    if (full) {
        const live = await liveImplementation(
            addresses.fixedTermDeposit,
            'proxy',
        );
        errors.push(
            ...(await checkImplementation({
                variant,
                key: 'FixedTermDepositShareReturn',
                impl: impl.FixedTermDepositShareReturn!,
                live,
                ctx,
            })),
        );
    }
    errors.push(
        ...(await checkUnchanged(
            variant,
            book,
            list('ACK_UNCHANGED_MISMATCH'),
        )),
    );

    // --- ownership and initializer versions
    const admins = await upgradeAdmins(variant, book, safe);
    errors.push(...admins.errors);
    const versions: Partial<Record<UpgradeKey, number>> = {};
    for (const t of upgradeTargets(variant))
        if (t.kind === 'proxy' && t.versionsBefore)
            versions[t.key] = await initializerVersion(
                bookAddress(book, t.key),
            );
    errors.push(...checkInitializerVersions(variant, versions, 'before'));
    if (versions.KSULockBonus === 1) {
        const report = await bonusAllowanceReport(
            addresses.ksuLockBonus!,
            startBlock,
            block,
        );
        console.log(
            `KSULockBonus is at initializer version 1 (the old initializer ran):\n  ${report.join(
                '\n  ',
            )}`,
        );
        facts.push(
            'KSULockBonus was initialized by the old code (version 1):',
            ...report.map((r) => `  ${r}`),
        );
    }

    // --- snapshot (K-1 reads and checks)
    const collected = await collectActiveTrancheSnapshot({
        network,
        factory: bookAddress(book, 'LendingPoolFactory'),
        lendingPoolManager: addresses.lendingPoolManager,
        startBlock,
        blockNumber: block,
    });
    errors.push(...collected.errors);
    for (const c of collected.trancheChecks) errors.push(...checkTranche(c));
    const snapshot = collected.snapshot;
    const pools = snapshot.pools.map((p) => p.lendingPool);
    writeOut(
        `${network}-active-tranches.json`,
        JSON.stringify(snapshot, null, 2),
    );

    // --- fees: no share of fees to lockers through the batch (the guard checks it first and last too)
    const rates = new ethers.Contract(
        addresses.systemVariables,
        ['function feeRates() view returns (uint256, uint256)'],
        provider,
    );
    const [ecosystemFeeRate] = await rates.feeRates();
    if (BigInt(ecosystemFeeRate) !== 0n)
        errors.push(
            `SystemVariables ecosystem fee rate is ${ecosystemFeeRate}, must be 0 for the batch`,
        );
    const sv = new ethers.Contract(
        addresses.systemVariables,
        ['function performanceFee() view returns (uint256)'],
        provider,
    );
    const globalFee = BigInt(await sv.performanceFee());
    if (globalFee > MAX_PERFORMANCE_FEE)
        errors.push(
            `global performance fee ${globalFee} above ${MAX_PERFORMANCE_FEE}`,
        );

    // --- fixed term custody: Σ live locks <= balance everywhere; exact where nothing is orphaned
    const custody = await fixedTermCustody(
        addresses.fixedTermDeposit,
        snapshot.pools,
    );
    const exactCustodyTranches: string[] = [];
    for (const [tranche, c] of custody.perTranche) {
        if (c.balance < c.locked)
            errors.push(
                `fixed term custody of ${tranche} is ${c.balance}, below the locks ${c.locked}`,
            );
        const excess = c.balance - c.locked;
        const returned =
            full && full.shareReturn.tranche.toLowerCase() === tranche
                ? full.shareReturn.amount
                : 0n;
        if (returned > 0n && returned !== excess)
            errors.push(
                `share return ${returned} differs from the live excess ${excess} of its tranche`,
            );
        if (excess === 0n || returned === excess)
            exactCustodyTranches.push(ethers.getAddress(tranche));
        else if (variant === 'lite' || returned === 0n)
            console.log(
                `note: ${tranche} holds ${excess} fixed term shares above its locks (left as is; not exact-checked)`,
            );
    }
    // the share return's own post-condition, checked now: the returned shares must be the lender's beneficial position
    if (full) {
        const sr = full.shareReturn;
        const t = new ethers.Contract(
            sr.tranche,
            [
                'function userActiveShares(address) view returns (uint256)',
                'function balanceOf(address) view returns (uint256)',
            ],
            provider,
        );
        const active = BigInt(await t.userActiveShares(sr.lender));
        const held = BigInt(await t.balanceOf(sr.lender));
        // L-SR1: shares the lender has in open withdrawal requests sit in the pending pool, still its own
        const pendingWithdrawal = await pendingWithdrawalShares(
            sr.tranche,
            sr.lender,
        );
        const lenderLocked = custody.locks
            .filter(
                (l) =>
                    l.tranche.toLowerCase() === sr.tranche.toLowerCase() &&
                    l.user.toLowerCase() === sr.lender.toLowerCase(),
            )
            .reduce((n, l) => n + l.shares, 0n);
        const needed =
            held + sr.amount + lenderLocked + pendingWithdrawal.shares;
        const parts = `held ${held} + returned ${sr.amount} + locked ${lenderLocked} + in withdrawal requests ${pendingWithdrawal.shares} (${pendingWithdrawal.ids.length} wNFT)`;
        if (active < needed)
            errors.push(
                `share return not backed: the lender's active shares ${active} < ${parts}` +
                    ' (returnOrphanedShares would revert ShareReturnNotBacked)',
            );
        else
            facts.push(
                `share return backed: the lender's active shares ${active} cover ${parts}`,
            );
    }
    // L-G5: the guard and the share return read every live lock in the batch; who can add locks before execution
    const lockLoad = await fixedTermLockLoad(
        addresses.fixedTermDeposit,
        snapshot.pools.map((p) => p.lendingPool),
    );
    facts.push(
        `fixed term locks the batch reads: ${lockLoad.totalLocks} in total (${
            lockLoad.pools
                .filter((p) => p.locks > 0)
                .map((p) => `${p.lendingPool}: ${p.locks}`)
                .join(', ') || 'none'
        }); configurations open to every lender: ${
            lockLoad.openConfigs.join(', ') || 'none'
        }` +
            (variant === 'full'
                ? ' (no lock can be added while the system is paused)'
                : ' (the system is not paused: locks can still be added until execution; rehearse at the latest block)'),
    );

    // locks taken this epoch: listed for the operator, who acknowledges exactly this list
    const svEpoch = new ethers.Contract(
        addresses.systemVariables,
        ['function currentEpochNumber() view returns (uint256)'],
        provider,
    );
    const epoch = BigInt(await svEpoch.currentEpochNumber());
    const fresh = custody.locks
        .filter((l) => l.epochLockNumber === epoch)
        .map((l) => `${l.lendingPool}:${l.id}`);
    const ackFresh = list('ACK_CURRENT_EPOCH_LOCKS');
    if (fresh.sort().join() !== ackFresh.sort().join())
        errors.push(
            `fixed term locks taken in epoch ${epoch}: [${fresh.join(
                ', ',
            )}]; acknowledge exactly this list in ACK_CURRENT_EPOCH_LOCKS`,
        );
    facts.push(
        fresh.length
            ? `fixed term locks taken in the current epoch ${epoch}, paid from the next epoch instead: ${fresh.join(
                  ', ',
              )}`
            : `no fixed term lock was taken in the current epoch ${epoch}`,
    );

    // fixed term tranches must keep a non-zero minimum deposit (or be acknowledged)
    const ackZeroMin = list('ACK_ZERO_MIN_TRANCHES').map((t) =>
        t.toLowerCase(),
    );
    const ftTranches = new Set(
        custody.locks.map((l) => l.tranche.toLowerCase()),
    );
    for (const p of snapshot.pools) {
        const lp = new ethers.Contract(
            p.lendingPool,
            [
                'function trancheConfigurationDepositLimits(address) view returns (uint256,uint256)',
            ],
            provider,
        );
        for (const t of p.tranches) {
            if (!ftTranches.has(t.toLowerCase())) continue;
            const [min] = await lp.trancheConfigurationDepositLimits(t);
            if (BigInt(min) === 0n && !ackZeroMin.includes(t.toLowerCase()))
                errors.push(
                    `fixed term tranche ${t} has a zero minimum deposit (acknowledge in ACK_ZERO_MIN_TRANCHES)`,
                );
        }
    }

    // --- external TVL: holders that are not registered pools are cleared in the batch
    const tvlAbi = [
        'event ExternalTVLSet(address indexed pool, uint256 oldAmount, uint256 newAmount)',
        'function totalSupply(uint256) view returns (uint256)',
        'function totalSupply() view returns (uint256)',
    ];
    const tvlIface = new ethers.Interface(tvlAbi);
    const tvlPools = [
        ...new Set(
            (
                await getLogsChunked(
                    {
                        address: addresses.externalTVL,
                        topics: [
                            tvlIface.getEvent('ExternalTVLSet')!.topicHash,
                        ],
                    },
                    startBlock,
                    block,
                )
            ).map((l) => slotAddress(l.topics[1])),
        ),
    ];
    const tvl = new ethers.Contract(addresses.externalTVL, tvlAbi, provider);
    const balances = [];
    for (const p of tvlPools)
        balances.push({
            pool: p,
            amount: BigInt(await tvl['totalSupply(uint256)'](BigInt(p))),
        });
    const tvlClears = unregisteredExternalTVL(balances, pools);
    // every unit of supply is accounted for by a logged holder (registered pools are read even without a log)
    let accounted = balances.reduce((n, b) => n + b.amount, 0n);
    for (const p of pools)
        if (!tvlPools.some((x) => x.toLowerCase() === p.toLowerCase()))
            accounted += BigInt(await tvl['totalSupply(uint256)'](BigInt(p)));
    const tvlSupply = BigInt(await tvl['totalSupply()']());
    if (accounted !== tvlSupply)
        errors.push(
            `external TVL supply ${tvlSupply} is not the sum over its holders ${accounted}`,
        );

    // --- pool roles that hold today must still hold after the registry is set
    // every (pool, role, account) ever granted that still holds now (revoked and renounced grants drop out here)
    const roleIface = new ethers.Interface([
        'event LendingPoolRoleGranted(address indexed lendingPool, bytes32 indexed role, address indexed account)',
    ]);
    const granted = await getLogsChunked(
        {
            address: addresses.controller,
            topics: [roleIface.getEvent('LendingPoolRoleGranted')!.topicHash],
        },
        startBlock,
        block,
    );
    const knownRoles = new Set(Object.values(POOL_ROLES));
    const registered = new Set(pools.map((p) => p.toLowerCase()));
    const roleChecks: RoleCheck[] = [];
    const seenRoles = new Set<string>();
    for (const l of granted) {
        const lendingPool = slotAddress(l.topics[1]);
        const role = l.topics[2];
        const account = slotAddress(l.topics[3]);
        const key = `${lendingPool}:${role}:${account}`.toLowerCase();
        if (
            seenRoles.has(key) ||
            !registered.has(lendingPool.toLowerCase()) ||
            !knownRoles.has(role)
        )
            continue;
        seenRoles.add(key);
        if (await controller.hasLendingPoolRole(lendingPool, role, account))
            roleChecks.push({ lendingPool, role, account });
    }
    if (roleChecks.length === 0)
        errors.push('no pool role found to re-check after the registry is set');

    // --- Base: fee recipients left enabled by the retired counter
    let staleFeeUsers: string[] = [];
    if (full) {
        const lockingAbi = [
            'event FeesEnabledForUser(address indexed user)',
            'event FeesDisabledForUser(address indexed user)',
        ];
        const iface = new ethers.Interface(lockingAbi);
        const en = iface.getEvent('FeesEnabledForUser')!.topicHash;
        const dis = iface.getEvent('FeesDisabledForUser')!.topicHash;
        const logs = (
            await getLogsChunked(
                { address: addresses.ksuLocking!, topics: [[en, dis] as any] },
                startBlock,
                block,
            )
        ).sort((a, b) => a.blockNumber - b.blockNumber || a.index - b.index);
        staleFeeUsers = staleFeeRecipients(
            enabledFromFeeLogs(
                logs.map((l) => ({
                    user: slotAddress(l.topics[1]),
                    enabled: l.topics[0] === en,
                })),
            ),
            snapshot.pairs.map((p) => p.user),
        );
    }

    const inputs: BatchInputs = {
        network,
        variant,
        safe,
        chainId,
        block,
        addresses,
        proxyAdmins: admins.proxyAdmins,
        implementations: impl,
        pools,
        migration: buildMigrationArg(snapshot),
        holdersAfter: holdersAfterMigration(snapshot),
        exactCustodyTranches,
        staleFeeUsers,
        roleChecks,
        tvlClears,
        globalFee,
        full,
    };
    errors.push(...validateInputs(inputs));
    let parts: { part: BatchPart; steps: Step[] }[];
    if (split) {
        try {
            const { part1, part2 } = splitSteps(inputs);
            parts = [
                { part: 'part1', steps: part1 },
                { part: 'part2', steps: part2 },
            ];
            errors.push(...checkSplit(part1, part2));
        } catch (e) {
            fail((e as Error).message);
        }
    } else {
        parts = [{ part: 'all', steps: buildSteps(inputs) }];
        errors.push(...checkOrder(parts[0].steps, variant));
    }

    // --- the guard's pre-check against the live chain now (it runs again as the first call of the batch)
    try {
        await provider.call({
            to: impl.UpgradeBatchGuard!,
            data: encodeCall('checkBefore', [
                deploymentArg(inputs),
                variant === 'full',
            ]),
        });
    } catch (e) {
        errors.push(
            `the guard pre-check fails on the live chain now: ${
                (e as Error).message.split('\n')[0]
            }`,
        );
    }

    if (errors.length)
        fail(`refusing to write the batch:\n  - ${errors.join('\n  - ')}`);

    // createdAt from the block, so two runs at one block write byte-identical files
    const createdAt = blockTimestamp * 1000;
    const notes: string[] = [];
    if (variant === 'lite')
        notes.push(
            'No pause, no KASU wiring and no share return on Lite. KsuPrice and FeeManager (Lite code) are not touched; ' +
                'KSULocking (Lite code) and KSULockBonus are upgraded with no initializer call.',
        );
    // hashes the signers compare on their devices (S3): MultiSend payload and safeTxHash for the nonce to be used
    const info = await safeInfo(safe);
    const firstNonce =
        process.env.SAFE_NONCE !== undefined
            ? BigInt(process.env.SAFE_NONCE)
            : info.nonce;
    const signed = parts.map((p, i) => {
        const txs = safeBatchJson(
            inputs,
            p.steps,
            createdAt,
            p.part,
        ).transactions;
        const payload = multiSendPayload(txs);
        const data = multiSendCalldata(payload);
        const nonce = firstNonce + BigInt(i);
        const signing: SigningInfo = {
            part: p.part,
            multiSendCallOnly: info.multiSendCallOnly,
            safeVersion: info.version,
            nonce,
            payloadHash: ethers.keccak256(payload),
            safeTxHash: safeTxHash({
                chainId,
                safe,
                to: info.multiSendCallOnly,
                data,
                nonce,
            }),
        };
        return { ...p, signing };
    });
    const base = `${network}-upgrade-batch`;
    const batchFiles: string[] = [];
    for (const p of signed) {
        const name =
            p.part === 'all'
                ? `${base}.safe.json`
                : `${base}.${p.part}.safe.json`;
        batchFiles.push(name);
        writeOut(
            name,
            JSON.stringify(
                safeBatchJson(inputs, p.steps, createdAt, p.part),
                null,
                2,
            ),
        );
        console.log(
            `wrote ${name} (${p.steps.length} calls): safeTxHash ${p.signing.safeTxHash} at nonce ${p.signing.nonce}`,
        );
    }
    const summaryFile = writeOut(
        `${base}.summary.txt`,
        renderSummary(inputs, signed, { notes, facts }),
    );
    writeOut(
        `${base}.inputs.json`,
        jsonWithBigints({
            ...inputs,
            createdAt,
            batchFiles,
            signing: signed.map((p) => p.signing),
        }),
    );
    console.log(`wrote ${summaryFile}`);
    return inputs;
}
