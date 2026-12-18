/**
 * Pure logic of the 2026-11 upgrade batch (no network, no hardhat runtime): which contracts each deployment upgrades,
 * the canonical order of the Safe batch, the encoding of every call, the guard's pre- and post-conditions, the order
 * rules every stage note imposes, and the human-readable summary. Unit-tested offline by
 * `test/scripts/upgradeBatch.test.ts` (`npm run test:scripts`).
 *
 * The chain reads live in `buildUpgradeBatch.ts`; the snapshot and bytecode helpers are the K-1 ones
 * (`scripts/recovery/k1/repairBatchLib.ts`, `chainReads.ts`).
 */
import { AbiCoder, getAddress, Interface, keccak256 } from 'ethers';
import {
    MigrationPool,
    Snapshot,
    sortAddresses,
} from '../recovery/k1/repairBatchLib';

/* ========== deployments ========== */

export type Variant = 'full' | 'lite';

/**
 * The live deployments. Plume is retired and never targeted. `base-eurc` (Lite, EURC on Base) was deployed after the
 * 2026-11 batch, already at its code: it is listed so later upgrade cycles include it. `base-usdt` (Lite, USDT on Base)
 * is prepared on the same terms.
 */
export const DEPLOYMENTS: Record<string, { variant: Variant; label: string }> =
    {
        base: { variant: 'full', label: 'Base' },
        'base-eurc': { variant: 'lite', label: 'Base EURC' },
        'base-usdt': { variant: 'lite', label: 'Base USDT' },
        xdc: { variant: 'lite', label: 'XDC AUDD' },
        'xdc-usdc': { variant: 'lite', label: 'XDC USDC' },
    };

export function variantFor(network: string): Variant {
    const d = DEPLOYMENTS[network];
    if (!d) throw new Error(`no upgrade batch defined for network ${network}`);
    return d.variant;
}

/** Address-book keys of the proxies and beacons the batch upgrades. */
export type UpgradeKey =
    | 'LendingPoolManager'
    | 'KasuController'
    | 'KasuPoolExternalTVL'
    | 'SystemVariables'
    | 'LendingPool'
    | 'PendingPool'
    | 'LendingPoolTranche'
    | 'UserManager'
    | 'UserLoyaltyRewards'
    | 'KsuPrice'
    | 'KSULockBonus'
    | 'KSULocking'
    | 'FeeManager'
    | 'FixedTermDeposit';

/** Keys of the implementations file written by `deployImplementations.ts`. */
export type ImplementationKey =
    | UpgradeKey
    | 'FixedTermDepositShareReturn'
    | 'UpgradeBatchGuard';

export type UpgradeTarget = {
    key: UpgradeKey;
    kind: 'proxy' | 'beacon';
    /** Fully qualified name of the contract the new implementation must be. */
    contract: string;
    /**
     * Initializer versions the proxy may be at before the batch (`reinitializer(n)` calls need a lower one); undefined
     * when the upgrade calls no initializer.
     */
    versionsBefore?: number[];
    /** Version the proxy must be at after the batch. */
    versionAfter?: number;
};

const C = {
    LendingPoolManager:
        'src/core/lendingPool/LendingPoolManager.sol:LendingPoolManager',
    KasuController: 'src/shared/access/KasuController.sol:KasuController',
    KasuPoolExternalTVL:
        'src/token/KasuPoolExternalTVL.sol:KasuPoolExternalTVL',
    SystemVariables: 'src/core/SystemVariables.sol:SystemVariables',
    LendingPool: 'src/core/lendingPool/LendingPool.sol:LendingPool',
    PendingPool: 'src/core/lendingPool/PendingPool.sol:PendingPool',
    LendingPoolTranche:
        'src/core/lendingPool/LendingPoolTranche.sol:LendingPoolTranche',
    UserManager: 'src/core/UserManager.sol:UserManager',
    UserManagerLite: 'src/core/UserManagerLite.sol:UserManagerLite',
    UserLoyaltyRewards: 'src/core/UserLoyaltyRewards.sol:UserLoyaltyRewards',
    UserLoyaltyRewardsLite:
        'src/core/UserLoyaltyRewardsLite.sol:UserLoyaltyRewardsLite',
    KsuPriceManual: 'src/core/KsuPriceManual.sol:KsuPriceManual',
    KSULockBonus: 'src/locking/KSULockBonus.sol:KSULockBonus',
    KSULocking: 'src/locking/KSULocking.sol:KSULocking',
    KSULockingLite: 'src/locking/KSULockingLite.sol:KSULockingLite',
    FeeManager: 'src/core/FeeManager.sol:FeeManager',
    FixedTermDeposit:
        'src/core/lendingPool/FixedTermDeposit.sol:FixedTermDeposit',
    FixedTermDepositShareReturn:
        'src/core/lendingPool/recovery/FixedTermDepositShareReturn.sol:FixedTermDepositShareReturn',
    UpgradeBatchGuard:
        'src/core/upgrade/UpgradeBatchGuard.sol:UpgradeBatchGuard',
} as const;
export const CONTRACTS = C;

/**
 * What each deployment upgrades: every deployed contract whose compiled code differs from 18bc1c4 (pinned by
 * `test/bytecode-baseline/18bc1c4.json` and its unit test). Lite runs the Lite UserManager, UserLoyaltyRewards,
 * KSULocking, KsuPrice and FeeManager and has no KASU wiring; of these, the KsuPrice and FeeManager Lite contracts are
 * unchanged and stay (bytecode-checked). The Lite KSULocking (no state, no initializer) gains the views the new code
 * calls and is upgraded plainly. Its KSULockBonus proxy runs the full contract, deployed uninitialized: it is upgraded
 * with no initializer call (the new `initialize` runs only through the proxy admin). On Base, FeeManager is upgraded
 * with KSULocking: each calls functions only the other's new code has. The Base KsuPrice proxy is not a target: the
 * separate price-fix batch (`buildPriceFixBatch.ts`, executed first) moves it to `KsuPriceManual` (see `PRE_UPGRADED`).
 */
export function upgradeTargets(variant: Variant): UpgradeTarget[] {
    const common: UpgradeTarget[] = [
        {
            key: 'LendingPoolManager',
            kind: 'proxy',
            contract: C.LendingPoolManager,
        },
        // initializeLendingPoolRegistry is reinitializer(2)
        {
            key: 'KasuController',
            kind: 'proxy',
            contract: C.KasuController,
            versionsBefore: [1],
            versionAfter: 2,
        },
        {
            key: 'KasuPoolExternalTVL',
            kind: 'proxy',
            contract: C.KasuPoolExternalTVL,
        },
        { key: 'SystemVariables', kind: 'proxy', contract: C.SystemVariables },
        { key: 'LendingPool', kind: 'beacon', contract: C.LendingPool },
        { key: 'PendingPool', kind: 'beacon', contract: C.PendingPool },
        {
            key: 'LendingPoolTranche',
            kind: 'beacon',
            contract: C.LendingPoolTranche,
        },
        // migrateActiveTranches is reinitializer(3); live proxies are at 2
        {
            key: 'UserManager',
            kind: 'proxy',
            contract: variant === 'full' ? C.UserManager : C.UserManagerLite,
            versionsBefore: [2],
            versionAfter: 3,
        },
        {
            key: 'UserLoyaltyRewards',
            kind: 'proxy',
            contract:
                variant === 'full'
                    ? C.UserLoyaltyRewards
                    : C.UserLoyaltyRewardsLite,
        },
        {
            key: 'FixedTermDeposit',
            kind: 'proxy',
            contract: C.FixedTermDeposit,
        },
    ];
    // plain upgrade, no initializer: stays at version 0 (or 1 if the old initializer ran)
    if (variant === 'lite')
        return [
            ...common,
            {
                key: 'KSULockBonus',
                kind: 'proxy',
                contract: C.KSULockBonus,
                versionsBefore: [0, 1],
            },
            // no initializer and no state: a plain upgrade
            { key: 'KSULocking', kind: 'proxy', contract: C.KSULockingLite },
        ];
    return [
        ...common,
        // initialize is reinitializer(2): uninitialized on Base, or initialized once by the old code
        {
            key: 'KSULockBonus',
            kind: 'proxy',
            contract: C.KSULockBonus,
            versionsBefore: [0, 1],
            versionAfter: 2,
        },
        // migrateKsuToken is reinitializer(2)
        {
            key: 'KSULocking',
            kind: 'proxy',
            contract: C.KSULocking,
            versionsBefore: [1],
            versionAfter: 2,
        },
        // no initializer; needs the new KSULocking (activateMaturedFeeShares, canDistributeFees) and vice versa
        { key: 'FeeManager', kind: 'proxy', contract: C.FeeManager },
    ];
}

/**
 * Contracts a separate, earlier Safe batch has already moved to their new code: the upgrade batch does not upgrade them
 * again, but requires them on exactly this contract (as compiled here, with the address book's immutables) at exactly
 * this initializer version. Base: `KsuPrice` runs `KsuPriceManual`, initialized once by the price-fix batch.
 */
export const PRE_UPGRADED: Record<
    Variant,
    { key: UpgradeKey; contract: string; version: number; by: string }[]
> = {
    full: [
        {
            key: 'KsuPrice',
            contract: C.KsuPriceManual,
            version: 1,
            by: 'scripts/rollout/buildPriceFixBatch.ts',
        },
    ],
    lite: [],
};

/** Implementation keys the implementations file must provide for a variant. */
export function requiredImplementations(variant: Variant): ImplementationKey[] {
    const keys: ImplementationKey[] = [
        ...upgradeTargets(variant).map((t) => t.key),
        'UpgradeBatchGuard',
    ];
    if (variant === 'full') keys.push('FixedTermDepositShareReturn');
    return keys;
}

/** Fully qualified contract name expected at each implementation key. */
export function implementationContract(
    variant: Variant,
    key: ImplementationKey,
): string {
    if (key === 'UpgradeBatchGuard') return C.UpgradeBatchGuard;
    if (key === 'FixedTermDepositShareReturn')
        return C.FixedTermDepositShareReturn;
    const pre = PRE_UPGRADED[variant].find((p) => p.key === key);
    if (pre) return pre.contract;
    const t = upgradeTargets(variant).find((x) => x.key === key);
    if (!t) throw new Error(`${key} is not upgraded on ${variant}`);
    return t.contract;
}

/* ========== constants mirrored from Solidity (checked against the artifacts in the tests) ========== */

export const MAX_PERFORMANCE_FEE = 50_00n;
export const KSU_PRICE_MIN = 10n ** 12n;
export const KSU_PRICE_MAX = 10n ** 24n;
export const MAX_EXTERNAL_TVL_PER_POOL = (1n << 128n) - 1n;
export const MAX_EPOCH_REWARD_CAP = 10n ** 27n;
export const ROLE_KSU_PRICE_SETTER = keccak256(
    Buffer.from('ROLE_KSU_PRICE_SETTER'),
);
export const POOL_ROLES: Record<string, string> = {
    ROLE_POOL_ADMIN: keccak256(Buffer.from('ROLE_POOL_ADMIN')),
    ROLE_POOL_MANAGER: keccak256(Buffer.from('ROLE_POOL_MANAGER')),
    ROLE_POOL_FUNDS_MANAGER: keccak256(Buffer.from('ROLE_POOL_FUNDS_MANAGER')),
    ROLE_POOL_CLEARING_MANAGER: keccak256(
        Buffer.from('ROLE_POOL_CLEARING_MANAGER'),
    ),
};
/** `ClearingStatus.ENDED`. */
export const CLEARING_ENDED = 6;

