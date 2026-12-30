@testable import Bitkit
import struct LDKNode.BestBlock
import struct LDKNode.NodeStatus
import os
import Paykit
import XCTest

final class PaykitPaymentResumesTests: XCTestCase {
    /// Paykit's list of payments, and the calls that have it ask how they ended.
    private final class Payments: @unchecked Sendable {
        private struct State {
            var entries: [PaymentEntry] = []
            var hasNode = true
            var resumes = 0
            var reads = 0
            var error: Error?
            var readError: Error?
            var uncertain: Set<String> = []
            var areUnread = false
            var onList: (() -> Void)?
            var onResume: (() -> Void)?
            var onLook: (() -> Void)?
            var onAnswer: (@Sendable () -> Void)?
            var hold: AsyncStream<Void>?
            var holdEnd: AsyncStream<Void>.Continuation?
        }

        private let state = OSAllocatedUnfairLock(uncheckedState: State())

        var entries: [PaymentEntry] {
            get { state.withLockUnchecked { $0.entries } }
            set { state.withLockUnchecked { $0.entries = newValue } }
        }

        var hasNode: Bool {
            get { state.withLockUnchecked { $0.hasNode } }
            set { state.withLockUnchecked { $0.hasNode = newValue } }
        }

        /// What a resume ends with.
        var error: Error? {
            get { state.withLockUnchecked { $0.error } }
            set { state.withLockUnchecked { $0.error = newValue } }
        }

        var readError: Error? {
            get { state.withLockUnchecked { $0.readError } }
            set { state.withLockUnchecked { $0.readError = newValue } }
        }

        /// Those Paykit can't tell of.
        var uncertain: Set<String> {
            get { state.withLockUnchecked { $0.uncertain } }
            set { state.withLockUnchecked { $0.uncertain = newValue } }
        }

        /// Whether the payments can't be read after a resume.
        var areUnread: Bool {
            get { state.withLockUnchecked { $0.areUnread } }
            set { state.withLockUnchecked { $0.areUnread = newValue } }
        }

        /// Runs as the payments are read next.
        var onList: (() -> Void)? {
            get { state.withLockUnchecked { $0.onList } }
            set { state.withLockUnchecked { $0.onList = newValue } }
        }

        /// Runs during the next resume.
        var onResume: (() -> Void)? {
            get { state.withLockUnchecked { $0.onResume } }
            set { state.withLockUnchecked { $0.onResume = newValue } }
        }

        /// Runs after each look at whether the node runs, before its answer counts.
        var onLook: (() -> Void)? {
            get { state.withLockUnchecked { $0.onLook } }
            set { state.withLockUnchecked { $0.onLook = newValue } }
        }

        func isNodeRunning() -> Bool {
            defer { onLook?() }
            return hasNode
        }

        /// Runs once Paykit answered, before what it learned is handled.
        var onAnswer: (@Sendable () -> Void)? {
            get { state.withLockUnchecked { $0.onAnswer } }
            set { state.withLockUnchecked { $0.onAnswer = newValue } }
        }

        var resumes: Int {
            state.withLockUnchecked { $0.resumes }
        }

        var reads: Int {
            state.withLockUnchecked { $0.reads }
        }

        /// A resume lasts until `release`.
        func hold() {
            let (stream, end) = AsyncStream<Void>.makeStream()
            state.withLockUnchecked { ($0.hold, $0.holdEnd) = (stream, end) }
        }

        func release() {
            state.withLockUnchecked { state in
                state.holdEnd?.finish()
                state.hold = nil
            }
        }

        func list() throws -> [PaymentEntry] {
            let onList = state.withLockUnchecked { state in
                state.reads += 1
                defer { state.onList = nil }
                return state.onList
            }
            onList?()
            if let readError {
                throw readError
            }
            return entries
        }

        func resume(for resumes: PaykitPaymentResumes) async throws -> PaykitResumedPayments {
            let (hold, onResume) = state.withLockUnchecked { state in
                state.resumes += 1
                defer { state.onResume = nil }
                return (state.hold, state.onResume)
            }
            onResume?()
            if let hold {
                for await _ in hold {}
            }
            if let error {
                throw error
            }
            let wholeReads = resumes.wholeReads
            onAnswer?()
            return PaykitResumedPayments(entries: areUnread ? nil : entries, uncertain: uncertain, wholeReads: wholeReads)
        }
    }

