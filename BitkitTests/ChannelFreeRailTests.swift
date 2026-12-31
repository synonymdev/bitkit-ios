@testable import Bitkit
import BitkitCore
import BreezSdkSpark
import LDKNode
import XCTest

@MainActor
final class ChannelFreeRailTests: XCTestCase {
    /// A 20 000 sat regtest invoice, so a payment can be looked up by its hash.
    nonisolated static let invoice =
        "lnbcrt200n1p5hn4c8dqqnp4qwrgh4a03djj2sl34465uwnxhva0gtpjm4u8kvzgc5jergrkm9syypp55lwcgfpkdwuknmekjgted72n0ddl5qtaha7knk7c9n7yrjr4auassp5jgqw0a9w33e2ta4j7gyjrvsvu0lv844w895305nd8spnknq3f2hq9qyysgqcqzp2xqyz5vqrzjq29gjy9sqjrrp48tz7hj2e5vm4l2dukc4csf2mn6qm32u3hted5leapyqqqqqqqtcsqqqqlgqqqqqqgq2qd2gk64eg2kfxtdaryrlh98hvu97jdaxz2ma7aeyuy2uy9vkn9x5qft47p9taju297xnrehva20xcfml7wacuv737xv3xjjzyrtplcxqpfpu9dt"

    private var rail: FakeRail!
    private var previousRail: Bitkit.ChannelFreeLightningRail?
    private var previousAttemptsStore: UserDefaults!
    private var previousRailSupported: (() async -> Bool)!
    private var previousNow: (() -> Date)!
    private var previousStoredActivity: ((String) async throws -> Activity?)!

    override func setUp() {
        super.setUp()
        rail = FakeRail()
        let service = Bitkit.LightningService.shared
        previousRail = service.channelFreeRail
        service.channelFreeRail = rail
        previousAttemptsStore = service.railAttemptsStore
        service.railAttemptsStore = UserDefaults(suiteName: "ChannelFreeRailTests")!
        service.forgetRailAttempts()
        service.forgetNodeSends()
        service.clearSparkRestore()
        previousRailSupported = service.channelFreeRailSupported
        service.channelFreeRailSupported = { true }
        previousNow = service.now
        previousStoredActivity = service.storedActivity
        service.storedActivity = { _ in nil }
    }

    override func tearDown() {
        let service = Bitkit.LightningService.shared
        service.forgetRailAttempts()
        service.forgetNodeSends()
        service.clearSparkRestore()
        service.railAttemptsStore = previousAttemptsStore
        service.channelFreeRailSupported = previousRailSupported
        service.now = previousNow
        service.storedActivity = previousStoredActivity
        service.clearEventCallback()
        service.channelFreeRail = previousRail
        rail = nil
        super.tearDown()
    }

    func testRailEventsBeforeTheNodeCallbackAreDeliveredOnceItIsSet() {
        let hash = "aa"
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .received(paymentId: hash, paymentHash: hash, amountMsat: 1000)
        )
        var received: [String] = []

        Bitkit.LightningService.shared.setEventCallback { event in
            if case let .payment(.received(_, paymentHash, _)) = event {
                received.append(paymentHash)
            }
        }

        XCTAssertEqual(received, [hash])
    }

    func testPaykitProofSettlesFromTheRailWhenTheEventWasMissed() async {
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: "bb", direction: .outbound, status: .succeeded, preimage: "cc")]

        let status = await PaykitLightningPaymentProofLookup().status(paymentHash: "BB")

        guard case let .succeeded(preimage) = status else { return XCTFail("Expected a settled proof, got \(status)") }
        XCTAssertEqual(preimage, "cc")
    }

    func testPrivatePaykitSeesRailReceivesAndSends() async throws {
        rail.payments = [
            Bitkit.ChannelFreeRailPayment(paymentHash: "in", direction: .inbound, status: .succeeded, preimage: nil),
            Bitkit.ChannelFreeRailPayment(paymentHash: "out", direction: .outbound, status: .pending, preimage: nil),
            Bitkit.ChannelFreeRailPayment(paymentHash: "failed", direction: .outbound, status: .failed, preimage: nil),
        ]
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        service.nodePayments = { [] }
        defer { service.nodePayments = nodePayments }

        let received = await PrivatePaykitService.shared.receivedSettledPaymentHashes()
        let attempted = try await PrivatePaykitService.shared.attemptedOutboundBolt11PaymentHashes()

        XCTAssertTrue(received.contains("in"))
        XCTAssertEqual(attempted.intersection(["out", "failed"]), ["out"])
    }

    func testAContactListInvoicePaidOnSparkReadsAsSettled() async {
        // The private payment list's invoice was created on Spark, so only Spark's list shows it paid.
        let hash = String(repeating: "ab", count: 32)
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .inbound, status: .pending, preimage: nil)]
        let pending = await PrivatePaykitService.shared.isReceivedInvoiceSettled(paymentHash: hash)
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .inbound, status: .succeeded, preimage: nil)]

        let paid = await PrivatePaykitService.shared.isReceivedInvoiceSettled(paymentHash: hash)

        XCTAssertFalse(pending)
        XCTAssertTrue(paid, "A paid Spark invoice would leave the private list unrotated")
    }

    func testLightningWaitFinishesWhenTheRailSettledBeforeWatching() async throws {
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: "ff", direction: .outbound, status: .succeeded, preimage: nil)]

        let settled = try await WalletViewModel().waitForLightningPayment(hash: "ff", timeoutSeconds: 5)

        XCTAssertEqual(settled.paymentHash, "ff")
    }

    func testQuickPayReconcilesRailPayments() {
        let row = QuickPayReconcileRow(railPayment: Bitkit.ChannelFreeRailPayment(
            paymentHash: "dd", direction: .outbound, status: .succeeded, preimage: nil
        ))

        XCTAssertEqual(row.invoicePaymentHash, "dd")
        XCTAssertTrue(row.isOutboundBolt11)
        XCTAssertEqual(row.status, QuickPayReconcileRow.Status.succeeded)
    }

    func testRailSendHonoursTheRoutingFeeLimit() async throws {
        rail.routingFeeSats = 5
        let limit = RouteParametersConfig(
            maxTotalRoutingFeeMsat: 1000, maxTotalCltvExpiryDelta: 1008, maxPathCount: 10, maxChannelSaturationPowerOfHalf: 2
        )

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice, params: limit)
            XCTFail("Expected the fee limit to stop the payment")
        } catch {
            XCTAssertTrue(error is Bitkit.ChannelFreeRailSendRefused, "A refusal before sending must read as never left: \(error)")
            XCTAssertNil(rail.sentBolt11)
        }

        let roomy = RouteParametersConfig(
            maxTotalRoutingFeeMsat: 10000, maxTotalCltvExpiryDelta: 1008, maxPathCount: 10, maxChannelSaturationPowerOfHalf: 2
        )
        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice, params: roomy)
        XCTAssertEqual(rail.sentBolt11, Self.invoice)
        XCTAssertEqual(rail.sentFeeLimitSats, 10, "The rail checks its sent quote against the limit too")
    }
}

