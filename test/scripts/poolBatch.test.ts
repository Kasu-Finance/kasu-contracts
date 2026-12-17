import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { getAddress, keccak256, toUtf8Bytes } from 'ethers';
import { ASSET_STACKS, getAssetStack, otherDeployments } from '../../scripts/_config/assetStacks';
import { CHAIN_CONFIGS } from '../../scripts/_config/chains';
import { loadPoolBatchContext } from '../../scripts/deploy/poolBatchContext';
import {
    assertBatchTargets,
    Book,
    buildBatchA,
    buildBatchB,
    buildBatchC,
    checkStackIdentity,
    PoolPlan,
    StackFacts,
} from '../../scripts/deploy/poolBatchLib';

const ROOT = path.join(__dirname, '..', '..');
const a = (s: string) => getAddress('0x' + keccak256(toUtf8Bytes(s)).slice(26));
const SAFES = { poolAdmin: a('pool-admin'), poolManager: a('pool-manager') };
const bookOf = (network: string): Book & Record<'KasuController' | 'LendingPoolManager', { address: string }> => ({
    network,
    USDC: { address: CHAIN_CONFIGS[network].usdcAddress },
    KasuController: { address: a(`${network}-controller`) },
    LendingPoolManager: { address: a(`${network}-lpm`) },
});
/** What the chain answers for the LendingPoolManager of `network`, seen by the stack `expected`. */
const factsOf = (network: string, expected: string): StackFacts => ({
    asset: CHAIN_CONFIGS[expected].usdcAddress,
    managerController: a(`${network}-controller`),
    managerCode: `0x60806040${'0'.repeat(24)}${CHAIN_CONFIGS[network].usdcAddress.slice(2).toLowerCase()}6000`,
});
const plan: PoolPlan = {
    pools: [
        {
            poolName: 'P',
            poolSymbol: 'P',
            targetExcessLiquidityPercentage: '0',
            minExcessLiquidityPercentage: '0',
            tranches: [{ ratio: '10000', interestRate: '1', minDepositAmount: '1', maxDepositAmount: '2' }],
            drawRecipient: a('borrower'),
            desiredDrawAmount: '0',
            address: a('pool'),
            fixedTerm: [{ tranche: a('tranche'), epochLockDuration: 52, epochInterestRate: '1', whitelistedOnly: true, allowlist: [a('lender')] }],
        },
    ],
};
const batches = (book: Book) => [
    buildBatchA(plan, book, SAFES),
    buildBatchB(plan, book, SAFES),
    buildBatchC(plan, book, {}),
];

