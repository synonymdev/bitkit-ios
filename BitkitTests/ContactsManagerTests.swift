@testable import Bitkit
import Combine
import os
import enum Paykit.WalletError
import XCTest

@MainActor
final class ContactsManagerTests: XCTestCase {
    override func setUp() {
        super.setUp()
        for key in [ContactEdits.key, ContactEdits.olderKey, DeletedContacts.key, RememberedContacts.key] {
            snapshotAppDefaults(key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Loading

    func testSavingTheContactOfAUsdtTransferRedrawsViewsThatNameContacts() async throws {
        let suite = "PaykitUsdtContactsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = ContactsManager()
        let redrawn = expectation(description: "Told to redraw")
        redrawn.assertForOverFulfill = false
        let change = manager.objectWillChange.sink { redrawn.fulfill() }
        defer { change.cancel() }

        try PaykitUsdtContacts(defaults: defaults, identity: { Data([4]) }).set("pk", forTransfer: "quote-1")

        await fulfillment(of: [redrawn], timeout: 2)
    }

    func testLoadPublishesSavedContactsBeforeTheirProfilesResolve() async throws {
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice"])
        await lookups.hold()
        let manager = makeManager(host: host, lookups: lookups)

        try await manager.loadContacts(for: "owner")

        XCTAssertTrue(manager.hasLoaded)
        XCTAssertFalse(manager.isLoading)
        XCTAssertEqual(manager.contacts.map(\.displayName), [placeholderName(aliceKey), placeholderName(bobKey)], "Rows show key placeholders")

        await lookups.release()
        await manager.waitForProfileRefreshForTesting()
        XCTAssertEqual(manager.contacts.map(\.displayName), ["Alice", placeholderName(bobKey)], "A failed lookup keeps the placeholder")
    }

    /// The wallet lists its requests before the session is there, and for as long as there is no connection.
    func testTheOpenWalletsContactsShowAsLastSeenUntilTheyAreListed() async throws {
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let image = "pubky://alice/image"
        let aliceKey = aliceKey
        let first = makeManager(host: host, fetch: {
            $0 == aliceKey ? .forDisplay(publicKey: $0, name: "Alice", imageUrl: image) : nil
        })
        try await first.loadContacts(for: ownerKey)
        await first.waitForProfileRefreshForTesting()
        XCTAssertEqual(first.shownContact(aliceKey)?.look, .init(name: "Alice", imageUrl: image))

        let openWallet = OSAllocatedUnfairLock<String?>(initialState: nil)
        let next = makeManager(
            host: FakeContactsHost(saved: [bobKey]), fetch: { _ in nil }, openWalletIdentity: { openWallet.withLock { $0 } }
        )
        XCTAssertNil(next.shownContact(aliceKey), "No wallet is open")
        openWallet.withLock { $0 = carolKey }
        XCTAssertNil(next.shownContact(aliceKey), "Another identity's wallet")
        openWallet.withLock { $0 = ownerKey }
        XCTAssertEqual(next.shownContact(aliceKey)?.look, .init(name: "Alice", imageUrl: image))
        XCTAssertEqual(next.shownContact(String(aliceKey.dropFirst("pubky".count)))?.displayName, "Alice")
        XCTAssertEqual(next.shownName(bobKey), placeholderName(bobKey))
        XCTAssertNil(next.shownContact(carolKey))
        XCTAssertEqual(next.contacts, [], "Nobody is signed in yet")

        try await next.loadContacts(for: ownerKey)
        XCTAssertNil(next.shownContact(aliceKey), "The wallet's list counts once it is there")

        RememberedContacts().save(first.contacts, withApp: [], of: ownerKey)
        next.reset()
        XCTAssertEqual(next.shownContact(aliceKey)?.displayName, "Alice")
        UserDefaults.standard.removeObject(forKey: RememberedContacts.key)
        next.reset()
        XCTAssertNil(next.shownContact(aliceKey), "A sign-out forgot them")
    }

    func testAContactShowsTheLastNameSeenUntilItsProfileIsRead() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let first = makeManager(host: host, lookups: HeldProfileLookups(profiles: [aliceKey: "Alice"]))
        try await first.loadContacts(for: ownerKey)
        await first.waitForProfileRefreshForTesting()

        let unread = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await unread.loadContacts(for: ownerKey)
        XCTAssertEqual(unread.contacts.map(\.displayName), ["Alice"], "Shown before the profile is looked up")
        await unread.waitForProfileRefreshForTesting()
        XCTAssertEqual(unread.contacts.map(\.displayName), ["Alice"], "Kept when the profile can't be read")

        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alicia"])
        await lookups.hold()
        let renamed = makeManager(host: host, lookups: lookups)
        try await renamed.loadContacts(for: ownerKey)
        XCTAssertEqual(renamed.contacts.map(\.displayName), ["Alice"], "A start that read no profile keeps the name")
        await lookups.release()
        await renamed.waitForProfileRefreshForTesting()
        XCTAssertEqual(renamed.contacts.map(\.displayName), ["Alicia"], "The profile replaces it")

        let next = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await next.loadContacts(for: ownerKey)
        XCTAssertEqual(next.contacts.map(\.displayName), ["Alicia"])
    }

    func testTheContactsLastListedShowUntilTheWalletAnswers() async throws {
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let first = makeManager(host: host, lookups: HeldProfileLookups(profiles: [aliceKey: "Alice"]))
        try await first.loadContacts(for: ownerKey)
        await first.waitForProfileRefreshForTesting()

        await host.failReads(with: PaykitContactsError.walletUnavailable)
        let lookups = HeldProfileLookups(profiles: [bobKey: "Bob"])
        await lookups.hold()
        let next = makeManager(host: host, lookups: lookups)
        try? await next.loadContacts(for: ownerKey)
        XCTAssertEqual(next.contacts.map(\.displayName), ["Alice", placeholderName(bobKey)])
        XCTAssertFalse(next.hasLoaded, "They don't count as loaded")
        XCTAssertNotNil(next.listLoadError, "Contacts still offers to retry")
        await lookups.release()
        await next.waitForProfileRefreshForTesting()
        XCTAssertEqual(next.contacts.map(\.displayName), ["Alice", "Bob"], "Their profiles don't wait for the wallet")

        await host.failReads(with: nil)
        await host.resumeRead(with: [bobKey])
        try await next.loadContacts(for: ownerKey)
        XCTAssertEqual(next.contacts.map(\.displayName), ["Bob"], "The wallet's own list replaces them")
        XCTAssertTrue(next.hasLoaded)
        XCTAssertNil(next.listLoadError)

        await host.failReads(with: PaykitContactsError.walletUnavailable)
        let other = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try? await other.loadContacts(for: bobKey)
        XCTAssertTrue(other.contacts.isEmpty, "Never another identity's contacts")
    }

    func testAPausedWalletThatReadsNoContactsTellsOfThePauseAtOnce() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        PaykitWalletPause.shared.set(false)
        let host = FakeContactsHost(saved: [aliceKey])
        await host.failReads(with: WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")))

        try await makeManager(host: host, lookups: HeldProfileLookups(profiles: [:])).loadContacts(for: ownerKey)

        XCTAssertTrue(PaykitWalletPause.shared.stands)
    }

    func testAPausedWalletKeepsTheContactsLastListedAndIsNoError() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let paused = WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let first = makeManager(host: host, lookups: HeldProfileLookups(profiles: [aliceKey: "Alice", bobKey: "Bob"]))
        try await first.loadContacts(for: ownerKey)
        await first.waitForProfileRefreshForTesting()

        await host.failReads(with: paused)
        let restarted = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        for manager in [first, restarted] {
            try await manager.loadContacts(for: ownerKey)
            XCTAssertEqual(manager.contacts.map(\.displayName), ["Alice", "Bob"])
            XCTAssertTrue(manager.hasLoaded)
            XCTAssertNil(manager.listLoadError)
        }

        await host.failRemovals(of: [aliceKey], with: paused)
        do {
            try await restarted.removeContact(publicKey: aliceKey)
            XCTFail("A paused wallet removes nobody")
        } catch {}
        XCTAssertEqual(restarted.contacts.map(\.publicKey), [aliceKey, bobKey])
        XCTAssertEqual(DeletedContacts().all, [:], "The wallet still has her once it runs here again")

        await host.failReads(with: nil)
        await host.resumeRead(with: [bobKey])
        try await restarted.loadContacts(for: ownerKey)
        XCTAssertEqual(restarted.contacts.map(\.publicKey), [bobKey], "Taken back, the wallet's own list replaces them")
    }

    func testNoRequestIsOfferedToTheContactsLastListedUntilTheWalletAnswers() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        try await makeManager(host: host, fetch: { _ in publishedContactProfile }).loadContacts(for: ownerKey)

        await host.failReads(with: PaykitContactsError.walletUnavailable)
        let starts = PaykitWalletStarts()
        starts.begin()
        let manager = makeManager(host: host, fetch: { _ in publishedContactProfile }, walletStarts: starts)
        try? await manager.loadContacts(for: ownerKey)

        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])
        XCTAssertNil(manager.listLoadError)
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .loading, "The contacts to request from are still to come")
        manager.refreshPaymentRequestReach()
        for _ in 0 ..< 300 where manager.paymentRequestReach[aliceKey] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(manager.paymentRequestReach[aliceKey], .reachable)
        XCTAssertEqual(manager.paymentRequestTargets, [])

        starts.end()
        let ended = expectation(description: "The start ended")
        RunLoop.main.perform { ended.fulfill() }
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertNotNil(manager.listLoadError)
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .failed)

        await host.failReads(with: nil)
        try await manager.loadContacts(for: ownerKey)
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .loaded)
        XCTAssertEqual(manager.paymentRequestTargets.map(\.publicKey), [aliceKey])
    }

    func testTheLastNamesSeenAreOfOneIdentityAndEndWithItsSignOut() async throws {
        snapshotAppDefaults("pubky_profile_identity", "pubky_profile_name", "pubky_profile_image_uri", "pubky_profile_owner")
        let host = FakeContactsHost(saved: [aliceKey])
        let signIn = TestSignIn()
        let first = makeManager(host: host, fetch: { _ in publishedContactProfile }, signIn: signIn)
        try await first.loadContacts(for: ownerKey)
        await first.waitForProfileRefreshForTesting()

        let other = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await other.loadContacts(for: bobKey)
        XCTAssertEqual(other.contacts.map(\.displayName), [placeholderName(aliceKey)], "Never another identity's name")

        try await first.refreshContacts(for: ownerKey)
        signIn.end()
        PubkyProfileManager.clearCachedIdentityMetadata()
        first.reset()

        let next = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await next.loadContacts(for: ownerKey)
        XCTAssertEqual(next.contacts.map(\.displayName), [placeholderName(aliceKey)], "Signing out forgets the names")
    }

    func testARemovedContactsLastNameIsForgotten() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, fetch: { _ in publishedContactProfile })
        try await manager.loadContacts(for: ownerKey)
        await manager.waitForProfileRefreshForTesting()
        try await manager.removeContact(publicKey: aliceKey)
        // Another device saves the contact again.
        await host.resumeRead(with: [aliceKey])

        let next = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await next.loadContacts(for: ownerKey)

        XCTAssertEqual(next.contacts.map(\.displayName), [placeholderName(aliceKey)])
    }

    func testTheFirstLoadStaysAwaitedUntilEveryReloadAnOpenedWalletStartedHasEnded() async {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.failReads(with: PaykitContactsError.walletUnavailable)
        let manager = makeManager(host: host, fetch: { _ in nil })
        try? await manager.loadContacts(for: "owner")
        XCTAssertFalse(manager.isAwaitingFirstLoad, "A closed wallet's failed load shows its error")
        XCTAssertNotNil(manager.loadErrorMessage)

        await host.failReads(with: nil)
        await host.pauseNextRead()
        let first = manager.reloadAfterWalletOpened(for: "owner") { true }
        let second = manager.reloadAfterWalletOpened(for: "owner") { true }
        XCTAssertEqual(manager.walletReloads, 2, "Counted as they start, before any of their work runs")
        await waitUntilReadPaused(host)
        XCTAssertTrue(manager.isAwaitingFirstLoad, "Between the wallet opening and its reload, no error shows")

        // The first reload holds the paused read; the second waits for it, and ends when cancelled.
        second.cancel()
        await second.value
        XCTAssertEqual(manager.walletReloads, 1, "One reload ending ends only its own count")
        XCTAssertTrue(manager.isAwaitingFirstLoad, "One reload ending leaves the other's wait in place")
        let screenLoad = Task { try? await manager.loadContacts(for: "owner") }
        await Task.yield()
        XCTAssertTrue(manager.isAwaitingFirstLoad, "A screen's own load meanwhile ends no reload's wait")

        await host.resumeRead(with: [aliceKey])
        await first.value
        await screenLoad.value
        XCTAssertEqual(manager.walletReloads, 0)
        XCTAssertFalse(manager.isAwaitingFirstLoad)
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])
    }

    /// A read of the messages, which only the Dispatch answers, loads them then.
    func testContactsTheDispatchCouldntGiveAreMissingUntilALoadGetsThrough() async {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.failReads(with: TransportError())
        let manager = makeManager(host: host, fetch: { _ in nil })
        for _ in 0 ..< 2 {
            await manager.reloadAfterWalletOpened(for: "owner") { true }.value
            XCTAssertTrue(manager.isLoadMissing)
        }

        await host.failReads(with: nil)
        await host.pauseNextRead()
        let reload = manager.reloadAfterWalletOpened(for: "owner") { true }
        XCTAssertFalse(manager.isLoadMissing, "Another read meanwhile starts no second one")
        await waitUntilReadPaused(host)
        XCTAssertFalse(manager.isLoadMissing)
        await host.resumeRead(with: [aliceKey])
        await reload.value
        XCTAssertFalse(manager.isLoadMissing)
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])

        await host.failReads(with: TransportError())
        try? await manager.loadContacts(for: "owner")
        XCTAssertFalse(manager.isLoadMissing, "Those loaded before stay")
        manager.reset()
        XCTAssertTrue(manager.isLoadMissing)
    }

    func testAResetEndsTheWaitOfAReloadStartedBeforeIt() async {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let manager = makeManager(host: host, fetch: { _ in nil })
        let stale = manager.reloadAfterWalletOpened(for: "owner") { true }
        await waitUntilReadPaused(host)

        manager.reset()
        XCTAssertEqual(manager.walletReloads, 0, "A reset ends every wait, so a draining reload holds none across it")
        let next = manager.reloadAfterWalletOpened(for: "owner") { false }
        XCTAssertEqual(manager.walletReloads, 1)
        await next.value
        XCTAssertEqual(manager.walletReloads, 0, "A reload whose session ended reads nothing and ends its own count")

        let again = manager.reloadAfterWalletOpened(for: "owner") { true }
        await again.value
        XCTAssertEqual(manager.walletReloads, 0)
        await host.resumeRead(with: [aliceKey])
        await stale.value
        XCTAssertEqual(manager.walletReloads, 0, "The reload from before the reset never ends a count started after it")
    }

    func testAReloadResetBeforeItStartsReadsNothing() async {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, fetch: { _ in nil })

        let reload = manager.reloadAfterWalletOpened(for: "owner") { true }
        manager.reset()
        await reload.value

        let reads = await host.reads
        XCTAssertEqual(reads, 0, "A reset that came first ends the reload before it reads")
        XCTAssertTrue(manager.contacts.isEmpty)
    }

    func testAReloadWhoseSessionEndsDuringItsReadAppliesNothing() async {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let signIn = TestSignIn()
        let manager = makeManager(host: host, fetch: { _ in nil }, signIn: signIn)

        let reload = manager.reloadAfterWalletOpened(for: "owner") { true }
        await waitUntilReadPaused(host)
        signIn.end()
        await host.resumeRead(with: [aliceKey])
        await reload.value

        XCTAssertTrue(manager.contacts.isEmpty, "A session that ended while the read ran gets none of its contacts")
        XCTAssertFalse(manager.hasLoaded)
    }

    func testALoadWhoseSessionAlreadyEndedReadsNothing() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, fetch: { _ in nil })

        try await manager.loadContacts(for: "owner") { false }
        try await manager.refreshContacts(for: "owner") { false }
        try await manager.loadObservedContacts(for: "owner") { false }

        let reads = await host.reads
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(manager.contacts.isEmpty)
        XCTAssertFalse(manager.isLoading)
    }

    func testARefreshWhoseSessionEndsDuringItsReadAppliesNothing() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let signIn = TestSignIn()
        let manager = makeManager(host: host, fetch: { _ in nil }, signIn: signIn)

        let refresh = Task { try await manager.refreshContacts(for: "owner") { true } }
        await waitUntilReadPaused(host)
        signIn.end()
        await host.resumeRead(with: [aliceKey])
        try await refresh.value

        XCTAssertTrue(manager.contacts.isEmpty, "A refresh still reading when the sign-in ended keeps none of it")
    }

    func testACallersOwnConditionNeverDropsALoadAnotherCallerAwaits() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let manager = makeManager(host: host, fetch: { _ in nil })
        var isOnline = true

        // Both ask before the loader starts, so one load answers both.
        let shopRead = Task { try await manager.refreshContacts(for: "owner") { isOnline } }
        let listRead = Task {
            try await manager.loadObservedContacts(for: "owner") { true }
            return manager.contacts.map(\.publicKey)
        }
        await waitUntilReadPaused(host)
        isOnline = false
        await host.resumeRead(with: [aliceKey])
        try await shopRead.value
        let listSaw = try await listRead.value

        let reads = await host.reads
        XCTAssertEqual(reads, 1, "One load answered both callers")
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey], "Going offline ends only the Shop read's own wait")
        XCTAssertEqual(listSaw, [aliceKey])
        XCTAssertTrue(manager.hasLoaded)
    }

    func testNoLoadStartsWhileNoSignInIsActive() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let signIn = TestSignIn()
        signIn.end()
        let manager = makeManager(host: host, fetch: { _ in nil }, signIn: signIn)

        try await manager.loadContacts(for: "owner")
        try await manager.refreshContacts(for: "owner") { true }

        let reads = await host.reads
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(manager.isLoading)
        XCTAssertFalse(manager.hasLoaded)
    }

    func testALoadWhoseSignInEndedTouchesNoStateAndReadsNothing() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let signIn = TestSignIn()
        let manager = makeManager(host: host, fetch: { _ in nil }, signIn: signIn)
        let first = Task { try await manager.refreshContacts(for: "owner") { true } }
        await waitUntilReadPaused(host)
        let queued = Task { try await manager.loadObservedContacts(for: "owner") { true } }
        await Task.yield()
        manager.loadErrorMessage = "earlier"

        signIn.end()
        await host.failReads(with: PaykitContactsError.walletUnavailable)
        await host.resumeRead(with: [aliceKey])
        try await first.value
        try await queued.value

        let reads = await host.reads
        XCTAssertEqual(reads, 1, "The queued load's sign-in had ended, so it never read")
        XCTAssertEqual(manager.loadErrorMessage, "earlier", "Neither load whose sign-in ended changes the shown error")
        XCTAssertTrue(manager.contacts.isEmpty)
        XCTAssertFalse(manager.isLoading)
    }

    func testACounterpartyKeyDoesNotStandInWhileTheWalletOpens() {
        let opening = PaykitWalletStarts()
        opening.begin()
        let manager = makeManager(host: FakeContactsHost(saved: []), fetch: { _ in nil }, walletStarts: opening)

        XCTAssertEqual(manager.shownName(bobKey), "", "The first load is still to come once the wallet opens")
    }

    func testAManagerReadsOnlyItsOwnWalletStarts() {
        let opening = PaykitWalletStarts()
        opening.begin()

        let own = makeManager(host: FakeContactsHost(saved: []), fetch: { _ in nil }, walletStarts: opening)
        let other = makeManager(host: FakeContactsHost(saved: []), fetch: { _ in nil })

        XCTAssertTrue(own.isAwaitingFirstLoad)
        XCTAssertFalse(other.isAwaitingFirstLoad, "Each manager here gets a counter of its own, never the app's")
    }

    func testAWalletStartEndsInOneRunLoopHop() async {
        let starts = PaykitWalletStarts()
        starts.begin()
        starts.end()
        XCTAssertTrue(starts.isOpening)

        let hopped = expectation(description: "The hop queued after the end ran")
        RunLoop.main.perform { hopped.fulfill() }
        await fulfillment(of: [hopped], timeout: 2)

        XCTAssertFalse(starts.isOpening, "The end ran in the hop queued before this one")
    }

    func testTheFirstLoadIsAwaitedWhileAWalletStartIsOpening() async {
        let starts = PaykitWalletStarts()
        let manager = makeManager(host: FakeContactsHost(saved: []), fetch: { _ in nil }, walletStarts: starts)
        starts.begin()
        XCTAssertTrue(manager.isAwaitingFirstLoad)

        let delivered = expectation(description: "Queued work ran before the start ended")
        var openingWhenDelivered: Bool?
        RunLoop.main.perform {
            openingWhenDelivered = MainActor.assumeIsolated { starts.isOpening }
            delivered.fulfill()
        }
        starts.end()
        XCTAssertTrue(starts.isOpening, "A start ends only after the main run loop's queued work")
        await fulfillment(of: [delivered], timeout: 2)
        let ended = expectation(description: "The start ended")
        RunLoop.main.perform { ended.fulfill() }
        await fulfillment(of: [ended], timeout: 2)

        XCTAssertEqual(openingWhenDelivered, true, "The wallet-opened notification queued first still sees the start")
        XCTAssertFalse(starts.isOpening)
        XCTAssertFalse(manager.isAwaitingFirstLoad)
    }

    func testLoadListsEachSavedContactOnce() async throws {
        let host = FakeContactsHost(saved: [aliceKey, String(aliceKey.dropFirst(5))])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))

        try await manager.loadContacts(for: "owner")

        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])
        XCTAssertEqual(manager.contacts.first?.displayName, Bitkit.PubkyProfile.placeholder(publicKey: aliceKey).name)
    }

    func testLoadShowsAnEditWithoutLookingTheContactUp() async throws {
        storeEdits([aliceKey: PubkyProfileData(name: "My Alice", bio: "note", image: nil, links: [], tags: ["friend"])])
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice"])
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: lookups)

        try await manager.loadContacts(for: ownerKey)
        await manager.waitForProfileRefreshForTesting()

        XCTAssertEqual(manager.contacts.first?.profile.name, "My Alice")
        XCTAssertEqual(manager.contacts.first?.profile.tags, ["friend"])
        let fetched = await lookups.fetchedKeys
        XCTAssertTrue(fetched.isEmpty, "An edited contact keeps its edit and is not looked up")
    }

    func testReloadShowsProfilesResolvedEarlierThisSessionWhenItsLookupsFail() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let lookups = SwitchableProfileLookups(profiles: [aliceKey: "Alice"])
        let clock = TestClock()
        let manager = makeManager(host: host, fetch: { try await lookups.fetch($0) }, clock: clock)
        try await manager.loadContacts(for: "owner")
        await manager.waitForProfileRefreshForTesting()
        XCTAssertEqual(manager.contacts.map(\.displayName), ["Alice"])

        await lookups.fail()
        clock.advance(by: ContactsManager.contactProfileFreshness)
        try await manager.loadContacts(for: "owner")
        XCTAssertEqual(manager.contacts.map(\.displayName), ["Alice"], "A reload starts from the profile resolved earlier")
        await manager.waitForProfileRefreshForTesting()
        XCTAssertEqual(manager.contacts.map(\.displayName), ["Alice"], "A failed lookup leaves the row as it is")
        XCTAssertNil(manager.loadErrorMessage)
    }

    func testResolvedProfilesAreForgottenOnResetAndForAnotherOwner() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let lookups = SwitchableProfileLookups(profiles: [aliceKey: "Alice"])
        let manager = makeManager(host: host, fetch: { try await lookups.fetch($0) })
        try await manager.loadContacts(for: "owner")
        await manager.waitForProfileRefreshForTesting()
        XCTAssertEqual(manager.contacts.map(\.displayName), ["Alice"])

        await lookups.fail()
        try await manager.loadContacts(for: "another-owner")
        XCTAssertEqual(
            manager.contacts.map(\.displayName),
            [placeholderName(aliceKey)],
            "Another owner's load must not show the first owner's profiles"
        )
        await manager.waitForProfileRefreshForTesting()

        await lookups.succeed()
        try await manager.loadContacts(for: "owner")
        await manager.waitForProfileRefreshForTesting()
        await lookups.fail()
        manager.reset()
        try await manager.loadContacts(for: "owner")
        XCTAssertEqual(manager.contacts.map(\.displayName), [placeholderName(aliceKey)], "Reset forgets the profiles resolved before it")
        await manager.waitForProfileRefreshForTesting()
    }

    func testProfileRefreshStartedBeforeResetIsIgnored() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice"])
        await lookups.hold()
        let manager = makeManager(host: host, lookups: lookups)
        try await manager.loadContacts(for: "owner")
        while await lookups.heldCount < 1 {
            await Task.yield()
        }

        manager.reset()
        await lookups.fail()
        try await manager.loadContacts(for: "next-owner")
        await lookups.release()
        await manager.waitForProfileRefreshForTesting()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(manager.contacts.map(\.displayName), [placeholderName(aliceKey)], "A refresh from before the reset must not update rows")
    }

    func testReloadLooksUpOnlyContactsWithoutAProfileResolvedInTheLastTenMinutes() async throws {
        let clock = TestClock()
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice"])
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey, bobKey]), lookups: lookups, clock: clock)
        let load: @MainActor () async throws -> Void = {
            try await manager.loadContacts(for: "owner")
            await manager.waitForProfileRefreshForTesting()
        }
        let lookupCounts: () async -> [String: Int] = {
            await lookups.fetchedKeys.reduce(into: [:]) { counts, key in counts[key, default: 0] += 1 }
        }

        try await load()
        var counts = await lookupCounts()
        XCTAssertEqual(counts, [aliceKey: 1, bobKey: 1])

        clock.advance(by: ContactsManager.contactProfileFreshness - 1)
        try await load()
        counts = await lookupCounts()
        XCTAssertEqual(counts, [aliceKey: 1, bobKey: 2], "Only the contact without a resolved profile is looked up again")
        XCTAssertEqual(manager.contacts.map(\.displayName), ["Alice", placeholderName(bobKey)])

        clock.advance(by: 1)
        try await load()
        counts = await lookupCounts()
        XCTAssertEqual(counts, [aliceKey: 2, bobKey: 3], "A profile resolved ten minutes ago is looked up again")
    }

    func testRefreshPublishesNothingForProfilesTheRowsAlreadyShow() async throws {
        let clock = TestClock()
        let keys = ["e", "j", "k", "m", "c"].map(key)
        let lookups = HeldProfileLookups(profiles: Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($1, "Name \($0)") }))
        let manager = makeManager(host: FakeContactsHost(saved: keys), lookups: lookups, clock: clock)
        try await manager.loadContacts(for: "owner")
        await manager.waitForProfileRefreshForTesting()
        XCTAssertEqual(manager.contacts.map(\.displayName), (0 ..< 5).map { "Name \($0)" })

        clock.advance(by: ContactsManager.contactProfileFreshness)
        var publishes = 0
        let subscription = manager.$contacts.dropFirst().sink { _ in publishes += 1 }
        defer { subscription.cancel() }
        try await manager.loadContacts(for: "owner")
        await manager.waitForProfileRefreshForTesting()

        let fetchedKeys = await lookups.fetchedKeys
        XCTAssertEqual(fetchedKeys.count, 10, "Every profile was looked up again once ten minutes passed")
        XCTAssertEqual(publishes, 1, "Only the load publishes; lookups that find what the rows already show publish nothing")
    }

    func testRefreshAppliesManyResultsInFewPublishesAndEndsWithTheWholeListSorted() async throws {
        let alphabet = Array("ybndrfg8ejkmcpqxot1uwisza345h769")
        let keys = (0 ..< 20).map { "pubky" + String(repeating: "q", count: 50) + String(alphabet[$0]) + "y" }
        let names = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($1, String(format: "Name %02d", 19 - $0)) })
        let lookups = HeldProfileLookups(profiles: names)
        await lookups.hold()
        let manager = makeManager(host: FakeContactsHost(saved: keys), lookups: lookups)
        try await manager.loadContacts(for: "owner")
        while await lookups.heldCount < keys.count {
            await Task.yield()
        }

        var publishes = 0
        let subscription = manager.$contacts.dropFirst().sink { _ in publishes += 1 }
        defer { subscription.cancel() }
        await lookups.release()
        await manager.waitForProfileRefreshForTesting()

        XCTAssertLessThanOrEqual(publishes, 3, "20 resolved profiles are applied in a few batches, not one publish each")
        XCTAssertGreaterThanOrEqual(publishes, 1)
        XCTAssertEqual(manager.contacts.map(\.displayName), (0 ..< 20).map { String(format: "Name %02d", $0) })
    }

    func testBatchOvertakenByAResetIsDropped() async throws {
        let heldKey = key("r")
        let lookups = PartlyHeldProfileLookups(profiles: [aliceKey: "Alice", bobKey: "Bob", heldKey: "Carol"], holding: [heldKey])
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey, bobKey, heldKey]), fetch: { try await lookups.fetch($0) })
        try await manager.loadContacts(for: "owner")
        try await waitUntil { manager.batchedProfileCountForTesting == 2 }
        XCTAssertEqual(
            Set(manager.contacts.map(\.displayName)),
            [placeholderName(aliceKey), placeholderName(bobKey), placeholderName(heldKey)],
            "The two profiles wait for their batch"
        )

        var published: [Set<String>] = []
        let subscription = manager.$contacts.dropFirst().sink { published.append(Set($0.map(\.displayName))) }
        defer { subscription.cancel() }
        manager.reset()
        await lookups.failAll()
        try await manager.loadContacts(for: "next-owner")
        try await Task.sleep(for: ContactsManager.contactRefreshBatchWindow * 2)

        XCTAssertFalse(published.contains { $0.contains("Alice") || $0.contains("Bob") }, "A batch from before the reset must never publish")
        await lookups.release()
        await manager.waitForProfileRefreshForTesting()
        XCTAssertEqual(Set(manager.contacts.map(\.displayName)), [placeholderName(aliceKey), placeholderName(bobKey), placeholderName(heldKey)])
    }

    func testContactScreenGetsAProfileHeldForTheNextBatchAtOnce() async throws {
        let heldKey = key("r")
        let lookups = PartlyHeldProfileLookups(publishedProfiles: [publishedContactProfile], holding: [heldKey])
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey, heldKey]), fetch: { try await lookups.fetch($0) })
        try await manager.loadContacts(for: "owner")
        try await waitUntil { manager.batchedProfileCountForTesting == 1 }
        XCTAssertEqual(manager.contacts.first { $0.publicKey == aliceKey }?.displayName, placeholderName(aliceKey))

        await manager.resolvePendingContactProfile(publicKey: aliceKey)

        let row = manager.contacts.first { $0.publicKey == aliceKey }?.profile
        XCTAssertEqual(row?.name, "Alice", "The screen gets the profile its batch holds without waiting for the batch")
        XCTAssertEqual(row?.bio, "Hello", "An edit made now keeps the bio the refresh found")
        let fetched = await lookups.fetchedKeys.filter { $0 == aliceKey }
        XCTAssertEqual(fetched.count, 1, "A profile the refresh already found is not looked up again")
        await lookups.release()
        await manager.waitForProfileRefreshForTesting()
    }

    func testInitialLoadPreservesUnchangedContactsAfterLocalMutations() async throws {
        for deletesContact in [true, false] {
            let host = FakeContactsHost(saved: [aliceKey, bobKey])
            await host.pauseNextRead()
            let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
            let load = Task { try await manager.loadContacts(for: "owner") }
            await waitUntilReadPaused(host)
            let expected: [String]
            if deletesContact {
                manager.contacts.removeAll { $0.publicKey == bobKey }
                expected = [aliceKey]
            } else {
                manager.contacts.append(makeContact(publicKey: carolKey))
                expected = [aliceKey, bobKey, carolKey]
            }
            await host.resumeStaleRead(saving: expected)
            try await load.value
            let reads = await host.reads
            XCTAssertEqual(reads, 2, "A change made during the read reads the list again")
            XCTAssertEqual(Set(manager.contacts.map(\.publicKey)), Set(expected), "The list from before the change is never shown")
            XCTAssertTrue(manager.hasLoaded)
            XCTAssertFalse(manager.isLoading)
        }
    }

    func testFailedLoadKeepsLoadedContactsAndReportsAnErrorOnlyForAnEmptyList() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")

        await host.failReads(with: PaykitContactsError.walletUnavailable)
        do {
            try await manager.loadObservedContacts(for: "owner")
            XCTFail("A failed read must not become an empty contact list")
        } catch {}
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])
        XCTAssertTrue(manager.hasLoaded)
        XCTAssertNil(manager.loadErrorMessage)

        let empty = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        do {
            try await empty.loadContacts(for: "owner")
            XCTFail("The wallet is not open")
        } catch PaykitContactsError.walletUnavailable {}
        XCTAssertEqual(empty.loadErrorMessage, t("contacts__error_unavailable"), "The list shows a readable error, not the enum case")
        XCTAssertFalse(empty.hasLoaded)
    }

    func testContactsHostErrorsDescribeThemselvesInTheAppsWords() {
        XCTAssertEqual(PaykitContactsError.walletUnavailable.localizedDescription, t("contacts__error_unavailable"))
        XCTAssertEqual(PaykitContactsError.invalidPublicKey.localizedDescription, t("contacts__add_error_invalid_key"))
        for error in [PaykitContactsError.walletUnavailable, .invalidPublicKey] {
            XCTAssertFalse(error.localizedDescription.contains("PaykitContactsError"), "\(error)")
        }
    }

    func testResetStopsAnInvalidatedContactLoad() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        let load = Task { try await manager.loadContacts(for: "owner") }
        await waitUntilReadPaused(host)
        manager.reset()
        try await load.value
        let isStillReading = await host.isReadPaused
        XCTAssertTrue(isStillReading, "The reset woke the waiting caller while the host read was still suspended")
        await host.resumeRead(with: [aliceKey])
        await Task.yield()
        XCTAssertTrue(manager.contacts.isEmpty)
        XCTAssertFalse(manager.hasLoaded)
        XCTAssertFalse(manager.isLoading)
    }

    func testWaitUntilLoadedWaitsForARunningLoadOrTheTimeout() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        let load = Task { try await manager.loadContacts(for: "owner") }
        await waitUntilReadPaused(host)
        let wait = Task { await manager.waitUntilLoaded(timeout: .seconds(30)) }
        await host.resumeRead(with: [aliceKey])
        await wait.value
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])
        try await load.value

        let idle = makeManager(host: FakeContactsHost(saved: []), lookups: HeldProfileLookups(profiles: [:]))
        let start = ContinuousClock.now
        await idle.waitUntilLoaded(timeout: .milliseconds(50))
        XCTAssertFalse(idle.hasLoaded)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    func testAlreadyCancelledContactsLoadPreservesRowsAndCanReload() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [aliceKey: "Alice"]))
        let original = makeContact(publicKey: aliceKey)
        manager.contacts = [original]

        let cancelledLoad = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await manager.loadContacts(for: "owner")
        }
        let result = await cancelledLoad.result
        XCTAssertNoThrow(try result.get())
        let reads = await host.reads
        XCTAssertEqual(reads, 0, "A load cancelled before entry must not read the contacts")
        XCTAssertEqual(manager.contacts, [original])
        XCTAssertFalse(manager.hasLoaded)

        try await manager.loadContacts(for: "owner")
        XCTAssertTrue(manager.hasLoaded)
        XCTAssertFalse(manager.isLoading)
    }

    // MARK: - Refresh

    func testACallerThatAsksDuringALoadGetsTheNextLoadsResult() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        let older = Task { try await manager.loadContacts(for: "owner") }
        await waitUntilReadPaused(host)
        await host.pauseNextRead()
        let newer = Task {
            try await manager.refreshContacts(for: "owner") { true }
            return manager.contacts.map(\.publicKey)
        }
        await Task.yield()

        await host.resumeRead(with: [aliceKey])
        try await older.value
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey], "The older caller gets the load it asked for")
        // The newer caller asked after that load started, so it waits for the next one.
        await waitUntilReadPaused(host)
        await host.resumeRead(with: [aliceKey, bobKey])
        let newerSaw = try await newer.value

        XCTAssertEqual(Set(newerSaw), [aliceKey, bobKey], "It returns with the newer load's contacts")
        let reads = await host.reads
        XCTAssertEqual(reads, 2)
        XCTAssertFalse(manager.isLoading)
    }

    func testACancelledCallerLeavesALoadAnotherCallerAwaitsRunning() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        // Both ask before the loader starts, so they await the same load.
        let cancelled = Task { try await manager.refreshContacts(for: "owner") { true } }
        let waiting = Task { try await manager.loadObservedContacts(for: "owner") { true } }
        await waitUntilReadPaused(host)

        cancelled.cancel()
        try await cancelled.value
        XCTAssertTrue(manager.isLoading, "Cancelling a caller ends only its own wait")
        await host.resumeRead(with: [aliceKey])
        try await waiting.value

        let reads = await host.reads
        XCTAssertEqual(reads, 1, "The one load both awaited ran on and answered the other caller")
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey], "The load the other caller waited for applied")
        XCTAssertTrue(manager.hasLoaded)
        XCTAssertFalse(manager.isLoading)
    }

    func testALoadErrorReachesEveryWaitingCaller() async {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        let callers = [
            Task { try await manager.loadContacts(for: "owner") },
            Task { try await manager.refreshContacts(for: "owner") { true } },
            Task { try await manager.loadObservedContacts(for: "owner") { true } },
        ]
        await waitUntilReadPaused(host)

        await host.failReads(with: PaykitContactsError.walletUnavailable)
        await host.resumeRead(with: [aliceKey])
        for caller in callers {
            do {
                try await caller.value
                XCTFail("Every caller the failed load answered gets its error")
            } catch PaykitContactsError.walletUnavailable {} catch {
                XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertEqual(manager.loadErrorMessage, t("contacts__error_unavailable"))
        XCTAssertFalse(manager.isLoading)
    }

    func testARefreshWhoseSessionEndedBeforeItStartsLeavesALiveLoadAlone() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.pauseNextRead()
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        let live = Task { try await manager.refreshContacts(for: "owner") { true } }
        await waitUntilReadPaused(host)

        try await manager.refreshContacts(for: "owner") { false }
        await host.resumeRead(with: [aliceKey])
        try await live.value

        let reads = await host.reads
        XCTAssertEqual(reads, 1, "The ended session's refresh never read")
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey], "The live caller's load still applied")
        XCTAssertFalse(manager.isLoading)
    }

    // MARK: - Add

    func testAddContactSavesItOnTheHost() async throws {
        let host = FakeContactsHost(saved: [], blocked: [aliceKey])
        let manager = makeManager(host: host, fetch: { _ in publishedContactProfile })

        try await manager.addContact(publicKey: String(aliceKey.dropFirst(5)))

        let saved = await host.savedKeys
        XCTAssertEqual(saved, [aliceKey])
        let blocked = await host.blockedKeys
        XCTAssertTrue(blocked.isEmpty, "Adding a blocked contact unblocks it")
        XCTAssertEqual(manager.contacts.map(\.displayName), ["Alice"])

        let reloaded = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await reloaded.loadContacts(for: "owner")
        XCTAssertEqual(reloaded.contacts.map(\.displayName), [placeholderName(aliceKey)], "Only pubky.app names a contact")
    }

    func testAddContactKeepsAPassedProfileAndFallsBackToAPlaceholder() async throws {
        let host = FakeContactsHost(saved: [])
        let manager = makeManager(host: host, fetch: { _ in throw PubkyServiceError.profileNotFound })

        try await manager.addContact(publicKey: aliceKey, existingProfile: makeProfile(publicKey: "other"))
        try await manager.addContact(publicKey: bobKey)

        XCTAssertEqual(manager.contacts.first { $0.publicKey == aliceKey }?.profile.publicKey, aliceKey)
        XCTAssertEqual(manager.contacts.first { $0.publicKey == aliceKey }?.displayName, "Alice")
        XCTAssertTrue(try XCTUnwrap(manager.contacts.first { $0.publicKey == bobKey }).profile.isPlaceholder)
    }

    func testAddContactRefusesInvalidOwnAndExistingKeys() async {
        let host = FakeContactsHost(saved: [])
        let manager = makeManager(host: host, fetch: { _ in publishedContactProfile })
        manager.contacts = [makeContact(publicKey: bobKey)]

        await assertAddFails(manager, "pubkyinvalid", own: nil, with: .invalidPublicKey)
        await assertAddFails(manager, aliceKey, own: aliceKey, with: .cannotAddYourself)
        await assertAddFails(manager, bobKey, own: nil, with: .alreadyExists)
        let saved = await host.savedKeys
        XCTAssertTrue(saved.isEmpty)
    }

    func testAddContactThatAResetOvertakesSavesAndListsNothing() async {
        let lookups = HeldProfileLookups(publishedProfiles: [publishedContactProfile])
        await lookups.hold()
        let host = FakeContactsHost(saved: [])
        let manager = makeManager(host: host, lookups: lookups)
        let lookupAdd = Task { try await manager.addContact(publicKey: aliceKey) }
        while await lookups.heldCount < 1 {
            await Task.yield()
        }
        manager.reset()
        await lookups.release()
        await assertCancelled(lookupAdd)
        let attempts = await host.saveAttempts
        XCTAssertTrue(attempts.isEmpty, "An add a reset overtook during its lookup saves nothing")

        await host.holdSaves()
        let saveAdd = Task { try await manager.addContact(publicKey: aliceKey, existingProfile: publishedContactProfile) }
        while await host.heldSaves < 1 {
            await Task.yield()
        }
        manager.reset()
        await host.releaseSaves()
        await assertCancelled(saveAdd)
        XCTAssertTrue(manager.contacts.isEmpty, "An add a reset overtook during its save adds nothing to the cleared list")

        await host.failSaves(of: [aliceKey])
        await host.holdSaves()
        let failedAdd = Task { try await manager.addContact(publicKey: aliceKey, existingProfile: publishedContactProfile) }
        while await host.heldSaves < 1 {
            await Task.yield()
        }
        manager.reset()
        await host.releaseSaves()
        await assertCancelled(failedAdd)
    }

    // MARK: - Payment requests

    func testAContactAddedOrImportedIsCheckedForPaymentRequests() async throws {
        let manager = makeManager(host: FakeContactsHost(saved: []), fetch: { _ in publishedContactProfile }, isPaykitUIEnabled: { true })
        try await manager.loadContacts(for: ownerKey)

        try await manager.addContact(publicKey: aliceKey)
        try await waitUntilOffered(manager, [aliceKey])

        try await manager.importContacts(contacts: [makeContact(publicKey: bobKey)])
        try await waitUntilOffered(manager, [aliceKey, bobKey])
    }

    func testContactsAreCheckedForPaymentRequestsOncePaykitIsSwitchedOn() async throws {
        nonisolated(unsafe) var isOn = false
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), fetch: { _ in publishedContactProfile }, isPaykitUIEnabled: { isOn })
        try await manager.loadContacts(for: ownerKey)
        XCTAssertTrue(manager.paymentRequestReach.isEmpty)

        isOn = true
        try await manager.loadContacts(for: ownerKey)

        try await waitUntilOffered(manager, [aliceKey])
    }

    func testNoContactIsCheckedForPaymentRequestsWhilePaykitIsOff() async throws {
        let manager = makeManager(host: FakeContactsHost(saved: []), fetch: { _ in publishedContactProfile })

        try await manager.addContact(publicKey: aliceKey)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(manager.paymentRequestReach.isEmpty)
    }

    func testAContactKnownToHaveAnAppIsOfferedAfterARestartBeforeItsCheckEnds() async throws {
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let first = makeManager(host: host, apps: HeldAppLookups(with: [aliceKey]))
        try await first.loadContacts(for: ownerKey)
        try await waitUntilOffered(first, [aliceKey])
        try await waitUntilChecked(first, [aliceKey, bobKey])

        let failing = HeldAppLookups(with: nil)
        let offline = makeManager(host: host, apps: failing)
        try await offline.loadContacts(for: ownerKey)
        XCTAssertTrue(offline.paymentRequestTargets.map(\.publicKey).contains(aliceKey), "Known from the last check")
        // Bob is offered once his look-up failed, and Alice's, which failed as well, tells nothing.
        try await waitUntilOffered(offline, [aliceKey, bobKey])
        try await waitUntilCalled(failing, 2)

        let held = HeldAppLookups(with: [])
        await held.hold()
        let next = makeManager(host: host, apps: held)
        try await next.loadContacts(for: ownerKey)
        XCTAssertEqual(next.paymentRequestTargets.map(\.publicKey), [aliceKey], "A failed look-up forgets nothing")
        let start = ContinuousClock.now
        let canRequest = await next.canRequestPayment(from: aliceKey, waitingAtMost: .seconds(30))
        XCTAssertTrue(canRequest)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10), "Doesn't wait for the check")
        try await waitUntilCalled(held, 2)
        await held.release()
        try await waitUntilOffered(next, [])

        let later = HeldAppLookups(with: [])
        await later.hold()
        let last = makeManager(host: host, apps: later)
        try await last.loadContacts(for: ownerKey)
        XCTAssertEqual(last.paymentRequestTargets, [], "The last check found no app")
        await later.release()
    }

    func testWhoHasAnAppIsForgottenWithTheContactAndTheIdentity() async throws {
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let first = makeManager(host: host, apps: HeldAppLookups(with: [aliceKey, bobKey]))
        try await first.loadContacts(for: ownerKey)
        try await waitUntilOffered(first, [aliceKey, bobKey])

        let held = HeldAppLookups(with: [])
        await held.hold()
        let next = makeManager(host: host, apps: held)
        try await next.loadContacts(for: ownerKey)
        XCTAssertEqual(next.paymentRequestTargets.map(\.publicKey), [aliceKey, bobKey])
        try await next.removeContact(publicKey: bobKey)
        try await next.addContact(publicKey: bobKey, existingProfile: publishedContactProfile)
        XCTAssertEqual(next.paymentRequestTargets.map(\.publicKey), [aliceKey], "Saved again, so checked anew")
        let again = makeManager(host: host, apps: held)
        try await again.loadContacts(for: ownerKey)
        XCTAssertEqual(again.paymentRequestTargets.map(\.publicKey), [aliceKey])

        let other = makeManager(host: host, apps: held, identity: carolKey)
        try await other.loadContacts(for: carolKey)
        XCTAssertEqual(other.contacts.count, 2)
        XCTAssertEqual(other.paymentRequestTargets, [], "Another pubky knows nothing of it")
        await held.release()
    }

    func testACheckThatEndsAfterTheSignOutKeepsNothing() async throws {
        let signIn = TestSignIn()
        let apps = HeldAppLookups(with: [aliceKey])
        await apps.hold()
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), apps: apps, signIn: signIn)
        try await manager.loadContacts(for: ownerKey)
        try await waitUntilCalled(apps, 1)

        signIn.end()
        UserDefaults.standard.removeObject(forKey: RememberedContacts.key)
        await apps.release()
        try await waitUntilOffered(manager, [aliceKey])

        XCTAssertNil(UserDefaults.standard.data(forKey: RememberedContacts.key))
    }

    func testContactsNotKnownToHaveAnAppAreCheckedFirst() async throws {
        let known = ["b", "d", "e", "f", "g", "h", "j", "k", "m"].map(key)
        let last = key("z")
        let host = FakeContactsHost(saved: known + [last])
        let first = makeManager(host: host, apps: HeldAppLookups(with: Set(known)))
        try await first.loadContacts(for: ownerKey)
        try await waitUntilChecked(first, known + [last])

        let apps = HeldAppLookups(with: [])
        await apps.hold()
        let next = makeManager(host: host, apps: apps)
        try await next.loadContacts(for: ownerKey)
        XCTAssertEqual(next.contacts.last?.publicKey, last)
        try await waitUntilCalled(apps, 8)

        let called = await apps.calls
        XCTAssertTrue(called.contains(last))
        await apps.release()
    }

    private func waitUntilChecked(
        _ manager: ContactsManager, _ publicKeys: [String], file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        for _ in 0 ..< 300 where Set(manager.paymentRequestReach.keys) != Set(publicKeys) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(Set(manager.paymentRequestReach.keys), Set(publicKeys), file: file, line: line)
    }

    private func waitUntilCalled(_ apps: HeldAppLookups, _ count: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0 ..< 300 {
            if await apps.calls.count >= count {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Fewer than \(count) look-ups", file: file, line: line)
    }

    private func waitUntilOffered(
        _ manager: ContactsManager,
        _ publicKeys: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0 ..< 300 where manager.paymentRequestTargets.map(\.publicKey) != publicKeys {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(manager.paymentRequestTargets.map(\.publicKey), publicKeys, file: file, line: line)
    }

    // MARK: - Import

    func testImportSavesSelectedContactsSkippingDuplicates() async throws {
        let host = FakeContactsHost(saved: [])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        let prepared = [aliceKey, bobKey, carolKey].map(makeContact)

        try await manager.importContacts(contacts: prepared + prepared)

        let saved = await host.saveAttempts
        XCTAssertEqual(saved, prepared.map(\.publicKey))
        let atOnce = await host.savedAtOnce
        XCTAssertEqual(atOnce, [prepared.map(\.publicKey)], "One call saves all")
        XCTAssertEqual(Set(manager.contacts), Set(prepared))
    }

    func testImportSavesTheOthersAfterAFailureAndRetriesOnlyTheFailedOne() async throws {
        let host = FakeContactsHost(saved: [])
        await host.failSaves(of: [bobKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        let existing = makeContact(publicKey: dianaKey)
        manager.contacts = [existing]
        let prepared = [aliceKey, bobKey, carolKey].map(makeContact)

        do {
            try await manager.importContacts(contacts: [existing] + prepared)
            XCTFail("Import should report the failed save")
        } catch {}
        XCTAssertEqual(Set(manager.contacts.map(\.publicKey)), [dianaKey, aliceKey, carolKey], "The other contacts are saved and listed")

        await host.failSaves(of: [])
        try await manager.importContacts(contacts: [existing] + prepared)
        let attempts = await host.saveAttempts
        XCTAssertEqual(attempts, [aliceKey, bobKey, carolKey, bobKey])
        XCTAssertEqual(Set(manager.contacts.map(\.publicKey)), [dianaKey, aliceKey, bobKey, carolKey])
    }

    func testImportStopsAtAFailureThatEveryOtherSaveWouldMeet() async {
        let failures: [Error] = [
            PaykitContactsError.walletUnavailable,
            PaykitRequestsError.walletPaused,
            PubkyServiceError.identityChanged,
            WalletError.Closed,
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")),
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "app_removed")),
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "scope_missing")),
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "device_clock_off")),
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "dispatch_permission_missing")),
            WalletError.Recovery(failure: PaykitFakeFailure(code: "dispatch_cert_expired")),
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_stale_timestamp")),
        ]
        for failure in failures {
            let host = FakeContactsHost(saved: [])
            await host.failSaves(of: [bobKey], with: failure)
            let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))

            do {
                try await manager.importContacts(contacts: [aliceKey, bobKey, carolKey].map(makeContact))
                XCTFail("Import should report \(failure)")
            } catch {}

            let attempts = await host.saveAttempts
            XCTAssertEqual(attempts, [aliceKey, bobKey], "\(failure)")
            XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey], "What is saved stays")
        }
    }

    func testAnImportHoldsThePaymentListsFromItsFirstSaveToItsLast() async {
        for failure: Error in [TransportError(), WalletError.Closed] {
            let host = FakeContactsHost(saved: [])
            await host.failSaves(of: [bobKey], with: failure)
            let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))

            _ = try? await manager.importContacts(contacts: [aliceKey, bobKey].map(makeContact))

            let calls = await host.savingManyCalls
            XCTAssertEqual(calls, ["true after 0", "false after 2"], "\(failure)")
        }
    }

    func testAnImportLeavesOutWhoIsNoContactOnceTheSavesEnded() async throws {
        let host = FakeContactsHost(saved: [])
        await host.unlist([bobKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))

        try await manager.importContacts(contacts: [aliceKey, bobKey].map(makeContact))

        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])
        let leftOut = await host.leftOut
        XCTAssertEqual(leftOut, [bobKey])
    }

    func testAnImportThatCantReadTheContactsAfterwardsListsAllAndLeavesTheListsToTheNextPass() async throws {
        let host = FakeContactsHost(saved: [])
        await host.failReads(with: TransportError())
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))

        try await manager.importContacts(contacts: [aliceKey, bobKey].map(makeContact))

        XCTAssertEqual(Set(manager.contacts.map(\.publicKey)), [aliceKey, bobKey])
        let leftOut = await host.leftOut
        XCTAssertEqual(leftOut, [aliceKey, bobKey])
    }

    func testARateLimitedFirstReadStopsTheImport() async {
        let host = FakeContactsHost(saved: [])
        let failure = PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 30000)
        await host.failRunReads(with: WalletError.RetryLater(failure: failure))
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))

        do {
            try await manager.importContacts(contacts: [aliceKey, bobKey].map(makeContact))
            XCTFail("Import should report the failed read")
        } catch {}

        let attempts = await host.saveAttempts
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertFalse(manager.isImportingContacts)
    }

    func testAnImportSavesThoseTheRunDidNotListWithoutAnotherRead() async throws {
        let host = FakeContactsHost(saved: [])
        await host.listForRuns([bobKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))

        try await manager.importContacts(contacts: [aliceKey, bobKey, carolKey].map(makeContact))

        let (new, attempts) = await (host.newSaves, host.saveAttempts)
        XCTAssertEqual(new, [aliceKey, carolKey])
        XCTAssertEqual(attempts, [aliceKey, bobKey, carolKey])
    }

    func testImportThatAResetOvertakesPublishesNothingAndIsCancelled() async {
        for saveFails in [false, true] {
            let host = FakeContactsHost(saved: [])
            if saveFails {
                await host.failSaves(of: [aliceKey])
            }
            await host.holdSaves()
            let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
            let importTask = Task { try await manager.importContacts(contacts: [aliceKey, bobKey].map(makeContact)) }
            while await host.heldSaves < 1 {
                await Task.yield()
            }
            manager.reset()
            await host.releaseSaves()
            await assertCancelled(importTask)
            let attempts = await host.saveAttempts
            XCTAssertEqual(attempts, [aliceKey], "The import stops saving once a reset overtakes it")
            XCTAssertTrue(manager.contacts.isEmpty, "An import a reset overtook adds nothing to the cleared list")
        }
    }

    func testImportedProfilesShowOnReloadButPlaceholdersAreLookedUp() async throws {
        let host = FakeContactsHost(saved: [])
        let lookups = HeldProfileLookups(profiles: [:])
        let manager = makeManager(host: host, lookups: lookups)
        let placeholder = Bitkit.PubkyContact(publicKey: bobKey, profile: .placeholder(publicKey: bobKey))
        try await manager.loadContacts(for: "owner")
        try await manager.importContacts(contacts: [makeContact(publicKey: aliceKey), placeholder])
        await manager.waitForProfileRefreshForTesting()

        var fetched = await lookups.fetchedKeys
        XCTAssertEqual(fetched, [bobKey], "Only the follow whose profile was not found is looked up")

        try await manager.loadContacts(for: "owner")
        await manager.waitForProfileRefreshForTesting()

        fetched = await lookups.fetchedKeys
        XCTAssertEqual(fetched, [bobKey, bobKey], "And once again by the next load")
        XCTAssertEqual(manager.contacts.first { $0.publicKey == aliceKey }?.displayName, "Alice")
    }

    /// Names not found by the time of the import are looked up afterwards, no more at once than during it.
    func testTheContactsImportedUnderTheirKeysAreLookedUpSixAtOnce() async throws {
        let keys = "abcdefgh".map { "pubky" + String(repeating: $0, count: 52) }
        let lookups = HeldProfileLookups(profiles: [:])
        await lookups.hold()
        let manager = makeManager(host: FakeContactsHost(saved: []), lookups: lookups)

        try await manager.importContacts(contacts: keys.map { Bitkit.PubkyContact(publicKey: $0, profile: .placeholder(publicKey: $0)) })
        await waitForLookups(lookups, held: ContactsManager.maxConcurrentImportLookups)
        try? await Task.sleep(for: .milliseconds(50))

        var fetched = await lookups.fetchedKeys
        XCTAssertEqual(fetched.count, ContactsManager.maxConcurrentImportLookups)

        await lookups.release()
        await manager.waitForProfileRefreshForTesting()
        fetched = await lookups.fetchedKeys
        XCTAssertEqual(fetched.sorted(), keys, "Each of them once")
    }

    /// One under way when the import ends goes on, so its name shows though no later lookup would find it.
    func testAnImportLeavesTheLookupsUnderWayRunning() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice"])
        await lookups.hold()
        let manager = makeManager(host: host, lookups: lookups)
        try await manager.loadContacts(for: "owner")
        await waitForLookups(lookups, held: 1)
        await lookups.fail()

        try await manager.importContacts(contacts: [Bitkit.PubkyContact(publicKey: bobKey, profile: .placeholder(publicKey: bobKey))])
        await lookups.release()
        await manager.waitForProfileRefreshForTesting()

        XCTAssertEqual(manager.contacts.first { $0.publicKey == aliceKey }?.displayName, "Alice")
    }

    // MARK: - Import names

    func testAnImportOffersEveryFollowBeforeItsNameIsRead() async throws {
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice"])
        await lookups.hold()
        let manager = makeImportManager(follows: [aliceKey, bobKey], lookups: lookups)

        let preparation = await manager.prepareImport(profile: nil, publicKey: carolKey)

        XCTAssertTrue(preparation.isReady)
        XCTAssertEqual(manager.pendingImportContacts.map(\.publicKey).sorted(), [aliceKey, bobKey].sorted())
        XCTAssertTrue(manager.pendingImportContacts.allSatisfy(\.profile.isPlaceholder))

        await waitForLookups(lookups, held: 2)
        await lookups.release()
        await manager.waitForImportLookupsForTesting()

        XCTAssertEqual(manager.pendingImportContacts.first { $0.publicKey == aliceKey }?.displayName, "Alice")
        XCTAssertTrue(try XCTUnwrap(manager.pendingImportContacts.first { $0.publicKey == bobKey }).profile.isPlaceholder)
    }

    func testAnImportLooksUpSixNamesAtOnceAndNoMoreOnceLeft() async {
        let follows = "abcdefgh".map { "pubky" + String(repeating: $0, count: 52) }
        let lookups = HeldProfileLookups(profiles: [:])
        await lookups.hold()
        let manager = makeImportManager(follows: follows, lookups: lookups)

        await manager.prepareImport(profile: nil, publicKey: carolKey)
        await waitForLookups(lookups, held: ContactsManager.maxConcurrentImportLookups)
        manager.clearPendingImport()
        await lookups.release()
        try? await Task.sleep(for: .milliseconds(50))

        let fetched = await lookups.fetchedKeys
        XCTAssertEqual(fetched.count, ContactsManager.maxConcurrentImportLookups)
    }

    func testANameThatTakesTooLongLeavesTheFollowImportable() async throws {
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice"])
        await lookups.hold()
        let host = FakeContactsHost(saved: [])
        let manager = makeImportManager(follows: [aliceKey], lookups: lookups, host: host, timeout: .milliseconds(20))

        await manager.prepareImport(profile: nil, publicKey: carolKey)
        await manager.waitForImportLookupsForTesting()
        XCTAssertTrue(try XCTUnwrap(manager.pendingImportContacts.first).profile.isPlaceholder)
        try await manager.importContacts(contacts: manager.pendingImportContacts)
        await lookups.release()

        let saved = await host.savedKeys
        XCTAssertEqual(saved, [aliceKey])
    }

    func testANameStillMissingAtImportShowsInTheContactListOnceRead() async throws {
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice"])
        await lookups.hold()
        let manager = makeImportManager(follows: [aliceKey], lookups: lookups)
        guard case let .ready(token) = await manager.prepareImport(profile: nil, publicKey: carolKey) else {
            return XCTFail("The import should be ready")
        }

        try await manager.importContacts(contacts: manager.pendingImportContacts)
        XCTAssertTrue(manager.completePendingImport(token: token))
        XCTAssertTrue(try XCTUnwrap(manager.contacts.first).profile.isPlaceholder)

        await waitForLookups(lookups, held: 2)
        await lookups.release()
        await manager.waitForProfileRefreshForTesting()

        XCTAssertEqual(manager.contacts.map(\.displayName), ["Alice"])
    }

    private func makeImportManager(
        follows: [String], lookups: HeldProfileLookups, host: FakeContactsHost = FakeContactsHost(saved: []), timeout: Duration = .seconds(10)
    ) -> ContactsManager {
        ContactsManager(
            contactsHost: host,
            fetchFollows: { _ in follows },
            fetchRemoteProfile: { try await lookups.fetch($0) },
            shopContactImporter: ShopContactImporter(listPage: { _, _, _ in [] }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false }),
            isPaykitUIEnabled: { false },
            importLookupTimeout: timeout
        )
    }

    private func waitForLookups(_ lookups: HeldProfileLookups, held: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while await lookups.heldCount < held {
            guard ContinuousClock.now < deadline else {
                return XCTFail("The lookups never started", file: file, line: line)
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Discovery

    func testDiscoveryExcludesSelfFollowsBeforeResolvingAndImportingContacts() async throws {
        let ownKey = String(aliceKey.dropFirst(5))
        let friend = makeContact(publicKey: bobKey)
        let cases: [([String], [Bitkit.PubkyContact])] = [
            ([ownKey, aliceKey, friend.publicKey], [friend]),
            ([ownKey, aliceKey], []),
        ]

        for (followKeys, expected) in cases {
            let host = FakeContactsHost(saved: [])
            let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
            await manager.discoverRemoteContacts(publicKey: ownKey, fetchContactKeys: { publicKey in
                XCTAssertEqual(publicKey, aliceKey)
                return followKeys
            }, resolveProfile: { publicKey in
                XCTAssertFalse(PubkyPublicKeyFormat.matches(publicKey, aliceKey))
                return friend.profile
            })
            await manager.waitForImportLookupsForTesting()

            XCTAssertEqual(manager.pendingImportContacts, expected)
            try await manager.importContacts(contacts: manager.pendingImportContacts)
            let saved = await host.savedKeys
            XCTAssertEqual(saved, expected.map(\.publicKey))
        }
    }

    func testDiscoveryLeavesOutPubkyAppModerationAccounts() async {
        let moderationKeys = [
            "pubkyeuarj183st16psbzusb44usk8i1k5foubnw7zt3n3j8h9zxg6hro",
            "nto4u7kkagk5hfjk4wgueemzy61nssic811hid1ty9u81uatmqzy",
        ]
        let friend = makeContact(publicKey: bobKey)
        let cases: [([String], [Bitkit.PubkyContact])] = [
            (moderationKeys + [friend.publicKey], [friend]),
            (moderationKeys, []),
        ]

        for (followKeys, expected) in cases {
            let manager = makeManager(host: FakeContactsHost(saved: []), lookups: HeldProfileLookups(profiles: [:]))
            await manager.discoverRemoteContacts(publicKey: aliceKey, fetchContactKeys: { _ in followKeys }, resolveProfile: { publicKey in
                XCTAssertFalse(moderationKeys.contains { PubkyPublicKeyFormat.matches(publicKey, $0) })
                return friend.profile
            })
            await manager.waitForImportLookupsForTesting()

            XCTAssertEqual(manager.pendingImportContacts, expected)
        }
    }

    func testDiscoveryListsAFollowListedTwiceOnce() async {
        let friend = makeContact(publicKey: bobKey)
        let manager = makeManager(host: FakeContactsHost(saved: []), lookups: HeldProfileLookups(profiles: [:]))

        await manager.discoverRemoteContacts(
            publicKey: aliceKey, fetchContactKeys: { _ in [friend.publicKey, friend.publicKey] }, resolveProfile: { _ in friend.profile }
        )
        await manager.waitForImportLookupsForTesting()

        XCTAssertEqual(manager.pendingImportContacts, [friend])
    }

    func testPreparingAnImportReadsFollowsAndShowsAPlaceholderForAMissingProfile() async throws {
        let lookups = HeldProfileLookups(publishedProfiles: [publishedContactProfile])
        let manager = ContactsManager(
            contactsHost: FakeContactsHost(saved: []),
            fetchFollows: { owner in
                XCTAssertEqual(owner, carolKey)
                return [aliceKey, bobKey]
            },
            fetchRemoteProfile: { try await lookups.fetch($0) },
            shopContactImporter: ShopContactImporter(listPage: { _, _, _ in [] }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false })
        )

        let preparation = await manager.prepareImport(profile: nil, publicKey: carolKey)

        XCTAssertTrue(preparation.isReady)
        XCTAssertTrue(manager.hasPendingImport)
        XCTAssertEqual(manager.pendingImportProfile?.publicKey, carolKey)
        await manager.waitForImportLookupsForTesting()
        XCTAssertEqual(manager.pendingImportContacts.map(\.publicKey), [aliceKey, bobKey])
        XCTAssertTrue(try XCTUnwrap(manager.pendingImportContacts.last).profile.isPlaceholder)
    }

    func testAPreparedImportIsClearedOnlyByItsOwnToken() async {
        let manager = ContactsManager(
            contactsHost: FakeContactsHost(saved: []),
            fetchFollows: { _ in [aliceKey] },
            fetchRemoteProfile: { _ in nil },
            shopContactImporter: ShopContactImporter(listPage: { _, _, _ in [] }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false })
        )

        guard case let .ready(first) = await manager.prepareImport(profile: nil, publicKey: carolKey) else {
            return XCTFail("Follows to import")
        }
        manager.clearPendingImport(token: first)
        XCTAssertFalse(manager.hasPendingImport, "Its own token clears it")

        guard case let .ready(second) = await manager.prepareImport(profile: nil, publicKey: carolKey) else {
            return XCTFail("Follows to import")
        }
        manager.clearPendingImport(token: first)
        XCTAssertTrue(manager.hasPendingImport, "An earlier import's token leaves the later one")
        manager.clearPendingImport(token: second)
        XCTAssertFalse(manager.hasPendingImport)
    }

    func testPreparingAnImportWithoutFollowsHasNothingToImport() async {
        for follows in [Result<[String], Error>.success([]), .failure(PubkyServiceError.profileNotFound)] {
            let manager = ContactsManager(
                contactsHost: FakeContactsHost(saved: []),
                fetchFollows: { _ in try follows.get() },
                fetchRemoteProfile: { _ in nil },
                shopContactImporter: ShopContactImporter(
                    listPage: { _, _, _ in [] },
                    fetchFile: { _, _ in Data() },
                    saveContacts: { _, _, _ in false }
                )
            )
            let preparation = await manager.prepareImport(profile: makeProfile(publicKey: carolKey), publicKey: carolKey)
            XCTAssertEqual(preparation, .none, "Told apart from an overtaken import")
            XCTAssertFalse(manager.hasPendingImport)
        }
    }

    func testAnImportThatAResetOvertakesLeavesNothingPending() async {
        final class ManagerBox: @unchecked Sendable {
            weak var manager: ContactsManager?
        }
        let box = ManagerBox()
        let manager = ContactsManager(
            contactsHost: FakeContactsHost(saved: []),
            fetchFollows: { _ in
                await MainActor.run { box.manager?.reset() }
                return [aliceKey]
            },
            fetchRemoteProfile: { _ in nil },
            shopContactImporter: ShopContactImporter(listPage: { _, _, _ in [] }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false })
        )
        box.manager = manager

        let preparation = await manager.prepareImport(profile: nil, publicKey: carolKey)

        XCTAssertEqual(preparation, .overtaken)
        XCTAssertFalse(manager.hasPendingImport)
        XCTAssertTrue(manager.pendingImportContacts.isEmpty)
    }

    func testAnOvertakenImportLeavesTheNewerIdentitysImportPending() async {
        let (release, releaseCarol) = AsyncStream<Void>.makeStream()
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let manager = ContactsManager(
            contactsHost: FakeContactsHost(saved: []),
            fetchFollows: { owner in
                if PubkyPublicKeyFormat.matches(owner, carolKey) {
                    markStarted.yield()
                    for await _ in release {}
                    return [bobKey]
                }
                return [bobKey]
            },
            fetchRemoteProfile: { _ in nil },
            shopContactImporter: ShopContactImporter(listPage: { _, _, _ in [] }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false })
        )
        let stale = Task { await manager.prepareImport(profile: nil, publicKey: carolKey) }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()

        let preparation = await manager.prepareImport(profile: nil, publicKey: aliceKey)
        releaseCarol.finish()
        let stalePreparation = await stale.value

        XCTAssertTrue(preparation.isReady)
        XCTAssertEqual(stalePreparation, .overtaken)
        XCTAssertTrue(manager.hasPendingImport, "The newer identity's import stays pending")
        XCTAssertEqual(manager.pendingImportContacts.map(\.publicKey), [bobKey])
    }

    func testAnEarlierImportOfTheSameIdentityLeavesTheLaterOnePending() async {
        let (release, releaseFirst) = AsyncStream<Void>.makeStream()
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let manager = ContactsManager(
            contactsHost: FakeContactsHost(saved: []),
            fetchFollows: { _ in
                if calls.withLock({ $0 += 1; return $0 }) == 1 {
                    markStarted.yield()
                    for await _ in release {}
                    return [aliceKey]
                }
                return [bobKey]
            },
            fetchRemoteProfile: { _ in nil },
            shopContactImporter: ShopContactImporter(listPage: { _, _, _ in [] }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false })
        )
        let earlier = Task { await manager.prepareImport(profile: nil, publicKey: carolKey) }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()

        let preparation = await manager.prepareImport(profile: nil, publicKey: carolKey)
        releaseFirst.finish()
        let earlierPreparation = await earlier.value

        XCTAssertTrue(preparation.isReady)
        XCTAssertEqual(earlierPreparation, .overtaken)
        XCTAssertEqual(manager.pendingImportContacts.map(\.publicKey), [bobKey], "The earlier discovery writes nothing")
    }

    func testATagChangeKeepsTheEditAnotherPhoneMadeMeanwhile() async throws {
        storeEdits([aliceKey: PubkyProfileData(name: "Alice", bio: "", image: nil, links: [], tags: ["mine"])])
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: ownerKey)
        let shown = try XCTUnwrap(manager.contacts.first?.profile)
        let theirs = PubkyProfileData(name: "Al", bio: "Theirs", image: nil, links: [], tags: ["theirs"])
        ContactEdits().merge([ownerKey: [aliceKey: PubkyContactEdit(profile: theirs, updatedAt: 5)]])

        try await manager.updateContactTags(
            publicKey: aliceKey, shownProfile: shown, expectedIdentity: ownerKey, isSessionCurrent: { true }
        ) { $0 + ["friend"] }.value

        XCTAssertEqual(savedEdits, [
            aliceKey: PubkyProfileData(name: "Al", bio: "Theirs", image: nil, links: [], tags: ["theirs", "friend"]),
        ])
    }

    // MARK: - Remove

    func testRemovingAndImportingTakeKeysInAnyCase() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")

        try await manager.removeContact(publicKey: " " + String(aliceKey.dropFirst(5)).uppercased())
        try await manager.importContacts(contacts: [makeContact(publicKey: bobKey.uppercased()), makeContact(publicKey: "not-a-key")])

        let saved = await host.savedKeys
        XCTAssertEqual(saved, [bobKey], "The import saves the canonical key and skips an invalid one")
        XCTAssertEqual(manager.contacts.map(\.publicKey), [bobKey])
    }

    func testEditsAfterARemovalWriteNothing() async throws {
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")
        let shown = try XCTUnwrap(manager.contacts.first?.profile)

        try await manager.removeContact(publicKey: aliceKey)
        try await manager.updateContactTags(
            publicKey: aliceKey, shownProfile: shown, expectedIdentity: ownerKey, isSessionCurrent: { true }
        ) { $0 + ["friend"] }.value
        let saved = try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
            ContactEdit(name: "Mine", bio: "", imageUrl: nil, links: [], tags: [])
        }

        XCTAssertNil(saved)
        XCTAssertNil(savedEdits, "A removed contact's edit stays gone")
    }

    func testAContactRemovedHereAndSavedAgainElsewhereTakesEditsOnceReloaded() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")
        try await manager.removeContact(publicKey: aliceKey)
        // Another device saves the contact again.
        await host.resumeRead(with: [aliceKey])

        try await manager.refreshContacts(for: "owner")
        let saved = try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
            ContactEdit(name: "Mine", bio: "", imageUrl: nil, links: [], tags: [])
        }

        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])
        XCTAssertNotNil(saved, "The contact listed again takes the edit")
    }

    func testAnEditOrTagChangeFromBeforeARemovalWritesNothingOnceTheContactIsAddedBack() async throws {
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")
        let shown = try XCTUnwrap(manager.contacts.first?.profile)

        let (upload, finishUpload) = AsyncStream<Void>.makeStream()
        let (uploading, markUploading) = AsyncStream<Void>.makeStream()
        let edit = Task {
            try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
                markUploading.yield()
                for await _ in upload {}
                return ContactEdit(name: "Old", bio: "", imageUrl: nil, links: [], tags: [])
            }
        }
        var uploadStarted = uploading.makeAsyncIterator()
        _ = await uploadStarted.next()
        // Queued behind the edit, so it is still waiting when the contact goes.
        let change = manager.updateContactTags(
            publicKey: aliceKey, shownProfile: shown, expectedIdentity: ownerKey, isSessionCurrent: { true }
        ) { $0 + ["old"] }
        try await manager.removeContact(publicKey: aliceKey)
        try await manager.addContact(publicKey: aliceKey, existingProfile: shown)
        finishUpload.finish()
        let saved = try await edit.value
        _ = try? await change.value

        XCTAssertNil(saved)
        XCTAssertNil(savedEdits, "Nothing from before the removal lands on the added-back contact")
    }

    func testAnEditOfARemovedContactNeverUploadsAndAFailedUploadAfterARemovalIsQuiet() async throws {
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")
        let shown = try XCTUnwrap(manager.contacts.first?.profile)

        // An upload under way when the contact goes fails: that failure is the removal's, not an error to show.
        let (upload, finishUpload) = AsyncStream<Void>.makeStream()
        let (uploading, markUploading) = AsyncStream<Void>.makeStream()
        let failing = Task {
            try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
                markUploading.yield()
                for await _ in upload {}
                throw CancellationError()
            }
        }
        var uploadStarted = uploading.makeAsyncIterator()
        _ = await uploadStarted.next()
        try await manager.removeContact(publicKey: aliceKey)
        finishUpload.finish()
        let failed = try await failing.value
        XCTAssertNil(failed)

        // An edit screen left open on the removed contact, saved after it is added back elsewhere.
        var uploads = 0
        let saved = try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
            uploads += 1
            return ContactEdit(name: "Stale", bio: "", imageUrl: nil, links: [], tags: [])
        }
        let change = manager.updateContactTags(
            publicKey: aliceKey, shownProfile: shown, expectedIdentity: ownerKey, isSessionCurrent: { true }
        ) { $0 + ["stale"] }
        try await manager.addContact(publicKey: aliceKey, existingProfile: shown)
        _ = try? await change.value

        XCTAssertNil(saved)
        XCTAssertEqual(uploads, 0, "Nothing uploads for a removed contact")
        XCTAssertNil(savedEdits, "Nothing lands on the added-back contact")
    }

    func testRemovingAContactDropsItsEdit() async throws {
        storeEdits([aliceKey: PubkyProfileData(name: "Mine", bio: "", image: nil, links: [], tags: [])])
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: ownerKey)

        try await manager.removeContact(publicKey: aliceKey)

        XCTAssertEqual(manager.contacts.map(\.publicKey), [bobKey])
        let saved = await host.savedKeys
        XCTAssertEqual(saved, [bobKey])
        XCTAssertNil(savedEdits)
        XCTAssertFalse(manager.isRemoving(publicKey: aliceKey))
        await manager.waitForProfileRefreshForTesting()
    }

    func testFailedContactRemovalKeepsTheContactAndEndsItsRunningMark() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        await host.failRemovals(of: [aliceKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")

        do {
            try await manager.removeContact(publicKey: aliceKey)
            XCTFail("The removal failed")
        } catch {}
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])
        XCTAssertFalse(manager.isRemoving(publicKey: aliceKey))
        await manager.waitForProfileRefreshForTesting()
    }

    func testAnAddDuringTheSessionsFirstLoadIsKept() async throws {
        let host = FakeContactsHost(saved: [])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        await host.holdSaves()

        let add = Task { try await manager.addContact(publicKey: aliceKey, existingProfile: makeProfile(publicKey: aliceKey)) }
        while await host.heldSaves < 1 {
            await Task.yield()
        }
        try await manager.loadContacts(for: "owner")
        await host.releaseSaves()
        try await add.value

        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])
    }

    func testContactRemovalLeavesTheContactsOfASessionThatStartedMeanwhile() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")
        await host.holdRemovals()

        let removal = Task { try await manager.removeContact(publicKey: aliceKey) }
        while await host.heldRemovals < 1 {
            await Task.yield()
        }
        XCTAssertTrue(manager.isRemoving(publicKey: aliceKey))
        manager.reset()
        manager.contacts = [makeContact(publicKey: aliceKey)]
        await host.releaseRemovals()
        do {
            try await removal.value
            XCTFail("An overtaken removal reports it was cancelled")
        } catch is CancellationError {}

        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey], "The next session's list is left as it is")
        XCTAssertFalse(manager.isRemoving(publicKey: aliceKey))
    }

    /// A sign-out closes the wallet before the contacts reset, so an add, import or removal under way fails with a wallet
    /// error first; that is the sign-out's cancellation, not an error to show.
    func testASignOutThatClosesTheWalletCancelsAnAddImportOrRemovalQuietly() async throws {
        let host = FakeContactsHost(saved: [bobKey])
        await host.failSaves(of: [aliceKey, carolKey])
        await host.failRemovals(of: [bobKey])
        await host.holdSaves()
        await host.holdRemovals()
        let signIn = TestSignIn()
        let manager = makeManager(host: host, fetch: { _ in publishedContactProfile }, signIn: signIn)
        try await manager.loadContacts(for: "owner")

        let add = Task { try await manager.addContact(publicKey: aliceKey, existingProfile: publishedContactProfile) }
        let importing = Task { try await manager.importContacts(contacts: [makeContact(publicKey: carolKey)]) }
        let removal = Task { try await manager.removeContact(publicKey: bobKey) }
        while await host.heldSaves < 2 {
            await Task.yield()
        }
        while await host.heldRemovals < 1 {
            await Task.yield()
        }
        signIn.end()
        await host.releaseSaves()
        await host.releaseRemovals()

        await assertCancelled(add)
        await assertCancelled(importing)
        do {
            try await removal.value
            XCTFail("A removal a sign-out overtook reports it was cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(manager.contacts.map(\.publicKey), [bobKey], "Nothing changes in the list the sign-out is clearing")

        // Started once the sign-in has already ended, they cancel before touching the wallet and leave the list to the sign-out.
        await host.releaseSaves()
        await host.releaseRemovals()
        await host.failSaves(of: [])
        await host.failRemovals(of: [])
        let savedBefore = await host.savedKeys
        await assertCancelled(Task { try await manager.addContact(publicKey: aliceKey, ownPublicKey: "owner") })
        await assertCancelled(Task { try await manager.importContacts(contacts: [makeContact(publicKey: carolKey)]) })
        await assertCancelled(Task { try await manager.removeContact(publicKey: bobKey) })
        await assertCancelled(Task { try await manager.deleteAllContacts() })
        let saved = await host.savedKeys
        XCTAssertEqual(saved, savedBefore)
        XCTAssertEqual(manager.contacts.map(\.publicKey), [bobKey])
    }

    func testRemovingAContactStopsItsQueuedProfileLookup() async throws {
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice", bobKey: "Bob"])
        await lookups.hold()
        let manager = makeManager(host: host, lookups: lookups)
        try await manager.loadContacts(for: "owner")
        while await lookups.heldCount < 2 {
            await Task.yield()
        }

        try await manager.removeContact(publicKey: aliceKey)
        manager.contacts.append(Bitkit.PubkyContact(
            publicKey: aliceKey,
            profile: .forDisplay(publicKey: aliceKey, name: "Added back", imageUrl: nil)
        ))
        await lookups.release()
        await manager.waitForProfileRefreshForTesting()

        XCTAssertEqual(manager.contacts.first { $0.publicKey == aliceKey }?.displayName, "Added back", "A removed contact's lookup never lands")
        XCTAssertEqual(manager.contacts.first { $0.publicKey == bobKey }?.displayName, "Bob")
    }

    func testACounterpartyShowsAsItsContactNameOrItsShortKey() {
        // Its own wallet starts, so a start of the app's Paykit wallet meanwhile can't hold the names back.
        let manager = ContactsManager(walletStarts: PaykitWalletStarts(), isPaykitUIEnabled: { false })
        let short = PubkyPublicKeyFormat.displayTruncated(bobKey)

        XCTAssertEqual(manager.shownName(bobKey), short, "Offline no load runs, so the key shows")
        manager.isLoading = true
        XCTAssertEqual(manager.shownName(bobKey), "", "A saved contact's key doesn't stand in while the first load runs")
        XCTAssertEqual(manager.nameInText(bobKey), short, "A sentence is never left blank")

        manager.contacts = [Bitkit.PubkyContact(publicKey: bobKey, profile: .forDisplay(publicKey: bobKey, name: "Bob", imageUrl: nil))]
        XCTAssertEqual(manager.shownName(bobKey), "Bob")
        XCTAssertEqual(manager.nameInText(bobKey), "Bob")
        manager.isLoading = false
        manager.hasLoaded = true
        XCTAssertEqual(manager.shownName(aliceKey), PubkyPublicKeyFormat.displayTruncated(aliceKey))
    }

    func testDeleteAllContactsRemovesEveryContactAndItsLocalData() async throws {
        storeEdits([bobKey: PubkyProfileData(name: "Mine", bio: "", image: nil, links: [], tags: [])])
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let lookups = HeldProfileLookups(profiles: [aliceKey: "Alice"])
        await lookups.hold()
        let manager = makeManager(host: host, lookups: lookups)
        try await manager.loadContacts(for: ownerKey)

        try await manager.deleteAllContacts()
        await lookups.release()

        XCTAssertTrue(manager.contacts.isEmpty)
        let saved = await host.savedKeys
        XCTAssertTrue(saved.isEmpty)
        XCTAssertNil(savedEdits)
    }

    func testAResetStopsDeletingAllContactsAndTurnsTheirWalletErrorsIntoCancellation() async throws {
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")
        await host.holdRemovals()

        let deletion = Task { try await manager.deleteAllContacts() }
        while await host.heldRemovals < 1 {
            await Task.yield()
        }
        manager.reset()
        manager.contacts = [makeContact(publicKey: bobKey)]
        await host.releaseRemovals()
        do {
            try await deletion.value
            XCTFail("An overtaken deletion reports it was cancelled")
        } catch is CancellationError {}
        let saved = await host.savedKeys
        XCTAssertEqual(saved.count, 1, "Nothing is removed after the reset")
        XCTAssertEqual(manager.contacts.map(\.publicKey), [bobKey], "The next session's list is left as it is")

        await host.pauseNextRead()
        let cleanup = Task { await manager.deleteAllContactsBestEffort() }
        await waitUntilReadPaused(host)
        await host.failReads(with: PaykitContactsError.walletUnavailable)
        manager.reset()
        manager.contacts = [makeContact(publicKey: bobKey)]
        await host.resumeRead(with: [bobKey])
        await cleanup.value
        XCTAssertEqual(manager.contacts.map(\.publicKey), [bobKey], "A best-effort cleanup keeps the next session's list")
    }

    func testAContactRemovalFailedByAResetIsCancelled() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")
        await host.holdRemovals()
        await host.failRemovals(of: [aliceKey])

        let removal = Task { try await manager.removeContact(publicKey: aliceKey) }
        while await host.heldRemovals < 1 {
            await Task.yield()
        }
        manager.reset()
        await host.releaseRemovals()
        do {
            try await removal.value
            XCTFail("A removal a reset failed reports it was cancelled")
        } catch is CancellationError {}
    }

    func testDeleteAllContactsKeepsTheContactsItCouldNotRemove() async throws {
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        await host.failRemovals(of: [bobKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")

        do {
            try await manager.deleteAllContacts()
            XCTFail("One removal failed")
        } catch {}

        XCTAssertEqual(manager.contacts.map(\.publicKey), [bobKey])

        await host.failRemovals(of: [])
        try await manager.deleteAllContacts()
        XCTAssertTrue(manager.contacts.isEmpty, "Deleting again finishes it")
    }

    func testADeletedContactIsRememberedForItsIdentityUntilTheUserAddsItAgain() async throws {
        let deleted = DeletedContacts()
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")

        try await manager.removeContact(publicKey: aliceKey)
        XCTAssertTrue(deleted.contains(aliceKey, of: ownerKey))
        XCTAssertFalse(deleted.contains(aliceKey, of: carolKey), "Another identity's contacts are its own")
        XCTAssertFalse(deleted.contains(bobKey, of: ownerKey))
        try await manager.deleteAllContacts()
        XCTAssertTrue(deleted.contains(bobKey, of: ownerKey))

        await host.failSaves(of: [aliceKey, bobKey])
        do {
            try await manager.addContact(publicKey: aliceKey, existingProfile: makeContact(publicKey: aliceKey).profile)
            XCTFail("The wallet didn't save Alice")
        } catch {}
        do {
            try await manager.importContacts(contacts: [makeContact(publicKey: bobKey)])
            XCTFail("The wallet didn't save Bob")
        } catch {}
        XCTAssertEqual(deleted.all, [ownerKey: [aliceKey, bobKey].sorted()])

        await host.failSaves(of: [])
        try await manager.addContact(publicKey: aliceKey, existingProfile: makeContact(publicKey: aliceKey).profile)
        try await manager.importContacts(contacts: [makeContact(publicKey: bobKey)])
        XCTAssertFalse(deleted.contains(aliceKey, of: ownerKey))
        XCTAssertFalse(deleted.contains(bobKey, of: ownerKey))

        // One import takes back the note of each it saved.
        try await manager.deleteAllContacts()
        try await manager.importContacts(contacts: [aliceKey, bobKey].map { makeContact(publicKey: $0) })
        XCTAssertEqual(deleted.all, [:])
    }

    /// The wallet can be open before the identity is known.
    func testADeletionIsToldAlsoWithoutAKnownOwner() async throws {
        var leaving: [Bool] = []
        let manager = makeManager(
            host: FakeContactsHost(saved: [aliceKey]), fetch: { _ in nil }, identity: nil, contactLeaving: { leaving.append($1) }
        )

        try await manager.removeContact(publicKey: aliceKey)

        XCTAssertEqual(leaving, [true, false])
    }

    func testADeletionIsNotedBeforeTheWalletRemovesTheContactAndNoLongerOnceThatFails() async throws {
        let deleted = DeletedContacts()
        // Another phone deleted Carol; this wallet still has her.
        try deleted.add(carolKey, of: ownerKey)
        let host = FakeContactsHost(saved: [aliceKey, bobKey, carolKey])
        await host.failRemovals(of: [aliceKey, carolKey])
        await host.holdRemovals()
        var leaving: [(key: String, isUnderWay: Bool, isListed: Bool)] = []
        let manager = makeManager(
            host: host, fetch: { _ in nil },
            contactLeaving: { leaving.append(($0, $1, deleted.contains($0, of: ownerKey))) }
        )
        try await manager.loadContacts(for: ownerKey)

        let removal = Task { try await manager.removeContact(publicKey: aliceKey) }
        while await host.heldRemovals < 1 {
            await Task.yield()
        }
        XCTAssertTrue(deleted.contains(aliceKey, of: ownerKey))
        XCTAssertEqual(leaving.map(\.key), [aliceKey])
        XCTAssertEqual(leaving.map(\.isUnderWay), [true])
        XCTAssertEqual(leaving.map(\.isListed), [false], "Known before the list has her")
        await host.releaseRemovals()
        let removed = await removal.result
        XCTAssertThrowsError(try removed.get())
        XCTAssertEqual(deleted.all, [ownerKey: [carolKey]])
        XCTAssertEqual(leaving.map(\.isUnderWay), [true, false])
        XCTAssertEqual(leaving.last?.isListed, false, "Until it is known that she stays")

        do {
            try await manager.deleteAllContacts()
            XCTFail("Two removals failed")
        } catch {}
        XCTAssertEqual(deleted.all, [ownerKey: [bobKey, carolKey].sorted()])
    }

    /// As from the contact's page and "Delete all" at once.
    func testAContactStaysNotedWhileAnotherRemovalOfThemRunsAndWhenAnyOfThemMayHaveWorked() async throws {
        let failure = PaykitContactsError.walletUnavailable
        let unclear = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))
        let ends: [(name: String, first: Error?, second: Error?, wasNoted: Bool, isNoted: Bool)] = [
            ("the second succeeds", failure, nil, false, true),
            ("both fail", failure, failure, false, false),
            ("both fail, noted before", failure, failure, true, true),
            ("the first may still work", unclear, failure, false, true),
            ("the wallet stood still after the first", nil, PaykitRequestsError.walletPaused, false, true),
        ]
        for (name, first, second, wasNoted, isNoted) in ends {
            UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
            let deleted = DeletedContacts()
            if wasNoted {
                try deleted.add(aliceKey, of: ownerKey)
            }
            let host = FakeContactsHost(saved: [aliceKey])
            let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
            try await manager.loadContacts(for: ownerKey)
            await host.holdRemovals()
            var removals: [Task<Void, Error>] = []
            for remove in [{ try await manager.removeContact(publicKey: aliceKey) }, { try await manager.deleteAllContacts() }] {
                removals.append(Task { try await remove() })
                while await host.heldRemovals < removals.count {
                    await Task.yield()
                }
            }

            for (removal, error) in zip(removals, [first, second]) {
                XCTAssertTrue(deleted.contains(aliceKey, of: ownerKey), "\(name): one still runs")
                await host.failRemovals(of: error == nil ? [] : [aliceKey], with: error ?? failure)
                await host.releaseNextRemoval()
                let ended = await removal.result
                XCTAssertEqual((try? ended.get()) != nil, error == nil, name)
            }

            XCTAssertEqual(deleted.contains(aliceKey, of: ownerKey), isNoted, name)

            // The next one decides by itself again.
            guard !isNoted else { continue }
            await host.failRemovals(of: [])
            await host.releaseRemovals()
            try await manager.removeContact(publicKey: aliceKey)
            XCTAssertTrue(deleted.contains(aliceKey, of: ownerKey), name)
        }
    }

    func testARemovalOfAllStaysNotedWhereTheWalletCouldNotTellThoughAReadStillListsTheContact() async throws {
        let failure = PaykitFakeFailure(code: "transport_no_answer")
        for error in [WalletError.Storage(failure: .Unknown), .Recovery(failure: failure), .Closed] {
            UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
            let host = FakeContactsHost(saved: [aliceKey])
            let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
            try await manager.loadContacts(for: ownerKey)
            await host.failRemovals(of: [aliceKey], with: error)

            do {
                try await manager.deleteAllContacts()
                XCTFail("The removal failed")
            } catch {}

            XCTAssertTrue(DeletedContacts().contains(aliceKey, of: ownerKey), "\(error)")
        }
    }

    func testAFailedRemovalStaysNotedWhileTheWalletCantTellIfItHasTheContact() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: ownerKey)
        await host.failRemovals(of: [aliceKey])
        await host.failReads(with: PaykitContactsError.walletUnavailable)

        do {
            try await manager.removeContact(publicKey: aliceKey)
            XCTFail("The removal failed")
        } catch {}

        XCTAssertEqual(DeletedContacts().all, [ownerKey: [aliceKey]])
    }

    /// Also while the user's acceptance of one has no answer.
    func testAContactWhoStaysForASubscriptionIsNotNotedThoughTheWalletCantTellIfItHasThem() async throws {
        let refusals: [Error] = [PaykitContactsError.activeSubscription(endsAt: nil), PaykitRequestsError.walletUnavailable]
        for refusal in refusals {
            let host = FakeContactsHost(saved: [aliceKey])
            let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
            try await manager.loadContacts(for: ownerKey)
            await host.failRemovals(of: [aliceKey], with: refusal, beforeRemoval: true)
            await host.failReads(with: PaykitContactsError.walletUnavailable)
            var changes = 0
            let backup = DeletedContacts.changedPublisher.sink { changes += 1 }

            do {
                try await manager.removeContact(publicKey: aliceKey)
                XCTFail("The contact stays: \(refusal)")
            } catch {}

            backup.cancel()
            XCTAssertEqual(changes, 0, "\(refusal): never noted")
            XCTAssertFalse(DeletedContacts().contains(aliceKey, of: ownerKey), "\(refusal)")
            UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
        }
    }

    func testARemovalPaykitMaySendAgainStaysNotedThoughTheWalletHasTheContact() async throws {
        for error in [
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")),
            .RetryLater(failure: PaykitFakeFailure(code: "transport_offline", keptBatch: Data([1]))),
            .Recovery(failure: PaykitFakeFailure(code: "recovery_required", keptBatch: Data([1]))),
        ] {
            UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
            let host = FakeContactsHost(saved: [aliceKey])
            let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
            try await manager.loadContacts(for: ownerKey)
            await host.failRemovals(of: [aliceKey], with: error)
            var changes = 0
            let backup = DeletedContacts.changedPublisher.sink { changes += 1 }

            do {
                try await manager.removeContact(publicKey: aliceKey)
                XCTFail("The removal failed")
            } catch {}
            backup.cancel()

            XCTAssertEqual(DeletedContacts().all, [ownerKey: [aliceKey]], "\(error)")
            XCTAssertEqual(changes, 1, "It's backed up all the same: \(error)")
        }
    }

    /// Another phone can have added them back since, which takes them out of the backup but not off the list here.
    func testDeletingAContactWhoIsOnTheListAlreadyIsBackedUp() async throws {
        try DeletedContacts().add(aliceKey, of: ownerKey)
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: ownerKey)
        var changes = 0
        let backup = DeletedContacts.changedPublisher.sink { changes += 1 }
        defer { backup.cancel() }

        try await manager.removeContact(publicKey: aliceKey)

        XCTAssertEqual(DeletedContacts().all, [ownerKey: [aliceKey]])
        XCTAssertEqual(changes, 1)
    }

    func testNobodyIsDeletedWhileThatCantBeNoted() async throws {
        let suite = "unwritable-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UnwritableDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let deleted = DeletedContacts(defaults: defaults)
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let manager = makeManager(host: host, fetch: { _ in nil }, deletedContacts: deleted)
        try await manager.loadContacts(for: ownerKey)

        for delete in [{ try await manager.removeContact(publicKey: aliceKey) }, { try await manager.deleteAllContacts() }] {
            do {
                try await delete()
                XCTFail("Deleted")
            } catch {
                XCTAssertEqual(LocalizationHelper.inEnglish { AppViewModel.toastDescription(for: error) }, "Please try again.")
            }
        }

        let saved = await host.savedKeys
        XCTAssertEqual(saved, [aliceKey, bobKey])
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey, bobKey])
        XCTAssertEqual(deleted.all, [:])
    }

    private final class UnwritableDefaults: UserDefaults {
        override func synchronize() -> Bool {
            false
        }
    }

    func testDeletingAllContactsAlsoRemembersThoseWithOnlyAnEditHere() async throws {
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: ownerKey)
        // Merged from another phone, whose copy would bring it back otherwise.
        storeEdits([bobKey: PubkyProfileData(name: "Bob", bio: "", image: nil, links: [], tags: [])])

        try await manager.deleteAllContacts()

        XCTAssertNil(savedEdits)
        XCTAssertEqual(DeletedContacts().all, [ownerKey: [aliceKey, bobKey].sorted()])
    }

    func testBestEffortDeleteClearsLocalContactsWhenTheWalletIsUnavailable() async throws {
        storeEdits([bobKey: PubkyProfileData(name: "Mine", bio: "", image: nil, links: [], tags: [])])
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: ownerKey)
        await host.failReads(with: PaykitContactsError.walletUnavailable)

        do {
            try await manager.deleteAllContacts()
            XCTFail("The wallet is not open")
        } catch PaykitContactsError.walletUnavailable {}
        XCTAssertEqual(manager.contacts.map(\.publicKey), [aliceKey])

        await manager.deleteAllContactsBestEffort()
        XCTAssertTrue(manager.contacts.isEmpty)
        XCTAssertNil(savedEdits)
        XCTAssertEqual(DeletedContacts().all, [ownerKey: [aliceKey, bobKey].sorted()], "No import brings them back to a new profile")
    }

    /// As after a start with an account the server lost: nothing is listed, and only the names seen before are there.
    func testBestEffortDeleteNotesTheContactsLastSeenWhenNoneCouldBeListedSinceTheStart() async throws {
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        let before = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await before.loadContacts(for: ownerKey)
        await before.waitForProfileRefreshForTesting()
        await host.failReads(with: PaykitContactsError.walletUnavailable)
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))

        await manager.deleteAllContactsBestEffort()

        XCTAssertEqual(DeletedContacts().all, [ownerKey: [aliceKey, bobKey].sorted()])
    }

    func testBestEffortDeleteNotesTheContactsItCouldNotRemoveAsDeleted() async throws {
        storeEdits([carolKey: PubkyProfileData(name: "Mine", bio: "", image: nil, links: [], tags: [])])
        let host = FakeContactsHost(saved: [aliceKey, bobKey])
        await host.failRemovals(of: [bobKey])
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: ownerKey)

        await manager.deleteAllContactsBestEffort()

        XCTAssertTrue(manager.contacts.isEmpty)
        XCTAssertEqual(DeletedContacts().all, [ownerKey: [aliceKey, bobKey, carolKey].sorted()])
    }

    func testBestEffortDeleteEndsAlsoWhileARemovalIsNeverAnswered() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let ended = OSAllocatedUnfairLock(initialState: [String]())
        let manager = makeManager(host: host, fetch: { _ in nil }, contactLeaving: { key, isLeaving in
            if !isLeaving {
                ended.withLock { $0.append(key) }
            }
        })
        try await manager.loadContacts(for: ownerKey)
        // The wallet has him, the screen doesn't list him yet.
        try await host.saveContact(publicKey: bobKey, isStillCurrent: { true })
        await host.holdRemovals()
        await host.failRemovals(of: [aliceKey])

        let deletion = Task { await manager.deleteAllContactsBestEffort(limit: .milliseconds(500)) }
        await eventually("a removal is held", timeout: .seconds(30)) { await host.heldRemovals >= 1 }
        // Only so late that the test fails rather than hangs.
        let lateAnswer = Task {
            try await Task.sleep(for: .seconds(30))
            await host.releaseRemovals()
        }
        await deletion.value
        lateAnswer.cancel()
        let held = await host.heldRemovals
        XCTAssertEqual(held, 1, "It ended without an answer")

        XCTAssertTrue(manager.contacts.isEmpty)
        XCTAssertEqual(DeletedContacts().all, [ownerKey: [aliceKey, bobKey].sorted()], "Also the one whose removal never began")

        await host.releaseRemovals()
        await eventually("the removal ended", timeout: .seconds(30)) { ended.withLock { !$0.isEmpty } }
        XCTAssertEqual(DeletedContacts().all, [ownerKey: [aliceKey, bobKey].sorted()], "A late failure takes no note back")
        let saved = await host.savedKeys
        XCTAssertEqual(saved.sorted(), [aliceKey, bobKey].sorted(), "Nothing is removed once it was given up")
    }

    func testBestEffortDeleteGoesOnWhileContactsAreRemovedAndEndsOnceOneStalls() async throws {
        // Three full calls and one more contact. The manager tells of its progress after each call for several.
        let letters = "ybndrfg8ejkmcpqxot1uwisza"
        let keys = letters.map { "pubky" + String(repeating: $0, count: 52) }
        let host = FakeContactsHost(saved: keys)
        let manager = makeManager(host: host, lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: ownerKey)
        await host.holdRemovals()

        // Ends three calls after 2.5 s each and answers the last one's removal not at all, or only so late that the test
        // fails rather than hangs.
        let answers = Task {
            for _ in 1 ... 3 {
                for removal in 1 ... 8 {
                    while await host.heldRemovals < 1 {
                        try Task.checkCancellation()
                        await Task.yield()
                    }
                    if removal == 8 {
                        try await Task.sleep(for: .seconds(2.5))
                    }
                    await host.releaseNextRemoval()
                }
            }
            try await Task.sleep(for: .seconds(30))
            await host.releaseRemovals()
        }
        await manager.deleteAllContactsBestEffort(limit: .seconds(4.5))
        answers.cancel()

        let held = await host.heldRemovals
        XCTAssertEqual(held, 1, "The last removal is not answered")
        let saved = await host.savedKeys
        // The third answer is after the end of the limit that the first one renewed.
        XCTAssertEqual(saved, Array(keys.suffix(1)), "Each call renews the limit")
        XCTAssertEqual(DeletedContacts().all, [ownerKey: keys.sorted()])
        await host.releaseRemovals()
    }

    // MARK: - Edit and tags

    func testContactEditIsSavedInTheAppAndAReloadKeepsIt() async throws {
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, fetch: { _ in publishedContactProfile })
        try await manager.loadContacts(for: ownerKey)
        await manager.waitForProfileRefreshForTesting()

        let saved = try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
            ContactEdit(name: "Ally", bio: "Met at a meetup", imageUrl: nil, links: [], tags: ["friend"])
        }

        XCTAssertEqual(saved?.name, "Ally")
        XCTAssertEqual(manager.contacts.first?.profile.bio, "Met at a meetup")
        XCTAssertEqual(savedEdits?[aliceKey]?.tags, ["friend"])
        let hostSaves = await host.saveAttempts
        XCTAssertTrue(hostSaves.isEmpty, "An edit stays in the app")

        try await manager.loadContacts(for: ownerKey)
        XCTAssertEqual(manager.contacts.first?.displayName, "Ally", "The edit wins over the remote profile")
    }

    func testAnIdentitysEditsOutlastItsSignOutAndNeverShowForAnotherOne() async throws {
        snapshotAppDefaults("pubky_profile_identity", "pubky_profile_name", "pubky_profile_image_uri", "pubky_profile_owner")
        let host = FakeContactsHost(saved: [aliceKey])
        let manager = makeManager(host: host, fetch: { _ in publishedContactProfile })
        try await manager.loadContacts(for: ownerKey)
        _ = try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
            ContactEdit(name: "Ally", bio: "", imageUrl: nil, links: [], tags: [])
        }

        PubkyProfileManager.clearCachedIdentityMetadata()

        for (identity, name) in [(bobKey, "Alice"), (ownerKey, "Ally")] {
            let next = makeManager(host: host, fetch: { _ in publishedContactProfile }, identity: identity)
            try await next.loadContacts(for: identity)
            await next.waitForProfileRefreshForTesting()
            XCTAssertEqual(next.contacts.map(\.displayName), [name])
        }
    }

    func testAnEditOfNoKnownIdentityBecomesTheFirstOnesThatHasTheContact() async throws {
        let edit = PubkyContactEdit(profile: PubkyProfileData(name: "Ally", bio: "", image: nil, links: [], tags: []))
        ContactEdits().merge([ContactEdits.unknownIdentity: [aliceKey: edit]])

        for (identity, saved, names) in [(bobKey, [carolKey], [placeholderName(carolKey)]), (ownerKey, [aliceKey], ["Ally"])] {
            let manager = makeManager(host: FakeContactsHost(saved: saved), fetch: { _ in nil }, identity: identity)
            try await manager.loadContacts(for: identity)
            await manager.waitForProfileRefreshForTesting()
            XCTAssertEqual(manager.contacts.map(\.displayName), names)
        }

        XCTAssertEqual(ContactEdits().all, [ownerKey: [aliceKey: edit]])
    }

    func testContactEditWaitsForTheContactsLookupAndSavesOverTheProfileItFinds() async throws {
        let lookups = HeldProfileLookups(publishedProfiles: [publishedContactProfile])
        await lookups.hold()
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: lookups)
        try await manager.loadContacts(for: "owner")
        while await lookups.heldCount < 1 {
            await Task.yield()
        }

        let edit = Task {
            try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
                let row = try XCTUnwrap(manager.contacts.first?.profile)
                return ContactEdit(name: row.name, bio: row.bio, imageUrl: row.imageUrl, links: row.links, tags: ["friend"])
            }
        }
        while await lookups.heldCount < 2 {
            await Task.yield()
        }
        await lookups.release()
        let saved = try await edit.value

        XCTAssertEqual(saved?.name, "Alice")
        XCTAssertEqual(saved?.bio, "Hello")
        XCTAssertEqual(saved?.imageUrl, "pubky://alice/avatar")
        XCTAssertEqual(saved?.tags, ["friend"])
        await manager.waitForProfileRefreshForTesting()
    }

    func testContactEditForAnIdentityNoLongerSignedInIsDroppedQuietly() async throws {
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), fetch: { _ in publishedContactProfile }, identity: bobKey)
        try await manager.loadContacts(for: "owner")
        await manager.waitForProfileRefreshForTesting()

        let saved = try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
            ContactEdit(name: "Ally", bio: "", imageUrl: nil, links: [], tags: [])
        }

        XCTAssertNil(saved)
        XCTAssertNil(savedEdits)
        XCTAssertEqual(manager.contacts.first?.displayName, "Alice")
    }

    func testContactEditStopsOnceItsSessionEndsOrContactsReset() async throws {
        for resets in [false, true] {
            UserDefaults.standard.removeObject(forKey: ContactEdits.key)
            let session = TestPubkySession()
            let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), fetch: { _ in publishedContactProfile })
            try await manager.loadContacts(for: "owner")
            await manager.waitForProfileRefreshForTesting()

            var makeEditRan = false
            let saved = try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: session.check()) {
                makeEditRan = true
                if resets {
                    manager.reset()
                } else {
                    session.change()
                }
                throw PubkyServiceError.sessionNotActive
            }

            XCTAssertTrue(makeEditRan)
            XCTAssertNil(saved, "An edit whose session ended reports no error")
            XCTAssertNil(savedEdits)
        }
    }

    func testAPhotoPickedForAContactIsKeptHereAndAnEarlierPublicOneStaysUntilThen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = PhotoServer().photos(directory: directory, defaults: .standard)
        let uploaded = "pubky://owner/pub/pubky.app/files/1"
        storeEdits([aliceKey: PubkyProfileData(name: "Alice", bio: "", image: uploaded, links: [], tags: [])])
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: HeldProfileLookups(profiles: [:]), contactPhotos: photos)
        try await manager.loadContacts(for: ownerKey)
        var form = ContactEditForm()
        try form.fill(from: XCTUnwrap(manager.contacts.first?.profile))
        form.name = "Al"

        for (photo, image) in [(nil, uploaded), (Data("photo".utf8), ContactPhotos.reference(to: Data("photo".utf8)))] as [(Data?, String)] {
            let saved = try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
                form.edit(photo: photo)
            }

            XCTAssertEqual(saved?.imageUrl, image)
            XCTAssertEqual(manager.contacts.first?.profile.imageUrl, image)
            XCTAssertEqual(savedEdits?[aliceKey], PubkyProfileData(name: "Al", bio: "", image: image, links: [], tags: []))
        }
        let kept = try await photos.photo(ContactPhotos.reference(to: Data("photo".utf8)))
        XCTAssertEqual(kept, Data("photo".utf8))
    }

    func testTagChangesQueuedDuringTheContactsLookupKeepTheProfileItFindsAndEachOther() async throws {
        let lookups = HeldProfileLookups(publishedProfiles: [publishedContactProfile])
        await lookups.hold()
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: lookups)
        try await manager.loadContacts(for: "owner")
        while await lookups.heldCount < 1 {
            await Task.yield()
        }

        let screenLookup = Task { await manager.resolvePendingContactProfile(publicKey: aliceKey) }
        while await lookups.heldCount < 2 {
            await Task.yield()
        }
        let shown = try XCTUnwrap(manager.contacts.first?.profile)
        let first = manager.updateContactTags(
            publicKey: aliceKey, shownProfile: shown, expectedIdentity: ownerKey, isSessionCurrent: { true }
        ) { $0 + ["friend"] }
        let second = manager.updateContactTags(
            publicKey: aliceKey, shownProfile: shown.withTags(["friend"]), expectedIdentity: ownerKey, isSessionCurrent: { true }
        ) { $0 + ["work"] }
        await lookups.release()
        await screenLookup.value
        try await first.value
        try await second.value

        let saved = try XCTUnwrap(savedEdits?[aliceKey])
        XCTAssertEqual(saved.tags, ["friend", "work"], "The second change saves over the first, so neither tag is lost")
        XCTAssertEqual(saved.name, "Alice", "The changes wait for the lookup, so they save over the profile it finds")
        XCTAssertEqual(saved.bio, "Hello")
        XCTAssertEqual(saved.image, "pubky://alice/avatar")
        XCTAssertEqual(saved.links.map(\.url), ["https://alice.example"])
        XCTAssertEqual(manager.contacts.first.map { PubkyProfileData.from(profile: $0.profile) }, saved, "The row shows what was saved")
        await manager.waitForProfileRefreshForTesting()
    }

    func testATagChangeQueuedWhileAnEditSavesAppliesOverTheEdit() async throws {
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), fetch: { _ in publishedContactProfile })
        try await manager.loadContacts(for: "owner")
        await manager.waitForProfileRefreshForTesting()

        let (upload, finishUpload) = AsyncStream<Void>.makeStream()
        let (uploading, markUploading) = AsyncStream<Void>.makeStream()
        let edit = Task {
            try await manager.saveContactEdit(publicKey: aliceKey, expectedIdentity: ownerKey, isSessionCurrent: { true }) {
                markUploading.yield()
                for await _ in upload {}
                return ContactEdit(name: "Ally", bio: "Met at a meetup", imageUrl: nil, links: [], tags: ["friend"])
            }
        }
        var uploadStarted = uploading.makeAsyncIterator()
        _ = await uploadStarted.next()
        let shown = try XCTUnwrap(manager.contacts.first?.profile)
        let change = manager.updateContactTags(
            publicKey: aliceKey, shownProfile: shown, expectedIdentity: ownerKey, isSessionCurrent: { true }
        ) { $0 + ["work"] }
        finishUpload.finish()
        _ = try await edit.value
        try await change.value

        let saved = try XCTUnwrap(savedEdits?[aliceKey])
        XCTAssertEqual(saved.name, "Ally", "The tag change saves over the edit")
        XCTAssertEqual(saved.tags, ["friend", "work"])
    }

    func testQueuedTagChangeStopsOnceContactsReset() async throws {
        let lookups = HeldProfileLookups(publishedProfiles: [publishedContactProfile])
        await lookups.hold()
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: lookups)
        try await manager.loadContacts(for: "owner")
        while await lookups.heldCount < 1 {
            await Task.yield()
        }
        let screenLookup = Task { await manager.resolvePendingContactProfile(publicKey: aliceKey) }
        while await lookups.heldCount < 2 {
            await Task.yield()
        }

        let shown = try XCTUnwrap(manager.contacts.first?.profile)
        let change = manager.updateContactTags(
            publicKey: aliceKey, shownProfile: shown, expectedIdentity: ownerKey, isSessionCurrent: { true }
        ) { $0 + ["friend"] }
        manager.reset()
        await lookups.release()
        await screenLookup.value
        try await change.value

        XCTAssertNil(savedEdits, "A change from before the reset writes nothing")
    }

    // MARK: - Profile lookup

    func testContactProfileLookupDoesNotRetryMissingProfile() async throws {
        for outcome: Result<Bitkit.PubkyProfile?, Error> in [.success(nil), .failure(PubkyServiceError.profileNotFound)] {
            let stub = ContactProfileFetchStub([outcome, .success(makeProfile(publicKey: aliceKey))])

            do {
                _ = try await ContactsManager.resolveContactProfile(
                    publicKey: aliceKey,
                    retryTransient: true,
                    fetchRemoteProfile: { try await stub.fetch($0) }
                )
                XCTFail("Expected a missing profile to throw")
            } catch PubkyServiceError.profileNotFound {}

            let attempts = await stub.attempts
            XCTAssertEqual(attempts, 1)
        }
    }

    func testBackgroundContactProfileLookupDoesNotRetryTransportError() async throws {
        let stub = ContactProfileFetchStub([.failure(TransportError()), .success(makeProfile(publicKey: aliceKey))])

        let profile = try await ContactsManager.resolveContactProfile(
            publicKey: aliceKey,
            includePlaceholder: true,
            fetchRemoteProfile: { try await stub.fetch($0) }
        )

        XCTAssertTrue(profile.isPlaceholder)
        let attempts = await stub.attempts
        XCTAssertEqual(attempts, 1)
    }

    func testUserInitiatedContactProfileLookupRetriesATransportErrorOnlyOnce() async {
        let placeholderName = Bitkit.PubkyProfile.placeholder(publicKey: aliceKey).name
        let found: Result<Bitkit.PubkyProfile?, Error> = .success(makeProfile(publicKey: aliceKey))
        let cases: [(name: String, outcomes: [Result<Bitkit.PubkyProfile?, Error>], expectedName: String)] = [
            ("user-initiated lookup retries once", [.failure(TransportError()), found], "Alice"),
            ("user-initiated lookup falls back to the placeholder after one retry", [.failure(TransportError())], placeholderName),
        ]
        for testCase in cases {
            let stub = ContactProfileFetchStub(testCase.outcomes)
            let manager = makeManager(host: FakeContactsHost(saved: []), fetch: { try await stub.fetch($0) })

            let profile = await manager.fetchContactProfile(publicKey: aliceKey, includePlaceholder: true, retryTransient: true)

            XCTAssertEqual(profile?.name, testCase.expectedName, testCase.name)
            let attempts = await stub.attempts
            XCTAssertEqual(attempts, 2, testCase.name)
        }
    }

    func testContactProfileRetryStopsWhenCancelledDuringBackoff() async {
        let stub = ContactProfileFetchStub([.failure(TransportError()), .success(makeProfile(publicKey: aliceKey))])

        let lookup = Task {
            try await ContactsManager.resolveContactProfile(
                publicKey: aliceKey,
                includePlaceholder: true,
                retryTransient: true,
                fetchRemoteProfile: { publicKey in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try await stub.fetch(publicKey)
                }
            )
        }

        let result = await lookup.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "Expected cancellation, got \($0)") }
        let attempts = await stub.attempts
        XCTAssertEqual(attempts, 1)
    }

    func testFetchContactProfileRejectsAnInvalidKey() async {
        let stub = ContactProfileFetchStub([.success(makeProfile(publicKey: aliceKey))])
        let manager = makeManager(host: FakeContactsHost(saved: []), fetch: { try await stub.fetch($0) })

        let profile = await manager.fetchContactProfile(publicKey: "pubkyinvalid", includePlaceholder: true)

        XCTAssertNil(profile)
        let attempts = await stub.attempts
        XCTAssertEqual(attempts, 0)
    }

    // MARK: - Reset and pending import

    func testResetClearsListAndPendingImport() async throws {
        let manager = makeManager(host: FakeContactsHost(saved: [aliceKey]), lookups: HeldProfileLookups(profiles: [:]))
        try await manager.loadContacts(for: "owner")
        manager.shouldOpenAddContactSheet = true
        manager.pendingImportProfile = makeProfile(publicKey: ownerKey)
        manager.pendingImportContacts = [makeContact(publicKey: bobKey)]

        manager.reset()

        XCTAssertTrue(manager.contacts.isEmpty)
        XCTAssertFalse(manager.hasLoaded)
        XCTAssertFalse(manager.isLoading)
        XCTAssertFalse(manager.shouldOpenAddContactSheet)
        XCTAssertFalse(manager.hasPendingImport)
    }

    func testClearPendingImportOnlyClearsTemporaryImportState() {
        let manager = makeManager(host: FakeContactsHost(saved: []), lookups: HeldProfileLookups(profiles: [:]))
        let contact = makeContact(publicKey: aliceKey)

        manager.contacts = [contact]
        manager.hasLoaded = true
        manager.loadErrorMessage = "still here"
        manager.shouldOpenAddContactSheet = true
        manager.pendingImportProfile = makeProfile(publicKey: ownerKey)
        manager.pendingImportContacts = [contact]

        manager.clearPendingImport()

        XCTAssertEqual(manager.contacts, [contact])
        XCTAssertTrue(manager.hasLoaded)
        XCTAssertEqual(manager.loadErrorMessage, "still here")
        XCTAssertTrue(manager.shouldOpenAddContactSheet)
        XCTAssertNil(manager.pendingImportProfile)
        XCTAssertTrue(manager.pendingImportContacts.isEmpty)
    }

    func testHasPendingImportRequiresProfileAndContacts() {
        let manager = makeManager(host: FakeContactsHost(saved: []), lookups: HeldProfileLookups(profiles: [:]))

        manager.pendingImportProfile = makeProfile(publicKey: ownerKey)
        XCTAssertFalse(manager.hasPendingImport)

        manager.pendingImportContacts = [makeContact(publicKey: aliceKey)]
        XCTAssertTrue(manager.hasPendingImport)
    }

    func testFinishedImportOpensPayContactsOnlyWhileItsImportIsStillPending() {
        let manager = makeManager(host: FakeContactsHost(saved: []), lookups: HeldProfileLookups(profiles: [:]))
        manager.pendingImportProfile = makeProfile(publicKey: ownerKey)
        manager.pendingImportContacts = [makeContact(publicKey: aliceKey)]
        let token = manager.importGeneration
        XCTAssertTrue(manager.completePendingImport(token: token))
        XCTAssertFalse(manager.hasPendingImport)
        XCTAssertFalse(manager.completePendingImport(token: token), "An import that finishes after the user left must not pull them away")

        manager.pendingImportProfile = makeProfile(publicKey: ownerKey)
        manager.pendingImportContacts = [makeContact(publicKey: aliceKey)]
        XCTAssertFalse(manager.completePendingImport(token: token), "An earlier import must not complete the one that replaced it")
        XCTAssertTrue(manager.hasPendingImport)
    }

    // MARK: - Validation

    func testResolveAddContactValidation() {
        let rawKey = String(aliceKey.dropFirst(5))
        XCTAssertEqual(resolveAddContactValidation(input: "   ", ownPublicKey: nil), .empty)
        XCTAssertEqual(resolveAddContactValidation(input: "pubkyinvalid", ownPublicKey: nil), .invalidKey)
        XCTAssertEqual(resolveAddContactValidation(input: rawKey, ownPublicKey: aliceKey), .ownKey)
        XCTAssertEqual(
            resolveAddContactValidation(input: rawKey, ownPublicKey: nil, existingContacts: [makeContact(publicKey: aliceKey)]),
            .existingContact
        )
        XCTAssertEqual(resolveAddContactValidation(input: " \(rawKey) ", ownPublicKey: nil), .valid(normalizedKey: aliceKey))
    }

    func testIsMissingContactsDataError() {
        let missing: [Error] = [
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileNoSuchFile.rawValue),
            NSError(domain: "BitkitTests", code: 99, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileReadNoSuchFile.rawValue),
            ]),
            AppError(message: "App Error", debugMessage: "Fetch failed: 404 Not Found"),
            AppError(message: "App Error", debugMessage: "BitkitCore.PubkyError.ProfileNotFound"),
            PubkyServiceError.profileNotFound,
        ]
        for error in missing {
            XCTAssertTrue(ContactsManager.isMissingContactsDataError(error), "\(error)")
        }
        let present: [Error] = [
            AppError(message: "App Error", debugMessage: "Resolution failed: relay host not found"),
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileReadCorruptFile.rawValue),
        ]
        for error in present {
            XCTAssertFalse(ContactsManager.isMissingContactsDataError(error), "\(error)")
        }
    }

    // MARK: - Helpers

    /// Waits for `host`'s paused read, failing after a deadline rather than hanging the run.
    private func waitUntilReadPaused(_ host: FakeContactsHost, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while await !host.isReadPaused {
            guard ContinuousClock.now < deadline else {
                return XCTFail("The read never paused", file: file, line: line)
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makeManager(
        host: FakeContactsHost,
        lookups: HeldProfileLookups,
        clock: TestClock = TestClock(),
        contactPhotos: ContactPhotos = .shared
    ) -> ContactsManager {
        makeManager(host: host, fetch: { try await lookups.fetch($0) }, clock: clock, contactPhotos: contactPhotos)
    }

    private func makeManager(
        host: FakeContactsHost,
        apps: HeldAppLookups,
        identity: String = ownerKey,
        signIn: TestSignIn? = nil
    ) -> ContactsManager {
        makeManager(
            host: host, fetch: { _ in nil }, hasDispatchApp: { try await apps.hasApp($0) }, identity: identity, signIn: signIn,
            isPaykitUIEnabled: { true }
        )
    }

    private func makeManager(
        host: FakeContactsHost,
        fetch: @escaping @Sendable (String) async throws -> Bitkit.PubkyProfile?,
        hasDispatchApp: @escaping @Sendable (String) async throws -> Bool = { _ in true },
        clock: TestClock = TestClock(),
        identity: String? = ownerKey,
        walletStarts: PaykitWalletStarts? = nil,
        openWalletIdentity: @escaping () -> String? = { nil },
        signIn: TestSignIn? = nil,
        isPaykitUIEnabled: @escaping () -> Bool = { false },
        contactPhotos: ContactPhotos = .shared,
        deletedContacts: DeletedContacts = DeletedContacts(),
        contactLeaving: @escaping (String, Bool) -> Void = { _, _ in }
    ) -> ContactsManager {
        let signIn = signIn ?? TestSignIn()
        return ContactsManager(
            contactsHost: host,
            contactPhotos: contactPhotos,
            deletedContacts: deletedContacts,
            contactLeaving: contactLeaving,
            fetchFollows: { _ in [] },
            fetchRemoteProfile: fetch,
            hasDispatchApp: hasDispatchApp,
            currentIdentity: { identity },
            currentDate: { clock.now() },
            shopContactImporter: ShopContactImporter(listPage: { _, _, _ in [] }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false }),
            legacyPaykitImport: LegacyPaykitImport(saved: PaykitWalletBackupStore(load: { nil }, save: { _ in })),
            walletStarts: walletStarts ?? PaykitWalletStarts(),
            openWalletIdentity: openWalletIdentity,
            currentSignIn: { signIn.current },
            isPaykitUIEnabled: isPaykitUIEnabled
        )
    }

    private func assertAddFails(
        _ manager: ContactsManager,
        _ publicKey: String,
        own: String?,
        with expected: ContactsManagerError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await manager.addContact(publicKey: publicKey, ownPublicKey: own)
            XCTFail("Adding \(publicKey) should fail", file: file, line: line)
        } catch let error as ContactsManagerError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected \(error)", file: file, line: line)
        }
    }

    private func assertCancelled(_ task: Task<Void, Error>, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await task.value
            XCTFail("It should stop with CancellationError", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected \(error)", file: file, line: line)
        }
    }

    /// The owner's stored edits, or nil when there is none of any identity.
    private var savedEdits: [String: PubkyProfileData]? {
        let edits = ContactEdits().all
        return edits.isEmpty ? nil : (edits[ownerKey] ?? [:]).mapValues(\.profile)
    }

    private func storeEdits(_ profiles: [String: PubkyProfileData]) {
        ContactEdits().merge([ownerKey: profiles.mapValues { PubkyContactEdit(profile: $0) }])
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the condition")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makeProfile(publicKey: String) -> Bitkit.PubkyProfile {
        Bitkit.PubkyProfile(publicKey: publicKey, name: "Alice", bio: "bio", imageUrl: nil, links: [], tags: [], status: nil)
    }

    private func makeContact(publicKey: String) -> Bitkit.PubkyContact {
        Bitkit.PubkyContact(publicKey: publicKey, profile: makeProfile(publicKey: publicKey))
    }
}

