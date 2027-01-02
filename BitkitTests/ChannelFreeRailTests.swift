@testable import Bitkit
import BitkitCore
import BreezSdkSpark
import LDKNode
import os
import XCTest

@MainActor
final class ChannelFreeRailTests: XCTestCase {
    /// A 20 000 sat regtest invoice, so a payment can be looked up by its hash.
    nonisolated static let invoice =
        "lnbcrt200n1p5hn4c8dqqnp4qwrgh4a03djj2sl34465uwnxhva0gtpjm4u8kvzgc5jergrkm9syypp55lwcgfpkdwuknmekjgted72n0ddl5qtaha7knk7c9n7yrjr4auassp5jgqw0a9w33e2ta4j7gyjrvsvu0lv844w895305nd8spnknq3f2hq9qyysgqcqzp2xqyz5vqrzjq29gjy9sqjrrp48tz7hj2e5vm4l2dukc4csf2mn6qm32u3hted5leapyqqqqqqqtcsqqqqlgqqqqqqgq2qd2gk64eg2kfxtdaryrlh98hvu97jdaxz2ma7aeyuy2uy9vkn9x5qft47p9taju297xnrehva20xcfml7wacuv737xv3xjjzyrtplcxqpfpu9dt"

    /// One without an amount.
    private static let otherInvoice =
        "lnbcrt1p4d5kcvpp5ldcnltt7re50tv7a7jjxv0nzh9xl3e3ktuxqzf09nh2tgxdqdnmssp5xzj6kuaug34a3aqgdvnqge85vdhy9rmsvxnq8s5wpct0u2fxe49shp5plegz60wa3rk9cxru5wtzfdxq32hh50rga6aa6eeh2gl6q0z9g8qxqrrsscqpj9qyysgqt6m4mumhw8emmnw9rcrfhazxk9pewm30yyhhf9ynzl039jwt5xfn4u3n79m6z77pteygwqs57qljk26ztlm27jr5644zfm8spp3yvvqqedvrtd"

    private var rail: FakeRail!
    /// How many sends the node was given.
    private var nodeSends = 0
    private var previousRail: Bitkit.ChannelFreeLightningRail?
    private var previousAttemptsStore: UserDefaults!
    private var previousRailSupported: (@Sendable () async -> Bool)!
    private var previousNow: (() -> Date)!
    private var previousNodePayments: (() async -> [LDKNode.PaymentDetails]?)!
    /// The host app's saved attempts, put back after each test.
    private var savedAttempts: Data?

    override func setUp() {
        super.setUp()
        savedAttempts = UserDefaults.standard.data(forKey: "sparkSendAttempts")
        SparkSendAttempts.clear()
        rail = FakeRail()
        let service = Bitkit.LightningService.shared
        previousRail = service.channelFreeRail
        service.channelFreeRail = rail
        previousAttemptsStore = service.railAttemptsStore
        service.railAttemptsStore = UserDefaults(suiteName: "ChannelFreeRailTests")!
        service.forgetRailAttempts()
        service.forgetLdkAttempts()
        service.clearSparkRestore()
        previousRailSupported = service.channelFreeRailSupported
        service.channelFreeRailSupported = { true }
        previousNow = service.now
        previousNodePayments = service.nodePayments
    }

    override func tearDown() {
        let service = Bitkit.LightningService.shared
        service.forgetRailAttempts()
        service.forgetLdkAttempts()
        service.clearSparkRestore()
        service.railAttemptsStore = previousAttemptsStore
        service.channelFreeRailSupported = previousRailSupported
        service.now = previousNow
        service.nodePayments = previousNodePayments
        service.nodeSend = nil
        service.clearEventCallback()
        service.channelFreeRail = previousRail
        rail = nil
        UserDefaults.standard.set(savedAttempts, forKey: "sparkSendAttempts")
        super.tearDown()
    }

    func testRailEventsBeforeTheNodeCallbackAreDeliveredOnceItIsSet() {
        let hash = "aa"
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .paymentReceived(paymentId: hash, paymentHash: hash, amountMsat: 1000, customRecords: [])
        )
        var received: [String] = []

        Bitkit.LightningService.shared.setEventCallback { event in
            if case let .paymentReceived(_, paymentHash, _, _) = event {
                received.append(paymentHash)
            }
        }

        XCTAssertEqual(received, [hash])
    }

    /// Only the failure of an earlier attempt, which waited as the invoice was reported paid or sent again.
    func testAnEarlierFailureOfAnInvoicePaidOrSentAgainIsNotToldOnceTheNodeCallbackIsSet() {
        let service = Bitkit.LightningService.shared
        let paid = LDKNode.Event.paymentSuccessful(paymentId: "aa", paymentHash: "aa", paymentPreimage: nil, feePaidMsat: 0)
        let failed = { (hash: String, attempt: String) in LDKNode.Event.paymentFailed(paymentId: attempt, paymentHash: hash, reason: nil) }
        for event in [failed("aa", "first"), failed("bb", "first"), paid, failed("aa", "second"), failed("d4d4", "first")] {
            service.emitChannelFreeRailEvent(event)
        }
        service.noteAttempt(on: .channelFree, paymentHash: "d4d4")
        service.emitChannelFreeRailEvent(failed("d4d4", "second"))
        var told: [String] = []

        service.setEventCallback { event in
            switch event {
            case let .paymentFailed(attempt?, hash?, _): told.append("\(hash) \(attempt) failed")
            case let .paymentSuccessful(_, hash, _, _): told.append("\(hash) paid")
            default: break
            }
        }

        XCTAssertEqual(told, ["bb first failed", "aa paid", "aa second failed", "d4d4 second failed"])
    }

    func testLightningWaitFinishesWhenTheRailSettledBeforeWatching() async throws {
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: "ff", direction: .outbound, status: .succeeded, preimage: nil)]

        let settled = try await WalletViewModel().waitForLightningPayment(hash: "ff", timeoutSeconds: 5)

        XCTAssertEqual(settled.paymentHash, "ff")
    }

    /// The list can still show only an earlier attempt, or none, of an invoice reported paid before the watch began.
    func testAWaitBegunAfterAnInvoiceWasReportedPaidEndsAsPaidWhateverSparkStillLists() async throws {
        let failed = Bitkit.ChannelFreeRailPayment(paymentHash: "f1", direction: .outbound, status: .failed, preimage: nil)
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .paymentSuccessful(paymentId: "f1", paymentHash: "f1", paymentPreimage: "pp", feePaidMsat: 2000)
        )

        for listed in [[failed], []] {
            rail.payments = listed

            let settled = try await WalletViewModel().waitForLightningPayment(hash: "f1", timeoutSeconds: 5)

            XCTAssertEqual(settled.paymentHash, "f1")
            XCTAssertEqual(settled.feePaidSats, 2)
        }
    }

    /// The node doesn't answer yet, and no event reaches the wallet before it does.
    func testAWaitThatRunsOutAfterItsInvoiceWasReportedPaidEndsAsPaid() async throws {
        let service = Bitkit.LightningService.shared
        let (silence, silenceEnds) = AsyncStream<Void>.makeStream()
        defer { silenceEnds.finish() }
        service.nodePayments = {
            for await _ in silence {}
            return nil
        }
        service.emitChannelFreeRailEvent(.paymentSuccessful(paymentId: "f3", paymentHash: "f3", paymentPreimage: nil, feePaidMsat: 2000))

        let settled = try await WalletViewModel().waitForLightningPayment(hash: "f3", timeoutSeconds: 0.1, onTimeout: { _ in
            XCTFail("It isn't pending")
        })

        XCTAssertEqual(settled.feePaidSats, 2)
    }

    func testQuickPayReadsAnInvoiceReportedPaidAsPaidWhileSparkStillListsAnEarlierFailure() async throws {
        let failed = Bitkit.ChannelFreeRailPayment(paymentHash: "f2", direction: .outbound, status: .failed, preimage: nil)
        let listed = { [failed] }
        let unreported = try await QuickPayPaymentCoordinator.reconcileRows(railPayments: listed, nodePayments: { [] })
        XCTAssertEqual(unreported?.map(\.status), [.failed])

        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .paymentSuccessful(paymentId: "f2", paymentHash: "f2", paymentPreimage: nil, feePaidMsat: 0)
        )
        let reported = try await QuickPayPaymentCoordinator.reconcileRows(railPayments: listed, nodePayments: { [] })

        XCTAssertEqual(reported?.map(\.status), [.succeeded])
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
            _ = try await Bitkit.LightningService.shared.send(bolt11: "lnbcrt1rail", sats: 100, params: limit)
            XCTFail("Expected the fee limit to stop the payment")
        } catch {
            let refused = error as? Bitkit.ChannelFreeRailSendRefused
            XCTAssertEqual(refused?.reason, t("wallet__max_possible_fee_rate"), "A refusal before sending must read as never left: \(error)")
            XCTAssertNil(rail.sentBolt11)
        }

        let roomy = RouteParametersConfig(
            maxTotalRoutingFeeMsat: 10000, maxTotalCltvExpiryDelta: 1008, maxPathCount: 10, maxChannelSaturationPowerOfHalf: 2
        )
        _ = try await Bitkit.LightningService.shared.send(bolt11: "lnbcrt1rail", sats: 100, params: roomy)
        XCTAssertEqual(rail.sentBolt11, "lnbcrt1rail")
        XCTAssertEqual(rail.sentFeeLimitSats, 10, "The rail checks its sent quote against the limit too")
    }
}

