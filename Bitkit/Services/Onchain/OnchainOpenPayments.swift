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
    /// The newer payment the user made with the same coins, noted before it was sent, with its retries and fee bumps.
    var replacedBy: [String] = []
    /// `replacedBy` can go through or did, so only one of the two can. Only the wallet's records tell that.
    var isReplaced = false
}

/// Whom an open payment goes to, as far as this phone knows.
struct OnchainOpenPaymentRecipient: Equatable, Sendable {
    var requestIds: Set<PaykitPaymentRequest.ID> = []
    var addresses: [String] = []
    /// The public keys of contacts.
    var contacts: [String] = []

    func isAt(_ address: String?) -> Bool {
        guard let address = address.map(OnchainSpender.comparable) else { return false }
        return addresses.map(OnchainSpender.comparable).contains(address)
    }
}

/// The records that tell which payments are open could not be read.
struct OnchainOpenPaymentsUnreadable: Error {}

/// A payment request that an allowance left to the user, because the payment `txid` was open. On this phone only.
struct OnchainHeldRequest: Codable, Equatable {
    var requestId: PaykitPaymentRequest.ID
    var txid: String
}

/// A payment request whose payment `txids` the user replaced by `byTxid`, so that its proof can name a transaction that
/// never confirms. On this phone only.
struct OnchainReplacedRequest: Codable, Equatable {
    var requestId: PaykitPaymentRequest.ID
    var txids: [String]
    var byTxid: String
}

/// A payment about to be made, to compare with the open ones.
struct OnchainNewPayment: Equatable, Sendable {
    /// Also the on-chain address inside a unified invoice.
    var address: String?
    /// The public key of the contact it goes to.
    var contact: String?
    var requestId: PaykitPaymentRequest.ID?
    /// The name of the contact on the review.
    var recipientName: String?
    /// An on-chain payment from Savings, for which bitkit-core has its own rules.
    var isFromSavings = false
    /// Whether it can spend the coins of a dropped payment, so that only one of the two goes through.
    var mayReplace = true

    /// Whether an answer about `other` counts for this one. A name can load or change meanwhile.
    func isSame(as other: OnchainNewPayment) -> Bool {
        address == other.address && contact == other.contact && requestId == other.requestId && isFromSavings == other.isFromSavings
    }
}

/// A dropped payment, with the coins of its newest transaction and of those before it where they are known.
struct OnchainReplaceablePayment: Equatable {
    var txids: [String]
    var coins: Set<OnchainOutpoint>
    var earlierCoins: [Set<OnchainOutpoint>?] = []

