# Pubky marketplace wallet leg

This suite covers the two-wallet Bitkit leg of a Pubky marketplace purchase: a seller grants
a watch-only account and a marketplace write grant, a linked buyer receives the
Payment Request, and the buyer pays the request on regtest through confirmation. It does not cover
marketplace browsing, Locks content delivery, fiat payment, or Hypercolor.

On Paykit v0.2 this suite cannot run against the fixture below. Bitkit accepts a setup claim only as
`x-bitkit-claim=watch-only-account-v1` with capabilities exactly `/pub/paykit/:rw`. It refuses a
watch-only claim asking for other capabilities, as the bitkit-docker fixture's Paykit Server does
(its Paykit v0 server paths), and the `paykit-access-v1` claim, alone or combined, with the "Invalid
auth request" toast (`PubkyAuthInvalidRequestToast`) and no approval screen. The fixture's Paykit
Server also runs Paykit v0.1, and a v0.2 wallet does not receive its Payment Requests. The journeys
are kept for when the fixture moves to Paykit v0.2; until then a run records the refusal at the
first setup step and stops there. Payment Requests are not on this branch either; they return on
`paykit-v02/requests-local`, and the request steps and evidence below describe Paykit v0.1.

## Local-only fallback

Remote Shop staging remains the default. After an actual staging Paykit pairing failure, see
[`local-paykit-fallback.md`](local-paykit-fallback.md) and `local-paykit-fallback.xml` for the
conditional standalone fixture. It is unrun and does not establish Shop order-paid acceptance.
The companion journey is shared with Android; only platform build and device instructions differ.

## Required integration fixture

The journey needs a controlled integration fixture outside this repository. The test operator owns
the fixture state and must provide:

- A fresh Pubky testnet or isolated staging namespace reachable by both simulator wallets.
- A Paykit Server using the same shared-runtime SDK and the
  [companion-claim contract](../../Docs/pubky-auth-companion-claims.md), including a `/setup` auth
  URL whose payload requests `x-bitkit-claim=watch-only-account-v1` with capabilities exactly
  `/pub/paykit/:rw`. Bitkit refuses other capabilities and the earlier fixture's `paykit-access-v1` claim,
  alone or combined; see above.
- A regtest bitcoind and Electrum/Fulcrum endpoint on the same chain. Before launching either
  wallet, publish the fixture's Fulcrum endpoint to the simulator host at
  `tcp://127.0.0.1:60001`; this is Bitkit's local-E2E default and prevents either wallet from
  retaining a taller foreign regtest tip.
- A clean seller wallet and a separate clean funded buyer wallet, saved as each other's contacts.
- A marketplace grant request for the seller wallet: a Pubky grant auth URL from requester `locks.app` for
  `/pub/app.locks/` with READ, WRITE access, and a report of the approved grant and the setup completion time
  for the identity that approved both requests.
- A driver that creates exactly one purchase for the buyer, reports the Payment Request id and
  delivery state, returns the derived address and expected amount, mines exactly one authorized
  block, and reports signed Paykit and marketplace completion state.

The request and endpoint must satisfy the
[issuer contract](../../Docs/paykit-issuer-interoperability.md): lowercase `btc`, a network-correct
`btc-regtest-*` endpoint identifier, and a JSON endpoint payload with a non-empty string `value`.
The fixture must keep watch-only account material and spending authority separate. Paykit Server
keeps the claimed account xpub to itself, so the fixture cannot report it; evidence records the setup
completion and the marketplace grant instead, and omits wallet seed material and tokens.

