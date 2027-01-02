@testable import Bitkit
import Combine
import Foundation
import os
import Paykit
import XCTest

@MainActor
final class PaykitSubscriptionsModelTests: XCTestCase {
    private actor FakeHost: PaykitRequestsHost {
        private let incoming: [PaykitIncomingRequest]
        private let sent: [PaykitSentRequest]
        /// What each `subscriptions` call answers, the last one for good; the first call waits until released, when it holds.
        private var answers: [[PaykitSubscription]]
        private var holdsFirst: Bool
        private var held: CheckedContinuation<Void, Never>?
        private let acceptance: PaykitSubscriptionAcceptance<PaykitApprovedPeriod>
        private let acceptError: Error?
        private var holdsChanges: Bool
        private let keepsEnds: Bool
        private let away = OSAllocatedUnfairLock(initialState: false)
        private let openIdentity = OSAllocatedUnfairLock<Data?>(initialState: nil)
        private var failure: Error?
        /// What an acceptance waits for, then each list read after it.
        private var acceptStep: (@Sendable () async -> Void)?
        private var subscriptionsStep: (@Sendable () async -> Void)?
        private var requestsStep: (@Sendable () async -> Void)?
        private(set) var reads = 0
        private(set) var accepted: [RequestId] = []
        private(set) var declined: [RequestId] = []
        private(set) var ended: [RequestId] = []
        private(set) var dismissed: [PaykitIncomingRequest.ID] = []
        private(set) var canceledSent: [UUID] = []

        init(
            incoming: [PaykitIncomingRequest] = [],
            sent: [PaykitSentRequest] = [],
            subscriptions answers: [[PaykitSubscription]] = [[]],
            holdsFirst: Bool = false,
            acceptance: PaykitSubscriptionAcceptance<PaykitApprovedPeriod> = .sent(nil),
            acceptError: Error? = nil,
            holdsChanges: Bool = false,
            keepsEnds: Bool = false
        ) {
            self.incoming = incoming
            self.sent = sent
            self.answers = answers
            self.holdsFirst = holdsFirst
            self.acceptance = acceptance
            self.acceptError = acceptError
            self.holdsChanges = holdsChanges
            self.keepsEnds = keepsEnds
        }

        nonisolated var isWalletAway: Bool {
            away.withLock { $0 }
        }

        nonisolated var identity: Data? {
            get { openIdentity.withLock { $0 } }
            set { openIdentity.withLock { $0 = newValue } }
        }

        func fail(with failure: Error?, isAway: Bool) {
            self.failure = failure
            away.withLock { $0 = isAway }
        }

        /// Why the wallet's list isn't complete, nil when it is.
        private var refusal: PaykitRequestsError?

        func set(refusal: PaykitRequestsError?) {
            self.refusal = refusal
        }

        /// As while the requests the user sent can't be read, which the incoming subscriptions don't need.
        private var failsSentOnes = false

        func failSentOnes() {
            failsSentOnes = true
        }

        func shownSubscriptions() async throws -> PaykitShownList<PaykitSubscription> {
            if failsSentOnes {
                throw PaykitRequestsError.walletUnavailable
            }
            return try await PaykitShownList(entries: subscriptions(), refusal: refusal)
        }

        func setSteps(
            accept: (@Sendable () async -> Void)? = nil, subscriptions: (@Sendable () async -> Void)? = nil,
            requests: (@Sendable () async -> Void)? = nil
        ) {
            acceptStep = accept
            subscriptionsStep = subscriptions
            requestsStep = requests
        }

        func release() {
            held?.resume()
            held = nil
        }

        func incomingRequests() async throws -> [PaykitIncomingRequest] {
            if !accepted.isEmpty {
                await requestsStep?()
            }
            return incoming
        }

        func subscriptions() async throws -> [PaykitSubscription] {
            reads += 1
            if let failure {
                throw failure
            }
            let answer = answers.count > 1 ? answers.removeFirst() : answers[0]
            if holdsFirst {
                holdsFirst = false
                await withCheckedContinuation { held = $0 }
            }
            if !accepted.isEmpty {
                await subscriptionsStep?()
                if let failure {
                    throw failure
                }
            }
            return answer
        }

        func acceptSubscription(_ id: RequestId, isHoldShown _: Bool) async throws -> PaykitSubscriptionAcceptance<PaykitApprovedPeriod> {
            accepted.append(id)
            await holdChange()
            await acceptStep?()
            if let acceptError {
                throw acceptError
            }
            return acceptance
        }

        func decline(_ id: RequestId) async throws {
            declined.append(id)
        }

        func endSubscription(_ id: RequestId) async throws -> Bool {
            ended.append(id)
            await holdChange()
            return keepsEnds
        }

        /// The first one waits until released, when they hold.
        private func holdChange() async {
            guard holdsChanges else { return }
            holdsChanges = false
            await withCheckedContinuation { held = $0 }
        }

        func dismissPeriod(of request: PaykitIncomingRequest) async throws {
            dismissed.append(request.id)
        }

        func pay(_: RequestId, plan _: PaykitPaymentPlan) async throws -> PaykitPayment {
            throw PaykitRequestsError.walletUnavailable
        }

        func sendRequest(
            to _: String, offer _: PaykitRequestOffer, note _: String, expiresAt _: Date?, as _: PaykitRequestSend
        ) async throws -> PaykitSentRequest {
            throw PaykitRequestsError.walletUnavailable
        }

        func sentRequests() async throws -> [PaykitSentRequest] {
            sent
        }

        func cancelSentRequest(_ id: UUID) async throws -> Bool {
            canceledSent.append(id)
            return keepsEnds
        }
    }

    /// One for the test, as the app has one.
    private lazy var underWay = PaykitActionsUnderWay()
    private let startMs: UInt64 = 1_800_000_000_000
    private let payee = "pubkypayee"
    private let checks = PaykitPaymentChecks(
        url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("checks.json")
    )

    override func tearDown() {
        try? FileManager.default.removeItem(at: checks.url.deletingLastPathComponent())
        super.tearDown()
    }

