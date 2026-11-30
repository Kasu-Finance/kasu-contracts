// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../_utils/LendingPoolTestUtils.sol";
import "../../../src/core/lendingPool/recovery/FixedTermDepositShareReturn.sol";
import "../../../src/shared/access/ProxyAdminOnly.sol";

/**
 * @notice Batch 2026-11, stage ROLLOUT, part A: the one-off return of fixed term shares that no live lock accounts
 * for. The orphan is reproduced as it happened on Base: a lock whose stored shares were set to zero without moving
 * them, then ended (paying out 0), so the FixedTermDeposit keeps shares the lender still owns beneficially
 * (`userActiveShares`).
 */
contract FixedTermDepositShareReturnTest is LendingPoolTestUtils {
    uint256 internal constant BASE_RATE = INTEREST_RATE_FULL_PERCENT / 1000;
    uint256 internal constant FIXED_RATE = BASE_RATE * 2;
    uint256 internal constant DEPOSIT = 100_000 * 1e6;

    /// @dev FixedTermDeposit storage slot of `_lendingPoolFixedTermDepositIdToLock` (pinned by forge inspect, and by
    /// `test_storageSlot_lockMapping`).
    uint256 internal constant LOCKS_SLOT = 6;

    address internal pool;
    address internal tranche;
    address internal ftdAdmin;
    address internal finalImpl;
    uint256 internal configId;
    uint256 internal orphaned;
    uint256 internal bobLockId;

    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();
        __lendingPool_setUp();

        skip(1 weeks);
        (pool, tranche) = _createPool();
        ftdAdmin = address(uint160(uint256(vm.load(address(fixedTermDeposit), ERC1967Utils.ADMIN_SLOT))));
        finalImpl = _implementation();

        vm.prank(poolManagerAccount);
        configId = lendingPoolManager.addLendingPoolTrancheFixedTermDeposit(pool, tranche, 4, FIXED_RATE, false);

        // alice and bob deposit and lock; carol stays flexible
        _requestDeposit(alice, pool, tranche, DEPOSIT);
        _requestDeposit(bob, pool, tranche, DEPOSIT);
        _requestDeposit(carol, pool, tranche, DEPOSIT);
        _clear();
        _toNextEpoch();

        uint256 aliceLockId = _lockAll(alice);
        bobLockId = _lockAll(bob);

        // the historical bug: alice's lock shares set to 0 without moving them, then the lock ends paying out 0
        orphaned = _lockShares(aliceLockId);
        _setLockShares(aliceLockId, 0);
        vm.prank(poolManagerAccount);
        lendingPoolManager.endFixedTermDeposit(pool, aliceLockId, 0);

        assertEq(IERC20(tranche).balanceOf(alice), 0);
        assertEq(_excess(), orphaned);
        assertGt(orphaned, 0);
    }

    // ――――――――――――――――――――――――――――――――― helpers ―――――――――――――――――――――――――――――――――

    function _createPool() internal returns (address, address) {
        CreateTrancheConfig[] memory tranches = new CreateTrancheConfig[](1);
        tranches[0] = CreateTrancheConfig(100_00, BASE_RATE, 1e6, type(uint256).max);
        LendingPoolDeployment memory lpd = _createLendingPoolFromConfig(
            CreatePoolConfig({
                poolName: "SR",
                poolSymbol: "SR",
                targetExcessLiquidityPercentage: 0,
                minExcessLiquidityPercentage: 0,
                tranches: tranches,
                poolAdmin: lendingPoolAdminAccount,
                drawRecipient: poolFundsManagerAccount,
                desiredDrawAmount: 0
            })
        );
        return (lpd.lendingPool, lpd.tranches[0]);
    }

    function _toNextEpoch() internal {
        vm.warp(systemVariables.nextEpochStartTimestamp() + 1 hours);
    }

    function _toClearingWindow() internal {
        uint256 windowStart = systemVariables.nextEpochStartTimestamp() - 12 hours;
        if (block.timestamp < windowStart) vm.warp(windowStart);
    }

    function _clear() internal {
        _clearWithDraw(true);
    }

    /// @dev Excess liquidity is a share of the owed amount, so deposits are accepted only against a draw.
    function _clearWithDraw(bool drawAll) internal {
        _toClearingWindow();
        uint256 epoch = systemVariables.currentEpochNumber();
        if (!userManager.areUserEpochLoyaltyLevelProcessed(epoch)) {
            userManager.batchCalculateUserLoyaltyLevels(type(uint256).max);
        }
        uint256[] memory ratios = new uint256[](1);
        ratios[0] = 100_00;
        _doClearing(
            poolClearingManagerAccount,
            pool,
            epoch,
            type(uint256).max,
            type(uint256).max,
            type(uint256).max,
            ClearingConfiguration(drawAll ? clearingCoordinator.lendingPoolMaxDrawAmount(pool) : 0, ratios, 0, 0),
            true
        );
    }

    function _lockAll(address user) internal returns (uint256 id) {
        uint256 shares = IERC20(tranche).balanceOf(user);
        uint256[] memory before = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool);
        vm.prank(user);
        lendingPoolManager.lockDepositForFixedTerm(pool, tranche, shares, configId);
        uint256[] memory ids = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool);
        assertEq(ids.length, before.length + 1);
        id = ids[ids.length - 1];
    }

    function _lockShares(uint256 id) internal view returns (uint256) {
        return fixedTermDeposit.lendingPoolFixedTermDeposit(pool, id).trancheShares;
    }

    function _lockSlot(uint256 id) internal view returns (bytes32) {
        bytes32 inner = keccak256(abi.encode(pool, LOCKS_SLOT));
        return keccak256(abi.encode(id, inner));
    }

    function _setLockShares(uint256 id, uint256 shares) internal {
        vm.store(address(fixedTermDeposit), bytes32(uint256(_lockSlot(id)) + 1), bytes32(shares));
        assertEq(_lockShares(id), shares);
    }

    function _locked() internal view returns (uint256 sum) {
        uint256[] memory ids = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool);
        for (uint256 i; i < ids.length; ++i) {
            sum += _lockShares(ids[i]);
        }
    }

    function _excess() internal view returns (uint256) {
        return IERC20(tranche).balanceOf(address(fixedTermDeposit)) - _locked();
    }

    function _implementation() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(fixedTermDeposit), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _tempImpl(address lender, uint256 amount) internal returns (FixedTermDepositShareReturn) {
        return new FixedTermDepositShareReturn(systemVariables, lender, tranche, amount);
    }

    function _upgradeAndCall(address implementation, bytes memory data) internal {
        vm.prank(address(proxyAdmin));
        ProxyAdmin(ftdAdmin)
            .upgradeAndCall(ITransparentUpgradeableProxy(address(fixedTermDeposit)), implementation, data);
    }

    /// @dev The batch pair: temporary implementation with the call, then the final implementation.
    function _returnPair(FixedTermDepositShareReturn temp) internal {
        _upgradeAndCall(address(temp), abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ()));
        _upgradeAndCall(finalImpl, "");
    }

    // ――――――――――――――――――――――――――――――――― the return ―――――――――――――――――――――――――――――――――

    function test_shareReturn_returnsExactlyTheExcessAndRegistersTheLender() public {
        uint256 aliceActive = ILendingPoolTranche(tranche).userActiveShares(alice);
        uint256 bobLocked = _lockShares(bobLockId);
        uint256 supply = IERC20(tranche).totalSupply();
        FixedTermDepositShareReturn temp = _tempImpl(alice, orphaned);

        vm.expectEmit(address(fixedTermDeposit));
        emit FixedTermDepositShareReturn.OrphanedSharesReturned(pool, tranche, alice, orphaned, orphaned);
        _returnPair(temp);

        assertEq(_implementation(), finalImpl, "final implementation in place");
        assertEq(IERC20(tranche).balanceOf(alice), orphaned, "lender holds the shares");
        assertEq(IERC20(tranche).balanceOf(address(fixedTermDeposit)), _locked(), "custody == live locks");
        assertEq(_lockShares(bobLockId), bobLocked, "other lock untouched");
        assertEq(IERC20(tranche).totalSupply(), supply, "no mint or burn");
        // registration under the batch's active-tranche accounting
        assertEq(ILendingPoolTranche(tranche).userActiveShares(alice), aliceActive, "beneficial record unchanged");
        assertTrue(ILendingPoolTranche(tranche).isTrancheUser(alice), "listed");
        assertTrue(userManager.isUserActiveInTranche(alice, tranche), "flag set");
        assertEq(userManager.userActiveTrancheCount(alice), 1, "count right");
    }

    function test_shareReturn_lenderCanWithdrawAfterwards() public {
        _returnPair(_tempImpl(alice, orphaned));

        uint256 usdcBefore = mockUsdc.balanceOf(alice);
        vm.prank(alice);
        lendingPoolManager.requestWithdrawal(pool, tranche, orphaned);
        assertEq(IERC20(tranche).balanceOf(alice), 0);

        // repay what was drawn so the withdrawal has liquidity, then clear without drawing
        uint256 owed = ILendingPool(pool).userOwedAmount();
        _repayOwedFunds(poolFundsManagerAccount, poolFundsManagerAccount, pool, owed);
        _clearWithDraw(false);

        assertGt(mockUsdc.balanceOf(alice) + ILendingPool(pool).claimableAssets(alice), usdcBefore, "paid or held");
        assertEq(ILendingPoolTranche(tranche).userActiveShares(alice), 0, "position closed");
        assertFalse(ILendingPoolTranche(tranche).isTrancheUser(alice), "left the list");
        assertFalse(userManager.isUserActiveInTranche(alice, tranche), "flag cleared");
        assertEq(userManager.userActiveTrancheCount(alice), 0, "count back to 0");
        assertEq(IERC20(tranche).balanceOf(address(fixedTermDeposit)), _locked(), "custody == live locks");
    }

    function test_shareReturn_lessThanTheExcess() public {
        _returnPair(_tempImpl(alice, orphaned - 1));
        assertEq(IERC20(tranche).balanceOf(alice), orphaned - 1);
        assertEq(_excess(), 1);
    }

    function test_shareReturn_liveLocksStillEndInFull() public {
        _returnPair(_tempImpl(alice, orphaned));
        uint256 bobBefore = _lockShares(bobLockId);
        // run every clearing until bob's lock matures: it is paid and released with all its shares
        for (uint256 i; i < 6 && fixedTermDeposit.lendingPoolFixedTermDepositIds(pool).length > 0; ++i) {
            _clear();
            _toNextEpoch();
        }
        assertEq(fixedTermDeposit.lendingPoolFixedTermDepositIds(pool).length, 0, "lock released");
        assertGt(IERC20(tranche).balanceOf(bob), bobBefore, "released with premium");
        assertEq(IERC20(tranche).balanceOf(address(fixedTermDeposit)), 0, "nothing left behind");
    }

    // ――――――――――――――――――――――――――――――――― refusals ―――――――――――――――――――――――――――――――――

    function test_shareReturn_moreThanTheExcess_revertsTheUpgrade() public {
        FixedTermDepositShareReturn temp = _tempImpl(alice, orphaned + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                FixedTermDepositShareReturn.ShareReturnExceedsExcess.selector, orphaned + 1, orphaned
            )
        );
        _upgradeAndCall(address(temp), abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ()));
        assertEq(_implementation(), finalImpl, "implementation unchanged");
        assertEq(IERC20(tranche).balanceOf(alice), 0);
    }

    function test_shareReturn_secondTime_reverts() public {
        _returnPair(_tempImpl(alice, orphaned));
        FixedTermDepositShareReturn temp = _tempImpl(alice, orphaned);
        vm.expectRevert(
            abi.encodeWithSelector(FixedTermDepositShareReturn.ShareReturnExceedsExcess.selector, orphaned, 0)
        );
        _upgradeAndCall(address(temp), abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ()));
        // even one share is refused once the excess is gone
        temp = _tempImpl(alice, 1);
        vm.expectRevert(abi.encodeWithSelector(FixedTermDepositShareReturn.ShareReturnExceedsExcess.selector, 1, 0));
        _upgradeAndCall(address(temp), abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ()));
    }

    function test_shareReturn_neverTakesLockedShares() public {
        // with no excess at all (the orphan given back to custody of a lock), nothing can be taken
        _setLockShares(bobLockId, _lockShares(bobLockId) + orphaned);
        assertEq(_excess(), 0);
        FixedTermDepositShareReturn temp = _tempImpl(alice, 1);
        vm.expectRevert(abi.encodeWithSelector(FixedTermDepositShareReturn.ShareReturnExceedsExcess.selector, 1, 0));
        _upgradeAndCall(address(temp), abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ()));
    }

    function test_shareReturn_wrongLender_notBacked_reverts() public {
        // carol holds her own flexible shares only: her record does not cover the extra shares
        uint256 carolActive = ILendingPoolTranche(tranche).userActiveShares(carol);
        FixedTermDepositShareReturn temp = _tempImpl(carol, orphaned);
        vm.expectRevert(
            abi.encodeWithSelector(
                FixedTermDepositShareReturn.ShareReturnNotBacked.selector, carol, carolActive, carolActive + orphaned
            )
        );
        _upgradeAndCall(address(temp), abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ()));
        assertEq(_implementation(), finalImpl);
    }

    /// L-SR1: a wrong lender whose own shares all sit in an open withdrawal request (in the pending pool, balance 0).
    /// Without counting those shares the check read active X >= held X (the returned shares) and passed; the later
    /// withdrawal would then remove more active shares than the lender has. Counted, it reverts.
    function test_shareReturn_wrongLender_sharesInOpenWithdrawal_notBacked_reverts() public {
        uint256 carolActive = ILendingPoolTranche(tranche).userActiveShares(carol);
        vm.prank(carol);
        lendingPoolManager.requestWithdrawal(pool, tranche, carolActive);
        assertEq(IERC20(tranche).balanceOf(carol), 0, "carol's shares are in the pending pool");
        assertLe(orphaned, carolActive, "setup: the old check would have passed");

        FixedTermDepositShareReturn temp = _tempImpl(carol, orphaned);
        vm.expectRevert(
            abi.encodeWithSelector(
                FixedTermDepositShareReturn.ShareReturnNotBacked.selector, carol, carolActive, carolActive + orphaned
            )
        );
        _upgradeAndCall(address(temp), abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ()));
        assertEq(_implementation(), finalImpl);
    }

    /// L-SR1: the right lender with an open withdrawal request of its own still passes when its record covers it.
    function test_shareReturn_lenderWithOpenWithdrawal_backed_passes() public {
        // alice deposits again and asks to withdraw all of it: her record covers the open request plus the returned
        // shares
        _requestDeposit(alice, pool, tranche, DEPOSIT);
        _clear();
        _toNextEpoch();
        uint256 aliceFree = IERC20(tranche).balanceOf(alice);
        vm.prank(alice);
        lendingPoolManager.requestWithdrawal(pool, tranche, aliceFree);
        _returnPair(_tempImpl(alice, orphaned));
        assertEq(IERC20(tranche).balanceOf(alice), orphaned, "returned");
        assertEq(ILendingPoolTranche(tranche).userActiveShares(alice), aliceFree + orphaned, "record covers both");
    }

    function test_shareReturn_clearingPending_reverts() public {
        _toClearingWindow();
        assertTrue(clearingCoordinator.isLendingPoolClearingPending(pool));
        FixedTermDepositShareReturn temp = _tempImpl(alice, orphaned);
        vm.expectRevert(ILendingPoolErrors.ClearingIsPending.selector);
        _upgradeAndCall(address(temp), abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ()));
    }

    function test_shareReturn_otherTrancheWithoutExcess_reverts() public {
        (, address otherTranche) = _createPoolNamed("SR2");
        FixedTermDepositShareReturn temp =
            new FixedTermDepositShareReturn(systemVariables, alice, otherTranche, orphaned);
        // the other tranche's pool has no excess in this contract
        vm.expectRevert(
            abi.encodeWithSelector(FixedTermDepositShareReturn.ShareReturnExceedsExcess.selector, orphaned, 0)
        );
        _upgradeAndCall(address(temp), abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ()));
    }

    function _createPoolNamed(string memory name) internal returns (address, address) {
        CreateTrancheConfig[] memory tranches = new CreateTrancheConfig[](1);
        tranches[0] = CreateTrancheConfig(100_00, BASE_RATE, 1e6, type(uint256).max);
        LendingPoolDeployment memory lpd = _createLendingPoolFromConfig(
            CreatePoolConfig({
                poolName: name,
                poolSymbol: name,
                targetExcessLiquidityPercentage: 0,
                minExcessLiquidityPercentage: 0,
                tranches: tranches,
                poolAdmin: lendingPoolAdminAccount,
                drawRecipient: poolFundsManagerAccount,
                desiredDrawAmount: 0
            })
        );
        return (lpd.lendingPool, lpd.tranches[0]);
    }

    // ――――――――――――――――――――――――――――――――― access ―――――――――――――――――――――――――――――――――

    function test_shareReturn_unusableByAnyoneElse() public {
        FixedTermDepositShareReturn temp = _tempImpl(alice, orphaned);
        // even if the temporary code were left live, only the proxy admin could run it
        _upgradeAndCall(address(temp), "");
        bytes memory call = abi.encodeCall(FixedTermDepositShareReturn.returnOrphanedShares, ());

        address[3] memory callers = [carol, admin, address(proxyAdmin)];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            (bool ok, bytes memory err) = address(fixedTermDeposit).call(call);
            assertFalse(ok);
            assertEq(err, abi.encodeWithSelector(ProxyAdminOnly.CallerNotProxyAdmin.selector, callers[i]));
        }
        // the ProxyAdmin itself cannot reach the implementation through the proxy
        vm.prank(ftdAdmin);
        (bool ok2, bytes memory err2) = address(fixedTermDeposit).call(call);
        assertFalse(ok2);
        assertEq(err2, abi.encodeWithSelector(TransparentUpgradeableProxy.ProxyDeniedAdminAccess.selector));
        // the implementation contract itself has no admin
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(ProxyAdminOnly.CallerNotProxyAdmin.selector, carol));
        temp.returnOrphanedShares();

        assertEq(IERC20(tranche).balanceOf(alice), 0);
    }

    function test_shareReturn_constructorRejectsZeroInputs() public {
        vm.expectRevert(abi.encodeWithSelector(ConfigurationAddressZero.selector));
        new FixedTermDepositShareReturn(systemVariables, address(0), tranche, 1);
        vm.expectRevert(abi.encodeWithSelector(ConfigurationAddressZero.selector));
        new FixedTermDepositShareReturn(systemVariables, alice, address(0), 1);
        vm.expectRevert(abi.encodeWithSelector(FixedTermDepositShareReturn.ShareReturnExceedsExcess.selector, 0, 0));
        new FixedTermDepositShareReturn(systemVariables, alice, tranche, 0);
    }

    // ――――――――――――――――――――――――――――――――― layout ―――――――――――――――――――――――――――――――――

    function test_storageSlot_lockMapping() public {
        // the pinned slot reads the same lock the view returns
        uint256 shares = uint256(vm.load(address(fixedTermDeposit), bytes32(uint256(_lockSlot(bobLockId)) + 1)));
        assertEq(shares, _lockShares(bobLockId));
    }

    /// The temporary implementation reads every piece of the proxy's state exactly as the final one does.
    function test_layout_identicalStateThroughTheTemporaryImplementation() public {
        uint256[] memory ids = fixedTermDeposit.lendingPoolFixedTermDepositIds(pool);
        bytes memory before = _stateDigest(ids);
        _upgradeAndCall(address(_tempImpl(alice, orphaned)), "");
        assertEq(_stateDigest(ids), before, "temporary implementation reads the same state");
        _upgradeAndCall(finalImpl, "");
        assertEq(_stateDigest(ids), before, "final implementation reads the same state");
    }

    function _stateDigest(uint256[] memory ids) internal view returns (bytes memory digest) {
        digest = abi.encode(
            fixedTermDeposit.lendingPoolFixedTermDepositIds(pool),
            fixedTermDeposit.lendingPoolFixedTermConfig(pool, configId),
            fixedTermDeposit.lendingPoolFixedTermDepositConfigCount(pool),
            fixedTermDeposit.lendingPoolWithdrawalConfiguration(pool),
            fixedTermDeposit.configIdTranche(pool, configId)
        );
        for (uint256 i; i < ids.length; ++i) {
            digest = abi.encode(digest, fixedTermDeposit.lendingPoolFixedTermDeposit(pool, ids[i]));
        }
    }
}
