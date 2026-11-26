// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

contract MockPriceFeed {
    event PriceUpdated(uint256 price, uint256 updatedAt);
    event FeedStopped(uint256 indexed lastUpdatedAt, uint256 stoppedAt);

    error PublisherOnly();
    error FeedNotRunning();
    error FeedAlreadyRunning();
    error InvalidUpdate();

    address public immutable publisher = msg.sender;
    bool public running = true;
    uint256 public price;
    uint256 public lastUpdatedAt;

    modifier publisherOnly() {
        if (msg.sender != publisher) revert PublisherOnly();
        _;
    }

    function publish(uint256 newPrice) external publisherOnly {
        if (!running) revert FeedNotRunning();
        _publish(newPrice);
    }

    function stop() external publisherOnly {
        if (!running || lastUpdatedAt == 0) revert FeedNotRunning();
        running = false;
        emit FeedStopped(lastUpdatedAt, block.timestamp);
    }

    function resume(uint256 newPrice) external publisherOnly {
        if (running) revert FeedAlreadyRunning();
        running = true;
        _publish(newPrice);
    }

    function _publish(uint256 newPrice) private {
        uint256 updatedAt = block.timestamp;
        if (newPrice == 0 || updatedAt <= lastUpdatedAt) revert InvalidUpdate();
        price = newPrice;
        lastUpdatedAt = updatedAt;
        emit PriceUpdated(newPrice, updatedAt);
    }
}
