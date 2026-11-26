// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AbstractReactive} from "reactive-lib/abstract-base/AbstractReactive.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {StaleStopMarket} from "./StaleStopMarket.sol";

contract StaleStopReactive is AbstractReactive {
    error InvalidConfiguration();
    error DeployerOnly();

    event PauseRequested(uint256 indexed lastUpdatedAt, uint256 cronAt, bytes32 cronTxHash);

    uint256 private constant ORIGIN_CHAIN_ID = 84532;
    uint256 private constant CRON_CHAIN_ID = 5318007;
    uint256 private constant PRICE_TOPIC = uint256(keccak256("PriceUpdated(uint256,uint256)"));
    uint64 private constant CALLBACK_GAS = 100_000;
    // Use only if the deployment confirms the ReactVM clock for a Cron event without a timestamp.
    uint256 private constant REACT_VM_CLOCK = type(uint256).max;

    address private immutable feed;
    address private immutable market;
    uint256 private immutable destinationChainId;
    uint256 private immutable maxAge;
    address private immutable cronEmitter;
    uint256 private immutable cronTopic;
    uint256 private immutable cronTimestampWord;
    address private immutable deployer = msg.sender;
    uint8 private subscribed;

    uint256 public lastUpdatedAt;
    uint256 public lastCronAt;

    constructor(
        address feed_,
        address market_,
        uint256 destinationChainId_,
        uint256 maxAge_,
        address cronEmitter_,
        uint256 cronTopic_,
        uint256 cronTimestampWord_
    ) payable {
        if (
            feed_ == address(0) || market_ == address(0)
                || (destinationChainId_ != 1301 && destinationChainId_ != 84532) || maxAge_ == 0
                || cronEmitter_ == address(0) || cronTopic_ == 0 || cronTopic_ == REACTIVE_IGNORE
                || (cronTimestampWord_ > 31 && cronTimestampWord_ != REACT_VM_CLOCK)
        ) revert InvalidConfiguration();
        feed = feed_;
        market = market_;
        destinationChainId = destinationChainId_;
        maxAge = maxAge_;
        cronEmitter = cronEmitter_;
        cronTopic = cronTopic_;
        cronTimestampWord = cronTimestampWord_;
    }

    function configuration() external view returns (address, address, uint256, uint256, address, uint256, uint256) {
        return (feed, market, maxAge, destinationChainId, cronEmitter, cronTopic, cronTimestampWord);
    }

    function subscribe(bool cron) external rnOnly {
        if (msg.sender != deployer) revert DeployerOnly();
        uint8 mask = cron ? 2 : 1;
        if ((subscribed & mask) != 0) return;
        subscribed |= mask;
        service.subscribe(
            cron ? CRON_CHAIN_ID : ORIGIN_CHAIN_ID,
            cron ? cronEmitter : feed,
            cron ? cronTopic : PRICE_TOPIC,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    function react(IReactive.LogRecord calldata log) external override vmOnly {
        if (log.chain_id == ORIGIN_CHAIN_ID && log._contract == feed && log.topic_0 == PRICE_TOPIC) {
            _onUpdate(log.data);
        } else if (log.chain_id == CRON_CHAIN_ID && log._contract == cronEmitter && log.topic_0 == cronTopic) {
            _onCron(log);
        }
    }

    function _onUpdate(bytes calldata data) private {
        if (data.length != 64) return;
        (uint256 price, uint256 updatedAt) = abi.decode(data, (uint256, uint256));
        if (price == 0 || updatedAt <= lastUpdatedAt || updatedAt > block.timestamp) return;

        lastUpdatedAt = updatedAt;
        emit Callback(
            destinationChainId, market, CALLBACK_GAS, abi.encodeCall(StaleStopMarket.unpause, (address(0), updatedAt))
        );
    }

    function _onCron(IReactive.LogRecord calldata log) private {
        uint256 cronAt = block.timestamp;
        if (cronTimestampWord != REACT_VM_CLOCK) {
            uint256 offset = cronTimestampWord * 32;
            if (log.data.length < offset + 32) return;
            cronAt = uint256(bytes32(log.data[offset:offset + 32]));
        }
        uint256 updatedAt = lastUpdatedAt;
        if (cronAt <= lastCronAt || cronAt > block.timestamp) return;
        lastCronAt = cronAt;
        if (updatedAt == 0 || cronAt < updatedAt || cronAt - updatedAt < maxAge) return;

        // Each later stale tick retries delivery. The destination ignores duplicate pauses.
        emit PauseRequested(updatedAt, cronAt, bytes32(log.tx_hash));
        emit Callback(
            destinationChainId, market, CALLBACK_GAS, abi.encodeCall(StaleStopMarket.pause, (address(0), updatedAt))
        );
    }
}