/* ========== call fragments ========== */

const DEPLOYMENT_TUPLE =
    '(address controller,address lendingPoolManager,address clearingCoordinator,address systemVariables,address[] lendingPools)';
const POST_TUPLE =
    '(address userManager,address fixedTermDeposit,address externalTVL,address ksuPrice,uint256 expectedKsuPrice,' +
    '(address tranche,address[] holders)[] holders,address[] exactCustodyTranches,' +
    '(address beacon,address implementation)[] beacons,' +
    '(address target,bytes data,bool expectRevert,bytes32 resultHash)[] probes,' +
    '(address lendingPool,bytes32 role,address account)[] roles,bool expectPaused,address underlyingAsset,address ksuLocking)';

/** Every function the batches call, with the contract whose ABI must contain it (checked by the tests). */
export const FRAGMENTS = {
    upgradeAndCall: {
        abi: 'ProxyAdmin',
        f: 'function upgradeAndCall(address proxy, address implementation, bytes data)',
    },
    upgradeTo: {
        abi: 'UpgradeableBeacon',
        f: 'function upgradeTo(address newImplementation)',
    },
    initializeLendingPoolRegistry: {
        abi: C.KasuController,
        f: 'function initializeLendingPoolRegistry(address lendingPoolRegistry)',
    },
    migrateActiveTranches: {
        abi: C.UserManager,
        f: 'function migrateActiveTranches((address lendingPool,(address tranche,address[] holders)[] tranches)[] pools)',
    },
    syncUserFees: {
        abi: C.UserManager,
        f: 'function syncUserFees(address user)',
    },
    initializePrice: {
        abi: C.KsuPriceManual,
        f: 'function initializePrice(uint256 price)',
    },
    updateKsuEpochTokenPrice: {
        abi: C.SystemVariables,
        f: 'function updateKsuEpochTokenPrice()',
    },
    initializeBonus: {
        abi: C.KSULockBonus,
        f: 'function initialize(address ksuLocking, address ksuToken)',
    },
    migrateKsuToken: {
        abi: C.KSULocking,
        f: 'function migrateKsuToken(address newKsuToken)',
    },
    setKSULockBonus: {
        abi: C.KSULocking,
        f: 'function setKSULockBonus(address ksuBonusTokens)',
    },
    pause: { abi: C.KasuController, f: 'function pause()' },
    unpause: { abi: C.KasuController, f: 'function unpause()' },
    returnOrphanedShares: {
        abi: C.FixedTermDepositShareReturn,
        f: 'function returnOrphanedShares()',
    },
    clearUnregisteredExternalTVL: {
        abi: C.KasuPoolExternalTVL,
        f: 'function clearUnregisteredExternalTVL(address pool)',
    },
    setDoEmitRewards: {
        abi: C.UserLoyaltyRewards,
        f: 'function setDoEmitRewards(bool doEmitRewards_)',
    },
    forceCancelWithdrawalRequest: {
        abi: C.LendingPoolManager,
        f: 'function forceCancelWithdrawalRequest(address lendingPool, uint256 wNftID)',
    },
    checkBefore: {
        abi: C.UpgradeBatchGuard,
        f: `function checkBefore(${DEPLOYMENT_TUPLE} deployment, bool expectPaused)`,
    },
    checkAfter: {
        abi: C.UpgradeBatchGuard,
        f: `function checkAfter(${DEPLOYMENT_TUPLE} deployment, ${POST_TUPLE} post)`,
    },
} as const;
export type FragmentName = keyof typeof FRAGMENTS;

/** Views the probes call (only the new implementations answer them as expected). */
export const PROBE_FRAGMENTS = {
    kasuController: {
        abi: C.LendingPoolManager,
        f: 'function kasuController() view returns (address)',
    },
    lendingPoolRegistry: {
        abi: C.KasuController,
        f: 'function lendingPoolRegistry() view returns (address)',
    },
    MAX_EXTERNAL_TVL_PER_POOL: {
        abi: C.KasuPoolExternalTVL,
        f: 'function MAX_EXTERNAL_TVL_PER_POOL() view returns (uint256)',
    },
    performanceFeeAt: {
        abi: C.SystemVariables,
        f: 'function performanceFeeAt(uint256 epoch) view returns (uint256)',
    },
    userActiveTrancheCount: {
        abi: C.UserManager,
        f: 'function userActiveTrancheCount(address user) view returns (uint256)',
    },
    MAX_EPOCH_REWARD_CAP: {
        abi: C.UserLoyaltyRewards,
        f: 'function MAX_EPOCH_REWARD_CAP() view returns (uint256)',
    },
    maxEpochTotalReward: {
        abi: C.UserLoyaltyRewardsLite,
        f: 'function maxEpochTotalReward() view returns (uint256)',
    },
    totalUnclaimedRewards: {
        abi: C.UserLoyaltyRewards,
        f: 'function totalUnclaimedRewards() view returns (uint256)',
    },
    liteTotalUnclaimedRewards: {
        abi: C.UserLoyaltyRewardsLite,
        f: 'function totalUnclaimedRewards() view returns (uint256)',
    },
    MAX_KSU_PRICE: {
        abi: C.KsuPriceManual,
        f: 'function MAX_KSU_PRICE() view returns (uint256)',
    },
    ksuToken: {
        abi: C.KSULocking,
        f: 'function ksuToken() view returns (address)',
    },
    bonusKsuToken: {
        abi: C.KSULockBonus,
        f: 'function ksuToken() view returns (address)',
    },
    bonusKsuLocking: {
        abi: C.KSULockBonus,
        f: 'function ksuLocking() view returns (address)',
    },
    exitStoppedPoolFixedTermDeposit: {
        abi: C.FixedTermDeposit,
        f: 'function exitStoppedPoolFixedTermDeposit(address user, address lendingPool, uint256 fixedTermDepositId, uint256 arrayIndex)',
    },
    SHARE_RETURN_AMOUNT: {
        abi: C.FixedTermDepositShareReturn,
        f: 'function SHARE_RETURN_AMOUNT() view returns (uint256)',
    },
    liteCanDistributeFees: {
        abi: C.KSULockingLite,
        f: 'function canDistributeFees() view returns (bool)',
    },
    legacyKsuToken: {
        abi: C.KSULocking,
        f: 'function legacyKsuToken() view returns (address)',
    },
    rKSUTotalSupply: {
        abi: C.KSULocking,
        f: 'function totalSupply() view returns (uint256)',
    },
    eligibleRKSUForFees: {
        abi: C.KSULocking,
        f: 'function eligibleRKSUForFees() view returns (uint256)',
    },
    activeFeeShares: {
        abi: C.KSULocking,
        f: 'function activeFeeShares() view returns (uint256)',
    },
} as const;

/** `ILendingPoolErrors.OnlyLendingPoolManager()` selector: the new FixedTermDeposit's answer to an outside exit call. */
export const ONLY_LENDING_POOL_MANAGER_ERROR = 'error OnlyLendingPoolManager()';

const iface = (fragment: string) => new Interface([fragment]);
const fnName = (fragment: string) =>
    fragment.slice('function '.length, fragment.indexOf('('));

export function encodeCall(name: FragmentName, args: unknown[]): string {
    const f = FRAGMENTS[name].f;
    return iface(f).encodeFunctionData(fnName(f), args);
}

function encodeProbe(
    name: keyof typeof PROBE_FRAGMENTS,
    args: unknown[],
): string {
    const f = PROBE_FRAGMENTS[name].f;
    return iface(f).encodeFunctionData(fnName(f), args);
}

/* ========== inputs ========== */

export type DeploymentAddresses = {
    controller: string;
    lendingPoolManager: string;
    clearingCoordinator: string;
    systemVariables: string;
    fixedTermDeposit: string;
    externalTVL: string;
    userManager: string;
    userLoyaltyRewards: string;
    lendingPoolBeacon: string;
    pendingPoolBeacon: string;
    trancheBeacon: string;
    /** The pools' asset (the book's USDC entry: USDC on Base and XDC USDC, AUDD on XDC AUDD). */
    underlyingAsset: string;
    ksuLocking: string;
    ksuLockBonus: string;
    ksuPrice?: string;
    feeManager?: string;
};

export type TrancheHolders = { tranche: string; holders: string[] };
export type RoleCheck = { lendingPool: string; role: string; account: string };
export type OldTokenLock = { user: string; lockId: bigint; amount: bigint };

/**
 * KSULocking storage slots the Base builder reads before the token switch (pinned by
 * `KSULockingTokenSwitchTest.test_storageSlots_matchTheRolloutBuilder`): the token (deployed layout) and
 * `lastActivatedDay` (appended by the batch; 0 on a proxy that never ran the new code, which `migrateKsuToken` requires).
 */
export const KSU_LOCKING_SLOTS = {
    ksuToken: 50n,
    lastActivatedDay: 64n,
} as const;

/** Base only: the KASU wiring and the share return. */
export type FullInputs = {
    /** KASU address (pinned CREATE3 address; may have no code yet). */
    kasu: string;
    /**
     * Price of the already-fixed KsuPrice proxy at the build block, 18 decimals, inside [KSU_PRICE_MIN, KSU_PRICE_MAX].
     * The batch does not touch the price; the post-check requires it unchanged.
     */
    ksuPrice: bigint;
    /**
     * The old KSU token, which the live KSULocking holds (read at the build block). After the switch every lock open
     * before it is a legacy lock, paid out only in this token; nothing per lock is in the batch (S-lockswitch).
     */
    oldKsu: string;
    /** The orphaned fixed term share return (lender, tranche, exact amount = the temporary implementation's immutables). */
    shareReturn: { lender: string; tranche: string; amount: bigint };
};

export type BatchInputs = {
    network: string;
    variant: Variant;
    safe: string;
    chainId: bigint;
    block: number;
    addresses: DeploymentAddresses;
    /** ProxyAdmin of each proxy the batch upgrades. */
    proxyAdmins: Partial<Record<UpgradeKey, string>>;
    implementations: Partial<Record<ImplementationKey, string>>;
    /** Every registered pool, in creation order. */
    pools: string[];
    migration: MigrationPool[];
    /** Holders each tranche must have after the migration, in pool/tranche order. */
    holdersAfter: TrancheHolders[];
    exactCustodyTranches: string[];
    staleFeeUsers: string[];
    roleChecks: RoleCheck[];
    /** Addresses with external TVL that are not registered pools (cleared in the batch). */
    tvlClears: string[];
    /** The live global performance fee (the SystemVariables probe expects `performanceFeeAt(0)` to return it). */
    globalFee: bigint;
    full?: FullInputs;
};

