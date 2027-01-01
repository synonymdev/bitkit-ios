@testable import Bitkit
import XCTest

/// A savings payment of the exit's funding, marked before it goes out, while a stop may have lost its txid.
final class SparkExitSavingsSendTests: XCTestCase {
    private func started(earlierAttemptId: String? = nil, atHeight: UInt32? = nil) -> SparkExitRecord {
        var record = SparkExitFixtures.record()
        record.savingsSendStarted = .init(address: record.funding[0].address, atHeight: atHeight, earlierAttemptId: earlierAttemptId)
        return record
    }

    private func attempt(_ status: OnchainSendAttempt.Status, address: String = "bcrt1qfunding", txid: String? = "sent") -> OnchainSendAttempt {
        OnchainSendAttempt(
            id: UUID(), walletId: "wallet", requestId: nil, orderId: nil, address: address, amountSats: 9000, isMaxAmount: false,
            status: status, txid: txid
        )
    }

    /// An unsaved payment holds the ask, the cancel and the reminder until the own-payment wait forgets it.
    func testAnUnsavedSavingsPaymentHoldsTheAskUntilItsWaitEnds() {
        var record = started()
        record.savingsRefusal = SparkExitRecord.SavingsRefusal(sats: 20000, feeSats: 650)
        XCTAssertTrue(record.isSavingsSendUnsaved)
        XCTAssertTrue(record.isAwaitingOwnPayment)
        XCTAssertEqual(SparkExitMath.fundingState(record, utxos: []), .paid(txid: nil))
        XCTAssertEqual(SparkExitMath.fundingState(record, utxos: nil), .paid(txid: nil))
        XCTAssertFalse(SparkExitManager.canCancel(record, fundingSeenSats: 0))
        XCTAssertNil(SparkExitManager.savingsRefusal(record, fundingState: nil, hasSavingsSend: false), "offered savings again")
        let reminders = SparkExitMath.reminders(record, tip: 1000, now: Date(), network: .regtest)
        XCTAssertFalse(reminders.contains { $0.isFunding })

        let looked = record.withSavingsSendLooked(tip: 1000)
        XCTAssertEqual(looked.savingsSendStarted?.atHeight, 1000)
        XCTAssertEqual(looked.withSavingsSendLooked(tip: 1143), looked)
        let expired = looked.withSavingsSendLooked(tip: 1000 + SparkExitDriver.ownPaymentTimeoutBlocks)
        XCTAssertNil(expired.savingsSendStarted)
        guard case .ask = SparkExitMath.fundingState(expired, utxos: []) else {
            return XCTFail("the ask did not come back: \(String(describing: SparkExitMath.fundingState(expired, utxos: [])))")
        }
        XCTAssertTrue(SparkExitManager.canCancel(expired, fundingSeenSats: 0))
    }

    /// The journal keeps a payment that went out as the exit's, and forgets a started one that never did.
    func testAStartedSavingsPaymentIsKeptOrForgottenByTheJournal() throws {
        let earlier = attempt(.accepted, address: "bcrt1qelsewhere", txid: "earlier")
        let record = started(earlierAttemptId: earlier.id.uuidString)

        for status in [OnchainSendAttempt.Status.accepted, .pending, .unknown] {
            let kept = try XCTUnwrap(SparkExitManager.keepingSavingsSend(record, attempt: attempt(status)), "\(status)")
            XCTAssertEqual(kept.fundingPaymentTxid, "sent", "\(status)")
            XCTAssertNil(kept.savingsSendStarted, "\(status)")
        }
        XCTAssertNil(SparkExitManager.keepingSavingsSend(record, attempt: attempt(.pending, txid: nil)), "admitted, not sent yet")
        XCTAssertNil(SparkExitManager.keepingSavingsSend(record, attempt: nil), "an empty journal proves nothing on its own")
        XCTAssertNil(SparkExitManager.keepingSavingsSend(record, attempt: attempt(.accepted, address: "bcrt1qother")))

        let notAdmitted = try XCTUnwrap(SparkExitManager.keepingSavingsSend(record, attempt: earlier))
        XCTAssertNil(notAdmitted.savingsSendStarted)
        XCTAssertNil(notAdmitted.fundingPaymentTxid)
        let refused = try XCTUnwrap(SparkExitManager.keepingSavingsSend(record, attempt: attempt(.rejected)))
        XCTAssertNil(refused.savingsSendStarted)
        XCTAssertNil(refused.fundingPaymentTxid)
    }

