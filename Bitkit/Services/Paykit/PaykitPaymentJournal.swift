import Combine
import Foundation
import Paykit

/// One payment Paykit asked the wallet's method to make, saved before anything is submitted so a lookup answers
/// `Pending`, never nothing, from the moment `pay` starts and across restarts.
struct PaykitMethodAttempt: Codable, Equatable {
    enum Rail: String, Codable {
        case lightning, onchain, usdt
    }

    enum State: String, Codable {
        /// Saved before any submission; the rail may have been reached.
        case submitting
        case paid
        /// Definitively unpaid: the rail refused it before anything went out.
        case failed
    }

    let attemptId: String
    let endpoint: String
    let payload: String
    let amountValue: String
    let rail: Rail
    let createdAtMs: UInt64
    var state: State = .submitting
    /// The request, or the Billing Period of one, the payment is for; nil for a payment without a request.
    var paysFor: String?
    /// Who is paid; nil in one an older version began.
    var payee: Data?
    /// The identity that pays; nil in one an older version began.
    var payer: Data?
    /// The record, in hex, of the Allowance the payment is made under; nil for one the user makes.
    var allowance: String?
    /// The invoice paid, once known: the endpoint's own, or the one an LNURL gave.
    var bolt11: String?
    var paymentHash: String?
    var preimage: String?
    var txid: String?
    var paidAtMs: UInt64?
    /// The fee rate the user chose for an on-chain payment.
    var satsPerVbyte: UInt32?
    /// An on-chain payment made from the spending balance.
    var viaSpending = false
    /// The most an on-chain payment from spending may pay in fees, as the user reviewed it.
    var spendingFeeCapSats: UInt64?
    /// The provider of the Pubky Swap that pays it from spending, as the user reviewed it; nil when Spark withdraws it.
    var swapProvider: String?
    /// The most an on-chain payment from savings may pay in mining fees, as the user reviewed it.
    var savingsFeeCapSats: UInt64?
    /// The most a Lightning payment may pay in routing fees; nil when it has no limit of its own.
    var lightningFeeCapMsats: UInt64?
    /// The coins the user picked for a payment from savings, the only ones it spends; nil when the wallet picks them.
    var coins: [OnchainSendInput]?
    /// A payment of everything in savings.
    var sendMax: Bool?
    /// The tags the payment gets in the activity.
    var tags: [String]?
    /// The transaction a hardware wallet signed for this payment, the only one it is ever made with.
    var signedTransaction: PaykitSignedTransaction?
    /// The most a USDT payment may pay in fees, in atomic units, as the user reviewed it.
    var usdtFeeCap: UInt64?
    /// The USDT quote the user reviewed, the only one sent; nil when the payment is quoted as it is made.
    var reviewedUsdtQuoteId: String?
    /// The USDT quote sent, saved before it is sent; the transfer it makes has the same ID.
    var usdtQuoteId: String?
    /// The Pubky IDs of who pays and who is paid in USDT, saved before it is sent, as the proof signs them.
    var usdtPayer: String?
    var usdtPayee: String?
    var usdtProof: PaykitUsdt.Proof?
    /// The note the payment carries, shown on a swap's activity in place of the provider's invoice text.
    var note: String?
    /// This attempt's place among the attempts that sent its invoice, saved just before its send: a rail keeps one
    /// status per invoice, so its failure is only the latest sender's.
    var lightningSendOrder: UInt64?
    /// Set with the invoice, until a rail admits this attempt's send just before it submits it. An attempt that still
    /// waits for that sent nothing, also after a restart.
    var awaitsLightningAdmission: Bool?
    /// How many attempts of the invoice Spark listed just before this attempt's send, nil when Spark couldn't be read:
    /// a Spark failure is this send's only once Spark lists more.
    var sparkAttemptsBefore: Int?
    /// The number of the invoice's latest Spark attempt kept just before this attempt's send, -1 when none was, nil in one
    /// an older version began: an attempt Spark returned is this send's only when numbered after it.
    var sparkNumberBefore: Int?
    /// When the node last changed its record of the invoice before this attempt's send over it, 0 without a record and once
    /// the send returned, nil when the node couldn't be read: a node failure is this send's only once the record changed.
    var nodeRecordMsBefore: UInt64?
    /// The rail that admitted this attempt's send, saved just before the send goes out on it.
    var lightningSentOn: PaykitLightningRail?
    /// Whether an on-chain attempt's rail was asked to send it, saved right before; nil in one an older version began.
    var isOnchainSendAsked: Bool?
    /// Why the attempt failed.
    var failureReason: String?
    /// Whether the user was told that this one, made under an Allowance, was paid.
    var isToldPaid: Bool?

