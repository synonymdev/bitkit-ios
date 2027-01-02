@testable import Bitkit
import Foundation
import Paykit
import SwiftUI
import XCTest

@MainActor
final class PaymentRequestsModelTests: XCTestCase {
    private final class FakeHost: PaykitRequestsHost, @unchecked Sendable {
        var incoming: [PaykitIncomingRequest] = []
        /// What reading the received requests, or the subscriptions, ends with instead.
        var failure: Error?
        var subscriptionsFailure: Error?
        private(set) var reads = 0
        var sent: [PaykitSentRequest] = []
        var legacy: [LegacyPaykitPayment]? = []
        var subscribed: [PaykitSubscription] = []
        var beingPaid: Set<PaykitIncomingRequest.ID> = []
        private(set) var declined: [RequestId] = []
        private(set) var dismissed: [PaykitIncomingRequest.ID] = []
        /// Runs after the received requests were read and before the load ends.
        var whileReading: (@MainActor () async -> Void)?
        /// Runs once the one-time requests were read and before the Billing Periods are.
        var beforePeriods: (@MainActor () async -> Void)?

        var isWalletAway = false
        var identity: Data?
        var hidesOld = false

        func hidesWhatWasDone() async -> Bool {
            hidesOld
        }

        var requestsBeingPaid: Set<PaykitIncomingRequest.ID> {
            beingPaid
        }

        var paymentsNeverMade: Set<PaykitIncomingRequest.ID> = []

        func incomingRequests() async throws -> [PaykitIncomingRequest] {
            reads += 1
            readsSinceForgotten = readsSinceForgotten.map { $0 + 1 }
            if let failure {
                throw failure
            }
            return incoming
        }

        /// Why the wallet's lists aren't complete, nil when they are.
        var refusal: PaykitRequestsError?

        /// Whether the list of the one-time requests lacks none.
        var isOneTimeWhole = true

        private(set) var readsSinceForgotten: Int?

        func forgetLists() {
            readsSinceForgotten = 0
        }

        /// What reading the one-time requests, or the Billing Periods, ends with instead.
        var oneTimeFailure: Error?
        var periodsFailure: Error?

        func shownRequests(
            partRead: (@MainActor (PaykitReceivedPart, PaykitShownList<PaykitIncomingRequest>) async -> Void)?
        ) async throws -> PaykitShownList<PaykitIncomingRequest> {
            let requests = try await incomingRequests()
            if let oneTimeFailure {
                await partRead?(.periods, PaykitShownList(entries: requests.filter { $0.period != nil }, refusal: refusal))
                throw oneTimeFailure
            }
            await partRead?(
                .oneTime, PaykitShownList(entries: requests.filter { $0.period == nil }, refusal: refusal, isWhole: isOneTimeWhole)
            )
            await beforePeriods?()
            if let periodsFailure {
                throw periodsFailure
            }
            return PaykitShownList(entries: requests, refusal: refusal)
        }

        /// Those the user pays don't need the file of the sent ones, which `subscriptionsFailure` can stand for.
        func incomingSubscriptions() async throws -> [PaykitSubscription] {
            if let refusal {
                throw refusal
            }
            return subscribed
        }

        func subscriptions() async throws -> [PaykitSubscription] {
            if let refusal {
                throw refusal
            }
            if let subscriptionsFailure {
                throw subscriptionsFailure
            }
            return subscribed
        }

        var sentFailure: Error?

        func sentRequests() async throws -> [PaykitSentRequest] {
            await whileReading?()
            if let sentFailure {
                throw sentFailure
            }
            return sent
        }

        var isLoadingHistory = false

        var historyFailure: Error?

        func isHistoryLoading() async throws -> Bool {
            if let historyFailure {
                throw historyFailure
            }
            return isLoadingHistory
        }

        var legacyFailure: Error?

        func legacyPayments() async throws -> [LegacyPaykitPayment]? {
            if let legacyFailure {
                throw legacyFailure
            }
            return legacy
        }

        func endSubscription(_: RequestId) async throws -> Bool {
            false
        }

        func decline(_ id: RequestId) async throws {
            declined.append(id)
            incoming.removeAll { $0.requestId == id }
        }

        func dismissPeriod(of request: PaykitIncomingRequest) async throws {
            dismissed.append(request.id)
        }

        /// The requests whose ways to pay were asked for.
        private(set) var previewed: [RequestId] = []
        private(set) var cancelledPreviews = 0
        var destinations: [PaykitDestination] = []
        /// How long Paykit takes to tell them.
        var previewDelay = Duration.zero

        func destinations(of id: RequestId, held _: PaymentRefusal?, hasRates _: Bool) async throws -> [PaykitDestination] {
            previewed.append(id)
            do {
                try await Task.sleep(for: previewDelay)
            } catch {
                cancelledPreviews += 1
                throw error
            }
            return destinations
        }

        func pay(_: RequestId, plan _: PaykitPaymentPlan) async throws -> PaykitPayment {
            throw PaykitRequestsError.unknownRequest
        }

        func payContact(_: String, plan _: PaykitPaymentPlan) async throws -> PaykitPayment {
            throw PaykitRequestsError.unknownRequest
        }

        func sendRequest(
            to _: String, offer _: PaykitRequestOffer, note _: String, expiresAt _: Date?, as _: PaykitRequestSend
        ) async throws -> PaykitSentRequest {
            throw PaykitRequestsError.unknownRequest
        }

        func cancelSentRequest(_: UUID) async throws -> Bool {
            false
        }
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let host = FakeHost()
    private lazy var date = start
    private let checks = PaykitPaymentChecks(
        url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
    )

    private var isWalletPaused = false
    private let walletStarts = PaykitWalletStarts()

    private var feeRatesPrepared = 0

    private lazy var model = PaymentRequestsModel(
        host: host, checks: checks, isWalletPaused: { [unowned self] in isWalletPaused }, walletStarts: walletStarts,
        prepareFeeRates: { [unowned self] in feeRatesPrepared += 1 }, now: { [unowned self] in date }
    )

    private func received(
        _ hash: UInt8, age: TimeInterval = 0, status: OneTimeRequestStatus = .open, expiresIn seconds: TimeInterval? = 3600, asset: String = "btc"
    ) -> PaykitIncomingRequest {
        PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([hash]),
                amount: Amount(asset: asset, value: "0.000015"), paymentReference: "Coffee", label: nil,
                proposalExpiresAtMs: seconds.map { UInt64(start.addingTimeInterval($0).timeIntervalSince1970 * 1000) },
                createdAtMs: UInt64(start.addingTimeInterval(-age).timeIntervalSince1970 * 1000), status: status,
                held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "pubkypayee"
        )
    }

