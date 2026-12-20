# Notes: making the bounded rate oracle a reusable component

> Historical notes on the single-reference implementation. The [current design](bounded-rate-oracle-decisions.md) implements the tightening rule proposed in section 5. Gas measurements below predate that change.

Date: 17 December 2026. Status: design notes, nothing here is built unless stated.

These notes follow the survey in [price-stable-oracle-research.md](price-stable-oracle-research.md). They record what would have to change for `BoundedRateOracle` to be adopted by other teams, not only deployed by YieldNest. They assume audits are done.

## 1. Where the contract stands

- One contract per asset wraps any source exposing `getPrice(address)` and applies a lower and an upper bound that each grow at their own yearly rate.
- Each side either caps or reverts. A guardian can accept an out-of-band rate. Parameter changes apply from now, not retroactively.
- The source can be replaced by a source manager role without moving the band.
- **As built it is a jump limiter, not a growth limiter.** Each in-band roll re-centres the band on the live rate and grants the margins again, so the growth rates only bind during a breach. See section 5 and section 9.9 of the research document.
- It is deployed behind a proxy, with state in one ERC-7201 struct.
- It is unaudited and has only been tested against a stand-in for Venus's `ResilientOracle`.

## 2. How it relates to the Venus stack

Venus composes three layers. For a token such as wstETH the calls run:

```
Lending market
  -> DeviationBoundedOracle.getBoundedPrices(vToken)
       -> ResilientOracle.getPrice(asset)
            -> main oracle: capped token oracle (CorrelatedTokenOracle)
                 -> reads the exchange rate, applies the upper growth cap
                 -> ResilientOracle.getPrice(underlying)   (a different asset, so not circular)
            -> pivot and fallback oracles, compared through BoundValidator
```

Checked in the Venus source; deployment files for all three exist under `deployments/bscmainnet` in the Venus oracle repo. Not checked: whether the live markets read through `DeviationBoundedOracle`, or which assets have it enabled.

What each layer gives as a floor on the rate:

| Layer | Floor |
|---|---|
| `CorrelatedTokenOracle` | None. Upper cap only. |
| `BoundValidator` | Relative only: within a fixed ratio of a second source. No floor if both sources fall together. |
| `DeviationBoundedOracle` | Debt price only (`max(spot, windowMax)`). Collateral price follows a drop down. Trigger is 5% at minimum. |

So chaining the Venus pieces gives an upper growth cap and a source cross-check, but no growth-based floor. `BoundedRateOracle` fits in the bottom layer, in place of the upper-only cap.

Compatibility notes:

- `ResilientOracle` calls `getPrice(asset)` in a try/catch and `updateSnapshot()` on the main oracle. `BoundedRateOracle` implements both, and a revert from it is treated as an invalid price, which triggers failover to the fallback.
- `ResilientOracle` does no unit conversion. Venus registers USD oracles by convention, but the contract returns whatever unit its oracles use. Registering rate oracles in one's own instance returns rates. Units only matter when mixing with USD feeds for the same asset, or when a consumer needs USD.
- `DeviationBoundedOracle` is keyed by Venus market token and is not a general layer.
- Vault share rates usually have one source, so a three-source cross-check adds little: oracles reading the same contract always agree.

## 3. Composability rules

Keep every layer on one interface and give each layer one job:

1. Source adapter: reads the raw rate. No logic, no state.
2. `BoundedRateOracle`: the two-sided growth band, per asset.
3. Cross-check (optional): `ResilientOracle` and `BoundValidator`, where a second independent source exists.
4. Unit conversion (optional): rate times underlying price.
5. Consumer adapter: the shape the consumer expects.

Rules:

- Bound the rate before converting units. A growth band on a volatile USD price is meaningless.
- Use `Revert` under a cross-checker (it becomes failover) and `Cap` when standing alone.
- Every wrapper must forward `updateSnapshot()`, or the reference stops rolling and the band widens without limit.
- For the lower bound, prefer `Revert`. Capping at the floor after a real loss lets early withdrawers exit at an inflated rate.

## 4. Gas

Measured with `forge test --gas-report`, through a transparent proxy, cold access, with a mock source that costs almost nothing:

