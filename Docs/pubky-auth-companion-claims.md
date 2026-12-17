# Bitkit Pubky Auth companion claims

Bitkit can authorize a Pubky session and share a watch-only Bitcoin account with it. The request explicitly selects the material to share; homeserver write permissions alone never imply key export.

## Request

- The Pubky Auth URL includes exactly one `x-bitkit-claim` parameter containing a dot-separated list of requested items. The one item Bitkit supports is `watch-only-account-v1`, a watch-only account. The exact value is retained for signing and relay-channel derivation.
- `paykit-access-v1` was the Paykit v0.1 delegated-key claim, and `usdt-address-v1` shared a USDT receiving address. Paykit v0.2 removed the identity-wide Paykit key, so Bitkit rejects both as unsupported claims, alone or combined, before anything is prepared or sent.
- The capability is `/pub/paykit/:rw`.
- Empty, unknown, or duplicate items and duplicate companion-claim parameters are rejected. Ordinary Pubky Auth without a companion claim shares only the session.
- Watch-only approval creates a fresh native-SegWit account. New account indexes start at `1`, increase monotonically, and are never recycled. Retrying the same logical auth request reuses its incomplete account even if query parameters are reordered.
- Bitkit automatically names the account from the requesting service. The user can rename it later. The local name is not disclosed in the claim.

## Claim payload

The watch-only payload is 84 bytes:

| Offset | Size | Value |
| --- | ---: | --- |
| 0 | 1 | Claim version, `0x01` |
| 1 | 4 | BIP account index, unsigned big-endian |
| 5 | 1 | Address type, `0x00` for native SegWit |
| 6 | 78 | Base58Check-decoded extended public key, including its 4-byte version |

Bitkit passes the exact requested list as `claim_type` and the payload to bitkit-core's `approveAuthWithCompanionClaim` API. The SDK appends a 64-byte Ed25519 signature, encrypts the claim, delivers it in one companion relay response, and only then approves normal Pubky Auth.

The signature input is the byte concatenation:

```text
UTF8("x-bitkit-claim|" || claim_type || "|")
|| SHA256(decoded_auth_request_secret)
|| unsigned_claim_bytes
```

`decoded_auth_request_secret` is the raw 32-byte value produced by base64url-no-pad decoding the URL's `secret` parameter, not UTF-8 text.

The server verifies the signature with the creator's Pubky Ed25519 public key from the authenticated session. Binding the signature to the request secret prevents a valid signed claim from being moved to a different request; possession of the relay secret alone is insufficient to substitute an attacker's xpub.

## Delivery and lifecycle

- The companion channel is `base_relay/{base64url_no_pad(BLAKE3(UTF8(claim_type || "|") || secret))}`.
- The SDK encrypts the signed claim with the auth request secret using XSalsa20-Poly1305 and delivers it before approving the Pubky grant. The SDK owns relay transport and cryptography.
- Bitkit persists the account before delivery and reuses the same account index and unsigned xpub payload when retrying an incomplete setup. Each attempt may create new encrypted relay messages; delivery is not guaranteed exactly once.
- For new watch-only accounts, Bitkit durably marks and loads the account as authorizing before calling the SDK. Successful approval marks it active and leaves tracking enabled. An initial preparation or companion-delivery failure returns it to pending and unloads it again. Reauthorization of an already active account does not change this state.
- Account registration and address revelation finish before authorization. LDK's periodic sync fetches transaction history; a full wallet sync is not a prerequisite for delivering the authorization.
- If the SDK reports that companion delivery succeeded but grant approval failed, Bitkit leaves the new account authorizing and tracked. The same conservative state is retained if local activation persistence fails after the SDK returns success. Retrying uses the same account and xpub payload; retry failures keep the account tracked so Bitkit does not lose visibility into addresses the server may already have derived.
- Disabling tracking unloads the account from LDK Node at runtime. It does not delete persisted wallet state, the xpub, or the server session.
- LDK Node starts without the accounts; Bitkit loads enabled active or authorizing accounts into the running node right after start, holding background time so the load survives the app closing. Electrum full scans use a batch size of `100` and stop gap of `1000`.
- Bitkit pre-reveals external receive indexes `0...999` for each tracked account. LDK then maintains a rolling stop-gap window: the first address with transaction history must be at or below index `999`, and after activity at index `n`, the next active index must be at or below `n + 1000` so there are never `1000` consecutive inactive addresses.
- After each node start, Bitkit reconciles persisted account state with LDK and restores the pre-revealed range. Accounts removed by a backup remain scheduled for unload until reconciliation succeeds, allowing transient failures to retry safely.
- Account metadata and monotonic allocation state are included in the existing encrypted wallet backup and use the same JSON field names on iOS and Android.
