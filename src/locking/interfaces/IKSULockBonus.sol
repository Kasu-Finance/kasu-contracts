// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

interface IKSULockBonus {
    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    function sendBonus(uint256 requestedAmount) external returns (uint256 sentAmount);

    /* ========== ERRORS ========== */

    error OnlyProxyAdmin(address caller);
    error OnlyKSULocking(address caller);
}
