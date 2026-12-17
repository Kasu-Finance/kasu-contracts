/**
 * Points a FRESH deployment's KasuAllowList at its own KasuKycSigner, sent directly by the phase-1 admin (the
 * deployer still holds ROLE_KASU_ADMIN until deploy_3). For a live deployment use rotateKycSigner.ts (Safe batch).
 *
 * Why: KasuAllowList.initialize needs a non-zero signer, and KasuKycSigner needs the controller in its constructor, so
 * deploy_1 registers a placeholder (chains.ts `nexeraIdSigner`) and this script replaces it after deployKycSigner.ts.
 *
 * Checks before sending: the book's KasuKycSigner has code, `signingKey()` is the KMS key, its runtime code embeds this
 * deployment's KasuController (immutable), and the signer holds ROLE_KASU_ADMIN. Read back after.
 *
 * Usage (after `DEPLOY_WRITE_ADDRESSES=true npx hardhat --network base-eurc run scripts/deploy/deployKycSigner.ts`):
 *   npx hardhat --network base-eurc run scripts/deploy/setKycSignerDirect.ts
 * Env: KYC_SIGNER_KEY_ADDRESS overrides the expected signing key (default: the KMS key of every chain);
 * refused on a locked network (base-eurc, base-usdt).
 */
import hre from 'hardhat';
import { Contract, getAddress } from 'ethers';
import { KYC_KMS_ADDRESS } from '../_config/chains';
import { getAccounts } from '../_modules/getAccounts';
import { getDeploymentFilePath } from '../_utils/deploymentFileFactory';
import { readAddressBook } from '../_utils/deploymentRecovery';

const ROLE_KASU_ADMIN = '0x0000000000000000000000000000000000000000000000000000000000000000';

function fail(message: string): never {
    throw new Error(message);
}

async function main() {
    const network = hre.network.name;
    const book = readAddressBook(getDeploymentFilePath(network).filePath) ?? fail(`no address book for ${network}`);
    const allowListAddr = getAddress(book.KasuAllowList?.address ?? fail('KasuAllowList not in the book'));
    const controllerAddr = getAddress(book.KasuController?.address ?? fail('KasuController not in the book'));
    const kycSigner = getAddress(
        book.KasuKycSigner?.address ??
            fail('KasuKycSigner not in the book: run deployKycSigner.ts with DEPLOY_WRITE_ADDRESSES=true first'),
    );
    const [, admin] = await getAccounts(network); // refuses KYC_SIGNER_KEY_ADDRESS on a locked network
    const expectedKey = getAddress(process.env.KYC_SIGNER_KEY_ADDRESS || KYC_KMS_ADDRESS);
    const adminAddress = await admin.getAddress();
    const allowList = new Contract(
        allowListAddr,
        [
            'function txAuthDataSignerAddress() view returns (address)',
            'function setNexeraIDSigner(address signer_)',
        ],
        admin,
    );
    const controller = new Contract(
        controllerAddr,
        ['function hasRole(bytes32 role, address account) view returns (bool)'],
        hre.ethers.provider,
    );

    console.log(`\n=== Set KYC signer (pre-handover) — ${network} ===`);
    console.log(`KasuAllowList:   ${allowListAddr}`);
    console.log(`KasuController:  ${controllerAddr}`);
    console.log(`KasuKycSigner:   ${kycSigner}`);
    const current = getAddress(await allowList.txAuthDataSignerAddress());
    console.log(`current signer:  ${current}`);
    if (current === kycSigner) {
        console.log('\nThe allow list already uses this KasuKycSigner: nothing to do.');
        return;
    }

    const code = await hre.ethers.provider.getCode(kycSigner);
    if (code === '0x') fail(`KasuKycSigner ${kycSigner} has no code on this chain`);
    if (!code.toLowerCase().includes(controllerAddr.slice(2).toLowerCase()))
        fail(`KasuKycSigner ${kycSigner} is not bound to this deployment's controller ${controllerAddr}`);
    const key = getAddress(
        await new Contract(kycSigner, ['function signingKey() view returns (address)'], hre.ethers.provider).signingKey(),
    );
    if (key !== expectedKey) fail(`KasuKycSigner signingKey() is ${key}, expected ${expectedKey}`);
    if (!(await controller.hasRole(ROLE_KASU_ADMIN, adminAddress)))
        fail(`${adminAddress} does not hold ROLE_KASU_ADMIN: after deploy_3 use rotateKycSigner.ts (Safe batch)`);

    console.log(`signing key:     ${key} OK`);
    console.log(`sender:          ${adminAddress} (ROLE_KASU_ADMIN)`);
    const tx = await allowList.setNexeraIDSigner(kycSigner);
    const receipt = await tx.wait(1);
    if (!receipt || receipt.status !== 1) fail('setNexeraIDSigner failed');
    const after = getAddress(await allowList.txAuthDataSignerAddress());
    if (after !== kycSigner) fail(`read back ${after}, expected ${kycSigner}`);
    console.log(`\nsetNexeraIDSigner tx ${tx.hash}`);
    console.log(`allow list signer is now ${after} OK`);
}

main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
