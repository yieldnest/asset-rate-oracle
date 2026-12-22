# YieldNest Rate Provider

The rate provider quotes one whole token in the raw units of a YieldNest vault’s base asset.

- [Middleware and static call prototype and examples](docs/prototype.md)
- [V1 specification](docs/specification.md)
- [Provider compatibility inventory](docs/compatibility.md)

## Tests

Run `forge test` for the offline unit suite. For the [Ethereum integration suite](test/mainnet/StaticCallRateProvider.t.sol), set `ETH_MAINNET_RPC_URL` to an archive RPC endpoint and run:

```sh
FOUNDRY_PROFILE=mainnet forge test
```

The mainnet profile pins block 26,683,559. Each case deploys the middleware behind a transparent proxy on the fork, registers a static call adapter and checks exact equality against both the direct protocol calculation and the provider selected by ynETHx or ynUSDx at that block. No transactions are broadcast.
