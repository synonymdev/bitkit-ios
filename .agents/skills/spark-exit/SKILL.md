---
name: spark-exit
description: >
  This skill should be used when debugging a Spark emergency exit (force transfer) on an iOS simulator: reading the
  exit record, its phase and step states, broadcast results, fee funding and background work from storage and logs,
  without reading the state machine. Triggers: "spark exit stuck", "emergency exit", "force transfer",
  "spark-exit.json", "exit not moving", "exit needs funding".
---

# Inspect a Spark emergency exit

How the exit works is in `Docs/SparkExit.md`. This skill reads what a running or finished exit did. The app keeps its
files in the `group.bitkit` App Group; `<network>` is `regtest` or `bitcoin`.

## 1. The record

```bash
GROUP="$(xcrun simctl get_app_container booted to.bitkit group.bitkit)"
jq 'del(.exitStateSnapshot, (.. | objects | .tx_hex, .cpfp_tx_hex, .txHex))' "$GROUP/<network>/wallet<N>/spark-exit.json"
```

`wallet<N>` is the wallet index (`wallet0` for most wallets). The record holds the exit's signed transactions and the
SDK's exit data; the `jq` filter drops those fields. Error text a chain host returned (`broadcastLog[].lastOutcome`,
`leftoverSweep.rejection`) stays and can quote a submitted transaction, so read it before sharing the output. Print the
raw record only when a step's transaction itself is needed.

Read in this order:

- `phase`, tagged by its name: `awaitingFunding` or `needsFunding` with `requiredSats`, `running`, `done`, or `failed`
  with its reason.
- `funding`: the funding address and the confirmed coins adopted from it; `fundingPaymentTxid` holds the Savings
  payment that funded it, if any.
- `generation` and `recovery`: the current build. `recovery` holds the SDK's signed transactions per leaf in the SDK's
  JSON shape, the same as Android's record.
- `broadcastLog`: one entry per transaction of the current generation, with its attempts, rejections and last outcome.
- Rebuild state: `isRebuilding` and the stall count (3 means it stopped rebuilding and shows "not moving").
- Leaves: the exited leaves, those left behind or waiting, and the lost ones.
- After the end: the leftover sweep of unused fee funding back to Savings.

Next to it, `spark-exit-lost-leaves.json`, `spark-exit-earlier-addresses.json` and `spark-exit-restore.json` (exit
data staged by a restore). A `spark-exit.unreadable-*.json` copy means the record could not be decoded: it was set
aside, and salvaged to rebuild from chain when enough of it could be read (otherwise no exit record is loaded).

## 2. The chain

Check a `broadcastLog` txid on the exit's read host: `https://api.bitkit.to/electrs` on mainnet, the configured Spark
chain service or Spark's hosted regtest mempool (`https://regtest-mempool.us-west-2.sparkinfra.net/api`) on regtest.

```bash
curl -s https://api.bitkit.to/electrs/tx/<txid>/status
curl -s https://api.bitkit.to/electrs/blocks/tip/height
```

A step waiting for its timelock is not broadcast until it matures; that is normal for days to weeks. On regtest, mine
the blocks: `./spark mine` on the local stack (see `.agents/skills/spark-regtest/SKILL.md`).

## 3. The logs

```bash
ls -t "$GROUP/logs/" | head -3
grep -h 'Spark exit\|SparkExit' "$GROUP/logs/<newest>.log"
```

Contexts: `SparkExitManager`, `SparkExitDriver`, `SparkExitBackgroundRun`, `SparkManager`. The lines that tell the
story:

- `Started Spark exit of <sats> sats over <n> leaves`.
- `Spark exit broadcast <kind> <txid>: <outcome>`: accepted, retry later, not mature, inputs missing or rejected.
- `Spark exit … rebuilding generation <n>` and the lines about leaves claimed by an older state.
- `Rebuilding the Spark exit from the chain, its record could not be read`.
- `Spark exit background run: connected=… phase=…`: a background task ran, with or without the SDK.

## 4. Background work and reminders

The background tasks are `to.bitkit.spark-exit` (refresh) and `to.bitkit.spark-exit.processing`. iOS decides when they
run; a simulator rarely runs them on its own. The UserDefaults keys `sparkExitReminders`, `sparkExitWalletIndex` and
`sparkExitLastBackgroundRun` show the scheduled reminders and the last background run:

```bash
xcrun simctl spawn booted defaults read to.bitkit sparkExitLastBackgroundRun
```

## Common states

- Stuck in `awaitingFunding`: nothing reached the funding address, or the Savings payment was refused.
- `running` with steps waiting for their timelock: mine on regtest, wait on mainnet.
- Repeated rejections for one txid: after 3 the driver rebuilds; after 3 rebuilds that move nothing, it stops.
- `failed` with "Claimed by an older state": every leaf's refund input was spent by an older state.
