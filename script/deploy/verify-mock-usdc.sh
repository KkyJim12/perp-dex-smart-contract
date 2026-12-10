#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/../.."

usage() {
    echo "Usage: bash script/deploy/verify-mock-usdc.sh [environment-file]"
    echo "Verify src/MockUSDC.sol:MockUSDC at USDC_ADDRESS (default environment: .env)."
}
if [[ "$#" -eq 1 && ( "$1" == "--help" || "$1" == "-h" ) ]]; then
    usage
    exit 0
fi
if [[ "$#" -gt 1 || "${1:-}" == -* ]]; then
    usage >&2
    exit 1
fi
ENV_FILE="${1:-.env}"
# shellcheck source=script/deploy/verification-common.sh
source "$SCRIPT_DIR/verification-common.sh"

require_address USDC_ADDRESS
require_contract_code USDC_ADDRESS
verify_contract "$USDC_ADDRESS" src/MockUSDC.sol:MockUSDC
(( FAILURE_COUNT == 0 ))
