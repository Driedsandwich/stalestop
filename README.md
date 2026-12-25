# StaleStop

StaleStop is an **Every Second Counts** prototype for a lending market that depends on a Base Sepolia price feed. The market closes its borrow gate when the last delivered heartbeat expires on the destination clock. Reactive delivers heartbeats and uses Cron1 to request a recorded pause during silence. The market reopens when it accepts a fresh heartbeat. Borrowers can still repay and add collateral while borrowing is blocked.

## Why Reactive Omni

Reactive carries price updates from Base Sepolia to Unichain Sepolia. The Lasna Cron1 subscription lets the watcher run during silence and request a callback that records the outage as `MarketPaused` on the destination. The market authenticates callbacks against its configured proxy and the watcher’s Lasna contract address. It checks heartbeat age on every borrow, including when the pause callback is delayed. The operator runs the mock publisher.

```mermaid
flowchart LR
  subgraph Base[Base Sepolia]
    Feed[Mock price feed]
  end
  subgraph Lasna[Reactive Lasna]
    Cron[Cron1 emitter]
    Sys[Omni system contract]
    Watcher[StaleStop watcher]
  end
  subgraph Uni[Unichain Sepolia]
    Proxy[Callback proxy]
    Market[Lending market]
    Borrow[New borrow]
  end
  Feed -->|PriceUpdated carries updatedAt| Sys
  Cron -->|Tick during silence| Sys
  Sys -->|Call react| Watcher
  Watcher -->|Request pause or heartbeat callback| Sys
  Sys -->|Dispatch callback| Proxy
  Proxy -->|Inject watcher address| Market
  Borrow -->|Check flag and heartbeat age| Market
```

- The market starts closed. The watcher forwards the first heartbeat, the first newer heartbeat after a pause request, and regular refreshes at least `floor(N / 3)` seconds apart by feed timestamp. It tracks every newer valid heartbeat for silence detection. The market uses its own clock to reject stale, future and out-of-order recovery messages.
- The feed's `FeedStopped` event marks the deliberate outage for measurement. When the latest observed heartbeat is at least **N** seconds old, the watcher emits `PauseRequested` and requests `pause(reactive, lastUpdatedAt)`. It makes at most three attempts per heartbeat, spaced at least N seconds apart. The destination records the pause once.
- The stored pause flag and the effective borrow gate are distinct observables. The gate closes at the expiry of the last heartbeat accepted by the market. The pause records expiry of the latest heartbeat observed by the watcher.

## Build and test

Use Foundry, Node.js 22.18 or newer, and npm. Foundry selects Solidity 0.8.29 from `foundry.toml`. Run from the repository root.

```sh
forge install Reactive-Network/reactive-lib-omni@v0.1.0 --no-git
forge test --color never --gas-report
npm ci
npm run build
npm run --silent measure -- --dry-run --n 10,30,60
```

On Linux amd64 with a read-only home directory, put temporary files, the compiler and the npm cache in the checkout.

```sh
mkdir -p .tmp .tools
export TMPDIR="$PWD/.tmp"
curl -fsSL 'https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/solc-linux-amd64-v0.8.29+commit.ab55807c' \
  -o .tools/solc-0.8.29
sha256sum -c <<'CHECKSUM'
18d418a40dc04d17656b1b5c8a7b35cfbab8942b51f38d005d5b59e8aa6637e0  .tools/solc-0.8.29
CHECKSUM
chmod +x .tools/solc-0.8.29
forge install Reactive-Network/reactive-lib-omni@v0.1.0 --no-git
forge test --use "$PWD/.tools/solc-0.8.29" --offline --color never --gas-report
npm ci --cache "$TMPDIR/npm-cache"
npm run build
npm run --silent measure -- --dry-run --n 10,30,60
```

`reactive-lib-omni` provides `AbstractReactive`, `IReactive`, `AbstractCallback` and their billing logic. The tests use the library’s pinned `forge-std` submodule. The unit tests relay a recorded `PriceUpdated` log through a mock system at `0x8888…8888` and exercise Cron1 fixtures with empty data and a single data word. The mock records `requestCallbackV_1_0` inputs. The local proxy injects the watcher address into the payload, subtracts modeled overhead from the callback limit and calls `pay()` after successful execution. The fuzz invariant checks that blocked borrows preserve balances, debt, liquidity and the lending vault.

### Local gas samples

The following are function-frame measurements from the local stop and recovery trace. They exclude the outer transport transaction and are in units of gas.

| Path | Gas |
| --- | ---: |
| `react()` receives the first heartbeat | 55,002 |
| `react()` observes a stale Cron tick and requests pause | 78,795 |
| `react()` receives a recovery heartbeat | 23,649 |
| `unpause()` opens the market for the first time | 30,472 |
| `pause()` accepts the stale heartbeat | 26,566 |
| `unpause()` accepts the recovery heartbeat | 13,372 |
| Watcher creation frame | 872,920 |

