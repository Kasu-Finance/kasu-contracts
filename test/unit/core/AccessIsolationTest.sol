// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/utils/Pausable.sol";
import "../_utils/LendingPoolTestUtils.sol";
import "../../../src/token/KasuPoolExternalTVL.sol";
import "../../shared/KasuControllerV1Harness.sol";
import "../../shared/MockLendingPoolRegistry.sol";
import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/**
 * @notice Batch 2026-11 stage SMALL: repayment pulls from the caller only, lending pool roles count only for
 * registered pools, external TVL is isolated per pool, fixed term configuration setters respect pause and bounds.
 */
contract AccessIsolationTest is LendingPoolTestUtils {
    KasuPoolExternalTVL internal externalTVL;

    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();
        __lendingPool_setUp();

        KasuPoolExternalTVL impl = new KasuPoolExternalTVL(kasuController);
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(impl), address(proxyAdmin), abi.encodeCall(KasuPoolExternalTVL.initialize, ("ipfs://"))
        );
        externalTVL = KasuPoolExternalTVL(address(proxy));
    }

    /* ========== F9: repayOwedFunds pulls from the caller only ========== */

    function _poolWithOwedFunds() internal returns (LendingPoolDeployment memory lpd) {
        lpd = _createDefaultLendingPool();
        uint256 dNftId = _requestDeposit(alice, lpd.lendingPool, lpd.tranches[0], 200e6);
        _acceptDepositRequest(lpd.lendingPool, dNftId, 200e6);
        _drawFunds(lpd.lendingPool, 100e6);
    }

    function test_repayOwedFunds_cannotPullFromAnotherFundsManager() public {
        LendingPoolDeployment memory lpd = _poolWithOwedFunds();

        // a lender with a leftover allowance to the manager is made a funds manager by the pool admin
        deal(address(mockUsdc), bob, 100e6, true);
        vm.prank(bob);
        mockUsdc.approve(address(lendingPoolManager), 100e6);
        vm.prank(lendingPoolAdminAccount);
        kasuController.grantLendingPoolRole(lpd.lendingPool, ROLE_POOL_FUNDS_MANAGER, bob);

        uint256 owedBefore = ILendingPool(lpd.lendingPool).userOwedAmount();

        vm.prank(poolFundsManagerAccount);
        vm.expectRevert(
            abi.encodeWithSelector(ILendingPoolManager.RepaymentAddressNotCaller.selector, bob, poolFundsManagerAccount)
        );
        lendingPoolManager.repayOwedFunds(lpd.lendingPool, 50e6, bob);

        assertEq(mockUsdc.balanceOf(bob), 100e6);
        assertEq(mockUsdc.allowance(bob, address(lendingPoolManager)), 100e6);
        assertEq(ILendingPool(lpd.lendingPool).userOwedAmount(), owedBefore);
    }

    function test_repayOwedFunds_cannotPullFromNonRoleHolder() public {
        LendingPoolDeployment memory lpd = _poolWithOwedFunds();

        deal(address(mockUsdc), bob, 100e6, true);
        vm.prank(bob);
        mockUsdc.approve(address(lendingPoolManager), 100e6);

        vm.prank(poolFundsManagerAccount);
        vm.expectRevert(
            abi.encodeWithSelector(ILendingPoolManager.RepaymentAddressNotCaller.selector, bob, poolFundsManagerAccount)
        );
        lendingPoolManager.repayOwedFunds(lpd.lendingPool, 50e6, bob);
        assertEq(mockUsdc.balanceOf(bob), 100e6);
    }

    function test_repayOwedFunds_callerWithoutRoleReverts() public {
        LendingPoolDeployment memory lpd = _poolWithOwedFunds();

        deal(address(mockUsdc), bob, 100e6, true);
        vm.startPrank(bob);
        mockUsdc.approve(address(lendingPoolManager), 100e6);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, bob, ROLE_POOL_FUNDS_MANAGER
            )
        );
        lendingPoolManager.repayOwedFunds(lpd.lendingPool, 50e6, bob);
        vm.stopPrank();
    }

    function test_repayOwedFunds_pullsFromCaller() public {
        LendingPoolDeployment memory lpd = _poolWithOwedFunds();
        uint256 owedBefore = ILendingPool(lpd.lendingPool).userOwedAmount();
        uint256 feesBefore = ILendingPool(lpd.lendingPool).feesOwedAmount();

        _repayOwedFunds(poolFundsManagerAccount, poolFundsManagerAccount, lpd.lendingPool, 50e6);

        assertEq(mockUsdc.balanceOf(poolFundsManagerAccount), 0);
        assertEq(ILendingPool(lpd.lendingPool).userOwedAmount() + 50e6, owedBefore + feesBefore);
    }

    /* ========== hasLendingPoolRole: registered lending pools only ========== */

    function test_hasLendingPoolRole_unregisteredAddressNeverAuthorises() public {
        address fakePool = address(0xbad);
        bytes32 role = keccak256(abi.encode(fakePool, ROLE_POOL_FUNDS_MANAGER));

        // the raw role exists (granted by the Kasu admin), but the address is not a registered pool
        vm.prank(admin);
        kasuController.grantRole(role, bob);
        assertTrue(kasuController.hasRole(role, bob));
        assertFalse(kasuController.hasLendingPoolRole(fakePool, ROLE_POOL_FUNDS_MANAGER, bob));

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, bob, ROLE_POOL_FUNDS_MANAGER
            )
        );
        externalTVL.setExternalTVL(fakePool, 1e6);
    }

    function test_hasLendingPoolRole_registeredPool() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();

        assertTrue(kasuController.hasLendingPoolRole(lpd.lendingPool, ROLE_POOL_FUNDS_MANAGER, poolFundsManagerAccount));
        assertTrue(kasuController.hasLendingPoolRole(lpd.lendingPool, ROLE_POOL_ADMIN, lendingPoolAdminAccount));
        assertFalse(kasuController.hasLendingPoolRole(lpd.lendingPool, ROLE_POOL_FUNDS_MANAGER, bob));
        // a role on pool A says nothing about pool B
        LendingPoolDeployment memory lpd2 = _createDefaultLendingPool();
        vm.prank(lendingPoolAdminAccount);
        kasuController.revokeLendingPoolRole(lpd2.lendingPool, ROLE_POOL_FUNDS_MANAGER, poolFundsManagerAccount);
        assertTrue(kasuController.hasLendingPoolRole(lpd.lendingPool, ROLE_POOL_FUNDS_MANAGER, poolFundsManagerAccount));
        assertFalse(
            kasuController.hasLendingPoolRole(lpd2.lendingPool, ROLE_POOL_FUNDS_MANAGER, poolFundsManagerAccount)
        );
    }

    function test_grantLendingPoolRole_poolAdminOfUnregisteredAddressCannotGrant() public {
        address fakePool = address(0xbad);
        vm.prank(admin);
        kasuController.grantRole(keccak256(abi.encode(fakePool, ROLE_POOL_ADMIN)), carol);

        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(MissingRole.selector, ROLE_POOL_ADMIN, carol));
        kasuController.grantLendingPoolRole(fakePool, ROLE_POOL_FUNDS_MANAGER, bob);
    }

    function test_lendingPoolManager_rejectsRoleOnUnregisteredPool() public {
        address fakePool = address(0xbad);
        vm.prank(admin);
        kasuController.grantRole(keccak256(abi.encode(fakePool, ROLE_POOL_MANAGER)), bob);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, bob, ROLE_POOL_MANAGER)
        );
        lendingPoolManager.stopLendingPool(fakePool);
    }

    /* ========== Registry: set at initialize or atomically inside ProxyAdmin.upgradeAndCall ========== */

    function test_registry_setAtInitialize() public {
        assertEq(kasuController.lendingPoolRegistry(), address(lendingPoolManager));
        assertEq(lendingPoolManager.kasuController(), address(kasuController));

        // already initialized with a registry: the one-shot entry point cannot change it
        address impl = address(new KasuController());
        ProxyAdmin pa = _proxyAdminOf(address(kasuController));
        vm.prank(pa.owner());
        vm.expectRevert(abi.encodeWithSelector(LendingPoolRegistryAlreadySet.selector, address(lendingPoolManager)));
        pa.upgradeAndCall(
            ITransparentUpgradeableProxy(address(kasuController)),
            impl,
            abi.encodeCall(KasuController.initializeLendingPoolRegistry, (address(lendingPoolManager)))
        );
    }

    function test_registry_initializeRejectsWrongRegistry() public {
        TransparentUpgradeableProxy proxy =
            new TransparentUpgradeableProxy(address(new KasuController()), address(proxyAdmin), "");
        KasuController fresh = KasuController(address(proxy));

        // another deployment's manager (bound to another controller)
        vm.expectRevert(abi.encodeWithSelector(InvalidLendingPoolRegistry.selector, address(lendingPoolManager)));
        fresh.initialize(admin, address(this), address(lendingPoolManager));

        vm.expectRevert(abi.encodeWithSelector(ConfigurationAddressZero.selector));
        fresh.initialize(admin, address(this), address(0));

        MockLendingPoolRegistry registry = new MockLendingPoolRegistry(address(fresh));
        fresh.initialize(admin, address(this), address(registry));
        assertEq(fresh.lendingPoolRegistry(), address(registry));
    }

    function test_registry_atomicUpgradeSetsIt() public {
        (KasuController live, MockLendingPoolRegistry registry, address pool) = _liveV1Controller();
        assertEq(live.lendingPoolRegistry(), address(0));
        // fails closed before the upgrade lands
        assertFalse(live.hasLendingPoolRole(pool, ROLE_POOL_MANAGER, bob));

        vm.expectEmit(true, true, true, true, address(live));
        emit IKasuController.LendingPoolRegistrySet(address(registry));
        _upgradeAndSetRegistry(live, address(registry), "");

        assertEq(live.lendingPoolRegistry(), address(registry));
        assertTrue(live.hasLendingPoolRole(pool, ROLE_POOL_MANAGER, bob));
        assertFalse(live.hasLendingPoolRole(address(0xbad), ROLE_POOL_MANAGER, bob));
        // existing roles and admin survive the upgrade
        assertTrue(live.hasRole(ROLE_KASU_ADMIN, admin));
    }

    function test_registry_nobodyElseCanSetIt() public {
        (KasuController live, MockLendingPoolRegistry registry,) = _liveV1Controller();
        ProxyAdmin pa = _proxyAdminOf(address(live));

        address impl = address(new KasuController());
        vm.prank(pa.owner());
        pa.upgradeAndCall(ITransparentUpgradeableProxy(address(live)), impl, "");

        address[3] memory callers = [carol, admin, pa.owner()];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(ProxyAdminOnly.CallerNotProxyAdmin.selector, callers[i]));
            live.initializeLendingPoolRegistry(address(registry));
        }

        // the ProxyAdmin itself cannot reach the implementation outside upgradeAndCall
        vm.prank(address(pa));
        vm.expectRevert(TransparentUpgradeableProxy.ProxyDeniedAdminAccess.selector);
        live.initializeLendingPoolRegistry(address(registry));

        assertEq(live.lendingPoolRegistry(), address(0));
    }

    function test_registry_cannotBeSetTwice() public {
        (KasuController live, MockLendingPoolRegistry registry,) = _liveV1Controller();
        _upgradeAndSetRegistry(live, address(registry), "");

        MockLendingPoolRegistry other = new MockLendingPoolRegistry(address(live));
        _upgradeAndSetRegistry(
            live, address(other), abi.encodeWithSelector(Initializable.InvalidInitialization.selector)
        );
        assertEq(live.lendingPoolRegistry(), address(registry));
    }

    function test_registry_upgradeRejectsWrongRegistry() public {
        (KasuController live, MockLendingPoolRegistry registry,) = _liveV1Controller();

        // an account without code
        _upgradeAndSetRegistry(live, bob, abi.encodeWithSelector(InvalidLendingPoolRegistry.selector, bob));
        // a contract without isLendingPool / kasuController
        _upgradeAndSetRegistry(
            live,
            address(fixedTermDeposit),
            abi.encodeWithSelector(InvalidLendingPoolRegistry.selector, address(fixedTermDeposit))
        );
        // the real manager of another deployment (bound to another controller)
        _upgradeAndSetRegistry(
            live,
            address(lendingPoolManager),
            abi.encodeWithSelector(InvalidLendingPoolRegistry.selector, address(lendingPoolManager))
        );
        // a registry that claims the controller itself is a pool
        MockLendingPoolRegistry liar = new MockLendingPoolRegistry(address(live));
        liar.setLendingPool(address(live), true);
        _upgradeAndSetRegistry(
            live, address(liar), abi.encodeWithSelector(InvalidLendingPoolRegistry.selector, address(liar))
        );
        _upgradeAndSetRegistry(live, address(0), abi.encodeWithSelector(ConfigurationAddressZero.selector));

        // every rejected attempt rolled back: the right registry still lands
        _upgradeAndSetRegistry(live, address(registry), "");
        assertEq(live.lendingPoolRegistry(), address(registry));
    }

    function test_registry_poolCreatedAfterRegistry_grantsAndManagerCalls() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        assertTrue(lendingPoolManager.isLendingPool(lpd.lendingPool));

        vm.prank(lendingPoolAdminAccount);
        kasuController.grantLendingPoolRole(lpd.lendingPool, ROLE_POOL_MANAGER, bob);
        vm.prank(bob);
        lendingPoolManager.updateDesiredDrawAmount(lpd.lendingPool, 1e6);
    }

    /// @dev A controller proxy as live today (version 1, no registry), a registry bound to it with one pool, and a
    /// pool-manager role for `bob` on that pool granted by the factory.
    function _liveV1Controller()
        internal
        returns (KasuController live, MockLendingPoolRegistry registry, address pool)
    {
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(new KasuControllerV1Harness()), address(proxyAdmin), ""
        );
        live = KasuController(address(proxy));
        KasuControllerV1Harness(address(proxy)).initializeV1(admin, address(this));

        pool = address(0x9001);
        registry = new MockLendingPoolRegistry(address(live));
        registry.setLendingPool(pool, true);
        live.grantLendingPoolRole(pool, ROLE_POOL_MANAGER, bob);
    }

    /// @dev `ProxyAdmin.upgradeAndCall(proxy, newImpl, initializeLendingPoolRegistry(registry))` sent by the owner.
    function _upgradeAndSetRegistry(KasuController live, address registry, bytes memory err) internal {
        ProxyAdmin pa = _proxyAdminOf(address(live));
        address impl = address(new KasuController());
        vm.prank(pa.owner());
        if (err.length > 0) vm.expectRevert(err);
        pa.upgradeAndCall(
            ITransparentUpgradeableProxy(address(live)),
            impl,
            abi.encodeCall(KasuController.initializeLendingPoolRegistry, (registry))
        );
    }

    function _proxyAdminOf(address proxy) internal view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
    }

    function test_externalTVL_unregisteredAmountCanBeCleared() public {
        (KasuController live, MockLendingPoolRegistry registry, address pool) = _liveV1Controller();
        _upgradeAndSetRegistry(live, address(registry), "");
        live.grantLendingPoolRole(pool, ROLE_POOL_FUNDS_MANAGER, bob);

        KasuPoolExternalTVL tvl = KasuPoolExternalTVL(
            address(
                new TransparentUpgradeableProxy(
                    address(new KasuPoolExternalTVL(live)),
                    address(proxyAdmin),
                    abi.encodeCall(KasuPoolExternalTVL.initialize, ("ipfs://"))
                )
            )
        );
        address registered = address(0x9002);
        registry.setLendingPool(registered, true);
        live.grantLendingPoolRole(registered, ROLE_POOL_FUNDS_MANAGER, bob);

        vm.startPrank(bob);
        tvl.setExternalTVL(pool, 1e30);
        tvl.setExternalTVL(registered, 5e12);
        vm.stopPrank();

        // the address stops being a registered pool: its amount is stuck for the funds manager
        registry.setLendingPool(pool, false);
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, bob, ROLE_POOL_FUNDS_MANAGER
            )
        );
        tvl.setExternalTVL(pool, 0);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, bob, ROLE_KASU_ADMIN)
        );
        tvl.clearUnregisteredExternalTVL(pool);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(KasuPoolExternalTVL.PoolIsRegistered.selector, registered));
        tvl.clearUnregisteredExternalTVL(registered);

        vm.expectEmit(true, true, true, true, address(tvl));
        emit KasuPoolExternalTVL.ExternalTVLSet(pool, 1e30, 0);
        vm.prank(admin);
        tvl.clearUnregisteredExternalTVL(pool);

        assertEq(tvl.externalTVLOfPool(pool), 0);
        assertEq(tvl.externalTVLOfPool(registered), 5e12);
        assertEq(tvl.totalSupply(), 5e12);
    }

    /* ========== F17: external TVL is isolated per pool ========== */

    function test_externalTVL_onePoolCannotBlockAnother() public {
        LendingPoolDeployment memory lpd1 = _createDefaultLendingPool();
        LendingPoolDeployment memory lpd2 = _createDefaultLendingPool();
        uint256 maximum = externalTVL.MAX_EXTERNAL_TVL_PER_POOL();

        vm.startPrank(poolFundsManagerAccount);
        // the attack: push the shared supply to the top
        vm.expectRevert(
            abi.encodeWithSelector(
                KasuPoolExternalTVL.ExternalTVLAboveMaximum.selector, lpd1.lendingPool, type(uint256).max, maximum
            )
        );
        externalTVL.setExternalTVL(lpd1.lendingPool, type(uint256).max);

        // the most one pool can hold
        externalTVL.setExternalTVL(lpd1.lendingPool, maximum);
        // another pool still increases freely, up to its own maximum
        externalTVL.setExternalTVL(lpd2.lendingPool, 5_000_000e6);
        externalTVL.setExternalTVL(lpd2.lendingPool, maximum);
        vm.stopPrank();

        assertEq(externalTVL.externalTVLOfPool(lpd1.lendingPool), maximum);
        assertEq(externalTVL.externalTVLOfPool(lpd2.lendingPool), maximum);
        assertEq(externalTVL.totalSupply(), 2 * maximum);
    }

    function test_externalTVL_mintCappedPerPool() public {
        LendingPoolDeployment memory lpd1 = _createDefaultLendingPool();
        LendingPoolDeployment memory lpd2 = _createDefaultLendingPool();
        uint256 maximum = externalTVL.MAX_EXTERNAL_TVL_PER_POOL();

        vm.startPrank(poolFundsManagerAccount);
        externalTVL.mintExternalTVL(lpd1.lendingPool, maximum - 1);
        externalTVL.mintExternalTVL(lpd1.lendingPool, 1);

        vm.expectRevert(
            abi.encodeWithSelector(KasuPoolExternalTVL.ExternalTVLAboveMaximum.selector, lpd1.lendingPool, 1, maximum)
        );
        externalTVL.mintExternalTVL(lpd1.lendingPool, 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                KasuPoolExternalTVL.ExternalTVLAboveMaximum.selector, lpd2.lendingPool, type(uint256).max, maximum
            )
        );
        externalTVL.mintExternalTVL(lpd2.lendingPool, type(uint256).max);

        externalTVL.mintExternalTVL(lpd2.lendingPool, 1e30);
        // burning and lowering still work at the cap
        externalTVL.burnExternalTVL(lpd1.lendingPool, 10);
        externalTVL.setExternalTVL(lpd1.lendingPool, 7);
        vm.stopPrank();

        assertEq(externalTVL.externalTVLOfPool(lpd1.lendingPool), 7);
        assertEq(externalTVL.externalTVLOfPool(lpd2.lendingPool), 1e30);
        assertEq(externalTVL.totalSupply(), 7 + 1e30);
    }

    function test_externalTVL_batchCappedPerPool() public {
        LendingPoolDeployment memory lpd1 = _createDefaultLendingPool();
        LendingPoolDeployment memory lpd2 = _createDefaultLendingPool();
        uint256 maximum = externalTVL.MAX_EXTERNAL_TVL_PER_POOL();

        address[] memory pools = new address[](2);
        pools[0] = lpd1.lendingPool;
        pools[1] = lpd2.lendingPool;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e12;
        amounts[1] = maximum + 1;

        vm.startPrank(poolFundsManagerAccount);
        vm.expectRevert(
            abi.encodeWithSelector(
                KasuPoolExternalTVL.ExternalTVLAboveMaximum.selector, lpd2.lendingPool, maximum + 1, maximum
            )
        );
        externalTVL.setExternalTVLBatch(pools, amounts);

        amounts[1] = maximum;
        externalTVL.setExternalTVLBatch(pools, amounts);
        vm.stopPrank();

        assertEq(externalTVL.totalSupply(), 1e12 + maximum);
    }

    function testFuzz_externalTVL_poolsIndependent(uint256 a, uint256 b, uint256 c) public {
        LendingPoolDeployment memory lpd1 = _createDefaultLendingPool();
        LendingPoolDeployment memory lpd2 = _createDefaultLendingPool();
        uint256 maximum = externalTVL.MAX_EXTERNAL_TVL_PER_POOL();
        b = bound(b, 0, maximum);
        c = bound(c, 0, maximum);

        vm.startPrank(poolFundsManagerAccount);
        if (a > maximum) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    KasuPoolExternalTVL.ExternalTVLAboveMaximum.selector, lpd1.lendingPool, a, maximum
                )
            );
            externalTVL.setExternalTVL(lpd1.lendingPool, a);
            a = 0;
        } else {
            externalTVL.setExternalTVL(lpd1.lendingPool, a);
        }
        // whatever pool 1 did, pool 2 can always move to any value up to the maximum
        externalTVL.setExternalTVL(lpd2.lendingPool, b);
        externalTVL.setExternalTVL(lpd2.lendingPool, c);
        vm.stopPrank();

        assertEq(externalTVL.externalTVLOfPool(lpd1.lendingPool), a);
        assertEq(externalTVL.externalTVLOfPool(lpd2.lendingPool), c);
        assertEq(externalTVL.totalSupply(), a + c);
    }

    /* ========== Fixed term configuration setters: pause and bounds ========== */

    function test_updateLendingPoolWithdrawalConfiguration_requestEpochsInAdvanceBounded() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();

        vm.startPrank(poolManagerAccount);
        lendingPoolManager.updateLendingPoolWithdrawalConfiguration(
            lpd.lendingPool, LendingPoolWithdrawalConfiguration(uint128(MAX_WITHDRAWAL_REQUEST_EPOCHS_IN_ADVANCE), 1)
        );
        assertEq(
            fixedTermDeposit.lendingPoolWithdrawalConfiguration(lpd.lendingPool).requestEpochsInAdvance,
            MAX_WITHDRAWAL_REQUEST_EPOCHS_IN_ADVANCE
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                ILendingPoolManager.WithdrawalRequestEpochsInAdvanceTooHigh.selector,
                MAX_WITHDRAWAL_REQUEST_EPOCHS_IN_ADVANCE + 1,
                MAX_WITHDRAWAL_REQUEST_EPOCHS_IN_ADVANCE
            )
        );
        lendingPoolManager.updateLendingPoolWithdrawalConfiguration(
            lpd.lendingPool,
            LendingPoolWithdrawalConfiguration(uint128(MAX_WITHDRAWAL_REQUEST_EPOCHS_IN_ADVANCE + 1), 0)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                ILendingPoolManager.WithdrawalRequestEpochsInAdvanceTooHigh.selector,
                type(uint128).max,
                MAX_WITHDRAWAL_REQUEST_EPOCHS_IN_ADVANCE
            )
        );
        lendingPoolManager.updateLendingPoolWithdrawalConfiguration(
            lpd.lendingPool, LendingPoolWithdrawalConfiguration(type(uint128).max, 0)
        );
        vm.stopPrank();
    }

    function test_fixedTermConfigSetters_revertWhenPaused() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        vm.prank(poolManagerAccount);
        uint256 configId = lendingPoolManager.addLendingPoolTrancheFixedTermDeposit(
            lpd.lendingPool, lpd.tranches[1], 4, INTEREST_RATE_FULL_PERCENT / 1000, true
        );

        vm.prank(admin);
        kasuController.pause();

        vm.startPrank(poolManagerAccount);
        vm.expectRevert(abi.encodeWithSelector(Pausable.EnforcedPause.selector));
        lendingPoolManager.updateLendingPoolWithdrawalConfiguration(
            lpd.lendingPool, LendingPoolWithdrawalConfiguration(1, 0)
        );

        vm.expectRevert(abi.encodeWithSelector(Pausable.EnforcedPause.selector));
        lendingPoolManager.addLendingPoolTrancheFixedTermDeposit(
            lpd.lendingPool, lpd.tranches[1], 4, INTEREST_RATE_FULL_PERCENT / 1000, false
        );

        vm.expectRevert(abi.encodeWithSelector(Pausable.EnforcedPause.selector));
        lendingPoolManager.updateLendingPoolTrancheFixedInterestStatus(
            lpd.lendingPool, configId, FixedTermDepositStatus.DISABLED
        );

        address[] memory users = new address[](1);
        users[0] = alice;
        bool[] memory allowed = new bool[](1);
        allowed[0] = true;
        vm.expectRevert(abi.encodeWithSelector(Pausable.EnforcedPause.selector));
        lendingPoolManager.updateFixedTermDepositAllowlist(lpd.lendingPool, configId, users, allowed);
        vm.stopPrank();

        vm.prank(admin);
        kasuController.unpause();

        vm.prank(poolManagerAccount);
        lendingPoolManager.updateLendingPoolWithdrawalConfiguration(
            lpd.lendingPool, LendingPoolWithdrawalConfiguration(1, 0)
        );
        assertEq(fixedTermDeposit.lendingPoolWithdrawalConfiguration(lpd.lendingPool).requestEpochsInAdvance, 1);
    }
}