The [bitkit-docker](https://github.com/synonymdev/bitkit-docker) `marketplace` profile provides this fixture
([`docs/pubky-marketplace.md`](https://github.com/synonymdev/bitkit-docker/blob/main/docs/pubky-marketplace.md)):

- `./pubky-marketplace setup-url` prints the setup request with its `ios_url`, which opens through
  `xcrun simctl openurl <simulator-id> '<ios_url>'`; `setup-wait <flow>` waits for the setup to complete.
- The fixture has no reconnect command. For a creator whose setup completed (`setup-wait`), fetch Paykit Server's
  `/setup/reconnect?return_to=http%3A%2F%2Flocalhost%3A8080&state=<new state>&creator=<wallet pubky>` page
  (`http://127.0.0.1:23101`, or the `MARKETPLACE_PAYKIT_PORT` override; URL quoted) and take the auth URL from its "Continue with Bitkit" link's `data-ios-href`
  (the `bitkit://pubky-auth/setup` form, opened like `ios_url`) HTML-decoded (`&amp;` becomes `&`, or Bitkit rejects the request), and the flow id from its `flowId`; `setup-wait <flow>`
  then waits for that flow too. Without an `asset` parameter it requests the same claims as `/setup`, the watch-only
  account included (`reapprove-server-account.xml`).
- `./pubky-marketplace seller-auth` prints the marketplace grant request as its first JSON line and waits for the
  approval. iOS has no deep link for this request: put its `auth_url` on the simulator clipboard with
  `printf %s '<auth_url>' | xcrun simctl pbcopy <simulator-id>`, then in the seller wallet use Scan QR Code
  and Paste QR Code (E2E builds also offer Enter QRCode String). The request goes through the testnet relay on
  `localhost:15412` and expires after about five minutes, so start it at that step.
- `./pubky-marketplace info` reports `bitkit_seller.marketplace_grant` and `bitkit_seller.setup_completed_at`,
  which stays null until `setup-wait` has seen the setup complete.

Build and run each clean simulator against that endpoint before its first launch:

```bash
xcodebuildmcp simulator build-and-run --simulator-id <simulator-id> \
  --extra-args "SWIFT_ACTIVE_COMPILATION_CONDITIONS=\$(inherited) E2E_BUILD \
E2E_BACKEND=local E2E_NETWORK=regtest \
E2E_HOMESERVER_PUBKY=<homeserver-pubky>"
```

No stored Electrum override is required: `E2E_BUILD` with the local backend resolves Electrum to
`tcp://127.0.0.1:60001`. Repeat the command for the seller and buyer simulator identifiers.

## Wallet setup

Before opening the fixture setup auth URL, use the header profile button and Create path to give
each wallet a Pubky identity. A pubky linked from Pubky Ring cannot use contacts on Paykit v0.2, so
use identities created in Bitkit. The buyer and seller must save each other as contacts, with Paykit
UI enabled, before the buyer can receive the request.

## Companion approval checks

Paykit v0.2 has no Paykit-only claim: `paykit-access-v1` is refused as above, so there is no
Paykit-only consent or reconnect to check. Open the fixture's `bitkit://pubky-auth/setup` URLs with
`xcrun simctl openurl <simulator-id> "<url>"`.

`reapprove-server-account.xml` checks that re-approving a server offers its existing account with "New account"
selected, keeps one account when the existing one is picked and adds one when "New account" is kept. Every server's
request has the same default account name, so no account is preselected.

`approval-before-node-starts.xml` checks that a Bitcoin watch-only setup approved on a cold start, before the
node has started, completes on the first Authorize and is tracked once the node starts.

For successful delivery, use a controlled live relay. For a reconnect of an existing creator, verify
setup preserves its xpub, index, tracking, pending invoices, and address allocation. Do not record
secret-bearing URLs or Paykit keys in evidence.

## Periodic payout detection

Use separate seller and buyer devices. Before creating the purchase, return the seller to Home,
wait for any startup or foreground-triggered full-wallet sync to finish, and record its balance.
Keep the seller app active and the device awake while completing the purchase on the buyer device.
Do not background, restart, or manually refresh the seller before the payout appears. Capture
seller lifecycle and sync logs from before purchase creation through payout detection, alongside
the balance change and received activity for the fixture transaction. If the seller is resumed or
restarted during that interval, the run does not prove periodic payout detection and must be repeated.

## Evidence contract

Capture one timestamped evidence directory per run. Record the app commit, integration revision,
both simulator identifiers, Payment Request id, transaction id, and regtest block height. Keep these
artifacts at each boundary:

| Boundary | Bitkit evidence | Integration evidence |
| --- | --- | --- |
| Watch-only claim | `PubkyAuthWatchOnlyConsent`, `PubkyAuthWatchOnlyApprove`, `PubkyAuthAuthorize`, and `PubkyAuthOK` snapshots | Setup completion for the seller identity, with no spending key |
| Marketplace grant | Authorization screen with the single `/pub/app.locks` row from `locks.app`, `PubkyAuthAuthorize`, and `PubkyAuthOK` snapshots | `bitkit_seller.marketplace_grant` and a non-null `bitkit_seller.setup_completed_at` |
| Linked buyer | `Contact_<seller-public-key>` and `Contact_<buyer-public-key>` snapshots | Seller and buyer peer-link state |
| Incoming request | `PaymentRequestSheet`, `PaymentRequestsBell`, `PaymentRequestsScreen`, and `PaymentRequestRow-<requestHash>` snapshots showing the automatic sheet, seller, amount, and note when present | Delivery record and exact Payment Request id |
| Payment approval | `PaymentRequestPay-<requestHash>`, `PaymentRequestAmount`, `PaymentRequestFrom`, and `PaymentRequestPayFrom-savings` snapshots | Derived regtest address and expected amount |
| Broadcast | The payment toast (`PaymentRequestPaidToast` or "Your payment is on its way.") and buyer activity details | Transaction in the fixture mempool with an amount-matched output |
| Confirmation | `StatusConfirmed`, `ActivityAmount`, and `ActivityTxDetails` snapshots | Transaction id at one or more confirmations and completed purchase status |

The payment toast proves the wallet sent the payment, not confirmation. The integration fixture's
chain, signed Paykit state, and marketplace state are the confirmation authority. Both platforms
open a fresh request in the Payment Request sheet automatically, close that sheet, and open the
Payment Requests list from `PaymentRequestsBell`; iOS swipes the sheet down from its drag indicator
instead of Android system back. The list row is keyed by the request hash in hex, not the fixture's
Payment Request id.
