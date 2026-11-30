/**
 * Pure logic of the Base price-fix batch (no network, no hardhat runtime): the standalone Safe transaction that moves
 * the Base `KsuPrice` proxy from the test price contract it was deployed with to `KsuPriceManual`, before (and outside)
 * the 2026-11 upgrade batch. Unit-tested offline by `test/scripts/priceFixBatch.test.ts`. The chain reads live in
 * `buildPriceFixBatch.ts`; see docs/batch-2026-11/S-pricefirst.md.
 *
 * The transaction, from the Kasu multisig, two calls in one MultiSend (atomic):
 *   1. ProxyAdmin(KsuPrice).upgradeAndCall(KsuPrice, KsuPriceManual, initializePrice(PINNED_KSU_PRICE))
 *   2. SystemVariables.updateKsuEpochTokenPrice()
 * Call 2 takes the current epoch's price snapshot from the new contract when nobody has taken it yet this epoch, so the
 * execution epoch's snapshot is taken from the fixed contract. It is a no-op when the snapshot is already taken: it never reverts, so nobody outside can block the fix by
 * taking the snapshot first. A wrong snapshot already taken in the epoch stays until the next epoch; the builder
 * refuses it (`snapshotChecks`) and the upgrade batch's guard refuses to run while it stands (D-1).
 *
 * No account is granted ROLE_KSU_PRICE_SETTER: after the batch only the Kasu multisig moves the price
 * (`resetKsuTokenPrice`). The builder refuses to build if any account holds the role.
 */
import { getAddress } from 'ethers';
import {
    encodeCall,
    encodeSteps,
    KSU_PRICE_MAX,
    KSU_PRICE_MIN,
    Step,
} from './upgradeBatchLib';

/** Step ids of the price fix, in order. */
export const PRICE_FIX_STEP_IDS = [
    'upgrade:KsuPrice',
    'snapshot:SystemVariables',
] as const;

/** Runtime code hash of the price contract the Base KsuPrice proxy runs before the fix (`test/shared/ManualKsuPrice.sol`). */
export const KSU_PRICE_MOCK_CODE_HASH =
    '0xfe6f0aa83751aa77aa04dd8e40f3d57edaedb94cf2c28252525b1edf65899c31';

/**
 * The price the batch writes (owner ruling: keep today's price, 2 USD with 18 decimals). A constant, not a live read:
 * the builder refuses to build unless the proxy answers exactly this, and `initializePrice` writes this constant.
 */
export const PINNED_KSU_PRICE = 2n * 10n ** 18n;

/** OZ v5 `ProxyAdmin.UPGRADE_INTERFACE_VERSION`: `upgradeAndCall` is the only upgrade path. */
export const PROXY_ADMIN_INTERFACE_VERSION = '5.0.0';

/** `bytes32(0)`: DEFAULT_ADMIN_ROLE = ROLE_KASU_ADMIN, the admin of every role without an explicit admin. */
export const DEFAULT_ADMIN_ROLE = '0x' + '00'.repeat(32);

export type PriceFixInputs = {
    network: string;
    chainId: bigint;
    block: number;
    /** The Kasu multisig: owner of the KsuPrice ProxyAdmin and holder of ROLE_KASU_ADMIN. */
    safe: string;
    controller: string;
    /** KsuPrice transparent proxy. */
    ksuPrice: string;
    /** Its ProxyAdmin (ERC-1967 admin slot). */
    proxyAdmin: string;
    /** The implementation the proxy runs now. */
    liveImplementation: string;
    /** The new `KsuPriceManual` implementation (constructor: the live controller). */
    implementation: string;
    /** The price the proxy answers at the build block; must equal PINNED_KSU_PRICE. */
    livePrice: bigint;
    /** SystemVariables proxy: its `updateKsuEpochTokenPrice()` is the second call. */
    systemVariables: string;
};

