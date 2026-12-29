import Foundation
import Paykit

/// A subscription as its screens show it: one the user pays, received as a recurring request, or one the user created, sent
/// as a recurring request.
struct PaykitSubscription: Identifiable, Hashable {
    enum ID: Hashable {
        case incoming(RequestId)
        case sent(UUID)
    }

    enum DeliveryStatus: Hashable {
        case sent
        /// Paykit has it and sends it as soon as it can.
        case queued
        /// Paykit didn't answer yet.
        case sending
        case neverSent
        /// Its delivery failed, though it may have reached the payer.
        case failed
    }

    let id: ID
    let counterparty: String
    let amount: Amount
    /// The amount in the smallest unit of its asset.
    let price: PaykitAmount
    let note: String?
    let proposalExpiresAt: Date?
    let recurrence: Recurrence
    /// The endpoint identifiers its terms accept that Bitkit can pay each period to. For one the user created, those Paykit's
    /// record names, empty while it isn't read.
    private(set) var acceptedPaymentEndpointIdentifiers: [String]
    /// Whether its terms take USDT alone, for a price in USDT or in dollars at a rate they fix.
    let isSettledInUsdt: Bool
    /// The payee may have canceled the proposal since the backup this wallet was restored from, which its review says.
    let isHeld: Bool
    /// Paykit pays nothing on it now, so it isn't active, though it never ended.
    let isUnavailable: Bool
    let metadata: PaykitSubscriptionMetadata
    let wasAccepted: Bool
    /// How far the proposal of a subscription the user created got; nil for one the user pays.
    let deliveryStatus: DeliveryStatus?
    let lifecycleState: PaykitSubscriptionState
    /// Paykit lists it as ended, which it tells by its server's time; this phone's clock may not be at its end date yet.
    let isListedEnded: Bool
    /// No complete list was read since the deadline of its proposal, so a record still to come may say that it was accepted.
    private var mayBeBehind = false
    let paidPeriods: [BillingPeriod]
    /// The periods of one the user created whose payment has a proof but isn't confirmed yet, so none counts as paid.
    let submittedPeriods: [BillingPeriod]

    /// The recurring request a contact sent; nil for a one-time request and for one in a state or an asset Bitkit doesn't show.
    init?(_ request: RecurringRequest, payee: String) {
        guard let state = request.subscriptionState, let price = PaykitAmount(request.amount) else { return nil }
        let note = request.note
        id = .incoming(request.id)
        counterparty = payee
        amount = request.amount
        self.price = price
        self.note = note.isEmpty ? nil : note
        proposalExpiresAt = request.proposalExpiresAtMs.map { Date(paykitMs: $0) }
        recurrence = request.recurrence
        acceptedPaymentEndpointIdentifiers = Self.payableEndpoints(of: request, price: price.asset)
        isSettledInUsdt = Self.isSettledInUsdt(request, price: price.asset)
        isHeld = request.held != nil
        isUnavailable = request.isUnavailable
        metadata = PaykitSubscriptionMetadata(json: request.metadataJson)
        wasAccepted = request.wasAccepted
        deliveryStatus = nil
        lifecycleState = state
        isListedEnded = request.status == .ended
        paidPeriods = request.periods.filter(\.paid).map(\.billingPeriod)
        submittedPeriods = []
    }

    /// The recurring request this wallet sent; nil for a one-time request.
    init?(_ request: PaykitSentRequest) {
        guard let frequency = request.frequency else { return nil }
        id = .sent(request.id)
        counterparty = request.payer
        amount = request.price.wire
        price = request.price
        note = request.note.isEmpty ? nil : request.note
        proposalExpiresAt = request.expiresAt
        recurrence = frequency.recurrence(startingAt: request.createdAt)
        acceptedPaymentEndpointIdentifiers = []
        isSettledInUsdt = false
        isHeld = false
        isUnavailable = false
        metadata = PaykitSubscriptionMetadata(json: request.metadataJson)
        isListedEnded = false
        paidPeriods = (request.paidPeriods ?? []).map(\.billingPeriod)
        submittedPeriods = (request.submittedPeriods ?? []).map(\.billingPeriod)
        let isAccepted = [.accepted, .proofReceived, .paid].contains(request.status)
        wasAccepted = isAccepted || !paidPeriods.isEmpty
        // Paykit has no record of one that never went out, also of one it gave a request hash and the server then refused.
        let isUnsent = request.status == .failed && request.record == nil
        deliveryStatus = switch request.status {
        case .sending: request.isWithPaykit ? .queued : .sending
        case .failed: isUnsent ? .neverSent : .failed
        default: .sent
        }
        lifecycleState = switch request.status {
        case .accepted, .proofReceived, .paid: .activeRecurring
        case .declined: .rejected
        case .cancelled: .canceled
        // One that was never sent is over, but the payer may have one whose delivery failed.
        case .failed: isUnsent ? .rejected : .proposed
        case .sending, .requested, .expired: .proposed
        }
    }

