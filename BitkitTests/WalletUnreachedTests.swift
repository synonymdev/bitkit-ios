@testable import Bitkit
import SwiftUI
import XCTest

/// What the lists of the Paykit wallet show while it is closed because something couldn't be reached.
@MainActor
final class WalletUnreachedTests: XCTestCase {
    private final class ProfileManager: PubkyProfileManager {
        private(set) var restorations = 0

        override func restoreSessionIfNeeded(
            hasStoredIdentity _: () throws -> Bool,
            initializeSession _: @escaping @Sendable () async throws -> SessionInitializationResult
        ) async {
            restorations += 1
        }

        override func loadProfile() async {}

        func signIn() {
            publicKey = "pubky_test_identity"
            authState = .authenticated
        }
    }

    private static let unreached = "check your connection and try again"
    private let starts = PaykitWalletStarts.shared
    private let profile = ProfileManager()

    override func setUp() async throws {
        snapshotAppDefaultsDomain()
    }

    override func tearDown() async throws {
        PaykitWalletStarts.setUnreached(false)
        try await waitUntil("The next test starts anew") { !starts.isUnreached && !starts.isOpening }
    }

    /// Each list, read while no wallet is open, with a part of what it says when it is empty.
    private func lists() async -> [(name: String, screen: AnyView, welcome: String)] {
        let (allowances, requests) = (PaykitAllowancesModel(), PaymentRequestsModel())
        await allowances.load()
        await requests.load()
        return [
            ("Overview", AnyView(SubscriptionsView().environment(PaymentRequestsModel())), "active subscriptions"),
            ("Allowances", AnyView(AllowancesTab(model: allowances) { _ in }.environment(requests)), "spending limits"),
            ("Payments", AnyView(PaymentRequestsScreen().environment(requests)), "payments to providers"),
        ]
    }

    func testTheListsSayThatTheWalletCouldntOpenOnlyOnceItCouldnt() async throws {
        await profile.initialize { .restored(publicKey: "pubky_test_identity") }
        for (name, screen, welcome) in await lists() {
            starts.begin()
            let window = show(screen)
            defer { close(window) }
            try await assertSpinner(window, "\(name) while it opens for the first time")
            let opening = try renderedText(window)
            XCTAssertFalse(opening.contains(Self.unreached) || opening.contains(welcome), "\(name) while it opens for the first time: \(opening)")

            PaykitWalletStarts.setUnreached(true)
            starts.end()
            try await assert(window, name, shows: Self.unreached, hides: welcome)
            XCTAssertEqual(try renderedText(window).components(separatedBy: "try again").count, 3, "\(name): the sentence and the button")

            starts.begin()
            try await waitUntil("It opens again") { starts.isOpening }
            try await assert(window, "\(name) while it tries again", shows: Self.unreached, hides: welcome)
            starts.end()

            PaykitWalletStarts.setUnreached(false)
            try await assert(window, "\(name) with nothing to open", shows: welcome, hides: Self.unreached)
        }
    }

    /// The wallet opens only after the sign-in then, so nothing tried to open it.
    func testTheListsSayThatTheWalletCouldntOpenWhileTheProfileCantBeSignedIn() async throws {
        await profile.initialize { .restorationDeferred }
        for (name, screen, welcome) in await lists() {
            starts.begin()
            let window = show(screen)
            defer { close(window) }
            try await assertSpinner(window, "\(name) while the phone's own wallet opens")
            let opening = try renderedText(window)
            XCTAssertFalse(opening.contains(Self.unreached) || opening.contains(welcome), "\(name) while the phone's own wallet opens: \(opening)")
            starts.end()
            try await assert(window, name, shows: Self.unreached, hides: welcome)
        }

        let (name, screen, welcome) = await lists()[0]
        let window = show(screen)
        defer { close(window) }
        profile.signIn()
        try await assert(window, "\(name) of a profile signed in", shows: welcome, hides: Self.unreached)
    }

