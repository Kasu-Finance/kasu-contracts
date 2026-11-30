// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Properties} from "../Properties.sol";

/// @notice Protocol fee claim (secondary).
abstract contract FeeManagerHandler is Properties {
    function fm_claimProtocolFees() public {
        feeManager.claimProtocolFees();
    }
}
