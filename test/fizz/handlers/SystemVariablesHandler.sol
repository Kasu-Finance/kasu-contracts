// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Properties} from "../Properties.sol";
import {MAX_PERFORMANCE_FEE} from "../../../src/core/Constants.sol";

/// @notice Admin changes of the performance fee: the global fee and the pool and tranche overrides (secondary).
///         Every change takes effect from the next epoch; `maxPerfFee` is the highest fee ever scheduled.
abstract contract SystemVariablesHandler is Properties {
    function sv_setPerformanceFee(uint256 fee) public {
        fee = clampLte(fee, MAX_PERFORMANCE_FEE);
        sv.setPerformanceFee(fee);
        _seenFee(fee);
    }

    function sv_setPoolPerformanceFee(uint256 fee) public {
        fee = clampLte(fee, MAX_PERFORMANCE_FEE);
        sv.setPoolPerformanceFee(address(pool), fee);
        _seenFee(fee);
    }

    function sv_clearPoolPerformanceFee() public {
        sv.clearPoolPerformanceFee(address(pool));
    }

    function sv_setTranchePerformanceFee(uint256 trancheSeed, uint256 fee) public {
        fee = clampLte(fee, MAX_PERFORMANCE_FEE);
        sv.setTranchePerformanceFee(toTranche(trancheSeed), fee);
        _seenFee(fee);
    }

    function sv_clearTranchePerformanceFee(uint256 trancheSeed) public {
        sv.clearTranchePerformanceFee(toTranche(trancheSeed));
    }

    /// @notice Ecosystem/protocol split: all to the protocol (ecosystem 0, no fee sharing), all to the ecosystem, or any
    ///         split. With 0 the ecosystem share of every fee is zero.
    function sv_setEcosystemFeeRate(uint256 seed) public {
        uint256 m = seed % 3;
        uint256 rate = m == 0 ? 0 : (m == 1 ? 100_00 : clampLte(seed >> 8, 100_00));
        sv.setFeeRates(rate, 100_00 - rate);
    }

    function _seenFee(uint256 fee) private {
        if (fee > ghosts.maxPerfFee) ghosts.maxPerfFee = fee;
    }
}
