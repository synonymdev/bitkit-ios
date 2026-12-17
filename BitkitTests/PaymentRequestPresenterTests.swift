@testable import Bitkit
import XCTest

@MainActor
final class PaymentRequestPresenterTests: XCTestCase {
    func testOnlyTheWalletsFirstOpenSinceLaunchPresents() {
        let presenter = PaymentRequestPresenter()

        XCTAssertTrue(presenter.isFirstWalletOpen())
        XCTAssertFalse(presenter.isFirstWalletOpen(), "A later open presents nothing")
        presenter.reset()
        XCTAssertFalse(presenter.isFirstWalletOpen(), "A sign-out's reset keeps the launch's first open used")
    }
}
