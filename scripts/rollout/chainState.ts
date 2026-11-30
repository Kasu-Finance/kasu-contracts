/**
 * Live reads of the 2026-11 upgrade batch (hardhat runtime). Every read comes from the network hardhat was started
 * with; the RPC URL is taken by `hardhat.config.ts` from the environment and never printed here. Nothing here reads a
 * `.env*` file.
 */
import fs from 'fs';
import path from 'path';
import hre from 'hardhat';
import { getChainConfig } from '../_config/chains';
import { getDeploymentFilePath } from '../_utils/deploymentFileFactory';
import {
    ADMIN_SLOT,
    compiled,
    fail,
    getLogsChunked,
    IMPLEMENTATION_SLOT,
    INITIALIZABLE_SLOT,
    slotAddress,
} from '../recovery/k1/chainReads';
import {
    checkImmutables,
    matchesArtifact,
} from '../recovery/k1/repairBatchLib';
import {
    CONTRACTS,
    KSU_PRICE_MAX,
    KSU_PRICE_MIN,
    PRE_UPGRADED,
    ROLE_KSU_PRICE_SETTER,
    DEPLOYED_CONTRACTS,
    DeploymentAddresses,
    chooseMultiSendCallOnly,
    MULTISEND_CALL_ONLY,
    UNCHANGED_DEPLOYED,
    expectedImmutables,
    ImplementationContext,
    implementationContract,
    ImplementationKey,
    openOldTokenLocks,
    OldTokenLock,
    requiredImplementations,
    upgradeTargets,
    UpgradeKey,
    Variant,
} from './upgradeBatchLib';
import { netRoleHolders } from './priceFixLib';

/** Output folder (gitignored). The rehearsal points it at `out/rehearsal-<network>` so a fork run never mixes with real files. */
export const OUT_DIR = process.env.ROLLOUT_OUT_DIR
    ? path.resolve(process.env.ROLLOUT_OUT_DIR)
    : path.join(__dirname, 'out');

export type Book = Record<
    string,
    { address?: string; proxyType?: string } | any
>;

export function loadBook(network: string): Book {
    const { filePath } = getDeploymentFilePath(network);
    if (!fs.existsSync(filePath)) fail(`no deployment file ${filePath}`);
    return JSON.parse(fs.readFileSync(filePath, 'utf8'));
}

export function bookAddress(book: Book, key: string): string {
    return book[key]?.address ?? fail(`${key} missing from the address book`);
}

export function deploymentAddresses(
    book: Book,
    variant: Variant,
): DeploymentAddresses {
    const a = (k: string) => bookAddress(book, k);
    const out: DeploymentAddresses = {
        controller: a('KasuController'),
        lendingPoolManager: a('LendingPoolManager'),
        clearingCoordinator: a('ClearingCoordinator'),
        systemVariables: a('SystemVariables'),
        fixedTermDeposit: a('FixedTermDeposit'),
        externalTVL: a('KasuPoolExternalTVL'),
        userManager: a('UserManager'),
        userLoyaltyRewards: a('UserLoyaltyRewards'),
        lendingPoolBeacon: a('LendingPool'),
        pendingPoolBeacon: a('PendingPool'),
        trancheBeacon: a('LendingPoolTranche'),
        underlyingAsset: a('USDC'),
        ksuLocking: a('KSULocking'),
        ksuLockBonus: a('KSULockBonus'),
    };
    if (variant === 'full') {
        out.ksuPrice = a('KsuPrice');
        out.feeManager = a('FeeManager');
    }
    return out;
}

export function implementationContext(
    network: string,
    book: Book,
    extra: Pick<ImplementationContext, 'kasu' | 'shareReturn'> = {},
): ImplementationContext {
    const chain = getChainConfig(network);
    return {
        book,
        usdc: book.USDC?.address ?? chain.usdcAddress,
        wrappedNative: chain.wrappedNativeAddress,
        ...extra,
    };
}

