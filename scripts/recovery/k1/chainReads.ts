/**
 * Chain reads shared by the Safe batch builders (the K-1 repair batch and the 2026-11 upgrade batch): compiled
 * artifacts, chunked logs, storage arrays, and the active-tranche holder snapshot. Needs the hardhat runtime; the
 * pure logic stays in `repairBatchLib.ts`.
 */
import hre from 'hardhat';
import {
    checkTranche,
    classifyTranche,
    immutableNamesFromAst,
    ImmutableReferences,
    Pair,
    Snapshot,
} from './repairBatchLib';
import { getLogsInWindows } from './logWindows';

export const ADMIN_SLOT =
    '0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103';
export const IMPLEMENTATION_SLOT =
    '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';
/** OpenZeppelin v5 `Initializable` storage (ERC-7201 `openzeppelin.storage.Initializable`); `_initialized` is its low 8 bytes. */
export const INITIALIZABLE_SLOT =
    '0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00';
/** LendingPoolTranche `_trancheUsers` (pinned by `test/storage-layout` and `test_storageSlots_matchViews`). */
export const TRANCHE_USERS_SLOT = 6n;

export function fail(message: string): never {
    throw new Error(message);
}

export function slotAddress(word: string): string {
    return hre.ethers.getAddress('0x' + word.slice(26));
}

export type Compiled = {
    deployedBytecode: string;
    refs: ImmutableReferences;
    idToName: Record<string, string>;
    idToType: Record<string, string>;
    abi: any[];
};

/** Collects the type string of every immutable declared in a solc output's ASTs: AST id -> type string. */
export function immutableTypesFromAst(
    sources: Record<string, { ast: unknown }>,
): Record<string, string> {
    const types: Record<string, string> = {};
    const walk = (node: unknown): void => {
        if (!node || typeof node !== 'object') return;
        if (Array.isArray(node)) {
            node.forEach(walk);
            return;
        }
        const n = node as Record<string, any>;
        if (
            n.nodeType === 'VariableDeclaration' &&
            n.mutability === 'immutable'
        ) {
            types[String(n.id)] = String(n.typeDescriptions?.typeString ?? '');
        }
        for (const v of Object.values(n)) walk(v);
    };
    for (const s of Object.values(sources)) walk(s.ast);
    return types;
}

export async function compiled(fqn: string): Promise<Compiled> {
    const [source, name] = fqn.split(':');
    const buildInfo =
        (await hre.artifacts.getBuildInfo(fqn)) ??
        fail(`no build info for ${fqn}: run hardhat compile`);
    const c = (buildInfo.output.contracts as any)[source][name];
    return {
        deployedBytecode: '0x' + c.evm.deployedBytecode.object,
        refs: (c.evm.deployedBytecode.immutableReferences ??
            {}) as ImmutableReferences,
        idToName: immutableNamesFromAst(buildInfo.output.sources as any),
        idToType: immutableTypesFromAst(buildInfo.output.sources as any),
        abi: c.abi,
    };
}

export async function getLogsChunked(
    filter: { address?: string; topics: (string | string[] | null)[] },
    from: number,
    to: number,
) {
    const provider = hre.ethers.provider;
    const chunk = Number(process.env.LOG_CHUNK ?? 10_000);
    // a window the node refuses for its size is retried, then split (logWindows.ts); every block is read once
    return getLogsInWindows(
        (fromBlock, toBlock) =>
            provider.getLogs({ ...(filter as any), fromBlock, toBlock }),
        from,
        to,
        chunk,
    );
}

export async function readArray(
    address: string,
    slot: bigint,
): Promise<string[]> {
    const provider = hre.ethers.provider;
    const length = BigInt(await provider.getStorage(address, slot));
    const base = BigInt(hre.ethers.keccak256(hre.ethers.toBeHex(slot, 32)));
    const out: string[] = [];
    for (let i = 0n; i < length; ++i)
        out.push(slotAddress(await provider.getStorage(address, base + i)));
    return out;
}

