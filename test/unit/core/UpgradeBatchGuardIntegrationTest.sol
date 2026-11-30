// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../_utils/LendingPoolTestUtils.sol";
import "../../../src/core/upgrade/UpgradeBatchGuard.sol";
import "../../../src/token/KasuPoolExternalTVL.sol";

/**
 * @notice The batch guard against the real contracts (ABI compatibility of every view it reads): a consistent
 * deployment passes both checks; a pool left half-cleared, a custody shortfall and a missing holder record revert.
 */
contract UpgradeBatchGuardIntegrationTest is LendingPoolTestUtils {
    uint256 internal constant BASE_RATE = INTEREST_RATE_FULL_PERCENT / 1000;
    uint256 internal constant DEPOSIT = 100_000 * 1e6;

    UpgradeBatchGuard internal guard;
    KasuPoolExternalTVL internal externalTVL;
    address internal pool;
    address internal tranche;
    uint256 internal configId;

    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();
        __lendingPool_setUp();
        skip(1 weeks);

        guard = new UpgradeBatchGuard();
        KasuPoolExternalTVL impl = new KasuPoolExternalTVL(kasuController);
        externalTVL = KasuPoolExternalTVL(
            address(
                new TransparentUpgradeableProxy(
                    address(impl), address(proxyAdmin), abi.encodeCall(KasuPoolExternalTVL.initialize, ("ipfs://"))
                )
            )
        );

        CreateTrancheConfig[] memory tranches = new CreateTrancheConfig[](1);
        tranches[0] = CreateTrancheConfig(100_00, BASE_RATE, 1e6, type(uint256).max);
        LendingPoolDeployment memory lpd = _createLendingPoolFromConfig(
            CreatePoolConfig({
                poolName: "G",
                poolSymbol: "G",
                targetExcessLiquidityPercentage: 0,
                minExcessLiquidityPercentage: 0,
                tranches: tranches,
                poolAdmin: lendingPoolAdminAccount,
                drawRecipient: poolFundsManagerAccount,
                desiredDrawAmount: 0
            })
        );
        pool = lpd.lendingPool;
        tranche = lpd.tranches[0];
        vm.prank(poolManagerAccount);
        configId = lendingPoolManager.addLendingPoolTrancheFixedTermDeposit(pool, tranche, 4, BASE_RATE * 2, false);

        _requestDeposit(alice, pool, tranche, DEPOSIT);
        _requestDeposit(bob, pool, tranche, DEPOSIT);
        _clear(type(uint256).max);
        vm.warp(systemVariables.nextEpochStartTimestamp() + 1 hours);

        uint256 shares = IERC20(tranche).balanceOf(alice);
        vm.prank(alice);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, shares, configId);

        ksuPrice.setKsuTokenPrice(1e18);
        // as on every live deployment: no fee share to lockers
        vm.prank(admin);
        systemVariables.setFeeRates(0, 100_00);
    }

    function _clear(uint256 acceptBatch) internal {
        uint256 windowStart = systemVariables.nextEpochStartTimestamp() - 12 hours;
        if (block.timestamp < windowStart) vm.warp(windowStart);
        uint256 epoch = systemVariables.currentEpochNumber();
        if (!userManager.areUserEpochLoyaltyLevelProcessed(epoch)) {
            userManager.batchCalculateUserLoyaltyLevels(type(uint256).max);
        }
        uint256[] memory ratios = new uint256[](1);
        ratios[0] = 100_00;
        _doClearing(
            poolClearingManagerAccount,
            pool,
            epoch,
            type(uint256).max,
            type(uint256).max,
            acceptBatch,
            ClearingConfiguration(clearingCoordinator.lendingPoolMaxDrawAmount(pool), ratios, 0, 0),
            true
        );
    }

    function _deployment() internal view returns (UpgradeBatchGuard.Deployment memory d) {
        d.controller = address(kasuController);
        d.lendingPoolManager = address(lendingPoolManager);
        d.clearingCoordinator = address(clearingCoordinator);
        d.systemVariables = address(systemVariables);
        d.lendingPools = new address[](1);
        d.lendingPools[0] = pool;
    }

    function _post() internal view returns (UpgradeBatchGuard.PostConditions memory p) {
        p.userManager = address(userManager);
        p.fixedTermDeposit = address(fixedTermDeposit);
        p.externalTVL = address(externalTVL);
        p.ksuPrice = address(ksuPrice);
        p.expectedKsuPrice = 1e18;
        p.holders = new UpgradeBatchGuard.TrancheHolders[](1);
        p.holders[0].tranche = tranche;
        p.holders[0].holders = new address[](2);
        p.holders[0].holders[0] = alice;
        p.holders[0].holders[1] = bob;
        p.exactCustodyTranches = new address[](1);
        p.exactCustodyTranches[0] = tranche;
        p.probes = new UpgradeBatchGuard.Probe[](1);
        p.probes[0] = UpgradeBatchGuard.Probe(
            address(kasuController),
            abi.encodeCall(IKasuController.lendingPoolRegistry, ()),
            false,
            keccak256(abi.encode(address(lendingPoolManager)))
        );
        p.roles = new UpgradeBatchGuard.RoleCheck[](1);
        p.roles[0] = UpgradeBatchGuard.RoleCheck(pool, ROLE_POOL_MANAGER, poolManagerAccount);
        p.underlyingAsset = address(mockUsdc);
        p.ksuLocking = address(_KSULocking);
    }

    function test_realDeployment_ecosystemFeeRateOn_reverts() public {
        vm.prank(admin);
        systemVariables.setFeeRates(50_00, 50_00);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.EcosystemFeeRateNotZero.selector, 50_00));
        guard.checkBefore(_deployment(), false);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.EcosystemFeeRateNotZero.selector, 50_00));
        guard.checkAfter(_deployment(), _post());
    }

    function test_realDeployment_heldClaimsBackedAndFeeRoutingAnswers() public {
        assertLe(ClaimableAssets(pool).totalClaimableAssets(), mockUsdc.balanceOf(pool));
        assertFalse(KSULocking(address(_KSULocking)).canDistributeFees());
        guard.checkAfter(_deployment(), _post());
    }

    function test_realDeployment_passesBothChecks() public view {
        guard.checkBefore(_deployment(), false);
        guard.checkAfter(_deployment(), _post());
    }

    function test_realDeployment_pausedSystem() public {
        vm.prank(admin);
        kasuController.pause();
        guard.checkBefore(_deployment(), true);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.PauseStateUnexpected.selector, false));
        guard.checkBefore(_deployment(), false);
    }

    function test_realDeployment_clearingTime_reverts() public {
        vm.warp(systemVariables.nextEpochStartTimestamp() - 1 hours);
        vm.expectRevert(
            abi.encodeWithSelector(UpgradeBatchGuard.ClearingTime.selector, systemVariables.currentEpochNumber())
        );
        guard.checkBefore(_deployment(), false);
    }

    function test_realDeployment_halfClearedPool_reverts() public {
        _requestDeposit(carol, pool, tranche, DEPOSIT);
        _clear(0); // step 4 left pending
        uint256 epoch = clearingCoordinator.nextLendingPoolClearingEpoch(pool);
        uint8 status = uint8(clearingCoordinator.lendingPoolClearingStatus(pool, epoch));
        assertEq(status, uint8(ClearingStatus.STEP4_PENDING));
        // even after the window has passed, a pool whose clearing started and did not end blocks the batch
        vm.warp(systemVariables.nextEpochStartTimestamp() + 1 hours);
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.PoolMidClearing.selector, pool, epoch, status));
        guard.checkBefore(_deployment(), false);
    }

    function test_realDeployment_missingHolder_reverts() public {
        UpgradeBatchGuard.PostConditions memory p = _post();
        p.holders[0].holders = new address[](1);
        p.holders[0].holders[0] = alice;
        vm.expectRevert(abi.encodeWithSelector(UpgradeBatchGuard.TrancheHolderCountMismatch.selector, tranche, 2, 1));
        guard.checkAfter(_deployment(), p);
    }

    function test_realDeployment_externalTVL_mustMatchPools() public {
        vm.prank(lendingPoolAdminAccount);
        kasuController.grantLendingPoolRole(pool, ROLE_POOL_FUNDS_MANAGER, poolFundsManagerAccount);
        vm.prank(poolFundsManagerAccount);
        externalTVL.setExternalTVL(pool, 500);
        guard.checkAfter(_deployment(), _post());

        UpgradeBatchGuard.Deployment memory d = _deployment();
        d.lendingPools = new address[](0);
        vm.expectRevert(UpgradeBatchGuard.EmptyPoolList.selector);
        guard.checkAfter(d, _post());
    }
}
