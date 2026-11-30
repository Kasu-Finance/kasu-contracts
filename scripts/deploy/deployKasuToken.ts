import hre from 'hardhat';
import { Signer } from 'ethers';
import { getAccounts } from '../_modules/getAccounts';
import { forkImpersonationRefusal } from '../_utils/localNode';
import { deploymentFileFactory } from '../_utils/deploymentFileFactory';
import {
    CREATEX_ADDRESS,
    EXPECTED_KASU_ADDRESS,
    KASU_SALT,
    KASU_TOKEN_DEPLOYER,
    deriveKasuAddress,
    guardedSalt,
} from '../_utils/kasuCreate3';

/**
 * Deploys the KASU token (`src/token/KASU.sol`) through CreateX with CREATE3.
 *
 * The address depends only on CreateX, the deploying account and the salt — not on the bytecode or the
 * constructor arguments — so the bridged KASU on other chains (a different implementation) gets the same
 * address when it is deployed by the same account with the same salt. The identity is pinned in
 * `scripts/_utils/kasuCreate3.ts` (deployer, full salt, expected address) and covered by
 * `test/scripts/kasuCreate3.test.ts` (`npm run test:scripts`).
 *
 * Salt: deployer (20 bytes) ‖ 0x00 ‖ 11 mined bytes. The deployer prefix makes it usable only by that account
 * (CreateX hashes it for anyone else); byte 0x00 keeps the chain id out of the guarded salt, so the address is
 * the same on every chain.
 *
 * Checks, all before sending anything (also with PREDICT_ONLY=true):
 *   - the pinned constants derive the pinned address;
 *   - the signer is the pinned deployer (the script refuses any other account);
 *   - CreateX has code on the target chain, and its own computeCreate3Address agrees.
 * Then: a staticCall and the deployment must return the pinned address; afterwards name, symbol, decimals,
 * totalSupply == 1e27 and balanceOf(recipient) == totalSupply are asserted.
 *
 * Usage:
 *   KASU_RECIPIENT=0x... npx hardhat --network base run scripts/deploy/deployKasuToken.ts
 *
 * Environment:
 *   KASU_RECIPIENT          Required. Receives the whole supply. Non-zero.
 *   DEPLOY_WRITE_ADDRESSES  'true' to record the address as 'KASU' in .openzeppelin/<network>-addresses.json.
 *   PREDICT_ONLY            'true' to run the checks and stop before deploying.
 *   KASU_FORK_IMPERSONATE   Rehearsal only: '1' signs as the pinned deployer impersonated by a local fork node
 *                           (refused unless the network URL is 127.0.0.1 or localhost, and refused together
 *                           with DEPLOY_WRITE_ADDRESSES=true so a fork address never enters the address book).
 */

const TOTAL_SUPPLY = 1_000_000_000n * 10n ** 18n;

const CREATEX_ABI = [
    'function deployCreate3(bytes32 salt, bytes initCode) payable returns (address newContract)',
    'function computeCreate3Address(bytes32 salt) view returns (address computedAddress)',
];

const { ethers } = hre;

function requireAddressEnv(name: string): string {
    const value = process.env[name];
    if (!value || !ethers.isAddress(value)) {
        throw new Error(
            `${name} must be set to an address (got '${value ?? ''}')`,
        );
    }
    const address = ethers.getAddress(value);
    if (address === ethers.ZeroAddress) {
        throw new Error(`${name} must not be the zero address`);
    }
    return address;
}

