import Combine
import Foundation
import os
import Paykit

/// Whether the server of this phone's Paykit wallet lost its account for good. Paykit then reads and pays nothing until the
/// account starts again, which only the user's tap does, see `PaykitWalletService.startAccountAgain`.
final class PaykitAccountLoss: Sendable {
    static let shared = PaykitAccountLoss()

    static let changedNotification = Notification.Name("PaykitAccountLossChanged")
    /// One publisher for all, as `PaykitWalletAllowances.eventPublisher`. What is `offered` also goes by whether another phone took over.
    static let changedPublisher: AnyPublisher<Void, Never> = NotificationCenter.default.publisher(for: changedNotification)
        .merge(with: NotificationCenter.default.publisher(for: PaykitWalletPause.changedNotification))
        .map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()

    /// With the loss as Paykit told it, or nil where the server doesn't even know the account any more.
    enum State: Equatable {
        case none
        case lost(AccountLoss?)
        /// Pubky Ring manages the pubky, so the account starts again there.
        case inRing(AccountLoss?)
        /// The account is being started again.
        case running(AccountLoss?)

        var isRunning: Bool {
            if case .running = self {
                return true
            }
            return false
        }
    }

    private struct Current {
        var state = State.none
        var version = 0
        /// What there is to start again for the signer on this phone alone, while the wallet itself still reads and pays.
        var signer = State.none
        /// What stood before the start that runs.
        var before = State.none
        /// Whether `state` is `inRing` as Paykit refused the user's own start here, rather than as a read found it.
        var isStartRefused = false

        var offered: State {
            state == .none ? signer : state
        }
    }

    /// Goes with the store, as another wallet has to reconcile the account itself.
    struct Reconciled: PaykitStoredState {
        var generation: UInt64 = 0
        /// The app that reconciled it. One set up after that was removed takes over its store, and has reconciled nothing yet. Nil as
        /// an earlier version kept it, which counts for no app.
        var appId: Data?
    }

    /// The generation of an account that never started again.
    static let firstGeneration: UInt64 = 1

    private static let askedKey = "paykitAccountLossAsked"

    private let defaults: @Sendable () -> UserDefaults
    private let reconciledFile: PaykitStateFile<Reconciled>
    /// This installation's app.
    private let appId: @Sendable () -> Data?
    private let current = OSAllocatedUnfairLock(initialState: Current())

    init(
        defaults: @escaping @Sendable () -> UserDefaults = { .standard },
        reconciledFile: PaykitStateFile<Reconciled> = PaykitStateFile(
            url: Env.paykitStorage.appendingPathComponent("account-loss-reconciled.json")
        ),
        appId: @escaping @Sendable () -> Data? = { (try? KeychainPaykitEnrollmentStateStore().load())?.appId }
    ) {
        self.defaults = defaults
        self.reconciledFile = reconciledFile
        self.appId = appId
    }

    /// Stays as it is while the wallet is closed, as `PaykitWalletPause.stands` does.
    var state: State {
        current.withLock { $0.state }
    }

    /// As `state`, or else what stands for the signer on this phone where only that stopped, which the same start ends. Nothing where
    /// another phone took over, as that one starts the account again.
    var offered: State {
        PaykitWalletPause.shared.stands ? .none : current.withLock { $0.offered }
    }

    /// Rises with each change that a start or another identity makes, so an answer from before it doesn't count any more.
    var version: Int {
        current.withLock { $0.version }
    }

    // MARK: Reads of the feed

    /// What a read of the feed that began at `version` found, or nothing lost where another phone took over: that one starts the
    /// account again. Nothing it finds ends a start that runs. True where that ends a loss.
    @discardableResult
    func found(_ state: State, at version: Int) -> Bool {
        change { current in
            guard current.version == version, !current.state.isRunning else { return false }
            let state = PaykitWalletPause.shared.stands ? .none : state
            guard !(current.isStartRefused && Self.isRefused(current.state, state)) else { return false }
            let endsLoss = current.state != .none && state == .none
            if state != current.state {
                current.isStartRefused = false
            }
            current.state = state
            return endsLoss
        }
    }

    /// As `found`, but what a call of this phone's signer told of it.
    func signerFound(isStopped: Bool, at version: Int) {
        change { current in
            guard current.version == version, !current.state.isRunning else { return }
            let state = isStopped && !PaykitWalletPause.shared.stands ? State.lost(nil) : .none
            guard !Self.isRefused(current.signer, state) else { return }
            current.signer = state
        }
    }

