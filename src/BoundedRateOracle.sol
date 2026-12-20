// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IOracle} from "./interfaces/IOracle.sol";
import {IBoundedRateOracle} from "./interfaces/IBoundedRateOracle.sol";

/// @title BoundedRateOracle
/// @notice Wraps one rate source for one asset and only trusts it inside a band that grows over time.
///
/// The floor and ceiling grow independently and linearly between checkpoints.
/// A due in-band snapshot intersects the accrued band with the margins around the live rate.
/// A breach leaves both anchors and the clock untouched, even when reads are configured to revert.
/// The guardian may restart both bounds around a validated source observation.
/// Growth changes checkpoint accrued bounds. Margin changes affect future snapshots and resets.
/// Replacing the source leaves both bounds intact.
///
/// The oracle is unit agnostic: it returns the source's value in the source's own scale. It implements
/// `getPrice(address)` and `updateSnapshot()` as Venus's `ResilientOracle` expects, so it can be used
/// there as a main, pivot or fallback oracle.
///
/// The contract is an implementation meant to sit behind a proxy (one proxy per asset). It has no
/// upgrade logic of its own, so it works behind a transparent or beacon proxy. All state lives in
/// one ERC-7201 namespaced struct; a new version may only append fields to it.
contract BoundedRateOracle is IBoundedRateOracle, AccessControlUpgradeable {
    /// @notice Role that changes growth rates, margins, roll interval and bound actions.
    bytes32 public constant CONFIG_ROLE = keccak256("CONFIG_ROLE");
    /// @notice Role that accepts an out-of-band source rate as the new reference.
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");
    /// @notice Role that replaces the wrapped rate source.
    bytes32 public constant SOURCE_MANAGER_ROLE = keccak256("SOURCE_MANAGER_ROLE");

    uint256 public constant ONE = 1e18;
    uint256 public constant YEAR = 365 days;
    /// @notice Largest absolute yearly growth rate accepted for either bound (1000% per year).
    uint256 public constant MAX_GROWTH_RATE = 10e18;
    /// @notice Largest margin accepted for either side (50%).
    uint256 public constant MAX_MARGIN = 0.5e18;
    /// @notice Shortest roll interval accepted.
    uint256 public constant MIN_ROLL_INTERVAL = 1 hours;

    /// @custom:storage-location erc7201:yieldnest.storage.BoundedRateOracle
    struct OracleStorage {
        /// The asset this oracle prices.
        address asset;
        /// The wrapped rate source.
        IOracle source;
        /// Last accepted observation (legacy proxies may hold a synthetic reference).
        uint256 referenceRate;
        /// Growth checkpoint and start of the current roll interval.
        uint256 referenceTimestamp;
        Config config;
        uint256 lowerAnchor;
        uint256 upperAnchor;
    }

    // keccak256(abi.encode(uint256(keccak256("yieldnest.storage.BoundedRateOracle")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant ORACLE_STORAGE_LOCATION =
        0xa70eb4045fc5507948a982a045e583dc29752ee08e9d2afc114acebe5a409c00;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Sets up a proxy. Anchors the reference on the live source rate.
    /// @param asset_ The asset this oracle prices.
    /// @param source_ The wrapped rate source.
    /// @param admin Receives `DEFAULT_ADMIN_ROLE`; no other role is granted.
    /// @param config_ Initial configuration.
    function initialize(address asset_, address source_, address admin, Config memory config_) external initializer {
        if (asset_ == address(0) || source_ == address(0) || admin == address(0)) revert ZeroAddress();
        __AccessControl_init();

        _validateGrowthRates(config_.upperGrowthRate, config_.lowerGrowthRate);
        _validateMargins(config_.upperMargin, config_.lowerMargin);
        _validateRollInterval(config_.rollInterval);

        OracleStorage storage $ = _getOracleStorage();
        $.asset = asset_;
        $.source = IOracle(source_);
        $.config = config_;

        uint256 rate = _sourceRate();
        _resetBand($, rate);

        _grantRole(DEFAULT_ADMIN_ROLE, admin);

        emit GrowthRatesUpdated(config_.upperGrowthRate, config_.lowerGrowthRate);
        emit MarginsUpdated(config_.upperMargin, config_.lowerMargin);
        emit RollIntervalUpdated(config_.rollInterval);
        emit BoundActionsUpdated(config_.upperAction, config_.lowerAction);
        emit ReferenceUpdated(0, rate, rate, BandState.InBand);
    }

    // ------------------------------------------------------------------------------------------
    // Reads
    // ------------------------------------------------------------------------------------------

    /// @notice Returns the bounded rate of `asset`.
    /// @dev Reverts if the source rate is outside a bound whose action is `Revert`.
    function getPrice(address asset_) external view returns (uint256) {
        OracleStorage storage $ = _getOracleStorage();
        if (asset_ != $.asset) revert UnsupportedAsset(asset_);

        uint256 rate = _sourceRate();
        (uint256 lowerBound, uint256 upperBound) = bounds();

        if (rate > upperBound) {
            if ($.config.upperAction == BoundAction.Revert) revert RateAboveUpperBound(rate, upperBound);
            return upperBound;
        }
        if (rate < lowerBound) {
            if ($.config.lowerAction == BoundAction.Revert) revert RateBelowLowerBound(rate, lowerBound);
            return lowerBound;
        }
        return rate;
    }

    /// @notice Current lower and upper bound.
    function bounds() public view returns (uint256 lowerBound, uint256 upperBound) {
        OracleStorage storage $ = _getOracleStorage();
        Config memory cfg = $.config;
        (lowerBound, upperBound) = _anchors($, cfg);
        return _boundsAt(lowerBound, upperBound, block.timestamp - $.referenceTimestamp, cfg);
    }

    /// @notice The asset this oracle prices.
    function asset() external view returns (address) {
        return _getOracleStorage().asset;
    }

    /// @notice The wrapped rate source.
    function source() external view returns (IOracle) {
        return _getOracleStorage().source;
    }

    /// @notice Last accepted reference. Use bounds() for the actual floor and ceiling.
    function referenceRate() external view returns (uint256) {
        return _getOracleStorage().referenceRate;
    }

    /// @notice Time both growth anchors were checkpointed.
    function referenceTimestamp() external view returns (uint256) {
        return _getOracleStorage().referenceTimestamp;
    }

    /// @notice The unbounded rate reported by the source.
    function sourceRate() external view returns (uint256) {
        return _sourceRate();
    }

    /// @notice Source rate, bounds and where the rate sits. Never reverts on a breach; for monitoring.
    function status()
        external
        view
        returns (uint256 sourceRate_, uint256 lowerBound, uint256 upperBound, BandState state)
    {
        sourceRate_ = _sourceRate();
        (lowerBound, upperBound) = bounds();
        state = _state(sourceRate_, lowerBound, upperBound);
    }

    /// @notice True when the source rate is above the upper bound.
    function isCapped() external view returns (bool) {
        (, uint256 upperBound) = bounds();
        return _sourceRate() > upperBound;
    }

    /// @notice Current configuration.
    function config() external view returns (Config memory) {
        return _getOracleStorage().config;
    }

    // ------------------------------------------------------------------------------------------
    // Reference updates
    // ------------------------------------------------------------------------------------------

    /// @notice Rolls the reference forward if `rollInterval` has passed. Anyone can call it.
    /// @dev Does nothing when called early, so it is safe to call before every read.
    function updateSnapshot() external {
        OracleStorage storage $ = _getOracleStorage();
        if (block.timestamp - $.referenceTimestamp < $.config.rollInterval) return;
        uint256 rate = _sourceRate();
        (uint256 lower, uint256 upper) = bounds();
        if (rate < lower || rate > upper) return;

        // Apply the intersection as distances to avoid overflowing rate + headroom.
        uint256 down = Math.min(rate - lower, Math.mulDiv(rate, $.config.lowerMargin, ONE));
        uint256 up = Math.min(upper - rate, Math.mulDiv(rate, $.config.upperMargin, ONE));
        uint256 oldRate = $.referenceRate;
        $.referenceRate = rate;
        _checkpoint($, rate - down, rate + up);
        emit ReferenceUpdated(oldRate, rate, rate, BandState.InBand);
    }

    /// @notice Adopts the live source rate as the new reference, whatever the band says.
    /// @dev The call only succeeds if the live rate is within the range the guardian signed off on,
    /// which protects against the rate moving again between review and execution.
    /// @param minRate Lowest source rate the guardian accepts.
    /// @param maxRate Highest source rate the guardian accepts.
    function acceptRate(uint256 minRate, uint256 maxRate) external onlyRole(GUARDIAN_ROLE) {
        uint256 rate = _sourceRate();
        if (rate < minRate || rate > maxRate) revert RateOutsideAcceptedRange(rate, minRate, maxRate);

        OracleStorage storage $ = _getOracleStorage();
        uint256 oldRate = $.referenceRate;
        _resetBand($, rate);

        emit RateAccepted(msg.sender, oldRate, rate);
        emit ReferenceUpdated(oldRate, rate, rate, BandState.InBand);
    }

    // ------------------------------------------------------------------------------------------
    // Configuration
    // ------------------------------------------------------------------------------------------

    /// @notice Sets the yearly growth rates of both bounds. Applies from now, not retroactively.
    function setGrowthRates(uint256 upperGrowthRate, int256 lowerGrowthRate) external onlyRole(CONFIG_ROLE) {
        _validateGrowthRates(upperGrowthRate, lowerGrowthRate);
        OracleStorage storage $ = _getOracleStorage();
        (uint256 lower, uint256 upper) = bounds();
        _checkpoint($, lower, upper);
        $.config.upperGrowthRate = upperGrowthRate;
        $.config.lowerGrowthRate = lowerGrowthRate;
        emit GrowthRatesUpdated(upperGrowthRate, lowerGrowthRate);
    }

    /// @notice Changes the margins used at the next in-band snapshot or guardian reset.
    function setMargins(uint256 upperMargin, uint256 lowerMargin) external onlyRole(CONFIG_ROLE) {
        _validateMargins(upperMargin, lowerMargin);
        OracleStorage storage $ = _getOracleStorage();
        // Preserve the original bases on a legacy proxy before replacing its margins.
        if ($.upperAnchor == 0) ($.lowerAnchor, $.upperAnchor) = _anchors($, $.config);
        $.config.upperMargin = upperMargin;
        $.config.lowerMargin = lowerMargin;
        emit MarginsUpdated(upperMargin, lowerMargin);
    }

    /// @notice Sets the minimum time between permissionless reference rolls.
    function setRollInterval(uint256 rollInterval) external onlyRole(CONFIG_ROLE) {
        _validateRollInterval(rollInterval);
        _getOracleStorage().config.rollInterval = rollInterval;
        emit RollIntervalUpdated(rollInterval);
    }

    /// @notice Replaces the wrapped rate source.
    /// @dev The old source is not read, so this works while it is broken. The reference and the band
    /// are left untouched: the new source is held to the existing band from the first read, so a swap
    /// cannot be used to jump the rate. If the new source legitimately reports a rate outside the band,
    /// the guardian adopts it afterwards with `acceptRate`.
    /// @param newSource The new rate source. It must already report a non-zero rate for the asset.
    function setSource(address newSource) external onlyRole(SOURCE_MANAGER_ROLE) {
        if (newSource == address(0)) revert ZeroAddress();
        OracleStorage storage $ = _getOracleStorage();
        address oldSource = address($.source);
        if (newSource == oldSource) revert SourceUnchanged();

        $.source = IOracle(newSource);
        uint256 rate = _sourceRate();
        (uint256 lowerBound, uint256 upperBound) = bounds();

        emit SourceUpdated(oldSource, newSource, rate, _state(rate, lowerBound, upperBound));
    }

    /// @notice Sets what happens above the upper bound and below the lower bound.
    function setBoundActions(BoundAction upperAction, BoundAction lowerAction) external onlyRole(CONFIG_ROLE) {
        _getOracleStorage().config.upperAction = upperAction;
        _getOracleStorage().config.lowerAction = lowerAction;
        emit BoundActionsUpdated(upperAction, lowerAction);
    }

    // ------------------------------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------------------------------

    function _checkpoint(OracleStorage storage $, uint256 lower, uint256 upper) internal {
        $.lowerAnchor = lower;
        $.upperAnchor = upper;
        $.referenceTimestamp = block.timestamp;
        emit BoundsCheckpointed(lower, upper);
    }

    function _resetBand(OracleStorage storage $, uint256 rate) internal {
        $.referenceRate = rate;
        (uint256 lower, uint256 upper) = _marginBand(rate, $.config);
        _checkpoint($, lower, upper);
    }

    function _marginBand(uint256 rate, Config memory cfg) internal pure returns (uint256 lower, uint256 upper) {
        lower = Math.mulDiv(rate, ONE - cfg.lowerMargin, ONE, Math.Rounding.Ceil);
        upper = Math.mulDiv(rate, ONE + cfg.upperMargin, ONE);
    }

    function _anchors(OracleStorage storage $, Config memory cfg) internal view returns (uint256, uint256) {
        // Only a legacy proxy lacks a positive ceiling. Its reference and clock remain valid.
        if ($.upperAnchor == 0) return _marginBand($.referenceRate, cfg);
        return ($.lowerAnchor, $.upperAnchor);
    }

    /// @dev Round inward and clamp a decaying floor at zero.
    function _boundsAt(uint256 lowerBase, uint256 upperBase, uint256 elapsed, Config memory cfg)
        internal
        pure
        returns (uint256 lowerBound, uint256 upperBound)
    {
        upperBound = upperBase + Math.mulDiv(upperBase, cfg.upperGrowthRate * elapsed, ONE * YEAR);
        if (cfg.lowerGrowthRate >= 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 rate = uint256(cfg.lowerGrowthRate);
            lowerBound = lowerBase + Math.mulDiv(lowerBase, rate * elapsed, ONE * YEAR, Math.Rounding.Ceil);
        } else {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 rate = uint256(-cfg.lowerGrowthRate);
            uint256 decay = rate * elapsed;
            lowerBound = decay >= ONE * YEAR ? 0 : lowerBase - Math.mulDiv(lowerBase, decay, ONE * YEAR);
        }

        if (lowerBound > upperBound) lowerBound = upperBound;
    }

    function _state(uint256 rate, uint256 lowerBound, uint256 upperBound) internal pure returns (BandState) {
        if (rate > upperBound) return BandState.AboveUpper;
        if (rate < lowerBound) return BandState.BelowLower;
        return BandState.InBand;
    }

    function _sourceRate() internal view returns (uint256 rate) {
        OracleStorage storage $ = _getOracleStorage();
        rate = $.source.getPrice($.asset);
        if (rate == 0) revert InvalidSourceRate();
    }

    function _getOracleStorage() private pure returns (OracleStorage storage $) {
        assembly {
            $.slot := ORACLE_STORAGE_LOCATION
        }
    }

    function _validateGrowthRates(uint256 upperGrowthRate, int256 lowerGrowthRate) internal pure {
        if (upperGrowthRate > MAX_GROWTH_RATE) revert InvalidGrowthRates();
        // Both casts are safe: MAX_GROWTH_RATE and upperGrowthRate are at most 10e18 here.
        // forge-lint: disable-next-line(unsafe-typecast)
        if (lowerGrowthRate < -int256(MAX_GROWTH_RATE)) revert InvalidGrowthRates();
        // forge-lint: disable-next-line(unsafe-typecast)
        if (lowerGrowthRate > int256(upperGrowthRate)) revert InvalidGrowthRates();
    }

    function _validateMargins(uint256 upperMargin, uint256 lowerMargin) internal pure {
        if (upperMargin > MAX_MARGIN || lowerMargin > MAX_MARGIN) revert InvalidMargins();
    }

    function _validateRollInterval(uint256 rollInterval) internal pure {
        if (rollInterval < MIN_ROLL_INTERVAL) revert InvalidRollInterval();
    }
}
