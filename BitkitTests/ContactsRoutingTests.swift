@testable import Bitkit
import XCTest

@MainActor
final class ContactsRoutingTests: XCTestCase {
    private let ownKey = "pubky1rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
    private let contactKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"

    func testAContactLinkWaitsForTheWalletOnlyWithinItsLimit() async throws {
        var checks = 0
        let opened = try await ContactsManager.awaitWallet(limit: .seconds(5), poll: .milliseconds(1), isOpen: {
            checks += 1
            return checks >= 3
        })
        XCTAssertTrue(opened)

        let openedInTime = try await ContactsManager.awaitWallet(limit: .milliseconds(20), poll: .milliseconds(5), isOpen: { false })
        XCTAssertFalse(openedInTime)

        var wanted = true
        do {
            _ = try await ContactsManager.awaitWallet(limit: .seconds(5), poll: .milliseconds(1), isWanted: { wanted }, isOpen: {
                wanted = false
                return false
            })
            XCTFail("A link that is no longer wanted stops waiting")
        } catch is CancellationError {}

        wanted = true
        do {
            _ = try await ContactsManager.awaitWallet(limit: .seconds(5), isWanted: { wanted }, isOpen: {
                wanted = false
                return true
            })
            XCTFail("A wallet that opened after a sign-out answers no link")
        } catch is CancellationError {}
    }

