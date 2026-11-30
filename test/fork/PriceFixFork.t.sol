// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/access/IAccessControl.sol";
import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "../../src/core/KsuPriceManual.sol";

interface IPriceFixSystemVariables {
    function currentEpochNumber() external view returns (uint256);
    function nextEpochStartTimestamp() external view returns (uint256);
    function clearingPeriodLength() external view returns (uint256);
    function isClearingTime() external view returns (bool);
    function updateKsuEpochTokenPrice() external;
    function ksuEpochTokenPrice() external view returns (uint256);
    function priceUpdateEpoch() external view returns (uint256);
}

interface IPriceFixUserManager {
    function batchCalculateUserLoyaltyLevels(uint256 batchSize) external;
}

/**
 * @dev The Base price-fix batch, rehearsed: checks on an anvil fork after the Safe executed it. Run by
 * `scripts/rollout/rehearsePriceFix.ts`. Skipped unless `FORK=1`. `ROLLOUT_FORK_URL`: the rehearsal anvil.
 * `ROLLOUT_PRE_BLOCK`: the fork's block before the batch. `ROLLOUT_EXPECTATIONS`: the JSON the rehearsal writes from the
 * builder's inputs.
 *
 * The contracts other than the price contract are the live ones (not yet upgraded): the epoch snapshot and the loyalty
 * batch are exercised on the code that runs on Base today.
 */
