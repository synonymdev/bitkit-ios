import BitkitCore
import Foundation
import LDKNode
import Paykit

/// A one-time request a contact sent this identity, as Paykit holds it.
struct PaykitIncomingRequest: Identifiable, Equatable {
    enum Status: Equatable {
        /// Nothing paid it yet: the user can pay it.
        case payable
        case beingPaid
        case handledElsewhere
        /// A payment may already have gone out; paying again needs the user's yes.
        case mayBePaid
        case paid
        case declined
        case cancelled
        case expired
        case held
        case blocked
        case unavailable
    }

    let id: RequestId
    let payee: String
    let amount: Amount
    /// The amount in whole sats, nil for another asset or a fraction of a sat.
    let sats: UInt64?
    /// The amount in USDT atomic units, nil for another asset.
    let usdtUnits: UInt64?
    /// The payee's note, carried as the request's payment reference.
    let note: String
    let expiresAt: Date?
    let status: Status
    /// Paid only by hand, never automatically.
    let manualOnly: Bool

    /// Whether the user can pay or decline it. A request that may be paid, held after a restore or from a blocked payee
    /// is paid only after the user confirms the question Paykit asks, so none of them is left without an action.
    var isPayable: Bool {
        switch status {
        case .payable, .mayBePaid, .held, .blocked: true
        case .beingPaid, .handledElsewhere, .paid, .declined, .cancelled, .expired, .unavailable: false
        }
    }

    /// The asset the request asks for: `PaykitBitcoin.asset` or `PaykitUsdt.asset`.
    var asset: String {
        amount.asset
    }

    var isUsdt: Bool {
        asset == PaykitUsdt.asset
    }

    init(_ request: OneTimeRequest, payee: String) {
        id = request.id
        self.payee = payee
        amount = request.amount
        sats = PaykitBitcoin.sats(request.amount)
        usdtUnits = PaykitUsdt.units(request.amount)
        note = PaykitPaymentReference.note(request.paymentReference)
        expiresAt = request.proposalExpiresAtMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
        manualOnly = request.manualOnly
        status = Self.status(request.status, receipted: request.receipt != nil)
    }

    static func status(_ status: OneTimeRequestStatus, receipted: Bool) -> Status {
        if receipted {
            return .paid
        }
        switch status {
        case .open: return .payable
        case .beingPaidHere: return .beingPaid
        case .beingHandledByOtherWallet: return .handledElsewhere
        case .mayBePaid: return .mayBePaid
        case .paid: return .paid
        case .rejected: return .declined
        case .cancelled: return .cancelled
        case .expired: return .expired
        case .held, .divergent: return .held
        case .blocked: return .blocked
        case .unrecorded, .other: return .unavailable
        }
    }
}

/// What paying a request came to.
enum PaykitPayResult: Equatable {
    /// Paykit decided the payment: show the outcome and keep its attempt.
    case outcome(PaymentOutcome)
    /// Paying needs the user's yes first: ask, and on a yes pay again with `refusal` confirmed.
    case needsConfirmation(PaykitPaymentConfirmation)
    /// Paykit refused: nothing was paid.
    case refused(code: String)
    /// Paykit can't tell whether the payment went out: it may have, so it is shown as on its way, never as unsent.
    case unknown
}

/// A question Paykit asks before it pays.
struct PaykitPaymentConfirmation: Equatable {
    enum Reason: Equatable {
        /// An earlier attempt may have paid it. `otherAppFailed` names attempts another wallet of the identity reported
        /// failed, `pendingAtMethod` attempts this wallet's method still reports pending.
        case mayBePaid(otherAppFailed: Int, pendingAtMethod: Int, unknown: Int)
        case blocked
        case heldAfterRestore
        case transfer
        case other(code: String)
    }

    let reason: Reason
    let refusal: PaymentRefusal

    static func == (lhs: PaykitPaymentConfirmation, rhs: PaykitPaymentConfirmation) -> Bool {
        lhs.reason == rhs.reason && lhs.refusal === rhs.refusal
    }

