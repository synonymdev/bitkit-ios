import Foundation
import os

/// A push from the Pubky Dispatch push relay (pubky-dispatch-push-relay), which Paykit's push registration asked for.
/// It tells only that the Dispatch holds something new for this app: the feed's next receive reads what.
///
/// The relay sends iOS a content-free alert by default (`apns-push-type: alert`, `apns-collapse-id:
/// pubky-dispatch-wake`, `mutable-content: 1`, generic title and body), or, as an opt-in, a silent background push
/// (`{"aps":{"content-available":1}}`). Either way it carries `aps` alone, never one of Bitkit's own keys.
enum PaykitWakePush {
    static let collapseId = "pubky-dispatch-wake"

    /// `identifier` is the notification request's, which APNs sets to the collapse ID; nil where iOS gives none, as for
    /// a background push.
    static func isWake(identifier: String?, userInfo: [AnyHashable: Any]) -> Bool {
        if identifier == collapseId {
            return true
        }
        guard userInfo.keys.allSatisfy({ $0 as? String == "aps" }), let aps = userInfo["aps"] as? [String: Any],
              WakePush.json(from: userInfo) == nil
        else { return false }
        return aps["content-available"] as? Int == 1 || aps["mutable-content"] as? Int == 1
    }

    /// A push the open app got: a Paykit wake has the feed read now and returns true. A local notification never is one.
    static func routeInApp(identifier: String?, userInfo: [AnyHashable: Any], isRemote: Bool, nudge: PaykitFeedNudge = .shared) -> Bool {
        guard isRemote, isWake(identifier: identifier, userInfo: userInfo) else { return false }
        nudge.nudge()
        return true
    }
}

/// Cuts the feed's wait short for its next receive, when a Paykit wake push arrives while the app is open. A nudge
/// while no wait runs ends the next one at once; each receive clears it, as that receive reads what the push announced.
final class PaykitFeedNudge: Sendable {
    static let shared = PaykitFeedNudge(wakeFeed: { PaykitWalletService.wakeFeed() })

    private struct State {
        var isPending = false
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Ends the feed's wait for new events too, so the push's read doesn't wait out its 60 seconds.
    private let wakeFeed: @Sendable () -> Void

    init(wakeFeed: @escaping @Sendable () -> Void = {}) {
        self.wakeFeed = wakeFeed
    }

    func nudge() {
        wakeFeed()
        let waiters = state.withLock { state in
            defer { state.waiters = [:] }
            state.isPending = state.waiters.isEmpty
            return Array(state.waiters.values)
        }
        waiters.forEach { $0.resume() }
    }

    /// Called as a receive starts.
    func clear() {
        state.withLock { $0.isPending = false }
    }

    /// Returns after `duration`, or at once on a nudge, whichever comes first. Throws on cancellation, as a sleep does.
    func wait(
        upTo duration: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await sleep(duration) }
            group.addTask { await self.nudged() }
            try await group.next()
            group.cancelAll()
        }
        // A nudge that won the race against a cancelled wait still ends it as a cancelled sleep does.
        try Task.checkCancellation()
    }

    private func nudged() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state in
                    if Task.isCancelled {
                        return true
                    }
                    if state.isPending {
                        state.isPending = false
                        return true
                    }
                    state.waiters[id] = continuation
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
        }
    }
}
