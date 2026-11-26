# StaleStop

StaleStop is an **Every Second Counts** prototype. A lending market can issue new loans against an old valuation when an oracle goes quiet. StaleStop watches for missing price updates on Base Sepolia, blocks new borrowing on Unichain Sepolia after a configurable number of seconds, and reopens borrowing when a fresh update arrives. Borrowers can still repay and add collateral while the gate is closed.

## Why Reactive Omni

Unichain cannot read Base Sepolia event logs from an EVM contract or schedule a state-changing call as time passes. Price event subscriptions deliver incoming updates, while the Lasna system Cron subscription gives the watcher a reason to execute during silence. The ReactVM combines the two streams, retains the latest heartbeat and requests authenticated callbacks. The destination only accepts its configured callback proxy and the Reactive deployer's RVM ID. A keeper or bot could implement a similar policy with a cross-chain watcher, a timer and a privileged signer. Reactive supplies event delivery, scheduling and callback authorization for this design, so the operator runs only the mock publisher. The destination's local timer guards a previously delivered heartbeat and depends on Reactive to receive the next one.

```mermaid
flowchart LR
  subgraph Base[Base Sepolia]
    Feed[Mock price feed]
  end
  subgraph Lasna[Reactive Lasna]
    Cron[Legacy system Cron]
    RVM[ReactVM watcher]
  end
  subgraph Uni[Unichain Sepolia]
    Proxy[Callback proxy]
    Market[Lending market]
    Borrow[New borrow]
  end
  Feed -->|PriceUpdated carries updatedAt| RVM
  Cron -->|Tick during silence| RVM
  RVM -->|Pause or forward fresh heartbeat| Proxy
  Proxy -->|Inject RVM ID| Market
  Borrow -->|Check flag and heartbeat age| Market
```

- The market starts closed. Every newer price update sends `unpause(rvmId, updatedAt)` to initialize or refresh the destination heartbeat. The timestamp also lets the destination reject stale, future and out-of-order recovery messages.
- The feed's `FeedStopped` event marks the deliberate outage for measurement. The watcher subscribes to `PriceUpdated` and Cron. At age **greater than or equal to N**, it emits `PauseRequested` and requests `pause(rvmId, lastUpdatedAt)`. Each later stale tick retries delivery. Duplicate pause callbacks for the same heartbeat have no effect.
- The destination checks the callback's timestamp against its own block timestamp before applying the pause. It also checks that clock on every borrow. A delivered heartbeat expires even if the Cron or pause callback is delayed. The stored pause flag and the effective borrow gate are distinct observables.

## Build and test

Use Foundry, Node.js 22.18 or newer, and npm. The compiler path is relative to the checkout. On Linux amd64, run these commands from the repository root.

```sh
mkdir -p .tmp
export TMPDIR="$PWD/.tmp"
curl -fsSL 'https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/solc-linux-amd64-v0.8.28+commit.7893614a' \
  -o .tmp/solc-0.8.28
sha256sum -c <<'CHECKSUM'
9a0fb7e0db2c0641dbae1c5cc645dc686820c83af516226abb1c0a2f76636f25  .tmp/solc-0.8.28
CHECKSUM
chmod +x .tmp/solc-0.8.28
forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
forge build --offline
forge test --offline --color never --gas-report
npm ci --cache "$TMPDIR/npm-cache"
npm run build
npm run --silent measure -- --dry-run --n 10,30,60
```

`reactive-lib` provides `AbstractReactive`, `IReactive`, `AbstractCallback` and their billing logic. The tests use the library's pinned `forge-std` submodule. Unit tests drive the official `LogRecord` and `Callback` ABI through local transport and billing mocks. The fuzz invariant tries to borrow while the gate is closed and checks the borrower balance, debt, liquidity and lending vault.

### Local gas samples

The following are function-frame measurements from the local stop and recovery trace. They exclude the outer transport transaction and are in units of gas.

