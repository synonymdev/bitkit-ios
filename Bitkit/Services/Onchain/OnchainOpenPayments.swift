import BitkitCore
import Combine
import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// A payment from the on-chain wallet that was signed and handed over, and that no server is known to have: its answer
/// was lost, or the network dropped it. It can still arrive.
struct OnchainOpenPayment: Equatable, Sendable {
    enum State: Sendable {
        case unknown
        case dropped
    }

    enum Source: Sendable {
        /// The wallet's own record alone.
        case entry
        /// The send journal's open attempt, with or without a record.
        case attempt
    }

    /// Every transaction of the payment, in lower case. They share coins, so at most one confirms.
    var txids: [String]
    /// The newest one the wallet tracks. `state` is its state.
    var txid: String
    var state: State
    var source: Source
    /// A transfer to Spending or the funding of a Spark exit: it pays nobody else.
    var isTransfer = false
    /// The user paid somebody anew instead of waiting for this one.
    var isAnotherMade = false
}

/// A payment about to be made, to compare with the open ones.
struct OnchainNewPayment: Equatable, Sendable {
    /// Also the on-chain address inside a unified invoice.
    var address: String?
    /// The public key of the contact it goes to.
    var contact: String?
    var requestId: PaykitPaymentRequest.ID?
}

/// Whether a new payment may pay what an open one still can.
enum OnchainPaymentConflict: Equatable, Sendable {
    case none
    /// Every open payment goes to somebody else.
    case other
    case unknown(OnchainOpenPayment)
    case same(OnchainOpenPayment)
}

/// Where the open payments are read from.
struct OnchainOpenPaymentsEnvironment: Sendable {
    var entries: @Sendable () async throws -> [OnchainBroadcastEntry]
    /// The wallet's attempt in the send journal.
    var attempt: @Sendable () async throws -> OnchainSendAttempt?
    var activity: @Sendable (_ txid: String) async throws -> OnchainActivity?
    var details: @Sendable (_ txid: String) async -> BitkitCore.TransactionDetails?
    /// The funding addresses of the wallet's Spark exits.
    var exitAddresses: @Sendable () -> Set<String>
    /// The requests whose stored proof names one of the transactions.
    var requestIds: @Sendable (_ txids: Set<String>) async throws -> Set<PaykitPaymentRequest.ID>
    /// Answers whether the wallet is still the one it was when this was called, see `WipeCoordinator.notWipedSinceNow`.
    var sameWallet: @MainActor @Sendable () -> @Sendable () -> Bool

    static let live = OnchainOpenPaymentsEnvironment(
        entries: { try await OnchainWallets.sending.pendingBroadcasts() },
        attempt: {
            let walletId = OnchainSendAttemptService.walletId(index: OnchainWallets.sending.currentWalletIndex)
            return try await OnchainSendAttemptService.shared.unresolvedAttempt(walletId: walletId)
        },
        activity: { try await CoreService.shared.activity.getOnchainActivityByTxId(txid: $0) },
        details: OnchainWalletEnvironment.live.transactionDetails,
        exitAddresses: {
            SparkExitFundingRelease.storedExit(walletIndex: OnchainWallets.sending.currentWalletIndex)
                .map(SparkExitFundingRelease.fundingAddresses) ?? []
        },
        requestIds: { try await PaykitPaymentProofService.shared.requestIds(ofOnchainPayment: $0) },
        sameWallet: { WipeCoordinator.shared.notWipedSinceNow() }
    )
}

/// The open payments of the wallet, newest first. Read again after each sync and send, and when the journal changes.
///
/// Until the wallet is open the list is the one stored at the last read, with the journal's attempt. The wallet's
/// records replace it. A read that fails leaves the list as it is, but for the attempt.
final class OnchainOpenPayments: @unchecked Sendable {
    static let shared: OnchainOpenPayments = {
        let shared = OnchainOpenPayments()
        shared.journalChanges = OnchainSendAttemptStore.walletBackupDataChangedPublisher.sink { [weak shared] in
            Task { await shared?.refresh() }
        }
        return shared
    }()

    private struct Stored: Codable {
        var txids: [String]
        var isAnotherMade: Bool
    }

    static let storedKey = "onchainOpenPayments"
    private static let context = "OnchainOpenPayments"

    private let environment: OnchainOpenPaymentsEnvironment
    private let defaults: UserDefaults
    private let subject: CurrentValueSubject<[OnchainOpenPayment], Never>
    private var journalChanges: AnyCancellable?

