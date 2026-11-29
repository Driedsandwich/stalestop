// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";

contract MarketFunds {
    error MarketOnly();
    error TransferFailed();

    address private immutable market = msg.sender;

    receive() external payable {}

    function lend(address borrower, uint256 amount) external {
        if (msg.sender != market) revert MarketOnly();
        if (borrower == address(0)) revert TransferFailed();
        (bool sent,) = payable(borrower).call{value: amount}("");
        if (!sent) revert TransferFailed();
    }
}

contract StaleStopMarket is AbstractCallback {
    event MarketPaused(uint256 indexed lastUpdatedAt, uint256 pausedAt);
    event MarketUnpaused(uint256 indexed lastUpdatedAt, uint256 unpausedAt);
    event HeartbeatAccepted(uint256 indexed lastUpdatedAt);
    event Borrowed(address indexed borrower, uint256 amount);
    event Repaid(address indexed borrower, uint256 amount);
    event CollateralAdded(address indexed borrower, uint256 amount);

    error InvalidConfiguration();
    error DeployerOnly();
    error NewBorrowsBlocked();
    error InvalidAmount();
    error BorrowLimit();

    address private immutable deployer = msg.sender;
    uint256 public immutable maxAge;
    MarketFunds public immutable funds;
    bool public paused = true;
    uint256 public lastUpdatedAt;
    uint256 public availableLiquidity;
    mapping(address borrower => uint256) public collateral;
    mapping(address borrower => uint256) public debt;

    constructor(IPayable proxy_, address reactive_, uint256 maxAge_) payable AbstractCallback(proxy_, reactive_) {
        if (address(proxy_).code.length == 0 || reactive_ == address(0) || maxAge_ == 0) revert InvalidConfiguration();
        maxAge = maxAge_;
        funds = new MarketFunds();
    }

    function coverDebt() external {
        if (msg.sender != deployer) revert DeployerOnly();
        _coverDebt();
    }

    function borrowsBlocked() public view returns (bool) {
        return
            paused || lastUpdatedAt == 0 || lastUpdatedAt > block.timestamp || block.timestamp - lastUpdatedAt >= maxAge;
    }

    function pause(address reactive_, uint256 updatedAt) external onlyServiceProvider onlyCallbackSender(reactive_) {
        uint256 nowAt = block.timestamp;
        if (updatedAt == 0 || updatedAt < lastUpdatedAt || updatedAt > nowAt || nowAt - updatedAt < maxAge) return;
        if (paused && updatedAt == lastUpdatedAt) return;

        lastUpdatedAt = updatedAt;
        paused = true;
        emit MarketPaused(updatedAt, nowAt);
    }

    function unpause(address reactive_, uint256 updatedAt) external onlyServiceProvider onlyCallbackSender(reactive_) {
        uint256 nowAt = block.timestamp;
        if (updatedAt <= lastUpdatedAt || updatedAt > nowAt || nowAt - updatedAt >= maxAge) return;

        lastUpdatedAt = updatedAt;
        emit HeartbeatAccepted(updatedAt);
        if (paused) {
            paused = false;
            emit MarketUnpaused(updatedAt, nowAt);
        }
    }

    // Explicit liquidity and collateral accounting keeps both separate from native callback funding.
    function fundLiquidity() external payable {
        if (msg.value == 0) revert InvalidAmount();
        availableLiquidity += msg.value;
        _depositFunds();
    }

    function addCollateral() external payable {
        if (msg.value == 0) revert InvalidAmount();
        collateral[msg.sender] += msg.value;
        emit CollateralAdded(msg.sender, msg.value);
        _depositFunds();
    }

    function borrow(uint256 amount) external {
        if (borrowsBlocked()) revert NewBorrowsBlocked();
        if (amount == 0) revert InvalidAmount();
        uint256 newDebt = debt[msg.sender] + amount;
        if (amount > availableLiquidity || newDebt > collateral[msg.sender] / 2) revert BorrowLimit();

        debt[msg.sender] = newDebt;
        availableLiquidity -= amount;
        emit Borrowed(msg.sender, amount);
        funds.lend(msg.sender, amount);
    }

    function repay() external payable {
        uint256 outstanding = debt[msg.sender];
        if (msg.value == 0 || msg.value > outstanding) revert InvalidAmount();
        debt[msg.sender] = outstanding - msg.value;
        availableLiquidity += msg.value;
        emit Repaid(msg.sender, msg.value);
        _depositFunds();
    }

    function _depositFunds() private {
        // AbstractPayer can only spend the market's own balance on callback debt.
        (bool sent,) = payable(address(funds)).call{value: msg.value}("");
        if (!sent) revert TransferFailed();
    }
}
