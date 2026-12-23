@testable import Bitkit
import BitkitCore
import enum Paykit.DispatchApprovalError
import enum Paykit.HomeserverError
import enum Paykit.MethodError
import enum Paykit.StorageError
import enum Paykit.WalletError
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

    func testPaykitErrorToastsDoNotExposeSdkDetails() {
        let errors: [Error] = [
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "blocked")),
            WalletError.Storage(failure: .Unknown),
            WalletError.Closed,
            DispatchApprovalError.Unavailable,
            MethodError.NotSubmitted(reason: "no route"),
            HomeserverError.Timeout,
            StorageError.InUse,
        ]
        for error in errors {
            XCTAssertEqual(AppViewModel.toastDescription(for: error), t("other__try_again"), "\(error)")
            XCTAssertEqual(AppViewModel.toastDescription(for: Bitkit.AppError(error: error)), t("other__try_again"), "\(error)")
        }
    }

    func testOtherErrorsKeepTheirDescription() {
        let error = Bitkit.AppError(message: "Node not ready", debugMessage: nil)

        XCTAssertEqual(AppViewModel.toastDescription(for: error), error.localizedDescription)
    }
}
