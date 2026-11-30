// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../../src/shared/access/KasuController.sol";

/// @notice A controller as deployed before the lending pool registry: initialized at version 1 with no registry.
contract KasuControllerV1Harness is KasuController {
    function initializeV1(address admin, address factory) external initializer {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ROLE_LENDING_POOL_FACTORY, factory);
    }
}