/* ========== snapshot helpers ========== */

/** Holders per tranche after the migration (holders with shares only), in the snapshot's pool and tranche order. */
export function holdersAfterMigration(snapshot: Snapshot): TrancheHolders[] {
    const byTranche = new Map<string, string[]>();
    for (const p of snapshot.pairs) {
        const list = byTranche.get(p.tranche.toLowerCase()) ?? [];
        list.push(p.user);
        byTranche.set(p.tranche.toLowerCase(), list);
    }
    const out: TrancheHolders[] = [];
    for (const pool of snapshot.pools) {
        for (const tranche of pool.tranches) {
            out.push({
                tranche,
                holders: sortAddresses(
                    byTranche.get(tranche.toLowerCase()) ?? [],
                ),
            });
        }
    }
    return out;
}

/* ========== validation ========== */

const isAddress = (a: string | undefined) =>
    !!a && /^0x[0-9a-fA-F]{40}$/.test(a) && BigInt(a) !== 0n;

/** Structural checks of the inputs; the chain-state checks are done by the builder before it calls this. */
export function validateInputs(inputs: BatchInputs): string[] {
    const errors: string[] = [];
    if (variantFor(inputs.network) !== inputs.variant)
        errors.push(`${inputs.network} is not a ${inputs.variant} deployment`);
    if (!isAddress(inputs.safe)) errors.push('safe is not an address');
    for (const [k, v] of Object.entries(inputs.addresses)) {
        if (v !== undefined && !isAddress(v))
            errors.push(`addresses.${k} is not an address`);
    }
    for (const t of upgradeTargets(inputs.variant)) {
        if (t.kind === 'proxy' && !isAddress(inputs.proxyAdmins[t.key]))
            errors.push(`no ProxyAdmin for ${t.key}`);
    }
    const impls = requiredImplementations(inputs.variant).map(
        (k) => [k, inputs.implementations[k]] as const,
    );
    for (const [k, v] of impls)
        if (!isAddress(v)) errors.push(`no implementation for ${k}`);
    const implValues = impls
        .map(([, v]) => (v ?? '').toLowerCase())
        .filter(Boolean);
    if (new Set(implValues).size !== implValues.length)
        errors.push('two implementation keys share one address');
    if (inputs.variant === 'full') {
        const f = inputs.full;
        if (!f)
            errors.push('Base needs the KASU wiring and share return inputs');
        else {
            if (!isAddress(f.kasu)) errors.push('KASU address missing');
            if (f.ksuPrice < KSU_PRICE_MIN || f.ksuPrice > KSU_PRICE_MAX)
                errors.push(
                    `KSU price ${f.ksuPrice} outside [${KSU_PRICE_MIN}, ${KSU_PRICE_MAX}]`,
                );
            if (
                !isAddress(f.shareReturn.lender) ||
                !isAddress(f.shareReturn.tranche)
            )
                errors.push('share return lender/tranche missing');
            if (f.shareReturn.amount <= 0n)
                errors.push('share return amount must be positive');
            const tranches = inputs.migration.flatMap((p) =>
                p.tranches.map((t) => t.tranche.toLowerCase()),
            );
            if (!tranches.includes(f.shareReturn.tranche.toLowerCase()))
                errors.push(
                    'share return tranche is not a tranche of a registered pool',
                );
            if (!isAddress(f.oldKsu)) errors.push('old KSU address missing');
            else if (f.oldKsu.toLowerCase() === f.kasu.toLowerCase())
                errors.push('KASU equals the old KSU token');
            for (const k of ['ksuPrice', 'ksuLocking', 'ksuLockBonus'] as const)
                if (!isAddress(inputs.addresses[k]))
                    errors.push(`addresses.${k} missing on Base`);
        }
    } else if (inputs.full) {
        errors.push('Lite deployments take no KASU or share return inputs');
    }
    if (inputs.pools.length === 0) errors.push('no pools');
    const lowerPools = inputs.pools.map((p) => p.toLowerCase());
    if (new Set(lowerPools).size !== lowerPools.length)
        errors.push('a pool is listed twice');
    if (
        inputs.migration.map((m) => m.lendingPool.toLowerCase()).join() !==
        lowerPools.join()
    )
        errors.push('migration pools differ from the pool list');
    const migrationTranches = inputs.migration.flatMap((p) =>
        p.tranches.map((t) => t.tranche.toLowerCase()),
    );
    if (
        inputs.holdersAfter.map((h) => h.tranche.toLowerCase()).join() !==
        migrationTranches.join()
    )
        errors.push('post-check tranches differ from the migration tranches');
    for (const t of inputs.exactCustodyTranches)
        if (!migrationTranches.includes(t.toLowerCase()))
            errors.push(`exact custody tranche ${t} is not a pool tranche`);
    for (const p of inputs.tvlClears)
        if (lowerPools.includes(p.toLowerCase()))
            errors.push(`external TVL clear for registered pool ${p}`);
    if (inputs.globalFee > MAX_PERFORMANCE_FEE)
        errors.push(`global performance fee ${inputs.globalFee} above the cap`);
    return errors;
}

/* ========== the batch ========== */

export type Step = {
    /** Stable identifier the order rules refer to. */
    id: string;
    to: string;
    call: FragmentName;
    args: unknown[];
    description: string;
};

export type SafeTx = {
    to: string;
    value: string;
    data: string;
    contractMethod: null;
    contractInputsValues: null;
};

const ZERO = '0x0000000000000000000000000000000000000000';
const coder = AbiCoder.defaultAbiCoder();

export function deploymentArg(inputs: BatchInputs) {
    const a = inputs.addresses;
    return [
        a.controller,
        a.lendingPoolManager,
        a.clearingCoordinator,
        a.systemVariables,
        inputs.pools,
    ];
}

/** Which part of the batch a step list or post-check covers (`all` unless Base is split, see `splitSteps`). */
export type BatchPart = 'all' | 'part1' | 'part2';

/** Probes: one call per upgraded proxy whose exact answer only the new implementation gives. */
export function buildProbes(inputs: BatchInputs, part: BatchPart = 'all') {
    const a = inputs.addresses;
    const word = (type: string, v: unknown) =>
        keccak256(coder.encode([type], [v]));
    const probes: {
        target: string;
        data: string;
        expectRevert: boolean;
        resultHash: string;
        label: string;
    }[] = [
        {
            label: 'LendingPoolManager.kasuController() = controller',
            target: a.lendingPoolManager,
            data: encodeProbe('kasuController', []),
            expectRevert: false,
            resultHash: word('address', a.controller),
        },
        {
            label: 'KasuController.lendingPoolRegistry() = LendingPoolManager',
            target: a.controller,
            data: encodeProbe('lendingPoolRegistry', []),
            expectRevert: false,
            resultHash: word('address', a.lendingPoolManager),
        },
        {
            label: 'KasuPoolExternalTVL.MAX_EXTERNAL_TVL_PER_POOL() = 2^128-1',
            target: a.externalTVL,
            data: encodeProbe('MAX_EXTERNAL_TVL_PER_POOL', []),
            expectRevert: false,
            resultHash: word('uint256', MAX_EXTERNAL_TVL_PER_POOL),
        },
        {
            label: `SystemVariables.performanceFeeAt(0) = ${inputs.globalFee}`,
            target: a.systemVariables,
            data: encodeProbe('performanceFeeAt', [0]),
            expectRevert: false,
            resultHash: word('uint256', inputs.globalFee),
        },
        {
            label: 'UserManager.userActiveTrancheCount(0x0) = 0',
            target: a.userManager,
            data: encodeProbe('userActiveTrancheCount', [ZERO]),
            expectRevert: false,
            resultHash: word('uint256', 0n),
        },
        inputs.variant === 'full'
            ? {
                  label: 'UserLoyaltyRewards.MAX_EPOCH_REWARD_CAP() = 1e27',
                  target: a.userLoyaltyRewards,
                  data: encodeProbe('MAX_EPOCH_REWARD_CAP', []),
                  expectRevert: false,
                  resultHash: word('uint256', MAX_EPOCH_REWARD_CAP),
              }
            : {
                  label: 'UserLoyaltyRewardsLite.maxEpochTotalReward() = 0',
                  target: a.userLoyaltyRewards,
                  data: encodeProbe('maxEpochTotalReward', []),
                  expectRevert: false,
                  resultHash: word('uint256', 0n),
              },
        // Nothing is claimable right after the upgrade: the new code keeps its credits in storage appended for the
        // token it pays, so rewards credited before the batch (in old-KSU terms on Base) are never claimable, whatever
        // was credited before. The epoch caps start at 0, so nothing is credited until the owner sets them after the
        // batch (part 2 of a split batch sees 0 too).
        inputs.variant === 'full'
            ? {
                  label: 'UserLoyaltyRewards.totalUnclaimedRewards() = 0 (no pre-switch credit carried over)',
                  target: a.userLoyaltyRewards,
                  data: encodeProbe('totalUnclaimedRewards', []),
                  expectRevert: false,
                  resultHash: word('uint256', 0n),
              }
            : {
                  label: 'UserLoyaltyRewardsLite.totalUnclaimedRewards() = 0',
                  target: a.userLoyaltyRewards,
                  data: encodeProbe('liteTotalUnclaimedRewards', []),
                  expectRevert: false,
                  resultHash: word('uint256', 0n),
              },
        {
            label: 'FixedTermDeposit.exitStoppedPoolFixedTermDeposit from outside reverts OnlyLendingPoolManager()',
            target: a.fixedTermDeposit,
            data: encodeProbe('exitStoppedPoolFixedTermDeposit', [
                ZERO,
                ZERO,
                0,
                0,
            ]),
            expectRevert: true,
            resultHash: keccak256(
                new Interface([
                    ONLY_LENDING_POOL_MANAGER_ERROR,
                ]).encodeErrorResult('OnlyLendingPoolManager', []),
            ),
        },
        {
            label: 'FixedTermDeposit has no SHARE_RETURN_AMOUNT() (the temporary implementation is gone)',
            target: a.fixedTermDeposit,
            data: encodeProbe('SHARE_RETURN_AMOUNT', []),
            expectRevert: true,
            resultHash: keccak256('0x'),
        },
    ];
    if (inputs.variant === 'lite')
        probes.push(
            {
                label: 'KSULockBonus.ksuLocking() = 0x0 (new code, closed, never initialized on Lite)',
                target: a.ksuLockBonus,
                data: encodeProbe('bonusKsuLocking', []),
                expectRevert: false,
                resultHash: word('address', ZERO),
            },
            {
                label: 'KSULockingLite.canDistributeFees() = false (new Lite code)',
                target: a.ksuLocking,
                data: encodeProbe('liteCanDistributeFees', []),
                expectRevert: false,
                resultHash: word('bool', false),
            },
        );
    // the price contract was fixed before the batch: every Base part re-checks that it still is
    if (inputs.variant === 'full' && inputs.full)
        probes.push({
            label: 'KsuPriceManual.MAX_KSU_PRICE() = 1e24 (the price-fix batch ran)',
            target: a.ksuPrice!,
            data: encodeProbe('MAX_KSU_PRICE', []),
            expectRevert: false,
            resultHash: word('uint256', KSU_PRICE_MAX),
        });
    if (inputs.variant === 'full' && inputs.full && part !== 'part1') {
        probes.push(
            {
                label: 'KSULocking.ksuToken() = KASU',
                target: a.ksuLocking!,
                data: encodeProbe('ksuToken', []),
                expectRevert: false,
                resultHash: word('address', inputs.full.kasu),
            },
            {
                label: 'KSULockBonus.ksuToken() = KASU',
                target: a.ksuLockBonus!,
                data: encodeProbe('bonusKsuToken', []),
                expectRevert: false,
                resultHash: word('address', inputs.full.kasu),
            },
            {
                label: 'KSULockBonus.ksuLocking() = KSULocking',
                target: a.ksuLockBonus!,
                data: encodeProbe('bonusKsuLocking', []),
                expectRevert: false,
                resultHash: word('address', a.ksuLocking!),
            },
            // S-lockswitch: every lock open before the switch is a legacy lock, paid only in the old token, and all
            // rKSU minted before it counts for nothing, whatever an outside holder of the old token did before
            {
                label: 'KSULocking.legacyKsuToken() = old KSU (pre-switch locks pay only the old token)',
                target: a.ksuLocking!,
                data: encodeProbe('legacyKsuToken', []),
                expectRevert: false,
                resultHash: word('address', inputs.full.oldKsu),
            },
            {
                label: 'KSULocking.totalSupply() = 0 (pre-switch rKSU counts for nothing)',
                target: a.ksuLocking!,
                data: encodeProbe('rKSUTotalSupply', []),
                expectRevert: false,
                resultHash: word('uint256', 0n),
            },
            {
                label: 'KSULocking.eligibleRKSUForFees() = 0 (no pre-switch fee eligibility)',
                target: a.ksuLocking!,
                data: encodeProbe('eligibleRKSUForFees', []),
                expectRevert: false,
                resultHash: word('uint256', 0n),
            },
            {
                label: 'KSULocking.activeFeeShares() = 0 (no fee share from a pre-switch lock)',
                target: a.ksuLocking!,
                data: encodeProbe('activeFeeShares', []),
                expectRevert: false,
                resultHash: word('uint256', 0n),
            },
        );
    }
    return probes;
}