    /// The question for a refusal the user can confirm, nil for one they can't.
    init?(_ refusal: PaymentRefusal) {
        let isAttemptFailed = if case .attemptFailed = refusal.kind() {
            true
        } else {
            false
        }
        guard let asked = isAttemptFailed ? refusal.attemptedFailure() : refusal else { return nil }
        switch asked.kind() {
        case let .mayBePaid(doubt):
            guard let doubt else { return nil }
            reason = .mayBePaid(
                otherAppFailed: doubt.otherAppFailed.count, pendingAtMethod: doubt.pendingAtMethod.count,
                unknown: doubt.unknown.count + doubt.orphaned.count + doubt.restored.count
            )
        case .blocked: reason = .blocked
        case .heldAfterRestore: reason = .heldAfterRestore
        case .transfer: reason = .transfer
        case .pricedByRate: reason = .other(code: "priced_by_rate")
        default: return nil
        }
        self.refusal = asked
    }
}

/// A request this identity sent: the host's own order, kept before Paykit sends it.
struct PaykitSentRequest: Codable, Identifiable, Equatable {
    enum Status: String, Codable {
        /// `expired` is only shown, never stored: see `shownStatus(at:)`.
        case sending, requested, accepted, declined, cancelled, proofReceived, paid, failed, expired
    }

    let id: UUID
    let payer: String
    let sats: UInt64
    let note: String
    let createdAt: Date
    let expiresAt: Date?
    let invoice: String?
    let address: String?
    var requestHash: Data?
    var record: Data?
    var status: Status = .sending
    /// A USDT request's amount in atomic units; `sats` is then 0.
    var usdtUnits: UInt64?

    /// The note of the sent request whose invoice has `paymentHash`, nil when none has or its note is empty.
    static func note(forPaymentHash paymentHash: String, in orders: [PaykitSentRequest]) -> String? {
        orders.first { !$0.note.isEmpty && $0.hasInvoice(paymentHash: paymentHash) }?.note
    }

    /// The payer of the sent request whose invoice has `paymentHash`, which a received payment of it shows as its contact.
    static func payer(forPaymentHash paymentHash: String, in orders: [PaykitSentRequest]) -> String? {
        orders.first { $0.hasInvoice(paymentHash: paymentHash) }?.payer
    }

    private func hasInvoice(paymentHash: String) -> Bool {
        guard let invoice, let parsed = try? Bolt11Invoice.fromStr(invoiceStr: invoice) else { return false }
        return String(parsed.paymentHash()) == paymentHash
    }

    /// The status the user sees: a request the payer hasn't accepted reads expired once its expiry passed. One already
    /// accepted, paid or ended keeps its own status.
    func shownStatus(at now: Date = Date()) -> Status {
        guard [.sending, .requested].contains(status), let expiresAt, expiresAt <= now else { return status }
        return .expired
    }
}

/// A public endpoint a payee's app publishes, as the payer reads it.
struct PaykitPublicEndpoint: Hashable {
    let appId: Data
    let identifier: String
    let payload: String
}

/// The wallet calls for paying without a request (pubky/paykit-rs#956). `NativeWallet` takes them on in the Paykit
/// release that has them; until then nothing provides them.
protocol PaykitContactPayWallet: Sendable {
    func payWithoutRequest(payee: Data, amount: Amount, options: PaymentOptions) async throws -> PaymentResult
    func payeePublicEndpoints(payee: Data, unconfirmedIdentityConfirmed: Bool) async throws -> [PaykitPublicEndpoint]
}

