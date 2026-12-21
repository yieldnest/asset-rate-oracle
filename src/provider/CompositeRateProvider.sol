// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {RateAdapter} from "./RateAdapter.sol";
import {IProvider} from "../IProvider.sol";

/// @notice Combines two independent quotes with one final floor division.
contract CompositeRateProvider is RateAdapter {
    enum Operation {
        Product,
        Ratio
    }

    struct Leg {
        IProvider provider;
        address asset;
    }

    Leg public left;
    Leg public right;
    Operation public immutable operation;
    uint256 public immutable scale;

    constructor(address asset_, Leg memory a, Leg memory b, Operation op, uint256 scale_) RateAdapter(asset_) {
        if (
            address(a.provider).code.length == 0 || address(b.provider).code.length == 0 || a.asset == address(0)
                || b.asset == address(0) || scale_ == 0
        ) revert InvalidConfiguration();
        left = a;
        right = b;
        operation = op;
        scale = scale_;
    }

    function _read() internal view override returns (uint256) {
        uint256 a = left.provider.getRate(left.asset);
        uint256 b = right.provider.getRate(right.asset);
        if (a == 0 || b == 0) revert InvalidRate(asset);
        return operation == Operation.Product ? Math.mulDiv(a, b, scale) : Math.mulDiv(a, scale, b);
    }
}
