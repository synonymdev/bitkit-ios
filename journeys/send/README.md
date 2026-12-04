# Send

`bip21-core-validation.xml` is shared with Android, with identical actions and fixtures. It verifies the shared decoder’s BIP21 validation through the app’s payment flow.

Deliver each `Open bitcoin:...` action with `xcrun simctl openurl <simulator-udid> "<uri>"`, replacing XML `&amp;` with `&` in the actual URI. Confirm the system’s Open in Bitkit prompt when shown. Dismiss introductory USDT, received-payment and backup prompts before starting. Inspect errors immediately. Use XcodeBuildMCP snapshots for payment state and screenshots for transient error toasts.

Use an onboarded regtest wallet with at least 100,000 sats in Savings and Quickpay disabled. The fixture address is not a destination to pay; close every payment sheet without confirming payment.

The native-binding tests also cover labels, proof-of-payment aliases and question marks in notes. App tests cover manual entry and the Shop rejection path; a malformed `payment_intent` from the real third-party Shop cannot be generated through this journey environment. Automatic clipboard prompting additionally has a manual check because arbitrary OS clipboard injection is not listed in the Capabilities table.

The shared journey verifies the recipient and amount in the payment UI. Metadata preservation, including `bitcoin:donation`, is asserted by the native-binding and app regression tests. Neither platform’s confirmation displays a standalone BIP21 note. Inspect the full recipient through its editable address field when the confirmation summary truncates it.

`contact-reselect-after-back.xml` checks that going back from a contact payment to the contact list lets the same or another contact be picked again without reopening Send. It needs Paykit UI, a Pubky profile and two saved contacts that publish public payment details; the journey opens the review screen once to check the fee and never swipes to pay.

`repay-paid-invoice.xml` pays an amountless invoice twice with two amounts and checks that the second Success shows the amount the first payment sent, with nothing sent twice. Android's journey of the same name does the same.

`funding-source-dropdown-overflow.xml` covers the iOS popover on an iPhone 13-sized screen. Use the
[passphrase pairing recipe](../hardware-wallet/README.md) to pair a standard wallet and two distinct
hidden wallets from one Trezor emulator, or use three already paired test wallets. Deposit and
confirm regtest funds at each wallet's native-SegWit receive address, and opt into USDT so the
disabled USDT row is present for the on-chain-only payment.
