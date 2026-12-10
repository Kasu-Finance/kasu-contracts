/**
 * Pure helpers for `buildActiveTrancheRepairBatch.ts` (no network, no hardhat runtime), unit-tested by
 * `repairBatchLib.test.ts`:
 *
 *   npx ts-node --transpile-only scripts/recovery/k1/repairBatchLib.test.ts
 */

export type Pair = { lendingPool: string; tranche: string; user: string };
export type SnapshotPool = { lendingPool: string; tranches: string[] };
/**
 * Generated at run time by `buildActiveTrancheRepairBatch.ts` into the gitignored `scripts/recovery/k1/out/`;
 * never committed. `pairs` are the holders (active shares); `listedWithoutShares` are users the tranche users array
 * lists with no shares, which the migration removes.
 */
export type Snapshot = {
    network: string;
    snapshotBlock: number;
    pools: SnapshotPool[];
    pairs: Pair[];
    listedWithoutShares: Pair[];
};

/** `migrateActiveTranches` argument: `ActiveTrancheMigrationPool[]`. */
export type MigrationPool = {
    lendingPool: string;
    tranches: { tranche: string; holders: string[] }[];
};

/** `immutableReferences` of a compiled contract: AST id -> byte ranges in the runtime code. */
export type ImmutableReferences = Record<
    string,
    { start: number; length: number }[]
>;

const lower = (a: string) => a.toLowerCase();

function addressToBigInt(a: string): bigint {
    if (!/^0x[0-9a-fA-F]{40}$/.test(a)) throw new Error(`not an address: ${a}`);
    return BigInt(a);
}

/** Addresses that appear more than once (case-insensitive). */
export function findDuplicates(addresses: string[]): string[] {
    const seen = new Set<string>();
    const dup = new Set<string>();
    for (const a of addresses.map(lower)) {
        if (seen.has(a)) dup.add(a);
        seen.add(a);
    }
    return [...dup];
}

/** Sorts addresses strictly ascending by numeric value, the order `migrateActiveTranches` requires. */
export function sortAddresses(addresses: string[]): string[] {
    const dup = findDuplicates(addresses);
    if (dup.length) throw new Error(`duplicate addresses: ${dup.join(', ')}`);
    return [...addresses].sort((a, b) => {
        const x = addressToBigInt(a);
        const y = addressToBigInt(b);
        return x < y ? -1 : x > y ? 1 : 0;
    });
}

/**
 * Builds the `migrateActiveTranches` argument from the snapshot: every pool and every tranche in snapshot order
 * (which must be the on-chain order of `lendingPoolTranches()`), and per tranche its holders plus its listed users
 * without shares, sorted ascending. Fails on an entry whose tranche or pool is not in the snapshot pool list, and on
 * a user given twice for one tranche.
 */
export function buildMigrationArg(snapshot: Snapshot): MigrationPool[] {
    const trancheToPool = new Map<string, string>();
    for (const pool of snapshot.pools) {
        for (const t of pool.tranches) {
            if (trancheToPool.has(lower(t)))
                throw new Error(`tranche ${t} listed twice`);
            trancheToPool.set(lower(t), lower(pool.lendingPool));
        }
    }
    const byTranche = new Map<string, string[]>();
    for (const p of [...snapshot.pairs, ...snapshot.listedWithoutShares]) {
        const pool = trancheToPool.get(lower(p.tranche));
        if (pool === undefined)
            throw new Error(
                `pair tranche ${p.tranche} is not in the pool list`,
            );
        if (pool !== lower(p.lendingPool))
            throw new Error(
                `pair ${p.user}: tranche ${p.tranche} is not in ${p.lendingPool}`,
            );
        const list = byTranche.get(lower(p.tranche)) ?? [];
        list.push(p.user);
        byTranche.set(lower(p.tranche), list);
    }
    return snapshot.pools.map((pool) => ({
        lendingPool: pool.lendingPool,
        tranches: pool.tranches.map((tranche) => ({
            tranche,
            holders: sortAddresses(byTranche.get(lower(tranche)) ?? []),
        })),
    }));
}

/**
 * Splits one tranche's candidates (every `Deposit` owner plus every users-array entry, with their current active
 * shares) into holders and listed users without shares. A candidate with no shares that is not listed is dropped.
 * Completeness of the holders is not assumed here: `checkTranche` proves it against the total supply.
 */
export function classifyTranche(input: {
    candidates: { user: string; shares: bigint }[];
    trancheUsersArray: string[];
}): { holders: string[]; listedWithoutShares: string[] } {
    const listed = new Set(input.trancheUsersArray.map(lower));
    const seen = new Set<string>();
    const holders: string[] = [];
    const listedWithoutShares: string[] = [];
    for (const c of input.candidates) {
        if (seen.has(lower(c.user))) continue;
        seen.add(lower(c.user));
        if (c.shares > 0n) holders.push(c.user);
        else if (listed.has(lower(c.user))) listedWithoutShares.push(c.user);
    }
    return {
        holders: sortAddresses(holders),
        listedWithoutShares: sortAddresses(listedWithoutShares),
    };
}

