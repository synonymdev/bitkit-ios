@testable import Bitkit
import LDKNode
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

    func testSavingsTransferWithOnlySparkSkipsAvailability() {
        let navigation = NavigationViewModel()

        navigation.navigateToTransferSavings(isSparkOnly: true, transfer: TransferViewModel())

        XCTAssertEqual(navigation.path, [.savingsConfirm])
    }

    func testSavingsTransferWithAChannelOpensAvailability() {
        let navigation = NavigationViewModel()

        navigation.navigateToTransferSavings(isSparkOnly: false, transfer: TransferViewModel())

        XCTAssertEqual(navigation.path, [.savingsAvailability])
    }

    func testSavingsTransferOpensTheProgressOfOneThatRunsOrHasAResultToShow() async throws {
        let transfer = TransferViewModel()
        let assertOpensProgress = { (state: String) in
            for isSparkOnly in [true, false] {
                let navigation = NavigationViewModel()
                navigation.navigateToTransferSavings(isSparkOnly: isSparkOnly, transfer: transfer)
                XCTAssertEqual(navigation.path, [.savingsProgress], state)
            }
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
        navigation.navigateToTransferSavings(isSparkOnly: true, transfer: transfer)
        XCTAssertEqual(navigation.path, [.savingsConfirm])
    }

    func testSparkOnlyNeedsARunningNodeWithNoOpenChannelAndASparkBalance() {
        let pending = ChannelDetails.mock(isChannelReady: false)
        let open = ChannelDetails.mock(isChannelReady: true)

        XCTAssertTrue(NavigationViewModel.isSparkOnly(nodeLifecycleState: .running, channels: [], sparkSpendingSats: 1000))
        XCTAssertTrue(NavigationViewModel.isSparkOnly(nodeLifecycleState: .running, channels: [pending], sparkSpendingSats: 1000))
        XCTAssertFalse(NavigationViewModel.isSparkOnly(nodeLifecycleState: .running, channels: [open], sparkSpendingSats: 1000))
        XCTAssertFalse(NavigationViewModel.isSparkOnly(nodeLifecycleState: .running, channels: [], sparkSpendingSats: 0))
        XCTAssertFalse(
            NavigationViewModel.isSparkOnly(nodeLifecycleState: .running, channels: nil, sparkSpendingSats: 1000),
            "channels are unknown until they load"
        )
        XCTAssertFalse(
            NavigationViewModel.isSparkOnly(nodeLifecycleState: .starting, channels: [], sparkSpendingSats: 1000),
            "channels are unknown until the node runs"
        )
    }

    func testAStartedForceTransferOpensItsProgressAboveTheSparkConnection() {
        let navigation = NavigationViewModel()
        navigation.path = [.spendingSettings, .sparkConnectionDetail, .sparkExitIntro, .sparkExitQuote, .sparkExitFunding, .sparkExitPay]

        navigation.openSparkExitProgress()

        XCTAssertEqual(navigation.path, [.spendingSettings, .sparkConnectionDetail, .sparkExitProgress])
    }
}
