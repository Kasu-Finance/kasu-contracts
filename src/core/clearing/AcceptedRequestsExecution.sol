// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "../interfaces/clearing/IAcceptedRequestsExecution.sol";
import "../interfaces/lendingPool/IPendingPool.sol";
import "../interfaces/lendingPool/ILendingPoolTranche.sol";
import "../interfaces/lendingPool/ILendingPoolTrancheLoss.sol";
import "../lendingPool/UserRequestIds.sol";

/**
 * @notice Accepted request execution status for the epoch.
 * @custom:member nextIndexToProcess The next request index to process.
 * @custom:member status The status of the accepted requests execution task.
 * @custom:member acceptedAssetValuePerPriority Running asset-value total of accepted withdrawals
 * per priority for the epoch. Persists across batch calls so the dust-truncation fallback can
 * respect the priority's asset budget (FV-01), and as a hard cap for every accepted withdrawal (F3).
 * @custom:member depositAmountProcessed Running total of the requested deposit amounts already processed per request
 * tranche index and priority (F3).
 * @custom:member depositAmountAccepted Running total of the deposit amounts already accepted per request tranche index,
 * priority and target tranche index (F3).
 * Both persist across batch calls so the accepted deposit amounts sum exactly to the step-3 result. They are appended
 * to the struct; the struct is only stored as a mapping value, so existing members keep their slots.
 */
struct AcceptedRequestsExecutionEpoch {
    uint256 nextIndexToProcess;
    TaskStatus status;
    mapping(uint8 priority => uint256 assetSpent) acceptedAssetValuePerPriority;
    mapping(uint256 trancheIndex => mapping(uint8 priority => uint256 amount)) depositAmountProcessed;
    mapping(
        uint256 trancheIndex => mapping(uint8 priority => mapping(uint256 targetTrancheIndex => uint256 amount))
    ) depositAmountAccepted;
}

/**
 * @title Accepted Requests Execution contract
 * @notice Contract for executing accepted deposit and accepted withdrawal requests.
 * @dev This contract is used in step 4 of the clearing process.
 * All external functions are called by the clearing coordinator contract.
 * Clearing step 4 requires looping over user pending requests and processing them.
 * It uses the results of step 2 and 3 to determine the accepted deposit and withdrawal request amounts.
 * Deposits can be accepted to multiple tranches. Whatever is not accepted will be rejected and refunded to the user.
 * Withdrawals can be partially accepted. Whatever is not accepted will remain pending.
 */
