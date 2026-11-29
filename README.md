# StaleStop

StaleStop is an **Every Second Counts** prototype for a lending market that depends on a Base Sepolia price feed. The market closes its borrow gate when the last delivered heartbeat expires on the destination clock. Reactive delivers heartbeats and uses Cron1 to request a recorded pause during silence. The market reopens when it accepts a fresh heartbeat. Borrowers can still repay and add collateral while borrowing is blocked.

## Why Reactive Omni

Reactive carries price updates from Base Sepolia to Unichain Sepolia. The Lasna Cron1 subscription lets the watcher run during silence and request a callback that records the outage as `MarketPaused` on the destination. The market authenticates callbacks against its configured proxy and the Reactive deployer's RVM ID. It checks heartbeat age on every borrow, including when the pause callback is delayed. The operator runs the mock publisher.

```mermaid
flowchart LR
  subgraph Base[Base Sepolia]
    Feed[Mock price feed]
  end
  subgraph Lasna[Reactive Lasna]
    Cron[Cron1 from reactive-lib service]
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

- The market starts closed. The watcher forwards the first heartbeat, the first newer heartbeat after a pause request, and regular refreshes at least `floor(N / 3)` seconds apart by feed timestamp. It tracks every newer valid heartbeat for silence detection. The market uses its own clock to reject stale, future and out-of-order recovery messages.
- The feed's `FeedStopped` event marks the deliberate outage for measurement. When the latest observed heartbeat is at least **N** seconds old, the watcher emits `PauseRequested` and requests `pause(rvmId, lastUpdatedAt)`. It makes at most three attempts per heartbeat, spaced at least N seconds apart. The destination records the pause once.
- The stored pause flag and the effective borrow gate are distinct observables. The gate closes at the expiry of the last heartbeat accepted by the market. The pause records expiry of the latest heartbeat observed by the watcher.

## Build and test

Use Foundry, Node.js 22.18 or newer, and npm. Foundry selects Solidity 0.8.28 from `foundry.toml`. Run from the repository root.

```sh
forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
forge test --color never --gas-report
npm ci
npm run build
npm run --silent measure -- --dry-run --n 10,30,60
```

On Linux amd64 with a read-only home directory, put temporary files, the compiler and the npm cache in the checkout.

```sh
mkdir -p .tmp .tools
export TMPDIR="$PWD/.tmp"
curl -fsSL 'https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/solc-linux-amd64-v0.8.28+commit.7893614a' \
  -o .tools/solc-0.8.28
