# Smart contracts

Read [workspace instructions](../AGENTS.md) and the [central guide](../docs/README.md) when available. Check `git status --short` before edits and preserve unrelated work. Use synthetic fixtures and isolated services. Keep credentials, private configuration and signed data out of code, docs and test output.

Solidity protocol with Foundry tests, deployment scripts and a JavaScript option math SDK. Treat `src/` and tests as the primary working sources. Keep changes out of generated output, flattenings, broadcasts and logs. `lib/` contains [nine Git submodules](../docs/dependencies.md), including separate upstream test dependencies.

## Trace a change

- Review Pyth and Atlas implementations of PerpDex, PredictionMarketAMM and OptionAMM side by side. Verify paired tokens, oracle updates, calldata suffixes, units, signer policy, ownership, pause behavior, proof freshness and settlement invariants. Check `src/oracle/AtlasMarketOracle.sol` and `src/CoinMarginVault.sol`.
- Treat OneClickPerpDex, TradingAccount7702 and backend session interfaces separately. Confirm [consumer compatibility](../docs/verification.md) before changing selectors or authorization.
- Update tests for method input and return tuples, indexed events, failure paths and gas/size limits. Coordinate ABI hosts, backend event/indexing code, frontend and backoffice ABI users, staking ABI and liquidation bot. Keep `sdk/option-math.mjs` aligned with Solidity and the separate frontend SDK. See [interface guide](../docs/contracts.md) and [local docs](docs/).
- Preserve pinned gitlinks and existing local deployment configuration work. Do not broadcast, fund, seed, verify against external services or change deployed roles as part of normal test validation.

## Verify

Check `git submodule status --recursive`. Default `foundry.toml` targets Solidity 0.8.20, optimizer runs 1 and via IR. Run `forge fmt --check`, `forge build --sizes` and `forge test` using isolated local settings. Run `node --test sdk/option-math.test.mjs` for pricing. The `eip7702` profile uses Solidity 0.8.30 with Prague and `test7702/`. See [PowerShell setup](../docs/development.md).
