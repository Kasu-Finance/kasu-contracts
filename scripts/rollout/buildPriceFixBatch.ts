/**
 * Builds the Base price-fix batch: a Safe Transaction Builder JSON for the Kasu multisig with two calls in one MultiSend:
 * move the KsuPrice proxy to `KsuPriceManual` and write the pinned price (`PINNED_KSU_PRICE`), then take the current
 * epoch's price snapshot (`SystemVariables.updateKsuEpochTokenPrice()`, a no-op when it is already taken). It runs
 * before the 2026-11 upgrade batch, which then only re-checks it. See docs/batch-2026-11/S-pricefirst.md and S-final.md.
 *
 *   npx hardhat --network base run scripts/rollout/buildPriceFixBatch.ts
 *
 * Needs `out/base-price-fix-implementations.json` (ROLLOUT_PRICE_FIX=1 deployImplementations.ts). Reads live state from
 * the network hardhat was started with (the RPC URL comes from the environment and is never printed; no `.env*` file is
 * read here; the RPC must serve `eth_getLogs` from the controller's deployment block). Deploys and sends nothing.
 * Refuses to write anything unless every check passes:
 *  - the network is Base; the proxy runs the expected pre-fix contract (exact code hash), never initialized, and its
 *    storage is that contract's (slot 0 = the price, slot 1 = 0, Initializable = 0);
 *  - the proxy answers exactly the pinned price;
 *  - the proxy's admin is an OZ v5 ProxyAdmin owned by the Safe;
 *  - the new implementation is `KsuPriceManual` as compiled here, with the live controller as its immutable;
 *  - the Safe holds DEFAULT_ADMIN_ROLE on the live controller (needed for `resetKsuTokenPrice` afterwards);
 *  - no account holds ROLE_KSU_PRICE_SETTER (role logs since the controller's deployment, and `hasRole`);
 *  - the current epoch's price snapshot is not taken yet, or taken at the pinned price; a snapshot already taken at
 *    another price refuses the build (wait for the next epoch boundary, or acknowledge exactly this epoch with
 *    PRICE_FIX_ACCEPT_SNAPSHOT_EPOCH=<epoch>: see `snapshotChecks`);
 *  - both calls succeed as `eth_call`s from the Safe against the live chain now.
 */
import fs from 'fs';
import hre from 'hardhat';
import { getChainConfig } from '../_config/chains';
import { fail } from '../recovery/k1/chainReads';
import {
    bookAddress,
    checkImplementation,
    implementationContext,
    jsonWithBigints,
    ksuPriceSetterHolders,
    loadBook,
    ownerOf,
    priceFixImplementationsFile,
    priceSetterErrors,
    readPriceProxy,
    safeInfo,
    writeOut,
} from './chainState';
import {
    DEFAULT_ADMIN_ROLE,
    KSU_PRICE_MOCK_CODE_HASH,
    checkPriceFixSteps,
    PriceFixInputs,
    priceFixBatchJson,
    PriceFixSigningInfo,
    priceFixSteps,
    PROXY_ADMIN_INTERFACE_VERSION,
    renderPriceFixSummary,
    snapshotChecks,
    validatePriceFixInputs,
} from './priceFixLib';
import {
    encodeCall,
    multiSendCalldata,
    multiSendPayload,
    ROLE_KSU_PRICE_SETTER,
    safeTxHash,
} from './upgradeBatchLib';