    private func sent(_ age: TimeInterval, status: PaykitSentRequest.Status = .requested, expiresAt: Date? = nil) -> PaykitSentRequest {
        PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 1000, note: "", createdAt: start.addingTimeInterval(-age), expiresAt: expiresAt, invoice: nil,
            address: "bcrt1qrequest", status: status
        )
    }

    private func tapped(_ id: PaykitIncomingRequest.ID, readLimit: Duration = .seconds(60)) throws -> PaykitPushTap.Pending {
        try tapped(subject: .request(id.request), readLimit: readLimit)
    }

    private func tapped(subject: PaykitPushSubject, readLimit: Duration = .seconds(60)) throws -> PaykitPushTap.Pending {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PaykitPushContext.Store(directory: directory)
        let identity = PubkyPublicKeyFormat.zBase32(Data(repeating: 1, count: 32))
        let context = PaykitPushContext(identity: identity, appId: Data([1]), includesUsdt: false, names: [:], title: "", body: "")
        try store.save(context)
        XCTAssertEqual(store.claimFirst([subject], for: context), subject)
        let pending = PaykitPushTap.Pending(readLimit: readLimit)
        pending.tap = try XCTUnwrap(PaykitPushTap(userInfo: [
            PaykitPushContext.requestKey: subject.text,
            PaykitPushContext.identityKey: context.identity,
        ], store: store))
        return pending
    }

    /// Opens what was tapped, which isn't let go.
    private func open(
        _ pending: PaykitPushTap.Pending, canOpen: @escaping @MainActor () -> Bool = { true },
        onEnded: @escaping @MainActor (PaymentRequestObstacle) -> Void = { XCTFail("The tap has not ended: \($0)") }
    ) async {
        await model.openNotified(of: pending, canOpen: canOpen, onEnded: onEnded, onLetGo: { XCTFail("The tap isn't let go") })
    }

    func testNotificationWaitsForUnlockAndRechecksIdentityAfterReadingBeforeOpeningOnlyTheTappedRequest() async throws {
        let pending = try tapped(received(1).id)
        host.incoming = [received(2), received(1)]
        var unlocked = false
        await open(pending, canOpen: { unlocked })
        XCTAssertEqual(host.reads, 0)
        await open(pending, canOpen: { [host] in host.reads == 0 })
        XCTAssertEqual(host.reads, 1)
        XCTAssertNil(model.opening)
        XCTAssertNotNil(pending.tap)
        unlocked = true
        await open(pending, canOpen: { unlocked })
        XCTAssertNil(pending.tap)
        XCTAssertTrue(model.isOpening(received(1).id))
    }

    func testTappingARequestClosesOnlyTheDeliveredRequestAndWaitsForDismissal() async throws {
        host.incoming = [received(2), received(1)]
        let pending = try tapped(received(1).id)
        let tap = try XCTUnwrap(pending.tap)
        let context = PaykitPushContext(identity: tap.identity, appId: Data([1]), includesUsdt: false, names: [:], title: "", body: "")
        let sheets = SheetViewModel()
        var slidingOut = true
        let occupied = SheetViewModel()
        occupied.showSheet(.receive)
        await AppScene.finishSheetDismissal(in: occupied, setSlidingOut: { slidingOut = $0 }) {
            XCTFail("Another sheet is open")
        }
        XCTAssertTrue(!slidingOut)

        func canOpen() -> Bool {
            sheets.canPresentPaymentRequest && !slidingOut
        }

        for status in [.declined, .accepted, .proofReceived, .paid, .cancelled, .expired, .requested] as [PaykitSentRequest.Status] {
            slidingOut = false
            sheets.showSheet(.receive)
            let presentation = try XCTUnwrap(sheets.receiveSheetItem?.id)
            let request = status == .expired ? sent(60, expiresAt: start) : sent(0, status: status)
            XCTAssertEqual(request.shownStatus(at: start), status)
            sheets.showingSentRequest(PaymentRequestSentView.content(for: request).isSent, in: presentation)
            AppScene.dismissSentForTap(
                pending, in: sheets, isCovered: false, sessionIdentity: tap.identity, feedIdentity: tap.identity, context: context
            ) {
                XCTAssertEqual(sheets.receiveSheetItem?.id, presentation)
                slidingOut = true
            }
            XCTAssertTrue(slidingOut, "\(status)")
            XCTAssertNil(sheets.receiveSheetItem)
            XCTAssertTrue(sheets.canPresentPaymentRequest)
            // The sheet is already gone from the stack, but its dismissal is still animating.
            await open(pending, canOpen: canOpen)
            await open(pending, canOpen: canOpen)
            XCTAssertEqual(host.reads, 0)
            XCTAssertNil(model.opening)
            XCTAssertEqual(pending.tap, tap)
        }

        slidingOut = false
        var hasSlidOut = false
        var opening: Task<Void, Never>?
        await AppScene.finishSheetDismissal(in: sheets, setSlidingOut: { slidingOut = $0 }, slideOut: {
            await self.open(pending, canOpen: canOpen)
            XCTAssertEqual(host.reads, 0)
            XCTAssertEqual(pending.tap, tap)
            hasSlidOut = true
        }, presentIfReady: {
            XCTAssertTrue(hasSlidOut)
            XCTAssertTrue(canOpen())
            XCTAssertNil(opening)
            opening = Task { await self.open(pending, canOpen: canOpen) }
        })
        XCTAssertTrue(hasSlidOut)
        await opening?.value
        XCTAssertEqual(host.reads, 1)
        await open(pending, canOpen: canOpen)
        XCTAssertEqual(host.reads, 1)
        XCTAssertTrue(model.isOpening(received(1).id))
        XCTAssertNil(pending.tap)
    }

    func testOnlyMatchingRequestTapsDismissTheVisibleSentResult() throws {
        let pending = try tapped(received(1).id)
        let tap = try XCTUnwrap(pending.tap)
        let sheets = SheetViewModel()
        func attempt(_ action: PaykitPushTap.Pending, covered: Bool = false, appId: UInt8 = 1, sameUser: Bool = true, ready: Bool = true) {
            let context = PaykitPushContext(identity: tap.identity, appId: Data([appId]), includesUsdt: false, names: [:], title: "", body: "")
            AppScene.dismissSentForTap(
                action, in: sheets, isCovered: covered, sessionIdentity: sameUser ? tap.identity : "",
                feedIdentity: ready ? tap.identity : nil, context: context
            ) { XCTFail("The sheet must stay open") }
        }

        sheets.showSheet(.receive)
        let presentation = try XCTUnwrap(sheets.receiveSheetItem?.id)
        attempt(pending)
        var queued = sent(0, status: .sending)
        queued.msgId = "m1"
        for request in [sent(0, status: .sending), sent(60, status: .sending, expiresAt: start), queued, sent(0, status: .failed)] {
            sheets.showingSentRequest(PaymentRequestSentView.content(for: request).isSent, in: presentation)
            attempt(pending)
        }
        sheets.showingSentRequest(true, in: presentation)
        attempt(PaykitPushTap.Pending())
        try attempt(tapped(subject: .subscription(received(1).id.request)))
        attempt(pending, covered: true)
        attempt(pending, appId: 2)
        attempt(pending, sameUser: false)
        attempt(pending, ready: false)
        sheets.isProfileDeletionOpen = true
        attempt(pending)
        sheets.isProfileDeletionOpen = false
        sheets.showingSentRequest(false, in: presentation)
        attempt(pending)
        XCTAssertEqual(sheets.receiveSheetItem?.id, presentation)
        sheets.hideSheetIfActive(presentationID: presentation)
        sheets.showSheet(.receive)
        sheets.showingSentRequest(true, in: presentation)
        attempt(pending)
        let replacement = try XCTUnwrap(sheets.receiveSheetItem?.id)
        sheets.showingSentRequest(true, in: replacement)
        sheets.hideSheetBeforePerforming(reason: "Replacing Receive") {}
        XCTAssertTrue(sheets.isReplacingSheet)
        attempt(pending)
        XCTAssertFalse(sheets.canPresentPaymentRequest)
    }

    func testATappedAlertOpensItsRequestAlsoWhileTheFileOfTheSentRequestsIsDamaged() async throws {
        let pending = try tapped(received(1).id)
        host.incoming = [received(2), received(1)]
        damageTheFileOfTheSentRequests()

        await open(pending)

        XCTAssertNil(pending.tap)
        XCTAssertTrue(model.isOpening(received(1).id))
    }

    func testATappedAlertOpensItsRequestAlsoWhileTheSubscriptionsCantBeRead() async throws {
        let pending = try tapped(received(1).id)
        host.incoming = [received(2), received(1)]
        host.periodsFailure = WalletError.RetryLater(failure: PaykitFakeFailure(code: "busy"))
        host.subscriptionsFailure = host.periodsFailure

        await open(pending)

        XCTAssertNil(pending.tap)
        XCTAssertTrue(model.isOpening(received(1).id))
    }

    func testATappedAlertOpensItsRequestBeforeTheSubscriptionsAreRead() async throws {
        host.incoming = [received(2), received(1)]
        await model.load()
        let pending = try tapped(received(1).id)
        var wasOpen = false
        host.beforePeriods = { [unowned self] in
            wasOpen = pending.tap == nil && model.isOpening(received(1).id)
            host.refusal = .recordsNotListed
        }

        await open(pending)

        XCTAssertTrue(wasOpen)
        XCTAssertTrue(model.isOpening(received(1).id), "Also where they aren't all listed")
    }

    /// What was listed before the tap says nothing of the request, nor does a list that isn't complete.
    func testATapWaitsForAReadThatTellsOfItsRequest() async throws {
        host.incoming = [received(1)]
        await model.load()
        let cases: [(name: String, change: () -> Void)] = [
            ("not read", { [self] in host.failure = WalletError.RetryLater(failure: PaykitFakeFailure(code: "busy")) }),
            ("not complete", { [self] in host.refusal = .recordsNotListed }),
            ("missing for now", { [self] in (host.incoming, host.isOneTimeWhole) = ([], false) }),
            ("as read before", { [self] in (host.incoming, host.isOneTimeWhole) = ([received(1).unread(since: nil)], false) }),
        ]
        for (name, change) in cases {
            let pending = try tapped(received(1).id)
            change()
            for _ in 1 ... 3 {
                await open(pending)
                XCTAssertEqual(host.readsSinceForgotten, 1, "It asks the wallet anew")
                XCTAssertNotNil(pending.tap, name)
                XCTAssertNil(model.opening, name)
            }
            (host.failure, host.refusal, host.incoming, host.isOneTimeWhole) = (nil, nil, [received(1)], true)
            await open(pending)
            XCTAssertNil(pending.tap, name)
            XCTAssertTrue(model.isOpening(received(1).id), name)
            model.endOpening(model.opening?.id)
        }
    }

    func testATapWhoseRequestCantBeReadIsLetGoAfterAWhile() async throws {
        // Long enough for the three reads on a slow machine too.
        let pending = try tapped(received(1).id, readLimit: .seconds(2))
        host.incoming = [received(1)]
        host.failure = WalletError.RetryLater(failure: PaykitFakeFailure(code: "busy"))
        var letGo = 0
        // Longer than the limit, which hasn't begun yet.
        try await Task.sleep(for: .milliseconds(2500))
        let firstRead = ContinuousClock.now
        for _ in 1 ... 3 {
            XCTAssertNotNil(pending.tap, "Its time begins with the first read")
            await model.openNotified(
                of: pending, canOpen: { true }, onEnded: { _ in XCTFail("It isn't told") },
                onLetGo: {
                    XCTAssertNil(pending.tap, "Others may open")
                    letGo += 1
                }
            )
        }
        let reading = ContinuousClock.now - firstRead
        await eventually("the tap is let go") { pending.tap == nil }
        // A time begun at a later read would end this much after the first one.
        try await Task.sleep(for: reading + .milliseconds(300))
        XCTAssertEqual(letGo, 1)
        XCTAssertNil(model.opening)
    }

    func testOldNotificationOpensNoOtherRequestAndTellsWhyItsOwnCantBePaid() async throws {
        var waiting = received(1)
        waiting.awaitsAutomaticPayment = true
        let cases: [(request: PaykitIncomingRequest?, obstacle: PaymentRequestObstacle)] = [
            (nil, .unavailable), (received(1, status: .cancelled), .unavailable), (received(1, status: .blocked), .unavailable),
            (received(1, status: .paid), .alreadyPaid), (received(1, status: .beingPaidHere), .beingPaid), (waiting, .beingPaid),
            (received(1).shownBeingPaidAutomatically(), .beingPaid), (received(1, status: .mayBePaid), .mayBePaid),
            (received(1, status: .held), .mayBePaid),
            (received(1, status: .expired), .expired), (received(1, expiresIn: -1), .expired),
        ]
        for (request, obstacle) in cases {
            let pending = try tapped(received(1).id)
            host.incoming = [received(2)] + (request.map { [$0] } ?? [])
            var told = [PaymentRequestObstacle]()
            await open(pending, onEnded: {
                XCTAssertNil(pending.tap)
                told.append($0)
            })
            XCTAssertEqual(told, [obstacle], "\(String(describing: request?.status))")
            XCTAssertNil(pending.tap)
            XCTAssertNil(model.opening)
        }
    }

    /// A Spending-only request above the balance shows a read-only review, which its cancellation or expiry closes.
    func testACanceledOrExpiredRequestClosesItsUnfundedReviewWithOneNotice() async {
        // Far off, as the review itself reads the device's clock.
        let lifetime: TimeInterval = 10 * 365 * 86400
        restoreSharedCallbacks()
        let wallet = WalletViewModel()
        for (isCanceled, obstacle) in [(true, PaymentRequestObstacle.unavailable), (false, .expired)] {
            date = start
            let open = received(1, expiresIn: lifetime)
            host.incoming = [open]
            let model = PaymentRequestsModel(host: host, checks: checks, now: { [unowned self] in date })
            await model.load()
            let sheets = SheetViewModel(
                allowsWalletWork: { true }, paykitStores: PaykitStoreBackups(directory: FileManager.default.temporaryDirectory),
                automaticPayments: PaykitAutomaticPayments(wallet: { nil }, isEnabled: { false })
            )
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            model.open(open)
            let preparation = PaymentRequestPreparation(request: open, identity: "payer", openingId: model.opening?.id)
            sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation))
            defer { sheets.hideSheetIfActive(.send) }
            let context = ContactPaymentContext(publicKey: open.payee, incomingPaymentRequest: open, destinations: [PaykitDestination(
                appId: Data([4]), endpoint: "btc-regtest-p2wpkh", payload: "bcrt1qrequest", payloadHash: Data([5]),
                amount: PaykitBitcoin.amount(sats: 1500)
            )])
            XCTAssertNil(preparation.claimSend(for: context, app: app))
            XCTAssertTrue(preparation.showUnfundedRequest(.onchain, identity: "payer", app: app, sheets: sheets))
            func notice() -> (identity: String, obstacle: PaymentRequestObstacle)? {
                AppScene.noticeClosingUnfundedReview(
                    preparation, identity: "payer", app: app, sheets: sheets, paymentRequests: model, now: date
                )
            }
            XCTAssertNil(notice(), "Still open, canceled: \(isCanceled)")

            if isCanceled {
                host.incoming = [received(1, status: .cancelled, expiresIn: lifetime)]
            } else {
                date = start.addingTimeInterval(lifetime + 1)
            }
            await model.load()
            XCTAssertEqual(model.expired, isCanceled ? [] : [open.id])

            XCTAssertTrue(model.isOpening(open.id))
            var current: PaymentRequestPreparation? = preparation
            var notices = [PaymentRequestObstacle]()
            AppScene.endPaymentRequestPreparation(
                preparation, current: Binding(get: { current }, set: { current = $0 }), app: app, wallet: wallet,
                speed: .normal, sheets: sheets, paymentRequests: model, invalidatedFor: "payer", now: date
            ) { notice in
                XCTAssertEqual(notice.identity, "payer")
                notices.append(notice.obstacle)
            }
            XCTAssertEqual(notices, [obstacle])
            XCTAssertNil(preparation.request)
            XCTAssertNil(preparation.unfundedSource)
            XCTAssertNil(notice())
            XCTAssertNil(model.opening)
            XCTAssertNil(sheets.activeSheetConfiguration)
            XCTAssertNil(current)
            XCTAssertNil(app.contactPaymentContext)
            XCTAssertEqual(model.expired, [], "The expiry notice leaves out what the closed review told")
        }
    }

    func testTheListsSplitWhatWaitsFromWhatEndedNewestFirst() async {
        let (older, newer, paid) = (sent(200), sent(100), sent(50, status: .paid))
        host.sent = [older, paid, newer]
        host.incoming = [received(1, age: 150), received(2, age: 60, status: .cancelled), received(3, age: 250, status: .beingPaidHere)]

        await model.load()

        XCTAssertEqual(model.pending.map(\.id), [.incoming(received(1).id)], "Only what the user can answer rings the bell")
        XCTAssertEqual(
            model.active.map(\.id),
            [.sent(newer.id), .incoming(received(1).id), .sent(older.id), .incoming(received(3).id)]
        )
        XCTAssertEqual(model.history.map(\.id), [.sent(paid.id), .incoming(received(2).id)])
    }

    func testAWalletThatStandsStillListsItsRequestsButPaysNone() async {
        host.incoming = [received(1)]
        isWalletPaused = true

        await model.load()

        XCTAssertEqual(model.active.map(\.id), [.incoming(received(1).id)])
        XCTAssertEqual(model.pending.map(\.id), [])
        XCTAssertNil(model.active.first.flatMap(model.actionable))
        XCTAssertEqual(model.obstacle(toPaying: received(1).id), .walletPaused)

        isWalletPaused = false
        XCTAssertEqual(model.pending.map(\.id), [.incoming(received(1).id)])
        XCTAssertNil(model.obstacle(toPaying: received(1).id))
    }

    func testTheListsStayAsReadWhileTheWalletIsClosedForTheBackground() async {
        host.sent = [sent(200)]
        host.incoming = [received(1)]
        await model.load()
        let shown = model.active.map(\.id)

        for failure in [PaykitRequestsError.walletUnavailable, WalletError.Closed] as [Error] {
            host.failure = failure
            host.isWalletAway = true
            let isRead = await model.load()
            XCTAssertFalse(isRead, "A reminder's payment doesn't open from an old list")
            XCTAssertEqual(model.active.map(\.id), shown)
        }

        host.isWalletAway = false
        await model.load()
        XCTAssertEqual(model.active.map(\.id), [], "After a sign-out nothing shows")
    }

    func testListsNeverReadStayUnreadWhileTheWalletIsClosedForTheBackground() async {
        host.failure = PaykitRequestsError.walletUnavailable
        host.isWalletAway = true

        await model.load()

        XCTAssertFalse(model.hasLoaded, "Empty lists would say that there is nothing")
    }

    func testTheListsLoadUntilTheWalletHasReadWhatItHolds() async {
        host.incoming = [received(1)]
        host.sent = [sent(200)]
        await model.load()
        XCTAssertTrue(model.hasLoaded)
        XCTAssertEqual(model.pending.count, 1)

        // As when the wallet is taken back from another phone: closed, then open with nothing read yet.
        walletStarts.begin()
        host.failure = PaykitRequestsError.walletUnavailable
        await model.load()
        XCTAssertFalse(model.hasLoaded, "The wallet is still to open")
        host.failure = nil
        host.refusal = .recordsNotListed
        (host.incoming, host.sent) = ([], [])
        await model.load()
        await endStart()
        XCTAssertFalse(model.hasLoaded, "Empty lists would say that there is nothing")
        XCTAssertEqual(model.active.map(\.id), [], "What was listed before may be paid by now, as with the other phone")
        XCTAssertEqual(model.obstacle(toPaying: received(1).id), .unavailable)

        host.refusal = nil
        host.incoming = [received(1, status: .paid)]
        await model.load()
        XCTAssertTrue(model.hasLoaded)
        XCTAssertEqual(model.pending.map(\.id), [])
        XCTAssertEqual(model.history.map(\.id), [.incoming(received(1).id)])

        host.failure = WalletError.RetryLater(failure: PaykitFakeFailure(code: "busy"))
        await model.load()
        XCTAssertTrue(model.hasLoaded, "What the load before told stays")
    }

    func testAListWhoseFirstReadFailsGoesOnLoading() async {
        for refusal in [nil, PaykitRequestsError.recordsNotListed] {
            let model = PaymentRequestsModel(host: host, checks: checks, walletStarts: walletStarts)
            host.refusal = refusal
            if refusal != nil {
                await model.load()
            }
            host.failure = CocoaError(.fileReadUnknown)
            await model.load()
            XCTAssertFalse(model.hasLoaded, "Empty lists would say that there is nothing")
            XCTAssertTrue(model.isIncomplete)

            (host.failure, host.refusal) = (nil, nil)
            await model.load()
            XCTAssertTrue(model.hasLoaded)
        }
    }

    func testWhatCanBeReadShowsWhileTheRequestsCant() async throws {
        try listRenewing()
        let period = try XCTUnwrap(host.incoming.first)
        host.incoming.append(received(1))
        host.sent = [sent(200)]
        host.legacy = [LegacyPaykitPayment(id: "paid", contact: "pubkyold", amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)]
        let others = [PaymentRequestEntry.ID.sent(host.sent[0].id), .incoming(period.id), .legacy("paid")]
        host.oneTimeFailure = CocoaError(.fileReadUnknown)

        await model.load()
        XCTAssertEqual((model.active + model.history).map(\.id), others)
        XCTAssertFalse(model.hasLoaded)

        host.oneTimeFailure = nil
        await model.load()
        let all = [.incoming(received(1).id)] + others
        XCTAssertEqual((model.active + model.history).map(\.id), all)
        XCTAssertTrue(model.hasLoaded)

        host.oneTimeFailure = CocoaError(.fileReadUnknown)
        await model.load()
        XCTAssertEqual((model.active + model.history).map(\.id), all, "What was read before stays")
    }

    func testAFailedReadStillShowsWhatTheImportFrom32BroughtAndThatItIsOver() async {
        var progress = LegacyPaykitImport.Progress.due
        let model = PaymentRequestsModel(host: host, checks: checks, legacyImport: { progress })
        await model.load()
        XCTAssertEqual(model.legacyImport, .due)

        progress = .over
        host.legacy = [LegacyPaykitPayment(id: "paid", contact: "pubkyold", amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)]
        host.failure = WalletError.RetryLater(failure: PaykitFakeFailure(code: "busy"))
        await model.load()
        XCTAssertEqual(model.legacyImport, .over)
        XCTAssertEqual(model.history.map(\.id), [.legacy("paid")])

        host.legacyFailure = host.failure
        for failure in [host.failure, nil] {
            host.failure = failure
            await model.load()
            XCTAssertEqual(model.history.map(\.id), [.legacy("paid")], "They can't be read now")
        }

        (host.failure, host.legacyFailure) = (host.legacyFailure, nil)
        let paid = host.legacy
        host.legacy = nil
        await model.load()
        XCTAssertEqual(model.legacyImport, .due, "They are hidden")
        XCTAssertTrue(model.history.isEmpty)

        host.legacy = paid
        await model.load()
        XCTAssertEqual(model.history.map(\.id), [.legacy("paid")])
        host.legacy = []
        await model.load()
        XCTAssertEqual(model.legacyImport, .over)
        XCTAssertTrue(model.history.isEmpty, "The user blocked the contact")
    }

    /// "No payment history" would be wrong while nobody knows.
    func testPaymentsOf32CountAsToComeUntilTheyWereRead() async {
        host.legacyFailure = CocoaError(.fileReadUnknown)
        for failure in [nil, CocoaError(.fileReadUnknown)] as [Error?] {
            host.failure = failure
            await model.load()
            XCTAssertEqual(model.legacyImport, .due)
        }

        (host.failure, host.legacyFailure) = (nil, nil)
        await model.load()
        XCTAssertEqual(model.legacyImport, .over)

        host.legacyFailure = CocoaError(.fileReadUnknown)
        await model.load()
        XCTAssertEqual(model.legacyImport, .over, "There were none")
    }

    /// As by a sign-out, after which no other load may come.
    func testAWalletThatClosesWhileThePaymentsOf32AreReadEmptiesTheList() async {
        let old = [LegacyPaykitPayment(id: "paid", contact: "pubkyold", amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)]
        host.incoming = [received(2, status: .paid)]
        for requestsFailure in [nil, WalletError.RetryLater(failure: PaykitFakeFailure(code: "busy"))] as [Error?] {
            for closed in [PaykitRequestsError.walletUnavailable, WalletError.Closed] as [Error] {
                (host.isWalletAway, host.failure, host.legacyFailure, host.legacy) = (false, nil, nil, old)
                await model.load()
                XCTAssertEqual(model.history.count, 2)

                (host.isWalletAway, host.failure, host.legacyFailure) = (true, requestsFailure, closed)
                await model.load()
                XCTAssertEqual(model.history.count, 2, "It is only away in the background")

                host.isWalletAway = false
                await model.load()
                XCTAssertTrue(model.history.isEmpty, "\(closed), \(String(describing: requestsFailure))")
                XCTAssertTrue(model.lacksWallet)
                XCTAssertEqual(model.legacyImport, .over)
            }
        }
    }

    func testALoadForAnotherIdentityBeginsWithoutTheRowsBefore() async {
        (host.identity, host.incoming) = (Data([1]), [received(1, status: .paid)])
        host.legacy = [LegacyPaykitPayment(id: "old", contact: "pubkyold", amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)]
        await model.load()
        XCTAssertEqual(model.history.count, 2)

        // Another load has read the first one's requests as the next one's begins, and ends after that.
        host.beforePeriods = { [unowned self] in
            host.beforePeriods = nil
            (host.identity, host.incoming) = (Data([2]), [received(2, status: .paid)])
            host.legacyFailure = CocoaError(.fileReadUnknown)
            await model.load()
        }
        await model.load()

        XCTAssertEqual(model.history.map(\.id), [.incoming(received(2).id)])
        XCTAssertEqual(model.legacyImport, .due, "Its own were never read")
    }

    /// Until the first read of the feed nobody knows whom the user blocked.
    func testPaymentsOf32ThatAreStillHiddenCountAsToCome() async {
        var progress = LegacyPaykitImport.Progress.over
        let model = PaymentRequestsModel(host: host, checks: checks, legacyImport: { progress })
        (host.hidesOld, host.legacy) = (true, nil)
        await model.load()
        XCTAssertEqual(model.legacyImport, .due)
        XCTAssertTrue(model.history.isEmpty)

        progress = .unreached
        await model.load()
        XCTAssertEqual(model.legacyImport, .unreached)

        progress = .over
        host.legacy = []
        await model.load()
        XCTAssertEqual(model.legacyImport, .over, "There are none")
    }

    /// As after a restore without a connection.
    func testWhatAWalletThatHasntReadAllHoldsShowsAtOnceAndEndsNothing() async {
        host.refusal = .recordsNotListed
        let overdue = received(1, expiresIn: -1)
        host.incoming = [overdue.shownBehind(), received(2, status: .paid)]
        host.sent = [sent(200)]

        var isRead = await model.load()

        XCTAssertFalse(isRead, "A reminder's payment doesn't open from it")
        XCTAssertFalse(model.hasLoaded)
        XCTAssertEqual(model.pending.map(\.id), [.incoming(overdue.id)])
        XCTAssertEqual(model.active.map(\.id), [.incoming(overdue.id), .sent(host.sent[0].id)])
        XCTAssertEqual(model.history.map(\.id), [.incoming(received(2).id)])
        XCTAssertNil(model.obstacle(toPaying: overdue.id), "Paykit answers the tap")
        XCTAssertFalse(model.isOver(received(3).id), "Nothing says that the wallet doesn't have it")

        host.refusal = nil
        host.incoming = [overdue, received(2, status: .paid), received(3)]
        isRead = await model.load()

        XCTAssertTrue(isRead)
        XCTAssertTrue(model.hasLoaded)
        XCTAssertEqual(model.pending.map(\.id), [.incoming(received(3).id)])
        XCTAssertEqual(Set(model.history.map(\.id)), [.incoming(overdue.id), .incoming(received(2).id)])
        XCTAssertEqual(model.expirations, 0, "It expired before the restore")
        XCTAssertTrue(model.isOver(received(4).id))
    }

    /// As for a moment after the wallet's certificate was renewed.
    func testTheLastCompleteListStaysWhileTheWalletReadsAllAgain() async throws {
        date = start.addingTimeInterval(1)
        try listRenewing()
        host.incoming.append(received(1))
        await model.load()
        let shown = model.active.map(\.id)
        XCTAssertEqual(shown.count, 2)

        host.refusal = .recordsNotListed
        for incoming in [[], [received(1).shownBehind()]] {
            host.incoming = incoming
            let isRead = await model.load()
            XCTAssertFalse(isRead)
            XCTAssertEqual(model.active.map(\.id), shown, "No payment that is due goes and comes back")
        }
    }

    /// As when the wallet missed news while the phone was offline: a record still to come can say that it was paid.
    func testWhatIsOpenDoesntExpireFromAnIncompleteListToTheNextCompleteOne() async {
        let id = received(1).id
        // The subscription's payment expired in each case.
        let ends: [(listed: OneTimeRequestStatus, shown: PaykitIncomingRequest.Status, expirations: Int)] = [
            (.paid, .paid, 1), (.expired, .expired, 2), (.open, .expired, 2),
        ]
        for end in ends {
            let host = FakeHost()
            let model = PaymentRequestsModel(
                host: host, checks: checks, isWalletPaused: { false }, walletStarts: walletStarts, now: { [unowned self] in date }
            )
            date = start.addingTimeInterval(1)
            // One a contact asked for, and the renewed payment of a subscription.
            let periods = PaykitIncomingRequest.requests(subscription(periodDeadlineS: 60), payee: "pubkypayee", payments: [], now: date)
                .filter(\.isPayable)
            XCTAssertEqual(periods.count, 1)
            host.incoming = periods + [received(1, expiresIn: 60)]
            await model.load()
            host.refusal = .recordsNotListed
            await model.load()

            date = start.addingTimeInterval(61)
            host.paymentsNeverMade = [id]
            await model.loadForRetry(of: id)

            XCTAssertEqual(model.incoming.map(\.status), [.payable, .payable], "\(end)")
            XCTAssertEqual(model.pending.count, 2, "The bell still tells of them: \(end)")
            XCTAssertTrue(model.isOver(id), "Its open review closes, as nobody can pay it any more: \(end)")
            XCTAssertNil(model.obstacle(toPaying: id), "Paykit answers the tap: \(end)")
            XCTAssertEqual(model.expirations, 0, "\(end)")

            host.refusal = nil
            host.incoming = periods + [received(1, status: end.listed, expiresIn: 60)]
            await model.load()

            XCTAssertEqual(model.incoming.map(\.status), [.expired, end.shown], "\(end)")
            XCTAssertEqual(model.expirations, end.expirations, "What expired is told now: \(end)")
            await model.load()
            XCTAssertEqual(model.expirations, end.expirations, "And only once: \(end)")
        }
    }

    /// As when the deadline passed offline, where the list stays complete.
    func testWhatExpiredBeforeAnIncompleteListStaysSoUntilTheNextCompleteOne() async {
        host.incoming = [received(1, expiresIn: 60)]
        await model.load()
        date = start.addingTimeInterval(60)
        host.paymentsNeverMade = [received(1).id]
        await model.loadForRetry(of: received(1).id)
        XCTAssertEqual(model.incoming.map(\.status), [.expired])

        host.refusal = .recordsNotListed
        await model.load()
        XCTAssertEqual(model.incoming.map(\.status), [.expired], "It doesn't open again")

        host.refusal = nil
        host.incoming = [received(1, status: .paid)]
        await model.load()
        XCTAssertEqual(model.incoming.map(\.status), [.paid])
        XCTAssertEqual(model.expirations, 1)
    }

    func testASentRequestDoesntExpireFromAnIncompleteListToTheNextCompleteOne() async {
        func order(expiresIn seconds: TimeInterval) -> PaykitSentRequest {
            PaykitSentRequest(
                id: UUID(), payer: "pubkypayer", sats: 1000, note: "", createdAt: start, expiresAt: start.addingTimeInterval(seconds),
                invoice: nil, address: "bcrt1qrequest", status: .requested
            )
        }
        let later = start.addingTimeInterval(60)
        func shown() -> [PaykitSentRequest.Status] {
            model.sent.map { $0.shownStatus(at: later) }
        }
        host.sent = [order(expiresIn: 60), order(expiresIn: -1)]

        // As after a restore. The host tells of those that were over by then.
        host.refusal = .recordsNotListed
        await model.load()
        XCTAssertEqual(shown(), [.requested, .expired])

        host.refusal = nil
        await model.load()
        XCTAssertEqual(shown(), [.requested, .expired], "It wasn't read since its deadline")

        date = later
        host.refusal = .recordsNotListed
        await model.load()
        XCTAssertEqual(shown(), [.requested, .expired], "What was over before stays so")

        host.refusal = nil
        await model.load()
        XCTAssertEqual(shown(), [.expired, .expired])
    }

    /// Its record may say that it was paid, which only the host looks for.
    func testASentRequestExpiresByTheReadThatFollowsItsDeadline() async throws {
        let (deadline, ahead) = (start.addingTimeInterval(0.2), start.addingTimeInterval(3600))
        // The clock can also be put right during the load.
        for (began, ended) in [(start, start), (start, deadline), (ahead, start), (ahead, deadline)] {
            date = began
            host.sent = [PaykitSentRequest(
                id: UUID(), payer: "pubkypayer", sats: 1000, note: "", createdAt: start, expiresAt: deadline, invoice: nil,
                address: "bcrt1qrequest", status: .requested
            )]
            // Where the deadline passes during the read, the next read follows at once, and `load` ends with it. It is held until
            // the list was looked at.
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            var isNextReadHeld = false
            host.whileReading = { [unowned self] in
                host.whileReading = nil
                date = ended
                if ended == deadline {
                    host.whileReading = {
                        isNextReadHeld = true
                        for await _ in gate.stream {}
                    }
                }
            }
            func shown() -> [PaykitSentRequest.Status] {
                model.sent.map { $0.shownStatus(at: deadline) }
            }

            let loading = Task { await model.load() }
            if ended < deadline {
                _ = await loading.value
            } else {
                try await waits { isNextReadHeld }
            }
            date = deadline
            XCTAssertEqual(shown(), [.requested], "\(began) to \(ended)")
            gate.continuation.finish()
            _ = await loading.value
            try await waits { shown() == [.expired] }

            let reads = host.reads
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(host.reads, reads, "Nothing is left to read again for")
        }
    }

    func testASentRequestExpiresAlsoWhileTheReceivedOnesCantBeRead() async throws {
        let deadline = start.addingTimeInterval(0.2)
        host.sent = [PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 1000, note: "", createdAt: start, expiresAt: deadline, invoice: nil,
            address: "bcrt1qrequest", status: .requested
        )]
        host.oneTimeFailure = CocoaError(.fileReadUnknown)
        await model.load()
        XCTAssertEqual(model.sent.map { $0.shownStatus(at: deadline) }, [.requested])

        date = deadline
        try await waits { model.sent.map { $0.shownStatus(at: deadline) } == [.expired] }
    }

    func testTheListIsReadOnceAsARequestExpiresWhileTheirFileIsDamaged() async throws {
        model = PaymentRequestsModel(host: host, checks: checks, retryDelay: 0.05, now: { [unowned self] in date })
        host.sent = [PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 1000, note: "", createdAt: start, expiresAt: start.addingTimeInterval(0.2), invoice: nil,
            address: "bcrt1qrequest", status: .requested
        )]
        await model.load()
        host.sentFailure = Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged"))
        date = start.addingTimeInterval(1)
        try await waits { host.reads == 2 }

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(host.reads, 2, "No later read gets over that")
        XCTAssertEqual(model.sent.map(\.id), host.sent.map(\.id), "What was read before stays")
    }

    func testARenewalIsListedByItselfAfterARequestExpiredWhileTheirFileIsDamaged() async throws {
        try listRenewing()
        host.sent = [PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 1000, note: "", createdAt: start, expiresAt: start.addingTimeInterval(0.1), invoice: nil,
            address: "bcrt1qrequest", status: .requested
        )]
        await model.load()
        host.sentFailure = Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged"))
        date = start.addingTimeInterval(0.15)
        try await waits { host.reads >= 2 }

        date = start.addingTimeInterval(1)
        try listRenewing()
        try await waits { model.pending.contains { $0.actionable?.period?.startsAt == renewal } }

        let reads = host.reads
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(host.reads, reads, "The next renewal is a day away")
    }

    private func damageTheFileOfTheSentRequests() {
        let damaged = Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged"))
        host.sentFailure = damaged
        host.subscriptionsFailure = damaged
    }

    func testARenewalIsListedByItselfAlsoWhenTheFileOfTheSentRequestsWasDamagedAllAlong() async throws {
        date = start
        damageTheFileOfTheSentRequests()
        try listRenewing()
        await model.load()
        XCTAssertEqual(model.subscriptions, host.subscribed)

        date = start.addingTimeInterval(1)
        try listRenewing()
        try await waits { model.pending.contains { $0.actionable?.period?.startsAt == renewal } }
    }

    func testNoneOfTheSubscriptionsReadBeforeShowsOnceAnotherIdentitySignedIn() async throws {
        host.identity = Data([1])
        try listRenewing()
        await model.load()
        XCTAssertEqual(model.subscriptionsOfIdentity, host.subscribed)

        for identity in [Data([2]), nil] {
            host.identity = identity
            XCTAssertEqual(model.subscriptionsOfIdentity, [], "\(String(describing: identity))")
        }
    }

    /// The clock said what had expired.
    func testNoneOfTheSubscriptionsReadWithTheClockAheadShowsOnceItWasPutRight() async throws {
        date = start.addingTimeInterval(3600)
        try listRenewing()
        await model.load()
        XCTAssertEqual(model.subscriptionsOfIdentity, host.subscribed)

        date = start
        XCTAssertEqual(model.subscriptionsOfIdentity, [])
        host.subscriptionsFailure = CocoaError(.fileReadUnknown)
        await model.load()
        XCTAssertTrue(model.hasLoaded)
        XCTAssertEqual(model.subscriptionsOfIdentity, [], "Only the payments were read since")
        host.subscriptionsFailure = nil
        await model.load()
        XCTAssertEqual(model.subscriptionsOfIdentity, host.subscribed)
    }

    func testTheLoadingOfOlderPaymentsEndsAlsoWhileTheFileOfTheSentRequestsIsDamaged() async throws {
        model = PaymentRequestsModel(host: host, checks: checks, retryDelay: 0.05, now: { [unowned self] in date })
        host.isLoadingHistory = true
        await model.load()
        XCTAssertTrue(model.isHistoryLoading)

        host.sentFailure = Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged"))
        await model.load()
        XCTAssertTrue(model.isHistoryLoading, "They are still to come")

        host.isLoadingHistory = false
        host.historyFailure = CocoaError(.fileReadUnknown)
        await model.load()
        XCTAssertTrue(model.isHistoryLoading, "Nothing says that they came")
        host.historyFailure = nil
        try await waits { !model.isHistoryLoading }

        let reads = host.reads
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(host.reads, reads, "No later read gets over the damaged file")
    }

    /// It lists nothing more here, so nothing is awaited.
    func testTheLoadingEndsInAWalletAnotherPhoneGoesOnWith() async {
        host.refusal = .walletPaused
        await model.load()
        XCTAssertTrue(model.hasLoaded)

        host.incoming = [received(1)]
        await model.load()
        XCTAssertEqual(model.active.map(\.id), [.incoming(received(1).id)])
    }

    /// As after a restore: "nothing here" would be wrong, while a list that shows something needs no word about the rest.
    func testAnEmptyListLoadsWhileOlderPaymentsAreStillToCome() async {
        host.isLoadingHistory = true
        await model.load()
        XCTAssertTrue(model.hasLoaded)
        XCTAssertTrue(model.isHistoryLoading)

        host.sent = [sent(200)]
        await model.load()
        XCTAssertFalse(model.isHistoryLoading)

        host.sent = []
        host.isLoadingHistory = false
        await model.load()
        XCTAssertFalse(model.isHistoryLoading, "There is nothing")
    }

    /// As after a sign-out, from which on nothing loads them.
    func testAnEmptyListAwaitsNoOlderPaymentsOnceItsWalletIsClosed() async {
        host.isLoadingHistory = true
        await model.load()
        XCTAssertTrue(model.isHistoryLoading)

        host.failure = PaykitRequestsError.walletUnavailable
        await model.load()
        XCTAssertTrue(model.hasLoaded)
        XCTAssertFalse(model.isHistoryLoading)
    }

    func testAnIncompleteListShowsThePaymentsOf32AndKeepsWhatIsOpen() async {
        let model = PaymentRequestsModel(host: host, checks: checks, walletStarts: walletStarts, legacyImport: { .over })
        host.sent = [PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 1000, note: "", createdAt: Date(), expiresAt: Date().addingTimeInterval(60),
            invoice: nil, address: "bcrt1qrequest", status: .requested
        )]
        await model.load()

        host.refusal = .recordsNotListed
        host.legacy = [LegacyPaykitPayment(id: "paid", contact: "pubkyold", amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)]
        await model.load()
        XCTAssertEqual(model.history.map(\.id), [.legacy("paid")])
        (host.refusal, host.failure) = (nil, WalletError.RetryLater(failure: PaykitFakeFailure(code: "busy")))
        await model.load()

        XCTAssertEqual(model.history.map(\.id), [.legacy("paid")])
        XCTAssertEqual(model.sent.map { $0.shownStatus(at: Date().addingTimeInterval(120)) }, [.requested], "Its record may say more")
    }

    func testAWalletThatDidntOpenLeavesTheListsEmpty() async {
        walletStarts.begin()
        host.failure = PaykitRequestsError.walletUnavailable
        await model.load()

        await endStart()

        XCTAssertTrue(model.hasLoaded)
    }

    private func endStart() async {
        walletStarts.end()
        let ended = expectation(description: "The start ended")
        RunLoop.main.perform { ended.fulfill() }
        await fulfillment(of: [ended], timeout: 2)
    }

    func testAReceivedRequestSaysWhenItWasMadeAndWhyItWasStopped() {
        func received(at createdAtMs: UInt64, _ reason: String?) -> PaymentRequestEntry {
            .incoming(PaykitIncomingRequest(
                OneTimeRequest(
                    id: RequestId(payee: Data([7]), requestHash: Data([1])), record: Data([1]), amount: PaykitBitcoin.amount(sats: 1500),
                    paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, createdAtMs: createdAtMs, status: .cancelled,
                    stopReason: reason, held: nil, manualOnly: true, divergent: false, receipt: nil
                ),
                payee: "pubkypayee"
            ), needsCheck: false)
        }
        XCTAssertEqual(received(at: 1_800_000_000_500, nil).createdAt, Date(timeIntervalSince1970: 1_800_000_000.5))
        // The other side's words: on one line, no longer than a note, and nothing when they say nothing.
        let reasons: [(String?, String?)] = [
            ("Sold out", "Sold out"), ("Sold\nout\u{0007}", "Sold out"), (String(repeating: "a", count: 300), String(repeating: "a", count: 256)),
            (" \n", nil), ("", nil), (nil, nil),
        ]
        for (given, shown) in reasons {
            XCTAssertEqual(received(at: 1, given).stopReason, shown)
        }
        // The other side's clock can say anything.
        for date in [received(at: 0, nil).createdAt, received(at: .max, nil).createdAt] {
            XCTAssertFalse(DateFormatterHelpers.getActivityGroupHeader(for: date ?? Date()).isEmpty)
        }
    }

    func testPaymentsOf32AreInTheHistoryByDateAndNothingOfThemCanBePaid() async {
        func payment(_ id: String, age: TimeInterval, _ kind: LegacyPaykitPayment.Kind, note: String = "") -> LegacyPaykitPayment {
            LegacyPaykitPayment(
                id: id, contact: "pubkyold", amount: Amount(asset: "usd", value: "12.34"),
                at: Int64(start.addingTimeInterval(-age).timeIntervalSince1970 * 1000), kind: kind, note: note,
                isAutoPaid: !note.isEmpty
            )
        }
        let ended = received(2, age: 60, status: .cancelled)
        host.incoming = [ended]
        host.legacy = [
            payment("received", age: 300, .received),
            payment("paid", age: 50, .paid, note: "Coffee club"),
            payment("pending", age: 100, .pending),
        ]

        await model.load()

        XCTAssertEqual(model.history.map(\.id), [.legacy("paid"), .incoming(ended.id), .legacy("pending"), .legacy("received")])
        XCTAssertTrue(model.active.isEmpty && model.pending.isEmpty, "Nothing of it waits on anyone")
        let old = [model.history[0], model.history[2], model.history[3]]
        XCTAssertEqual(old.map(\.paymentDirection), [.incoming, nil, .outgoing])
        XCTAssertEqual(old.map(\.amountStatus), [nil, t("wallet__payment_request_status_pending"), nil])
        XCTAssertEqual(old.map(\.isAutoPaid), [true, false, false])
        XCTAssertTrue(old.allSatisfy { $0.actionable == nil && !$0.canPay })
        XCTAssertEqual(old[0].counterparty, "pubkyold")
        XCTAssertEqual(old[0].amount, Amount(asset: "usd", value: "12.34"))
        XCTAssertEqual(old[0].createdAt, start.addingTimeInterval(-50))
        XCTAssertEqual(old.map(\.note), ["Coffee club", "", ""])
        XCTAssertNotNil(model.entry(old[0].id), "Its details open")
    }

    func testMovementShowsOnlyOnceAPaymentWasMade() {
        XCTAssertNil(PaymentRequestEntry.incoming(received(1), needsCheck: false).paymentDirection)
        XCTAssertEqual(PaymentRequestEntry.incoming(received(1, status: .paid), needsCheck: false).paymentDirection, .incoming)
        XCTAssertNil(PaymentRequestEntry.incoming(received(1, status: .paid), needsCheck: true).paymentDirection)
        XCTAssertNil(PaymentRequestEntry.sent(sent(0, status: .accepted)).paymentDirection)
        XCTAssertNil(PaymentRequestEntry.sent(sent(0, status: .proofReceived)).paymentDirection, "A proof alone is no payment")
        XCTAssertNotNil(PaymentRequestEntry.sent(sent(0, status: .proofReceived)).amountStatus)
        XCTAssertEqual(PaymentRequestEntry.sent(sent(0, status: .paid)).paymentDirection, .outgoing)
    }

    func testARowSaysOnlyOfASentRequestWithoutARecordThatItFailedToSend() {
        for (requestHash, key) in [
            (nil, "settings__support__title_unsuccess"),
            // Its delivery failed, but it may have reached the payer.
            (Data([5]), "wallet__payment_request_status_unavailable"),
        ] as [(Data?, String)] {
            var request = sent(0, status: .failed)
            request.requestHash = requestHash
            let failed = PaymentRequestEntry.sent(request)
            XCTAssertEqual(failed.amountStatus, t(key).localizedLowercase)
            XCTAssertEqual(failed.statusText, t(key))
        }
        for status in [.declined, .cancelled, .expired, .paid] as [PaykitSentRequest.Status] {
            XCTAssertNil(PaymentRequestEntry.sent(sent(0, status: status)).amountStatus, "\(status)")
        }
    }

    func testARequestThatExpiresWhileTheListIsOpenLeavesItByItself() async throws {
        host.incoming = [received(1, expiresIn: 0.2)]
        await model.load()
        XCTAssertEqual(model.pending.count, 1)
        XCTAssertEqual(model.expirations, 0)

        date = start.addingTimeInterval(1)
        for _ in 0 ..< 300 where model.expirations == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertEqual(model.history.count, 1)
        XCTAssertEqual(model.expired, [received(1).id])
        XCTAssertEqual(model.expirations, 1)
        await model.load()
        XCTAssertEqual(model.expirations, 1, "One request's expiry is told once")
    }

    func testARequestWhosePaymentWasNeverMadeExpiresByItselfWithoutALoad() async {
        let id = received(1).id
        for isTriedAgain in [true, false] {
            let host = FakeHost()
            host.incoming = [received(1, expiresIn: 0.2)]
            host.beingPaid = [id]
            date = start
            let model = PaymentRequestsModel(
                host: host, checks: checks, isWalletPaused: { false }, walletStarts: walletStarts, now: { [unowned self] in date }
            )
            let following = Task {
                if !isTriedAgain {
                    await model.follow()
                }
            }
            defer { following.cancel() }
            if isTriedAgain {
                await model.load()
            }
            await eventually("the request shows as being paid") { model.incoming.map(\.status) == [.beingPaid] }

            // The list can't be read any more, as while the wallet still waits for the server.
            host.failure = WalletError.Closed
            host.isWalletAway = true
            host.beingPaid = []
            host.paymentsNeverMade = [id]
            if isTriedAgain {
                await model.loadForRetry(of: id)
            } else {
                NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
            }
            await eventually("the request can be paid again") { model.pending.count == 1 }

            date = start.addingTimeInterval(1)
            await eventually("the request expired, tried again: \(isTriedAgain)") { model.incoming.map(\.status) == [.expired] }
            XCTAssertEqual(model.expired, [id])
        }
    }

    func testAReviewClosesOnceAnotherPaymentMayHavePaidItsRequest() async {
        let request = received(1)
        host.incoming = [request]
        await model.load()
        XCTAssertFalse(model.isOver(request.id))

        host.incoming = [received(1, status: .mayBePaid)]
        host.beingPaid = [request.id]
        await model.load()
        XCTAssertFalse(model.isOver(request.id), "Its own payment shows how it ended")
        host.beingPaid = []

        XCTAssertTrue(model.isOver(request.id))
    }

    /// Its record can't be read now and may say that it was paid, so the list doesn't call it expired.
    func testTheReviewOfAnUnreadRequestClosesAsExpiredAtItsDeadline() async {
        let request = received(1, expiresIn: 0.2)
        host.incoming = [request.notExpiring()]
        await model.load()
        XCTAssertFalse(model.isOver(request.id))
        XCTAssertEqual(model.pending.map(\.canPay), [true])

        date = start.addingTimeInterval(1)
        await eventually("nobody can pay it any more") { model.isOver(request.id) }

        XCTAssertEqual(model.obstacleClosingReview(of: request), .expired)
        XCTAssertEqual(model.active.map(\.id), [.incoming(request.id)], "The list waits for its record")
        XCTAssertEqual(model.pending.map(\.canPay), [false], "It can only be dismissed")
        XCTAssertEqual(model.expirations, 0)
    }

    func testAReviewWhosePaymentIsUnderWayAtTheDeadlineStaysUntilItsAnswer() async {
        func closes(isSubmitting: Bool) -> Bool {
            SendSheet.shouldDismissUnavailableRequest(
                root: .confirm, path: [], isSubmittingPayment: isSubmitting, isAvailable: !model.isOver(received(1).id)
            )
        }
        host.incoming = [received(1, expiresIn: 60).notExpiring()]
        await model.load()
        date = start.addingTimeInterval(61)
        await model.load()
        XCTAssertFalse(closes(isSubmitting: true), "Swiped, and Paykit doesn't have it yet")

        host.beingPaid = [received(1).id]
        await model.load()
        XCTAssertFalse(closes(isSubmitting: false), "Paykit is paying it")

        host.beingPaid = []
        host.paymentsNeverMade = [received(1).id]
        await model.loadForRetry(of: received(1).id)
        XCTAssertTrue(closes(isSubmitting: false), "Nothing was paid")
    }

    func testTheReviewOfASubscriptionsPaymentClosesByItsOwnDeadlineAlone() async throws {
        for deadlineS in [60, nil] as [UInt64?] {
            date = start.addingTimeInterval(1)
            let renewing = subscription(periodDeadlineS: deadlineS, proposalExpiresAt: start)
            let due = try XCTUnwrap(
                PaykitIncomingRequest.requests(renewing, payee: "pubkypayee", payments: [], now: date).first(where: \.isPayable)
            )
            host.incoming = [due.notExpiring()]
            await model.load()
            XCTAssertFalse(model.isOver(due.id), "The proposal's deadline says nothing of it: \(String(describing: deadlineS))")

            date = start.addingTimeInterval(61)
            await model.load()
            XCTAssertEqual(model.isOver(due.id), deadlineS != nil, "\(String(describing: deadlineS))")
        }
    }

    func testARequestThatLeftTheListIsOver() async {
        let request = received(1)
        XCTAssertFalse(model.isOver(request.id), "Nothing was read yet")
        host.incoming = [request]
        await model.load()
        XCTAssertFalse(model.isOver(request.id))

        host.incoming = []
        host.failure = CocoaError(.fileReadUnknown)
        await model.load()
        XCTAssertFalse(model.isOver(request.id), "A list that can't be read ends nothing")
        host.failure = PaykitRequestsError.walletUnavailable
        await model.load()
        XCTAssertFalse(model.isOver(request.id), "Nor does a wallet that closed")

        host.failure = nil
        await model.load()
        XCTAssertTrue(model.isOver(request.id))
    }

    /// A subscription renewed each day, next 0.2 seconds after `start`, whose first period is paid.
    private lazy var renewing = subscription()

    /// `renewing`, whose periods can be paid for `periodDeadlineS` from their start.
    private func subscription(periodDeadlineS: UInt64? = nil, proposalExpiresAt: Date? = nil) -> RecurringRequest {
        let startsAt = start.addingTimeInterval(0.2).paykitMs - 86_400_000
        return RecurringRequest(
            id: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data(repeating: 9, count: 32)), record: Data([9]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", proposalExpiresAtMs: proposalExpiresAt?.paykitMs,
            acceptanceCreatedAtMs: startsAt, periodDeadlineS: periodDeadlineS, status: .subscribed,
            recurrence: Recurrence(every: 1, unit: .day, anchor: startsAt, startsAt: startsAt, endsAt: nil),
            periods: [PeriodView(
                record: Data([1]), billingPeriod: BillingPeriod(startsAt: startsAt, endsAt: startsAt + 86_400_000), details: [], paid: true,
                credited: false, receipt: nil
            )]
        )
    }

    private var renewal: UInt64 {
        start.addingTimeInterval(0.2).paykitMs
    }

    /// The wallet lists what `renewing` asks for at `date`.
    private func listRenewing() throws {
        host.subscribed = try [XCTUnwrap(PaykitSubscription(renewing, payee: "pubkypayee"))]
        host.incoming = PaykitIncomingRequest.requests(renewing, payee: "pubkypayee", payments: [], now: date)
    }

    private func waitForPending() async throws {
        for _ in 0 ..< 300 where model.pending.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testARenewalThatFallsDueWhileTheAppStaysOpenIsListedByItself() async throws {
        try listRenewing()
        await model.load()
        XCTAssertTrue(model.pending.isEmpty)

        date = start.addingTimeInterval(1)
        try listRenewing()
        try await waitForPending()

        XCTAssertEqual(model.pending.map { $0.actionable?.period?.startsAt }, [renewal], "Nothing else happened meanwhile")
    }

    private struct Scene: View {
        let model: PaymentRequestsModel
        let onNew: () -> Void

        var body: some View {
            Color.clear.onNewPaymentRequest(in: model, perform: onNew)
        }
    }

    func testARenewalThatFallsDueAsksTheSceneToOpenItOnce() async throws {
        try listRenewing()
        await model.load()
        var opened: [UInt64?] = []
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: Scene(model: model) { [unowned self] in
            opened += model.pending.map { $0.actionable?.period?.startsAt }
        })
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        date = start.addingTimeInterval(1)
        try listRenewing()
        for _ in 0 ..< 300 where opened.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(opened, [renewal])

        await model.load()
        host.incoming = []
        await model.load()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(opened, [renewal], "Neither the same list nor one it left opens anything")
    }

    func testARenewalThatFallsDueDuringALoadIsListedByItself() async throws {
        try listRenewing()
        host.whileReading = { [unowned self] in
            host.whileReading = nil
            date = start.addingTimeInterval(1)
            try? listRenewing()
        }
        await model.load()
        XCTAssertTrue(model.pending.isEmpty, "It was read before")

        try await waitForPending()

        XCTAssertEqual(model.pending.map { $0.actionable?.period?.startsAt }, [renewal])
    }

    func testSubscriptionsThatCantBeReadOnceStillRenew() async throws {
        try listRenewing()
        await model.load()
        host.subscriptionsFailure = CocoaError(.fileReadUnknown)
        await model.load()

        date = start.addingTimeInterval(1)
        try listRenewing()
        try await waitForPending()

        XCTAssertEqual(model.pending.map { $0.actionable?.period?.startsAt }, [renewal])
    }

    func testARenewalThatFallsDueWhileTheListCantBeReadIsListedOnceItCan() async throws {
        model = PaymentRequestsModel(host: host, checks: checks, retryDelay: 0.05, now: { [unowned self] in date })
        try listRenewing()
        await model.load()
        host.failure = CocoaError(.fileReadUnknown)
        date = start.addingTimeInterval(1)
        try listRenewing()
        for _ in 0 ..< 300 where host.reads < 4 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(host.reads, 4, "It is read again after each failure")
        XCTAssertTrue(model.pending.isEmpty)

        host.failure = nil
        try await waitForPending()

        XCTAssertEqual(model.pending.map { $0.actionable?.period?.startsAt }, [renewal])
        let reads = host.reads
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(host.reads, reads, "Nothing is left to read again for")
    }

    func testAListWithAPartThatCantBeReadIsReadAgainAfterAWhile() async throws {
        model = PaymentRequestsModel(host: host, checks: checks, retryDelay: 0.05, now: { [unowned self] in date })
        host.isLoadingHistory = true
        await model.load()
        host.isLoadingHistory = false
        for part in ["requests", "older payments", "payments of 3.2"] {
            let reads = host.reads
            func failure(of failing: String) -> Error? {
                part == failing ? CocoaError(.fileReadUnknown) : nil
            }
            host.failure = failure(of: "requests")
            host.legacyFailure = failure(of: "payments of 3.2")
            host.historyFailure = failure(of: "older payments")
            await model.load()
            for _ in 0 ..< 300 where host.reads < reads + 3 {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThanOrEqual(host.reads, reads + 3, part)
            XCTAssertEqual(model.isHistoryLoading, part != "payments of 3.2", "The spinner ends once the look for older payments works")
        }
        host.legacyFailure = nil

        for failure in [
            nil, PaykitRequestsError.recordsNotListed, PaykitRequestsError.walletPaused, PaykitRequestsError.walletUnavailable, WalletError.Closed,
            Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged")),
        ] as [Error?] {
            host.failure = failure
            await model.load()
            let reads = host.reads
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(host.reads, reads, "The app hears when that ends, or it never does: \(String(describing: failure))")
        }
    }

    func testAScreenReadsTheListAgainAsItOpensOnceThatFailed() async throws {
        for (name, screen) in [
            ("Payments", AnyView(PaymentRequestsScreen())), ("Subscriptions", AnyView(SubscriptionsView(showPayments: true))),
        ] {
            model = PaymentRequestsModel(host: host, checks: checks, walletStarts: walletStarts, now: { [unowned self] in date })
            (host.incoming, host.legacy) = ([received(1)], [])
            host.failure = CocoaError(.fileReadUnknown)
            await model.load()
            var reads = host.reads
            let window = show(screen)
            try await assertSpinner(window, name)
            try await waits { host.reads > reads }
            close(window)

            // Rows take the place of the spinner, which doesn't open the screen anew.
            host.legacy = [LegacyPaykitPayment(id: "old", contact: "pubkyold", amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)]
            reads = host.reads
            let again = show(screen)
            try await waits { model.history.count == 1 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(host.reads, reads + 1, "\(name): the next try comes after a while")
            close(again)

            host.failure = nil
            let opened = show(screen)
            try await assert(opened, shows: "coffee", hides: "payments to providers")
            close(opened)
        }
        for failure in [nil, PaykitRequestsError.recordsNotListed, PaykitRequestsError.walletUnavailable, WalletError.Closed] as [Error?] {
            host.failure = failure
            await model.load()
            let reads = host.reads
            await model.loadIfFailed()
            XCTAssertEqual(host.reads, reads, "The app hears when that ends: \(String(describing: failure))")
        }
    }

    func testAListThatCantBeReadIsReadAgainOnlyAfterAPause() async throws {
        try listRenewing()
        await model.load()
        host.failure = CocoaError(.fileReadUnknown)
        date = start.addingTimeInterval(1)

        try await Task.sleep(for: .milliseconds(700))

        XCTAssertEqual(host.reads, 2)
    }

    func testAWalletThatClosedRenewsNothing() async throws {
        try listRenewing()
        await model.load()
        host.failure = PaykitRequestsError.walletUnavailable
        await model.load()
        let reads = host.reads

        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(host.reads, reads)
    }

    func testARequestIsTriedAgainWithoutALoadOnlyWhenItsLastPaymentWasNeverMade() async {
        let id = received(1).id
        host.incoming = [received(1)]
        host.beingPaid = [id]
        await model.load()
        let reads = host.reads

        host.beingPaid = []
        await model.loadForRetry(of: id)
        XCTAssertEqual(host.reads, reads + 1)

        host.beingPaid = [id]
        await model.load()
        XCTAssertEqual(model.incoming.map(\.status), [.beingPaid])
        host.beingPaid = []
        host.paymentsNeverMade = [id]
        await model.loadForRetry(of: id)
        XCTAssertEqual(host.reads, reads + 2, "Only by the load above")
        XCTAssertEqual(model.incoming.map(\.status), [.payable])
    }

    func testALoadThatANewerOneReplacesEndsWithIt() async throws {
        let gates = [AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream()]
        var started = 0
        host.whileReading = {
            let gate = gates[started]
            started += 1
            for await _ in gate.stream {}
        }
        var pendingAfterFirst: Int?
        let first = Task {
            await model.load()
            pendingAfterFirst = model.pending.count
        }
        while started < 1 {
            await Task.yield()
        }
        host.incoming = [received(1)]
        let second = Task { await model.load() }
        while started < 2 {
            await Task.yield()
        }

        gates[0].continuation.finish()
        try await Task.sleep(for: .milliseconds(100))
        gates[1].continuation.finish()
        await first.value
        _ = await second.value

        XCTAssertEqual(pendingAfterFirst, 1, "Who waited for the list has it")
    }

    /// The rest waits while the wallet reads its feed or sends, which can take long.
    func testARequestIsPaidOnceTheWalletSaysSoWhileTheRestOfTheLoadHangs() async throws {
        try listRenewing()
        host.incoming.append(received(1))
        await model.load()
        XCTAssertEqual(model.pending.map(\.id), [.incoming(received(1).id)])
        let period = try XCTUnwrap(model.history.first?.id)

        let gate = AsyncStream<Void>.makeStream()
        var hanging = 0
        host.beforePeriods = {
            hanging += 1
            for await _ in gate.stream {}
        }
        host.incoming = [received(1, status: .paid)]
        let loads = (0 ..< 2).map { _ in Task { await model.load() } }
        for _ in 0 ..< 300 where hanging < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(model.pending.map(\.id), [])
        XCTAssertEqual(model.obstacle(toPaying: received(1).id), .alreadyPaid)
        XCTAssertEqual(Set(model.history.map(\.id)), [.incoming(received(1).id), period], "The Billing Periods stay until they are read")
        gate.continuation.finish()
        for load in loads {
            _ = await load.value
        }
        XCTAssertEqual(model.history.map(\.id), [.incoming(received(1).id)])
    }

    func testAReplacedLoadShowsWhatItReadUntilTheNewerOneHasIt() async throws {
        host.incoming = [received(1)]
        let (older, newer) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream())
        var gates = [older, newer]
        host.whileReading = {
            guard !gates.isEmpty else { return }
            for await _ in gates.removeFirst().stream {}
        }
        host.sent = [sent(200)]
        let first = Task { await model.load() }
        while gates.count > 1 {
            await Task.yield()
        }
        host.incoming = [received(1, status: .paid)]
        let second = Task { await model.load() }
        while !gates.isEmpty {
            await Task.yield()
        }
        XCTAssertEqual(model.incoming.map(\.status), [.paid])
        XCTAssertEqual(model.sent, [])

        older.continuation.finish()
        for _ in 0 ..< 300 where model.sent.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.sent.map(\.id), host.sent.map(\.id), "The newer load waits for these")
        XCTAssertEqual(model.incoming.map(\.status), [.paid], "It has these already")

        host.sent = []
        newer.continuation.finish()
        _ = await (first.value, second.value)
        XCTAssertEqual(model.sent, [])
    }

    // MARK: The payment of a tapped reminder

    private let tap = PaykitSubscriptionReminders.Tap()

    /// A reminder of `renewing`'s next period was tapped, which is due.
    private func tapRenewal() throws {
        date = start.addingTimeInterval(1)
        try listRenewing()
        tap.due = .init(requestHash: renewing.id.requestHash, periodStart: renewal)
    }

    func testATappedReminderOpensItsPaymentOnceTheListHasIt() async throws {
        try tapRenewal()

        await model.openDue(of: tap, canOpen: { true }, onEnded: { XCTFail("It can be paid") })

        let opening = try XCTUnwrap(model.opening?.request)
        XCTAssertEqual(opening.period?.startsAt, renewal)
        XCTAssertNil(model.obstacle(toPaying: opening.id), "It would open as unavailable")
        XCTAssertNil(tap.due)
    }

    func testATappedReminderOpensItsPaymentAlsoWhileTheFileOfTheSentRequestsIsDamaged() async throws {
        try tapRenewal()
        damageTheFileOfTheSentRequests()

        await model.openDue(of: tap, canOpen: { true }, onEnded: { XCTFail("It can be paid") })

        let opening = try XCTUnwrap(model.opening?.request)
        XCTAssertEqual(opening.period?.startsAt, renewal)
        XCTAssertNil(model.obstacle(toPaying: opening.id), "It would open as unavailable")
        XCTAssertNil(tap.due)
    }

    func testTheFirstPaymentOpensAlsoWhileTheFileOfTheSentRequestsIsDamaged() async throws {
        try tapRenewal()
        damageTheFileOfTheSentRequests()
        let request = try XCTUnwrap(host.incoming.first { $0.isPayable })
        let first = try PaykitFirstPayment(subscription: XCTUnwrap(host.subscribed.first), request: request, destinations: nil)

        let isOpened = await model.openFirstPayment(first, in: SheetViewModel(), isOpen: { true })

        XCTAssertTrue(isOpened)
        XCTAssertEqual(model.opening?.request.id, request.id)
    }

    func testATappedReminderWaitsWhileItsPaymentCantOpen() async throws {
        try tapRenewal()
        let due = tap.due
        var canOpen = true
        host.whileReading = { canOpen = false }

        await model.openDue(of: tap, canOpen: { canOpen }, onEnded: { XCTFail("Nothing ended") })
        XCTAssertNil(model.opening, "Such as another identity that signed in meanwhile")
        XCTAssertEqual(tap.due, due)

        host.whileReading = nil
        host.failure = PaykitRequestsError.walletUnavailable
        await model.openDue(of: tap, canOpen: { true }, onEnded: { XCTFail("Nothing ended") })
        XCTAssertNil(model.opening)
        XCTAssertEqual(tap.due, due)

        host.failure = nil
        host.refusal = .recordsNotListed
        await model.openDue(of: tap, canOpen: { true }, onEnded: { XCTFail("Nothing ended") })
        XCTAssertNil(model.opening)
        XCTAssertEqual(tap.due, due)

        host.refusal = nil
        await model.openDue(of: tap, canOpen: { true }, onEnded: { XCTFail("Nothing ended") })
        XCTAssertNotNil(model.opening)
        XCTAssertNil(tap.due)
    }

    /// One of them can be a payment of this request, so it could be paid twice.
    func testWithoutThePaymentsToCheckOnlyTheUserOpensARequest() async throws {
        try tapRenewal()
        let due = tap.due
        try Data("unreadable".utf8).write(to: checks.url)

        await model.openDue(of: tap, canOpen: { true }, onEnded: { XCTFail("Nothing ended") })

        XCTAssertNil(model.opening)
        XCTAssertEqual(tap.due, due, "It opens once they can be read")
        let request = try XCTUnwrap(model.pending.first?.actionable, "The list still shows it")
        XCTAssertNotNil(model.obstacle(toPaying: request.id, opensByItself: true))
        XCTAssertNil(model.obstacle(toPaying: request.id))

        try FileManager.default.removeItem(at: checks.url)
        await model.openDue(of: tap, canOpen: { true }, onEnded: { XCTFail("It can be paid") })

        XCTAssertNotNil(model.opening)
        XCTAssertNil(model.obstacle(toPaying: request.id, opensByItself: true))
    }

    func testATappedReminderOfAPaymentThatEndedOpensNothing() async throws {
        try tapRenewal()
        host.incoming = []
        var ended = 0

        await model.openDue(of: tap, canOpen: { true }, onEnded: { ended += 1 })

        XCTAssertNil(model.opening)
        XCTAssertNil(tap.due)
        XCTAssertEqual(ended, 1)
    }

    // MARK: The first payment of a subscription

    private func subscriptionSheet() throws -> (SheetViewModel, isOpen: () -> Bool) {
        let sheets = SheetViewModel(allowsWalletWork: { true })
        sheets.showSheet(.subscription)
        let accepted = try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)
        return (sheets, { sheets.activeSheetConfiguration?.presentationID == accepted })
    }

    private func firstPayment(_ request: PaykitIncomingRequest, destinations: [PaykitDestination]? = nil) throws -> PaykitFirstPayment {
        try PaykitFirstPayment(
            subscription: XCTUnwrap(PaykitSubscription(renewing, payee: "pubkypayee")), request: request, destinations: destinations
        )
    }

    func testTheFirstPaymentOpensInPlaceOfTheSheetThatAccepted() async throws {
        let approved = PaykitDestination(
            appId: Data([4]), endpoint: PaykitBitcoin.lightningBolt11, payload: "payload", payloadHash: Data([5]),
            amount: PaykitBitcoin.amount(sats: 1500)
        )
        for destinations in [[approved], nil] {
            let (sheets, isOpen) = try subscriptionSheet()
            host.incoming = [received(1)]
            model.opening.map { model.endOpening($0.id) }

            let opens = try await model.openFirstPayment(firstPayment(received(1), destinations: destinations), in: sheets, isOpen: isOpen)

            XCTAssertTrue(opens)
            XCTAssertNil(sheets.activeSheetConfiguration)
            for _ in 0 ..< 300 where model.opening == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(model.opening?.request.id, received(1).id)
            XCTAssertEqual(model.opening?.firstPayment?.destinations, destinations, "Only an approved one goes out by itself")
        }
    }

    func testTheFirstPaymentLeavesASheetThatCameUpMeanwhile() async throws {
        let (sheets, isOpen) = try subscriptionSheet()
        host.incoming = [received(1)]
        host.whileReading = {
            sheets.hideSheet()
            sheets.showSheet(.receive)
        }

        _ = try await model.openFirstPayment(firstPayment(received(1)), in: sheets, isOpen: isOpen)

        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .receive)
        try await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds + 0.2))
        XCTAssertNil(model.opening)
    }

    /// SwiftUI keeps the item of a sheet that the user swipes down until it is gone.
    func testTheFirstPaymentLeavesASheetThatSlidesOut() async throws {
        let (sheets, _) = try subscriptionSheet()
        host.incoming = [received(1)]
        var isOpen = true
        host.whileReading = { isOpen = false }

        let opens = try await model.openFirstPayment(firstPayment(received(1)), in: sheets, isOpen: { isOpen })

        XCTAssertTrue(opens, "It isn't over: its own review opens like that of any payment that is due")
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .subscription)
        XCTAssertNil(model.opening)
    }

    func testAFirstPaymentThatIsPaidAlreadyDoesntOpen() async throws {
        let (sheets, isOpen) = try subscriptionSheet()
        host.incoming = [received(1, status: .paid)]

        let opens = try await model.openFirstPayment(firstPayment(received(1)), in: sheets, isOpen: isOpen)

        XCTAssertFalse(opens, "The sheet then says that the subscription runs")
        XCTAssertTrue(isOpen())
    }

    func testARequestAlreadyExpiredWhenItLoadsIsNotTold() async {
        host.incoming = [received(1, expiresIn: -1)]

        await model.load()

        XCTAssertEqual(model.history.count, 1)
        XCTAssertEqual(model.expirations, 0)
    }

    func testARequestThatExpiresOrStartsBeingPaidDuringALoadIsNotOffered() async {
        host.incoming = [received(1, expiresIn: 60), received(2)]
        host.whileReading = { [unowned self] in
            date = start.addingTimeInterval(60)
            host.beingPaid = [received(2).id]
        }

        await model.load()

        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertEqual(model.obstacle(toPaying: received(1).id), .expired)
        XCTAssertEqual(model.obstacle(toPaying: received(2).id), .beingPaid)
    }

    func testARequestThatExpiredSinceTheLastLoadIsToldByTheNextOne() async {
        host.incoming = [received(1, expiresIn: 60)]
        await model.load()

        date = start.addingTimeInterval(60)
        await model.load()

        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertEqual(model.expired, [received(1).id])
        XCTAssertEqual(model.expirations, 1)
    }

    func testAnExpiredRequestTheUserTapsIsNotToldAgain() async throws {
        host.incoming = [received(1, expiresIn: 60), received(2, expiresIn: 60)]
        await model.load()

        date = start.addingTimeInterval(60)
        XCTAssertEqual(model.obstacle(toPaying: received(1).id), .expired)
        try await model.decline(received(2))
        await model.load()

        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertEqual(model.expirations, 0)
    }

    func testARequestThatExpiresWhileItIsBeingPaidIsNotTold() async {
        host.incoming = [received(1, expiresIn: 60)]
        await model.load()

        host.beingPaid = [received(1).id]
        date = start.addingTimeInterval(60)
        await model.load()

        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertEqual(model.expirations, 0)
    }

    func testWhatKeepsARequestFromOpeningIsNamed() async throws {
        host.incoming = [
            received(1), received(2, status: .paid), received(3, status: .expired), received(4, status: .rejected),
            received(5, status: .beingHandledByOtherWallet), received(6), received(7), received(8, status: .mayBePaid),
        ]
        host.beingPaid = [received(6).id]
        try checks.save(PaykitPaymentCheck(attemptId: "a", requestHash: Data(repeating: 7, count: 32), activity: nil))
        await model.load()

        let obstacles = (1 ... 9).map { model.obstacle(toPaying: received(UInt8($0)).id) }

        XCTAssertEqual(obstacles, [
            nil, .alreadyPaid, .expired, .unavailable, .beingPaid, .beingPaid, .mayBePaid, .mayBePaid, .unavailable,
        ])
    }

    func testDismissingARequestTakesItOffTheList() async throws {
        host.incoming = [received(1), received(2)]
        await model.load()

        try await model.decline(received(1))

        XCTAssertEqual(host.declined, [received(1).requestId])
        XCTAssertEqual(host.dismissed, [])
        XCTAssertEqual(model.pending.map(\.id), [.incoming(received(2).id)])
    }

    func testAFollowedListTakesPayAwayBeforeItsReadEndsAndThenShowsTheRequestPaid() async throws {
        func change(until condition: () -> Bool) async throws {
            for _ in 0 ..< 300 where !condition() {
                // Posted again each time, since the follower may not listen yet.
                NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(condition())
        }
        host.incoming = [received(1)]
        let following = Task { await model.follow() }
        defer { following.cancel() }
        try await change { model.pending.count == 1 }

        let gate = AsyncStream<Void>.makeStream()
        host.whileReading = { for await _ in gate.stream {} }
        host.beingPaid = [received(1).id]
        try await change { model.pending.isEmpty }
        XCTAssertEqual(model.active.map(\.id), [.incoming(received(1).id)])

        host.incoming = [received(1, status: .paid)]
        host.whileReading = nil
        gate.continuation.finish()
        try await change { model.active.isEmpty }
        XCTAssertEqual(model.history.first?.statusText, t("wallet__payment_request_status_paid"))
    }

    func testAChangeWhileAnAllowanceIsAboutToPayIsReadAfterThatUnlessThereIsNoListYet() async throws {
        let (made, end) = AsyncStream<Void>.makeStream()
        let model = PaymentRequestsModel(
            host: host, checks: checks, loadAfterPayments: PaykitReadAfterPayments { for await _ in made {} },
            now: { [unowned self] in date }
        )
        func change(until condition: () -> Bool) async throws {
            for _ in 0 ..< 300 where !condition() {
                // Posted again each time, since the follower may not listen yet.
                NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(condition())
        }
        host.incoming = [received(1)]
        host.failure = URLError(.timedOut)
        let following = Task { await model.follow() }
        defer { following.cancel() }
        await eventually { host.reads > 0 }
        host.failure = nil
        try await change { model.pending.count == 1 }
        // The loads for the changes before the list was there.
        try await Task.sleep(for: .milliseconds(200))

        let reads = host.reads
        host.incoming = [received(1), received(2)]
        host.beingPaid = [received(1).id]
        try await change { model.pending.isEmpty }
        XCTAssertEqual(host.reads, reads, "What is known without the wallet shows at once")

        await model.load()
        XCTAssertEqual(model.pending.map(\.id), [.incoming(received(2).id)], "What the user asks for doesn't wait")

        host.incoming = [received(2)]
        end.finish()
        await eventually { model.entry(.incoming(received(1).id)) == nil }
    }

    func testTheRequestScreensShowThatTheyLoadUntilTheFirstLoadEnds() async throws {
        let gate = AsyncStream<Void>.makeStream()
        host.whileReading = { for await _ in gate.stream {} }
        let loading = Task { await model.load() }

        let screens = [
            ("list", AnyView(PaymentRequestsScreen())),
            ("details", AnyView(PaymentRequestDetailView(id: .incoming(received(1).id)))),
        ]
        for (name, screen) in screens {
            let window = show(screen)
            defer { close(window) }
            try await assertSpinner(window, name)
            XCTAssertFalse(model.hasLoaded)
        }

        gate.continuation.finish()
        _ = await loading.value
        XCTAssertTrue(model.hasLoaded)
    }

    func testTheRequestsComeByThemselvesOnceAWalletThatCouldntOpenIsOpen() async throws {
        let unreached = "check your connection and try again"
        host.failure = PaykitRequestsError.walletUnavailable
        await model.load()
        PaykitWalletStarts.setUnreached(true)
        defer { PaykitWalletStarts.setUnreached(false) }
        let window = show(AnyView(PaymentRequestsScreen()))
        defer { close(window) }
        try await assert(window, shows: unreached, hides: "coffee")

        let reads = host.reads
        let following = Task { await model.follow() }
        defer { following.cancel() }
        try await waits { host.reads > reads }
        // From here on only the notification has it read again.
        host.failure = nil
        host.incoming = [received(1)]
        host.legacy = [
            LegacyPaykitPayment(id: "old", contact: "pubkyold", amount: Amount(asset: "usd", value: "12.34"), at: 1_799_000_000_000, kind: .paid),
        ]
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        PaykitWalletStarts.setUnreached(false)
        try await assert(window, shows: "coffee", hides: unreached)

        // Closed for the background, a wallet that can't open again leaves what the phone has.
        host.failure = PaykitRequestsError.walletUnavailable
        host.isWalletAway = true
        await model.load()
        PaykitWalletStarts.setUnreached(true)
        try await waits { PaykitWalletStarts.shared.isUnreached }
        try await assert(window, shows: "coffee", hides: unreached)
        XCTAssertEqual(model.history.count, 1, "The payment made on Bitkit 3.2")
    }

    /// The wallet is open, but the connection went before it knew whom the user blocked.
    func testAConnectionIsAskedForWhileThePaymentsMadeBeforeStayHiddenForLackOfOne() async throws {
        let (unreached, nothing) = ("check your connection and try again", "payments to providers")
        PaykitWalletStarts.setUnreached(true)
        defer { PaykitWalletStarts.setUnreached(false) }
        let window = show(AnyView(PaymentRequestsScreen()))
        defer { close(window) }
        for hidesOld in [true, false] {
            host.hidesOld = hidesOld
            // It can't list anything before it has read its feed once.
            host.refusal = hidesOld ? nil : .recordsNotListed
            await model.load()
            try await assert(window, shows: unreached, hides: nothing)

            (host.hidesOld, host.refusal) = (false, nil)
            await model.load()
            try await assert(window, shows: nothing, hides: unreached)
        }
    }

    private func assert(_ window: UIWindow, shows shown: String, hides hidden: String, line: UInt = #line) async throws {
        var text = ""
        for _ in 0 ..< 30 {
            text = try renderedText(window)
            guard !text.contains(shown) else { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(text.contains(shown) && !text.contains(hidden), text, line: line)
    }

    private func show(_ screen: AnyView) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: screen
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(PubkyProfileManager())
            .environmentObject(ContactsManager())
            .environmentObject(SheetViewModel())
            .environmentObject(TagManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(SettingsViewModel.shared)
            .environment(model))
        window.makeKeyAndVisible()
        return window
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    func testARequestThatIsOpeningToBePaidIsNotDismissedUntilThatOpeningEnds() async throws {
        host.incoming = [received(1), received(2)]
        await model.load()
        let app = AppViewModel()
        let request = try XCTUnwrap(model.incoming.first { $0.id == received(1).id })
        let entry = PaymentRequestEntry.incoming(request, needsCheck: false)

        model.open(request)
        let first = try XCTUnwrap(model.opening?.id)
        XCTAssertTrue(model.isOpening(request.id))
        XCTAssertFalse(model.isOpening(received(2).id), "The other request keeps its buttons")
        var isDismissed = await model.dismiss(entry, app: app, isShown: { true })
        XCTAssertFalse(isDismissed)
        XCTAssertEqual(host.declined, [])

        // Opened again, as Retry does, before the first opening is over.
        model.open(request)
        model.endOpening(first)
        model.endOpening(nil)
        XCTAssertTrue(model.isOpening(request.id), "The end of an earlier opening leaves the new one")
        model.endOpening(model.opening?.id)
        XCTAssertFalse(model.isOpening(request.id))
        isDismissed = await model.dismiss(entry, app: app, isShown: { true })
        XCTAssertTrue(isDismissed)
        XCTAssertEqual(host.declined, [request.requestId])
    }

    /// The sheet that lists the requests.
    private func listSheet() -> SheetViewModel {
        let sheets = SheetViewModel(allowsWalletWork: { true })
        sheets.showSheet(.paymentRequests)
        return sheets
    }

    private func waits(until isMet: () -> Bool) async throws {
        for _ in 0 ..< 300 where !isMet() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(isMet())
    }

    func testWhatTheReviewNeedsIsAskedForAsTheUserPaysBesideTheSheetsChanging() async throws {
        host.incoming = [received(1)]
        await model.load()
        let sheets = listSheet()

        model.pay(received(1), app: AppViewModel(), sheets: sheets)

        XCTAssertNil(sheets.activeSheetConfiguration)
        try await waits { !host.previewed.isEmpty && feeRatesPrepared > 0 }
        XCTAssertNil(model.opening, "Send opens once the list is away")
        try await waits { model.opening != nil }
        XCTAssertEqual(model.opening?.request.id, received(1).id)
        XCTAssertEqual(host.previewed, [received(1).requestId], "Asked once")
        XCTAssertEqual(feeRatesPrepared, 1)
    }

    func testARequestWhoseSendNeverOpenedStopsAskingWhereItCanBePaid() async throws {
        host.incoming = [received(1)]
        host.previewDelay = .seconds(20)
        await model.load()
        let sheets = listSheet()

        model.pay(received(1), app: AppViewModel(), sheets: sheets)
        sheets.showSheet(.receive)

        try await waits { host.cancelledPreviews == 1 }
        XCTAssertNil(model.opening)
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .receive)
    }

    func testAnOpeningThatEndsStopsAskingWhereItsRequestCanBePaid() async throws {
        host.previewDelay = .seconds(20)
        model.open(received(1))
        try await waits { host.previewed.count == 1 }
        let first = model.opening?.id

        model.open(received(2))
        try await waits { host.previewed.count == 2 && host.cancelledPreviews == 1 }

        model.endOpening(first)
        XCTAssertEqual(model.opening?.request.id, received(2).id, "The end of an earlier opening leaves the new one")
        XCTAssertEqual(model.opening?.destinations.isCancelled, false)
        model.endOpening(model.opening?.id)
        try await waits { host.cancelledPreviews == 2 }
    }

    func testARequestThatCantBePaidLeavesTheListUp() async throws {
        host.incoming = [received(1, status: .paid)]
        await model.load()
        let sheets = listSheet()

        model.pay(received(1), app: AppViewModel(), sheets: sheets)

        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .paymentRequests, "A toast alone would leave nothing on screen behind it")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(host.previewed, [])
        XCTAssertNil(model.opening)
    }

    func testASentRequestOfferedBothWaysShowsTheOneThatPaidIt() throws {
        var order = PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 20000, note: "", createdAt: start, expiresAt: nil, invoice: ChannelFreeRailTests.invoice,
            address: "bcrt1q", status: .paid
        )
        let paymentHash = try XCTUnwrap(order.paymentHash)

        order.receipt = PaykitSentReceipt(msgId: "receipt", payments: [paymentHash.uppercased()])
        XCTAssertEqual(PaymentRequestEntry.sent(order).paymentOption, .spending)
        order.receipt = PaykitSentReceipt(msgId: "receipt", payments: ["txid"])
        XCTAssertEqual(PaymentRequestEntry.sent(order).paymentOption, .savings)
        order.receipt = PaykitSentReceipt(msgId: "receipt", payments: nil)
        XCTAssertNil(PaymentRequestEntry.sent(order).paymentOption)

        order.receipt = nil
        order.paidWith = .lightning
        XCTAssertEqual(PaymentRequestEntry.sent(order).paymentOption, .spending, "Paid without a proof, over Lightning")
        order.paidWith = .onchain
        XCTAssertEqual(PaymentRequestEntry.sent(order).paymentOption, .savings)
        var withoutAddress = PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 20000, note: "", createdAt: start, expiresAt: nil, invoice: ChannelFreeRailTests.invoice,
            address: nil, status: .paid, usdtUnits: 5_000_000
        )
        withoutAddress.receipt = PaykitSentReceipt(msgId: "receipt", payments: ["0xab:7"])
        XCTAssertEqual(PaymentRequestEntry.sent(withoutAddress).paymentOption, .usdt)
        withoutAddress.receipt = PaykitSentReceipt(msgId: "receipt", payments: [paymentHash])
        XCTAssertEqual(PaymentRequestEntry.sent(withoutAddress).paymentOption, .spending)
    }

    func testTheRailOfASentRequestShowsOnlyWhenItOfferedOne() {
        func option(invoice: String?, address: String?, usdtUnits: UInt64? = nil) -> PaykitPaymentOption? {
            PaymentRequestEntry.sent(PaykitSentRequest(
                id: UUID(), payer: "pubkypayer", sats: 1000, note: "", createdAt: start, expiresAt: nil, invoice: invoice, address: address,
                usdtUnits: usdtUnits
            )).paymentOption
        }

        XCTAssertEqual(option(invoice: "lnbcrt1", address: nil), .spending)
        XCTAssertEqual(option(invoice: nil, address: "bcrt1q"), .savings)
        XCTAssertNil(option(invoice: "lnbcrt1", address: "bcrt1q"))
        XCTAssertEqual(option(invoice: nil, address: nil, usdtUnits: 1), .usdt)
    }

    /// A request for 5 dollars that expires after a day, with a USDT transfer that arrived `delay` after it was made.
    private func usdtPaid(
        units: UInt64 = 5_000_000, after delay: TimeInterval = 60, usdCents: UInt64? = 500, status: PaykitSentRequest.Status,
        receiptFor payments: [String]? = nil
    ) -> PaykitSentRequest {
        var order = PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 5000, note: "", createdAt: start, expiresAt: start.addingTimeInterval(24 * 60 * 60),
            invoice: ChannelFreeRailTests.invoice, address: nil, status: status, usdtUnits: 5_000_000, usdCents: usdCents,
            usdtReceived: PaykitUsdtReceived(
                transfer: "0xab:7", units: units, receivedAtMs: UInt64(start.addingTimeInterval(delay).timeIntervalSince1970 * 1000)
            )
        )
        order.receipt = payments.map { PaykitSentReceipt(msgId: "receipt", payments: $0) }
        return order
    }

    func testAUsdtTransferThatDoesntPayASentRequestSaysWhy() {
        let (hour, day): (TimeInterval, TimeInterval) = (60 * 60, 24 * 60 * 60)
        let cases: [(units: UInt64, delay: TimeInterval, usdCents: UInt64?, key: String?)] = [
            (5_000_000, 60, 500, nil),
            (6_000_000, 60, 500, nil),
            (4_000_000, 60, 500, "wallet__payment_request_underpaid"),
            (5_000_000, 2 * day, 500, nil),
            (5_000_000, 2 * day + 60, 500, "wallet__payment_request_after_expiry"),
            (4_000_000, 2 * day + 60, 500, "wallet__payment_request_underpaid"),
            (5_000_000, 60 - 2 * hour, 500, nil),
            (5_000_000, -2 * hour - 60, 500, "wallet__payment_request_before_request"),
            (4_000_000, -2 * hour - 60, 500, "wallet__payment_request_before_request"),
            // A bitcoin request has no deadline.
            (5_000_000, 3 * day, nil, nil),
        ]
        for testCase in cases {
            let entry = PaymentRequestEntry.sent(usdtPaid(
                units: testCase.units, after: testCase.delay, usdCents: testCase.usdCents, status: .proofReceived
            ))
            if let key = testCase.key {
                XCTAssertEqual(entry.statusText, t(key) + " · " + usdtExactAmount(testCase.units) + " USDT", "\(testCase)")
                XCTAssertEqual(entry.amountStatus, entry.statusText)
                XCTAssertEqual(entry.paymentOption, .usdt)
            } else {
                XCTAssertEqual(entry.statusText, t("wallet__payment_request_status_proof_submitted"), "\(testCase)")
                XCTAssertEqual(entry.amountStatus, t("wallet__payment_request_status_pending").localizedLowercase)
                XCTAssertNil(entry.paymentOption)
            }
        }
    }

    func testOnlyThePaymentAReceiptIsForReadsAsVerified() {
        let verified = t("wallet__payment_request_payment_verified") + " · " + usdtExactAmount(5_000_000) + " USDT"
        for delay in [60, 3 * 24 * 60 * 60] as [TimeInterval] {
            let credited = PaymentRequestEntry.sent(usdtPaid(after: delay, status: .paid, receiptFor: ["0xab:7"]))
            XCTAssertEqual(credited.statusText, verified, "Paykit decides what pays a request")
            XCTAssertEqual(credited.amountStatus, verified)
            XCTAssertEqual(credited.paymentOption, .usdt)
        }

        let paid = t("wallet__payment_request_status_paid")
        for payments in [nil, ["0xcd:1"]] as [[String]?] {
            for units: UInt64 in [4_000_000, 5_000_000] {
                let entry = PaymentRequestEntry.sent(usdtPaid(units: units, status: .paid, receiptFor: payments))
                XCTAssertEqual(entry.statusText, paid, "\(units) \(payments ?? [])")
                XCTAssertNil(entry.amountStatus)
            }
        }
    }

    func testARequestThatBitcoinPaidShowsItAndNotTheUsdtSentForIt() throws {
        var order = PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 5000, note: "", createdAt: start, expiresAt: nil, invoice: ChannelFreeRailTests.invoice,
            address: "bcrt1q", status: .paid, usdtUnits: 5_000_000, usdCents: 500,
            usdtReceived: PaykitUsdtReceived(transfer: "0xab:7", units: 4_000_000, receivedAtMs: UInt64(start.timeIntervalSince1970 * 1000))
        )
        let paymentHash = try XCTUnwrap(order.paymentHash)
        for (payment, option) in [(paymentHash, PaykitPaymentOption.spending), ("txid", .savings)] {
            order.receipt = PaykitSentReceipt(msgId: "receipt", payments: [payment])
            XCTAssertEqual(PaymentRequestEntry.sent(order).paymentOption, option)
            XCTAssertEqual(PaymentRequestEntry.sent(order).statusText, t("wallet__payment_request_status_paid"))
        }

        order.receipt = PaykitSentReceipt(msgId: "receipt", payments: ["0xab:7"])
        XCTAssertEqual(PaymentRequestEntry.sent(order).paymentOption, .usdt)

        let withoutProof = PaykitSentRequest(
            id: UUID(), payer: order.payer, sats: 5000, note: "", createdAt: start, expiresAt: nil, invoice: nil, address: "bcrt1q",
            status: .proofReceived, usdtUnits: 5_000_000, usdCents: 500, usdtReceived: order.usdtReceived, paidAtMs: 1
        )
        XCTAssertEqual(PaymentRequestEntry.sent(withoutProof).paymentOption, .savings)
        XCTAssertEqual(PaymentRequestEntry.sent(withoutProof).statusText, t("wallet__payment_request_status_paid"))
    }

    func testTheExpiryChoiceClosestToADraftsDateIsPreselected() {
        for expiration in PaymentRequestExpiration.allCases {
            XCTAssertEqual(PaymentRequestExpiration.closest(to: expiration.date(from: start).addingTimeInterval(-90), from: start), expiration)
        }
    }

    func testARequestAnAllowanceIsPayingIsInNoListButSaysSoWhenOpened() async {
        host.incoming = [received(1).shownBeingPaidAutomatically(), received(2)]
        await model.load()

        XCTAssertEqual(model.pending.map(\.id), [.incoming(received(2).id)])
        XCTAssertEqual(model.active.map(\.id), [.incoming(received(2).id)])
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertEqual(model.obstacle(toPaying: received(1).id), .beingPaid)
        XCTAssertEqual(model.entry(.incoming(received(1).id))?.statusText, t("wallet__payment_request_status_pending"))
    }

    func testARequestWhoseDeliveryFailedDoesNotReadAsSent() {
        let delivered = PaymentRequestSentView.content(for: sent(0))
        XCTAssertEqual(LocalizationHelper.inEnglish { t(delivered.title) }, "Sent")
        XCTAssertEqual(delivered.image, "check")

        let failed = PaymentRequestSentView.content(for: sent(0, status: .failed))
        XCTAssertEqual(LocalizationHelper.inEnglish { t(failed.title) }, "Payment Request")
        XCTAssertEqual(failed.image, "cross")
        XCTAssertEqual(LocalizationHelper.inEnglish { t(failed.headline) }, "Failed To Send")
        XCTAssertEqual(failed.description, "wallet__payment_request_status_unavailable")
    }

    func testAPaymentOverAnUnknownWayIsPurple() {
        let legacy = PaymentRequestEntry.legacy(
            LegacyPaykitPayment(id: "old", contact: "pubkyold", amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)
        )

        XCTAssertNil(legacy.paymentOption)
        XCTAssertEqual(legacy.paymentColors.icon, .purpleAccent)
        XCTAssertEqual(legacy.paymentColors.background, .purple16)
    }

    func testARequestInDollarsThatUsdtPaidHasTheUsdtColors() {
        var request = PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data([7]), requestHash: Data([1])), record: Data([1]), amount: Amount(asset: "usd", value: "5"),
                paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .paid, held: nil, manualOnly: true, divergent: false,
                receipt: nil
            ),
            payee: "pubkypayee"
        )
        request.paidEndpoint = PaykitUsdt.identifier
        let entry = PaymentRequestEntry.incoming(request, needsCheck: false)

        XCTAssertEqual(entry.paymentOption, .usdt)
        XCTAssertEqual(entry.paymentColors.icon, .usdtAccent)
        XCTAssertEqual(entry.paymentColors.background, .usdtAccent.opacity(0.16))
    }

    func testARequestReadsAsBeingSentUntilPaykitHasIt() {
        var request = sent(0, status: .sending)

        let sending = PaymentRequestSentView.content(for: request)
        XCTAssertEqual(LocalizationHelper.inEnglish { t(sending.title) }, "Payment Request")
        XCTAssertEqual(sending.image, "hourglass")
        XCTAssertEqual(LocalizationHelper.inEnglish { t(sending.headline) }, "Sending\n<accent>Request</accent>")
        XCTAssertNil(sending.description, "It promises nothing")

        request.msgId = "m1"
        let queued = PaymentRequestSentView.content(for: request)
        XCTAssertEqual(LocalizationHelper.inEnglish { t(queued.title) }, "Queued")
        XCTAssertEqual(queued.image, "hourglass")
        XCTAssertEqual(queued.description, "wallet__payment_request_queued_description")

        request.msgId = nil
        request.requestHash = Data([5])
        XCTAssertEqual(PaymentRequestSentView.content(for: request), queued)
    }

    func testTagsChosenOnARequestAreKeptForItsPaymentOnce() {
        let tags = TagManager()

        tags.preserveSelectedTags(for: received(1).id)
        XCTAssertTrue(tags.consumePreservedTags(for: received(1).id))
        XCTAssertFalse(tags.consumePreservedTags(for: received(1).id))

        tags.preserveSelectedTags(for: received(1).id)
        XCTAssertFalse(tags.consumePreservedTags(for: received(2).id))
        tags.preserveSelectedTags(for: received(1).id)
        tags.clearSelectedTags()
        XCTAssertFalse(tags.consumePreservedTags(for: received(1).id))
    }
}
