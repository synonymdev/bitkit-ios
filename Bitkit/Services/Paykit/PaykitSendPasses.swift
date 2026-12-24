import Foundation

/// The passes over what waits to be sent to contacts, beside the feed and what the user does, so neither waits for one: looking up
/// contacts who can't be reached takes seconds each.
final class PaykitSendPasses: @unchecked Sendable {
    private let screenReads: PaykitScreenReads
    private let lock = NSLock()
    private var asked: AsyncStream<Void>.Continuation?

    init(screenReads: PaykitScreenReads = .shared) {
        self.screenReads = screenReads
    }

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
            // A flush holds the wallet, and what changed would show only after it.
            await screenReads.areDone()
            guard !Task.isCancelled else { return }
            await flush()
            guard !Task.isCancelled else { return }
        }
    }

    /// Has all that waits go out once no other pass runs. Nothing happens while no wallet follows its feed.
    func ask() {
        lock.withLock { asked }?.yield()
    }
}

/// How far the request lists on the screen have read what `PaykitWalletRequests.changedNotification` told of.
final class PaykitScreenReads: @unchecked Sendable {
    static let shared = PaykitScreenReads()

    private let limit: Duration
    private let lock = NSLock()
    private var told = 0
    /// Nil while no list follows the changes, so nobody waits for one.
    private var read: Int?
    private var waits: [UUID: (change: Int, end: AsyncStream<Void>.Continuation)] = [:]
    private var observer: NSObjectProtocol?

    /// `limit` is how long a list that doesn't end its read can hold up the sending.
    init(limit: Duration = .seconds(2)) {
        self.limit = limit
        observer = NotificationCenter.default.addObserver(
            forName: PaykitWalletRequests.changedNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            lock.withLock { self.told += 1 }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// The last change told of, which a read that starts now shows.
    var change: Int {
        lock.withLock { told }
    }

    func start() {
        lock.withLock { read = 0 }
    }

    func stop() {
        update { _ in nil }
    }

    /// A read that began at `change` is on the screen, or failed.
    func readEnded(_ change: Int) {
        update { $0.map { max($0, change) } }
    }

    /// Ends the waits for what is read by then, or all once no list follows the changes.
    private func update(_ next: (Int?) -> Int?) {
        let over = lock.withLock {
            read = next(read)
            return waits.values.filter { $0.change <= read ?? .max }
        }
        over.forEach { $0.end.finish() }
    }

    /// Returns once the lists show all that they were told of so far, or after `limit`.
    func areDone() async {
        let id = UUID()
        let wait: AsyncStream<Void>? = lock.withLock {
            guard let read, read < told else { return nil }
            let (stream, end) = AsyncStream<Void>.makeStream()
            waits[id] = (told, end)
            return stream
        }
        guard let wait else { return }
        _ = await withDeadline(limit) { for await _ in wait {} }
        lock.withLock { waits[id] = nil }
    }
}

/// Has all who ask for the same read of the wallet while it is under way share it, as the lists, the bell and the request sheet do
/// when they hear of news. A read that began before the last change told of answers nobody who asks after it.
final class PaykitSharedRead<Value: Sendable>: @unchecked Sendable {
    private struct Key: Equatable {
        let wallet: ObjectIdentifier
        let change: Int
    }

    private let lock = NSLock()
    private var running: (key: Key, task: Task<Value, Error>)?

    func value(of wallet: AnyObject, _ read: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let key = Key(wallet: ObjectIdentifier(wallet), change: PaykitScreenReads.shared.change)
        let task = lock.withLock {
            if let running, running.key == key {
                return running.task
            }
            let task = Task {
                defer { ended(key) }
                return try await read()
            }
            running = (key, task)
            return task
        }
        return try await task.value
    }

    private func ended(_ key: Key) {
        lock.withLock {
            if running?.key == key {
                running = nil
            }
        }
    }
}
