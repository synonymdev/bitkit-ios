import Foundation

struct PaykitPaymentRequestTarget: Identifiable, Equatable, Hashable {
    let publicKey: String

    var id: String {
        publicKey
    }
}

/// Whether a payment can be requested from a contact, as far as its public files tell.
enum PaykitRequestReach {
    case reachable
    case unreachable
    /// Its public files couldn't be read, so sending the request finds out.
    case unknown
}

/// The public document that lists the apps an identity connected to Pubky Dispatch, which Paykit runs on. Its signature
/// isn't checked: it only decides which contacts are offered, and sending a request does the full check.
enum DispatchIdentityDocument {
    static let path = "/pub/pubky-dispatch/v1/identity.json"
    static let maxBytes: UInt64 = 1024 * 1024

    private struct Signed: Decodable {
        let body: String
    }

    private struct Body: Decodable {
        struct App: Decodable {}

        let apps: [App]
    }

    /// The list is empty after the last app was disconnected.
    static func listsAnApp(_ document: Data) throws -> Bool {
        let signed = try JSONDecoder().decode(Signed.self, from: document)
        var base64 = signed.body.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let body = Data(base64Encoded: base64) else { throw CocoaError(.coderReadCorrupt) }
        return try !JSONDecoder().decode(Body.self, from: body).apps.isEmpty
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
    /// The contacts a payment or subscription can be requested from: those checked, without the ones that use no Paykit app.
    /// None until the wallet told who is a contact.
    var paymentRequestTargets: [PaykitPaymentRequestTarget] {
        guard hasLoaded else { return [] }
        return contacts.filter { [.reachable, .unknown].contains(paymentRequestReach[$0.publicKey]) }
            .map { PaykitPaymentRequestTarget(publicKey: $0.publicKey) }
    }

    var paymentRequestTargetsStatus: PaykitPaymentRequestTargetsStatus {
        paymentRequestTargetsStatus()
    }

    /// Unless a load is still to come, nothing loads the contacts while the sign-in is deferred.
    func paymentRequestTargetsStatus(isSignInDeferred: Bool = false) -> PaykitPaymentRequestTargetsStatus {
        if hasLoaded {
            return contacts.allSatisfy { paymentRequestReach[$0.publicKey] != nil } ? .loaded : .loading
        }
        guard isLoadMissing else { return .loading }
        return listLoadError == nil && !isSignInDeferred ? .loading : .failed
    }

    func paymentRequestTarget(publicKey: String) -> PaykitPaymentRequestTarget? {
        paymentRequestTargets.first { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }
    }
}
