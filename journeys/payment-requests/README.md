# Payment Request journeys

Cover Paykit v0.2 Payment Requests between two Bitkit instances: sending a request from a contact,
the payer's Payment Request sheet, the Payment Requests list, and what follows a payment.

## Setup

Run Bitkit against regtest on two instances with separate Pubky identities created in Bitkit, saved
as each other's contacts. Build both with Paykit UI enabled (`PaykitFeatureFlags.isUIEnabled`
returning true); every build has it off today, and with it off no Paykit screen is reachable. Give
the payer enough balance for the journey's request. Requests reach the payer through the Paykit
feed, so keep both apps unlocked and in the foreground unless a step says otherwise.

## How it works

- A request is sent from Contact Detail's Request (`ContactRequest`), or from the Payment Requests
  list's Request Payment, which opens Contacts to pick the contact. Amount, then details (note up to
  256 characters, expiry, the accepted rails), then Send Request and the Sent screen, whose card
  follows the request's status (`PaymentRequestStatus`): Pending, Proof submitted, Paid. The Sent
  screen opens only once the request is delivered. A request is in bitcoin only. Savings is offered only from 547 sats (`Env.dustLimit`);
  Spending only when Lightning can receive.
- A payable incoming request opens the Payment Request sheet (`PaymentRequestSheet`) by itself, once
  per request, after unlock, when the app comes to the foreground, when another sheet closes, and on
  every feed read once the Paykit wallet has read its feed, so one that arrives while the app is in
  use opens too; never over another sheet, a sheet still closing or an open drawer, and never before
  that first feed read. A request whose sheet was shown, by itself or from the bell, never opens by
  itself again, across relaunches and identity switches, until the wallet is wiped. The sheet shows the amount, From, For ("Not specified"
  without a note), Pay from (Spending or Savings) and the fee. Pay pays, after the PIN check when
  payments ask for one, and the sheet closes; a toast says how it went. If Paykit refuses, the toast
  says nothing was sent and the sheet stays open. If Paykit can't tell whether the payment went out,
  the toast says it is on its way and the sheet closes. Dismiss declines the request;
  closing the sheet with a downward swipe from its drag indicator leaves it pending.
- When Paykit has a question (the request may already be paid, the contact is blocked, a restore held
  it), the sheet's Pay (`PaymentRequestConfirmPay`), after authorization, first shows a system alert titled "Pay this request?" with Cancel and Pay. The alert has
  no identifiers; assert on its text.
- The Home bell (`PaymentRequestsBell`) shows whenever Paykit UI is on, so sent requests and history
  stay reachable; its count is only read out. It opens the Payment Requests list, with PAYMENT REQUESTS for active requests and
  EARLIER for finished ones. The same list is Subscriptions' Payments tab (`Tab-payments`), as in 3.2.0;
  see `../subscriptions/payments-tab.xml`. Only a payable card has Pay and Dismiss; a request that
  may already be paid, was held by a restore or comes from a deleted contact is payable after the
  user's yes, and its card shows "Action required" above the buttons. Any other card shows its
  status. A sent card shows its status and has no Cancel. The bell counts only incoming requests,
  so a requester follows its request in the Payments tab.

Subscriptions use the same sheet and list. A subscription proposal or a subscription's due period
arrives as an incoming request: its sheet is titled with the frequency, shows how often it pays
(`PaymentRequestFrequency`) and has no Dismiss, and Pay pays only the current period. Its list card
says it is a subscription; once the user subscribed, the card has Pay but no Dismiss, since
cancelling has its own control under Subscriptions. Sent subscriptions show only under
Subscriptions, not in Payment Requests. See [subscriptions](../subscriptions).

