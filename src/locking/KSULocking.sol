// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";
import "@openzeppelin/contracts/utils/structs/Checkpoints.sol";
import "./interfaces/IKSULocking.sol";
import "./interfaces/IKSULockBonus.sol";
import "../shared/access/KasuAccessControllable.sol";
import "./rKSU.sol";
import "../core/Constants.sol";
import "../shared/AddressLib.sol";

/**
 * @title KSULocking contract
 * @notice Contract to lock KSU tokens for a period of time and earn rewards.
 * @dev KSU Lockers earn instant bonus rewards in KSU tokens until initial bonus tokens are depleted.
 * When locking users receive non-transferable rKSU tokens.
 * Generally the longer the lock period the more rKSU tokens are minted to the KSU Locker.
 * Users get emitted collected platform fees in USDC based on how much rKSU they hold.
 * rKSU holders can claim their USDC rewards at any time.
 * If the KSU Locker is also a Liquidity Provider, their rKSU balance is used to calculate their loyalty level.
 *
 * Ecosystem fee eligibility (fee shares):
 * - A lock earns fees only if it minted at least `MIN_FEE_LOCK_RKSU` rKSU. Its fee shares equal its rKSU.
 * - A lock's fee shares become active at the first day boundary at least `FEE_WARMUP_PERIOD` after the lock,
 *   so a lock made just before a fee emission does not share it. Until then they are "warming".
 * - Shares maturing on the same day are kept in one day bucket; every mutative call first activates the
 *   buckets of the days that passed (at most `MAX_ACTIVATION_DAYS` per call, so gas stays bounded).
 * - Fees are distributed only when the active fee shares are at least `MIN_FEE_LOCK_RKSU` at the emission
 *   (`canDistributeFees`, REFIX-4). `FeeManager` checks the same rule before it sends the ecosystem share and
 *   otherwise keeps it as a protocol fee (the pre-batch behaviour when nobody was eligible); `emitFees` reverts
 *   `NoEligibleFeeRecipients` otherwise. So fees only ever reach fee shares that were active when they were emitted:
 *   nothing is held for a later lock, and a warming or dust lock cannot redirect the ecosystem share.
 * - `eligibleRKSUForFees` is the total fee shares (active and warming) of fee-enabled users.
 * Rewards round down and reward debt rounds up, so the claims never exceed the fees received.
 *
 * Token switch (`migrateKsuToken`):
 * - Every lock opened before the switch is a legacy lock. It is paid out only in the token it was opened with
 *   (`legacyKsuToken`), never in the current token, by its owner (`unlock`, after its period) or by the admin
 *   (`emergencyWithdraw`).
 * - rKSU minted before the switch counts for nothing: `balanceOf`, `totalSupply` and `rKSUBalanceAt` leave it out, and
 *   it earns no fee share. A user's legacy state is cleared lazily, by the user's first call after the switch (no
 *   iteration over users or locks): the legacy rKSU is burned, the legacy locked total is cleared, the number of legacy
 *   locks is recorded, and USDC fees accrued before the switch are booked so they stay claimable.
 */
