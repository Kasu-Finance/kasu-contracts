/**
 * xdc-usdc: builds the 2026-11 upgrade batch (see buildUpgradeBatch.ts and docs/batch-2026-11/S-rollout.md).
 *
 *   npx hardhat --network xdc-usdc run scripts/rollout/buildXdcUsdcBatch.ts
 */
import { buildUpgradeBatch } from './buildUpgradeBatch';

buildUpgradeBatch('xdc-usdc').catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
