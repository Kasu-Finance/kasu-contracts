/**
 * Deploys the new implementations of the 2026-11 upgrade batch for one deployment, plus the batch guard and (Base
 * only) the temporary FixedTermDeposit share-return implementation, and writes their addresses to
 * `scripts/rollout/out/<network>-implementations.json` for the batch builder. Upgrades nothing: the implementations
 * are inert until the Safe batch points the proxies and beacons at them.
 *
 *   npx hardhat --network <base|xdc|xdc-usdc> run scripts/rollout/deployImplementations.ts
 *   Base also needs: SHARE_RETURN_LENDER, SHARE_RETURN_TRANCHE (the amount is read live: the tranche's custody excess)
 *
 * Price fix (Base, before the upgrade batch): deploys only `KsuPriceManual(<live KasuController>)`, checks it against
 * the source compiled here, and writes `out/base-price-fix-implementations.json` for `buildPriceFixBatch.ts`:
 *
 *   ROLLOUT_PRICE_FIX=1 npx hardhat --network base run scripts/rollout/deployImplementations.ts
 *
 * Constructor arguments come only from the address book (`constructorArgs`); the builder re-checks every embedded
 * immutable before it writes a batch. Refuses to overwrite an existing implementations file.
 */
import fs from 'fs';
import { Signer } from 'ethers';
import hre from 'hardhat';
import { getAccounts } from '../_modules/getAccounts';
import { EXPECTED_KASU_ADDRESS } from '../_utils/kasuCreate3';
import { fail } from '../recovery/k1/chainReads';
import {
    checkImplementation,
    deploymentAddresses,
    fixedTermCustody,
    implementationContext,
    implementationsFile,
    ImplementationsFile,
    jsonWithBigints,
    liveImplementation,
    loadBook,
    priceFixImplementationsFile,
    writeOut,
} from './chainState';
import {
    constructorArgs,
    DEPLOYMENTS,
    implementationContract,
    requiredImplementations,
} from './upgradeBatchLib';

/** Deploys the KsuPriceManual implementation alone (the price-fix batch), then checks it like the builder does. */
async function deployPriceFix(signer: Signer) {
    const { ethers } = hre;
    const network = hre.network.name;
    if (network !== 'base') fail('ROLLOUT_PRICE_FIX is Base-only');
    const file = priceFixImplementationsFile();
    if (fs.existsSync(file))
        fail(`${file} exists: move it away to deploy a new one`);
    const book = loadBook(network);
    const ctx = implementationContext(network, book);
    const fqn = implementationContract('full', 'KsuPrice');
    const args = constructorArgs('full', 'KsuPrice', ctx);
    const contract = await (
        await ethers.getContractFactory(fqn, signer)
    ).deploy(...args);
    await contract.waitForDeployment();
    const address = await contract.getAddress();
    console.log(
        `KsuPrice ${address}  ${fqn.split(':')[1]}(${args.join(', ')})`,
    );
    // checked before the file is written: a failed check leaves no address behind for the builder
    const errors = await checkImplementation({
        variant: 'full',
        key: 'KsuPrice',
        impl: address,
        live: await liveImplementation(book.KsuPrice.address, 'proxy'),
        ctx,
    });
    if (errors.length)
        fail(
            `the deployed implementation ${address} fails the check (no file written):\n  - ${errors.join(
                '\n  - ',
            )}`,
        );
    writeOut(
        'base-price-fix-implementations.json',
        JSON.stringify(
            {
                network,
                chainId: (
                    await ethers.provider.getNetwork()
                ).chainId.toString(),
                implementations: { KsuPrice: address },
            },
            null,
            2,
        ),
    );
    console.log(`checked against ${fqn} as compiled here; wrote ${file}`);
}

/** The network's URL, only if it is a local node (127.0.0.1 or localhost); never printed. */
function localNodeUrl(): string {
    const url = (hre.network.config as { url?: string }).url;
    if (!url) fail('ROLLOUT_FORK_DEPLOYER needs a network with a URL');
    let host: string;
    try {
        host = new URL(url).hostname;
    } catch {
        fail('ROLLOUT_FORK_DEPLOYER: the network URL does not parse');
    }
    if (host !== '127.0.0.1' && host !== 'localhost')
        fail(
            'ROLLOUT_FORK_DEPLOYER is for a local fork only: the network URL is not 127.0.0.1 or localhost',
        );
    return url;
}

