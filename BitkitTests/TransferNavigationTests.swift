@testable import Bitkit
import XCTest

@MainActor
final class TransferNavigationTests: XCTestCase {
    private let amountPath: [Route] = [.transferIntro, .fundingOptions, .spendingIntro, .spendingAmount]

    func testContinueOpensConfirmWhileAmountIsShown() {
        let navigation = NavigationViewModel()
        navigation.path = amountPath

        navigation.navigate(.spendingConfirm, from: amountPath)

        XCTAssertEqual(navigation.path, amountPath + [.spendingConfirm])
    }

    func testQuoteFinishingAfterBackKeepsTransferClosed() {
        let navigation = NavigationViewModel()
        navigation.path = amountPath

        // Back while the quote loads, then the quote returns.
        navigation.navigateBack()
        navigation.navigate(.spendingConfirm, from: amountPath)

        XCTAssertEqual(navigation.path, Array(amountPath.dropLast()))
    }

    func testQuoteFinishingAfterLeavingTransferKeepsItClosed() {
        let navigation = NavigationViewModel()
        navigation.path = amountPath

        navigation.reset()
        navigation.navigate(.spendingHwSign(walletId: "wallet"), from: amountPath)

        XCTAssertEqual(navigation.path, [])
    }

    func testSavingsTransferOpensItsConfirmation() {
        let navigation = NavigationViewModel()

        navigation.navigateToTransferSavings(transfer: TransferViewModel())

        XCTAssertEqual(navigation.path, [.savingsConfirm])
    }

    func testSavingsTransferOpensTheProgressOfOneThatRunsOrHasAResultToShow() async throws {
        let transfer = TransferViewModel()
        let assertOpensProgress = { (state: String) in
            let navigation = NavigationViewModel()
            navigation.navigateToTransferSavings(transfer: transfer)
            XCTAssertEqual(navigation.path, [.savingsProgress], state)
        }

        transfer.sparkBalanceSats = { 0 }
        transfer.sparkWithdrawFeeSats = 1250
        XCTAssertTrue(transfer.onTransferToSavingsConfirm())
        assertOpensProgress("running")
        for _ in 0 ..< 100 where transfer.isSavingsTransferRunning {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(transfer.savingsProgress, .ended(.success))
        assertOpensProgress("ended")

        XCTAssertEqual(transfer.takeSavingsResult(), .success)
        XCTAssertNil(transfer.takeSavingsResult(), "The result shows twice")
        let navigation = NavigationViewModel()
        navigation.navigateToTransferSavings(transfer: transfer)
        XCTAssertEqual(navigation.path, [.savingsConfirm])
    }

    func testAStartedForceTransferOpensItsProgressAboveTheSparkConnection() {
        let navigation = NavigationViewModel()
        navigation.path = [.spendingSettings, .sparkConnectionDetail, .sparkExitIntro, .sparkExitQuote, .sparkExitFunding, .sparkExitPay]

        navigation.openSparkExitProgress()

        XCTAssertEqual(navigation.path, [.spendingSettings, .sparkConnectionDetail, .sparkExitProgress])
    }
}
