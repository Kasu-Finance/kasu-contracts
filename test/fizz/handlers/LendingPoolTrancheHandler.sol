// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Properties} from "../Properties.sol";
import {LendingPoolTrancheHarness} from "../Base.sol";

/// @notice Permissionless loss-token minting batches and tranche-list repair.
abstract contract LendingPoolTrancheHandler is Properties {
    function tranche_batchMintLossTokens(uint256 trancheSeed, uint256 batch) public {
        LendingPoolTrancheHarness tr = LendingPoolTrancheHarness(toTranche(trancheSeed));
        if (!tr.isPendingLossMint()) return;
        tr.batchMintLossTokens(tr.pendingLossMintId(), clampBetween(batch, 1, 3));
    }

    /// @notice Permissionless tranche-list repair (blocked while a loss mint is pending).
    function tranche_syncTrancheUser(uint256 trancheSeed, uint256 actorSeed) public {
        LendingPoolTrancheHarness tr = LendingPoolTrancheHarness(toTranche(trancheSeed));
        if (tr.isPendingLossMint()) return;
        tr.syncTrancheUser(toActor(actorSeed));
    }
}
