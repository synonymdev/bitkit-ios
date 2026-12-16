@testable import Bitkit
import LDKNode
import SwiftUI
import XCTest

@MainActor
final class NodeStartRetryTests: XCTestCase {
    private struct StartFailure: Error {}

    /// Stands in for the wallet, the network and the Recovery screen behind a `NodeRestarter`.
    private final class Harness {
        var state = NodeLifecycleState.errorStarting(cause: StartFailure())
        var isConnected = true
        var walletExists: Bool? = true
        var isRecoveryShown = false
        var appState = UIApplication.State.active
        var startHaptics: [Bool] = []
        var stopCalls = 0
        var stopError: Error?
        /// Runs inside the start, to change the world while the start is in flight.
        var duringStart: (() -> Void)?

        func makeRestarter() -> NodeRestarter {
            NodeRestarter(
                nodeState: { self.state },
                isConnected: { self.isConnected },
                walletExists: { self.walletExists },
                isRecoveryShown: { self.isRecoveryShown },
                appState: { self.appState },
                start: { playsErrorHaptic in
                    self.startHaptics.append(playsErrorHaptic)
                    self.duringStart?()
                },
                stop: {
                    self.stopCalls += 1
                    if let error = self.stopError {
                        throw error
                    }
                }
            )
        }
    }

    // MARK: Retry on returning to the foreground

    func testRetriesAFailedStartAfterReturningFromTheBackground() async {
        let harness = Harness()
        await harness.makeRestarter().retryOnForeground(returnedFromBackground: true)?.value
        XCTAssertEqual(harness.startHaptics.count, 1)
    }

    func testDoesNotRetryOnAnInactiveBlipThatNeverEnteredTheBackground() async {
        let harness = Harness()
        let task = harness.makeRestarter().retryOnForeground(returnedFromBackground: false)
        await task?.value
        XCTAssertNil(task)
        XCTAssertTrue(harness.startHaptics.isEmpty)
    }

    func testDoesNotRetryWhileOffline() async {
        let harness = Harness()
        harness.isConnected = false
        await harness.makeRestarter().retryOnForeground(returnedFromBackground: true)?.value
        XCTAssertTrue(harness.startHaptics.isEmpty)
    }

    func testDoesNotRetryWithoutAWallet() async {
        for walletExists in [false, nil] {
            let harness = Harness()
            harness.walletExists = walletExists
            await harness.makeRestarter().retryOnForeground(returnedFromBackground: true)?.value
            XCTAssertTrue(harness.startHaptics.isEmpty, "\(String(describing: walletExists))")
        }
    }

    func testDoesNotRetryWhileTheRecoveryScreenIsShown() async {
        let harness = Harness()
        harness.isRecoveryShown = true
        await harness.makeRestarter().retryOnForeground(returnedFromBackground: true)?.value
        XCTAssertTrue(harness.startHaptics.isEmpty)
    }

    func testDoesNotRetryStatesThatAreNotAFailedStart() async {
        for state in [NodeLifecycleState.stopped, .starting, .running, .stopping, .initializing] {
            let harness = Harness()
            harness.state = state
            await harness.makeRestarter().retryOnForeground(returnedFromBackground: true)?.value
            XCTAssertTrue(harness.startHaptics.isEmpty, "\(state)")
        }
    }

    // MARK: Retry after a start failed in the foreground

    /// Stands in for the retry's waits: each one lasts until the test ends it.
    @MainActor
    private final class ManualSleep {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var durations: [Duration] = []

        func sleep(_ duration: Duration) async throws {
            try Task.checkCancellation()
            durations.append(duration)
            await withCheckedContinuation { waiters.append($0) }
            try Task.checkCancellation()
        }

        /// Returns once the retry is in a wait.
        func waitForSleep() async {
            while waiters.isEmpty {
                await Task.yield()
            }
        }

        /// Ends the next wait, once the retry has reached it.
        func wake() async {
            await waitForSleep()
            waiters.removeFirst().resume()
        }

