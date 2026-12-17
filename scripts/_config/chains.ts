/**
 * Chain-specific configuration for Kasu deployments.
 *
 * This configuration is extensible - add new chains as needed.
 * All addresses should be checksummed.
 */
import { assertNoOverrides } from './lockedNetwork';

/** Public address of the KMS key behind every deployment's KasuKycSigner. */
export const KYC_KMS_ADDRESS = '0xe99a7ec33cef5b09db5e7af9a9b0a648660244f6';

export interface ChainConfig {
    /** Human-readable chain name */
    name: string;
    /** Chain ID */
    chainId: number;
    /** Deployment mode: 'full' (with KSU token) or 'lite' (without token) */
    deploymentMode: 'full' | 'lite';
    /** Wrapped native token address (WETH, WXDC, etc.) */
    wrappedNativeAddress: string;
    /** USDC token address (or stablecoin equivalent) */
    usdcAddress: string;
    /** NexeraID signer address for KYC verification */
    nexeraIdSigner: string;
    /** Kasu multisig address for proxy ownership and ROLE_KASU_ADMIN */
    kasuMultisig: string;
    /** Pool manager multisig for ROLE_POOL_MANAGER and ROLE_POOL_FUNDS_MANAGER */
    poolManagerMultisig: string;
    /** Pool admin multisig for ROLE_LENDING_POOL_CREATOR, ROLE_POOL_ADMIN, ROLE_POOL_CLEARING_MANAGER */
    poolAdminMultisig: string;
    /** Protocol fee claimer address for ROLE_PROTOCOL_FEE_CLAIMER */
    protocolFeeClaimer: string;
    /** Protocol fee receiver address (receives protocol fees) */
    protocolFeeReceiver: string;
    /** Lending pool addresses (for smoke tests only - pool addresses are public on-chain) */
    lendingPoolAddresses: string[];
    /** Addresses that should NOT have admin roles (old admins that were revoked) */
    revokedAdminAddresses: string[];
    /** Whether this is a testnet */
    isTestnet: boolean;
    /** Whether Tenderly supports this chain for simulations */
    tenderlySupported: boolean;
    /**
     * Epoch anchor (Unix seconds, epoch 0 start). All chains align to the canonical Kasu anchor 1717653600 (Thursday
     * 06:00 UTC). If omitted, deploy_1 uses now - 4 days. An anchor older than one week cannot be passed to
     * SystemVariables.initialize: deploy_1 then starts at the latest epoch boundary of this anchor (same start times,
     * epoch number 0) and scripts/deploy/alignEpochAnchor.ts restores the number before ownership moves to the Safe.
     */
    initialEpochStartTimestamp?: number;
    /**
     * The only EOA allowed to sign deployment transactions on this network, as deployer AND admin. When set, every
     * script that gets signers through getAccounts prints deployer/admin and refuses to go on unless both equal it
     * (scripts/_utils/deployerGuard.ts). Optional EXPECTED_DEPLOYER in the network's env file must agree.
     * It also locks the network: no environment variable overrides this config (scripts/_config/lockedNetwork.ts).
     */
    expectedDeployer?: string;
    /**
     * Deployment whose epoch numbers and start times this one must match to the second (owner ruling 2026-12-10).
     * When set, deploy_3 and pool creation run the epoch gate in-process and abort on any difference.
     */
    epochReferenceNetwork?: string;
    /**
     * Whether the asset can blacklist an account (`isBlacklisted`, Circle FiatToken). Set on every network with an
     * `epochReferenceNetwork`: the epoch gate fails when the chain answers otherwise.
     */
    assetHasBlacklist?: boolean;
}

/**
 * Known chain configurations.
 *
 * To add a new chain:
 * 1. Add the chain config here
 * 2. Add the network to hardhat.config.ts
 * 3. Set up deployment addresses file in .openzeppelin/
 */
