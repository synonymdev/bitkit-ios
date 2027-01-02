# Allowances journeys

Cover the Paykit v0.2 allowance lifecycle between two Bitkit instances: the payer sets an allowance for a
contact, the payee's wallet accepts it by itself, requests within the limits are paid without asking, a request above a
limit falls back to the request's ordinary confirmation in Send, and either side ends it. The restart journey
pins the one rule that must never break: a payment interrupted mid-flight is never paid twice.
The PIN journey checks that the payer's grant and end ask for the payment PIN when the user requires one, while
automatic payments never prompt.
`allowance-after-restore.xml` checks that a restored payer pays nothing under the allowance it set before,
that its requests ask as usual, and that a new allowance pays again. After `restore-keeps-history.xml`, end the
allowance and set a new one before running an automatic payment journey on the same instance.

Subscription periods are never paid under an allowance: only one-time requests are.

## Setup

Allowances are on by default and can be turned off from Dev Settings ("Enable Allowances"). With them
off the Allowances tab is hidden and every request opens on its ordinary confirmation;
`allowances-turned-off.xml` covers it.

Run Bitkit against regtest with Paykit UI enabled on two instances that have each other saved as
contacts. One instance plays the payer (the one that sets the allowance), the other the payee (the one that
sends requests). Automatic payments go over Lightning only, so the payer needs a spending balance above 50,000 sats
with a usable channel, and the payee needs receiving capacity.

For `insufficient-balance.xml`, leave the payer below the requested amount instead. Keep Spending
fully synced with no pending sends or transfers and check the informational alert in Notification
Center. Use only a disposable wallet and leave it unfunded until the request is no longer active.

Allow notifications for Bitkit on both instances when it asks, and leave them on in its settings: the payer's "Payment Executed" and
"Limit Reached" events and the payee's "Allowance Added" event post a local notification when they can, and fall back to an in-app toast that the
UI snapshot cannot see. "Limit Reached" posts nothing while Bitkit is in the foreground and
unlocked, because the confirmation of the same request opens at the same time; behind the PIN
screen it waits, so the notification is posted.

The journeys set $5 a payment and $50 a month, the second stop on each slider, and the cap journey
sets $5 a payment and $10 a month, the first monthly stop. Requests are one-time Payment Requests
created from the Payments tab of the payee, priced in bitcoin. On Android, enter the amount in sats:
a request entered in the fiat unit is priced in USD, and allowances pay only bitcoin-priced requests, so it
stays manual. iOS converts a dollar entry to a bitcoin amount when it creates the request, so the fiat unit
works there. Dollar amounts on screen are converted
at the current rate, so a sats amount next to them will differ between runs.

These journeys have not been run on Paykit v0.2 yet.

## Retired on Paykit v0.2

- `restore-counts-stopped-payment.xml` checked the wallet backup that v0.1 made as an automatic payment
  left. Paykit v0.2 keeps the totals itself.

## Identifiers used

- Tab: `Tab-allowances`; empty state `AllowancesEmpty`; footer button `AllowanceAdd`; paused notice `AllowancesPaused`
  with `AllowancesResume`
- Contact picker: `AllowanceContact-<displayName>`
- Set sheet: `SetAllowance`, sliders `AllowancePerPayment` and `AllowanceMonthly` with stops
  `AllowancePerPaymentStop-<index>` and `AllowanceMonthlyStop-<index>`, `AllowanceSummary`,
  `AllowanceSave`
- List row: `AllowanceRow-<record>` with its status line `AllowanceRowStatus`; the record is the
  allowance's Paykit record in hex, the same on both sides
- Offer notification (payee): the toast `AllowanceOfferAcceptedToast` when notifications are off
- Review sheet: `AllowanceReview`, `AllowanceCounterparty`, `AllowancePerPaymentValue`,
  `AllowanceMonthlyValue`, `AllowanceAccept`, `AllowanceDecline`; it opens only on the allower's wallet
  for an allowance the payee asked for, never for the payer's own offer
- Detail sheet: `AllowanceDetail`, `AllowancePaidSoFar`, `AllowanceDetailStatus`
- Payments tab: `Tab-payments`, `PaymentRequestRequestPayment`, `PaymentRequestRow-<requestHash>` whose subtitle ends
  with "· Auto-paid" for an automatic payment
- Incoming request: `PaymentRequestsBell`, `PaymentRequestsSheet`, or `PaymentRequestConfirm`
  when the request opens straight on its confirm screen

The payee's wallet accepts the payer's offer as soon as it arrives and posts "<payer> set up an allowance for
you"; no review sheet opens and no tap is needed. The file names, journey names and step prose match
[`bitkit-android/journeys/allowances`](https://github.com/synonymdev/bitkit-android/tree/master/journeys/allowances);
only the identifier annotations and the kill, relaunch and notification mechanics differ.
