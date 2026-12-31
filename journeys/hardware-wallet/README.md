# Hardware wallet journeys

Cover pairing a Trezor, the home tile and detail screen, the Hardware Wallets settings surface,
passphrase (hidden) wallets, wallet-scoped activity, and the watch-only Transfer To Spending flow,
which pays the Spark deposit address from the device. It needs Spark connected on a regtest build launched with
`SPARK_CHAIN_SERVICE_URL` set to the regtest's Esplora URL; otherwise it shows the Transfer Unavailable sheet.

## Transport: Bridge, not USB

iOS cannot do WebUSB, and `Docs/AI_DEVICE_TESTS.md` explains the consequence: the Trezor User Env
emulator is reached through **Trezor Bridge on the host**, and the simulator talks to that localhost
endpoint. `Bitkit/Services/Trezor/` carries both `TrezorBridgeTransport` and `TrezorBLEManager`;
these journeys drive the Bridge path.

`usb-reconnect.xml` therefore has no iOS counterpart and is replaced by `reconnect.xml`, which
exercises the same disconnect-indicator and reconnect chain through the dev Trezor screen instead of
an injected `USB_DEVICE_ATTACHED` intent.

## Setup

Start the emulator stack from a sibling `bitkit-docker` checkout on `main`:

```bash
cd /path/to/bitkit-docker
docker compose up -d
./scripts/trezor-emulator start
```

For the passphrase journeys, start it with passphrase protection instead:

```bash
TREZOR_PASSPHRASE_PROTECTION=true ./scripts/trezor-emulator start
```

Then build and run with the Bridge settings, each passed as its own `--extra-args`:

```bash
xcodebuildmcp simulator build-and-run \
  --extra-args "SWIFT_ACTIVE_COMPILATION_CONDITIONS=\$(inherited) E2E_BUILD" \
  --extra-args TREZOR_BRIDGE=true \
  --extra-args TREZOR_BRIDGE_URL=http://127.0.0.1:21325
```

Use the address the simulator reaches the emulator at in `TREZOR_BRIDGE_URL` when it is not
`127.0.0.1`. Do not add the `TEST_TREZOR_EMU` compilation condition that `Docs/AI_DEVICE_TESTS.md`
passes for the UI test suite: it replaces the wallet with the Trezor test dashboard, so no
journey that starts on the wallet home screen can run.

## Order

Several journeys mutate pairing state. Run them in this order, or re-pair between runs:

1. `connect-home-tile.xml` — pairs the emulator; every other journey assumes it ran.
2. `settings-hardware-wallets.xml`, `connect-flow.xml`, `suggestion-intro-sheet.xml` — each forgets
   and re-pairs the device, ending paired.
3. `activity-blue-icons.xml`, `activity-detail-hw-tags.xml`, `transfer-to-spending*.xml`, `reconnect.xml`,
   `send-onchain.xml`, `scan-onchain-amount-over-spendable.xml`, `send-rejects-lightning.xml`,
   `send-code-paid-over-lightning.xml`.
4. `passphrase-pairing.xml` → `passphrase-duplicate.xml` → `passphrase-transfer-to-spending.xml` →
   `receive-passphrase-verification.xml` → `passphrase-settings-remove.xml`.
5. `detail-overview.xml` **last** — its final step forgets the device.

## Approving prompts on the emulator

The device blocks until each prompt is acknowledged, once per address type for a passphrase session:

```bash
../bitkit-docker/scripts/trezor-emulator send-json '{"type":"emulator-press-yes","id":1}'
```

The isolated `trezor-emulator` profile of `bitkit-docker` takes the same command through its own
container (`docker compose --profile trezor-emulator exec -T trezor-emulator
/trezor-user-env/.venv/bin/python3 /opt/bitkit-trezor/trezor-controller.py send-json
'{"type":"emulator-press-yes"}'`), which is how a stack that cannot use the host helper presses Yes.

`send-onchain.xml` spends from the emulator's account, so it needs funds beyond what the transfer
journeys leave; fund the account's receive address again from the regtest node before it, and send
to an address of that node.

`send-code-paid-over-lightning.xml` enters a code with an address and an invoice already paid over
Lightning in the hardware wallet's own Send: the Already Paid dialog, back to an empty address, and
another code goes to the review. It pays the first invoice from Spending and stops before the
hardware wallet pays anything.

