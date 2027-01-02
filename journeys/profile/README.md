# Profile

Contact payments have no setting: Settings shows no private or public payment toggles, which `create-profile.xml` checks.

`delete-profile.xml` verifies visible progress and completion when deleting a disposable profile. Use a test identity that may be deleted.

`delete-profile-with-subscriptions.xml` verifies that the question names the subscriptions, that Cancel leaves them, and that both sides' subscriptions end with the profile. It needs a second Bitkit wallet.

Before a deletion, Bitkit ends every subscription still running, those the identity pays and those it created, and waits until each end is recorded and the other side has it. The question before the deletion says so. Where one can't end, as with a Ring identity, or didn't within 30 seconds, nothing of the profile is deleted.

Bitkit deletes the profile first, then the contacts as far as possible, then signs out. `profile-cleanup-failure.xml` checks that a refused profile deletion stops there, and that a contact that can't be removed doesn't.

During profile deletion, the automatic contact refresh must not start new work. After a failed deletion, normal automatic work must resume for the retained identity. A controlled deletion failure needs gates beyond the journey runner capabilities; this remains a manual check rather than a timed deletion guarantee.

Hold an admitted profile delete, then attempt Ring adoption, identity creation, Disconnect or session-backup restoration. Each must be refused before changing credentials or the active session; cancellation must not release that protection before admitted deletion work drains. After failure, verify identity operations and a new deletion attempt work again. Separately revoke the original session with a controlled hook, release cleanup, and verify the old attempt does not clear another owner's contacts, profile or session. Repeat with a new session for the same key and inspect remote profile state, not only navigation. These checks require session-replacement and operation gates beyond the journey runner capabilities.

With a contact link held during deletion, let deletion succeed and verify that the retained link opens the public contact profile while signed out, without a QR error or a private contact-list read. For failed deletion, hold contact preparation until after cleanup fails, then release it and verify that the retained link retries once preparation is available without a repeated error loop. Controlling this ordering requires preparation and cleanup-failure gates beyond the journey runner capabilities.

`unlink-ring-pubky.xml` verifies that a pubky adopted from Pubky Ring shows "Unlink pubky" instead of "Delete Profile" in Edit Profile, returns to profile onboarding after unlinking, and stays available in Pubky Ring. It needs Pubky Ring on the same simulator, signed by the same Apple team, which is not a listed capability. Use a disposable Ring identity; a profile created in Bitkit keeps "Delete Profile", covered by `delete-profile.xml`.

`ring-removes-bitkit.xml` verifies that Bitkit says so once when Pubky Ring removed it from a pubky Ring manages, shows the profile as disconnected without signing in again by itself, and connects again only through a new approval in Pubky Ring. It needs the same Pubky Ring set-up as `unlink-ring-pubky.xml`, with an identity Ring manages and approved for Paykit.

`signup-create-profile.xml` verifies that signup through staging.pubky.app can finish profile creation without a false Profile Error toast. Use a fresh, unfunded test wallet and keep the app process alive. The profile must use the same public key as the authorized signup.

Delayed or failed session restoration requires network fault injection, which is not a journey-runner capability; see the PR manual checks.

For a saved identity, inject a temporary import failure (`concurrent_update`, `shared_state_busy`, or a transport failure) during cold start. Verify that no "Session expired" toast appears, the saved credentials remain, and recovery succeeds after the temporary failure ends. A genuinely invalid session must still produce the existing expiry feedback.

For the reported background-resume case, verify returning directly to Profile with the process still alive, then repeat after the OS recreates the process. A delay in session recovery must keep the saved identity on the profile loading/retry screen rather than show profile onboarding.

On iOS, open a saved contact's link while a stored identity's session restoration is held, deferred or failed. The link must stay pending without opening Add Contact, reading private contacts or showing a QR error. Restore the session and verify that the retained link opens the saved contact once contacts are ready, without opening the link again. With no stored identity, including after successful profile deletion, the public contact must still open read-only without granting authentication. A cached profile name alone is not a stored identity. These checks require restoration and network-failure gates beyond the journey runner capabilities.

`create-profile.xml` records the name-only saving interval and checks the saved name after reopening and relaunching. Use a fresh unfunded identity per run and record the exact app/SDK revisions and network. With controlled network fault injection, block direct UDP while keeping the configured HTTP relays and homeserver reachable; saving should still complete. Reject the required profile write separately and verify saving reports failure instead of navigating to Pay Contacts. Fault injection is a manual check beyond journey-runner capabilities.

`edit-pubky-app-profile.xml` checks that Edit Profile presents the profile as the public pubky.app profile and that a name edit is saved and survives a relaunch. Use an identity whose pubky.app profile you can open on pubky.app; checking the edit there, and an edit made in pubky.app while Bitkit is open, are manual checks beyond journey-runner capabilities.

On iOS, the restart check waits for the full profile (`ProfileViewName`). A matching `ProfileCachedName` during loading does not complete that check. Record an unfinished load separately from a loaded profile with a missing or incorrect name.

`profile-link-validation.xml` checks that Add Link in Edit Profile shows an inline error and keeps Save disabled for a link pubky.app would refuse, and accepts a bare domain. The 100-code-point label and 300-code-point URL limits, and an already-stored invalid link blocking the profile save, are manual checks: long values cannot be typed reliably on a device, and an invalid stored link needs a profile written outside the current app.
