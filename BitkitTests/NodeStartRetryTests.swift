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
        var isAppActive = true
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
                isAppActive: { self.isAppActive },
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

    // MARK: Retry after a start failed while active

    private let connectionFailure = NodeError.ConnectionFailed(message: "Failed to connect to Electrum server")

    func testRetriesOnceAfterAStartFailedOnAConnectionErrorWhileActive() async {
        let harness = Harness()
        var budget = StartRetryBudget()
        let restarter = harness.makeRestarter()

        await restarter.retryAfterFailedStart(cause: connectionFailure, budget: &budget, delay: .zero)?.value
        XCTAssertEqual(harness.startHaptics, [false])

        // The retry failed too: the same run of failures gets no second one.
        let second = restarter.retryAfterFailedStart(cause: connectionFailure, budget: &budget, delay: .zero)
        await second?.value
        XCTAssertNil(second)
        XCTAssertEqual(harness.startHaptics.count, 1)
    }

    func testRetriesAgainOnceTheBudgetIsReset() async {
        let harness = Harness()
        var budget = StartRetryBudget()
        let restarter = harness.makeRestarter()
        await restarter.retryAfterFailedStart(cause: connectionFailure, budget: &budget, delay: .zero)?.value

        budget.reset()
        await restarter.retryAfterFailedStart(cause: connectionFailure, budget: &budget, delay: .zero)?.value

        XCTAssertEqual(harness.startHaptics.count, 2)
    }

    func testRetriesAFailureWrappedByTheServiceQueue() async {
        let harness = Harness()
        var budget = StartRetryBudget()
        let wrapped = Bitkit.AppError(error: connectionFailure)
        await harness.makeRestarter().retryAfterFailedStart(cause: wrapped, budget: &budget, delay: .zero)?.value
        XCTAssertEqual(harness.startHaptics.count, 1)
    }

    func testDoesNotRetryAFailureThatIsNotAConnectionError() async {
        let harness = Harness()
        var budget = StartRetryBudget()
        let causes: [Error] = [
            StartFailure(),
            NodeError.PersistenceFailed(message: ""),
            BuildError.ReadFailed(message: ""),
            Bitkit.AppError(serviceError: .wipeInProgress),
        ]
        for cause in causes {
            let task = harness.makeRestarter().retryAfterFailedStart(cause: cause, budget: &budget, delay: .zero)
            await task?.value
            XCTAssertNil(task, "\(cause)")
        }
        XCTAssertTrue(harness.startHaptics.isEmpty)
        XCTAssertTrue(budget.take(), "A failure that is not retried leaves the budget unspent")
    }

    func testDoesNotScheduleARetryWhileTheAppIsNotActive() async {
        let harness = Harness()
        harness.isAppActive = false
        var budget = StartRetryBudget()
        let task = harness.makeRestarter().retryAfterFailedStart(cause: connectionFailure, budget: &budget, delay: .zero)
        await task?.value
        XCTAssertNil(task)
        XCTAssertTrue(harness.startHaptics.isEmpty)
        XCTAssertTrue(budget.take(), "The return to the foreground still has its retry")
    }

    func testDoesNotScheduleARetryOfflineWithoutAWalletOrUnderRecovery() async {
        let changes: [(Harness) -> Void] = [
            { $0.isConnected = false },
            { $0.walletExists = false },
            { $0.walletExists = nil },
            { $0.isRecoveryShown = true },
            { $0.state = .starting },
        ]
        for change in changes {
            let harness = Harness()
            change(harness)
            var budget = StartRetryBudget()
            let task = harness.makeRestarter().retryAfterFailedStart(cause: connectionFailure, budget: &budget, delay: .zero)
            await task?.value
            XCTAssertNil(task)
            XCTAssertTrue(harness.startHaptics.isEmpty)
        }
    }

    func testAScheduledRetryDoesNotRunOnceTheAppLeftTheForeground() async {
        let harness = Harness()
        var budget = StartRetryBudget()
        let task = harness.makeRestarter().retryAfterFailedStart(cause: connectionFailure, budget: &budget, delay: .milliseconds(50))
        harness.isAppActive = false
        await task?.value
        XCTAssertNotNil(task)
        XCTAssertTrue(harness.startHaptics.isEmpty)
    }

    func testAScheduledRetryDoesNotRunOnceAnotherStartTookOver() async {
        for state in [NodeLifecycleState.starting, .running, .stopped] {
            let harness = Harness()
            var budget = StartRetryBudget()
            let task = harness.makeRestarter().retryAfterFailedStart(cause: connectionFailure, budget: &budget, delay: .milliseconds(50))
            harness.state = state
            await task?.value
            XCTAssertTrue(harness.startHaptics.isEmpty, "\(state)")
        }
    }

    func testACancelledRetryDoesNotRun() async {
        let harness = Harness()
        var budget = StartRetryBudget()
        let task = harness.makeRestarter().retryAfterFailedStart(cause: connectionFailure, budget: &budget, delay: .seconds(30))
        task?.cancel()
        await task?.value
        XCTAssertTrue(harness.startHaptics.isEmpty)
    }

    func testOnlyErrorsFromReachingTheNodesServersAreConnectionFailures() {
        XCTAssertTrue(NodeStartFailure.isConnectionFailure(NodeError.ConnectionFailed(message: "")))
        XCTAssertTrue(NodeStartFailure.isConnectionFailure(NodeError.FeerateEstimationUpdateFailed(message: "")))
        XCTAssertTrue(NodeStartFailure.isConnectionFailure(NodeError.FeerateEstimationUpdateTimeout(message: "")))
        XCTAssertTrue(NodeStartFailure.isConnectionFailure(Bitkit.AppError(error: NodeError.ConnectionFailed(message: ""))))
        XCTAssertTrue(NodeStartFailure.isConnectionFailure(URLError(.timedOut)))

        XCTAssertFalse(NodeStartFailure.isConnectionFailure(NodeError.AlreadyRunning(message: "")))
        XCTAssertFalse(NodeStartFailure.isConnectionFailure(NodeError.PersistenceFailed(message: "")))
        XCTAssertFalse(NodeStartFailure.isConnectionFailure(BuildError.KvStoreSetupFailed(message: "")))
        XCTAssertFalse(NodeStartFailure.isConnectionFailure(BuildError.DangerousValue(message: "")))
        XCTAssertFalse(NodeStartFailure.isConnectionFailure(Bitkit.AppError(serviceError: .nodeNotSetup)))
        XCTAssertFalse(NodeStartFailure.isConnectionFailure(StartFailure()))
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
