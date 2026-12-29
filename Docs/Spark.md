# Spark

Bitkit's Spending balance runs on Spark through the Breez SDK (`BreezSdkSpark`), next to any Lightning channels the
wallet still has from LDK. Blocktank no longer sells channels, so a new wallet's Spending balance is Spark only. This
document covers how the app sets up the SDK and when it uses Spark; the emergency exit has its own document,
[SparkExit.md](SparkExit.md). For running a dev build on Spark's regtest, see `.agents/skills/spark-regtest/SKILL.md`.

## Components

- `SparkManager`: the Spark wallet. Owns the SDK's lifecycle, the balances, invoices, sends, deposits and their claims,
  withdrawals, and the exit data backup and import.
- `ChannelFreeLightningRail` (in `LightningService`): the protocol `SparkManager` implements, through which
  `LightningService` routes Lightning payments, invoices and fee estimates that channels cannot handle.
- `SparkSendKey` and `SparkSendAttempts`: each send's idempotency key, derived from the seed, so a retried send is never
  paid twice. Android derives the same keys.
- `SparkSpends`: counts in-flight Spark spends; an emergency exit waits for them to end.
- `SparkTransferFlow`: Transfer to Spending (quote, deposit and claim). `TransferViewModel`: funding sends and Transfer
  to Savings.
- `WalletViewModel`: starts Spark, adds its balance to Spending and sets the Lightning send maximum.
- The emergency exit components are listed in [SparkExit.md](SparkExit.md).

## SDK setup

`SparkManager.connect` builds the SDK from the wallet's mnemonic and passphrase, with its default storage under
`<network>/wallet<N>/spark` in the app's own Application Support folder. The Spark wallet derives its keys on its own path
(`m/8797555'`), so its funds never mix with the LDK node's.

Keep that database out of the `group.bitkit` App Group: iOS kills a suspended app that holds a lock on a file there
(`0xdead10cc`), and the SDK writes from its own sync tasks, which the app can't wrap in background time. Versions up to
3.2.1 kept it there; `SparkStorage` moves it before the SDK connects. A folder there is always the newest: an older
version made it.

`SparkManager.sdkConfig` applies Bitkit's settings over the SDK defaults, on every network:

- Real-time sync server: off.
- LNURL server (`lnurlDomain`), so no Lightning address from Breez: off.
- Default external input parsers: off. Bitkit parses what the user scans itself.
- Maximum deposit claim fee: the network's recommended rate plus 2 sat/vB, so a deposit is not claimed early on its
  own; Transfer to Spending's Instant choice claims early (see below).
- Leaf optimization: on, except during an emergency exit.

Networks:

- Mainnet needs `BREEZ_API_KEY` (see `README.md`); without it the app has no Spark on mainnet. The SDK reads the chain
  from Bitkit's Esplora, `https://api.bitkit.to/electrs`.
- Regtest uses Lightspark's hosted regtest, with `SPARK_CHAIN_SERVICE_URL` when set, or bitkit-docker's local Spark
  stack when a debug build sets `SPARK_LOCAL_CONFIG_B64` and `SPARK_LOCAL_CHAIN_URL` with the local E2E backend.
- Other networks have no Spark: Spending there is channels only.

`SparkManager.readsSavingsChain` says whether Spark reads the same chain as Savings: on mainnet always, on regtest when
Spark reads Bitkit's chain (`SPARK_CHAIN_SERVICE_URL` set), or with the local stack whose Spark and Electrum hosts
match (`Env.sharesLocalSparkChain`). Transfer to Spending
(`canFundFromChain`), a Spark withdrawal to Savings and exit funding from Savings need it, since they move coins between
the two.

## Lifecycle

- `WalletViewModel` starts Spark alongside the node. Spark keeps running while the node stops in background.
- After connecting, `SparkManager` imports any restored exit data, refreshes, and on first run syncs the wallet and its
  activity.
- The SDK's events go to `SparkManager.onSdkEvent`: syncs and deposits refresh the state, payment events record
  activity and reach the node event handlers through `LightningService.emitChannelFreeRailEvent`, and a changed exit
  state marks the `SPARK_EXIT` backup.
- Wiping the wallet closes Spark to new spends, drains exit work, disconnects the SDK and deletes its data and the exit
  files.

## Paying

`LightningService.shouldPayWithRail` decides for each Lightning payment: Spark pays when it is ready, the amount is
known, no usable channel can send it, and Spark's sendable balance covers it. The node pays otherwise. A refused Spark
payment does not fall back to the channels. An amountless invoice with no amount entered stays on the node.

