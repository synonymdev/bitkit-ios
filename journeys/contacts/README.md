# Contacts

On Paykit v0.2 a contact is a peer the open Paykit wallet keeps, which alone lets it write to this
wallet. Deleting one removes the kept peer and its reply permission and blocks nobody; adding a
blocked peer unblocks it. Contacts need the open wallet: while it is closed (a cancelled or failed
start) Contacts shows the loading error with Retry (`ContactsRetry`), which starts the wallet again,
and a delete fails with "Failed to delete contact". A pubky linked from Pubky Ring has contacts
like one created in Bitkit. While Ring manages it and has not approved Bitkit, Retry opens Ring to ask.

Every journey here needs a build with Paykit UI enabled (`PaykitFeatureFlags.isUIAvailable` set to
true); with it off, Contacts and its screens show Coming Soon (`ComingSoon`).

`link-contact-after-resume.xml` checks saving a new contact, leaving and reopening Bitkit, and
finding the contact once, without adding it again, and reaching Request. It requires two disposable
identities.

`contact-pay-private-link-pending.xml` checks that a saved contact is paid only through its private
list: while the contact has not saved this wallet back, Bitkit waits up to 12 seconds and then says
that it is still setting up a private connection, and the list is paid once both sides have saved
each other. A device clock that is behind shows an error. The contact's public endpoints are paid in
none of these. It requires two disposable identities.

Paying a contact without a request needs a build with `PaykitFeatureFlags.canPayWithoutRequest` set to
true on a Paykit release that carries pay-without-request (pubky/paykit-rs#956). With the flag off, as
in every build today, Contact Detail's Pay opens Request or Pay
with its Pay disabled, Add Contact shows no Pay, Send offers no contact to pay, and
`contact-pay-private-link-pending.xml` does not apply. iOS has no counterpart of Android's
`contact-pay-font-scale-recreation.xml`: a Dynamic Type change does not recreate the screen.

`save-during-endpoint-discovery.xml` checks that Add Contact saves while the peer's public endpoint
lookup is slow, and offers Pay only once a payable endpoint is found (with `canPayWithoutRequest`).

`delete-newly-saved-contact.xml` checks deletion directly from Contact Saved and adding that
contact again. Deleted contact screens must not remain in Back history.

`delete-contact-from-edit.xml` checks deleting from Edit Contact: progress while the delete runs,
the Contact deleted toast, then Contacts.

`contact-photo-restore.xml` checks that a photo picked in Edit Contact comes back after the wallet is
reset and restored. The photo is an encrypted entry of its own in the wallet backup, and nothing is
uploaded to the homeserver.

`contacts-entry-points.xml` checks onboarding without an identity and the authenticated
Contacts list. It has not yet been ported to Android.

The import journeys (`import-all-contacts.xml`, `import-selected-contacts.xml`,
`import-friend-count.xml`) need a disposable Pubky Ring identity with follows: the import is offered
after adopting it, and finishes on Profile.
`ContactImportUITests.swift` drives the import screens through the `-contact-import-ui-test` fixture,
whose follows are saved through a Paykit contacts host the fixture holds.

`import-friend-count.xml` checks that the import preview count uses plural forms: "1 friend" for one
follow, "N friends" otherwise, and the locale's own forms in Russian.