    /// After a restart, a started payment the journal never sent frees the ask only once the exit's wallet owns the
    /// journal and its address shows nothing, in a block or the mempool.
    @MainActor func testAStartedPaymentTheJournalNeverSentIsForgottenOnlyOverAnUnusedAddressOfTheExitsWallet() async throws {
        let isUnusedForgotten = try await isForgotten(walletIndex: 9990, journalWallet: 9990)
        XCTAssertTrue(isUnusedForgotten)
        let isUsedForgotten = try await isForgotten(walletIndex: 9991, journalWallet: 9991, isUsed: true)
        XCTAssertFalse(isUsedForgotten, "a payment the journal no longer holds may have gone out")
        let isOtherWalletForgotten = try await isForgotten(walletIndex: 9992, journalWallet: 0)
        XCTAssertFalse(isOtherWalletForgotten, "another wallet's journal says nothing of this payment")
        let isUnreadForgotten = try await isForgotten(walletIndex: 9993, journalWallet: 9993, isUnreadable: true)
        XCTAssertFalse(isUnreadForgotten, "an unread address proves nothing")
    }

    /// Whether the exit of `walletIndex`, loaded over an empty journal of `journalWallet`, forgets its started payment.
    @MainActor private func isForgotten(
        walletIndex: Int,
        journalWallet: Int,
        isUsed: Bool = false,
        isUnreadable: Bool = false
    ) async throws -> Bool {
        let store = SparkExitStore(walletIndex: walletIndex)
        defer {
            try? store.deleteWithCopies()
            try? SparkExitEarlierAddressStore(walletIndex: walletIndex).delete()
            try? SparkExitLostLeafStore(walletIndex: walletIndex).delete()
        }
        let record = started()
        try store.save(record)
        let chain = FakeSparkExitChain()
        chain.usedAddresses = isUsed ? [record.funding[0].address] : []
        chain.isAddressReadUnreadable = isUnreadable
        let exit = SparkExitManager(
            walletIndex: walletIndex,
            chain: chain,
            attempts: OnchainSendAttemptService(store: MemoryAttemptStore()),
            currentWalletIndex: { journalWallet }
        )
        exit.load(walletIndex: walletIndex)
        await exit.keepSavingsSendLocked()
        return try exit.record?.savingsSendStarted == nil && store.load()?.savingsSendStarted == nil
    }

    // MARK: Replacements

    private let first = String(repeating: "a1", count: 32)
    private let second = String(repeating: "b2", count: 32)

    private func replacement(walletIndex: Int = 0, address: String = "bcrt1qfunding") -> OnchainReplacement {
        OnchainReplacement(txid: second, earlierTxids: [first], address: address, walletIndex: walletIndex, mayFundSpending: false)
    }

    private func paid(phase: SparkExitRecord.Phase = .awaitingFunding(requiredSats: 20000)) -> SparkExitRecord {
        var record = SparkExitFixtures.record(phase: phase)
        record.fundingPaymentTxid = first
        return record
    }

    /// The exit's record gets the new ID in one write before the payment goes out. One not sent is taken out again, and a
    /// refused one stays beside the earlier ones.
    @MainActor func testAReplacementOfTheExitsPaymentIsSavedBeforeItGoesOut() async throws {
        let walletIndex = 9970
        let store = SparkExitStore(walletIndex: walletIndex)
        defer { deleteStores(walletIndex: walletIndex) }
        for keepsVersion in [false, true] {
            try store.save(paid())
            let exit = SparkExitManager(walletIndex: walletIndex, chain: FakeSparkExitChain())
            let handedOn = try await exit.handOnFunding(replacement(walletIndex: walletIndex))
            let saved = try XCTUnwrap(store.load())
            XCTAssertEqual(saved.fundingPaymentTxid, second)
            XCTAssertEqual(saved.fundingPaymentVersions, [first, second])

            let told = try XCTUnwrap(handedOn)
            await keepsVersion ? told.onRefused() : told.onNotSent()
            let undone = try XCTUnwrap(store.load())
            XCTAssertEqual(undone.fundingPaymentTxid, first)
            XCTAssertEqual(undone.fundingPaymentVersions, keepsVersion ? [first, second] : [first])
        }
    }

