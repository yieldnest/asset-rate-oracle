# YieldNest asset rates

[RateProviderMiddleware](src/RateProviderMiddleware.sol) routes each vault asset to an approved provider through `getRate(asset)`. [BoundedRateOracle](src/BoundedRateOracle.sol) applies growth limits to a single source through `getPrice(asset)`. Both components can be deployed independently.

**Status: v0.1.0 in development. Not audited. Do not use in production.**

## Rate provider

The rate provider quotes one whole token in the raw units of a YieldNest vault’s base asset.

- [Middleware and static call prototype and examples](docs/prototype.md)
- [V1 specification](docs/specification.md)
- [Provider compatibility inventory](docs/compatibility.md)

### Route a bounded rate to a vault

When the oracle already quotes raw vault base units per whole share, use the static adapter with matching decimals. The caller must have the middleware's route manager role.

```solidity
uint8 decimals = middleware.baseDecimals();
StaticCallRateProvider adapter = new StaticCallRateProvider(
    asset, address(oracle), abi.encodeCall(oracle.getPrice, (asset)), decimals, decimals
);
middleware.setProvider(asset, adapter, asset);
```

The vault reads `middleware.getRate(asset)`. The adapter passes through capped rates and propagates reverts. Schedule `oracle.updateSnapshot()` separately. Decimal scaling alone cannot convert a different quote asset to the vault base.

## Bounded rate oracle

`BoundedRateOracle` wraps one rate source for one asset and applies a configurable action when the rate leaves a time-dependent band. Each bound has its own starting value. Both use the same checkpoint time.

```
upper(t) = upperAnchor × (1 + upperGrowthRate × elapsed / 1 year)
lower(t) = max(0, lowerAnchor × (1 + lowerGrowthRate × elapsed / 1 year))
```

Initialization and guardian recovery set the anchors to the live rate plus and minus the configured margins. A due in-band snapshot can **only tighten** the accrued band.

```
newUpper = min(upper(t), source × (1 + upperMargin))
newLower = max(lower(t), source × (1 − lowerMargin))
```

For example, with an accrued band of 99.16 to 101.83, a source of 101.50 and 1% margins, the floor rises to 100.485 and the ceiling stays at 101.83. The floor rounds up and the ceiling rounds down in source units. If rounding would cross the bounds, the floor is limited to the ceiling.

- **Two growth rates.** `upperGrowthRate` is the fastest the asset may appreciate. `lowerGrowthRate` is signed: positive requires a minimum growth, zero holds the floor flat, negative allows a loss rate.
- **Any source.** The source is any contract with `getPrice(address asset)`. The oracle returns the source's value in the source's own unit and scale.

## Behaviour outside the band

Each side is configured independently with a `BoundAction`:

| Action | Above the upper bound | Below the lower bound |
|---|---|---|
| `Cap` | Returns the upper bound | Returns the lower bound |
| `Revert` | Reverts with `RateAboveUpperBound` | Reverts with `RateBelowLowerBound` |
| `Ignore` | Returns the source rate | Returns the source rate |

`Ignore` affects only `getPrice()`. Breaches still freeze snapshots, `status()` still reports either breach, and `isCapped()` still signals an upper breach. A zero or reverting source still fails the read.

A revert clears by itself once the source rate is back inside the band. `status()` reports the source rate, both bounds and the band state without reverting, for monitoring.

For vault share accounting, `Cap` above and `Revert` below is the conservative setting: an inflated rate is limited, and a collapsed rate stops reads until someone looks at it.

## How the bounds move

| Path | Who | What it does |
|---|---|---|
| `updateSnapshot()` | Anyone after `rollInterval` | Tightens on an in-band rate, including either edge. During a breach both anchors and the clock stay unchanged while growth continues. A due roll can succeed immediately on recovery. |
| `acceptRate(minRate, maxRate)` | `GUARDIAN_ROLE` | Resets both anchors around the validated live rate and restarts the clock. |
| `setGrowthRates` | `CONFIG_ROLE` | Saves both accrued bounds and restarts the clock with the new growth rates, even during a breach. |
| `setMargins` | `CONFIG_ROLE` | Changes margins for future snapshots and resets. Leaves current anchors and time unchanged. |

