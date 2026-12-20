# Price-stable oracle module for multi-asset vaults: research

Date: 15 December 2026

**Question.** A vault holds a set of assets, each priced as an exchange rate against its base asset (ETH, BNB or USDC). What is the best form for a module that makes those rates safe to use for share accounting, in the spirit of Aave's CAPO? What are the requirements, the ways to build it, the ways it fails, and the closest live implementations?

**How this was produced.** Five research threads read the public source code and docs of each protocol (repo HEAD, December 2026) and the incident post-mortems. I read the YieldNest code myself. I did not re-verify every external finding; items the threads could not confirm from a primary source are listed in section 10. Deployed contracts can lag repo HEAD.

---

## 1. Conclusion

No live contract does all of what is asked. The parts exist separately in production, and the recommended form combines them:

1. **One registry module that implements the existing `IProvider.getRate(asset)` interface**, so it drops into the vault through `setProvider`. Each asset has a small stateless source adapter and a per-asset policy.
2. **Upper bound per asset: a time-scaled growth cap from a snapshot that rolls itself**, as in Venus `CorrelatedTokenOracle`. Above the cap the rate is clamped, and the excess is recognised later as the cap rises.
3. **Lower bound per asset: small drops pass through at once; large drops stop the door until a guardian accepts the new rate.** Never clamp a drop. This is the part CAPO lacks.
4. **Two rates per asset, one for inflows and one for outflows**, so a capped or lagging rate cannot be arbitraged through withdrawals in that asset.
5. **A second, vault-level bound on share-price change per unit time**, checked in `processAccounting`, as Makina and Lagoon added in 2026.
6. **Write-time checks on every parameter change**, because the largest CAPO failure to date came from its own parameters.

A lender needs only an upper cap, since an inflated collateral price is its one danger. A vault that takes deposits and pays withdrawals in several assets is exposed in both directions, which is why items 3 and 4 are needed.

---

## 2. What YieldNest does today

Source: `yieldnest-vault/src/module/Provider.sol`, `src/library/VaultLib.sol`.

