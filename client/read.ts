import type { Address, PublicClient } from 'viem';
import { baseSepolia } from 'viem/chains';
import { feedAbi, marketAbi, marketPaused } from './abi.js';
import { address, chainClient, destination, env, uint, UserError } from './config.js';

export async function readMarketAt(rpc: PublicClient, market: Address, blockNumber: bigint) {
  const request = { address: market, abi: marketAbi, blockNumber } as const;
  const [paused, borrowsBlocked, lastUpdatedAt, maxAge] = await Promise.all([
    rpc.readContract({ ...request, functionName: 'paused' }),
    rpc.readContract({ ...request, functionName: 'borrowsBlocked' }),
    rpc.readContract({ ...request, functionName: 'lastUpdatedAt' }),
    rpc.readContract({ ...request, functionName: 'maxAge' }),
  ]);
  return { paused, borrowsBlocked, lastUpdatedAt, maxAge };
}

function age(timestamp: bigint, lastUpdatedAt: bigint) {
  return lastUpdatedAt === 0n || lastUpdatedAt > timestamp ? null : timestamp - lastUpdatedAt;
}

export async function feedHealth(maxAge?: bigint) {
  const source = address(env('FEED_ADDRESS'), 'FEED_ADDRESS');
  const rpc = await chainClient('BASE_SEPOLIA_RPC_URL', baseSepolia.id);
  if (maxAge === undefined) maxAge = (await marketState()).state.maxAge;
  const block = await rpc.getBlock();
  const request = { address: source, abi: feedAbi, blockNumber: block.number } as const;
  const [lastUpdatedAt, running, price] = await Promise.all([
    rpc.readContract({ ...request, functionName: 'lastUpdatedAt' }),
    rpc.readContract({ ...request, functionName: 'running' }),
    rpc.readContract({ ...request, functionName: 'price' }),
  ]);
  const ageSeconds = age(block.timestamp, lastUpdatedAt);
  return {
    chainId: baseSepolia.id,
    address: source,
    blockNumber: block.number,
    blockTimestamp: block.timestamp,
    lastUpdatedAt,
    ageSeconds,
    maxAgeSeconds: maxAge,
    price,
    publisherRunning: running,
    freshness: lastUpdatedAt === 0n ? 'awaiting_first_update'
      : ageSeconds === null ? 'future_timestamp' : ageSeconds >= maxAge ? 'stale' : 'fresh',
  };
}

export async function marketState() {
  const { chain, rpcEnv } = destination();
  const market = address(env('MARKET_ADDRESS'), 'MARKET_ADDRESS');
  const rpc = await chainClient(rpcEnv, chain.id);
  const block = await rpc.getBlock();
  const state = await readMarketAt(rpc, market, block.number);
  const ageSeconds = age(block.timestamp, state.lastUpdatedAt);
  return {
    rpc,
    state: {
      chainId: chain.id,
      address: market,
      blockNumber: block.number,
      blockTimestamp: block.timestamp,
      ...state,
      ageSeconds,
      borrowGateReason: state.lastUpdatedAt === 0n ? 'awaiting_first_update'
        : state.paused ? 'paused_by_callback'
        : ageSeconds === null ? 'future_timestamp'
        : state.borrowsBlocked ? 'local_deadline_elapsed' : 'borrowing_enabled',
    },
  };
}

export async function lastPauses(count: number, snapshot?: Awaited<ReturnType<typeof marketState>>) {
  if (!Number.isInteger(count) || count < 1 || count > 50) throw new UserError('count must be between 1 and 50.');
  const first = uint(env('MARKET_DEPLOYMENT_BLOCK'), 'MARKET_DEPLOYMENT_BLOCK');
  const { rpc, state } = snapshot ?? await marketState();
  if (first > state.blockNumber) throw new UserError('MARKET_DEPLOYMENT_BLOCK is ahead of the destination head.');
  const pauses = [];
  const pageSize = 2_000n;
  for (let toBlock = state.blockNumber; toBlock >= first && pauses.length < count;) {
    const fromBlock = toBlock - first + 1n > pageSize ? toBlock - pageSize + 1n : first;
    const logs = await rpc.getLogs({ address: state.address, event: marketPaused, fromBlock, toBlock, strict: true });
    logs.sort((a, b) => a.blockNumber === b.blockNumber
      ? b.logIndex - a.logIndex : a.blockNumber > b.blockNumber ? -1 : 1);
    for (const log of logs) {
      if (log.removed) continue;
      pauses.push({ ...log.args, blockNumber: log.blockNumber, transactionHash: log.transactionHash });
      if (pauses.length === count) break;
    }
    toBlock = fromBlock - 1n;
  }
  return { chainId: state.chainId, address: state.address, blockNumber: state.blockNumber, pauses };
}

export async function status() {
  const snapshot = await marketState();
  const [feed, last] = await Promise.all([feedHealth(snapshot.state.maxAge), lastPauses(1, snapshot)]);
  return { feed, market: snapshot.state, lastPause: last.pauses[0] ?? null };
}

export async function destinationEvidence() {
  const snapshot = await marketState();
  const recent = await lastPauses(1, snapshot);
  return { market: snapshot.state, lastPause: recent.pauses[0] ?? null };
}
