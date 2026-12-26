@testable import Bitkit
import XCTest

final class SavingsSelectionTests: XCTestCase {
    func testMovesEveryReadyChannelAndSpark() {
        let selection = SavingsSelection.resolve(readyChannelIds: ["a", "b"], sparkSats: 5000)

        XCTAssertEqual(selection, SavingsSelection(channelIds: ["a", "b"], withdrawsSpark: true))
    }

    func testSparkOnlyWithoutChannels() {
        let selection = SavingsSelection.resolve(readyChannelIds: [], sparkSats: 5000)

        XCTAssertEqual(selection, SavingsSelection(channelIds: [], withdrawsSpark: true))
        XCTAssertFalse(selection.isEmpty)
    }

    func testChannelsOnlyWithoutSparkBalance() {
        let selection = SavingsSelection.resolve(readyChannelIds: ["a", "b"], sparkSats: 0)

        XCTAssertEqual(selection, SavingsSelection(channelIds: ["a", "b"], withdrawsSpark: false))
    }

    func testAFailedSparkQuoteLeavesTheChannelsToMoveAlone() {
        let selection = SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 5000, hasSparkQuoteFailed: true)

        XCTAssertEqual(selection, SavingsSelection(channelIds: ["a"], withdrawsSpark: false))
    }

    func testAFailedSparkQuoteWithoutChannelsStillWaitsForSpark() {
        let selection = SavingsSelection.resolve(readyChannelIds: [], sparkSats: 5000, hasSparkQuoteFailed: true)

        XCTAssertEqual(selection, SavingsSelection(channelIds: [], withdrawsSpark: true))
    }

    func testSaysThatSparkStaysOnlyWhenTheChannelsMoveWithoutItsBalance() {
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 5000, hasSparkQuoteFailed: true).leavesSpark(sparkSats: 5000))
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 500, isSparkTooSmall: true).leavesSpark(sparkSats: 500))
        XCTAssertFalse(SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 5000).leavesSpark(sparkSats: 5000))
        XCTAssertFalse(SavingsSelection.resolve(readyChannelIds: ["a"], sparkSats: 0).leavesSpark(sparkSats: 0))
        XCTAssertFalse(SavingsSelection.resolve(readyChannelIds: [], sparkSats: 5000, hasSparkQuoteFailed: true).leavesSpark(sparkSats: 5000))
    }

    func testNothingToMoveIsEmpty() {
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: [], sparkSats: 0).isEmpty)
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: [], sparkSats: 5000, isSparkTooSmall: true).isEmpty)
    }
}
