@testable import Bitkit
import BitkitCore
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

    private var spark: FakeSpark!
    private var plans: PaykitPaymentPlans!
    private var rails: PaykitLivePaymentRails!
    private var store: PaykitMemoryJournalStore!
    private var restore: (() -> Void)!

    override func setUp() {
        super.setUp()
        let service = Bitkit.LightningService.shared
        let (rail, attempts, supported) = (service.channelFreeRail, service.railAttemptsStore, service.channelFreeRailSupported)
        spark = FakeSpark()
        service.channelFreeRail = spark
        service.railAttemptsStore = UserDefaults(suiteName: "PaykitLightningRailTests")!
        service.channelFreeRailSupported = { true }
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
        }
        plans = PaykitPaymentPlans()
        rails = PaykitLivePaymentRails(plans: plans)
        store = PaykitMemoryJournalStore()
    }

    override func tearDown() {
        restore()
        super.tearDown()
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
        spark.refusal = ChannelFreeRailSendRefused.restoredInvoiceUnverified()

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
        let admissions = OSAllocatedUnfairLock(initialState: 0)

        let rail = try await rails.payLightning(bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: nil, attemptId: "attempt-1") {
            admissions.withLock { $0 += 1 }
        }

        XCTAssertEqual(rail, .spark)
        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(admissions.withLock { $0 }, 1)
    }

    func testASendWhoseAdmissionCannotBeSavedSendsNothingAndHoldsNothing() async throws {
        struct Unsaved: Error {}
        do {
            _ = try await rails
                .payLightning(bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: nil, attemptId: "attempt-1") { throw Unsaved() }
            XCTFail("A send whose admission isn't saved must not go out")
        } catch {
            XCTAssertEqual(error as? PaykitRailError, .notSent("lightning send refused"))
        }
        XCTAssertEqual(spark.sends, 0)

        _ = try await rails.payLightning(bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: nil, attemptId: "attempt-2") {}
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

    func testAPreviewStagesNothingAPaymentCouldUse() async throws {
        let method = method()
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
            _ = try await rails.payLightning(bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: limit, attemptId: "attempt-1") {}
            XCTFail("A payment whose routing costs more than its limit must not go out")
        } catch {
            XCTAssertEqual(error as? PaykitRailError, .notSent("lightning send refused"))
        }
        XCTAssertEqual(spark.sends, 0)

        spark.routingFeeSats = 5
        _ = try await rails.payLightning(bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: limit, attemptId: "attempt-2") {}
        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(spark.sentFeeLimitSats, 5, "Spark keeps its own quote within the limit too")
    }

    /// The user's choice to pay the invoice from spending.
    private var plan: PaykitPaymentPlan {
        PaykitPaymentPlan(rail: .lightning, amountSats: Self.sats)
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

    private func method() -> PaykitWalletPaymentMethod {
        PaykitWalletPaymentMethod(
            rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: PaykitMethodJournal(store: store), now: { 1000 }
        )
    }
}

private final class FakeSpark: Bitkit.ChannelFreeLightningRail {
    var isReady = true
    var balanceSats: UInt64 = 100_000
    var payments: [Bitkit.ChannelFreeRailPayment] = []
    /// Thrown before a send is submitted.
    var refusal: Error?
    /// Thrown after a send was submitted, as when the connection drops.
    var errorAfterSubmission: Error?
    var sends = 0
    var routingFeeSats: UInt64 = 0
    var sentFeeLimitSats: UInt64?
    /// Runs as a send is prepared, before its last check.
    var whilePreparing: (() -> Void)?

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
        payments
    }

    func hasSynced(after _: UInt64?) async -> Bool {
        true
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