    /// Only the exit's own payment waits for a tick, and not without a limit: then nothing is saved and nothing sent.
    @MainActor func testAPaymentWaitsForATickOnlyWhenItFundsTheExitAndOnlyForAWhile() async throws {
        let walletIndex = 9971
        let store = SparkExitStore(walletIndex: walletIndex)
        defer { deleteStores(walletIndex: walletIndex) }
        try store.save(paid())
        let chain = FakeSparkExitChain()
        let gate = Gate()
        let reached = expectation(description: "the tick reads the address")
        reached.assertForOverFulfill = false
        chain.beforeUtxos = {
            reached.fulfill()
            await gate.wait()
        }
        let exit = SparkExitManager(walletIndex: walletIndex, chain: chain)
        exit.load(walletIndex: walletIndex)
        let tick = Task { await exit.tick() }
        await fulfillment(of: [reached], timeout: 5)

        let other = OnchainReplacement(
            txid: second, earlierTxids: ["other"], address: "bcrt1qelsewhere", walletIndex: walletIndex, mayFundSpending: false
        )
        let ignored = try await exit.handOnFunding(other, limit: .seconds(60))
        XCTAssertNil(ignored, "a payment that is not the exit's waited for it")
        do {
            _ = try await exit.handOnFunding(replacement(walletIndex: walletIndex), limit: .milliseconds(150))
            XCTFail("saved under a tick that ran")
        } catch {}
        XCTAssertEqual(try store.load()?.fundingPaymentVersions, [first])

        let waiting = Task { try await exit.handOnFunding(replacement(walletIndex: walletIndex), limit: .seconds(20)) }
        try await Task.sleep(for: .milliseconds(150))
        await gate.open()
        await tick.value
        let handedOn = try await waiting.value
        XCTAssertNotNil(handedOn)
        XCTAssertEqual(try store.load()?.fundingPaymentVersions, [first, second])
        XCTAssertEqual(SparkExitManager.handOnLimit, .seconds(20))
    }

    @MainActor func testAReplacementIsNotSentOverAnUnreadableExit() async throws {
        let walletIndex = 9972
        let store = SparkExitStore(walletIndex: walletIndex)
        defer { deleteStores(walletIndex: walletIndex) }
        try store.save(paid())
        try Data("no exit".utf8).write(to: store.url)
        let exit = SparkExitManager(walletIndex: walletIndex, chain: FakeSparkExitChain())
        do {
            _ = try await exit.handOnFunding(replacement(walletIndex: walletIndex))
            XCTFail("sent without knowing whether it funds the exit")
        } catch {}
    }

    private func deleteStores(walletIndex: Int) {
        try? SparkExitStore(walletIndex: walletIndex).deleteWithCopies()
        try? SparkExitEarlierAddressStore(walletIndex: walletIndex).delete()
        try? SparkExitLostLeafStore(walletIndex: walletIndex).delete()
    }

    /// Any of the payment's transactions funds the exit.
    func testTheExitKnowsItsPaymentByEveryTransaction() throws {
        var record = paid()
        record.replaceFundingPayment([first], with: second)
        XCTAssertEqual(try SparkExitRecordCoder.decode(SparkExitRecordCoder.encode(record)), record)
        XCTAssertTrue(record.isFundingPayment(first.uppercased()))
        XCTAssertEqual(SparkExitMath.fundingState(record, utxos: []), .paid(txid: second))
        XCTAssertNotEqual(SparkExitMath.fundingState(record, utxos: [SparkExitFixtures.utxo(first, value: 8000)]), .paid(txid: second),
                          "still waited for after its first transaction confirmed short")
        record.funding[0].txid = first
        XCTAssertFalse(record.isAwaitingOwnPayment)
        record.setFundingPayment("another")
        XCTAssertEqual(record.fundingPaymentVersions, ["another"])
    }