/** Signing data of the price-fix Safe transaction: a DELEGATECALL to MultiSendCallOnly (operation 1). */
export type PriceFixSigningInfo = {
    safeVersion: string;
    nonce: bigint;
    multiSendCallOnly: string;
    operation: 1;
    payloadHash: string;
    safeTxHash: string;
};

/** The epoch price snapshot of SystemVariables at the build block. */
export type EpochSnapshot = {
    currentEpoch: bigint;
    priceUpdateEpoch: bigint;
    ksuEpochTokenPrice: bigint;
    /** Start of the next epoch (unix seconds), for the operator's message. */
    nextEpochStart: bigint;
};

/**
 * The snapshot gate of the price fix (D-1). The current epoch's snapshot is either not taken yet (call 2 takes it at the
 * pinned price), or taken at the pinned price (call 2 is a no-op): both build. A snapshot already taken at another price
 * refuses the build: it stays for the rest of the epoch whatever the batch does. The operator waits for the next epoch
 * boundary and rebuilds, or acknowledges this one epoch by number (`acceptEpoch`, from PRICE_FIX_ACCEPT_SNAPSHOT_EPOCH):
 * the fix itself does not touch the epoch's loyalty levels, and the upgrade batch's guard refuses to run while that
 * snapshot stands. The acknowledgement exists so that a snapshot taken before the fix cannot postpone the fix
 * indefinitely.
 */
export function snapshotChecks(
    s: EpochSnapshot,
    acceptEpoch?: bigint,
): { errors: string[]; facts: string[]; acceptedSnapshotEpoch?: bigint } {
    const errors: string[] = [];
    const facts: string[] = [];
    let acceptedSnapshotEpoch: bigint | undefined;
    if (s.priceUpdateEpoch > s.currentEpoch)
        errors.push(
            `priceUpdateEpoch ${s.priceUpdateEpoch} is after the current epoch ${s.currentEpoch}: the epoch clock is not the expected one`,
        );
    else if (s.priceUpdateEpoch < s.currentEpoch)
        facts.push(
            `the snapshot of epoch ${s.currentEpoch} is not taken yet (last: epoch ${s.priceUpdateEpoch}): call 2 takes it ` +
                `at ${PINNED_KSU_PRICE} from the new contract, unless someone takes it first (then see the check after execution)`,
        );
    else if (s.ksuEpochTokenPrice === PINNED_KSU_PRICE)
        facts.push(
            `the snapshot of epoch ${s.currentEpoch} is taken at the pinned price ${PINNED_KSU_PRICE}: call 2 changes nothing`,
        );
    else if (acceptEpoch === s.currentEpoch) {
        acceptedSnapshotEpoch = s.currentEpoch;
        facts.push(
            `ACKNOWLEDGED: the snapshot of epoch ${s.currentEpoch} is ${s.ksuEpochTokenPrice}, not ${PINNED_KSU_PRICE}. ` +
                'It stays until the next epoch; loyalty levels of this epoch use it, and the upgrade batch cannot run ' +
                'in this epoch (its guard refuses it). From the next epoch on every snapshot comes from the new contract.',
        );
    } else
        errors.push(
            `the snapshot of epoch ${s.currentEpoch} is already taken at ${s.ksuEpochTokenPrice}, not the pinned price ` +
                `${PINNED_KSU_PRICE}; it cannot change before the next epoch. Wait for the next epoch boundary ` +
                `(${new Date(
                    Number(s.nextEpochStart) * 1000,
                ).toISOString()}) and rebuild: call 2 then takes the new ` +
                `epoch's snapshot at the pinned price. Or, to run the fix in this epoch anyway (the fix does not change ` +
                `this epoch's snapshot, and the upgrade batch cannot run until the next epoch), rebuild with ` +
                `PRICE_FIX_ACCEPT_SNAPSHOT_EPOCH=${s.currentEpoch}`,
        );
    return { errors, facts, acceptedSnapshotEpoch };
}