export function postConditionsArg(
    inputs: BatchInputs,
    part: BatchPart = 'all',
) {
    const a = inputs.addresses;
    const impl = inputs.implementations;
    // the price contract is already fixed, so every Base part checks the price; fee routing only once KSULocking and
    // FeeManager run the new code (not part 1 of a split)
    const price = inputs.variant === 'full';
    const feeRouting = price && part !== 'part1';
    return [
        a.userManager,
        a.fixedTermDeposit,
        a.externalTVL,
        price ? a.ksuPrice : ZERO,
        price ? inputs.full!.ksuPrice : 0n,
        inputs.holdersAfter.map((h) => [h.tranche, h.holders]),
        inputs.exactCustodyTranches,
        [
            [a.lendingPoolBeacon, impl.LendingPool],
            [a.pendingPoolBeacon, impl.PendingPool],
            [a.trancheBeacon, impl.LendingPoolTranche],
        ],
        buildProbes(inputs, part).map((p) => [
            p.target,
            p.data,
            p.expectRevert,
            p.resultHash,
        ]),
        inputs.roleChecks.map((r) => [r.lendingPool, r.role, r.account]),
        part === 'part1' ? true : postCheckExpectsPaused(inputs),
        a.underlyingAsset,
        feeRouting ? a.ksuLocking : ZERO,
    ];
}

/** Base runs the post-check while still paused (then unpauses) unless an external TVL clear forces the unpause first. */
export function postCheckExpectsPaused(inputs: BatchInputs): boolean {
    return inputs.variant === 'full' && inputs.tvlClears.length === 0;
}

/**
 * The canonical sequence (derived from the stage notes, see `docs/batch-2026-11/S-rollout.md`):
 *
 *   guard.checkBefore
 *   → LendingPoolManager → KasuController (+ registry) → KasuPoolExternalTVL → SystemVariables
 *   → beacons LendingPool, PendingPool, LendingPoolTranche
 *   → UserManager (+ migrateActiveTranches) → UserLoyaltyRewards → [Base] syncUserFees
 *   → [Base] KSULockBonus (+ initialize) → KSULocking (+ migrateKsuToken, constant cost) → FeeManager → setKSULockBonus
 *   → FixedTermDeposit ([Base] temporary + returnOrphanedShares, then final; [Lite] final, then KSULockBonus with
 *     no initializer, then KSULockingLite)
 *   → [Lite] clearUnregisteredExternalTVL (if any) → guard.checkAfter
 *   → [Base, no clear] guard.checkAfter (paused) → unpause
 *   → [Base, clears] unpause → clearUnregisteredExternalTVL → guard.checkAfter (unpaused)
 *
 * The Base KsuPrice upgrade and the setter grant are not here: the price-fix batch ran them before (`PRE_UPGRADED`).
 */
export function buildSteps(inputs: BatchInputs): Step[] {
    const a = inputs.addresses;
    const impl = inputs.implementations;
    const pa = inputs.proxyAdmins;
    const guard = impl.UpgradeBatchGuard!;
    const full = inputs.variant === 'full' ? inputs.full! : undefined;
    const upgrade = (
        key: UpgradeKey,
        proxy: string,
        data: string,
        id = `upgrade:${key}`,
        what = '',
    ): Step => ({
        id,
        to: pa[key]!,
        call: 'upgradeAndCall',
        args: [proxy, impl[key]!, data],
        description: `ProxyAdmin(${key}).upgradeAndCall(${key}, new implementation${
            what ? ', ' + what : ''
        })`,
    });
    const beacon = (key: UpgradeKey, b: string): Step => ({
        id: `upgrade:${key}`,
        to: b,
        call: 'upgradeTo',
        args: [impl[key]!],
        description: `UpgradeableBeacon(${key}).upgradeTo(new implementation)`,
    });

    const steps: Step[] = [
        {
            id: 'guard:before',
            to: guard,
            call: 'checkBefore',
            args: [deploymentArg(inputs), !!full],
            description: `guard.checkBefore: ${
                inputs.pools.length
            } pools registered and not mid-clearing, not clearing time, ${
                full ? 'system paused' : 'system not paused'
            }, global fee <= cap`,
        },
        upgrade('LendingPoolManager', a.lendingPoolManager, '0x'),
        upgrade(
            'KasuController',
            a.controller,
            encodeCall('initializeLendingPoolRegistry', [a.lendingPoolManager]),
            undefined,
            'initializeLendingPoolRegistry(LendingPoolManager)',
        ),
        upgrade('KasuPoolExternalTVL', a.externalTVL, '0x'),
        upgrade('SystemVariables', a.systemVariables, '0x'),
        beacon('LendingPool', a.lendingPoolBeacon),
        beacon('PendingPool', a.pendingPoolBeacon),
        beacon('LendingPoolTranche', a.trancheBeacon),
        upgrade(
            'UserManager',
            a.userManager,
            encodeCall('migrateActiveTranches', [
                inputs.migration.map((p) => [
                    p.lendingPool,
                    p.tranches.map((t) => [t.tranche, t.holders]),
                ]),
            ]),
            undefined,
            `migrateActiveTranches(${inputs.migration.reduce(
                (n, p) =>
                    n + p.tranches.reduce((m, t) => m + t.holders.length, 0),
                0,
            )} entries)`,
        ),
        upgrade('UserLoyaltyRewards', a.userLoyaltyRewards, '0x'),
    ];
    if (full) {
        for (const u of inputs.staleFeeUsers)
            steps.push({
                id: 'syncUserFees',
                to: a.userManager,
                call: 'syncUserFees',
                args: [u],
                description: `UserManager.syncUserFees(${u}) (fees left enabled by the retired counter)`,
            });
        steps.push(
            upgrade(
                'KSULockBonus',
                a.ksuLockBonus!,
                encodeCall('initializeBonus', [a.ksuLocking!, full.kasu]),
                undefined,
                'initialize(KSULocking, KASU)',
            ),
            upgrade(
                'KSULocking',
                a.ksuLocking!,
                encodeCall('migrateKsuToken', [full.kasu]),
                undefined,
                'migrateKsuToken(KASU)',
            ),
            upgrade(
                'FeeManager',
                a.feeManager!,
                '0x',
                undefined,
                'no initializer; routes fees by the new KSULocking rule',
            ),
            {
                id: 'setKSULockBonus',
                to: a.ksuLocking!,
                call: 'setKSULockBonus',
                args: [a.ksuLockBonus!],
                description: 'KSULocking.setKSULockBonus(KSULockBonus)',
            },
            {
                id: 'shareReturn:in',
                to: pa.FixedTermDeposit!,
                call: 'upgradeAndCall',
                args: [
                    a.fixedTermDeposit,
                    impl.FixedTermDepositShareReturn!,
                    encodeCall('returnOrphanedShares', []),
                ],
                description: `ProxyAdmin(FixedTermDeposit).upgradeAndCall(FixedTermDeposit, temporary implementation, returnOrphanedShares()): ${full.shareReturn.amount} shares to the lender`,
            },
            upgrade(
                'FixedTermDeposit',
                a.fixedTermDeposit,
                '0x',
                'shareReturn:out',
                'final; the temporary code leaves',
            ),
        );
    } else {
        steps.push(
            upgrade('FixedTermDeposit', a.fixedTermDeposit, '0x'),
            upgrade(
                'KSULockBonus',
                a.ksuLockBonus,
                '0x',
                undefined,
                'no initializer call; the new initializer runs only through the proxy admin',
            ),
            upgrade(
                'KSULocking',
                a.ksuLocking,
                '0x',
                undefined,
                'Lite code, no state, no initializer',
            ),
        );
    }
    const unpause: Step = {
        id: 'unpause',
        to: a.controller,
        call: 'unpause',
        args: [],
        description: 'KasuController.unpause()',
    };
    const clears: Step[] = inputs.tvlClears.map((p) => ({
        id: 'tvlClear',
        to: a.externalTVL,
        call: 'clearUnregisteredExternalTVL',
        args: [p],
        description: `KasuPoolExternalTVL.clearUnregisteredExternalTVL(${p}) (not a registered pool)`,
    }));
    // Base ends paused-checked then unpaused (the brief's order), unless an external TVL clear is needed: the clear
    // is whenNotPaused, so then the unpause moves before it and the post-check runs last on the unpaused system.
    const unpauseLast = !!full && clears.length === 0;
    if (full && !unpauseLast) steps.push(unpause);
    steps.push(...clears);
    steps.push({
        id: 'guard:after',
        to: guard,
        call: 'checkAfter',
        args: [deploymentArg(inputs), postConditionsArg(inputs)],
        description:
            'guard.checkAfter: pools not mid-clearing, registry set and pointing back, fees within the cap, external TVL = Σ pools, ' +
            'every tranche holder listed and recorded (Σ shares = supply), fixed term custody >= Σ live locks (exact where asked), ' +
            `beacons and probes on the new code, pool roles still count${
                inputs.variant === 'full'
                    ? ', price unchanged and in range'
                    : ''
            }, system ${
                postCheckExpectsPaused(inputs) ? 'still paused' : 'not paused'
            }`,
    });
    if (unpauseLast) steps.push(unpause);
    return steps;
}