export function implementationsFile(network: string): string {
    return path.join(OUT_DIR, `${network}-implementations.json`);
}

/** The price-fix batch's implementation file (Base, `ROLLOUT_PRICE_FIX=1 deployImplementations.ts`). */
export function priceFixImplementationsFile(): string {
    return path.join(OUT_DIR, 'base-price-fix-implementations.json');
}

export type ImplementationsFile = {
    network: string;
    chainId: string;
    implementations: Partial<Record<ImplementationKey, string>>;
    shareReturn?: { lender: string; tranche: string; amount: string };
    kasu?: string;
};

export function loadImplementations(
    network: string,
    variant: Variant,
): ImplementationsFile {
    const file = implementationsFile(network);
    if (!fs.existsSync(file))
        fail(`no ${file}: run scripts/rollout/deployImplementations.ts first`);
    const parsed = JSON.parse(
        fs.readFileSync(file, 'utf8'),
    ) as ImplementationsFile;
    if (parsed.network !== network) fail(`${file} is for ${parsed.network}`);
    for (const k of requiredImplementations(variant))
        if (!parsed.implementations[k]) fail(`${file} has no ${k}`);
    return parsed;
}

/** ProxyAdmin of a transparent proxy (from the ERC-1967 admin slot). */
export async function proxyAdminOf(proxy: string): Promise<string> {
    return slotAddress(await hre.ethers.provider.getStorage(proxy, ADMIN_SLOT));
}

export async function liveImplementation(
    target: string,
    kind: 'proxy' | 'beacon',
): Promise<string> {
    if (kind === 'proxy')
        return slotAddress(
            await hre.ethers.provider.getStorage(target, IMPLEMENTATION_SLOT),
        );
    return new hre.ethers.Contract(
        target,
        ['function implementation() view returns (address)'],
        hre.ethers.provider,
    ).implementation();
}

export async function initializerVersion(proxy: string): Promise<number> {
    const word = BigInt(
        await hre.ethers.provider.getStorage(proxy, INITIALIZABLE_SLOT),
    );
    return Number(word & 0xffffffffffffffffn);
}

export async function ownerOf(target: string): Promise<string> {
    return new hre.ethers.Contract(
        target,
        ['function owner() view returns (address)'],
        hre.ethers.provider,
    ).owner();
}

/**
 * Checks one new implementation: code present, not already live, the right contract and variant as compiled here,
 * and every immutable equal to what the address book (and the live implementation) says.
 */
export async function checkImplementation(input: {
    variant: Variant;
    key: ImplementationKey;
    impl: string;
    live?: string;
    ctx: ImplementationContext;
}): Promise<string[]> {
    const provider = hre.ethers.provider;
    const fqn = implementationContract(input.variant, input.key);
    const errors: string[] = [];
    const newCode = await provider.getCode(input.impl);
    if (newCode === '0x') return [`${input.key}: no code at ${input.impl}`];
    if (input.live && input.live.toLowerCase() === input.impl.toLowerCase())
        return [
            `${input.key}: ${input.impl} is already the live implementation`,
        ];
    const c = await compiled(fqn);
    if (!matchesArtifact(newCode, c.deployedBytecode, c.refs))
        errors.push(
            `${input.key}: ${input.impl} is not ${fqn} as compiled here (wrong contract, variant or build)`,
        );
    const names = [
        ...new Set(
            Object.keys(c.refs)
                .map((id) => c.idToName[id])
                .filter(Boolean),
        ),
    ];
    const exp = expectedImmutables(input.variant, input.key, names, input.ctx);
    errors.push(...exp.errors);
    const liveCode = input.live ? await provider.getCode(input.live) : '0x';
    errors.push(
        ...checkImmutables({
            label: fqn,
            newCode,
            liveCode,
            refs: c.refs,
            idToName: c.idToName,
            expected: exp.expected,
            expectedWords: exp.expectedWords,
            notInLive: input.live ? exp.notInLive : names,
        }),
    );
    return errors;
}

