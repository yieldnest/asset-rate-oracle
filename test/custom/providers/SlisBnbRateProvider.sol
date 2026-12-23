// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {RateAdapter} from "../../../src/provider/RateAdapter.sol";

interface IAsBnbMinter {
    function convertToTokens(uint256 amount) external view returns (uint256);
}

interface ISlisBnbManager {
    function convertSnBnbToBnb(uint256 amount) external view returns (uint256);
}

/// @dev Both 18-decimal routes convert their exact slisBNB proceeds through the same manager.
contract SlisBnbRateProvider is RateAdapter {
    ISlisBnbManager public immutable manager;
    IAsBnbMinter public immutable minter;

    /// @param minter_ Use the asBNB minter for asBNB, or zero for an ERC-4626 slisBNB strategy.
    constructor(address token, ISlisBnbManager manager_, IAsBnbMinter minter_) RateAdapter(token) {
        manager = manager_;
        minter = minter_;
    }

    function _read() internal view override returns (uint256) {
        uint256 slisBnb =
            address(minter) == address(0) ? IERC4626(asset).convertToAssets(1e18) : minter.convertToTokens(1e18);
        return manager.convertSnBnbToBnb(slisBnb);
    }
}
