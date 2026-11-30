/**
 * Local-fork helpers shared by the rehearsals (`rehearseUpgradeBatch.ts`, `rehearsePriceFix.ts`): start a silent anvil
 * fork, run a script, impersonate, and execute a Safe transaction through the real Safe exactly as the signers will
 * (a MultiSend batch as a DELEGATECALL; `approveHash` by `threshold` owners, `execTransaction`).
 */
import { ChildProcess, spawn, spawnSync } from 'child_process';
import path from 'path';
import { Interface, JsonRpcProvider, keccak256 } from 'ethers';
import {
    approvedHashSignatures,
    GAS_REFUSAL_PERCENT,
    gasRefusal,
    chooseMultiSendCallOnly,
    MULTISEND_CALL_ONLY,
    multiSendCalldata,
    multiSendPayload,
    safeTxHash,
    TX_GAS_CAP,
} from './upgradeBatchLib';

export const ROOT = path.resolve(__dirname, '..', '..');
export const PORT = Number(process.env.ROLLOUT_FORK_PORT ?? 8547);
export const LOCAL = `http://127.0.0.1:${PORT}`;
export const ANVIL_ACCOUNT_0 = '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266';

export function fail(message: string): never {
    throw new Error(message);
}

export function run(
    cmd: string,
    args: string[],
    env: NodeJS.ProcessEnv,
    label: string,
) {
    console.log(`\n=== ${label}`);
    const r = spawnSync(cmd, args, { cwd: ROOT, env, stdio: 'inherit' });
    if (r.status !== 0) fail(`${label} failed (exit ${r.status})`);
}

export async function waitForNode(provider: JsonRpcProvider) {
    for (let i = 0; i < 120; ++i) {
        try {
            await provider.getBlockNumber();
            return;
        } catch {
            await new Promise((r) => setTimeout(r, 500));
        }
    }
    fail('anvil did not start');
}

export async function sendAs(
    provider: JsonRpcProvider,
    from: string,
    txs: { to: string; data: string }[],
    label: string,
) {
    await provider.send('anvil_impersonateAccount', [from]);
    await provider.send('anvil_setBalance', [from, '0x56BC75E2D63100000']);
    let gas = 0n;
    for (const [i, tx] of txs.entries()) {
        const hash: string = await provider.send('eth_sendTransaction', [
            { from, to: tx.to, data: tx.data, value: '0x0' },
        ]);
        const receipt = await provider.waitForTransaction(hash);
        if (!receipt || receipt.status !== 1)
            fail(`${label}: call ${i + 1} to ${tx.to} reverted`);
        gas += receipt.gasUsed;
    }
    await provider.send('anvil_stopImpersonatingAccount', [from]);
    return gas;
}

export const SAFE_ABI = [
    'function VERSION() view returns (string)',
    'function getOwners() view returns (address[])',
    'function getThreshold() view returns (uint256)',
    'function nonce() view returns (uint256)',
    'function getTransactionHash(address to,uint256 value,bytes data,uint8 operation,uint256 safeTxGas,uint256 baseGas,uint256 gasPrice,address gasToken,address refundReceiver,uint256 _nonce) view returns (bytes32)',
    'function approveHash(bytes32 hashToApprove)',
    'function execTransaction(address to,uint256 value,bytes data,uint8 operation,uint256 safeTxGas,uint256 baseGas,uint256 gasPrice,address gasToken,address payable refundReceiver,bytes signatures) payable returns (bool)',
    'event ExecutionSuccess(bytes32 txHash, uint256 payment)',
    'event ExecutionFailure(bytes32 txHash, uint256 payment)',
];
const ZERO = '0x0000000000000000000000000000000000000000';

/** Gas of every Safe transaction executed on the fork in this process, in order (written out by the rehearsals). */
export const gasRecord: {
    label: string;
    used: string;
    estimate: string;
    limit: string;
    threshold: string;
}[] = [];

/**
 * Runs a Safe Transaction Builder batch through the real Safe on the fork, exactly as the signers will: one
 * `execTransaction` DELEGATECALL to MultiSendCallOnly with the Transaction Builder's payload. Returns the gas used.
 */
