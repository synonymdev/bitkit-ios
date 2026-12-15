@testable import Bitkit
import XCTest

final class ReceiveNearbyOfferTests: XCTestCase {
    func testOnlyARequestShownOnScreenIsOffered() {
        XCTAssertTrue(ReceiveQr.showsRequest(needsInvoiceRefresh: false, isReceiveUnavailable: false))
        // Savings after leaving USDT: the refresh is pending or failed, so the page shows a spinner or Retry.
        XCTAssertFalse(ReceiveQr.showsRequest(needsInvoiceRefresh: true, isReceiveUnavailable: false))
        XCTAssertFalse(ReceiveQr.showsRequest(needsInvoiceRefresh: false, isReceiveUnavailable: true))
    }

    func testReceiveUsesACachedBitcoinAddressUntilTheNodeOrSparkIsAvailable() {
        XCTAssertNil(ReceiveQr.RequestSource(isNodeRunning: false, canReceiveWithSpark: false, hasCachedAddress: false))
        XCTAssertEqual(
            ReceiveQr.RequestSource(isNodeRunning: false, canReceiveWithSpark: false, hasCachedAddress: true), .cachedBitcoin
        )
        XCTAssertEqual(ReceiveQr.RequestSource(isNodeRunning: false, canReceiveWithSpark: true, hasCachedAddress: true), .spark)
        XCTAssertEqual(ReceiveQr.RequestSource(isNodeRunning: true, canReceiveWithSpark: true, hasCachedAddress: true), .node)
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
