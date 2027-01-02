import Foundation
import Paykit

/// A payment a contact asked this identity for, as Paykit holds it: a one-time request, or one Billing Period of a
/// subscription the user accepted.
struct PaykitIncomingRequest: Identifiable {
    /// Each Billing Period is paid, dismissed and shown on its own.
    struct ID: Hashable {
        let request: RequestId
        /// The Billing Period's start in milliseconds; nil for a one-time request.
        var periodStart: UInt64?

        /// What the payment journal says a payment was for.
        var journalKey: String {
            request.requestHash.hex + (periodStart.map { ":\($0)" } ?? "")
        }

        /// The request and the period that a `journalKey` names.
        static func paid(journalKey: String) -> (requestHash: Data, periodStart: UInt64?)? {
            let parts = journalKey.split(separator: ":")
            guard let hash = parts.first else { return nil }
            return (String(hash).hexaData, parts.dropFirst().first.flatMap { UInt64($0) })
        }
    }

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
        /// The payee may have canceled it since the backup this wallet was restored from, or it may have been paid or canceled
        /// before the server lost the account. The user can pay it, and the review says so.
        case held
        case blocked
        case unavailable
    }

    /// The request it belongs to, which every Billing Period of a subscription shares.
    let requestId: RequestId
    let payee: String
    let amount: Amount
    /// The amount in whole sats, nil for another asset or a fraction of a sat.
    let sats: UInt64?
    /// The amount in USDT atomic units, nil for another asset.
    let usdtUnits: UInt64?
    /// The payee's note; empty for none.
    let note: String
    /// The request's own reference as Paykit has it, which Paykit names when the request is paid.
    let paymentReference: String
    /// When it can't be paid any more, by its expiry or its payment deadline.
    let expiresAt: Date?
    private(set) var status: Status
    /// What it was until its payment began, which it is again when Paykit was never told to pay it.
    private var statusBeforePayment: Status?
    /// Whether a shop sent it, which Bitkit's own requests say by carrying no label.
    let isMerchantRequest: Bool
    /// The endpoint it was paid to, nil unless it is paid and this wallet's payments say.
    var paidEndpoint: String?
    /// Whether this wallet paid an on-chain endpoint from its spending balance.
    var paidViaSpending = false
    /// Paid only by hand, never automatically.
    let manualOnly: Bool
    /// The Billing Period of a subscription it pays, always by hand; nil for a one-time request.
    let period: BillingPeriod?
    /// Not for a period of a subscription that was canceled, or of which Paykit pays nothing, nor for a request whose record
    /// contradicts itself or whose payee is blocked. It is only listed because it was paid or may have been.
    private(set) var isAskedFor: Bool
    /// An Allowance may still pay it, so it doesn't open on its own.
    var awaitsAutomaticPayment = false
    /// An Allowance is paying it, so no list shows it, while a screen that was already open says so.
    private(set) var isBeingPaidAutomatically = false
    /// The wallet hasn't listed all it holds, or can't read its record now, so that can be behind and nothing says that it expired.
    private(set) var mayBeBehind = false
    private var hasExpiryPassed = false
    /// It was paid under an Allowance, as the proof its record holds says, so also after a restore.
    let isAutoPaid: Bool

    /// When the payee made the request, by its own clock; when a Billing Period started.
    let createdAt: Date
    /// Why the payee cancelled the request, in the payee's own words, so it is shown as such and says nothing about whether
    /// the request was paid.
    let stopReason: String?

    /// What a restore left open about the request. The Pay screen says so, and Paykit gets it back when the user pays.
    let held: PaymentRefusal?
    /// Whether it agreed rates, by which Paykit works out what another asset's endpoint gets.
    let hasRates: Bool

    var id: ID {
        ID(request: requestId, periodStart: period?.startsAt)
    }

    var titleKey: String {
        period == nil ? "wallet__payment_request" : "subscriptions__subscription"
    }

    var isPayable: Bool {
        status == .payable || status == .held
    }

    /// Whether its expiry passed while it `mayBeBehind`: nobody can pay it any more, though its record may say that it was paid.
    var isPastExpiry: Bool {
        isPayable && hasExpiryPassed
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
    /// once its expiry passed. Nothing changed for one in `neverMade`, whose payment Paykit was never told of.
    func shown(beingPaid ids: Set<ID>, neverMade: Set<ID> = [], at date: Date = Date()) -> PaykitIncomingRequest {
        var request = self
        if let statusBeforePayment, neverMade.contains(id), !ids.contains(id) {
            request.status = statusBeforePayment
            request.statusBeforePayment = nil
        }
        guard request.isDeclinable else { return request }
        if ids.contains(id) {
            request.statusBeforePayment = request.status
            request.status = .beingPaid
        } else if request.isPayable, isExpired(at: date) {
            request.status = .expired
        } else if request.isPayable {
            request.hasExpiryPassed = expiresAt.map { $0 <= date } ?? false
        }
        return request
    }

    var expiresAtMs: UInt64? {
        expiresAt.map { UInt64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }

    func isExpired(at date: Date) -> Bool {
        !mayBeBehind && expiresAt.map { $0 <= date } ?? false
    }

    /// The request as shown while the wallet hasn't listed all it holds.
    func shownBehind() -> PaykitIncomingRequest {
        var request = notExpiring()
        if status == .expired {
            request.status = .payable
        }
        return request
    }

    /// The request as shown from when the wallet has to list all again: a record still to come may say that it was paid.
    func notExpiring() -> PaykitIncomingRequest {
        var request = self
        request.mayBeBehind = true
        return request
    }

    /// The request as shown while its record can't be read: what had expired when that was last read, at `readAt`, stays so.
    func unread(since readAt: Date?) -> PaykitIncomingRequest {
        (readAt.map { shown(beingPaid: [], at: $0) } ?? self).notExpiring()
    }

    /// The request as shown while an Allowance is paying it.
    func shownBeingPaidAutomatically() -> PaykitIncomingRequest {
        var request = self
        request.isBeingPaidAutomatically = true
        if isPayable {
            request.status = .beingPaid
        }
        return request
    }

    /// The request as shown when only the account's loss leaves open whether it was paid.
    func shownFromBeforeLoss() -> PaykitIncomingRequest {
        guard status == .mayBePaid else { return self }
        var request = self
        request.status = .held
        return request
    }

    /// The request as shown while its payee is blocked, or may be, nil when nothing of it may still be paid.
    func shownWhileBlocked() -> PaykitIncomingRequest? {
        guard !isOver, status != .held else { return nil }
        var request = self
        request.isAskedFor = false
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
        requestId = request.id
        self.payee = payee
        amount = request.amount
        sats = PaykitBitcoin.sats(request.amount)
        usdtUnits = PaykitUsdt.units(request.amount)
        note = request.note
        paymentReference = request.paymentReference
        expiresAt = request.payableUntilMs.map { Date(paykitMs: $0) }
        isMerchantRequest = request.label != nil
        manualOnly = request.manualOnly
        period = nil
        isAskedFor = !request.divergent
        createdAt = Date(paykitMs: request.createdAtMs)
        stopReason = PaykitPaymentReference.stopReason(request.stopReason)
        held = request.held
        hasRates = request.conversion != nil
        isAutoPaid = request.allowance != nil
        status = Self.status(of: request)
    }

    private init(_ request: RecurringRequest, payee: String, period: BillingPeriod, status: Status) {
        requestId = request.id
        self.payee = payee
        amount = request.amount
        sats = PaykitBitcoin.sats(request.amount)
        usdtUnits = PaykitUsdt.units(request.amount)
        note = request.note
        paymentReference = request.paymentReference
        expiresAt = request.periodDeadlineS.map { period.startDate.addingTimeInterval(TimeInterval($0)) }
        isMerchantRequest = request.label != nil
        manualOnly = true
        self.period = period
        isAskedFor = request.asksForPeriods
        createdAt = period.startDate
        stopReason = PaykitPaymentReference.stopReason(request.stopReason)
        held = request.held
        hasRates = request.conversion != nil
        isAutoPaid = request.periods.first { $0.billingPeriod == period }?.allowance != nil
        self.status = status
    }

    /// What a subscription asks for at `now`: a payment for each Billing Period that has started and ended after the user
    /// accepted it, missed ones included. Subscribing schedules nothing, so the user pays each, and a proposal asks for none.
    /// Once canceled only the periods paid, or perhaps paid, stay, as while the wallet hasn't listed all it holds: any other can be paid
    /// by a record that is still to come. `payments` are the wallet's own attempts.
    static func requests(
        _ request: RecurringRequest, payee: String, payments: [PaymentEntry], isListed: Bool = true, now: Date
    ) -> [PaykitIncomingRequest] {
        guard request.wasAccepted else { return [] }
        let recorded = request.periods.map(\.billingPeriod)
        let showsDue = request.asksForPeriods && isListed
        let due = showsDue ? periods(of: request, now: now) : []
        return Set(recorded + due).sorted { $0.startsAt < $1.startsAt }
            .map { PaykitIncomingRequest(request, payee: payee, period: $0, status: status(of: $0, in: request, payments: payments)) }
            .filter { showsDue || [.paid, .beingPaid, .mayBePaid].contains($0.status) }
    }

    /// As many periods as 3.2 listed at most.
    private static let maximumPeriods = 10000

    private static func periods(of request: RecurringRequest, now: Date) -> [BillingPeriod] {
        var periods: [BillingPeriod] = []
        var atMs = max(request.acceptanceCreatedAtMs ?? request.acceptedBy(now).paykitMs, request.recurrence.startsAt)
        while atMs <= now.paykitMs, periods.count < maximumPeriods,
              let period = try? billingPeriodAt(recurrence: request.recurrence, atMs: atMs)
        {
            periods.append(period)
            atMs = period.endsAt
        }
        return periods
    }

    /// Where one Billing Period of an accepted subscription stands. While an attempt to pay it has no known outcome it is
    /// never payable; one whose only attempts failed is. Paykit says whether an attempt still open is under way here, or in
    /// doubt, as after a restore.
    private static func status(of period: BillingPeriod, in request: RecurringRequest, payments: [PaymentEntry]) -> Status {
        let record = request.periods.first { $0.billingPeriod == period }
        let attempts = payments.filter {
            $0.payee == request.id.payee && $0.requestHash == request.id.requestHash && $0.period == period
        }
        if record?.paid == true {
            return .paid
        }
        // Asked first, as Paykit says of this one too that it may be paid.
        if record?.beingPaidHere == true {
            return .beingPaid
        }
        let isPaidByMethod = attempts.contains(where: \.paidByMethod)
        if record?.mayBePaid == true, !isPaidByMethod {
            return .mayBePaid
        }
        if attempts.contains(where: { ![.finished, .abandoned].contains($0.stage) }) {
            return .beingPaid
        }
        if isPaidByMethod {
            return .paid
        }
        return switch request.status {
        case .held: .held
        case .beingPaidHere: .beingPaid
        case .beingHandledByOtherWallet: .handledElsewhere
        case .mayBePaid: .mayBePaid
        case .paid: .paid
        case .open, .subscribed, .ended, .rejected, .cancelled, .expired, .blocked, .divergent, .unrecorded, .other: .payable
        }
    }

    private static func status(of request: OneTimeRequest) -> Status {
        if request.receipt != nil {
            return .paid
        }
        switch request.status {
        case .open: return .payable
        case .beingPaidHere: return .beingPaid
        case .beingHandledByOtherWallet: return .handledElsewhere
        case .mayBePaid: return .mayBePaid
        case .paid: return .paid
        case .rejected: return .declined
        // The user ends a request already tried to be paid with a cancel, which Paykit rejects no more.
        case .cancelled: return request.stoppedBy == .payer ? .declined : .cancelled
        case .expired: return .expired
        case .held: return .held
        case .blocked: return .blocked
        case .divergent, .unrecorded, .other: return .unavailable
        }
    }
}

extension RecurringRequest {
    /// Whether the user is subscribed. Paykit pays a period only once the subscription is accepted, so a period being paid or
    /// paid shows acceptance.
    var isSubscribed: Bool {
        switch status {
        case .subscribed, .beingPaidHere, .beingHandledByOtherWallet, .mayBePaid, .paid: true
        case .held, .blocked, .divergent: acceptanceCreatedAtMs != nil || !periods.isEmpty
        case .open, .ended, .rejected, .cancelled, .expired, .unrecorded, .other: false
        }
    }

    /// Whether the user ever accepted it, as far as Paykit still shows it.
    var wasAccepted: Bool {
        isSubscribed || status == .ended || acceptanceCreatedAtMs != nil || !periods.isEmpty
    }

    /// Where it stands as a subscription; nil for one Bitkit can't show as one. One from a blocked payee isn't listed.
    var subscriptionState: PaykitSubscriptionState? {
        switch status {
        case .open: .proposed
        case .subscribed, .beingPaidHere, .beingHandledByOtherWallet, .mayBePaid, .paid, .ended: .activeRecurring
        case .rejected: .rejected
        case .cancelled: .canceled
        case .expired: .proposalExpired
        case .held: isSubscribed ? .activeRecurring : .proposed
        case .divergent: isSubscribed ? .activeRecurring : nil
        case .blocked, .unrecorded, .other: nil
        }
    }

    /// Whether the user is subscribed but Paykit pays nothing on it, as its record contradicts itself.
    var isUnavailable: Bool {
        subscriptionState == .activeRecurring && (divergent || status == .divergent)
    }

    /// Whether its unpaid periods are the user's to pay: not once it was canceled, nor while its payee is blocked.
    var asksForPeriods: Bool {
        subscriptionState == .activeRecurring && !isUnavailable
    }

    /// Whether the user ended it and its server hasn't recorded that yet, as Paykit names who canceled a request only then.
    var isCancelUnrecorded: Bool {
        status == .cancelled && stoppedBy == nil && wasAccepted
    }

    /// As it is once the user ended it.
    var ended: RecurringRequest {
        var request = self
        request.status = wasAccepted ? .cancelled : .rejected
        return request
    }

    /// The latest time the user can have accepted it, for a record that doesn't tell when that was.
    func acceptedBy(_ now: Date) -> Date {
        periods.map(\.billingPeriod.startDate).min() ?? now
    }
}

extension OneTimeRequest {
    /// As it is once the user declined it.
    var ended: OneTimeRequest {
        var request = self
        request.status = .rejected
        return request
    }

    /// The last moment a payment of it may go out, in Unix milliseconds: the earlier of its expiry and its payment deadline.
    var payableUntilMs: UInt64? {
        [proposalExpiresAtMs, paymentDeadlineMs].compactMap(\.self).min()
    }

    /// What its payee wrote about it; empty for nothing.
    var note: String {
        PaykitPaymentReference.note(metadataJson: metadataJson, label: label, reference: paymentReference)
    }
}

extension RecurringRequest {
    /// The subscription's name, which each of its payments keeps; empty for none.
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

    /// `note` on one line, as a request and its invoice carry it: each line break and other control character becomes a space.
    static func oneLine(_ note: String) -> String {
        withoutControls(
            note.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\u{2028}", with: " ")
                .replacingOccurrences(of: "\u{2029}", with: " ")
        )
    }

    /// `note` as the field keeps it: on one line, and no longer than a note.
    static func entered(_ note: String) -> String {
        capped(oneLine(note))
    }

    static func make(note: String, orderId: UUID) -> String {
        guard note.isEmpty else { return carried(note) }
        let hex = orderId.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        return "bitkit-\(hex.prefix(8))"
    }

    /// `note` as the reference carries it, and so as Paykit's record gives it back. Paykit takes no control characters, so a line
    /// break becomes a space. A note that looks like a generated reference gets a space at its end, or both apps would read it
    /// as no note.
    static func carried(_ note: String) -> String {
        let text = withoutControls(note)
        return isGenerated(text) ? text + " " : text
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
