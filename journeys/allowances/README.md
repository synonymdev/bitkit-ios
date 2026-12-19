# Allowances journeys

Cover the Paykit v0.2 allowance lifecycle between two Bitkit instances: the payer sets an allowance
for a contact, it reaches the payee as a proposal that the payee accepts or declines, and either side
ends it. The PIN journey checks that the payer's grant and end ask for the payment PIN when the user
requires one, while the payee's Accept never does.

On v0.2 automatic payment under an allowance is held: Bitkit can't yet give Paykit the full payment
history it needs to check usage, so nothing pays by itself and every request asks as an ordinary
Payment Request. The payer's Allowances tab says so in the "Automatic payments paused" notice, and
its detail shows PAID AUTOMATICALLY as "Unknown". After each Paykit receive the wallet resumes the
executor of each accepted allowance it pays under (`PaykitWalletAllowances.afterReceive`), which only
records the grant; it pays nothing.

## Platform differences from Android

The file names and journey names match
[`bitkit-android/journeys/allowances`](https://github.com/synonymdev/bitkit-android/tree/master/journeys/allowances),
which still describes the v0.1 flows. On iOS v0.2:

- The payee's wallet does not accept an offer by itself and posts no "Allowance Added"
  notification. The offer shows as "Waiting for your answer", and the payee taps Accept or Decline
  in the detail sheet.
- No request is paid automatically, so the auto-pay, above-limit, monthly-cap, restart, restore and
  turned-off journeys are not ported; see "Not ported" in [`../README.md`](../README.md).
- There is no Resume button and no "Enable Allowances" Dev Settings toggle.

## Setup

Run Bitkit against regtest with Paykit UI enabled on two instances that have each other saved as
contacts. One instance plays the payer (the one that sets the allowance), the other the payee (the
one that is paid under it).

The journeys set $5 a payment and $50 a month, the second stop on each slider. The Set Allowance
sheet opens on $5 and $100, so tap the $50 monthly stop. Limits are set in dollars and stored in
bitcoin at the current rate, so they show back rounded to the dollar.

## Reference evidence

The run on 2026-09-24 across two Android 16 emulators and two iOS simulators covered the v0.1
flows, including automatic payment. It is not evidence for v0.2, and these journeys have not been run
end to end on v0.2 yet.

## Identifiers used

- Tab: `Tab-allowances`; empty state `AllowancesEmpty`; footer button `AllowanceAdd`; the payer's
  notice `AllowancesPaused`
- Contact picker: `AllowanceContact-<displayName>`
- Set sheet: `SetAllowance`, sliders `AllowancePerPayment` and `AllowanceMonthly` with stops
  `AllowancePerPaymentStop-<index>` and `AllowanceMonthlyStop-<index>`, `AllowanceCounterparty`,
  `AllowanceSummary`, `AllowanceSave`
- List row: `AllowanceRow-<record>` with its status line `AllowanceRowStatus`; the record is the
  allowance's Paykit record in hex, the same on both sides
- Detail sheet: `AllowanceDetail`, `AllowanceCounterparty`, `AllowancePerPaymentValue`,
  `AllowanceMonthlyValue`, `AllowancePaidSoFar` (payer, Active only), `AllowanceDetailStatus`
- Answering a proposal in the detail sheet: `AllowanceAccept`, `AllowanceDecline`. Accept shows
  only for terms Bitkit can show (bitcoin, a per-payment maximum and one monthly limit)
- Re-confirming as the payer: `AllowanceConfirm`, shown on an Active allowance whose executor Paykit
  asks the user to confirm again, as after a restore or a missed item; the row then reads
  "Waiting for your answer"
- Ledger alarm: the toast `PaykitLedgerAlarmToast`
