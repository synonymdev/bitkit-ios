import Foundation
import Paykit

/// A shop's server asking to join this identity, the one kind of app Bitkit approves.
struct PaykitShopRequest: Equatable {
    /// Names every shop in the user's wallet, such as the account made for it. What a shop calls itself isn't kept there.
    static let serviceName = "paykit"

    let appId: Data
    /// Names this one request in what is signed for it.
    let requestHash: Data
    /// The label the shop asks for payments under.
    let label: String

    /// Nil unless the request asks for exactly a shop's rights: Bitkit never approves a part of a request.
    init?(_ request: AppRequestView) {
        guard let label = Self.label(in: request.scopes) else { return nil }
        appId = request.appId
        requestHash = request.requestHash
        self.label = label
    }

    /// The label of an app with exactly a shop's rights, each once; nil for every other app.
    static func label(in scopes: [AppScope]) -> String? {
        let labels = scopes.compactMap { scope -> String? in
            guard case let .requestLabel(label) = scope else { return nil }
            return label
        }
        guard scopes.count == 3, labels.count == 1, scopes.contains(.settlements), scopes.contains(.contacts) else { return nil }
        return labels.first
    }
}
