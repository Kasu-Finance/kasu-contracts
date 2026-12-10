/**
 * Deployer guard for networks with `expectedDeployer` in chains.ts (base-eurc): deployer and admin must both be that
 * EOA. Printed before the first transaction so the owner can check the lines himself.
 */
import { getAddress } from 'ethers';

export interface DeployerGuardInput {
    network: string;
    expectedDeployer?: string; // chains.ts
    envExpectedDeployer?: string; // EXPECTED_DEPLOYER from the network's own env file
    deployer?: string;
    admin?: string;
}

/** Returns the lines to print; throws (after nothing is sent) when the guard fails. No-op without expectedDeployer. */
export function checkDeployerGuard(i: DeployerGuardInput): string[] {
    if (!i.expectedDeployer) return [];
    const expected = getAddress(i.expectedDeployer);
    const lines = [
        `deployer guard (${i.network}):`,
        `  expected deployer: ${expected}`,
        `  deployer (signer 0): ${i.deployer ?? '(none)'}`,
        `  admin    (signer 1): ${i.admin ?? '(none)'}`,
    ];
    const problems: string[] = [];
    if (i.envExpectedDeployer && getAddress(i.envExpectedDeployer) !== expected)
        problems.push(`EXPECTED_DEPLOYER in .${i.network}.env (${i.envExpectedDeployer}) differs from chains.ts`);
    if (!i.deployer) problems.push('no deployer signer: DEPLOYER_KEY missing from the network env file');
    else if (getAddress(i.deployer) !== expected) problems.push(`deployer ${i.deployer} is not ${expected}`);
    if (!i.admin) problems.push('no admin signer: ADMIN_KEY missing from the network env file');
    else if (getAddress(i.admin) !== expected) problems.push(`admin ${i.admin} is not ${expected}`);
    if (problems.length > 0) {
        throw new Error(
            [...lines, 'DEPLOYER GUARD FAILED, nothing sent:', ...problems.map((p) => `  - ${p}`)].join('\n'),
        );
    }
    return [...lines, '  OK: deployer = admin = expected'];
}
