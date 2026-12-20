// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IOracle} from "./IOracle.sol";
import {ICappedOracle} from "./ICappedOracle.sol";

/// @title IBoundedRateOracle
/// @notice Types, events and errors of the bounded rate oracle.
interface IBoundedRateOracle is IOracle, ICappedOracle {
    /// @notice What to do when the source rate is outside a bound.
    enum BoundAction {
        Cap, // return the bound in place of the source rate
        Revert, // revert the read
        Ignore // return the source rate while retaining breach detection
    }

    /// @notice Where the source rate sits relative to the band.
    enum BandState {
        InBand,
        AboveUpper,
        BelowLower
    }

    /// @param upperGrowthRate Yearly growth of the upper bound, 1e18 = 100% per year.
    /// @param lowerGrowthRate Yearly growth of the lower bound, 1e18 = 100% per year. May be negative.
    /// @param upperMargin Headroom above the reference at the moment it is set, 1e18 = 100%.
    /// @param lowerMargin Room below the reference at the moment it is set, 1e18 = 100%.
    /// @param rollInterval Seconds between permissionless rolls. Zero disables the wait.
    /// @param upperAction Behaviour when the source rate is above the upper bound.
    /// @param lowerAction Behaviour when the source rate is below the lower bound.
    struct Config {
        uint256 upperGrowthRate;
        int256 lowerGrowthRate;
        uint256 upperMargin;
        uint256 lowerMargin;
        uint256 rollInterval;
        BoundAction upperAction;
        BoundAction lowerAction;
    }

    event BoundsCheckpointed(uint256 lowerAnchor, uint256 upperAnchor);
    event ReferenceUpdated(uint256 oldRate, uint256 newRate, uint256 sourceRate, BandState state);
    event RateAccepted(address indexed guardian, uint256 oldRate, uint256 newRate);
    event GrowthRatesUpdated(uint256 upperGrowthRate, int256 lowerGrowthRate);
    event MarginsUpdated(uint256 upperMargin, uint256 lowerMargin);
    event RollIntervalUpdated(uint256 rollInterval);
    event BoundActionsUpdated(BoundAction upperAction, BoundAction lowerAction);
    /// @param sourceRate Rate the new source reports at the time of the swap.
    /// @param state Where that rate sits relative to the unchanged band.
    event SourceUpdated(address indexed oldSource, address indexed newSource, uint256 sourceRate, BandState state);

    error ZeroAddress();
    error UnsupportedAsset(address asset);
    error InvalidSourceRate();
    error RateAboveUpperBound(uint256 sourceRate, uint256 upperBound);
    error RateBelowLowerBound(uint256 sourceRate, uint256 lowerBound);
    error RateOutsideAcceptedRange(uint256 sourceRate, uint256 minRate, uint256 maxRate);
    error InvalidGrowthRates();
    error InvalidMargins();
    error SourceUnchanged();

    function initialize(address asset_, address source_, address admin, Config memory config_) external;
    function asset() external view returns (address);
    function source() external view returns (IOracle);
    function referenceRate() external view returns (uint256);
    function referenceTimestamp() external view returns (uint256);
    function config() external view returns (Config memory);
    function bounds() external view returns (uint256 lowerBound, uint256 upperBound);
    function sourceRate() external view returns (uint256);
    function status()
        external
        view
        returns (uint256 sourceRate_, uint256 lowerBound, uint256 upperBound, BandState state);
    function acceptRate(uint256 minRate, uint256 maxRate) external;
    function setGrowthRates(uint256 upperGrowthRate, int256 lowerGrowthRate) external;
    function setMargins(uint256 upperMargin, uint256 lowerMargin) external;
    function setRollInterval(uint256 rollInterval) external;
    function setBoundActions(BoundAction upperAction, BoundAction lowerAction) external;
    function setSource(address newSource) external;
}
