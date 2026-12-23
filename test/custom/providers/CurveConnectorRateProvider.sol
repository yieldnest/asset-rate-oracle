// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {RateAdapter} from "../../../src/provider/RateAdapter.sol";

interface ICurveConnector {
    function rate() external view returns (int256 value, uint256 updatedAt);
}

/// @dev Historical parity example only. The retired route ignored the timestamp.
contract CurveConnectorRateProvider is RateAdapter {
    ICurveConnector public immutable connector;

    constructor(address strategy, ICurveConnector connector_) RateAdapter(strategy) {
        connector = connector_;
    }

    function _read() internal view override returns (uint256) {
        (int256 value,) = connector.rate();
        if (value <= 0) revert InvalidRate(asset);
        return uint256(value);
    }
}
