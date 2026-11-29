// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {MockPriceFeed} from "../src/MockPriceFeed.sol";
import {StaleStopMarket} from "../src/StaleStopMarket.sol";
import {StaleStopReactive} from "../src/StaleStopReactive.sol";

// If script simulation prevents deployment, run script/deploy-create.sh
// with the same environment and register subscriptions separately.
abstract contract TestnetDeployment is Script {
    error WrongChain(uint256 expected, uint256 actual);
    error UnsupportedDestination();
    error MissingService();

    function _requireChain(uint256 expected) internal view {
        if (block.chainid != expected) revert WrongChain(expected, block.chainid);
    }

    function _destination(string memory config) internal view returns (uint256 chainId, address proxy) {
        chainId = vm.envOr("DESTINATION_CHAIN_ID", uint256(1301));
        string memory path;
        if (chainId == 1301) path = ".destinations.unichainSepolia";
        else if (chainId == 84532) path = ".destinations.baseSepolia";
        else revert UnsupportedDestination();
        if (vm.parseJsonUint(config, string.concat(path, ".chainId")) != chainId) revert UnsupportedDestination();
        proxy = vm.parseJsonAddress(config, string.concat(path, ".callbackProxy"));
    }
}

contract DeployFeed is TestnetDeployment {
    function run() external returns (MockPriceFeed feed) {
        string memory config = vm.readFile("config/chains.json");
        _requireChain(vm.parseJsonUint(config, ".destinations.baseSepolia.chainId"));
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");

        vm.startBroadcast(key);
        feed = new MockPriceFeed();
        vm.stopBroadcast();
    }
}

contract DeployMarket is TestnetDeployment {
    function run() external returns (StaleStopMarket market) {
        (uint256 chainId, address proxy) = _destination(vm.readFile("config/chains.json"));
        _requireChain(chainId);
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        uint256 maxAge = vm.envUint("MAX_AGE_SECONDS");
        uint256 topup = vm.envOr("MARKET_TOPUP_WEI", uint256(0));

        vm.startBroadcast(key);
        market = new StaleStopMarket{value: topup}(proxy, maxAge);
        vm.stopBroadcast();
    }
}

contract DeployReactive is TestnetDeployment {
    function run() external returns (StaleStopReactive watcher) {
        string memory config = vm.readFile("config/chains.json");
        _requireChain(vm.parseJsonUint(config, ".reactive.chainId"));
        if (address(0x0000000000000000000000000000000000fffFfF).code.length == 0) revert MissingService();
        (uint256 chainId,) = _destination(config);
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address feed = vm.envAddress("FEED_ADDRESS");
        address market = vm.envAddress("MARKET_ADDRESS");
        uint256 maxAge = vm.envUint("MAX_AGE_SECONDS");
        address cronEmitter = vm.envOr("CRON_EMITTER", address(0));
        uint256 cronTopic = vm.envOr("CRON_TOPIC", uint256(0));
        uint256 cronTimestampWord =
            vm.envOr("CRON_USE_REACT_VM_CLOCK", true) ? type(uint256).max : vm.envUint("CRON_TIMESTAMP_WORD");
        uint256 topup = vm.envOr("REACTIVE_TOPUP_WEI", uint256(0));

        vm.startBroadcast(key);
        watcher = new StaleStopReactive{value: topup}(
            feed, market, chainId, maxAge, cronEmitter, cronTopic, cronTimestampWord
        );
        vm.stopBroadcast();
    }
}

contract RegisterSubscriptions is TestnetDeployment {
    function run() external {
        _requireChain(vm.parseJsonUint(vm.readFile("config/chains.json"), ".reactive.chainId"));
        StaleStopReactive watcher = StaleStopReactive(payable(vm.envAddress("REACTIVE_ADDRESS")));
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");

        vm.startBroadcast(key);
        watcher.subscribe(false);
        watcher.subscribe(true);
        vm.stopBroadcast();
    }
}
