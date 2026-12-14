@testable import Bitkit
import BitkitCore
import XCTest

@MainActor
final class AppViewModelToastTests: XCTestCase {
    func testPubkyErrorToastDoesNotExposeSdkDetails() {
        let error = PubkyError.Transport(
            reason: "Pubky write lock lost; operation outcome is uncertain (lease expired or clock unavailable)"
        )

        let description = AppViewModel.toastDescription(for: error)

        XCTAssertEqual(description, t("other__try_again"))
        XCTAssertFalse(description.contains("PubkyError"))
    }

    func testWrappedPubkyErrorToastDoesNotExposeSdkDetails() {
        let error = Bitkit.AppError(error: PubkyError.Transport(reason: "write lock lost"))

        XCTAssertEqual(AppViewModel.toastDescription(for: error), t("other__try_again"))
    }

    func testOtherErrorsKeepTheirDescription() {
        let error = Bitkit.AppError(message: "Node not ready", debugMessage: nil)

        XCTAssertEqual(AppViewModel.toastDescription(for: error), error.localizedDescription)
    }
}