```sh
forge test --isolate --match-test testFullLoopFromPriceToSilencePauseAndRecovery -vvvvv
```

The callback gas limit is 1,000,000. The proxy overhead comes out of the gas limit, and callback fees depend on gas consumed during execution. The table excludes outer transaction gas, proxy overhead and billing. The watcher creation transaction used **873,214 gas** on local Anvil with the default deployment arguments. The live Lasna creation and callback costs are unverified.

## Testnet run (2026-12-05)

One full loop on testnets: final Base Sepolia heartbeat `0x06b5c3fb…09d3`, Lasna Cron1 tick `0xc2a4389a…de03`, watcher reaction `0x6f75516e…181c`, Unichain Sepolia `MarketPaused` callback `0x6df7051a…c49a`. The pause landed 2 s after the heartbeat expired (21 s after the publisher stopped, with `MAX_AGE_SECONDS=30`). Full hashes, addresses and the measured segments: [`deployments/DEMO_RUN_2026-12-05.md`](deployments/DEMO_RUN_2026-12-05.md).

Demo video: https://youtu.be/sokSOHxdrYQ

## Testnet deployment

The default route is **Base Sepolia (84532) → Lasna (5318007) → Unichain Sepolia (1301)**. Set `DESTINATION_CHAIN_ID=84532` to use Base Sepolia as the destination. The script reads the Lasna system address and callback proxy addresses from `config/chains.json`.

Install Foundry and `jq`, then install the dependencies from the build section. Export `BASE_SEPOLIA_RPC_URL`, `LASNA_RPC_URL`, `UNICHAIN_SEPOLIA_RPC_URL` for the default route, `DEPLOYER_PRIVATE_KEY` and `MAX_AGE_SECONDS`. See `config/env.sample`. The deployer needs Base Sepolia ETH, destination test ETH and Lasna lREACT. The feed publisher is its deployer. Set `FEED_PRIVATE_KEY` to that publisher’s key for the feed commands. Set `SOLC_PATH` to the downloaded compiler path if you installed it in the checkout.

```sh
# First run only: set aside the committed record of the 2026-12-05 testnet run (made with another deployer)
mv -n deployments/lasna-omni.json deployments/lasna-omni.2026-12-05.json
bash script/deploy-omni.sh
```

1. Deploy the Base Sepolia feed with `forge create --broadcast`.
2. Deploy the payable Lasna watcher with the feed address, destination chain and freshness threshold.
3. Deploy the destination market with its callback proxy, the watcher address and the matching threshold.
4. Call the watcher deployer’s `setMarket(address)` to wire up the destination.
5. Fund the watcher via `depositTo(address)` on the Omni system at `0x8888888888888888888888888888888888888888` and fund the market via `depositTo(address)` on its callback proxy. The script defaults to 0.1 lREACT and 0.01 destination ETH. Set `REACTIVE_TOPUP_WEI` and `MARKET_TOPUP_WEI` to override those amounts.
6. Register the price and Cron subscriptions in separate Lasna transactions. Splitting registration from creation keeps creation within the 900,000 gas budget on local Anvil. The Lasna transactions use a 900,000 gas limit and a 100 gwei gas price.

The script records confirmed contract addresses, block numbers and transaction hashes in `deployments/lasna-omni.json` and can resume from recorded hashes with the same configuration. If a broadcast times out before its hash is recorded, check the deployer’s transactions on that chain before retrying. For a fresh deployment, move the previous manifest to a separate file. Use its output to load the app’s addresses.

```sh
manifest=deployments/lasna-omni.json
export FEED_ADDRESS="$(jq -r .feed.address "$manifest")"
export REACTIVE_ADDRESS="$(jq -r .reactive.address "$manifest")"
export MARKET_ADDRESS="$(jq -r .market.address "$manifest")"
export MARKET_DEPLOYMENT_BLOCK="$(jq -r .market.blockNumber "$manifest")"
export DESTINATION_CHAIN_ID="$(jq -r .configuration.destinationChainId "$manifest")"
export DESTINATION_RPC_URL="$UNICHAIN_SEPOLIA_RPC_URL" # Use BASE_SEPOLIA_RPC_URL for a Base Sepolia market.
```

Cron1 comes from `0x0000000000000000000000000000000000fffFfF` on Lasna. Its topic0 is `0xf02d6ea5c22a71cffe930a4523fcb4f129be6c804db50e4202fb4e0b07ccb514`. The watcher checks expiry using the Lasna reaction block’s `block.timestamp`. Set `CRON_EMITTER` or `CRON_TOPIC` for a custom subscription. For a custom topic with a Unix timestamp field, set `CRON_TIMESTAMP_WORD` to its zero-based data word index. A missing word, a value below 1,000,000,000 or a future value uses the Lasna reaction time. The watcher’s `lastUpdatedAt`, `lastCronAt` and `configuration()` are readable from the Lasna RPC.

