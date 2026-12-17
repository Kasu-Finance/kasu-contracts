/**
 * EPOCH GATE (owner ruling 2026-12-10), shared by scripts/admin/epochGate.ts, deploy_3 and pool creation.
 *
 * Reads both stacks' SystemVariables at ONE block of the node behind the network (they share the chain) and compares
 * currentEpochNumber, nextEpochStartTimestamp, epochStartTimestamp(0), epochDuration, clearingPeriodLength,
 * isClearingTime. Also reads the stack's protocol fee receiver and fails when the asset (Circle FiatToken) has
 * blacklisted it: fee payment in clearing is strict, a blocked receiver stops every clearing. chains.ts says whether the
 * asset has a blacklist (`assetHasBlacklist`); the gate fails when the chain answers otherwise.
 * Sends nothing.
 */
import { Contract, Provider } from 'ethers';
import { getChainConfig } from '../_config/chains';
import { getDeploymentFilePath } from './deploymentFileFactory';
import { readAddressBook } from './deploymentRecovery';

const SV_ABI = [
    'function currentEpochNumber() view returns (uint256)',
    'function nextEpochStartTimestamp() view returns (uint256)',
    'function epochStartTimestamp(uint256) view returns (uint256)',
    'function epochDuration() view returns (uint256)',
    'function clearingPeriodLength() view returns (uint256)',
    'function isClearingTime() view returns (bool)',
    'function protocolFeeReceiver() view returns (address)',
];
const BLACKLIST_ABI = ['function isBlacklisted(address) view returns (bool)'];

type EpochState = Record<string, string>;

function book(network: string) {
    return readAddressBook(getDeploymentFilePath(network).filePath);
}

function svAddress(network: string): string {
    const address = book(network)?.SystemVariables?.address;
    if (!address) throw new Error(`no SystemVariables in the ${network} address book`);
    return address;
}

async function read(provider: Provider, address: string, blockTag: number): Promise<EpochState> {
    const sv = new Contract(address, SV_ABI, provider);
    const o = { blockTag };
    return {
        currentEpochNumber: String(await sv.currentEpochNumber(o)),
        nextEpochStartTimestamp: String(await sv.nextEpochStartTimestamp(o)),
        'epochStartTimestamp(0)': String(await sv.epochStartTimestamp(0, o)),
        epochDuration: String(await sv.epochDuration(o)),
        clearingPeriodLength: String(await sv.clearingPeriodLength(o)),
        isClearingTime: String(await sv.isClearingTime(o)),
    };
}

function utc(v: string): string {
    return /^\d{9,10}$/.test(v) ? ` (${new Date(Number(v) * 1000).toISOString().replace('.000Z', 'Z')})` : '';
}

/**
 * The contract reverted without any data: what a call to a function that does not exist gives. A revert with a reason,
 * an RPC error, a rate limit or a timeout is not one.
 */
export function isEmptyRevert(e: unknown): boolean {
    type RpcError = { message?: unknown; data?: unknown; error?: unknown; info?: { error?: unknown } };
    const err = e as RpcError;
    return [err, err?.error as RpcError, err?.info?.error as RpcError].some(
        (x) => x?.message === 'execution reverted' && (x.data === undefined || x.data === null || x.data === '0x'),
    );
}

/** Is `who` blacklisted on the asset? undefined when the asset has no isBlacklisted. Any other failure is thrown. */
export async function assetBlacklisted(
    provider: Provider,
    asset: string,
    who: string,
    blockTag?: number,
): Promise<boolean | undefined> {
    try {
        return Boolean(await new Contract(asset, BLACKLIST_ABI, provider).isBlacklisted(who, { blockTag }));
    } catch (e) {
        if (isEmptyRevert(e)) return undefined;
        throw e;
    }
}

/** Prints the gate table; returns true only when every row matches and the fee receiver is not blacklisted. */
export async function runEpochGate(provider: Provider, network: string, reference: string): Promise<boolean> {
    if (reference === network) throw new Error('the reference must be another deployment');
    const chainId = Number((await provider.getNetwork()).chainId);
    if (getChainConfig(reference).chainId !== chainId || getChainConfig(network).chainId !== chainId)
        throw new Error(`${network} and ${reference} must both be on the connected chain ${chainId}`);

    const block = await provider.getBlock('latest');
    const blockTag = block!.number;
    const ours = await read(provider, svAddress(network), blockTag);
    const theirs = await read(provider, svAddress(reference), blockTag);

    console.log(
        `\nEPOCH GATE — ${network} vs ${reference}, chain ${chainId}, block ${blockTag} ` +
            `(${new Date(Number(block!.timestamp) * 1000).toISOString()})`,
    );
    console.log(`  ${'field'.padEnd(29)}${network.padEnd(38)}${reference}`);
    const diffs: string[] = [];
    for (const k of Object.keys(ours)) {
        const same = ours[k] === theirs[k];
        if (!same) diffs.push(k);
        console.log(`  ${same ? 'ok  ' : 'DIFF'} ${k.padEnd(24)}${(ours[k] + utc(ours[k])).padEnd(38)}${theirs[k] + utc(theirs[k])}`);
    }

    const problems: string[] = [];
    if (diffs.length > 0) problems.push(`${diffs.join(', ')} differ from ${reference}`);

    // fee receiver on this stack's asset
    const asset: string | undefined = book(network)?.USDC?.address;
    if (!asset) throw new Error(`no USDC (the asset) in the ${network} address book`);
    const sv = new Contract(svAddress(network), SV_ABI, provider);
    const receiver: string = await sv.protocolFeeReceiver({ blockTag });
    const blocked = await assetBlacklisted(provider, asset, receiver, blockTag);
    const label = blocked === undefined ? 'n/a (asset has no blacklist)' : blocked ? 'BLACKLISTED' : 'not blacklisted';
    console.log(`  ${blocked ? 'FAIL' : 'ok  '} ${'feeReceiver on asset'.padEnd(24)}${receiver} ${label}`);
    const expected = getChainConfig(network).assetHasBlacklist;
    if (expected !== undefined && expected !== (blocked !== undefined))
        problems.push(`chains.ts says the asset ${asset} ${expected ? 'has a' : 'has no'} blacklist, the chain says otherwise`);
    if (blocked) problems.push(`the protocol fee receiver ${receiver} is blacklisted on the asset ${asset}`);

    if (problems.length > 0) {
        console.error('\n' + '!'.repeat(72));
        console.error(`!!  EPOCH GATE FAILED: ${problems.join('; ')}.`);
        console.error('!!  STOP. Do not run deploy_3, do not create pools, do not hand over to the Safes.');
        if (diffs.length > 0)
            console.error('!!  Fix the anchor first (scripts/deploy/alignEpochAnchor.ts while the deployer owns the ProxyAdmin).');
        console.error('!'.repeat(72));
        return false;
    }
    const feeReceiver = blocked === undefined ? 'the asset has no blacklist' : 'fee receiver not blacklisted';
    console.log(`\nEPOCH GATE PASSED: same epoch number and start times as ${reference}, to the second; ${feeReceiver}.`);
    return true;
}

/** For scripts that must not go on without the gate: runs it when the network has a reference, throws on failure. */
export async function enforceEpochGate(provider: Provider, network: string, step: string): Promise<void> {
    const reference = getChainConfig(network).epochReferenceNetwork;
    if (!reference) return;
    const passed = await runEpochGate(provider, network, reference);
    if (!passed) throw new Error(`${step}: epoch gate failed against ${reference}; nothing sent`);
}
