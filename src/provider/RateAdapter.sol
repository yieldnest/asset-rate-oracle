// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IProvider} from "../IProvider.sol";

/// @dev Each adapter has one immutable asset binding and no configuration setters.
abstract contract RateAdapter is IProvider {
    address public immutable asset;

    constructor(address asset_) {
        if (asset_ == address(0)) revert InvalidConfiguration();
        asset = asset_;
    }

    function getRate(address queried) external view returns (uint256 rate) {
        if (queried != asset) revert UnsupportedAsset(queried);
        rate = _read();
        if (rate == 0) revert InvalidRate(asset);
    }

    function _read() internal view virtual returns (uint256);
}
