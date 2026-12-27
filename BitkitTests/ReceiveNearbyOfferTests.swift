@testable import Bitkit
import XCTest

final class ReceiveNearbyOfferTests: XCTestCase {
    func testOnlyARequestShownOnScreenIsOffered() {
        XCTAssertTrue(ReceiveQr.showsRequest(needsInvoiceRefresh: false, isReceiveUnavailable: false))
        // Savings after leaving USDT: the refresh is pending or failed, so the page shows a spinner or Retry.
        XCTAssertFalse(ReceiveQr.showsRequest(needsInvoiceRefresh: true, isReceiveUnavailable: false))
        XCTAssertFalse(ReceiveQr.showsRequest(needsInvoiceRefresh: false, isReceiveUnavailable: true))
    }

    func testReceiveTakesTheFirstSourceThatCanGiveARequest() {
        func source(node: Bool = false, spark: Bool = false, savings: Bool = false, cached: Bool = false) -> ReceiveQr.RequestSource? {
            ReceiveQr.RequestSource(isNodeRunning: node, canReceiveWithSpark: spark, isSavingsOpen: savings, hasCachedAddress: cached)
        }
        XCTAssertNil(source())
        XCTAssertEqual(source(cached: true), .cachedBitcoin)
        // The address savings give is saved, which must not ask for a second request
        XCTAssertEqual(source(savings: true), .savings)
        XCTAssertEqual(source(savings: true, cached: true), .savings)
        XCTAssertEqual(source(spark: true, savings: true, cached: true), .spark)
        XCTAssertEqual(source(node: true, spark: true, savings: true, cached: true), .node)
        for source in [ReceiveQr.RequestSource.node, .spark, .savings, .cachedBitcoin] {
            XCTAssertEqual(source.hasLightning, source == .node || source == .spark, "\(source)")
        }
    }

    func testUsdtRequestIsNotOfferedBehindTheConnectionIssuesScreen() {
        let uri = "ethereum:0xabc@42161"
        func offered(isCovered: Bool) -> String? {
            UsdtReceiveView.nearbyRequest(receiveUri: uri, isEnabled: true, showsAddress: true, hasDeposit: false, isCovered: isCovered)
        }
        XCTAssertNotNil(offered(isCovered: false))
        XCTAssertNil(offered(isCovered: true))
    }

    func testRequestIsNotOfferedWhileEditCoversTheQr() {
        let uri = "bitcoin:bcrt1qexample"
        XCTAssertEqual(ReceiveQr.advertisedRequest(uri, isShown: true, isCovered: false, isActive: true), uri)
        // Edit pushed, or a passphrase or pairing sheet presented, over the QR: the view stays mounted and still sees
        // the app become active again.
        XCTAssertNil(ReceiveQr.advertisedRequest(uri, isShown: false, isCovered: true, isActive: true))
        XCTAssertNil(ReceiveQr.advertisedRequest(uri, isShown: true, isCovered: true, isActive: true))
        XCTAssertNil(ReceiveQr.advertisedRequest(uri, isShown: false, isCovered: false, isActive: true))
        XCTAssertNil(ReceiveQr.advertisedRequest(uri, isShown: true, isCovered: false, isActive: false))
    }
}
