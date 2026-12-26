@testable import Bitkit
import XCTest

@MainActor
final class SpendingSettingsTests: XCTestCase {
    func testAListedSparkWalletShowsWhateverItsStatus() {
        for status: HealthStatus? in [.ready, .pending, .error, nil] {
            XCTAssertEqual(SpendingSettingsView.content(isSparkListed: true, sparkStatus: status), .spark)
        }
    }

    func testTheScreenIsNotEmptyWhileSparkConnects() {
        XCTAssertEqual(SpendingSettingsView.content(isSparkListed: false, sparkStatus: .pending), .connecting)
    }

    func testTheScreenOffersToFundSpendingWithoutASparkWallet() {
        for status: HealthStatus? in [.ready, .error, nil] {
            XCTAssertEqual(SpendingSettingsView.content(isSparkListed: false, sparkStatus: status), .empty)
        }
    }

    func testAScannedNodeIsRefusedAndOpensNoScreen() async throws {
        let toasts = ToastWindowManager.shared
        toasts.hideToast()
        addTeardownBlock { @MainActor in toasts.hideToast() }
        let navigation = NavigationViewModel()
        navigation.path = [.scanner]
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: navigation)

        try await app.handleScannedData("028a8910b0048630d4eb17af25668cdd7ea6f2d8ae20956e7a06e2ae46ebcb69fc@127.0.0.1:9735")

        XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, "ConnectionUnsupportedToast")
        XCTAssertEqual(navigation.path, [.scanner])
    }
}
