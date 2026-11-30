// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../../../src/core/lendingPool/PendingPool.sol";

/// @notice Adds read-only getters: the step-3 deposit and withdrawal budgets of an epoch. Nothing else changes.
contract PendingPoolBudgetHarness is PendingPool {
    constructor(
        ISystemVariables systemVariables_,
        address underlyingAsset_,
        ILendingPoolManager lendingPoolManager_,
        IUserManager userManager_,
        IClearingCoordinator clearingCoordinator_,
        IAcceptedRequestsCalculation acceptedRequestsCalculation_,
        IFixedTermDeposit fixedTermDeposit_
    )
        PendingPool(
            systemVariables_,
            underlyingAsset_,
            lendingPoolManager_,
            userManager_,
            clearingCoordinator_,
            acceptedRequestsCalculation_,
            fixedTermDeposit_
        )
    {}

    function acceptedDepositBudget(uint256 epoch) external view returns (uint256 total) {
        uint256[][][] memory a = _clearingDataMemory(epoch).tranchePriorityDepositsAccepted;
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j; j < a[i].length; ++j) {
                for (uint256 k; k < a[i][j].length; ++k) {
                    total += a[i][j][k];
                }
            }
        }
    }

    function acceptedWithdrawalBudget(uint256 epoch) external view returns (uint256 total) {
        uint256[] memory a = _clearingDataMemory(epoch).acceptedPriorityWithdrawalAmounts;
        for (uint256 i; i < a.length; ++i) {
            total += a[i];
        }
    }
}
