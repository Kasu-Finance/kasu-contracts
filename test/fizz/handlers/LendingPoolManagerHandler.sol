// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {vm, HevmLog} from "../utils/Hevm.sol";
import {Properties} from "../Properties.sol";
import {
    LendingPoolTrancheHarness,
    UserLendingPoolFixedTermDeposit,
    DepositNftDetails,
    WithdrawalNftDetails,
    UserRequestIds,
    ClearingStatus
} from "../Base.sol";
import {ClearingConfiguration} from "../../../src/core/interfaces/clearing/IClearingStepsData.sol";
import {ForceWithdrawalInput} from "../../../src/core/interfaces/lendingPool/IPendingPool.sol";
import {LossDetails} from "../../../src/core/interfaces/lendingPool/ILendingPoolTrancheLoss.sol";
import {BlocklistUSDC} from "../harness/BlocklistUSDC.sol";
import {ILendingPool} from "../../../src/core/interfaces/lendingPool/ILendingPool.sol";
import {FULL_PERCENT} from "../../../src/core/Constants.sol";

/// @notice Lender, pool-manager, funds-manager and clearing-manager entry points of LendingPoolManager.
///         Every call goes through LendingPoolManager exactly as in production.
abstract contract LendingPoolManagerHandler is Properties {
    bytes4 internal constant PANIC = 0x4e487b71;
    bytes4 internal constant ERR_BLOCKED = bytes4(keccak256("Blocked(address)"));
    bytes4 internal constant ERR_DRAW_GT_AVAILABLE =
        bytes4(keccak256("DrawAmountCantBeGreaterThanAvailableAmount(uint256,uint256)"));

    // ――――――――――――――――――――――――― helpers ――――――――――――――――――――――――――

    function _isKnownClearingRevert(bytes4 sel) internal pure returns (bool) {
        return sel == bytes4(keccak256("DrawAmountExceedsAvailable(uint256,uint256)"))
            || sel == bytes4(keccak256("PoolConfigurationIsIncorrect(string)"))
            || sel == bytes4(keccak256("ClearingAlreadyExecuted(uint256)"))
            || sel == bytes4(keccak256("InvalidClearingTargetEpochForLendingPool(address,uint256,uint256)"))
            || sel == bytes4(keccak256("TargetEpochClearingNotStarted(uint256)"))
            || sel == bytes4(keccak256("UserLoyaltyLevelsNotYetProcessed(uint256)"))
            || sel == bytes4(keccak256("LossMintingStillPending(address,uint256,uint256)"))
            || sel == bytes4(keccak256("InvalidConfiguration()"));
    }

    function _classifyClearingRevert(bytes memory err) internal {
        bytes4 sel = revertSelector(err);
        ghosts.lastClearingRevert = sel;
        if (sel == ERR_BLOCKED) {
            ghosts.clearingBlockedByRecipient++;
        } else if (sel == ERR_DRAW_GT_AVAILABLE) {
            ghosts.clearingDrawReverted++;
        } else if (sel == PANIC) {
            ghosts.clearingPanics++;
        } else if (sel == bytes4(keccak256("LossMintingInProgress(uint256)"))) {
            ghosts.clearingLossMintBlocked++;
        } else if (!_isKnownClearingRevert(sel)) {
            ghosts.clearingOtherReverts++;
        }
    }

    function _actorIndex(address a) internal view returns (uint256) {
        for (uint256 i; i < actors.length; ++i) {
            if (actors[i] == a) return i;
        }
        return type(uint256).max;
    }

    /// @dev Pick the n-th request NFT of `owner` of a given kind (deposit or withdrawal).
    function _actorRequest(address owner, bool deposit, uint256 seed) internal view returns (bool found, uint256 id) {
        uint256 n = pp.balanceOf(owner);
        if (n == 0) return (false, 0);
        for (uint256 k; k < n; ++k) {
            uint256 cand = pp.tokenOfOwnerByIndex(owner, (seed + k) % n);
            if (UserRequestIds.isDepositNft(cand) == deposit) return (true, cand);
        }
    }

    function _anyRequest(bool deposit, uint256 seed) internal view returns (bool found, uint256 id) {
        uint256 n = pp.totalSupply();
        if (n == 0) return (false, 0);
        for (uint256 k; k < n; ++k) {
            uint256 cand = pp.tokenByIndex((seed + k) % n);
            if (UserRequestIds.isDepositNft(cand) == deposit) return (true, cand);
        }
    }

    function _ftId(uint256 seed) internal view returns (bool found, uint256 id, uint256 index) {
        uint256[] memory ids = ftd.lendingPoolFixedTermDepositIds(address(pool));
        if (ids.length == 0) return (false, 0, 0);
        index = seed % ids.length;
        return (true, ids[index], index);
    }

    function _mintAndApprove(address who, uint256 amount) internal {
        usdc.mint(who, amount);
        vm.prank(who);
        usdc.approve(address(lpm), amount);
    }

    // ――――――――――――――――――――――――― Lender ――――――――――――――――――――――――――

    /// @notice Deposit request; `ftSeed` picks no lock, the premium config (mezzanine) or the discount config (senior).
    function lpm_requestDeposit(uint256 actorSeed, uint256 trancheSeed, uint256 amount, uint256 ftSeed) public {
        address a = toActor(actorSeed);
        address tr = toTranche(trancheSeed);
        uint256 cfg;
        uint256 mode = ftSeed % 3;
        if (mode == 1) {
            tr = tranches[1];
            cfg = ftConfigUp;
        } else if (mode == 2) {
            tr = tranches[2];
            cfg = ftConfigDown;
        }
        amount = clampBetween(amount, MIN_DEPOSIT, 300_000 * 1e6);
        _mintAndApprove(a, amount);
        (bool hadPending,) = _actorRequest(a, true, 0);
        vm.prank(a);
        lpm.requestDeposit(address(pool), tr, amount, "", cfg, "");
        _recordFtRequest(a, tr, cfg, hadPending);
    }

    /// @dev D-2 ghosts: remember the tranche minimum a fixed-term request was checked against.
    function _recordFtRequest(address a, address tr, uint256 cfg, bool hadPending) internal {
        (uint256 liveMin,) = pool.trancheConfigurationDepositLimits(tr);
        if (!hadPending) {
            ftReqMinLowPlus1[a] = 0;
            delete ftReq[a];
        } else {
            ftReq[a].sole = false;
        }
        if (cfg == 0) {
            ftReq[a].sole = false;
            return;
        }
        if (ftReqMinLowPlus1[a] == 0 || liveMin + 1 < ftReqMinLowPlus1[a]) ftReqMinLowPlus1[a] = liveMin + 1;
        if (!hadPending) {
            (bool found, uint256 id) = _actorRequest(a, true, 0);
            if (found) ftReq[a] = FtReq({sole: true, nftId: id, minAtRequest: liveMin, tranche: tr, cfg: cfg});
        }
    }

    /// @notice The pool manager changes a tranche's minimum deposit amount: to zero, raised (also above pending
    ///         requests), back to the original, or lowered. Pending fixed-term requests keep the request-time minimum.
    function lpm_updateMinimumDepositAmount(uint256 trancheSeed, uint256 mode, uint256 v) public {
        address tr = toTranche(trancheSeed);
        uint256 m = mode % 4;
        uint256 newMin;
        if (m == 1) newMin = clampBetween(v, MIN_DEPOSIT + 1, 400_000 * 1e6);
        else if (m == 2) newMin = MIN_DEPOSIT;
        else if (m == 3) newMin = clampBetween(v, 1, MIN_DEPOSIT);
        if (newMin > MAX_DEPOSIT) newMin = MAX_DEPOSIT;
        lpm.updateMinimumDepositAmount(address(pool), tr, newMin);
        for (uint256 i; i < actors.length; ++i) {
            if (ftReq[actors[i]].sole || ftReqMinLowPlus1[actors[i]] != 0) {
                (bool found,) = _actorRequest(actors[i], true, 0);
                if (found) {
                    ghosts.ftMinChanges++;
                    break;
                }
            }
        }
    }

    function lpm_cancelDepositRequest(uint256 actorSeed, uint256 seed) public {
        address a = toActor(actorSeed);
        (bool found, uint256 id) = _actorRequest(a, true, seed);
        if (!found) return;
        vm.prank(a);
        lpm.cancelDepositRequest(address(pool), id);
    }

    /// @notice Withdrawal request of `pct`% of the actor's free shares (100 = everything).
    function lpm_requestWithdrawal(uint256 actorSeed, uint256 trancheSeed, uint256 pct) public {
        address a = toActor(actorSeed);
        address tr = toTranche(trancheSeed);
        uint256 bal = LendingPoolTrancheHarness(tr).balanceOf(a);
        if (bal == 0) return;
        pct = clampBetween(pct, 1, 100);
        uint256 shares = pct == 100 ? bal : bal * pct / 100;
        if (shares == 0) shares = 1;
        vm.prank(a);
        try lpm.requestWithdrawal(address(pool), tr, shares) {}
        catch (bytes memory err) {
            if (pct == 100 && revertSelector(err) == PANIC) {
                ghosts.fullExitPanics++; // keep the record: do not revert
                return;
            }
            revert("requestWithdrawal reverted");
        }
    }

    function lpm_cancelWithdrawalRequest(uint256 actorSeed, uint256 seed) public {
        address a = toActor(actorSeed);
        (bool found, uint256 id) = _actorRequest(a, false, seed);
        if (!found) return;
        vm.prank(a);
        lpm.cancelWithdrawalRequest(address(pool), id);
    }

    /// @notice Manual fixed-term lock of `pct`% of free shares; pct = 0 locks zero shares.
    function lpm_lockDepositForFixedTerm(uint256 actorSeed, bool up, uint256 pct) public {
        address a = toActor(actorSeed);
        address tr = up ? tranches[1] : tranches[2];
        uint256 cfg = up ? ftConfigUp : ftConfigDown;
        uint256 bal = LendingPoolTrancheHarness(tr).balanceOf(a);
        pct = clampLte(pct, 100);
        uint256 shares = bal * pct / 100;
        bool wasStopped = ghosts.stopped;
        vm.prank(a);
        lpm.lockDepositForFixedTerm(address(pool), tr, shares, cfg);
        if (shares == 0) ghosts.zeroShareLocks++;
        if (wasStopped) ghosts.locksAfterStop++;
    }

    function lpm_requestFixedTermDepositWithdrawal(uint256 seed) public {
        (bool found, uint256 id,) = _ftId(seed);
        if (!found) return;
        address owner = ftd.lendingPoolFixedTermDeposit(address(pool), id).user;
        vm.prank(owner);
        lpm.requestFixedTermDepositWithdrawal(address(pool), id);
    }

    function lpm_cancelFixedTermDepositWithdrawalRequest(uint256 seed) public {
        (bool found, uint256 id,) = _ftId(seed);
        if (!found) return;
        address owner = ftd.lendingPoolFixedTermDeposit(address(pool), id).user;
        vm.prank(owner);
        lpm.cancelFixedTermDepositWithdrawalRequest(address(pool), id);
    }

    /// @notice Lender exit of a lock in a stopped pool (F1): the owner receives exactly the locked shares.
    function lpm_exitStoppedPoolFixedTermDeposit(uint256 seed, uint256 indexHint) public {
        (bool found, uint256 id,) = _ftId(seed);
        if (!found) return;
        UserLendingPoolFixedTermDeposit memory d = ftd.lendingPoolFixedTermDeposit(address(pool), id);
        address tr = ftd.configIdTranche(address(pool), d.fixedTermDepositConfigId);
        uint256 balanceBefore = LendingPoolTrancheHarness(tr).balanceOf(d.user);
        vm.prank(d.user);
        lpm.exitStoppedPoolFixedTermDeposit(address(pool), id, indexHint % 4);
        eq(LendingPoolTrancheHarness(tr).balanceOf(d.user), balanceBefore + d.trancheShares, "F1 exit != lock shares");
    }

    /// @notice Claim payouts held after a failed transfer (F2). The lender can only claim to its own address.
    function lpm_claimAssets(uint256 actorSeed) public {
        address a = toActor(actorSeed);
        uint256 held = pool.claimableAssets(a) + pp.claimableAssets(a);
        uint256 actorBefore = usdc.balanceOf(a);
        uint256 sinkBefore = usdc.balanceOf(CLAIM_SINK);
        vm.prank(a);
        lpm.claimAssets(address(pool));
        eq(usdc.balanceOf(a), actorBefore + held, "S-claim lender claim not paid to the lender");
        eq(usdc.balanceOf(CLAIM_SINK), sinkBefore, "S-claim lender claim paid another address");
    }

    /// @notice Kasu admin (this contract) pays an actor's held payouts to an outside address (S-claim).
    function lpm_redirectHeldAssets(uint256 actorSeed) public {
        address a = toActor(actorSeed);
        uint256 lpBefore = pool.claimableAssets(a);
        uint256 ppBefore = pp.claimableAssets(a);
        uint256 sinkBefore = usdc.balanceOf(CLAIM_SINK);
        lpm.redirectHeldAssets(address(pool), a, CLAIM_SINK);
        ghostLpClaimedAway[a] += lpBefore;
        ghostPpClaimedAway[a] += ppBefore;
        eq(usdc.balanceOf(CLAIM_SINK), sinkBefore + lpBefore + ppBefore, "S-claim redirect amount");
        eq(pool.claimableAssets(a) + pp.claimableAssets(a), 0, "S-claim redirect left a held balance");
    }

    /// @notice The Kasu admin redirect never pays to a protocol contract: the pool, the pending pool, a tranche, the
    /// manager, the fixed term deposit contract or the clearing coordinator (S-claim).
    function lpm_redirectHeldAssetsToProtocol(uint256 actorSeed, uint256 targetSeed) public {
        address a = toActor(actorSeed);
        address target = _protocolRecipient(targetSeed);
        uint256 heldBefore = pool.claimableAssets(a) + pp.claimableAssets(a);
        uint256 targetBefore = usdc.balanceOf(target);
        try lpm.redirectHeldAssets(address(pool), a, target) {
            t(false, "S-claim redirect paid a protocol contract");
        } catch {}
        eq(pool.claimableAssets(a) + pp.claimableAssets(a), heldBefore, "S-claim held balance moved");
        eq(usdc.balanceOf(target), targetBefore, "S-claim protocol contract received held assets");
    }

    function _protocolRecipient(uint256 seed) internal view returns (address) {
        uint256 pick = seed % (5 + tranches.length);
        if (pick == 0) return address(pool);
        if (pick == 1) return address(pp);
        if (pick == 2) return address(lpm);
        if (pick == 3) return address(ftd);
        if (pick == 4) return address(cc);
        return tranches[pick - 5];
    }

    /// @notice A lender cannot move held payouts with the Kasu admin redirect (S-claim).
    function lpm_redirectHeldAssetsAsLender(uint256 actorSeed, uint256 victimSeed) public {
        address a = toActor(actorSeed);
        address victim = toActor(victimSeed);
        uint256 heldBefore = pool.claimableAssets(victim) + pp.claimableAssets(victim);
        vm.prank(a);
        try lpm.redirectHeldAssets(address(pool), victim, a) {
            t(false, "S-claim lender redirected held assets");
        } catch {}
        eq(pool.claimableAssets(victim) + pp.claimableAssets(victim), heldBefore, "S-claim held balance moved");
    }

    function lpm_claimRepaidLoss(uint256 actorSeed, uint256 trancheSeed, uint256 lossSeed) public {
        address a = toActor(actorSeed);
        address tr = toTranche(trancheSeed);
        uint256[] storage ids = trackedLosses[tr];
        if (ids.length == 0) return;
        uint256 id = ids[lossSeed % ids.length];
        vm.prank(a);
        lpm.claimRepaidLoss(address(pool), tr, id);
    }

    // ――――――――――――――――――――――――― Funds manager ――――――――――――――――――――――――――

    function lpm_repayOwedFunds(uint256 amount) public {
        uint256 owed = pool.userOwedAmount() + pool.feesOwedAmount();
        if (owed == 0) return;
        amount = clampBetween(amount, 1, owed);
        _mintAndApprove(admin, amount);
        lpm.repayOwedFunds(address(pool), amount, admin);
    }

    /// @notice Report a loss and check the waterfall: FLC first, then tranche 0 (junior) upward.
    function lpm_reportLoss(uint256 amount, bool doMint) public {
        uint256 maxLoss = pool.calculateMaximumLossAmount();
        if (maxLoss == 0) return;
        amount = clampBetween(amount, 1, maxLoss);

        uint256 flcBefore = pool.firstLossCapital();
        uint256[3] memory balBefore;
        uint256[3] memory maxBefore;
        uint256[3][4] memory shares;
        for (uint256 i; i < N_TRANCHES; ++i) {
            balBefore[i] = pool.balanceOf(tranches[i]);
            maxBefore[i] = LendingPoolTrancheHarness(tranches[i]).calculateMaximumLossAmount();
            for (uint256 k; k < actors.length; ++k) {
                shares[k][i] = LendingPoolTrancheHarness(tranches[i]).userActiveShares(actors[k]);
            }
        }

        uint256 lossId = lpm.reportLoss(address(pool), amount, doMint);

        // waterfall
        uint256 flcHit = flcBefore - pool.firstLossCapital();
        for (uint256 i; i < N_TRANCHES; ++i) {
            uint256 hit = balBefore[i] - pool.balanceOf(tranches[i]);
            if (hit == 0) continue;
            if (flcHit != flcBefore) ghosts.waterfallViolations++;
            for (uint256 j; j < i; ++j) {
                uint256 hitJ = balBefore[j] - pool.balanceOf(tranches[j]);
                if (hitJ < maxBefore[j]) ghosts.waterfallViolations++;
            }
        }

        // loss-token snapshot: active shares at registration
        for (uint256 i; i < N_TRANCHES; ++i) {
            LossDetails memory d = LendingPoolTrancheHarness(tranches[i]).lossDetails(lossId);
            if (d.lossAmount == 0) continue;
            trackedLosses[tranches[i]].push(lossId);
            for (uint256 k; k < actors.length; ++k) {
                lossSnap[tranches[i]][lossId][actors[k]] = shares[k][i];
            }
        }
    }

    function lpm_repayLoss(uint256 trancheSeed, uint256 lossSeed, uint256 amount) public {
        address tr = toTranche(trancheSeed);
        uint256[] storage ids = trackedLosses[tr];
        if (ids.length == 0) return;
        uint256 id = ids[lossSeed % ids.length];
        LossDetails memory d = LendingPoolTrancheHarness(tr).lossDetails(id);
        if (d.recoveredAmount >= d.lossAmount) return;
        amount = clampBetween(amount, 1, d.lossAmount - d.recoveredAmount);
        _mintAndApprove(admin, amount);
        lpm.repayLoss(address(pool), tr, id, amount);
    }

    function lpm_depositFirstLossCapital(uint256 amount) public {
        amount = clampBetween(amount, 1, 200_000 * 1e6);
        _mintAndApprove(admin, amount);
        lpm.depositFirstLossCapital(address(pool), amount);
    }

    function lpm_withdrawFirstLossCapital(uint256 amount) public {
        uint256 flc = pool.firstLossCapital();
        if (flc == 0) return;
        amount = clampBetween(amount, 1, flc);
        lpm.withdrawFirstLossCapital(address(pool), amount, admin);
    }

    // ――――――――――――――――――――――――― Pool manager ――――――――――――――――――――――――――

    /// @notice mode 0: zero shares; mode 1: the whole free balance; mode 2: part of it.
    function lpm_forceImmediateWithdrawal(uint256 actorSeed, uint256 trancheSeed, uint256 mode, uint256 pct) public {
        address a = toActor(actorSeed);
        address tr = toTranche(trancheSeed);
        uint256 bal = LendingPoolTrancheHarness(tr).balanceOf(a);
        mode = mode % 3;
        uint256 shares;
        if (mode == 1) {
            shares = bal;
        } else if (mode == 2) {
            shares = bal * clampBetween(pct, 1, 99) / 100;
        }
        if (mode != 0 && shares == 0) return;
        try lpm.forceImmediateWithdrawal(address(pool), tr, a, shares) {
            ghostRedemptions[a]++;
        } catch (bytes memory err) {
            // REFIX-1: a forced payout above the free funds reverts before any share is burned (expected)
            if (revertSelector(err) == ILendingPool.WithdrawalExceedsAvailableFunds.selector) return;
            if (mode == 1 && revertSelector(err) == PANIC) {
                ghosts.fullExitPanics++; // keep the record: do not revert
                return;
            }
            revert("forceImmediateWithdrawal reverted");
        }
    }

    function lpm_batchForceWithdrawals(uint256 actorSeed, uint256 trancheSeed, uint256 pct) public {
        address a = toActor(actorSeed);
        address tr = toTranche(trancheSeed);
        uint256 bal = LendingPoolTrancheHarness(tr).balanceOf(a);
        if (bal == 0) return;
        ForceWithdrawalInput[] memory input = new ForceWithdrawalInput[](1);
        input[0] = ForceWithdrawalInput(tr, a, bal * clampBetween(pct, 1, 100) / 100);
        if (input[0].sharesToWithdraw == 0) return;
        lpm.batchForceWithdrawals(address(pool), input);
    }

    function lpm_forceCancelDepositRequest(uint256 seed) public {
        (bool found, uint256 id) = _anyRequest(true, seed);
        if (!found) return;
        lpm.forceCancelDepositRequest(address(pool), id);
    }

    function lpm_forceCancelWithdrawalRequest(uint256 seed) public {
        (bool found, uint256 id) = _anyRequest(false, seed);
        if (!found) return;
        lpm.forceCancelWithdrawalRequest(address(pool), id);
    }

    function lpm_forceAcceptWithdrawalRequest(uint256 seed, uint256 pct) public {
        (bool found, uint256 id) = _anyRequest(false, seed);
        if (!found) return;
        uint256 shares = pp.trancheWithdrawalNftDetails(id).sharesAmount * clampBetween(pct, 1, 100) / 100;
        if (shares == 0) return;
        address owner = pp.ownerOf(id);
        try lpm.forceAcceptWithdrawalRequest(address(pool), id, shares) {
            ghostRedemptions[owner]++;
        } catch (bytes memory err) {
            // REFIX-1: a forced payout above the free funds reverts before any share is burned (expected)
            if (revertSelector(err) == ILendingPool.WithdrawalExceedsAvailableFunds.selector) return;
            if (revertSelector(err) == PANIC) {
                ghosts.fullExitPanics++; // keep the record: do not revert
                return;
            }
            revert("forceAcceptWithdrawalRequest reverted");
        }
    }

    function lpm_endFixedTermDeposit(uint256 seed, uint256 indexHint) public {
        (bool found, uint256 id,) = _ftId(seed);
        if (!found) return;
        lpm.endFixedTermDeposit(address(pool), id, indexHint % 4);
    }

    /// @notice Repay everything owed, then stop the pool.
    function lpm_stopLendingPool() public {
        if (ghosts.stopped || clearingPending()) return;
        uint256 owed = pool.userOwedAmount() + pool.feesOwedAmount();
        if (owed > 0) {
            _mintAndApprove(admin, owed);
            lpm.repayOwedFunds(address(pool), owed, admin);
        }
        lpm.stopLendingPool(address(pool));
        ghosts.stopped = true;
        ghosts.lockCountAtStop = ftd.lendingPoolFixedTermDepositIds(address(pool)).length;
    }

    function lpm_updateDesiredDrawAmount(uint256 amount) public {
        lpm.updateDesiredDrawAmount(address(pool), clampLte(amount, 1_000_000 * 1e6));
    }

    function lpm_updateTrancheInterestRate(uint256 trancheSeed, uint256 rate) public {
        lpm.updateTrancheInterestRate(address(pool), toTranche(trancheSeed), clampLte(rate, 5e16));
    }

    // ――――――――――――――――――――――――― Clearing ――――――――――――――――――――――――――

    /// @notice One doClearing call with the given batch sizes, measured.
    function lpm_doClearing(uint256 ftBatch, uint256 prioBatch, uint256 acceptBatch, uint256 drawPct, bool overrideCfg)
        public
    {
        _doClearingMeasured(
            clampBetween(ftBatch, 1, 8), clampBetween(prioBatch, 1, 8), clampLte(acceptBatch, 8), drawPct, overrideCfg
        );
    }

    /// @notice Move into the clearing window if needed, compute loyalty levels and drive one epoch's
    ///         clearing to the end in small batches.
    function lpm_clearingFull(uint256 seed, uint256 drawPct, bool overrideCfg) public {
        if (!clearingPending()) {
            warpTo(sv.nextEpochStartTimestamp() - CLEARING_PERIOD + 600 + (seed % 3600));
        }
        for (uint256 r; r < 24; ++r) {
            if (!clearingPending()) break;
            uint256 s = uint256(keccak256(abi.encode(seed, r)));
            bool ok = _doClearingMeasured(1 + (s % 8), 1 + ((s >> 8) % 8), (s >> 16) % 9, drawPct, overrideCfg);
            if (!ok) {
                // the operator answers a too-large default draw with an override (as in production)
                if (
                    !overrideCfg
                        && ghosts.lastClearingRevert == bytes4(keccak256("DrawAmountExceedsAvailable(uint256,uint256)"))
                ) {
                    overrideCfg = true;
                    continue;
                }
                // the operator finishes a pending loss mint (permissionless) and retries
                if (ghosts.lastClearingRevert == bytes4(keccak256("LossMintingInProgress(uint256)"))) {
                    for (uint256 i; i < N_TRANCHES; ++i) {
                        LendingPoolTrancheHarness tr = LendingPoolTrancheHarness(tranches[i]);
                        if (tr.isPendingLossMint()) tr.batchMintLossTokens(tr.pendingLossMintId(), type(uint256).max);
                    }
                    continue;
                }
                break;
            }
        }
    }

    /// @dev GL-36: every accrual event of the call charges the snapshot of (tranche, target), which is the fee
    ///      SystemVariables resolves for `target`, and exactly gross x fee; the call's booked fees equal the sum of the
    ///      event fees and, within one unit per accrual, the sum of gross x snapshot fee.
    function _checkFeeAccruals(uint256 target, int256 feesDelta) internal {
        HevmLog[] memory logs = vm.getRecordedLogs();
        int256 sumFees;
        int256 sumExact;
        uint256 n;
        for (uint256 k; k < logs.length; ++k) {
            (bool isAccrual, int256 fee, int256 exact) = _checkFeeAccrual(logs[k], target);
            if (!isAccrual) continue;
            sumFees += fee;
            sumExact += exact;
            ++n;
        }
        ghosts.feeChecksRun++;
        int256 diff = feesDelta * int256(FULL_PERCENT) - sumExact;
        if (diff < 0) diff = -diff;
        if (sumFees != feesDelta || uint256(diff) > n * FULL_PERCENT) ghosts.feeSnapshotMismatches++;
    }

    /// @dev One log: if it is an accrual event of the pool, checks it and returns its fee and gross x fee rate.
    function _checkFeeAccrual(HevmLog memory log, uint256 target)
        internal
        returns (bool isAccrual, int256 fee, int256 exact)
    {
        if (log.emitter != address(pool) || log.topics.length == 0) return (false, 0, 0);
        int256 gross;
        uint256 feeRate;
        if (log.topics[0] == ILendingPool.TrancheInterestAccrued.selector) {
            (uint256 g, uint256 r, uint256 f) = abi.decode(log.data, (uint256, uint256, uint256));
            (gross, feeRate, fee) = (int256(g), r, int256(f));
        } else if (log.topics[0] == ILendingPool.TrancheFixedInterestDiffAccrued.selector) {
            (gross, feeRate, fee) = abi.decode(log.data, (int256, uint256, int256));
        } else {
            return (false, 0, 0);
        }
        isAccrual = true;
        exact = gross * int256(feeRate);

        address tranche = address(uint160(uint256(log.topics[1])));
        (uint256 snap, bool isSet) = pool.performanceFeeSnapshot(tranche, target);
        int256 expected = int256(uint256(gross < 0 ? -gross : gross) * feeRate / FULL_PERCENT);
        if (
            uint256(log.topics[2]) != target || !isSet || snap != feeRate
                || feeRate != sv.performanceFeeForEpoch(address(pool), tranche, target)
                || fee != (gross < 0 ? -expected : expected)
        ) {
            ghosts.feeSnapshotMismatches++;
        }
    }

    function _doClearingMeasured(uint256 ftBatch, uint256 prioBatch, uint256 acceptBatch, uint256 drawPct, bool ovr)
        internal
        returns (bool ok)
    {
        uint256 target = cc.nextLendingPoolClearingEpoch(address(pool));
        ClearingStatus st0 = cc.lendingPoolClearingStatus(address(pool), target);

        // loyalty levels are a precondition of step 2 inside the clearing window
        if (target == sv.currentEpochNumber() && sv.isClearingTime() && !um.areUserEpochLoyaltyLevelProcessed(target)) {
            um.batchCalculateUserLoyaltyLevels(50);
        }

        ClearingConfiguration memory cfg;
        if (ghosts.stopped) ovr = false; // a stopped pool only accepts its zeroed default configuration
        if (ovr) {
            uint256 maxDraw = cc.lendingPoolMaxDrawAmount(address(pool));
            cfg.drawAmount = maxDraw * clampLte(drawPct, 100) / 100;
            cfg.trancheDesiredRatios = new uint256[](3);
            cfg.trancheDesiredRatios[0] = 10_00;
            cfg.trancheDesiredRatios[1] = 20_00;
            cfg.trancheDesiredRatios[2] = 70_00;
            cfg.maxExcessPercentage = 100_00;
            cfg.minExcessPercentage = 0;
        }

        snapshotBefore(target);
        mLpPaidBefore = lpPaidOrHeldTotal();
        // accepted deposits of this call = pending decrease - refunds paid or held
        mPendingBefore = pp.totalPendingDepositAmount();
        mPpPaidBefore = ppPaidOrHeldTotal();

        _ftBeforeClearing();
        if (ghosts.logsEnabled) vm.recordLogs();
        try lpm.doClearing(address(pool), target, ftBatch, prioBatch, acceptBatch, cfg, ovr) {
            ok = true;
        } catch (bytes memory err) {
            if (ghosts.logsEnabled) vm.getRecordedLogs();
            _classifyClearingRevert(err);
            return false;
        }

        snapshotAfter(target);
        _ftAfterClearing();
        ghosts.clearingCalls++;
        ClearingStatus st1 = cc.lendingPoolClearingStatus(address(pool), target);

        // ― fees and interest booked by this call ―
        {
            int256 feesDelta = int256(stateAfter.feesOwed + stateAfter.lpToFeeManager)
                - int256(stateBefore.feesOwed + stateBefore.lpToFeeManager);
            int256 userDelta = int256(stateAfter.userOwed) - int256(stateBefore.userOwed)
                - int256(stateAfter.borrowerBalance - stateBefore.borrowerBalance)
                - int256(stateAfter.lpToFeeManager - stateBefore.lpToFeeManager);
            ghosts.cumFeesBookedSigned += feesDelta;
            ghosts.cumUserInterest += userDelta;
            if (ghosts.logsEnabled) _checkFeeAccruals(target, feesDelta);
        }

        // ― per-lender interest credited ―
        for (uint256 i; i < actors.length; ++i) {
            int256 credited = int256(stateAfter.actorValue[i]) - int256(stateBefore.actorValue[i])
                + int256(stateAfter.actorPaid[i] - stateBefore.actorPaid[i])
                - (int256(stateAfter.actorAccepted[i]) - int256(stateBefore.actorAccepted[i]));
            ghostInterest[actors[i]] += credited;
        }

        // ― step-4 withdrawal budget (budget is fixed by step 3) ―
        if (uint8(st0) <= uint8(ClearingStatus.STEP4_PENDING) && uint8(st1) >= uint8(ClearingStatus.STEP4_PENDING)) {
            if (ghosts.step4Epoch != target || !ghosts.step4Measuring) {
                ghosts.step4Epoch = target;
                ghosts.step4Measuring = true;
                ghosts.step4PaidBefore = 0;
                ghosts.step4DepositsAccepted = 0;
            }
            ghosts.step4PaidBefore += lpPaidOrHeldTotal() - mLpPaidBefore;
            ghosts.step4DepositsAccepted += (mPendingBefore - pp.totalPendingDepositAmount())
                - (ppPaidOrHeldTotal() - mPpPaidBefore);
            uint256 budget = pp.acceptedWithdrawalBudget(target);
            ghosts.step4Budget = budget;
            if (ghosts.step4PaidBefore > budget && ghosts.step4PaidBefore - budget > ghosts.maxStep4Overpay) {
                ghosts.maxStep4Overpay = ghosts.step4PaidBefore - budget;
            }
            if (uint8(st1) > uint8(ClearingStatus.STEP4_PENDING)) {
                ghosts.step4Measuring = false;
                if (ghosts.step4DepositsAccepted != pp.acceptedDepositBudget(target)) ghosts.step4DepositMismatches++;
            }
        }

        // ― fixed rate applied for a lock's own epoch (manual locks only) ―
        for (uint256 k; k < stateBefore.nSameEpochLocks; ++k) {
            UserLendingPoolFixedTermDeposit memory d =
                ftd.lendingPoolFixedTermDeposit(address(pool), stateBefore.sameEpochLockIds[k]);
            if (d.user != address(0) && d.trancheShares != stateBefore.sameEpochLockShares[k]) {
                ghosts.premiumInLockEpochCount++;
            }
        }

        // ― tranche share price never falls in clearing (losses are reported outside clearing) ―
        for (uint256 i; i < N_TRANCHES; ++i) {
            if (
                stateBefore.trPrice[i] > 0 && stateAfter.trPrice[i] > 0
                    && stateAfter.trPrice[i] < stateBefore.trPrice[i]
            ) {
                ghosts.priceDrops++;
            }
        }

        // ― stopped pool ―
        if (ghosts.stopped) {
            uint256 owed = pool.userOwedAmount() + pool.feesOwedAmount();
            if (owed > ghosts.owedAfterStop) ghosts.owedAfterStop = owed;
        }

        // ― ecosystem fees reaching KSULocking at this call ―
        uint256 feeIn = stateAfter.toKsuLocking - stateBefore.toKsuLocking;
        // GL-37 (REFIX-4): an emission reaches KSULocking only with >= 1 rKSU of fee shares active at it, and only
        // lenders with active fee shares are credited
        if (feeIn > 0 && ksuLocking.activeFeeShares() < 1e18) ghosts.feeToInactiveShares++;
        // GL-40: with an ecosystem rate of 0 nothing is sent to KSULocking, whatever its emitter state
        if (feeIn > 0) {
            (uint256 ecoRate,) = sv.feeRates();
            if (ecoRate == 0) ghosts.ecoFeeDespiteZeroRate++;
        }
        for (uint256 i; i < actors.length; ++i) {
            if (ksuLocking.rewards(actors[i]) > stateBefore.actorRewards[i]) {
                (uint256 activeShares,) = ksuLocking.userFeeShares(actors[i]);
                if (activeShares == 0 || feeIn == 0) ghosts.feeToInactiveShares++;
            }
        }
        // GL-27 is measured by the token tap at each emission (BlocklistUSDC.feeEmissionsBelowOneActiveRksu): the state
        // before this call is stale, since the call itself can enable or activate fee shares before it emits.
        // GL-28: every emission happens at this call's timestamp. A lender credited by it must have held rKSU since at
        // least FEE_WARMUP_PERIOD before it: rKSU acquired later (a just-in-time lock) shares none of it, whichever
        // epoch's interest the fee came from (a late clearing emits an older epoch's fee at today's time).
        if (feeIn > 0) {
            for (uint256 i; i < actors.length; ++i) {
                if (
                    ksuLocking.balanceOf(actors[i]) > 0 && ksuLocking.rewards(actors[i]) > stateBefore.actorRewards[i]
                        && rKsuSince[actors[i]] + ksuLocking.FEE_WARMUP_PERIOD() > block.timestamp
                ) {
                    ghosts.jitCaptureCount++;
                }
            }
        }

        // ― normal (in-window) clearing finished ―
        if (st1 == ClearingStatus.ENDED && uint8(st0) <= uint8(ClearingStatus.STEP4_PENDING)) {
            bool ranSteps = uint8(st0) >= uint8(ClearingStatus.STEP3_PENDING) || target == sv.currentEpochNumber();
            if (ranSteps) {
                ghosts.anyNormalEnded = true;
                ghosts.lastNormalEndedEpoch = target;
            }
        }
    }

    // ――――――――――――――――― D-2: automatic fixed-term lock vs the request-time minimum ―――――――――――――――――

    uint256[] internal ftIdsBefore;
    uint256[4] internal ftPreAmount; // assets of the sole pending fixed-term request, 0 = not applicable
    uint256[4] internal ftPreNft;
    uint256[4] internal ftPreShares; // free shares of the request's tranche before the call

    function _ftBeforeClearing() internal {
        ftIdsBefore = ftd.lendingPoolFixedTermDepositIds(address(pool));
        for (uint256 i; i < actors.length; ++i) {
            ftPreAmount[i] = 0;
            FtReq memory r = ftReq[actors[i]];
            if (!r.sole) continue;
            (bool found, uint256 id) = _actorRequest(actors[i], true, 0);
            if (found && id == r.nftId) {
                ftPreAmount[i] = pp.trancheDepositNftDetails(id).assetAmount;
                ftPreNft[i] = id;
                ftPreShares[i] = LendingPoolTrancheHarness(r.tranche).balanceOf(actors[i]);
            }
        }
    }

    function _isOldLock(uint256 id) private view returns (bool) {
        for (uint256 k; k < ftIdsBefore.length; ++k) {
            if (ftIdsBefore[k] == id) return true;
        }
        return false;
    }

    /// @dev GL-39 (a) no automatic lock is worth less than every request-time minimum of its lender (the live minimum
    ///      is not read: the shares' value only grows within a clearing, so the value after the call bounds the value at
    ///      the lock). (b) shares minted by this call for a sole fixed-term request, worth at least its request-time minimum,
    ///      do not stay free: they got their lock (a pro-rata or tranche-split acceptance below the minimum is skipped).
    function _ftAfterClearing() internal {
        uint256[] memory ids = ftd.lendingPoolFixedTermDepositIds(address(pool));
        for (uint256 k; k < ids.length; ++k) {
            if (_isOldLock(ids[k])) continue;
            UserLendingPoolFixedTermDeposit memory d = ftd.lendingPoolFixedTermDeposit(address(pool), ids[k]);
            uint256 lowPlus1 = ftReqMinLowPlus1[d.user];
            if (lowPlus1 <= 1) continue; // unknown, or a request without a floor
            address tr = ftd.configIdTranche(address(pool), d.fixedTermDepositConfigId);
            if (LendingPoolTrancheHarness(tr).previewMint(d.trancheShares) < lowPlus1 - 1) {
                ghosts.ftLockBelowRequestMin++;
            }
            (uint256 liveMin,) = pool.trancheConfigurationDepositLimits(tr);
            if (liveMin + 1 != lowPlus1) ghosts.ftMinChangedLocks++;
        }
        if (ghosts.stopped) return;
        for (uint256 i; i < actors.length; ++i) {
            uint256 amt = ftPreAmount[i];
            if (amt == 0) continue;
            address a = actors[i];
            FtReq memory r = ftReq[a];
            (bool still,) = _actorRequest(a, true, 0);
            if (still) continue;
            // the shares this call minted for the request that stayed free (a created lock moves them away): the
            // acceptance can be partial (the rest is refunded as claimable) and then worth less than the minimum
            uint256 freeNow = LendingPoolTrancheHarness(r.tranche).balanceOf(a);
            if (freeNow <= ftPreShares[i]) continue;
            if (LendingPoolTrancheHarness(r.tranche).previewMint(freeNow - ftPreShares[i]) < r.minAtRequest) continue;
            bool locked;
            for (uint256 k; k < ids.length && !locked; ++k) {
                if (_isOldLock(ids[k])) continue;
                UserLendingPoolFixedTermDeposit memory d = ftd.lendingPoolFixedTermDeposit(address(pool), ids[k]);
                if (d.user == a && d.fixedTermDepositConfigId == r.cfg) locked = true;
            }
            if (!locked) ghosts.ftNoLockDespiteMin++;
        }
    }

    // ――――――――――――――――――――――――― Environment ――――――――――――――――――――――――――

    function env_warpToClearingWindow(uint256 offset) public {
        warpTo(sv.nextEpochStartTimestamp() - CLEARING_PERIOD + (offset % (CLEARING_PERIOD - 60)));
    }

    function env_warpToNextEpoch(uint256 offset) public {
        warpTo(sv.nextEpochStartTimestamp() + (offset % (EPOCH - CLEARING_PERIOD)));
    }

    function env_warp(uint256 secs) public {
        warpTo(block.timestamp + clampBetween(secs, 1, 3 days));
    }

    function env_setBlocked(uint256 actorSeed, bool blocked) public {
        usdc.setBlocked(toActor(actorSeed), blocked);
    }
}
