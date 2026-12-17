// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

/// @title IOracle
/// @notice Minimal price source interface. It matches the `getPrice(address)` function of Venus's
/// `OracleInterface`, so any contract implementing it can be used as a main, pivot or fallback oracle
/// in a `ResilientOracle`, and any Venus-style oracle can be used as a source here.
interface IOracle {
    /// @notice Returns the price or rate of `asset`, in whatever unit and scale the oracle defines.
    function getPrice(address asset) external view returns (uint256);
}
