# YieldNest Rate Provider

**Proposed v1 specification · 21 December 2026**

A vault asks one question through `getRate(asset)` — how many raw units of my base asset is one whole token worth? The provider selects an approved valuation route, applies the required conversions and returns that integer. The same token can have different answers in different vaults.

[Compatibility inventory](compatibility.md) · [Interface and arithmetic](#interface-and-arithmetic) · [Configuration](#configuration) · [Launch criteria](#launch-criteria)

## What ships first

| Priority | Deliverable | Acceptance condition |
|---|---|---|
| P0 | Existing vault ABI and the three factory profiles | Reproduce par, accounting-token and live Flex rates, metadata getters and factory verification on 6- and 18-decimal deployments. |
| P0 | Explicit routes for par, shared providers, ERC-4626, normalized external prices and bounded rates | Add an asset using an existing adapter without changing Solidity. Unsupported assets revert. |
| P0 | Deployment manifest, preflight checks and comparison tests | Every listed asset has a reviewed route, including assets disabled for deposits. Any unexplained rate difference blocks migration. |
| P1 | ETH, BNB, USD, RWA and Rail compatibility adapters | Implement and compare the applicable rows in the [inventory](compatibility.md) before migrating each product. |
| Deferred | Additional feed aggregation, off-chain reports, other networks and retired integrations | Require a named consumer, a documented price convention and test vectors. |

A P0 release can support new factory vaults. It cannot replace a product-specific provider until all routes that product uses pass comparison. The inventory describes source branches, not a census of deployed contracts.

## Interface and arithmetic

Preserve the [vault ABI](https://github.com/yieldnest/yieldnest-vault/blob/5f46950a6fa8ee384bd0e4e27b0bd1911a640697/src/interface/IProvider.sol) and [conversion math](https://github.com/yieldnest/yieldnest-vault/blob/5f46950a6fa8ee384bd0e4e27b0bd1911a640697/src/library/VaultLib.sol#L230-L258).

```solidity
interface IProvider {
    error UnsupportedAsset(address asset);
    function getRate(address asset) external view returns (uint256);
}
```

Let `A` be the queried token, `B` the configured base, and `dX` the decimals of token X. All quantities below are integers. The caller chooses rounding for vault conversions.

```text
rate(B)          = 10^dB
baseAmount       = mulDiv(amountA, rate(A), 10^dA, callerRounding)
amountA          = mulDiv(baseAmount, 10^dA, rate(A), callerRounding)
rate(A via Q)    = floor(quoteUnitsPerWholeA * rate(Q) / 10^dQ)
```

Use full-precision multiplication and division. Reject unsupported exponents before computing powers of ten. Declare rounding at each conversion boundary. Keep legacy call order when reproducing an existing route. Never infer a scale from the magnitude of the result.

| Consumer | Query | Expected rate | What it means |
|---|---|---:|---|
| WETH base, 18 decimals | WETH | `1e18` | One WETH |
| Wrapped USDC base, 18 decimals | USDC with 6 decimals | `1e18` | One wrapped USDC. A balance of `2500000` maps to `2.5e18` base units. |
| Flex strategy, USDC base | Accounting token with 6 decimals | `1e6` | One USDC in the strategy ledger |
| Wrapped USDC base | Share worth 1.05 USDC | `1050000000000000000` | Same economic price expressed at 18 decimals |
| USDC base | Share worth 1.05 USDC | `1050000` | Same economic price expressed at 6 decimals |

Base asset and ERC-4626 default asset can differ. The provider reports in the base denomination even when the vault exposes the default token via `asset()`. The current vault restricts listed asset decimals to at most base decimals and requires 18 base decimals for native accounting. Validate both at deployment.

### Alternative interface — Euler IPriceOracle

[Euler’s IPriceOracle](https://github.com/euler-xyz/euler-price-oracle/blob/master/src/interfaces/IPriceOracle.sol) exposes `name()` and two quote methods. The single-quote signature matches [draft ERC-7726](https://eips.ethereum.org/EIPS/eip-7726). YieldNest retains `getRate(address)` for v1.

| Method | Result in raw units of the quote token |
|---|---|
| `getQuote(uint256 inAmount, address base, address quote)` | Equivalent amount for the specified input, assuming no spread |
| `getQuotes(uint256 inAmount, address base, address quote)` | Bid received for selling the input and ask paid to buy it |

Euler’s `base` is the token being priced. The vault’s **base asset goes in the quote argument**. For ynUSDx at par, `getQuote(1e6, USDC, WRAPPED_USDC)` returns `1e18`, matching `getRate(USDC)`. A quote for 100 USDC returns `100e18`, while the per-token rate stays `1e18`.

`StaticCallRateProvider` can encode a fixed one-token `getQuote` call. Using `getQuotes` would require a dedicated adapter and a policy for which side applies to deposits, withdrawals and NAV.

### ERC-4626 precision is a route choice

For a new standard route, convert one whole share with `convertToAssets(10 ** shareDecimals)`, then value that raw underlying amount in the base. Validate the actual underlying and share decimals against the manifest. [ERC-4626](https://eips.ethereum.org/EIPS/eip-4626) distinguishes conversions, mint previews and redemption previews. Never substitute one for the other automatically.

For [Rail](compatibility.md#rail), select `previewMint(10 ** shareDecimals)` on qRAIL. The stRAIL exit uses the rate as a divisor. Rounding the quote down can issue too many qRAIL shares. Record the quote method and input size in the route manifest and preserve both through any adapter. A generic one-share conversion source is unsuitable here. If the required preview fails, propagate the failure.

For the factory Flex profile preserve `convertToAssets(parRate)` exactly. The factory uses an 18-decimal base and requires matching strategy and underlying decimals. The default asset is priced at par. For a 6/6 strategy with a hypothetical linear price of 1.0000005 USDC and floor rounding:

| Method | Calculation | Result in 18-decimal base units |
|---|---|---:|
| One share, then scale | `convertToAssets(1e6) * 1e12` | `1000000000000000000` |
| Factory precision | `convertToAssets(1e18)` | `1000000500000000000` |

Both return par in a fresh 1:1 vault. A bootstrap test alone misses the difference. Do not apply a second decimal adjustment to the factory result.

## Configuration

**Recommended design.** Bind each middleware proxy to one base and scale at initialization. Preserve both across upgrades. Share stateless adapters across instances. Keep simple factory profiles immutable, with typed compatibility facades where required. For multi-asset products, use a configurable registry keyed by asset address with a timelocked manager. No runtime network address book or version-string discovery is required.

| Route | Configuration | Read behavior |
|---|---|---|
| Par | Approved base or explicit par asset | Return one whole base unit. A peg assumption requires separate review and monitoring. |
| Shared provider | Provider and reference asset | Query the provider directly for a documented 1:1 claim. Each route is independent. |
| ERC-4626 | Share, expected underlying, share decimals and quote mode | Apply the selected conversion above. |
| External | Reviewed adapter, source address, input asset, output denomination and scale | Obtain a typed quote and normalize exactly once. |
| Multi-step | Custom Solidity `IProvider` and explicit dependencies | Preserve amount-sensitive conversion order or sum separately valued redemption legs. |

For every route record chain ID, asset address and decimals, base and quote units, adapter revision, source and dependencies, precision mode, freshness policy, risk owner and change authority. Expose read access to route configuration and emit old and new configuration identifiers on changes. Keep an enumerable asset list or an event-backed manifest that can be reconciled against the vault.

- Require explicit registration. A matching `STRATEGY_VERSION()` or selector alone grants no pricing rights. This intentionally changes automatic discovery. Pre-register every required strategy.
- Validate dependencies, including nested vault providers. Reject known cycles and bound route depth and work. Include nested vault dependencies in off-chain preflight where external contracts hide the graph.
- Reject missing code for required sources, invalid metadata, conflicting duplicate routes, zero addresses and incoherent quote scales. Collapse identical base/default addresses into one par rule.
- Keep registration separate from deposit eligibility. A disabled asset with a balance still contributes to NAV. Block removal while referenced by another route or required by a consuming vault.
- A rate read must be view-only and bounded in cost. Keep NAV caching, fee calculation, position balances, deposit permissions and keeper scheduling outside this package.

### Integration with the bounded rate oracle

The [bounded oracle](https://github.com/yieldnest/asset-rate-oracle/tree/86bcab7681de9b47038e73b74d09a3200426c6e4) exposes `getPrice(asset)` in its source's units. Its ERC-4626 example returns underlying raw units per whole share. Normalize that output through the configured quote asset. If a custom source already returns base units, pass the value through once. A factory-precision route needs a matching precision source to preserve the example above.

1. Bind the oracle to the expected asset and verify the source denomination independently. Record bound actions, margins, growth rates, snapshot cadence and recovery authorities.
2. Respect `Cap`, `Revert` and `Ignore` per side. Monitor `status()` for both breaches even when reads succeed. Never bypass a blocked oracle by reading its raw source.
3. Enforce source freshness in a timestamp-aware adapter where required. A bounds checkpoint does not prove the source is fresh. Schedule `updateSnapshot()` separately.
4. Unknown assets revert with `UnsupportedAsset(asset)`. Fail closed on zero or negative rates, malformed responses, stale required feeds, overflow and unavailable dependencies. Surface the asset and failing source in diagnostics. Never silently substitute par or a cached value.
5. A zero-backed asset needs an explicit loss and recovery procedure. A failed refresh can leave cached NAV stale. Test incident controls on the consuming vault before activation. A capped price can still misprice deposits or exits.

The sibling oracle is marked unaudited at the reviewed revision. Production use requires an independent review of the source, bounds and integration. The provider should remain usable with other approved sources.

## Launch criteria

| Test suite | Required evidence |
|---|---|
| Units and rounding | Exercise 6, 8 and 18 decimals, different share and underlying precisions, non-par yield, losses, dust and large amounts. Verify forward and inverse vault conversions with both rounding directions. |
| Factory | Deploy plain and Flex variants through atomic and staged flows. Verify metadata, effective base, default, strategy, accounting token, exact seed mint, strategy deposit gating and post-yield NAV. |
| Rail | Compare both provider configurations, backing changes, unsupported addresses and the round-trip exit invariant in the [Rail fixtures](compatibility.md#rail). |
| Differential forks | Pin chain, block, legacy address, implementation and configuration. Compare every listed rate, vault NAV, previews and fee shares at the same state. Require exact agreement in compatibility mode. |
| Faults | Exercise unsupported tokens, stale and reverting feeds, invalid scales, zero backing, circular dependencies, unauthorized changes, oracle breaches and recovery. |
| Operations | Record gas for the largest supported asset list, including nested routes. Rehearse a provider replacement, accounting refresh and rollback under the actual governance roles. |

Before switching, inventory every consumer and compare old and new rates across representative blocks. Investigate any delta, including precision changes that could mint performance fees. For an intentional repricing, approve and simulate the NAV and fee treatment separately. Use the vault's existing provider-manager authority, verify live and cached views after activation, and retain the prior provider for a reviewed rollback. A rollback cannot reverse shares already issued.

The [prototype](prototype.md) implements a subset of this specification with local unit tests. Factory integration, fork comparisons and deployment checks remain open.
