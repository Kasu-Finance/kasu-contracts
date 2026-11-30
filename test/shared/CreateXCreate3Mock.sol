// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../../vendor/createx/ICreateX.sol";

/**
 * @notice Test double of CreateX's CREATE3 path (salt guard + CREATE3 proxy), written from the CreateX docs.
 * @dev Only for unit tests: the real CreateX bytecode is not available offline. The deploy script cross-checks its
 * address computation against the real CreateX (`computeCreate3Address`) at deploy time.
 */
contract CreateXCreate3Mock is ICreateX {
    /// @dev CreateX CREATE3 proxy init code; keccak256 = 0x21c35dbe...7c1f.
    bytes internal constant PROXY_CHILD_BYTECODE = hex"67363d3d37363d34f03d5260086018f3";

    error InvalidSalt();
    error FailedContractCreation();

    function test_mock() external pure {}

    function deployCreate3(bytes32 salt, bytes memory initCode) external payable returns (address newContract) {
        bytes32 guardedSalt = _guard(salt);
        bytes memory proxyChildBytecode = PROXY_CHILD_BYTECODE;
        address proxy;
        assembly ("memory-safe") {
            proxy := create2(0, add(proxyChildBytecode, 32), mload(proxyChildBytecode), guardedSalt)
        }
        if (proxy == address(0)) revert FailedContractCreation();

        newContract = computeCreate3Address(guardedSalt);
        (bool success,) = proxy.call{value: msg.value}(initCode);
        if (!success || newContract.code.length == 0) revert FailedContractCreation();
    }

    function computeCreate3Address(bytes32 salt) public view returns (address) {
        address proxy = address(
            uint160(
                uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, keccak256(PROXY_CHILD_BYTECODE))))
            )
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", proxy, hex"01")))));
    }

    /// @dev CreateX `_guard` for the salt kinds used here: msg.sender-permissioned (flag 0x00 or 0x01) and others.
    function _guard(bytes32 salt) internal view returns (bytes32) {
        address saltSender = address(bytes20(salt));
        bytes1 flag = salt[20];
        if (saltSender == msg.sender) {
            if (flag == 0x01) return keccak256(abi.encode(msg.sender, block.chainid, salt));
            if (flag == 0x00) return keccak256(abi.encodePacked(bytes32(uint256(uint160(msg.sender))), salt));
            revert InvalidSalt();
        }
        if (saltSender == address(0) && flag == 0x01) {
            return keccak256(abi.encodePacked(bytes32(block.chainid), salt));
        }
        // any other salt, including one that names another account, is hashed: a different address
        return keccak256(abi.encode(salt));
    }
}
