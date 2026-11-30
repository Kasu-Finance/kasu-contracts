// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {KSULockingSwitchFuzzTester} from "./KSULockingSwitchFuzzTester.sol";

/**
 * @notice Foundry runner of the token-switch stateful suite: random handler sequences on `KSULockingSwitchFuzzTester`,
 * every property checked after each call. Handlers never revert on their own (protocol calls are caught), so a revert
 * is a failed in-handler check.
 * Run: `FOUNDRY_PROFILE=fuzz forge test --match-contract FoundryTester` (with the main suite) or
 * `FOUNDRY_PROFILE=fuzz forge test --match-contract KSULockingSwitchFoundryTester`.
 */
contract KSULockingSwitchFoundryTester is Test {
    KSULockingSwitchFuzzTester internal suite;

    function setUp() public {
        vm.warp(1_700_000_000);
        suite = new KSULockingSwitchFuzzTester();

        bytes4[] memory selectors = new bytes4[](11);
        selectors[0] = KSULockingSwitchFuzzTester.handler_lock.selector;
        selectors[1] = KSULockingSwitchFuzzTester.handler_lockWithPermit.selector;
        selectors[2] = KSULockingSwitchFuzzTester.handler_unlock.selector;
        selectors[3] = KSULockingSwitchFuzzTester.handler_unlockLegacy.selector;
        selectors[4] = KSULockingSwitchFuzzTester.handler_emergencyWithdraw.selector;
        selectors[5] = KSULockingSwitchFuzzTester.handler_claimFees.selector;
        selectors[6] = KSULockingSwitchFuzzTester.handler_setFees.selector;
        selectors[7] = KSULockingSwitchFuzzTester.handler_emitFees.selector;
        selectors[8] = KSULockingSwitchFuzzTester.handler_warp.selector;
        selectors[9] = KSULockingSwitchFuzzTester.handler_togglePause.selector;
        selectors[10] = KSULockingSwitchFuzzTester.handler_switch.selector;
        targetContract(address(suite));
        targetSelector(StdInvariant.FuzzSelector({addr: address(suite), selectors: selectors}));
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: fuzz.invariant.runs = 1000
    /// forge-config: fuzz.invariant.depth = 100
    /// forge-config: fuzz.invariant.fail-on-revert = true
    function invariant_tokenSwitch() public {
        suite.property_SW1_SW2_tokensCoverLocks();
        suite.property_SW3_newTokenOnlyFromCurrentLocks();
        suite.property_SW4_legacySupplyIsUnsettledRKSU();
        suite.property_SW5_totalSupply();
        suite.property_SW6_usdcCoversRewards();
        suite.property_SW7_switchNeverFails();
    }

    /// @dev The suite reaches the post-switch state: one fixed sequence through both halves.
    function test_tokenSwitch_smoke() public {
        suite.handler_lock(0, 1_000 ether, 2); // 720 days, rKSU
        suite.handler_lock(1, 100 ether, 3); // zero multiplier
        suite.handler_setFees(0, true);
        suite.handler_emitFees(5e6);
        suite.handler_switch();
        assertTrue(suite.switched());
        suite.handler_lockWithPermit(0, 10_000 ether, 0);
        suite.handler_setFees(0, false);
        suite.handler_setFees(0, true);
        suite.handler_warp(10 days);
        suite.handler_emitFees(7e6);
        suite.handler_claimFees(0);
        suite.handler_unlockLegacy(0, 400 ether);
        suite.handler_unlock(0, 1, type(uint256).max);
        suite.handler_emergencyWithdraw(1, 0, 50 ether);
        invariant_tokenSwitch();
    }
}
