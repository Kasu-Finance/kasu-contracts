// SPDX-License-Identifier: MIT
pragma solidity >=0.6.2 <0.9.0;

import "../Base.sol";
import {FeeManagerHandler} from "./FeeManagerHandler.sol";
import {SystemVariablesHandler} from "./SystemVariablesHandler.sol";
import {UserManagerHandler} from "./UserManagerHandler.sol";
import {LendingPoolManagerHandler} from "./LendingPoolManagerHandler.sol";
import {LendingPoolTrancheHandler} from "./LendingPoolTrancheHandler.sol";
import {KSULockingHandler} from "./KSULockingHandler.sol";

/// @notice Inherits from all the handlers to expose all entry points in a single contract.
///         Manages environment changes (e.g. current actor, current token, mocks setup, etc.).
abstract contract Handlers is
    FeeManagerHandler,
    SystemVariablesHandler,
    UserManagerHandler,
    LendingPoolManagerHandler,
    LendingPoolTrancheHandler,
    KSULockingHandler
{
    function setCurrentActor(uint256 entropy) public {
        actor = actors[entropy % actors.length];
    }
}
