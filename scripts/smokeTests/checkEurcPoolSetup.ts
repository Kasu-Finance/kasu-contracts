/**
 * Base EURC entry of checkPoolSetup.ts (runbook ops/plans/eurc-chain-runbook.md §3); refuses any other network.
 *
 *   EURC_POOL_PLAN=<plan.json> npx hardhat --network base-eurc run scripts/smokeTests/checkEurcPoolSetup.ts
 */
import { checkPoolSetup } from './checkPoolSetup';

checkPoolSetup('base-eurc').catch((e) => {
    console.error(e);
    process.exitCode = 1;
});