/** The order rules of the stage notes, checked on any step list (a reordering by a later edit fails here). */
export function checkOrder(steps: Step[], variant: Variant): string[] {
    const errors: string[] = [];
    const ids = steps.map((s) => s.id);
    const first = (id: string) => ids.indexOf(id);
    const last = (id: string) => ids.lastIndexOf(id);
    const need = (id: string) => {
        if (first(id) < 0) errors.push(`missing step ${id}`);
    };
    const before = (a: string, b: string, why: string) => {
        if (first(a) >= 0 && first(b) >= 0 && last(a) > first(b))
            errors.push(`${a} must come before ${b}: ${why}`);
    };
    const adjacent = (a: string, b: string, why: string) => {
        if (first(a) >= 0 && first(b) >= 0 && first(b) !== last(a) + 1)
            errors.push(`${b} must follow ${a} directly: ${why}`);
    };
    if (ids[0] !== 'guard:before')
        errors.push('the guard pre-check must be the first step');
    const lastId = ids[ids.length - 1];
    if (variant === 'full' && first('tvlClear') < 0) {
        if (lastId !== 'unpause' || ids[ids.length - 2] !== 'guard:after')
            errors.push(
                'on Base without external TVL clears the batch ends with the guard post-check, then unpause',
            );
    } else if (lastId !== 'guard:after')
        errors.push('the guard post-check must be the last step');
    for (const t of upgradeTargets(variant))
        if (!(variant === 'full' && t.key === 'FixedTermDeposit'))
            need(`upgrade:${t.key}`);
    before(
        'upgrade:LendingPoolManager',
        'upgrade:KasuController',
        'the registry self-check calls kasuController() on the new manager',
    );
    before(
        'upgrade:KasuController',
        'upgrade:KasuPoolExternalTVL',
        'pool roles count only once the registry is set',
    );
    before(
        'upgrade:SystemVariables',
        'upgrade:LendingPool',
        'the new LendingPool calls performanceFeeForEpoch',
    );
    before(
        'upgrade:LendingPoolTranche',
        'upgrade:UserManager',
        'the migration calls syncTrancheUser on the new tranche',
    );
    adjacent(
        'upgrade:UserManager',
        'upgrade:UserLoyaltyRewards',
        'the reward call signature changed on both sides',
    );
    before(
        'upgrade:UserManager',
        'syncUserFees',
        'syncUserFees exists only on the new UserManager',
    );
    if (variant === 'full') {
        need('shareReturn:in');
        need('shareReturn:out');
        need('unpause');
        need('setKSULockBonus');
        if (first('upgrade:KsuPrice') >= 0)
            errors.push(
                'upgrade:KsuPrice belongs to the price-fix batch, which runs before this one',
            );
        if (first('grantPriceSetter') >= 0)
            errors.push(
                'grantPriceSetter: no account is granted ROLE_KSU_PRICE_SETTER (only a Kasu multisig reset moves the price)',
            );
        if (first('oldTokenLock') >= 0)
            errors.push(
                'oldTokenLock: no per-lock withdrawal belongs in the batch (the token switch makes every open lock a legacy lock, paid only in the old token)',
            );
        // KSULocking on Base is upgraded only together with the token switch: once the new code runs without it,
        // anyone can start the fee-share day clock (`activateMaturedFeeShares`) and the switch is refused for ever
        const migrate = encodeCall('migrateKsuToken', [
            '0x0000000000000000000000000000000000000001',
        ]);
        const lockingUpgrades = steps.filter(
            (s) => s.id === 'upgrade:KSULocking',
        );
        if (lockingUpgrades.length > 1)
            errors.push('upgrade:KSULocking must appear once');
        for (const s of lockingUpgrades) {
            const data = String(s.args[2] ?? '').toLowerCase();
            if (
                s.call !== 'upgradeAndCall' ||
                data.length !== migrate.length ||
                data.slice(0, 10) !== migrate.slice(0, 10) ||
                BigInt('0x' + data.slice(10)) === 0n
            )
                errors.push(
                    'upgrade:KSULocking must call migrateKsuToken(KASU) in the same upgradeAndCall (a plain upgrade makes the token switch impossible)',
                );
        }
        before(
            'upgrade:KSULockBonus',
            'upgrade:KSULocking',
            'the new KSULocking calls sendBonus, which only the new bonus has',
        );
        before(
            'upgrade:KSULocking',
            'setKSULockBonus',
            'point the new locking at the bonus proxy',
        );
        before(
            'upgrade:KSULocking',
            'upgrade:FeeManager',
            'the new FeeManager calls activateMaturedFeeShares and canDistributeFees, which only the new KSULocking has',
        );
        before(
            'upgrade:FeeManager',
            'unpause',
            'with the new KSULocking and the old FeeManager a fee emission reverts (every clearing stops)',
        );
        adjacent(
            'shareReturn:in',
            'shareReturn:out',
            'the temporary implementation is never live outside the pair',
        );
        before(
            'upgrade:UserManager',
            'shareReturn:in',
            'the lender is registered through the new UserManager',
        );
        before(
            'upgrade:LendingPoolTranche',
            'shareReturn:in',
            'syncTrancheUser exists only on the new tranche',
        );
        before(
            'upgrade:KSULocking',
            'unpause',
            'the system runs again only on the new KSULocking',
        );
        before(
            'shareReturn:out',
            'unpause',
            'nothing runs unpaused before every upgrade is in place',
        );
        before(
            'unpause',
            'tvlClear',
            'clearUnregisteredExternalTVL is whenNotPaused',
        );
    } else {
        if (first('unpause') >= 0 || first('shareReturn:in') >= 0)
            errors.push('Lite batches neither pause nor return shares');
    }
    before(
        'upgrade:KasuPoolExternalTVL',
        'tvlClear',
        'the clear exists only on the new external TVL contract',
    );
    return errors;
}

export function encodeSteps(steps: Step[]): SafeTx[] {
    return steps.map((s) => ({
        to: getAddress(s.to),
        value: '0',
        data: encodeCall(s.call, s.args),
        contractMethod: null,
        contractInputsValues: null,
    }));
}

export function safeBatchJson(
    inputs: BatchInputs,
    steps: Step[],
    createdAt: number,
    part: BatchPart = 'all',
) {
    return {
        version: '1.0',
        chainId: inputs.chainId.toString(),
        createdAt,
        meta: {
            name: `${DEPLOYMENTS[inputs.network].label}: 2026-11 upgrade batch${
                part === 'all' ? '' : ` (${part} of 2)`
            }`,
            description:
                `${steps.length} calls in one transaction, built at block ${inputs.block}. The first and last calls are ` +
                'the batch guard: any failed gate reverts everything. On a revert, rebuild from a fresh snapshot; never ' +
                're-sign the same batch.',
            createdFromSafeAddress: getAddress(inputs.safe),
        },
        transactions: encodeSteps(steps),
    };
}

/* ========== summary ========== */

export type SigningInfo = {
    part: BatchPart;
    multiSendCallOnly: string;
    safeVersion: string;
    nonce: bigint;
    payloadHash: string;
    safeTxHash: string;
};

export function renderSummary(
    inputs: BatchInputs,
    parts: { part: BatchPart; steps: Step[]; signing?: SigningInfo }[],
    extra: { notes: string[]; facts?: string[] },
): string {
    const d = DEPLOYMENTS[inputs.network];
    const lines: string[] = [];
    lines.push(`${d.label} (${inputs.variant}): 2026-11 upgrade batch`);
    lines.push(
        `Built at block ${inputs.block}, chain ${
            inputs.chainId
        }, Safe ${getAddress(inputs.safe)}.`,
    );
    lines.push('');
    if (parts.length === 1)
        lines.push(
            'One Safe transaction. Every call below runs in it or none does.',
        );
    else
        lines.push(
            `${parts.length} Safe transactions, executed in order under the pause. Each runs whole or not at all and ` +
                'carries its own guard pair; the system stays paused until the last one unpauses it.',
        );
    for (const p of parts) {
        lines.push('');
        if (parts.length > 1) lines.push(`--- ${p.part} ---`);
        p.steps.forEach((s, i) =>
            lines.push(`${String(i + 1).padStart(3)}. ${s.description}`),
        );
        if (p.signing) {
            const g = p.signing;
            lines.push('');
            lines.push(
                `  Compare on the signing device (Safe ${g.safeVersion}, nonce ${g.nonce}):`,
            );
            lines.push(`    safeTxHash         ${g.safeTxHash}`);
            lines.push(`    MultiSend payload  keccak256 ${g.payloadHash}`);
            lines.push(
                `    to                 ${g.multiSendCallOnly} (MultiSendCallOnly, DELEGATECALL, safeTxGas 0)`,
            );
            lines.push(
                '    A different hash means a different transaction, nonce or MultiSend contract: do not sign.',
            );
        }
    }
    lines.push('');
    lines.push('New implementations:');
    for (const k of requiredImplementations(inputs.variant))
        lines.push(
            `  ${k.padEnd(28)} ${inputs.implementations[k]}  (${
                implementationContract(inputs.variant, k).split(':')[1]
            })`,
        );
    lines.push('');
    lines.push(
        `Snapshot: ${inputs.pools.length} pools, ${inputs.holdersAfter.reduce(
            (n, h) => n + h.holders.length,
            0,
        )} holder entries. ` +
            'Any change to the holder set or a supply before execution reverts the migration, and so the batch.',
    );
    if (inputs.variant === 'full' && inputs.full) {
        const f = inputs.full;
        lines.push(
            `KASU: ${f.kasu} (not deployed yet by design: no allowance can exist on the bonus proxy).`,
        );
        lines.push(
            `KSU price: ${f.ksuPrice} (18 decimals), unchanged by this batch: the price-fix batch moved the price contract to ` +
                'KsuPriceManual before. Nobody holds ROLE_KSU_PRICE_SETTER (checked at the build block), so only a Kasu ' +
                'multisig reset can change the price; one between the build and the execution makes the post-check revert ' +
                'the batch.',
        );
        lines.push(
            `Old KSU: ${f.oldKsu}. Every lock open at the switch becomes a legacy lock, paid out only in the old KSU; its ` +
                'rKSU, fee and loyalty weight count for nothing. No lock is listed or closed in the batch.',
        );
        lines.push(
            `Share return: ${f.shareReturn.amount} shares of ${f.shareReturn.tranche} to ${f.shareReturn.lender}.`,
        );
    }
    lines.push('');
    lines.push('NOT in this batch (by decision):');
    if (inputs.variant === 'full')
        lines.push(
            '  - Reward caps (setEpochRewardCaps). They stay at 0, so no loyalty reward is credited, until the epoch price',
            '    snapshot is confirmed to come from the new price contract; then the Kasu multisig sets them. Rewards of',
            '    the epochs cleared in between are not paid later.',
        );
    lines.push(
        '  - Any performance fee change: none until the subgraph, SDK and apps read the per-tranche fee.',
    );
    for (const n of extra.notes) lines.push(`  - ${n}`);
    if (extra.facts?.length) {
        lines.push('');
        lines.push('Facts for the owner (read at the build block):');
        for (const f of extra.facts) lines.push(`  - ${f}`);
    }
    lines.push('');
    lines.push(
        'Before signing: run the rehearsal on a fork of the current block (scripts/rollout/rehearseUpgradeBatch.ts).',
    );
    return lines.join('\n') + '\n';
}

