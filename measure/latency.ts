import { strict as assert } from 'node:assert';
import { readFile } from 'node:fs/promises';
import { parseArgs } from 'node:util';
import { isAddressEqual, maxUint256, parseEventLogs, toHex, zeroHash } from 'viem';
import type { Address, Hash, PublicClient, TransactionReceipt } from 'viem';
import { baseSepolia } from 'viem/chains';
import { z } from 'zod';
import { feedStopped, marketAbi, marketPaused, pauseRequested, priceUpdated, reactiveAbi } from '../client/abi.js';
import { address, boundedInteger, chainClient, destination, env, errorMessage, json, LASNA_CHAIN_ID, UserError } from '../client/config.js';
import { readMarketAt } from '../client/read.js';

const txHash = z.custom<Hash>((value) => typeof value === 'string' && /^0x[0-9a-fA-F]{64}$/.test(value));
const blockNumber = z.string().regex(/^(0|[1-9][0-9]*)$/).transform(BigInt);
const trialsSchema = z.array(z.object({
  id: z.string().min(1),
  maxAgeSeconds: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  marketAddress: z.string(),
  watcherAddress: z.string().optional(),
  watcherDeploymentBlock: blockNumber.optional(),
  updateTxHash: txHash,
  stopTxHash: txHash,
  marketOpenBlock: blockNumber,
  marketEndBlock: blockNumber.optional(),
  pauseTxHash: txHash.optional(),
  reactionTxHash: txHash.optional(),
}).strict()).min(1);
type Trial = z.infer<typeof trialsSchema>[number];
type Observation = { timestamp: bigint; blockNumber: bigint; transactionHash?: Hash };
type Sample = {
  id: string;
  maxAgeSeconds: number;
  input?: Trial;
  update?: Observation;
  stop?: Observation;
  expiryTimestamp?: bigint;
  borrowGate?: Observation;
  cron?: Observation;
  decisionClockTimestamp?: bigint;
  reaction?: Observation;
  pause?: Observation;
  traceGap?: { stage: string; reason: string };
  failure?: { stage: string; reason: string };
};

function distribution(values: number[]) {
  const sorted = [...values].sort((a, b) => a - b);
  if (sorted.length === 0) return { samples: 0, median: null, p95: null };
  const middle = Math.floor(sorted.length / 2);
  const median = sorted.length % 2 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2;
  return { samples: sorted.length, median, p95: sorted[Math.ceil(sorted.length * 0.95) - 1] };
}

function report(mode: 'dry-run-fixtures' | 'testnet-read-only', samples: Sample[]) {
  const thresholds = [...new Set(samples.map((sample) => sample.maxAgeSeconds))].sort((a, b) => a - b);
  const byMaxAge = thresholds.map((maxAgeSeconds) => {
    const group = samples.filter((sample) => sample.maxAgeSeconds === maxAgeSeconds);
    const failures = group.filter((sample) => sample.failure);
    const destinationOnly = group.filter((sample) => sample.traceGap && !sample.failure).length;
    const latency = (end: (s: Sample) => bigint | undefined, start: (s: Sample) => bigint | undefined) => (
      distribution(group.flatMap((sample) => {
        const from = start(sample);
        const to = end(sample);
        return from === undefined || to === undefined ? [] : [Number(to - from)];
      }))
    );
    return {
      maxAgeSeconds,
      attempts: group.length,
      successes: group.length - failures.length - destinationOnly,
      destinationOnly,
      failures: failures.length,
      latencySeconds: {
        stopToExpiry: latency((s) => s.expiryTimestamp, (s) => s.stop?.timestamp),
        expiryToCron: latency((s) => s.cron?.timestamp, (s) => s.expiryTimestamp),
        cronToReaction: latency((s) => s.reaction?.timestamp, (s) => s.cron?.timestamp),
        reactionToPause: latency((s) => s.pause?.timestamp, (s) => s.reaction?.timestamp),
        cronToPause: latency((s) => s.pause?.timestamp, (s) => s.cron?.timestamp),
        stopToPause: latency((s) => s.pause?.timestamp, (s) => s.stop?.timestamp),
        stopToBorrowBlock: latency((s) => s.borrowGate?.timestamp, (s) => s.stop?.timestamp),
      },
    };
  });
  return { mode, byMaxAge, samples };
}