/// The payer and payee calls the request flows make on the open Paykit wallet.
protocol PaykitRequestsHost: Sendable {
    func incomingRequests() async throws -> [PaykitIncomingRequest]
    /// Pays the request, staging `plan` for the method. `confirmed` carries the refusals the user said yes to.
    func pay(_ id: RequestId, plan: PaykitPaymentPlan, confirmed: [PaymentRefusal]) async throws -> PaykitPayResult
    func decline(_ id: RequestId) async throws
    /// Sends a request to `payer` for `sats`, payable to `endpoints`, and keeps the order.
    func sendRequest(
        to payer: String,
        sats: UInt64,
        note: String,
        expiresAt: Date?,
        endpoints: [ListEndpoint]
    ) async throws -> PaykitSentRequest
    /// Sends a request to `payer` for `usdtUnits` of USDT, payable to this wallet's USDT address, and keeps the order.
    func sendRequest(to payer: String, usdtUnits: UInt64, note: String, expiresAt: Date?) async throws -> PaykitSentRequest
    func sentRequests() async throws -> [PaykitSentRequest]
    func cancelSentRequest(_ id: UUID) async throws
    /// Pays a contact the plan's amount without a request: to its private list, or to `publicEndpoint` when the user
    /// chose one of its public endpoints.
    func payContact(
        _ publicKey: String,
        plan: PaykitPaymentPlan,
        publicEndpoint: PaykitPublicEndpoint?,
        confirmed: [PaymentRefusal]
    ) async throws -> PaykitPayResult
    /// The public endpoints a contact may be paid at now.
    func publicEndpoints(of publicKey: String) async throws -> [PaykitPublicEndpoint]
}

extension PaykitRequestsHost {
    func payContact(
        _: String,
        plan _: PaykitPaymentPlan,
        publicEndpoint _: PaykitPublicEndpoint?,
        confirmed _: [PaymentRefusal]
    ) async throws -> PaykitPayResult {
        throw PaykitRequestsError.walletUnavailable
    }

    func publicEndpoints(of _: String) async throws -> [PaykitPublicEndpoint] {
        throw PaykitRequestsError.walletUnavailable
    }

    func sendRequest(to _: String, usdtUnits _: UInt64, note _: String, expiresAt _: Date?) async throws -> PaykitSentRequest {
        throw PaykitRequestsError.walletUnavailable
    }
}

/// The user's choice for the next payment, read by the method while Paykit pays. One payment runs at a time: a second
/// waits for the first to end, so it never pays under the first one's rail or fee cap.
final class PaykitPaymentPlans: @unchecked Sendable {
    static let shared = PaykitPaymentPlans()

    private let lock = NSLock()
    private var plan: PaykitPaymentPlan?
    private var isPaying = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var current: PaykitPaymentPlan? {
        lock.withLock { plan }
    }

    /// Throws `CancellationError`, paying nothing, for a payment cancelled while it waited its turn.
    func during<T>(_ plan: PaykitPaymentPlan, _ body: () async throws -> T) async throws -> T {
        await withCheckedContinuation { turn in
            lock.withLock {
                if isPaying {
                    waiting.append(turn)
                } else {
                    isPaying = true
                    turn.resume()
                }
            }
        }
        defer {
            lock.withLock {
                self.plan = nil
                if waiting.isEmpty {
                    isPaying = false
                } else {
                    waiting.removeFirst().resume()
                }
            }
        }
        try Task.checkCancellation()
        lock.withLock { self.plan = plan }
        return try await body()
    }
}

/// A request's `paymentReference` carries the payee's note, but Paykit requires 1-256 characters, so a request without a
/// note carries `bitkit-` and the order ID's first 8 hex digits, which both apps read back as no note.
enum PaykitPaymentReference {
    static func make(note: String, orderId: UUID) -> String {
        guard note.isEmpty else { return note }
        let hex = orderId.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        return "bitkit-\(hex.prefix(8))"
    }

    static func note(_ reference: String) -> String {
        isGenerated(reference) ? "" : reference
    }

    private static func isGenerated(_ reference: String) -> Bool {
        let hex = reference.dropFirst("bitkit-".count)
        return reference.hasPrefix("bitkit-") && hex.count == 8 && hex.allSatisfy { "0123456789abcdef".contains($0) }
    }
}