@MainActor
extension ChannelFreeRailTests {
    func testFailedQuoteIsARefusalBeforeSending() async {
        rail.quoteError = NSError(domain: "spark", code: 1)
        let limit = RouteParametersConfig(
            maxTotalRoutingFeeMsat: 1000, maxTotalCltvExpiryDelta: 1008, maxPathCount: 10, maxChannelSaturationPowerOfHalf: 2
        )

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: "lnbcrt1rail", sats: 100, params: limit)
            XCTFail("Expected the failed quote to stop the payment")
        } catch {
            XCTAssertEqual((error as? Bitkit.ChannelFreeRailSendRefused)?.reason, t("wallet__payment_failed_description"), "\(error)")
            XCTAssertNil(rail.sentBolt11)
        }
    }

    func testARailSendWithAFeeLimitAsksForOneQuote() async throws {
        let limit = RouteParametersConfig(
            maxTotalRoutingFeeMsat: 1000, maxTotalCltvExpiryDelta: 1008, maxPathCount: 10, maxChannelSaturationPowerOfHalf: 2
        )

        _ = try await Bitkit.LightningService.shared.send(bolt11: "lnbcrt1rail", sats: 100, params: limit)

        XCTAssertEqual(rail.sends, 1)
        XCTAssertEqual(rail.quotes, 1)
    }

    func testAQuoteOverTheFeeLimitIsToldAsThatWhenTheBalanceCannotCoverItEither() async {
        rail.refusal = Bitkit.ChannelFreeRailSendRefused(reason: t("other__pay_insufficient_spending_description"), quotedFeeSats: 5)

        for (limitMsat, reason) in [(1000, "wallet__max_possible_fee_rate"), (10000, "other__pay_insufficient_spending_description")] {
            let limit = RouteParametersConfig(
                maxTotalRoutingFeeMsat: UInt64(limitMsat), maxTotalCltvExpiryDelta: 1008, maxPathCount: 10,
                maxChannelSaturationPowerOfHalf: 2
            )
            do {
                _ = try await Bitkit.LightningService.shared.send(bolt11: "lnbcrt1rail", sats: 100, params: limit)
                XCTFail("Expected the refusal")
            } catch {
                XCTAssertEqual((error as? Bitkit.ChannelFreeRailSendRefused)?.reason, t(reason), "\(error)")
            }
        }
        XCTAssertNil(rail.sentBolt11)
    }

    func testAnInvoiceTheNodeIsStillPayingIsNotSentAgainThroughSpark() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let inFlight = LDKNode.PaymentDetails(
            id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: Self.invoice),
            amountMsat: 20_000_000, feePaidMsat: nil, direction: .outbound, status: .pending, latestUpdateTimestamp: 0
        )
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        service.nodePayments = { [inFlight] }
        defer { service.nodePayments = nodePayments }
        // The HTLC in flight leaves the channel too little outbound, so the retry falls to Spark.
        rail.balanceSats = 100_000

        for listError in [nil, NSError(domain: "spark", code: 3)] {
            rail.listError = listError
            do {
                _ = try await service.send(bolt11: Self.invoice)
                XCTFail("Expected the pending node payment to refuse the retry")
            } catch {
                XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)")
            }
        }
        XCTAssertNil(rail.sentBolt11)
    }

    func testAnInvoiceSentOverTheNodeIsNotSentThroughSparkWhileTheNodeCantListIt() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        service.nodePayments = { nil }
        defer { service.nodePayments = nodePayments }
        service.recordLdkAttempt(paymentHash: hash)
        rail.balanceSats = 100_000

        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Expected the node attempt it can't list to refuse the Spark send")
        } catch {
            XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)")
        }
        XCTAssertNil(rail.sentBolt11)
    }

    func testSparkStillPaysWhileTheNodeCantListWhenTheNodeNeverTriedTheInvoice() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        service.nodePayments = { nil }
        defer { service.nodePayments = nodePayments }
        rail.balanceSats = 100_000

        _ = try await service.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sentBolt11, Self.invoice)
    }

    func testSparkWaitsForTheNodesFirstListingWhenItsEarlierPaymentsWereNeverKept() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        // Node payments made before their hashes were kept: none is held until the node lists them.
        service.railAttemptsStore.removeObject(forKey: Bitkit.LightningService.ldkAttemptsSeededKey)
        rail.balanceSats = 100_000

        service.nodePayments = { nil }
        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Spark paid while the node's earlier payments were unknown")
        } catch {}
        XCTAssertNil(rail.sentBolt11)

        service.nodePayments = { [] }
        _ = try await service.send(bolt11: Self.invoice)
        rail.sentBolt11 = nil
        service.nodePayments = { nil }
        _ = try await service.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sentBolt11, Self.invoice, "Spark stayed held after the node listed its payments")
    }

    func testANodePaymentMadeBeforeHashesWereKeptHoldsSparkOnceTheNodeListedIt() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let pending = LDKNode.PaymentDetails(
            id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: Self.invoice),
            amountMsat: 20_000_000, feePaidMsat: nil, direction: .outbound, status: .pending, latestUpdateTimestamp: 0
        )
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        service.railAttemptsStore.removeObject(forKey: Bitkit.LightningService.ldkAttemptsSeededKey)
        rail.balanceSats = 100_000

        service.nodePayments = { [pending] }
        do {
            _ = try await service.send(bolt11: Self.invoice)
        } catch {}
        service.nodePayments = { nil }
        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Expected the node's pending payment to hold Spark while the node can't list it")
        } catch {
            XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)")
        }
        XCTAssertNil(rail.sentBolt11)
    }

    func testANodeAttemptTheNodeListsAsFailedNoLongerHoldsSpark() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let failed = LDKNode.PaymentDetails(
            id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: Self.invoice),
            amountMsat: 20_000_000, feePaidMsat: nil, direction: .outbound, status: .failed, latestUpdateTimestamp: 0
        )
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        service.recordLdkAttempt(paymentHash: hash)
        rail.balanceSats = 100_000

        service.nodePayments = { [failed] }
        _ = try await service.send(bolt11: Self.invoice)
        rail.sentBolt11 = nil
        service.nodePayments = { nil }
        _ = try await service.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sentBolt11, Self.invoice, "A failed node attempt kept holding the invoice")
    }

    func testAPendingNodePaymentAmongManySettledOnesStillHoldsSparkWhileTheNodeCantList() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let pending = LDKNode.PaymentDetails(
            id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: Self.invoice),
            amountMsat: 20_000_000, feePaidMsat: nil, direction: .outbound, status: .pending, latestUpdateTimestamp: 0
        )
        let settled = (1 ... 500).map { index in
            LDKNode.PaymentDetails(
                id: Self.otherHash(index), kind: .bolt11(hash: Self.otherHash(index), preimage: nil, secret: nil, description: nil, bolt11: ""),
                amountMsat: 1000, feePaidMsat: nil, direction: .outbound, status: .succeeded, latestUpdateTimestamp: UInt64(index)
            )
        }
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        service.railAttemptsStore.removeObject(forKey: Bitkit.LightningService.ldkAttemptsSeededKey)
        rail.balanceSats = 100_000

        service.nodePayments = { [pending] + settled }
        _ = try? await service.send(bolt11: Self.invoice)
        service.nodePayments = { nil }

        await assertRefusedAsDuplicate()
    }

    func testANodeSendStillPendingBeforeManyLaterSendsStillHoldsSparkWhileTheNodeCantList() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        service.nodePayments = { nil }
        defer { service.nodePayments = nodePayments }
        service.recordLdkAttempt(paymentHash: hash)
        for index in 1 ... 500 {
            service.recordLdkAttempt(paymentHash: Self.otherHash(index))
        }
        rail.balanceSats = 100_000

        await assertRefusedAsDuplicate()
    }

    func testASparkSendStillPendingBeforeManyLaterSendsStillHoldsTheNode() async throws {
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

    func testANodeHashListedOnlyAsFailedIsDropped() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        service.recordLdkAttempt(paymentHash: Self.otherHash(1))
        service.nodePayments = { [Self.nodePayment(Self.otherHash(1), status: .failed)] }
        rail.balanceSats = 100_000

        _ = try await service.send(bolt11: Self.invoice)

        let kept = service.railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey) ?? []
        XCTAssertFalse(kept.contains(Self.otherHash(1)), "A node hash listed only as failed was kept")
    }

    func testNodeHashesListedOnlyAsFailedAreDroppedHoweverMany() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        let pending = Self.nodePayment(Self.otherHash(0), status: .pending)
        let failed = (1 ... 501).map { Self.nodePayment(Self.otherHash($0), status: .failed) }
        ([pending] + failed).forEach { service.recordLdkAttempt(paymentHash: $0.id) }
        service.nodePayments = { [pending] + failed }
        rail.balanceSats = 100_000

        _ = try await service.send(bolt11: Self.invoice)

        let kept = service.railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey) ?? []
        XCTAssertEqual(kept, [Self.otherHash(0)], "Failed node hashes stayed, or the pending one was dropped")
    }

    func testANodeRetryRecordedDuringAnOlderListingSurvivesItsTrim() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        let retried = Self.otherHash(0)
        let failed = (0 ... 500).map { Self.nodePayment(Self.otherHash($0), status: .failed) }
        failed.forEach { service.recordLdkAttempt(paymentHash: $0.id) }
        // The node retries the oldest failed invoice while this listing, which still shows it failed, is read.
        service.nodePayments = {
            service.recordLdkAttempt(paymentHash: retried)
            return failed
        }
        rail.balanceSats = 100_000

        _ = try await service.send(bolt11: Self.invoice)

        let kept = service.railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey) ?? []
        XCTAssertEqual(kept, [retried], "Failed node hashes stayed, or an older listing dropped the retry in flight")
    }

    func testANodeRetryOfTheSameInvoiceRecordedDuringAnOlderListingKeepsItsHold() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        service.recordLdkAttempt(paymentHash: hash)
        // The node retries the invoice Spark is about to pay, and the retry returns, while this listing is read.
        service.nodePayments = {
            service.recordLdkAttempt(paymentHash: hash)
            return [Self.nodePayment(hash, status: .failed)]
        }
        rail.balanceSats = 100_000

        await assertRefusedAsDuplicate()

        let kept = service.railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey) ?? []
        XCTAssertEqual(kept, [hash], "An older listing released the node retry's hold")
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

        await assertReachesTheNode()

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept, [retried], "An older listing dropped the hold of a Spark retry that ended while it was read")
    }

    func testANodeRetryInFlightWhenAnOlderListingIsReadKeepsItsHoldAfterItEnds() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        let retried = Self.otherHash(0)
        service.recordLdkAttempt(paymentHash: retried)
        service.beginLdkSend(paymentHash: retried)
        // A node retry recorded before this listing ends while the listing, which still shows it failed, is read.
        service.nodePayments = {
            service.endLdkSend(paymentHash: retried)
            return [Self.nodePayment(retried, status: .failed)]
        }
        rail.balanceSats = 100_000

        _ = try await service.send(bolt11: Self.invoice)

        let kept = service.railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey) ?? []
        XCTAssertEqual(kept, [retried], "An older listing dropped the hold of a node retry that ended while it was read")
    }

    func testANodeSendAdmittedWhileSparkPreparesRefusesSparksSubmission() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        defer { service.endLdkSend(paymentHash: hash) }
        // The node starts sending the invoice after Spark's checks passed and before Spark submits it.
        rail.beforeSubmit = { service.beginLdkSend(paymentHash: hash) }
        rail.balanceSats = 100_000

        await assertRefusedAsDuplicate()
    }

    func testANodeSendEndingLeavesARepeatNodeSendOfTheInvoiceInFlight() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        // Two node sends of the invoice are under way; one returns while the other is still queued.
        service.beginLdkSend(paymentHash: hash)
        service.beginLdkSend(paymentHash: hash)
        service.endLdkSend(paymentHash: hash)
        defer { service.endLdkSend(paymentHash: hash) }
        rail.balanceSats = 100_000

        await assertRefusedAsDuplicate()
    }

    func testASparkAttemptRefusedAtAdmissionKeepsTheNodeAttemptAsTheLatest() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        // The node's send of the invoice went out, and Spark's checks don't see it before Spark's submission.
        service.noteAttempt(on: .ldk, paymentHash: hash)
        service.beginLdkSend(paymentHash: hash)
        defer { service.endLdkSend(paymentHash: hash) }
        rail.balanceSats = 100_000

        await assertRefusedAsDuplicate()

        XCTAssertEqual(service.attemptRail(paymentHash: hash), .ldk, "a refused Spark attempt took the node's place")
    }

    func testSendsNoListingShowsAreDroppedOnceTheirInvoiceExpiredPastTheSettleWindow() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        let window = 14 * 24 * 60 * 60
        let now = 10 * window
        service.now = { Date(timeIntervalSince1970: TimeInterval(now)) }
        for key in [Self.railAttemptsKey, Self.ldkAttemptsKey] {
            let record = key == Self.railAttemptsKey ? service.recordRailAttempt : service.recordLdkAttempt
            record(Self.otherHash(1), now - window)
            record(Self.otherHash(2), now - window + 1)
            record(Self.otherHash(3), nil)
        }
        // A send recorded while the listings are read is not in them yet.
        rail.onList = { service.recordRailAttempt(paymentHash: Self.otherHash(4), expiresAt: now - window) }
        service.nodePayments = {
            service.recordLdkAttempt(paymentHash: Self.otherHash(4), expiresAt: now - window)
            return []
        }
        rail.balanceSats = 100_000

        _ = try await service.send(bolt11: Self.invoice)

        for key in [Self.railAttemptsKey, Self.ldkAttemptsKey] {
            let kept = service.railAttemptsStore.stringArray(forKey: key) ?? []
            XCTAssertFalse(kept.contains(Self.otherHash(1)), "\(key) kept a send no listing shows past the settle window")
            XCTAssertTrue(
                Set([2, 3, 4].map(Self.otherHash)).isSubset(of: kept),
                "\(key) dropped a send that may be pending or has no known expiry"
            )
        }
    }

    func testASendWhoseInvoiceNeverExpiresKeepsItsHold() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        // An invoice whose expiry is past what an Int holds is kept at Int.max.
        service.recordRailAttempt(paymentHash: Self.otherHash(1), expiresAt: .max)
        service.recordLdkAttempt(paymentHash: Self.otherHash(1), expiresAt: .max)
        service.nodePayments = { [] }
        rail.balanceSats = 100_000

        _ = try await service.send(bolt11: Self.invoice)

        for key in [Self.railAttemptsKey, Self.ldkAttemptsKey] {
            let kept = service.railAttemptsStore.stringArray(forKey: key) ?? []
            XCTAssertTrue(kept.contains(Self.otherHash(1)), "\(key) dropped a send whose invoice never expires")
        }
    }

    func testSendsNoListingShowsWithNoKnownExpiryStayHoweverMany() async {
        let service = Bitkit.LightningService.shared
        (1 ... 501).forEach { service.recordRailAttempt(paymentHash: Self.otherHash($0)) }
        rail.balanceSats = 0

        await assertReachesTheNode()

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept, (1 ... 501).map(Self.otherHash))
    }

    func testALaterKnownExpiryStays() async throws {
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let expiresAt = Int(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds())
        service.now = { Date(timeIntervalSince1970: TimeInterval(expiresAt - 1)) }
        for recorded in [expiresAt - 2, expiresAt, expiresAt - 2] {
            service.recordLdkAttempt(paymentHash: Self.otherHash(1), expiresAt: recorded)
            service.recordRailAttempt(paymentHash: Self.otherHash(2), expiresAt: recorded)
        }
        // One without an expiry leaves the one known.
        service.recordRailAttempt(paymentHash: Self.otherHash(2))
        let kept = service.railAttemptsStore.dictionary(forKey: Self.railAttemptsKey + "Expiries") as? [String: Int]
        XCTAssertEqual(kept?[Self.otherHash(2)], expiresAt)
        service.recordLdkAttempt(paymentHash: hash, expiresAt: expiresAt - 2)
        // The node shows both as paid, one with an invoice that expires later than the one recorded.
        let paid = [
            LDKNode.PaymentDetails(
                id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: Self.invoice),
                amountMsat: 1000, feePaidMsat: nil, direction: .outbound, status: .succeeded,
                latestUpdateTimestamp: UInt64(expiresAt)
            ),
            Self.nodePayment(Self.otherHash(1), status: .succeeded),
        ]
        service.nodePayments = { paid }
        rail.payments = [
            Bitkit.ChannelFreeRailPayment(paymentHash: Self.otherHash(2), direction: .outbound, status: .succeeded, preimage: nil),
        ]
        rail.balanceSats = 100_000

        _ = try? await service.send(bolt11: Self.invoice)

        let node = service.railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey) ?? []
        XCTAssertEqual(Set(node), [hash, Self.otherHash(1)])
        XCTAssertEqual(service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey), [Self.otherHash(2)])
    }

    func testAPendingNodePaymentAmongManyFailedOnesStillHoldsSparkWhileTheNodeCantList() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        let failed = (1 ... 501).map { Self.nodePayment(Self.otherHash($0), status: .failed) }
        service.recordLdkAttempt(paymentHash: hash)
        failed.forEach { service.recordLdkAttempt(paymentHash: $0.id) }
        rail.balanceSats = 100_000

        service.nodePayments = { [Self.nodePayment(hash, status: .pending)] + failed }
        await assertRefusedAsDuplicate()
        service.nodePayments = { nil }

        await assertRefusedAsDuplicate()
    }

    func testAPaidSparkSendWhoseInvoiceIsUnexpiredStillHoldsTheNodeWhileSparkCantList() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch())) }
        try await sendOverSpark()
        try await listPaidSparkSendAmongMany(String(invoice.paymentHash()))

        rail.listError = NSError(domain: "spark", code: 1)

        await assertRefusedAsDuplicate()
    }

    func testAPaidSparkSendWhoseInvoiceExpiredIsDroppedAmongManyThatStay() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds())) }
        try await sendOverSpark()

        try await listPaidSparkSendAmongMany(hash)

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept, (1 ... 500).map(Self.otherHash), "Paid Spark hashes with no known expiry were dropped")
        XCTAssertFalse(kept.contains(hash), "The paid Spark hash whose invoice expired was kept")
    }

    func testSparkHashesListedFailedOnlyOrPaidWithAnExpiredInvoiceAreDropped() async {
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

        await assertReachesTheNode()

        let kept = service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
        XCTAssertEqual(kept, [Self.otherHash(2), Self.otherHash(3)], "Expired or failed Spark hashes stayed, or live ones went")
    }

    /// Records 500 newer Spark sends after `hash` and lists them all as paid, as a node send looks at them.
    private func listPaidSparkSendAmongMany(_ hash: String) async throws {
        let service = Bitkit.LightningService.shared
        (1 ... 500).forEach { service.recordRailAttempt(paymentHash: Self.otherHash($0)) }
        rail.payments = ([hash] + (1 ... 500).map(Self.otherHash)).map {
            Bitkit.ChannelFreeRailPayment(paymentHash: $0, direction: .outbound, status: .succeeded, preimage: nil)
        }
        rail.balanceSats = 0
        _ = try? await service.send(bolt11: Self.invoice)
        rail.sentBolt11 = nil
    }

    func testSparkHashesListedAsFailedAreDroppedHoweverMany() async {
        let service = Bitkit.LightningService.shared
        (1 ... 501).forEach { service.recordRailAttempt(paymentHash: Self.otherHash($0)) }
        rail.payments = (1 ... 501).map {
            Bitkit.ChannelFreeRailPayment(paymentHash: Self.otherHash($0), direction: .outbound, status: .failed, preimage: nil)
        }
        rail.balanceSats = 0

        await assertReachesTheNode()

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

        await assertReachesTheNode()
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
        await assertReachesTheNode()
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

    func testAShortBalanceOnceTheSendBeganHoldsTheInvoice() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let expiresAt = try Self.invoiceExpiresAt()
        service.now = { Date(timeIntervalSince1970: expiresAt - 600) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = Bitkit.SparkManager.bolt11SendFailure(
            SdkError.InsufficientFunds(tokenIdentifier: nil), isReusedKey: false
        )
        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Expected the send to stay in doubt")
        } catch {
            XCTAssertFalse(error is Bitkit.ChannelFreeRailSendRefused, "\(error)")
        }
        XCTAssertNotNil(service.railSendHolds[hash])
        rail.errorAfterSubmission = nil

        await assertRefusedAsDuplicate()
    }

    /// What the send screens do with a payment of the invoice: `pending` holds the hashes they show as pending.
    private func payFromASendScreen(
        _ wallet: WalletViewModel? = nil, sats: UInt64? = nil, timeoutSeconds: TimeInterval = 0.2
    ) async -> (pending: [String], result: Result<WalletViewModel.SettledLightningPayment, Error>) {
        var pending: [String] = []
        do {
            let settled = try await (wallet ?? WalletViewModel()).sendWithTimeout(
                bolt11: Self.invoice, sats: sats, timeoutSeconds: timeoutSeconds, onTimeout: { pending.append($0) }
            )
            return (pending, .success(settled))
        } catch {
            return (pending, .failure(error))
        }
    }

    /// Spark's error after a send was submitted, which leaves open whether it pays.
    private func failAfterSubmission() throws {
        let expiresAt = try Self.invoiceExpiresAt()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt - 600) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = SdkError.NetworkError("connection reset")
    }

    /// The success ends the hold the thrown send left, and Spark's list can still show only an earlier attempt.
    func testAThrownSendReportedPaidSinceIsStillUnsettled() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        try failAfterSubmission()
        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Expected the send to throw")
        } catch {}
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        service.emitChannelFreeRailEvent(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 2000))
        XCTAssertNil(service.railSendHolds[hash])

        let unsettled = await service.unsettledRailSend(bolt11: Self.invoice)

        XCTAssertEqual(unsettled.map { String($0) }, hash)
    }

    func testAPaymentSparkMayStillMakeShowsAsPending() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try failAfterSubmission()
        // The connection that dropped inside the send can't list the payments either.
        for listError in [nil, NSError(domain: "spark", code: 1)] {
            Bitkit.LightningService.shared.forgetRailAttempts()
            rail.listError = nil
            rail.beforeSubmit = { [rail] in rail?.listError = listError }

            let (pending, result) = await payFromASendScreen()

            XCTAssertEqual(pending, [hash])
            XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is Bitkit.PaymentTimeoutError, "\($0)") }
        }
    }

    func testPayingAgainWhatSparkMayStillPayShowsAsPending() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try await sendInDoubtAfterALeafFailure()
        await assertRefusedAsDuplicate()

        let held = await payFromASendScreen()
        XCTAssertEqual(held.pending, [hash])

        // One Spark only lists, as a send of another device.
        Bitkit.LightningService.shared.forgetRailAttempts()
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .pending, preimage: nil)]
        await assertRefusedAsDuplicate()

        let listed = await payFromASendScreen()
        XCTAssertEqual(listed.pending, [hash])
    }

    func testPayingAgainWhatTheNodeMayStillPayShowsAsPending() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        service.nodePayments = { [Self.nodePayment(hash, status: .pending)] }
        rail.balanceSats = 100_000

        for listError in [nil, NSError(domain: "spark", code: 1)] {
            rail.listError = listError

            let again = await payFromASendScreen()

            XCTAssertEqual(again.pending, [hash])
            XCTAssertThrowsError(try again.result.get()) { XCTAssertTrue($0 is Bitkit.PaymentTimeoutError, "\($0)") }
        }
        XCTAssertNil(rail.sentBolt11)
    }

    /// An attempt Spark failed before, and its amount, tell nothing of the send the node may have out.
    func testWhatTheNodeMayHaveSentShowsAsPendingUntilItIsClear() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        try failAnAttempt(of: hash, over: .channelFree)
        SparkSendAttempts.set(paymentHash: hash, attempt: 0, amountSats: 1000, expiresAt: 2, now: 1)

        // The send that leaves it unclear, then others over Spark and over the node.
        leaveToTheNode(throwing: .PersistenceFailed(message: "io"))
        for balanceSats: UInt64 in [0, 100_000, 0] {
            rail.balanceSats = balanceSats
            let unclear = await payFromASendScreen()
            XCTAssertEqual(unclear.pending, [hash])
            XCTAssertThrowsError(try unclear.result.get()) { XCTAssertTrue($0 is Bitkit.PaymentTimeoutError, "\($0)") }
        }
        XCTAssertNil(rail.sentBolt11)
        XCTAssertEqual(nodeSends, 1)

        service.nodePayments = { [Self.nodePayment(hash, status: .pending)] }
        await service.listNodePaymentsKeepingAttempts()
        service.nodePayments = { [Self.nodePayment(hash, status: .failed)] }
        leaveToTheNode(throwing: .PaymentSendingFailed(message: "route"))
        let failed = await payFromASendScreen()
        XCTAssertEqual(failed.pending, [])
        XCTAssertThrowsError(try failed.result.get()) { XCTAssertFalse($0 is Bitkit.PaymentTimeoutError, "\($0)") }
        XCTAssertEqual(nodeSends, 2)
    }

    /// The node's earlier payment can be of any amount, also where Spark failed one of this amount before.
    func testPayingAgainWithAnAmountDoesNotShowWhatTheNodeMayStillPay() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        for isListed in [true, false] {
            try failAnAttempt(of: hash, over: .channelFree)
            SparkSendAttempts.set(paymentHash: hash, attempt: 0, amountSats: 2000, expiresAt: 2, now: 1)
            if isListed {
                service.nodePayments = { [Self.nodePayment(hash, status: .pending)] }
            } else {
                try keepAnUnclearNodeSend(of: hash)
            }

            let again = await payFromASendScreen(sats: 2000)

            XCTAssertEqual(again.pending, [], "listed: \(isListed)")
            XCTAssertThrowsError(try again.result.get(), "listed: \(isListed)") {
                XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment($0), "\($0)")
            }
            XCTAssertNil(rail.sentBolt11, "listed: \(isListed)")
            // The send that left it unclear is of the amount asked for.
            let own = LDKNode.NodeError.PersistenceFailed(message: "io")
            for error in [own, Bitkit.AppError(error: own)] as [Error] {
                XCTAssertFalse(WalletViewModel().mayHaveAnotherAmount(than: 1000, paymentHash: hash, leftBy: error, isAdmitted: true), "\(error)")
            }
        }
    }

    /// As after a restore, when Spark still has a payment whose amount isn't kept here.
    func testAPaymentOfAnUnknownAmountIsThisSendsOwnOnlyIfItWentOut() {
        let hash = Self.otherHash(7003)
        let error = LDKNode.NodeError.DuplicatePayment(message: "duplicate")
        for isAdmitted in [false, true] {
            XCTAssertEqual(
                WalletViewModel().mayHaveAnotherAmount(than: 1000, paymentHash: hash, leftBy: error, isAdmitted: isAdmitted), !isAdmitted
            )
        }
    }

    /// As after a relaunch, when which of the two sent it last isn't known.
    func testAnEarlierSparkFailureDoesNotEndTheWaitForTheNodesPayment() async throws {
        // Of its own, as no other test may have sent it in this run.
        let hash = Self.otherHash(7001)
        let service = Bitkit.LightningService.shared
        try failAnAttempt(of: hash, over: .channelFree)
        XCTAssertNil(service.attemptRail(paymentHash: hash))

        for status in [LDKNode.PaymentStatus.pending, .succeeded, .failed] {
            service.nodePayments = { [Self.nodePayment(hash, status: status)] }
            if status == .pending {
                await service.listNodePaymentsKeepingAttempts()
                service.nodePayments = { nil }
                let unlisted = await waitOnce(for: hash)
                XCTAssertEqual(unlisted, [hash], "The node can't list it")
                service.nodePayments = { [Self.nodePayment(hash, status: status)] }
            }
            var pending: [String] = []
            do {
                let settled = try await WalletViewModel().waitForLightningPayment(hash: hash, timeoutSeconds: 0.5) { pending.append($0) }
                XCTAssertEqual(status, .succeeded, "\(settled)")
            } catch {
                XCTAssertEqual(error is Bitkit.PaymentTimeoutError, status == .pending, "\(status): \(error)")
                XCTAssertNotEqual(status, .succeeded, "\(error)")
            }
            XCTAssertEqual(pending, status == .pending ? [hash] : [], "\(status)")
        }

        // It lists no end of the one kept for it.
        service.nodePayments = { [] }
        let unknown = await waitOnce(for: hash)
        XCTAssertEqual(unknown, [hash])
    }

    /// Without a running node its list isn't asked once Spark sent the invoice.
    func testASparkFailureDoesNotEndTheWaitForWhatIsKeptForTheNode() async throws {
        let hash = Self.otherHash(7002)
        let service = Bitkit.LightningService.shared
        try failAnAttempt(of: hash, over: .channelFree)
        service.noteAttempt(on: .channelFree, paymentHash: hash)
        let failed = await waitOnce(for: hash)
        XCTAssertEqual(failed, [])

        try service.recordLdkAttempt(paymentHash: hash, expiresAt: Int(Self.invoiceExpiresAt()))
        let kept = await waitOnce(for: hash)
        XCTAssertEqual(kept, [hash])
    }

    func testAFailureTheNodeReportedBeforeTheWaitBeganEndsIt() async {
        let hash = Self.otherHash(7004)
        let service = Bitkit.LightningService.shared
        service.noteAttempt(on: .ldk, paymentHash: hash)
        defer { service.noteAttempt(on: .ldk, paymentHash: hash) }
        service.noteNodeFailure(.paymentFailed(paymentId: hash, paymentHash: hash, reason: .routeNotFound))
        let rows: [LDKNode.PaymentStatus: [String]] = [.pending: [hash], .failed: []]
        let reported = Bitkit.AppError(paymentFailureReason: .routeNotFound).message
        for (status, shown) in rows {
            service.nodePayments = { [Self.nodePayment(hash, status: status)] }
            var pending: [String] = []
            do {
                let settled = try await WalletViewModel().waitForLightningPayment(hash: hash, timeoutSeconds: 0.5) { pending.append($0) }
                XCTFail("\(status): \(settled)")
            } catch {
                XCTAssertEqual((error as? Bitkit.AppError)?.message, status == .failed ? reported : nil, "\(status): \(error)")
            }
            XCTAssertEqual(pending, shown, "\(status)")
        }
        service.nodePayments = { nil }
        let unlisted = await waitOnce(for: hash)
        XCTAssertEqual(unlisted, [hash], "The node can't list it")
    }

    func testAFailureTheNodeListsEndsTheWaitWithoutAReasonAndAfterARestart() async {
        let service = Bitkit.LightningService.shared
        // The node gives no reason, and a restart forgets which rail the send went out on.
        let (sent, restarted) = (Self.otherHash(7007), Self.otherHash(7008))
        service.noteAttempt(on: .ldk, paymentHash: sent)
        for hash in [sent, restarted] {
            service.nodePayments = { [Self.nodePayment(hash, status: .failed)] }
            let pending = await waitOnce(for: hash)
            XCTAssertEqual(pending, [], "restarted: \(hash == restarted)")
        }

        // Spark can have sent the invoice since, also from another phone.
        for hash in [sent, restarted] {
            service.nodePayments = { [Self.nodePayment(hash, status: .failed)] }
            let outcomes: [(status: LDKNode.PaymentStatus, shown: [String])] = [(.pending, [hash]), (.succeeded, ["paid"]), (.failed, [])]
            for (status, shown) in outcomes {
                rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: status, preimage: nil)]
                let outcome = await waitOnce(for: hash)
                XCTAssertEqual(outcome, shown, "restarted: \(hash == restarted), \(status)")
            }
            rail.payments = []
            rail.listError = NSError(domain: "spark", code: 1)
            let unlisted = await waitOnce(for: hash)
            XCTAssertEqual(unlisted, [hash], "restarted: \(hash == restarted)")
            rail.listError = nil
        }

        // One kept for Spark that it doesn't list may still go through.
        service.recordRailAttempt(paymentHash: restarted, expiresAt: .max)
        let kept = await waitOnce(for: restarted)
        XCTAssertEqual(kept, [restarted])
    }

    /// What the wait for a payment shows: the payment as pending, "paid", or nothing where it failed.
    private func waitOnce(for hash: String) async -> [String] {
        var shown: [String] = []
        let settled = try? await WalletViewModel().waitForLightningPayment(hash: hash, timeoutSeconds: 0.5) { shown.append($0) }
        return settled == nil ? shown : shown + ["paid"]
    }

    /// The node may have paid another amount than the one Spark failed.
    func testPayingAgainWithAnAmountTellsThatTheNodePaidIt() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let expiresAt = try Self.invoiceExpiresAt()
        // Once it listed its payments, the node can stop.
        let cases: [(isExpired: Bool, listings: Int)] = [(false, .max), (true, .max), (false, 1)]
        for (isExpired, listings) in cases {
            let label = "expired: \(isExpired), listings: \(listings)"
            try failAnAttempt(of: hash, over: .channelFree)
            SparkSendAttempts.set(paymentHash: hash, attempt: 0, amountSats: 2000, expiresAt: 2, now: 1)
            var listingsLeft = listings
            service.nodePayments = {
                listingsLeft -= 1
                return listingsLeft < 0 ? nil : [Self.nodePayment(hash, status: .succeeded)]
            }
            if isExpired {
                // The look for it then ends what is kept of the node's payment.
                service.recordLdkAttempt(paymentHash: hash, expiresAt: Int(expiresAt))
                service.now = { Date(timeIntervalSince1970: expiresAt + 600) }
            }

            let again = await payFromASendScreen(sats: 2000)

            XCTAssertEqual(again.pending, [], label)
            XCTAssertThrowsError(try again.result.get(), label) {
                XCTAssertTrue($0 is Bitkit.InvoiceAlreadyPaidError, "\($0)")
            }
            XCTAssertNil(rail.sentBolt11, label)
            XCTAssertEqual(service.hasLdkAttempt(paymentHash: hash), !isExpired, label)
        }
    }

    func testPayingAgainWithAnotherAmountDoesNotShowTheEarlierPayment() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try await sendInDoubtAfterALeafFailure()
        SparkSendAttempts.set(paymentHash: hash, attempt: 0, amountSats: 1000, expiresAt: 2, now: 1)
        // Spark would return the earlier payment under the same key, so another amount is refused.
        rail.keyedSends = [hash]
        rail.refusal = Bitkit.ChannelFreeRailSendRefused(reason: "another amount")

        // The earlier one is still open, or Spark makes it right then.
        for isMade in [false, true] {
            rail.onSend = { [rail] in
                rail?.payments = isMade
                    ? [Self.paid(hash, sats: 1000)] : []
            }
            rail.payments = []
            let other = await payFromASendScreen(sats: 2000)
            rail.payments = []
            let same = await payFromASendScreen(sats: 1000, timeoutSeconds: isMade ? 5 : 0.2)

            XCTAssertEqual(other.pending, [], "made: \(isMade)")
            XCTAssertThrowsError(try other.result.get(), "made: \(isMade)") { XCTAssertFalse($0 is Bitkit.PaymentTimeoutError, "\($0)") }
            XCTAssertEqual(same.pending, isMade ? [] : [hash], "made: \(isMade)")
            XCTAssertEqual(try? same.result.get().paymentHash, isMade ? hash : nil, "made: \(isMade)")
        }
    }

    /// Spark lists it as paid already, which Activity can show later.
    func testPayingAPaidInvoiceAgainShowsAsSentOnlyWithTheAmountThatWasPaid() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        rail.balanceSats = 100_000
        rail.payments = [Self.paid(hash, sats: 1000)]

        // Also where this phone last tried another amount, or none, as when another phone paid the invoice.
        for lastTried: UInt64? in [1000, 2000, nil] {
            SparkSendAttempts.clear()
            if let lastTried {
                SparkSendAttempts.set(paymentHash: hash, attempt: 0, amountSats: lastTried, expiresAt: 2, now: 1)
            }
            let label = "last tried: \(String(describing: lastTried))"
            let same = await payFromASendScreen(sats: 1000, timeoutSeconds: 5)
            XCTAssertEqual(try same.result.get().paymentHash, hash, label)

            let other = await payFromASendScreen(sats: 2000, timeoutSeconds: 5)
            XCTAssertThrowsError(try other.result.get(), label) { XCTAssertTrue($0 is Bitkit.InvoiceAlreadyPaidError, "\($0)") }
            XCTAssertEqual(other.pending, [], label)
        }
        XCTAssertEqual(rail.sends, 0)
    }

    private static func paid(_ hash: String, sats: UInt64) -> Bitkit.ChannelFreeRailPayment {
        .init(paymentHash: hash, direction: .outbound, status: .succeeded, preimage: nil, amountSats: sats)
    }

    func testAPaymentSparkMadeDespiteItsErrorShowsAsSent() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try failAfterSubmission()
        rail.beforeSubmit = { [rail] in
            rail?.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .succeeded, preimage: nil)]
        }

        let (pending, result) = await payFromASendScreen(timeoutSeconds: 5)

        XCTAssertEqual(pending, [])
        XCTAssertEqual(try result.get().paymentHash, hash)
    }

    func testAPaymentSparkEndsAsFailedAfterItsErrorShowsAsFailed() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try failAfterSubmission()
        let service = Bitkit.LightningService.shared
        let wallet = WalletViewModel()
        service.setEventCallback { wallet.notifyEventHandlers($0) }

        async let payment = payFromASendScreen(wallet, timeoutSeconds: 5)
        for _ in 0 ..< 100 where wallet.watchSendContinuations.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        service.emitChannelFreeRailEvent(.paymentFailed(paymentId: hash, paymentHash: hash, reason: nil))
        let (pending, result) = await payment

        XCTAssertEqual(pending, [])
        XCTAssertThrowsError(try result.get()) {
            XCTAssertEqual(($0 as? Bitkit.AppError)?.message, Bitkit.AppError(paymentFailureReason: nil).message, "\($0)")
        }
    }

    func testAPendingPaymentEndsAsSparkAnswers() async throws {
        addTeardownBlock { await self.hideToasts() }
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        for isPaid in [true, false] {
            service.forgetRailAttempts()
            try failAfterSubmission()
            let app = AppViewModel()
            service.setEventCallback { app.handleLdkNodeEvent($0) }

            let (pending, _) = await payFromASendScreen()
            pending.forEach { app.addPendingPaymentHash($0) }
            XCTAssertNil(app.sendSheetPendingResolutions[hash])
            service.emitChannelFreeRailEvent(isPaid
                ? .paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: nil)
                : .paymentFailed(paymentId: hash, paymentHash: hash, reason: nil))

            XCTAssertEqual(app.sendSheetPendingResolutions[hash]?.success, isPaid)
            XCTAssertNil(service.railSendHolds[hash])
        }
    }

    func testAPaymentThatSentNothingStillShowsAsFailed() async throws {
        try failAfterSubmission()
        rail.refusalAfterSubmission = Bitkit.ChannelFreeRailSendRefused(reason: "short")
        let refused = await payFromASendScreen()
        XCTAssertEqual(refused.pending, [])
        XCTAssertThrowsError(try refused.result.get()) { XCTAssertTrue($0 is Bitkit.ChannelFreeRailSendRefused, "\($0)") }

        // Spark can't cover it, so it goes to the node, which tests run without.
        rail.balanceSats = 0
        let failed = await payFromASendScreen()
        XCTAssertEqual(failed.pending, [])
        XCTAssertThrowsError(try failed.result.get()) { XCTAssertTrue("\($0)".contains("nodeNotSetup"), "\($0)") }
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
            if case let .paymentFailed(_, paymentHash?, _) = event {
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
            if case let .paymentFailed(_, paymentHash?, _) = event {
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
            XCTAssertTrue(Bitkit.LightningService.shared.beginRailSend(paymentHash: hash))
            Bitkit.LightningService.shared.endRailSend(paymentHash: hash)
            return .failed
        }
        final class Failures: @unchecked Sendable { var hashes: [String] = [] }
        let failures = Failures()
        service.setEventCallback { event in
            if case let .paymentFailed(_, paymentHash?, _) = event {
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

    func testASendSparkReturnedEndsAfterARelaunchWhileItsInvoiceIsValid() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let ends = recordEnds(.failed)
        try await sendInDoubtAfterALeafFailure()
        try simulateRelaunch()

        await service.endExpiredRailSendUncertainties()
        XCTAssertNotNil(service.railSendHolds[hash], "a send Spark doesn't list as returned can still go out")
        XCTAssertEqual(ends.rows, 0)
        let open = try await service.channelFreeRailPayments().filter { $0.paymentHash == hash }
        XCTAssertEqual(open.map(\.status), [.pending])

        rail.returnedSends = [hash]
        await service.endExpiredRailSendUncertainties()
        await service.endExpiredRailSendUncertainties()

        XCTAssertNil(service.railSendHolds[hash])
        XCTAssertEqual(ends.rows, 1)
        XCTAssertEqual(ends.failures, [hash], "a send screen left on Pending never resolves")
        let ended = try await service.channelFreeRailPayments().filter { $0.paymentHash == hash }
        XCTAssertEqual(ended, [], "its kept hash still reads as pending")
        XCTAssertEqual(rail.sends, 0, "ending a send never sends it again")
        rail.balanceSats = 0
        await assertReachesTheNode()
    }

    func testARetryDropsTheFailureThatStillWaitsForTheAppToHandleIt() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.returnedSends = [hash]
        let ends = recordEnds(.failed)
        try await sendInDoubtAfterALeafFailure()
        service.clearEventCallback()
        await service.endExpiredRailSendUncertainties()
        XCTAssertNil(service.railSendHolds[hash])

        await MainActor.run {
            // Set off the main actor, which is busy until the retry started.
            let isSet = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                Bitkit.LightningService.shared.setEventCallback { event in
                    if case let .paymentFailed(_, paymentHash?, _) = event {
                        ends.failures.append(paymentHash)
                    }
                }
                isSet.signal()
            }
            isSet.wait()
            service.noteAttempt(on: .channelFree, paymentHash: hash)
        }
        // Runs after the delivery that setting the callback queued.
        await Task.detached { await MainActor.run {} }.value

        XCTAssertEqual(ends.failures, [], "the earlier send's failure would end the retry")
    }

    func testASendSparkReturnedEndsAfterARelaunchThatFindsOnlyItsHold() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.returnedSends = [hash]
        let ends = recordEnds(.failed)
        try await sendInDoubtAfterALeafFailure()
        try simulateRelaunch()
        // The app stopped after the kept hash went and before the hold did.
        service.railAttemptsStore.removeObject(forKey: Self.railAttemptsKey)
        XCTAssertNotNil(service.railSendHolds[hash])

        await service.endExpiredRailSendUncertainties()

        XCTAssertNil(service.railSendHolds[hash], "the invoice stays refused until it expires")
        XCTAssertEqual(ends.failures, [hash])
        let ended = try await service.channelFreeRailPayments().filter { $0.paymentHash == hash }
        XCTAssertEqual(ended, [])
    }

    func testASendSparkReturnedEndsWhereverTheAppStopsWhileItsHoldEnds() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let store = service.railAttemptsStore
        for writes in 0 ... 4 {
            service.forgetRailAttempts()
            service.forgetLdkAttempts()
            _ = recordEnds(.failed)
            rail.returnedSends = [hash]
            try await sendInDoubtAfterALeafFailure()
            let stopping = try XCTUnwrap(StoppingDefaults(suiteName: "ChannelFreeRailTests"))
            stopping.writesLeft = writes
            service.railAttemptsStore = stopping
            await service.endExpiredRailSendUncertainties()
            service.railAttemptsStore = store
            try simulateRelaunch()
            // Spark's list no longer tells how the send ended.
            rail.returnedSends = []
            // The look before a send drops what it finds failed, and what is kept of the held one stays.
            let other = Self.otherHash(1)
            service.recordRailAttempt(paymentHash: other)
            rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: other, direction: .outbound, status: .failed, preimage: nil)]
            _ = try? await service.earlierSend(bolt11: Self.invoice, over: .channelFree, asksNode: false)
            XCTAssertFalse(service.hasRailAttempt(paymentHash: other))
            service.now = { try! Date(timeIntervalSince1970: Self.invoiceExpiresAt()) }
            // The node pays the invoice again once its kept hash is gone.
            let isRetried = !service.hasRailAttempt(paymentHash: hash)
            if isRetried {
                service.recordLdkAttempt(paymentHash: hash)
            }
            let ends = recordEnds(.failed)

            await service.endExpiredRailSendUncertainties()

            XCTAssertEqual(ends.rows, isRetried ? 0 : 1, "stopped after \(writes) writes, the retry's row was failed")
            XCTAssertEqual(ends.failures, isRetried ? [] : [hash], "stopped after \(writes) writes, the retry was reported failed")
            XCTAssertNil(service.railSendHolds[hash], "stopped after \(writes) writes, the invoice stays held for good")
            let payments = try await service.channelFreeRailPayments().filter { $0.paymentHash == hash }
            XCTAssertEqual(payments, [], "stopped after \(writes) writes")
        }
    }

    func testASendSparkReturnedLeavesARetryOverTheNodeAlone() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.returnedSends = [hash]
        let ends = recordEnds(.failed)
        try await sendInDoubtAfterALeafFailure()

        service.beginLdkSend(paymentHash: hash)
        await service.endExpiredRailSendUncertainties()
        XCTAssertEqual(ends.rows, 0, "the retry's row was failed in its send call")
        XCTAssertEqual(ends.failures, [])

        service.noteAttempt(on: .ldk, paymentHash: hash)
        service.endLdkSend(paymentHash: hash)
        await service.endExpiredRailSendUncertainties()
        XCTAssertEqual(ends.rows, 0, "the retry's row was failed")
        XCTAssertEqual(ends.failures, [], "the retry was reported failed")

        // As after a relaunch, where only the kept attempt tells of the retry.
        service.noteAttempt(on: .channelFree, paymentHash: hash)
        service.recordLdkAttempt(paymentHash: hash)
        await service.endExpiredRailSendUncertainties()
        XCTAssertEqual(ends.rows, 0, "the kept retry's row was failed")
        XCTAssertEqual(ends.failures, [], "the kept retry was reported failed")

        service.forgetLdkAttempts()
        await service.endExpiredRailSendUncertainties()
        XCTAssertEqual(ends.failures, [hash])
        let kept = service.railAttemptsStore.dictionaryRepresentation().filter { $0.key.hasPrefix("channelFreeRail") }
        XCTAssertTrue(kept.values.allSatisfy { ($0 as? [String: Int])?[hash] == nil }, "it is still kept: \(kept.keys)")
    }

    func testASendSparkReturnedStaysHeldWhileItsRowIsntSavedAsFailed() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.returnedSends = [hash]
        for status in [LDKNode.PaymentStatus.succeeded, .pending, nil] {
            service.forgetRailAttempts()
            let ends = recordEnds(status)
            try await sendInDoubtAfterALeafFailure()

            await service.endExpiredRailSendUncertainties()

            XCTAssertEqual(ends.rows, 1)
            XCTAssertNotNil(service.railSendHolds[hash], "\(String(describing: status))")
            XCTAssertEqual(ends.failures, [], "\(String(describing: status))")
        }
    }

    func testASendSparkReturnedReportsNoFailureWhenItIsReportedPaidAsItsRowEnds() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.returnedSends = [hash]
        let ends = recordEnds(.failed) {
            service.emitChannelFreeRailEvent(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 0))
        }
        try await sendInDoubtAfterALeafFailure()

        await service.endExpiredRailSendUncertainties()

        XCTAssertEqual(ends.rows, 1)
        XCTAssertEqual(ends.failures, [], "a paid send was reported failed")
        XCTAssertTrue(service.wasReportedPaid(paymentHash: hash))
    }

    func testARetryNeverStartsWhileTheRowOfASendSparkReturnedEnds() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.returnedSends = [hash]
        let ends = recordEnds(.failed) {
            XCTAssertFalse(service.beginRailSend(paymentHash: hash), "the retry's row would be failed")
        }
        try await sendInDoubtAfterALeafFailure()

        await service.endExpiredRailSendUncertainties()

        XCTAssertEqual(ends.failures, [hash])
        XCTAssertTrue(service.beginRailSend(paymentHash: hash), "the retry stays refused once the row ended")
        service.endRailSend(paymentHash: hash)
    }

    func testARetryNeverStartsBeforeTheFailureOfASendSparkReturnedIsHandled() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.returnedSends = [hash]
        _ = recordEnds(.failed)
        try await sendInDoubtAfterALeafFailure()
        let handled = expectation(description: "the failure was handled")
        service.setEventCallback { event in
            guard case .paymentFailed = event else { return }
            let mark = service.attemptMark
            XCTAssertFalse(service.beginRailSend(paymentHash: hash), "the failure would end the retry over Spark")
            XCTAssertNil(try? service.admitSend(paymentHash: hash, on: .ldk, since: mark), "or over the node")
            handled.fulfill()
        }

        await service.endExpiredRailSendUncertainties()

        await fulfillment(of: [handled], timeout: 0)
        XCTAssertNoThrow(try service.admitSend(paymentHash: hash, on: .ldk, since: service.attemptMark))
        service.endLdkSend(paymentHash: hash)
    }

    func testARetryStartedWhileSparksListIsReadForAReturnedSendKeepsItsHold() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.returnedSends = [hash]
        let ends = recordEnds(.failed)
        try await sendInDoubtAfterALeafFailure()
        var reads = 0
        rail.onReturnedRead = {
            reads += 1
            XCTAssertTrue(service.beginRailSend(paymentHash: hash))
            service.endRailSend(paymentHash: hash)
        }

        await service.endExpiredRailSendUncertainties()

        XCTAssertEqual(reads, 1)
        XCTAssertNotNil(service.railSendHolds[hash], "the hold ended under the retry")
        XCTAssertEqual(ends.rows, 0, "the retry's row was failed")
        XCTAssertEqual(ends.failures, [])
    }

    func testARetryInSparksSendCallKeepsItsHoldWhenItReturnsWhileAnEarlierSendsReturnIsRead() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.returnedSends = [hash]
        let ends = recordEnds(.failed)
        try await sendInDoubtAfterALeafFailure()
        XCTAssertTrue(service.beginRailSend(paymentHash: hash))
        rail.onReturnedRead = { service.endRailSend(paymentHash: hash) }

        await service.endExpiredRailSendUncertainties()
        service.endRailSend(paymentHash: hash)

        XCTAssertNotNil(service.railSendHolds[hash], "the retry's hold ended by an earlier send's return")
        XCTAssertEqual(ends.rows, 0, "the retry's row was failed")
        XCTAssertEqual(ends.failures, [])
    }

    private final class Ends: @unchecked Sendable {
        var rows = 0
        var failures: [String] = []
    }

    /// Ends each held send's row as `status` after running `meanwhile`, and counts those and the failures reported.
    private func recordEnds(_ status: LDKNode.PaymentStatus?, meanwhile: (@Sendable () -> Void)? = nil) -> Ends {
        let service = Bitkit.LightningService.shared
        let (previousRecord, ends) = (service.railSendExpired, Ends())
        addTeardownBlock { service.railSendExpired = previousRecord }
        service.railSendExpired = { _ in
            ends.rows += 1
            meanwhile?()
            return status
        }
        service.setEventCallback { event in
            if case let .paymentFailed(_, paymentHash?, _) = event {
                ends.failures.append(paymentHash)
            }
        }
        return ends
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
        try rail.keyedSends.insert(String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash()).lowercased())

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
        await assertReachesTheNode()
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

    func testAnUnlistedSparkSendKeptFromAnEarlierLaunchHoldsTheNodeUntilItsInvoiceExpires() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let expiresAt = Int(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds())
        let service = Bitkit.LightningService.shared
        // After a relaunch only the kept hash is left, and Spark synced since but lists no row for the send.
        service.recordRailAttempt(paymentHash: hash, expiresAt: expiresAt)
        service.now = { Date(timeIntervalSince1970: TimeInterval(expiresAt - 600)) }
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()
        service.now = { Date(timeIntervalSince1970: TimeInterval(expiresAt)) }
        await assertReachesTheNode()
    }

    private static func invoiceExpiresAt() throws -> TimeInterval {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: invoice)
        return TimeInterval(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds())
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

    func testASparkFailureEventOfAnUnknownSendLetsTheNodeRetry() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        rail.errorAfterSubmission = NSError(domain: "spark", code: 2)
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.errorAfterSubmission = nil
        // Spark's syncs keep failing, but it resumes the send and reports that it failed.
        rail.syncedAfter = { ($0 ?? 0) < 1000 }
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(.paymentFailed(paymentId: hash, paymentHash: hash, reason: nil))
        rail.balanceSats = 0

        await assertReachesTheNode()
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

    func testALaunchThatReadsASparkSendsOwnFailureLetsTheNodeRetryWhileSparkCantList() async throws {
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

        await assertReachesTheNode()
    }

    func testASparkSendThatReturnedLetsTheNodeRetryOnceSparkListsItFailed() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: 1000) }
        rail.balanceSats = 100_000
        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        // Spark returned the send, then reports that it failed.
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: 1000)]
        rail.balanceSats = 0

        await assertReachesTheNode()

        // The listed failure released the hold, so a retry still reaches the node once Spark's history can't be read.
        rail.listError = NSError(domain: "spark", code: 1)

        await assertReachesTheNode()
    }

    /// Keeps only what the service stores across launches: the rail's kept keys survive, everything in memory goes.
    private func simulateRelaunch(sentOver sentRail: Bitkit.LightningPaymentRail = .channelFree) throws {
        let service = Bitkit.LightningService.shared
        let (prefix, key) = sentRail == .ldk ? ("ldk", Self.ldkAttemptsKey) : ("channelFreeRail", Self.railAttemptsKey)
        let kept = service.railAttemptsStore.dictionaryRepresentation().filter { $0.key.hasPrefix(prefix) }
        XCTAssertNotNil(kept[key], "the send left no kept hash to survive the relaunch")
        sentRail == .ldk ? service.forgetLdkAttempts() : service.forgetRailAttempts()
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

    private static let ldkAttemptsKey = "ldkAttemptedPaymentHashes"
    private static let railAttemptsKey = "channelFreeRailAttemptedPaymentHashes"
    private static let uncertainRailSendsKey = "channelFreeRailUncertainSendFailedAt"

    private static func nodePayment(
        _ hash: String, status: LDKNode.PaymentStatus, direction: LDKNode.PaymentDirection = .outbound
    ) -> LDKNode.PaymentDetails {
        LDKNode.PaymentDetails(
            id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: ""),
            amountMsat: 1000, feePaidMsat: nil, direction: direction, status: status, latestUpdateTimestamp: 0
        )
    }

    private static func otherHash(_ index: Int) -> String {
        String(format: "%064x", index)
    }

    /// The records of QuickPay, all made on one day, for this test alone.
    private func quickPayStore() throws -> QuickPaySpendStore {
        let suiteName = "ChannelFreeRailTests.quickpay"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        return QuickPaySpendStore(defaults: defaults, dayKey: { "2026-08-15" })
    }

    private func reserveQuickPay(_ hash: String, in store: QuickPaySpendStore) throws {
        XCTAssertNotNil(try store.reserveBound(
            paymentHash: hash, amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5,
            rates: QuickPaySpendRates(satsToUsdCents: { Int64($0) / 2 }, usdToSats: { UInt64($0 * 200) })
        ))
    }

    /// Its send threw, so its record has no payment id, and after a relaunch nothing here tells that QuickPay sent it. Spark's
    /// list can lack a send from before a restore, so a payment from before one stays held.
    func testAQuickPayWhoseSendThrewGivesItsAmountBackOnceSparkReturnedItAfterARelaunch() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let store = try quickPayStore()
        service.nodePayments = { [] }
        let cases: [(isTold: Bool, restoredAt: Int?, isHeld: Bool)] = [
            (true, nil, false), (false, nil, false), (false, 0, false), (false, Int(Date().timeIntervalSince1970), true),
            // 10:30 UTC the day before, when the day of the payment had begun in the earliest time zone.
            (false, 1_786_703_400, true),
        ]
        for (isTold, restoredAt, isHeld) in cases {
            let label = "told: \(isTold), restored: \(restoredAt.map { String($0) } ?? "never")"
            service.forgetRailAttempts()
            service.clearSparkRestore()
            rail.returnedSends = []
            _ = recordEnds(.failed)
            try reserveQuickPay(hash, in: store)
            try await sendInDoubtAfterALeafFailure()
            try simulateRelaunch()
            if let restoredAt {
                service.railAttemptsStore.set(restoredAt, forKey: Bitkit.LightningService.sparkRestoredAtKey)
            }
            let coordinator = QuickPayPaymentCoordinator(store: store)
            var ends: [Bool] = []
            if isTold {
                await coordinator.completeFailure(paymentId: hash, paymentHash: hash) { ends.append($0.wasQuickPay) }?.value
            }
            await coordinator.reconcileAgainstLdk().value
            XCTAssertEqual(ends, [], label)
            XCTAssertNotNil(store.record(matching: hash), "\(label), its send can still go out")

            rail.returnedSends = [hash]
            await service.endExpiredRailSendUncertainties()
            await coordinator.reconcileAgainstLdk().value

            XCTAssertEqual(ends, isTold ? [true] : [], label)
            XCTAssertEqual(store.record(matching: hash) != nil, isHeld, label)
            XCTAssertEqual(store.spentCentsToday(), isHeld ? 500 : 0, label)
            store.releaseBound(paymentHash: hash)
        }
    }

    /// An attempt of the invoice that the node or Spark lists as failed, before the node is given the next one. Without a rail there
    /// was none, and neither lists any payment.
    private func failAnAttempt(of hash: String, over failedRail: Bitkit.LightningPaymentRail?) throws {
        let service = Bitkit.LightningService.shared
        let expiresAt = try Self.invoiceExpiresAt()
        let failed = Self.nodePayment(hash, status: .failed)
        service.forgetRailAttempts()
        service.forgetLdkAttempts()
        service.now = { Date(timeIntervalSince1970: expiresAt - 600) }
        service.nodePayments = { failedRail == .ldk ? [failed] : [] }
        rail.payments = failedRail == .channelFree
            ? [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)] : []
        rail.balanceSats = 100_000
        rail.sentBolt11 = nil
    }

    /// From here on Spark covers no send, and the node answers each one it is given with `error`, or takes it. Counted in
    /// `nodeSends`.
    private func leaveToTheNode(throwing error: LDKNode.NodeError? = nil) {
        rail.balanceSats = 0
        Bitkit.LightningService.shared.nodeSend = { [weak self] bolt11, _, _ in
            self?.nodeSends += 1
            if let error {
                throw error
            }
            return try String(Bolt11Invoice.fromStr(invoiceStr: bolt11).paymentHash())
        }
    }

    /// What is kept of a send the node couldn't save.
    private func keepAnUnclearNodeSend(of hash: String) throws {
        let service = Bitkit.LightningService.shared
        try service.recordLdkAttempt(paymentHash: hash, expiresAt: Int(Self.invoiceExpiresAt()))
        service.railAttemptsStore.set([hash], forKey: "ldkUncertainPaymentHashes")
        XCTAssertEqual(service.unsavedLdkSends, [hash])
    }

    /// Pays the invoice with QuickPay.
    private func quickPay(in store: QuickPaySpendStore) async -> (coordinator: QuickPayPaymentCoordinator, route: SendRoute?) {
        let coordinator = QuickPayPaymentCoordinator(store: store)
        let app = AppViewModel()
        app.scannedLightningInvoice = BitkitCore.LightningInvoice(
            bolt11: Self.invoice, paymentHash: Data(), amountSatoshis: 1000, timestampSeconds: 0, expirySeconds: 0,
            isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
        )
        var routes: [SendRoute] = []
        coordinator.pay(
            app: app, wallet: WalletViewModel(), settings: SettingsViewModel.shared,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: QuickPayPaymentCoordinator.Presentation(
                appendRoute: { routes.append($0) }, replaceQuickPay: { routes.append($0) },
                addPendingPaymentHash: { _ in }, routingCacheResetAttempted: false
            )
        )
        await eventually("QuickPay opens its next screen") { !routes.isEmpty }
        return (coordinator, routes.first)
    }

    private func enableQuickPay() throws {
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        snapshotAppDefaults("primaryDisplay", "cached_fx_rates", "enableQuickpay", "quickpayAmount", "quickpayDailyLimitMultiplier")
        SettingsViewModel.shared.storeQuickpaySettings(enabled: true, amount: 5, dailyLimitMultiplier: 5)
        let usd = FxRate(
            symbol: "BTCUSD", lastPrice: "100000", base: "BTC", baseName: "Bitcoin", quote: "USD", quoteName: "US Dollar",
            currencySymbol: "$", currencyFlag: "🇺🇸", lastUpdatedAt: 0
        )
        try UserDefaults.standard.set(JSONEncoder().encode([usd]), forKey: "cached_fx_rates")
    }

    /// The node saves a send only after handing it out, so the failure it or Spark lists is the one's before.
    func testASendTheNodeCouldNotSaveHoldsItsAmountAndBothRailsUntilItIsClear() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let store = try quickPayStore()
        try enableQuickPay()
        let longExpired = try Date(timeIntervalSince1970: Self.invoiceExpiresAt() + 14 * 24 * 60 * 60)
        let (pending, failed) = (Self.nodePayment(hash, status: .pending), Self.nodePayment(hash, status: .failed))
        let ends: [(name: String, end: (QuickPayPaymentCoordinator) async -> Void)] = [
            ("the node listed it, then its failure", { coordinator in
                service.nodePayments = { [pending] }
                await coordinator.reconcileAgainstLdk().value
                service.nodePayments = { [failed] }
            }),
            // The look that finds it expired still shows it as pending.
            ("it expired long ago", { coordinator in
                service.now = { longExpired }
                await coordinator.reconcileAgainstLdk().value
            }),
        ]
        for failedBefore in [Bitkit.LightningPaymentRail.ldk, .channelFree, nil] {
            for (name, end) in ends {
                let label = "\(name), failed before over \(failedBefore.map { "\($0)" } ?? "none")"
                try failAnAttempt(of: hash, over: failedBefore)
                nodeSends = 0
                leaveToTheNode(throwing: .PersistenceFailed(message: "io"))
                let (coordinator, route) = await quickPay(in: store)
                guard case .pending = route else {
                    return XCTFail("\(label): \(String(describing: route))")
                }

                for balanceSats: UInt64 in [0, 100_000] {
                    rail.balanceSats = balanceSats
                    await assertRefusedAsDuplicate()
                }
                XCTAssertEqual(nodeSends, 1, label)
                do {
                    _ = try await service.earlierSend(bolt11: Self.invoice, over: .ldk, asksNode: true)
                    XCTFail("\(label): Spark could pay it too")
                } catch {
                    XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(label): \(error)")
                }
                await coordinator.reconcileAgainstLdk().value
                XCTAssertNotNil(store.record(matching: hash), label)

                await end(coordinator)
                await coordinator.reconcileAgainstLdk().value
                XCTAssertNil(store.record(matching: hash), "\(label), its amount stays held")
                XCTAssertEqual(service.unsavedLdkSends, [], label)
                _ = try await service.send(bolt11: Self.invoice)
                XCTAssertEqual(rail.sentBolt11, Self.invoice, "\(label), Spark stays held")
            }
        }

        try failAnAttempt(of: hash, over: nil)
        leaveToTheNode(throwing: .PersistenceFailed(message: "io"))
        _ = try? await service.send(bolt11: Self.invoice)
        XCTAssertEqual(service.unsavedLdkSends, [hash])
        service.forgetLdkAttempts()
        XCTAssertEqual(service.unsavedLdkSends, [], "The next wallet got it")
    }

    /// Whatever the node lists of it, also with an amount given and after a relaunch.
    func testAnUnclearNodeSendIsTheOnlyOneTheNodeIsGiven() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let lists: [(status: LDKNode.PaymentStatus?, isListed: Bool)] = [
            (nil, true), (nil, false), (.failed, true), (.pending, true), (.succeeded, true),
        ]
        for (status, isListed) in lists {
            for (sats, isRelaunched) in [(nil, false), (1000, false), (nil, true)] as [(UInt64?, Bool)] {
                let label = "\(status.map { "\($0)" } ?? "none"), listed: \(isListed), sats: \(sats ?? 0), relaunched: \(isRelaunched)"
                try failAnAttempt(of: hash, over: nil)
                nodeSends = 0
                leaveToTheNode(throwing: .PersistenceFailed(message: "io"))
                _ = try? await service.send(bolt11: Self.invoice, sats: sats)
                XCTAssertEqual(nodeSends, 1, label)
                service.nodePayments = { isListed ? status.map { [Self.nodePayment(hash, status: $0)] } ?? [] : nil }
                if isRelaunched {
                    try simulateRelaunch(sentOver: .ldk)
                }
                leaveToTheNode()

                do {
                    let paid = try await service.send(bolt11: Self.invoice, sats: sats)
                    XCTAssertEqual(status, .succeeded, label)
                    XCTAssertEqual(paid, hash, label)
                } catch {
                    XCTAssertNotEqual(status, .succeeded, label)
                    XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(label): \(error)")
                }

                XCTAssertEqual(nodeSends, 1, label)
                XCTAssertEqual(service.unsavedLdkSends, status == .pending || status == .succeeded ? [] : [hash], label)
            }
        }
    }

    /// The checks of a send can be done by then. Another invoice goes its own way.
    func testASendIsRefusedOnceAnotherOneOfItsInvoiceTurnsUnclear() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        try failAnAttempt(of: hash, over: nil)
        leaveToTheNode(throwing: .PersistenceFailed(message: "io"))

        do {
            _ = try await service.send(bolt11: Self.invoice, recheckBeforeSubmission: { _ = try? await service.send(bolt11: Self.invoice) })
            XCTFail("Expected the later send to be refused")
        } catch {
            XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)")
        }
        XCTAssertEqual(nodeSends, 1)

        let other = try String(Bolt11Invoice.fromStr(invoiceStr: Self.otherInvoice).paymentHash())
        service.nodePayments = { [Self.nodePayment(other, status: .failed)] }
        leaveToTheNode(throwing: .PaymentSendingFailed(message: "route"))
        _ = try? await service.send(bolt11: Self.otherInvoice, sats: 1000)
        await service.listNodePaymentsKeepingAttempts()
        XCTAssertEqual(nodeSends, 2)
        XCTAssertFalse(service.hasLdkAttempt(paymentHash: other))
        XCTAssertEqual(service.unsavedLdkSends, [hash])
    }

    func testAnUnclearNodeSendStaysHeldAfterARelaunch() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let store = try quickPayStore()
        try enableQuickPay()
        try failAnAttempt(of: hash, over: nil)
        leaveToTheNode(throwing: .PersistenceFailed(message: "io"))
        _ = await quickPay(in: store)
        let heldCents = store.spentCentsToday()
        XCTAssertGreaterThan(heldCents, 0)
        service.nodePayments = { [Self.nodePayment(hash, status: .failed)] }
        try simulateRelaunch(sentOver: .ldk)

        for balanceSats: UInt64 in [0, 100_000] {
            rail.balanceSats = balanceSats
            let again = await payFromASendScreen()
            XCTAssertEqual(again.pending, [hash])
            XCTAssertThrowsError(try again.result.get()) { XCTAssertTrue($0 is Bitkit.PaymentTimeoutError, "\($0)") }
        }
        await QuickPayPaymentCoordinator(store: store).reconcileAgainstLdk().value

        XCTAssertNil(rail.sentBolt11)
        XCTAssertEqual(nodeSends, 1)
        XCTAssertNotNil(store.record(matching: hash))
        XCTAssertEqual(store.spentCentsToday(), heldCents)
    }

    func testAnOrdinaryFailedNodeSendEndsAtOnce() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let store = try quickPayStore()
        try enableQuickPay()
        // The node saves a failure only for one it found no way to send.
        let cases: [(error: LDKNode.NodeError, failed: Bitkit.LightningPaymentRail?)] = [
            (.PaymentSendingFailed(message: "route"), .ldk), (.NotRunning(message: "stopped"), .ldk), (.NotRunning(message: "stopped"), nil),
            (.InvalidInvoice(message: "invoice"), nil), (.InvalidAmount(message: "amount"), nil),
        ]
        for (error, failedRail) in cases {
            let label = "\(error), failed before over \(failedRail.map { "\($0)" } ?? "none")"
            try failAnAttempt(of: hash, over: failedRail)
            leaveToTheNode(throwing: error)

            let (_, route) = await quickPay(in: store)

            guard case .failure = route else {
                return XCTFail("\(label): \(String(describing: route))")
            }
            XCTAssertFalse(service.hasLdkAttempt(paymentHash: hash), label)
            XCTAssertNil(store.record(matching: hash), "\(label), its amount stays held")
            XCTAssertEqual(store.spentCentsToday(), 0, label)
            rail.balanceSats = 100_000
            _ = try await service.send(bolt11: Self.invoice)
            XCTAssertEqual(rail.sentBolt11, Self.invoice, "\(label), Spark stays held")
        }
    }

    /// As one the app was killed during.
    func testASendTheNodeNeverMadeLeavesAnEarlierOneAsItWas() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let store = try quickPayStore()
        try enableQuickPay()
        for error in [LDKNode.NodeError.NotRunning(message: "stopped"), .InvalidInvoice(message: "invoice"), .InvalidAmount(message: "amount")] {
            try failAnAttempt(of: hash, over: nil)
            try service.recordLdkAttempt(paymentHash: hash, expiresAt: Int(Self.invoiceExpiresAt()))
            leaveToTheNode(throwing: error)

            _ = try? await service.send(bolt11: Self.invoice)

            XCTAssertTrue(service.hasLdkAttempt(paymentHash: hash), "\(error)")
        }
        leaveToTheNode(throwing: .NotRunning(message: "stopped"))
        let (_, route) = await quickPay(in: store)
        guard case .pending = route else {
            return XCTFail(String(describing: route))
        }
        XCTAssertNotNil(store.record(matching: hash))
    }

    /// The app releases the node while QuickPay looks for an earlier payment of the invoice.
    func testAQuickPayRefusedWithoutANodeGivesItsAmountBackUnlessAnEarlierSendMayBeOut() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let expiresAt = try Self.invoiceExpiresAt()
        let service = Bitkit.LightningService.shared
        try enableQuickPay()
        for earlier in ["none", "not listed", "kept", "before a restore"] {
            UserDefaults.standard.removePersistentDomain(forName: "ChannelFreeRailTests.quickpay")
            let store = try quickPayStore()
            try failAnAttempt(of: hash, over: nil)
            rail.balanceSats = 0
            service.nodeSend = nil
            switch earlier {
            case "kept":
                service.recordLdkAttempt(paymentHash: hash, expiresAt: Int(expiresAt))
            case "before a restore":
                // The invoice expires before Spark is asked about it.
                try restore(secondsAfterTheInvoice: 60)
                rail.syncedAfter = { _ in true }
                await service.listRailSendsIfUnseeded()
                service.now = { Date(timeIntervalSince1970: expiresAt) }
            default: break
            }
            // A restore clears it.
            if earlier != "not listed" {
                service.railAttemptsStore.set(1, forKey: Bitkit.LightningService.ldkAttemptsListedAtKey)
            }
            service.nodePayments = { nil }

            let (_, route) = await quickPay(in: store)

            let isPending = earlier != "none"
            switch route {
            case .failure: XCTAssertFalse(isPending, earlier)
            case .pending: XCTAssertTrue(isPending, earlier)
            default: XCTFail("\(earlier): \(String(describing: route))")
            }
            XCTAssertEqual(store.record(matching: hash) != nil, isPending, earlier)
            XCTAssertEqual(store.spentCentsToday() > 0, isPending, earlier)
            XCTAssertNil(rail.sentBolt11, earlier)
        }
    }

    /// The node refuses both as duplicates.
    func testThisWalletsOwnInvoiceIsRefusedWhileAnEarlierPaymentShowsAsPending() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        let store = try quickPayStore()
        try enableQuickPay()
        let received = Self.nodePayment(hash, status: .pending, direction: .inbound)
        let cases: [(name: String, rows: [LDKNode.PaymentDetails], isKept: Bool, isPending: Bool)] = [
            ("its own", [received], false, false),
            ("its own, with a send kept", [received], true, true),
            ("an earlier payment", [Self.nodePayment(hash, status: .pending)], false, true),
            ("one the node doesn't list", [], false, true),
        ]
        for (name, rows, isKept, isPending) in cases {
            try failAnAttempt(of: hash, over: nil)
            service.nodePayments = { rows }
            if isKept {
                try service.recordLdkAttempt(paymentHash: hash, expiresAt: Int(Self.invoiceExpiresAt()))
            }
            leaveToTheNode(throwing: .DuplicatePayment(message: "duplicate"))

            // The second one finds what the first one left.
            for _ in 0 ..< 2 {
                let shown = await payFromASendScreen()
                XCTAssertEqual(shown.pending, isPending ? [hash] : [], name)
                XCTAssertThrowsError(try shown.result.get(), name) {
                    XCTAssertEqual($0 is Bitkit.PaymentTimeoutError, isPending, "\(name): \($0)")
                }
            }
            let (_, route) = await quickPay(in: store)
            if case .pending = route {
                XCTAssertTrue(isPending, name)
            } else if case .failure = route {
                XCTAssertFalse(isPending, name)
            } else {
                XCTFail("\(name): \(String(describing: route))")
            }
            XCTAssertEqual(store.record(matching: hash) != nil, isPending, name)
            XCTAssertEqual(service.hasLdkAttempt(paymentHash: hash), isPending, name)
            store.releaseBound(paymentHash: hash)
        }
    }

    /// The list can be older than what is known of a send by the time it is read.
    func testANodeSendUnclearBeforeOrAfterTheListIsReadIsPending() async throws {
        let (hash, service) = (Self.otherHash(7), Bitkit.LightningService.shared)
        for isUnclearBefore in [true, false] {
            service.forgetLdkAttempts()
            if isUnclearBefore {
                try keepAnUnclearNodeSend(of: hash)
            }

            let rows = try await QuickPayPaymentCoordinator.reconcileRows(railPayments: { [] }, nodePayments: {
                if isUnclearBefore {
                    // A later list shows it, which ends the doubt.
                    service.nodePayments = { [Self.nodePayment(hash, status: .pending)] }
                    await service.listNodePaymentsKeepingAttempts()
                    XCTAssertEqual(service.unsavedLdkSends, [])
                } else {
                    try? self.keepAnUnclearNodeSend(of: hash)
                }
                return [Self.nodePayment(hash, status: .failed)]
            })

            XCTAssertEqual(rows?.map(\.status), [.pending], "unclear before: \(isUnclearBefore)")
        }
    }

    /// Of a rail whose sends aren't all known, any invoice may have one.
    func testAFailedQuickPayIsHeldOnlyForARailThatCantListAndMayHaveASendOfIt() async throws {
        let (hash, service) = (Self.otherHash(7), Bitkit.LightningService.shared)
        let store = try quickPayStore()
        let keeps: [(name: String, rail: Bitkit.LightningPaymentRail?, keep: () -> Void)] = [
            ("none", nil, {}),
            ("one over Spark", .channelFree, { service.recordRailAttempt(paymentHash: hash) }),
            ("one over the node", .ldk, { service.recordLdkAttempt(paymentHash: hash) }),
            ("Spark's unknown", .channelFree, {
                service.railAttemptsStore.set(1, forKey: Bitkit.LightningService.sparkHistoryUnseededSinceKey)
            }),
            ("the node's unknown", .ldk, {
                service.railAttemptsStore.removeObject(forKey: Bitkit.LightningService.ldkAttemptsSeededKey)
            }),
        ]
        for isRelaunched in [false, true] {
            for (name, keeping, keep) in keeps {
                let label = "\(name), relaunched: \(isRelaunched)"
                service.forgetRailAttempts()
                service.forgetLdkAttempts()
                service.clearSparkRestore()
                keep()
                // The node doesn't run either, so neither rail can list its payments.
                rail.listError = NSError(domain: "spark", code: 1)
                try reserveQuickPay(hash, in: store)
                store.markSubmitted(invoicePaymentHash: hash, paymentId: hash)
                var coordinator = QuickPayPaymentCoordinator(store: store)
                var ends = 0

                await coordinator.completeFailure(paymentId: hash, paymentHash: hash) { _ in ends += 1 }?.value

                XCTAssertEqual(ends, keeping == nil ? 1 : 0, label)
                XCTAssertEqual(store.record(matching: hash) == nil, keeping == nil, label)

                // Spark lists it as failed by then, and the node still can't list its payments.
                rail.listError = nil
                rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
                if isRelaunched {
                    coordinator = QuickPayPaymentCoordinator(store: store)
                }
                await coordinator.reconcileAgainstLdk().value

                XCTAssertEqual(store.record(matching: hash) == nil, keeping != .ldk, "\(label), once Spark lists it")
                store.releaseBound(paymentHash: hash)
            }
        }
    }

    /// The rail that paid can be unreadable once QuickPay looks, while the other one still lists its failure.
    func testAPaidSendOfAnExpiredInvoiceIsKeptUntilQuickPaySettledIt() async throws {
        let service = Bitkit.LightningService.shared
        let cases: [(paidRail: Bitkit.LightningPaymentRail, hash: String, key: String)] = [
            (.ldk, Self.otherHash(7005), Self.ldkAttemptsKey), (.channelFree, Self.otherHash(7006), Self.railAttemptsKey),
        ]
        snapshotAppDefaults(QuickPaySpendStore.ledgerDefaultsKey)
        UserDefaults.standard.removeObject(forKey: QuickPaySpendStore.ledgerDefaultsKey)
        _ = WalletViewModel()
        let openInTheApp = service.openQuickPayHashes
        defer { service.openQuickPayHashes = openInTheApp }
        try reserveQuickPay(cases[0].hash, in: .shared)
        XCTAssertEqual(openInTheApp(), [cases[0].hash])

        let store = try quickPayStore()
        service.openQuickPayHashes = { store.openInvoiceHashes }
        service.now = { Date(timeIntervalSince1970: 1000) }
        func lookAtBothRails() async throws {
            await service.listNodePaymentsKeepingAttempts()
            _ = try await service.earlierSend(bolt11: Self.invoice, over: .channelFree, asksNode: true)
        }
        for (paidRail, hash, key) in cases {
            let label = "paid over \(paidRail)"
            let isNodes = paidRail == .ldk
            let node = [Self.nodePayment(hash, status: isNodes ? .succeeded : .failed)]
            service.nodePayments = { node }
            rail.payments = [
                Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: isNodes ? .failed : .succeeded, preimage: nil),
            ]
            service.recordLdkAttempt(paymentHash: hash, expiresAt: 1000)
            service.recordRailAttempt(paymentHash: hash, expiresAt: 1000)
            try reserveQuickPay(hash, in: store)
            store.markSubmitted(invoicePaymentHash: hash, paymentId: hash)
            try await lookAtBothRails()

            service.nodePayments = { isNodes ? nil : node }
            rail.listError = isNodes ? nil : NSError(domain: "spark", code: 1)
            let coordinator = QuickPayPaymentCoordinator(store: store)
            await coordinator.reconcileAgainstLdk().value
            XCTAssertNotNil(store.record(matching: hash), "\(label), its amount was given back")

            service.nodePayments = { node }
            rail.listError = nil
            await coordinator.reconcileAgainstLdk().value
            XCTAssertNil(store.record(matching: hash), label)
            try await lookAtBothRails()
            XCTAssertEqual(service.railAttemptsStore.stringArray(forKey: key), [], label)
        }
        XCTAssertEqual(store.spentCentsToday(), 1000)
    }

    func testQuickPayWaitsWhileTheNodeCantListItsPayments() async throws {
        let sparkFailure = Bitkit.ChannelFreeRailPayment(paymentHash: "aa", direction: .outbound, status: .failed, preimage: nil)

        let rows = try await QuickPayPaymentCoordinator.reconcileRows(railPayments: { [sparkFailure] }, nodePayments: { nil })

        XCTAssertNil(rows, "Spark's rows alone can release a record the node is still paying")
    }

    func testAnInvoiceSparkIsStillPayingIsNotSentAgainThroughTheNode() async {
        let hash = try? String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash ?? "", direction: .outbound, status: .pending, preimage: nil)]
        // Spark can't cover the retry, so it goes to the node.
        rail.balanceSats = 0

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the pending Spark payment to refuse the retry")
        } catch {
            XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)")
        }
        XCTAssertNil(rail.sentBolt11)
    }

    /// An emergency exit takes Spark off Lightning: an invoice Spark was paying when it started is still not paid again
    /// over a channel.
    func testAnInvoiceSparkWasPayingIsNotSentAgainThroughTheNodeDuringAnExit() async {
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
            XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)")
        }
        XCTAssertNil(rail.sentBolt11)
    }

    func testUserSendOverTheRailHasAFeeLimit() async throws {
        // WalletViewModel.send and sendWithTimeout pass no route parameters, so LDK applies its default
        // limit (1% + 50 sats); the rail must not be left without one.
        _ = try await Bitkit.LightningService.shared.send(bolt11: "lnbcrt1rail", sats: 1000)

        XCTAssertEqual(rail.sentBolt11, "lnbcrt1rail")
        XCTAssertNotNil(rail.sentFeeLimitSats, "A user send over Spark went out with no fee limit")
    }

    func testASparkSendStillInFlightIsNotSentAgainThroughTheNode() async throws {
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
        // Spark lists the send only once it returns; the retry falls to the node meanwhile.
        rail.balanceSats = 0

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the Spark send in flight to refuse the retry")
        } catch {
            XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)")
        }
        release?.resume()
        _ = try await first.value
    }

    func testAnInvoiceSparkTriedIsNotSentThroughTheNodeWhileSparkCannotListPayments() async throws {
        try await sendOverSpark()
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertRefusedAsDuplicate()
    }

    func testAnInvoiceSparkTriedIsNotSentThroughTheNodeWhileSparkIsNotConnected() async throws {
        try await sendOverSpark()
        Bitkit.LightningService.shared.channelFreeRail = nil

        await assertRefusedAsDuplicate()
    }

    func testAnInvoiceSparkTriedGoesToTheNodeOnceSparkListsNoLiveAttempt() async throws {
        try await sendOverSpark()
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        rail.balanceSats = 0

        await assertReachesTheNode()
    }

    func testAnInvoiceSparkNeverTriedGoesToTheNodeWhileSparkCannotListPayments() async {
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertReachesTheNode()
    }

    func testAnInvoiceGoesToTheNodeWhenSparkIsUnsupported() async {
        let service = Bitkit.LightningService.shared
        service.channelFreeRail = nil
        service.channelFreeRailSupported = { false }

        await assertReachesTheNode()
    }

    func testASendSparkReportedFailedIsNotHeldFromTheNodeWhileSparkCannotList() async throws {
        try await sendOverSpark()
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(.paymentFailed(paymentId: hash, paymentHash: hash, reason: nil))
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertReachesTheNode()
    }

    func testASendSparkListedAsFailedIsNotHeldOnceSparkCannotList() async throws {
        try await sendOverSpark()
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        rail.balanceSats = 0
        await assertReachesTheNode()

        rail.listError = NSError(domain: "spark", code: 1)

        await assertReachesTheNode()
    }

    func testASendSparkRefusedBeforeDispatchIsNotHeldWhileSparkCannotList() async {
        rail.balanceSats = 100_000
        rail.refusal = Bitkit.ChannelFreeRailSendRefused(reason: "refused")
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        rail.refusal = nil
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertReachesTheNode()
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

        await assertReachesTheNode()
    }

    func testASendStoppedBeforeSubmissionLeavesNoHold() async {
        rail.balanceSats = 100_000
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice, beforeSubmission: Self.stopBeforeSubmission)
        XCTAssertEqual(rail.sends, 0)

        // The payer reviews it and swipes: the same invoice goes out over Spark, with no unknown send held from the stop.
        _ = try? await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
        XCTAssertEqual(rail.sends, 1, "A send stopped before submission must not hold the invoice")
    }

    func testASendPreparedBeforeAWipeIsStoppedAndLeavesNoHold() async throws {
        let service = Bitkit.LightningService.shared
        rail.balanceSats = 100_000
        rail.beforeSubmit = { service.forgetLdkAttempts() }
        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Expected the wipe to stop the payment")
        } catch {
            XCTAssertTrue(error is Bitkit.SendStoppedBeforeSubmission, "\(error)")
        }
        XCTAssertEqual(rail.sends, 0)

        // One the node was about to send.
        let mark = service.attemptMark
        service.forgetLdkAttempts()
        XCTAssertThrowsError(try service.admitSend(paymentHash: "ab", on: .ldk, since: mark)) {
            XCTAssertTrue($0 is Bitkit.SendStoppedBeforeSubmission, "\($0)")
        }

        rail.beforeSubmit = nil
        _ = try await service.send(bolt11: Self.invoice)
        XCTAssertEqual(rail.sends, 1, "The next wallet pays the invoice")
    }

    func testASendRefusedAtTheRecheckBeforeSubmissionLeavesNoHold() async {
        struct RecheckRefused: Error {}
        rail.balanceSats = 100_000
        var submissionChecks = 0
        do {
            _ = try await Bitkit.LightningService.shared.send(
                bolt11: Self.invoice,
                recheckBeforeSubmission: { throw RecheckRefused() },
                beforeSubmission: { submissionChecks += 1 }
            )
            XCTFail("Expected the recheck to stop the payment")
        } catch {
            XCTAssertTrue(error is RecheckRefused, "\(error)")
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
    }

    func testSparkHistoryReadsAsEmptyWhereSparkDoesNotRun() async throws {
        let service = Bitkit.LightningService.shared
        service.channelFreeRail = nil
        service.channelFreeRailSupported = { false }

        let payments = try await service.channelFreeRailPayments()

        XCTAssertTrue(payments.isEmpty)
    }

    func testAFixedWithdrawalWithAPartOfASatKeepsItsExactAmount() {
        typealias Route = Bitkit.LightningService.ReceiveRoute
        // A fixed LNURL withdrawal of 222 538 msat: channels that can take it get the exact amount; Spark can't, so
        // without such a channel it is refused rather than invoicing 222 000 msat, below the endpoint's minimum.
        XCTAssertEqual(Bitkit.LightningService.receiveRoute(amountMsats: 222_538, railTakes: false), Route.node)
        XCTAssertEqual(Bitkit.LightningService.receiveRoute(amountMsats: 222_538, railTakes: true), Route.refused)
        XCTAssertEqual(Bitkit.LightningService.receiveRoute(amountMsats: 222_000, railTakes: true), Route.rail(amountSats: 222))
    }

    func testAWithdrawalsInvoiceGoesByTheInboundTheChannelsOfARunningNodeHoldNow() async throws {
        for (isNodeRunning, amountMsats) in [(true, UInt64(1_000_500)), (true, 1_000_000), (false, 1_000_000)] {
            let node = ReceivingNode(inboundSats: 60000, invoice: Self.invoice)
            let service = useNode(node, knownInboundSats: isNodeRunning ? 0 : nil)
            if !isNodeRunning {
                service.setCachedStatusForTesting(nil)
            }

            let invoice = try await service.receiveMsats(amountMsats: amountMsats, description: "withdraw", isWithdrawal: true)

            XCTAssertEqual(invoice == Self.invoice, isNodeRunning, "\(amountMsats) msats")
            XCTAssertEqual(node.invoicedMsats, isNodeRunning ? [amountMsats] : [])
            XCTAssertEqual(node.channelReads, isNodeRunning ? 1 : 0, "A start holds the queue that reads them")
        }
    }

    func testOnlyAWithdrawalsInvoiceLeavesOutAChannelWhosePeerIsAway() async throws {
        let node = ReceivingNode(inboundSats: 2000, connectsAtRead: .max, invoice: Self.invoice)
        let service = useNode(node, knownInboundSats: 2000)

        let received = try await service.receive(amountSats: 1000, description: "receive")
        XCTAssertEqual(received, Self.invoice)
        XCTAssertEqual(node.channelReads, 0, "Receive doesn't wait for the node")
        XCTAssertEqual(node.invoicedMsats, [1_000_000])

        let withdrawn = try await WalletViewModel().createWithdrawalInvoice(amountMsats: 1_000_000, note: "withdraw")
        XCTAssertNotEqual(withdrawn, Self.invoice, "Spark takes it")
        XCTAssertEqual(node.invoicedMsats, [1_000_000])
    }

    func testAWithdrawalWithoutSparkGoesByWhatTheChannelsCanReceiveNow() async throws {
        Bitkit.LightningService.shared.channelFreeRail = nil
        for (known, now, isTaken) in [(UInt64(0), UInt64(1000), true), (1000, 999, false)] {
            // What the channels can send is plenty, and doesn't count.
            let service = useNode(ReceivingNode(inboundSats: now, invoice: Self.invoice), knownInboundSats: known)
            let app = withdrawApp(service, isSparkConnecting: { false })

            try await app.handleScannedData("lnurl1withdraw")

            XCTAssertEqual(app.lnurlWithdrawData != nil, isTaken, "\(now) sats of inbound")
        }
        await hideToasts()
    }

    func testAWithdrawalTheChannelsCantReceiveIsDecidedOnceSparkConnectedOrFailed() async throws {
        for (isNodeRunning, connects) in [(true, true), (true, false), (false, true), (false, false)] {
            let spark: FakeRail = rail
            spark.isReady = false
            let service = useNode(ReceivingNode(inboundSats: 0, invoice: Self.invoice), knownInboundSats: 0)
            if !isNodeRunning {
                service.setCachedStatusForTesting(nil)
            }
            var asked = 0
            let app = withdrawApp(service, isSparkConnecting: {
                asked += 1
                guard asked > 1 else { return true }
                spark.isReady = connects
                return false
            })

            try await app.handleScannedData("lnurl1withdraw")

            XCTAssertGreaterThan(asked, 1)
            XCTAssertEqual(app.lnurlWithdrawData != nil, connects, "node running: \(isNodeRunning)")
        }
        await hideToasts()
    }

    func testAWithdrawalWaitsForTheChannelsOfANodeThatStarts() async throws {
        rail.isReady = false
        for isSparkOff in [false, true] {
            let node = ReceivingNode(inboundSats: 1000, invoice: Self.invoice)
            let service = useNode(node, knownInboundSats: nil)
            service.setCachedStatusForTesting(nil)
            var asked = 0
            let starts: @MainActor () -> Bool = {
                asked += 1
                service.setCachedStatusForTesting(node.status())
                return asked == 1
            }
            let isOff: @MainActor () -> Bool = { false }
            let app = withdrawApp(service, isSparkConnecting: isSparkOff ? isOff : starts, isNodeStarting: isSparkOff ? starts : isOff)

            try await app.handleScannedData("lnurl1withdraw")

            XCTAssertNotNil(app.lnurlWithdrawData, "Spark off: \(isSparkOff)")
            XCTAssertEqual(asked, 1)
        }
    }

    func testAWithdrawalTheChannelsReceiveDoesNotWaitForSpark() async throws {
        rail.isReady = false
        let service = useNode(ReceivingNode(inboundSats: 1000, invoice: Self.invoice), knownInboundSats: 0)
        var asked = 0
        let app = withdrawApp(service, isSparkConnecting: {
            asked += 1
            return asked == 1
        })

        try await app.handleScannedData("lnurl1withdraw")

        XCTAssertNotNil(app.lnurlWithdrawData)
        XCTAssertEqual(asked, 0)
    }

    func testAWithdrawalAmountAboveWhatTheChannelsReceiveIsRefusedWithoutSpark() async {
        let service = useNode(ReceivingNode(inboundSats: 1000, invoice: Self.invoice), knownInboundSats: 1000)
        let app = withdrawApp(service, isSparkConnecting: { false })
        let wallet = WalletViewModel()
        for (isSparkReady, amount, isTaken) in [(false, UInt64(1000), true), (false, 2000, false), (true, 2000, true)] {
            rail.isReady = isSparkReady
            wallet.lnurlWithdrawAmount = nil

            XCTAssertEqual(LnurlWithdrawAmount.take(amount, app: app, wallet: wallet), isTaken)
            XCTAssertEqual(wallet.lnurlWithdrawAmount, isTaken ? amount : nil)
        }
        await hideToasts()
    }

    func testAWithdrawalAmountThatSparkOrTheNodeMayReceiveOnceItStartedIsTaken() {
        rail.isReady = false
        let service = useNode(ReceivingNode(inboundSats: 1000, invoice: Self.invoice), knownInboundSats: 1000)
        let wallet = WalletViewModel()
        for (isSparkConnecting, isNodeStarting) in [(true, false), (false, true)] {
            let app = withdrawApp(service, isSparkConnecting: { isSparkConnecting }, isNodeStarting: { isNodeStarting })
            wallet.lnurlWithdrawAmount = nil

            XCTAssertTrue(LnurlWithdrawAmount.take(2000, app: app, wallet: wallet))
            XCTAssertEqual(wallet.lnurlWithdrawAmount, 2000)
        }
    }

    func testAWithdrawalOpensWhenItsChannelTakesLongerThanTheWaitAndConfirmRefusesItMeanwhile() async throws {
        rail.isReady = false
        let service = useNode(ReceivingNode(inboundSats: 1000, connectsAtRead: .max, invoice: Self.invoice), knownInboundSats: nil)
        let app = withdrawApp(service, isSparkConnecting: { false }, startingLimit: 0)

        try await app.handleScannedData("lnurl1withdraw")

        XCTAssertNotNil(app.lnurlWithdrawData)
        let hasRoom = try await app.hasRoomForWithdrawal(amountMsats: 1_000_000)
        XCTAssertFalse(hasRoom)
    }

    func testAWithdrawalWaitsForAChannelWhosePeerIsAway() async throws {
        rail.isReady = false
        let node = ReceivingNode(inboundSats: 1000, connectsAtRead: 2, invoice: Self.invoice)
        let app = withdrawApp(useNode(node, knownInboundSats: nil), isSparkConnecting: { false })

        try await app.handleScannedData("lnurl1withdraw")

        XCTAssertNotNil(app.lnurlWithdrawData)
        XCTAssertEqual(node.channelReads, 2, "Nothing arrives before its peer is back")
    }

    func testAFixedWithdrawalWithAPartOfASatIsTakenWhenTheChannelsHaveRoomToTheMillisat() async throws {
        for (isSparkReady, inboundMsats, fits) in [(false, UInt64(1_000_900), true), (false, 1_000_400, false), (true, 1_000_900, true),
                                                   (true, 1_000_400, false)]
        {
            rail.isReady = isSparkReady
            let node = ReceivingNode(inboundMsats: inboundMsats, invoice: Self.invoice)
            let service = useNode(node, knownInboundSats: 0)
            let app = withdrawApp(service, msats: 1_000_500 ... 1_000_500, isSparkConnecting: { false })

            try await app.handleScannedData("lnurl1withdraw")

            XCTAssertEqual(app.lnurlWithdrawData != nil, fits, "\(inboundMsats) msats, Spark ready: \(isSparkReady)")
            if fits {
                let invoice = try await service.receiveMsats(amountMsats: 1_000_500, description: "withdraw", isWithdrawal: true)
                XCTAssertEqual(invoice, Self.invoice)
                XCTAssertEqual(node.invoicedMsats, [1_000_500])
            }
        }
        await hideToasts()
    }

    func testTheServiceIsAskedOnlyWhileThereIsStillRoomForTheWithdrawal() async throws {
        for (room, steps) in [([true, true], ["invoice", "ask"]), ([true, false], ["invoice"]), ([false], [])] {
            var room = room
            var done: [String] = []

            let isAsked = try await LnurlWithdrawConfirm.withdraw(
                isCurrent: { true },
                hasRoom: { room.removeFirst() },
                makeInvoice: {
                    done.append("invoice")
                    return "invoice"
                },
                ask: { _ in done.append("ask") }
            )

            XCTAssertEqual(done, steps)
            XCTAssertEqual(isAsked, steps.contains("ask"))
        }
    }

    func testAWithdrawalLeftDuringAWaitIsNotAskedFor() async {
        for (leftAtWait, steps) in [(1, [String]()), (2, ["invoice"])] {
            var waits = 0
            var done: [String] = []

            do {
                _ = try await LnurlWithdrawConfirm.withdraw(
                    isCurrent: { waits < leftAtWait },
                    hasRoom: {
                        waits += 1
                        return true
                    },
                    makeInvoice: {
                        done.append("invoice")
                        return "invoice"
                    },
                    ask: { _ in done.append("ask") }
                )
                XCTFail("Left at wait \(leftAtWait)")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertEqual(done, steps)
        }
    }

    /// Scans a withdrawal of 1000 to 2000 sats, or of `msats`.
    private func withdrawApp(
        _ service: Bitkit.LightningService, msats: ClosedRange<UInt64> = 1_000_000 ... 2_000_000,
        isSparkConnecting: @escaping @MainActor () -> Bool,
        isNodeStarting: @escaping @MainActor () -> Bool = { false },
        startingLimit: TimeInterval = 10
    ) -> AppViewModel {
        let withdraw = LnurlWithdrawData(
            uri: "lnurl", callback: "callback", k1: "k1", defaultDescription: "desc",
            minWithdrawable: msats.lowerBound, maxWithdrawable: msats.upperBound, tag: "withdraw"
        )
        return AppViewModel(
            lightningService: service, sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: { ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 50000,
                                          hasChannels: true, hasUsableChannels: true) },
                canSendLightning: { _ in true },
                decodeInvoice: { _ in .lnurlWithdraw(data: withdraw) },
                isSparkConnecting: isSparkConnecting,
                isNodeStarting: isNodeStarting,
                startingLimit: startingLimit
            )
        )
    }

    /// Sets up `node` as running, with channels that had `knownInboundSats` when they were last read.
    private func useNode(_ node: ReceivingNode, knownInboundSats: UInt64?) -> Bitkit.LightningService {
        let service = Bitkit.LightningService.shared
        snapshotAppDefaults("channelCount")
        addTeardownBlock { @MainActor in
            service.setNodeForTesting(nil)
            service.clearCache()
        }
        service.setNodeForTesting(node)
        service.setCachedStatusForTesting(node.status())
        service.setCachedChannelsForTesting(knownInboundSats.map { [.mock(inboundCapacityMsat: $0 * 1000)] })
        return service
    }

    func testAWithdrawalTheRailReceivesSkipsTheWaitForTheNode() {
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

    func testSendOpensAWithdrawalSparkReceivesWithoutTheNode() {
        let fixed = LnurlWithdrawData(
            uri: "lnurl", callback: "callback", k1: "k1", defaultDescription: "desc",
            minWithdrawable: 222_000, maxWithdrawable: 222_000, tag: "withdraw"
        )
        XCTAssertTrue(SendSheet.sparkReceivesWithdraw(route: .lnurlWithdrawConfirm, withdraw: fixed, isRailReady: true))
        XCTAssertTrue(SendSheet.sparkReceivesWithdraw(route: .lnurlWithdrawAmount, withdraw: fixed, isRailReady: true))
        // Without Spark the node still has to run to receive it
        XCTAssertFalse(SendSheet.sparkReceivesWithdraw(route: .lnurlWithdrawConfirm, withdraw: fixed, isRailReady: false))
        // A payment step left over with withdrawal data behind it keeps its own wait
        XCTAssertFalse(SendSheet.sparkReceivesWithdraw(route: .confirm, withdraw: fixed, isRailReady: true))
        XCTAssertFalse(SendSheet.sparkReceivesWithdraw(route: .lnurlWithdrawConfirm, withdraw: nil, isRailReady: true))
    }

    func testWhileTheNodeIsDownOnlyTheRailsCachedInvoiceIsKept() async throws {
        let railInvoice = try await Bitkit.LightningService.shared.receive(amountSats: 1000, description: "")
        let wallet = WalletViewModel()

        wallet.nodeLifecycleState = .starting
        XCTAssertTrue(wallet.canKeepInvoiceForNodeState(railInvoice.uppercased()))
        XCTAssertFalse(wallet.canKeepInvoiceForNodeState(Self.invoice))
        wallet.nodeLifecycleState = .running
        XCTAssertTrue(wallet.canKeepInvoiceForNodeState(Self.invoice))

        Bitkit.LightningService.shared.forgetRailAttempts()
        wallet.nodeLifecycleState = .starting
        XCTAssertFalse(wallet.canKeepInvoiceForNodeState(railInvoice), "A wiped rail's invoices are forgotten")
    }

    func testAnAmountUnderASatIsNeverInvoicedAsAmountless() {
        typealias Route = Bitkit.LightningService.ReceiveRoute
        XCTAssertEqual(Bitkit.LightningService.receiveRoute(amountMsats: 500, railTakes: true), Route.refused)
        XCTAssertEqual(Bitkit.LightningService.receiveRoute(amountMsats: 500, railTakes: false), Route.node)
        XCTAssertEqual(Bitkit.LightningService.receiveRoute(amountMsats: nil, railTakes: true), Route.rail(amountSats: nil))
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

        Bitkit.LightningService.shared.emitChannelFreeRailEvent(.paymentFailed(paymentId: hash, paymentHash: hash, reason: nil))
        release?.resume()
        _ = try await send.value
        rail.listError = NSError(domain: "spark", code: 1)
        rail.balanceSats = 0

        await assertReachesTheNode()
    }

    // MARK: - Restore

    /// Marks the wallet restored `offset` seconds after the fixture invoice was created. Its node has no payment to list,
    /// which it does before Spark is asked about an earlier one.
    private func restore(secondsAfterTheInvoice offset: Int) throws {
        let createdAt = try Int(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).secondsSinceEpoch())
        let service = Bitkit.LightningService.shared
        service.now = { Date(timeIntervalSince1970: TimeInterval(createdAt + offset)) }
        snapshotAppDefaults("channelCount", WalletViewModel.satsWithoutSparkKey, "lastSparkMove", "sparkMoveBeforeBalances")
        service.markSparkHistoryUnseeded()
        service.now = previousNow
        service.nodePayments = { [] }
    }

    /// Sets the clock two minutes past the fixture invoice's creation, while it can still be paid.
    private func pinTheClockWhileTheInvoiceIsValid() throws {
        let createdAt = try TimeInterval(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).secondsSinceEpoch())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: createdAt + 120) }
    }

    /// Spark can't list its sends and has no balance to pay the invoice, so the send goes to the node.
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

    func testSparksHistoryIsUnreadFromARestoreUntilItsFirstSyncedList() async throws {
        let service = Bitkit.LightningService.shared
        let supported = service.channelFreeRailSupported
        defer { service.channelFreeRailSupported = supported }
        service.channelFreeRailSupported = { true }
        var isUnread = await service.isSparkHistoryUnread()
        XCTAssertFalse(isUnread, "A wallet that was never restored")
        var mayLackPayments = await service.mayLackSparkPayments()
        XCTAssertFalse(mayLackPayments)

        try restore(secondsAfterTheInvoice: 60)
        rail.syncedAfter = { _ in false }
        await service.listRailSendsIfUnseeded()
        isUnread = await service.isSparkHistoryUnread()
        XCTAssertTrue(isUnread)
        service.channelFreeRailSupported = { false }
        isUnread = await service.isSparkHistoryUnread()
        XCTAssertFalse(isUnread, "A wallet without Spark")
        mayLackPayments = await service.mayLackSparkPayments()
        XCTAssertFalse(mayLackPayments)

        service.channelFreeRailSupported = { true }
        rail.syncedAfter = { _ in true }
        await service.listRailSendsIfUnseeded()
        isUnread = await service.isSparkHistoryUnread()
        XCTAssertFalse(isUnread)
        mayLackPayments = await service.mayLackSparkPayments()
        XCTAssertTrue(mayLackPayments, "Spark also reports a sync whose payment history failed")
    }

    func testAPreRestoreInvoiceSparksSyncedListLacksIsRefusedOverTheNodeUntilItExpires() async throws {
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
        await assertReachesTheNode()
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

    func testAPreRestoreInvoiceTheNodeMayStillBePayingIsRefusedAsPending() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let createdAt = TimeInterval(invoice.secondsSinceEpoch())
        let service = Bitkit.LightningService.shared
        try restore(secondsAfterTheInvoice: 60)
        service.nodePayments = { [Self.nodePayment(hash, status: .pending)] }
        service.now = { Date(timeIntervalSince1970: createdAt + 120) }
        rail.syncedAfter = { _ in true }
        await service.listRailSendsIfUnseeded()
        rail.balanceSats = 100_000

        // Spark's operators can't tell of the invoice. Its own list lacks it, then can't be read at all.
        for listError in [nil, NSError(domain: "spark", code: 1)] {
            rail.listError = listError
            do {
                _ = try await service.send(bolt11: Self.invoice)
                XCTFail("Expected the pending node payment to refuse the retry")
            } catch {
                XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)")
            }
        }
        XCTAssertNil(rail.sentBolt11)
    }

    /// Spark has no balance for it, so it goes to the node, which would refuse the repeat.
    func testAPreRestoreInvoiceTheNodeMayStillBePayingIsRefusedAsPendingOnItsWayToTheNode() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let service = Bitkit.LightningService.shared
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        rail.syncedAfter = { _ in true }
        await service.listRailSendsIfUnseeded()
        rail.balanceSats = 0
        rail.listError = NSError(domain: "spark", code: 1)
        await assertRefusedAsUnverifiedPreRestoreInvoice()

        for isListed in [true, false] {
            service.forgetLdkAttempts()
            service.nodePayments = { isListed ? [Self.nodePayment(hash, status: .pending)] : [] }
            if !isListed {
                try keepAnUnclearNodeSend(of: hash)
            }
            do {
                _ = try await service.send(bolt11: Self.invoice)
                XCTFail("Expected the node's payment to refuse the retry, listed: \(isListed)")
            } catch {
                XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "listed: \(isListed): \(error)")
            }
        }
        XCTAssertNil(rail.sentBolt11)
    }

    func testAPreRestoreInvoiceTheNodeAlreadyPaidReadsAsPaidInsteadOfRefused() async throws {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let hash = String(invoice.paymentHash())
        let createdAt = TimeInterval(invoice.secondsSinceEpoch())
        let paid = LDKNode.PaymentDetails(
            id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: Self.invoice),
            amountMsat: 20_000_000, feePaidMsat: 0, direction: .outbound, status: .succeeded, latestUpdateTimestamp: 0
        )
        let service = Bitkit.LightningService.shared
        let nodePayments = service.nodePayments
        defer { service.nodePayments = nodePayments }
        try restore(secondsAfterTheInvoice: 60)
        service.nodePayments = { [paid] }
        service.now = { Date(timeIntervalSince1970: createdAt + 120) }
        rail.syncedAfter = { _ in true }
        await service.listRailSendsIfUnseeded()
        rail.balanceSats = 100_000

        // Spark's list lacks the invoice, then Spark can't list at all: the node's paid row answers both.
        for listError in [nil, NSError(domain: "spark", code: 1)] {
            rail.listError = listError
            let sent = try await service.send(bolt11: Self.invoice)
            XCTAssertEqual(sent, hash)
            XCTAssertNil(rail.sentBolt11, "Spark paid an invoice the node already paid")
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

    func testAnInvoiceMadeBeforeARestoreIsRefusedOverTheNodeWhileSparkCanNeitherListNorAnswer() async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        leaveSparkUnsyncedAndEmpty()

        await assertRefusedAsUnverifiedPreRestoreInvoice()
    }

    func testAnInvoiceMadeAfterARestorePaysOverTheNodeWhileSparkIsUnsynced() async throws {
        try restore(secondsAfterTheInvoice: -60)
        try pinTheClockWhileTheInvoiceIsValid()
        leaveSparkUnsyncedAndEmpty()

        await assertReachesTheNode()
        XCTAssertEqual(rail.sendStatusFetches, 0, "An invoice made after the restore was held")
    }

    func testAWalletNeverRestoredIsNeverHeldWhileSparkIsUnsynced() async {
        leaveSparkUnsyncedAndEmpty()

        await assertReachesTheNode()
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
        await assertReachesTheNode()
    }

    func testAnInvoiceSparkListedAsPaidAfterARestoreStaysHeldOverTheNodeAfterARelaunch() async throws {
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
            XCTFail("A node send of an invoice Spark listed as paid went out after a relaunch")
        } catch {
            XCTAssertFalse("\(error)".contains("nodeNotSetup"), "Reached the node: \(error)")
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
    /// validity, so the operators decide. `sparkFunded` sends over Spark, otherwise the send goes to the node.
    private func holdForTheOperators(sparkFunded: Bool) async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        rail.syncedAfter = { _ in true }
        await Bitkit.LightningService.shared.listRailSendsIfUnseeded()
        rail.balanceSats = sparkFunded ? 100_000 : 0
    }

    private func assertOperatorsStatusRefusesBothRails(
        _ status: LDKNode.PaymentStatus,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for sparkFunded in [false, true] {
            try await holdForTheOperators(sparkFunded: sparkFunded)
            rail.sendStatus = .success(status)
            rail.sendStatusFetches = 0

            await assertRefusedAsUnverifiedPreRestoreInvoice(file: file, line: line)
            XCTAssertEqual(rail.sendStatusFetches, 1, "Spark funded: \(sparkFunded)", file: file, line: line)
            XCTAssertEqual(rail.sparkTransferChecks, 0, "A send the operators show needs no Spark address check", file: file, line: line)
        }
    }

    func testAPreRestoreInvoiceTheOperatorsShowCompletedIsRefusedOnBothRails() async throws {
        try await assertOperatorsStatusRefusesBothRails(.succeeded)
    }

    func testAPreRestoreInvoiceTheOperatorsShowPendingIsRefusedOnBothRails() async throws {
        try await assertOperatorsStatusRefusesBothRails(.pending)
    }

    func testAPreRestoreInvoiceRetriesOnBothRailsAfterItsSparkSendFailed() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        try await holdForTheOperators(sparkFunded: true)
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
        await assertReachesTheNode()
    }

    func testAPreRestoreInvoiceTheOperatorsShowNoSendOfPaysOverTheNode() async throws {
        try await holdForTheOperators(sparkFunded: false)
        rail.sendStatus = .success(nil)

        await assertReachesTheNode()
        XCTAssertEqual(rail.sendStatusFetches, 1)
        XCTAssertEqual(rail.sparkTransferChecks, 1)
    }

    func testAPreRestoreInvoiceTheOperatorsShowNoSendOfPaysOverSpark() async throws {
        try await holdForTheOperators(sparkFunded: true)
        rail.sendStatus = .success(nil)

        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sentBolt11, Self.invoice)
        XCTAssertEqual(rail.sendStatusFetches, 1)
        XCTAssertEqual(rail.sparkTransferChecks, 1)
    }

    func testAPreRestoreInvoiceTheOperatorsShowNoSendOfPaysOverTheNodeWhileSparkIsUnsynced() async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        leaveSparkUnsyncedAndEmpty()
        rail.sendStatus = .success(nil)

        await assertReachesTheNode()
        XCTAssertEqual(rail.sendStatusFetches, 1)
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

    func testAPreRestoreInvoiceSparkMayHavePaidByTransferIsRefusedOnBothRails() async throws {
        for sparkFunded in [false, true] {
            try await holdForTheOperators(sparkFunded: sparkFunded)
            // The operators can't see a direct Spark transfer to the invoice's Spark address.
            rail.sendStatus = .success(nil)
            rail.paysBySparkTransfer = .success(true)

            await assertRefusedAsUnverifiedPreRestoreInvoice()
        }
    }

    func testAPreRestoreInvoiceIsRefusedOnBothRailsWhenSparkCantAnswer() async throws {
        let failures: [(status: Result<LDKNode.PaymentStatus?, Error>, transfer: Result<Bool, Error>)] = [
            // Operators unreachable, an unknown status or an unparseable invoice.
            (.failure(NSError(domain: "spark operators", code: 1)), .success(false)),
            // No send shown, but the invoice can't be prepared to check its Spark address.
            (.success(nil), .failure(NSError(domain: "spark prepare", code: 1))),
        ]
        for (status, transfer) in failures {
            for sparkFunded in [false, true] {
                try await holdForTheOperators(sparkFunded: sparkFunded)
                rail.sendStatus = status
                rail.paysBySparkTransfer = transfer

                await assertRefusedAsUnverifiedPreRestoreInvoice()
            }
        }
    }

    func testAPreRestoreInvoiceIsRefusedWhenNoSparkRunsToAsk() async throws {
        try restore(secondsAfterTheInvoice: 60)
        try pinTheClockWhileTheInvoiceIsValid()
        Bitkit.LightningService.shared.channelFreeRail = nil

        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("A pre-restore invoice went to the node while Spark wasn't started")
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
        try await holdForTheOperators(sparkFunded: true)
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
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        defer { service.endLdkSend(paymentHash: hash) }

        // A node retry in flight when the refused send settles ends while Spark's list is read.
        await assertPendingOverACompetingSparkSend { [rail] in
            service.beginLdkSend(paymentHash: hash)
            rail?.onList = { service.endLdkSend(paymentHash: hash) }
        }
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
            XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)", file: file, line: line)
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

        rail.payments.append(
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil, timestamp: Self.sparkNow())
        )
        await assertReachesTheNode()
    }

    func testALateFailureOfAnEarlierAttemptKeepsARetryHeld() async throws {
        let hash = try await sendARetryAfterAFailedAttempt()

        // A failure Spark dates before the send is an earlier attempt's; one dated at the send is its own and ends it.
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .paymentFailed(paymentId: hash, paymentHash: hash, reason: nil),
            paymentCreatedAt: 100
        )
        await assertRefusedAsDuplicate()
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .paymentFailed(paymentId: hash, paymentHash: hash, reason: nil),
            paymentCreatedAt: Self.sparkNow()
        )
        await assertReachesTheNode()
    }

    func testASentRetrySparkNeverListsEndsPastItsInvoicesExpiry() async throws {
        _ = try await sendARetryAfterAFailedAttempt()
        await assertRefusedAsDuplicate()

        let expiresAt = try Self.invoiceExpiresAt()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt - 1) }
        await assertRefusedAsDuplicate()
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt) }
        await assertReachesTheNode()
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
        service.railSendExpired = { @MainActor [self] _ in
            Bitkit.LightningService.shared.railSendExpired = nil
            Bitkit.LightningService.shared.emitChannelFreeRailEvent(
                .paymentFailed(paymentId: hash, paymentHash: hash, reason: nil), paymentCreatedAt: Self.sparkNow()
            )
            Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: expiresAt + 5) }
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

    /// The retry's hold is dated past the failure before it, so only the attempts' numbers tell whose return Spark lists.
    func testOnlyItsOwnReturnEndsARetryFiveSecondsAfterAFailedAttempt() async throws {
        let paymentHash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        SparkSendAttempts.set(paymentHash: paymentHash, attempt: 0, amountSats: 1000, expiresAt: 4_000_000_000, now: 1)
        let ends = recordEnds(.failed)
        let (hash, _) = try await sendARetryFiveSecondsAfterAFailedAttempt()
        let service = Bitkit.LightningService.shared
        try simulateRelaunch()

        // The retry's own number was lost, so the return Spark shows for the latest one is the earlier attempt's.
        rail.returnedSends = [hash]
        await service.endExpiredRailSendUncertainties()
        XCTAssertNotNil(service.railSendHolds[hash], "the earlier attempt's return ended the retry")
        XCTAssertEqual(ends.rows, 0)

        rail.returnedNumbers[hash] = 1
        await service.endExpiredRailSendUncertainties()
        XCTAssertNil(service.railSendHolds[hash], "the retry's own return left it pending")
        XCTAssertEqual(ends.failures, [hash])
    }

    func testAFailureOfAnAttemptFiveSecondsBeforeARetryKeepsTheRetryHeld() async throws {
        let (hash, startedAt) = try await sendARetryFiveSecondsAfterAFailedAttempt()
        final class Failures: @unchecked Sendable { var count = 0 }
        let failures = Failures()
        Bitkit.LightningService.shared.setEventCallback { event in
            if case .paymentFailed = event {
                failures.count += 1
            }
        }

        // Spark lists only A's failure, then A's failure event arrives late.
        await assertRefusedAsDuplicate()
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .paymentFailed(paymentId: hash, paymentHash: hash, reason: nil),
            paymentCreatedAt: startedAt - 5
        )
        XCTAssertEqual(failures.count, 0, "A's failure reached B's screen")
        await assertRefusedAsDuplicate()
        XCTAssertTrue(Bitkit.LightningService.shared.isEarlierRailAttempt(paymentHash: hash, createdAt: startedAt - 5))

        // B's own failure ends it.
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .paymentFailed(paymentId: hash, paymentHash: hash, reason: nil),
            paymentCreatedAt: startedAt
        )
        await assertReachesTheNode()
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

    func testASendRefusedForAnotherThatWasReportedPaidReadsAsPaidWhileSparkStillListsAnEarlierFailure() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.balanceSats = 100_000
        // Another send of the invoice goes out after this one's checks and is reported paid.
        rail.beforeSubmit = { [rail] in
            service.recordRailAttempt(paymentHash: hash)
            service.emitChannelFreeRailEvent(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 0))
            rail?.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        }

        let paid = try await service.send(bolt11: Self.invoice)

        XCTAssertEqual(String(paid), hash)
        XCTAssertNil(rail.sentBolt11)
    }

    func testAnInvoiceReportedPaidIsNotSentOverSparkAgainWhileSparkStillListsAnEarlierFailure() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.balanceSats = 100_000
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        service.emitChannelFreeRailEvent(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 0))

        let paid = try await service.send(bolt11: Self.invoice)

        XCTAssertEqual(String(paid), hash)
        XCTAssertEqual(rail.sends, 0)
    }

    /// After a relaunch only the kept hash tells of it while Spark can't list its payments.
    func testAnInvoiceReportedPaidStaysKeptWhateverSparkStillTellsOfAnEarlierAttempt() async throws {
        let hash = Self.otherHash(7)
        let service = Bitkit.LightningService.shared
        let kept = { service.railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? [] }
        service.recordRailAttempt(paymentHash: hash)
        service.emitChannelFreeRailEvent(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 0))

        service.emitChannelFreeRailEvent(.paymentFailed(paymentId: hash, paymentHash: hash, reason: nil))
        XCTAssertTrue(kept().contains(hash), "released by its failure event")

        await SparkManager.releaseFailedSendHolds { [Self.sparkPayment(hash: hash, status: .failed)] }
        XCTAssertTrue(kept().contains(hash), "released by the list a sync reads")

        rail.balanceSats = 100_000
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        _ = try await service.send(bolt11: Self.invoice)
        XCTAssertTrue(kept().contains(hash), "released by the list another send reads")
    }

    /// The node could send it: a channel can pay it by now, or Spark no longer covers it.
    func testAnInvoiceReportedPaidIsNotSentOverAChannelWhileSparkStillListsAnEarlierFailure() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.balanceSats = 0
        rail.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
        service.emitChannelFreeRailEvent(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 0))

        let paid = try await service.send(bolt11: Self.invoice)

        XCTAssertEqual(String(paid), hash)
        XCTAssertEqual(rail.sends, 0)
    }

    func testASparkSendCheckedAgainBeforeARetryGoesOut() async throws {
        rail.balanceSats = 100_000
        rail.submissionChecks = 2

        _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)

        XCTAssertEqual(rail.sends, 1)
    }

    func testASparkSendIsNotTriedAgainOnceTheNodeListedTheInvoice() async throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let service = Bitkit.LightningService.shared
        rail.balanceSats = 100_000
        rail.submissionChecks = 2
        rail.beforeRetry = { service.recordLdkAttempt(paymentHash: hash) }

        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Expected no second try")
        } catch {}

        XCTAssertEqual(rail.sends, 0)
        XCTAssertNotNil(service.railSendHolds[hash], "The first try may have gone out")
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
            await MainActor.run {
                written.calls += 1
                written.attempt = SparkManager.expiredSendAttempt(
                    [Self.sparkPayment(hash: hash, status: .failed, timestamp: startedAt - 5)], paymentHash: hash
                ) { Bitkit.LightningService.shared.isEarlierRailAttempt(paymentHash: $0, createdAt: $1) }
            }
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
            if case .paymentFailed = event {
                failures.count += 1
            }
        }
        // The earlier attempt's failure arrives while the retry is in Spark's send call, before it is submitted.
        rail.beforeSubmit = {
            Bitkit.LightningService.shared.emitChannelFreeRailEvent(
                .paymentFailed(paymentId: hash, paymentHash: hash, reason: nil),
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
            XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)", file: file, line: line)
        }
        XCTAssertNil(rail.sentBolt11, file: file, line: line)
    }

    /// Tests run without a node, so a payment that gets past the duplicate check fails as no node set up.
    private func assertReachesTheNode(file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await Bitkit.LightningService.shared.send(bolt11: Self.invoice)
            XCTFail("Expected the send to reach the missing node", file: file, line: line)
        } catch {
            XCTAssertFalse(QuickPayPaymentCoordinator.isDuplicatePayment(error), "\(error)", file: file, line: line)
            XCTAssertTrue("\(error)".contains("nodeNotSetup"), "\(error)", file: file, line: line)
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

    func testTheSendSheetWaitsForTheChannelWhenSparkCanCoverOnlyTheAmountNotItsFee() {
        XCTAssertFalse(SendSheet.sparkCanPay(amountSats: 100_000, isReady: true, balanceSats: 100_000))
        XCTAssertTrue(SendSheet.sparkCanPay(amountSats: 99750, isReady: true, balanceSats: 100_000))
    }

    func testAPaykitPaymentSparkCanPayWaitsForTheNodeButForNoChannel() {
        for isNodeRunning in [false, true] {
            let waits = SendSheet.waitsForNode(
                isNodeRunning: isNodeRunning, isLightningPayment: true, hasAnyChannels: true, hasUsableChannels: false, sparkCanPay: true,
                isPaykitPayment: true
            )
            XCTAssertEqual(waits, !isNodeRunning)
        }
    }

    func testTheSendSheetLetsSparkPayWhileTheNodeIsDown() {
        let payable = SendSheet.sparkCanPay(amountSats: 99750, isReady: true, balanceSats: 100_000)
        XCTAssertFalse(
            SendSheet.waitsForNode(
                isNodeRunning: false, isLightningPayment: true, hasAnyChannels: true, hasUsableChannels: false, sparkCanPay: payable
            ),
            "A Lightning payment Spark can pay waited for the node to start"
        )
        XCTAssertFalse(SendSheet.waitsForNode(
            isNodeRunning: false, isLightningPayment: true, hasAnyChannels: false, hasUsableChannels: false, sparkCanPay: payable
        ))

        let unpayable = [
            SendSheet.sparkCanPay(amountSats: 99750, isReady: false, balanceSats: 100_000),
            SendSheet.sparkCanPay(amountSats: 100_000, isReady: true, balanceSats: 100_000),
            SendSheet.sparkCanPay(amountSats: 0, isReady: true, balanceSats: 100_000),
        ]
        for sparkCanPay in unpayable {
            XCTAssertTrue(SendSheet.waitsForNode(
                isNodeRunning: false, isLightningPayment: true, hasAnyChannels: true, hasUsableChannels: false, sparkCanPay: sparkCanPay
            ))
        }
        XCTAssertTrue(SendSheet.waitsForNode(
            isNodeRunning: false, isLightningPayment: false, hasAnyChannels: true, hasUsableChannels: false, sparkCanPay: payable
        ), "An on-chain payment went ahead without the node")
        XCTAssertTrue(SendSheet.waitsForNode(
            isNodeRunning: true, isLightningPayment: true, hasAnyChannels: true, hasUsableChannels: false, sparkCanPay: false
        ))
        XCTAssertFalse(SendSheet.waitsForNode(
            isNodeRunning: true, isLightningPayment: true, hasAnyChannels: true, hasUsableChannels: false, sparkCanPay: payable
        ))
    }

    func testTheSendSheetNeverWaitsForTheNodeBeforeARecipientIsDecoded() {
        for route in [SendRoute.options, .contact, .manual, .comingSoon] {
            XCTAssertTrue(SendSheet.isRecipientStep(route), "\(route)")
        }
        for route in [SendRoute.amount, .confirm, .quickpay, .lnurlPayAmount] {
            XCTAssertFalse(SendSheet.isRecipientStep(route), "\(route)")
        }
    }

    func testALateNodeStartLeavesASubmittedSendAlone() {
        XCTAssertTrue(SendSheet.isPastReview(.success(paymentId: "id")))
        XCTAssertTrue(SendSheet.isPastReview(.quickpay))
        XCTAssertFalse(SendSheet.isPastReview(.amount))
        XCTAssertFalse(SendSheet.isPastReview(.confirm))
        XCTAssertFalse(SendSheet.isPastSubmission(.quickpay, quickPayStarted: false))
        XCTAssertTrue(SendSheet.isPastSubmission(.quickpay, quickPayStarted: true))
        XCTAssertTrue(SendSheet.isPastSubmission(.success(paymentId: "id"), quickPayStarted: false))
        XCTAssertFalse(SendSheet.isPastSubmission(.confirm, quickPayStarted: false))
    }

    func testASendClosesForAnEarlierPaymentOnlyBeforeItSubmittedItsOwn() {
        let flow = SendPresentationState(initialRoute: .confirm)
        XCTAssertTrue(SendSheet.closesForEarlierPayment(flow, hasSubmitted: false))
        XCTAssertFalse(SendSheet.closesForEarlierPayment(flow, hasSubmitted: true))

        flow.isUsdtSubmitted = true
        XCTAssertFalse(SendSheet.closesForEarlierPayment(flow, hasSubmitted: false), "It shows how the USDT payment ends")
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
        func owns(isShowing: Bool, path: [SendRoute]) -> Bool {
            SendEnterManuallyView.continueOwnsVisit(
                isShowing: isShowing, pathAtContinue: [.manual], path: path, continuedRecipient: "a", recipient: "a"
            )
        }
        XCTAssertTrue(owns(isShowing: true, path: [.manual]))
        // Back, then Enter Manually again: an equal path, but a new visit
        XCTAssertFalse(owns(isShowing: false, path: [.manual]))
        XCTAssertFalse(owns(isShowing: true, path: []))
    }

    func testSavingsConfirmEstimatesFromStoredCoinsOnlyWhenTheyCoverTheAmount() {
        XCTAssertTrue(SendSheet.storedCoinsCover(hasSavingsHistory: true, hasSyncedOnchain: false, amountSats: 10000, storedBalanceSats: 50000))
        // A deposit that landed while the app was closed shows only after this run's sync
        XCTAssertFalse(SendSheet.storedCoinsCover(hasSavingsHistory: true, hasSyncedOnchain: false, amountSats: 60000, storedBalanceSats: 50000))
        XCTAssertTrue(SendSheet.storedCoinsCover(hasSavingsHistory: true, hasSyncedOnchain: true, amountSats: 60000, storedBalanceSats: 50000))
        XCTAssertFalse(SendSheet.storedCoinsCover(hasSavingsHistory: false, hasSyncedOnchain: false, amountSats: 10000, storedBalanceSats: 50000))
    }

    func testSavingsConfirmWaitsBehindTheOverlayUntilTheWalletsFirstSync() {
        XCTAssertTrue(SendSheet.waitsForSavingsSync(route: .confirm, paysFromSavings: true, hasSavingsHistory: false))
        XCTAssertFalse(SendSheet.waitsForSavingsSync(route: .confirm, paysFromSavings: true, hasSavingsHistory: true))
        XCTAssertFalse(SendSheet.waitsForSavingsSync(route: .confirm, paysFromSavings: false, hasSavingsHistory: false))
        XCTAssertFalse(SendSheet.waitsForSavingsSync(route: .amount, paysFromSavings: true, hasSavingsHistory: false))
        // An incoming request's Confirm picks its source itself, and may move it to Spark
        XCTAssertFalse(SendSheet.waitsForSavingsSync(route: .confirm, paysFromSavings: true, hasSavingsHistory: false, isContactPayment: true))
        // A funded hardware wallet can be chosen on Confirm before the software sync
        XCTAssertFalse(SendSheet.waitsForSavingsSync(route: .confirm, paysFromSavings: true, hasSavingsHistory: false, hasHardwareFunding: true))
        XCTAssertTrue(SendSheet.hardwareCovers(amountSats: 100_000, invoiceAmountSats: nil, hardwareFundingSats: 150_000))
        // A hardware balance short of the send is no way out, so the overlay and its timeout stay
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: 100_000, invoiceAmountSats: nil, hardwareFundingSats: 500))
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: nil, hardwareFundingSats: 500))
    }

    func testAContactPaymentWaitsForSavingsOnceConfirmHasRoutedIt() {
        let generation = UUID()
        let settled = SettledContactRoute(generation: generation, source: .onchain)
        // Confirm still picks the source, and may move it to Spark
        XCTAssertTrue(SendSheet.contactRoutePending(hasContactPayment: true, settled: nil, generation: generation, source: .onchain))
        XCTAssertTrue(SendSheet.contactRoutePending(
            hasContactPayment: true, settled: SettledContactRoute(generation: UUID(), source: .onchain), generation: generation, source: .onchain
        ))
        // Routed and left on Savings: the overlay and its timeout apply
        XCTAssertFalse(SendSheet.contactRoutePending(hasContactPayment: true, settled: settled, generation: generation, source: .onchain))
        XCTAssertFalse(SendSheet.contactRoutePending(hasContactPayment: false, settled: nil, generation: generation, source: .onchain))
    }

    func testASpendingSettlementDoesNotHoldASavingsSelection() {
        let generation = UUID()
        let spending = SettledContactRoute(generation: generation, source: .lightning)
        // Savings picked after Spark or a direct Lightning route stays on Confirm until its own route settles: a stored
        // balance can't vouch for Savings before the first sync, so From stays usable
        XCTAssertTrue(SendSheet.contactRoutePending(hasContactPayment: true, settled: spending, generation: generation, source: .onchain))
        XCTAssertFalse(SendSheet.contactRoutePending(hasContactPayment: true, settled: spending, generation: generation, source: .lightning))
    }

    func testOnlyAnIncomingRequestRoutedToAPayingSourceSettles() {
        XCTAssertTrue(SendConfirmationView.settlesContactRoute(hasRequest: true, outcome: .direct))
        XCTAssertTrue(SendConfirmationView.settlesContactRoute(hasRequest: true, outcome: .leg))
        // A refusal must stay mounted on Confirm, where its state keeps the swipe off
        XCTAssertFalse(SendConfirmationView.settlesContactRoute(hasRequest: true, outcome: .refused))
        XCTAssertFalse(SendConfirmationView.settlesContactRoute(hasRequest: true, outcome: .stale))
        XCTAssertFalse(SendConfirmationView.settlesContactRoute(hasRequest: false, outcome: .direct))
    }

    func testHardwareCoverReadsAFixedInvoiceBeforeConfirmSeedsTheAmount() {
        // Manual entry and the scanner reach Confirm before it seeds the amount from the invoice
        XCTAssertTrue(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: 30000, hardwareFundingSats: 60000))
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: nil, invoiceAmountSats: 80000, hardwareFundingSats: 60000))
        // An amount already entered wins over the invoice's
        XCTAssertFalse(SendSheet.hardwareCovers(amountSats: 80000, invoiceAmountSats: 30000, hardwareFundingSats: 60000))
    }

    func testAnUnfundableHardwarePreviewKeepsTheSavingsWait() {
        let probe = HardwareSendProbe(address: "bcrt1q", amountSats: 30000, hardwareFunding: 1, satsPerVByte: 1)
        // Pending or funded preview: the hardware wallet stays a way out
        XCTAssertTrue(SendSheet.hardwareFundsSend(probe: probe, unfundable: nil))
        // Two 15,060-sat coins clear the floor but can't fund 30,000 with two inputs: the wait and its timeout stay
        XCTAssertFalse(SendSheet.hardwareFundsSend(probe: probe, unfundable: probe))
        // A fee rate that loads later previews again behind the wait, so the overlay doesn't flash off
        let loadedRate = HardwareSendProbe(address: "bcrt1q", amountSats: 30000, hardwareFunding: 1, satsPerVByte: 4)
        XCTAssertFalse(SendSheet.hardwareFundsSend(probe: loadedRate, unfundable: probe))
        // A deposit, a wallet that finishes loading or a new amount is a new send, so the hardware wallet is a way out again while it's previewed
        let deposit = HardwareSendProbe(address: "bcrt1q", amountSats: 30000, hardwareFunding: 2, satsPerVByte: 1)
        XCTAssertTrue(SendSheet.hardwareFundsSend(probe: deposit, unfundable: probe))
        let other = HardwareSendProbe(address: "bcrt1q", amountSats: 29000, hardwareFunding: 1, satsPerVByte: 1)
        XCTAssertTrue(SendSheet.hardwareFundsSend(probe: other, unfundable: probe))
        // Below the floor there is nothing to preview
        XCTAssertFalse(SendSheet.hardwareFundsSend(probe: nil, unfundable: nil))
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
        // The node started during the decode with no channels and Spark short: Savings decides after its first sync
        XCTAssertTrue(SendSheet.holdsQuickPayForValidation(.waiting, route: .quickpay))
        XCTAssertFalse(SendSheet.holdsQuickPayForValidation(.ready, route: .quickpay))
        XCTAssertFalse(SendSheet.holdsQuickPayForValidation(.waiting, route: .amount))
    }

    func testAPushedQuickpayWaitsForAMissedValidation() {
        // The node started while the scan decoded: the validation run as QuickPay opens may switch to Savings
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

    func testAChannelTimeoutWhoseFallbackWaitsForSavingsShowsConnectionIssues() {
        // The on-chain fallback waits for the first Savings sync, which may never land while Electrum is unreachable.
        XCTAssertTrue(SendSheet.timeoutShowsConnectionIssues(fallback: .waiting))
        XCTAssertTrue(SendSheet.timeoutShowsConnectionIssues(fallback: nil))
        XCTAssertFalse(SendSheet.timeoutShowsConnectionIssues(fallback: .ready))
        // A unified invoice moved to Savings: its payable Lightning leg cannot hide the Savings wait
        XCTAssertTrue(SendSheet.timeoutShowsConnectionIssues(fallback: .ready, isWaitingForSavings: true))
        XCTAssertFalse(SendSheet.timeoutShowsConnectionIssues(fallback: .failed))
    }

    func testASavingsRefusalWaitsForTheFirstOnchainSync() {
        XCTAssertTrue(SendSheet.defersSavingsRefusal(invoiceAmount: 10000, onchainBalance: 0, hasSyncedOnchain: false))
        XCTAssertTrue(SendSheet.defersSavingsRefusal(invoiceAmount: 0, onchainBalance: 0, hasSyncedOnchain: false))
        XCTAssertFalse(SendSheet.defersSavingsRefusal(invoiceAmount: 10000, onchainBalance: 20000, hasSyncedOnchain: false))
        XCTAssertFalse(SendSheet.defersSavingsRefusal(invoiceAmount: 10000, onchainBalance: 0, hasSyncedOnchain: true))
    }

    func testManualEntryDoesNotRefuseOnSavingsStoredWhileTheNodeIsDown() {
        XCTAssertEqual(
            AppViewModel.manualEntrySavingsSats(storedSats: 0, hardwareSats: 0, hasSyncedSavings: false, isHardwareSend: false),
            Int.max
        )
        XCTAssertEqual(
            AppViewModel.manualEntrySavingsSats(storedSats: 0, hardwareSats: 500, hasSyncedSavings: true, isHardwareSend: false),
            500
        )
        XCTAssertEqual(
            AppViewModel.manualEntrySavingsSats(storedSats: 0, hardwareSats: 700, hasSyncedSavings: false, isHardwareSend: true),
            700
        )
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
        XCTAssertFalse(SendSheet.waitsForNode(
            isNodeRunning: true,
            isLightningPayment: SendSheet.isLightningPayment(
                hasLightningInvoice: true, hasLnurlPay: false, hasOnchainInvoice: true, paysFromSpending: false
            ),
            hasAnyChannels: true,
            hasUsableChannels: false,
            sparkCanPay: false
        ))
    }

    func testASpendingConfirmIsHeldWhileItsFallbackWaitsForTheFirstSavingsSync() {
        func holds(
            route: SendRoute = .confirm, awaits: Bool = true, hasSynced: Bool = false, sparkCanPay: Bool = false,
            channels: [ChannelDetails] = [], hardwareCovers: Bool = false
        ) -> Bool {
            SendSheet.holdsConfirmForSavingsFallback(
                route: route, fallbackAwaitsSavings: awaits, hasSynced: hasSynced, sparkCanPay: sparkCanPay,
                channelsCanPay: LightningService.channelsCover(amountSats: 10000, channels: channels), hardwareCovers: hardwareCovers
            )
        }
        XCTAssertTrue(holds())
        XCTAssertFalse(holds(awaits: false))
        XCTAssertFalse(holds(hasSynced: true), "The sync decides the fallback")
        XCTAssertFalse(holds(sparkCanPay: true), "Spark became able to pay it")
        // A small channel reconnects first, then one that makes the invoice payable while usable channels already existed
        let small = ChannelDetails.mock(isUsable: true, outboundCapacityMsat: 4_000_000)
        let second = ChannelDetails.mock(isUsable: true, outboundCapacityMsat: 7_000_000)
        let offline = ChannelDetails.mock(isUsable: false, outboundCapacityMsat: 7_000_000)
        XCTAssertTrue(holds(channels: [small]))
        XCTAssertTrue(holds(channels: [small, offline]), "An unusable channel can't pay")
        XCTAssertFalse(holds(channels: [small, second]), "Spending became able to pay it")
        XCTAssertFalse(holds(hardwareCovers: true), "Confirm's From offers the hardware wallet")
        XCTAssertFalse(holds(route: .amount), "Another amount can still be typed")
        // The hold is what keeps the timeout running, which then shows Connection issues
        XCTAssertTrue(SendSheet.timeoutShowsConnectionIssues(fallback: .waiting))
    }

    func testTheFirstSyncRechecksASpendingReviewTheChannelsNoLongerCover() {
        func lostCover(
            isUnified: Bool = true, paysFromSpending: Bool = true, channelsCanPay: Bool = false,
            sparkCanPay: Bool = false, hasSubmitted: Bool = false
        ) -> Bool {
            SendSheet.spendingReviewLostCover(
                isUnified: isUnified, paysFromSpending: paysFromSpending, channelsCanPay: channelsCanPay,
                sparkCanPay: sparkCanPay, hasSubmitted: hasSubmitted
            )
        }
        // However the review was opened (a released hold, a channel becoming usable, both channels before the timeout)
        XCTAssertTrue(lostCover(), "The channel that could pay went before the swipe")
        XCTAssertFalse(lostCover(channelsCanPay: true), "A review Spending still pays stays")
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
        // Both channels drop after the first sync validated Spending: the new wait times out into Savings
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

    func testAFundingSwitchKeepsTheTypedBitcoinAmount() {
        XCTAssertEqual(SendAmountView.draftToKeep(amountSats: 12345, usesUsdt: false), 12345)
        XCTAssertEqual(SendAmountView.draftToKeep(amountSats: 0, usesUsdt: false), 0)
        XCTAssertNil(SendAmountView.draftToKeep(amountSats: 12345, usesUsdt: true))
    }

    func testResettingTheSendDropsItsSavedDraft() {
        let wallet = WalletViewModel()
        wallet.sendAmountDraftGeneration = UUID()
        wallet.resetSendState(speed: .normal)
        XCTAssertNil(wallet.sendAmountDraftGeneration)
    }

    func testARetryRunsTheNodeStartValidationItSkipped() {
        // The node started while the first attempt was in flight, so its validation never ran
        XCTAssertTrue(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            isNodeRunning: true,
            hasValidated: false,
            isWaiting: false,
            sparkCanPay: false
        ))
        // Spark pays the retry itself
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            isNodeRunning: true,
            hasValidated: false,
            isWaiting: false,
            sparkCanPay: true
        ))
        // Already validated, or still waiting for the node, which validates when it is ready
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            isNodeRunning: true,
            hasValidated: true,
            isWaiting: false,
            sparkCanPay: false
        ))
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            isNodeRunning: false,
            hasValidated: false,
            isWaiting: true,
            sparkCanPay: false
        ))
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: true,
            isNodeRunning: true,
            hasValidated: false,
            isWaiting: true,
            sparkCanPay: false
        ))
        XCTAssertFalse(SendSheet.revalidatesRetry(
            hasScannedInvoice: false,
            isNodeRunning: true,
            hasValidated: false,
            isWaiting: false,
            sparkCanPay: false
        ))
    }

    func testAQuickPayThatWaitedForTheNodeStaysHeldUntilValidated() {
        XCTAssertTrue(SendSheet.holdsQuickPay(route: .quickpay, awaitsValidation: true, hasValidated: false, sparkCanPay: false))
        XCTAssertFalse(SendSheet.holdsQuickPay(route: .quickpay, awaitsValidation: true, hasValidated: true, sparkCanPay: false))
        // Opened with the node ready, QuickPay never waited and pays at once
        XCTAssertFalse(SendSheet.holdsQuickPay(route: .quickpay, awaitsValidation: false, hasValidated: false, sparkCanPay: false))
        XCTAssertFalse(SendSheet.holdsQuickPay(route: .amount, awaitsValidation: true, hasValidated: false, sparkCanPay: false))
        // Spark ready while the node still starts pays without it
        XCTAssertFalse(SendSheet.holdsQuickPay(route: .quickpay, awaitsValidation: true, hasValidated: false, sparkCanPay: true))
    }

    func testSparkTakesTheAmountOfAnAmountlessInvoiceOnly() {
        XCTAssertTrue(SendSheet.sparkTakesAmount(invoiceSats: 0, isReady: true, balanceSats: 100_000))
        XCTAssertFalse(SendSheet.sparkTakesAmount(invoiceSats: 1000, isReady: true, balanceSats: 100_000))
        XCTAssertFalse(SendSheet.sparkTakesAmount(invoiceSats: 0, isReady: false, balanceSats: 100_000))
        XCTAssertFalse(SendSheet.sparkTakesAmount(invoiceSats: 0, isReady: true, balanceSats: 0))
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
            if case .paymentFailed = event {
                failures += 1
            }
        }
        Bitkit.LightningService.shared.setEventCallback { wallet.notifyEventHandlers($0) }

        let wait = Task { try await wallet.waitForLightningPayment(hash: hash, timeoutSeconds: 5) }
        // The event must reach the watcher, so it is emitted only once the watch has started.
        var waited = 0
        while wallet.watchSendContinuations.isEmpty, waited < 500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        XCTAssertFalse(wallet.watchSendContinuations.isEmpty, "The send watch never started")
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(.paymentFailed(paymentId: hash, paymentHash: hash, reason: .unexpectedError))
        wallet.notifyEventHandlers(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: "pp", feePaidMsat: 2000))
        let settled = try await wait.value

        XCTAssertEqual(settled.paymentHash, hash)
        XCTAssertEqual(failures, 0, "No failure may reach the send screen")
        wallet.removeOnEvent(id: "failures")
    }

    func testTwoWaitsForOnePaymentEndEachOnItsOwn() async {
        let hash = "c3c3"
        let wallet = WalletViewModel()
        var (hasEnded, settledFee) = (false, UInt64?.none)
        // Its own time limit never ends it here.
        let long = Task { settledFee = try await wallet.waitForLightningPayment(hash: hash, timeoutSeconds: 3600).feePaidSats }
        await eventually("the long wait began") { wallet.watchSendContinuations.count == 1 }
        let short = Task {
            do {
                _ = try await wallet.waitForLightningPayment(hash: hash, timeoutSeconds: 0.3)
            } catch is Bitkit.PaymentTimeoutError {
                hasEnded = true
            }
        }
        defer {
            long.cancel()
            short.cancel()
        }

        await eventually("the short wait ends at its time limit") { hasEnded }
        XCTAssertEqual(wallet.watchSendContinuations.count, 1, "The long wait goes on")
        wallet.notifyEventHandlers(.paymentSuccessful(paymentId: "other", paymentHash: "other", paymentPreimage: nil, feePaidMsat: 1000))
        wallet.notifyEventHandlers(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: "pp", feePaidMsat: 2000))
        await eventually("the long wait ends with the payment") { settledFee != nil }

        XCTAssertEqual(settledFee, 2)
        XCTAssertTrue(wallet.watchSendContinuations.isEmpty)
    }

    func testChannelFailureDoesNotEndASparkRetryOfTheSameInvoice() async throws {
        let hash = "b2b2"
        Bitkit.LightningService.shared.noteAttempt(on: .channelFree, paymentHash: hash)
        let wallet = WalletViewModel()
        Bitkit.LightningService.shared.setEventCallback { wallet.notifyEventHandlers($0) }
        let staleLdkFailure = LDKNode.Event.paymentFailed(paymentId: hash, paymentHash: hash, reason: .retriesExhausted)

        XCTAssertTrue(Bitkit.LightningService.shared.isStaleFailure(staleLdkFailure, from: .ldk), "The node loop drops it")
        let wait = Task { try await wallet.waitForLightningPayment(hash: hash, timeoutSeconds: 5) }
        try await Task.sleep(nanoseconds: 200_000_000)
        Bitkit.LightningService.shared.emitChannelFreeRailEvent(
            .paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: "pp", feePaidMsat: 1000)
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
            _ = try await Bitkit.LightningService.shared.send(bolt11: "lnbcrt1rail", sats: 100, beforeSubmission: { throw Expired() })
            XCTFail("Expected the submission check to stop the payment")
        } catch {
            XCTAssertTrue(error is Expired)
            XCTAssertNil(rail.sentBolt11)
        }
    }

    func testQuickPayPrefersTheLiveAttemptAcrossRails() {
        let record = QuickPayLedgerRecord(amountCents: 100, dayKey: "2026-11-06", invoicePaymentHash: "cc", paymentId: "cc")
        let ldkFailed = QuickPayReconcileRow(paymentId: "cc", invoicePaymentHash: "cc", isOutboundBolt11: true, status: .failed)
        let sparkPaid = QuickPayReconcileRow(railPayment: Bitkit.ChannelFreeRailPayment(
            paymentHash: "cc", direction: .outbound, status: .succeeded, preimage: nil
        ))

        XCTAssertEqual(QuickPaySpendStore.ledgerMatch(record: record, rows: [ldkFailed, sparkPaid])?.status, .succeeded)
    }

    func testAPaykitEndpointsSideIsJudgedOnlyWithTheNodeRunningAndSparkReady() {
        let judge = Bitkit.LightningService.paykitEndpointGoesToRail
        XCTAssertNil(judge(true, false, 50000), "LDK started before Spark keeps a valid Spark invoice")
        XCTAssertEqual(judge(true, false, 1_000_000), false, "Channels this large take it with Spark down")
        XCTAssertNil(judge(false, true, nil), "Before the node runs nothing is judged")
        XCTAssertEqual(judge(true, true, 50000), true)
        XCTAssertEqual(judge(true, true, 1_000_000), false)
    }

    func testAmountlessPaykitEndpointGoesToSparkBelowAMillionInbound() {
        XCTAssertTrue(Bitkit.LightningService.receivesOnRail(amountSats: nil, readyInboundSats: 50000, isPaykitEndpoint: true))
        XCTAssertTrue(Bitkit.LightningService.receivesOnRail(amountSats: nil, readyInboundSats: 999_999, isPaykitEndpoint: true))
        XCTAssertFalse(Bitkit.LightningService.receivesOnRail(amountSats: nil, readyInboundSats: 1_000_000, isPaykitEndpoint: true))
        XCTAssertTrue(Bitkit.LightningService.receivesOnRail(amountSats: nil, readyInboundSats: nil, isPaykitEndpoint: true))
    }

    func testPlainReceiveKeepsTheChannelWhileItHasInbound() {
        XCTAssertFalse(Bitkit.LightningService.receivesOnRail(amountSats: nil, readyInboundSats: 50000, isPaykitEndpoint: false))
        XCTAssertTrue(Bitkit.LightningService.receivesOnRail(amountSats: nil, readyInboundSats: 0, isPaykitEndpoint: false))
        XCTAssertTrue(Bitkit.LightningService.receivesOnRail(amountSats: nil, readyInboundSats: nil, isPaykitEndpoint: false))
        XCTAssertFalse(Bitkit.LightningService.receivesOnRail(amountSats: 40000, readyInboundSats: 50000, isPaykitEndpoint: false))
        XCTAssertTrue(Bitkit.LightningService.receivesOnRail(amountSats: 60000, readyInboundSats: 50000, isPaykitEndpoint: true))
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

/// Saves nothing more once `writesLeft` are used up, as an app that stopped.
private final class StoppingDefaults: UserDefaults {
    var writesLeft = 0

    override func set(_ value: Any?, forKey defaultName: String) {
        guard writesLeft > 0 else { return }
        writesLeft -= 1
        super.set(value, forKey: defaultName)
    }
}

/// A running node whose channel holds `inboundSats`, connected from read `connectsAtRead` on, and that makes `invoice`.
private final class ReceivingNode: LDKNode.Node, @unchecked Sendable {
    private let inboundMsats: UInt64
    private let connectsAtRead: Int
    private let invoice: String
    private let reads = OSAllocatedUnfairLock(initialState: 0)
    private let invoiced = OSAllocatedUnfairLock(initialState: [UInt64]())
    var channelReads: Int {
        reads.withLock { $0 }
    }

    /// The amounts its invoices were asked for.
    var invoicedMsats: [UInt64] {
        invoiced.withLock { $0 }
    }

    convenience init(inboundSats: UInt64, connectsAtRead: Int = 1, invoice: String) {
        self.init(inboundMsats: inboundSats * 1000, connectsAtRead: connectsAtRead, invoice: invoice)
    }

    init(inboundMsats: UInt64, connectsAtRead: Int = 1, invoice: String) {
        (self.inboundMsats, self.connectsAtRead, self.invoice) = (inboundMsats, connectsAtRead, invoice)
        super.init(noPointer: NoPointer())
    }

    @available(*, unavailable)
    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("init(unsafeFromRawPointer:) has not been implemented")
    }

    override func nodeId() -> String {
        "02"
    }

    override func status() -> LDKNode.NodeStatus {
        LDKNode.NodeStatus(
            isRunning: true, currentBestBlock: LDKNode.BestBlock(blockHash: String(repeating: "0", count: 64), height: 0),
            latestLightningWalletSyncTimestamp: nil, latestOnchainWalletSyncTimestamp: nil, latestFeeRateCacheUpdateTimestamp: nil,
            latestRgsSnapshotTimestamp: nil, latestPathfindingScoresSyncTimestamp: nil, latestNodeAnnouncementBroadcastTimestamp: nil,
            latestChannelMonitorArchivalHeight: nil
        )
    }

    override func listBalances() -> LDKNode.BalanceDetails {
        LDKNode.BalanceDetails(
            totalOnchainBalanceSats: 0, spendableOnchainBalanceSats: 0, totalAnchorChannelsReserveSats: 0,
            totalLightningBalanceSats: 50000, lightningBalances: [], pendingBalancesFromChannelClosures: []
        )
    }

    override func getBalanceForAddressType(addressType _: LDKNode.AddressType) throws -> LDKNode.AddressTypeBalance {
        LDKNode.AddressTypeBalance(totalSats: 0, spendableSats: 0)
    }

    override func listPeers() -> [LDKNode.PeerDetails] {
        []
    }

    override func listChannels() -> [LDKNode.ChannelDetails] {
        let read = reads.withLock {
            $0 += 1
            return $0
        }
        return [.mock(isUsable: read >= connectsAtRead, inboundCapacityMsat: inboundMsats)]
    }

    override func bolt11Payment() -> LDKNode.Bolt11Payment {
        InvoiceMaker(invoice: invoice, invoiced: invoiced)
    }
}