@MainActor
extension ChannelFreeRailTests {
    func testFailedFeeEstimateIsARefusalBeforeSending() async {
        rail.estimateError = NSError(domain: "spark", code: 1)
        let limit = RouteParametersConfig(
            maxTotalRoutingFeeMsat: 1000, maxTotalCltvExpiryDelta: 1008, maxPathCount: 10, maxChannelSaturationPowerOfHalf: 2
        )

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice, params: limit)
            XCTFail("Expected the failed estimate to stop the payment")
        } catch {
            XCTAssertTrue(error is Bitkit.ChannelFreeRailSendRefused)
            XCTAssertNil(rail.sentBolt11)
        }
    }

    func testASparkSendStillPendingBehindTheCapOfLaterSendsStillHoldsTheInvoice() async throws {
        try await sendOverSpark()
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        for index in 1 ... 500 {
            service.recordRailAttempt(paymentHash: Self.otherHash(index))
        }
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .pending, preimage: nil)]
            + (1 ... 500).map {
                Bitkit.ChannelFreeRailPayment(paymentHash: Self.otherHash($0), direction: .outbound, status: .succeeded, preimage: nil)
            }
        rail.balanceSats = 0
        await assertRefusedAsDuplicate()

        rail.listError = NSError(domain: "spark", code: 1)

        await assertRefusedAsDuplicate()
    }

    func testASparkRetryRecordedDuringAnOlderListingKeepsItsHold() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        service.recordRailAttempt(paymentHash: hash)
        service.recordRailAttempt(paymentHash: Self.otherHash(1))
        // Spark retries both invoices, and the retries return, while this listing, which still shows them failed, is read.
        rail.payments = [hash, Self.otherHash(1)].map {
            Bitkit.ChannelFreeRailPayment(paymentHash: $0, direction: .outbound, status: .failed, preimage: nil)
        }
        rail.onList = { [hash] in
            service.recordRailAttempt(paymentHash: hash)
            service.recordRailAttempt(paymentHash: Self.otherHash(1))
        }
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept, [hash, Self.otherHash(1)], "An older listing dropped the hold of a Spark retry")
    }

    func testASparkRetryInFlightWhenAnOlderListingIsReadKeepsItsHoldAfterItEnds() async {
        let service = Bitkit.LightningService.shared
        let retried = Self.otherHash(1)
        service.recordRailAttempt(paymentHash: retried)
        XCTAssertTrue(service.beginRailSend(paymentHash: retried))
        // A Spark retry recorded before this listing ends while the listing, which still shows it failed, is read.
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: retried, direction: .outbound, status: .failed, preimage: nil)]
        rail.onList = { service.endRailSend(paymentHash: retried) }
        rail.balanceSats = 0

        await assertReachesSpark()

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept, [retried], "An older listing dropped the hold of a Spark retry that ended while it was read")
    }

    func testSendsNoListingShowsAreDroppedOnceTheirInvoiceExpiredPastTheSettleWindow() async throws {
        let service = Bitkit.LightningService.shared
        let window = 14 * 24 * 60 * 60
        let now = 10 * window
        service.now = { Date(timeIntervalSince1970: TimeInterval(now)) }
        service.recordRailAttempt(paymentHash: Self.otherHash(1), expiresAt: now - window)
        service.recordRailAttempt(paymentHash: Self.otherHash(2), expiresAt: now - window + 1)
        service.recordRailAttempt(paymentHash: Self.otherHash(3))
        // A send recorded while the listing is read is not in it yet.
        rail.onList = { service.recordRailAttempt(paymentHash: Self.otherHash(4), expiresAt: now - window) }

        _ = try await service.send(bolt11: Self.invoice)

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertFalse(kept.contains(Self.otherHash(1)), "kept a send no listing shows past the settle window")
        XCTAssertTrue(
            Set([2, 3, 4].map(Self.otherHash)).isSubset(of: kept), "dropped a send that may be pending or has no known expiry"
        )
    }

    func testASendWhoseInvoiceNeverExpiresKeepsItsHold() async throws {
        let service = Bitkit.LightningService.shared
        // An invoice whose expiry is past what an Int holds is kept at Int.max.
        service.recordRailAttempt(paymentHash: Self.otherHash(1), expiresAt: .max)

        _ = try await service.send(bolt11: Self.invoice)

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertTrue(kept.contains(Self.otherHash(1)), "dropped a send whose invoice never expires")
    }

    func testSendsNoListingShowsWithNoKnownExpiryAreDroppedOldestFirstPastTheCap() async {
        let service = Bitkit.LightningService.shared
        (1 ... 501).forEach { service.recordRailAttempt(paymentHash: Self.otherHash($0)) }
        rail.balanceSats = 0

        await assertReachesSpark()

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept, (2 ... 501).map(Self.otherHash), "Spark hashes no listing shows grew past the cap")
    }

    func testAPaidSparkSendWhoseInvoiceIsUnexpiredStillHoldsTheInvoiceBehindTheCapWhileSparkCantList() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch())) }
        try await sendOverSpark()
        try await listPaidSparkSendBehindTheCap(String(invoice.paymentHash()))

        rail.listError = NSError(domain: "spark", code: 1)

        await assertRefusedAsDuplicate()
    }

    func testAPaidSparkSendWhoseInvoiceExpiredIsTrimmedPastTheCap() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds())) }
        try await sendOverSpark()

        try await listPaidSparkSendBehindTheCap(hash)

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept.count, 500, "Paid Spark hashes stayed past the cap")
        XCTAssertFalse(kept.contains(hash), "The paid Spark hash whose invoice expired was kept")
    }

    func testSparkHashesListedFailedOnlyOrPaidWithAnExpiredInvoiceAreDroppedUnderTheCap() async {
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: 1000) }
        service.recordRailAttempt(paymentHash: Self.otherHash(1), expiresAt: 1000)
        service.recordRailAttempt(paymentHash: Self.otherHash(2), expiresAt: 1001)
        service.recordRailAttempt(paymentHash: Self.otherHash(3))
        service.recordRailAttempt(paymentHash: Self.otherHash(4))
        rail.payments = (1 ... 3).map {
            Bitkit.ChannelFreeRailPayment(paymentHash: Self.otherHash($0), direction: .outbound, status: .succeeded, preimage: nil)
        } + [Bitkit.ChannelFreeRailPayment(paymentHash: Self.otherHash(4), direction: .outbound, status: .failed, preimage: nil)]
        rail.balanceSats = 0

        await assertReachesSpark()

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept, [Self.otherHash(2), Self.otherHash(3)], "Expired or failed Spark hashes stayed, or live ones went")
    }

    /// Records 500 newer Spark sends after `hash` and lists them all as paid, so a node send trims past the cap.
    private func listPaidSparkSendBehindTheCap(_ hash: String) async throws {
        let service = Bitkit.LightningService.shared
        (1 ... 500).forEach { service.recordRailAttempt(paymentHash: Self.otherHash($0)) }
        rail.payments = ([hash] + (1 ... 500).map(Self.otherHash)).map {
            Bitkit.ChannelFreeRailPayment(paymentHash: $0, direction: .outbound, status: .succeeded, preimage: nil)
        }
        rail.balanceSats = 0
        _ = try? await service.send(bolt11: Self.invoice)
        rail.sentBolt11 = nil
    }

    func testSparkHashesListedAsFailedAreDroppedPastTheCapToo() async {
        let service = Bitkit.LightningService.shared
        (1 ... 501).forEach { service.recordRailAttempt(paymentHash: Self.otherHash($0)) }
        rail.payments = (1 ... 501).map {
            Bitkit.ChannelFreeRailPayment(paymentHash: Self.otherHash($0), direction: .outbound, status: .failed, preimage: nil)
        }
        rail.balanceSats = 0

        await assertReachesSpark()

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept, [], "Failed Spark hashes stayed")
    }

    func testASendSparkRefusedAfterItWasRecordedIsNotHeldWhileSparkCannotList() async {
        rail.balanceSats = 100_000
        rail.refusalAfterSubmission = Bitkit.ChannelFreeRailSendRefused(reason: "insufficient funds")
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.refusalAfterSubmission = nil
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertIsNotHeldAsPending()
    }

    func testASparkSendWithAnUnknownOutcomeHoldsTheInvoiceUntilSparkSyncsAgain() async throws {
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        // The connection drops inside Spark's send, after it may have committed the payment.
        rail.errorAfterSubmission = NSError(domain: "spark", code: 2)
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.errorAfterSubmission = nil
        // Spark last synced before the send failed, so its list, which lacks the send, proves nothing yet.
        rail.syncedAfter = { ($0 ?? 0) < 1000 }
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()

        // A sync after the failure reached Spark and the invoice expired, so the send can no longer go out.
        rail.syncedAfter = { _ in true }
        let expiresAt = try Self.invoiceExpiresAt()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt) }
        await assertReachesSpark()
    }

    /// A Spark send whose leaves Spark still can't select after its retries, which may follow a committed transfer.
    private func sendInDoubtAfterALeafFailure() async throws {
        let expiresAt = try Self.invoiceExpiresAt()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt - 600) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = Bitkit.SparkManager.bolt11SendFailure(
            SdkError.SparkError("Tree service error: generic error: Failed to select leaves after all retries"),
            isReusedKey: false
        )
        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the send to stay in doubt")
        } catch {
            XCTAssertFalse(error is Bitkit.ChannelFreeRailSendRefused, "\(error)")
        }
        rail.errorAfterSubmission = nil
    }

    func testASparkSendInDoubtAfterALeafFailureEndsAtItsInvoicesExpiry() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let previousRecord = service.railSendExpired
        defer { service.railSendExpired = previousRecord }
        final class Calls: @unchecked Sendable { var count = 0 }
        let calls = Calls()
        service.railSendExpired = { _ in
            calls.count += 1
            return .failed
        }
        final class Failures: @unchecked Sendable { var hashes: [String] = [] }
        let failures = Failures()
        service.setEventCallback { event in
            if case let .payment(.failed(_, paymentHash?, _)) = event {
                failures.hashes.append(paymentHash)
            }
        }
        try await sendInDoubtAfterALeafFailure()
        rail.syncedAfter = { _ in true }

        await service.endExpiredRailSendUncertainties()
        XCTAssertEqual(calls.count, 0, "a transfer the send committed can still go out")
        XCTAssertNotNil(service.railSendHolds[hash])

        let expiresAt = try Self.invoiceExpiresAt()
        service.now = { Date(timeIntervalSince1970: expiresAt) }
        await service.endExpiredRailSendUncertainties()

        XCTAssertEqual(calls.count, 1)
        XCTAssertNil(service.railSendHolds[hash])
        XCTAssertEqual(failures.hashes, [hash], "a send screen left on Pending never resolves")
    }

    func testASparkSendInDoubtSparkListsPaidAtItsInvoicesExpiryReportsNoFailure() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let previousRecord = service.railSendExpired
        defer { service.railSendExpired = previousRecord }
        service.railSendExpired = { _ in .succeeded }
        final class Failures: @unchecked Sendable { var hashes: [String] = [] }
        let failures = Failures()
        service.setEventCallback { event in
            if case let .payment(.failed(_, paymentHash?, _)) = event {
                failures.hashes.append(paymentHash)
            }
        }
        try await sendInDoubtAfterALeafFailure()
        rail.syncedAfter = { _ in true }
        service.now = { try! Date(timeIntervalSince1970: Self.invoiceExpiresAt()) }

        await service.endExpiredRailSendUncertainties()

        XCTAssertNil(service.railSendHolds[hash])
        XCTAssertEqual(failures.hashes, [], "a paid send was reported failed")
    }

    func testASparkSendInDoubtKeepsItsHoldAtExpiryWhileARetryIsInFlight() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let previousRecord = service.railSendExpired
        defer { service.railSendExpired = previousRecord }
        final class Calls: @unchecked Sendable { var count = 0 }
        let calls = Calls()
        service.railSendExpired = { _ in
            calls.count += 1
            return .failed
        }
        try await sendInDoubtAfterALeafFailure()
        rail.syncedAfter = { _ in true }
        service.now = { try! Date(timeIntervalSince1970: Self.invoiceExpiresAt()) }
        XCTAssertTrue(service.beginRailSend(paymentHash: hash))
        defer { service.endRailSend(paymentHash: hash) }

        await service.endExpiredRailSendUncertainties()

        XCTAssertEqual(calls.count, 0, "the send's row was failed under its retry")
        XCTAssertNotNil(service.railSendHolds[hash], "the hold ended under its retry")
    }

    func testASparkSendInDoubtKeepsItsHoldWhenARetryStartsAsItsExpiryIsRecorded() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let previousRecord = service.railSendExpired
        defer { service.railSendExpired = previousRecord }
        service.railSendExpired = { hash in
            XCTAssertTrue(service.beginRailSend(paymentHash: hash))
            service.endRailSend(paymentHash: hash)
            return .failed
        }
        final class Failures: @unchecked Sendable { var hashes: [String] = [] }
        let failures = Failures()
        service.setEventCallback { event in
            if case let .payment(.failed(_, paymentHash?, _)) = event {
                failures.hashes.append(paymentHash)
            }
        }
        try await sendInDoubtAfterALeafFailure()
        rail.syncedAfter = { _ in true }
        service.now = { try! Date(timeIntervalSince1970: Self.invoiceExpiresAt()) }

        await service.endExpiredRailSendUncertainties()

        XCTAssertNotNil(service.railSendHolds[hash], "the hold ended under the retry")
        XCTAssertEqual(failures.hashes, [], "the retry was reported failed")
        let payments = try await service.channelFreeRailPayments().filter { $0.paymentHash == hash }
        XCTAssertTrue(payments.contains { $0.status == .pending }, "the held send read as settled")
    }

    func testASparkRetryOfASendInDoubtRefusedBeforeItGoesOutStaysPending() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try await sendInDoubtAfterALeafFailure()
        rail.keyedSends.insert(hash.lowercased())
        rail.refusal = Bitkit.ChannelFreeRailSendRefused(reason: "short")

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the retry to fail")
        } catch {
            XCTAssertFalse(error is Bitkit.ChannelFreeRailSendRefused, "a refusal releases the held send's proof: \(error)")
        }
        XCTAssertNotNil(Bitkit.LightningService.shared.railSendHolds[hash])
    }

    func testASparkRetryOfASendInDoubtOverItsFeeLimitStaysPending() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try await sendInDoubtAfterALeafFailure()
        rail.keyedSends.insert(hash.lowercased())
        rail.routingFeeSats = 5
        let limit = RouteParametersConfig(
            maxTotalRoutingFeeMsat: 1000, maxTotalCltvExpiryDelta: 1008, maxPathCount: 10, maxChannelSaturationPowerOfHalf: 2
        )

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice, params: limit)
            XCTFail("Expected the retry to fail")
        } catch {
            XCTAssertFalse(error is Bitkit.ChannelFreeRailSendRefused, "a refusal releases the held send's proof: \(error)")
        }
        XCTAssertNotNil(Bitkit.LightningService.shared.railSendHolds[hash])
    }

    func testASparkRetryOfASendInDoubtStoppedBeforeSubmissionStaysPending() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try await sendInDoubtAfterALeafFailure()
        rail.keyedSends.insert(hash.lowercased())

        do {
            _ = try await Bitkit.LightningService.shared.send(
                bolt11: Self.invoice,
                beforeSubmission: { throw NSError(domain: "request", code: 1) }
            )
            XCTFail("Expected the retry to fail")
        } catch {
            XCTAssertNotEqual((error as NSError).domain, "request", "a request error releases the held send's proof: \(error)")
        }
        XCTAssertNotNil(Bitkit.LightningService.shared.railSendHolds[hash])
    }

    func testASparkRetryOfASendInDoubtAfterALeafFailureGoesOutUnderItsKey() async throws {
        try await sendInDoubtAfterALeafFailure()
        try rail.keyedSends.insert(Bolt11.parse(Self.invoice).paymentHash.lowercased())

        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sends, 1)
    }

    func testAnUnknownSparkSendMissingAfterAFreshSyncIsHeldUntilItsInvoiceExpires() async throws {
        let expiresAt = try Self.invoiceExpiresAt()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt - 600) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = NSError(domain: "spark", code: 2)
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.errorAfterSubmission = nil
        // Every sync after the failure reaches Spark, yet Spark lists no such send: resuming it may have failed.
        rail.syncedAfter = { _ in true }
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()

        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt) }
        await assertReachesSpark()
    }

    func testASyncEndingWhileSparksListIsReadKeepsAnUnknownSendHeld() async throws {
        let expiresAt = try Self.invoiceExpiresAt()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt - 600) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = NSError(domain: "spark", code: 2)
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.errorAfterSubmission = nil
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt) }
        // Spark synced only before the failure, and a sync after it ends while the listing that lacks the send is read.
        rail.syncedAfter = { $0 == nil }
        let fake: FakeRail = rail
        fake.onList = {
            fake.onList = nil
            fake.syncedAfter = { _ in true }
        }
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()
    }

    func testAnUnlistedSparkSendKeptFromAnEarlierLaunchHoldsTheInvoiceUntilItsInvoiceExpires() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let expiresAt = Int(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds())
        let service = Bitkit.LightningService.shared
        // After a relaunch only the kept hash is left, and Spark synced since but lists no row for the send.
        service.recordRailAttempt(paymentHash: hash, expiresAt: expiresAt)
        service.now = { Date(timeIntervalSince1970: TimeInterval(expiresAt - 600)) }
        rail.balanceSats = 0

        let status = await PaykitLightningPaymentProofLookup.railStatus(paymentHash: hash)

        XCTAssertEqual(status, .pending, "a send Spark can still resume was read as never made")
        await assertRefusedAsDuplicate()
        service.now = { Date(timeIntervalSince1970: TimeInterval(expiresAt)) }
        await assertReachesSpark()
    }

    private static func invoiceExpiresAt() throws -> TimeInterval {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: invoice)
        return TimeInterval(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds())
    }

    func testPaykitReadsSparkBeforeItsFirstSyncAsUnavailable() async {
        // A restored wallet fills Spark's list on its first sync, so the list before it lacks sends Spark made.
        rail.syncedAfter = { _ in false }

        let status = await PaykitLightningPaymentProofLookup.railStatus(paymentHash: "aa")

        XCTAssertEqual(status, .unavailable, "Spark's unsynced list was read as complete")
    }

    func testPaykitReadsAnOlderFailedAttemptOfAnUnknownSparkSendAsPending() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = NSError(domain: "spark", code: 2)
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.errorAfterSubmission = nil
        // Spark lists only an earlier attempt that failed, and has not synced since this send failed.
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        rail.syncedAfter = { ($0 ?? 0) < 1000 }

        let status = await PaykitLightningPaymentProofLookup.railStatus(paymentHash: hash)

        XCTAssertEqual(status, .pending, "an earlier attempt's failure ended a send Spark may still finish")
    }

    func testARefusedRetryKeepsAnUnknownSparkSendHeldPastAnOlderFailedAttempt() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = NSError(domain: "spark", code: 2)
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.errorAfterSubmission = nil
        // Spark lists only an earlier attempt that failed, and has not synced since this send failed.
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        rail.syncedAfter = { ($0 ?? 0) < 1000 }
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()
        // A refused retry must not end the hold: Spark may still finish the unknown send.
        await assertRefusedAsDuplicate()
    }

    func testASparkSendCutOffByTheProcessEndingStaysHeldPastAnOlderFailedAttempt() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        // The process ends inside Spark's send, after submission: only what was stored by then survives.
        var stored: [String: Any] = [:]
        let store = service.railAttemptsStore
        rail.sendGate = { stored = store.dictionaryRepresentation().filter { $0.key.hasPrefix("channelFreeRail") } }
        _ = try? await service.send(bolt11: Self.invoice)
        rail.sendGate = nil
        rail.sentBolt11 = nil
        service.forgetRailAttempts()
        stored.forEach { service.railAttemptsStore.set($0.value, forKey: $0.key) }
        // After the relaunch Spark has synced and lists only an earlier attempt of the invoice that failed.
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        rail.syncedAfter = { _ in true }
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()
    }

    func testASparkFailureEventOfAnUnknownSendLetsItRetry() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = NSError(domain: "spark", code: 2)
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.errorAfterSubmission = nil
        // Spark's syncs keep failing, but it resumes the send and reports that it failed.
        rail.syncedAfter = { ($0 ?? 0) < 1000 }
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(.failed(paymentId: hash, paymentHash: hash, reason: nil))
        rail.balanceSats = 0

        await assertReachesSpark()
    }

    func testAnUnknownSparkSendStaysHeldAfterARelaunchWhenSparkListsOnlyAnOlderFailedAttempt() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = NSError(domain: "spark", code: 2)
        _ = try? await service.send(bolt11: Self.invoice)
        rail.errorAfterSubmission = nil
        try simulateRelaunch()

        // The launch's sync reads Spark's list, which shows only an earlier attempt of the invoice that failed.
        await SparkManager.releaseFailedSendHolds { [Self.sparkPayment(hash: hash, status: .failed)] }

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertTrue(kept.contains(hash), "an earlier attempt's failure released a send Spark may still resume")
        // Spark has not synced since the send failed, so it may still finish it.
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        rail.syncedAfter = { ($0 ?? 0) < 1000 }
        rail.balanceSats = 0
        await assertRefusedAsDuplicate()
    }

    func testALaunchThatReadsASparkSendsOwnFailureLetsItRetryWhileSparkCantList() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = NSError(domain: "spark", code: 2)
        _ = try? await service.send(bolt11: Self.invoice)
        rail.errorAfterSubmission = nil
        try simulateRelaunch()

        // The launch's sync reads the send's own failure, then Spark's history can't be read.
        await SparkManager.releaseFailedSendHolds { [Self.sparkPayment(hash: hash, status: .failed, timestamp: 1000)] }
        rail.listError = NSError(domain: "spark", code: 3)
        rail.balanceSats = 0

        await assertIsNotHeldAsPending()
    }

    func testASparkSendThatReturnedLetsItRetryOnceSparkListsItFailed() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        // Spark returned the send, then reports that it failed.
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: 1000)]
        rail.balanceSats = 0

        await assertReachesSpark()

        // The listed failure released the hold, so a retry isn't held once Spark's history can't be read.
        rail.listError = NSError(domain: "spark", code: 1)

        await assertIsNotHeldAsPending()
    }

    /// Keeps only what the service stores across launches: the rail's kept keys survive, everything in memory goes.
    private func simulateRelaunch() throws {
        let service = Bitkit.LightningService.shared
        let kept = service.railAttemptsStore.dictionaryRepresentation().filter { $0.key.hasPrefix("channelFreeRail") }
        XCTAssertNotNil(kept[Self.railAttemptsKey], "the send left no kept hash to survive the relaunch")
        service.forgetRailAttempts()
        kept.forEach { service.railAttemptsStore.set($0.value, forKey: $0.key) }
    }

    private static func sparkPayment(hash: String, status: BreezSdkSpark.PaymentStatus, timestamp: UInt64 = 1) -> Payment {
        Payment(
            id: hash,
            paymentType: .send,
            status: status,
            amount: 20000,
            fees: 0,
            timestamp: timestamp,
            method: .lightning,
            details: .lightning(
                description: nil,
                invoice: invoice,
                destinationPubkey: "pubkey",
                htlcDetails: SparkHtlcDetails(paymentHash: hash, preimage: nil, expiryTime: 0, status: .returned),
                lnurlPayInfo: nil,
                lnurlWithdrawInfo: nil,
                lnurlReceiveMetadata: nil,
                conversionInfo: nil
            ),
            conversionDetails: nil
        )
    }

    private static let railAttemptsKey = "channelFreeRailAttemptedPaymentHashes"
    private static let uncertainRailSendsKey = "channelFreeRailUncertainSendFailedAt"

    private static func otherHash(_ index: Int) -> String {
        String(format: "%064x", index)
    }

    func testPaykitReadsAnUnlistableNodeAsUnknownNotAsNeverPaid() async {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        service.nodePayments = { nil }
        defer { service.nodePayments = nodePayments }

        let attempted = await PrivatePaykitService.shared.hasAttemptedOutboundBolt11Payment(paymentHash: "out")

        XCTAssertNil(attempted)
    }

    func testQuickPayWaitsWhileTheNodeCantListItsPayments() async throws {
        let sparkFailure = Bitkit.ChannelFreeRailPayment(paymentHash: "aa", direction: .outbound, status: .failed, preimage: nil)

        let rows = try await QuickPayPaymentCoordinator.reconcileRows(railPayments: { [sparkFailure] }, nodePayments: { nil })

        XCTAssertNil(rows, "Spark's rows alone can release a record the node is still paying")
    }

    func testAnInvoiceSparkIsStillPayingIsNotSentAgain() async {
        let hash = try? String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash ?? "", direction: .outbound, status: .pending, preimage: nil)]
        rail.balanceSats = 0

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the pending Spark payment to refuse the retry")
        } catch {
            XCTAssertTrue(PrivatePaykitService.isDuplicatePaymentError(error), "\(error)")
        }
        XCTAssertNil(rail.sentBolt11)
    }

    /// An emergency exit takes Spark off Lightning: an invoice Spark was paying when it started is still not paid again
    /// over a channel.
    func testAnInvoiceSparkWasPayingIsNotSentAgainDuringAnExit() async {
        let hash = try? String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash ?? "", direction: .outbound, status: .pending, preimage: nil)]
        let previousHistory = Bitkit.LightningService.shared.channelFreePaymentHistory
        Bitkit.LightningService.shared.channelFreePaymentHistory = rail
        Bitkit.LightningService.shared.channelFreeRail = nil
        defer { Bitkit.LightningService.shared.channelFreePaymentHistory = previousHistory }

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the pending Spark payment to refuse the retry")
        } catch {
            XCTAssertTrue(PrivatePaykitService.isDuplicatePaymentError(error), "\(error)")
        }
        XCTAssertNil(rail.sentBolt11)
    }

    func testUserSendOverTheRailHasAFeeLimit() async throws {
        // WalletViewModel.send and sendWithTimeout pass no route parameters, so LDK applies its default
        // limit (1% + 50 sats); the rail must not be left without one.
        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sentBolt11, Self.invoice)
        XCTAssertNotNil(rail.sentFeeLimitSats, "A user send over Spark went out with no fee limit")
    }

    func testASparkSendStillInFlightIsNotSentAgain() async throws {
        var release: CheckedContinuation<Void, Never>?
        rail.sendGate = { await withCheckedContinuation { release = $0 } }
        rail.balanceSats = 100_000
        let first = Task { try await Bitkit.LightningService.shared.send(bolt11: Self.invoice) }
        var waited = 0
        while release == nil, waited < 500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        XCTAssertNotNil(release, "The Spark send never started")
        // Spark lists the send only once it returns.
        rail.balanceSats = 0

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the Spark send in flight to refuse the retry")
        } catch {
            XCTAssertTrue(PrivatePaykitService.isDuplicatePaymentError(error), "\(error)")
        }
        release?.resume()
        _ = try await first.value
    }

    func testAnInvoiceSparkTriedIsNotSentAgainWhileSparkCannotListPayments() async throws {
        try await sendOverSpark()
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()
    }

    func testAnInvoiceSparkTriedIsNotSentAgainWhileSparkIsNotConnected() async throws {
        try await sendOverSpark()
        Bitkit.LightningService.shared.channelFreeRail = nil

        await assertRefusedAsDuplicate()
    }

    func testAnInvoiceSparkTriedGoesOutOnceSparkListsNoLiveAttempt() async throws {
        try await sendOverSpark()
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        rail.balanceSats = 0

        await assertReachesSpark()
    }

    func testAnInvoiceSparkNeverTriedIsNotHeldWhileSparkCannotListPayments() async {
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertIsNotHeldAsPending()
    }

    func testAnInvoiceIsRefusedWhereSparkDoesNotRun() async {
        let service = Bitkit.LightningService.shared
        service.channelFreeRail = nil
        service.channelFreeRailSupported = { false }

        await assertIsNotHeldAsPending()
    }

    func testASendSparkReportedFailedIsNotHeldWhileSparkCannotList() async throws {
        try await sendOverSpark()
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(.failed(paymentId: hash, paymentHash: hash, reason: nil))
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertIsNotHeldAsPending()
    }

    func testASendSparkListedAsFailedIsNotHeldOnceSparkCannotList() async throws {
        try await sendOverSpark()
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        rail.balanceSats = 0
        await assertReachesSpark()

        rail.listError = NSError(domain: "spark", code: 1)

        await assertIsNotHeldAsPending()
    }

    func testASendSparkRefusedBeforeDispatchIsNotHeldWhileSparkCannotList() async {
        rail.balanceSats = 100_000
        rail.refusal = Bitkit.ChannelFreeRailSendRefused(reason: "refused")
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.refusal = nil
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertIsNotHeldAsPending()
    }

    private nonisolated static func stopBeforeSubmission() throws {
        throw Bitkit.SendStoppedBeforeSubmission()
    }

    func testASendStoppedBeforeSubmissionIsNotHeldWhileSparkCannotList() async {
        rail.balanceSats = 100_000
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice, beforeSubmission: Self.stopBeforeSubmission)
        XCTAssertEqual(rail.sends, 0)
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertIsNotHeldAsPending()
    }

    func testASendStoppedBeforeSubmissionLeavesNoHold() async {
        rail.balanceSats = 100_000
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice, beforeSubmission: Self.stopBeforeSubmission)
        XCTAssertEqual(rail.sends, 0)

        // The payer reviews it and swipes: the same invoice goes out over Spark, with no unknown send held from the stop.
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        XCTAssertEqual(rail.sends, 1, "A send stopped before submission must not hold the invoice")
    }

    func testASendRefusedAtTheRecheckBeforeSubmissionLeavesNoHold() async {
        rail.balanceSats = 100_000
        var submissionChecks = 0
        do {
            _ = try await Bitkit.LightningService.shared.send(
                bolt11: Self.invoice,
                recheckBeforeSubmission: { throw PaykitPaymentRequestError.requestUnavailable },
                beforeSubmission: { submissionChecks += 1 }
            )
            XCTFail("Expected the recheck to stop the payment")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        XCTAssertEqual(rail.sends, 0)
        XCTAssertEqual(submissionChecks, 0)

        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        XCTAssertEqual(rail.sends, 1, "A send refused at the recheck must not hold the invoice")
    }

    func testSparkHistoryReadsAsUnavailableWhileSparkIsDisconnected() async {
        Bitkit.LightningService.shared.channelFreeRail = nil

        do {
            _ = try await Bitkit.LightningService.shared.channelFreeRailPayments()
            XCTFail("A disconnected Spark must not read as holding no payments")
        } catch {}
        let proof = await PaykitLightningPaymentProofLookup.railStatus(paymentHash: "out")
        guard case .unavailable = proof else { return XCTFail("Expected an unavailable proof, got \(proof)") }
        // After a restart an older failed channel attempt must not settle a Spark retry Spark can't list yet.
        XCTAssertEqual(PaykitLightningPaymentProofLookup.combined(ldk: .failed, rail: proof, latestAttempt: nil), .unavailable)
    }

    func testSparkHistoryReadsAsEmptyWhereSparkDoesNotRun() async throws {
        let service = Bitkit.LightningService.shared
        service.channelFreeRail = nil
        service.channelFreeRailSupported = { false }

        let payments = try await service.channelFreeRailPayments()

        XCTAssertTrue(payments.isEmpty)
    }

    func testSparkReceivesWholeSatWithdrawalsOnly() {
        func withdraw(min: UInt64, max: UInt64) -> LnurlWithdrawData {
            LnurlWithdrawData(
                uri: "lnurl", callback: "callback", k1: "k1", defaultDescription: "desc",
                minWithdrawable: min, maxWithdrawable: max, tag: "withdraw"
            )
        }
        let variable = withdraw(min: 1000, max: 50000)

        XCTAssertTrue(AppViewModel.isWithdrawReceivedOnRail(variable, isRailReady: true))
        XCTAssertTrue(AppViewModel.isWithdrawReceivedOnRail(withdraw(min: 222_000, max: 222_000), isRailReady: true))
        XCTAssertFalse(AppViewModel.isWithdrawReceivedOnRail(withdraw(min: 222_538, max: 222_538), isRailReady: true))
        XCTAssertFalse(AppViewModel.isWithdrawReceivedOnRail(variable, isRailReady: false))
        XCTAssertFalse(AppViewModel.isWithdrawReceivedOnRail(withdraw(min: 0, max: 500), isRailReady: true))
        XCTAssertFalse(AppViewModel.isWithdrawReceivedOnRail(withdraw(min: 0, max: 0), isRailReady: true))
    }

    func testAHeldInvoiceIsNotReleasedWhileItsSparkRetryIsInFlight() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        var release: CheckedContinuation<Void, Never>?
        rail.sendGate = { await withCheckedContinuation { release = $0 } }
        rail.balanceSats = 100_000
        let retry = Task { try await Bitkit.LightningService.shared.send(bolt11: Self.invoice) }
        var waited = 0
        while release == nil, waited < 500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        XCTAssertNotNil(release, "The Spark retry never started")

        // What a launch's sync does with an earlier failed send of the same invoice.
        Bitkit.LightningService.shared.releaseRailAttempt(paymentHash: hash)
        release?.resume()
        _ = try await retry.value
        rail.sentBolt11 = nil
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()
    }

    func testASparkFailureReportedWhileItsSendIsInFlightStillReleasesTheHold() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        var release: CheckedContinuation<Void, Never>?
        rail.sendGate = { await withCheckedContinuation { release = $0 } }
        rail.balanceSats = 100_000
        let send = Task { try await Bitkit.LightningService.shared.send(bolt11: Self.invoice) }
        var waited = 0
        while release == nil, waited < 500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        XCTAssertNotNil(release, "The Spark send never started")

        Bitkit.LightningService.shared.emitChannelFreeRailEvent(.failed(paymentId: hash, paymentHash: hash, reason: nil))
        release?.resume()
        _ = try await send.value
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertIsNotHeldAsPending()
    }

    // MARK: - Payments the app stored

    private func storeRow(_ status: BitkitCore.PaymentState) throws {
        let hash = try Self.invoiceHash()
        Bitkit.LightningService.shared.storedActivity = { id in
            id == hash ? .lightning(StoredLightningPaymentsTests.row(id: hash, status: status)) : nil
        }
    }

    private static func invoiceHash() throws -> String {
        try String(Bolt11Invoice.fromStr(invoiceStr: invoice).paymentHash())
    }

    private func keepNodeSend() throws {
        try Bitkit.LightningService.shared.railAttemptsStore.set([Self.invoiceHash()], forKey: Bitkit.StoredLightningPayments.nodeSendsKey)
    }

    private func listOnSpark(_ status: LDKNode.PaymentStatus, timestamp: UInt64 = 100) throws {
        rail.payments = try [Bitkit.ChannelFreeRailPayment(
            paymentHash: Self.invoiceHash(), direction: .outbound, status: status, preimage: nil, timestamp: timestamp
        )]
    }

    func testAnInvoiceWithAPaidRowIsAlreadyPaidWhateverSparkLists() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        try storeRow(.succeeded)
        // The node paid it after a Spark attempt failed, or Spark can't list at all.
        try listOnSpark(.failed)
        for listError in [nil, NSError(domain: "spark", code: 1)] {
            rail.listError = listError
            let hash = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTAssertEqual(hash, try Self.invoiceHash())
        }
        XCTAssertEqual(rail.sends, 0)
    }

    func testAKeptNodeSendHoldsTheInvoiceBesideAFailedRowUntilItExpires() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        try keepNodeSend()
        await assertRefusedAsDuplicate()
        try storeRow(.failed)
        try listOnSpark(.failed)
        await assertRefusedAsDuplicate()

        let expiresAt = try Self.invoiceExpiresAt()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt) }
        await assertReachesSpark()
    }

    func testAnUnreadableNodeListHoldsAnInvoice() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        Bitkit.LightningService.shared.railAttemptsStore.set("not a list", forKey: Bitkit.StoredLightningPayments.nodeSendsKey)
        await assertRefusedAsDuplicate()
    }

    func testAnInvoiceSparkPaidIsPaidEvenBesideAKeptNodeSend() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        try keepNodeSend()
        try listOnSpark(.succeeded)
        let hash = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        XCTAssertEqual(hash, try Self.invoiceHash())
        XCTAssertEqual(rail.sends, 0)
    }

    func testAPendingRowHoldsAnInvoiceSparkDoesNotKnow() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        try storeRow(.pending)
        await assertRefusedAsDuplicate()
        // Spark can't list, so it can't show that the send is another's.
        rail.listError = NSError(domain: "spark", code: 1)
        await assertRefusedAsDuplicate()
    }

    func testSparkDecidesAPendingRowOfAnInvoiceItKnows() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        try storeRow(.pending)
        try listOnSpark(.failed)
        await assertReachesSpark()
    }

    func testAFailedRowOrNoneLetsAnInvoiceGo() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        await assertReachesSpark()
        try storeRow(.failed)
        await assertReachesSpark()
    }

    func testAnInvoiceThatCannotBeReadNeverReachesSpark() async {
        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: "lnbcrt200n1unreadable", sats: 1000)
            XCTFail("An invoice without a payment hash was sent")
        } catch {
            XCTAssertTrue(PrivatePaykitService.isDuplicatePaymentError(error), "\(error)")
        }
        XCTAssertEqual(rail.sends, 0)
    }

    func testASparkSendAsksNothingOfTheNode() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        service.nodePayments = {
            XCTFail("A Spark send listed the node's payments")
            return nil
        }
        let blocked = expectation(description: "LDK queue blocked")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let blocker = Task {
            try await Bitkit.ServiceQueue.background(.ldk) {
                blocked.fulfill()
                release.wait()
            }
        }
        await fulfillment(of: [blocked], timeout: 2)

        let sent = expectation(description: "sent while the LDK queue is blocked")
        let send = Task {
            try await sendOverSpark()
            sent.fulfill()
        }
        await fulfillment(of: [sent], timeout: 5)

        release.signal()
        try await blocker.value
        try await send.value
    }

    func testWipingTheNodesStorageForgetsItsKeptSendsWithoutADirectory() async throws {
        let service = Bitkit.LightningService.shared
        try keepNodeSend()
        let walletIndex = 987
        XCTAssertFalse(FileManager.default.fileExists(atPath: Env.ldkStorage(walletIndex: walletIndex).path))

        try await service.wipeStorage(walletIndex: walletIndex)

        XCTAssertNil(service.railAttemptsStore.object(forKey: Bitkit.StoredLightningPayments.nodeSendsKey))
    }

    func testAKeptNodeSendOutlivesASparkWipeAndGoesWithTheNodesWallet() throws {
        let service = Bitkit.LightningService.shared
        try keepNodeSend()
        service.forgetRailAttempts()
        XCTAssertNotNil(service.railAttemptsStore.object(forKey: Bitkit.StoredLightningPayments.nodeSendsKey))
        service.forgetNodeSends()
        XCTAssertNil(service.railAttemptsStore.object(forKey: Bitkit.StoredLightningPayments.nodeSendsKey))
    }

    // MARK: - Own invoices

    private func assertRefusedAsOwnInvoice(file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("The wallet paid itself", file: file, line: line)
        } catch {
            XCTAssertEqual(
                (error as? Bitkit.ChannelFreeRailSendRefused)?.reason, t("other__pay_self_invoice_description"), "\(error)", file: file, line: line
            )
        }
        XCTAssertEqual(rail.sends, 0, file: file, line: line)
    }

    func testAnInvoiceThisWalletMadeIsNotPaid() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        let service = Bitkit.LightningService.shared
        let invoice = try await service.receive(amountSats: 1000, description: "")
        XCTAssertTrue(service.isRailInvoice(invoice.uppercased()))

        await assertRefusedAsOwnInvoice()

        // A wiped wallet's invoices are no longer its own.
        service.forgetRailAttempts()
        XCTAssertFalse(service.isRailInvoice(invoice))
        await assertReachesSpark()
    }

    func testAnUnreadableOwnInvoiceListRefusesTheSendAndKeepsNoInvoice() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        let service = Bitkit.LightningService.shared
        service.railAttemptsStore.set("not a list", forKey: Bitkit.SparkOwnInvoices.key)
        defer { service.railAttemptsStore.removeObject(forKey: Bitkit.SparkOwnInvoices.key) }

        await assertRefusedAsOwnInvoice()
        XCTAssertFalse(service.isRailInvoice(Self.invoice))
    }

    func testAnInvoiceWithTheWalletsOwnSparkAddressIsNotPaid() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        rail.ownSparkAddress = Self.invoice
        await assertRefusedAsOwnInvoice()
    }

    func testOnlySparksInvoicesAreKeptForReceiving() async throws {
        try pinTheClockWhileTheInvoiceIsValid()
        let wallet = WalletViewModel()
        XCTAssertFalse(wallet.canKeepInvoice(Self.invoice), "an invoice the node made can't be paid any more")
        let invoice = try await Bitkit.LightningService.shared.receive(amountSats: 1000, description: "")
        XCTAssertTrue(wallet.canKeepInvoice(invoice))
    }

    func testAnAmountWithAPartOfASatIsNotInvoiced() async {
        // A fixed withdrawal of 222 538 msat can't be invoiced exactly, nor can 500 msat, which must not turn amountless.
        for amount in [222_538, 500] as [UInt64] {
            do {
                _ = try await Bitkit.LightningService.shared.receiveMsats(amountMsats: amount, description: "")
                XCTFail("Invoiced \(amount) msat")
            } catch {}
        }
    }

    func testNothingIsInvoicedWhileSparkIsNotReady() async {
        rail.isReady = false
        do {
            _ = try await Bitkit.LightningService.shared.receive(amountSats: 1000, description: "")
            XCTFail("Expected no invoice")
        } catch {
            XCTAssertTrue(error is Bitkit.ChannelFreeRailUnavailable, "\(error)")
        }
    }

    // MARK: - Restore

    /// Marks the wallet restored `offset` seconds after the fixture invoice was created.
    private func restore(secondsAfterTheInvoice offset: Int) throws {
        let createdAt = try Int(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).secondsSinceEpoch())
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: TimeInterval(createdAt + offset)) }
        service.markSparkHistoryUnseeded()
        service.now = previousNow
    }

    /// Sets the clock two minutes past the fixture invoice's creation, while it can still be paid.
    private func pinTheClockWhileTheInvoiceIsValid() throws {
        let createdAt = try TimeInterval(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).secondsSinceEpoch())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: createdAt + 120) }
    }

    /// Spark can't list its sends and has no balance to pay the invoice.
    private func leaveSparkUnsyncedAndEmpty() {
        rail.syncedAfter = { _ in false }
        rail.balanceSats = 0
    }

    private func assertRefusedAsUnverifiedPreRestoreInvoice(file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("A pre-restore invoice went out though Spark could not confirm no send of it", file: file, line: line)
        } catch {
            XCTAssertTrue((error as? Bitkit.ChannelFreeRailSendRefused)?.isRestoredInvoiceUnverified == true, "\(error)", file: file, line: line)
        }
        XCTAssertNil(rail.sentBolt11, file: file, line: line)
    }

    func testARestoreKeepsWhenItHappened() throws {
        let createdAt = try Int(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).secondsSinceEpoch())

        try restore(secondsAfterTheInvoice: 60)

        XCTAssertEqual(Bitkit.LightningService.shared.sparkRestoredAt, createdAt + 60)
    }

    func testAPreRestoreInvoiceSparksSyncedListLacksIsRefusedUntilItExpires() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let createdAt = TimeInterval(invoice.secondsSinceEpoch())
        let service = Bitkit.LightningService.shared
        try restore(secondsAfterTheInvoice: 60)
        rail.balanceSats = 0
        service.now = { Date(timeIntervalSince1970: createdAt + 120) }
        // Spark reports a sync while its payment history failed to sync, so its list lacks the pre-restore send.
        rail.syncedAfter = { _ in true }
        await service.listRailSendsIfUnseeded()
        XCTAssertNil(service.sparkHistoryUnseededSince, "Spark's own list still ends the unseeded hold")

        await assertRefusedAsUnverifiedPreRestoreInvoice()
        // A relaunch, before Spark syncs that run.
        rail.syncedAfter = { _ in false }
        await assertRefusedAsUnverifiedPreRestoreInvoice()

        service.now = { Date(timeIntervalSince1970: createdAt + TimeInterval(invoice.expiryTimeSeconds())) }
        await assertReachesSpark()
    }

    func testASyncedSparkWhoseListLacksAPreRestoreInvoiceRefusesToSendItUntilItExpires() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let createdAt = TimeInterval(invoice.secondsSinceEpoch())
        let service = Bitkit.LightningService.shared
        try restore(secondsAfterTheInvoice: 60)
        service.now = { Date(timeIntervalSince1970: createdAt + 120) }
        // Spark reports a sync while its payment history failed to sync, so its list lacks the pre-restore send.
        rail.syncedAfter = { _ in true }
        await service.listRailSendsIfUnseeded()
        rail.balanceSats = 100_000

        await assertRefusedAsUnverifiedPreRestoreInvoice()

        service.now = { Date(timeIntervalSince1970: createdAt + TimeInterval(invoice.expiryTimeSeconds())) }
        _ = try await service.send(bolt11: Self.invoice)
        XCTAssertEqual(rail.sentBolt11, Self.invoice, "Spark stayed held after the invoice expired")
    }

    func testASparkThatCantListItsSendsAfterARestoreRefusesToSendAPreRestoreInvoice() async throws {
        let createdAt = try TimeInterval(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).secondsSinceEpoch())
        let service = Bitkit.LightningService.shared
        try restore(secondsAfterTheInvoice: 60)
        service.now = { Date(timeIntervalSince1970: createdAt + 120) }
        rail.syncedAfter = { _ in true }
        await service.listRailSendsIfUnseeded()
        XCTAssertNil(service.sparkHistoryUnseededSince)
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 100_000

        await assertRefusedAsUnverifiedPreRestoreInvoice()
    }

    func testAPreRestoreInvoiceItsStoredRowShowsPaidReadsAsPaidInsteadOfRefused() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let createdAt = TimeInterval(invoice.secondsSinceEpoch())
        let service = Bitkit.LightningService.shared
        service.storedActivity = { _ in .lightning(StoredLightningPaymentsTests.row(id: hash, status: .succeeded)) }
        try restore(secondsAfterTheInvoice: 60)
        service.now = { Date(timeIntervalSince1970: createdAt + 120) }
        rail.syncedAfter = { _ in true }
        await service.listRailSendsIfUnseeded()
        rail.balanceSats = 100_000

        // Spark's list lacks the invoice, then Spark can't list at all: the stored paid row answers both.
        for listError in [nil, NSError(domain: "spark", code: 1)] {
            rail.listError = listError
            let sent = try await service.send(bolt11: Self.invoice)
            XCTAssertEqual(sent, hash)
            XCTAssertNil(rail.sentBolt11, "Spark paid an invoice already paid")
        }
    }

    func testAPreRestoreInvoiceThatOutlastsAWeekIsStillHeldOnDayEight() {
        let restoredAt = 1_000_000
        let day = 24 * 60 * 60
        let createdAt = UInt64(restoredAt - 60)
        let dayEight = restoredAt + 8 * day

        XCTAssertTrue(
            Bitkit.LightningService.holdsRestoredInvoice(
                restoredAt: restoredAt, invoiceCreatedAt: createdAt, invoiceExpiresAt: restoredAt + 30 * day, now: dayEight
            ),
            "A pre-restore invoice valid for 30 days stopped being held after a week"
        )
        XCTAssertFalse(
            Bitkit.LightningService.holdsRestoredInvoice(
                restoredAt: restoredAt, invoiceCreatedAt: createdAt, invoiceExpiresAt: restoredAt + 30 * day, now: restoredAt + 30 * day
            )
        )
        XCTAssertTrue(Bitkit.LightningService.holdsRestoredInvoice(
            restoredAt: restoredAt,
            invoiceCreatedAt: nil,
            invoiceExpiresAt: nil,
            now: dayEight
        ))
        XCTAssertFalse(
            Bitkit.LightningService.holdsRestoredInvoice(
                restoredAt: restoredAt, invoiceCreatedAt: UInt64(restoredAt + 60), invoiceExpiresAt: nil, now: dayEight
            )
        )
    }

    func testARefusedPreRestoreInvoiceAsksForANewInvoice() {
        let refusal = Bitkit.ChannelFreeRailSendRefused.restoredInvoiceUnverified()
        // The test target compiles its own `AppError`, so the app's is named.
        let wrapped = Bitkit.AppError(message: "wallet__payment_failed_description", debugMessage: nil, underlyingError: refusal)

        XCTAssertEqual(sendFailureMessage(for: refusal), t("wallet__payment_restored_invoice"))
        XCTAssertEqual(sendFailureMessage(for: wrapped), t("wallet__payment_restored_invoice"))
    }

    func testAnInvoiceMadeAfterARestoreIsNotHeldWhileSparkIsUnsynced() async throws {
        try restore(secondsAfterTheInvoice: -60)
        try pinTheClockWhileTheInvoiceIsValid()
        leaveSparkUnsyncedAndEmpty()

        await assertIsNotHeldAsPending()
        XCTAssertEqual(rail.sendStatusFetches, 0, "An invoice made after the restore was held")
    }

    func testAWalletNeverRestoredIsNeverHeldWhileSparkIsUnsynced() async {
        leaveSparkUnsyncedAndEmpty()

        await assertIsNotHeldAsPending()
        XCTAssertNil(Bitkit.LightningService.shared.sparkHistoryUnseededSince)
    }

    func testSparksListingAfterASyncClearsTheUnseededMark() async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        leaveSparkUnsyncedAndEmpty()
        await assertRefusedAsUnverifiedPreRestoreInvoice()
        Bitkit.LightningService.shared.now = previousNow

        // What Spark's synced event does once its sync reached it.
        rail.syncedAfter = { _ in true }
        await Bitkit.LightningService.shared.listRailSendsIfUnseeded()
        // On the real clock the invoice has expired, so a later outage no longer holds it.
        rail.syncedAfter = { _ in false }

        XCTAssertNil(Bitkit.LightningService.shared.sparkHistoryUnseededSince)
        await assertIsNotHeldAsPending()
    }

    func testAnInvoiceSparkListedAsPaidAfterARestoreStaysHeldAfterARelaunch() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try restore(secondsAfterTheInvoice: 60)
        leaveSparkUnsyncedAndEmpty()
        // Spark's first sync since the restore lists the send the other device made.
        rail.syncedAfter = { _ in true }
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .succeeded, preimage: nil)]
        await Bitkit.LightningService.shared.listRailSendsIfUnseeded()
        XCTAssertNil(Bitkit.LightningService.shared.sparkHistoryUnseededSince)

        // A relaunch: Spark hasn't synced this run.
        rail.syncedAfter = { _ in false }

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("A send of an invoice Spark listed as paid went out after a relaunch")
        } catch {
            XCTAssertNil(rail.sentBolt11, "Reached Spark: \(error)")
        }
    }

    func testAnInvoiceMadeBeforeARestoreIsRefusedOverAFundedSparkThatCanNeitherListNorAnswer() async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        // Spark is ready and funded, but no sync since the restore has listed its sends, and its operators can't be reached.
        rail.syncedAfter = { _ in false }
        rail.balanceSats = 100_000

        await assertRefusedAsUnverifiedPreRestoreInvoice()
    }

    // MARK: - Restore hold: Spark's operators

    /// A restored wallet whose Spark synced and listed no send of the pre-restore invoice, with the clock inside its
    /// validity, so the operators decide.
    private func holdForTheOperators() async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        rail.syncedAfter = { _ in true }
        await Bitkit.LightningService.shared.listRailSendsIfUnseeded()
    }

    private func assertOperatorsStatusRefuses(
        _ status: LDKNode.PaymentStatus,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await holdForTheOperators()
        rail.sendStatus = .success(status)
        rail.sendStatusFetches = 0

        await assertRefusedAsUnverifiedPreRestoreInvoice(file: file, line: line)
        XCTAssertEqual(rail.sendStatusFetches, 1, file: file, line: line)
        XCTAssertEqual(rail.sparkTransferChecks, 0, "A send the operators show needs no Spark address check", file: file, line: line)
    }

    func testAPreRestoreInvoiceTheOperatorsShowCompletedIsRefused() async throws {
        try await assertOperatorsStatusRefuses(.succeeded)
    }

    func testAPreRestoreInvoiceTheOperatorsShowPendingIsRefused() async throws {
        try await assertOperatorsStatusRefuses(.pending)
    }

    func testAPreRestoreInvoiceRetriesAfterItsSparkSendFailed() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try await holdForTheOperators()
        rail.sendStatus = .success(nil)
        try await sendOverSpark()
        // The send failed, for example with no route: Spark lists it failed, and the operators show it failed once
        // every attempt at its hash was returned.
        rail.payments = [
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: Self.sparkNow()),
        ]
        rail.sendStatus = .success(.failed)

        let retriedAt = Bitkit.LightningService.shared.now().addingTimeInterval(20)
        Bitkit.LightningService.shared.now = { retriedAt }
        try await sendOverSpark()
        // The retry failed too, so neither rail has a send of the invoice left that may pay.
        rail.payments.append(
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: Self.sparkNow())
        )
        rail.balanceSats = 0
        await assertReachesSpark()
    }

    func testAPreRestoreInvoiceTheOperatorsShowNoSendOfPaysOverSpark() async throws {
        try await holdForTheOperators()
        rail.sendStatus = .success(nil)

        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sentBolt11, Self.invoice)
        XCTAssertEqual(rail.sendStatusFetches, 1)
        XCTAssertEqual(rail.sparkTransferChecks, 1)
    }

    func testAPreRestoreInvoiceTheOperatorsShowNoSendOfPaysOverAFundedSparkWhileItIsUnsynced() async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        leaveSparkUnsyncedAndEmpty()
        rail.balanceSats = 100_000
        rail.sendStatus = .success(nil)

        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sentBolt11, Self.invoice)
        XCTAssertEqual(rail.sendStatusFetches, 1)
    }

    func testAPreRestoreInvoiceTheOperatorsShowFailedIsRefusedOverAnUnsyncedSpark() async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        leaveSparkUnsyncedAndEmpty()
        rail.balanceSats = 100_000
        // Earlier attempts exist, and Spark can't list them yet to date the send after them.
        rail.sendStatus = .success(.failed)

        await assertRefusedAsUnverifiedPreRestoreInvoice()
    }

    func testAPreRestoreInvoiceSparkMayHavePaidByTransferIsRefused() async throws {
        try await holdForTheOperators()
        // The operators can't see a direct Spark transfer to the invoice's Spark address.
        rail.sendStatus = .success(nil)
        rail.paysBySparkTransfer = .success(true)

        await assertRefusedAsUnverifiedPreRestoreInvoice()
    }

    func testAPreRestoreInvoiceIsRefusedWhenSparkCantAnswer() async throws {
        let failures: [(status: Result<LDKNode.PaymentStatus?, Error>, transfer: Result<Bool, Error>)] = [
            // Operators unreachable, an unknown status or an unparseable invoice.
            (.failure(NSError(domain: "spark operators", code: 1)), .success(false)),
            // No send shown, but the invoice can't be prepared to check its Spark address.
            (.success(nil), .failure(NSError(domain: "spark prepare", code: 1))),
        ]
        for (status, transfer) in failures {
            try await holdForTheOperators()
            rail.sendStatus = status
            rail.paysBySparkTransfer = transfer

            await assertRefusedAsUnverifiedPreRestoreInvoice()
        }
    }

    func testAPreRestoreInvoiceIsRefusedWhenNoSparkRunsToAsk() async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        Bitkit.LightningService.shared.channelFreeRail = nil

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("A pre-restore invoice went out while Spark wasn't started")
        } catch {
            XCTAssertTrue((error as? Bitkit.ChannelFreeRailSendRefused)?.isRestoredInvoiceUnverified == true, "\(error)")
        }
    }

    // MARK: - Overlapping Spark sends

    /// Sends the invoice over a funded Spark while a second Spark send of it runs whole during this send's operator
    /// check, after which Spark lists that send as `status`, and `afterCompeting` runs.
    private func sendOverACompetingSparkSend(
        listedAs status: LDKNode.PaymentStatus,
        afterCompeting: @escaping () -> Void = {}
    ) async throws -> PaymentHash {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        try await holdForTheOperators()
        rail.sendStatus = .success(nil)
        rail.onSendStatus = { [rail] in
            _ = try? await service.send(bolt11: Self.invoice)
            rail?.payments = [
                Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: status, preimage: nil, timestamp: Self.sparkNow()),
            ]
            afterCompeting()
        }
        return try await service.send(bolt11: Self.invoice)
    }

    func testOfTwoOverlappingSparkSendsOfOneInvoiceOnlyOneReachesSparkAndTheOtherReturnsItsPaidOutcome() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())

        let sent = try await sendOverACompetingSparkSend(listedAs: .succeeded)

        XCTAssertEqual(rail.sends, 1, "Spark sent an invoice it sent meanwhile")
        XCTAssertEqual(sent, hash, "a paid send left its caller pending")
    }

    func testASparkSendRefusedForACompetingOneThatFailedReturnsTheFailure() async throws {
        do {
            _ = try await sendOverACompetingSparkSend(listedAs: .failed)
            XCTFail("A send refused for a competing one that failed reported success")
        } catch {
            XCTAssertTrue(error is Bitkit.ChannelFreeRailSendRefused, "\(error)")
        }
        XCTAssertEqual(rail.sends, 1)
    }

    func testASparkSendRefusedForAFailedCompetingOneStaysPendingWhenASendEndsDuringItsRead() async throws {
        let hash = try Self.invoiceHash()
        let service = Bitkit.LightningService.shared
        defer { service.endRailSend(paymentHash: hash) }
        try listOnSpark(.failed)

        // Asked directly, as another send can only start in the instant after the refused one ends.
        XCTAssertTrue(service.beginRailSend(paymentHash: hash))
        rail.onList = { service.endRailSend(paymentHash: hash) }
        let settled = try await service.settledRecordedRailSend(paymentHash: hash, since: service.attemptMark)

        XCTAssertNil(settled)
    }

    func testASparkSendRefusedForAFailedCompetingOneStaysPendingWhenASendStartsDuringItsRead() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared

        // A Spark retry is recorded while Spark's list is read.
        await assertPendingOverACompetingSparkSend { [rail] in
            rail?.onList = { service.recordRailAttempt(paymentHash: hash) }
        }
    }

    private func assertPendingOverACompetingSparkSend(
        afterCompeting: @escaping () -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await sendOverACompetingSparkSend(listedAs: .failed, afterCompeting: afterCompeting)
            XCTFail("A send refused for a competing one reported success", file: file, line: line)
        } catch {
            XCTAssertTrue(PrivatePaykitService.isDuplicatePaymentError(error), "\(error)", file: file, line: line)
        }
        XCTAssertEqual(rail.sends, 1, file: file, line: line)
    }

    func testOnlyASparkPreferringSendPaysAnInvoicesSparkAddressByTransfer() {
        XCTAssertTrue(Bitkit.SparkManager.paysBySparkTransfer(prefersSpark: true, sparkTransferFeeSats: 0))
        XCTAssertFalse(Bitkit.SparkManager.paysBySparkTransfer(prefersSpark: false, sparkTransferFeeSats: 0))
        XCTAssertFalse(Bitkit.SparkManager.paysBySparkTransfer(prefersSpark: true, sparkTransferFeeSats: nil))
        XCTAssertFalse(Bitkit.SparkManager.paysBySparkTransfer(prefersSpark: false, sparkTransferFeeSats: nil))
    }

    /// Now on the service's clock, as Spark dates an attempt at its start.
    private static func sparkNow() -> UInt64 {
        UInt64(Bitkit.LightningService.shared.now().timeIntervalSince1970)
    }

    /// Sends the fixture invoice over Spark while Spark lists an earlier attempt of it that failed, `first`.
    private func sendARetryAfterAFailedAttempt() async throws -> String {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch() + 60)) }
        rail.payments = [
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: 100),
        ]
        try await sendOverSpark()
        rail.balanceSats = 0
        return hash
    }

    func testASentRetryStaysHeldWhileSparkListsOnlyAnEarlierFailure() async throws {
        let hash = try await sendARetryAfterAFailedAttempt()

        // Spark took the retry but lists only the attempt before it.
        await assertRefusedAsDuplicate()
        let status = await PaykitLightningPaymentProofLookup.railStatus(paymentHash: hash)
        XCTAssertEqual(status, .pending, "the retry read as failed by the earlier attempt's failure")

        rail.payments.append(
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: Self.sparkNow())
        )
        await assertReachesSpark()
    }

    func testALateFailureOfAnEarlierAttemptKeepsARetryHeld() async throws {
        let hash = try await sendARetryAfterAFailedAttempt()

        // A failure Spark dates before the send is an earlier attempt's; one dated at the send is its own and ends it.
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .failed(paymentId: hash, paymentHash: hash, reason: nil),
            paymentCreatedAt: 100
        )
        await assertRefusedAsDuplicate()
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .failed(paymentId: hash, paymentHash: hash, reason: nil),
            paymentCreatedAt: Self.sparkNow()
        )
        await assertReachesSpark()
    }

    func testASentRetrySparkNeverListsEndsPastItsInvoicesExpiry() async throws {
        _ = try await sendARetryAfterAFailedAttempt()
        await assertRefusedAsDuplicate()

        let expiresAt = try Self.invoiceExpiresAt()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt - 1) }
        await assertRefusedAsDuplicate()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt) }
        await assertReachesSpark()
    }

    func testARetryThatHoldsTheInvoiceWhileAnExpiredSendSettlesStaysHeld() async throws {
        let hash = try await sendARetryAfterAFailedAttempt()
        let service = Bitkit.LightningService.shared
        let previousRecord = service.railSendExpired
        defer { service.railSendExpired = previousRecord }
        let expiresAt = try Self.invoiceExpiresAt()
        service.now = { Date(timeIntervalSince1970: expiresAt) }
        // Spark's last sync came after the expiry but before the retry, so only a lost hold lets the invoice go out again.
        rail.syncedAfter = { seconds in seconds.map { $0 <= UInt64(expiresAt) } ?? true }
        // While the expired send's row is written, its own failure ends it and a retry of the invoice goes to Spark.
        service.railSendExpired = { [self] _ in
            service.railSendExpired = nil
            service.emitChannelFreeRailEvent(.failed(paymentId: hash, paymentHash: hash, reason: nil), paymentCreatedAt: Self.sparkNow())
            service.now = { Date(timeIntervalSince1970: expiresAt + 5) }
            try? await sendOverSpark()
            return .failed
        }

        await service.endExpiredRailSendUncertainties()

        rail.balanceSats = 0
        await assertRefusedAsDuplicate()
    }

    /// Attempt A starts at 995 and fails; Spark lists its failure before retry B starts at 1000, inside the clock margin.
    private func sendARetryFiveSecondsAfterAFailedAttempt() async throws -> (hash: String, startedAt: UInt64) {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let startedAt = invoice.secondsSinceEpoch() + 60
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: TimeInterval(startedAt)) }
        rail.payments = [
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: startedAt - 5),
        ]
        try await sendOverSpark()
        rail.balanceSats = 0
        return (hash, startedAt)
    }

    func testAFailureOfAnAttemptFiveSecondsBeforeARetryKeepsTheRetryHeld() async throws {
        let (hash, startedAt) = try await sendARetryFiveSecondsAfterAFailedAttempt()
        final class Failures: @unchecked Sendable { var count = 0 }
        let failures = Failures()
        Bitkit.LightningService.shared.setEventCallback { event in
            if case .payment(.failed) = event {
                failures.count += 1
            }
        }

        // Spark lists only A's failure, then A's failure event arrives late.
        await assertRefusedAsDuplicate()
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .failed(paymentId: hash, paymentHash: hash, reason: nil),
            paymentCreatedAt: startedAt - 5
        )
        XCTAssertEqual(failures.count, 0, "A's failure reached B's screen")
        await assertRefusedAsDuplicate()
        XCTAssertTrue(Bitkit.LightningService.shared.isEarlierRailAttempt(paymentHash: hash, createdAt: startedAt - 5))

        // B's own failure ends it.
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .failed(paymentId: hash, paymentHash: hash, reason: nil),
            paymentCreatedAt: startedAt
        )
        await assertReachesSpark()
    }

    func testASparkSendIsRefusedWhileSparkCantList() async throws {
        // After a relaunch only Spark's list shows the failures Spark dated for the invoice, so the send can't be dated.
        rail.listError = NSError(domain: "spark", code: 3)
        rail.balanceSats = 100_000

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the Spark send to be refused")
        } catch {
            XCTAssertTrue(error is Bitkit.ChannelFreeRailSendRefused, "\(error)")
        }
        XCTAssertNil(rail.sentBolt11)
    }

    func testASendHeldWhileSparksListIsReadIsNotSettledFromThatList() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let startedAt = 1000
        rail.payments = [
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: UInt64(startedAt)),
        ]
        // A send of the invoice is held while the list is read, so the list was read before it started.
        rail.onList = {
            service.railAttemptsStore.set([hash: startedAt], forKey: Self.uncertainRailSendsKey)
        }

        _ = try await service.channelFreeRailPayments()

        XCTAssertEqual(service.railSendHolds[hash], startedAt, "a list read before the send settled it")
    }

    func testARetryWhoseHoldEndsDuringTheReadWithoutItsResultListedStaysPending() async throws {
        let (hash, _) = try await sendARetryFiveSecondsAfterAFailedAttempt()
        let service = Bitkit.LightningService.shared
        // The retry's success event ends its hold during the read, and Spark lists only A's failure on every read.
        rail.onList = {
            service.railAttemptsStore.set([String: Int](), forKey: Self.uncertainRailSendsKey)
        }

        let payments = try await service.channelFreeRailPayments().filter { $0.paymentHash == hash }

        XCTAssertTrue(payments.contains { $0.status == .pending }, "the retry read as A's failure")
    }

    func testARetryHeldWhileSparksListIsReadReadsPending() async throws {
        let (hash, startedAt) = try await sendARetryFiveSecondsAfterAFailedAttempt()
        let service = Bitkit.LightningService.shared
        // No hold before the read; a retry takes one while Spark's list, showing only A's failure, is read.
        service.railAttemptsStore.set([String: Int](), forKey: Self.uncertainRailSendsKey)
        rail.onList = {
            service.railAttemptsStore.set([hash: Int(startedAt) + 30], forKey: Self.uncertainRailSendsKey)
        }

        let payments = try await service.channelFreeRailPayments().filter { $0.paymentHash == hash }

        XCTAssertTrue(payments.contains { $0.status == .pending }, "the retry held during the read read as A's failure")
    }

    func testARetryThatStartsAndEndsWhileSparksListIsReadReadsPending() async throws {
        let (hash, _) = try await sendARetryFiveSecondsAfterAFailedAttempt()
        let service = Bitkit.LightningService.shared
        // No hold before the read; a retry records its attempt and its success ends its hold while the list, showing
        // only A's failure, is read.
        service.railAttemptsStore.set([String: Int](), forKey: Self.uncertainRailSendsKey)
        rail.onList = {
            service.recordRailAttempt(paymentHash: hash)
        }

        let payments = try await service.channelFreeRailPayments().filter { $0.paymentHash == hash }

        XCTAssertTrue(payments.contains { $0.status == .pending }, "the retry read as A's failure")
    }

    func testARetryInFlightWhenSparksListIsReadReadsPendingAfterItEnds() async throws {
        let (hash, _) = try await sendARetryFiveSecondsAfterAFailedAttempt()
        let service = Bitkit.LightningService.shared
        // No hold before the read; a retry in flight when it starts ends while the list, showing only A's failure, is read.
        service.railAttemptsStore.set([String: Int](), forKey: Self.uncertainRailSendsKey)
        XCTAssertTrue(service.beginRailSend(paymentHash: hash))
        defer { service.endRailSend(paymentHash: hash) }
        rail.onList = {
            service.endRailSend(paymentHash: hash)
        }

        let payments = try await service.channelFreeRailPayments().filter { $0.paymentHash == hash }

        XCTAssertTrue(payments.contains { $0.status == .pending }, "the retry read as A's failure")
    }

    func testASparkSendCheckedAgainBeforeARetryGoesOut() async throws {
        rail.balanceSats = 100_000
        rail.submissionChecks = 2

        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sends, 1)
    }

    func testASparkSendFailingBeforeItRecordsItsAttemptTakesNoHold() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.balanceSats = 100_000
        // Another send records its attempt after this one's checks; this one's own check then fails before submission.
        final class Entered: @unchecked Sendable { var value = false }
        let entered = Entered()
        rail.onSend = {
            entered.value = true
            service.recordRailAttempt(paymentHash: hash)
        }

        do {
            _ = try await service.send(bolt11: Self.invoice, beforeSubmission: { throw NSError(domain: "request", code: 1) })
            XCTFail("Expected the send's own check to fail")
        } catch {
            XCTAssertEqual((error as NSError).domain, "request", "\(error)")
        }

        XCTAssertTrue(entered.value, "the send never reached Spark's send call")
        XCTAssertNil(service.railSendHolds[hash], "a send that never reached Spark took a hold")
    }

    func testAnExpiredSendStaysHeldUntilASyncAfterItsExpiry() async throws {
        let (hash, _) = try await sendARetryFiveSecondsAfterAFailedAttempt()
        let service = Bitkit.LightningService.shared
        let previousRecord = service.railSendExpired
        defer { service.railSendExpired = previousRecord }
        final class Calls: @unchecked Sendable { var count = 0 }
        let calls = Calls()
        service.railSendExpired = { _ in
            calls.count += 1
            return .failed
        }
        let expiresAt = try Self.invoiceExpiresAt()
        service.now = { Date(timeIntervalSince1970: expiresAt) }
        // Spark's last sync came after the send, but before its invoice expired.
        rail.syncedAfter = { ($0 ?? 0) < UInt64(expiresAt) }

        await service.endExpiredRailSendUncertainties()

        XCTAssertEqual(calls.count, 0, "a sync before the expiry settled the send")
        XCTAssertNotNil(service.railSendHolds[hash])

        rail.syncedAfter = { _ in true }
        await service.endExpiredRailSendUncertainties()

        XCTAssertEqual(calls.count, 1)
        XCTAssertNil(service.railSendHolds[hash])
    }

    func testASparkSendRefusedBeforeSubmissionKeepsAnotherSendsAttemptAndHold() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.balanceSats = 100_000
        // Send A of the invoice went out and returned after this send's checks, then Spark refuses this one before
        // submission, as A spent the balance.
        rail.onSend = {
            service.railAttemptsStore.set([hash], forKey: Self.railAttemptsKey)
            service.railAttemptsStore.set([hash: 1000], forKey: Self.uncertainRailSendsKey)
        }
        rail.refusal = Bitkit.ChannelFreeRailSendRefused(reason: "insufficient balance")

        _ = try? await service.send(bolt11: Self.invoice)

        XCTAssertEqual(service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey), [hash], "A's attempt was released")
        XCTAssertNotNil(service.railSendHolds[hash], "A's hold was ended")
    }

    func testAnExpiredRetryFailsItsOwnRowWhenSparkListsOnlyTheFailureFiveSecondsBeforeIt() async throws {
        let (hash, startedAt) = try await sendARetryFiveSecondsAfterAFailedAttempt()
        let service = Bitkit.LightningService.shared
        let previousRecord = service.railSendExpired
        defer { service.railSendExpired = previousRecord }
        final class Written: @unchecked Sendable { var attempt: Payment?; var calls = 0 }
        let written = Written()
        service.railSendExpired = { hash in
            written.calls += 1
            written.attempt = SparkManager.expiredSendAttempt(
                [Self.sparkPayment(hash: hash, status: .failed, timestamp: startedAt - 5)], paymentHash: hash
            ) { service.isEarlierRailAttempt(paymentHash: $0, createdAt: $1) }
            return .failed
        }
        let expiresAt = try Self.invoiceExpiresAt()
        service.now = { Date(timeIntervalSince1970: expiresAt) }

        await service.endExpiredRailSendUncertainties()

        XCTAssertEqual(written.calls, 1)
        XCTAssertNil(written.attempt, "A's details were picked for B's row instead of failing it in place")
        XCTAssertNotNil(
            SparkManager
                .expiredSendAttempt([Self.sparkPayment(hash: hash, status: .failed, timestamp: startedAt)], paymentHash: hash) { _, _ in false }
        )
    }

    func testAnExpiredSendSparkStillListsPendingIsDecidedByThatAttempt() {
        let hash = String(repeating: "cd", count: 32)
        let pending = Self.sparkPayment(hash: hash, status: .pending, timestamp: 100)
        let failed = Self.sparkPayment(hash: hash, status: .failed, timestamp: 200)

        let deciding = SparkManager.expiredSendDecidingAttempt([pending, failed], paymentHash: hash) { _, _ in true }

        XCTAssertEqual(deciding?.status, .pending)
    }

    func testAnEarlierFailureWhileARetryEntersSparksSendCallStaysOffItsScreen() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch() + 60)) }
        final class Failures: @unchecked Sendable { var count = 0 }
        let failures = Failures()
        Bitkit.LightningService.shared.setEventCallback { event in
            if case .payment(.failed) = event {
                failures.count += 1
            }
        }
        // The earlier attempt's failure arrives while the retry is in Spark's send call, before it is submitted.
        rail.beforeSubmit = {
            Bitkit.LightningService.shared.emitChannelFreeRailEvent(
                .failed(paymentId: hash, paymentHash: hash, reason: nil),
                paymentCreatedAt: 100
            )
        }

        try await sendOverSpark()

        XCTAssertEqual(failures.count, 0, "an earlier attempt's failure reached the retry's screen")
        rail.beforeSubmit = nil
        rail.balanceSats = 0
        await assertRefusedAsDuplicate()
    }

    func testARetryIsRefusedWhileSparkListsAnyAttemptPending() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch() + 60)) }
        rail.payments = [
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .pending, preimage: nil, timestamp: 100),
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: 200),
        ]
        rail.balanceSats = 100_000

        await assertRefusedAsDuplicate()
    }

    private func sendOverSpark() async throws {
        rail.balanceSats = 100_000
        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        XCTAssertEqual(rail.sentBolt11, Self.invoice)
        rail.sentBolt11 = nil
    }

    private func assertRefusedAsDuplicate(file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the send to be refused as a duplicate", file: file, line: line)
        } catch {
            XCTAssertTrue(PrivatePaykitService.isDuplicatePaymentError(error), "\(error)", file: file, line: line)
        }
        XCTAssertNil(rail.sentBolt11, file: file, line: line)
    }

    /// A send that gets past the checks reaches Spark, which refuses it here before it is submitted, so nothing is recorded.
    private func assertReachesSpark(file: StaticString = #filePath, line: UInt = #line) async {
        rail.refusal = Bitkit.ChannelFreeRailSendRefused(reason: "reached Spark")
        defer { rail.refusal = nil }
        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected Spark to refuse the send", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Bitkit.ChannelFreeRailSendRefused)?.reason, "reached Spark", "\(error)", file: file, line: line)
        }
    }

    /// While Spark can't list its payments it can't date a new send, so none goes out, but no earlier attempt is reported
    /// as pending either.
    private func assertIsNotHeldAsPending(file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("A send Spark can't date went out", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Bitkit.ChannelFreeRailSendRefused)?.isRestoredInvoiceUnverified, false, "\(error)", file: file, line: line)
        }
    }

    func testCanSendLeavesRoomForTheSparkFee() {
        rail.balanceSats = 100_000
        let sendable = Bitkit.ChannelFreeRailFees.sendableSats(balanceSats: 100_000)

        XCTAssertEqual(rail.sendableSats, sendable)
        XCTAssertTrue(Bitkit.LightningService.shared.canSend(amountSats: sendable))
        XCTAssertFalse(Bitkit.LightningService.shared.canSend(amountSats: 100_000))
    }

    func testAnAmountlessInvoiceNeedsSparkToHoldFunds() {
        rail.balanceSats = 0
        XCTAssertFalse(Bitkit.LightningService.shared.canSend(amountSats: 0), "An empty Spark wallet offered Spending for an amountless invoice")

        rail.balanceSats = 10000
        XCTAssertTrue(Bitkit.LightningService.shared.canSend(amountSats: 0))
    }

    func testSendableSatsFitsTheFeeBesideTheAmount() {
        for balance: UInt64 in [0, 1, 400, 401, 9572, 100_000, 21_000_000] {
            let sendable = Bitkit.ChannelFreeRailFees.sendableSats(balanceSats: balance)
            let fee = (sendable * Bitkit.ChannelFreeRailFees.serviceFeePpm + 999_999) / 1_000_000
            XCTAssertLessThanOrEqual(sendable + fee, balance, "\(balance)")
            let next = sendable + 1
            let nextFee = (next * Bitkit.ChannelFreeRailFees.serviceFeePpm + 999_999) / 1_000_000
            XCTAssertGreaterThan(next + nextFee, balance, "\(balance) leaves room for more")
        }
        XCTAssertEqual(Bitkit.ChannelFreeRailFees.sendableSats(balanceSats: 100_000), 99750)
    }

    func testDuplicatePaymentCheckFailsClosedWhenTheRailCannotListItsPayments() async {
        rail.listError = NSError(domain: "spark", code: 1)

        let attempted = await PrivatePaykitService.shared.hasAttemptedOutboundBolt11Payment(paymentHash: "out")
        let proof = await PaykitLightningPaymentProofLookup.railStatus(paymentHash: "out")

        XCTAssertNil(attempted, "An unknown attempt must not read as never paid")
        guard case .unavailable = proof else { return XCTFail("Expected an unavailable proof, got \(proof)") }
    }

    func testDuplicatePaymentCheckSeesARailAttempt() async {
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: "out", direction: .outbound, status: .pending, preimage: nil)]
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        service.nodePayments = { [] }
        defer { service.nodePayments = nodePayments }

        let attempted = await PrivatePaykitService.shared.hasAttemptedOutboundBolt11Payment(paymentHash: "out")
        let fresh = await PrivatePaykitService.shared.hasAttemptedOutboundBolt11Payment(paymentHash: "new")

        XCTAssertEqual(attempted, true)
        XCTAssertEqual(fresh, false)
    }

    func testRetriedInvoiceSettlesFromItsLiveAttempt() {
        let failed = Bitkit.ChannelFreeRailPayment(paymentHash: "aa", direction: .outbound, status: .failed, preimage: nil, timestamp: 20)
        let retry = Bitkit.ChannelFreeRailPayment(
            paymentHash: "AA", direction: .outbound, status: .succeeded, preimage: "pp", timestamp: 10, feeSats: 3
        )
        let received = Bitkit.ChannelFreeRailPayment(paymentHash: "aa", direction: .inbound, status: .pending, preimage: nil, timestamp: 30)

        let latest = Bitkit.ChannelFreeRailPayment.latestOutboundAttempt([failed, retry, received], paymentHash: "aa")

        XCTAssertEqual(latest, retry)
        XCTAssertEqual(Bitkit.ChannelFreeRailPayment.latestOutboundAttempt([failed], paymentHash: "aa"), failed)
    }

    func testTheSendSheetCountsSparksFeeBesideTheAmount() {
        XCTAssertFalse(SendSheet.sparkCanPay(amountSats: 100_000, isReady: true, balanceSats: 100_000))
        XCTAssertTrue(SendSheet.sparkCanPay(amountSats: 99750, isReady: true, balanceSats: 100_000))
    }

    func testTheSendSheetNeverWaitsForSparkBeforeARecipientIsDecoded() {
        for route in [SendRoute.options, .contact, .manual, .comingSoon] {
            XCTAssertTrue(SendSheet.isRecipientStep(route), "\(route)")
        }
        for route in [SendRoute.amount, .confirm, .quickpay, .lnurlPayAmount] {
            XCTAssertFalse(SendSheet.isRecipientStep(route), "\(route)")
        }
    }

    func testALateSparkStartLeavesASubmittedSendAlone() {
        XCTAssertTrue(SendSheet.isPastReview(.success(paymentId: "id")))
        XCTAssertTrue(SendSheet.isPastReview(.quickpay))
        XCTAssertFalse(SendSheet.isPastReview(.amount))
        XCTAssertFalse(SendSheet.isPastReview(.confirm))
        XCTAssertFalse(SendSheet.isPastSubmission(.quickpay, quickPayStarted: false))
        XCTAssertTrue(SendSheet.isPastSubmission(.quickpay, quickPayStarted: true))
        XCTAssertTrue(SendSheet.isPastSubmission(.success(paymentId: "id"), quickPayStarted: false))
        XCTAssertFalse(SendSheet.isPastSubmission(.confirm, quickPayStarted: false))
    }

    func testSparkLiftsAStaleSendLimitBeforeTheNodeRuns() {
        var channels = -1
        var spending = 1000
        func refresh(_ spark: UInt64, exiting: Bool = false) {
            spending = WalletViewModel.maxSendLightningWithoutNode(
                channelSats: &channels, currentSats: spending, sparkSendableSats: spark, isExiting: exiting
            )
        }
        refresh(9000)
        XCTAssertEqual(spending, 9000)
        XCTAssertEqual(channels, 1000)
        refresh(2000)
        XCTAssertEqual(spending, 2000)
        refresh(2000, exiting: true)
        XCTAssertEqual(spending, 1000)
        channels = 0
        refresh(0)
        XCTAssertEqual(spending, 0)
    }

    func testQuickPayRetryStartsWithAFreshValidationHold() {
        let flow = SendPresentationState(initialRoute: .quickpay)
        flow.quickPayAwaitsValidation = true
        flow.hasValidatedAfterSync = true
        flow.beginQuickPayRetry()
        XCTAssertEqual(flow.quickPaySession, 1)
        XCTAssertFalse(flow.quickPayAwaitsValidation)
        XCTAssertFalse(flow.hasValidatedAfterSync)
    }

    func testDeferredValidationChecksTheEnteredAmountOfAnAmountlessInvoice() {
        XCTAssertEqual(SendSheet.deferredLightningAmount(requested: nil, invoiceSats: 0, enteredSats: 200_000), 200_000)
        XCTAssertEqual(SendSheet.deferredLightningAmount(requested: nil, invoiceSats: 0, enteredSats: nil), 0)
        XCTAssertEqual(SendSheet.deferredLightningAmount(requested: nil, invoiceSats: 1000, enteredSats: 200_000), 1000)
        XCTAssertEqual(SendSheet.deferredLightningAmount(requested: 5000, invoiceSats: 0, enteredSats: 200_000), 5000)
    }

    func testASyncMissedOnARecipientStepIsValidatedWhenItsTargetOpens() {
        // The first sync landed while Manual Continue was still decoding, so the target it opens is validated then.
        XCTAssertTrue(SendSheet.validatesOnLeavingRecipientStep(missedValidation: true, route: .confirm))
        XCTAssertTrue(SendSheet.validatesOnLeavingRecipientStep(missedValidation: true, route: .amount))
        XCTAssertFalse(SendSheet.validatesOnLeavingRecipientStep(missedValidation: true, route: .manual))
        XCTAssertFalse(SendSheet.validatesOnLeavingRecipientStep(missedValidation: false, route: .confirm))
    }

    func testAManualContinueRoutesOnlyIntoTheVisitItStartedFrom() {
        XCTAssertTrue(SendEnterManuallyView.continueOwnsVisit(isShowing: true, pathAtContinue: [.manual], path: [.manual]))
        // Back, then Enter Manually again: an equal path, but a new visit
        XCTAssertFalse(SendEnterManuallyView.continueOwnsVisit(isShowing: false, pathAtContinue: [.manual], path: [.manual]))
        XCTAssertFalse(SendEnterManuallyView.continueOwnsVisit(isShowing: true, pathAtContinue: [.manual], path: []))
    }

    func testOnlyAnUnroutedOnchainPaymentIsPaidFromSavings() {
        XCTAssertTrue(SendSheet.paysFromSavings(isLightningPayment: false, hasOnchainInvoice: true, isRouted: false))
        XCTAssertFalse(SendSheet.paysFromSavings(isLightningPayment: true, hasOnchainInvoice: true, isRouted: false))
        XCTAssertFalse(SendSheet.paysFromSavings(isLightningPayment: false, hasOnchainInvoice: false, isRouted: false), "a withdrawal")
        XCTAssertFalse(SendSheet.paysFromSavings(isLightningPayment: false, hasOnchainInvoice: true, isRouted: true))
    }

    func testAPaymentFromSavingsIsDecidedWithoutSpark() {
        XCTAssertTrue(SendSheet.canValidate(awaitsSpark: true, paysFromSavings: true, sparkWaitExpired: false))
        XCTAssertTrue(SendSheet.canValidate(awaitsSpark: false, paysFromSavings: false, sparkWaitExpired: false))
        XCTAssertTrue(SendSheet.canValidate(awaitsSpark: true, paysFromSavings: false, sparkWaitExpired: true))
        XCTAssertFalse(SendSheet.canValidate(awaitsSpark: true, paysFromSavings: false, sparkWaitExpired: false))
    }

    func testAHardwareWalletCoversOnlyWhatItHolds() {
        XCTAssertTrue(SendSheet.hardwareCovers(amountSats: 100_000, invoiceAmountSats: nil, hardwareFundingSats: 150_000))
        // A hardware balance short of the send is no way out, so the overlay and its timeout stay
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: 100_000, invoiceAmountSats: nil, hardwareFundingSats: 500))
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: nil, hardwareFundingSats: 500))
    }

    func testHardwareCoverReadsAFixedInvoiceBeforeConfirmSeedsTheAmount() {
        // Manual entry and the scanner reach Confirm before it seeds the amount from the invoice
        XCTAssertTrue(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: 30000, hardwareFundingSats: 60000))
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: 80000, hardwareFundingSats: 60000))
        // An amount already entered wins over the invoice's
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: 80000, invoiceAmountSats: 30000, hardwareFundingSats: 60000))
    }

    func testHardwareCoverSurvivesAnAmountAtTheUInt64Bound() {
        // A scanned BIP21 amount near UInt64.max must not overflow when the fee is weighed
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: .max, hardwareFundingSats: 60000))
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: .max - 50, hardwareFundingSats: .max))
        XCTAssertTrue(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: .max - 110, hardwareFundingSats: .max))
    }

    func testHardwareCoverLeavesRoomForTheFee() {
        // A balance equal to the invoice can't pay any fee, so the Savings wait and its timeout stay
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: 30000, hardwareFundingSats: 30000))
        // 109 sats left can't pay the 110 a no-change hardware send needs, so the wait stays
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: 30000, hardwareFundingSats: 30109))
        // A 30,120-sat balance in one coin pays 30,000 with no change at 1 sat/vbyte (fee 120), so From must stay reachable
        XCTAssertTrue(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: 30000, hardwareFundingSats: 30110))
        XCTAssertTrue(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: 30000, hardwareFundingSats: 30120))
    }

    func testOnlyTheActiveQuickpayRouteMayStart() {
        XCTAssertTrue(SendSheet.isActiveQuickPayRoute(path: [.quickpay], root: .options))
        XCTAssertTrue(SendSheet.isActiveQuickPayRoute(path: [], root: .quickpay))
        // Validation replaced it with Savings Amount; the departing screen sees its hold released afterwards
        XCTAssertFalse(SendSheet.isActiveQuickPayRoute(path: [.amount], root: .options))
        XCTAssertFalse(SendSheet.isActiveQuickPayRoute(path: [], root: .amount))
    }

    func testAPushedQuickpayStaysHeldWhileItsValidationWaitsForSavings() {
        // Spark became ready during the decode with too little: Savings decides after its first sync
        XCTAssertTrue(SendSheet.holdsQuickPayForValidation(.waiting, route: .quickpay))
        XCTAssertFalse(SendSheet.holdsQuickPayForValidation(.ready, route: .quickpay))
        XCTAssertFalse(SendSheet.holdsQuickPayForValidation(.waiting, route: .amount))
    }

    func testAPushedQuickpayWaitsForAMissedValidation() {
        // Spark connected while the scan decoded: the validation run as QuickPay opens may switch to Savings
        XCTAssertTrue(SendSheet.holdsPushedQuickPay(isWaiting: false, missedValidation: true))
        XCTAssertTrue(SendSheet.holdsPushedQuickPay(isWaiting: true, missedValidation: false))
        XCTAssertFalse(SendSheet.holdsPushedQuickPay(isWaiting: false, missedValidation: false))
    }

    func testAUsdtFormIgnoresAnAbandonedBitcoinTarget() {
        XCTAssertFalse(SendSheet.reviewsBitcoinTarget(.usdtAddress(recipient: "0xabc", amount: "")))
        XCTAssertFalse(SendSheet.reviewsBitcoinTarget(.usdt(recipient: "0xabc", amount: "")))
        XCTAssertFalse(SendSheet.reviewsBitcoinTarget(.manual))
        XCTAssertTrue(SendSheet.reviewsBitcoinTarget(.confirm))
        XCTAssertTrue(SendSheet.reviewsBitcoinTarget(.quickpay))
        // A sync missed during a scan is not validated when a USDT form opens
        XCTAssertFalse(SendSheet.validatesOnLeavingRecipientStep(missedValidation: true, route: .usdtAddress(recipient: "0xabc", amount: "")))
    }

    func testOnlyAScanInFlightNotesAMissedValidation() {
        XCTAssertTrue(SendSheet.notesMissedValidation(route: .manual, isScanInFlight: true))
        // A target the payer went Back from is abandoned, so a later USDT route must not validate it
        XCTAssertFalse(SendSheet.notesMissedValidation(route: .manual, isScanInFlight: false))
        XCTAssertFalse(SendSheet.notesMissedValidation(route: .options, isScanInFlight: false))
        XCTAssertFalse(SendSheet.notesMissedValidation(route: .confirm, isScanInFlight: true))
    }

    func testOnlyATimeoutThatLeavesTheOverlayUpShowsConnectionIssues() {
        for stillWaits in [false, true] {
            XCTAssertTrue(SendSheet.timeoutShowsConnectionIssues(fallback: nil, stillWaits: stillWaits))
            // It ends by itself, with the sync or after its own limit
            XCTAssertFalse(SendSheet.timeoutShowsConnectionIssues(fallback: .waiting, stillWaits: stillWaits))
            XCTAssertFalse(SendSheet.timeoutShowsConnectionIssues(fallback: .failed, stillWaits: stillWaits))
            // A target Spark cannot pay yet keeps the overlay
            XCTAssertEqual(SendSheet.timeoutShowsConnectionIssues(fallback: .ready, stillWaits: stillWaits), stillWaits)
        }
    }

    func testSparkPaysAUnifiedInvoiceOnlyFromSpending() {
        XCTAssertTrue(SendSheet.spendingPays(hasOnchainInvoice: false, paysFromSpending: false))
        XCTAssertTrue(SendSheet.spendingPays(hasOnchainInvoice: true, paysFromSpending: true))
        XCTAssertFalse(SendSheet.spendingPays(hasOnchainInvoice: true, paysFromSpending: false))
    }

    func testAUnifiedInvoicePaidFromSavingsIsNoLightningPayment() {
        XCTAssertFalse(SendSheet.isLightningPayment(
            hasLightningInvoice: true, hasLnurlPay: false, hasOnchainInvoice: true, paysFromSpending: false
        ))
        XCTAssertTrue(SendSheet.isLightningPayment(
            hasLightningInvoice: true, hasLnurlPay: false, hasOnchainInvoice: true, paysFromSpending: true
        ))
        XCTAssertTrue(SendSheet.isLightningPayment(
            hasLightningInvoice: true, hasLnurlPay: false, hasOnchainInvoice: false, paysFromSpending: false
        ))
        XCTAssertFalse(SendSheet.isLightningPayment(
            hasLightningInvoice: false, hasLnurlPay: true, hasOnchainInvoice: true, paysFromSpending: false
        ))
        XCTAssertTrue(SendSheet.isLightningPayment(
            hasLightningInvoice: false, hasLnurlPay: true, hasOnchainInvoice: false, paysFromSpending: false
        ))
    }

    func testAFundingSwitchKeepsTheTypedBitcoinAmount() {
        XCTAssertEqual(SendAmountView.draftToKeep(amountSats: 12345, usesUsdt: false), 12345)
        XCTAssertEqual(SendAmountView.draftToKeep(amountSats: 0, usesUsdt: false), 0)
        XCTAssertNil(SendAmountView.draftToKeep(amountSats: 12345, usesUsdt: true))
    }

    func testASpendingConfirmIsHeldWhileItsFallbackWaitsForTheFirstSavingsSync() {
        func holds(
            route: SendRoute = .confirm, awaits: Bool = true, hasSynced: Bool = false, sparkCanPay: Bool = false,
            hardwareCovers: Bool = false
        ) -> Bool {
            SendSheet.holdsConfirmForSavingsFallback(
                route: route, fallbackAwaitsSavings: awaits, hasSynced: hasSynced, sparkCanPay: sparkCanPay, hardwareCovers: hardwareCovers
            )
        }
        XCTAssertTrue(holds())
        XCTAssertFalse(holds(awaits: false))
        XCTAssertFalse(holds(hasSynced: true), "The sync decides the fallback")
        XCTAssertFalse(holds(sparkCanPay: true), "Spark became able to pay it")
        XCTAssertFalse(holds(hardwareCovers: true), "Confirm's From offers the hardware wallet")
        XCTAssertFalse(holds(route: .amount), "Another amount can still be typed")
    }

    func testAFallbackIsDecidedWhenSavingsAreCompleteOrTheWaitForThemEnded() {
        XCTAssertTrue(SendSheet.hasSyncedForFallback(awaitsSync: false, hasSynced: true, hasEndedWait: false))
        XCTAssertFalse(
            SendSheet.hasSyncedForFallback(awaitsSync: true, hasSynced: true, hasEndedWait: false), "Savings still catch up"
        )
        XCTAssertTrue(SendSheet.hasSyncedForFallback(awaitsSync: true, hasSynced: true, hasEndedWait: true))
        XCTAssertFalse(
            SendSheet.hasSyncedForFallback(awaitsSync: true, hasSynced: false, hasEndedWait: true), "The first sync decides it"
        )
    }

    func testTheFirstSyncRechecksASpendingReviewSparkNoLongerCovers() {
        func lostCover(
            isUnified: Bool = true, paysFromSpending: Bool = true, sparkCanPay: Bool = false, hasSubmitted: Bool = false
        ) -> Bool {
            SendSheet.spendingReviewLostCover(
                isUnified: isUnified, paysFromSpending: paysFromSpending, sparkCanPay: sparkCanPay, hasSubmitted: hasSubmitted
            )
        }
        XCTAssertTrue(lostCover(), "The balance that could pay went before the swipe")
        XCTAssertFalse(lostCover(sparkCanPay: true), "Spark still pays it")
        XCTAssertFalse(lostCover(hasSubmitted: true), "A submitted payment stays")
        XCTAssertFalse(lostCover(paysFromSpending: false), "Savings was already chosen")
        XCTAssertFalse(lostCover(isUnified: false), "Without an on-chain fallback there is nothing to offer")

        XCTAssertEqual(SendSheet.spendingRecheck(root: .confirm, path: []), .now)
        XCTAssertEqual(SendSheet.spendingRecheck(root: .options, path: [.confirm]), .now)
        // A screen on top of Confirm keeps the check until Confirm shows again
        XCTAssertEqual(SendSheet.spendingRecheck(root: .confirm, path: [.tag]), .onConfirm)
        XCTAssertEqual(SendSheet.spendingRecheck(root: .options, path: [.confirm, .feeRate]), .onConfirm)
        XCTAssertEqual(SendSheet.spendingRecheck(root: .amount, path: [.feeRate]), .none)
        // A review that lost cover under a screen or a swipe waits for Confirm, validated or not
        for validated in [false, true] {
            XCTAssertEqual(SendSheet.firstSyncStep(lostCover: true, recheck: .onConfirm, hasValidatedAfterSync: validated), .deferToConfirm)
            XCTAssertEqual(SendSheet.firstSyncStep(lostCover: true, recheck: .now, hasValidatedAfterSync: validated), .validate)
        }
        XCTAssertEqual(SendSheet.firstSyncStep(lostCover: false, recheck: .onConfirm, hasValidatedAfterSync: false), .validate)
        // Timeout first: the sync finds the wait expired under the overlay and falls back at once
        XCTAssertEqual(
            SendSheet.firstSyncStep(lostCover: true, recheck: .onConfirm, hasValidatedAfterSync: true, overlayHidesExpiredWait: true),
            .fallBack
        )
        // A running swipe is never re-routed, even with the wait expired under the overlay
        XCTAssertEqual(
            SendSheet.firstSyncStep(
                lostCover: true, recheck: .onConfirm, hasValidatedAfterSync: true, overlayHidesExpiredWait: true, isConfirmLocked: true
            ),
            .deferToConfirm
        )
        // Sync first: the pending recheck lets the later timeout run despite the earlier validation
        XCTAssertTrue(SendSheet.timeoutRuns(hasValidatedAfterSync: true, hasSyncedOnchain: true, rechecksSpendingOnConfirm: true))
        XCTAssertFalse(SendSheet.timeoutRuns(hasValidatedAfterSync: true, hasSyncedOnchain: true, rechecksSpendingOnConfirm: false))
        // ... unless a swipe is waiting on its warning or authentication, which keeps its source until it ends
        XCTAssertTrue(SendSheet.timeoutDefersToSwipe(spendingLostCover: true, isConfirmLocked: true))
        XCTAssertFalse(SendSheet.timeoutDefersToSwipe(spendingLostCover: true, isConfirmLocked: false))
        XCTAssertFalse(SendSheet.timeoutDefersToSwipe(spendingLostCover: false, isConfirmLocked: true))
        // Spark's balance drops after the first sync validated Spending: the new wait times out into Savings
        XCTAssertTrue(
            SendSheet.timeoutRuns(hasValidatedAfterSync: true, hasSyncedOnchain: true, rechecksSpendingOnConfirm: false, spendingLostCover: true)
        )
        XCTAssertEqual(SendSheet.firstSyncStep(lostCover: false, recheck: .now, hasValidatedAfterSync: true), .none)
        // A cancelled PIN returns to Confirm; an approved one pays and clears the pending recheck
        XCTAssertEqual(SendSheet.spendingRecheck(root: .confirm, path: [.pin]), .onConfirm)
        // A swipe waiting on its warning or authentication keeps the source it was approved with
        XCTAssertEqual(SendSheet.spendingRecheck(root: .confirm, path: [], isConfirmLocked: true), .onConfirm)
    }

    func testSparkAdmitsAFixedInvoiceOnItsOwnAmount() {
        XCTAssertEqual(SendSheet.sparkAdmissionAmount(invoiceSats: 5000, enteredSats: 1000), 5000)
        XCTAssertEqual(SendSheet.sparkAdmissionAmount(invoiceSats: 0, enteredSats: 1000), 1000)
        XCTAssertEqual(SendSheet.sparkAdmissionAmount(invoiceSats: 0, enteredSats: nil), 0)
    }

    func testASavedDraftBelongsToTheSendThatSavedIt() {
        let send = UUID()
        XCTAssertTrue(SendAmountView.keepsDraft(draftGeneration: send, sendGeneration: send))
        XCTAssertFalse(SendAmountView.keepsDraft(draftGeneration: send, sendGeneration: UUID()))
        XCTAssertFalse(SendAmountView.keepsDraft(draftGeneration: nil, sendGeneration: send))
    }

    func testResettingTheSendDropsItsSavedDraft() {
        let wallet = WalletViewModel()
        wallet.sendAmountDraftGeneration = UUID()
        wallet.resetSendState(speed: .normal)
        XCTAssertNil(wallet.sendAmountDraftGeneration)
    }

    func testARetryRunsTheValidationItSkipped() {
        // Spark connected while the first attempt was in flight, so its validation never ran
        XCTAssertTrue(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            canValidate: true,
            hasValidated: false,
            isWaiting: false,
            sparkCanPay: false
        ))
        // Spark pays the retry itself
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            canValidate: true,
            hasValidated: false,
            isWaiting: false,
            sparkCanPay: true
        ))
        // Already validated, or still waiting for Spark, which validates when it is ready
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            canValidate: true,
            hasValidated: true,
            isWaiting: false,
            sparkCanPay: false
        ))
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            canValidate: false,
            hasValidated: false,
            isWaiting: true,
            sparkCanPay: false
        ))
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            canValidate: true,
            hasValidated: false,
            isWaiting: true,
            sparkCanPay: false
        ))
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: false,
            canValidate: true,
            hasValidated: false,
            isWaiting: false,
            sparkCanPay: false
        ))
    }

    func testAQuickPayThatWaitedStaysHeldUntilValidated() {
        XCTAssertTrue(SendSheet.holdsQuickPay(route: .quickpay, awaitsValidation: true, hasValidated: false, sparkCanPay: false))
        XCTAssertFalse(SendSheet.holdsQuickPay(route: .quickpay, awaitsValidation: true, hasValidated: true, sparkCanPay: false))
        // Opened with Spark ready, QuickPay never waited and pays at once
        XCTAssertFalse(SendSheet.holdsQuickPay(route: .quickpay, awaitsValidation: false, hasValidated: false, sparkCanPay: false))
        XCTAssertFalse(SendSheet.holdsQuickPay(route: .amount, awaitsValidation: true, hasValidated: false, sparkCanPay: false))
        // Spark became able to pay it
        XCTAssertFalse(SendSheet.holdsQuickPay(route: .quickpay, awaitsValidation: true, hasValidated: false, sparkCanPay: true))
    }

    func testTheSendSheetWaitsOnlyWhileSparkMayStillConnect() {
        XCTAssertTrue(SendSheet.waitsForSpark(isAwaited: true, paysFromSavings: false))
        XCTAssertFalse(SendSheet.waitsForSpark(isAwaited: false, paysFromSavings: false), "Spark is ready, off or can't run here")
        XCTAssertFalse(SendSheet.waitsForSpark(isAwaited: true, paysFromSavings: true), "A payment from savings waited for Spark")
        XCTAssertEqual(SendSheet.syncTimeoutSeconds(hasSparkFailed: false), 15)
        XCTAssertEqual(SendSheet.syncTimeoutSeconds(hasSparkFailed: true), 0, "A failed start ends the wait at once")
    }

    func testAScreenDecidedAfterAFailedStartStaysDecidedWhenARetryClearsTheMark() {
        // The wait ended with Spark's failed start. The retry clears the mark while Spark is still awaited.
        XCTAssertTrue(SendSheet.canValidate(awaitsSpark: true, paysFromSavings: false, sparkWaitExpired: true))
        // Savings was picked, so the retry neither shows the overlay again nor runs another timeout
        XCTAssertFalse(SendSheet.waitsForSpark(isAwaited: true, paysFromSavings: true))
        XCTAssertFalse(SendSheet.timeoutRuns(hasValidatedAfterSync: true, hasSyncedOnchain: true, rechecksSpendingOnConfirm: false))
    }

    func testInsufficientFundsInsideTheSparkSendIsARefusal() {
        let failure = Bitkit.SparkManager.sendPaymentFailure(SdkError.InsufficientFunds(tokenIdentifier: nil))

        XCTAssertTrue(failure is Bitkit.ChannelFreeRailSendRefused, "\(failure)")
        XCTAssertFalse(Bitkit.SparkManager.sendPaymentFailure(SdkError.SparkError("operators")) is Bitkit.ChannelFreeRailSendRefused)
    }

    func testSendableSatsDoesNotOverflowOnAHugeBalance() {
        let sendable = Bitkit.ChannelFreeRailFees.sendableSats(balanceSats: UInt64.max)

        XCTAssertLessThan(sendable, UInt64.max)
        XCTAssertGreaterThan(sendable, UInt64.max / 2)
    }

    func testSparkFailureDoesNotEndAChannelRetryOfTheSameInvoice() async throws {
        let hash = "a1a1"
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        Bitkit.LightningService.shared.noteAttempt(on: .ldk, paymentHash: hash)
        let wallet = WalletViewModel()
        var failures = 0
        wallet.addOnEvent(id: "failures") { event in
            if case .payment(.failed) = event {
                failures += 1
            }
        }
        Bitkit.LightningService.shared.setEventCallback { wallet.notifyEventHandlers($0) }

        let wait = Task { try await wallet.waitForLightningPayment(hash: hash, timeoutSeconds: 5) }
        // The event must reach the watcher, so it is emitted only once the watch has started.
        var waited = 0
        while wallet.watchSendContinuations[hash] == nil, waited < 500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        XCTAssertNotNil(wallet.watchSendContinuations[hash], "The send watch never started")
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(.failed(paymentId: hash, paymentHash: hash, reason: .unexpectedError))
        wallet.notifyEventHandlers(.payment(.successful(paymentId: hash, paymentHash: hash, paymentPreimage: "pp", feePaidMsat: 2000)))
        let settled = try await wait.value

        XCTAssertEqual(settled.paymentHash, hash)
        XCTAssertEqual(failures, 0, "No failure may reach the send screen")
        wallet.removeOnEvent(id: "failures")
    }

    func testChannelFailureDoesNotEndASparkRetryOfTheSameInvoice() async throws {
        let hash = "b2b2"
        Bitkit.LightningService.shared.noteAttempt(on: .channelFree, paymentHash: hash)
        let wallet = WalletViewModel()
        Bitkit.LightningService.shared.setEventCallback { wallet.notifyEventHandlers($0) }
        let staleLdkFailure = Bitkit.PaymentEvent.failed(paymentId: hash, paymentHash: hash, reason: .retriesExhausted)

        XCTAssertTrue(Bitkit.LightningService.shared.isStaleFailure(staleLdkFailure, from: .ldk), "The node loop drops it")
        let wait = Task { try await wallet.waitForLightningPayment(hash: hash, timeoutSeconds: 5) }
        try await Task.sleep(nanoseconds: 200_000_000)
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .successful(paymentId: hash, paymentHash: hash, paymentPreimage: "pp", feePaidMsat: 1000)
        )
        let settled = try await wait.value

        XCTAssertEqual(settled.paymentHash, hash)
    }

    func testSettledActivityKeepsItsStatusAgainstAStaleFailure() {
        XCTAssertTrue(ActivityService.keepsLightningStatus(existing: .succeeded, update: .failed, isStaleRailFailure: false))
        XCTAssertTrue(ActivityService.keepsLightningStatus(existing: .pending, update: .failed, isStaleRailFailure: true))
        XCTAssertFalse(ActivityService.keepsLightningStatus(existing: .pending, update: .failed, isStaleRailFailure: false))
        XCTAssertFalse(ActivityService.keepsLightningStatus(existing: .failed, update: .succeeded, isStaleRailFailure: false))
        XCTAssertFalse(ActivityService.keepsLightningStatus(existing: .pending, update: .succeeded, isStaleRailFailure: true))
    }

    func testRailRunsTheSubmissionCheckBeforeSending() async {
        struct Expired: Error {}

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice, beforeSubmission: { throw Expired() })
            XCTFail("Expected the submission check to stop the payment")
        } catch {
            XCTAssertTrue(error is Expired)
            XCTAssertNil(rail.sentBolt11)
        }
    }

    func testProofSettlesFromTheRailOfTheLatestAttempt() {
        typealias Lookup = PaykitLightningPaymentProofLookup
        XCTAssertEqual(Lookup.combined(ldk: .failed, rail: .pending, latestAttempt: .channelFree), .pending)
        XCTAssertEqual(Lookup.combined(ldk: .failed, rail: .succeeded(preimage: "pp"), latestAttempt: .channelFree), .succeeded(preimage: "pp"))
        XCTAssertEqual(Lookup.combined(ldk: .failed, rail: .succeeded(preimage: "pp"), latestAttempt: nil), .succeeded(preimage: "pp"))
        XCTAssertEqual(Lookup.combined(ldk: .pending, rail: .failed, latestAttempt: .ldk), .pending)
        XCTAssertEqual(Lookup.combined(ldk: .failed, rail: .pending, latestAttempt: nil), .pending, "A retry may still be in flight")
        XCTAssertEqual(Lookup.combined(ldk: .failed, rail: .unavailable, latestAttempt: nil), .unavailable, "Spark could hold a retry")
        XCTAssertEqual(Lookup.combined(ldk: .failed, rail: .unknown, latestAttempt: nil), .failed)
        XCTAssertEqual(Lookup.combined(ldk: .unknown, rail: .unknown, latestAttempt: nil), .unknown)
    }

    func testQuickPayPrefersTheLiveAttemptAcrossRails() {
        let record = QuickPayLedgerRecord(amountCents: 100, dayKey: "2026-11-06", invoicePaymentHash: "cc", paymentId: "cc")
        let ldkFailed = QuickPayReconcileRow(paymentId: "cc", invoicePaymentHash: "cc", isOutboundBolt11: true, status: .failed)
        let sparkPaid = QuickPayReconcileRow(railPayment: Bitkit.ChannelFreeRailPayment(
            paymentHash: "cc", direction: .outbound, status: .succeeded, preimage: nil
        ))

        XCTAssertEqual(QuickPaySpendStore.ledgerMatch(record: record, rows: [ldkFailed, sparkPaid])?.status, .succeeded)
    }

    func testAllowanceAutoPayGoesOverSparkWhenTheNodeCantPay() throws {
        let small = try PaykitAllowanceFixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440011", amount: "0.00001")
        let large = try PaykitAllowanceFixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440012", amount: "0.001")

        let nodeCanPay = PaykitAllowanceManager.payable([small, large], nodeCanPay: true, sparkSendableSats: nil)
        let sparkOnly = PaykitAllowanceManager.payable([small, large], nodeCanPay: false, sparkSendableSats: 5000)
        let neither = PaykitAllowanceManager.payable([small, large], nodeCanPay: false, sparkSendableSats: nil)

        XCTAssertEqual(nodeCanPay.map(\.id), [small.id, large.id])
        XCTAssertEqual(sparkOnly.map(\.id), [small.id], "Spark pays what it covers; the rest waits")
        XCTAssertTrue(neither.isEmpty)
    }

    func testSparkReadyTriggersOnceUntilItDropsAgain() {
        var transition = SparkReadinessTransition()
        XCTAssertFalse(transition.becameReady(false))
        XCTAssertTrue(transition.becameReady(true))
        XCTAssertFalse(transition.becameReady(true))
        XCTAssertFalse(transition.becameReady(false))
        XCTAssertTrue(transition.becameReady(true))
    }
}

