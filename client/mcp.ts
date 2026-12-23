import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { z } from 'zod';
import { errorMessage, json, UserError } from './config.js';
import { feedHealth, lastPauses, marketState } from './read.js';

const server = new McpServer({ name: 'stalestop', version: '0.1.0' });
const annotations = { readOnlyHint: true, openWorldHint: true };

async function reply(read: () => Promise<unknown>) {
  try {
    return { content: [{ type: 'text' as const, text: json(await read()) }] };
  } catch (error) {
    const hint = error instanceof UserError ? '' : ': the read failed. Check the RPC URLs and the contract addresses.';
    return { isError: true, content: [{ type: 'text' as const, text: json({ error: errorMessage(error) + hint }) }] };
  }
}

server.registerTool('feed_health', {
  description: 'Read the Base Sepolia oracle timestamp, age, price, publisher switch and freshness.',
  annotations,
}, () => reply(feedHealth));

server.registerTool('market_state', {
  description: 'Read the destination pause flag, heartbeat watermark, effective borrow gate and reason.',
  annotations,
}, () => reply(async () => (await marketState()).state));

server.registerTool('last_pauses', {
  description: 'Read recent MarketPaused events with destination transaction hashes, newest first.',
  inputSchema: { count: z.number().int().min(1).max(50).optional() },
  annotations,
}, ({ count }) => reply(() => lastPauses(count ?? 5)));

await server.connect(new StdioServerTransport());