`contact-request-or-pay.xml` uses the same two-instance setup and starts from the payer's Contact
Detail screen, opened through the `bitkit://contact?pubky=` deeplink. Request is always there; Pay
and Send's contact picker need `PaykitFeatureFlags.canPayWithoutRequest` set to true on a Paykit
release that carries pay-without-request (pubky/paykit-rs#956), and are hidden otherwise.

`contact-request-or-pay-compact.xml` uses the same setup on an iPhone SE (3rd generation) simulator
at the default and accessibility-extra-extra-extra-large Dynamic Type sizes
(`xcrun simctl ui booted content_size`); it restores `large` at the end. Android runs it on a
320 x 640 dp display at font scale 2.0.

`request-note-too-long.xml` checks that a note is cut at 256 characters and the request then sends.

`minimum-onchain-amount.xml` checks that Savings is offered only from 547 sats.

`paid-request-receipt.xml` uses the same two-instance setup as `request-summary.xml`. Its failure step installs a bitkit-docker
`homeserver-proxy` rule that answers the requester's `PUT` requests with 503 while the payer pays, then releases it
(bitkit-docker README, "Homeserver proxy"). Paykit resends the receipt by itself; there is no Retry.

`success-dismissal.xml` matches Android's journey: after paying a Lightning request the sheet closes
with no error toast or duplicate payment; closing a later unpaid request sends nothing.

`request-summary.xml` checks From and For on the sheet and the requester's Sent card following the
request's status.

`delete-and-readd-contact.xml` checks that deleting a contact blocks its requests, which then need
the user's yes before Pay, and that adding it again restores them. It does not send funds.

## Retired on Paykit v0.2

These v0.1 journeys were removed, since Bitkit on Paykit v0.2 does not have what they test:

- `absolute-payment-deadline.xml`: Bitkit honours no payment deadlines.
- `accepted-device-ownership.xml`: no acceptance per install, failure screen or Retry.
- `definite-pre-broadcast-retry.xml`: no failure screen or Try Again; a failed payment shows a toast.
- `expiry-toast.xml`: no expiry toast; an expired request moves to EARLIER as Expired.
- `fixed-price-bitcoin.xml`, `fixed-quoted-confirmation.xml`: no fixed-conversion requests.
- `issuer-interoperability.xml`: the v0.1 issuer contract gate is gone.
- `requested-resolution-failure.xml`: no preparing confirmation or retry toast.
- `unpayable-endpoint.xml`: no pre-check; Paykit judges an already-paid address when paying.
- `payment-deadline-history.xml`: no payment deadlines or request details screen.
- `delete-contact-with-active-subscription.xml`: deleting a contact no longer checks for an active subscription.

## Identifiers used

- Pending-request bell: `PaymentRequestsBell`
- Payment Requests list: `PaymentRequestsScreen`, rows `PaymentRequestRow-<requestHash>` (incoming,
  the request hash in hex) and `PaymentRequestRow-<sentId>` (sent, the local request UUID),
  `PaymentRequestPay-<requestHash>`, `PaymentRequestDismiss-<requestHash>`, Request Payment
  `PaymentRequestRequestPayment`. The empty state has no identifier. `wait-for-ui` needs the complete
  identifier, so read the request hash from `snapshot-ui` first.
- Payment Request sheet: `PaymentRequestSheet`, its amount `PaymentRequestAmount`, `PaymentRequestFrom`,
  `PaymentRequestFor`, `PaymentRequestPayFrom-spending` and `-savings`, `PaymentRequestFee` (the fee
  speed row for Savings, or a USDT request's fee) or `PaymentRequestSpendingOnchainFee`, a
  subscription's frequency `PaymentRequestFrequency`, Dismiss
  `PaymentRequestDecline`, Pay `PaymentRequestConfirmPay`
- Outcome toasts: `PaymentRequestPaidToast`, `PaymentRequestFailedToast`, `PaymentRequestNeedsCheckToast`.
  The "Your payment is on its way." and "This request can't be paid right now." toasts have no identifier.
- Request flow: the amount screen `PaymentRequestAmount` (the same identifier as the sheet's amount),
  its field `PaymentRequestAmountField`, unit `PaymentRequestAmountUnit`, Continue
  `PaymentRequestAmountContinue`; details `PaymentRequestEditAmount`, `PaymentRequestNote`,
  `PaymentRequestAccept-savings` and `-spending`, `PaymentRequestSend`; Sent screen `PaymentRequestSent`,
  `PaymentRequestSentCard`, `PaymentRequestStatus`, `PaymentRequestSentOk`
- Contact Detail: pay `ContactPay`, request `ContactRequest`
- Contact payment sheet: `ContactPaymentSheet`, its review amount `ContactPaymentReviewAmount`, sources
  `ContactPaymentPayFrom-spending` and `ContactPaymentPayFrom-savings`, Pay button `ContactPaymentPay`,
  public endpoint rows `ContactPaymentPublic-<identifier>`, and on review the picked public endpoint
  `ContactPaymentPublicEndpoint` in place of the sources
- Send contact picker rows: `SendContact-<pubky>`

## Automatic refresh during review

`automatic-presentation.xml` checks that each received request is presented once and waits for an
open sheet. `review-refresh.xml` sends a second request while the first sheet is open, then checks
that the open review stays usable and the second request is presented once the first sheet has
closed. These steps set no arrival deadline.
