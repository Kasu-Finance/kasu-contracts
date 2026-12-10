import assert from 'node:assert/strict';
import { getAddress, keccak256, toUtf8Bytes } from 'ethers';
import {
    assertBatchTargets,
    buildBatchA,
    buildBatchB,
    buildBatchC,
    checkPoolState,
    EurcPoolPlan,
    expectedPoolRoles,
    IFACE,
    PoolState,
    ROLE,
    roleKey,
} from '../../scripts/deploy/eurcPoolBatchLib';

const a = (s: string) => getAddress('0x' + keccak256(toUtf8Bytes(s)).slice(26));
const EURC = { KasuController: { address: a('eurc-controller') }, LendingPoolManager: { address: a('eurc-lpm') } };
const BASE = { KasuController: { address: a('usdc-controller') }, LendingPoolManager: { address: a('usdc-lpm') } };
const SAFES = { poolAdmin: a('pool-admin'), poolManager: a('pool-manager') };
const POOL = a('pool');
const TRANCHE = a('tranche');
const LENDERS = [a('alison'), a('ilana')];
const plan: EurcPoolPlan = {
    pools: [
        {
            poolName: 'P',
            poolSymbol: 'P',
            targetExcessLiquidityPercentage: '0',
            minExcessLiquidityPercentage: '0',
            tranches: [{ ratio: '10000', interestRate: '1', minDepositAmount: '1', maxDepositAmount: '2' }],
            drawRecipient: a('borrower'),
            desiredDrawAmount: '0',
            address: POOL,
            fixedTerm: [{ tranche: TRANCHE, epochLockDuration: 52, epochInterestRate: '1', whitelistedOnly: true, allowlist: LENDERS }],
        },
    ],
};

describe('base-eurc pool batches', () => {
    it('A calls createPool on the EURC LendingPoolManager with the pool admin Safe as pool admin', () => {
        const [tx] = buildBatchA(plan, EURC, SAFES);
        assert.equal(tx.to, EURC.LendingPoolManager.address);
        const [cfg] = IFACE.decodeFunctionData('createPool', tx.data);
        assert.equal(cfg.poolAdmin, SAFES.poolAdmin);
    });
    it('B grants three roles per pool, all on the EURC KasuController', () => {
        const txs = buildBatchB(plan, EURC, SAFES);
        assert.equal(txs.length, 3);
        for (const t of txs) assert.equal(t.to, EURC.KasuController.address);
        const grants = txs.map((t) => IFACE.decodeFunctionData('grantLendingPoolRole', t.data));
        assert.deepEqual(
            grants.map((g) => [g[1], g[2]]),
            [
                [ROLE.ROLE_POOL_CLEARING_MANAGER, SAFES.poolAdmin],
                [ROLE.ROLE_POOL_MANAGER, SAFES.poolManager],
                [ROLE.ROLE_POOL_FUNDS_MANAGER, SAFES.poolManager],
            ],
        );
    });
    it('C allowlists on the config id the batch creates (count before + 1)', () => {
        const txs = buildBatchC(plan, EURC, { [POOL]: 2n });
        assert.equal(txs.length, 2);
        const allow = IFACE.decodeFunctionData('updateFixedTermDepositAllowlist', txs[1].data);
        assert.equal(allow[1], 3n);
    });
    it('refuses a target that is another deployment contract or not an allowed EURC contract', () => {
        const txs = buildBatchB(plan, EURC, SAFES);
        assert.doesNotThrow(() => assertBatchTargets(txs, [EURC.KasuController.address], { base: BASE }));
        const wrong = [{ ...txs[0], to: BASE.KasuController.address }];
        assert.throws(() => assertBatchTargets(wrong, [EURC.KasuController.address], { base: BASE }), /base contract/);
        assert.throws(() => assertBatchTargets(txs, [EURC.LendingPoolManager.address], { base: BASE }), /not one of/);
    });
    it('read-back fails on any missing role, wrong config count, wrong tranche or missing allowlist entry', () => {
        const good: PoolState = { roles: {}, configCount: 1n, configTranche: { '1': TRANCHE }, allowlisted: {} };
        for (const r of expectedPoolRoles(SAFES)) good.roles[roleKey(r.role, r.account)] = true;
        for (const u of LENDERS) good.allowlisted[`1:${u}`] = true;
        assert.deepEqual(checkPoolState(plan.pools[0], SAFES, good, 0n), []);

        const noRole = { ...good, roles: { ...good.roles, [roleKey('ROLE_POOL_FUNDS_MANAGER', SAFES.poolManager)]: false } };
        assert.match(checkPoolState(plan.pools[0], SAFES, noRole, 0n).join(), /ROLE_POOL_FUNDS_MANAGER missing/);
        assert.match(checkPoolState(plan.pools[0], SAFES, { ...good, configCount: 2n }, 0n).join(), /config count 2, expected 1/);
        assert.match(
            checkPoolState(plan.pools[0], SAFES, { ...good, configTranche: { '1': a('x') } }, 0n).join(),
            /tranche/,
        );
        assert.match(checkPoolState(plan.pools[0], SAFES, { ...good, allowlisted: {} }, 0n).join(), /not allowlisted/);
    });
});
