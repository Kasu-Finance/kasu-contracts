/**
 * Fork rehearsal only: executes a Safe Transaction Builder file call by call from its Safe, impersonated by the local
 * fork node. Refused unless the network URL is 127.0.0.1 or localhost.
 *
 *   BATCH_FILE=<file.json> npx hardhat --network base-eurc run scripts/deploy/forkExecuteSafeBatch.ts
 */
import fs from 'fs';
import hre from 'hardhat';
import { JsonRpcProvider, getAddress } from 'ethers';

async function main() {
    const url = (hre.network.config as { url?: string }).url ?? '';
    const host = url ? new URL(url).hostname : '';
    if (host !== '127.0.0.1' && host !== 'localhost') throw new Error('fork only: the network URL is not local');
    const file = process.env.BATCH_FILE ?? '';
    const batch = JSON.parse(fs.readFileSync(file, 'utf-8'));
    const safe = getAddress(batch.meta.createdFromSafeAddress);
    const provider = new JsonRpcProvider(url, undefined, { staticNetwork: true });
    await provider.send('anvil_impersonateAccount', [safe]);
    await provider.send('anvil_setBalance', [safe, '0x8AC7230489E80000']);
    const signer = await provider.getSigner(safe);
    console.log(`executing ${batch.transactions.length} call(s) of ${file} from ${safe}`);
    for (const [i, t] of batch.transactions.entries()) {
        const tx = await signer.sendTransaction({ to: t.to, data: t.data, value: 0n });
        const r = await tx.wait(1);
        if (!r || r.status !== 1) throw new Error(`call ${i} to ${t.to} failed`);
        console.log(`  ${i}: ${t.to} ok`);
    }
}

main().catch((e) => {
    console.error(e);
    process.exitCode = 1;
});
