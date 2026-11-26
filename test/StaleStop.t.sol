// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {MockPriceFeed} from "../src/MockPriceFeed.sol";
import {StaleStopMarket, MarketFunds} from "../src/StaleStopMarket.sol";
import {StaleStopReactive} from "../src/StaleStopReactive.sol";
import {MockBilling, MockSystem, MockCallbackProxy} from "./TransportMocks.sol";

contract StaleStopTest is Test {
    uint256 private constant BASE = 84532;
    uint256 private constant LASNA = 5318007;
    uint256 private constant UNICHAIN = 1301;
    address private constant SERVICE = 0x0000000000000000000000000000000000fffFfF;
    address private constant CRON = 0x8888888888888888888888888888888888888888;
    address private constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;
    address private constant DEPLOYER = address(0xA11CE);
    address private constant BORROWER = address(0xB0B);
    uint256 private constant START = 1_700_000_000;
    uint256 private constant N = 10;
    uint256 private constant PRICE = 100e8;
    uint256 private constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    uint256 private constant PRICE_TOPIC = uint256(keccak256("PriceUpdated(uint256,uint256)"));
    bytes32 private constant TICK_TOPIC = keccak256("LocalCronFixture(uint256,uint256)");
    bytes32 private constant CALLBACK_TOPIC = keccak256("Callback(uint256,address,uint64,bytes)");
    bytes32 private constant REQUEST_TOPIC = keccak256("PauseRequested(uint256,uint256,bytes32)");

    MockPriceFeed private feed;
    StaleStopMarket private market;
    StaleStopReactive private watcher;
    StaleStopReactive private reactor;
    StaleStopReactive private clockReactor;
    MockSystem private system;
    MockCallbackProxy private proxy;

    function setUp() public {
        vm.warp(START);
        vm.deal(BORROWER, 10 ether);
        vm.etch(PROXY, address(new MockCallbackProxy()).code);
        proxy = MockCallbackProxy(payable(PROXY));
        feed = new MockPriceFeed();
        vm.prank(DEPLOYER);
        market = new StaleStopMarket(PROXY, N);
        reactor = _newWatcher(1);
        clockReactor = _newWatcher(type(uint256).max);
        vm.etch(SERVICE, address(new MockSystem()).code);
        system = MockSystem(payable(SERVICE));
        watcher = _newWatcher(1);
        watcher.subscribe(false);
        watcher.subscribe(true);
        vm.deal(address(this), 10 ether);
        market.fundLiquidity{value: 5 ether}();
        vm.prank(BORROWER);
        market.addCollateral{value: 2 ether}();
    }

    function testExactSubscriptionsOnlyOnLasnaInstance() public {
        assertEq(system.subscriptionCount(address(reactor)), 0);
        assertEq(system.subscriptionCount(address(watcher)), 2);
        _assertSubscription(0, BASE, address(feed), PRICE_TOPIC);
        _assertSubscription(1, LASNA, CRON, uint256(TICK_TOPIC));
        assertEq(watcher.lastUpdatedAt(), 0);
        IReactive.LogRecord memory log = _priceLog(START);
        vm.expectRevert(bytes("VM only"));
        watcher.react(log);
    }

    function testSubscriptionRegistrationIsAuthorizedAndIdempotent() public {
        watcher.subscribe(false);
        watcher.subscribe(true);
        assertEq(system.subscriptionCount(address(watcher)), 2);
        vm.prank(BORROWER);
        vm.expectRevert(StaleStopReactive.DeployerOnly.selector);
        watcher.subscribe(false);
        vm.expectRevert(bytes("Reactive Network only"));
        reactor.subscribe(true);
    }

    function testFeedPublishesStopsAndResumesWithBlockTimestamps() public {
        vm.expectEmit(false, false, false, true, address(feed));
        emit MockPriceFeed.PriceUpdated(PRICE, START);
        feed.publish(PRICE);
        vm.expectRevert(MockPriceFeed.InvalidUpdate.selector);
        feed.publish(PRICE);
        vm.warp(START + 1);
        vm.expectEmit(true, false, false, true, address(feed));
        emit MockPriceFeed.FeedStopped(START, START + 1);
        feed.stop();
        assertFalse(feed.running());
        vm.expectRevert(MockPriceFeed.FeedNotRunning.selector);
        feed.publish(PRICE);
        vm.expectEmit(false, false, false, true, address(feed));
        emit MockPriceFeed.PriceUpdated(PRICE + 1, START + 1);
        feed.resume(PRICE + 1);
        assertTrue(feed.running());
        assertEq(feed.lastUpdatedAt(), START + 1);
        assertEq(feed.price(), PRICE + 1);
    }

    function testFeedRejectsUnauthorizedPublisherAndInvalidPrice() public {
        vm.prank(BORROWER);
        vm.expectRevert(MockPriceFeed.PublisherOnly.selector);
        feed.publish(PRICE);
        vm.prank(BORROWER);
        vm.expectRevert(MockPriceFeed.PublisherOnly.selector);
        feed.stop();
        vm.prank(BORROWER);
        vm.expectRevert(MockPriceFeed.PublisherOnly.selector);
        feed.resume(PRICE);
        vm.expectRevert(MockPriceFeed.InvalidUpdate.selector);
        feed.publish(0);
    }

    function testFullLoopFromPriceToSilencePauseAndRecovery() public {
        _open();
        vm.prank(BORROWER);
        market.borrow(3 wei);
        assertEq(market.debt(BORROWER), 3 wei);
        feed.stop();

        vm.warp(START + N);
        Vm.Log[] memory logs = _react(_cronLog(START + N));
        assertEq(logs.length, 2);
        assertEq(logs[0].topics[0], REQUEST_TOPIC);
        assertEq(uint256(logs[0].topics[1]), START);
        (uint256 observedAt, bytes32 cronTxHash) = abi.decode(logs[0].data, (uint256, bytes32));
        assertEq(observedAt, START + N);
        assertEq(cronTxHash, bytes32(uint256(42)));
        bytes memory pausePayload = _callback(logs);
        assertEq(pausePayload, abi.encodeCall(StaleStopMarket.pause, (address(0), START)));
        vm.expectEmit(true, false, false, true, address(market));
        emit StaleStopMarket.MarketPaused(START, START + N);
        _deliver(pausePayload);
        assertTrue(market.paused());
        uint256 balance = BORROWER.balance;
        vm.prank(BORROWER);
        vm.expectRevert(StaleStopMarket.NewBorrowsBlocked.selector);
        market.borrow(1 wei);
        assertEq(BORROWER.balance, balance);
        vm.startPrank(BORROWER);
        market.repay{value: 2 wei}();
        market.addCollateral{value: 7 wei}();
        vm.stopPrank();
        assertEq(market.debt(BORROWER), 1 wei);
        assertEq(market.collateral(BORROWER), 2 ether + 7 wei);

        vm.warp(START + N + 1);
        vm.recordLogs();
        feed.resume(PRICE);
        IReactive.LogRecord memory update = _feedLog(vm.getRecordedLogs()[0]);
        bytes memory resumePayload = _callback(_react(update));
        assertEq(resumePayload, abi.encodeCall(StaleStopMarket.unpause, (address(0), START + N + 1)));
        _deliver(resumePayload);
        assertFalse(market.borrowsBlocked());
        vm.prank(BORROWER);
        market.borrow(1 wei);
        assertEq(market.debt(BORROWER), 2 wei);
    }

    function testExactlyNSecondsAndClockUsesCronData() public {
        _open();
        vm.warp(START + N - 1);
        assertFalse(market.borrowsBlocked());
        vm.warp(START + N + 5);
        assertEq(_react(_cronLog(START + N - 1)).length, 0);
        assertEq(_react(_cronLog(START + N)).length, 2);
    }

    function testNoCronStillBlocksAtDeadlineWithoutSettingPauseFlag() public {
        _open();
        vm.warp(START + N);
        assertEq(reactor.lastCronAt(), 0);
        assertFalse(market.paused());
        assertTrue(market.borrowsBlocked());
        vm.prank(BORROWER);
        vm.expectRevert(StaleStopMarket.NewBorrowsBlocked.selector);
        market.borrow(1 wei);
    }

    function testStartsFailClosedWithoutAnUpdate() public {
        assertTrue(market.borrowsBlocked());
        assertEq(_react(_cronLog(START)).length, 0);
        vm.prank(BORROWER);
        vm.expectRevert(StaleStopMarket.NewBorrowsBlocked.selector);
        market.borrow(1 wei);
    }

    function testIgnoresMalformedForeignDuplicateAndFuturePriceLogs() public {
        _open();
        IReactive.LogRecord memory log = _priceLog(START + 1);
        assertEq(_react(log).length, 0);
        assertEq(_react(_priceLog(START)).length, 0);
        vm.warp(START + 1);
        log.chain_id = UNICHAIN;
        assertEq(_react(log).length, 0);
        log.chain_id = BASE;
        log._contract = BORROWER;
        assertEq(_react(log).length, 0);
        log._contract = address(feed);
        log.topic_0 += 1;
        assertEq(_react(log).length, 0);
        log.topic_0 = PRICE_TOPIC;
        log.data = hex"0102";
        assertEq(_react(log).length, 0);
        assertEq(reactor.lastUpdatedAt(), START);
        assertEq(_react(_priceLog(START + 1)).length, 1);
        assertEq(_react(_priceLog(START)).length, 0);
    }

    function testIgnoresInvalidCronAndRetriesOnlyOnLaterTicks() public {
        _open();
        vm.warp(START + N + 1);
        IReactive.LogRecord memory tick = _cronLog(START + N + 2);
        assertEq(_react(tick).length, 0);
        tick = _cronLog(START + N);
        tick._contract = SERVICE;
        assertEq(_react(tick).length, 0);
        tick._contract = CRON;
        tick.data = abi.encode(1);
        assertEq(_react(tick).length, 0);
        tick = _cronLog(START + N);
        assertEq(_react(tick).length, 2);
        assertEq(_react(tick).length, 0);
        assertEq(_react(_cronLog(START + N - 1)).length, 0);
        assertEq(_react(_cronLog(START + N + 1)).length, 2);
    }

    function testExplicitReactVmClockModeWithEmptyCronData() public {
        clockReactor.react(_priceLog(START));
        vm.warp(START + N);
        IReactive.LogRecord memory tick = _cronLog(0);
        tick.data = "";
        vm.recordLogs();
        clockReactor.react(tick);
        assertEq(vm.getRecordedLogs().length, 2);
        assertEq(clockReactor.lastCronAt(), START + N);
    }

    function testCallbackRejectsWrongSenderAndWrongRvmId() public {
        vm.prank(BORROWER);
        vm.expectRevert(bytes("Authorized sender only"));
        market.pause(DEPLOYER, START);
        vm.prank(BORROWER);
        vm.expectRevert(bytes("Authorized sender only"));
        market.unpause(DEPLOYER, START);
        vm.prank(PROXY);
        vm.expectRevert(bytes("Authorized RVM ID only"));
        market.pause(BORROWER, START);
        vm.prank(PROXY);
        vm.expectRevert(bytes("Authorized RVM ID only"));
        market.unpause(BORROWER, START);
    }

    function testDestinationRejectsFutureEarlyAndReplayCallbacks() public {
        _deliver(abi.encodeCall(StaleStopMarket.unpause, (address(0), START + 1)));
        assertEq(market.lastUpdatedAt(), 0);
        _open();
        _deliver(abi.encodeCall(StaleStopMarket.pause, (address(0), START + 1)));
        _deliver(abi.encodeCall(StaleStopMarket.pause, (address(0), START)));
        assertFalse(market.borrowsBlocked());
        vm.warp(START + N);
        bytes memory pausePayload = abi.encodeCall(StaleStopMarket.pause, (address(0), START));
        _deliver(pausePayload);
        vm.recordLogs();
        _deliver(pausePayload);
        assertEq(vm.getRecordedLogs().length, 0);
        _deliver(abi.encodeCall(StaleStopMarket.unpause, (address(0), START)));
        assertTrue(market.paused());
        vm.warp(START + N + 1);
        _deliver(abi.encodeCall(StaleStopMarket.unpause, (address(0), START + 1)));
        assertTrue(market.paused(), "recovery exactly N seconds old");
        _deliver(abi.encodeCall(StaleStopMarket.unpause, (address(0), START + N + 1)));
        _deliver(pausePayload);
        assertFalse(market.borrowsBlocked());
    }

    function testDestinationRecordsNewerStaleWatermarkBeforeLateRecovery() public {
        _open();
        vm.warp(START + N + 2);
        _deliver(abi.encodeCall(StaleStopMarket.pause, (address(0), START + 2)));
        assertEq(market.lastUpdatedAt(), START + 2);
        _deliver(abi.encodeCall(StaleStopMarket.unpause, (address(0), START + 1)));
        assertTrue(market.paused());
    }

    function testNewHeartbeatRefreshesAnAlreadyOpenMarket() public {
        _open();
        vm.warp(START + N - 1);
        _deliver(_callback(_react(_priceLog(START + N - 1))));
        vm.warp(START + N);
        assertFalse(market.borrowsBlocked());
        assertEq(market.lastUpdatedAt(), START + N - 1);
    }

    function testDebtStopsReactionAndCallbackUntilOfficialCoverDebtPays() public {
        _open();
        vm.warp(START + N);
        system.setDebt(address(watcher), 2 wei);
        vm.deal(address(watcher), 1 wei);
        vm.expectRevert(bytes("Insufficient funds"));
        watcher.coverDebt();
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(watcher)));
        system.dispatch(address(watcher), reactor, _cronLog(START + N));
        vm.deal(address(watcher), 2 wei);
        watcher.coverDebt();
        assertEq(system.debt(address(watcher)), 0);
        assertEq(SERVICE.balance, 2 wei);

        bytes memory pausePayload = _callback(_react(_cronLog(START + N)));
        proxy.setDebt(address(market), 2 wei);
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(market)));
        _deliver(pausePayload);
        assertTrue(market.borrowsBlocked());
        assertFalse(market.paused());
        vm.expectRevert(bytes("Insufficient funds"));
        market.coverDebt();
        vm.deal(address(market), 2 wei);
        market.coverDebt();
        assertEq(proxy.debt(address(market)), 0);
        vm.warp(START + N + 1);
        _deliver(_callback(_react(_cronLog(START + N + 1))));
        assertTrue(market.paused());
    }

    function testLendingFundsAreOutsideCallbackBilling() public {
        MarketFunds funds = market.funds();
        uint256 fundsBefore = address(funds).balance;
        vm.expectRevert(bytes("Insufficient funds"));
        proxy.charge(market, 1 wei);
        vm.prank(BORROWER);
        vm.expectRevert(MarketFunds.MarketOnly.selector);
        funds.lend(BORROWER, 1 wei);
        assertEq(address(funds).balance, fundsBefore);
        assertEq(address(market).balance, 0);
    }

    function testBorrowRepayAccountingAndLimits() public {
        _open();
        vm.startPrank(BORROWER);
        vm.expectRevert(StaleStopMarket.BorrowLimit.selector);
        market.borrow(1 ether + 1 wei);
        uint256 balance = BORROWER.balance;
        market.borrow(1 ether);
        assertEq(BORROWER.balance, balance + 1 ether);
        assertEq(market.availableLiquidity(), 4 ether);
        vm.expectRevert(StaleStopMarket.InvalidAmount.selector);
        market.repay{value: 1 ether + 1 wei}();
        market.repay{value: 1 ether}();
        assertEq(market.debt(BORROWER), 0);
        assertEq(market.availableLiquidity(), 5 ether);
        vm.stopPrank();
    }

    function _open() private {
        vm.recordLogs();
        feed.publish(PRICE);
        IReactive.LogRecord memory update = _feedLog(vm.getRecordedLogs()[0]);
        _deliver(_callback(_react(update)));
        assertFalse(market.borrowsBlocked());
    }

    function _newWatcher(uint256 clockWord) private returns (StaleStopReactive) {
        return new StaleStopReactive(address(feed), address(market), UNICHAIN, N, CRON, uint256(TICK_TOPIC), clockWord);
    }

    function _assertSubscription(uint256 index, uint256 chain, address emitter, uint256 topic) private view {
        (uint256 c, address e, uint256 t0, uint256 t1, uint256 t2, uint256 t3) =
            system.subscriptions(address(watcher), index);
        assertEq(c, chain);
        assertEq(e, emitter);
        assertEq(t0, topic);
        assertEq(t1, IGNORE);
        assertEq(t2, IGNORE);
        assertEq(t3, IGNORE);
    }

    function _priceLog(uint256 at) private view returns (IReactive.LogRecord memory log) {
        log.chain_id = BASE;
        log._contract = address(feed);
        log.topic_0 = PRICE_TOPIC;
        log.data = abi.encode(PRICE, at);
    }

    function _feedLog(Vm.Log memory entry) private pure returns (IReactive.LogRecord memory log) {
        log.chain_id = BASE;
        log._contract = entry.emitter;
        log.topic_0 = uint256(entry.topics[0]);
        log.data = entry.data;
    }

    function _cronLog(uint256 at) private pure returns (IReactive.LogRecord memory log) {
        log.chain_id = LASNA;
        log._contract = CRON;
        log.topic_0 = uint256(TICK_TOPIC);
        log.data = abi.encode(99999, at);
        log.block_number = 99999;
        log.tx_hash = 42;
    }

    function _react(IReactive.LogRecord memory log) private returns (Vm.Log[] memory) {
        vm.recordLogs();
        system.dispatch(address(watcher), reactor, log);
        return vm.getRecordedLogs();
    }

    function _callback(Vm.Log[] memory logs) private view returns (bytes memory payload) {
        assertGt(logs.length, 0);
        Vm.Log memory entry = logs[logs.length - 1];
        assertEq(entry.emitter, address(reactor));
        assertEq(entry.topics[0], CALLBACK_TOPIC);
        assertEq(uint256(entry.topics[1]), UNICHAIN);
        assertEq(address(uint160(uint256(entry.topics[2]))), address(market));
        assertEq(uint256(entry.topics[3]), 100_000);
        return abi.decode(entry.data, (bytes));
    }

    function _deliver(bytes memory payload) private {
        proxy.deliver(address(market), 100_000, payload, DEPLOYER);
    }
}
