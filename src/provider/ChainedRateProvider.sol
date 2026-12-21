// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {RateAdapter} from "./RateAdapter.sol";

/// @notice Applies two uint256 -> uint256 getters in order. The second returns the final quote units.
contract ChainedRateProvider is RateAdapter {
    struct Step {
        address target;
        bytes4 selector;
    }

    Step public first;
    Step public second;
    uint256 public immutable input;

    constructor(address asset_, Step memory a, Step memory b, uint256 input_) RateAdapter(asset_) {
        if (a.target.code.length == 0 || b.target.code.length == 0 || input_ == 0) revert InvalidConfiguration();
        first = a;
        second = b;
        input = input_;
    }

    function _read() internal view override returns (uint256) {
        uint256 intermediate = _convert(first, input);
        if (intermediate == 0) revert InvalidRate(asset);
        return _convert(second, intermediate);
    }

    function _convert(Step memory step, uint256 amount) private view returns (uint256) {
        bytes memory data = Address.functionStaticCall(step.target, abi.encodeWithSelector(step.selector, amount));
        if (data.length != 32) revert InvalidRate(asset);
        return abi.decode(data, (uint256));
    }
}