/** Contracts the batch does not upgrade but the new code calls: their live code must be the source compiled here. */
/**
 * Deployed contracts the batch does not upgrade: their compiled code is the same at 18bc1c4 and now (pinned by
 * `test/bytecode-baseline/18bc1c4.json` and its unit test). The builder checks that the live code is this source.
 */
export function unchangedContracts(
    variant: Variant,
): { key: string; fqn: string }[] {
    return UNCHANGED_DEPLOYED[variant].map((key) => ({
        key,
        fqn: DEPLOYED_CONTRACTS[key][variant]!,
    }));
}

export async function checkUnchanged(
    variant: Variant,
    book: Book,
    acknowledged: string[],
): Promise<string[]> {
    const errors: string[] = [];
    for (const u of unchangedContracts(variant)) {
        const proxy = bookAddress(book, u.key);
        const live = await liveImplementation(proxy, 'proxy');
        const c = await compiled(u.fqn);
        const ok = matchesArtifact(
            await hre.ethers.provider.getCode(live),
            c.deployedBytecode,
            c.refs,
        );
        if (ok) continue;
        if (acknowledged.includes(u.key))
            console.log(
                `acknowledged: live ${u.key} differs from ${u.fqn} as compiled here`,
            );
        else
            errors.push(
                `live ${u.key} is not ${u.fqn} as compiled here (acknowledge with ACK_UNCHANGED_MISMATCH=${u.key})`,
            );
    }
    return errors;
}

/** Every proxy admin and beacon the batch calls is owned by the Safe. */
export async function upgradeAdmins(
    variant: Variant,
    book: Book,
    safe: string,
): Promise<{
    proxyAdmins: Partial<Record<UpgradeKey, string>>;
    errors: string[];
}> {
    const proxyAdmins: Partial<Record<UpgradeKey, string>> = {};
    const errors: string[] = [];
    for (const t of upgradeTargets(variant)) {
        const target = bookAddress(book, t.key);
        const owned = t.kind === 'proxy' ? await proxyAdminOf(target) : target;
        if (t.kind === 'proxy') proxyAdmins[t.key] = owned;
        const owner = await ownerOf(owned);
        if (owner.toLowerCase() !== safe.toLowerCase())
            errors.push(
                `${t.key}: ${
                    t.kind === 'proxy' ? 'ProxyAdmin' : 'beacon'
                } ${owned} is owned by ${owner}, not the Safe`,
            );
    }
    return { proxyAdmins, errors };
}

/** Locks on the KSULocking contract with a remaining amount, from the `UserLocked` events and `userLock`. */
export async function scanOldTokenLocks(
    ksuLocking: string,
    fromBlock: number,
    toBlock: number,
): Promise<OldTokenLock[]> {
    const abi = [
        'event UserLocked(address indexed user, uint256 indexed lockId, uint256 indexed lockPeriod, uint256 ksuAmount, uint256 ksuBonusAmount, uint256 rKSUMinted)',
        'function userLock(address user, uint256 userLockId) view returns ((uint256 amount,uint256 rKSUAmount,uint256 rKSUMultiplier,uint256 startTime,uint256 lockPeriod))',
    ];
    const iface = new hre.ethers.Interface(abi);
    const locking = new hre.ethers.Contract(
        ksuLocking,
        abi,
        hre.ethers.provider,
    );
    const logs = await getLogsChunked(
        {
            address: ksuLocking,
            topics: [iface.getEvent('UserLocked')!.topicHash],
        },
        fromBlock,
        toBlock,
    );
    const locks = [];
    for (const l of logs) {
        const user = slotAddress(l.topics[1]);
        const lockId = BigInt(l.topics[2]);
        const lock = await locking.userLock(user, lockId, {
            blockTag: toBlock,
        });
        locks.push({ user, lockId, amount: BigInt(lock.amount) });
    }
    return openOldTokenLocks(locks);
}

