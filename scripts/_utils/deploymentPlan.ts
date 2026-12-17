/**
 * Pure helpers (no network, no hardhat) for the atomic fresh deployment.
 *
 * Why this exists: the protocol's contracts reference each other in cycles. Immutables hold addresses (the
 * LendingPoolManager is built with the controller, the controller registers the LendingPoolManager, the
 * LendingPoolManager is initialized with the UserManager, the UserManager with the LendingPoolManager, ...), so
 * "deploy, then initialize in a second transaction" was the only order that worked, and it left an open
 * `initialize` on a fresh chain for anyone to front-run.
 *
 * The fix is address prediction. A proxy created by an EOA lives at `CREATE(deployer, nonce)`, so every address of the
 * deployment is known before the first transaction, because the order of transactions is fixed by `PlanStep`s. Every
 * proxy is then deployed WITH its initializer call in the proxy constructor (never open, not for one block), and
 * each address is checked against the plan right after it is created. A wrong prediction cannot leave anything
 * open: constructor-time initializers that read a not-yet-correct address revert (the controller verifies its
 * registry), and the run aborts on the first address that differs.
 */
import { getAddress, getCreateAddress, parseUnits } from 'ethers';

/** One deployment step of the plan: a proxy or a beacon, normally two transactions (implementation, proxy). */
export interface PlanStep {
    /** Export name (the key in the deployment file). */
    name: string;
    /** Transactions the step sends from the deployer. The address-bearing contract is the last one. Default 2. */
    txs?: number;
}

export interface PlannedAddress {
    name: string;
    /** Deployer nonce expected when the step starts. */
    startNonce: number;
    /** Address the step's proxy or beacon will have. */
    address: string;
}

/** Predicts the address of every step from the deployer address and the deployer's next nonce. */
export function planAddresses(
    deployer: string,
    firstNonce: number,
    steps: PlanStep[],
): PlannedAddress[] {
    const seen = new Set<string>();
    const out: PlannedAddress[] = [];
    let nonce = firstNonce;
    for (const step of steps) {
        if (seen.has(step.name)) {
            throw new Error(`Deployment plan lists ${step.name} twice`);
        }
        seen.add(step.name);
        const txs = step.txs ?? 2;
        if (!Number.isInteger(txs) || txs < 1) {
            throw new Error(`Deployment plan step ${step.name} has invalid tx count ${txs}`);
        }
        out.push({
            name: step.name,
            startNonce: nonce,
            address: getCreateAddress({ from: deployer, nonce: nonce + txs - 1 }),
        });
        nonce += txs;
    }
    return out;
}

/** Turns a plan into a name -> address map. */
export function planToMap(plan: PlannedAddress[]): Record<string, string> {
    return Object.fromEntries(plan.map((p) => [p.name, p.address]));
}

/** Throws unless the deployer is at the nonce the plan expects for this step (nothing else sent in between). */
export function assertNonce(name: string, expected: number, actual: number): void {
    if (expected !== actual) {
        throw new Error(
            `Deployment plan broken before ${name}: deployer nonce is ${actual}, plan expects ${expected}. ` +
                `Another transaction was sent from the deployer, or an implementation was reused. Nothing was left ` +
                `open (every proxy initializes in its constructor); start again with a fresh deployer nonce.`,
        );
    }
}

export interface BeforeSend {
    name: string;
    deployer: string;
    startNonce: number;
    planned: string;
    latestNonce: number;
    pendingNonce: number;
}

/**
 * Checked immediately before a step's first transaction: the deployer has nothing in flight, sits exactly at the
 * step's nonce, and the planned address is the CREATE address of the step's proxy transaction (startNonce + 1).
 * The transactions themselves also carry pinned nonces, so a transaction that slips in later fails to send.
 */
export function assertBeforeSend(c: BeforeSend): void {
    assertNonce(c.name, c.startNonce, c.latestNonce);
    assertNonce(c.name, c.startNonce, c.pendingNonce);
    assertPlannedAddress(
        c.name,
        c.planned,
        getCreateAddress({ from: c.deployer, nonce: c.startNonce + 1 }),
    );
}

/** Throws unless the deployed address is the planned one. */
export function assertPlannedAddress(name: string, planned: string, actual: string): void {
    if (getAddress(planned) !== getAddress(actual)) {
        throw new Error(
            `${name} deployed at ${actual}, the plan predicted ${planned}. Aborting: addresses already embedded in ` +
                `other contracts would be wrong.`,
        );
    }
}

export type DeploymentMode = 'full' | 'lite';

