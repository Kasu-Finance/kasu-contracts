// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "../../src/locking/KSULocking.sol";
import "../../src/locking/KSULockBonus.sol";
import "../shared/MockERC20Permit.sol";

interface ILiveKSULocking {
    function lock(uint256 amount, uint256 lockPeriod) external returns (uint256);
    function unlock(uint256 amount, uint256 userLockId) external;
    function totalSupply() external view returns (uint256);
    function userLock(address user, uint256 userLockId) external view returns (UserLock memory);
}

/**
 * @dev Stage LOCKSWITCH on live Base state: the token switch of the live KSULocking proxy, as the batch does it
 * (bonus `upgradeAndCall(initialize)`, then locking `upgradeAndCall(migrateKsuToken)`, both from the ProxyAdmin owner),
 * after a holder of the old token opened old-token locks of every kind on the live code. A stand-in token plays KASU.
 *
 * Skipped unless `FORK=1`. `LOCKSWITCH_FORK_URL`: an anvil fork of Base.
 */
contract KSULockingSwitchForkTest is Test {
    address private constant KSU_LOCKING = 0xB145C061684C701c2C018A3f322aa14F5A553CE1;
    address private constant KSU_LOCK_BONUS = 0xEEDE30AcF16caFf49c1a48F75185C67Be2e20B40;
    address private constant CONTROLLER = 0xb0D7Eb2D5036fB85A231D0E243a5b723BA5D2868;

    address private oldTokenHolder = makeAddr("oldTokenHolder");
    address private lender = makeAddr("lender");
    IERC20 private oldKsu;
    MockERC20Permit private kasu;

    function setUp() public {
        if (!vm.envOr("FORK", false)) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(vm.envString("LOCKSWITCH_FORK_URL"));
        oldKsu = IERC20(address(uint160(uint256(vm.load(KSU_LOCKING, bytes32(uint256(50)))))));
        kasu = new MockERC20Permit("Kasu", "KASU", 18);
    }

    function _admin(address proxy) private view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
    }

    function _upgradeAndCall(address proxy, address impl, bytes memory data) private returns (uint256 gasUsed) {
        ProxyAdmin pa = _admin(proxy);
        vm.prank(pa.owner());
        uint256 g = gasleft();
        pa.upgradeAndCall(ITransparentUpgradeableProxy(proxy), impl, data);
        gasUsed = g - gasleft();
    }

    function _oldLock(uint256 amount, uint256 period) private returns (uint256 id) {
        deal(address(oldKsu), oldTokenHolder, oldKsu.balanceOf(oldTokenHolder) + amount);
        vm.startPrank(oldTokenHolder);
        oldKsu.approve(KSU_LOCKING, amount);
        id = ILiveKSULocking(KSU_LOCKING).lock(amount, period);
        vm.stopPrank();
    }

    function test_fork_switch_withOldTokenLocksOfEveryKind() public {
        // the live proxy never ran the new code: the switch's precondition, and what the builder reads
        assertEq(uint256(vm.load(KSU_LOCKING, bytes32(uint256(64)))), 0, "lastActivatedDay slot set on the live proxy");
        uint256 supplyBefore = ILiveKSULocking(KSU_LOCKING).totalSupply();
        uint256 heldBefore = oldKsu.balanceOf(KSU_LOCKING);

        // locks of every kind on the live code (the live periods have no zero multiplier)
        _oldLock(19, 30 days); // 0 rKSU: below the rounding floor
        _oldLock(100 ether, 30 days); // partial unlock below leaves 19 wei and 0 rKSU
        _oldLock(1_000 ether, 720 days); // with rKSU (and the live old-token bonus, if any)
        for (uint256 i; i < 40; ++i) {
            _oldLock(1 + i, 30 days);
        }
        skip(30 days);
        vm.prank(oldTokenHolder);
        ILiveKSULocking(KSU_LOCKING).unlock(100 ether - 19, 1);
        _oldLock(7 ether, 180 days); // just before the switch
        uint256 holderLocks = 44;
        uint256 lockedOld = oldKsu.balanceOf(KSU_LOCKING) - heldBefore;
        assertGt(ILiveKSULocking(KSU_LOCKING).totalSupply(), supplyBefore);

        // the batch's two calls
        _upgradeAndCall(
            KSU_LOCK_BONUS,
            address(new KSULockBonus()),
            abi.encodeCall(KSULockBonus.initialize, (KSU_LOCKING, IERC20(address(kasu))))
        );
        uint256 gasSwitch = _upgradeAndCall(
            KSU_LOCKING,
            address(new KSULocking(IKasuController(CONTROLLER))),
            abi.encodeCall(KSULocking.migrateKsuToken, (ERC20Permit(address(kasu))))
        );
        emit log_named_uint("switch upgradeAndCall gas", gasSwitch);
        assertLt(gasSwitch, 250_000, "switch cost");

        KSULocking locking = KSULocking(KSU_LOCKING);
        assertEq(locking.ksuToken(), address(kasu));
        assertEq(locking.legacyKsuToken(), address(oldKsu));
        assertEq(locking.totalSupply(), 0);
        assertEq(locking.balanceOf(oldTokenHolder), 0);
        assertEq(locking.rKSUBalanceAt(oldTokenHolder, block.timestamp - 1), 0);
        assertEq(locking.userTotalDeposits(oldTokenHolder), 0);
        assertEq(locking.eligibleRKSUForFees(), 0);
        assertEq(locking.activeFeeShares(), 0);
        assertFalse(locking.canDistributeFees());
        for (uint256 id; id < holderLocks; ++id) {
            assertTrue(locking.isLegacyLock(oldTokenHolder, id));
        }

        // a lender locks the new token (no bonus funded in it)
        deal(address(kasu), lender, 500 ether, true);
        vm.startPrank(lender);
        kasu.approve(KSU_LOCKING, 500 ether);
        locking.lock(500 ether, 720 days);
        vm.stopPrank();
        assertEq(locking.totalSupply(), 500 ether);

        // the holder takes back only the old token
        skip(720 days);
        uint256 got = oldKsu.balanceOf(oldTokenHolder);
        vm.startPrank(oldTokenHolder);
        for (uint256 id; id < holderLocks; ++id) {
            uint256 amount = locking.userLock(oldTokenHolder, id).amount;
            if (amount > 0) locking.unlock(amount, id);
        }
        vm.stopPrank();
        assertEq(oldKsu.balanceOf(oldTokenHolder) - got, lockedOld);
        assertEq(kasu.balanceOf(oldTokenHolder), 0);
        assertEq(kasu.balanceOf(KSU_LOCKING), 500 ether);
        assertEq(oldKsu.balanceOf(KSU_LOCKING), heldBefore);
        assertEq(locking.legacyRKSUSupply(), supplyBefore);

        vm.prank(lender);
        locking.unlock(500 ether, 0);
        assertEq(kasu.balanceOf(lender), 500 ether);
    }
}
