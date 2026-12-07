import assert from 'node:assert/strict';
import hre from 'hardhat';
import { getCreateAddress } from 'ethers';
import { deployFactory, deployOptions } from '../../scripts/_utils/deployFactory';
import { planAddresses, planToMap } from '../../scripts/_utils/deploymentPlan';

// Runs on the in-process hardhat network (no external network). Needs compiled artifacts (`hardhat compile`).
describe('pinned nonces (scripts/_utils/deployFactory.ts)', function () {
    this.timeout(120_000);

    it('a stray transaction mid-run makes the next send fail and nothing lands at an unplanned address', async () => {
        const [deployer, other] = await hre.ethers.getSigners();
        const deployerAddress = await deployer.getAddress();
        const provider = hre.ethers.provider;
        const recorded: string[] = [];
        const addressFile = {
            writeAddressProxy: (name: string) => recorded.push(name),
        } as unknown as Parameters<typeof deployFactory>[0];
        const { deployTransparentProxy } = await deployFactory(addressFile, true, false, false, deployer);

        const first = await provider.getTransactionCount(deployerAddress, 'pending');
        const plan = planAddresses(deployerAddress, first, [{ name: 'SwapperA' }, { name: 'SwapperB' }]);
        const planned = planToMap(plan);
        const controller = await other.getAddress();

        // step A lands exactly where planned
        const a = await deployTransparentProxy(
            'Swapper',
            deployOptions(deployerAddress, [controller]),
            'SwapperA',
            undefined,
            plan[0].startNonce,
        );
        assert.equal(a, planned.SwapperA);

        // a stray transaction from the deployer takes the nonce step B was planned for
        await (await deployer.sendTransaction({ to: controller, value: 1n })).wait();
        const after = await provider.getTransactionCount(deployerAddress, 'pending');
        assert.equal(after, plan[1].startNonce + 1);

        await assert.rejects(
            deployTransparentProxy(
                'Swapper',
                deployOptions(deployerAddress, [controller]),
                'SwapperB',
                undefined,
                plan[1].startNonce,
            ),
            /nonce/i,
        );

        // nothing was deployed: not at the planned address, nor at the next ones the plan could have shifted to
        assert.equal(await provider.getCode(planned.SwapperB), '0x');
        for (let n = plan[1].startNonce; n < plan[1].startNonce + 4; n++) {
            assert.equal(await provider.getCode(getCreateAddress({ from: deployerAddress, nonce: n })), '0x');
        }
        assert.equal(await provider.getTransactionCount(deployerAddress, 'pending'), after);
        assert.deepEqual(recorded, ['SwapperA']);
    });
});