/** Σ live lock shares of each tranche and the custody balance, read through the FixedTermDeposit views. */
export async function fixedTermCustody(
    fixedTermDeposit: string,
    pools: { lendingPool: string; tranches: string[] }[],
): Promise<{
    perTranche: Map<string, { balance: bigint; locked: bigint }>;
    locks: {
        lendingPool: string;
        tranche: string;
        id: bigint;
        user: string;
        shares: bigint;
        epochLockNumber: bigint;
    }[];
}> {
    const ftd = new hre.ethers.Contract(
        fixedTermDeposit,
        [
            'function lendingPoolFixedTermDepositIds(address) view returns (uint256[])',
            'function lendingPoolFixedTermDeposit(address,uint256) view returns ((address user,uint16 fixedTermDepositConfigId,uint32 epochLockNumber,uint32 epochUnlockNumber,bool withdrawRequested,uint256 trancheShares))',
            'function configIdTranche(address,uint256) view returns (address)',
        ],
        hre.ethers.provider,
    );
    const perTranche = new Map<string, { balance: bigint; locked: bigint }>();
    const locks = [];
    for (const p of pools) {
        for (const t of p.tranches) {
            const erc20 = new hre.ethers.Contract(
                t,
                ['function balanceOf(address) view returns (uint256)'],
                hre.ethers.provider,
            );
            perTranche.set(t.toLowerCase(), {
                balance: await erc20.balanceOf(fixedTermDeposit),
                locked: 0n,
            });
        }
        const ids: bigint[] = await ftd.lendingPoolFixedTermDepositIds(
            p.lendingPool,
        );
        for (const id of ids) {
            const lock = await ftd.lendingPoolFixedTermDeposit(
                p.lendingPool,
                id,
            );
            const tranche: string = await ftd.configIdTranche(
                p.lendingPool,
                lock.fixedTermDepositConfigId,
            );
            const entry =
                perTranche.get(tranche.toLowerCase()) ??
                fail(`lock ${id} of ${p.lendingPool} is in an unknown tranche`);
            entry.locked += BigInt(lock.trancheShares);
            locks.push({
                lendingPool: p.lendingPool,
                tranche,
                id: BigInt(id),
                user: lock.user,
                shares: BigInt(lock.trancheShares),
                epochLockNumber: BigInt(lock.epochLockNumber),
            });
        }
    }
    return { perTranche, locks };
}

/**
 * L-SR1: the tranche shares `lender` holds in open withdrawal requests of `tranche` (wNFTs of the tranche's pending
 * pool, any request source). They sit in the pending pool, and still count in the lender's active shares.
 */
export async function pendingWithdrawalShares(
    tranche: string,
    lender: string,
): Promise<{ shares: bigint; ids: bigint[] }> {
    const p = hre.ethers.provider;
    const lendingPool: string = await new hre.ethers.Contract(
        tranche,
        ['function asset() view returns (address)'],
        p,
    ).asset();
    const pendingPool: string = await new hre.ethers.Contract(
        lendingPool,
        ['function pendingPool() view returns (address)'],
        p,
    ).pendingPool();
    const pp = new hre.ethers.Contract(
        pendingPool,
        [
            'function balanceOf(address) view returns (uint256)',
            'function tokenOfOwnerByIndex(address,uint256) view returns (uint256)',
            'function trancheWithdrawalNftDetails(uint256) view returns ((uint256 sharesAmount,address tranche,uint64 epochId,uint8 priority,uint8 requestedFrom))',
        ],
        p,
    );
    const count = BigInt(await pp.balanceOf(lender));
    let shares = 0n;
    const ids: bigint[] = [];
    for (let i = 0n; i < count; ++i) {
        const id = BigInt(await pp.tokenOfOwnerByIndex(lender, i));
        const d = await pp.trancheWithdrawalNftDetails(id);
        if (String(d.tranche).toLowerCase() !== tranche.toLowerCase()) continue;
        shares += BigInt(d.sharesAmount);
        ids.push(id);
    }
    return { shares, ids };
}

