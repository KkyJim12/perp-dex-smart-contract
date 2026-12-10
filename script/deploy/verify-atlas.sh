#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/../.."

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    echo "Usage: bash script/deploy/verify-atlas.sh [environment-file]"
    echo "Verify the three Atlas vaults and their LP tokens (default environment: .env)."
    exit 0
fi
if [[ "$#" -gt 1 || "${1:-}" == -* ]]; then
    echo "Usage: bash script/deploy/verify-atlas.sh [environment-file]" >&2
    exit 1
fi
ENV_FILE="${1:-.env}"
# shellcheck source=script/deploy/verification-common.sh
source "$SCRIPT_DIR/verification-common.sh"

# Use the original constructor signer, even if the on-chain signer has rotated.
ATLAS_SIGNER="${ATLAS_SIGNER:-0x59eD4701224fD9e2a85Ef2946c2ab828C1dDC600}"
ADDRESS_VARS=(USDC_ADDRESS ATLAS_PPUSDC_ADDRESS PERPDEX_ATLAS_ADDRESS ATLAS_OPUSDC_ADDRESS
    OPTION_AMM_ATLAS_ADDRESS ATLAS_PMUSDC_ADDRESS PREDICTION_MARKET_AMM_ATLAS_ADDRESS)
for ADDRESS_VAR in "${ADDRESS_VARS[@]}" ATLAS_SIGNER; do require_address "$ADDRESS_VAR"; done

# Complete preflight before submitting anything to an explorer.
for ADDRESS_VAR in "${ADDRESS_VARS[@]}"; do require_contract_code "$ADDRESS_VAR"; done
read_contract() {
    local name=$1 getter=$2 actual
    if ! actual="$(cast call "${!name}" "$getter" --rpc-url "$RPC_URL" 2>/dev/null)"; then
        echo "Error: could not read $getter from $name (${!name})." >&2
        echo "Check that $name is the correct contract on chain $CHAIN_ID; vault and LP token addresses are different." >&2
        return 1
    fi
    printf '%s\n' "$actual"
}
assert_link() {
    local name=$1 getter=$2 expected=$3 actual
    actual="$(read_contract "$name" "$getter")"
    if [[ "${actual,,}" != "${expected,,}" ]]; then
        echo "Error: $getter on $name (${!name}) does not match the address configured in $ENV_FILE." >&2
        exit 1
    fi
}
for VAULT in PERPDEX_ATLAS_ADDRESS OPTION_AMM_ATLAS_ADDRESS PREDICTION_MARKET_AMM_ATLAS_ADDRESS; do
    assert_link "$VAULT" 'usdc()(address)' "$USDC_ADDRESS"
done
assert_link PERPDEX_ATLAS_ADDRESS 'ppUSDC()(address)' "$ATLAS_PPUSDC_ADDRESS"
assert_link OPTION_AMM_ATLAS_ADDRESS 'opUSDC()(address)' "$ATLAS_OPUSDC_ADDRESS"
assert_link PREDICTION_MARKET_AMM_ATLAS_ADDRESS 'shareToken()(address)' "$ATLAS_PMUSDC_ADDRESS"

PERP_MAX_AGE="$(read_contract PERPDEX_ATLAS_ADDRESS 'maxPriceAge()(uint256)')"
PREDICTION_FEE="$(read_contract PREDICTION_MARKET_AMM_ATLAS_ADDRESS 'feeBps()(uint256)')"
# Cast can annotate large uints with a scientific-notation suffix.
PERP_MAX_AGE="${PERP_MAX_AGE%% *}"
PREDICTION_FEE="${PREDICTION_FEE%% *}"
PERP_ARGS="$(cast abi-encode 'constructor(address,address,address,uint256)' \
    "$USDC_ADDRESS" "$ATLAS_PPUSDC_ADDRESS" "$ATLAS_SIGNER" "$PERP_MAX_AGE")"
OPTION_ARGS="$(cast abi-encode 'constructor(address,address,address)' \
    "$USDC_ADDRESS" "$ATLAS_SIGNER" "$ATLAS_OPUSDC_ADDRESS")"
PREDICTION_ARGS="$(cast abi-encode 'constructor(address,address,uint256)' \
    "$USDC_ADDRESS" "$ATLAS_SIGNER" "$PREDICTION_FEE")"
PMUSDC_ARGS="$(cast abi-encode 'constructor(address)' "$PREDICTION_MARKET_AMM_ATLAS_ADDRESS")"

echo "Atlas verification: chain $CHAIN_ID, provider $VERIFIER"
verify_contract "$ATLAS_PPUSDC_ADDRESS" src/ppUSDC.sol:ppUSDC
verify_contract "$ATLAS_OPUSDC_ADDRESS" src/opUSDC.sol:opUSDC
verify_contract "$PERPDEX_ATLAS_ADDRESS" src/PerpDexAtlas.sol:PerpDexAtlas "$PERP_ARGS"
verify_contract "$OPTION_AMM_ATLAS_ADDRESS" src/OptionAMMAtlas.sol:OptionAMMAtlas "$OPTION_ARGS"
verify_contract "$PREDICTION_MARKET_AMM_ATLAS_ADDRESS" src/PredictionMarketAMMAtlas.sol:PredictionMarketAMMAtlas "$PREDICTION_ARGS"
verify_contract "$ATLAS_PMUSDC_ADDRESS" src/pmUSDC.sol:pmUSDC "$PMUSDC_ARGS"

echo "Verification complete: $SUCCESS_COUNT succeeded, $FAILURE_COUNT failed."
if [[ "$VERIFIER" == sourcify && ( "$CHAIN_ID" == 4663 || "$CHAIN_ID" == 46630 ) ]]; then
    echo "Sourcify verification does not confirm a verified badge on Blockscout; a separate import may be needed."
fi
if (( FAILURE_COUNT > 0 )); then exit 1; fi
