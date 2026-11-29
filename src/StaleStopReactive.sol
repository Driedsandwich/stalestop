// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {StaleStopMarket} from "./StaleStopMarket.sol";

contract StaleStopReactive is AbstractReactive {
    error InvalidConfiguration();
    error DeployerOnly();

    event PauseRequested(uint256 indexed lastUpdatedAt, uint256 cronAt, bytes32 cronTxHash);

    uint256 private constant ORIGIN_CHAIN_ID = 84532;
    uint256 private constant PRICE_TOPIC = uint256(keccak256("PriceUpdated(uint256,uint256)"));
    address private constant CRON_EMITTER = 0x0000000000000000000000000000000000fffFfF;
    uint256 private constant CRON1_TOPIC_0 = uint256(keccak256("Cron1(uint256)"));
    uint64 private constant CALLBACK_GAS = 1_000_000;
    uint256 private constant BLOCK_CLOCK = type(uint256).max;
    uint256 private constant MIN_UNIX_TIMESTAMP = 1_000_000_000;
    uint256 private constant MAX_PAUSE_ATTEMPTS = 3;

    address private immutable feed;
    uint256 private immutable destinationChainId;
    uint256 private immutable maxAge;
    uint256 private immutable cronChainId;
    address private immutable cronEmitter;
    uint256 private immutable cronTopic;
    uint256 private immutable cronTimestampWord;
    address private immutable deployer = msg.sender;

    address private market;
    uint8 private subscribed;
    uint256 public lastUpdatedAt;
    uint256 public lastCronAt;
    uint256 private lastForwardedAt;
    uint256 private lastPauseAt;
    uint256 private pauseAttempts;

    constructor(
        address feed_,
        uint256 destinationChainId_,
        uint256 maxAge_,
        address cronEmitter_,
        uint256 cronTopic_,
        uint256 cronTimestampWord_
    ) payable {
        if (
            feed_ == address(0) || (destinationChainId_ != 1301 && destinationChainId_ != 84532) || maxAge_ == 0
                || cronTopic_ == REACTIVE_IGNORE || (cronTimestampWord_ > 31 && cronTimestampWord_ != BLOCK_CLOCK)
        ) revert InvalidConfiguration();
        feed = feed_;
        destinationChainId = destinationChainId_;
        maxAge = maxAge_;
        cronChainId = block.chainid;
        cronEmitter = cronEmitter_ == address(0) ? CRON_EMITTER : cronEmitter_;
        cronTopic = cronTopic_ == 0 ? CRON1_TOPIC_0 : cronTopic_;
        cronTimestampWord = cronTopic == CRON1_TOPIC_0 ? BLOCK_CLOCK : cronTimestampWord_;
    }

    modifier onlyDeployer() {
        if (msg.sender != deployer) revert DeployerOnly();
        _;
    }

    function configuration() external view returns (address, address, uint256, uint256, address, uint256, uint256) {
        return (feed, market, maxAge, destinationChainId, cronEmitter, cronTopic, cronTimestampWord);
    }

    function setMarket(address market_) external onlyDeployer {
        if (market_ == address(0)) revert InvalidConfiguration();
        if (market_ == market) return;
        market = market_;
        lastForwardedAt = 0;
        pauseAttempts = 0;
    }

    function coverDebt() external onlyDeployer {
        _coverDebt();
    }

    function subscribe(bool cron) external onlyDeployer {
        uint8 mask = cron ? 2 : 1;
        if ((subscribed & mask) != 0) return;
        subscribed |= mask;
        SYSTEM.subscribe(
            cron ? cronChainId : ORIGIN_CHAIN_ID,
            cron ? cronEmitter : feed,
            cron ? cronTopic : PRICE_TOPIC,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE,
            REACTIVE_IGNORE
        );
    }

    function unsubscribeCron() external onlyDeployer {
        if ((subscribed & 2) == 0) return;
        subscribed &= ~uint8(2);
        SYSTEM.unsubscribe(cronChainId, cronEmitter, cronTopic, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function react(LogRecord calldata log_) external override onlySystem {
        if (log_.chainId == ORIGIN_CHAIN_ID && log_.contractAddress == feed && log_.topic0 == PRICE_TOPIC) {
            _onUpdate(log_.data);
        } else if (log_.chainId == cronChainId && log_.contractAddress == cronEmitter && log_.topic0 == cronTopic) {
            _onCron(log_);
        }
    }

    function _onUpdate(bytes calldata data) private {
        if (data.length != 64) return;
        (uint256 price, uint256 updatedAt) = abi.decode(data, (uint256, uint256));
        if (price == 0 || updatedAt <= lastUpdatedAt) return;

        lastUpdatedAt = updatedAt;
        if (market == address(0)) return;
        // The destination validates freshness with its own clock. Forward the first update
        // after a pause request promptly, and pace refreshes during normal operation.
        if (pauseAttempts != 0) {
            pauseAttempts = 0;
        } else if (lastForwardedAt != 0 && updatedAt - lastForwardedAt < maxAge / 3) {
            return;
        }
        lastForwardedAt = updatedAt;
        _requestCallback(abi.encodeCall(StaleStopMarket.unpause, (address(0), updatedAt)));
    }

    function _onCron(LogRecord calldata log) private {
        uint256 cronAt = block.timestamp;
        if (cronTimestampWord != BLOCK_CLOCK) {
            uint256 offset = cronTimestampWord * 32;
            if (log.data.length >= offset + 32) {
                uint256 candidate = uint256(bytes32(log.data[offset:offset + 32]));
                if (candidate >= MIN_UNIX_TIMESTAMP && candidate <= cronAt) cronAt = candidate;
            }
        }
        uint256 updatedAt = lastUpdatedAt;
        if (cronAt <= lastCronAt) return;
        lastCronAt = cronAt;
        if (market == address(0) || updatedAt == 0 || cronAt < updatedAt || cronAt - updatedAt < maxAge) return;

        uint256 attempts = pauseAttempts;
        if (attempts >= MAX_PAUSE_ATTEMPTS || (attempts != 0 && cronAt - lastPauseAt < maxAge)) return;
        pauseAttempts = attempts + 1;
        lastPauseAt = cronAt;
        emit PauseRequested(updatedAt, cronAt, bytes32(log.txHash));
        _requestCallback(abi.encodeCall(StaleStopMarket.pause, (address(0), updatedAt)));
    }

    function _requestCallback(bytes memory payload) private {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: destinationChainId, recipient: market, gasLimit: CALLBACK_GAS, payload: payload
            })
        );
    }
}
