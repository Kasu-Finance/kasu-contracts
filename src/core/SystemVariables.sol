// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "./interfaces/ISystemVariables.sol";
import "./interfaces/IKsuPrice.sol";
import "../shared/access/KasuAccessControllable.sol";
import "../shared/CommonErrors.sol";
import "../shared/AddressLib.sol";
import "./Constants.sol";

/**
 * @notice Kasu system variables contract setup structure.
 * @custom:member initialEpochStartTimestamp The timestamp of the start of the initial epoch. Should be in the past.
 * @custom:member clearingPeriodLength The length of the clearing period.
 * @custom:member performanceFee The initial global performance fee, at most MAX_PERFORMANCE_FEE.
 * @custom:member loyaltyThresholds The loyalty level threshold percentages.
 * @custom:member defaultTrancheInterestChangeEpochDelay Default epoch delay when tranche interest rate is changed.
 * @custom:member ecosystemFeeRate The ecosystem fee percentage rate.
 * @custom:member protocolFeeRate The protocol fee percentage rate.
 */
struct SystemVariablesSetup {
    uint256 initialEpochStartTimestamp;
    uint256 clearingPeriodLength;
    uint256 performanceFee;
    uint256[] loyaltyThresholds;
    uint256 defaultTrancheInterestChangeEpochDelay;
    uint256 ecosystemFeeRate;
    uint256 protocolFeeRate;
    address protocolFeeReceiver;
}

/**
 * @notice Kasu system variables contract.
 * @dev This contract is used to store and manage global Kasu system variables.
 * It manages epoch, KSU epoch price and platform fee and other global variables.
 * The performance fee resolves per tranche and epoch (tranche override, pool override, global fee); every change
 * takes effect from the next epoch.
 * Only Kasu Admin can update the system variables.
 * Kasu epoch number always starts from 0.
 */