/**
 * The execution-time conditions of `migrateActiveTranches`, checked against current chain state before writing the
 * batch: every holder holds shares, holders' shares add up to the total supply, every listed user without shares
 * is in the tranche users array (read from storage on the live, pre-upgrade tranche) and holds nothing, and the
 * array has no duplicate and no entry outside the input. Holders missing from the array are fine: the migration
 * re-lists them; listed users without shares are fine: the migration removes them.
 */
export function checkTranche(input: {
    tranche: string;
    totalSupply: bigint;
    holders: { user: string; shares: bigint }[];
    listedWithoutShares: { user: string; shares: bigint }[];
    trancheUsersArray: string[];
    isPendingLossMint: boolean;
}): string[] {
    const errors: string[] = [];
    const t = input.tranche;
    if (input.isPendingLossMint)
        errors.push(`${t}: loss mint pending (run batchMintLossTokens first)`);
    let sum = 0n;
    for (const h of input.holders) {
        if (h.shares === 0n)
            errors.push(
                `${t}: holder ${h.user} holds nothing (re-generate the snapshot)`,
            );
        sum += h.shares;
    }
    const listed = new Set(input.trancheUsersArray.map(lower));
    for (const s of input.listedWithoutShares) {
        if (s.shares !== 0n)
            errors.push(
                `${t}: ${s.user} given as listed without shares holds ${s.shares} (re-generate the snapshot)`,
            );
        if (!listed.has(lower(s.user)))
            errors.push(
                `${t}: ${s.user} given as listed without shares is not listed (re-generate the snapshot)`,
            );
    }
    const dupEntries = findDuplicates([
        ...input.holders.map((h) => h.user),
        ...input.listedWithoutShares.map((s) => s.user),
    ]);
    if (dupEntries.length)
        errors.push(`${t}: duplicate entries ${dupEntries.join(', ')}`);
    if (sum !== input.totalSupply) {
        errors.push(
            `${t}: holders' shares ${sum} != totalSupply ${input.totalSupply} (re-generate the snapshot)`,
        );
    }
    const dupArray = findDuplicates(input.trancheUsersArray);
    if (dupArray.length)
        errors.push(
            `${t}: tranche users array has duplicates ${dupArray.join(', ')}`,
        );
    const entrySet = new Set(
        [...input.holders, ...input.listedWithoutShares].map((e) =>
            lower(e.user),
        ),
    );
    const extra = input.trancheUsersArray.filter(
        (u) => !entrySet.has(lower(u)),
    );
    if (extra.length)
        errors.push(
            `${t}: tranche users array lists users missing from the input ${extra.join(
                ', ',
            )}`,
        );
    return errors;
}

/** The UserManager contract each chain must run: Lite on the XDC deployments and Base EURC, the full one on Base. */
export function expectedUserManagerContract(
    network: string,
): 'UserManager' | 'UserManagerLite' {
    if (network === 'base') return 'UserManager';
    if (network === 'xdc' || network === 'xdc-usdc' || network === 'base-eurc') return 'UserManagerLite';
    throw new Error(`no K-1 repair defined for network ${network}`);
}

function hexBody(code: string): string {
    const body = code.startsWith('0x') ? code.slice(2) : code;
    if (!/^[0-9a-fA-F]*$/.test(body) || body.length % 2)
        throw new Error('not hex bytecode');
    return body.toLowerCase();
}

/** Strips the trailing CBOR metadata (its length is the last two bytes). */
export function stripMetadata(code: string): string {
    const body = hexBody(code);
    if (body.length < 4) return body;
    const cborLength = parseInt(body.slice(-4), 16);
    const total = (cborLength + 2) * 2;
    return total <= body.length ? body.slice(0, body.length - total) : body;
}

/** Zeroes every immutable slot, so on-chain code can be compared with the compiled `deployedBytecode`. */
export function maskImmutables(
    code: string,
    refs: ImmutableReferences,
): string {
    const chars = hexBody(code).split('');
    for (const ranges of Object.values(refs)) {
        for (const { start, length } of ranges) {
            for (let i = start * 2; i < (start + length) * 2; ++i)
                chars[i] = '0';
        }
    }
    return chars.join('');
}

/** True when `code` is `artifactDeployedBytecode` with immutables filled in (metadata hash ignored). */
export function matchesArtifact(
    code: string,
    artifactDeployedBytecode: string,
    refs: ImmutableReferences,
): boolean {
    return (
        stripMetadata(maskImmutables(code, refs)) ===
        stripMetadata(maskImmutables(artifactDeployedBytecode, refs))
    );
}