Read `bounds()` for the live limits. `referenceRate()` records the last accepted observation and cannot reconstruct the band alone. `referenceTimestamp()` marks the last growth checkpoint and starts the roll interval. Each checkpoint emits `BoundsCheckpointed`.

## Recovery

When the source rate has really moved outside the band, after a real loss or a legitimate jump:

1. Reads revert or return the bound, depending on the configured action. `status()` shows the breach.
2. The guardian reviews the new rate off-chain.
3. The guardian calls `acceptRate(minRate, maxRate)` with a tight range around the reviewed rate. If the rate has moved again, the call reverts and nothing changes.
4. The reference is now the accepted rate, and the band restarts from it.

If the source itself is broken, the source manager replaces it with `setSource(newSource)`. The old source is not read, so the call works during an outage. Growth and margin changes also work during a source outage. The swap leaves the reference and the band untouched, so the new source is held to the existing band from its first read and a swap cannot be used to jump the rate. If the new source legitimately reports a rate outside the band, the guardian adopts it afterwards with `acceptRate`.

## Controls

| Function | Role | Limits |
|---|---|---|
| `setGrowthRates(upper, lower)` | `CONFIG_ROLE` | Each at most 10,000% a year in absolute value; lower must not exceed upper |
| `setMargins(upper, lower)` | `CONFIG_ROLE` | Each at most 100%. A 100% lower margin allows a zero floor on reset |
| `setRollInterval(seconds)` | `CONFIG_ROLE` | Any interval, including zero for same-block snapshots |
| `setBoundActions(upper, lower)` | `CONFIG_ROLE` | `Cap`, `Revert` or `Ignore` per side |
| `acceptRate(minRate, maxRate)` | `GUARDIAN_ROLE` | Live rate must be inside the range |
| `setSource(newSource)` | `SOURCE_MANAGER_ROLE` | Non-zero, different from the current source, and already reporting a non-zero rate for the asset |

`initialize` grants only `DEFAULT_ADMIN_ROLE`, to the admin address. The admin grants the other three roles. Put `CONFIG_ROLE` behind a timelock if parameter changes should be delayed. `SOURCE_MANAGER_ROLE` replaces what the band is protecting, so grant it to a governance timelock. The oracle itself imposes no delay.

## Deployment and upgrades

`BoundedRateOracle` is an implementation contract. Deploy it once, then deploy one proxy per asset and pass the `initialize(asset, source, admin, config)` call as the proxy's init data, so deployment and initialisation happen in one transaction. The implementation's own initialiser is disabled.

- The contract has no upgrade logic of its own, so it works behind a transparent proxy (what the tests use) or a beacon proxy. The power to upgrade sits with the proxy admin's owner, separate from the three roles above. Whoever holds it can change any behaviour, so it should be a timelock or multisig.
- All state lives in one ERC-7201 namespaced struct (`yieldnest.storage.BoundedRateOracle`). A new version may only append fields to that struct.
- `initialize` reads the source, so the source must already return a non-zero rate for the asset.

Proxies upgraded from the single-reference layout derive the original anchors from the stored reference and margins until the first checkpoint or margin change. Existing proxies may retain a synthetic reference from a previous breach until the next accepted observation.

## Using it with Venus's ResilientOracle

