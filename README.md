# Atlas Perpetual and Prediction Markets

USDC-collateralized smart contracts for leveraged perpetual trading and binary
Up/Down prediction rounds on EVM networks. Atlas signed pull-oracle quotes
verify prices supplied with each transaction. Liquidity providers fund separate
vaults and receive LP tokens representing their shares.

## Contracts

| Contract | Purpose | LP token |
| --- | --- | --- |
| [PerpDexAtlas](src/PerpDexAtlas.sol) | Leveraged long/short positions, TP/SL, liquidation, and pooled liquidity | [ppUSDC](src/ppUSDC.sol) |
| [PredictionMarketAMMAtlas](src/PredictionMarketAMMAtlas.sol) | Binary Up/Down rounds with fixed winning payouts and automatic settlement | [pmUSDC](src/pmUSDC.sol) |
| [AtlasMarketOracle](src/oracle/AtlasMarketOracle.sol) | Shared signature and price validation for Atlas prediction and option vaults | — |
| [MockUSDC](src/MockUSDC.sol) | Six-decimal test collateral with owner minting and a one-time faucet per wallet | — |
| [MockWBNB](src/MockWBNB.sol) | Owner-minted, 18-decimal Coin-M test collateral (`mWBNB`) | — |

The perpetual and prediction vaults have independent liquidity, accounting, and
LP token supplies. Deployment scripts create fresh LP tokens for each vault.
The repository also includes [Atlas options](docs/atlas-markets.md), Pyth-based
markets, and [EIP-7702 trading accounts](docs/eip7702.md).

## Perpetual trading

`PerpDex` (Pyth) and `PerpDexAtlas` let users open long or short positions
with USDC or approved Coin-M collateral. The USDC vault pays trader profits
from its liquidity pool and retains trader losses.

- Leverage, position limits, liquidity allocation, and maximum take-profit are
  configured per pair.
- Users can open/close positions and update take-profit and stop-loss levels.
  Keepers trigger eligible TP/SL orders and liquidate positions using signed
  quotes. These actions require transactions; price changes alone do not execute
  orders.
- Profitable closes charge **3.5% of realized profit**: 1.5% goes to the platform
  vault and 2% stays with LPs. Losing and break-even closes have no winning-profit
  fee. Opening and funding fees are currently disabled.
- LPs approve USDC and call `depositLP(amount)` to receive `ppUSDC`, then use
  `withdrawLP(shares)` to redeem subject to liquidity checks.
- Profit reservations, pair liquidity limits, and a 30% drawdown circuit breaker
  constrain exposure. LP returns depend on trading results and fees.

The owner manages pairs, risk parameters, pauses, and the Atlas signer.
Perpetual trading and keeper actions do not require prediction-worker
permissions. See the [perpetual deployment and API guide](docs/perpdex-atlas.md).

### Coin-M collateral

Each new DEX deployment creates a `CoinMarginVault`, available at
`coinMarginVault()`. Coin-M positions use one approved ERC-20 as both margin and
settlement. Pair size and leverage are checked against the six-decimal USD
value at entry. Payouts and fees convert back using that entry ratio, so the
USD value of the tokens received can change with the collateral price.

The DEX owner can register an ERC-20 directly on that DEX's vault with
`configureCollateral(token, feedId, true)`. Use the token contract address
on the selected chain and its USD feed (Pyth `bytes32` or Atlas `bytes4`
right-padded with zeros to `bytes32`). The vault reads the token's decimals
and creates its LP pool. Fund the pool in the same token before trading.
The backoffice catalog is separate and must match the on-chain registration.
The deployment script below is an alternative for the assets it supports.

