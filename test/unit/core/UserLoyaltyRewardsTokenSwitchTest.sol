// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "../../../src/shared/interfaces/IKasuController.sol";
import "../../../src/core/UserLoyaltyRewards.sol";
import "../../../src/token/KASU.sol";
import "../../shared/ManualKsuPrice.sol";
import "../../shared/MockERC20Permit.sol";
import "./legacy/UserLoyaltyRewardsLegacy.sol";
import {BaseTestUtils} from "../_utils/BaseTestUtils.sol";

/**
 * @notice The Base upgrade of `UserLoyaltyRewards` switches the paid token from the old KSU to KASU with no
 * initializer. Rewards credited by the 18bc1c4 implementation (old KSU terms) must never be paid in KASU: the new
 * implementation keeps them in retired slots it never reads and credits into storage appended for KASU.
 */
contract UserLoyaltyRewardsTokenSwitchTest is BaseTestUtils {
    /// Slots of the 18bc1c4 layout (`test/storage-layout/18bc1c4/UserLoyaltyRewards.json`).
    uint256 private constant OLD_TOTAL_SLOT = 51;
    uint256 private constant OLD_USER_REWARDS_SLOT = 53;
    /// Slots appended by this implementation (after `epochEmittedRewards` at 58).
    uint256 private constant NEW_USER_REWARDS_SLOT = 59;
    uint256 private constant NEW_TOTAL_SLOT = 60;

    uint256 private constant PRICE = 2e18;
    uint256 private constant KASU_FUNDING = 1_000_000e18;

    ManualKsuPrice internal _ksuPrice;
    MockERC20Permit internal _oldKsu;
    KASU internal _kasu;
    IKasuController internal _controller = IKasuController(address(0xcccc));
    address internal _userManager = address(0xdddd);
    address internal _outsider = address(0xbad);
    address internal _kasuTreasury = address(0x7ea5);

    address internal _proxy;
    UserLoyaltyRewardsLegacy internal _legacy;
    UserLoyaltyRewards internal _rewards;

    address[] internal _users;

    function setUp() public {
        _ksuPrice = new ManualKsuPrice();
        _ksuPrice.setKsuTokenPrice(PRICE);
        _oldKsu = new MockERC20Permit("Kasu", "KSU", 18);
        _kasu = new KASU(_kasuTreasury);

        vm.mockCall(address(_controller), abi.encodeWithSelector(IAccessControl.hasRole.selector), abi.encode(false));
        vm.mockCall(
            address(_controller), abi.encodeCall(IAccessControl.hasRole, (ROLE_KASU_ADMIN, admin)), abi.encode(true)
        );

        // the live state: the 18bc1c4 implementation, paying the old KSU
        _proxy = address(
            new TransparentUpgradeableProxy(
                address(new UserLoyaltyRewardsLegacy(_ksuPrice, _oldKsu, _controller)), address(proxyAdmin), ""
            )
        );
        _legacy = UserLoyaltyRewardsLegacy(_proxy);
        _rewards = UserLoyaltyRewards(_proxy);
        _legacy.initialize(_userManager, true);

        LoyaltyEpochRewardRateInput[] memory rates = new LoyaltyEpochRewardRateInput[](2);
        rates[0] = LoyaltyEpochRewardRateInput(1, 1e15);
        rates[1] = LoyaltyEpochRewardRateInput(2, 2e15);
        vm.startPrank(admin);
        _legacy.setRewardRatesPerLoyaltyLevel(rates);
        _legacy.setRewardCaps(1_000e18, 10_000e18);
        vm.stopPrank();

        _users.push(alice);
        _users.push(bob);
        _users.push(carol);
        _users.push(david);
    }

    /* ========== HELPERS ========== */

    /// Credits on the 18bc1c4 implementation, through both of its paths, and pays part of them out in old KSU.
    function _creditBeforeSwitch() internal {
        vm.startPrank(_userManager);
        _legacy.emitUserLoyaltyReward(alice, 10, 1, 1_000e6); // 0.5
        _legacy.emitUserLoyaltyReward(bob, 10, 2, 10_000e6); // 10
        _legacy.emitUserLoyaltyReward(carol, 10, 2, 50_000e6); // 50
        vm.stopPrank();

        UserRewardInput[] memory rows = new UserRewardInput[](1);
        rows[0] = UserRewardInput(david, 9, 2, 20_000e6); // 20
        vm.prank(admin);
        _legacy.emitUserLoyaltyRewardBatch(rows, 0);

        // the contract holds some old KSU and carol claims part of her credit in it
        _oldKsu.mint(_proxy, 30e18);
        vm.prank(carol);
        _legacy.claimReward(5e18);
    }

    function _upgrade() internal {
        ProxyAdmin perProxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(_proxy, ERC1967Utils.ADMIN_SLOT)))));
        address impl = address(new UserLoyaltyRewards(_ksuPrice, _kasu, _controller));
        vm.prank(address(proxyAdmin));
        perProxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(_proxy), impl, "");
    }

    function _fundKasu(uint256 amount) internal {
        vm.prank(_kasuTreasury);
        _kasu.transfer(_proxy, amount);
    }

    function _oldUserSlot(address user) internal pure returns (bytes32) {
        return keccak256(abi.encode(user, OLD_USER_REWARDS_SLOT));
    }

    function _newUserSlot(address user) internal pure returns (bytes32) {
        return keccak256(abi.encode(user, NEW_USER_REWARDS_SLOT));
    }

    function _setEpochCaps() internal {
        vm.prank(admin);
        _rewards.setEpochRewardCaps(1_000e18, 1_000_000e18);
    }

    /// The batch's post-check probe: `totalUnclaimedRewards()` answers exactly 0.
    function _probeClaimableTotalIsZero() internal view returns (bool) {
        (bool ok, bytes memory result) =
            _proxy.staticcall(abi.encodeCall(IUserLoyaltyRewards.totalUnclaimedRewards, ()));
        return ok && keccak256(result) == keccak256(abi.encode(uint256(0)));
    }

    /* ========== TESTS ========== */

    function test_tokenSwitch_preSwitchCreditsAreNotClaimable() public {
        _creditBeforeSwitch();
        uint256 oldTotal = _legacy.totalUnclaimedRewards();
        assertEq(oldTotal, 0.5e18 + 10e18 + 45e18 + 20e18, "old credits before the switch");
        assertEq(_legacy.userRewards(carol), 45e18);

        _upgrade();
        _fundKasu(KASU_FUNDING);

        // views show nothing claimable
        assertEq(_rewards.totalUnclaimedRewards(), 0, "claimable total right after the upgrade");
        assertTrue(_probeClaimableTotalIsZero(), "the batch probe holds");
        for (uint256 i; i < _users.length; ++i) {
            assertEq(_rewards.userRewards(_users[i]), 0, "no user has a claimable reward");
        }

        // nobody can claim an old credit, in full or in part
        vm.recordLogs();
        for (uint256 i; i < _users.length; ++i) {
            vm.startPrank(_users[i]);
            _rewards.claimReward(type(uint256).max);
            _rewards.claimReward(1);
            vm.stopPrank();
            assertEq(_kasu.balanceOf(_users[i]), 0, "no KASU paid for an old credit");
        }
        assertEq(vm.getRecordedLogs().length, 0, "no claim event, no transfer");
        assertEq(_kasu.balanceOf(_proxy), KASU_FUNDING, "funding untouched");

        // the retired slots still hold the old values and nothing reads or writes them
        assertEq(uint256(vm.load(_proxy, bytes32(OLD_TOTAL_SLOT))), oldTotal);
        assertEq(uint256(vm.load(_proxy, _oldUserSlot(carol))), 45e18);
        assertEq(uint256(vm.load(_proxy, _oldUserSlot(david))), 20e18);
        // old KSU left in the contract stays there (the old token is abandoned)
        assertEq(_oldKsu.balanceOf(_proxy), 25e18);
        assertEq(_oldKsu.balanceOf(carol), 5e18);

        // configuration carries over
        assertTrue(_rewards.doEmitRewards());
        assertEq(_rewards.loyaltyEpochRewardRates(2), 2e15);
        assertEq(_rewards.maxRewardPerUserPerBatch(), 1_000e18);
        assertEq(_rewards.maxBatchTotalReward(), 10_000e18);
        assertEq(_rewards.maxEpochTotalReward(), 0, "epoch caps start at 0: nothing is credited until set");
    }

    function test_tokenSwitch_newCreditsAccrueAndAreClaimable() public {
        _creditBeforeSwitch();
        uint256 oldTotal = _legacy.totalUnclaimedRewards();
        _upgrade();
        _fundKasu(KASU_FUNDING);

        // before the epoch caps are set the user manager path credits nothing
        vm.prank(_userManager);
        _rewards.emitUserLoyaltyReward(bob, 11, 2, 10_000e6, PRICE);
        assertEq(_rewards.totalUnclaimedRewards(), 0);

        _setEpochCaps();

        // user manager path
        vm.startPrank(_userManager);
        _rewards.emitUserLoyaltyReward(bob, 11, 2, 10_000e6, PRICE); // 10
        _rewards.emitUserLoyaltyReward(carol, 11, 1, 2_000e6, PRICE); // 1
        vm.stopPrank();

        // admin batch path
        UserRewardInput[] memory rows = new UserRewardInput[](2);
        rows[0] = UserRewardInput(alice, 11, 1, 4_000e6); // 2
        rows[1] = UserRewardInput(david, 11, 2, 3_000e6); // 3
        vm.prank(admin);
        _rewards.emitUserLoyaltyRewardBatch(rows, PRICE);

        assertEq(_rewards.userRewards(alice), 2e18);
        assertEq(_rewards.userRewards(bob), 10e18);
        assertEq(_rewards.userRewards(carol), 1e18, "carol's old 45 are not added");
        assertEq(_rewards.userRewards(david), 3e18, "david's old 20 are not added");
        assertEq(_rewards.totalUnclaimedRewards(), 16e18);
        assertEq(_rewards.epochEmittedRewards(11), 16e18);
        assertEq(uint256(vm.load(_proxy, bytes32(NEW_TOTAL_SLOT))), 16e18, "the appended total slot");
        assertEq(uint256(vm.load(_proxy, _newUserSlot(bob))), 10e18, "the appended per-user mapping");

        // each user claims exactly the new credit, in KASU
        for (uint256 i; i < _users.length; ++i) {
            uint256 credit = _rewards.userRewards(_users[i]);
            vm.prank(_users[i]);
            _rewards.claimReward(type(uint256).max);
            assertEq(_kasu.balanceOf(_users[i]), credit);
            assertEq(_rewards.userRewards(_users[i]), 0);
        }
        assertEq(_rewards.totalUnclaimedRewards(), 0);
        assertEq(_kasu.balanceOf(_proxy), KASU_FUNDING - 16e18);

        // the retired slots are untouched by crediting and claiming
        assertEq(uint256(vm.load(_proxy, bytes32(OLD_TOTAL_SLOT))), oldTotal);
        assertEq(uint256(vm.load(_proxy, _oldUserSlot(carol))), 45e18);
    }

    function test_tokenSwitch_partialFundingPaysOnlyNewCredits() public {
        _creditBeforeSwitch();
        _upgrade();
        _setEpochCaps();
        vm.prank(_userManager);
        _rewards.emitUserLoyaltyReward(carol, 11, 2, 10_000e6, PRICE); // 10
        _fundKasu(4e18);

        vm.prank(carol);
        _rewards.claimReward(type(uint256).max);
        assertEq(_kasu.balanceOf(carol), 4e18, "capped by the balance");
        assertEq(_rewards.userRewards(carol), 6e18);
        assertEq(_rewards.totalUnclaimedRewards(), 6e18);
    }

    function test_tokenSwitch_outsiderAccruingRightBeforeTheBatch_gainsNothingAndDoesNotBlock() public {
        _creditBeforeSwitch();

        // in the last blocks before the batch, an outsider with a large position accrues as much as the old code allows
        vm.prank(_userManager);
        _legacy.emitUserLoyaltyReward(_outsider, 12, 2, 1_000_000_000e6);
        vm.roll(block.number + 1);
        UserRewardInput[] memory rows = new UserRewardInput[](1);
        rows[0] = UserRewardInput(_outsider, 12, 2, 1_000_000e6); // 1,000 (the per-user batch cap)
        vm.prank(admin);
        _legacy.emitUserLoyaltyRewardBatch(rows, 0);
        uint256 outsiderOld = _legacy.userRewards(_outsider);
        assertGt(outsiderOld, 1_000_000e18);

        // the batch's upgrade and its post-check go through regardless of the pre-batch credits
        _upgrade();
        assertTrue(_probeClaimableTotalIsZero(), "post-check holds whatever was credited before");
        assertEq(_rewards.userRewards(_outsider), 0);

        _fundKasu(KASU_FUNDING);
        vm.prank(_outsider);
        _rewards.claimReward(type(uint256).max);
        assertEq(_kasu.balanceOf(_outsider), 0, "nothing paid");
        assertEq(_kasu.balanceOf(_proxy), KASU_FUNDING);

        // a later, capped credit is all the outsider can ever claim
        _setEpochCaps();
        vm.prank(_userManager);
        _rewards.emitUserLoyaltyReward(_outsider, 13, 2, 1_000_000_000e6, PRICE);
        assertEq(_rewards.userRewards(_outsider), 1_000e18, "per-user epoch cap");
        vm.prank(_outsider);
        _rewards.claimReward(type(uint256).max);
        assertEq(_kasu.balanceOf(_outsider), 1_000e18);
        assertEq(uint256(vm.load(_proxy, _oldUserSlot(_outsider))), outsiderOld, "old credit stays retired");
    }

    function test_tokenSwitch_rewardsStoppedBeforeTheBatch() public {
        // the interim measure: the multisig stops new credits on the live implementation
        vm.prank(admin);
        _legacy.setDoEmitRewards(false);
        vm.prank(_userManager);
        _legacy.emitUserLoyaltyReward(bob, 10, 2, 10_000e6);
        assertEq(_legacy.userRewards(bob), 0, "no credit while stopped");

        _upgrade();
        assertFalse(_rewards.doEmitRewards(), "stays stopped through the upgrade");

        // re-enabling needs the admin, and the user manager path credits only once the epoch caps are set too
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN)
        );
        _rewards.setDoEmitRewards(true);
        vm.prank(admin);
        _rewards.setDoEmitRewards(true);
        vm.prank(_userManager);
        _rewards.emitUserLoyaltyReward(bob, 11, 2, 10_000e6, PRICE);
        assertEq(_rewards.userRewards(bob), 0, "epoch caps still 0");
        _setEpochCaps();
        vm.prank(_userManager);
        _rewards.emitUserLoyaltyReward(bob, 11, 2, 10_000e6, PRICE);
        assertEq(_rewards.userRewards(bob), 10e18);
    }

    function test_tokenSwitch_freshProxyUsesOnlyTheAppendedStorage() public {
        UserLoyaltyRewards impl = new UserLoyaltyRewards(_ksuPrice, _kasu, _controller);
        UserLoyaltyRewards fresh =
            UserLoyaltyRewards(address(new TransparentUpgradeableProxy(address(impl), address(proxyAdmin), "")));
        fresh.initialize(_userManager, true);
        vm.startPrank(admin);
        LoyaltyEpochRewardRateInput[] memory rates = new LoyaltyEpochRewardRateInput[](1);
        rates[0] = LoyaltyEpochRewardRateInput(2, 2e15);
        fresh.setRewardRatesPerLoyaltyLevel(rates);
        fresh.setEpochRewardCaps(1_000e18, 1_000_000e18);
        vm.stopPrank();

        vm.prank(_userManager);
        fresh.emitUserLoyaltyReward(bob, 1, 2, 10_000e6, PRICE);
        assertEq(fresh.userRewards(bob), 10e18);
        assertEq(uint256(vm.load(address(fresh), bytes32(OLD_TOTAL_SLOT))), 0, "retired total never written");
        assertEq(uint256(vm.load(address(fresh), keccak256(abi.encode(bob, OLD_USER_REWARDS_SLOT)))), 0);
        assertEq(uint256(vm.load(address(fresh), bytes32(NEW_TOTAL_SLOT))), 10e18);
    }

    function testFuzz_tokenSwitch_noPreSwitchCreditIsEverPaid(uint256[4] memory deposits, uint8 claimer) public {
        vm.startPrank(_userManager);
        for (uint256 i; i < _users.length; ++i) {
            deposits[i] = bound(deposits[i], 0, 1e15 * 1e6);
            _legacy.emitUserLoyaltyReward(_users[i], 10, 2, deposits[i]);
        }
        vm.stopPrank();
        uint256 oldTotal = _legacy.totalUnclaimedRewards();

        _upgrade();
        _fundKasu(KASU_FUNDING);
        assertEq(_rewards.totalUnclaimedRewards(), 0);

        address user = _users[claimer % _users.length];
        vm.prank(user);
        _rewards.claimReward(type(uint256).max);
        assertEq(_kasu.balanceOf(user), 0);
        assertEq(_kasu.balanceOf(_proxy), KASU_FUNDING);
        assertEq(uint256(vm.load(_proxy, bytes32(OLD_TOTAL_SLOT))), oldTotal);
    }
}
