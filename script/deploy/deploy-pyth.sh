#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/../.."

usage() {
    echo "Usage: bash script/deploy/deploy-pyth.sh [environment-file] [--dry-run|--broadcast|--verify-only]"
    echo "Default: simulate a fresh Pyth deployment and 100M MockUSDC backend mint."
    echo "  --broadcast    Deploy, seed, authorize, mint and verify all nine contracts."
    echo "  --verify-only  Verify the latest confirmed DeployPyth run without sending transactions."
}

ENV_FILE=.env
if [[ $# -gt 0 && "$1" != -* ]]; then ENV_FILE=$1; shift; fi
if (( $# > 1 )); then usage >&2; exit 1; fi
readonly MODE="${1:---dry-run}"
case "$MODE" in
    -h|--help) usage; exit 0 ;;
    --dry-run|--broadcast|--verify-only) ;;
    *) usage >&2; exit 1 ;;
esac

# shellcheck source=script/deploy/verification-common.sh
source "$SCRIPT_DIR/verification-common.sh" "$MODE"
export FOUNDRY_PROFILE=default
if [[ "$MODE" != --dry-run ]] && ! command -v node >/dev/null; then
    echo "Error: Node.js is required to read deployment receipts." >&2
    exit 1
fi

if [[ "$MODE" != --verify-only ]]; then
    : "${PRIVATE_KEY:?PRIVATE_KEY is required}"
    require_address PYTH_ADDRESS
    require_address BACKEND_ADDRESS
    export PREDICTION_FEE_BPS="${PREDICTION_FEE_BPS:-300}"
    args=(script script/DeployPyth.s.sol:DeployPyth --rpc-url "$RPC_URL")
    if [[ "$CHAIN_ID" == 56 || "$CHAIN_ID" == 97 ]]; then args+=(--legacy); fi
    if [[ "$CHAIN_ID" == 97 ]]; then args+=(--with-gas-price "${ETH_GAS_PRICE:-200000000}"); fi
    if [[ "$MODE" == --broadcast ]]; then
        args+=(--broadcast --slow)
    else
        echo "Simulation only. Use --broadcast to deploy and verify."
    fi
    echo "Pyth markets on chain $CHAIN_ID with fresh MockUSDC and a 100M backend mint."
    if ! forge "${args[@]}" 2>&1 | redact_output; then
        echo "Deployment failed. Check broadcast/DeployPyth.s.sol/$CHAIN_ID/ before retrying." >&2
        exit 1
    fi
    if [[ "$MODE" == --dry-run ]]; then exit 0; fi
    echo "Deployment and mint confirmed. Use --verify-only if verification fails."
fi

# Use confirmed CREATE receipts, never old addresses from the environment or a dry run.
RUN_FILE="broadcast/DeployPyth.s.sol/$CHAIN_ID/run-latest.json"
addresses="$(node - "$RUN_FILE" <<'NODE'
let run;
try {
    run = JSON.parse(require("node:fs").readFileSync(process.argv[2], "utf8"));
} catch {
    console.error("Cannot read the DeployPyth broadcast at " + process.argv[2]);
    process.exit(1);
}
const {transactions, receipts, chain} = run;
if (String(chain) !== process.env.CHAIN_ID) throw Error("Wrong deployment chain");
const confirmed = new Map(receipts.filter(r => Number(r.status) === 1).map(r => [r.transactionHash, r]));
if (transactions.some(t => !t.hash || !confirmed.has(t.hash))) throw Error("Incomplete DeployPyth broadcast");
const names = ["MockUSDC", "ppUSDC", "PerpDex", "PredictionMarketAMM", "opUSDC", "OptionAMM"];
// Older broadcasts predate the optional account implementation.
if (transactions.some(t => t.contractName === "TradingAccount7702")) names.push("TradingAccount7702");
if (transactions.some(t => t.contractName === "TradingKeySession7702")) names.push("TradingKeySession7702");
console.log(names.map(name => {
    const tx = transactions.find(t => t.transactionType === "CREATE" && t.contractName === name);
    const address = confirmed.get(tx?.hash)?.contractAddress;
    if (!address) throw Error("Missing deployment receipt for " + name);
    return address;
}).join(" "));
NODE
)"
read -r USDC_ADDRESS PPUSDC_ADDRESS PERPDEX_ADDRESS PREDICTION_MARKET_AMM_ADDRESS \
    OPUSDC_ADDRESS OPTION_AMM_ADDRESS TRADING_ACCOUNT7702_ADDRESS TRADING_SESSION_DELEGATE_ADDRESS <<< "$addresses"