function dryRun(maxAges: number[]) {
  const observation = (timestamp: bigint): Observation => ({ timestamp, blockNumber: timestamp });
  const samples = maxAges.flatMap((maxAgeSeconds) => [1, 3, 5, 7].map((offset): Sample => {
    const start = 1_700_000_000n;
    const expiry = start + BigInt(maxAgeSeconds);
    const sample: Sample = {
      id: `fixture-n${maxAgeSeconds}-${offset}`,
      maxAgeSeconds,
      update: observation(start),
      stop: observation(start + 1n),
      expiryTimestamp: expiry,
      borrowGate: observation(expiry),
    };
    if (offset === 5) return { ...sample, failure: { stage: 'pause', reason: 'FixtureMissingCallback' } };
    const cron = expiry + BigInt(offset);
    if (offset === 7) return {
      ...sample, pause: observation(cron + 2n), traceGap: { stage: 'reaction', reason: 'FixtureMissingReaction' },
    };
    return { ...sample, cron: observation(cron), reaction: observation(cron + 1n), pause: observation(cron + 2n) };
  }));
  const result = report('dry-run-fixtures', samples);
  assert.deepEqual(distribution([]), { samples: 0, median: null, p95: null });
  for (const group of result.byMaxAge) {
    assert.equal(group.failures, 1);
    assert.equal(group.destinationOnly, 1);
    assert.equal(group.successes, 2);
    assert.deepEqual(group.latencySeconds.expiryToCron, { samples: 2, median: 2, p95: 3 });
    assert.deepEqual(group.latencySeconds.stopToBorrowBlock,
      { samples: 4, median: group.maxAgeSeconds - 1, p95: group.maxAgeSeconds - 1 });
  }
  return result;
}

async function successfulReceipt(rpc: PublicClient, hash: Hash) {
  const receipt = await rpc.getTransactionReceipt({ hash });
  if (receipt.status !== 'success') throw new UserError('TransactionReverted');
  return receipt;
}

async function observe(rpc: PublicClient, receipt: TransactionReceipt): Promise<Observation> {
  const block = await rpc.getBlock({ blockNumber: receipt.blockNumber });
  if (block.hash !== receipt.blockHash) throw new UserError('ReceiptBlockMismatch');
  return { timestamp: block.timestamp, blockNumber: block.number, transactionHash: receipt.transactionHash };
}

async function verifyBorrowBoundary(
  rpc: PublicClient, market: Address, trial: Trial, updatedAt: bigint, expiry: bigint, end: bigint,
): Promise<Observation> {
  let open = trial.marketOpenBlock;
  let closed = end;
  if (closed <= open) throw new UserError('MissingDestinationObservationWindow');
  const baseline = await readMarketAt(rpc, market, open);
  if (baseline.borrowsBlocked || baseline.lastUpdatedAt !== updatedAt || baseline.maxAge !== BigInt(trial.maxAgeSeconds)) {
    throw new UserError('MarketBaselineMustBeOpenWithFinalHeartbeatAndTrialThreshold');
  }
  let firstClosed = await rpc.getBlock({ blockNumber: closed });
  if (firstClosed.timestamp < expiry) throw new UserError('DestinationObservationEndsBeforeExpiry');
  while (closed - open > 1n) {
    const middle = await rpc.getBlock({ blockNumber: (open + closed) / 2n });
    if (middle.timestamp >= expiry) {
      firstClosed = middle;
      closed = middle.number;
    } else open = middle.number;
  }
  const [before, after] = await Promise.all([readMarketAt(rpc, market, open), readMarketAt(rpc, market, closed)]);
  if (before.borrowsBlocked || !after.borrowsBlocked || before.lastUpdatedAt !== updatedAt || after.lastUpdatedAt !== updatedAt) {
    throw new UserError('DestinationDeadlineTransitionMismatch');
  }
  return { timestamp: firstClosed.timestamp, blockNumber: closed };
}

async function findPauseHash(rpc: PublicClient, market: Address, updatedAt: bigint, start: bigint, end: bigint) {
  for (let fromBlock = start; fromBlock <= end; fromBlock += 2_000n) {
    const toBlock = fromBlock + 1_999n < end ? fromBlock + 1_999n : end;
    const logs = await rpc.getLogs({
      address: market, event: marketPaused, args: { lastUpdatedAt: updatedAt }, fromBlock, toBlock, strict: true,
    });
    const log = logs.find((entry) => !entry.removed);
    if (log) return log.transactionHash;
  }
  throw new UserError('MissingDestinationPauseEvent');
}