## Checking for passphrase leaks

Unlike the notification extension, the app writes its logs as **files in the app group container**,
not to `os_log`. Resolve the container and grep it:

```bash
GROUP=$(xcrun simctl get_app_container "$UDID" to.bitkit groups | awk '{print $2}')
[ -d "$GROUP" ] || { echo "LEAK_CHECK_INVALID: container not found"; exit 1; }
grep -rl "bitkit-hidden" "$GROUP"; s=$?
case $s in 1) echo NO_PASSPHRASE_LEAK;; 0) echo "LEAK FOUND";; *) echo "LEAK_CHECK_INVALID: grep exit $s";; esac
```

`grep ... || echo NO_PASSPHRASE_LEAK` — the form the Android journeys use — prints the clean result
for *every* nonzero status, so a missing container or an unresolved simulator passes the security
check without scanning anything. Only exit status 1 means "no match"; resolve `$UDID` explicitly
rather than relying on `booted`.

## Verified on simulator

Walked as far as a simulator allows, against a wallet with two Trezor identities already paired:

- **The simulator has no Bluetooth LE.** Tapping Continue on the connect intro raises a
  "Bluetooth Unsupported — This device does not support Bluetooth Low Energy" dialog and the flow
  never reaches the Searching step. Every journey that pairs, re-pairs or reconnects therefore needs
  the Bridge build above (`TREZOR_BRIDGE=true`) or a physical device. The read-only journeys —
  detail overview, activity, settings listing — run fine on a plain simulator build.
- **iOS settings has no "Payments" section.** The Hardware Wallets row sits in a flat list under the
  General tab (id `Tab-general`); the Android journeys' "scroll to Payments" step has been rewritten
  to scroll to the row itself.
- **The intro headline renders uppercase** ("ADD YOUR HARDWARE WALLET"), unlike Android's sentence
  case, so assert accordingly or match case-insensitively.
- Row identifiers are inconsistent in the app and this is not a typo in the journeys:
  `HardwareWalletRowName<id>` has **no** separator, while `HardwareWalletRowDelete_<id>` and
  `HardwareWalletRow_<id>` use an underscore. The `<id>` is the full `trezor:<hex>` device id.
- Confirmed resolving without the emulator: `HardwareWalletsSettings`, `HardwareWalletsScreen`,
  `AddHardwareWallet`, `HardwareWalletIntroScreen`/`Continue`/`Cancel`, `HardwareWalletScreen`,
  `HardwareTransferToSpending`, `HardwareTransferAmount` and its Available/25%/MAX/Continue controls,
  and the number pad keys.

## Identifiers used
- Dev Trezor screen: `TrezorScanButton`, `TrezorDevice-bridge`, `TrezorKnownDeviceConnect-bridge`,
  `TrezorForgetDevice-bridge`, `TrezorDisconnectButton`, `TrezorSection-DeviceInfo`.
- Connect sheet: `HardwareWalletIntroScreen`/`HardwareWalletIntroContinue`/`HardwareWalletIntroCancel`,
  `HardwareWalletSearchingScreen`/`HardwareWalletSearchingCancel`,
  `HardwareWalletFoundScreen`/`HardwareWalletFoundConnect`/`HardwareWalletFoundCancel`,
  `HardwareWalletPairedScreen`/`HardwareWalletPairedFinish`/`HardwareWalletPairedPassphrase`,
  `HardwareWalletLabelInput`, `HardwareWalletPairCodeScreen`.
- Passphrase: `HardwareWalletPassphraseScreen`/`HardwareWalletPassphraseInput`/
  `HardwareWalletPassphraseContinue`/`HardwareWalletPassphraseBack`,
  `HardwareWalletPassphrasePairedScreen`, `HwPassphraseError`.
- Settings: `HardwareWalletsSettings`, `HardwareWalletsScreen`, `AddHardwareWallet`,
  `HardwareWalletRow_<id>`, `HardwareWalletRowName<id>`, `HardwareWalletRowDelete_<id>`,
  `RenameHardwareWalletInput`, `RenameHardwareWalletSave`.
- Home and detail: tile `ActivityHardware`, screen `HardwareWalletScreen`, `RemoveHardwareWallet`,
  `RemoveHwWalletDialog`, `HwRemoveKeepBackupToggle`.
