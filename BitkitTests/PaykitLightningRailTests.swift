@testable import Bitkit
import BitkitCore
import Combine
import LDKNode
import os
import Paykit
import XCTest

/// The Paykit payment method over the wallet's own Lightning send, with Spark replaced by a fake.
@MainActor
final class PaykitLightningRailTests: XCTestCase {
    private static let invoice = ChannelFreeRailTests.invoice
    /// The invoice's own amount.
    private static let sats: UInt64 = 20
    private let context = ContactPaymentContext(publicKey: "contact", destinations: [])

    private var spark: FakeSpark!
    private var plans: PaykitPaymentPlans!
    private var rails: PaykitLivePaymentRails!
    private var store: PaykitMemoryJournalStore!
    private var restore: (() -> Void)!

    override func setUp() {
        super.setUp()
        let service = Bitkit.LightningService.shared
        let (rail, attempts, supported) = (service.channelFreeRail, service.railAttemptsStore, service.channelFreeRailSupported)
        let (now, nodePayments, railSendExpired) = (service.now, service.nodePayments, service.railSendExpired)
        spark = FakeSpark()
        service.channelFreeRail = spark
        service.railAttemptsStore = UserDefaults(suiteName: "PaykitLightningRailTests")!
        service.channelFreeRailSupported = { true }
        service.railSendExpired = nil
        let forget = {
            service.forgetRailAttempts()
            service.forgetLdkAttempts()
            service.clearSparkRestore()
        }
        forget()
        restore = {
            forget()
            service.channelFreeRail = rail
            service.railAttemptsStore = attempts
            service.channelFreeRailSupported = supported
            service.now = now
            service.nodePayments = nodePayments
            service.railSendExpired = railSendExpired
        }
        plans = PaykitPaymentPlans()
        rails = PaykitLivePaymentRails(plans: plans, hasPaidActivity: { _ in false })
        store = PaykitMemoryJournalStore()
    }

    override func tearDown() {
        restore()
        super.tearDown()
    }

