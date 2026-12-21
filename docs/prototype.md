# Rate provider prototype

The vault calls `RateProviderMiddleware.getRate(asset)`. The result is the number of raw base units per **whole** queried token. Each middleware instance reads the base token's decimals once during proxy initialization and prices that token at par.

| Contract | Use when | Example |
|---|---|---|
| [RateProviderMiddleware](../src/RateProviderMiddleware.sol) | The price is fixed or comes from an adapter | USDC at par with wrapped USDC, aWSTETH and wstETH sharing a provider |
| [StaticCallRateProvider](../src/provider/StaticCallRateProvider.sol) | One getter with fixed arguments returns the quote | Flex conversion, qRAIL mint preview, bounded oracle |
| [CompositeRateProvider](../src/provider/CompositeRateProvider.sol) | Two independent rates must be combined | Multiply a share price by an underlying exchange rate |
| [ChainedRateProvider](../src/provider/ChainedRateProvider.sol) | The second call needs the actual output of the first | Convert vault shares to wstETH, then wstETH to stETH |

## Deploy the middleware

The [deployment script](../script/DeployMiddleware.s.sol) deploys an implementation with initializers disabled and an OpenZeppelin 5.0.2 transparent upgradeable proxy. The proxy constructor calls `initialize(base, routeOwner)` atomically. The three pricing adapters remain standalone contracts.

To simulate a deployment against a chain where the base token exists, set the four environment variables below and run the script without broadcasting.

```sh
forge script script/DeployMiddleware.s.sol:DeployMiddleware --rpc-url "$RPC_URL" \
  --sig "run(address,address,address)" "$BASE_ASSET" "$ROUTE_OWNER" "$UPGRADE_OWNER"
```

The script returns the implementation, middleware proxy and ProxyAdmin addresses. Configure the vault with the **middleware proxy**. Verify the base, decimals, par quote and both owners before adding routes.

- `ROUTE_OWNER` controls the registry through two-step ownership. Route changes take effect immediately unless the owner enforces a delay.
- `UPGRADE_OWNER` owns the new ProxyAdmin that OpenZeppelin creates for the proxy. Pass the intended governance address here. It can replace the entire pricing implementation, so use a timelock. Upgrades go through `ProxyAdmin.upgradeAndCall`.

The base and scale have no setters. Preserve the ERC-7201 storage namespace and field order on upgrades. Append new fields and test the upgrade against the previous implementation. An existing standalone middleware requires a fresh proxy, route registration and rate comparisons before changing the vault's provider.

## Configuration

- `setFixedRate(asset, rate)` sets a positive price in base units. A par quote for USDC in an 18-decimal wrapped USDC vault is `1e18`.
- `setProvider(asset, provider, referenceAsset)` registers a source and checks its quote. Pass the asset itself as the reference for standard routes. For a documented 1:1 relationship, both routes can call the same provider with the same reference.
- `removeRoute(asset)` rejects the base. Check vault holdings and external dependencies separately before removal.

```solidity
middleware.setProvider(WSTETH, lidoProvider, WSTETH);
middleware.setProvider(AWSTETH, lidoProvider, WSTETH);
```

Each route calls `lidoProvider.getRate(WSTETH)` directly. Replacing or removing the WSTETH route leaves AWSTETH unchanged. Update both routes when migrating the provider.

Inspect `routes(asset)` and the adapter getters. Track `RouteChanged` to reconstruct the registry. A failed registration rolls back the change. A later source failure propagates to the vault.

## Example routes

For a factory Flex strategy with six share decimals and six underlying decimals, preserve the factory's large input. The output already has the desired 18-decimal precision.

```solidity
StaticCallRateProvider flex = new StaticCallRateProvider(
    address(strategy),
    address(strategy),
    abi.encodeCall(IERC4626.convertToAssets, (1e18)),
    StaticCallRateProvider.Output({
        words: 1,
        rateIndex: 0,
        signedRate: false,
        sourceDecimals: 18,
        quoteDecimals: 18,
        timestampIndex: 0,
        maxAge: 0
    })
);
middleware.setProvider(address(strategy), flex, address(strategy));
```

For qRAIL use `previewMint(10 ** shareDecimals)` with both output scales set to RAIL decimals. This preserves the source's upward rounding. For a standard share quote use `convertToAssets(10 ** shareDecimals)` and normalize the underlying decimals to base decimals if the assets are at par.

Static calls check the exact response length in 32-byte words. Indices start at zero. Use a fixed ABI tuple and configure signedness explicitly. A nonzero `maxAge` enables a Unix timestamp check in seconds. Downscaling rounds down. A result of zero reverts.

For independent rates, configure two provider and asset pairs. Product returns `floor(a * b / scale)`. Ratio returns `floor(a * scale / b)`. Both use full-precision multiplication. For a dependent conversion, configure two single-argument unsigned integer getters and an initial input. The first result passes unchanged to the second getter, which must return the final units.

## Verification and limits

```sh
git submodule update --init
forge fmt --check
forge test
```

[Local tests](../test/RateProvider.t.sol) use mocks. The registry cannot verify the economic meaning of a positive quote, detect every external dependency cycle, or enforce bounds on arbitrary sources. Validate units, dependencies, freshness and price bounds before use. The prototype omits basket pricing, automatic discovery, factory metadata facades and deployment tooling. See the [launch criteria](specification.md#launch-criteria) before migrating a vault.
