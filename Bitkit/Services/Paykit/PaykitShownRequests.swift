import Foundation
import Paykit

/// The incoming requests whose sheet was shown, per identity and across launches, as master keeps them: a shown request,
/// dismissed or not, never opens on its own again. A wipe clears them with the rest of the keychain.
struct PaykitShownRequests: Sendable {
    var load: @Sendable (String) -> Set<RequestId>
    var save: @Sendable (Set<RequestId>, String) -> Void

    func markShown(_ id: RequestId, identity: String) {
        var ids = load(identity)
        guard ids.insert(id).inserted else { return }
        save(ids, identity)
    }

    static let keychain = PaykitShownRequests(
        load: { identity in
            guard let key = PubkyPublicKeyFormat.normalized(identity) else { return [] }
            return Set(((try? PaykitShownRequests.stored()) ?? [:])[key, default: []].compactMap(PaykitShownRequests.requestId))
        },
        save: { ids, identity in
            guard let key = PubkyPublicKeyFormat.normalized(identity) else { return }
            do {
                // A read that fails saves nothing, so the other identities' ids stay.
                var all = try PaykitShownRequests.stored()
                all[key] = ids.map { "\($0.payee.hex):\($0.requestHash.hex)" }.sorted()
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

    private static func requestId(_ text: String) -> RequestId? {
        let parts = text.split(separator: ":")
        guard parts.count == 2 else { return nil }
        return RequestId(payee: String(parts[0]).hexaData, requestHash: String(parts[1]).hexaData)
    }
}
