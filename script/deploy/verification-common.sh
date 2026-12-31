#!/usr/bin/env bash
# Sourced by verification runners after selecting ENV_FILE and the repository root.

if [[ ! -f "$ENV_FILE" ]]; then
    echo "Error: environment file not found: $ENV_FILE" >&2
    exit 1
fi
set -a
# shellcheck disable=SC1090
source <(tr -d '\r' < "$ENV_FILE")
set +a

for REQUIRED_VAR in RPC_URL CHAIN_ID; do
    if [[ -z "${!REQUIRED_VAR:-}" ]]; then
        echo "Error: $REQUIRED_VAR is required in $ENV_FILE." >&2
        exit 1
    fi
done

# Match the deployment runner's discovery for Git Bash and custom installations.
if ! command -v forge >/dev/null 2>&1 || ! command -v cast >/dev/null 2>&1; then
    FOUNDRY_PATHS=()
    if [[ -n "${FOUNDRY_DIR:-}" ]]; then FOUNDRY_PATHS+=("$FOUNDRY_DIR/bin"); fi
    if [[ -n "${HOME:-}" ]]; then FOUNDRY_PATHS+=("$HOME/.foundry/bin"); fi
    if [[ -n "${USERPROFILE:-}" ]] && command -v cygpath >/dev/null 2>&1; then
        WINDOWS_PROFILE="$(cygpath -u "$USERPROFILE")"
        FOUNDRY_PATHS+=("$WINDOWS_PROFILE/.foundry/bin")
    fi
    for FOUNDRY_BIN in "${FOUNDRY_PATHS[@]}"; do
        if [[ -d "$FOUNDRY_BIN" ]]; then export PATH="$PATH:$FOUNDRY_BIN"; fi
    done
fi
if ! command -v forge >/dev/null 2>&1 || ! command -v cast >/dev/null 2>&1; then
    echo "Error: could not find Foundry (forge and cast). Add its bin directory to PATH or set FOUNDRY_DIR." >&2
    exit 1
fi

require_address() {
    local name=$1 value=${!1:-}
    if [[ ! "$value" =~ ^0x[0-9a-fA-F]{40}$ || "$value" == "0x0000000000000000000000000000000000000000" ]]; then
        echo "Error: $name must be a nonzero contract or signer address." >&2
        exit 1
    fi
}

if ! ACTUAL_CHAIN_ID="$(cast chain-id --rpc-url "$RPC_URL" 2>/dev/null)"; then
    echo "Error: could not read chain ID from RPC." >&2
    exit 1
fi
if [[ "$ACTUAL_CHAIN_ID" != "$CHAIN_ID" ]]; then
    echo "Error: RPC chain ID is $ACTUAL_CHAIN_ID but CHAIN_ID is $CHAIN_ID." >&2
    exit 1
fi

url_encode() {
    local LC_ALL=C value=$1 encoded='' character escaped i
    for (( i=0; i<${#value}; i++ )); do
        character=${value:i:1}
        case "$character" in
            [a-zA-Z0-9.~_-]) encoded+=$character ;;
            *) printf -v escaped '%%%02X' "'$character"; encoded+=$escaped ;;
        esac
    done
    printf '%s' "$encoded"
}

VERIFIER=etherscan
VERIFIER_URL="https://api.etherscan.io/v2/api?chainid=$CHAIN_ID"
VERIFIER_API_KEY="${ETHERSCAN_API_KEY:-}"
VERIFIER_API_KEY_ENCODED=""
case "$CHAIN_ID" in
    143|10143)
        VERIFIER=sourcify
        VERIFIER_URL="${MONAD_SOURCIFY_URL:-https://sourcify-api-monad.blockvision.org/}"
        VERIFIER_API_KEY=""
        ;;
    4663|46630)
        VERIFIER=sourcify
        VERIFIER_URL="https://sourcify.dev/server/"
        VERIFIER_API_KEY=""
        if [[ "$CHAIN_ID" == "4663" && -n "${BLOCKSCOUT_API_KEY:-}" ]]; then
            VERIFIER=blockscout
            VERIFIER_API_KEY="$BLOCKSCOUT_API_KEY"
            VERIFIER_API_KEY_ENCODED="$(url_encode "$VERIFIER_API_KEY")"
            VERIFIER_URL="https://api.blockscout.com/v2/api?chain_id=$CHAIN_ID&apikey=$VERIFIER_API_KEY_ENCODED"
        fi
        ;;
esac
if [[ "${1:-}" != --dry-run && "$VERIFIER" == etherscan && -z "$VERIFIER_API_KEY" ]]; then
    echo "Error: ETHERSCAN_API_KEY is required for Etherscan API V2 on chain $CHAIN_ID." >&2
    exit 1
fi

require_contract_code() {
    local name=$1 code
    code="$(cast code "${!name}" --rpc-url "$RPC_URL")" || return 1
    if [[ -z "$code" || "$code" == "0x" ]]; then
        echo "Error: no contract code at $name (${!name}) on chain $CHAIN_ID. Check the address in the confirmed deployment receipt." >&2
        return 1
    fi
}

redact_output() {
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ -n "${PRIVATE_KEY:-}" ]]; then line=${line//"$PRIVATE_KEY"/[redacted]}; fi
        if [[ -n "$VERIFIER_API_KEY" ]]; then line=${line//"$VERIFIER_API_KEY"/[redacted]}; fi
        if [[ -n "$VERIFIER_API_KEY_ENCODED" ]]; then line=${line//"$VERIFIER_API_KEY_ENCODED"/[redacted]}; fi
        if [[ -n "$RPC_URL" ]]; then line=${line//"$RPC_URL"/[RPC URL redacted]}; fi
        printf '%s\n' "$line"
    done
}

SUCCESS_COUNT=0
FAILURE_COUNT=0
verify_contract() {
    local address=$1 contract=$2 constructor_args=${3:-} verification_exit=0
    local args=(verify-contract --rpc-url "$RPC_URL" --chain "$CHAIN_ID"
        --compiler-version 0.8.20 --num-of-optimizations 1 --via-ir
        --verifier "$VERIFIER" --verifier-url "$VERIFIER_URL")
    if [[ "$VERIFIER" != sourcify || "$CHAIN_ID" == 4663 || "$CHAIN_ID" == 46630 ]]; then
        args+=(--watch --retries 30 --delay 10)
    fi
    if [[ "$VERIFIER" != sourcify ]]; then args+=(--etherscan-api-key "$VERIFIER_API_KEY"); fi
    if [[ "$VERIFIER" == blockscout ]]; then args+=(--skip-is-verified-check); fi
    if [[ -n "$constructor_args" ]]; then args+=(--constructor-args "$constructor_args"); fi
    args+=("$address" "$contract")

    echo "Verifying $contract at $address ($VERIFIER)..."
    if [[ "$VERIFIER" == sourcify ]]; then
        # Prevent an unrelated dotenv Etherscan key from changing the provider.
        ETHERSCAN_API_KEY= VERIFIER_API_KEY= FOUNDRY_PROFILE=default forge "${args[@]}" 2>&1 |
            redact_output || verification_exit=$?
    else
        FOUNDRY_PROFILE=default forge "${args[@]}" 2>&1 | redact_output || verification_exit=$?
    fi
    if (( verification_exit == 0 )); then
        SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
    else
        echo "Failed to verify $contract." >&2
        FAILURE_COUNT=$((FAILURE_COUNT + 1))
    fi
}
