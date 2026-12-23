@testable import Bitkit
import XCTest

final class ContactEditsTests: XCTestCase {
    private let alice = "pubky" + String(repeating: "a", count: 52)
    private let bob = "pubky" + String(repeating: "b", count: 52)
    private let carol = "pubky" + String(repeating: "c", count: 52)
    private let me = "pubky" + String(repeating: "y", count: 52)
    private let ring = "pubky" + String(repeating: "r", count: 52)

    func testOfTwoPhonesEditsOfAContactTheLaterOneStays() throws {
        let edits = try makeEdits()
        edits.save(profile("First"), of: alice, by: me, now: Date(timeIntervalSince1970: 1))
        let first = edits.all
        // Undone with the clock set back: the later save still counts as the later edit.
        edits.save(profile("Alice"), of: alice, by: me, now: Date(timeIntervalSince1970: 0.5))
        let undone = edits.all

        XCTAssertFalse(edits.merge(first))
        XCTAssertEqual(edits.all, undone)
        XCTAssertEqual(edits.edits(of: me)[alice]?.profile.name, "Alice")

        let later = [me: [alice: PubkyContactEdit(profile: profile("Later"), updatedAt: 2000)]]
        XCTAssertTrue(edits.merge(later))
        XCTAssertEqual(edits.all, later)
        XCTAssertFalse(edits.merge([me: [alice: PubkyContactEdit(profile: profile("Same time"), updatedAt: 2000)]]))
    }

    func testAnEditOnlyTheOtherPhoneHasIsTakenUnlessItsIdentityDeletedTheContact() throws {
        let edits = try makeEdits()
        edits.save(profile("Mine"), of: alice, by: me, now: Date(timeIntervalSince1970: 1))
        let theirs = PubkyContactEdit(profile: profile("Theirs"), updatedAt: 5)

        XCTAssertTrue(edits.merge(
            [me: [bob: theirs, carol: theirs], ring: [bob: theirs], "": [bob: theirs]],
            deleted: [me: [alice, bob]]
        ))

        XCTAssertEqual(edits.all, [
            me: [alice: PubkyContactEdit(profile: profile("Mine"), updatedAt: 1000), carol: theirs],
            ring: [bob: theirs],
        ])
    }

    func testAnEditOfNoKnownIdentityStaysWhenOnlyTheWalletsOwnIdentityDeletedItsContact() throws {
        let edits = try makeEdits()
        let theirs = PubkyContactEdit(profile: profile("Theirs"), updatedAt: 5)

        XCTAssertTrue(edits.merge(["": [bob: theirs, carol: theirs]], deleted: [me: [bob, carol], ring: [carol]], ownIdentity: me))

        XCTAssertEqual(edits.all, ["": [bob: theirs]])
    }

    func testAnEditOfNoKnownIdentityWaitsForTheFirstOneThatHasTheContact() throws {
        let edits = try makeEdits()
        let (one, other) = (PubkyContactEdit(profile: profile("Al")), PubkyContactEdit(profile: profile("Bobby")))
        edits.save(profile("Alice"), of: alice, by: me, now: Date(timeIntervalSince1970: 1))
        edits.merge(["": [alice: one, bob: other]])

        XCTAssertFalse(edits.claim([carol], for: ring))
        XCTAssertEqual(edits.edits(of: ring), [:])
        XCTAssertTrue(edits.claim([alice, bob], for: me))

        // Its own edit of a contact wins.
        let mine = [me: [alice: PubkyContactEdit(profile: profile("Alice"), updatedAt: 1000), bob: other]]
        XCTAssertEqual(edits.all, mine)
        // Another phone that never saw it claimed still carries it without its identity.
        XCTAssertFalse(edits.merge(["": [bob: other]]))
        XCTAssertEqual(edits.all, mine)
    }

