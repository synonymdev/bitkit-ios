# Journeys

A journey is an XML-specified walkthrough of app behaviour, evaluated by an agent driving a running
simulator. They are developer-assistance specs: they give an agent a reliable route through a flow so
it can reproduce a bug, check a change by hand, or show you what a screen does today.

Most suites are ported from [`bitkit-android/journeys`](https://github.com/synonymdev/bitkit-android/tree/main/journeys)
and deliberately keep the same file names, journey names and `<action>` prose so the two platforms
stay diffable. Only the platform mechanics differ — `adb` becomes `xcodebuildmcp`, and Android
`testTag`s become iOS `accessibilityIdentifier`s (the vocabulary is shared; see [Identifiers](#identifiers)).

**Journeys are the QA contract for a PR.** A PR with a user-visible change adds or updates the
journeys that prove it and lists them in its body, and reviewers drive the listed journeys on a
device instead of reading a prose walkthrough.

A journey that no longer matches the app is most likely **stale**, not evidence of a bug. The corpus
is new on iOS and has not been run end to end, so when the two disagree the first assumption should be
that the spec drifted. Say what you found, update the journey, and only escalate when you have
separately confirmed the app is wrong.

## Format

```xml
<journey name="short lowercase name">
  <description>What this proves, and the preconditions needed to prove it.</description>
  <actions>
    <action>Tap the Savings balance card on the home screen</action>
    <action>Verify the savings wallet screen (id "TransferToSpending") is visible</action>
  </actions>
</journey>
```

- Evaluate `<action>` elements in order, and report each one. An action that does not hold is worth
  reporting as-is — it may be a stale step as easily as a real problem.
- An action beginning with "check" or "verify" is an expectation about the **current** screen —
  inspect it, do not scroll or interact to satisfy it.
- An action that specifies several interactions is split into sub-actions and evaluated individually.
- If an interaction cannot be performed as written, say so and stop rather than improvising a route
  around it — the point is to find out where the written route stopped matching the app.
- If the app crashes, exits or freezes, evaluation stops there. That one *is* worth escalating.

## Running a journey

Drive the simulator with the XcodeBuildMCP CLI (see the Agent CLI section in `AGENTS.md`):

```bash
xcodebuildmcp simulator build-and-run                 # build, install, launch, capture logs
xcodebuildmcp simulator snapshot-ui                   # semantic snapshot with elementRef targets
xcodebuildmcp ui-automation tap --element-ref e12     # tap one ref from the latest snapshot
xcodebuildmcp ui-automation type-text --element-ref e8 --text "..."
xcodebuildmcp ui-automation wait-for-ui --predicate textContains --text "Manual Setup Required"
xcodebuildmcp ui-automation wait-for-ui --identifier TransferUnavailable --predicate exists
xcodebuildmcp simulator screenshot                    # only when a snapshot cannot settle a question
```

Assert on identifiers rather than copy where one exists — `--identifier X --predicate exists` fails
fast on a typo, while a text predicate silently depends on the current translation. Note the flag
shape: `--predicate textContains --text "..."`, not `--text-contains`.

Refresh the snapshot after navigation, scrolling, sheet changes, or any obvious layout change —
`elementRef`s from a stale snapshot are not reusable.

**Some controls and containers never appear as snapshot targets.** Anything built on `.onTapGesture`
rather than a `Button` — the All Activity tag filter (`TagsPrompt`) is one — or exposed with
`.accessibilityElement(children: .contain)` can resolve by identifier while remaining absent from the
target list. If an element the journey names is missing from `snapshot-ui`, check it with
`--identifier X --predicate exists` before concluding it is gone. `wait-for-ui` requires the complete
identifier and does not support prefix matching.

**Tab identifiers do not follow the app language.** `SegmentedControl` derives its identifier from the
tab's English name, so `Tab-all` stays `Tab-all` when the app runs in Spanish. A tab given an explicit
label keeps it, so a hardware wallet tab is `Tab-trezor` or `Tab-jade` in every language.

Prefer `snapshot-ui` over screenshots: it names elements by their accessibility identifier, which is
what the journeys assert on, and it avoids the image-size limits the Android runner has to work around.

## Backend preconditions

The `UsdtWalletUITests` XCTest suite uses unavailable loopback endpoints by default. To run its
optional funded fork case, explicitly pass `BITKIT_TEST_USDT_RPC_URL` and
`BITKIT_TEST_USDT_BUNDLER_URL` in the test runner environment for an isolated, disposable
`bitkit-core/tests/usdt-fork` fixture. Set `BITKIT_TEST_USDT_OFFLINE_RPC_URL` to an unavailable
endpoint for its offline check. Confirm fixture ownership before running; the test funds its wallet.

In a build with USDT configured, resolve the introductory USDT sheet by enabling or declining it before starting an unrelated journey. The choice persists; a fresh undecided wallet can show the sheet after Home appears. USDT journeys state whether they require opt-in.

Most journeys need regtest and a reachable LSP. Start the stack from a sibling `bitkit-docker`
checkout on `main` (same stack `Docs/AI_DEVICE_TESTS.md` uses):

```bash
cd /path/to/bitkit-docker
docker compose up -d
```

Build the app with the E2E compilation condition so it targets the local backend:

```bash
xcodebuildmcp simulator build-and-run \
  --extra-args "SWIFT_ACTIVE_COMPILATION_CONDITIONS=\$(inherited) E2E_BUILD"
```

Fund a wallet before any amount journey — with a zero balance the caps fall back to the global
maximum and the journeys pass for the wrong reason:

```bash
../bitkit-android/lsp POST /regtest/chain/deposit '{"address":"<savings addr>","amountSat":100000}'
../bitkit-android/lsp POST /regtest/chain/mine '{"count":3}'
```

`deposit` prints the funding txid; **`mine` prints nothing on success** and signals only through its
exit status, so an empty response there is not a failure. Give the wallet ~20s to sync before
reading the balance.

Staging's `/regtest/*` routes need basic auth. Export `BLOCKTANK_REGTEST_AUTH=user:password` for the
`lsp` helper.

**The `lsp` helper is borrowed from the sibling Android checkout.** It is the `blocktank-api` plugin's
script, and there is no iOS copy yet — #694 tracks porting it. The relative path assumes
`bitkit-android` is cloned next to this repo, which is the usual layout here; the hardware-wallet
journeys already reach for `../bitkit-docker` the same way. If you do not have that clone, fund the
wallet however you normally do against regtest and skip the helper.

### USDT full-balance errors

`usdt-payment-links-and-scans.xml` accepts either the insufficient-balance message or the paymaster
fee-collection message when the entire balance is entered manually. Either error can occur on
either platform; the failing validation determines the message.
Both must keep payment review closed and allow the user to reduce the amount.

### USDT Receive swipe hit area

`receive/usdt-receive-swipe-tabs.xml` keeps the shared seven QR swipe/copy steps and adds two iOS
checks for the flexible blank band above Network on a tall phone. Android already attaches the
USDT swipe gesture to a full-height column; the extra iOS steps guard its spacer hit area.

## Identifiers

iOS uses `accessibilityIdentifier`; Android uses Compose `testTag`. The vocabulary is shared, so a
journey usually names the same string on both platforms. Where a container needs to be queryable,
iOS pairs the identifier with `.accessibilityElement(children: .contain)`.

### On-chain payment safety adaptations

The shared names and action prose in `send/onchain-original-payment-retry.xml` and
`send/onchain-accepted-result.xml` follow Android.
Their descriptions record extra iOS manual checks and necessary platform mechanics:

| Journey | iOS adaptation |
| --- | --- |
| Original payment retry | Max retains its original rate; custom fees use `getFeeLimits()`. Additional channel funding, payer/wallet race and backup checks are in the description. |
| `send/prepared-fee-recovery.md` | Same four manual fault cases and file on both platforms; the recipe records original-send versus replacement fee retention and iOS Max/identity-flow adaptations. These faults are not journey capabilities. |
| `send/onchain-connecting-view.xml` | The LDK Debug Restart route does not bring the view up on iOS, since the restart keeps the node in the running state, and returning from the background leaves it running; open Send right after a cold launch, while the node is still starting, as the description says. |
| Accepted result | `xcrun simctl openurl`; confirm change before the Max leg, use Manual coin selection and restore Autopilot afterward. The existing Autopilot Max limitation is not claimed fixed. |

Known naming differences:

| Concept | Android testTag | iOS accessibilityIdentifier |
| --- | --- | --- |
| Send amount screen | `send_amount_screen` | `SendAmount` |
| Send available balance | `AvailableAmount` and `available_balance` (Android emits both) | `AvailableAmount` |
| Send max | `SendAmountMax` | *(no button — tap `AvailableAmount`)* |
| External amount available | — | `ExternalAmountAvailable` |
| Hardware wallet receive tab | `Tab-hardware` (after bitkit-android#1231) | `Tab-trezor` for a Trezor wallet, `Tab-jade` for a Jade |
| Hardware sign amount | `HardwareSendAmount` | `HardwareSendSignAmount` |
| Hardware sign destination | `HardwareSendAddress` | *(no address identifier; read the destination under "To address (confirm on device)" inside `HardwareSendSign`)* |
| Pubky Ring choice row | `PubkyChoiceIdentity` (the same tag on every row; tell rows apart by their key caption) | `PubkyChoiceRing_<pubky>` (bare z32 key) |
| Pubky Ring choice row lookup spinner | `PubkyChoiceIdentityLookup` (the same tag on every row) | `PubkyChoiceRingLookup_<pubky>` (bare z32 key) |
| Contact import overview profile and friend count | — *(no tag; read the "Import" title and the "N friends" text)* | `ContactImportOverviewProfile`, `ContactImportOverviewSummary` |
| Lightning Connections add connection | `add_connection_button` | `NavigationAction` |
| Send contact row | `SendContact_<pubky>` | `SendContact-<pubky>` |

On Paykit v0.2 the Payment Requests list matches Android: an incoming request is
`PaymentRequestRow-<requestHash>`, the request hash in hex, with `PaymentRequestPay-<requestHash>` and
`PaymentRequestDismiss-<requestHash>`, and a sent one is `PaymentRequestRow-<id>`, its local request
id. A one-off request has no billing-period suffix, and there is no payment request details screen.

On Paykit v0.2 iOS has no `SubscriptionRow-<paymentRequestId>`, which Android still uses: the
Subscriptions overview lists proposals, active, created and expired subscriptions as
`PaymentRequestRow-<id>` cards, with `PaymentRequestPay-<id>` and `PaymentRequestDismiss-<id>` on a
proposal. The id is the request hash in hex for a subscription received, or the local request id for
one created here; a paid period in the subscription detail (`SubscriptionDetail`) is
`PaymentRequestRow-<requestHash>-<periodStart>`. `PaymentRequestRow` keeps the Android prefix, so
match on the prefix when a journey needs to work on both platforms.

Everything else — `N0`–`N9`, `N000`, `NDecimal`, `NRemove`, `SpendingAmount*`, `TransferUnavailable*`, `Fund*`,
`External*`, `Hardware*`, `Widget*` — matches Android exactly.

## Capabilities

This table is the authority for what the journey environment provides: a step it covers belongs in a
journey, and a step it does not is a manual test in the PR body naming the missing capability.

It changes when the environment gains or loses a capability, not when a journey is added, so adding
a journey does not touch this file. `ls journeys/` is the suite list and each suite's README is its
own documentation; nothing here restates them. A listing kept here would have to be edited by every
journey PR, which is what made this file conflict on every merge.

| Capability | Provided by |
| --- | --- |
| USDT wallet navigation without funding | an onboarded build with USDT configured; wallet syncing remains silent while offline; payment-action errors remain available — [USDT QA](../Docs/USDT-QA.md) |
| Controlled USDT quotes, provider history, funded submission and recovery | an explicitly configured local USDT gateway/RPC/bundler fixture with owned test accounts and funds; absent from the standard journey environment. Report these steps as blocked unless that setup and transfer authorization are supplied — [USDT QA](../Docs/USDT-QA.md) |
| On-chain funds and blocks on regtest | `../bitkit-android/lsp` deposit and mine, borrowed from the sibling Android checkout until #694 lands an iOS copy — [Backend preconditions](#backend-preconditions) |
| Spark connected (App Status Spark row, spending through Spark, Spark Lightning payments) | a Debug build, which connects Spark to its regtest with no key. Transfers from regtest Savings also need the build launched with `SPARK_CHAIN_SERVICE_URL` set to the regtest's Esplora URL, as Spark's default regtest is its own chain; without it they show the Transfer Unavailable sheet. Spark's claim of a deposit (Instant or after 3 confirmations) depends on the provider's quote, so the setting-up states are covered by previews and unit tests — [app status](settings/app-status-spark-row.xml), [transfer](transfer/spark-transfer-to-spending.xml) |
| Spark emergency exit up to the swipe | a Debug build with Spark connected on its regtest and a Spark balance from Lightspark's regtest faucet; the states after the swipe take days of blocks, so they are covered by unit tests — [transfer](transfer/spark-emergency-exit.xml) |
| The Lightning node held down while Spark connects | an onboarded Debug build on a simulator that has opened Receive once with the node running, so an address is cached; then terminate the app and write `electrumServer` as the JSON `{"host":"127.0.0.1","port":1,"protocolType":"tcp"}` with `xcrun simctl spawn <udid> defaults write <app data container>/Library/Preferences/to.bitkit electrumServer -data <hex>` (written straight into the plist file, it is not seen), so the next launch's node start fails while Spark connects. Delete the key afterwards — [receive](receive/receive-spark-invoice-without-node.xml) |
| Lightning channels | a channel opened through Manual Setup to the node of the LSP the `E2E_BUILD` app targets, as an external LN peer, or to bitkit-docker's LND (`.agents/skills/manual-channel/SKILL.md`) — [Backend preconditions](#backend-preconditions) |
| A hardware wallet to pair, watch and sign with | the deterministic Trezor emulator from `bitkit-docker`, reached through Trezor Bridge on the host; the simulator has no Bluetooth LE and iOS cannot do WebUSB, so BLE pairing and USB are not covered — [hardware-wallet](hardware-wallet/README.md) |
| A Jade to pair, unlock, verify and sign with | the Jade emulator from `bitkit-docker` (`./scripts/jade-emulator`) over serial over TCP; `press`, `pin` and `passphrase` drive its buttons, PIN pad and passphrase keyboard, and its recipes reach each `hardware__jade_*` error the app can show; Bluetooth, USB and the camera (QR mode) are not covered — [hardware-wallet](hardware-wallet/README.md) |
| The OS notification-permission dialog | the one-shot `UNUserNotificationCenter` alert, reset with `xcrun simctl uninstall <device> to.bitkit` and a rebuild |
| An incoming Payment Request from a contact | a second Bitkit instance saved as a contact, both built with Paykit UI enabled (`PaykitFeatureFlags.isUIEnabled`) — [payment-requests](payment-requests/README.md) |
| Two Bitkit wallets for a subscription or allowance lifecycle | a second Bitkit instance saved as a contact, both built with Paykit UI enabled, so a proposal can be paid or answered — [subscriptions](subscriptions), [allowances](allowances/README.md) |
| A Pubky identity and a two-wallet marketplace purchase | a Bitkit-generated Pubky profile, plus the integration fixture runtime: Pubky testnet, Paykit Server, regtest bitcoind and Fulcrum — [pubky-auth](pubky-auth/README.md), [pubky-marketplace](pubky-marketplace/README.md) |
| LNURL pay, withdraw, channel and auth, and Lightning Addresses | the `bitkit-docker` `lnurl-server` on local regtest, reached by a simulator app built with `E2E_BUILD`, whose default `E2E_BACKEND=local` targets the host at `127.0.0.1`; it issues memo invoices, so a check that needs a description-hash invoice needs another endpoint |
| Deep links handed to the app | `xcrun simctl openurl <device> "<uri>"`; only `bitkit://pubky-auth/setup` and `/signin`, `bitkit://contact?pubky=`, web URLs, Pubky callbacks and payment URIs route — there is no screen or sheet router — [pubky-auth](pubky-auth/README.md), [deeplinks](deeplinks), [Not ported](#not-ported) |

Device-clock fault injection requires a separate manual run: [Paykit clock changes](paykit-clock-changes.md).

## Not ported

**`onchain-receive/confirmed-only-background-notification.xml`.** It covers the notification Android's
`LightningNodeService` foreground service posts for a background onchain receive. iOS has no
foreground node service, and its notification extension only acknowledges wake pushes and delivers the
gateway's alert; it never starts the node.

**`deeplinks/screen-deeplink.xml` and `sheet-deeplink.xml`.** These Android journeys exercise `bitkit://screen/...` routing with a
dev-mode gate and a cold-start replay. iOS registers the `bitkit` URL scheme (`Bitkit/Info.plist`)
and retains external URLs in `AppScene`, but `MainNavView` only routes web URLs, Pubky contacts, auth requests and callbacks,
and payment URIs — there is no screen or sheet deeplink router, and no dev-mode gate to test. These
journeys are blocked on the feature existing, not on the harness.

**`pubky-auth/loading-toast-long-locale.xml`.** It covers the close-button inset on Android's "Loading Your
Pubky Profile" toast, which iOS does not show. `settings/applying-toast-close-button.xml` checks the same
inset on the address-type toast, on both platforms.

**Payment Requests on Paykit v0.2.** iOS moves Payment Requests to Paykit v0.2: a request is paid
from the Payment Request sheet (`PaymentRequestSheet`) with Pay and Dismiss, not from the Send
confirmation. These journeys describe v0.1 behaviour iOS v0.2 does not have, and Android dropped
them too; [payment-requests](payment-requests/README.md#retired-on-paykit-v02) says why for each:
`payment-requests/absolute-payment-deadline.xml`, `accepted-device-ownership.xml`,
`definite-pre-broadcast-retry.xml`, `delete-contact-with-active-subscription.xml`, `expiry-toast.xml`,
`fixed-price-bitcoin.xml`, `fixed-quoted-confirmation.xml`, `issuer-interoperability.xml`,
`payment-deadline-history.xml`, `requested-resolution-failure.xml` and `unpayable-endpoint.xml`.

**`hardware-wallet/shop-onchain-proof.xml`.** It pays an issuer's request from the paired hardware
wallet through the Send confirmation's funding source. On iOS v0.2 the Payment Request sheet pays
only from Spending or Savings, so a request can't be paid from a hardware wallet. Android still keeps
the journey.

**`subscriptions` Discover.** The subscriptions suite covers create, review and pay, the payer's
cancel, and an issuer's cancellation during payment, but not Discover — it is unimplemented on iOS.
Two Bitkit instances that have each other saved as contacts are required to run the suite.

**Subscriptions on Paykit v0.2.** iOS brings Subscriptions back on Paykit v0.2 with Overview, Allowances
and Payments tabs, as in 3.2.0; the Payments tab lists the payment requests (`subscriptions/payments-tab.xml`).
These Android journeys describe v0.1 behaviour iOS v0.2 does not have:

- `subscriptions/request-payment-without-contacts.xml`: Request Payment always opens Contacts, and there
  is no payment request details screen.
- `subscriptions/foreground-due-no-banner.xml`: there is no payment due sheet, and a due period's
  "Subscription Payment Due" reminder shows as a banner in the foreground like every Bitkit
  notification.
- `subscriptions/fixed-onchain-destination.xml`: it reaches the second period through the
  subscription clock offset in Dev Settings, which iOS v0.2 does not have.
- The creator's half of `subscriptions/cancel-and-delete.xml`: a created subscription's card opens
  no detail, so there is no Delete (or creator Cancel) control. The payer's cancel half is ported.

**Allowances on Paykit v0.2.** Automatic payment under an allowance is held on iOS v0.2: nothing pays
by itself, there is no "Payment Executed", "Limit Reached" or "Allowance Added" notification, no
"Auto-paid" tag, no paid-automatically total (it shows "Unknown"), no Resume button and no "Enable
Allowances" Dev Settings toggle. So these journeys are not ported: `allowances/auto-pay-under-limit.xml`,
`above-limit-asks.xml`, `monthly-cap-reached.xml`, `restart-never-pays-twice.xml`,
`restore-counts-stopped-payment.xml`, `allowance-paused-after-restore.xml`, `restore-keeps-history.xml`
and `allowances-turned-off.xml`.

**Paykit journeys during the Paykit v0.2 move.** The Paykit v0.1 screens are removed and
`PaykitFeatureFlags` keeps the v0.2 ones unreachable, so these journeys can't run until the v0.2 cutover
PR turns Paykit on. Each suite's flows come back in this stack:

- `contacts`, `pubky-marketplace` and `deeplinks/pubky-contact.xml`: the contacts PR
  ([bitkit-ios#1680](https://github.com/synonymdev/bitkit-ios/pull/1680)).
- `payment-requests`, `paykit-amount-layout.xml`, `paykit-quoted-usdt.xml`, `paykit-spark-route.xml` and the
  contact sends in `send` (`contact-reselect-after-back.xml`, `lightning-fee-review.xml`,
  `onchain-accepted-result.xml`, `onchain-single-activity.xml`): the requests PR
  ([bitkit-ios#1683](https://github.com/synonymdev/bitkit-ios/pull/1683)).
- `allowances` and `subscriptions`: the allowances PR, stacked on the endpoints PR.
- The Paykit steps of `backup-restore/restore-waits-for-extra-wallets.xml` and
  `security/wallet-wipe-new-profile.xml`: the backup PR.

The profile journeys that reach the removed contact import and contacts screens wait too:
`pubky-profile/contact-import-after-leaving.xml`, `pubky-profile/contacts-list-loading.xml`,
`pubky-profile/ring-choice-rows.xml`, `profile/create-profile.xml` (it waits for Pay Contacts) and the
imported-contacts runs of `profile/delete-profile.xml`. They come back with the Ring contact import that the
contacts PR restores. The rest of `pubky-auth`, `profile` and `pubky-profile` keeps running.

**`pubky-marketplace/paykit-only-approval.xml` and `paykit-reconnect.xml`.** They cover consent and
cancellation for the Paykit-only `paykit-access-v1` claim. On Paykit v0.2 iOS accepts only the
watch-only account claim and refuses `paykit-access-v1`, alone or combined, with the "Invalid auth
request" toast (`PubkyAuthInvalidRequestToast`), so neither flow exists here. Android v0.2 still shows
Paykit access for that claim.

## Porting from Android

When you port an Android feature, port its journeys too — see the Journeys section in `AGENTS.md`.

`boost/rbf-own-send.xml` checks the replacement before checking the activity list on both platforms.
iOS syncs the wallet and list before showing Boost success and returning Home. Open the row on the
first actionable Home screen, with no settling delay. Read the payment amount from
`ActivityAmount`, since the displayed debit can include the fee.

`home/timed-reminders-do-not-interrupt.xml` pairs with synonymdev/bitkit-android#1575. Use a
PIN-disabled wallet and an eligible reminder; the backup reminder works without USDT configuration.
The file name, journey name and actions match Android. Android resumes Home after permission prompts
and background/foreground; iOS instead uses primary-screen appearance/disappearance and explicit
rechecks when app-update information arrives. A recheck while a sheet is open does not start a timer,
and closing a sheet alone does not reschedule the queue. This journey covers those shared observable
outcomes, not parity between the two scheduling implementations.

Some suites are adapted rather than ported verbatim: `pubky-marketplace` because the two-wallet payment runs on regtest here. In `pubky-auth`, the
watch-only OS handoff journey is iOS-only; `grant-signup.xml` and
`grant-signup-existing-identity.xml` are shared with Android.

`profile/signup-create-profile.xml` is currently iOS-only. It covers the iOS Profile Error regression
after staging signup. Android also supports this signup flow, but this journey has not been ported there.

`contacts/contacts-entry-points.xml` covers onboarding without an identity and the
authenticated Contacts list. It has not yet been ported to Android.

`receive/receive-tabs-wraparound.xml` has a matching Android journey with the same name and actions.
On Android a swipe that starts at the screen edge is the system back gesture, which closes the sheet on
every tab; start the swipes away from the edge.

`payment-requests/success-dismissal.xml` has a matching Android journey with the same file and
journey name. Both platforms close successful and unpaid requests without a send error or duplicate
payment, and pay from the Payment Request sheet, which closes by itself after Pay. On iOS the
requester follows each request on its Sent screen, and the payer dismisses the unpaid one from its
list card.

`payment-requests/paid-request-receipt.xml` has the same file and journey name on both platforms;
both show the receipt line (`PaykitReceiptStatus`) on the received sheet and the activity row. On
Paykit v0.2 neither has Retry (`PaykitReceiptRetry`): Paykit resends the receipt itself.

`usdt-payment-restoration.xml` has the same file name, journey name and actions on both platforms.
Android restores an unpaid amount draft after process death, while iOS may return to the wallet.
A submitted payment must return to the wallet without reopening the paid draft on either platform.

`usdt-send-review-and-details.xml` is adapted: on iOS the Swipe To Pay knob stays at the end of the
track while a USDT send warning is open and returns to the start on Cancel. Android master returns the
knob to the start as soon as the warning opens, so its fee-warning action has no knob assertion.

`coin-selection/manual-wallet-switch.xml` is shared with Android, with the same file name, journey
name and actions. iOS can open the picker on the wallet switch; Android opens it on the next swipe.
The iOS picker has no accessibility identifiers, so assert its visible "Coin Selection" title.
Android's `coin-selection/manual-coin-selection.xml` and `coin-selection/manual-coin-selection-load.xml`
remain unported: the iOS picker lacks their identifiers and the inline load-error/retry state.

`amount-limits/custom-fee-wallet-switch.xml` is iOS-only: applying a custom fee returns through
the fee picker before confirmation. Android's `setTransactionSpeed` returns directly to confirmation,
so the intermediate wait and deferred coin-preparation checks have no matching route there.

`pubky-profile/contact-import-after-leaving.xml` and `pubky-profile/contacts-list-loading.xml` are
new on both platforms at once. synonymdev/bitkit-android#1399 carries both journeys with the same file
names, journey names and prose, changing only the identifiers and commands the platform forces, and
adds `ContactImportOverviewImportAll`, the only contact import testTag the journeys use; once it
merges, the two platforms share the journeys and that identifier. Android master has neither until
then. The identifiers the journeys use that still differ on Android are in the Identifiers table
above.

A journey is a shared spec, so a behaviour that is meant to match Android can be checked by running
the same file on both sides: `xcodebuildmcp` here, the `android` CLI against a `bitkit-android`
checkout there (`android layout` is the `snapshot-ui` equivalent). A disagreement is worth writing
down — as an intentional platform difference, or as something to look into — but it is not by itself
a bug report. `AGENTS.md` has the commands.

`security/logging-after-wallet-wipe.xml` is iOS-only. It covers the iOS logger recreating its
session log after a regtest wallet wipe deletes the log directory in the same app process.

`security/pin-attempts-wipe-gate.xml` is new on both platforms at once: synonymdev/bitkit-android#1753
carries the same file name, journey name and actions, changing only the identifiers and commands the
platform forces. The iOS description also leaves the Recovery home-screen quick action to a manual check,
as the harness cannot trigger one.

`settings/quickpay-payment-pin.xml` pairs with synonymdev/bitkit-android#1909 and is adapted: on iOS
the PIN pad is a sheet whose back control is `NavigationBack`, and with biometrics on a cancelled or
failed biometric check counts as not approved instead of falling back to the PIN pad.

`payment-requests/minimum-onchain-amount.xml` has the same file and journey name on both platforms
and checks the requester side, where Savings is offered only from the dust limit: 547 sats on iOS
(`Env.dustLimit`), 546 sats on Android.

`usdt-independent-recovery.xml` shares its journey name and seven recovery actions with Android; Android adds a deadline-transition action. It covers independent acknowledged recovery, Pubky lock contention, backup failure, same-operation retry, restart, migration and concurrent writers. It requires disposable local USDT and fault-injection endpoints; the standard staging environment does not supply those fixtures. A missing fixture is a verification gap, not a passed journey.
