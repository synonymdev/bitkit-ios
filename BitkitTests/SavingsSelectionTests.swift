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

    func testNothingToMoveIsEmpty() {
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: [], sparkSats: 0).isEmpty)
        XCTAssertTrue(SavingsSelection.resolve(readyChannelIds: [], sparkSats: 5000, isSparkTooSmall: true).isEmpty)
    }
}
