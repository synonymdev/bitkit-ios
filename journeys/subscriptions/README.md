# Subscriptions journeys

Cover the Paykit subscription lifecycle between two Bitkit instances: a creator proposes a
subscription, the payer reviews and subscribes, and either side later cancels or deletes it. The
Payments tab inside Subscriptions is covered here too, because it shares the screen's pinned chrome.
The swipe that subscribes also pays a first period due on acceptance. Every later period is paid by hand
on its confirmation in Send.

## Setup

Run Bitkit against regtest with Paykit UI enabled on two instances that have each other saved as
contacts. One instance plays the creator, the other the payer. Fund the payer with enough on-chain or
spending balance to cover the subscription amount when the proposal is accepted with payment due on
acceptance.

Both instances must be signed in to Pubky; a subscription proposal is delivered like a Payment
Request, so the transport prerequisites in
[`../payment-requests/README.md`](../payment-requests/README.md) apply unchanged.

The journeys use a subscription named `Journey Sub` at 5,000 sats with Monthly frequency, because a
monthly cadence keeps the renewal date a full period away and avoids a renewal firing mid-run.

## Retired on Paykit v0.2

These v0.1 journeys were removed:

- `cancellation-during-confirmation.xml`, `fixed-onchain-destination.xml` and
  `foreground-due-no-banner.xml` moved the subscription clock in Dev Settings, which Paykit v0.2 has no
  setting for.
- `request-payment-without-contacts.xml`: requests start from a contact or the Payment Requests screen.

## Identifiers used

- Screen root: `SubscriptionsScreen`
- Tabs: `Tab-overview`, `Tab-allowances`, `Tab-payments`
- Subscription row: `SubscriptionRow-<requestHash>` for an incoming one, `SubscriptionRow-<sentId>` for
  a created one
- Sheets: review `SubscriptionReview`, `SubscriptionAcceptedMethods`, Subscribed `SubscriptionSuccess`, cancel or delete
  `CancelSubscriptionSheet`; swipe control `GRAB`
- Detail: `SubscriptionDetail`, `SubscriptionCancel`; More Info has none
- Create entry point: `SubscriptionCreate`
- Create form: `CreateSubscription`, `SubscriptionName`, `SubscriptionDescription`,
  `SubscriptionIconPicker`, `SubscriptionExpiration`
- Recipient step: `SubscriptionChooseRecipient`, `SubscriptionPropose`
- Confirmation: `SubscriptionProposalSent`
- Payments tab: `PaymentRequestsScreen`; paying a period: `PaymentRequestConfirm`, `GRAB`
