import Foundation

/// Runs start, shutdown and wipe one at a time, in call order. Shutdown and wipe end the current start's attempt when
/// called, so a start they overtake writes nothing more and shuts down whatever it opened.
actor PaykitWalletLifecycle<Wallet: Sendable> {
    struct Operations: Sendable {
        /// Opens the wallet, or returns nil when there is nothing to open; its keychain and file writes go through the attempt.
        var open: @Sendable (PaykitOpenAttempt) async throws -> Wallet?
        var close: @Sendable (Wallet) async -> Void
        /// Runs while the wallet is open; the attempt it opened in ends once a shutdown or wipe begins.
        var feed: @Sendable (Wallet, PaykitOpenAttempt) async -> Void
        var removeStore: @Sendable () throws -> Void
        /// Called once a start's wallet is open and current.
        var opened: @Sendable () -> Void = {}
        /// Ends a wait the feed is in at a close, so the close never waits it out.
        var endFeedWait: @Sendable () -> Void = {}
        /// Called at a close once the closed wallet's feed, if any, ended.
        var feedEnded: @Sendable () -> Void = {}
        /// Awaited at a close after the feed: work the wallet started outside its feed, such as a payment's outcome, ends
        /// before the close does, so none of it writes after a wipe.
        var drain: @Sendable () async -> Void = {}
    }

    private enum Step {
        case open(PaykitOpenAttempt), close(Teardown?), wipe, run(Run)
    }

    typealias Teardown = @Sendable (Wallet) async -> Void
    /// Gets the open wallet, nil while it is closed, and the attempt it runs in: the open wallet's, else the next start's.
    /// The attempt is nil when a shutdown or wipe was called meanwhile; both are read in one step, with no gap between.
    typealias Run = @Sendable (_ wallet: Wallet?, _ attempt: PaykitOpenAttempt?) async -> Void

    private let operations: Operations
    private(set) var wallet: Wallet?
    /// The attempt `wallet` opened in, which a shutdown or wipe ends; the next start's may already be a new one.
    private var walletAttempt: PaykitOpenAttempt?
    private var feedTask: Task<Void, Never>?
    private var attempt: PaykitOpenAttempt?
    private var tail: Task<Void, Never>?
    private var closes = 0

    init(operations: Operations) {
        self.operations = operations
    }

    func start() async {
        try? await run(.open(currentAttempt()))
    }

    /// Starts within `attempt` only, so a start for an attempt shutdown or wipe ended opens nothing.
    func start(in attempt: PaykitOpenAttempt) async {
        try? await run(.open(attempt))
    }

    /// The open wallet with the attempt it opened in, so a caller can tell when a shutdown or wipe ended it.
    func openWallet() -> (Wallet, PaykitOpenAttempt)? {
        guard let wallet, let walletAttempt else { return nil }
        return (wallet, walletAttempt)
    }

    /// The attempt the next start runs in, until shutdown or wipe ends it.
    func currentAttempt() -> PaykitOpenAttempt {
        let current = attempt ?? PaykitOpenAttempt()
        attempt = current
        return current
    }

    /// Ends the feed and releases the store's writer, so another handle can open it. The attempt ends first, so a start
    /// still under way opens nothing; `teardown` then makes its last calls on the open wallet before it closes. Shutdowns
    /// run one at a time, so only the first finds the wallet open and an overlapping one waits for it.
    func shutdown(teardown: Teardown? = nil) async {
        endAttempt()
        closes += 1
        try? await run(.close(teardown))
    }

    /// Shuts down, then deletes the store once nothing uses it; throws when the store could not be deleted.
    func wipe() async throws {
        endAttempt()
        closes += 1
        try await run(.wipe)
    }

    /// Runs `body` in turn with start, shutdown and wipe while no wallet is open, so each waits for it rather than finding
    /// the store in use or deleting it under `body`. Nil when the wallet is open or the attempt ended; a shutdown or wipe
    /// ends `body`'s attempt at once, so it can stop early.
    func whileClosed<T: Sendable>(_ body: @escaping @Sendable (PaykitOpenAttempt) async -> T?) async -> T? {
        let attempt = currentAttempt()
        let previous = tail
        let task = Task { () -> T? in
            await previous?.value
            guard attempt.isCurrent, isClosed else { return nil }
            return await body(attempt)
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    private var isClosed: Bool {
        wallet == nil
    }

    /// Runs `body` as a step of its own, so a shutdown or wipe waits for it to end.
    func runStep(_ body: @escaping Run) async {
        try? await run(.run(body))
    }

    private func endAttempt() {
        attempt?.end()
        attempt = nil
    }

    private func run(_ step: Step) async throws {
        let previous = tail
        let task = Task {
            await previous?.value
            try await perform(step)
        }
        tail = Task { _ = await task.result }
        try await task.value
    }

    private func perform(_ step: Step) async throws {
        switch step {
        case let .open(attempt):
            await open(attempt)
        case let .close(teardown):
            if let wallet, let teardown {
                // The feed stops first, so no receive runs on the wallet while the teardown makes its last calls.
                feedTask?.cancel()
                await teardown(wallet)
            }
            await close()
            // Here, not after the caller's wait, so a step queued behind it never sees it closing.
            closes -= 1
        case .wipe:
            await close()
            closes -= 1
            try operations.removeStore()
        case let .run(body):
            let attempt = closes > 0 ? nil : wallet == nil ? currentAttempt() : walletAttempt
            await body(wallet, attempt)
        }
    }

    private func open(_ attempt: PaykitOpenAttempt) async {
        guard attempt.isCurrent, wallet == nil else { return }
        do {
            guard let opened = try await operations.open(attempt) else { return }
            guard attempt.isCurrent else {
                await operations.close(opened)
                return
            }
            wallet = opened
            walletAttempt = attempt
            let feed = operations.feed
            feedTask = Task.detached { await feed(opened, attempt) }
            operations.opened()
        } catch {
            guard attempt.isCurrent else { return }
            Logger.error("Paykit wallet did not open: \(PaykitWalletService.describe(error))", context: "PaykitWalletService")
        }
    }

    /// The wallet shuts down before the feed is awaited: Paykit's calls ignore task cancellation, and a closed wallet ends
    /// a feed call in progress sooner than its wait would.
    private func close() async {
        let feed = feedTask
        feed?.cancel()
        feedTask = nil
        walletAttempt = nil
        if let wallet {
            self.wallet = nil
            await operations.close(wallet)
        }
        // Also with no feed: a wake asked for meanwhile, or reads an open counted, belong to the closed wallet.
        operations.endFeedWait()
        await feed?.value
        await operations.drain()
        operations.feedEnded()
    }
}

/// One generation of starts. Shutdown and wipe end it; from then on its writes are refused, and `end` waits for a write
/// in progress, so none lands after.
final class PaykitOpenAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false

    var isCurrent: Bool {
        lock.withLock { !ended }
    }

    func end() {
        lock.withLock { ended = true }
    }

    func check() throws {
        guard isCurrent else { throw CancellationError() }
    }

    func write(_ body: () throws -> Void) throws {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            try body()
        }
    }
}

/// The enrollment marker as one start sees it: saves stop once the start's attempt ended.
struct PaykitAttemptStateStore: PaykitEnrollmentStateStore {
    let base: PaykitEnrollmentStateStore
    let attempt: PaykitOpenAttempt

    func load() throws -> PaykitEnrollmentState? {
        try base.load()
    }

    func save(_ state: PaykitEnrollmentState) throws {
        try attempt.write { try base.save(state) }
    }
}
