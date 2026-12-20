// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IOracle} from "../../src/interfaces/IOracle.sol";
import {ICappedOracle} from "../../src/interfaces/ICappedOracle.sol";

/// @notice Test harness that reproduces how Venus's `ResilientOracle` and `BoundValidator` call their
/// oracles: `updateSnapshot()` on the main oracle inside try/catch, then main against pivot, fallback
/// against pivot, main against fallback, else revert. It is not the Venus contract.
contract ResilientOracleLike {
    uint256 internal constant INVALID = 0;

    address public immutable main;
    address public immutable pivot;
    address public immutable fallbackOracle;
    uint256 public immutable upperBoundRatio;
    uint256 public immutable lowerBoundRatio;

    constructor(address main_, address pivot_, address fallback_, uint256 upperRatio_, uint256 lowerRatio_) {
        main = main_;
        pivot = pivot_;
        fallbackOracle = fallback_;
        upperBoundRatio = upperRatio_;
        lowerBoundRatio = lowerRatio_;
    }

    function updateAssetPrice(address) external {
        try ICappedOracle(main).updateSnapshot() {} catch {}
    }

    function getPrice(address asset) external view returns (uint256) {
        uint256 pivotPrice = _read(pivot, asset);
        uint256 mainPrice = _read(main, asset);
        if (pivot == address(0) && mainPrice != INVALID) return mainPrice;
        if (mainPrice != INVALID && pivotPrice != INVALID && _within(mainPrice, pivotPrice)) return mainPrice;

        uint256 fallbackPrice = _read(fallbackOracle, asset);
        if (fallbackPrice != INVALID && pivotPrice != INVALID && _within(fallbackPrice, pivotPrice)) {
            return fallbackPrice;
        }
        if (mainPrice != INVALID && fallbackPrice != INVALID && _within(mainPrice, fallbackPrice)) return mainPrice;
        revert("invalid resilient oracle price");
    }

    function _read(address oracle, address asset) internal view returns (uint256) {
        if (oracle == address(0)) return INVALID;
        try IOracle(oracle).getPrice(asset) returns (uint256 price) {
            return price;
        } catch {
            return INVALID;
        }
    }

    function _within(uint256 reported, uint256 anchor) internal view returns (bool) {
        uint256 ratio = (anchor * 1e18) / reported;
        return ratio <= upperBoundRatio && ratio >= lowerBoundRatio;
    }
}