    /// The bitcoin amount paid; nil for USDT.
    var sats: UInt64? {
        rail == .usdt ? nil : PaykitBitcoin.sats(Amount(asset: PaykitBitcoin.asset, value: amountValue))
    }

    /// The same in millisats.
    var msats: UInt64? {
        rail == .usdt ? nil : PaykitBitcoin.msats(Amount(asset: PaykitBitcoin.asset, value: amountValue))
    }

    /// Why it failed, when the user is told more than that it did.
    var refusal: PaykitPaymentRefusal? {
        failureReason.flatMap(PaykitPaymentRefusal.init(rawValue:))
    }
}

/// The Lightning rail a Paykit attempt's send went out on.
enum PaykitLightningRail: String, Codable {
    case ldk, spark
}

/// Where the journal keeps its attempts.
protocol PaykitMethodJournalStoring: Sendable {
    func load() throws -> [PaykitMethodAttempt]
    func save(_ attempts: [PaykitMethodAttempt]) throws
}

/// A JSON file next to the Paykit store, so it goes with the store when the store is reset.
struct PaykitMethodJournalFile: PaykitMethodJournalStoring {
    let url: URL

    static var live: PaykitMethodJournalFile {
        PaykitMethodJournalFile(url: Env.paykitStorage.appendingPathComponent("method-journal.json"))
    }

