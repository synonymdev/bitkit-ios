@testable import Bitkit
import XCTest

@MainActor
final class SparkDepositReadTests: XCTestCase {
    /// The node's payment list answers only once its start ended, so Spark, which reads its deposits before it is ready,
    /// must not ask for it without a deposit to count confirmations for.
    func testReadingNoUnclaimedDepositDoesNotAskTheNode() async {
        var asked = 0

        let deposits = await SparkManager.deposits(unclaimed: [], claimed: [], confirmations: {
            asked += 1
            return [:]
        })

        XCTAssertEqual(asked, 0)
        XCTAssertTrue(deposits.isEmpty)
    }
}
