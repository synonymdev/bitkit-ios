import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// Takes what the event pump tells and does it outside the pump's turn.
///
/// The effects only put a value into a queue. One consumer reads it: a notice goes on at once and in order, and the
/// rest is collected until the queue was empty for a moment, so that a first sync with thousands of transactions asks
/// for one settle, one balance and one look at Paykit.
///
/// The consumer waits for none of the actions: a broadcast holds the attempt store for as long as the server takes.
/// Each action runs one at a time, and once more when something came in meanwhile.
actor OnchainEffectsRouter {
    enum Interval {
        /// The collected work starts when nothing came in for this long,
        static let quiet: TimeInterval = 0.25
        /// and at the latest this long after the first of it.
        static let limit: TimeInterval = 2
    }

    /// Each one looks at the state of the wallet, so it may run more often than something changed.
    struct Actions: Sendable {
        /// Records what became of the open send attempt. `listed` are the transactions the wallet listed since the last
        /// time.
        var settle: @Sendable (_ listed: Set<String>) async -> Void
        var refreshBalance: @Sendable () async -> Void
        /// `addresses` were paid or used by a transaction, also an old one: the receive screen may show one of them.
        var refreshReceiveAddress: @Sendable (_ addresses: Set<String>) async -> Void
        /// Replaces the reserved addresses of contacts that are among `addresses`.
        var replacePaidContactAddresses: @Sendable (_ addresses: Set<String>) async -> Void
        /// Looks for every contact whose reserved address was used.
        var replaceUsedContactAddresses: @Sendable () async -> Void
        /// Receipts and payment proofs. Not for transactions of a first scan.
        var reconcilePaykit: @Sendable () async -> Void
        var notice: @Sendable (OnchainEventNotice) async -> Void
    }

    private enum Input {
        case listed(txid: String, isHistory: Bool, addresses: [String])
        case unlisted
        case synced
        case notice(OnchainEventNotice)
    }

    private struct Collected {
        var listed: Set<String> = []
        var addresses: Set<String> = []
        var newAddresses: Set<String> = []
        var hasHistory = false
        var hasUnlisted = false
        var hasNews = false
        var changesWallet = false
        var hasSynced = false
    }

    private let actions: Actions
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let queue: AsyncStream<Input>.Continuation

    private var collected = Collected()
    private var isFlushDue = false
    private var lastAt = Date.distantPast

    private enum Job {
        case settle, balance, receiveAddress, paidContacts, usedContacts, reconcile
    }

    /// The jobs that run, each with what came in for it since it began.
    private var running: [Job: Set<String>?] = [:]

    init(
        actions: Actions, now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) {
        self.actions = actions
        self.now = now
        self.sleep = sleep
        let (stream, continuation) = AsyncStream<Input>.makeStream()
        queue = continuation
        Task { [weak self] in
            for await input in stream {
                await self?.take(input)
            }
        }
    }

    deinit {
        queue.finish()
    }

    /// What the pump calls, from inside its turn.
    nonisolated var effects: OnchainEventEffects {
        let queue = queue
        return OnchainEventEffects(
            listed: { txid, _, isHistory, addresses in queue.yield(.listed(txid: txid, isHistory: isHistory, addresses: addresses)) },
            unlisted: { _ in queue.yield(.unlisted) },
            notice: { queue.yield(.notice($0)) }
        )
    }

    /// A sync or scan ended, or the wallet can send now: it may know what became of a send, also without an event, and its
    /// balance is read again.
    nonisolated func requestSettle() {
        queue.yield(.synced)
    }

    private func take(_ input: Input) async {
        switch input {
        case let .notice(notice):
            return await actions.notice(notice)
        case let .listed(txid, isHistory, addresses):
            collected.changesWallet = true
            collected.listed.insert(txid)
            collected.addresses.formUnion(addresses)
            if isHistory {
                collected.hasHistory = true
            } else {
                collected.hasNews = true
                collected.newAddresses.formUnion(addresses)
            }
        case .unlisted:
            collected.changesWallet = true
            collected.hasUnlisted = true
            collected.hasNews = true
        case .synced:
            collected.hasSynced = true
        }
        let at = now()
        lastAt = at
        guard !isFlushDue else { return }
        isFlushDue = true
        Task { await flushWhenQuiet(since: at) }
    }

    private func flushWhenQuiet(since first: Date) async {
        while true {
            let due = min(lastAt.addingTimeInterval(Interval.quiet), first.addingTimeInterval(Interval.limit))
            let wait = due.timeIntervalSince(now())
            guard wait > 0 else { break }
            await sleep(wait)
        }
        let work = collected
        collected = Collected()
        isFlushDue = false
        start(work)
    }

    private func start(_ work: Collected) {
        run(.settle, work.listed) { [actions] in await actions.settle($0) }
        if work.changesWallet || work.hasSynced {
            run(.balance, []) { [actions] _ in await actions.refreshBalance() }
        }
        guard work.changesWallet else { return }
        if !work.addresses.isEmpty {
            run(.receiveAddress, work.addresses) { [actions] in await actions.refreshReceiveAddress($0) }
        }
        if !work.newAddresses.isEmpty {
            run(.paidContacts, work.newAddresses) { [actions] in await actions.replacePaidContactAddresses($0) }
        }
        if work.hasHistory || work.hasUnlisted {
            run(.usedContacts, []) { [actions] _ in await actions.replaceUsedContactAddresses() }
        }
        if work.hasNews {
            run(.reconcile, []) { [actions] _ in await actions.reconcilePaykit() }
        }
    }

    private func run(_ job: Job, _ value: Set<String>, _ action: @escaping @Sendable (Set<String>) async -> Void) {
        if let next = running[job] {
            running[job] = .some((next ?? []).union(value))
            return
        }
        running[job] = .some(nil)
        Task {
            var value: Set<String>? = value
            while let current = value {
                await action(current)
                value = running[job] ?? nil
                running[job] = .some(nil)
            }
            running[job] = nil
        }
    }
}

/// Sets the contacts of incoming payments before their notice, which names the contact. The writes wait for work on
/// Paykit receipts that can ask a server, and the pump holds the wallet's events meanwhile: it waits `limit` at most,
/// and not at all for a second payment while the first is still waiting.
@MainActor
final class OnchainContactAttribution {
    static let shared = OnchainContactAttribution()

    private let limit: Duration
    private var isLate = false

    init(limit: Duration = .seconds(2)) {
        self.limit = limit
    }

    func run(_ work: @escaping @Sendable () async -> Void) async {
        let task = Task { await work() }
        guard !isLate, await task.value(within: limit) == nil, !isLate else { return }
        isLate = true
        Task {
            await task.value
            isLate = false
        }
    }
}
