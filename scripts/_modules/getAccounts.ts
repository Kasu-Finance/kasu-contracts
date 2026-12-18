import * as hre from 'hardhat';
import { JsonRpcProvider, Signer, Wallet } from 'ethers';
import { loadNetworkEnvNonSigner, networkSignerKeys, readNetworkEnv } from '../_utils/networkEnv';
import { checkDeployerGuard } from '../_utils/deployerGuard';
import { assertLockedNetworkClean, CHAIN_CONFIGS } from '../_config/chains';
import { assertLockedRpcUrl } from '../_config/lockedRpc';

/**
 * Signers for a network: keys come ONLY from scripts/_env/.<network>.env (scripts/_utils/networkEnv.ts), never from
 * process.env or another network's file. On a network with `expectedDeployer` (base-eurc) the deployer guard prints
 * deployer/admin and throws unless both are that address, before any caller can send a transaction; environment
 * overrides of its chains.ts settings, and a local or private RPC outside a fork rehearsal, are refused first.
 */
export async function getAccounts(networkName: string) {
    loadNetworkEnvNonSigner(networkName); // its other variables, as dotenv.config did (first wins)
    assertLockedNetworkClean(networkName);
    assertLockedRpcUrl(networkName, (hre.network.config as { url?: string }).url);
    const signers = await resolveSigners(networkName);
    const expectedDeployer = CHAIN_CONFIGS[networkName]?.expectedDeployer;
    if (expectedDeployer) {
        const lines = checkDeployerGuard({
            network: networkName,
            expectedDeployer,
            envExpectedDeployer: readNetworkEnv(networkName).EXPECTED_DEPLOYER,
            deployer: signers[0] ? await signers[0].getAddress() : undefined,
            admin: signers[1] ? await signers[1].getAddress() : undefined,
        });
        for (const l of lines) console.log(l);
    }
    return signers;
}

async function resolveSigners(networkName: string): Promise<Signer[]> {
    const forkDeployer = process.env.FORK_DEPLOYER;
    if (forkDeployer) {
        return forkDeployerSigners(forkDeployer);
    }

    const signers: Signer[] = await hre.ethers.getSigners();
    const keys = networkSignerKeys(networkName);

    if (keys.DEPLOYER_KEY) signers[0] = new Wallet(keys.DEPLOYER_KEY, hre.ethers.provider);
    if (keys.ADMIN_KEY) signers[1] = new Wallet(keys.ADMIN_KEY, hre.ethers.provider);
    if (keys.ALICE_KEY) signers[2] = new Wallet(keys.ALICE_KEY, hre.ethers.provider);
    if (keys.BOB_KEY) signers[3] = new Wallet(keys.BOB_KEY, hre.ethers.provider);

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
