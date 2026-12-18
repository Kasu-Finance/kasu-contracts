/**
 * EPOCH GATE (owner ruling 2026-12-10): a deployment must have the same epoch NUMBER and the same epoch START times,
 * to the second, as the reference deployment (Base USDC). Reads both SystemVariables at ONE block of the node behind
 * this network (the two stacks share the chain) and compares:
 *   currentEpochNumber, nextEpochStartTimestamp, epochStartTimestamp(0), epochDuration, clearingPeriodLength,
 *   isClearingTime; and that the stack's protocol fee receiver is not blacklisted on its asset.
 * Any difference fails loudly (exit code 1). No transaction is sent.
 *
 * Run it on the fork, after alignEpochAnchor.ts on mainnet, and again right before deploy_3 (ownership to the Safes).
 *
 * Usage:
 *   npx hardhat --network base-eurc run scripts/admin/epochGate.ts
 * Env:
 *   EPOCH_REFERENCE_NETWORK  address book of the reference (default: the network's epochReferenceNetwork in
 *                            chains.ts, else base). Must be on the same chain id. Refused on a locked network.
 *
 * deploy_3 and pool creation run the same gate in-process (scripts/_utils/epochGateLib.ts) and abort on failure.
 */
import hre from 'hardhat';
import { getChainConfig } from '../_config/chains';
import { runEpochGate } from '../_utils/epochGateLib';

async function main() {
    const network = hre.network.name;
    const reference =
        process.env.EPOCH_REFERENCE_NETWORK || (getChainConfig(network).epochReferenceNetwork ?? 'base');
    if (!(await runEpochGate(hre.ethers.provider, network, reference))) process.exitCode = 1;
}

main().catch((error) => {
    console.error(error);
    console.error('\nEPOCH GATE FAILED (error above). STOP.');
    process.exitCode = 1;
});
