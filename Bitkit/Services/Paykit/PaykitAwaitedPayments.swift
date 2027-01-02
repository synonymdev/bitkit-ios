import Foundation

/// Has what only shows something wait while an Allowance is about to pay: the wallet answers one call after the other, so each list read
/// then holds the payment up.
final class PaykitAwaitedPayments: @unchecked Sendable {
    /// How long one wait lasts at most, also for several payments one after the other.
    private let limit: Duration
    private let lock = NSLock()
    /// Whether the pass that runs has something to pay.
    private var isPaying = false
    /// Since when a request may be there that the next pass pays, nil without one.
    private var expectedSince: ContinuousClock.Instant?
    /// How often one came.
    private var arrivals = 0
    /// Whether the identity left, and no wallet opened since.
    private var hasLeft = false
    private var waits: [UUID: AsyncStream<Void>.Continuation] = [:]

    init(limit: Duration = .seconds(10)) {
        self.limit = limit
    }

    /// A request came that the next pass may pay. Others that come before that has ended don't make the wait longer.
    func expect() {
        lock.withLock {
            arrivals += 1
            expectedSince = expectedSince ?? .now
        }
    }

    /// Runs a `pass` over the requests. It decides what came before it, and what comes meanwhile is for the next one.
    func during(_ pass: () async -> Void) async {
        let before = lock.withLock { arrivals }
        await pass()
        change {
            isPaying = false
            // Nil once nothing is awaited any more, see `end`.
            if expectedSince != nil {
                expectedSince = arrivals == before ? nil : .now
            }
        }
    }

    /// The pass that runs has something to pay, or nothing any more.
    func pays(_ isPaying: Bool) {
        change { self.isPaying = isPaying }
    }

    /// Nobody waits any more for what was awaited so far.
    func end() {
        change { (isPaying, expectedSince) = (false, nil) }
    }

    /// Nobody waits before the next wallet opens.
    func identityLeaves() {
        change { (isPaying, expectedSince, hasLeft) = (false, nil, true) }
    }

    func walletOpened() {
        change {
            guard hasLeft else { return }
            (isPaying, expectedSince, hasLeft) = (false, nil, false)
        }
    }

    /// Whether a list that asks now waits.
    var isAnyAwaited: Bool {
        lock.withLock { until != nil }
    }

    /// Until when a list that asks now waits at most. Called with the lock held.
    private var until: ContinuousClock.Instant? {
        guard !hasLeft else { return nil }
        let now = ContinuousClock.now
        return (isPaying ? now : expectedSince).map { $0 + limit }.flatMap { $0 > now ? $0 : nil }
    }

    /// Returns once no payment under an Allowance is about to be made, or after `limit`.
    func areMade() async {
        let (id, (made, end)) = (UUID(), AsyncStream<Void>.makeStream())
        let deadline: ContinuousClock.Instant? = lock.withLock {
            guard let until else { return nil }
            waits[id] = end
            return until
        }
        guard let deadline else { return }
        _ = await withDeadline(deadline) { for await _ in made {} }
        lock.withLock { waits[id] = nil }
    }

    /// Ends the waits once a `change` leaves nothing to wait for.
    private func change(_ change: () -> Void) {
        let over: [AsyncStream<Void>.Continuation] = lock.withLock {
            change()
            guard !isPaying, expectedSince == nil else { return [] }
            defer { waits = [:] }
            return Array(waits.values)
        }
        over.forEach { $0.finish() }
    }
}

/// A read for what only shows something, which waits for the payments under Allowances. All who ask for it meanwhile get one.
@MainActor
final class PaykitReadAfterPayments {
    private let paymentsAreMade: () async -> Void
    private var isWaiting = false

    init(paymentsAreMade: @escaping () async -> Void = { await PaykitAutomaticPayments.shared.areMade() }) {
        self.paymentsAreMade = paymentsAreMade
    }

    func run(_ read: @escaping @MainActor () async -> Void) {
        guard !isWaiting else { return }
        isWaiting = true
        Task {
            await paymentsAreMade()
            isWaiting = false
            await read()
        }
    }
}
