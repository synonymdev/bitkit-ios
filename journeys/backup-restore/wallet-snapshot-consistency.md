# Wallet snapshot consistency

Use an isolated test wallet and backup destination. Controlled capture/upload
gates and inspection of stored backup envelopes are not journey Capabilities;
these checks require a dedicated fault-injection fixture. Do not inject into a
funded personal wallet or shorten payment safety waits.

1. Queue a wallet backup behind a wallet change, then release the change.
   Verify the captured wallet state includes it and a consistent snapshot uploads.
2. Hold snapshot capture after the wallet state is read, change wallet state, and
   release capture. Verify the discarded snapshot never uploads and a fresh,
   consistent capture succeeds when activity settles.
3. Keep changing state through each capture attempt. Verify no mixed snapshot
   uploads, the wallet remains pending backup, and automatic backup succeeds
   after the fixture becomes quiet without requiring another state change.
4. Change state during a held upload. Verify completion does not mark the newer
   state backed up, and the subsequent upload contains that state.
5. Cancel capture or replace the identity while capture/retry is held. Verify no
   mixed-identity snapshot uploads. Verify capture and upload failures still fail
   without being reported as successful backups.
6. Restore a successful captured envelope into an isolated fixture. Verify its
   wallet state matches the wallet's at capture. Do not broadcast a payment as part
   of this check.

On iOS, place fixture gates at `BackupService` wallet capture/upload. Include the
`WalletBackupRestoreGate` pending-restore check. Use a dedicated
simulator through XcodeBuildMCP; do not reset or reuse another test's simulator.
Also repeat the held-upload check for settings, widgets, activity and metadata
backups, including a scheduled backup overlapping a manual upload.
Each category must upload its pending changes after release without another
mutation. A genuine capture/upload failure must not enter an automatic retry loop.

Record the tested commit, gate locations, attempts and upload counts, and the
restored state. Unit coverage does not establish a device pass or a maximum
backup delay during sustained activity.
