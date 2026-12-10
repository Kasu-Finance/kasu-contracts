/**
 * Base EURC pool set-up batches (runbook ops/plans/eurc-chain-runbook.md §3) and their read-back, pure functions.
 *
 *   A  pool admin Safe   → EURC LendingPoolManager.createPool(config)                     (one per pool)
 *   B  pool admin Safe   → EURC KasuController.grantLendingPoolRole(pool, role, account)  (three per pool)
 *   C  pool manager Safe → EURC LendingPoolManager.addLendingPoolTrancheFixedTermDeposit + updateFixedTermDepositAllowlist
 *
 * Every `to` is checked against the base-eurc address book and refused when it is any other deployment's contract
 * (XDC AUDD's role grants once went to another chain's controller as silent no-ops). The plan file is JSON
 * (`EurcPoolPlan`); pool and tranche addresses are filled in after batch A executes.
 */
import { getAddress, Interface, keccak256, toUtf8Bytes } from 'ethers';

export const ROLE = {
    ROLE_POOL_ADMIN: keccak256(toUtf8Bytes('ROLE_POOL_ADMIN')),
    ROLE_POOL_CLEARING_MANAGER: keccak256(toUtf8Bytes('ROLE_POOL_CLEARING_MANAGER')),
    ROLE_POOL_MANAGER: keccak256(toUtf8Bytes('ROLE_POOL_MANAGER')),
    ROLE_POOL_FUNDS_MANAGER: keccak256(toUtf8Bytes('ROLE_POOL_FUNDS_MANAGER')),
} as const;
export type RoleName = keyof typeof ROLE;

export const IFACE = new Interface([
    'function createPool((string poolName,string poolSymbol,uint256 targetExcessLiquidityPercentage,uint256 minExcessLiquidityPercentage,(uint256 ratio,uint256 interestRate,uint256 minDepositAmount,uint256 maxDepositAmount)[] tranches,address poolAdmin,address drawRecipient,uint256 desiredDrawAmount) createPoolConfig)',
    'function grantLendingPoolRole(address lendingPool, bytes32 role, address account)',
    'function addLendingPoolTrancheFixedTermDeposit(address lendingPool, address tranche, uint256 epochLockDuration, uint256 epochInterestRate, bool whitelistedOnly)',
    'function updateFixedTermDepositAllowlist(address lendingPool, uint256 configId, address[] users, bool[] isAllowedList)',
]);

export type PlanTranche = { ratio: string; interestRate: string; minDepositAmount: string; maxDepositAmount: string };
export type PlanFixedTerm = {
    tranche: string; // tranche address (after batch A)
    epochLockDuration: number;
    epochInterestRate: string;
    whitelistedOnly: boolean;
    allowlist: string[];
};
export type PlanPool = {
    poolName: string;
    poolSymbol: string;
    targetExcessLiquidityPercentage: string;
    minExcessLiquidityPercentage: string;
    tranches: PlanTranche[];
    drawRecipient: string;
    desiredDrawAmount: string;
    address?: string; // lending pool, after batch A
    fixedTerm?: PlanFixedTerm[];
};
export type EurcPoolPlan = { pools: PlanPool[] };

export type Safes = { poolAdmin: string; poolManager: string };
export type Book = Record<string, { address?: string } | unknown>;
export type SafeTx = { to: string; value: '0'; data: string; contractMethod: null; contractInputsValues: null };

/** Role grants batch B makes per pool, and what the read-back requires afterwards (ROLE_POOL_ADMIN comes from createPool). */
export function expectedPoolRoles(safes: Safes): { role: RoleName; account: string; grantedBy: 'createPool' | 'B' }[] {
    return [
        { role: 'ROLE_POOL_ADMIN', account: safes.poolAdmin, grantedBy: 'createPool' },
        { role: 'ROLE_POOL_CLEARING_MANAGER', account: safes.poolAdmin, grantedBy: 'B' },
        { role: 'ROLE_POOL_MANAGER', account: safes.poolManager, grantedBy: 'B' },
        { role: 'ROLE_POOL_FUNDS_MANAGER', account: safes.poolManager, grantedBy: 'B' },
    ];
}

export function bookAddress(book: Book, name: string): string {
    const a = (book[name] as { address?: string } | undefined)?.address;
    if (!a) throw new Error(`${name} is not in the base-eurc address book`);
    return getAddress(a);
}

/** Every address recorded in a book (for the "never another deployment's contract" check). */
export function bookAddresses(book: Book): Set<string> {
    const out = new Set<string>();
    for (const v of Object.values(book)) {
        const a = (v as { address?: string } | undefined)?.address;
        if (typeof a === 'string' && /^0x[0-9a-fA-F]{40}$/.test(a)) out.add(getAddress(a));
    }
    return out;
}

/**
 * Refuses a batch unless every `to` is in `allowed` (the EURC contracts this batch may call) and none is a contract of
 * another deployment's book.
 */
export function assertBatchTargets(txs: SafeTx[], allowed: string[], otherBooks: Record<string, Book>): void {
    const ok = new Set(allowed.map((a) => getAddress(a)));
    for (const [i, tx] of txs.entries()) {
        const to = getAddress(tx.to);
        for (const [name, b] of Object.entries(otherBooks)) {
            if (bookAddresses(b).has(to)) throw new Error(`tx ${i}: to ${to} is a ${name} contract, not base-eurc`);
        }
        if (!ok.has(to)) throw new Error(`tx ${i}: to ${to} is not one of ${[...ok].join(', ')}`);
    }
}

