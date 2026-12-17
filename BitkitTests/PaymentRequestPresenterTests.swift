@testable import Bitkit
import XCTest

@MainActor
final class PaymentRequestPresenterTests: XCTestCase {
    func testTheFirstPresentationWaitsForAFeedReadAndASessionWhicheverComesSecond() {
        let presenter = PaymentRequestPresenter()

        XCTAssertFalse(presenter.takeFirstPresentation(isSessionActive: true), "No feed read yet")
        presenter.feedRead()
        XCTAssertFalse(presenter.takeFirstPresentation(isSessionActive: false), "A read before the identity is known stays owed")
        XCTAssertTrue(presenter.takeFirstPresentation(isSessionActive: true))
        presenter.feedRead()
        XCTAssertFalse(presenter.takeFirstPresentation(isSessionActive: true), "Only once")
        presenter.reset()
        XCTAssertFalse(presenter.takeFirstPresentation(isSessionActive: true), "The next identity waits for its own read")
        presenter.feedRead()
        XCTAssertTrue(presenter.takeFirstPresentation(isSessionActive: true), "The next identity's first read presents again")
    }
}
