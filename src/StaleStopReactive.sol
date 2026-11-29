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
    uint256 private constant PRICE_TOPIC = uint256(keccak256("PriceUpdated(uint256,uint256)"));
    uint256 private constant CRON1_TOPIC = uint256(keccak256("Cron1(uint256)"));
    uint64 private constant CALLBACK_GAS = 1_000_000;
    uint256 private constant REACT_VM_CLOCK = type(uint256).max;
    uint256 private constant MIN_UNIX_TIMESTAMP = 1_000_000_000;
    uint256 private constant MAX_PAUSE_ATTEMPTS = 3;

    address private immutable feed;
    address private immutable market;
    uint256 private immutable destinationChainId;
    uint256 private immutable maxAge;
    uint256 private immutable cronChainId;
    address private immutable cronEmitter;
    uint256 private immutable cronTopic;
    uint256 private immutable cronTimestampWord;
    address private immutable deployer = msg.sender;
    uint8 private subscribed;

    uint256 public lastUpdatedAt;
    uint256 public lastCronAt;
    uint256 private lastForwardedAt;
    uint256 private lastPauseAt;
    uint256 private pauseAttempts;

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
                || cronTopic_ == REACTIVE_IGNORE || (cronTimestampWord_ > 31 && cronTimestampWord_ != REACT_VM_CLOCK)
        ) revert InvalidConfiguration();
        feed = feed_;
        market = market_;
        destinationChainId = destinationChainId_;
        maxAge = maxAge_;
        cronChainId = block.chainid;
        cronEmitter = cronEmitter_ == address(0) ? address(service) : cronEmitter_;
        cronTopic = cronTopic_ == 0 ? CRON1_TOPIC : cronTopic_;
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
            cron ? cronChainId : ORIGIN_CHAIN_ID,
            cron ? cronEmitter : feed,
            cron ? cronTopic : PRICE_TOPIC,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    function unsubscribeCron() external rnOnly {
        if (msg.sender != deployer) revert DeployerOnly();
        if ((subscribed & 2) == 0) return;
        subscribed &= ~uint8(2);
        service.unsubscribe(cronChainId, cronEmitter, cronTopic, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function react(IReactive.LogRecord calldata log) external override vmOnly {
        if (log.chain_id == ORIGIN_CHAIN_ID && log._contract == feed && log.topic_0 == PRICE_TOPIC) {
            _onUpdate(log.data);
        } else if (log.chain_id == cronChainId && log._contract == cronEmitter && log.topic_0 == cronTopic) {
            _onCron(log);
        }
    }

    function _onUpdate(bytes calldata data) private {
        if (data.length != 64) return;
        (uint256 price, uint256 updatedAt) = abi.decode(data, (uint256, uint256));
        if (price == 0 || updatedAt <= lastUpdatedAt) return;

        lastUpdatedAt = updatedAt;
        // The destination validates freshness with its own clock. Forward the first update
        // after a pause request promptly, and pace refreshes during normal operation.
        if (pauseAttempts != 0) {
            pauseAttempts = 0;
        } else if (lastForwardedAt != 0 && updatedAt - lastForwardedAt < maxAge / 3) {
            return;
        }
        lastForwardedAt = updatedAt;
        emit Callback(
            destinationChainId, market, CALLBACK_GAS, abi.encodeCall(StaleStopMarket.unpause, (address(0), updatedAt))
        );
    }

    function _onCron(IReactive.LogRecord calldata log) private {
        uint256 cronAt = block.timestamp;
        if (cronTimestampWord != REACT_VM_CLOCK) {
            uint256 offset = cronTimestampWord * 32;
            if (log.data.length >= offset + 32) {
                uint256 candidate = uint256(bytes32(log.data[offset:offset + 32]));
                if (candidate >= MIN_UNIX_TIMESTAMP && candidate <= cronAt) cronAt = candidate;
            }
        }
        uint256 updatedAt = lastUpdatedAt;
        if (cronAt <= lastCronAt) return;
        lastCronAt = cronAt;
        if (updatedAt == 0 || cronAt < updatedAt || cronAt - updatedAt < maxAge) return;

        uint256 attempts = pauseAttempts;
        if (attempts >= MAX_PAUSE_ATTEMPTS || (attempts != 0 && cronAt - lastPauseAt < maxAge)) return;
        pauseAttempts = attempts + 1;
        lastPauseAt = cronAt;
        emit PauseRequested(updatedAt, cronAt, bytes32(log.tx_hash));
        emit Callback(
            destinationChainId, market, CALLBACK_GAS, abi.encodeCall(StaleStopMarket.pause, (address(0), updatedAt))
        );
    }
}