export const CHAIN_CONFIGS: Record<string, ChainConfig> = {
    // Local development
    localhost: {
        name: 'Localhost',
        chainId: 31337,
        deploymentMode: 'lite',
        wrappedNativeAddress: '', // Will be set by env or deployment
        usdcAddress: '', // Will deploy MockUSDC
        nexeraIdSigner: '0x29A75f22AC9A7303Abb86ce521Bb44C4C69028A0',
        kasuMultisig: '', // Local testing - no multisig
        poolManagerMultisig: '',
        poolAdminMultisig: '',
        protocolFeeClaimer: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        protocolFeeReceiver: '', // Will default to admin address
        lendingPoolAddresses: [], // Pools will be created during testing
        revokedAdminAddresses: [],
        isTestnet: true,
        tenderlySupported: false,
    },
    hardhat: {
        name: 'Hardhat',
        chainId: 31337,
        deploymentMode: 'lite',
        wrappedNativeAddress: '',
        usdcAddress: '',
        nexeraIdSigner: '0x29A75f22AC9A7303Abb86ce521Bb44C4C69028A0',
        kasuMultisig: '', // Local testing - no multisig
        poolManagerMultisig: '',
        poolAdminMultisig: '',
        protocolFeeClaimer: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        protocolFeeReceiver: '', // Will default to admin address
        lendingPoolAddresses: [],
        revokedAdminAddresses: [],
        isTestnet: true,
        tenderlySupported: false,
    },

    // Base
    'base-sepolia': {
        name: 'Base Sepolia',
        chainId: 84532,
        deploymentMode: 'lite',
        wrappedNativeAddress: '0x4200000000000000000000000000000000000006',
        usdcAddress: '0x036CbD53842c5426634e7929541eC2318f3dCF7e', // Base Sepolia USDC
        nexeraIdSigner: '0x29A75f22AC9A7303Abb86ce521Bb44C4C69028A0',
        kasuMultisig: '', // Set via env for testnet
        poolManagerMultisig: '',
        poolAdminMultisig: '',
        protocolFeeClaimer: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        protocolFeeReceiver: '', // Will default to admin address
        lendingPoolAddresses: [],
        revokedAdminAddresses: [],
        isTestnet: true,
        tenderlySupported: true,
    },
    base: {
        name: 'Base Mainnet',
        chainId: 8453,
        deploymentMode: 'full',
        wrappedNativeAddress: '0x4200000000000000000000000000000000000006',
        usdcAddress: '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913',
        nexeraIdSigner: '0x19798De0240a62825EAC53B10D85EA0359Eb3d64', // KasuKycSigner (ERC-1271, KMS-backed) — rotate via setSigningKey, never re-point KasuAllowList
        kasuMultisig: '0xC3128d734563E0d034d3ea177129657408C09D35',
        poolManagerMultisig: '0x39905d92Fc61643546D0940F97E5B5D0C0FB69F2',
        poolAdminMultisig: '0x7adf999af5E0617257014C94888cf98c4584E5E9',
        protocolFeeClaimer: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        protocolFeeReceiver: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        lendingPoolAddresses: [
            // Lending pools for smoke tests (public on-chain addresses)
            '0x03f93c8caa9a82e000d35673ba34a4c0e6e117a2',
            '0xc347a9e4aec8c8d11a149d2907deb2bf23b81c6f',
            '0xc987350716fe4a7d674c3591c391d29eba26b8ce',
            '0xB6DeAb2f712eFC9DF8c1E949b194BEE12F9C04FE', // Payment Finance
        ],
        revokedAdminAddresses: [
            // Old admin that should have DEFAULT_ADMIN_ROLE revoked
            '0x0e7e0a898ddBbE859d08976dE1673c7A9F579483',
        ],
        isTestnet: false,
        tenderlySupported: true,
    },

    // Base (EURC) — second deployment on Base with Circle EURC instead of USDC (the XDC AUDD / XDC USDC pattern):
    // a Lite stack, same chain id, same Safes as Base USDC, its own contracts. Runbook: ops/plans/eurc-chain-runbook.md
    // in the workspace repo.
    'base-eurc': {
        name: 'Base Mainnet (EURC)',
        chainId: 8453,
        deploymentMode: 'lite',
        wrappedNativeAddress: '0x4200000000000000000000000000000000000006',
        usdcAddress: '0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42', // EURC (Circle FiatTokenV2_2, 6 decimals)
        // Placeholder for KasuAllowList.initialize, which needs a non-zero signer before the controller exists. Nobody
        // can sign for 0x…dEaD, so no KYC signature verifies until setKycSignerDirect.ts points the allow list at this
        // stack's own KasuKycSigner (deployed after deploy_1, before deploy_3). The smoke test refuses the placeholder.
        nexeraIdSigner: '0x000000000000000000000000000000000000dEaD',
        kasuMultisig: '0xC3128d734563E0d034d3ea177129657408C09D35', // same Kasu Safe as Base USDC
        poolManagerMultisig: '0x39905d92Fc61643546D0940F97E5B5D0C0FB69F2', // same as Base USDC
        poolAdminMultisig: '0x7adf999af5E0617257014C94888cf98c4584E5E9', // same as Base USDC
        protocolFeeClaimer: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        protocolFeeReceiver: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28', // receives fees in EURC
        lendingPoolAddresses: [], // none yet: the pool shape waits for Apxium
        revokedAdminAddresses: [], // deployer checked separately (DEPLOYER_ADDRESS)
        isTestnet: false,
        tenderlySupported: true,
        // Canonical Kasu anchor, so epoch numbers AND start times equal Base USDC's. SystemVariables.initialize rejects
        // an anchor older than a week: deploy_1 starts at the latest epoch boundary of this anchor, then
        // scripts/deploy/alignEpochAnchor.ts moves the anchor back (number only) and epochGate.ts proves the match.
        initialEpochStartTimestamp: 1717653600, // Thu, 6 Jun 2024 06:00:00 UTC
        // The owner's deployer (deployed the Base 2026-11 implementations and the Base KasuKycSigner).
        expectedDeployer: '0x2e202f7A4D5F670D76921aA44B94940bAa87d8F9',
        epochReferenceNetwork: 'base',
        assetHasBlacklist: true,
    },

    // Base (USDT) — third deployment on Base, prepared but not deployed: the same Lite stack as base-eurc with another
    // asset. Runbook: ops/plans/usdt-chain-runbook.md in the workspace repo.
    'base-usdt': {
        name: 'Base Mainnet (USDT)',
        chainId: 8453,
        deploymentMode: 'lite',
        wrappedNativeAddress: '0x4200000000000000000000000000000000000006',
        // Owner ruling 2026-12-17: this token. The ONLY place its address is configured (test/scripts/poolBatch.test.ts
        // checks it). Known property: USDT bridged from Ethereum through the Base standard bridge (OptimismMintableERC20,
        // 6 decimals), not issued by Tether; not upgradeable, no blacklist, no pause, no permit.
        usdcAddress: '0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2',
        nexeraIdSigner: '0x000000000000000000000000000000000000dEaD', // placeholder, see base-eurc
        kasuMultisig: '0xC3128d734563E0d034d3ea177129657408C09D35', // same Kasu Safe as Base USDC
        poolManagerMultisig: '0x39905d92Fc61643546D0940F97E5B5D0C0FB69F2', // same as Base USDC
        poolAdminMultisig: '0x7adf999af5E0617257014C94888cf98c4584E5E9', // same as Base USDC
        protocolFeeClaimer: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        protocolFeeReceiver: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28', // receives fees in USDT
        lendingPoolAddresses: [], // none yet
        revokedAdminAddresses: [], // deployer checked separately (DEPLOYER_ADDRESS)
        isTestnet: false,
        tenderlySupported: true,
        initialEpochStartTimestamp: 1717653600, // canonical anchor, aligned as on base-eurc (alignEpochAnchor.ts)
        expectedDeployer: '0x2e202f7A4D5F670D76921aA44B94940bAa87d8F9', // the owner's deployer, as base-eurc
        epochReferenceNetwork: 'base',
        assetHasBlacklist: false,
    },

    // XDC Network
    xdc: {
        name: 'XDC Mainnet',
        chainId: 50,
        deploymentMode: 'lite',
        wrappedNativeAddress: '0x951857744785e80e2de051c32ee7b25f9c458c42', // WXDC
        usdcAddress: '0x9fe4e6321eeb7c4bc537570f015e4734b15002b8', // AUDD
        nexeraIdSigner: '0x3EB700d27db3F2d6842359Ff9be0Aa5503a5394C', // KasuKycSigner (ERC-1271, KMS-backed) — rotate via setSigningKey, never re-point KasuAllowList
        kasuMultisig: '0x1E9ed74140DA7B81a1612AA5df33F98Eb5Ea0B4D',
        poolManagerMultisig: '0x21567eA21b14BEd14657e9725C2FE11C7be942B1',
        poolAdminMultisig: '0x880Aa2d6eEC5bD573059444cF1b3C09658f8c112',
        protocolFeeClaimer: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        protocolFeeReceiver: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        lendingPoolAddresses: [
            '0x20F42FB45f91657aCf9528b99a5a16d0229C7800',
            '0x3b7cb493Aa22f731DB2ab424D918e7375E00F6A9',
            '0xEDa50C91a8c4CA8A83652b8542c0b3BD00A71fad',
        ],
        revokedAdminAddresses: [], // Deployer checked separately
        isTestnet: false,
        tenderlySupported: false, // Tenderly doesn't support XDC
        initialEpochStartTimestamp: 1717653600, // Thu, 6 Jun 2024 06:00:00 UTC — matches on-chain epoch 0 (= Base anchor)
    },

    // XDC Network (USDC) — second deployment on XDC with USDC instead of AUDD
    'xdc-usdc': {
        name: 'XDC Mainnet (USDC)',
        chainId: 50,
        deploymentMode: 'lite',
        wrappedNativeAddress: '0x951857744785e80e2de051c32ee7b25f9c458c42', // WXDC
        usdcAddress: '0xfa2958cb79b0491cc627c1557f441ef849ca8eb1', // USDC
        nexeraIdSigner: '0x21baeA02EC8F179E9f605F18B3FA9378D6Ac8613', // KasuKycSigner (ERC-1271, KMS-backed) — rotate via setSigningKey, never re-point KasuAllowList
        kasuMultisig: '0x1E9ed74140DA7B81a1612AA5df33F98Eb5Ea0B4D',
        poolManagerMultisig: '0x21567eA21b14BEd14657e9725C2FE11C7be942B1',
        poolAdminMultisig: '0x880Aa2d6eEC5bD573059444cF1b3C09658f8c112',
        protocolFeeClaimer: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        protocolFeeReceiver: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        lendingPoolAddresses: [
            // Lending pools created by Apxium multisig (public on-chain addresses)
            '0x0c80c419804fc226dFCa0E7efEA19a256E3948c0',
            '0x4B5f34A6B6E90cf6D8a1A7E8528FB9CC50e40013',
            '0xAc3BA50F290385fDce7004ae6EfAd8874bBeAb5F',
            '0xEabB109A49455fd58D43dD66297A0Fa47149CeC5',
        ],
        revokedAdminAddresses: [],
        isTestnet: false,
        tenderlySupported: false,
        initialEpochStartTimestamp: 1717653600, // Thu, 6 Jun 2024 06:00:00 UTC — aligned to Base & xdc AUDD. Originally deployed with 1718258400 (one week off); corrected on-chain via a one-shot SystemVariables migration (see CLAUDE.md).
    },

    // Plume
    plume: {
        name: 'Plume Mainnet',
        chainId: 98866,
        deploymentMode: 'lite',
        wrappedNativeAddress: '0xEa237441c92CAe6FC17Caaf9a7acB3f953be4bd1', // WPLUME
        usdcAddress: '0xdddD73F5Df1F0DC31373357beAC77545dC5A6f3F',
        nexeraIdSigner: '0x43E1b2D290cdA67038e9e2C1C0020149Fa0E3747', // KasuKycSigner (ERC-1271, KMS-backed) — rotate via setSigningKey, never re-point KasuAllowList
        kasuMultisig: '0x344BA98De46750e0B7CcEa8c3922Db8A70391189',
        poolManagerMultisig: '0xEe2F38731F5050e02BF075d86DeBFb4B56F424fe',
        poolAdminMultisig: '0xEb8D4618713517C1367aCA4840b1fca3d8b090DF',
        protocolFeeClaimer: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        protocolFeeReceiver: '0xb925f1ecDAef927C88Ec69E5bdE779516DDdFF28',
        lendingPoolAddresses: [
            // Lending pools for smoke tests (public on-chain addresses)
            '0xB47Ee8770615E28dDDbCD3fC1bcAF11F2c1e732a',
            '0xf5c8E1E658855E116c656b1790Ef2B5951679764',
            '0xb742668ACced969b3CE64B4469E17F74A3E1d402',
        ],
        revokedAdminAddresses: [
            // Old admin that should have DEFAULT_ADMIN_ROLE revoked
            '0x0e7e0a898ddBbE859d08976dE1673c7A9F579483',
        ],
        isTestnet: false,
        tenderlySupported: false, // Tenderly doesn't support Plume
    },
};

