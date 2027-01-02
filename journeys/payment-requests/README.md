# Payment Request journeys

Cover Paykit v0.2 Payment Requests between two Bitkit instances: sending a request from a contact,
the payer's review in Send, the Payment Requests list, and what follows a payment.

## Setup

Run Bitkit against regtest on two instances with separate Pubky identities created in Bitkit, saved
as each other's contacts. Both need Paykit UI enabled, the default except on mainnet; without it no
Paykit screen is reachable. Give the payer enough balance for the journey's request, and no Spark
balance unless a journey asks for one: with one, a request that accepts both Savings and Spending asks
for the source on the Send amount screen (`SendAmount`, `ContinueAmount`) before the review. Requests
reach the payer through the Paykit feed, so keep both apps unlocked and in the foreground unless a
step says otherwise.

## How it works

- A request starts from Contact Detail's Pay (`ContactPay`), whose sheet (`RequestOrPaySheet`) offers
  Request and Pay; from Receive's contacts button (`ReceiveRequestPayment`) or the Payment Requests
  screen's Request Payment (`PaymentRequestRequestPayment`), which ask for the recipient first. Amount,
  then details (note up to 256 characters, expiry of an hour, a day, a week or a month, the accepted
  methods), then Send Request and the Sent screen, titled Sent once the request is delivered and
  Queued until then. While Paykit hasn't answered that it has the request, the screen says only that it is
  being sent. A request is priced in bitcoin or in US dollars
  (`PaymentRequestDenominationToggle`). Another asset than its own is asked for at the rate of the
  moment it is sent, which the request carries. A payment of a dollar request counts until 24 hours after
  its expiry, so that one made in time can confirm; one of a bitcoin request has no such limit. Savings is
  offered only when the amount is worth 547 sats (`Env.dustLimit`); Spending only when Lightning can
  receive; USDT only when it is enabled.
- A request can be sent to a saved contact that uses a Paykit app: its public Dispatch identity document
  (`/pub/pubky-dispatch/v1/identity.json`) lists one. A contact without the document, or whose list is empty, isn't in the
  recipient picker and its Request is disabled. One whose document can't be read, or doesn't answer within
  5 seconds, is offered, and sending finds out. While contacts are checked, the picker shows a spinner.
- A payable incoming request opens in Send by itself, once per request, after unlock, when the app
  comes to the foreground, when another sheet closes, and on every feed read once the Paykit wallet
  has read its feed, so one that arrives while the app is in use opens too; never over another sheet,
  a sheet still closing or an open drawer, and never before that first feed read. A request whose
  review was shown, by itself or from the bell, never opens by itself again, across relaunches and
  identity switches, until the wallet is wiped. One the user opens shows the review at once, its swipe
  busy until the ways to pay it are known. If Spending or Savings cannot cover a one-time
  bitcoin request, its review stays open with the shortfall notice (`PaymentRequestInsufficientFunds`)
  and a disabled swipe, including after unlocking the app. Scroll to read the full note.
  Close the review and open it again from the bell to check the balance again.
  When choosing a Bitcoin source on Amount, an amount above the selected source’s limit shows
  the requester and note in place of the disabled keypad. Other sources remain selectable.
- The review is Send's Confirm screen (`PaymentRequestConfirm`, titled Payment Request): the amount,
  From and For ("Not specified" without a note), and the swipe (`GRAB`). Show details
  (`SendConfirmToggleDetails`) has the source (`SendConfirmAssetButton`: Spending, Savings or a
  hardware wallet), the contact, the fee and speed, tags and the note. Paying asks for the PIN when
  payments require it and shows the usual sending warnings, then Send shows Sent (`SendSuccess`) or
  Payment Pending. A payment that sent nothing shows Payment Failed (`SendFailure`) with Retry
  (`Retry`), which opens the request again; one whose outcome is unclear shows Pending without Retry.
  There is no Dismiss on the review: closing Send with a downward swipe from its drag indicator leaves
  the request pending. App lock brings the unpaid review back after unlock.
