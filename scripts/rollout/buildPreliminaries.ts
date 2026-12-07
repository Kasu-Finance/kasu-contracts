/**
 * Base preliminaries of the 2026-11 upgrade batch: small Safe batches that are NOT part of the upgrade batch and run
 * before it, in this order (see docs/batch-2026-11/S-rollout.md):
 *
 *   1. force-cancel  Pool Manager Safe: forceCancelWithdrawalRequest for the stale request(s) (whenNotPaused, so it
 *                    must execute before the pause). Input: FORCE_CANCEL=pool:wNftId[,pool:wNftId...]
 *   2. pause         Kasu Safe: KasuController.pause(). Stops new locks and deposits between the builder's snapshot
 *                    and the batch. The batch's guard refuses to run on Base unless the system is paused.
 *   3. lock-scan     Informational, no transaction: lists the open locks on the old KSU token, so the owner can see
 *                    and announce them. Not an input and not needed for safety: the switch makes every open lock a
 *                    legacy lock, paid out to its owner only in the old token (S-lockswitch).
 *
 *   Optional, at any time before the batch (any order relative to the steps above):
 *   stop-rewards     Kasu Safe: UserLoyaltyRewards.setDoEmitRewards(false). Stops new loyalty credits on the live
 *                    implementation. Not needed for safety (the new implementation never pays a credit made before
 *                    the batch); it keeps those credits from growing. Rewards then stay off until the Kasu Safe calls
 *                    setDoEmitRewards(true), and after the batch the user manager path also needs the epoch caps.
 *
 *   PRELIMINARY=<force-cancel|lock-scan|pause|stop-rewards> npx hardhat --network base run scripts/rollout/buildPreliminaries.ts
 */
import hre from 'hardhat';
import { getChainConfig } from '../_config/chains';
import { fail } from '../recovery/k1/chainReads';
import {
    bookAddress,
    deploymentAddresses,
    jsonWithBigints,
    loadBook,
    scanOldTokenLocks,
    writeOut,
} from './chainState';
import {
    parseForceCancels,
    POOL_ROLES,
    preliminaryBatchJson,
} from './upgradeBatchLib';

async function main() {
    const { ethers } = hre;
    const network = hre.network.name;
    if (network !== 'base') fail('the preliminaries are Base-only');
    const chain = getChainConfig(network);
    const provider = ethers.provider;
    const chainId = (await provider.getNetwork()).chainId;
    if (Number(chainId) !== chain.chainId)
        fail(`connected to chain ${chainId}, expected ${chain.chainId}`);
    const book = loadBook(network);
    const addresses = deploymentAddresses(book, 'full');
    const block = await provider.getBlockNumber();
    // createdAt from the block, so two runs at one block write byte-identical files
    const createdAt = (await provider.getBlock(block))!.timestamp * 1000;
    const controller = new ethers.Contract(
        addresses.controller,
        [
            'function paused() view returns (bool)',
            'function hasLendingPoolRole(address,bytes32,address) view returns (bool)',
        ],
        provider,
    );
    const which =
        process.env.PRELIMINARY ??
        fail(
            'PRELIMINARY not set: force-cancel, lock-scan, pause or stop-rewards',
        );

    if (which === 'force-cancel') {
        if (await controller.paused())
            fail(
                'the system is paused: force-cancel must execute before the pause',
            );
        const entries = parseForceCancels(
            process.env.FORCE_CANCEL ?? fail('FORCE_CANCEL not set'),
        );
        const safe = chain.poolManagerMultisig;
        const lpm = new ethers.Contract(
            addresses.lendingPoolManager,
            ['function isLendingPool(address) view returns (bool)'],
            provider,
        );
        for (const e of entries) {
            if (!(await lpm.isLendingPool(e.lendingPool)))
                fail(`${e.lendingPool} is not a lending pool`);
            if (
                !(await controller.hasLendingPoolRole(
                    e.lendingPool,
                    POOL_ROLES.ROLE_POOL_MANAGER,
                    safe,
                ))
            )
                fail(
                    `the Pool Manager Safe has no ROLE_POOL_MANAGER on ${e.lendingPool}`,
                );
            const pendingPool: string = await new ethers.Contract(
                e.lendingPool,
                ['function pendingPool() view returns (address)'],
                provider,
            ).pendingPool();
            // the request must still exist (ownerOf reverts for a burned wNFT)
            await new ethers.Contract(
                pendingPool,
                ['function ownerOf(uint256) view returns (address)'],
                provider,
            ).ownerOf(e.wNftId);
        }
        const file = writeOut(
            'base-force-cancel.safe.json',
            JSON.stringify(
                preliminaryBatchJson({
                    chainId,
                    safe,
                    name: 'Base: force-cancel stale withdrawal request(s) before the 2026-11 upgrade',
                    description: `${entries.length} call(s), built at block ${block}. Execute before the pause.`,
                    calls: entries.map((e) => ({
                        to: addresses.lendingPoolManager,
                        call: 'forceCancelWithdrawalRequest' as const,
                        args: [e.lendingPool, e.wNftId],
                    })),
                    createdAt,
                }),
                null,
                2,
            ),
        );
        console.log(`wrote ${file} for the Pool Manager Safe`);
    } else if (which === 'lock-scan') {
        const locks = await scanOldTokenLocks(
            addresses.ksuLocking!,
            Number(book.startBlock ?? 0),
            block,
        );
        const file = writeOut(
            'base-old-token-locks.json',
            jsonWithBigints({ block, locks }),
        );
        console.log(
            `${locks.length} open lock(s) on the old token at block ${block}; wrote ${file}`,
        );
    } else if (which === 'pause') {
        if (await controller.paused()) fail('already paused');
        const file = writeOut(
            'base-pause.safe.json',
            JSON.stringify(
                preliminaryBatchJson({
                    chainId,
                    safe: chain.kasuMultisig,
                    name: 'Base: pause before the 2026-11 upgrade',
                    description:
                        'KasuController.pause(). Execute after the force-cancel and outside a clearing window; then build ' +
                        'the upgrade batch from the paused state.',
                    calls: [
                        {
                            to: bookAddress(book, 'KasuController'),
                            call: 'pause',
                            args: [],
                        },
                    ],
                    createdAt,
                }),
                null,
                2,
            ),
        );
        console.log(`wrote ${file} for the Kasu Safe`);
    } else if (which === 'stop-rewards') {
        const rewards = new ethers.Contract(
            addresses.userLoyaltyRewards,
            ['function doEmitRewards() view returns (bool)'],
            provider,
        );
        if (!(await rewards.doEmitRewards()))
            fail('loyalty rewards are already stopped');
        const file = writeOut(
            'base-stop-rewards.safe.json',
            JSON.stringify(
                preliminaryBatchJson({
                    chainId,
                    safe: chain.kasuMultisig,
                    name: 'Base: stop loyalty reward credits before the 2026-11 upgrade',
                    description:
                        'UserLoyaltyRewards.setDoEmitRewards(false). Optional; any time before the batch. Re-enabling ' +
                        'takes setDoEmitRewards(true) from the Kasu Safe (and, after the batch, non-zero epoch reward caps).',
                    calls: [
                        {
                            to: addresses.userLoyaltyRewards,
                            call: 'setDoEmitRewards',
                            args: [false],
                        },
                    ],
                    createdAt,
                }),
                null,
                2,
            ),
        );
        console.log(`wrote ${file} for the Kasu Safe`);
    } else fail(`unknown PRELIMINARY ${which}`);
}

main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
