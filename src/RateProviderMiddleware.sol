// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IProvider} from "./IProvider.sol";

/// @notice One registry per base denomination. Use a timelock for role administration and route changes.
contract RateProviderMiddleware is IProvider, AccessControlUpgradeable {
    bytes32 public constant ROUTE_MANAGER_ROLE = keccak256("ROUTE_MANAGER_ROLE");

    struct Route {
        IProvider provider;
        address referenceAsset;
        uint256 fixedRate;
    }

    /// @custom:storage-location erc7201:yieldnest.storage.RateProviderMiddleware
    struct MiddlewareStorage {
        address baseAsset;
        uint8 baseDecimals;
        mapping(address asset => Route) routes;
    }

    // keccak256(abi.encode(uint256(keccak256("yieldnest.storage.RateProviderMiddleware")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant STORAGE_LOCATION = 0x180e906e4fe6d28e45024039bcccecdf81ab6d710b5f9203de759b7ef7a2ed00;

    function _middlewareStorage() private pure returns (MiddlewareStorage storage store) {
        assembly ("memory-safe") {
            store.slot := STORAGE_LOCATION
        }
    }

    event RouteChanged(address indexed asset, Route previous, Route current);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Pass this call as the transparent proxy's constructor data.
    function initialize(address base, address initialAdmin) external initializer {
        __AccessControl_init();
        if (initialAdmin == address(0) || base.code.length == 0) revert InvalidConfiguration();
        uint8 decimals = IERC20Metadata(base).decimals();
        if (decimals == 0 || decimals > 77) revert InvalidConfiguration();

        _grantRole(DEFAULT_ADMIN_ROLE, initialAdmin);
        _grantRole(ROUTE_MANAGER_ROLE, initialAdmin);

        MiddlewareStorage storage store = _middlewareStorage();
        store.baseAsset = base;
        store.baseDecimals = decimals;
        Route memory par;
        par.fixedRate = 10 ** uint256(decimals);
        Route memory empty;
        store.routes[base] = par;
        emit RouteChanged(base, empty, par);
    }

    function baseAsset() public view returns (address) {
        return _middlewareStorage().baseAsset;
    }

    function baseDecimals() external view returns (uint8) {
        return _middlewareStorage().baseDecimals;
    }

    function routes(address asset)
        external
        view
        returns (IProvider provider, address referenceAsset, uint256 fixedRate)
    {
        Route storage route = _middlewareStorage().routes[asset];
        return (route.provider, route.referenceAsset, route.fixedRate);
    }

    function setFixedRate(address asset, uint256 rate) external onlyRole(ROUTE_MANAGER_ROLE) {
        if (rate == 0) revert InvalidRate(asset);
        _set(asset, Route(IProvider(address(0)), address(0), rate));
    }

    /// @notice Query provider.getRate(referenceAsset) directly, independently of other routes.
    function setProvider(address asset, IProvider provider, address referenceAsset)
        external
        onlyRole(ROUTE_MANAGER_ROLE)
    {
        if (address(provider).code.length == 0 || address(provider) == address(this) || referenceAsset == address(0)) {
            revert InvalidConfiguration();
        }
        _set(asset, Route(provider, referenceAsset, 0));
    }

    function removeRoute(address asset) external onlyRole(ROUTE_MANAGER_ROLE) {
        Route memory old = _middlewareStorage().routes[asset];
        if (address(old.provider) == address(0) && old.fixedRate == 0) revert UnsupportedAsset(asset);
        Route memory empty;
        _set(asset, empty);
    }

    function _set(address asset, Route memory next) private {
        if (asset == baseAsset() || asset == address(0)) revert InvalidConfiguration();
        Route memory old = _middlewareStorage().routes[asset];
        _middlewareStorage().routes[asset] = next;
        if (address(next.provider) != address(0)) getRate(asset);
        emit RouteChanged(asset, old, next);
    }

    function getRate(address asset) public view returns (uint256) {
        Route memory route = _middlewareStorage().routes[asset];
        if (route.fixedRate != 0) return route.fixedRate;
        if (address(route.provider) == address(0)) revert UnsupportedAsset(asset);
        uint256 rate = route.provider.getRate(route.referenceAsset);
        if (rate == 0) revert InvalidRate(asset);
        return rate;
    }
}