private final class InvoiceMaker: LDKNode.Bolt11Payment, @unchecked Sendable {
    private let invoice: String
    private let invoiced: OSAllocatedUnfairLock<[UInt64]>

    init(invoice: String, invoiced: OSAllocatedUnfairLock<[UInt64]>) {
        (self.invoice, self.invoiced) = (invoice, invoiced)
        super.init(noPointer: NoPointer())
    }

    @available(*, unavailable)
    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("init(unsafeFromRawPointer:) has not been implemented")
    }

    override func receive(
        amountMsat: UInt64, description _: LDKNode.Bolt11InvoiceDescription, expirySecs _: UInt32
    ) throws -> LDKNode.Bolt11Invoice {
        invoiced.withLock { $0.append(amountMsat) }
        return try LDKNode.Bolt11Invoice.fromStr(invoiceStr: invoice)
    }
}

private final class FakeRail: Bitkit.ChannelFreeLightningRail {
    var isReady = true
    nonisolated var readySendableSats: UInt64? {
        MainActor.assumeIsolated { isReady ? Bitkit.ChannelFreeRailFees.sendableSats(balanceSats: balanceSats) : nil }
    }

    var balanceSats: UInt64 = 9572
    var payments: [Bitkit.ChannelFreeRailPayment] = []
    var routingFeeSats: UInt64 = 0
    var quoteError: Error?
    var quotes = 0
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
    /// Runs before each check that follows the first.
    var beforeRetry: (() -> Void)?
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
    /// The payment hashes sent under a derived key.
    var keyedSends: Set<String> = []
    /// The payment hashes whose latest send Spark lists as returned to the wallet.
    var returnedSends: Set<String> = []
    /// The number of each invoice's latest attempt Spark knows, its first when absent.
    var returnedNumbers: [String: Int] = [:]
    /// Runs while Spark's list is read for a returned send.
    var onReturnedRead: (() -> Void)?

    func latestSendNumber(paymentHash: String) -> Int {
        SparkSendAttempts.latestNumber(paymentHash: paymentHash)
    }

    func hasKeyedSend(paymentHash: String) -> Bool {
        keyedSends.contains(paymentHash.lowercased())
    }

    func hasReturnedSend(paymentHash: String, after previousNumber: Int) async -> Bool {
        onReturnedRead?()
        let hash = paymentHash.lowercased()
        return returnedSends.contains(hash) && returnedNumbers[hash] ?? 0 > previousNumber
    }

    func receive(amountSats: UInt64?, description: String, expirySecs: UInt32) async throws -> String {
        "lnbcrt1fake"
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
        let feeSats = try await estimateRoutingFees(bolt11: bolt11, amountSats: sats)
        try Bitkit.SparkManager.checkSendFee(feeSats, maxFeeSats: maxFeeSats)
        try await recheckBeforeSubmission()
        beforeSubmit?()
        for check in 0 ..< submissionChecks {
            if check > 0 {
                beforeRetry?()
            }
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
        quotes += 1
        if let quoteError {
            throw Bitkit.ChannelFreeRailSendRefused(reason: "quote", underlying: quoteError, isFailedQuote: true)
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
