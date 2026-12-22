@testable import Bitkit
import BitkitCore
import LDKNode
import os
import enum Paykit.MethodOutcome
import struct Paykit.MethodPayment
import XCTest

/// Paykit payments from savings and from a hardware wallet, over the wallet's own send journal and a fake node.
@MainActor
final class PaykitOnchainRailTests: XCTestCase {
    private let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
    private let coin = OnchainSendInput(txid: String(repeating: "ef", count: 32), vout: 0)

    private var suite: String!
    private var defaults: UserDefaults!
    private var sends: PaykitRailOnchainSends!
    private var node: PreparedAttemptNodeMock!
    private var journal: MemoryAttemptStore!
    private var chain: FakeChain!
    private var tags: MemoryPaymentTags!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suite = "PaykitOnchainRailTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        sends = PaykitRailOnchainSends(defaults: defaults)
        node = PreparedAttemptNodeMock()
        node.amount = 1500
        node.miningFee = 300
        node.inputs = [coin]
        node.result = .accepted(txid: node.txid)
        journal = MemoryAttemptStore()
        chain = FakeChain()
        tags = MemoryPaymentTags()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: Savings

    func testAPaymentSpendsExactlyThePickedCoinsWithItsTags() async throws {
        let txid = try await send(PaykitSavingsChoice(coins: [coin]), tags: ["Rent"])

        XCTAssertEqual(txid, node.txid)
        XCTAssertEqual(node.lastInputs, [coin])
        XCTAssertEqual(node.lastMax, false)
        XCTAssertEqual(node.broadcasts, 1)
        XCTAssertEqual(journal.snapshot().first?.followupContext?.tags, ["Rent"])
    }

    func testNoOtherCoinsPayWhatThePickedOnesCant() async {
        node.inputs = [coin, OnchainSendInput(txid: String(repeating: "cd", count: 32), vout: 2)]
        await assertNotSent("on-chain send not prepared") { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }

        node.onPrepare = { throw URLError(.cannotParseResponse) }
        await assertNotSent("on-chain send not prepared", attemptId: "attempt-2") {
            _ = try await self.send(PaykitSavingsChoice(coins: [self.coin]), attemptId: "attempt-2")
        }

        XCTAssertEqual(node.broadcasts, 0)
    }

    func testEverythingIsSentOnlyWhileItIsTheAmountPaykitReports() async throws {
        node.amount = 1501
        await assertNotSent("on-chain send not prepared") { _ = try await self.send(PaykitSavingsChoice(sendMax: true)) }
        XCTAssertEqual(node.broadcasts, 0, "More arrived since the review")

        node.amount = 1500
        _ = try await send(PaykitSavingsChoice(sendMax: true), attemptId: "attempt-2")
        XCTAssertEqual(node.lastMax, true)
        XCTAssertNil(node.lastInputs)
        XCTAssertEqual(node.broadcasts, 1)
    }

    func testARequestThatExpiresWhileItsBroadcastIsQueuedIsNotPaid() async {
        await PaykitRailCancellation.$request.withValue(.expiringAfterOneCheck()) {
            await assertNotSent("cancelled") { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
        }

        XCTAssertEqual(node.broadcasts, 0)
        XCTAssertEqual(journal.snapshot().count, 0, "It holds back no later payment")
    }

    func testNothingLeavesSavingsWhileAnEarlierPaymentIsOpen() async throws {
        let earlier = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: nil, orderId: nil, address: "bcrt1qoriginal",
            amountSats: 1000, isMaxAmount: false, status: .unknown, txid: String(repeating: "ab", count: 32)
        )
        try journal.save([earlier])

        await assertNotSent(PaykitPaymentRefusal.earlierSendOpen.rawValue) { _ = try await self.send(PaykitSavingsChoice()) }

        XCTAssertEqual(node.broadcasts, 0)
        XCTAssertEqual(journal.snapshot(), [earlier])
    }

