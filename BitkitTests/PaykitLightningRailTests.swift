@testable import Bitkit
import BitkitCore
import Combine
import CryptoKit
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
    /// Made in the test that uses it, as one made before another test signed out counts as of an identity that left.
    private lazy var context = ContactPaymentContext(publicKey: "contact", destinations: [])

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
        rails = PaykitLivePaymentRails(plans: plans, hasPaidActivity: { _ in false }, isNodeOn: { true })
        store = PaykitMemoryJournalStore()
    }

    override func tearDown() async throws {
        restore()
        await hideToasts()
        try await super.tearDown()
    }

    /// A balance update stores the limit, and can still run when an automatic payment passed its first look.
    func testWhatLightningCanSendNowCountsBeforeABalanceUpdateStoresIt() throws {
        let service = Bitkit.LightningService.shared
        let status = service.status
        defer {
            service.setCachedStatusForTesting(status)
            service.setCachedChannelsForTesting(nil)
        }
        service.setCachedStatusForTesting(NodeStatus(
            isRunning: true, currentBestBlock: BestBlock(blockHash: String(repeating: "0", count: 64), height: 1),
            latestLightningWalletSyncTimestamp: nil, latestOnchainWalletSyncTimestamp: nil, latestFeeRateCacheUpdateTimestamp: nil,
            latestRgsSnapshotTimestamp: nil, latestPathfindingScoresSyncTimestamp: nil, latestNodeAnnouncementBroadcastTimestamp: nil,
            latestChannelMonitorArchivalHeight: nil
        ))
        let balances = try makeIsolatedDefaults()
        balances.set(20, forKey: PaykitLivePaymentRails.lightningSendableKey)
        let rails = PaykitLivePaymentRails(balances: balances, plans: plans, hasPaidActivity: { _ in false }, isNodeOn: { true })
        let stoppedRails = PaykitLivePaymentRails(balances: balances, plans: plans, hasPaidActivity: { _ in false }, isNodeOn: { false })

        spark.isReady = false
        service.setCachedChannelsForTesting([channel(sats: 5000, isUsable: true), channel(sats: 9000, isUsable: false)])
        XCTAssertTrue(PaykitAutomaticPayments.canPayNow(3000))
        XCTAssertEqual(rails.spendableSats().lightning, 5000, "A channel became usable")
        XCTAssertEqual(stoppedRails.spendableSats().lightning, 20, "A stopped node leaves its last channels")

        service.setCachedChannelsForTesting([])
        (spark.isReady, spark.balanceSats) = (true, 9978)
        XCTAssertTrue(PaykitAutomaticPayments.canPayNow(3000))
        XCTAssertEqual(rails.spendableSats().lightning, spark.readySendableSats, "Spark became ready")

        balances.set(20000, forKey: PaykitLivePaymentRails.lightningSendableKey)
        XCTAssertEqual(rails.spendableSats().lightning, 20000, "Nothing counts for less than before")
    }

    private func channel(sats: UInt64, isUsable: Bool) -> LDKNode.ChannelDetails {
        LDKNode.ChannelDetails(
            channelId: "\(sats)", counterpartyNodeId: "02", fundingTxo: nil, shortChannelId: nil, outboundScidAlias: nil,
            inboundScidAlias: nil, channelValueSats: 100_000, unspendablePunishmentReserve: nil, userChannelId: "\(sats)",
            feerateSatPer1000Weight: 253, outboundCapacityMsat: sats * 1000, inboundCapacityMsat: 0, confirmationsRequired: nil,
            confirmations: nil, isOutbound: true, isChannelReady: true, isUsable: isUsable, isAnnounced: false, cltvExpiryDelta: nil,
            counterpartyUnspendablePunishmentReserve: 0, counterpartyOutboundHtlcMinimumMsat: nil,
            counterpartyOutboundHtlcMaximumMsat: nil, counterpartyForwardingInfoFeeBaseMsat: nil,
            counterpartyForwardingInfoFeeProportionalMillionths: nil, counterpartyForwardingInfoCltvExpiryDelta: nil,
            nextOutboundHtlcLimitMsat: sats * 1000, nextOutboundHtlcMinimumMsat: 0, forceCloseSpendDelay: nil,
            inboundHtlcMinimumMsat: 0, inboundHtlcMaximumMsat: nil,
            config: ChannelConfig(
                forwardingFeeProportionalMillionths: 0, forwardingFeeBaseMsat: 0, cltvExpiryDelta: 0,
                maxDustHtlcExposure: .fixedLimit(limitMsat: 0), forceCloseAvoidanceMaxFeeSatoshis: 0, acceptUnderpayingHtlcs: false
            ),
            claimableOnCloseSats: nil
        )
    }

    func testPostedNoticeRechecksWhenUsableChannelGainsFundsOrBecomesReady() {
        let before = [channel(sats: 1500, isUsable: true)]
        let after = [channel(sats: 3000, isUsable: true)]
        let offline = [channel(sats: 3000, isUsable: false)]
        XCTAssertTrue(Bitkit.LightningService.noticeCapacityImproved(from: before, to: after))
        XCTAssertTrue(Bitkit.LightningService.noticeCapacityImproved(from: offline, to: after))
        XCTAssertFalse(Bitkit.LightningService.noticeCapacityImproved(from: before, to: offline))
        XCTAssertFalse(Bitkit.LightningService.noticeCapacityImproved(from: after, to: after))
        XCTAssertFalse(Bitkit.LightningService.noticeCapacityImproved(from: after, to: before))
    }

    func testNoticeNeedsLiveChannelCapacityAfterReceivingOrSpending() {
        let before = [channel(sats: 1500, isUsable: true)]
        let after = [channel(sats: 3000, isUsable: true)]
        XCTAssertFalse(Bitkit.LightningService.noticeCapacityMatches(cached: nil, live: []))
        XCTAssertFalse(Bitkit.LightningService.noticeCapacityMatches(cached: before, live: after))
        XCTAssertFalse(Bitkit.LightningService.noticeCapacityMatches(cached: after, live: before))
        XCTAssertFalse(Bitkit.LightningService.noticeCapacityMatches(cached: before, live: [channel(sats: 1500, isUsable: false)]))
        XCTAssertTrue(Bitkit.LightningService.noticeCapacityMatches(cached: after, live: after))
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

    func testAnInvoiceAPaymentInDoubtMayStillPayIsLeftToThatPayment() async throws {
        let tags = MemoryPaymentTags()
        rails = PaykitLivePaymentRails(plans: plans, paymentTags: tags.seam, isNodeOn: { true })
        let service = Bitkit.LightningService.shared
        let now = try payableDate
        service.now = { now }
        // The user paid the invoice in Send, which kept its tags, and Spark never answered.
        _ = tags.seam.save(["Rent"], invoiceHash)
        spark.hasKeyedSends = true
        spark.errorAfterSubmission = URLError(.networkConnectionLost)
        _ = try? await service.send(bolt11: Self.invoice)
        spark.errorAfterSubmission = nil

        let method = method()
        let outcome = try await plans.during(plan) { try await method.pay(payment: payment) }

        XCTAssertEqual(outcome, .failed, "This attempt sent nothing, whatever becomes of the payment in doubt")
        XCTAssertEqual(spark.sends, 0)
        XCTAssertEqual(tags.saved, [invoiceHash: ["Rent"]])
        XCTAssertNotNil(service.railSendHolds[invoiceHash.lowercased()])

        _ = try await service.send(bolt11: Self.invoice)
        XCTAssertEqual(spark.sends, 1, "The payment in doubt can still be retried")
    }

    func testASendSparkNeverAnsweredFailsOnlyWithItsOwnFailure() async throws {
        let now = try payableDate
        Bitkit.LightningService.shared.now = { now }
        func failed(after seconds: TimeInterval) -> Bitkit.ChannelFreeRailPayment {
            Bitkit.ChannelFreeRailPayment(
                paymentHash: invoiceHash, direction: .outbound, status: .failed, preimage: nil,
                timestamp: UInt64(now.addingTimeInterval(seconds).timeIntervalSince1970)
            )
        }
        func hasFailed() async -> Bool {
            guard let attempt = store.saved.first else { return false }
            return await rails.isLightningSendOver(attempt)
        }
        spark.errorAfterSubmission = URLError(.networkConnectionLost)
        _ = try? await plans.during(plan) { try await method().pay(payment: payment) }

        let unlisted = await hasFailed()
        XCTAssertFalse(unlisted)
        spark.payments = [failed(after: -600)]
        let earlierOnly = await hasFailed()
        XCTAssertFalse(earlierOnly, "Spark lists only the failure of an earlier send")
        spark.payments.append(failed(after: 1))
        let own = await hasFailed()
        XCTAssertTrue(own)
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

    func testAPaykitPaymentInDoubtStaysOpenOnASendScreenAndInItsJournalUntilSparkEndsIt() async throws {
        let service = Bitkit.LightningService.shared
        let now = try payableDate
        service.now = { now }
        listNodePayment(nil)
        spark.errorAfterSubmission = URLError(.networkConnectionLost)
        // Paid again, a send under its earlier key goes out once more; without one it is refused as a duplicate.
        for hasKeyedSends in [false, true] {
            service.forgetRailAttempts()
            spark.payments = []
            spark.hasKeyedSends = hasKeyedSends
            store = PaykitMemoryJournalStore()
            let method = method()
            _ = try? await plans.during(plan) { try await method.pay(payment: payment) }

            let shown = await pendingOnASendScreen()
            let open = try await method.payment(attemptId: "attempt-1")

            XCTAssertEqual(shown, [invoiceHash], "keyed: \(hasKeyedSends)")
            XCTAssertEqual(open, .pending, "keyed: \(hasKeyedSends)")
            XCTAssertEqual(store.saved.first?.state, .submitting, "keyed: \(hasKeyedSends)")

            spark.payments = [failedOnSpark(at: now)]
            let ended = try await method.payment(attemptId: "attempt-1")
            let unsettled = await service.unsettledRailSend(bolt11: Self.invoice)

            XCTAssertEqual(ended, .failed, "keyed: \(hasKeyedSends)")
            XCTAssertNil(unsettled, "Both read Spark's failure as the end, keyed: \(hasKeyedSends)")
        }
    }

    func testAPaykitPaymentSparkReturnedEndsInItsJournalWhileItsInvoiceIsValid() async throws {
        let service = Bitkit.LightningService.shared
        defer { service.clearEventCallback() }
        let now = try payableDate
        service.now = { now }
        service.railSendExpired = { _ in .failed }
        listNodePayment(nil)
        spark.syncedAt = UInt64(now.timeIntervalSince1970)
        spark.hasKeyedSends = true
        spark.errorAfterSubmission = URLError(.networkConnectionLost)
        let method = method()
        _ = try? await plans.during(plan) { try await method.pay(payment: payment) }

        let open = try await method.payment(attemptId: "attempt-1")
        XCTAssertEqual(open, .pending)

        await service.endExpiredRailSendUncertainties()
        let unreturned = try await method.payment(attemptId: "attempt-1")
        XCTAssertEqual(unreturned, .pending)

        spark.hasReturnedSends = true
        let held = try await method.payment(attemptId: "attempt-1")
        XCTAssertEqual(held, .pending, "Its send is still held")

        await service.endExpiredRailSendUncertainties()
        let ended = try await method.payment(attemptId: "attempt-1")
        XCTAssertEqual(ended, .failed)
        XCTAssertEqual(spark.sends, 0, "Ending a payment never sends it again")
    }

    func testAnAttemptSparkReturnedBeforeAPaymentBeganNeverEndsIt() async throws {
        listNodePayment(nil)
        spark.syncedAt = try UInt64(payableDate.timeIntervalSince1970)
        spark.hasReturnedSends = true
        let states: [(numberBefore: Int?, expected: MethodOutcome)] = [(nil, .pending), (0, .pending), (-1, .failed)]
        for (numberBefore, expected) in states {
            var attempt = admitted(on: .spark)
            attempt.sparkNumberBefore = numberBefore
            store = PaykitMemoryJournalStore([attempt])

            let outcome = try await method().payment(attemptId: "attempt-1")

            XCTAssertEqual(outcome, expected, "number before \(String(describing: numberBefore))")
        }
    }

    func testAPaymentPendingOnASendScreenOutlastsAPaykitAttemptOfItsInvoice() async throws {
        let now = try payableDate
        Bitkit.LightningService.shared.now = { now }
        listNodePayment(nil)
        spark.errorAfterSubmission = URLError(.networkConnectionLost)
        let app = AppViewModel()
        let shown = await pendingOnASendScreen()
        XCTAssertEqual(shown, [invoiceHash])
        app.addPendingPaymentHash(invoiceHash)

        let outcome = try await plans.during(plan) { try await method().pay(payment: payment) }
        let isTold = app.tellsEnd(ofAttempt: "attempt-1", isPaid: false)

        XCTAssertEqual(outcome, .failed, "This attempt sent nothing")
        XCTAssertFalse(isTold)
        XCTAssertNil(app.sendSheetPendingResolutions[invoiceHash], "Its failure isn't the pending payment's")
        let stillShown = await pendingOnASendScreen()
        XCTAssertEqual(stillShown, [invoiceHash])
    }

    func testAPaykitPaymentASendScreenCompletedIsNotFailedByAnEarlierListing() async throws {
        let now = try payableDate
        Bitkit.LightningService.shared.now = { now }
        listNodePayment(nil)
        spark.errorAfterSubmission = URLError(.networkConnectionLost)
        let method = method()
        _ = try? await plans.during(plan) { try await method.pay(payment: payment) }
        // While this lookup reads a listing from before the send screen paid again, another one saves that payment.
        let (journal, preimage) = (PaykitMethodJournal(store: store), String(repeating: "11", count: 32))
        spark.payments = [failedOnSpark(at: now)]
        spark.whileListing = {
            _ = try? journal.update("attempt-1") {
                $0.preimage = preimage
                $0.state = .paid
            }
        }

        let outcome = try await method.payment(attemptId: "attempt-1")

        XCTAssertEqual(outcome, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: nil))
        XCTAssertEqual(store.saved.first?.state, .paid)
        XCTAssertNil(store.saved.first?.failureReason)
    }

    func testASendIsAdmittedOnceAndNamesTheRailItWentOutOn() async throws {
        let admissions = OSAllocatedUnfairLock(initialState: [PaykitLightningRail]())

        try await rails.payLightning(
            bolt11: Self.invoice,
            amountMsats: Self.sats * 1000,
            maxFeeMsats: nil,
            attemptId: "attempt-1",
            tags: [], sparkOnly: false
        ) { rail in
            admissions.withLock { $0.append(rail) }
        }

        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(admissions.withLock { $0 }, [.spark])
    }

    /// The failure the node lists since can be another send's.
    func testAnUnclearNodeSendIsNotOverUntilTheNodeListsIt() async throws {
        let now = try payableDate
        let service = Bitkit.LightningService.shared
        service.now = { now }
        service.nodeSend = { _, _, _ in throw NodeError.PersistenceFailed(message: "io") }
        defer { service.nodeSend = nil }
        spark.balanceSats = 0
        listNodePayment(nil)
        _ = try? await service.send(bolt11: Self.invoice)

        listNodePayment(.failed, changedAt: 20)
        let isUnclearOver = await rails.isLightningSendOver(admitted(on: .ldk))
        XCTAssertFalse(isUnclearOver)

        listNodePayment(.pending, changedAt: 25)
        await service.listNodePaymentsKeepingAttempts()
        listNodePayment(.failed, changedAt: 30)
        let isOver = await rails.isLightningSendOver(admitted(on: .ldk))
        XCTAssertTrue(isOver)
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

        let recordTimes = [[nodePayment(.failed, changedAt: 20)], [], nil].map {
            PaykitLivePaymentRails.nodeRecordMs(in: $0, paymentHash: invoiceHash)
        }
        XCTAssertEqual(recordTimes, [20000, 0, nil], "Changed at 20 s, no record, and a node that can't be read")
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
            }, isNodeOn: { true })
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

    func testAPaymentToldAsPaidIsNotFailedByAnEarlierAttemptsFailure() async throws {
        let service = Bitkit.LightningService.shared
        defer { service.clearEventCallback() }
        // A hash whose preimage is known, so the listed payment can prove it.
        let preimage = String(repeating: "11", count: 32)
        let hash = PaykitTestHex.string(Data(SHA256.hash(data: Data(repeating: 0x11, count: 32))))
        var attempt = admitted(on: .spark)
        attempt.paymentHash = hash
        store = PaykitMemoryJournalStore([attempt])
        listNodePayment(nil)
        func listed(_ status: PaymentStatus, _ preimage: String?) -> Bitkit.ChannelFreeRailPayment {
            Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: status, preimage: preimage)
        }
        func toldPaid(_ hash: String) {
            service.emitChannelFreeRailEvent(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 0))
        }
        spark.payments = [listed(.failed, nil)]

        toldPaid(hash)
        let stale = try await method().payment(attemptId: "attempt-1")
        spark.payments.append(listed(.succeeded, preimage))
        let current = try await method().payment(attemptId: "attempt-1")

        XCTAssertEqual(stale, .pending, "The list still showed only the earlier failure")
        XCTAssertEqual(current, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: nil))

        listNodePayment(.failed, changedAt: 20)
        let overBefore = await rails.isLightningSendOver(admitted(on: .ldk))
        toldPaid(invoiceHash)
        let overOnceTold = await rails.isLightningSendOver(admitted(on: .ldk))
        XCTAssertTrue(overBefore)
        XCTAssertFalse(overOnceTold, "Over the node too")
    }

    func testAnInvoiceWithoutAnAmountIsPaidTheSatsTheAmountRoundsUpTo() async throws {
        let invoice =
            "lnbcrt1p4d5kcvpp5ldcnltt7re50tv7a7jjxv0nzh9xl3e3ktuxqzf09nh2tgxdqdnmssp5xzj6kuaug34a3aqgdvnqge85vdhy9rmsvxnq8s5wpct0u2fxe49shp5plegz60wa3rk9cxru5wtzfdxq32hh50rga6aa6eeh2gl6q0z9g8qxqrrsscqpj9qyysgqt6m4mumhw8emmnw9rcrfhazxk9pewm30yyhhf9ynzl039jwt5xfn4u3n79m6z77pteygwqs57qljk26ztlm27jr5644zfm8spp3yvvqqedvrtd"

        _ = try await rails
            .payLightning(bolt11: invoice, amountMsats: 20001, maxFeeMsats: nil, attemptId: "attempt-1", tags: [], sparkOnly: false) { _ in }

        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(spark.sentSats, 21)
    }

    func testAPaymentsTagsAreKeptUnlessItSentNothing() async throws {
        let tags = MemoryPaymentTags()
        let rails = PaykitLivePaymentRails(plans: plans, paymentTags: tags.seam, isNodeOn: { true })
        func pay(tags: [String] = ["Rent"]) async throws {
            try await rails.payLightning(
                bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: nil, attemptId: "attempt-1", tags: tags, sparkOnly: false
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

    func testAPaymentThatEndsWhileItsSendIsQueuedIsNotMade() async throws {
        let sends: [(String, () async throws -> Void)] = [
            ("invoice", { [rails] in
                try await rails?.payLightning(
                    bolt11: Self.invoice, amountMsats: Self.sats * 1000, maxFeeMsats: nil, attemptId: "attempt-1", tags: [], sparkOnly: false
                ) { _ in }
            }),
            ("swap hold invoice", { try await PaykitSwaps.live(.shared).payHoldInvoice(Self.invoice, nil) {} }),
        ]

        for end in PaykitPaymentEnd.allCases {
            for (name, send) in sends {
                do {
                    try await end.afterOneCheck { try await send() }
                    XCTFail("\(name), \(end): it was paid")
                } catch {
                    XCTAssertTrue(
                        error as? PaykitRailError == .notSent("cancelled") || PaykitRailCancellation.stoppedBeforeDispatch(error),
                        "\(name), \(end): \(error)"
                    )
                }
                XCTAssertEqual(spark.sends, 0, "\(name), \(end)")
            }
        }
    }

    /// Paykit answers Pending after a while, so its wallet can close, and another open, while a payment is still prepared.
    func testAPaymentStillPreparedWhenItsWalletClosesIsNeverMade() async throws {
        let methods = OSAllocatedUnfairLock(initialState: [PaykitWalletPaymentMethod]())
        let (rails, store) = try (XCTUnwrap(rails), XCTUnwrap(store))
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { attempt in
                methods.withLock {
                    $0.append(PaykitWalletPaymentMethod(
                        rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: PaykitMethodJournal(store: store), now: { 1000 },
                        isWalletOpen: { attempt.isCurrent }
                    ))
                    return "wallet"
                }
            },
            close: { _ in }, feed: { _, _ in }, removeStore: {}
        ))
        await lifecycle.start()
        let closing = try XCTUnwrap(methods.withLock { $0.last })
        spark.whilePreparing = {
            await lifecycle.shutdown()
            await lifecycle.start()
        }

        do {
            _ = try await plans.during(plan) { try await closing.pay(payment: payment) }
            XCTFail("It was made for a closed wallet")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "cancelled"))
        }

        XCTAssertEqual(spark.sends, 0)
        let opened = try XCTUnwrap(methods.withLock { $0.last })
        let lookup = try await opened.payment(attemptId: "attempt-1")
        XCTAssertEqual(lookup, .failed, "The next wallet hears that it wasn't made")
    }

    func testASendWhoseAdmissionCannotBeSavedSendsNothingAndHoldsNothing() async throws {
        struct Unsaved: Error {}
        do {
            try await rails
                .payLightning(
                    bolt11: Self.invoice,
                    amountMsats: Self.sats * 1000,
                    maxFeeMsats: nil,
                    attemptId: "attempt-1",
                    tags: [],
                    sparkOnly: false
                ) { _ in
                    throw Unsaved()
                }
            XCTFail("A send whose admission isn't saved must not go out")
        } catch {
            XCTAssertEqual(error as? PaykitRailError, .notSent("lightning send refused"))
        }
        XCTAssertEqual(spark.sends, 0)

        try await rails.payLightning(
            bolt11: Self.invoice,
            amountMsats: Self.sats * 1000,
            maxFeeMsats: nil,
            attemptId: "attempt-2",
            tags: [],
            sparkOnly: false
        ) { _ in }
        XCTAssertEqual(spark.sends, 1, "The refused send must not hold the invoice")
    }

    func testOnlyThePaymentThatWasReviewedGoesOutOrOneUnderThePlansAllowance() async {
        let method = method()
        let prepared = OSAllocatedUnfairLock(initialState: 0)
        spark.whilePreparing = { prepared.withLock { $0 += 1 } }
        spark.refusal = URLError(.notConnectedToInternet)
        let (reviewed, byHand) = (plan, payment)
        var automatic = byHand
        (automatic.userStarted, automatic.allowanceRecordKey) = (false, Data([1]))
        var underAllowance = reviewed
        underAllowance.allowance = "01"
        var lunch = reviewed
        (lunch.paysFor, lunch.reviewedReference) = ("request-1", "Lunch")
        func changed(_ payment: MethodPayment, _ change: (inout MethodPayment) -> Void) -> MethodPayment {
            var payment = payment
            change(&payment)
            return payment
        }
        let refused: [(String, PaykitPaymentPlan, MethodPayment)] = [
            ("another contact", reviewed, changed(byHand) { $0.payee = Data(repeating: 9, count: 32) }),
            ("another invoice", reviewed.reviewed(for: changed(byHand) { $0.payload = "lnbcrt1" }), byHand),
            ("another endpoint", reviewed.reviewed(for: changed(byHand) { $0.endpoint = PaykitBitcoin.lightningLnurl }), byHand),
            ("not started by the user", reviewed, changed(byHand) { $0.userStarted = false }),
            ("under an allowance", reviewed, automatic),
            ("by hand", underAllowance, byHand),
            ("under another allowance", underAllowance, changed(automatic) { $0.allowanceRecordKey = Data([2]) }),
            ("for a request", reviewed, changed(byHand) { $0.paymentReference = "Lunch" }),
            ("for another request", lunch, changed(byHand) { $0.paymentReference = "Dinner" }),
            ("without a request", lunch, byHand),
        ]
        let allowed: [(String, PaykitPaymentPlan, MethodPayment)] = [
            ("reviewed", reviewed, byHand), ("under its allowance", underAllowance, automatic),
            ("for its request", lunch, changed(byHand) { $0.paymentReference = "Lunch" }),
        ]

        for (index, (name, plan, payment)) in (refused + allowed).enumerated() {
            prepared.withLock { $0 = 0 }
            let payment = changed(payment) { $0.attemptId = "attempt-\(index)" }
            _ = try? await plans.during(plan) { try await method.pay(payment: payment) }
            XCTAssertEqual(prepared.withLock { $0 }, index < refused.count ? 0 : 1, name)
        }
    }

    func testARequestThatEndsWhileSparkPreparesThePaymentIsNotPaid() async throws {
        let request = PaykitReviewedRequest(expiresAtMs: nil)
        spark.whilePreparing = { request.close() }
        var plan = plan
        (plan.paysFor, plan.request) = ("request-1", request)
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

    /// It can end right before its pending screen appears, and the user close Send then.
    func testAnEndItsPendingScreenDidNotTakeIsToldOnceSendCloses() async {
        let paid = Event.paymentSuccessful(paymentId: invoiceHash, paymentHash: invoiceHash, paymentPreimage: nil, feePaidMsat: nil)
        let failed = Event.paymentFailed(paymentId: invoiceHash, paymentHash: invoiceHash, reason: nil)
        let cases: [(event: Event, isOpen: Bool, isTaken: Bool, toast: String?)] = [
            (paid, true, false, "PaymentSuccessToast"), (failed, true, false, "PaymentFailedToast"), (paid, true, true, nil),
            // One that ended without a screen was told right then.
            (paid, false, false, nil),
        ]

        for (event, isOpen, isTaken, toast) in cases {
            let name = "\(event), open: \(isOpen), taken: \(isTaken)"
            await hideToasts()
            let app = AppViewModel()
            app.contactPaymentContext = isOpen ? context : nil
            _ = await following(in: app)
            app.handleLdkNodeEvent(event)
            if isTaken {
                XCTAssertNotNil(app.consumeSendSheetPendingResolution(paymentHash: invoiceHash), name)
            }
            let toldWithoutScreen = await hideToasts()
            XCTAssertEqual(toldWithoutScreen.isEmpty, isOpen, name)

            app.resetSendState()
            app.resetSendState()
            let told = await hideToasts()
            XCTAssertEqual(told.map(\.accessibilityIdentifier), toast.map { [$0] } ?? [], "\(name): told once")
        }
    }

    /// Also when two ends read the same.
    func testPaymentsThatEndRightAfterEachOtherAreAllTold() async {
        await hideToasts()
        let app = AppViewModel()
        for hash in ["aa", "bb"] {
            await app.followPendingPayment(hash, attemptId: hash, context: context) { nil }
        }

        for hash in ["aa", "bb"] {
            app.handleLdkNodeEvent(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: nil))
        }
        PaykitAppOutcomeEffects.show(.contactPaymentFailed)
        PaykitAppOutcomeEffects.show(.contactPaymentFailed)
        for title in ["Copied", "Copied again"] {
            app.toast(type: .info, title: title)
        }

        let paid = t("wallet__toast_payment_success_title")
        let failed = t("slashtags__error_pay_title")
        let told = await hideToasts()
        XCTAssertEqual(told.map(\.title), [paid, paid, failed, failed, "Copied again"])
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

    /// A QuickPay sent before can end at any moment of a contact's payment. A toast tells it, and the pending screen takes only the
    /// end of its own payment, also one that came before Paykit's answer named it.
    func testAnEarlierQuickPaysEndIsToldApartFromTheContactsOwn() async throws {
        enum Step { case quickPayEnds, paykitAnswers, paymentEnds }
        let orders: [[Step]] = [
            [.quickPayEnds, .paykitAnswers, .paymentEnds], [.paykitAnswers, .quickPayEnds, .paymentEnds],
            [.paykitAnswers, .paymentEnds, .quickPayEnds], [.quickPayEnds, .paymentEnds, .paykitAnswers],
            [.paymentEnds, .quickPayEnds, .paykitAnswers], [.paymentEnds, .paykitAnswers, .quickPayEnds],
        ]
        snapshotAppDefaults(QuickPaySpendStore.ledgerDefaultsKey)
        UserDefaults.standard.removeObject(forKey: QuickPaySpendStore.ledgerDefaultsKey)

        for order in orders {
            for (isQuickPayPaid, wasPending) in [(true, true), (true, false), (false, true), (false, false)] {
                let name = "\(order), QuickPay paid: \(isQuickPayPaid), left while pending: \(wasPending)"
                let isPaid = !isQuickPayPaid
                let end = SendSheetPendingResolution(paymentHash: invoiceHash, success: isPaid)
                listNodePayment(nil)
                let app = AppViewModel()
                try leaveQuickPay("quickpay", in: app, wasPending: wasPending)
                app.contactPaymentContext = context

                let told = try await notices(in: app) { app, _ in
                    var done: Set<Step> = []
                    for step in order {
                        switch step {
                        case .quickPayEnds:
                            app.handleLdkNodeEvent(ended("quickpay", isPaid: isQuickPayPaid))
                            await app.quickPayFailureCheck?.value
                        case .paykitAnswers:
                            let send = PaykitSend(context: context, rails: rails)
                            let payment = PaykitPayment(result: .outcome(.pending(attemptId: "attempt-1")), attempt: admitted(on: .ldk))
                            let route = await send.route(after: payment)
                            XCTAssertEqual(route, .pending(paymentHash: invoiceHash, retryRoute: .confirm, paymentRequest: Self.invoice), name)
                            await send.follow(payment, to: route, in: app)
                        case .paymentEnds:
                            listNodePayment(isPaid ? .succeeded : .failed, changedAt: 1)
                            app.handleLdkNodeEvent(ended(invoiceHash, isPaid: isPaid))
                        }
                        done.insert(step)
                        let isOver = done.isSuperset(of: [.paykitAnswers, .paymentEnds])
                        XCTAssertEqual(app.sendSheetPendingResolutions[invoiceHash], isOver ? end : nil, "\(name), after \(step)")
                    }
                    XCTAssertEqual(app.consumeSendSheetPendingResolution(paymentHash: invoiceHash), end, name)
                    XCTAssertNil(app.consumeSendSheetPendingResolution(paymentHash: invoiceHash), "\(name): shown once")
                    app.resetSendState()
                }

                XCTAssertEqual(told, [isQuickPayPaid ? "PaymentSuccessToast" : "PaymentFailedToast"], name)
            }
        }
    }

    /// No Lightning event names a payment to an address, so none may count as its end.
    func testAnEarlierQuickPaysEndIsNotThatOfAPaymentToAnAddress() async throws {
        snapshotAppDefaults(QuickPaySpendStore.ledgerDefaultsKey)
        UserDefaults.standard.removeObject(forKey: QuickPaySpendStore.ledgerDefaultsKey)
        let cases: [(isQuickPayPaid: Bool, outcome: PaymentOutcome, toasts: [String])] = [
            (true, .failed(attemptId: "attempt-1", reason: "refused"), ["PaymentSuccessToast", "PaymentRequestFailedToast"]),
            (false, .paid(attemptId: "attempt-1", proofMessageId: nil), ["PaymentFailedToast", "PaymentRequestPaidToast"]),
        ]

        for (isQuickPayPaid, outcome, toasts) in cases {
            let app = AppViewModel()
            try leaveQuickPay("quickpay", in: app, wasPending: true)
            app.contactPaymentContext = context

            let told = try await notices(in: app) { app, effects in
                app.followPayment(attemptId: "attempt-1", context: self.context)
                app.handleLdkNodeEvent(ended("quickpay", isPaid: isQuickPayPaid))
                await app.quickPayFailureCheck?.value
                XCTAssertFalse(app.isPaid(attempt: "attempt-1"), "\(outcome)")
                try await effects.apply(outcome, payment: nil, attempt: nil, isShown: false)
                // Send closes before its screen showed the end.
                app.resetSendState()
                app.resetSendState()
            }

            XCTAssertEqual(told, toasts)
        }
    }

    func testAPreviewStagesNothingAPaymentCouldUse() async throws {
        let method = method()
        let createdAt = try TimeInterval(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).secondsSinceEpoch())
        Bitkit.LightningService.shared.now = { Date(timeIntervalSince1970: createdAt) }
        let invoice = EndpointCandidate(id: 1, identifier: PaykitBitcoin.lightningBolt11, payload: Self.invoice)

        let (offered, outcome) = try await plans.previewing {
            try await (method.selectEndpoints(candidates: [invoice], requestedAmount: payment.amount), method.pay(payment: payment))
        }
        let later = try method.selectEndpoints(candidates: [invoice], requestedAmount: payment.amount)

        XCTAssertEqual(offered.payable, [1])
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(spark.sends, 0)
        XCTAssertEqual(later.payable, [], "The preview is over")
    }

    func testAnAutomaticPaymentOf20SatsGoesOutForAFeeOf5SatsAndNotOf6() async throws {
        let limit = PaykitBitcoin.automaticFeeCapMsats(sats: Self.sats)
        spark.routingFeeSats = 6
        do {
            try await rails.payLightning(
                bolt11: Self.invoice,
                amountMsats: Self.sats * 1000,
                maxFeeMsats: limit,
                attemptId: "attempt-1",
                tags: [], sparkOnly: false
            ) { _ in }
            XCTFail("A payment whose routing costs more than its limit must not go out")
        } catch {
            XCTAssertEqual(error as? PaykitRailError, .notSent("lightning send refused"))
        }
        XCTAssertEqual(spark.sends, 0)

        spark.routingFeeSats = 5
        try await rails
            .payLightning(
                bolt11: Self.invoice,
                amountMsats: Self.sats * 1000,
                maxFeeMsats: limit,
                attemptId: "attempt-2",
                tags: [],
                sparkOnly: false
            ) { _ in }
        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(spark.sentFeeLimitSats, 5, "Spark keeps its own quote within the limit too")
    }

    /// The user's choice to pay the invoice from spending.
    private var plan: PaykitPaymentPlan {
        PaykitPaymentPlan(rail: .lightning, amountSats: Self.sats).reviewed(for: payment)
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

    /// The toasts and Paykit notices shown while `body` ends the payment the app follows, or in `earlier`, which follows none yet.
    private func notices(
        in earlier: AppViewModel? = nil, _ body: (AppViewModel, PaykitAppOutcomeEffects) async throws -> Void
    ) async throws -> [String] {
        let checks = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: checks) }
        let told = OSAllocatedUnfairLock(initialState: [String]())
        let effects = PaykitAppOutcomeEffects(
            checks: PaykitPaymentChecks(url: checks), linkContact: { _, _ in },
            notify: { notice in
                told.withLock { $0.append("\(notice)") }
                return true
            }
        )
        await hideToasts()
        let toasts = ToastWindowManager.shared.$currentToast.compactMap { $0?.accessibilityIdentifier }.sink { id in told.withLock { $0.append(id) } }
        defer { toasts.cancel() }
        let app = if let earlier {
            earlier
        } else {
            await following()
        }
        try await body(app, effects)
        await hideToasts()
        return told.withLock { $0 }
    }

    /// Has `app` send a QuickPay whose Send closes before it ends, with its pending screen open or before that.
    private func leaveQuickPay(_ paymentHash: String, in app: AppViewModel, wasPending: Bool) throws {
        let ledger = QuickPaySpendStore.shared
        let record = try ledger.reserveBound(
            paymentHash: paymentHash, amountSats: 1, enabled: true, thresholdUsd: 5, multiplier: 5,
            rates: QuickPaySpendRates(satsToUsdCents: { Int64($0) }, usdToSats: { UInt64($0 * 100) })
        )
        XCTAssertNotNil(record)
        ledger.markSubmitted(invoicePaymentHash: paymentHash, paymentId: paymentHash)
        app.beginQuickPay(paymentHash: paymentHash)
        if wasPending {
            app.addPendingPaymentHash(paymentHash)
        }
        app.resetSendState()
    }

    private func ended(_ paymentHash: String, isPaid: Bool) -> Event {
        isPaid
            ? .paymentSuccessful(paymentId: paymentHash, paymentHash: paymentHash, paymentPreimage: nil, feePaidMsat: 3000)
            : .paymentFailed(paymentId: paymentHash, paymentHash: paymentHash, reason: nil)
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

    /// The hashes a send screen shows as pending once it paid the invoice.
    private func pendingOnASendScreen() async -> [String] {
        var pending: [String] = []
        _ = try? await WalletViewModel().sendWithTimeout(bolt11: Self.invoice, timeoutSeconds: 0.2, onTimeout: { pending.append($0) })
        return pending
    }

    /// Spark's entry of a send of the invoice that started at `date` and failed.
    private func failedOnSpark(at date: Date) -> Bitkit.ChannelFreeRailPayment {
        Bitkit.ChannelFreeRailPayment(
            paymentHash: invoiceHash, direction: .outbound, status: .failed, preimage: nil, timestamp: UInt64(date.timeIntervalSince1970) + 1
        )
    }

    private var invoiceHash: String {
        rails.paymentHash(bolt11: Self.invoice) ?? ""
    }

    /// While the invoice can still be paid.
    private var payableDate: Date {
        get throws {
            try Date(timeIntervalSince1970: TimeInterval(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).secondsSinceEpoch() + 900))
        }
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
        let payments = status.map { [nodePayment($0, changedAt: changedAt)] }
        Bitkit.LightningService.shared.nodePayments = { payments ?? [] }
    }

    private func nodePayment(_ status: PaymentStatus, changedAt: UInt64) -> LDKNode.PaymentDetails {
        LDKNode.PaymentDetails(
            id: invoiceHash, kind: .bolt11(hash: invoiceHash, preimage: nil, secret: nil, description: nil, bolt11: Self.invoice),
            amountMsat: Self.sats * 1000, feePaidMsat: nil, direction: .outbound, status: status, latestUpdateTimestamp: changedAt
        )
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
    var listsPayments = true
    var payments: [Bitkit.ChannelFreeRailPayment] = []
    /// When its last sync ended, in seconds.
    var syncedAt = UInt64.max
    /// Thrown before a send is submitted.
    var refusal: Error?
    /// Thrown after a send was submitted, as when the connection drops.
    var errorAfterSubmission: Error?
    var sends = 0
    /// Whether each send went out under a derived key.
    var hasKeyedSends = false
    /// Whether Spark lists its latest send as returned to the wallet.
    /// Whether Spark lists the invoice's only attempt, numbered 0, as returned.
    var hasReturnedSends = false
    /// What the operators show of a send of any invoice.
    var sendStatus: LDKNode.PaymentStatus?
    /// Runs as the operators are asked for it.
    var whileAskingOperators: (() async -> Void)?
    nonisolated var readySendableSats: UInt64? {
        MainActor.assumeIsolated { isReady && listsPayments ? Bitkit.ChannelFreeRailFees.sendableSats(balanceSats: balanceSats) : nil }
    }

    var routingFeeSats: UInt64 = 0
    var sentSats: UInt64?
    var sentFeeLimitSats: UInt64?
    /// Runs as a send is prepared, before its last check.
    var whilePreparing: (() async -> Void)?
    /// Runs once a send passed its last check.
    var whileSubmitting: (() -> Void)?
    /// Runs as the payments are listed.
    var whileListing: (() async -> Void)?
    /// How often it was asked for a direct transfer, its last question about an invoice from before a restore.
    @MainActor var transferLooks = 0

    func receive(amountSats _: UInt64?, description _: String, expirySecs _: UInt32) async throws -> String {
        "lnbcrt1fake"
    }

    func send(
        bolt11: String,
        sats: UInt64?,
        maxFeeSats: UInt64?,
        recheckBeforeSubmission: @escaping () async throws -> Void,
        beforeSubmission: @escaping () throws -> Void
    ) async throws -> PaymentHash {
        await whilePreparing?()
        try Bitkit.SparkManager.checkSendFee(routingFeeSats, maxFeeSats: maxFeeSats)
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
        sentSats = sats
        sentFeeLimitSats = maxFeeSats
        return try String(Bolt11Invoice.fromStr(invoiceStr: bolt11).paymentHash())
    }

    func estimateRoutingFees(bolt11 _: String, amountSats _: UInt64?) async throws -> UInt64 {
        routingFeeSats
    }

    func lightningPayments() async throws -> [Bitkit.ChannelFreeRailPayment] {
        await whileListing?()
        return payments
    }

    func hasSynced(after seconds: UInt64?) async -> Bool {
        seconds.map { syncedAt > $0 } ?? true
    }

    func lightningSendStatus(bolt11 _: String) async throws -> LDKNode.PaymentStatus? {
        await whileAskingOperators?()
        return sendStatus
    }

    func mayPayBySparkTransfer(bolt11 _: String, sats _: UInt64?) async throws -> Bool {
        await MainActor.run { transferLooks += 1 }
        return false
    }

    func latestSendNumber(paymentHash _: String) -> Int {
        -1
    }

    func hasKeyedSend(paymentHash _: String) -> Bool {
        hasKeyedSends
    }

    func hasReturnedSend(paymentHash _: String, after previousNumber: Int) async -> Bool {
        hasReturnedSends && previousNumber < 0
    }
}