/* ========== implementations: constructor arguments and expected immutables ========== */

export type ImplementationContext = {
    /** Address-book entry per export name (`.openzeppelin/<network>-addresses.json`). */
    book: Record<string, { address?: string } | undefined>;
    /** Underlying asset (the book's `USDC`, or the chain config's). */
    usdc: string;
    wrappedNative: string;
    /** Base only. */
    kasu?: string;
    shareReturn?: { lender: string; tranche: string; amount: bigint };
};

function bookAddress(ctx: ImplementationContext, key: string): string {
    const a =
        key === 'USDC'
            ? ctx.usdc
            : key === 'WRAPPED_NATIVE'
            ? ctx.wrappedNative
            : ctx.book[key]?.address;
    if (!a) throw new Error(`${key} missing from the address book`);
    return a;
}

/**
 * Constructor arguments of every new implementation, from the address book. These are the only source of the
 * constructor-fixed addresses: the builder then checks each embedded immutable against the same book and the live
 * implementation, so a wrong argument here cannot reach the batch.
 */
export function constructorArgs(
    variant: Variant,
    key: ImplementationKey,
    ctx: ImplementationContext,
): unknown[] {
    const b = (k: string) => bookAddress(ctx, k);
    switch (key) {
        case 'LendingPoolManager':
            return [
                b('FixedTermDeposit'),
                b('USDC'),
                b('KasuController'),
                b('WRAPPED_NATIVE'),
                b('Swapper'),
            ];
        case 'KasuController':
        case 'KSULockBonus':
        case 'UpgradeBatchGuard':
            return [];
        case 'KSULocking':
            // KSULockingLite has no constructor
            return variant === 'lite' ? [] : [b('KasuController')];
        case 'KasuPoolExternalTVL':
        case 'KsuPrice':
            return [b('KasuController')];
        case 'FeeManager':
            return [
                b('USDC'),
                b('SystemVariables'),
                b('KasuController'),
                b('KSULocking'),
                b('LendingPoolManager'),
            ];
        case 'SystemVariables':
            return [b('KsuPrice'), b('KasuController')];
        case 'LendingPool':
            return [
                b('SystemVariables'),
                b('LendingPoolManager'),
                b('ClearingCoordinator'),
                b('FeeManager'),
                b('FixedTermDeposit'),
                b('USDC'),
            ];
        case 'PendingPool':
            return [
                b('SystemVariables'),
                b('USDC'),
                b('LendingPoolManager'),
                b('UserManager'),
                b('ClearingCoordinator'),
                b('AcceptedRequestsCalculation'),
                b('FixedTermDeposit'),
            ];
        case 'LendingPoolTranche':
            return [
                b('UserManager'),
                b('FixedTermDeposit'),
                b('LendingPoolManager'),
                b('USDC'),
            ];
        case 'UserManager':
            return [
                b('SystemVariables'),
                b('KSULocking'),
                b('UserLoyaltyRewards'),
            ];
        case 'UserLoyaltyRewards':
            if (variant === 'lite') return [];
            if (!ctx.kasu)
                throw new Error(
                    'UserLoyaltyRewards on Base pays KASU: the KASU address is needed',
                );
            return [b('KsuPrice'), ctx.kasu, b('KasuController')];
        case 'FixedTermDeposit':
            return [b('SystemVariables')];
        case 'FixedTermDepositShareReturn':
            if (!ctx.shareReturn)
                throw new Error('share return inputs missing');
            return [
                b('SystemVariables'),
                ctx.shareReturn.lender,
                ctx.shareReturn.tranche,
                ctx.shareReturn.amount,
            ];
    }
}

/** Role per address immutable (the shared map of `deploymentWiring.ts`, copied to keep this module runtime-free). */
const IMMUTABLE_ROLE: Record<string, string> = {
    _controller: 'KasuController',
    _kasuController: 'KasuController',
    _systemVariables: 'SystemVariables',
    _ksuLocking: 'KSULocking',
    _userLoyaltyRewards: 'UserLoyaltyRewards',
    _lendingPoolManager: 'LendingPoolManager',
    __lendingPoolManager: 'LendingPoolManager',
    _fixedTermDeposit: 'FixedTermDeposit',
    _clearingCoordinator: 'ClearingCoordinator',
    _acceptedRequestsCalculation: 'AcceptedRequestsCalculation',
    _ksuPrice: 'KsuPrice',
    _ksuToken: 'KSU',
    _userManager: 'UserManager',
    _feeManager: 'FeeManager',
    _underlyingAsset: 'USDC',
    _weth: 'WRAPPED_NATIVE',
    _swapper: 'Swapper',
};

/** `UserLoyaltyRewards.MAX_REWARD_EPOCH_RATE` (an immutable initialised inline: 5% of 1e18). */
export const MAX_REWARD_EPOCH_RATE = 5n * 10n ** 16n;

/**
 * What `checkImmutables` must find in a new implementation: every address immutable resolved through its role, the
 * non-address ones as exact words, and the immutables the live implementation is not expected to embed (new in this
 * implementation, or deliberately changed: UserLoyaltyRewards pays KASU instead of the old KSU on Base).
 */
export function expectedImmutables(
    variant: Variant,
    key: ImplementationKey,
    names: string[],
    ctx: ImplementationContext,
): {
    expected: Record<string, string>;
    expectedWords: Record<string, string>;
    notInLive: string[];
    errors: string[];
} {
    const expected: Record<string, string> = {};
    const expectedWords: Record<string, string> = {};
    const notInLive: string[] = [];
    const errors: string[] = [];
    const word = (v: bigint) => '0x' + v.toString(16).padStart(64, '0');
    for (const name of names) {
        if (
            key === 'FixedTermDepositShareReturn' &&
            name.startsWith('SHARE_RETURN_')
        ) {
            const s = ctx.shareReturn!;
            if (name === 'SHARE_RETURN_AMOUNT')
                expectedWords[name] = word(s.amount);
            else
                expected[name] =
                    name === 'SHARE_RETURN_LENDER' ? s.lender : s.tranche;
            notInLive.push(name);
            continue;
        }
        if (key === 'UserLoyaltyRewards' && name === 'MAX_REWARD_EPOCH_RATE') {
            expectedWords[name] = word(MAX_REWARD_EPOCH_RATE);
            continue;
        }
        if (
            key === 'UserLoyaltyRewards' &&
            name === '_ksuToken' &&
            variant === 'full'
        ) {
            expected[name] = ctx.kasu!;
            notInLive.push(name);
            continue;
        }
        const role = IMMUTABLE_ROLE[name];
        if (!role) {
            errors.push(`${key}: immutable ${name} has no expected value`);
            continue;
        }
        try {
            expected[name] = bookAddress(ctx, role);
        } catch (e) {
            errors.push(`${key}: ${(e as Error).message}`);
        }
        // the price contract the Base proxy ran before the price-fix batch embeds no controller
        if (key === 'KsuPrice' && name === '_controller') notInLive.push(name);
    }
    return { expected, expectedWords, notInLive, errors };
}

/* ========== KSU locks on the old token (information only) ========== */

/**
 * Open locks from the `UserLocked` events and the current `userLock` amounts: every lock with a remaining amount.
 * Information for the owner (`PRELIMINARY=lock-scan`); not a batch input: the token switch makes every open lock a
 * legacy lock whether or not it is listed here.
 */
export function openOldTokenLocks(
    locks: { user: string; lockId: bigint; amount: bigint }[],
): OldTokenLock[] {
    const seen = new Set<string>();
    const out: OldTokenLock[] = [];
    for (const l of locks) {
        const k = `${l.user.toLowerCase()}:${l.lockId}`;
        if (seen.has(k)) throw new Error(`lock ${k} appears twice`);
        seen.add(k);
        if (l.amount > 0n)
            out.push({
                user: getAddress(l.user),
                lockId: l.lockId,
                amount: l.amount,
            });
    }
    return out.sort((a, b) =>
        a.user.toLowerCase() === b.user.toLowerCase()
            ? Number(a.lockId - b.lockId)
            : a.user.toLowerCase() < b.user.toLowerCase()
            ? -1
            : 1,
    );
}

/** Initializer versions: errors for every proxy whose version is not one the batch expects. */
export function checkInitializerVersions(
    variant: Variant,
    versions: Partial<Record<UpgradeKey, number>>,
    phase: 'before' | 'after',
): string[] {
    const errors: string[] = [];
    for (const t of upgradeTargets(variant)) {
        const allowed =
            phase === 'before'
                ? t.versionsBefore
                : t.versionAfter === undefined
                ? undefined
                : [t.versionAfter];
        if (!allowed) continue;
        const v = versions[t.key];
        if (v === undefined)
            errors.push(`${t.key}: initializer version not read`);
        else if (!allowed.includes(v))
            errors.push(
                `${
                    t.key
                }: initializer version ${v} ${phase} the batch, expected ${allowed.join(
                    ' or ',
                )}`,
            );
    }
    return errors;
}

/** The external TVL holders that are not registered pools, from the `ExternalTVLSet` logs and current balances. */
export function unregisteredExternalTVL(
    balances: { pool: string; amount: bigint }[],
    pools: string[],
): string[] {
    const registered = new Set(pools.map((p) => p.toLowerCase()));
    return balances
        .filter((b) => b.amount > 0n && !registered.has(b.pool.toLowerCase()))
        .map((b) => getAddress(b.pool));
}

/* ========== preliminary transactions (Base, before the batch) ========== */

/** A small Safe batch for a preliminary step (never part of the upgrade batch). */
export function preliminaryBatchJson(input: {
    chainId: bigint;
    safe: string;
    name: string;
    description: string;
    calls: { to: string; call: FragmentName; args: unknown[] }[];
    createdAt: number;
}) {
    if (input.calls.length === 0) throw new Error('no calls');
    return {
        version: '1.0',
        chainId: input.chainId.toString(),
        createdAt: input.createdAt,
        meta: {
            name: input.name,
            description: input.description,
            createdFromSafeAddress: getAddress(input.safe),
        },
        transactions: input.calls.map((c) => ({
            to: getAddress(c.to),
            value: '0',
            data: encodeCall(c.call, c.args),
            contractMethod: null,
            contractInputsValues: null,
        })),
    };
}

