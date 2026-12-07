// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts/access/IAccessControl.sol";

/**
 * @notice Used when an account is missing a required role.
 * @param role Required role.
 * @param account Account missing the required role.
 */
error MissingRole(bytes32 role, address account);

/**
 * @notice Used when interacting with Kasu when the system is paused.
 */
error SystemPaused();

/**
 * @notice Used when setting lending pool owner
 */
error LendingPoolOwnerAlreadySet(address lendingPool);

/**
 * @notice Used when a contract tries to enter in a non-reentrant state.
 */
error ReentrantCall();

/**
 * @notice Used when a contract tries to call in a non-reentrant function and doesn't have the correct role.
 */
error NoReentrantRole();

/**
 * @notice Used when the lending pool registry is set a second time.
 * @param lendingPoolRegistry Registry already set.
 */
error LendingPoolRegistryAlreadySet(address lendingPoolRegistry);

/**
 * @notice Used when a lending pool registry candidate is not this deployment's lending pool manager.
 * @param lendingPoolRegistry Rejected candidate.
 */
error InvalidLendingPoolRegistry(address lendingPoolRegistry);

interface IKasuController is IAccessControl {
    /* ========== EXTERNAL VIEW FUNCTIONS ========== */

    function hasLendingPoolRole(address lendingPool, bytes32 role, address account) external view returns (bool hasRole);

    function lendingPoolRegistry() external view returns (address);

    function requireNotPaused() external view;

    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    function grantLendingPoolRole(address lendingPool, bytes32 role, address account) external;
    function revokeLendingPoolRole(address lendingPool, bytes32 role, address account) external;
    function renounceLendingPoolRole(address lendingPool, bytes32 role) external;

    function initializeLendingPoolRegistry(address lendingPoolRegistry) external;

    function pause() external;
    function unpause() external;

    /* ========== EVENTS ========== */

    /**
     * @notice The lending pool registry was set
     * @param lendingPoolRegistry Address of the lending pool registry (the lending pool manager)
     */
    event LendingPoolRegistrySet(address indexed lendingPoolRegistry);

    /**
     * @notice Lending pool specific role was granted
     * @param lendingPool Lending pool address
     * @param role Role ID
     * @param account Account to which the role was granted
     */
    event LendingPoolRoleGranted(address indexed lendingPool, bytes32 indexed role, address indexed account);

    /**
     * @notice Lending pool specific role was revoked
     * @param lendingPool Lending pool address
     * @param role Role ID
     * @param account Account for which the role was revoked
     */
    event LendingPoolRoleRevoked(address indexed lendingPool, bytes32 indexed role, address indexed account);

    /**
     * @notice Lending pool specific role was renounced
     * @param lendingPool Lending pool address
     * @param role Role ID
     * @param account Account that renounced the role
     */
    event LendingPoolRoleRenounced(address indexed lendingPool, bytes32 indexed role, address indexed account);
}
