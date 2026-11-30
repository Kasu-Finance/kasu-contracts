// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

/**
 * @title Lending pool stop state.
 * @notice Read-only view of the stop flag every lending pool exposes (`LendingPoolStoppable`).
 */
interface ILendingPoolStoppable {
    function isLendingPoolStopped() external view returns (bool);
}
