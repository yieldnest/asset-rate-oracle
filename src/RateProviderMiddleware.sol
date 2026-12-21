// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IProvider} from "./IProvider.sol";

/// @notice One registry per base denomination. Use a timelock as owner for delayed route changes.
contract RateProviderMiddleware is IProvider, Ownable2Step {
    struct Route {
        IProvider provider;
        address referenceAsset;
        uint256 fixedRate;
    }

    address public immutable baseAsset;
    uint8 public immutable baseDecimals;
    mapping(address asset => Route) public routes;

    event RouteChanged(address indexed asset, Route previous, Route current);

    constructor(address base, address initialOwner) Ownable(initialOwner) {
        if (base.code.length == 0) revert InvalidConfiguration();
        baseAsset = base;
        baseDecimals = IERC20Metadata(base).decimals();
        if (baseDecimals == 0 || baseDecimals > 77) revert InvalidConfiguration();
        Route memory par;
        par.fixedRate = 10 ** uint256(baseDecimals);
        Route memory empty;
        routes[base] = par;
        emit RouteChanged(base, empty, par);
    }

    function setFixedRate(address asset, uint256 rate) external onlyOwner {
        if (rate == 0) revert InvalidRate(asset);
        _set(asset, Route(IProvider(address(0)), address(0), rate));
    }

    /// @notice Query provider.getRate(referenceAsset) directly, independently of other routes.
    function setProvider(address asset, IProvider provider, address referenceAsset) external onlyOwner {
        if (address(provider).code.length == 0 || address(provider) == address(this) || referenceAsset == address(0)) {
            revert InvalidConfiguration();
        }
        _set(asset, Route(provider, referenceAsset, 0));
    }

    function removeRoute(address asset) external onlyOwner {
        Route memory old = routes[asset];
        if (address(old.provider) == address(0) && old.fixedRate == 0) revert UnsupportedAsset(asset);
        Route memory empty;
        _set(asset, empty);
    }

    function _set(address asset, Route memory next) private {
        if (asset == baseAsset || asset == address(0)) revert InvalidConfiguration();
        Route memory old = routes[asset];
        routes[asset] = next;
        if (address(next.provider) != address(0)) getRate(asset);
        emit RouteChanged(asset, old, next);
    }

    function getRate(address asset) public view returns (uint256) {
        Route memory route = routes[asset];
        if (route.fixedRate != 0) return route.fixedRate;
        if (address(route.provider) == address(0)) revert UnsupportedAsset(asset);
        uint256 rate = route.provider.getRate(route.referenceAsset);
        if (rate == 0) revert InvalidRate(asset);
        return rate;
    }
}
