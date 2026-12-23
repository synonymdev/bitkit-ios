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
    /// The payee's note; empty for none.
    let note: String
    /// When it can't be paid any more, by its expiry or its payment deadline.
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

    /// When the payee made the request, by its own clock.
    let createdAt: Date
    /// Why the payee cancelled the request, in the payee's own words, so it is shown as such and says nothing about whether
    /// the request was paid.
    let stopReason: String?

    /// What a restore left open about the request. The Pay screen says so, and Paykit gets it back when the user pays.
    let held: PaymentRefusal?

    var isPayable: Bool {
        status == .payable || status == .held
    }

    /// Whether it can't be paid any more, or not by this wallet.
    var isOver: Bool {
        switch status {
        case .handledElsewhere, .paid, .declined, .cancelled, .expired, .blocked, .unavailable: true
        case .payable, .held, .beingPaid, .mayBePaid: false
        }
    }

    /// Whether the user can decline it. A blocked payee's request can only be declined.
    var isDeclinable: Bool {
        isPayable || status == .blocked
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
        note = request.note
        expiresAt = request.payableUntilMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
        isMerchantRequest = request.label != nil
        manualOnly = request.manualOnly
        createdAt = Date(timeIntervalSince1970: TimeInterval(request.createdAtMs) / 1000)
        stopReason = PaykitPaymentReference.stopReason(request.stopReason)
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

extension OneTimeRequest {
    /// The last moment a payment of it may go out, in Unix milliseconds: the earlier of its expiry and its payment deadline.
    var payableUntilMs: UInt64? {
        [proposalExpiresAtMs, paymentDeadlineMs].compactMap(\.self).min()
    }

    /// What its payee wrote about it; empty for nothing.
    var note: String {
        PaykitPaymentReference.note(metadataJson: metadataJson, label: label, reference: paymentReference)
    }
}

/// The `paymentReference` of a Bitkit request carries the payee's note, but Paykit requires 1-256 characters, so a request
/// without a note carries `bitkit-` and the order ID's first 8 hex digits, which both apps read back as no note. A shop
/// writes its note in the request's metadata, and its reference is an identifier of its own.
enum PaykitPaymentReference {
    /// Paykit counts code points, of which one emoji can have several.
    static func fits(_ note: String) -> Bool {
        note.unicodeScalars.count <= maxLength
    }

    private static let maxLength = 256

    /// The start of `note` that fits, cut between whole characters.
    static func capped(_ note: String) -> String {
        var length = 0
        return String(note.prefix {
            length += $0.unicodeScalars.count
            return length <= maxLength
        })
    }

    /// Paykit takes no control characters, so a line break becomes a space. A note that looks like a generated reference
    /// gets a space at its end, or both apps would read it as no note.
    static func make(note: String, orderId: UUID) -> String {
        guard note.isEmpty else {
            let text = withoutControls(note)
            return isGenerated(text) ? text + " " : text
        }
        let hex = orderId.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        return "bitkit-\(hex.prefix(8))"
    }

    static func note(_ reference: String) -> String {
        isGenerated(reference) ? "" : reference
    }

    /// The string `note` in a request's metadata. Without one, the payment reference's note, or none for a request with a
    /// label, which a shop sent.
    static func note(metadataJson: Data?, label: String?, reference: String) -> String {
        let metadata = metadataJson.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        return shown(metadata?["note"] as? String) ?? (label == nil ? note(reference) : "")
    }

    /// Why the other side stopped a request; nil when it says nothing.
    static func stopReason(_ reason: String?) -> String? {
        shown(reason)
    }

    /// Text of the other side, no longer than a note and without control characters either; nil when nothing is left of it.
    private static func shown(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = withoutControls(String(text.unicodeScalars.prefix(maxLength))).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

    private static func withoutControls(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 }))
    }

    private static func isGenerated(_ reference: String) -> Bool {
        let hex = reference.dropFirst("bitkit-".count)
        return reference.hasPrefix("bitkit-") && hex.count == 8 && hex.allSatisfy { "0123456789abcdef".contains($0) }
    }
}