export interface PlanOptions {
    mode: DeploymentMode;
    /** Local networks only: a MockUSDC proxy is part of the deployment. */
    deployMockUsdc: boolean;
}

/**
 * The ordered deployment steps. Order rules, all enforced by the controller / SystemVariables initializers:
 * - the LendingPoolManager exists (has code) before the KasuController is initialized: the controller verifies
 *   its registry through `kasuController()` and `isLendingPool(address)`;
 * - the KsuPrice exists before SystemVariables is initialized (it reads the price);
 * - everything else is only referenced by address, which the plan already knows.
 */
export function deploymentSteps(options: PlanOptions): PlanStep[] {
    const full = options.mode === 'full';
    const steps: string[] = [];
    if (full) steps.push('KSU');
    if (options.deployMockUsdc) steps.push('USDC');
    steps.push('KSULocking', 'KsuPrice', 'SystemVariables', 'FixedTermDeposit', 'UserLoyaltyRewards', 'Swapper');
    steps.push('LendingPoolManager', 'KasuController', 'UserManager', 'FeeManager', 'KasuAllowList');
    steps.push('ClearingCoordinator', 'AcceptedRequestsCalculation');
    steps.push('LendingPool', 'PendingPool', 'LendingPoolTranche', 'LendingPoolFactory');
    if (full) steps.push('KSULockBonus');
    steps.push('KasuPoolExternalTVL');
    return steps.map((name) => ({ name }));
}

/**
 * Export names whose proxy must NOT be at initializer version 0 after a deployment. Contracts that have no
 * initializer at all (Swapper, FeeManager, ClearingCoordinator, AcceptedRequestsCalculation, LendingPoolFactory and the
 * Lite KSULocking, KsuPrice, UserLoyaltyRewards) are not listed: version 0 is their only state.
 */
export function requiredInitializedProxies(options: PlanOptions): string[] {
    const names = [
        'KasuController',
        'SystemVariables',
        'FixedTermDeposit',
        'LendingPoolManager',
        'UserManager',
        'KasuAllowList',
        'KasuPoolExternalTVL',
    ];
    if (options.deployMockUsdc) names.push('USDC');
    if (options.mode === 'full') {
        names.push('KSU', 'KSULocking', 'KsuPrice', 'UserLoyaltyRewards', 'KSULockBonus');
    }
    return names;
}

/** OpenZeppelin v5 `Initializable` storage slot (ERC-7201 namespace `openzeppelin.storage.Initializable`). */
export const INITIALIZABLE_SLOT =
    '0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00';

/** The initialized version stored in the low 64 bits of the Initializable slot (type(uint64).max = disabled). */
export function parseInitializedVersion(slotWord: string): bigint {
    return BigInt(slotWord) & ((1n << 64n) - 1n);
}

export interface InitCheck {
    name: string;
    passed: boolean;
    message: string;
}

/** Pure evaluation of "no proxy is left at initializer version 0". `versions` is name -> version, undefined if the
 * proxy is not in the deployment file. */
export function evaluateInitVersions(
    required: string[],
    versions: Record<string, bigint | undefined>,
): InitCheck[] {
    return required.map((name) => {
        const version = versions[name];
        if (version === undefined) {
            return { name, passed: false, message: `${name}: not in the deployment` };
        }
        if (version === 0n) {
            return { name, passed: false, message: `${name}: proxy is NOT initialized (initializer version 0)` };
        }
        return { name, passed: true, message: `${name}: initialized (version ${version})` };
    });
}

/**
 * Resolves the initial KSU price for a full deployment. Fresh full deployments must set a price in the proxy
 * constructor (`initializePrice`), otherwise the price proxy would stay at version 0. Local networks default to a
 * fixed development price so the full mode runs without configuration.
 */
export function resolveKsuInitialPrice(
    raw: string | undefined,
    isLocal: boolean,
): string {
    const value = raw && raw.trim() !== '' ? raw.trim() : isLocal ? '0.1' : '';
    if (value === '') {
        throw new Error(
            'KSU_INITIAL_PRICE is required for a full deployment: the KsuPrice proxy is initialized in its ' +
                'constructor with this price (decimal USD per KSU, within 0.000001 and 1000000).',
        );
    }
    if (!/^\d+(\.\d{1,18})?$/.test(value)) {
        throw new Error(`KSU_INITIAL_PRICE "${value}" is not a decimal number with at most 18 decimals`);
    }
    // KsuPriceManual accepts [0.000001, 1000000] USD (18 decimals); fail before the first transaction.
    const wei = parseUnits(value, 18);
    if (wei < 10n ** 12n || wei > 10n ** 24n) {
        throw new Error(`KSU_INITIAL_PRICE ${value} is outside 0.000001 .. 1000000`);
    }
    return value;
}

