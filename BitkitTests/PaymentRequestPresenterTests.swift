@testable import Bitkit
import Foundation
import Paykit
import XCTest

@MainActor
final class PaymentRequestPresenterTests: XCTestCase {
    /// Answers each read with the next answer, nil for a closed wallet, which it stays once the answers run out. One read,
    /// the first by default, can be held until released.
    private actor FakeHost: PaykitRequestsHost {
        private var answers: [[PaykitIncomingRequest]?]
        private var holdsCall: Int?
        private var held: CheckedContinuation<Void, Never>?
        private var holding: CheckedContinuation<Void, Never>?
        private(set) var calls = 0

        init(answers: [[PaykitIncomingRequest]?], holdsFirst: Bool = false, holdsCall: Int? = nil) {
            self.answers = answers
            self.holdsCall = holdsCall ?? (holdsFirst ? 1 : nil)
        }

        func untilHolding() async {
            guard held == nil else { return }
            await withCheckedContinuation { holding = $0 }
        }

        func release() {
            held?.resume()
            held = nil
        }

        func incomingRequests() async throws -> [PaykitIncomingRequest] {
            calls += 1
            let answer = answers.isEmpty ? nil : answers.removeFirst()
            if holdsCall == calls {
                await withCheckedContinuation { continuation in
                    held = continuation
                    holding?.resume()
                    holding = nil
                }
            }
            guard let answer else { throw PaykitRequestsError.walletUnavailable }
            return answer
        }

        func pay(_: RequestId, plan _: PaykitPaymentPlan, confirmed _: [PaymentRefusal]) async throws -> PaykitPayResult {
            throw PaykitRequestsError.walletUnavailable
        }

        func decline(_: RequestId) async throws {}

        func sendRequest(to _: String, sats _: UInt64, note _: String, expiresAt _: Date?,
                         endpoints _: [ListEndpoint]) async throws -> PaykitSentRequest
        {
            throw PaykitRequestsError.walletUnavailable
        }

        func sendRequest(to _: String, usdtUnits _: UInt64, note _: String, expiresAt _: Date?) async throws -> PaykitSentRequest {
            throw PaykitRequestsError.walletUnavailable
        }

        func sentRequests() async throws -> [PaykitSentRequest] {
            []
        }

        func cancelSentRequest(_: UUID) async throws {}
    }

