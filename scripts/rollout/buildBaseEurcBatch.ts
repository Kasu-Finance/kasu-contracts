/**
 * base-eurc: builds an upgrade batch for the Base EURC stack with the 2026-11 builder (see buildUpgradeBatch.ts and
 * docs/batch-2026-11/S-rollout.md). The stack was deployed at the 2026-11 code, so today this batch is empty; it exists
 * so the next upgrade cycle covers all four live deployments.
 *
 *   npx hardhat --network base-eurc run scripts/rollout/buildBaseEurcBatch.ts
 */
import { buildUpgradeBatch } from './buildUpgradeBatch';

buildUpgradeBatch('base-eurc').catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