sha256sum -c <<'CHECKSUM'
9a0fb7e0db2c0641dbae1c5cc645dc686820c83af516226abb1c0a2f76636f25  .tools/solc-0.8.28
CHECKSUM
chmod +x .tools/solc-0.8.28
forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
forge test --use "$PWD/.tools/solc-0.8.28" --offline --color never --gas-report
npm ci --cache "$TMPDIR/npm-cache"
npm run build
npm run --silent measure -- --dry-run --n 10,30,60
```

`reactive-lib` provides `AbstractReactive`, `IReactive`, `AbstractCallback` and their billing logic. The tests use the library's pinned `forge-std` submodule. Unit tests relay a recorded `PriceUpdated` log and exercise Cron1-shaped fixtures with empty data and a single data word. The local proxy subtracts modeled overhead from the callback limit and calls `pay()` after successful execution. The fuzz invariant checks that blocked borrows preserve balances, debt, liquidity and the lending vault.

### Local gas samples

The following are function-frame measurements from the local stop and recovery trace. They exclude the outer transport transaction and are in units of gas.

| Path | Gas |
| --- | ---: |
| `react()` receives the first heartbeat | 53,168 |
| `react()` observes a stale Cron tick and requests pause | 76,937 |
| `react()` receives a recovery heartbeat | 21,815 |
| `unpause()` opens the market for the first time | 32,737 |
| `pause()` accepts the stale heartbeat | 11,743 |
| `unpause()` accepts the recovery heartbeat | 15,637 |
| Watcher creation frame | 883,864 |

```sh
forge test --isolate --match-test testFullLoopFromPriceToSilencePauseAndRecovery -vvvvv
```

The callback gas limit is 1,000,000. The proxy overhead comes out of the gas limit, and callback fees depend on gas consumed during execution. The table excludes outer transaction gas, proxy overhead and billing. Measure the real Lasna deployment and callback costs during testnet validation.

## Testnet deployment

The default route is **Base Sepolia (84532) → Lasna (5318007) → Unichain Sepolia (1301)**. Base Sepolia can serve as the sole destination by setting `DESTINATION_CHAIN_ID=84532` and substituting `base_sepolia` in the market commands. The supplied Reactive chain table lists Base Sepolia (84532), Ethereum Sepolia (11155111), Unichain Sepolia (1301) and Lasna (5318007) as both origins and destinations. This prototype uses a Base Sepolia feed and one market per deployment. It uses the proxy addresses in `config/chains.json` and the library's default service for subscriptions and Lasna billing.

Set the RPC URLs, `DEPLOYER_PRIVATE_KEY` and `MAX_AGE_SECONDS` from the shell environment. See `config/env.sample` for the variable names. Use the same deployer for the market and watcher because the market authorizes that deployer's RVM ID. The feed publisher is its deployer. Set `FEED_PRIVATE_KEY` to the feed publisher's key. The deployer needs Base Sepolia ETH, destination test ETH and Lasna lREACT.

1. The watcher defaults to **Cron1** on its deployment chain, emitted by the reactive-lib service at `0x0000000000000000000000000000000000fffFfF`. Its topic0 is `0xf02d6ea5c22a71cffe930a4523fcb4f129be6c804db50e4202fb4e0b07ccb514`. The default clock is the ReactVM's `block.timestamp`. For a custom Cron event, use `CRON_EMITTER` and `CRON_TOPIC` as needed. Set `CRON_USE_REACT_VM_CLOCK=false` and `CRON_TIMESTAMP_WORD` only for a custom event with a Unix timestamp data word. A missing word, a value below 1,000,000,000 or a value ahead of the ReactVM clock falls back to the ReactVM clock. Confirm the live Cron log and compare a ReactVM reaction block timestamp with the corresponding source block timestamp during deployment.

   The supplied Lasna RPC check found code at both the library service and the `0x8888…` system address listed in `config/chains.json`.
2. Deploy the feed, then set `FEED_ADDRESS` to its address.

   ```sh
   forge script script/Deploy.s.sol:DeployFeed --rpc-url base_sepolia --broadcast
   ```

3. Deploy the market, then set `MARKET_ADDRESS` and `MARKET_DEPLOYMENT_BLOCK` from its deployment receipt. Set `MARKET_TOPUP_WEI` before deployment to fund callbacks in the same transaction.

   ```sh
   forge script script/Deploy.s.sol:DeployMarket --rpc-url unichain_sepolia --broadcast
   ```

4. Deploy the Lasna watcher with the same `MAX_AGE_SECONDS` and `DESTINATION_CHAIN_ID` used for the market. Set `REACTIVE_ADDRESS` after it succeeds. Optionally set `REACTIVE_TOPUP_WEI` to pre-fund the watcher in its constructor.

   ```sh
   forge script script/Deploy.s.sol:DeployReactive --rpc-url lasna --broadcast
   ```

5. Register the two subscriptions on the Lasna instance. The registration calls are idempotent, so the same command can finish a partial registration. The split keeps subscription gas out of the deployment transaction.

   ```sh
   forge script script/Deploy.s.sol:RegisterSubscriptions --rpc-url lasna --broadcast
   ```

6. Fund the demo lending vault. To add callback funds after deployment, send native currency to the market or watcher. The inherited `coverDebt()` queries the vendor and pays from the contract's own native balance. If debt is outstanding, top up the relevant contract and call `coverDebt()` there. The mocks verify that delivery stops with debt outstanding and resumes after payment. The live unit charges and billing behavior require confirmation.

   ```sh
   cast send "$MARKET_ADDRESS" 'fundLiquidity()' --value "$DEMO_LIQUIDITY_WEI" \
     --rpc-url unichain_sepolia --private-key "$DEPLOYER_PRIVATE_KEY"
   cast send "$MARKET_ADDRESS" 'addCollateral()' --value "$DEMO_COLLATERAL_WEI" \
     --rpc-url unichain_sepolia --private-key "$DEPLOYER_PRIVATE_KEY"
   ```

   With at least 1 wei of liquidity and 2 wei of collateral, the deployer can demonstrate `borrow(uint256)` with `1` and `repay()` with `--value 1`. The lending vault is separate from the native balance that pays callback fees. Use small test amounts. The mock vault has no withdrawal path.

If script simulation fails, check the transaction record and use the corresponding direct `forge create --broadcast` command for a deployment that has yet to land. Run the feed, market and watcher in order for a fresh deployment and save each address before running the next command.

```sh
bash script/deploy-create.sh feed
bash script/deploy-create.sh market
bash script/deploy-create.sh watcher
```

The supplied deployment notes give a 900,000 gas cap for Reactive transactions. Confirm the cap and the creation estimate on Lasna. If the default allowance exceeds the cap and the estimate fits, pass the confirmed cap to the direct watcher deployment through Foundry's `ETH_GAS_LIMIT` environment variable.

For registration, add `--skip-simulation` to the registration script command if on-chain simulation fails. The deployer can also send the two calls directly.

```sh
cast send "$REACTIVE_ADDRESS" 'subscribe(bool)' false --rpc-url lasna --private-key "$DEPLOYER_PRIVATE_KEY"
cast send "$REACTIVE_ADDRESS" 'subscribe(bool)' true --rpc-url lasna --private-key "$DEPLOYER_PRIVATE_KEY"
```

On the Lasna Reactive Network instance, the public `lastUpdatedAt` and `lastCronAt` getters stay at zero. Those values accumulate in the ReactVM. Read `configuration()` on the network instance for the deployed parameters.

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

`feed run --price 10000000000 --interval-ms 2000` publishes repeatedly, waiting for a receipt before starting the delay. Stop the local publisher loop before sending `feed stop`. `feed stop` records the latest heartbeat and the stop time. An abrupt outage also works because the watcher infers silence from the absence of further heartbeats. For a timed trial, use a final heartbeat spaced at least `floor(N / 3)` seconds after the previous publication if needed to clear the forwarding interval. Verify that the market accepted that final heartbeat while still fresh, then stop the feed.

For the video, show an open market and a 1 wei borrow. Stop publishing, show the borrow rejection, then show the `MarketPaused` hash and a successful repayment or collateral addition. Resume and show that a new 1 wei borrow succeeds again. The submission requires the public repository, contract addresses, origin and reaction/callback transaction hashes, and a video under three minutes.

After collecting the evidence, the watcher deployer can remove Cron to stop tick charges. Run `subscribe(true)` to restore Cron before the next demo.

```sh
cast send "$REACTIVE_ADDRESS" 'unsubscribeCron()' --rpc-url lasna --private-key "$DEPLOYER_PRIVATE_KEY"
```

## Measure the full path

The dry-run uses deterministic fixtures, does not load RPC URLs or signing keys, and exercises successful and failed observations for each N. Live report mode reads receipts and historical market state. It does not submit transactions. Use a market and watcher pair with matching `MAX_AGE_SECONDS` for each N under test. Repeat the stop and resume sequence for multiple trials per N.

For each trial, record the final `PriceUpdated` and `FeedStopped` Base Sepolia receipts. Record a destination block where the market is open and has accepted that final heartbeat. Allow a full outage window before resuming. For full-path evidence, capture the destination `MarketPaused` transaction and the corresponding ReactVM transaction with `PauseRequested` and `Callback` for that heartbeat. The report matches these receipts by the heartbeat timestamp, watcher, destination and payload. If several attempts have identical payloads, use the platform trace to identify the attempt that was delivered.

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

`marketEndBlock` defaults to the current destination head. If `pauseTxHash` is omitted, the script searches destination event logs for `MarketPaused` with the trial's heartbeat. The destination endpoint must serve historical `eth_call`. If reaction receipts use a separate endpoint, set `REACT_VM_RPC_URL` alongside `LASNA_RPC_URL`. The script uses the Cron transaction hash in `PauseRequested` to verify the system event receipt on Lasna. Access to ReactVM logs through standard `eth_getLogs` or WebSocket, and access to live ReactVM and Cron receipts, are unverified.

If the ReactVM or Cron trace is unavailable, the script keeps the verified destination pause and gate timing and reports the missing stage in `traceGap`. Use `--destination-only` to skip Lasna and ReactVM requests explicitly. In that mode, `watcherAddress` and `reactionTxHash` can be omitted.

```sh
npm run --silent measure -- --trials trials.json > latency.json
npm run --silent measure -- --trials trials.json --destination-only > destination-latency.json
```

- The TTL starts at the final `PriceUpdated.updatedAt`. `stopToExpiry` measures the remainder after the stop marker.
- `expiryToCron`, `cronToReaction`, `reactionToPause`, `cronToPause` and `stopToPause` track the on-chain decision and delivery. `stopToBorrowBlock` locates the first destination block crossing the deadline and checks the gate at that block and its predecessor using historical reads.
- Results group by N and count full traces (`successes`), verified pauses with incomplete traces (`destinationOnly`), and failed trials (`failures`). Each segment reports the median and nearest-rank p95 from trials where both endpoints were verified. A segment without samples returns `null` percentiles. A failed live trial gives a nonzero exit code after the JSON report is written.
- Cross-chain deltas use block timestamps with second granularity. They can include clock skew. Capture one clock source consistently and keep any signed deltas visible. Base Sepolia's supplied 200 ms block cadence is no substitute for its Unix timestamps.

## CLI and MCP

```sh
npm run status
npm link
stalestop status
stalestop evidence
```

The read-only `status` command returns the latest feed update, its age, the market state and the latest `MarketPaused` transaction if present. Use `evidence` to read the market state and latest pause using only the destination RPC. It returns the gate reason, pause block, transaction hash and heartbeat timestamp. Both commands scan destination logs back to `MARKET_DEPLOYMENT_BLOCK` in pages of up to 2,000 blocks.

Run the stdio server via `npm run --silent mcp`, or point an MCP client at `node` with `/absolute/path/to/stalestop/dist/client/mcp.js` as its single argument. Pass `FEED_ADDRESS`, `MARKET_ADDRESS`, `MARKET_DEPLOYMENT_BLOCK`, `BASE_SEPOLIA_RPC_URL`, and the destination chain and RPC variables to the server process. The server's only tools are read-only.

| Tool | Output |
| --- | --- |
| `feed_health` | Price, last update, timestamp age, freshness and publisher switch |
| `market_state` | Last accepted heartbeat, pause flag, effective borrowing state and reason |
| `last_pauses` | Recent destination pause events and transaction hashes, using optional `count` from 1 to 50 |

## Limits

- The chosen Cron interval sets the finest cadence at which Reactive can check for missing updates. A deadline just after a tick can wait almost one interval before the next tick, plus event processing and callback inclusion. Choose **Cron1** for the seconds-sensitive demo. With a slower schedule such as **Cron10**, fewer healthy ticks are billed and checks are farther apart. Confirm the actual cadence and timing phase on Lasna. A deadline aligned with a tick can be detected at that tick.
- Every matching Cron event incurs processing charges, including during healthy operation. Price subscriptions incur processing costs even when refreshes are paced. Only the feed publisher can publish, stop or resume the feed, and only the watcher deployer can change its subscriptions. When a heartbeat goes stale, three pause attempts can be sent even after one arrives. If they all fail, the gate still closes on the destination deadline, and that outage can lack a recorded pause. An unpaid debt can block transport. A subsequent forwarded heartbeat can reopen the gate after delivery recovers. Live pricing and budgeting in lREACT remain unmeasured.
- Healthy heartbeats must reach the destination before expiring. Delivery delays, restarts and clock skew can cause conservative borrowing outages. Set N to accommodate the publishing interval, refresh pacing, relay time and clock skew. Testnet confirmation is pending for the relative timing of the ReactVM clock, source timestamps and destination clock, and for platform reorg and delivery behavior.
- A fresh but wrong price, including a price deviation attack, is outside the scope of a freshness gate. The market is a small native-asset simulation with a fixed collateral limit, no collateral withdrawals and no liquidation. Other Reactive contracts under the same deployer share its RVM authorization, so use a dedicated deployer for this demo.
- Verification covers local Forge tests, gas traces, TypeScript build, fixture measurement, both deployment paths and subscription registration on Anvil, and CLI and measurement fallback using local destination receipts. Testnet deployment, real Cron and callback delivery, actual bills, on-chain latency, submission addresses and transaction hashes, publication and the video remain pending.
