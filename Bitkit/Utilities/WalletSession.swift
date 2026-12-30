import Foundation

/// One wallet's stay on this device, from its creation or restore until its wipe. Work bound to it carries it as a task
/// local, which the tasks it starts inherit, so whatever it calls can tell which wallet it belongs to.
final class WalletSession: @unchecked Sendable {
    /// The session the calling work is bound to; nil for work bound to none, such as the wipe itself.
    @TaskLocal static var ofCaller: WalletSession?

    /// Whether the calling work belongs to a wiped wallet, for a write that then has nothing left to update.
    static var isCallerEnded: Bool {
        ofCaller?.isEnded ?? false
    }

    /// Fails when the calling work belongs to a wiped wallet, for a check right before a write or a payment.
    static func requireCallerActive() throws {
        guard !isCallerEnded else { throw WalletSessionEnded() }
    }

    let id: Int
    private let lock = NSLock()
    private var ended = false
    private var running: [UUID: () -> Void] = [:]

    init(id: Int) {
        self.id = id
    }

    var isEnded: Bool {
        lock.withLock { ended }
    }

    var hasRunningWork: Bool {
        lock.withLock { !running.isEmpty }
    }

    /// Counts work as running until `untrack`; nil when the session ended, so the work must not start. `onEnd` signals the
    /// work to stop.
    fileprivate func track(onEnd: @escaping () -> Void = {}) -> UUID? {
        lock.withLock {
            guard !ended else { return nil }
            let token = UUID()
            running[token] = onEnd
            return token
        }
    }

    fileprivate func untrack(_ token: UUID) {
        lock.withLock { running[token] = nil }
    }

    /// Returns the signals for the running work, for the caller to send once it holds no lock.
    fileprivate func end() -> [() -> Void] {
        lock.withLock {
            ended = true
            return Array(running.values)
        }
    }
}

/// Fails work of a wallet that was wiped, before it reaches the wallet opened after it.
struct WalletSessionEnded: LocalizedError {
    var errorDescription: String? {
        "The wallet this belongs to was wiped"
    }
}

/// Binds work to the wallet it was started for. A wipe ends the session at once, and the next wallet is created or restored
/// only once that session's work is over, so neither can meet the other. The wipe itself never waits for that work.
final class WalletSessions: @unchecked Sendable {
    static let shared = WalletSessions()

    private let lock = NSLock()
    private var session = WalletSession(id: 1)
    private var ended: [WalletSession] = []
    private var latestOpening = 0

    var current: WalletSession {
        lock.withLock { session }
    }

    /// Runs `operation` bound to the wallet its caller belongs to, else to the current one. Fails with `WalletSessionEnded`
    /// when that wallet is wiped already.
    func bound<T>(isolation: isolated (any Actor)? = #isolation, _ operation: () async throws -> T) async throws -> T {
        try await within(WalletSession.ofCaller ?? current, operation)
    }

    /// Like `bound`, for work that belongs to `session`.
    func within<T>(
        _ session: WalletSession, isolation: isolated (any Actor)? = #isolation, _ operation: () async throws -> T
    ) async throws -> T {
        guard let token = session.track() else { throw WalletSessionEnded() }
        defer { session.untrack(token) }
        return try await WalletSession.$ofCaller.withValue(session) { try await operation() }
    }

    /// Like `bound`, for work that also waits for the user, such as a payment behind a PIN. A wipe takes that prompt away
    /// unanswered, so the next wallet does not wait for this work, only for the `bound` steps inside it.
    func carried<T>(isolation: isolated (any Actor)? = #isolation, _ operation: () async throws -> T) async throws -> T {
        let session = WalletSession.ofCaller ?? current
        guard !session.isEnded else { throw WalletSessionEnded() }
        return try await WalletSession.$ofCaller.withValue(session) { try await operation() }
    }

    /// Like `carried`, for a tap that starts a task: the task inherits the wallet, and stops at its next step once that is wiped.
    @discardableResult
    func carrying<T>(_ start: () throws -> T) rethrows -> T {
        try WalletSession.$ofCaller.withValue(WalletSession.ofCaller ?? current, operation: start)
    }

    /// Starts a task bound to the wallet its caller belongs to, else to the current one. A wipe cancels it.
    @discardableResult
    func launch(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let session = WalletSession.ofCaller ?? current
        let started = StartedTask()
        guard let token = session.track(onEnd: { started.cancel() }) else { return Task {} }
        let task = Task {
            defer { session.untrack(token) }
            await WalletSession.$ofCaller.withValue(session) { await operation() }
        }
        started.set(task)
        return task
    }

    /// Ends the current session and signals its work to stop, without waiting for it.
    func end() {
        let (id, signals) = lock.withLock {
            if !ended.contains(where: { $0 === session }) {
                ended.append(session)
            }
            return (session.id, session.end())
        }
        signals.forEach { $0() }
        Logger.info("Ended wallet session \(id)", context: "WalletSessions")
    }

    /// Waits until no work of an ended session runs, then opens a session for the next wallet. A create or restore asked for
    /// meanwhile replaces this one, which then fails with `CancellationError`, so only one wallet is ever opened.
    func openOnceOver() async throws {
        let opening = lock.withLock {
            latestOpening += 1
            return latestOpening
        }
        while try !openIfOver(opening) {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Checks and opens in one step, so a wipe or a later create or restore cannot come between the two.
    private func openIfOver(_ opening: Int) throws -> Bool {
        try lock.withLock {
            guard opening == latestOpening else { throw CancellationError() }
            guard !ended.contains(where: \.hasRunningWork) else { return false }
            openLocked()
            return true
        }
    }

    /// Opens a session for the wallet that exists from now on; keeps the current one when it was never ended.
    func open() {
        lock.withLock { openLocked() }
    }

    private func openLocked() {
        guard session.isEnded else { return }
        ended.removeAll { !$0.hasRunningWork }
        session = WalletSession(id: session.id + 1)
    }

    /// A task a wipe can cancel from the moment it is tracked, also before `set` stored it.
    private final class StartedTask: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var isCancelled = false

        func set(_ task: Task<Void, Never>) {
            let cancelNow = lock.withLock {
                self.task = task
                return isCancelled
            }
            if cancelNow {
                task.cancel()
            }
        }

        func cancel() {
            let task = lock.withLock {
                isCancelled = true
                return self.task
            }
            task?.cancel()
        }
    }
}