    private static func isSettledInUsdt(_ request: RecurringRequest, price: PaykitAsset) -> Bool {
        guard request.acceptedEndpointIdentifiers == [PaykitUsdt.identifier] else { return false }
        return switch (price, request.conversion) {
        case (.usdt, nil), (.usd, .fixed): true
        default: false
        }
    }

    /// Terms that name no endpoint identifier accept every one.
    private static func payableEndpoints(of request: RecurringRequest, price: PaykitAsset) -> [String] {
        var endpoints = request.acceptedEndpointIdentifiers
            ?? [PaykitBitcoin.lightningBolt11, PaykitBitcoin.lightningLnurl] + PaykitBitcoin.onchainIdentifiers() + [PaykitUsdt.identifier]
        if case let .endpoints(named) = request.destination, !request.perPeriodEndpoints {
            // Every period is paid to these, but an invoice can be paid once and an address is never paid for a second period.
            let reusable = [PaykitBitcoin.lightningLnurl, PaykitUsdt.identifier]
            endpoints = endpoints.filter { endpoint in reusable.contains(endpoint) && named.contains { $0.identifier == endpoint } }
        }
        return endpoints.filter { isPriced($0, in: price, conversion: request.conversion) }
    }

    /// Whether Bitkit can pay the price to the endpoint: in its own asset, or by a rate the terms or each period's details
    /// give, as Paykit takes no market rate. A price in USDT is only paid in USDT.
    private static func isPriced(_ endpoint: String, in price: PaykitAsset, conversion: RequestConversion?) -> Bool {
        guard let asset = PaykitRequestPricing.asset(ofEndpoint: endpoint) else { return false }
        guard asset != price else { return true }
        guard price != .usdt else { return false }
        return switch conversion {
        // A rate is for an asset, or for an asset on one rail.
        case let .fixed(rates): rates.contains { endpoint.hasPrefix("\($0.asset)-") }
        case .perPeriod: true
        case nil: false
        }
    }

    /// The request a contact sent; nil for one the user created.
    var incomingRequest: RequestId? {
        if case let .incoming(request) = id {
            return request
        }
        return nil
    }

    var paymentRequestId: String {
        switch id {
        case let .incoming(request): request.requestHash.hex
        case let .sent(order): order.uuidString
        }
    }

    var isCreatedByUser: Bool {
        if case .sent = id {
            return true
        }
        return false
    }

    var isPayer: Bool {
        !isCreatedByUser
    }

    var isProposal: Bool {
        lifecycleState == .proposed
    }

    func isProposalVisible(at date: Date) -> Bool {
        (isProposal || lifecycleState == .proposalExpired) && (mayBeBehind || !hasProposalExpired(at: date))
            && (recurrence.endDate.map { $0 > date } ?? true)
    }

    /// Whether Paykit called the proposal expired, or its deadline passed on this phone's clock.
    private func hasProposalExpired(at date: Date) -> Bool {
        lifecycleState == .proposalExpired || isProposal && proposalExpiresAt.map { $0 <= date } ?? false
    }

    /// The subscription as shown until a complete list says that its proposal expired. Nothing can be done with one that has.
    func notExpiring() -> PaykitSubscription {
        var subscription = self
        subscription.mayBeBehind = true
        return subscription
    }

    /// The one way the terms of one the user created accept, as the balance it is paid from; nil for several ways, and where
    /// the terms aren't known here.
    var onlyWay: PaykitPaymentOption? {
        guard isCreatedByUser else { return nil }
        let ways = Set(acceptedPaymentEndpointIdentifiers.map { PaykitPaymentOption(endpoint: $0) })
        return ways.count == 1 ? ways.first ?? nil : nil
    }

    func accepting(_ identifiers: [String]) -> PaykitSubscription {
        var subscription = self
        subscription.acceptedPaymentEndpointIdentifiers = identifiers
        return subscription
    }

    /// Whether the user can accept it: its frequency and one of its payment methods are Bitkit's.
    func isProposalActionable(at date: Date) -> Bool {
        isPayer && isProposalVisible(at: date) && !hasProposalExpired(at: date) && recurrence.unit.isSupported
            && !acceptedPaymentEndpointIdentifiers.isEmpty
            && (try? billingPeriodAt(recurrence: recurrence, atMs: max(date.paykitMs, recurrence.startsAt))) != nil
    }

    func isActive(at date: Date) -> Bool {
        !isUnavailable && lifecycleState == .activeRecurring && recurrence.endDate.map { $0 > date } ?? true
    }

    /// A canceled subscription is paid up to its last paid period, whatever its fixed end date.
    var canceledPaidThrough: Date? {
        lifecycleState == .canceled ? paidPeriods.map(\.endDate).max() : nil
    }

    /// The paid-through date of a canceled subscription that still runs; nil otherwise.
    func canceledPaidThroughDate(at date: Date) -> Date? {
        canceledPaidThrough.flatMap { $0 > date ? $0 : nil }
    }

