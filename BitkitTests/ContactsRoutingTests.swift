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

        wanted = true
        do {
            _ = try await awaitContactLinkWallet(limit: .seconds(5), isWanted: { wanted }, isOpen: {
                wanted = false
                return true
            }, isTakeoverPending: { false })
            XCTFail("A wallet that opened after a sign-out answers no link")
        } catch is CancellationError {}
    }

    func testOnlyAContactLinkWaitsForTheMainView() async throws {
        var prepared = 0
        let router = ContactLinkRouter(isPaykitUIEnabled: { true }) { _, _, _, _, _ in
            prepared += 1
            return true
        }
        let app = AppViewModel()
        let profile = PubkyProfileManager()
        profile.isInitialized = true
        var routes = 0
        func handle() async {
            await router.handle(app: app, profile: profile, contacts: ContactsManager()) { routes += 1 }
        }

        try app.retainDeepLink(XCTUnwrap(URL(string: "bitcoin:bcrt1qtest")))
        await handle()
        XCTAssertEqual(routes, 1, "A link delivered while the scene is inactive routes as it always has")

        try app.retainDeepLink(XCTUnwrap(URL(string: "bitkit://contact?pubky=\(contactKey)")))
        await handle()
        XCTAssertEqual(prepared, 0, "A contact link waits until the main view is shown")
        router.mounted()
        await handle()
        for _ in 0 ..< 50 where routes < 2 {
            await Task.yield()
        }
        XCTAssertEqual(routes, 2)
    }

    func testAProfileDeletionEndsAContactLinksPreparationAndItsEndRestartsIt() async throws {
        let gate = PreparationGate()
        let router = ContactLinkRouter(isPaykitUIEnabled: { true }) { _, _, _, _, isCurrent in
            await gate.pass()
            return isCurrent()
        }
        let app = AppViewModel()
        let profile = PubkyProfileManager()
        profile.isInitialized = true
        profile.publicKey = ownKey
        profile.authState = .authenticated
        let contacts = ContactsManager()
        try app.retainDeepLink(XCTUnwrap(URL(string: "bitkit://contact?pubky=\(contactKey)")))
        var routes = 0
        func handle() async {
            await router.handle(app: app, profile: profile, contacts: contacts) { routes += 1 }
        }
        router.mounted()

        await handle()
        for _ in 0 ..< 50 where gate.started < 1 {
            await Task.yield()
        }
        try await profile.performProfileDeletion {
            await handle()
            gate.open()
            for _ in 0 ..< 50 {
                await Task.yield()
            }
        }
        XCTAssertEqual(routes, 0, "A deletion ends the preparation under way")
        XCTAssertEqual(gate.started, 1, "No preparation starts during a deletion")

        gate.isHolding = false
        await handle()
        for _ in 0 ..< 50 where routes == 0 {
            await Task.yield()
        }
        XCTAssertEqual(routes, 1, "The deletion's end prepares the link again")
    }

    func testAContactLinkRoutesOnlyIfItsViewAndSessionOutlastItsPreparation() async throws {
        let gate = PreparationGate()
        let router = ContactLinkRouter(isPaykitUIEnabled: { true }) { _, _, _, _, isCurrent in
            await gate.pass()
            return isCurrent()
        }
        let app = AppViewModel()
        let profile = PubkyProfileManager()
        profile.isInitialized = true
        profile.publicKey = ownKey
        profile.authState = .authenticated
        let contacts = ContactsManager()
        try app.retainDeepLink(XCTUnwrap(URL(string: "bitkit://contact?pubky=\(contactKey)")))
        var routes = 0
        func handle() async {
            await router.handle(app: app, profile: profile, contacts: contacts) { routes += 1 }
        }
        func settle(until done: () -> Bool = { false }) async {
            for _ in 0 ..< 50 where !done() {
                await Task.yield()
            }
        }

        router.mounted()
        await handle()
        await settle { gate.started == 1 }
        router.unmounted()
        gate.open()
        await settle()
        XCTAssertEqual(routes, 0, "A link whose view left behind the app lock routes nothing")

        router.mounted()
        await handle()
        await settle { gate.started == 2 }
        profile.publicKey = contactKey
        gate.isHolding = false
        gate.open()
        await settle { routes > 0 }
        XCTAssertEqual(routes, 1, "The link routes once, prepared again for the session now, not for the one that ended")
    }

    func testRepeatedCallsShareOnePreparationAndANewerLinkReplacesIt() async throws {
        let gate = PreparationGate()
        var prepared: [URL] = []
        let router = ContactLinkRouter(isPaykitUIEnabled: { true }) { url, _, _, _, isCurrent in
            prepared.append(url)
            await gate.pass()
            return isCurrent()
        }
        let app = AppViewModel()
        let profile = PubkyProfileManager()
        profile.isInitialized = true
        profile.publicKey = ownKey
        profile.authState = .authenticated
        let contacts = ContactsManager()
        let first = try XCTUnwrap(URL(string: "bitkit://contact?pubky=\(contactKey)"))
        let newer = try XCTUnwrap(URL(string: "bitkit://contact?pubky=\(ownKey)"))
        var routed: [URL?] = []
        func handle() async {
            await router.handle(app: app, profile: profile, contacts: contacts) { routed.append(app.pendingDeepLinkURL) }
        }
        router.mounted()

        app.retainDeepLink(first)
        await handle()
        await handle()
        for _ in 0 ..< 50 where gate.started < 1 {
            await Task.yield()
        }
        XCTAssertEqual(prepared, [first], "Calls for the same link and session share its one preparation")

        app.retainDeepLink(newer)
        await handle()
        for _ in 0 ..< 50 where gate.started < 2 {
            await Task.yield()
        }
        gate.open()
        for _ in 0 ..< 50 where routed.isEmpty {
            await Task.yield()
        }
        XCTAssertEqual(prepared, [first, newer])
        XCTAssertEqual(routed, [newer], "Only the newer link routes")
    }

    func testManualEntryTakesAPubkyKeyOrContactLinkOnlyWhilePaykitIsOn() {
        for input in [contactKey, "bitkit://contact?pubky=\(contactKey)"] {
            XCTAssertEqual(AppViewModel.pubkyManualEntryResult(input, isPaykitUIEnabled: true), .valid, input)
            XCTAssertEqual(AppViewModel.pubkyManualEntryResult(input, isPaykitUIEnabled: false), .invalid, input)
        }
        for input in ["bitkit://contact?pubky=nokey", "bitkit://send?pubky=\(contactKey)", "lnbc1"] {
            XCTAssertNil(AppViewModel.pubkyManualEntryResult(input, isPaykitUIEnabled: true), input)
        }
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

@MainActor
private final class PreparationGate {
    var isHolding = true
    private(set) var started = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        started += 1
        guard isHolding else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
