/**
 * Per-network env files (`scripts/_env/.<network>.env`) and where signer keys come from.
 *
 * Signer keys (DEPLOYER_KEY, ADMIN_KEY, ALICE_KEY, BOB_KEY) are read ONLY from the network's own file, with
 * `dotenv.parse`, and never go through `process.env`. Before 2026-12-10 hardhat.config.ts called `dotenv.config` for
 * every network file at load; dotenv never overwrites, so the first file that set a key won for every network
 * (`.base.env`'s DEPLOYER_KEY signed for base-eurc; an empty ADMIN_KEY was filled from another network's file).
 *
 * Every other variable in a network file (RPC URLs, addresses) still lands in `process.env` the way dotenv did it:
 * first file wins, an already-set variable is never overwritten.
 *
 * No function here logs or returns a key except `networkSignerKeys`, whose result goes straight into a Wallet.
 */
import fs from 'fs';
import path from 'path';
import * as dotenv from 'dotenv';

export const SIGNER_KEY_VARS = ['DEPLOYER_KEY', 'ADMIN_KEY', 'ALICE_KEY', 'BOB_KEY'] as const;
export type SignerKeyVar = (typeof SIGNER_KEY_VARS)[number];
export type SignerKeys = Record<SignerKeyVar, string>;

export const DEFAULT_ENV_DIR = path.join(__dirname, '..', '_env');

export function networkEnvPath(network: string, envDir: string = DEFAULT_ENV_DIR): string {
    return path.join(envDir, `.${network}.env`);
}

/** The parsed file, or {} when it does not exist. Never touches process.env. */
export function readNetworkEnv(network: string, envDir: string = DEFAULT_ENV_DIR): Record<string, string> {
    const file = networkEnvPath(network, envDir);
    if (!fs.existsSync(file)) return {};
    return dotenv.parse(fs.readFileSync(file));
}

/** The network's own signer keys ('' when its file does not set one). */
export function networkSignerKeys(network: string, envDir: string = DEFAULT_ENV_DIR): SignerKeys {
    const parsed = readNetworkEnv(network, envDir);
    const keys = {} as SignerKeys;
    for (const v of SIGNER_KEY_VARS) keys[v] = (parsed[v] ?? '').trim();
    return keys;
}

/** Hardhat `accounts` for a network: its own DEPLOYER_KEY, then its own ADMIN_KEY when it differs. */
export function hardhatNetworkAccounts(network: string, envDir: string = DEFAULT_ENV_DIR): string[] {
    const { DEPLOYER_KEY, ADMIN_KEY } = networkSignerKeys(network, envDir);
    const accounts: string[] = [];
    if (DEPLOYER_KEY) accounts.push(DEPLOYER_KEY);
    if (ADMIN_KEY && ADMIN_KEY !== DEPLOYER_KEY) accounts.push(ADMIN_KEY);
    return accounts;
}

/**
 * Loads the file's non-signer variables into `env` the way dotenv.config does (first wins, never overwrites).
 * Signer keys are skipped on purpose.
 */
export function loadNetworkEnvNonSigner(
    network: string,
    envDir: string = DEFAULT_ENV_DIR,
    env: NodeJS.ProcessEnv = process.env,
): void {
    const parsed = readNetworkEnv(network, envDir);
    for (const [k, v] of Object.entries(parsed)) {
        if ((SIGNER_KEY_VARS as readonly string[]).includes(k)) continue;
        if (env[k] === undefined) env[k] = v;
    }
}

/**
 * Comparison only (scripts/admin/compareSignerResolution.ts and its test): the signer keys `getAccounts` resolved before
 * 2026-12-10. dotenv.config filled process.env first-wins: the shell, then scripts/_env/.env, then every network file in
 * hardhat.config.ts order, then the network's own file; getAccounts then read process.env.
 */
export const LEGACY_HARDHAT_NETWORK_ORDER = ['base', 'xdc', 'xdc-usdc', 'plume'] as const;

export function legacySignerKeys(
    network: string,
    envDir: string = DEFAULT_ENV_DIR,
    shellEnv: NodeJS.ProcessEnv = {},
    order: readonly string[] = LEGACY_HARDHAT_NETWORK_ORDER,
): SignerKeys {
    const env: Record<string, string | undefined> = { ...shellEnv };
    const files = [path.join(envDir, '.env'), ...order.map((n) => networkEnvPath(n, envDir)), networkEnvPath(network, envDir)];
    for (const f of files) {
        if (!fs.existsSync(f)) continue;
        for (const [k, v] of Object.entries(dotenv.parse(fs.readFileSync(f)))) if (env[k] === undefined) env[k] = v;
    }
    const keys = {} as SignerKeys;
    for (const v of SIGNER_KEY_VARS) keys[v] = (env[v] ?? '').trim();
    return keys;
}
