import Combine
import Foundation

/// The wait between two looks at a Lightning payment, ended early by news that the payment ended. News only ends the wait:
/// the look alone decides. It listens from the start, so news that comes before a wait is kept for it.
final class PaykitPaymentNewsWait: @unchecked Sendable {
    private let lock = NSLock()
    private var hasNews = false
    private var pause: Task<Void, Never>?
    private var subscription: AnyCancellable?

    init(_ ends: AnyPublisher<String, Never>, paymentHash: String) {
        subscription = ends
            .filter { $0.caseInsensitiveCompare(paymentHash) == .orderedSame }
            .sink { [weak self] _ in self?.note() }
    }

    /// Returns on news or after `duration`; throws when the task is cancelled.
    func next(orAfter duration: Duration) async throws {
        let pause: Task<Void, Never>? = lock.withLock {
            guard !hasNews else { return nil }
            let pause = Task<Void, Never> { try? await Task.sleep(for: duration) }
            self.pause = pause
            return pause
        }
        if let pause {
            await withTaskCancellationHandler {
                await pause.value
            } onCancel: {
                pause.cancel()
            }
        }
        lock.withLock {
            hasNews = false
            self.pause = nil
        }
        try Task.checkCancellation()
    }

    private func note() {
        lock.withLock {
            hasNews = true
            pause?.cancel()
        }
    }
}
