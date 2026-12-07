// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/access/IAccessControl.sol";
import "../../../src/core/interfaces/IUserLoyaltyRewards.sol";
import "forge-std/Test.sol";
import {BaseTestUtils} from "../_utils/BaseTestUtils.sol";
import "../../../src/core/UserManager.sol";
import "../../../src/core/interfaces/ISystemVariables.sol";
import "../../../src/core/interfaces/lendingPool/ILendingPool.sol";
import "../../../src/locking/interfaces/IKSULocking.sol";

contract UserManagerMockTest is BaseTestUtils {
    ISystemVariables internal systemVariables;
    IKSULocking internal ksuLocking;
    UserManager internal userManager;
    IUserLoyaltyRewards internal userLoyaltyRewards;
    address internal lendingPoolManager;

    address lendingPool1 = address(0x1111);
    address pendingPool1 = address(0x11ff);
    address lendingPool2 = address(0x2222);
    address pendingPool2 = address(0x22ff);
    address lendingPool3 = address(0x3333);
    address pendingPool3 = address(0x33ff);
    address lendingPool4 = address(0x4444);
    address pendingPool4 = address(0x44ff);

    uint256[] loyaltyThresholds;

    function setUp() public {
        ksuLocking = IKSULocking(address(0xeeee));
        systemVariables = ISystemVariables(address(0xffff));
        lendingPoolManager = address(0x1234);
        userLoyaltyRewards = IUserLoyaltyRewards(address(0x9999));

        UserManager userManagerImpl = new UserManager(systemVariables, ksuLocking, userLoyaltyRewards);
        TransparentUpgradeableProxy userManagerProxy =
            new TransparentUpgradeableProxy(address(userManagerImpl), address(proxyAdmin), "");
        userManager = UserManager(address(userManagerProxy));

        userManager.initialize(lendingPoolManager);

        vm.mockCall(address(ksuLocking), abi.encodeWithSelector(IAccessControl.hasRole.selector), abi.encode(false));

        _mockDefaultLendingPool(lendingPool1, pendingPool1);
        _mockDefaultLendingPool(lendingPool2, pendingPool2);
        _mockDefaultLendingPool(lendingPool3, pendingPool3);
        _mockDefaultLendingPool(lendingPool4, pendingPool4);

        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.currentEpochNumber.selector),
            abi.encode(0)
        );

        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.isClearingTime.selector),
            abi.encode(false)
        );

        vm.mockCall(
            address(userLoyaltyRewards),
            abi.encodeWithSelector(IUserLoyaltyRewards.emitUserLoyaltyReward.selector),
            abi.encode()
        );

        _mockKSUPrice(2e18);

        loyaltyThresholds = new uint256[](2);
        loyaltyThresholds[0] = 1_00;
        loyaltyThresholds[1] = 3_00;

        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.loyaltyThresholds.selector),
            abi.encode(loyaltyThresholds)
        );

        vm.mockCall(address(ksuLocking), abi.encodeWithSelector(IERC20.balanceOf.selector), abi.encode(0));
        // the loyalty level reads the rKSU held before the epoch's clearing window (REFIX-5)
        vm.mockCall(address(ksuLocking), abi.encodeWithSelector(IKSULocking.rKSUBalanceAt.selector), abi.encode(0));
        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.nextEpochStartTimestamp.selector),
            abi.encode(1 weeks)
        );
        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.clearingPeriodLength.selector),
            abi.encode(1 days)
        );
    }

    function test_userRequestedDeposit() public {
        // ACT
        _userRequestedDeposit(alice, lendingPool1);
        _userRequestedDeposit(alice, lendingPool2);
        _userRequestedDeposit(alice, lendingPool2);

        // ASSERT
        address[] memory lendingPools = userManager.userLendingPools(alice);
        assertEq(lendingPools.length, 2);
        assertEq(lendingPools[0], lendingPool1);
        assertEq(lendingPools[1], lendingPool2);

        // ACT & ASSERT
        vm.expectRevert(ILendingPoolErrors.OnlyLendingPoolManager.selector);
        vm.prank(alice);
        userManager.userRequestedDeposit(alice, lendingPool1);
    }

    function test_userLoyaltyLevel_defaultState_shouldReturnZero() public {
        // ACT
        (uint256 currentEpoch, uint256 loyaltyLevel) = userManager.userLoyaltyLevel(alice);

        // ASSERT
        assertEq(currentEpoch, 0);
        assertEq(loyaltyLevel, 0);
    }

    function test_userLoyaltyLevel1() public {
        // ARRANGE
        uint256 aliceAvailableBalance = 850 * 1e6;
        uint256 alicePendingDeposit = 150 * 1e6;
        uint256 aliceRKSU = 5 * 1e18;

        _mockUserLendingPoolBalance(alice, lendingPool1, aliceAvailableBalance, alicePendingDeposit);
        _mockRKSU(alice, aliceRKSU);

        _userRequestedDeposit(alice, lendingPool1);

        // ACT
        (uint256 currentEpoch, uint256 loyaltyLevel) = userManager.userLoyaltyLevel(alice);

        // ASSERT
        // 1000 USDC deposits
        // 10 USDC worth of rKSU
        // ratio = 1%

        assertEq(currentEpoch, 0);
        assertEq(loyaltyLevel, 1);
    }

    /// REFIX-5: the level reads the rKSU held just before the epoch's clearing window opened, not the live balance.
    function test_userLoyaltyLevel_readsRKSUBeforeClearingWindow() public {
        _mockUserLendingPoolBalance(alice, lendingPool1, 850 * 1e6, 150 * 1e6);
        _userRequestedDeposit(alice, lendingPool1);
        // rKSU locked during the window: live balance 5 rKSU, none when the window opened
        vm.mockCall(address(ksuLocking), abi.encodeWithSelector(IERC20.balanceOf.selector, alice), abi.encode(5 * 1e18));
        vm.expectCall(address(ksuLocking), abi.encodeCall(IKSULocking.rKSUBalanceAt, (alice, 1 weeks - 1 days - 1)));
        (, uint256 loyaltyLevel) = userManager.userLoyaltyLevel(alice);
        assertEq(loyaltyLevel, 0, "rKSU locked during the window does not count");

        // held when the window opened: counts
        _mockRKSU(alice, 5 * 1e18);
        (, loyaltyLevel) = userManager.userLoyaltyLevel(alice);
        assertEq(loyaltyLevel, 1);
    }

    function test_userLoyaltyLevel2() public {
        // ARRANGE
        uint256 aliceAvailableBalance = 850 * 1e6;
        uint256 alicePendingDeposit = 150 * 1e6;
        uint256 aliceRKSU = 15 * 1e18;

        _mockUserLendingPoolBalance(alice, lendingPool1, aliceAvailableBalance, alicePendingDeposit);
        _mockRKSU(alice, aliceRKSU);

        _userRequestedDeposit(alice, lendingPool1);

        // ACT
        (uint256 currentEpoch, uint256 loyaltyLevel) = userManager.userLoyaltyLevel(alice);

        // ASSERT
        // 1000 USDC deposits
        // 30 USDC worth of rKSU
        // ratio = 3%

        assertEq(currentEpoch, 0);
        assertEq(loyaltyLevel, 2);
    }

    function test_userTotalPendingAndActiveDepositedAmount() public {
        // ARRANGE
        uint256 aliceAvailableBalance1 = 850 * 1e6;
        uint256 aliceAvailableBalance2 = 150 * 1e6;
        uint256 alicePendingDeposit1 = 120 * 1e6;
        uint256 alicePendingDeposit2 = 10 * 1e6;

        uint256 currentEpoch = systemVariables.currentEpochNumber();

        _mockUserLendingPoolBalanceWithEpoch(
            alice, lendingPool1, aliceAvailableBalance1, alicePendingDeposit1, currentEpoch + 1
        );
        _mockUserLendingPoolBalanceWithEpoch(
            alice, lendingPool2, aliceAvailableBalance2, alicePendingDeposit2, currentEpoch
        );

        _userRequestedDeposit(alice, lendingPool1);
        _userRequestedDeposit(alice, lendingPool2);

        // ACT
        vm.expectCall(pendingPool1, abi.encodeCall(IPendingPool.userPendingDepositAmount, (alice, currentEpoch + 1)));
        (uint256 activeDepositAmount, uint256 pendingDepositAmount) =
            userManager.userTotalPendingAndActiveDepositedAmount(alice);
        vm.expectCall(pendingPool1, abi.encodeCall(IPendingPool.userPendingDepositAmount, (alice, currentEpoch)));
        (uint256 activeDepositAmountCurrent, uint256 pendingDepositAmountCurrent) =
            userManager.userTotalPendingAndActiveDepositedAmountForCurrentEpoch(alice);

        // ASSERT
        assertEq(activeDepositAmount, aliceAvailableBalance1 + aliceAvailableBalance2);
        assertEq(pendingDepositAmount, alicePendingDeposit1);
        assertEq(activeDepositAmountCurrent, aliceAvailableBalance1 + aliceAvailableBalance2);
        assertEq(pendingDepositAmountCurrent, alicePendingDeposit2);
    }

    function test_batchCalculateUserLoyaltyLevels_emitUserLoyaltyReward() public {
        // ARRANGE
        uint256 aliceAvailableBalance1 = 850 * 1e6;
        uint256 aliceAvailableBalance2 = 150 * 1e6;
        uint256 alicePendingDeposit1 = 120 * 1e6;
        uint256 aliceRKSU = 15 * 1e18;

        _mockUserLendingPoolBalance(alice, lendingPool1, aliceAvailableBalance1, alicePendingDeposit1);
        _mockUserLendingPoolBalance(alice, lendingPool2, aliceAvailableBalance2, 0);
        _mockRKSU(alice, aliceRKSU);

        _userRequestedDeposit(alice, lendingPool1);
        _userRequestedDeposit(alice, lendingPool2);

        uint256 expectedLoyaltyLevel = 2;
        uint256 currentEpoch = systemVariables.currentEpochNumber();

        vm.mockCall(
            address(systemVariables), abi.encodeWithSelector(ISystemVariables.isClearingTime.selector), abi.encode(true)
        );

        // ACT & ASSERT
        vm.expectCall(
            address(userLoyaltyRewards),
            abi.encodeCall(
                IUserLoyaltyRewards.emitUserLoyaltyReward,
                (alice, currentEpoch, expectedLoyaltyLevel, aliceAvailableBalance1 + aliceAvailableBalance2, 2e18)
            )
        );
        userManager.batchCalculateUserLoyaltyLevels(1);
    }

    function test_updateUserLendingPools_removeUserIfItHasNoDeposits() public {
        // ARRANGE
        _userRequestedDeposit(alice, lendingPool1);
        _userRequestedDeposit(alice, lendingPool2);
        _userRequestedDeposit(alice, lendingPool3);
        _userRequestedDeposit(alice, lendingPool4);
        address[] memory allUsersBefore = userManager.allUsers();
        assertEq(allUsersBefore.length, 1);

        address[] memory userLendingPoolBefore = userManager.userLendingPools(alice);
        assertEq(userLendingPoolBefore.length, 4);

        // ACT
        userManager.updateUserLendingPools(0, 0);

        // ASSERT
        address[] memory allUsers = userManager.allUsers();
        assertEq(allUsers.length, 0);

        address[] memory userLendingPool = userManager.userLendingPools(alice);
        assertEq(userLendingPool.length, 0);
    }

    function test_updateUserLendingPools_removeMultipleUsers() public {
        // ARRANGE
        _userRequestedDeposit(alice, lendingPool1);
        _userRequestedDeposit(bob, lendingPool1);
        _userRequestedDeposit(carol, lendingPool1);
        address[] memory allUsersBefore = userManager.allUsers();
        assertEq(allUsersBefore.length, 3);

        // ACT
        userManager.updateUserLendingPools(0, type(uint256).max);

        // ASSERT
        address[] memory allUsers = userManager.allUsers();
        assertEq(allUsers.length, 0);
    }

    function test_updateUserLendingPools_removeSelectedUsers() public {
        // ARRANGE
        _userRequestedDeposit(alice, lendingPool1);
        _userRequestedDeposit(alice, lendingPool1);

        _userRequestedDeposit(bob, lendingPool1);
        _userRequestedDeposit(bob, lendingPool2);

        _userRequestedDeposit(carol, lendingPool1);
        _userRequestedDeposit(carol, lendingPool4);

        _userRequestedDeposit(david, lendingPool1);
        _userRequestedDeposit(david, lendingPool2);
        _userRequestedDeposit(david, lendingPool3);

        _userRequestedDeposit(user5, lendingPool1);

        _mockUserLendingPoolBalance(bob, lendingPool1, 100 * 1e6, 0);
        _mockUserLendingPoolBalance(david, lendingPool2, 0, 100 * 1e6);
        _mockUserLendingPoolBalance(david, lendingPool3, 1, 0);

        // ACT
        userManager.updateUserLendingPools(3, 4);
        userManager.updateUserLendingPools(0, 2);

        // ASSERT
        address[] memory allUsers = userManager.allUsers();
        assertEq(allUsers.length, 2);
        assertEq(allUsers[0], david);
        assertEq(allUsers[1], bob);

        address[] memory userLendingPools = userManager.userLendingPools(alice);
        assertEq(userLendingPools.length, 0);

        userLendingPools = userManager.userLendingPools(bob);
        assertEq(userLendingPools.length, 1);
        assertEq(userLendingPools[0], lendingPool1);

        userLendingPools = userManager.userLendingPools(carol);
        assertEq(userLendingPools.length, 0);

        userLendingPools = userManager.userLendingPools(david);
        assertEq(userLendingPools.length, 2);
        assertEq(userLendingPools[0], lendingPool3);
        assertEq(userLendingPools[1], lendingPool2);

        userLendingPools = userManager.userLendingPools(user5);
        assertEq(userLendingPools.length, 0);
    }

    function test_updateUserLendingPools_revertIfCalledDuringClearing() public {
        // ARRANGE
        vm.mockCall(
            address(systemVariables), abi.encodeWithSelector(ISystemVariables.isClearingTime.selector), abi.encode(true)
        );

        // ACT & ASSERT
        vm.expectRevert(CannotExecuteDuringClearingTime.selector);
        userManager.updateUserLendingPools(0, 0);
    }

    function test_updateUserLendingPools_revertIfFromIndexIsMoreThanToIndex() public {
        // ARRANGE
        _userRequestedDeposit(alice, lendingPool1);
        _userRequestedDeposit(bob, lendingPool1);
        _userRequestedDeposit(carol, lendingPool1);
        _userRequestedDeposit(david, lendingPool1);

        // ACT & ASSERT
        vm.expectRevert(IUserManager.BadUserIndex.selector);
        userManager.updateUserLendingPools(3, 2);
    }

    function _userRequestedDeposit(address user, address lendingPool) internal prank(lendingPoolManager) {
        userManager.userRequestedDeposit(user, lendingPool);
    }

    function _mockDefaultLendingPool(address lendingPool, address pendingPool) internal {
        vm.mockCall(
            address(lendingPool), abi.encodeWithSelector(ILendingPool.userBalance.selector), abi.encode(uint256(0))
        );

        vm.mockCall(
            address(lendingPool), abi.encodeWithSelector(ILendingPool.pendingPool.selector), abi.encode(pendingPool)
        );

        vm.mockCall(
            address(pendingPool),
            abi.encodeWithSelector(IPendingPool.userPendingDepositAmount.selector),
            abi.encode(uint256(0))
        );
    }

    function _mockUserLendingPoolBalanceWithEpoch(
        address user,
        address lendingPool,
        uint256 userAvailableBalance,
        uint256 pendingDeposit,
        uint256 epochId
    ) internal {
        vm.mockCall(
            address(lendingPool), abi.encodeCall(ILendingPool.userBalance, (user)), abi.encode(userAvailableBalance)
        );

        address pendingPool = ILendingPool(lendingPool).pendingPool();

        vm.mockCall(
            address(pendingPool),
            abi.encodeCall(IPendingPool.userPendingDepositAmount, (user, epochId)),
            abi.encode(pendingDeposit)
        );
    }

    function _mockUserLendingPoolBalance(
        address user,
        address lendingPool,
        uint256 userAvailableBalance,
        uint256 pendingDeposit
    ) internal {
        uint256 epochId = systemVariables.currentEpochNumber() + 1;
        _mockUserLendingPoolBalanceWithEpoch(user, lendingPool, userAvailableBalance, pendingDeposit, epochId);
    }

    function _mockRKSU(address user, uint256 rKSUBalance) internal {
        vm.mockCall(
            address(ksuLocking), abi.encodeWithSelector(IERC20.balanceOf.selector, user), abi.encode(rKSUBalance)
        );
        vm.mockCall(
            address(ksuLocking),
            abi.encodeWithSelector(IKSULocking.rKSUBalanceAt.selector, user, 1 weeks - 1 days - 1),
            abi.encode(rKSUBalance)
        );
    }

    function _mockKSUPrice(uint256 ksuPrice) internal {
        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.ksuEpochTokenPrice.selector),
            abi.encode(ksuPrice)
        );
        // M-04: _loyaltyParameters reads ksuEpochTokenPriceFresh in the view-safe path
        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.ksuEpochTokenPriceFresh.selector),
            abi.encode(ksuPrice)
        );
        // M-04: batchCalculateUserLoyaltyLevels self-heals by calling updateKsuEpochTokenPrice
        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.updateKsuEpochTokenPrice.selector),
            abi.encode()
        );
    }

    // M-04: clearing path must self-heal by calling SystemVariables.updateKsuEpochTokenPrice.
    function test_M04_batchCalculateUserLoyaltyLevels_callsUpdateKsuEpochTokenPrice() public {
        _userRequestedDeposit(alice, lendingPool1);

        vm.mockCall(
            address(systemVariables), abi.encodeWithSelector(ISystemVariables.isClearingTime.selector), abi.encode(true)
        );

        vm.expectCall(address(systemVariables), abi.encodeCall(ISystemVariables.updateKsuEpochTokenPrice, ()));
        userManager.batchCalculateUserLoyaltyLevels(1);
    }

    /* ========== batch 2026-11, stage LOYALTY (F12, F13) ========== */

    function _arrangeLevel2Alice() internal returns (uint256 activeAmount) {
        activeAmount = 1000 * 1e6;
        _mockUserLendingPoolBalance(alice, lendingPool1, activeAmount, 0);
        _mockRKSU(alice, 15 * 1e18); // 30 USDC of rKSU at 2.0 = 3% -> level 2
        _userRequestedDeposit(alice, lendingPool1);
        vm.mockCall(
            address(systemVariables), abi.encodeWithSelector(ISystemVariables.isClearingTime.selector), abi.encode(true)
        );
    }

    function _mockSnapshotAndLive(uint256 snapshot, uint256 live) internal {
        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.ksuEpochTokenPrice.selector),
            abi.encode(snapshot)
        );
        vm.mockCall(
            address(systemVariables),
            abi.encodeWithSelector(ISystemVariables.ksuEpochTokenPriceFresh.selector),
            abi.encode(live)
        );
    }

    /// F12: the batch prices levels and rewards with the epoch snapshot (after writing it), never the fresh/live
    /// fallback, and hands the same price to the rewards contract.
    function test_F12_batch_usesEpochSnapshotForLevelAndReward() public {
        uint256 activeAmount = _arrangeLevel2Alice();
        // live price 1000x lower would give level 0; the snapshot gives level 2
        _mockSnapshotAndLive(2e18, 2e15);

        vm.expectCall(
            address(userLoyaltyRewards),
            abi.encodeCall(IUserLoyaltyRewards.emitUserLoyaltyReward, (alice, 0, 2, activeAmount, 2e18))
        );
        userManager.batchCalculateUserLoyaltyLevels(1);

        assertEq(userManager.calculatedUserEpochLoyaltyLevel(alice, 0), 2);
    }

    /// F13: no stored snapshot value reverts the batch; an unusable one gives level 0 (even to a user that would be
    /// at the top level) and is passed on so the rewards contract credits nothing.
    function test_F13_batch_unusableSnapshotGivesLevelZeroAndNeverReverts() public {
        uint256 activeAmount = _arrangeLevel2Alice();
        _mockRKSU(alice, type(uint256).max); // the former checked multiplication overflowed here
        _mockRKSU(bob, 1e18);
        _mockUserLendingPoolBalance(bob, lendingPool1, 0, 0); // rKSU and no deposit: formerly the top level
        _userRequestedDeposit(bob, lendingPool1);

        uint256[5] memory prices = [uint256(0), 1, KSU_PRICE_MIN - 1, KSU_PRICE_MAX + 1, type(uint256).max];
        for (uint256 i; i < prices.length; ++i) {
            uint256 epoch = i + 1;
            vm.mockCall(
                address(systemVariables),
                abi.encodeWithSelector(ISystemVariables.currentEpochNumber.selector),
                abi.encode(epoch)
            );
            _mockUserLendingPoolBalanceWithEpoch(alice, lendingPool1, activeAmount, 0, epoch);
            _mockSnapshotAndLive(prices[i], 2e18);

            vm.expectCall(
                address(userLoyaltyRewards),
                abi.encodeCall(IUserLoyaltyRewards.emitUserLoyaltyReward, (alice, epoch, 0, activeAmount, prices[i]))
            );
            userManager.batchCalculateUserLoyaltyLevels(10);

            assertTrue(userManager.areUserEpochLoyaltyLevelProcessed(epoch));
            assertEq(userManager.calculatedUserEpochLoyaltyLevel(alice, epoch), 0);
            assertEq(userManager.calculatedUserEpochLoyaltyLevel(bob, epoch), 0);
        }
    }

    /// F13: at the highest usable price, the largest rKSU balance still does not overflow and keeps its level.
    function test_F13_batch_maxPriceAndMaxRKSUDoesNotRevert() public {
        _arrangeLevel2Alice();
        _mockRKSU(alice, type(uint256).max);
        _mockSnapshotAndLive(KSU_PRICE_MAX, KSU_PRICE_MAX);

        userManager.batchCalculateUserLoyaltyLevels(1);

        assertEq(userManager.calculatedUserEpochLoyaltyLevel(alice, 0), 2);
    }

    /// Property: for any snapshot price, rKSU balance and deposit, the batch completes; the level is 0 whenever the
    /// price is outside the usable range.
    function testFuzz_F13_batch_neverRevertsOnPrice(uint256 price, uint256 rKSU, uint128 active, uint128 pending)
        public
    {
        _mockUserLendingPoolBalance(alice, lendingPool1, active, pending);
        _mockRKSU(alice, rKSU);
        _userRequestedDeposit(alice, lendingPool1);
        vm.mockCall(
            address(systemVariables), abi.encodeWithSelector(ISystemVariables.isClearingTime.selector), abi.encode(true)
        );
        _mockSnapshotAndLive(price, price);

        userManager.batchCalculateUserLoyaltyLevels(1);

        assertTrue(userManager.areUserEpochLoyaltyLevelProcessed(0));
        if (price < KSU_PRICE_MIN || price > KSU_PRICE_MAX) {
            assertEq(userManager.calculatedUserEpochLoyaltyLevel(alice, 0), 0);
        }
        (, uint8 viewLevel) = userManager.userLoyaltyLevel(alice);
        assertEq(viewLevel, userManager.calculatedUserEpochLoyaltyLevel(alice, 0));
    }

    /// The view previews with the fresh price (the price the snapshot would take now), unusable included.
    function test_userLoyaltyLevel_viewUsesFreshPriceAndHandlesUnusable() public {
        _arrangeLevel2Alice();
        _mockSnapshotAndLive(2e18, 2e18);
        (, uint8 level) = userManager.userLoyaltyLevel(alice);
        assertEq(level, 2);

        _mockSnapshotAndLive(2e18, type(uint256).max);
        (, level) = userManager.userLoyaltyLevel(alice);
        assertEq(level, 0);
    }
}
