# Paykit clock changes — manual fault injection

Device-clock control is not provided by the journey runner's capability table. Run these checks on disposable test identities and test wallets using a device or isolated environment whose clock can be changed without changing the developer host clock.

## Setup

Create a fresh wallet and a matching Pubky identity, save a contact, and link a second test identity for private payments. Record the profile, contact, receiving address, and wallet balance. Cover both a local-secret identity and a Ring-owned identity selected from the shared identity list. Enable notifications and accept a recurring subscription with a known UTC billing boundary.

On iOS, Ring identities are selected from the shared identity list. There is no relay waiting screen. Android still uses its platform-specific Ring authorization flow, so adapt identity-selection steps without asserting the removed iOS relay behavior.

## Clock skew and recovery

1. Move the test clock one month forward. Relaunch Bitkit and attempt a Paykit operation. An authentication failure is allowed; the app must not treat it as authorization to erase the saved identity, contacts, or wallet.
2. Attempt to restore the session while the clock is wrong. Restore the correct clock and retry, then relaunch. If a grant has expired or been revoked, select the same Ring-owned identity again. Do not sign out or reset the wallet as part of recovery.
3. Verify that the original contact, profile, receiving address, and balance are still present, and that private payment requests can be exchanged again. A new payment must still require normal approval.
4. Repeat with a backward clock change. After correcting the clock, verify that identity publication and payment-request presentation retry normally instead of waiting for the old future timestamp.
5. After a failed restoration, open the profile from the home header. It must open the existing profile, not the Ring chooser. Correct the clock and use Retry if needed; the same identity must recover and preserve the profile and contact labels.
6. Separately exercise an explicit switch to a different Ring-owned identity. If the new session initializes successfully, the previous identity's name, avatar, and contact labels must not appear, even if its profile cannot load. If initialization fails during the switch, the previous identity, name, avatar, and contact labels must remain after relaunch; correct the clock or connection and retry the switch. Also verify normal explicit sign-out and identity switching.

## Travel, daylight saving, and reminders

1. Keep automatic date/time enabled and change only the timezone between America/New_York, Pacific/Kiritimati, and Pacific/Pago_Pago. Authentication and the subscription's UTC billing boundary must remain unchanged; local date/time labels may change.
2. Include a subscription spanning a daylight-saving transition. Verify the agreed UTC boundary rather than assuming the local wall-clock hour stays constant.
3. Schedule a reminder, then move the clock backward before it is due. It must not announce that payment is due while the device's current time is before that billing boundary.
4. Restore the correct clock and verify reminders still work. On Android, WorkManager delivery is best effort and may be delayed by retry backoff or OS scheduling; this check does not require exact delivery to the second.
5. While a payment request is pending, move the clock forward past its expiry and back. Record
   whether it shows Expired while the clock is ahead, and whether it is payable again once the clock
   is correct and its real expiry has not passed.
6. Tap a due subscription reminder with Bitkit open, then repeat with Bitkit closed before the tap.
   On Paykit v0.2 the tap opens Subscriptions after unlock; open the subscription and verify Pay
   (`SubscriptionPay`) opens the Payment Request sheet (`PaymentRequestSheet`) for its exact unpaid
   period. Record tap-to-screen timing separately from wallet open and unlock.
7. Pay that period, then verify its reminder is gone and the next one is scheduled for the following
   billing boundary. Cancel the subscription and verify no further reminder is posted.
8. Open a due period whose payment cannot be made (insufficient balance) and tap Pay on its sheet.
   If Paykit refuses it, the toast "This request can't be paid right now. Nothing was sent." shows
   and the sheet stays open; if the payment fails, the sheet closes with "Your payment didn't go
   through. Nothing was sent." (`PaymentRequestFailedToast`). Record which. The sheet must not
   reopen by itself, and the period must stay payable from the subscription detail.

These steps describe the remaining manual verification. Unit tests cover injected restoration failures, state preservation, retry timing, UTC recurrence, and notification scheduling; they do not replace a live grant-session clock-change test.

## Connection loss and saved identity recovery

Network fault injection is not provided by the journey capability table. Use a disposable wallet with a saved local identity, then repeat with a Ring-owned shared identity.

1. Record the profile name, public key, contacts, receiving address, and wallet balance while online.
2. Disable both Wi-Fi and mobile data on the test device, force-stop Bitkit, and reopen it. Wait for session restoration to fail. The cached name must remain. Tap the profile header: verify the rendered screen contains the Retry button (`ProfileRetry`), not signup or the Ring chooser, even with a different identity available in Ring. A `.profile` navigation route alone does not prove this. Repeat with a saved identity that has no cached name and after the disconnected-profile toast has been dismissed.
3. Re-enable connectivity while leaving Bitkit open on the profile screen. On iOS, the first eight temporary restoration deferrals retry after roughly 4–6 seconds each; persistent failure then backs off from ten seconds with jitter to a maximum three-minute delay. These delays start after each attempt returns, not while the SDK is still waiting for a lock or an uncertain write. Reconnecting or foregrounding the app starts a fresh retry schedule. Verify that the same identity and contact list recover without selecting the Ring identity again, signing out, or restarting the app. If the saved grant is expired or revoked, recovery may sign in again with the shared Ring secret. Identity selection is required only when that secret is unavailable or invalid.
4. Repeat using the profile's Retry button after restoring connectivity; it must restore authentication as well as load the profile. While session restoration or the profile fetch is pending, show the ProfileLoading indicator instead of the failure message and Retry button. If restoration fails again, stop loading and show Retry; preserve any already loaded profile while refreshing. Then repeat the failed startup and restore connectivity while Bitkit is backgrounded. Return to the foreground from a profile/contact screen and verify the same recovery. Resume must work from any screen, not only Home.
5. Separately start an explicit identity switch while recovery is pending and select a Ring-owned identity. A late restoration result must not replace that selection. Repeat after leaving the identity list with Back, then retry or foreground the app. Recovery must remain available, and explicit sign-out or wallet reset must not be undone by a pending restoration. Also let a pending Ring sign-in fail after sign-out or reset has completed; relaunching or foregrounding must not restore the old Ring identity.

Both platforms retry automatically on connectivity restoration and app resume. iOS also retries while foregrounded and unauthenticated, so recovery does not depend on a new network-path callback. Its bounded short retry window applies only to temporary deferrals; other failures retain exponential backoff. Recovery, absent saved credentials or a changed identity ends the loop, and backgrounding or starting wallet restoration cancels it. Keep a device offline long enough to reach the capped delay, then verify recovery on reconnect. Also verify that a wallet with no Pubky identity, or one after sign-out, does not keep retrying. A valid saved session must recover without another identity-selection or authorization step. An expired or revoked grant may recover with the shared Ring secret; the platform's Ring flow is needed only when that secret is unavailable or invalid.
