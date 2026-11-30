// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Snapshots} from "./Snapshots.sol";
import {PropertiesAsserts} from "./utils/PropertiesAsserts.sol";
import {
    LendingPoolTrancheHarness,
    UserLendingPoolFixedTermDeposit,
    FixedTermDepositConfig,
    DepositNftDetails,
    WithdrawalNftDetails,
    UserRequestIds,
    UserLock
} from "./Base.sol";
import {LossDetails} from "../../src/core/interfaces/lendingPool/ILendingPoolTrancheLoss.sol";

/// @notice Global properties. Spec IDs (GL-NN) match PROPERTIES.md.
///         Each returns true so Medusa's property mode and Echidna's assertion mode both work.
abstract contract Properties is PropertiesAsserts, Snapshots {
    uint256 internal constant MIN_ASSETS_AFTER_LOSS = 10 * 1e6;

    // ―――――――――――――――――――― Tranche share accounting ―――――――――――――――――――――

    /// GL-01 (X-1) Σ userActiveShares == tranche.totalSupply()  [HOLD]
    function property_GL01_trancheActiveSharesSum() public returns (bool) {
        for (uint256 i; i < tranches.length; ++i) {
            LendingPoolTrancheHarness tr = LendingPoolTrancheHarness(tranches[i]);
            uint256 sum;
            for (uint256 a; a < actors.length; ++a) {
                sum += tr.userActiveShares(actors[a]);
            }
            eq(sum, tr.totalSupply(), "GL-01 sum of userActiveShares != tranche totalSupply");
        }
        return true;
    }

    /// GL-02 (H-21/H-30) tranche user list == {u : userActiveShares[u] > 0}  [BREAK: zero-share removal]
    function property_GL02_trancheUserListMatchesHolders() public returns (bool) {
        for (uint256 i; i < tranches.length; ++i) {
            LendingPoolTrancheHarness tr = LendingPoolTrancheHarness(tranches[i]);
            address[] memory users = tr.trancheUsers();
            uint256 holders;
            for (uint256 a; a < actors.length; ++a) {
                bool inList;
                for (uint256 k; k < users.length; ++k) {
                    if (users[k] == actors[a]) inList = true;
                }
                bool holds = tr.userActiveShares(actors[a]) > 0;
                if (holds) holders++;
                t(inList == holds, "GL-02 tranche user list disagrees with userActiveShares");
            }
            eq(users.length, holders, "GL-02 tranche user list length != number of holders");
        }
        return true;
    }

    /// GL-03 (X-2) UserManager active-tranche count == real count, and no open (re)initializer exists  [HOLD since K1]
    function property_GL03_activeTrancheCount() public returns (bool) {
        t(!ghosts.reinitCalled, "GL-03 a (re)initializer or migration was callable by a non-admin");
        for (uint256 a; a < actors.length; ++a) {
            eq(umCount(actors[a]), realTrancheCount(actors[a]), "GL-03 UserManager active tranche count != real count");
        }
        return true;
    }

    // ―――――――――――――――――――― Pool token / cash ―――――――――――――――――――――

    /// GL-04 (I-2) pool token supply == FLC + Σ tranche balances, and the pool holds exactly FLC  [HOLD]
    function property_GL04_poolTokenSupply() public returns (bool) {
        uint256 sum = pool.firstLossCapital();
        for (uint256 i; i < tranches.length; ++i) {
            sum += pool.balanceOf(tranches[i]);
        }
        eq(pool.totalSupply(), sum, "GL-04 pool totalSupply != FLC + tranche balances");
        eq(pool.balanceOf(address(pool)), pool.firstLossCapital(), "GL-04 pool self-balance != FLC");
        return true;
    }

    /// GL-05 (I-1/E-1) pool cash covers tranche balances less owed: USDC(pool) >= totalSupply - userOwed  [HOLD]
    function property_GL05_poolCashCoversClaims() public returns (bool) {
        gte(
            usdc.balanceOf(address(pool)), pool.totalSupply() - pool.userOwedAmount(), "GL-05 pool cash < supply - owed"
        );
        return true;
    }

    // ―――――――――――――――――――― Pending pool ―――――――――――――――――――――

    /// GL-06 (I-3) pending deposit total == Σ live dNFT amounts, backed by PendingPool cash  [HOLD]
    /// GL-07 (I-5) PendingPool tranche shares == Σ live wNFT shares  [HOLD]
    function property_GL06_GL07_pendingPoolEscrow() public returns (bool) {
        uint256 n = pp.totalSupply();
        uint256 dSum;
        uint256[3] memory wSum;
        for (uint256 i; i < n; ++i) {
            uint256 id = pp.tokenByIndex(i);
            if (UserRequestIds.isDepositNft(id)) {
                dSum += pp.trancheDepositNftDetails(id).assetAmount;
            } else {
                WithdrawalNftDetails memory w = pp.trancheWithdrawalNftDetails(id);
                for (uint256 k; k < tranches.length; ++k) {
                    if (tranches[k] == w.tranche) wSum[k] += w.sharesAmount;
                }
            }
        }
        eq(pp.totalPendingDepositAmount(), dSum, "GL-06 totalPendingDepositAmount != sum of dNFT amounts");
        gte(usdc.balanceOf(address(pp)), dSum, "GL-06 PendingPool cash < pending deposits");
        for (uint256 k; k < tranches.length; ++k) {
            eq(
                LendingPoolTrancheHarness(tranches[k]).balanceOf(address(pp)),
                wSum[k],
                "GL-07 PendingPool shares != sum of wNFT shares"
            );
        }
        return true;
    }

    // ―――――――――――――――――――― Fixed-term deposits ―――――――――――――――――――――

    /// GL-08 (I-6/I-7) FixedTermDeposit holds exactly Σ live lock shares per tranche; every listed id is live  [HOLD]
    function property_GL08_fixedTermCustody() public returns (bool) {
        uint256[] memory ids = ftd.lendingPoolFixedTermDepositIds(address(pool));
        uint256[3] memory sums;
        for (uint256 i; i < ids.length; ++i) {
            UserLendingPoolFixedTermDeposit memory d = ftd.lendingPoolFixedTermDeposit(address(pool), ids[i]);
            t(d.user != address(0), "GL-08 listed fixed-term id has no lock");
            address tr = ftd.lendingPoolFixedTermConfig(address(pool), d.fixedTermDepositConfigId).tranche;
            for (uint256 k; k < tranches.length; ++k) {
                if (tranches[k] == tr) sums[k] += d.trancheShares;
            }
        }
        for (uint256 k; k < tranches.length; ++k) {
            eq(
                LendingPoolTrancheHarness(tranches[k]).balanceOf(address(ftd)),
                sums[k],
                "GL-08 FTD custody != sum of lock shares"
            );
        }
        return true;
    }

    /// GL-09 no fixed-term lock of zero shares exists  [BREAK: zero-share lock spam]
    function property_GL09_noZeroShareLocks() public returns (bool) {
        eq(ghosts.zeroShareLocks, 0, "GL-09 a zero-share fixed-term lock was created");
        return true;
    }

    /// GL-10 a stopped pool owes nothing: no interest or fee is booked after stop  [BREAK: fixed interest after stop]
    function property_GL10_stoppedPoolOwesNothing() public returns (bool) {
        if (!ghosts.stopped) return true;
        eq(pool.userOwedAmount() + pool.feesOwedAmount(), 0, "GL-10 stopped pool booked owed interest/fees");
        eq(ghosts.owedAfterStop, 0, "GL-10 stopped pool booked owed interest/fees (seen earlier)");
        return true;
    }

    /// GL-11 no new fixed-term lock can be opened in a stopped pool  [BREAK]
    function property_GL11_noLockAfterStop() public returns (bool) {
        eq(ghosts.locksAfterStop, 0, "GL-11 a fixed-term lock was opened in a stopped pool");
        return true;
    }

    /// GL-12 the fixed rate is never applied for the epoch in which the lock was made  [BREAK: manual-lock extra epoch]
    function property_GL12_noPremiumForLockEpoch() public returns (bool) {
        eq(ghosts.premiumInLockEpochCount, 0, "GL-12 fixed-rate diff applied for the lock's own epoch");
        return true;
    }

    // ―――――――――――――――――――― Clearing liveness ―――――――――――――――――――――

    /// GL-13 one blocked recipient cannot stop clearing  [BREAK]
    function property_GL13_clearingNotBlockedByRecipient() public returns (bool) {
        eq(ghosts.clearingBlockedByRecipient, 0, "GL-13 clearing reverted on a blocked recipient");
        return true;
    }

    /// GL-14 the step-5 draw never reverts once step 3 accepted the draw amount  [BREAK]
    function property_GL14_drawNeverRevertsAfterStep3() public returns (bool) {
        eq(ghosts.clearingDrawReverted, 0, "GL-14 step-5 draw reverted (DrawAmountCantBeGreaterThanAvailableAmount)");
        return true;
    }

    /// GL-15 (I-23/E-5) step 4 pays withdrawals within the step-3 budget  [BREAK: +1 overpay]
    function property_GL15_step4WithinBudget() public returns (bool) {
        eq(ghosts.maxStep4Overpay, 0, "GL-15 step 4 paid more than the accepted withdrawal amount");
        return true;
    }

    /// GL-34 (F2, REFIX-1) payouts held after a failed transfer are backed by cash outside every pool total, on
    /// every path (forced ones included): cash >= total held, the tracked total equals the sum of the held balances,
    /// the booked availability never underflows, and `availableFunds()` never reverts and never counts held cash
    /// [HOLD]
    function property_GL34_heldPayoutsBacked() public returns (bool) {
        uint256 lpHeldNow;
        uint256 ppHeldNow;
        for (uint256 a; a < actors.length; ++a) {
            lpHeldNow += pool.claimableAssets(actors[a]);
            ppHeldNow += pp.claimableAssets(actors[a]);
        }
        uint256 lpCash = usdc.balanceOf(address(pool));
        uint256 ppCash = usdc.balanceOf(address(pp));
        eq(pool.totalClaimableAssets(), lpHeldNow, "GL-34 pool total held != sum of held payouts");
        eq(pp.totalClaimableAssets(), ppHeldNow, "GL-34 PendingPool total held != sum of held refunds");
        gte(lpCash, lpHeldNow, "GL-34 pool cash < held payouts");
        gte(ppCash, ppHeldNow, "GL-34 PendingPool cash < held refunds");
        gte(pool.totalSupply(), pool.userOwedAmount(), "GL-34 booked available funds underflow");
        gte(
            lpCash,
            pool.totalSupply() - pool.userOwedAmount() + lpHeldNow,
            "GL-34 pool cash < available funds + held payouts"
        );
        try pool.availableFunds() returns (uint256 available) {
            lte(available, lpCash - lpHeldNow, "GL-34 available funds count held cash");
        } catch {
            t(false, "GL-34 availableFunds() reverted");
        }
        gte(
            ppCash,
            pp.totalPendingDepositAmount() + ppHeldNow,
            "GL-34 PendingPool cash < pending deposits + held refunds"
        );
        return true;
    }

    /// GL-35 (F3) step 4 accepts exactly the deposit amount step 3 accepted  [HOLD]
    function property_GL35_step4DepositsMatchStep3() public returns (bool) {
        eq(ghosts.step4DepositMismatches, 0, "GL-35 step 4 accepted deposits != step-3 accepted amount");
        return true;
    }

    /// GL-16 clearing never reverts with a Solidity panic (underflow etc.)  [BREAK: K-1 count underflow]
    function property_GL16_clearingNeverPanics() public returns (bool) {
        eq(ghosts.clearingPanics, 0, "GL-16 clearing reverted with a panic");
        return true;
    }

    /// GL-17 a lender's full exit never reverts with a panic  [BREAK: K-1]
    function property_GL17_fullExitNeverPanics() public returns (bool) {
        eq(ghosts.fullExitPanics, 0, "GL-17 full exit reverted with a panic");
        return true;
    }

    /// GL-18 clearing only reverts for input/configuration reasons  [EXPLORATORY]
    function property_GL18_clearingOnlyKnownReverts() public returns (bool) {
        eq(ghosts.clearingOtherReverts, 0, "GL-18 clearing reverted with an unexpected error");
        return true;
    }

    // ―――――――――――――――――――― Losses ―――――――――――――――――――――

    /// GL-19 (E-4) loss waterfall: FLC first, then tranche 0 (junior) upward  [HOLD]
    function property_GL19_lossWaterfall() public returns (bool) {
        eq(ghosts.waterfallViolations, 0, "GL-19 loss hit a tranche before FLC / a more junior tranche was exhausted");
        return true;
    }

    /// GL-20 (I-13/H-21) loss tokens: every holder at loss time gets its active shares; Σ == totalLossShares  [HOLD]
    /// GL-21 (I-13) Σ claimed <= recovered <= lossAmount  [HOLD]
    function property_GL20_GL21_lossTokens() public returns (bool) {
        for (uint256 i; i < tranches.length; ++i) {
            LendingPoolTrancheHarness tr = LendingPoolTrancheHarness(tranches[i]);
            uint256[] storage ids = trackedLosses[tranches[i]];
            for (uint256 j; j < ids.length; ++j) {
                uint256 id = ids[j];
                LossDetails memory d = tr.lossDetails(id);
                uint256 claimed;
                for (uint256 a; a < actors.length; ++a) {
                    claimed += tr.userClaimedLosses(actors[a], id);
                }
                lte(claimed, d.recoveredAmount, "GL-21 claimed > recovered");
                lte(d.recoveredAmount, d.lossAmount, "GL-21 recovered > loss");
                if (!tr.isLossMintingComplete(id)) continue;
                uint256 sum;
                for (uint256 a; a < actors.length; ++a) {
                    uint256 bal = tr.balanceOf(actors[a], id);
                    sum += bal;
                    eq(bal, lossSnap[tranches[i]][id][actors[a]], "GL-20 loss tokens != active shares at loss time");
                }
                eq(sum, d.totalLossShares, "GL-20 sum of loss tokens != totalLossShares");
            }
        }
        return true;
    }

    // ―――――――――――――――――――― Request processing ―――――――――――――――――――――

    /// GL-22 (H-13) after a normal clearing of epoch E, no deposit request of epoch <= E is left  [HOLD]
    function property_GL22_depositRequestsProcessed() public returns (bool) {
        if (!ghosts.anyNormalEnded) return true;
        uint256 n = pp.totalSupply();
        for (uint256 i; i < n; ++i) {
            uint256 id = pp.tokenByIndex(i);
            if (!UserRequestIds.isDepositNft(id)) continue;
            DepositNftDetails memory d = pp.trancheDepositNftDetails(id);
            t(d.epochId > ghosts.lastNormalEndedEpoch, "GL-22 a deposit request of a cleared epoch was skipped");
        }
        return true;
    }

    // ―――――――――――――――――――― Lender bound / fees ―――――――――――――――――――――

    /// GL-23 no lender withdraws more than accepted deposits plus interest credited to it  [HOLD]
    function property_GL23_lenderWithdrawalBound() public returns (bool) {
        for (uint256 a; a < actors.length; ++a) {
            address x = actors[a];
            int256 cap = int256(actorAccepted(x)) + ghostInterest[x]
                + int256(3 * ghosts.clearingCalls + 3 * ghostRedemptions[x] + 3);
            t(int256(usdc.lpPaidTo(x) + lpHeld(x)) <= cap, "GL-23 lender withdrew more than deposited + accrued");
        }
        return true;
    }

    /// GL-24 (E-3) fees: feesOwed + fees paid == fees booked; booked fees <= performanceFee x gross interest  [HOLD]
    function property_GL24_feeArithmetic() public returns (bool) {
        t(
            int256(pool.feesOwedAmount() + usdc.lpToFeeManager()) == ghosts.cumFeesBookedSigned,
            "GL-24 feesOwed + paid != fees booked"
        );
        int256 gross = ghosts.cumFeesBookedSigned + ghosts.cumUserInterest;
        if (gross > 0) {
            t(
                ghosts.cumFeesBookedSigned * 100_00
                    <= int256(ghosts.maxPerfFee) * gross + int256(100_00 * 4 * ghosts.clearingCalls),
                "GL-24 fees booked exceed performanceFee x interest"
            );
        }
        return true;
    }

    /// GL-36 (F18) every clearing call books, per accrual (base interest per tranche, fixed-rate difference per lock),
    /// exactly gross x the fee snapshotted for (tranche, cleared epoch), that snapshot is the fee SystemVariables
    /// resolves for the cleared epoch, and the call's booked fees equal the sum of gross x snapshot fee within
    /// rounding  [HOLD]
    function property_GL36_feesBookedMatchSnapshot() public returns (bool) {
        eq(ghosts.feeSnapshotMismatches, 0, "GL-36 fees booked != gross x snapshot fee");
        return true;
    }

    /// GL-32 tranche share price never decreases during clearing  [HOLD]
    function property_GL32_sharePriceMonotoneInClearing() public returns (bool) {
        eq(ghosts.priceDrops, 0, "GL-32 tranche share price fell during clearing");
        return true;
    }

    /// GL-33 a pending loss-token mint does not make clearing revert (step 4 mints pending tokens itself)  [EXPLORATORY]
    function property_GL33_clearingNotBlockedByPendingLossMint() public returns (bool) {
        eq(ghosts.clearingLossMintBlocked, 0, "GL-33 clearing reverted with LossMintingInProgress");
        return true;
    }

    /// GL-31 (I-10) FeeManager holds the unclaimed protocol fees  [HOLD]
    function property_GL31_feeManagerSolvent() public returns (bool) {
        gte(
            usdc.balanceOf(address(feeManager)),
            feeManager.totalProtocolFeeAmount(),
            "GL-31 FeeManager cash < protocol fees"
        );
        return true;
    }

    // ―――――――――――――――――――― KSU locking ―――――――――――――――――――――

    /// GL-25 Σ claimable fees <= USDC held by KSULocking  [BREAK: reward-debt rounding]
    /// GL-26 (E-6) paid + claimable <= fees received  [BREAK]
    function property_GL25_GL26_ksuFeeSolvency() public returns (bool) {
        uint256 owed;
        for (uint256 a; a < actors.length; ++a) {
            owed += ksuLocking.rewards(actors[a]);
        }
        lte(owed, usdc.balanceOf(address(ksuLocking)), "GL-25 claimable rKSU fees > KSULocking balance");
        lte(owed + usdc.ksuLockingToLenders(), usdc.toKsuLocking(), "GL-26 fees paid + claimable > fees received");
        return true;
    }

    /// GL-27 an ecosystem fee is not routed to a dust-sized rKSU set: at every emission (from any call), at least
    /// 1 rKSU of fee shares is active, measured by the token at the moment the fee reaches KSULocking, i.e. on the
    /// divisor the emission credits. (Before S-final it read the stake before the calling handler, which a clearing
    /// that enables fees before emitting makes stale.)  [HOLD]
    function property_GL27_noDustFeeCapture() public returns (bool) {
        eq(usdc.feeEmissionsBelowOneActiveRksu(), 0, "GL-27 ecosystem fee went to < 1 rKSU of active fee shares");
        return true;
    }

    /// GL-28 no just-in-time fee capture: a lender credited by an emission has held rKSU since at least the fee
    /// warm-up (`FEE_WARMUP_PERIOD`) before that emission, so rKSU acquired later shares none of it. Keyed on the
    /// emission time, which is the contract's rule: a late clearing can pay an older epoch's fee to a lock that
    /// matured before the clearing ran. (Before S-final it compared the lock time with the start of the cleared
    /// epoch, which flags those matured locks.)  [HOLD]
    function property_GL28_noJitFeeCapture() public returns (bool) {
        eq(ghosts.jitCaptureCount, 0, "GL-28 rKSU acquired within the warm-up before an emission shared it");
        return true;
    }

    /// GL-38 (REFIX-5): rKSU counted for an epoch's loyalty level is the balance held when the clearing window
    /// opened, so one stake cannot give two addresses a level in the same epoch.
    function property_GL38_oneStakeOneLoyaltyLevel() public returns (bool) {
        t(ghosts.loyaltyRKSUViolations == 0, "GL-38: loyalty level from rKSU not held when the window opened");
        return true;
    }

    /// GL-37 (REFIX-4) ecosystem fees go only to fee shares active at the emission: nothing reaches KSULocking
    /// unless at least 1 rKSU of fee shares is active then, and no lender without active fee shares is credited
    /// [HOLD]
    function property_GL37_feesOnlyToActiveShares() public returns (bool) {
        eq(ghosts.feeToInactiveShares, 0, "GL-37 fees reached warming/dust shares");
        return true;
    }

    /// GL-39 (D-2) automatic fixed-term locks judge the request-time minimum: a lock created by clearing is never worth
    /// less than every request-time minimum of its lender, and accepted shares worth at least the request-time minimum
    /// (also when the tranche minimum was raised, lowered or zeroed afterwards) get their lock  [HOLD]
    function property_GL39_autoLockJudgesRequestMinimum() public returns (bool) {
        eq(ghosts.ftLockBelowRequestMin, 0, "GL-39 automatic lock worth less than the request-time minimum");
        eq(ghosts.ftNoLockDespiteMin, 0, "GL-39 shares worth the request-time minimum stayed free, no lock");
        return true;
    }

    /// GL-40 (FeeManager) a zero ecosystem fee rate sends nothing to KSULocking  [HOLD]
    function property_GL40_zeroEcosystemRateSendsNothing() public returns (bool) {
        eq(ghosts.ecoFeeDespiteZeroRate, 0, "GL-40 ecosystem share reached KSULocking at an ecosystem rate of 0");
        return true;
    }

    /// GL-29 (I-8, redefined batch 2026-11) fee-share books  [HOLD]
    ///   eligibleRKSUForFees == Σ_enabled (active + warming) fee shares, <= Σ_enabled rKSU;
    ///   activeFeeShares == Σ_enabled active once activation has caught up to today;
    ///   Σ rewards <= USDC held
    /// GL-30 (I-9) userTotalDeposits == Σ lock amounts; KSU held >= Σ deposits  [HOLD]
    function property_GL29_GL30_ksuLockingBooks() public returns (bool) {
        uint256 shares;
        uint256 activeShares;
        uint256 enabledRKSU;
        uint256 owed;
        uint256 deposits;
        for (uint256 a; a < actors.length; ++a) {
            address x = actors[a];
            if (ksuLocking.isFeeRecipientEnabled(x)) {
                (uint256 active, uint256 warming) = ksuLocking.userFeeShares(x);
                shares += active + warming;
                activeShares += active;
                enabledRKSU += ksuLocking.balanceOf(x);
            }
            owed += ksuLocking.rewards(x);
            uint256 sum;
            for (uint256 l; l < 64; ++l) {
                try ksuLocking.userLock(x, l) returns (UserLock memory ul) {
                    sum += ul.amount;
                } catch {
                    break;
                }
            }
            eq(ksuLocking.userTotalDeposits(x), sum, "GL-30 userTotalDeposits != sum of lock amounts");
            deposits += sum;
        }
        eq(ksuLocking.eligibleRKSUForFees(), shares, "GL-29 eligibleRKSUForFees != enabled fee shares");
        lte(shares, enabledRKSU, "GL-29 enabled fee shares > enabled rKSU");
        if (ksuLocking.lastActivatedDay() == block.timestamp / 1 days) {
            eq(ksuLocking.activeFeeShares(), activeShares, "GL-29 activeFeeShares != enabled active shares");
        }
        lte(owed, usdc.balanceOf(address(ksuLocking)), "GL-29 held + claimable fees > USDC held");
        gte(ksu.balanceOf(address(ksuLocking)), deposits, "GL-30 KSU held < deposits");
        return true;
    }
}