private func key(_ character: String) -> String {
    "pubky" + String(repeating: character, count: 52)
}

private func placeholderName(_ publicKey: String) -> String {
    Bitkit.PubkyProfile.placeholder(publicKey: publicKey).name
}

private let aliceKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
private let bobKey = key("y")
private let carolKey = key("b")
private let dianaKey = key("n")
private let ownerKey = key("o")

private struct TransportError: Error {}

private let publishedContactProfile = Bitkit.PubkyProfile(
    publicKey: aliceKey,
    name: "Alice",
    bio: "Hello",
    imageUrl: "pubky://alice/avatar",
    links: [PubkyProfileLink(label: "Site", url: "https://alice.example")],
    tags: [],
    status: nil
)

/// The wallet's contact calls: saved keys in allow-list order and the deny list, as `PaykitWalletContacts` keeps them.
/// It can pause the next contacts read, fail reads, saves or removals, and hold saves or removals until released.
private actor FakeContactsHost: PaykitContactsHost {
    private(set) var savedKeys: [String]
    private(set) var blockedKeys: [String]
    private(set) var reads = 0
    private(set) var saveAttempts: [String] = []
    /// Each call of `savingMany`, with the saves tried before it.
    private(set) var savingManyCalls: [String] = []
    private var readError: Error?
    private var failingSaves: Set<String> = []
    private var saveError: Error = TransportError()
    private var failingRemovals: Set<String> = []
    private var removalError: Error = TransportError()
    private var failsBeforeRemoval = false
    private var pausesNextRead = false
    private var pausedRead: CheckedContinuation<Void, Never>?
    private var staleRead: [String]?
    private var isHoldingSaves = false
    private var heldSaveContinuations: [CheckedContinuation<Void, Never>] = []
    private var isHoldingRemovals = false
    private var heldRemovalContinuations: [CheckedContinuation<Void, Never>] = []

    var isReadPaused: Bool {
        pausedRead != nil
    }

    var heldSaves: Int {
        heldSaveContinuations.count
    }

    var heldRemovals: Int {
        heldRemovalContinuations.count
    }

    init(saved: [String], blocked: [String] = []) {
        savedKeys = saved
        blockedKeys = blocked
    }

    func pauseNextRead() {
        pausesNextRead = true
    }

    /// Saves `keys`, which the paused read and every later one return.
    func resumeRead(with keys: [String]) {
        savedKeys = keys
        pausedRead?.resume()
        pausedRead = nil
    }

    /// Saves `keys`, which every later read returns; the paused one returns the list it began with.
    func resumeStaleRead(saving keys: [String]) {
        staleRead = savedKeys
        resumeRead(with: keys)
    }

    func failReads(with error: Error?) {
        readError = error
    }

    func failSaves(of keys: Set<String>, with error: Error = TransportError()) {
        failingSaves = keys
        saveError = error
    }

    /// `beforeRemoval` is before the wallet would be asked to remove them.
    func failRemovals(of keys: Set<String>, with error: Error = TransportError(), beforeRemoval: Bool = false) {
        failingRemovals = keys
        removalError = error
        failsBeforeRemoval = beforeRemoval
    }

    func holdSaves() {
        isHoldingSaves = true
    }

    func releaseSaves() {
        isHoldingSaves = false
        heldSaveContinuations.forEach { $0.resume() }
        heldSaveContinuations.removeAll()
    }

    func holdRemovals() {
        isHoldingRemovals = true
    }

    /// Lets new removals through while the held ones stay held.
    func stopHoldingNewRemovals() {
        isHoldingRemovals = false
    }

    /// Lets the one held longest go on.
    func releaseNextRemoval() {
        heldRemovalContinuations.removeFirst().resume()
    }

    func releaseRemovals() {
        isHoldingRemovals = false
        heldRemovalContinuations.forEach { $0.resume() }
        heldRemovalContinuations.removeAll()
    }

    func contacts() async throws -> [PaykitContactEntry] {
        reads += 1
        if pausesNextRead {
            pausesNextRead = false
            await withCheckedContinuation { pausedRead = $0 }
        }
        if let readError {
            throw readError
        }
        defer { staleRead = nil }
        return (staleRead ?? savedKeys).filter { !unlisted.contains($0) }.map { PaykitContactEntry(publicKey: $0, hasReplyGrant: false) }
    }

    /// Those of each call that saves many.
    private(set) var savedAtOnce: [[String]] = []

    func saveContacts(publicKeys: [String], new: Set<String>, isStillCurrent: @escaping @Sendable () async -> Bool) async -> [String: Error] {
        savedAtOnce.append(publicKeys)
        return await saveEach(publicKeys, new: new, isStillCurrent: isStillCurrent)
    }

    /// What a run that saves many reads as listed; nil until set, as for a host without that read.
    private var listedForRuns: Set<String>?
    private(set) var newSaves: [String] = []

    func listForRuns(_ keys: Set<String>) {
        listedForRuns = keys
    }

    func keptOrBlocked() throws -> Set<String>? {
        if let runReadError {
            throw runReadError
        }
        return listedForRuns
    }

    func saveNewContact(publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool) async throws {
        newSaves.append(publicKey)
        try await saveContact(publicKey: publicKey, isStillCurrent: isStillCurrent)
    }

    /// Whom the last run was told to give no payment list.
    private(set) var leftOut: [String] = []
    /// Saved, and then not listed, as when they were blocked or deleted elsewhere meanwhile.
    private var unlisted: Set<String> = []
    private var runReadError: Error?

    func unlist(_ keys: Set<String>) {
        unlisted = keys
    }

    func failRunReads(with error: Error) {
        runReadError = error
    }

    func beginSavingMany() -> UUID {
        savingManyCalls.append("true after \(saveAttempts.count)")
        return UUID()
    }

    func endSavingMany(_: UUID, leaving notContacts: [String]) {
        savingManyCalls.append("false after \(saveAttempts.count)")
        leftOut = notContacts
    }

    func saveContact(publicKey: String, isStillCurrent _: @escaping @Sendable () async -> Bool) async throws {
        saveAttempts.append(publicKey)
        if isHoldingSaves {
            await withCheckedContinuation { heldSaveContinuations.append($0) }
        }
        if failingSaves.contains(publicKey) {
            throw saveError
        }
        blockedKeys.removeAll { $0 == publicKey }
        if !savedKeys.contains(publicKey) {
            savedKeys.append(publicKey)
        }
    }

    func saveContactUnlessBlocked(
        publicKey: String, isDeleted: @escaping @Sendable () -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> Bool {
        guard await isStillCurrent() else { throw PubkyServiceError.identityChanged }
        guard !isDeleted(), !blockedKeys.contains(publicKey) else { return false }
        try await saveContact(publicKey: publicKey, isStillCurrent: isStillCurrent)
        return true
    }

    func removeContact(
        publicKey: String, isStillCurrent _: @escaping @Sendable () async -> Bool, willRemove: @escaping @Sendable () async throws -> Void
    ) async throws {
        if failsBeforeRemoval, failingRemovals.contains(publicKey) {
            throw removalError
        }
        try await willRemove()
        if isHoldingRemovals {
            await withCheckedContinuation { heldRemovalContinuations.append($0) }
        }
        if failingRemovals.contains(publicKey) {
            throw removalError
        }
        savedKeys.removeAll { $0 == publicKey }
    }
}

/// Tells which contacts have an app, each look-up once it isn't held; none can be read without an answer.
private actor HeldAppLookups {
    private let withApp: Set<String>?
    private(set) var calls: [String] = []
    private var isHolding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init(with withApp: Set<String>?) {
        self.withApp = withApp
    }

    func hold() {
        isHolding = true
    }

    func release() {
        isHolding = false
        held.forEach { $0.resume() }
        held = []
    }

    func hasApp(_ publicKey: String) async throws -> Bool {
        calls.append(publicKey)
        if isHolding {
            await withCheckedContinuation { held.append($0) }
        }
        guard let withApp else { throw TransportError() }
        return withApp.contains(publicKey)
    }
}

/// Answers profile lookups with the scripted profiles, failing for any other key like a key with no profile, and can hold
/// lookups until released.
private actor HeldProfileLookups {
    private let profiles: [String: Bitkit.PubkyProfile]
    private(set) var fetchedKeys: [String] = []
    private var isHolding = false
    private var isFailing = false
    private var held: [CheckedContinuation<Void, Never>] = []

    var heldCount: Int {
        held.count
    }

    init(profiles names: [String: String]) {
        profiles = Dictionary(uniqueKeysWithValues: names.map { publicKey, name in
            (publicKey, Bitkit.PubkyProfile(publicKey: publicKey, name: name, bio: "", imageUrl: nil, links: [], status: nil))
        })
    }

    init(publishedProfiles: [Bitkit.PubkyProfile]) {
        profiles = Dictionary(uniqueKeysWithValues: publishedProfiles.map { ($0.publicKey, $0) })
    }

    func hold() {
        isHolding = true
    }

    /// Lookups that start from now on fail; those already held still answer.
    func fail() {
        isFailing = true
    }

    func release() {
        isHolding = false
        held.forEach { $0.resume() }
        held.removeAll()
    }

    func fetch(_ publicKey: String) async throws -> Bitkit.PubkyProfile? {
        fetchedKeys.append(publicKey)
        guard !isFailing else { throw TransportError() }
        if isHolding {
            await withCheckedContinuation { held.append($0) }
        }
        guard let profile = profiles[publicKey] else { throw TransportError() }
        return profile
    }
}

/// Answers profile lookups at once, failing for any other key, except for the held keys, whose lookups wait until released.
private actor PartlyHeldProfileLookups {
    private let profiles: [String: Bitkit.PubkyProfile]
    private let heldKeys: Set<String>
    private(set) var fetchedKeys: [String] = []
    private var isFailing = false
    private var held: [CheckedContinuation<Void, Never>] = []

    init(profiles names: [String: String], holding heldKeys: Set<String>) {
        profiles = Dictionary(uniqueKeysWithValues: names.map { publicKey, name in
            (publicKey, Bitkit.PubkyProfile(publicKey: publicKey, name: name, bio: "", imageUrl: nil, links: [], status: nil))
        })
        self.heldKeys = heldKeys
    }

    init(publishedProfiles: [Bitkit.PubkyProfile], holding heldKeys: Set<String>) {
        profiles = Dictionary(uniqueKeysWithValues: publishedProfiles.map { ($0.publicKey, $0) })
        self.heldKeys = heldKeys
    }

    func failAll() {
        isFailing = true
    }

    func release() {
        held.forEach { $0.resume() }
        held.removeAll()
    }

    func fetch(_ publicKey: String) async throws -> Bitkit.PubkyProfile? {
        fetchedKeys.append(publicKey)
        if heldKeys.contains(publicKey) {
            await withCheckedContinuation { held.append($0) }
        }
        guard !isFailing, let profile = profiles[publicKey] else { throw TransportError() }
        return profile
    }
}

/// Answers lookups with the scripted profiles until told to fail, and again once told to succeed.
private actor SwitchableProfileLookups {
    private let profiles: [String: Bitkit.PubkyProfile]
    private var isFailing = false

    init(profiles names: [String: String]) {
        profiles = Dictionary(uniqueKeysWithValues: names.map { publicKey, name in
            (publicKey, Bitkit.PubkyProfile(publicKey: publicKey, name: name, bio: "", imageUrl: nil, links: [], status: nil))
        })
    }

    func fail() {
        isFailing = true
    }

    func succeed() {
        isFailing = false
    }

    func fetch(_ publicKey: String) throws -> Bitkit.PubkyProfile? {
        guard !isFailing, let profile = profiles[publicKey] else { throw TransportError() }
        return profile
    }
}

/// A clock the test moves by hand, for the time a contact profile was resolved.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_790_000_000)

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(by interval: TimeInterval) {
        lock.withLock { current += interval }
    }
}

/// Answers each fetch with the next scripted outcome, repeating the last one once the script runs out.
private actor ContactProfileFetchStub {
    private(set) var attempts = 0
    private var outcomes: [Result<Bitkit.PubkyProfile?, Error>]

    init(_ outcomes: [Result<Bitkit.PubkyProfile?, Error>]) {
        self.outcomes = outcomes
    }

    func fetch(_: String) throws -> Bitkit.PubkyProfile? {
        attempts += 1
        let outcome = outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
        return try outcome.get()
    }
}

/// The sign-in a test's manager loads for, until the test ends it.
@MainActor
private final class TestSignIn {
    private(set) var current: AnyHashable? = 0

    func end() {
        current = nil
    }
}

/// Stands in for `PubkyProfileManager.currentSession`: every sign-in and sign-out starts a new session.
@MainActor
private final class TestPubkySession {
    private var revision = 0

    func change() {
        revision += 1
    }

    func check() -> @MainActor () -> Bool {
        let started = revision
        return { self.revision == started }
    }
}

private extension ContactsManager.ImportPreparation {
    var isReady: Bool {
        if case .ready = self {
            return true
        }
        return false
    }
}
