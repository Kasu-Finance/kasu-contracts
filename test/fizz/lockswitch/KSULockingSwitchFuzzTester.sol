// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

import {vm} from "../utils/Hevm.sol";
import {PropertiesAsserts} from "../utils/PropertiesAsserts.sol";
import {MockERC20Permit} from "../../shared/MockERC20Permit.sol";
import {LegacyKSULocking} from "../../shared/LegacyKSULocking.sol";

import {KasuController} from "../../../src/shared/access/KasuController.sol";
import {KSULocking} from "../../../src/locking/KSULocking.sol";
import {EmergencyWithdrawInput, ERC20PermitPayload, UserLock} from "../../../src/locking/interfaces/IKSULocking.sol";

/// @dev The lending pool registry KasuController requires: this deployment has no pools.
contract NoPoolsRegistry {
    address public immutable kasuController;

    constructor(address kasuController_) {
        kasuController = kasuController_;
    }

    function isLendingPool(address) external pure returns (bool) {
        return false;
    }
}

/**
 * @notice Stateful suite for the KSULocking token switch (stage LOCKSWITCH), Echidna/Medusa entry point; Foundry runs
 * it through `KSULockingSwitchFoundryTester`.
 *
 * The proxy starts on the implementation live before the switch (`LegacyKSULocking`). The fuzzer locks, unlocks,
 * claims, toggles fees, emits fees, withdraws by admin, pauses and moves time on that code, then at a moment it picks
 * runs the switch (`upgradeAndCall` with `migrateKsuToken`), and carries on with the same actors on the new code.
 *
 * Properties (checked after every call):
 * - SW-1 the new token held covers every current lock; before the switch none is held.
 * - SW-2 the old token held covers every legacy lock (every lock before the switch).
 * - SW-3 every address holds exactly the new token this suite accounted for: no legacy lock ever pays the new token.
 * - SW-4 the legacy rKSU total equals what the not-yet-settled actors held at the switch; unsettled actors read 0.
 * - SW-5 `totalSupply()` never reverts and equals the sum of the actors' `balanceOf`.
 * - SW-6 the USDC held covers every actor's `rewards()` (one wei of rounding per actor).
 * - SW-7 the switch never fails, whatever happened before it, paused or not.
 * Handlers assert their own outcome too (a legacy withdrawal moves only the old token, a current one only the new).
 */
