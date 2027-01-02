@testable import Bitkit
import BitkitCore
import enum BreezSdkSpark.SdkError
import LDKNode
import os
import struct Paykit.BillingPeriod
import struct Paykit.ListEndpoint
import enum Paykit.MethodOutcome
import struct Paykit.MethodPayment
import struct Paykit.OneTimeRequest
import enum Paykit.OneTimeRequestStatus
import struct Paykit.PeriodView
import struct Paykit.Recurrence
import struct Paykit.RecurringRequest
import enum Paykit.RecurringRequestStatus
import struct Paykit.RequestId
import SwiftUI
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

    func testAnAcceptedSavingsPaymentAsksOnceForALookAtTheChain() async throws {
        let live = rails()
        let looked = expectation(description: "a look at the chain")
        live.lookAtSavings = { looked.fulfill() }

        _ = try await live.sendOnchain(
            address: address, sats: 1500, satsPerVbyte: 7, viaSpending: false, swapProvider: nil, maxFeeSats: 300, attemptId: "attempt-1",
            savings: PaykitSavingsChoice(coins: [coin]), tags: []
        )

        await fulfillment(of: [looked], timeout: 5)
    }

    /// A status look-up settles an accepted send too, and must not start a sync each time.
    func testALookUpOfAnAcceptedSavingsPaymentAsksForNoLook() async throws {
        let txid = try await send(PaykitSavingsChoice(coins: [coin]))
        // As if the app ended before the record kept the txid, so the look-up settles the send from the journal
        XCTAssertTrue(sends.update("attempt-1") { $0.txid = nil })
        let live = rails()
        let looked = expectation(description: "a look at the chain")
        looked.isInverted = true
        live.lookAtSavings = { looked.fulfill() }

        let status = try await live.onchainSend(attemptId: "attempt-1")

        XCTAssertEqual(status, .sent(txid: txid))
        await fulfillment(of: [looked], timeout: 0.5)
    }

    /// Paykit asks about a payment until it has arrived, which must not start a sync each time.
    func testThePayeeLooksOnceForAPaymentTheWalletDoesntSee() async {
        let address = address
        func assertLooks(
            _ count: Int, _ payments: [LDKNode.PaymentDetails], to paidAddress: String? = nil, closes: Bool = false, _ name: String
        ) async {
            let output = LDKNode.TxOutput(
                scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: paidAddress ?? address, value: 1500, n: 0
            )
            let isOpen = OSAllocatedUnfairLock(initialState: true)
            let live = rails(reads: PaykitOnchainReads(
                payments: {
                    isOpen.withLock { $0 = !closes }
                    return payments
                },
                outputs: { _ in [output] }
            ))
            let looked = expectation(description: name)
            looked.isInverted = count == 0
            looked.expectedFulfillmentCount = max(count, 1)
            let lookedAgain = expectation(description: "\(name), once more")
            lookedAgain.isInverted = true
            let looks = OSAllocatedUnfairLock(initialState: 0)
            live.lookAtSavings = {
                let isAsked = looks.withLock { looks in
                    looks += 1
                    return looks <= max(count, 1)
                }
                (isAsked ? looked : lookedAgain).fulfill()
            }

            for attemptId in ["attempt-1", "attempt-1", "attempt-1", "attempt-2"] {
                live.lookForOnchain(address: address, attemptId: attemptId) { isOpen.withLock { $0 } }
            }

            await fulfillment(of: [looked], timeout: count == 0 ? 0.5 : 5)
            await fulfillment(of: [lookedAgain], timeout: 0.5)
        }

        await assertLooks(2, [], "one look for each payment")
        await assertLooks(2, [Self.unconfirmedPayment(.outbound)], "a payment of the wallet's own isn't the payer's")
        await assertLooks(0, [Self.unconfirmedPayment(.inbound)], "only its block is missing, which no look brings")
        let other = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
        await assertLooks(2, [Self.unconfirmedPayment(.inbound)], to: other, "a payment to another address isn't it")
        await assertLooks(0, [], closes: true, "the wallet closed while its payments were read")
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

    func testAPaymentThatEndsWhileItsBroadcastIsQueuedIsNotMade() async {
        for end in PaykitPaymentEnd.allCases {
            await end.afterOneCheck(isRecorded: true) {
                await assertNotSent("cancelled") { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
            }

            XCTAssertEqual(node.broadcasts, 0, "\(end)")
            XCTAssertEqual(journal.snapshot().count, 0, "\(end): it holds back no later payment")
        }
    }

    /// By then the record can be the next wallet's.
    func testASendWhoseWalletClosedIsNotRecorded() async throws {
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)
        let sends: [(String, () async throws -> String)] = [
            ("savings", { try await self.send(PaykitSavingsChoice(coins: [self.coin])) }),
            ("signed", { try await self.broadcast(.paying([(self.address, UInt64(1500))])) }),
            ("swap", { try await self.swap(swaps) }),
        ]
        for (name, send) in sends {
            await PaykitRailCancellation.$isWalletOpen.withValue({ false }) {
                await assertNotSent("cancelled", isRecorded: false) { _ = try await send() }
            }
            XCTAssertNil(defaults.object(forKey: PaykitRailOnchainSends.key), name)
        }
        XCTAssertEqual(node.broadcasts, 0)
        XCTAssertTrue(chain.broadcasts.isEmpty)
        XCTAssertEqual(swaps.steps, [])

        await PaykitPaymentEnd.walletCloses.afterOneCheck {
            await assertNotSent("cancelled", isRecorded: false) { _ = try await self.swap(swaps) }
        }
        XCTAssertEqual(swaps.steps, ["quote", "commit"], "It closed before the swap's hold invoice was paid")
        let status = try await rails(swaps).onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(status, .unsent)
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

    private func payment(_ attemptId: String) -> MethodPayment {
        MethodPayment(
            endpoint: "btc-regtest-p2wpkh", payload: address, amount: PaykitBitcoin.amount(sats: 1500), attemptId: attemptId,
            paymentReference: nil
        )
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
            let payment = payment(attemptId)
            let outcome = try await plans.during(plan.reviewed(for: payment)) { try await method.pay(payment: payment) }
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
            let payment = self.payment(attemptId)
            let outcome = try await plans.during(plan.reviewed(for: payment)) { try await method.pay(payment: payment) }
            XCTAssertEqual(outcome, .failed)
            XCTAssertEqual(try journal.attempt(attemptId)?.failureReason, reason)
        }
        XCTAssertEqual(node.broadcasts, 0)
    }

    /// The whole way of a request paid from savings whose broadcast was cut short: the same payment is sent again, or canceled,
    /// and the request is payable again only once the cancel's own transaction confirmed.
    func testAnInterruptedPaymentIsSentAgainAsTheSameOneOrPayableAgainOnlyOnceItsReleaseConfirmed() async throws {
        let original = node.txid
        let retried = String(repeating: "cd", count: 32)

        for isCanceled in [false, true] {
            try setUpWithError()
            let confirmed = OSAllocatedUnfairLock(initialState: [String]())
            let payment = InterruptedPayment()
            let plans = PaykitPaymentPlans()
            let methodJournal = PaykitMethodJournal(store: PaykitMemoryJournalStore())
            let method = PaykitWalletPaymentMethod(
                rails: rails(reads: PaykitOnchainReads(
                    payments: { confirmed.withLock { $0 }.map(Self.confirmedPayment) }, outputs: { _ in [] }
                ), plans: plans),
                journal: methodJournal
            )
            var plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 7, savingsFeeCapSats: 300)
            plan.paysFor = payment.request.id.journalKey
            plan.coins = [OutPoint(txid: coin.txid, vout: coin.vout)]
            node.result = .unknown(txid: original)
            let service = OnchainSendAttemptService(store: journal, localFollowup: NoFollowup())
            let wallet = ReleaseWalletMock()
            wallet.neverReached = false
            let retry = PaykitSavingsRetry(
                host: payment, journal: methodJournal, sends: sends,
                neverReachedNetwork: { try await wallet.onchainCandidatesNeverReachedNetwork($0) }
            )

            let first = self.payment("attempt-1")
            let interrupted = try await plans.during(plan.reviewed(for: first)) { try await method.pay(payment: first) }
            XCTAssertEqual(interrupted, .pending, "It may be out")
            let attempt = try XCTUnwrap(journal.snapshot().first)
            let context = OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
            var isOffered = await retry.isOffered(attempt)
            XCTAssertFalse(isOffered, "While it may be out, it is only waited for")

            wallet.neverReached = true
            isOffered = await retry.isOffered(attempt)
            XCTAssertTrue(isOffered, "The network has none of it")

            if isCanceled {
                try await OnchainFundingReleaseService(attemptService: service, paykitSends: sends, sparkExit: { _ in nil })
                    .abandonUnbroadcastOnchainPayment(context: context, wallet: wallet) { _ in }
                XCTAssertEqual(wallet.broadcasts, 1)
                var outcome = try await method.payment(attemptId: "attempt-1")
                XCTAssertEqual(outcome, .pending, "Its coins are still on their way back, so the payment could still confirm")

                confirmed.withLock { $0 = [wallet.releaseTxid] }
                outcome = try await method.payment(attemptId: "attempt-1")
                XCTAssertEqual(outcome, .failed, "The request is payable again")
                XCTAssertEqual(node.broadcasts, 1)
            } else {
                node.txid = retried
                node.result = .unknown(txid: retried)
                _ = try await service.retrySamePayment(using: node, context: context, satsPerVbyte: 9) { attempt, _ in
                    try await retry.authorize(attempt)
                }
                XCTAssertEqual(node.lastAddress, address)
                XCTAssertEqual(node.lastAmount, 1500)
                XCTAssertEqual(node.lastInputs, [coin], "The same coins, so only one of the two can confirm")
                XCTAssertEqual(node.broadcasts, 2)
                XCTAssertEqual(sends.send("attempt-1")?.retriedTxids, [original, retried])
                var outcome = try await method.payment(attemptId: "attempt-1")
                XCTAssertEqual(outcome, .pending)

                try journal.save([])
                confirmed.withLock { $0 = [retried] }
                outcome = try await method.payment(attemptId: "attempt-1")
                guard case .paid = outcome else { return XCTFail("The retry is the request's payment, also once the wallet moved on") }
                XCTAssertEqual(try methodJournal.attempt("attempt-1")?.txid, retried)
            }
        }
    }

    /// Another transaction took one of its coins, and could still drop out for the canceled one to confirm.
    func testAPaymentCanceledWhileACoinOfItWasSpentElsewhereIsPayableAgainOnlyOnceThatSpendConfirmed() async throws {
        let other = String(repeating: "12", count: 32)
        let coin = coin
        let confirmed = OSAllocatedUnfairLock(initialState: [String]())
        let methodJournal = PaykitMethodJournal(store: PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: "btc-regtest-p2wpkh", payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1
        )]))
        let method = PaykitWalletPaymentMethod(
            rails: rails(reads: PaykitOnchainReads(
                payments: { confirmed.withLock { $0 }.map(Self.confirmedPayment) }, outputs: { _ in [] },
                inputs: { $0 == other ? [coin] : nil }
            )),
            journal: methodJournal
        )
        node.result = .unknown(txid: node.txid)
        await assertInDoubt { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
        let attempt = try XCTUnwrap(journal.snapshot().first)
        let wallet = ReleaseWalletMock()
        wallet.spentElsewhere = true

        try await OnchainFundingReleaseService(
            attemptService: OnchainSendAttemptService(store: journal, localFollowup: NoFollowup()), paykitSends: sends, sparkExit: { _ in nil }
        ).abandonUnbroadcastOnchainPayment(
            context: OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid), wallet: wallet
        ) { _ in }
        XCTAssertEqual(wallet.broadcasts, 0)
        XCTAssertEqual(journal.snapshot().count, 0)
        var outcome = try await method.payment(attemptId: "attempt-1")
        XCTAssertEqual(outcome, .pending, "Nothing rules it out yet")

        confirmed.withLock { $0 = [other] }
        outcome = try await method.payment(attemptId: "attempt-1")
        XCTAssertEqual(outcome, .failed, "The request is payable again")
    }

    /// A cancel ends with two writes, the payment's record and the attempt that goes. The app can stop around either.
    func testACanceledPaymentIsPayableAgainAlsoWhenTheAppStoppedDuringTheCancel() async throws {
        let confirmed = OSAllocatedUnfairLock(initialState: [String]())
        let method = PaykitWalletPaymentMethod(
            rails: rails(reads: PaykitOnchainReads(
                payments: { confirmed.withLock { $0 }.map(Self.confirmedPayment) }, outputs: { _ in [] }, inputs: { _ in nil }
            )),
            journal: PaykitMethodJournal(store: PaykitMemoryJournalStore([PaykitMethodAttempt(
                attemptId: "attempt-1", endpoint: "btc-regtest-p2wpkh", payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1
            )]))
        )
        node.result = .unknown(txid: node.txid)
        await assertInDoubt { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
        let attempt = try XCTUnwrap(journal.snapshot().first)
        let context = OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
        let wallet = ReleaseWalletMock()

        var kept: [PaykitRailOnchainSend?] = []
        // Stopped before the attempt went, the next launch still has it and cancels again, stopped right after it went.
        for isAttemptGone in [false, true] {
            let store = StoppedAttemptStore(store: journal, savesTheLast: isAttemptGone)
            do {
                try await OnchainFundingReleaseService(
                    attemptService: OnchainSendAttemptService(store: store, localFollowup: NoFollowup()), paykitSends: sends, sparkExit: { _ in nil }
                ).abandonUnbroadcastOnchainPayment(context: context, wallet: wallet) { _ in }
                XCTFail("The app stopped before the cancel ended")
            } catch is StoppedAttemptStore.Stopped {}
            XCTAssertEqual(journal.snapshot().isEmpty, isAttemptGone)
            let outcome = try await method.payment(attemptId: "attempt-1")
            XCTAssertEqual(outcome, .pending, "Its coins are still on their way back")
            kept.append(sends.send("attempt-1"))
            wallet.knownTxids = [wallet.releaseTxid]
        }
        XCTAssertEqual(wallet.broadcasts, 1)
        XCTAssertEqual(kept.last, kept.first, "Canceling again changes nothing")

        confirmed.withLock { $0 = [wallet.releaseTxid] }
        let outcome = try await method.payment(attemptId: "attempt-1")
        XCTAssertEqual(outcome, .failed, "The request is payable again")
    }

    /// The payment stays open, as a transaction one server refused may still have got out.
    func testPaymentPendingSaysWhyTheNetworkRefusedARequestsTransaction() async throws {
        node.result = .rejected(txid: node.txid, reason: "min relay fee not met")
        await assertInDoubt { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }

        let attempts = OnchainSendAttemptService(store: journal, localFollowup: NoFollowup())
        let request = InterruptedPayment().request
        let send = PaykitSend(
            context: ContactPaymentContext(publicKey: request.payee, incomingPaymentRequest: request), sends: sends, attempts: attempts,
            rails: rails()
        )
        let payment = PaykitPayment(result: .outcome(.pending(attemptId: "attempt-1")), attempt: PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: "btc-regtest-p2wpkh", payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1
        ))
        let route = await send.route(after: payment)
        guard case let .onchainOperationPending(context) = route else { return XCTFail("Opened \(route)") }
        let shown = try await SendPendingScreen.loadOrdinaryPending(using: attempts, context: context, walletId: context.walletId)

        XCTAssertEqual(shown.attempt?.status, .rejected)
        XCTAssertEqual(
            SendPendingScreen.pendingMessage(of: shown.attempt, localFollowupUnavailable: shown.followupUnavailable),
            t("wallet__onchain_rejected_pending", variables: ["reason": "min relay fee not met"])
        )
    }

    func testAPaymentIsNotSentAgainOnceItsRequestEndedOrItIsBeingCanceled() async throws {
        let payment = InterruptedPayment()
        let methodJournal = PaykitMethodJournal(store: PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: "btc-regtest-p2wpkh", payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1,
            paysFor: payment.request.id.journalKey
        )]))
        node.result = .rejected(txid: node.txid, reason: "refused")
        await assertInDoubt { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
        var attempt = try XCTUnwrap(journal.snapshot().first)
        let retry = PaykitSavingsRetry(host: payment, journal: methodJournal, sends: sends, neverReachedNetwork: { _ in false })

        func assertOffered(_ expected: Bool, _ message: String, line: UInt = #line) async {
            let isOffered = await retry.isOffered(attempt)
            XCTAssertEqual(isOffered, expected, message, line: line)
            let isAuthorized = await (try? retry.authorize(attempt)) != nil
            XCTAssertEqual(isAuthorized, expected, message, line: line)
        }

        await assertOffered(true, "The network refused it")
        payment.requests = []
        await assertOffered(false, "Its request is gone")
        payment.requests = [payment.expired]
        await assertOffered(false, "Its request expired")
        payment.requests = [payment.divergent]
        await assertOffered(false, "Its request contradicts itself")
        payment.requests = [payment.request]
        attempt.releaseApproved = true
        await assertOffered(false, "Its coins are being taken back")
        attempt.releaseApproved = nil
        try methodJournal.update("attempt-1") { $0.state = .paid }
        await assertOffered(false, "It was paid")
        XCTAssertEqual(node.broadcasts, 1)
    }

    /// As on Bitkit 3.2. Nothing of it needs the identity that signed out.
    func testAPaymentWithoutARequestCanBeSentAgainAlsoAfterASignOut() async throws {
        let payment = InterruptedPayment()
        let (attempt, journalled) = try await interruptedAttempt(paysFor: nil)
        let retry = PaykitSavingsRetry(host: payment, journal: journalled, sends: sends, neverReachedNetwork: { _ in false })

        for error in [nil, PaykitRequestsError.walletUnavailable] {
            payment.readError = error
            let isOffered = await retry.isOffered(attempt)
            XCTAssertTrue(isOffered)
        }
    }

    /// The cancel stands beside the retry while the request is open, so neither may let the request be paid twice.
    func testBackingOutOfACancelKeepsTheRetryAndAnApprovedOneEndsItAlsoAfterARestart() async throws {
        let original = node.txid
        let retried = String(repeating: "cd", count: 32)
        let release = ReleaseWalletMock().releaseTxid

        for confirms in [release, original, retried] {
            try setUpWithError()
            let confirmed = OSAllocatedUnfairLock(initialState: [String]())
            let payment = InterruptedPayment()
            let (attempt, methodJournal) = try await interruptedAttempt(paysFor: payment.request.id.journalKey)
            let method = PaykitWalletPaymentMethod(
                rails: rails(reads: PaykitOnchainReads(
                    payments: { confirmed.withLock { $0 }.map(Self.confirmedPayment) }, outputs: { _ in [] }, inputs: { _ in nil }
                )),
                journal: methodJournal
            )
            let retry = PaykitSavingsRetry(host: payment, journal: methodJournal, sends: sends, neverReachedNetwork: { _ in true })
            let context = OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
            let wallet = ReleaseWalletMock()
            wallet.result = .unknown(txid: release)

            // Each reads the saved payment anew, as after a restart of the app.
            func cancel(isApproved: Bool) async throws {
                try await OnchainFundingReleaseService(
                    attemptService: OnchainSendAttemptService(store: journal, localFollowup: NoFollowup()), paykitSends: sends,
                    sparkExit: { _ in nil }
                ).abandonUnbroadcastOnchainPayment(context: context, wallet: wallet) { _ in
                    if !isApproved {
                        throw CancellationError()
                    }
                }
            }
            func sendAgain(as txid: String) async throws {
                node.txid = txid
                node.miningFee = 386 // 300 at 7 sat/vB
                node.result = .rejected(txid: txid, reason: "refused")
                _ = try await OnchainSendAttemptService(store: journal, localFollowup: NoFollowup())
                    .retrySamePayment(using: node, context: context, satsPerVbyte: 9) { attempt, _ in try await retry.authorize(attempt) }
            }

            do {
                try await cancel(isApproved: false)
                XCTFail("The user backed out at the fee")
            } catch is CancellationError {}
            var isOffered = try await retry.isOffered(XCTUnwrap(journal.snapshot().first))
            XCTAssertTrue(isOffered, "Backing out changed nothing")
            try await sendAgain(as: retried)
            XCTAssertEqual(node.broadcasts, 2)

            do {
                try await cancel(isApproved: true)
                XCTFail("Nobody answered the release")
            } catch OnchainSendAbandonError.releasePending {}
            try journal.save(JSONDecoder().decode([OnchainSendAttempt].self, from: JSONEncoder().encode(journal.snapshot())))
            isOffered = try await retry.isOffered(XCTUnwrap(journal.snapshot().first))
            XCTAssertFalse(isOffered, "Its coins are being taken back")
            do {
                try await sendAgain(as: String(repeating: "de", count: 32))
                XCTFail("A canceled payment went out again")
            } catch OnchainSendAttemptError.retryUnavailable {}
            XCTAssertEqual(node.broadcasts, 2)

            wallet.knownTxids = [release]
            try await cancel(isApproved: true)
            XCTAssertEqual(journal.snapshot(), [])
            XCTAssertEqual(wallet.broadcasts, 1)
            var outcome = try await method.payment(attemptId: "attempt-1")
            XCTAssertEqual(outcome, .pending, "Until the release confirmed, an earlier try still can")

            confirmed.withLock { $0 = [confirms] }
            outcome = try await method.payment(attemptId: "attempt-1")
            if confirms == release {
                XCTAssertEqual(outcome, .failed, "The request is payable again")
            } else {
                guard case .paid = outcome else { return XCTFail("\(confirms) paid the request, but it read as \(String(describing: outcome))") }
            }
            isOffered = await retry.isOffered(attempt)
            XCTAssertFalse(isOffered, "A payment that ended never goes out again")
        }
    }

    func testThePendingScreenOffersTheCancelAlsoWhileThePaymentCanBeSentAgain() async throws {
        let payment = InterruptedPayment()
        let (attempt, journalled) = try await interruptedAttempt(paysFor: payment.request.id.journalKey)
        let retry = PaykitSavingsRetry(host: payment, journal: journalled, sends: sends, neverReachedNetwork: { _ in false })
        let (retryButton, cancelButton) = (t("wallet__onchain_retry_original").lowercased(), t("wallet__onchain_abandon").lowercased())

        payment.requests = [payment.openUntilTomorrow]
        _ = await pendingText(of: attempt, retry: retry, with: [retryButton, cancelButton])

        payment.requests = [payment.expired]
        let text = await pendingText(of: attempt, retry: retry, with: [cancelButton])
        XCTAssertFalse(text.contains(retryButton), text)
    }

    /// A payment from savings that the network refused, and the journal that holds it.
    private func interruptedAttempt(paysFor: String?) async throws -> (OnchainSendAttempt, PaykitMethodJournal) {
        node.result = .rejected(txid: node.txid, reason: "refused")
        await assertInDoubt { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
        let methodJournal = PaykitMethodJournal(store: PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: "btc-regtest-p2wpkh", payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1,
            paysFor: paysFor
        )]))
        return try (XCTUnwrap(journal.snapshot().first), methodJournal)
    }

    /// What Send Pending shows of `attempt` once `offered` is there.
    private func pendingText(of attempt: OnchainSendAttempt, retry: PaykitSavingsRetry, with offered: [String]) async -> String {
        let screen = SendPendingScreen(
            paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, routingCacheResetAttempted: false,
            attemptService: OnchainSendAttemptService(store: journal, localFollowup: NoFollowup()),
            ordinaryPendingContext: OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid),
            paykitRetry: retry, navigationPath: .constant([])
        )
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: screen
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(ActivityListViewModel())
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(SheetViewModel())
            .environmentObject(WalletViewModel()))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        var text = ""
        await eventually("\(offered) is shown", timeout: .seconds(30), pollEvery: .milliseconds(100)) {
            text = (try? renderedText(window)) ?? ""
            return offered.allSatisfy(text.contains)
        }
        return text
    }

    /// Whatever became of the subscription, the period stays in the lists, as its payment may still confirm.
    func testASubscriptionsPaymentIsSentAgainOnlyWhileItsPeriodIsStillAskedFor() async throws {
        let payment = InterruptedPayment()
        let running = try XCTUnwrap(InterruptedPayment.period(.subscribed))
        let methodJournal = PaykitMethodJournal(store: PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: "btc-regtest-p2wpkh", payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1,
            paysFor: running.id.journalKey
        )]))
        node.result = .rejected(txid: node.txid, reason: "refused")
        await assertInDoubt { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
        let attempt = try XCTUnwrap(journal.snapshot().first)
        let retry = PaykitSavingsRetry(
            host: payment, journal: methodJournal, sends: sends, neverReachedNetwork: { _ in false }, openAttempt: { payment.attempt }
        )
        let cases: [(name: String, status: RecurringRequestStatus, isDivergent: Bool, isAskedFor: Bool)] = [
            ("running", .subscribed, false, true),
            ("ended", .ended, false, true),
            ("canceled", .cancelled, false, false),
            ("from a blocked payee", .blocked, false, false),
            ("contradicts itself", .subscribed, true, false),
            ("contradicts itself by its status", .divergent, false, false),
            ("contradicts itself and ended", .ended, true, false),
        ]

        for (name, status, isDivergent, isAskedFor) in cases {
            let period = try XCTUnwrap(InterruptedPayment.period(status, isDivergent: isDivergent), "\(name): it stays in the lists")
            XCTAssertEqual(period.id, running.id, name)
            XCTAssertEqual(period.status, .mayBePaid, name)
            payment.requests = [period]

            let isOffered = await retry.isOffered(attempt)
            XCTAssertEqual(isOffered, isAskedFor, name)
            let isAuthorized = await (try? retry.authorize(attempt)) != nil
            XCTAssertEqual(isAuthorized, isAskedFor, name)
            let isChecked = await (try? retry.submissionCheck(attempt)) != nil
            XCTAssertEqual(isChecked, isAskedFor, name)
        }
        XCTAssertEqual(node.broadcasts, 1)
    }

    /// The user may pay it on the phone that took over, and Paykit isn't asked when this one sends it again.
    func testAPaymentIsNotSentAgainWhileAnotherPhoneHasTheWallet() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let payment = InterruptedPayment()
        node.result = .rejected(txid: node.txid, reason: "refused")
        await assertInDoubt { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
        let attempt = try XCTUnwrap(journal.snapshot().first)

        for (name, paysFor) in [("a request", payment.request.id.journalKey), ("a contact", nil)] {
            let methodJournal = PaykitMethodJournal(store: PaykitMemoryJournalStore([PaykitMethodAttempt(
                attemptId: "attempt-1", endpoint: "btc-regtest-p2wpkh", payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1,
                paysFor: paysFor
            )]))
            let retry = PaykitSavingsRetry(
                host: payment, journal: methodJournal, sends: sends, neverReachedNetwork: { _ in false }, openAttempt: { payment.attempt }
            )
            let lastCheck = try await retry.submissionCheck(attempt)

            for isPaused in [false, true, false] {
                PaykitWalletPause.shared.set(isPaused)
                let isOffered = await retry.isOffered(attempt)
                XCTAssertEqual(isOffered, !isPaused, "\(name): offered")
                let isAuthorized = await (try? retry.authorize(attempt)) != nil
                XCTAssertEqual(isAuthorized, !isPaused, "\(name): authorized")
                XCTAssertEqual((try? lastCheck()) != nil, !isPaused, "\(name): right before the broadcast")
            }
        }
    }

    /// The transaction can wait for the node longer than its request stays payable.
    func testAPaymentSentAgainStaysHereOnceItsRequestEndsInTheNodesQueue() async throws {
        let (original, retried) = (node.txid, String(repeating: "cd", count: 32))
        let isExpired = OSAllocatedUnfairLock(initialState: false)
        let expiring = PaykitReviewedRequest(expiresAtMs: 2000, now: { isExpired.withLock { $0 } ? 2001 : 2000 })
        let cancelled = PaykitReviewedRequest(expiresAtMs: nil)
        let ends: [(PaykitReviewedRequest, (InterruptedPayment) -> Void)] = [
            (expiring, { _ in isExpired.withLock { $0 = true } }), (cancelled, { _ in cancelled.close() }),
            (PaykitReviewedRequest(expiresAtMs: nil), { $0.identity = nil }),
            // The app went to the background, and the wallet is still to close.
            (PaykitReviewedRequest(expiresAtMs: nil), { $0.attempt = $0.attempt.interrupted() }),
            // What no read of the feed has told yet.
            (PaykitReviewedRequest(expiresAtMs: nil), { $0.requests = [$0.paid] }),
            (PaykitReviewedRequest(expiresAtMs: nil), { $0.requests = [$0.expired] }),
            (PaykitReviewedRequest(expiresAtMs: nil), { $0.readError = URLError(.timedOut) }),
            (PaykitReviewedRequest(expiresAtMs: nil), { _ in PaykitWalletPause.shared.set(true) }),
        ]
        defer { PaykitWalletPause.shared.set(false) }

        for (reviewed, end) in ends {
            try setUpWithError()
            let payment = InterruptedPayment()
            payment.reviewed = reviewed
            let methodJournal = PaykitMethodJournal(store: PaykitMemoryJournalStore([PaykitMethodAttempt(
                attemptId: "attempt-1", endpoint: "btc-regtest-p2wpkh", payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1,
                paysFor: payment.request.id.journalKey
            )]))
            node.result = .rejected(txid: original, reason: "refused")
            await assertInDoubt { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
            let attempt = try XCTUnwrap(journal.snapshot().first)
            let retry = PaykitSavingsRetry(
                host: payment, journal: methodJournal, sends: sends, neverReachedNetwork: { _ in false }, openAttempt: { payment.attempt }
            )
            node.txid = retried
            node.result = .accepted(txid: retried)

            do {
                _ = try await OnchainSendAttemptService(store: journal, localFollowup: NoFollowup()).retrySamePayment(
                    using: node, context: OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: original),
                    satsPerVbyte: 9, beforeSubmission: retry.submissionCheck(attempt)
                ) { attempt, _ in
                    try await retry.authorize(attempt)
                    end(payment)
                }
                XCTFail("A payment of an ended request must not go out")
            } catch {
                guard case OnchainSendAttemptError.preDispatch(OnchainSendAttemptError.retryUnavailable) = error else {
                    return XCTFail("\(error)")
                }
            }

            XCTAssertEqual(node.broadcasts, 1, "Only the first try")
            XCTAssertEqual(journal.snapshot(), [attempt], "The transaction that never went out is dropped, the first one stays")
        }
    }

    func testAPaymentWhoseRequestCannotBeReadIsNotSentAgain() async throws {
        let payment = InterruptedPayment()
        payment.requests = []
        let methodJournal = PaykitMethodJournal(store: PaykitMemoryJournalStore())
        node.result = .rejected(txid: node.txid, reason: "refused")
        await assertInDoubt { _ = try await self.send(PaykitSavingsChoice(coins: [self.coin])) }
        let attempt = try XCTUnwrap(journal.snapshot().first)
        let retry = PaykitSavingsRetry(
            host: payment, journal: methodJournal, sends: sends, neverReachedNetwork: { _ in false }, openAttempt: { payment.attempt }
        )

        func isChecked() async -> Bool {
            await (try? retry.submissionCheck(attempt)) != nil
        }

        var hasCheck = await isChecked()
        XCTAssertFalse(hasCheck, "Its payment is unknown")
        _ = try methodJournal.begin(PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: "btc-regtest-p2wpkh", payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1,
            paysFor: payment.request.id.journalKey
        ))
        hasCheck = await isChecked()
        XCTAssertFalse(hasCheck, "Its request is unknown")
        payment.requests = [payment.request]
        hasCheck = await isChecked()
        XCTAssertTrue(hasCheck)

        payment.onRead = { payment.attempt = payment.attempt.interrupted() }
        let checkOfTheClosed = try await retry.submissionCheck(attempt)
        payment.onRead = nil
        XCTAssertThrowsError(try checkOfTheClosed(), "The wallet closed during the read and opened again")

        var hurried = retry
        hurried.lastReadLimit = .milliseconds(50)
        let lastCheck = try await hurried.submissionCheck(attempt)
        let isRead = OSAllocatedUnfairLock(initialState: false)
        payment.onRead = {
            try await Task.sleep(for: .seconds(2))
            isRead.withLock { $0 = true }
        }
        XCTAssertThrowsError(try lastCheck(), "The node's queue isn't held up for longer")
        XCTAssertFalse(isRead.withLock { $0 }, "It was refused before the read ended")
    }

    // MARK: Spending

    func testNothingLeavesSpendingWhileAnEarlierWithdrawalSettles() async {
        let earlier = SparkManager.pendingContactWithdrawal
        defer { SparkManager.pendingContactWithdrawal = earlier }
        SparkManager.pendingContactWithdrawal = SparkContactWithdrawal(address: address, amountSats: 1500, contact: nil, startedAt: 1)

        await assertNotSent(PaykitPaymentRefusal.withdrawalSettling.rawValue, isRecorded: false) {
            _ = try await self.rails().sendOnchain(
                address: self.address, sats: 1500, satsPerVbyte: 2, viaSpending: true, swapProvider: nil, maxFeeSats: 300, attemptId: "attempt-1",
                savings: PaykitSavingsChoice(), tags: []
            )
        }
    }

    /// Spark selects leaves again after an operator error, so a short balance can follow a withdrawal that went out.
    func testNoSwapPaysAWithdrawalSparkCallsShortOnceItsSendBegan() async {
        let earlier = SparkManager.pendingContactWithdrawal
        defer { SparkManager.pendingContactWithdrawal = earlier }
        let withdrawal = SparkContactWithdrawal(address: address, amountSats: 1500, contact: nil, startedAt: 1)
        SparkManager.pendingContactWithdrawal = withdrawal
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)

        do {
            try await SparkManager.sendJournaledWithdrawal(
                spends: SparkSpends { false },
                send: { throw SdkError.InsufficientFunds(tokenIdentifier: nil) },
                closeUnsent: { SparkManager.closeUnsentWithdrawal(withdrawal) },
                settleLater: {}
            )
            XCTFail("Spark called the balance short")
        } catch {
            XCTAssertNil(PaykitLivePaymentRails.sparkRefusal(error), "The payment stays in doubt")
        }

        await assertNotSent(PaykitPaymentRefusal.withdrawalSettling.rawValue, isRecorded: false) { _ = try await self.swap(swaps) }
        XCTAssertEqual(swaps.steps, [])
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

    func testAClaimedSwapHasTheOpenPaymentsLookedUp() async throws {
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)
        await assertInDoubt { _ = try await self.swap(swaps) }
        let onClaimed = try XCTUnwrap(swaps.onClaimed)

        try await assertLooksUpOpenAttempts { [node] in onClaimed(node.txid) }

        XCTAssertEqual(sends.send("attempt-1")?.txid, node.txid)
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
            ("spending route changed", { $0.debitSats = nil }),
            ("spending route changed", { $0.quoteError = URLError(.timedOut) }),
            ("cancelled", { $0.quoteError = CancellationError() }),
            ("fee above the reviewed fee", { $0.debitSats = 1801 }),
            ("fee above the reviewed fee", { $0.debitSats = 1750 }),
            ("no swap route", { $0.commitError = URLError(.timedOut) }),
            ("cancelled", { $0.commitError = CancellationError() }),
            ("swap pays another amount or address", { $0.deliveredSats = 1499 }),
            ("swap pays another amount or address", { $0.destinationAddress = "bcrt1qother" }),
        ]
        for (index, (reason, prepare)) in refusals.enumerated() {
            let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)
            prepare(swaps)
            await assertNotSent(reason, attemptId: "attempt-\(index)") { _ = try await self.swap(swaps, attemptId: "attempt-\(index)") }
            XCTAssertFalse(swaps.steps.contains("pay"))
        }
    }

    func testASwapComparesAddressesAsEverywhere() async {
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)
        swaps.destinationAddress = address.uppercased()

        await assertInDoubt { _ = try await self.swap(swaps) }

        XCTAssertEqual(swaps.steps.last, "pay")
    }

    func testAPaymentsOutputsCompareAddressesAsEverywhere() {
        let legacy = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
        let outputs = [(address, 1500), (legacy, 700)].map {
            LDKNode.TxOutput(scriptpubkey: "", scriptpubkeyType: nil, scriptpubkeyAddress: $0.0, value: $0.1, n: 0)
        }

        XCTAssertEqual(PaykitLivePaymentRails.paidSats(outputs, to: address.uppercased()), 1500)
        XCTAssertEqual(PaykitLivePaymentRails.paidSats(outputs, to: legacy), 700)
        XCTAssertEqual(PaykitLivePaymentRails.paidSats(outputs, to: legacy.lowercased()), 0)
    }

    func testASwapNeverCostsMoreThanTheReviewedFee() async {
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)
        swaps.debitSats = 1733
        await assertInDoubt { _ = try await self.swap(swaps) }
        XCTAssertEqual(swaps.maxFeeSats, 67, "233 sats for the swap and at most 67 for its hold invoice's routing make the 300 reviewed")

        swaps.debitSats = 1734
        await assertNotSent(PaykitLivePaymentRails.feeAboveReviewed, attemptId: "attempt-2") {
            _ = try await self.swap(swaps, attemptId: "attempt-2")
        }
        XCTAssertEqual(swaps.steps.suffix(2), ["pay", "quote"], "The dearer quote is never committed")
    }

    func testAReviewedSwapAsksOnlyItsProvider() async {
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)

        await assertInDoubt { _ = try await self.swap(swaps, provider: "reviewed") }

        XCTAssertEqual(swaps.providers, ["reviewed"])
    }

    func testNoSwapStandsInForAReviewedSparkWithdrawal() async {
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)

        await assertNotSent(PaykitPaymentRefusal.routeChanged.rawValue, isRecorded: false) {
            _ = try await self.swap(swaps, provider: nil)
        }

        XCTAssertEqual(swaps.steps, [])
    }

    func testAReviewedSwapIsNotPaidOnceSwapsAreOff() async {
        let swaps = FakeSwaps(address: address, sats: 1500, sends: sends)
        swaps.isEnabled = false

        await assertNotSent(PaykitPaymentRefusal.routeChanged.rawValue, isRecorded: false) { _ = try await self.swap(swaps) }

        XCTAssertEqual(swaps.steps, [])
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

    /// Core hands it over once per call, so a server's answer to the first one is about no earlier copy.
    func testASignedTransactionItsFirstServerRefusedForItsFeeOrTimeWasNotSent() async throws {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        let answers = [
            #""min relay fee not met""#, #""non-final""#, #""mempool min fee not met, 100 < 110""#,
            #"{"code":1,"message":"the transaction was rejected by network rules.\n\nmin relay fee not met\n[0200]"}"#,
            #""sendrawtransaction RPC error: {\"code\":-26,\"message\":\"min relay fee not met, 100 < 110\"}""#,
        ]

        for refusal in answers.map(Self.refusal(json:)) + [Bitkit.AppError(error: Self.refusal("non-final"))] {
            defaults.removeObject(forKey: PaykitRailOnchainSends.key)
            chain.error = refusal

            await assertNotSent("signed transaction not broadcast") { _ = try await self.broadcast(signed) }

            let status = try await rails().onchainSend(attemptId: "attempt-1")
            XCTAssertEqual(status, .unsent, "\(refusal)")
        }
    }

    func testAnyOtherRefusalOfASignedTransactionStaysInDoubtUntilTheChainShowsIt() async throws {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        let replacement = "insufficient fee, rejecting replacement \(signed.txid); new feerate 0.00001000 BTC/kvB <= old feerate 0.00002000 BTC/kvB"
        let refusals: [Error] = [
            "bad-txns-inputs-missingorspent", "sendrawtransaction RPC error -25: bad-txns-inputs-missingorspent", "txn-mempool-conflict",
            "txn-mempool-conflict, min relay fee not met", replacement, "transaction outputs already in utxo set", "min relay fee", "busy",
        ].map { Self.refusal($0) } + ["min relay fee not met", "no answer from the server"].map {
            BroadcastError.ElectrumError(errorDetails: "Broadcast failed: \($0)")
        } + [
            Self.refusal(json: "min relay fee not met"),
            BroadcastError.TaskError(errorDetails: #"Broadcast failed: Electrum server error: "min relay fee not met""#),
        ]

        for refusal in refusals + [Bitkit.AppError(error: Self.refusal("txn-mempool-conflict"))] {
            defaults.removeObject(forKey: PaykitRailOnchainSends.key)
            chain.isOut = false
            chain.error = refusal
            await assertInDoubt { _ = try await self.broadcast(signed) }

            let unknown = try await rails().onchainSend(attemptId: "attempt-1")
            XCTAssertEqual(unknown, .pending, "It or an earlier one of its payment may be out: \(refusal)")
            await assertNotSent("transaction of another payment", attemptId: "attempt-2", isRecorded: false) {
                _ = try await self.broadcast(signed, attemptId: "attempt-2")
            }

            chain.isOut = true
            let sent = try await rails().onchainSend(attemptId: "attempt-1")
            XCTAssertEqual(sent, .sent(txid: signed.txid))
        }
    }

    func testARefusalProvesNothingOnceAServerHadTheTransactionBefore() async throws {
        var signed = PaykitSignedTransaction.paying([(address, 1500)])
        signed.wasHandedOver = true
        chain.error = Self.refusal("min relay fee not met")

        await assertInDoubt { _ = try await self.broadcast(signed) }

        let status = try await rails().onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(status, .pending)
    }

    /// Without its record the app would take the transaction for one that may be out, as after a crash.
    func testARefusalThatCannotBeKeptLeavesThePaymentInDoubt() async {
        chain.error = Self.refusal("min relay fee not met")
        chain.whileBroadcasting = { [defaults] in defaults?.set(Data("unreadable".utf8), forKey: PaykitRailOnchainSends.key) }

        await assertInDoubt { _ = try await self.broadcast(.paying([(self.address, UInt64(1500))])) }
    }

    /// Paid again with the same coins at the same fee, a hardware wallet signs the very same transaction.
    func testARefusedTransactionCanPayALaterPaymentAndSettlesThatOneAlone() async throws {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        let refusal = Self.refusal("min relay fee not met")
        for (name, error, second) in [
            ("refused again", refusal, .unsent), ("accepted", nil, .sent(txid: signed.txid)),
            ("unanswered", URLError(.networkConnectionLost), .pending),
        ] as [(String, Error?, PaykitRailOnchainStatus)] {
            defaults.removeObject(forKey: PaykitRailOnchainSends.key)
            chain.isOut = false
            chain.error = refusal
            await assertNotSent("signed transaction not broadcast") { _ = try await self.broadcast(signed) }

            chain.error = error
            _ = try? await broadcast(signed, attemptId: "attempt-2")

            let status = try await rails().onchainSend(attemptId: "attempt-2")
            XCTAssertEqual(status, second, name)
            chain.isOut = true
            let first = try await rails().onchainSend(attemptId: "attempt-1")
            XCTAssertEqual(first, .unsent, name)
            XCTAssertNil(sends.send("attempt-1")?.candidateTxid, name)
        }
    }

    func testASignedPaymentStoppedBeforeItsBroadcastReadsAsNeverSent() async throws {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        try sends.save("crashed", PaykitRailOnchainSend(route: .signed, address: address, sats: 1500, startedAt: 1))
        let crashed = try await rails().onchainSend(attemptId: "crashed")
        XCTAssertEqual(crashed, .unsent, "The transaction is noted right before it is broadcast")

        for end in PaykitPaymentEnd.allCases {
            await end.afterOneCheck(isRecorded: true) {
                await assertNotSent("cancelled") { _ = try await self.broadcast(signed) }
            }
            XCTAssertTrue(chain.broadcasts.isEmpty, "\(end)")
        }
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

    private nonisolated static func unconfirmedPayment(_ direction: LDKNode.PaymentDirection) -> LDKNode.PaymentDetails {
        LDKNode.PaymentDetails(
            id: "aa", kind: .onchain(txid: "aa", status: .unconfirmed), amountMsat: 1_500_000,
            feePaidMsat: 0, direction: direction, status: .pending, latestUpdateTimestamp: 1
        )
    }

    private nonisolated static func confirmedPayment(_ txid: String) -> LDKNode.PaymentDetails {
        LDKNode.PaymentDetails(
            id: txid, kind: .onchain(txid: txid, status: .confirmed(blockHash: "", height: 1, timestamp: 1)), amountMsat: 1_500_000,
            feePaidMsat: 0, direction: .outbound, status: .succeeded, latestUpdateTimestamp: 1
        )
    }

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
            savingsNode: node,
            isNodeOn: { true }
        )
    }

    private func send(_ savings: PaykitSavingsChoice, attemptId: String = "attempt-1", tags: [String] = []) async throws -> String {
        try await rails().sendOnchain(
            address: address, sats: 1500, satsPerVbyte: 7, viaSpending: false, swapProvider: nil, maxFeeSats: 300, attemptId: attemptId,
            savings: savings, tags: tags
        )
    }

    /// From spending by the swap of `provider` the user reviewed; Spark isn't running here.
    private func swap(
        _ swaps: FakeSwaps, provider: String? = "provider", attemptId: String = "attempt-1", tags: [String] = ["Rent"]
    ) async throws -> String {
        try await rails(swaps).sendOnchain(
            address: address, sats: 1500, satsPerVbyte: 2, viaSpending: true, swapProvider: provider, maxFeeSats: 300, attemptId: attemptId,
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

    /// As Core reports what an Electrum server answered to the one broadcast.
    private static func refusal(json answer: String) -> Error {
        BroadcastError.ElectrumError(errorDetails: "Broadcast failed: Electrum server error: \(answer)")
    }

    private static func refusal(_ message: String) -> Error {
        refusal(json: "\"\(message)\"")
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

/// The wallet's requests while the payment of one is under way.
private final class InterruptedPayment: PaykitRequestsHost, @unchecked Sendable {
    let request = InterruptedPayment.request(expiresAtMs: nil)
    let expired = InterruptedPayment.request(expiresAtMs: 1)
    let openUntilTomorrow = InterruptedPayment.request(expiresAtMs: Date().addingTimeInterval(24 * 60 * 60).paykitMs)
    let divergent = InterruptedPayment.request(expiresAtMs: nil, isDivergent: true)
    let paid = InterruptedPayment.request(expiresAtMs: nil, status: .paid)
    lazy var requests = [request]
    /// Nil once the user signed out.
    var identity: Data? = Data([1])
    var readError: Error?
    /// Not on the main thread, which a check can hold up here.
    var onRead: (@Sendable () async throws -> Void)?
    /// The one its wallet opened in.
    var attempt = PaykitOpenAttempt()
    lazy var reviewed = PaykitReviewedRequest(expiresAtMs: nil)

    func review(_: PaykitIncomingRequest) -> PaykitReviewedRequest {
        reviewed
    }

    private static func request(
        expiresAtMs: UInt64?, isDivergent: Bool = false, status: OneTimeRequestStatus = .open
    ) -> PaykitIncomingRequest {
        let request = PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: expiresAtMs,
                status: status, held: nil, manualOnly: true, divergent: isDivergent, receipt: nil
            ),
            payee: "payee"
        )
        return request.shown(beingPaid: [request.id])
    }

    /// The first period of a subscription, whose payment may have gone out, as the lists show it.
    static func period(_ status: RecurringRequestStatus, isDivergent: Bool = false) -> PaykitIncomingRequest? {
        let period = BillingPeriod(startsAt: 0, endsAt: 86_400_000)
        var request = RecurringRequest(
            id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", acceptanceCreatedAtMs: 0, status: status,
            recurrence: Recurrence(every: 1, unit: .day, anchor: 0, startsAt: 0, endsAt: nil),
            periods: [PeriodView(
                record: Data([9]), billingPeriod: period, details: [], paid: false, mayBePaid: true, credited: false, receipt: nil, allowance: nil
            )]
        )
        request.divergent = isDivergent
        return PaykitIncomingRequest.requests(request, payee: "payee", payments: [], now: Date(paykitMs: 1))
            .first { $0.period == period }
    }

    func incomingRequests() async throws -> [PaykitIncomingRequest] {
        try await onRead?()
        if let readError {
            throw readError
        }
        return requests
    }

    func pay(_: RequestId, plan _: PaykitPaymentPlan) async throws -> PaykitPayment {
        throw PaykitRequestsError.walletUnavailable
    }

    func decline(_: RequestId) async throws {}
    func endSubscription(_: RequestId) async throws -> Bool {
        false
    }

    func sendRequest(
        to _: String, offer _: PaykitRequestOffer, note _: String, expiresAt _: Date?, as _: PaykitRequestSend
    ) async throws -> PaykitSentRequest {
        throw PaykitRequestsError.walletUnavailable
    }

    func sentRequests() async throws -> [PaykitSentRequest] {
        []
    }

    func cancelSentRequest(_: UUID) async throws -> Bool {
        false
    }
}

/// The app stops as the attempt goes, right before that write or, with `savesTheLast`, right after it.
private struct StoppedAttemptStore: OnchainSendAttemptStoring {
    struct Stopped: Error {}

    let store: MemoryAttemptStore
    let savesTheLast: Bool

    func load() throws -> [OnchainSendAttempt] {
        try store.load()
    }

    func save(_ attempts: [OnchainSendAttempt]) throws {
        if !attempts.isEmpty || savesTheLast {
            try store.save(attempts)
        }
        if attempts.isEmpty {
            throw Stopped()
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
    var quoteError: Error?
    var isEnabled = true
    var providers: [String?] = []
    var deliveredSats: UInt64
    /// The address the committed swap pays.
    var destinationAddress: String
    var commitError: Error?
    var holdInvoice = "hold"
    var payError: Error?
    /// Whether the wallet lets the hold invoice's payment go out, which can still fail with `payError` after that.
    var isAdmitted = true
    /// Runs as the hold invoice is paid.
    var whilePaying: (() -> Void)?
    var claimed: String?
    var onClaimed: ((_ txid: String) -> Void)?
    var maxFeeSats: UInt64?

    init(address: String, sats: UInt64, sends: PaykitRailOnchainSends) {
        self.address = address
        self.sends = sends
        destinationAddress = address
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
            isEnabled: { [self] in isEnabled },
            quote: { [self] address, sats, _, provider in
                step("quote")
                providers.append(provider)
                if let quoteError {
                    throw quoteError
                }
                return debitSats.map {
                    PubkySwapRouteQuote(
                        providerPubky: provider ?? "", quoteId: "quote-1", endpoint: PaykitEndpoint(methodId: "", value: address), deliveredSat: sats,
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
                    swapId: "swap-1", invoice: holdInvoice, debitSat: debitSats ?? 0, deliveredSat: deliveredSats,
                    destinationAddress: destinationAddress, htlcAddress: "", timeoutBlockHeight: 1, providerTakesWake: false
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
            claimInBackground: { [self] _, onClaimed in self.onClaimed = onClaimed }
        )
    }
}

private final class FakeChain: @unchecked Sendable {
    private let lock = NSLock()
    private var _broadcasts: [String] = []
    /// Thrown once the bytes are handed over.
    var error: Error?
    var whileBroadcasting: (() -> Void)?
    var isOut = false

    var broadcasts: [String] {
        lock.withLock { _broadcasts }
    }

    func broadcast(_ bytes: String, _ beforeDispatch: @escaping @MainActor @Sendable () async throws -> Void) async throws {
        _ = try await OnChainHwService.broadcastAtBoundary(beforeDispatch: beforeDispatch) {
            lock.withLock { _broadcasts.append(bytes) }
            whileBroadcasting?()
            if let error {
                throw error
            }
            return ""
        }
    }
}