    func testEditsKeptByAVersionBefore33GoToTheIdentityTheyWereKeptFor() throws {
        let stored = try JSONEncoder().encode([alice: profile("Alice")])
        for owner in [me, nil] {
            let defaults = try isolatedDefaults()
            defaults.set(stored, forKey: "pubkyContactProfileOverrides")
            defaults.set(owner, forKey: "pubky_profile_identity")

            let edits = ContactEdits(defaults: defaults)
            edits.moveOlderEdits()

            let expected = [owner ?? "": [alice: PubkyContactEdit(profile: profile("Alice"))]]
            XCTAssertEqual(edits.all, expected)
            defaults.removeObject(forKey: "pubky_profile_identity")
            edits.moveOlderEdits()
            XCTAssertEqual(edits.all, expected, "They keep their identity once it signed out")
        }
    }

    func testAnOlderBackupsEditsBelongToTheWalletsOwnIdentity() throws {
        let overrides = [alice: profile("Alice"), bob: profile("Bob")]
        let bobs = [ring: [bob: PubkyContactEdit(profile: profile("Bob"), updatedAt: 5)]]
        for (kind, identity) in [(PubkySessionBackupV1.Kind.localSeed, me), (nil, "")] {
            let backup = try MetadataBackupV1(
                version: 1, createdAt: 1, tagMetadata: [], cache: JSONDecoder().decode(AppCacheData.self, from: Data("{}".utf8)),
                pubkySession: kind.map { PubkySessionBackupV1(kind: $0) }, pubkyContactProfileOverrides: overrides, pubkyContactEdits: bobs
            )

            let edits = BackupService.contactEdits(of: backup) { me }

            // An entry the field with identities holds too is not read again.
            XCTAssertEqual(edits, bobs.merging([identity: [alice: PubkyContactEdit(profile: profile("Alice"))]]) { $1 })
        }
    }

    func testRingContactsJoinPerIdentityWithoutTheDeletedOnes() throws {
        let contacts = try RingContacts(defaults: isolatedDefaults())
        let mine = [me: [RingContact(publicKey: alice, name: "Alice"), RingContact(publicKey: bob, name: "Bob")]]
        XCTAssertTrue(contacts.merge(mine))

        XCTAssertTrue(contacts.merge(
            [me: [RingContact(publicKey: alice, name: "Al"), RingContact(publicKey: carol, name: "Carol")]], deleted: [me: [bob]]
        ))

        XCTAssertEqual(contacts.all, [me: [RingContact(publicKey: alice, name: "Al"), RingContact(publicKey: carol, name: "Carol")]])
    }

    func testARingContactDeletedHereComesBackOnlyFromAPhoneThatKnowsTheDeletion() throws {
        let contacts = try RingContacts(defaults: isolatedDefaults())
        let theirs = [me: [RingContact(publicKey: alice, name: "Alice"), RingContact(publicKey: bob, name: "Bob")]]

        contacts.merge(theirs, deleted: [me: [bob]], deletedThere: [:])
        XCTAssertEqual(contacts.all, [me: [RingContact(publicKey: alice, name: "Alice")]])

        // It has the deletion and still the contact, as one the user added back: this phone only carries the list.
        contacts.merge(theirs, deleted: [me: [bob]], deletedThere: [me: [bob]])
        XCTAssertEqual(contacts.all, theirs)
    }

    func testAnEditDatedAsLateAsCanBeIsStillEdited() throws {
        let edits = try makeEdits()
        edits.merge([me: [alice: PubkyContactEdit(profile: profile("Theirs"), updatedAt: .max)]])

        edits.save(profile("Mine"), of: alice, by: me)

        XCTAssertEqual(edits.all, [me: [alice: PubkyContactEdit(profile: profile("Mine"), updatedAt: .max)]])
    }

    private func profile(_ name: String) -> PubkyProfileData {
        PubkyProfileData(name: name, bio: "", image: nil, links: [], tags: [])
    }

    private func makeEdits() throws -> ContactEdits {
        try ContactEdits(defaults: isolatedDefaults())
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let name = "ContactEditsTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }
}
