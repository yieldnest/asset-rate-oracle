# Asset rate oracle

Bounded rate oracle for YieldNest vault assets priced against a base asset (ETH, BNB, USDC).

**Status: v0.1.0 in development. Not audited. Do not use in production.**

## What it does

`BoundedRateOracle` wraps one rate source for one asset and only trusts it inside a band that grows over time. The band is anchored on a reference rate recorded at a reference time:

```
upper(t) = reference × (1 + upperMargin) × (1 + upperGrowthRate × elapsed / 1 year)
lower(t) = reference × (1 − lowerMargin) × (1 + lowerGrowthRate × elapsed / 1 year)
```

- **Two growth rates.** `upperGrowthRate` is the fastest the asset may appreciate. `lowerGrowthRate` is signed: positive requires a minimum growth, zero holds the floor flat, negative allows a loss rate.
- **Margins.** A fixed percentage of room on each side at the moment the reference is set. Without it the band would have zero width right after a roll, and a source that updates in daily steps would breach it at once.
- **Any source.** The source is any contract with `getPrice(address asset)`. The oracle returns the source's value in the source's own unit and scale.

## Behaviour outside the band

Each side is configured independently with a `BoundAction`:

| Action | Above the upper bound | Below the lower bound |
|---|---|---|
| `Cap` | Returns the upper bound | Returns the lower bound |
| `Revert` | Reverts with `RateAboveUpperBound` | Reverts with `RateBelowLowerBound` |

A revert clears by itself once the source rate is back inside the band. `status()` reports the source rate, both bounds and the band state without reverting, for monitoring.

For vault share accounting, `Cap` above and `Revert` below is the conservative setting: an inflated rate is limited, and a collapsed rate stops reads until someone looks at it.

## How the reference moves

| Path | Who | What it does |
|---|---|---|
| `updateSnapshot()` | Anyone, once `rollInterval` has passed | In band: the reference becomes the source rate. Out of band: the reference is re-anchored so the breached bound carries on from its current value. An out-of-band rate is never adopted. |
| `acceptRate(minRate, maxRate)` | `GUARDIAN_ROLE` | Adopts the live source rate as the new reference, whatever the band says. Succeeds only if the live rate is inside the range the guardian signed off on. |
| `setGrowthRates`, `setMargins` | `CONFIG_ROLE` | Re-anchor first, then store the new values, so new parameters apply from now and never retroactively. |

## Recovery

When the source rate has really moved outside the band, after a real loss or a legitimate jump:

1. Reads revert or return the bound, depending on the configured action. `status()` shows the breach.
2. The guardian reviews the new rate off-chain.
3. The guardian calls `acceptRate(minRate, maxRate)` with a tight range around the reviewed rate. If the rate has moved again, the call reverts and nothing changes.
4. The reference is now the accepted rate, and the band restarts from it.

If the source itself is broken, the source manager replaces it with `setSource(newSource)`. The old source is not read, so the call works during an outage. Until then the parameter setters fail, because they read the source. The swap leaves the reference and the band untouched, so the new source is held to the existing band from its first read and a swap cannot be used to jump the rate. If the new source legitimately reports a rate outside the band, the guardian adopts it afterwards with `acceptRate`.

## Controls

| Function | Role | Limits |
|---|---|---|
| `setGrowthRates(upper, lower)` | `CONFIG_ROLE` | Each at most 1000% a year in absolute value; lower must not exceed upper |
| `setMargins(upper, lower)` | `CONFIG_ROLE` | Each at most 50% |
| `setRollInterval(seconds)` | `CONFIG_ROLE` | At least 1 hour |
| `setBoundActions(upper, lower)` | `CONFIG_ROLE` | `Cap` or `Revert` per side |
| `acceptRate(minRate, maxRate)` | `GUARDIAN_ROLE` | Live rate must be inside the range |
| `setSource(newSource)` | `SOURCE_MANAGER_ROLE` | Non-zero, different from the current source, and already reporting a non-zero rate for the asset |

`initialize` grants only `DEFAULT_ADMIN_ROLE`, to the admin address. The admin grants the other three roles. Put `CONFIG_ROLE` behind a timelock if parameter changes should be delayed. `SOURCE_MANAGER_ROLE` replaces what the band is protecting, so it should sit behind a timelock or multisig.

## Deployment and upgrades

`BoundedRateOracle` is an implementation contract. Deploy it once, then deploy one proxy per asset and pass the `initialize(asset, source, admin, config)` call as the proxy's init data, so deployment and initialisation happen in one transaction. The implementation's own initialiser is disabled.

- The contract has no upgrade logic of its own, so it works behind a transparent proxy (what the tests use) or a beacon proxy. The power to upgrade sits with the proxy admin's owner, separate from the three roles above. Whoever holds it can change any behaviour, so it should be a timelock or multisig.
- All state lives in one ERC-7201 namespaced struct (`yieldnest.storage.BoundedRateOracle`). A new version may only append fields to that struct.
- `initialize` reads the source, so the source must already return a non-zero rate for the asset.

## Using it with Venus's ResilientOracle

The oracle implements `getPrice(address)` and `updateSnapshot()`, the two functions `ResilientOracle` calls on its oracles, so it can be set as a main, pivot or fallback oracle. `ResilientOracle` calls `updateSnapshot()` before reading, which keeps the reference rolling without a keeper.

With `Revert` configured, a breach makes this oracle's read fail, and `ResilientOracle` then tries its fallback against its pivot.

The tests exercise this flow against a harness that reproduces `ResilientOracle`'s call order. They do not run against the Venus contracts themselves.

## Things to know before choosing parameters

- **The margin is granted again at every in-band roll.** An asset that climbs by exactly the margin plus the allowed growth each interval stays in band. The long-run ceiling is therefore about `upperGrowthRate + upperMargin / rollInterval`, and the same holds downward. A 0.5% margin with a 30-day interval adds about 6% a year. Keep margins small or intervals long.
- **A roll is a spot read.** A rate that is briefly depressed when the roll happens pulls the reference down, and the real rate can then be capped until growth catches up.
- **Growth is linear between rolls** and compounds across them.
- **Growth rates are set by hand.** Nothing derives them from the asset's history.
- **This oracle bounds one source over time.** It does not compare sources with each other; use it behind `ResilientOracle` or a similar cross-check for that.

## Layout

```
src/BoundedRateOracle.sol              the oracle
src/interfaces/                        IOracle, ICappedOracle, IBoundedRateOracle
src/sources/ERC4626RateSource.sol      example source for ERC-4626 share rates
test/BoundedRateOracle.t.sol           unit, fuzz and integration tests
docs/price-stable-oracle-research.md   research behind the design
```

## Build and test

```
git submodule update --init --recursive
forge build
forge test
```

Requires Foundry. Compiled with Solidity 0.8.24.

## Research

- [Price-stable oracle module](docs/price-stable-oracle-research.md): survey of bounded rate oracles (Aave CAPO, Venus, Fluid, Gearbox, Mellow, Veda, Makina, Lagoon, IPOR, Yearn), requirements tied to past incidents, and a recommended design.