    /// What each identity was shown, kept in memory as the keychain keeps it across launches.
    private final class ShownStore: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String: Set<RequestId>] = [:]

        var requests: PaykitShownRequests {
            PaykitShownRequests(
                load: { identity in self.lock.withLock { self.ids[identity] ?? [] } },
                save: { ids, identity in self.lock.withLock { self.ids[identity] = ids } }
            )
        }
    }

    /// The scene as a check reads it live; a presented sheet marks its request shown as it appears, as the real one does.
    @MainActor
    private final class Scene {
        let store: ShownStore
        var session: String?
        var lastFeedReadIdentity: String?
        var isActive = true
        var shown: [RequestId] = []

        init(store: ShownStore) {
            self.store = store
        }

        var live: PaymentRequestPresenter.Live<String> {
            PaymentRequestPresenter.Live(
                session: { self.session },
                identity: { $0 },
                lastFeedReadIdentity: { self.lastFeedReadIdentity },
                isReady: { self.isActive && self.session != nil },
                present: { request in
                    self.shown.append(request.id)
                    if let session = self.session {
                        self.store.requests.markShown(request.id, identity: session)
                    }
                }
            )
        }
    }

    private let identity = try! PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
    private let otherIdentity = try! PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "02", count: 32))
    private let request = PaymentRequestPresenterTests.makeRequest(hash: 2)
    private let otherRequest = PaymentRequestPresenterTests.makeRequest(hash: 5)

    private nonisolated static func makeRequest(hash: UInt8) -> PaykitIncomingRequest {
        PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([3]),
                amount: Amount(asset: PaykitBitcoin.asset, value: "0.000015"), paymentReference: "Coffee", label: nil,
                proposalExpiresAtMs: nil, status: .open, held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "payee"
        )
    }

    /// One store per test, shared by its presenters and its scene.
    private let store = ShownStore()

    private func makePresenter(
        _ host: FakeHost,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in await Task.yield() }
    ) -> PaymentRequestPresenter {
        PaymentRequestPresenter(host: host, shown: store.requests, sleep: sleep)
    }

    /// A scene with an active session and a read under it.
    private func readyScene() -> Scene {
        let scene = Scene(store: store)
        scene.session = identity
        scene.lastFeedReadIdentity = identity
        return scene
    }

    func testAReadBeforeTheSessionPresentsOnlyAfterTheWokenRead() async {
        // A check reads again while it waits for a read under the session.
        let host = FakeHost(answers: Array(repeating: [request], count: 200))
        let presenter = makePresenter(host)
        let scene = Scene(store: store)
        let feedReads = PaykitFeedReads()

        // A read before the session, by a wallet the sign-in reopened, counts for nothing.
        feedReads.opened(identity: identity)
        feedReads.read()
        feedReads.opened(identity: identity)
        scene.lastFeedReadIdentity = feedReads.lastReadIdentity
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [], "No session yet")

        scene.session = identity
        XCTAssertTrue(feedReads.takeWake(identity: identity), "The session's activation wakes the feed")
        XCTAssertFalse(feedReads.takeWake(identity: identity), "Once")
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [], "No read under the session's identity yet")

        feedReads.read()
        scene.lastFeedReadIdentity = feedReads.lastReadIdentity
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "The woken read presents")
        XCTAssertFalse(feedReads.takeWake(identity: identity), "A read under it needs no wake")
    }

    func testASecondReadWithANewRequestPresentsItAndOneWithOnlyShownRequestsPresentsNothing() async {
        let host = FakeHost(answers: [[request], [request, otherRequest], [request, otherRequest], [request, otherRequest]])
        let presenter = makePresenter(host)
        let scene = readyScene()

        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "The first read presents")
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id, otherRequest.id], "A second read with a new request presents it")
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id, otherRequest.id], "A read with only shown requests presents nothing")
        await makePresenter(host).presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id, otherRequest.id], "Nor after a relaunch")
    }

    func testARequestSeenInTheSheetNeverOpensOnItsOwnUntilTheWalletDropsIt() async {
        // Opened from the list before any check.
        store.requests.markShown(request.id, identity: identity)
        let host = FakeHost(answers: [[request], [], [request]])
        let presenter = makePresenter(host)
        let scene = readyScene()

        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [], "Seen, so it waits in the list")
        await presenter.presentIfReady(scene.live)?.value
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "Once the wallet no longer listed it, the id was dropped as master does")
    }

    func testARequestWhoseSheetNeverAppearedOpensAtTheNextCheck() async {
        let host = FakeHost(answers: [[request], [request]])
        let presenter = makePresenter(host)
        let scene = readyScene()
        // The sheet was asked for but SwiftUI never showed it.
        let live = PaymentRequestPresenter.Live<String>(
            session: { scene.session },
            identity: { $0 },
            lastFeedReadIdentity: { scene.lastFeedReadIdentity },
            isReady: { true },
            present: { scene.shown.append($0.id) }
        )

        await presenter.presentIfReady(live)?.value
        await presenter.presentIfReady(live)?.value

        XCTAssertEqual(scene.shown, [request.id, request.id], "Only a sheet that appeared marks its request shown")
    }

    func testAFeedReadDuringAForegroundCheckDropsNothing() async {
        let host = FakeHost(answers: [[request], [request]], holdsFirst: true)
        let presenter = makePresenter(host)
        let scene = readyScene()

        let foreground = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        let feedRead = presenter.presentIfReady(scene.live)
        await host.release()
        await foreground?.value
        await feedRead?.value

        XCTAssertEqual(scene.shown, [request.id], "The foreground check presents; the read only adds a run after it")
    }

    func testTwoFeedReadsDuringACheckGiveOneRerun() async {
        let host = FakeHost(answers: [[], [request]], holdsFirst: true)
        let presenter = makePresenter(host)
        let scene = readyScene()

        let check = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        presenter.presentIfReady(scene.live)
        presenter.presentIfReady(scene.live)
        await host.release()
        await check?.value

        let calls = await host.calls
        XCTAssertEqual(calls, 2, "One run more, for both reads")
        XCTAssertEqual(scene.shown, [request.id])
    }

    func testAReadWhileLockedPresentsAtTheUnlockOnce() async {
        let host = FakeHost(answers: [[request], [request], [request]])
        let presenter = makePresenter(host)
        let scene = readyScene()
        scene.isActive = false

        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [], "Locked")
        scene.isActive = true
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "The unlock presents")
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "A later read with only that request presents nothing")
    }

    func testASessionChangeDuringTheReadPresentsNothing() async {
        let host = FakeHost(answers: [[request]], holdsFirst: true)
        let presenter = makePresenter(host)
        let scene = readyScene()

        let check = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        scene.session = otherIdentity
        await host.release()
        await check?.value

        XCTAssertEqual(scene.shown, [], "The check presents only under the session it captured")
    }

    func testACheckSkipsTheWalletUntilAReadUnderTheSessionAndThatReadStillPresents() async {
        let host = FakeHost(answers: [[request]])
        let presenter = makePresenter(host)
        let scene = readyScene()
        scene.lastFeedReadIdentity = nil

        await presenter.presentIfReady(scene.live)?.value
        let skipped = await host.calls
        XCTAssertEqual(skipped, 0, "No wallet read before a feed read under the session")

        scene.lastFeedReadIdentity = identity
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "The skipped check marked nothing, so the read presents")
    }

    func testAReadGateLostDuringTheReadPresentsAndMarksNothing() async {
        let host = FakeHost(answers: [[request], [request]], holdsFirst: true)
        let presenter = makePresenter(host)
        let scene = readyScene()

        let check = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        // The wallet closed while the check read; the session stays.
        scene.lastFeedReadIdentity = nil
        await host.release()
        await check?.value
        XCTAssertEqual(scene.shown, [])

        scene.lastFeedReadIdentity = identity
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "The next wallet's first read presents")
    }

    func testAReadUnderAnotherIdentityPresentsNothing() async {
        let host = FakeHost(answers: [[request]])
        let presenter = makePresenter(host)
        let scene = readyScene()
        scene.lastFeedReadIdentity = otherIdentity

        await presenter.presentIfReady(scene.live)?.value

        XCTAssertEqual(scene.shown, [])
    }

    func testAResetCancelsTheCheckAndKeepsWhatTheIdentityWasShown() async {
        let host = FakeHost(answers: [[request], [request], [request]], holdsCall: 2)
        let presenter = makePresenter(host)
        let scene = readyScene()
        await presenter.presentIfReady(scene.live)?.value

        let held = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        presenter.reset()
        await host.release()
        await held?.value
        XCTAssertEqual(scene.shown, [request.id], "The cancelled check presents nothing")

        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "The same identity back is not shown it again")
    }

    func testAQuickLeaveAndReturnPresentsOnce() async {
        let host = FakeHost(answers: [[request], [request]], holdsFirst: true)
        let presenter = makePresenter(host)
        let scene = readyScene()

        let first = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        presenter.sceneLeft()
        let second = presenter.presentIfReady(scene.live)
        await second?.value
        await host.release()
        await first?.value

        XCTAssertEqual(scene.shown, [request.id], "The return's check presents; the one leaving cancelled doesn't")
    }

    func testAColdLaunchWhoseSessionAndReadComeLatePresents() async {
        let host = FakeHost(answers: [[request]])
        let scene = Scene(store: store)
        let identity = identity
        // The session goes active and its first read lands while the check waits, after the wallet opened.
        let presenter = makePresenter(host) { _ in
            await MainActor.run {
                scene.session = identity
                scene.lastFeedReadIdentity = identity
            }
        }

        await presenter.presentIfReady(scene.live)?.value

        XCTAssertEqual(scene.shown, [request.id])
    }

    func testLeavingDuringTheCheckPresentsNothing() async {
        let host = FakeHost(answers: [[request]], holdsFirst: true)
        let presenter = makePresenter(host)
        let scene = readyScene()

        let check = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        scene.isActive = false
        presenter.sceneLeft()
        await host.release()
        await check?.value

        XCTAssertEqual(scene.shown, [])
    }

    func testAnInactiveScenePresentsNothing() async {
        let host = FakeHost(answers: [[request]], holdsFirst: true)
        let presenter = makePresenter(host)
        let scene = readyScene()

        let check = presenter.presentIfReady(scene.live)
        await host.untilHolding()
        // A system alert puts the scene in .inactive, which cancels nothing.
        scene.isActive = false
        await host.release()
        await check?.value

        XCTAssertEqual(scene.shown, [], "The scene is read live right before presenting")
    }

    func testAReadThatFindsTheWalletClosedTriesAgain() async {
        let host = FakeHost(answers: [nil, [request]])
        let scene = readyScene()

        await makePresenter(host).presentIfReady(scene.live)?.value

        let calls = await host.calls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(scene.shown, [request.id])
    }

    func testACheckGivesUpAtItsBound() async {
        let host = FakeHost(answers: [])
        let scene = readyScene()

        await makePresenter(host).presentIfReady(scene.live)?.value

        let calls = await host.calls
        let reads = Int(PaymentRequestPresenter.waitBound / PaymentRequestPresenter.waitStep) + 1
        XCTAssertEqual(calls, reads, "One read at the start and one after each wait, up to the bound")
        XCTAssertEqual(scene.shown, [])
    }
}