    /// Spark synced and lists nothing, as also when that sync couldn't read what the wallet paid before the restore.
    func testARestoredWalletPaysARequestOnlyAtAnAddressNobodyPaid() async throws {
        let plans = PaykitPaymentPlans()
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore())
        var plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 7, savingsFeeCapSats: 300)
        plan.paysFor = "request-1"
        plan.coins = [LDKNode.OutPoint(txid: coin.txid, vout: coin.vout)]
        let cases: [(attemptId: String, isUsed: @Sendable () throws -> Bool, reason: String?)] = [
            ("attempt-1", { throw URLError(.notConnectedToInternet) }, "payment history unavailable"),
            ("attempt-2", { true }, PaykitPaymentRefusal.addressAlreadyPaid.rawValue),
            ("attempt-3", { false }, nil),
        ]

        for (attemptId, isUsed, reason) in cases {
            let reads = PaykitOnchainReads(
                payments: { [] }, outputs: { _ in nil }, mayLackWithdrawals: { true }, isUsed: { _ in try isUsed() }
            )
            let method = PaykitWalletPaymentMethod(rails: rails(reads: reads, plans: plans), journal: journal)
            let outcome = try await plans.during(plan) {
                try await method.pay(payment: MethodPayment(
                    endpoint: "btc-regtest-p2wpkh", payload: address, amount: PaykitBitcoin.amount(sats: 1500), attemptId: attemptId,
                    paymentReference: nil
                ))
            }
            XCTAssertEqual(outcome == .failed, reason != nil, attemptId)
            XCTAssertEqual(try journal.attempt(attemptId)?.failureReason, reason)
            XCTAssertEqual(node.broadcasts, reason == nil ? 1 : 0, attemptId)
        }

        let known = PaykitOnchainReads(payments: { [] }, outputs: { _ in nil }, isUsed: { _ in true })
        let isPaid = try await rails(reads: known).hasPaid(address: address)
        XCTAssertFalse(isPaid, "A wallet that has its whole history goes by that")
    }

    func testAnElectrumServerThatNeverAnswersEndsTheLookupBeforePaykitStopsWaiting() async throws {
        let reads = PaykitOnchainReads(
            payments: { [] }, outputs: { _ in nil }, mayLackWithdrawals: { true },
            isUsed: { _ in
                // As bitkit-core's lookup, which goes on when its task is cancelled.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 5) { continuation.resume(returning: false) }
                }
            },
            lookupTimeout: .milliseconds(50)
        )
        XCTAssertLessThan(PaykitOnchainReads.live(.shared).lookupTimeout, .seconds(30))

        let start = ContinuousClock.now
        do {
            _ = try await rails(reads: reads).hasPaid(address: address)
            XCTFail("Expected no answer")
        } catch is PaykitRailUnavailable {}

        XCTAssertLessThan(ContinuousClock.now - start, .seconds(4))
    }

    func testARestoredWalletPaysNoRequestUntilItsNodeSyncedAndKnowsWhatItPaid() async throws {
        let isSynced = OSAllocatedUnfairLock(initialState: false)
        let address = address
        let payment = LDKNode.PaymentDetails(
            id: "aa", kind: .onchain(txid: "aa", status: .unconfirmed), amountMsat: 1_500_000, feePaidMsat: 0, direction: .outbound,
            status: .succeeded, latestUpdateTimestamp: 1
        )
        let output = LDKNode.TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: address, value: 1500, n: 0)
        // The node lists nothing before its first sync, rather than failing.
        let reads = PaykitOnchainReads(
            payments: { isSynced.withLock { $0 } ? [payment] : [] }, outputs: { _ in [output] }, hasSynced: { isSynced.withLock { $0 } }
        )
        let plans = PaykitPaymentPlans()
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore())
        let method = PaykitWalletPaymentMethod(rails: rails(reads: reads, plans: plans), journal: journal)
        var plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 7, savingsFeeCapSats: 300)
        plan.paysFor = "request-1"

        for (attemptId, isSyncedNow, reason) in [
            ("attempt-1", false, "payment history unavailable"), ("attempt-2", true, PaykitPaymentRefusal.addressAlreadyPaid.rawValue),
        ] {
            isSynced.withLock { $0 = isSyncedNow }
            let outcome = try await plans.during(plan) {
                try await method.pay(payment: MethodPayment(
                    endpoint: "btc-regtest-p2wpkh", payload: address, amount: PaykitBitcoin.amount(sats: 1500), attemptId: attemptId,
                    paymentReference: nil
                ))
            }
            XCTAssertEqual(outcome, .failed)
            XCTAssertEqual(try journal.attempt(attemptId)?.failureReason, reason)
        }
        XCTAssertEqual(node.broadcasts, 0)
    }

    // MARK: Spending

    func testNothingLeavesSpendingWhileAnEarlierWithdrawalSettles() async {
        let earlier = SparkManager.pendingContactWithdrawal
        defer { SparkManager.pendingContactWithdrawal = earlier }
        SparkManager.pendingContactWithdrawal = SparkContactWithdrawal(address: address, amountSats: 1500, contact: nil, startedAt: 1)

        await assertNotSent(PaykitPaymentRefusal.withdrawalSettling.rawValue, isRecorded: false) {
            _ = try await self.rails().sendOnchain(
                address: self.address, sats: 1500, satsPerVbyte: 2, viaSpending: true, maxFeeSats: 300, attemptId: "attempt-1",
                savings: PaykitSavingsChoice(), tags: []
            )
        }
    }

    func testASwapIsRecordedBeforeItIsCommittedAndWithItsIdBeforeItIsPaid() async throws {
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)

        await assertInDoubt { _ = try await self.swap(swaps) }

        XCTAssertEqual(swaps.steps, ["quote", "commit", "pay"])
        XCTAssertEqual(swaps.records.map(\.?.route), [.swap, .swap, .swap])
        XCTAssertEqual(swaps.records.map(\.?.swapId), [nil, nil, "swap-1"])
        XCTAssertEqual(swaps.maxFeeSats, 200, "What the swap's own fee leaves of the reviewed one")
        var status = try await rails(swaps).onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(status, .pending, "Its hold invoice was paid")
        swaps.claimed = node.txid
        status = try await rails(swaps).onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(status, .sent(txid: node.txid))
    }

    func testASwapsTagsAreItsHoldPayments() async throws {
        let holdHash = try XCTUnwrap(rails().paymentHash(bolt11: ChannelFreeRailTests.invoice))
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)
        swaps.holdInvoice = ChannelFreeRailTests.invoice
        swaps.payError = PreparedOnchainSendNotSubmitted(underlying: CancellationError())
        await assertNotSent("cancelled") { _ = try await self.swap(swaps) }
        XCTAssertEqual(tags.saved, [:])

        swaps.payError = nil
        await assertInDoubt { _ = try await self.swap(swaps, attemptId: "attempt-2") }
        XCTAssertEqual(tags.saved, [holdHash: ["Rent"]])

        // The payment that has the hold invoice may settle at any moment, and its activity then takes the tags kept for it.
        swaps.isAdmitted = false
        swaps.whilePaying = { [tags] in XCTAssertEqual(tags?.saved, [holdHash: ["Rent"]]) }
        swaps.payError = Bitkit.ChannelFreeRailSendRefused(reason: "")
        await assertNotSent("swap hold invoice refused", attemptId: "attempt-3") {
            _ = try await self.swap(swaps, attemptId: "attempt-3", tags: ["Food"])
        }
        XCTAssertEqual(tags.saved, [holdHash: ["Rent"]], "The payment that has the hold invoice keeps its own")

        swaps.isAdmitted = true
        swaps.whilePaying = nil
        swaps.payError = NodeError.DuplicatePayment(message: "")
        do {
            _ = try await swap(swaps, attemptId: "attempt-4", tags: ["Food"])
            XCTFail("The node has a payment of the hold invoice")
        } catch {
            XCTAssertEqual(tags.saved, [holdHash: ["Rent"]], "The payment the node has keeps its own")
        }
    }

    /// An app that ends here never comes back to the payment, so only its record tells whether money moved.
    func testASwapPaymentThatEndedBeforeItsHoldInvoiceWasPaidReadsAsNeverSent() async throws {
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)
        await assertInDoubt { _ = try await self.swap(swaps) }

        for (step, record) in zip(swaps.steps, swaps.records) {
            try sends.save("ended", XCTUnwrap(record))
            let status = try await rails(swaps).onchainSend(attemptId: "ended")
            XCTAssertEqual(status, step == "pay" ? .pending : .unsent, step)
        }
    }

    func testASwapThatIsNotPaidEndsAsNotSent() async {
        let refusals: [(String, (FakeSwaps) -> Void)] = [
            ("no swap route", { $0.debitSats = nil }),
            ("no swap route", { $0.debitSats = 1801 }),
            ("no swap route", { $0.commitError = URLError(.timedOut) }),
            ("cancelled", { $0.commitError = CancellationError() }),
            ("swap pays another amount or address", { $0.deliveredSats = 1499 }),
        ]
        for (index, (reason, prepare)) in refusals.enumerated() {
            let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)
            prepare(swaps)
            await assertNotSent(reason, attemptId: "attempt-\(index)") { _ = try await self.swap(swaps, attemptId: "attempt-\(index)") }
            XCTAssertFalse(swaps.steps.contains("pay"))
        }
    }

    // MARK: Hardware wallet

    func testASignedTransactionIsBroadcastAsItIs() async throws {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])

        let txid = try await broadcast(signed)

        XCTAssertEqual(txid, signed.txid)
        XCTAssertEqual(chain.broadcasts, [signed.bytes])
        let status = try await rails().onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(status, .sent(txid: signed.txid))
    }

    func testASignedTransactionThatProvablyNeverWentOutEndsAsNotSentAndCanBeBroadcastAgain() async throws {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        let refusals: [Error] = [
            BroadcastError.ElectrumError(errorDetails: "failed to connect to electrum: refused"),
            BroadcastError.InvalidTransaction(errorDetails: "bad"),
            PreparedOnchainSendNotSubmitted(underlying: URLError(.cancelled)),
        ]

        for (index, refusal) in refusals.enumerated() {
            chain.error = refusal
            await assertNotSent("signed transaction not broadcast", attemptId: "attempt-\(index)") {
                _ = try await self.broadcast(signed, attemptId: "attempt-\(index)")
            }
        }

        chain.error = nil
        let txid = try await broadcast(signed, attemptId: "attempt-again")
        XCTAssertEqual(txid, signed.txid)
    }

    func testASignedTransactionWhoseBroadcastIsUnansweredStaysInDoubtUntilTheChainShowsIt() async throws {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        chain.error = URLError(.networkConnectionLost)
        do {
            _ = try await broadcast(signed)
            XCTFail("A broadcast that may have gone out must not read as an outcome")
        } catch {
            XCTAssertTrue(error is PaykitRailInDoubt)
        }

        let unknown = try await rails().onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(unknown, .pending)

        chain.error = nil
        await assertNotSent("transaction of another payment", attemptId: "attempt-2", isRecorded: false) {
            _ = try await self.broadcast(signed, attemptId: "attempt-2")
        }
        XCTAssertEqual(chain.broadcasts.count, 1, "One transaction is never two payments")

        chain.isOut = true
        let sent = try await rails().onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(sent, .sent(txid: signed.txid))
    }

    func testASignedPaymentStoppedBeforeItsBroadcastReadsAsNeverSent() async throws {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        try sends.save("crashed", PaykitRailOnchainSend(route: .signed, address: address, sats: 1500, startedAt: 1))
        let crashed = try await rails().onchainSend(attemptId: "crashed")
        XCTAssertEqual(crashed, .unsent, "The transaction is noted right before it is broadcast")

        let request = PaykitReviewedRequest(expiresAtMs: nil)
        chain.whilePreparing = { request.close() }
        await PaykitRailCancellation.$request.withValue(request) {
            await assertNotSent("cancelled") { _ = try await self.broadcast(signed) }
        }
        XCTAssertTrue(chain.broadcasts.isEmpty, "Its request was cancelled meanwhile")
    }

    func testTheOutputsOfASignedTransactionAreRead() throws {
        let transaction = try SignedTransactionId.decode(
            "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300"
        )

        XCTAssertEqual(transaction.txid, "605fe246a6d51450ecff51ac3d0415f8824964e06a60ed6e186fa163cf1e9d4e")
        XCTAssertEqual(transaction.outputs, [
            SignedTransactionId.Output(script: "0014f066a63663b0d464b31a7a88619beae011c3fb7b", sats: 96577),
            SignedTransactionId.Output(script: "001483ea855bb508cb08ed9e8cf9152d8927871c19aa", sats: 1000),
        ])
    }

    // MARK: Helpers

    private func rails(
        _ swaps: FakeSwaps? = nil, reads: PaykitOnchainReads? = nil, plans: PaykitPaymentPlans = PaykitPaymentPlans()
    ) -> PaykitLivePaymentRails {
        let chain = chain!
        return PaykitLivePaymentRails(
            plans: plans,
            sends: sends,
            onchainReads: reads,
            signedSends: PaykitSignedSends(broadcast: { try await chain.broadcast($0, $1) }, isOut: { _, _ in chain.isOut }),
            swaps: swaps?.swaps,
            paymentTags: tags.seam,
            savingsSends: OnchainSendAttemptService(store: journal, localFollowup: NoFollowup()),
            savingsNode: node
        )
    }

    private func send(_ savings: PaykitSavingsChoice, attemptId: String = "attempt-1", tags: [String] = []) async throws -> String {
        try await rails().sendOnchain(
            address: address, sats: 1500, satsPerVbyte: 7, viaSpending: false, maxFeeSats: 300, attemptId: attemptId, savings: savings,
            tags: tags
        )
    }

    /// From spending without Spark, which isn't running here.
    private func swap(_ swaps: FakeSwaps, attemptId: String = "attempt-1", tags: [String] = ["Rent"]) async throws -> String {
        try await rails(swaps).sendOnchain(
            address: address, sats: 1500, satsPerVbyte: 2, viaSpending: true, maxFeeSats: 300, attemptId: attemptId,
            savings: PaykitSavingsChoice(), tags: tags
        )
    }

    private func assertInDoubt(line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("It read as an outcome", line: line)
        } catch {
            XCTAssertTrue(error is PaykitRailInDoubt, "\(error)", line: line)
        }
    }

    private func broadcast(_ signed: PaykitSignedTransaction, attemptId: String = "attempt-1") async throws -> String {
        try await rails().sendSigned(signed, address: address, sats: 1500, attemptId: attemptId)
    }

    private func assertNotSent(
        _ reason: String, attemptId: String = "attempt-1", isRecorded: Bool = true, line: UInt = #line, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("It was sent", line: line)
        } catch {
            XCTAssertEqual(error as? PaykitRailError, .notSent(reason), line: line)
        }
        if isRecorded {
            XCTAssertEqual(sends.send(attemptId)?.notSent, true, line: line)
        }
    }
}

