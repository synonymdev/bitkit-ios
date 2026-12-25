import Combine
import Foundation

/// Why a request or a subscription proposal wasn't sent. Nothing of it is saved, so the user can send it again.
enum PaykitRequestSendError: LocalizedError {
    case offline
    case tooSlow

    var errorDescription: String? {
        switch self {
        case .offline: t("hardware__send_broadcast_failed_text")
        case .tooSlow: t("other__try_again")
        }
    }
}

/// One tap that sends a payment request or proposes a subscription. Until its order is saved, the user who leaves, a lost connection
/// and the time limit each end it for good. From then on nothing does: it belongs to the app and not to its screen, which goes on as
/// soon as the user leaves or Paykit's answer takes too long.
final class PaykitRequestSend: @unchecked Sendable {
    private enum State {
        case preparing
        /// Nothing goes out, which its screen tells.
        case ended(Error)
        /// The user left before its order was saved. Nothing goes out, and nothing is told.
        case left
        /// Its screen waits for Paykit's answer.
        case saved(PaykitSentRequest)
        /// Its screen went on without the answer, so the order stays listed whatever that is.
        case listed(PaykitSentRequest)
        /// Paykit recorded nothing of it, which its screen tells.
        case refused

        /// Why nothing goes out.
        var reason: Error? {
            switch self {
            case let .ended(reason): reason
            case .left: CancellationError()
            case .preparing, .saved, .listed, .refused: nil
            }
        }
    }

    /// For the wallet, the invoice, the addresses and an icon together. Without a network the node waits for its remote store.
    static let limit = Duration.seconds(10)
    /// Paykit's call has no limit: it takes 40 seconds and more while its server doesn't answer.
    static let answerLimit = Duration.seconds(5)

    private let limit: Duration
    private let answerLimit: Duration
    private let openIdentity: () -> String?
    private let lock = NSLock()
    private var state = State.preparing
    /// Whose wallet the order was saved in.
    private var identity: String?
    /// Finishes once its screen has nothing to wait for any more.
    private let (untilLetGo, letGo) = AsyncStream<Void>.makeStream()

    init(
        limit: Duration = PaykitRequestSend.limit, answerLimit: Duration = PaykitRequestSend.answerLimit,
        openIdentity: @escaping () -> String? = { PaykitWalletService.openWalletIdentity }
    ) {
        self.limit = limit
        self.answerLimit = answerLimit
        self.openIdentity = openIdentity
    }

    /// Whether the user is told how it ended: not once they left. After its order is saved, that ends with the wallet that keeps it, as
    /// by a sign-out, which can come right before the save.
    var isTold: Bool {
        lock.withLock {
            switch state {
            case .preparing, .ended: true
            case .left: false
            case .saved, .listed, .refused: identity != nil && openIdentity() == identity
            }
        }
    }

    /// Ends it unless its order is saved, and returns whether nothing goes out. Of several ends the first one counts.
    @discardableResult
    func end(_ reason: Error = CancellationError()) -> Bool {
        lock.withLock {
            switch state {
            case .preparing:
                state = .ended(reason)
                letGo.finish()
                return true
            case .ended, .left: return true
            case .saved, .listed, .refused: return false
            }
        }
    }

    /// The user leaves its screen. Returns whether nothing goes out, and nothing of it is told then, whatever ended it. Else its screen
    /// goes on at once, without Paykit's answer.
    @discardableResult
    func leave() -> Bool {
        lock.withLock {
            switch state {
            case .preparing, .ended, .left:
                state = .left
                letGo.finish()
                return true
            case let .saved(order):
                state = .listed(order)
                letGo.finish()
                return false
            case .listed, .refused: return false
            }
        }
    }

    /// Throws why it ended, if it did.
    func checkGoesOn() throws {
        if let reason = lock.withLock({ state.reason }) {
            throw reason
        }
    }

    /// Saves `order` with `write`, or throws why it ended. Both are one step, so nothing goes out that the user believes stopped.
    func save(_ order: PaykitSentRequest, _ write: () throws -> Void) throws {
        try lock.withLock {
            if let reason = state.reason {
                throw reason
            }
            try write()
            state = .saved(order)
            identity = openIdentity()
        }
        Task {
            try? await Task.sleep(for: answerLimit)
            leave()
        }
    }

    /// Paykit recorded nothing of the order. Returns whether its screen still waits and tells so. The order can go then, while one the
    /// user may have seen listed stays.
    func refuse() -> Bool {
        lock.withLock {
            guard case .saved = state else { return false }
            state = .refused
            return true
        }
    }

    /// Runs `work`, which saves the order and has Paykit send it. It doesn't start while `offline` says that there is no network, and
    /// what it gets ready after it ended isn't used. When its screen goes on without the answer, this returns the order as it was
    /// saved: `work` goes on, and `lateError` gets what it ends with if that is an error.
    func run(
        offline: AnyPublisher<Bool, Never>, lateError: @escaping @MainActor (Error) -> Void,
        _ work: @escaping () async throws -> PaykitSentRequest?
    ) async throws -> PaykitSentRequest? {
        let connection = offline.filter { $0 }.sink { _ in self.end(PaykitRequestSendError.offline) }
        let timer = Task {
            try await Task.sleep(for: limit)
            end(PaykitRequestSendError.tooSlow)
        }
        defer {
            connection.cancel()
            timer.cancel()
        }
        try checkGoesOn()
        // Not cancelled with the wait for it.
        let running = Task { try await work() }
        let answer = await withDeadline(until: { [untilLetGo] in for await _ in untilLetGo {} }) { await running.result }
        switch answer {
        case .success: break
        case let .failure(error): end(error)
        case nil:
            // Also when the wait for it was cancelled.
            if !end() {
                leave()
            }
        }
        let state = lock.withLock { self.state }
        if let reason = state.reason {
            running.cancel()
            throw reason
        }
        guard case let .listed(order) = state else {
            return try await running.value
        }
        Task { @MainActor in
            if case let .failure(error) = await running.result {
                lateError(error)
            }
        }
        return order
    }
}