For later top-ups, use the system or proxy’s `depositTo(address)` again. Sending native currency to a contract credits its own balance. Each contract’s deployer can call `coverDebt()` to pay the contract’s outstanding debt from that balance. Fund the demo lending vault and borrower collateral separately.

```sh
export DEMO_LIQUIDITY_WEI=1 DEMO_COLLATERAL_WEI=2
cast send "$MARKET_ADDRESS" 'fundLiquidity()' --value "$DEMO_LIQUIDITY_WEI" \
  --rpc-url "$DESTINATION_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
cast send "$MARKET_ADDRESS" 'addCollateral()' --value "$DEMO_COLLATERAL_WEI" \
  --rpc-url "$DESTINATION_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
```

With at least 1 wei of liquidity and 2 wei of collateral, the deployer can demonstrate `borrow(uint256)` with `1` and `repay()` with `--value 1`. Use small test amounts. The mock vault has no withdrawal path.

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

For each trial, record the final `PriceUpdated` and `FeedStopped` Base Sepolia receipts. Record a destination block where the market is open and has accepted that final heartbeat. Allow a full outage window before resuming. For full-path evidence, capture the destination `MarketPaused` transaction and the Lasna transaction that emitted the watcher’s `PauseRequested` for that heartbeat. A successful reaction receipt with `PauseRequested` records a callback request submitted to the Omni system. The report matches the heartbeat timestamp, configured chain and market, and the watcher address authorized by the market. If there are multiple pause requests for one heartbeat, use the platform trace to identify the delivered attempt and pass its transaction hash.

Provide a JSON array with these fields. Replace the placeholders with the addresses, full transaction hashes and decimal block numbers from each trial.

```json
[
  {
    "id": "n10-trial1",
    "maxAgeSeconds": 10,
    "marketAddress": "0x<market address>",
    "watcherAddress": "0x<watcher address>",
    "watcherDeploymentBlock": "<Lasna watcher deployment block number>",
    "updateTxHash": "0x<final PriceUpdated transaction hash>",
    "stopTxHash": "0x<FeedStopped transaction hash>",
    "marketOpenBlock": "<open destination block number>",
    "marketEndBlock": "<destination block number at end of observation>",
    "pauseTxHash": "0x<MarketPaused transaction hash>",
    "reactionTxHash": "0x<Lasna reaction transaction hash>"
  }
]
```

`marketEndBlock` defaults to the current destination head. If `pauseTxHash` is omitted, the script searches destination event logs for `MarketPaused` with the trial’s heartbeat. If `reactionTxHash` is omitted, the script uses Lasna’s `eth_getLogs` to find the watcher’s `PauseRequested` starting at `watcherDeploymentBlock` (the manifest’s `.reactive.blockNumber`). The destination and Lasna endpoints must serve historical `eth_call`. The script uses the Cron transaction hash in `PauseRequested` to verify the Cron receipt on Lasna.

If the Lasna reaction or Cron trace is unavailable, the script keeps the verified destination pause and gate timing and reports the missing stage in `traceGap`. Use `--destination-only` to skip Lasna requests. That mode accepts trials without watcher fields.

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
- Every matching Cron event incurs processing charges, including during healthy operation. Price subscriptions incur processing costs even when refreshes are paced. Only the feed publisher can publish, stop or resume the feed, and only the watcher deployer can change its subscriptions. When a heartbeat goes stale, three pause attempts can be sent even after one arrives. If they all fail, the gate still closes on the destination deadline, and that outage can lack a recorded pause. An unpaid debt can block transport. A subsequent forwarded heartbeat can reopen the gate after delivery recovers. In the 2026-12-05 testnet run, the watcher's reserve dropped from 2.0 to about 0.563 lREACT during roughly two and a half minutes with Cron1 subscribed (see `deployments/DEMO_RUN_2026-12-05.md`); longer-run budgeting is unmeasured.
- Healthy heartbeats must reach the destination before expiring. Delivery delays, restarts and clock skew can cause conservative borrowing outages. Set N to accommodate the publishing interval, refresh pacing, relay time and clock skew. One testnet trial on 2026-12-05 measured the Lasna reaction clock against the source and destination timestamps (the Cron tick's Lasna timestamp was 2 s before the Base-derived expiry). Confirmation over repeated trials, and of platform reorg and delivery behavior, is pending.
- A fresh but wrong price, including a price deviation attack, is outside the scope of a freshness gate. The market is a small native-asset simulation with a fixed collateral limit, no collateral withdrawals and no liquidation.
- Verification covers local Forge tests, gas traces, TypeScript build, fixture measurement, the Omni deployment script and subscription registration on Anvil, and CLI, MCP and measurement against local receipts. A testnet deployment on Base Sepolia, Lasna and Unichain Sepolia delivered a real Cron1 tick, a watcher reaction and a `MarketPaused` callback on 2026-12-05; addresses, transaction hashes and one measured trial are in `deployments/DEMO_RUN_2026-12-05.md` and `deployments/latency-2026-12-05.json`. A multi-trial latency distribution is still pending.
