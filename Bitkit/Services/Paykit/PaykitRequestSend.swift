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
/// and the time limit each end it for good. From then on nothing does: it belongs to the app and not to its screen.
final class PaykitRequestSend: @unchecked Sendable {
    private enum State {
        case preparing
        case ended(Error)
        case saved
    }

    /// For the wallet, the invoice, the addresses and an icon together. Without a network the node waits for its remote store.
    static let limit = Duration.seconds(10)

    private let lock = NSLock()
    private var state = State.preparing
    private let (untilEnded, markEnded) = AsyncStream<Void>.makeStream()

    private var endReason: Error? {
        lock.withLock {
            guard case let .ended(reason) = state else { return nil }
            return reason
        }
    }

    /// Ends it unless its order is saved, and returns whether nothing goes out.
    @discardableResult
    func end(_ reason: Error = CancellationError()) -> Bool {
        lock.withLock {
            switch state {
            case .preparing:
                state = .ended(reason)
                markEnded.finish()
                return true
            case .ended: return true
            case .saved: return false
            }
        }
    }

    /// Saves the order with `write`, or throws why it ended. Both are one step, so nothing goes out that the user believes stopped.
    func save(_ write: () throws -> Void) throws {
        try lock.withLock {
            if case let .ended(reason) = state {
                throw reason
            }
            try write()
            state = .saved
        }
    }

    /// Runs `work`, which saves the order and has Paykit send it, and returns as soon as it ended. What `work` gets ready after
    /// that isn't used. It doesn't start while `offline` says that there is no network.
    func run<T>(within limit: Duration = limit, offline: AnyPublisher<Bool, Never>, _ work: @escaping () async throws -> T) async throws -> T {
        let connection = offline.filter { $0 }.sink { _ in self.end(PaykitRequestSendError.offline) }
        let timer = Task {
            try await Task.sleep(for: limit)
            end(PaykitRequestSendError.tooSlow)
        }
        defer {
            connection.cancel()
            timer.cancel()
        }
        if let endReason {
            throw endReason
        }
        let result = await withDeadline(until: { [untilEnded] in
            for await _ in untilEnded {}
            try Task.checkCancellation()
        }) { () -> Result<T, Error> in
            do {
                return try await .success(work())
            } catch {
                return .failure(error)
            }
        }
        guard endReason == nil, let result else { throw endReason ?? CancellationError() }
        return try result.get()
    }
}
