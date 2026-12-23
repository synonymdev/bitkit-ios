@testable import Bitkit
import BitkitCore
import enum BreezSdkSpark.SdkError
import XCTest

final class PaykitRailCancellationTests: XCTestCase {
    /// Each rail's send reports the shared check's refusal in its own shape; every one of them reads as sent nothing.
    func testEveryRailReadsTheSharedCheckAsCancelledBeforeDispatch() {
        let stopped = PaykitRailCancellation.Stopped()
        let rails: [(rail: String, error: Error)] = [
            ("lightning", stopped),
            ("lightning through the app", Bitkit.AppError(message: "refused", debugMessage: nil, underlyingError: stopped)),
            ("swap hold invoice", Bitkit.AppError(message: "refused", debugMessage: nil, underlyingError: stopped)),
            ("savings", OnchainSendAttemptError.preDispatch(stopped)),
            ("savings cancelled", OnchainSendAttemptError.preDispatch(CancellationError())),
            ("spark", SparkWithdrawalNotSent(underlying: stopped)),
            ("spark cancelled", SparkWithdrawalNotSent(underlying: CancellationError())),
        ]

        for (rail, error) in rails {
            XCTAssertTrue(PaykitRailCancellation.stoppedBeforeDispatch(error), rail)
            XCTAssertFalse(PaykitLivePaymentRails.sentNothing(error), "\(rail): the cancelled check decides, not the refusal rule")
        }
        XCTAssertFalse(PaykitRailCancellation.stoppedBeforeDispatch(SparkWithdrawalNotSent(underlying: URLError(.timedOut))))
        XCTAssertFalse(PaykitRailCancellation.stoppedBeforeDispatch(OnchainSendAttemptError.preDispatch(URLError(.timedOut))))
    }

    func testASparkWithdrawalStillPendingIsInDoubtAndOnlyARefusedOneIsNotSent() {
        let pending = Bitkit.AppError(message: "wallet__payment_failed_description", debugMessage: "Spark withdrawal 'w' is still pending")
        XCTAssertNil(PaykitLivePaymentRails.sparkRefusal(pending), "A pending withdrawal can still go out, so it is never failed or sent again")
        XCTAssertEqual(
            PaykitLivePaymentRails.sparkRefusal(SparkWithdrawalNotSent(underlying: pending)), "spark withdrawal refused"
        )
    }

    func testARefusedSparkWithdrawalSaysWhetherItsReviewIsOutdated() {
        let reasons: [(Error, String)] = [
            (CancellationError(), "cancelled"),
            (SparkWithdrawalFeeIncreased(feeSats: 400, shownFeeSats: 300), PaykitLivePaymentRails.feeAboveReviewed),
            (SdkError.InsufficientFunds(tokenIdentifier: nil), PaykitPaymentRefusal.routeChanged.rawValue),
        ]
        for (error, reason) in reasons {
            XCTAssertEqual(PaykitLivePaymentRails.sparkRefusal(SparkWithdrawalNotSent(underlying: error)), reason)
        }
    }

