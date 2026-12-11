import Foundation

/// Where Pubky Market lives. It opens in an in-app browser tab, which asks for the staging Basic auth itself.
enum PubkyMarketOrigin {
    static let categoryParam = "category"

    static func url(categoryId: String?, baseUrl: String = Env.pubkyMarketUrl) -> URL? {
        guard var components = URLComponents(string: baseUrl) else { return nil }
        if let categoryId, !categoryId.isEmpty {
            components.queryItems = [URLQueryItem(name: categoryParam, value: categoryId)]
        }
        return components.url
    }
}

/// A Pubky Market page shown in the in-app browser.
struct PubkyMarketPage: Identifiable {
    let url: URL
    var id: String {
        url.absoluteString
    }
}
