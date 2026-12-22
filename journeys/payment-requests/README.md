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

- A request starts from Contact Detail's Pay (`ContactPay`), whose sheet (`RequestOrPaySheet`) offers
  Request and Pay; from Receive's contacts button (`ReceiveRequestPayment`) or the Payment Requests
  screen's Request Payment (`PaymentRequestRequestPayment`), which ask for the recipient first. Amount,
  then details (note up to 256 characters, expiry of an hour, a day, a week or a month, the accepted
  methods), then Send Request and the Sent screen, titled Sent once the request is delivered and
  Queued until then. A request is priced in bitcoin or in US dollars
  (`PaymentRequestDenominationToggle`). Another asset than its own is asked for at the rate of the
  moment it is sent, fixed until the request expires; a payment made before that is credited when it
  confirms within 24 hours after it. Savings is offered only when the amount is worth
  547 sats (`Env.dustLimit`); Spending only when Lightning can receive; USDT only when it is enabled.
- A request can be sent to a saved contact that uses a Paykit app: its public Dispatch identity document
  (`/pub/pubky-dispatch/v1/identity.json`) lists one. A contact without the document, or whose list is empty, isn't in the
  recipient picker and its Request is disabled. One whose document can't be read, or doesn't answer within
  10 seconds, is offered, and sending finds out. While contacts are checked, the picker shows a spinner.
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
- The sheet is the only review: its Pay (`PaymentRequestConfirmPay`) asks nothing more after the PIN
  check. A request the payee may have canceled since the backup this wallet was restored from says so
  on the sheet (`PaymentRequestHeldAfterRestore`) and can be paid. One that may already have been paid
  is never paid again: it has no Pay, and if that is found only while paying, a toast says so and the
  sheet closes.
- The Home bell (`PaymentRequestsBell`) shows only while an incoming request waits to be paid or
  dismissed. It opens a sheet (`PaymentRequestsSheet`) with up to three of them, each with Pay and
  Dismiss, and See All (`PaymentRequestsSeeAll`), which opens the Payment Requests screen
  (`PaymentRequestsScreen`): active requests, incoming and sent, under PAYMENT REQUESTS, then the
  finished ones by date, those whose date Paykit doesn't tell under EARLIER. Until another screen
  links to it, that screen is reachable only through the bell: to open it on an instance without a
  waiting request, send that instance one first.
- Tapping a request opens its details (`PaymentRequestDetailScreen`) with its amount, status, note and,
  while it can be paid, Pay and Dismiss. A request that may already be paid shows "Pending. Ask for a
  new request." without Pay. A sent request has no Cancel. Requests to and from a blocked contact are
  not listed.
- A waiting request that expires shows one toast (`PaymentRequestExpiredToast`) and leaves the bell.
- A received payment of a sent request shows its receipt (`PaykitReceiptStatus`: Sending receipt,
  Receipt sent, Receipt failed) on the received sheet and on its Activity row, a USDT transfer too.
  A sent request paid in USDT reads Received, with the amount that arrived, and says when that was
  before the request, too little or after the expiry; too little gets no receipt. A request whose money
  arrived without a Paykit proof reads Paid too, without a receipt; after an hour Bitkit cancels it, so
  that the payer isn't asked to pay it again.

