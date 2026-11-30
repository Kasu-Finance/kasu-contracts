// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.23;

/// @dev Represents 100% using 2 decimals.
uint256 constant FULL_PERCENT = 100_00;

/// @dev The highest performance fee the Kasu admin can set: the global fee and every pool or tranche override.
/// Denominated in FULL_PERCENT (50%). The fee is charged on gross interest only, never on principal.
/// Must stay at most FULL_PERCENT: above it every clearing charged that fee reverts (`PerformanceFeeScheduleTest`
/// asserts this).
uint256 constant MAX_PERFORMANCE_FEE = 50_00;

/// @dev Represents the kasu token price multiplier derived from the oracle.
uint256 constant KSU_PRICE_MULTIPLIER = 1e18;

/// @dev Represents 100% using 16 decimals.
uint256 constant INTEREST_RATE_FULL_PERCENT = 1e18;

/// @dev Maximum number of epochs before unlock that a pool can require a fixed term withdrawal request to be made
/// (one year of weekly epochs).
uint256 constant MAX_WITHDRAWAL_REQUEST_EPOCHS_IN_ADVANCE = 52;

/// @dev Lowest usable KSU price: 0.000001 USD per KSU (18 decimals, KSU_PRICE_MULTIPLIER). The price contract never
/// stores a lower one; loyalty and rewards treat any price outside [KSU_PRICE_MIN, KSU_PRICE_MAX] as unusable.
uint256 constant KSU_PRICE_MIN = KSU_PRICE_MULTIPLIER / 1e6;

/// @dev Highest usable KSU price: 1,000,000 USD per KSU.
uint256 constant KSU_PRICE_MAX = KSU_PRICE_MULTIPLIER * 1e6;
