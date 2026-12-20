// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

/// @title ICappedOracle
/// @notice The hook Venus's `ResilientOracle` calls on a main oracle before reading it. Matches Venus's
/// `ICappedOracle`.
interface ICappedOracle {
    /// @notice Moves the oracle's reference point forward if it is due. Must be safe for anyone to call.
    function updateSnapshot() external;

    /// @notice True when the source rate is above the upper bound.
    function isCapped() external view returns (bool);
}
