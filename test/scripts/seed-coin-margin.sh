#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
runner=script/deploy/seed-coin-margin.sh
bash -n "$runner"
fixture="$(mktemp)"
trap 'rm -f "$fixture"' EXIT

cast() {
    [[ "$1" == chain-id ]] || return 1
    echo "$CHAIN_ID"
}
forge() {
    [[ "$2" == script/ConfigureCoinMargin.s.sol:ConfigureCoinMargin ]] || return 1
    [[ " $* " != *" --broadcast "* && "$COIN_M_SEED_TARGET" == "$EXPECTED" ]] || return 1
    if [[ "$CHAIN_ID" == 56 ]]; then
        [[ " $* " == *" --legacy "* && "$USE_MOCK_WBNB" == true ]]
    else
        [[ " $* " != *" --legacy "* ]]
    fi
}
export -f cast forge
printf '%s\n' PRIVATE_KEY=1 RPC_URL=http://localhost:8545 CHAIN_ID=56 USE_MOCK_WBNB=true > "$fixture"
EXPECTED=atlas bash "$runner" "$fixture"
EXPECTED=perp bash "$runner" "$fixture" perp --dry-run
EXPECTED=both bash "$runner" "$fixture" both
printf '%s\n' CHAIN_ID=97 USE_MOCK_WBNB=false >> "$fixture"
EXPECTED=atlas bash "$runner" "$fixture"
printf '%s\n' CHAIN_ID=8453 >> "$fixture"
EXPECTED=both bash "$runner" "$fixture"
echo "Coin-M runner checks passed"