    /// Whether no transaction of it can confirm beside one that spends `inputs`. The newest has every coin of the ones
    /// before it, so all of its coins do for those too.
    func isReplaced(by inputs: Set<OnchainOutpoint>) -> Bool {
        inputs.isSuperset(of: coins) || ([coins] + earlierCoins).allSatisfy { $0.map { !$0.isDisjoint(with: inputs) } ?? false }
    }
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
        var replacedBy: [String]?
    }

    static let storedKey = "onchainOpenPayments"
    /// Whether the list was read with the wallet's records since the wallet was set up.
    static let wasReadKey = "onchainOpenPaymentsRead"
    static let heldRequestsKey = "onchainHeldRequests"
    static let requestsPaidByHandKey = "onchainRequestsPaidByHand"
    static let replacedRequestsKey = "onchainReplacedRequests"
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
    private var running: Task<Bool, Never>?
    private var next: Task<Bool, Never>?
    private var hasRead = false

    init(environment: OnchainOpenPaymentsEnvironment = .live, defaults: UserDefaults = .standard) {
        self.environment = environment
        self.defaults = defaults
        current = (Self.stored(in: defaults) ?? []).map(Self.unread)
        subject = CurrentValueSubject(current)
    }

    var list: [OnchainOpenPayment] {
        lock.withLock { current }
    }

    var publisher: AnyPublisher<[OnchainOpenPayment], Never> {
        subject.eraseToAnyPublisher()
    }

    /// The newest transactions of the dropped payments in the list.
    var droppedTxids: Set<String> {
        Set(list.filter { $0.state == .dropped }.map(\.txid))
    }

    /// The list, read first when that was never done.
    func known() async -> [OnchainOpenPayment] {
        if !lock.withLock({ hasRead }) {
            await refresh()
        }
        return list
    }

    /// The coins `txid` spends, nil when its inputs are not stored.
    func coins(of txid: String) async -> Set<OnchainOutpoint>? {
        guard let inputs = await environment.details(txid)?.inputs, !inputs.isEmpty else { return nil }
        return Set(inputs.map { OnchainOutpoint(txid: $0.txid, vout: $0.vout).lowercased })
    }

    /// The address type of a coin, nil when the transaction it came from does not tell it.
    func type(of coin: OnchainOutpoint) async -> AddressType? {
        await OnchainSpentTypes.type(of: coin, details: environment.details)
    }

    /// Reads the list again and returns when that is done. Calls made while a read runs share the one that follows it.
    ///
    /// Returns whether the list is known: the journal was read, and the wallet's records or their stored copy. A copy does
    /// not do before the first read of the records, nor when it has a note of a replacement, which only they can confirm.
    @discardableResult
    func refresh() async -> Bool {
        let task = lock.withLock {
            if let next {
                return next
            }
            let before = running
            let task = Task {
                _ = await before?.value
                self.lock.withLock {
                    self.running = self.next
                    self.next = nil
                }
                return await self.read()
            }
            next = task
            return task
        }
        return await task.value
    }

    /// For another wallet, and when this one is wiped.
    func clear() {
        lock.withLock {
            clears += 1
            for key in [Self.storedKey, Self.wasReadKey, Self.heldRequestsKey, Self.requestsPaidByHandKey, Self.replacedRequestsKey] {
                defaults.removeObject(forKey: key)
            }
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
    /// contact's key tell; an amount, a note and a Lightning invoice do not. Transfers are left out, and a payment that
    /// a newer one replaces, as far as the wallet's records tell.
    func conflict(with payment: OnchainNewPayment) async -> OnchainPaymentConflict {
        _ = await known()
        return await (try? conflict(with: payment, isUnattended: false)) ?? .none
    }

    /// `conflict` for a payment that nobody sees, from records read now. Throws when something it asks cannot be read:
    /// that never counts as nothing open.
    func unattendedConflict(with payment: OnchainNewPayment) async throws -> OnchainPaymentConflict {
        guard await refresh() else { throw OnchainOpenPaymentsUnreadable() }
        return try await conflict(with: payment, isUnattended: true)
    }

    private func conflict(with payment: OnchainNewPayment, isUnattended: Bool) async throws -> OnchainPaymentConflict {
        let attempt = try await Self.read(isUnattended, or: nil) { try await environment.attempt() }
        var unknown: OnchainOpenPayment?
        var isOther = false
        for open in list where !open.isTransfer && !open.isReplaced {
            switch try await compare(payment, with: recipient(of: open, attempt: attempt, isUnattended: isUnattended)) {
            case .same: return .same(open)
            case .unknown: unknown = unknown ?? open
            case .other: isOther = true
            }
        }
        return unknown.map { .unknown($0) } ?? (isOther ? .other : .none)
    }

    /// The dropped payments to the person of `payment` whose send is closed and that no newer one replaces, newest first.
    func dropped(toPersonOf payment: OnchainNewPayment) async -> [OnchainOpenPayment] {
        var found: [OnchainOpenPayment] = []
        for open in list where open.state == .dropped && open.source == .entry && !open.isTransfer && !open.isReplaced {
            if await compare(payment, with: recipient(of: open)) == .same {
                found.append(open)
            }
        }
        return found
    }

    /// The dropped payments to the person of `payment` that it can replace. The one that is asked about comes first; when
    /// that one cannot be replaced there is none. bitkit-core has its own rule for a payment to the same address.
    func replaceable(by payment: OnchainNewPayment) async -> [OnchainReplaceablePayment] {
        guard payment.isFromSavings, payment.mayReplace, case let .same(asked) = await conflict(with: payment) else { return [] }
        var found: [OnchainReplaceablePayment] = []
        for open in await dropped(toPersonOf: payment) {
            guard await !recipient(of: open).isAt(payment.address), let coins = await coins(of: open.txid) else { continue }
            var replaceable = OnchainReplaceablePayment(txids: open.txids, coins: coins)
            for txid in open.txids where txid != open.txid {
                await replaceable.earlierCoins.append(self.coins(of: txid))
            }
            found.append(replaceable)
        }
        return found.first?.txids.contains(asked.txid) == true ? found : []
    }

    /// The newest open transfer to Spending. The funding of a Spark exit is none.
    func openTransfer() async -> OnchainOpenPayment? {
        let payments = await known()
        let attempt = try? await environment.attempt()
        for open in payments where open.isTransfer {
            if let attempt, Self.isAttempt(attempt, open), attempt.orderId != nil || attempt.isSparkFunding {
                return open
            }
            for txid in open.txids {
                if let activity = try? await environment.activity(txid), activity.isTransfer {
                    return open
                }
            }
        }
        return nil
    }

    // MARK: - Notes

    /// Notes at the open payment with `txids` that the user made another payment instead. Returns the transactions of what had
    /// no such note yet, for `unmarkAnotherMade`.
    @discardableResult
    func markAnotherMade(txids: [String]) -> [String] {
        var added: [String] = []
        mark(txids) {
            if !$0.isAnotherMade {
                added += $0.txids
            }
            $0.isAnotherMade = true
        }
        return added
    }

    /// Takes the note of `markAnotherMade` back, as the other payment was not made.
    func unmarkAnotherMade(txids: [String]) {
        mark(txids) { $0.isAnotherMade = false }
    }

    /// Notes at the open payment with `txids` that `txid`, which is about to be sent, spends its coins.
    func markReplaced(txids: [String], by txid: String) {
        mark(txids) {
            $0.replacedBy = [txid.lowercased()]
            $0.isReplaced = true
        }
    }

    private func mark(_ txids: [String], _ change: (inout OnchainOpenPayment) -> Void) {
        lock.withLock {
            let indices = current.indices.filter { !Set(current[$0].txids).isDisjoint(with: txids) }
            guard !indices.isEmpty else { return }
            for index in indices {
                change(&current[index])
            }
            store(current)
        }
        publish()
    }

    /// Notes that an allowance left the request to the user because `payment` was open. The latest note counts.
    func noteHeldRequest(_ requestId: PaykitPaymentRequest.ID, for payment: OnchainOpenPayment) {
        changeNotes(Self.heldRequestsKey) { (notes: inout [OnchainHeldRequest]) in
            notes.removeAll { $0.requestId == requestId }
            notes.append(OnchainHeldRequest(requestId: requestId, txid: payment.txid))
        }
    }

    /// The payment that was open when an allowance left the request to the user.
    func heldRequestTxid(_ requestId: PaykitPaymentRequest.ID) -> String? {
        lock.withLock { (notes(Self.heldRequestsKey) as [OnchainHeldRequest]).first { $0.requestId == requestId }?.txid }
    }

    /// Forgets the notes of held requests that are not `pending` any more: paid, expired or rejected.
    func keepHeldRequests(_ pending: Set<PaykitPaymentRequest.ID>) {
        changeNotes(Self.heldRequestsKey) { (notes: inout [OnchainHeldRequest]) in
            notes.removeAll { !pending.contains($0.requestId) }
        }
    }

    /// Notes that only the user pays the request, for one that cannot be marked so at Paykit now.
    func notePaidByHand(_ requestId: PaykitPaymentRequest.ID) {
        changeNotes(Self.requestsPaidByHandKey, keepsUnreadable: true) { (notes: inout [PaykitPaymentRequest.ID]) in
            if !notes.contains(requestId) {
                notes.append(requestId)
            }
        }
    }

    /// Throws when the notes cannot be read: each request may then be one the user took over.
    func isPaidByHand(_ requestId: PaykitPaymentRequest.ID) throws -> Bool {
        try lock.withLock { try (storedNotes(Self.requestsPaidByHandKey) as [PaykitPaymentRequest.ID]).contains(requestId) }
    }

    /// Forgets the notes of requests that have `ended`. One that is only being paid can come back, so its note stays.
    func forgetPaidByHand(_ ended: Set<PaykitPaymentRequest.ID>) {
        changeNotes(Self.requestsPaidByHandKey, keepsUnreadable: true) { (notes: inout [PaykitPaymentRequest.ID]) in
            notes.removeAll(where: ended.contains)
        }
    }

    /// Notes that the payment `txids` of the request is replaced by `txid`. The latest note of a request counts.
    func noteReplacedRequest(_ requestId: PaykitPaymentRequest.ID, txids: [String], by txid: String) {
        changeNotes(Self.replacedRequestsKey) { (notes: inout [OnchainReplacedRequest]) in
            notes.removeAll { $0.requestId == requestId }
            notes.append(OnchainReplacedRequest(requestId: requestId, txids: txids, byTxid: txid.lowercased()))
        }
    }

    private func notes<Note: Decodable>(_ key: String) -> [Note] {
        (try? storedNotes(key)) ?? []
    }

    private func storedNotes<Note: Decodable>(_ key: String) throws -> [Note] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return try JSONDecoder().decode([Note].self, from: data)
    }

    /// With `keepsUnreadable`, notes that cannot be read are left as they are, so that their reader still finds out.
    private func changeNotes<Note: Codable & Equatable>(_ key: String, keepsUnreadable: Bool = false, _ change: (inout [Note]) -> Void) {
        lock.withLock {
            do {
                let before: [Note] = keepsUnreadable ? try storedNotes(key) : notes(key)
                var after = before
                change(&after)
                guard after != before else { return }
                try defaults.set(JSONEncoder().encode(after), forKey: key)
            } catch {
                Logger.error("Failed to store a note of a request: \(OnchainWalletService.redacted(error))", context: Self.context)
            }
        }
    }

    // MARK: - Comparing

    private enum Comparison {
        case same, unknown, other
    }

    func recipient(of open: OnchainOpenPayment) async -> OnchainOpenPaymentRecipient {
        await (try? recipient(of: open, attempt: try? environment.attempt(), isUnattended: false)) ?? OnchainOpenPaymentRecipient()
    }

    /// The activity of the last of the transactions that has one.
    func activity(ofAny txids: [String]) async -> OnchainActivity? {
        for txid in txids.reversed() {
            if let activity = try? await environment.activity(txid) {
                return activity
            }
        }
        return nil
    }

    /// The journal's attempt when it is this payment.
    func attempt(of open: OnchainOpenPayment) async -> OnchainSendAttempt? {
        guard let attempt = try? await environment.attempt(), Self.isAttempt(attempt, open) else { return nil }
        return attempt
    }

    private func recipient(
        of open: OnchainOpenPayment, attempt: OnchainSendAttempt?, isUnattended: Bool
    ) async throws -> OnchainOpenPaymentRecipient {
        let attempt = attempt.flatMap { Self.isAttempt($0, open) ? $0 : nil }
        var recipient = OnchainOpenPaymentRecipient()
        recipient.requestIds = try await Self.read(isUnattended, or: []) { try await environment.requestIds(Set(open.txids)) }
        if let requestId = attempt?.requestId {
            recipient.requestIds.insert(requestId)
        }
        // The address, the contact and the proof can hang on any version of the payment
        recipient.addresses = [attempt?.address].compactMap { $0 }
        recipient.contacts = [attempt?.followupContext?.contact].compactMap { $0 } + recipient.requestIds.map(\.counterparty)
        for txid in open.txids {
            guard let activity = try await Self.read(isUnattended, or: nil, { try await environment.activity(txid) }) else { continue }
            recipient.addresses.append(activity.address)
            recipient.contacts += [activity.contact].compactMap { $0 }
        }
        return recipient
    }

    private func compare(_ payment: OnchainNewPayment, with recipient: OnchainOpenPaymentRecipient) -> Comparison {
        if let requestId = payment.requestId, recipient.requestIds.contains(requestId) {
            return .same
        }
        if recipient.isAt(payment.address) {
            return .same
        }
        guard let contact = payment.contact, !recipient.contacts.isEmpty else { return .unknown }
        return recipient.contacts.contains { PubkyPublicKeyFormat.matches($0, contact) } ? .same : .other
    }

    /// What cannot be read counts as `fallback`, but for a payment that nobody sees.
    private static func read<Value>(
        _ isUnattended: Bool, or fallback: Value, _ body: () async throws -> Value
    ) async throws -> Value {
        do {
            return try await body()
        } catch {
            if isUnattended {
                throw error
            }
            return fallback
        }
    }

    // MARK: - Reading

    private func read() async -> Bool {
        let (began, listed) = lock.withLock {
            hasRead = true
            return (clears, current)
        }
        let isSameWallet = await environment.sameWallet()
        let attempt: OnchainSendAttempt?
        do {
            attempt = try await environment.attempt().flatMap { $0.status.blocksNewSend && $0.txid != nil ? $0 : nil }
        } catch {
            Logger.warn(
                "Kept the open payments, the send journal could not be read: \(OnchainWalletService.redacted(error))", context: Self.context
            )
            return false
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
        let isKnown = lock.withLock {
            guard clears == began, isSameWallet() else { return false }
            let payments = found.map { payment in
                var payment = payment
                let noted = current.filter { !Set($0.txids).isDisjoint(with: payment.txids) }
                // Not from the list as this read began: the note may have been taken back since
                payment.isAnotherMade = noted.contains(where: \.isAnotherMade)
                payment.replacedBy = noted.map(\.replacedBy).first { !$0.isEmpty } ?? payment.replacedBy
                guard listed.contains(where: { $0.replacedBy == payment.replacedBy && !Set($0.txids).isDisjoint(with: payment.txids) }) else {
                    // Noted while this read ran, so the journal may have been read before it had the newer payment
                    payment.isReplaced = entries != nil && !payment.replacedBy.isEmpty
                    return payment
                }
                (payment.replacedBy, payment.isReplaced) = Self.replacement(payment.replacedBy, entries: entries, attempt: attempt)
                return payment
            }
            current = payments
            guard entries != nil else {
                return defaults.bool(forKey: Self.wasReadKey) && Self.stored(in: defaults) != nil && payments.allSatisfy(\.replacedBy.isEmpty)
            }
            store(payments)
            defaults.set(true, forKey: Self.wasReadKey)
            return true
        }
        publish()
        return isKnown
    }

    /// The transactions of the payment noted as `noted`, and whether one of them can go through or did. None without a
    /// record while the journal does not have it: it was never sent, or a record of it has ended. While the wallet's
    /// records cannot be read the note stays and says nothing.
    private static func replacement(
        _ noted: [String], entries: [OnchainBroadcastEntry]?, attempt: OnchainSendAttempt?
    ) -> (txids: [String], canGoThrough: Bool) {
        guard !noted.isEmpty, let entries else { return (noted, false) }
        // A retry need not name the transaction it stands for, and the journal forgets both once the payment is closed
        let candidates = attempt.map(\.orderedCandidates).flatMap { Set($0).isDisjoint(with: noted) ? nil : $0 } ?? []
        var txids = noted + candidates.filter { !noted.contains($0) }
        var grew = true
        while grew {
            let more = entries.filter { $0.replacesTxid.map(txids.contains) == true && !txids.contains($0.txid) }.map(\.txid)
            txids += more
            grew = !more.isEmpty
        }
        let own = entries.filter { txids.contains($0.txid) }
        guard let newest = candidates.last else { return own.isEmpty ? ([], false) : (txids, own.contains { $0.state != .dropped }) }
        return (txids, own.contains { $0.state != .dropped } || !own.contains { $0.txid == newest })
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
            txids: stored.txids, txid: stored.txids.last ?? "", state: .unknown, source: .entry, isAnotherMade: stored.isAnotherMade,
            replacedBy: stored.replacedBy ?? []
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

    /// Nil when there is a copy that does not decode.
    private static func stored(in defaults: UserDefaults) -> [Stored]? {
        guard let data = defaults.data(forKey: storedKey) else { return [] }
        return (try? JSONDecoder().decode([Stored].self, from: data))?.filter { !$0.txids.isEmpty }
    }

    private func store(_ payments: [OnchainOpenPayment]) {
        guard !payments.isEmpty else { return defaults.removeObject(forKey: Self.storedKey) }
        do {
            // The newest tracked version last, which is the one the list names until the wallet is open
            let stored = payments.map { payment in
                Stored(
                    txids: payment.txids.filter { $0 != payment.txid } + [payment.txid], isAnotherMade: payment.isAnotherMade,
                    replacedBy: payment.replacedBy
                )
            }
            try defaults.set(JSONEncoder().encode(stored), forKey: Self.storedKey)
        } catch {
            Logger.error("Failed to store the open payments: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
    }
}