1. Set the target DEX addresses and the token addresses and feed IDs in
   `.env`. On [BNB Smart Chain](docs/perpdex-atlas.md#bnb-smart-chain),
   [.env.example](.env.example) includes MockWBNB settings for Pyth and Atlas.
   With `USE_MOCK_WBNB=true`, save the selected chain's confirmed
   MockWBNB address as `COIN_M_WBNB_TOKEN`. This token has no BNB backing
   or redemption. Use it only for testing.
   Seed the perpetual markets first. On chains 56 and 97, the seeder checks
   `COIN_M_WBNB_PYTH_FEED_ID` against the Pyth DEX's `BNB_USD` pair and
   `COIN_M_WBNB_ATLAS_FEED_ID` against the Atlas pair for the selected targets.
   Other networks support WBTC, WETH, AAPLX, NVDAX and TSLAX as optional
   entries. Use the USD feed for the actual collateral token, including any
   token-to-underlying conversion. Pyth feed IDs are `bytes32` and Atlas feed
   IDs are `bytes4`. Set `COIN_M_<SYMBOL>_ENABLED=false` to seed an asset
   with deposits and new positions disabled.
2. Simulate with `bash script/deploy/seed-coin-margin.sh .env`. The default
   is Atlas on chains 56 and 97 and both vaults on other networks. Use
   `perp` or `atlas` to target one DEX. Add `--broadcast` as the last
   argument to register the assets using the DEX owner's key.
   For Pyth only, run `bash script/deploy/seed-coin-margin.sh .env perp --dry-run`
   with `PERPDEX_ADDRESS` set. This includes all configured Pyth collateral.
   For Atlas only, run `bash script/deploy/seed-atlas-coin-margin.sh .env`.
   This uses `PERPDEX_ATLAS_ADDRESS` and each configured token's Atlas feed ID.
3. Anyone can approve the **vault** and call `depositLiquidity(token, assets, minShares)`
   for an enabled token. The vault mints [LP shares](src/CoinMarginLP.sol) to
   the depositor. See [pool accounting](#coin-m-pool-accounting) below.
4. Traders call `openPositionWithCollateral(pair, order, ...)` on the DEX.
   Approve the **vault** for the full order amount before fetching prices.
   The vault transfers the full margin from the caller's wallet at opening.
   An unsuccessful open rolls back the transfer. A separate approval remains
   in effect. There is no standalone trader deposit. The vault emits
   `CollateralDeposited` followed by `CollateralLocked` for the same amount.
   The order contains `token`, `amount`, `minUsdMargin`, `leverage`, `isLong`,
   `takeProfit` and `stopLoss`. Amounts use token base units.
   `minUsdMargin` uses six-decimal USD units and sets the minimum acceptable
   margin value.
5. Supply the market and collateral feeds in the same opening transaction.
   For Pyth, send one `priceUpdateData` array and its update fee. The collateral
   price can be at most 60 seconds old. For Atlas, append a signed payload with
   both feed IDs within the configured freshness window.
6. Use the existing close, TP/SL and liquidation calls with the traded
   market's oracle feed. `ClosePosition` and the DEX position getter report
   six-decimal USD amounts. `CollateralSettled` and the Coin-M vault's
   `positions` getter report token amounts. The vault automatically sends
   positive net proceeds to the trader in the exact ERC-20 locked at entry,
   including on TP/SL and owner closes. A successful transfer emits
   `CollateralWithdrawn` after `CollateralSettled`. A zero payout sends nothing.
7. If the automatic transfer fails, exceeds its 100,000 gas budget or moves
   an inexact amount, the vault rolls back the transfer and emits
   `CollateralPayoutDeferred`. The position still closes. Check
   `balances(token, trader)` and call `withdrawCollateral(token, amount)` from
   the trader's wallet when exact transfers are possible. This balance cannot
   fund a new order. Older vaults may require a claim for every payout.

Use fixed-balance tokens that transfer the exact requested amount and permit
the vault and participants to send and receive the token. Coin-M liquidity
and fees stay in the collateral token. The DEX's LP shares, available pair
liquidity and drawdown metrics measure the USDC pool, while open interest
includes both position types. Disabling a collateral token blocks deposits
and new positions. Existing positions can settle and traders can withdraw.

### Coin-M pool accounting

Each vault creates a separate ERC-20 on registration. Resolve `lpToken(token)`
by chain, DEX and asset address. Shares use the asset's decimals and prefix
its symbol with `pp`. WBNB gives `ppWBNB`. Unbacked MockWBNB gives `ppmWBNB`.

- The first deposit mints one share per asset unit. Subsequent deposits mint
  `floor(assets * supply / totalLiquidity)`. Redemptions return
  `floor(shares * totalLiquidity / supply)`. Both reject zero output. Use
  `previewDeposit` and `previewRedeem` to set minimum outputs.
- `totalLiquidity` includes available and reserved funds. It excludes margin,
  claimable payouts, platform fees and direct transfers. Share prices reflect
  settled profit and loss. Open positions are not marked to market, so entry
  and exit timing around settlements can change which LPs bear gains and losses.
- The depositing wallet can transfer or redeem shares starting the next block.
  Use `redeemLiquidity(token, shares, minAssets)` to burn the caller's shares.
  The payout must fit within `availableLiquidity`, even when an asset is disabled.
  Only the owner can configure collateral or claim platform fees.
- Reconfiguring a live pool preserves its LP token. After a complete loss with
  outstanding shares, the owner can re-enable the asset with `configureCollateral`
  to start a fresh token. Old shares have no claim on new capital.
- `LiquidityDeposited` and `LiquidityRedeemed` include provider, assets and shares.
  The same operations emit `LiquidityFunded` and `LiquidityWithdrawn` for historical
  liquidity charts. Use one event family per calculation.

This version requires a new DEX and its immutable vault. Update addresses,
deployment blocks and ABIs together. Legacy vaults may require prepaid margin
or use wallet top-ups. `supportsWalletFunding()` alone cannot distinguish them.
Existing balances and positions remain with the original deployment.

## Prediction rounds

`PredictionMarketAMMAtlas` is the counterparty to each Up/Down bet. Users pay
USDC and receive an internal, nontransferable balance equal to their fixed gross
payout if they win. **Up wins when closing price >= opening price**; otherwise
Down wins.

### Backend worker flow

```mermaid
flowchart LR
    C["Created (Scheduled)"] -->|"Worker opens with a fresh quote"| T["Trading"]
    T -->|"Worker resolves after expiry with a fresh quote"| R["Resolved: winners paid"]
```

1. The owner calls `authorizeBackend(worker, true)`.
2. The owner or authorized worker calls
   `createMarket(pairId, duration, volatilityBps)` at any time.
3. `openMarket(marketId)` verifies a fresh Atlas quote and starts the round:
   `startTime = block.timestamp`, `endTime = startTime + duration`.
4. Users call `buy(...)` before the five-second trading cutoff.
5. At or after expiry, the worker calls `resolveMarket(marketId)` with a fresh
   quote published at or after expiry. Settlement pays winners, clears outcome
   balances, and releases the round's collateral reservation.

Creation, opening, and resolution require the owner or an authorized backend.
There is no UTC alignment or opening deadline. The worker sends transactions;
the contract does not initiate them automatically.

**Settlement uses the price when the worker executes.** No archived quote from
the exact expiry second is required. A delayed worker can change the outcome
compared with the price observed at expiry, so it controls settlement timing
and must follow the intended policy. Quotes must still be at most five seconds
old.

### Payouts and liquidity

| Setting | Behavior |
| --- | --- |
| Round duration | 5 minutes, 15 minutes, 1 hour, or 1 day |
| Annualized volatility | 100–50,000 bps; fixed when the round is created |
| Prediction fee | Fixed at deployment; defaults to 300 bps (3%), maximum 500 bps (5%) |
| Odds | Price, time remaining, and volatility determine payout; supported model probabilities are 1%–95% |
| Collateral | Maximum of Up/Down outstanding payouts reserved per round; total utilization capped at 80% |
| Participants | Maximum 128 distinct bettors per round |
| LP token | `pmUSDC`, created by the vault; read its address with `shareToken()` |

At the opening price, both directions have 50% model probability. With a 3% fee,
a 100 USDC stake has a gross winning payout of **194 USDC**, including the stake.
The odds model is a heuristic, not a calibrated forecast.

LPs use `deposit(assets, minShares)` and `withdraw(shares, minAssets)`. Deposits
and withdrawals are locked while any round has unresolved exposure. Winners
receive USDC during resolution without a claim transaction. A failed winner
transfer reverts the entire resolution; balances and reserves remain intact
until a successful retry.

See [Atlas prediction integration](docs/atlas-markets.md#prediction-worker-driven-rounds).

## Atlas oracle and units

Append Atlas signed `extraData` to the end of each price-sensitive vault call's
calldata. For batched execution, append it to the inner vault call. Atlas methods
are nonpayable and require no native oracle update fee; network gas still applies.

| Value | Format |
| --- | --- |
| USDC amounts and Atlas perp/prediction LP shares | 6 decimals; 1 USDC = `1e6` |
| Atlas feed ID | `bytes4` |
| Signed Atlas prices | 18 decimals |
| Perpetual TP/SL arguments and stored position prices | 8 decimals; Atlas prices are scaled down |
| Prediction `currentPrice`, opening price, and closing price | 18 decimals |
| Prediction probability | `1e18` scale |

Perpetual freshness is fixed at deployment with `ATLAS_MAX_PRICE_AGE` (1–5
seconds). Prediction freshness is fixed at five seconds. Both verify the
configured signer and feed, reject future/stale timestamps, and prevent accepted
feed timestamps from moving backwards. Prediction also rejects conflicting
prices at the same timestamp.

Use the generated ABI for each deployed contract. Prediction's three-argument
`createMarket`, `Market` tuple, and lifecycle events follow the worker flow above.
These vaults require new deployments to adopt contract changes.

## Setup

Install Foundry, then initialize dependencies and build:

```bash
git submodule update --init --recursive
forge build --sizes
```

If Git Bash cannot find Foundry, run:

```bash
export PATH="$PATH:$HOME/.foundry/bin"
forge --version
```

Create a local `.env` using [.env.example](.env.example). It targets
[BNB Smart Chain mainnet (56)](docs/perpdex-atlas.md#bnb-smart-chain)
by default. Replace the network and collateral settings together when
switching chains.

```dotenv
PRIVATE_KEY=0xYOUR_DEPLOYER_PRIVATE_KEY
RPC_URL=https://your-rpc-url
CHAIN_ID=YOUR_CHAIN_ID
USDC_ADDRESS=                  # Input for single vaults, output for combined Atlas
ATLAS_SIGNER=0xYOUR_TRUSTED_ATLAS_SIGNER
ATLAS_MAX_PRICE_AGE=5
PREDICTION_FEE_BPS=300
```

`ATLAS_SIGNER` identifies the trusted signing EOA. Fetch signed payloads through
the backend or transaction client. Keep private keys and API credentials in the
local environment, outside source control.

Load the environment for direct Foundry commands:

```bash
set -a
source <(tr -d '\r' < .env)
set +a
export FOUNDRY_PROFILE=default
```

### Test collateral

Every new combined Atlas deployment creates a six-decimal `MockUSDC` first.
All three vaults share it, even if `DEPLOY_MOCK_USDC=false` or `USDC_ADDRESS` is set.
For a single-vault deployment, supply an existing token address or create one first:

```bash
forge create src/MockUSDC.sol:MockUSDC \
  --rpc-url "$RPC_URL" --private-key "$PRIVATE_KEY" --broadcast
```

Save the confirmed token address as `USDC_ADDRESS` in `.env` and reload the
environment before direct deployment commands. `MockUSDC` has owner minting and
a public faucet.

## Deploy

Run commands from the repository root. Direct Foundry commands require the
loaded environment above; Bash runners load their environment file themselves.

### Perpetual vault only

```bash
# Check the RPC chain ID matches CHAIN_ID.
cast chain-id --rpc-url "$RPC_URL"

# Simulate, then deploy the vault and a fresh ppUSDC token.
forge script script/DeployPerpDexAtlas.s.sol --rpc-url "$RPC_URL"
forge script script/DeployPerpDexAtlas.s.sol --rpc-url "$RPC_URL" --broadcast --slow
```

### Prediction vault only

```bash
bash script/deploy/deploy-prediction-atlas.sh .env --dry-run
bash script/deploy/deploy-prediction-atlas.sh .env --broadcast
```

The prediction runner deploys the vault and its fresh `pmUSDC`. It checks the RPC
chain ID and supports `--broadcast --resume` for a saved deployment, or
`--broadcast --start-fresh` to archive an unfinished broadcast and deploy anew.
Inspect confirmed receipts and the deployer's nonce before choosing recovery.
The runner does not update `.env`.

### Combined Atlas deployment

The combined runner deploys **perpetual, prediction, and option** vaults, each
with a fresh LP token:

```bash
bash script/deploy/deploy-atlas.sh .env --dry-run
bash script/deploy/deploy-atlas.sh .env --broadcast
```

Save addresses from confirmed receipts:

| Environment variable | Address |
| --- | --- |
| `USDC_ADDRESS` | Fresh MockUSDC shared by the three Atlas vaults |
| `COIN_M_WBNB_TOKEN` | Fresh MockWBNB when `USE_MOCK_WBNB=true` |
| `PERPDEX_ATLAS_ADDRESS` | Perpetual vault |
| `ATLAS_PPUSDC_ADDRESS` | Its fresh `ppUSDC` token |
| `PREDICTION_MARKET_AMM_ATLAS_ADDRESS` | Prediction vault |
| `ATLAS_PMUSDC_ADDRESS` | Prediction `shareToken()` |

Combined deployments also require `OPTION_AMM_ATLAS_ADDRESS` and
`ATLAS_OPUSDC_ADDRESS`. After recording all six vault/token addresses and
`USDC_ADDRESS`, run `bash script/deploy/verify-atlas.sh .env` to verify the
three vaults and their LP tokens.

To verify MockUSDC on its own, set `USDC_ADDRESS` to the token address from the
confirmed deployment receipt and run `bash script/deploy/verify-mock-usdc.sh .env`.
On Base, the script uses `RPC_URL`, `CHAIN_ID=8453`, and `ETHERSCAN_API_KEY`.

## Register markets and fund liquidity

Initial registries are empty. Simulate and seed each deployed vault:

```bash
bash script/deploy/seed-atlas-pairs.sh .env perp --dry-run
bash script/deploy/seed-atlas-pairs.sh .env perp --broadcast
bash script/deploy/seed-atlas-pairs.sh .env prediction --dry-run
bash script/deploy/seed-atlas-pairs.sh .env prediction --broadcast
```

The seeder requires ownership and an empty registry. It registers 15 configured
markets in both perpetuals and prediction:

| Group | Markets | Initial perpetual max leverage | Max position size |
| --- | --- | --- | --- |
| Major crypto | BTC, ETH, SOL | 500x | 500,000 USDC |
| Other crypto | BNB, HYPE, DOGE, XRP, ZEC | 250x | 500,000 USDC |
| Stocks | AAPL, MSFT, AMZN, GOOGL, META, NVDA, TSLA | 100x | 50,000 USDC |

These are seeder defaults; owners can change perpetual risk settings. Prediction
uses ticker pair names; perpetuals use `TICKER_USD`. Feed overrides use
`ATLAS_*_FEED_ID` in `.env.example` and must be unique, nonzero `bytes4` values.
The default BTC feed is quoted in USDT and consumed directly without a USDT/USD
conversion. See [initial feed/risk configuration](script/AtlasInitialPairConfig.sol).

After seeding, approve USDC for the vault and deposit liquidity. Authorize the
prediction worker with `authorizeBackend(worker, true)` before it creates,
opens, or resolves rounds. The owner can also perform these actions. Perpetual
keepers submit fresh signed quotes for eligible TP/SL and liquidation calls.

## Tests and documentation

```bash
# Atlas perpetual and prediction contracts, oracle, and deployments.
forge test --match-contract 'PerpDexAtlasTest|PredictionMarketAMMAtlasTest|AtlasMarketOracleTest|DeployPerpDexAtlasTest|DeployAtlasMarketsTest|DeployAtlasTest|ConfigureAtlasPairsTest' -vv

# Prediction deployment runner, using mocked Foundry commands.
bash test/scripts/deploy-prediction-atlas.sh

# Complete contract suite.
forge test -vv
```

Tests cover signed quotes, freshness, units, signer rotation, accounting,
payouts, worker permissions, delayed settlement, LP reserves, deployment wiring,
and runtime size limits. The default build uses Solidity 0.8.20, optimizer runs
1, and `via_ir`; see [foundry.toml](foundry.toml).

- [Perpetual deployment and API](docs/perpdex-atlas.md)
- [Atlas prediction and option integration](docs/atlas-markets.md)
- [Full deployment reference and other networks](docs/deployment-reference.md)
- [EIP-7702 account integration](docs/eip7702.md)
- [Option pricing and SDK](docs/option-pricing.md)
