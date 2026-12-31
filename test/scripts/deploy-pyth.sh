#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
runner=script/deploy/deploy-pyth.sh
bash -n "$runner"
bash "$runner" --help >/dev/null

# Run a copy so neither .env nor any real broadcast can be used or overwritten.
work="$(mktemp -d)"
run_dir=broadcast/DeployPyth.s.sol/56
mkdir -p "$work/bin" "$work/script/deploy" "$work/$run_dir"
cp "$runner" script/deploy/verification-common.sh "$work/script/deploy/"
cd "$work"
cleanup() {
    rm -f bin/cast bin/forge "$runner" script/deploy/verification-common.sh \
        "$run_dir/run-latest.json" .env calls output
    rmdir bin script/deploy script "$run_dir" broadcast/DeployPyth.s.sol broadcast
    cd ..
    rmdir "$work"
}
trap cleanup EXIT

cat > bin/cast <<'MOCK'
#!/usr/bin/env bash
case "$1" in
    chain-id) echo "${MOCK_CHAIN:-56}" ;;
    call)
        case "$3" in
            'coinMarginVault()(address)') printf '0x%040d\n' 7 ;;
            'shareToken()(address)') printf '0x%040d\n' 8 ;;
            'pyth()(address)') printf '0x%040d\n' 9 ;;
            'feeBps()(uint256)') echo 125 ;;
            *) exit 1 ;;
        esac ;;
    abi-encode) shift; printf '%s:' "$@" ;;
    *) exit 1 ;;
esac
MOCK
cat > bin/forge <<'MOCK'
#!/usr/bin/env bash
[[ "$FOUNDRY_PROFILE" == default ]] || exit 1
case "$1" in
    script) echo "$*" >> calls; exit "${MOCK_DEPLOY_EXIT:-0}" ;;
    verify-contract)
        echo "${!#} $*" >> calls
        [[ "${!#}" != "${MOCK_FAIL:-}" ]] ;;
    *) exit 1 ;;
esac
MOCK
chmod +x bin/cast bin/forge
export PATH="$PWD/bin:$PATH"
printf '%s\r\n' 'CHAIN_ID=56' 'RPC_URL=http://localhost:8545' 'PRIVATE_KEY=1' \
    'PYTH_ADDRESS=0x0000000000000000000000000000000000000009' \
    'BACKEND_ADDRESS=0x0000000000000000000000000000000000000010' \
    'FOUNDRY_PROFILE=eip7702' 'ETHERSCAN_API_KEY=' > .env
run() {
    : > calls
    bash "$runner" "$@" >output 2>&1
}
run
grep -q '^script script/DeployPyth.s.sol:DeployPyth .*--legacy' calls
[[ "$(<calls)" != *--broadcast* && "$(<calls)" != *verify-contract* ]]
if run --broadcast; then exit 1; fi
[[ ! -s calls ]]
echo 'ETHERSCAN_API_KEY=synthetic' >> .env
if MOCK_CHAIN=97 run --broadcast; then exit 1; fi
[[ ! -s calls ]]
if MOCK_DEPLOY_EXIT=1 run --broadcast; then exit 1; fi
[[ "$(<calls)" != *verify-contract* ]]

node - > "$run_dir/run-latest.json" <<'NODE'
const names = ["MockUSDC", "ppUSDC", "PerpDex", "PredictionMarketAMM", "opUSDC", "OptionAMM", "TradingAccount7702", "TradingKeySession7702"];
const transactions = names.map((contractName, i) => ({contractName, transactionType: "CREATE", hash: String(i)}));
const receipts = transactions.map((tx, i) => ({
    transactionHash: tx.hash, status: "0x1", contractAddress: "0x" + String(i + 1).padStart(40, "0")
}));
console.log(JSON.stringify({chain: 56, transactions, receipts: receipts.reverse()}));
NODE
run --broadcast
grep -q -- '--broadcast --slow' calls
[[ $(grep -c 'verify-contract' calls) == 10 ]]
grep -q '^src/TradingKeySession7702.sol:TradingKeySession7702 ' calls
grep -q '^src/TradingAccount7702.sol:TradingAccount7702 ' calls
grep -q '^src/CoinMarginVault.sol:CoinMarginVault .*constructor(bool):false:' calls
grep -q '^src/pmUSDC.sol:pmUSDC .*constructor(address):0x0*4:' calls
grep -q '^src/PredictionMarketAMM.sol:PredictionMarketAMM .*:0x0*1:0x0*9:125:' calls
grep -q '^src/PerpDex.sol:PerpDex .*:0x0*1:0x0*9:0x0*2:' calls
grep -q '^src/OptionAMM.sol:OptionAMM .*:0x0*1:0x0*9:0x0*5:' calls
echo 'PRIVATE_KEY=' >> .env
run --verify-only
[[ $(grep -c 'verify-contract' calls) == 10 && "$(<calls)" != *--broadcast* ]]
if MOCK_FAIL=src/MockUSDC.sol:MockUSDC run --verify-only; then exit 1; fi
grep -q '9 succeeded, 1 failed' output
node - "$run_dir/run-latest.json" <<'NODE'
const fs = require("node:fs");
const file = process.argv[2];
const run = JSON.parse(fs.readFileSync(file, "utf8"));
run.receipts[0].status = "0x0";
fs.writeFileSync(file, JSON.stringify(run));
NODE
if run --verify-only; then exit 1; fi
[[ ! -s calls ]]
grep -q 'Incomplete DeployPyth broadcast' output
echo "Passed Pyth deployment runner checks."
