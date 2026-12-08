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
    static func isConnectionFailure(_ error: Error) -> Bool {
        let underlying = (error as? AppError)?.underlyingError ?? error
        if let nodeError = underlying as? NodeError {
            switch nodeError {
            case .ConnectionFailed, .FeerateEstimationUpdateFailed, .FeerateEstimationUpdateTimeout:
                return true
            default:
                return false
            }
        }
        return underlying is URLError
    }
}

/// Allows one automatic retry per run of failed starts in the foreground, so a start that keeps failing does not loop.
struct StartRetryBudget {
    private var isSpent = false

    /// True the first time it is asked since the last reset.
    mutating func take() -> Bool {
        guard !isSpent else { return false }
        isSpent = true
        return true
    }

    mutating func reset() {
        isSpent = false
    }
}

/// Restarts a node that failed to start on behalf of the app lifecycle, without leaving it running under recovery mode.
@MainActor
struct NodeRestarter {
    var nodeState: () -> NodeLifecycleState
    var isConnected: () -> Bool
    var walletExists: () -> Bool?
    var isRecoveryShown: () -> Bool
    var isAppActive: () -> Bool
    /// Starts the wallet; the flag says whether a failed start plays the error haptic.
    var start: (_ playsErrorHaptic: Bool) async -> Void
    var stop: () async throws -> Void

    nonisolated static let failedStartRetryDelay: Duration = .seconds(5)

    /// A wallet exists, the network is connected, the node is in the error-starting state and Recovery is not shown.
    private var hasRetryableFailedStart: Bool {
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

    /// Schedules one restart after a start failed on a connection error while the app is active, which no return from the
    /// background or network change would otherwise retry. The restart runs only if the app is still active and the start
    /// is still failed once the delay has passed; it never runs in the background.
    @discardableResult
    func retryAfterFailedStart(
        cause: Error,
        budget: inout StartRetryBudget,
        delay: Duration = NodeRestarter.failedStartRetryDelay
    ) -> Task<Void, Never>? {
        guard isAppActive(), hasRetryableFailedStart, NodeStartFailure.isConnectionFailure(cause), budget.take() else {
            return nil
        }
        Logger.info("Start failed on a connection error, retrying once in \(delay)", context: "NodeRestarter")
        return Task {
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard isAppActive(), hasRetryableFailedStart else {
                Logger.info("Skipping the retry of the failed start", context: "NodeRestarter")
                return
            }
            await restart(reason: "Start failed on a connection error").value
        }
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
