@testable import Bitkit
import BitkitCore
import XCTest

final class PubkySwapsTrackerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "PubkySwapsTrackerTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testACommittedSwapIsKeptForTheNextLaunch() async {
        let tracker = makeTracker(ScriptedAdvance([.success(.awaitingPayment)]))
        await tracker.didCommit("swap")
        XCTAssertEqual(store.swapIds, ["swap"])
    }

    func testResumeAdvancesUntilTheClaimConfirmsThenForgetsTheSwap() async throws {
        let advance = ScriptedAdvance([.success(.claimBroadcast(txid: "tx")), .success(.claimBroadcast(txid: "tx")), .success(.claimed(txid: "tx"))])
        let tracker = makeTracker(advance)
        store.track(["swap"])

        await tracker.resume()

        try await waitUntilFinished(tracker, "swap")
        let calls = await advance.calls
        XCTAssertEqual(calls, 3)
    }

    func testATransientAdvanceFailureKeepsAdvancing() async throws {
        let advance = ScriptedAdvance([.failure(PubkySwapError.Transport(errorDetails: "offline")), .success(.claimed(txid: "tx"))])
        let tracker = makeTracker(advance)
        store.track(["swap"])

        await tracker.resume()

        try await waitUntilFinished(tracker, "swap")
        let calls = await advance.calls
        XCTAssertEqual(calls, 2)
    }

    func testAnAdvanceThatKeepsFailingBacksOff() async throws {
        let advance = ScriptedAdvance([.failure(PubkySwapError.Transport(errorDetails: "unreachable electrum"))])
        let tracker = makeTracker(advance)
        store.track(["swap"])

        await tracker.resume()
        try await Task.sleep(for: .seconds(1))

        let calls = await advance.calls
        await tracker.resetForWipe()
        // 1 s at a 5 ms interval: a loop that never backs off advances ~100+ times.
        XCTAssertLessThanOrEqual(calls, 20, "advance called \(calls) times in 1 s while every call failed: no backoff")
    }

    func testOnlyTheBackgroundLoopBacksOffAndAtMost64Intervals() {
        XCTAssertEqual(PubkySwapsTracker.backoff(afterFailures: 0, untilConfirmed: true), 1)
        XCTAssertEqual(PubkySwapsTracker.backoff(afterFailures: 3, untilConfirmed: true), 8)
        XCTAssertEqual(PubkySwapsTracker.backoff(afterFailures: 40, untilConfirmed: true), 64)
        XCTAssertEqual(PubkySwapsTracker.backoff(afterFailures: 3, untilConfirmed: false), 1)
    }

    func testResumeRetriesASwapThatIsBackingOff() async throws {
        let advance = ScriptedAdvance([.failure(PubkySwapError.Transport(errorDetails: "unreachable electrum"))])
        let tracker = PubkySwapsTracker(
            store: store,
            advance: { _ in try await advance.next() },
            isHoldPaymentFailed: { _ in false },
            claimPollInterval: .milliseconds(20),
            confirmationPollInterval: .milliseconds(20)
        )
        store.track(["swap"])
        await tracker.resume()

        // After 6 failures in a row the loop sleeps 64 intervals (~1.28 s).
        var before = 0
        for _ in 0 ..< 400 {
            before = await advance.calls
            if before >= 6 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(before, 6)

        // A node start resumes the swaps again.
        await tracker.resume()
        try await Task.sleep(for: .milliseconds(500))

        let after = await advance.calls
        await tracker.resetForWipe()
        XCTAssertGreaterThan(
            after,
            before,
            "resume() on a node start did not advance a backing-off swap: \(before) calls before, \(after) 500 ms after"
        )
    }

    func testResumeDuringAFailingAdvanceAdvancesAgainWithoutOverlapping() async throws {
        let advance = SlowFailingAdvance(delay: .milliseconds(200))
        let tracker = PubkySwapsTracker(
            store: store,
            advance: { _ in try await advance.next() },
            isHoldPaymentFailed: { _ in false },
            claimPollInterval: .seconds(10),
            confirmationPollInterval: .seconds(10)
        )
        store.track(["swap"])
        await tracker.resume()
        try await Task.sleep(for: .milliseconds(50))

        // A node start while the first advance is under way, which then fails and would start a 20 s backoff.
        await tracker.resume()

        var calls = 0
        for _ in 0 ..< 200 {
            calls = await advance.calls
            if calls >= 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let maxInFlight = await advance.maxInFlight
        await tracker.resetForWipe()
        XCTAssertGreaterThanOrEqual(calls, 2, "The advance under way at the node start was not followed by another")
        XCTAssertEqual(maxInFlight, 1, "The node start overlapped a second advance with the one under way")
    }

    func testResumeForgetsAFailedSwapOrOneBitkitCoreDoesNotKnow() async throws {
        let outcomes: [Result<PubkySwapRouteState, Error>] = [
            .success(.failed(reason: "refunded")),
            .failure(PubkySwapError.NotFound(errorDetails: "swap")),
        ]
        for outcome in outcomes {
            let advance = ScriptedAdvance([outcome, .success(.claimed(txid: "tx"))])
            let tracker = makeTracker(advance)
            store.track(["swap"])

            await tracker.resume()

            try await waitUntilFinished(tracker, "swap")
            let calls = await advance.calls
            XCTAssertEqual(calls, 1)
        }
    }

    func testResumeStopsASwapWhoseHoldPaymentFailed() async throws {
        let advance = ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))])
        let tracker = makeTracker(advance, isHoldPaymentFailed: { $0.paymentHash == "hash" })
        await tracker.didCommit("swap")
        await tracker.watchHold(PubkySwapHoldPayment(paymentHash: "hash", invoice: "lnbcrt1"), swapId: "swap")

        await tracker.resume()

        try await waitUntilFinished(tracker, "swap")
        XCTAssertNil(store.holdPayment(for: "swap"))
        let calls = await advance.calls
        XCTAssertEqual(calls, 0)
        do {
            _ = try await tracker.awaitClaim(swapId: "swap", timeout: 1)
            XCTFail("A swap whose hold failed is not awaited")
        } catch PubkySwapClaimError.holdFailed {}
    }

    func testARestoredSwapStopsOnceTheHoldPaymentBitkitCoreReportsFails() async throws {
        let advance = ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))], paymentHash: "hash")
        let tracker = makeTracker(advance, isHoldPaymentFailed: { $0 == PubkySwapHoldPayment(paymentHash: "hash", invoice: nil) })
        _ = await tracker.adoptRestored(restored: ["swap"], known: [])

        await tracker.resume()

        try await waitUntilFinished(tracker, "swap")
        XCTAssertNil(store.holdPayment(for: "swap"))
        let calls = await advance.calls
        XCTAssertEqual(calls, 1, "The first advance reports the hash, and the next check finds that payment failed")
        do {
            _ = try await tracker.awaitClaim(swapId: "swap", timeout: 1)
            XCTFail("A swap whose hold failed is not awaited")
        } catch PubkySwapClaimError.holdFailed {}
    }

    func testARestoredSwapsClaimWaitStopsWhenItsHoldFailedBeforeTheHashWasOnRecord() async throws {
        let advance = ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))], paymentHash: "hash")
        let tracker = makeTracker(advance, isHoldPaymentFailed: { $0 == PubkySwapHoldPayment(paymentHash: "hash", invoice: nil) })
        _ = await tracker.adoptRestored(restored: ["swap"], known: [])

        do {
            _ = try await tracker.awaitClaim(swapId: "swap", timeout: 5)
            XCTFail("The hold payment failed")
        } catch PubkySwapClaimError.holdFailed {} catch {
            XCTFail("Unexpected \(error)")
        }

        let calls = await advance.calls
        XCTAssertEqual(calls, 1, "The first advance reports the hash, and the wait checks that payment at once")
        XCTAssertEqual(store.swapIds, [])
        XCTAssertNil(store.holdPayment(for: "swap"))
        let isAdvancing = await tracker.isAdvancing("swap")
        XCTAssertFalse(isAdvancing)
        let known = await tracker.adoptRestored(restored: [], known: ["swap"]).known
        XCTAssertEqual(known, [], "A later restore leaves the dropped swap alone")
    }

    func testARestoredSwapsClaimWaitStopsWhenItsHoldFailsAfterTheFirstCheck() async throws {
        let advance = ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))], paymentHash: "hash")
        // The first check finds the hold pending, or the rail not yet synced.
        let checks = HoldChecks(failsFrom: 2)
        let tracker = makeTracker(advance, isHoldPaymentFailed: { _ in await checks.next() })
        _ = await tracker.adoptRestored(restored: ["swap"], known: [])

        var outcome: Error?
        do {
            _ = try await tracker.awaitClaim(swapId: "swap", timeout: 1)
        } catch {
            outcome = error
        }

        let advances = await advance.calls
        let holdChecks = await checks.calls
        let tracked = store.swapIds
        await tracker.resetForWipe()
        guard case PubkySwapClaimError.holdFailed? = outcome else {
            return XCTFail("Expected holdFailed, got \(String(describing: outcome)) after \(advances) advances and \(holdChecks) hold checks")
        }
        XCTAssertEqual(advances, 1, "The wait checks the hold again before the next advance")
        XCTAssertEqual(tracked, [])
    }

    func testTheSendFlowsClaimWaitLeavesItsHoldPaymentToTheSendFlow() async throws {
        let advance = ScriptedAdvance([
            .success(.awaitingLockup(confirmations: 0, required: 1)),
            .success(.claimBroadcast(txid: "claim")),
        ])
        let tracker = makeTracker(advance, isHoldPaymentFailed: { _ in true })
        await tracker.didCommit("swap")
        await tracker.watchHold(PubkySwapHoldPayment(paymentHash: "hash", invoice: "lnbcrt1"), swapId: "swap")

        // The send flow watches its own hold payment, so the history the check reads never ends this wait.
        let txid = try await tracker.awaitClaim(swapId: "swap", timeout: 5)
        await tracker.resetForWipe()

        XCTAssertEqual(txid, "claim")
    }

    func testADropDuringTheHoldCheckStopsTheSwapBeforeItAdvances() async throws {
        let advance = ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))])
        let checks = SlowHoldChecks(delay: .milliseconds(200))
        let tracker = makeTracker(advance, isHoldPaymentFailed: { _ in await checks.next() })
        await tracker.didCommit("swap")
        await tracker.watchHold(PubkySwapHoldPayment(paymentHash: "hash", invoice: "lnbcrt1"), swapId: "swap")
        await tracker.resume()
        for _ in 0 ..< 400 {
            if await checks.calls > 0 {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        // The send flow drops the swap while the background loop checks its hold payment.
        await tracker.drop("swap")
        try await Task.sleep(for: .milliseconds(300))

        let holdChecks = await checks.calls
        let calls = await advance.calls
        XCTAssertEqual(holdChecks, 1)
        XCTAssertEqual(calls, 0, "A swap dropped during the check never advances")
    }

    func testAnAdvanceKeepsTheHoldPaymentTheAppRecorded() async throws {
        let advance = ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))], paymentHash: "hash")
        let tracker = makeTracker(advance)
        let hold = PubkySwapHoldPayment(paymentHash: "hash", invoice: "lnbcrt1")
        await tracker.didCommit("swap")
        await tracker.watchHold(hold, swapId: "swap")

        await tracker.resume()
        for _ in 0 ..< 400 {
            if await advance.calls >= 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        let calls = await advance.calls
        let recorded = store.holdPayment(for: "swap")
        await tracker.resetForWipe()
        XCTAssertGreaterThanOrEqual(calls, 2)
        XCTAssertEqual(recorded, hold, "The hash bitkit-core reports does not replace the invoice the app recorded")
    }

    func testDropStopsAdvancingAndForgetsTheSwap() async {
        let tracker = makeTracker(ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))]))
        await tracker.didCommit("swap")
        await tracker.resume()
        let isAdvancing = await tracker.isAdvancing("swap")
        XCTAssertTrue(isAdvancing)

        await tracker.drop("swap")

        let isStillAdvancing = await tracker.isAdvancing("swap")
        XCTAssertFalse(isStillAdvancing)
        XCTAssertEqual(store.swapIds, [])
        await tracker.resume()
        let isAdvancingAgain = await tracker.isAdvancing("swap")
        XCTAssertFalse(isAdvancingAgain)
    }

    func testAwaitClaimReturnsAtTheBroadcastAndKeepsAdvancingUntilConfirmed() async throws {
        let advance = ScriptedAdvance([.success(.claimBroadcast(txid: "tx")), .success(.claimBroadcast(txid: "tx")), .success(.claimed(txid: "tx"))])
        let tracker = makeTracker(advance)
        await tracker.didCommit("swap")

        let txid = try await tracker.awaitClaim(swapId: "swap", timeout: 5)

        XCTAssertEqual(txid, "tx")
        XCTAssertEqual(store.swapIds, ["swap"])
        try await waitUntilFinished(tracker, "swap")
    }

    func testAwaitClaimThatRunsOutKeepsAdvancing() async throws {
        let tracker = makeTracker(ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))]))
        await tracker.didCommit("swap")

        do {
            _ = try await tracker.awaitClaim(swapId: "swap", timeout: 0)
            XCTFail("The wait should run out")
        } catch PubkySwapClaimError.timedOut {}

        let isAdvancing = await tracker.isAdvancing("swap")
        XCTAssertTrue(isAdvancing)
        XCTAssertEqual(store.swapIds, ["swap"])
        await tracker.resetForWipe()
    }

    func testAwaitClaimForgetsAFailedSwap() async {
        let tracker = makeTracker(ScriptedAdvance([.success(.failed(reason: "refunded"))]))
        await tracker.didCommit("swap")

        do {
            _ = try await tracker.awaitClaim(swapId: "swap", timeout: 5)
            XCTFail("The swap failed")
        } catch PubkySwapClaimError.failed {} catch {
            XCTFail("Unexpected \(error)")
        }

        XCTAssertEqual(store.swapIds, [])
        let isAdvancing = await tracker.isAdvancing("swap")
        XCTAssertFalse(isAdvancing)
    }

    func testRestoreLeavesTheSwapsThisSessionCommittedOrDroppedToTheSendFlow() async {
        let tracker = makeTracker(ScriptedAdvance([.success(.awaitingPayment)]))
        await tracker.didCommit("committed")
        await tracker.didCommit("dropped")
        await tracker.drop("dropped")

        let adopted = await tracker.adoptRestored(restored: ["restored"], known: ["committed", "dropped", "known"])

        XCTAssertEqual(adopted.restored, ["restored"])
        XCTAssertEqual(adopted.known, ["known"])
        XCTAssertEqual(Set(store.swapIds), ["committed", "restored", "known"])
    }

    func testWipeStopsAndForgetsEverySwap() async {
        let tracker = makeTracker(ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))]))
        await tracker.didCommit("swap")
        await tracker.watchHold(PubkySwapHoldPayment(paymentHash: "hash", invoice: "lnbcrt1"), swapId: "swap")
        await tracker.resume()

        await tracker.resetForWipe()

        let isAdvancing = await tracker.isAdvancing("swap")
        XCTAssertFalse(isAdvancing)
        XCTAssertEqual(store.swapIds, [])
        XCTAssertNil(store.holdPayment(for: "swap"))
    }

    func testAWipeEndsAClaimWaitWithoutAdvancingItsSwapAgain() async throws {
        let advance = ScriptedAdvance([.success(.awaitingLockup(confirmations: 0, required: 1))])
        let tracker = makeTracker(advance)
        await tracker.didCommit("swap")
        let wait = Task { try await tracker.awaitClaim(swapId: "swap", timeout: 5) }
        try await Task.sleep(for: .milliseconds(20))

        await tracker.resetForWipe()

        do {
            _ = try await wait.value
            XCTFail("A wipe ends the wait")
        } catch is CancellationError {}
        let callsAtWipe = await advance.calls
        try await Task.sleep(for: .milliseconds(50))
        let callsLater = await advance.calls
        XCTAssertEqual(callsLater, callsAtWipe, "Nothing advances the wiped wallet's swap")
        let isAdvancing = await tracker.isAdvancing("swap")
        XCTAssertFalse(isAdvancing)
        XCTAssertEqual(store.swapIds, [])
    }

    // MARK: - Helpers

    private var store: UnfinishedPubkySwapsStore {
        UnfinishedPubkySwapsStore(defaults: defaults)
    }

    private func makeTracker(
        _ advance: ScriptedAdvance,
        isHoldPaymentFailed: @escaping @Sendable (PubkySwapHoldPayment) async -> Bool = { _ in false }
    ) -> PubkySwapsTracker {
        PubkySwapsTracker(
            store: store,
            advance: { _ in try await advance.next() },
            isHoldPaymentFailed: isHoldPaymentFailed,
            claimPollInterval: .milliseconds(5),
            confirmationPollInterval: .milliseconds(5)
        )
    }

    private func waitUntilFinished(_ tracker: PubkySwapsTracker, _ swapId: String) async throws {
        for _ in 0 ..< 400 {
            let isAdvancing = await tracker.isAdvancing(swapId)
            if !isAdvancing, !store.swapIds.contains(swapId) {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Swap \(swapId) still advancing")
    }
}

/// Answers a hold payment check with "not failed" until the given call, as for a hold that fails later or a rail that
/// has not synced yet.
private actor HoldChecks {
    private let failsFrom: Int
    private(set) var calls = 0

    init(failsFrom: Int) {
        self.failsFrom = failsFrom
    }

    func next() -> Bool {
        calls += 1
        return calls >= failsFrom
    }
}

/// Answers each hold payment check with "not failed" after a delay, or once its task is cancelled, as a lookup still
/// running when the swap is dropped.
private actor SlowHoldChecks {
    private let delay: Duration
    private(set) var calls = 0

    init(delay: Duration) {
        self.delay = delay
    }

    func next() async -> Bool {
        calls += 1
        try? await Task.sleep(for: delay)
        return false
    }
}

/// Answers each advance with the next scripted outcome, repeating the last one, and the hold payment's hash if given.
actor ScriptedAdvance {
    private let outcomes: [Result<PubkySwapRouteState, Error>]
    private let paymentHash: String?
    private(set) var calls = 0

    init(_ outcomes: [Result<PubkySwapRouteState, Error>], paymentHash: String? = nil) {
        self.outcomes = outcomes
        self.paymentHash = paymentHash
    }

    func next() throws -> PubkySwapAdvance {
        defer { calls += 1 }
        return try PubkySwapAdvance(state: outcomes[min(calls, outcomes.count - 1)].get(), paymentHash: paymentHash)
    }
}

/// Fails each advance after a delay, as against an unreachable Electrum server, recording how many ran at once.
actor SlowFailingAdvance {
    private let delay: Duration
    private(set) var calls = 0
    private(set) var maxInFlight = 0
    private var inFlight = 0

    init(delay: Duration) {
        self.delay = delay
    }

    func next() async throws -> PubkySwapAdvance {
        calls += 1
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1 }
        try await Task.sleep(for: delay)
        throw PubkySwapError.Transport(errorDetails: "unreachable electrum")
    }
}