    private let lock = NSLock()
    /// The list as it is now. The subject follows outside the lock, because a subscriber may call back in.
    private var current: [OnchainOpenPayment]
    /// Held while the subject sends, so that the list sent last is the newest one. The same thread may enter it again.
    private let sending = NSRecursiveLock()
    /// Counts the calls of `clear`, so that a read that began before one stores nothing after it.
    private var clears = 0
    private var running: Task<Void, Never>?
    private var next: Task<Void, Never>?

    init(environment: OnchainOpenPaymentsEnvironment = .live, defaults: UserDefaults = .standard) {
        self.environment = environment
        self.defaults = defaults
        current = Self.stored(in: defaults).map(Self.unread)
        subject = CurrentValueSubject(current)
    }

    var list: [OnchainOpenPayment] {
        lock.withLock { current }
    }

    var publisher: AnyPublisher<[OnchainOpenPayment], Never> {
        subject.eraseToAnyPublisher()
    }

    /// Reads the list again and returns when that is done. Calls made while a read runs share the one that follows it.
    func refresh() async {
        let task = lock.withLock {
            if let next {
                return next
            }
            let before = running
            let task = Task {
                await before?.value
                self.lock.withLock {
                    self.running = self.next
                    self.next = nil
                }
                await self.read()
            }
            next = task
            return task
        }
        await task.value
    }

    /// For another wallet, and when this one is wiped.
    func clear() {
        lock.withLock {
            clears += 1
            defaults.removeObject(forKey: Self.storedKey)
            current = []
        }
        publish()
    }

    private func publish() {
        sending.withLock {
            let payments = list
            if subject.value != payments {
                subject.send(payments)
            }
        }
    }

    /// Whether `payment` may pay what an open payment still can. Reads only what the phone has stored.
    ///
    /// An open payment that cannot be told apart from `payment` counts as `unknown`. A payment request, an address and a
    /// contact's key tell; an amount, a note and a Lightning invoice do not. Transfers are left out.
    func conflict(with payment: OnchainNewPayment) async -> OnchainPaymentConflict {
        let attempt = try? await environment.attempt()
        var unknown: OnchainOpenPayment?
        var isOther = false
        for open in list where !open.isTransfer {
            switch await compare(payment, with: open, attempt: attempt.flatMap { Self.isAttempt($0, open) ? $0 : nil }) {
            case .same: return .same(open)
            case .unknown: unknown = unknown ?? open
            case .other: isOther = true
            }
        }
        return unknown.map { .unknown($0) } ?? (isOther ? .other : .none)
    }

    // MARK: - Comparing

    private enum Comparison {
        case same, unknown, other
    }

    private func compare(_ payment: OnchainNewPayment, with open: OnchainOpenPayment, attempt: OnchainSendAttempt?) async -> Comparison {
        var requestIds = await (try? environment.requestIds(Set(open.txids))) ?? []
        if let requestId = attempt?.requestId {
            requestIds.insert(requestId)
        }
        if let requestId = payment.requestId, requestIds.contains(requestId) {
            return .same
        }
        // The address, the contact and the proof can hang on any version of the payment
        var addresses = [attempt?.address].compactMap { $0 }
        var contacts = [attempt?.followupContext?.contact].compactMap { $0 } + requestIds.map(\.counterparty)
        for txid in open.txids {
            guard let activity = try? await environment.activity(txid) else { continue }
            addresses.append(activity.address)
            contacts += [activity.contact].compactMap { $0 }
        }
        if let address = payment.address.map(OnchainSpender.comparable), addresses.map(OnchainSpender.comparable).contains(address) {
            return .same
        }
        guard let contact = payment.contact, !contacts.isEmpty else { return .unknown }
        return contacts.contains { PubkyPublicKeyFormat.matches($0, contact) } ? .same : .other
    }

    // MARK: - Reading