async function main(): Promise<PriceFixInputs> {
    const { ethers } = hre;
    const network = hre.network.name;
    if (network !== 'base') fail('the price fix is Base-only');
    const chain = getChainConfig(network);
    if (chain.deploymentMode !== 'full') fail('Base must be a full deployment');
    const provider = ethers.provider;
    const chainId = (await provider.getNetwork()).chainId;
    if (Number(chainId) !== chain.chainId)
        fail(`connected to chain ${chainId}, expected ${chain.chainId}`);
    const block = await provider.getBlockNumber();
    const blockTimestamp = (await provider.getBlock(block))!.timestamp;
    const safe = chain.kasuMultisig;
    const book = loadBook(network);
    const controller = bookAddress(book, 'KasuController');
    const ksuPrice = bookAddress(book, 'KsuPrice');
    const systemVariables = bookAddress(book, 'SystemVariables');
    const controllerBlock = Number(
        book.KasuController?.startBlock ??
            book.startBlock ??
            fail('the address book has no deployment block for the controller'),
    );
    const errors: string[] = [];
    const facts: string[] = [];

    const implPath = priceFixImplementationsFile();
    if (!fs.existsSync(implPath))
        fail(
            `no ${implPath}: run ROLLOUT_PRICE_FIX=1 scripts/rollout/deployImplementations.ts first`,
        );
    const implFile = JSON.parse(fs.readFileSync(implPath, 'utf8'));
    if (implFile.network !== network)
        fail(`${implPath} is for ${implFile.network}`);
    const implementation = ethers.getAddress(
        implFile.implementations?.KsuPrice ??
            fail(`${implPath} has no KsuPrice`),
    );

    // --- the proxy: the expected pre-fix contract, never initialized, that contract's storage only
    const live = await readPriceProxy(ksuPrice);
    if (live.implementationCodeHash !== KSU_PRICE_MOCK_CODE_HASH)
        errors.push(
            `KsuPrice runs ${live.implementation} (code hash ${live.implementationCodeHash}), not the expected ` +
                'pre-fix contract: the price fix has run already, or the proxy changed',
        );
    if (live.initializerVersion !== 0)
        errors.push(
            `KsuPrice initializer version is ${live.initializerVersion}; initializePrice needs 0`,
        );
    if (live.slot0 !== live.price)
        errors.push(
            `slot 0 (${live.slot0}) is not the price the proxy answers (${live.price}): the layouts do not line up`,
        );
    if (live.slot1 !== 0n)
        errors.push(
            `slot 1 is ${live.slot1}, expected 0 (it becomes KsuPriceManual.lastPriceUpdate)`,
        );

    // --- ProxyAdmin: OZ v5, owned by the Safe
    const proxyAdmin = ethers.getAddress(live.proxyAdmin);
    const adminOwner = await ownerOf(proxyAdmin);
    if (adminOwner.toLowerCase() !== safe.toLowerCase())
        errors.push(
            `ProxyAdmin ${proxyAdmin} is owned by ${adminOwner}, not the Safe`,
        );
    const version: string = await new ethers.Contract(
        proxyAdmin,
        ['function UPGRADE_INTERFACE_VERSION() view returns (string)'],
        provider,
    ).UPGRADE_INTERFACE_VERSION();
    if (version !== PROXY_ADMIN_INTERFACE_VERSION)
        errors.push(
            `ProxyAdmin interface ${version}, expected ${PROXY_ADMIN_INTERFACE_VERSION}`,
        );

    // --- the new implementation: KsuPriceManual as compiled here, controller immutable = the live controller
    errors.push(
        ...(await checkImplementation({
            variant: 'full',
            key: 'KsuPrice',
            impl: implementation,
            live: live.implementation,
            ctx: implementationContext(network, book),
        })),
    );

    // --- the live controller: the Safe can reset the price afterwards; nobody holds the setter role
    const ctrl = new ethers.Contract(
        controller,
        [
            'function getRoleAdmin(bytes32) view returns (bytes32)',
            'function hasRole(bytes32,address) view returns (bool)',
        ],
        provider,
    );
    if (!(await ctrl.hasRole(DEFAULT_ADMIN_ROLE, safe)))
        errors.push(
            'the Safe does not hold DEFAULT_ADMIN_ROLE (ROLE_KASU_ADMIN): it could not reset the price afterwards',
        );
    const holders = await ksuPriceSetterHolders(
        controller,
        controllerBlock,
        block,
    );
    errors.push(...priceSetterErrors(holders));
    facts.push(
        `ROLE_KSU_PRICE_SETTER: ${holders.everGranted} account(s) ever granted since block ${controllerBlock}, none ` +
            `holds it now; its role admin is ${await ctrl.getRoleAdmin(
                ROLE_KSU_PRICE_SETTER,
            )}`,
    );

    // --- the epoch snapshot now (D-1): not taken yet (call 2 takes it) or taken at the pinned price
    const sv = new ethers.Contract(
        systemVariables,
        [
            'function ksuEpochTokenPrice() view returns (uint256)',
            'function priceUpdateEpoch() view returns (uint256)',
            'function currentEpochNumber() view returns (uint256)',
            'function nextEpochStartTimestamp() view returns (uint256)',
        ],
        provider,
    );
    const acceptEnv = process.env.PRICE_FIX_ACCEPT_SNAPSHOT_EPOCH;
    const snapshot = snapshotChecks(
        {
            currentEpoch: BigInt(await sv.currentEpochNumber()),
            priceUpdateEpoch: BigInt(await sv.priceUpdateEpoch()),
            ksuEpochTokenPrice: BigInt(await sv.ksuEpochTokenPrice()),
            nextEpochStart: BigInt(await sv.nextEpochStartTimestamp()),
        },
        acceptEnv === undefined ? undefined : BigInt(acceptEnv),
    );
    errors.push(...snapshot.errors);
    facts.push(...snapshot.facts);

    const inputs: PriceFixInputs = {
        network,
        chainId,
        block,
        safe,
        controller,
        ksuPrice,
        proxyAdmin,
        liveImplementation: ethers.getAddress(live.implementation),
        implementation,
        livePrice: live.price,
        systemVariables: ethers.getAddress(systemVariables),
    };
    errors.push(...validatePriceFixInputs(inputs));
    const steps = priceFixSteps(inputs);
    errors.push(...checkPriceFixSteps(steps, inputs));

    // --- each call, as the Safe, against the live chain now (call 2 does not depend on call 1 to succeed)
    for (const step of steps) {
        try {
            await provider.call({
                from: safe,
                to: step.to,
                data: encodeCall(step.call, step.args),
            });
        } catch (e) {
            errors.push(
                `${step.id} fails as an eth_call from the Safe now: ${
                    (e as Error).message.split('\n')[0]
                }`,
            );
        }
    }

    if (errors.length)
        fail(
            `refusing to write the price-fix batch:\n  - ${errors.join(
                '\n  - ',
            )}`,
        );

    const createdAt = blockTimestamp * 1000;
    const json = priceFixBatchJson(inputs, steps, createdAt);
    const info = await safeInfo(safe);
    const nonce =
        process.env.SAFE_NONCE !== undefined
            ? BigInt(process.env.SAFE_NONCE)
            : info.nonce;
    const payload = multiSendPayload(json.transactions);
    const signing: PriceFixSigningInfo = {
        safeVersion: info.version,
        nonce,
        multiSendCallOnly: info.multiSendCallOnly,
        operation: 1,
        payloadHash: ethers.keccak256(payload),
        safeTxHash: safeTxHash({
            chainId,
            safe,
            to: info.multiSendCallOnly,
            data: multiSendCalldata(payload),
            nonce,
        }),
    };
    const base = 'base-price-fix';
    writeOut(`${base}.safe.json`, JSON.stringify(json, null, 2));
    const summary = writeOut(
        `${base}.summary.txt`,
        renderPriceFixSummary(inputs, steps, signing, facts),
    );
    writeOut(
        `${base}.inputs.json`,
        jsonWithBigints({
            ...inputs,
            createdAt,
            signing,
            // D-1: set only when the build acknowledged a different snapshot of exactly this epoch
            ...(snapshot.acceptedSnapshotEpoch === undefined
                ? {}
                : { acceptedSnapshotEpoch: snapshot.acceptedSnapshotEpoch }),
        }),
    );
    console.log(
        `wrote ${base}.safe.json (${steps.length} calls, one MultiSend): safeTxHash ${signing.safeTxHash} at nonce ${nonce}`,
    );
    console.log(`wrote ${summary}`);
    return inputs;
}

main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
