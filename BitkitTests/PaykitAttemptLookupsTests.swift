@testable import Bitkit
import BitkitCore
import os
import Paykit
import XCTest

final class PaykitAttemptLookupsTests: XCTestCase {
    private let lookedUp = OSAllocatedUnfairLock(initialState: [String]())
    private let pauses = OSAllocatedUnfairLock(initialState: [Duration]())

    private func waitUntil(_ message: String = "", line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), message, line: line)
    }

    func testOpenAttemptsAreLookedUpAtOnceAndAfterPausesThatGrow() async throws {
        let open = OSAllocatedUnfairLock(initialState: ["a1", "a2"])
        let ends = OSAllocatedUnfairLock(initialState: AsyncStream<Void>.Continuation?.none)
        let lookups = PaykitAttemptLookups { [pauses] pause in
            let (stream, end) = AsyncStream<Void>.makeStream()
            ends.withLock { $0 = end }
            pauses.withLock { $0.append(pause) }
            for await _ in stream {}
            try Task.checkCancellation()
        }
        let task = Task { [lookedUp] in
            await lookups.run(open: { open.withLock { $0 } }, lookUp: { attempt in lookedUp.withLock { $0.append(attempt) } })
        }
        for (index, seconds) in [5, 10, 20, 40, 60, 60].enumerated() {
            try await waitUntil { pauses.withLock { $0.count } == index + 1 }
            XCTAssertEqual(pauses.withLock { $0.last }, .seconds(seconds))
            XCTAssertEqual(lookedUp.withLock { $0.count }, 2 * (index + 1))
            if index < 5 {
                ends.withLock { $0 }?.finish()
            }
        }

        open.withLock { $0 = ["a2"] }
        lookups.attemptMayHaveChanged()
        try await waitUntil { pauses.withLock { $0.count } == 7 }
        XCTAssertEqual(pauses.withLock { $0.last }, .seconds(5), "It may have ended, so the pauses begin again")
        XCTAssertEqual(lookedUp.withLock { $0 }, Array(repeating: ["a1", "a2"], count: 6).flatMap { $0 } + ["a2"])

        open.withLock { $0 = [] }
        ends.withLock { $0 }?.finish()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(pauses.withLock { $0.count }, 7, "Nothing is open")
        task.cancel()
        await task.value
    }

    /// Nothing tells that the network confirmed a USDT payment, and its servers take only so many requests.
    func testRecentAttemptsAreLookedUpInTurnBetweenTheLookupsOfAll() async throws {
        let recent = OSAllocatedUnfairLock(initialState: ["u1", "u2"])
        let ends = OSAllocatedUnfairLock(initialState: AsyncStream<Void>.Continuation?.none)
        let lookups = PaykitAttemptLookups { [pauses] pause in
            let (stream, end) = AsyncStream<Void>.makeStream()
            ends.withLock { $0 = end }
            pauses.withLock { $0.append(pause) }
            for await _ in stream {}
            try Task.checkCancellation()
        }
        let task = Task { [lookedUp] in
            await lookups.run(
                open: { ["u1", "a1", "u2"] }, recent: { recent.withLock { $0 } },
                lookUp: { attempt in lookedUp.withLock { $0.append(attempt) } }
            )
        }
        let all = ["u1", "a1", "u2"]
        let expected: [(pause: Int, lookedUp: [String])] = [
            (2, all), (2, ["u1"]), (1, ["u2"]), (2, all), (2, ["u1"]), (2, ["u2"]), (2, ["u1"]), (2, ["u2"]), (2, all),
        ]
        for (index, step) in expected.enumerated() {
            try await waitUntil("step \(index)") { pauses.withLock { $0.count } == index + 1 }
            XCTAssertEqual(pauses.withLock { $0.last }, .seconds(step.pause), "step \(index)")
            XCTAssertEqual(lookedUp.withLock { $0 }, step.lookedUp, "step \(index)")
            lookedUp.withLock { $0 = [] }
            if index == expected.count - 1 {
                recent.withLock { $0 = [] }
            }
            ends.withLock { $0 }?.finish()
        }

        try await waitUntil { pauses.withLock { $0.count } == expected.count + 1 }
        XCTAssertEqual(pauses.withLock { $0.last }, .seconds(18), "None is recent anymore, so the rest of the 20 seconds is left")
        XCTAssertEqual(lookedUp.withLock { $0 }, [])
        task.cancel()
        await task.value
    }

    func testOnlyAUsdtPaymentOfTheLastMinuteThatDidNotFailIsRecent() throws {
        func attempt(_ id: String, _ rail: PaykitMethodAttempt.Rail = .usdt, at seconds: UInt64, _ state: PaykitMethodAttempt.State = .submitting)
            -> PaykitMethodAttempt
        {
            PaykitMethodAttempt(
                attemptId: id, endpoint: "endpoint", payload: "payload", amountValue: "1", rail: rail, createdAtMs: seconds * 1000, state: state
            )
        }
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([
            attempt("recent", at: 41), attempt("paid", at: 99, .paid), attempt("failed", at: 99, .failed), attempt("old", at: 40),
            attempt("lightning", .lightning, at: 99), attempt("clock set back since", at: 101),
        ]))

        let recent = try journal.recentUsdt(at: 100_000)

        XCTAssertEqual(recent.map(\.attemptId), ["recent", "paid"])
    }

    /// A pause can end just when news cancels it.
    func testAPauseThatIsCancelledHasNothingLookedUp() async throws {
        let lookups = PaykitAttemptLookups { [pauses] pause in
            pauses.withLock { $0.append(pause) }
            try? await Task.sleep(for: .seconds(60))
        }
        let task = Task { [lookedUp] in
            await lookups.run(open: { ["a1"] }, lookUp: { attempt in lookedUp.withLock { $0.append(attempt) } })
        }
        try await waitUntil { pauses.withLock { $0.count } == 1 }
        lookups.attemptMayHaveChanged()
        try await waitUntil { pauses.withLock { $0.count } == 2 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(lookedUp.withLock { $0.count }, 2)
        task.cancel()
        await task.value
    }

    func testTheJournalTellsOfEachAttemptThatBeganOrEnded() throws {
        let told = OSAllocatedUnfairLock(initialState: [String]())
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore()) { attempt in
            told.withLock { $0.append("\(attempt.attemptId) \(attempt.state)") }
        }
        let attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning,
            createdAtMs: 1
        )

        _ = try journal.begin(attempt)
        _ = try journal.begin(attempt)
        try journal.update("a1") { $0.preimage = "11" }
        try journal.update("a1") { $0.state = .paid }
        try journal.update("a1") { $0.state = .paid }
        try journal.update("other") { $0.state = .failed }

        XCTAssertEqual(told.withLock { $0 }, ["a1 submitting", "a1 paid"])
    }

    func testASettledSparkWithdrawalAndAReleaseHaveThePaymentLookedUp() async throws {
        let suite = "PaykitAttemptLookupsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sends = PaykitRailOnchainSends(defaults: defaults)

        try await assertLooksUpOpenAttempts {
            let withdrawal = SparkWithdrawalAttempt(address: "address", amountSats: 1500)
            sends.settle(SparkContactWithdrawalResolution(attempt: withdrawal, txId: "txid", withdrawalKey: "key", resolvedAt: 300))
        }
        try await assertLooksUpOpenAttempts {
            sends.released(requestId: PaykitLivePaymentRails.requestId("a1"), releaseTxid: nil, inputs: nil)
        }
    }

    @MainActor func testATransactionOfTheNodeHasTheOpenPaymentsLookedUp() async throws {
        let (node, spark) = (Bitkit.LightningService.shared, SparkManager.shared)
        let (received, confirmed, stored) = (node.onchainTransactionReceived, node.onchainTransactionConfirmed, node.onchainActivityStored)
        let (started, urls, railSupported) = (node.nodeStarted, node.savedServerUrls, node.channelFreeRailSupported)
        let stateChanged = spark.onStateChanged
        defer {
            (node.onchainTransactionReceived, node.onchainTransactionConfirmed, node.onchainActivityStored) = (received, confirmed, stored)
            (node.nodeStarted, node.savedServerUrls, node.channelFreeRailSupported) = (started, urls, railSupported)
            spark.onStateChanged = stateChanged
        }
        let wallet = WalletViewModel(
            transferService: Bitkit.TransferService(lightningService: node), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), onchainAttemptService: OnchainSendAttemptService(store: MemoryAttemptStore())
        )
        try await assertLooksUpOpenAttempts("received") { await node.onchainTransactionReceived?("txid") }
        try await assertLooksUpOpenAttempts("confirmed") { await node.onchainTransactionConfirmed?("txid") }
        withExtendedLifetime(wallet) {}
    }
}
