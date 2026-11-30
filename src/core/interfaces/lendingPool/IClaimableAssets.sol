// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

/**
 * @notice Assets held for a lender after a payout to the lender failed during clearing.
 * @dev Implemented by the contracts that pay lenders inside a clearing transaction (LendingPool and PendingPool).
 * When the push transfer to the lender fails, the amount stays in the paying contract, is recorded as the lender's
 * claimable balance and is excluded from everything the pool can lend, draw or count as available.
 */
interface IClaimableAssets {
    /* ========== EXTERNAL VIEW FUNCTIONS ========== */

    /**
     * @notice Returns the asset amount held in this contract for the user after a failed payout.
     * @param user The lender address.
     * @return The claimable asset amount.
     */
    function claimableAssets(address user) external view returns (uint256);

    /**
     * @notice Returns the total asset amount held in this contract for all lenders after failed payouts.
     * @dev The contract's asset balance is never below this amount: no payout, draw, fee or other outflow can spend
     * held assets.
     * @return The total claimable asset amount.
     */
    function totalClaimableAssets() external view returns (uint256);

    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @notice Pays the user's held assets to the recipient.
     * @dev Only callable by the lending pool manager. The manager names the user itself on a lender's claim, and
     * another address only on a Kasu admin redirect.
     * @param user The lender whose held assets are paid out.
     * @param recipient The address that receives the assets.
     * @return claimedAmount The asset amount paid out. Zero if nothing was held for the user.
     */
    function claimAssets(address user, address recipient) external returns (uint256 claimedAmount);

    /* ========== EVENTS ========== */

    /**
     * @notice Emitted when a payout to a lender failed and the amount is held for a later claim.
     * @param user The lender address.
     * @param amount The asset amount held.
     */
    event AssetsHeldForClaim(address indexed user, uint256 amount);

    /**
     * @notice Emitted when a lender's held assets are paid out, to the lender (claim) or to another address (Kasu
     * admin redirect).
     * @param user The lender address.
     * @param recipient The address that received the assets.
     * @param amount The asset amount paid out.
     */
    event HeldAssetsClaimed(address indexed user, address indexed recipient, uint256 amount);

    /* ========== ERRORS ========== */

    /**
     * @notice Used when a payout transfer ran out of gas, so the failure may have been caused by the caller's gas limit.
     */
    error AssetTransferOutOfGas();

    /**
     * @notice Used when an outflow would spend assets held for lenders.
     * @param amount The asset amount of the outflow.
     * @param freeAssets The asset balance of the contract that is not held for lenders.
     */
    error InsufficientFreeAssets(uint256 amount, uint256 freeAssets);
}