async function findReactionHash(lasna: PublicClient, watcher: Address, updatedAt: bigint, start: bigint | undefined) {
  if (start === undefined) throw new UserError('SupplyReactionTxHashOrWatcherDeploymentBlock');
  const end = await lasna.getBlockNumber();
  let hash: Hash | undefined;
  for (let fromBlock = start; fromBlock <= end; fromBlock += 2_000n) {
    const toBlock = fromBlock + 1_999n < end ? fromBlock + 1_999n : end;
    const logs = await lasna.getLogs({
      address: watcher, event: pauseRequested, args: { lastUpdatedAt: updatedAt }, fromBlock, toBlock, strict: true,
    });
    for (const log of logs) {
      if (log.removed) continue;
      if (hash && hash !== log.transactionHash) throw new UserError('MultiplePauseRequestsSupplyReactionTxHash');
      hash = log.transactionHash;
    }
  }
  if (!hash) throw new UserError('MissingLasnaPauseRequest');
  return hash;
}

function decisionTimestamp(data: `0x${string}`, timestampWord: bigint, reactionTimestamp: bigint) {
  if (timestampWord === maxUint256) return reactionTimestamp;
  const offset = Number(timestampWord) * 64 + 2;
  if (data.length < offset + 64) return reactionTimestamp;
  const candidate = BigInt(`0x${data.slice(offset, offset + 64)}`);
  return candidate >= 1_000_000_000n && candidate <= reactionTimestamp ? candidate : reactionTimestamp;
}