    private func recurring(_ hash: UInt8, status: RecurringRequestStatus = .subscribed) -> RecurringRequest {
        RecurringRequest(
            id: RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([hash]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", proposalExpiresAtMs: nil,
            acceptanceCreatedAtMs: status == .open ? nil : startMs, status: status,
            recurrence: Recurrence(every: 1, unit: .day, anchor: startMs, startsAt: startMs, endsAt: nil), periods: []
        )
    }

    private func subscription(_ hash: UInt8, status: RecurringRequestStatus = .subscribed, divergent: Bool = false) throws -> PaykitSubscription {
        var request = recurring(hash, status: status)
        request.divergent = divergent
        return try XCTUnwrap(PaykitSubscription(request, payee: payee))
    }

    /// The payments due on the subscription's second day.
    private func payments(_ hash: UInt8, paid: Bool = false) -> [PaykitIncomingRequest] {
        var request = recurring(hash)
        if paid {
            request.periods = payments(hash).compactMap(\.period).map {
                PeriodView(record: Data([9]), billingPeriod: $0, details: [], paid: true, credited: false, receipt: nil)
            }
        }
        return PaykitIncomingRequest.requests(request, payee: payee, payments: [], now: Date(paykitMs: startMs + 90_000_000))
    }

    private func order(_ sats: UInt64, frequency: SubscriptionFrequency? = nil) -> PaykitSentRequest {
        var order = PaykitSentRequest(
            id: UUID(), payer: "a", sats: sats, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        order.frequency = frequency
        return order
    }

    private func requests(_ host: FakeHost) -> PaymentRequestsModel {
        PaymentRequestsModel(host: host, checks: checks, now: { [startMs] in Date(paykitMs: startMs + 90_000_000) })
    }

    private func subscriptions(_ host: FakeHost, walletStarts: PaykitWalletStarts? = nil) -> SubscriptionsModel {
        SubscriptionsModel(host: host, underWay: underWay, walletStarts: walletStarts)
    }

    // MARK: Subscriptions

    /// Paykit refuses to accept it, while the review holds the proposal as it was opened.
    func testAReviewOffersNoSwipeOnceTheListCallsItsProposalExpired() async throws {
        let opened = try subscription(1, status: .open)
        let other = try subscription(2, status: .open)
        for (status, isOffered) in [(RecurringRequestStatus.open, true), (.expired, false)] {
            let model = try subscriptions(FakeHost(subscriptions: [[subscription(1, status: status).notExpiring(), other]]))
            await model.load()

            let reviewed = model.reviewed(opened)

            XCTAssertEqual(reviewed.id, opened.id)
            XCTAssertEqual(reviewed.isProposalActionable(at: Date(paykitMs: startMs)), isOffered, "\(status)")
        }
    }

    func testALoadThatEndsAfterANewerOneKeepsItsResultToItself() async throws {
        let (older, newer) = try (subscription(1), subscription(2))
        let host = FakeHost(subscriptions: [[older], [newer]], holdsFirst: true)
        let model = subscriptions(host)

        let first = Task { await model.load() }
        while await host.reads == 0 {
            await Task.yield()
        }
        await model.load()
        await host.release()
        await first.value

        XCTAssertEqual(model.subscriptions.map(\.id), [newer.id], "The older load's answer never overwrites the newer one")
    }

    func testTheSubscriptionsStayAsReadWhileTheWalletIsClosedForTheBackground() async throws {
        let shown = try subscription(1)
        let host = FakeHost(subscriptions: [[shown]])
        let model = subscriptions(host)
        await model.load()

        for failure in [PaykitRequestsError.walletUnavailable, WalletError.Closed] as [Error] {
            await host.fail(with: failure, isAway: true)
            await model.load()
            XCTAssertEqual(model.subscriptions.map(\.id), [shown.id])
        }

        await host.fail(with: PaykitRequestsError.walletUnavailable, isAway: false)
        await model.load()
        XCTAssertEqual(model.subscriptions.map(\.id), [], "After a sign-out nothing shows")
    }

    func testNothingOfOneIdentityShowsForTheNextWhoseSubscriptionsCantBeRead() async throws {
        let shown = try subscription(1)
        for isStillLoading in [false, true] {
            let host = FakeHost(subscriptions: [[shown]], holdsFirst: isStillLoading)
            host.identity = Data([1])
            let model = subscriptions(host)
            let first = Task { await model.load() }
            if isStillLoading {
                while await host.reads == 0 {
                    await Task.yield()
                }
            } else {
                await first.value
                XCTAssertEqual(model.subscriptions.map(\.id), [shown.id])
            }

            host.identity = Data([2])
            await host.fail(with: CocoaError(.fileReadUnknown), isAway: false)
            await model.load()
            await host.release()
            await first.value

            XCTAssertEqual(model.subscriptions.map(\.id), [], "Still loading: \(isStillLoading)")
            XCTAssertFalse(model.hasLoaded)
        }
    }

    func testSubscriptionsThatCantBeReadAreReadAgainAfterAWhile() async throws {
        let shown = try subscription(1)
        let host = FakeHost(subscriptions: [[shown]])
        let model = SubscriptionsModel(host: host, retryDelay: 0.05, underWay: underWay)
        await host.fail(with: CocoaError(.fileReadUnknown), isAway: false)
        await model.load()
        XCTAssertFalse(model.hasLoaded, "An empty list would say that there is nothing")
        for _ in 0 ..< 300 where await host.reads < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await host.fail(with: nil, isAway: false)
        for _ in 0 ..< 300 where model.subscriptions.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.subscriptions.map(\.id), [shown.id])

        for failure in [
            nil, PaykitRequestsError.recordsNotListed, PaykitRequestsError.walletPaused, PaykitRequestsError.walletUnavailable, WalletError.Closed,
            Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged")),
        ] as [Error?] {
            await host.fail(with: failure, isAway: false)
            await model.load()
            let reads = await host.reads
            try await Task.sleep(for: .milliseconds(200))
            let later = await host.reads
            XCTAssertEqual(later, reads, "The app hears when that ends, or it never does: \(String(describing: failure))")
        }
    }

    func testTheSubscriptionsLoadAgainAsAProposalExpires() async throws {
        var request = recurring(1, status: .open)
        request.proposalExpiresAtMs = Date().addingTimeInterval(0.2).paykitMs
        let host = try FakeHost(subscriptions: [[XCTUnwrap(PaykitSubscription(request, payee: payee))]])
        let model = SubscriptionsModel(host: host, underWay: underWay)
        await model.load()
        for _ in 0 ..< 300 where await host.reads < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(200))
        let reads = await host.reads
        XCTAssertEqual(reads, 2, "Once")
    }