/**
 * Get chain configuration for a network.
 * Falls back to env variables if chain is not in known configs.
 * A locked network (`expectedDeployer`) is returned exactly as written above; an override in the environment is refused.
 */
export function getChainConfig(networkName: string): ChainConfig {
    const config = CHAIN_CONFIGS[networkName];
    assertLockedNetworkClean(networkName);
    if (config?.expectedDeployer) return { ...config };

    if (config) {
        // Parse lending pool addresses from env if provided (comma-separated)
        const envPoolAddresses = process.env.LENDING_POOL_ADDRESSES
            ? process.env.LENDING_POOL_ADDRESSES.split(',').map((addr) => addr.trim())
            : [];

        return {
            ...config,
            // Allow env overrides for any chain that is not locked (except deploymentMode and protocolFeeReceiver)
            wrappedNativeAddress: process.env.WRAPPED_NATIVE_ADDRESS || config.wrappedNativeAddress,
            usdcAddress: process.env.USDC_ADDRESS || config.usdcAddress,
            nexeraIdSigner: process.env.NEXERA_ID_SIGNER || config.nexeraIdSigner,
            kasuMultisig: process.env.KASU_MULTISIG || config.kasuMultisig,
            poolManagerMultisig: process.env.POOL_MANAGER_MULTISIG || config.poolManagerMultisig,
            poolAdminMultisig: process.env.POOL_ADMIN_MULTISIG || config.poolAdminMultisig,
            protocolFeeClaimer: process.env.PROTOCOL_FEE_CLAIMER || config.protocolFeeClaimer,
            lendingPoolAddresses: envPoolAddresses.length > 0 ? envPoolAddresses : config.lendingPoolAddresses,
            // deploymentMode and protocolFeeReceiver are NOT overridable - they're chain-specific,
            // except on local development networks, where DEPLOYMENT_MODE=full|lite runs either mode.
            deploymentMode: isLocalNetwork(networkName)
                ? localDeploymentMode(config.deploymentMode)
                : config.deploymentMode,
        };
    }

    // Unknown chain - require all values from env
    const wrappedNativeAddress = process.env.WRAPPED_NATIVE_ADDRESS;
    const usdcAddress = process.env.USDC_ADDRESS;
    const nexeraIdSigner = process.env.NEXERA_ID_SIGNER;
    const kasuMultisig = process.env.KASU_MULTISIG;
    const poolManagerMultisig = process.env.POOL_MANAGER_MULTISIG;
    const poolAdminMultisig = process.env.POOL_ADMIN_MULTISIG;
    const protocolFeeClaimer = process.env.PROTOCOL_FEE_CLAIMER;
    const protocolFeeReceiver = process.env.PROTOCOL_FEE_RECEIVER;
    const deploymentMode = (process.env.DEPLOYMENT_MODE ?? 'lite').toLowerCase() as 'full' | 'lite';
    const lendingPoolAddresses = process.env.LENDING_POOL_ADDRESSES
        ? process.env.LENDING_POOL_ADDRESSES.split(',').map((addr) => addr.trim())
        : [];

    if (!wrappedNativeAddress) {
        throw new Error(
            `Unknown network "${networkName}" and WRAPPED_NATIVE_ADDRESS env not set. ` +
            `Either add chain to CHAIN_CONFIGS or set env variables.`
        );
    }

    return {
        name: networkName,
        chainId: 0, // Will be determined at runtime
        deploymentMode,
        wrappedNativeAddress,
        usdcAddress: usdcAddress || '',
        nexeraIdSigner: nexeraIdSigner || '',
        kasuMultisig: kasuMultisig || '',
        poolManagerMultisig: poolManagerMultisig || '',
        poolAdminMultisig: poolAdminMultisig || '',
        protocolFeeClaimer: protocolFeeClaimer || '',
        protocolFeeReceiver: protocolFeeReceiver || '',
        lendingPoolAddresses,
        revokedAdminAddresses: [],
        isTestnet: process.env.IS_TESTNET === 'true',
        tenderlySupported: false, // Unknown chains default to no Tenderly support
    };
}

/** Refuses environment overrides on a locked network (`expectedDeployer`); does nothing on any other. */
export function assertLockedNetworkClean(networkName: string, env: NodeJS.ProcessEnv = process.env): void {
    const config = CHAIN_CONFIGS[networkName];
    if (config?.expectedDeployer) assertNoOverrides(networkName, config, env);
}

function localDeploymentMode(fallback: 'full' | 'lite'): 'full' | 'lite' {
    const raw = (process.env.DEPLOYMENT_MODE ?? '').toLowerCase();
    if (raw === '') return fallback;
    if (raw !== 'full' && raw !== 'lite') {
        throw new Error(`DEPLOYMENT_MODE must be "full" or "lite", got "${raw}"`);
    }
    return raw;
}

/**
 * Check if a network is a local development network.
 */
export function isLocalNetwork(networkName: string): boolean {
    return networkName === 'localhost' || networkName === 'hardhat';
}
