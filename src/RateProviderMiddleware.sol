// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IProvider} from "./IProvider.sol";

/// @notice One registry per base denomination. Use a timelock as owner for delayed route changes.
contract RateProviderMiddleware is IProvider, Ownable2Step {
    enum Kind {
        Unset,
        Fixed,
        Provider,
        Alias
    }

    struct Route {
        Kind kind;
        address target;
        uint256 rate;
    }

    address public immutable baseAsset;
    uint8 public immutable baseDecimals;
    mapping(address asset => Route) public routes;
    mapping(address asset => uint256) public aliasCount;

    event RouteChanged(address indexed asset, Route previous, Route current);
    error ReferencedAsset(address asset);

    constructor(address base, address initialOwner) Ownable(initialOwner) {
        if (base.code.length == 0) revert InvalidConfiguration();
        baseAsset = base;
        baseDecimals = IERC20Metadata(base).decimals();
        if (baseDecimals == 0 || baseDecimals > 77) revert InvalidConfiguration();
        Route memory par = Route(Kind.Fixed, address(0), 10 ** uint256(baseDecimals));
        routes[base] = par;
        emit RouteChanged(base, Route(Kind.Unset, address(0), 0), par);
    }

    function setFixedRate(address asset, uint256 rate) external onlyOwner {
        if (rate == 0) revert InvalidRate(asset);
        _set(asset, Route(Kind.Fixed, address(0), rate));
    }

    function setProvider(address asset, IProvider provider) external onlyOwner {
        if (address(provider).code.length == 0 || address(provider) == address(this)) revert InvalidConfiguration();
        _set(asset, Route(Kind.Provider, address(provider), 0));
    }

    /// @notice An alias follows replacements of its reference. Only one hop is allowed.
    function setAlias(address asset, address referenceAsset) external onlyOwner {
        Kind kind = routes[referenceAsset].kind;
        if (asset == referenceAsset || (kind != Kind.Fixed && kind != Kind.Provider)) revert InvalidConfiguration();
        _set(asset, Route(Kind.Alias, referenceAsset, 0));
    }

    function removeRoute(address asset) external onlyOwner {
        if (routes[asset].kind == Kind.Unset) revert UnsupportedAsset(asset);
        _set(asset, Route(Kind.Unset, address(0), 0));
    }

    function _set(address asset, Route memory next) private {
        if (asset == baseAsset || asset == address(0)) revert InvalidConfiguration();
        if (aliasCount[asset] != 0 && (next.kind == Kind.Alias || next.kind == Kind.Unset)) {
            revert ReferencedAsset(asset);
        }
        Route memory old = routes[asset];
        if (old.kind == Kind.Alias) --aliasCount[old.target];
        if (next.kind == Kind.Alias) ++aliasCount[next.target];
        routes[asset] = next;
        // Check the installed path, including the asset binding of a replacement adapter.
        if (next.kind != Kind.Unset) getRate(asset);
        emit RouteChanged(asset, old, next);
    }

    function getRate(address asset) public view returns (uint256) {
        Route memory route = routes[asset];
        if (route.kind == Kind.Alias) {
            asset = route.target;
            route = routes[asset];
        }
        if (route.kind == Kind.Fixed) return route.rate;
        if (route.kind != Kind.Provider) revert UnsupportedAsset(asset);
        uint256 rate = IProvider(route.target).getRate(asset);
        if (rate == 0) revert InvalidRate(asset);
        return rate;
    }
}