| Call | Gas |
|---|---|
| `getPrice` | about 37,000 |
| `updateSnapshot` when it rolls | about 40,000 |
| `updateSnapshot` before the interval | about 4,600 |
| `setGrowthRates` | about 50,000 |

About 21,000 of the read cost is roughly ten cold storage reads, because the config is stored as full-width values. Packing the config into one slot and the reference into another would bring this to about four reads, saving roughly 12,000 gas per read (estimate, not measured).

The cost repeats per layer and per asset. A full Venus-style stack is estimated at 100,000 to 200,000 gas per price; this was not measured.

## 5. Changes for reuse, in order of impact

1. **Adapters for the interfaces consumers already use.** Output: Chainlink feed (`latestRoundData`), Morpho `price()`, Euler `getQuote`, Balancer `getRate()`. Input: ERC-4626, Chainlink feeds, Balancer-style rate providers. The Venus interface alone is a minority.
2. **A permissionless factory.** Anyone deploys an instance for their asset; integrators only check that it came from the canonical factory. It doubles as a registry.
3. **An immutable variant next to the upgradeable one.** An upgrade key is usually disqualifying for a shared oracle. Move the logic to an abstract base with two shells: immutable for public use, proxied for YieldNest's own vaults.
4. **The band maths as a library.** Lets others embed the formula, for example at vault level, instead of using a standalone wrapper.
5. **Fix known weaknesses before the storage layout freezes.**
   - **The margin is re-granted at each in-band roll, on both sides.** This is the most serious weakness. The effective limit is the margin divided by the roll interval, not the growth rate. Measured with 0.5% margins and a daily roll: a rate moving 0.4% a day went from 1.20 to 5.15 upward, and to 0.28 downward, in a year with no breach. Venus's `CorrelatedTokenOracle` has the same property on its upper side; Fluid, Aave CAPO, Lagoon and Makina do not.
   - **Proposed fix, not built:** store the two bounds themselves and let a roll only tighten them, `upper = min(upper grown at its rate, rate × (1 + upperMargin))` and `lower = max(lower grown at its rate, rate × (1 − lowerMargin))`. The ceiling could then never rise faster than its growth rate, a missed roll would only mean a looser band, and the setters would no longer need to read the source. This is Fluid's model with a signed floor rate added. Fluid's banked allowance for step-wise sources is worth considering in place of the margin.
   - The roll is a spot read, so one manipulated in-band reading becomes the reference.
   - Storage is not packed (section 4).
   - There is a single output; lending markets want a conservative pair (min for collateral, max for debt).

## 6. Target and limits

- **Target:** lending markets that list ERC-4626 and staking tokens as collateral and price them from the raw `convertToAssets` rate, which is exposed to donation and rate manipulation. The pitch is an Aave-style rate cap with a floor, for any rate source, from a factory. This reading of the market is a judgment, not a measurement.
- **Novelty is incremental.** The upper side is Venus's model; two-sided bounds exist in Fluid and Lagoon. The contribution is the per-asset combination and the breach handling.
- **It only catches sudden moves.** A wrong rate inside the band, or slow drift, passes.
- **Manual growth rates are the main risk.** The Aave wstETH incident of 10 March 2026 was a misconfigured cap, not an attack. Strict write-time checks and conservative factory defaults reduce this. Deriving rates from history would remove it but opens its own manipulation surface; not for a first version.
- **Operations:** someone must call `updateSnapshot()`, a guardian must be available, and any upgrade key needs a secure owner.

## 7. Open decisions

- One growth rate with asymmetric margins, or the current two rates. Two rates let the band widen between rolls; one rate risks false breaches when real yield falls below the configured rate.
- Whether to keep the proxy as the only deployment form (see item 3 above).
- Whether to add a maximum band width, so the band cannot widen if rolls stop.
- Whether to adopt the tighten-only roll described in section 5. Until this is decided the contract does not meet the requirement of bounds that follow a growth rate.
- Whether `acceptRate` should limit how wide the guardian's range may be, and whether a slower, timelocked function for writing an arbitrary band is wanted alongside it.
- Suggested order: the roll model first, then the base/shell split and storage packing, since the rest builds on a frozen core.