    private func read() async {
        let (began, listed) = lock.withLock { (clears, current) }
        let isSameWallet = await environment.sameWallet()
        let attempt: OnchainSendAttempt?
        do {
            attempt = try await environment.attempt().flatMap { $0.status.blocksNewSend && $0.txid != nil ? $0 : nil }
        } catch {
            Logger.warn(
                "Kept the open payments, the send journal could not be read: \(OnchainWalletService.redacted(error))", context: Self.context
            )
            return
        }
        let entries: [OnchainBroadcastEntry]?
        do {
            entries = try await environment.entries()
        } catch {
            Logger.debug("The wallet's own payments could not be read: \(OnchainWalletService.redacted(error))", context: Self.context)
            entries = nil
        }
        var payments: [OnchainOpenPayment]
        if let entries {
            payments = []
            for payment in Self.payments(entries: entries, attempt: attempt, known: listed.map(\.txids)) {
                if payment.source == .entry, await paysOwnWallet(payment, entries: entries) {
                    continue
                }
                payments.append(payment)
            }
        } else {
            payments = Self.withoutRecords(listed, attempt: attempt)
        }
        for index in payments.indices {
            // One that was closed can have been a transfer by its attempt alone
            if !payments[index].isTransfer {
                payments[index].isTransfer = await isTransfer(payments[index], attempt: attempt)
            }
        }
        let found = payments
        lock.withLock {
            guard clears == began, isSameWallet() else { return }
            let another = Set(current.filter(\.isAnotherMade).flatMap(\.txids))
            let payments = found.map { payment in
                var payment = payment
                payment.isAnotherMade = payment.isAnotherMade || !another.isDisjoint(with: payment.txids)
                return payment
            }
            if entries != nil {
                store(payments)
            }
            current = payments
        }
        publish()
    }

    /// The payments among the wallet's records, and the attempt. Records linked by the transaction they replace are
    /// versions of one payment, whose newest one says what became of it.
    ///
    /// - Parameter known: The transactions of each payment that was in the list.
    static func payments(
        entries: [OnchainBroadcastEntry], attempt: OnchainSendAttempt?, known: [[String]] = []
    ) -> [OnchainOpenPayment] {
        let releaseTxid = attempt?.releaseTxid?.lowercased()
        let entries = entries.filter { $0.kind != .cpfp && $0.txid != releaseTxid }.sorted { $0.createdAt < $1.createdAt }
        let byTxid = Dictionary(entries.map { ($0.txid, $0) }) { first, _ in first }

        // The first version of the payment that `entry` belongs to, as far as the records lead back
        func firstVersion(of entry: OnchainBroadcastEntry) -> String {
            var (first, seen) = (entry, Set([entry.txid]))
            while let replaced = first.replacesTxid {
                guard let before = byTxid[replaced], seen.insert(replaced).inserted else { return replaced }
                first = before
            }
            return first.txid
        }

        // Two bumps of one transaction are linked by it also when it has no record any more. Versions between which one
        // has none any more are linked by the list as it was before
        var versions: [(txids: [String], entries: [OnchainBroadcastEntry])] = []
        for entry in entries {
            let first = firstVersion(of: entry)
            let own = first == entry.txid ? [first] : [first, entry.txid]
            let before = known.filter { !Set($0).isDisjoint(with: own) }.flatMap { $0 }
            let txids = before + own.filter { !before.contains($0) }
            let linked = versions.indices.filter { !Set(versions[$0].txids).isDisjoint(with: txids) }
            var version = (txids: [String](), entries: [OnchainBroadcastEntry]())
            for index in linked {
                version.txids += versions[index].txids.filter { !version.txids.contains($0) }
                version.entries += versions[index].entries
            }
            version.txids += txids.filter { !version.txids.contains($0) }
            version.entries.append(entry)
            for index in linked.reversed() {
                versions.remove(at: index)
            }
            versions.append(version)
        }

        var found: [(payment: OnchainOpenPayment, createdAt: UInt64)] = []
        var candidates = attempt?.orderedCandidates ?? []
        for version in versions {
            // The newest is one that no other replaces. bitkit-core has the time in seconds only
            let replaced = Set(version.entries.compactMap(\.replacesTxid))
            if version.txids.contains(where: candidates.contains) {
                // One without a record is an older version too
                let heads = version.entries.map(\.txid).filter { !replaced.contains($0) }
                let others = version.txids.filter { !candidates.contains($0) }
                candidates = others.filter { !heads.contains($0) } + candidates + others.filter(heads.contains)
                continue
            }
            guard let newest = version.entries.max(by: {
                (replaced.contains($0.txid) ? 0 : 1, $0.createdAt, $0.replacesTxid == nil ? 0 : 1)
                    < (replaced.contains($1.txid) ? 0 : 1, $1.createdAt, $1.replacesTxid == nil ? 0 : 1)
            }), newest.state != .accepted else { continue }
            if newest.state == .unknown, version.entries.contains(where: { $0.state == .accepted }) {
                continue
            }
            found.append((
                OnchainOpenPayment(
                    txids: version.txids.filter { $0 != newest.txid } + [newest.txid], txid: newest.txid,
                    state: newest.state == .dropped ? .dropped : .unknown, source: .entry
                ),
                newest.createdAt
            ))
        }
        if let newest = candidates.last {
            let tracked = candidates.last { byTxid[$0] != nil }.flatMap { byTxid[$0] }
            found.append((
                OnchainOpenPayment(
                    txids: candidates, txid: tracked?.txid ?? newest, state: tracked?.state == .dropped ? .dropped : .unknown, source: .attempt
                ),
                // Without a record nothing newer can have been sent: the attempt holds every other send back
                tracked?.createdAt ?? .max
            ))
        }
        return found.sorted { $0.createdAt > $1.createdAt }.map(\.payment)
    }

