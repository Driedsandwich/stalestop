#!/usr/bin/env node
import { errorMessage, json, UserError } from './config.js';
import { status } from './read.js';

try {
  const args = process.argv.slice(2);
  if (args.length === 1 && args[0] === 'status') console.log(json(await status()));
  else if (args.length === 0 || (args.length === 1 && ['--help', '-h'].includes(args[0]))) {
    console.log('Usage: stalestop status');
  } else throw new UserError('Usage: stalestop status');
} catch (error) {
  console.error(json({ error: errorMessage(error) }));
  process.exitCode = 1;
}
