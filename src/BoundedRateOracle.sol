// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IOracle} from "./interfaces/IOracle.sol";
import {IBoundedRateOracle} from "./interfaces/IBoundedRateOracle.sol";

/// @title BoundedRateOracle
/// @notice Wraps one rate source for one asset and only trusts it inside a band that grows over time.
///
/// The band is anchored on a reference rate recorded at a reference time:
///
///   upper(t) = reference * (1 + upperMargin) * (1 + upperGrowthRate * elapsed / 1 year)
///   lower(t) = reference * (1 - lowerMargin) * (1 + lowerGrowthRate * elapsed / 1 year)
///
/// `lowerGrowthRate` is signed, so the floor can rise (a required minimum growth), stay flat, or fall
/// (an allowed loss rate). Growth is linear between reference updates and compounds across them.
///
/// Outside the band, each side independently either returns the bound (`Cap`) or reverts (`Revert`).
/// A revert clears by itself once the source rate is back inside the band.
///
/// The reference moves in three ways:
///  - `updateSnapshot()`: anyone, once `rollInterval` has passed. In band, the reference becomes the
///    source rate. Out of band, it is re-anchored so the breached bound continues unchanged; the
///    out-of-band rate is never adopted.
///  - `acceptRate()`: the guardian adopts the live source rate as the new reference. This is the
///    recovery path after a real loss or a legitimate jump.
///  - Any change to growth rates or margins re-anchors first, so new parameters only apply from now.
///
/// Replacing the source (`setSource`) does not move the reference.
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
        /// Rate the band is anchored on.
        uint256 referenceRate;
        /// Time the reference was last set.
        uint256 referenceTimestamp;
        Config config;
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
        $.referenceRate = rate;
        $.referenceTimestamp = block.timestamp;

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
        return _boundsAt($.referenceRate, block.timestamp - $.referenceTimestamp, $.config);
    }

    /// @notice The asset this oracle prices.
    function asset() external view returns (address) {
        return _getOracleStorage().asset;
    }

    /// @notice The wrapped rate source.
    function source() external view returns (IOracle) {
        return _getOracleStorage().source;
    }

    /// @notice Rate the band is anchored on.
    function referenceRate() external view returns (uint256) {
        return _getOracleStorage().referenceRate;
    }

    /// @notice Time the reference was last set.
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
        _reanchor();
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
        $.referenceRate = rate;
        $.referenceTimestamp = block.timestamp;

        emit RateAccepted(msg.sender, oldRate, rate);
        emit ReferenceUpdated(oldRate, rate, rate, BandState.InBand);
    }

    // ------------------------------------------------------------------------------------------
    // Configuration
    // ------------------------------------------------------------------------------------------

    /// @notice Sets the yearly growth rates of both bounds. Applies from now, not retroactively.
    function setGrowthRates(uint256 upperGrowthRate, int256 lowerGrowthRate) external onlyRole(CONFIG_ROLE) {
        _validateGrowthRates(upperGrowthRate, lowerGrowthRate);
        _reanchor();
        _getOracleStorage().config.upperGrowthRate = upperGrowthRate;
        _getOracleStorage().config.lowerGrowthRate = lowerGrowthRate;
        emit GrowthRatesUpdated(upperGrowthRate, lowerGrowthRate);
    }

    /// @notice Sets the margins applied around the reference. Applies from now.
    function setMargins(uint256 upperMargin, uint256 lowerMargin) external onlyRole(CONFIG_ROLE) {
        _validateMargins(upperMargin, lowerMargin);
        _reanchor();
        _getOracleStorage().config.upperMargin = upperMargin;
        _getOracleStorage().config.lowerMargin = lowerMargin;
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

    /// @dev Moves the reference to now. In band, it becomes the source rate. Out of band, it becomes
    /// the rate whose margin lands exactly on the breached bound, so that bound carries on from its
    /// current value and an out-of-band rate is never adopted.
    function _reanchor() internal {
        OracleStorage storage $ = _getOracleStorage();
        Config memory cfg = $.config;
        uint256 rate = _sourceRate();
        uint256 oldRate = $.referenceRate;
        (uint256 lowerBound, uint256 upperBound) = _boundsAt(oldRate, block.timestamp - $.referenceTimestamp, cfg);
        BandState state = _state(rate, lowerBound, upperBound);

        uint256 newRate;
        if (state == BandState.AboveUpper) {
            newRate = Math.mulDiv(upperBound, ONE, ONE + cfg.upperMargin);
        } else if (state == BandState.BelowLower) {
            newRate = Math.mulDiv(lowerBound, ONE, ONE - cfg.lowerMargin, Math.Rounding.Ceil);
        } else {
            newRate = rate;
        }
        if (newRate == 0) newRate = 1;

        $.referenceRate = newRate;
        $.referenceTimestamp = block.timestamp;
        emit ReferenceUpdated(oldRate, newRate, rate, state);
    }

    /// @dev Upper bound rounds down and lower bound rounds up, so rounding only ever narrows the band.
    function _boundsAt(uint256 refRate, uint256 elapsed, Config memory cfg)
        internal
        pure
        returns (uint256 lowerBound, uint256 upperBound)
    {
        uint256 upperBase = Math.mulDiv(refRate, ONE + cfg.upperMargin, ONE);
        upperBound = upperBase + Math.mulDiv(upperBase, cfg.upperGrowthRate * elapsed, ONE * YEAR);

        uint256 lowerBase = Math.mulDiv(refRate, ONE - cfg.lowerMargin, ONE, Math.Rounding.Ceil);
        if (cfg.lowerGrowthRate >= 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 rate = uint256(cfg.lowerGrowthRate);
            lowerBound = lowerBase + Math.mulDiv(lowerBase, rate * elapsed, ONE * YEAR, Math.Rounding.Ceil);
        } else {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 rate = uint256(-cfg.lowerGrowthRate);
            uint256 decay = Math.mulDiv(lowerBase, rate * elapsed, ONE * YEAR);
            lowerBound = decay >= lowerBase ? 0 : lowerBase - decay;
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