    /// The pauses asked for, each of which lasts until `endLast`.
    private final class Clock: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (pauses: [Duration](), end: AsyncStream<Void>.Continuation?.none))

        var pauses: [Duration] {
            state.withLock { $0.pauses }
        }

        func sleep(_ pause: Duration) async throws {
            let (stream, end) = AsyncStream<Void>.makeStream()
            state.withLock {
                $0.pauses.append(pause)
                $0.end = end
            }
            for await _ in stream {}
            try Task.checkCancellation()
        }

        func endLast() {
            state.withLock { $0.end }?.finish()
        }
    }

    private let payments = Payments()
    private let clock = Clock()
    private lazy var resumes = PaykitPaymentResumes(
        sleep: { [clock] in try await clock.sleep($0) }, isNodeRunning: { [payments] in payments.hasNode }
    )

    private func payment(_ stage: PaymentStage, _ attemptId: String = "a1", paidByMethod: Bool = false) -> PaymentEntry {
        PaymentEntry(
            attemptId: attemptId, attempt: PaykitFakeDoubtfulAttempt(attemptId), obligation: Data([1]), payee: Data([2]), requestHash: nil,
            period: nil, allowance: nil, amount: PaykitBitcoin.amount(sats: 1500), endpoint: PaykitBitcoin.lightningBolt11, stage: stage,
            commitPending: false, restored: false, paidByMethod: paidByMethod, proofJson: nil, recordHeld: false, paid: nil, rate: nil, receipt: nil
        )
    }

    private func attempt(_ state: PaykitMethodAttempt.State, _ attemptId: String = "a1") -> PaykitMethodAttempt {
        PaykitMethodAttempt(
            attemptId: attemptId, endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning,
            createdAtMs: 1, state: state
        )
    }

    /// Runs `check` while the wallet is open, once the first resume of this opening ended.
    private func whileOpen(asks first: Int = 1, _ check: () async throws -> Void) async throws {
        let before = payments.resumes
        let task = Task { [resumes, payments] in
            await resumes.run(isNodeRunning: { payments.isNodeRunning() }, payments: { try payments.list() }, resume: {
                try await payments.resume(for: resumes)
            })
        }
        let result: Result<Void, Error>
        do {
            try await expect(before + first)
            result = try await .success(check())
        } catch {
            result = .failure(error)
        }
        task.cancel()
        payments.release()
        await task.value
        try result.get()
    }

    private func expect(_ count: Int, _ message: String = "", line: UInt = #line) async throws {
        try await waitUntil(message, line: line) { payments.resumes >= count }
        // Long enough for one too many.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(payments.resumes, count, message, line: line)
    }

    private func waitUntil(_ message: String = "", line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), message, line: line)
    }

    /// A payment under an Allowance waits for that.
    func testAnAnswerIsOwedFromTheReadThatCanBringItUntilPaykitWasAsked() async throws {
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        XCTAssertFalse(resumes.isOwed, "No wallet is open")

        try await whileOpen {
            XCTAssertFalse(resumes.isOwed)
            let read = resumes.feedAnswered()
            XCTAssertTrue(resumes.isOwed, "Before what the read brought is handled")
            resumes.callBegan()
            resumes.feedWasRead(read)
            try await expect(1)
            XCTAssertTrue(resumes.isOwed, "A payment by hand puts it off")

            payments.hold()
            resumes.callEnded(.decided)
            try await expect(2)
            XCTAssertTrue(resumes.isOwed, "Paykit didn't answer yet")
            payments.release()
            try await waitUntil { !resumes.isOwed }

            _ = resumes.feedAnswered()
            XCTAssertFalse(resumes.isOwed, "A read that decides nothing is asked for once")
        }
        XCTAssertFalse(resumes.isOwed)
    }

    /// Spark alone can pay meanwhile.
    func testNoAnswerIsOwedWhileTheNodeIsOff() async throws {
        payments.hasNode = false
        try await whileOpen(asks: 0) {
            try await waitUntil { !resumes.isOwed }
            resumes.returned()
            try await waitUntil { !resumes.isOwed }

            payments.hold()
            payments.hasNode = true
            XCTAssertTrue(resumes.isOwed, "A payment that begins before the start is told doesn't wait")
            resumes.nodeStarted()
            XCTAssertTrue(resumes.isOwed)
            try await expect(1)
            XCTAssertTrue(resumes.isOwed)
            payments.release()
            try await waitUntil { !resumes.isOwed }
        }

        resumes.forget()
        payments.hasNode = false
        try await whileOpen(asks: 0) {
            payments.hold()
            let looks = OSAllocatedUnfairLock(initialState: 0)
            payments.onLook = { [payments, resumes] in
                // The last one after a wake.
                guard looks.withLock({
                    $0 += 1
                    return $0 == 3
                }) else { return }
                payments.hasNode = true
                let started = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    resumes.nodeStarted()
                    started.signal()
                }
                _ = started.wait(timeout: .now() + 0.1)
            }
            resumes.returned()
            try await expect(2)
            XCTAssertTrue(resumes.isOwed, "It started right after it was seen off")
        }
    }

    /// Then Paykit may have learned nothing, and is asked again.
    func testAnAnswerIsOwedAgainAsTheNodeStartsThatStoppedWhilePaykitWasAsked() async throws {
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        try await whileOpen {
            payments.onResume = { [payments] in payments.hasNode = false }
            resumes.feedWasRead()
            try await expect(2)
            try await waitUntil { !resumes.isOwed }

            payments.hold()
            payments.hasNode = true
            resumes.nodeStarted()
            XCTAssertTrue(resumes.isOwed)
            try await expect(3)
            XCTAssertTrue(resumes.isOwed, "Paykit didn't answer yet")
            payments.release()
            try await waitUntil { !resumes.isOwed }
        }

        // One that makes up for an ask that failed, also where the payment ended meanwhile.
        for endsMeanwhile in [false, true] {
            resumes.forget()
            payments.entries = [payment(.paying)]
            payments.error = URLError(.notConnectedToInternet)
            let pauses = clock.pauses.count
            try await whileOpen {
                try await waitUntil { clock.pauses.count > pauses }
                payments.error = nil
                payments.onResume = { [payments] in payments.hasNode = false }
                let before = payments.resumes
                clock.endLast()
                try await expect(before + 1)
                try await waitUntil { !resumes.isOwed }

                if endsMeanwhile {
                    (payments.entries, payments.uncertain) = ([], [])
                }
                payments.hold()
                payments.hasNode = true
                resumes.nodeStarted()
                XCTAssertTrue(resumes.isOwed, "A payment that begins now doesn't wait, ended meanwhile: \(endsMeanwhile)")
                try await expect(before + 2)
                payments.release()
                try await waitUntil { !resumes.isOwed }
                if endsMeanwhile {
                    resumes.feedWasRead()
                    try await expect(before + 2, "Nothing is left to ask about")
                }
            }
        }

        // The node is back before Paykit answers, so the answer can be from the time without it. As after a change of the servers in the
        // settings, nobody tells of that start.
        for makesUpForAFailedOne in [true, false] {
            resumes.forget()
            payments.entries = [payment(.paying)]
            if makesUpForAFailedOne {
                payments.error = URLError(.notConnectedToInternet)
            } else {
                payments.hold()
            }
            let pauses = clock.pauses.count
            try await whileOpen {
                if makesUpForAFailedOne {
                    try await waitUntil { clock.pauses.count > pauses }
                    payments.error = nil
                    payments.hold()
                    let before = payments.resumes
                    clock.endLast()
                    try await expect(before + 1)
                }
                let before = payments.resumes
                await restartNode()
                payments.release()
                try await expect(before + 1, "After a failed one: \(makesUpForAFailedOne)")
                try await waitUntil { !resumes.isOwed }
            }
        }
    }

    /// As the app's node service reads it from the node, which here was never set up.
    @MainActor
    private func restartNode() {
        let service = Bitkit.LightningService.shared
        let status = service.status
        addTeardownBlock { @MainActor in service.setCachedStatusForTesting(status) }
        for isRunning in [false, true] {
            service.setCachedStatusForTesting(NodeStatus(
                isRunning: isRunning, currentBestBlock: BestBlock(blockHash: String(repeating: "0", count: 64), height: 0),
                latestLightningWalletSyncTimestamp: nil, latestOnchainWalletSyncTimestamp: nil, latestFeeRateCacheUpdateTimestamp: nil,
                latestRgsSnapshotTimestamp: nil, latestPathfindingScoresSyncTimestamp: nil, latestNodeAnnouncementBroadcastTimestamp: nil,
                latestChannelMonitorArchivalHeight: nil
            ))
        }
    }

    /// Without the node Paykit is asked once about each payment Spark made, and about nothing else.
    func testWithoutTheNodePaykitIsAskedOnceAboutAPaymentSparkMade() async throws {
        payments.hasNode = false
        var onSpark = attempt(.paid)
        onSpark.lightningSentOn = .spark
        var onNode = attempt(.paid, "a2")
        onNode.lightningSentOn = .ldk
        var failed = attempt(.failed, "a3")
        failed.lightningSentOn = .spark

        try await whileOpen(asks: 0) {
            resumes.ended(onNode)
            resumes.ended(failed)
            try await expect(0)
            resumes.ended(onSpark)
            try await expect(1)
            resumes.ended(onSpark)
            resumes.returned()
            try await expect(1)
        }
    }

    func testAResumeThatFailedWithoutTheNodeIsAskedAgain() async throws {
        payments.hasNode = false
        payments.error = URLError(.notConnectedToInternet)
        var onSpark = attempt(.paid)
        onSpark.lightningSentOn = .spark

        try await whileOpen(asks: 0) {
            resumes.ended(onSpark)
            try await expect(1)
            payments.error = nil
            resumes.returned()
            try await expect(2)
        }
    }

    func testAPaymentSparkMadeThatPaykitCantTellOfIsAskedAboutAgainWithEachNewsOrReturn() async throws {
        payments.hasNode = false
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        var onSpark = attempt(.paid)
        onSpark.lightningSentOn = .spark

        try await whileOpen {
            resumes.ended(onSpark)
            try await expect(2)
            XCTAssertEqual(resumes.uncertain, ["a1"])
            resumes.feedWasRead()
            try await expect(2, "A read alone is no news of a payment")
            resumes.returned()
            try await expect(3)
            resumes.ended(attempt(.failed, "a2"))
            try await expect(4)
            resumes.callBegan()
            resumes.callEnded(.decided)
            try await expect(5)

            (payments.entries, payments.uncertain) = ([payment(.finished, paidByMethod: true)], [])
            resumes.returned()
            try await expect(6)
            resumes.returned()
            try await expect(6, "Paykit told how it ended")
        }
    }

    /// Paykit told that it was paid, but couldn't write that down yet.
    func testAPaymentSparkMadeThatStaysOpenIsAskedAboutWithTheNextNews() async throws {
        payments.hasNode = false
        payments.entries = [payment(.railPaid, paidByMethod: true)]
        var onSpark = attempt(.paid)
        onSpark.lightningSentOn = .spark
        try await whileOpen {
            resumes.ended(onSpark)
            try await expect(2)
            resumes.returned()
            try await expect(3)
        }

        resumes.returned()
        try await whileOpen {
            try await expect(4)
            payments.entries = [payment(.finished, paidByMethod: true)]
            resumes.returned()
            try await expect(5)
            resumes.returned()
            try await expect(5, "It is over")
        }
    }

    /// The wallet closes in the background, and opens as the app comes back.
    func testAReturnToAClosedWalletWithoutTheNodeAsksOnce() async throws {
        payments.hasNode = false
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        var onSpark = attempt(.paid)
        onSpark.lightningSentOn = .spark
        try await whileOpen {
            resumes.ended(onSpark)
            try await expect(2)
        }

        resumes.returned()
        try await whileOpen {
            try await expect(3)
            XCTAssertEqual(resumes.uncertain, ["a1"])
        }

        resumes.returned()
        payments.onResume = { [resumes] in resumes.returned() }
        try await whileOpen(asks: 2) {
            try await expect(5, "The app came back once more while Paykit was asked")
        }

        resumes.returned()
        (payments.error, payments.uncertain) = (URLError(.notConnectedToInternet), [])
        payments.onResume = { [payments] in payments.onResume = { payments.error = nil } }
        try await whileOpen(asks: 2) {
            try await expect(7, "Paykit wasn't reached the first time")
            XCTAssertEqual(resumes.uncertain, [])
        }
    }

    func testAReturnWhilePaykitIsAskedWithoutTheNodeHasItAskAgain() async throws {
        payments.hasNode = false
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        var onSpark = attempt(.paid)
        onSpark.lightningSentOn = .spark

        try await whileOpen {
            payments.onResume = { [resumes] in resumes.returned() }
            resumes.ended(onSpark)
            try await expect(3)
        }
    }

    /// The one that the read has it ask, which needs the node, still comes.
    func testAPaymentAskedAboutWithoutTheNodeIsAskedAboutAtOnceAsTheNodeStartsAfterARead() async throws {
        payments.entries = [payment(.paying), payment(.paying, "a2")]
        payments.uncertain = ["a1"]
        var onSpark = attempt(.paid, "a2")
        onSpark.lightningSentOn = .spark

        try await whileOpen {
            payments.hasNode = false
            resumes.feedWasRead()
            payments.uncertain = ["a1", "a2"]
            resumes.ended(onSpark)
            try await expect(2)
            payments.hasNode = true
            resumes.nodeStarted()
            try await expect(3, "Not only after the pause")
            resumes.feedWasRead()
            try await expect(4, "The next read can tell of the second one")
            resumes.feedWasRead()
            try await expect(4)
        }
    }

    /// A pause can end just when a call that came before it cancels it.
    func testAPauseThatIsCancelledAsksNothing() async throws {
        let resumes = PaykitPaymentResumes { _ in try? await Task.sleep(for: .seconds(60)) }
        payments.entries = [payment(.paying)]
        let task = Task { [payments] in
            await resumes.run(isNodeRunning: { true }, payments: { try payments.list() }, resume: {
                try await payments.resume(for: resumes)
            })
        }
        try await expect(1)
        resumes.callBegan()
        resumes.callEnded(.undecided)
        try await expect(2)
        task.cancel()
        await task.value
    }

    // MARK: Returns

    func testAReturnWithNothingSinceAsksNothing() async throws {
        payments.entries = [payment(.finished, paidByMethod: true), payment(.abandoned, "a2")]
        try await whileOpen {
            for _ in 1 ... 3 {
                resumes.returned()
                try await expect(1)
            }
            XCTAssertEqual(payments.reads, 0, "The payments aren't listed for it either")
        }
        // The wallet closed for the background meanwhile.
        try await whileOpen(asks: 0) {
            resumes.returned()
            try await expect(1)
        }
        XCTAssertEqual(clock.pauses, [])
    }

    func testAReturnAsksOnceAfterAPaymentAndNoMoreOnceItIsFinished() async throws {
        try await whileOpen {
            resumes.callBegan()
            payments.entries = [payment(.finished, paidByMethod: true)]
            resumes.ended(attempt(.paid))
            resumes.callEnded(.decided)
            try await expect(1, "Paykit knows how it ended")

            resumes.returned()
            try await expect(2, "It was told to pay since it asked last")
            resumes.returned()
            try await expect(2, "Its payments are finished")
        }
    }

    func testAReturnAsksWhileSomethingIsOpenOrUnknown() async throws {
        for stage in [PaymentStage.recorded, .attempted, .paying, .railPaid, .railFailed, .acceptanceOwed, .other] {
            resumes.forget()
            payments.entries = [payment(stage)]
            try await whileOpen {
                let before = payments.resumes
                resumes.returned()
                try await expect(before + 1, "\(stage)")
            }
        }
    }

    func testAReturnAsksAgainAfterAResumeThatFailed() async throws {
        payments.error = URLError(.notConnectedToInternet)
        try await whileOpen {
            payments.error = nil
            resumes.returned()
            try await expect(2)
            resumes.returned()
            try await expect(2)
        }
    }

    func testAReturnAsksAfterACallThatDidNotEndWithThePaymentsKnown() async throws {
        try await whileOpen {
            // It began while Paykit asked, so what Paykit found may be older.
            payments.hold()
            resumes.callBegan()
            resumes.callEnded(.undecided)
            try await waitUntil { payments.resumes == 2 }
            resumes.callBegan()
            payments.release()
            resumes.callEnded(.decided)
            try await expect(2)

            resumes.returned()
            try await expect(3)
        }
    }

    func testAReturnAsksForAPaymentCutOffByClosing() async throws {
        try await whileOpen { resumes.callBegan() }
        payments.entries = [payment(.paying)]
        resumes.callEnded(.undecided)
        resumes.returned()

        try await whileOpen {}
        XCTAssertEqual(payments.resumes, 2)
    }

    func testAResumeCutOffByClosingIsMadeUpFor() async throws {
        payments.hold()
        payments.error = CancellationError()
        try await whileOpen {}
        payments.error = nil

        try await whileOpen { try await expect(2) }

        // One that failed, whose pause ended while the node was off.
        resumes.forget()
        payments.error = URLError(.notConnectedToInternet)
        try await whileOpen {
            payments.hasNode = false
            clock.endLast()
            try await waitUntil { !resumes.isOwed }
        }
        (payments.error, payments.hasNode) = (nil, true)
        try await whileOpen { try await waitUntil { !resumes.isOwed } }
    }

    func testACallThatNeverReachedPaykitDoesNotCount() async throws {
        try await whileOpen {
            resumes.callBegan()
            resumes.callEnded(.notMade)
            resumes.returned()
            try await expect(1)
            XCTAssertEqual(payments.reads, 0)
        }
    }

    /// The next wallet can be another one, this one restored, or have paid on another phone.
    func testAForgottenWalletAsksAnew() async throws {
        try await whileOpen {}
        resumes.forget()
        try await whileOpen { try await expect(2) }
    }

    // MARK: How payments end

    func testEachEndThatTheMethodLearnsAsksOnce() async throws {
        payments.entries = [payment(.paying), payment(.paying, "a2")]
        try await whileOpen {
            for (asks, ended) in [attempt(.paid), attempt(.failed, "a2")].enumerated() {
                payments.onResume = { [payments, ended, finished = payment(.finished, ended.attemptId, paidByMethod: ended.state == .paid)] in
                    payments.entries = payments.entries.map { $0.attemptId == ended.attemptId ? finished : $0 }
                }
                resumes.ended(ended)
                try await expect(asks + 2)
            }
            resumes.returned()
            try await expect(3, "Nothing is open")
        }
    }

    func testASuccessOfAPaymentPaykitHasAsFailedAsksAtOnce() async throws {
        payments.entries = [payment(.finished), payment(.finished, "a2", paidByMethod: true), payment(.finished, "a3")]
        try await whileOpen {
            resumes.ended(attempt(.paid, "a2"))
            resumes.ended(attempt(.failed, "a3"))
            try await expect(1, "Paykit knows both")

            resumes.ended(attempt(.paid))
            try await expect(2)
        }
    }

    func testAnEndAsksAlsoWhenThePaymentsCannotBeRead() async throws {
        payments.entries = [payment(.paying)]
        try await whileOpen {
            payments.readError = URLError(.notConnectedToInternet)
            resumes.ended(attempt(.paid))
            try await expect(2)
        }
    }

    func testAPaymentThatPaykitCannotTellAboutAsksOnce() async throws {
        try await whileOpen {
            resumes.callBegan()
            payments.entries = [payment(.paying)]
            resumes.callEnded(.undecided)
            try await expect(2)
        }
        XCTAssertEqual(clock.pauses, [.seconds(60)])
    }

    func testHowAnotherPaymentEndedIsAskedAtOnceDuringAPayment() async throws {
        payments.entries = [payment(.paying), payment(.finished, "a2")]
        try await whileOpen {
            resumes.callBegan()
            resumes.returned()
            try await expect(1, "Nothing says that one ended")

            resumes.ended(attempt(.paid))
            try await expect(2)
            // Paykit has this one as failed.
            resumes.ended(attempt(.paid, "a2"))
            try await expect(3)
            resumes.callBegan()
            resumes.callEnded(.undecided)
            try await expect(4)

            payments.entries = [payment(.paying, "a3")]
            resumes.callBegan(attemptId: "a3")
            resumes.ended(attempt(.paid, "a3"))
            try await expect(4, "Its own call tells of it")
            resumes.callBegan()
            resumes.callBegan(attemptId: "a4")
            payments.entries.append(payment(.finished, "a4", paidByMethod: true))
            resumes.ended(attempt(.paid, "a4"))
            resumes.callEnded(.decided, attemptId: "a4")
            try await expect(4, "Paykit knows how it ended")
            resumes.callEnded(.decided, attemptId: "a3")
            try await expect(5)
        }
    }

    /// Its own call tells how a payment ended.
    func testNothingAsksDuringAPayment() async throws {
        try await whileOpen {
            payments.entries = [payment(.paying)]
            resumes.callBegan()
            resumes.callBegan()
            resumes.callBegan(attemptId: "a1")
            resumes.ended(attempt(.paid))
            resumes.returned()
            resumes.callEnded(.decided)
            try await expect(1)

            resumes.callEnded(.decided)
            try await expect(2)
        }
    }

    func testReasonsDuringACallMakeOneMore() async throws {
        payments.entries = [payment(.paying), payment(.paying, "a2")]
        payments.hold()
        try await whileOpen {
            resumes.ended(attempt(.paid))
            resumes.ended(attempt(.paid, "a2"))
            resumes.returned()
            try await expect(1, "One at a time")

            payments.release()
            try await expect(2)
        }
    }

    // MARK: While one is open

    func testThePausesGrowAndANewReasonStartsThemAgain() async throws {
        payments.entries = [payment(.paying)]
        try await whileOpen {
            for (index, minutes) in [1, 2, 4, 5, 5].enumerated() {
                try await waitUntil { clock.pauses.count == index + 1 }
                XCTAssertEqual(clock.pauses.last, .seconds(60 * minutes))
                try await expect(index + 1, "Not before the pause is over")
                clock.endLast()
            }
            try await expect(6)

            resumes.returned()
            try await expect(7)
            XCTAssertEqual(clock.pauses.last, .seconds(60))

            payments.onResume = { [payments, finished = payment(.finished, paidByMethod: true)] in payments.entries = [finished] }
            clock.endLast()
            try await expect(8)
        }
        XCTAssertEqual(clock.pauses.count, 7, "None once nothing is open")
    }

    /// A payment under an Allowance waits until Paykit was asked.
    func testAResumeThatFailedIsRepeatedAfterThePause() async throws {
        payments.error = URLError(.notConnectedToInternet)
        try await whileOpen {
            try await waitUntil { clock.pauses == [.seconds(60)] }
            XCTAssertTrue(resumes.isOwed)
            clock.endLast()
            try await waitUntil { clock.pauses == [.seconds(60), .seconds(120)] }
            XCTAssertTrue(resumes.isOwed)
            payments.error = nil
            clock.endLast()
            try await expect(3)
            XCTAssertFalse(resumes.isOwed)
        }
        XCTAssertEqual(clock.pauses.count, 2)
    }

    /// A node that restarted meanwhile can be what failed it. One that fails again without that waits for its pause.
    func testAResumeThatFailedAsTheNodeRestartedIsRepeatedAtOnceAndOnce() async throws {
        payments.entries = [payment(.paying)]
        payments.hold()
        try await whileOpen {
            payments.error = URLError(.notConnectedToInternet)
            await restartNode()
            payments.release()
            try await expect(2)
            XCTAssertTrue(resumes.isOwed)
        }
    }

    // MARK: After a read of the feed

    /// Such as one whose payee sent something that Paykit hasn't judged yet.
    func testAPaymentPaykitCantTellOfIsAskedAboutAgainOnceTheFeedWasRead() async throws {
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        try await whileOpen {
            payments.onResume = { [payments, finished = payment(.finished, paidByMethod: true)] in
                payments.entries = [finished]
                payments.uncertain = []
            }
            resumes.feedWasRead()
            try await expect(2, "Not only after the pause")
            resumes.feedWasRead()
            try await expect(2, "It is finished")
        }
        XCTAssertEqual(clock.pauses, [.seconds(60)])
    }

    /// Paykit holds the wallet for seconds while it asks, so one that it never can tell of doesn't have it ask after every read.
    func testAPaymentThatStaysUncertainHasPaykitAskAfterOneReadOnly() async throws {
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        try await whileOpen {
            for _ in 1 ... 3 {
                resumes.feedWasRead()
                try await expect(2)
            }
            clock.endLast()
            try await expect(3, "The pause stays")
            resumes.feedWasRead()
            try await expect(3)
        }
    }

    /// Such as one that was on its way when Paykit asked first.
    func testAPaymentThatTurnsUncertainAfterAPauseIsAskedAboutOnceTheFeedWasRead() async throws {
        payments.entries = [payment(.paying), payment(.paying, "a2")]
        payments.uncertain = ["a2"]
        try await whileOpen {
            resumes.feedWasRead()
            try await expect(2)
            payments.uncertain = ["a1", "a2"]
            clock.endLast()
            try await expect(3)
            resumes.feedWasRead()
            try await expect(4, "Not only after the next pause")
            resumes.feedWasRead()
            try await expect(4)
        }
    }

    /// As while the reads fail for some minutes.
    func testAPauseThatEndsBeforeTheFeedIsReadLeavesTheReadToAskAgain() async throws {
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        try await whileOpen {
            clock.endLast()
            try await expect(2)
            clock.endLast()
            try await expect(3)
            payments.error = URLError(.notConnectedToInternet)
            clock.endLast()
            try await expect(4)
            payments.error = nil

            resumes.feedWasRead()
            try await expect(5)
            resumes.feedWasRead()
            try await expect(5)
        }
    }

    func testAnAskAfterAReadThatFailsIsMadeUpForAfterTheNextRead() async throws {
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        try await whileOpen {
            payments.error = URLError(.notConnectedToInternet)
            resumes.feedWasRead()
            try await expect(2)
            XCTAssertTrue(resumes.isOwed)
            payments.error = nil
            resumes.feedWasRead()
            try await expect(3)
            XCTAssertFalse(resumes.isOwed)
            resumes.feedWasRead()
            try await expect(3)
        }
    }

    func testAnAskThatFailsAfterAReadIsMadeUpForAfterTheNextReadWhateverHadItAsk() async throws {
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        for endsAfterAPause in [false, true] {
            resumes.forget()
            let asked = payments.resumes
            try await whileOpen {
                payments.error = URLError(.notConnectedToInternet)
                if endsAfterAPause {
                    // The read ends while the payments are looked at.
                    payments.onList = { [resumes] in resumes.feedWasRead() }
                    clock.endLast()
                } else {
                    // Both came while a payment was made.
                    resumes.callBegan()
                    resumes.returned()
                    resumes.feedWasRead()
                    resumes.callEnded(.notMade)
                }
                try await expect(asked + 2)
                XCTAssertTrue(resumes.isOwed, "after a pause: \(endsAfterAPause)")
                payments.error = nil

                resumes.feedWasRead()
                try await expect(asked + 3, "Not only after the pause")
                resumes.feedWasRead()
                try await expect(asked + 3)
            }
        }
    }

    /// Paykit waits for the lists and the wallet first.
    func testAReadThatEndsBeforePaykitAnswersIsNotTheOneAnUncertainPaymentWaitsFor() async throws {
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        try await whileOpen {
            payments.hold()
            resumes.returned()
            try await waitUntil { payments.resumes == 2 }
            resumes.feedWasRead()
            payments.release()
            try await expect(2)

            resumes.feedWasRead()
            try await expect(3, "Not only after the pause")
            resumes.feedWasRead()
            try await expect(3)
        }
    }

    func testAReadThatEndsWhilePaykitsAnswerIsHandledHasItAskAgain() async throws {
        payments.entries = [payment(.paying)]
        payments.uncertain = ["a1"]
        payments.onAnswer = { [payments, resumes] in
            payments.onAnswer = nil
            resumes.feedWasRead()
        }
        try await whileOpen(asks: 2) {
            resumes.feedWasRead()
            try await expect(2)
        }
    }

    /// It isn't new once they load again.
    func testAPaymentNamedWhileThePaymentsDontLoadIsAskedAboutAfterOneReadOnly() async throws {
        payments.entries = [payment(.paying), payment(.paying, "a2")]
        payments.uncertain = ["a1"]
        try await whileOpen {
            payments.uncertain = ["a1", "a2"]
            payments.areUnread = true
            resumes.feedWasRead()
            try await expect(2)
            payments.areUnread = false
            resumes.feedWasRead()
            try await expect(3, "Not only after the pause")
            resumes.feedWasRead()
            try await expect(3, "It was asked about again")
        }
    }

    func testAReadOfTheFeedAsksNothingWhereNoneIsUncertain() async throws {
        payments.entries = [payment(.paying)]
        try await whileOpen {
            resumes.feedWasRead()
            try await expect(1)
        }
        XCTAssertEqual(clock.pauses, [.seconds(60)], "The pause goes on")
    }

    // MARK: Without the node

    func testNothingIsLookedUpBeforeTheNodeRuns() async throws {
        payments.hasNode = false
        payments.entries = [payment(.finished, paidByMethod: true)]
        try await whileOpen(asks: 0) {
            resumes.returned()
            try await expect(0)
            payments.hasNode = true
            resumes.nodeStarted()
            try await expect(1)
            resumes.nodeStarted()
            resumes.returned()
            try await expect(1)
        }
    }

    /// Until Paykit asked it refuses to pay an open payment's request again.
    func testAnOpenPaymentIsLookedUpOnceBeforeTheNodeRuns() async throws {
        payments.hasNode = false
        payments.entries = [payment(.paying)]
        try await whileOpen {
            resumes.returned()
            resumes.ended(attempt(.paid))
            try await expect(1)
            payments.hasNode = true
            resumes.nodeStarted()
            try await expect(2)
        }
    }

    func testAResumeDuringWhichTheNodeStoppedIsRepeated() async throws {
        payments.onResume = { [payments] in payments.hasNode = false }
        try await whileOpen {
            resumes.returned()
            try await expect(1)
            payments.hasNode = true
            resumes.nodeStarted()
            try await expect(2)
            resumes.returned()
            try await expect(2)
        }
    }
}

private extension PaykitPaymentResumes {
    /// The feed was read to its end, and what that brought is handled at once.
    func feedWasRead() {
        feedWasRead(feedAnswered())
    }
}