export const EPOCH_DURATION_SECONDS = 7 * 24 * 3600;

/**
 * The `initialEpochStartTimestamp` deploy_1 passes to `SystemVariables.initialize`, which accepts only
 * `[chainNow - 1 week + 1, chainNow]`. `configured` undefined: `chainNow - 4 days` (no alignment, local use).
 * `configured` inside the window: used as is. `configured` older (the canonical anchor of a new deployment): the latest
 * epoch boundary of that anchor at or before `chainNow`, so epoch start times are already identical to the second and
 * only the epoch NUMBER differs (`needsAnchorMigration`; `scripts/deploy/alignEpochAnchor.ts` fixes it). A future
 * anchor is refused. `chainNow` is the latest block's timestamp, not the local clock.
 */
export function resolveInitialEpochStart(
    configured: number | undefined,
    chainNow: number,
): { timestamp: number; needsAnchorMigration: boolean } {
    if (configured === undefined) {
        return { timestamp: chainNow - 4 * 24 * 3600, needsAnchorMigration: false };
    }
    if (configured > chainNow) {
        throw new Error(`initialEpochStartTimestamp ${configured} is after the chain's time ${chainNow}`);
    }
    if (configured + EPOCH_DURATION_SECONDS > chainNow) {
        return { timestamp: configured, needsAnchorMigration: false };
    }
    const epochs = Math.floor((chainNow - configured) / EPOCH_DURATION_SECONDS);
    return { timestamp: configured + epochs * EPOCH_DURATION_SECONDS, needsAnchorMigration: true };
}

/** No anchor-dependent step may start this close before an epoch boundary (Thursday 06:00 UTC). */
export const EPOCH_BOUNDARY_MARGIN_SECONDS = 30 * 60;

/** Seconds from chainNow to the next epoch boundary of the anchor's weekly grid (never 0: on a boundary = a week). */
export function secondsToNextEpochBoundary(anchor: number, chainNow: number): number {
    const into = (((chainNow - anchor) % EPOCH_DURATION_SECONDS) + EPOCH_DURATION_SECONDS) % EPOCH_DURATION_SECONDS;
    return EPOCH_DURATION_SECONDS - into;
}

/**
 * Refuses within `margin` seconds before an epoch boundary: the epoch start a script computed could be one week stale
 * by the time its transaction lands, and the epoch gate would compare across a boundary.
 */
export function assertClearOfEpochBoundary(
    anchor: number,
    chainNow: number,
    step: string,
    margin: number = EPOCH_BOUNDARY_MARGIN_SECONDS,
): void {
    const left = secondsToNextEpochBoundary(anchor, chainNow);
    if (left <= margin) {
        const at = new Date((chainNow + left) * 1000).toISOString();
        throw new Error(
            `${step}: the next epoch boundary (${at}) is ${Math.floor(left / 60)} min away; refusing within ` +
                `${margin / 60} min of it. Start again after the boundary.`,
        );
    }
}

/** Env variables that override a chain's addresses in getChainConfig. */
export const ADDRESS_OVERRIDE_VARS = ['USDC_ADDRESS', 'NEXERA_ID_SIGNER', 'WRAPPED_NATIVE_ADDRESS'] as const;

/** A locked production network takes its asset, signer and wrapped-native addresses from chains.ts only. */
export function assertNoAddressOverrides(network: string, env: NodeJS.ProcessEnv = process.env): void {
    const set = ADDRESS_OVERRIDE_VARS.filter((v) => (env[v] ?? '') !== '');
    if (set.length > 0) {
        throw new Error(
            `${network}: ${set.join(', ')} set in the environment would override chains.ts. Unset ` +
                `${set.length === 1 ? 'it' : 'them'} (shell and scripts/_env/ files) and run again.`,
        );
    }
}

/** Contract name behind an export name in a deployment mode (the Lite contracts replace five of them). */
export function contractNameFor(exportName: string, mode: DeploymentMode): string {
    const lite: Record<string, string> = {
        KSULocking: 'KSULockingLite',
        KsuPrice: 'KsuPriceLite',
        UserManager: 'UserManagerLite',
        UserLoyaltyRewards: 'UserLoyaltyRewardsLite',
        FeeManager: 'ProtocolFeeManagerLite',
    };
    if (mode === 'lite') return lite[exportName] ?? exportName;
    return exportName === 'KsuPrice' ? 'KsuPriceManual' : exportName;
}
