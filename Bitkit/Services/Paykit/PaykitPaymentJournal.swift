import Foundation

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
    /// The most an on-chain payment from savings may pay in mining fees, as the user reviewed it.
    var savingsFeeCapSats: UInt64?
    /// The most a USDT payment may pay in fees, in atomic units, as the user reviewed it.
    var usdtFeeCap: UInt64?
    /// The USDT quote sent, saved before it is sent; the transfer it makes has the same ID.
    var usdtQuoteId: String?
    var usdtProof: PaykitUsdt.Proof?
    /// The note the payment carries, shown on a swap's activity in place of the provider's invoice text.
    var note: String?
    /// This attempt's place among the attempts that sent its invoice, saved just before its send: a rail keeps one
    /// status per invoice, so its failure is only the latest sender's.
    var lightningSendOrder: UInt64?
    /// How many attempts of the invoice Spark listed just before this attempt's send, nil when Spark couldn't be read:
    /// a Spark failure is this send's only once Spark lists more.
    var sparkAttemptsBefore: Int?
    /// The rail this attempt's send went out on, saved once the send returned.
    var lightningSentOn: PaykitLightningRail?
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
    private let store: PaykitMethodJournalStoring
    private let lock = NSLock()

    init(store: PaykitMethodJournalStoring) {
        self.store = store
    }

    func attempt(_ attemptId: String) throws -> PaykitMethodAttempt? {
        try lock.withLock { try store.load().first { $0.attemptId == attemptId } }
    }

    func attempts() throws -> [PaykitMethodAttempt] {
        try lock.withLock { try store.load() }
    }

    /// Payment hashes are hex, which either case spells.
    static func isSameHash(_ hash: String?, _ other: String) -> Bool {
        hash?.caseInsensitiveCompare(other) == .orderedSame
    }

    /// The note of the latest attempt that sent the invoice of `paymentHash`; nil for none or an empty note.
    func note(forPaymentHash paymentHash: String) -> String? {
        let senders = (try? attempts())?.filter { Self.isSameHash($0.paymentHash, paymentHash) } ?? []
        let attempt = senders.max { ($0.lightningSendOrder ?? 0) < ($1.lightningSendOrder ?? 0) }
        return attempt?.note.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Saves the invoice `attemptId` is about to send, ordered after every attempt that sent the same invoice before.
    @discardableResult
    func beginLightningSend(
        _ attemptId: String,
        bolt11: String,
        paymentHash: String,
        sparkAttemptsBefore: Int?
    ) throws -> PaykitMethodAttempt? {
        try lock.withLock {
            var attempts = try store.load()
            guard let index = attempts.firstIndex(where: { $0.attemptId == attemptId }) else { return nil }
            // An attempt a lookup already closed sends nothing, so it takes no place among the invoice's senders.
            guard attempts[index].state == .submitting else { return attempts[index] }
            let latest = attempts.filter { Self.isSameHash($0.paymentHash, paymentHash) }.compactMap(\.lightningSendOrder).max()
            attempts[index].bolt11 = bolt11
            attempts[index].paymentHash = paymentHash
            attempts[index].lightningSendOrder = latest.map { $0 + 1 } ?? 0
            attempts[index].sparkAttemptsBefore = sparkAttemptsBefore
            attempts[index].lightningSentOn = nil
            try store.save(attempts)
            return attempts[index]
        }
    }

    /// Whether `attempt` is the latest to send its invoice: its send returned, and no attempt sent the invoice after it.
    func isLatestLightningSender(_ attempt: PaykitMethodAttempt) throws -> Bool {
        guard attempt.lightningSentOn != nil, let order = attempt.lightningSendOrder, let hash = attempt.paymentHash else {
            return false
        }
        return try attempts().allSatisfy { !Self.isSameHash($0.paymentHash, hash) || ($0.lightningSendOrder ?? 0) <= order }
    }

    /// Saves `attempt` unless one with its ID is saved already; returns the saved one.
    func begin(_ attempt: PaykitMethodAttempt) throws -> (attempt: PaykitMethodAttempt, isNew: Bool) {
        try lock.withLock {
            var attempts = try store.load()
            if let saved = attempts.first(where: { $0.attemptId == attempt.attemptId }) {
                return (saved, false)
            }
            attempts.append(attempt)
            try store.save(attempts)
            return (attempt, true)
        }
    }

    @discardableResult
    func update(_ attemptId: String, _ change: (inout PaykitMethodAttempt) -> Void) throws -> PaykitMethodAttempt? {
        try lock.withLock {
            var attempts = try store.load()
            guard let index = attempts.firstIndex(where: { $0.attemptId == attemptId }) else { return nil }
            change(&attempts[index])
            try store.save(attempts)
            return attempts[index]
        }
    }
}
