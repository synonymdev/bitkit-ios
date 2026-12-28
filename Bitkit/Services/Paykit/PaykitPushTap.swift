import Foundation
import Observation
import Paykit

/// Hold a tap through a cold launch or PIN unlock. Neither the APNs payload nor the extension decides what can be paid.
struct PaykitPushTap: Equatable, Sendable {
    let id: PaykitIncomingRequest.ID
    let identity: String
    let appId: Data

    init?(userInfo: [AnyHashable: Any], store: PaykitPushContext.Store = .live) {
        guard let key = userInfo[PaykitPushContext.requestKey] as? String,
              let identity = userInfo[PaykitPushContext.identityKey] as? String,
              let context = store.notified(key, identity: identity),
              let id = PaykitShownRequests.requestId(key), id.periodStart == nil,
              id.request.payee.count == 32, id.request.requestHash.count == 32, PaykitShownRequests.text(id) == key
        else { return nil }
        self.id = id
        self.identity = identity
        appId = context.appId
    }

    /// A foreground refresh can run before the wallet has loaded. Only a known result ends a claimed shortcut.
    static func keepDelivered(
        _ info: [AnyHashable: Any], settled: Set<PaykitIncomingRequest.ID>, store: PaykitPushContext.Store = .live
    ) -> Bool {
        guard let tap = PaykitPushTap(userInfo: info, store: store) else { return false }
        return !settled.contains(tap.id)
    }

    func matches(_ context: PaykitPushContext?) -> Bool {
        context?.identity == identity && context?.appId == appId
    }

    @Observable @MainActor
    final class Pending {
        static let shared = Pending()
        var tap: PaykitPushTap?
    }
}
