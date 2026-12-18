/**
 * Builds and verifies the Safe batch for the active-tranche fix (K-1): one Safe Transaction Builder JSON per chain,
 * executed by the Kasu multisig, which owns the UserManager ProxyAdmin and the LendingPoolTranche beacon.
 *
 *   1. UpgradeableBeacon(LendingPoolTranche).upgradeTo(NEW_TRANCHE_IMPL)
 *   2. ProxyAdmin.upgradeAndCall(UserManager proxy, NEW_USER_MANAGER_IMPL, migrateActiveTranches(pools))
 *   3. UserManager.syncUserFees(user) for every user whose KSU fees the retired counter left enabled (Base only)
 *
 * Step 2 is atomic in the contract: `migrateActiveTranches` (proxy-admin only, once) syncs every entry through
 * `LendingPoolTranche.syncTrancheUser` (records a holder in UserManager and re-lists it in the tranche users array;
 * removes a listed user without shares) and reverts the upgrade unless, at execution, each tranche's holders add up
 * to its total supply and the users array holds exactly those holders. A snapshot that went stale between signing
 * and execution therefore reverts the whole batch instead of leaving a holder unrecorded. Step 1 must come first:
 * the migration calls the new tranche code. Rollout rules: `docs/batch-2026-11/S-k1.md`.
 *
 * The snapshot is generated here, at the current block, and never committed: pools from the factory's `PoolCreated`
 * events, tranches from `lendingPoolTranches()`, and per tranche the candidates from its `Deposit` events (the only
 * way to gain active shares) plus its users array read from storage. Candidates with active shares are the holders;
 * listed candidates without shares are given to the migration for removal. The snapshot and the batch are written
 * to `scripts/recovery/k1/out/` (gitignored: they list lender addresses and positions).
 *
 * The script fails, and writes no batch, unless all of these hold at the current block:
 *   - implementations: both have code and are not the live ones; the UserManager one is `UserManagerLite` on both
 *     XDC deployments and the full `UserManager` on Base (runtime code equals the compiled artifact, immutables and
 *     metadata masked); every constructor-fixed address equals this deployment's address and is also embedded in
 *     the live implementation;
 *   - ownership: `KASU_MULTISIG` owns the ProxyAdmin and the beacon;
 *   - pools: every `PoolCreated` pool is a lending pool;
 *   - tranches: no pending loss mint; holders' `userActiveShares` add up to `totalSupply`; the live tranche users
 *     array has no duplicate and no entry outside the input;
 *   - simulation: the whole batch, sent from the Safe on a local fork (`SIMULATION_RPC_URL`, e.g. anvil --fork-url),
 *     succeeds, and afterwards every holder is recorded and listed, every array is exact, and stale fee users are off.
 *
 *   anvil --fork-url <rpc> --port 8546     (XDC: https://rpc.primenumbers.xyz/, never rpc.xdc.org)
 *   NEW_USER_MANAGER_IMPL=0x.. NEW_TRANCHE_IMPL=0x.. KASU_MULTISIG=0x.. SIMULATION_RPC_URL=http://127.0.0.1:8546 \
 *     npx hardhat --network <base|xdc|xdc-usdc> run scripts/recovery/k1/buildActiveTrancheRepairBatch.ts
 *
 * Optional: LOG_CHUNK (block range per eth_getLogs, default 10000).
 */
import fs from 'fs';
import path from 'path';
import hre from 'hardhat';
import { CHAIN_CONFIGS, getChainConfig } from '../../_config/chains';
import { getDeploymentFilePath } from '../../_utils/deploymentFileFactory';
import {
    ADMIN_SLOT,
    collectActiveTrancheSnapshot,
    compiled,
    fail,
    getLogsChunked,
    IMPLEMENTATION_SLOT,
    slotAddress,
} from './chainReads';
import {
    buildMigrationArg,
    checkImmutables,
    checkTranche,
    enabledFromFeeLogs,
    expectedUserManagerContract,
    matchesArtifact,
    MigrationPool,
    Pair,
    staleFeeRecipients,
} from './repairBatchLib';

type Tx = {
    to: string;
    value: string;
    data: string;
    contractMethod: null;
    contractInputsValues: null;
};

