/**
 * Constructor arguments of the proxies and beacons deploy_1 created, read from their creation transactions: the owner a
 * contract has today (the Kasu Safe after deploy_3) is not the one it was created with, and a proxy that ran
 * `initialize` in its constructor has that call in its arguments. Reads only.
 */
import { AbiCoder, getAddress, id } from 'ethers';

const UPGRADED = id('Upgraded(address)');
const WINDOW = 2_000;

/** Constructor of the two OpenZeppelin contracts, as the upgrades plugin deploys them. */
export const CONSTRUCTOR = {
    TransparentUpgradeableProxy: ['address', 'address', 'bytes'], // _logic, initialOwner, _data
    UpgradeableBeacon: ['address', 'address'], // implementation_, initialOwner
} as const;
export type CreatedKind = keyof typeof CONSTRUCTOR;

export type CreationReader = {
    getBlockNumber(): Promise<number>;
    getLogs(f: { address: string; topics: string[]; fromBlock: number; toBlock: number }): Promise<readonly { transactionHash: string }[]>;
    getTransaction(hash: string): Promise<{ data: string } | null>;
    getTransactionReceipt(hash: string): Promise<{ contractAddress: string | null } | null>;
};

export type CreationArgs = { transactionHash: string; encoded: string; values: string[] };

/**
 * Both contracts emit `Upgraded` in their constructor, so the first one at `address` is in the creation transaction.
 * `startBlock` is the book's: the head deploy_1 read before its first transaction, so the search starts one block later.
 * Fails unless that transaction created `address` with exactly `creationCode` (the code to be verified) in front.
 */
export async function creationArgs(
    reader: CreationReader,
    kind: CreatedKind,
    address: string,
    startBlock: number,
    creationCode: string,
): Promise<CreationArgs> {
    const latest = await reader.getBlockNumber();
    let hash: string | undefined;
    for (let from = startBlock + 1; from <= latest && !hash; from += WINDOW) {
        const logs = await reader.getLogs({ address, topics: [UPGRADED], fromBlock: from, toBlock: Math.min(latest, from + WINDOW - 1) });
        hash = logs[0]?.transactionHash;
    }
    if (!hash) throw new Error(`${address}: no Upgraded event after block ${startBlock}`);
    const receipt = await reader.getTransactionReceipt(hash);
    if (!receipt?.contractAddress || getAddress(receipt.contractAddress) !== getAddress(address))
        throw new Error(`${address}: ${hash} did not create it`);
    const data = (await reader.getTransaction(hash))?.data.toLowerCase() ?? '';
    const code = `0x${creationCode.replace(/^0x/, '')}`.toLowerCase();
    if (code === '0x' || !data.startsWith(code)) throw new Error(`${address}: not created with the ${kind} code to verify`);
    const encoded = data.slice(code.length);
    const coder = AbiCoder.defaultAbiCoder();
    const values = coder.decode([...CONSTRUCTOR[kind]], `0x${encoded}`).map(String);
    if (coder.encode([...CONSTRUCTOR[kind]], values) !== `0x${encoded}`) throw new Error(`${address}: unexpected constructor arguments`);
    return { transactionHash: hash, encoded, values };
}

/** Creation code of a contract in an upgrades-core build info. */
export function creationCodeOf(
    buildInfo: { output: { contracts: Record<string, Record<string, { evm: { bytecode: { object: string } } }>> } },
    contractName: string,
): string {
    const [source, name] = contractName.split(':');
    const code = buildInfo.output.contracts[source]?.[name]?.evm.bytecode.object;
    if (!code) throw new Error(`no creation code for ${contractName} in the build info`);
    return code;
}

type Book = { startBlock?: number } & Record<string, unknown>;
export type CreatedEntry = { name: string; address: string; implementation: string };

/** Entries of an address book by `proxyType`; fails when there is none. */
export function bookEntries(book: Book, proxyType: 'TransparentProxy' | 'BeaconProxy'): CreatedEntry[] {
    const out = Object.entries(book)
        .map(([name, v]) => ({ name, ...(v as { address?: string; implementation?: string; proxyType?: string }) }))
        .filter((e) => e.proxyType === proxyType && e.address && e.implementation)
        .map((e) => ({ name: e.name, address: e.address!, implementation: e.implementation! }));
    if (out.length === 0) throw new Error(`no ${proxyType} in the address book`);
    return out;
}

/** The arguments in words, for the dry run and the log. */
export function describeArgs(kind: CreatedKind, a: CreationArgs): string[] {
    const [implementation, owner, data] = a.values;
    const lines = [`  creation transaction: ${a.transactionHash}`, `  implementation: ${implementation}`, `  initialOwner: ${owner}`];
    if (kind === 'TransparentUpgradeableProxy')
        lines.push(`  init data: ${data === '0x' ? '(empty)' : `${data.slice(0, 10)}, ${(data.length - 2) / 2} bytes`}`);
    return [...lines, `  constructor arguments: ${a.encoded}`];
}