private final class FakeRail: Bitkit.ChannelFreeLightningRail {
    var isReady = true
    var balanceSats: UInt64 = 9572
    var payments: [Bitkit.ChannelFreeRailPayment] = []
    var routingFeeSats: UInt64 = 0
    var estimateError: Error?
    var listError: Error?
    var sentBolt11: String?
    var sends = 0
    var sentFeeLimitSats: UInt64?
    var sendGate: (() async -> Void)?
    var refusal: Bitkit.ChannelFreeRailSendRefused?
    var refusalAfterSubmission: Bitkit.ChannelFreeRailSendRefused?
    /// Runs while a listing is read, before it returns `payments`.
    var onList: (() -> Void)?
    /// Runs as a send enters Spark, before `refusal`.
    var onSend: (() -> Void)?
    /// Runs as a send is about to be submitted, before `beforeSubmission`.
    var beforeSubmit: (() -> Void)?
    /// How often the send checks `beforeSubmission`, as Spark does again before each retry of the same attempt.
    var submissionChecks = 1
    /// Thrown after the send was submitted, as when the connection drops inside Spark's send.
    var errorAfterSubmission: Error?
    /// Whether the rail's last sync reached it, after the given seconds when there are any.
    var syncedAfter: (UInt64?) -> Bool = { _ in true }
    /// What the operators show of the invoice's sends; unreachable unless a test sets it.
    var sendStatus: Result<LDKNode.PaymentStatus?, Error> = .failure(NSError(domain: "spark operators", code: 1))
    var sendStatusFetches = 0
    /// Runs once, on the next read of the operators' answer, before it returns `sendStatus`.
    var onSendStatus: (() async -> Void)?
    /// Whether the invoice carries a Spark address a Spark-preferring send pays directly.
    var paysBySparkTransfer: Result<Bool, Error> = .success(false)
    var sparkTransferChecks = 0
    var ownSparkAddress: String?
    /// The payment hashes sent under a derived key.
    var keyedSends: Set<String> = []