    func load() throws -> [PaykitMethodAttempt] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([PaykitMethodAttempt].self, from: Data(contentsOf: url))
    }

    func save(_ attempts: [PaykitMethodAttempt]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(attempts).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// The method's attempts by Paykit attempt ID. Every write reaches the file before it returns.
final class PaykitMethodJournal: @unchecked Sendable {
    /// The only one over the wallet's file: a second would have its own lock, and could write over an attempt just saved.
    static let live = PaykitMethodJournal(store: PaykitMethodJournalFile.live) { attempt in
        if attempt.state == .submitting {
            PaykitAttemptLookups.shared.attemptMayHaveChanged()
        } else {
            PaykitPaymentResumes.shared.ended(attempt)
        }
    }

    private let store: PaykitMethodJournalStoring
    private let lock = NSLock()
    /// Told of each attempt that began or ended.
    private let changed: @Sendable (PaykitMethodAttempt) -> Void
    /// Sends once an attempt has another end than before.
    let ended = PassthroughSubject<Void, Never>()
    /// Whoever waits for an attempt to go through, by its ID.
    private(set) var waiting: [String: @Sendable (PaykitMethodAttempt) -> Void] = [:]
    /// The method's `pay` calls of each attempt in this process, while one runs or somebody waits for how the attempt ends.
    private(set) var payCounts: [String: PayCount] = [:]
    /// Those of every attempt in this process.
    private var allPays = PayCount()

    struct PayCount {
        var running = 0
        /// How often one started or ended.
        var changes = 0
        var isAwaited = false
    }

    init(store: PaykitMethodJournalStoring, changed: @escaping @Sendable (PaykitMethodAttempt) -> Void = { _ in }) {
        self.store = store
        self.changed = changed
    }

    func attempt(_ attemptId: String) throws -> PaykitMethodAttempt? {
        try lock.withLock { try store.load().first { $0.attemptId == attemptId } }
    }

    func attempts() throws -> [PaykitMethodAttempt] {
        try lock.withLock { try store.load() }
    }

    /// The USDT payments begun in the minute before `nowMs`, without those that failed. One that went out is confirmed within
    /// seconds, and only asking the network tells so.
    func recentUsdt(at nowMs: UInt64) throws -> [PaykitMethodAttempt] {
        try attempts().filter {
            $0.rail == .usdt && $0.state != .failed && $0.createdAtMs <= nowMs && nowMs - $0.createdAtMs < 60 * 1000
        }
    }

    /// Payment hashes are hex, which either case spells.
    static func isSameHash(_ hash: String?, _ other: String) -> Bool {
        hash?.caseInsensitiveCompare(other) == .orderedSame
    }

    /// The note of the attempt that paid or is paying the invoice of `paymentHash`, else of the latest that failed to; nil for
    /// none or an empty note. A send that failed can have given up its `lightningSendOrder`, so that doesn't tell.
    func note(forPaymentHash paymentHash: String) -> String? {
        let senders = (try? attempts())?.filter { Self.isSameHash($0.paymentHash, paymentHash) } ?? []
        let attempt = senders.last { $0.state != .failed } ?? senders.last
        return attempt?.note.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Who an open payment that left with the invoice of `paymentHash` pays; nil for none, or one an older version began.
    func openContact(forPaymentHash paymentHash: String) -> String? {
        let open = (try? attempts())?.last {
            $0.state == .submitting && $0.lightningSentOn != nil && Self.isSameHash($0.paymentHash, paymentHash)
        }
        return open?.payee.flatMap { try? PaykitWalletContacts.publicKey($0) }
    }

    /// The open payments that left on the node, without those still being sent: the node can refuse one, and then tells how it ended.
    func openNodePayments() throws -> [PaykitMethodAttempt] {
        try attempts().filter { $0.state == .submitting && $0.lightningSentOn == .ldk && !pays(of: $0.attemptId).isRunning }
    }

    /// The open payments that pay an invoice again whose earlier failure the node may still have on record, by lowercase payment hash.
    /// It replaces a record only after sending the invoice.
    func paymentsMadeAgain() -> [String: PaykitMethodAttempt] {
        let attempts = ((try? openNodePayments()) ?? []).compactMap { attempt -> (String, PaykitMethodAttempt)? in
            guard let paymentHash = attempt.paymentHash?.lowercased(), let recordedMs = attempt.nodeRecordMsBefore, recordedMs > 0 else { return nil }
            return (paymentHash, attempt)
        }
        return Dictionary(attempts, uniquingKeysWith: { $1 })
    }

    /// Saves the invoice `attemptId` is about to send, once it is the only attempt that may: an invoice is paid once, so what
    /// a rail shows of it is the payment of the one attempt that sent it. Throws `PaykitRailError.notSent` when another
    /// attempt paid it or still may.
    @discardableResult
    func beginLightningSend(
        _ attemptId: String,
        bolt11: String,
        paymentHash: String,
        sparkAttemptsBefore: Int?,
        sparkNumberBefore: Int?
    ) throws -> PaykitMethodAttempt? {
        try lock.withLock {
            var attempts = try store.load()
            guard let index = attempts.firstIndex(where: { $0.attemptId == attemptId }) else { return nil }
            // An attempt a lookup already closed sends nothing, so it takes no place among the invoice's senders.
            guard attempts[index].state == .submitting else { return attempts[index] }
            let others = attempts.filter { $0.attemptId != attemptId && $0.state != .failed && Self.isSameHash($0.paymentHash, paymentHash) }
            guard others.isEmpty else {
                let isPaid = others.contains { $0.state == .paid }
                throw PaykitRailError.notSent(
                    isPaid ? PaykitPaymentRefusal.invoiceAlreadyPaid.rawValue : "invoice being paid by another attempt"
                )
            }
            let latest = attempts.filter { Self.isSameHash($0.paymentHash, paymentHash) }.compactMap(\.lightningSendOrder).max()
            attempts[index].bolt11 = bolt11
            attempts[index].paymentHash = paymentHash
            attempts[index].lightningSendOrder = latest.map { $0 + 1 } ?? 0
            attempts[index].sparkAttemptsBefore = sparkAttemptsBefore
            attempts[index].sparkNumberBefore = sparkNumberBefore
            attempts[index].nodeRecordMsBefore = nil
            attempts[index].awaitsLightningAdmission = true
            attempts[index].lightningSentOn = nil
            try store.save(attempts)
            return attempts[index]
        }
    }

    /// Saves that `rail` admitted `attemptId`'s send. Throws, so nothing goes out, when that can't be saved or the attempt
    /// was closed or removed meanwhile.
    func admitLightningSend(_ attemptId: String, on rail: PaykitLightningRail, nodeRecordMsBefore: UInt64?) throws {
        let admitted = try update(attemptId) {
            if $0.state == .submitting {
                $0.awaitsLightningAdmission = nil
                $0.lightningSentOn = rail
                $0.nodeRecordMsBefore = nodeRecordMsBefore
            }
        }
        guard admitted?.state == .submitting else { throw PaykitRailError.notSent("attempt closed") }
    }

    /// Whose payment it is when a rail shows an attempt's invoice paid.
    enum InvoicePayer {
        case thisAttempt, anotherAttempt
        /// A later attempt sent the invoice too and isn't settled yet.
        case undecided
    }

    /// An invoice is paid once, and a rail admits a send only while no earlier one is pending or paid, so its payment is
    /// that of the last attempt a rail admitted.
    func payer(ofInvoiceSentBy attempt: PaykitMethodAttempt) throws -> InvoicePayer {
        guard let hash = attempt.paymentHash else { return .undecided }
        let others = try attempts().filter {
            $0.attemptId != attempt.attemptId && Self.isSameHash($0.paymentHash, hash) && $0.awaitsLightningAdmission != true
        }
        if others.contains(where: { $0.state == .paid }) {
            return .anotherAttempt
        }
        let order = attempt.lightningSendOrder ?? 0
        return others.contains { $0.state == .submitting && ($0.lightningSendOrder ?? 0) > order } ? .undecided : .thisAttempt
    }

    /// The hardware wallets that signed payments it holds.
    func hardwareWalletIds() throws -> Set<String> {
        try Set(attempts().compactMap { $0.signedTransaction?.walletId })
    }

    /// Puts the payments the hardware wallet `fromWalletId` signed under its new ID.
    func moveHardwarePayments(fromWalletId: String, toWalletId: String) throws {
        try lock.withLock {
            var attempts = try store.load()
            for index in attempts.indices where attempts[index].signedTransaction?.walletId == fromWalletId {
                attempts[index].signedTransaction?.walletId = toWalletId
            }
            try store.save(attempts)
        }
    }

    /// Whether an address with `attempt`'s output script was paid, or may have been, for another request or period.
    func hasPaidAddress(of attempt: PaykitMethodAttempt) throws -> Bool {
        let script = PaykitBitcoin.script(ofAddress: attempt.payload)
        return try attempts().contains {
            $0.rail == .onchain && $0.state != .failed && $0.paysFor != nil && $0.paysFor != attempt.paysFor
                && PaykitBitcoin.script(ofAddress: $0.payload) == script
        }
    }

    /// Whether a payment paid the invoice of `paymentHash` for another request or period than `paysFor`, or without one. A payment for
    /// none can't have an invoice either that still may be paid.
    func hasPaidInvoice(_ paymentHash: String, notFor paysFor: String?) throws -> Bool {
        try attempts().contains {
            ($0.state == .paid || paysFor == nil && $0.state == .submitting) && ($0.paysFor == nil || $0.paysFor != paysFor) && Self.isSameHash(
                $0.paymentHash,
                paymentHash
            )
        }
    }

    /// Whether `attempt` is the latest to send its invoice: a rail admitted it, and no attempt sent the invoice after it.
    func isLatestLightningSender(_ attempt: PaykitMethodAttempt) throws -> Bool {
        guard attempt.lightningSentOn != nil, let order = attempt.lightningSendOrder, let hash = attempt.paymentHash else {
            return false
        }
        return try attempts().allSatisfy { !Self.isSameHash($0.paymentHash, hash) || ($0.lightningSendOrder ?? 0) <= order }
    }

    /// Saves `attempt` unless one with its ID is saved already; returns the saved one. Saves none, and throws
    /// `PaykitRailCancellation.Stopped`, once its wallet closed: a payment can outlast its wallet, and the journal be the next
    /// one's by then.
    func begin(
        _ attempt: PaykitMethodAttempt, isWalletOpen: () -> Bool = { true }
    ) throws -> (attempt: PaykitMethodAttempt, isNew: Bool) {
        let begun = try lock.withLock {
            var attempts = try store.load()
            if let saved = attempts.first(where: { $0.attemptId == attempt.attemptId }) {
                return (attempt: saved, isNew: false)
            }
            guard isWalletOpen() else { throw PaykitRailCancellation.Stopped() }
            attempts.append(attempt)
            try store.save(attempts)
            return (attempt: attempt, isNew: true)
        }
        if begun.isNew {
            changed(begun.attempt)
        }
        return begun
    }

    @discardableResult
    func update(_ attemptId: String, _ change: (inout PaykitMethodAttempt) -> Void) throws -> PaykitMethodAttempt? {
        let (updated, hasEnded): (PaykitMethodAttempt?, Bool) = try lock.withLock {
            var attempts = try store.load()
            guard let index = attempts.firstIndex(where: { $0.attemptId == attemptId }) else { return (nil, false) }
            let state = attempts[index].state
            change(&attempts[index])
            try store.save(attempts)
            return (attempts[index], attempts[index].state != state)
        }
        if let updated, hasEnded {
            changed(updated)
            ended.send()
            if updated.state == .paid {
                lock.withLock { waiting.removeValue(forKey: attemptId) }?(updated)
            }
        }
        return updated
    }

    /// Saves that the user was told that the attempt was paid. Writes nothing when it is saved already.
    func noteToldPaid(_ attemptId: String) throws {
        guard try attempt(attemptId)?.isToldPaid != true else { return }
        try update(attemptId) { $0.isToldPaid = true }
    }

    /// The payments to `payee`, for no request, without a known end.
    func open(to payee: Data) throws -> [PaykitMethodAttempt] {
        try attempts().filter { $0.state == .submitting && $0.payee == payee && $0.paysFor == nil }
    }

    /// Runs `body` once the payment of the attempt just begun went through, unless `stopWaiting` comes first.
    func whenPaid(_ attemptId: String, _ body: @escaping @Sendable (PaykitMethodAttempt) -> Void) {
        lock.withLock {
            waiting[attemptId] = body
            payCounts[attemptId, default: PayCount()].isAwaited = true
        }
    }

    func stopWaiting(for attemptId: String) {
        lock.withLock {
            waiting[attemptId] = nil
            payCounts[attemptId]?.isAwaited = false
            forgetPays(of: attemptId)
        }
    }

    func payStarted(_ attemptId: String) {
        notePay(attemptId, running: 1)
    }

    func payEnded(_ attemptId: String) {
        notePay(attemptId, running: -1)
    }

    func pays(of attemptId: String) -> (isRunning: Bool, changes: Int) {
        lock.withLock {
            let count = payCounts[attemptId] ?? PayCount()
            return (count.running > 0, count.changes)
        }
    }

    /// The same of every attempt.
    var pays: (isRunning: Bool, changes: Int) {
        lock.withLock { (allPays.running > 0, allPays.changes) }
    }

    private func notePay(_ attemptId: String, running: Int) {
        lock.withLock {
            allPays.running += running
            allPays.changes += 1
            payCounts[attemptId, default: PayCount()].running += running
            payCounts[attemptId]?.changes += 1
            forgetPays(of: attemptId)
        }
    }

    /// Unless one of them runs or somebody still waits. Called with the lock held.
    private func forgetPays(of attemptId: String) {
        guard let count = payCounts[attemptId], count.running == 0, !count.isAwaited else { return }
        payCounts[attemptId] = nil
    }
}