contract KSULockingSwitchFuzzTester is PropertiesAsserts {
    /* ========== setup ========== */

    uint256 internal constant ACTORS = 4;
    uint256 internal constant MAX_LOCKS_PER_ACTOR = 16;
    uint256 internal constant MAX_AMOUNT = 1e24;
    uint256 internal constant MAX_FEES = 1e12;
    /// @dev A lock period with a 0 rKSU multiplier, as the old code allowed.
    uint256 internal constant ZERO_PERIOD = 1 days;
    /// @dev Storage slot of `_legacyLockCountPlusOne` (pinned by the storage-layout check).
    uint256 internal constant LEGACY_LOCK_COUNT_SLOT = 75;
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    address internal constant RECEIVER = address(0xE3E3);

    MockERC20Permit public oldKsu;
    MockERC20Permit public kasu;
    MockERC20Permit public usdc;
    KasuController public controller;
    KSULocking public locking;
    ProxyAdmin internal proxyAdmin;

    uint256[ACTORS] internal pks;
    address[ACTORS] internal actors;
    uint256[] internal periods;

    /* ========== ghost state ========== */

    bool public switched;
    mapping(address => uint256) internal lockCount;
    /// @dev Raw rKSU each actor held when the switch ran.
    mapping(address => uint256) internal rKSUAtSwitch;
    /// @dev The new token each address should hold: minted to it, minus what it locked, plus current-lock payouts.
    mapping(address => uint256) internal expectedKasu;
    bool internal switchFailed;

    constructor() payable {
        oldKsu = new MockERC20Permit("KSU", "KSU", 18);
        kasu = new MockERC20Permit("Kasu", "KASU", 18);
        usdc = new MockERC20Permit("USDC", "USDC", 6);

        controller =
            KasuController(address(new TransparentUpgradeableProxy(address(new KasuController()), address(this), "")));
        controller.initialize(address(this), address(this), address(new NoPoolsRegistry(address(controller))));

        address proxy =
            address(new TransparentUpgradeableProxy(address(new LegacyKSULocking(controller)), address(this), ""));
        proxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT)))));
        LegacyKSULocking legacy = LegacyKSULocking(proxy);
        legacy.initialize(oldKsu, usdc);
        legacy.addLockPeriod(30 days, 5_00, 0);
        legacy.addLockPeriod(180 days, 25_00, 10_00);
        legacy.addLockPeriod(720 days, 100_00, 70_00);
        legacy.addLockPeriod(ZERO_PERIOD, 0, 0);
        legacy.setCanEmitFees(address(this), true);
        legacy.setCanSetFeeRecipient(address(this), true);
        locking = KSULocking(proxy);

        periods.push(30 days);
        periods.push(180 days);
        periods.push(720 days);
        periods.push(ZERO_PERIOD);

        for (uint256 i; i < ACTORS; ++i) {
            pks[i] = 0xA11CE0 + i;
            actors[i] = vm.addr(pks[i]);
        }
    }

    /* ========== helpers ========== */

    function _bound(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        return lo + x % (hi - lo + 1);
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % ACTORS];
    }

    function _token() internal view returns (MockERC20Permit) {
        return switched ? kasu : oldKsu;
    }

    function _isLegacy(address user, uint256 id) internal view returns (bool) {
        return !switched || locking.isLegacyLock(user, id);
    }

    function _isSettled(address user) internal returns (bool) {
        bytes32 slot = keccak256(abi.encode(user, LEGACY_LOCK_COUNT_SLOT));
        return uint256(vm.load(address(locking), slot)) != 0;
    }

    /// @dev Funds `user` with `amount` of the lock token, recording any new token minted.
    function _fund(address user, uint256 amount) internal {
        MockERC20Permit token = _token();
        uint256 balance = token.balanceOf(user);
        if (balance >= amount) return;
        token.mint(user, amount - balance);
        if (switched) expectedKasu[user] += amount - balance;
    }

    function _afterLock(address user, uint256 amount, uint256 id) internal {
        lockCount[user] = id + 1;
        if (switched) expectedKasu[user] -= amount;
    }

    /// @dev A withdrawal about to be made, kept in storage so the legacy code generator stays within the stack.
    struct Withdrawal {
        address user;
        uint256 id;
        address to;
        uint256 amount;
        bool legacyLock;
        uint256 lockedBefore;
        uint256 oldBefore;
        uint256 kasuBefore;
    }

    Withdrawal internal w;

    function _prepare(address user, uint256 id, address to, uint256 amount) internal {
        w = Withdrawal({
            user: user,
            id: id,
            to: to,
            amount: amount,
            legacyLock: _isLegacy(user, id),
            lockedBefore: locking.userLock(user, id).amount,
            oldBefore: oldKsu.balanceOf(to),
            kasuBefore: kasu.balanceOf(to)
        });
    }

    /// @dev Checks one withdrawal outcome: a legacy lock moves only the old token, a current lock only the new one.
    function _checkPayout() internal {
        eq(
            w.lockedBefore - locking.userLock(w.user, w.id).amount,
            w.amount,
            "withdrawal reduces the lock by the amount"
        );
        if (w.legacyLock) {
            eq(oldKsu.balanceOf(w.to), w.oldBefore + w.amount, "legacy lock pays the old token");
            eq(kasu.balanceOf(w.to), w.kasuBefore, "legacy lock never pays the new token");
        } else {
            eq(kasu.balanceOf(w.to), w.kasuBefore + w.amount, "current lock pays the new token");
            eq(oldKsu.balanceOf(w.to), w.oldBefore, "current lock never pays the old token");
            expectedKasu[w.to] += w.amount;
        }
    }

    /* ========== handlers ========== */

    function handler_lock(uint256 actorSeed, uint256 amount, uint256 periodSeed) external {
        address user = _actor(actorSeed);
        if (lockCount[user] >= MAX_LOCKS_PER_ACTOR) return;
        amount = _bound(amount, 1, MAX_AMOUNT);
        uint256 period = periods[periodSeed % periods.length];

        _fund(user, amount);
        vm.prank(user);
        _token().approve(address(locking), amount);
        vm.prank(user);
        try locking.lock(amount, period) returns (uint256 id) {
            _afterLock(user, amount, id);
            if (switched) t(!locking.isLegacyLock(user, id), "a lock after the switch is current");
        } catch {}
    }

    function handler_lockWithPermit(uint256 actorSeed, uint256 amount, uint256 periodSeed) external {
        uint256 index = actorSeed % ACTORS;
        address user = actors[index];
        if (lockCount[user] >= MAX_LOCKS_PER_ACTOR) return;
        amount = _bound(amount, 1, MAX_AMOUNT);
        uint256 period = periods[periodSeed % periods.length];

        _fund(user, amount);
        ERC20PermitPayload memory permit = _signPermit(index, amount);
        vm.prank(user);
        try locking.lockWithPermit(amount, period, permit) returns (uint256 id) {
            _afterLock(user, amount, id);
            if (switched) t(!locking.isLegacyLock(user, id), "a permit lock after the switch is current");
        } catch {}
    }

    function _signPermit(uint256 index, uint256 amount) internal returns (ERC20PermitPayload memory permit) {
        MockERC20Permit token = _token();
        address user = actors[index];
        permit.value = amount;
        permit.deadline = block.timestamp + 1 hours;
        bytes32 structHash =
            keccak256(abi.encode(PERMIT_TYPEHASH, user, address(locking), amount, token.nonces(user), permit.deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        (permit.v, permit.r, permit.s) = vm.sign(pks[index], digest);
    }

    /// @dev Unlocks from any of the actor's locks, waiting out the lock period when needed.
    function handler_unlock(uint256 actorSeed, uint256 lockSeed, uint256 amountSeed) external {
        address user = _actor(actorSeed);
        uint256 count = lockCount[user];
        if (count == 0) return;
        _unlock(user, lockSeed % count, amountSeed);
    }

    /// @dev Unlocks from the actor's first open legacy lock (after the switch).
    function handler_unlockLegacy(uint256 actorSeed, uint256 amountSeed) external {
        if (!switched) return;
        address user = _actor(actorSeed);
        uint256 count = lockCount[user];
        for (uint256 id; id < count; ++id) {
            if (locking.isLegacyLock(user, id) && locking.userLock(user, id).amount != 0) {
                _unlock(user, id, amountSeed);
                return;
            }
        }
    }

    function _unlock(address user, uint256 id, uint256 amountSeed) internal {
        UserLock memory userLock = locking.userLock(user, id);
        if (userLock.amount == 0) return;
        uint256 unlockTime = userLock.startTime + userLock.lockPeriod;
        if (unlockTime > block.timestamp) vm.warp(unlockTime);
        uint256 amount = _bound(amountSeed, 1, userLock.amount);

        _prepare(user, id, user, amount);
        vm.prank(user);
        try locking.unlock(amount, id) {
            _checkPayout();
        } catch {}
    }

    function handler_emergencyWithdraw(uint256 actorSeed, uint256 lockSeed, uint256 amountSeed) external {
        address user = _actor(actorSeed);
        uint256 count = lockCount[user];
        if (count == 0) return;
        uint256 id = lockSeed % count;
        uint256 lockedBefore = locking.userLock(user, id).amount;
        if (lockedBefore == 0) return;
        uint256 amount = _bound(amountSeed, 1, lockedBefore);

        _prepare(user, id, RECEIVER, amount);
        EmergencyWithdrawInput[] memory input = new EmergencyWithdrawInput[](1);
        input[0] = EmergencyWithdrawInput(user, id, amount);
        try locking.emergencyWithdraw(input, RECEIVER) {
            _checkPayout();
        } catch {}
    }

    function handler_claimFees(uint256 actorSeed) external {
        address user = _actor(actorSeed);
        uint256 expected = locking.rewards(user);
        uint256 before = usdc.balanceOf(user);
        vm.prank(user);
        try locking.claimFees() returns (uint256 earned) {
            eq(earned, expected, "claim pays rewards()");
            eq(usdc.balanceOf(user), before + earned, "claim transfers the earned USDC");
            eq(locking.rewards(user), 0, "nothing left after a claim");
        } catch {}
    }

    function handler_setFees(uint256 actorSeed, bool enable) external {
        address user = _actor(actorSeed);
        uint256 rewardsBefore = locking.rewards(user);
        if (enable) {
            try locking.enableFeesForUser(user) {} catch {}
        } else {
            try locking.disableFeesForUser(user) {} catch {}
        }
        gte(locking.rewards(user), rewardsBefore, "toggling fees never loses booked rewards");
    }

    function handler_emitFees(uint256 amount) external {
        amount = _bound(amount, 1, MAX_FEES);
        usdc.mint(address(this), amount);
        usdc.approve(address(locking), amount);
        try locking.emitFees(amount) {} catch {}
        usdc.approve(address(locking), 0);
    }

    function handler_warp(uint256 secondsSeed) external {
        vm.warp(block.timestamp + _bound(secondsSeed, 1, 60 days));
    }

    function handler_togglePause() external {
        if (controller.paused()) controller.unpause();
        else controller.pause();
    }

    function handler_switch() external {
        if (switched) return;
        for (uint256 i; i < ACTORS; ++i) {
            rKSUAtSwitch[actors[i]] = locking.balanceOf(actors[i]);
        }
        KSULocking impl = new KSULocking(controller);
        try proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(locking)),
            address(impl),
            abi.encodeCall(KSULocking.migrateKsuToken, (kasu))
        ) {
            switched = true;
        } catch {
            switchFailed = true;
        }
    }

    /* ========== properties ========== */

    function _lockedSums() internal view returns (uint256 current, uint256 legacy) {
        for (uint256 i; i < ACTORS; ++i) {
            address user = actors[i];
            uint256 count = lockCount[user];
            for (uint256 id; id < count; ++id) {
                uint256 amount = locking.userLock(user, id).amount;
                if (_isLegacy(user, id)) legacy += amount;
                else current += amount;
            }
        }
    }

    /// @notice SW-1, SW-2.
    function property_SW1_SW2_tokensCoverLocks() external {
        (uint256 current, uint256 legacy) = _lockedSums();
        gte(kasu.balanceOf(address(locking)), current, "SW-1 new token held covers current locks");
        if (!switched) eq(kasu.balanceOf(address(locking)), 0, "SW-1 no new token before the switch");
        gte(oldKsu.balanceOf(address(locking)), legacy, "SW-2 old token held covers legacy locks");
    }

    /// @notice SW-3.
    function property_SW3_newTokenOnlyFromCurrentLocks() external {
        for (uint256 i; i < ACTORS; ++i) {
            eq(kasu.balanceOf(actors[i]), expectedKasu[actors[i]], "SW-3 actor holds only accounted new token");
        }
        eq(kasu.balanceOf(RECEIVER), expectedKasu[RECEIVER], "SW-3 receiver holds only accounted new token");
    }

    /// @notice SW-4.
    function property_SW4_legacySupplyIsUnsettledRKSU() external {
        if (!switched) return;
        uint256 unsettled;
        for (uint256 i; i < ACTORS; ++i) {
            address user = actors[i];
            if (_isSettled(user)) continue;
            unsettled += rKSUAtSwitch[user];
            eq(locking.balanceOf(user), 0, "SW-4 an unsettled actor reads 0 rKSU");
            eq(locking.userTotalDeposits(user), 0, "SW-4 an unsettled actor reads 0 deposits");
        }
        eq(locking.legacyRKSUSupply(), unsettled, "SW-4 legacy rKSU equals unsettled actors' rKSU");
    }

    /// @notice SW-5.
    function property_SW5_totalSupply() external {
        uint256 sum;
        for (uint256 i; i < ACTORS; ++i) {
            sum += locking.balanceOf(actors[i]);
        }
        try locking.totalSupply() returns (uint256 supply) {
            eq(supply, sum, "SW-5 totalSupply equals the actors' balances");
        } catch {
            t(false, "SW-5 totalSupply reverted");
        }
    }

    /// @notice SW-6.
    function property_SW6_usdcCoversRewards() external {
        uint256 owed;
        for (uint256 i; i < ACTORS; ++i) {
            try locking.rewards(actors[i]) returns (uint256 r) {
                owed += r;
            } catch {
                t(false, "SW-6 rewards() reverted");
            }
        }
        gte(usdc.balanceOf(address(locking)) + ACTORS, owed, "SW-6 USDC held covers rewards");
    }

    /// @notice SW-7.
    function property_SW7_switchNeverFails() external {
        t(!switchFailed, "SW-7 the switch failed");
    }
}