async function simulate(
    url: string,
    chainId: bigint,
    safe: string,
    transactions: Tx[],
    migration: MigrationPool[],
    pairs: Pair[],
    userManager: string,
    staleFeeUsers: string[],
    ksuLocking: string,
) {
    const { ethers } = hre;
    const fork = new ethers.JsonRpcProvider(url);
    if ((await fork.getNetwork()).chainId !== chainId)
        fail(`simulation fork ${url} is not chain ${chainId}`);
    const liveImpl = await hre.ethers.provider.getStorage(
        userManager,
        IMPLEMENTATION_SLOT,
    );
    if (
        (await fork.getStorage(userManager, IMPLEMENTATION_SLOT)) !== liveImpl
    ) {
        fail(
            'simulation fork does not have the live UserManager implementation: fork from the current block',
        );
    }

    try {
        await fork.send('anvil_impersonateAccount', [safe]);
        await fork.send('anvil_setBalance', [safe, '0x56BC75E2D63100000']);
    } catch {
        await fork.send('hardhat_impersonateAccount', [safe]);
        await fork.send('hardhat_setBalance', [safe, '0x56BC75E2D63100000']);
    }
    for (const [i, tx] of transactions.entries()) {
        const hash: string = await fork.send('eth_sendTransaction', [
            {
                from: safe,
                to: tx.to,
                data: tx.data,
                value: '0x0',
                gas: '0x1c9c380',
            },
        ]);
        const receipt = await fork.waitForTransaction(hash);
        if (!receipt || receipt.status !== 1)
            fail(`simulation: transaction ${i} to ${tx.to} reverted`);
        console.log(`simulated tx ${i}: gas ${receipt.gasUsed}`);
    }

    const um = new ethers.Contract(
        userManager,
        ['function isUserActiveInTranche(address,address) view returns (bool)'],
        fork,
    );
    const trancheAbi = [
        'function isTrancheUser(address) view returns (bool)',
        'function trancheUserCount() view returns (uint256)',
    ];
    const withShares = new Set(
        pairs.map((p) => p.user.toLowerCase() + p.tranche.toLowerCase()),
    );
    for (const pool of migration) {
        for (const { tranche, holders: entries } of pool.tranches) {
            const t = new ethers.Contract(tranche, trancheAbi, fork);
            const holders = entries.filter((h) =>
                withShares.has(h.toLowerCase() + tranche.toLowerCase()),
            );
            if ((await t.trancheUserCount()) !== BigInt(holders.length))
                fail(`simulation: ${tranche} array not exact`);
            for (const h of entries) {
                if (holders.includes(h)) continue;
                if (await t.isTrancheUser(h))
                    fail(`simulation: ${h} still listed in ${tranche}`);
            }
            for (const h of holders) {
                if (!(await um.isUserActiveInTranche(h, tranche)))
                    fail(`simulation: ${h} not recorded in ${tranche}`);
                if (!(await t.isTrancheUser(h)))
                    fail(`simulation: ${h} not listed in ${tranche}`);
            }
        }
    }
    const locking = new ethers.Contract(
        ksuLocking,
        ['function isFeeRecipientEnabled(address) view returns (bool)'],
        fork,
    );
    for (const u of staleFeeUsers) {
        if (await locking.isFeeRecipientEnabled(u))
            fail(`simulation: fees still enabled for ${u}`);
    }
    console.log(
        'simulation on the fork: batch succeeded and the post-state checks hold',
    );
}

