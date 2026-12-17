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
    const good = (): PoolState => {
        const p = plan.pools[0];
        const state: PoolState = {
            pool: {
                poolName: 'P',
                poolSymbol: 'P',
                drawRecipient: p.drawRecipient,
                desiredDrawAmount: 0n,
                targetExcessLiquidityPercentage: 0n,
                minExcessLiquidityPercentage: 0n,
                tranches: [{ ratio: 10000n, interestRate: 1n, minDepositAmount: 1n, maxDepositAmount: 2n }],
            },
            roles: {},
            configCount: 1n,
            config: { '1': { tranche: TRANCHE, epochInterestRate: 1n, epochLockDuration: 52n, status: 1n } },
            allowlisted: {},
        };
        for (const r of expectedPoolRoles(SAFES)) state.roles[roleKey(r.role, r.account)] = true;
        for (const u of LENDERS) state.allowlisted[`1:${u}`] = true;
        return state;
    };
    const check = (s: PoolState) => checkPoolState(plan.pools[0], SAFES, s, 0n).join();

    it('read-back fails on any missing role, wrong config count or missing allowlist entry', () => {
        assert.equal(check(good()), '');
        const noRole = good();
        noRole.roles[roleKey('ROLE_POOL_FUNDS_MANAGER', SAFES.poolManager)] = false;
        assert.match(check(noRole), /ROLE_POOL_FUNDS_MANAGER missing/);
        assert.match(check({ ...good(), configCount: 2n }), /config count 2, expected 1/);
        assert.match(check({ ...good(), config: {} }), /config 1 tranche undefined/);
        assert.match(check({ ...good(), allowlisted: {} }), /not allowlisted/);
    });
    it('read-back fails on any fixed-term value that differs from the plan', () => {
        const wrong = (c: Partial<PoolState['config'][string]>) => check({ ...good(), config: { '1': { ...good().config['1'], ...c } } });
        assert.match(wrong({ tranche: a('x') }), /config 1 tranche 0x/);
        assert.match(wrong({ epochInterestRate: 2n }), /epoch interest rate 2, the plan says 1/);
        assert.match(wrong({ epochLockDuration: 51n }), /lock \(epochs\) 51, the plan says 52/);
        assert.match(wrong({ status: 2n }), /status EVERYONE, the plan says WHITELISTED_ONLY/);
        assert.match(wrong({ status: 0n }), /status DISABLED/);
    });
    it('read-back fails on any batch A value that differs from the plan', () => {
        const wrong = (c: Partial<PoolState['pool']>) => check({ ...good(), pool: { ...good().pool, ...c } });
        const tranche = (c: object) => wrong({ tranches: [{ ...good().pool.tranches[0], ...c }] });
        assert.match(wrong({ drawRecipient: a('stranger') }), /draw recipient 0x/);
        assert.match(wrong({ desiredDrawAmount: 5n }), /desired draw amount 5/);
        assert.match(wrong({ targetExcessLiquidityPercentage: 5n }), /target excess liquidity 5/);
        assert.match(wrong({ minExcessLiquidityPercentage: 5n }), /minimum excess liquidity 5/);
        assert.match(wrong({ poolName: 'Q' }), /name Q/);
        assert.match(wrong({ poolSymbol: 'Q' }), /symbol Q/);
        assert.match(wrong({ tranches: [] }), /tranche count 0/);
        assert.match(tranche({ ratio: 9n }), /tranche 0 ratio 9/);
        assert.match(tranche({ interestRate: 9n }), /tranche 0 interestRate 9/);
        assert.match(tranche({ minDepositAmount: 9n }), /tranche 0 minDepositAmount 9/);
        assert.match(tranche({ maxDepositAmount: 9n }), /tranche 0 maxDepositAmount 9/);
    });
});