- A request the payee may have canceled since the backup this wallet was restored from says so on the
  review (`PaymentRequestHeldAfterRestore`) and can be paid. One that may already have been paid is
  never paid again: it has no Pay, and if that is found only while opening it, a toast says so.
- The Home bell (`PaymentRequestsBell`) shows only while an incoming request waits to be paid or
  dismissed. It opens a sheet (`PaymentRequestsSheet`) with up to three of them, each with Pay and
  Dismiss, and See All (`PaymentRequestsSeeAll`), which opens the Payment Requests screen
  (`PaymentRequestsScreen`): active requests, incoming and sent, under PAYMENT REQUESTS, then the
  finished ones by date, those whose date Paykit doesn't tell under EARLIER. That screen is
  Subscriptions' Payments tab (`Tab-payments`), so it opens from the drawer menu too; see
  [`../subscriptions/payments-tab.xml`](../subscriptions/payments-tab.xml). A subscription's due periods are listed
  there like requests, and a proposal only under Subscriptions.
- Tapping a request opens its details (`PaymentRequestDetailScreen`) with its amount, status, note and,
  while it can be paid, Pay and Dismiss. A request that may already be paid shows "This
  payment may already have been paid." without Pay. A sent request has no Cancel. Requests to and from a blocked contact are
  not listed.
- A waiting request that expires shows one toast (`PaymentRequestExpiredToast`) and leaves the bell.
- The payment received sheet shows the amount without a receipt line. The matching Activity row
  shows Sending receipt, Receipt sent or Receipt failed (`PaykitReceiptStatus`) for verified
  Paykit payments, including USDT.
  USDT that arrived for a sent request is shown under its amount in the list and as the status in its
  details, as Payment verified, Received · Underpaid, Received · After expiry or Received · Before request,
  with the exact amount; only a verified one gets a receipt. A request whose money
  arrived without a Paykit proof reads Paid too, without a receipt; after an hour Bitkit cancels it, so
  that the payer isn't asked to pay it again.

`contact-request-or-pay.xml` uses the same two-instance setup and starts from the payer's Contact
Detail screen, opened through the `bitkit://contact?pubky=` deeplink; it also needs a third saved
contact without payment endpoints.

`contact-request-or-pay-compact.xml` uses the same setup on an iPhone SE (3rd generation) simulator
at the default and accessibility-extra-extra-extra-large Dynamic Type sizes
(`xcrun simctl ui booted content_size`); it restores `large` at the end. Android runs it on a
320 x 640 dp display at font scale 2.0.

`request-note-too-long.xml` checks that a note is cut at 256 characters and the request then sends.

`../paykit-quoted-usdt.xml` checks creating a dollar request and how both sides show it. It pays nothing.

`usdt-request-status.xml` checks how the list names USDT that arrived for a dollar request.

`minimum-onchain-amount.xml` checks that Savings is offered only from 547 sats.

`success-dismissal.xml` matches Android's journey: closing Sent after paying a Lightning request
leaves no error toast or duplicate payment; closing a later unpaid request sends nothing.

`refused-request-retry.xml` makes a Lightning payment fail by closing the requester, then pays the same
request with Retry. It needs a Lightning channel on both instances.

`request-summary.xml` checks From and For on the review, the recipient and note under its details, the
Sent screen, and the request's status on its details.

`fixed-quoted-confirmation.xml` checks that a dollar request is confirmed at the rate it carries, and paid
at the amount confirmed. It needs Bitkit Android as the requester.

`expiry-toast.xml` checks the one toast for a request that expires unopened.

`paid-request-receipt.xml` checks the receipt line, also for a payment that arrived while the
requester's app was closed. `paid-outside-paykit.xml` checks a request paid without a Paykit proof.

