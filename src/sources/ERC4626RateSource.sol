// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {IOracle} from "../interfaces/IOracle.sol";

/// @title ERC4626RateSource
/// @notice Example source: the rate of an ERC-4626 vault share in its underlying asset.
/// @dev Stateless, so one deployment serves every ERC-4626 asset. The result is the amount of
/// underlying, in the underlying's decimals, that one whole share converts to.
contract ERC4626RateSource is IOracle {
    function getPrice(address asset) external view returns (uint256) {
        return IERC4626(asset).convertToAssets(10 ** IERC4626(asset).decimals());
    }
}
