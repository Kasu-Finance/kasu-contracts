/**
 * Test-only contracts that hardhat compiles from `test/shared/` (see hardhat.config.ts) so local development can
 * deploy them. They have open mint / open clearing-state setters and must never exist on a real chain.
 */

/** Test-only contracts a script may deploy on a local network. */
export const TEST_ONLY_CONTRACTS = ['MockUSDC', 'SystemVariablesTestable'] as const;

/** Test contracts that must not be compiled for scripts at all (open price setter). */
export const NEVER_COMPILED_TEST_CONTRACTS = ['ManualKsuPrice'] as const;

/** Local development networks: the in-process hardhat network and a local node. */
export function isLocalNetworkName(networkName: string): boolean {
    return networkName === 'localhost' || networkName === 'hardhat';
}

/**
 * Throws when a script is about to deploy a test-only contract on a network that is not local. Called before the
 * first mock deployment: environment variables (`DEPLOY_MOCK_USDC`, `DEPLOY_SYSTEM_VARIABLES_TESTABLE`) can ask for
 * a mock, they can never get one on a real chain.
 */
export function assertTestMocksAllowed(
    networkName: string,
    requested: { mockUsdc: boolean; systemVariablesTestable: boolean },
): void {
    if (isLocalNetworkName(networkName)) return;
    const names: string[] = [];
    if (requested.mockUsdc) names.push('MockUSDC');
    if (requested.systemVariablesTestable) names.push('SystemVariablesTestable');
    if (names.length > 0) {
        throw new Error(
            `Refusing to deploy test-only contract(s) ${names.join(', ')} on "${networkName}": test mocks are ` +
                `deployable on local networks only (localhost, hardhat).`,
        );
    }
}
