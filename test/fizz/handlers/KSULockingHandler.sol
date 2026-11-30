// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {vm} from "../utils/Hevm.sol";
import {Properties} from "../Properties.sol";
import {UserLock} from "../Base.sol";

/// @notice KSU locking: lock (including dust), unlock, claim ecosystem fees.
abstract contract KSULockingHandler is Properties {
    function ksu_lock(uint256 actorSeed, uint256 amount, bool longPeriod) public {
        address a = toActor(actorSeed);
        amount = clampBetween(amount, 1, 1_000_000 * 1e18);
        ksu.mint(a, amount);
        vm.prank(a);
        ksu.approve(address(ksuLocking), amount);
        bool hadNone = ksuLocking.balanceOf(a) == 0;
        vm.prank(a);
        ksuLocking.lock(amount, longPeriod ? 180 days : 30 days);
        if (hadNone && ksuLocking.balanceOf(a) > 0) rKsuSince[a] = block.timestamp;
        recordRksu(a);
    }

    function ksu_unlock(uint256 actorSeed, uint256 lockSeed, uint256 pct) public {
        address a = toActor(actorSeed);
        uint256 n;
        for (; n < 64; ++n) {
            try ksuLocking.userLock(a, n) returns (
                UserLock memory
            ) {
            // the lock exists: keep counting
            }
            catch {
                break;
            }
        }
        if (n == 0) return;
        uint256 id = lockSeed % n;
        UserLock memory l = ksuLocking.userLock(a, id);
        if (l.amount == 0) return;
        uint256 amount = l.amount * clampBetween(pct, 1, 100) / 100;
        if (amount == 0) amount = 1;
        if (block.timestamp < l.startTime + l.lockPeriod) warpTo(l.startTime + l.lockPeriod);
        vm.prank(a);
        ksuLocking.unlock(amount, id);
        recordRksu(a);
    }

    function ksu_claimFees(uint256 actorSeed) public {
        address a = toActor(actorSeed);
        vm.prank(a);
        ksuLocking.claimFees();
    }
}