describe('pool batches of the extra Base stacks', () => {
    it('covers base-eurc and base-usdt; each one excludes Base USDC and its sibling', () => {
        assert.deepEqual(Object.keys(ASSET_STACKS), ['base-eurc', 'base-usdt']);
        assert.throws(() => getAssetStack('base'), /run with --network base-eurc or base-usdt/);
        for (const [network, sibling] of [['base-eurc', 'base-usdt'], ['base-usdt', 'base-eurc']]) {
            const others = otherDeployments(network);
            for (const n of ['base', sibling, 'base-sepolia', 'xdc', 'xdc-usdc', 'plume']) assert.ok(others.includes(n), `${network}: ${n}`);
            assert.ok(!others.includes(network));
        }
    });

    for (const network of Object.keys(ASSET_STACKS)) {
        const own = bookOf(network);
        for (const other of ['base', ...Object.keys(ASSET_STACKS).filter((n) => n !== network)]) {
            it(`${network}: refuses ${other} targets when ${other} has an address book`, () => {
                const others = { [other]: bookOf(other) };
                for (const txs of batches(own)) assert.doesNotThrow(() => assertBatchTargets(txs, [txs[0].to], others));
                for (const txs of batches(bookOf(other)))
                    assert.throws(() => assertBatchTargets(txs, [txs[0].to], others), new RegExp(`is a ${other} contract`));
            });

            it(`${network}: refuses ${other} targets when ${other} has no address book`, () => {
                // the target alone is not one of this stack's contracts
                const allowed = [own.KasuController.address, own.LendingPoolManager.address];
                for (const txs of batches(bookOf(other))) assert.throws(() => assertBatchTargets(txs, allowed, {}), /not one of/);
                // and a book carrying the other stack's contracts is not this stack
                const swapped = { ...own, KasuController: bookOf(other).KasuController, LendingPoolManager: bookOf(other).LendingPoolManager };
                assert.match(checkStackIdentity(network, swapped, factsOf(other, network)).join(), /does not lend/);
                assert.match(checkStackIdentity(network, bookOf(other), factsOf(other, network)).join(), new RegExp(`says network ${other}`));
                const onlyController = { ...own, KasuController: bookOf(other).KasuController };
                assert.match(checkStackIdentity(network, onlyController, factsOf(network, network)).join(), /controller is/);
            });
        }
        it(`${network}: accepts its own book`, () => {
            assert.deepEqual(checkStackIdentity(network, own, factsOf(network, network)), []);
        });
    }

    it('each stack reads its own plan variable, and an entry point for one network refuses another', () => {
        const before = process.env.EURC_POOL_PLAN;
        process.env.EURC_POOL_PLAN = __filename; // an EURC plan is never taken for USDT
        try {
            assert.throws(() => loadPoolBatchContext('base-usdt'), /USDT_POOL_PLAN must point/);
            assert.throws(() => loadPoolBatchContext('base-usdt', 'base-eurc'), /run with --network base-eurc/);
        } finally {
            if (before === undefined) delete process.env.EURC_POOL_PLAN;
            else process.env.EURC_POOL_PLAN = before;
        }
    });
});

describe('a book that lists another asset', () => {
    for (const network of Object.keys(ASSET_STACKS))
        it(`${network}: is refused even when the contracts are right`, () => {
            const book = { ...bookOf(network), USDC: { address: CHAIN_CONFIGS.base.usdcAddress } };
            assert.match(checkStackIdentity(network, book, factsOf(network, network)).join(), /the book's asset is/);
        });
});

describe('base-usdt configuration', () => {
    it('equals base-eurc in everything but name and asset: Safes, fee receiver, deployer, anchor, epoch reference', () => {
        const { name: n1, usdcAddress: eurc, assetHasBlacklist: b1, lendingPoolAddresses: p1, ...eurcRest } = CHAIN_CONFIGS['base-eurc'];
        const { name: n2, usdcAddress: usdt, assetHasBlacklist: b2, lendingPoolAddresses: p2, ...usdtRest } = CHAIN_CONFIGS['base-usdt'];
        assert.deepEqual(usdtRest, eurcRest);
        assert.deepEqual([b1, b2], [true, false]); // Circle FiatToken; the bridged token has no isBlacklisted
        assert.notEqual(getAddress(usdt), getAddress(eurc));
        assert.equal(usdtRest.epochReferenceNetwork, 'base');
        assert.equal(usdtRest.initialEpochStartTimestamp, 1717653600);
        for (const k of ['kasuMultisig', 'poolAdminMultisig', 'poolManagerMultisig', 'protocolFeeReceiver'] as const)
            assert.equal(usdtRest[k], CHAIN_CONFIGS.base[k], k);
    });

    it('configures the token address in one place: chains.ts', () => {
        const token = CHAIN_CONFIGS['base-usdt'].usdcAddress.toLowerCase();
        const files = (dir: string): string[] =>
            fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) => {
                const full = path.join(dir, e.name);
                if (e.isDirectory()) return e.name === 'out' ? [] : files(full);
                return /\.(ts|js|json|sol|example)$/.test(e.name) ? [full] : [];
            });
        const found = [path.join(ROOT, 'hardhat.config.ts'), ...['scripts', 'test', 'src'].flatMap((d) => files(path.join(ROOT, d)))]
            .filter((f) => fs.readFileSync(f, 'utf8').toLowerCase().includes(token))
            .map((f) => path.relative(ROOT, f));
        assert.deepEqual(found, ['scripts/_config/chains.ts']);
    });
});
