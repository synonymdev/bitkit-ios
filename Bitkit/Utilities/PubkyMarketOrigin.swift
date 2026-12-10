import Foundation

/// Where Pubky Market lives and how its web view treats links and the staging Basic auth challenge.
enum PubkyMarketOrigin {
    static let rootHost = "pubky.app"
    static let categoryParam = "category"

    enum LinkAction: Equatable {
        case allow
        case openExternally
        case handInApp
    }

    static func isMarketHost(_ host: String?) -> Bool {
        guard var host = host?.lowercased() else { return false }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == rootHost || host.hasSuffix(".\(rootHost)")
    }

    static func url(categoryId: String?, baseUrl: String = Env.pubkyMarketUrl) -> URL? {
        guard var components = URLComponents(string: baseUrl) else { return nil }
        if let categoryId, !categoryId.isEmpty {
            components.queryItems = [URLQueryItem(name: categoryParam, value: categoryId)]
        }
        return components.url
    }

    /// The host that answers `Env.pubkyStagingAuth`, when `baseUrl` is the staging Market.
    static func stagingHost(baseUrl: String = Env.pubkyMarketUrl) -> String? {
        guard baseUrl == Env.pubkyMarketStagingUrl else { return nil }
        return URL(string: baseUrl)?.host
    }

    static func linkAction(for url: URL?, isMainFrame: Bool) -> LinkAction {
        guard let url, let scheme = url.scheme?.lowercased() else { return .allow }
        switch scheme {
        case "about", "blob", "data", "javascript":
            return .allow
        case "http", "https":
            return !isMainFrame || isMarketHost(url.host) ? .allow : .openExternally
        default:
            return .handInApp
        }
    }

    static func credentials(from value: String?) -> (user: String, password: String)? {
        guard let value, let separator = value.firstIndex(of: ":"), separator != value.startIndex else { return nil }
        return (String(value[..<separator]), String(value[value.index(after: separator)...]))
    }
}
