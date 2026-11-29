#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# != 1 ]]; then
    echo 'Usage: bash script/deploy-create.sh feed|market|watcher' >&2
    exit 2
fi

require_chain() {
    local actual
    actual=$(cast chain-id --rpc-url "$1")
    if [[ "$actual" != "$2" ]]; then
        echo "Expected chain $2, got $actual." >&2
        exit 1
    fi
}

target=$1
destination=${DESTINATION_CHAIN_ID:-1301}
case "$target" in
    feed)
        rpc=${BASE_SEPOLIA_RPC_URL:?Set BASE_SEPOLIA_RPC_URL}
        require_chain "$rpc" 84532
        contract=src/MockPriceFeed.sol:MockPriceFeed
        args=()
        ;;
    market)
        case "$destination" in
            84532)
                rpc=${BASE_SEPOLIA_RPC_URL:?Set BASE_SEPOLIA_RPC_URL}
                config_key=baseSepolia
                ;;
            1301)
                rpc=${UNICHAIN_SEPOLIA_RPC_URL:?Set UNICHAIN_SEPOLIA_RPC_URL}
                config_key=unichainSepolia
                ;;
            *) echo 'DESTINATION_CHAIN_ID must be 1301 or 84532.' >&2; exit 2 ;;
        esac
        require_chain "$rpc" "$destination"
        proxy=$(node -p "require('./config/chains.json').destinations.$config_key.callbackProxy")
        contract=src/StaleStopMarket.sol:StaleStopMarket
        args=(--value "${MARKET_TOPUP_WEI:-0}" --constructor-args "$proxy" "${MAX_AGE_SECONDS:?Set MAX_AGE_SECONDS}")
        ;;
    watcher)
        rpc=${LASNA_RPC_URL:?Set LASNA_RPC_URL}
        require_chain "$rpc" 5318007
        service=0x0000000000000000000000000000000000fffFfF
        service_code=$(cast code "$service" --rpc-url "$rpc")
        if [[ "$service_code" == 0x ]]; then
            echo 'Reactive service has no code on this RPC.' >&2
            exit 1
        fi
        case "${CRON_USE_REACT_VM_CLOCK:-true}" in
            true) clock=0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff ;;
            false) clock=${CRON_TIMESTAMP_WORD:?Set CRON_TIMESTAMP_WORD} ;;
            *) echo 'CRON_USE_REACT_VM_CLOCK must be true or false.' >&2; exit 2 ;;
        esac
        contract=src/StaleStopReactive.sol:StaleStopReactive
        args=(--value "${REACTIVE_TOPUP_WEI:-0}" --constructor-args
            "${FEED_ADDRESS:?Set FEED_ADDRESS}" "${MARKET_ADDRESS:?Set MARKET_ADDRESS}"
            "$destination" "${MAX_AGE_SECONDS:?Set MAX_AGE_SECONDS}"
            "${CRON_EMITTER:-0x0000000000000000000000000000000000000000}" "${CRON_TOPIC:-0}" "$clock")
        ;;
    *) echo 'Usage: bash script/deploy-create.sh feed|market|watcher' >&2; exit 2 ;;
esac

exec forge create "$contract" --broadcast --rpc-url "$rpc" \
    --private-key "${DEPLOYER_PRIVATE_KEY:?Set DEPLOYER_PRIVATE_KEY}" "${args[@]}"
