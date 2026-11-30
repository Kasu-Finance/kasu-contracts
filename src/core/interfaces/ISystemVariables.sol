// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

/**
 * @notice Tranche name and token symbol.
 * @custom:member trancheName Tranche name.
 * @custom:member tokenSymbol Token symbol.
 */
struct TrancheInfo {
    string trancheName;
    string tokenSymbol;
}

/**
 * @notice A performance fee value and the epoch from which it applies.
 * @dev One entry per change. Entries of one key are ordered by `startEpoch`, strictly increasing.
 * @custom:member startEpoch The first epoch whose interest is charged with this value.
 * @custom:member fee The fee, denominated in FULL_PERCENT. Zero when `isSet` is false.
 * @custom:member isSet For an override: true when the override is set (0% is a valid override), false when it is
 * cleared and the next level of the resolution chain applies. Always true for the global fee.
 */
struct PerformanceFeeCheckpoint {
    uint64 startEpoch;
    uint16 fee;
    bool isSet;
}

interface ISystemVariables {
    /* ========== EPOCH ========== */

    function currentEpochNumber() external view returns (uint256);
    function currentRequestEpoch() external view returns (uint256 requestEpoch);
    function epochStartTimestamp(uint256 epoch) external view returns (uint256);
    function epochDuration() external view returns (uint256);
    function nextEpochStartTimestamp() external view returns (uint256);

    /* ========== CLEARING PERIOD ========== */

    function isClearingTime() external view returns (bool);
    function clearingPeriodLength() external view returns (uint256);

    /* ========== TOKEN PRICE ========== */

    function ksuEpochTokenPrice() external view returns (uint256);
    function ksuEpochTokenPriceFresh() external view returns (uint256);
    function priceUpdateEpoch() external view returns (uint256);
    function updateKsuEpochTokenPrice() external;

    /* ========== LOYALTY THRESHOLD ========== */

    function loyaltyThresholds() external view returns (uint256[] memory loyaltyThresholds);
    function loyaltyLevelsCount() external view returns (uint8);
    function setLoyaltyThresholds(uint256[] calldata loyaltyThresholds) external;

    /* ========== LENDING POOL ========== */

    function userCanOnlyDepositToJuniorTrancheWhenHeHasRKSU() external view returns (bool);
    function setUserCanOnlyDepositToJuniorTrancheWhenHeHasRKSU(bool value) external;

    /* ========== TRANCHE ========== */

    function defaultTrancheInterestChangeEpochDelay() external view returns (uint256);
    function setDefaultTrancheInterestChangeEpochDelay(uint256 defaultTrancheInterestChangeEpochDelay_) external;

    function maxTrancheInterestRate() external view returns (uint256);
    function setMaxTrancheInterestRate(uint256 maxTrancheInterestRate_) external;

    function minTrancheCountPerLendingPool() external view returns (uint256);
    function maxTrancheCountPerLendingPool() external view returns (uint256);

    function trancheNameInfo(uint256 trancheCount, uint256 trancheIndex) external view returns (TrancheInfo memory);

    /* ========== PERFORMANCE FEE ========== */

    function setPerformanceFee(uint256 performanceFee) external;
    function performanceFee() external view returns (uint256);

    function setPoolPerformanceFee(address pool, uint256 fee) external;
    function clearPoolPerformanceFee(address pool) external;
    function setTranchePerformanceFee(address tranche, uint256 fee) external;
    function clearTranchePerformanceFee(address tranche) external;

    function performanceFeeFor(address pool, address tranche) external view returns (uint256);
    function performanceFeeForEpoch(address pool, address tranche, uint256 epoch) external view returns (uint256);
    function performanceFeeAt(uint256 epoch) external view returns (uint256);
    function poolPerformanceFeeAt(address pool, uint256 epoch) external view returns (uint256 fee, bool isSet);
    function tranchePerformanceFeeAt(address tranche, uint256 epoch) external view returns (uint256 fee, bool isSet);
    function pendingPerformanceFee() external view returns (bool isPending, uint256 fee, uint256 startEpoch);
    function pendingPoolPerformanceFee(address pool)
        external
        view
        returns (bool isPending, uint256 fee, bool isSet, uint256 startEpoch);
    function pendingTranchePerformanceFee(address tranche)
        external
        view
        returns (bool isPending, uint256 fee, bool isSet, uint256 startEpoch);

    function feeRates() external view returns (uint256 ecosystemFeeRate, uint256 protocolFeeRate);
    function setFeeRates(uint256 ecosystemFeeRate, uint256 protocolFeeRate) external;

    function protocolFeeReceiver() external view returns (address);
    function setProtocolFeeReceiver(address receiver) external;

    /* ========== EVENTS ========== */

    event PerformanceFeeUpdated(uint256 performanceFee);
    event PerformanceFeeScheduled(uint256 fee, uint256 startEpoch);
    event PoolPerformanceFeeScheduled(address indexed pool, uint256 fee, bool isSet, uint256 startEpoch);
    event TranchePerformanceFeeScheduled(address indexed tranche, uint256 fee, bool isSet, uint256 startEpoch);
    event KsuTokenPriceUpdated(uint256 indexed epoch, uint256 ksuTokenPrice);
    event LoyaltyThresholdsUpdated(uint256[] loyaltyThresholds);
    event UserCanOnlyDepositToJuniorTrancheWhenHeHasRKSUUpdated(bool value);
    event DefaultTrancheInterestChangeEpochDelayUpdated(uint256 defaultTrancheInterestChangeEpochDelay);
    event MaxTrancheInterestRateUpdated(uint256 maxTrancheInterestRate);
    event FeeRatesUpdated(uint256 ecosystemFeeRate, uint256 protocolFeeRate);
    event ProtocolFeeReceiverUpdated(address indexed receiver);

    /* ========== ERRORS ========== */

    error CannotConfigureDuringClearingPeriod();
}
