// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "./BaseTestUtils.sol";
import "../../shared/MockERC20Permit.sol";
import "../../shared/MockUSDC.sol";
import "../../../src/locking/KSULockBonus.sol";
import "../../../src/locking/KSULocking.sol";
import "../../../src/shared/access/KasuController.sol";
import "../../shared/MockLendingPoolRegistry.sol";

abstract contract LockingTestUtils is BaseTestUtils {
    ERC20Permit internal _ksu;

    IKasuController internal _kasuController;
    IKSULocking internal _KSULocking;
    KSULockBonus internal _KSULockBonus;

    uint256 internal lockPeriod30 = 30 days;
    uint256 internal lockMultiplier30 = 5_00;
    uint256 internal ksuBonusMultiplier30 = 0;

    uint256 internal lockPeriod180 = 180 days;
    uint256 internal lockMultiplier180 = 25_00;
    uint256 internal ksuBonusMultiplier180 = 10_00;

    uint256 internal lockPeriod360 = 360 days;
    uint256 internal lockMultiplier360 = 50_00;
    uint256 internal ksuBonusMultiplier360 = 25_00;

    uint256 internal lockPeriod720 = 720 days;
    uint256 internal lockMultiplier720 = 100_00;
    uint256 internal ksuBonusMultiplier720 = 70_00;

    function test_utils() external pure {}

    function __locking_setUp() internal virtual {
        _ksu = new MockERC20Permit("KSU", "KSU", 18);

        KasuController kasuControllerImpl = new KasuController();
        TransparentUpgradeableProxy kasuControllerProxy =
            new TransparentUpgradeableProxy(address(kasuControllerImpl), address(proxyAdmin), "");
        _kasuController = KasuController(address(kasuControllerProxy));

        startHoax(admin);
        KasuController(address(_kasuController))
            .initialize(admin, address(0x1), address(new MockLendingPoolRegistry(address(_kasuController))));

        TransparentUpgradeableProxy ksuLockingProxy =
            new TransparentUpgradeableProxy(address(new KSULocking(_kasuController)), address(proxyAdmin), "");
        _KSULocking = KSULocking(address(ksuLockingProxy));

        KSULocking(address(_KSULocking)).initialize(_ksu, mockUsdc);

        _KSULocking.addLockPeriod(lockPeriod30, lockMultiplier30, ksuBonusMultiplier30);
        _KSULocking.addLockPeriod(lockPeriod180, lockMultiplier180, ksuBonusMultiplier180);
        _KSULocking.addLockPeriod(lockPeriod360, lockMultiplier360, ksuBonusMultiplier360);
        _KSULocking.addLockPeriod(lockPeriod720, lockMultiplier720, ksuBonusMultiplier720);

        _KSULocking.setCanEmitFees(admin, true);

        vm.stopPrank();
    }

    // ###  Helper Functions ###

    /// @dev Deploys a KSULockBonus proxy initialized atomically in the proxy constructor.
    function _deployKSULockBonus() internal returns (KSULockBonus) {
        TransparentUpgradeableProxy ksuLockBonusProxy = new TransparentUpgradeableProxy(
            address(new KSULockBonus()),
            address(proxyAdmin),
            abi.encodeCall(KSULockBonus.initialize, (address(_KSULocking), IERC20(address(_ksu))))
        );
        return KSULockBonus(address(ksuLockBonusProxy));
    }

    /// @dev Moves time past the fee warm-up, so that existing locks take part in the next fee emission.
    function _warmUpLocks() internal {
        skip(KSULocking(address(_KSULocking)).FEE_WARMUP_PERIOD() + 1 days);
    }

    function _lock(address sender, uint256 amount, uint256 lockPeriod_)
        internal
        prank(sender)
        returns (uint256 userLockId)
    {
        deal(address(_ksu), sender, amount, true);
        _ksu.approve(address(_KSULocking), amount);
        return _KSULocking.lock(amount, lockPeriod_);
    }

    function _emitFees(uint256 rewardAmount) internal prank(admin) {
        deal(address(mockUsdc), admin, rewardAmount, true);
        mockUsdc.approve(address(_KSULocking), rewardAmount);
        _KSULocking.emitFees(rewardAmount);
    }

    function _unlock(address sender, uint256 amount, uint256 userLockId) internal prank(sender) {
        _KSULocking.unlock(amount, userLockId);
    }

    function _unlockAll(address sender, uint256 userLockId) internal prank(sender) returns (uint256 totalAmount) {
        totalAmount = _KSULocking.userLock(sender, userLockId).amount;
        _KSULocking.unlock(totalAmount, userLockId);
    }

    function _claimFees(address sender) internal prank(sender) returns (uint256) {
        return _KSULocking.claimFees();
    }

    function _addBonusKSU(uint256 amount) internal prank(admin) {
        deal(address(_ksu), admin, amount, true);
        _ksu.transfer(address(_KSULockBonus), amount);
    }
}