contract SystemVariables is ISystemVariables, KasuAccessControllable, Initializable {
    /// @notice Maximum number of loyalty levels in addition to the default level.
    uint256 public constant MAX_ADDITIONAL_LOYALTY_LEVELS = 10;

    /// @notice The duration of one epoch.
    uint256 private constant EPOCH_DURATION = 1 weeks;

    /// @notice The KSU token price contract.
    IKsuPrice private immutable _ksuPrice;

    /// @notice The timestamp of the start of the initial epoch.
    uint256 private _initialEpochStartTimestamp;

    /// @notice The length of the clearing period.
    uint256 public clearingPeriodLength;

    /// @notice The epoch number when the price was last updated.
    uint256 public priceUpdateEpoch;

    /// @notice The price of the KSU token for the epoch.
    /// @dev The price is locked for the duration of the epoch. Updated when updateKsuEpochTokenPrice is called.
    uint256 public ksuEpochTokenPrice;

    /// @notice The global performance fee in force before the first scheduled global change.
    /// @dev Written by `initialize` only. Every later change of the global fee is a checkpoint in
    /// `_performanceFeeCheckpoints` (next-epoch rule). Was the public `performanceFee`; same slot, same value.
    /// @custom:oz-renamed-from performanceFee
    uint256 private _performanceFee;

    /// @notice The loyalty level threshold percentages.
    uint256[] private _loyaltyThresholds;

    /// @notice Flag to enable/disable users to deposits to junior tranche only if the user has rKSU.
    bool private _userCanOnlyDepositToJuniorTrancheWhenHeHasRKSU;

    /// @notice Default epoch delay when tranche interest rate is changed.
    uint256 private _defaultTrancheInterestChangeEpochDelay;

    /// @notice The maximum allowed interest rate per tranche.
    /// @dev This is to prevent Pool Manager from mistakenly setting a huge epoch interest rate.
    uint256 private _maxTrancheInterestRate;

    /// @notice The minimum tranche count per lending pool.
    uint256 private _minTrancheCountPerLendingPool;

    /// @notice The maximum tranche count per lending pool.
    uint256 private _maxTrancheCountPerLendingPool;

    /// @notice The ecosystem fee percentage rate.
    /// @dev Denominated in FULL_PERCENT.
    uint256 private _ecosystemFeeRate;

    /// @notice The protocol fee percentage rate.
    /// @dev Denominated in FULL_PERCENT.
    uint256 private _protocolFeeRate;

    /// @notice The protocol fee receiver.
    address private _protocolFeeReceiver;

    /// @notice Mapping to the tranche name index based on tranche count and tranche index.
    mapping(uint256 trancheCount => mapping(uint256 trancheIndex => uint256 trancheNameIndex)) private
        _trancheNameIndexes;

    /// @notice Returns the default names and symbols for tranche.
    mapping(uint256 trancheNameIndex => TrancheInfo trancheInfo) private _trancheNameInfo;

    /// @notice Scheduled changes of the global performance fee, ordered by start epoch.
    /// @dev Appended after all existing state variables: storage layout is append-only.
    PerformanceFeeCheckpoint[] private _performanceFeeCheckpoints;

    /// @notice Scheduled changes of the performance fee override of a lending pool, ordered by start epoch.
    mapping(address pool => PerformanceFeeCheckpoint[]) private _poolPerformanceFeeCheckpoints;

    /// @notice Scheduled changes of the performance fee override of a tranche, ordered by start epoch.
    mapping(address tranche => PerformanceFeeCheckpoint[]) private _tranchePerformanceFeeCheckpoints;

    /* ========== CONSTRUCTOR ========== */

    /**
     * @notice Constructor.
     * @param ksuPrice_ The KSU token price contract.
     * @param controller_ The Kasu controller contract.
     */
    constructor(IKsuPrice ksuPrice_, IKasuController controller_) KasuAccessControllable(controller_) {
        AddressLib.checkIfZero(address(ksuPrice_));
        AddressLib.checkIfZero(address(controller_));

        _ksuPrice = ksuPrice_;
        _disableInitializers();
    }

    /* ========== INITIALIZER ========== */

    /**
     * @notice Initializes the contract.
     * @param systemVariablesSetup The system variables setup structure.
     */
    function initialize(SystemVariablesSetup calldata systemVariablesSetup) external initializer {
        if (
            systemVariablesSetup.initialEpochStartTimestamp > block.timestamp
                || systemVariablesSetup.initialEpochStartTimestamp + EPOCH_DURATION <= block.timestamp
        ) {
            revert InvalidConfiguration();
        }

        if (
            systemVariablesSetup.clearingPeriodLength == 0
                || systemVariablesSetup.clearingPeriodLength >= EPOCH_DURATION
        ) {
            revert InvalidConfiguration();
        }

        _initialEpochStartTimestamp = systemVariablesSetup.initialEpochStartTimestamp;
        clearingPeriodLength = systemVariablesSetup.clearingPeriodLength;

        _setInitialPerformanceFee(systemVariablesSetup.performanceFee);
        _setFeeRates(systemVariablesSetup.ecosystemFeeRate, systemVariablesSetup.protocolFeeRate);
        _setProtocolFeeReceiver(systemVariablesSetup.protocolFeeReceiver);

        _setLoyaltyThresholds(systemVariablesSetup.loyaltyThresholds);

        _updateKsuTokenPrice();

        _defaultTrancheInterestChangeEpochDelay = 4;
        _maxTrancheInterestRate = INTEREST_RATE_FULL_PERCENT / 20; // 5%
        _minTrancheCountPerLendingPool = 1;
        _maxTrancheCountPerLendingPool = 3;

        _trancheNameInfo[0] = TrancheInfo("Junior Tranche", "jr");
        _trancheNameInfo[1] = TrancheInfo("Mezzanine Tranche", "mz");
        _trancheNameInfo[2] = TrancheInfo("Senior Tranche", "sr");

        _trancheNameIndexes[1][0] = 2;
        _trancheNameIndexes[2][0] = 0;
        _trancheNameIndexes[2][1] = 2;
        _trancheNameIndexes[3][0] = 0;
        _trancheNameIndexes[3][1] = 1;
        _trancheNameIndexes[3][2] = 2;
    }

    /* ========== EPOCH ========== */

    /**
     * @notice Returns the current epoch number.
     * @return The current epoch number.
     */
    function currentEpochNumber() public view returns (uint256) {
        if (block.timestamp < _initialEpochStartTimestamp) {
            return 0;
        }

        return (block.timestamp - _initialEpochStartTimestamp) / EPOCH_DURATION;
    }

    /**
     * @notice Returns the timestamp of the start of the given epoch.
     * @param epoch The epoch number.
     * @return The timestamp of the start of the given epoch.
     */
    function epochStartTimestamp(uint256 epoch) external view returns (uint256) {
        return _initialEpochStartTimestamp + epoch * EPOCH_DURATION;
    }

    /**
     * @notice Returns the duration of an epoch.
     * @return The duration of an epoch.
     */
    function epochDuration() external pure returns (uint256) {
        return EPOCH_DURATION;
    }

    /**
     * @notice Returns the timestamp of the start of the next epoch.
     * @return The timestamp of the start of the next epoch.
     */
    function nextEpochStartTimestamp() public view returns (uint256) {
        return _initialEpochStartTimestamp + (currentEpochNumber() + 1) * EPOCH_DURATION;
    }

    /**
     * @notice Returns the current epoch request number.
     * @dev If the current epoch is in the clearing period, the next epoch number is returned.
     * @return requestEpoch The current epoch request number.
     */
    function currentRequestEpoch() external view returns (uint256 requestEpoch) {
        requestEpoch = currentEpochNumber();

        if (isClearingTime()) {
            requestEpoch++;
        }
    }

    /* ========== CLEARING PERIOD ========== */

    /**
     * @notice Checks if the current epoch is in the clearing period.
     * @return True if the current epoch is in the clearing period, false otherwise.
     */
    function isClearingTime() public view returns (bool) {
        return nextEpochStartTimestamp() - block.timestamp <= clearingPeriodLength;
    }

    /* ========== TOKEN PRICE ========== */

    /**
     * @notice Updates the price of the KSU token at the start of the epoch.
     * @dev This function should be called at the start of each epoch by anyone.
     */
    function updateKsuEpochTokenPrice() external {
        if (currentEpochNumber() > priceUpdateEpoch) {
            _updateKsuTokenPrice();
        }
    }

    /**
     * @notice Returns the KSU epoch token price, falling back to the spot price when the stored snapshot is stale.
     * @dev Defense-in-depth for view callers (loyalty reads) when neither the cron nor clearing has refreshed the
     * snapshot for the current epoch yet.
     */
    function ksuEpochTokenPriceFresh() external view returns (uint256) {
        if (currentEpochNumber() > priceUpdateEpoch) {
            return _ksuPrice.ksuTokenPrice();
        }
        return ksuEpochTokenPrice;
    }

    function _updateKsuTokenPrice() internal {
        priceUpdateEpoch = currentEpochNumber();
        ksuEpochTokenPrice = _ksuPrice.ksuTokenPrice();

        emit KsuTokenPriceUpdated(priceUpdateEpoch, ksuEpochTokenPrice);
    }

    /* ========== PERFORMANCE FEE ========== */

    // The performance fee of a tranche for an epoch resolves as: tranche override, else pool override, else the
    // global fee. Every change (set or clear, global or override) is recorded with the epoch it starts in, the
    // current epoch + 1, and has no effect on any earlier epoch. One pending change per key: changing a key again
    // before its pending change starts replaces it. There is no separate cancel: to undo a pending change, restate
    // the value in force now (for an override that is unset now, clear it). The fee of an epoch E is fixed once E has
    // started, and a clearing charges the interest of the epoch it clears (its target epoch) with the fee of that
    // epoch, also when it runs late (backlog): never the fee of the wall-clock epoch.

    /**
     * @notice Schedules a new global performance fee from the next epoch.
     * @dev Denominated in FULL_PERCENT, at most MAX_PERFORMANCE_FEE. Takes effect from `currentEpochNumber() + 1`;
     * the fee of the current and earlier epochs is unchanged. Replaces a pending global change.
     * Emits `PerformanceFeeUpdated(fee)`, kept for existing indexers: it fires when the change is scheduled, up to
     * one epoch before the fee is charged. `PerformanceFeeScheduled(fee, startEpoch)` carries the start epoch.
     * @param performanceFee_ The new global performance fee.
     */
    function setPerformanceFee(uint256 performanceFee_) external onlyAdmin {
        _verifyPerformanceFee(performanceFee_);

        uint256 startEpoch = _schedulePerformanceFee(_performanceFeeCheckpoints, performanceFee_, true);

        emit PerformanceFeeUpdated(performanceFee_);
        emit PerformanceFeeScheduled(performanceFee_, startEpoch);
    }

    /**
     * @notice Schedules a performance fee override for a lending pool from the next epoch.
     * @dev Applies to every tranche of the pool without its own override. 0 is a valid override.
     * @param pool The lending pool address.
     * @param fee The fee, denominated in FULL_PERCENT, at most MAX_PERFORMANCE_FEE.
     */
    function setPoolPerformanceFee(address pool, uint256 fee) external onlyAdmin {
        AddressLib.checkIfZero(pool);
        _verifyPerformanceFee(fee);

        uint256 startEpoch = _schedulePerformanceFee(_poolPerformanceFeeCheckpoints[pool], fee, true);

        emit PoolPerformanceFeeScheduled(pool, fee, true, startEpoch);
    }

    /**
     * @notice Schedules the removal of the performance fee override of a lending pool from the next epoch.
     * @param pool The lending pool address.
     */
    function clearPoolPerformanceFee(address pool) external onlyAdmin {
        AddressLib.checkIfZero(pool);

        uint256 startEpoch = _schedulePerformanceFee(_poolPerformanceFeeCheckpoints[pool], 0, false);

        emit PoolPerformanceFeeScheduled(pool, 0, false, startEpoch);
    }

    /**
     * @notice Schedules a performance fee override for a tranche from the next epoch.
     * @dev Takes precedence over the pool override and the global fee. 0 is a valid override.
     * @param tranche The lending pool tranche address.
     * @param fee The fee, denominated in FULL_PERCENT, at most MAX_PERFORMANCE_FEE.
     */
    function setTranchePerformanceFee(address tranche, uint256 fee) external onlyAdmin {
        AddressLib.checkIfZero(tranche);
        _verifyPerformanceFee(fee);

        uint256 startEpoch = _schedulePerformanceFee(_tranchePerformanceFeeCheckpoints[tranche], fee, true);

        emit TranchePerformanceFeeScheduled(tranche, fee, true, startEpoch);
    }

    /**
     * @notice Schedules the removal of the performance fee override of a tranche from the next epoch.
     * @param tranche The lending pool tranche address.
     */
    function clearTranchePerformanceFee(address tranche) external onlyAdmin {
        AddressLib.checkIfZero(tranche);

        uint256 startEpoch = _schedulePerformanceFee(_tranchePerformanceFeeCheckpoints[tranche], 0, false);

        emit TranchePerformanceFeeScheduled(tranche, 0, false, startEpoch);
    }

    /**
     * @notice Returns the global performance fee in force in the current epoch.
     * @dev Kept for existing readers. A pool's tranches may be charged a different fee: see `performanceFeeFor`.
     * @return The global performance fee, denominated in FULL_PERCENT.
     */
    function performanceFee() external view returns (uint256) {
        return performanceFeeAt(currentEpochNumber());
    }

    /**
     * @notice Returns the global performance fee in force in an epoch.
     * @param epoch The epoch number.
     * @return The global performance fee, denominated in FULL_PERCENT.
     */
    function performanceFeeAt(uint256 epoch) public view returns (uint256) {
        (bool found, PerformanceFeeCheckpoint memory checkpoint) = _checkpointAt(_performanceFeeCheckpoints, epoch);
        return found ? checkpoint.fee : _performanceFee;
    }

    /**
     * @notice Returns the performance fee override of a lending pool in force in an epoch.
     * @param pool The lending pool address.
     * @param epoch The epoch number.
     * @return fee The override, denominated in FULL_PERCENT (0 when not set).
     * @return isSet True if the pool has an override in that epoch.
     */
    function poolPerformanceFeeAt(address pool, uint256 epoch) external view returns (uint256 fee, bool isSet) {
        return _overrideAt(_poolPerformanceFeeCheckpoints[pool], epoch);
    }

    /**
     * @notice Returns the performance fee override of a tranche in force in an epoch.
     * @param tranche The lending pool tranche address.
     * @param epoch The epoch number.
     * @return fee The override, denominated in FULL_PERCENT (0 when not set).
     * @return isSet True if the tranche has an override in that epoch.
     */
    function tranchePerformanceFeeAt(address tranche, uint256 epoch) external view returns (uint256 fee, bool isSet) {
        return _overrideAt(_tranchePerformanceFeeCheckpoints[tranche], epoch);
    }

    /**
     * @notice Returns the performance fee charged on the interest of a tranche in the current epoch.
     * @dev Resolution: tranche override, else pool override, else the global fee.
     * @param pool The lending pool address.
     * @param tranche The lending pool tranche address.
     * @return The performance fee, denominated in FULL_PERCENT.
     */
    function performanceFeeFor(address pool, address tranche) external view returns (uint256) {
        return performanceFeeForEpoch(pool, tranche, currentEpochNumber());
    }

    /**
     * @notice Returns the performance fee charged on the interest a tranche earns in an epoch.
     * @dev Resolution: tranche override, else pool override, else the global fee, each as in force in `epoch`.
     * The clearing of epoch E charges `performanceFeeForEpoch(pool, tranche, E)`, also when it runs in a later
     * epoch. The value for an epoch that has started never changes. For an epoch that has not started yet the
     * value includes the pending changes and can still change.
     * @param pool The lending pool address.
     * @param tranche The lending pool tranche address.
     * @param epoch The epoch number.
     * @return The performance fee, denominated in FULL_PERCENT.
     */
    function performanceFeeForEpoch(address pool, address tranche, uint256 epoch) public view returns (uint256) {
        (uint256 fee, bool isSet) = _overrideAt(_tranchePerformanceFeeCheckpoints[tranche], epoch);
        if (isSet) return fee;

        (fee, isSet) = _overrideAt(_poolPerformanceFeeCheckpoints[pool], epoch);
        if (isSet) return fee;

        return performanceFeeAt(epoch);
    }

    /**
     * @notice Returns the pending change of the global performance fee.
     * @return isPending True if a change that differs from the value in force now starts in a future epoch.
     * @return fee The new fee, denominated in FULL_PERCENT.
     * @return startEpoch The first epoch charged with the new fee.
     */
    function pendingPerformanceFee() external view returns (bool isPending, uint256 fee, uint256 startEpoch) {
        bool isSet;
        (isPending, fee, isSet, startEpoch) = _pendingPerformanceFee(_performanceFeeCheckpoints, true);
    }

    /**
     * @notice Returns the pending change of the performance fee override of a lending pool.
     * @param pool The lending pool address.
     * @return isPending True if a change that differs from the value in force now starts in a future epoch.
     * @return fee The new override, denominated in FULL_PERCENT (0 when it clears the override).
     * @return isSet False if the pending change clears the override.
     * @return startEpoch The first epoch the change applies to.
     */
    function pendingPoolPerformanceFee(address pool)
        external
        view
        returns (bool isPending, uint256 fee, bool isSet, uint256 startEpoch)
    {
        return _pendingPerformanceFee(_poolPerformanceFeeCheckpoints[pool], false);
    }

    /**
     * @notice Returns the pending change of the performance fee override of a tranche.
     * @param tranche The lending pool tranche address.
     * @return isPending True if a change that differs from the value in force now starts in a future epoch.
     * @return fee The new override, denominated in FULL_PERCENT (0 when it clears the override).
     * @return isSet False if the pending change clears the override.
     * @return startEpoch The first epoch the change applies to.
     */
    function pendingTranchePerformanceFee(address tranche)
        external
        view
        returns (bool isPending, uint256 fee, bool isSet, uint256 startEpoch)
    {
        return _pendingPerformanceFee(_tranchePerformanceFeeCheckpoints[tranche], false);
    }

    function _verifyPerformanceFee(uint256 fee) private pure {
        if (fee > MAX_PERFORMANCE_FEE) {
            revert InvalidConfiguration();
        }
    }

    /// @dev Initial global fee, in force from epoch 0 until the first scheduled change.
    function _setInitialPerformanceFee(uint256 performanceFee_) private {
        _verifyPerformanceFee(performanceFee_);

        _performanceFee = performanceFee_;

        emit PerformanceFeeUpdated(performanceFee_);
    }

    /// @dev Records a change starting in the next epoch. If the last checkpoint starts in that same epoch it has not
    /// started yet (it is the pending change) and is replaced; otherwise a checkpoint is appended. Start epochs are
    /// therefore strictly increasing, and no change ever applies to the current or an earlier epoch.
    function _schedulePerformanceFee(PerformanceFeeCheckpoint[] storage checkpoints, uint256 fee, bool isSet)
        private
        returns (uint256 startEpoch)
    {
        startEpoch = currentEpochNumber() + 1;
        PerformanceFeeCheckpoint memory checkpoint =
            PerformanceFeeCheckpoint({startEpoch: uint64(startEpoch), fee: uint16(fee), isSet: isSet});

        uint256 length = checkpoints.length;
        if (length > 0 && checkpoints[length - 1].startEpoch == startEpoch) {
            checkpoints[length - 1] = checkpoint;
        } else {
            checkpoints.push(checkpoint);
        }
    }

    /// @dev The last checkpoint with `startEpoch <= epoch`, if any. Checks the last entry first (the common case:
    /// a clearing reads the current epoch or one shortly before it), then binary-searches the rest.
    function _checkpointAt(PerformanceFeeCheckpoint[] storage checkpoints, uint256 epoch)
        private
        view
        returns (bool found, PerformanceFeeCheckpoint memory checkpoint)
    {
        uint256 high = checkpoints.length;
        if (high == 0) return (false, checkpoint);

        checkpoint = checkpoints[high - 1];
        if (checkpoint.startEpoch <= epoch) return (true, checkpoint);

        // first index with startEpoch > epoch, searched in [0, high - 1]
        uint256 low;
        high -= 1;
        while (low < high) {
            uint256 mid = (low + high) / 2;
            if (checkpoints[mid].startEpoch > epoch) {
                high = mid;
            } else {
                low = mid + 1;
            }
        }

        if (high == 0) return (false, checkpoint);
        return (true, checkpoints[high - 1]);
    }

    function _overrideAt(PerformanceFeeCheckpoint[] storage checkpoints, uint256 epoch)
        private
        view
        returns (uint256 fee, bool isSet)
    {
        (bool found, PerformanceFeeCheckpoint memory checkpoint) = _checkpointAt(checkpoints, epoch);
        if (found && checkpoint.isSet) {
            return (checkpoint.fee, true);
        }
    }

    /// @dev The last checkpoint of a key, if it starts in a future epoch and changes the value in force now. The
    /// value in force now is the checkpoint before it (start epochs are strictly increasing and the last one is at
    /// most `current + 1`, so that one has started), else the initial value: `_performanceFee` for the global key,
    /// unset for an override. A pending entry that restates the value in force changes nothing and is not reported.
    function _pendingPerformanceFee(PerformanceFeeCheckpoint[] storage checkpoints, bool isGlobal)
        private
        view
        returns (bool isPending, uint256 fee, bool isSet, uint256 startEpoch)
    {
        uint256 length = checkpoints.length;
        if (length == 0) return (false, 0, false, 0);

        PerformanceFeeCheckpoint memory last = checkpoints[length - 1];
        if (last.startEpoch <= currentEpochNumber()) return (false, 0, false, 0);

        bool inForceIsSet = isGlobal;
        uint256 inForceFee = isGlobal ? _performanceFee : 0;
        if (length > 1) {
            PerformanceFeeCheckpoint memory previous = checkpoints[length - 2];
            inForceIsSet = previous.isSet;
            inForceFee = previous.fee;
        }
        if (last.isSet == inForceIsSet && (!last.isSet || last.fee == inForceFee)) return (false, 0, false, 0);

        return (true, last.fee, last.isSet, last.startEpoch);
    }

    /* ========== LOYALTY THRESHOLDS ========== */

    /**
     * @notice Returns the loyalty thresholds.
     * @dev The loyalty thresholds are denominated in FULL_PERCENT.
     * Index 0 represents loyalty level 1, and the last index is the highest loyalty level.
     * Loyalty level 0 is assumed by default, is not part of this array, and it should have 0% threshold.
     * @return The loyalty thresholds.
     */
    function loyaltyThresholds() external view returns (uint256[] memory) {
        return _loyaltyThresholds;
    }

    /**
     * @notice Returns the number of loyalty levels including the default level.
     * @return The number of loyalty levels is the number of thresholds plus 1.
     */
    function loyaltyLevelsCount() external view returns (uint8) {
        return uint8(_loyaltyThresholds.length + 1);
    }

    /**
     * @notice Sets the loyalty thresholds percentages.
     * @dev The loyalty thresholds are denominated in FULL_PERCENT and values must be in ascending order.
     * Index 0 represents loyalty level 1, and the last index is the highest loyalty level.
     * If array has no elements then there is only one loyalty level.
     * @param loyaltyThresholds_ The new loyalty thresholds array.
     */
    function setLoyaltyThresholds(uint256[] calldata loyaltyThresholds_) external onlyAdmin {
        if (isClearingTime()) {
            revert CannotConfigureDuringClearingPeriod();
        }

        _setLoyaltyThresholds(loyaltyThresholds_);
    }

    function _setLoyaltyThresholds(uint256[] calldata loyaltyThresholds_) internal {
        if (loyaltyThresholds_.length > MAX_ADDITIONAL_LOYALTY_LEVELS) {
            revert InvalidConfiguration();
        }

        if (loyaltyThresholds_.length > 1) {
            for (uint256 i; i < loyaltyThresholds_.length - 1; ++i) {
                if (loyaltyThresholds_[i] > loyaltyThresholds_[i + 1]) {
                    revert InvalidConfiguration();
                }
            }
        }

        _loyaltyThresholds = loyaltyThresholds_;

        emit LoyaltyThresholdsUpdated(loyaltyThresholds_);
    }

    /* ========== LENDING POOL ========== */

    /**
     * @notice Returns whether users can only deposit to junior tranches only when having rKSU.
     * @return true if they are only allowed to deposit to junior tranche when they have rKSU, false the other way around.
     */
    function userCanOnlyDepositToJuniorTrancheWhenHeHasRKSU() external view returns (bool) {
        return _userCanOnlyDepositToJuniorTrancheWhenHeHasRKSU;
    }

    /**
     * @notice Sets whether users are allowed to deposit to junior tranche only when the own rKSU.
     * @param value Set to true if they are only allowed to deposit to junior tranche when they have rKSU, false the other way around.
     */
    function setUserCanOnlyDepositToJuniorTrancheWhenHeHasRKSU(bool value) external onlyAdmin {
        _userCanOnlyDepositToJuniorTrancheWhenHeHasRKSU = value;

        emit UserCanOnlyDepositToJuniorTrancheWhenHeHasRKSUUpdated(value);
    }

    /* ========== TRANCHE ========== */

    /**
     * @notice Returns default epoch delay when tranche interest rate is changed.
     * @return The default epoch delay when tranche interest rate is changed.
     */
    function defaultTrancheInterestChangeEpochDelay() external view returns (uint256) {
        return _defaultTrancheInterestChangeEpochDelay;
    }

    /**
     * @notice Sets default epoch delay when tranche interest rate is changed.
     * @param defaultTrancheInterestChangeEpochDelay_ The new default epoch delay.
     */
    function setDefaultTrancheInterestChangeEpochDelay(uint256 defaultTrancheInterestChangeEpochDelay_)
        public
        onlyAdmin
    {
        _defaultTrancheInterestChangeEpochDelay = defaultTrancheInterestChangeEpochDelay_;

        emit DefaultTrancheInterestChangeEpochDelayUpdated(defaultTrancheInterestChangeEpochDelay_);
    }

    /**
     * @notice Returns the maximum allowed interest rate allowed in tranche.
     * @return The maximum interest rate allowed in tranche.
     */
    function maxTrancheInterestRate() external view returns (uint256) {
        return _maxTrancheInterestRate;
    }

    /**
     * @notice Sets the maximum allowed interest rate per tranche.
     * @dev Can't be more than 100% per epoch (`INTEREST_RATE_FULL_PERCENT`).
     * @param maxTrancheInterestRate_ maximum allowed interest rate per tranche.
     */
    function setMaxTrancheInterestRate(uint256 maxTrancheInterestRate_) public onlyAdmin {
        if (maxTrancheInterestRate_ > INTEREST_RATE_FULL_PERCENT) {
            revert InvalidConfiguration();
        }

        _maxTrancheInterestRate = maxTrancheInterestRate_;

        emit MaxTrancheInterestRateUpdated(maxTrancheInterestRate_);
    }

    /**
     * @notice Returns the minimum tranche count per lending pool.
     * @return The minimum tranche count per lending pool.
     */
    function minTrancheCountPerLendingPool() external view returns (uint256) {
        return _minTrancheCountPerLendingPool;
    }

    /**
     * @notice Returns the maximum tranche count per lending pool.
     * @return The maximum tranche count per lending pool.
     */
    function maxTrancheCountPerLendingPool() external view returns (uint256) {
        return _maxTrancheCountPerLendingPool;
    }

    /**
     * @notice Return the default tranche name and symbol based on tranche count and tranche index.
     * @param trancheCount The tranche count.
     * @param trancheIndex The tranche index.
     * @return The default tranche name and symbol.
     */
    function trancheNameInfo(uint256 trancheCount, uint256 trancheIndex) external view returns (TrancheInfo memory) {
        if (
            trancheCount < _minTrancheCountPerLendingPool || trancheCount > _maxTrancheCountPerLendingPool
                || trancheIndex >= trancheCount
        ) {
            revert InvalidConfiguration();
        }

        return _trancheNameInfo[_trancheNameIndexes[trancheCount][trancheIndex]];
    }

    /* ========== FEES ========== */

    /**
     * @notice Returns the protocol fee rate.
     * @return ecosystemFeeRate The ecosystem fee rate.
     * @return protocolFeeRate The protocol fee rate.
     */
    function feeRates() external view returns (uint256 ecosystemFeeRate, uint256 protocolFeeRate) {
        return (_ecosystemFeeRate, _protocolFeeRate);
    }

    /**
     * @notice Sets the split ratio for the collected fees.
     * @dev The sum of the ecosystem and protocol fee rates must be equal to FULL_PERCENT.
     * @param ecosystemFeeRate The ecosystem fee rate.
     * @param protocolFeeRate The protocol fee rate.
     */
    function setFeeRates(uint256 ecosystemFeeRate, uint256 protocolFeeRate) external onlyAdmin {
        _setFeeRates(ecosystemFeeRate, protocolFeeRate);
    }

    function _setFeeRates(uint256 ecosystemFeeRate, uint256 protocolFeeRate) private {
        if (ecosystemFeeRate + protocolFeeRate != FULL_PERCENT) {
            revert InvalidConfiguration();
        }
        _ecosystemFeeRate = ecosystemFeeRate;
        _protocolFeeRate = protocolFeeRate;

        emit FeeRatesUpdated(ecosystemFeeRate, protocolFeeRate);
    }

    /**
     * @notice Returns the protocol fee receiver.
     * @return The protocol fee receiver.
     */
    function protocolFeeReceiver() public view returns (address) {
        return _protocolFeeReceiver;
    }

    /**
     * @notice Sets the protocol fee receiver.
     * @param receiver The protocol fee receiver.
     */
    function setProtocolFeeReceiver(address receiver) public onlyAdmin {
        _setProtocolFeeReceiver(receiver);
    }

    function _setProtocolFeeReceiver(address receiver) private {
        AddressLib.checkIfZero(receiver);
        _protocolFeeReceiver = receiver;

        emit ProtocolFeeReceiverUpdated(receiver);
    }
}