/**
 * The check after the price fix executed (rehearsal and owner step 5). The proxy must answer the pinned price, and the
 * execution epoch must have a snapshot. That snapshot must be the pinned price, unless the build acknowledged a
 * different snapshot of exactly this epoch (`acceptedSnapshotEpoch`, recorded in the builder's inputs.json): then it
 * passes, with the note that the upgrade batch waits for the next epoch boundary.
 */
export function postFixSnapshotCheck(s: {
    currentEpoch: bigint;
    priceUpdateEpoch: bigint;
    ksuEpochTokenPrice: bigint;
    proxyPrice: bigint;
    acceptedSnapshotEpoch?: bigint;
}): { error?: string; note: string } {
    if (s.proxyPrice !== PINNED_KSU_PRICE)
        return {
            error: `after the price fix the price contract answers ${s.proxyPrice}, expected ${PINNED_KSU_PRICE}`,
            note: '',
        };
    if (s.priceUpdateEpoch !== s.currentEpoch)
        return {
            error: `after the price fix epoch ${s.currentEpoch} has no snapshot (last: epoch ${s.priceUpdateEpoch})`,
            note: '',
        };
    if (s.ksuEpochTokenPrice === PINNED_KSU_PRICE)
        return {
            note: `epoch ${s.currentEpoch} snapshot ${s.ksuEpochTokenPrice} (the pinned price)`,
        };
    if (s.acceptedSnapshotEpoch === s.currentEpoch)
        return {
            note:
                `epoch ${s.currentEpoch} snapshot ${s.ksuEpochTokenPrice}, acknowledged at build time; the price ` +
                `contract answers ${PINNED_KSU_PRICE}. The upgrade batch must wait for the next epoch boundary`,
        };
    return {
        error:
            `after the price fix the snapshot of epoch ${s.currentEpoch} is ${s.ksuEpochTokenPrice}, expected ` +
            `${PINNED_KSU_PRICE}` +
            (s.acceptedSnapshotEpoch === undefined
                ? ''
                : ` (the build acknowledged epoch ${s.acceptedSnapshotEpoch}, not this one)`),
        note: '',
    };
}

const isAddress = (a: string | undefined) =>
    !!a && /^0x[0-9a-fA-F]{40}$/.test(a) && BigInt(a) !== 0n;

/** Structural checks; the chain-state checks are done by the builder before it calls this. */
export function validatePriceFixInputs(i: PriceFixInputs): string[] {
    const errors: string[] = [];
    if (i.network !== 'base') errors.push('the price fix is Base-only');
    if (i.chainId !== 8453n) errors.push(`chain ${i.chainId} is not Base`);
    for (const k of [
        'safe',
        'controller',
        'ksuPrice',
        'proxyAdmin',
        'liveImplementation',
        'implementation',
        'systemVariables',
    ] as const)
        if (!isAddress(i[k])) errors.push(`${k} is not an address`);
    if (
        isAddress(i.implementation) &&
        isAddress(i.liveImplementation) &&
        i.implementation.toLowerCase() === i.liveImplementation.toLowerCase()
    )
        errors.push('the new implementation is already the live one');
    const distinct = [
        i.safe,
        i.controller,
        i.ksuPrice,
        i.proxyAdmin,
        i.implementation,
        i.systemVariables,
    ].map((a) => (a ?? '').toLowerCase());
    if (new Set(distinct).size !== distinct.length)
        errors.push('two roles of the batch share one address');
    if (i.livePrice !== PINNED_KSU_PRICE)
        errors.push(
            `the proxy answers ${i.livePrice}, not the pinned price ${PINNED_KSU_PRICE}: refusing to build ` +
                '(the batch writes the pinned price; find out why the live price differs first)',
        );
    if (PINNED_KSU_PRICE < KSU_PRICE_MIN || PINNED_KSU_PRICE > KSU_PRICE_MAX)
        errors.push(
            `the pinned price is outside [${KSU_PRICE_MIN}, ${KSU_PRICE_MAX}]`,
        );
    return errors;
}

