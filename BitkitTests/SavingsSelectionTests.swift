@testable import Bitkit
import XCTest

final class SavingsSelectionTests: XCTestCase {
    func testMovesEveryReadyChannelAndSpark() {
        let selection = SavingsSelection.resolve(readyChannelIds: ["a", "b"], sparkSats: 5000, isSparkPriced: true)

        XCTAssertEqual(selection, SavingsSelection(channelIds: ["a", "b"], withdrawsSpark: true))
    }

    func testSparkOnlyWithoutChannels() {
        let selection = SavingsSelection.resolve(readyChannelIds: [], sparkSats: 5000, isSparkPriced: true)

        XCTAssertEqual(selection, SavingsSelection(channelIds: [], withdrawsSpark: true))
        XCTAssertFalse(selection.isEmpty)
    }

    func testChannelsOnlyWithoutSparkBalance() {
        let selection = SavingsSelection.resolve(readyChannelIds: ["a", "b"], sparkSats: 0, isSparkPriced: false)

        XCTAssertEqual(selection, SavingsSelection(channelIds: ["a", "b"], withdrawsSpark: false))
    }

    func testAnUnpricedSparkLeavesTheChannelsToMoveAlone() {
        let selection = SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 5000, isSparkPriced: false)

        XCTAssertEqual(selection, SavingsSelection(channelIds: ["a"], withdrawsSpark: false))
    }

    func testAnUnpricedSparkWithoutChannelsStillWaitsForSpark() {
        let selection = SavingsSelection.resolve(readyChannelIds: [], sparkSats: 5000, isSparkPriced: false)

        XCTAssertEqual(selection, SavingsSelection(channelIds: [], withdrawsSpark: true))
    }

    func testSaysThatSparkStaysOnlyWhenTheChannelsMoveWithoutItsBalance() {
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 5000, isSparkPriced: false).leavesSpark(sparkSats: 5000))
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 500, isSparkTooSmall: true, isSparkPriced: false)
            .leavesSpark(sparkSats: 500))
        XCTAssertFalse(SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 5000, isSparkPriced: true).leavesSpark(sparkSats: 5000))
        XCTAssertFalse(SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 0, isSparkPriced: false).leavesSpark(sparkSats: 0))
        XCTAssertFalse(SavingsSelection.resolve(readyChannelIds: [], sparkSats: 5000, isSparkPriced: false).leavesSpark(sparkSats: 5000))
    }

    func testNothingToMoveIsEmpty() {
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: [], sparkSats: 0, isSparkPriced: false).isEmpty)
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: [], sparkSats: 5000, isSparkTooSmall: true, isSparkPriced: false).isEmpty)
    }

    // MARK: - An accepted swipe

    private func confirmState(channelsSats: UInt64, sparkFeeSats: UInt64?) -> SavingsConfirmState {
        SavingsConfirmState(
            selection: SavingsSelection(channelIds: ["a"], withdrawsSpark: sparkFeeSats != nil),
            channelsSats: channelsSats,
            sparkSats: 5000,
            sparkFeeSats: sparkFeeSats,
            isPricingSpark: sparkFeeSats == nil,
            hasSparkQuoteFailed: false,
            isSparkTooSmall: false,
            isTransferRunning: false
        )
    }

    @MainActor
    func testAnAcceptedSwipeKeepsWhatItShowedUntilTheTransferEnded() async throws {
        let swipe = SavingsConfirmSwipe()
        let approved = confirmState(channelsSats: 40000, sparkFeeSats: nil)
        let later = confirmState(channelsSats: 41000, sparkFeeSats: 1250)
        XCTAssertEqual(swipe.shown(later), later)
        swipe.thaw(isTransferRunning: false)
        let firstVisit = swipe.visit

        var shownAsProgressOpens: SavingsConfirmState?
        try await swipe.accept(approved, commit: {}, openProgress: { shownAsProgressOpens = swipe.shown(later) })

        XCTAssertEqual(shownAsProgressOpens, approved, "The accepted screen changed before progress opened")
        XCTAssertEqual(swipe.shown(later).headlineSats, 40000)

        swipe.thaw(isTransferRunning: true)
        XCTAssertEqual(swipe.shown(later), approved, "The screen went live while its transfer runs")
        XCTAssertEqual(swipe.visit, firstVisit, "A fresh swipe button came while the transfer runs")

        swipe.thaw(isTransferRunning: false)
        XCTAssertEqual(swipe.shown(later), later, "The screen stayed frozen after its transfer ended")
        XCTAssertNotEqual(swipe.visit, firstVisit, "The used swipe button stayed after its transfer ended")
    }

    @MainActor
    func testARefusedSwipeLeavesTheScreenLiveAndOpensNoProgress() async {
        let swipe = SavingsConfirmSwipe()
        let approved = confirmState(channelsSats: 40000, sparkFeeSats: 1250)
        let later = confirmState(channelsSats: 40000, sparkFeeSats: nil)

        do {
            try await swipe.accept(approved, commit: { throw SavingsCommitRefused() }, openProgress: { XCTFail("Progress opened") })
            XCTFail("The refused swipe was accepted")
        } catch {
            XCTAssertTrue(error is SavingsCommitRefused)
        }

        XCTAssertNil(swipe.acceptedState)
        XCTAssertEqual(swipe.shown(later), later)
    }

    @MainActor
    func testACommittedSwipeOpensProgressEvenWhenTheScreenLeaves() async {
        let swipe = SavingsConfirmSwipe()
        let progressOpened = expectation(description: "A committed transfer runs, as progress starts it")

        let accepting = Task {
            try await swipe.accept(
                confirmState(channelsSats: 40000, sparkFeeSats: 1250),
                commit: {},
                openProgress: { progressOpened.fulfill() }
            )
        }
        accepting.cancel()

        await fulfillment(of: [progressOpened], timeout: 2)
    }
}
