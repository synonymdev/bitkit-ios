@testable import Bitkit
import XCTest

final class PubkyMarketOriginTests: XCTestCase {
    func testPubkyAppHostsAreMarketHosts() {
        XCTAssertTrue(PubkyMarketOrigin.isMarketHost("pubky.app"))
        XCTAssertTrue(PubkyMarketOrigin.isMarketHost("staging.pubky.app"))
        XCTAssertTrue(PubkyMarketOrigin.isMarketHost("PUBKY.APP"))
        XCTAssertFalse(PubkyMarketOrigin.isMarketHost("pubky.app.evil.example"))
        XCTAssertFalse(PubkyMarketOrigin.isMarketHost("notpubky.app"))
        XCTAssertFalse(PubkyMarketOrigin.isMarketHost(nil))
    }

    func testUrlAddsTheCategory() {
        XCTAssertEqual(
            PubkyMarketOrigin.url(categoryId: nil, baseUrl: Env.pubkyMarketProductionUrl)?.absoluteString,
            "https://pubky.app/shop"
        )
        XCTAssertEqual(
            PubkyMarketOrigin.url(categoryId: "books-media", baseUrl: Env.pubkyMarketProductionUrl)?.absoluteString,
            "https://pubky.app/shop?category=books-media"
        )
    }

    func testStagingHostIsOnlySetForTheStagingMarket() {
        XCTAssertEqual(PubkyMarketOrigin.stagingHost(baseUrl: Env.pubkyMarketStagingUrl), "staging.pubky.app")
        XCTAssertNil(PubkyMarketOrigin.stagingHost(baseUrl: Env.pubkyMarketProductionUrl))
    }

    func testLinkActions() {
        let market = URL(string: "https://staging.pubky.app/shop/cart")
        let other = URL(string: "https://example.com/listing")
        let auth = URL(string: "pubkyauth:///?relay=https://relay.example&secret=abc")

        XCTAssertEqual(PubkyMarketOrigin.linkAction(for: market, isMainFrame: true), .allow)
        XCTAssertEqual(PubkyMarketOrigin.linkAction(for: other, isMainFrame: true), .openExternally)
        XCTAssertEqual(PubkyMarketOrigin.linkAction(for: other, isMainFrame: false), .allow)
        XCTAssertEqual(PubkyMarketOrigin.linkAction(for: auth, isMainFrame: false), .handInApp)
        XCTAssertEqual(PubkyMarketOrigin.linkAction(for: URL(string: "about:blank"), isMainFrame: true), .allow)
    }

    func testCredentialsSplitOnTheFirstColon() {
        let credentials = PubkyMarketOrigin.credentials(from: "user:pa:ss")
        XCTAssertEqual(credentials?.user, "user")
        XCTAssertEqual(credentials?.password, "pa:ss")
        XCTAssertNil(PubkyMarketOrigin.credentials(from: ":secret"))
        XCTAssertNil(PubkyMarketOrigin.credentials(from: "nocolon"))
        XCTAssertNil(PubkyMarketOrigin.credentials(from: nil))
    }
}
