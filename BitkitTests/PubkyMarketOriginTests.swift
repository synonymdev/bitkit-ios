@testable import Bitkit
import XCTest

final class PubkyMarketOriginTests: XCTestCase {
    func testUrlOpensTheWholeMarketWithoutACategory() {
        XCTAssertEqual(
            PubkyMarketOrigin.url(categoryId: nil, baseUrl: Env.pubkyMarketProductionUrl)?.absoluteString,
            "https://pubky.app/shop"
        )
        XCTAssertEqual(
            PubkyMarketOrigin.url(categoryId: "", baseUrl: Env.pubkyMarketProductionUrl)?.absoluteString,
            "https://pubky.app/shop"
        )
    }

    func testUrlAddsTheCategory() {
        XCTAssertEqual(
            PubkyMarketOrigin.url(categoryId: "books-media", baseUrl: Env.pubkyMarketStagingUrl)?.absoluteString,
            "https://staging.pubky.app/shop?category=books-media"
        )
    }
}