    /// The list as it was, with the journal's attempt as it is now, while the wallet's records cannot be read.
    private static func withoutRecords(_ listed: [OnchainOpenPayment], attempt: OnchainSendAttempt?) -> [OnchainOpenPayment] {
        var payments = listed.map { payment in
            var payment = payment
            payment.source = .entry
            return payment
        }
        guard let candidates = attempt?.orderedCandidates, let newest = candidates.last else { return payments }
        guard let index = payments.firstIndex(where: { !Set($0.txids).isDisjoint(with: candidates) }) else {
            return [OnchainOpenPayment(txids: candidates, txid: newest, state: .unknown, source: .attempt)] + payments
        }
        payments[index].source = .attempt
        if !payments[index].txids.contains(newest) {
            payments[index].txid = newest
            payments[index].state = .unknown
        }
        payments[index].txids += candidates.filter { !payments[index].txids.contains($0) }
        return payments
    }

    private static func unread(_ stored: Stored) -> OnchainOpenPayment {
        OnchainOpenPayment(
            txids: stored.txids, txid: stored.txids.last ?? "", state: .unknown, source: .entry, isAnotherMade: stored.isAnotherMade
        )
    }

    private static func isAttempt(_ attempt: OnchainSendAttempt, _ payment: OnchainOpenPayment) -> Bool {
        !attempt.candidateTxids.isDisjoint(with: payment.txids)
    }

    /// The cancel of an attempt that is closed, or another payment to an own address: the wallet lost the fee and nothing
    /// else. A payment whose inputs and outputs are not stored counts as one to somebody else.
    private func paysOwnWallet(_ payment: OnchainOpenPayment, entries: [OnchainBroadcastEntry]) async -> Bool {
        guard let entry = entries.first(where: { $0.txid == payment.txid }), let fee = Int64(exactly: entry.feeSats),
              let details = await environment.details(payment.txid), !details.inputs.isEmpty, !details.outputs.isEmpty
        else { return false }
        return details.amountSats == -fee
    }

    private func isTransfer(_ payment: OnchainOpenPayment, attempt: OnchainSendAttempt?) async -> Bool {
        let exits = environment.exitAddresses()
        if let attempt, Self.isAttempt(attempt, payment),
           attempt.orderId != nil || attempt.isSparkFunding || (attempt.mayFundSparkExit && exits.contains(attempt.address))
        {
            return true
        }
        for txid in payment.txids {
            if let activity = try? await environment.activity(txid), activity.isTransfer || exits.contains(activity.address) {
                return true
            }
        }
        return false
    }

    // MARK: - Stored copy

    private static func stored(in defaults: UserDefaults) -> [Stored] {
        let stored = defaults.data(forKey: storedKey).flatMap { try? JSONDecoder().decode([Stored].self, from: $0) } ?? []
        return stored.filter { !$0.txids.isEmpty }
    }

    private func store(_ payments: [OnchainOpenPayment]) {
        guard !payments.isEmpty else { return defaults.removeObject(forKey: Self.storedKey) }
        do {
            // The newest tracked version last, which is the one the list names until the wallet is open
            let stored = payments.map { payment in
                Stored(txids: payment.txids.filter { $0 != payment.txid } + [payment.txid], isAnotherMade: payment.isAnotherMade)
            }
            try defaults.set(JSONEncoder().encode(stored), forKey: Self.storedKey)
        } catch {
            Logger.error("Failed to store the open payments: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
    }
}
