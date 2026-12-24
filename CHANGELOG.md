# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [3.2.1] - 2026-12-17

### Added
- You can now add a Blockstream Jade by scanning its QR code, then check addresses and sign payments with it by QR codes, with no Bluetooth or USB link. #1628
- Bitkit can pay a USDT address from Spending: choose Spending under Pay from when reviewing the payment. #1631

### Changed
- Paykit Server accounts and other extra wallets sync on their own schedule, so they no longer slow down wallet sync. #1588
- Display titles now auto-size to preserve explicit line breaks and prevent mid-word wrapping while keeping empty-state multi-word phrases at full size and balance displays fixed. #1623

### Removed
- Bitkit no longer checks Blocktank for channel orders or backs them up, and the Connection Receipts backup row is gone; past orders still show in connection details. #1605

### Fixed
- Unnamed contacts now show a shortened public key without the pubky prefix. #912
- Fixed the Send sheet waiting for the Lightning node before you can pick a recipient, and before you can enter the amount of an invoice your spending balance can pay. #1578
- Matched the Found hardware wallet step copy to the design. #1590
- Matched the side padding of the hardware wallet connect sheets to the design. #1591
- Replaced the Jade artwork with the design's, tilted 45° on every screen that shows it. #1592
- Showed the design's four-device illustration on the hardware wallet intro. #1593
- Hardware wallet screens now show the design's angled Trezor. #1595
- Tags and payment notes added on two devices with the same wallet are now kept in the backup instead of one device overwriting the other. #1596
- Deleting a contact now shows progress and returns to Contacts once it is done. #1599
- The hardware wallet Paired step no longer says funds were found when the balance is 0. #1615
- The hardware wallet sign screen no longer leaves one character of the address on its own line. #1616
- Addresses no longer show an x between two digits as a multiplication sign. #1618
- A wallet start interrupted by leaving the app, or failed on a connection error, now recovers without reopening the app, and App Status no longer shows the Bitcoin node as connecting while the Lightning node starts. #1620
- Retrying a failed Lightning payment now resets the routing scores only once the Lightning node has stopped, and a reset that cannot reach the backup server no longer blocks the wallet from starting. #1621
- Receiving over Lightning no longer waits for the Lightning node to start when Spark can receive the payment. #1624
- Fixed payment codes that carry only a Lightning invoice or LNURL, such as Numo's, not opening when scanned or pasted, and payments going through for payment codes with a required parameter Bitkit does not support. #1632
- While a Jade connects and waits for its PIN, the hardware wallet sheet shows a spinner beside Cancel, matching Android. #1661
- Resetting the Lightning network graph now also removes the copy kept in the wallet's remote store, and stale routing data is cleared once per wallet. #1663
- A wallet created or restored right after a wipe, without restarting the app, is no longer pointed at the wiped wallet's backup store by an id or a backup connection left from that wallet. #1664
- Wallet startup and restore no longer skip an unused Bitcoin receive address when receive refreshes overlap. #1671
- Tags added on two devices with the same wallet no longer move onto an earlier payment to a reused address. #1678
- Localized Jade QR mode, Bitcoin account selection, and USDT payments from Spending. #1685
- Bitkit log files no longer grow without limit. #1687
- The on-chain send review no longer waits for the wallet to finish syncing before Swipe to Pay is ready. #1692
- A wallet used on two phones keeps both phones' transfers, Paykit spends and receipts in its backup, instead of the last phone's copy replacing the other. #1699







## [3.2.0] - 2026-12-04

### Added
- Spending keeps Lightning without channels: transfers from Savings now fund a Spark wallet that sends and receives Lightning payments. #1128
- Bitkit can now pay and get paid by nearby phones: tap the NFC pill in the scanner to read a payment terminal or phone over NFC, and phones nearby can read your Receive request over Bluetooth (turn this off under Security > Nearby payments). #1178
- Paykit contacts who only accept on-chain bitcoin can be paid from Spark. #1191
- Add Emergency exit, which moves your Spark balance to savings on-chain without the Spark operators. #1217
- When a Paykit payment request you sent is paid, Bitkit now sends the payer a receipt and shows whether it was sent. #1223
- App Status shows Spark's connection, and Lightning Connection no longer reports an error while Spark carries Lightning payments. #1256
- App Status shows an emergency exit while it runs. #1257
- Bitkit can wake in the background for contact payment requests when notifications are enabled. #1277

### Changed
- The terms of use now carry the December 2026 text: Lightning payments through Spark, the USDT feature, legacy Lightning channels, and public payments while you have a Pubky profile. #1342
- The terms of use now cover Pubky and Paykit in place of Slashtags, with an effective date of December 7, 2026. #1345
- The wallet starts faster when it tracks Paykit server accounts. #1583
- The CJIT receive card is removed. #1373
- Changed the Pubky authorization screen to show the relay's full address next to a globe icon. #1502
- Contact payments are always on while you have a Pubky profile: private and public payment details are shared without any setup, and the payment toggles are gone from Settings. #1338
- Supported pubky.app profiles moved to the new social format, and showed each sent receipt as sent or failed from its actual delivery status. #1353
- Updated the transfer to spending screens to the new design, with clearer fees, Fast and Normal speeds and a Learn More on the spending balance. #1357
- Updated the Spark connection screen and App Status to the new design, with Spark listed under Lightning Connections. #1360
- Updated Transfer to Savings and the Spark force transfer to the new design, with a screen for paying its fees from another wallet. #1361
- Force transfer progress now says when a savings payment of the emergency fees has not confirmed yet, before you pay from another wallet. #1451

