import { extendEnvironment, extendProvider, HardhatUserConfig, subtask } from 'hardhat/config';
import '@nomicfoundation/hardhat-toolbox';
import '@nomicfoundation/hardhat-foundry';
import path from 'path';
import { glob } from 'glob';
import { TASK_COMPILE_SOLIDITY_GET_SOURCE_PATHS } from 'hardhat/builtin-tasks/task-names';
import '@nomicfoundation/hardhat-verify';
import '@openzeppelin/hardhat-upgrades';
import "hardhat-contract-sizer";
import * as dotenv from 'dotenv';
import { rpcTimeoutMs } from './scripts/_utils/rpcTimeout';
import { hardhatNetworkAccounts, loadNetworkEnvNonSigner } from './scripts/_utils/networkEnv';
import { assertLockedNetworkClean } from './scripts/_config/chains';
import { assertLockedRpc, assertLockedRpcUrl } from './scripts/_config/lockedRpc';

// Load generic .env file for shared config (ETHERSCAN_API_KEY, etc.)
dotenv.config({ path: path.join(__dirname, 'scripts', '_env', '.env') });

// Network accounts come ONLY from that network's own env file (dotenv.parse, never process.env): see
// scripts/_utils/networkEnv.ts. Its other variables still load into process.env (first file wins), as before.
function getNetworkAccounts(networkName: string): string[] {
    loadNetworkEnvNonSigner(networkName);
    return hardhatNetworkAccounts(networkName);
}

// Every command on a locked network (base-eurc, base-usdt) stops here when the environment overrides chains.ts, or when
// the RPC is a local or private node outside a fork rehearsal.
extendEnvironment((hre) => {
    assertLockedNetworkClean(hre.network.name);
    assertLockedRpcUrl(hre.network.name, (hre.network.config as { url?: string }).url);
});
// Runs before the first request of every script; when it throws, every request of that script fails.
extendProvider(async (provider, hardhatConfig, network) => {
    await assertLockedRpc(network, (hardhatConfig.networks[network] as { url?: string }).url, provider);
    return provider;
});

subtask(TASK_COMPILE_SOLIDITY_GET_SOURCE_PATHS).setAction(
    async (_, hre, runSuper) => {
        const paths = await runSuper();

        const mockUSDC = path.join(
            hre.config.paths.root,
            'test',
            'shared',
            'MockUSDC.sol',
        );
        // test/shared/ManualKsuPrice.sol (anyone can set the price) is deliberately NOT compiled here, so no
        // deployment script can get a factory for it. Production uses src/core/KsuPriceManual.sol.
        const dependenciesFix = path.join(
            hre.config.paths.root,
            'test',
            'shared',
            'DependenciesFix.sol',
        );
        const systemVariablesTestable = path.join(
            hre.config.paths.root,
            'test',
            'shared',
            'SystemVariablesTestable.sol',
        );

        const mockUSDCPath = glob.sync(mockUSDC);
        const dependenciesFixPath = glob.sync(dependenciesFix);
        const systemVariablesTestablePath = glob.sync(systemVariablesTestable);

        return [
            ...paths,
            ...mockUSDCPath,
            ...dependenciesFixPath,
            ...systemVariablesTestablePath,
        ];
    },
);

const config: HardhatUserConfig = {
    solidity: {
        compilers: [
            {
                version: '0.8.23',
                settings: {
                    optimizer: {
                        enabled: true,
                        runs: 800,
                    },
                },
            },
        ],
        overrides: {
            // PendingPool grew past EIP-170 after the FV-01 budget-tracking fix. via_ir's
            // yul-based pipeline shrinks it back under 24576 bytes. Matches foundry.toml.
            'src/core/lendingPool/PendingPool.sol': {
                version: '0.8.23',
                settings: {
                    viaIR: true,
                    optimizer: {
                        enabled: true,
                        runs: 200,
                    },
                },
            },
        },
    },
    networks: {
        localhost: {
            url: 'http://127.0.0.1:8545/',
            chainId: 31337,
        },
        'base-sepolia': {
            url: 'https://sepolia.base.org',
            chainId: 84532,
        },
        base: {
            url: process.env.BASE_RPC_URL || 'https://mainnet.base.org',
            chainId: 8453,
            accounts: getNetworkAccounts('base'),
            timeout: rpcTimeoutMs(),
        },
        // Second deployment on Base (EURC). Shares BASE_RPC_URL with `base`: one fork serves both stacks, and the
        // epoch gate reads Base USDC's SystemVariables through the same node.
        'base-eurc': {
            url: process.env.BASE_RPC_URL || 'https://mainnet.base.org',
            chainId: 8453,
            accounts: getNetworkAccounts('base-eurc'),
            timeout: rpcTimeoutMs(),
        },
        // Third deployment on Base (USDT), on the same terms as base-eurc.
        'base-usdt': {
            url: process.env.BASE_RPC_URL || 'https://mainnet.base.org',
            chainId: 8453,
            accounts: getNetworkAccounts('base-usdt'),
            timeout: rpcTimeoutMs(),
        },
        xdc: {
            // NOT rpc.xdc.org — see the XDC RPC note in CLAUDE.md.
            url: process.env.XDC_RPC_URL ?? 'https://rpc.primenumbers.xyz/',
            chainId: 50,
            accounts: getNetworkAccounts('xdc'),
            timeout: rpcTimeoutMs(),
        },
        'xdc-usdc': {
            // NOT rpc.xdc.org — see the XDC RPC note in CLAUDE.md.
            url: process.env.XDC_RPC_URL ?? 'https://rpc.primenumbers.xyz/',
            chainId: 50,
            accounts: getNetworkAccounts('xdc-usdc'),
            timeout: rpcTimeoutMs(),
        },
        plume: {
            url: process.env.PLUME_RPC_URL ?? 'https://rpc.plume.org',
            chainId: 98866,
            accounts: getNetworkAccounts('plume'),
        },
    },
    etherscan: {
        // Etherscan V2 Multichain API — pass a single key at the top level.
        // Object-form `apiKey: { <network>: ... }` forces hardhat-verify onto the
        // deprecated V1 endpoint (decommissioned 2025-05-31) and verification
        // fails with "You are using a deprecated V1 endpoint".
        // Plume is Blockscout (not Etherscan) — its customChain apiURL below
        // receives this same key; Blockscout accepts empty/any key.
        apiKey: process.env.ETHERSCAN_API_KEY ?? '',
        customChains: [
            {
                network: 'xdc',
                chainId: 50,
                urls: {
                    apiURL: 'https://api.etherscan.io/v2/api?chainid=50',
                    browserURL: 'https://xdcscan.com/',
                },
            },
            {
                network: 'plume',
                chainId: 98866,
                urls: {
                    // Blockscout exposes an Etherscan-compat API at /api; hardhat-verify
                    // 2.x doesn't speak the REST-style /api/v2 shape, so point here.
                    apiURL: 'https://explorer.plume.org/api',
                    browserURL: 'https://explorer.plume.org/',
                },
            },
        ],
    },
};

export default config;
