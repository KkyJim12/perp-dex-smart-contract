#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    echo "Usage: bash script/deploy/seed-coin-margin.sh [environment-file] [both|perp|atlas] [--dry-run|--broadcast]"
    echo "Defaults to .env and a simulation. Uses atlas on BNB chains 56 and 97 and both contracts elsewhere."
    exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/../.."
ENV_FILE="${1:-.env}"
TARGET="${2:-}"
MODE="${3:---dry-run}"
if [[ "$#" -gt 3 || (-n "$TARGET" && "$TARGET" != both && "$TARGET" != perp && "$TARGET" != atlas) ||
    ("$MODE" != --dry-run && "$MODE" != --broadcast) ]]; then
    echo "Usage: bash script/deploy/seed-coin-margin.sh [environment-file] [both|perp|atlas] [--dry-run|--broadcast]" >&2
    exit 1
fi
if [[ ! -f "$ENV_FILE" ]]; then
    echo "Error: environment file not found: $ENV_FILE" >&2
    exit 1
fi
set -a
# shellcheck disable=SC1090
source <(tr -d '\r' < "$ENV_FILE")
set +a
if [[ -z "$TARGET" ]]; then
    TARGET=both
    if [[ "${CHAIN_ID:-}" == 56 || "${CHAIN_ID:-}" == 97 ]]; then TARGET=atlas; fi
fi
export COIN_M_SEED_TARGET="$TARGET"
export USE_MOCK_WBNB="${USE_MOCK_WBNB:-false}"

: "${PRIVATE_KEY:?PRIVATE_KEY is required}"
: "${RPC_URL:?RPC_URL is required}"
: "${CHAIN_ID:?CHAIN_ID is required}"
if [[ -n "${FOUNDRY_DIR:-}" ]]; then export PATH="$PATH:$FOUNDRY_DIR/bin"; fi
if [[ -n "${HOME:-}" ]]; then export PATH="$PATH:$HOME/.foundry/bin"; fi
for COMMAND in forge cast; do
    if ! command -v "$COMMAND" >/dev/null 2>&1; then
        echo "Error: $COMMAND must be available on PATH." >&2
        exit 1
    fi
done
ACTUAL_CHAIN_ID="$(cast chain-id --rpc-url "$RPC_URL")"
if [[ "$ACTUAL_CHAIN_ID" != "$CHAIN_ID" ]]; then
    echo "Error: RPC chain ID is $ACTUAL_CHAIN_ID but CHAIN_ID is $CHAIN_ID." >&2
    exit 1
fi

ARGS=(script script/ConfigureCoinMargin.s.sol:ConfigureCoinMargin --rpc-url "$RPC_URL" --slow -vvv)
if [[ "$MODE" == --broadcast ]]; then ARGS+=(--broadcast); fi
if [[ "$CHAIN_ID" == 56 ]]; then ARGS+=(--legacy); fi
forge "${ARGS[@]}"
