/**
 * Are the two RPCs good enough for the real run of base-eurc or base-usdt? The network's own (BASE_RPC_URL) and the second
 * one of the pool check (BASE_CHECK_RPC_URL, scripts/_utils/secondSource.ts). Run it days before. Reads only, needs no key
 * and no deployment: it reads against the live Base USDC contracts.
 *
 *   npx hardhat --network base-usdt run scripts/smokeTests/checkRpc.ts
 *
 * Prints for each the host (never the full URL), chain id, block age, and what eth_getLogs allows: blocks per request, how
 * far back, and whether events really come back, now and at the oldest block; then whether both give the same events. The
 * pool check and the explorer verification need that history; a node without it fails here (exit 1) instead of on the day.
 * LOG_CHUNK: first window to try (default 10000).
 */
import hre from 'hardhat';
import { CHAIN_CONFIGS } from '../_config/chains';
import { acceptedWindow, logChunk, MAX_REQUESTS, NotEnoughHistory } from '../_utils/eventLogs';
import { assertSameBlock, assertSameEvents, ChainReader, HttpReader, openSecondSource } from '../_utils/secondSource';
import { rpcHost } from '../_config/lockedRpc';
import { getDeploymentFilePath } from '../_utils/deploymentFileFactory';
import { readAddressBook } from '../_utils/deploymentRecovery';

/** The pool check reads everything since the deployment, and pools may come weeks later. */
export const HISTORY_DAYS = 30;
const BLOCKS_PER_DAY = 43_200; // Base: one block every 2 s

export type RpcReader = ChainReader & {
    getNetwork(): Promise<{ chainId: bigint }>;
    getBlock(tag: 'latest'): Promise<{ number: number; timestamp: number } | null>;
};

/** Events of the USDC token in the (at most) 5 blocks up to `to`. Every Base block moves USDC, so there must be some. */
async function busyEvents(provider: ChainReader, token: string, to: number, window = 5) {
    const events = await provider.getLogs({ address: token, fromBlock: to - Math.min(window, 5) + 1, toBlock: to });
    if (events.length === 0) throw new NotEnoughHistory(`it answers eth_getLogs with an empty list at block ${to}, where there are events.`);
    return events;
}

/** Both RPCs give the same USDC events, now and `HISTORY_DAYS` ago. */
export async function checkAgreement(first: ChainReader, second: ChainReader, token: string, head: number, sleep?: (ms: number) => Promise<unknown>): Promise<void> {
    await assertSameBlock(first, second, head, sleep);
    for (const to of [head, head - HISTORY_DAYS * BLOCKS_PER_DAY]) assertSameEvents(await busyEvents(first, token, to), await busyEvents(second, token, to));
}

/** Prints what the RPC can do; throws when it is not good enough. */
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

    const oldest = block.number - HISTORY_DAYS * BLOCKS_PER_DAY;
    const now = await busyEvents(provider, i.busyToken, block.number - 5, window);
    await acceptedWindow(provider, filter, oldest, window, i.sleep);
    const then = await busyEvents(provider, i.busyToken, oldest, window);
    print(`events:        come back: ${now.length} of the USDC token now, ${then.length} at block ${oldest}`);
    const requests = Math.ceil((HISTORY_DAYS * BLOCKS_PER_DAY) / window);
    print(`history:       ${HISTORY_DAYS} days back is served (${requests} requests to read it all)`);
    if (requests > MAX_REQUESTS) throw new NotEnoughHistory(`at ${window} blocks per request, ${HISTORY_DAYS} days take ${requests} requests (limit ${MAX_REQUESTS}).`, undefined, window < (i.chunk ?? logChunk()));
}

async function main() {
    const network = hre.network.name;
    const config = CHAIN_CONFIGS[network];
    const reference = config?.epochReferenceNetwork;
    if (!config?.expectedDeployer || !reference) throw new Error('run with --network base-eurc or base-usdt');
    const controller = readAddressBook(getDeploymentFilePath(reference).filePath)?.KasuController?.address;
    if (!controller) throw new Error(`no KasuController in the ${reference} address book`);
    if (process.env.FORK_DEPLOYER) throw new Error('this checks the RPCs of the real run: unset FORK_DEPLOYER');
    console.log(`\nRPC CHECK for ${network}, reads only`);
    const url = (hre.network.config as { url: string }).url;
    const first: RpcReader = {
        request: (a) => hre.network.provider.request(a),
        getLogs: (f) => hre.ethers.provider.getLogs(f),
        getNetwork: () => hre.ethers.provider.getNetwork(),
        getBlock: (tag) => hre.ethers.provider.getBlock(tag),
    };
    let secondHost = '';
    const busyToken = CHAIN_CONFIGS[reference].usdcAddress;
    const check = (title: string, provider: RpcReader, host: string) => {
        console.log(`\n${title}`);
        return checkRpc(provider, { host, chainId: config.chainId, controller, busyToken, nowSeconds: Date.now() / 1000 }, (line) => console.log(`  ${line}`));
    };
    const second = await openSecondSource(network, url, first, (u) => {
        secondHost = rpcHost(u);
        return new HttpReader(u);
    });
    await check('1. the network RPC (BASE_RPC_URL)', first, rpcHost(url));
    await check('2. the second RPC of the pool check (BASE_CHECK_RPC_URL)', second!, secondHost);
    await checkAgreement(first, second!, busyToken, (await first.getBlock('latest'))!.number - 5);
    console.log('\nBoth return the same events, now and at the oldest block.');
    console.log('\nRPC CHECK PASSED');
}

if (require.main === module) {
    main().catch((e) => {
        console.error(`\nRPC CHECK FAILED: ${e instanceof NotEnoughHistory ? e.message : e?.message ?? e}`);
        process.exitCode = 1;
    });
}
