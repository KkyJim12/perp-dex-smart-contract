#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export FOUNDRY_PROFILE=default
export PATH="$PATH:${FOUNDRY_DIR:-$HOME/.foundry}/bin"

usage() {
    echo "Usage: bash script/deploy/seed-pyth-option-pairs.sh [environment-file] [--dry-run|--broadcast]"
    echo "Complete BTC, ETH and SOL on the Pyth OptionAMM. Defaults to simulation."
}

ENV_FILE=.env
if [[ $# -gt 0 && "$1" != -* ]]; then ENV_FILE=$1; shift; fi
if (( $# > 1 )); then usage >&2; exit 1; fi
case "${1:---dry-run}" in
    --help|-h) usage; exit 0 ;;
    --dry-run) exec bash "$SCRIPT_DIR/seed-initial-pairs.sh" "$ENV_FILE" option --dry-run ;;
    --broadcast) exec bash "$SCRIPT_DIR/seed-initial-pairs.sh" "$ENV_FILE" option ;;
    *) usage >&2; exit 1 ;;
esac
