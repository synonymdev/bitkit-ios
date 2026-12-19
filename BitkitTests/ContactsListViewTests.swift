@testable import Bitkit
import Combine
import SwiftUI
import XCTest

@MainActor
final class ContactsListViewTests: XCTestCase {
    func testCancellationDoesNotShowLoadErrorOrMarkIntroSeen() async throws {
        let cases: [(leaveScreen: Bool, error: Error?)] = [
            (false, CancellationError()),
            (true, TestError.offline),
            (true, nil),
        ]
        for (leaveScreen, error) in cases {
            let manager = SuspendedContactsListManager(error: error)
            let app = AppViewModel()
            snapshotAppDefaultsDomain()
            app.hasSeenContactsIntro = false
            ToastWindowManager.shared.hideToast()
            var shownToasts: [Bitkit.Toast] = []
            let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { shownToasts.append($0) }
            defer { subscription.cancel() }
            let window = host(manager, app: app)
            defer { close(window) }

            await fulfillment(of: [manager.started], timeout: 3)
            if leaveScreen {
                window.rootViewController = UIHostingController(rootView: Color.black)
                try await Task.sleep(for: .milliseconds(100))
            }
            manager.resume()
            await fulfillment(of: [manager.finished], timeout: 3)
            try await Task.sleep(for: .milliseconds(100))

            XCTAssertTrue(shownToasts.isEmpty, "Cancelled loads must not report a failure after leaving Contacts")
            XCTAssertFalse(app.hasSeenContactsIntro)
            XCTAssertEqual(manager.contacts.count, 1)
            if leaveScreen {
                XCTAssertTrue(manager.wasCancelled)
            }
        }
    }

    func testContactsShowTheIntroOnlyOnceTheIdentitysContactsLoadedEmpty() {
        func showsIntro(hasSeenIntro: Bool = false, hasNoContacts: Bool = true, isRingAdopted: Bool = false, hasLoaded: Bool) -> Bool {
            ContactsDestinationView.showsIntro(
                hasSeenIntro: hasSeenIntro, hasNoContacts: hasNoContacts, isAuthenticated: true, isRingAdopted: isRingAdopted, hasLoaded: hasLoaded
            )
        }

        XCTAssertFalse(showsIntro(hasLoaded: false), "Saved contacts still loading after a cold start show the list")
        XCTAssertTrue(showsIntro(hasLoaded: true), "Loaded and empty")
        XCTAssertFalse(showsIntro(hasNoContacts: false, hasLoaded: true))
        XCTAssertFalse(showsIntro(hasSeenIntro: true, hasLoaded: true))
        XCTAssertTrue(showsIntro(isRingAdopted: true, hasLoaded: false), "A Ring identity's contacts never load here")
        XCTAssertTrue(
            ContactsDestinationView.showsIntro(
                hasSeenIntro: false,
                hasNoContacts: true,
                isAuthenticated: false,
                isRingAdopted: false,
                hasLoaded: false
            ),
            "Signed out, there are no contacts to wait for"
        )
    }

    func testTheSignerTakeoverAlertWaitsForASheetsSlideOutAndARecoverCancelsIt() async {
        final class Updates {
            var count = 0
        }
        let updates = Updates()
        await SignerTakeoverAlert.follow(isPending: false, isCovered: false, wait: { XCTFail("A closed question doesn't wait") }) {
            updates.count += 1
        }
        XCTAssertEqual(updates.count, 1, "A closed question clears at once")
        await SignerTakeoverAlert.follow(isPending: true, isCovered: true, wait: { XCTFail("A covered question doesn't wait") }) {
            updates.count += 1
        }
        XCTAssertEqual(updates.count, 2, "A covered question leaves the alert as it is at once")

        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let (entered, enter) = AsyncStream.makeStream(of: Void.self)
        let wait: @Sendable () async throws -> Void = {
            enter.yield()
            for await _ in released {
                break
            }
            try Task.checkCancellation()
        }
        let recovered = Task { @MainActor in
            await SignerTakeoverAlert.follow(isPending: true, isCovered: false, wait: wait) { updates.count += 1 }
        }
        for await _ in entered {
            break
        }
        // A sheet covers the screen again before the slide-out ends: the task's key changes, which cancels it.
        recovered.cancel()
        release.yield()
        await recovered.value
        XCTAssertEqual(updates.count, 2, "A cancelled wait raises nothing")

        await SignerTakeoverAlert.follow(isPending: true, isCovered: false, wait: {}) { updates.count += 1 }
        XCTAssertEqual(updates.count, 3, "An uncovered question updates after the wait")
    }

