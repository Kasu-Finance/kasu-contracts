/**
 * Base EURC entry of buildPoolBatch.ts (runbook ops/plans/eurc-chain-runbook.md §3); refuses any other network.
 *
 *   EURC_POOL_PLAN=<plan.json> BATCH=A npx hardhat --network base-eurc run scripts/deploy/buildBaseEurcPoolBatch.ts
 */
import { buildPoolBatch } from './buildPoolBatch';

buildPoolBatch('base-eurc').catch((e) => {
    console.error(e);
    process.exitCode = 1;
});