### Fixed
- Hardware Send explains when a Bitcoin address is required, and Trezor Receive keeps the Bitcoin address selected during passphrase verification. #1577
- Fixed the Send Amount payment-source picker so you can scroll to every option when the list is long. #1581
- Fixed Pubky profile pictures over 1 MB not loading. #1586
- Re-approving a Paykit server now offers to share an existing server account instead of always creating a new one. #1587
- The Payment Request recipient picker now shows a loading row while it checks which contacts can receive a request, and says when that check failed instead of saying no contact can receive one. #1180
- Spark deposit claims and exit data backups no longer stall. #1249
- Fixed profile links that pubky.app would refuse blocking the profile save: the link sheet now shows what to fix before saving, and Edit Profile points to an existing link that needs fixing. #1301
- Fixed a Lightning invoice paid through Spark being paid twice when the app retried it after an interrupted send, and a payment made right after funds land on Spark staying pending. #1412
- Fixed a force transfer asking for its fees again, or letting it be cancelled, while a savings payment of them could still land after the app stopped. #1459
- Fixed picking a contact in Send doing nothing after going back from the amount screen to the contact list. #1500
- Fixed the contact Request or Pay sheet hiding its Pay and Request buttons on small screens and with large text. #1504
- Fixed the contact pay button to use the Bitkit coins icon and the round action buttons to show their top highlight inside the button edge. #1505
- The contact import overview now reads "1 friend" for a single contact and uses each language's plural forms. #1509
- Fixed a savings payment a force transfer no longer needs blocking new on-chain sends; Send Pending now offers to cancel it instead of paying it again. #1512
- A contact payment request refused just before sending is no longer left open if the app closes before the refusal is saved. #1522
- Fixed Lightning starting after a stop requested while an Electrum or RGS server change was in progress. #1527
- Fixed a savings payment to a finished force transfer being retried to its old address once a new force transfer started. #1528
- Recovery after a failed Electrum or RGS server change now restarts Lightning on your saved servers instead of the defaults. #1530
- Fixed the Lightning node staying offline after an internal error until the app was closed and reopened. #1550
- Bitkit reconnects a Lightning connection whose Blocktank node moved to a new address. #1551
- Bitkit keeps funds from a force-closed connection in the balance until they reach savings. #1552
- Fixed untranslated messages when cancelling an expired payment. #1558
- Swiping down the Request or Pay sheet while Pay is loading now cancels the pending payment setup. #1559
- In Transfer keeps a closed channel's funds when a force close replaces the cooperative close. #1563
- Bluetooth nearby payments now connect with the phones held close, without pressing them together. #1568
- Node start no longer stalls for seconds to a minute on slow networks before the first channel backup completes. #1569
- Receive now asks for Bluetooth access itself, so nearby phones can read your payment request without opening the scanner first. #1571
- Fixed unnecessary amount entry for quoted Bitcoin requests, kept below-minimum quotes and failed coin preparation on a stable review path, preserved exact USDT amounts, and prevented backup observation crashes while retaining backup tracking across stop/restart. #1014
- The Bitcoin Headlines widget keeps its time whole at large text sizes, shortening the source name instead. #1021
- A Bitcoin payment whose mining fee turns out higher than the fee shown on the review screen now shows the actual fee and asks you to confirm again before anything is sent. #1079
- Keep receive and recovery responsive during optional Paykit work, withdraw public invoices when the last channel closes, stop queued offers when allowances are disabled, and prevent expired cleanup from modifying a replacement wallet. #1120
- Fixed iOS closing the app when it goes to the background during wallet database work. #1126
- Payment request amount entry keeps the number pad above Continue, and the Payment Requested sheet keeps OK at the bottom with the recipient above it. #1138
- Fixed paid payment requests showing as payable again and restored wallets missing recent automatic payments, and sped up automatic payments. #1188
- Resetting the wallet, including the automatic reset after too many wrong PIN attempts, now finishes even if the app is closed or a step fails, and the PIN stays required until every wallet secret is gone. #1190
- Fixed Pubky sign-in requests meant for another pubky being signed; Bitkit now refuses them and names the pubky they are for. #1195
- Scanning or pasting a Bitcoin payment request that includes an amount now opens the review screen directly instead of the amount screen. #1198
- Home header buttons now respond to taps across the whole header row instead of missing taps just outside their icons. #1200
- Lightning connection rows now open their details when tapped anywhere on the row. #1202
- Hardware wallet sends now keep the signed transaction after an uncertain broadcast, so retrying cannot create a second payment without a warning. #1208
- Payments to saved contacts that can be paid privately always stay private, and Bitkit explains that you both need to add each other as contacts while the private connection is set up. #1213
- Automatic allowance payments stay paused after a wallet restore until you resume them, and requests under an allowance with a lifetime, payment count or additional period limit always ask for your approval. #1214
- Made payment requests funded from a hardware wallet ready to confirm sooner by composing the payment once. #1221
- Scanning an on-chain request a hardware wallet's balance covers, but not with the network fee, now shows Insufficient Savings and closes the sheet instead of a Try again toast on Confirm. #1228
- Show the USDT received celebration for a receipt that confirms while the wallet is still syncing its history after launch or restore. #1234
- Fixed each Lightning node restart leaving the previous node running in the background. #1276
- Pull-to-refresh updates the activity list without waiting on contact payment sync, and contact payment errors show a readable message. #1281
- Fixed force transfer progress offering no way to pay the emergency fees from savings after their fee rose before the payment went out. #1282
- Funds in transfer to spending through Spark follows the new design, and the Home transfer and Savings banners open the transfer or emergency exit in progress. #1318
- A fast transfer to spending keeps its speed, its changed-fee prompt and its early claim after the app is reopened, and the transfer banner opens it at once. #1320
- QuickPay now asks for confirmation instead of paying automatically when an invoice is opened again after QuickPay was turned off. #1325
- Private Paykit payments now accept Lightning invoices without route hints, such as those from public merchant nodes. #1328
- Pay to confirm now starts the Spark force transfer on its own once the fees are paid, and its completed screen matches the new design. #1362
- Fixed the transfer to savings staying in progress forever after a force close that left only dust, and showing the channel size instead of your balance. #1366
- Fixed the wallet total briefly counting a force-close sweep twice. #1368
- Wallets restored from a backup made while Bitkit used its old Electrum server, fulcrum.bitkit.blocktank.to, now connect to the current default, so the node starts without resetting the server by hand. #1390
- Fixed a rare crash when the Lightning node stops while background work is still running. #1393
- Fixed Lightning payments and channel updates going unnoticed when a node stop or failed start overlapped a restart. #1399
- Fixed connecting Bitkit to Paykit Server failing when approved before the wallet finished starting. #1402
- A Lightning invoice sent twice at once can no longer be paid a second time over Spark later. #1405
- Fixed rare cases where a retried Lightning payment could be paid twice. #1407
- Bitkit now asks you to update the app when a profile was saved by a newer version, instead of showing a raw error. #1414
- Keep the payment confirm screen open while a swipe is paying, so leaving can't undo it silently. #1418
- Disconnect now removes a profile that needs a newer Bitkit from this device instead of showing a storage error. #1427
- Retrying a failed payment from the send confirmation screen takes a new swipe instead of leaving the slider spinning. #1430
- After you leave the scanner while a slow payment link is still loading, the next scan is handled right away, and the old link no longer opens over Enter Manually or a reopened scanner. #1432
- A setup or sign-in sheet opened by a scan just before Bitkit locked no longer appears after you unlock. #1433
- The custom fee screen now shows the current fee as selected, so typing replaces it instead of adding digits to it. #1435
- The LNURL sign-in sheet now says whether a site asks you to log in, register, link your account or approve an action, instead of always asking to log in, and its text is translated. #1436
- Fixed the payment receipt shown when paying again an invoice that was already paid. #1453
- Payment requests, paid by hand or through an allowance, now stop if the contact is blocked while the payment is being prepared. #1455
- Fixed Pay from savings disappearing from force transfer progress when saving the payment failed before it was sent. #1460
- Fixed paying force transfer fees from savings again after another wallet already paid them. #1461
- Fixed a rare case where restarting the Lightning node could overwrite its newer backed-up state with older data. #1520
- Keep diagnostic logs available after resetting a wallet without restarting the app. #875
- Show the correct confirmation estimate for outgoing transactions replaced by a fee boost. #879
- Reduced redundant transaction-history reads when loading wallet activity after a cold start. #904
- Fixed payment URI validation to accept Bitcoin links in notes and reject ambiguous payment requests with localized errors instead of reopening a previous payment. #909
- Bitkit no longer offers the pubky.app moderation account as a contact when importing a Pubky profile. #1226