| Path | Gas |
| --- | ---: |
| `react()` receives the first heartbeat | 28,922 |
| `react()` observes a stale Cron tick and requests pause | 33,121 |
| `react()` receives a recovery heartbeat | 11,822 |
| `unpause()` opens the market for the first time | 32,737 |
| `pause()` accepts the stale heartbeat | 11,743 |
| `unpause()` accepts the recovery heartbeat | 15,637 |

```sh
forge test --offline --isolate --match-test testFullLoopFromPriceToSilencePauseAndRecovery -vvvv
```

The callback gas limit is 100,000, the supplied minimum. The supplied Reactive transaction gas cap is 900,000. The local watcher creation frame uses 762,701 gas, and subscription registration is split into two transactions. Confirm the real Lasna estimates at deployment. These function-frame numbers exclude outer transaction gas, proxy overhead and network billing.

## Testnet deployment

The default route is **Base Sepolia (84532) → Lasna (5318007) → Unichain Sepolia (1301)**. It uses one destination to demonstrate the cross-chain requirement. Base Sepolia can serve as the sole destination by setting `DESTINATION_CHAIN_ID=84532` and substituting `base_sepolia` in the market commands. Choose one destination for a deployment. The scripts use the proxy addresses and chain IDs in `config/chains.json`, which also contains the Lasna RPC and lREACT faucet addresses from the supplied configuration. The library uses its default service for subscribing and Lasna billing.

Set the RPC URLs, `DEPLOYER_PRIVATE_KEY` and `MAX_AGE_SECONDS` from the shell environment. See `config/env.sample` for the variable names. Use the same deployer for the market and watcher because the market authorizes that deployer's RVM ID. The feed publisher is its deployer. Set `FEED_PRIVATE_KEY` to the feed publisher's key. The deployer needs Base Sepolia ETH, destination test ETH and Lasna lREACT.

1. Confirm the legacy Lasna **Cron1** log before deploying the watcher. Use `CRON_TOPIC` for its exact topic0 and `CRON_EMITTER` if the observed emitter differs from `.reactive.systemContract` in `config/chains.json`. With `CRON_USE_REACT_VM_CLOCK=false`, set `CRON_TIMESTAMP_WORD` to the zero-based ABI data word containing a Unix timestamp. If the official event has no timestamp, the watcher also supports `CRON_USE_REACT_VM_CLOCK=true` after confirming the ReactVM reaction timestamp is suitable. The Lasna topic, emitter, payload and runtime clock need testnet confirmation. The local test topic is a fixture.
2. Deploy the feed, then set `FEED_ADDRESS` to its address.

   ```sh
   forge script script/Deploy.s.sol:DeployFeed --rpc-url base_sepolia --broadcast
   ```

3. Deploy the market, then set `MARKET_ADDRESS` and `MARKET_DEPLOYMENT_BLOCK` from its deployment receipt.

   ```sh
   forge script script/Deploy.s.sol:DeployMarket --rpc-url unichain_sepolia --broadcast
   ```

4. Deploy the Lasna watcher with the same `MAX_AGE_SECONDS` and `DESTINATION_CHAIN_ID` used for the market. Set `REACTIVE_ADDRESS` after it succeeds. Optionally set `REACTIVE_TOPUP_WEI` to pre-fund the watcher in its constructor.

   ```sh
   forge script script/Deploy.s.sol:DeployReactive --rpc-url lasna --gas-estimate-multiplier 100 --broadcast
   ```

5. Register the two subscriptions on the Lasna instance. The registration calls are idempotent, so the same command can finish a partial registration. The split keeps subscription gas out of the deployment transaction.

   ```sh
   forge script script/Deploy.s.sol:RegisterSubscriptions --rpc-url lasna --broadcast
   ```

