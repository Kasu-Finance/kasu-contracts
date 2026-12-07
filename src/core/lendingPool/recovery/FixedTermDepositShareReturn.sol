// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts/interfaces/IERC4626.sol";
import "@openzeppelin/contracts/token/ERC721/extensions/IERC721Enumerable.sol";
import "../../interfaces/lendingPool/ILendingPool.sol";
import "../../interfaces/lendingPool/IPendingPool.sol";
import "../FixedTermDeposit.sol";
import "../../../shared/access/ProxyAdminOnly.sol";

/**
 * @title Fixed term deposit, one-off share return.
 * @notice The final `FixedTermDeposit` implementation of the upgrade batch plus one function that returns tranche
 * shares the contract holds for no live lock to the lender they belong to.
 * @dev Lives behind the FixedTermDeposit proxy only inside one Safe transaction:
 *   1. `ProxyAdmin.upgradeAndCall(proxy, thisImplementation, abi.encodeCall(returnOrphanedShares, ()))`
 *   2. `ProxyAdmin.upgradeAndCall(proxy, finalImplementation, "")`
 * Declares no storage (constructor immutables only), so the proxy's storage layout is the final implementation's.
 * The function runs only inside `upgradeAndCall` (proxy admin check), only while no clearing of the pool is pending,
 * only for at most the shares that no live lock of the tranche accounts for, and only when the lender's own
 * active-share record already covers what the lender will hold afterwards.
 */
contract FixedTermDepositShareReturn is FixedTermDeposit, ProxyAdminOnly {
    /// @notice Lender that receives the shares.
    address public immutable SHARE_RETURN_LENDER;
    /// @notice Tranche whose shares are returned.
    address public immutable SHARE_RETURN_TRANCHE;
    /// @notice Exact number of tranche shares returned; must not exceed the unlocked excess at execution.
    uint256 public immutable SHARE_RETURN_AMOUNT;

    /// @notice Orphaned fixed term shares were returned to their lender.
    event OrphanedSharesReturned(
        address indexed lendingPool, address indexed tranche, address indexed lender, uint256 shares, uint256 excess
    );

    /// @notice The amount is zero or more than the shares no live lock accounts for.
    error ShareReturnExceedsExcess(uint256 amount, uint256 excess);
    /// @notice The lender's active shares do not cover its tranche balance, its live locks and its shares in open
    /// withdrawal requests after the return.
    error ShareReturnNotBacked(address lender, uint256 activeShares, uint256 heldShares);
    /// @notice After the return the contract would hold fewer shares than its live locks.
    error ShareReturnCustodyShort(uint256 balance, uint256 locked);
    /// @notice The lender is not listed in the tranche users array after the return.
    error ShareReturnLenderNotListed(address lender);

    /**
     * @param systemVariables_ System variables contract (same immutable as the final implementation).
     * @param lender Lender that receives the shares.
     * @param tranche Tranche whose shares are returned.
     * @param amount Exact number of shares to return.
     */
    constructor(ISystemVariables systemVariables_, address lender, address tranche, uint256 amount)
        FixedTermDeposit(systemVariables_)
    {
        AddressLib.checkIfZero(lender);
        AddressLib.checkIfZero(tranche);
        if (amount == 0) revert ShareReturnExceedsExcess(0, 0);
        SHARE_RETURN_LENDER = lender;
        SHARE_RETURN_TRANCHE = tranche;
        SHARE_RETURN_AMOUNT = amount;
    }

    /**
     * @notice Returns `SHARE_RETURN_AMOUNT` tranche shares that no live lock accounts for to `SHARE_RETURN_LENDER`.
     * @dev Only the proxy admin (inside `upgradeAndCall`). Reverts while the pool's clearing is pending, unless
     * `0 < amount <= balance - Σ live lock shares of the tranche`, and unless afterwards the custody still covers every
     * live lock, the lender is listed in the tranche, and its active shares cover its balance, its own live locks and the
     * shares of its open withdrawal requests in the tranche (held by the pending pool, still the lender's: L-SR1).
     * The lender's records are re-asserted through the tranche's permissionless `syncTrancheUser`.
     */
    function returnOrphanedShares() external onlyProxyAdmin {
        address tranche = SHARE_RETURN_TRANCHE;
        _returnOrphanedShares(IERC4626(tranche).asset(), tranche);
    }

    function _returnOrphanedShares(address lendingPool, address tranche)
        private
        verifyTranche(lendingPool, tranche)
        verifyClearingNotPending(lendingPool)
    {
        address lender = SHARE_RETURN_LENDER;
        uint256 amount = SHARE_RETURN_AMOUNT;

        (uint256 locked, uint256 lenderLocked) = _lockedShares(lendingPool, tranche, lender);
        uint256 balance = ILendingPoolTranche(tranche).balanceOf(address(this));
        uint256 excess = balance > locked ? balance - locked : 0;
        if (amount > excess) revert ShareReturnExceedsExcess(amount, excess);

        ILendingPoolTranche(tranche).transfer(lender, amount);

        uint256 balanceAfter = ILendingPoolTranche(tranche).balanceOf(address(this));
        if (balanceAfter < locked) revert ShareReturnCustodyShort(balanceAfter, locked);

        ILendingPoolTranche(tranche).syncTrancheUser(lender);
        if (!ILendingPoolTranche(tranche).isTrancheUser(lender)) revert ShareReturnLenderNotListed(lender);

        uint256 activeShares = ILendingPoolTranche(tranche).userActiveShares(lender);
        uint256 heldShares = ILendingPoolTranche(tranche).balanceOf(lender) + lenderLocked
            + _pendingWithdrawalShares(ILendingPool(lendingPool).pendingPool(), tranche, lender);
        if (activeShares < heldShares) revert ShareReturnNotBacked(lender, activeShares, heldShares);

        emit OrphanedSharesReturned(lendingPool, tranche, lender, amount, excess);
    }

    /// @dev Σ shares of `lender`'s open withdrawal requests (wNFTs, any request source) in `tranche`.
    function _pendingWithdrawalShares(address pendingPool, address tranche, address lender)
        private
        view
        returns (uint256 shares)
    {
        uint256 count = IERC721Enumerable(pendingPool).balanceOf(lender);
        for (uint256 i; i < count; ++i) {
            WithdrawalNftDetails memory details = IPendingPool(pendingPool)
                .trancheWithdrawalNftDetails(IERC721Enumerable(pendingPool).tokenOfOwnerByIndex(lender, i));
            if (details.tranche == tranche) shares += details.sharesAmount;
        }
    }

    /// @dev Σ shares of the pool's live locks in `tranche`, and the part of it locked by `lender`.
    function _lockedShares(address lendingPool, address tranche, address lender)
        private
        view
        returns (uint256 locked, uint256 lenderLocked)
    {
        uint256[] memory ids = this.lendingPoolFixedTermDepositIds(lendingPool);
        for (uint256 i; i < ids.length; ++i) {
            UserLendingPoolFixedTermDeposit memory lock = this.lendingPoolFixedTermDeposit(lendingPool, ids[i]);
            if (this.configIdTranche(lendingPool, lock.fixedTermDepositConfigId) != tranche) continue;
            locked += lock.trancheShares;
            if (lock.user == lender) lenderLocked += lock.trancheShares;
        }
    }
}
