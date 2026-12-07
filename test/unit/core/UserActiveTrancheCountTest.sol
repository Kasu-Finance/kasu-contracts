// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import "../_utils/LendingPoolTestUtils.sol";

/**
 * @dev Active tranche bookkeeping.
 *
 * A zero-share removal used to run the leave path again: it decremented the user manager's bare counter a second
 * time and swap-and-popped whichever user sat at the leaver's (stale) index. A count below the real one later
 * underflowed on the user's last exit and reverted clearing.
 *
 * The fix keeps one membership check per side: the tranche lists a user iff `_isTrancheUser`, and the user
 * manager counts a (user, tranche) pair iff its flag is set, with add/remove idempotent per pair.
 */
contract UserActiveTrancheCountTest is LendingPoolTestUtils {
    // Storage slots used only to simulate the desynced on-chain state; `test_storageSlots_matchViews` pins them.
    uint256 private constant TRANCHE_SHARES_SLOT = 4; // LendingPoolTranche.userActiveShares
    uint256 private constant TRANCHE_INDEX_SLOT = 5; // LendingPoolTranche._userArrayIndex
    uint256 private constant TRANCHE_USERS_SLOT = 6; // LendingPoolTranche._trancheUsers
    uint256 private constant UM_FLAG_SLOT = 8; // UserManager._isUserActiveInTranche
    uint256 private constant UM_COUNT_SLOT = 9; // UserManager._activeTrancheCount

    function setUp() public {
        __baseTestUtils_setUp();
        __locking_setUp();
        __lendingPool_setUp();
    }

    // ------------------------------------------------------------------ helpers

    function _count(address user) private view returns (uint256) {
        return userManager.userActiveTrancheCount(user);
    }

    function _listed(address tranche, address user) private view returns (bool) {
        return ILendingPoolTranche(tranche).isTrancheUser(user);
    }

    function _listedCount(address tranche) private view returns (uint256) {
        return ILendingPoolTranche(tranche).trancheUserCount();
    }

    function _shares(address tranche, address user) private view returns (uint256) {
        return ILendingPoolTranche(tranche).userActiveShares(user);
    }

    function _deposit(LendingPoolDeployment memory lpd, address user, uint256 trancheIndex, uint256 amount) private {
        uint256 dNftId = _requestDeposit(user, lpd.lendingPool, lpd.tranches[trancheIndex], amount);
        _acceptDepositRequest(lpd.lendingPool, dNftId, amount);
    }

    function _usersBase() private pure returns (uint256) {
        return uint256(keccak256(abi.encode(TRANCHE_USERS_SLOT)));
    }

    /// @dev Removes `user` from the array the way the old zero-share removal did (array only, index left stale).
    function _evict(address tranche, address user) private {
        uint256 n = _listedCount(tranche);
        uint256 index = uint256(vm.load(tranche, keccak256(abi.encode(user, TRANCHE_INDEX_SLOT))));
        address last = address(uint160(uint256(vm.load(tranche, bytes32(_usersBase() + n - 1)))));
        vm.store(tranche, bytes32(_usersBase() + index), bytes32(uint256(uint160(last))));
        vm.store(tranche, keccak256(abi.encode(last, TRANCHE_INDEX_SLOT)), bytes32(index));
        vm.store(tranche, bytes32(TRANCHE_USERS_SLOT), bytes32(n - 1));
    }

    /// @dev Clears the user manager record of (user, tranche), as in the state left on-chain before the backfill.
    function _clearUserManagerRecord(address user, address tranche) private {
        vm.store(address(userManager), keccak256(abi.encode(tranche, keccak256(abi.encode(user, UM_FLAG_SLOT)))), 0);
        vm.store(address(userManager), keccak256(abi.encode(user, UM_COUNT_SLOT)), 0);
    }

    // ------------------------------------------------------------------ layout guard

    /// Fails if a layout change moves any slot the tests write to.
    function test_storageSlots_matchViews() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);

        assertEq(uint256(vm.load(mezz, keccak256(abi.encode(alice, TRANCHE_SHARES_SLOT)))), _shares(mezz, alice));
        assertEq(uint256(vm.load(mezz, bytes32(TRANCHE_USERS_SLOT))), _listedCount(mezz));
        uint256 index = uint256(vm.load(mezz, keccak256(abi.encode(alice, TRANCHE_INDEX_SLOT))));
        assertEq(index, 1);
        assertEq(address(uint160(uint256(vm.load(mezz, bytes32(_usersBase() + index))))), alice);

        bytes32 flagSlot = keccak256(abi.encode(mezz, keccak256(abi.encode(alice, UM_FLAG_SLOT))));
        assertEq(uint256(vm.load(address(userManager), flagSlot)), 1);
        assertTrue(userManager.isUserActiveInTranche(alice, mezz));
        assertEq(uint256(vm.load(address(userManager), keccak256(abi.encode(alice, UM_COUNT_SLOT)))), _count(alice));
    }

    // ------------------------------------------------------------------ root cause

    /// A full exit from a tranche, then a zero-share forced withdrawal on it.
    function test_zeroShareForcedWithdrawal_keepsCountAndTrancheUsers() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address senior = lpd.tranches[2];

        _deposit(lpd, bob, 2, 100 * 10 ** 6); // bob sits at index 0 of the senior tranche
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 2, 100 * 10 ** 6);
        assertEq(_count(alice), 2);

        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, senior, alice, _shares(senior, alice));
        assertEq(_count(alice), 1);

        // zero shares on a tranche alice no longer holds
        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, senior, alice, 0);

        assertEq(_count(alice), 1, "zero-share redeem must not decrement");
        assertEq(_listedCount(senior), 1, "zero-share redeem must not evict");
        assertTrue(_listed(senior, bob));

        address mezz = lpd.tranches[1];
        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, alice, _shares(mezz, alice));
        assertEq(_count(alice), 0);
    }

    function test_zeroShareForcedWithdrawal_holderUnchanged() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        uint256 shares = _shares(mezz, alice);

        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, alice, 0);

        assertEq(_shares(mezz, alice), shares);
        assertEq(_count(alice), 1);
        assertEq(_listedCount(mezz), 1);
    }

    // ------------------------------------------------------------------ user manager: idempotent per (user, tranche)

    /// Accepting a withdrawal that empties a position the user manager does not record.
    /// Before the fix this reverted with Panic(0x11) and took the whole clearing with it.
    function test_acceptWithdrawal_unrecordedPosition_emitsAndDoesNotRevert() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        uint256 shares = _shares(mezz, alice);
        uint256 wNftId = _requestWithdrawal(alice, lpd.lendingPool, mezz, shares);

        _clearUserManagerRecord(alice, mezz);

        vm.expectEmit(true, true, true, true, address(userManager));
        emit IUserManager.RemovalForInactiveTranche(alice, lpd.lendingPool, mezz);
        _acceptWithdrawalRequest(lpd.lendingPool, wNftId, shares);

        assertEq(_shares(mezz, alice), 0);
        assertEq(_count(alice), 0);
        assertEq(_listedCount(mezz), 0);
    }

    function test_addUserActiveTranche_isIdempotentPerTranche() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();

        vm.startPrank(lpd.tranches[0]);
        userManager.addUserActiveTranche(carol, lpd.lendingPool);
        userManager.addUserActiveTranche(carol, lpd.lendingPool);
        vm.stopPrank();
        assertEq(_count(carol), 1, "a second add for the same tranche is a no-op");

        vm.prank(lpd.tranches[1]);
        userManager.addUserActiveTranche(carol, lpd.lendingPool);
        assertEq(_count(carol), 2);

        vm.startPrank(lpd.tranches[0]);
        userManager.removeUserActiveTranche(carol, lpd.lendingPool);
        vm.expectEmit(true, true, true, true, address(userManager));
        emit IUserManager.RemovalForInactiveTranche(carol, lpd.lendingPool, lpd.tranches[0]);
        userManager.removeUserActiveTranche(carol, lpd.lendingPool);
        vm.stopPrank();
        assertEq(_count(carol), 1, "a second remove for the same tranche is a no-op");
    }

    function test_removeUserActiveTranche_onlyTranche() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        vm.expectRevert();
        vm.prank(carol);
        userManager.removeUserActiveTranche(carol, lpd.lendingPool);
    }

    function test_syncUserActiveTranche_derivesFromShares() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _clearUserManagerRecord(alice, mezz);
        assertEq(_count(alice), 0);

        vm.startPrank(carol); // permissionless
        userManager.syncUserActiveTranche(alice, lpd.lendingPool, mezz);
        userManager.syncUserActiveTranche(alice, lpd.lendingPool, mezz);
        userManager.syncUserActiveTranche(alice, lpd.lendingPool, lpd.tranches[0]); // holds nothing there
        vm.stopPrank();
        assertEq(_count(alice), 1);
        assertTrue(userManager.isUserActiveInTranche(alice, mezz));
        assertFalse(userManager.isUserActiveInTranche(alice, lpd.tranches[0]));

        // a record without shares is cleared
        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, alice, _shares(mezz, alice));
        vm.prank(lpd.tranches[0]);
        userManager.addUserActiveTranche(alice, lpd.lendingPool); // bogus record
        assertEq(_count(alice), 1);
        userManager.syncUserActiveTranche(alice, lpd.lendingPool, lpd.tranches[0]);
        assertEq(_count(alice), 0);
    }

    function test_syncUserActiveTranche_rejectsForeignTranche() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        LendingPoolDeployment memory other = _createDefaultLendingPool();
        vm.expectRevert(
            abi.encodeWithSelector(ILendingPoolErrors.InvalidTranche.selector, lpd.lendingPool, other.tranches[0])
        );
        userManager.syncUserActiveTranche(alice, lpd.lendingPool, other.tranches[0]);
    }

    /// The upgrade backfill: the new per-tranche records start empty and are rebuilt from on-chain shares.
    function test_backfill_rebuildsRecordsFromShares() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 2, 100 * 10 ** 6);
        _deposit(lpd, bob, 2, 100 * 10 ** 6);
        _clearUserManagerRecord(alice, lpd.tranches[1]);
        _clearUserManagerRecord(alice, lpd.tranches[2]);
        _clearUserManagerRecord(bob, lpd.tranches[2]);

        ILendingPoolTranche(lpd.tranches[1]).syncTrancheUser(alice);
        ILendingPoolTranche(lpd.tranches[2]).syncTrancheUser(alice);
        ILendingPoolTranche(lpd.tranches[2]).syncTrancheUser(bob);

        assertEq(_count(alice), 2);
        assertEq(_count(bob), 1);
        assertEq(_listedCount(lpd.tranches[2]), 2, "listed users unchanged");
    }

    // ------------------------------------------------------------------ tranche users array: one membership check

    /// An evicted user (out of the array, stale index pointing at someone else) leaves without evicting anyone.
    function test_exitWhileNotListed_doesNotEvictOthers() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6); // index 0
        _deposit(lpd, alice, 1, 100 * 10 ** 6); // index 1
        _deposit(lpd, carol, 1, 100 * 10 ** 6); // index 2
        _evict(mezz, alice); // carol moves to index 1; alice's index stays 1

        vm.expectEmit(true, true, true, true, mezz);
        emit ILendingPoolTranche.TrancheUserNotInArray(alice);
        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, alice, _shares(mezz, alice));

        assertEq(_listedCount(mezz), 2);
        assertTrue(_listed(mezz, bob));
        assertTrue(_listed(mezz, carol));
        assertEq(_count(alice), 0);
    }

    function test_syncTrancheUser_restoresMissingHolderOnce() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _evict(mezz, alice);
        assertFalse(_listed(mezz, alice));

        vm.expectEmit(true, true, true, true, mezz);
        emit ILendingPoolTranche.TrancheUserRestored(alice, 1);
        vm.prank(carol); // permissionless
        ILendingPoolTranche(mezz).syncTrancheUser(alice);

        ILendingPoolTranche(mezz).syncTrancheUser(alice);
        ILendingPoolTranche(mezz).syncTrancheUser(bob);
        ILendingPoolTranche(mezz).syncTrancheUser(carol);
        assertEq(_listedCount(mezz), 2);
        assertTrue(_listed(mezz, alice));
        assertEq(_count(alice), 1, "count untouched: the record was already right");

        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, alice, _shares(mezz, alice));
        assertEq(_listedCount(mezz), 1);
        assertTrue(_listed(mezz, bob));
    }

    /// An evicted holder who deposits again is re-listed exactly once, and the count does not move.
    function test_depositWhileNotListed_relistsOnce() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _evict(mezz, alice);

        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);

        assertEq(_listedCount(mezz), 2);
        assertTrue(_listed(mezz, alice));
        assertEq(_count(alice), 1);
    }

    /// Finding 2: a listed user holding zero shares must not be pushed a second time on a new deposit (the old
    /// `userActiveShares == 0` check did), which would mint loss receipt tokens to that user twice.
    function test_depositWhileListedWithZeroShares_noDoublePush() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        // a listed user with zero active shares
        vm.store(mezz, keccak256(abi.encode(alice, TRANCHE_SHARES_SLOT)), 0);
        assertTrue(_listed(mezz, alice));

        _deposit(lpd, alice, 1, 100 * 10 ** 6);

        assertEq(_listedCount(mezz), 2, "no second entry for alice");
        assertTrue(_listed(mezz, alice));
    }

    function test_syncTrancheUser_removesListedUserWithoutShares() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        vm.store(mezz, keccak256(abi.encode(alice, TRANCHE_SHARES_SLOT)), 0);

        vm.expectEmit(true, true, true, true, mezz);
        emit ILendingPoolTranche.TrancheUserRemoved(alice);
        ILendingPoolTranche(mezz).syncTrancheUser(alice);

        assertEq(_listedCount(mezz), 1);
        assertTrue(_listed(mezz, bob));
        assertEq(_count(alice), 0, "record follows the shares");
    }

    /// Loss receipts reach every holder exactly once after a repair.
    function test_lossReceipts_afterRepair_eachHolderOnce() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _evict(mezz, alice);
        ILendingPoolTranche(mezz).syncTrancheUser(alice);
        ILendingPoolTranche(mezz).syncTrancheUser(alice);

        _drawFunds(lpd.lendingPool, 200 * 10 ** 6); // a loss can only hit drawn funds
        uint256 lossId = _reportLoss(poolFundsManagerAccount, lpd.lendingPool, 10 * 10 ** 6, true);
        assertGt(_shares(mezz, alice), 0);

        assertEq(IERC1155(mezz).balanceOf(alice, lossId), _shares(mezz, alice));
        assertEq(IERC1155(mezz).balanceOf(bob, lossId), _shares(mezz, bob));
    }

    // ------------------------------------------------------------------ F4: forced withdrawals never evict holders

    /// A zero-share forced withdrawal for a user who never held the tranche leaves the list and every count alone,
    /// whoever sits at index 0.
    function test_zeroShareForcedWithdrawal_nonHolder_evictsNobody() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6); // index 0
        _deposit(lpd, alice, 1, 100 * 10 ** 6); // index 1
        _deposit(lpd, carol, 0, 100 * 10 ** 6); // carol holds junior only

        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, carol, 0);
        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, david, 0);

        assertEq(_listedCount(mezz), 2);
        assertTrue(_listed(mezz, bob));
        assertTrue(_listed(mezz, alice));
        assertEq(_count(carol), 1);
        assertEq(_count(david), 0);
        assertEq(_count(bob), 1);
    }

    /// Partial forced withdrawals keep the lender listed and recorded until the last share leaves.
    function test_partialForcedWithdrawals_holderStaysListed() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);

        uint256 shares = _shares(mezz, alice);
        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, alice, shares / 3);
        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, alice, shares / 3);
        assertTrue(_listed(mezz, alice));
        assertTrue(userManager.isUserActiveInTranche(alice, mezz));
        assertEq(_count(alice), 1);

        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, alice, _shares(mezz, alice));
        assertFalse(_listed(mezz, alice));
        assertEq(_count(alice), 0);
        assertTrue(_listed(mezz, bob));
    }

    /// Any sequence of deposits and forced withdrawals (zero, partial or full, holder or not) keeps the tranche list
    /// equal to the set of holders and every count equal to the number of tranches held.
    function testFuzz_forcedWithdrawals_listAndCountsFollowShares(uint256 seed) public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address[3] memory users = [alice, bob, carol];

        for (uint256 step; step < 12; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            address user = users[r % 3];
            uint256 trancheIndex = (r >> 8) % 3;
            address tranche = lpd.tranches[trancheIndex];
            uint256 action = (r >> 16) % 4;

            if (action == 0) {
                _deposit(lpd, user, trancheIndex, (10 + (r >> 24) % 90) * 10 ** 6);
            } else {
                uint256 held = _shares(tranche, user);
                uint256 amount = action == 1 ? 0 : action == 2 ? held / 2 : held;
                _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, tranche, user, amount);
            }
        }

        for (uint256 t; t < 3; ++t) {
            uint256 holders;
            for (uint256 u; u < 3; ++u) {
                bool holds = _shares(lpd.tranches[t], users[u]) > 0;
                if (holds) ++holders;
                assertEq(_listed(lpd.tranches[t], users[u]), holds, "listed iff holder");
                assertEq(userManager.isUserActiveInTranche(users[u], lpd.tranches[t]), holds, "recorded iff holder");
            }
            assertEq(_listedCount(lpd.tranches[t]), holders, "no extra entries");
        }
        for (uint256 u; u < 3; ++u) {
            uint256 real;
            for (uint256 t; t < 3; ++t) {
                if (_shares(lpd.tranches[t], users[u]) > 0) ++real;
            }
            assertEq(_count(users[u]), real, "count == tranches held");
        }
    }

    // ------------------------------------------------------------------ self-heal on deposit and removal

    function test_deposit_healsMissingRecord() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _clearUserManagerRecord(alice, mezz);
        assertEq(_count(alice), 0);

        _deposit(lpd, alice, 1, 100 * 10 ** 6);

        assertTrue(userManager.isUserActiveInTranche(alice, mezz));
        assertEq(_count(alice), 1);
        assertTrue(_KSULocking.isFeeRecipientEnabled(alice));
    }

    function test_partialRemoval_healsMissingListingAndRecord() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _evict(mezz, alice);
        _clearUserManagerRecord(alice, mezz);

        vm.expectEmit(true, true, true, true, mezz);
        emit ILendingPoolTranche.TrancheUserRestored(alice, 1);
        _forceImmediateWithdrawal(poolManagerAccount, lpd.lendingPool, mezz, alice, _shares(mezz, alice) / 2);

        assertTrue(_listed(mezz, alice));
        assertEq(_listedCount(mezz), 2);
        assertTrue(userManager.isUserActiveInTranche(alice, mezz));
        assertEq(_count(alice), 1);
    }

    function test_syncUserActiveTrancheFromTranche_onlyTranche() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        vm.expectRevert(abi.encodeWithSelector(ILendingPoolErrors.InvalidTranche.selector, lpd.lendingPool, carol));
        vm.prank(carol);
        userManager.syncUserActiveTrancheFromTranche(alice, lpd.lendingPool, true);
    }

    // ------------------------------------------------------------------ fee eligibility

    /// A user the retired counter left fee-enabled after leaving every tranche is realigned by anyone.
    function test_syncUserFees_disablesForUserWithoutTranches() public {
        vm.prank(address(userManager));
        _KSULocking.enableFeesForUser(carol);
        assertTrue(_KSULocking.isFeeRecipientEnabled(carol));

        vm.prank(david); // permissionless
        userManager.syncUserFees(carol);
        assertFalse(_KSULocking.isFeeRecipientEnabled(carol));

        userManager.syncUserFees(carol); // idempotent
        assertFalse(_KSULocking.isFeeRecipientEnabled(carol));
    }

    function test_syncUserFees_enablesForActiveUser_andKeepsCorrectState() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        vm.prank(address(userManager));
        _KSULocking.disableFeesForUser(alice);

        userManager.syncUserFees(alice);
        assertTrue(_KSULocking.isFeeRecipientEnabled(alice));
        userManager.syncUserFees(alice);
        assertTrue(_KSULocking.isFeeRecipientEnabled(alice));

        // a correct disabled state is left alone
        userManager.syncUserFees(david);
        assertFalse(_KSULocking.isFeeRecipientEnabled(david));
    }

    // ------------------------------------------------------------------ F6: no open (re)initializer

    /// The unguarded `reinitialize(address[],uint256[])` is gone: anyone calling its selector reverts.
    function test_reinitialize_removed() public {
        address[] memory users = new address[](1);
        uint256[] memory counts = new uint256[](1);
        users[0] = alice;
        (bool ok,) =
            address(userManager).call(abi.encodeWithSignature("reinitialize(address[],uint256[])", users, counts));
        assertFalse(ok);
    }

    function test_initialize_onlyOnce() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(carol);
        UserManager(address(userManager)).initialize(carol);
    }

    // ------------------------------------------------------------------ migration (upgradeAndCall backfill)

    function _proxyAdminOf(address proxy) private view returns (ProxyAdmin) {
        return ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
    }

    function _implementationOf(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _newUserManagerImpl() private returns (address) {
        return address(new UserManager(systemVariables, _KSULocking, userLoyaltyRewards));
    }

    function _sorted(address[] memory a) private pure returns (address[] memory) {
        for (uint256 i = 1; i < a.length; ++i) {
            for (uint256 j = i; j > 0 && a[j - 1] > a[j]; --j) {
                (a[j - 1], a[j]) = (a[j], a[j - 1]);
            }
        }
        return a;
    }

    /// All tranches of `lpd`, with the holders among alice, bob and carol.
    function _migrationFor(LendingPoolDeployment memory lpd)
        private
        view
        returns (ActiveTrancheMigrationPool[] memory pools)
    {
        address[3] memory users = [alice, bob, carol];
        pools = new ActiveTrancheMigrationPool[](1);
        pools[0].lendingPool = lpd.lendingPool;
        pools[0].tranches = new ActiveTrancheHolders[](lpd.tranches.length);
        for (uint256 t; t < lpd.tranches.length; ++t) {
            uint256 n;
            for (uint256 u; u < 3; ++u) {
                if (_shares(lpd.tranches[t], users[u]) > 0) ++n;
            }
            address[] memory holders = new address[](n);
            n = 0;
            for (uint256 u; u < 3; ++u) {
                if (_shares(lpd.tranches[t], users[u]) > 0) holders[n++] = users[u];
            }
            pools[0].tranches[t] = ActiveTrancheHolders({tranche: lpd.tranches[t], holders: _sorted(holders)});
        }
    }

    function _upgradeAndMigrate(ActiveTrancheMigrationPool[] memory pools, address impl) private {
        _upgradeAndMigrate(pools, impl, false, "");
    }

    /// @dev `expectRevert` with an empty `err` expects any revert.
    function _upgradeAndMigrate(
        ActiveTrancheMigrationPool[] memory pools,
        address impl,
        bool expectRevert,
        bytes memory err
    ) private {
        ProxyAdmin admin_ = _proxyAdminOf(address(userManager));
        address owner_ = admin_.owner();
        if (expectRevert) {
            if (err.length == 0) vm.expectRevert();
            else vm.expectRevert(err);
        }
        vm.prank(owner_);
        admin_.upgradeAndCall(
            ITransparentUpgradeableProxy(address(userManager)),
            impl,
            abi.encodeCall(IUserManager.migrateActiveTranches, (pools))
        );
    }

    /// The deployed state before the upgrade: records empty, one holder evicted, one holder fee-disabled.
    function _seedLiveShape() private returns (LendingPoolDeployment memory lpd) {
        lpd = _createDefaultLendingPool();
        _deposit(lpd, bob, 2, 100 * 10 ** 6);
        _deposit(lpd, alice, 2, 100 * 10 ** 6);
        _deposit(lpd, carol, 2, 100 * 10 ** 6);
        _deposit(lpd, alice, 1, 100 * 10 ** 6);
        _deposit(lpd, carol, 0, 100 * 10 ** 6);
        _evict(lpd.tranches[2], alice);
        address[3] memory users = [alice, bob, carol];
        for (uint256 u; u < 3; ++u) {
            for (uint256 t; t < 3; ++t) {
                _clearUserManagerRecord(users[u], lpd.tranches[t]);
            }
        }
        vm.prank(address(userManager));
        _KSULocking.disableFeesForUser(bob);
    }

    function test_migrateActiveTranches_backfillsAndRelistsAtomically() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        address impl = _newUserManagerImpl();
        assertFalse(_listed(lpd.tranches[2], alice));

        vm.expectEmit(true, true, true, true, address(userManager));
        emit IUserManager.ActiveTranchesMigrated(3, 5);
        _upgradeAndMigrate(_migrationFor(lpd), impl);

        assertEq(_implementationOf(address(userManager)), impl);
        assertEq(_count(alice), 2);
        assertEq(_count(bob), 1);
        assertEq(_count(carol), 2);
        assertTrue(_listed(lpd.tranches[2], alice), "evicted holder re-listed");
        assertEq(_listedCount(lpd.tranches[2]), 3);
        assertTrue(_KSULocking.isFeeRecipientEnabled(bob), "fees follow the backfilled record");
    }

    function test_migrateActiveTranches_emptyTranchesAndPools() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        _upgradeAndMigrate(_migrationFor(lpd), _newUserManagerImpl());

        assertEq(_count(alice), 0);

        ActiveTrancheMigrationPool[] memory none = new ActiveTrancheMigrationPool[](0);
        _upgradeAndMigrate(
            none, _newUserManagerImpl(), true, abi.encodeWithSelector(Initializable.InvalidInitialization.selector)
        );
    }

    function test_migrateActiveTranches_notCallableDirectly() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);

        vm.expectRevert(abi.encodeWithSelector(ProxyAdminOnly.CallerNotProxyAdmin.selector, carol));
        vm.prank(carol);
        userManager.migrateActiveTranches(pools);

        // the ProxyAdmin owner calling the proxy is just another account
        address owner_ = _proxyAdminOf(address(userManager)).owner();
        vm.expectRevert(abi.encodeWithSelector(ProxyAdminOnly.CallerNotProxyAdmin.selector, owner_));
        vm.prank(owner_);
        userManager.migrateActiveTranches(pools);

        // the ProxyAdmin itself cannot reach the implementation outside upgradeAndCall
        address proxyAdmin_ = address(_proxyAdminOf(address(userManager)));
        vm.expectRevert(TransparentUpgradeableProxy.ProxyDeniedAdminAccess.selector);
        vm.prank(proxyAdmin_);
        userManager.migrateActiveTranches(pools);
    }

    function test_migrateActiveTranches_implementationNotCallable() public {
        LendingPoolDeployment memory lpd = _createDefaultLendingPool();
        UserManager impl = UserManager(_newUserManagerImpl());
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.migrateActiveTranches(pools);
    }

    function test_migrateActiveTranches_onlyOnce() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        _upgradeAndMigrate(_migrationFor(lpd), _newUserManagerImpl());

        _upgradeAndMigrate(
            _migrationFor(lpd),
            _newUserManagerImpl(),
            true,
            abi.encodeWithSelector(Initializable.InvalidInitialization.selector)
        );
    }

    function _expectMigrationReverts(ActiveTrancheMigrationPool[] memory pools, bytes memory err) private {
        address before = _implementationOf(address(userManager));
        _upgradeAndMigrate(pools, _newUserManagerImpl(), true, err);
        assertEq(_implementationOf(address(userManager)), before, "upgrade rolled back");
    }

    function test_migrateActiveTranches_missingHolderReverts() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        address[] memory holders = pools[0].tranches[2].holders;
        address[] memory fewer = new address[](holders.length - 1);
        for (uint256 i; i < fewer.length; ++i) {
            fewer[i] = holders[i];
        }
        pools[0].tranches[2].holders = fewer;
        _expectMigrationReverts(
            pools,
            abi.encodeWithSelector(
                IUserManager.ActiveTrancheMigrationIncomplete.selector, lpd.lendingPool, lpd.tranches[2]
            )
        );
    }

    function test_migrateActiveTranches_duplicateOrUnsortedHolderReverts() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        address[] memory holders = pools[0].tranches[2].holders; // three holders, ascending
        holders[1] = holders[0]; // a duplicate standing in for a missing holder
        _expectMigrationReverts(
            pools,
            abi.encodeWithSelector(
                IUserManager.ActiveTrancheMigrationIncomplete.selector, lpd.lendingPool, lpd.tranches[2]
            )
        );

        pools = _migrationFor(lpd);
        holders = pools[0].tranches[2].holders;
        (holders[0], holders[1]) = (holders[1], holders[0]);
        _expectMigrationReverts(
            pools,
            abi.encodeWithSelector(
                IUserManager.ActiveTrancheMigrationIncomplete.selector, lpd.lendingPool, lpd.tranches[2]
            )
        );
    }

    function test_migrateActiveTranches_holderWithoutSharesReverts() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        _forceImmediateWithdrawal(
            poolManagerAccount, lpd.lendingPool, lpd.tranches[0], carol, _shares(lpd.tranches[0], carol)
        );
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        address[] memory stale = new address[](1);
        stale[0] = carol; // the snapshot still lists carol
        pools[0].tranches[0].holders = stale;
        _expectMigrationReverts(
            pools,
            abi.encodeWithSelector(
                IUserManager.ActiveTrancheMigrationHolderWithoutShares.selector, lpd.tranches[0], carol
            )
        );
    }

    /// A listed user without shares that the input omits fails the count check.
    function test_migrateActiveTranches_listedZeroShareEntryOmittedReverts() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        address mezz = lpd.tranches[1];
        _deposit(lpd, bob, 1, 100 * 10 ** 6);
        // alice stays listed with zero shares; her shares move to bob, so the holder sum still matches the supply
        uint256 aliceShares = _shares(mezz, alice);
        vm.store(mezz, keccak256(abi.encode(alice, TRANCHE_SHARES_SLOT)), 0);
        vm.store(mezz, keccak256(abi.encode(bob, TRANCHE_SHARES_SLOT)), bytes32(_shares(mezz, bob) + aliceShares));
        assertTrue(_listed(mezz, alice));
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        assertEq(pools[0].tranches[1].holders.length, 1);
        _expectMigrationReverts(
            pools,
            abi.encodeWithSelector(
                IUserManager.ActiveTrancheMigrationIncomplete.selector, lpd.lendingPool, lpd.tranches[1]
            )
        );
    }

    /// @dev Appends `user` to the tranche users array without shares, as the old deposit did for a first-time
    /// receiver whose mint rounded to zero shares.
    function _pushListedWithoutShares(address tranche, address user) private {
        uint256 n = _listedCount(tranche);
        vm.store(tranche, bytes32(_usersBase() + n), bytes32(uint256(uint160(user))));
        vm.store(tranche, keccak256(abi.encode(user, TRANCHE_INDEX_SLOT)), bytes32(n));
        vm.store(tranche, bytes32(TRANCHE_USERS_SLOT), bytes32(n + 1));
    }

    /// A listed entry without shares, given in the input, is removed by the migration, which then succeeds.
    function test_migrateActiveTranches_removesListedZeroShareEntry() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        address senior = lpd.tranches[2];
        _pushListedWithoutShares(senior, david);
        assertTrue(_listed(senior, david));
        assertEq(_shares(senior, david), 0);

        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        address[] memory holders = pools[0].tranches[2].holders;
        address[] memory entries = new address[](holders.length + 1);
        for (uint256 i; i < holders.length; ++i) {
            entries[i] = holders[i];
        }
        entries[holders.length] = david;
        pools[0].tranches[2].holders = _sorted(entries);

        vm.expectEmit(true, true, true, true, address(userManager));
        emit IUserManager.ActiveTranchesMigrated(3, 5); // the stale entry is not a holder
        _upgradeAndMigrate(pools, _newUserManagerImpl());

        assertFalse(_listed(senior, david), "stale entry removed");
        assertEq(_listedCount(senior), 3);
        assertTrue(_listed(senior, alice), "evicted holder re-listed");
        assertFalse(userManager.isUserActiveInTranche(david, senior));
        assertEq(_count(david), 0);
        assertEq(_count(alice), 2);
    }

    /// A stale listed entry does not excuse a missing holder: the sum check still reverts the upgrade.
    function test_migrateActiveTranches_zeroShareEntryWithMissingHolderReverts() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        address senior = lpd.tranches[2];
        _pushListedWithoutShares(senior, david);
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        address[] memory holders = pools[0].tranches[2].holders; // three holders
        holders[0] = david; // stands in for a real holder
        pools[0].tranches[2].holders = _sorted(holders);
        _expectMigrationReverts(
            pools,
            abi.encodeWithSelector(IUserManager.ActiveTrancheMigrationIncomplete.selector, lpd.lendingPool, senior)
        );
    }

    function test_migrateActiveTranches_trancheListMismatchReverts() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        ActiveTrancheHolders[] memory two = new ActiveTrancheHolders[](2);
        two[0] = pools[0].tranches[0];
        two[1] = pools[0].tranches[1];
        pools[0].tranches = two;
        _expectMigrationReverts(
            pools,
            abi.encodeWithSelector(IUserManager.ActiveTrancheMigrationIncomplete.selector, lpd.lendingPool, address(0))
        );

        pools = _migrationFor(lpd);
        (pools[0].tranches[0], pools[0].tranches[1]) = (pools[0].tranches[1], pools[0].tranches[0]);
        _expectMigrationReverts(
            pools,
            abi.encodeWithSelector(
                IUserManager.ActiveTrancheMigrationIncomplete.selector, lpd.lendingPool, lpd.tranches[1]
            )
        );
    }

    function test_migrateActiveTranches_unknownPoolReverts() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        pools[0].lendingPool = carol;
        _expectMigrationReverts(
            pools, abi.encodeWithSelector(ILendingPoolErrors.InvalidTranche.selector, carol, address(0))
        );
    }

    function test_migrateActiveTranches_pendingLossMintReverts() public {
        LendingPoolDeployment memory lpd = _seedLiveShape();
        _drawFunds(lpd.lendingPool, 300 * 10 ** 6);
        _reportLoss(poolFundsManagerAccount, lpd.lendingPool, 10 * 10 ** 6, false);
        address pending;
        for (uint256 t; t < 3; ++t) {
            if (ILendingPoolTranche(lpd.tranches[t]).isPendingLossMint()) pending = lpd.tranches[t];
        }
        assertTrue(pending != address(0));
        ActiveTrancheMigrationPool[] memory pools = _migrationFor(lpd);
        address before = _implementationOf(address(userManager));
        _upgradeAndMigrate(
            pools,
            _newUserManagerImpl(),
            true,
            abi.encodeWithSelector(
                ILendingPoolTrancheLoss.LossMintingInProgress.selector, ILendingPoolTranche(pending).pendingLossMintId()
            )
        );
        assertEq(_implementationOf(address(userManager)), before);
    }
}
