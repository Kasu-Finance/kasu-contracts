// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import "@openzeppelin/contracts/access/IAccessControl.sol";
import "forge-std/Test.sol";
import {BaseTestUtils} from "../_utils/BaseTestUtils.sol";
import "../../../src/core/SystemVariables.sol";
import "../../../src/shared/CommonErrors.sol";
import "../../shared/ManualKsuPrice.sol";

/**
 * @notice Batch 2026-11, stage FEES: the performance fee resolution chain (tranche override, pool override, global)
 * and the next-epoch rule in SystemVariables.
 */
contract PerformanceFeeScheduleTest is BaseTestUtils {
    SystemVariables internal sv;
    IKasuController internal kasuController;

    address internal constant POOL = address(0xA001);
    address internal constant POOL_2 = address(0xA002);
    address internal constant TRANCHE = address(0xB001);
    address internal constant TRANCHE_2 = address(0xB002);

    uint256 internal constant GLOBAL = 10_00;

    event PerformanceFeeUpdated(uint256 performanceFee);
    event PerformanceFeeScheduled(uint256 fee, uint256 startEpoch);
    event PoolPerformanceFeeScheduled(address indexed pool, uint256 fee, bool isSet, uint256 startEpoch);
    event TranchePerformanceFeeScheduled(address indexed tranche, uint256 fee, bool isSet, uint256 startEpoch);

    function setUp() public {
        ManualKsuPrice ksuPrice = new ManualKsuPrice();
        kasuController = IKasuController(address(0xcccc));

        SystemVariables impl = new SystemVariables(ksuPrice, kasuController);
        sv = SystemVariables(address(new TransparentUpgradeableProxy(address(impl), address(proxyAdmin), "")));

        vm.mockCall(address(kasuController), abi.encodeWithSelector(IAccessControl.hasRole.selector), abi.encode(false));
        vm.mockCall(
            address(kasuController),
            abi.encodeWithSelector(IAccessControl.hasRole.selector, ROLE_KASU_ADMIN, admin),
            abi.encode(true)
        );

        sv.initialize(_setup(GLOBAL));
        // start a few epochs in, so "earlier epochs" exist
        skip(3 weeks + 1 hours);
    }

    function _setup(uint256 fee) internal view returns (SystemVariablesSetup memory s) {
        s.initialEpochStartTimestamp = block.timestamp;
        s.clearingPeriodLength = 1 days;
        s.performanceFee = fee;
        s.ecosystemFeeRate = 50_00;
        s.protocolFeeRate = 50_00;
        s.protocolFeeReceiver = address(0xfee);
    }

    function _epoch() internal view returns (uint256) {
        return sv.currentEpochNumber();
    }

    function _nextEpoch() internal {
        skip(1 weeks);
    }

    // ――――――――――――――――――――――――――――― resolution chain ―――――――――――――――――――――――――――――

    function test_resolution_globalOnly() public {
        assertEq(sv.performanceFee(), GLOBAL);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), GLOBAL);
        assertEq(sv.performanceFeeForEpoch(POOL, TRANCHE, 0), GLOBAL);
        assertEq(sv.performanceFeeForEpoch(POOL, TRANCHE, _epoch() + 100), GLOBAL);
        (uint256 fee, bool isSet) = sv.poolPerformanceFeeAt(POOL, _epoch());
        assertEq(fee, 0);
        assertFalse(isSet);
        (fee, isSet) = sv.tranchePerformanceFeeAt(TRANCHE, _epoch());
        assertEq(fee, 0);
        assertFalse(isSet);
    }

    function test_resolution_matrix() public {
        vm.startPrank(admin);
        sv.setPoolPerformanceFee(POOL, 20_00);
        sv.setTranchePerformanceFee(TRANCHE, 30_00);
        vm.stopPrank();
        _nextEpoch();

        // tranche override wins over the pool override
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 30_00);
        // another tranche of the same pool: pool override
        assertEq(sv.performanceFeeFor(POOL, TRANCHE_2), 20_00);
        // another pool: global
        assertEq(sv.performanceFeeFor(POOL_2, TRANCHE_2), GLOBAL);
        // the tranche override applies whatever pool is passed (tranches are keyed by their own address)
        assertEq(sv.performanceFeeFor(POOL_2, TRANCHE), 30_00);
        // the parameterless view stays the global fee
        assertEq(sv.performanceFee(), GLOBAL);

        // clear the tranche override: falls back to the pool override
        vm.prank(admin);
        sv.clearTranchePerformanceFee(TRANCHE);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 30_00, "clear is next-epoch too");
        _nextEpoch();
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 20_00);

        // clear the pool override: falls back to the global fee
        vm.prank(admin);
        sv.clearPoolPerformanceFee(POOL);
        _nextEpoch();
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), GLOBAL);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE_2), GLOBAL);
    }

    function test_resolution_zeroOverrideIsNotUnset() public {
        vm.startPrank(admin);
        sv.setPoolPerformanceFee(POOL, 25_00);
        sv.setTranchePerformanceFee(TRANCHE, 0);
        vm.stopPrank();
        _nextEpoch();

        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 0, "0% tranche override must not fall through");
        (uint256 fee, bool isSet) = sv.tranchePerformanceFeeAt(TRANCHE, _epoch());
        assertEq(fee, 0);
        assertTrue(isSet);

        vm.prank(admin);
        sv.setPoolPerformanceFee(POOL, 0);
        _nextEpoch();
        assertEq(sv.performanceFeeFor(POOL, TRANCHE_2), 0, "0% pool override must not fall through");
    }

    // ――――――――――――――――――――――――――――― next-epoch rule ―――――――――――――――――――――――――――――

    function test_nextEpochRule_everySetter() public {
        uint256 n = _epoch();
        vm.startPrank(admin);
        sv.setPerformanceFee(5_00);
        sv.setPoolPerformanceFee(POOL, 15_00);
        sv.setTranchePerformanceFee(TRANCHE_2, 35_00);
        vm.stopPrank();

        // nothing changes in epoch n, also in its clearing window
        assertEq(sv.performanceFee(), GLOBAL);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), GLOBAL);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE_2), GLOBAL);
        vm.warp(sv.nextEpochStartTimestamp() - 1);
        assertTrue(sv.isClearingTime());
        assertEq(sv.performanceFeeForEpoch(POOL, TRANCHE_2, n), GLOBAL);

        // from n + 1
        vm.warp(sv.nextEpochStartTimestamp());
        assertEq(_epoch(), n + 1);
        assertEq(sv.performanceFee(), 5_00);
        assertEq(sv.performanceFeeFor(POOL_2, TRANCHE), 5_00);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 15_00);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE_2), 35_00);

        // epoch n and earlier keep the old fee for good
        for (uint256 e; e <= n; ++e) {
            assertEq(sv.performanceFeeForEpoch(POOL, TRANCHE_2, e), GLOBAL);
            assertEq(sv.performanceFeeAt(e), GLOBAL);
        }

        // clearers follow the same rule
        vm.startPrank(admin);
        sv.clearPoolPerformanceFee(POOL);
        sv.clearTranchePerformanceFee(TRANCHE_2);
        vm.stopPrank();
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 15_00);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE_2), 35_00);
        _nextEpoch();
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 5_00);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE_2), 5_00);
        assertEq(sv.performanceFeeForEpoch(POOL, TRANCHE_2, n + 1), 35_00);
    }

    function test_nextEpochRule_settingAgainReplacesPending() public {
        uint256 n = _epoch();
        vm.startPrank(admin);
        sv.setTranchePerformanceFee(TRANCHE, 30_00);
        sv.setTranchePerformanceFee(TRANCHE, 40_00);
        sv.setPerformanceFee(20_00);
        sv.setPerformanceFee(GLOBAL); // back to the current value: cancels the change
        vm.stopPrank();

        (bool isPending, uint256 fee, bool isSet, uint256 startEpoch) = sv.pendingTranchePerformanceFee(TRANCHE);
        assertTrue(isPending);
        assertEq(fee, 40_00);
        assertTrue(isSet);
        assertEq(startEpoch, n + 1);

        _nextEpoch();
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 40_00);
        assertEq(sv.performanceFee(), GLOBAL);

        // set then clear before it starts: the pending clear replaces the pending set
        vm.startPrank(admin);
        sv.setPoolPerformanceFee(POOL, 22_00);
        sv.clearPoolPerformanceFee(POOL);
        vm.stopPrank();
        _nextEpoch();
        (fee, isSet) = sv.poolPerformanceFeeAt(POOL, _epoch());
        assertFalse(isSet);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE_2), GLOBAL);
    }

    function test_pendingViews() public {
        (bool isPending, uint256 fee, uint256 startEpoch) = sv.pendingPerformanceFee();
        assertFalse(isPending);
        bool isSet;
        (isPending,,,) = sv.pendingPoolPerformanceFee(POOL);
        assertFalse(isPending);

        vm.prank(admin);
        sv.setPoolPerformanceFee(POOL, 12_00);
        _nextEpoch();

        uint256 n = _epoch();
        vm.startPrank(admin);
        sv.setPerformanceFee(7_00);
        sv.clearPoolPerformanceFee(POOL);
        vm.stopPrank();

        (isPending, fee, startEpoch) = sv.pendingPerformanceFee();
        assertTrue(isPending);
        assertEq(fee, 7_00);
        assertEq(startEpoch, n + 1);

        (isPending, fee, isSet, startEpoch) = sv.pendingPoolPerformanceFee(POOL);
        assertTrue(isPending);
        assertEq(fee, 0);
        assertFalse(isSet, "a pending clear reports isSet false");
        assertEq(startEpoch, n + 1);

        _nextEpoch();
        (isPending,,) = sv.pendingPerformanceFee();
        assertFalse(isPending, "no longer pending once started");
        (isPending,,,) = sv.pendingPoolPerformanceFee(POOL);
        assertFalse(isPending);
    }

    /// A pending entry that restates the value in force now changes nothing and is not reported as pending.
    function test_pendingViews_restatingTheValueInForceIsNotPending() public {
        vm.startPrank(admin);
        sv.setPerformanceFee(20_00);
        sv.setPerformanceFee(GLOBAL); // back to the value in force: undoes the change
        sv.clearPoolPerformanceFee(POOL); // clearing an override that is not set
        sv.setTranchePerformanceFee(TRANCHE, 0);
        vm.stopPrank();

        (bool isPending,,) = sv.pendingPerformanceFee();
        assertFalse(isPending, "global restated");
        (isPending,,,) = sv.pendingPoolPerformanceFee(POOL);
        assertFalse(isPending, "unset pool cleared");
        bool isSet;
        uint256 fee;
        (isPending, fee, isSet,) = sv.pendingTranchePerformanceFee(TRANCHE);
        assertTrue(isPending, "a 0% override is a change from unset");
        assertEq(fee, 0);
        assertTrue(isSet);

        _nextEpoch();
        vm.startPrank(admin);
        sv.setTranchePerformanceFee(TRANCHE, 0); // restates the 0% override in force
        sv.setPoolPerformanceFee(POOL, 15_00);
        sv.clearPoolPerformanceFee(POOL); // back to unset, the value in force
        vm.stopPrank();
        (isPending,,,) = sv.pendingTranchePerformanceFee(TRANCHE);
        assertFalse(isPending, "0% override restated");
        (isPending,,,) = sv.pendingPoolPerformanceFee(POOL);
        assertFalse(isPending, "set then cleared before it starts");

        vm.prank(admin);
        sv.clearTranchePerformanceFee(TRANCHE);
        (isPending, fee, isSet,) = sv.pendingTranchePerformanceFee(TRANCHE);
        assertTrue(isPending, "clearing a 0% override is a change");
        assertFalse(isSet);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 0, "0% still in force this epoch");
    }

    // ――――――――――――――――――――――――――――― cap, access, events ―――――――――――――――――――――――――――――

    /// The cap must never exceed 100%: above it `FULL_PERCENT - fee` and `interest - fee` underflow in the clearing.
    function test_cap_atMostFullPercent() public pure {
        assert(MAX_PERFORMANCE_FEE <= FULL_PERCENT);
    }

    /// A live global fee above the cap (set before the cap existed, slot 54) stays in force and keeps being charged,
    /// but cannot be set again: the only change possible is to a value within the cap, from the next epoch.
    function test_cap_liveFeeAboveCap() public {
        vm.store(address(sv), bytes32(uint256(54)), bytes32(uint256(60_00)));
        assertEq(sv.performanceFee(), 60_00);
        assertEq(sv.performanceFeeFor(POOL, TRANCHE), 60_00);

        vm.startPrank(admin);
        vm.expectRevert(InvalidConfiguration.selector);
        sv.setPerformanceFee(60_00);
        sv.setPerformanceFee(MAX_PERFORMANCE_FEE);
        vm.stopPrank();
        (bool isPending, uint256 fee,) = sv.pendingPerformanceFee();
        assertTrue(isPending);
        assertEq(fee, MAX_PERFORMANCE_FEE);
        assertEq(sv.performanceFee(), 60_00, "still charged in the current epoch");

        _nextEpoch();
        assertEq(sv.performanceFee(), MAX_PERFORMANCE_FEE);
    }

    function test_cap() public {
        assertEq(MAX_PERFORMANCE_FEE, 50_00);
        vm.startPrank(admin);
        sv.setPerformanceFee(MAX_PERFORMANCE_FEE);
        sv.setPoolPerformanceFee(POOL, MAX_PERFORMANCE_FEE);
        sv.setTranchePerformanceFee(TRANCHE, MAX_PERFORMANCE_FEE);

        vm.expectRevert(InvalidConfiguration.selector);
        sv.setPerformanceFee(MAX_PERFORMANCE_FEE + 1);
        vm.expectRevert(InvalidConfiguration.selector);
        sv.setPoolPerformanceFee(POOL, MAX_PERFORMANCE_FEE + 1);
        vm.expectRevert(InvalidConfiguration.selector);
        sv.setTranchePerformanceFee(TRANCHE, MAX_PERFORMANCE_FEE + 1);
        vm.expectRevert(InvalidConfiguration.selector);
        sv.setTranchePerformanceFee(TRANCHE, type(uint256).max);
        vm.stopPrank();
    }

    function test_cap_initialize() public {
        SystemVariables impl = new SystemVariables(new ManualKsuPrice(), kasuController);
        SystemVariables fresh =
            SystemVariables(address(new TransparentUpgradeableProxy(address(impl), address(proxyAdmin), "")));
        vm.expectRevert(InvalidConfiguration.selector);
        fresh.initialize(_setup(MAX_PERFORMANCE_FEE + 1));
        fresh.initialize(_setup(MAX_PERFORMANCE_FEE));
        assertEq(fresh.performanceFee(), MAX_PERFORMANCE_FEE);
    }

    function test_onlyAdmin() public {
        bytes memory err =
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, ROLE_KASU_ADMIN);
        vm.startPrank(alice);
        vm.expectRevert(err);
        sv.setPerformanceFee(1);
        vm.expectRevert(err);
        sv.setPoolPerformanceFee(POOL, 1);
        vm.expectRevert(err);
        sv.clearPoolPerformanceFee(POOL);
        vm.expectRevert(err);
        sv.setTranchePerformanceFee(TRANCHE, 1);
        vm.expectRevert(err);
        sv.clearTranchePerformanceFee(TRANCHE);
        vm.stopPrank();
    }

    function test_zeroAddress_reverts() public {
        vm.startPrank(admin);
        vm.expectRevert(ConfigurationAddressZero.selector);
        sv.setPoolPerformanceFee(address(0), 1);
        vm.expectRevert(ConfigurationAddressZero.selector);
        sv.clearPoolPerformanceFee(address(0));
        vm.expectRevert(ConfigurationAddressZero.selector);
        sv.setTranchePerformanceFee(address(0), 1);
        vm.expectRevert(ConfigurationAddressZero.selector);
        sv.clearTranchePerformanceFee(address(0));
        vm.stopPrank();
    }

    function test_events() public {
        uint256 start = _epoch() + 1;
        vm.startPrank(admin);

        vm.expectEmit(address(sv));
        emit PerformanceFeeUpdated(12_00);
        vm.expectEmit(address(sv));
        emit PerformanceFeeScheduled(12_00, start);
        sv.setPerformanceFee(12_00);

        vm.expectEmit(address(sv));
        emit PoolPerformanceFeeScheduled(POOL, 0, true, start);
        sv.setPoolPerformanceFee(POOL, 0);

        vm.expectEmit(address(sv));
        emit PoolPerformanceFeeScheduled(POOL, 0, false, start);
        sv.clearPoolPerformanceFee(POOL);

        vm.expectEmit(address(sv));
        emit TranchePerformanceFeeScheduled(TRANCHE, 33_00, true, start);
        sv.setTranchePerformanceFee(TRANCHE, 33_00);

        vm.expectEmit(address(sv));
        emit TranchePerformanceFeeScheduled(TRANCHE, 0, false, start);
        sv.clearTranchePerformanceFee(TRANCHE);

        vm.stopPrank();
    }

    // ――――――――――――――――――――――――――――― history model ―――――――――――――――――――――――――――――

    // key 0 = global, 1 = pool override, 2 = tranche override; per key and epoch: the value in force
    uint256 internal constant MAX_EPOCHS = 40;
    uint256[MAX_EPOCHS][3] internal modelFee;
    bool[MAX_EPOCHS][3] internal modelSet;

    /// Property: after any sequence of sets and clears spread over epochs, the fee of every epoch (past, current and
    /// next) equals a model in which each change applies from the epoch after it was made, the last change made in an
    /// epoch wins, and the resolution is tranche, else pool, else global. The checkpoint search is exercised with up
    /// to one entry per epoch per key.
    function testFuzz_scheduleMatchesModel(uint256 seed) public {
        uint256 e0 = _epoch();
        for (uint256 e; e < MAX_EPOCHS; ++e) {
            modelFee[0][e] = GLOBAL;
            modelSet[0][e] = true;
        }

        uint256 steps = MAX_EPOCHS - e0 - 2;
        for (uint256 i; i < steps; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 ops = r % 4; // 0..3 changes in this epoch
            for (uint256 k; k < ops; ++k) {
                uint256 rr = uint256(keccak256(abi.encode(r, k)));
                uint256 key = rr % 3;
                bool doSet = key == 0 || (rr >> 8) % 4 != 0;
                uint256 fee = (rr >> 16) % (MAX_PERFORMANCE_FEE + 1);
                vm.startPrank(admin);
                if (key == 0) sv.setPerformanceFee(fee);
                else if (key == 1 && doSet) sv.setPoolPerformanceFee(POOL, fee);
                else if (key == 1) sv.clearPoolPerformanceFee(POOL);
                else if (doSet) sv.setTranchePerformanceFee(TRANCHE, fee);
                else sv.clearTranchePerformanceFee(TRANCHE);
                vm.stopPrank();
                // model: from the next epoch on
                for (uint256 e = _epoch() + 1; e < MAX_EPOCHS; ++e) {
                    modelFee[key][e] = doSet ? fee : 0;
                    modelSet[key][e] = doSet;
                }
            }

            // every epoch so far, the current one and the next one
            for (uint256 e; e <= _epoch() + 1; ++e) {
                assertEq(sv.performanceFeeForEpoch(POOL, TRANCHE, e), _modelResolve(e), "resolved fee");
                assertEq(sv.performanceFeeAt(e), modelFee[0][e], "global");
                (uint256 f, bool s) = sv.poolPerformanceFeeAt(POOL, e);
                assertEq(s, modelSet[1][e], "pool isSet");
                assertEq(f, modelFee[1][e], "pool fee");
                (f, s) = sv.tranchePerformanceFeeAt(TRANCHE, e);
                assertEq(s, modelSet[2][e], "tranche isSet");
                assertEq(f, modelFee[2][e], "tranche fee");
            }
            assertEq(sv.performanceFeeFor(POOL, TRANCHE), _modelResolve(_epoch()));
            _nextEpoch();
        }
    }

    function _modelResolve(uint256 e) internal view returns (uint256) {
        if (modelSet[2][e]) return modelFee[2][e];
        if (modelSet[1][e]) return modelFee[1][e];
        return modelFee[0][e];
    }
}