### Security
- QuickPay now asks for your payment PIN before it can be turned on or its limits raised. #1326

## [3.1.1] - 2026-11-12

### Added
- Bitkit now uses your pubky.app profile, so edits in Bitkit and on pubky.app show in both. #1235

### Fixed
- Payment requests that cannot fit one Paykit message are now refused before anything is sent or paid, a note that is too long asks to be shortened, Pubky authorization explains a refused signup code or a failed connection, and USDT received before a request was made no longer counts as paying it. #1237

### Security
- Updated the Lightning node with upstream security fixes. #1290
- Updated the VSS client and Paykit with upstream rustls security fixes. #1252, #1292

## [3.1.0] - 2026-11-02

### Added
- Bitkit now shows a toast when a pending payment request expires. #1051
- On-chain sends without Lightning channels now show a bitcoin-themed Connecting to network view. #1152
- Allowances can be turned off from Dev Settings. #1171
- Allowances: set a per-payment and a monthly limit for a Paykit contact so their payment requests within the limits are paid automatically. #799
- Bitkit can now hide all toasts from Dev Settings. #829
- Allowances now activate automatically on the receiving wallet: when a contact sets up an allowance for you, Bitkit accepts it and lets you know. #841

### Changed
- The wallet picker on the send amount screen now shows a dropdown arrow instead of the switch icon. #1041
- Updated the terms of use to cover USDT support and third-party services. #1042
- Payment requests from a shop now show the payee under To instead of Contact. #1052
- Hardware wallet screens now show the current Jade Plus and Trezor Safe 7 devices. #1094
- Pubkys from Pubky Ring now show "Unlink pubky" instead of "Delete Profile" in Edit Profile, making clear the pubky stays in Pubky Ring. #1108
- Transfers to spending now point to Manual Setup, since Blocktank no longer sells Lightning channels, and a forced close of a Blocktank connection no longer leaves funds stuck. #1127
- Profile deletion avoids an intermediate Paykit capability update, retains failed-operation recovery, and keeps cleanup bound to the identity being deleted. #979

