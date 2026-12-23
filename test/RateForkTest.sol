// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {IProvider} from "../src/IProvider.sol";
import {RateProviderMiddleware} from "../src/RateProviderMiddleware.sol";
import {RateAdapter} from "../src/provider/RateAdapter.sol";

interface ILegacyVault {
    function provider() external view returns (IProvider);
}

abstract contract RateForkTest is Test {
    RateProviderMiddleware internal middleware;
    IProvider internal legacy;

    function _setup(uint256 chainId, address vault, address base) internal {
        assertEq(block.chainid, chainId);
        legacy = ILegacyVault(vault).provider();
        middleware = RateProviderMiddleware(
            address(
                new TransparentUpgradeableProxy(
                    address(new RateProviderMiddleware()),
                    address(this),
                    abi.encodeCall(RateProviderMiddleware.initialize, (base, address(this)))
                )
            )
        );
        assertEq(middleware.baseDecimals(), 18);
    }

    function _check(RateAdapter adapter, uint256 expected) internal {
        address asset = adapter.asset();
        middleware.setProvider(asset, adapter, asset);
        _assertQuote(asset, expected);
    }

    function _assertQuote(address asset, uint256 expected) internal view {
        assertGt(expected, 0);
        uint256 actual = middleware.getRate(asset);
        assertEq(actual, expected, "protocol quote");
        assertEq(actual, legacy.getRate(asset), "legacy provider");
    }
}
