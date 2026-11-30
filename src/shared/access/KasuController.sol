// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import "../interfaces/IKasuController.sol";
import "../interfaces/ILendingPoolRegistry.sol";
import "./Roles.sol";
import "./ProxyAdminOnly.sol";
import "../AddressLib.sol";

/**
 * @notice Kasu access control management.
 */
contract KasuController is AccessControlUpgradeable, PausableUpgradeable, ProxyAdminOnly, IKasuController {
    /* ========== STATE VARIABLES ========== */

    /// @notice Registry of the protocol's lending pools (the lending pool manager). Set once, never changed.
    /// @dev Inherited OpenZeppelin v5 storage is namespaced (ERC-7201), so this is the contract's first own slot.
    ILendingPoolRegistry private _lendingPoolRegistry;

    /* ========== CONSTRUCTOR ========== */

    constructor() {
        _disableInitializers();
    }

    /* ========== INITIALIZER ========== */

    /**
     * @notice Initializes the Kasu controller contract.
     * @dev The lending pool manager proxy must already exist: its constructor takes this controller.
     * @param admin Address of the initial Kasu admin.
     * @param factory Address of the Kasu lending pool factory.
     * @param lendingPoolRegistry_ Address of the lending pool manager (the lending pool registry).
     */
    function initialize(address admin, address factory, address lendingPoolRegistry_) public initializer {
        AddressLib.checkIfZero(admin);
        AddressLib.checkIfZero(factory);

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ROLE_LENDING_POOL_FACTORY, factory);
        _setLendingPoolRegistry(lendingPoolRegistry_);
    }

    /**
     * @notice Sets the lending pool registry on a controller initialized before the registry existed.
     * @dev Only callable inside `ProxyAdmin.upgradeAndCall` (`onlyProxyAdmin`), and only once (`reinitializer(2)`;
     * live proxies are at version 1), so the upgrade and the registry land in one transaction.
     * @param lendingPoolRegistry_ Address of the lending pool manager (the lending pool registry).
     */
    function initializeLendingPoolRegistry(address lendingPoolRegistry_) external reinitializer(2) onlyProxyAdmin {
        _setLendingPoolRegistry(lendingPoolRegistry_);
    }

    /* ========== EXTERNAL VIEW FUNCTIONS ========== */

    /**
     * @notice Returns true if an account has a role for a lending pool.
     * @dev Only a lending pool registered with the lending pool manager counts: a role granted for any other
     * address never authorises anything. Returns false for every pool until the registry is set.
     * @param lendingPool Address of the lending pool.
     * @param role Role id to look for.
     * @param account Account to check for.
     */
    function hasLendingPoolRole(address lendingPool, bytes32 role, address account) public view returns (bool) {
        return hasRole(_getLendingPoolRole(lendingPool, role), account) && _isRegisteredLendingPool(lendingPool);
    }

    /**
     * @notice Returns the lending pool registry used by `hasLendingPoolRole`.
     * @return Address of the lending pool manager, or zero if not set yet.
     */
    function lendingPoolRegistry() external view returns (address) {
        return address(_lendingPoolRegistry);
    }

    /**
     * @notice Reverts if the system is paused.
     */
    function requireNotPaused() external view {
        _requireNotPaused();
    }

    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @notice Grants role to an account for a lending pool.
     * @dev Can only be called by the Pool Admin or the lending pool factory.
     * @param lendingPool Address of the lending pool.
     * @param role Role to grant.
     * @param account Account to grant the role to.
     */
    function grantLendingPoolRole(address lendingPool, bytes32 role, address account)
        external
        onlyPoolAdminOrFactory(lendingPool, msg.sender)
    {
        _grantRole(_getLendingPoolRole(lendingPool, role), account);
        emit LendingPoolRoleGranted(lendingPool, role, account);
    }

    /**
     * @notice Revokes role from an account for a lending pool.
     * @dev Can only be called by the Pool Admin or the lending pool factory.
     * @param lendingPool Address of the lending pool.
     * @param role Role to revoke.
     * @param account Account to revoke the role from.
     */
    function revokeLendingPoolRole(address lendingPool, bytes32 role, address account)
        external
        onlyAdminOrPoolAdmin(lendingPool, msg.sender)
    {
        _revokeRole(_getLendingPoolRole(lendingPool, role), account);
        emit LendingPoolRoleRevoked(lendingPool, role, account);
    }

    /**
     * @notice Renounces a role for a lending pool.
     * @param lendingPool Address of the lending pool.
     * @param role Role to renounce.
     */
    function renounceLendingPoolRole(address lendingPool, bytes32 role) external {
        renounceRole(_getLendingPoolRole(lendingPool, role), msg.sender);
        emit LendingPoolRoleRenounced(lendingPool, role, msg.sender);
    }

    /**
     * @notice Pauses the system.
     * @dev Can only be called by the Kasu admin.
     */
    function pause() external whenNotPaused onlyRole(ROLE_KASU_ADMIN) {
        _pause();
    }

    /**
     * @notice Unpauses the system.
     * @dev Can only be called by the Kasu admin.
     */
    function unpause() external whenPaused onlyRole(ROLE_KASU_ADMIN) {
        _unpause();
    }

    /* ========== INTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @dev Sets the registry once. The candidate must prove it is this deployment's lending pool manager: it must
     * answer `isLendingPool(address)` with `false` for this controller and report this controller as its
     * `kasuController()`. A wrong address (another contract, another deployment's manager) therefore reverts here
     * instead of disabling every lending pool role.
     */
    function _setLendingPoolRegistry(address lendingPoolRegistry_) private {
        AddressLib.checkIfZero(lendingPoolRegistry_);
        if (address(_lendingPoolRegistry) != address(0)) {
            revert LendingPoolRegistryAlreadySet(address(_lendingPoolRegistry));
        }
        if (
            lendingPoolRegistry_.code.length == 0
                || _staticcallWord(
                        lendingPoolRegistry_, abi.encodeCall(ILendingPoolRegistry.isLendingPool, (address(this)))
                    ) != bytes32(0)
                || _staticcallWord(lendingPoolRegistry_, abi.encodeCall(ILendingPoolRegistry.kasuController, ()))
                    != bytes32(uint256(uint160(address(this))))
        ) {
            revert InvalidLendingPoolRegistry(lendingPoolRegistry_);
        }

        _lendingPoolRegistry = ILendingPoolRegistry(lendingPoolRegistry_);
        emit LendingPoolRegistrySet(lendingPoolRegistry_);
    }

    /* ========== INTERNAL VIEW FUNCTIONS ========== */

    /// @dev Returns the single 32-byte word a view returns, or a non-zero sentinel (all ones) if the call fails or
    /// returns anything else; reads at most 32 bytes of return data.
    function _staticcallWord(address target, bytes memory data) private view returns (bytes32 word) {
        bool success;
        uint256 size;
        assembly {
            success := staticcall(gas(), target, add(data, 0x20), mload(data), 0x00, 0x20)
            size := returndatasize()
            word := mload(0x00)
        }
        if (!success || size != 32) {
            word = bytes32(type(uint256).max);
        }
    }

    function _onlyAdminOrPoolAdmin(address lendingPool, address account) private view {
        bytes32 poolAdminRole = _getLendingPoolRole(lendingPool, ROLE_POOL_ADMIN);
        if (!hasRole(ROLE_KASU_ADMIN, account) && !hasRole(poolAdminRole, account)) {
            revert IAccessControl.AccessControlUnauthorizedAccount(account, ROLE_POOL_ADMIN);
        }
    }

    function _isRegisteredLendingPool(address lendingPool) private view returns (bool) {
        ILendingPoolRegistry registry = _lendingPoolRegistry;
        return address(registry) != address(0) && registry.isLendingPool(lendingPool);
    }

    function _getLendingPoolRole(address lendingPool, bytes32 role) internal pure returns (bytes32) {
        return keccak256(abi.encode(lendingPool, role));
    }

    /* ========== MODIFIERS ========== */

    modifier onlyAdminOrPoolAdmin(address lendingPool, address account) {
        _onlyAdminOrPoolAdmin(lendingPool, account);
        _;
    }

    modifier onlyPoolAdminOrFactory(address lendingPool, address account) {
        if (!hasRole(ROLE_LENDING_POOL_FACTORY, account) && !hasLendingPoolRole(lendingPool, ROLE_POOL_ADMIN, account))
        {
            revert MissingRole(ROLE_POOL_ADMIN, account);
        }
        _;
    }
}