`contact-request-or-pay.xml` uses the same two-instance setup and starts from the payer's Contact
Detail screen, opened through the `bitkit://contact?pubky=` deeplink. The Request or Pay sheet's Pay
and Send's contact picker need `PaykitFeatureFlags.canPayWithoutRequest` set to true on a Paykit
release that carries pay-without-request (pubky/paykit-rs#956), without which that Pay is disabled and the picker hidden.

`contact-request-or-pay-compact.xml` uses the same setup on an iPhone SE (3rd generation) simulator
at the default and accessibility-extra-extra-extra-large Dynamic Type sizes
(`xcrun simctl ui booted content_size`); it restores `large` at the end. Android runs it on a
320 x 640 dp display at font scale 2.0.

`request-note-too-long.xml` checks that a note is cut at 256 characters and the request then sends.

`dollar-request.xml` checks a request priced in US dollars and the choice of its accepted methods. It
pays nothing.

`minimum-onchain-amount.xml` checks that Savings is offered only from 547 sats.

`success-dismissal.xml` matches Android's journey: after paying a Lightning request the sheet closes
with no error toast or duplicate payment; closing a later unpaid request sends nothing.

`request-summary.xml` checks From and For on the sheet, the Sent screen, and the request's status on
its details.

`expiry-toast.xml` checks the one toast for a request that expires unopened.

`paid-request-receipt.xml` checks the receipt line, also for a payment that arrived while the
requester's app was closed. `paid-outside-paykit.xml` checks a request paid without a Paykit proof.

`delete-and-readd-contact.xml` checks that a request received before its contact was deleted can still
be paid or dismissed, that a deleted contact can't send a new one, and that adding it again lets it.
It does not send funds.

## Retired on Paykit v0.2

These v0.1 journeys were removed, since Bitkit on Paykit v0.2 does not have what they test:

- `absolute-payment-deadline.xml`: Bitkit honours no payment deadlines.
- `accepted-device-ownership.xml`: no acceptance per install, failure screen or Retry.
- `definite-pre-broadcast-retry.xml`: no failure screen or Try Again; a failed payment shows a toast.
- `fixed-price-bitcoin.xml`, `fixed-quoted-confirmation.xml`: they need a review that shows the converted amount.
- `issuer-interoperability.xml`: the v0.1 issuer contract gate is gone.
- `requested-resolution-failure.xml`: no preparing confirmation or retry toast.
- `unpayable-endpoint.xml`: no pre-check; Paykit judges an already-paid address when paying.
- `payment-deadline-history.xml`: no payment deadlines.
- `delete-contact-with-active-subscription.xml`: deleting a contact no longer checks for an active subscription.

## Identifiers used

- Pending-request bell: `PaymentRequestsBell`, its sheet `PaymentRequestsSheet`, See All `PaymentRequestsSeeAll`
- Payment Requests screen: `PaymentRequestsScreen`, rows `PaymentRequestRow-<requestHash>` (incoming,
  the request hash in hex) and `PaymentRequestRow-<sentId>` (sent, the local request UUID),
  `PaymentRequestPay-<requestHash>`, `PaymentRequestDismiss-<requestHash>`, Request Payment
  `PaymentRequestRequestPayment`. The empty state has no identifier. `wait-for-ui` needs the complete
  identifier, so read the request hash from `snapshot-ui` first.
- Payment Request details: `PaymentRequestDetailScreen`, `PaymentRequestDetailsAmount`,
  `PaymentRequestDetailsStatus`, `PaymentRequestDetailsPay`, `PaymentRequestDetailsDismiss`
- Receipt line: `PaykitReceiptStatus`
- Payment Request sheet: `PaymentRequestSheet`, its amount `PaymentRequestAmount`, `PaymentRequestFrom`,
  `PaymentRequestFor`, `PaymentRequestPayFrom-spending` and `-savings`, `PaymentRequestFee` (the fee
  speed row for Savings, or a USDT request's fee) or `PaymentRequestSpendingOnchainFee`, Dismiss
  `PaymentRequestDecline`, Pay `PaymentRequestConfirmPay`
- Outcome toasts: `PaymentRequestPaidToast`, `PaymentRequestFailedToast`, `PaymentRequestNeedsCheckToast`,
  `PaymentRequestExpiredToast`, `PaymentRequestUnavailableToast`, `PaymentRequestWaitingForDetailsToast`.
  The "Your payment is on its way." and "This request can't be paid right now." toasts have no identifier.
- Request flow: the amount screen `PaymentRequestAmount` (the same identifier as the sheet's amount),
  its field `PaymentRequestAmountField`, denomination `PaymentRequestDenominationToggle`, unit `PaymentRequestAmountUnit`, Continue
  `PaymentRequestAmountContinue`; details `PaymentRequestEditAmount`, `PaymentRequestNote`,
  `PaymentRequestAccept-savings`, `-spending` and `-usdt`, `PaymentRequestSend`; Sent screen `PaymentRequestSent`,
  `PaymentRequestSentCard`, `PaymentRequestStatus`, `PaymentRequestSentOk`
- Contact Detail: `ContactPay`, its sheet `RequestOrPaySheet` with `RequestOrPayPay` and `RequestOrPayRequest`
- Recipient picker rows: `PaymentRequestTarget-<pubky>`, Paste `PaymentRequestRecipientPaste`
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
