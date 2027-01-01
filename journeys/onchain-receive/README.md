# Onchain receive journeys

These journeys cover the received sheet for onchain deposits (issue #455, Android #797). Ported from
`bitkit-android/journeys/onchain-receive` with synonymdev/bitkit-ios#588.

The on-chain wallet of bitkit-core stores an event when a sync finds a transaction in the mempool and
another when it confirms. A transaction that is mined before any sync sees it in the mempool has only
the confirmed event. `OnchainEventPump` applies the events to the activities and decides once per
payment whether the user is told. The activity's stored seen time is the record of that, so a payment
shows one sheet whichever event comes first, also across launches.

A payment first seen as confirmed is told only when its block time is within one hour of the device
clock (`OnchainEventRules.maxConfirmedAge`, matching Android's `MAX_CONFIRMED_ONLY_AGE`). What the
first sync and a full scan find is marked as history and stays silent, unless it pays the address the
app showed last. A restored wallet runs one full scan, which logs `Ran full scan with stop gap`, so a
payment from before the restore never shows a sheet (Android #1342) while new deposits do.
The restore journey needs a throwaway simulator, since it uninstalls the app
and restores a public test seed; the rest is covered by `OnchainEventPumpTests`.

## Adapted from Android

- `confirmed-only-background-notification.xml` is not ported. It covers the
  `LightningNodeService` foreground service of Android up to its node removal, which posts a "Payment
  Received" notification while the app is in the background. iOS has no such service and the
  notification extension only acknowledges wake pushes without opening the wallet, so there is no iOS
  path to drive.
- `mempool-then-confirmed-single-sheet.xml` drops the final "no Payment Received notification" check
  for the same reason.
- Android skips confirmed-only receives while a backup restore runs; on iOS the wallet stays closed until
  the backup restore ended, and marks what it then finds as history.

## Preconditions

- Onboarded regtest wallet with synced Savings, built with `E2E_BUILD` against the local
  `bitkit-docker` stack (see the suite-wide [README](../README.md#backend-preconditions)). Fund and
  mine with the `lsp` helper from the sibling Android checkout.
- Wallet sync runs every 10s. For the confirmed-only journey, run the deposit and the mine in one
  shell command. A receive that is not Confirmed when the sheet shows means that the sync saw the
  mempool first and the run tested the other path.
- The app writes its log to the app group, not `os_log`: `logs/bitkit_*.log` under
  `xcrun simctl get_app_container booted to.bitkit group.bitkit`. It has no line per payment
  and names no transaction ID.