async function main() {
    const { ethers } = hre;
    const network = hre.network.name;
    const provider = ethers.provider;
    const chainId = (await provider.getNetwork()).chainId;
    const blockNumber = await provider.getBlockNumber();

    const { filePath } = getDeploymentFilePath(network);
    if (!fs.existsSync(filePath)) fail(`no deployment file ${filePath}`);
    const addresses = JSON.parse(fs.readFileSync(filePath, 'utf8')) as Record<
        string,
        any
    >;
    const address = (key: string): string =>
        addresses[key]?.address ?? fail(`${key} missing from ${filePath}`);

    const userManager = address('UserManager');
    const trancheBeacon = address('LendingPoolTranche');
    const lendingPoolManager = address('LendingPoolManager');
    const newUserManagerImpl =
        process.env.NEW_USER_MANAGER_IMPL ??
        fail('NEW_USER_MANAGER_IMPL not set');
    const newTrancheImpl =
        process.env.NEW_TRANCHE_IMPL ?? fail('NEW_TRANCHE_IMPL not set');
    // a locked network (base-eurc, base-usdt) takes the Safe from chains.ts and refuses the variable
    const safe = CHAIN_CONFIGS[network]?.expectedDeployer
        ? getChainConfig(network).kasuMultisig
        : process.env.KASU_MULTISIG ?? fail('KASU_MULTISIG not set');
    const simulationUrl =
        process.env.SIMULATION_RPC_URL ??
        fail('SIMULATION_RPC_URL not set (a local fork)');
    const isFull = expectedUserManagerContract(network) === 'UserManager';

    const outDir = path.join(__dirname, 'out');
    const errors: string[] = [];

    // --- 1. implementations: contract type and constructor-fixed addresses
    const umName = expectedUserManagerContract(network);
    const liveUmImpl = slotAddress(
        await provider.getStorage(userManager, IMPLEMENTATION_SLOT),
    );
    const liveTrancheImpl: string = await new ethers.Contract(
        trancheBeacon,
        ['function implementation() view returns (address)'],
        provider,
    ).implementation();
    const targets: {
        fqn: string;
        impl: string;
        live: string;
        expected: Record<string, string>;
    }[] = [
        {
            fqn: `src/core/${umName}.sol:${umName}`,
            impl: newUserManagerImpl,
            live: liveUmImpl,
            expected: {
                _systemVariables: address('SystemVariables'),
                _ksuLocking: address('KSULocking'),
                _userLoyaltyRewards: address('UserLoyaltyRewards'),
            },
        },
        {
            fqn: 'src/core/lendingPool/LendingPoolTranche.sol:LendingPoolTranche',
            impl: newTrancheImpl,
            live: liveTrancheImpl,
            expected: {
                _userManager: userManager,
                _fixedTermDeposit: address('FixedTermDeposit'),
                _lendingPoolManager: lendingPoolManager,
                _underlyingAsset: address('USDC'),
            },
        },
    ];
    for (const target of targets) {
        const newCode = await provider.getCode(target.impl);
        const liveCode = await provider.getCode(target.live);
        if (newCode === '0x') fail(`no code at ${target.impl}`);
        if (target.impl.toLowerCase() === target.live.toLowerCase())
            fail(`${target.impl} is already live`);
        const c = await compiled(target.fqn);
        if (!matchesArtifact(newCode, c.deployedBytecode, c.refs)) {
            errors.push(
                `${target.impl} is not ${target.fqn} as compiled here (wrong contract, variant or build)`,
            );
        }
        errors.push(
            ...checkImmutables({
                label: target.fqn,
                newCode,
                liveCode,
                refs: c.refs,
                idToName: c.idToName,
                expected: target.expected,
            }),
        );
    }

    // --- owners
    const proxyAdmin = slotAddress(
        await provider.getStorage(userManager, ADMIN_SLOT),
    );
    for (const target of [proxyAdmin, trancheBeacon]) {
        const owner: string = await new ethers.Contract(
            target,
            ['function owner() view returns (address)'],
            provider,
        ).owner();
        if (owner.toLowerCase() !== safe.toLowerCase())
            errors.push(`${target} is owned by ${owner}, not ${safe}`);
    }

    // --- 4. snapshot: pools from PoolCreated, holders from Deposit owners and the users array
    const startBlock = Number(addresses.startBlock ?? 0);
    const collected = await collectActiveTrancheSnapshot({
        network,
        factory: address('LendingPoolFactory'),
        lendingPoolManager,
        startBlock,
        blockNumber,
    });
    const { snapshot, trancheChecks } = collected;
    errors.push(...collected.errors);
    fs.mkdirSync(outDir, { recursive: true });
    const snapshotOut = path.join(outDir, `${network}-active-tranches.json`);
    fs.writeFileSync(snapshotOut, JSON.stringify(snapshot, null, 2));
    console.log(
        `wrote ${snapshotOut}: ${snapshot.pairs.length} holders, ${snapshot.listedWithoutShares.length} listed ` +
            `without shares, ${snapshot.pools.length} pools at block ${blockNumber}`,
    );

    // --- 2 / 4 / 7. per-tranche execution-time conditions of the migration
    const migration = buildMigrationArg(snapshot);
    for (const c of trancheChecks) errors.push(...checkTranche(c));

    // --- 5. KSU fee recipients left enabled by the retired counter (Full only; Lite locking is a no-op)
    let staleFeeUsers: string[] = [];
    if (isFull) {
        const ksuLocking = address('KSULocking');
        const lockingAbi = [
            'event FeesEnabledForUser(address indexed user)',
            'event FeesDisabledForUser(address indexed user)',
            'function balanceOf(address) view returns (uint256)',
            'function eligibleRKSUForFees() view returns (uint256)',
        ];
        const iface = new ethers.Interface(lockingAbi);
        const enabledTopic = iface.getEvent('FeesEnabledForUser')!.topicHash;
        const disabledTopic = iface.getEvent('FeesDisabledForUser')!.topicHash;
        const logs = (
            await getLogsChunked(
                {
                    address: ksuLocking,
                    topics: [[enabledTopic, disabledTopic] as any],
                },
                startBlock,
                blockNumber,
            )
        ).sort((a, b) => a.blockNumber - b.blockNumber || a.index - b.index);
        const enabled = enabledFromFeeLogs(
            logs.map((l) => ({
                user: slotAddress(l.topics[1]),
                enabled: l.topics[0] === enabledTopic,
            })),
        );
        staleFeeUsers = staleFeeRecipients(
            enabled,
            snapshot.pairs.map((p) => p.user),
        );
        const locking = new ethers.Contract(ksuLocking, lockingAbi, provider);
        let rksu = 0n;
        for (const u of staleFeeUsers) rksu += await locking.balanceOf(u);
        console.log(
            `fee recipients enabled without any tranche: ${staleFeeUsers.length}, rKSU ${rksu} of ` +
                `${await locking.eligibleRKSUForFees()} eligible`,
        );
    }

    if (errors.length)
        fail(`refusing to write the batch:\n  - ${errors.join('\n  - ')}`);
    console.log(
        `checks passed: ${snapshot.pairs.length} pairs over ${snapshot.pools.length} pools at block ${blockNumber}`,
    );

    // --- batch
    const tx = (to: string, signature: string, args: unknown[]): Tx => ({
        to,
        value: '0',
        data: new ethers.Interface([
            `function ${signature}`,
        ]).encodeFunctionData(signature.split('(')[0], args),
        contractMethod: null,
        contractInputsValues: null,
    });
    const migrateData = new ethers.Interface([
        'function migrateActiveTranches((address lendingPool,(address tranche,address[] holders)[] tranches)[] pools)',
    ]).encodeFunctionData('migrateActiveTranches', [
        migration.map((p) => [
            p.lendingPool,
            p.tranches.map((t) => [t.tranche, t.holders]),
        ]),
    ]);
    const transactions = [
        tx(trancheBeacon, 'upgradeTo(address)', [newTrancheImpl]),
        tx(proxyAdmin, 'upgradeAndCall(address,address,bytes)', [
            userManager,
            newUserManagerImpl,
            migrateData,
        ]),
        ...staleFeeUsers.map((u) =>
            tx(userManager, 'syncUserFees(address)', [u]),
        ),
    ];

    // --- 7. simulate the whole batch from the Safe on a fork before writing it
    await simulate(
        simulationUrl,
        chainId,
        safe,
        transactions,
        migration,
        snapshot.pairs,
        userManager,
        staleFeeUsers,
        address('KSULocking'),
    );

    const batch = {
        version: '1.0',
        chainId: chainId.toString(),
        createdAt: Date.now(),
        meta: {
            name: `${network}: active-tranche fix (K-1) upgrade + migration`,
            description:
                `Upgrade the LendingPoolTranche beacon to ${newTrancheImpl}, then UserManager to ${newUserManagerImpl} ` +
                `with migrateActiveTranches over ${snapshot.pairs.length} holders (checked at block ${blockNumber}; ` +
                `reverts if the holder set changed), then syncUserFees for ${staleFeeUsers.length} users. ` +
                'One transaction. Execute between clearing windows with no forced withdrawals or loss reports ' +
                'since the snapshot; on a revert, rebuild from a fresh snapshot instead of retrying.',
            createdFromSafeAddress: safe,
        },
        transactions,
    };
    const out = path.join(
        outDir,
        `${network}-active-tranche-repair.safe-batch.json`,
    );
    fs.writeFileSync(out, JSON.stringify(batch, null, 2));
    console.log(`wrote ${out} (${transactions.length} transactions)`);
}

main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