private struct NoFollowup: OnchainSendLocalFollowupHandling {
    func save(_: OnchainSendAttempt) async throws -> OnchainActivity {
        throw OnchainSendAttemptError.localFollowupNotSaved
    }
}

/// A swap provider that records what the send's record said at each step.
private final class FakeSwaps: @unchecked Sendable {
    private let lock = NSLock()
    private let address: String
    private let sends: PaykitRailOnchainSends
    private var _steps: [(name: String, record: PaykitRailOnchainSend?)] = []
    /// What the quote takes in all; nil for no quote.
    var debitSats: UInt64? = 1600
    var deliveredSats: UInt64
    var commitError: Error?
    var holdInvoice = "hold"
    var payError: Error?
    /// Whether the wallet lets the hold invoice's payment go out, which can still fail with `payError` after that.
    var isAdmitted = true
    /// Runs as the hold invoice is paid.
    var whilePaying: (() -> Void)?
    var claimed: String?
    var maxFeeSats: UInt64?

    init(address: String, sats: UInt64, sends: PaykitRailOnchainSends) {
        self.address = address
        self.sends = sends
        deliveredSats = sats
    }

    var steps: [String] {
        lock.withLock { _steps.map(\.name) }
    }

    var records: [PaykitRailOnchainSend?] {
        lock.withLock { _steps.map(\.record) }
    }

