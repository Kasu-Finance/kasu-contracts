/**
 * Read-only post-deployment state checks, shared by deploy_1.ts (fail the run), admin/validateDeployment.ts and
 * smokeTests/validateDeploymentComplete.ts. Chain reads only; the pure parts live in deploymentPlan.ts.
 */
import { Contract, Provider, ZeroAddress, getAddress, keccak256, toUtf8Bytes } from 'ethers';
import {
    DeploymentMode,
    INITIALIZABLE_SLOT,
    evaluateInitVersions,
    parseInitializedVersion,
    requiredInitializedProxies,
} from './deploymentPlan';
import { isLocalNetworkName } from './testMockPolicy';
import { compareImmutables, compareStorageWiring, resolveRole, storageWiring, WiringContext } from './deploymentWiring';
import { readImmutables, readStorageAddresses } from './wiringReader';
import { contractNameFor } from './deploymentPlan';

const IMPLEMENTATION_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';

export interface StateCheck {
    category: string;
    passed: boolean;
    message: string;
}

export type AddressBook = Record<string, { address?: string; proxyType?: string } | undefined>;

const ROLE_KASU_ADMIN = '0x0000000000000000000000000000000000000000000000000000000000000000';
const ROLE_LENDING_POOL_FACTORY = keccak256(toUtf8Bytes('ROLE_LENDING_POOL_FACTORY'));

export interface StateCheckOptions {
    provider: Provider;
    networkName: string;
    mode: DeploymentMode;
    addresses: AddressBook;
    /** Accounts that must hold ROLE_KASU_ADMIN (the admin after phase 1, the multisig after phase 3). */
    expectedAdmins: string[];
    /** Accounts that must NOT hold ROLE_KASU_ADMIN (deployer and retired admins after phase 3). */
    forbiddenAdmins: string[];
    /** Wrapped native token of the chain (LendingPoolManager immutable). */
    wrappedNative?: string;
    /** Underlying asset of the chain when the book has no `USDC` entry. */
    usdc?: string;
}

export async function readInitializedVersion(provider: Provider, address: string): Promise<bigint> {
    return parseInitializedVersion(await provider.getStorage(address, INITIALIZABLE_SLOT));
}

async function tryCall<T>(fn: () => Promise<T>): Promise<{ ok: true; value: T } | { ok: false }> {
    try {
        return { ok: true, value: await fn() };
    } catch {
        return { ok: false };
    }
}

