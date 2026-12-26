@testable import Bitkit
import XCTest

@MainActor
final class SpendingSettingsTests: XCTestCase {
    private func content(
        listed: Bool = false,
        ready: Bool = false,
        status: HealthStatus?,
        balanceOutsideSpark: Bool = false
    ) -> SpendingSettingsView.Content {
        SpendingSettingsView.content(
            isSparkListed: listed,
            isSparkReady: ready,
            sparkStatus: status,
            hasBalanceOutsideSpark: balanceOutsideSpark
        )
    }

    func testAListedSparkWalletShowsWhateverItsStatus() {
        for status: HealthStatus? in [.ready, .pending, .error, nil] {
            XCTAssertEqual(content(listed: true, status: status), .spark)
        }
    }

    func testTheScreenIsNotEmptyWhileSparkConnects() {
        XCTAssertEqual(content(status: .pending), .connecting)
    }

    func testAFailedSparkStartIsNotShownAsAnEmptyWallet() {
        XCTAssertEqual(content(status: .error), .unreachable)
        XCTAssertEqual(content(status: .error, balanceOutsideSpark: true), .unreachable)
    }

    func testAnUnreadSparkListedByAnEarlierExitShowsNoBalanceAndOffersRetry() {
        XCTAssertEqual(content(listed: true, status: .error), .spark)
        XCTAssertEqual(SparkConnectionRow.balance(isReady: false, balanceSats: 0, status: .error), .unreachable)
        XCTAssertEqual(SparkConnectionRow.balance(isReady: false, balanceSats: 0, status: .pending), .connecting)
        XCTAssertEqual(SparkConnectionRow.balance(isReady: false, balanceSats: 0, status: nil), .unavailable, "A build without Spark")
        XCTAssertTrue(SpendingSettingsView.offersRetry(isSparkReady: false, sparkStatus: .error))
        XCTAssertFalse(SpendingSettingsView.offersRetry(isSparkReady: false, sparkStatus: .pending))
    }

    func testASparkThatWasReadShowsItsBalance() {
        XCTAssertEqual(SparkConnectionRow.balance(isReady: true, balanceSats: 0, status: .ready), .known(0))
        XCTAssertEqual(SparkConnectionRow.balance(isReady: true, balanceSats: 5000, status: .error), .known(5000), "Offline after Spark was read")
        XCTAssertFalse(SpendingSettingsView.offersRetry(isSparkReady: true, sparkStatus: .error))
        XCTAssertFalse(SpendingSettingsView.offersRetry(isSparkReady: false, sparkStatus: nil), "A build without Spark")
    }

    func testTheScreenOffersToFundSpendingOnlyWhenSparkIsKnownToBeUnused() {
        XCTAssertEqual(content(ready: true, status: .ready), .empty)
        XCTAssertEqual(content(ready: true, status: .error), .empty, "Offline after Spark was read")
        XCTAssertEqual(content(status: nil), .empty, "A build without Spark")
    }

    func testAChannelBalanceIsNotShownAsAnEmptyWallet() {
        XCTAssertEqual(content(ready: true, status: .ready, balanceOutsideSpark: true), .balanceOnly)
        XCTAssertEqual(content(status: nil, balanceOutsideSpark: true), .balanceOnly)
    }

    func testAnEnteredNodeIsRefusedBeforeContinue() async {
        let toasts = ToastWindowManager.shared
        toasts.hideToast()
        addTeardownBlock { @MainActor in toasts.hideToast() }
        let app = AppViewModel()
        let validated = expectation(description: "Manual entry validated")
        let observation = app.$manualEntryValidationResult.dropFirst().sink { result in
            if result == .unsupportedConnection {
                validated.fulfill()
            }
        }

        app.validateManualEntryInput(
            "028a8910b0048630d4eb17af25668cdd7ea6f2d8ae20956e7a06e2ae46ebcb69fc@127.0.0.1:9735",
            savingsBalanceSats: 100_000,
            spendingBalanceSats: 0
        )
        await fulfillment(of: [validated], timeout: 5)
        observation.cancel()

        XCTAssertFalse(app.isManualEntryInputValid)
        XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, "ConnectionUnsupportedToast")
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