### Fixed
- Keep contact selection disabled while resolving a payment, stabilize payment amounts, and keep USDT receive controls and swipe navigation usable across screen sizes. #1003
- Keep Bitcoin and Lightning receiving details up to date when USDT address preparation is temporarily unavailable. #1004
- Toasts with a close button keep their text clear of the button in every language and text size. #1017
- Receiving USDT now slides between the address, network, amount and fee screens, like the Bitcoin receive flow. #1018
- Swiping over the USDT receive QR now moves to the previous tab. #1020
- Reduce delays while authorizing Paykit payments and delivering payment confirmations, and resume loading contacts after payment review. #1025
- Swiping past the first or last Receive tab now wraps around to the tab at the other end. #1027
- Updated USDT bridge validation and recovery, with clearer errors when deposit liquidity is unavailable. #1032
- Fixed payment requests losing their amount or getting stuck on loading after unlocking the app, and kept in-flight payments busy after unlock. #1039
- Bitkit now shows Paykit again after updating on wallets where it had been turned off. #1045
- Show a network reminder when copying a USDT receive address. #1047
- Pause automatic contact updates during Paykit payment review or submission, resume them safely afterward, prevent crashes when backup observation starts or stops, and return to the connections list after closing a Lightning connection. #1054
- Sending to a USDT address now continues in the same send sheet, titled Send USDT. #1055
- The USDT amount keypad now sits right above Continue, as on the Bitcoin amount screen. #1056
- Swipe To Pay stays completed while a USDT send warning or the payment PIN is shown. #1057
- Tapping the transaction ID in USDT activity details now copies it. #1058
- On the expanded USDT payment review, the fee note no longer crowds Hide Details, and long details scroll above a pinned Swipe To Pay. #1060
- Background payment-request updates now give priority to payment review and submission. #1066
- USDT sends over half your USDT balance now warn about the USDT balance instead of the total balance. #1069
- Keep payment requests responsive during review and payment progress visible after app unlock. #1070
- Show USDT balances quietly with consistent decimals, a currency symbol on Home and an unknown marker until the balance loads. #1077
- Use a single BTC/USD denomination toggle when creating payment requests and subscriptions. #1078
- Keep payment request state fresh after preparation failures without waiting for message delivery. #1081
- Incoming Lightning payments can use the whole channel instead of 10% of it, on channels opened after this update. #1086
- Scale received-payment artwork consistently across Bitcoin, Lightning and USDT sheets. #1092
- Keeps LNURL payment reviews stable when screens change and prevents stale image scans or repeated swipes from replacing or duplicating a payment. #1099
- Payment requests blocked by an earlier on-chain payment can be retried after that payment is resolved. #1107
- Recovered on-chain payments show their own sent amount instead of another payment’s draft. #1112
- Fixes overlapping payment-history refreshes that could cause long delays and repeated activity work. #1114
- Shows USDT backup and submission errors immediately while preserving the original pending payment for recovery. #1115
- Recover missing transaction details from the local wallet for restored payments while keeping background synchronization limited to cached details. #1116
- Keep ordinary USDT recovery backups independent of Pubky and resume the same signed payment after backup failures. #1118
- Show contact profiles and allow saving while optional payment details are still loading. #1119
- Show the last known Home balance while USDT balances and exchange rates refresh. #1131
- Stop showing a system banner for a due subscription payment or an allowance limit while Bitkit already shows the request in the app. #1136
- Allowances now load their contacts right after sign-in, announce every allowance accepted automatically, keep their limits and Auto-paid totals on busy wallets and across a wallet restore, and leave requests they can't pay over Lightning for manual payment. #1141
- A manual Lightning payment restored from a backup taken just before it was sent keeps its allowance hold, so the same request cannot be paid twice. #1163
- Home marks the balance with a soft shimmer while it updates, without moving the screen. #1168
- Restoring a backup made on Android now brings back your activity history, channel orders, address types and display settings. #1173
- Automatic allowance payments also check spending, paid requests and ended allowances recorded in the wallet and its backup, and pause with a Resume option when allowance records are older than ones the wallet already used. #1175
- Bitkit shows the updated Tether artwork and USDT introduction, colours send reviews by the paying wallet, and always shows Request Payment, opening Add Contact when you have no contacts. #1179
- Face ID and Touch ID now start automatically once when reopening a locked wallet, with correctly spaced PIN fallback controls after authentication fails. #788
- Prevented stale backup failure alerts from appearing after unlocking the device. #800
- Reset server settings and temporary settings-screen state, and discard pending server changes when wiping a wallet. #871
- Fixed misleading success feedback when Send rejects a Pubky authentication QR code. #896
- Improved USDT scanning, amount formatting, bridge errors, refund feedback, accessibility and payment retry handling. #973
- Eligible initial USDT subscription payments continue after subscribing without a second swipe while retaining authentication and safety checks, with retryable unpaid periods, expired requests retained in payment history, and only paid periods shown in subscription details. #981
- Refresh payment requests promptly when USDT payment or proof state changes. #982
- Improved USDT deposit and payment request readability and recipient scrolling with enlarged text. #983
- Boost only replaces outgoing transactions this wallet sent. #1140

