// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "../interfaces/lendingPool/IClaimableAssets.sol";
import "../AssetFunctionsBase.sol";
import "../../shared/AddressLib.sol";

/**
 * @title Claimable assets abstract contract.
 * @notice Pays a lender inside a clearing transaction without letting one failed payout stop the clearing.
 * @dev Declares no state variables, so inheriting it does not change the storage layout of an upgradeable contract.
 * The inheriting contract provides the claimable balance mapping through `_claimableAssetsStorage` and the total held
 * amount through `_totalClaimableAssets` / `_setTotalClaimableAssets`, declared after all of its existing state
 * variables.
 *
 * Held assets are always backed by cash (REFIX-1): the contract's asset balance is never below the total held, and
 * no outflow can spend held assets. Every outflow of the underlying asset from an inheriting contract goes through
 * `_payOrHoldAssets`, `_transferFreeAssets` or `_approveFreeAssets` (or `_claimHeldAssets` for the held assets
 * themselves), and each of them reverts with `InsufficientFreeAssets` if the amount exceeds `_freeAssetBalance()`.
 *
 * Failure handling (F2):
 * - Only the call to the underlying asset's `transfer` is caught. Every other external call stays strict.
 * - The call copies at most 32 bytes of return data, so the token cannot make the caller pay for a large return
 *   (the underlying asset is a protocol-chosen stablecoin, not a lender-controlled contract, and an ERC20 transfer
 *   gives the recipient no execution).
 * - The caller of the clearing must not be able to turn a payout into a held balance by choosing a low gas limit.
 *   Two checks make sure of that. First, the transfer is only attempted with at least `MIN_PAYOUT_GAS` left;
 *   otherwise the whole transaction reverts. This is the check that makes the property hold: it guarantees the
 *   token enough gas for a transfer whatever the caller's gas limit, including for a token behind a proxy, where
 *   the 1/64 kept back by each nested frame makes a callee's out-of-gas failure indistinguishable by `gasleft()`
 *   alone. Second, a failed call that used all the gas it was given still reverts (single-frame tokens).
 */
