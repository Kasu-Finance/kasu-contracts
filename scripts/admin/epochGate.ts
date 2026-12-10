/**
 * EPOCH GATE (owner ruling 2026-12-10): a deployment must have the same epoch NUMBER and the same epoch START times,
 * to the second, as the reference deployment (Base USDC). Reads both SystemVariables at ONE block of the node behind
 * this network (the two stacks share the chain) and compares:
 *   currentEpochNumber, nextEpochStartTimestamp, epochStartTimestamp(0), epochDuration, clearingPeriodLength,
 *   isClearingTime.
 * Any difference fails loudly (exit code 1). No transaction is sent.
 *
 * Run it on the fork, after alignEpochAnchor.ts on mainnet, and again right before deploy_3 (ownership to the Safes).
 *
 * Usage:
 *   npx hardhat --network base-eurc run scripts/admin/epochGate.ts
 * Env:
 *   EPOCH_REFERENCE_NETWORK  address book of the reference (default: base). Must be on the same chain id.
 */
import hre from 'hardhat';
import { Contract } from 'ethers';
import { getChainConfig } from '../_config/chains';
import { getDeploymentFilePath } from '../_utils/deploymentFileFactory';
import { readAddressBook } from '../_utils/deploymentRecovery';

const SV_ABI = [
    'function currentEpochNumber() view returns (uint256)',
    'function nextEpochStartTimestamp() view returns (uint256)',
    'function epochStartTimestamp(uint256) view returns (uint256)',
    'function epochDuration() view returns (uint256)',
    'function clearingPeriodLength() view returns (uint256)',
    'function isClearingTime() view returns (bool)',
];

type EpochState = Record<string, string>;

function svAddress(network: string): string {
    const book = readAddressBook(getDeploymentFilePath(network).filePath);
    const address = book?.SystemVariables?.address;
    if (!address) throw new Error(`no SystemVariables in the ${network} address book`);
    return address;
}

async function read(address: string, blockTag: number): Promise<EpochState> {
    const sv = new Contract(address, SV_ABI, hre.ethers.provider);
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

async function main() {
    const network = hre.network.name;
    const reference = process.env.EPOCH_REFERENCE_NETWORK ?? 'base';
    if (reference === network) throw new Error('the reference must be another deployment');
    const chainId = Number((await hre.ethers.provider.getNetwork()).chainId);
    const refChain = getChainConfig(reference).chainId;
    if (refChain !== chainId || getChainConfig(network).chainId !== chainId)
        throw new Error(`${network} and ${reference} must both be on the connected chain ${chainId}`);

    const block = await hre.ethers.provider.getBlock('latest');
    const blockTag = block!.number;
    const ours = await read(svAddress(network), blockTag);
    const theirs = await read(svAddress(reference), blockTag);

    console.log(`\nEPOCH GATE — ${network} vs ${reference}, chain ${chainId}, block ${blockTag} (${new Date(Number(block!.timestamp) * 1000).toISOString()})`);
    console.log(`  ${'field'.padEnd(29)}${network.padEnd(38)}${reference}`);
    const diffs: string[] = [];
    for (const k of Object.keys(ours)) {
        const same = ours[k] === theirs[k];
        if (!same) diffs.push(k);
        console.log(`  ${same ? 'ok  ' : 'DIFF'} ${k.padEnd(24)}${(ours[k] + utc(ours[k])).padEnd(38)}${theirs[k] + utc(theirs[k])}`);
    }

    if (diffs.length > 0) {
        console.error('\n' + '!'.repeat(72));
        console.error(`!!  EPOCH GATE FAILED: ${diffs.join(', ')} differ from ${reference}.`);
        console.error('!!  STOP. Do not run deploy_3, do not create pools, do not hand over to the Safes.');
        console.error('!!  Fix the anchor first (scripts/deploy/alignEpochAnchor.ts while the deployer owns the ProxyAdmin).');
        console.error('!'.repeat(72));
        process.exitCode = 1;
        return;
    }
    console.log(`\nEPOCH GATE PASSED: same epoch number and start times as ${reference}, to the second.`);
}

main().catch((error) => {
    console.error(error);
    console.error('\nEPOCH GATE FAILED (error above). STOP.');
    process.exitCode = 1;
});
