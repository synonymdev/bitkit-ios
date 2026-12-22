import Foundation

struct PaykitPaymentRequestTarget: Identifiable, Equatable, Hashable {
    let publicKey: String

    var id: String {
        publicKey
    }
}

/// Whether the contacts a payment can be requested from are known.
enum PaykitPaymentRequestTargetsStatus: Equatable {
    case loading
    case loaded
    case failed
}

struct PaykitPaymentRequestDraft: Hashable {
    let amount: PaykitAmount
    var acceptedPaymentEndpointIdentifiers: [String]?
    let note: String
    let expiresAt: Date

    init(amount: PaykitAmount, acceptedPaymentEndpointIdentifiers: [String]? = nil, note: String, expiresAt: Date) {
        self.amount = amount
        self.acceptedPaymentEndpointIdentifiers = acceptedPaymentEndpointIdentifiers
        self.note = note
        self.expiresAt = expiresAt
    }
}

enum PaykitPaymentRequestService {
    /// The endpoint identifiers this wallet can be paid at, in the order a payer is offered them.
    static func acceptedPaymentEndpointIdentifiers(
        canReceiveLightning: Bool,
        isUsdtEnabled: Bool = Env.isUsdtEnabled && UsdtPreference.isEnabled()
    ) -> [String] {
        (canReceiveLightning ? [PaykitBitcoin.lightningBolt11] : [])
            + PaykitBitcoin.onchainIdentifiers()
            + (isUsdtEnabled ? [PaykitUsdt.identifier] : [])
    }
}

extension ContactsManager {
    /// The contacts a payment or subscription can be requested from. Paykit tells nothing about what a contact's wallet
    /// can do before a message reaches it, so every saved contact is one.
    var paymentRequestTargets: [PaykitPaymentRequestTarget] {
        contacts.map { PaykitPaymentRequestTarget(publicKey: $0.publicKey) }
    }

    var paymentRequestTargetsStatus: PaykitPaymentRequestTargetsStatus {
        if hasLoaded {
            return .loaded
        }
        return loadErrorMessage == nil || isAwaitingFirstLoad ? .loading : .failed
    }

    func paymentRequestTarget(publicKey: String) -> PaykitPaymentRequestTarget? {
        paymentRequestTargets.first { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }
    }
}