/** Runs every state check; never throws on a failed check, only reports it. */
export async function checkDeploymentState(options: StateCheckOptions): Promise<StateCheck[]> {
    const { provider, addresses, mode } = options;
    const out: StateCheck[] = [];
    const addr = (name: string): string | undefined => addresses[name]?.address || undefined;
    const hasMockUsdc = !!addresses.USDC?.proxyType;

    // 1. No proxy left at initializer version 0.
    const required = requiredInitializedProxies({ mode, deployMockUsdc: hasMockUsdc });
    const versions: Record<string, bigint | undefined> = {};
    for (const name of required) {
        const a = addr(name);
        versions[name] = a ? await readInitializedVersion(provider, a) : undefined;
    }
    for (const c of evaluateInitVersions(required, versions)) {
        out.push({ category: 'Initialization', passed: c.passed, message: c.message });
    }

    // 2. Registry: controller -> LendingPoolManager, and the manager points back at the controller.
    const controllerAddr = addr('KasuController');
    const lpmAddr = addr('LendingPoolManager');
    if (controllerAddr && lpmAddr) {
        const controller = new Contract(
            controllerAddr,
            [
                'function lendingPoolRegistry() view returns (address)',
                'function hasRole(bytes32,address) view returns (bool)',
            ],
            provider,
        );
        const registry = await tryCall(() => controller.lendingPoolRegistry() as Promise<string>);
        const registryOk = registry.ok && getAddress(registry.value) === getAddress(lpmAddr);
        out.push({
            category: 'Registry',
            passed: registryOk,
            message: registryOk
                ? `KasuController.lendingPoolRegistry() is the LendingPoolManager (${lpmAddr})`
                : `KasuController.lendingPoolRegistry() is ${registry.ok ? registry.value : '(unreadable)'}, expected ${lpmAddr}`,
        });

        const lpm = new Contract(lpmAddr, ['function kasuController() view returns (address)'], provider);
        const back = await tryCall(() => lpm.kasuController() as Promise<string>);
        const backOk = back.ok && getAddress(back.value) === getAddress(controllerAddr);
        out.push({
            category: 'Registry',
            passed: backOk,
            message: backOk
                ? 'LendingPoolManager.kasuController() is the KasuController'
                : `LendingPoolManager.kasuController() is ${back.ok ? back.value : '(unreadable)'}, expected ${controllerAddr}`,
        });

        // 3. Roles.
        for (const admin of options.expectedAdmins.filter(Boolean)) {
            const has = await tryCall(() => controller.hasRole(ROLE_KASU_ADMIN, admin) as Promise<boolean>);
            out.push({
                category: 'Roles',
                passed: has.ok && has.value,
                message: `ROLE_KASU_ADMIN held by expected admin ${admin}: ${has.ok && has.value}`,
            });
        }
        for (const bad of options.forbiddenAdmins.filter(Boolean)) {
            const has = await tryCall(() => controller.hasRole(ROLE_KASU_ADMIN, bad) as Promise<boolean>);
            out.push({
                category: 'Roles',
                passed: has.ok && !has.value,
                message: `ROLE_KASU_ADMIN not held by ${bad}: ${has.ok && !has.value}`,
            });
        }
        const factoryAddr = addr('LendingPoolFactory');
        if (factoryAddr) {
            const has = await tryCall(
                () => controller.hasRole(ROLE_LENDING_POOL_FACTORY, factoryAddr) as Promise<boolean>,
            );
            out.push({
                category: 'Roles',
                passed: has.ok && has.value,
                message: `ROLE_LENDING_POOL_FACTORY held by LendingPoolFactory: ${has.ok && has.value}`,
            });
        }
    } else {
        out.push({
            category: 'Registry',
            passed: false,
            message: 'KasuController or LendingPoolManager missing from the deployment',
        });
    }

    // 4. UserManager is bound to the LendingPoolManager (first own storage slot).
    const umAddr = addr('UserManager');
    if (umAddr && lpmAddr) {
        const word = await provider.getStorage(umAddr, 0);
        const stored = getAddress('0x' + word.slice(26));
        const ok = stored === getAddress(lpmAddr);
        out.push({
            category: 'Initialization',
            passed: ok,
            message: ok
                ? 'UserManager is bound to the LendingPoolManager'
                : `UserManager lendingPoolManager is ${stored}, expected ${lpmAddr}`,
        });
    }

    // 5. Price contract: KsuPriceManual (bounded, role-gated) on full chains, the zero-price Lite contract on lite.
    const priceAddr = addr('KsuPrice');
    if (priceAddr) {
        const price = new Contract(
            priceAddr,
            [
                'function ksuTokenPrice() view returns (uint256)',
                'function MAX_KSU_PRICE() view returns (uint256)',
                'function MIN_KSU_PRICE() view returns (uint256)',
                'function lastPriceUpdate() view returns (uint256)',
            ],
            provider,
        );
        const max = await tryCall(() => price.MAX_KSU_PRICE() as Promise<bigint>);
        const current = await tryCall(() => price.ksuTokenPrice() as Promise<bigint>);
        if (mode === 'full') {
            const min = await tryCall(() => price.MIN_KSU_PRICE() as Promise<bigint>);
            const isManual = max.ok && max.value > 0n;
            out.push({
                category: 'Price',
                passed: isManual,
                message: isManual
                    ? 'KsuPrice is KsuPriceManual (bounded, role-gated)'
                    : 'KsuPrice is NOT KsuPriceManual (no MAX_KSU_PRICE): an open price setter is not allowed',
            });
            const inRange =
                current.ok && min.ok && max.ok && current.value >= min.value && current.value <= max.value;
            out.push({
                category: 'Price',
                passed: inRange,
                message: inRange
                    ? `KSU price is set (${current.ok ? current.value : '?'})`
                    : 'KSU price is not set inside the absolute range',
            });
        } else {
            const isLite = !max.ok && current.ok && current.value === 0n;
            out.push({
                category: 'Price',
                passed: isLite,
                message: isLite ? 'KsuPrice is the Lite zero-price contract' : 'KsuPrice is not the Lite contract',
            });
        }
    }

    // 6. No test mock on a real chain: MockUSDC has `test_mock()`, SystemVariablesTestable an open `startClearing()`.
    if (!isLocalNetworkName(options.networkName)) {
        const usdc = addr('USDC');
        if (usdc) {
            const probe = new Contract(usdc, ['function test_mock() pure'], provider);
            const isMock = (await tryCall(() => probe.test_mock())).ok;
            out.push({
                category: 'Test mocks',
                passed: !isMock,
                message: isMock ? 'USDC is the MockUSDC test contract' : 'USDC is not a test mock',
            });
        }
        const sv = addr('SystemVariables');
        if (sv) {
            const probe = new Contract(sv, ['function startClearing()'], provider);
            const isMock = (await tryCall(() => probe.startClearing.staticCall())).ok;
            out.push({
                category: 'Test mocks',
                passed: !isMock,
                message: isMock
                    ? 'SystemVariables is the SystemVariablesTestable test contract'
                    : 'SystemVariables is not a test mock',
            });
        }
    }

    out.push(...(await checkWiring(options)));

    return out;
}