For YieldNest vault accounting, register the `BoundedRateOracle` proxy as the **main** oracle for the share token. It limits how far one source can move over time. [Venus's ResilientOracle](https://github.com/VenusProtocol/oracle/blob/main/contracts/ResilientOracle.sol#L307-L437) compares the resulting rate with other sources and selects the price the consumer receives.

```text
ERC4626RateSource → BoundedRateOracle (main) ──┐
Independent valuation (pivot) ─────────────────┼→ ResilientOracle → YieldNest
Alternative rate source (fallback) ────────────┘
```

### Configure the feeds

- **Use the same unit and scale across all three feeds.** For a rate-only deployment, each feed could return USDC base units per whole vault share. For example, 1.05 USDC per share is `1_050_000` with six USDC decimals. Use independent valuations where available. Two adapters reading the same vault cannot detect a shared valuation error.
- **For Venus lending markets**, put a USD conversion adapter between the bounded oracle and the main oracle slot. Multiply the bounded share rate by the underlying asset's USD price and normalize to `36 - shareDecimals` decimal places. Forward `updateSnapshot()` to the bounded oracle. The [ERC-4626 source](src/sources/ERC4626RateSource.sol) alone returns underlying units per share.
- **Configure the cross-check separately.** Set the acceptable price ratios in Venus's `BoundValidator` and enforce freshness in each source adapter. The growth rates and margins only govern the bounded feed.

### Update and read

```solidity
resilient.updateAssetPrice(shareToken);
uint256 price = resilient.getPrice(shareToken);
```

For a Venus vToken, use `updatePrice(vToken)` followed by `getUnderlyingPrice(vToken)`. The update calls `updateSnapshot()` on the enabled main oracle unless the price is already cached for the transaction. Reads alone never roll the bounds. Schedule separate updates for any bounded pivot or fallback.

### What happens on a breach

| Main oracle action | What ResilientOracle receives |
|---|---|
| `Cap` | The breached bound, subject to cross-checking |
| `Ignore` | The live source rate, subject to cross-checking |
| `Revert` | No usable main price. A fallback can still pass validation against the pivot. |

With the pivot enabled, Venus first checks main against pivot, then fallback against pivot. If neither passes, it can still return main when main and fallback agree. With the pivot disabled, a valid main price passes directly. If no price qualifies, the read reverts.

**A main-oracle breach does not guarantee a vault pause.** The fallback can return a price outside the main oracle's band. If the vault must stop on a breach, enforce that policy at the consumer before accepting the resolved price.

The [integration tests](test/unit/BoundedRateOracle.t.sol) exercise snapshot updates and failover through a [local harness](test/mocks/ResilientOracleLike.sol). They do not run against a deployed Venus instance.

## Things to know before choosing parameters

- **A roll samples the spot rate.** A temporary in-band dip can tighten the ceiling and a spike can raise the floor. A positive lower growth rate can eventually reject a flat source even with frequent rolls.
- **Growth is linear between checkpoints** and compounds across them. Checkpoint frequency and integer rounding affect realized growth, especially for low-precision rates.
- **Growth rates are set by hand.** Nothing derives them from the asset's history.
- **This oracle bounds one source over time.** It does not compare sources with each other; use it behind `ResilientOracle` or a similar cross-check for that.

## Layout

```
src/RateProviderMiddleware.sol         vault rate registry
src/provider/                          rate adapters
script/DeployMiddleware.s.sol          middleware deployment
src/BoundedRateOracle.sol              the oracle
src/interfaces/                        IOracle, ICappedOracle, IBoundedRateOracle
src/sources/ERC4626RateSource.sol      example source for ERC-4626 share rates
test/unit/                             offline unit, fuzz and integration tests
docs/price-stable-oracle-research.md   research behind the design
```

## Build and test

```
git submodule update --init --recursive
forge build
forge test
```

Requires Foundry. Compiled with Solidity 0.8.24.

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

## Research

- [Price-stable oracle module](docs/price-stable-oracle-research.md): survey of bounded rate oracles (Aave CAPO, Venus, Fluid, Gearbox, Mellow, Veda, Makina, Lagoon, IPOR, Yearn), requirements tied to past incidents, and a recommended design.