async function main() {
    const networkName = hre.network.name;
    console.log(
        `\n=== Deploy KASU token (CreateX CREATE3) — ${networkName} ===\n`,
    );

    // pinned identity: the constants must derive the pinned address
    const derived = deriveKasuAddress();
    if (derived !== EXPECTED_KASU_ADDRESS) {
        throw new Error(
            `Pinned constants derive ${derived}, expected ${EXPECTED_KASU_ADDRESS}. Stop.`,
        );
    }

    // rehearsal only: KASU_FORK_IMPERSONATE=1 signs as the pinned deployer through a local fork node that impersonates
    // it (anvil_impersonateAccount); refused unless the network URL is 127.0.0.1 or localhost. The real run uses the
    // configured DEPLOYER_KEY.
    let deployer: Signer | undefined;
    if (process.env.KASU_FORK_IMPERSONATE === '1') {
        const url = (hre.network.config as { url?: string }).url;
        const refusal = forkImpersonationRefusal('KASU_FORK_IMPERSONATE', url);
        if (refusal) throw new Error(refusal);
        const node = new ethers.JsonRpcProvider(url);
        await node.send('anvil_impersonateAccount', [KASU_TOKEN_DEPLOYER]);
        deployer = await node.getSigner(KASU_TOKEN_DEPLOYER);
    } else {
        deployer = (await getAccounts(networkName))[0];
    }
    if (!deployer) {
        throw new Error(
            `No deployer account configured. Set DEPLOYER_KEY in scripts/_env/.${networkName}.env.`,
        );
    }
    const deployerAddress = ethers.getAddress(await deployer.getAddress());
    if (deployerAddress !== ethers.getAddress(KASU_TOKEN_DEPLOYER)) {
        throw new Error(
            `Signer ${deployerAddress} is not the KASU deployer ${KASU_TOKEN_DEPLOYER}. ` +
                `Only that account yields ${EXPECTED_KASU_ADDRESS}; refusing to run.`,
        );
    }

    const chainId = (await ethers.provider.getNetwork()).chainId;

    const createXCode = await ethers.provider.getCode(CREATEX_ADDRESS);
    if (createXCode === '0x') {
        throw new Error(
            `CreateX has no code at ${CREATEX_ADDRESS} on chain ${chainId}. Deploy CreateX there first ` +
                `(at its canonical address); KASU cannot get its address without it.`,
        );
    }

    const guarded = guardedSalt(deployerAddress, KASU_SALT);
    const createX = new ethers.Contract(CREATEX_ADDRESS, CREATEX_ABI, deployer);
    const factoryComputed = ethers.getAddress(
        await createX.computeCreate3Address(guarded),
    );
    if (factoryComputed !== EXPECTED_KASU_ADDRESS) {
        throw new Error(
            `CreateX computes ${factoryComputed}, expected ${EXPECTED_KASU_ADDRESS}. ` +
                `The code at ${CREATEX_ADDRESS} is not the expected CreateX; stop.`,
        );
    }

    console.log(`Chain ID:         ${chainId}`);
    console.log(`Deployer:         ${deployerAddress}`);
    console.log(`Salt:             ${KASU_SALT}`);
    console.log(`Guarded salt:     ${guarded}`);
    console.log(`Expected address: ${EXPECTED_KASU_ADDRESS}`);

    if (process.env.PREDICT_ONLY === 'true') {
        return;
    }

    const recipient = requireAddressEnv('KASU_RECIPIENT');
    console.log(`Recipient:        ${recipient}`);

    const kasuFactory = await ethers.getContractFactory('KASU', deployer);

    const existingCode = await ethers.provider.getCode(EXPECTED_KASU_ADDRESS);
    if (existingCode !== '0x') {
        console.log(
            `\nA contract already exists at ${EXPECTED_KASU_ADDRESS}; checking it, not deploying.`,
        );
    } else {
        const deployTx = await kasuFactory.getDeployTransaction(recipient);
        const initCode = deployTx.data;
        if (!initCode) {
            throw new Error('Could not build the KASU init code');
        }

        const simulated = ethers.getAddress(
            await createX.deployCreate3.staticCall(KASU_SALT, initCode),
        );
        if (simulated !== EXPECTED_KASU_ADDRESS) {
            throw new Error(
                `Simulated deployment address ${simulated} != expected ${EXPECTED_KASU_ADDRESS}`,
            );
        }

        const tx = await createX.deployCreate3(KASU_SALT, initCode);
        console.log(`\nDeploy tx:        ${tx.hash}`);
        await tx.wait(1);

        if ((await ethers.provider.getCode(EXPECTED_KASU_ADDRESS)) === '0x') {
            throw new Error(
                `No code at ${EXPECTED_KASU_ADDRESS} after the deployment`,
            );
        }
    }

    // --- Post-deploy checks ---------------------------------------------------
    const kasu = kasuFactory.attach(EXPECTED_KASU_ADDRESS) as unknown as {
        name(): Promise<string>;
        symbol(): Promise<string>;
        decimals(): Promise<bigint>;
        totalSupply(): Promise<bigint>;
        balanceOf(account: string): Promise<bigint>;
    };

    const [name, symbol, decimals, totalSupply, recipientBalance] =
        await Promise.all([
            kasu.name(),
            kasu.symbol(),
            kasu.decimals(),
            kasu.totalSupply(),
            kasu.balanceOf(recipient),
        ]);

    console.log('\n--- Post-deploy checks ---');
    console.log(`  name/symbol/decimals: ${name} / ${symbol} / ${decimals}`);
    console.log(`  totalSupply:          ${totalSupply}`);
    console.log(`  balanceOf(recipient): ${recipientBalance}`);

    if (name !== 'Kasu' || symbol !== 'KASU' || decimals !== 18n) {
        throw new Error('KASU metadata mismatch');
    }
    if (totalSupply !== TOTAL_SUPPLY) {
        throw new Error(`totalSupply ${totalSupply} != ${TOTAL_SUPPLY}`);
    }
    if (recipientBalance !== TOTAL_SUPPLY) {
        throw new Error(
            `Recipient ${recipient} holds ${recipientBalance}, expected the whole supply. ` +
                `If the contract already existed, it was deployed with a different recipient or tokens moved.`,
        );
    }

    console.log(`\nKASU at ${EXPECTED_KASU_ADDRESS}: OK`);
    console.log(
        `Verify: npx hardhat --network ${networkName} verify ${EXPECTED_KASU_ADDRESS} ${recipient}`,
    );

    if (process.env.DEPLOY_WRITE_ADDRESSES === 'true') {
        const blockNumber = await ethers.provider.getBlockNumber();
        deploymentFileFactory(networkName, blockNumber).writeAddress(
            'KASU',
            EXPECTED_KASU_ADDRESS,
        );
        console.log(`Recorded 'KASU' in the addresses file.`);
    }
}

main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