/** Parses `pool:wNftId[,pool:wNftId...]` (the stale withdrawal requests to force-cancel). */
export function parseForceCancels(
    value: string,
): { lendingPool: string; wNftId: bigint }[] {
    const out = value
        .split(',')
        .map((s) => s.trim())
        .filter(Boolean)
        .map((entry) => {
            const [pool, id] = entry.split(':');
            if (!pool || id === undefined || !/^\d+$/.test(id))
                throw new Error(
                    `bad force-cancel entry ${entry}: expected pool:wNftId`,
                );
            return { lendingPool: getAddress(pool), wNftId: BigInt(id) };
        });
    if (out.length === 0) throw new Error('no force-cancel entries');
    const keys = out.map((o) => `${o.lendingPool}:${o.wNftId}`);
    if (new Set(keys).size !== keys.length)
        throw new Error('a force-cancel entry is listed twice');
    return out;
}

/* ========== rehearsal ========== */

/** Proxy address per upgrade key (beacons excluded). */
export function proxyAddress(a: DeploymentAddresses, key: UpgradeKey): string {
    const map: Partial<Record<UpgradeKey, string | undefined>> = {
        LendingPoolManager: a.lendingPoolManager,
        KasuController: a.controller,
        KasuPoolExternalTVL: a.externalTVL,
        SystemVariables: a.systemVariables,
        UserManager: a.userManager,
        UserLoyaltyRewards: a.userLoyaltyRewards,
        FixedTermDeposit: a.fixedTermDeposit,
        KsuPrice: a.ksuPrice,
        KSULockBonus: a.ksuLockBonus,
        KSULocking: a.ksuLocking,
        FeeManager: a.feeManager,
    };
    const v = map[key];
    if (!v) throw new Error(`no proxy address for ${key}`);
    return v;
}

/** The flat JSON `test/fork/RolloutForkInvariants.t.sol` reads (forge parses flat arrays only). */
export function forkExpectations(inputs: BatchInputs, underlyingAsset: string) {
    const targets = upgradeTargets(inputs.variant);
    const proxies = targets.filter((t) => t.kind === 'proxy');
    const beacons: [string, ImplementationKey][] = [
        [inputs.addresses.lendingPoolBeacon, 'LendingPool'],
        [inputs.addresses.pendingPoolBeacon, 'PendingPool'],
        [inputs.addresses.trancheBeacon, 'LendingPoolTranche'],
    ];
    const tranches = inputs.migration.flatMap((p) =>
        p.tranches.map((t) => t.tranche),
    );
    const holders = inputs.holdersAfter.flatMap((h) =>
        h.holders.map((u) => [h.tranche, u] as const),
    );
    const full = inputs.variant === 'full' && inputs.full;
    return {
        network: inputs.network,
        full: !!full,
        controller: inputs.addresses.controller,
        userManager: inputs.addresses.userManager,
        fixedTermDeposit: inputs.addresses.fixedTermDeposit,
        underlyingAsset,
        ksuLocking: full ? inputs.addresses.ksuLocking : ZERO,
        ksuPrice: full ? inputs.addresses.ksuPrice : ZERO,
        kasu: full ? inputs.full!.kasu : ZERO,
        oldKsu: full ? inputs.full!.oldKsu : ZERO,
        expectedKsuPrice: full ? inputs.full!.ksuPrice.toString() : '0',
        pools: inputs.pools,
        tranches,
        holderTranches: holders.map(([t]) => t),
        holderUsers: holders.map(([, u]) => u),
        exactCount: inputs.exactCustodyTranches.length,
        exactTranches: inputs.exactCustodyTranches,
        proxies: proxies.map((t) => proxyAddress(inputs.addresses, t.key)),
        proxyImpls: proxies.map((t) => inputs.implementations[t.key]!),
        beacons: beacons.map(([b]) => b),
        beaconImpls: beacons.map(([, k]) => inputs.implementations[k]!),
    };
}

/* ========== two-part split (Base, only if one transaction does not fit) ========== */

/** Steps of the KASU wiring: part 2 of a split Base batch. */
export const KSU_STEP_IDS = [
    'upgrade:KSULockBonus',
    'upgrade:KSULocking',
    'upgrade:FeeManager',
    'setKSULockBonus',
];

/**
 * Splits the Base batch in two Safe transactions, both executed under the pause:
 *   part 1 (atomic, the money paths): checkBefore → every core upgrade, the UserManager migration with the rewards
 *          contract, syncUserFees, the share-return pair → checkAfter (still paused; price checked, no KASU probes or
 *          fee routing);
 *   part 2 (atomic, the KASU wiring): checkBefore → bonus → locking → FeeManager →
 *          setKSULockBonus → checkAfter (everything, still paused) → unpause.
 * Each part keeps its own guard pair; the pause between them is what makes the split safe. Refused when an
 * external TVL clear is needed (it needs the system unpaused; build the single batch then).
 */
export function splitSteps(inputs: BatchInputs): {
    part1: Step[];
    part2: Step[];
} {
    if (inputs.variant !== 'full')
        throw new Error('only the Base batch can be split');
    if (inputs.tvlClears.length)
        throw new Error(
            'a split batch cannot clear external TVL (whenNotPaused): build it whole',
        );
    const all = buildSteps(inputs);
    const guard = inputs.implementations.UpgradeBatchGuard!;
    const before = all[0];
    const after = (part: BatchPart): Step => ({
        id: 'guard:after',
        to: guard,
        call: 'checkAfter',
        args: [deploymentArg(inputs), postConditionsArg(inputs, part)],
        description:
            part === 'part1'
                ? 'guard.checkAfter (part 1): core upgrades, migration, custody, beacons, probes and the price; system still paused'
                : 'guard.checkAfter (part 2): everything of the single batch, including the KASU wiring and fee routing; system still paused',
    });
    const core = all.filter(
        (s) =>
            !KSU_STEP_IDS.includes(s.id) &&
            !['guard:before', 'guard:after', 'unpause'].includes(s.id),
    );
    const ksu = all.filter((s) => KSU_STEP_IDS.includes(s.id));
    const unpause = all.find((s) => s.id === 'unpause')!;
    return {
        part1: [before, ...core, after('part1')],
        part2: [before, ...ksu, after('part2'), unpause],
    };
}

/** Order rules of a split: the concatenation obeys every rule of the single batch, and each part is self-contained. */
export function checkSplit(part1: Step[], part2: Step[]): string[] {
    const errors = checkOrder([...part1, ...part2], 'full');
    const ids1 = part1.map((s) => s.id);
    const ids2 = part2.map((s) => s.id);
    if (ids1[0] !== 'guard:before' || ids1[ids1.length - 1] !== 'guard:after')
        errors.push('part 1 must start and end with the guard');
    if (
        ids2[0] !== 'guard:before' ||
        ids2[ids2.length - 2] !== 'guard:after' ||
        ids2[ids2.length - 1] !== 'unpause'
    )
        errors.push(
            'part 2 must start with the guard and end with the guard post-check, then unpause',
        );
    if (ids1.some((id) => KSU_STEP_IDS.includes(id) || id === 'unpause'))
        errors.push('part 1 must not touch the KASU wiring or unpause');
    if (
        ids2.some(
            (id) =>
                !KSU_STEP_IDS.includes(id) &&
                !['guard:before', 'guard:after', 'unpause'].includes(id),
        )
    )
        errors.push('part 2 holds only the KASU wiring');
    return errors;
}

/* ========== Safe execution: MultiSend payload, safeTxHash, approved-hash signatures ========== */

/**
 * MultiSendCallOnly per Safe version (safe-deployments canonical and eip155 addresses). The builder and the
 * rehearsal pick the one with code on the chain; the Transaction Builder uses the same contract for the Safe's version.
 */
export const MULTISEND_CALL_ONLY: Record<string, string[]> = {
    '1.3.0': [
        '0x40A2aCCbd92BCA938b02010E17A5b8929b49130D',
        '0xA1dabEF33b3B82c7814B6D82A79e50F4AC44102B',
    ],
    '1.4.1': ['0x9641d764fc13c8B624c04430C7356C1C7C8102e2'],
};

/**
 * keccak256 of MultiSendCallOnly's runtime code per Safe version (410 bytes each), read on Base and XDC at both 1.3.0
 * addresses and the 1.4.1 address. The Safe DELEGATECALLs this contract, so any candidate, an override included, must
 * carry exactly this code.
 */
export const MULTISEND_CALL_ONLY_CODEHASH: Record<string, string> = {
    '1.3.0':
        '0xa9865ac2d9c7a1591619b188c4d88167b50df6cc0c5327fcbd1c8c75f7c066ad',
    '1.4.1':
        '0xecd5bd14a08c5d2122379900b2f272bdf107a7e92423c10dd5fe3254386c9939',
};

/** Chain ids of local development nodes (no Safe deployments there), the only place an unknown code is accepted. */
export const LOCAL_CHAIN_IDS = [31337n, 1337n];

/**
 * Picks the MultiSendCallOnly for a Safe version from the candidates (`override` replaces them): the first with code.
 * Off a local node its runtime code must hash to the pinned MultiSendCallOnly code of that version.
 */
export function chooseMultiSendCallOnly(
    version: string,
    candidates: { address: string; code: string }[],
    chainId: bigint,
): { address?: string; error?: string } {
    const withCode = candidates.find((c) => c.code !== '0x');
    if (!withCode)
        return {
            error: `no MultiSendCallOnly for Safe ${version} has code on this chain`,
        };
    if (LOCAL_CHAIN_IDS.includes(chainId)) return { address: withCode.address };
    const expected = MULTISEND_CALL_ONLY_CODEHASH[version];
    if (!expected)
        return {
            error: `no pinned MultiSendCallOnly code for Safe ${version}`,
        };
    const actual = keccak256(withCode.code);
    if (actual.toLowerCase() !== expected)
        return {
            error: `${withCode.address} is not MultiSendCallOnly ${version}: runtime code hash ${actual}, expected ${expected}`,
        };
    return { address: withCode.address };
}

/** `multiSend(bytes)` payload as the Transaction Builder encodes it: per call uint8 op 0, to, value, length, data. */
export function multiSendPayload(
    txs: { to: string; value: string; data: string }[],
): string {
    return (
        '0x' +
        txs
            .map((t) => {
                const data = t.data.replace(/^0x/, '');
                return (
                    '00' +
                    getAddress(t.to).slice(2).toLowerCase() +
                    BigInt(t.value).toString(16).padStart(64, '0') +
                    (data.length / 2).toString(16).padStart(64, '0') +
                    data
                );
            })
            .join('')
    );
}

export function multiSendCalldata(payload: string): string {
    return new Interface([
        'function multiSend(bytes transactions)',
    ]).encodeFunctionData('multiSend', [payload]);
}

const SAFE_TX_TYPEHASH =
    '0xbb8310d486368db6bd6f849402fdd73ad53d316b5a4b2644ad6efe0f941286d8';
const DOMAIN_SEPARATOR_TYPEHASH =
    '0x47e79534a245952e8b16893a336b85a3d9ea9fa8c573f3d803afb92a79469218';