    func testTheSubscriptionsLoadAgainAsAProposalExpiresThoughTheClockWasPutRightDuringTheLoad() async throws {
        let ahead = OSAllocatedUnfairLock<TimeInterval>(initialState: 3600)
        var request = recurring(1, status: .open)
        request.proposalExpiresAtMs = Date().addingTimeInterval(0.5).paykitMs
        let host = try FakeHost(subscriptions: [[XCTUnwrap(PaykitSubscription(request, payee: payee))]], holdsFirst: true)
        let model = SubscriptionsModel(host: host, underWay: underWay, now: { Date().addingTimeInterval(ahead.withLock { $0 }) })
        let load = Task { await model.load() }
        while await host.reads == 0 {
            await Task.yield()
        }
        ahead.withLock { $0 = 0 }
        await host.release()
        await load.value

        for _ in 0 ..< 300 where await host.reads < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(200))
        let reads = await host.reads
        XCTAssertEqual(reads, 2, "Once")
    }

    func testTheSubscriptionsLoadUntilTheWalletHasReadWhatItHolds() async throws {
        let shown = try subscription(1)
        let host = FakeHost(subscriptions: [[], [], [shown], [shown]])
        let starts = PaykitWalletStarts()
        let model = subscriptions(host, walletStarts: starts)
        await model.load()
        XCTAssertTrue(model.hasLoaded)

        await host.set(refusal: .recordsNotListed)
        await model.load()
        XCTAssertFalse(model.hasLoaded, "An empty list would say that there is nothing")
        await model.load()
        XCTAssertEqual(model.subscriptions.map(\.id), [shown.id], "What the wallet has shows at once")
        XCTAssertFalse(model.hasLoaded)

        await host.set(refusal: .walletPaused)
        await model.load()
        XCTAssertTrue(model.hasLoaded, "A phone that another one took over lists nothing more")

        await host.fail(with: PaykitRequestsError.walletUnavailable, isAway: false)
        await model.load()
        XCTAssertTrue(model.hasLoaded)
        starts.begin()
        XCTAssertFalse(model.hasLoaded, "The wallet is still to open")
    }

    func testAcceptingASubscriptionGivesItsPaymentDueNow() async throws {
        let due = payments(1)
        let host = try FakeHost(incoming: payments(2) + due, subscriptions: [[subscription(1)]])

        let acceptance = try await subscriptions(host).accept(subscription(1, status: .open))

        let accepted = await host.accepted
        XCTAssertEqual(accepted, [recurring(1).id])
        guard case let .sent(payment) = acceptance else { return XCTFail("It went out") }
        XCTAssertEqual(payment?.request.id, due.first?.id)
        XCTAssertNil(payment?.destinations, "Where it goes wasn't known, so it gets its own review")
    }

    func testAnAcceptanceThatWaitsForTheServerIsNoErrorAndNoSubscriptionYet() async throws {
        let proposal = try subscription(1, status: .open)
        let host = FakeHost(subscriptions: [[proposal]], acceptance: .kept)

        guard case .kept = try await subscriptions(host).accept(proposal) else { return XCTFail("It isn't out yet") }

        let (accepted, reads) = await (host.accepted, host.reads)
        XCTAssertEqual(accepted, [recurring(1).id])
        XCTAssertEqual(reads, 0, "The list has nothing new to tell, and can keep the sheet waiting")
    }

    private func destination(_ amount: Amount, endpoint: String = PaykitBitcoin.lightningBolt11) -> PaykitDestination {
        PaykitDestination(appId: Data([4]), endpoint: endpoint, payload: "payload", payloadHash: Data([5]), amount: amount)
    }

    func testOnlyAPaymentOfTheAmountAndPeriodReviewedIsApprovedWithTheSubscription() async throws {
        let due = try XCTUnwrap(payments(1).first)
        let period = try XCTUnwrap(due.period)
        let asked = destination(PaykitBitcoin.amount(sats: 1500))
        let later = BillingPeriod(startsAt: period.endsAt, endsAt: period.endsAt + 86_400_000)
        let cases: [(BillingPeriod, [PaykitDestination], Bool)] = [
            (period, [asked], true),
            (later, [asked], false),
            (period, [], false),
            (period, [asked, destination(PaykitBitcoin.amount(sats: 1501))], false),
        ]
        for (index, (period, destinations, isApproved)) in cases.enumerated() {
            let host = try FakeHost(
                incoming: [due], subscriptions: [[subscription(1)]],
                acceptance: .sent(PaykitApprovedPeriod(period: period, destinations: destinations))
            )

            guard case let .sent(payment) = try await subscriptions(host).accept(subscription(1, status: .open))
            else { return XCTFail("Case \(index) went out") }

            XCTAssertEqual(payment?.request.id, due.id)
            XCTAssertEqual(payment?.destinations, isApproved ? destinations : nil, "Case \(index)")
        }
    }

    func testUsdtAndADollarPriceAreApprovedOnlyAsTheAmountOfASubscriptionThatTakesOnlyUsdt() async throws {
        let usdtPrice = PaykitUsdt.amount(units: 5_000_000)
        let dollars = Amount(asset: "usd", value: "5")
        let usdt = destination(usdtPrice, endpoint: PaykitUsdt.identifier)
        let sats = destination(PaykitBitcoin.amount(sats: 500))
        let both = [PaykitUsdt.identifier, PaykitBitcoin.lightningBolt11]
        let rates = RequestConversion.fixed(rates: [
            ConversionRate(asset: "usdt", value: "1"), ConversionRate(asset: "btc", value: "0.00001"),
        ])
        typealias Case = (price: Amount, takes: [String], conversion: RequestConversion?, paid: PaykitDestination, isApproved: Bool)
        let cases: [Case] = [
            (usdtPrice, [PaykitUsdt.identifier], nil, usdt, true),
            (dollars, [PaykitUsdt.identifier], rates, usdt, true),
            (dollars, [PaykitUsdt.identifier], .perPeriod, usdt, false),
            (dollars, both, rates, usdt, false),
            (dollars, both, rates, sats, false),
        ]
        for (index, (price, takes, conversion, paid, isApproved)) in cases.enumerated() {
            var request = recurring(1)
            request.amount = price
            request.acceptedEndpointIdentifiers = takes
            request.conversion = conversion
            let accepted = try XCTUnwrap(PaykitSubscription(request, payee: payee))
            let due = try XCTUnwrap(PaykitIncomingRequest.requests(
                request, payee: payee, payments: [], now: Date(paykitMs: startMs + 90_000_000)
            ).first)
            let host = try FakeHost(
                incoming: [due], subscriptions: [[accepted]],
                acceptance: .sent(PaykitApprovedPeriod(period: XCTUnwrap(due.period), destinations: [paid]))
            )
            request.status = .open
            request.acceptanceCreatedAtMs = nil

            guard case let .sent(payment) = try await subscriptions(host).accept(XCTUnwrap(PaykitSubscription(request, payee: payee)))
            else { return XCTFail("Case \(index) went out") }

            XCTAssertEqual(payment?.request.id, due.id, "Case \(index)")
            XCTAssertEqual(payment?.destinations, isApproved ? [paid] : nil, "Case \(index)")
        }
    }

    func testADollarCostsOneUsdtAndNothingElse() throws {
        let price = try PaykitAmount(asset: .usd, value: "5")
        let usdt = { self.destination(Amount(asset: PaykitUsdt.asset, value: $0), endpoint: PaykitUsdt.identifier) }

        XCTAssertTrue(usdt("5").costs(price))
        XCTAssertFalse(usdt("5.01").costs(price), "At another rate the user sees what it costs first")
        XCTAssertFalse(destination(PaykitBitcoin.amount(sats: 500)).costs(price))
        XCTAssertTrue(try usdt("5").costs(PaykitAmount(asset: .usdt, value: "5")))
    }

    func testAnAcceptanceThatFailedOrDidNotStartTheSubscriptionIsNeverSuccess() async throws {
        let proposal = try subscription(1, status: .open)
        let hosts = try [
            FakeHost(subscriptions: [[subscription(1)]], acceptError: WalletError.RetryLater(failure: PaykitFakeFailure(code: "not_now"))),
            FakeHost(subscriptions: [[proposal]]),
            FakeHost(subscriptions: [[subscription(1, status: .cancelled)]]),
            FakeHost(subscriptions: [[subscription(2)]]),
            FakeHost(subscriptions: [[subscription(1, divergent: true)]]),
        ]
        for (index, host) in hosts.enumerated() {
            do {
                _ = try await subscriptions(host).accept(proposal)
                XCTFail("Host \(index) shows success")
            } catch {}
        }
    }

    func testASheetOpenedAgainAnswersNothingWhileItsFirstAnswerIsUnderWay() async throws {
        let (proposal, running) = try (subscription(1, status: .open), subscription(2))
        let answers: [(name: String, subscription: PaykitSubscription, give: (SubscriptionsModel, PaykitSubscription) async throws -> Void)] = [
            ("accept", proposal, { _ = try await $0.accept($1) }), ("cancel", running, { try await $0.cancel($1) }),
        ]
        for (name, subscription, give) in answers {
            let host = try FakeHost(subscriptions: [[self.subscription(1)]], holdsChanges: true)
            let sheet = subscriptions(host)
            let first = Task { try await give(sheet, subscription) }
            while await host.accepted.count + host.ended.count == 0 {
                await Task.yield()
            }
            XCTAssertNotNil(underWay.action(on: .subscription(subscription.id)), name)

            do {
                try await give(subscriptions(host), subscription)
                XCTFail("\(name): the first may still go through")
            } catch is CancellationError {}

            let calls = await host.accepted.count + host.ended.count
            XCTAssertEqual(calls, 1, name)
            await host.release()
            try await first.value
            XCTAssertNil(underWay.action(on: .subscription(subscription.id)), "\(name): the list shows it")
        }
    }

    /// Paykit can drop it when the server refuses it for good, and the proposal can be accepted again.
    func testAKeptAcceptanceIsUnderWayUntilTheFeedWasReadToItsEnd() async throws {
        let proposal = try subscription(1, status: .open)
        let host = FakeHost(subscriptions: [[proposal]], acceptance: .kept)
        _ = try await subscriptions(host).accept(proposal)

        do {
            _ = try await subscriptions(host).accept(proposal)
            XCTFail("It goes out by itself")
        } catch is CancellationError {}
        var accepted = await host.accepted.count
        XCTAssertEqual(accepted, 1)

        underWay.feedWasRead(since: .now)
        _ = try await subscriptions(host).accept(proposal)
        accepted = await host.accepted.count
        XCTAssertEqual(accepted, 2)
    }

    /// Before its sheet closes, and unless that had said so already.
    func testTheUserIsToldOfAnAcceptanceOrACancelThatPaykitKept() async throws {
        let (proposal, running) = try (subscription(1, status: .open), subscription(1))
        let created = try XCTUnwrap(PaykitSubscription(order(2, frequency: .monthly)))
        let actions: [(name: String, id: PaykitSubscription.ID, act: (SubscriptionsModel, () -> Void) async throws -> Void)] = [
            ("accept", proposal.id, { _ = try await $0.accept(proposal, onKept: $1) }),
            ("cancel", running.id, { try await $0.cancel(running, onKept: $1) }),
            ("delete", created.id, { try await $0.cancel(created, onKept: $1) }),
        ]
        for (name, id, act) in actions {
            for isKept in [true, false] {
                let host = FakeHost(subscriptions: [[running]], acceptance: isKept ? .kept : .sent(nil), keepsEnds: isKept)
                let underWay = PaykitActionsUnderWay()
                var told: [Bool] = []

                try await act(SubscriptionsModel(host: host, underWay: underWay)) {
                    told += [underWay.tellsUnconfirmed(.subscription(id)), underWay.tellsUnconfirmed(.subscription(id))]
                }

                XCTAssertEqual(told, isKept ? [true, false] : [], "\(name), kept: \(isKept)")
                XCTAssertFalse(underWay.tellsUnconfirmed(.subscription(id)), "\(name): it went through")
            }
        }
    }

    /// The lists are read after that, which can wait for the wallet.
    func testAnAcceptanceThatPaykitConfirmedIsntCalledUnconfirmed() async throws {
        let proposal = try subscription(1, status: .open)
        let host = try FakeHost(subscriptions: [[subscription(1)]], holdsFirst: true)
        let model = SubscriptionsModel(host: host, underWay: underWay)

        let accepting = Task { try await model.accept(proposal) }
        for _ in 0 ..< 1000 where await host.reads == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertFalse(underWay.tellsUnconfirmed(.subscription(proposal.id)))
        XCTAssertEqual(underWay.action(on: .subscription(proposal.id)), .accept, "It can't be accepted again yet")
        await host.release()
        guard case .sent = try await accepting.value else { return XCTFail("It runs") }
    }

    /// The system's question about notifications can stay open for minutes between the acceptance and what the sheet shows.
    func testAnAcceptedSubscriptionThatWasCanceledSinceHasEnded() async throws {
        let host = try FakeHost(subscriptions: [[subscription(1)], [subscription(1, status: .cancelled)]], acceptance: .sent(nil))
        let model = subscriptions(host)
        let proposal = try subscription(1, status: .open)
        _ = try await model.accept(proposal)

        let hasEnded = await model.hasEnded(proposal)

        XCTAssertTrue(hasEnded)
    }

    func testAnAcceptedSubscriptionWithoutADuePaymentHasNotEnded() async throws {
        let host = try FakeHost(subscriptions: [[subscription(1)]], acceptance: .sent(nil))
        let model = subscriptions(host)
        let proposal = try subscription(1, status: .open)
        _ = try await model.accept(proposal)

        let hasEnded = await model.hasEnded(proposal)

        XCTAssertFalse(hasEnded)
    }

    /// The list can be read only in part, so what it lacks says nothing.
    func testAnAcceptedSubscriptionThatTheListLacksHasNotEnded() async throws {
        let host = try FakeHost(subscriptions: [[subscription(1)], []], acceptance: .sent(nil))
        let model = subscriptions(host)
        let proposal = try subscription(1, status: .open)
        _ = try await model.accept(proposal)

        let hasEnded = await model.hasEnded(proposal)

        XCTAssertFalse(hasEnded)
    }

    /// The acceptance did go out, so what can't be read doesn't take that back.
    func testAnAcceptedSubscriptionThatCannotBeReadHasNotEnded() async throws {
        let host = try FakeHost(subscriptions: [[subscription(1)]], acceptance: .sent(nil))
        let model = subscriptions(host)
        let proposal = try subscription(1, status: .open)
        _ = try await model.accept(proposal)
        await host.fail(with: PaykitRequestsError.walletUnavailable, isAway: false)

        let hasEnded = await model.hasEnded(proposal)

        XCTAssertFalse(hasEnded)
    }

    /// Paykit goes by the server's time, so it can list one as ended while this phone's clock isn't there yet.
    func testASubscriptionThatPaykitListsAsEndedHasEnded() async throws {
        let ended = try subscription(1, status: .ended)
        let model = subscriptions(FakeHost(subscriptions: [[ended]]))

        let hasEnded = await model.hasEnded(ended)

        XCTAssertTrue(hasEnded)
        // The lists show it as before.
        XCTAssertEqual(ended.lifecycleState, .activeRecurring)
        XCTAssertTrue(ended.isActive(at: Date(paykitMs: startMs)))
    }

    func testThatOneEndedShowsAlsoWhileTheSentOnesCantBeRead() async throws {
        let canceled = try subscription(1, status: .cancelled)
        let host = FakeHost(subscriptions: [[canceled]])
        await host.failSentOnes()

        let hasEnded = await subscriptions(host).hasEnded(canceled)

        XCTAssertTrue(hasEnded)
    }

    func testASubscriptionPastItsOwnEndDateHasEndedAlsoWhileTheListCannotBeRead() async throws {
        var request = recurring(1)
        request.recurrence = Recurrence(every: 1, unit: .day, anchor: startMs, startsAt: startMs, endsAt: startMs + 3000)
        let ran = try XCTUnwrap(PaykitSubscription(request, payee: payee))
        let host = FakeHost(subscriptions: [[ran]])
        await host.fail(with: PaykitRequestsError.walletUnavailable, isAway: false)

        // The end date passes while the list is read.
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let model = SubscriptionsModel(host: host, underWay: underWay, now: { [startMs] in
            let time = asked.withLock { $0 += 1; return $0 }
            return Date(paykitMs: startMs + (time == 1 ? 2000 : 4000))
        })

        let isShown = await model.showsSubscribed(ran) { true }

        XCTAssertFalse(isShown)
    }

    /// The user can swipe the sheet away while the list is read.
    func testASheetThatClosedWhileTheListWasReadDoesntCallItSubscribed() async throws {
        let listed = try subscription(1)
        for (isOpenAfterwards, isShown) in [(true, true), (false, false)] {
            let host = FakeHost(subscriptions: [[listed]], holdsFirst: true)
            let model = subscriptions(host)
            var isOpen = true
            let shown = Task { await model.showsSubscribed(listed) { isOpen } }
            while await host.reads == 0 {
                await Task.yield()
            }

            isOpen = isOpenAfterwards
            await host.release()
            let result = await shown.value

            XCTAssertEqual(result, isShown)
        }
    }

    /// Its payee or another phone can end it while "Subscribed" is on screen.
    func testTheSubscribedSheetClosesOnceTheListHasItEnded() async throws {
        let running = try subscription(1)
        let host = try FakeHost(subscriptions: [[running], [subscription(1, status: .cancelled)]])
        let (sheets, close) = try await shownSubscribed(running, host: host)
        defer { close() }
        XCTAssertNotNil(sheets.activeSheetConfiguration)

        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)

        try await waitUntilClosed(sheets)
    }

    /// The list can lack it, call it unavailable or be unreadable, none of which says that it ended.
    func testTheSubscribedSheetStaysWhileTheListDoesntTellThatItEnded() async throws {
        let running = try subscription(1)
        let host = try FakeHost(subscriptions: [[subscription(1, divergent: true)], []])
        let (sheets, close) = try await shownSubscribed(running, host: host)
        defer { close() }

        for failure in [nil, nil, PaykitRequestsError.walletUnavailable] {
            await host.fail(with: failure, isAway: false)
            let reads = await host.reads
            NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while await host.reads == reads, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let readsAfter = await host.reads
            XCTAssertGreaterThan(readsAfter, reads)
            try await Task.sleep(for: .milliseconds(200))

            XCTAssertNotNil(sheets.activeSheetConfiguration)
        }
    }

    func testTheSubscribedSheetClosesAtTheEndDate() async throws {
        let nowMs = Date().paykitMs
        var request = recurring(1)
        request.recurrence = Recurrence(every: 1, unit: .day, anchor: nowMs, startsAt: nowMs, endsAt: nowMs + 3000)
        let running = try XCTUnwrap(PaykitSubscription(request, payee: payee))
        let (sheets, close) = try await shownSubscribed(running, host: FakeHost(subscriptions: [[running]]))
        defer { close() }

        try await waitUntilClosed(sheets)
    }

    private func shownSubscribed(_ subscription: PaykitSubscription, host: FakeHost) async throws -> (SheetViewModel, () -> Void) {
        let (sheets, sheet) = try PaykitActionsUnderWayTests.sheet(.success(subscription), model: subscriptions(host))
        return try await (sheets, PaykitActionsUnderWayTests.present(sheet))
    }

    private func waitUntilClosed(_ sheets: SheetViewModel, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while sheets.activeSheetConfiguration != nil {
            guard ContinuousClock.now < deadline else { return XCTFail("Still open", line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// A slow connection that answers each step in time gets to the first payment, however long all of them take.
    func testEachFinishedStepOfAnAcceptanceStartsTheSheetsWaitAnew() async throws {
        ToastWindowManager.shared.hideToast()
        let (proposal, running) = try (subscription(1, status: .open), subscription(1))
        let due = try XCTUnwrap(payments(1).first)
        let approved = [destination(PaykitBitcoin.amount(sats: 1500))]
        let host = try FakeHost(
            incoming: [due], subscriptions: [[proposal], [running]],
            acceptance: .sent(PaykitApprovedPeriod(period: XCTUnwrap(due.period), destinations: approved))
        )
        let underWay = underWay
        let (swipe, paymentRequests) = (PassthroughSubject<Void, Never>(), requests(host))
        let ended = expectation(description: "The acceptance is over")
        let (sheets, sheet) = try PaykitActionsUnderWayTests.sheet(
            .review(proposal), answerLimit: .seconds(2), model: subscriptions(host), paymentRequests: paymentRequests,
            swipes: swipe.eraseToAnyPublisher(), acceptanceEnded: { ended.fulfill() },
            // The system's question waits for the user, longer than the sheet waits for an answer.
            decidePermission: { try? await Task.sleep(for: .milliseconds(2500)) }
        )
        let close = try await PaykitActionsUnderWayTests.present(sheet)
        defer { close() }
        await untilRead(host)
        let step: @Sendable () async -> Void = {
            try? await Task.sleep(for: .milliseconds(900))
            await underWay.finishedStep(on: .subscription(proposal.id))
        }
        await host.setSteps(
            accept: {
                await step()
                await step()
                await step()
            },
            subscriptions: { try? await Task.sleep(for: .milliseconds(900)) },
            requests: { try? await Task.sleep(for: .milliseconds(900)) }
        )

        swipe.send()
        await fulfillment(of: [ended], timeout: 30)

        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while paymentRequests.opening == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(sheets.activeSheetConfiguration, "The payment takes the sheet's place")
        XCTAssertEqual(paymentRequests.opening?.request.id, due.id)
        XCTAssertEqual(paymentRequests.opening?.firstPayment?.destinations, approved)
        XCTAssertNil(ToastWindowManager.shared.currentToast)
        let accepted = await host.accepted.count
        XCTAssertEqual(accepted, 1)
    }

    func testStepsThatComeAtOnceStartTheWaitAnew() async throws {
        ToastWindowManager.shared.hideToast()
        defer { ToastWindowManager.shared.removePaymentToasts() }
        let proposal = try subscription(1, status: .open)
        let host = FakeHost(subscriptions: [[proposal]], acceptance: .kept)
        let underWay = underWay
        let (swipe, ended) = (PassthroughSubject<Void, Never>(), expectation(description: "The acceptance is over"))
        let (sheets, close) = try await shownReview(proposal, host: host, answerLimit: .seconds(3), swipe: swipe, ended: ended)
        defer { close() }
        let stalled = AsyncStream.makeStream(of: Void.self)
        let stepped = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        await host.setSteps(accept: {
            try? await Task.sleep(for: .milliseconds(1500))
            await MainActor.run {
                for _ in 0 ..< 3 {
                    underWay.finishedStep(on: .subscription(proposal.id))
                }
                stepped.withLock { $0 = .now }
                // The sheet gets to start its wait anew only 2 seconds after the step.
                Thread.sleep(forTimeInterval: 2)
            }
            for await _ in stalled.stream {}
        })
        swipe.send()

        try await waitUntilClosed(sheets)
        let waited = ContinuousClock.now - stepped.withLock { $0 }

        // No upper bound, which a slow machine misses: nothing here tells that the wait isn't longer than from the step.
        XCTAssertGreaterThan(waited, .milliseconds(2500))
        stalled.continuation.finish()
        await fulfillment(of: [ended], timeout: 30)
    }

    /// The wait ends that long after the last step, not after the swipe.
    func testTheSheetClosesOnceAStepOfAnAcceptanceTakesTooLong() async throws {
        ToastWindowManager.shared.hideToast()
        defer { ToastWindowManager.shared.removePaymentToasts() }
        let proposal = try subscription(1, status: .open)
        let host = FakeHost(subscriptions: [[proposal]], acceptance: .kept)
        let underWay = underWay
        let (swipe, ended) = (PassthroughSubject<Void, Never>(), expectation(description: "The acceptance is over"))
        let (sheets, close) = try await shownReview(proposal, host: host, answerLimit: .seconds(3), swipe: swipe, ended: ended)
        defer { close() }
        let stalled = AsyncStream.makeStream(of: Void.self)
        await host.setSteps(accept: {
            try? await Task.sleep(for: .milliseconds(1500))
            await underWay.finishedStep(on: .subscription(proposal.id))
            for await _ in stalled.stream {}
        })
        swipe.send()

        try await Task.sleep(for: .milliseconds(3600))
        XCTAssertNotNil(sheets.activeSheetConfiguration)

        try await waitUntilClosed(sheets)
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.description, t("subscriptions__unanswered_description"))
        stalled.continuation.finish()
        await fulfillment(of: [ended], timeout: 30)
    }

    /// The first payment's list is read after the acceptance is over. The sheet doesn't load for good meanwhile, and nothing
    /// is paid from the "Subscribed" it then shows.
    func testASlowListForTheFirstPaymentShowsSubscribedAndOpensNoPayment() async throws {
        ToastWindowManager.shared.hideToast()
        let (proposal, running) = try (subscription(1, status: .open), subscription(1))
        let host = FakeHost(incoming: payments(1), subscriptions: [[proposal], [running]])
        let paymentRequests = requests(host)
        let (swipe, list) = (PassthroughSubject<Void, Never>(), AsyncStream.makeStream(of: Void.self))
        let ended = expectation(description: "The acceptance is over, its payment opened or not")
        let (sheets, sheet) = try PaykitActionsUnderWayTests.sheet(
            .review(proposal), answerLimit: .seconds(4), model: subscriptions(host), paymentRequests: paymentRequests,
            swipes: swipe.eraseToAnyPublisher(), acceptanceEnded: { ended.fulfill() }
        )
        let close = try await PaykitActionsUnderWayTests.present(sheet)
        defer { close() }
        await untilRead(host)
        // The acceptance reads the requests first, then the list for the payment.
        let asked = OSAllocatedUnfairLock(initialState: 0)
        await host.setSteps(requests: {
            guard asked.withLock({ $0 += 1; return $0 }) > 1 else { return }
            for await _ in list.stream {}
        })

        swipe.send()
        // While the list is still held. How soon after the last step it comes isn't checked: only the clock could tell.
        _ = await recognizedTexts(once: "Subscribed", name: "Subscribed while the payment's list is read") { sheet.view }

        list.continuation.finish()
        await fulfillment(of: [ended], timeout: 30)

        XCTAssertGreaterThan(asked.withLock { $0 }, 1)
        XCTAssertNotNil(sheets.activeSheetConfiguration, "No payment took its place")
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    func testTheSheetSaysSubscribedWhenOnlyTheListsAreSlowAfterTheAcceptance() async throws {
        // A list that then fails says nothing over it, unless it shows that there is no subscription after all.
        let cases: [(PaykitRequestsError, Bool)] = [(.walletUnavailable, true), (.requestUnavailable, false)]
        for (failure, staysOpen) in cases {
            ToastWindowManager.shared.hideToast()
            let (proposal, running) = try (subscription(1, status: .open), subscription(1))
            let host = FakeHost(subscriptions: [[proposal], [running]])
            let (swipe, ended) = (PassthroughSubject<Void, Never>(), expectation(description: "The acceptance is over"))
            let (sheets, sheet) = try PaykitActionsUnderWayTests.sheet(
                .review(proposal), answerLimit: .milliseconds(500), model: subscriptions(host),
                swipes: swipe.eraseToAnyPublisher(), acceptanceEnded: { ended.fulfill() }
            )
            let close = try await PaykitActionsUnderWayTests.present(sheet)
            defer { close() }
            await untilRead(host)
            let lists = AsyncStream.makeStream(of: Void.self)
            await host.setSteps(subscriptions: {
                for await _ in lists.stream {}
            })

            swipe.send()
            _ = await recognizedTexts(once: "Subscribed", name: "Subscribed while the lists are read") { sheet.view }

            XCTAssertNotNil(sheets.activeSheetConfiguration)
            XCTAssertNil(ToastWindowManager.shared.currentToast)
            await host.fail(with: failure, isAway: false)
            lists.continuation.finish()
            await fulfillment(of: [ended], timeout: 30)
            try await Task.sleep(for: .milliseconds(200))

            XCTAssertEqual(sheets.activeSheetConfiguration != nil, staysOpen, "\(failure)")
            XCTAssertEqual(ToastWindowManager.shared.currentToast == nil, staysOpen, "\(failure)")
        }
    }

    /// Once the sheet has read its list, which still has the proposal. `swipe` makes its swipe, and `ended` hears the end.
    private func shownReview(
        _ proposal: PaykitSubscription, host: FakeHost, answerLimit: Duration, swipe: PassthroughSubject<Void, Never>,
        ended: XCTestExpectation
    ) async throws -> (SheetViewModel, () -> Void) {
        let (sheets, sheet) = try PaykitActionsUnderWayTests.sheet(
            .review(proposal), answerLimit: answerLimit, model: subscriptions(host), swipes: swipe.eraseToAnyPublisher(),
            acceptanceEnded: { ended.fulfill() }
        )
        let close = try await PaykitActionsUnderWayTests.present(sheet)
        await untilRead(host)
        return (sheets, close)
    }

    private func untilRead(_ host: FakeHost) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while await host.reads == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testARefusedAcceptanceCanBeMadeAgain() async throws {
        let host = try FakeHost(
            subscriptions: [[subscription(1)]], acceptError: WalletError.RetryLater(failure: PaykitFakeFailure(code: "not_now"))
        )
        for count in 1 ... 2 {
            do {
                _ = try await subscriptions(host).accept(subscription(1, status: .open))
                XCTFail("The user hears why")
            } catch is WalletError {}
            let accepted = await host.accepted.count
            XCTAssertEqual(accepted, count)
        }
    }

    /// Paykit answers one call after the other, so a list waits for one that waits for the server.
    func testAScreenShowsWhatTheAppReadLastUntilItsOwnListIsThere() async throws {
        let (before, now) = try (subscription(1), subscription(2))
        let app = requests(FakeHost(subscriptions: [[before]]))
        await app.load()
        XCTAssertEqual(app.subscriptions.map(\.id), [before.id])
        let host = FakeHost(subscriptions: [[now]], holdsFirst: true)
        let model = subscriptions(host)

        let loading = Task { await model.load() }
        while await host.reads == 0 {
            await Task.yield()
        }
        XCTAssertEqual(model.shown(before: app.subscriptions).map(\.id), [before.id])

        await host.release()
        await loading.value
        XCTAssertEqual(model.shown(before: app.subscriptions).map(\.id), [now.id])
    }

    func testCancelingASubscriptionEndsTheOneItNames() async throws {
        let created = order(2, frequency: .monthly)
        let host = FakeHost(sent: [created])
        let model = subscriptions(host)

        try await model.cancel(subscription(1))
        try await model.cancel(XCTUnwrap(PaykitSubscription(created)))

        let (ended, declined) = await (host.ended, host.declined)
        let canceledSent = await host.canceledSent
        XCTAssertEqual(ended, [recurring(1).id])
        XCTAssertEqual(declined, [], "Paykit rejects no accepted subscription")
        XCTAssertEqual(canceledSent, [created.id], "Deleting one the user created cancels the request sent")
    }

    // MARK: Payments

    func testPaymentRequestsListOnlyOneTimeSentRequests() async {
        let oneTime = order(1)
        let model = requests(FakeHost(sent: [oneTime, order(2, frequency: .monthly)]))

        await model.load()

        XCTAssertEqual((model.active + model.history).map(\.id), [.sent(oneTime.id)], "A sent subscription shows only under Subscriptions")
    }

    func testAPeriodWhosePaymentNeedsCheckingIsMarkedAloneAmongItsSubscriptionsPeriods() async throws {
        let periods = payments(1)
        XCTAssertEqual(periods.count, 2)
        try checks.save(PaykitPaymentCheck(
            attemptId: "a1", requestHash: periods[0].requestId.requestHash, periodStart: periods[0].id.periodStart, activity: nil
        ))
        let model = requests(FakeHost(incoming: periods))

        await model.load()

        XCTAssertEqual(periods.map { model.obstacle(toPaying: $0.id) }, [.mayBePaid, nil], "The other period can still be paid")
        XCTAssertEqual(model.pending.map(\.id), [.incoming(periods[1].id)])
    }

    /// Its attempt stays open once the payment method can't say whether it paid, so Paykit still calls the period being paid.
    func testAPeriodStillBeingPaidNeedsCheckingOnceItsPaymentEndedUnclear() async throws {
        var request = recurring(1)
        let due = payments(1)[0]
        request.periods = try [PeriodView(
            record: Data([9]), billingPeriod: XCTUnwrap(due.period), details: [], paid: false, recordUnread: false, mayBePaid: true,
            beingPaidHere: true,
            credited: false, receipt: nil, allowance: nil, proofJson: nil
        )]
        let periods = PaykitIncomingRequest.requests(request, payee: payee, payments: [], now: Date(paykitMs: startMs + 90_000_000))
        let model = requests(FakeHost(incoming: periods))

        await model.load()
        XCTAssertEqual(model.obstacle(toPaying: due.id), .beingPaid)
        XCTAssertEqual(model.entry(.incoming(due.id))?.statusText, t("wallet__payment_request_status_pending"))

        try checks.save(PaykitPaymentCheck(
            attemptId: "a1", requestHash: due.requestId.requestHash, periodStart: due.id.periodStart, activity: nil
        ))
        await model.load()
        XCTAssertEqual(model.obstacle(toPaying: due.id), .mayBePaid)
        XCTAssertEqual(model.entry(.incoming(due.id))?.statusText, t("wallet__payment_request_needs_check"))
    }

    func testDismissingAPeriodLeavesItsSubscriptionRunning() async throws {
        let due = payments(1)[0]
        let host = FakeHost()

        try await requests(host).decline(due)

        let dismissed = await host.dismissed
        let (ended, declined) = await (host.ended, host.declined)
        XCTAssertEqual(dismissed, [due.id])
        XCTAssertEqual(ended + declined, [], "A subscription is never canceled by dismissing its payment")
    }

    func testASubscriptionThatHadEndedSaysSoAndClosesItsSheetAsNoOtherFailureDoes() {
        defer { ToastWindowManager.shared.hideToast() }
        for (error, description, isClosed) in [
            (PaykitRequestsError.requestUnavailable, "wallet__payment_request_unavailable", true),
            (PaykitRequestsError.requestExpired, "wallet__payment_request_expired", true),
            (WalletError.RetryLater(failure: PaykitFakeFailure(code: "conflict")), "other__try_again", false),
        ] as [(Error, String, Bool)] {
            ToastWindowManager.shared.hideToast()
            var closes = 0

            SubscriptionSheet.report(error, app: AppViewModel()) { _ in closes += 1 }

            XCTAssertEqual(ToastWindowManager.shared.currentToast?.description, t(description))
            XCTAssertEqual(closes, isClosed ? 1 : 0, description)
        }
    }

    func testAProposalWhoseDeliveryFailedDoesNotReadAsSent() {
        let sent = SubscriptionProposalSentView.content(for: .sent)
        XCTAssertEqual(LocalizationHelper.inEnglish { t(sent.title) }, "Sent")
        XCTAssertEqual(sent.image, "check")
        let queued = SubscriptionProposalSentView.content(for: .queued)
        XCTAssertEqual(LocalizationHelper.inEnglish { t(queued.title) }, "Queued")
        XCTAssertEqual(queued.image, "hourglass")
        let sending = SubscriptionProposalSentView.content(for: .sending)
        XCTAssertEqual(LocalizationHelper.inEnglish { t(sending.headline) }, "Sending\n<accent>Proposal</accent>")

        let failed = SubscriptionProposalSentView.content(for: .failed)
        XCTAssertEqual(LocalizationHelper.inEnglish { t(failed.title) }, "Subscription")
        XCTAssertEqual(failed.image, "cross")
        XCTAssertEqual(LocalizationHelper.inEnglish { t(failed.headline) }, "Failed To Send")
        XCTAssertEqual(failed.description, "wallet__payment_request_status_unavailable")
    }

    func testASubscriptionListsItsOwnPaidPeriodsNewestFirst() async throws {
        let periods = payments(1, paid: true)
        let model = requests(FakeHost(incoming: periods + payments(2, paid: true)))
        await model.load()

        XCTAssertEqual(try model.payments(of: subscription(1)).map(\.entry.id), [.incoming(periods[1].id), .incoming(periods[0].id)])

        try checks.save(PaykitPaymentCheck(
            attemptId: "a1", requestHash: periods[1].requestId.requestHash, periodStart: periods[1].id.periodStart, activity: nil
        ))
        await model.load()
        XCTAssertEqual(
            try model.payments(of: subscription(1)).map(\.entry.id), [.incoming(periods[1].id), .incoming(periods[0].id)],
            "One that reads as paid is, also where a check for it is kept"
        )
    }
}
