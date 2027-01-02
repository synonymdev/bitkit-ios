import Foundation
import Paykit

/// The incoming requests, and the subscriptions' Billing Periods, whose sheet was shown, per identity and across launches, as
/// master keeps them: a shown one, dismissed or not, never opens on its own again. A wipe clears them with the rest of the
/// keychain.
struct PaykitShownRequests: Sendable {
    var load: @Sendable (String) -> Set<PaykitIncomingRequest.ID>
    var save: @Sendable (Set<PaykitIncomingRequest.ID>, String) -> Void

    func markShown(_ id: PaykitIncomingRequest.ID, identity: String) {
        markShown([id], identity: identity)
    }

    func markShown(_ ids: Set<PaykitIncomingRequest.ID>, identity: String) {
        guard !ids.isEmpty else { return }
        let shown = load(identity)
        guard !ids.isSubset(of: shown) else { return }
        save(shown.union(ids), identity)
    }

    /// A wake must distinguish a failed read from an identity that has seen no requests yet.
    static func shown(for identity: String) throws -> Set<PaykitIncomingRequest.ID> {
        guard let key = PubkyPublicKeyFormat.normalized(identity) else { return [] }
        return try Set(stored()[key, default: []].compactMap(requestId))
    }

    static let keychain = PaykitShownRequests(
        load: { (try? PaykitShownRequests.shown(for: $0)) ?? [] },
        save: { ids, identity in
            guard let key = PubkyPublicKeyFormat.normalized(identity) else { return }
            do {
                // A read that fails saves nothing, so the other identities' ids stay.
                var all = try PaykitShownRequests.stored()
                all[key] = ids.map(PaykitShownRequests.text).sorted()
                try Keychain.upsert(key: .paykitShownPaymentRequests, data: JSONEncoder().encode(all))
            } catch {
                Logger.warn("Failed to save the shown payment requests: \(error)", context: "PaymentRequestPresenter")
            }
        }
    )

    private static func stored() throws -> [String: [String]] {
        guard let data = try Keychain.load(key: .paykitShownPaymentRequests) else { return [:] }
        return try JSONDecoder().decode([String: [String]].self, from: data)
    }

    static func text(_ id: PaykitIncomingRequest.ID) -> String {
        id.request.key + (id.periodStart.map { ":\($0)" } ?? "")
    }

    static func requestId(_ text: String) -> PaykitIncomingRequest.ID? {
        let parts = text.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let request = RequestId(payee: String(parts[0]).hexaData, requestHash: String(parts[1]).hexaData)
        guard parts.count == 3 else { return PaykitIncomingRequest.ID(request: request) }
        return UInt64(parts[2]).map { PaykitIncomingRequest.ID(request: request, periodStart: $0) }
    }
}
