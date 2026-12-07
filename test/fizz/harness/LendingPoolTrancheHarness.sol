// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../../../src/core/lendingPool/LendingPoolTranche.sol";

/// @notice Adds one read-only getter for the private tranche user list. Nothing else changes.
contract LendingPoolTrancheHarness is LendingPoolTranche {
    constructor(IUserManager userManager_, address fixedTermDeposit_, ILendingPoolManager lpm_, address asset_)
        LendingPoolTranche(userManager_, fixedTermDeposit_, lpm_, asset_)
    {}

    function trancheUsers() external view returns (address[] memory) {
        return _trancheUsersStorage();
    }
}
