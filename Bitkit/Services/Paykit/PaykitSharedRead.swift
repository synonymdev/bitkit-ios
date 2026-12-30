import Foundation
import os
import Paykit

extension Date {
    /// The time to go by for a read that began at this one and ended at `end`. When the clock was set back meanwhile, nothing tells how
    /// long ago the read began, so it says nothing of what passed since.
    func readTime(endedAt end: Date) -> Date {
        self > end ? .distantPast : self
    }
}

/// One answer of the wallet for all who ask it for the same, as the lists, the bell and the request sheet do when they hear of news:
/// it takes one call after the other, and with a long history each of these takes seconds. The answer is kept until `expire` tells that
/// something can have changed it.
final class PaykitSharedRead<Value: Sendable>: @unchecked Sendable {
    private struct Answer {
        let id: UUID
        weak var wallet: AnyObject?
        var began: Date
        let task: Task<Value, Error>
    }

    /// Whether an answer holds all there is. One that doesn't is only for those who asked while it was read.
    private let isWhole: @Sendable (Value) -> Bool
    private let lock = NSLock()
    private var answer: Answer?

    init(isWhole: @escaping @Sendable (Value) -> Bool = { _ in true }) {
        self.isWhole = isWhole
    }

    func value(of wallet: AnyObject, _ read: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await timed(of: wallet, read).value
    }

    /// The answer with when its read began, as it says nothing of what came since. With a `deadline` that passed by `now`, one that began
    /// before it isn't given.
    func timed(
        of wallet: AnyObject, since deadline: Date? = nil, now: @autoclosure () -> Date = Date(),
        _ read: @escaping @Sendable () async throws -> Value
    ) async throws -> (value: Value, began: Date) {
        let given = lock.withLock {
            let now = now()
            if var kept = answer, kept.wallet === wallet {
                if kept.began > now {
                    // The clock was set back since, so nothing tells how long ago that was.
                    kept.began = .distantPast
                    answer = kept
                }
                if deadline.map({ $0 <= kept.began }) ?? true {
                    return kept
                }
            }
            let id = UUID()
            let task = Task {
                do {
                    let value = try await read()
                    if !isWhole(value) {
                        drop(id)
                    }
                    return value
                } catch {
                    drop(id)
                    throw error
                }
            }
            let new = Answer(id: id, wallet: wallet, began: now, task: task)
            answer = new
            return new
        }
        let value = try await given.task.value
        return lock.withLock {
            let began = given.began.readTime(endedAt: now())
            // For who asks later as well.
            if began != given.began, answer?.id == given.id {
                answer?.began = began
            }
            return (value, began)
        }
    }

    /// Who asks from now on gets a new answer. One still being read began before the change, so it is only for those who wait for it.
    func expire() {
        lock.withLock { answer = nil }
    }

    private func drop(_ id: UUID) {
        lock.withLock {
            if answer?.id == id {
                answer = nil
            }
        }
    }
}

/// A list of what the wallet holds. It isn't complete after a restore until the wallet first read all from its server, and for a moment
/// after its certificate was renewed: others can be missing then, and an entry can be behind.
protocol PaykitRecordList {
    var leftOut: UInt64 { get }
    var complete: Bool { get }
}

extension OneTimeRequestList: PaykitRecordList {}
extension RecurringRequestList: PaykitRecordList {}
extension PayeeActivityList: PaykitRecordList {}
extension AllowanceList: PaykitRecordList {}

extension PaykitRecordList {
    /// Whether what it lacks isn't there.
    var isWhole: Bool {
        complete && leftOut == 0
    }

    /// Why nothing is decided by a list that isn't complete, nil for one that is. The wallet of a phone that another one took over
    /// lists nothing more.
    var refusal: PaykitRequestsError? {
        guard !complete else { return nil }
        return PaykitWalletPause.shared.stands ? .walletPaused : .recordsNotListed
    }

    /// The list, for all but the screens. Throws unless it is complete.
    func listed() throws -> Self {
        if let refusal {
            throw refusal
        }
        return self
    }
}

extension AllowanceList {
    /// Whether it lacks none but those this wallet can never read, which pay nothing. Enough to set a new Allowance or let one start.
    /// Only `isWhole` says of a certain one that it isn't there.
    var hasAllThatOpen: Bool {
        complete && leftOut == neverOpen
    }
}

