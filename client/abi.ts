import { parseAbi, parseAbiItem } from 'viem';

export const priceUpdated = parseAbiItem('event PriceUpdated(uint256 price, uint256 updatedAt)');
export const feedStopped = parseAbiItem('event FeedStopped(uint256 indexed lastUpdatedAt, uint256 stoppedAt)');
export const marketPaused = parseAbiItem('event MarketPaused(uint256 indexed lastUpdatedAt, uint256 pausedAt)');
export const pauseRequested = parseAbiItem(
  'event PauseRequested(uint256 indexed lastUpdatedAt, uint256 cronAt, bytes32 cronTxHash)',
);
export const feedAbi = parseAbi([
  'function publisher() view returns (address)',
  'function running() view returns (bool)',
  'function price() view returns (uint256)',
  'function lastUpdatedAt() view returns (uint256)',
  'function publish(uint256 newPrice)',
  'function stop()',
  'function resume(uint256 newPrice)',
]);

export const marketAbi = parseAbi([
  'function maxAge() view returns (uint256)',
  'function paused() view returns (bool)',
  'function borrowsBlocked() view returns (bool)',
  'function lastUpdatedAt() view returns (uint256)',
  'function _CALLBACK_SENDER() view returns (address)',
]);

export const reactiveAbi = parseAbi([
  'function configuration() view returns (address feed, address market, uint256 maxAge, uint256 destinationChainId, address cronEmitter, uint256 cronTopic, uint256 cronTimestampWord)',
]);
