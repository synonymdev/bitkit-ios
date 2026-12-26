@MainActor
extension Task where Failure == Never {
    /// The value of the task, or nil when it takes longer than `limit`. The task then goes on. This does not end early
    /// when the caller is cancelled: a caller that gives up its own work still has to leave a session closed.
    func value(within limit: Duration) async -> Success? {
        let wait = LimitedWait<Success>()
        return await withCheckedContinuation { continuation in
            wait.continuation = continuation
            let timer = Task<Void, Never> { @MainActor in
                do {
                    try await Task<Never, Never>.sleep(for: limit)
                } catch {
                    return
                }
                wait.resume(nil)
            }
            Task<Void, Never> { @MainActor in
                let value = await self.value
                timer.cancel()
                wait.resume(value)
            }
        }
    }
}

@MainActor
private final class LimitedWait<Value: Sendable> {
    var continuation: CheckedContinuation<Value?, Never>?

    func resume(_ value: Value?) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}