    func testTheSignerTakeoverAlertFollowsTheQuestionAndWaitsForCoveringSheets() {
        var alert = SignerTakeoverAlert()

        alert.update(isPending: true, isCovered: true)
        XCTAssertFalse(alert.isShowing, "It waits while a sheet covers the screen")
        alert.update(isPending: true, isCovered: false)
        XCTAssertTrue(alert.isShowing, "It shows once the sheet has closed")
        alert.isShowing = false
        XCTAssertFalse(alert.isShowing, "Closing it clears it, answered or not")
        alert.update(isPending: true, isCovered: false)
        XCTAssertTrue(alert.isShowing, "A question still open shows again on appearing or uncovering")
        alert.update(isPending: false, isCovered: false)
        XCTAssertFalse(alert.isShowing, "It closes once the question ends, even on screen")
    }

    func testActiveLoadFailureStillShowsErrorWithExistingContacts() async {
        snapshotAppDefaultsDomain()
        let manager = SuspendedContactsListManager(error: TestError.offline)
        let app = AppViewModel()
        app.hasSeenContactsIntro = false
        ToastWindowManager.shared.hideToast()
        let toastShown = expectation(description: "Contacts load error toast")
        var shownToast: Bitkit.Toast?
        let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { toast in
            shownToast = toast
            toastShown.fulfill()
        }
        defer {
            subscription.cancel()
            ToastWindowManager.shared.hideToast()
        }
        let window = host(manager, app: app)
        defer { close(window) }
        await fulfillment(of: [manager.started], timeout: 3)
        manager.resume()
        await fulfillment(of: [manager.finished, toastShown], timeout: 3)

        XCTAssertEqual(shownToast?.title, t("contacts__error_loading"))
        XCTAssertEqual(shownToast?.description, TestError.offline.localizedDescription)
        XCTAssertTrue(app.hasSeenContactsIntro)
        XCTAssertEqual(manager.contacts.count, 1)
    }

    private func host(_ manager: ContactsManager, app: AppViewModel, profile: PubkyProfileManager? = nil) -> UIWindow {
        let profile = profile ?? PubkyProfileManager()
        if profile.publicKey == nil {
            profile.publicKey = "pubky" + String(repeating: "z", count: 52)
        }
        let view = ContactsListView()
            .environmentObject(app)
            .environmentObject(NavigationViewModel())
            .environmentObject(profile)
            .environmentObject(manager)
            .environmentObject(SheetViewModel())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private enum TestError: LocalizedError {
        case offline
        var errorDescription: String? {
            "Contacts unavailable"
        }
    }
}

@MainActor
private final class SuspendedContactsListManager: ContactsManager {
    let started = XCTestExpectation(description: "Contacts load started")
    let finished = XCTestExpectation(description: "Contacts load finished")
    private let error: Error?
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private(set) var wasCancelled = false

    init(error: Error?) {
        self.error = error
        (stream, continuation) = AsyncStream<Void>.makeStream()
        super.init()
        let key = "pubky" + String(repeating: "y", count: 52)
        contacts = [PubkyContact(
            publicKey: key,
            profile: PubkyProfile(publicKey: key, name: "Contact", bio: "", imageUrl: nil, links: [], status: nil)
        )]
    }

    func resume() {
        continuation.finish()
    }

    override func loadObservedContacts(for publicKey: String, while _: @MainActor () -> Bool = { true }) async throws {
        started.fulfill()
        defer { finished.fulfill() }
        for await _ in stream {}
        wasCancelled = Task.isCancelled
        if let error {
            throw error
        }
    }
}