/** Pools in creation order from the factory's `PoolCreated` events; fails on a pool created twice. */
export async function createdPools(
    factory: string,
    startBlock: number,
    blockNumber: number,
): Promise<string[]> {
    const abi = (
        await compiled(
            'src/core/lendingPool/LendingPoolFactory.sol:LendingPoolFactory',
        )
    ).abi;
    const poolCreated =
        new hre.ethers.Interface(abi).getEvent('PoolCreated') ??
        fail('PoolCreated not in the ABI');
    const created = (
        await getLogsChunked(
            { address: factory, topics: [poolCreated.topicHash] },
            startBlock,
            blockNumber,
        )
    ).map((l) => slotAddress(l.topics[1]));
    if (new Set(created.map((p) => p.toLowerCase())).size !== created.length)
        fail('a pool appears in two PoolCreated events');
    return created;
}

/**
 * The active-tranche snapshot at `blockNumber`: pools from `PoolCreated`, tranches from `lendingPoolTranches()`, and
 * per tranche the candidates from its `Deposit` events plus its users array read from storage. Candidates with active
 * shares are the holders; listed candidates without shares are given to the migration for removal. Returns the
 * per-tranche inputs of `checkTranche` too, and the errors of pools that are not lending pools.
 */
export async function collectActiveTrancheSnapshot(input: {
    network: string;
    factory: string;
    lendingPoolManager: string;
    startBlock: number;
    blockNumber: number;
}): Promise<{
    snapshot: Snapshot;
    trancheChecks: Parameters<typeof checkTranche>[0][];
    errors: string[];
}> {
    const { ethers } = hre;
    const provider = ethers.provider;
    const errors: string[] = [];
    const created = await createdPools(
        input.factory,
        input.startBlock,
        input.blockNumber,
    );
    const lpm = new ethers.Contract(
        input.lendingPoolManager,
        ['function isLendingPool(address) view returns (bool)'],
        provider,
    );
    const trancheAbi = [
        'event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares)',
        'function userActiveShares(address) view returns (uint256)',
        'function totalSupply() view returns (uint256)',
        'function isPendingLossMint() view returns (bool)',
    ];
    const depositTopic = new ethers.Interface(trancheAbi).getEvent(
        'Deposit',
    )!.topicHash;
    const snapshot: Snapshot = {
        network: input.network,
        snapshotBlock: input.blockNumber,
        pools: [],
        pairs: [],
        listedWithoutShares: [],
    };
    const trancheChecks: Parameters<typeof checkTranche>[0][] = [];
    for (const lendingPool of created) {
        if (!(await lpm.isLendingPool(lendingPool)))
            errors.push(`${lendingPool} is not a lending pool`);
        const tranches: string[] = await new ethers.Contract(
            lendingPool,
            ['function lendingPoolTranches() view returns (address[])'],
            provider,
        ).lendingPoolTranches();
        snapshot.pools.push({ lendingPool, tranches: [...tranches] });
        for (const tranche of tranches) {
            const t = new ethers.Contract(tranche, trancheAbi, provider);
            const trancheUsersArray = await readArray(
                tranche,
                TRANCHE_USERS_SLOT,
            );
            const owners = (
                await getLogsChunked(
                    { address: tranche, topics: [depositTopic] },
                    input.startBlock,
                    input.blockNumber,
                )
            ).map((l) => slotAddress(l.topics[2]));
            const users = [
                ...new Set(
                    [...owners, ...trancheUsersArray].map((u) =>
                        ethers.getAddress(u),
                    ),
                ),
            ];
            const shares = new Map<string, bigint>();
            for (const u of users) shares.set(u, await t.userActiveShares(u));
            const { holders, listedWithoutShares } = classifyTranche({
                candidates: users.map((user) => ({
                    user,
                    shares: shares.get(user)!,
                })),
                trancheUsersArray,
            });
            const pair = (user: string): Pair => ({
                lendingPool,
                tranche,
                user,
            });
            snapshot.pairs.push(...holders.map(pair));
            snapshot.listedWithoutShares.push(...listedWithoutShares.map(pair));
            trancheChecks.push({
                tranche,
                totalSupply: await t.totalSupply(),
                holders: holders.map((user) => ({
                    user,
                    shares: shares.get(user)!,
                })),
                listedWithoutShares: listedWithoutShares.map((user) => ({
                    user,
                    shares: shares.get(user)!,
                })),
                trancheUsersArray,
                isPendingLossMint: await t.isPendingLossMint(),
            });
        }
    }
    return { snapshot, trancheChecks, errors };
}
