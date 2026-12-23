# Bitkit Pubky Auth companion claims

When a Paykit Server asks to join a seller's identity, its sign-in link can also ask Bitkit to share a watch-only Bitcoin account and a USDT address. Bitkit shares them only after the seller approves, and only with a server whose app request it can read.

## Request

- The link is a `pubkyauth://signin_grant` link with a Pubky Dispatch app request that asks for exactly a shop's rights: requesting payments under one label, recording settlements and reading contacts.
- It may carry one `x-bitkit-claim` parameter, with exactly one of these values. Any other value, a repeated parameter and a claim without an app request are refused before anything is prepared or sent.

| Value | Shares |
| --- | --- |
| `watch-only-account-v1` | A native SegWit watch-only account |
| `watch-only-account-v1.usdt-address-v1` | The account and, if the seller agrees, the wallet's USDT0 address on Arbitrum One |

- `bitkit://pubky-auth/setup` requires a claim; `bitkit://pubky-auth/signin` doesn't. A shop's link without a claim is approved without sharing anything.
- USDT is optional. Bitkit offers it only while USDT is enabled, reads the address again on approval and checks that it is the one the seller agreed to share. An address grants no spending authority; its public balance and history can be seen.

## Message

| Size | Value |
| ---: | --- |
| 1 | Message version, `0x02` |
| 84 | The account |
| 64 | The signature of the account statement |
| varies | This Bitkit's Pubky Dispatch certificate, as the identity signed it |
| 20 | The USDT address, only when shared |
| 64 | The signature of the USDT statement, only when shared |

The account is:

| Offset | Size | Value |
| --- | ---: | --- |
| 0 | 1 | Account version, `0x01` |
| 1 | 4 | BIP account index, unsigned big-endian |
| 5 | 1 | Address type, `0x00` for native SegWit |
| 6 | 78 | Base58Check-decoded extended public key, including its 4-byte version |

Bitkit's own app key signs both statements. Each signature covers the label and then every field, each after its length as 4 big-endian bytes:

| Label | Fields |
| --- | --- |
| `paykit-server/v1/watch-only-account` | request hash (32), seller public key (32), account (84) |
| `paykit-server/v1/usdt-address` | request hash (32), seller public key (32), address (20) |

The request hash binds a statement to one sign-in link, so it can't be moved to another.

## Delivery

- Bitkit sends the message first and approves the app afterwards. If sending fails, nothing is approved. When Pubky Ring manages the pubky, it's the other way round, see below. The server takes both in either order.
- bitkit-core encrypts the message for the link's relay channel, which depends on the claim's exact text.
- A relay failure doesn't say whether the message arrived. Trying again sends the same bytes, and a message that was delivered isn't sent again.

## When Pubky Ring manages the pubky

Paykit answers `NotSigner` then, and Ring approves the shop instead. The seller chooses what to share and taps Authorize as always.

1. Bitkit checks the link and the USDT address. A link that already carries `x-source`, `x-success`, `x-cancel` or `x-error`, or a fragment, is refused, because Ring wouldn't return to Bitkit. If Ring hasn't approved Bitkit itself yet, it does so first, since a server takes the message only from an app of the seller. Leaving the sheet ends that wait.
2. Bitkit saves the link and the seller's choice in the keychain and opens Ring with the shop's own link. The sheet goes back to Authorize. No account has been set up and nothing has been shared.
3. Ring's return goes on by itself, in the open sheet or in a new one: Bitkit sends the message and finishes the account's setup.

| Ring returns with | Bitkit |
| --- | --- |
| Success | Shares and shows the success screen |
| `dispatch-pending/unconfirmed` | Shares and asks to check the service |
| Cancel | Forgets the link without a message |
| `dispatch-refused/…` | Asks to sign in from the service again |
| Any other error | Asks to try again; the next tap opens Ring with the same link |

- The saved link is good for five minutes, as long as the server waits for the answers to it. A later approval, or one for a pubky that is no longer linked, shares nothing and asks to sign in from the service again.
- If sending fails, the next tap sends the same bytes again without Ring.
- If iOS closed Bitkit meanwhile, the return or the next start goes on with the saved link once Bitkit is unlocked. If Ring still had to approve Bitkit itself, the seller is asked to start again.
- Signing out forgets the link.

## Accounts

- New account indexes start at `1`, increase monotonically, and are never recycled. Bitkit names the account from the requesting service. The user can rename it later; the name is not shared.
- Each account remembers the shop it was last shared with: the app ID (`appId`, lowercase hex) and the seller's pubky (`sellerPubky`, without the `pubky` prefix). When that shop asks again, its account is preselected. A shop belongs to one account at a time. Accounts from before Paykit v0.2 name no shop and are picked by hand once.
- A new account is saved with its shop and loaded as authorizing before anything is sent. It becomes active when the approval completes, also when that happens after the user left; where Ring approved the shop, once the message was sent. A failure before the message was delivered returns it to pending and unloads it. After delivery it stays authorizing and tracked, and the shop's next link goes on with it.
- Account registration and address revelation finish before authorization. LDK's periodic sync fetches transaction history; a full wallet sync is not a prerequisite for delivering the authorization.
- Disabling tracking unloads the account from LDK Node at runtime. It does not delete persisted wallet state, the xpub, or the server's access.
- LDK Node starts without the accounts; Bitkit loads enabled active or authorizing accounts into the running node right after start, holding background time so the load survives the app closing. Electrum full scans use a batch size of `100` and stop gap of `1000`.
- Bitkit pre-reveals external receive indexes `0...999` for each tracked account. LDK then maintains a rolling stop-gap window: the first address with transaction history must be at or below index `999`, and after activity at index `n`, the next active index must be at or below `n + 1000` so there are never `1000` consecutive inactive addresses.
- After each node start, Bitkit reconciles persisted account state with LDK and restores the pre-revealed range. Accounts removed by a backup remain scheduled for unload until reconciliation succeeds, allowing transient failures to retry safely.
- Account metadata and monotonic allocation state are included in the existing encrypted wallet backup and use the same JSON field names on iOS and Android.
