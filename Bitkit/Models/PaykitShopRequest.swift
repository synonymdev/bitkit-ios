import Foundation
import Paykit

/// A shop's server asking to join this identity, the one kind of app Bitkit approves.
struct PaykitShopRequest: Equatable {
    let appId: Data
    /// Names this one request in what is signed for it.
    let requestHash: Data
    /// The label the shop asks for payments under.
    let label: String

    /// Nil unless the request asks for exactly a shop's rights, each once: Bitkit never approves a part of a request.
    init?(_ request: AppRequestView) {
        let labels = request.scopes.compactMap { scope -> String? in
            guard case let .requestLabel(label) = scope else { return nil }
            return label
        }
        guard request.scopes.count == 3, labels.count == 1, let label = labels.first,
              request.scopes.contains(.settlements), request.scopes.contains(.contacts)
        else { return nil }
        appId = request.appId
        requestHash = request.requestHash
        self.label = label
    }
}
