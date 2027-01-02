import Foundation

/// The passes over what waits to be sent to contacts, beside the feed and what the user does, so neither waits for one. Looking up
/// contacts who can't be reached takes seconds each, so a pass starts only when something can have changed what goes out, and else
/// after pauses that grow.
final class PaykitSendPasses: @unchecked Sendable {
    enum Start {
        case asked, pauseOver
    }

    private static let firstPause: Duration = .seconds(60)
    private static let longestPause: Duration = .seconds(5 * 60)

    let screenReads: PaykitScreenReads
    private let patience: Duration
    private let limit: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let lock = NSLock()
    private var starts: AsyncStream<Start>.Continuation?
    /// Where the last read of the feed ended. Nil when the next one asks for a pass wherever it ends.
    private var lastRead: PaykitStoreBackup.Cursor?

    /// `patience` is how long a pass has the next one wait for its end, and `limit` how long it goes on at most, so that passes don't
    /// pile up while contacts can't be reached.
    init(
        screenReads: PaykitScreenReads = .shared, patience: Duration = .seconds(3), limit: Duration = .seconds(60),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.screenReads = screenReads
        self.patience = patience
        self.limit = limit
        self.sleep = sleep
    }

    /// Begins to take what asks for a pass; `run` goes by it.
    func start() -> AsyncStream<Start> {
        // A pass tries all that is queued as it starts, so what is asked for during one needs only one more.
        let (passes, starts) = AsyncStream<Start>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock {
            self.starts = starts
            lastRead = nil
        }
        return passes
    }

    /// Runs a pass when asked for or after a pause, until the task is cancelled. One that takes long, as it waits for a contact who
    /// can't be reached, goes on beside the next, which has what others wait for.
    func run(_ passes: AsyncStream<Start>, _ flush: @escaping @Sendable () async -> Void) async {
        // It lasts as long as the feed, so it keeps nothing of a pass that ended.
        await withDiscardingTaskGroup { running in
            var pause = Self.firstPause
            var timer: Task<Void, Never>?
            defer { timer?.cancel() }
            for await start in passes {
                timer?.cancel()
                pause = start == .asked ? Self.firstPause : min(pause * 2, Self.longestPause)
                // What changed shows before the pass takes its turn with the wallet.
                await screenReads.areDone()
                guard !Task.isCancelled else { return }
                let (passEnds, passEnd) = AsyncStream<Void>.makeStream()
                running.addTask { [limit] in
                    // A Paykit call goes on when its task is cancelled, so neither the limit nor the close of the wallet waits for it.
                    // What it didn't send stays queued.
                    _ = await withDeadline(limit, flush)
                    passEnd.finish()
                }
                _ = await withDeadline(patience) { for await _ in passEnds {} }
                guard !Task.isCancelled else { return }
                timer = Task { [sleep, pause] in
                    guard await (try? sleep(pause)) != nil, !Task.isCancelled else { return }
                    self.start(.pauseOver)
                }
            }
        }
    }

    /// One pass: Paykit tries every message once, and ends only with the last one, also where a contact can't be reached. `partSent`
    /// runs beside it every `pause`, as some of them can be with their contacts long before.
    static func sendAll(
        every pause: Duration = .seconds(1), partSent: @escaping @Sendable () async -> Void, _ flush: () async throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    try await Task.sleep(for: pause)
                    await partSent()
                }
            }
            defer { group.cancelAll() }
            try await flush()
        }
    }

    /// Has all that waits go out. Nothing happens while no wallet follows its feed.
    func ask() {
        start(.asked)
    }

    /// The feed was read up to `cursor`. What it brought can let a message go out, or left one to send.
    func feedWasRead(to cursor: PaykitStoreBackup.Cursor) {
        let previous = lock.withLock {
            defer { lastRead = cursor }
            return lastRead
        }
        if previous != cursor {
            ask()
        }
    }

    /// Something can only go out after the next read of the feed, or the last one failed.
    func askAfterRead() {
        lock.withLock { lastRead = nil }
    }

    private func start(_ start: Start) {
        lock.withLock { starts }?.yield(start)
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
    private var hasLists = false
    /// The first change of the identity signed in now.
    private var firstChange = 0
    private var waits: [UUID: (change: Int, end: AsyncStream<Void>.Continuation)] = [:]
    private var observer: NSObjectProtocol?

    /// `limit` is how long a list that doesn't end its read can hold up what waits for it.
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

    var isReading: Bool {
        lock.withLock { read.map { $0 < told } ?? false }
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

    /// A read that began at `change` is on the screen, or failed. `hasLists` tells whether the lists show what was read of the wallet by
    /// then, as they do while it is closed for the background.
    func readEnded(_ change: Int, hasLists: Bool = false) {
        lock.withLock {
            // One that began before the identity left shows nothing of the next one.
            guard change >= firstChange else { return }
            self.hasLists = hasLists
        }
        update { $0.map { max($0, change) } }
    }

    /// The identity leaves, so what the lists show isn't the next wallet's.
    func identityLeaves() {
        lock.withLock { (hasLists, firstChange) = (false, told + 1) }
    }

    /// Returns once the lists show something of the wallet, or after `limit`.
    func areShown() async {
        guard !lock.withLock({ hasLists }) else { return }
        await areDone()
    }

    /// Ends the waits for what is read by then, or all once no list follows the changes.
    private func update(_ next: (Int?) -> Int?) {
        let over = lock.withLock {
            read = next(read)
            return waits.values.filter { $0.change <= read ?? .max }
        }
        over.forEach { $0.end.finish() }
        if self === Self.shared {
            PaykitAutomaticPayments.shared.resumeDeferredNotices()
        }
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
