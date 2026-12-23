// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IProvider} from "../../../src/IProvider.sol";
import {RateAdapter} from "../../../src/provider/RateAdapter.sol";

interface IFxBase {
    function previewRedeem(uint256 shares) external view returns (uint256 fxUsdOut, uint256 usdcOut);
}

contract FxBaseRateProvider is RateAdapter {
    IProvider public immutable rates;
    address public immutable fxUsd;
    address public immutable usdc;

    constructor(address pool, IProvider rates_, address fxUsd_, address usdc_) RateAdapter(pool) {
        rates = rates_;
        fxUsd = fxUsd_;
        usdc = usdc_;
    }

    function _read() internal view override returns (uint256) {
        (uint256 fxUsdOut, uint256 usdcOut) = IFxBase(asset).previewRedeem(1e18);
        // Price and round each leg in its own token units before adding.
        return Math.mulDiv(fxUsdOut, rates.getRate(fxUsd), 1e18) + Math.mulDiv(usdcOut, rates.getRate(usdc), 1e6);
    }
}