    /// The first read of the new wallet can end before the old payments are in.
    func testPaymentsSayThereAreNoneOnlyOnceTheImportFrom32IsOver() async throws {
        let welcome = "payments to providers"
        func payments(_ progress: LegacyPaykitImport.Progress, profile: ProfileManager) async -> UIWindow {
            let model = PaymentRequestsModel(host: AnsweringHost(), legacyImport: { progress })
            await model.load()
            return show(PaymentRequestsScreen().environment(model), profile: profile)
        }
        await profile.initialize { .restored(publicKey: "pubky_test_identity") }
        let deferred = ProfileManager()
        await deferred.initialize { .restorationDeferred }
        let failed = ProfileManager()
        await failed.initialize { .restorationFailed }

        for (name, profile) in [("while it runs", profile), ("before it is known who is signed in", ProfileManager())] {
            let window = await payments(.due, profile: profile)
            defer { close(window) }
            try await assertSpinner(window, name)
            let text = try renderedText(window)
            XCTAssertFalse(text.contains(welcome) || text.contains(Self.unreached), "\(name): \(text)")
        }

        for (name, progress, profile, isUnreached) in [
            ("it couldn't reach something", .unreached, profile, true), ("it waits for the sign-in", .due, deferred, true),
            ("it is over", .over, profile, false), ("it was over before the sign-in", .over, ProfileManager(), false),
            ("no sign-in comes", .due, failed, false),
        ] as [(String, LegacyPaykitImport.Progress, ProfileManager, Bool)] {
            let window = await payments(progress, profile: profile)
            defer { close(window) }
            try await assert(
                window, name, shows: isUnreached ? Self.unreached : welcome, hides: isUnreached ? welcome : Self.unreached
            )
        }
    }

    /// The wallet of a new update opens only once the profile is signed in.
    func testPaymentsLoadWhileTheAppStillSignsIn() async throws {
        let model = PaymentRequestsModel()
        await model.load()
        let window = show(PaymentRequestsScreen().environment(model))
        defer { close(window) }
        try await assertSpinner(window, "before the sign-in ended")
        let welcome = "payments to providers"
        let text = try renderedText(window)
        XCTAssertFalse(text.contains(welcome) || text.contains(Self.unreached), "before the sign-in ended: \(text)")

        await profile.initialize { .noSession }
        try await assert(window, "without a profile", shows: welcome, hides: Self.unreached)
    }

    func testOnlyASignInThatCouldntReachSomethingIsDeferred() async {
        for (result, isDeferred) in [
            (PubkyProfileManager.SessionInitializationResult.restorationDeferred, true), (.restorationFailed, false),
            (.restorationNeedsUpdate, false), (.removedByRing(isNew: false), false), (.noSession, false),
        ] {
            let profile = ProfileManager()
            XCTAssertFalse(profile.isProfileSignInDeferred)
            await profile.initialize { result }
            XCTAssertEqual(profile.isProfileSignInDeferred, isDeferred, "\(result)")
        }
    }

    func testTryAgainOpensTheWalletNow() async throws {
        var opened = 0
        profile.signIn()
        await profile.openUnreachedWallet { opened += 1 }
        XCTAssertEqual([opened, profile.restorations], [1, 0])

        let deferred = ProfileManager()
        await deferred.initialize { .restorationDeferred }
        await deferred.openUnreachedWallet { opened += 1 }
        XCTAssertEqual([opened, deferred.restorations], [1, 1], "The sign-in opens the wallet")

        await deferred.openUnreachedWallet(isOpen: true) { opened += 1 }
        XCTAssertEqual(opened, 2, "One that opened before the sign-in reads again")
        try await waitUntil("And the sign-in is made too") { deferred.restorations == 2 }
    }

    func testTryAgainOfAnOpenWalletEndsWithItsReadWhileOneSignInGoesOn() async throws {
        final class SlowProfileManager: PubkyProfileManager {
            let (server, answer) = AsyncStream<Void>.makeStream()
            private(set) var (asks, signIns, answers) = (0, 0, 0)

            override func restoreSessionIfNeeded(
                hasStoredIdentity _: () throws -> Bool, initializeSession _: @escaping @Sendable () async throws -> SessionInitializationResult
            ) async {
                asks += 1
                await super.restoreSessionIfNeeded(hasStoredIdentity: { true }) { [self] in
                    await noteSignIn()
                    for await _ in server {}
                    return .restorationDeferred
                }
                answers += 1
            }

            private func noteSignIn() {
                signIns += 1
            }
        }
        let profile = SlowProfileManager()
        defer { profile.answer.finish() }
        await profile.initialize { .restorationDeferred }
        var (reads, taps) = (0, 0)
        for tap in 1 ... 2 {
            Task {
                await profile.openUnreachedWallet(isOpen: true) { reads += 1 }
                taps += 1
            }
            try await waitUntil("It ends with the read: \(tap)") { reads == tap && taps == tap }
            try await waitUntil("The sign-in goes on: \(tap)") { profile.asks == tap && profile.signIns == 1 }
        }

        profile.answer.finish()
        try await waitUntil("The sign-in under way is that of both") { profile.answers == 2 }
        XCTAssertEqual(profile.signIns, 1)
    }