function tx(to: string, data: string): SafeTx {
    return { to: getAddress(to), value: '0', data, contractMethod: null, contractInputsValues: null };
}

export function buildBatchA(plan: EurcPoolPlan, book: Book, safes: Safes): SafeTx[] {
    const lpm = bookAddress(book, 'LendingPoolManager');
    return plan.pools.map((p) =>
        tx(
            lpm,
            IFACE.encodeFunctionData('createPool', [
                {
                    poolName: p.poolName,
                    poolSymbol: p.poolSymbol,
                    targetExcessLiquidityPercentage: BigInt(p.targetExcessLiquidityPercentage),
                    minExcessLiquidityPercentage: BigInt(p.minExcessLiquidityPercentage),
                    tranches: p.tranches.map((t) => ({
                        ratio: BigInt(t.ratio),
                        interestRate: BigInt(t.interestRate),
                        minDepositAmount: BigInt(t.minDepositAmount),
                        maxDepositAmount: BigInt(t.maxDepositAmount),
                    })),
                    poolAdmin: getAddress(safes.poolAdmin),
                    drawRecipient: getAddress(p.drawRecipient),
                    desiredDrawAmount: BigInt(p.desiredDrawAmount),
                },
            ]),
        ),
    );
}

function poolAddress(p: PlanPool): string {
    if (!p.address) throw new Error(`pool ${p.poolName}: no address in the plan (fill it in after batch A)`);
    return getAddress(p.address);
}

export function buildBatchB(plan: EurcPoolPlan, book: Book, safes: Safes): SafeTx[] {
    const controller = bookAddress(book, 'KasuController');
    const out: SafeTx[] = [];
    for (const p of plan.pools) {
        const pool = poolAddress(p);
        for (const r of expectedPoolRoles(safes).filter((r) => r.grantedBy === 'B')) {
            out.push(tx(controller, IFACE.encodeFunctionData('grantLendingPoolRole', [pool, ROLE[r.role], getAddress(r.account)])));
        }
    }
    return out;
}

/**
 * Batch C. `configCounts[pool]` is the pool's lendingPoolFixedTermDepositConfigCount read just before building: the
 * n-th config added in this batch gets id count + n (FixedTermDeposit increments, then uses the new count).
 */
export function buildBatchC(plan: EurcPoolPlan, book: Book, configCounts: Record<string, bigint>): SafeTx[] {
    const lpm = bookAddress(book, 'LendingPoolManager');
    const out: SafeTx[] = [];
    for (const p of plan.pools) {
        const pool = poolAddress(p);
        let next = (configCounts[pool] ?? 0n) + 1n;
        for (const f of p.fixedTerm ?? []) {
            out.push(
                tx(
                    lpm,
                    IFACE.encodeFunctionData('addLendingPoolTrancheFixedTermDeposit', [
                        pool,
                        getAddress(f.tranche),
                        BigInt(f.epochLockDuration),
                        BigInt(f.epochInterestRate),
                        f.whitelistedOnly,
                    ]),
                ),
            );
            if (f.allowlist.length > 0) {
                out.push(
                    tx(
                        lpm,
                        IFACE.encodeFunctionData('updateFixedTermDepositAllowlist', [
                            pool,
                            next,
                            f.allowlist.map((u) => getAddress(u)),
                            f.allowlist.map(() => true),
                        ]),
                    ),
                );
            }
            next++;
        }
    }
    return out;
}

export function safeBatchFile(name: string, description: string, safe: string, txs: SafeTx[], createdAt: number) {
    return {
        version: '1.0',
        chainId: '8453',
        createdAt,
        meta: { name, description, createdFromSafeAddress: getAddress(safe) },
        transactions: txs,
    };
}

/* ========== read-back ========== */

export type PoolState = {
    roles: Record<string, boolean>; // `${role}:${account}` → hasLendingPoolRole
    configCount: bigint;
    configTranche: Record<string, string>; // configId → tranche
    allowlisted: Record<string, boolean>; // `${configId}:${user}` → allowed
};

export function roleKey(role: RoleName, account: string): string {
    return `${role}:${getAddress(account)}`;
}

/**
 * What must hold for one pool after batches A–C, against the state read from chain. `configCountBefore` is the count
 * before batch C (0 for a fresh pool): the batch must add exactly the plan's fixed-term configs, no more, no less.
 */
export function checkPoolState(p: PlanPool, safes: Safes, state: PoolState, configCountBefore: bigint): string[] {
    const miss: string[] = [];
    const pool = poolAddress(p);
    for (const r of expectedPoolRoles(safes)) {
        if (!state.roles[roleKey(r.role, r.account)]) miss.push(`${pool}: ${r.role} missing for ${getAddress(r.account)}`);
    }
    const want = BigInt((p.fixedTerm ?? []).length);
    if (state.configCount !== configCountBefore + want)
        miss.push(`${pool}: fixed-term config count ${state.configCount}, expected ${configCountBefore + want}`);
    let id = configCountBefore + 1n;
    for (const f of p.fixedTerm ?? []) {
        const t = state.configTranche[id.toString()];
        if (!t || getAddress(t) !== getAddress(f.tranche))
            miss.push(`${pool}: fixed-term config ${id} tranche ${t ?? '(none)'}, expected ${getAddress(f.tranche)}`);
        for (const u of f.allowlist) {
            if (!state.allowlisted[`${id}:${getAddress(u)}`]) miss.push(`${pool}: ${getAddress(u)} not allowlisted on config ${id}`);
        }
        id++;
    }
    return miss;
}
