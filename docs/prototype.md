# Rate provider prototype

The vault calls `RateProviderMiddleware.getRate(asset)`. The result is the number of raw base units per **whole** queried token. Each middleware instance reads the base token's decimals once during proxy initialization and prices that token at par.

| Contract | Use when | Example |
|---|---|---|
| [RateProviderMiddleware](../src/RateProviderMiddleware.sol) | The price is fixed or comes from an adapter | USDC at par with wrapped USDC, aWSTETH and wstETH sharing a provider |
| [StaticCallRateProvider](../src/provider/StaticCallRateProvider.sol) | One getter with fixed arguments returns the quote | Flex conversion, qRAIL mint preview, bounded oracle |

## Deploy the middleware

The [deployment script](../script/DeployMiddleware.s.sol) deploys an implementation with initializers disabled and an OpenZeppelin 5.0.2 transparent upgradeable proxy. The proxy constructor calls `initialize(base, initialAdmin)` atomically. The static call adapter remains a standalone contract.

To simulate a deployment against a chain where the base token exists, set the four environment variables below and run the script without broadcasting.

```sh
forge script script/DeployMiddleware.s.sol:DeployMiddleware --rpc-url "$RPC_URL" \
  --sig "run(address,address,address)" "$BASE_ASSET" "$INITIAL_ADMIN" "$UPGRADE_OWNER"
```

The script returns the implementation, middleware proxy and ProxyAdmin addresses. Configure the vault with the **middleware proxy**. Verify the base, decimals, par quote, initial role grants and ProxyAdmin owner before adding routes.

- `INITIAL_ADMIN` receives both `DEFAULT_ADMIN_ROLE` and `ROUTE_MANAGER_ROLE` at initialization. The admin role manages grants and revocations. Only the manager role can call `setFixedRate`, `setProvider` and `removeRoute`. Rate reads are public.
- To separate duties, grant the manager role to the intended timelock, verify the grant and revoke the initial admin’s manager role. The admin can grant it again, so protect both roles. Grant and verify a successor before removing the last admin.
- `UPGRADE_OWNER` owns the new ProxyAdmin that OpenZeppelin creates for the proxy. Pass the intended governance address here. It can replace the entire pricing implementation, so use a timelock. Upgrades go through `ProxyAdmin.upgradeAndCall`.

**Migration from the Ownable prototype** — Deploy a fresh proxy and verify the routes before switching the vault. A direct implementation upgrade would leave the proxy without role holders because the original initializer has already run.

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
    18, // source decimals
    18  // quote decimals
);
middleware.setProvider(address(strategy), flex, address(strategy));
```

For qRAIL use `previewMint(10 ** shareDecimals)` with both output scales set to RAIL decimals. This preserves the source's upward rounding. For a standard share quote use `convertToAssets(10 ** shareDecimals)` and normalize the underlying decimals to base decimals if the assets are at par.

The getter must return exactly one `uint256`. Downscaling rounds down and a zero result reverts. The adapter cannot distinguish a signed integer from an unsigned one by response length. For signed prices or timestamped feeds such as Chainlink, use a dedicated provider that validates the sign and freshness before returning a quote.

For multi-step pricing, implement a dedicated Solidity `IProvider` and register it with `setProvider`. Preserve the call order and rounding documented in the [compatibility inventory](compatibility.md).

## Verification and limits

```sh
git submodule update --init
forge fmt --check
forge test
```

[Unit tests](../test/unit/RateProvider.t.sol) use mocks. The [mainnet tests](../test/mainnet/StaticCallRateProvider.t.sol) compare ETH and USD quotes against deployed contracts. See the [test instructions](../README.md#tests). The registry cannot verify the economic meaning of a positive quote, detect every external dependency cycle, or enforce bounds on arbitrary sources. Validate units, dependencies, freshness and price bounds before use. The prototype omits basket pricing, automatic discovery, factory metadata facades and vault migration tooling. See the [launch criteria](specification.md#launch-criteria) before migrating a vault.
