import { getAccounts } from '../_modules/getAccounts';
import { CHAIN_CONFIGS } from '../_config/chains';

/**
 * Read-only checks (smoke test, validateDeployment) only: no signing script may use these two.
 * On a locked network (chains.ts `expectedDeployer`) both are that address, whatever the environment says: a
 * DEPLOYER_ADDRESS or ADMIN_ADDRESS meant for another network would make the check look at the wrong account.
 */

/** The deployer named without a key: chains.ts on a locked network, else `DEPLOYER_ADDRESS`. */
export function namedDeployer(networkName: string): string | undefined {
    return CHAIN_CONFIGS[networkName]?.expectedDeployer ?? process.env.DEPLOYER_ADDRESS;
}

/**
 * The phase-1 admin: the account deploy_1 makes ROLE_KASU_ADMIN holder and deploy_3 revokes (signer 1, `ADMIN_KEY`).
 * Read-only runs can name it with `ADMIN_ADDRESS` (no key needed). Returns '' when it cannot be determined.
 */
export async function resolvePhase1Admin(networkName: string): Promise<string> {
    const locked = CHAIN_CONFIGS[networkName]?.expectedDeployer;
    if (locked) return locked;
    if (process.env.ADMIN_ADDRESS) return process.env.ADMIN_ADDRESS;
    try {
        const signers = await getAccounts(networkName);
        return signers.length > 1 ? await signers[1].getAddress() : '';
    } catch {
        return '';
    }
}
