import Foundation
import Paykit

/// Runs start, shutdown and wipe one at a time, in call order. Shutdown and wipe end the current start's attempt when
/// called, so a start they overtake writes nothing more and shuts down whatever it opened.
actor PaykitWalletLifecycle<Wallet: Sendable> {
    struct Operations: Sendable {
        /// Opens the wallet, or returns nil when there is nothing to open; its keychain and file writes go through the attempt.
        var open: @Sendable (PaykitOpenAttempt) async throws -> Wallet?
        var close: @Sendable (Wallet) async -> Void
        /// Called in place of `close` at a profile deletion: the app leaves the identity for good, which closes the wallet too.
        var leave: @Sendable (Wallet) async -> Void = { _ in }
        /// Called before `close` when the wallet's identity leaves this device: at a sign-out, a profile deletion or a wipe.
        var identityLeaves: @Sendable (Wallet) async -> Void = { _ in }
        /// Runs while the wallet is open; the attempt it opened in ends once a shutdown or wipe begins.
        var feed: @Sendable (Wallet, PaykitOpenAttempt) async -> Void
        var removeStore: @Sendable () throws -> Void
        /// Called once a start's wallet is open and current.
        var opened: @Sendable () -> Void = {}
        /// Awaited when a start finds nothing to open: Paykit is off, or nobody is signed in.
        var nothingToOpen: @Sendable () async -> Void = {}
        /// Ends a wait the feed is in at a close, so the close never waits it out.
        var endFeedWait: @Sendable () -> Void = {}
        /// Called at a close once the closed wallet's feed, if any, ended.
        var feedEnded: @Sendable () -> Void = {}
        /// Awaited at a close after the feed: work the wallet started outside its feed, such as a payment's outcome, ends
        /// before the close does, so none of it writes after a wipe.
        var drain: @Sendable () async -> Void = {}
    }

    private enum Step {
        case open(PaykitOpenAttempt)
        case close(identityLeaves: Bool, appLeaves: Bool, Teardown?, Installed, then: @Sendable () async throws -> Void)
    }

    typealias Teardown = @Sendable (Wallet) async -> Void
    /// Opens the installed wallet for a teardown that finds none open; nil when there is nothing to tear down.
    typealias Installed = @Sendable () async -> Wallet?

    private let operations: Operations
    private(set) var wallet: Wallet?
    /// The attempt `wallet` opened in, which a shutdown or wipe ends; the next start's may already be a new one.
    private var walletAttempt: PaykitOpenAttempt?
    private var feedTask: Task<Void, Never>?
    private var attempt: PaykitOpenAttempt?
    private var tail: Task<Void, Never>?

    init(operations: Operations) {
        self.operations = operations
    }

    /// Answers with what kept the wallet closed, which is logged already: nil when it is open, when there is nothing to open,
    /// or when a shutdown or wipe overtook the start.
    @discardableResult
    func start() async -> Error? {
        do {
            try await run(.open(currentAttempt()))
            return nil
        } catch {
            return error
        }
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
    /// still under way opens nothing; `teardown` then makes its last calls on the open wallet before it closes, or on
    /// the one `installed` opens when none is open. Shutdowns run one at a time, so only the first finds the wallet
    /// open and an overlapping one waits for it.
    func shutdown(identityLeaves: Bool = false, teardown: Teardown? = nil, installed: @escaping Installed = { nil }) async {
        try? await shutdown(identityLeaves: identityLeaves, teardown: teardown, installed: installed, then: {})
    }

    /// Shuts down, then runs `body` while nothing uses the store and before a later start opens it. With `appLeaves` the app
    /// leaves its identity for good.
    func shutdown(
        identityLeaves: Bool = false,
        appLeaves: Bool = false,
        teardown: Teardown? = nil,
        installed: @escaping Installed = { nil },
        then body: @escaping @Sendable () async throws -> Void
    ) async throws {
        attempt?.end(identityLeaves: identityLeaves, appLeaves: appLeaves)
        attempt = nil
        try await run(.close(identityLeaves: identityLeaves, appLeaves: appLeaves, teardown, installed, then: body))
    }

    /// Shuts down, then deletes the store; throws when it could not be deleted.
    func wipe() async throws {
        try await shutdown(identityLeaves: true, then: operations.removeStore)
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
            try await open(attempt)
        case let .close(identityLeaves, appLeaves, teardown, installed, body):
            if wallet == nil, let teardown, let opened = await installed() {
                // Closed again within this step, so the store never has two.
                await teardown(opened)
                await appLeaves ? operations.leave(opened) : operations.close(opened)
            }
            await close(identityLeaves: identityLeaves, appLeaves: appLeaves, teardown: teardown)
            try await body()
        }
    }

    private func open(_ attempt: PaykitOpenAttempt) async throws {
        guard attempt.isCurrent, wallet == nil else { return }
        do {
            guard let opened = try await operations.open(attempt) else {
                await operations.nothingToOpen()
                return
            }
            guard attempt.isCurrent else {
                if attempt.identityLeft {
                    await operations.identityLeaves(opened)
                }
                await attempt.appLeft ? operations.leave(opened) : operations.close(opened)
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
            throw error
        }
    }

    /// The wallet shuts down before the feed is awaited: Paykit's calls ignore task cancellation, and a closed wallet ends
    /// a feed call in progress sooner than its wait would.
    private func close(identityLeaves: Bool, appLeaves: Bool, teardown: Teardown?) async {
        let feed = feedTask
        feed?.cancel()
        feedTask = nil
        walletAttempt = nil
        if let wallet {
            self.wallet = nil
            // Both at once: each has its own time limit, and a sign-out waits for neither to the end.
            async let left: Void? = identityLeaves ? operations.identityLeaves(wallet) : nil
            async let tornDown: Void? = teardown?(wallet)
            _ = await (left, tornDown)
            await appLeaves ? operations.leave(wallet) : operations.close(wallet)
        }
        // Also with no feed: a wake asked for meanwhile, or reads an open counted, belong to the closed wallet.
        operations.endFeedWait()
        await feed?.value
        await operations.drain()
        operations.feedEnded()
    }
}

/// The one signer restore of a launch or a sign-in ran already, which says nothing about who signs for the identity.
struct PaykitSignerRestoreUsed: Error {}

/// One generation of starts. Shutdown and wipe end it; from then on its writes are refused, and `end` waits for a write
/// in progress, so none lands after.
final class PaykitOpenAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false
    private var endedByLeaving = false
    private var endedByAppLeaving = false
    private var mayRestoreSigner = true

    var isCurrent: Bool {
        lock.withLock { !ended }
    }

    /// Whether it ended because the wallet's identity leaves this device.
    var identityLeft: Bool {
        lock.withLock { endedByLeaving }
    }

    /// Whether it ended because the wallet's app leaves its identity for good.
    var appLeft: Bool {
        lock.withLock { endedByAppLeaving }
    }

    func end(identityLeaves: Bool = false, appLeaves: Bool = false) {
        lock.withLock {
            ended = true
            endedByLeaving = identityLeaves
            endedByAppLeaving = appLeaves
        }
    }

    func check() throws {
        guard isCurrent else { throw CancellationError() }
    }

    /// Runs `restore` as the one signer restore of a launch or a sign-in, and none once the attempt ended. Every start until
    /// then shares it, a tap on Retry too, so none takes signing back from a device that took it over since.
    ///
    /// After `NotSent`, `RetryLater` and `NotSigner` the next start may run it again, as after a signer that was busy and didn't
    /// start on it. `NotSigner` changed nothing, and comes again while another installation signs. The other two can come after the restore took
    /// effect, but that left its records
    /// on this phone: the next start finishes it without a second one, or gets `NotSigner` if another installation took over.
    func restoringSigner(_ restore: () async throws -> Data) async throws -> Data {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            guard mayRestoreSigner else { throw PaykitSignerRestoreUsed() }
            mayRestoreSigner = false
        }
        do {
            return try await restore()
        } catch {
            switch error as? WalletError {
            case .NotSent, .RetryLater, .NotSigner, .Storage(failure: .InUse): lock.withLock { mayRestoreSigner = true }
            default: break
            }
            throw error
        }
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
