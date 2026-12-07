/**
 * base: builds the 2026-11 upgrade batch (see buildUpgradeBatch.ts and docs/batch-2026-11/S-rollout.md).
 *
 *   npx hardhat --network base run scripts/rollout/buildBaseBatch.ts
 */
import { buildUpgradeBatch } from './buildUpgradeBatch';

buildUpgradeBatch('base').catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
