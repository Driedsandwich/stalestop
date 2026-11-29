#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

fail() {
    echo "$*" >&2
    exit 1
}

for command in forge cast jq; do
    command -v "$command" >/dev/null || fail "Install $command before deploying."
done

: "${BASE_SEPOLIA_RPC_URL:?Set BASE_SEPOLIA_RPC_URL}"
: "${LASNA_RPC_URL:?Set LASNA_RPC_URL}"
: "${DEPLOYER_PRIVATE_KEY:?Set DEPLOYER_PRIVATE_KEY}"
: "${MAX_AGE_SECONDS:?Set MAX_AGE_SECONDS}"

destination_id=${DESTINATION_CHAIN_ID:-1301}
case "$destination_id" in
    1301)
        destination_key=unichainSepolia
        destination_rpc=${UNICHAIN_SEPOLIA_RPC_URL:?Set UNICHAIN_SEPOLIA_RPC_URL}
        ;;
    84532)
        destination_key=baseSepolia
        destination_rpc=$BASE_SEPOLIA_RPC_URL
        ;;
    *) fail "DESTINATION_CHAIN_ID must be 1301 or 84532." ;;
esac

zero_address=0x0000000000000000000000000000000000000000
cron_emitter=${CRON_EMITTER:-$zero_address}
cron_topic=${CRON_TOPIC:-0}
clock_word=${CRON_TIMESTAMP_WORD:-115792089237316195423570985008687907853269984665640564039457584007913129639935}
reactive_topup=${REACTIVE_TOPUP_WEI:-100000000000000000}
market_topup=${MARKET_TOPUP_WEI:-10000000000000000}

positive_decimal() {
    case "$2" in
        ''|0*|*[!0-9]*) fail "$1 must be a positive decimal integer." ;;
    esac
}
positive_decimal MAX_AGE_SECONDS "$MAX_AGE_SECONDS"
positive_decimal REACTIVE_TOPUP_WEI "$reactive_topup"
positive_decimal MARKET_TOPUP_WEI "$market_topup"

config=config/chains.json
origin_id=$(jq -er '.destinations.baseSepolia.chainId' "$config")
lasna_id=$(jq -er '.reactive.chainId' "$config")
system=$(jq -er '.reactive.systemContract' "$config")
proxy=$(jq -er --arg key "$destination_key" '.destinations[$key].callbackProxy' "$config")

# Validate constructor arguments before sending the feed transaction.
cast abi-encode 'f(address,uint256,uint256,uint256)' "$cron_emitter" "$cron_topic" "$clock_word" "$MAX_AGE_SECONDS" >/dev/null
deployer=$(cast wallet address --private-key "$DEPLOYER_PRIVATE_KEY")

check_rpc() {
    local actual
    actual=$(cast chain-id --rpc-url "$2")
    [ "$actual" = "$3" ] || fail "$1 must serve chain $3, got $actual."
}
check_code() {
    local code
    code=$(cast code "$1" --rpc-url "$2")
    [ "$code" != 0x ] || fail "No contract code at $1 on chain $3."
}

check_rpc BASE_SEPOLIA_RPC_URL "$BASE_SEPOLIA_RPC_URL" "$origin_id"
check_rpc LASNA_RPC_URL "$LASNA_RPC_URL" "$lasna_id"
check_rpc destination "$destination_rpc" "$destination_id"
check_code "$system" "$LASNA_RPC_URL" "$lasna_id"
check_code "$proxy" "$destination_rpc" "$destination_id"

manifest=deployments/lasna-omni.json
mkdir -p deployments
lock=deployments/.lasna-omni.lock
mkdir "$lock" 2>/dev/null || fail "Cannot acquire $lock. Check whether another deployment is running."
next_manifest=$lock/manifest.json
trap 'rm -f "$next_manifest"; rmdir "$lock"' EXIT

configuration=$(jq -n \
    --arg deployer "$deployer" --argjson origin "$origin_id" --argjson lasna "$lasna_id" \
    --argjson destination "$destination_id" --arg system "$system" --arg proxy "$proxy" \
    --arg maxAge "$MAX_AGE_SECONDS" --arg emitter "$cron_emitter" --arg topic "$cron_topic" --arg word "$clock_word" \
    --arg reactiveTopup "$reactive_topup" --arg marketTopup "$market_topup" \
    '{deployer: $deployer, originChainId: $origin, reactiveChainId: $lasna, destinationChainId: $destination,
      systemContract: $system, callbackProxy: $proxy, maxAgeSeconds: $maxAge,
      cronEmitter: $emitter, cronTopic: $topic, cronTimestampWord: $word,
      reactiveTopupWei: $reactiveTopup, marketTopupWei: $marketTopup}')