### Security
- Public payments now require a separate opt-in and use a reserved Bitcoin address, while private contact payments can remain enabled independently. #1095







## [3.0.1] - 2026-10-19

### Fixed
- Pause automatic Paykit refresh and publication during profile deletion, then resume if the profile remains signed in. #954
- Fixed the Pubky sign-in sheet sometimes disappearing when a sign-in link opened Bitkit from a closed state. #966
- On-chain payments no longer fail with an unknown outcome after Bitkit returns from the background. #967
- Preserved pending USDT payment protection after backup restore and kept bridge support details safely formatted. #969
- Opening another link while a Pubky sign-in is pending no longer drops the sign-in; the other link opens after it. #985
- An on-chain payment whose request ended before it reached the network can now be cancelled, which sends its coins back to the wallet so it no longer blocks new on-chain payments. #986
- Payment links opened while Bitkit is locked now open for review instead of being paid with QuickPay. #992
- Copy plain USDT receiving addresses and share them with the selected network, requested amount and payment QR code. #997

## [3.0.0] - 2026-10-16

### Added
- Bitkit now opens Pubky marketplace setup links directly into explicit watch-only account consent. #722
- Added support for creating a Pubky identity from app-authorized and direct Pubky signup requests, with approval, a relay timeout and protection against overlapping signup attempts. #724
- Bitkit can now propose recurring subscriptions to Paykit contacts. #736
- Added support for restoring wallets from Standard and Compact SeedQR codes. #760
- Added support for pairing Blockstream Jade and Jade Plus hardware wallets over Bluetooth, including watch-only balances, address verification and on-device transaction signing. #765
- Open Pubky contact links directly in Bitkit to add a contact or view an existing one. #768
- Bitkit can now use a pubky you already keep in Pubky Ring, and shares its own pubky with Pubky Ring. #774
- Dev Settings can now move subscription renewals forward by a number of days, so the next billing period can be tested without waiting for it. #798
- Opt in to USDT in Settings to send and receive with fees paid in USDT, Paykit contact payments and requests, subscriptions, cross-network deposits, optional Earn address sharing, and encrypted payment recovery backups. #884
- Support Pubky grant signup links through the existing authorization and profile setup flows. #900
- Bitkit on iPhone can now open Pubky sign-in requests from web pages, such as connecting the Lock Server in the Shop. #939

### Changed
- Improved Home pull-to-refresh feedback and added on-demand exchange-rate updates. #532
- Incoming payment requests are checked every ten seconds while the app is open and online. #769
- Incoming Payment Requests now show who the request is from and what it is for under the amount. #789
- Paykit contacts, payment requests and subscriptions are now on by default. #802
- The Payment Request sheet now always shows what a request is for, reading "Not specified" when the request has no note. #817
- Share Paykit contacts and payment state with authorized apps while keeping wallet keys private, restore contacts when re-importing an identity, prepare incoming payments in the payment sheet, support one-time payment deadlines, prioritize payment submission over background synchronization, distinguish temporary restoration failures from expired sessions, preserve subscription reminders through retries, and label received payments with their Paykit contact. #856
- Jade hardware wallets now display device artwork that matches the app's hardware wallet design. #878
- Pubky authorization dialogs now name the requesting service, group permissions and details under clear headings, and show a compact profile card. #880
- Accepting a subscription now sends the first payment in the same swipe when it is paid on-chain, as it already did over Lightning. #881
- Refine Earn and USDT payment layouts, support plain USDT addresses in scanning and manual entry, and let requests and subscriptions choose individual receiving methods. #942

