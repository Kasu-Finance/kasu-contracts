// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/**
 * @notice Entry points that only run inside `ProxyAdmin.upgradeAndCall`.
 */
abstract contract ProxyAdminOnly {
    /// @notice The caller is not this proxy's admin. Proxy-admin entry points run only inside `upgradeAndCall`.
    error CallerNotProxyAdmin(address caller);

    /// @dev The transparent proxy forwards no call from its admin except `upgradeToAndCall`, so the ProxyAdmin is
    /// the caller only inside `ProxyAdmin.upgradeAndCall`, which only the ProxyAdmin owner can send.
    modifier onlyProxyAdmin() {
        if (msg.sender != ERC1967Utils.getAdmin()) {
            revert CallerNotProxyAdmin(msg.sender);
        }
        _;
    }
}