/** Reads each immutable's value from runtime code; all references of one immutable must agree. */
export function extractImmutables(
    code: string,
    refs: ImmutableReferences,
): Record<string, string> {
    const body = hexBody(code);
    const out: Record<string, string> = {};
    for (const [id, ranges] of Object.entries(refs)) {
        const values = new Set(
            ranges.map(({ start, length }) =>
                body.slice(start * 2, (start + length) * 2),
            ),
        );
        if (values.size !== 1)
            throw new Error(
                `immutable ${id} has inconsistent values in the code`,
            );
        out[id] = '0x' + [...values][0];
    }
    return out;
}

/** The 32-byte word of an address-typed immutable, as an address. */
export function wordToAddress(word: string): string {
    const body = hexBody(word).padStart(64, '0');
    if (!/^0{24}/.test(body))
        throw new Error(`immutable word ${word} is not an address`);
    return '0x' + body.slice(24);
}

/** Whether `code` contains `address` as a left-padded 32-byte word (how immutables are embedded). */
export function codeEmbedsAddress(code: string, address: string): boolean {
    return hexBody(code).includes('0'.repeat(24) + lower(address).slice(2));
}

/** Maps the immutable variables declared in a solc output's ASTs: AST id -> variable name. */
export function immutableNamesFromAst(
    sources: Record<string, { ast: unknown }>,
): Record<string, string> {
    const names: Record<string, string> = {};
    const walk = (node: unknown): void => {
        if (!node || typeof node !== 'object') return;
        if (Array.isArray(node)) {
            node.forEach(walk);
            return;
        }
        const n = node as Record<string, unknown>;
        if (
            n.nodeType === 'VariableDeclaration' &&
            n.mutability === 'immutable'
        ) {
            names[String(n.id)] = String(n.name);
        }
        for (const v of Object.values(n)) walk(v);
    };
    for (const s of Object.values(sources)) walk(s.ast);
    return names;
}

/**
 * Checks a new implementation's constructor-fixed addresses: every immutable the bytecode uses must be named in
 * `expected` and equal to it, and the live implementation must embed the same address (so the new one wires to the
 * same contracts as the deployed one).
 */
export function checkImmutables(input: {
    label: string;
    newCode: string;
    liveCode: string;
    refs: ImmutableReferences;
    idToName: Record<string, string>;
    expected: Record<string, string>;
    /** Immutables compared as exact 32-byte words (non-address values, e.g. an amount or an inline constant). */
    expectedWords?: Record<string, string>;
    /** Immutables the live implementation is not expected to embed (new in this implementation, or changed on purpose). */
    notInLive?: string[];
}): string[] {
    const errors: string[] = [];
    const values = extractImmutables(input.newCode, input.refs);
    for (const [id, word] of Object.entries(values)) {
        const name = input.idToName[id];
        if (!name) {
            errors.push(
                `${input.label}: immutable ${id} has no name in the build info`,
            );
            continue;
        }
        const wantWord = input.expectedWords?.[name];
        if (wantWord !== undefined) {
            const got = hexBody(word).padStart(64, '0');
            const want = hexBody(wantWord).padStart(64, '0');
            if (got !== want)
                errors.push(
                    `${input.label}: ${name} is 0x${got}, expected 0x${want}`,
                );
            continue;
        }
        const want = input.expected[name];
        if (!want) {
            errors.push(
                `${input.label}: no expected value for immutable ${name}`,
            );
            continue;
        }
        let got: string;
        try {
            got = wordToAddress(word);
        } catch (e) {
            errors.push(`${input.label}: ${name}: ${(e as Error).message}`);
            continue;
        }
        if (lower(got) !== lower(want))
            errors.push(`${input.label}: ${name} is ${got}, expected ${want}`);
        if (
            !(input.notInLive ?? []).includes(name) &&
            !codeEmbedsAddress(input.liveCode, want)
        ) {
            errors.push(
                `${input.label}: the live implementation does not embed ${name} = ${want}`,
            );
        }
    }
    return errors;
}

/** Fee recipients the retired counter left enabled although they hold nothing in any tranche. */
export function staleFeeRecipients(
    enabledUsers: string[],
    holders: string[],
): string[] {
    const holding = new Set(holders.map(lower));
    return [...new Set(enabledUsers.map(lower))]
        .filter((u) => !holding.has(u))
        .sort();
}

/**
 * Replays `FeesEnabledForUser` / `FeesDisabledForUser` logs (in chain order) into the set of currently enabled users.
 */
export function enabledFromFeeLogs(
    logs: { user: string; enabled: boolean }[],
): string[] {
    const state = new Map<string, boolean>();
    for (const l of logs) state.set(lower(l.user), l.enabled);
    return [...state.entries()].filter(([, e]) => e).map(([u]) => u);
}
