/**
 * Is this RPC good enough for the real run of base-eurc or base-usdt? Run it days before. Reads only, needs no key and no
 * deployment: it reads against the live Base USDC contracts.
 *
 *   npx hardhat --network base-usdt run scripts/smokeTests/checkRpc.ts
 *
 * Prints the host (never the full URL), chain id, block age, and what eth_getLogs allows: blocks per request, how far back,
 * and whether events really come back. The pool check and the explorer verification need that history; a node without it
 * fails here (exit 1) instead of on the day. LOG_CHUNK: first window to try (default 10000).
 */
import hre from 'hardhat';
import { CHAIN_CONFIGS } from '../_config/chains';
import { acceptedWindow, LogProvider, MAX_REQUESTS, NotEnoughHistory } from '../_utils/eventLogs';
import { getDeploymentFilePath } from '../_utils/deploymentFileFactory';
import { readAddressBook } from '../_utils/deploymentRecovery';

/** The pool check reads everything since the deployment, and pools may come weeks later. */
export const HISTORY_DAYS = 30;
const BLOCKS_PER_DAY = 43_200; // Base: one block every 2 s

export type RpcReader = LogProvider<unknown> & {
    getNetwork(): Promise<{ chainId: bigint }>;
    getBlock(tag: 'latest'): Promise<{ number: number; timestamp: number } | null>;
};

/** Throws when the RPC is not good enough; returns the lines to print. */
export async function checkRpc(
    provider: RpcReader,
    i: { host: string; chainId: number; controller: string; busyToken: string; nowSeconds: number; chunk?: number; sleep?: (ms: number) => Promise<unknown> },
    print: (line: string) => void,
): Promise<void> {
    print(`host:          ${i.host}`);
    const { chainId } = await provider.getNetwork();
    print(`chain id:      ${chainId}`);
    if (Number(chainId) !== i.chainId) throw new Error(`expected chain ${i.chainId}`);
    const block = await provider.getBlock('latest');
    if (!block) throw new Error('the node has no latest block');
    print(`latest block:  ${block.number}, ${Math.round(i.nowSeconds - block.timestamp)} s old`);

    const filter = { address: i.controller };
    const window = await acceptedWindow(provider, filter, block.number - 5, i.chunk, i.sleep); // 5: nodes behind one URL differ
    print(`eth_getLogs:   works, ${window} blocks per request (on the Base USDC KasuController ${i.controller})`);

    // every Base block moves USDC: a node that answers with an empty list here leaves events out without saying so
    const span = Math.min(window, 5);
    const events = await provider.getLogs({ address: i.busyToken, fromBlock: block.number - 4 - span, toBlock: block.number - 5 });
    if (events.length === 0) throw new NotEnoughHistory('it answers eth_getLogs with an empty list where there are events.');
    print(`events:        ${events.length} from the USDC token in ${span} block(s), so an empty answer can be trusted`);

    const oldest = block.number - HISTORY_DAYS * BLOCKS_PER_DAY;
    await acceptedWindow(provider, filter, oldest, window, i.sleep);
    const requests = Math.ceil((HISTORY_DAYS * BLOCKS_PER_DAY) / window);
    print(`history:       ${HISTORY_DAYS} days back is served (${requests} requests to read it all)`);
    if (requests > MAX_REQUESTS) throw new NotEnoughHistory(`at ${window} blocks per request, ${HISTORY_DAYS} days take ${requests} requests (limit ${MAX_REQUESTS}).`);
}

async function main() {
    const network = hre.network.name;
    const config = CHAIN_CONFIGS[network];
    const reference = config?.epochReferenceNetwork;
    if (!config?.expectedDeployer || !reference) throw new Error('run with --network base-eurc or base-usdt');
    const controller = readAddressBook(getDeploymentFilePath(reference).filePath)?.KasuController?.address;
    if (!controller) throw new Error(`no KasuController in the ${reference} address book`);
    console.log(`\nRPC CHECK for ${network}, reads only`);
    await checkRpc(
        hre.ethers.provider,
        {
            host: new URL((hre.network.config as { url: string }).url).host,
            chainId: config.chainId,
            controller,
            busyToken: CHAIN_CONFIGS[reference].usdcAddress,
            nowSeconds: Date.now() / 1000,
        },
        (line) => console.log(`  ${line}`),
    );
    console.log('\nRPC CHECK PASSED');
}

if (require.main === module) {
    main().catch((e) => {
        console.error(`\nRPC CHECK FAILED: ${e instanceof NotEnoughHistory ? e.message : e?.message ?? e}`);
        process.exitCode = 1;
    });
}