### Fixed
- Use USDT labels and styling when preparing and entering payments, with readable messages for bridge issues. #948
- Keep wallet backups consistent during Paykit activity and preserve pending changes until they are backed up. #950
- Incoming on-chain transactions that confirm before being seen in the mempool now show the received notification. #588
- Payment requests now provide safe failure diagnostics and show an error when requested payment details remain unavailable. #721
- Fixed the transfer to spending flow creating a Blocktank order every time you tapped Continue, so an order is now only created when you confirm the transfer. #738
- Incoming payment requests appear sooner while the app is open, without unnecessary wallet backup uploads. #748
- Improved Pubky identity discovery by periodically refreshing existing identity records while Bitkit is open. #753
- Subscriptions now match their designs: rows scroll under the tab bar and the floating buttons, the delete sheet carries the trash illustration, dates drop the year, and the amount step gains a unit switch for entering amounts in fiat. #754
- Fixed private payment connections reusing a previous wallet’s key after resetting the wallet. #761
- Hardware wallet send confirmation now uses the orange accent color instead of blue. #771
- Spending confirm now shows the amount of bitcoin that leaves the wallet when a transfer uses send-all funding, and the transfer record uses that same amount. #772
- Aligned the profile screens and the home header spacing with the latest designs. #781
- Transfer to spending no longer pays more than the confirmed amount: if fees rise before the swipe, it explains the increase and waits for another swipe. #783
- Preserve Paykit subscription and pending payment state in wallet backups, and retain saved data when it cannot be read or restored. #786
- Clipboard reading now runs after unlocking Bitkit with a PIN. #790
- Fixed a sheet closing right after it opened when it appeared just after another sheet was dismissed, such as a subscription proposal arriving after you tapped Later on the QuickPay intro. #793
- Payout authorization no longer fails when the initial wallet sync times out. #794
- Fixed Paykit recovery after connection loss or device clock changes to preserve profiles and contacts, retry saved sessions with visible loading feedback, and improve billing reminder timing, including preserving the previous identity when a switch fails. #796
- Paying a contact now reliably offers Request or Pay when the contact accepts requests, and opens the amount screen faster with a loading indicator. #809
- Fixed a paid Paykit payment request sometimes reappearing as pending after closing the send screen, which could lead to paying it twice. #820
- Keep Paykit requests with unsupported payment deadlines in history and explain why their subscriptions cannot be accepted. #823
- Fixed unpaid Payment Requests appearing as completed payments or getting stuck after a failed send or private-link recovery. #826
- Deleting a contact now stops private payment requests until you add that contact again, and background refreshes no longer restore deleted contacts. #830
- Fixed wallet setup getting stuck at 100% after retrying a failed startup. #831
- On-chain sends now keep uncertain broadcast attempts pending and show the transaction ID, preventing another payment while the outcome is unresolved. #844
- A canceled subscription now stays active until its paid period ends, then expires. #846
- Fixed swipe to pay being usable before the network fee rate had loaded, which made on-chain payments fail with "Fee rate not set". #847
- Fixed the wallet staying on "Connection issues" after a failed node start until the app was relaunched; it now retries when the app returns to the foreground. #848
- Fixed slow contact imports by saving prepared contacts locally, skipping your own profile and keeping failed imports available for retry. #851
- Activity metadata restored from a React Native wallet stays saved for later recovery without repeatedly rebuilding payment history or uploading unchanged backups. #852
- Pubky profiles and contacts load faster: Pubky Ring identities appear at once, adopting one no longer waits on other lookups, the profile screen shows your cached name and avatar while it loads, and Contacts shows your saved contacts straight away while their profiles load. A contact import that finishes after you leave it no longer takes you to Pay Contacts. #854
- Fixed Paykit failures after wiping a wallet and false profile errors when cancelled work finishes after signup. #855
- New incoming Payment Requests open automatically while Bitkit is unlocked, without waiting for the rest of the refresh to finish. #858
- Opening Contacts keeps your saved profile on loading or Retry while it reconnects instead of offering profile setup. #864
- Saving a profile edit with a new avatar no longer opens Create Profile, and a contact deleted while its profile loads keeps its new profile when added back. #869
- Bitkit now offers each clipboard copy only once and waits for confirmation before contacting payment endpoints. #870
- Leaving Contacts no longer shows an error for a cancelled contact load. #873
- Pay fixed-price Paykit requests using the quoted Bitcoin amount, show feedback for unavailable destinations, and prioritize linking for newly added or explicitly refreshed contacts. #887
- Pause automatic contact and payment-request refreshes in the background without delaying payment and wallet-sync completion, preserve pending work until resume, and avoid redundant startup endpoint publication. #888
- Fixed untranslated plural templates in transaction details and backup failure messages for affected languages. #897
- Keep your public profile visible after restarting while private payment data is still reconnecting. #898
- Fixed an incorrect send error appearing after closing a successful Lightning payment. #899
- Report identity-key access errors before enabling contact payments. #901
- Keep manual coin selection required after returning from the coin picker without choosing coins. #903
- Stopped unnecessary background retries for unavailable contacts while preserving queued message delivery. #911
- Payment requests below the minimum Bitcoin amount now show the minimum and close payment preparation. #913
- Verified hardware-wallet payments can finish locally while their payment proofs await delivery. #914
- Retain exact Bitcoin retry fees so accepted payments can finish local recovery while wallet history is still catching up. #915
- Bitcoin sends keep a single activity entry with their contact and fee when wallet synchronization overlaps payment completion. #916
- Fixed force-closed channels failing to claim pending payments on-chain. #930
- Receive invoices now keep the latest amount and note during overlapping refreshes, with retry available when invoice creation fails. #933
- Discover Shop sellers from buyer interaction markers on app resume and payment-request polls, preserving edited and removed contacts, and refresh shared contacts before opening contact links. #934
- Restored Arabic translations and added missing translations across languages. #938

### Security
- Paykit payment approvals remain tied to the reviewed proposal when private state changes. #921
- Updated the Lightning node with upstream security fixes. #928

## [2.5.1] - 2026-10-13

### Fixed
- Updated LDK Node to 0.7.0-rc.66.1 for the upstream Lightning security fixes. #924

## [2.5.0] - 2026-09-10

### Added
- Added receiver-specific Paykit contact support for Bitkit wallet and server integrations. #620
- Bitkit now creates, names, backs up, and manages separate watch-only Bitcoin accounts and securely delivers signed setup claims to Paykit servers. #630
- Incoming Paykit payment requests can now be reviewed and approved through the existing payment flow. #637
- Improved Lightning send failures with clearer localized messages and a retry action that refreshes payment routing before trying again. #652
- Passphrase-protected (hidden) Trezor wallets can now be paired from the connect flow, each appearing as its own watch-only balance with its own label, activity and removal, and asking for its passphrase again when a transfer needs signing. #662
- Incoming Paykit payment requests now stay discoverable until handled, and connected contacts can send new private requests from the invoice flow. #676
- The name you give a hardware wallet is now included in your backup and comes back when you pair the device again, and removing a hardware wallet asks first whether to keep its name and tags in your backup. #681
- Payments made from incoming private payment requests now send a payment proof back to the requester. #683
- Bitkit can now review, manage, and pay recurring payment requests from Paykit contacts, with on-chain fees shown before confirming the first payment and unresolved payments protected from accidental retries. #685
- Added on-chain send support for paired Trezor wallets, including transaction approval on the device. #688
- Added a Trezor Receive tab with fast watch-only addresses and on-device verification. #693

