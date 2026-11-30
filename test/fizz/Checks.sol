// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Handlers} from "./handlers/Handlers.sol";

/// @notice Assertion-mode entry points: one per global property, so each broken property is reported
///         and shrunk on its own (Medusa skips `property_` functions when property mode is off).
abstract contract Checks is Handlers {
    function inv_GL01_trancheActiveSharesSum() public {
        property_GL01_trancheActiveSharesSum();
    }

    function inv_GL02_trancheUserListMatchesHolders() public {
        property_GL02_trancheUserListMatchesHolders();
    }

    function inv_GL03_activeTrancheCount() public {
        property_GL03_activeTrancheCount();
    }

    function inv_GL04_poolTokenSupply() public {
        property_GL04_poolTokenSupply();
    }

    function inv_GL05_poolCashCoversClaims() public {
        property_GL05_poolCashCoversClaims();
    }

    function inv_GL06_GL07_pendingPoolEscrow() public {
        property_GL06_GL07_pendingPoolEscrow();
    }

    function inv_GL08_fixedTermCustody() public {
        property_GL08_fixedTermCustody();
    }

    function inv_GL09_noZeroShareLocks() public {
        property_GL09_noZeroShareLocks();
    }

    function inv_GL10_stoppedPoolOwesNothing() public {
        property_GL10_stoppedPoolOwesNothing();
    }

    function inv_GL11_noLockAfterStop() public {
        property_GL11_noLockAfterStop();
    }

    function inv_GL12_noPremiumForLockEpoch() public {
        property_GL12_noPremiumForLockEpoch();
    }

    function inv_GL13_clearingNotBlockedByRecipient() public {
        property_GL13_clearingNotBlockedByRecipient();
    }

    function inv_GL14_drawNeverRevertsAfterStep3() public {
        property_GL14_drawNeverRevertsAfterStep3();
    }

    function inv_GL15_step4WithinBudget() public {
        property_GL15_step4WithinBudget();
    }

    function inv_GL16_clearingNeverPanics() public {
        property_GL16_clearingNeverPanics();
    }

    function inv_GL17_fullExitNeverPanics() public {
        property_GL17_fullExitNeverPanics();
    }

    function inv_GL18_clearingOnlyKnownReverts() public {
        property_GL18_clearingOnlyKnownReverts();
    }

    function inv_GL19_lossWaterfall() public {
        property_GL19_lossWaterfall();
    }

    function inv_GL20_GL21_lossTokens() public {
        property_GL20_GL21_lossTokens();
    }

    function inv_GL22_depositRequestsProcessed() public {
        property_GL22_depositRequestsProcessed();
    }

    function inv_GL23_lenderWithdrawalBound() public {
        property_GL23_lenderWithdrawalBound();
    }

    function inv_GL24_feeArithmetic() public {
        property_GL24_feeArithmetic();
    }

    function inv_GL32_sharePriceMonotoneInClearing() public {
        property_GL32_sharePriceMonotoneInClearing();
    }

    function inv_GL33_clearingNotBlockedByPendingLossMint() public {
        property_GL33_clearingNotBlockedByPendingLossMint();
    }

    function inv_GL34_heldPayoutsBacked() public {
        property_GL34_heldPayoutsBacked();
    }

    function inv_GL35_step4DepositsMatchStep3() public {
        property_GL35_step4DepositsMatchStep3();
    }

    function inv_GL36_feesBookedMatchSnapshot() public {
        property_GL36_feesBookedMatchSnapshot();
    }

    function inv_GL37_feesOnlyToActiveShares() public {
        property_GL37_feesOnlyToActiveShares();
    }

    function inv_GL39_autoLockJudgesRequestMinimum() public {
        property_GL39_autoLockJudgesRequestMinimum();
    }

    function inv_GL40_zeroEcosystemRateSendsNothing() public {
        property_GL40_zeroEcosystemRateSendsNothing();
    }

    function inv_GL38_oneStakeOneLoyaltyLevel() public {
        property_GL38_oneStakeOneLoyaltyLevel();
    }

    function inv_GL31_feeManagerSolvent() public {
        property_GL31_feeManagerSolvent();
    }

    function inv_GL25_GL26_ksuFeeSolvency() public {
        property_GL25_GL26_ksuFeeSolvency();
    }

    function inv_GL27_noDustFeeCapture() public {
        property_GL27_noDustFeeCapture();
    }

    function inv_GL28_noJitFeeCapture() public {
        property_GL28_noJitFeeCapture();
    }

    function inv_GL29_GL30_ksuLockingBooks() public {
        property_GL29_GL30_ksuLockingBooks();
    }

}
