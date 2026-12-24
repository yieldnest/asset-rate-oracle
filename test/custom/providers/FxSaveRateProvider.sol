// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IProvider} from "../../../src/IProvider.sol";
import {RateAdapter} from "../../../src/provider/RateAdapter.sol";

contract FxSaveRateProvider is RateAdapter {
    IProvider public immutable rates;
    address public immutable fxBase;

    constructor(address vault, IProvider rates_, address fxBase_) RateAdapter(vault) {
        rates = rates_;
        fxBase = fxBase_;
    }

    function _read() internal view override returns (uint256) {
        uint256 amount = IERC4626(asset).convertToAssets(1e18);
        return Math.mulDiv(amount, rates.getRate(fxBase), 1e18);
    }
}