contract PriceFixForkTest is Test {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    /// @dev OZ v5 Initializable namespaced slot (`openzeppelin.storage.Initializable`).
    bytes32 private constant INITIALIZABLE_SLOT = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    string private json;
    string private url;
    uint256 private preBlock;
    KsuPriceManual private price;
    address private proxyAdmin;
    address private implementation;
    address private mock;
    uint256 private expectedPrice;
    address private safe;
    IPriceFixSystemVariables private sv;
    IPriceFixUserManager private um;

    function setUp() public {
        if (!vm.envOr("FORK", false)) {
            vm.skip(true);
            return;
        }
        url = vm.envString("ROLLOUT_FORK_URL");
        preBlock = vm.envUint("ROLLOUT_PRE_BLOCK");
        json = vm.readFile(vm.envString("ROLLOUT_EXPECTATIONS"));
        price = KsuPriceManual(vm.parseJsonAddress(json, ".ksuPrice"));
        proxyAdmin = vm.parseJsonAddress(json, ".proxyAdmin");
        implementation = vm.parseJsonAddress(json, ".implementation");
        mock = vm.parseJsonAddress(json, ".mockImplementation");
        expectedPrice = vm.parseJsonUint(json, ".price");
        safe = vm.parseJsonAddress(json, ".safe");
        sv = IPriceFixSystemVariables(vm.parseJsonAddress(json, ".systemVariables"));
        um = IPriceFixUserManager(vm.parseJsonAddress(json, ".userManager"));
        vm.createSelectFork(url);
    }

    /// The proxy moved from the mock to the new implementation, and the price is the pinned 2e18, as before the batch.
    function test_priceFix_implementationAndPriceKept() public {
        assertEq(expectedPrice, 2e18, "the expectations do not carry the pinned price");
        assertEq(_implementation(), implementation, "implementation slot != KsuPriceManual");
        assertEq(price.ksuTokenPrice(), expectedPrice, "price != the pinned price");

        uint256 fork = vm.activeFork();
        vm.createSelectFork(url, preBlock);
        assertEq(_implementation(), mock, "before the batch the proxy did not run the mock");
        assertEq(KsuPriceManual(address(price)).ksuTokenPrice(), expectedPrice, "pre-batch price differs");
        vm.selectFork(fork);
    }

    /// Storage: the mock's only slot (0, the price) is KsuPriceManual's price slot; slot 1 and the Initializable slot
    /// were unset before and are lastPriceUpdate and version 1 after.
    function test_priceFix_storageLayout() public {
        uint256 fork = vm.activeFork();
        vm.createSelectFork(url, preBlock);
        assertEq(uint256(vm.load(address(price), bytes32(uint256(0)))), expectedPrice, "pre: slot 0 != price");
        assertEq(uint256(vm.load(address(price), bytes32(uint256(1)))), 0, "pre: slot 1 not empty");
        assertEq(uint256(vm.load(address(price), INITIALIZABLE_SLOT)), 0, "pre: Initializable slot not empty");
        vm.selectFork(fork);

        assertEq(uint256(vm.load(address(price), bytes32(uint256(0)))), expectedPrice, "post: slot 0 != price");
        uint256 last = uint256(vm.load(address(price), bytes32(uint256(1))));
        assertEq(last, price.lastPriceUpdate(), "post: slot 1 is not lastPriceUpdate");
        assertGt(last, 0, "post: lastPriceUpdate not set");
        assertLe(last, block.timestamp, "post: lastPriceUpdate in the future");
        assertEq(uint64(uint256(vm.load(address(price), INITIALIZABLE_SLOT))), 1, "post: initializer version != 1");
    }

    /// Nobody can set the price: no account was granted the setter role, so an outsider and the Kasu multisig itself
    /// are refused, before and after the update interval.
    function test_priceFix_nobodyCanSetPrice() public {
        IAccessControl controller = IAccessControl(vm.parseJsonAddress(json, ".controller"));
        assertFalse(controller.hasRole(ROLE_KSU_PRICE_SETTER, safe), "the Safe holds the setter role");
        address outsider = makeAddr("outsider");
        address[2] memory callers = [outsider, safe];
        uint256[2] memory times = [block.timestamp, price.lastPriceUpdate() + 1 days];
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 c; c < callers.length; ++c) {
                vm.expectRevert(
                    abi.encodeWithSelector(
                        IAccessControl.AccessControlUnauthorizedAccount.selector, callers[c], ROLE_KSU_PRICE_SETTER
                    )
                );
                vm.prank(callers[c]);
                price.setKsuTokenPrice(expectedPrice);
            }
        }
        assertEq(price.ksuTokenPrice(), expectedPrice);
    }

    /// Only the Kasu multisig resets the price, to any value in range; an outsider cannot, and a value out of range
    /// reverts.
    function test_priceFix_onlySafeResets() public {
        address outsider = makeAddr("outsider");
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, outsider, bytes32(0))
        );
        vm.prank(outsider);
        price.resetKsuTokenPrice(expectedPrice * 10);

        vm.warp(block.timestamp + 3 days);
        vm.prank(safe);
        price.resetKsuTokenPrice(expectedPrice * 10);
        assertEq(price.ksuTokenPrice(), expectedPrice * 10, "reset not applied");
        assertEq(price.lastPriceUpdate(), block.timestamp, "reset did not record the time");

        vm.expectRevert(abi.encodeWithSelector(KsuPriceManual.KsuPriceOutOfRange.selector, 0));
        vm.prank(safe);
        price.resetKsuTokenPrice(0);

        vm.prank(safe);
        price.resetKsuTokenPrice(expectedPrice);
        assertEq(price.ksuTokenPrice(), expectedPrice);
    }

    /// initializePrice ran once: neither the proxy admin (through upgradeAndCall) nor anyone else can run it again,
    /// and the bare implementation cannot be initialized.
    function test_priceFix_initializePriceOnlyOnce() public {
        bytes memory init = abi.encodeCall(KsuPriceManual.initializePrice, (1e18));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(safe);
        ProxyAdmin(proxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(address(price)), implementation, init);

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(makeAddr("outsider"));
        price.initializePrice(1e18);

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        KsuPriceManual(implementation).initializePrice(1e18);

        assertEq(price.ksuTokenPrice(), expectedPrice);
    }

    /// D-1: right after the batch, the execution epoch's snapshot exists and is the pinned price (the batch's second
    /// call took it, or it was already taken at that price), so no snapshot of this epoch can come from the previous
    /// contract. Only a different snapshot of exactly the epoch the build acknowledged (`acceptedSnapshotEpoch`, 0 =
    /// none) is let through; the price contract answers the pinned price either way.
    function test_priceFix_executionEpochSnapshotIsPinned() public {
        uint256 epoch = sv.currentEpochNumber();
        assertEq(sv.priceUpdateEpoch(), epoch, "the execution epoch has no snapshot");
        assertEq(price.ksuTokenPrice(), expectedPrice, "price != the pinned price");
        uint256 accepted = vm.parseJsonUint(json, ".acceptedSnapshotEpoch");
        if (accepted != 0 && accepted == epoch) return;
        assertEq(sv.ksuEpochTokenPrice(), expectedPrice, "execution epoch snapshot != pinned price");
    }

    /// The live SystemVariables snapshots the price from the new contract at the next epoch (the call is
    /// permissionless), the live UserManager's loyalty batch runs on it in the clearing window, and a multisig reset
    /// within an epoch reaches the following epoch's snapshot, not the current one.
    function test_priceFix_epochSnapshotAndLoyaltyBatch() public {
        address anyone = makeAddr("anyone");
        uint256 epochStart = sv.nextEpochStartTimestamp();
        vm.warp(epochStart + 5 minutes);
        uint256 epoch = sv.currentEpochNumber();
        vm.prank(anyone);
        sv.updateKsuEpochTokenPrice();
        assertEq(sv.priceUpdateEpoch(), epoch, "snapshot epoch");
        assertEq(sv.ksuEpochTokenPrice(), expectedPrice, "epoch snapshot != price");

        // the multisig resets the price within the epoch; the epoch keeps its snapshot
        uint256 moved = expectedPrice * 11 / 10;
        vm.prank(safe);
        price.resetKsuTokenPrice(moved);
        vm.prank(anyone);
        sv.updateKsuEpochTokenPrice();
        assertEq(sv.ksuEpochTokenPrice(), expectedPrice, "the snapshot moved within the epoch");

        // the loyalty batch of the live UserManager, in the clearing window (permissionless)
        vm.warp(sv.nextEpochStartTimestamp() - sv.clearingPeriodLength() + 1 hours);
        assertTrue(sv.isClearingTime(), "not clearing time");
        vm.prank(anyone);
        um.batchCalculateUserLoyaltyLevels(500);

        // the next epoch snapshots the reset price
        vm.warp(sv.nextEpochStartTimestamp() + 5 minutes);
        vm.prank(anyone);
        sv.updateKsuEpochTokenPrice();
        assertEq(sv.ksuEpochTokenPrice(), moved, "next epoch snapshot != the reset price");
    }

    function _implementation() private view returns (address) {
        return address(uint160(uint256(vm.load(address(price), IMPLEMENTATION_SLOT))));
    }
}
