// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

interface IProvider {
    error UnsupportedAsset(address asset);
    error InvalidRate(address asset);
    error InvalidConfiguration();

    /// @return Raw quote units per whole asset. The middleware quotes in vault base units.
    function getRate(address asset) external view returns (uint256);
}