    func testAnInvoiceIsPaidOnlyInTimeOnItsNetworkAndForItsAmount() throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let created = Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch()))
        let expiry = TimeInterval(invoice.expiryTimeSeconds())
        func refusal(_ bolt11: String, msats: UInt64?, network: LDKNode.Network = .regtest, after: TimeInterval = 1) -> PaykitPaymentRefusal? {
            PaykitLivePaymentRails.invoiceRefusal(
                bolt11: bolt11, amountMsats: msats, network: network, now: created.addingTimeInterval(after)
            )
        }

        XCTAssertNil(refusal(Self.invoice, msats: Self.sats * 1000))
        XCTAssertNil(refusal(Self.invoice, msats: nil), "An amount in another currency isn't known in sats yet")
        XCTAssertEqual(refusal(Self.invoice, msats: Self.sats * 1000 + 1), .invoiceAmountDiffers)
        XCTAssertNil(refusal(Self.invoice, msats: Self.sats * 1000, after: expiry - 1))
        XCTAssertEqual(refusal(Self.invoice, msats: Self.sats * 1000, after: expiry), .invoiceExpired)
        XCTAssertEqual(refusal(Self.invoice, msats: Self.sats * 1000, network: .bitcoin), .invoiceInvalid)
        XCTAssertEqual(refusal("lnbcrt1broken", msats: Self.sats * 1000), .invoiceInvalid)
    }

    func testAnInvoiceAnEarlierPaymentPaidEndsTheAttemptAsNotMade() async throws {
        spark.payments = [Bitkit.ChannelFreeRailPayment(
            paymentHash: invoiceHash, direction: .outbound, status: .succeeded, preimage: String(repeating: "11", count: 32)
        )]
        let method = method()

        let outcome = try await plans.during(plan) { try await method.pay(payment: payment) }
        let later = try await method.payment(attemptId: "attempt-1")

        XCTAssertEqual(outcome, .failed, "The earlier payment is not this attempt's")
        XCTAssertEqual(later, .failed)
        XCTAssertEqual(spark.sends, 0, "And nothing is paid again")
        XCTAssertEqual(store.saved.first?.failureReason, PaykitPaymentRefusal.invoiceAlreadyPaid.rawValue)
    }

    func testAnInvoiceAnEarlierPaymentMayStillPayEndsTheAttemptAsNotMade() async throws {
        spark.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: invoiceHash, direction: .outbound, status: .pending, preimage: nil)]

        let method = method()
        let outcome = try await plans.during(plan) { try await method.pay(payment: payment) }

        XCTAssertEqual(outcome, .failed, "This attempt sent nothing, whatever becomes of the earlier payment")
        XCTAssertEqual(spark.sends, 0)
        XCTAssertNotEqual(store.saved.first?.failureReason, PaykitPaymentRefusal.invoiceAlreadyPaid.rawValue, "It isn't paid yet")
    }

    func testARefusedInvoiceARestoredWalletMayHavePaidSaysSo() async throws {
        spark.refusal = Bitkit.ChannelFreeRailSendRefused.restoredInvoiceUnverified()

        let method = method()
        let outcome = try await plans.during(plan) { try await method.pay(payment: payment) }

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(store.saved.first?.refusal, .restoredInvoice)
        XCTAssertEqual(PaykitPaymentRefusal.restoredInvoice.messageKey, "wallet__payment_restored_invoice")
    }

    func testTheNodesReasonIsThatOfItsLatestAttempt() async {
        let service = Bitkit.LightningService.shared
        let hash = String(repeating: "5c", count: 32)
        let none = await rails.lightningFailureReason(paymentHash: hash)
        XCTAssertNil(none)

        service.noteNodeFailure(.paymentFailed(paymentId: hash, paymentHash: hash, reason: .routeNotFound))
        let failed = await rails.lightningFailureReason(paymentHash: hash.uppercased())
        XCTAssertEqual(failed, .routeNotFound)

        service.noteAttempt(on: .channelFree, paymentHash: hash)
        let again = await rails.lightningFailureReason(paymentHash: hash)
        XCTAssertNil(again, "A new attempt hasn't failed yet")
    }

    func testASendThatFailsOnceSubmittedStaysInDoubt() async throws {
        spark.errorAfterSubmission = URLError(.networkConnectionLost)

        let method = method()
        do {
            _ = try await plans.during(plan) { try await method.pay(payment: payment) }
            XCTFail("A send that may have gone out must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .Unknown(reason: "lightning send unanswered"))
        }

        XCTAssertEqual(store.saved.first?.state, .submitting)
        XCTAssertNil(store.saved.first?.awaitsLightningAdmission, "The rail had admitted it")
    }

    func testASendIsAdmittedOnceAndNamesTheRailItWentOutOn() async throws {
        let admissions = OSAllocatedUnfairLock(initialState: [PaykitLightningRail]())

        try await rails.payLightning(
            bolt11: Self.invoice,
            amountMsats: Self.sats * 1000,
            maxFeeMsats: nil,
            attemptId: "attempt-1",
            tags: []
        ) { rail in
            admissions.withLock { $0.append(rail) }
        }

        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(admissions.withLock { $0 }, [.spark])
    }

    func testTheNodesFailureIsASendsOwnOnlyOnceItsRecordChanged() async {
        let records: [(PaymentStatus?, UInt64, before: UInt64?, isOver: Bool)] = [
            // No record: the payment may have gone out before the node could write one, and the node never tells its end.
            (nil, 0, before: 0, isOver: false),
            (.pending, 20, before: 0, isOver: false), (.failed, 20, before: 0, isOver: true),
            // An earlier send's failure, until the node records this one.
            (.failed, 20, before: 20000, isOver: false), (.failed, 25, before: 20000, isOver: true),
            (.failed, 25, before: nil, isOver: false), (.succeeded, 25, before: 20000, isOver: false),
        ]
        for (status, changedAt, before, isOver) in records {
            listNodePayment(status, changedAt: changedAt)
            var attempt = admitted(on: .ldk)
            attempt.nodeRecordMsBefore = before

            let isRead = await rails.isLightningSendOver(attempt)

            XCTAssertEqual(isRead, isOver, "\(status.map { "\($0)" } ?? "none") at \(changedAt), before: \(before.map(String.init) ?? "nil")")
        }

        listNodePayment(.failed, changedAt: 20)
        let listed = await rails.nodeRecordMs(paymentHash: invoiceHash)
        listNodePayment(nil)
        let none = await rails.nodeRecordMs(paymentHash: invoiceHash)
        Bitkit.LightningService.shared.nodePayments = { nil }
        let unread = await rails.nodeRecordMs(paymentHash: invoiceHash)
        XCTAssertEqual([listed, none, unread], [20000, 0, nil])
    }

    func testASendSparkNeverListsIsOverOnlyOnceItsInvoiceExpired() async throws {
        let service = Bitkit.LightningService.shared
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let expiry = Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds()))
        service.now = { expiry.addingTimeInterval(-60) }
        listNodePayment(nil)
        spark.errorAfterSubmission = URLError(.networkConnectionLost)
        let method = method()
        _ = try? await plans.during(plan) { try await method.pay(payment: payment) }

        let before = try await method.payment(attemptId: "attempt-1")
        service.now = { expiry.addingTimeInterval(1) }
        let after = try await method.payment(attemptId: "attempt-1")

        XCTAssertEqual(before, .pending, "Spark can still send it")
        XCTAssertEqual(after, .failed)

        // The app ended before Spark's own record of the send, which it then never holds.
        service.now = { expiry.addingTimeInterval(-60) }
        service.forgetRailAttempts()
        spark.syncedAt = invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds() - 60
        store = PaykitMemoryJournalStore([admitted(on: .spark)])
        let unheld = try await self.method().payment(attemptId: "attempt-1")
        XCTAssertEqual(unheld, .pending)
    }

    func testAnExpiredSendSparkDoesNotListIsNotOverWhileItMayHavePaid() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let expiry = invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: TimeInterval(expiry + 60)) }
        listNodePayment(nil)
        let states: [(syncedAt: UInt64, hasPaidActivity: Bool?, expected: MethodOutcome)] = [
            (expiry, false, .pending), (expiry + 1, true, .pending), (expiry + 1, nil, .pending),
            (expiry + 1, false, .failed),
        ]
        for (syncedAt, hasPaidActivity, expected) in states {
            spark.syncedAt = syncedAt
            rails = PaykitLivePaymentRails(plans: plans, hasPaidActivity: { _ in
                guard let hasPaidActivity else { throw URLError(.unknown) }
                return hasPaidActivity
            })
            store = PaykitMemoryJournalStore([admitted(on: .spark)])

            let outcome = try await method().payment(attemptId: "attempt-1")

            let activity = hasPaidActivity.map { "\($0)" } ?? "unread"
            XCTAssertEqual(outcome, expected, "synced \(syncedAt - expiry) s after the expiry, paid: \(activity)")
        }
    }

    func testAPaymentSparkStillHasOutlastsItsInvoice() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let expiry = TimeInterval(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiry + 1) }
        listNodePayment(nil)
        store = PaykitMemoryJournalStore([admitted(on: .spark)])
        spark.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: invoiceHash, direction: .outbound, status: .pending, preimage: nil)]

        let outcome = try await method().payment(attemptId: "attempt-1")

        XCTAssertEqual(outcome, .pending)
    }

    func testAPaymentsTagsAreKeptUnlessItSentNothing() async throws {
        let tags = MemoryPaymentTags()
        let rails = PaykitLivePaymentRails(plans: plans, paymentTags: tags.seam)
        func pay(tags: [String] = ["Rent"]) async throws {
            try await rails.payLightning(
                bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: nil, attemptId: "attempt-1", tags: tags
            ) { _ in }
        }

        spark.whilePreparing = { XCTAssertEqual(tags.saved, [:], "It isn't admitted yet") }
        spark.whileSubmitting = { XCTAssertEqual(tags.saved, [self.invoiceHash: ["Rent"]], "Kept before the payment goes out") }
        spark.refusal = Bitkit.ChannelFreeRailSendRefused(reason: "")
        spark.errorAfterSubmission = spark.refusal
        for name in ["Refused before it was admitted", "Refused once admitted"] {
            do {
                try await pay()
                XCTFail(name)
            } catch {
                XCTAssertEqual(tags.saved, [:], name)
            }
            spark.refusal = nil
        }

        spark.errorAfterSubmission = nil
        try await pay()
        XCTAssertEqual(tags.saved, [invoiceHash: ["Rent"]])

        spark.whilePreparing = nil
        // The earlier payment may settle at any moment, and its activity then takes the tags kept for the invoice.
        spark.whileListing = { XCTAssertEqual(tags.saved, [self.invoiceHash: ["Rent"]], "Those of a payment that isn't made") }
        spark.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: invoiceHash, direction: .outbound, status: .pending, preimage: nil)]
        do {
            try await pay(tags: [])
            XCTFail("An earlier payment may still pay it")
        } catch {
            XCTAssertEqual(tags.saved, [invoiceHash: ["Rent"]], "They are the earlier payment's")
        }
        for status in [PaymentStatus.pending, .succeeded] {
            spark.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: invoiceHash, direction: .outbound, status: status, preimage: nil)]
            do {
                try await pay(tags: ["Food"])
                XCTFail("An earlier payment has the invoice")
            } catch {
                XCTAssertEqual(tags.saved, [invoiceHash: ["Rent"]], "\(status): the earlier payment keeps its own")
            }
        }
    }

    func testARequestThatExpiresWhileItsSendIsQueuedIsNotPaid() async throws {
        let sends: [(String, () async throws -> Void)] = [
            ("invoice", { [rails] in
                try await rails?.payLightning(
                    bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: nil, attemptId: "attempt-1", tags: []
                ) { _ in }
            }),
            ("swap hold invoice", { try await PaykitSwaps.live(.shared).payHoldInvoice(Self.invoice, nil) {} }),
        ]

        for (name, send) in sends {
            do {
                try await PaykitRailCancellation.$request.withValue(.expiringAfterOneCheck()) { try await send() }
                XCTFail("\(name): it was paid")
            } catch {
                XCTAssertTrue(
                    error as? PaykitRailError == .notSent("cancelled") || PaykitRailCancellation.stoppedBeforeDispatch(error), "\(name): \(error)"
                )
            }
            XCTAssertEqual(spark.sends, 0, name)
        }
    }

    func testASendWhoseAdmissionCannotBeSavedSendsNothingAndHoldsNothing() async throws {
        struct Unsaved: Error {}
        do {
            try await rails
                .payLightning(bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: nil, attemptId: "attempt-1", tags: []) { _ in
                    throw Unsaved()
                }
            XCTFail("A send whose admission isn't saved must not go out")
        } catch {
            XCTAssertEqual(error as? PaykitRailError, .notSent("lightning send refused"))
        }
        XCTAssertEqual(spark.sends, 0)

        try await rails.payLightning(bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: nil, attemptId: "attempt-2", tags: []) { _ in }
        XCTAssertEqual(spark.sends, 1, "The refused send must not hold the invoice")
    }

    func testARequestThatEndsWhileSparkPreparesThePaymentIsNotPaid() async throws {
        let request = PaykitReviewedRequest(expiresAtMs: nil)
        spark.whilePreparing = { request.close() }
        let plan = PaykitPaymentPlan(rail: .lightning, amountSats: Self.sats, paysFor: "request-1", request: request)
        let method = method()

        do {
            _ = try await plans.during(plan) { try await method.pay(payment: payment) }
            XCTFail("A payment of a cancelled request must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: PaykitPaymentRefusal.requestClosed.rawValue))
        }

        XCTAssertEqual(spark.sends, 0)
        XCTAssertEqual(store.saved.first?.state, .failed)
        XCTAssertEqual(store.saved.first?.failureReason, PaykitPaymentRefusal.requestClosed.rawValue)
    }

    func testThePendingScreenLearnsAnEndThatComesOnceItIsOpen() async {
        let ends: [(Event, SendSheetPendingResolution)] = [
            (
                .paymentSuccessful(paymentId: invoiceHash, paymentHash: invoiceHash, paymentPreimage: nil, feePaidMsat: nil),
                SendSheetPendingResolution(paymentHash: invoiceHash, success: true)
            ),
            (
                .paymentFailed(paymentId: invoiceHash, paymentHash: invoiceHash, reason: .routeNotFound),
                SendSheetPendingResolution(paymentHash: invoiceHash, success: false, failureReason: .routeNotFound)
            ),
        ]

        for (event, end) in ends {
            let app = await following()
            XCTAssertNil(app.sendSheetPendingResolutions[invoiceHash])

            app.handleLdkNodeEvent(event)

            XCTAssertEqual(app.sendSheetPendingResolutions[invoiceHash], end)
        }
    }

    func testAnEarlierPaymentsEndIsNotTheNextOnes() async {
        let app = await following()
        app.handleLdkNodeEvent(.paymentFailed(paymentId: invoiceHash, paymentHash: invoiceHash, reason: nil))
        XCTAssertNotNil(app.sendSheetPendingResolutions[invoiceHash], "Its screen was closed, so nothing took it")

        _ = await following(in: app)

        XCTAssertNil(app.sendSheetPendingResolutions[invoiceHash])
    }

    /// A payment dismissed while pending can end while the next one's status is still being read.
    func testOverlappingPaymentsEachKeepTheirOwnEnd() async {
        let failure = SendSheetPendingResolution(paymentHash: "bb", success: false, failureReason: .routeNotFound)
        for read in [nil, failure] {
            let app = AppViewModel()
            await app.followPendingPayment("aa", attemptId: "attempt-1", context: context) { nil }

            await app.followPendingPayment("bb", attemptId: "attempt-2", context: context) {
                app.handleLdkNodeEvent(.paymentFailed(paymentId: "bb", paymentHash: "bb", reason: .routeNotFound))
                app.handleLdkNodeEvent(.paymentSuccessful(paymentId: "aa", paymentHash: "aa", paymentPreimage: nil, feePaidMsat: nil))
                return read
            }

            XCTAssertEqual(app.consumeSendSheetPendingResolution(paymentHash: "bb"), failure)
            XCTAssertNil(app.consumeSendSheetPendingResolution(paymentHash: "bb"), "Its screen took it")
            XCTAssertEqual(
                app.consumeSendSheetPendingResolution(paymentHash: "aa"), SendSheetPendingResolution(paymentHash: "aa", success: true)
            )
        }
    }

    func testAPreviewStagesNothingAPaymentCouldUse() async throws {
        let method = method()
        let createdAt = try TimeInterval(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).secondsSinceEpoch())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: createdAt) }
        let invoice = EndpointCandidate(id: 1, identifier: PaykitBitcoin.lightningBolt11, payload: Self.invoice)

        let (offered, outcome) = try await plans.previewing {
            try await (method.selectEndpoints(candidates: [invoice], amount: payment.amount), method.pay(payment: payment))
        }
        let later = try method.selectEndpoints(candidates: [invoice], amount: payment.amount)

        XCTAssertEqual(offered.payable, [1])
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(spark.sends, 0)
        XCTAssertEqual(later.payable, [], "The preview is over")
    }

    func testARoutingFeeAboveThePaymentsLimitSendsNothing() async throws {
        let limit: UInt64 = 5000
        spark.routingFeeSats = 6
        do {
            try await rails.payLightning(
                bolt11: Self.invoice,
                amountMsats: Self.sats * 1000,
                maxFeeMsats: limit,
                attemptId: "attempt-1",
                tags: []
            ) { _ in }
            XCTFail("A payment whose routing costs more than its limit must not go out")
        } catch {
            XCTAssertEqual(error as? PaykitRailError, .notSent("lightning send refused"))
        }
        XCTAssertEqual(spark.sends, 0)

        spark.routingFeeSats = 5
        try await rails
            .payLightning(bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: limit, attemptId: "attempt-2", tags: []) { _ in }
        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(spark.sentFeeLimitSats, 5, "Spark keeps its own quote within the limit too")
    }

    /// The user's choice to pay the invoice from spending.
    private var plan: PaykitPaymentPlan {
        PaykitPaymentPlan(rail: .lightning, amountSats: Self.sats)
    }

    /// Its own event and Paykit's outcome both report an end, in either order.
    func testTheEndOfAFollowedPaymentIsToldOnce() async throws {
        let paidEvent = Event.paymentSuccessful(paymentId: invoiceHash, paymentHash: invoiceHash, paymentPreimage: nil, feePaidMsat: nil)
        let failedEvent = Event.paymentFailed(paymentId: invoiceHash, paymentHash: invoiceHash, reason: nil)
        let ends: [(Event, PaymentOutcome, toast: String)] = [
            (paidEvent, .paid(attemptId: "attempt-1", proofMessageId: nil), "PaymentSuccessToast"),
            (failedEvent, .failed(attemptId: "attempt-1", reason: "no route"), "PaymentFailedToast"),
        ]

        for (event, outcome, toast) in ends {
            for isScreenOpen in [true, false] {
                for isEventFirst in [true, false] {
                    let notices = try await notices { app, effects in
                        if isScreenOpen {
                            app.contactPaymentContext = self.context
                        }
                        if isEventFirst {
                            app.handleLdkNodeEvent(event)
                        }
                        try await effects.apply(outcome, payment: nil, attempt: nil, isShown: false)
                        if !isEventFirst {
                            app.handleLdkNodeEvent(event)
                        }
                        XCTAssertNotNil(app.sendSheetPendingResolutions[invoiceHash], "The pending screen takes it")
                    }
                    XCTAssertEqual(notices, isScreenOpen ? [] : [toast], "\(toast), open: \(isScreenOpen), event first: \(isEventFirst)")
                }
            }
        }
    }

    func testAnEndTheAppDidNotTellIsStillTold() async throws {
        let failed = Event.paymentFailed(paymentId: invoiceHash, paymentHash: invoiceHash, reason: nil)
        let cases: [(PaymentOutcome, [String])] = [
            (.uncertain(attemptId: "attempt-1"), ["needsCheck"]),
            (.paid(attemptId: "attempt-1", proofMessageId: nil), ["paid"]),
            (.failed(attemptId: "another", reason: "no route"), ["failed"]),
        ]

        for (outcome, told) in cases {
            let notices = try await notices { app, effects in
                app.contactPaymentContext = self.context
                app.handleLdkNodeEvent(failed)
                try await effects.apply(outcome, payment: nil, attempt: nil, isShown: false)
            }
            XCTAssertEqual(notices, told)
        }
    }

    /// The toasts and Paykit notices shown while `body` ends the payment the app follows.
    private func notices(_ body: (AppViewModel, PaykitAppOutcomeEffects) async throws -> Void) async throws -> [String] {
        let checks = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: checks) }
        let told = OSAllocatedUnfairLock(initialState: [String]())
        let effects = PaykitAppOutcomeEffects(
            checks: PaykitPaymentChecks(url: checks), linkContact: { _, _ in }, notify: { notice in told.withLock { $0.append("\(notice)") } }
        )
        ToastWindowManager.shared.hideToast()
        let toasts = ToastWindowManager.shared.$currentToast.compactMap { $0?.accessibilityIdentifier }.sink { id in told.withLock { $0.append(id) } }
        defer {
            toasts.cancel()
            ToastWindowManager.shared.hideToast()
        }
        try await body(following(), effects)
        return told.withLock { $0 }
    }

    /// The app once it follows the payment, still open when Paykit stopped waiting, for the pending screen.
    private func following(in earlier: AppViewModel? = nil) async -> AppViewModel {
        let app = earlier ?? AppViewModel()
        let send = PaykitSend(context: context, rails: rails)
        await send.follow(
            PaykitPayment(result: .outcome(.pending(attemptId: "attempt-1")), attempt: nil),
            to: .pending(paymentHash: invoiceHash, retryRoute: .confirm, paymentRequest: nil), in: app
        )
        return app
    }

    private var invoiceHash: String {
        rails.paymentHash(bolt11: Self.invoice) ?? ""
    }

    private var payment: MethodPayment {
        MethodPayment(
            endpoint: PaykitBitcoin.lightningBolt11, payload: Self.invoice, amount: PaykitBitcoin.amount(sats: Self.sats),
            attemptId: "attempt-1", paymentReference: nil
        )
    }

    /// An attempt whose send of the invoice `rail` admitted, and nothing saved since.
    private func admitted(on rail: PaykitLightningRail) -> PaykitMethodAttempt {
        PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: PaykitBitcoin.lightningBolt11, payload: Self.invoice, amountValue: "0.0000002", rail: .lightning,
            createdAtMs: 1, bolt11: Self.invoice, paymentHash: invoiceHash, lightningSendOrder: 0, sparkAttemptsBefore: 0, nodeRecordMsBefore: 0,
            lightningSentOn: rail
        )
    }

    /// Has the node list one payment of the invoice, changed at `changedAt` seconds, or with no `status` none.
    private func listNodePayment(_ status: PaymentStatus?, changedAt: UInt64 = 0) {
        let hash = invoiceHash
        let payments = status.map {
            [LDKNode.PaymentDetails(
                id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: Self.invoice),
                amountMsat: Self.sats * 1000, feePaidMsat: nil, direction: .outbound, status: $0, latestUpdateTimestamp: changedAt
            )]
        }
        Bitkit.LightningService.shared.nodePayments = { payments ?? [] }
    }

    private func method() -> PaykitWalletPaymentMethod {
        PaykitWalletPaymentMethod(
            rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: PaykitMethodJournal(store: store), now: { 1000 }
        )
    }
}