    /// As `signerFound`, where the call was refused as this phone doesn't sign for the account any more. Then there is no start to
    /// offer here, but one that is left to Ring stays, as nothing says that it was made.
    func signerIsElsewhere(at version: Int) {
        change { current in
            guard current.version == version, !current.state.isRunning, case .lost = current.signer else { return }
            current.signer = .none
        }
    }

    /// Whether Paykit already refused to start again here what `found` would offer.
    private static func isRefused(_ current: State, _ found: State) -> Bool {
        guard case let .inRing(loss) = current else { return false }
        return found == .lost(loss)
    }

    // MARK: Start

    /// Begins the one start that runs at a time. There is none to begin while nothing is lost or Ring manages the pubky.
    func begin() -> (loss: AccountLoss?, version: Int)? {
        change { current in
            guard case let .lost(loss) = current.offered, !PaykitWalletPause.shared.stands else { return nil }
            current.before = current.state
            current.state = .running(loss)
            current.version += 1
            return (loss, current.version)
        }
    }

    /// The start begun at `version` ended with `state`, for the signer alone where the account itself wasn't lost, or with nothing
    /// lost where another phone took over meanwhile. False where the identity left meanwhile, as nothing of the start counts any
    /// more then.
    @discardableResult
    func ended(_ state: State, at version: Int) -> Bool {
        change { current in
            guard current.version == version else { return false }
            current.version += 1
            let state = PaykitWalletPause.shared.stands ? .none : state
            let wasLost = current.before != .none
            current.state = wasLost ? state : .none
            current.signer = wasLost ? .none : state
            if case .inRing = current.state {
                current.isStartRefused = true
            }
            return true
        }
    }

    /// As `ended`, but the start failed and left all as it was.
    @discardableResult
    func failed(at version: Int) -> Bool {
        change { current in
            guard current.version == version else { return false }
            current.version += 1
            current.state = current.before
            if PaykitWalletPause.shared.stands {
                current.state = .none
                current.signer = .none
            }
            return true
        }
    }

    /// The identity left.
    func reset() {
        defaults().removeObject(forKey: Self.askedKey)
        change { $0 = Current(version: $0.version + 1) }
    }

    private func change<T>(_ body: (inout Current) -> T) -> T {
        let (result, isChanged, isOfferChanged) = current.withLockUnchecked { current in
            let earlier = current
            let result = body(&current)
            return (result, current.state != earlier.state, current.offered != earlier.offered)
        }
        if isChanged {
            // What may be paid from before a loss goes by this too, and a read of the feed that failed changes nothing else.
            PaykitWalletReads.shared.expire()
            NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        }
        if isChanged || isOfferChanged {
            NotificationCenter.default.post(name: Self.changedNotification, object: nil)
        }
        return result
    }

    // MARK: Requests from before the loss

    /// Whether all records of the account were listed and reconciled here since it started again at `generation`. Until then
    /// another app of the user's may have paid a request from before the loss, or tried to, and only a record still to come says so.
    func isReconciled(since generation: UInt64) -> Bool {
        state == .none && generation <= reconciledGeneration
    }

    /// The last generation at which this app reconciled the account; 0 before that, also when that can't be read.
    var reconciledGeneration: UInt64 {
        appId().map { reconciledGeneration(of: $0) } ?? 0
    }

    private func reconciledGeneration(of appId: Data) -> UInt64 {
        guard let reconciled = try? reconciledFile.load(), reconciled.appId == appId else { return 0 }
        return reconciled.generation
    }

    /// All records of the account were listed at `generation`, and reconciled after that.
    func accountWasReconciled(at generation: UInt64) {
        guard generation > Self.firstGeneration, let appId = appId(), generation > reconciledGeneration(of: appId) else { return }
        do {
            try reconciledFile.save(Reconciled(generation: generation, appId: appId))
        } catch {
            Logger.warn("Not kept that a Paykit account that started again was reconciled: \(error)", context: "PaykitAccountLoss")
        }
    }

    // MARK: Asking the user

    /// Whether to ask the user by itself, once for each loss. Without one from Paykit a server that was set up from nothing can
    /// answer the same, so then only the settings offer the start.
    var asksUser: Bool {
        askedMark.map { $0 != defaults().string(forKey: Self.askedKey) } ?? false
    }

    func userWasAsked() {
        if let askedMark {
            defaults().set(askedMark, forKey: Self.askedKey)
        }
    }

    private var askedMark: String? {
        switch offered {
        case let .lost(loss?), let .inRing(loss?): "\(loss.dispatchOrigin) \(loss.generation)"
        case .none, .lost, .inRing, .running: nil
        }
    }
}
