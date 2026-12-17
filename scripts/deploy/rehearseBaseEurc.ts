/**
 * Fork rehearsal of the Base EURC deployment alone (runbook ops/plans/eurc-chain-runbook.md); see rehearseStack.ts.
 *
 *   ROLLOUT_FORK_SOURCE_URL=https://mainnet.base.org \
 *     npx ts-node --transpile-only scripts/deploy/rehearseBaseEurc.ts 0x<deployer>
 */
import { rehearse } from './rehearseStack';

rehearse(process.argv[2], ['base-eurc']).catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
