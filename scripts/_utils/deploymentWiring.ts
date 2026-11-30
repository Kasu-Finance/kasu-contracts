/**
 * Pure comparison logic for "initialized by us": the wiring written at initialization and the constructor
 * immutables of every contract must equal the deployment's own addresses. The chain reads live in wiringReader.ts;
 * everything here is offline-testable with fixtures.
 */
import { getAddress } from 'ethers';
import { DeploymentMode } from './deploymentPlan';

export type AddressBook = Record<string, { address?: string; proxyType?: string } | undefined>;

export interface WiringCheck {
    category: string;
    passed: boolean;
    message: string;
}

export interface WiringContext {
    book: AddressBook;
    /** Underlying asset when it is not in the book as `USDC`. */
    usdc?: string;
    /** Wrapped native token of the chain (an immutable of the LendingPoolManager). */
    wrappedNative?: string;
}

/** Roles used below: export names of the book, plus `USDC` and `WRAPPED_NATIVE` from the chain. */
export const IMMUTABLE_ROLES: Record<string, string> = {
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
    _pendingPoolBeacon: 'PendingPool',
    _lendingPoolBeacon: 'LendingPool',
    _lendingPoolTrancheBeacon: 'LendingPoolTranche',
    _underlyingAsset: 'USDC',
    _weth: 'WRAPPED_NATIVE',
    _swapper: 'Swapper',
};

/** Storage variables written by the initializers: contract export name -> variable label -> role. */
export function storageWiring(mode: DeploymentMode): Record<string, Record<string, string>> {
    const wiring: Record<string, Record<string, string>> = {
        LendingPoolManager: {
            _lendingPoolFactory: 'LendingPoolFactory',
            _kasuAllowList: 'KasuAllowList',
            _userManager: 'UserManager',
            _clearingCoordinator: 'ClearingCoordinator',
        },
        FixedTermDeposit: {
            _lendingPoolManager: 'LendingPoolManager',
            _clearingCoordinator: 'ClearingCoordinator',
        },
        KasuAllowList: { _lendingPoolManager: 'LendingPoolManager' },
        UserManager: { _lendingPoolManager: 'LendingPoolManager' },
    };
    if (mode === 'full') {
        wiring.UserLoyaltyRewards = { _userManager: 'UserManager' };
        wiring.KSULocking = { _ksuToken: 'KSU', _feeToken: 'USDC' };
    }
    return wiring;
}

/** Resolves a role to the address this deployment uses for it. */
export function resolveRole(role: string, ctx: WiringContext): string | undefined {
    if (role === 'USDC') return ctx.book.USDC?.address || ctx.usdc || undefined;
    if (role === 'WRAPPED_NATIVE') return ctx.wrappedNative || undefined;
    // after the 2026-11 batch the deployment's KSU role is the KASU token (KSULocking migrated, rewards in KASU)
    if (role === 'KSU') return ctx.book.KASU?.address || ctx.book.KSU?.address || undefined;
    return ctx.book[role]?.address || undefined;
}

export function isAddressType(typeString: string | undefined): boolean {
    return !!typeString && (typeString.startsWith('contract ') || typeString.startsWith('address'));
}

function same(a: string, b: string): boolean {
    try {
        return getAddress(a) === getAddress(b);
    } catch {
        return false;
    }
}

export interface FoundImmutable {
    name: string;
    value: string;
    typeString?: string;
}

/** Every address-typed immutable of one contract must be the deployment's own address for that role. */
export function compareImmutables(
    exportName: string,
    found: FoundImmutable[],
    ctx: WiringContext,
): WiringCheck[] {
    const out: WiringCheck[] = [];
    for (const item of found) {
        if (!isAddressType(item.typeString)) continue;
        const role = IMMUTABLE_ROLES[item.name];
        if (!role) {
            out.push({
                category: 'Wiring',
                passed: false,
                message: `${exportName}: address immutable ${item.name} (${item.value}) has no expected role`,
            });
            continue;
        }
        const expected = resolveRole(role, ctx);
        const ok = !!expected && same(expected, item.value);
        out.push({
            category: 'Wiring',
            passed: ok,
            message: ok
                ? `${exportName}.${item.name} is this deployment's ${role}`
                : `${exportName}.${item.name} is ${item.value}, expected the deployment's ${role} (${expected ?? 'unknown'})`,
        });
    }
    return out;
}

/** Variables set by the initializers must equal the deployment's own addresses. `found` is label -> address. */
export function compareStorageWiring(
    exportName: string,
    found: Record<string, string | undefined>,
    mode: DeploymentMode,
    ctx: WiringContext,
): WiringCheck[] {
    const spec = storageWiring(mode)[exportName] ?? {};
    return Object.entries(spec).map(([label, role]) => {
        const value = found[label];
        const expected = resolveRole(role, ctx);
        const ok = !!value && !!expected && same(expected, value);
        return {
            category: 'Wiring',
            passed: ok,
            message: ok
                ? `${exportName}.${label} is this deployment's ${role}`
                : `${exportName}.${label} is ${value ?? '(unreadable)'}, expected the deployment's ${role} (${expected ?? 'unknown'})`,
        };
    });
}

/**
 * Accounts that must NOT hold ROLE_KASU_ADMIN once control is handed over: the phase-1 admin that deploy_3 revokes,
 * the deployer, and retired admins; never an account that is meant to hold it (the multisig).
 */
export function finalPhaseForbiddenAdmins(input: {
    multisig: string;
    admin?: string;
    deployer?: string;
    revoked?: string[];
}): string[] {
    const all = [input.admin, input.deployer, ...(input.revoked ?? [])].filter((a): a is string => !!a);
    const seen = new Set<string>();
    const out: string[] = [];
    for (const a of all) {
        const key = a.toLowerCase();
        if (key === input.multisig.toLowerCase() || seen.has(key)) continue;
        seen.add(key);
        out.push(a);
    }
    return out;
}