async function liveReport(trials: Trial[], destinationOnly: boolean) {
  const feed = address(env('FEED_ADDRESS'), 'FEED_ADDRESS');
  const { chain, rpcEnv } = destination();
  const [base, marketRpc] = await Promise.all([
    chainClient('BASE_SEPOLIA_RPC_URL', baseSepolia.id),
    chainClient(rpcEnv, chain.id),
  ]);
  let lasnaClient: Promise<PublicClient> | undefined;
  const samples: Sample[] = [];
  for (const trial of trials) {
    const sample: Sample = { id: trial.id, maxAgeSeconds: trial.maxAgeSeconds, input: trial };
    samples.push(sample);
    let stage = 'origin';
    try {
      const market = address(trial.marketAddress, 'marketAddress');
      const [update, stop] = await Promise.all([
        successfulReceipt(base, trial.updateTxHash), successfulReceipt(base, trial.stopTxHash),
      ]);
      const updateEvent = parseEventLogs({ abi: [priceUpdated], logs: update.logs }).find((log) => isAddressEqual(log.address, feed));
      const stopEvent = parseEventLogs({ abi: [feedStopped], logs: stop.logs }).find((log) => isAddressEqual(log.address, feed));
      const [originUpdate, originStop] = await Promise.all([observe(base, update), observe(base, stop)]);
      if (!updateEvent || !stopEvent || updateEvent.args.updatedAt !== stopEvent.args.lastUpdatedAt
        || originUpdate.timestamp !== updateEvent.args.updatedAt || originStop.timestamp !== stopEvent.args.stoppedAt
        || update.blockNumber > stop.blockNumber
        || (update.blockNumber === stop.blockNumber && updateEvent.logIndex >= stopEvent.logIndex)) {
        throw new UserError('OriginHeartbeatOrStopMismatch');
      }
      sample.update = originUpdate;
      sample.stop = originStop;
      const expiry = originUpdate.timestamp + BigInt(trial.maxAgeSeconds);
      sample.expiryTimestamp = expiry;

      stage = 'borrow_gate';
      const end = trial.marketEndBlock ?? await marketRpc.getBlockNumber();
      sample.borrowGate = await verifyBorrowBoundary(marketRpc, market, trial, originUpdate.timestamp, expiry, end);

      stage = 'pause';
      const pauseHash = trial.pauseTxHash
        ?? await findPauseHash(marketRpc, market, originUpdate.timestamp, sample.borrowGate.blockNumber, end);
      const pauseReceipt = await successfulReceipt(marketRpc, pauseHash);
      const pauseEvent = parseEventLogs({ abi: [marketPaused], logs: pauseReceipt.logs })
        .find((log) => isAddressEqual(log.address, market) && log.args.lastUpdatedAt === originUpdate.timestamp);
      const pause = await observe(marketRpc, pauseReceipt);
      if (!pauseEvent || pauseEvent.args.pausedAt !== pause.timestamp
        || pause.blockNumber < sample.borrowGate.blockNumber || pause.blockNumber > end) {
        throw new UserError('PauseEventMismatch');
      }
      sample.pause = pause;

      stage = 'reaction';
      if (destinationOnly) throw new UserError('DestinationOnlyMode');
      if (!trial.watcherAddress) throw new UserError('MissingWatcherAddress');
      const watcher = address(trial.watcherAddress, 'watcherAddress');
      const lasna = await (lasnaClient ??= chainClient('LASNA_RPC_URL', LASNA_CHAIN_ID));
      const reactionHash = trial.reactionTxHash
        ?? await findReactionHash(lasna, watcher, originUpdate.timestamp, trial.watcherDeploymentBlock);
      const reactionReceipt = await successfulReceipt(lasna, reactionHash);
      const [configuration, reaction, callbackSender] = await Promise.all([
        lasna.readContract({
          address: watcher, abi: reactiveAbi, functionName: 'configuration', blockNumber: reactionReceipt.blockNumber,
        }),
        observe(lasna, reactionReceipt),
        marketRpc.readContract({
          address: market, abi: marketAbi, functionName: '_CALLBACK_SENDER', blockNumber: pause.blockNumber,
        }),
      ]);
      const [configuredFeed, configuredMarket, n, destinationId, emitter, topic, timestampWord] = configuration;
      if (!isAddressEqual(configuredFeed, feed) || !isAddressEqual(configuredMarket, market) || n !== BigInt(trial.maxAgeSeconds)
        || destinationId !== BigInt(chain.id) || !isAddressEqual(callbackSender, watcher)) {
        throw new UserError('WatcherConfigurationMismatch');
      }
      const detected = parseEventLogs({ abi: [pauseRequested], logs: reactionReceipt.logs })
        .find((log) => isAddressEqual(log.address, watcher) && log.args.lastUpdatedAt === originUpdate.timestamp);
      if (!detected || detected.args.cronAt < expiry || detected.args.cronAt > reaction.timestamp) {
        throw new UserError('PauseRequestMismatch');
      }
      sample.reaction = reaction;
      sample.decisionClockTimestamp = detected.args.cronAt;

      stage = 'cron';
      if (detected.args.cronTxHash === zeroHash) throw new UserError('CronTransactionHashUnavailable');
      const cronReceipt = await successfulReceipt(lasna, detected.args.cronTxHash);
      const cronTopic = toHex(topic, { size: 32 });
      const cronLogs = cronReceipt.logs.filter((log) => isAddressEqual(log.address, emitter) && log.topics[0] === cronTopic);
      if (!cronLogs.some((log) => decisionTimestamp(log.data, timestampWord, reaction.timestamp) === detected.args.cronAt)) {
        throw new UserError('CronEventOrClockMismatch');
      }
      sample.cron = await observe(lasna, cronReceipt);
    } catch (error) {
      const detail = { stage, reason: errorMessage(error) };
      if (sample.pause) sample.traceGap = detail;
      else sample.failure = detail;
    }
  }
  return report('testnet-read-only', samples);
}

try {
  const { values } = parseArgs({ options: {
    'dry-run': { type: 'boolean' }, n: { type: 'string' }, trials: { type: 'string' },
    'destination-only': { type: 'boolean' },
  } });
  if (values['dry-run'] && !values.trials && !values['destination-only']) {
    const maxAges = (values.n ?? '10,30,60').split(',').map((value) => boundedInteger(value, '--n', 2_147_483_647));
    console.log(json(dryRun([...new Set(maxAges)])));
  } else if (values.trials && !values['dry-run'] && !values.n) {
    const trials = trialsSchema.safeParse(JSON.parse(await readFile(values.trials, 'utf8')));
    if (!trials.success) throw new UserError('Invalid trials JSON. See the README for the manifest format.');
    const result = await liveReport(trials.data, values['destination-only'] ?? false);
    console.log(json(result));
    if (result.samples.some((sample) => sample.failure)) process.exitCode = 1;
  } else {
    throw new UserError('Use --dry-run [--n 10,30,60] or --trials <path> [--destination-only].');
  }
} catch (error) {
  console.error(json({ error: errorMessage(error) }));
  process.exitCode = 1;
}