export async function execViaSafe(
    provider: JsonRpcProvider,
    safe: string,
    txs: { to: string; value: string; data: string }[],
    label: string,
    expected?: { safeTxHash: string; nonce: string | number | bigint },
): Promise<bigint> {
    const version = (await safeCall(provider, safe, 'VERSION'))[0] as string;
    const override = process.env.ROLLOUT_MULTISEND_CALL_ONLY;
    const candidates = override
        ? [override]
        : MULTISEND_CALL_ONLY[version] ?? [];
    const chosen = chooseMultiSendCallOnly(
        version,
        await Promise.all(
            candidates.map(async (address) => ({
                address,
                code: await provider.getCode(address),
            })),
        ),
        (await provider.getNetwork()).chainId,
    );
    if (chosen.error) fail(`${label}: ${chosen.error}`);
    const multiSend = chosen.address!;
    const payload = multiSendPayload(txs);
    console.log(`${label}: MultiSend payload keccak ${keccak256(payload)}`);
    return execSafeTx(
        provider,
        safe,
        { to: multiSend, data: multiSendCalldata(payload), operation: 1 },
        label,
        expected,
    );
}

async function safeCall(
    provider: JsonRpcProvider,
    safe: string,
    fn: string,
    args: unknown[] = [],
) {
    const iface = new Interface(SAFE_ABI);
    return iface.decodeFunctionResult(
        fn,
        await provider.call({
            to: safe,
            data: iface.encodeFunctionData(fn, args),
        }),
    );
}

/** `getTransactionHash` against our derivation, `approveHash` by `threshold` owners, `execTransaction`, `ExecutionSuccess`. */
async function execSafeTx(
    provider: JsonRpcProvider,
    safe: string,
    tx: { to: string; data: string; operation: 0 | 1 },
    label: string,
    expected?: { safeTxHash: string; nonce: string | number | bigint },
): Promise<bigint> {
    const iface = new Interface(SAFE_ABI);
    const call = (fn: string, args: unknown[] = []) =>
        safeCall(provider, safe, fn, args);
    const version = (await call('VERSION'))[0] as string;
    const owners = [...((await call('getOwners'))[0] as string[])];
    const threshold = Number((await call('getThreshold'))[0]);
    const nonce = BigInt((await call('nonce'))[0]);
    const chainId = BigInt(await provider.send('eth_chainId', []));
    const args = [tx.to, 0, tx.data, tx.operation, 0, 0, 0, ZERO, ZERO];
    const hash = (
        await call('getTransactionHash', [...args, nonce])
    )[0] as string;
    if (
        hash !==
        safeTxHash({
            chainId,
            safe,
            to: tx.to,
            data: tx.data,
            nonce,
            operation: tx.operation,
        })
    )
        fail(
            `${label}: the Safe's getTransactionHash differs from the builder's derivation`,
        );
    if (!expected)
        console.log(
            `${label}: no printed safeTxHash to compare (preliminary or no signing info)`,
        );
    else if (BigInt(expected.nonce) !== nonce)
        console.log(
            `${label}: printed safeTxHash is for nonce ${expected.nonce}, the fork is at ${nonce}: not compared ` +
                '(the derivation is still checked against getTransactionHash)',
        );
    else if (expected.safeTxHash !== hash)
        fail(
            `${label}: safeTxHash ${hash} differs from the builder's ${expected.safeTxHash}`,
        );
    console.log(
        `${label}: Safe ${version}, nonce ${nonce}, operation ${tx.operation}, to ${tx.to}, safeTxHash ${hash}`,
    );

    const signers = owners.slice(0, threshold);
    for (const o of signers) {
        await provider.send('anvil_impersonateAccount', [o]);
        await provider.send('anvil_setBalance', [o, '0x56BC75E2D63100000']);
        const h: string = await provider.send('eth_sendTransaction', [
            {
                from: o,
                to: safe,
                data: iface.encodeFunctionData('approveHash', [hash]),
            },
        ]);
        if ((await provider.waitForTransaction(h))!.status !== 1)
            fail(`${label}: approveHash by ${o} failed`);
        await provider.send('anvil_stopImpersonatingAccount', [o]);
    }
    const execData = iface.encodeFunctionData('execTransaction', [
        ...args,
        approvedHashSignatures(signers),
    ]);
    const blockLimit = (await provider.getBlock('latest'))!.gasLimit;
    const cap = BigInt(process.env.ROLLOUT_TX_GAS_CAP ?? TX_GAS_CAP);
    const limit = cap < blockLimit ? cap : blockLimit;
    const estimate = BigInt(
        await provider.send('eth_estimateGas', [
            { from: ANVIL_ACCOUNT_0, to: safe, data: execData },
        ]),
    );
    const h: string = await provider.send('eth_sendTransaction', [
        {
            from: ANVIL_ACCOUNT_0,
            to: safe,
            data: execData,
            gas: '0x' + limit.toString(16),
        },
    ]);
    const receipt = await provider.waitForTransaction(h);
    if (!receipt || receipt.status !== 1)
        fail(`${label}: execTransaction reverted`);
    const success = iface.getEvent('ExecutionSuccess')!.topicHash;
    const failure = iface.getEvent('ExecutionFailure')!.topicHash;
    const own = receipt.logs.filter(
        (l) => l.address.toLowerCase() === safe.toLowerCase(),
    );
    if (
        own.some((l) => l.topics[0] === failure) ||
        !own.some((l) => l.topics[0] === success)
    )
        fail(`${label}: the Safe emitted no ExecutionSuccess`);
    const gas = gasRefusal({
        used: receipt.gasUsed,
        estimate,
        cap,
        blockLimit,
    });
    console.log(
        `${label}: gas used ${receipt.gasUsed}, estimate ${estimate}, refusal threshold ${gas.threshold} ` +
            `(${GAS_REFUSAL_PERCENT}% of the limit ${gas.limit}: cap ${cap}, block ${blockLimit})`,
    );
    gasRecord.push({
        label,
        used: receipt.gasUsed.toString(),
        estimate: estimate.toString(),
        limit: gas.limit.toString(),
        threshold: gas.threshold.toString(),
    });
    if (gas.error) fail(`${label}: ${gas.error}`);
    return receipt.gasUsed;
}

