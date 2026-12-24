// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {RateAdapter} from "../../../src/provider/RateAdapter.sol";

interface ISfrxEth {
    function pricePerShare() external view returns (uint256);
}

interface IFrxEthOracle {
    function getCurveEmaEthPerFrxEth() external view returns (uint256);
}

contract SfrxEthRateProvider is RateAdapter {
    IFrxEthOracle public immutable oracle;

    constructor(address token, IFrxEthOracle oracle_) RateAdapter(token) {
        oracle = oracle_;
    }

    function _read() internal view override returns (uint256) {
        uint256 ethPerFrxEth = oracle.getCurveEmaEthPerFrxEth();
        return Math.mulDiv(ISfrxEth(asset).pricePerShare(), ethPerFrxEth, 1e18);
    }
}