    func testTheCheckRefusesOnlyACancelledPayment() async {
        XCTAssertNoThrow(try PaykitRailCancellation.check())

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return Result { try PaykitRailCancellation.check() }
        }
        guard case let .failure(error) = await task.value else { return XCTFail("A cancelled payment passed the check") }
        XCTAssertTrue(error is PaykitRailCancellation.Stopped)
    }

    func testTheCheckRefusesAPaymentWhoseRequestEndedMeanwhile() throws {
        let clock = LockedClock(1000)
        let request = PaykitReviewedRequest(expiresAtMs: 2000, now: { clock.now })

        try PaykitRailCancellation.$request.withValue(request) {
            XCTAssertNoThrow(try PaykitRailCancellation.check())
            clock.now = 2000
            XCTAssertNoThrow(try PaykitRailCancellation.check(), "Its own millisecond is still in time")
            clock.now = 2001
            XCTAssertThrowsError(try PaykitRailCancellation.check()) { XCTAssertTrue($0 is PaykitRailCancellation.Stopped) }
        }
        XCTAssertEqual(request.refusal, .requestExpired)

        let cancelled = PaykitReviewedRequest(expiresAtMs: nil)
        cancelled.close()
        try PaykitRailCancellation.$request.withValue(cancelled) {
            XCTAssertThrowsError(try PaykitRailCancellation.check())
        }
        XCTAssertNoThrow(try PaykitRailCancellation.check(), "Another payment goes on")
    }

    func testTheChecksRefuseAPaymentWhoseWalletClosed() throws {
        let hasClosed = LockedFlag()
        try PaykitRailCancellation.$isWalletOpen.withValue({ !hasClosed.isSet }) {
            let queued = PaykitRailCancellation.submissionCheck()
            XCTAssertNoThrow(try PaykitRailCancellation.check())
            XCTAssertNoThrow(try queued())

            hasClosed.set()

            XCTAssertThrowsError(try PaykitRailCancellation.check()) { XCTAssertTrue($0 is PaykitRailCancellation.Stopped) }
            XCTAssertThrowsError(try queued()) { XCTAssertTrue($0 is PaykitRailCancellation.Stopped) }
        }
        XCTAssertNoThrow(try PaykitRailCancellation.check(), "Another wallet's payment goes on")
    }

    func testASparkWithdrawalForAPaymentThatEndedClosesItsJournalAndSendsNothing() async {
        for end in PaykitPaymentEnd.allCases {
            let closed = LockedFlag()
            let result = await end.afterOneCheck {
                await outcome {
                    try PaykitRailCancellation.check()
                    try await SparkManager.startJournaledWithdrawal(
                        writeJournal: {},
                        beforeSend: { try PaykitRailCancellation.check() },
                        closeUnsent: { closed.set() }
                    )
                }
            }

            guard case let .failure(error) = result else { return XCTFail("\(end): the withdrawal went on to send") }
            XCTAssertTrue(PaykitRailCancellation.stoppedBeforeDispatch(error), "\(end)")
            XCTAssertTrue(closed.isSet, "\(end): the journal closes as unsent")
        }
    }

    func testACancelledSparkWithdrawalClosesItsJournalAndSendsNothing() async {
        let closed = LockedFlag()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome {
                try await SparkManager.startJournaledWithdrawal(
                    writeJournal: {},
                    beforeSend: { try PaykitRailCancellation.check() },
                    closeUnsent: { closed.set() }
                )
            }
        }

        guard case let .failure(error) = await task.value else { return XCTFail("A cancelled withdrawal went on to send") }
        XCTAssertTrue(PaykitRailCancellation.stoppedBeforeDispatch(error))
        XCTAssertTrue(closed.isSet, "The journal closes as unsent")
    }

    func testACancelledUsdtPaymentIsRefusedAsNotSentBeforeItNeedsTheWallet() async {
        let quote = UsdtQuote(bridgeProvider: nil, id: "quote", recipient: "recipient", destination: .arbitrum,
                              amount: 1_000_000, receivedAmount: 1_000_000, maximumFee: 20, expiresAt: UInt64.max)
        // With no wallet, a send that went on would fail as unavailable instead.
        let rail = PaykitUsdtLiveRail(manager: { nil })
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome { try await rail.send(quote) }
        }

        guard case let .failure(error) = await task.value else { return XCTFail("A cancelled USDT payment went on") }
        XCTAssertEqual(error as? PaykitRailError, .notSent("cancelled"))
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.withLock { value }
    }

    func set() {
        lock.withLock { value = true }
    }
}

private final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64

    init(_ value: UInt64) {
        self.value = value
    }

    var now: UInt64 {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private func outcome(_ body: () async throws -> Void) async -> Result<Void, Error> {
    do {
        try await body()
        return .success(())
    } catch {
        return .failure(error)
    }
}
