/**
 * Pool set-up batches of the extra Lite stacks on Base (base-eurc, base-usdt; scripts/_config/assetStacks.ts) and their
 * read-back, pure functions. Runbooks: ops/plans/eurc-chain-runbook.md §3, ops/plans/usdt-chain-runbook.md.
 *
 *   A  pool admin Safe   → LendingPoolManager.createPool(config)                     (one per pool)
 *   B  pool admin Safe   → KasuController.grantLendingPoolRole(pool, role, account)  (three per pool)
 *   C  pool manager Safe → LendingPoolManager.addLendingPoolTrancheFixedTermDeposit + updateFixedTermDepositAllowlist
 *
 * Every `to` is checked against the stack's own address book and refused when it is any other deployment's contract
 * (XDC AUDD's role grants once went to another chain's controller as silent no-ops). `checkStackIdentity` proves the
 * book itself is the stack's, also when the sibling stack has no book to compare with. The plan file is JSON
 * (`PoolPlan`); pool and tranche addresses are filled in after batch A executes.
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
export type PoolPlan = { pools: PlanPool[] };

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
    if (!a) throw new Error(`${name} is not in the ${book.network ?? 'selected'} address book`);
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
 * Refuses a batch unless every `to` is in `allowed` (the stack's contracts this batch may call) and none is a contract of
 * another deployment's book.
 */
export function assertBatchTargets(txs: SafeTx[], allowed: string[], otherBooks: Record<string, Book>): void {
    const ok = new Set(allowed.map((a) => getAddress(a)));
    for (const [i, tx] of txs.entries()) {
        const to = getAddress(tx.to);
        for (const [name, b] of Object.entries(otherBooks)) {
            if (bookAddresses(b).has(to)) throw new Error(`tx ${i}: to ${to} is a ${name} contract, not the selected stack's`);
        }
        if (!ok.has(to)) throw new Error(`tx ${i}: to ${to} is not one of ${[...ok].join(', ')}`);
    }
}

/** On-chain facts about the book's LendingPoolManager. */
export type StackFacts = {
    /** The stack's token (chains.ts). */
    asset: string;
    /** `LendingPoolManager.kasuController()`. */
    managerController: string;
    /** Runtime code of the LendingPoolManager implementation; the asset is an immutable in it. */
    managerCode: string;
};

/**
 * Is this book the stack it claims to be? The asset is compiled into the LendingPoolManager and the manager names its
 * controller, so a book holding another stack's contracts fails whatever other books exist.
 */
export function checkStackIdentity(network: string, book: Book, facts: StackFacts): string[] {
    const problems: string[] = [];
    const asset = getAddress(facts.asset);
    if (book.network !== network) problems.push(`the book says network ${book.network}, expected ${network}`);
    if (bookAddress(book, 'USDC') !== asset) problems.push(`the book's asset is ${bookAddress(book, 'USDC')}, chains.ts says ${asset}`);
    const controller = bookAddress(book, 'KasuController');
    if (getAddress(facts.managerController) !== controller)
        problems.push(`the LendingPoolManager's controller is ${facts.managerController}, the book says ${controller}`);
    // immutables sit in the code as 32-byte words
    if (!facts.managerCode.toLowerCase().includes('0'.repeat(24) + asset.slice(2).toLowerCase()))
        problems.push(`the LendingPoolManager does not lend ${asset}`);
    return problems;
}

function tx(to: string, data: string): SafeTx {
    return { to: getAddress(to), value: '0', data, contractMethod: null, contractInputsValues: null };
}

