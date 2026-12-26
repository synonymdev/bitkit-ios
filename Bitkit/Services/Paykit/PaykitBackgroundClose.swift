import SwiftUI

/// Closes the Paykit wallet while the app is in the background, and opens it again on the way back to the front.
///
/// The open wallet locks its store, which is in the folder that the app shares with its extensions, and iOS ends an app that
/// it suspends with such a lock. What runs in the wallet, such as a payment, may end first, unless it takes too long.
@MainActor
final class PaykitBackgroundClose {
    static let shared = PaykitBackgroundClose(calls: .live)

    struct Calls {
        /// Whether Paykit is on.
        var isEnabled: () -> Bool
        /// Returns once nothing runs in the wallet that the close would cut short.
        var workEnded: () async -> Void
        /// Sends what waits, as a payment or an answer ends before the contact has its message.
        var sendWaiting: () async -> Void
        /// Waits for the end of a payment just made that the network confirms within seconds. False when there is none.
        var recentPaymentEnded: () async -> Bool
        /// Whether the open wallet can't use its store anymore, as iOS ended the background time.
        var isStoreLost: () -> Bool
        var close: () async -> Void
        var open: () async -> Void

        static let live = Calls(
            isEnabled: { PaykitFeatureFlags.isUIEnabled },
            workEnded: { await PaykitWalletService.shared.workEnded() },
            sendWaiting: { await PaykitWalletService.shared.sendBeforeClose() },
            recentPaymentEnded: { await PaykitWalletService.shared.recentPaymentEnded() },
            isStoreLost: { PaykitWalletService.isStoreLost },
            close: { await PaykitWalletService.shared.closeForBackground() },
            open: { await PaykitWalletService.shared.openAfterBackground() }
        )
    }

    private let calls: Calls
    /// How long the close waits for what runs. iOS gives about 30 seconds, and the close needs some of them.
    private let limit: Duration
    private var isInBackground = false
    private var step: Task<Void, Never>?

    init(calls: Calls, limit: Duration = .seconds(20)) {
        self.calls = calls
        self.limit = limit
    }

    /// Nil when nothing is to do. `.inactive` alone is no way to the background: alerts and the app switcher put the app there.
    @discardableResult
    func sceneChanged(to phase: ScenePhase) -> Task<Void, Never>? {
        let isInBackground = phase == .background
        // While Paykit is off no wallet holds a store. A return counts all the same, as something may wait for it.
        guard isInBackground != self.isInBackground, !isInBackground || calls.isEnabled() else { return nil }
        self.isInBackground = isInBackground
        let earlier = step
        // Ends a close's wait for what runs. A close that began goes on, and the opening comes after it.
        earlier?.cancel()
        let next = isInBackground ? close(after: earlier) : open(after: earlier)
        step = next
        return next
    }

    private func close(after earlier: Task<Void, Never>?) -> Task<Void, Never> {
        let backgroundTime = BackgroundTime(name: "paykit close")
        return Task { [calls, limit] in
            defer { backgroundTime.end() }
            await earlier?.value
            _ = await withDeadline(limit) {
                await calls.workEnded()
                await calls.sendWaiting()
                if await calls.recentPaymentEnded() {
                    await calls.sendWaiting()
                }
            }
            // Back in front, the wallet stays open.
            guard !Task.isCancelled else { return }
            await calls.close()
        }
    }

    private func open(after earlier: Task<Void, Never>?) -> Task<Void, Never> {
        Task { [calls] in
            await earlier?.value
            guard !Task.isCancelled else { return }
            // Asked only now, as iOS can take the store until the app is back.
            if calls.isStoreLost() {
                await calls.close()
            }
            await calls.open()
        }
    }
}
