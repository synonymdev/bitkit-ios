@testable import Bitkit
import BitkitCore
import BreezSdkSpark
import LDKNode
import os
import XCTest

/// Paying over Spark while the node is off. The node here is never set up, as while it starts, and its payment list only
/// counts how often it was asked: the live one answers once the start ended.
@MainActor
final class SparkAlonePaymentTests: XCTestCase {
    private static let invoice = ChannelFreeRailTests.invoice
    private static let listedAtKey = "ldkAttemptedPaymentHashesListedAt"

    private let service = Bitkit.LightningService.shared
    private var spark: FakeSpark!
    private var nodeAsked = 0
    private var channelCount: Int?
    /// How often it was read since `atRound` was set: once by each round of a wait for Spark's first sync.
    private var rounds = 0
    private var atRound: (Int) -> Void = { _ in } {
        didSet { rounds = 0 }
    }

    /// How long an ordinary send waits for that sync.
    private var syncTimeout: Duration!
    /// What the app recorded of the invoice.
    private var recorded: () throws -> Activity? = { nil }
    private var restore: (() -> Void)!

    private var invoiceHash: String {
        get throws { try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash()) }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        let service = Bitkit.LightningService.shared
        let (rail, attempts, supported) = (service.channelFreeRail, service.railAttemptsStore, service.channelFreeRailSupported)
        let (now, nodePayments, storedCount) = (service.now, service.nodePayments, service.storedChannelCount)
        let paysWithoutNode = service.sparkPaysWithoutNode
        recorded = { nil }
        atRound = { _ in }
        syncTimeout = .seconds(60)
        service.sparkPaysWithoutNode = { [unowned self] bolt11, sats in
            try await service.sparkAlonePaysOrdinarySend(bolt11: bolt11, amountSats: sats, waitingAtMost: syncTimeout, activity: { id in
                XCTAssertEqual(id, try? String(Bolt11Invoice.fromStr(invoiceStr: bolt11).paymentHash()))
                return try recorded()
            })
        }
        spark = FakeSpark()
        nodeAsked = 0
        channelCount = 0
        service.channelFreeRail = spark
        service.railAttemptsStore = UserDefaults(suiteName: "SparkAlonePaymentTests")!
        service.channelFreeRailSupported = { true }
        let forget = {
            service.forgetRailAttempts()
            service.forgetLdkAttempts()
            service.clearSparkRestore()
        }
        forget()
        service.railAttemptsStore.set(1, forKey: Self.listedAtKey)
        restore = {
            forget()
            service.channelFreeRail = rail
            service.railAttemptsStore = attempts
            service.channelFreeRailSupported = supported
            service.now = now
            service.nodePayments = nodePayments
            service.storedChannelCount = storedCount
            service.sparkPaysWithoutNode = paysWithoutNode
        }
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let created = Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch()) + 1)
        service.now = { created }
        service.storedChannelCount = { [unowned self] in
            rounds += 1
            atRound(rounds)
            return channelCount
        }
        service.nodePayments = { [unowned self] in
            nodeAsked += 1
            return []
        }
    }

    override func tearDown() {
        restore()
        super.tearDown()
    }

    private func sparkAlone(_ sats: UInt64? = nil) -> Bool {
        service.sparkAlonePays(bolt11: Self.invoice, amountSats: sats)
    }

    private func sendOnSparkOnly() async throws -> PaymentHash {
        try await service.send(bolt11: Self.invoice, sparkOnly: true)
    }

    func testSpendingNoticeNeedsSettledOutboundPaymentsAndNoRailHold() async throws {
        let hash = try invoiceHash
        let pending = nodeSend(hash, at: 1, status: .pending)
        service.nodePayments = { [pending] in [pending] }
        let listedPending = await service.spendingSendsSettled(nodeRunning: true)
        XCTAssertFalse(listedPending)
        let onchain = LDKNode.PaymentDetails(
            id: hash, kind: .onchain(txid: hash, status: .unconfirmed), amountMsat: 20000, feePaidMsat: nil,
            direction: .outbound, status: .pending, latestUpdateTimestamp: 1
        )
        service.nodePayments = { [onchain] }
        let savingsPending = await service.spendingSendsSettled(nodeRunning: true)
        XCTAssertTrue(savingsPending, "Savings confirmations cannot move Spending")
        service.nodePayments = { nil }
        let unknown = await service.spendingSendsSettled(nodeRunning: true)
        XCTAssertFalse(unknown)
        service.nodePayments = { [] }
        service.beginLdkSend(paymentHash: hash)
        let ldkSending = await service.spendingSendsSettled(nodeRunning: true)
        service.endLdkSend(paymentHash: hash)
        XCTAssertFalse(ldkSending)
        let beforeSparkSend = await service.spendingSendsSettled(nodeRunning: true)
        XCTAssertTrue(beforeSparkSend)
        XCTAssertTrue(service.beginRailSend(paymentHash: hash))
        let sparkSending = await service.spendingSendsSettled(nodeRunning: true)
        service.endRailSend(paymentHash: hash)
        XCTAssertFalse(sparkSending)
        let settled = await service.spendingSendsSettled(nodeRunning: true)
        XCTAssertTrue(settled)
        service.railAttemptsStore.set([hash: 1], forKey: "channelFreeRailUncertainSendFailedAt")
        let uncertain = await service.spendingSendsSettled(nodeRunning: true)
        XCTAssertFalse(uncertain)
    }

    func testSparkSurelyCannotPayOnlyAWalletKnownToHaveNoChannelAndAnInvoiceTheNodeNeverSent() throws {
        let cannot = { self.service.sparkAloneCannotPay(amountSats: 20, bolt11: Self.invoice) }
        XCTAssertFalse(cannot(), "Spark covers it")
        spark.balanceSats = 19
        XCTAssertTrue(cannot())
        XCTAssertTrue(service.sparkAloneCannotPay(amountSats: 20, bolt11: nil))

        channelCount = 1
        XCTAssertFalse(cannot(), "A channel")
        channelCount = nil
        XCTAssertFalse(cannot(), "Channels not known")
        channelCount = 0

        spark.listsPayments = false
        XCTAssertFalse(cannot(), "Balance not known")
        spark.listsPayments = true

        try service.recordLdkAttempt(paymentHash: invoiceHash)
        XCTAssertFalse(cannot(), "The node may have paid it")
    }

    /// An address, a way to pay in USDT, a deposit on its way and leaving Spark each keep a request waiting.
    @MainActor
    func testOnlyARequestNothingElseCanPayIsRefusedWithoutTheNode() {
        func refuses(
            _ takesAddress: Bool, _ takesUsdt: Bool, _ depositSats: UInt64, _ isExiting: Bool, _ isTransferring: Bool,
            isBalanceOld: Bool = false, hasChannel: Bool = false
        ) -> Bool {
            SendSheet.refusesWithoutNode(
                takesAddress: takesAddress, takesUsdt: takesUsdt, sparkDepositSats: depositSats, isSparkExiting: isExiting,
                isSparkBalanceOld: isBalanceOld, hasKnownChannel: hasChannel, hasActiveTransfer: isTransferring
            )
        }

        XCTAssertTrue(refuses(false, false, 0, false, false))
        XCTAssertFalse(refuses(true, false, 0, false, false), "An address")
        XCTAssertFalse(refuses(false, true, 0, false, false), "USDT")
        XCTAssertFalse(refuses(false, false, 1, false, false), "A deposit on its way")
        XCTAssertFalse(refuses(false, false, 0, true, false), "Leaving Spark")
        XCTAssertFalse(refuses(false, false, 0, false, true), "A transfer under way")
        XCTAssertFalse(refuses(false, false, 0, false, false, isBalanceOld: true), "A balance from before the app was away")
        XCTAssertFalse(refuses(false, false, 0, false, false, hasChannel: true), "A channel not saved yet")
    }

    func testSparkAlonePaysOnlyWhatAWalletKnownToHaveNoChannelCanPayOverIt() throws {
        XCTAssertTrue(sparkAlone())

        channelCount = nil
        XCTAssertFalse(sparkAlone(), "Before the node first published its channels, as after a restore")
        channelCount = 1
        XCTAssertFalse(sparkAlone(), "Any channel")
        channelCount = 0

        spark.isReady = false
        XCTAssertFalse(sparkAlone(), "Spark not ready")
        spark.isReady = true

        spark.balanceSats = 19
        XCTAssertFalse(sparkAlone(), "Too little")
        spark.balanceSats = 100_000

        service.channelFreeRail = nil
        XCTAssertFalse(sparkAlone(), "Spark is leaving")
        service.channelFreeRail = spark

        try service.recordLdkAttempt(paymentHash: invoiceHash)
        XCTAssertFalse(sparkAlone(), "Only the node can tell how its send ended")
        XCTAssertTrue(service.sparkAloneCovers(amountSats: 20), "Other payments still can")
        service.forgetLdkAttempts()

        markNeverListed()
        XCTAssertFalse(sparkAlone(), "The kept history isn't known to be complete")
        service.railAttemptsStore.set(1, forKey: Self.listedAtKey)

        XCTAssertFalse(service.sparkAlonePays(bolt11: "lnbcrt1broken", amountSats: 20))
        let afterExpiry = Date.distantFuture
        service.now = { afterExpiry }
        XCTAssertFalse(sparkAlone(), "Expired")
    }

    func testASparkOnlySendGoesOutWithoutAskingTheNode() async throws {
        let paid = try await sendOnSparkOnly()

        try XCTAssertEqual(paid, invoiceHash)
        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(nodeAsked, 0)
    }

    /// As a swipe or QuickPay on an ordinary invoice while the node starts: its list would answer only once it has.
    func testAnOrdinarySendThatSparkAlonePaysGoesOutWithoutAskingTheNode() async throws {
        var checks = 0
        let paid = try await service.send(bolt11: Self.invoice, beforeSubmission: { checks += 1 })

        try XCTAssertEqual(paid, invoiceHash)
        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(nodeAsked, 0)
        // The invoice's own amount, under the usual fee limit.
        XCTAssertNil(spark.sentSats)
        XCTAssertEqual(spark.sentFeeLimitSats, Bitkit.LightningService.defaultMaxFeeSats(amountSats: 20))
    }

    /// As a swipe right after a cold start: Spark shows its kept balance, but can't list its payments before a sync.
    func testAnOrdinarySendWaitsForSparksFirstSyncAndNotForTheNode() async throws {
        spark.listsPayments = false
        atRound = { [unowned self] in
            if $0 == 3 {
                spark.listsPayments = true
            }
        }

        let paid = try await service.send(bolt11: Self.invoice)

        try XCTAssertEqual(paid, invoiceHash)
        XCTAssertEqual(spark.sends, 1)
        XCTAssertEqual(nodeAsked, 0)
    }

    func testAnOrdinarySendAsksTheNodeOnceSparksFirstSyncTakesTooLong() async throws {
        spark.listsPayments = false
        syncTimeout = .milliseconds(120)
        let start = ContinuousClock.now

        let paid = try await service.send(bolt11: Self.invoice)

        try XCTAssertEqual(paid, invoiceHash)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, syncTimeout, "It waited")
        XCTAssertEqual(nodeAsked, 1)
        XCTAssertEqual(spark.sends, 1)
    }

    /// Also not by the way that asks the node, which an unreadable record leads to.
    func testAnOrdinarySendCancelledBeforeItGoesOutWithoutTheNodeSendsNothing() async throws {
        enum Moment: CaseIterable {
            case duringTheWait, asTheRecordIsRead, asTheRecordIsReadAfterTheWait, byTheReadItself
        }
        for moment in Moment.allCases {
            startOver()
            spark.listsPayments = moment == .asTheRecordIsRead || moment == .byTheReadItself
            var send: Task<PaymentHash, Error>?
            atRound = { [unowned self] in
                guard $0 == 2 else { return }
                if moment == .duringTheWait {
                    send?.cancel()
                }
                spark.listsPayments = true
            }
            var reads = 0
            recorded = {
                reads += 1
                if moment == .byTheReadItself {
                    throw CancellationError()
                }
                if moment == .asTheRecordIsRead || moment == .asTheRecordIsReadAfterTheWait && reads == 2 {
                    send?.cancel()
                }
                return nil
            }
            let started = Task { try await service.send(bolt11: Self.invoice) }
            send = started

            do {
                _ = try await started.value
                XCTFail("Expected nothing to be sent, cancelled \(moment)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(moment): \(error)")
            }

            XCTAssertEqual(reads, moment == .asTheRecordIsReadAfterTheWait ? 2 : 1, "\(moment)")
            XCTAssertEqual(spark.sends, 0, "\(moment)")
            XCTAssertEqual(nodeAsked, 0, "\(moment)")
            XCTAssertEqual(service.railAttemptsStore.stringArray(forKey: "channelFreeRailAttemptedPaymentHashes") ?? [], [], "\(moment)")
        }
    }

    /// What became known during the wait counts: the node's list, which has the invoice paid, then decides.
    func testAnOrdinarySendThatWaitedForSparkChecksEverythingAfterIt() async throws {
        let sent = try sentActivity()
        try listInvoiceAsPaidByNode()
        let cases: [(String, () throws -> Void)] = [
            ("a channel", { self.channelCount = 1 }),
            ("a node send", { try self.service.recordLdkAttempt(paymentHash: self.invoiceHash) }),
            ("a recorded send", { self.recorded = { sent } }),
        ]
        for (index, (name, change)) in cases.enumerated() {
            startOver()
            spark.listsPayments = false
            atRound = { [unowned self] in
                guard $0 == 2 else { return }
                spark.listsPayments = true
                do {
                    try change()
                } catch {
                    XCTFail("\(name): \(error)")
                }
            }

            let paid = try await service.send(bolt11: Self.invoice)

            XCTAssertTrue(spark.listsPayments, "It waited until \(name) was known")
            try XCTAssertEqual(paid, invoiceHash, name)
            XCTAssertEqual(nodeAsked, index + 1, name)
            XCTAssertEqual(spark.sends, 0, name)
        }
    }

    /// The node's list, which here has the invoice paid, then decides: nothing goes over Spark. That Spark hasn't synced yet
    /// holds up none of these.
    func testAnOrdinarySendWaitsForTheNodeWhereSparkMayNotPayAlone() async throws {
        let sent = try sentActivity()
        try listInvoiceAsPaidByNode()
        let cases: [(String, () throws -> Void)] = [
            ("a channel", { self.channelCount = 1 }),
            ("channels not known", { self.channelCount = nil }),
            ("never listed", { self.markNeverListed() }),
            ("a kept node send", { try self.service.recordLdkAttempt(paymentHash: self.invoiceHash) }),
            ("a recorded send", { self.recorded = { sent } }),
            ("the record not read", { self.recorded = { throw ChannelFreeRailUnavailable() } }),
        ]
        for (index, (name, arrange)) in (cases + cases).enumerated() {
            startOver()
            spark.listsPayments = index < cases.count
            atRound = { round in XCTAssertEqual(round, 1, "Waited for Spark: \(name)") }
            try arrange()

            let paid = try await service.send(bolt11: Self.invoice)

            try XCTAssertEqual(paid, invoiceHash, name)
            XCTAssertEqual(nodeAsked, index + 1, name)
            XCTAssertEqual(spark.sends, 0, name)
        }
    }

    private func sentActivity() throws -> Activity {
        try .lightning(LightningActivity(
            walletId: WalletScope.default, id: invoiceHash, txType: .sent, status: .succeeded, value: 20, fee: 0,
            invoice: Self.invoice, message: "", timestamp: 1, preimage: nil, contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
        ))
    }

    private func listInvoiceAsPaidByNode() throws {
        let paidByNode = try nodeSend(invoiceHash, bolt11: Self.invoice, at: UInt64(service.now().timeIntervalSince1970))
        service.nodePayments = { [unowned self] in
            nodeAsked += 1
            return [paidByNode]
        }
    }

    /// A wallet known to have no channel, all of whose node sends are kept, none of them of the invoice.
    private func startOver() {
        service.forgetRailAttempts()
        service.forgetLdkAttempts()
        service.railAttemptsStore.set(1, forKey: Self.listedAtKey)
        channelCount = 0
        recorded = { nil }
    }

    func testAnOrdinarySendWithoutTheNodeIsNotSentOverSparkOnceTheNodeSendsTheInvoice() async throws {
        let service = service
        let hash = try invoiceHash
        var isNodeSendAdmitted = false
        // As Spark lists its payments, so before it holds the hash itself.
        spark.whileListing = {
            guard !isNodeSendAdmitted else { return }
            do {
                try service.admitSend(paymentHash: hash, on: .ldk, since: service.attemptMark)
                isNodeSendAdmitted = true
            } catch {}
        }
        defer { service.endLdkSend(paymentHash: hash) }

        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Expected nothing to be sent")
        } catch {
            XCTAssertEqual(error as? NodeError, .DuplicatePayment(message: "An earlier attempt to pay '\(hash)' is still pending"))
        }

        XCTAssertTrue(isNodeSendAdmitted)
        XCTAssertEqual(spark.sends, 0)
        XCTAssertEqual(nodeAsked, 0)
    }

    func testASparkOnlySendThatSparkCantMakeSendsNothing() async {
        spark.balanceSats = 19

        await assertRefused()
        XCTAssertEqual(nodeAsked, 0)
    }

    func testAKeptNodeSendOfTheInvoiceRefusesASparkOnlyOne() async throws {
        try service.recordLdkAttempt(paymentHash: invoiceHash)

        await assertRefused()
        XCTAssertEqual(nodeAsked, 0)
    }

    func testASparkOnlySendIsRefusedWhileTheNodesSendsArentAllKept() async {
        markNeverListed()

        await assertRefused()
        XCTAssertEqual(nodeAsked, 0)
    }

    func testTheKeptHashesAnswerHeldUnlistedOrClearInOneRead() {
        let hash = String(repeating: "ab", count: 32)
        func kept() -> Bitkit.LightningService.KeptLdkAttempt {
            service.keptLdkAttempt(paymentHash: hash, asksNode: false)
        }
        markNeverListed()
        XCTAssertEqual(kept(), .unlisted)

        service.recordLdkAttempt(paymentHash: hash)
        XCTAssertEqual(kept(), .held)

        service.forgetLdkAttempts()
        service.railAttemptsStore.set(1, forKey: Self.listedAtKey)
        XCTAssertEqual(kept(), .clear)
    }

    func testASparkOnlySendIsRefusedAfterAWipeUntilTheNodeListsItsPayments() async {
        service.forgetLdkAttempts()

        await assertRefused()
        XCTAssertEqual(nodeAsked, 0)
    }

    func testAnInvoiceTheNodeSentBeforeTheHandOverIsNotSentOverSpark() async throws {
        let service = service
        let hash = try invoiceHash
        spark.whilePreparing = { service.recordLdkAttempt(paymentHash: hash) }

        await assertRefused()
    }

    func testAnInvoiceTheNodeListsWhileSparkPreparesIsNotSentOverSpark() async throws {
        let service = service
        let paid = try nodeSend(invoiceHash, at: 1)
        // With a channel an ordinary send asks the node.
        channelCount = 1
        spark.whilePreparing = {
            // The starting node's list, which an ordinary send of the invoice reads and keeps.
            service.nodePayments = { [paid] }
            _ = try? await service.send(bolt11: Self.invoice)
        }

        await assertRefused()
    }

    func testAnInvoiceFromBeforeARestoreIsStillRefused() async {
        // The restore is a second after the invoice was made.
        snapshotAppDefaults("channelCount", WalletViewModel.satsWithoutSparkKey, "lastSparkMove", "sparkMoveBeforeBalances")
        service.markSparkHistoryUnseeded()
        spark.sendStatus = .succeeded

        // An ordinary send asks the node, which lists nothing, so Spark's operators decide.
        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Expected nothing to be sent")
        } catch {
            XCTAssertTrue((error as? Bitkit.ChannelFreeRailSendRefused)?.isRestoredInvoiceUnverified == true, "\(error)")
        }
        XCTAssertEqual(nodeAsked, 1)
        XCTAssertEqual(spark.sends, 0)
    }

    func testARestoreForgetsWhatWasKnownOfTheNodeSoItsNextListingAddsEverySend() async throws {
        snapshotAppDefaults("channelCount", WalletViewModel.satsWithoutSparkKey, "lastSparkMove", "sparkMoveBeforeBalances")
        UserDefaults.standard.set(0, forKey: "channelCount")
        UserDefaults.standard.set([0, 0, 0], forKey: WalletViewModel.satsWithoutSparkKey)
        UserDefaults.standard.set("earlier", forKey: "lastSparkMove")
        UserDefaults.standard.set("older", forKey: "sparkMoveBeforeBalances")
        service.storedChannelCount = { UserDefaults.standard.object(forKey: "channelCount") as? Int }
        let listedAt = 1_000_000
        service.railAttemptsStore.set(listedAt, forKey: Self.listedAtKey)
        service.railAttemptsStore.set(true, forKey: Bitkit.LightningService.ldkAttemptsSeededKey)
        XCTAssertTrue(sparkAlone())

        service.markSparkHistoryUnseeded()

        XCTAssertNil(UserDefaults.standard.object(forKey: "channelCount"))
        XCTAssertNil(UserDefaults.standard.object(forKey: WalletViewModel.satsWithoutSparkKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: "lastSparkMove"))
        XCTAssertNil(UserDefaults.standard.object(forKey: "sparkMoveBeforeBalances"))
        XCTAssertFalse(sparkAlone())
        let older = String(repeating: "cd", count: 32)
        XCTAssertEqual(service.keptLdkAttempt(paymentHash: older, asksNode: true), .unlisted)
        XCTAssertEqual(service.keptLdkAttempt(paymentHash: older, asksNode: false), .unlisted)
        let paid = [nodeSend(older, at: UInt64(listedAt - 2 * 86400))]
        service.nodePayments = { paid }
        _ = try await service.send(bolt11: Self.invoice)

        XCTAssertTrue(service.hasLdkAttempt(paymentHash: older))
    }

    func testAnInvoiceListedWhileSparkPreparesAnOrdinarySendIsNotSentOverSpark() async throws {
        let service = service
        // Stamped now, as the send's own listing comes first and the next one adds only what changed since about then.
        let paid = try nodeSend(invoiceHash, at: UInt64(service.now().timeIntervalSince1970))
        channelCount = 1
        spark.whilePreparing = {
            // Another send of the invoice reads the node's list, which keeps it.
            service.nodePayments = { [paid] }
            _ = try? await service.send(bolt11: Self.invoice)
        }

        do {
            _ = try await service.send(bolt11: Self.invoice)
            XCTFail("Expected nothing to be sent")
        } catch {}
        XCTAssertTrue(try service.hasLdkAttempt(paymentHash: invoiceHash))
        XCTAssertEqual(spark.sends, 0)
    }

    func testANodeListingMakesTheKeptHistoryComplete() async throws {
        markNeverListed()
        XCTAssertFalse(service.sparkAloneCovers(amountSats: 20))
        let paid = (0 ..< 3).map { nodeSend(String(format: "%064x", $0), at: UInt64($0)) }
        service.nodePayments = { paid }

        _ = try await service.send(bolt11: Self.invoice)

        XCTAssertTrue(service.sparkAloneCovers(amountSats: 20))
    }

    func testAListingOfManySendsKeepsThemAll() async throws {
        markNeverListed()
        let paid = (0 ..< 1000).map { nodeSend(String(format: "%064x", $0), at: UInt64($0)) }
        service.nodePayments = { paid }

        _ = try await service.send(bolt11: Self.invoice)

        let service = service
        XCTAssertTrue(paid.allSatisfy { service.hasLdkAttempt(paymentHash: $0.id) })
        XCTAssertTrue(service.sparkAloneCovers(amountSats: 20))
    }

    func testAListingKeepsNoOnchainSend() async throws {
        markNeverListed()
        let hash = String(repeating: "ab", count: 32)
        let txid = String(repeating: "cd", count: 32)
        let onchain = LDKNode.PaymentDetails(
            id: txid, kind: .onchain(txid: txid, status: .unconfirmed), amountMsat: 20000, feePaidMsat: nil, direction: .outbound,
            status: .succeeded, latestUpdateTimestamp: 1
        )
        let paid = [onchain, nodeSend(hash, at: 1)]
        service.nodePayments = { paid }

        _ = try await service.send(bolt11: Self.invoice)

        XCTAssertTrue(service.hasLdkAttempt(paymentHash: hash))
        XCTAssertFalse(service.hasLdkAttempt(paymentHash: txid))
        XCTAssertTrue(service.sparkAloneCovers(amountSats: 20))
    }

    func testAListingKeepsAPaidInvoiceUntilItExpires() async throws {
        markNeverListed()
        let oldest = try nodeSend(invoiceHash, bolt11: Self.invoice, at: 0)
        let paid = [oldest] + (1 ... 500).map { nodeSend(String(format: "%064x", $0), at: UInt64($0)) }
        service.nodePayments = { paid }

        _ = try? await service.send(bolt11: Self.invoice)

        XCTAssertTrue(try service.hasLdkAttempt(paymentHash: invoiceHash))
    }

    func testSparkPaysAloneOnlyOnceItCanListItsPayments() async throws {
        // The wipes forget what an earlier test left and this run's readiness, and with them what the app keeps about Spark.
        try keepSparkRecords()
        keepExitReminders()
        let noticeKey = "sparkNoticeSyncAfter.\(Env.networkName).\(SparkManager.shared.walletIndex)"
        let otherKey = "sparkNoticeSyncAfter.\(Env.networkName).97"
        snapshotAppDefaults("transfers", noticeKey, otherKey)
        let manager = SparkManager.shared
        let previous = manager.sdk
        let history = service.channelFreePaymentHistory
        defer { service.channelFreePaymentHistory = history }
        manager.sdk = nil
        try await manager.wipe(walletIndex: 97)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: otherKey)
        for key in ["transfers", "sparkOptimizationActivityAt", "sparkPendingContactWithdrawal", "sparkSentDeposits", noticeKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        SparkManager.pendingCrossChainSend = nil
        let previousStatus = service.status
        defer { service.setCachedStatusForTesting(previousStatus) }
        service.setCachedStatusForTesting(nil)
        let info = InfoSdk()
        manager.sdk = info
        await manager.refreshState()

        XCTAssertTrue(manager.isReady)
        XCTAssertNil(manager.readySendableSats, "No sync ended in this run")
        XCTAssertFalse(manager.canPayAlone)
        XCTAssertFalse(manager.isBalanceSettled)
        XCTAssertFalse(manager.isSpendingSettledForNotice)
        XCTAssertFalse(PaykitAutomaticPayments.areSpendingRailsSettledNow())
        let beforeSync = await PaykitAutomaticPayments.isBalanceConfirmedShortNow(100_001)
        XCTAssertFalse(beforeSync)

        await manager.onSdkEvent(.synced)

        XCTAssertTrue(manager.canPayAlone)
        XCTAssertNotNil(manager.readySendableSats)
        XCTAssertTrue(manager.isBalanceSettled)
        XCTAssertTrue(manager.isSpendingSettledForNotice)
        XCTAssertEqual(PaykitAutomaticPayments.areSpendingRailsSettledNow(), manager.isSupported)
        service.channelFreeRail = manager
        let available = manager.readySendableSats ?? 0
        XCTAssertGreaterThan(available, 0)
        let enough = await PaykitAutomaticPayments.isBalanceConfirmedShortNow(available)
        let short = await PaykitAutomaticPayments.isBalanceConfirmedShortNow(available + 1)
        XCTAssertFalse(enough)
        XCTAssertEqual(short, manager.isSupported)
        // A fee limit counted on top is compared with the whole balance.
        XCTAssertGreaterThan(100_000, available)
        XCTAssertTrue(PaykitAutomaticPayments.canPayWithFeeNow(100_000))
        XCTAssertFalse(PaykitAutomaticPayments.canPayWithFeeNow(100_001))
        await checkArrivingDeposit(manager, info: info)

        // The marker is long expired by wall time, but this balance read can still predate the claim.
        UserDefaults.standard.set(670.0, forKey: "sparkOptimizationActivityAt")
        XCTAssertFalse(manager.isBalanceSettled, "A sync starting in the last second of the grace period is inconclusive")
        info.syncedAt = 1001
        await manager.refreshState()
        XCTAssertTrue(manager.isBalanceSettled)
        UserDefaults.standard.removeObject(forKey: "sparkOptimizationActivityAt")
        await checkOptimizationNotices(manager, info: info, key: noticeKey)

        UserDefaults.standard.set(Data([0]), forKey: "sparkPendingContactWithdrawal")
        XCTAssertFalse(manager.isSpendingSettledForNotice)
        XCTAssertFalse(PaykitAutomaticPayments.areSpendingRailsSettledNow())
        let uncertain = await PaykitAutomaticPayments.isBalanceConfirmedShortNow(available + 1)
        XCTAssertFalse(uncertain)
        UserDefaults.standard.removeObject(forKey: "sparkPendingContactWithdrawal")

        let listener = manager.eventHandler()
        try? await manager.wipe(walletIndex: 97)
        await listener(.autoOptimization(optimizationEvent: .failed(error: "late")))
        XCTAssertNil(UserDefaults.standard.object(forKey: otherKey))
        XCTAssertEqual(UserDefaults.standard.double(forKey: noticeKey), 1000)
        manager.sdk = previous
    }

    private func checkArrivingDeposit(_ manager: SparkManager, info: InfoSdk) async {
        let settledDuringRead = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        info.whileListingPayments = {
            let isSettled = manager.isBalanceSettled
            settledDuringRead.withLock { $0.append(isSettled) }
        }
        await manager.onSdkEvent(.newDeposits(newDeposits: []))
        XCTAssertEqual(settledDuringRead.withLock { $0 }, [false], "The read the deposit asked for hasn't succeeded yet")
        XCTAssertTrue(manager.isBalanceSettled)

        // A read that began before the event says nothing of the deposit, so the event asks for one more.
        let settledAtReads = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let event = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        info.whileListingPayments = {
            let isSettled = manager.isBalanceSettled
            let isFirstRead = settledAtReads.withLock { reads in
                reads.append(isSettled)
                return reads.count == 1
            }
            guard isFirstRead else { return }
            // The event waits for the running read, so the read must not wait for the event.
            let told = Task { await manager.onSdkEvent(.unclaimedDeposits(unclaimedDeposits: [])) }
            event.withLock { $0 = told }
            for _ in 0 ..< 1000 where manager.isBalanceSettled {
                await Task.yield()
            }
        }
        await manager.refreshState()
        await event.withLock { $0 }?.value
        info.whileListingPayments = nil
        XCTAssertEqual(settledAtReads.withLock { $0 }, [true, false], "One more read, not yet settled while it runs")
        XCTAssertTrue(manager.isBalanceSettled)
    }

    private func checkOptimizationNotices(_ manager: SparkManager, info: InfoSdk, key: String) async {
        let defaults = UserDefaults.standard
        func feed(_ event: AutoOptimizationEvent) async {
            await manager.onSdkEvent(.autoOptimization(optimizationEvent: event))
        }

        await feed(.skipped)
        XCTAssertTrue(manager.isSpendingSettledForNotice)
        await feed(.started(totalRounds: 1))
        XCTAssertFalse(manager.isSpendingSettledForNotice)
        XCTAssertNotNil(defaults.object(forKey: key), "A process exit may be the only interruption")
        await feed(.skipped)
        XCTAssertTrue(manager.isSpendingSettledForNotice)
        for terminal in [AutoOptimizationEvent.completed, .skipped] {
            await feed(.started(totalRounds: 1))
            await feed(.roundCompleted(currentRound: 1, totalRounds: 1))
            await manager.refreshState()
            await feed(terminal)
            XCTAssertFalse(manager.isSpendingSettledForNotice, "The balance was read during the swap")
            XCTAssertLessThanOrEqual(defaults.double(forKey: key), Date().timeIntervalSince1970)
        }

        for interruption in [AutoOptimizationEvent.failed(error: "offline"), .cancelled] {
            await feed(.started(totalRounds: 1))
            await feed(interruption)
            let deadline = defaults.double(forKey: key)
            XCTAssertGreaterThan(deadline, Date().timeIntervalSince1970)
            await feed(.skipped)
            await feed(.started(totalRounds: 1))
            await feed(.completed)
            XCTAssertEqual(defaults.double(forKey: key), deadline)
            XCTAssertNil(defaults.object(forKey: "sparkOptimizationActivityAt"))
            XCTAssertFalse(manager.isSpendingSettledForNotice)
        }

        // Only the persisted timestamp survives a restart, with no active run to finish.
        defaults.set(1000.0, forKey: key)
        info.syncedAt = 1000
        await manager.refreshState()
        await feed(.skipped)
        XCTAssertFalse(manager.isSpendingSettledForNotice)
        await feed(.started(totalRounds: 1))
        await feed(.started(totalRounds: 1))
        await feed(.skipped)
        XCTAssertEqual(defaults.double(forKey: key), 1000)
        XCTAssertFalse(manager.isSpendingSettledForNotice)
        info.syncedAt = 1001
        info.syncError = .network(message: "offline")
        await manager.refreshState()
        XCTAssertFalse(manager.isSpendingSettledForNotice)
        info.syncError = nil
        await manager.refreshState()
        XCTAssertTrue(manager.isSpendingSettledForNotice)
        XCTAssertTrue(manager.canPayAlone)
    }

    func testTheChannelCountIsKeptAsReadAndNeverAcrossAWipe() {
        let previous = UserDefaults.standard.object(forKey: "channelCount")
        defer { UserDefaults.standard.set(previous, forKey: "channelCount") }
        let wipes = service.wipeCount

        service.keepChannelCount(1, readAfterWipes: wipes)
        XCTAssertEqual(UserDefaults.standard.object(forKey: "channelCount") as? Int, 1)

        service.clearCache()
        UserDefaults.standard.removeObject(forKey: "channelCount")
        service.keepChannelCount(1, readAfterWipes: wipes)
        XCTAssertNil(UserDefaults.standard.object(forKey: "channelCount"))
    }

    func testAPaymentSparkAloneMadeEndsWhileTheNodeQueueIsBusy() async throws {
        let release = DispatchSemaphore(value: 0)
        let blocked = expectation(description: "The node queue is busy")
        let hold: @Sendable () throws -> Void = {
            blocked.fulfill()
            release.wait()
        }
        Task.detached { try? await Bitkit.ServiceQueue.background(.ldk, hold) }
        defer { release.signal() }
        await fulfillment(of: [blocked], timeout: 10)
        let hash = try invoiceHash
        var attempt = PaykitMethodAttempt(
            attemptId: "spark-alone", endpoint: PaykitBitcoin.lightningBolt11, payload: Self.invoice, amountValue: "0.0000002",
            rail: .lightning, createdAtMs: 1
        )
        attempt.paymentHash = hash
        let contacts = ActivityService.sentPaymentContacts
        defer { contacts.forget(payment: hash) }

        let ended = expectation(description: "Paid and linked")
        let paid = attempt
        Task {
            do { _ = try await sendOnSparkOnly() } catch { XCTFail("\(error)") }
            await PaykitAppOutcomeEffects.live.link(paid, to: "pubkycontact")
            ended.fulfill()
        }
        await fulfillment(of: [ended], timeout: 10)

        XCTAssertEqual(contacts.contact(forPayment: hash), "pubkycontact", "Kept for the row written later")
    }

    func testAnAutomaticPaymentWaitsUntilSparkListedItsPayments() {
        let previous = service.status
        defer { service.setCachedStatusForTesting(previous) }
        service.setCachedStatusForTesting(NodeStatus(
            isRunning: true,
            currentBestBlock: BestBlock(blockHash: String(repeating: "0", count: 64), height: 1),
            latestLightningWalletSyncTimestamp: nil,
            latestOnchainWalletSyncTimestamp: nil,
            latestFeeRateCacheUpdateTimestamp: nil,
            latestRgsSnapshotTimestamp: nil,
            latestPathfindingScoresSyncTimestamp: nil,
            latestNodeAnnouncementBroadcastTimestamp: nil,
            latestChannelMonitorArchivalHeight: nil
        ))

        spark.listsPayments = false
        XCTAssertFalse(PaykitAutomaticPayments.canPayNow(20), "Spark would refuse it, and it would be the user's")

        spark.listsPayments = true
        XCTAssertTrue(PaykitAutomaticPayments.canPayNow(20))
    }

    func testAPaymentSparkAlreadyMadeIsToldWithoutTheNodesList() async throws {
        service.nodePayments = {
            try? await Task.sleep(for: .seconds(30))
            return nil
        }
        _ = try await sendOnSparkOnly()
        spark.payments = try [Bitkit.ChannelFreeRailPayment(paymentHash: invoiceHash, direction: .outbound, status: .succeeded, preimage: nil)]

        let settled = try await WalletViewModel().waitForLightningPayment(hash: invoiceHash, timeoutSeconds: 5, onTimeout: { _ in })

        try XCTAssertEqual(settled.paymentHash, invoiceHash)
    }

    func testASendNewerThanTheLastListingIsKeptByTheNextOne() async throws {
        channelCount = 1
        let listedAt = 1_000_000
        service.railAttemptsStore.set(listedAt, forKey: Self.listedAtKey)
        let newer = String(repeating: "ab", count: 32)
        let older = String(repeating: "cd", count: 32)
        let paid = [nodeSend(older, at: UInt64(listedAt - 2 * 86400)), nodeSend(newer, at: UInt64(listedAt - 3600))]
        service.nodePayments = { paid }

        _ = try await service.send(bolt11: Self.invoice)

        XCTAssertTrue(service.hasLdkAttempt(paymentHash: newer))
        XCTAssertFalse(service.hasLdkAttempt(paymentHash: older), "Only the first listing adds old sends")
    }

    func testTheFirstListingAfterAWipeKeepsOldPaidSends() async throws {
        service.forgetLdkAttempts()
        XCTAssertFalse(service.sparkAloneCovers(amountSats: 20))
        let hash = String(repeating: "ab", count: 32)
        let paid = [nodeSend(hash, at: 0)]
        service.nodePayments = { paid }

        _ = try await service.send(bolt11: Self.invoice)

        XCTAssertTrue(service.hasLdkAttempt(paymentHash: hash))
        XCTAssertTrue(service.sparkAloneCovers(amountSats: 20))
    }

    func testAListingThatCrossesAWipeWritesNothing() async {
        channelCount = 1
        let hash = String(repeating: "ab", count: 32)
        let paid = [nodeSend(hash, at: 0)]
        let service = service
        service.nodePayments = {
            service.forgetLdkAttempts()
            service.railAttemptsStore.removeObject(forKey: Bitkit.LightningService.ldkAttemptsSeededKey)
            return paid
        }

        _ = try? await service.send(bolt11: Self.invoice)

        XCTAssertFalse(service.hasLdkAttempt(paymentHash: hash))
        XCTAssertFalse(service.sparkAloneCovers(amountSats: 20))
    }

    func testAWipeThatFindsNoFolderForgetsTheSendsToo() async throws {
        try service.recordLdkAttempt(paymentHash: invoiceHash)

        try await service.wipeStorage(walletIndex: 97)

        XCTAssertFalse(try service.hasLdkAttempt(paymentHash: invoiceHash))
    }

    /// Asked before a code with this invoice is paid from Savings or a hardware wallet, which says whether it was paid. The node
    /// isn't running, so the hashes kept of its sends answer for it.
    func testAnInvoiceWasSentWhereARecordShowsItAndWasntOnlyWhereEveryRecordCanTell() async throws {
        let hash = try invoiceHash
        func activity(_ status: BitkitCore.PaymentState, _ type: BitkitCore.PaymentType = .sent) -> () throws -> Activity? {
            let activity = Activity.lightning(LightningActivity(
                walletId: WalletScope.default, id: hash, txType: type, status: status, value: 20, fee: 0, invoice: Self.invoice,
                message: "", timestamp: 1, preimage: nil, contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
            ))
            return { activity }
        }
        func onSpark(_ status: LDKNode.PaymentStatus) -> [Bitkit.ChannelFreeRailPayment] {
            [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: status, preimage: nil)]
        }
        let unreadable: () throws -> Activity? = { throw CancellationError() }
        let cases: [(String, EarlierLightningPayment?, () -> Void)] = [
            ("never sent", .unsent, {}),
            ("a sent activity", .paid, { self.recorded = activity(.succeeded) }),
            ("a pending activity", .pending, { self.recorded = activity(.pending) }),
            ("a failed activity", .unsent, { self.recorded = activity(.failed) }),
            ("a received activity", .unsent, { self.recorded = activity(.succeeded, .received) }),
            ("the activity not read", nil, { self.recorded = unreadable }),
            ("the activity not read, paid over Spark", .paid, {
                self.recorded = unreadable
                self.spark.payments = onSpark(.succeeded)
            }),
            ("a kept node send", .pending, { self.service.recordLdkAttempt(paymentHash: hash) }),
            ("node sends not all kept", nil, { self.markNeverListed() }),
            ("node sends not all kept, paid over Spark", .paid, {
                self.markNeverListed()
                self.spark.payments = onSpark(.succeeded)
            }),
            ("node sends not all kept, pending over Spark", .pending, {
                self.markNeverListed()
                self.spark.payments = onSpark(.pending)
            }),
            ("a sent activity, node sends not all kept", .paid, {
                self.recorded = activity(.succeeded)
                self.markNeverListed()
            }),
            ("paid over Spark", .paid, { self.spark.payments = onSpark(.succeeded) }),
            ("pending over Spark", .pending, { self.spark.payments = onSpark(.pending) }),
            ("failed over Spark", .unsent, { self.spark.payments = onSpark(.failed) }),
        ]
        for (name, expected, arrange) in cases {
            service.forgetRailAttempts()
            service.forgetLdkAttempts()
            service.railAttemptsStore.set(1, forKey: Self.listedAtKey)
            recorded = { nil }
            spark.payments = []
            arrange()

            let readActivity: (String) async throws -> Activity? = { id in
                XCTAssertEqual(id, hash)
                return try self.recorded()
            }
            let earlier = await service.earlierPayment(bolt11: Self.invoice, paymentHash: hash, activity: readActivity)
            let wasSent = await service.wasSent(bolt11: Self.invoice, paymentHash: hash, activity: readActivity)

            XCTAssertEqual(earlier, expected, name)
            XCTAssertEqual(wasSent, expected.map { $0 != .unsent }, name)
        }
        XCTAssertEqual(nodeAsked, 0)
        XCTAssertEqual(spark.sends, 0)
    }

    /// Its address doesn't expire with it, and Spark's list can lack a send from before the restore. The node runs, and what one
    /// of the two knows counts also where the other can't tell.
    func testAnExpiredInvoiceFromBeforeARestoreIsToldByTheNodeAndSparksOperators() async throws {
        snapshotAppDefaults("channelCount", WalletViewModel.satsWithoutSparkKey, "lastSparkMove", "sparkMoveBeforeBalances")
        defer { service.clearEventCallback() }
        service.markSparkHistoryUnseeded()
        service.railAttemptsStore.set(1, forKey: Self.listedAtKey)
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: Self.invoice)
        let expired = Date(timeIntervalSince1970: TimeInterval(invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds()) + 1)
        service.now = { expired }
        let hash = try invoiceHash
        let (pending, paid) = ([nodeSend(hash, at: 0, status: .pending)], [nodeSend(hash, at: 0)])
        let cases: [(String, EarlierLightningPayment?, () -> Void)] = [
            ("Spark isn't connected", nil, { self.service.channelFreeRail = nil }),
            ("Spark isn't connected, pending on the node", .pending, {
                self.service.channelFreeRail = nil
                self.service.nodePayments = { pending }
            }),
            ("Spark isn't connected, paid on the node", .paid, {
                self.service.channelFreeRail = nil
                self.service.nodePayments = { paid }
            }),
            ("its operators show it as paid", .paid, { self.spark.sendStatus = .succeeded }),
            ("its operators show it as pending", .pending, { self.spark.sendStatus = .pending }),
            ("its operators show it as paid, the node can't tell", .paid, {
                self.spark.sendStatus = .succeeded
                self.service.nodePayments = { nil }
                self.service.railAttemptsStore.removeObject(forKey: Bitkit.LightningService.ldkAttemptsSeededKey)
            }),
            ("its operators show it as paid, the node doesn't answer", .paid, {
                self.spark.sendStatus = .succeeded
                self.service.nodePayments = {
                    try? await Task.sleep(for: .seconds(60))
                    return nil
                }
            }),
            ("Spark lists it as paid", .paid, {
                self.spark.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .succeeded, preimage: nil)]
            }),
            ("Spark reports it as paid after its answer, while the node still looks", .paid, {
                self.service.nodePayments = {
                    await self.eventually("Spark was asked its last question") { self.spark.transferLooks > 0 }
                    self.service.emitChannelFreeRailEvent(
                        .paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 0)
                    )
                    return []
                }
            }),
            ("its operators show it as failed", .unsent, { self.spark.sendStatus = .failed }),
            ("its operators show no send", .unsent, {}),
        ]
        for (name, expected, arrange) in cases {
            service.channelFreeRail = spark
            service.forgetRailAttempts()
            service.forgetLdkAttempts()
            service.nodePayments = { [] }
            spark.payments = []
            spark.sendStatus = nil
            spark.transferLooks = 0
            arrange()

            let answer = await withDeadline(.seconds(10)) { [service] in
                await service.earlierPayment(bolt11: Self.invoice, paymentHash: hash, asksNode: true, activity: { _ in nil })
            }

            guard let earlier = answer else {
                XCTFail("No answer in time: \(name)")
                continue
            }
            XCTAssertEqual(earlier, expected, name)
        }
    }

    /// Asked before a hardware wallet signs and before a code leaves Lightning. A look that is cut off gives no answer.
    func testAPaymentReportedWhileTheLookTakesTooLongCountsAsPaid() async throws {
        snapshotAppDefaults("channelCount", WalletViewModel.satsWithoutSparkKey, "lastSparkMove", "sparkMoveBeforeBalances")
        defer { service.clearEventCallback() }
        service.markSparkHistoryUnseeded()
        let hash = try invoiceHash
        let invoice = Self.decodedInvoice(hash)
        let report = { [service] in
            service.emitChannelFreeRailEvent(.paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 0))
        }
        var beforeAnswer: () -> Void = {}
        let look = { [service] (bolt11: String, paymentHash: String) async -> EarlierLightningPayment? in
            let answer = await service.earlierPayment(bolt11: bolt11, paymentHash: paymentHash, asksNode: true, activity: { _ in nil })
            beforeAnswer()
            return answer
        }
        var operations = ScanPaymentOperations.live(lightningService: service)
        operations.earlierPayment = look
        operations.wasSent = { bolt11, paymentHash in await look(bolt11, paymentHash).map { $0 != .unsent } }
        operations.wasSentLimit = .seconds(2)
        let cases: [(String, () -> Void)] = [
            ("the node answers too late", {
                self.service.nodePayments = {
                    await self.eventually("Spark was asked its last question") { self.spark.transferLooks > 0 }
                    report()
                    try? await Task.sleep(for: .seconds(60))
                    return []
                }
            }),
            ("Spark's operators answer too late", {
                self.spark.whileAskingOperators = {
                    report()
                    try? await Task.sleep(for: .seconds(60))
                }
            }),
            ("reported once the look was through", { beforeAnswer = report }),
        ]
        func openApp(_ arrange: () -> Void) -> AppViewModel {
            service.forgetRailAttempts()
            service.forgetLdkAttempts()
            service.nodePayments = { [] }
            spark.whileAskingOperators = nil
            spark.transferLooks = 0
            beforeAnswer = {}
            arrange()
            return AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(), scanPaymentOperations: operations)
        }
        for (name, arrange) in cases {
            let signing = openApp(arrange)
            let funding = MockHwFunding()
            let signer = HwFundingSigner(
                funding: funding, connecting: MockHwConnecting(), feeRateProvider: { 1 }, addressProvider: { "bcrt1qcode" }, timeouts: (5, 5, 5)
            )
            await assertThrowsAsync(name) {
                _ = try await signer.prepareSignedPayment(
                    walletId: "trezor:test-wallet", address: "bcrt1qcode", sats: 20, satsPerVByte: 1,
                    beforeSigning: { try await signing.checkHardwareCode(invoice, in: nil, isShown: { true }) }
                )
            }
            XCTAssertEqual(funding.signCalls, 0, name)
            XCTAssertEqual(signing.hardwareCodeRefusal?.earlier, .paid, name)

            let leaving = openApp(arrange)
            leaving.scannedLightningInvoice = invoice
            leaving.scannedOnchainInvoice = BitkitCore.OnChainInvoice(
                address: "bcrt1qcode", amountSatoshis: 20, label: nil, message: nil, params: nil
            )
            leaving.selectedWalletToPayFrom = .lightning
            let stays = await leaving.staysOnLightning()
            XCTAssertTrue(stays, name)
            XCTAssertEqual(leaving.wasSentBefore, true, name)
            XCTAssertNil(leaving.scannedOnchainInvoice, name)
        }
    }

    /// By the hashes kept of its sends, while the node runs.
    func testAHardwareWalletDoesntPayACodeWhoseSendIsKept() async throws {
        let hash = try invoiceHash
        // The service keeps the rail of an attempt for the whole run, so the noted one has a hash of its own.
        let toldHash = String(repeating: "7", count: 64)
        var codeHash = hash
        defer { service.noteAttempt(on: .ldk, paymentHash: toldHash) }
        let failedOnNode = [nodeSend(hash, at: 0, status: .failed)]
        let silence: () async -> Void = { try? await Task.sleep(for: .seconds(60)) }
        let silenceNode = {
            self.service.nodePayments = {
                await silence()
                return nil
            }
        }
        var operations = ScanPaymentOperations.live(lightningService: service)
        operations.earlierPayment = { [service] bolt11, paymentHash in
            await service.earlierPayment(bolt11: bolt11, paymentHash: paymentHash, asksNode: true, activity: { _ in nil })
        }
        let look = operations.earlierPayment
        operations.wasSent = { bolt11, paymentHash in await look(bolt11, paymentHash).map { $0 != .unsent } }
        operations.wasSentLimit = .seconds(2)
        let cases: [(String, EarlierLightningPayment?, () -> Void)] = [
            ("sent over the node, which is silent", .pending, {
                self.service.recordLdkAttempt(paymentHash: hash)
                silenceNode()
            }),
            ("sent over Spark, which is silent", .pending, {
                self.service.recordRailAttempt(paymentHash: hash)
                self.spark.whileListing = silence
            }),
            ("the node lists it as failed, Spark is silent", nil, {
                self.service.recordLdkAttempt(paymentHash: hash)
                self.service.nodePayments = { failedOnNode }
                self.spark.whileListing = silence
            }),
            ("Spark lists it as failed, the node is silent", nil, {
                self.service.recordRailAttempt(paymentHash: hash)
                self.spark.payments = [Bitkit.ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .failed, preimage: nil)]
                silenceNode()
            }),
            ("the node lists none", nil, { self.service.recordLdkAttempt(paymentHash: hash) }),
            ("never sent, both are silent", nil, {
                silenceNode()
                self.spark.whileListing = silence
            }),
            ("the node told of a failure, maybe an earlier one's, and is silent", .pending, {
                codeHash = toldHash
                self.service.recordLdkAttempt(paymentHash: toldHash)
                self.service.noteAttempt(on: .ldk, paymentHash: toldHash)
                self.service.noteNodeFailure(.paymentFailed(paymentId: toldHash, paymentHash: toldHash, reason: .routeNotFound))
                silenceNode()
            }),
        ]
        for (name, refusal, arrange) in cases {
            codeHash = hash
            service.forgetRailAttempts()
            service.forgetLdkAttempts()
            service.nodePayments = { [] }
            spark.payments = []
            spark.whileListing = nil
            arrange()
            let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(), scanPaymentOperations: operations)

            var isAllowed = true
            do {
                try await app.checkHardwareCode(Self.decodedInvoice(codeHash), in: nil, isShown: { true })
            } catch {
                isAllowed = false
            }
            XCTAssertEqual(isAllowed, refusal == nil, name)
            XCTAssertEqual(app.hardwareCodeRefusal?.earlier, refusal, name)
            guard refusal != nil else { continue }

            // The ordinary Send still can't tell, and keeps the code's address
            app.scannedLightningInvoice = Self.decodedInvoice(codeHash)
            app.scannedOnchainInvoice = BitkitCore.OnChainInvoice(
                address: "bcrt1qcode", amountSatoshis: 20, label: nil, message: nil, params: nil
            )
            app.selectedWalletToPayFrom = .lightning
            _ = await app.staysOnLightning()
            XCTAssertNil(app.wasSentBefore, name)
            XCTAssertNotNil(app.scannedOnchainInvoice, name)
        }
    }

    /// The node answered before it began, and Spark after.
    func testAHardwareWalletDoesntPayACodeWhoseSendBeganWhileSparkWasAsked() async throws {
        let hash = try invoiceHash
        markNeverListed()
        spark.whileListing = {
            // Set as the node's listing is taken in, so the send comes after it
            await self.eventually("The node's list was taken in") { self.service.hasCompleteLdkAttempts }
            self.service.recordLdkAttempt(paymentHash: hash)
        }
        var looks: [EarlierLightningPayment?] = []
        var operations = ScanPaymentOperations.live(lightningService: service)
        operations.earlierPayment = { [service] bolt11, paymentHash in
            let answer = await service.earlierPayment(bolt11: bolt11, paymentHash: paymentHash, asksNode: true, activity: { _ in nil })
            looks.append(answer)
            return answer
        }
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(), scanPaymentOperations: operations)

        await assertThrowsAsync {
            try await app.checkHardwareCode(Self.decodedInvoice(hash), in: nil, isShown: { true })
        }
        XCTAssertEqual(looks, [.unsent], "The look began before the send")
        XCTAssertEqual(app.hardwareCodeRefusal?.earlier, .pending)
    }

    private static func decodedInvoice(_ hash: String) -> BitkitCore.LightningInvoice {
        BitkitCore.LightningInvoice(
            bolt11: invoice, paymentHash: hash.hexaData, amountSatoshis: 20, timestampSeconds: 0, expirySeconds: 3600, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
    }

    private func markNeverListed() {
        service.railAttemptsStore.removeObject(forKey: Self.listedAtKey)
    }

    private func nodeSend(
        _ hash: String, bolt11: String? = nil, at seconds: UInt64, status: LDKNode.PaymentStatus = .succeeded
    ) -> LDKNode.PaymentDetails {
        LDKNode.PaymentDetails(
            id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: bolt11),
            amountMsat: 20000, feePaidMsat: nil, direction: .outbound, status: status, latestUpdateTimestamp: seconds
        )
    }

    /// A Spark SDK that read a balance, but ended no wallet sync.
    private final class InfoSdk: BreezSdk, @unchecked Sendable {
        var syncedAt: UInt64 = 1000
        var syncError: BreezSdkSpark.SyncError?
        var whileListingPayments: (@MainActor () async -> Void)?

        init() {
            super.init(noPointer: NoPointer())
        }

        @available(*, unavailable)
        required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
            fatalError("init(unsafeFromRawPointer:) has not been implemented")
        }

        override func getInfo(request _: GetInfoRequest) async throws -> GetInfoResponse {
            GetInfoResponse(
                identityPubkey: "02", balanceSats: 100_000, tokenBalances: [:], recoverableFundsSats: 0, lastSyncError: syncError,
                lastSyncedAt: syncedAt
            )
        }

        override func listUnclaimedDeposits(request _: ListUnclaimedDepositsRequest) async throws -> ListUnclaimedDepositsResponse {
            ListUnclaimedDepositsResponse(deposits: [])
        }

        override func listPayments(request _: ListPaymentsRequest) async throws -> ListPaymentsResponse {
            await whileListingPayments?()
            return ListPaymentsResponse(payments: [])
        }

        override func disconnect() async throws {}
    }

    private func assertRefused(file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await sendOnSparkOnly()
            XCTFail("Expected nothing to be sent", file: file, line: line)
        } catch {}
        XCTAssertEqual(spark.sends, 0, file: file, line: line)
    }
}
