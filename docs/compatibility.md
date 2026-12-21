# Provider compatibility inventory

[Back to the v1 specification](specification.md)

Each row records source behavior at a pinned revision. Names in capitals refer to that revision's contract constants. A listed route is evidence of code support only. Confirm deployment addresses, token metadata, asset lists and actual use on the target chain before enabling it.

## Vault factory

[Provider directory](https://github.com/yieldnest/vault-factory/tree/a178b941ac364ac113ce7ef7c69e4fedd41ce1e7/src/provider) · [VaultFactory](https://github.com/yieldnest/vault-factory/blob/a178b941ac364ac113ce7ef7c69e4fedd41ce1e7/src/VaultFactory.sol) · [Verifier](https://github.com/yieldnest/vault-factory/blob/a178b941ac364ac113ce7ef7c69e4fedd41ce1e7/src/verifier/VaultVerifierLib.sol#L129-L151)

| Profile | Consumers and rate logic | Public metadata to preserve |
|---|---|---|
| `BaseAssetProvider` | Plain main vault. Base and default receive the configured `rate`. They may be the same address. | `baseAsset()`, `defaultAsset()`, `rate()` |
| `FixedRateProvider` | Inside Flex. Read `TRACKED_ASSET()` and `decimals()` from the accounting token at construction. Both tracked asset and accounting token return `10 ** DECIMALS`. | `ASSET()`, `ACCOUNTING_TOKEN()`, `DECIMALS()` |
| `FlexProvider` | Flex-backed main vault. Base and default receive `parRate`. Strategy shares receive `strategy.convertToAssets(parRate)`. Require `strategy.asset() == defaultAsset` and matching share/default decimals. | `baseAsset()`, `defaultAsset()`, `strategy()`, `parRate()` |

[AssetDeployer](https://github.com/yieldnest/vault-factory/blob/a178b941ac364ac113ce7ef7c69e4fedd41ce1e7/src/lib/AssetDeployer.sol) uses the input asset as default. For supported inputs below 18 decimals, a wrapper becomes the effective base at index 0 and the default moves to index 1. An 18-decimal input occupies both roles at index 0. Main-vault par is `1e18` in both cases.

[FlexStrategyDeployer](https://github.com/yieldnest/vault-factory/blob/a178b941ac364ac113ce7ef7c69e4fedd41ce1e7/src/lib/FlexStrategyDeployer.sol) creates two distinct providers. In the USDC fixture, the inner rate is `1e6`, the outer par rate is `1e18`, and the strategy share is listed with deposits disabled. Do not reuse the outer provider inside the strategy. Preserve factory sequencing so the strategy exists before binding its outer route.

**Integration gate.** The current verifier reads concrete metadata getters. A replacement exposing only `getRate` will fail verification. Preserve compatible constructor inputs and getters via facades, or version the factory, verifier and tests together. Add a direct strategy-rate comparison after a gain and loss alongside the existing [factory tests](https://github.com/yieldnest/vault-factory/blob/a178b941ac364ac113ce7ef7c69e4fedd41ce1e7/test/unit/VaultFactory.t.sol). Check that inner decimals agree with the tracked asset. Reject a zero configured par even where the legacy constructor permits it.

## Rail

[RailProvider](https://github.com/yieldnest/rail-vault/blob/363951788ba773f24c78f1a73a6d86fd4c013969/src/core/RailProvider.sol) · [Deployment wiring](https://github.com/yieldnest/rail-vault/blob/363951788ba773f24c78f1a73a6d86fd4c013969/script/libraries/RailDeploymentLib.sol#L30-L64) · [Metadata checks](https://github.com/yieldnest/rail-vault/blob/363951788ba773f24c78f1a73a6d86fd4c013969/test/unit/RailUpgradeability.t.sol#L205-L217)

Both instances use `10 ** RAIL.decimals()` for par. Preserve the getters `rail()`, `activeRail()`, `unlockedRail()`, `queuedRail()` and `rate()` when replacing the concrete provider. Unused constructor slots contain the zero address. Omit these routes and always reject a query for address zero.

| Consumer | Par assets | Live quote |
|---|---|---|
| QueuedRailStrategy (qRAIL) | RAIL and unlockedRail | None. The inner provider never prices its own shares. |
| StakedRailStrategy (stRAIL) | RAIL and activeRail | `qRail.previewMint(10 ** qRail.decimals())` in raw RAIL units. qRAIL is withdrawable and disabled for user deposits. |

The outer provider uses the cost of minting one whole qRAIL share. If the underlying calculation falls between two raw RAIL units, the mint preview rounds up while `convertToAssets` rounds down. The lower denominator can increase the quantity of qRAIL delivered for the same RAIL value. Keep this route distinct from both Flex precision scaling and the ynLSDe redemption preview.

**Acceptance checks**

- Mirror [live-rate and unsupported-asset tests](https://github.com/yieldnest/rail-vault/blob/363951788ba773f24c78f1a73a6d86fd4c013969/test/unit/StakedRailStrategy.t.sol#L225-L256). Vary qRAIL backing in both directions. Verify the outer NAV tracks the live quote while the par assets remain unchanged. Reject unsupported and omitted addresses for each instance.
- Include a non-exact conversion where the two quote methods differ. Require exact agreement with the mint preview and reject fallback to the floor quote.
- Mirror the [round-trip invariant](https://github.com/yieldnest/rail-vault/blob/363951788ba773f24c78f1a73a6d86fd4c013969/test/unit/RailRoundTripExtraction.t.sol#L155-L191) for both deposit and mint entry. The RAIL value of newly received qRAIL must not exceed the RAIL spent, including any contributions to backing during the test.

## ETH

[Vault 0.4.3 provider](https://github.com/yieldnest/yieldnest-vault/blob/5f46950a6fa8ee384bd0e4e27b0bd1911a640697/src/module/Provider.sol) · [ETH release candidate](https://github.com/yieldnest/yieldnest-vault/blob/0accce078166e728140bcab0874c9e547958dc99/src/module/Provider.sol)

| Asset | Legacy calculation |
|---|---|
| WETH, STETH, OETH | Fixed `1e18`. Treat each non-base peg as an explicit assumption. |
| BUFFER, MORPHO_MEV_CAPITAL_WETH, YNETH, WOETH, EULER_WETH_22_VAULT | `convertToAssets(1e18)` |
| YNLSDE | `previewRedeem(1e18)` |
| WSTETH | STETH `getPooledEthByShares(1e18)` |
| AAVE_A_WSTETH | Same conversion as WSTETH |
| SMOKEHOUSE_WSTETH, YNFLEX_WSTETH_YNETHX_LVG1 | Convert `1e18` shares, then pass the actual wstETH amount to `getPooledEthByShares`. |
| METH | METH_STAKING_MANAGER `mETHToETH(1e18)` |
| RETH, SWELL | `getExchangeRate()` and `swETHToETHRate()` respectively |
| SFRXETH | Floor of `pricePerShare() * FRX_ETH_WETH_DUAL_ORACLE.getCurveEmaEthPerFrxEth() / 1e18` |
| Explicit WETH strategies | `convertToAssets(1e18)`. Legacy auto-discovery accepts 0.1.0, 0.2.0, 0.3.0 and 0.3.1. Vault 0.4.3 adds 0.4.0. |
| CURVE_LP_YNETH_YNLSDE_STRATEGY | Historical only. First signed result from connector `rate()`, rejecting negative values. Exclude from initial scope unless a consumer remains. |

## BNB

[BNB release candidate](https://github.com/yieldnest/yieldnest-vault/blob/54b54d6202b857b9ff9c3839f399102c0021a8b9/src/module/Provider.sol) · [Earlier BNB branch](https://github.com/yieldnest/yieldnest-vault/blob/143cd14d6b59d74ddb507ae4e86bed0491c5e78d/src/module/Provider.sol)

| Asset | Legacy calculation |
|---|---|
| WBNB | Fixed `1e18` |
| YNWBNBK, YNBNBK, YNCLISBNBK, YNASBNBK, EULER_EWBNB_6_VAULT, AAVE_A_WBNB | Direct `convertToAssets(1e18)`. AAVE_A_WBNB was added in the candidate. Verify the deployed interface before selection. |
| BNBX | BNBX_STAKE_MANAGER `convertBnbXToBnb(1e18)` |
| SLISBNB | SLIS_BNB_STAKE_MANAGER `convertSnBnbToBnb(1e18)` |
| ASBNB | AS_BNB_MINTER `convertToTokens(1e18)`, then convert the result through the slisBNB manager. |
| WBNB strategies | Direct conversion of `1e18` shares. Candidate recognizes 0.1.0, 0.2.0 and 0.3.0. |
| SLISBNB strategies | Convert `1e18` shares, then convert the slisBNB amount to BNB. Candidate recognizes 0.2.0 and 0.3.0. |

## USD and RWA

[USD release candidate](https://github.com/yieldnest/yieldnest-vault/blob/944d21ed6ab46642f7aaee2dbf3d636129aedf86/src/module/Provider.sol) · [RWA release candidate](https://github.com/yieldnest/yieldnest-vault/blob/424a24079f8264bc0e85dea5d0dfb1fe2f4b6be3/src/module/Provider.sol) · [General-provider experiment](https://github.com/yieldnest/yieldnest-vault/blob/9d9dd257ccaf4b9994a5696fdb480fec0cee6355/src/module/Provider.sol)

| Asset | Legacy calculation |
|---|---|
| USD wrappedUSDC, USDC, USDT, GHO, USDE, CRVUSD, USDS, FRAX, FXUSD | Fixed `1e18` in wrapped USDC units. Require per-token approval of the par assumption. |
| FXBASE | `previewRedeem(1e18)` returns two legs. Value FXUSD with divisor `1e18` and USDC with divisor `1e6`. Floor each leg separately, then add. |
| FXSAVE | `floor(convertToAssets(1e18) * rate(FXBASE) / 1e18)` |
| SFRAX, SUSDE, SUSDS, SCRVUSD, SUPER_USDC_VAULT, EVK_VAULT_EUSDC_95 | Direct `convertToAssets(1e18)` |
| MORPHO_GAUNTLET_USDC_VAULT, YNUSDC | `convertToAssets(1e18) * 1e12` |
| AAVE_ETHEREUM_USDC | Uses the WRAPPED_USDC constant. Confirm it matches the configured wrapper. |
| USDC strategies | `convertToAssets(10 ** shareDecimals) * 1e12`. Legacy discovery recognizes 0.2.0 and 0.3.0. |
| RWA WUSDC, USDC | Fixed `1e18` |
| RWA FLEX_STRATEGY_USDC | Direct `convertToAssets(1e18)` |
| General-provider experiment | WUSDC and USDC at par. One strategy using the high-precision quote for USDC/USDT with 6/6 decimals or USDS/USDE with 18/18 decimals. |

### Migration fixtures

- **Basket redemption.** With both legs at par, `0.4e18` FXUSD raw units and `600000` USDC raw units must sum to `1e18`. A downstream FXSAVE conversion of `1.1e18` FXBASE units must produce `1.1e18`.
- **Nested rounding.** Compare the existing two external calls with the new route at identical block state. A precomputed unit rate multiplied by the intermediate amount can differ from converting the amount directly.
- **Strategy onboarding.** Approve an exact address and underlying. A matching version string on an unregistered contract must not grant pricing. Verify any consumers of legacy discovery helpers separately.
- **Negative cases.** Unsupported assets, wrong strategy underlying, mismatched decimals, source reverts and zero quotes must fail explicitly. Document any deliberate change from historical behavior before switching.
