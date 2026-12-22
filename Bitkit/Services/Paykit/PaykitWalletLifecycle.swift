import Foundation
import Paykit

/// Runs start, shutdown and wipe one at a time, in call order. Shutdown and wipe end the current start's attempt when
/// called, so a start they overtake writes nothing more and shuts down whatever it opened.
actor PaykitWalletLifecycle<Wallet: Sendable> {
    struct Operations: Sendable {
        /// Opens the wallet, or returns nil when there is nothing to open; its keychain and file writes go through the attempt.
        var open: @Sendable (PaykitOpenAttempt) async throws -> Wallet?
        var close: @Sendable (Wallet) async -> Void
        var feed: @Sendable (Wallet) async -> Void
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
        case open(PaykitOpenAttempt), close, wipe
    }

    private let operations: Operations
    private(set) var wallet: Wallet?
    private var feedTask: Task<Void, Never>?
    private var attempt: PaykitOpenAttempt?
    private var tail: Task<Void, Never>?

    init(operations: Operations) {
        self.operations = operations
    }

    /// `isUserRetry` lets this start restore the signer again, which a start that retries by itself may not.
    func start(isUserRetry: Bool = false) async {
        let attempt = currentAttempt()
        if isUserRetry {
            attempt.allowSignerRestore()
        }
        try? await run(.open(attempt))
    }

    /// The attempt the next start runs in, until shutdown or wipe ends it.
    private func currentAttempt() -> PaykitOpenAttempt {
        let current = attempt ?? PaykitOpenAttempt()
        attempt = current
        return current
    }

    /// Ends the feed and releases the store's writer, so another handle can open it.
    func shutdown() async {
        endAttempt()
        try? await run(.close)
    }

    /// Shuts down, then deletes the store once nothing uses it; throws when the store could not be deleted.
    func wipe() async throws {
        endAttempt()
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
        case .close:
            await close()
        case .wipe:
            await close()
            try operations.removeStore()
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
            let feed = operations.feed
            feedTask = Task.detached { await feed(opened) }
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
    private var mayRestoreSigner = true

    var isCurrent: Bool {
        lock.withLock { !ended }
    }

    func end() {
        lock.withLock { ended = true }
    }

    func check() throws {
        guard isCurrent else { throw CancellationError() }
    }

    /// Uses up the one signer restore of a launch, a sign-in or a tap on Retry, and none once the attempt ended. Starts that
    /// retry by themselves share it, so two devices that can't finish enrolling never take signing from each other in turns.
    func takeSignerRestore() throws {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            guard mayRestoreSigner else { throw WalletError.SignerRestoreRequired }
            mayRestoreSigner = false
        }
    }

    func allowSignerRestore() {
        lock.withLock { mayRestoreSigner = true }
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

/// Which signer of one identity this wallet is, as its wallet backup keeps it, so a restored wallet still knows.
struct PaykitSignerIdStore {
    /// Nil when nothing tells.
    var load: () throws -> Data?
    var save: (Data) throws -> Void

    /// The one of `identity`, never another's. Saves stop once `attempt` ended.
    static func backedUp(
        _ attempt: PaykitOpenAttempt, identity: Data, in backup: PaykitWalletBackupStore = .keychain
    ) -> PaykitSignerIdStore {
        PaykitSignerIdStore(
            load: { try backup.current().signerId(of: identity) },
            save: { signerId in try attempt.write { try backup.update { $0.setSignerId(signerId, of: identity) } } }
        )
    }
}
