// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {IPayer} from "reactive-lib/interfaces/IPayer.sol";

abstract contract MockBilling {
    error OutstandingDebt(address account);

    mapping(address account => uint256) public debt;

    function setDebt(address account, uint256 due) external {
        debt[account] = due;
    }

    receive() external payable {
        debt[msg.sender] -= msg.value;
    }

    function charge(IPayer account, uint256 amount) external {
        account.pay(amount);
    }

    function _requirePaid(address account) internal view {
        if (debt[account] != 0) revert OutstandingDebt(account);
    }
}

contract MockSystem is MockBilling {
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

    function subscriptionCount(address subscriber) external view returns (uint256) {
        return subscriptions[subscriber].length;
    }

    function dispatch(address subscriber, IReactive reactor, IReactive.LogRecord calldata log) external {
        _requirePaid(subscriber);
        reactor.react(log);
    }
}

contract MockCallbackProxy is MockBilling {
    function deliver(address destination, uint64 gasLimit, bytes memory payload, address deployer) external {
        _requirePaid(destination);
        require(payload.length >= 36, "missing RVM ID");
        // Write the first ABI word after the four-byte selector.
        assembly ("memory-safe") {
            mstore(add(payload, 36), deployer)
        }
        (bool success, bytes memory result) = destination.call{gas: gasLimit}(payload);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
    }
}