- **One interface.** `getRate(asset)` is read in `VaultLib.convertAssetToBase` (inflows and accounting) and `VaultLib.convertBaseToAsset` (outflows), and by `VaultMath` in the withdrawals repo. The two directions are already separate functions, so routing them to two different getters is a small change.
- **No bounds.** Rates are read live and used as-is: no growth cap, no floor, no staleness check, no pause.
- **Four kinds of source are mixed:**
  - Fixed 1:1 for WETH, stETH and OETH.
  - Protocol-reported rates for wstETH, rETH, mETH and swETH.
  - Raw `convertToAssets` or `previewRedeem` on ERC-4626 vaults (Morpho, Euler, YieldNest's own vaults and strategies). This is the type donation attacks target.
  - One market price: the Curve EMA for frxETH.
- **Assets are a hardcoded if-chain** bound to mainnet addresses, so each new asset or chain means a new Provider.
- **Nested pricing.** ynETHx prices ynETH, ynLSDe and the Curve LP strategy through their own rates, so any bound has to work across layers.
- **Existing bounds elsewhere.** The Flex `AccountingModule` already caps reported rewards by a target APY, caps losses by a lower bound and enforces a cooldown. That covers operator-reported positions, not the Provider's rates.

---

## 3. How each stack does it

| Stack | Source of NAV | Per-asset price | Upper bound | Lower bound | On breach |
|---|---|---|---|---|---|
| **Aave CAPO** | n/a (lender) | Protocol rate or `convertToAssets`, spot | Snapshot + max yearly growth, linear | None | Clamp silently |
| **Venus** | n/a (lender) | Same, per-asset oracle | Same formula; snapshot rolls itself, plus a gap | None in the capped oracle | Clamp silently |
| **Veda** | Rate pushed by a role | Rate provider or 1:1 flag, unchecked | Max change per update | Max change per update | Rate is written, accountant pauses |
| **Makina** | On-chain sum of priced positions | One or two Chainlink-style feeds, staleness only | Share-price change rate × elapsed time | Same, symmetric | Update reverts; old price stays |
| **Lagoon** | NAV proposed by valuation manager, settled by Safe | None on-chain | Annualised, time-scaled (v0.6.0) | Separate annualised limit | Proposal reverts |
| **IPOR Fusion** | On-chain: cached balances × USD feeds | Per-vault feed overrides | Optional per-asset and share-price deviation, not time-scaled | Same, symmetric | Hooked call reverts |
| **Yearn V3** | Strategy `convertToAssets` at report | None in the vault | Profit limit per report; profit unlocks linearly | Loss limit per report | Report reverts |
| **Mellow** | Price pushed by reporter | One price per deposit/redeem asset | Max and "suspicious" deviation per report | Same, two-sided | Reject, or hold until accepted |
| **Morpho Vault V2** | On-chain | n/a | `maxRate` on total assets, time-scaled | None; losses immediate | Clamp; excess accrues later |

Points that matter for the design:

- **None of the vault stacks caps an individual asset's rate over time.** Their bounds sit on the whole vault's price. Per-asset growth caps exist only in the lenders (Aave, Venus, the Compound port).
- **Veda checks nothing on its rate providers.** Its protection is the per-update band on the pushed share price, a share lock of up to 3 days, and withdrawal queues with a maturity and discount.
- **Veda's newer `AccountantWithYieldStreaming`** vests posted yield linearly (1 to 7 days), reverts if daily yield exceeds a limit, and pauses if a posted loss exceeds a limit.
- **Makina's guard was added after an exploit.** On 20 January 2026 a flash loan moved Curve pool state that its accounting read, for about $4.1M. Version 1.1.0, six days later, added the time-scaled share-price guard and restricted who can trigger accounting.
- **Lagoon's guardrail has pitfalls worth avoiding if copied:** its annualisation uses integer division, so the bound is loose between divisors and passes any increase when more than a year has elapsed; and it is checked at proposal, not again at settlement.
- **Yearn's approach is different in kind:** it does not cap, it delays. Reported profit is minted as locked shares that burn linearly, so the price cannot jump at report time.

---

## 4. CAPO in detail, and its relatives

**CAPO (`PriceCapAdapterBase`).**
- `maxRatio = snapshotRatio × (1 + maxYearlyRatioGrowthPercent × elapsed / 365 days)`, linear, not compounding.
- The served ratio is `min(liveRatio, maxRatio)`. It never reverts on a breach; `isCapped()` is a view flag only.
- Snapshots are set by governance or risk stewards, must be at least `MINIMUM_SNAPSHOT_DELAY` old (typically 7 to 14 days) and at most 180 days old.
- Upper bound only. A falling ratio passes straight through. Lower bounds were deferred in 2024 and no shipped version has them.
- Related adapters: a fixed price cap for stablecoins (`min(feed, cap)`), and a deterministic linear-discount price for Pendle PTs.
- Reference growth caps from Chaos Labs' 2024 framework: wstETH 9.68%, rETH 9.3%, cbETH 8.12%, sfrxETH 16%.

**The March 2026 failure.** On 10 March 2026 an automated update moved the wstETH snapshot ratio by the maximum the rate limit allowed, but set the snapshot timestamp to the full target. The cap landed about 2.85% below the true rate. About 10,938 wstETH (roughly $26–27M) across 34 accounts was wrongly liquidated. Aave's post-mortem reports no bad debt and a reimbursement plan. The adapter does not check that a new snapshot leaves the cap above the live rate.

**Venus `CorrelatedTokenOracle`.** Same cap formula, with one important difference: `updateSnapshot()` is permissionless and, once `snapshotInterval` has passed, sets the snapshot to `min(rate, cap) + snapshotGap` at the current time. There is no parameter push to get wrong. It covers slisBNB, asBNB, BNBx, ankrBNB, WBETH and ERC-4626 tokens. Chaos Labs' June 2025 recommendations, all on 30-day intervals:

| Asset | Annual growth | Gap |
|---|---|---|
| slisBNB | 4.12% | 0.35% |
| BNBx | 7.53% | 0.63% |
| ankrBNB | 6.12% | 0.51% |
| asBNB (layered on slisBNB) | 30.49% | 2.54% |
| sUSDe | 28.27% | 2.36% |

**Venus `DeviationBoundedOracle`.** Keeps a rolling min/max window and values collateral at the lower figure and debt at the higher one. This is the precedent for two rates per asset.

**Others.**
- **Gearbox `LPPriceFeed`:** a stored lower bound with an upper bound 2% above it. Below the lower bound it reverts; above the upper it clamps. Bounds are moved manually.
- **Fluid `fluidCappedRate`:** an upward APR limit, optional downward limits, and separate collateral and debt views. Read in full on 15 December; see section 9.
- **Compound port (`woof-software/compound-capo`):** CAPO with optional market-rate adjustment for depegs. Its README says it is not yet deployed.
- **Spark:** no growth cap; raw rate times ETH/USD.

---

## 5. Other live mechanisms worth borrowing

- **Lombard `StakedLBTCOracle`:** change limited to a threshold per day, scaled by elapsed time, in both directions (default 0.1% per day). Reverts on breach.
- **ether.fi `EtherFiAdmin`:** an APR bound in both directions, plus a separate cap on negative moves that does not scale with time (default 3 bps per report).
- **Kelp `LRTOracle`:** an upward breach reverts unless a manager confirms; a downward breach pauses deposits, withdrawals and the oracle, and leaves the price unchanged.
- **Mantle mETH `Oracle`:** an out-of-bounds report becomes pending and pauses the protocol until a resolver accepts or rejects it.
- **Lido:** the sanity checker reverts on excessive increase, defers excess positive rebase to later reports, and requires a second-opinion oracle for large decreases. `LazyOracle` quarantines large increases for a period and applies decreases at once.
- **Midas growth feed:** the price accrues at a stored APR between updates, with APR limits and a per-update deviation check.
- **Ondo `RWADynamicOracle`:** a fully deterministic price path from daily rates, with no reported NAV.
- **Sky OSM:** a one-hour delay with no magnitude bound.
- **Standards:** ERC-7726 is an interface only and still a draft. No standard for rate caps was found.

---

## 6. Requirements, grounded in incidents

| # | Requirement | Motivating incidents |
|---|---|---|
| 1 | **Donation resistance.** Prefer sources based on internal accounting; treat raw `convertToAssets` and any spot AMM read as manipulable. | Venus wUSDM (Feb 2025, ~$0.7M net), Makina (Jan 2026, ~$4.1M), sDOLA (Mar 2026) |
| 2 | **Minimum liquidity.** Refuse to price an ERC-4626 asset below a supply threshold. | Hundred (2023), Sonne (2024, ~$20M), Resupply (2025, ~$9.6M) |
| 3 | **Upper growth cap per unit time** from a snapshot. | wUSDM, sDOLA, Makina |
| 4 | **Atomic, self-checking parameters.** A parameter write must never leave the cap below the live rate. | Aave CAPO (Mar 2026, ~$26M wrongly liquidated) |
| 5 | **Absolute sanity band per asset.** Catches decimals and wrong-feed errors. | Moonwell wrsETH (Nov 2025) and cbETH (Feb 2026), Morpho PAXG (2024), Ploutos (2026) |
| 6 | **Deploy-time validation and a soak period** before an asset becomes active. | Morpho PAXG, Aevo, Term |
| 7 | **Staleness and zero handling.** Revert on zero, negative or stale rates. | Resupply, Ostium (Jul 2026), Metronome |
| 8 | **Drops are never hidden.** Small drops pass; large drops halt and need confirmation. | Stream xUSD (Nov 2025), Resolv (Mar 2026), Kelp rsETH (Apr 2026) |
| 9 | **Divergence monitor.** If a market price sits well below the fundamental rate for some time, stop new deposits of that asset. | Stream, Resolv, USD0++ |
| 10 | **Do not use market prices for valuation of redeemable assets.** | ezETH (Apr 2024, ~$60M+ liquidated with solvent backing), stETH 2022 |
| 11 | **Anti-sniping** for sources that update in steps. | OpenEden bounty (2025), Lido's rebase smoothing |
| 12 | **Fast guardian pause**, separate from the timelock, that can only pause. | Moonwell cbETH (fix stuck behind a timelock) |
| 13 | **Reentrancy-safe LP reads.** | dForce (2023), Conic (2023) |
| 14 | **Vault-level bound** as a second layer. | Makina |

**Tensions to decide on.**
- **Cap versus legitimate jumps.** A cap delays one-off gains, and a mis-set cap becomes the fault. Clamping with a rolling snapshot means the excess arrives later instead of being lost.
- **Fundamental versus market pricing.** A fundamental rate avoids needless losses during a depeg (ezETH, USDe in October 2025) and hides real insolvency (Stream, Resolv, Kelp). The compromise is to value at the fundamental rate and use market divergence only to gate deposits.
- **Clamp versus pause on a drop.** Clamping a real loss lets early leavers exit at a stale high price. Pausing hurts liveness. For a vault, pausing is the lesser harm.
- **Fast pause versus key risk.** A guardian that can pause is itself an attack surface, so it should be able to pause and nothing else.

---

## 7. Ways to build it

**Option A: one capped adapter contract per asset (Aave, Venus).**
- For: a well-understood pattern, and each asset is isolated.
- Against: many deployments and parameter sets, and no lower bound in either original.

**Option B: one registry module pricing the whole set (recommended).**
- A single contract implements `getRate(asset)`. Per asset it holds a source adapter and a policy: snapshot rate and time, max yearly growth, gap, tolerated drop, absolute band, minimum supply.
- For: matches the ask, drops into the vault, removes hardcoded addresses, and gives one place for governance and monitoring.
- Against: it becomes a single point of failure, so its upgrade path and roles need the same care as the vault's.

**Option C: vault-level bound only (Morpho V2, Lagoon, Makina).**
- For: simplest.
- Against: insufficient alone. A deposit in an overpriced asset mints too many shares without moving the share price, so a vault-level check does not see it.

**Option D: pushed rates with an accept step (Mellow, Veda).**
- Only needed for assets the chain cannot value. YieldNest already has this in the Flex `AccountingModule`.

**Recommended shape: B, with C as a second layer and D left where it is.**

**Per-asset rules.**

1. **Source.** A stateless adapter returns the raw rate. Types: fixed, protocol-native, ERC-4626, market feed, deterministic schedule.
2. **Sanity.** Revert on zero, on a rate outside the asset's absolute band, and on an ERC-4626 source below its minimum supply.
3. **Upper cap.** `cap(t) = snapRate × (1 + growth × (t − snapTime) / 365 days)`. The inflow rate is `min(raw, cap)`.
4. **Rolling.** After the interval, anyone can roll: `snapRate = min(raw, cap) × (1 + gap)`, `snapTime = now`. (Venus adds its gap as an absolute amount in rate units; a percentage is proposed here so one setting works across assets.) The `processAccounting` hook can call it.
5. **Drop.** Compare the raw rate with the last accepted reference.
   - Within the tolerated drop: pass through.
   - Beyond it: deposits and withdrawals revert until a guardian calls `acceptRate(asset, expectedRate)` or the rate recovers. Passing the expected rate prevents accepting a moving target.
6. **Two rates.** Inflows and NAV use the capped (lower) rate. Outflows in that asset use the raw (higher) rate, or are blocked while the asset is capped. `VaultLib` already separates the two directions.
7. **Parameter writes.** Require the new cap to be at or above the live rate, limit the growth rate, and require that the write itself does not move the served rate by more than a small tolerance.

**Vault-level rule.** In the accounting hook, bound the share-price change by a rate times elapsed time, in both directions, using full-precision arithmetic. A breach reverts accounting and needs a guardian override.

**By base asset.**
- **ETH:** mostly protocol-native rates. Growth caps near 8–16% a year are the published reference range.
- **BNB:** native rates for slisBNB, BNBx and ankrBNB, with the Venus figures above as reference. Layered tokens such as asBNB need a much higher cap because rewards arrive in lumps.
- **USDC:** the hard case is the cross between stablecoins. Use a capped stable price (`min(feed, cap)`) for the leg, a growth cap on the savings rate, and the divergence monitor to gate deposits.

**Nested assets.** A cap at every layer compounds the lag. Cap at the leaf assets, and give vault-on-vault assets a wider gap.

---

## 8. Closest live implementations, ranked

1. **Venus `CorrelatedTokenOracle`.** Closest per-asset match, with self-rolling snapshots and BNB coverage. Gaps: no drop handling, and one contract per asset. Its BNB staking-token oracles were deployed with the cap off; whether it was later enabled is unconfirmed.
2. **Aave CAPO.** The original and the most battle-tested, with published parameter methodology. Gaps: manual snapshots and no lower bound.
3. **Mellow `Oracle`.** The only one that is a single module for a set of assets feeding share accounting directly, and the best template for the accept step. Gap: bounds are per report, not time-scaled.
4. **Makina and Lagoon guards.** Closest vault-level, time-scaled, two-sided bounds, both added in 2026.
5. **Morpho Vault V2 `maxRate`.** The cleanest growth cap inside share accounting, with losses realised at once.

Also useful as parts: Venus `DeviationBoundedOracle` and Fluid for two rates per asset; Kelp and Mantle for pause on a drop; Gearbox for revert-below, clamp-above; ether.fi for a time-independent drop cap.

---

## 9. Two-sided bounds: follow-up (15 December 2026)

This section answers three follow-up questions: which live systems bound a rate on both sides, whether their lower bounds move, and whether any uses a growth rate on both sides. I read the cited source files directly for this section.

### 9.1 Finding

No live per-asset oracle bounds an asset's own rate on both sides with a growth rate. Fluid's `fluidCappedRate` is the closest: a time-scaled APR cap above, and a floor that is a fixed percentage below a high-water mark, which itself rises with the cap. Lagoon and Makina use growth rates on both sides, but on the whole vault's share price.

### 9.2 Systems with both an upper and a lower bound

| System | Level | Rate too high | Rate too low | Lower bound measured from | Time-scaled |
|---|---|---|---|---|---|
| Fluid `fluidCappedRate` | Per asset | Clamp to APR cap | Clamp to floor (optional, per side) | High-water mark, which ratchets up | Upper yes, lower no |
| Gearbox `LPPriceFeed` | Per asset | Clamp to lower bound + 2% | Revert | A stored level the owner sets | No |
| Mellow `Oracle` | Per asset | Reject, or flag as suspicious until accepted | Same | The previous report | No, per report |
| Venus `DeviationBoundedOracle` | Per Venus market | Debt valued at window maximum | Not a floor: collateral is valued at the lower of spot and window minimum, so it follows a drop down | A min/max window that stretches to each new extreme; keepers tighten it | No |
| Midas growth feed | Per token feed | Max APR, absolute max price | Min APR, absolute min price | The last pushed price | Price accrues at the pushed APR |
| Veda `AccountantWithRateProviders` | Vault share price | Write the rate and pause | Same | The last exchange rate | No, per update with a minimum delay |
| Makina `maxSharePriceChangeRate` | Vault share price | Reject the update | Same | The previous share price | Yes, one symmetric rate |
| Lagoon v0.6.0 guardrails | Vault share price | Reject the proposed value | Same | The current share price | Yes, separate upper and lower annual rates |

Venus `CorrelatedTokenOracle` and Aave CAPO are upper-only and are covered in section 4.

### 9.3 Notes on each

**Fluid `fluidCappedRate`.**
- It stores the last fetched rate and a high-water mark, `maxReachedAPRCappedRate`. The mark can rise by at most `maxAPRPercent` per year, scaled by time since the last update, and never falls unless guardians call `forceResetMaxRate`.
- `rebalance()` is permissionless. It runs when the rate has moved by a minimum percentage or a heartbeat has passed.
- Nothing is added to the mark at an update, so updating more often grants no extra room. The APR limit therefore holds over any period, not just between two updates (see 9.9).
- Sources that move in steps are handled by banking unused allowance, not by a margin. Each heartbeat update that finds no meaningful change adds one "allowed max yield jump", up to seven, and each is worth one heartbeat of growth at the max APR. The count resets on the next real update.
- The floor is `mark × (1 − maxDownFromMaxReachedPercent)`, set separately for the collateral and debt sides. It is used only when the matching `avoidForcedLiquidations` flag is on, and it clamps: the oracle returns the floor instead of the lower real rate.
- It exposes different rates for operating and liquidating, and for collateral and debt.
- The clamp on the way down suits a lender that trusts the peg to return. For a vault it is the wrong behaviour, because it lets early leavers exit at a stale high price. The structure is still the best template: one high-water mark, an APR cap above it, a percentage floor below it, and a separate rate per direction.

**Gearbox `LPPriceFeed`.**
- It has no growth rate. `lowerBound` is a stored number, and the upper bound is always the lower bound plus 2% (`WINDOW_SIZE = 200`).
- The owner moves the band with `setLimiter`, which reverts if the live rate is outside the new band. This is the write-time check that Aave's CAPO lacked.
- The band needs regular manual upkeep as the rate grows. A permissionless re-centring function from earlier versions is not in the current `main` file.

**Mellow `Oracle`.** Each report is compared with the previous one for that asset. Beyond the maximum deviation it reverts; beyond the suspicious threshold it is stored but not applied until `acceptReport`.

**Venus `DeviationBoundedOracle`.**
- It sits on top of `ResilientOracle`: it holds a fixed reference to it and reads its spot price from there. It is keyed by Venus market token and looks up the underlying from it, so it is not a general-purpose layer.
- It keeps a minimum and maximum price per asset. A spot price outside the window stretches the window to include it, automatically, on any state-changing read. Keepers tighten the window back.
- When spot deviates from the window by more than the trigger threshold, protection mode turns on. The threshold must be between 5% and 50%, which suits volatile market prices and not exchange rates.
- In protection mode collateral is valued at `min(spot, windowMin)` and debt at `max(spot, windowMax)`. It never reverts. A falling price is passed through on the collateral side, so there is no floor on the rate; the protection is that the two sides are priced on opposite edges.
- Exit is a gated call that requires a cooldown and the window narrowing below a reset threshold, so protection cannot flicker.
- Audited by HashDit, Certik and Quantstamp in April–May 2026 (reports listed, not read). Deployment files exist under `deployments/bscmainnet` in the Venus oracle repo; whether live markets read through it was not checked.

**Midas growth feed.** An operator pushes a price and an APR, and the feed accrues the price at that APR between pushes. The APR must sit between `minGrowthApr` and `maxGrowthApr`, and each push must pass a deviation check against the last accrued price. It bounds a self-reported price, not someone else's rate, so it fits a token such as ynRWAx.

**Lagoon guardrails.** `upperRate` and `lowerRate` are separate annualised rates. `lowerRate` can be negative (an allowed loss) or positive (a required minimum growth).

### 9.4 Do the lower bounds move?

- **Fixed level:** only Gearbox. The rate can never fall below a known number, at the cost of manual upkeep.
- **Fixed percentage from a moving reference:** all the others. They need no upkeep on the bound, but the rate can fall a long way over several updates if each step is inside the tolerance. Makina and Lagoon limit this by tying the allowed drop to elapsed time, Veda by a minimum delay between updates, and Fluid by measuring from a high-water mark that does not fall.
- **Tolerances are always manual.** In every system the percentage or rate is set by an admin, and none derives it from observed yield.
- **Operator dependence.** Mellow, Veda, Makina, Lagoon and Midas are push-based, so the reference moves as a side effect of an operator submitting prices. Venus and Fluid roll permissionlessly from a live read, which matches how `Provider` works today.

### 9.5 How Venus models growth

- One annual rate per asset, divided to a per-second rate when written.
- The cap rises linearly from the snapshot: `snapshot + snapshot × ratePerSecond × elapsed / 1e18`. Compounding happens only when the snapshot rolls.
- A roll stores `min(live rate, cap) + snapshotGap`. The gap is an absolute amount in rate units, not a percentage.
- Unused headroom does not accumulate: a roll pulls the cap back to the live rate plus the gap.
- The gap is granted again at every roll. A rate that rises by less than the gap plus one interval's growth, per interval, is never capped, so the annual rate does not limit a gradual rise (see 9.9).
- The gap is also added while capped: a roll then stores the cap plus the gap, so a capped rate's ceiling rises by one gap per interval on top of the growth rate.
- `setSnapshot(rate, timestamp)` lets governance write any snapshot and any past timestamp. It only requires a non-zero rate and a timestamp not in the future. This is the recovery path, and it works while the rate source is broken.
- With `snapshotInterval` set to zero, capping is off and `updateSnapshot()` does nothing.
- `setGrowthRate` applies retroactively to time already elapsed since the snapshot, and neither it nor `setSnapshot` checks that the resulting cap is at or above the live rate.
- The roll is a spot read of one block. A rate that is briefly depressed during a roll pulls the ceiling down with it.
- Audits in the repo cover this contract: Certik, Quantstamp and Fairyproof in March–April 2024, and a "capped cached" round by the same three in March–April 2025. The reports were listed, not read.

### 9.6 What this changes in the recommendation

The recommendation in section 7 stands, with a clearer set of parts to borrow:

- **Reference point:** Fluid's high-water mark, updated permissionlessly. Venus's rolling snapshot was listed here as an equal alternative; section 9.9 explains why it is not.
- **Parameters:** Lagoon's shape, with separate upper and lower rates, applied per asset.
- **Upper side:** clamp, as Venus and Fluid do.
- **Lower side:** revert until accepted, as Gearbox and Mellow do, and never Fluid's downward clamp.
- **Two rates per direction:** Fluid and Venus `DeviationBoundedOracle` are live precedent.
- **Write-time check:** Gearbox's `setLimiter` pattern on every parameter change.

### 9.7 Does any live oracle meet all three needs?

The three needs are an upper band, a lower band and a growth model, for an individual asset. No live oracle meets all three. Each covers two of the three, or covers all three at the wrong level.

| Oracle | Upper band | Lower band | Growth model | Why it falls short |
|---|---|---|---|---|
| Fluid `fluidCappedRate` | Yes, yearly rate cap | Yes, fixed % below a high-water mark | Upper side only | On a drop it reports the floor instead of the real rate, and the floor is not growth-based |
| Lagoon guardrails | Yes, yearly rate | Yes, separate yearly rate | Both sides | Works on the whole vault's share price, not per asset, and only checks values an operator proposes |
| Makina `maxSharePriceChangeRate` | Yes | Yes | Both sides, one symmetric rate | Vault level only |
| Midas growth feed | Yes, max APR and max price | Yes, min APR and min price | Yes, the price accrues at a stated APR | It grows a price the operator reports; it does not check someone else's on-chain rate |
| Venus `CorrelatedTokenOracle`, Aave CAPO | Yes, yearly rate cap | No | Upper side only | No protection on the way down |
| Gearbox `LPPriceFeed` | Yes | Yes | None | Static band, moved by hand |
| Mellow `Oracle` | Yes | Yes | None | Per-report deviation, no time scaling |

- **No growth predictor exists.** Nothing live derives the growth rate from observed data; in every system it is a number a person or risk team sets. Midas is the nearest, because the price moves along the stated APR between updates, but an operator still supplies that APR.
- **Closest starting points.** Fluid for the per-asset structure and for how the reference moves, and Lagoon for separate upper and lower yearly rates. Venus's self-rolling snapshot is audited, but it does not hold its yearly rate over time (see 9.9).
- **What would be new.** The combination itself: per asset, growth-based on both sides, read live, and halting on a large drop. Deriving the growth rate from the asset's own history has no live precedent and would need the most careful design.

### 9.8 Cross-checking a source against other sources

This is a separate layer from the growth band. The band asks whether a rate moved plausibly over time. A cross-check asks whether independent sources agree at the same moment. A manipulated source can pass the first and fail the second, so the two stack.

Several live systems do only this: source a price and compare it with counterpoints. The file paths under Sources were confirmed to exist, but the code was not re-read for this section. The behaviour below is from the earlier research (Venus, Gearbox) and from general knowledge (the rest), and should be checked before use.

| System | How it sources | How it cross-checks | On deviation |
|---|---|---|---|
| Venus `ResilientOracle` + `BoundValidator` | Main, pivot and fallback oracle per asset | Main price must sit within an upper and lower ratio of the pivot | Tries the fallback against the pivot; reverts if nothing agrees |
| Synthetix V3 oracle manager | A graph of nodes: Chainlink, Pyth, Uniswap TWAP, external | Reducer nodes (min, max, median, mean) plus deviation and staleness circuit-breaker nodes | The node reverts |
| Liquity v2 price feeds | Market feed plus the staking token's canonical rate | Compares market price with the canonical rate against a threshold | Uses the more conservative price; shuts the branch down if a source fails |
| Compound v2 `UniswapAnchoredView` | A reported price | Must sit within a band around a Uniswap TWAP anchor | Rejects the reported price |
| Fluid oracles | Chainlink or Redstone plus a Uniswap TWAP | One is checked against the other with a maximum delta | Reverts or falls back, depending on the oracle type |
| Gearbox `PriceOracleV3` | Main and reserve feed per token | The safe price takes the lower of the two | No halt; it prices conservatively |
| Maker/Sky medianizer + OSM | Many independent reporters | Median of reporters, then a one-hour delay before use | The delay gives governance time to freeze |
| Steakhouse meta-oracle (for Morpho) | Primary and backup oracle | Deviation between them, with a timelock | Switches to the backup after the delay |

The Fluid and Steakhouse rows have no confirmed source link.

Three are worth a closer look for this module:

- **Venus** is the most practical. It is the same audited codebase as `CorrelatedTokenOracle`, so the growth cap and the cross-check already compose: the capped oracle is plugged in as a source, and `ResilientOracle` validates it against a pivot.
- **Synthetix V3** is the best model if the cross-check should be configurable per asset without new code, because sources and checks are nodes wired together.
- **Liquity v2** is the best model for staking tokens, because it compares what the token says it is worth with what the market pays for it.

---

### 9.9 Growth limit or jump limit (20 December 2026)

Earlier sections describe several systems as having a yearly rate cap. That hides a difference that decides whether the yearly rate means anything: whether an update can move a bound outward.

- **Growth limit:** a bound can only move at its configured rate, however often the system is updated. A slow drift eventually hits the bound.
- **Jump limit:** each update re-centres on the live rate and grants fresh headroom. The system then only limits the move between two updates. A drift of just under the headroom per update is never caught, and the yearly rate governs only what happens once a bound is already breached.

| System | Kind | Why |
|---|---|---|
| Fluid `fluidCappedRate` | Growth limit, both sides | The high-water mark rises by at most the max APR times elapsed time, with nothing added per update. The floor is a fixed percentage below a mark that does not fall, so the total drop is limited however slowly it happens. |
| Aave CAPO | Growth limit, upper only | The snapshot never moves by itself, so the cap grows at the configured rate. The cost is manual snapshot updates, which is where the March 2026 incident came from. |
| Lagoon, Makina | Growth limit, both sides | Each new value is checked against the previous one, scaled by elapsed time. Vault level only. |
| Venus `CorrelatedTokenOracle` | Jump limit | One snapshot gap is granted per snapshot interval, including while capped. |
| Mellow `Oracle` | Jump limit | Deviation is per report and not scaled by time. |
| YieldNest `BoundedRateOracle` v0.1.0 as built | Jump limit | One margin is granted per roll interval while the rate is in band. During a breach it is stricter than Venus: the breached bound moves at its growth rate only. |
| Gearbox `LPPriceFeed` | Neither | A static band moved by hand. |
| Venus `DeviationBoundedOracle` | Neither | The window stretches to each new extreme. |

**Measured on our own contract.** With a 4% ceiling rate, a +1% floor rate, 0.5% margins and a daily roll, a source rate moved 0.4% every day for a year, rolling each day:

| Scenario | Start | After a year | Breaches |
|---|---|---|---|
| Up 0.4% a day | 1.20 | 5.15 | 0 |
| Down 0.4% a day | 1.20 | 0.28 | 0 |

The effective limit is the margin divided by the roll interval, not the growth rate. Parameter choice reduces this but does not remove it: the same margin on a 30-day interval allows about 6% a year of drift, at the cost of a looser band between rolls. Venus relies on the same lever, a small gap and a long interval.

**What this changes.**
- Fluid's model is the one to follow for how the reference moves: stored bounds that can only move outward at their growth rate, with an update able to tighten them but not loosen them.
- Fluid's banked allowance is a better answer to step-wise sources than a margin granted at each update.
- What remains new relative to Fluid is a floor with its own signed growth rate, and a choice between capping and reverting.
- Not verified: the gaps and intervals Venus uses on live markets, or the limits Fluid and Aave use, so the size of the drift allowed in practice is unknown. The Venus audit reports were not read, so it is unknown whether auditors raised this.

## 10. Unverified or open

- Whether Venus's caps are enabled on-chain for the BNB staking tokens.
- Whether Aave shipped on-chain safeguards after March 2026; none is visible in the adapter on main.
- Deployed parameter values for Veda, Makina, Mellow and Lagoon vaults; only code and defaults were read.
- Deployed snapshot gaps and intervals for Venus's capped oracles, and deployed limits for Fluid and Aave CAPO.
- Whether Venus's live markets read through `DeviationBoundedOracle`, and which assets have it enabled.
- The contents of the Venus audit reports.
- Balancer-style rate providers were not surveyed.
- Makina's exploit path comes from secondary write-ups; the fix timing is confirmed from release tags.
- Stream xUSD oracle prices and per-venue bad debt vary by source.
- Chainlink, RedStone and Chronicle rate feeds are believed to have no growth cap; not confirmed.
- Euler's recommended capped wrapper was not fully read.
- No incident was found for September to December 2026, which may reflect search coverage.

**Decisions for the team.**
1. Should a large drop in one asset halt the whole vault, or only that asset?
2. Two rates per asset, or block withdrawals in an asset while it is capped?
3. Who holds the guardian and accept roles, and what delay applies to parameter changes?
4. Which assets need a market-divergence feed?

---

## 11. Sources

**CAPO and Aave**
- https://github.com/bgd-labs/aave-capo/blob/main/src/contracts/PriceCapAdapterBase.sol
- https://github.com/bgd-labs/aave-capo/blob/main/src/contracts/PriceCapAdapterStable.sol
- https://github.com/bgd-labs/aave-capo/blob/main/src/contracts/PendlePriceCapAdapter.sol
- https://governance.aave.com/t/bgd-correlated-asset-price-oracle/16133
- https://governance.aave.com/t/chaos-labs-correlated-asset-price-oracle-framework/16605
- https://governance.aave.com/t/arfc-dynamic-calibration-of-capo-parameters-via-risk-oracles/22601
- https://governance.aave.com/t/post-mortem-exchange-rate-misallignment-on-wsteth-core-and-prime-instances/24269
- https://github.com/aave-dao/aave-v3-risk-stewards/blob/main/src/contracts/RiskSteward.sol

**Venus**
- https://github.com/VenusProtocol/oracle/blob/develop/contracts/oracles/common/CorrelatedTokenOracle.sol
- https://github.com/VenusProtocol/oracle/blob/develop/contracts/ResilientOracle.sol
- https://github.com/VenusProtocol/oracle/blob/main/contracts/DeviationBoundedOracle.sol
- https://github.com/VenusProtocol/oracle/tree/main/audits
- https://docs-v4.venus.io/technical-reference/reference-technical-articles/capped-oracles
- https://docs-v4.venus.io/technical-reference/reference-technical-articles/deviation-bounded-oracle
- https://community.venus.io/t/provide-support-for-capped-oracles-for-enhanced-security/5092
- https://community.venus.io/t/post-mortem-wusdm-donation-attack-on-venus-zksync/5004

**Vault stacks**
- Veda: https://github.com/Veda-Labs/boring-vault/blob/main/src/base/Roles/AccountantWithYieldStreaming.sol
- Veda: https://github.com/Se7en-Seas/boring-vault/blob/main/src/base/Roles/AccountantWithRateProviders.sol
- Veda: https://github.com/Veda-Labs/boring-vault/blob/main/src/base/Roles/TellerWithMultiAssetSupport.sol
- Makina: https://github.com/MakinaHQ/makina-core/blob/main/src/libraries/MachineUtils.sol
- Makina: https://github.com/MakinaHQ/makina-core/blob/main/src/registries/OracleRegistry.sol
- Makina: https://github.com/MakinaHQ/makina-core/releases/tag/v1.1.0
- Lagoon: https://github.com/hopperlabsxyz/lagoon-v0/blob/main/src/v0.6.0/libraries/GuardrailsLib.sol
- Lagoon: https://docs.lagoon.finance/vault/vault-valuation
- IPOR: https://github.com/IPOR-Labs/ipor-fusion/blob/main/contracts/price_oracle/PriceOracleMiddleware.sol
- IPOR: https://ipor.io/docs/build-on-fusion/developer-guide/accounting-and-pps-protection
- Yearn: https://github.com/yearn/yearn-vaults-v3/blob/master/contracts/VaultV3.vy
- Yearn: https://github.com/yearn/tokenized-strategy-periphery/blob/master/src/Bases/HealthCheck/BaseHealthCheck.sol
- Mellow: https://github.com/mellow-finance/flexible-vaults/blob/main/src/oracles/Oracle.sol
- Morpho: https://github.com/morpho-org/vault-v2/blob/main/src/VaultV2.sol

**Cross-checking systems**
- Venus: https://github.com/VenusProtocol/oracle/blob/main/contracts/ResilientOracle.sol
- Venus: https://github.com/VenusProtocol/oracle/blob/main/contracts/oracles/BoundValidator.sol
- Synthetix: https://github.com/Synthetixio/synthetix-v3/tree/main/protocol/oracle-manager/contracts/nodes
- Liquity v2: https://github.com/liquity/bold/tree/main/contracts/src/PriceFeeds
- Compound: https://github.com/compound-finance/open-oracle/blob/master/contracts/Uniswap/UniswapAnchoredView.sol
- Gearbox: https://github.com/Gearbox-protocol/core-v3/blob/main/contracts/core/PriceOracleV3.sol
- Maker: https://github.com/makerdao/median/blob/master/src/median.sol
- Maker: https://github.com/makerdao/osm/blob/master/src/osm.sol

**Other bounded oracles**
- Gearbox: https://github.com/Gearbox-protocol/oracles-v3/blob/main/contracts/oracles/LPPriceFeed.sol
- Fluid: https://github.com/Instadapp/fluid-contracts-public/blob/main/contracts/oracleV2/cappedRates/fluidCappedRate.sol
- Compound port: https://github.com/woof-software/compound-capo
- Lido: https://github.com/lidofinance/core
- Kelp: https://github.com/Kelp-DAO/LRT-rsETH/blob/main/contracts/LRTOracle.sol
- ether.fi: https://github.com/etherfi-protocol/smart-contracts/blob/master/src/oracle/EtherFiAdmin.sol
- Mantle: https://github.com/mantle-lsp/contracts/blob/main/src/Oracle.sol
- Lombard: https://github.com/lombard-finance/evm-smart-contracts/blob/main/contracts/LBTC/StakedLBTCOracle.sol
- Midas: https://github.com/midas-apps/contracts/blob/main/contracts/feeds/CustomAggregatorV3CompatibleFeedGrowth.sol
- Ondo: https://github.com/ondoprotocol/usdy/blob/main/contracts/rwaOracles/RWAOracleRateCheck.sol
- ERC-7726: https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7726.md

**Incidents**
- Makina: https://www.certik.com/resources/blog/makina-incident-analysis
- Resupply: https://blocksec.com/blog/in-depth-analysis-and-reflections-on-the-resupply-protocol-attack-incident
- Sonne: https://medium.com/@SonneFinance/post-mortem-sonne-finance-exploit-12f3daa82b06
- sDOLA: https://gov.curve.finance/t/sdola-long2-repayment-funds-source-proposal/11069
- Moonwell wrsETH: https://www.halborn.com/blog/post/explained-the-moonwell-hack-november-2025
- Moonwell cbETH: https://www.theblock.co/post/390302/defi-lending-protocol-moonwell-hit-with-1-8-million-bad-debt-after-oracle-misconfiguration
- Morpho PAXG: https://forum.morpho.org/t/retrospective-paxg-usdc-market-oracle-configuration/891
- Stream xUSD: https://forum.arbitrum.foundation/t/update-stream-finance-xusd-situation-and-impact-assessment/30206
- Resolv: https://www.theblock.co/post/394582/resolvs-usr-stablecoin-depegs-after-attacker-mints-80-million-unbacked-tokens-extracts-roughly-25-million
- Kelp rsETH: https://governance.aave.com/t/rseth-incident-report-april-20-2026/24580
- ezETH: https://blockworks.co/news/renzo-liquid-staked-eth
- Ostium: https://www.theblock.co/post/410122/ostium-post-mortem-exploit
- dForce: https://chainsecurity.com/curve-lp-oracle-manipulation-post-mortem
