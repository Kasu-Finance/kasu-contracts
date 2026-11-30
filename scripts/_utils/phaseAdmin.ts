import { getAccounts } from '../_modules/getAccounts';

/**
 * The phase-1 admin: the account deploy_1 makes ROLE_KASU_ADMIN holder and deploy_3 revokes (signer 1, `ADMIN_KEY`).
 * Read-only runs can name it with `ADMIN_ADDRESS` (no key needed). Returns '' when it cannot be determined.
 */
export async function resolvePhase1Admin(networkName: string): Promise<string> {
    if (process.env.ADMIN_ADDRESS) return process.env.ADMIN_ADDRESS;
    try {
        const signers = await getAccounts(networkName);
        return signers.length > 1 ? await signers[1].getAddress() : '';
    } catch {
        return '';
    }
}
