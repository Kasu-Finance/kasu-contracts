/**
 * Phase 1: Deploy and initialize all contracts
 *
 * This script deploys all contracts and initializes them, but does NOT:
 * - Grant roles to multisigs
 * - Revoke admin permissions from deployer
 * - Transfer ProxyAdmin/Beacon ownership
 *
 * After running this, you can configure and test the deployment manually.
 * When ready, run deploy_2.ts to finalize permissions and ownership.
 *
 * Usage:
 *   npx hardhat --network xdc run scripts/deploy_1.ts
 */

import { KSULocking__factory, UserLoyaltyRewards__factory } from '../typechain-types';
import { ContractTransactionResponse, parseEther } from 'ethers';
import { SystemVariablesSetupStruct } from '../typechain-types/src/core/SystemVariables';
import fs from 'fs';
import {
    deploymentFileFactory,
    getDeploymentFilePath,
} from './_utils/deploymentFileFactory';
import {
    classifyAddressBook,
    moveAsideAborted,
    partialBookMessage,
    readAddressBook,
    writeDeploymentMeta,
} from './_utils/deploymentRecovery';
import { deployFactory, deployOptions } from './_utils/deployFactory';
import hre from 'hardhat';
import { addLockPeriods } from './_modules/addLockPeriods';
import { getAccounts } from './_modules/getAccounts';
import { getChainConfig, isLocalNetwork } from './_config/chains';
import {
    assertBeforeSend,
    assertClearOfEpochBoundary,
    assertNoAddressOverrides,
    assertPlannedAddress,
    deploymentSteps,
    planAddresses,
    planToMap,
    resolveInitialEpochStart,
    resolveKsuInitialPrice,
} from './_utils/deploymentPlan';
import { assertTestMocksAllowed } from './_utils/testMockPolicy';
import {
    assertStateChecks,
    checkDeploymentState,
} from './_utils/deploymentState';

function resolveBooleanEnv(name: string, defaultValue: boolean): boolean {
    const rawValue = process.env[name];
    if (!rawValue) {
        return defaultValue;
    }
    return rawValue.toLowerCase() === 'true';
}

/** Set once a fresh deployment starts; moves the half-written address book aside if the run fails. */
let abortFreshDeployment: ((error: unknown) => void) | undefined;

