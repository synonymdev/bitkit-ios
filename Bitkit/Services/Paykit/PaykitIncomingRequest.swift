import Foundation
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
    /// A recurring request's periods; nil for a one-time request.
    var recurrence: Recurrence?
    /// The Billing Period a payment now pays, for a recurring request with a current period.
    var period: BillingPeriod?
    /// The user accepted the recurring request; each period is still paid by hand.
    var isSubscribed = false
    /// A recurring request's Billing Periods already paid.
    var paidPeriods: [BillingPeriod] = []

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

    /// A recurring request, payable for the Billing Period containing `now` while that period isn't paid. Subscribing
    /// schedules nothing: the user pays each period.
    init?(_ request: RecurringRequest, payee: String, now: Date) {
        let nowMs = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        id = request.id
        self.payee = payee
        amount = request.amount
        sats = PaykitBitcoin.sats(request.amount)
        usdtUnits = PaykitUsdt.units(request.amount)
        note = request.label ?? PaykitPaymentReference.note(request.paymentReference)
        expiresAt = request.proposalExpiresAtMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
        manualOnly = request.manualOnly
        recurrence = request.recurrence
        isSubscribed = Self.isSubscribed(request)
        paidPeriods = request.periods.filter(\.paid).map(\.billingPeriod)
        // Before the first period starts, its acceptance pays the first period.
        let current = try? billingPeriodAt(recurrence: request.recurrence, atMs: max(nowMs, request.recurrence.startsAt))
        let isCurrentPaid = current.map { period in request.periods.contains { $0.billingPeriod == period && $0.paid } } ?? false
        period = isCurrentPaid ? nil : current
        status = Self.status(request.status, hasPayablePeriod: period != nil, isCurrentPaid: isCurrentPaid)
    }

    /// Paykit pays a period only once the subscription is accepted, so a period being paid or paid shows acceptance; a
    /// held, blocked or divergent request counts as accepted when it has a period record.
    static func isSubscribed(_ request: RecurringRequest) -> Bool {
        switch request.status {
        case .subscribed, .beingPaidHere, .beingHandledByOtherWallet, .mayBePaid, .paid: true
        case .held, .blocked, .divergent: !request.periods.isEmpty
        case .open, .ended, .rejected, .cancelled, .expired, .unrecorded, .other: false
        }
    }

    /// Only a current, unpaid period is payable: without one, a doubtful attempt counts as that period's payment.
    static func status(_ status: RecurringRequestStatus, hasPayablePeriod: Bool, isCurrentPaid: Bool) -> Status {
        switch status {
        case .open, .subscribed: hasPayablePeriod ? .payable : isCurrentPaid ? .paid : .expired
        case .beingPaidHere: .beingPaid
        case .beingHandledByOtherWallet: .handledElsewhere
        case .mayBePaid: hasPayablePeriod ? .mayBePaid : isCurrentPaid ? .paid : .expired
        case .paid: .paid
        case .ended, .cancelled: .cancelled
        case .rejected: .declined
        case .expired: .expired
        // Held or blocked, a request still has nothing to pay once its current period is paid or it ended.
        case .held, .divergent: hasPayablePeriod ? .held : isCurrentPaid ? .paid : .expired
        case .blocked: hasPayablePeriod ? .blocked : isCurrentPaid ? .paid : .expired
        case .unrecorded, .other: .unavailable
        }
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
