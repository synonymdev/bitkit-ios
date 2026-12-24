import Foundation

/// Has the payment method look up its attempts still open, so that it learns how they ended without Paykit: at once when something
/// may have ended one, and else after pauses that grow. That asks only what made the payment, so it doesn't hold the wallet.
final class PaykitAttemptLookups: @unchecked Sendable {
    static let shared = PaykitAttemptLookups()

    static let firstPause: Duration = .seconds(5)
    static let longestPause: Duration = .seconds(60)

    private let sleep: @Sendable (Duration) async throws -> Void
    private let lock = NSLock()
    private var waking: AsyncStream<Void>.Continuation?
    private var mayHaveEnded = false

    init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sleep = sleep
    }

    /// An attempt began, or something happened that may have ended one, such as a payment of the node or a transaction.
    func attemptMayHaveChanged() {
        lock.withLock {
            mayHaveEnded = true
            return waking
        }?.yield()
    }

    /// Runs until the task is cancelled. `open` answers with the IDs of the attempts still open.
    func run(open: () -> [String], lookUp: (String) async -> Void) async {
        let (wakes, waking) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock { self.waking = waking }
        attemptMayHaveChanged()
        var timer: Task<Void, Never>?
        defer {
            timer?.cancel()
            lock.withLock { self.waking = nil }
        }
        var pause = Self.firstPause
        for await _ in wakes {
            timer?.cancel()
            let isNew = lock.withLock {
                defer { mayHaveEnded = false }
                return mayHaveEnded
            }
            let attempts = open()
            for attempt in attempts {
                await lookUp(attempt)
                guard !Task.isCancelled else { return }
            }
            guard !attempts.isEmpty else { continue }
            pause = isNew ? Self.firstPause : min(pause * 2, Self.longestPause)
            timer = Task { [sleep, pause] in
                guard await (try? sleep(pause)) != nil, !Task.isCancelled else { return }
                waking.yield()
            }
        }
    }
}
