/**
 * Owner check after the 2026-12-10 env-loading fix. For each network, prints the deployer/admin ADDRESSES (never keys)
 * that getAccounts resolved before the fix (first env file wins) and resolves now (own file only), and flags any
 * difference. Reads scripts/_env/ locally; sends nothing; no RPC.
 *
 *   npx ts-node --transpile-only scripts/admin/compareSignerResolution.ts
 */
import { computeAddress } from 'ethers';
import { legacySignerKeys, networkSignerKeys } from '../_utils/networkEnv';

const NETWORKS = ['base', 'xdc', 'xdc-usdc', 'plume', 'base-eurc', 'base-usdt'];

function addr(key: string): string {
    if (!key) return '(none)';
    try {
        return computeAddress(key.startsWith('0x') ? key : `0x${key}`);
    } catch {
        return '(not a valid key)';
    }
}

let changed = 0;
for (const n of NETWORKS) {
    const before = legacySignerKeys(n, undefined, process.env);
    const now = networkSignerKeys(n);
    for (const v of ['DEPLOYER_KEY', 'ADMIN_KEY'] as const) {
        const a = addr(before[v]);
        const b = addr(now[v]);
        const same = a === b;
        if (!same) changed++;
        console.log(`${same ? 'same   ' : 'CHANGED'} ${n.padEnd(10)} ${v.padEnd(13)} before ${a.padEnd(42)} now ${b}`);
    }
}
console.log(changed === 0 ? '\nNo network changes signer.' : `\n${changed} signer(s) differ: review before running any script on those networks.`);
