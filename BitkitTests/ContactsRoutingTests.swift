@testable import Bitkit
import XCTest

@MainActor
final class ContactsRoutingTests: XCTestCase {
    private let ownKey = "pubky1rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
    private let contactKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"

    func testAContactLinkWaitsForTheWalletOnlyWithinItsLimit() async throws {
        var checks = 0
        let opened = try await awaitContactLinkWallet(limit: .seconds(5), poll: .milliseconds(1), isOpen: {
            checks += 1
            return checks >= 3
        }, isTakeoverPending: { false })
        XCTAssertEqual(opened, .open)

        let held = try await awaitContactLinkWallet(limit: .seconds(5), isOpen: { false }, isTakeoverPending: { true })
        XCTAssertEqual(held, .takeoverPending, "A takeover question stops the wait at once")

        let timedOut = try await awaitContactLinkWallet(
            limit: .milliseconds(20),
            poll: .milliseconds(5),
            isOpen: { false },
            isTakeoverPending: { false }
        )
        XCTAssertEqual(timedOut, .timedOut)

        var wanted = true
        do {
            _ = try await awaitContactLinkWallet(limit: .seconds(5), poll: .milliseconds(1), isWanted: { wanted }, isOpen: {
                wanted = false
                return false
            }, isTakeoverPending: { false })
            XCTFail("A link that is no longer wanted stops waiting")
        } catch is CancellationError {}
    }

    func testPastedOwnKeyOpensProfile() {
        XCTAssertEqual(resolvePastedPubkyRoute(input: ownKey, ownPublicKey: ownKey, contacts: [], isEnabled: true), .profile)
    }

    func testPastedSavedContactOpensItsDetail() {
        for input in [contactKey, "  \(contactKey)\n"] {
            XCTAssertEqual(
                resolvePastedPubkyRoute(input: input, ownPublicKey: ownKey, contacts: [makeContact(contactKey)], isEnabled: true),
                .contactDetail(publicKey: contactKey)
            )
        }
    }

    func testPastedUnknownKeyOpensAddContact() {
        for input in [contactKey, "bitkit://contact?pubky=\(contactKey)"] {
            XCTAssertEqual(
                resolvePastedPubkyRoute(input: input, ownPublicKey: ownKey, contacts: [], isEnabled: true),
                .addContact(publicKey: contactKey)
            )
        }
    }

    func testPastedInputThatIsNoKeyIsNotRouted() {
        XCTAssertNil(resolvePastedPubkyRoute(input: "not-a-pubky", ownPublicKey: nil, contacts: [], isEnabled: true))
    }

    func testPubkyKeysAreNotRoutedWhileContactsAreOff() {
        XCTAssertNil(resolvePastedPubkyRoute(input: contactKey, ownPublicKey: nil, contacts: [makeContact(contactKey)], isEnabled: false))
        XCTAssertNil(resolvePubkyRoute(input: ownKey, ownPublicKey: ownKey, contacts: [], isEnabled: false))
    }

    func testPendingImportIsDiscardedOnlyWhenLeavingTheImportFlow() {
        XCTAssertTrue(shouldDiscardPendingImport(currentRoute: .contactImportOverview, destination: .contacts))
        XCTAssertTrue(shouldDiscardPendingImport(currentRoute: .contactImportSelect, destination: nil))
        XCTAssertFalse(shouldDiscardPendingImport(currentRoute: .contactImportOverview, destination: .contactImportSelect))
        XCTAssertFalse(shouldDiscardPendingImport(currentRoute: .contacts, destination: .profile))
    }

    func testMissingPendingImportFallsBackToContacts() {
        XCTAssertEqual(fallbackRouteForMissingPendingImport(hasPendingImport: false), .contacts)
        XCTAssertNil(fallbackRouteForMissingPendingImport(hasPendingImport: true))
    }

    func testRemovingAContactReturnsToTheContactsOverview() {
        let navigation = NavigationViewModel()
        navigation.path = [.settings, .contacts, .contactDetail(publicKey: contactKey), .editContact(publicKey: contactKey)]
        navigation.returnToContactsAfterRemoving(publicKey: contactKey)
        XCTAssertEqual(navigation.path, [.settings, .contacts])

        navigation.path = [.contactSaved(publicKey: contactKey), .addContact(publicKey: ownKey)]
        navigation.returnToContactsAfterRemoving(publicKey: contactKey)
        XCTAssertEqual(navigation.path, [.contacts, .addContact(publicKey: ownKey)])
    }

    func testContactRoutesCountAsPubkyIdentityRoutes() {
        for route in [
            Route.contacts, .contactDetail(publicKey: contactKey), .contactSaved(publicKey: contactKey),
            .addContact(publicKey: contactKey), .editContact(publicKey: contactKey), .contactImportOverview, .contactImportSelect,
        ] {
            XCTAssertTrue(route.isPubkyIdentityRoute, "\(route)")
        }
        XCTAssertFalse(Route.contactActivity(publicKey: contactKey).isPubkyIdentityRoute)
    }

    func testAdoptionWithContactsOffOpensProfileWithoutDiscovery() async {
        let profile = PubkyProfileManager()
        let contacts = DiscoveryCountingContactsManager()
        let destination = await PubkyChoiceView.destinationAfterAdoption(
            of: makeContact(ownKey).profile,
            pubkyProfile: profile,
            contactsManager: contacts,
            isContactsEnabled: false
        )
        XCTAssertEqual(destination, profile.isProfileSetupPending ? nil : .profile)
        XCTAssertEqual(contacts.preparedImports, 0)
    }

    func testAdoptionOfAKeyNoLongerSignedInAfterDiscoveryOpensNothing() async {
        let profile = PubkyProfileManager()
        let contacts = DiscoveryCountingContactsManager()
        let destination = await PubkyChoiceView.destinationAfterAdoption(
            of: makeContact(ownKey).profile,
            pubkyProfile: profile,
            contactsManager: contacts,
            isContactsEnabled: true
        )
        XCTAssertNil(destination, "No identity is signed in once discovery ends, so nothing opens")
        XCTAssertFalse(contacts.hasPendingImport)
    }

    func testAdoptionOfARingIdentityOffersNoImport() async {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, ownKey)
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        let contacts = DiscoveryCountingContactsManager()

        _ = await PubkyChoiceView.destinationAfterAdoption(
            of: makeContact(ownKey).profile,
            pubkyProfile: profile,
            contactsManager: contacts,
            isContactsEnabled: true
        )

        XCTAssertEqual(contacts.preparedImports, 0)
    }

    func testAContactLinkFailsAtOnceForARingIdentity() async {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, ownKey)
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        profile.isInitialized = true
        let contacts = DiscoveryCountingContactsManager()

        do {
            _ = try await preparePubkyContactLink(profile: profile, contacts: contacts)
            XCTFail("A Ring identity's contact link must fail")
        } catch {
            XCTAssertEqual(error as? ContactsManagerError, .ringIdentity)
        }
    }

    private func makeContact(_ publicKey: String) -> PubkyContact {
        PubkyContact(
            publicKey: publicKey,
            profile: PubkyProfile(publicKey: publicKey, name: "Alice", bio: "", imageUrl: nil, links: [], status: nil)
        )
    }
}

@MainActor
private final class DiscoveryCountingContactsManager: ContactsManager {
    private(set) var preparedImports = 0

    override func prepareImport(profile: PubkyProfile?, publicKey: String) async -> Bool {
        preparedImports += 1
        return false
    }
}