    /// Active, or canceled with its last paid period still ahead: it runs until its paid-through date.
    func runsUntilPaidThrough(at date: Date) -> Bool {
        isActive(at: date) || canceledPaidThroughDate(at: date) != nil
    }

    /// The detail's timing cell needs a date to show: active, or an end date from the terms or a paid period. One that is
    /// unavailable neither renews nor ended.
    func showsTiming(at date: Date) -> Bool {
        isActive(at: date) || (isExpired(at: date) || !isUnavailable) && subscriptionEndDate(subscription: self) != nil
    }

    /// Expired or unavailable, and so not running; a canceled subscription is not lapsed before its paid-through date.
    func isLapsed(at date: Date) -> Bool {
        (isExpired(at: date) || isUnavailable) && !runsUntilPaidThrough(at: date)
    }

    func isCreatedVisible(at date: Date) -> Bool {
        isCreatedByUser && (isProposalVisible(at: date) || isActive(at: date) || canceledPaidThroughDate(at: date) != nil)
    }

    func isExpiredVisible(at date: Date) -> Bool {
        isUnavailable || deliveryStatus == .neverSent ||
            isExpired(at: date) && (isPayer ? wasAccepted : !(paidPeriods + submittedPeriods).isEmpty)
    }

    func canCancel(at date: Date) -> Bool {
        guard recurrence.endsAt == nil else { return false }
        if isCreatedByUser {
            return isProposalVisible(at: date) && !hasProposalExpired(at: date) || isActive(at: date)
        }
        return isActive(at: date) || isUnavailable
    }

    func isExpired(at date: Date) -> Bool {
        lifecycleState == .canceled || lifecycleState == .rejected || (!mayBeBehind && hasProposalExpired(at: date)) ||
            (recurrence.endDate.map { $0 <= date } ?? false)
    }
}

/// A subscription that still runs, whichever side pays it, as the deletion of the profile looks at it, which has to end it.
struct PaykitRunningSubscription: Equatable, Sendable {
    let id: PaykitSubscription.ID
    /// Its fixed end date, before which the user can't end it.
    var endsAt: Date?
    /// Whether the Subscriptions screen shows it as active: not one with a blocked contact, nor one just canceled.
    var isShown = true
    /// Whether a payment of it is under way here or may have gone out.
    var mayBePaid = false
}

struct PaykitRunningSubscriptions: Equatable, Sendable {
    let subscriptions: [PaykitRunningSubscription]
    /// Whether each record could be read, as another one may be one more of them.
    let isWhole: Bool
}

/// What has to end before the profile goes, and whether a contact still has to hear of an earlier cancel.
struct PaykitBeforeProfileDeletion: Sendable {
    let running: PaykitRunningSubscriptions
    /// Whether the wallet can still record an end.
    let canEnd: Bool
    var isCancelOnItsWay = false

    /// The subscriptions to end. One with a blocked contact counts too, as it goes on though no screen shows it. Where none can end
    /// here it keeps no profile, as before. Throws before anything ends where one can't: with a fixed end date, with a payment that
    /// may have gone out, or beside a record that can't be opened, as that can be of one more.
    func toEnd() throws -> [PaykitRunningSubscription] {
        let found = running.subscriptions.filter { $0.isShown || canEnd }
        if !canEnd || !running.isWhole || found.contains(where: { $0.endsAt != nil || $0.mayBePaid }) {
            try PaykitContactsError.requireNoActiveSubscription(found.map(\.endsAt))
        }
        return found
    }
}

/// What a subscription's terms say about it beyond its name. The other side wrote it, so it is untrusted text.
struct PaykitSubscriptionMetadata: Hashable {
    let description: String?
    let benefits: [String]
    let iconURI: String?

    init(json: Data?) {
        guard let json, let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let subscription = object["subscription"] as? [String: Any],
              subscription["version"] as? Int == 1
        else {
            description = nil
            benefits = []
            iconURI = nil
            return
        }

        description = Self.trimmed(subscription["description"] as? String, limit: 1024)
        benefits = (subscription["benefits"] as? [String] ?? [])
            .prefix(8)
            .compactMap { Self.trimmed($0, limit: 160) }
        iconURI = Self.trimmed(subscription["icon_uri"] as? String, limit: 512)
            .flatMap { $0.hasPrefix("pubky://") ? $0 : nil }
    }

    private static func trimmed(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(limit))
    }
}

extension PaykitAmount {
    /// An amount in an asset Bitkit knows, a fraction of a sat rounded up as the wallet pays whole sats; nil for any other.
    init?(_ amount: Amount) {
        if let sats = PaykitBitcoin.sats(amount) ?? PaykitBitcoin.satsRoundedUp(amount) {
            self.init(asset: .btc, atomic: sats)
        } else if let asset = PaykitAsset(rawValue: amount.asset), asset != .btc,
                  let known = try? PaykitAmount(asset: asset, value: amount.value)
        {
            self = known
        } else {
            return nil
        }
    }
}
