# Spark emergency exit

The emergency exit (a unilateral exit; the UI calls it a force transfer) moves the Spark balance to Savings on chain
without the Spark operators' help. The SDK prepares and signs the exit transactions; the app funds their fees,
broadcasts them, follows them to confirmation, and sweeps what is left of the fee funding back to Savings. An exit can
take up to about 4 weeks because of the timelocks. For the Spark basics see [Spark.md](Spark.md);
`.agents/skills/spark-exit/SKILL.md` shows how to read a running exit's state.

## Components

Under `Bitkit/Services/SparkExit/` unless noted:

- `SparkExitManager` (`Bitkit/Managers/`): starts, funds, cancels and fee-bumps an exit, loads and saves its record,
  ticks it in the foreground, and schedules its reminders and background tasks.
- `SparkExitDriver`: one tick of the state machine: build, broadcast, check, rebuild and sweep.
- `SparkExitRecord`, `SparkExitStore`, `SparkExitRecordCoder`, `SparkExitLostLeafStore`: the exit record, saved as JSON.
- `EsploraSparkExitChain` (`SparkExitBroadcaster.swift`): chain reads and broadcasts.
- `SparkExitFundingKey`, `SparkExitMath`, `SparkExitFundingIndexes` (`SparkExitFunding.swift`), `SparkExitFundingRelease`,
  `SparkExitLeftoverSweep` (`SparkExitSweep.swift`), `SparkExitEarlierAddressStore`: the funding key and fee math, when
  funding is let go, the leftover sweep, and earlier funding addresses to keep watching.
- `SparkExitBackgroundRun`: the background run.
- Screens: `Bitkit/Views/Settings/Advanced/SparkExitViews.swift` (intro, quote, funding, pay, confirm, progress and fee
  bump), opened from the Spark row in Settings › Advanced › Spending Balance.

## Starting and funding

The quote prices every leaf of the balance at the SDK's fastest fee rate (at least 1 sat/vB), to a Savings address.
Exit transactions pay their fees through CPFP children funded from a dedicated address on its own key (BIP84 account
7797, which no other Bitkit wallet uses, so no other wallet spends it). The user pays that address from Savings, which needs
`SparkManager.readsSavingsChain`, or from any other wallet; funding counts after 1 confirmation. Starting an exit
creates a `SPARK_EXIT` transfer, settled when the exit ends or is cancelled.

An exit can be cancelled only before it is built and while nothing was funded or seen at the funding address. If
coins reached the address by the time of the cancel, the exit ends as cancelled and they are swept back to Savings.
Otherwise the record is deleted and the address stays watched for 28 days; a later payment to it is not swept
automatically.

## State machine

The record's phase is one of:

- `awaitingFunding`: waiting for the fee funding.
- `running`: transactions are built and being broadcast.
- `needsFunding`: the SDK needs more fee funding (after fees rose, or for a rebuild).
- `done`: every step confirmed.
- `failed`: cancelled, claimed by an older state, no leaf could be exited, or nothing left to recover.

Each tick, by phase:

- Waiting for funding: once enough funding is confirmed and the SDK is connected, the driver builds the exit: the SDK
  prepares the leaves and signs the transactions with their CPFP children. Too little funding moves it to
  `needsFunding`.
- Running: the driver asks the SDK to check the exit. Valid broadcasts the ready steps; Done ends the exit; Redo
  rebuilds it.
- Done or failed: the driver watches for late payments and sweeps leftover funding back to Savings.

Each step's status comes from the SDK: confirmed, ready, waiting for dependencies, waiting for its timelock, or
unverified. A ready step is broadcast on every tick until a host accepts it, then again every 10 minutes until
it confirms. The timelocks come from the SDK;
the app adds none.

## Broadcast and read hosts

- Mainnet reads only Bitkit's Esplora, `https://api.bitkit.to/electrs`. It broadcasts there first (packages on
  `/txs/package`), then through `https://mempool.space/api` and `https://blockstream.info/api`.
- Regtest reads and broadcasts on one host: the configured Spark chain service (the local stack's included), else
  Spark's hosted regtest mempool.
- A transaction with a CPFP child goes out as a two-transaction package; a lone one as a plain `/tx`.

## Rebuild rules

The driver rebuilds when the SDK's check returns Redo, when a step was rejected 3 times or its fee chain failed 3 times,
when a step stays unverified, or for a fee bump. Most builds wait 10 minutes after the last one (`isRebuildDue`).
Some skip that wait: a funded fee bump, a leaf found lost or left behind, and a build once confirmed funding arrives.
A step that stays unverified, or a pending fee bump that keeps the current generation, retries at most once per block. A rebuild starts a new
generation, and the record is saved as rebuilding first, so an older generation is never sent again. A leaf whose
refund input is spent in two Redo rebuilds in a row is lost (claimed by an older state) and dropped; if every leaf is
lost, the exit fails. After 3 rebuilds that move nothing, the exit tells the user it is not moving. Leaves the SDK
cannot exit yet are retried with a growing wait (6 blocks, doubling to 144) and let go after about a week.

## Without the SDK

The foreground tick, every 60 seconds while the app is active, tries to reconnect Spark for 20 seconds first. Without
it, the driver still confirms steps from the chain, broadcasts stored steps whose parents confirmed and whose timelock
matured, finishes the exit once every step confirmed, and sweeps the leftover with the funding key. It cannot take
funding, build, rebuild or price a fee bump. Background tasks (`to.bitkit.spark-exit` and
`to.bitkit.spark-exit.processing`) run the same pass without the SDK first, then connect Spark and tick again.
Reminders warn when funding is still missing and before a timelock's deadline.

## What the UI blocks

`SparkManager.detachForExit` takes Spark off Lightning, so the app makes no Lightning payments and no invoices. During
an exit:

- Spark sends and withdrawals are refused (`SparkSpends`), and the send sheet never offers Spark.
- The exiting leaves leave Spending (only Spark funds outside the exit stay), and Transfer to Savings sees no Spark
  balance.
- Leaf optimization is off, and the `SPARK_EXIT` backup uploads nothing.

## Storage

Under `<network>/wallet<N>/` in the `group.bitkit` App Group:

- `spark-exit.json`: the exit record. Its `recovery` field uses the SDK's JSON shape, the same as Android's record. An
  unreadable record is copied aside as `spark-exit.unreadable-<epoch>.json` and salvaged to rebuild from chain when
  its network, leaves and funding can be read and the exit had not ended; otherwise the record is moved aside and no
  exit is loaded.
- `spark-exit-lost-leaves.json`, `spark-exit-earlier-addresses.json` and `spark-exit-restore.json` (staged exit data
  from a restore).

The record is not backed up: a restored wallet rebuilds an exit from the `SPARK_EXIT` exit state. The earlier addresses
travel in the metadata backup.
