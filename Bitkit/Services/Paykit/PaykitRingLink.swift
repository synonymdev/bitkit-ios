import Foundation
import UIKit

/// The link that opens Pubky Ring for a sign-in or a shop, and the links Ring opens when it returns to Bitkit.
enum PaykitRingLink {
    private static let returnScheme = "bitkit"
    private static let returnHost = "paykit-ring"
    private static let authPrefix = "pubkyauth://"
    /// Only opens Ring.
    static let app = URL(string: "pubkyring://")
    /// Whether this phone has a Pubky Ring to open, as iOS says. What Ring shared stays in the keychain after it is deleted.
    @MainActor static var isInstalled: () -> Bool = { app.map(UIApplication.shared.canOpenURL) ?? false }

    /// Ring's link for `authUrl`, for `pubky` only. A link may name that pubky already, once: Ring refuses one named twice.
    /// All three return links are always there: without the one for errors Ring answers a refusal as if the user had cancelled.
    /// Nil for a link after which Ring wouldn't return to Bitkit: one with a return link of its own, or with a fragment, behind
    /// which Ring reads nothing.
    static func request(authUrl: String, pubky: String, nonce: String) -> URL? {
        guard authUrl.hasPrefix(authPrefix),
              let key = PubkyPublicKeyFormat.normalized(pubky)?.dropFirst("pubky".count),
              let link = URLComponents(string: authUrl), link.fragment == nil, let items = link.queryItems
        else { return nil }
        let signer = URLQueryItem(name: "spk", value: String(key))
        let taken = items.filter { [signer.name, "x-source"].contains($0.name.lowercased()) || returnPaths.keys.contains($0.name.lowercased()) }
        guard taken.isEmpty || taken == [signer] else { return nil }
        let returns = returnPaths.sorted { $0.key < $1.key }.map { name, path in
            "\(name)=\(returnScheme)%3A%2F%2F\(returnHost)%2F\(path)%3Fnonce%3D\(nonce)"
        }
        let named = taken.isEmpty ? "&spk=\(key)" : ""
        return URL(string: "pubkyring://\(authUrl)\(named)&x-source=Bitkit&\(returns.joined(separator: "&"))")
    }

    private static let returnPaths = ["x-success": "success", "x-cancel": "cancel", "x-error": "error"]

    /// Whether `url` is a return from Ring, of whichever sign-in. Such a link is never routed as any other link.
    static func isReturn(_ url: URL) -> Bool {
        url.scheme?.lowercased() == returnScheme && url.host?.lowercased() == returnHost
    }
}

/// What a return from Ring says about the sign-in that carries its nonce. It only tells Bitkit when to look on the relay
/// and whether to go on waiting: what was approved is what the relay holds.
enum PaykitRingReturn: Equatable {
    /// Ring sent its approval.
    case sent
    /// The user closed Ring's request, or let it time out.
    case cancelled
    /// Ring refused the request for good.
    case refused
    /// As `refused`, since another app the pubky approved has the shop's label.
    case labelTaken
    /// Ring keeps the approval and sends it later.
    case pending
    /// Ring sent its approval, but couldn't confirm that it arrived.
    case unconfirmed
    /// An approval failed. Ring's request is still open, so the user may approve it again there.
    case failed

    private static let refusedPrefix = "dispatch-refused/"
    private static let pendingPrefix = "dispatch-pending/"
    private static let unconfirmedDelivery = "dispatch-pending/unconfirmed"
    private static let takenLabel = "dispatch-refused/label-taken"
    /// The one refusal after which approving the same request again may succeed.
    private static let retryableRefusal = "dispatch-refused/first-enrollment-held"

    /// Nil for a link of another sign-in. The text Ring adds to an error is ignored.
    init?(_ url: URL, nonce: String) {
        guard PaykitRingLink.isReturn(url), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        func value(_ name: String) -> String? {
            let values = (parts.queryItems ?? []).filter { $0.name == name }
            return values.count == 1 ? values[0].value : nil
        }
        guard value("nonce") == nonce else { return nil }
        switch parts.path {
        case "/success": self = .sent
        case "/cancel": self = .cancelled
        case "/error": self = Self.error(value("errorCode") ?? "")
        default: return nil
        }
    }

    /// A code this build doesn't know goes by its first part.
    private static func error(_ code: String) -> Self {
        if code.hasPrefix(pendingPrefix) {
            return code == unconfirmedDelivery ? .unconfirmed : .pending
        }
        if code == takenLabel {
            return .labelTaken
        }
        return code.hasPrefix(refusedPrefix) && code != retryableRefusal ? .refused : .failed
    }
}
