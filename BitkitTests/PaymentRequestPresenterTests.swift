@testable import Bitkit
import XCTest

@MainActor
final class PaymentRequestPresenterTests: XCTestCase {
    func testOnlyTheFirstFeedReadSinceLaunchOrASignInPresents() {
        let presenter = PaymentRequestPresenter()

        XCTAssertTrue(presenter.isFirstFeedRead())
        XCTAssertFalse(presenter.isFirstFeedRead(), "A later read presents nothing")
        presenter.reset()
        XCTAssertTrue(presenter.isFirstFeedRead(), "The next identity's first read presents again")
    }
}