    /// The payment is missing only when no server knows any of its transactions.
    func testAPaymentIsForgottenOnlyWhenNoneOfItsTransactionsIsKnown() async throws {
        let chain = FakeSparkExitChain()
        var record = paid()
        record.replaceFundingPayment([first], with: second)
        chain.mempoolTxids = [first]
        let driver = SparkExitDriver(chain: chain, recovering: nil, makeSigner: { _ in StubCpfpSigner() }, save: { _ in })
        for _ in 0 ... SparkExitDriver.ownPaymentMissingBlocks {
            record = try await driver.tick(record)
            chain.tip += 1
        }
        XCTAssertEqual(record.fundingPaymentTxid, first, "the one a server knows is shown")
        XCTAssertEqual(record.fundingPaymentVersions, [first, second])

        chain.mempoolTxids = []
        for _ in 0 ... SparkExitDriver.ownPaymentMissingBlocks {
            record = try await driver.tick(record)
            chain.tip += 1
        }
        XCTAssertNil(record.fundingPaymentTxid)
        XCTAssertEqual(record.fundingPaymentVersions, [])
    }

    // MARK: Late coins

    /// A coin at an ended exit's address joins the leftover, and the reads end with the first one after the four weeks.
    func testALateCoinAtAnEndedExitsAddressIsSweptWhicheverTransactionPaidIt() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ended = SparkExitFixtures.record(phase: .done).withAddressWatch(from: now)
        let end = now.addingTimeInterval(SparkExitEarlierAddress.watchSeconds)
        XCTAssertEqual(ended.addressWatchedUntil, end)
        XCTAssertEqual(ended.withAddressWatch(from: end), ended)
        XCTAssertEqual(ended.withAddressLooked([], at: now), ended)

        let coins = [SparkExitFixtures.utxo(first, vout: 0, value: 5000), SparkExitFixtures.utxo(first, vout: 1, value: 6000)]
        let late = ended.withAddressLooked(coins, at: end)
        XCTAssertEqual(late.leftover.map(\.valueSats), [5000, 6000], "one transaction can pay the address twice")
        XCTAssertTrue(late.isLeftoverSweepPending)
        XCTAssertNotEqual(late.isAddressWatchOver, true, "the reads ended while a coin waited for its sweep")
        XCTAssertEqual(late.withAddressLooked(coins, at: end), late)
        XCTAssertEqual(ended.withAddressLooked([], at: end).isAddressWatchOver, true)
        XCTAssertEqual(SparkExitFixtures.record().withAddressWatch(from: now).addressWatchedUntil, nil, "an exit that runs")
    }

    @MainActor func testTheLookAtAnEndedExitsAddressSavesACoinItFinds() async throws {
        let walletIndex = 9973
        let store = SparkExitStore(walletIndex: walletIndex)
        defer { deleteStores(walletIndex: walletIndex) }
        let ended = SparkExitFixtures.record(phase: .done)
        try store.save(ended)
        let chain = FakeSparkExitChain()
        let exit = SparkExitManager(walletIndex: walletIndex, chain: chain)
        exit.load(walletIndex: walletIndex)
        chain.isUtxosUnreadable = true
        await exit.lookAtEndedAddress(now: Date())
        XCTAssertNotNil(try store.load()?.addressWatchedUntil)
        XCTAssertFalse(exit.needsDriving)

        chain.isUtxosUnreadable = false
        chain.utxosByAddress[ended.funding[0].address] = [SparkExitFixtures.utxo(first, value: 5000)]
        await exit.lookAtEndedAddress(now: Date())
        XCTAssertEqual(try store.load()?.leftover.map(\.txid), [first])
        XCTAssertTrue(exit.needsDriving)
    }

    /// Only a payment refused before it went out, or blocked, ends the hold at once; any other failure is settled from
    /// the journal.
    func testOnlyAPaymentThatSentNothingEndsTheHoldAtOnce() {
        XCTAssertTrue(SparkExitManager.sentNothing(OnchainSendAttemptError.preDispatch(URLError(.timedOut))))
        XCTAssertTrue(SparkExitManager.sentNothing(OnchainSendAttemptError.blocked(nil)))
        XCTAssertTrue(SparkExitManager.sentNothing(OnchainSendAttemptError.duplicate))
        XCTAssertFalse(SparkExitManager.sentNothing(OnchainSendAttemptError.outcomeNotSaved))
        XCTAssertFalse(SparkExitManager.sentNothing(URLError(.timedOut)))
    }
}

private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