/**
 * "Initialized by us": reads back what the initializers wrote and what the constructors embedded, and compares it to
 * the deployment's own addresses. Works on any deployment, including one made by the earlier two-step script, where
 * "version 1" alone would not show who initialized a proxy.
 */
export async function checkWiring(options: StateCheckOptions): Promise<StateCheck[]> {
    const { provider, addresses, mode } = options;
    const out: StateCheck[] = [];
    const ctx: WiringContext = { book: addresses, usdc: options.usdc, wrappedNative: options.wrappedNative };
    const isLocal = isLocalNetworkName(options.networkName);

    for (const [name, entry] of Object.entries(addresses)) {
        if (!entry?.address || !entry.proxyType || name === 'USDC') continue;
        let contractName = contractNameFor(name, mode);
        if (isLocal && name === 'SystemVariables') {
            const probe = new Contract(entry.address, ['function startClearing()'], provider);
            if ((await tryCall(() => probe.startClearing.staticCall())).ok) contractName = 'SystemVariablesTestable';
        }

        // implementation behind the proxy / beacon
        let implementation: string | undefined;
        if (entry.proxyType === 'TransparentProxy') {
            implementation = getAddress('0x' + (await provider.getStorage(entry.address, IMPLEMENTATION_SLOT)).slice(26));
        } else {
            const beacon = new Contract(entry.address, ['function implementation() view returns (address)'], provider);
            const impl = await tryCall(() => beacon.implementation() as Promise<string>);
            implementation = impl.ok ? impl.value : undefined;
        }
        if (!implementation || implementation === ZeroAddress) {
            out.push({ category: 'Wiring', passed: false, message: `${name}: implementation not found` });
            continue;
        }

        const found = await readImmutables(provider, implementation, contractName);
        if (!found) {
            out.push({ category: 'Wiring', passed: false, message: `${name}: no compiled artifact for ${contractName}` });
        } else {
            out.push(...compareImmutables(name, found, ctx));
        }

        const labels = Object.keys(storageWiring(mode)[name] ?? {});
        if (labels.length > 0) {
            const values = await readStorageAddresses(provider, entry.address, contractName, labels);
            out.push(...compareStorageWiring(name, values, mode, ctx));
        }
    }

    // KSULockBonus exposes its initializer arguments through public getters.
    const bonus = addresses.KSULockBonus?.address;
    if (bonus && mode === 'full') {
        const c = new Contract(
            bonus,
            ['function ksuLocking() view returns (address)', 'function ksuToken() view returns (address)'],
            provider,
        );
        for (const { getter, role, expected } of bonusGetterExpectations(ctx)) {
            const value = await tryCall(() => c[getter]() as Promise<string>);
            const ok = value.ok && !!expected && getAddress(value.value) === getAddress(expected);
            out.push({
                category: 'Wiring',
                passed: ok,
                message: ok
                    ? `KSULockBonus.${getter}() is this deployment's ${role}`
                    : `KSULockBonus.${getter}() is ${value.ok ? value.value : '(unreadable)'}, expected ${expected}`,
            });
        }
    }
    return out;
}

/**
 * What KSULockBonus's initializer getters must answer. The token resolves through the `KSU` role, like every other
 * wiring check: the KASU book entry when the book has one (after the 2026-11 batch the bonus is initialized with
 * KASU), the old KSU otherwise.
 */
export function bonusGetterExpectations(
    ctx: WiringContext,
): { getter: 'ksuLocking' | 'ksuToken'; role: string; expected: string | undefined }[] {
    return [
        { getter: 'ksuLocking', role: 'KSULocking', expected: resolveRole('KSULocking', ctx) },
        { getter: 'ksuToken', role: 'KSU', expected: resolveRole('KSU', ctx) },
    ];
}

/** Throws with every failed check listed. */
export function assertStateChecks(checks: StateCheck[]): void {
    const failed = checks.filter((c) => !c.passed);
    if (failed.length > 0) {
        throw new Error(
            `Deployment state checks failed:\n` + failed.map((c) => `  [${c.category}] ${c.message}`).join('\n'),
        );
    }
}
