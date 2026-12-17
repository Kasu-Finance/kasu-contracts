/**
 * base-usdt: builds an upgrade batch for the Base USDT stack, as buildBaseEurcBatch.ts does for Base EURC (empty until
 * the code moves past the deployed one).
 *
 *   npx hardhat --network base-usdt run scripts/rollout/buildBaseUsdtBatch.ts
 */
import { buildUpgradeBatch } from './buildUpgradeBatch';

buildUpgradeBatch('base-usdt').catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