- Transfer: `HardwareTransferToSpending`, `HardwareTransferAmount`,
  `HardwareTransferAmountAvailable`/`Quarter`/`Max`/`Continue`/`Retry`,
  over-max toast `HardwareTransferAmountExceededToast`, `HardwareTransferSign`,
  Spark deposit address `SpendingConfirmAddress`, speed rows `SpendingConfirmInstant`/`SpendingConfirmLater`,
  `HardwareTransferOpenTrezorConnect`, `HardwareTransferSigned`,
  `HwTransferPassphraseSheet`/`Input`/`Continue`/`Cancel`.
- Activity: `ActivityShowAll` (home only). Rows use **two different schemes** — `ActivityShort-<index>`
  in the home recent list, `Activity-<index>` in All Activity and on the hardware wallet screen.
  Tabs `Tab-all`/`Tab-sent`/`Tab-received`/`Tab-other`,
  Tag button `ActivityTag` (labelled "Tag"), tag field `TagInput`, submit `ActivityTagsSubmit`,
  detail chip list `ActivityTags` (only rendered once a tag exists), All Activity tag filter
  `TagsPrompt` (not `ActivityTags` — that one is detail-screen only), explorer `ActivityTxDetails`.

## Broadcast faults

Broadcast faults on an ordinary send are not a journey capability; the manual recipe is [broadcast-unknown-retry.md](broadcast-unknown-retry.md).

## Blockstream Jade

`jade-connect-sign.xml` drives the Jade flows (Found with the PIN hint, Paired, receive-address
verification, Sign With Jade) against the Jade emulator from `bitkit-docker`: official 1.0.41
firmware under QEMU, seeded with `all all ... all`, locked behind a PIN, serial over TCP on port
30121. The firmware enters its PIN and confirms every prompt itself, so nothing is pressed on the
device. A simulator has no Bluetooth LE, so this is the only way to run the Jade flows there.

```bash
../bitkit-docker/scripts/jade-emulator start
```

Launch the debug app with `-JADE_EMULATOR true` (and `-JADE_EMULATOR_URL host:port` when the
simulator does not reach it at `127.0.0.1:30121`). The scan then lists only the emulator, and the
home tile reads "Connected via Bluetooth", the only transport badge iOS has.

The seed is the Trezor emulator's, so the Jade sees the same regtest history and funds. Each
`start` wipes the device back to that seed and PIN. Bluetooth still needs a physical Jade; unit tests
(`JadeManagerTests.swift`, `JadeTransportTests.swift`, `JadeBLELinkStateTests.swift`,
`HwWalletManagerVendorTests.swift`, `HwConnectViewModelTests.swift`, `HwFundingSignerTests.swift`,
`HwEngagedSessionTests.swift`) cover the rest.

The error journeys start the emulator in another state first: `jade-uninitialized.xml`
(`JADE_MNEMONIC=`), `jade-wrong-pin.xml` (`JADE_MODE=interactive`, where the device shows its
own PIN pad and `./scripts/jade-emulator pin` types on it) and `jade-network-mismatch.xml`
(`JADE_NETWORK=mainnet`), and `jade-device-locked.xml` logs the interactive device out after
pairing: Sign With Jade shows the Jade busy message until synonymdev/bitkit-ios#1517, then Verify on Device
asks for the PIN on the device again and retries; `jade-psbt-too-large.xml` needs the app on the bitkit-docker Electrum and about 200 small
inputs on the Jade. `jade-sign-on-device.xml` declines and then approves a payment on the interactive
device's own screens. `jade-wallet-mismatch.xml` restarts the emulator with another seed after pairing. `jade-passphrase.xml` starts it with `JADE_PASSPHRASE=always` and pairs the wallet a passphrase typed on the device opens (`./scripts/jade-emulator passphrase`). `jade-qr-mode.xml` adds the interactive device in QR mode instead (QR PIN unlock, add by xpub QR code, receive address checked on the Jade, send signed by QR codes): the app reads the Jade's QR codes through "Enter QRCode String" and the Jade's camera reads the app's from the emulator's web display. The bitkit-docker `docs/jade-emulator.md` lists the modes and recipes.

While a Jade waits for its PIN, the Found step shows `HwFoundUnlockHint`. The receive tab of a hardware
wallet is labelled with its vendor: a Trezor wallet keeps `Tab-trezor` and a Jade reads `Tab-jade`.
