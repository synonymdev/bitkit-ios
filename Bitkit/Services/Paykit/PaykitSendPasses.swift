import Foundation

/// The passes over what waits to be sent to contacts, beside the feed and what the user does, so neither waits for one: looking up
/// contacts who can't be reached takes seconds each.
final class PaykitSendPasses: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: AsyncStream<Void>.Continuation?

    /// Begins to take what `ask` asks for; `run` goes by it.
    func start() -> AsyncStream<Void> {
        // A pass tries all that is queued as it starts, so what is asked for during one needs only one more.
        let (asks, asked) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock { self.asked = asked }
        return asks
    }

    /// Runs one pass after the other, each when asked for, until the task is cancelled.
    func run(_ asks: AsyncStream<Void>, _ flush: () async -> Void) async {
        for await _ in asks {
            await flush()
            guard !Task.isCancelled else { return }
        }
    }

    /// Has all that waits go out once no other pass runs. Nothing happens while no wallet follows its feed.
    func ask() {
        lock.withLock { asked }?.yield()
    }
}