/// What a screen shows of a list, also while that isn't complete.
struct PaykitShownList<Entry: Sendable>: Sendable {
    let entries: [Entry]
    /// As `PaykitRecordList.refusal`, or why others that belong in the list can't be read.
    let refusal: Error?
    /// As `PaykitRecordList.isWhole`.
    let isWhole: Bool

    init(entries: [Entry], refusal: Error?, isWhole: Bool = true) {
        self.entries = entries
        self.refusal = refusal
        self.isWhole = isWhole && refusal == nil
    }

    func listed() throws -> [Entry] {
        if let refusal {
            throw refusal
        }
        return entries
    }
}

/// What the open wallet lists, for all that may go by what it listed since the last change. A payment never does, it asks the wallet
/// itself. Only the calls for the screens answer with a list that isn't complete.
final class PaykitWalletReads: Sendable {
    static let shared = PaykitWalletReads()

    private let oneTime = PaykitSharedRead<OneTimeRequestList> { $0.isWhole }
    private let recurring = PaykitSharedRead<RecurringRequestList> { $0.isWhole }
    private let payments = PaykitSharedRead<[PaymentEntry]>()
    private let activity = PaykitSharedRead<PayeeActivityList> { $0.isWhole }
    private let blocked = PaykitSharedRead<[Data]>()
    /// Whom the user blocked as last read, which another app of theirs can change.
    private let denied = OSAllocatedUnfairLock<Set<Data>?>(initialState: nil)
    private let expired = OSAllocatedUnfairLock(initialState: 0)

    /// How often something may have changed so far.
    var changes: Int {
        expired.withLock { $0 }
    }

    func requests(of wallet: PaykitRequestReading) async throws -> OneTimeRequestList {
        try await shownRequests(of: wallet).value.listed()
    }

    func shownRequests(
        of wallet: PaykitRequestReading, now: @autoclosure () -> Date = Date()
    ) async throws -> (value: OneTimeRequestList, began: Date) {
        try await oneTime.timed(of: wallet as AnyObject, now: now()) { try await wallet.requests() }
    }

    func recurringRequests(of wallet: PaykitRequestsWallet) async throws -> RecurringRequestList {
        try await shownRecurringRequests(of: wallet).value.listed()
    }

    func shownRecurringRequests(
        of wallet: PaykitRequestsWallet, since deadline: Date? = nil, now: @autoclosure () -> Date = Date()
    ) async throws -> (value: RecurringRequestList, began: Date) {
        try await recurring.timed(of: wallet as AnyObject, since: deadline, now: now()) { try await wallet.recurringRequests() }
    }

    func payments(of wallet: PaykitRequestsWallet) async throws -> [PaymentEntry] {
        try await payments.value(of: wallet as AnyObject) { try await wallet.payments() }
    }

    func activity(of wallet: PaykitRequestsWallet) async throws -> PayeeActivityList {
        try await shownActivity(of: wallet).listed()
    }

    func shownActivity(
        of wallet: PaykitRequestsWallet, since deadline: Date? = nil, now: @autoclosure () -> Date = Date()
    ) async throws -> PayeeActivityList {
        try await activity.timed(of: wallet as AnyObject, since: deadline, now: now()) { try await wallet.payeeActivity() }.value
    }

    func blockedCounterparties(of wallet: PaykitIdentityWallet) async throws -> [Data] {
        try await blocked.value(of: wallet as AnyObject) { [denied] in
            let peers = try await wallet.blockedCounterparties()
            denied.withLock { $0 = Set(peers) }
            return peers
        }
    }

    /// The wallet can list something else from now on. No screen reloads for that alone.
    func expire() {
        payments.expire()
        expireAllButPayments()
    }

    /// After a call that can have changed anything but the payments, which take the longest to read.
    func expireAllButPayments() {
        oneTime.expire()
        recurring.expire()
        activity.expire()
        blocked.expire()
        // Counted last, so a list asked for after it isn't one read before.
        expired.withLock { $0 += 1 }
    }

    /// After a read of the deny list for something else, as what is listed goes by whom the user blocked.
    func denyListRead(_ peers: [Data]) {
        let isChanged = denied.withLock { last in
            defer { last = Set(peers) }
            return last != nil && last != Set(peers)
        }
        if isChanged {
            expireAllButPayments()
        }
    }

    /// Runs a call that can change what the wallet lists, also when it fails.
    func changing<T>(_ call: () async throws -> T) async rethrows -> T {
        defer { expire() }
        return try await call()
    }
}