/**
 * L-G5: how many live fixed term locks the batch reads per pool, and which configurations are open to every lender
 * (`EVERYONE`), i.e. where an outsider can add locks while the system runs.
 */
export async function fixedTermLockLoad(
    fixedTermDeposit: string,
    pools: string[],
): Promise<{
    totalLocks: number;
    pools: { lendingPool: string; locks: number; configs: number }[];
    openConfigs: string[];
}> {
    const ftd = new hre.ethers.Contract(
        fixedTermDeposit,
        [
            'function lendingPoolFixedTermDepositsCount(address) view returns (uint256)',
            'function lendingPoolFixedTermDepositConfigCount(address) view returns (uint256)',
            'function lendingPoolFixedTermConfig(address,uint256) view returns ((address tranche,uint64 epochInterestRate,uint16 epochLockDuration,uint8 fixedTermDepositStatus))',
        ],
        hre.ethers.provider,
    );
    const out = [];
    const openConfigs: string[] = [];
    let totalLocks = 0;
    for (const lendingPool of pools) {
        const locks = Number(
            await ftd.lendingPoolFixedTermDepositsCount(lendingPool),
        );
        const configs = Number(
            await ftd.lendingPoolFixedTermDepositConfigCount(lendingPool),
        );
        for (let c = 1; c <= configs; ++c) {
            const cfg = await ftd.lendingPoolFixedTermConfig(lendingPool, c);
            // FixedTermDepositStatus: 0 DISABLED, 1 WHITELISTED_ONLY, 2 EVERYONE
            if (Number(cfg.fixedTermDepositStatus) === 2)
                openConfigs.push(`${lendingPool}#${c}`);
        }
        totalLocks += locks;
        out.push({ lendingPool, locks, configs });
    }
    return { totalLocks, pools: out, openConfigs };
}

export function writeOut(name: string, content: string): string {
    fs.mkdirSync(OUT_DIR, { recursive: true });
    const file = path.join(OUT_DIR, name);
    fs.writeFileSync(file, content);
    return file;
}

export const jsonWithBigints = (v: unknown) =>
    JSON.stringify(v, (_, x) => (typeof x === 'bigint' ? x.toString() : x), 2);

/**
 * A bonus proxy at initializer version 1 ran the old initializer, which granted an ERC-20 allowance from the proxy. The new code cannot revoke it. Lists every `Initialized` of the proxy and every `Approval` it granted
 * (any token), with the allowance still standing now, for the owner to see before signing.
 */
export async function bonusAllowanceReport(
    bonus: string,
    fromBlock: number,
    toBlock: number,
): Promise<string[]> {
    const { ethers } = hre;
    const iface = new ethers.Interface([
        'event Initialized(uint64 version)',
        'event Approval(address indexed owner, address indexed spender, uint256 value)',
        'function allowance(address,address) view returns (uint256)',
    ]);
    const out: string[] = [];
    const inits = await getLogsChunked(
        { address: bonus, topics: [iface.getEvent('Initialized')!.topicHash] },
        fromBlock,
        toBlock,
    );
    for (const l of inits)
        out.push(
            `KSULockBonus ${bonus} initialized by the old code in block ${l.blockNumber}, tx ${l.transactionHash}`,
        );
    const approvals = await getLogsChunked(
        {
            topics: [
                iface.getEvent('Approval')!.topicHash,
                ethers.zeroPadValue(bonus, 32),
            ],
        },
        fromBlock,
        toBlock,
    );
    const seen = new Set<string>();
    for (const l of approvals) {
        const spender = slotAddress(l.topics[2]);
        const key = `${l.address}:${spender}`.toLowerCase();
        if (seen.has(key)) continue;
        seen.add(key);
        const now = await new ethers.Contract(
            l.address,
            iface,
            ethers.provider,
        ).allowance(bonus, spender);
        out.push(
            `allowance of token ${l.address} from KSULockBonus to ${spender}: ${now} now (first granted in block ${l.blockNumber}); the upgrade cannot revoke it`,
        );
    }
    if (out.length === 0)
        out.push(
            `KSULockBonus ${bonus} is at version 1 but no Initialized/Approval log was found in the scanned range`,
        );
    return out;
}

