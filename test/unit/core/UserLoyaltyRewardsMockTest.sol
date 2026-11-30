// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "../../../src/shared/interfaces/IKasuController.sol";
import "../../../src/core/UserLoyaltyRewards.sol";
import "../../shared/ManualKsuPrice.sol";
import "../../shared/MockERC20Permit.sol";
import {BaseTestUtils} from "../_utils/BaseTestUtils.sol";
import "forge-std/Test.sol";

contract UserLoyaltyRewardsMockTest is BaseTestUtils {
    ManualKsuPrice internal _mockKsuPrice;
    MockERC20Permit internal _ksu;
    IKasuController internal _kasuController;
    address internal _userManager;

    UserLoyaltyRewards internal _userLoyaltyRewards;

    function setUp() public {
        _mockKsuPrice = new ManualKsuPrice();
        _ksu = new MockERC20Permit("Kasu", "KSU", 18);
        _kasuController = IKasuController(address(0xcccc));
        _userManager = address(0xdddd);

        UserLoyaltyRewards userLoyaltyRewardsImpl = new UserLoyaltyRewards(_mockKsuPrice, _ksu, _kasuController);
        TransparentUpgradeableProxy userLoyaltyRewardsProxy =
            new TransparentUpgradeableProxy(address(userLoyaltyRewardsImpl), address(proxyAdmin), "");
        _userLoyaltyRewards = UserLoyaltyRewards(address(userLoyaltyRewardsProxy));

        _userLoyaltyRewards.initialize(_userManager, true);

        vm.mockCall(
            address(_kasuController), abi.encodeWithSelector(IAccessControl.hasRole.selector), abi.encode(false)
        );

        vm.mockCall(
            address(_kasuController), abi.encodeCall(IAccessControl.hasRole, (ROLE_KASU_ADMIN, admin)), abi.encode(true)
        );

        vm.prank(admin);
        _userLoyaltyRewards.setEpochRewardCaps(1_000 * 1e18, 1_000_000 * 1e18);
    }

    function test_setRewardRatesPerLoyaltyLevel() public {
        // ARRANGE
        LoyaltyEpochRewardRateInput[] memory loyaltyEpochRewardRatesInput = new LoyaltyEpochRewardRateInput[](2);
        loyaltyEpochRewardRatesInput[0] = LoyaltyEpochRewardRateInput(1, 100);
        loyaltyEpochRewardRatesInput[1] = LoyaltyEpochRewardRateInput(2, 200);

        // ACT
        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(loyaltyEpochRewardRatesInput);

        // ASSERT
        uint256 epochRewardRate0 = _userLoyaltyRewards.loyaltyEpochRewardRates(0);
        uint256 epochRewardRate1 = _userLoyaltyRewards.loyaltyEpochRewardRates(1);
        uint256 epochRewardRate2 = _userLoyaltyRewards.loyaltyEpochRewardRates(2);

        assertEq(epochRewardRate0, 0);
        assertEq(epochRewardRate1, 100);
        assertEq(epochRewardRate2, 200);

        // ACT & ASSERT
        loyaltyEpochRewardRatesInput[0] = LoyaltyEpochRewardRateInput(1, INTEREST_RATE_FULL_PERCENT / 20 + 1);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(InvalidConfiguration.selector));
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(loyaltyEpochRewardRatesInput);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN)
        );
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(loyaltyEpochRewardRatesInput);
    }

    function test_setDoEmitRewards() public {
        // ARRANGE
        vm.startPrank(admin);
        _userLoyaltyRewards.setDoEmitRewards(true);
        bool doEmitRewards = _userLoyaltyRewards.doEmitRewards();
        assertEq(doEmitRewards, true);

        // ACT
        _userLoyaltyRewards.setDoEmitRewards(false);

        // ASSERT
        doEmitRewards = _userLoyaltyRewards.doEmitRewards();
        assertEq(doEmitRewards, false);

        // ACT

        _userLoyaltyRewards.setDoEmitRewards(true);

        // ASSERT
        doEmitRewards = _userLoyaltyRewards.doEmitRewards();
        assertEq(doEmitRewards, true);

        // ACT & ASSERT
        vm.startPrank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN)
        );
        _userLoyaltyRewards.setDoEmitRewards(true);
    }

    function test_emitUserLoyaltyReward() public {
        // ARRANGE
        LoyaltyEpochRewardRateInput[] memory loyaltyEpochRewardRatesInput = new LoyaltyEpochRewardRateInput[](2);
        loyaltyEpochRewardRatesInput[0] = LoyaltyEpochRewardRateInput(1, 1e15); // 0.1% per epoch
        loyaltyEpochRewardRatesInput[1] = LoyaltyEpochRewardRateInput(2, 2e15); // 0.2% per epoch

        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(loyaltyEpochRewardRatesInput);

        uint256 aliceDeposited = 1000 * 1e6;
        uint256 aliceLoyalty = 0;

        uint256 bobDeposited = 1000 * 1e6;
        uint256 bobLoyalty = 1;

        uint256 carolDeposited = 10000 * 1e6;
        uint256 carolLoyalty = 2;

        // KSU token price is 2.0 USDC
        uint256 tokenPrice = 2e18;
        _mockKsuPrice.setKsuTokenPrice(tokenPrice);

        // ACT
        vm.startPrank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(alice, 0, aliceLoyalty, aliceDeposited, tokenPrice);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 0, bobLoyalty, bobDeposited, tokenPrice);
        _userLoyaltyRewards.emitUserLoyaltyReward(carol, 0, carolLoyalty, carolDeposited, tokenPrice);

        // ASSERT

        // 1000 * 0.1% / 2.0 = 0.5
        uint256 bobReward = 0.5 * 1e18;

        // 10000 * 0.2% / 2.0 = 10
        uint256 carolReward = 10 * 1e18;

        assertEq(_userLoyaltyRewards.userRewards(alice), 0);
        assertEq(_userLoyaltyRewards.userRewards(bob), bobReward);
        assertEq(_userLoyaltyRewards.userRewards(carol), carolReward);
        assertEq(_userLoyaltyRewards.totalUnclaimedRewards(), bobReward + carolReward);

        // ACT & ASSERT
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(IUserLoyaltyRewards.OnlyUserManager.selector));
        _userLoyaltyRewards.emitUserLoyaltyReward(alice, 0, aliceLoyalty, aliceDeposited, tokenPrice);
    }

    function test_emitUserLoyaltyRewardBatch_manualTokenPrice() public {
        // ARRANGE
        LoyaltyEpochRewardRateInput[] memory loyaltyEpochRewardRatesInput = new LoyaltyEpochRewardRateInput[](2);
        loyaltyEpochRewardRatesInput[0] = LoyaltyEpochRewardRateInput(1, 1e15); // 0.1% per epoch
        loyaltyEpochRewardRatesInput[1] = LoyaltyEpochRewardRateInput(2, 2e15); // 0.2% per epoch

        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(loyaltyEpochRewardRatesInput);

        uint256 aliceDeposited = 1000 * 1e6;
        uint256 aliceLoyalty = 0;

        uint256 bobDeposited = 1000 * 1e6;
        uint256 bobLoyalty = 1;

        uint256 carolDeposited = 10000 * 1e6;
        uint256 carolLoyalty = 2;

        // contract KSU token price is 1.0 USDC
        uint256 tokenPrice = 1e18;
        _mockKsuPrice.setKsuTokenPrice(tokenPrice);

        // ACT

        // manual KSU token price is 2.0 USDC
        uint256 manualTokenPrice = 2e18;
        UserRewardInput[] memory userRewardInputs = new UserRewardInput[](3);
        userRewardInputs[0] = UserRewardInput(alice, 0, aliceLoyalty, aliceDeposited);
        userRewardInputs[1] = UserRewardInput(bob, 0, bobLoyalty, bobDeposited);
        userRewardInputs[2] = UserRewardInput(carol, 0, carolLoyalty, carolDeposited);
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(100 * 1e18, 1000 * 1e18);
        vm.prank(admin);
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(userRewardInputs, manualTokenPrice);

        // ASSERT

        // 1000 * 0.1% / 2.0 = 0.5
        uint256 bobReward = 0.5 * 1e18;

        // 10000 * 0.2% / 2.0 = 10
        uint256 carolReward = 10 * 1e18;

        assertEq(_userLoyaltyRewards.userRewards(alice), 0);
        assertEq(_userLoyaltyRewards.userRewards(bob), bobReward);
        assertEq(_userLoyaltyRewards.userRewards(carol), carolReward);
        assertEq(_userLoyaltyRewards.totalUnclaimedRewards(), bobReward + carolReward);

        // ACT & ASSERT
        vm.startPrank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN)
        );
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(userRewardInputs, tokenPrice);
    }

    function test_emitUserLoyaltyRewardBatch_zeroPriceReverts_livePriceNeverUsed() public {
        // ARRANGE
        LoyaltyEpochRewardRateInput[] memory loyaltyEpochRewardRatesInput = new LoyaltyEpochRewardRateInput[](2);
        loyaltyEpochRewardRatesInput[0] = LoyaltyEpochRewardRateInput(1, 1e15); // 0.1% per epoch
        loyaltyEpochRewardRatesInput[1] = LoyaltyEpochRewardRateInput(2, 2e15); // 0.2% per epoch

        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(loyaltyEpochRewardRatesInput);

        uint256 aliceDeposited = 1000 * 1e6;
        uint256 aliceLoyalty = 0;

        uint256 bobDeposited = 1000 * 1e6;
        uint256 bobLoyalty = 1;

        uint256 carolDeposited = 10000 * 1e6;
        uint256 carolLoyalty = 2;

        // contract KSU token price is 1.0 USDC
        uint256 tokenPrice = 2e18;
        _mockKsuPrice.setKsuTokenPrice(tokenPrice);

        // ACT

        UserRewardInput[] memory userRewardInputs = new UserRewardInput[](3);
        userRewardInputs[0] = UserRewardInput(alice, 0, aliceLoyalty, aliceDeposited);
        userRewardInputs[1] = UserRewardInput(bob, 0, bobLoyalty, bobDeposited);
        userRewardInputs[2] = UserRewardInput(carol, 0, carolLoyalty, carolDeposited);
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(100 * 1e18, 1000 * 1e18);

        // F12: a zero price no longer falls back to the live price
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IUserLoyaltyRewards.KsuPriceOutOfRange.selector, 0));
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(userRewardInputs, 0);

        assertEq(_userLoyaltyRewards.totalUnclaimedRewards(), 0);

        // ACT & ASSERT
        vm.startPrank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN)
        );
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(userRewardInputs, tokenPrice);
    }

    function test_claimReward() public {
        // ARRANGE
        LoyaltyEpochRewardRateInput[] memory loyaltyEpochRewardRatesInput = new LoyaltyEpochRewardRateInput[](2);
        loyaltyEpochRewardRatesInput[0] = LoyaltyEpochRewardRateInput(1, 1e15); // 0.1% per epoch
        loyaltyEpochRewardRatesInput[1] = LoyaltyEpochRewardRateInput(2, 2e15); // 0.2% per epoch

        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(loyaltyEpochRewardRatesInput);

        // KSU token price is 2.0 USDC
        _mockKsuPrice.setKsuTokenPrice(2e18);

        vm.startPrank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(alice, 0, 0, 1000 * 1e6, 2e18);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 0, 1, 1000 * 1e6, 2e18);
        _userLoyaltyRewards.emitUserLoyaltyReward(carol, 0, 2, 10000 * 1e6, 2e18);
        vm.stopPrank();

        // 1000 * 0.1% / 2.0 = 0.5
        uint256 bobReward = 0.5 * 1e18;

        // 10000 * 0.2% / 2.0 = 10
        uint256 carolReward = 10 * 1e18;

        // ACT
        vm.prank(bob);
        _userLoyaltyRewards.claimReward(type(uint256).max);

        // ASSERT
        assertEq(_ksu.balanceOf(bob), 0);

        // ARRANGE
        _ksu.mint(address(_userLoyaltyRewards), 1000 * 1e18);

        // ACT
        vm.prank(alice);
        _userLoyaltyRewards.claimReward(type(uint256).max);
        vm.prank(bob);
        _userLoyaltyRewards.claimReward(type(uint256).max);
        vm.prank(carol);
        uint256 carolPartialReward = 4 * 1e18;
        _userLoyaltyRewards.claimReward(carolPartialReward);

        // ASSERT
        assertEq(_ksu.balanceOf(alice), 0);
        assertEq(_ksu.balanceOf(bob), bobReward);
        assertEq(_ksu.balanceOf(carol), carolPartialReward);

        // ACT
        vm.prank(carol);
        _userLoyaltyRewards.claimReward(type(uint256).max);

        // ASSERT
        assertEq(_ksu.balanceOf(carol), carolReward);
    }

    // M-02: recoverERC20 has been removed — see SecurityAuditFixesTest.sol

    // M-03: reward caps bound admin blast radius on emitUserLoyaltyRewardBatch

    function test_M03_rewardCapsNotSet_revertsBatch() public {
        LoyaltyEpochRewardRateInput[] memory rates = new LoyaltyEpochRewardRateInput[](1);
        rates[0] = LoyaltyEpochRewardRateInput(1, 1e15);
        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(rates);

        _mockKsuPrice.setKsuTokenPrice(2e18);

        UserRewardInput[] memory inputs = new UserRewardInput[](1);
        inputs[0] = UserRewardInput(bob, 0, 1, 1000 * 1e6);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IUserLoyaltyRewards.RewardCapsNotSet.selector));
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);
    }

    function test_M03_perUserCapExceeded_reverts() public {
        LoyaltyEpochRewardRateInput[] memory rates = new LoyaltyEpochRewardRateInput[](1);
        rates[0] = LoyaltyEpochRewardRateInput(1, 1e15); // 0.1%
        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(rates);

        _mockKsuPrice.setKsuTokenPrice(2e18);

        // bobReward = 1000 * 0.1% / 2.0 = 0.5 KSU = 0.5e18
        uint256 perUserCap = 0.4 * 1e18;
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(perUserCap, 1000 * 1e18);

        UserRewardInput[] memory inputs = new UserRewardInput[](1);
        inputs[0] = UserRewardInput(bob, 0, 1, 1000 * 1e6);

        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(IUserLoyaltyRewards.PerUserCapExceeded.selector, bob, 0.5 * 1e18, perUserCap)
        );
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);
    }

    function test_M03_batchCapExceeded_reverts() public {
        LoyaltyEpochRewardRateInput[] memory rates = new LoyaltyEpochRewardRateInput[](1);
        rates[0] = LoyaltyEpochRewardRateInput(1, 1e15); // 0.1%
        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(rates);

        _mockKsuPrice.setKsuTokenPrice(2e18);

        // two users at 0.5 KSU each = 1.0 total; cap at 0.75 so second trips batch cap
        uint256 batchCap = 0.75 * 1e18;
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(10 * 1e18, batchCap);

        UserRewardInput[] memory inputs = new UserRewardInput[](2);
        inputs[0] = UserRewardInput(alice, 0, 1, 1000 * 1e6);
        inputs[1] = UserRewardInput(bob, 0, 1, 1000 * 1e6);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IUserLoyaltyRewards.BatchCapExceeded.selector, 1e18, batchCap));
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);
    }

    function test_M03_exactCap_succeeds() public {
        LoyaltyEpochRewardRateInput[] memory rates = new LoyaltyEpochRewardRateInput[](1);
        rates[0] = LoyaltyEpochRewardRateInput(1, 1e15); // 0.1%
        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(rates);

        _mockKsuPrice.setKsuTokenPrice(2e18);

        // bobReward = 0.5 KSU; set caps exactly to 0.5
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(0.5 * 1e18, 0.5 * 1e18);

        UserRewardInput[] memory inputs = new UserRewardInput[](1);
        inputs[0] = UserRewardInput(bob, 0, 1, 1000 * 1e6);

        vm.prank(admin);
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);

        assertEq(_userLoyaltyRewards.userRewards(bob), 0.5 * 1e18);
    }

    function test_M03_setRewardCaps_onlyAdmin() public {
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN)
        );
        _userLoyaltyRewards.setRewardCaps(1, 1);

        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(123, 456);
        assertEq(_userLoyaltyRewards.maxRewardPerUserPerBatch(), 123);
        assertEq(_userLoyaltyRewards.maxBatchTotalReward(), 456);
    }

    /* ========== batch 2026-11, stage LOYALTY (F12, F13, F10 reward cap) ========== */

    event UserLoyaltyRewardsEmitted(address indexed user, uint256 indexed epoch, uint256 rewardAmount);
    event UserLoyaltyRewardCapped(
        address indexed user, uint256 indexed epoch, uint256 uncappedRewardAmount, uint256 rewardAmount
    );
    event EpochRewardCapsUpdated(uint256 maxRewardPerUserPerEpoch, uint256 maxEpochTotalReward);

    function _setRates() internal {
        LoyaltyEpochRewardRateInput[] memory rates = new LoyaltyEpochRewardRateInput[](2);
        rates[0] = LoyaltyEpochRewardRateInput(1, 1e15); // 0.1% per epoch
        rates[1] = LoyaltyEpochRewardRateInput(2, 2e15); // 0.2% per epoch
        vm.prank(admin);
        _userLoyaltyRewards.setRewardRatesPerLoyaltyLevel(rates);
    }

    function _setEpochCaps(uint256 perUser, uint256 perEpoch) internal {
        vm.prank(admin);
        _userLoyaltyRewards.setEpochRewardCaps(perUser, perEpoch);
    }

    /// F12: the user manager path prices the reward with the epoch snapshot it passes, never the live price.
    function test_F12_emitUserLoyaltyReward_usesPassedEpochPriceNotLivePrice() public {
        _setRates();
        _mockKsuPrice.setKsuTokenPrice(1e12); // live price 1000000x lower than the snapshot

        vm.prank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 7, 1, 1000 * 1e6, 2e18);

        // 1000 * 0.1% / 2.0 = 0.5 KSU, whatever the live price says
        assertEq(_userLoyaltyRewards.userRewards(bob), 0.5 * 1e18);
        assertEq(_userLoyaltyRewards.epochEmittedRewards(7), 0.5 * 1e18);
    }

    /// F13/F10: no price makes the user manager path revert; an unusable one credits nothing.
    function test_F13_emitUserLoyaltyReward_unusablePriceCreditsNothingAndNeverReverts() public {
        _setRates();
        uint256[6] memory prices =
            [uint256(0), 1, KSU_PRICE_MIN - 1, KSU_PRICE_MAX + 1, type(uint256).max / 2, type(uint256).max];

        vm.startPrank(_userManager);
        for (uint256 i; i < prices.length; ++i) {
            _userLoyaltyRewards.emitUserLoyaltyReward(bob, 1, 2, 1_000_000 * 1e6, prices[i]);
        }
        vm.stopPrank();

        assertEq(_userLoyaltyRewards.userRewards(bob), 0);
        assertEq(_userLoyaltyRewards.totalUnclaimedRewards(), 0);
        assertEq(_userLoyaltyRewards.epochEmittedRewards(1), 0);
    }

    /// Bounds of the usable range are inclusive.
    function test_emitUserLoyaltyReward_priceRangeBoundsInclusive() public {
        _setRates();
        _setEpochCaps(MAX_CAP, MAX_CAP);

        vm.startPrank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 1, 1, 1000 * 1e6, KSU_PRICE_MAX);
        _userLoyaltyRewards.emitUserLoyaltyReward(carol, 1, 1, 1000 * 1e6, KSU_PRICE_MIN);
        vm.stopPrank();

        // 1 USD of reward at 1,000,000 USD/KSU and at 0.000001 USD/KSU
        assertEq(_userLoyaltyRewards.userRewards(bob), 1e12);
        assertEq(_userLoyaltyRewards.userRewards(carol), 1e24);
    }

    uint256 internal constant MAX_CAP = 1_000_000_000e18;

    /// F10: the per-call cap cuts a reward (here from the lowest price), it never reverts.
    function test_F10_emitUserLoyaltyReward_perUserCapCutsReward() public {
        _setRates();
        _setEpochCaps(100 * 1e18, 1_000 * 1e18);

        vm.expectEmit(address(_userLoyaltyRewards));
        emit UserLoyaltyRewardCapped(bob, 3, 1e24, 100 * 1e18);
        vm.expectEmit(address(_userLoyaltyRewards));
        emit UserLoyaltyRewardsEmitted(bob, 3, 100 * 1e18);
        vm.prank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 3, 1, 1000 * 1e6, KSU_PRICE_MIN);

        assertEq(_userLoyaltyRewards.userRewards(bob), 100 * 1e18);
        assertEq(_userLoyaltyRewards.epochEmittedRewards(3), 100 * 1e18);
    }

    /// F10: the epoch cap bounds the whole epoch; the user that crosses it gets the remaining room, later users
    /// nothing, and the next epoch starts again.
    function test_F10_emitUserLoyaltyReward_epochCapBoundsEpoch() public {
        _setRates();
        _setEpochCaps(10 * 1e18, 25 * 1e18);

        vm.startPrank(_userManager);
        // 10000 * 0.2% / 2.0 = 10 KSU each
        _userLoyaltyRewards.emitUserLoyaltyReward(alice, 5, 2, 10_000 * 1e6, 2e18);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 5, 2, 10_000 * 1e6, 2e18);
        vm.expectEmit(address(_userLoyaltyRewards));
        emit UserLoyaltyRewardCapped(carol, 5, 10 * 1e18, 5 * 1e18);
        _userLoyaltyRewards.emitUserLoyaltyReward(carol, 5, 2, 10_000 * 1e6, 2e18);
        vm.expectEmit(address(_userLoyaltyRewards));
        emit UserLoyaltyRewardCapped(david, 5, 10 * 1e18, 0);
        _userLoyaltyRewards.emitUserLoyaltyReward(david, 5, 2, 10_000 * 1e6, 2e18);
        _userLoyaltyRewards.emitUserLoyaltyReward(david, 6, 2, 10_000 * 1e6, 2e18);
        vm.stopPrank();

        assertEq(_userLoyaltyRewards.userRewards(alice), 10 * 1e18);
        assertEq(_userLoyaltyRewards.userRewards(bob), 10 * 1e18);
        assertEq(_userLoyaltyRewards.userRewards(carol), 5 * 1e18);
        assertEq(_userLoyaltyRewards.userRewards(david), 10 * 1e18);
        assertEq(_userLoyaltyRewards.epochEmittedRewards(5), 25 * 1e18);
        assertEq(_userLoyaltyRewards.epochEmittedRewards(6), 10 * 1e18);
        assertEq(_userLoyaltyRewards.totalUnclaimedRewards(), 35 * 1e18);
    }

    /// Unset epoch caps: the user manager path credits nothing and does not revert (fail closed).
    function test_F10_emitUserLoyaltyReward_capsUnsetCreditNothing() public {
        _setRates();
        _setEpochCaps(0, 0);

        vm.prank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 1, 1, 1000 * 1e6, 2e18);

        assertEq(_userLoyaltyRewards.userRewards(bob), 0);
        assertEq(_userLoyaltyRewards.totalUnclaimedRewards(), 0);
    }

    /// An amount whose product overflows 256 bits saturates and is capped, it does not revert.
    function test_F13_emitUserLoyaltyReward_hugeAmountDoesNotRevert() public {
        _setRates();
        _setEpochCaps(100 * 1e18, 1_000 * 1e18);

        vm.prank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 1, 2, type(uint256).max, KSU_PRICE_MAX);

        assertEq(_userLoyaltyRewards.userRewards(bob), 100 * 1e18);
    }

    /// Rewards off: nothing is credited, and the caller check is not reached.
    function test_emitUserLoyaltyReward_disabledIsNoop() public {
        _setRates();
        vm.prank(admin);
        _userLoyaltyRewards.setDoEmitRewards(false);

        vm.prank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 1, 1, 1000 * 1e6, 2e18);
        assertEq(_userLoyaltyRewards.userRewards(bob), 0);
    }

    /// Access: only the user manager can emit on the per-user path, also for itself.
    function test_emitUserLoyaltyReward_onlyUserManager() public {
        _setRates();
        address[3] memory callers = [alice, admin, address(this)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(IUserLoyaltyRewards.OnlyUserManager.selector));
            _userLoyaltyRewards.emitUserLoyaltyReward(callers[i], 1, 1, 1000 * 1e6, 2e18);
        }
    }

    /// Property: for any price, amount, level and caps, the user manager path never reverts and never credits
    /// more than the per-user cap per call or the epoch cap per epoch.
    function testFuzz_emitUserLoyaltyReward_neverRevertsAndStaysBounded(
        uint256 price,
        uint256 amount,
        uint8 level,
        uint256 perUser,
        uint256 perEpoch,
        uint8 calls
    ) public {
        _setRates();
        perEpoch = bound(perEpoch, 0, MAX_CAP);
        perUser = bound(perUser, 0, perEpoch);
        _setEpochCaps(perUser, perEpoch);
        calls = uint8(bound(calls, 1, 6));

        vm.startPrank(_userManager);
        for (uint256 i; i < calls; ++i) {
            uint256 before = _userLoyaltyRewards.userRewards(alice);
            _userLoyaltyRewards.emitUserLoyaltyReward(alice, 9, level % 3, amount >> i, price);
            assertLe(_userLoyaltyRewards.userRewards(alice) - before, perUser);
        }
        vm.stopPrank();

        assertLe(_userLoyaltyRewards.epochEmittedRewards(9), perEpoch);
        assertEq(_userLoyaltyRewards.totalUnclaimedRewards(), _userLoyaltyRewards.epochEmittedRewards(9));
    }

    function test_setEpochRewardCaps() public {
        vm.expectEmit(address(_userLoyaltyRewards));
        emit EpochRewardCapsUpdated(10, 20);
        _setEpochCaps(10, 20);
        assertEq(_userLoyaltyRewards.maxRewardPerUserPerEpoch(), 10);
        assertEq(_userLoyaltyRewards.maxEpochTotalReward(), 20);

        _setEpochCaps(MAX_CAP, MAX_CAP);
        _setEpochCaps(0, 0);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(InvalidConfiguration.selector));
        _userLoyaltyRewards.setEpochRewardCaps(0, MAX_CAP + 1);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(InvalidConfiguration.selector));
        _userLoyaltyRewards.setEpochRewardCaps(21, 20);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN)
        );
        _userLoyaltyRewards.setEpochRewardCaps(1, 1);
    }

    /// F12: the admin batch takes an explicit price inside the usable range.
    function test_F12_batch_priceOutOfRangeReverts() public {
        _setRates();
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(100 * 1e18, 1000 * 1e18);

        UserRewardInput[] memory inputs = new UserRewardInput[](1);
        inputs[0] = UserRewardInput(bob, 0, 1, 1000 * 1e6);

        uint256[3] memory prices = [KSU_PRICE_MIN - 1, KSU_PRICE_MAX + 1, type(uint256).max];
        for (uint256 i; i < prices.length; ++i) {
            vm.prank(admin);
            vm.expectRevert(abi.encodeWithSelector(IUserLoyaltyRewards.KsuPriceOutOfRange.selector, prices[i]));
            _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, prices[i]);
        }
    }

    /// F10: the per-user cap of a batch applies to the sum of a user's rows.
    function test_F10_batch_perUserCapSumsRowsOfOneUser() public {
        _setRates();
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(0.75 * 1e18, 1000 * 1e18);

        // 0.5 KSU per row: one row fits the 0.75 cap, two rows of the same user do not
        UserRewardInput[] memory inputs = new UserRewardInput[](3);
        inputs[0] = UserRewardInput(alice, 0, 1, 1000 * 1e6);
        inputs[1] = UserRewardInput(bob, 0, 1, 1000 * 1e6);
        inputs[2] = UserRewardInput(bob, 1, 1, 1000 * 1e6);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IUserLoyaltyRewards.PerUserCapExceeded.selector, bob, 1e18, 0.75 * 1e18));
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);

        // the same rows with a cap that fits both rows go through
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(1e18, 1000 * 1e18);
        vm.prank(admin);
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);
        assertEq(_userLoyaltyRewards.userRewards(bob), 1e18);
        assertEq(_userLoyaltyRewards.epochEmittedRewards(0), 1e18);
        assertEq(_userLoyaltyRewards.epochEmittedRewards(1), 0.5 * 1e18);
    }

    /// F10: rows out of user order are rejected, so a user cannot be split around the per-user cap.
    function test_F10_batch_unsortedRowsRevert() public {
        _setRates();
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(0.75 * 1e18, 1000 * 1e18);

        UserRewardInput[] memory inputs = new UserRewardInput[](3);
        inputs[0] = UserRewardInput(bob, 0, 1, 1000 * 1e6);
        inputs[1] = UserRewardInput(alice, 0, 1, 1000 * 1e6);
        inputs[2] = UserRewardInput(bob, 1, 1, 1000 * 1e6);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IUserLoyaltyRewards.BatchNotSortedByUser.selector));
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);
    }

    /// F10: the epoch cap is shared by both paths; a batch that would exceed it reverts.
    function test_F10_batch_epochCapSharedWithUserManagerPath() public {
        _setRates();
        _setEpochCaps(10 * 1e18, 10.5 * 1e18);
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(100 * 1e18, 1000 * 1e18);

        vm.prank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(carol, 4, 2, 10_000 * 1e6, 2e18); // 10 KSU

        UserRewardInput[] memory inputs = new UserRewardInput[](2);
        inputs[0] = UserRewardInput(alice, 4, 1, 1000 * 1e6); // 0.5 KSU, fills the epoch
        inputs[1] = UserRewardInput(bob, 4, 1, 1000 * 1e6); // 0.5 KSU, over

        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(IUserLoyaltyRewards.EpochCapExceeded.selector, 4, 11 * 1e18, 10.5 * 1e18)
        );
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);

        // without bob's row the batch fits exactly
        UserRewardInput[] memory one = new UserRewardInput[](1);
        one[0] = inputs[0];
        vm.prank(admin);
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(one, 2e18);
        assertEq(_userLoyaltyRewards.epochEmittedRewards(4), 10.5 * 1e18);

        // and the user manager path now credits nothing more for that epoch
        vm.prank(_userManager);
        _userLoyaltyRewards.emitUserLoyaltyReward(bob, 4, 2, 10_000 * 1e6, 2e18);
        assertEq(_userLoyaltyRewards.userRewards(bob), 0);
    }

    /// The batch also requires the epoch caps.
    function test_F10_batch_epochCapUnsetReverts() public {
        _setRates();
        _setEpochCaps(0, 0);
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(100 * 1e18, 1000 * 1e18);

        UserRewardInput[] memory inputs = new UserRewardInput[](1);
        inputs[0] = UserRewardInput(bob, 0, 1, 1000 * 1e6);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(IUserLoyaltyRewards.RewardCapsNotSet.selector));
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);
    }

    /// A huge row in a batch reverts with the cap error, not a panic.
    function test_F10_batch_hugeAmountRevertsWithCapError() public {
        _setRates();
        vm.prank(admin);
        _userLoyaltyRewards.setRewardCaps(100 * 1e18, 1000 * 1e18);

        UserRewardInput[] memory inputs = new UserRewardInput[](1);
        inputs[0] = UserRewardInput(bob, 0, 2, type(uint256).max);

        vm.prank(admin);
        vm.expectRevert(
            abi.encodeWithSelector(IUserLoyaltyRewards.PerUserCapExceeded.selector, bob, type(uint256).max, 100 * 1e18)
        );
        _userLoyaltyRewards.emitUserLoyaltyRewardBatch(inputs, 2e18);
    }
}
