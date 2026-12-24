import Combine
import Foundation
import os
import Paykit

/// Whether the server of this phone's Paykit wallet lost its account for good. Paykit then reads and pays nothing until the
/// account starts again, which only the user's tap does, see `PaykitWalletService.startAccountAgain`.
final class PaykitAccountLoss: Sendable {
    static let shared = PaykitAccountLoss()

    static let changedNotification = Notification.Name("PaykitAccountLossChanged")
    /// One publisher for all, as `PaykitWalletAllowances.eventPublisher`.
    static let changedPublisher: AnyPublisher<Void, Never> = NotificationCenter.default.publisher(for: changedNotification)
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

    private static let askedKey = "paykitAccountLossAsked"

    private let defaults: @Sendable () -> UserDefaults
    private let current = OSAllocatedUnfairLock(initialState: (state: State.none, version: 0))

    init(defaults: @escaping @Sendable () -> UserDefaults = { .standard }) {
        self.defaults = defaults
    }

    /// Stays as it is while the wallet is closed, as `PaykitWalletPause.stands` does.
    var state: State {
        current.withLock { $0.state }
    }

    /// Rises with each change that a start or another identity makes, so an answer from before it doesn't count any more.
    var version: Int {
        current.withLock { $0.version }
    }

    // MARK: Reads of the feed

    /// What a read of the feed that began at `version` found. Nothing it finds ends a start that runs.
    func found(_ state: State, at version: Int) {
        change { current in
            guard current.version == version, !current.state.isRunning else { return }
            // Paykit already refused to start this one again here.
            if case let .inRing(loss) = current.state, state == .lost(loss) {
                return
            }
            current.state = state
        }
    }

    // MARK: Start

    /// Begins the one start that runs at a time. There is none to begin while nothing is lost or Ring manages the pubky.
    func begin() -> (loss: AccountLoss?, version: Int)? {
        change { current in
            guard case let .lost(loss) = current.state else { return nil }
            current = (.running(loss), current.version + 1)
            return (loss, current.version)
        }
    }

    /// The start begun at `version` ended.
    func ended(_ state: State, at version: Int) {
        change { current in
            guard current.version == version else { return }
            current = (state, version + 1)
        }
    }

    /// The identity left.
    func reset() {
        defaults().removeObject(forKey: Self.askedKey)
        change { $0 = (.none, $0.version + 1) }
    }

    private func change<T>(_ body: (inout (state: State, version: Int)) -> T) -> T {
        let (result, isChanged) = current.withLockUnchecked { current in
            let earlier = current.state
            let result = body(&current)
            return (result, current.state != earlier)
        }
        if isChanged {
            NotificationCenter.default.post(name: Self.changedNotification, object: nil)
        }
        return result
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
        switch state {
        case let .lost(loss?), let .inRing(loss?): "\(loss.dispatchOrigin) \(loss.generation)"
        case .none, .lost, .inRing, .running: nil
        }
    }
}