export function buildBatchA(plan: PoolPlan, book: Book, safes: Safes): SafeTx[] {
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

export function buildBatchB(plan: PoolPlan, book: Book, safes: Safes): SafeTx[] {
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
export function buildBatchC(plan: PoolPlan, book: Book, configCounts: Record<string, bigint>): SafeTx[] {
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

/** FixedTermDepositStatus in IFixedTermDeposit.sol. */
const FIXED_TERM_STATUS = ['DISABLED', 'WHITELISTED_ONLY', 'EVERYONE'];
export type FixedTermState = { tranche: string; epochInterestRate: bigint; epochLockDuration: bigint; status: bigint };

/** The parts of LendingPool.poolConfiguration(), name() and symbol() that batch A sets. */
export type PoolConfigState = {
    poolName: string;
    poolSymbol: string;
    drawRecipient: string;
    desiredDrawAmount: bigint;
    targetExcessLiquidityPercentage: bigint;
    minExcessLiquidityPercentage: bigint;
    tranches: { ratio: bigint; interestRate: bigint; minDepositAmount: bigint; maxDepositAmount: bigint }[];
};

export type PoolState = {
    pool: PoolConfigState;
    roles: Record<string, boolean>; // `${role}:${account}` → hasLendingPoolRole
    configCount: bigint;
    config: Record<string, FixedTermState>; // configId → terms
    allowlisted: Record<string, boolean>; // `${configId}:${user}` → allowed
};

export function roleKey(role: RoleName, account: string): string {
    return `${role}:${getAddress(account)}`;
}

/**
 * What must hold for one pool after batches A–C, against the state read from chain (role holders nobody planned are
 * checkRoleHolders in roleHolders.ts). `configCountBefore` is the count
 * before batch C (0 for a fresh pool): the batch must add exactly the plan's fixed-term configs, no more, no less.
 */
export function checkPoolState(p: PlanPool, safes: Safes, state: PoolState, configCountBefore: bigint): string[] {
    const miss: string[] = [];
    const pool = poolAddress(p);
    for (const r of expectedPoolRoles(safes)) {
        if (!state.roles[roleKey(r.role, r.account)]) miss.push(`${pool}: ${r.role} missing for ${getAddress(r.account)}`);
    }
    const same = (what: string, got: unknown, wanted: unknown) => {
        if (String(got) !== String(wanted)) miss.push(`${pool}: ${what} ${got}, the plan says ${wanted}`);
    };
    same('name', state.pool.poolName, p.poolName);
    same('symbol', state.pool.poolSymbol, p.poolSymbol);
    same('draw recipient', getAddress(state.pool.drawRecipient), getAddress(p.drawRecipient));
    same('desired draw amount', state.pool.desiredDrawAmount, BigInt(p.desiredDrawAmount));
    same('target excess liquidity', state.pool.targetExcessLiquidityPercentage, BigInt(p.targetExcessLiquidityPercentage));
    same('minimum excess liquidity', state.pool.minExcessLiquidityPercentage, BigInt(p.minExcessLiquidityPercentage));
    same('tranche count', state.pool.tranches.length, p.tranches.length);
    for (const [i, t] of p.tranches.entries())
        for (const k of ['ratio', 'interestRate', 'minDepositAmount', 'maxDepositAmount'] as const)
            same(`tranche ${i} ${k}`, state.pool.tranches[i]?.[k], BigInt(t[k]));
    const want = BigInt((p.fixedTerm ?? []).length);
    if (state.configCount !== configCountBefore + want)
        miss.push(`${pool}: fixed-term config count ${state.configCount}, expected ${configCountBefore + want}`);
    let id = configCountBefore + 1n;
    for (const f of p.fixedTerm ?? []) {
        const c = state.config[id.toString()];
        same(`fixed-term config ${id} tranche`, c && getAddress(c.tranche), getAddress(f.tranche));
        same(`fixed-term config ${id} epoch interest rate`, c?.epochInterestRate, BigInt(f.epochInterestRate));
        same(`fixed-term config ${id} lock (epochs)`, c?.epochLockDuration, BigInt(f.epochLockDuration));
        same(`fixed-term config ${id} status`, c && FIXED_TERM_STATUS[Number(c.status)], f.whitelistedOnly ? 'WHITELISTED_ONLY' : 'EVERYONE');
        for (const u of f.allowlist) {
            if (!state.allowlisted[`${id}:${getAddress(u)}`]) miss.push(`${pool}: ${getAddress(u)} not allowlisted on config ${id}`);
        }
        id++;
    }
    return miss;
}
