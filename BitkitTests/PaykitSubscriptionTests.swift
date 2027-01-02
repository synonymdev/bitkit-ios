@testable import Bitkit
import Foundation
import Paykit
import XCTest

/// What the subscription screens show and which payments they ask for, on requests as Paykit and the kept orders give them.
final class PaykitSubscriptionTests: XCTestCase {
    private let january = "2027-01-01T08:00:00Z"
    private let february = "2027-02-01T08:00:00Z"
    private let march = "2027-03-01T08:00:00Z"
    private let april = "2027-04-01T08:00:00Z"
    private let june = "2027-06-01T08:00:00Z"

    private func date(_ text: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: text))
    }

    private func period(_ start: String, _ end: String) throws -> BillingPeriod {
        try BillingPeriod(startsAt: date(start).paykitMs, endsAt: date(end).paykitMs)
    }

    private func recurrence(
        every: UInt64 = 1,
        unit: RecurrenceUnit = .month,
        startsAt: String = "2027-01-01T08:00:00Z",
        endsAt: String? = nil
    ) throws -> Recurrence {
        let start = try date(startsAt).paykitMs
        return try Recurrence(every: every, unit: unit, anchor: start, startsAt: start, endsAt: endsAt.map { try date($0).paykitMs })
    }

    private func recurringRequest(
        _ status: RecurringRequestStatus,
        hash: UInt8 = 1,
        amount: Amount = PaykitBitcoin.amount(sats: 1200),
        recurrence: Recurrence? = nil,
        paid: [BillingPeriod] = [],
        unpaid: [PeriodView] = [],
        proposalExpiresAt: String? = nil,
        periodDeadlineS: UInt64? = nil,
        acceptedEndpoints: [String]? = nil,
        label: String? = nil,
        metadata: String? = nil
    ) throws -> RecurringRequest {
        try RecurringRequest(
            id: RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([hash]),
            amount: amount, paymentReference: "Gym", label: label, proposalExpiresAtMs: proposalExpiresAt.map { try date($0).paykitMs },
            acceptanceCreatedAtMs: nil, periodDeadlineS: periodDeadlineS, acceptedEndpointIdentifiers: acceptedEndpoints,
            metadataJson: metadata.map { Data($0.utf8) }, status: status,
            recurrence: recurrence ?? self.recurrence(), periods: paid.map { record($0, paid: true) } + unpaid
        )
    }

    private func record(_ period: BillingPeriod, paid: Bool, mayBePaid: Bool = false, beingPaidHere: Bool = false) -> PeriodView {
        PeriodView(
            record: Data([9]), billingPeriod: period, details: [], paid: paid, recordUnread: false, mayBePaid: mayBePaid,
            beingPaidHere: beingPaidHere,
            credited: false, receipt: nil, allowance: nil, proofJson: nil
        )
    }

    /// A subscription the user pays.
    private func paid(
        _ status: RecurringRequestStatus,
        hash: UInt8 = 1,
        amount: Amount = PaykitBitcoin.amount(sats: 1200),
        recurrence: Recurrence? = nil,
        paid: [BillingPeriod] = [],
        proposalExpiresAt: String? = nil,
        canceledBy: StoppedBy? = .payer
    ) throws -> PaykitSubscription {
        var request = try recurringRequest(
            status, hash: hash, amount: amount, recurrence: recurrence, paid: paid, proposalExpiresAt: proposalExpiresAt
        )
        request.stoppedBy = status == .cancelled ? canceledBy : nil
        return try XCTUnwrap(PaykitSubscription(request, payee: "pubkypayee"))
    }

    /// A monthly subscription the user created.
    private func created(
        _ status: PaykitSentRequest.Status,
        paid: [BillingPeriod] = [],
        submitted: [BillingPeriod] = [],
        expiresAt: String? = nil,
        requestHash: Data? = nil,
        record: Data? = nil,
        msgId: String? = nil
    ) throws -> PaykitSubscription {
        var order = try PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 1200, note: "Gym", createdAt: date(january), expiresAt: expiresAt.map(date),
            invoice: nil, address: nil, requestHash: requestHash, record: record, status: status
        )
        order.frequency = .monthly
        order.msgId = msgId
        order.paidPeriods = paid.map { .init(startsAt: $0.startsAt, endsAt: $0.endsAt) }
        order.submittedPeriods = submitted.map { .init(startsAt: $0.startsAt, endsAt: $0.endsAt) }
        return try XCTUnwrap(PaykitSubscription(order))
    }

    /// The payments a recurring request asks for.
    private func payments(
        _ request: RecurringRequest,
        acceptedAt: String? = nil,
        attempts: [PaymentEntry] = [],
        now: String
    ) throws -> [PaykitIncomingRequest] {
        var request = request
        request.acceptanceCreatedAtMs = try acceptedAt.map { try date($0).paykitMs }
        return try PaykitIncomingRequest.requests(request, payee: "pubkypayee", payments: attempts, now: date(now))
    }

    private func attempt(_ period: BillingPeriod, stage: PaymentStage, paidByMethod: Bool = false) -> PaymentEntry {
        PaymentEntry(
            attemptId: "a1", attempt: PaykitFakeDoubtfulAttempt("a1"), obligation: Data([1]), payee: Data(repeating: 3, count: 32),
            requestHash: Data(repeating: 1, count: 32), period: period, allowance: nil, amount: PaykitBitcoin.amount(sats: 1200),
            endpoint: PaykitBitcoin.lightningBolt11, stage: stage, commitPending: false, restored: false, paidByMethod: paidByMethod,
            proofJson: nil, recordHeld: false, paid: nil, rate: nil, receipt: nil
        )
    }

    private func expires(_ text: String) throws -> String {
        try t("subscriptions__expires_date", variables: ["date": date(text).formatted(.dateTime.month(.wide).day())])
    }

    // MARK: Payments due

    func testEveryUnpaidPeriodSinceTheSubscriptionIsAskedFor() throws {
        let request = try recurringRequest(.subscribed, paid: [period(january, february)])

        let requests = try payments(request, acceptedAt: "2027-01-10T08:00:00Z", now: "2027-04-15T08:00:00Z")

        XCTAssertEqual(requests.map(\.period), try [
            period(january, february), period(february, march), period(march, april), period(april, "2027-05-01T08:00:00Z"),
        ])
        XCTAssertEqual(requests.map(\.status), [.paid, .payable, .payable, .payable])
        XCTAssertEqual(Set(requests.map(\.id)).count, 4, "Each period is a payment of its own")
        XCTAssertEqual(Set(requests.map(\.titleKey)), ["subscriptions__subscription"])
    }

    func testPeriodsBeforeTheSubscriptionWasAcceptedAreNotAskedFor() throws {
        let request = try recurringRequest(.subscribed)

        let requests = try payments(request, acceptedAt: "2027-03-10T08:00:00Z", now: "2027-04-15T08:00:00Z")

        XCTAssertEqual(requests.map(\.period), try [period(march, april), period(april, "2027-05-01T08:00:00Z")])
    }

    func testWithoutAnAcceptanceTimeTheFirstPeriodPaidIsWhereAskingStarts() throws {
        let paidOnce = try recurringRequest(.subscribed, paid: [period(february, march)])
        XCTAssertEqual(try payments(paidOnce, now: "2027-04-15T08:00:00Z").map(\.status), [.paid, .payable, .payable])

        let neverPaid = try recurringRequest(.subscribed)
        XCTAssertEqual(
            try payments(neverPaid, now: "2027-04-15T08:00:00Z").map(\.period), try [period(april, "2027-05-01T08:00:00Z")]
        )
    }

    func testASubscriptionThatHasNotStartedAsksForNothing() throws {
        XCTAssertTrue(try payments(recurringRequest(.subscribed), acceptedAt: "2026-12-01T08:00:00Z", now: "2026-12-15T08:00:00Z").isEmpty)
    }

    func testAPaidSubscriptionPeriodStaysPaidWhileTheNextUnpaidOneIsDue() throws {
        let first = try period(january, february)
        let request = try recurringRequest(.subscribed, paid: [first])

        XCTAssertEqual(try payments(request, acceptedAt: january, now: "2027-01-15T08:00:00Z").map(\.status), [.paid])
        let later = try payments(request, acceptedAt: january, now: "2027-02-15T08:00:00Z")
        XCTAssertEqual(later.filter(\.isPayable).map(\.period), try [period(february, march)])
    }

    func testEndedSubscriptionKeepsItsUnpaidPeriodAvailable() throws {
        let request = try recurringRequest(.ended, recurrence: recurrence(endsAt: "2027-01-10T08:00:00Z"))

        let requests = try payments(request, acceptedAt: january, now: "2027-01-15T08:00:00Z")

        XCTAssertEqual(requests.map(\.status), [.payable])
        XCTAssertEqual(requests.first?.period, try period(january, february), "Paykit v0.2 keeps the last period whole")
    }

    func testCanceledSubscriptionAsksForNoPayment() throws {
        let request = try recurringRequest(.cancelled, paid: [period(january, february)])

        let requests = try payments(request, acceptedAt: january, now: "2027-04-15T08:00:00Z")

        XCTAssertEqual(requests.map(\.status), [.paid], "Only what was paid stays in the history")
        XCTAssertTrue(try payments(recurringRequest(.cancelled), acceptedAt: january, now: "2027-04-15T08:00:00Z").isEmpty)
    }

    func testAnInFlightSubscriptionPaymentIsNotOfferedOrMarkedPaid() throws {
        let first = try period(january, february)
        let second = try period(february, march)
        let request = try recurringRequest(.subscribed, unpaid: [record(first, paid: false)])
        for stage: PaymentStage in [.recorded, .attempted, .paying, .railPaid, .railFailed] {
            let requests = try payments(request, acceptedAt: january, attempts: [attempt(first, stage: stage)], now: "2027-02-15T08:00:00Z")

            XCTAssertEqual(requests.map(\.status), [.beingPaid, .payable], "\(stage)")
            XCTAssertEqual(requests.filter(\.isPayable).map(\.period), [second], "The other periods can still be paid")
        }
    }

    func testAFailedSubscriptionPaymentCanBePaidAgain() throws {
        let first = try period(january, february)
        let request = try recurringRequest(.subscribed, unpaid: [record(first, paid: false)])

        let failed = try payments(request, acceptedAt: january, attempts: [attempt(first, stage: .finished)], now: "2027-01-15T08:00:00Z")
        XCTAssertEqual(failed.map(\.status), [.payable])
        let paid = try payments(
            request, acceptedAt: january, attempts: [attempt(first, stage: .finished, paidByMethod: true)], now: "2027-01-15T08:00:00Z"
        )
        XCTAssertEqual(paid.map(\.status), [.paid])
    }

    func testAnAttemptThisWalletDoesNotKnowLeavesItsPeriodPending() throws {
        let first = try period(january, february)
        let request = try recurringRequest(.subscribed, unpaid: [record(first, paid: false, mayBePaid: true)])

        let requests = try payments(request, acceptedAt: january, now: "2027-02-15T08:00:00Z")

        XCTAssertEqual(requests.map(\.status), [.mayBePaid, .payable], "As after a restore: it may have been paid")
    }

    func testAPeriodWhoseOpenPaymentIsInDoubtSaysThatItMayBePaid() throws {
        let first = try period(january, february)
        let request = try recurringRequest(.subscribed, unpaid: [record(first, paid: false, mayBePaid: true)])

        let restored = try payments(request, acceptedAt: january, attempts: [attempt(first, stage: .attempted)], now: "2027-01-15T08:00:00Z")
        XCTAssertEqual(restored.map(\.status), [.mayBePaid], "The attempt stays open after a restore, and nothing is under way")
        XCTAssertEqual(restored.map { PaymentRequestDisplay.statusKey($0.status) }, ["wallet__payment_request_needs_check"])

        let paid = try payments(
            request, acceptedAt: january, attempts: [attempt(first, stage: .finished, paidByMethod: true)], now: "2027-01-15T08:00:00Z"
        )
        XCTAssertEqual(paid.map(\.status), [.paid])
    }

    /// Paykit says of a period this wallet is paying that it may be paid too.
    func testAPeriodThisWalletIsPayingIsInNoDoubt() throws {
        let first = try period(january, february)
        let cases: [(name: String, record: PeriodView, attempts: [PaymentEntry], status: PaykitIncomingRequest.Status)] = [
            ("running", record(first, paid: false, mayBePaid: true, beingPaidHere: true), [attempt(first, stage: .paying)], .beingPaid),
            (
                "running after a restart", record(first, paid: false, mayBePaid: true, beingPaidHere: true),
                [attempt(first, stage: .attempted)], .beingPaid
            ),
            ("before its attempt is listed", record(first, paid: false, mayBePaid: true, beingPaidHere: true), [], .beingPaid),
            (
                "paid with its record missing", record(first, paid: false, mayBePaid: true, beingPaidHere: true),
                [attempt(first, stage: .railPaid, paidByMethod: true)], .beingPaid
            ),
            (
                "paid before a restore, with its record missing", record(first, paid: false, mayBePaid: true),
                [attempt(first, stage: .finished, paidByMethod: true)], .paid
            ),
            ("restored", record(first, paid: false, mayBePaid: true), [attempt(first, stage: .attempted)], .mayBePaid),
            ("failed after it had shown as running", record(first, paid: false, mayBePaid: true), [attempt(first, stage: .finished)], .mayBePaid),
            ("paid", record(first, paid: true), [attempt(first, stage: .finished, paidByMethod: true)], .paid),
        ]
        for (name, record, attempts, status) in cases {
            let request = try recurringRequest(.subscribed, unpaid: [record])
            let shown = try payments(request, acceptedAt: january, attempts: attempts, now: "2027-01-15T08:00:00Z")
            XCTAssertEqual(shown.map(\.status), [status], name)
        }
    }

    func testAPeriodCannotBePaidAfterItsDeadline() throws {
        let request = try recurringRequest(.subscribed, periodDeadlineS: 86400)

        let requests = try payments(request, acceptedAt: january, now: "2027-02-01T09:00:00Z")

        XCTAssertEqual(requests.map(\.expiresAt), try [date("2027-01-02T08:00:00Z"), date("2027-02-02T08:00:00Z")])
        XCTAssertEqual(try requests.map { try $0.shown(beingPaid: [], at: date("2027-02-01T09:00:00Z")).status }, [.expired, .payable])
    }

    func testARestoredSubscriptionStaysAcceptedWhilePaykitHoldsIt() throws {
        var held = try recurringRequest(.held)
        XCTAssertEqual(PaykitSubscription(held, payee: "pubkypayee")?.lifecycleState, .proposed)

        held.acceptanceCreatedAtMs = try date(january).paykitMs
        XCTAssertEqual(PaykitSubscription(held, payee: "pubkypayee")?.lifecycleState, .activeRecurring)
        XCTAssertEqual(try payments(held, acceptedAt: january, now: "2027-01-15T08:00:00Z").map(\.status), [.held])
    }

    func testAProposalAsksForNoPayment() throws {
        for status: RecurringRequestStatus in [.open, .held, .rejected, .cancelled, .expired, .unrecorded, .blocked, .divergent] {
            XCTAssertTrue(try payments(recurringRequest(status), now: "2027-02-15T08:00:00Z").isEmpty, "\(status)")
        }
    }

    func testOnlyAProposalBitkitCanPayCanBeAccepted() throws {
        let now = try date("2027-01-15T08:00:00Z")
        func proposal(_ endpoints: [String]?, unit: RecurrenceUnit = .month, asset: String = "btc") throws -> PaykitSubscription {
            try XCTUnwrap(PaykitSubscription(recurringRequest(
                .open, amount: Amount(asset: asset, value: "1"), recurrence: recurrence(unit: unit), proposalExpiresAt: february,
                acceptedEndpoints: endpoints
            ), payee: "pubkypayee"))
        }
        let known = [PaykitBitcoin.lightningBolt11, "btc-regtest-p2wpkh"]

        XCTAssertEqual(try proposal(known + ["doge-main"]).acceptedPaymentEndpointIdentifiers, known)
        XCTAssertTrue(try proposal(known).isProposalActionable(at: now))
        XCTAssertTrue(try proposal(nil).isProposalActionable(at: now), "Terms that name no method take any")
        XCTAssertEqual(try proposal(nil, asset: "usdt").acceptedPaymentEndpointIdentifiers, [PaykitUsdt.identifier])
        XCTAssertFalse(try proposal(["doge-main"]).isProposalActionable(at: now), "None of its methods is Bitkit's")
        XCTAssertFalse(try proposal([]).isProposalActionable(at: now), "An empty list is not any method")
        XCTAssertFalse(try proposal(known, unit: .hour).isProposalActionable(at: now))
        XCTAssertFalse(try proposal(known).isProposalActionable(at: date(february)), "Expired")
        XCTAssertFalse(try paid(.subscribed).isProposalActionable(at: now))
    }

    func testOnlyMethodsItsPriceCanBePaidByAreOffered() throws {
        let bitcoin = [PaykitBitcoin.lightningBolt11, "btc-regtest-p2wpkh"]
        let all = bitcoin + [PaykitUsdt.identifier]
        func offered(_ asset: String, _ conversion: RequestConversion?, accepted: [String]? = nil) throws -> [String]? {
            var request = try recurringRequest(.open, amount: Amount(asset: asset, value: "1"), acceptedEndpoints: accepted ?? all)
            request.conversion = conversion
            return PaykitSubscription(request, payee: "pubkypayee")?.acceptedPaymentEndpointIdentifiers
        }
        func fixed(_ assets: String...) -> RequestConversion {
            .fixed(rates: assets.map { ConversionRate(asset: $0, value: "2") })
        }

        XCTAssertEqual(try offered("btc", nil), bitcoin, "Paykit takes no market rate")
        XCTAssertEqual(try offered("btc", fixed("usdt")), all)
        XCTAssertEqual(try offered("btc", fixed("usdt-arbitrum")), all)
        XCTAssertEqual(try offered("btc", fixed("usdt-polygon")), bitcoin, "That rate is for another chain")
        XCTAssertEqual(try offered("btc", .perPeriod), all)
        XCTAssertEqual(try offered("usd", nil), [])
        XCTAssertEqual(try offered("usd", fixed("usdt")), [PaykitUsdt.identifier])
        XCTAssertEqual(try offered("usd", fixed("btc-lightning", "usdt")), [PaykitBitcoin.lightningBolt11, PaykitUsdt.identifier])
        XCTAssertEqual(try offered("usdt", fixed("btc")), [PaykitUsdt.identifier], "Bitkit pays a price in USDT only in USDT")
        XCTAssertEqual(try offered("usdt", fixed("btc"), accepted: bitcoin), [])
    }

    func testAMethodThatPaysOnlyOnceIsNotOfferedForEveryPeriod() throws {
        let lnurl = PaykitBitcoin.lightningLnurl
        let endpoints = [PaykitBitcoin.lightningBolt11, lnurl, "btc-regtest-p2wpkh", PaykitUsdt.identifier]
        func offered(_ named: [String], perPeriod: Bool = false) throws -> PaykitSubscription {
            var request = try recurringRequest(.open)
            request.conversion = .fixed(rates: [ConversionRate(asset: "usdt", value: "2")])
            request.destination = .endpoints(endpoints: named.map { ListEndpoint(identifier: $0, payload: "payload") })
            request.perPeriodEndpoints = perPeriod
            return try XCTUnwrap(PaykitSubscription(request, payee: "pubkypayee"))
        }
        let now = try date(january)

        XCTAssertEqual(try offered(endpoints).acceptedPaymentEndpointIdentifiers, [lnurl, PaykitUsdt.identifier])
        let once = try offered([PaykitBitcoin.lightningBolt11, "btc-regtest-p2wpkh"])
        XCTAssertFalse(once.isProposalActionable(at: now), "Its second payment would have nowhere to go")
        XCTAssertTrue(try offered([PaykitBitcoin.lightningBolt11], perPeriod: true).isProposalActionable(at: now), "Each period names its own")
    }

    @MainActor
    func testAShownPeriodIsRememberedOnItsOwn() throws {
        let requests = try payments(recurringRequest(.subscribed), acceptedAt: january, now: "2027-02-15T08:00:00Z")
        let oneTime = PaykitIncomingRequest.ID(request: requests[0].requestId)

        for id in requests.map(\.id) + [oneTime] {
            XCTAssertEqual(PaykitShownRequests.requestId(PaykitShownRequests.text(id)), id)
        }
        XCTAssertEqual(PaymentRequestPresenter.unshown(requests, shown: [requests[0].id]).map(\.id), [requests[1].id], "The next period opens too")
    }

    func testAPaymentCheckIsForItsOwnPeriod() throws {
        let requests = try payments(recurringRequest(.subscribed), acceptedAt: january, now: "2027-02-15T08:00:00Z")
        let check = PaykitPaymentCheck(
            attemptId: "a1", requestHash: requests[0].requestId.requestHash, periodStart: requests[0].period?.startsAt, activity: nil
        )

        XCTAssertEqual(requests.map(check.isFor), [true, false])
    }

    // MARK: Dates and status

    func testAReviewSaysHowOftenASubscriptionIsDue() throws {
        XCTAssertEqual(try SubscriptionFrequency.title(recurrence()), t("subscriptions__monthly_subscription"))
        for (unit, key) in [
            (RecurrenceUnit.day, "subscriptions__every_days"), (.week, "subscriptions__every_weeks"), (.month, "subscriptions__every_months"),
            (.year, "subscriptions__every_years"),
        ] {
            XCTAssertEqual(try SubscriptionFrequency.title(recurrence(every: 3, unit: unit)), t(key, variables: ["count": "3"]))
        }
        XCTAssertEqual(try SubscriptionFrequency.title(recurrence(unit: .hour)), t("subscriptions__unsupported_frequency"))
    }

    func testExpiredSubscriptionEndDateFallsBackToLastPaidPeriod() throws {
        let openEnded = try created(.accepted, paid: [period(january, february), period(february, march)])

        XCTAssertEqual(subscriptionEndDate(subscription: openEnded), try date(march))
    }

    func testSubscriptionEndDatePrefersItsOwnEndDateOverPaidPeriods() throws {
        let fixedEnd = try paid(.subscribed, recurrence: recurrence(endsAt: june), paid: [period(january, february)])

        XCTAssertEqual(subscriptionEndDate(subscription: fixedEnd), try date(june))
    }

    func testCanceledSubscriptionStaysActiveUntilItsPaidPeriodEnds() throws {
        let canceled = try paid(.cancelled, paid: [period(january, february)])
        let now = try date("2027-01-15T08:00:00Z")
        let paidThrough = try date(february)

        XCTAssertEqual(canceled.statusLabel(at: now), t("subscriptions__active"))
        XCTAssertEqual(canceled.rowSubtitle(at: now), try expires(february))
        XCTAssertEqual(canceled.timingTitle(at: now), t("subscriptions__expires"))
        XCTAssertTrue(canceled.showsTiming(at: now))
        XCTAssertFalse(canceled.canCancel(at: now))

        XCTAssertEqual(canceled.statusLabel(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(canceled.rowSubtitle(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(canceled.timingTitle(at: paidThrough), t("subscriptions__expired"))
    }

    func testASubscriptionWhoseCancelIsNotRecordedReadsPendingAlsoOnceItsPaidPeriodEnded() throws {
        let canceled = try paid(.cancelled, paid: [period(january, february)], canceledBy: nil)

        for day in try [date("2027-01-15T08:00:00Z"), date(february)] {
            XCTAssertEqual(canceled.statusLabel(at: day), t("subscriptions__pending"), "\(day)")
            XCTAssertEqual(canceled.rowSubtitle(at: day), t("subscriptions__pending"), "\(day)")
            XCTAssertFalse(canceled.showsTiming(at: day), "\(day)")
        }
    }

    func testAnUnrecordedCancelReadsPendingAlsoForAnUnsupportedFrequency() throws {
        let canceled = try paid(.cancelled, recurrence: recurrence(unit: .hour), paid: [period(january, february)], canceledBy: nil)

        XCTAssertEqual(try canceled.rowSubtitle(at: date("2027-01-15T08:00:00Z")), t("subscriptions__pending"))
    }

    func testCanceledSubscriptionMovesFromActiveToExpiredSectionAtThePaidThroughDate() throws {
        let canceled = try paid(.cancelled, paid: [period(january, february)])
        let now = try date("2027-01-15T08:00:00Z")
        let paidThrough = try date(february)

        var sections = subscriptionSections(subscriptions: [canceled], now: now)
        XCTAssertEqual(sections.active.map(\.id), [canceled.id])
        XCTAssertTrue(sections.expired.isEmpty)
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [canceled], now: now).first?.atomic, 1200)

        sections = subscriptionSections(subscriptions: [canceled], now: paidThrough)
        XCTAssertTrue(sections.active.isEmpty)
        XCTAssertEqual(sections.expired.map(\.id), [canceled.id])
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [canceled], now: paidThrough).first?.atomic, 0)
    }

    func testCanceledSubscriptionEndsAtItsLastPaidPeriodWhateverItsFixedEndDate() throws {
        let canceled = try paid(.cancelled, recurrence: recurrence(endsAt: june), paid: [period(january, february)])
        let beforePaidThrough = try date("2027-01-15T08:00:00Z")
        let paidThrough = try date(february)

        XCTAssertEqual(subscriptionEndDate(subscription: canceled), paidThrough)
        XCTAssertEqual(canceled.statusLabel(at: beforePaidThrough), t("subscriptions__active"))
        XCTAssertEqual(canceled.timingTitle(at: beforePaidThrough), t("subscriptions__expires"))
        XCTAssertEqual(subscriptionNextTransitionDate(subscriptions: [canceled], now: beforePaidThrough), paidThrough)

        XCTAssertEqual(canceled.statusLabel(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(canceled.timingTitle(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(canceled.rowSubtitle(at: paidThrough), try expires(february))
        XCTAssertTrue(subscriptionSections(subscriptions: [canceled], now: paidThrough).active.isEmpty)
        XCTAssertEqual(subscriptionSections(subscriptions: [canceled], now: paidThrough).expired.map(\.id), [canceled.id])
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [canceled], now: paidThrough).first?.atomic, 0)
    }

    func testCanceledSubscriptionCreatedByTheUserStaysCreatedUntilPaidThroughThenExpires() throws {
        let canceled = try created(.cancelled, paid: [period(january, february)])
        let now = try date("2027-01-15T08:00:00Z")
        let paidThrough = try date(february)

        var sections = subscriptionSections(subscriptions: [canceled], now: now)
        XCTAssertEqual(sections.created.map(\.id), [canceled.id])
        XCTAssertTrue(sections.active.isEmpty)
        XCTAssertTrue(sections.expired.isEmpty)
        XCTAssertEqual(canceled.statusLabel(at: now), t("subscriptions__active"))
        XCTAssertEqual(canceled.rowSubtitle(at: now), try expires(february))
        XCTAssertEqual(canceled.timingTitle(at: now), t("subscriptions__expires"))
        XCTAssertEqual(subscriptionNextTransitionDate(subscriptions: [canceled], now: now), paidThrough)
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [canceled], now: now).first?.atomic, 0)
        XCTAssertFalse(canceled.canCancel(at: now))

        sections = subscriptionSections(subscriptions: [canceled], now: paidThrough)
        XCTAssertTrue(sections.created.isEmpty)
        XCTAssertTrue(sections.active.isEmpty)
        XCTAssertEqual(sections.expired.map(\.id), [canceled.id])
        XCTAssertEqual(canceled.statusLabel(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(canceled.timingTitle(at: paidThrough), t("subscriptions__expired"))
    }

    func testCanceledCreatorSubscriptionWithoutPaymentsStaysUnlisted() throws {
        let sections = try subscriptionSections(subscriptions: [created(.cancelled)], now: date("2027-01-15T08:00:00Z"))

        XCTAssertTrue(sections.created.isEmpty)
        XCTAssertTrue(sections.active.isEmpty)
        XCTAssertTrue(sections.expired.isEmpty)
    }

    func testCanceledSubscriptionTimerFlipsAtThePaidThroughDate() throws {
        let canceled = try paid(.cancelled, paid: [period(january, february)])

        XCTAssertEqual(try subscriptionNextTransitionDate(subscriptions: [canceled], now: date("2027-01-15T08:00:00Z")), try date(february))
    }

    func testCanceledSubscriptionWithoutPaidPeriodIsExpiredWithoutEndDate() throws {
        let canceled = try paid(.cancelled)
        let now = try date("2027-01-15T08:00:00Z")

        XCTAssertNil(subscriptionEndDate(subscription: canceled))
        XCTAssertFalse(canceled.showsTiming(at: now))
        XCTAssertEqual(canceled.statusLabel(at: now), t("subscriptions__expired"))
        XCTAssertEqual(canceled.rowSubtitle(at: now), t("subscriptions__expired"))
        XCTAssertNil(subscriptionNextTransitionDate(subscriptions: [canceled], now: now))
    }

    func testRejectedSubscriptionWithFutureEndDateStaysExpired() throws {
        let rejected = try paid(.rejected, recurrence: recurrence(endsAt: june))
        let now = try date("2027-01-15T08:00:00Z")

        XCTAssertEqual(rejected.statusLabel(at: now), t("subscriptions__expired"))
        XCTAssertEqual(rejected.timingTitle(at: now), t("subscriptions__expired"))
    }

    func testActiveAndEndedSubscriptionsKeepTheirStatusAndTiming() throws {
        let now = try date("2027-01-15T08:00:00Z")
        let openEnded = try paid(.subscribed)
        let fixedEnd = try paid(.subscribed, recurrence: recurrence(endsAt: june))
        let ended = try paid(.ended, recurrence: recurrence(endsAt: "2027-01-10T08:00:00Z"))

        XCTAssertEqual(openEnded.statusLabel(at: now), t("subscriptions__active"))
        XCTAssertEqual(openEnded.timingTitle(at: now), t("subscriptions__renews"))
        XCTAssertEqual(fixedEnd.timingTitle(at: now), t("subscriptions__expires"))
        XCTAssertEqual(ended.statusLabel(at: now), t("subscriptions__expired"))
        XCTAssertEqual(ended.timingTitle(at: now), t("subscriptions__expired"))
    }

    func testActiveSubscriptionTransitionUsesNextPeriodBoundary() throws {
        let now = try date("2027-01-15T08:00:00Z")
        let weekly = try paid(.subscribed, recurrence: recurrence(unit: .week))
        let yearly = try paid(.subscribed, recurrence: recurrence(unit: .year))

        XCTAssertEqual(subscriptionNextTransitionDate(subscriptions: [weekly], now: now), try date("2027-01-22T08:00:00Z"))
        XCTAssertEqual(subscriptionNextTransitionDate(subscriptions: [yearly], now: now), try date("2028-01-01T08:00:00Z"))
    }

    func testACanceledCreatorSubscriptionStaysListedWhileAPaymentIsUnconfirmed() throws {
        let now = try date("2027-02-15T08:00:00Z")
        let subscription = try created(.cancelled, submitted: [period(january, february)])

        let sections = subscriptionSections(subscriptions: [subscription], now: now)

        XCTAssertEqual(sections.expired, [subscription])
        XCTAssertTrue(sections.created.isEmpty)
    }

    func testACreatedProposalThatWasNeverSentIsListedAsExpired() throws {
        let now = try date("2027-01-15T08:00:00Z")
        let neverSent = try created(.failed)
        // Paykit kept it and the server then refused it.
        let refused = try created(.failed, requestHash: Data([4]))
        let undelivered = try created(.failed, requestHash: Data([5]), record: Data([6]))

        let sections = subscriptionSections(subscriptions: [neverSent, refused, undelivered], now: now)

        XCTAssertEqual(sections.expired, [neverSent, refused])
        XCTAssertEqual(sections.created, [undelivered], "The payer may have it")
    }

    func testExpiredCreatorSubscriptionsKeepPaidHistoryAccessible() throws {
        let now = try date("2027-02-15T08:00:00Z")
        for hasPayments in [false, true] {
            let subscription = try created(.cancelled, paid: hasPayments ? [period(january, february)] : [])

            XCTAssertFalse(subscription.isCreatedVisible(at: now))
            XCTAssertEqual(subscription.isExpiredVisible(at: now), hasPayments)
            XCTAssertEqual(subscription.paidPeriods.count, hasPayments ? 1 : 0)
            XCTAssertFalse(subscription.canCancel(at: now))
        }
    }

    func testCreatorPendingProposalCanBeDeletedButFixedEndProposalCannot() throws {
        let now = try date("2027-01-15T08:00:00Z")

        XCTAssertTrue(try created(.requested, expiresAt: february).canCancel(at: now))
        XCTAssertTrue(try created(.failed, requestHash: Data([5]), record: Data([6])).canCancel(at: now), "The payer may have it")
        XCTAssertFalse(try created(.failed).canCancel(at: now), "It never went out")
        XCTAssertFalse(try created(.failed, requestHash: Data([5])).canCancel(at: now), "Paykit has no record of it")
        XCTAssertFalse(try paid(.subscribed, recurrence: recurrence(endsAt: june)).canCancel(at: now), "It ends by itself")
    }

    func testSubscriptionDeadlinesExpireWithoutAnotherRefresh() throws {
        let now = try date("2027-01-15T08:00:00Z")
        let deadline = "2027-01-20T08:00:00Z"
        for subscription in try [
            paid(.open, proposalExpiresAt: deadline),
            paid(.open, recurrence: recurrence(endsAt: deadline)),
            created(.requested, expiresAt: deadline),
        ] {
            XCTAssertEqual(subscriptionNextTransitionDate(subscriptions: [subscription], now: now), try date(deadline))
            XCTAssertTrue(subscription.isProposalVisible(at: now))
            XCTAssertFalse(try subscription.isProposalVisible(at: date(deadline)))
        }
    }

    func testASubscriptionWhoseRecordIsDivergentIsNotActiveButCanBeCanceled() throws {
        let now = try date("2027-02-15T08:00:00Z")
        for status: RecurringRequestStatus in [.subscribed, .divergent] {
            var request = try recurringRequest(status, paid: [period(january, february)])
            request.acceptanceCreatedAtMs = try date(january).paykitMs
            request.divergent = true
            let subscription = try XCTUnwrap(PaykitSubscription(request, payee: "pubkypayee"))

            let unavailable = t("wallet__payment_request_status_unavailable")
            XCTAssertEqual(subscription.statusLabel(at: now), unavailable, "\(status)")
            XCTAssertEqual(subscription.rowSubtitle(at: now), unavailable, "\(status)")
            XCTAssertFalse(subscription.showsTiming(at: now), "\(status)")
            XCTAssertTrue(subscription.canCancel(at: now), "\(status)")
            let sections = subscriptionSections(subscriptions: [subscription], now: now)
            XCTAssertTrue(sections.active.isEmpty, "\(status)")
            XCTAssertEqual(sections.expired.map(\.id), [subscription.id], "\(status)")
            XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [subscription], now: now).first?.atomic, 0, "\(status)")
            XCTAssertTrue(PaykitSubscriptionReminders.reminders([subscription], now: now).isEmpty, "\(status)")
            XCTAssertEqual(try payments(request, acceptedAt: january, now: "2027-02-15T08:00:00Z").map(\.status), [.paid], "\(status)")
        }
    }

    func testSubscriptionAcceptanceHistoryDistinguishesRejectedProposalFromCanceledSubscription() throws {
        XCTAssertFalse(try paid(.rejected).wasAccepted)
        XCTAssertTrue(try paid(.cancelled, paid: [period(january, february)]).wasAccepted)
    }

    // MARK: Monthly Cost

    func testMonthlyCostCombinesAssetsUsingTheWalletRate() {
        let now = Date()
        let amounts = [
            PaykitAmount(asset: .btc, atomic: 100_000),
            PaykitAmount(asset: .usd, atomic: 200),
            PaykitAmount(asset: .usdt, atomic: 3_000_000),
        ]
        let rate = PaykitExchangeRate(price: "100000", timestamp: now)
        XCTAssertEqual(subscriptionMonthlyCostSats(amounts: amounts, rate: rate, now: now), 105_000)
        XCTAssertNil(subscriptionMonthlyCostSats(amounts: amounts, rate: nil, now: now))
        XCTAssertEqual(subscriptionMonthlyCostSats(amounts: Array(amounts.prefix(1)), rate: nil, now: now), 100_000)
    }

    func testMonthlySubscriptionCostNormalizesRecurrenceFrequencies() throws {
        let now = try date("2027-01-15T08:00:00Z")
        let cases: [(unit: RecurrenceUnit, every: UInt64, expectedSats: UInt64)] = [
            (.day, 1, 36500),
            (.week, 1, 5200),
            (.month, 1, 1200),
            (.month, 2, 600),
            (.year, 1, 100),
        ]

        for testCase in cases {
            let subscription = try paid(.subscribed, recurrence: recurrence(every: testCase.every, unit: testCase.unit))

            XCTAssertEqual(
                subscriptionMonthlyCosts(subscriptions: [subscription], now: now).first?.atomic,
                testCase.expectedSats,
                "Unexpected monthly cost for every \(testCase.every) \(testCase.unit)"
            )
        }

        let lowCostYearlySubscriptions = try (1 ... 3).map { hash in
            try paid(.subscribed, hash: UInt8(hash), amount: PaykitBitcoin.amount(sats: 10), recurrence: recurrence(unit: .year))
        }
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: lowCostYearlySubscriptions, now: now).first?.atomic, 3)
    }

    func testMonthlySubscriptionCostLeavesOutOneThatPaykitListsAsEnded() throws {
        let now = try date("2027-01-15T08:00:00Z")
        // The phone's clock isn't at the end date yet.
        let endsLater = try recurrence(endsAt: "2027-03-01T08:00:00Z")
        let running = try paid(.subscribed, recurrence: endsLater)
        let ended = try paid(.ended, hash: 2, recurrence: endsLater)

        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [running, ended], now: now).first?.atomic, 1200)
    }

    func testMonthlySubscriptionCostIncludesPaidActiveSubscriptionsOnly() throws {
        let subscriptions = try [
            paid(.subscribed, paid: [period(january, february)]),
            paid(.cancelled, hash: 2),
            paid(.open, hash: 3),
        ]

        XCTAssertEqual(try subscriptionMonthlyCosts(subscriptions: subscriptions, now: date("2027-01-15T08:00:00Z")).first?.atomic, 1200)
    }

    // MARK: Requests and orders

    func testAProposalIsListedUntilItExpires() throws {
        let proposal = try paid(.open, proposalExpiresAt: february)

        XCTAssertTrue(try proposal.isProposalVisible(at: date("2027-01-15T08:00:00Z")))
        XCTAssertEqual(try proposal.statusLabel(at: date("2027-01-15T08:00:00Z")), t("subscriptions__pending"))
        XCTAssertFalse(try proposal.isProposalVisible(at: date(february)))
        XCTAssertFalse(try proposal.isExpiredVisible(at: date(february)), "The user never accepted it")
    }

    /// The phone's clock can run behind the one Paykit goes by.
    func testAProposalPaykitCallsExpiredCantBeAcceptedWhileItIsStillListed() throws {
        let now = try date("2027-01-15T08:00:00Z")
        XCTAssertTrue(try paid(.open, proposalExpiresAt: february).notExpiring().isProposalActionable(at: now))

        let expired = try paid(.expired, proposalExpiresAt: february)
        XCTAssertFalse(expired.isProposalVisible(at: now))
        XCTAssertTrue(expired.isExpired(at: now))

        let kept = expired.notExpiring()
        XCTAssertTrue(kept.isProposalVisible(at: now))
        XCTAssertFalse(kept.isExpired(at: now))
        XCTAssertFalse(kept.isProposalActionable(at: now))
        XCTAssertFalse(kept.canCancel(at: now))
    }

    func testARequestThatCannotBeShownAsASubscriptionIsNotListed() throws {
        for status: RecurringRequestStatus in [.blocked, .unrecorded, .other, .divergent] {
            XCTAssertNil(try PaykitSubscription(recurringRequest(status), payee: "pubkypayee"), "\(status)")
        }
        XCTAssertNil(try PaykitSubscription(recurringRequest(.open, amount: Amount(asset: "doge", value: "1")), payee: "pubkypayee"))
    }

    func testACreatedSubscriptionShowsHowFarItsProposalGot() throws {
        let now = try date("2027-01-15T08:00:00Z")

        XCTAssertEqual(try created(.sending).rowSubtitle(at: now), t("wallet__payment_request_sending"))
        XCTAssertEqual(try created(.sending, msgId: "m1").rowSubtitle(at: now), t("subscriptions__proposal_queued_status"))
        XCTAssertEqual(try created(.requested).rowSubtitle(at: now), t("subscriptions__proposal_sent_status"))
        XCTAssertFalse(try created(.requested).wasAccepted)
        XCTAssertTrue(try created(.requested).canCancel(at: now))

        let accepted = try created(.accepted, paid: [period(january, february)])
        XCTAssertTrue(accepted.wasAccepted)
        XCTAssertEqual(accepted.rowSubtitle(at: now), t("subscriptions__created_summary_single_payment", variables: ["count": "1"]))
        XCTAssertFalse(try created(.declined).isCreatedVisible(at: now))
    }

    func testOnlyACreatedProposalWithoutARecordSaysThatItFailedToSend() throws {
        let now = try date("2027-01-15T08:00:00Z")
        for (requestHash, record, key) in [
            (nil, nil, "settings__support__title_unsuccess"),
            // Paykit kept it and the server then refused it.
            (Data([5]), nil, "settings__support__title_unsuccess"),
            // Its delivery failed, but it may have reached the payer.
            (Data([5]), Data([6]), "wallet__payment_request_status_unavailable"),
        ] as [(Data?, Data?, String)] {
            let failed = try created(.failed, requestHash: requestHash, record: record)
            XCTAssertEqual(failed.rowSubtitle(at: now), t(key))
            XCTAssertEqual(failed.statusLabel(at: now), t(key))
        }
        XCTAssertEqual(try created(.sending).statusLabel(at: now), t("subscriptions__pending"))
        XCTAssertEqual(try created(.requested).statusLabel(at: now), t("subscriptions__pending"))
    }

    func testTheNoteInTheMetadataNamesASubscriptionAndItsPaymentsNeverAShopsLabel() throws {
        for (metadata, label, name) in [
            (#"{"note":" Gym pass ","subscription":{"version":1}}"#, "shop", "Gym pass"), (nil, "shop", nil), (nil, nil, "Gym"),
        ] as [(String?, String?, String?)] {
            let request = try recurringRequest(.subscribed, label: label, metadata: metadata)

            XCTAssertEqual(PaykitSubscription(request, payee: "pubkypayee")?.note, name)
            let due = try payments(request, acceptedAt: january, now: "2027-01-15T08:00:00Z")
            XCTAssertEqual(due.map(\.note), [name ?? ""])
        }
    }

    func testMetadataIsReadAsUntrustedText() throws {
        let metadata = PaykitSubscriptionMetadata(json: Data(
            #"{"note":"Gym","subscription":{"version":1,"description":" Open daily ","benefits":["Sauna"," "],"icon_uri":"pubky://gym/icon"}}"#.utf8
        ))
        XCTAssertEqual(metadata.description, "Open daily")
        XCTAssertEqual(metadata.benefits, ["Sauna"])
        XCTAssertEqual(metadata.iconURI, "pubky://gym/icon")

        let long = String(repeating: "a", count: 2000)
        let subscription: [String: Any] = [
            "version": 1, "description": long, "benefits": Array(repeating: long, count: 20), "icon_uri": "https://example.com/icon",
        ]
        let bounded = try PaykitSubscriptionMetadata(json: JSONSerialization.data(withJSONObject: ["subscription": subscription]))
        XCTAssertEqual(bounded.description?.count, 1024)
        XCTAssertEqual(bounded.benefits.map(\.count), Array(repeating: 160, count: 8))
        XCTAssertNil(bounded.iconURI, "Only a pubky file is ever fetched")

        for json in ["[]", "{", #"{"subscription":{"version":2,"description":"New"}}"#, #"{"subscription":"Gym"}"#] {
            let unread = PaykitSubscriptionMetadata(json: Data(json.utf8))
            XCTAssertNil(unread.description, json)
            XCTAssertTrue(unread.benefits.isEmpty, json)
        }
    }

    // MARK: Reminders

    func testRecurrenceReturnsConsecutiveUpcomingPeriods() throws {
        let weekly = try paid(.subscribed, recurrence: recurrence(unit: .week))

        let reminders = try PaykitSubscriptionReminders.reminders([weekly], now: date("2027-01-02T08:00:00Z"))

        XCTAssertEqual(reminders.prefix(3).map(\.date), try [
            date("2027-01-08T08:00:00Z"), date("2027-01-15T08:00:00Z"), date("2027-01-22T08:00:00Z"),
        ])
        XCTAssertEqual(reminders.count, PaykitSubscriptionReminders.maximumReminders)
    }

    func testRemindersGoToTheSoonestPeriodsOfAllSubscriptions() throws {
        let daily = try paid(.subscribed, hash: 1, recurrence: recurrence(unit: .day))
        let weekly = try paid(.subscribed, hash: 2, recurrence: recurrence(unit: .week))
        let canceled = try paid(.cancelled, hash: 3, paid: [period(january, february)])
        let now = try date("2027-01-02T09:00:00Z")

        let reminders = PaykitSubscriptionReminders.reminders([weekly, daily, canceled], now: now)

        XCTAssertEqual(reminders.count, 32)
        XCTAssertEqual(reminders.filter { $0.requestHash == Data(repeating: 2, count: 32) }.count, 4, "The weekly periods within them")
        XCTAssertEqual(reminders.map(\.periodStart), reminders.map(\.periodStart).sorted())
        XCTAssertEqual(Set(reminders.map(\.id)).count, 32)
        XCTAssertFalse(reminders.contains { $0.requestHash == Data(repeating: 3, count: 32) })
    }

    func testAReminderOpensExactlyItsBillingPeriod() throws {
        let subscription = try paid(.subscribed)
        let reminder = try XCTUnwrap(PaykitSubscriptionReminders.reminders([subscription], now: date("2027-01-15T08:00:00Z")).first)

        let tapped = try XCTUnwrap(PaykitSubscriptionReminders.Reminder(userInfo: reminder.userInfo))

        XCTAssertEqual(tapped, reminder)
        let requests = try payments(recurringRequest(.subscribed), acceptedAt: january, now: "2027-03-15T08:00:00Z")
        XCTAssertEqual(requests.filter(tapped.isFor).map(\.period), try [period(february, march)])
        XCTAssertNil(PaykitSubscriptionReminders.Reminder(userInfo: ["bitkit_action": PaykitSubscriptionReminders.action]))
    }

    func testTravelAndDaylightSavingChangesPreserveUTCBillingReminders() throws {
        let original = NSTimeZone.default
        defer { NSTimeZone.default = original }
        let expected = try [date("2027-03-14T08:00:00Z"), date("2027-03-15T08:00:00Z")]
        for zone in ["America/New_York", "Pacific/Kiritimati", "Pacific/Pago_Pago"] {
            NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: zone))
            let subscription = try paid(.subscribed, recurrence: recurrence(
                unit: .day, startsAt: "2027-03-13T08:00:00Z", endsAt: "2027-03-16T08:00:00Z"
            ))

            let reminders = try PaykitSubscriptionReminders.reminders([subscription], now: date("2027-03-13T09:00:00Z"))

            XCTAssertEqual(reminders.map(\.date), expected, zone)
            let trigger = PaykitSubscriptionReminders.trigger(at: reminders[0].date)
            XCTAssertEqual(trigger.dateComponents.timeZone?.secondsFromGMT(), 0)
            XCTAssertEqual(trigger.dateComponents.date, expected[0], zone)
            XCTAssertFalse(trigger.repeats)
        }
    }

    func testOldDailyRecurrenceFindsNextPeriodDirectly() throws {
        let daily = try recurrence(unit: .day, startsAt: "2020-01-01T08:00:00Z")

        XCTAssertEqual(
            try daily.nextPeriod(after: date("2027-01-14T12:00:00Z")), try period("2027-01-15T08:00:00Z", "2027-01-16T08:00:00Z")
        )
    }

    func testTheNextPeriodStartsAtTheBoundaryAfterADate() throws {
        let monthly = try recurrence()

        XCTAssertEqual(try monthly.nextPeriod(after: date("2026-12-01T08:00:00Z")), try period(january, february))
        XCTAssertEqual(try monthly.nextPeriod(after: date(january)), try period(february, march))
        XCTAssertNil(try recurrence(endsAt: february).nextPeriod(after: date("2027-01-15T08:00:00Z")))
        // A boundary with milliseconds, read back from its date, is never taken for a later one.
        let start: UInt64 = 1_800_000_000_123
        let daily = Recurrence(every: 1, unit: .day, anchor: start, startsAt: start, endsAt: nil)
        XCTAssertEqual(daily.nextPeriod(after: Date(paykitMs: start))?.startsAt, start + 86_400_000)
    }
}