/**
 * Stops the fork node. anvil can ignore SIGTERM while it serves forked requests, and a live child keeps this process
 * from exiting, so it is killed outright (its state is throwaway). An attached node (ROLLOUT_FORK_ATTACH) is not ours:
 * it is left running.
 */
export function stopFork(anvil: ChildProcess | undefined) {
    if (anvil && anvil.exitCode === null && anvil.signalCode === null)
        anvil.kill('SIGKILL');
}

/**
 * Starts a silent anvil fork of `source` (never printed) on PORT and waits until it answers.
 *
 * ROLLOUT_FORK_ATTACH=1: use the fork node already listening on 127.0.0.1:PORT instead (started by the caller, for
 * example pinned to a block with --fork-block-number), and leave it running afterwards, so that several steps (the
 * price fix, the upgrade batch, the KASU deployment, post-batch checks) run on one fork in the real order. `source` is
 * then not used. The node must answer with `chainId`.
 */
export async function startFork(
    source: string,
    chainId: number,
): Promise<{ anvil: ChildProcess | undefined; provider: JsonRpcProvider }> {
    if (process.env.ROLLOUT_FORK_ATTACH === '1') {
        const provider = new JsonRpcProvider(LOCAL, undefined, {
            staticNetwork: true,
        });
        await waitForNode(provider);
        const id = BigInt(await provider.send('eth_chainId', []));
        if (id !== BigInt(chainId))
            fail(
                `ROLLOUT_FORK_ATTACH: the node on port ${PORT} is chain ${id}, expected ${chainId}`,
            );
        return { anvil: undefined, provider };
    }
    const anvil: ChildProcess = spawn(
        'anvil',
        [
            '--fork-url',
            source,
            '--chain-id',
            String(chainId),
            '--port',
            String(PORT),
            '--silent',
        ],
        { stdio: 'ignore' },
    );
    const provider = new JsonRpcProvider(LOCAL, undefined, {
        staticNetwork: true,
    });
    try {
        await waitForNode(provider);
    } catch (e) {
        stopFork(anvil);
        throw e;
    }
    return { anvil, provider };
}