async function main() {
    const { ethers } = hre;
    const network = hre.network.name;
    // rehearsal only: an account the local fork node has unlocked, signed by the node itself (hardhat's provider only
    // signs for the configured keys); refused unless the network URL is a local node. The real run uses the configured
    // deployer, through getAccounts: on base-eurc and base-usdt that runs the deployer guard (a rehearsal there sets
    // FORK_DEPLOYER, ROLLOUT_FORK_DEPLOYER is refused).
    const forkDeployer = process.env.ROLLOUT_FORK_DEPLOYER;
    const signer = forkDeployer
        ? await new ethers.JsonRpcProvider(localNodeUrl()).getSigner(
              forkDeployer,
          )
        : (await getAccounts(network))[0] ?? fail('no deployer account');
    if (process.env.ROLLOUT_PRICE_FIX === '1') return deployPriceFix(signer);
    const deployment =
        DEPLOYMENTS[network] ?? fail(`no upgrade batch for ${network}`);
    const variant = deployment.variant;
    const file = implementationsFile(network);
    if (fs.existsSync(file))
        fail(`${file} exists: move it away to deploy a new set`);
    const book = loadBook(network);
    const chainId = (await ethers.provider.getNetwork()).chainId;

    let shareReturn:
        | { lender: string; tranche: string; amount: bigint }
        | undefined;
    if (variant === 'full') {
        const lender = ethers.getAddress(
            process.env.SHARE_RETURN_LENDER ??
                fail('SHARE_RETURN_LENDER not set'),
        );
        const tranche = ethers.getAddress(
            process.env.SHARE_RETURN_TRANCHE ??
                fail('SHARE_RETURN_TRANCHE not set'),
        );
        const lendingPool: string = await new ethers.Contract(
            tranche,
            ['function asset() view returns (address)'],
            ethers.provider,
        ).asset();
        const addresses = deploymentAddresses(book, variant);
        const custody = await fixedTermCustody(addresses.fixedTermDeposit, [
            { lendingPool, tranches: [tranche] },
        ]);
        const c = custody.perTranche.get(tranche.toLowerCase())!;
        if (c.balance <= c.locked)
            fail(
                `no custody excess in ${tranche} (balance ${c.balance}, locks ${c.locked})`,
            );
        shareReturn = { lender, tranche, amount: c.balance - c.locked };
        console.log(
            `share return: ${shareReturn.amount} shares (the live custody excess of the tranche)`,
        );
    }
    const kasu = variant === 'full' ? EXPECTED_KASU_ADDRESS : undefined;
    const ctx = implementationContext(network, book, { kasu, shareReturn });

    const out: ImplementationsFile = {
        network,
        chainId: chainId.toString(),
        implementations: {},
        ...(shareReturn
            ? {
                  shareReturn: {
                      lender: shareReturn.lender,
                      tranche: shareReturn.tranche,
                      amount: shareReturn.amount.toString(),
                  },
              }
            : {}),
        ...(kasu ? { kasu } : {}),
    };
    for (const key of requiredImplementations(variant)) {
        const fqn = implementationContract(variant, key);
        const args = constructorArgs(variant, key, ctx);
        const factory = await ethers.getContractFactory(fqn, signer);
        const contract = await factory.deploy(...args);
        await contract.waitForDeployment();
        out.implementations[key] = await contract.getAddress();
        console.log(
            `${key.padEnd(28)} ${out.implementations[key]}  ${
                fqn.split(':')[1]
            }(${jsonWithBigints(args).replace(/\s+/g, ' ')})`,
        );
        // written after every deployment, so an interrupted run never loses an address
        writeOut(
            `${network}-implementations.json`,
            JSON.stringify(out, null, 2),
        );
    }
    console.log(`wrote ${file}`);
}

main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