    private func step(_ name: String) {
        let record = sends.send("attempt-1")
        lock.withLock { _steps.append((name, record)) }
    }

    var swaps: PaykitSwaps {
        PaykitSwaps(
            isEnabled: { true },
            quote: { [self] address, sats, _ in
                step("quote")
                return debitSats.map {
                    PubkySwapRouteQuote(
                        providerPubky: "", quoteId: "quote-1", endpoint: PaykitEndpoint(methodId: "", value: address), deliveredSat: sats,
                        lockSat: sats, debitSat: $0, serviceFeeSat: 0, providerOnchainFeeSat: 0, claimFeeSat: 0, totalFeeSat: 0, atomicity: "",
                        validUntilUnix: 0, providersQuoted: 1
                    )
                }
            },
            commit: { [self] _ in
                step("commit")
                if let commitError {
                    throw commitError
                }
                return PubkySwapRoutePayment(
                    swapId: "swap-1", invoice: holdInvoice, debitSat: debitSats ?? 0, deliveredSat: deliveredSats, destinationAddress: address,
                    htlcAddress: "", timeoutBlockHeight: 1, providerTakesWake: false
                )
            },
            payHoldInvoice: { [self] _, limit, onAdmitted in
                step("pay")
                maxFeeSats = limit
                if isAdmitted {
                    onAdmitted()
                }
                whilePaying?()
                if let payError {
                    throw payError
                }
            },
            claimTxid: { [self] _ in claimed },
            claimInBackground: { _, _ in }
        )
    }
}

private final class FakeChain: @unchecked Sendable {
    private let lock = NSLock()
    private var _broadcasts: [String] = []
    /// Thrown once the bytes are handed over.
    var error: Error?
    var isOut = false
    /// Runs before the last check.
    var whilePreparing: (() -> Void)?

    var broadcasts: [String] {
        lock.withLock { _broadcasts }
    }

    func broadcast(_ bytes: String, _ beforeDispatch: @escaping @MainActor @Sendable () async throws -> Void) async throws {
        whilePreparing?()
        _ = try await OnChainHwService.broadcastAtBoundary(beforeDispatch: beforeDispatch) {
            lock.withLock { _broadcasts.append(bytes) }
            if let error {
                throw error
            }
            return ""
        }
    }
}
