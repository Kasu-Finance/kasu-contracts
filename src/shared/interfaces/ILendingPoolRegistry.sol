// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

/**
 * @notice Registry of the lending pools created through the protocol.
 * @dev Implemented by the lending pool manager.
 */
interface ILendingPoolRegistry {
    function isLendingPool(address lendingPool) external view returns (bool);

    function kasuController() external view returns (address);
}
