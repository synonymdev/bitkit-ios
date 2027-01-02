import BitkitCore
import Foundation
import Paykit

/// How an endpoint is paid.
enum PaykitDestinationKind: Hashable {
    case bolt11, lnurl, onchain, usdt

    init?(endpoint: String) {
        switch endpoint {
        case PaykitBitcoin.lightningBolt11: self = .bolt11
        case PaykitBitcoin.lightningLnurl: self = .lnurl
        case PaykitUsdt.identifier: self = .usdt
        default:
            guard PaykitBitcoin.isOnchain(endpoint) else { return nil }
            self = .onchain
        }
    }

    var isLightning: Bool {
        self == .bolt11 || self == .lnurl
    }
}

/// One way to pay a request or a contact, as Paykit offers it. The review shows it, and the payment names exactly it, so
/// nothing else is paid.
struct PaykitDestination {
    /// The payee's app whose payment list names the endpoint.
    let appId: Data
    let endpoint: String
    let payload: String
    let payloadHash: Data
    let amount: Amount
    /// One of the contact's public endpoints, which the payment has to name as such.
    var isPublic = false
    /// What Paykit wants the user to have seen before it pays this, such as the price a rate made.
    var confirmations: [PaymentRefusal] = []
    /// How many payments without a request the contact had got from this wallet by the time this was asked for.
    var earlierPayments = 0

    /// Whether the review shows what `refusal` is about, by the exact amount. A blocked payee it doesn't show, nor anything else
    /// Paykit may come to ask for.
    static func isShownInReview(_ refusal: PaymentRefusal) -> Bool {
        switch refusal.kind() {
        case .pricedByRate, .transfer: true
        default: false
        }
    }

    var kind: PaykitDestinationKind? {
        PaykitDestinationKind(endpoint: endpoint)
    }

    /// The invoice, LNURL or address the payload names.
    var value: String {
        guard kind == .usdt else { return payload }
        return PaykitUsdt.address(payload: payload) ?? payload
    }

    /// The amount in the asset's smallest unit, whole sats rounded up.
    var units: UInt64? {
        kind == .usdt ? PaykitUsdt.units(amount) : PaykitBitcoin.satsRoundedUp(amount)
    }

    /// The amount as the review shows it, in the asset it is paid in.
    var price: PaykitAmount? {
        units.map { PaykitAmount(asset: kind == .usdt ? .usdt : .btc, atomic: $0) }
    }

    /// Whether it takes what `other` reads, a dollar being one USDT.
    func costs(_ other: PaykitAmount) -> Bool {
        price == other || other.asset == .usd && kind == .usdt && units != nil && units == PaykitUsdt.units(ofValue: other.value)
    }

    func isAmount(_ other: Amount) -> Bool {
        guard amount.asset == other.asset else { return false }
        return kind == .usdt ? PaykitUsdt.units(amount) == PaykitUsdt.units(other) : PaykitBitcoin.msats(amount) == PaykitBitcoin.msats(other)
    }

    /// The payment request the scanner reads the destinations from: an address with its invoice, else the first one.
    static func paymentRequest(from destinations: [PaykitDestination]) -> String {
        let onchain = destinations.first { $0.kind == .onchain }
        guard let onchain, let bolt11 = destinations.first(where: { $0.kind == .bolt11 }) else {
            return destinations.first?.value ?? ""
        }
        var allowedCharacters = CharacterSet.urlQueryAllowed
        allowedCharacters.remove(charactersIn: "?&=")
        let invoice = bolt11.value.addingPercentEncoding(withAllowedCharacters: allowedCharacters) ?? bolt11.value
        return "bitcoin:\(onchain.value)?lightning=\(invoice)"
    }
}

extension PaymentRefusal {
    /// Paykit gives a refusal's own code only at the start of its fixed text, as in "identity_unavailable: …".
    var code: String {
        String(reason().prefix { $0 != ":" })
    }

    /// The loss of the account, where the payment is in doubt only because of it: it may have been made, or the request canceled,
    /// before that. Any other sign of an earlier payment leaves it blocked. `obligation` and `step` only name what Paykit checked, so
    /// they say nothing against paying.
    var onlyLoss: ProviderLossBoundary? {
        guard case let .mayBePaid(doubt?) = kind(), let loss = doubt.beforeLoss else { return nil }
        let isOnly = doubt.restored.isEmpty && doubt.unknown.isEmpty && doubt.orphaned.isEmpty && doubt.pendingAtMethod.isEmpty
            && doubt.otherAppFailed.isEmpty && !doubt.nextPossiblyDuplicate && !doubt.divergent && !doubt.afterDistrust
            && !doubt.earlyPin && !doubt.unverifiedHistory && !doubt.mayBeMoved && !doubt.claimDeletedByAge
        return isOnly ? loss : nil
    }
}

extension PaykitIncomingRequest {
    /// What the user should know before paying it at one of `destinations`.
    func warningKeys(payingAt destinations: [PaykitDestination]) -> [String] {
        var keys: [String] = []
        if held != nil {
            keys.append("wallet__payment_request_held_after_restore")
        }
        if destinations.contains(where: { $0.confirmations.contains { $0.onlyLoss != nil } }) {
            keys.append(period == nil ? "wallet__payment_request_before_loss" : "subscriptions__payment_before_loss")
        }
        return keys
    }
}

extension PaykitDestination: Hashable {
    static func == (lhs: PaykitDestination, rhs: PaykitDestination) -> Bool {
        lhs.appId == rhs.appId && lhs.endpoint == rhs.endpoint && lhs.payload == rhs.payload && lhs.payloadHash == rhs.payloadHash &&
            lhs.amount == rhs.amount && lhs.isPublic == rhs.isPublic
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(appId)
        hasher.combine(endpoint)
        hasher.combine(payloadHash)
    }
}
