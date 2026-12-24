# Backup and restore

- `connection-recovery.xml`: restricted Electrum/RGS repair retains required restore gates. iOS restores before node startup; Electrum Save validates syntax and startup checks connectivity. Full authenticated journey not yet executed.
- `restored-on-another-phone.xml`: a wallet restored on a second phone pauses requests, subscriptions and automatic payments on the first one until its user taps Use This Phone. Identifiers `WalletPaused` and `WalletPausedUseThisPhone`. Not yet executed.
