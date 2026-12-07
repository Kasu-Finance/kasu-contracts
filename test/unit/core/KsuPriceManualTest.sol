// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../../shared/MockLendingPoolRegistry.sol";
import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "@openzeppelin/contracts/access/IAccessControl.sol";
import "../../../src/core/KsuPriceManual.sol";
import "../../../src/shared/access/KasuController.sol";
import "../../../src/shared/access/Roles.sol";
import "../../shared/ManualKsuPrice.sol";

contract KsuPriceManualTest is Test {
    address internal admin = address(0xad1);
    address internal setter = address(0x5e7);
    address internal alice = address(0x1);
    address internal proxyAdminOwner = address(0xA0);

    KasuController internal controller;
    KsuPriceManual internal price;
    address internal priceProxy;
    address internal priceProxyAdmin;
    uint256 internal upgradeTime;

    function setUp() public {
        vm.warp(30 days);
        controller = KasuController(
            address(new TransparentUpgradeableProxy(address(new KasuController()), proxyAdminOwner, ""))
        );
        vm.startPrank(admin);
        controller.initialize(admin, address(0x1), address(new MockLendingPoolRegistry(address(controller))));
        controller.grantRole(ROLE_KSU_PRICE_SETTER, setter);
        vm.stopPrank();

        // a proxy that runs the open test mock; an outsider front-runs the upgrade with a 1-wei price
        priceProxy = address(new TransparentUpgradeableProxy(address(new ManualKsuPrice()), proxyAdminOwner, ""));
        vm.prank(alice);
        ManualKsuPrice(priceProxy).setKsuTokenPrice(1);
        priceProxyAdmin = address(uint160(uint256(vm.load(priceProxy, ERC1967Utils.ADMIN_SLOT))));

        // in-place upgrade to the production implementation, setting a trusted price atomically
        _upgradeAndCall(address(new KsuPriceManual(controller)), abi.encodeCall(KsuPriceManual.initializePrice, (2e18)));
        price = KsuPriceManual(priceProxy);
        upgradeTime = block.timestamp;
        skip(1 days);
    }

    function _upgradeAndCall(address impl, bytes memory data) internal {
        vm.prank(proxyAdminOwner);
        ProxyAdmin(priceProxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(priceProxy), impl, data);
    }

    function test_upgradeAndCall_overwritesFrontRunPrice_andRestartsInterval() public {
        assertEq(price.ksuTokenPrice(), 2e18);
        assertEq(uint256(vm.load(priceProxy, bytes32(0))), 2e18);
        assertEq(price.lastPriceUpdate(), upgradeTime);
    }

    function test_setterRightAfterUpgrade_reverts() public {
        // a setter cannot step from the trusted price in the upgrade block
        address mockProxy = address(new TransparentUpgradeableProxy(address(new ManualKsuPrice()), proxyAdminOwner, ""));
        address mockAdmin = address(uint160(uint256(vm.load(mockProxy, ERC1967Utils.ADMIN_SLOT))));
        address impl = address(new KsuPriceManual(controller));
        bytes memory data = abi.encodeCall(KsuPriceManual.initializePrice, (2e18));
        vm.prank(proxyAdminOwner);
        ProxyAdmin(mockAdmin).upgradeAndCall(ITransparentUpgradeableProxy(mockProxy), impl, data);

        vm.prank(setter);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceUpdateTooSoon.selector, block.timestamp + 1 days));
        KsuPriceManual(mockProxy).setKsuTokenPrice(2.4e18);
    }

    function test_initializePrice_strangerOrAdminDirect_reverts() public {
        // an upgraded but not yet initialized proxy: only its proxy admin may initialize it
        KsuPriceManual bare = KsuPriceManual(
            address(new TransparentUpgradeableProxy(address(new KsuPriceManual(controller)), proxyAdminOwner, ""))
        );
        address[2] memory callers = [alice, admin];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.OnlyProxyAdmin.selector, callers[i]));
            bare.initializePrice(3e18);
        }
        assertEq(bare.ksuTokenPrice(), 0);

        // the initialized proxy cannot be initialized again by anyone
        vm.prank(alice);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        price.initializePrice(3e18);
        assertEq(price.ksuTokenPrice(), 2e18);
    }

    function test_initializePrice_onlyOnce() public {
        address impl = address(new KsuPriceManual(controller));
        bytes memory data = abi.encodeCall(KsuPriceManual.initializePrice, (3e18));
        vm.prank(proxyAdminOwner);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        ProxyAdmin(priceProxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(priceProxy), impl, data);
        assertEq(price.ksuTokenPrice(), 2e18);
    }

    function test_initializePrice_outOfRange_revertsTheUpgrade() public {
        address mockProxy = address(new TransparentUpgradeableProxy(address(new ManualKsuPrice()), proxyAdminOwner, ""));
        address mockAdmin = address(uint160(uint256(vm.load(mockProxy, ERC1967Utils.ADMIN_SLOT))));
        address impl = address(new KsuPriceManual(controller));
        uint256 tooLow = price.MIN_KSU_PRICE() - 1;
        bytes memory data = abi.encodeCall(KsuPriceManual.initializePrice, (tooLow));
        vm.prank(proxyAdminOwner);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceOutOfRange.selector, tooLow));
        ProxyAdmin(mockAdmin).upgradeAndCall(ITransparentUpgradeableProxy(mockProxy), impl, data);
    }

    function test_initializePrice_freshProxyWithInitData() public {
        address impl = address(new KsuPriceManual(controller));
        KsuPriceManual fresh = KsuPriceManual(
            address(
                new TransparentUpgradeableProxy(
                    impl, proxyAdminOwner, abi.encodeCall(KsuPriceManual.initializePrice, (1.5e18))
                )
            )
        );
        assertEq(fresh.ksuTokenPrice(), 1.5e18);
        assertEq(fresh.lastPriceUpdate(), block.timestamp);
    }

    function test_initializePrice_onImplementation_reverts() public {
        KsuPriceManual impl = new KsuPriceManual(controller);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initializePrice(1e18);
    }

    function test_resetKsuTokenPrice_restartsSetterInterval() public {
        vm.prank(admin);
        price.resetKsuTokenPrice(3e18);
        assertEq(price.lastPriceUpdate(), block.timestamp);
        vm.prank(setter);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceUpdateTooSoon.selector, block.timestamp + 1 days));
        price.setKsuTokenPrice(3.3e18);
    }

    function test_mockSetterGone() public {
        // setKsuTokenPrice requires the price-setter role
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KSU_PRICE_SETTER
            )
        );
        price.setKsuTokenPrice(1);
    }

    function test_setKsuTokenPrice_withinBounds() public {
        vm.prank(setter);
        vm.expectEmit(true, false, false, true, priceProxy);
        emit KsuPriceManual.KsuTokenPriceSet(setter, 2e18, 2.4e18);
        price.setKsuTokenPrice(2.4e18); // +20%
        assertEq(price.ksuTokenPrice(), 2.4e18);
        assertEq(price.lastPriceUpdate(), block.timestamp);

        skip(1 days);
        vm.prank(setter);
        price.setKsuTokenPrice(1.92e18); // -20%
        assertEq(price.ksuTokenPrice(), 1.92e18);
    }

    function test_setKsuTokenPrice_tooLargeChange_reverts() public {
        vm.startPrank(setter);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceChangeTooLarge.selector, 2e18, 2.4e18 + 1));
        price.setKsuTokenPrice(2.4e18 + 1);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceChangeTooLarge.selector, 2e18, 1.6e18 - 1));
        price.setKsuTokenPrice(1.6e18 - 1);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceChangeTooLarge.selector, 2e18, 1));
        price.setKsuTokenPrice(1);
        vm.stopPrank();
    }

    function test_setKsuTokenPrice_tooSoon_reverts() public {
        vm.startPrank(setter);
        price.setKsuTokenPrice(2.2e18);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceUpdateTooSoon.selector, block.timestamp + 1 days));
        price.setKsuTokenPrice(2.3e18);
        skip(1 days - 1);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceUpdateTooSoon.selector, block.timestamp + 1));
        price.setKsuTokenPrice(2.3e18);
        skip(1);
        price.setKsuTokenPrice(2.3e18);
        vm.stopPrank();
    }

    function test_setKsuTokenPrice_adminWithoutSetterRole_reverts() public {
        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, admin, ROLE_KSU_PRICE_SETTER
            )
        );
        price.setKsuTokenPrice(2e18);
    }

    function test_setKsuTokenPrice_cannotLeaveRange() public {
        uint256 minPrice = price.MIN_KSU_PRICE();
        vm.prank(admin);
        price.resetKsuTokenPrice(minPrice);
        skip(1 days);
        vm.prank(setter);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceOutOfRange.selector, minPrice - 1));
        price.setKsuTokenPrice(minPrice - 1);
    }

    function test_setKsuTokenPrice_whenUnset_reverts() public {
        KsuPriceManual fresh = KsuPriceManual(
            address(new TransparentUpgradeableProxy(address(new KsuPriceManual(controller)), proxyAdminOwner, ""))
        );
        assertEq(fresh.ksuTokenPrice(), 0);
        vm.prank(setter);
        vm.expectRevert(KsuPriceManual.KsuPriceNotSet.selector);
        fresh.setKsuTokenPrice(1e18);

        vm.prank(admin);
        fresh.resetKsuTokenPrice(1e18);
        assertEq(fresh.ksuTokenPrice(), 1e18);
    }

    function test_resetKsuTokenPrice_onlyAdmin_andRange() public {
        vm.prank(setter);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, setter, ROLE_KASU_ADMIN)
        );
        price.resetKsuTokenPrice(5e18);

        vm.startPrank(admin);
        price.resetKsuTokenPrice(50e18); // any step inside the range
        assertEq(price.ksuTokenPrice(), 50e18);
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceOutOfRange.selector, 0));
        price.resetKsuTokenPrice(0);
        uint256 tooHigh = price.MAX_KSU_PRICE() + 1;
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceOutOfRange.selector, tooHigh));
        price.resetKsuTokenPrice(tooHigh);
        uint256 tooLow = price.MIN_KSU_PRICE() - 1;
        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceOutOfRange.selector, tooLow));
        price.resetKsuTokenPrice(tooLow);
        vm.stopPrank();
    }

    function test_constructor_zeroController_reverts() public {
        vm.expectRevert(ConfigurationAddressZero.selector);
        new KsuPriceManual(IKasuController(address(0)));
    }

    function testFuzz_setterStepIsBounded(uint256 newPrice) public {
        uint256 oldPrice = price.ksuTokenPrice();
        vm.prank(setter);
        try price.setKsuTokenPrice(newPrice) {
            assertLe(newPrice, oldPrice * 12 / 10);
            assertGe(newPrice, oldPrice * 8 / 10);
        } catch {
            assertEq(price.ksuTokenPrice(), oldPrice);
        }
    }
}
