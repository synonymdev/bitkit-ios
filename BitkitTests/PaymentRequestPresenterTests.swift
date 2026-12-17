@testable import Bitkit
import XCTest

@MainActor
final class PaymentRequestPresenterTests: XCTestCase {
    func testTheFirstPresentationIsOwedOnlyByAReadUnderTheSessionsIdentity() {
        let presenter = PaymentRequestPresenter()

        XCTAssertFalse(presenter.takeFirstPresentation(identity: "pubkyA"), "No feed read yet")
        presenter.feedRead(identity: nil)
        XCTAssertFalse(presenter.takeFirstPresentation(identity: "pubkyA"), "A read under no session counts for nothing")
        presenter.feedRead(identity: "pubkyA")
        XCTAssertFalse(presenter.takeFirstPresentation(identity: nil), "It waits for the session")
        XCTAssertFalse(presenter.takeFirstPresentation(identity: "pubkyB"), "Another identity's session takes nothing")
        XCTAssertTrue(presenter.takeFirstPresentation(identity: "pubkyA"))
        presenter.feedRead(identity: "pubkyA")
        XCTAssertFalse(presenter.takeFirstPresentation(identity: "pubkyA"), "Only once")
        presenter.feedRead(identity: "pubkyB")
        XCTAssertTrue(presenter.takeFirstPresentation(identity: "pubkyB"), "An identity change owes it again")
        presenter.reset()
        XCTAssertFalse(presenter.takeFirstPresentation(identity: "pubkyB"), "After a reset it waits for a read again")
    }
}
