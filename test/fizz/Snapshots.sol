// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Base, LendingPoolTrancheHarness, UserLendingPoolFixedTermDeposit} from "./Base.sol";

/// @notice Before/after state around one doClearing call (the only place interest, fees,
///         accepted deposits, step-4 payouts and the draw happen).
abstract contract Snapshots is Base {
    struct State {
        uint256 feesOwed;
        uint256 userOwed;
        uint256 lpToFeeManager;
        uint256 borrowerBalance;
        uint256 toKsuLocking;
        uint256 eligibleRKSU;
        uint256[4] actorValue;
        uint256[4] actorAccepted;
        uint256[4] actorPaid;
        uint256[4] actorRewards;
        uint256[3] trPrice; // assets per 1e6 whole shares
        // fixed-term locks whose lock epoch is the clearing target epoch
        uint256 nSameEpochLocks;
        uint256[16] sameEpochLockIds;
        uint256[16] sameEpochLockShares;
    }

    State internal stateBefore;
    State internal stateAfter;

    function actorAccepted(address a) internal view returns (uint256) {
        uint256 sent = usdc.sentBy(a);
        uint256 back = usdc.ppPaidTo(a) + ppHeld(a) + actorPendingDeposits(a);
        return sent > back ? sent - back : 0;
    }

    function _takeSnapshot(State storage s, uint256 targetEpoch) private {
        s.feesOwed = pool.feesOwedAmount();
        s.userOwed = pool.userOwedAmount();
        s.lpToFeeManager = usdc.lpToFeeManager();
        s.borrowerBalance = usdc.balanceOf(BORROWER);
        s.toKsuLocking = usdc.toKsuLocking();
        s.eligibleRKSU = ksuLocking.eligibleRKSUForFees();
        for (uint256 i; i < actors.length; ++i) {
            address a = actors[i];
            s.actorValue[i] = actorValue(a);
            s.actorAccepted[i] = actorAccepted(a);
            s.actorPaid[i] = usdc.lpPaidTo(a) + lpHeld(a);
            s.actorRewards[i] = ksuLocking.rewards(a);
        }
        for (uint256 i; i < tranches.length; ++i) {
            LendingPoolTrancheHarness tr = LendingPoolTrancheHarness(tranches[i]);
            s.trPrice[i] = tr.totalSupply() == 0 ? 0 : tr.convertToAssets(1e6 * 10 ** tr.decimals());
        }
        // locks created in the target epoch (manual locks only reach this)
        s.nSameEpochLocks = 0;
        uint256[] memory ids = ftd.lendingPoolFixedTermDepositIds(address(pool));
        for (uint256 i; i < ids.length && s.nSameEpochLocks < 16; ++i) {
            UserLendingPoolFixedTermDeposit memory d = ftd.lendingPoolFixedTermDeposit(address(pool), ids[i]);
            if (d.epochLockNumber == targetEpoch) {
                s.sameEpochLockIds[s.nSameEpochLocks] = ids[i];
                s.sameEpochLockShares[s.nSameEpochLocks] = d.trancheShares;
                s.nSameEpochLocks++;
            }
        }
    }

    function snapshotBefore(uint256 targetEpoch) internal {
        _takeSnapshot(stateBefore, targetEpoch);
    }

    function snapshotAfter(uint256 targetEpoch) internal {
        _takeSnapshot(stateAfter, targetEpoch);
    }
}
