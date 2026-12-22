// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {RateAdapter} from "./RateAdapter.sol";

/// @notice Normalizes one uint256 returned by a fixed read-only call.
/// @dev The source must enforce any required freshness and price checks.
contract StaticCallRateProvider is RateAdapter {
    address public immutable target;
    bytes public callData;
    uint8 public immutable sourceDecimals;
    uint8 public immutable quoteDecimals;

    error InvalidResponse(address source);

    constructor(address asset_, address target_, bytes memory data, uint8 sourceDecimals_, uint8 quoteDecimals_)
        RateAdapter(asset_)
    {
        if (target_.code.length == 0 || data.length < 4 || sourceDecimals_ > 77 || quoteDecimals_ > 77) {
            revert InvalidConfiguration();
        }
        target = target_;
        callData = data;
        sourceDecimals = sourceDecimals_;
        quoteDecimals = quoteDecimals_;
    }

    function _read() internal view override returns (uint256) {
        bytes memory result = Address.functionStaticCall(target, callData);
        if (result.length != 32) revert InvalidResponse(target);
        uint256 rate = abi.decode(result, (uint256));
        if (sourceDecimals == quoteDecimals) return rate;
        if (sourceDecimals < quoteDecimals) return rate * 10 ** uint256(quoteDecimals - sourceDecimals);
        return rate / 10 ** uint256(sourceDecimals - quoteDecimals);
    }
}
