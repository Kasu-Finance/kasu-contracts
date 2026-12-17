/**
 * The extra Lite stacks on Base, one per lending asset (base-eurc, base-usdt). They share the chain, the Safes and the
 * deployer, so the pool batch builder, its read-back and the fork rehearsal take the stack from here. The token address
 * is NOT here: it lives only in chains.ts (`usdcAddress`).
 */
import { CHAIN_CONFIGS, isLocalNetwork } from './chains';

export interface AssetStack {
    network: string;
    /** Asset symbol; also the prefix of the stack's env variables (`EURC_POOL_PLAN`, `USDT_POOL_PLAN`, ...). */
    symbol: string;
    label: string;
    /** Forge fork test of the token and of lend / clearing / withdraw on the stack. */
    tokenForkTest: string;
}

export const ASSET_STACKS: Record<string, AssetStack> = {
    'base-eurc': { network: 'base-eurc', symbol: 'EURC', label: 'Base EURC', tokenForkTest: 'BaseEurcTokenForkTest' },
    'base-usdt': { network: 'base-usdt', symbol: 'USDT', label: 'Base USDT', tokenForkTest: 'BaseUsdtTokenForkTest' },
};

export function getAssetStack(network: string): AssetStack {
    const stack = ASSET_STACKS[network];
    if (!stack) throw new Error(`run with --network ${Object.keys(ASSET_STACKS).join(' or ')} (got ${network})`);
    return stack;
}

/** Every other deployment a batch of `network` must never target: all known networks, the sibling stack included. */
export function otherDeployments(network: string): string[] {
    return Object.keys(CHAIN_CONFIGS).filter((n) => n !== network && !isLocalNetwork(n));
}