/// Retries a record edit Paykit refuses with `record_read_owed` after a `receive` (Paykit host guide, wallet errors).
enum PaykitRecordReadOwed {
    static let attempts = 3

    static func retrying<T>(receive: () async throws -> Void, _ call: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await call()
            } catch {
                guard attempt < attempts, isRecordReadOwed(error) else { throw error }
                attempt += 1
                try await receive()
            }
        }
    }

    static func isRecordReadOwed(_ error: Error) -> Bool {
        switch error as? WalletError {
        case let .RetryLater(failure), let .NeedsUser(failure), let .NotSent(failure):
            failure.code() == "record_read_owed"
        default:
            false
        }
    }
}

/// How sure an outcome is that money moved, so a weaker one Paykit reports again for an attempt (a restored backup
/// brings old outcomes back) changes nothing, and a stronger one (paid after failed or pending) does.
enum PaykitOutcomeRank: Int, Codable, Comparable {
    /// Saved raw values; `order` ranks them.
    case open = 0, failed = 1, paid = 2, needsCheck = 3

    init(_ outcome: PaymentOutcome) {
        switch outcome {
        case .paid, .paidUnreported, .paidOutcomeUnwritten, .recordHeld: self = .paid
        case .uncertain, .recordDivergent: self = .needsCheck
        case .failed: self = .failed
        case .pending, .resolved, .other: self = .open
        }
    }

    private var order: Int {
        switch self {
        case .open: 0
        case .needsCheck: 1
        case .failed: 2
        case .paid: 3
        }
    }

    static func < (lhs: PaykitOutcomeRank, rhs: PaykitOutcomeRank) -> Bool {
        lhs.order < rhs.order
    }

    static func attemptId(_ outcome: PaymentOutcome) -> String {
        switch outcome {
        case let .paid(attemptId, _), let .paidUnreported(attemptId), let .failed(attemptId, _), let .pending(attemptId),
             let .uncertain(attemptId), let .paidOutcomeUnwritten(attemptId), let .recordHeld(attemptId),
             let .recordDivergent(attemptId, _), let .resolved(attemptId), let .other(attemptId):
            attemptId
        }
    }
}

/// The strongest outcome the host has acted on, per attempt.
protocol PaykitOutcomeLedgerStoring: Sendable {
    func load() throws -> [String: PaykitOutcomeRank]
    func save(_ ranks: [String: PaykitOutcomeRank]) throws
}

struct PaykitOutcomeLedgerFile: PaykitOutcomeLedgerStoring {
    let url: URL

    static var live: PaykitOutcomeLedgerFile {
        PaykitOutcomeLedgerFile(url: Env.paykitStorage.appendingPathComponent("outcomes.json"))
    }

    func load() throws -> [String: PaykitOutcomeRank] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: PaykitOutcomeRank].self, from: Data(contentsOf: url))
    }

    func save(_ ranks: [String: PaykitOutcomeRank]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(ranks).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Acts on each payment outcome once and acknowledges it after: an outcome the host already acted on at the same or a
/// stronger rank is only acknowledged, a stronger one is acted on again and acknowledged again (Paykit spec 7.2).
struct PaykitPaymentOutcomes {
    let ledger: PaykitOutcomeLedgerStoring
    /// Makes the outcome's effect durable (activity, request state) before it is acknowledged.
    let apply: (PaymentOutcome) async throws -> Void
    let acknowledge: (PaymentOutcome) async throws -> Void

    func handle(_ outcomes: [PaymentOutcome]) async throws {
        var ranks = try ledger.load()
        for outcome in outcomes {
            let attemptId = PaykitOutcomeRank.attemptId(outcome)
            let rank = PaykitOutcomeRank(outcome)
            if let seen = ranks[attemptId], seen >= rank {
                try await acknowledge(outcome)
                continue
            }
            try await apply(outcome)
            ranks[attemptId] = max(rank, ranks[attemptId] ?? .open)
            try ledger.save(ranks)
            try await acknowledge(outcome)
        }
    }
}
