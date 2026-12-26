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

        XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: false))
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

    func testAFailureWhileProgressIsLeftOrCoveredIsToldAndItsResultKept() async throws {
        // The progress screen still exists in each case: it slides out, or stays under the menu.
        let cases: [(name: String, isMenuOpen: Bool, hide: (NavigationViewModel) -> Void)] = [
            ("left for home", false, { $0.reset() }),
            ("left through the menu", true, { $0.path = [.settings] }),
            ("under the menu", true, { _ in }),
            ("under another screen", false, { $0.navigate(.settings) }),
        ]
        for (name, isMenuOpen, hide) in cases {
            let (transfer, navigation) = (TransferViewModel(), NavigationViewModel())
            var showsMenu = false
            var messages: [String] = []
            transfer.isSavingsProgressVisible = { navigation.isSavingsProgressVisible(isMenuOpen: showsMenu) }
            transfer.onSavingsFailure = { messages.append($0) }

            // No node runs in the tests, so the close fails.
            XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [.mock(isChannelReady: true)], withdrawsSpark: false))
            navigation.navigate(.savingsProgress)
            showsMenu = isMenuOpen
            hide(navigation)
            try await waitUntilEnded(transfer)

            XCTAssertEqual(messages.count, 1, name)
            XCTAssertNil(transfer.takeSavingsResult(), "\(name): the hidden screen took the result")
            showsMenu = false
            navigation.reset()
            navigation.navigateToTransferSavings(isSparkOnly: false, transfer: transfer)
            XCTAssertEqual(navigation.path, [.savingsProgress], name)
            XCTAssertEqual(transfer.takeSavingsResult(), .channelsInterrupted, name)
            XCTAssertNil(transfer.takeSavingsResult(), "\(name): the result shows twice")
        }
    }

    func testAResultThatCameUnderTheMenuShowsAsTheMenuCloses() async throws {
        let (transfer, navigation) = (TransferViewModel(), NavigationViewModel())
        var showsMenu = false
        transfer.isSavingsProgressVisible = { navigation.isSavingsProgressVisible(isMenuOpen: showsMenu) }
        var screen = SavingsProgressScreenModel()
        XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: false))
        navigation.navigate(.savingsProgress)
        XCTAssertTrue(screen.appear(for: transfer))
        XCTAssertFalse(transfer.canShowSavingsResult, "Nothing ended yet")

        showsMenu = true
        try await waitUntilEnded(transfer)
        XCTAssertFalse(transfer.canShowSavingsResult)
        screen.showResult(of: transfer)
        XCTAssertEqual(screen.state, .inProgress)

        // The screen shows the result as this turns true.
        showsMenu = false
        XCTAssertTrue(transfer.canShowSavingsResult)
        screen.showResult(of: transfer)
        XCTAssertEqual(screen.state, .success)
        XCTAssertFalse(transfer.canShowSavingsResult)
    }

    func testOnlyTheProgressScreenInFrontTakesTheResult() async throws {
        let (transfer, navigation) = (TransferViewModel(), NavigationViewModel())
        transfer.isSavingsProgressVisible = { navigation.isSavingsProgressVisible(isMenuOpen: false) }
        var (covered, front) = (SavingsProgressScreenModel(), SavingsProgressScreenModel())
        XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: false))
        navigation.navigate(.savingsProgress)
        XCTAssertTrue(covered.appear(for: transfer))
        navigation.navigate(.settings)
        covered.disappear()
        navigation.navigate(.savingsProgress)
        XCTAssertTrue(front.appear(for: transfer))
        try await waitUntilEnded(transfer)

        // SwiftUI may tell both screens, the covered one first.
        covered.showResult(of: transfer)
        front.showResult(of: transfer)

        XCTAssertEqual(covered.state, .inProgress)
        XCTAssertEqual(front.state, .success)
        front.disappear()
        XCTAssertFalse(covered.appear(for: transfer), "The covered screen has nothing left to show, so it closes")
    }

    func testASuccessWhileProgressIsLeftIsKeptForTheNextVisit() async throws {
        let (transfer, navigation) = (TransferViewModel(), NavigationViewModel())
        transfer.isSavingsProgressVisible = { navigation.isSavingsProgressVisible(isMenuOpen: false) }
        transfer.onSavingsFailure = { XCTFail("A success was told as a failure: \($0)") }
        XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: false))
        navigation.navigate(.savingsProgress)
        navigation.reset()
        try await waitUntilEnded(transfer)

        XCTAssertNil(transfer.takeSavingsResult())
        navigation.navigateToTransferSavings(isSparkOnly: true, transfer: transfer)
        XCTAssertEqual(navigation.path, [.savingsProgress])
        XCTAssertEqual(transfer.takeSavingsResult(), .success)
    }

    func testAFailureOnVisibleProgressIsShownWithoutAToast() async throws {
        let (transfer, navigation) = (TransferViewModel(), NavigationViewModel())
        transfer.isSavingsProgressVisible = { navigation.isSavingsProgressVisible(isMenuOpen: false) }
        transfer.onSavingsFailure = { XCTFail("Told twice: \($0)") }
        XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [.mock(isChannelReady: true)], withdrawsSpark: false))
        navigation.navigate(.savingsProgress)
        try await waitUntilEnded(transfer)

        XCTAssertEqual(transfer.takeSavingsResult(), .channelsInterrupted)
    }

    private func waitUntilEnded(_ transfer: TransferViewModel, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0 ..< 250 where transfer.isSavingsTransferRunning {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(transfer.isSavingsTransferRunning, "The transfer did not end", file: file, line: line)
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
