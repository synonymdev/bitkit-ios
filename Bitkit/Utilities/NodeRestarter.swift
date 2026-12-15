import LDKNode
import SwiftUI

/// Tells a return from the background apart from a brief `.inactive` phase (Control Center, notification shade,
/// Face ID prompt) that never left the foreground.
struct ForegroundReturnTracker {
    private var wasInBackground = false

    /// Records the phase and returns true when it is an `.active` phase that follows a `.background` one.
    mutating func scenePhaseChanged(to phase: ScenePhase) -> Bool {
        switch phase {
        case .background:
            wasInBackground = true
            return false
        case .active:
            defer { wasInBackground = false }
            return wasInBackground
        default:
            return false
        }
    }
}

/// Tells a start that could not reach its servers apart from one that failed on the wallet's own state, which another
/// attempt would not fix.
enum NodeStartFailure {
    /// True for the errors `Node.start()` returns when Electrum cannot be reached or its fee request fails.
    static func isElectrumFailure(_ error: Error) -> Bool {
        let underlying = (error as? AppError)?.underlyingError ?? error
        if let nodeError = underlying as? NodeError {
            switch nodeError {
            case .ConnectionFailed, .FeerateEstimationUpdateFailed, .FeerateEstimationUpdateTimeout:
                return true
            default:
                return false
            }
        }
        return false
    }

    /// True when ldk-node could not build the node, which happens before it connects to Electrum.
    static func isBuildFailure(_ error: Error) -> Bool {
        ((error as? AppError)?.underlyingError ?? error) is BuildError
    }

    /// True for an Electrum failure, a request that failed on the network, and a build that could not set up or read
    /// its store. The store is VSS, so a build resumed on dead sockets after the app was suspended fails this way;
    /// ldk-node reports unreadable data the same way, which one more attempt leaves as it is.
    static func isWorthOneRetry(_ error: Error) -> Bool {
        if isElectrumFailure(error) {
            return true
        }
        let underlying = (error as? AppError)?.underlyingError ?? error
        if underlying is URLError {
            return true
        }
        if let buildError = underlying as? BuildError {
            switch buildError {
            case .KvStoreSetupFailed, .ReadFailed:
                return true
            default:
                return false
            }
        }
        return false
    }
}

/// Retries a failed start once per run of failures while the app stays in the foreground, which no return from the
/// background or network change would otherwise do. The retry never runs in the background, where the return to the
/// foreground retries instead.
@MainActor
final class FailedStartRetry {
    static let delay: Duration = .seconds(5)
    static let inactivePollInterval: Duration = .milliseconds(500)

    private let sleep: (Duration) async throws -> Void
    private var isSpent = false
    /// The retry waiting for its delay or running its start.
    private(set) var pending: Task<Void, Never>?

    /// `sleep` waits out the delay and the polls of an inactive app; tests pass their own.
    init(sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    /// Schedules the retry when the node entered the error-starting state on a failure worth one. A node that runs, or
    /// a wallet being created or restored, starts a new run of failures.
    func nodeStateChanged(to state: NodeLifecycleState, isWipeGateUp: @escaping () -> Bool, restarter: NodeRestarter) {
        switch state {
        case .running, .initializing:
            reset()
        case let .errorStarting(cause):
            guard !isWipeGateUp(), !isSpent, NodeStartFailure.isWorthOneRetry(cause),
                  restarter.appState() != .background, restarter.hasRetryableFailedStart
            else {
                return
            }
            Logger.info("Start failed, retrying once in \(Self.delay)", context: "FailedStartRetry")
            pending?.cancel()
            pending = Task { [weak self] in
                await self?.retry(with: restarter, isWipeGateUp: isWipeGateUp)
            }
        default:
            break
        }
    }

    /// Calls off a retry that has not started and lets the next foreground session retry again.
    func appEnteredBackground() {
        reset()
    }

    private func reset() {
        pending?.cancel()
        pending = nil
        isSpent = false
    }

    private func retry(with restarter: NodeRestarter, isWipeGateUp: () -> Bool) async {
        do {
            try await sleep(Self.delay)
            // Control Center, a Face ID prompt or an alert: wait for the app to be active again or to leave.
            while restarter.appState() == .inactive {
                try await sleep(Self.inactivePollInterval)
            }
        } catch {
            return
        }
        guard !Task.isCancelled, !isSpent, !isWipeGateUp(), restarter.appState() == .active, restarter.hasRetryableFailedStart else {
            Logger.info("Skipping the retry of the failed start", context: "FailedStartRetry")
            return
        }
        // Spent only now, so a retry that was called off leaves the run its one retry.
        isSpent = true
        await restarter.restart(reason: "Start failed").value
    }
}

/// Restarts a node that failed to start on behalf of the app lifecycle, without leaving it running under recovery mode.
@MainActor
struct NodeRestarter {
    var nodeState: () -> NodeLifecycleState
    var isConnected: () -> Bool
    var walletExists: () -> Bool?
    var isRecoveryShown: () -> Bool
    var appState: () -> UIApplication.State
    /// Starts the wallet; the flag says whether a failed start plays the error haptic.
    var start: (_ playsErrorHaptic: Bool) async -> Void
    var stop: () async throws -> Void

    /// A wallet exists, the network is connected, the node is in the error-starting state and Recovery is not shown.
    var hasRetryableFailedStart: Bool {
        guard isConnected(), walletExists() == true, !isRecoveryShown(), case .errorStarting = nodeState() else {
            return false
        }
        return true
    }

    /// Schedules a restart when the app returned from the background while a wallet exists, the network is connected,
    /// the node is in the error-starting state and the Recovery screen is not shown.
    @discardableResult
    func retryOnForeground(returnedFromBackground: Bool) -> Task<Void, Never>? {
        guard returnedFromBackground, hasRetryableFailedStart else {
            return nil
        }
        return restart(reason: "App returned to foreground")
    }

    /// Starts the wallet unless Recovery is shown. A start the user did not trigger is silent on failure, and a node it
    /// started while Recovery opened is stopped once the start completes.
    @discardableResult
    func restart(reason: String) -> Task<Void, Never> {
        Task {
            // Checked when the task runs, because the Recovery quick action can be handled after the caller decided to restart.
            guard !isRecoveryShown() else {
                Logger.info("\(reason), skipping wallet start in recovery mode", context: "NodeRestarter")
                return
            }
            Logger.info("\(reason), retrying wallet start...", context: "NodeRestarter")
            await start(false)

            // Recovery can open while the start is in flight; stop the node this restart started instead of leaving it running.
            if isRecoveryShown(), nodeState() == .running {
                Logger.info("\(reason), stopping the node started while recovery mode opened", context: "NodeRestarter")
                do {
                    try await stop()
                } catch {
                    Logger.warn("Failed to stop the node under recovery mode: \(error)", context: "NodeRestarter")
                }
            }
        }
    }
}