if [ -f "$manifest" ]; then
    jq -e --argjson config "$configuration" '.configuration == $config' "$manifest" >/dev/null ||
        fail "Deployment configuration differs from $manifest."
else
    jq -n --argjson config "$configuration" '{network: "lasna-omni", configuration: $config}' > "$next_manifest"
    mv "$next_manifest" "$manifest"
fi

record() {
    local step=$1 hash=$2 contract=$3
    jq --arg step "$step" --arg hash "$hash" --arg contract "$contract" \
        '.[$step] = ({transactionHash: $hash} + if $contract == "" then {} else {address: $contract} end)' \
        "$manifest" > "$next_manifest"
    mv "$next_manifest" "$manifest"
    echo "$step $hash" >&2
}

confirm() {
    local step=$1 rpc=$2 hash contract receipt block
    hash=$(jq -er --arg step "$step" '.[$step].transactionHash' "$manifest")
    contract=$(jq -r --arg step "$step" '.[$step].address // ""' "$manifest")
    receipt=$(cast receipt --rpc-url "$rpc" --json "$hash")
    jq -e --arg contract "$contract" \
        '.status == "0x1" and ($contract == "" or (.contractAddress | ascii_downcase) == ($contract | ascii_downcase))' \
        <<< "$receipt" >/dev/null || fail "$step failed or its receipt does not match. See $hash."
    block=$(cast to-dec "$(jq -er '.blockNumber' <<< "$receipt")")
    jq --arg step "$step" --arg block "$block" '.[$step].blockNumber = $block' \
        "$manifest" > "$next_manifest"
    mv "$next_manifest" "$manifest"
}

forge_create() {
    if [ -n "${SOLC_PATH:-}" ]; then
        forge create --use "$SOLC_PATH" "$@"
    else
        forge create "$@"
    fi
}

create_contract() {
    local step=$1 rpc=$2 target=$3 output hash contract
    shift 3
    if ! jq -e --arg step "$step" 'has($step)' "$manifest" >/dev/null; then
        output=$(forge_create --broadcast --json --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY" "$target" "$@")
        hash=$(jq -er '.transactionHash | select(test("^0x[0-9a-fA-F]{64}$"))' <<< "$output")
        contract=$(jq -er '.deployedTo | select(test("^0x[0-9a-fA-F]{40}$"))' <<< "$output")
        record "$step" "$hash" "$contract"
    fi
    confirm "$step" "$rpc"
}

send_transaction() {
    local step=$1 rpc=$2 hash
    shift 2
    if ! jq -e --arg step "$step" 'has($step)' "$manifest" >/dev/null; then
        hash=$(cast send --async --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY" "$@")
        [[ "$hash" =~ ^0x[0-9a-fA-F]{64}$ ]] || fail "Missing transaction hash for $step."
        record "$step" "$hash" ""
    fi
    confirm "$step" "$rpc"
}

create_contract feed "$BASE_SEPOLIA_RPC_URL" src/MockPriceFeed.sol:MockPriceFeed
feed=$(jq -er '.feed.address' "$manifest")

create_contract reactive "$LASNA_RPC_URL" src/StaleStopReactive.sol:StaleStopReactive \
    --legacy --gas-price 100gwei --gas-limit 900000 \
    --constructor-args "$feed" "$destination_id" "$MAX_AGE_SECONDS" "$cron_emitter" "$cron_topic" "$clock_word"
reactive=$(jq -er '.reactive.address' "$manifest")

create_contract market "$destination_rpc" src/StaleStopMarket.sol:StaleStopMarket \
    --constructor-args "$proxy" "$reactive" "$MAX_AGE_SECONDS"
market=$(jq -er '.market.address' "$manifest")

send_transaction setMarket "$LASNA_RPC_URL" --legacy --gas-price 100gwei --gas-limit 900000 \
    "$reactive" 'setMarket(address)' "$market"
send_transaction reactiveDeposit "$LASNA_RPC_URL" --legacy --gas-price 100gwei --gas-limit 900000 \
    --value "$reactive_topup" "$system" 'depositTo(address)' "$reactive"
send_transaction marketDeposit "$destination_rpc" --value "$market_topup" \
    "$proxy" 'depositTo(address)' "$market"
send_transaction subscribePrice "$LASNA_RPC_URL" --legacy --gas-price 100gwei --gas-limit 900000 \
    "$reactive" 'subscribe(bool)' false
send_transaction subscribeCron "$LASNA_RPC_URL" --legacy --gas-price 100gwei --gas-limit 900000 \
    "$reactive" 'subscribe(bool)' true

echo "$manifest"