final class FakeSpark: Bitkit.ChannelFreeLightningRail {
    var isReady = true
    var balanceSats: UInt64 = 100_000
    var payments: [Bitkit.ChannelFreeRailPayment] = []
    /// When its last sync ended, in seconds.
    var syncedAt = UInt64.max
    /// Thrown before a send is submitted.
    var refusal: Error?
    /// Thrown after a send was submitted, as when the connection drops.
    var errorAfterSubmission: Error?
    var sends = 0
    var routingFeeSats: UInt64 = 0
    var sentFeeLimitSats: UInt64?
    /// Runs as a send is prepared, before its last check.
    var whilePreparing: (() -> Void)?
    /// Runs once a send passed its last check.
    var whileSubmitting: (() -> Void)?
    /// Runs as the payments are listed.
    var whileListing: (() -> Void)?

    func receive(amountSats _: UInt64?, description _: String, expirySecs _: UInt32) async throws -> String {
        "lnbcrt1fake"
    }

    func send(
        bolt11: String,
        sats _: UInt64?,
        maxFeeSats: UInt64?,
        recheckBeforeSubmission: @escaping () async throws -> Void,
        beforeSubmission: @escaping () throws -> Void
    ) async throws -> PaymentHash {
        whilePreparing?()
        try await recheckBeforeSubmission()
        if let refusal {
            throw refusal
        }
        try beforeSubmission()
        whileSubmitting?()
        if let errorAfterSubmission {
            throw errorAfterSubmission
        }
        sends += 1
        sentFeeLimitSats = maxFeeSats
        return try String(Bolt11Invoice.fromStr(invoiceStr: bolt11).paymentHash())
    }

    func estimateRoutingFees(bolt11 _: String, amountSats _: UInt64?) async throws -> UInt64 {
        routingFeeSats
    }

    func lightningPayments() async throws -> [Bitkit.ChannelFreeRailPayment] {
        whileListing?()
        return payments
    }

    func hasSynced(after seconds: UInt64?) async -> Bool {
        seconds.map { syncedAt > $0 } ?? true
    }

    func lightningSendStatus(bolt11 _: String) async throws -> LDKNode.PaymentStatus? {
        nil
    }

    func mayPayBySparkTransfer(bolt11 _: String, sats _: UInt64?) async throws -> Bool {
        false
    }

    func hasKeyedSend(paymentHash _: String) -> Bool {
        false
    }
}
