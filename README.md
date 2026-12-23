# YieldNest Rate Provider

The rate provider quotes one whole token in the raw units of a YieldNest vault’s base asset.

- [Middleware and static call prototype and examples](docs/prototype.md)
- [V1 specification](docs/specification.md)
- [Provider compatibility inventory](docs/compatibility.md)

## Tests

Run `forge test` for the offline unit suite. Each fork profile requires an archive RPC endpoint for its chain. No transactions are broadcast.

| Profile | Block | Environment variable | Tests |
|---|---:|---|---|
| `mainnet` | 26,683,559 | `ETH_MAINNET_RPC_URL` | [Static calls](test/mainnet/StaticCallRateProvider.t.sol) and [custom providers](test/mainnet/CustomRateProviders.t.sol) |
| `bsc` | 141,045,730 | `BSC_MAINNET_RPC_URL` | [BNB Chain custom providers](test/bsc/CustomRateProviders.t.sol) |

```sh
FOUNDRY_PROFILE=mainnet forge test
FOUNDRY_PROFILE=bsc forge test
```

Each case deploys a transparent middleware proxy on the fork and registers a provider. The quote must match both the direct protocol calculation and the provider selected by ynETHx, ynUSDx or ynBNBx at that block.

## Custom provider examples

The [test-only providers](test/custom/providers) inherit `RateAdapter`, which binds an asset and rejects zero rates. Implement `_read()` in base units per whole token, then register the adapter with `middleware.setProvider(asset, adapter, asset)`.

| Example | What it demonstrates |
|---|---|
| [Smokehouse and ynFlex](test/custom/providers/WstEthStrategyRateProvider.sol) | Pass the exact wstETH amount from the vault to Lido. |
| [asBNB and slisBNB strategy](test/custom/providers/SlisBnbRateProvider.sol) | Convert via the minter or ERC-4626, then price the proceeds through Lista. |
| [sfrxETH](test/custom/providers/SfrxEthRateProvider.sol) | Combine share price and the frxETH oracle with one rounding step. |
| [FXBASE](test/custom/providers/FxBaseRateProvider.sol) | Price the 18-decimal fxUSD and 6-decimal USDC redemption legs separately. |
| [FXSAVE](test/custom/providers/FxSaveRateProvider.sol) | Register FXBASE first, then reuse its quote through the middleware. Keep dependencies acyclic. |
| [Retired Curve connector](test/custom/providers/CurveConnectorRateProvider.sol) | Decode the signed quote for historical comparison only. The legacy formula ignores freshness. |
