// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.4;

/**
 * @title Minimal CreateX interface
 * @notice The two CreateX functions used to deploy the KASU token with CREATE3.
 * @dev CreateX is deployed at 0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed on every supported chain.
 * Source: https://github.com/pcaversaccio/createx (src/ICreateX.sol). Vendored subset, unchanged signatures.
 */
interface ICreateX {
    /**
     * @dev Deploys `initCode` with CREATE3. `salt` is guarded by CreateX before use (see its docs:
     * first 20 bytes = msg.sender makes the salt permissioned; the 21st byte 0x00 disables cross-chain
     * redeploy protection, 0x01 enables it).
     */
    function deployCreate3(bytes32 salt, bytes memory initCode) external payable returns (address newContract);

    /// @dev Returns the CREATE3 address for an already guarded `salt`, with CreateX as the deployer.
    function computeCreate3Address(bytes32 salt) external view returns (address computedAddress);
}
