import Foundation

/// How long the user waits for one of Paykit's calls while nothing comes from its server.
struct PaykitAnswerWait: Sendable {
    /// Shorter than Paykit itself waits for any answer, 10 seconds or more, after which it may write that none came.
    var limit: Duration = .seconds(9)
    /// When Paykit last wrote, so that one of its calls that takes long is seen to go on.
    var lastStoreWrite: @Sendable () -> ContinuousClock.Instant? = { PaykitWalletStore.lastWrite }

    /// How `call` ends, or nil once it went on for too long without any sign of an answer, which is a write to the store. It goes on then.
    func endUnlessSilent<T>(_ call: Task<T, Error>) async throws -> Result<T, Error>? {
        let (answers, answer) = AsyncStream.makeStream(of: Result<T, Error>?.self)
        let waiting = Task { await answer.yield(call.result) }
        let silence = Task {
            var start = ContinuousClock.now
            while true {
                try await Task.sleep(until: start + limit, clock: .continuous)
                if let write = lastStoreWrite(), write > start {
                    start = write
                } else {
                    break
                }
            }
            answer.yield(nil)
        }
        defer {
            waiting.cancel()
            silence.cancel()
        }
        let end = await answers.first { _ in true } ?? nil
        try Task.checkCancellation()
        return end
    }
}