contract KSULocking is IKSULocking, rKSU, KasuAccessControllable {
    using SafeERC20 for IERC20;
    using SafeERC20 for ERC20Permit;
    using Checkpoints for Checkpoints.Trace208;

    /// @dev USDC rewards precision multiplier.
    uint256 private constant REWARDS_PRECISION = 1e24;

    /// @notice Smallest rKSU amount a lock must mint to earn ecosystem fees (1 rKSU).
    uint256 public constant MIN_FEE_LOCK_RKSU = 1e18;

    /// @notice Minimum age of a lock before its fee shares take part in a fee emission (one epoch).
    uint256 public constant FEE_WARMUP_PERIOD = 7 days;

    /// @notice Largest number of days activated in one call.
    uint256 public constant MAX_ACTIVATION_DAYS = 90;

    /// @dev KSU token address.
    ERC20Permit private _ksuToken;

    /// @dev USDC token address.
    IERC20 private _feeToken;

    /// @dev Ksu bonus tokens address.
    address private _ksuBonusTokens;

    /// @notice Can address emit fees.
    mapping(address feeEmitter => bool canEmitFees) public canAddressEmitFees;

    /// @dev User total locked amount in the current token (`userTotalDeposits`).
    /// @custom:oz-renamed-from userTotalDeposits
    mapping(address user => uint256 totalKsuLocked) private _userTotalDeposits;

    /// @dev User lock details
    mapping(address locker => UserLock[] userLocks) private _userLocks;

    /// @dev Lock period details
    mapping(uint256 lockPeriod => LockPeriodDetails lockDetails) private _lockDetails;

    // Global reward attributes
    /// @dev Accumulated rewards per share.
    uint256 private _accumulatedRewardsPerShare;
    /// @dev User rewards.
    mapping(address => uint256) private _rewards;
    /// @dev User reward debt.
    mapping(address => uint256) private _rewardDebt;

    /// @notice Amount of rKSU eligible for receiving emitted fees.
    uint256 public eligibleRKSUForFees;

    /// @notice Can enable or disable address to receive fees.
    mapping(address feeRecipientSetter => bool canSet) public canSetFeeRecipient;

    /// @notice Returns true if user is eligible to receive fees.
    mapping(address user => bool isEnabled) public isFeeRecipientEnabled;

    /// @notice Active fee shares of fee-enabled users. Denominator of the fee index.
    uint256 public activeFeeShares;

    /// @notice Last day (timestamp / 1 days) whose maturing fee shares were activated.
    uint256 public lastActivatedDay;

    /// @dev Fee shares of fee-enabled users that mature on a day.
    mapping(uint256 day => uint256 feeShares) private _maturingFeeShares;

    /// @dev Fee index at the time a day's maturing fee shares were activated.
    mapping(uint256 day => uint256 accumulatedRewardsPerShare) private _accumulatedRewardsPerShareAtDay;

    /// @dev User active fee shares.
    mapping(address user => uint256 feeShares) private _userActiveFeeShares;

    /// @dev User warming maturity days, ascending.
    mapping(address user => uint256[] days_) private _userWarmingDays;

    /// @dev User warming fee shares per maturity day.
    mapping(address user => mapping(uint256 day => uint256 feeShares)) private _userWarmingFeeShares;

    /// @dev Fee shares of a user lock.
    mapping(address user => mapping(uint256 userLockId => uint256 feeShares)) private _lockFeeShares;

    /// @dev rKSU balance history per user, keyed by timestamp (REFIX-5): the loyalty level of an epoch reads the
    /// balance held before the epoch's clearing window, so one stake cannot be counted for two addresses. A user's
    /// first entry (key 0) is the balance held before the first change after this upgrade. Appended after all
    /// existing state variables: storage layout is append-only.
    mapping(address user => Checkpoints.Trace208) private _rKSUCheckpoints;

    /// @dev Token of the locks opened before the token switch; zero if no switch happened.
    ERC20Permit private _legacyKsuToken;

    /// @dev rKSU minted before the token switch and not burned yet. Left out of `totalSupply`.
    uint256 private _legacyRKSUSupply;

    /// @dev Fee index at the token switch; USDC fees accrued on rKSU held before the switch are settled at it.
    uint256 private _legacyAccumulatedRewardsPerShare;

    /// @dev 0: the user's legacy state is not cleared yet. Otherwise 1 + the number of the user's locks opened before
    /// the token switch (lock ids below that number are legacy locks).
    mapping(address user => uint256 legacyLockCountPlusOne) private _legacyLockCountPlusOne;

    /* ========== CONSTRUCTOR ========== */

    /**
     * @notice Constructor.
     * @param controller_ Kasu controller address.
     */
    constructor(IKasuController controller_) KasuAccessControllable(controller_) {}

    /* ========== INITIALIZER ========== */

    /**
     * @notice Initializes the KSULocking contract.
     * @param ksuToken_ KSU token address.
     * @param feeToken_ USDC token address.
     */
    function initialize(ERC20Permit ksuToken_, IERC20 feeToken_) external initializer {
        AddressLib.checkIfZero(address(ksuToken_));
        AddressLib.checkIfZero(address(feeToken_));

        __rKSU__init();
        _ksuToken = ksuToken_;
        _feeToken = feeToken_;
        lastActivatedDay = block.timestamp / 1 days;
    }

    /**
     * @notice One-time switch of the KSU token on a live proxy that ran the implementation before fee shares.
     * @dev Only the proxy admin, which means only through `ProxyAdmin.upgradeAndCall` (a transparent proxy never
     * forwards a call from its admin). Constant cost, whatever locks exist: nothing is iterated and no lock has to be
     * closed first. Every lock open now becomes a legacy lock, paid out only in the old token; all rKSU existing now
     * stops counting (see the contract notes). The old fee eligibility total is reset: no fee share exists yet (the
     * previous implementation had none), so fees emitted from now on reach only locks opened in the new token.
     * Reverts if the proxy ever ran this implementation before (`lastActivatedDay` set): only then are all locks
     * known to be without fee shares and balance history. The old-token balance and the pause state are not checked;
     * nobody outside can make this call fail.
     * Also starts the fee-share day clock.
     * @param newKsuToken_ New KSU token address.
     */
    function migrateKsuToken(ERC20Permit newKsuToken_) external reinitializer(2) {
        if (msg.sender != ERC1967Utils.getAdmin()) {
            revert OnlyProxyAdmin(msg.sender);
        }

        AddressLib.checkIfZero(address(newKsuToken_));

        ERC20Permit oldKsuToken = _ksuToken;
        if (address(newKsuToken_) == address(oldKsuToken) || lastActivatedDay != 0) {
            revert KsuTokenMigrationNotAllowed();
        }

        _legacyKsuToken = oldKsuToken;
        _legacyRKSUSupply = super.totalSupply();
        _legacyAccumulatedRewardsPerShare = _accumulatedRewardsPerShare;
        eligibleRKSUForFees = 0;

        _ksuToken = newKsuToken_;
        lastActivatedDay = block.timestamp / 1 days;

        emit KsuTokenMigrated(address(oldKsuToken), address(newKsuToken_));
    }

    /* ========== EXTERNAL VIEW FUNCTIONS ========== */

    /**
     * @notice Returns lock details for a specific lock period.
     * @param lockPeriod Lock period in seconds.
     * @return LockPeriodDetails Lock period details.
     */
    function lockDetails(uint256 lockPeriod) external view returns (LockPeriodDetails memory) {
        return _lockDetails[lockPeriod];
    }

    /**
     * @notice Returns user lock details for a specific lock id.
     * @param user User address.
     * @param userLockId User lock id.
     * @return UserLock User lock details.
     */
    function userLock(address user, uint256 userLockId) external view returns (UserLock memory) {
        return _userLocks[user][userLockId];
    }

    /**
     * @notice Returns user's pending USDC reward amount.
     * @param user User address.
     * @return User's pending USDC reward amount.
     */
    function rewards(address user) external view returns (uint256) {
        return _rewards[user] + _legacyFees(user) + _userRewards(user);
    }

    /**
     * @notice Returns the KSU token address.
     * @return KSU token address.
     */
    function ksuToken() external view returns (address) {
        return address(_ksuToken);
    }

    /**
     * @notice Returns the token of the locks opened before the token switch (zero if no switch happened).
     * @return Legacy KSU token address.
     */
    function legacyKsuToken() external view returns (address) {
        return address(_legacyKsuToken);
    }

    /**
     * @notice Returns the rKSU minted before the token switch that is not burned yet. It counts for nothing.
     * @return Legacy rKSU amount.
     */
    function legacyRKSUSupply() external view returns (uint256) {
        return _legacyRKSUSupply;
    }

    /**
     * @notice Returns true if the lock was opened before the token switch (paid out only in `legacyKsuToken`).
     * @param user User address.
     * @param userLockId User lock id.
     * @return True for a legacy lock.
     */
    function isLegacyLock(address user, uint256 userLockId) external view returns (bool) {
        return _isLegacyLock(user, userLockId);
    }

    /**
     * @notice Returns the user's total locked amount in the current token (legacy locks excluded).
     * @param user User address.
     * @return Total locked amount.
     */
    function userTotalDeposits(address user) external view returns (uint256) {
        if (_hasUnsettledLegacy(user)) return 0;
        return _userTotalDeposits[user];
    }

    /**
     * @notice rKSU balance. rKSU minted before the token switch is left out.
     * @param account User address.
     * @return rKSU balance.
     */
    function balanceOf(address account) public view override(IERC20, ERC20Upgradeable) returns (uint256) {
        if (_hasUnsettledLegacy(account)) return 0;
        return super.balanceOf(account);
    }

    /**
     * @notice rKSU total supply. rKSU minted before the token switch is left out.
     * @return rKSU total supply.
     */
    function totalSupply() public view override(IERC20, ERC20Upgradeable) returns (uint256) {
        return super.totalSupply() - _legacyRKSUSupply;
    }

    /**
     * @notice Returns the rKSU balance the user held at the end of `timestamp`.
     * @dev Exact for any time after this implementation's upgrade, and for earlier times as long as the user's
     * balance has not changed since (rKSU only changes on lock, unlock and emergency withdrawal, all recorded here).
     * @param user The user address.
     * @param timestamp The point in time.
     * @return The rKSU balance at that time.
     */
    function rKSUBalanceAt(address user, uint256 timestamp) external view returns (uint256) {
        Checkpoints.Trace208 storage history = _rKSUCheckpoints[user];
        if (timestamp >= block.timestamp || history.length() == 0) return balanceOf(user);
        return history.upperLookupRecent(SafeCast.toUint48(timestamp));
    }

    /**
     * @notice Returns user fee shares.
     * @param user User address.
     * @return active Active fee shares (as of the last activated day).
     * @return warming Fee shares that are not active yet.
     */
    function userFeeShares(address user) external view returns (uint256 active, uint256 warming) {
        active = _userActiveFeeShares[user];
        uint256[] storage days_ = _userWarmingDays[user];
        uint256 lastDay = lastActivatedDay;
        for (uint256 i; i < days_.length; ++i) {
            uint256 shares = _userWarmingFeeShares[user][days_[i]];
            if (days_[i] <= lastDay) {
                active += shares;
            } else {
                warming += shares;
            }
        }
    }

    /**
     * @notice Returns the fee shares of a user lock.
     * @param user User address.
     * @param userLockId User lock id.
     * @return Fee shares of the lock.
     */
    function lockFeeShares(address user, uint256 userLockId) external view returns (uint256) {
        return _lockFeeShares[user][userLockId];
    }

    /* ========== EXTERNAL MUTATIVE FUNCTIONS ========== */

    /**
     * @notice Sets the KSU Bonus Tokens contract address.
     * @param ksuBonusTokens_ KSU Bonus Tokens contract address.
     */
    function setKSULockBonus(address ksuBonusTokens_) external onlyAdmin {
        AddressLib.checkIfZero(ksuBonusTokens_);
        _ksuBonusTokens = ksuBonusTokens_;
    }

    /**
     * @notice Allow or disallow an address to emit fees.
     * @param feeEmitter Address to set.
     * @param canEmit Boolean True if address can emit fees, False otherwise.
     */
    function setCanEmitFees(address feeEmitter, bool canEmit) external onlyAdmin {
        AddressLib.checkIfZero(feeEmitter);
        canAddressEmitFees[feeEmitter] = canEmit;

        emit CanEmitFessSet(feeEmitter, canEmit);
    }

    function setCanSetFeeRecipient(address feeRecipientSetter, bool canSet) external onlyAdmin {
        AddressLib.checkIfZero(feeRecipientSetter);
        canSetFeeRecipient[feeRecipientSetter] = canSet;

        emit CanSetFeeRecipientSet(feeRecipientSetter, canSet);
    }

    /**
     * @notice Add period lock details.
     * @param lockPeriod Lock period in seconds.
     * @param rKSUMultiplier rKSU multiplier for the lock period.
     */
    function addLockPeriod(uint256 lockPeriod, uint256 rKSUMultiplier, uint256 ksuBonusMultiplier) external onlyAdmin {
        if (_lockDetails[lockPeriod].isActive) {
            revert LockPeriodAlreadyExists(lockPeriod);
        }

        _lockDetails[lockPeriod] = LockPeriodDetails(rKSUMultiplier, ksuBonusMultiplier, true);
        emit LockPeriodAdded(lockPeriod, rKSUMultiplier, ksuBonusMultiplier);
    }

    /**
     * @notice Lock KSU token for a period of time.
     * @dev User must approve KSU token before calling this function.
     * @param amount KSU token amount to lock.
     * @param lockPeriod Lock period to lock to.
     * @return userLockId Id of the lock.
     */
    function lock(uint256 amount, uint256 lockPeriod) external whenNotPaused returns (uint256 userLockId) {
        return _lock(amount, lockPeriod);
    }

    /**
     * @notice Lock KSU token for a period of time with signed KSU allowance.
     * @param amount KSU token amount to lock.
     * @param lockPeriod Lock period to lock to.
     * @param ksuPermit KSU token permit payload.
     * @return userLockId Id of the lock.
     */
    function lockWithPermit(uint256 amount, uint256 lockPeriod, ERC20PermitPayload calldata ksuPermit)
        external
        whenNotPaused
        returns (uint256)
    {
        // The permit can be submitted by anyone first (front-run); then it reverts here and the allowance it set
        // is used. If no allowance exists the transfer in `_lock` reverts.
        try IERC20Permit(address(_ksuToken))
            .permit(
                msg.sender, address(this), ksuPermit.value, ksuPermit.deadline, ksuPermit.v, ksuPermit.r, ksuPermit.s
            ) {}
            catch {}

        return _lock(amount, lockPeriod);
    }

    /**
     * @notice Unlock KSU tokens.
     * @dev Locking period must be over.
     * @param unlockAmount KSU token amount to unlock.
     * @param userLockId lock id to unlock from.
     */
    function unlock(uint256 unlockAmount, uint256 userLockId) external whenNotPaused {
        // check if lock is unlocked
        UserLock storage userLock_ = _userLocks[msg.sender][userLockId];

        uint256 unlockTime = userLock_.startTime + userLock_.lockPeriod;

        if (unlockTime > block.timestamp) {
            revert DepositLocked(userLockId);
        }

        uint256 rKSUBurned = _withdrawUserLockId(msg.sender, userLockId, unlockAmount, msg.sender);

        // emit event
        emit UserUnlocked(msg.sender, userLockId, unlockAmount, rKSUBurned);
    }

    /**
     * @notice Called by user to claim all his accrued USDC fees.
     * @return earned User's claimed USDC reward amount.
     */
    function claimFees() external whenNotPaused returns (uint256 earned) {
        _settleLegacy(msg.sender);
        _activateMaturedFeeShares();
        _updateUserRewards(msg.sender);

        earned = _rewards[msg.sender];

        _rewards[msg.sender] = 0;

        _updateUserRewardDebt(msg.sender);

        _feeToken.safeTransfer(msg.sender, earned);

        emit FeesClaimed(msg.sender, earned);
    }

    /**
     * @notice Called by admin in case of emergency to unlock and claim KSU tokens from users.
     * @param emergencyWithdrawInput Emergency withdraw input array.
     * @param receiver Receiver of SKU tokens address.
     */
    function emergencyWithdraw(EmergencyWithdrawInput[] calldata emergencyWithdrawInput, address receiver)
        external
        onlyAdmin
    {
        for (uint256 i = 0; i < emergencyWithdrawInput.length; ++i) {
            _emergencyWithdraw(
                emergencyWithdrawInput[i].user,
                emergencyWithdrawInput[i].lockId,
                emergencyWithdrawInput[i].withdrawAmount,
                receiver
            );
        }
    }

    /**
     * @notice Emitting USDC fees to the locking contracts.
     * @dev Only fee emitter can call this function.
     * Caller must approve USDC token before calling this function.
     * @param amount amount of fees to emit.
     */
    function emitFees(uint256 amount) external whenNotPaused {
        if (!canAddressEmitFees[msg.sender]) {
            revert AddressCannotEmitFees(msg.sender);
        }

        _activateMaturedFeeShares();

        // only fee shares active now take part (REFIX-4): the same rule FeeManager checks before sending
        if (!_canDistributeFees()) {
            revert NoEligibleFeeRecipients();
        }

        _feeToken.safeTransferFrom(msg.sender, address(this), amount);

        // update reward details
        _updatePoolRewards(amount);

        // emit event
        emit FeesEmitted(msg.sender, amount);
    }

    /**
     * @notice Activates the fee shares that matured since the last activated day.
     * @dev Every mutative call does this; this function lets anyone catch up after a long idle period.
     */
    function activateMaturedFeeShares() external {
        _activateMaturedFeeShares();
    }

    /**
     * @notice Returns true if fees emitted now are distributed: the active fee shares are at least
     * `MIN_FEE_LOCK_RKSU`. Exact after `activateMaturedFeeShares` in the same transaction (FeeManager calls both).
     * Warming shares never count.
     */
    function canDistributeFees() external view returns (bool) {
        return _canDistributeFees();
    }

    function _canDistributeFees() private view returns (bool) {
        return activeFeeShares >= MIN_FEE_LOCK_RKSU;
    }

    function enableFeesForUser(address user) external verifyFeeRecipientSetter {
        if (!isFeeRecipientEnabled[user]) {
            _settleLegacy(user);
            _activateMaturedFeeShares();
            // move the user's matured shares to active (no rewards accrue while disabled)
            _updateUserRewards(user);

            isFeeRecipientEnabled[user] = true;

            uint256 activeShares = _userActiveFeeShares[user];
            uint256 warmingShares = _addWarmingToBuckets(user, true);
            activeFeeShares += activeShares;
            eligibleRKSUForFees += activeShares + warmingShares;

            // update user reward debt
            _updateUserRewardDebt(user);

            emit FeesEnabledForUser(user);
        }
    }

    function disableFeesForUser(address user) external verifyFeeRecipientSetter {
        if (isFeeRecipientEnabled[user]) {
            // settled while still enabled: fees accrued before the token switch are booked
            _settleLegacy(user);
            _activateMaturedFeeShares();
            // calculate current user rewards
            _updateUserRewards(user);

            isFeeRecipientEnabled[user] = false;

            uint256 activeShares = _userActiveFeeShares[user];
            uint256 warmingShares = _addWarmingToBuckets(user, false);
            activeFeeShares -= activeShares;
            eligibleRKSUForFees -= activeShares + warmingShares;

            // update user reward debt
            _rewardDebt[user] = 0;

            emit FeesDisabledForUser(user);
        }
    }

    /* ========== INTERNAL VIEW FUNCTIONS ========== */

    /// @dev Rewards accrued since the last update: active shares against the reward debt, plus warming shares
    /// whose day was activated, from the fee index at their activation. Rounds down.
    function _userRewards(address user) private view returns (uint256 earned) {
        if (!isFeeRecipientEnabled[user]) {
            return 0;
        }

        uint256 accumulated = _accumulatedRewardsPerShare;
        uint256 accrued = _userActiveFeeShares[user] * accumulated / REWARDS_PRECISION;
        uint256 debt = _rewardDebt[user];
        if (accrued > debt) {
            earned = accrued - debt;
        }

        uint256[] storage days_ = _userWarmingDays[user];
        uint256 lastDay = lastActivatedDay;
        for (uint256 i; i < days_.length && days_[i] <= lastDay; ++i) {
            earned += _userWarmingFeeShares[user][days_[i]] * (accumulated - _accumulatedRewardsPerShareAtDay[days_[i]])
            / REWARDS_PRECISION;
        }
    }

    /// @dev True if the user has state from before the token switch that is not cleared yet.
    function _hasUnsettledLegacy(address user) private view returns (bool) {
        return address(_legacyKsuToken) != address(0) && _legacyLockCountPlusOne[user] == 0;
    }

    /// @dev True if the lock was opened before the token switch. A user not settled yet has only such locks.
    function _isLegacyLock(address user, uint256 userLockId) private view returns (bool) {
        if (address(_legacyKsuToken) == address(0)) return false;
        uint256 countPlusOne = _legacyLockCountPlusOne[user];
        return countPlusOne == 0 ? userLockId < _userLocks[user].length : userLockId < countPlusOne - 1;
    }

    /// @dev USDC fees accrued before the token switch on the rKSU held then, not booked yet (old formula, at the
    /// fee index of the switch). Zero once the user is settled.
    function _legacyFees(address user) private view returns (uint256) {
        if (!_hasUnsettledLegacy(user) || !isFeeRecipientEnabled[user]) return 0;
        uint256 accrued = super.balanceOf(user) * _legacyAccumulatedRewardsPerShare / REWARDS_PRECISION;
        uint256 debt = _rewardDebt[user];
        return accrued > debt ? accrued - debt : 0;
    }

    /// @dev First day on which fee shares of a lock started at `startTime` are active.
    function _maturityDay(uint256 startTime) private pure returns (uint256) {
        return Math.ceilDiv(startTime + FEE_WARMUP_PERIOD, 1 days);
    }

    function _verifyFeeRecipientSetter(address setter) private view {
        if (!canSetFeeRecipient[setter]) {
            revert AddressCannotSetFeeRecipient(setter);
        }
    }

    /* ========== INTERNAL MUTATIVE FUNCTIONS ========== */

    /// @dev Records every rKSU balance change (mint on lock, burn on unlock and emergency withdrawal; rKSU does not
    /// transfer) in the user's balance history (REFIX-5).
    /// Every caller settles the user's legacy state first, so the balances recorded here never include legacy rKSU.
    function _update(address from, address to, uint256 value) internal override {
        uint256 fromBefore = from == address(0) ? 0 : super.balanceOf(from);
        uint256 toBefore = to == address(0) ? 0 : super.balanceOf(to);
        super._update(from, to, value);
        if (from != address(0)) _checkpointRKSU(from, fromBefore, super.balanceOf(from));
        if (to != address(0)) _checkpointRKSU(to, toBefore, super.balanceOf(to));
    }

    /**
     * @dev Clears the user's state from before the token switch, once, on the user's first call after it: books the
     * USDC fees accrued before the switch, burns the legacy rKSU (outside the balance history, which never held it)
     * and the legacy locked total, and records how many locks are legacy locks. No-op without a switch or once done.
     */
    function _settleLegacy(address user) private {
        if (!_hasUnsettledLegacy(user)) return;

        uint256 legacyLocks = _userLocks[user].length;
        uint256 legacyRKSU = super.balanceOf(user);
        uint256 legacyFees = _legacyFees(user);

        _legacyLockCountPlusOne[user] = legacyLocks + 1;
        _rewards[user] += legacyFees;
        _rewardDebt[user] = 0;
        _userTotalDeposits[user] = 0;
        if (legacyRKSU != 0) {
            _legacyRKSUSupply -= legacyRKSU;
            ERC20Upgradeable._update(user, address(0), legacyRKSU);
        }

        if (legacyLocks != 0 || legacyRKSU != 0 || legacyFees != 0) {
            emit LegacyStateSettled(user, legacyLocks, legacyRKSU, legacyFees);
        }
    }

    function _checkpointRKSU(address user, uint256 balanceBefore, uint256 balanceAfter) private {
        Checkpoints.Trace208 storage history = _rKSUCheckpoints[user];
        // the first change after the upgrade also records the balance held before it, for all earlier times
        if (history.length() == 0) history.push(0, SafeCast.toUint208(balanceBefore));
        history.push(SafeCast.toUint48(block.timestamp), SafeCast.toUint208(balanceAfter));
    }

    /**
     * @dev Activates the day buckets of fee shares that matured, up to today or `MAX_ACTIVATION_DAYS` days.
     * Records the fee index of each activated non-empty day so that users can settle lazily.
     */
    function _activateMaturedFeeShares() private {
        uint256 lastDay = lastActivatedDay;
        uint256 today = block.timestamp / 1 days;
        if (today <= lastDay) {
            return;
        }

        uint256 endDay = today;
        if (endDay > lastDay + MAX_ACTIVATION_DAYS) {
            endDay = lastDay + MAX_ACTIVATION_DAYS;
        }

        uint256 accumulated = _accumulatedRewardsPerShare;
        uint256 activated;
        for (uint256 day = lastDay + 1; day <= endDay; ++day) {
            uint256 shares = _maturingFeeShares[day];
            if (shares > 0) {
                activated += shares;
                _accumulatedRewardsPerShareAtDay[day] = accumulated;
                delete _maturingFeeShares[day];
            }
        }

        activeFeeShares += activated;
        lastActivatedDay = endDay;
    }

    /**
     * @dev Adds (enable) or removes (disable) the user's warming shares to or from the day buckets.
     * Called after `_updateUserRewards`, so every remaining warming day is after `lastActivatedDay`.
     */
    function _addWarmingToBuckets(address user, bool add) private returns (uint256 warmingShares) {
        uint256[] storage days_ = _userWarmingDays[user];
        for (uint256 i; i < days_.length; ++i) {
            uint256 day = days_[i];
            uint256 shares = _userWarmingFeeShares[user][day];
            if (add) {
                _maturingFeeShares[day] += shares;
            } else {
                _maturingFeeShares[day] -= shares;
            }
            warmingShares += shares;
        }
    }

    /// @dev Adds fee shares of a new lock to the user's warming shares.
    function _addLockFeeShares(address user, uint256 feeShares) private {
        uint256 day = _maturityDay(block.timestamp);

        uint256[] storage days_ = _userWarmingDays[user];
        uint256 length = days_.length;
        if (length == 0 || days_[length - 1] != day) {
            days_.push(day);
        }
        _userWarmingFeeShares[user][day] += feeShares;

        if (isFeeRecipientEnabled[user]) {
            _maturingFeeShares[day] += feeShares;
            eligibleRKSUForFees += feeShares;
        }
    }

    /// @dev Removes fee shares of an existing lock, from active or warming shares depending on its maturity.
    function _removeLockFeeShares(address user, uint256 lockStartTime, uint256 feeShares) private {
        bool isEnabled = isFeeRecipientEnabled[user];
        uint256 day = _maturityDay(lockStartTime);

        if (day <= lastActivatedDay) {
            _userActiveFeeShares[user] -= feeShares;
            if (isEnabled) {
                activeFeeShares -= feeShares;
            }
        } else {
            _userWarmingFeeShares[user][day] -= feeShares;
            if (isEnabled) {
                _maturingFeeShares[day] -= feeShares;
            }
        }

        if (isEnabled) {
            eligibleRKSUForFees -= feeShares;
        }
    }

    function _emergencyWithdraw(address user, uint256 userLockId, uint256 withdrawAmount, address receiver) internal {
        uint256 rKSUBurned = _withdrawUserLockId(user, userLockId, withdrawAmount, receiver);

        emit EmergencyWithdraw(user, userLockId, withdrawAmount, rKSUBurned, receiver);
    }

    function _withdrawUserLockId(address user, uint256 userLockId, uint256 withdrawAmount, address transferTo)
        internal
        returns (uint256)
    {
        _settleLegacy(user);

        // check if lock exists
        UserLock storage userLock_ = _userLocks[user][userLockId];

        if (userLock_.amount == 0) {
            revert InvalidUserDeposit(userLockId);
        }

        if (withdrawAmount == 0) {
            revert UnlockAmountShouldBeMoreThanZero();
        }

        if (userLock_.amount < withdrawAmount) {
            revert UserUnlockAmountTooHigh(userLockId, userLock_.amount, withdrawAmount);
        }

        // a lock from before the token switch: its rKSU and locked total were cleared at settlement and it has no fee
        // shares; it pays out only in the token it was opened with
        if (_isLegacyLock(user, userLockId)) {
            userLock_.amount -= withdrawAmount;
            _legacyKsuToken.safeTransfer(transferTo, withdrawAmount);
            emit LegacyLockWithdrawn(user, userLockId, address(_legacyKsuToken), withdrawAmount, transferTo);
            return 0;
        }

        // calculate current user rewards
        _activateMaturedFeeShares();
        _updateUserRewards(user);

        // burn rKSU
        uint256 amountRemaining = userLock_.amount - withdrawAmount;
        uint256 rKSURemaining = amountRemaining * userLock_.rKSUMultiplier / FULL_PERCENT;
        uint256 rKSUBurned = userLock_.rKSUAmount - rKSURemaining;
        _burn(user, rKSUBurned);

        // reduce the lock fee shares with its rKSU
        uint256 feeShares = _lockFeeShares[user][userLockId];
        if (feeShares > rKSURemaining) {
            _lockFeeShares[user][userLockId] = rKSURemaining;
            _removeLockFeeShares(user, userLock_.startTime, feeShares - rKSURemaining);
        }

        // update reward details
        userLock_.amount = amountRemaining;
        userLock_.rKSUAmount = rKSURemaining;
        _userTotalDeposits[user] -= withdrawAmount;

        // update user reward debt
        _updateUserRewardDebt(user);

        // transfer KSU token to receiver
        _ksuToken.safeTransfer(transferTo, withdrawAmount);

        return rKSUBurned;
    }

    function _lock(uint256 amount, uint256 lockPeriod) private returns (uint256 userLockId) {
        if (!_lockDetails[lockPeriod].isActive) {
            revert LockPeriodNotSupported(lockPeriod);
        }

        if (amount == 0) {
            revert LockAmountShouldBeMoreThanZero();
        }

        // clear the user's state from before the token switch first: the new lock is never a legacy lock
        _settleLegacy(msg.sender);

        // transfer KSU token from user
        _ksuToken.safeTransferFrom(msg.sender, address(this), amount);

        // calculate current user rewards
        _activateMaturedFeeShares();
        _updateUserRewards(msg.sender);

        // transfer bonus KSU token to user
        uint256 ksuBonusMultiplier = _lockDetails[lockPeriod].ksuBonusMultiplier;
        uint256 ksuCalculatedBonusAmount = amount * ksuBonusMultiplier / FULL_PERCENT;
        uint256 ksuBonusAmount = _bonusKSU(ksuCalculatedBonusAmount);
        uint256 lockAmount = amount + ksuBonusAmount;

        // mint rKSU
        uint256 rKSUMultiplier = _lockDetails[lockPeriod].rKSUMultiplier;
        uint256 rKSUAmount = lockAmount * rKSUMultiplier / FULL_PERCENT;
        _mint(msg.sender, rKSUAmount);

        // add user lock details
        userLockId = _userLocks[msg.sender].length;
        _userLocks[msg.sender].push(UserLock(lockAmount, rKSUAmount, rKSUMultiplier, block.timestamp, lockPeriod));
        _userTotalDeposits[msg.sender] += lockAmount;

        // a lock below the minimum size earns no fees
        if (rKSUAmount >= MIN_FEE_LOCK_RKSU) {
            _lockFeeShares[msg.sender][userLockId] = rKSUAmount;
            _addLockFeeShares(msg.sender, rKSUAmount);
        }

        // update user reward debt
        _updateUserRewardDebt(msg.sender);

        // emit event
        emit UserLocked(msg.sender, userLockId, lockPeriod, amount, ksuBonusAmount, rKSUAmount);
    }

    /**
     * @dev Adds the new fees to the fee index of the fee shares active now. Only called after `_canDistributeFees`,
     * so the active fee shares are at least the minimum.
     */
    function _updatePoolRewards(uint256 newRewards) private {
        _accumulatedRewardsPerShare += newRewards * REWARDS_PRECISION / activeFeeShares;
    }

    /**
     * @dev Adds the rewards accrued since the last update and moves the warming shares of activated days to the
     * active shares. Sets the reward debt for the new active shares. Call `_activateMaturedFeeShares` first.
     */
    function _updateUserRewards(address user) private {
        _rewards[user] += _userRewards(user);

        uint256[] storage days_ = _userWarmingDays[user];
        uint256 length = days_.length;
        uint256 lastDay = lastActivatedDay;
        uint256 matured;
        uint256 count;
        for (; count < length && days_[count] <= lastDay; ++count) {
            matured += _userWarmingFeeShares[user][days_[count]];
            delete _userWarmingFeeShares[user][days_[count]];
        }

        if (count > 0) {
            // keep the days that are still warming, in order
            for (uint256 i = count; i < length; ++i) {
                days_[i - count] = days_[i];
            }
            for (uint256 i; i < count; ++i) {
                days_.pop();
            }
            _userActiveFeeShares[user] += matured;
        }

        _updateUserRewardDebt(user);
    }

    /// @dev Reward debt rounds up, so that accrued rewards (rounded down) never exceed the fees received.
    function _updateUserRewardDebt(address user) private {
        if (isFeeRecipientEnabled[user]) {
            _rewardDebt[user] = Math.mulDiv(
                _userActiveFeeShares[user], _accumulatedRewardsPerShare, REWARDS_PRECISION, Math.Rounding.Ceil
            );
        } else {
            _rewardDebt[user] = 0;
        }
    }

    /**
     * @notice Send bonus KSU tokens to this contract if available.
     */
    function _bonusKSU(uint256 requestedAmount) private returns (uint256 ksuSentAmount) {
        address ksuBonusTokens = _ksuBonusTokens;
        if (requestedAmount == 0 || ksuBonusTokens == address(0)) {
            return 0;
        }

        // count what arrived, not what was reported
        uint256 balanceBefore = _ksuToken.balanceOf(address(this));
        IKSULockBonus(ksuBonusTokens).sendBonus(requestedAmount);
        ksuSentAmount = _ksuToken.balanceOf(address(this)) - balanceBefore;

        if (ksuSentAmount > requestedAmount) {
            ksuSentAmount = requestedAmount;
        }
    }

    /* ========== MODIFIERS ========== */

    modifier verifyFeeRecipientSetter() {
        _verifyFeeRecipientSetter(msg.sender);
        _;
    }
}