/** The Safe's version, owners, threshold and nonce, and the MultiSendCallOnly for its version that has code here. */
export async function safeInfo(safe: string): Promise<{
    version: string;
    owners: string[];
    threshold: bigint;
    nonce: bigint;
    multiSendCallOnly: string;
}> {
    const { ethers } = hre;
    const s = new ethers.Contract(
        safe,
        [
            'function VERSION() view returns (string)',
            'function getOwners() view returns (address[])',
            'function getThreshold() view returns (uint256)',
            'function nonce() view returns (uint256)',
        ],
        ethers.provider,
    );
    const version: string = await s.VERSION();
    const override = process.env.ROLLOUT_MULTISEND_CALL_ONLY;
    const candidates = override
        ? [override]
        : MULTISEND_CALL_ONLY[version] ??
          fail(`no MultiSendCallOnly known for Safe ${version}`);
    const chosen = chooseMultiSendCallOnly(
        version,
        await Promise.all(
            candidates.map(async (address) => ({
                address,
                code: await ethers.provider.getCode(address),
            })),
        ),
        (await ethers.provider.getNetwork()).chainId,
    );
    if (chosen.error) fail(chosen.error);
    const multiSendCallOnly = ethers.getAddress(chosen.address!);
    return {
        version,
        owners: await s.getOwners(),
        threshold: BigInt(await s.getThreshold()),
        nonce: BigInt(await s.nonce()),
        multiSendCallOnly,
    };
}

/** Live layout-relevant state of a transparent proxy that runs (or ran) a KSU price contract. */
export async function readPriceProxy(proxy: string): Promise<{
    implementation: string;
    implementationCodeHash: string;
    proxyAdmin: string;
    initializerVersion: number;
    slot0: bigint;
    slot1: bigint;
    price: bigint;
}> {
    const { ethers } = hre;
    const provider = ethers.provider;
    const implementation = await liveImplementation(proxy, 'proxy');
    const price = new ethers.Contract(
        proxy,
        ['function ksuTokenPrice() view returns (uint256)'],
        provider,
    );
    return {
        implementation,
        implementationCodeHash: ethers.keccak256(
            await provider.getCode(implementation),
        ),
        proxyAdmin: await proxyAdminOf(proxy),
        initializerVersion: await initializerVersion(proxy),
        slot0: BigInt(await provider.getStorage(proxy, 0)),
        slot1: BigInt(await provider.getStorage(proxy, 1)),
        price: BigInt(await price.ksuTokenPrice()),
    };
}

/**
 * Who holds ROLE_KSU_PRICE_SETTER on the controller: every account in a `RoleGranted` log for the role from `fromBlock`
 * (the controller's deployment block) without a later `RoleRevoked`, and every account ever granted it that holds it
 * at `toBlock` (`hasRole`). The KasuController is not enumerable, so the logs are the only complete source.
 */
