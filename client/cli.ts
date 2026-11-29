#!/usr/bin/env node
import { errorMessage, json, UserError } from './config.js';
import { destinationEvidence, status } from './read.js';

const usage = 'Usage: stalestop status|evidence';
try {
  const args = process.argv.slice(2);
  if (args.length === 1 && args[0] === 'status') console.log(json(await status()));
  else if (args.length === 1 && args[0] === 'evidence') console.log(json(await destinationEvidence()));
  else if (args.length === 0 || (args.length === 1 && ['--help', '-h'].includes(args[0]))) {
    console.log(usage);
  } else throw new UserError(usage);
} catch (error) {
  console.error(json({ error: errorMessage(error) }));
  process.exitCode = 1;
}