### Changed
- Hardware wallet transactions are now stored with the rest of your activity, so they keep their tags, contacts and transaction details, show inputs and outputs under Explore, disappear when a transaction is replaced, and a transfer to spending funded from a hardware wallet shows as a single transfer. #648

### Fixed
- Updated the Receive screen's QR and details toggle to match the intended design, so "Show Details" is now a tertiary button and "Show QR Code" a primary button with a QR icon. #635
- Improved Pubky profiles, contacts, imports, and contact payments with unified payment settings and updated layouts. #636
- Fixed profile deletion being blocked when private Paykit contact cleanup could not complete. #640
- Fixed Paykit Server authorization, removed duplicate service names from permission summaries, and made private payment request connections establish promptly after contact discovery. #653
- Fixed address type monitoring and primary address type changes getting permanently stuck after a temporary wallet sync timeout. #667
- Tags you add to hardware wallet activity are now included in your backup, and older backups are upgraded automatically the first time you restore them. #674
- Contact payments now isolate malformed receiver markers, validate request amounts and available capacity before payment, and retain cleanup of private details when switching to public-only sharing. #684
- Transfers to spending now offer a maximum amount and receiving capacity your savings can actually cover the fees for, so transferring your full balance no longer fails with an insufficient funds error, and the hardware wallet transfer amount is held to that maximum instead of accepting any amount you type. #686
- Swipe To Transfer now stays on the spinner after you confirm a transfer to spending. #690
- Hardware-wallet send now clearly shows fee and funding-source preparation and prevents confirmation until the selected fee is ready. #708
- Improved receive invoice routing so Lightning and additional spending capacity flows respect ready inbound liquidity and show clearer capacity errors. #711
- A hardware-wallet payment that fails to broadcast now tells you the payment was not confirmed and lets you retry or leave, instead of locking the send screen. #729
- Paid Blocktank channel orders now include a wallet-owned address for refunds if they expire before being claimed. #732

### Security
- QuickPay stays PIN-free under a configurable daily spend limit; once that limit is reached, payments open Confirm instead. #672
- Added app-scoped Pubky authorization and secure sign-out, preserved contact payments during node startup, and fixed missing payment requests in history. #697

## [2.4.1] - 2026-08-21

### Security
- Lightning no longer automatically starts from outdated channel monitor data after a storage mismatch. #664
- Wallet backups no longer fall back to unauthenticated VSS when LNURL-auth is missing. #665
- Shop checkout now accepts only payment requests from the trusted Bitrefill embed origin. #668
- Wallet backups now use VSS 0.5.23, which rejects unauthenticated encryption. #673

## [2.4.0] - 2026-07-16

### Added
- Added Trezor hidden-wallet passphrase selection and an on-chain event watcher for live xpub activity. #574
- Show paired Trezor hardware wallet balances and activity on the home screen, with sheets to enter the pairing code and to notify incoming hardware wallet transactions. #605
- Added a Hardware Wallets settings screen, reachable from Settings ▸ General ▸ Payments, to view, rename, and remove paired devices. #612
- Connect a Trezor hardware wallet from the home suggestion card or Hardware Wallets settings to watch its balance, with a guided pairing flow that finds the device, enters the one-time pairing code, and labels the funds. #614
- Transfer funds from a paired Trezor hardware wallet to your spending balance, signing the on-chain funding transaction on the device. #616

### Changed
- Toast notifications now arrive with a gentle spring settle, fade out quickly, and render their accent colors true to the design instead of washed out. #592
- Error toasts now use Bitkit's brand color instead of a separate red accent, matching the design across all toast types. #594
- Update FX rates endpoint to no longer use old Blocktank service. #624

### Fixed
- Hardware wallet transfers to spending now use a faster on-chain fee rate so funding confirms more reliably. #634
- Amount entry across the send, spending, LNURL, and channel-funding screens now caps the number pad at your available balance and briefly warns when you try to enter more than you can send. #346
- Channel close and transfer activities, including force closes, now offer an Explore button so the on-chain transaction ID and block explorer details are accessible. #361
- Fixed private contact payment preferences so the toggle only updates after endpoint publication or removal succeeds. #583
- Connection Details now shows the short channel ID and the correct channel point for Lightning connections. #587
- Sending no longer waits indefinitely or crashes when Lightning channels stay unavailable: Bitkit now prefers Lightning while the peer reconnects, then falls back to an onchain payment when possible or shows the connection issues screen after a short wait. #590
- Fixed Transfer to Spending showing a zero maximum when your on-chain balance exceeds the LSP's channel limit, and the displayed available balance now matches the amount you can actually transfer. #595
- Re-adding the Suggestions widget now restores the default suggestion cards when all of them had been dismissed. #596
- The Receive screen now keeps your selected Savings or Spending tab after editing the invoice amount, instead of resetting to Auto. #599
- Recovery mode now has a Reset Network Graph option that re-downloads the Lightning network graph to fix "route not found" errors. #600
- Bitkit now shows the optional update prompt during onboarding too, so it is no longer missed on a fresh first launch. #601
- Improved hardware wallet settings and removal, connection guidance, Bluetooth interruption recovery, and signed-transfer broadcast retries. #621
- Fixed the Czech backup-failure notification so its retry countdown displays properly instead of showing raw placeholder text. #628
- Fixed a freeze on the Electrum and RGS server settings screens when entering a long hostname. #629





