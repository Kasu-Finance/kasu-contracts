// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "forge-std/Test.sol";
import "../../../src/core/SystemVariables.sol";
import "../../../src/core/upgrade/SystemVariablesEpochAnchorMigration.sol";
import "../../shared/ManualKsuPrice.sol";

/**
 * @notice The one-shot epoch anchor migration of a fresh SystemVariables proxy (`scripts/deploy/alignEpochAnchor.ts`):
 * deploy_1 initializes at the latest canonical boundary, the proxy admin moves the anchor to the canonical one and
 * returns to the same production implementation. Only the epoch number changes.
 */
contract SystemVariablesEpochAnchorMigrationTest is Test {
    uint256 internal constant CANONICAL = 1717653600;
    // Thu 10 Dec 2026 14:00 UTC
    uint256 internal constant NOW = 1796911200;

    address internal deployer = makeAddr("deployer");
    SystemVariables internal impl;
    SystemVariables internal sv;
    ProxyAdmin internal proxyAdmin;
    SystemVariablesEpochAnchorMigration internal migration;

    function setUp() public {
        vm.warp(NOW);
        ManualKsuPrice ksuPrice = new ManualKsuPrice();
        impl = new SystemVariables(ksuPrice, IKasuController(address(0xcccc)));
        migration = new SystemVariablesEpochAnchorMigration();
    }

    function _latestBoundary() internal pure returns (uint256) {
        return CANONICAL + ((NOW - CANONICAL) / 1 weeks) * 1 weeks;
    }

    function _deploy(uint256 anchor) internal {
        SystemVariablesSetup memory s;
        s.initialEpochStartTimestamp = anchor;
        s.clearingPeriodLength = 48 hours;
        s.performanceFee = 10_00;
        s.ecosystemFeeRate = 0;
        s.protocolFeeRate = 100_00;
        s.protocolFeeReceiver = address(0xfee);
        sv = SystemVariables(
            address(
                new TransparentUpgradeableProxy(
                    address(impl), deployer, abi.encodeCall(SystemVariables.initialize, (s))
                )
            )
        );
        proxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(address(sv), ERC1967Utils.ADMIN_SLOT)))));
        assertEq(proxyAdmin.owner(), deployer);
    }

    function _migrate() internal {
        vm.startPrank(deployer);
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(sv)),
            address(migration),
            abi.encodeCall(SystemVariablesEpochAnchorMigration.alignEpochAnchor, ())
        );
        proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(sv)), address(impl), "");
        vm.stopPrank();
    }

    function _impl() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(sv), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function test_slotIsTheAnchor() public {
        _deploy(_latestBoundary());
        assertEq(
            uint256(vm.load(address(sv), bytes32(migration.INITIAL_EPOCH_START_SLOT()))),
            _latestBoundary(),
            "slot 50 holds _initialEpochStartTimestamp"
        );
        assertEq(sv.epochStartTimestamp(0), _latestBoundary());
    }

    function test_migration_alignsNumberKeepsStartTimesAndEverythingElse() public {
        _deploy(_latestBoundary());
        assertEq(sv.currentEpochNumber(), 0);
        uint256 nextStartBefore = sv.nextEpochStartTimestamp();
        uint256 clearingBefore = sv.clearingPeriodLength();
        bool isClearingBefore = sv.isClearingTime();
        uint256 feeBefore = sv.performanceFee();
        (uint256 eco, uint256 prot) = sv.feeRates();
        address receiver = sv.protocolFeeReceiver();
        uint256 priceEpochBefore = sv.priceUpdateEpoch();

        _migrate();

        assertEq(_impl(), address(impl), "back on the same production implementation");
        assertEq(sv.epochStartTimestamp(0), CANONICAL);
        assertEq(sv.currentEpochNumber(), (NOW - CANONICAL) / 1 weeks, "canonical epoch number");
        assertEq(sv.nextEpochStartTimestamp(), nextStartBefore, "next epoch start unchanged to the second");
        assertEq(sv.isClearingTime(), isClearingBefore);
        assertEq(sv.clearingPeriodLength(), clearingBefore);
        assertEq(sv.performanceFee(), feeBefore);
        (uint256 eco2, uint256 prot2) = sv.feeRates();
        assertEq(eco2, eco);
        assertEq(prot2, prot);
        assertEq(sv.protocolFeeReceiver(), receiver);
        assertEq(sv.priceUpdateEpoch(), priceEpochBefore);
    }

    function test_migration_noOpWhenAlreadyCanonical() public {
        // a deployment made inside the first week of the canonical anchor would hold it already
        vm.warp(CANONICAL + 1 days);
        _deploy(CANONICAL);
        _migrate();
        assertEq(sv.epochStartTimestamp(0), CANONICAL);
    }

    function test_migration_refusesAnAnchorOffTheCanonicalBoundary() public {
        uint256 off = _latestBoundary() + 1 hours;
        _deploy(off);
        vm.prank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(SystemVariablesEpochAnchorMigration.AnchorNotOnCanonicalBoundary.selector, off)
        );
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(sv)),
            address(migration),
            abi.encodeCall(SystemVariablesEpochAnchorMigration.alignEpochAnchor, ())
        );
        assertEq(_impl(), address(impl), "reverted atomically");
    }

    function test_migration_onlyThroughTheProxyAdmin() public {
        _deploy(_latestBoundary());
        // the implementation itself, called directly
        vm.expectRevert(
            abi.encodeWithSelector(SystemVariablesEpochAnchorMigration.OnlyProxyAdmin.selector, address(this))
        );
        migration.alignEpochAnchor();
        // a stranger cannot upgrade
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(sv)),
            address(migration),
            abi.encodeCall(SystemVariablesEpochAnchorMigration.alignEpochAnchor, ())
        );
        // left pointing at the migration impl (between the two steps), anyone else's call is refused
        vm.prank(deployer);
        proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(sv)), address(migration), "");
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(SystemVariablesEpochAnchorMigration.OnlyProxyAdmin.selector, stranger));
        SystemVariablesEpochAnchorMigration(address(sv)).alignEpochAnchor();
    }
}
