import Foundation
import Paykit

/// A one-time request a contact sent this identity, as Paykit holds it.
struct PaykitIncomingRequest: Identifiable {
    enum Status: Equatable {
        /// Nothing paid it yet: the user can pay it.
        case payable
        case beingPaid
        case handledElsewhere
        /// A payment may already have gone out, so it is never paid again.
        case mayBePaid
        case paid
        case declined
        case cancelled
        case expired
        /// The payee may have canceled it since the backup this wallet was restored from.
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
    private(set) var status: Status
    /// Whether a shop sent it, which Bitkit's own requests say by carrying no label.
    let isMerchantRequest: Bool
    /// The endpoint it was paid to, nil unless it is paid and this wallet's payments say.
    var paidEndpoint: String?
    /// Whether this wallet paid an on-chain endpoint from its spending balance.
    var paidViaSpending = false
    /// Paid only by hand, never automatically.
    let manualOnly: Bool

    /// What a restore left open about the request. The Pay screen says so, and Paykit gets it back when the user pays.
    let held: PaymentRefusal?

    var isPayable: Bool {
        status == .payable || status == .held
    }

    /// Whether the user can decline it. A blocked payee's request can only be declined.
    var isDeclinable: Bool {
        isPayable || status == .blocked
    }

    /// When the payee sent the request. Paykit doesn't tell yet, so the screens leave the date and time out.
    var createdAt: Date? {
        nil
    }

    /// Why the payee cancelled the request, in the payee's own words, so it is shown as such and says nothing about whether
    /// the request was paid. Paykit doesn't tell yet.
    var stopReason: String? {
        nil
    }

    /// The request as shown while `ids` are being paid: Paykit answers no read during a payment, and its record can still
    /// call the request open right after one, so what it holds never offers a second payment. One read earlier has expired
    /// once its expiry passed.
    func shown(beingPaid ids: Set<RequestId>, at date: Date = Date()) -> PaykitIncomingRequest {
        guard isDeclinable else { return self }
        var request = self
        if ids.contains(id) {
            request.status = .beingPaid
        } else if isPayable, isExpired(at: date) {
            request.status = .expired
        }
        return request
    }

    var expiresAtMs: UInt64? {
        expiresAt.map { UInt64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }

    func isExpired(at date: Date) -> Bool {
        expiresAt.map { $0 <= date } ?? false
    }

    /// The request as shown once the user dismissed it here: Paykit reads it like one its payee cancelled.
    func shownDismissed() -> PaykitIncomingRequest {
        guard status == .cancelled else { return self }
        var request = self
        request.status = .declined
        return request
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
        isMerchantRequest = request.label != nil
        manualOnly = request.manualOnly
        held = request.held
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
        case .held: return .held
        case .blocked: return .blocked
        case .divergent, .unrecorded, .other: return .unavailable
        }
    }
}

/// A request's `paymentReference` carries the payee's note, but Paykit requires 1-256 characters, so a request without a
/// note carries `bitkit-` and the order ID's first 8 hex digits, which both apps read back as no note.
enum PaykitPaymentReference {
    /// Paykit counts code points, of which one emoji can have several.
    static func fits(_ note: String) -> Bool {
        note.unicodeScalars.count <= 256
    }

    /// Paykit takes no control characters, so a line break becomes a space.
    static func make(note: String, orderId: UUID) -> String {
        guard note.isEmpty else {
            return String(String.UnicodeScalarView(note.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 }))
        }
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
