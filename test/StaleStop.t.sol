// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {MockPriceFeed} from "../src/MockPriceFeed.sol";
import {StaleStopMarket, MarketFunds} from "../src/StaleStopMarket.sol";
import {StaleStopReactive} from "../src/StaleStopReactive.sol";
import {MockBilling, MockSystem, MockCallbackProxy} from "./TransportMocks.sol";

contract StaleStopTest is Test {
    uint256 private constant BASE = 84532;
    uint256 private constant LASNA = 5318007;
    uint256 private constant UNICHAIN = 1301;
    address private constant CRON_EMITTER = 0x0000000000000000000000000000000000fffFfF;
    address private constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address private constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;
    address private constant BORROWER = address(0xB0B);
    uint256 private constant START = 1_700_000_000;
    uint256 private constant N = 10;
    uint256 private constant PRICE = 100e8;
    uint256 private constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    uint256 private constant PRICE_TOPIC = uint256(keccak256("PriceUpdated(uint256,uint256)"));
    bytes32 private constant CRON1_TOPIC = 0xf02d6ea5c22a71cffe930a4523fcb4f129be6c804db50e4202fb4e0b07ccb514;
    uint64 private constant CALLBACK_GAS = 1_000_000;
    uint256 private constant CUSTOM_CRON_TOPIC = uint256(keccak256("CustomCron(uint256)"));
    bytes32 private constant REQUEST_TOPIC = keccak256("PauseRequested(uint256,uint256,bytes32)");

    MockPriceFeed private feed;
    StaleStopMarket private market;
    StaleStopReactive private watcher;
    MockSystem private system;
    MockCallbackProxy private proxy;

    function setUp() public {
        vm.chainId(LASNA);
        vm.warp(START);
        vm.deal(BORROWER, 10 ether);
        vm.etch(PROXY, address(new MockCallbackProxy()).code);
        proxy = MockCallbackProxy(payable(PROXY));
        feed = new MockPriceFeed();
        vm.etch(SYSTEM, address(new MockSystem()).code);
        system = MockSystem(payable(SYSTEM));
        watcher = _newWatcher(0, type(uint256).max);
        market = new StaleStopMarket{value: 1 ether}(IPayable(payable(PROXY)), address(watcher), N);
        watcher.setMarket(address(market));
        watcher.subscribe(false);
        watcher.subscribe(true);
        vm.deal(address(this), 10 ether);
        market.fundLiquidity{value: 5 ether}();
        vm.prank(BORROWER);
        market.addCollateral{value: 2 ether}();
    }

    function testExactSubscriptionsAndSystemOnlyReaction() public {
        assertEq(system.subscriptionCount(address(watcher)), 2);
        _assertSubscription(0, BASE, address(feed), PRICE_TOPIC);
        _assertSubscription(1, LASNA, CRON_EMITTER, uint256(CRON1_TOPIC));
        assertEq(watcher.lastUpdatedAt(), 0);
        IReactive.LogRecord memory log = _priceLog(START);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM));
        watcher.react(log);
    }

    function testSubscriptionRegistrationIsAuthorizedAndIdempotent() public {
        watcher.subscribe(false);
        watcher.subscribe(true);
        assertEq(system.subscriptionCount(address(watcher)), 2);
        vm.prank(BORROWER);
        vm.expectRevert(StaleStopReactive.DeployerOnly.selector);
        watcher.subscribe(false);
    }

    function testReactionsTrackStateBeforeDeployerSetsMarket() public {
        watcher = _newWatcher(0, type(uint256).max);
        assertEq(address(market._SERVICE_PROVIDER()), PROXY);
        vm.expectRevert(StaleStopReactive.DeployerOnly.selector);
        vm.prank(BORROWER);
        watcher.setMarket(address(market));
        vm.expectRevert(StaleStopReactive.InvalidConfiguration.selector);
        watcher.setMarket(address(0));

        assertEq(_react(_priceLog(START)).length, 0);
        vm.warp(START + N);
        assertEq(_react(_cronLog()).length, 0);
        assertEq(watcher.lastUpdatedAt(), START);
        assertEq(watcher.lastCronAt(), START + N);

        market = new StaleStopMarket{value: 10 wei}(IPayable(payable(PROXY)), address(watcher), N);
        watcher.setMarket(address(market));
        vm.warp(START + N + 1);
        _deliver(_callback(_react(_priceLog(START + N + 1))));
        assertFalse(market.borrowsBlocked());
    }

    function testDeployerCanRemoveAndRestoreCronWithoutStoppingPriceSubscription() public {
        vm.prank(BORROWER);
        vm.expectRevert(StaleStopReactive.DeployerOnly.selector);
        watcher.unsubscribeCron();
        watcher.unsubscribeCron();
        watcher.unsubscribeCron();
        assertEq(system.subscriptionCount(address(watcher)), 1);
        _assertSubscription(0, BASE, address(feed), PRICE_TOPIC);
        watcher.subscribe(true);
        _assertSubscription(1, LASNA, CRON_EMITTER, uint256(CRON1_TOPIC));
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
        Vm.Log[] memory logs = _react(_cronLog());
        assertEq(logs.length, 2);
        assertEq(logs[0].emitter, address(watcher));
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

    function testCustomClockUsesPlausibleTimestampWord() public {
        _open();
        StaleStopReactive customWatcher = _customWatcherWithHeartbeat();
        vm.warp(START + N - 1);
        assertFalse(market.borrowsBlocked());
        vm.warp(START + N + 5);
        IReactive.LogRecord memory tick = _customCronLog();
        tick.data = abi.encode(START + N - 1);
        vm.recordLogs();
        system.dispatch(customWatcher, tick);
        assertEq(vm.getRecordedLogs().length, 0);
        tick.data = abi.encode(START + N);
        vm.recordLogs();
        system.dispatch(customWatcher, tick);
        assertEq(vm.getRecordedLogs().length, 2);
        assertEq(customWatcher.lastCronAt(), START + N);
    }

    function testNoCronStillBlocksAtDeadlineWithoutSettingPauseFlag() public {
        _open();
        vm.warp(START + N);
        assertEq(watcher.lastCronAt(), 0);
        assertFalse(market.paused());
        assertTrue(market.borrowsBlocked());
        vm.prank(BORROWER);
        vm.expectRevert(StaleStopMarket.NewBorrowsBlocked.selector);
        market.borrow(1 wei);
    }

    function testStartsFailClosedWithoutAnUpdate() public {
        assertTrue(market.borrowsBlocked());
        assertEq(_react(_cronLog()).length, 0);
        vm.prank(BORROWER);
        vm.expectRevert(StaleStopMarket.NewBorrowsBlocked.selector);
        market.borrow(1 wei);
    }

    function testIgnoresMalformedForeignAndDuplicatePriceLogs() public {
        _open();
        IReactive.LogRecord memory log = _priceLog(START + 1);
        assertEq(_react(_priceLog(START)).length, 0);
        vm.warp(START + 3);
        log.chainId = UNICHAIN;
        assertEq(_react(log).length, 0);
        log.chainId = BASE;
        log.contractAddress = BORROWER;
        assertEq(_react(log).length, 0);
        log.contractAddress = address(feed);
        log.topic0 += 1;
        assertEq(_react(log).length, 0);
        log.topic0 = PRICE_TOPIC;
        log.data = hex"0102";
        assertEq(_react(log).length, 0);
        assertEq(watcher.lastUpdatedAt(), START);
        assertEq(_react(_priceLog(START + 3)).length, 1);
        assertEq(_react(_priceLog(START)).length, 0);
    }

    function testRejectsWrongCronEmitterChainAndTopic() public {
        _open();
        vm.warp(START + N);
        IReactive.LogRecord memory tick = _cronLog();
        tick.contractAddress = SYSTEM;
        assertEq(_react(tick).length, 0);
        tick.contractAddress = CRON_EMITTER;
        tick.chainId = BASE;
        assertEq(_react(tick).length, 0);
        tick.chainId = LASNA;
        tick.topic0 += 1;
        assertEq(_react(tick).length, 0);
        assertEq(watcher.lastCronAt(), 0);
        assertEq(_react(_cronLog()).length, 2);
    }

    function testCron1WithOneDataWordUsesLasnaClock() public {
        _open();
        vm.warp(START + N);
        IReactive.LogRecord memory tick = _cronLog();
        tick.data = abi.encode(tick.blockNumber);
        assertEq(_react(tick).length, 2);
        assertEq(watcher.lastCronAt(), START + N);
    }

    function testCronUsesDeploymentChainId() public {
        vm.chainId(BASE);
        watcher = _newWatcher(0, type(uint256).max);
        watcher.subscribe(true);
        _assertSubscription(0, BASE, CRON_EMITTER, uint256(CRON1_TOPIC));
    }

    function testCustomClockFallsBackForEmptyData() public {
        StaleStopReactive customWatcher = _customWatcherWithHeartbeat();
        vm.warp(START + N);
        vm.recordLogs();
        system.dispatch(customWatcher, _customCronLog());
        assertEq(vm.getRecordedLogs().length, 2);
        assertEq(customWatcher.lastCronAt(), START + N);
    }

    function testCustomClockFallsBackForBlockNumber() public {
        StaleStopReactive customWatcher = _customWatcherWithHeartbeat();
        vm.warp(START + N);
        IReactive.LogRecord memory tick = _customCronLog();
        tick.data = abi.encode(tick.blockNumber);
        vm.recordLogs();
        system.dispatch(customWatcher, tick);
        assertEq(vm.getRecordedLogs().length, 2);
        assertEq(customWatcher.lastCronAt(), START + N);
    }

    function testPauseRetriesAreSpacedAndCappedUntilFreshHeartbeat() public {
        _open();
        vm.warp(START + N - 1);
        assertEq(_react(_cronLog()).length, 0);
        vm.warp(START + N);
        assertEq(_react(_cronLog()).length, 2);
        assertEq(_react(_cronLog()).length, 0);
        vm.warp(START + 2 * N - 1);
        assertEq(_react(_cronLog()).length, 0);
        vm.warp(START + 2 * N);
        assertEq(_react(_cronLog()).length, 2);
        vm.warp(START + 3 * N);
        assertEq(_react(_cronLog()).length, 2);
        vm.warp(START + 100 * N);
        assertEq(_react(_cronLog()).length, 0);
        assertEq(_react(_priceLog(START + 100 * N)).length, 1);
        vm.warp(START + 101 * N);
        assertEq(_react(_cronLog()).length, 2);
    }

    function testHeartbeatAheadOfLasnaCanOpenMarketWhenDestinationClockCatchesUp() public {
        vm.warp(START - 1);
        bytes memory payload = _callback(_react(_priceLog(START)));
        assertEq(watcher.lastUpdatedAt(), START);
        _deliver(payload);
        assertTrue(market.borrowsBlocked());
        vm.warp(START);
        _deliver(payload);
        assertFalse(market.borrowsBlocked());
    }

    function testHeartbeatsArePacedButStillUpdateWatcherWatermark() public {
        _open();
        vm.warp(START + 1);
        assertEq(_react(_priceLog(START + 1)).length, 0);
        vm.warp(START + 2);
        assertEq(_react(_priceLog(START + 2)).length, 0);
        assertEq(watcher.lastUpdatedAt(), START + 2);
        assertEq(market.lastUpdatedAt(), START);
        vm.warp(START + 3);
        _deliver(_callback(_react(_priceLog(START + 3))));
        assertEq(market.lastUpdatedAt(), START + 3);
    }

    function testFirstNewerHeartbeatAfterPauseRequestBypassesPacing() public {
        _open();
        vm.warp(START + N);
        assertEq(_react(_cronLog()).length, 2);
        assertEq(_react(_priceLog(START + 1)).length, 1);
        assertEq(_react(_priceLog(START + 2)).length, 0);
    }

    function testCallbackHeadroomAndPostDeliveryBilling() public {
        bytes memory payload = _callback(_react(_priceLog(START)));
        uint256 marketBalance = address(market).balance;
        uint256 proxyBalance = PROXY.balance;
        assertEq(marketBalance, 1 ether);
        proxy.setExtraOverhead(CALLBACK_GAS - 40_000 - 1_000);
        vm.expectRevert();
        _deliver(payload);
        assertTrue(market.borrowsBlocked());
        assertEq(address(market).balance, marketBalance);
        assertEq(PROXY.balance, proxyBalance);

        proxy.setExtraOverhead(0);
        _deliver(payload);
        assertFalse(market.borrowsBlocked());
        assertEq(address(market).balance, marketBalance - 1 wei);
        assertEq(PROXY.balance, proxyBalance + 1 wei);
    }

    function testCallbackRejectsWrongProxyAndWrongReactiveSender() public {
        address otherReactive = address(_newWatcher(0, type(uint256).max));
        vm.prank(BORROWER);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, BORROWER, PROXY));
        market.pause(address(watcher), START);
        vm.prank(BORROWER);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, BORROWER, PROXY));
        market.unpause(address(watcher), START);
        vm.prank(PROXY);
        vm.expectRevert(
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, otherReactive, address(watcher))
        );
        market.pause(otherReactive, START);
        vm.prank(PROXY);
        vm.expectRevert(
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, otherReactive, address(watcher))
        );
        market.unpause(otherReactive, START);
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
        uint256 systemBalance = SYSTEM.balance;
        vm.warp(START + N);
        system.setDebt(address(watcher), 2 wei);
        vm.deal(address(watcher), 1 wei);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.InsufficientFunds.selector, 2 wei, 1 wei));
        watcher.coverDebt();
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(watcher)));
        system.dispatch(watcher, _cronLog());
        vm.deal(address(watcher), 2 wei);
        watcher.coverDebt();
        assertEq(system.debt(address(watcher)), 0);
        assertEq(SYSTEM.balance, systemBalance + 2 wei);

        bytes memory pausePayload = _callback(_react(_cronLog()));
        proxy.setDebt(address(market), 2 wei);
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(market)));
        _deliver(pausePayload);
        assertTrue(market.borrowsBlocked());
        assertFalse(market.paused());
        vm.deal(address(market), 1 wei);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.InsufficientFunds.selector, 2 wei, 1 wei));
        market.coverDebt();
        vm.deal(address(market), 2 wei);
        market.coverDebt();
        assertEq(proxy.debt(address(market)), 0);
        vm.deal(address(market), 1 wei);
        vm.warp(START + 2 * N);
        _deliver(_callback(_react(_cronLog())));
        assertTrue(market.paused());
    }

    function testVendorDepositsPayDebtAndCreditReserves() public {
        system.setDebt(address(watcher), 4 wei);
        proxy.setDebt(address(market), 3 wei);
        (bool sent,) = address(watcher).call{value: 2 wei}("");
        assertTrue(sent);
        assertEq(address(watcher).balance, 2 wei);
        assertEq(system.debt(address(watcher)), 4 wei);

        vm.expectRevert(StaleStopReactive.DeployerOnly.selector);
        vm.prank(BORROWER);
        watcher.coverDebt();
        vm.expectRevert(StaleStopMarket.DeployerOnly.selector);
        vm.prank(BORROWER);
        market.coverDebt();

        system.depositTo{value: 2 wei}(address(watcher));
        assertEq(system.debt(address(watcher)), 2 wei);
        assertEq(system.reserves(address(watcher)), 0);
        system.depositTo{value: 5 wei}(address(watcher));
        proxy.depositTo{value: 7 wei}(address(market));
        assertEq(system.debt(address(watcher)), 0);
        assertEq(proxy.debt(address(market)), 0);
        assertEq(system.reserves(address(watcher)), 3 wei);
        assertEq(proxy.reserves(address(market)), 4 wei);
        _open();
    }

    function testLendingFundsAreOutsideCallbackBilling() public {
        MarketFunds funds = market.funds();
        uint256 fundsBefore = address(funds).balance;
        vm.deal(address(market), 0);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.InsufficientFunds.selector, 1 wei, 0));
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

    function _newWatcher(uint256 cronTopic, uint256 clockWord) private returns (StaleStopReactive) {
        return new StaleStopReactive(address(feed), UNICHAIN, N, address(0), cronTopic, clockWord);
    }

    function _customWatcherWithHeartbeat() private returns (StaleStopReactive customWatcher) {
        customWatcher = _newWatcher(CUSTOM_CRON_TOPIC, 0);
        customWatcher.setMarket(address(market));
        system.dispatch(customWatcher, _priceLog(START));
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
        log.chainId = BASE;
        log.contractAddress = address(feed);
        log.topic0 = PRICE_TOPIC;
        log.opCode = 1;
        log.data = abi.encode(PRICE, at);
    }

    function _feedLog(Vm.Log memory entry) private pure returns (IReactive.LogRecord memory log) {
        log.chainId = BASE;
        log.contractAddress = entry.emitter;
        log.topic0 = uint256(entry.topics[0]);
        log.opCode = entry.topics.length;
        log.data = entry.data;
    }

    function _cronLog() private pure returns (IReactive.LogRecord memory log) {
        log.chainId = LASNA;
        log.contractAddress = CRON_EMITTER;
        log.topic0 = uint256(CRON1_TOPIC);
        log.opCode = 1;
        log.blockNumber = 99999;
        log.txHash = 42;
    }

    function _customCronLog() private pure returns (IReactive.LogRecord memory log) {
        log = _cronLog();
        log.topic0 = CUSTOM_CRON_TOPIC;
    }

    function _react(IReactive.LogRecord memory log) private returns (Vm.Log[] memory) {
        vm.recordLogs();
        system.dispatch(watcher, log);
        return vm.getRecordedLogs();
    }

    function _callback(Vm.Log[] memory logs) private view returns (bytes memory payload) {
        assertGt(logs.length, 0);
        Vm.Log memory entry = logs[logs.length - 1];
        assertEq(entry.emitter, SYSTEM);
        assertEq(entry.topics[0], MockSystem.CallbackRecorded.selector);
        assertEq(address(uint160(uint256(entry.topics[1]))), address(watcher));
        (uint256 chainId, address recipient, uint64 gasLimit, bytes memory data) =
            abi.decode(entry.data, (uint256, address, uint64, bytes));
        assertEq(chainId, UNICHAIN);
        assertEq(recipient, address(market));
        assertEq(gasLimit, CALLBACK_GAS);
        return data;
    }

    function _deliver(bytes memory payload) private {
        proxy.deliver(address(market), CALLBACK_GAS, payload, address(watcher));
    }
}
