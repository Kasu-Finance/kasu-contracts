import * as hre from 'hardhat';
import * as dotenv from 'dotenv';
import { JsonRpcProvider, Signer, Wallet } from 'ethers';

export async function getAccounts(networkName: string) {
    const envPath = `${__dirname}/../_env/.${networkName}.env`;
    dotenv.config({ path: envPath });

    const forkDeployer = process.env.FORK_DEPLOYER;
    if (forkDeployer) {
        return forkDeployerSigners(forkDeployer);
    }

    const signers: Signer[] = await hre.ethers.getSigners();

    // replace with env vars
    const deployerKey = process.env.DEPLOYER_KEY ?? '';
    const adminKey = process.env.ADMIN_KEY ?? '';
    const aliceKey = process.env.ALICE_KEY ?? '';
    const bobKey = process.env.BOB_KEY ?? '';

    if (deployerKey) signers[0] = new Wallet(deployerKey, hre.ethers.provider);
    if (adminKey) signers[1] = new Wallet(adminKey, hre.ethers.provider);
    if (aliceKey) signers[2] = new Wallet(aliceKey, hre.ethers.provider);
    if (bobKey) signers[3] = new Wallet(bobKey, hre.ethers.provider);

    return signers;
}

/**
 * Fork rehearsal only: `FORK_DEPLOYER=<address>` makes that address both deployer and admin (signer 0 and 1), signed
 * by the local fork node itself (anvil `--auto-impersonate` or `anvil_impersonateAccount`), so a rehearsal runs as the
 * real deployer, from its real nonce, without its key. Refused unless the network URL is 127.0.0.1 or localhost.
 */
async function forkDeployerSigners(address: string): Promise<Signer[]> {
    const url = (hre.network.config as { url?: string }).url;
    let host = '';
    try {
        host = url ? new URL(url).hostname : '';
    } catch {
        host = '';
    }
    if (host !== '127.0.0.1' && host !== 'localhost') {
        throw new Error('FORK_DEPLOYER is for a local fork only: the network URL is not 127.0.0.1 or localhost');
    }
    const provider = new JsonRpcProvider(url, undefined, { staticNetwork: true });
    await provider.send('anvil_impersonateAccount', [address]);
    const signer = await provider.getSigner(address);
    return [signer, signer];
}
