// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Properties} from "../Properties.sol";
import {vm} from "../utils/Hevm.sol";
import {ActiveTrancheMigrationPool} from "../Base.sol";

/// @notice UserManager: loyalty batches (primary); the former open reinitialize, the gated migration, the
/// permissionless repairs and pool refresh (secondary).
abstract contract UserManagerHandler is Properties {
    function um_batchCalculateUserLoyaltyLevels(uint256 batch) public {
        um.batchCalculateUserLoyaltyLevels(clampBetween(batch, 1, 8));
        checkLoyaltyRKSU();
    }

    /// @dev GL-38: in the epoch being processed, an actor with no rKSU when the clearing window opened has level 0
    /// (so rKSU moved to it during the window is not counted twice), and the contract's rKSU history matches
    /// the ghost history at that time.
    function checkLoyaltyRKSU() internal {
        uint256 windowOpen = sv.nextEpochStartTimestamp() - sv.clearingPeriodLength() - 1;
        uint256 epoch = sv.currentEpochNumber();
        for (uint256 i; i < actors.length; ++i) {
            address a = actors[i];
            uint256 held = ghostRksuAt(a, windowOpen);
            if (ksuLocking.rKSUBalanceAt(a, windowOpen) != held) ghosts.loyaltyRKSUViolations++;
            if (held == 0 && um.calculatedUserEpochLoyaltyLevel(a, epoch) > 0) ghosts.loyaltyRKSUViolations++;
        }
    }

    /// @notice The removed `reinitialize(address[],uint256[])` and the proxy-admin-only `migrateActiveTranches`,
    /// called by an actor. Either succeeding is recorded (GL-03 breaks).
    function um_reinitialize(uint256 actorSeed, uint256 count) public {
        address[] memory users = new address[](1);
        uint256[] memory counts = new uint256[](1);
        users[0] = toActor(actorSeed);
        counts[0] = clampLte(count, 5);
        vm.prank(toActor(actorSeed));
        (bool ok,) = address(um).call(abi.encodeWithSignature("reinitialize(address[],uint256[])", users, counts));
        vm.prank(toActor(actorSeed));
        (bool ok2,) = address(um)
            .call(abi.encodeWithSelector(um.migrateActiveTranches.selector, new ActiveTrancheMigrationPool[](0)));
        if (ok || ok2) ghosts.reinitCalled = true;
    }

    /// @notice Permissionless repairs: they may only move state towards on-chain truth (GL-02 / GL-03 keep holding).
    function um_syncUserActiveTranche(uint256 actorSeed, uint256 trancheSeed) public {
        um.syncUserActiveTranche(toActor(actorSeed), address(pool), toTranche(trancheSeed));
    }

    function um_syncUserFees(uint256 actorSeed) public {
        um.syncUserFees(toActor(actorSeed));
    }

    function um_updateUserLendingPools(uint256 from, uint256 to) public {
        um.updateUserLendingPools(clampLte(from, 4), clampLte(to, 8));
    }
}