read_contract() {
    cast call "$1" "$2" --rpc-url "$RPC_URL" 2> >(redact_output >&2)
}
COIN_MARGIN_VAULT_ADDRESS="$(read_contract "$PERPDEX_ADDRESS" 'coinMarginVault()(address)')"
PMUSDC_ADDRESS="$(read_contract "$PREDICTION_MARKET_AMM_ADDRESS" 'shareToken()(address)')"
PYTH_ADDRESS="$(read_contract "$PERPDEX_ADDRESS" 'pyth()(address)')"
fee="$(read_contract "$PREDICTION_MARKET_AMM_ADDRESS" 'feeBps()(uint256)')"
for name in USDC_ADDRESS PPUSDC_ADDRESS PERPDEX_ADDRESS COIN_MARGIN_VAULT_ADDRESS \
    PREDICTION_MARKET_AMM_ADDRESS PMUSDC_ADDRESS OPUSDC_ADDRESS OPTION_AMM_ADDRESS; do
    require_address "$name"
    echo "$name=${!name}"
done
if [[ "$MODE" == --broadcast || -n "$TRADING_ACCOUNT7702_ADDRESS" ]]; then
    require_address TRADING_ACCOUNT7702_ADDRESS
    echo "TRADING_ACCOUNT7702_ADDRESS=$TRADING_ACCOUNT7702_ADDRESS"
fi

if [[ "$MODE" == --broadcast || -n "$TRADING_SESSION_DELEGATE_ADDRESS" ]]; then
    require_address TRADING_SESSION_DELEGATE_ADDRESS
    echo "TRADING_SESSION_DELEGATE_ADDRESS=$TRADING_SESSION_DELEGATE_ADDRESS"
fi

perp_args="$(cast abi-encode 'constructor(address,address,address)' "$USDC_ADDRESS" "$PYTH_ADDRESS" "$PPUSDC_ADDRESS")"
coin_args="$(cast abi-encode 'constructor(bool)' false)"
prediction_args="$(cast abi-encode 'constructor(address,address,uint256)' "$USDC_ADDRESS" "$PYTH_ADDRESS" "$fee")"
pm_args="$(cast abi-encode 'constructor(address)' "$PREDICTION_MARKET_AMM_ADDRESS")"
option_args="$(cast abi-encode 'constructor(address,address,address)' "$USDC_ADDRESS" "$PYTH_ADDRESS" "$OPUSDC_ADDRESS")"

verify_contract "$USDC_ADDRESS" src/MockUSDC.sol:MockUSDC
verify_contract "$PPUSDC_ADDRESS" src/ppUSDC.sol:ppUSDC
verify_contract "$PERPDEX_ADDRESS" src/PerpDex.sol:PerpDex "$perp_args"
verify_contract "$COIN_MARGIN_VAULT_ADDRESS" src/CoinMarginVault.sol:CoinMarginVault "$coin_args"
verify_contract "$PREDICTION_MARKET_AMM_ADDRESS" src/PredictionMarketAMM.sol:PredictionMarketAMM "$prediction_args"
verify_contract "$PMUSDC_ADDRESS" src/pmUSDC.sol:pmUSDC "$pm_args"
verify_contract "$OPUSDC_ADDRESS" src/opUSDC.sol:opUSDC
verify_contract "$OPTION_AMM_ADDRESS" src/OptionAMM.sol:OptionAMM "$option_args"
if [[ -n "$TRADING_ACCOUNT7702_ADDRESS" ]]; then
    verify_contract "$TRADING_ACCOUNT7702_ADDRESS" src/TradingAccount7702.sol:TradingAccount7702
fi

if [[ -n "$TRADING_SESSION_DELEGATE_ADDRESS" ]]; then
    verify_contract "$TRADING_SESSION_DELEGATE_ADDRESS" src/TradingKeySession7702.sol:TradingKeySession7702
fi

echo "Verification complete. $SUCCESS_COUNT succeeded, $FAILURE_COUNT failed."
(( FAILURE_COUNT == 0 ))
