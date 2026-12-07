// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "../shared/AddressLib.sol";

/**
 * @title KASU token
 * @notice Kasu ecosystem token. Fixed supply, minted once at construction.
 * @dev Not upgradeable. No owner, no mint function, no pause, no blacklist and no vote tracking.
 * Holders can burn their own tokens, or tokens they are allowed to spend.
 * Deployed with CREATE3 through CreateX; see `scripts/deploy/deployKasuToken.ts`.
 */
contract KASU is ERC20, ERC20Permit, ERC20Burnable {
    /// @notice Total supply, minted once to the recipient in the constructor.
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 ether;

    /* ========== CONSTRUCTOR ========== */

    /**
     * @notice Mints the whole fixed supply to the recipient.
     * @param recipient Address that receives the total supply. Must be non-zero.
     */
    constructor(address recipient) ERC20("Kasu", "KASU") ERC20Permit("Kasu") {
        AddressLib.checkIfZero(recipient);

        _mint(recipient, TOTAL_SUPPLY);
    }
}