export async function ksuPriceSetterHolders(
    controller: string,
    fromBlock: number,
    toBlock: number,
): Promise<{ byLogs: string[]; live: string[]; everGranted: number }> {
    const { ethers } = hre;
    const iface = new ethers.Interface([
        'event RoleGranted(bytes32 indexed role, address indexed account, address indexed sender)',
        'event RoleRevoked(bytes32 indexed role, address indexed account, address indexed sender)',
    ]);
    const grant = iface.getEvent('RoleGranted')!.topicHash;
    const revoke = iface.getEvent('RoleRevoked')!.topicHash;
    const logs = await getLogsChunked(
        {
            address: controller,
            topics: [[grant, revoke], ROLE_KSU_PRICE_SETTER],
        },
        fromBlock,
        toBlock,
    );
    const events = logs.map((l) => ({
        kind: (l.topics[0] === grant ? 'grant' : 'revoke') as
            | 'grant'
            | 'revoke',
        account: slotAddress(l.topics[2]),
        block: l.blockNumber,
        logIndex: l.index,
    }));
    const ctrl = new ethers.Contract(
        controller,
        ['function hasRole(bytes32,address) view returns (bool)'],
        ethers.provider,
    );
    const granted = [
        ...new Set(
            events
                .filter((e) => e.kind === 'grant')
                .map((e) => ethers.getAddress(e.account)),
        ),
    ];
    const live: string[] = [];
    // read at the scan's last block, so the logs and the live check describe the same state
    for (const a of granted)
        if (await ctrl.hasRole(ROLE_KSU_PRICE_SETTER, a, { blockTag: toBlock }))
            live.push(a);
    return {
        byLogs: netRoleHolders(events),
        live,
        everGranted: granted.length,
    };
}

/** Errors when any account holds ROLE_KSU_PRICE_SETTER (owner ruling: no setter; only the Kasu multisig moves the price). */
export function priceSetterErrors(h: {
    byLogs: string[];
    live: string[];
}): string[] {
    const all = [...new Set([...h.byLogs, ...h.live])];
    return all.length
        ? [
              `ROLE_KSU_PRICE_SETTER is held by ${all.join(
                  ', ',
              )}: no account may hold it (revoke it from the Kasu multisig first)`,
          ]
        : [];
}

/**
 * The upgrade batch's precondition on Base: the price-fix batch already ran. The KsuPrice proxy runs `KsuPriceManual` as
 * compiled here with the live controller as its immutable, at initializer version 1, with a price inside the bounds,
 * and no account holds ROLE_KSU_PRICE_SETTER.
 */
export async function checkPriceFixed(input: {
    book: Book;
    controller: string;
    fromBlock: number;
    toBlock: number;
}): Promise<{ price: bigint; errors: string[] }> {
    const { ethers } = hre;
    const provider = ethers.provider;
    const pre = PRE_UPGRADED.full.find((p) => p.key === 'KsuPrice')!;
    const proxy = bookAddress(input.book, 'KsuPrice');
    const errors: string[] = [];
    const live = await readPriceProxy(proxy);
    errors.push(
        ...priceSetterErrors(
            await ksuPriceSetterHolders(
                input.controller,
                input.fromBlock,
                input.toBlock,
            ),
        ),
    );
    const c = await compiled(CONTRACTS.KsuPriceManual);
    const code = await provider.getCode(live.implementation);
    if (!matchesArtifact(code, c.deployedBytecode, c.refs)) {
        errors.push(
            `KsuPrice runs ${live.implementation}, which is not ${CONTRACTS.KsuPriceManual} as compiled here: ` +
                `the price-fix batch must run first (${pre.by})`,
        );
        return { price: live.price, errors };
    }
    const names = [
        ...new Set(
            Object.keys(c.refs)
                .map((id) => c.idToName[id])
                .filter(Boolean),
        ),
    ];
    errors.push(
        ...checkImmutables({
            label: `live KsuPrice implementation ${live.implementation}`,
            newCode: code,
            liveCode: '0x',
            refs: c.refs,
            idToName: c.idToName,
            expected: { _controller: input.controller },
            notInLive: names,
        }),
    );
    if (live.initializerVersion !== pre.version)
        errors.push(
            `KsuPrice is at initializer version ${live.initializerVersion}, expected ${pre.version} (initializePrice ran once)`,
        );
    if (live.price < KSU_PRICE_MIN || live.price > KSU_PRICE_MAX)
        errors.push(
            `KSU price ${live.price} outside [${KSU_PRICE_MIN}, ${KSU_PRICE_MAX}]`,
        );
    return { price: live.price, errors };
}
