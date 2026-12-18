/**
 * Locked networks: every chains.ts entry with `expectedDeployer` (base-eurc, base-usdt). There chains.ts is the ONLY
 * source of deployment settings. A variable that would change what is deployed, who gets power, or what a check compares
 * against is refused before anything is sent.
 *
 * Every network's env file loads into one process.env (hardhat.config.ts, first file wins), so a line meant for `base`
 * or `xdc` also reaches these networks.
 *
 * The refusal runs from three places, so that no script can skip it:
 *   - hardhat.config.ts, for every `hardhat --network <locked> ...` command, before the script starts;
 *   - getChainConfig (chains.ts);
 *   - getAccounts (scripts/_modules/getAccounts.ts), after it loaded the network's own file.
 * New override in a script? Add it here. test/scripts/lockedNetwork.test.ts fails on an unclassified one.
 */
import fs from 'fs';
import path from 'path';
import * as dotenv from 'dotenv';
import { DEFAULT_ENV_DIR } from '../_utils/networkEnv';

/** Refused whenever set. */
export const REFUSED_VARS = [
    // getChainConfig
    'USDC_ADDRESS',
    'WRAPPED_NATIVE_ADDRESS',
    'NEXERA_ID_SIGNER',
    'KASU_MULTISIG',
    'POOL_MANAGER_MULTISIG',
    'POOL_ADMIN_MULTISIG',
    'PROTOCOL_FEE_CLAIMER',
    'PROTOCOL_FEE_RECEIVER',
    'LENDING_POOL_ADDRESSES', // a fork rehearsal uses FORK_LENDING_POOL_ADDRESSES (scripts/_utils/forkPools.ts)
    // deploy_1
    'EXTERNAL_TVL_BASE_URI',
    'KSU_INITIAL_PRICE',
    // KYC signer: deployKycSigner, setKycSignerDirect, rotateKycSigner
    'KYC_SIGNER_KEY_ADDRESS',
    'KYC_SIGNER_ADDRESS',
    'ROLLBACK_SIGNER_ADDRESS',
    'KASU_ADMIN_SAFE',
    // what the checks compare against: epochGate, validateDeployment
    'EPOCH_REFERENCE_NETWORK',
    'ADDRESS_BOOK',
    // pool roles come only from the Safe batches (grantLendingPoolRole)
    'ACCOUNT_ADDRESS',
    // signs without the deployer guard (deployKasuToken, fork only); a rehearsal here uses FORK_DEPLOYER
    'KASU_FORK_IMPERSONATE',
    'ROLLOUT_FORK_DEPLOYER', // the same in deployImplementations
    // the upgrades plugin would read and write its manifest elsewhere, so .openzeppelin/base.json would miss the stack
    'MANIFEST_DEFAULT_DIR',
] as const;

type LockedSettings = { deploymentMode: string; isTestnet: boolean; kasuMultisig: string };

/** Refused unless equal to this value (case ignored). */
export const FIXED_VARS: Record<string, (c: LockedSettings) => string> = {
    DEPLOYMENT_MODE: (c) => c.deploymentMode,
    IS_TESTNET: (c) => String(c.isTestnet),
    NEW_PROXY_ADMIN_OWNER: (c) => c.kasuMultisig, // transferAllProxyAdminOwnership
    DEPLOY_MOCK_USDC: () => 'false',
    DEPLOY_SYSTEM_VARIABLES_TESTABLE: () => 'false',
    DEPLOY_UPDATES: () => 'false', // upgrades go through the Safe, never from a deploy_1 re-run
    USDC_IS_MOCK: () => 'false',
};

/** Where a variable is set: the env files that name it (any network's file reaches every network), else the shell. */
function whereSet(name: string, value: string, envDir: string): string {
    const files = (fs.existsSync(envDir) ? fs.readdirSync(envDir) : [])
        .filter((f) => f === '.env' || (f.startsWith('.') && f.endsWith('.env')))
        .sort()
        .map((f) => ({ f, value: dotenv.parse(fs.readFileSync(path.join(envDir, f)))[name] ?? '' }))
        .filter((x) => x.value !== '');
    const places = files.map((x) => `scripts/_env/${x.f}`);
    if (!files.some((x) => x.value === value)) places.unshift('the shell');
    return places.join(' and ');
}

/** Throws when the environment would override a locked network's settings. An empty value counts as not set. */
export function assertNoOverrides(
    network: string,
    config: LockedSettings,
    env: NodeJS.ProcessEnv = process.env,
    envDir: string = DEFAULT_ENV_DIR,
): void {
    const isSet = (v: string) => (env[v] ?? '') !== '';
    const problems = [
        ...REFUSED_VARS.filter(isSet).map((v) => ({ v, rule: '' })),
        ...Object.entries(FIXED_VARS)
            .filter(([v, expected]) => isSet(v) && env[v]!.toLowerCase() !== expected(config).toLowerCase())
            .map(([v, expected]) => ({ v, rule: ` (only ${expected(config)} is accepted)` })),
    ];
    if (problems.length === 0) return;
    throw new Error(
        `${network}: OVERRIDE REFUSED, nothing sent. Only scripts/_config/chains.ts sets this network up.\n` +
            problems
                .map(({ v, rule }) => `  - ${network}: remove ${v}${rule} from ${whereSet(v, env[v]!, envDir)}`)
                .join('\n'),
    );
}