async function main() {
    const networkName = hre.network.name;
    const blockNumber = await hre.ethers.provider.getBlockNumber();

    // Get chain configuration
    const chainConfig = getChainConfig(networkName);
    const isLocal = isLocalNetwork(networkName);
    // Locked production network (base-eurc): addresses come from chains.ts only, never env overrides.
    if (chainConfig.expectedDeployer) assertNoAddressOverrides(networkName);
    // Anchor-dependent run: not within 30 minutes before Thursday 06:00 UTC (checked again before SystemVariables).
    const boundaryCheck = async (step: string) => {
        if (isLocal || chainConfig.initialEpochStartTimestamp === undefined) return;
        const b = await hre.ethers.provider.getBlock('latest');
        assertClearOfEpochBoundary(chainConfig.initialEpochStartTimestamp, Number(b!.timestamp), step);
    };
    await boundaryCheck('deploy_1');

    // get signers
    const signers = await getAccounts(networkName);

    // Never build on a partial deployment: a book left by a failed run is refused, an empty one is replaced.
    const { filePath: bookPath } = getDeploymentFilePath(networkName);
    const existingBook = readAddressBook(bookPath);
    if (existingBook) {
        const { state, reason } = classifyAddressBook(existingBook);
        if (state === 'partial') {
            throw new Error(partialBookMessage(bookPath, reason));
        }
        if (state === 'empty') {
            fs.unlinkSync(bookPath);
        }
    }
    const addressFile = deploymentFileFactory(networkName, blockNumber);

    const isNewDeployment = !addressFile.didFileInitiallyExist;
    console.log(`Is new deployment: ${isNewDeployment}`);

    // Get deployment mode from chain config (not env variable)
    const deploymentMode = chainConfig.deploymentMode;
    const isLiteDeployment = deploymentMode === 'lite';

    const deployMockUSDC = resolveBooleanEnv('DEPLOY_MOCK_USDC', isLocal);
    const deploySystemVariablesTestable = resolveBooleanEnv(
        'DEPLOY_SYSTEM_VARIABLES_TESTABLE',
        isLocal,
    );
    // Test mocks (MockUSDC, SystemVariablesTestable) deploy on local networks only, whatever the environment says.
    assertTestMocksAllowed(networkName, {
        mockUsdc: deployMockUSDC,
        systemVariablesTestable: deploySystemVariablesTestable,
    });
    const deployUpdates = resolveBooleanEnv('DEPLOY_UPDATES', false);
    const verifySource = resolveBooleanEnv('VERIFY_SOURCE', !isLocal);

    const deployerSigner = signers[0];
    const deployerAddress = await deployerSigner.getAddress();

    const adminSigner = signers[1];
    const adminAddress = await adminSigner.getAddress();

    // Use chain config for addresses (env vars can override via getChainConfig)
    const nexeraIdSigner = chainConfig.nexeraIdSigner;
    const wrappedNativeAddress = chainConfig.wrappedNativeAddress;
    let protocolFeeReceiver = chainConfig.protocolFeeReceiver;
    let usdcAddress = chainConfig.usdcAddress;
    const externalTVLBaseURI = process.env.EXTERNAL_TVL_BASE_URI ?? '';

    // For local networks or if not set, default to admin address
    if (protocolFeeReceiver === '') {
        protocolFeeReceiver = adminAddress;
    }

    console.log();
    console.log('========================================');
    console.log('PHASE 1: Deploy & Initialize Contracts');
    console.log('========================================');
    console.log();
    console.log('Network:', chainConfig.name, `(${networkName})`);
    console.log('deployer account: ', deployerAddress);
    console.log('admin account: ', adminAddress);
    console.log(`deployment mode: ${isLiteDeployment ? 'Lite' : 'Full'}`);
    console.log('deploy mock usdc: ', deployMockUSDC);
    console.log(
        'deploy system variables testable: ',
        deploySystemVariablesTestable,
    );
    console.log('deploy updates: ', deployUpdates);
    console.log('verify source: ', verifySource);
    console.log('wrapped native: ', wrappedNativeAddress);
    console.log('usdc address: ', usdcAddress || '(will deploy MockUSDC)');
    console.log('nexera id signer: ', nexeraIdSigner);
    console.log('external TVL base URI: ', externalTVLBaseURI || '(empty)');
    console.log();

    const { deployTransparentProxy, deployBeacon } = await deployFactory(
        addressFile,
        isNewDeployment,
        deployUpdates,
        verifySource,
        deployerSigner,
    );

    // ------------------------------------------------------------------------------------------------------
    // Atomic deployment. Every address is predicted from the deployer's nonce (see _utils/deploymentPlan.ts), so
    // each proxy is created WITH its initializer call in the proxy constructor: no proxy is ever open, and the
    // circular references (controller <-> LendingPoolManager <-> UserManager, ...) resolve without a second
    // initialization transaction. Existing deployments (upgrade path) use the addresses of the deployment file.
    // ------------------------------------------------------------------------------------------------------
    let tx: ContractTransactionResponse;
    const planOptions = { mode: deploymentMode, deployMockUsdc: deployMockUSDC };
    const steps = deploymentSteps(planOptions);
    // The deployer must have nothing in flight: a pending transaction would take a nonce the plan relies on.
    const latestNonce = await hre.ethers.provider.getTransactionCount(deployerAddress, 'latest');
    const pendingNonce = await hre.ethers.provider.getTransactionCount(deployerAddress, 'pending');
    if (isNewDeployment && latestNonce !== pendingNonce) {
        throw new Error(
            `Deployer ${deployerAddress} has pending transactions (latest nonce ${latestNonce}, pending ${pendingNonce}). ` +
                `Wait for them to be mined or replaced, then run again.`,
        );
    }
    const plan = planAddresses(deployerAddress, pendingNonce, steps);
    const planned = planToMap(plan);
    const startNonces = Object.fromEntries(plan.map((p) => [p.name, p.startNonce]));

    if (isNewDeployment) {
        writeDeploymentMeta(bookPath, {
            status: 'in-progress',
            deployer: deployerAddress,
            firstNonce: pendingNonce,
        });
        abortFreshDeployment = (error) => {
            const moved = moveAsideAborted(bookPath, String(blockNumber));
            console.error();
            console.error('DEPLOYMENT ABORTED. What happened and what to do:');
            console.error(`  - The run failed: ${error instanceof Error ? error.message.split('\n')[0] : String(error)}`);
            console.error('  - Contracts it already created stay on chain, unused; none of them is open (every proxy');
            console.error('    initializes in its constructor).');
            console.error(`  - The half-written address book was moved to ${moved}`);
            console.error('  - Fix the cause, make sure the deployer has no pending transactions, run deploy_1.ts again.');
        };
    }

    /** Address of a contract of this deployment, known before it exists. */
    const A = (name: string): string =>
        isNewDeployment ? planned[name] : addressFile.getContractAddress(name);

    /** Deploys one proxy with its initializer in the constructor and checks the plan held. */
    const deployProxy = async (
        name: string,
        contractName: string,
        options: ReturnType<typeof deployOptions>,
        initializerArgs?: unknown[],
    ): Promise<string> => {
        if (isNewDeployment) {
            assertBeforeSend({
                name,
                deployer: deployerAddress,
                startNonce: startNonces[name],
                planned: planned[name],
                latestNonce: await hre.ethers.provider.getTransactionCount(deployerAddress, 'latest'),
                pendingNonce: await hre.ethers.provider.getTransactionCount(deployerAddress, 'pending'),
            });
        }
        const deployed = await deployTransparentProxy(
            contractName,
            options,
            name,
            initializerArgs,
            isNewDeployment ? startNonces[name] : undefined,
        );
        if (isNewDeployment) {
            assertPlannedAddress(name, planned[name], deployed);
        }
        return deployed;
    };

    const deployBeaconChecked = async (
        name: string,
        options: ReturnType<typeof deployOptions>,
    ): Promise<string> => {
        if (isNewDeployment) {
            assertBeforeSend({
                name,
                deployer: deployerAddress,
                startNonce: startNonces[name],
                planned: planned[name],
                latestNonce: await hre.ethers.provider.getTransactionCount(deployerAddress, 'latest'),
                pendingNonce: await hre.ethers.provider.getTransactionCount(deployerAddress, 'pending'),
            });
        }
        const deployed = await deployBeacon(
            name,
            options,
            undefined,
            isNewDeployment ? startNonces[name] : undefined,
        );
        if (isNewDeployment) {
            assertPlannedAddress(name, planned[name], deployed);
        }
        return deployed;
    };

    const ksuInitialPrice = isLiteDeployment
        ? undefined
        : resolveKsuInitialPrice(process.env.KSU_INITIAL_PRICE, isLocal);

    // Epoch anchor from the chain config (canonical Thursday 06:00 UTC). An anchor older than a week is not accepted by
    // SystemVariables.initialize: start at its latest boundary (same start times) and align the number afterwards.
    const latestBlock = await hre.ethers.provider.getBlock('latest');
    const epochStart = resolveInitialEpochStart(chainConfig.initialEpochStartTimestamp, Number(latestBlock!.timestamp));
    if (epochStart.needsAnchorMigration && isNewDeployment) {
        console.log(
            `epoch anchor: ${chainConfig.initialEpochStartTimestamp} is older than a week; SystemVariables starts at ` +
                `its latest boundary ${epochStart.timestamp} (${new Date(epochStart.timestamp * 1000).toUTCString()}). ` +
                `Run scripts/deploy/alignEpochAnchor.ts next, before anything else.`,
        );
    }

    const systemVariablesSetup: SystemVariablesSetupStruct = {
        initialEpochStartTimestamp: epochStart.timestamp,
        clearingPeriodLength: 3600 * 48,
        performanceFee: 10_00,
        loyaltyThresholds: isLiteDeployment ? [] : [1_00, 5_00],
        defaultTrancheInterestChangeEpochDelay: 4,
        ecosystemFeeRate: 0,
        protocolFeeRate: 100_00,
        protocolFeeReceiver: protocolFeeReceiver,
    };

    if (!isLiteDeployment) {
        await deployProxy('KSU', 'KSU', deployOptions(deployerAddress, []), [
            adminAddress,
        ]);
    }

    if (deployMockUSDC) {
        // Local networks only (assertTestMocksAllowed above).
        await deployProxy('USDC', 'MockUSDC', deployOptions(deployerAddress, []), []);
    } else {
        const existingAddresses = addressFile.getContractAddresses();
        if (!existingAddresses.USDC?.address) {
            addressFile.writeAddress('USDC', usdcAddress);
        }
    }
    const usdc = deployMockUSDC ? A('USDC') : usdcAddress;

    await deployProxy(
        'KSULocking',
        isLiteDeployment ? 'KSULockingLite' : 'KSULocking',
        deployOptions(deployerAddress, isLiteDeployment ? [] : [A('KasuController')]),
        isLiteDeployment ? undefined : [A('KSU'), usdc],
    );

    if (isLiteDeployment) {
        await deployProxy('KsuPrice', 'KsuPriceLite', deployOptions(adminAddress, []));
    } else {
        // Production price source: role-gated, bounded (never the test mock ManualKsuPrice). The first price is
        // set atomically in the proxy constructor (initializePrice).
        await deployProxy(
            'KsuPrice',
            'KsuPriceManual',
            {
                ...deployOptions(adminAddress, [A('KasuController')]),
                initializer: 'initializePrice',
            },
            [parseEther(ksuInitialPrice as string)],
        );
    }

    // Recompute the epoch start right before SystemVariables: refuse near a boundary, follow one that has passed.
    await boundaryCheck('deploy_1 (SystemVariables step)');
    {
        const b = await hre.ethers.provider.getBlock('latest');
        const fresh = resolveInitialEpochStart(chainConfig.initialEpochStartTimestamp, Number(b!.timestamp));
        if (fresh.timestamp !== epochStart.timestamp) {
            console.log(`epoch start moved to ${fresh.timestamp} (a boundary passed since the plan); using it`);
            systemVariablesSetup.initialEpochStartTimestamp = fresh.timestamp;
        }
    }

    console.log(
        deploySystemVariablesTestable
            ? 'Deploying SystemVariablesTestable...'
            : 'Deploying SystemVariables...',
    );
    await deployProxy(
        'SystemVariables',
        deploySystemVariablesTestable ? 'SystemVariablesTestable' : 'SystemVariables',
        deployOptions(deployerAddress, [A('KsuPrice'), A('KasuController')]),
        [systemVariablesSetup],
    );

    await deployProxy(
        'FixedTermDeposit',
        'FixedTermDeposit',
        deployOptions(deployerAddress, [A('SystemVariables')]),
        [A('LendingPoolManager'), A('ClearingCoordinator')],
    );

    await deployProxy(
        'UserLoyaltyRewards',
        isLiteDeployment ? 'UserLoyaltyRewardsLite' : 'UserLoyaltyRewards',
        deployOptions(
            deployerAddress,
            isLiteDeployment
                ? []
                : [A('KsuPrice'), A('KSU'), A('KasuController')],
        ),
        isLiteDeployment ? undefined : [A('UserManager'), true],
    );

    await deployProxy(
        'Swapper',
        'Swapper',
        deployOptions(deployerAddress, [A('KasuController')]),
    );

    await deployProxy(
        'LendingPoolManager',
        'LendingPoolManager',
        deployOptions(deployerAddress, [
            A('FixedTermDeposit'),
            usdc,
            A('KasuController'),
            wrappedNativeAddress,
            A('Swapper'),
        ]),
        [
            A('LendingPoolFactory'),
            A('KasuAllowList'),
            A('UserManager'),
            A('ClearingCoordinator'),
        ],
    );

    // The controller is initialized in its constructor with the LendingPoolManager as registry (it verifies the
    // manager has code and points back at this controller) and the factory's role. It is deployed after the
    // manager, whose implementation only needs the controller's predicted address.
    await deployProxy(
        'KasuController',
        'KasuController',
        deployOptions(deployerAddress, []),
        [
            adminAddress, // KASU_ADMIN (also grants ROLE_LENDING_POOL_FACTORY to factory)
            A('LendingPoolFactory'),
            A('LendingPoolManager'),
        ],
    );

    await deployProxy(
        'UserManager',
        isLiteDeployment ? 'UserManagerLite' : 'UserManager',
        deployOptions(deployerAddress, [
            A('SystemVariables'),
            A('KSULocking'),
            A('UserLoyaltyRewards'),
        ]),
        [A('LendingPoolManager')],
    );

    await deployProxy(
        'FeeManager',
        isLiteDeployment ? 'ProtocolFeeManagerLite' : 'FeeManager',
        deployOptions(deployerAddress, [
            usdc,
            A('SystemVariables'),
            A('KasuController'),
            A('KSULocking'),
            A('LendingPoolManager'),
        ]),
    );

    await deployProxy(
        'KasuAllowList',
        'KasuAllowList',
        deployOptions(deployerAddress, [A('KasuController')]),
        [A('LendingPoolManager'), nexeraIdSigner],
    );

    // clearing
    await deployProxy(
        'ClearingCoordinator',
        'ClearingCoordinator',
        deployOptions(adminAddress, [
            A('SystemVariables'),
            A('UserManager'),
            A('FixedTermDeposit'),
            A('LendingPoolManager'),
        ]),
    );

    await deployProxy(
        'AcceptedRequestsCalculation',
        'AcceptedRequestsCalculation',
        deployOptions(adminAddress, []),
    );

    // beacons (their implementations are not initializable; the factory initializes each pool atomically)
    await deployBeaconChecked(
        'LendingPool',
        deployOptions(
            deployerAddress,
            [
                A('SystemVariables'),
                A('LendingPoolManager'),
                A('ClearingCoordinator'),
                A('FeeManager'),
                A('FixedTermDeposit'),
                usdc,
            ],
            'beacon',
        ),
    );

    await deployBeaconChecked(
        'PendingPool',
        deployOptions(
            deployerAddress,
            [
                A('SystemVariables'),
                usdc,
                A('LendingPoolManager'),
                A('UserManager'),
                A('ClearingCoordinator'),
                A('AcceptedRequestsCalculation'),
                A('FixedTermDeposit'),
            ],
            'beacon',
        ),
    );

    await deployBeaconChecked(
        'LendingPoolTranche',
        deployOptions(
            deployerAddress,
            [
                A('UserManager'),
                A('FixedTermDeposit'),
                A('LendingPoolManager'),
                usdc,
            ],
            'beacon',
        ),
    );

    await deployProxy(
        'LendingPoolFactory',
        'LendingPoolFactory',
        deployOptions(deployerAddress, [
            A('PendingPool'),
            A('LendingPool'),
            A('LendingPoolTranche'),
            A('KasuController'),
            A('LendingPoolManager'),
            A('SystemVariables'),
        ]),
    );

    // KSULockBonus initializes atomically in the proxy constructor; its initializer accepts no other caller
    // except the proxy admin (through upgradeAndCall).
    if (!isLiteDeployment) {
        await deployProxy(
            'KSULockBonus',
            'KSULockBonus',
            {
                ...deployOptions(deployerAddress, []),
                initializer: 'initialize',
            },
            [A('KSULocking'), A('KSU')],
        );
    }

    await deployProxy(
        'KasuPoolExternalTVL',
        'KasuPoolExternalTVL',
        deployOptions(deployerAddress, [A('KasuController')]),
        [externalTVLBaseURI],
    );

    const ksuLocking = !isLiteDeployment
        ? KSULocking__factory.connect(A('KSULocking'), adminSigner)
        : undefined;
    const userLoyaltyRewards = !isLiteDeployment
        ? UserLoyaltyRewards__factory.connect(A('UserLoyaltyRewards'), adminSigner)
        : undefined;
    const feeManagerDeploymentAddress = A('FeeManager');
    const userManagerDeploymentAddress = A('UserManager');
    const ksuLockBonusDeploymentAddress = isLiteDeployment ? '' : A('KSULockBonus');

    // Every proxy is initialized by now. Fail the run (and say what) if the chain disagrees.
    if (isNewDeployment) {
        const addresses = addressFile.getContractAddresses();
        assertStateChecks(
            await checkDeploymentState({
                provider: hre.ethers.provider,
                networkName,
                mode: deploymentMode,
                addresses,
                expectedAdmins: [adminAddress],
                forbiddenAdmins:
                    deployerAddress.toLowerCase() === adminAddress.toLowerCase()
                        ? []
                        : [deployerAddress],
                wrappedNative: wrappedNativeAddress,
            }),
        );
        console.log('Deployment state verified: every proxy initialized, registry set, roles as expected');
    }

    // initial values
    if (
        isNewDeployment &&
        !isLiteDeployment &&
        ksuLocking &&
        userLoyaltyRewards
    ) {
        tx = await ksuLocking.setCanEmitFees(feeManagerDeploymentAddress, true);
        await tx.wait(1);

        tx = await ksuLocking.setCanSetFeeRecipient(
            userManagerDeploymentAddress,
            true,
        );
        await tx.wait(1);

        tx = await userLoyaltyRewards.setRewardRatesPerLoyaltyLevel([
            { loyaltyLevel: 1, epochRewardRate: 19164956034632 }, // 0.1% / 52.17857 epochs/years * 10^18
            { loyaltyLevel: 2, epochRewardRate: 38329912069265 }, // 0.2% / 52.17857 epochs/years * 10^18
        ]);
        await tx.wait(1);

        await addLockPeriods(ksuLocking, ksuLockBonusDeploymentAddress);
    }

    if (isNewDeployment) {
        writeDeploymentMeta(bookPath, {
            status: 'complete',
            deployer: deployerAddress,
            firstNonce: pendingNonce,
        });
        abortFreshDeployment = undefined;
    }

    // NOTE: Role grants and ownership transfers are NOT done here
    // Run deploy_2.ts after verifying the deployment is correct

    console.log();
    console.log('========================================');
    console.log('PHASE 1 COMPLETE');
    console.log('========================================');
    console.log();
    console.log('Contracts deployed and initialized.');
    console.log('Admin/Deployer still has full permissions.');
    console.log();
    console.log('Next steps:');
    console.log(
        '1. Verify deployment is correct (run smoke tests, check configs)',
    );
    console.log('2. Create lending pools if needed');
    console.log('3. Run deploy_2.ts to finalize permissions and ownership');
    console.log();
}

main().catch((error) => {
    console.error(error);
    abortFreshDeployment?.(error);
    process.exitCode = 1;
});
