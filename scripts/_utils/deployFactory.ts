import { deploymentFileFactory } from './deploymentFileFactory';
import hre, { ethers, upgrades } from 'hardhat';
import { DeployProxyOptions } from '@openzeppelin/hardhat-upgrades/src/utils';
import { Signer } from 'ethers';

export function deployOptions(
    deployer: string,
    constructorArgs: unknown[],
    kind: 'transparent' | 'beacon' = 'transparent',
): DeployProxyOptions {
    return {
        initializer: false,
        initialOwner: deployer,
        constructorArgs: constructorArgs,
        redeployImplementation: 'onchange',
        verifySourceCode: false,
        kind: kind,
        unsafeAllow: ['constructor', 'state-variable-immutable', 'missing-initializer-call', 'missing-initializer'],
    };
}

async function verifyImplementation(
    address: string,
    constructorArgs: unknown[] | undefined,
) {
    try {
        await hre.run('verify:verify', {
            address,
            constructorArguments: constructorArgs ?? [],
        });
    } catch (e) {
        console.error(e);
    }
}

export async function deployFactory(
    addressFile: ReturnType<typeof deploymentFileFactory>,
    isNewDeployment: boolean,
    deployUpdates: boolean,
    verifySource: boolean,
    deployer: Signer,
) {
    return {
        /**
         * Deploys (or upgrades) a transparent proxy.
         * `initializerArgs`, when given, makes a new proxy run `initialize(...initializerArgs)` in its constructor,
         * so it never exists uninitialized (an open `initialize` could be front-run). Ignored on upgrades.
         */
        deployTransparentProxy: async (
            name: string,
            options: DeployProxyOptions,
            exportName?: string,
            initializerArgs?: unknown[],
            nonce?: number,
        ): Promise<string> => {
            const implementation = await ethers.getContractFactory(
                name,
                deployer,
            );

            exportName = exportName ? exportName : name;

            let proxyAddress = '';
            let deployedImplementationAddress = '';

            if (isNewDeployment) {
                console.log(`Deploying ${name} contract`);
                // `nonce` pins the deployer nonce of the implementation transaction (nonce) and of the proxy
                // transaction (nonce + 1): a stray transaction makes the send fail ("nonce too low") before
                // anything is deployed at an unplanned address. Without `nonce` a new deployment still always
                // sends its own implementation transaction (never reuses one from a manifest).
                if (nonce !== undefined) {
                    await upgrades.deployImplementation(implementation, {
                        ...options,
                        redeployImplementation: 'always',
                        txOverrides: { nonce },
                    });
                }
                const proxyOptions: DeployProxyOptions = {
                    ...options,
                    redeployImplementation: nonce !== undefined ? 'onchange' : 'always',
                    ...(nonce !== undefined ? { txOverrides: { nonce: nonce + 1 } } : {}),
                };
                // initializerArgs: the proxy constructor runs the initializer atomically (no front-running window).
                // The initializer defaults to `initialize`; a caller may name another one in `options.initializer`.
                const proxy = initializerArgs
                    ? await upgrades.deployProxy(implementation, initializerArgs, {
                          ...proxyOptions,
                          initializer:
                              typeof options.initializer === 'string'
                                  ? options.initializer
                                  : 'initialize',
                      })
                    : await upgrades.deployProxy(implementation, proxyOptions);
                await proxy.waitForDeployment();

                proxyAddress = await proxy.getAddress();

                deployedImplementationAddress =
                    await upgrades.erc1967.getImplementationAddress(
                        proxyAddress,
                    );

                addressFile.writeAddressProxy(
                    exportName,
                    proxyAddress,
                    deployedImplementationAddress,
                    'TransparentProxy',
                );

                if (verifySource && deployedImplementationAddress) {
                    await verifyImplementation(
                        deployedImplementationAddress,
                        options.constructorArgs,
                    );
                }
            }

            if (!isNewDeployment && deployUpdates) {
                console.log(`Checking to update ${name} contract`);
                proxyAddress = addressFile.getContractAddress(exportName);

                const newImplementationAddress = (await upgrades.prepareUpgrade(
                    proxyAddress,
                    implementation,
                    options,
                )).toString();

                deployedImplementationAddress =
                    await upgrades.erc1967.getImplementationAddress(
                        proxyAddress,
                    );

                if (
                    newImplementationAddress !== deployedImplementationAddress
                ) {
                    console.log('Performing upgrade');
                    const proxy = await upgrades.upgradeProxy(
                        proxyAddress,
                        implementation,
                        options,
                    );
                    await proxy.waitForDeployment();

                    deployedImplementationAddress =
                        await upgrades.erc1967.getImplementationAddress(
                            proxyAddress,
                        );
                }

                const implementationToWrite =
                    deployedImplementationAddress || newImplementationAddress;
                addressFile.writeAddressProxy(
                    exportName,
                    proxyAddress,
                    implementationToWrite,
                    'TransparentProxy',
                );

                if (verifySource && implementationToWrite) {
                    await verifyImplementation(
                        implementationToWrite,
                        options.constructorArgs,
                    );
                }
            }

            return proxyAddress;
        },

        deployBeacon: async (
            name: string,
            options: DeployProxyOptions,
            exportName?: string,
            nonce?: number,
        ): Promise<string> => {
            const implementation = await ethers.getContractFactory(
                name,
                deployer,
            );

            exportName = exportName ? exportName : name;

            let beaconAddress = '';
            let deployedImplementationAddress = '';

            if (isNewDeployment) {
                console.log(`Deploying ${name} contract`);
                if (nonce !== undefined) {
                    await upgrades.deployImplementation(implementation, {
                        ...options,
                        redeployImplementation: 'always',
                        txOverrides: { nonce },
                    });
                }
                const beacon = await upgrades.deployBeacon(implementation, {
                    ...options,
                    redeployImplementation: nonce !== undefined ? 'onchange' : 'always',
                    ...(nonce !== undefined ? { txOverrides: { nonce: nonce + 1 } } : {}),
                });
                await beacon.waitForDeployment();

                beaconAddress = await beacon.getAddress();

                deployedImplementationAddress =
                    await upgrades.beacon.getImplementationAddress(
                        beaconAddress,
                    );

                addressFile.writeAddressProxy(
                    exportName,
                    beaconAddress,
                    deployedImplementationAddress,
                    'BeaconProxy',
                );

                if (verifySource && deployedImplementationAddress) {
                    await verifyImplementation(
                        deployedImplementationAddress,
                        options.constructorArgs,
                    );
                }
            }

            if (!isNewDeployment && deployUpdates) {
                console.log(`Checking to update ${name} contract`);
                beaconAddress = addressFile.getContractAddress(exportName);

                const newImplementationAddress = (await upgrades.prepareUpgrade(
                    beaconAddress,
                    implementation,
                    options,
                )).toString();

                deployedImplementationAddress =
                    await upgrades.beacon.getImplementationAddress(
                        beaconAddress,
                    );

                if (
                    newImplementationAddress !== deployedImplementationAddress
                ) {
                    console.log('Performing upgrade');

                    const proxy = await upgrades.upgradeBeacon(
                        beaconAddress,
                        implementation,
                        options,
                    );
                    beaconAddress = await proxy.getAddress();

                    deployedImplementationAddress =
                        await upgrades.beacon.getImplementationAddress(
                            beaconAddress,
                        );
                }

                const implementationToWrite =
                    deployedImplementationAddress || newImplementationAddress;
                addressFile.writeAddressProxy(
                    exportName,
                    beaconAddress,
                    implementationToWrite,
                    'BeaconProxy',
                );

                if (verifySource && implementationToWrite) {
                    await verifyImplementation(
                        implementationToWrite,
                        options.constructorArgs,
                    );
                }
            }

            return beaconAddress;
        },
    };
}
