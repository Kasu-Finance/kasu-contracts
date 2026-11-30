/**
 * xdc: builds the 2026-11 upgrade batch (see buildUpgradeBatch.ts and docs/batch-2026-11/S-rollout.md).
 *
 *   npx hardhat --network xdc run scripts/rollout/buildXdcAuddBatch.ts
 */
import { buildUpgradeBatch } from './buildUpgradeBatch';

buildUpgradeBatch('xdc').catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
