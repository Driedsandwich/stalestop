import { createPublicClient, getAddress, http, isAddressEqual, zeroAddress } from 'viem';
import { baseSepolia, unichainSepolia } from 'viem/chains';

export const LASNA_CHAIN_ID = 5318007;

export class UserError extends Error {}

export function env(name: string) {
  const value = process.env[name];
  if (!value) throw new UserError(`Set ${name} in the environment.`);
  return value;
}

export function address(value: string, label: string) {
  try {
    const result = getAddress(value);
    if (!isAddressEqual(result, zeroAddress)) return result;
  } catch {
    // The rejected value may contain a credential pasted into the wrong field.
  }
  throw new UserError(`${label} must be a nonzero EVM address.`);
}

export function uint(value: string, label: string) {
  if (!/^(0|[1-9][0-9]*)$/.test(value)) throw new UserError(`${label} must be an unsigned decimal integer.`);
  return BigInt(value);
}

export function boundedInteger(value: string, label: string, max: number) {
  const number = uint(value, label);
  if (number < 1n || number > BigInt(max)) throw new UserError(`${label} must be between 1 and ${max}.`);
  return Number(number);
}

export function transport(url: string) {
  return http(url, { timeout: 10_000, retryCount: 1 });
}

export function client(url: string) {
  return createPublicClient({ transport: transport(url), cacheTime: 0 });
}

export async function chainClient(rpcEnv: string, expected: number) {
  const result = client(env(rpcEnv));
  if (await result.getChainId() !== expected) throw new UserError(`${rpcEnv} must serve chain ${expected}.`);
  return result;
}

export function destination() {
  const id = process.env.DESTINATION_CHAIN_ID ?? String(unichainSepolia.id);
  if (id === String(unichainSepolia.id)) return { chain: unichainSepolia, rpcEnv: 'UNICHAIN_SEPOLIA_RPC_URL' };
  if (id === String(baseSepolia.id)) return { chain: baseSepolia, rpcEnv: 'BASE_SEPOLIA_RPC_URL' };
  throw new UserError('DESTINATION_CHAIN_ID must be 1301 or 84532.');
}

export function json(value: unknown) {
  return JSON.stringify(value, (_, item: unknown) => typeof item === 'bigint' ? item.toString() : item, 2);
}

export function errorMessage(error: unknown) {
  if (error instanceof UserError) return error.message;
  // viem errors may include a credential in the RPC URL or request details.
  return error instanceof Error ? error.name : 'UnexpectedError';
}
