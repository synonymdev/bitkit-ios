import Foundation
import os
import Paykit

/// One answer of the wallet for all who ask it for the same, as the lists, the bell and the request sheet do when they hear of news:
/// it takes one call after the other, and with a long history each of these takes seconds. The answer is kept until `expire` tells that
/// something can have changed it.
final class PaykitSharedRead<Value: Sendable>: @unchecked Sendable {
    private struct Answer {
        let id: UUID
        weak var wallet: AnyObject?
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
        let task = lock.withLock {
            if let answer, answer.wallet === wallet {
                return answer.task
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
            answer = Answer(id: id, wallet: wallet, task: task)
            return task
        }
        return try await task.value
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

/// What the open wallet lists, for all that may go by what it listed since the last change. A payment never does, it asks the wallet
/// itself.
final class PaykitWalletReads: Sendable {
    static let shared = PaykitWalletReads()

    private let oneTime = PaykitSharedRead<OneTimeRequestList> { $0.leftOut == 0 }
    private let recurring = PaykitSharedRead<RecurringRequestList> { $0.leftOut == 0 }
    private let payments = PaykitSharedRead<[PaymentEntry]>()
    private let blocked = PaykitSharedRead<[Data]>()
    private let expired = OSAllocatedUnfairLock(initialState: 0)

    /// How often something may have changed so far.
    var changes: Int {
        expired.withLock { $0 }
    }

    func requests(of wallet: PaykitRequestReading) async throws -> OneTimeRequestList {
        try await oneTime.value(of: wallet as AnyObject) { try await wallet.requests() }
    }

    func recurringRequests(of wallet: PaykitRequestsWallet) async throws -> RecurringRequestList {
        try await recurring.value(of: wallet as AnyObject) { try await wallet.recurringRequests() }
    }

    func payments(of wallet: PaykitRequestsWallet) async throws -> [PaymentEntry] {
        try await payments.value(of: wallet as AnyObject) { try await wallet.payments() }
    }

    func blockedCounterparties(of wallet: PaykitIdentityWallet) async throws -> [Data] {
        try await blocked.value(of: wallet as AnyObject) { try await wallet.blockedCounterparties() }
    }

    /// The wallet can list something else from now on. No screen reloads for that alone.
    func expire() {
        payments.expire()
        expireAllButPayments()
        // Counted last, so a list asked for after it isn't one read before.
        expired.withLock { $0 += 1 }
    }

    /// After a call that can have changed anything but the payments, which take the longest to read.
    func expireAllButPayments() {
        oneTime.expire()
        recurring.expire()
        blocked.expire()
    }

    /// Runs a call that can change what the wallet lists, also when it fails.
    func changing<T>(_ call: () async throws -> T) async rethrows -> T {
        defer { expire() }
        return try await call()
    }
}
