#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: bash script/deploy/seed-atlas-coin-margin.sh [environment-file] [--dry-run|--broadcast]"
    echo "Simulate Coin-M collateral registration for PERPDEX_ATLAS_ADDRESS by default."
}

ENV_FILE=.env
if [[ "$#" -gt 0 && "$1" != -* ]]; then
    ENV_FILE="$1"
    shift
fi
if [[ "$#" -gt 1 ]]; then usage >&2; exit 1; fi
MODE="${1:---dry-run}"
case "$MODE" in
    -h|--help) usage; exit 0 ;;
    --dry-run|--broadcast) ;;
    *) usage >&2; exit 1 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "$SCRIPT_DIR/seed-coin-margin.sh" "$ENV_FILE" atlas "$MODE"