/**
 * The Safe (>= 1.3.0) transaction hash with no value and no refund, as `getTransactionHash`. `operation` defaults to 1, a
 * DELEGATECALL to MultiSendCallOnly (a batch); 0 is a direct CALL (a one-call transaction).
 */
export function safeTxHash(input: {
    chainId: bigint;
    safe: string;
    to: string;
    data: string;
    nonce: bigint;
    operation?: 0 | 1;
}): string {
    const domain = keccak256(
        coder.encode(
            ['bytes32', 'uint256', 'address'],
            [DOMAIN_SEPARATOR_TYPEHASH, input.chainId, input.safe],
        ),
    );
    const struct = keccak256(
        coder.encode(
            [
                'bytes32',
                'address',
                'uint256',
                'bytes32',
                'uint8',
                'uint256',
                'uint256',
                'uint256',
                'address',
                'address',
                'uint256',
            ],
            [
                SAFE_TX_TYPEHASH,
                input.to,
                0,
                keccak256(input.data),
                input.operation ?? 1,
                0,
                0,
                0,
                ZERO,
                ZERO,
                input.nonce,
            ],
        ),
    );
    return keccak256('0x1901' + domain.slice(2) + struct.slice(2));
}

/** Pre-approved (`approveHash`) signatures: r = owner, s = 0, v = 1, ordered by owner address as the Safe requires. */
export function approvedHashSignatures(owners: string[]): string {
    return (
        '0x' +
        [...owners]
            .map((o) => getAddress(o))
            .sort((x, y) => (BigInt(x) < BigInt(y) ? -1 : 1))
            .map(
                (o) =>
                    o.slice(2).toLowerCase().padStart(64, '0') +
                    '0'.repeat(64) +
                    '01',
            )
            .join('')
    );
}

/** EIP-7825 per-transaction gas cap; chains without it are bounded by the block gas limit only. */
export const TX_GAS_CAP = 16_777_216n;

/**
 * L-G5: the rehearsal refuses a batch transaction whose gas on the fork exceeds this share of min(per-transaction cap,
 * block gas limit), in percent. The headroom absorbs what can change between the rehearsal and the execution (on Lite,
 * locks anyone can still add while the system runs; on any chain, a later block's state), so a batch never reaches
 * the signers close to a limit that would make it fail on chain.
 */
export const GAS_REFUSAL_PERCENT = 80n;

/** The gas a batch transaction may use on the fork rehearsal, and the reason it is refused above that. */
export function gasRefusal(input: {
    used: bigint;
    estimate: bigint;
    cap: bigint;
    blockLimit: bigint;
}): { limit: bigint; threshold: bigint; error?: string } {
    const limit = input.cap < input.blockLimit ? input.cap : input.blockLimit;
    const threshold = (limit * GAS_REFUSAL_PERCENT) / 100n;
    const worst = input.used > input.estimate ? input.used : input.estimate;
    return {
        limit,
        threshold,
        error:
            worst > threshold
                ? `gas ${worst} is above ${GAS_REFUSAL_PERCENT}% of the limit ${limit} (threshold ${threshold}): ` +
                  'split the Base batch (ROLLOUT_SPLIT=1) or find what grew (fixed term locks, holders)'
                : undefined,
    };
}

/**
 * D-1, the upgrade batch side: the current epoch's KSU price snapshot, if it is taken, must be the price the batch's
 * post-check expects (it prices every loyalty level of the epoch and cannot be retaken within it). Not taken yet is
 * fine: it will come from the fixed price contract.
 */
export function mainBatchSnapshotError(s: {
    currentEpoch: bigint;
    priceUpdateEpoch: bigint;
    ksuEpochTokenPrice: bigint;
    nextEpochStart: bigint;
    price: bigint;
}): string | undefined {
    if (s.priceUpdateEpoch !== s.currentEpoch) return undefined;
    if (s.ksuEpochTokenPrice === s.price) return undefined;
    return (
        `the KSU price snapshot of epoch ${s.currentEpoch} is ${s.ksuEpochTokenPrice}, not the price ${s.price}: it ` +
        'prices every loyalty level of this epoch and cannot change before the next epoch. Wait for the next epoch ' +
        `boundary (${new Date(
            Number(s.nextEpochStart) * 1000,
        ).toISOString()}) and rebuild (the guard refuses the batch ` +
        'until then)'
    );
}

/* ========== deployed contracts: changed (upgraded) or unchanged (bytecode-checked) ========== */

/**
 * Every contract of a deployment's address book that this repository compiles, per variant: the contract its proxy
 * (or beacon) runs, or the contract itself when it is not upgradeable (`direct`).
 */
export const DEPLOYED_CONTRACTS: Record<
    string,
    { full?: string; lite?: string; direct?: true }
> = {
    LendingPoolManager: {
        full: C.LendingPoolManager,
        lite: C.LendingPoolManager,
    },
    KasuController: { full: C.KasuController, lite: C.KasuController },
    KasuPoolExternalTVL: {
        full: C.KasuPoolExternalTVL,
        lite: C.KasuPoolExternalTVL,
    },
    SystemVariables: { full: C.SystemVariables, lite: C.SystemVariables },
    LendingPool: { full: C.LendingPool, lite: C.LendingPool },
    PendingPool: { full: C.PendingPool, lite: C.PendingPool },
    LendingPoolTranche: {
        full: C.LendingPoolTranche,
        lite: C.LendingPoolTranche,
    },
    UserManager: { full: C.UserManager, lite: C.UserManagerLite },
    UserLoyaltyRewards: {
        full: C.UserLoyaltyRewards,
        lite: C.UserLoyaltyRewardsLite,
    },
    KsuPrice: {
        full: C.KsuPriceManual,
        lite: 'src/core/KsuPriceLite.sol:KsuPriceLite',
    },
    KSULockBonus: { full: C.KSULockBonus, lite: C.KSULockBonus },
    KSULocking: { full: C.KSULocking, lite: C.KSULockingLite },
    FeeManager: {
        full: C.FeeManager,
        lite: 'src/core/ProtocolFeeManagerLite.sol:ProtocolFeeManagerLite',
    },
    FixedTermDeposit: { full: C.FixedTermDeposit, lite: C.FixedTermDeposit },
    ClearingCoordinator: {
        full: 'src/core/clearing/ClearingCoordinator.sol:ClearingCoordinator',
        lite: 'src/core/clearing/ClearingCoordinator.sol:ClearingCoordinator',
    },
    AcceptedRequestsCalculation: {
        full: 'src/core/clearing/AcceptedRequestsCalculation.sol:AcceptedRequestsCalculation',
        lite: 'src/core/clearing/AcceptedRequestsCalculation.sol:AcceptedRequestsCalculation',
    },
    LendingPoolFactory: {
        full: 'src/core/lendingPool/LendingPoolFactory.sol:LendingPoolFactory',
        lite: 'src/core/lendingPool/LendingPoolFactory.sol:LendingPoolFactory',
    },
    KasuAllowList: {
        full: 'src/core/KasuAllowList.sol:KasuAllowList',
        lite: 'src/core/KasuAllowList.sol:KasuAllowList',
    },
    Swapper: {
        full: 'src/core/Swapper.sol:Swapper',
        lite: 'src/core/Swapper.sol:Swapper',
    },
    // the old token on Base, replaced by KASU in the batch; XDC has none
    KSU: { full: 'src/token/KSU.sol:KSU' },
    KasuKycSigner: {
        full: 'src/core/KasuKycSigner.sol:KasuKycSigner',
        lite: 'src/core/KasuKycSigner.sol:KasuKycSigner',
        direct: true,
    },
};

/** Proxies the batch leaves on their code: compiled identically at 18bc1c4 and now. */
export const UNCHANGED_DEPLOYED: Record<Variant, string[]> = {
    full: [
        'ClearingCoordinator',
        'AcceptedRequestsCalculation',
        'LendingPoolFactory',
        'KasuAllowList',
        'Swapper',
        'KSU',
    ],
    lite: [
        'ClearingCoordinator',
        'AcceptedRequestsCalculation',
        'LendingPoolFactory',
        'KasuAllowList',
        'Swapper',
        'KsuPrice',
        'FeeManager',
    ],
};

/**
 * Hash of a contract's runtime code as compiled, without the trailing CBOR metadata (immutables are zero in compiler
 * output). Two builds with the same settings give the same hash exactly when the executable code is the same.
 */
export function runtimeCodeHash(deployedBytecode: string): string {
    const code = deployedBytecode.replace(/^0x/, '');
    if (code.length < 4) return keccak256('0x');
    const metaLength = parseInt(code.slice(-4), 16);
    return keccak256('0x' + code.slice(0, code.length - (metaLength + 2) * 2));
}

/**
 * The deployment rule, checked against the 18bc1c4 baseline: a deployed contract whose code changed must be upgraded
 * (and be upgradeable); one whose code did not change must be on the unchanged list and not upgraded.
 * `baseline` and `current` map fully qualified names to `runtimeCodeHash` (absent from the baseline: new code).
 */
export function checkDeployedCoverage(
    variant: Variant,
    baseline: Record<string, string>,
    current: Record<string, string>,
): string[] {
    const errors: string[] = [];
    const targets = new Set(
        upgradeTargets(variant).map((t) => t.key as string),
    );
    const unchanged = new Set(UNCHANGED_DEPLOYED[variant]);
    const pre = new Set(PRE_UPGRADED[variant].map((p) => p.key as string));
    for (const k of pre)
        if (targets.has(k) || unchanged.has(k))
            errors.push(
                `${variant}: ${k} is upgraded by an earlier batch and must be neither a target nor unchanged`,
            );
    for (const [key, c] of Object.entries(DEPLOYED_CONTRACTS)) {
        const fqn = c[variant];
        if (!fqn) {
            if (targets.has(key) || unchanged.has(key))
                errors.push(`${variant}: ${key} is not deployed on ${variant}`);
            continue;
        }
        if (!current[fqn]) {
            errors.push(`${variant}: ${fqn} is not compiled`);
            continue;
        }
        const changed = baseline[fqn] !== current[fqn];
        if (pre.has(key)) {
            if (!changed)
                errors.push(
                    `${variant}: ${key} did not change but an earlier batch upgrades it`,
                );
            continue;
        }
        if (changed && c.direct)
            errors.push(
                `${variant}: ${key} changed but is not upgradeable: it needs a redeployment`,
            );
        else if (changed && !targets.has(key))
            errors.push(
                `${variant}: ${key} (${fqn}) changed since 18bc1c4 but is not upgraded`,
            );
        else if (changed && unchanged.has(key))
            errors.push(
                `${variant}: ${key} changed but is on the unchanged list`,
            );
        else if (!changed && targets.has(key))
            errors.push(`${variant}: ${key} did not change but is upgraded`);
        else if (!changed && !c.direct && !unchanged.has(key))
            errors.push(
                `${variant}: ${key} did not change but is not on the unchanged list`,
            );
    }
    for (const t of targets)
        if (!DEPLOYED_CONTRACTS[t])
            errors.push(
                `${variant}: upgrade target ${t} is not a deployed contract`,
            );
    return errors;
}