6. Fund callback execution and the demo lending vault. The official inherited `coverDebt()` queries the vendor and pays from the contract's own native balance. If debt is outstanding, top up the relevant contract and call `coverDebt()` there. The mock tests verify that delivery stops with debt outstanding and resumes after payment. The live unit charges and billing behavior require confirmation.

   ```sh
   cast send "$MARKET_ADDRESS" --value "$MARKET_TOPUP_WEI" \
     --rpc-url unichain_sepolia --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$MARKET_ADDRESS" 'fundLiquidity()' --value "$DEMO_LIQUIDITY_WEI" \
     --rpc-url unichain_sepolia --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$MARKET_ADDRESS" 'addCollateral()' --value "$DEMO_COLLATERAL_WEI" \
     --rpc-url unichain_sepolia --private-key "$DEPLOYER_PRIVATE_KEY"
   ```

   With at least 1 wei of liquidity and 2 wei of collateral, the deployer can demonstrate `borrow(uint256)` with `1` and `repay()` with `--value 1`. The lending vault is separate from the native balance that pays callback fees. Use small test amounts. The mock vault has no withdrawal path.

## Demonstrate a missed update

```sh
npm run --silent feed -- publish --price 10000000000
npm run --silent status
npm run --silent feed -- stop
# Watch the local deadline and the separate pause event.
npm run --silent status
npm run --silent feed -- resume --price 10000000000
npm run --silent status
```

`feed run --price 10000000000 --interval-ms 2000` publishes repeatedly, waiting for a receipt before starting the delay. Stop the local publisher loop before sending `feed stop`. `feed stop` records the latest heartbeat and the stop time. An abrupt outage also works because the watcher infers silence from the absence of further heartbeats. Publish or resume only after the watcher can receive the logs. Verify that the market accepted the final heartbeat while still fresh before recording a trial.

For the video, show an open market and a 1 wei borrow. Stop publishing, show the borrow rejection, then show the `MarketPaused` hash and a successful repayment or collateral addition. Resume and show that a new 1 wei borrow succeeds again. The submission requires the public repository, contract addresses, origin and reaction/callback transaction hashes, and a video under three minutes.

## Measure the full path

The dry-run uses deterministic fixtures, does not load RPC URLs or signing keys, and exercises successful and failed observations for each N. Live report mode reads receipts and historical market state. It does not submit transactions. Use a market and watcher pair with matching `MAX_AGE_SECONDS` for each N under test. Repeat the stop and resume sequence for multiple trials per N.

For each trial, record the final `PriceUpdated` and `FeedStopped` Base Sepolia receipts. Record a destination block where the market is open and has accepted that final heartbeat. Allow a full outage window before resuming. Record the destination `MarketPaused` transaction and the corresponding ReactVM transaction with `PauseRequested` and `Callback` for that heartbeat. Preserve the platform's request-to-callback trace when more than one retry exists. The report matches these receipts by the heartbeat timestamp, watcher, destination and payload. Identical retries need the platform trace to identify the delivered attempt.

Provide a JSON array with these fields. Replace the placeholders with the addresses, full transaction hashes and decimal block numbers from each trial.

```json
[
  {
    "id": "n10-trial1",
    "maxAgeSeconds": 10,
    "marketAddress": "0x<market address>",
    "watcherAddress": "0x<watcher address>",
    "updateTxHash": "0x<final PriceUpdated transaction hash>",
    "stopTxHash": "0x<FeedStopped transaction hash>",
    "marketOpenBlock": "<open destination block number>",
    "marketEndBlock": "<destination block number at end of observation>",
    "pauseTxHash": "0x<MarketPaused transaction hash>",
    "reactionTxHash": "0x<ReactVM reaction transaction hash>"
  }
]
```

`marketEndBlock` is optional and defaults to the current destination head. Omit a missing pause or reaction hash to record that stage as a trial failure. The script still reports stages it could verify. Set `REACT_VM_RPC_URL` if the reaction receipt is served separately from `LASNA_RPC_URL`. The destination endpoint must serve historical `eth_call`. The watcher includes the source Cron transaction hash in `PauseRequested`, which the tool uses to check the system event receipt on Lasna. Availability of real ReactVM and Cron receipts through these interfaces remains unverified.