@MainActor
final class PaykitShownRequestsKeychainTests: XCTestCase {
    private let shown = PaykitShownRequests.keychain
    private let identity = try! PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
    private let otherIdentity = try! PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "02", count: 32))
    private let first = RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32))
    private let second = RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: 4, count: 32))

    override func setUp() {
        super.setUp()
        try? Keychain.delete(key: .paykitShownPaymentRequests)
    }

    override func tearDown() {
        try? Keychain.delete(key: .paykitShownPaymentRequests)
        super.tearDown()
    }

    func testShownIdsComeBackAsSavedUnderTheNormalizedIdentity() throws {
        let raw = try XCTUnwrap(PubkyPublicKeyFormat.normalized(identity)).dropFirst("pubky".count)

        shown.save([first, second], String(raw))

        XCTAssertEqual(shown.load(identity), [first, second], "The round trip keeps both ids")
        XCTAssertEqual(shown.load(" PUBKY\(raw.uppercased()) "), [first, second], "Any spelling of the key reads the same entry")
    }

    func testTwoIdentitiesKeepTheirOwnIdsInOneEntry() {
        shown.save([first], identity)
        shown.markShown(second, identity: otherIdentity)
        shown.markShown(first, identity: otherIdentity)

        XCTAssertEqual(shown.load(identity), [first])
        XCTAssertEqual(shown.load(otherIdentity), [first, second])
    }

    func testAnUnreadableEntryIsNeverSavedOver() throws {
        let unreadable = Data("not json".utf8)
        try Keychain.upsert(key: .paykitShownPaymentRequests, data: unreadable)

        shown.markShown(first, identity: identity)

        XCTAssertEqual(try Keychain.load(key: .paykitShownPaymentRequests), unreadable, "A failed read saves nothing over it")
    }
}