## [2.3.2] - 2026-07-14

### Fixed
- Improved Lightning probe route fee reporting. #622
- Improved Lightning payment route selection reliability. #623

## [2.3.1] - 2026-06-26

### Fixed
- Improved LNURL-pay invoice validation. #607
- Improved LNURL-pay payment handling. #610

## [2.3.0] - 2026-06-04

### Added
- Add UI for offline state in various flows #528
- Support publishing public Paykit endpoints and paying pubky contacts through public payment endpoints. #531
- Add Pubky Ring auth callbacks and keep canceled auth attempts from disconnecting profiles. #537
- Added contact-first send, activity contact assignment, contact avatars in activity, and payment preference controls. #539
- Contact payments now prefer private Paykit endpoints with dedicated receiving details for each contact when available. #549
- Added BTCPay store connection so stores can register Bitkit receive descriptors from scanned setup QR codes. #561
- Added a Legacy Recovery option in developer settings to help recover funds from affected legacy channel closes. #572
- Redesigned the Price, Headlines, Blocks, and Weather widgets to the Figma v61 look and added matching Bitcoin home-screen widgets for each, with refreshed preview and edit flows.
- Restore pubky sessions from wallet backups and improve iOS pubky profile, contacts, and clipboard flows #527
- Pubky profile onboarding with contact sync, import, and editing #476
- Add transfer from savings button on empty spending wallet when user has on-chain balance #523

### Changed
- Beautify activity header: now uses overlay blur, gradient fade, and a single composited shadow above the scrolling list #534
- Added swipe gestures on the tabs in settings and shop and polished the header areas on those screens #550
- Redesigned the Bitcoin Calculator widget to v61 design and replaced the OS keyboard with a dark-themed in-app numpad #554
- Hide experimental Paykit profile, contacts, and contact payment controls behind a developer setting. #556
- Update funding screen: replace Advanced with Manual Setup, update description text, add no-funds alert dialog #520
- Update external channel success screen: rename title to "Channel opening", add dedicated "Spending Balance" nav title, and replace switch illustration with lightning bolt #521
- Use middle-ellipsis truncation for addresses on the receive screen #517

### Fixed
- LNURL withdraw and other prefixed LNURL QR codes scan correctly on iOS. #581
- You can now tap to copy the channel ID, channel point, node ID, order ID, and transaction ID from a Lightning connection's details. #578
- In widget edit mode, the settings button is now disabled only for the suggestions widget, and opening settings for widgets without options goes straight to the preview. #579
- Replaced the third-party Zip dependency with a native ZipService built on NSFileCoordinator for log archive creation. #526
- Fixed on-chain sends so dust change can no longer turn a partial payment into a max-balance send. #536
- Improved public contact payment flows for manual Pubky entry, RBF activity display, and newly opened Lightning channels. #539
- The Support page now shows the current copyright year automatically. #570
- Fix probe results and add keysend probes #522
- Fix design: minor UI fixes #525

## [2.2.1] - 2026-05-05

### Fixed
- Fixed on-chain sends so dust change can no longer turn a partial payment into a max-balance send #536

## [2.2.0] - 2026-04-07

### Fixed
- Fix keyboard and UI issues in the calculator widget #513
- Preserve msat precision for LNURL pay, withdraw callbacks and bolt11 #512

[Unreleased]: https://github.com/synonymdev/bitkit-ios/compare/v3.2.1...HEAD
[3.2.1]: https://github.com/synonymdev/bitkit-ios/compare/v3.2.0-rc4...v3.2.1
[3.2.0]: https://github.com/synonymdev/bitkit-ios/compare/v3.1.1...v3.2.0-rc4
[3.1.1]: https://github.com/synonymdev/bitkit-ios/compare/v3.1.0...v3.1.1
[3.1.0]: https://github.com/synonymdev/bitkit-ios/compare/v3.0.1...v3.1.0
[3.0.1]: https://github.com/synonymdev/bitkit-ios/compare/v3.0.0..v3.0.1
[3.0.0]: https://github.com/synonymdev/bitkit-ios/compare/v2.5.1..v3.0.0
[2.5.1]: https://github.com/synonymdev/bitkit-ios/compare/v2.5.0...v2.5.1
[2.5.0]: https://github.com/synonymdev/bitkit-ios/compare/v2.4.1...v2.5.0
[2.4.1]: https://github.com/synonymdev/bitkit-ios/compare/v2.4.0...v2.4.1
[2.4.0]: https://github.com/synonymdev/bitkit-ios/compare/v2.3.2...v2.4.0
[2.3.2]: https://github.com/synonymdev/bitkit-ios/compare/v2.3.1...v2.3.2
[2.3.1]: https://github.com/synonymdev/bitkit-ios/compare/v2.3.0...v2.3.1
[2.3.0]: https://github.com/synonymdev/bitkit-ios/compare/v2.2.1...v2.3.0
[2.2.1]: https://github.com/synonymdev/bitkit-ios/compare/v2.2.0...v2.2.1
[2.2.0]: https://github.com/synonymdev/bitkit-ios/compare/v2.1.2...v2.2.0
