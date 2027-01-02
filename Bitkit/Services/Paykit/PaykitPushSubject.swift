import BitkitCore
import Foundation
import Paykit

// What the app and the notification extension both know of the requests and offers that an alert can name.

/// What a named alert is about: a payment request, or a contact's offer that the user answers.
enum PaykitPushSubject: Hashable, Sendable {
    /// A one-time request. No alert names a Billing Period of a subscription.
    case request(RequestId)
    /// A subscription the contact proposed.
    case subscription(RequestId)
    /// An Allowance the contact asks this wallet to pay under.
    case allowance(record: Data, contact: Data)

    private static let subscriptionMark = "subscription"
    private static let allowanceMark = "allowance"

    /// Nil for anything but what `text` wrote.
    init?(text: String) {
        let parts = text.split(separator: ":").map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let (contact, record) = (parts[parts.count - 2].hexaData, parts[parts.count - 1].hexaData)
        let subject: Self
        switch parts.dropLast(2).first {
        case nil: subject = .request(RequestId(payee: contact, requestHash: record))
        case Self.subscriptionMark: subject = .subscription(RequestId(payee: contact, requestHash: record))
        case Self.allowanceMark: subject = .allowance(record: record, contact: contact)
        default: return nil
        }
        guard contact.count == 32, record.count == 32, subject.text == text else { return nil }
        self = subject
    }

    /// As the alert and this device's files name it.
    var text: String {
        switch self {
        case let .request(id): id.key
        case let .subscription(id): "\(Self.subscriptionMark):\(id.key)"
        case let .allowance(record, contact): "\(Self.allowanceMark):\(contact.hex):\(record.hex)"
        }
    }

    /// Who sent it.
    var contact: Data {
        switch self {
        case let .request(id), let .subscription(id): id.payee
        case let .allowance(_, contact): contact
        }
    }

    var isOffer: Bool {
        if case .request = self {
            return false
        }
        return true
    }
}

/// A contact's offer as a wake lists it.
struct PaykitPushOffer {
    let subject: PaykitPushSubject
    /// The contact's public key.
    let contact: String
    /// By the contact's own clock; nil for an Allowance, whose proposal has no time.
    let createdAt: Date?
    private let isUnanswered: Bool
    private let expiresAt: Date?

    /// Nil for one whose record may still say anything, as while it is held or contradicts itself, for a blocked contact's, which can wait
    /// again, and for an amount Bitkit doesn't show.
    init?(_ request: RecurringRequest, contact: String) {
        switch request.status {
        case .open: isUnanswered = true
        case .subscribed, .beingPaidHere, .beingHandledByOtherWallet, .mayBePaid, .paid, .ended, .rejected, .cancelled, .expired:
            isUnanswered = false
        case .held, .unrecorded, .divergent, .blocked, .other: return nil
        }
        guard !isUnanswered || PaykitAmount(request.amount) != nil else { return nil }
        subject = .subscription(request.id)
        self.contact = contact
        createdAt = Date(paykitMs: request.createdAtMs)
        expiresAt = [request.proposalExpiresAtMs.map(Date.init(paykitMs:)), request.recurrence.endDate].compactMap { $0 }.min()
    }

    /// Nil also for one the user is never asked about: their own, one the contact pays under, which the app accepts by itself, and one with
    /// other limits than Bitkit's.
    init?(_ allowance: AllowanceView, contact: String) {
        guard !allowance.proposedHere, allowance.role != .allowee else { return nil }
        switch allowance.status {
        case .proposed: isUnanswered = true
        case .accepted, .rejected, .ended, .conflicted: isUnanswered = false
        case .awaitingConflictCheck, .other: return nil
        }
        guard !isUnanswered || allowance.role == .allower && allowance.terms?.bitkitLimits != nil else { return nil }
        subject = .allowance(record: allowance.record, contact: allowance.counterparty)
        self.contact = contact
        createdAt = nil
        expiresAt = nil
    }

    /// Whether it waits for the user's answer. One that doesn't never does again.
    func isOpen(at date: Date) -> Bool {
        isUnanswered && expiresAt.map { $0 > date } ?? true
    }
}

/// What opened by itself before, per identity, as the app keeps it: the requests in their own file and the offers in what it saves for the
/// wallet backup.
struct PaykitPushShown {
    var requests: Set<PaykitIncomingRequest.ID> = []
    /// By `RequestId.key`. Nil where that can't be read.
    var subscriptions: Set<String>? = []
    /// By record, in hex. Nil where that can't be read.
    var allowances: Set<String>? = []

    /// The parts of `PaykitWalletBackup` that say so.
    private struct Backup: Decodable {
        struct Entry: Decodable {
            let presented: Bool?
        }

        let subscriptions: [String: [String: Entry]]?
        let allowances: [String: [String: Entry]]?
    }

    /// Throws where the shown requests can't be read, which a wake must tell from an identity that was shown nothing yet. A backup that
    /// can't be read holds back the offers alone.
    static func load(for identity: String, backup: () throws -> Data? = { try Keychain.load(key: .paykitWalletBackup) }) throws -> Self {
        var shown = try Self(requests: PaykitShownRequests.shown(for: identity))
        do {
            guard let data = try backup() else { return shown }
            let kept = try JSONDecoder().decode(Backup.self, from: data)
            let key = try BitkitCore.pubkyPublicKeyToBytes(value: identity).hex
            func presented(_ entries: [String: [String: Backup.Entry]]?) -> Set<String> {
                Set((entries?[key] ?? [:]).filter { $0.value.presented == true }.keys)
            }
            shown.subscriptions = presented(kept.subscriptions)
            shown.allowances = presented(kept.allowances)
        } catch {
            shown.subscriptions = nil
            shown.allowances = nil
        }
        return shown
    }

    /// Also where that can't be read.
    func contains(_ subject: PaykitPushSubject) -> Bool {
        switch subject {
        case let .request(id): requests.contains(PaykitIncomingRequest.ID(request: id))
        case let .subscription(id): subscriptions?.contains(id.key) ?? true
        case let .allowance(record, _): allowances?.contains(record.hex) ?? true
        }
    }
}

extension AllowanceTerms {
    /// The anchor of the calendar month by which Bitkit's own terms limit.
    static let bitkitMonthAnchor = "2025-01-01T00:00:00Z"

    /// Nil for other terms than Bitkit's own: bitcoin, a whole-sat maximum for each payment and one limit for each calendar
    /// month, nothing else capped.
    var bitkitLimits: (perPayment: UInt64, monthly: UInt64)? {
        guard asset == PaykitBitcoin.asset, lifetimeAmountLimit == nil, periodLimits.count == 1,
              activeFrom == nil, expiresAt == nil, allowedPaymentEndpointIdentifiers == nil,
              perPaymentAmount.flatMap({ PaykitBitcoin.sats($0.minimum) }) == 0,
              let limit = periodLimits.first, limit.paymentCountLimit == nil,
              case let .anchored(every, unit, anchor) = limit.period, every == 1, unit == "month",
              anchor == Self.bitkitMonthAnchor,
              let monthly = limit.amountLimit.flatMap(PaykitBitcoin.sats),
              let perPayment = perPaymentAmount.flatMap({ PaykitBitcoin.sats($0.maximum) })
        else { return nil }
        return (perPayment, monthly)
    }
}
