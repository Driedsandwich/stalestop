// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

abstract contract MockBilling {
    error OutstandingDebt(address account);

    mapping(address account => uint256) public debt;
    mapping(address account => uint256) public reserves;

    function setDebt(address account, uint256 due) external {
        debt[account] = due;
    }

    receive() external payable {
        _repay(msg.sender);
    }

    function depositTo(address account) external payable {
        uint256 payment = _repay(account);
        if (msg.value > payment) reserves[account] += msg.value - payment;
    }

    function _repay(address account) private returns (uint256 payment) {
        uint256 due = debt[account];
        payment = msg.value < due ? msg.value : due;
        if (payment != 0) debt[account] = due - payment;
    }

    function charge(IPayer account, uint256 amount) external {
        account.pay(amount);
    }

    function _requirePaid(address account) internal view {
        if (debt[account] != 0) revert OutstandingDebt(account);
    }
}

contract MockSystem is MockBilling {
    event CallbackRecorded(address indexed sender, uint256 chainId, address recipient, uint64 gasLimit, bytes payload);

    struct Subscription {
        uint256 chainId;
        address emitter;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    mapping(address => Subscription[]) public subscriptions;

    function subscribe(uint256 chainId, address emitter, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3)
        external
    {
        subscriptions[msg.sender].push(Subscription(chainId, emitter, topic0, topic1, topic2, topic3));
    }

    function unsubscribe(
        uint256 chainId,
        address emitter,
        uint256 topic0,
        uint256 topic1,
        uint256 topic2,
        uint256 topic3
    ) external {
        Subscription[] storage entries = subscriptions[msg.sender];
        for (uint256 i; i < entries.length; ++i) {
            Subscription storage entry = entries[i];
            if (
                entry.chainId == chainId && entry.emitter == emitter && entry.topic0 == topic0 && entry.topic1 == topic1
                    && entry.topic2 == topic2 && entry.topic3 == topic3
            ) {
                entries[i] = entries[entries.length - 1];
                entries.pop();
                return;
            }
        }
    }

    function subscriptionCount(address subscriber) external view returns (uint256) {
        return subscriptions[subscriber].length;
    }

    function dispatch(IReactive reactor, IReactive.LogRecord calldata log_) external {
        _requirePaid(address(reactor));
        reactor.react(log_);
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 calldata config) external {
        require(config.gasLimit >= 100_000, "callback gas limit too low");
        emit CallbackRecorded(msg.sender, config.chainId, config.recipient, config.gasLimit, config.payload);
    }
}

contract MockCallbackProxy is MockBilling {
    uint256 private constant DELIVERY_FEE = 1 wei;
    uint64 private extraOverhead;

    function setExtraOverhead(uint64 amount) external {
        extraOverhead = amount;
    }

    function deliver(address destination, uint64 gasLimit, bytes memory payload, address reactive) external {
        _requirePaid(destination);
        uint64 overhead = 40_000 + extraOverhead;
        require(gasLimit > overhead, "callback overhead exceeds gas limit");
        require(payload.length >= 36, "missing callback sender");
        // Write the first ABI word after the four-byte selector.
        assembly ("memory-safe") {
            mstore(add(payload, 36), reactive)
        }
        (bool success, bytes memory result) = destination.call{gas: gasLimit - overhead}(payload);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
        IPayer(payable(destination)).pay(DELIVERY_FEE);
    }
}
