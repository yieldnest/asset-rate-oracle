// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IOracle} from "../../src/interfaces/IOracle.sol";

contract MockSource is IOracle {
    uint256 public rate;
    bool public broken;

    constructor(uint256 rate_) {
        rate = rate_;
    }

    function setRate(uint256 rate_) external {
        rate = rate_;
    }

    function setBroken(bool broken_) external {
        broken = broken_;
    }

    function getPrice(address) external view returns (uint256) {
        require(!broken, "source down");
        return rate;
    }
}
