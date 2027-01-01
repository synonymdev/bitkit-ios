@testable import Bitkit
import XCTest

@MainActor
final class SendSwipeTests: XCTestCase {
    func testTheLaterSwipePaysUnlessTheEarlierOneDoesAlready() throws {
        let owner = SendSwipeOwner()
        let earlier = try XCTUnwrap(owner.begin())
        let later = try XCTUnwrap(owner.begin())
        XCTAssertFalse(earlier.isLatest)
        XCTAssertThrowsError(try earlier.ensureIsLatest())
        XCTAssertThrowsError(try earlier.claim(), "It was taken over before it paid")
        earlier.end()
        XCTAssertNoThrow(try later.claim(), "The end of the earlier one takes nothing from the later one")
        XCTAssertNil(owner.begin(), "The swipe that pays keeps the send")
        XCTAssertThrowsError(try earlier.claim())
        later.end()
        XCTAssertThrowsError(try earlier.claim(), "It stays taken over")
        XCTAssertNotNil(owner.begin(), "A send that ended unpaid takes a new swipe")
    }

    func testAnotherPaymentHasItsOwnSwipe() throws {
        let app = AppViewModel()
        let paying = try XCTUnwrap(app.swipeOwner.begin())
        try paying.claim()
        XCTAssertNil(app.swipeOwner.begin())
        app.resetSendState()
        XCTAssertNotNil(app.swipeOwner.begin(), "A payment that still goes out doesn't hold the next one")
    }
}
