// SPDX-License-Identifier: MIT
pragma solidity >=0.6.2 <0.9.0;

import {Checks} from "./Checks.sol";

/// @notice Entry point for fuzzing tests
contract FuzzTester is Checks {
    constructor() payable {
        setup();
    }
}