`delete-and-readd-contact.xml` checks that a request received before its contact was deleted can still
be paid or dismissed, that a deleted contact can't send a new one, and that adding it again lets it.
It does not send funds.

`delete-contact-with-active-subscription.xml` checks that a contact can't be deleted while a subscription with them runs.

## Retired on Paykit v0.2

These v0.1 journeys were removed, since Bitkit on Paykit v0.2 does not have what they test, or the
journey environment can't produce it:

- `absolute-payment-deadline.xml`: no request carries a deadline the user chose; a dollar request's follows from its expiry.
- `accepted-device-ownership.xml`: no acceptance step, so no accepting install.
- `definite-pre-broadcast-retry.xml`: needs a fixture issuer's LNURL endpoint;
  `refused-request-retry.xml` covers Payment Failed and Retry.
- `fixed-price-bitcoin.xml`: a v0.1 issuer's own conversion terms; `fixed-quoted-confirmation.xml` covers a request's rate.
- `issuer-interoperability.xml`: the v0.1 issuer contract gate is gone.
- `requested-resolution-failure.xml`: an opened request is resolved once, without retries, and no
  fixture can withhold a peer's payment details.
- `unpayable-endpoint.xml`: no pre-check; Paykit judges an already-paid address when paying.
- `payment-deadline-history.xml`: Bitkit shows no payment deadline.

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
- Review in Send: `PaymentRequestConfirm` (`SendConfirm` for a contact payment without a request),
  `ReviewAmount`, `PaymentRequestFrom`, `PaymentRequestFor`, `PaymentRequestHeldAfterRestore`, Show
  details `SendConfirmToggleDetails`, source `SendConfirmAssetButton`, contact
  `ReviewContactRecipient`, note `PaymentRequestInvoiceNote`, swap route `ReviewSwapRoute`, swipe `GRAB`
- Send screens after it: Sent `SendSuccess` with `Details` and
  `Close`, failure `SendFailure`, `SendFailureMessage`, `Retry`, `Support`; hardware sign
  `HardwareSendSign`
- Toasts, shown when Send is not there to show the end: `PaymentRequestPaidToast`,
  `PaymentRequestFailedToast`, `PaymentRequestNeedsCheckToast`; and `PaymentRequestExpiredToast`,
  `PaymentRequestUnavailableToast`, `PaymentRequestWaitingForDetailsToast`, `PaymentRequestContactToast`,
  `PaymentRequestRefusedToast`
- Request flow: the amount screen `PaymentRequestAmount`, its field `PaymentRequestAmountField`,
  denomination `PaymentRequestDenominationToggle`, unit `PaymentRequestAmountUnit`, Continue
  `PaymentRequestAmountContinue`; details `PaymentRequestEditAmount`, `PaymentRequestNote`,
  `PaymentRequestAccept-savings`, `-spending` and `-usdt`, `PaymentRequestSend`; Sent screen
  `PaymentRequestSent`, `PaymentRequestSentCard`, `PaymentRequestStatus`, `PaymentRequestSentOk`
- Contact Detail: `ContactPay`, its sheet `RequestOrPaySheet` with `RequestOrPayPay` and `RequestOrPayRequest`
- Recipient picker rows: `PaymentRequestTarget-<pubky>`, Paste `PaymentRequestRecipientPaste`
- Send contact picker rows: `SendContact-<pubky>`; amount screen `SendAmount`, `ContinueAmount`

## Opening by itself

`automatic-presentation.xml` checks that each received request is presented once and waits for an
open sheet or drawer. `review-refresh.xml` sends a second request while the first review is open, then
checks that the open review stays usable, also across app lock, and the second request is presented
once the first has closed. These steps set no arrival deadline.

`notice-dismissal.xml` checks that tapping a request alert closes Sent and opens the right review.
It also checks that a review with insufficient funds closes with a single message when the issuer
cancels the request or it expires while the app is locked.