    /// One that is set up on this phone opens without the sign-in.
    func testAListOfAnOpenWalletGoesByWhatThatOneReached() async throws {
        await profile.initialize { .restorationDeferred }
        func list(hasLoaded: Bool) -> some View {
            PaykitEmptyList(hasLoaded: hasLoaded, isIncomplete: true, lacksWallet: false) { Text("nothing here") }
        }
        let (reading, readInPart) = (show(list(hasLoaded: false)), show(list(hasLoaded: true)))
        defer { [reading, readInPart].forEach(close) }
        try await assertSpinner(reading, "while it is read")
        XCTAssertFalse(try renderedText(reading).contains(Self.unreached))
        try await assert(readInPart, "read in part", shows: "nothing here", hides: Self.unreached)

        PaykitWalletStarts.setUnreached(true)
        try await assert(reading, "nothing was reached", shows: Self.unreached, hides: "nothing here")
        try await assert(readInPart, "read in part, and nothing was reached", shows: Self.unreached, hides: "nothing here")
    }

    func testASecondTapWhileTheWalletOpensDoesNothing() async throws {
        let (starts, gate) = (PaykitWalletStarts(), AsyncStream<Void>.makeStream())
        var opened = 0
        func tryAgain() async {
            await starts.tryAgain {
                opened += 1
                for await _ in gate.stream {}
            }
        }
        let first = Task { await tryAgain() }
        try await waitUntil("It opens") { opened == 1 }
        XCTAssertTrue(starts.isAsked)
        await tryAgain()
        XCTAssertEqual(opened, 1)
        XCTAssertTrue(starts.isAsked, "The first one still opens it")

        gate.continuation.finish()
        await first.value
        XCTAssertFalse(starts.isAsked)
        await tryAgain()
        XCTAssertEqual(opened, 2)
    }

    // MARK: - Contacts to ask

    func testANewAllowanceAsksForAContactOnlyOnceTheContactsWereReadAndThereIsNone() async throws {
        let (failed, noContacts) = ("couldn't check which contacts", "add a contact first")
        let deferred = ProfileManager()
        await deferred.initialize { .restorationDeferred }
        profile.signIn()

        let (reading, unread, read, waiting) = (ContactsManager(), ContactsManager(), ContactsManager(), ContactsManager())
        unread.loadErrorMessage = "offline"
        read.hasLoaded = true
        let cases: [(name: String, profile: ProfileManager, contacts: ContactsManager, shown: String?)] = [
            ("not read yet", profile, reading, nil), ("couldn't be read", profile, unread, failed), ("none", profile, read, noContacts),
            ("waits for the sign-in", deferred, waiting, failed), ("no profile", ProfileManager(), waiting, noContacts),
        ]
        for (name, profile, contacts, shown) in cases {
            let window = show(AllowanceContactView { _ in }, profile: profile, contacts: contacts)
            defer { close(window) }
            try await assert(window, name, shows: shown ?? "choose contact", hides: shown == failed ? noContacts : failed)
            if shown == nil {
                XCTAssertFalse(try renderedText(window).contains(noContacts), name)
            }
        }

        // They are read once the wallet is open.
        starts.begin()
        for (profile, contacts) in [(profile, unread), (deferred, waiting)] {
            let window = show(AllowanceContactView { _ in }, profile: profile, contacts: contacts)
            defer { close(window) }
            try await assert(window, "while the wallet opens", shows: "choose contact", hides: failed)
            XCTAssertFalse(try renderedText(window).contains(noContacts))
        }
        starts.end()
    }

    func testAPaymentIsRequestedAlsoWhileTheContactsAreNotKnown() async {
        let (unread, none) = (ContactsManager(), ContactsManager())
        none.hasLoaded = true
        XCTAssertTrue(PaymentRequestsFooterButton.asksForContact(profile, unread), "No profile")

        profile.signIn()
        XCTAssertFalse(PaymentRequestsFooterButton.asksForContact(profile, unread))
        XCTAssertTrue(PaymentRequestsFooterButton.asksForContact(profile, none))

        let deferred = ProfileManager()
        await deferred.initialize { .restorationDeferred }
        XCTAssertFalse(PaymentRequestsFooterButton.asksForContact(deferred, unread), "It may have contacts")
    }

    // MARK: - Helpers

    private func show(_ screen: some View, profile: PubkyProfileManager? = nil, contacts: ContactsManager? = nil) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: screen
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(profile ?? self.profile)
            .environmentObject(contacts ?? ContactsManager())
            .environmentObject(SheetViewModel())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(SettingsViewModel.shared)
            .preferredColorScheme(.dark))
        window.makeKeyAndVisible()
        return window
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func assert(_ window: UIWindow, _ name: String, shows shown: String, hides hidden: String, line: UInt = #line) async throws {
        var text = ""
        for _ in 0 ..< 30 {
            text = try renderedText(window)
            guard !text.contains(shown) else { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(text.contains(shown) && !text.contains(hidden), "\(name): \(text)", line: line)
    }

    private func waitUntil(_ event: String, line: UInt = #line, _ isMet: () -> Bool) async throws {
        for _ in 0 ..< 300 {
            guard !isMet() else { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(event, line: line)
    }
}
