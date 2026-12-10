/**
 * One-shot: moves a fresh deployment's SystemVariables onto the canonical epoch anchor 1717653600 (Thu 6 Jun 2024
 * 06:00 UTC), so its epoch NUMBERS equal Base USDC / XDC AUDD / XDC USDC. Start times are already equal: deploy_1
 * initialized at the latest boundary of that anchor (`resolveInitialEpochStart`).
 *
 * Run right after deploy_1, by the deployer (owner of every ProxyAdmin until deploy_3), before anything depends on the
 * epoch number: no pool may exist. Two transactions on the SystemVariables ProxyAdmin, plus one deploy:
 *   0. deploy SystemVariablesEpochAnchorMigration (src/core/upgrade/, not protocol code)
 *   1. upgradeAndCall(SV proxy, migration, alignEpochAnchor())  — writes the anchor
 *   2. upgradeAndCall(SV proxy, <the book's production implementation>, 0x)  — back to production
 * Re-runnable: an anchor already canonical with the production implementation is a no-op; a run stopped between 1 and
 * 2 resumes at 2. Every step is read back from raw storage.
 *
 * Usage:
 *   npx hardhat --network base-eurc run scripts/deploy/alignEpochAnchor.ts
 * Then: npx hardhat --network base-eurc run scripts/admin/epochGate.ts
 */
import hre from 'hardhat';
import { Contract, getAddress } from 'ethers';
import { getAccounts } from '../_modules/getAccounts';
import { assertClearOfEpochBoundary } from '../_utils/deploymentPlan';
import { getDeploymentFilePath } from '../_utils/deploymentFileFactory';
import { readAddressBook } from '../_utils/deploymentRecovery';

const CANONICAL_EPOCH_ANCHOR = 1717653600n;
const WEEK = 604800n;
const IMPLEMENTATION_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';
const ADMIN_SLOT = '0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103';

const SV_ABI = [
    'function epochStartTimestamp(uint256) view returns (uint256)',
    'function currentEpochNumber() view returns (uint256)',
    'function nextEpochStartTimestamp() view returns (uint256)',
];
const PROXY_ADMIN_ABI = [
    'function owner() view returns (address)',
    'function upgradeAndCall(address proxy, address implementation, bytes data) payable',
];

function fail(message: string): never {
    throw new Error(message);
}

async function slotAddress(address: string, slot: string): Promise<string> {
    const raw = await hre.ethers.provider.getStorage(address, slot);
    return getAddress('0x' + raw.slice(26));
}