        /// Ends every wait, for a retry that was called off: it finds itself cancelled.
        func wakeAll() {
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    private let connectionFailure = NodeError.ConnectionFailed(message: "Failed to connect to Electrum server")
    private var failedStart: NodeLifecycleState {
        .errorStarting(cause: connectionFailure)
    }

    private let sleeper = ManualSleep()
    private var isWipeGateUp = false

    private func makeRetry() -> FailedStartRetry {
        FailedStartRetry(sleep: sleeper.sleep)
    }

    /// Reports the state to the retry as `AppScene` does on every change.
    private func report(_ state: NodeLifecycleState, to retry: FailedStartRetry, _ harness: Harness) {
        harness.state = state
        retry.nodeStateChanged(to: state, isWipeGateUp: { self.isWipeGateUp }, restarter: harness.makeRestarter())
    }

    /// Lets the delay pass and waits for the retry to end.
    private func runPending(_ retry: FailedStartRetry) async {
        await sleeper.wake()
        await retry.pending?.value
    }

    /// Waits for a retry that was called off to end.
    private func finishCalledOff(_ task: Task<Void, Never>?) async {
        XCTAssertEqual(task?.isCancelled, true)
        sleeper.wakeAll()
        await task?.value
    }

    func testRetriesOnceAfterAStartFailedOnAConnectionError() async {
        let harness = Harness()
        let retry = makeRetry()

        report(failedStart, to: retry, harness)
        await runPending(retry)
        XCTAssertEqual(harness.startHaptics, [false])
        XCTAssertEqual(sleeper.durations, [FailedStartRetry.delay])

        // The retry failed too: the same run of failures gets no second one.
        report(.starting, to: retry, harness)
        report(failedStart, to: retry, harness)
        await retry.pending?.value
        XCTAssertEqual(harness.startHaptics.count, 1)
        XCTAssertEqual(sleeper.durations.count, 1)
    }

    func testARunningNodeOrANewWalletStartsANewRunOfFailures() async {
        for state in [NodeLifecycleState.running, .initializing] {
            let harness = Harness()
            let retry = makeRetry()
            report(failedStart, to: retry, harness)
            await runPending(retry)

            report(state, to: retry, harness)
            XCTAssertNil(retry.pending)
            report(failedStart, to: retry, harness)
            await runPending(retry)

            XCTAssertEqual(harness.startHaptics.count, 2, "\(state)")
        }
    }

    func testEnteringTheBackgroundCallsOffAPendingRetryAndAllowsOneOnTheNextForeground() async {
        let harness = Harness()
        let retry = makeRetry()
        report(failedStart, to: retry, harness)
        let calledOff = retry.pending
        XCTAssertNotNil(calledOff)

        retry.appEnteredBackground()
        XCTAssertNil(retry.pending)
        await finishCalledOff(calledOff)
        XCTAssertTrue(harness.startHaptics.isEmpty)

        report(failedStart, to: retry, harness)
        await runPending(retry)
        XCTAssertEqual(harness.startHaptics.count, 1)
    }

    func testARunningNodeCallsOffAPendingRetry() async {
        let harness = Harness()
        let retry = makeRetry()
        report(failedStart, to: retry, harness)
        let calledOff = retry.pending

        report(.running, to: retry, harness)
        harness.state = failedStart
        await finishCalledOff(calledOff)

        XCTAssertNil(retry.pending)
        XCTAssertTrue(harness.startHaptics.isEmpty)
    }

    func testANewFailureReplacesThePendingRetry() async {
        let harness = Harness()
        let retry = makeRetry()
        report(failedStart, to: retry, harness)
        let first = retry.pending

        report(failedStart, to: retry, harness)
        await finishCalledOff(first)
        await runPending(retry)

        XCTAssertEqual(harness.startHaptics.count, 1)
    }

    func testDoesNotScheduleARetryWhileTheWipeGateIsUp() {
        let harness = Harness()
        let retry = makeRetry()
        isWipeGateUp = true
        report(failedStart, to: retry, harness)
        XCTAssertNil(retry.pending)
        XCTAssertTrue(harness.startHaptics.isEmpty)
    }

    func testARetryThatFindsTheWipeGateUpDoesNotRunAndKeepsTheRunItsRetry() async {
        let harness = Harness()
        let retry = makeRetry()
        report(failedStart, to: retry, harness)
        isWipeGateUp = true
        await runPending(retry)
        XCTAssertTrue(harness.startHaptics.isEmpty)

        isWipeGateUp = false
        report(failedStart, to: retry, harness)
        await runPending(retry)
        XCTAssertEqual(harness.startHaptics.count, 1)
    }

    func testRetriesAFailureWrappedByTheServiceQueue() async {
        let harness = Harness()
        let retry = makeRetry()
        report(.errorStarting(cause: Bitkit.AppError(error: connectionFailure)), to: retry, harness)
        await runPending(retry)
        XCTAssertEqual(harness.startHaptics.count, 1)
    }

    func testRetriesABuildThatCouldNotReachItsStore() async {
        let causes: [Error] = [BuildError.ReadFailed(message: ""), BuildError.KvStoreSetupFailed(message: "")]
        for cause in causes {
            let harness = Harness()
            let retry = makeRetry()
            report(.errorStarting(cause: cause), to: retry, harness)
            await runPending(retry)
            XCTAssertEqual(harness.startHaptics.count, 1, "\(cause)")
        }
    }

    func testDoesNotRetryAFailureAnotherAttemptWouldNotFix() async {
        let harness = Harness()
        let retry = makeRetry()
        let causes: [Error] = [
            StartFailure(),
            NodeError.PersistenceFailed(message: ""),
            BuildError.DangerousValue(message: ""),
            BuildError.InvalidSeedBytes(message: ""),
            Bitkit.AppError(serviceError: .wipeInProgress),
        ]
        for cause in causes {
            report(.errorStarting(cause: cause), to: retry, harness)
            XCTAssertNil(retry.pending, "\(cause)")
        }
        XCTAssertTrue(harness.startHaptics.isEmpty)

        // A failure that is not retried leaves the run its one retry.
        report(failedStart, to: retry, harness)
        await runPending(retry)
        XCTAssertEqual(harness.startHaptics.count, 1)
    }

    func testDoesNotScheduleARetryInTheBackground() {
        let harness = Harness()
        harness.appState = .background
        let retry = makeRetry()
        report(failedStart, to: retry, harness)
        XCTAssertNil(retry.pending)
        XCTAssertTrue(harness.startHaptics.isEmpty)
    }

    func testDoesNotScheduleARetryOfflineWithoutAWalletOrUnderRecovery() {
        let changes: [(Harness) -> Void] = [
            { $0.isConnected = false },
            { $0.walletExists = false },
            { $0.walletExists = nil },
            { $0.isRecoveryShown = true },
        ]
        for change in changes {
            let harness = Harness()
            change(harness)
            let retry = makeRetry()
            report(failedStart, to: retry, harness)
            XCTAssertNil(retry.pending)
            XCTAssertTrue(harness.startHaptics.isEmpty)
        }
    }

    func testAFailureWhileInactiveIsRetriedOnceTheAppIsActiveAgain() async {
        let harness = Harness()
        harness.appState = .inactive
        let retry = makeRetry()
        report(failedStart, to: retry, harness)
        XCTAssertNotNil(retry.pending)

        // The delay passes and the retry polls twice while the app stays inactive.
        await sleeper.wake()
        await sleeper.wake()
        await sleeper.waitForSleep()
        XCTAssertTrue(harness.startHaptics.isEmpty, "The retry waits while the app is inactive")

        harness.appState = .active
        await runPending(retry)
        XCTAssertEqual(harness.startHaptics.count, 1)
        XCTAssertEqual(
            sleeper.durations,
            [FailedStartRetry.delay, FailedStartRetry.inactivePollInterval, FailedStartRetry.inactivePollInterval]
        )
    }

    func testARetryThatFindsTheAppInTheBackgroundDoesNotRunAndKeepsTheRunItsRetry() async {
        let harness = Harness()
        let retry = makeRetry()
        report(failedStart, to: retry, harness)
        // The scene phase has not reported the background yet.
        harness.appState = .background
        await runPending(retry)
        XCTAssertTrue(harness.startHaptics.isEmpty)

        harness.appState = .active
        report(failedStart, to: retry, harness)
        await runPending(retry)
        XCTAssertEqual(harness.startHaptics.count, 1)
    }

    func testAScheduledRetryDoesNotRunOnceAnotherStartTookOver() async {
        for state in [NodeLifecycleState.starting, .stopped, .stopping] {
            let harness = Harness()
            let retry = makeRetry()
            report(failedStart, to: retry, harness)
            harness.state = state
            await runPending(retry)
            XCTAssertTrue(harness.startHaptics.isEmpty, "\(state)")
        }
    }

    func testOnlyErrorsFromReachingElectrumAreElectrumFailures() {
        XCTAssertTrue(NodeStartFailure.isElectrumFailure(NodeError.ConnectionFailed(message: "")))
        XCTAssertTrue(NodeStartFailure.isElectrumFailure(NodeError.FeerateEstimationUpdateFailed(message: "")))
        XCTAssertTrue(NodeStartFailure.isElectrumFailure(NodeError.FeerateEstimationUpdateTimeout(message: "")))
        XCTAssertTrue(NodeStartFailure.isElectrumFailure(Bitkit.AppError(error: NodeError.ConnectionFailed(message: ""))))

        XCTAssertFalse(NodeStartFailure.isElectrumFailure(URLError(.timedOut)), "A VSS or auth request, not Electrum")
        XCTAssertFalse(NodeStartFailure.isElectrumFailure(NodeError.AlreadyRunning(message: "")))
        XCTAssertFalse(NodeStartFailure.isElectrumFailure(NodeError.PersistenceFailed(message: "")))
        XCTAssertFalse(NodeStartFailure.isElectrumFailure(BuildError.KvStoreSetupFailed(message: "")))
        XCTAssertFalse(NodeStartFailure.isElectrumFailure(BuildError.ReadFailed(message: "")))
        XCTAssertFalse(NodeStartFailure.isElectrumFailure(Bitkit.AppError(serviceError: .nodeNotSetup)))
        XCTAssertFalse(NodeStartFailure.isElectrumFailure(StartFailure()))
    }

    func testNetworkAndStoreFailuresAreWorthOneRetryBesideElectrumFailures() {
        XCTAssertTrue(NodeStartFailure.isWorthOneRetry(NodeError.ConnectionFailed(message: "")))
        XCTAssertTrue(NodeStartFailure.isWorthOneRetry(URLError(.timedOut)))
        XCTAssertTrue(NodeStartFailure.isWorthOneRetry(BuildError.ReadFailed(message: "")))
        XCTAssertTrue(NodeStartFailure.isWorthOneRetry(BuildError.KvStoreSetupFailed(message: "")))
        XCTAssertTrue(NodeStartFailure.isWorthOneRetry(Bitkit.AppError(error: BuildError.ReadFailed(message: ""))))

        XCTAssertFalse(NodeStartFailure.isWorthOneRetry(BuildError.DangerousValue(message: "")))
        XCTAssertFalse(NodeStartFailure.isWorthOneRetry(BuildError.InvalidChannelMonitor(message: "")))
        XCTAssertFalse(NodeStartFailure.isWorthOneRetry(BuildError.NetworkMismatch(message: "")))
        XCTAssertFalse(NodeStartFailure.isWorthOneRetry(NodeError.PersistenceFailed(message: "")))
        XCTAssertFalse(NodeStartFailure.isWorthOneRetry(Bitkit.AppError(serviceError: .wipeInProgress)))
        XCTAssertFalse(NodeStartFailure.isWorthOneRetry(StartFailure()))
    }

    func testOnlyBuildErrorsAreBuildFailures() {
        XCTAssertTrue(NodeStartFailure.isBuildFailure(BuildError.ReadFailed(message: "")))
        XCTAssertTrue(NodeStartFailure.isBuildFailure(Bitkit.AppError(error: BuildError.KvStoreSetupFailed(message: ""))))
        XCTAssertFalse(NodeStartFailure.isBuildFailure(NodeError.ConnectionFailed(message: "")))
        XCTAssertFalse(NodeStartFailure.isBuildFailure(StartFailure()))
    }

    // MARK: Error haptic

    func testRestartsTriggeredByTheLifecycleDoNotPlayTheErrorHaptic() async {
        let foreground = Harness()
        await foreground.makeRestarter().retryOnForeground(returnedFromBackground: true)?.value
        XCTAssertEqual(foreground.startHaptics, [false])

        let networkRestored = Harness()
        await networkRestored.makeRestarter().restart(reason: "Network restored").value
        XCTAssertEqual(networkRestored.startHaptics, [false])
    }

    // MARK: Recovery

    func testRestartDoesNotStartTheNodeWhileTheRecoveryScreenIsShown() async {
        let harness = Harness()
        harness.isRecoveryShown = true
        await harness.makeRestarter().restart(reason: "Network restored").value
        XCTAssertTrue(harness.startHaptics.isEmpty)
        XCTAssertEqual(harness.stopCalls, 0)
    }

    func testStopsANodeThatStartedWhileRecoveryOpened() async {
        let harness = Harness()
        harness.duringStart = {
            harness.state = .running
            harness.isRecoveryShown = true
        }
        await harness.makeRestarter().retryOnForeground(returnedFromBackground: true)?.value
        XCTAssertEqual(harness.stopCalls, 1)
    }

    func testLeavesTheNodeAloneWhenRecoveryOpenedButTheStartFailed() async {
        let harness = Harness()
        harness.duringStart = { harness.isRecoveryShown = true }
        await harness.makeRestarter().restart(reason: "Network restored").value
        XCTAssertEqual(harness.stopCalls, 0)
    }

    func testLeavesARunningNodeAloneOutsideRecovery() async {
        let harness = Harness()
        harness.duringStart = { harness.state = .running }
        await harness.makeRestarter().restart(reason: "Network restored").value
        XCTAssertEqual(harness.stopCalls, 0)
    }

    func testAFailedStopDoesNotEndTheRestartWithAnError() async {
        let harness = Harness()
        harness.stopError = StartFailure()
        harness.duringStart = {
            harness.state = .running
            harness.isRecoveryShown = true
        }
        await harness.makeRestarter().restart(reason: "Network restored").value
        XCTAssertEqual(harness.stopCalls, 1)
    }

    // MARK: Scene phases

    func testOnlyAnActivePhaseAfterTheBackgroundIsAReturnFromTheBackground() {
        var tracker = ForegroundReturnTracker()
        XCTAssertFalse(tracker.scenePhaseChanged(to: .active))
        XCTAssertFalse(tracker.scenePhaseChanged(to: .inactive))
        XCTAssertFalse(tracker.scenePhaseChanged(to: .active), "an inactive blip is not a return")
        XCTAssertFalse(tracker.scenePhaseChanged(to: .inactive))
        XCTAssertFalse(tracker.scenePhaseChanged(to: .background))
        XCTAssertFalse(tracker.scenePhaseChanged(to: .inactive))
        XCTAssertTrue(tracker.scenePhaseChanged(to: .active))
        XCTAssertFalse(tracker.scenePhaseChanged(to: .active), "the return counts once")
    }
}