```sh
npm run --silent measure -- --trials trials.json > latency.json
```

- The TTL starts at the final `PriceUpdated.updatedAt`. `stopToExpiry` measures the remainder after the stop marker.
- `expiryToCron`, `cronToReaction`, `reactionToPause`, `cronToPause` and `stopToPause` track the on-chain decision and delivery. `stopToBorrowBlock` locates the first destination block crossing the deadline and checks the gate at that block and its predecessor using historical reads.
- Results group by N, show attempts, successful full traces and failures, and report the median and nearest-rank p95 for each observable segment. Partial traces contribute only to segments with both endpoints. A segment without samples returns `null` percentiles. A failed live trial gives a nonzero exit code after the JSON report is written.
- Cross-chain deltas use block timestamps with second granularity. They can include clock skew. Capture one clock source consistently and keep any signed deltas visible. Base Sepolia's supplied 200 ms block cadence is no substitute for its Unix timestamps.

## CLI and MCP

```sh
npm run status
npm link
stalestop status
```

The read-only CLI returns the latest feed update, age, market flags and reason, and the last `MarketPaused` transaction hash if present. It reads snapshots on each chain and scans destination logs back to `MARKET_DEPLOYMENT_BLOCK`. Log scans page through up to 2,000 blocks per request.

Run the stdio server via `npm run --silent mcp`, or point an MCP client at `node` with `/absolute/path/to/stalestop/dist/client/mcp.js` as its single argument. Pass `FEED_ADDRESS`, `MARKET_ADDRESS`, `MARKET_DEPLOYMENT_BLOCK`, `BASE_SEPOLIA_RPC_URL`, and the destination chain and RPC variables to the server process. The server's only tools are read-only.

| Tool | Output |
| --- | --- |
| `feed_health` | Price, last update, timestamp age, freshness and publisher switch |
| `market_state` | Last accepted heartbeat, pause flag, effective borrowing state and reason |
| `last_pauses` | Recent destination pause events and transaction hashes, using optional `count` from 1 to 50 |

## Limits

- The chosen Cron interval sets the finest cadence at which Reactive can check for missing updates. A deadline just after a tick can wait almost one interval before the next tick, plus event processing and callback inclusion. Choose **Cron1** for the seconds-sensitive demo. With a slower schedule such as **Cron10**, fewer healthy ticks are billed and checks are farther apart. Confirm the actual cadence and timing phase on Lasna. A deadline aligned with a tick can be detected at that tick.
- Every matching Cron event incurs processing charges, including during healthy operation. The number of tick charges scales with monitored time divided by the tick interval. Heartbeat processing and its callbacks add one delivery per accepted heartbeat, and stale ticks can add a pause callback retry until fresh data reaches the watcher. Pricing and a budget in lREACT need live measurements. An unpaid debt can block transport, so the market fails closed when its last known heartbeat expires. A subsequent price update can reopen it after delivery recovers.
- Healthy heartbeats must reach the destination before expiring. Extended delivery delays, restarts, and skew between chain clocks can cause conservative borrowing outages. Keep N above the healthy heartbeat interval plus relay time and clock skew. Reactive also compares incoming timestamps with the ReactVM clock, whose live relationship to the feed and Cron clock needs confirmation. The platform's reorg and delivery behavior was outside the local test.
- A fresh but wrong price, including a price deviation attack, is outside the scope of a freshness gate. The market is a small native-asset simulation with a fixed collateral limit, no collateral withdrawals and no liquidation. Other Reactive contracts under the same deployer share its RVM authorization, so use a dedicated deployer for this demo.
- Verification covers local Forge tests, local gas traces, TypeScript build, fixture measurement and CLI/MCP reads against a local mock RPC. Testnet deployment, real Cron and callback delivery, actual bills, on-chain latency, submission addresses and transaction hashes, publication and the video remain pending.
