import Foundation

/// Ends Paykit's wait for the user's own Dispatch on a payment or Allowance call that they wait for (Paykit host guide,
/// `stopWaitingForDispatch`), or that something else they wait for comes after. The call's own answer says how it ended.
struct PaykitDispatchWait: Sendable {
    /// Whether the screen that waits for the call is still there.
    @TaskLocal static var isShown: @MainActor @Sendable () -> Bool = { true }

    /// Called as Paykit is told to pay, from which the pauses of the payment that the user waits for count anew.
    @TaskLocal static var handsOver: @Sendable () -> Void = {}

    /// Pauses for a second.
    var pause: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }

    /// Calls `stop` after each pause from the fifth on, until cancelled or the screen is gone. Paykit drops a stop while the
    /// app's own `pay` runs, so the pauses are counted anew once that returned.
    func run(
        pays: @Sendable () -> (isRunning: Bool, changes: Int) = { (false, 0) },
        stop: @Sendable () async -> Void
    ) async {
        let isShown = Self.isShown
        var pauses = 0
        var seen = pays().changes
        while true {
            do { try await pause() } catch { return }
            guard await isShown(), !Task.isCancelled else { return }
            let (isRunning, changes) = pays()
            pauses = isRunning || changes != seen ? 0 : pauses + 1
            seen = changes
            if pauses >= 5 {
                await stop()
            }
        }
    }
}
