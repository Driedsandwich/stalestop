import { parseArgs } from 'node:util';
import { setTimeout as sleep } from 'node:timers/promises';
import { createWalletClient, isAddressEqual, isHex, parseEventLogs } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { baseSepolia } from 'viem/chains';
import { feedAbi, feedStopped, priceUpdated } from '../client/abi.js';
import { address, boundedInteger, chainClient, env, errorMessage, json, transport, uint, UserError } from '../client/config.js';

const usage = 'Usage: npm run feed -- publish|run|resume --price INTEGER [--interval-ms INTEGER], or npm run feed -- stop';

async function main() {
  const { positionals, values } = parseArgs({
    allowPositionals: true,
    options: { price: { type: 'string' }, 'interval-ms': { type: 'string' }, help: { type: 'boolean' } },
  });
  if (values.help) return console.log(usage);
  const [action] = positionals;
  if (positionals.length !== 1 || !['publish', 'run', 'resume', 'stop'].includes(action)) throw new UserError(usage);
  if ((action === 'stop' && values.price) || (action !== 'run' && values['interval-ms'])) throw new UserError(usage);
  const price = action === 'stop' ? 0n : uint(values.price ?? '', '--price');
  if (action !== 'stop' && price === 0n) throw new UserError('--price must be positive.');
  const interval = boundedInteger(values['interval-ms'] ?? '2000', '--interval-ms', 2_147_483_647);
  if (interval < 1000) throw new UserError('--interval-ms must be at least 1000.');

  const feed = address(env('FEED_ADDRESS'), 'FEED_ADDRESS');
  const key = env('FEED_PRIVATE_KEY');
  if (!isHex(key, { strict: true }) || key.length !== 66) throw new UserError('FEED_PRIVATE_KEY must be a 0x-prefixed private key.');
  const account = privateKeyToAccount(key);
  const rpc = await chainClient('BASE_SEPOLIA_RPC_URL', baseSepolia.id);
  const wallet = createWalletClient({ account, chain: baseSepolia, transport: transport(env('BASE_SEPOLIA_RPC_URL')) });
  const request = { address: feed, abi: feedAbi } as const;
  const publisher = await rpc.readContract({ ...request, functionName: 'publisher' });
  if (!isAddressEqual(publisher, account.address)) throw new UserError('FEED_PRIVATE_KEY must belong to the configured publisher.');

  async function send(kind: 'publish' | 'stop' | 'resume') {
    const fromPublisher = { ...request, account } as const;
    let hash;
    if (kind === 'stop') {
      const simulation = await rpc.simulateContract({ ...fromPublisher, functionName: kind });
      hash = await wallet.writeContract({ ...simulation.request, chain: baseSepolia });
    } else {
      const simulation = await rpc.simulateContract({ ...fromPublisher, functionName: kind, args: [price] });
      hash = await wallet.writeContract({ ...simulation.request, chain: baseSepolia });
    }
    const receipt = await rpc.waitForTransactionReceipt({ hash, timeout: 60_000 });
    if (receipt.status !== 'success') throw new UserError(`Feed transaction reverted (${hash}).`);
    const abi = kind === 'stop' ? [feedStopped] : [priceUpdated];
    const event = parseEventLogs({ abi, logs: receipt.logs }).find((log) => isAddressEqual(log.address, feed));
    if (!event) throw new UserError(`Feed event missing (${hash}).`);
    console.log(json({ action: kind, transactionHash: hash, blockNumber: receipt.blockNumber, ...event.args }));
  }

  if (action === 'stop' || action === 'resume' || action === 'publish') return send(action);
  while (await rpc.readContract({ ...request, functionName: 'running' })) {
    await send('publish');
    await sleep(interval);
  }
}

try {
  await main();
} catch (error) {
  console.error(json({ error: errorMessage(error) }));
  process.exitCode = 1;
}