    func testEveryLinkWaitsForTheMainViewAndOnlyAContactLinkForAnActiveScene() async throws {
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

        await handle()
        try app.retainDeepLink(XCTUnwrap(URL(string: "bitcoin:bcrt1qtest")))
        await handle()
        XCTAssertEqual(routes, 0, "No link, and no link waiting on a Pubky auth, routes until the main view is shown")

        router.mounted(isSceneActive: false)
        await handle()
        XCTAssertEqual(routes, 1, "A view shown in an inactive scene routes other links at once")
        try app.dropPendingDeepLink(XCTUnwrap(app.pendingDeepLinkURL))
        await handle()
        XCTAssertEqual(routes, 2, "With no link pending the route still runs, so a link held for a Pubky auth gets its turn")

        try app.retainDeepLink(XCTUnwrap(URL(string: "bitcoin:bcrt1qtest")))
        await handle()
        XCTAssertEqual(routes, 3, "An inactive scene leaves other links to the view's own gating")

        try app.retainDeepLink(XCTUnwrap(URL(string: "bitkit://contact?pubky=\(contactKey)")))
        await handle()
        XCTAssertEqual(prepared, 0, "A contact link waits for an active scene")
        router.sceneChanged(isActive: true)
        await handle()
        for _ in 0 ..< 50 where routes < 4 {
            await Task.yield()
        }
        XCTAssertEqual(prepared, 1)
        XCTAssertEqual(routes, 4)

        let held = try XCTUnwrap(URL(string: "bitcoin:bcrt1qheld"))
        func promote() async {
            await router.handle(app: app, profile: profile, contacts: ContactsManager()) {
                await app.routePendingDeepLinkIfReady(true) { _ in }
            }
        }
        router.unmounted()
        try app.retainDeepLink(XCTUnwrap(URL(string: "pubkyauth://signin?caps=/pub/bitkit.to/:rw")))
        app.retainDeepLink(held)
        try app.dropPendingDeepLink(XCTUnwrap(app.pendingDeepLinkURL))
        await promote()
        XCTAssertNil(app.pendingDeepLinkURL, "A link held for a Pubky auth waits for the main view")
        router.mounted()
        await promote()
        XCTAssertEqual(app.pendingDeepLinkURL, held)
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

    func testAContactLinkRoutesOnlyIfItsViewSceneAndSessionOutlastItsPreparation() async throws {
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
        router.sceneChanged(isActive: false)
        gate.open()
        await settle()
        XCTAssertEqual(routes, 0, "An inactive scene ends the preparation under way")

        router.sceneChanged(isActive: true)
        await handle()
        await settle { gate.started == 3 }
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

    func testManualEntryNeverJoinsACutKeyAndAWordIntoAKey() {
        let app = AppViewModel()
        let cut = String(contactKey.dropLast(5))
        XCTAssertNotNil(PubkyPublicKeyFormat.normalized("\(cut)today"), "Joined, they read as a key")

        for input in ["\(cut) today", "\(cut)\ntoday", "lightning:\(cut) today", "bitkit://contact?pubky=\(cut) today"] {
            let entry = app.normalizeManualEntry(input).removingLightningSchemes()
            XCTAssertNil(AppViewModel.pubkyManualEntryResult(entry), input)
            XCTAssertNil(resolvePubkyRoute(input: entry, ownPublicKey: nil, contacts: [], isEnabled: true), input)
        }
        XCTAssertEqual(app.normalizeManualEntry(" \(contactKey)\n"), contactKey)
        XCTAssertEqual(app.normalizeManualEntry("\n bcrt1qabc\ndef ghi \n"), "bcrt1qabcdefghi")
    }

    func testPastedOwnKeyOpensProfile() {
        XCTAssertEqual(resolvePastedPubkyRoute(input: ownKey, ownPublicKey: ownKey, contacts: [], isEnabled: true), .profile)
    }

    func testPastedSavedContactOpensItsDetail() {
        // The last one names the same key, with other unused bits.
        for input in [contactKey, "  \(contactKey)\n", "\(contactKey.dropLast())y"] {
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
            .authorizedApps,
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

    /// A PIN lock took the choice screen away while Ring was open.
    func testASignInThatFinishedBehindThePinLeavesOnlyTheChoiceScreen() async {
        clearAdoptionState()
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        profile.authState = .authenticated
        let navigation = NavigationViewModel()
        func leave(_ path: [Route], hasSeenProfileIntro: Bool = true, hasSeenContactsIntro: Bool = true) async -> [Route] {
            navigation.path = path
            await PubkyChoiceView.leaveAfterResumedSignIn(
                navigation: navigation, pubkyProfile: profile, contactsManager: DiscoveryCountingContactsManager(),
                hasSeenProfileIntro: hasSeenProfileIntro, hasSeenContactsIntro: hasSeenContactsIntro, isContactsEnabled: true
            )
            return navigation.path
        }

        profile.profile = nil
        let withoutProfile = await leave([.pubkyChoice])
        XCTAssertEqual(withoutProfile, [.pubkyChoice], "Create Profile opens by itself")
        profile.profile = makeContact(ownKey).profile
        let waiting = await leave([.pubkyChoice])
        XCTAssertEqual(waiting, [.payContacts], "As after a sign-in the screen waited for")
        // Profile and Contacts show the choice screen themselves once their intros were seen.
        for route in [Route.profile, .contacts] {
            let embedded = await leave([route])
            XCTAssertEqual(embedded, [.payContacts])
            let profileIntro = await leave([route], hasSeenProfileIntro: false)
            XCTAssertEqual(profileIntro, [route])
        }
        let contactsIntro = await leave([.contacts], hasSeenContactsIntro: false)
        XCTAssertEqual(contactsIntro, [.contacts])
        let elsewhere = await leave([.settings])
        XCTAssertEqual(elsewhere, [.settings])
        let home = await leave([])
        XCTAssertEqual(home, [])
    }

    /// Back, or any other screen the user went on to, while the sign-in or its lookup of follows still ran.
    func testASignInTheUserLeftOpensNothingOverWhereTheyWent() async {
        clearAdoptionState()
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        profile.authState = .authenticated
        let adopted = makeContact(ownKey).profile
        profile.profile = adopted
        let navigation = NavigationViewModel()
        func goOn(after adopted: PubkyProfile?, _ contacts: ContactsManager, shownAt visit: Int) async {
            await PubkyChoiceView.goOn(
                after: adopted, shownAt: visit, navigation: navigation, pubkyProfile: profile, contactsManager: contacts,
                isContactsEnabled: true
            )
        }

        for place in [[], [Route.settings], [.settings, .pubkyChoice]] {
            navigation.path = [.pubkyChoice]
            let visit = navigation.pathGeneration
            navigation.path = place
            let contacts = scriptedImport()
            await goOn(after: nil, contacts, shownAt: visit)
            await goOn(after: adopted, contacts, shownAt: visit)
            XCTAssertEqual(navigation.path, place)
            XCTAssertFalse(contacts.hasPendingImport)

            // They leave only during the lookup, after a sign-in here or one that finished behind the PIN.
            for isResumed in [false, true] {
                navigation.path = [.pubkyChoice]
                let leaving = scriptedImport()
                leaving.onPrepare = { navigation.path = place }
                if isResumed {
                    await PubkyChoiceView.leaveAfterResumedSignIn(
                        navigation: navigation, pubkyProfile: profile, contactsManager: leaving, hasSeenProfileIntro: true,
                        hasSeenContactsIntro: true, isContactsEnabled: true
                    )
                } else {
                    await goOn(after: adopted, leaving, shownAt: navigation.pathGeneration)
                }
                XCTAssertEqual(leaving.preparedImports, 1)
                XCTAssertEqual(navigation.path, place)
                XCTAssertFalse(leaving.hasPendingImport, "The import this sign-in prepared goes with it")
            }
        }

        navigation.path = [.pubkyChoice]
        await goOn(after: nil, scriptedImport(), shownAt: navigation.pathGeneration)
        XCTAssertEqual(navigation.path, [.pubkyChoice, .createProfile])
        XCTAssertTrue(PubkyChoiceView.isShown(at: navigation.currentRoute), "Ring may still be asked over what follows")
        navigation.path = [.pubkyChoice]
        await goOn(after: adopted, scriptedImport(), shownAt: navigation.pathGeneration)
        XCTAssertEqual(navigation.path, [.contactImportOverview])
        XCTAssertTrue(PubkyChoiceView.isShown(at: navigation.currentRoute))
    }

    /// Without an identity, Profile and Contacts show the rows themselves.
    func testRingIsAskedAfterASignInOnlyOverItsScreensAndTheNextOnes() {
        for route: Route in [.pubkyChoice, .profile, .contacts, .payContacts] {
            XCTAssertTrue(PubkyChoiceView.isShown(at: route), "\(route)")
        }
        for route: Route? in [nil, .settings, .paymentRequests] {
            XCTAssertFalse(PubkyChoiceView.isShown(at: route), "\(String(describing: route))")
        }
    }

    func testAdoptionOfAKeyNoLongerSignedInAfterDiscoveryOpensNothing() async {
        clearAdoptionState()
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        let contacts = scriptedImport()
        // Signed out while discovery ran.
        contacts.onPrepare = { profile.publicKey = nil }

        let destination = await PubkyChoiceView.destinationAfterAdoption(
            of: makeContact(ownKey).profile,
            pubkyProfile: profile,
            contactsManager: contacts,
            isContactsEnabled: true
        )

        XCTAssertEqual(contacts.preparedImports, 1, "Discovery ran")
        XCTAssertNil(destination, "No identity is signed in once discovery ends, so nothing opens")
        XCTAssertFalse(contacts.hasPendingImport)
    }

    func testAdoptionWhileTheProfileIsBeingDeletedOffersNoImport() async throws {
        clearAdoptionState()
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        profile.authState = .authenticated
        let contacts = scriptedImport()
        var destination: Route? = .profile

        try await profile.performProfileDeletion {
            destination = await PubkyChoiceView.destinationAfterAdoption(
                of: makeContact(ownKey).profile,
                pubkyProfile: profile,
                contactsManager: contacts,
                isContactsEnabled: true
            )
        }

        XCTAssertNil(destination)
        XCTAssertEqual(contacts.preparedImports, 0, "No discovery for a profile being deleted")
    }

    func testAdoptionWhoseProfileDeletionStartedDuringDiscoveryOpensNothing() async throws {
        clearAdoptionState()
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        profile.authState = .authenticated
        let contacts = scriptedImport()
        let (deleted, finishDeletion) = AsyncStream<Void>.makeStream()
        var deletion: Task<Void, Error>?
        // The deletion starts while discovery runs and is still under way when it ends.
        contacts.onPrepare = {
            deletion = Task { try await profile.performProfileDeletion { for await _ in deleted {} } }
            let deadline = ContinuousClock.now + .seconds(5)
            while !profile.isDeletingProfile, ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertTrue(profile.isDeletingProfile, "The deletion started")
        }

        let destination = await PubkyChoiceView.destinationAfterAdoption(
            of: makeContact(ownKey).profile,
            pubkyProfile: profile,
            contactsManager: contacts,
            isContactsEnabled: true
        )
        finishDeletion.finish()
        try await deletion?.value

        XCTAssertEqual(contacts.preparedImports, 1)
        XCTAssertNil(destination, "Profile isn't opened for an identity being deleted")
        XCTAssertFalse(contacts.hasPendingImport, "Its import goes too")
    }

    func testAdoptionOvertakenByAnotherIdentityLeavesThatIdentitysImport() async {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        AdoptedPubkyReference.current = nil
        // The app's own setup flag, read as the manager starts: a pending setup offers no import.
        let setupKey = "pubky_profile_setup_pending"
        let savedSetup = UserDefaults.standard.object(forKey: setupKey)
        defer { UserDefaults.standard.set(savedSetup, forKey: setupKey) }
        UserDefaults.standard.set(false, forKey: setupKey)
        let profile = PubkyProfileManager()
        profile.publicKey = contactKey
        let contacts = OvertakenImportContactsManager()
        contacts.newerProfile = makeContact(contactKey).profile
        contacts.newerContacts = [makeContact(ownKey)]

        let destination = await PubkyChoiceView.destinationAfterAdoption(
            of: makeContact(ownKey).profile,
            pubkyProfile: profile,
            contactsManager: contacts,
            isContactsEnabled: true
        )

        XCTAssertNil(destination)
        XCTAssertEqual(contacts.preparedImports, 1)
        XCTAssertTrue(contacts.hasPendingImport, "The identity that took over keeps its import")
    }

    func testAdoptionWhoseImportALaterOneOfTheSameIdentityOvertookLeavesTheLaterOne() async {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        AdoptedPubkyReference.current = nil
        let setupKey = "pubky_profile_setup_pending"
        let savedSetup = UserDefaults.standard.object(forKey: setupKey)
        defer { UserDefaults.standard.set(savedSetup, forKey: setupKey) }
        UserDefaults.standard.set(false, forKey: setupKey)
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        let contacts = OvertakenImportContactsManager()
        contacts.newerProfile = makeContact(ownKey).profile
        contacts.newerContacts = [makeContact(contactKey)]

        let destination = await PubkyChoiceView.destinationAfterAdoption(
            of: makeContact(ownKey).profile,
            pubkyProfile: profile,
            contactsManager: contacts,
            isContactsEnabled: true
        )

        XCTAssertNil(destination, "The later adoption routes, not this one")
        XCTAssertTrue(contacts.hasPendingImport, "The later import of the same identity stays pending")
    }

    func testAnAdoptionWhoseSessionEndedDuringDiscoveryDropsItsImportAndOpensNothing() async {
        clearAdoptionState()
        // The discard below is a teardown: it must not reach the live session service or Paykit wallet.
        TeardownSeams.stub()
        addTeardownBlock { @MainActor in TeardownSeams.restore() }
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        profile.authState = .authenticated
        let (ownKey, contactKey) = (ownKey, contactKey)
        let contacts = ContactsManager(
            fetchFollows: { _ in
                // The same key signs in again while discovery runs: a new session.
                await profile.discardAbandonedSessionForTesting(revokeSessionAccess: {}, forgetSessionAccess: {})
                await MainActor.run { profile.publicKey = ownKey }
                return [contactKey]
            },
            fetchRemoteProfile: { _ in nil }
        )

        let destination = await PubkyChoiceView.destinationAfterAdoption(
            of: makeContact(ownKey).profile,
            pubkyProfile: profile,
            contactsManager: contacts,
            isContactsEnabled: true
        )

        XCTAssertNil(destination, "The new session's own adoption routes")
        XCTAssertFalse(contacts.hasPendingImport, "The import this adoption prepared goes with it")
    }

    func testAdoptionOfARingIdentityOffersItsFollowsForImport() async {
        clearAdoptionState()
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, ownKey)
        // The app's own setup flag, read as the manager starts: a pending setup offers no import.
        let setupKey = "pubky_profile_setup_pending"
        let savedSetup = UserDefaults.standard.object(forKey: setupKey)
        defer { UserDefaults.standard.set(savedSetup, forKey: setupKey) }
        UserDefaults.standard.set(false, forKey: setupKey)
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        let contacts = DiscoveryCountingContactsManager()

        _ = await PubkyChoiceView.destinationAfterAdoption(
            of: makeContact(ownKey).profile,
            pubkyProfile: profile,
            contactsManager: contacts,
            isContactsEnabled: true
        )

        XCTAssertEqual(contacts.preparedImports, 1)
    }

    func testAContactLinkOfARingIdentityWaitsForTheClosedPaykitWalletThenRoutes() async throws {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, ownKey)
        let contacts = ClosedWalletContactsManager()
        var waits = 0
        let router = ContactLinkRouter(isPaykitUIEnabled: { true }, awaitWallet: { _ in
            waits += 1
            contacts.isWalletOpen = true
            return true
        })
        router.mounted(isSceneActive: true)
        let app = AppViewModel()
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        profile.authState = .authenticated
        profile.isInitialized = true
        let link = try XCTUnwrap(URL(string: "bitkit://contact?pubky=\(contactKey)"))
        var routedLinks: [URL?] = []

        app.retainDeepLink(link)
        await router.handle(app: app, profile: profile, contacts: contacts) {
            routedLinks.append(app.pendingDeepLinkURL)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while routedLinks.isEmpty, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(waits, 1, "A closed wallet makes the link wait for it")
        XCTAssertEqual(routedLinks, [link], "Once the wallet opens the link routes, never dropped with a scan error")
    }

    func testASignedInIdentitysContactLinkWaitsForItsContacts() {
        XCTAssertFalse(canRoutePubkyContactLink(
            isPaykitUIActive: true, isPubkyInitialized: true, hasLoadedContacts: false, hasSignedInIdentity: true
        ))
        XCTAssertTrue(canRoutePubkyContactLink(
            isPaykitUIActive: true, isPubkyInitialized: true, hasLoadedContacts: true, hasSignedInIdentity: true
        ))
    }

    func testALinkToTheUsersOwnPubkyRoutesWhileTheWalletIsClosed() async throws {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        for adopted in [nil, (SharedPubkyKeychain.ringSourceApp, ownKey)] {
            AdoptedPubkyReference.current = adopted
            let router = ContactLinkRouter(isPaykitUIEnabled: { true }, awaitWallet: { _ in
                XCTFail("The profile needs no wallet")
                return false
            })
            router.mounted(isSceneActive: true)
            let app = AppViewModel()
            let profile = PubkyProfileManager()
            profile.publicKey = ownKey
            profile.authState = .authenticated
            profile.isInitialized = true
            let link = try XCTUnwrap(URL(string: "bitkit://contact?pubky=\(ownKey)"))
            let routed = expectation(description: "routed")

            app.retainDeepLink(link)
            await router.handle(app: app, profile: profile, contacts: ClosedWalletContactsManager()) {
                XCTAssertEqual(app.pendingDeepLinkURL, link)
                routed.fulfill()
            }

            await fulfillment(of: [routed], timeout: 5)
        }
        XCTAssertTrue(canRoutePubkyContactLink(
            isPaykitUIActive: true, isPubkyInitialized: true, hasLoadedContacts: false, hasSignedInIdentity: true, isOwnLink: true
        ))
    }

    func testAContactLinkWhoseContactsFailToLoadIsDroppedWithoutRouting() async throws {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        // The router's error toast shows on the host app's window; it goes with the test.
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        AdoptedPubkyReference.current = nil
        let router = ContactLinkRouter(isPaykitUIEnabled: { true })
        router.mounted(isSceneActive: true)
        let app = AppViewModel()
        let profile = PubkyProfileManager()
        profile.publicKey = ownKey
        profile.authState = .authenticated
        profile.isInitialized = true
        var routedLinks: [URL?] = []

        try app.retainDeepLink(XCTUnwrap(URL(string: "bitkit://contact?pubky=\(contactKey)")))
        await router.handle(app: app, profile: profile, contacts: FailingRefreshContactsManager()) {
            routedLinks.append(app.pendingDeepLinkURL)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while app.pendingDeepLinkURL != nil || routedLinks.isEmpty, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertNil(app.pendingDeepLinkURL, "A failed link is dropped, so a later foreground doesn't route it again")
        // The route still runs once with no link pending, so a link held for a Pubky auth gets its turn.
        XCTAssertEqual(routedLinks, [nil])
    }

    /// A manager whose discovery finds one follow, so an import is really pending until something clears it.
    private func scriptedImport() -> ScriptedImportContactsManager {
        let follow = contactKey
        return ScriptedImportContactsManager(fetchFollows: { _ in [follow] }, fetchRemoteProfile: { _ in nil })
    }

    /// Neither the simulator's own Ring reference nor its pending setup flag may hold the adoption back.
    private func clearAdoptionState() {
        let savedReference = AdoptedPubkyReference.current
        let setupKey = "pubky_profile_setup_pending"
        let savedSetup = UserDefaults.standard.object(forKey: setupKey)
        AdoptedPubkyReference.current = nil
        UserDefaults.standard.set(false, forKey: setupKey)
        addTeardownBlock { @MainActor in
            AdoptedPubkyReference.current = savedReference
            UserDefaults.standard.set(savedSetup, forKey: setupKey)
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
private final class FailingRefreshContactsManager: ContactsManager {
    override func refreshContacts(for _: String, while _: @MainActor () -> Bool = { true }) async throws {
        throw URLError(.notConnectedToInternet)
    }
}

@MainActor
private final class ClosedWalletContactsManager: ContactsManager {
    var isWalletOpen = false

    override func refreshContacts(for publicKey: String, while isCurrent: @MainActor () -> Bool = { true }) async throws {
        guard isWalletOpen else { throw PaykitContactsError.walletUnavailable }
    }
}

/// Runs `onPrepare` as discovery starts, then prepares a real import of the follows it was given.
@MainActor
private final class ScriptedImportContactsManager: ContactsManager {
    var onPrepare: @MainActor () async -> Void = {}
    private(set) var preparedImports = 0

    override func prepareImport(profile: PubkyProfile?, publicKey: String) async -> ImportPreparation {
        preparedImports += 1
        await onPrepare()
        return await super.prepareImport(profile: profile, publicKey: publicKey)
    }
}

@MainActor
private final class DiscoveryCountingContactsManager: ContactsManager {
    private(set) var preparedImports = 0

    override func prepareImport(profile: PubkyProfile?, publicKey: String) async -> ImportPreparation {
        preparedImports += 1
        return .none
    }
}

/// Answers as an import another identity overtook: that identity's import is pending.
private final class OvertakenImportContactsManager: ContactsManager {
    var newerProfile: PubkyProfile?
    var newerContacts: [PubkyContact] = []

    private(set) var preparedImports = 0

    override func prepareImport(profile: PubkyProfile?, publicKey: String) async -> ImportPreparation {
        preparedImports += 1
        pendingImportProfile = newerProfile
        pendingImportContacts = newerContacts
        return .overtaken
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
