// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

/// @notice Stand-in lending pool registry for tests that use a controller without a lending pool manager.
contract MockLendingPoolRegistry {
    address public immutable kasuController;
    mapping(address => bool) public isLendingPool;

    constructor(address kasuController_) {
        kasuController = kasuController_;
    }

    function setLendingPool(address lendingPool, bool isPool) external {
        isLendingPool[lendingPool] = isPool;
    }
}
