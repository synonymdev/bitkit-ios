# Pubky auth

This suite covers the uniquely targetable `bitkit://pubky-auth/setup` and `bitkit://pubky-auth/signin` OS handoffs into Bitkit. Both carry the grant-auth requester fields and normalize to `pubkyauth://signin_grant`; `/setup` is Paykit setup and requires a Bitkit claim, `/signin` is a plain grant sign-in (`open-signin-link.xml`). They are the only Pubky requests accepted from an OS link. `lightning:`/`lnurl*:`-prefixed raw Pubky auth and signup requests are rejected before authorization.
It stops at explicit watch-only consent and never authorizes or exports account material.
`share-receiving-details.xml` checks the consent to share a watch-only account and, optionally, the USDT address with a Paykit Server. It cancels before Authorize.
Bitkit retains links delivered during startup, restoration, or PIN entry and presents consent only after the main wallet UI is available.
A sign-in link keeps its place when another link arrives: `signin-with-second-link.xml` checks that a payment link opened on the PIN screen in either order, or over the open authorization sheet, opens only after that sheet closes.
`signin-expected-pubky.xml` checks a sign-in link that names the pubky it must be approved with (`spk`): this wallet's pubky opens the authorization sheet, another pubky is refused with a message naming it, and a repeated or malformed `spk` is an invalid request. Nothing is authorized.
`signin-unreadable-app-request.xml` checks that a sign-in link with a Pubky Dispatch app request Bitkit can't read is an invalid request, not an ordinary sign-in. Nothing is authorized.
`shop-approved-in-ring.xml` checks a Paykit Server's sign-in link for a pubky that Pubky Ring manages: Ring approves it, and Bitkit shares the account afterwards, also when Bitkit was closed meanwhile. It is the one journey here that needs Pubky Ring, and it completes the authorization.
`authorized-apps.xml` checks the list of the apps connected to this pubky, their details, and that a disconnected Paykit Server can't request payments anymore. It needs a server that was approved from this phone.

## Preconditions

- Build and run Bitkit with `E2E_BUILD`.
- Complete wallet onboarding.
- Create a Pubky profile in Bitkit so the wallet has a local identity secret.

The journeys use syntactically valid dummy requests and don't contact their relay unless the authorization flow is completed. A link with a Bitkit claim is only accepted with a shop's own request, so `open-watch-only-link.xml` and `share-receiving-details.xml` need sign-in links from a Paykit Server on Paykit v0.2.

## Grant signup

- `grant-signup.xml` checks consent, cancellation, homeserver registration, and profile setup for a fresh identity.
- `grant-signup-existing-identity.xml` checks approval with an existing identity without opening profile setup.
- `grant-signup-rejected-code.xml` checks the message for a signup code the homeserver refuses, and that no identity is created.

The first two require a fresh `pubkyauth://signup_grant` URL from a controlled requesting app, a reachable
homeserver and authorization relay, and a valid invite when required. The new-identity fixture
uses ordinary app permissions without a Bitkit companion claim. The rejected-code journey instead
needs a URL whose signup token that homeserver refuses, such as the token of a link another wallet
already completed.

Deliver each grant signup request through the main wallet scanner: copy the complete URL to the
device clipboard, tap **Scan**, then **Paste**, and allow clipboard access if prompted. Camera
permission is not required for Paste. Use this route on both platforms; iOS does not register the
raw `pubkyauth` scheme for OS link delivery.
