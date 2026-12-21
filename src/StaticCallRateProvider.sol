// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {RateAdapter} from "./RateAdapter.sol";

/// @notice Calls one configured getter returning a fixed-size ABI tuple. Word indices start at zero.
contract StaticCallRateProvider is RateAdapter {
    struct Output {
        uint8 words;
        uint8 rateIndex;
        bool signedRate;
        uint8 sourceDecimals;
        uint8 quoteDecimals;
        uint8 timestampIndex;
        uint48 maxAge;
    }

    address public immutable target;
    bytes public callData;
    Output public output;

    error InvalidResponse(address source);
    error InvalidTimestamp(address source, uint256 timestamp);

    constructor(address asset_, address target_, bytes memory data, Output memory config) RateAdapter(asset_) {
        if (
            target_.code.length == 0 || data.length < 4 || config.rateIndex >= config.words
                || config.sourceDecimals > 77 || config.quoteDecimals > 77
        ) revert InvalidConfiguration();
        if (config.maxAge != 0 && (config.timestampIndex >= config.words || config.timestampIndex == config.rateIndex))
        {
            revert InvalidConfiguration();
        }
        target = target_;
        callData = data;
        output = config;
    }

    function _read() internal view override returns (uint256 rate) {
        Output memory cfg = output;
        bytes memory result = Address.functionStaticCall(target, callData);
        if (result.length != uint256(cfg.words) * 32) revert InvalidResponse(target);
        if (cfg.maxAge != 0) {
            uint256 updated = _word(result, cfg.timestampIndex);
            if (updated == 0 || updated > block.timestamp || block.timestamp - updated > cfg.maxAge) {
                revert InvalidTimestamp(target, updated);
            }
        }
        rate = _word(result, cfg.rateIndex);
        if (cfg.signedRate && rate > uint256(type(int256).max)) revert InvalidRate(asset);
        if (cfg.quoteDecimals > cfg.sourceDecimals) {
            return rate * 10 ** uint256(cfg.quoteDecimals - cfg.sourceDecimals);
        }
        return rate / 10 ** uint256(cfg.sourceDecimals - cfg.quoteDecimals);
    }

    // The constructor validates both indices and _read checks the exact response length.
    function _word(bytes memory data, uint256 index) private pure returns (uint256 value) {
        assembly ("memory-safe") {
            value := mload(add(add(data, 32), mul(index, 32)))
        }
    }
}
