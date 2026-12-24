// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {RateAdapter} from "../../../src/provider/RateAdapter.sol";

interface ILidoShares {
    function getPooledEthByShares(uint256 shares) external view returns (uint256);
}

contract WstEthStrategyRateProvider is RateAdapter {
    ILidoShares public immutable stEth;

    constructor(address strategy, ILidoShares stEth_) RateAdapter(strategy) {
        stEth = stEth_;
    }

    function _read() internal view override returns (uint256) {
        // Preserve Lido's rounding by passing the actual wstETH amount.
        uint256 wstEth = IERC4626(asset).convertToAssets(1e18);
        return stEth.getPooledEthByShares(wstEth);
    }
}