    func hasKeyedSend(paymentHash: String) -> Bool {
        keyedSends.contains(paymentHash.lowercased())
    }

    func carriesOwnSparkAddress(bolt11: String) async -> Bool {
        bolt11 == ownSparkAddress
    }

    func receive(amountSats: UInt64?, description: String, expirySecs: UInt32) async throws -> String {
        ChannelFreeRailTests.invoice
    }

    func send(
        bolt11: String,
        sats: UInt64?,
        maxFeeSats: UInt64?,
        recheckBeforeSubmission: @escaping () async throws -> Void,
        beforeSubmission: @escaping () throws -> Void
    ) async throws -> PaymentHash {
        onSend?()
        if let refusal {
            throw refusal
        }
        try await recheckBeforeSubmission()
        beforeSubmit?()
        for _ in 0 ..< submissionChecks {
            try beforeSubmission()
        }
        if let refusalAfterSubmission {
            throw refusalAfterSubmission
        }
        if let errorAfterSubmission {
            throw errorAfterSubmission
        }
        await sendGate?()
        sentFeeLimitSats = maxFeeSats
        sentBolt11 = bolt11
        sends += 1
        return "ee"
    }

    func estimateRoutingFees(bolt11: String, amountSats: UInt64?) async throws -> UInt64 {
        if let estimateError {
            throw estimateError
        }
        return routingFeeSats
    }

    func hasSynced(after seconds: UInt64?) async -> Bool {
        syncedAfter(seconds)
    }

    func lightningSendStatus(bolt11: String) async throws -> LDKNode.PaymentStatus? {
        sendStatusFetches += 1
        if let onSendStatus {
            self.onSendStatus = nil
            await onSendStatus()
        }
        return try sendStatus.get()
    }

    func mayPayBySparkTransfer(bolt11: String, sats: UInt64?) async throws -> Bool {
        sparkTransferChecks += 1
        return try paysBySparkTransfer.get()
    }

    func lightningPayments() async throws -> [Bitkit.ChannelFreeRailPayment] {
        onList?()
        if let listError {
            throw listError
        }
        return payments
    }
}