/** The two calls: upgrade the proxy and write the pinned price, then take the epoch snapshot if it is not taken. */
export function priceFixSteps(i: PriceFixInputs): Step[] {
    return [
        {
            id: 'upgrade:KsuPrice',
            to: i.proxyAdmin,
            call: 'upgradeAndCall',
            args: [
                i.ksuPrice,
                i.implementation,
                encodeCall('initializePrice', [PINNED_KSU_PRICE]),
            ],
            description: `ProxyAdmin(KsuPrice).upgradeAndCall(KsuPrice, KsuPriceManual ${i.implementation}, initializePrice(${PINNED_KSU_PRICE}))`,
        },
        {
            id: 'snapshot:SystemVariables',
            to: i.systemVariables,
            call: 'updateKsuEpochTokenPrice',
            args: [],
            description: `SystemVariables(${i.systemVariables}).updateKsuEpochTokenPrice(): takes this epoch's snapshot from the new contract if nobody has yet (no-op otherwise)`,
        },
    ];
}

/** Content rules, checked on any step list. */
export function checkPriceFixSteps(steps: Step[], i: PriceFixInputs): string[] {
    const errors: string[] = [];
    const ids = steps.map((s) => s.id);
    if (ids.join() !== PRICE_FIX_STEP_IDS.join())
        errors.push(
            `the price fix is exactly [${PRICE_FIX_STEP_IDS.join(
                ', ',
            )}], got [${ids.join(', ')}]`,
        );
    const up = steps.find((s) => s.id === 'upgrade:KsuPrice');
    if (
        up &&
        (up.to.toLowerCase() !== i.proxyAdmin.toLowerCase() ||
            String(up.args[0]).toLowerCase() !== i.ksuPrice.toLowerCase())
    )
        errors.push('the upgrade must go through the KsuPrice ProxyAdmin');
    if (
        up &&
        String(up.args[2]) !== encodeCall('initializePrice', [PINNED_KSU_PRICE])
    )
        errors.push('the upgrade must call initializePrice(PINNED_KSU_PRICE)');
    const snap = steps.find((s) => s.id === 'snapshot:SystemVariables');
    if (
        snap &&
        (snap.to.toLowerCase() !== i.systemVariables.toLowerCase() ||
            snap.call !== 'updateKsuEpochTokenPrice' ||
            snap.args.length !== 0)
    )
        errors.push(
            'the second call must be SystemVariables.updateKsuEpochTokenPrice()',
        );
    if (
        ids.indexOf('snapshot:SystemVariables') <
        ids.indexOf('upgrade:KsuPrice')
    )
        errors.push('the snapshot call must come after the upgrade');
    return errors;
}

/** Safe Transaction Builder JSON with the two calls: the Safe executes them as one MultiSend (atomic). */
export function priceFixBatchJson(
    i: PriceFixInputs,
    steps: Step[],
    createdAt: number,
) {
    return {
        version: '1.0',
        chainId: i.chainId.toString(),
        createdAt,
        meta: {
            name: 'Base: KSU price fix (KsuPrice → KsuPriceManual)',
            description:
                `Two calls in one transaction, built at block ${i.block}: upgrade the KsuPrice proxy and set the price to ` +
                `${PINNED_KSU_PRICE}, then take the epoch price snapshot if it is not taken yet. Runs before the 2026-11 ` +
                'upgrade batch.',
            createdFromSafeAddress: getAddress(i.safe),
        },
        transactions: encodeSteps(steps),
    };
}

/**
 * Accounts that hold a role according to its `RoleGranted` / `RoleRevoked` logs, replayed in order. OZ AccessControl
 * emits each only on an actual change, so the last event per account decides.
 */