async function main() {
    const network = hre.network.name;
    const book = readAddressBook(getDeploymentFilePath(network).filePath) ?? fail(`no address book for ${network}`);
    const svProxy: string = book.SystemVariables?.address ?? fail('SystemVariables not in the book');
    const productionImpl = getAddress(book.SystemVariables?.implementation ?? fail('no SystemVariables implementation'));
    const factoryAddr: string | undefined = book.LendingPoolFactory?.address;

    const [deployer] = await getAccounts(network);
    const deployerAddress = await deployer.getAddress();
    const sv = new Contract(svProxy, SV_ABI, hre.ethers.provider);
    const proxyAdminAddr = await slotAddress(svProxy, ADMIN_SLOT);
    const proxyAdmin = new Contract(proxyAdminAddr, PROXY_ADMIN_ABI, deployer);
    const owner = getAddress(await proxyAdmin.owner());

    console.log(`\n=== Align epoch anchor — ${network} ===`);
    console.log(`SystemVariables proxy:   ${svProxy}`);
    console.log(`ProxyAdmin:              ${proxyAdminAddr} (owner ${owner})`);
    console.log(`Production impl (book):  ${productionImpl}`);
    console.log(`Signer:                  ${deployerAddress}`);

    let anchor: bigint = await sv.epochStartTimestamp(0);
    let impl = await slotAddress(svProxy, IMPLEMENTATION_SLOT);
    console.log(`Anchor now:              ${anchor} (${new Date(Number(anchor) * 1000).toUTCString()})`);
    console.log(`Implementation now:      ${impl}`);

    if (anchor === CANONICAL_EPOCH_ANCHOR && impl === productionImpl) {
        console.log('\nAlready on the canonical anchor with the production implementation: nothing to do.');
        return;
    }
    if (owner !== getAddress(deployerAddress))
        fail(`the signer ${deployerAddress} does not own the SystemVariables ProxyAdmin (${owner}); after deploy_3 this needs a Safe batch`);

    // Not within 30 minutes before Thursday 06:00 UTC: the before/after epoch checks and the gate must not straddle it.
    const now = Number((await hre.ethers.provider.getBlock('latest'))!.timestamp);
    assertClearOfEpochBoundary(Number(CANONICAL_EPOCH_ANCHOR), now, 'alignEpochAnchor');

    const nextStartBefore: bigint = impl === productionImpl ? await sv.nextEpochStartTimestamp() : 0n;

    if (anchor !== CANONICAL_EPOCH_ANCHOR) {
        if (anchor < CANONICAL_EPOCH_ANCHOR || (anchor - CANONICAL_EPOCH_ANCHOR) % WEEK !== 0n)
            fail(`anchor ${anchor} is not a whole number of weeks after ${CANONICAL_EPOCH_ANCHOR}: start times would move`);
        if (impl !== productionImpl) fail(`implementation ${impl} is not the book's production implementation`);
        // nothing may depend on the epoch number yet: no pool. The factory proxy's own nonce counts its CREATEs: 1 at
        // birth, 2 after its constructor created its ProxyAdmin, more once createPool deployed pool proxies. (A log
        // query would do the same, but public RPCs rate-limit it.)
        if (factoryAddr) {
            const factoryNonce = await hre.ethers.provider.getTransactionCount(factoryAddr);
            if (factoryNonce > 2) fail(`the LendingPoolFactory has created contracts (nonce ${factoryNonce}): a pool exists`);
        }

        console.log('\n0. deploy SystemVariablesEpochAnchorMigration');
        const migrationFactory = await hre.ethers.getContractFactory('SystemVariablesEpochAnchorMigration', deployer);
        const migration = await migrationFactory.deploy();
        await migration.waitForDeployment();
        const migrationAddr = await migration.getAddress();
        console.log(`   ${migrationAddr}`);

        console.log('1. upgradeAndCall(SV, migration, alignEpochAnchor())');
        const data = migration.interface.encodeFunctionData('alignEpochAnchor');
        const tx1 = await proxyAdmin.upgradeAndCall(svProxy, migrationAddr, data);
        const r1 = await tx1.wait(1);
        if (!r1 || r1.status !== 1) fail('step 1 failed');
        console.log(`   tx ${tx1.hash}`);
        anchor = BigInt(await hre.ethers.provider.getStorage(svProxy, 50));
        impl = await slotAddress(svProxy, IMPLEMENTATION_SLOT);
        if (anchor !== CANONICAL_EPOCH_ANCHOR) fail(`after step 1 the anchor slot holds ${anchor}`);
        if (impl !== getAddress(migrationAddr)) fail(`after step 1 the implementation is ${impl}`);
    } else {
        console.log('\nAnchor already canonical, implementation not production: resuming at step 2.');
    }

    console.log(`2. upgradeAndCall(SV, ${productionImpl}, 0x)`);
    const tx2 = await proxyAdmin.upgradeAndCall(svProxy, productionImpl, '0x');
    const r2 = await tx2.wait(1);
    if (!r2 || r2.status !== 1) fail('step 2 failed');
    console.log(`   tx ${tx2.hash}`);

    impl = await slotAddress(svProxy, IMPLEMENTATION_SLOT);
    anchor = await sv.epochStartTimestamp(0);
    const epoch: bigint = await sv.currentEpochNumber();
    const nextStart: bigint = await sv.nextEpochStartTimestamp();
    if (impl !== productionImpl) fail(`implementation after step 2 is ${impl}, expected ${productionImpl}`);
    if (anchor !== CANONICAL_EPOCH_ANCHOR) fail(`anchor after step 2 is ${anchor}`);
    if (nextStartBefore !== 0n && nextStart !== nextStartBefore)
        fail(`next epoch start moved: ${nextStartBefore} -> ${nextStart}`);

    console.log('\nDone.');
    console.log(`  anchor               ${anchor} (${new Date(Number(anchor) * 1000).toUTCString()})`);
    console.log(`  currentEpochNumber   ${epoch}`);
    console.log(`  nextEpochStart       ${nextStart} (${new Date(Number(nextStart) * 1000).toUTCString()})`);
    console.log(`  implementation       ${impl} (production, unchanged)`);
    console.log(`\nNext: npx hardhat --network ${network} run scripts/admin/epochGate.ts`);
}

main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
