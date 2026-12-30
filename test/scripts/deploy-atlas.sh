#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
runner=script/deploy/deploy-atlas.sh
bash -n "$runner"
fixture="$(mktemp)"
trap 'rm -f "$fixture"' EXIT

# Keep these checks offline, including the runner's chain ID check.
cast() {
    [[ "$1" == chain-id ]] || return 1
    echo "$CHAIN_ID"
}
forge() {
    [[ "$1" == script && "$2" == script/DeployAtlas.s.sol:DeployAtlas ]] || return 1
    [[ " $* " != *" --broadcast "* ]] || return 1
    if [[ "$CHAIN_ID" == 97 || "$CHAIN_ID" == 56 ]]; then
        [[ " $* " == *" --legacy "* ]] || return 1
    else
        [[ " $* " != *" --legacy "* ]] || return 1
    fi
    if [[ "$CHAIN_ID" == 97 ]]; then
        [[ " $* " == *" --with-gas-price $EXPECTED_PRICE "* ]] || return 1
    else
        [[ " $* " != *" --with-gas-price "* ]] || return 1
    fi
    echo "Simulated Atlas"
}
export -f cast forge
unset USDC_ADDRESS ETH_GAS_PRICE
export EXPECTED_PRICE=200000000
printf '%s\r\n' PRIVATE_KEY=1 RPC_URL=http://localhost:8545 CHAIN_ID=97 DEPLOY_MOCK_USDC=false > "$fixture"
output="$(bash "$runner" "$fixture" --dry-run)"
[[ "$output" == *"Collateral: fresh MockUSDC"* && "$output" == *"Simulated Atlas"* ]]

EXPECTED_PRICE=300000000 ETH_GAS_PRICE=300000000 bash "$runner" "$fixture" --dry-run >/dev/null
printf '%s\n' CHAIN_ID=56 USE_MOCK_WBNB=true >> "$fixture"
output="$(bash "$runner" "$fixture" --dry-run)"
[[ "$output" == *"Coin-M: fresh MockWBNB"* ]]
printf '%s\n' CHAIN_ID=8453 USDC_ADDRESS=0x0000000000000000000000000000000000000001 >> "$fixture"
output="$(bash "$runner" "$fixture")"
[[ "$output" == *"Collateral: fresh MockUSDC"* && "$output" == *"Simulated Atlas"* ]]
echo "Atlas runner checks passed"