abstract contract ClaimableAssets is IClaimableAssets, AssetFunctionsBase {
    /**
     * @dev Minimum gas left before a payout transfer is attempted. A transfer of a proxied stablecoin with a
     * blocklist check costs at most about 60k gas (proxy delegatecall, cold blocklist and balance reads, a
     * zero-to-non-zero balance write and the event). The callee receives at least 63/64 of the gas left at the call,
     * so 150k gives such a transfer more than twice what it needs: if it still fails, the failure comes from the
     * token or the recipient, not from the gas limit the caller chose. It also leaves room for the hold bookkeeping
     * (one storage write of at most 22.1k gas and an event).
     */
    uint256 internal constant MIN_PAYOUT_GAS = 150_000;

    /* ========== EXTERNAL VIEW FUNCTIONS ========== */

    /**
     * @notice Returns the asset amount held in this contract for the user after a failed payout.
     * @param user The lender address.
     * @return The claimable asset amount.
     */
    function claimableAssets(address user) external view returns (uint256) {
        return _claimableAssetsStorage()[user];
    }

    /**
     * @notice Returns the total asset amount held in this contract for all lenders after failed payouts.
     * @return The total claimable asset amount.
     */
    function totalClaimableAssets() external view returns (uint256) {
        return _totalClaimableAssets();
    }

    /* ========== INTERNAL VIEW FUNCTIONS ========== */

    /**
     * @dev The asset balance of this contract that is not held for lenders. Never reverts: zero if the balance is
     * below the total held (which the outflow checks below prevent).
     */
    function _freeAssetBalance() internal view returns (uint256) {
        uint256 balance = _underlyingAsset.balanceOf(address(this));
        uint256 held = _totalClaimableAssets();
        unchecked {
            return balance > held ? balance - held : 0;
        }
    }

    /* ========== INTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @dev Pushes assets to the user. If the transfer fails, holds the amount for the user to claim later.
     * The caller must already have booked the payout (shares burned, totals reduced): the held amount is no longer
     * part of any pool total, which is what keeps it out of everything the pool can lend, draw or count as available.
     */
    function _payOrHoldAssets(address user, uint256 amount) internal {
        if (amount == 0) return;

        // a payout, paid or held, must be backed by assets that are not already held for another lender
        _verifyFreeAssets(amount);

        if (!_tryTransferAssets(user, amount)) {
            _claimableAssetsStorage()[user] += amount;
            _setTotalClaimableAssets(_totalClaimableAssets() + amount);
            emit AssetsHeldForClaim(user, amount);
        }
    }

    /// @dev Strict transfer of assets that are not held for lenders.
    function _transferFreeAssets(address recipient, uint256 amount) internal {
        _verifyFreeAssets(amount);
        _transferAssets(recipient, amount);
    }

    /// @dev Allowance for a protocol contract to pull assets that are not held for lenders.
    function _approveFreeAssets(address spender, uint256 amount) internal {
        _verifyFreeAssets(amount);
        _approveAsset(spender, amount);
    }

    function _verifyFreeAssets(uint256 amount) private view {
        uint256 freeAssets = _freeAssetBalance();
        if (amount > freeAssets) revert InsufficientFreeAssets(amount, freeAssets);
    }

    /**
     * @dev Pays all assets held for the user to the recipient. Checks-effects-interactions: the balance is cleared
     * before the transfer, and the transfer is strict, so a failed claim reverts and leaves the balance in place.
     */
    function _claimHeldAssets(address user, address recipient) internal returns (uint256 claimedAmount) {
        claimedAmount = _claimableAssetsStorage()[user];
        if (claimedAmount == 0) return 0;

        AddressLib.checkIfZero(recipient);

        delete _claimableAssetsStorage()[user];
        _setTotalClaimableAssets(_totalClaimableAssets() - claimedAmount);

        emit HeldAssetsClaimed(user, recipient, claimedAmount);

        _transferAssets(recipient, claimedAmount);
    }

    /**
     * @dev Calls `transfer` on the underlying asset and returns whether it succeeded, with the same success rules as
     * SafeERC20: the call must not revert, and it must return `true` or (for a token that returns nothing) the asset
     * must be a contract. Reverts with `AssetTransferOutOfGas` if less than `MIN_PAYOUT_GAS` is left before the
     * call, or if the call failed after using all the gas it was given.
     */
    function _tryTransferAssets(address recipient, uint256 amount) internal returns (bool success) {
        if (gasleft() < MIN_PAYOUT_GAS) revert AssetTransferOutOfGas();

        address token = address(_underlyingAsset);
        bytes memory data = abi.encodeCall(IERC20.transfer, (recipient, amount));
        uint256 gasBefore = gasleft();
        uint256 returnSize;
        uint256 returnValue;

        assembly ("memory-safe") {
            success := call(gas(), token, 0, add(data, 0x20), mload(data), 0, 0x20)
            returnSize := returndatasize()
            returnValue := mload(0)
        }

        if (!success) {
            // second line of defence (the gas floor above is the primary one): a single-frame callee that used all
            // the gas it received leaves at most 1/64 behind; do not record such a failure as a failed payout
            if (gasleft() <= gasBefore / 63) revert AssetTransferOutOfGas();
            return false;
        }

        if (returnSize == 0) {
            return token.code.length > 0;
        }

        return returnSize >= 32 && returnValue == 1;
    }

    /* ========== VIRTUAL METHODS ========== */

    /// @dev Claimable balance per user, declared by the inheriting contract after its existing state variables.
    function _claimableAssetsStorage() internal view virtual returns (mapping(address => uint256) storage);

    /// @dev Sum of all claimable balances, declared by the inheriting contract after its existing state variables.
    function _totalClaimableAssets() internal view virtual returns (uint256);

    function _setTotalClaimableAssets(uint256 total) internal virtual;
}