abstract contract AcceptedRequestsExecution is IAcceptedRequestsExecution {
    /// @notice Maximum number of loss-token mints drained per tranche during step 4 self-heal.
    /// @dev If a pool reported a loss with doMintLossTokens=false and never finished minting, step 4
    /// drains up to this many users per tranche at the top of each executeAcceptedRequestsBatch call.
    /// Larger pending queues revert with LossMintingStillPending so the clearer can drain manually via
    /// batchMintLossTokens before retrying.
    uint256 public constant CLEARING_MINT_BATCH_SIZE = 100;

    /// @dev epochId => AcceptedRequestsExecutionEpoch
    mapping(uint256 => AcceptedRequestsExecutionEpoch) private _acceptedRequestsExecutionPerEpoch;

    /* ========== EXTERNAL VIEW FUNCTION ========== */

    /**
     * @notice Returns the status of the accepted requests execution task.
     * @param targetEpoch The epoch of pending user request.
     * @return The status of the accepted requests execution task.
     */
    function acceptedRequestsExecutionPerEpochStatus(uint256 targetEpoch) public view returns (TaskStatus) {
        return _acceptedRequestsExecutionPerEpoch[targetEpoch].status;
    }

    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @notice Execute accepted deposit and withdrawal requests in batches.
     * @dev This is function to process step 4 of the clearing process.
     * This function can only be called by the clearing coordinator contract.
     * Requests can be processed in batches to avoid exceeding the block gas limit.
     * Loops over a batch of pending deposit and withdrawal requests and processes them.
     * Requests are processed in reverse order as when we fully processing a request, we remove it from the list.
     * Deposits can be accepted to multiple tranches. Whatever is not accepted will be rejected and refunded to the user.
     * Withdrawals can be partially accepted. Whatever is not accepted will remain pending.
     * @param targetEpoch Target epoch number.
     * @param batchSize Number of requests to process in a batch.
     */
    function executeAcceptedRequestsBatch(uint256 targetEpoch, uint256 batchSize) external {
        _onlyClearingCoordinator();

        // initialize the task if it hasn't been initialized yet for the target epoch
        if (_acceptedRequestsExecutionPerEpoch[targetEpoch].status == TaskStatus.UNINITIALIZED) {
            _initializeAcceptedRequests(targetEpoch);

            // if there are no pending requests, we can skip the processing
            if (_acceptedRequestsExecutionPerEpoch[targetEpoch].status == TaskStatus.ENDED) {
                return;
            }
        } else if (_acceptedRequestsExecutionPerEpoch[targetEpoch].status == TaskStatus.ENDED) {
            revert AcceptedRequestsExecutionAlreadyProcessed(targetEpoch);
        }

        if (batchSize == 0) {
            return;
        }

        address[] memory tranches = _lendingPoolTranches();

        // M-06: self-heal any pending loss-token mints before touching tranche shares. If the pool
        // manager reported a loss with doMintLossTokens=false and didn't finish the follow-up mint,
        // step 4 would otherwise silently revert on the first deposit/redeem via the tranche's
        // notPendingLossMint guard. Drain up to CLEARING_MINT_BATCH_SIZE users per tranche; if the
        // queue is larger, revert explicitly so the clearer can drain it manually via
        // batchMintLossTokens and retry.
        for (uint256 t; t < tranches.length; ++t) {
            ILendingPoolTrancheLoss tranche = ILendingPoolTrancheLoss(tranches[t]);
            if (tranche.isPendingLossMint()) {
                uint256 lossId = tranche.pendingLossMintId();
                tranche.batchMintLossTokens(lossId, CLEARING_MINT_BATCH_SIZE);
                if (tranche.isPendingLossMint()) {
                    revert LossMintingStillPending(address(tranche), lossId, tranche.pendingLossMintUsersRemaining());
                }
            }
        }

        ClearingData memory clearingData = _clearingDataMemory(targetEpoch);

        uint256 endingIndexInclusive;
        uint256 i;
        {
            uint256 nextIndexToProcess = _acceptedRequestsExecutionPerEpoch[targetEpoch].nextIndexToProcess;
            if (batchSize <= nextIndexToProcess) {
                unchecked {
                    endingIndexInclusive = nextIndexToProcess - (batchSize - 1);
                }
            }
            i = nextIndexToProcess;
        }

        // loop from the last index on and process the requests
        while (i >= endingIndexInclusive) {
            uint256 userRequestNftId = _pendingRequestIdByIndex(i);

            if (UserRequestIds.isDepositNft(userRequestNftId)) {
                // ### Deposit Requests Processing ###
                DepositNftDetails memory depositNftDetails = trancheDepositNftDetails(userRequestNftId);

                // only consider deposit requests from current and past epochs
                if (depositNftDetails.epochId <= targetEpoch) {
                    _processAcceptedDeposit(userRequestNftId, depositNftDetails, tranches, targetEpoch, clearingData);
                }
            } else {
                // ### Withdrawal Requests Processing ###
                WithdrawalNftDetails memory withdrawalNftDetails = trancheWithdrawalNftDetails(userRequestNftId);

                // only consider withdrawals from current and past epochs
                if (withdrawalNftDetails.epochId <= targetEpoch) {
                    _processAcceptedWithdrawal(userRequestNftId, withdrawalNftDetails, targetEpoch, clearingData);
                }
            }

            // if we've processed all requests, we can end the task
            if (i == 0) {
                _acceptedRequestsExecutionPerEpoch[targetEpoch].status = TaskStatus.ENDED;
                break;
            }

            unchecked {
                --i;
            }
        }

        _acceptedRequestsExecutionPerEpoch[targetEpoch].nextIndexToProcess = i;
    }

    /* ========== INTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @dev Accepts a deposit request into the tranches step 3 chose, and rejects (refunds) whatever is not accepted.
     * Deposits are not carried to the next epoch.
     *
     * F3: the accepted amounts of a request group (same request tranche and priority) must sum exactly to the step-3
     * result for every target tranche: never more (the pool would take more than planned) and never less (the
     * step-5 draw would revert). With `T` the group's requested total, `A` its accepted total over all target
     * tranches, `c` the requested amount of the group's requests already processed and `d` this request's amount:
     * 1. This request is accepted u = floor(A * (c + d) / T) - floor(A * c / T) in total. These totals telescope:
     *    once every request of the group is processed (c reaches T) they sum to exactly A, whatever the processing
     *    order and batch split, and each request is within one unit of its pro-rata share (u <= d as A <= T).
     * 2. u is split over the target tranches in proportion to their step-3 amounts: each tranche first receives up
     *    to its pro-rata running target floor(A_k * floor(A * (c + d) / T) / A) minus what the group already got in
     *    it, and any rounding remainder goes to the first tranches that still have room. No tranche ever exceeds
     *    its step-3 amount and the rows sum to A, so at the end every tranche has received exactly its amount.
     */
    function _processAcceptedDeposit(
        uint256 userRequestNftId,
        DepositNftDetails memory depositNftDetails,
        address[] memory tranches,
        uint256 targetEpoch,
        ClearingData memory clearingData
    ) private {
        uint256 requestTrancheIndex = _trancheIndex(tranches, depositNftDetails.tranche);

        // accepted amount of this request group for each target tranche (target index >= request tranche index)
        uint256[] memory groupAcceptedAmounts =
            clearingData.tranchePriorityDepositsAccepted[requestTrancheIndex][depositNftDetails.priority];

        uint256[] memory trancheAcceptedAmounts = _depositAcceptedAmounts(
            targetEpoch,
            requestTrancheIndex,
            depositNftDetails,
            groupAcceptedAmounts,
            clearingData.pendingDeposits.tranchePriorityDepositsAmounts[requestTrancheIndex][depositNftDetails.priority]
        );

        uint256 acceptedAmount;
        for (uint256 k = requestTrancheIndex; k < trancheAcceptedAmounts.length; ++k) {
            if (trancheAcceptedAmounts[k] == 0) continue;
            _acceptDepositRequest(userRequestNftId, _trancheAddress(tranches, k), trancheAcceptedAmounts[k]);
            acceptedAmount += trancheAcceptedAmounts[k];
        }

        // whatever is not accepted will be rejected, deposit requests are not carried to next epoch
        if (acceptedAmount < depositNftDetails.assetAmount) {
            _rejectDepositRequest(userRequestNftId);
        }
    }

    /// @dev Returns the amount of this deposit request to accept into each target tranche and records it in the
    /// group's running totals. See `_processAcceptedDeposit`.
    function _depositAcceptedAmounts(
        uint256 targetEpoch,
        uint256 requestTrancheIndex,
        DepositNftDetails memory depositNftDetails,
        uint256[] memory groupAcceptedAmounts,
        uint256 groupRequestedAmount
    ) private returns (uint256[] memory trancheAcceptedAmounts) {
        trancheAcceptedAmounts = new uint256[](groupAcceptedAmounts.length);
        if (groupRequestedAmount == 0) return trancheAcceptedAmounts;

        uint256 groupAcceptedAmount;
        for (uint256 k = requestTrancheIndex; k < groupAcceptedAmounts.length; ++k) {
            groupAcceptedAmount += groupAcceptedAmounts[k];
        }
        if (groupAcceptedAmount == 0) return trancheAcceptedAmounts;

        AcceptedRequestsExecutionEpoch storage epochExecution = _acceptedRequestsExecutionPerEpoch[targetEpoch];

        // 1. this request's total: the step of the group's running accepted total
        uint256 groupAcceptedBefore;
        uint256 groupAcceptedAfter;
        {
            uint256 processedBefore =
                epochExecution.depositAmountProcessed[requestTrancheIndex][depositNftDetails.priority];
            uint256 processedAfter = processedBefore + depositNftDetails.assetAmount;
            epochExecution.depositAmountProcessed[requestTrancheIndex][depositNftDetails.priority] = processedAfter;

            groupAcceptedBefore = groupAcceptedAmount * processedBefore / groupRequestedAmount;
            groupAcceptedAfter = groupAcceptedAmount * processedAfter / groupRequestedAmount;
        }
        uint256 amountLeft = groupAcceptedAfter - groupAcceptedBefore;

        mapping(uint256 => uint256) storage acceptedPerTranche =
            epochExecution.depositAmountAccepted[requestTrancheIndex][depositNftDetails.priority];

        // 2a. each tranche up to its pro-rata running target
        for (uint256 k = requestTrancheIndex; k < groupAcceptedAmounts.length && amountLeft > 0; ++k) {
            uint256 trancheTarget = groupAcceptedAmounts[k] * groupAcceptedAfter / groupAcceptedAmount;
            uint256 trancheAccepted = acceptedPerTranche[k];
            if (trancheTarget > trancheAccepted) {
                uint256 amount = trancheTarget - trancheAccepted;
                if (amount > amountLeft) amount = amountLeft;
                trancheAcceptedAmounts[k] = amount;
                acceptedPerTranche[k] = trancheAccepted + amount;
                amountLeft -= amount;
            }
        }

        // 2b. the rounding remainder to the first tranches with room left
        for (uint256 k = requestTrancheIndex; k < groupAcceptedAmounts.length && amountLeft > 0; ++k) {
            uint256 trancheAccepted = acceptedPerTranche[k];
            if (groupAcceptedAmounts[k] > trancheAccepted) {
                uint256 amount = groupAcceptedAmounts[k] - trancheAccepted;
                if (amount > amountLeft) amount = amountLeft;
                trancheAcceptedAmounts[k] += amount;
                acceptedPerTranche[k] = trancheAccepted + amount;
                amountLeft -= amount;
            }
        }
    }

    /**
     * @dev Accepts the pro-rata part of a withdrawal request. Whatever is not accepted remains pending.
     * F3: the asset value paid for one priority never exceeds the step-3 accepted amount for that priority. The
     * running total persists across batches; a request that would cross the budget is reduced to the budget left
     * (rounding down), so the last requests of the priority absorb the rounding and keep the rest pending.
     */
    function _processAcceptedWithdrawal(
        uint256 userRequestNftId,
        WithdrawalNftDetails memory withdrawalNftDetails,
        uint256 targetEpoch,
        ClearingData memory clearingData
    ) private {
        uint8 priority = withdrawalNftDetails.priority;
        uint256 totalAcceptedAmount = clearingData.acceptedPriorityWithdrawalAmounts[priority];
        if (totalAcceptedAmount == 0) return;

        uint256 totalWithdrawalAmount = clearingData.pendingWithdrawals.priorityWithdrawalAmounts[priority];
        if (totalWithdrawalAmount == 0) return;

        uint256 acceptedWithdrawalShares =
            withdrawalNftDetails.sharesAmount * totalAcceptedAmount / totalWithdrawalAmount;

        ILendingPoolTranche tranche = ILendingPoolTranche(withdrawalNftDetails.tranche);
        mapping(uint8 => uint256) storage assetValuePerPriority =
            _acceptedRequestsExecutionPerEpoch[targetEpoch].acceptedAssetValuePerPriority;

        uint256 acceptedAssetValue;
        if (acceptedWithdrawalShares == 0 && withdrawalNftDetails.sharesAmount > 0) {
            // Dust fallback (FV-01): accept full shares only if budget allows; else roll to next epoch.
            uint256 fullAssetValue = tranche.convertToAssets(withdrawalNftDetails.sharesAmount);
            if (assetValuePerPriority[priority] + fullAssetValue <= totalAcceptedAmount) {
                acceptedWithdrawalShares = withdrawalNftDetails.sharesAmount;
                acceptedAssetValue = fullAssetValue;
            }
        } else if (acceptedWithdrawalShares > 0) {
            acceptedAssetValue = tranche.convertToAssets(acceptedWithdrawalShares);

            // hard cap: the payouts of a priority never exceed its accepted amount (F3)
            uint256 assetBudgetLeft = totalAcceptedAmount - assetValuePerPriority[priority];
            if (acceptedAssetValue > assetBudgetLeft) {
                // shares and assets both round down, so the reduced payout is at most the budget left
                acceptedWithdrawalShares = tranche.convertToShares(assetBudgetLeft);
                acceptedAssetValue = tranche.convertToAssets(acceptedWithdrawalShares);
            }
        }

        if (acceptedWithdrawalShares > 0) {
            assetValuePerPriority[priority] += acceptedAssetValue;
            _acceptWithdrawalRequest(userRequestNftId, acceptedWithdrawalShares);
        }
    }

    function _initializeAcceptedRequests(uint256 targetEpoch) private {
        uint256 totalPendingRequests = _clearingDataStorage(targetEpoch).totalPendingRequestsToProcess;

        if (totalPendingRequests == 0) {
            _acceptedRequestsExecutionPerEpoch[targetEpoch].status = TaskStatus.ENDED;
        } else {
            unchecked {
                _acceptedRequestsExecutionPerEpoch[targetEpoch].nextIndexToProcess = totalPendingRequests - 1;
            }
            _acceptedRequestsExecutionPerEpoch[targetEpoch].status = TaskStatus.PENDING;
        }
    }

    /* ========== VIRTUAL METHODS ========== */

    // ERC721
    function _totalPendingRequests() internal view virtual returns (uint256);

    function _pendingRequestIdByIndex(uint256 index) internal view virtual returns (uint256);

    function _pendingRequestOwner(uint256 tokenId) internal view virtual returns (address);

    // Pending Pool
    function trancheDepositNftDetails(uint256 dNftId)
        public
        view
        virtual
        returns (DepositNftDetails memory depositNftDetails);

    function trancheWithdrawalNftDetails(uint256 wNftId)
        public
        view
        virtual
        returns (WithdrawalNftDetails memory withdrawalNftDetails);

    function _lendingPoolTranches() internal view virtual returns (address[] memory);

    function _trancheIndex(address[] memory tranches, address tranche) internal view virtual returns (uint256);

    function _trancheAddress(address[] memory tranches, uint256 index) internal view virtual returns (address);

    function _acceptDepositRequest(uint256 dNftID, address tranche, uint256 acceptedAmount) internal virtual;

    function _rejectDepositRequest(uint256 dNftID) internal virtual;

    function _acceptWithdrawalRequest(uint256 wNftID, uint256 acceptedShares) internal virtual;

    // Clearing Steps
    function _clearingDataStorage(uint256 epoch) internal view virtual returns (ClearingData storage);

    function _clearingDataMemory(uint256 epoch) internal view virtual returns (ClearingData memory);

    function _onlyClearingCoordinator() internal view virtual;
}