export function netRoleHolders(
    events: {
        kind: 'grant' | 'revoke';
        account: string;
        block: number;
        logIndex: number;
    }[],
): string[] {
    const held = new Map<string, boolean>();
    for (const e of [...events].sort(
        (a, b) => a.block - b.block || a.logIndex - b.logIndex,
    ))
        held.set(getAddress(e.account), e.kind === 'grant');
    return [...held].filter(([, h]) => h).map(([a]) => a);
}

export function renderPriceFixSummary(
    i: PriceFixInputs,
    steps: Step[],
    signing: PriceFixSigningInfo | undefined,
    facts: string[],
): string {
    const lines: string[] = [];
    lines.push(
        'Base: KSU price fix (standalone, before the 2026-11 upgrade batch)',
    );
    lines.push(
        `Built at block ${i.block}, chain ${i.chainId}, Safe ${getAddress(
            i.safe,
        )}.`,
    );
    lines.push('');
    lines.push(
        'One Safe transaction, two calls in one MultiSend (all or nothing):',
    );
    lines.push('');
    steps.forEach((s, n) =>
        lines.push(`${String(n + 1).padStart(3)}. ${s.description}`),
    );
    if (signing) {
        lines.push('');
        lines.push(
            `  Compare on the signing device (Safe ${signing.safeVersion}, nonce ${signing.nonce}):`,
        );
        lines.push(`    safeTxHash         ${signing.safeTxHash}`);
        lines.push(`    MultiSend payload  keccak256 ${signing.payloadHash}`);
        lines.push(
            `    to                 ${signing.multiSendCallOnly} (MultiSendCallOnly, DELEGATECALL, operation 1, safeTxGas 0)`,
        );
        lines.push(
            '    A different hash means a different transaction, nonce or MultiSend contract: do not sign.',
        );
    }
    lines.push('');
    lines.push(`KsuPrice proxy:        ${i.ksuPrice}`);
    lines.push(`ProxyAdmin:            ${i.proxyAdmin} (owned by the Safe)`);
    lines.push(`Implementation now:    ${i.liveImplementation}`);
    lines.push(`New implementation:    ${i.implementation} (KsuPriceManual)`);
    lines.push(`SystemVariables:       ${i.systemVariables}`);
    lines.push(
        `Price written:         ${PINNED_KSU_PRICE} (18 decimals, pinned; the proxy answered the same at the build block)`,
    );
    lines.push('');
    lines.push('After execution:');
    lines.push(
        '  - nobody holds ROLE_KSU_PRICE_SETTER: only the Kasu multisig changes the price, with resetKsuTokenPrice, ' +
            'to any value in [1e12, 1e24];',
    );
    lines.push(
        '  - initializePrice can never run again; the 2026-11 upgrade batch checks this state and does not touch it;',
    );
    lines.push(
        '  - every epoch snapshot from now on comes from the new contract.',
    );
    lines.push('');
    lines.push('Check right after execution (the epoch price snapshot):');
    lines.push(
        `  - read SystemVariables ${i.systemVariables}: ksuEpochTokenPrice(), priceUpdateEpoch() and currentEpochNumber();`,
    );
    lines.push(
        `  - expected: priceUpdateEpoch() = currentEpochNumber() and ksuEpochTokenPrice() = ${PINNED_KSU_PRICE}.`,
    );
    lines.push(
        "    Otherwise someone took this epoch's snapshot at another price before the transaction: it stays until the " +
            'next epoch (Thursday 06:00 UTC), and the upgrade batch must wait for that boundary (its builder and its guard ' +
            'refuse it before then).',
    );
    if (facts.length) {
        lines.push('');
        lines.push('Facts read at the build block:');
        for (const f of facts) lines.push(`  - ${f}`);
    }
    lines.push('');
    lines.push(
        'Before signing: run the rehearsal on a fork of the current block (scripts/rollout/rehearsePriceFix.ts).',
    );
    return lines.join('\n') + '\n';
}