Normal on-chain sends always come from Savings. The only on-chain send from Spark is a Paykit contact payment's
withdrawal route (see Paykit below).

Fees:

- Spark adds a service fee of 0.25% (`ChannelFreeRailFees.serviceFeePpm`), rounded up. The sendable balance is the
  largest amount whose amount plus service fee fits the balance.
- The fee shown before paying comes from the SDK's quote.
- A payment refuses to go out if its fee is above the caller's limit, or by default 1% plus 50 sats, checked on the
  estimate and again on the prepared quote.
- The Lightning send maximum is the larger of the channels' maximum and Spark's sendable balance; one payment never
  splits across the two.

## Receiving

`LightningService` decides where an invoice is created (`receivesOnRail`), when Spark is ready:

- No ready channel: Spark.
- A fixed amount above the ready channels' inbound capacity: Spark.
- No amount: Spark only when inbound capacity is `0`; a Paykit contact invoice goes to Spark below 1,000,000 sats of
  inbound capacity.
- Otherwise the node.

Spark invoices are BOLT11 for whole sats only. Receive's behaviour is in [receive-liquidity.md](receive-liquidity.md).

## Transfer to Spending

Transfer to Spending sends coins from Savings, or a hardware wallet, to Spark's static deposit address, then claims the
deposit into the Spark balance. It needs `SparkManager.canFundFromChain`; otherwise the Transfer Unavailable sheet
shows, which leads to Manual Setup. The on-chain send is marked as a Spark funding.

The user picks the claim speed on the confirm screen (`SparkTransferFlow`):

- Instant (shown as Fast): pays the SDK's provider to credit the deposit before it is mature, up to the fee ceiling the
  user accepted (the fastest rate plus 2 sat/vB for the claim transaction, plus 0.2% of the amount). The app polls for
  an offer for about 5 minutes. A higher offer asks the user again; no offer falls back to waiting.
- Later (shown as Normal): waits for the deposit to mature (3 confirmations) and pays the lower claim fee at the
  half-hour rate.

A deposit at or below the Instant fee ceiling is refused. The on-chain send uses the fast rate and refuses if its fee
rose since the quote. A sent deposit is kept for 14 days so its claim resumes after a relaunch.

## Transfer to Savings

Transfer to Savings closes channels and withdraws the Spark balance in one flow. A wallet with only Spark skips the
availability screen. On the advanced screen the user picks which channels and whether the Spark balance go
(`SavingsSparkToggle`); all are selected by default.

- The Spark withdrawal sends the whole balance to a Savings address with the fee taken from it, at the medium rate. A
  balance too small for the fee is refused, and a fee rise since the confirm screen needs another swipe. It runs before
  the channel closes, a Spark failure does not stop them, and on regtest it needs `readsSavingsChain`.
- Channels close cooperatively; a close that keeps failing offers the Force Transfer sheet.

## Paykit

Contact payments go through bitkit-core's Paykit router (`PaykitRouteService`), from the source the user selected:

- From Savings, the router sees only the contact's on-chain endpoints and pays one directly or not at all; it never
  uses Spark.
- From Spending, the router sees the Lightning balance only, so it pays a Lightning endpoint directly and no on-chain
  endpoint. Spark's balance counts as Lightning balance, so a Lightning endpoint is paid from Spark or channels by the
  rule above.
- When Spending pays nothing directly and the contact published an on-chain endpoint, the app quotes a Spark
  withdrawal route (`SparkManager.withdrawalRouteLeg`: the amount plus Spark's fee plus the on-chain broadcast fee) and
  asks the router again, even when Savings could have paid that endpoint directly. Paying it withdraws from Spark to
  the contact's address.
- Only one contact withdrawal can be pending at a time.

## Activity and notifications

Spark Lightning payments are ordinary Lightning activity rows. The notification service extension does not handle
Spark: it only acknowledges wake pushes and never starts a wallet.

## Backup and restore

The `SPARK_EXIT` backup category holds the SDK's unilateral exit state (`SparkExitBackupV1`), which can reach several
MB. It lets a restored wallet run an emergency exit without the Spark operators.

- It is marked for upload when Spark connects and when the SDK reports a changed exit state. Nothing is uploaded while
  Spark is disconnected or an exit runs.
- Restore checks the network, stages the data in `spark-exit-restore.json` and imports it once Spark connects; uploads
  wait until the staged data is read.
- Data Spark cannot import is uploaded under `SPARK_EXIT_REJECTED_<hash>` (the same key as Android) and kept.

The exit record itself is not backed up; see [SparkExit.md](SparkExit.md).
