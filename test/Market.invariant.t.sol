// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test} from "forge-std/Test.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {StaleStopMarket} from "../src/StaleStopMarket.sol";
import {MockCallbackProxy} from "./TransportMocks.sol";

contract MarketHandler is Test {
    StaleStopMarket private immutable market;
    address private immutable proxy;
    address private immutable reactive;
    bool public leakedWhilePaused;

    constructor(StaleStopMarket market_, address proxy_, address reactive_) {
        market = market_;
        proxy = proxy_;
        reactive = reactive_;
    }

    receive() external payable {}

    function addCollateral(uint96 amount) external {
        market.addCollateral{value: bound(amount, 1 wei, 0.1 ether)}();
    }

    function advance(uint256 secondsPassed) external {
        vm.warp(block.timestamp + bound(secondsPassed, 1, 30));
    }

    function pause() external {
        uint256 lastUpdatedAt = market.lastUpdatedAt();
        vm.prank(proxy);
        market.pause(reactive, lastUpdatedAt);
    }

    function refresh() external {
        vm.prank(proxy);
        market.unpause(reactive, block.timestamp);
    }

    function repay(uint256 amount) external {
        uint256 due = market.debt(address(this));
        if (due != 0) market.repay{value: bound(amount, 1, due)}();
    }

    function tryBorrow(uint256 amount) external {
        bool wasPaused = market.borrowsBlocked();
        uint256 beforeBalance = address(this).balance;
        uint256 beforeDebt = market.debt(address(this));
        uint256 beforeLiquidity = market.availableLiquidity();
        uint256 beforeVault = address(market.funds()).balance;
        (bool success,) =
            address(market).call(abi.encodeCall(StaleStopMarket.borrow, (bound(amount, 1 wei, 0.1 ether))));
        if (
            wasPaused
                && (success
                    || beforeBalance != address(this).balance
                    || beforeDebt != market.debt(address(this))
                    || beforeLiquidity != market.availableLiquidity()
                    || beforeVault != address(market.funds()).balance)
        ) {
            leakedWhilePaused = true;
        }
    }
}

contract MarketInvariantTest is Test {
    StaleStopMarket private market;
    MarketHandler private handler;

    function setUp() public {
        vm.warp(1000);
        address proxy = address(new MockCallbackProxy());
        address reactive = makeAddr("reactive");
        market = new StaleStopMarket(IPayable(payable(proxy)), reactive, 10);
        handler = new MarketHandler(market, proxy, reactive);
        vm.deal(address(this), 10 ether);
        vm.deal(address(handler), 10 ether);
        market.fundLiquidity{value: 10 ether}();
        handler.addCollateral(0.1 ether);
        handler.refresh();
        bytes4[] memory selectors = new bytes4[](6);
        selectors[0] = MarketHandler.tryBorrow.selector;
        selectors[1] = MarketHandler.repay.selector;
        selectors[2] = MarketHandler.addCollateral.selector;
        selectors[3] = MarketHandler.advance.selector;
        selectors[4] = MarketHandler.pause.selector;
        selectors[5] = MarketHandler.refresh.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector(address(handler), selectors));
    }

    function invariant_NoWeiLeavesMarketForNewBorrowWhenBlocked() public {
        assertFalse(handler.leakedWhilePaused());
        if (market.borrowsBlocked()) {
            uint256 beforeBalance = address(handler).balance;
            uint256 beforeDebt = market.debt(address(handler));
            uint256 beforeVault = address(market.funds()).balance;
            vm.prank(address(handler));
            vm.expectRevert(StaleStopMarket.NewBorrowsBlocked.selector);
            market.borrow(1 wei);
            assertEq(address(handler).balance, beforeBalance);
            assertEq(market.debt(address(handler)), beforeDebt);
            assertEq(address(market.funds()).balance, beforeVault);
        }
    }
}
