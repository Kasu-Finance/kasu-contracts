// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "../_utils/LockingTestUtils.sol";
import "../../../src/locking/KSULockBonus.sol";
import "../../shared/LegacyKSULockBonus.sol";
import "../../../src/locking/interfaces/IKSULockBonus.sol";

/**
 * @notice The Lite batch step for `KSULockBonus`: a plain `upgradeAndCall(bonus, new, "")` with no initializer. Lite
 * deploys the full bonus contract uninitialized and has no token to give; the upgrade must leave the proxy closed to
 * everyone (the new initializer runs only through the proxy admin) and uninitialized (`ksuLocking() == 0`, the Lite
 * batch's post-check probe).
 */
contract LiteKSULockBonusUpgradeTest is LockingTestUtils {
    /// OpenZeppelin v5 `Initializable` namespaced storage.
    bytes32 private constant INITIALIZABLE_SLOT = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    address internal proxy;

    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();
        // as on XDC: the old implementation behind a proxy, never initialized
        proxy = address(new TransparentUpgradeableProxy(address(new LegacyKSULockBonus()), address(proxyAdmin), ""));
    }

    function _upgradePlain() internal {
        ProxyAdmin perProxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
        address impl = address(new KSULockBonus());
        vm.prank(address(proxyAdmin));
        perProxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(proxy), impl, "");
    }

    function _version() internal view returns (uint64) {
        return uint64(uint256(vm.load(proxy, INITIALIZABLE_SLOT)));
    }

    function test_liteBonus_plainUpgrade_closedAndUninitialized() public {
        assertEq(_version(), 0);
        _upgradePlain();
        assertEq(_version(), 0, "the plain upgrade runs no initializer");
        assertEq(KSULockBonus(proxy).ksuLocking(), address(0));
        assertEq(address(KSULockBonus(proxy).ksuToken()), address(0));
        for (uint256 i; i < 2; ++i) {
            address caller = i == 0 ? alice : admin;
            vm.prank(caller);
            vm.expectRevert(abi.encodeWithSelector(IKSULockBonus.OnlyProxyAdmin.selector, caller));
            KSULockBonus(proxy).initialize(caller, IERC20(address(_ksu)));
        }
        // nothing to send and nobody to send it to
        vm.prank(alice);
        vm.expectRevert();
        KSULockBonus(proxy).sendBonus(1);
    }

    function test_liteBonus_plainUpgrade_afterOldInitializerRan_closedButAllowanceStays() public {
        vm.prank(alice);
        LegacyKSULockBonus(proxy).initialize(alice, IERC20(address(_ksu)));
        assertEq(_version(), 1);
        _upgradePlain();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IKSULockBonus.OnlyProxyAdmin.selector, alice));
        KSULockBonus(proxy).initialize(alice, IERC20(address(_ksu)));
        // an ERC-20 allowance granted by the old code is the token's state: the upgrade cannot revoke it, so the
        // builder reports it to the owner when it reads version 1
        assertEq(_ksu.allowance(proxy, alice), type(uint256).max);
    }

    function test_liteBonus_guardProbe_onlyTheNewCodeAnswers() public {
        bytes memory data = abi.encodeWithSignature("ksuLocking()");
        bytes32 zeroWord = keccak256(abi.encode(address(0)));
        // old code: no such getter, the call reverts
        (bool ok,) = proxy.staticcall(data);
        assertFalse(ok);
        _upgradePlain();
        bytes memory ret;
        (ok, ret) = proxy.staticcall(data);
        assertTrue(ok);
        assertEq(keccak256(ret), zeroWord);
    }
}
