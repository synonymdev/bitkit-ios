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
            listed = blocked.union(answer.map(\.requestId))
            return answer
        }

        private var isWhole = true

        func set(isWhole: Bool) {
            self.isWhole = isWhole
        }

        func subscriptions() async throws -> [PaykitSubscription] {
            []
        }

        /// Requests of a blocked payee, which the wallet lists but doesn't show.
        private var blocked: Set<RequestId> = []
        private var listed: Set<RequestId> = []

        func setBlocked(_ ids: Set<RequestId>) {
            blocked = ids
        }

        func listedRequests() async throws -> Set<RequestId>? {
            isWhole ? listed : nil
        }

        /// Requests that can't be paid yet, as before a release that shows where they go.
        var unpayable: Set<RequestId> = []

        func setUnpayable(_ ids: Set<RequestId>) {
            unpayable = ids
        }

        /// Requests that may have been paid before the server lost the account.
        private var fromBeforeLoss: Set<RequestId> = []

        func setFromBeforeLoss(_ ids: Set<RequestId>) {
            fromBeforeLoss = ids
        }

        private var whileAsked: (@Sendable () async -> Void)?

        /// `change` happens while a contact is asked where they are paid the next time.
        func setWhileAsked(_ change: @escaping @Sendable () async -> Void) {
            whileAsked = change
        }

        func destinations(of id: RequestId, held _: PaymentRefusal?, hasRates _: Bool) async throws -> [PaykitDestination] {
            let change = whileAsked
            whileAsked = nil
            await change?()
            guard !unpayable.contains(id) else { throw PaykitRequestsError.walletUnavailable }
            return [PaykitDestination(
                appId: Data([4]), endpoint: "btc-regtest-p2wpkh", payload: "bcrt1q", payloadHash: Data([5]), amount: PaykitBitcoin.amount(sats: 1500),
                confirmations: fromBeforeLoss.contains(id) ? [PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss()))] : []
            )]
        }

        func periodDestinations(of request: PaykitIncomingRequest) async throws -> [PaykitDestination] {
            try await destinations(of: request.requestId, held: nil, hasRates: request.hasRates)
        }

        func pay(_: RequestId, plan _: PaykitPaymentPlan) async throws -> PaykitPayment {
            throw PaykitRequestsError.walletUnavailable
        }

        func payContact(_: String, plan _: PaykitPaymentPlan) async throws -> PaykitPayment {
            throw PaykitRequestsError.walletUnavailable
        }

        func decline(_: RequestId) async throws {}
        func endSubscription(_: RequestId) async throws -> Bool {
            false
        }

        func sendRequest(
            to _: String, offer _: PaykitRequestOffer, note _: String, expiresAt _: Date?, as _: PaykitRequestSend
        ) async throws -> PaykitSentRequest {
            throw PaykitRequestsError.walletUnavailable
        }

        func sentRequests() async throws -> [PaykitSentRequest] {
            []
        }

        func cancelSentRequest(_: UUID) async throws -> Bool {
            false
        }
    }

    /// What each identity was shown, kept in memory as the keychain keeps it across launches.
    private final class ShownStore: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String: Set<PaykitIncomingRequest.ID>] = [:]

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
        var shown: [PaykitIncomingRequest.ID] = []

        init(store: ShownStore) {
            self.store = store
        }

        var live: PaymentRequestPresenter.Live<String> {
            PaymentRequestPresenter.Live(
                session: { self.session },
                identity: { $0 },
                lastFeedReadIdentity: { self.lastFeedReadIdentity },
                isReady: { self.isActive && self.session != nil },
                present: { request, _ in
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

    private func makePresenter(_ host: FakeHost) -> PaymentRequestPresenter {
        PaymentRequestPresenter(host: host, shown: store.requests)
    }

    /// The wallet opens, and lists its requests, before its identity is signed in.
    func testARequestOpenedBeforeTheSignInStaysInSend() {
        let preparation = PaymentRequestPreparation(request: request, identity: identity)

        XCTAssertEqual(preparation.visibleRequest(identity: identity, paymentContext: nil)?.id, request.id)
        XCTAssertNil(preparation.visibleRequest(identity: nil, paymentContext: nil), "A sign-out closed the wallet")
        XCTAssertNil(preparation.visibleRequest(identity: otherIdentity, paymentContext: nil))
    }

    /// A scene with an active session and a read under it.
    private func readyScene() -> Scene {
        let scene = Scene(store: store)
        scene.session = identity
        scene.lastFeedReadIdentity = identity
        return scene
    }

    func testAReadBeforeTheSessionPresentsOnceTheSessionIsThere() async {
        let host = FakeHost(answers: [[request], [request], [request]])
        let presenter = makePresenter(host)
        let scene = Scene(store: store)
        let feedReads = PaykitFeedReads()

        // The read of a wallet that was opened again since counts for nothing.
        feedReads.opened(identity: identity)
        feedReads.read()
        feedReads.opened(identity: identity)
        scene.session = identity
        scene.lastFeedReadIdentity = feedReads.lastReadIdentity
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [], "No read of this wallet yet")

        scene.session = nil
        feedReads.read()
        scene.lastFeedReadIdentity = feedReads.lastReadIdentity
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [], "No session yet")

        scene.session = identity
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [request.id], "It takes no further read")
    }

    func testARequestAnAllowanceMayStillPayOpensOnlyOnceItIsTheUsers() async {
        var awaited = request
        awaited.awaitsAutomaticPayment = true
        let host = FakeHost(answers: [[awaited], [awaited, otherRequest], [request, otherRequest]])
        let presenter = makePresenter(host)
        let scene = readyScene()

        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [])
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [otherRequest.id], "It doesn't keep the next one back")
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [otherRequest.id, request.id])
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

    func testARequestTheWalletCantReadForNowDoesntOpenAgain() async {
        store.requests.markShown(request.id, identity: identity)
        let host = FakeHost(answers: [[], [request]])
        let presenter = makePresenter(host)
        let scene = readyScene()

        await host.set(isWhole: false)
        await presenter.presentIfReady(scene.live)?.value
        await host.set(isWhole: true)
        await presenter.presentIfReady(scene.live)?.value

        XCTAssertEqual(scene.shown, [])
    }

    func testAShownRequestOrSubscriptionPaymentOfAPayeeBlockedForAWhileDoesntOpenAgain() async throws {
        for request in try [request, XCTUnwrap(subscriptionPayments(since: Date()).first)] {
            let host = FakeHost(answers: [[request], [], [request]])
            let presenter = makePresenter(host)
            let scene = readyScene()

            await presenter.presentIfReady(scene.live)?.value
            XCTAssertEqual(scene.shown, [request.id])
            await host.setBlocked([request.requestId])
            await presenter.presentIfReady(scene.live)?.value
            await host.setBlocked([])
            await presenter.presentIfReady(scene.live)?.value

            XCTAssertEqual(scene.shown, [request.id])
        }
    }

    func testEachPaymentOfASubscriptionOpensOnceAndIsForgottenOncePaid() async throws {
        let start = Date(timeIntervalSinceNow: -36 * 3600)
        let payments = subscriptionPayments(since: start)
        XCTAssertEqual(payments.count, 2)
        let (first, second) = (payments[0], payments[1])
        let paid = try subscriptionPayments(since: start, paid: XCTUnwrap(first.period))
        let presenter = makePresenter(FakeHost(answers: [[first], [first, second], paid]))
        let scene = readyScene()

        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [first.id])
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [first.id, second.id], "The next one is new, though the subscription was seen before")
        XCTAssertEqual(store.requests.load(identity), [first.id, second.id])
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(store.requests.load(identity), [second.id])
        XCTAssertEqual(scene.shown, [first.id, second.id])
    }

    /// What a daily subscription accepted at `start` asks for until now.
    private func subscriptionPayments(since start: Date, paid: BillingPeriod? = nil) -> [PaykitIncomingRequest] {
        let subscription = RecurringRequest(
            id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 7, count: 32)), record: Data([7]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", proposalExpiresAtMs: nil,
            acceptanceCreatedAtMs: start.paykitMs, status: .subscribed,
            recurrence: Recurrence(every: 1, unit: .day, anchor: start.paykitMs, startsAt: start.paykitMs, endsAt: nil),
            periods: paid.map { [PeriodView(record: Data([8]), billingPeriod: $0, details: [], paid: true, mayBePaid: false,
                                            credited: false, receipt: nil, allowance: nil)] } ?? []
        )
        return PaykitIncomingRequest.requests(subscription, payee: "payee", payments: [], now: Date())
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
            present: { request, _ in scene.shown.append(request.id) }
        )

        await presenter.presentIfReady(live)?.value
        await presenter.presentIfReady(live)?.value

        XCTAssertEqual(scene.shown, [request.id, request.id], "Only a sheet that appeared marks its request shown")
    }

    /// As one whose only LNURL gives no answer. Each check stands for the closing of Send or a feed read.
    func testARequestThatCouldntBePreparedOpensAgainOnlyOnceTheAppIsBackInFrontAndHoldsUpNoOther() async {
        let host = FakeHost(answers: Array(repeating: [request, otherRequest], count: 7))
        let presenter = makePresenter(host)
        let scene = readyScene()
        let live = PaymentRequestPresenter.Live<String>(
            session: { scene.session },
            identity: { $0 },
            lastFeedReadIdentity: { scene.lastFeedReadIdentity },
            isReady: { true },
            present: { [request, store, identity] opened, _ in
                scene.shown.append(opened.id)
                if opened.id == request.id {
                    presenter.openingFailed(opened.id)
                } else {
                    store.requests.markShown(opened.id, identity: identity)
                }
            }
        )

        await presenter.presentIfReady(live)?.value
        XCTAssertEqual(scene.shown, [request.id])
        await presenter.presentIfReady(live)?.value
        XCTAssertEqual(scene.shown, [request.id, otherRequest.id], "The next one opens")
        await presenter.presentIfReady(live)?.value
        await presenter.presentIfReady(live)?.value
        XCTAssertEqual(scene.shown, [request.id, otherRequest.id], "It waits in the list")
        XCTAssertEqual(store.requests.load(identity), [otherRequest.id], "It doesn't count as shown")

        presenter.forgetFailed()
        await presenter.presentIfReady(live)?.value
        await presenter.presentIfReady(live)?.value
        XCTAssertEqual(scene.shown, [request.id, otherRequest.id, request.id], "The return to the front tries it once more")

        presenter.reset()
        await presenter.presentIfReady(live)?.value
        XCTAssertEqual(scene.shown, [request.id, otherRequest.id, request.id, request.id])
    }

    func testARequestThatCantBePaidYetOpensOnceItCanAndHoldsUpNoOther() async {
        let host = FakeHost(answers: [[request, otherRequest], [request, otherRequest]])
        await host.setUnpayable([request.requestId])
        let presenter = makePresenter(host)
        let scene = readyScene()

        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [otherRequest.id])

        await host.setUnpayable([])
        await presenter.presentIfReady(scene.live)?.value
        XCTAssertEqual(scene.shown, [otherRequest.id, request.id])
    }

    func testARequestPaidOnlyOverAWarningWaitsInTheListAndHoldsUpNoOther() async {
        let host = FakeHost(answers: [[request, otherRequest]])
        await host.setFromBeforeLoss([request.requestId])
        let scene = readyScene()

        await makePresenter(host).presentIfReady(scene.live)?.value

        XCTAssertEqual(scene.shown, [otherRequest.id])
    }

    /// The deletion doesn't wait for the contact's answer, and holds up no request of another one.
    func testARequestLeftInTheListWhileItsContactIsAskedDoesntOpen() async {
        let host = FakeHost(answers: [[request, otherRequest]])
        let scene = readyScene()
        await host.setWhileAsked { [store, request, identity] in
            store.requests.markShown([request.id], identity: identity)
        }

        await makePresenter(host).presentIfReady(scene.live)?.value

        XCTAssertEqual(scene.shown, [otherRequest.id])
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
}

@MainActor
final class PaykitShownRequestsKeychainTests: XCTestCase {
    private let shown = PaykitShownRequests.keychain
    private let identity = try! PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
    private let otherIdentity = try! PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "02", count: 32))
    private let first = PaykitIncomingRequest.ID(
        request: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32))
    )
    private let second = PaykitIncomingRequest.ID(
        request: RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: 4, count: 32)), periodStart: 5
    )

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

    func testNoIdsToMarkReadNothing() {
        let unread = PaykitShownRequests(
            load: { _ in
                XCTFail("Nothing to mark, so nothing to read")
                return []
            },
            save: { _, _ in XCTFail("Nothing to save") }
        )

        unread.markShown([], identity: identity)
    }

    func testAnUnreadableEntryIsNeverSavedOver() throws {
        let unreadable = Data("not json".utf8)
        try Keychain.upsert(key: .paykitShownPaymentRequests, data: unreadable)

        shown.markShown(first, identity: identity)

        XCTAssertEqual(try Keychain.load(key: .paykitShownPaymentRequests), unreadable, "A failed read saves nothing over it")
    }
}
