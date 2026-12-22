@testable import Bitkit
import XCTest

@MainActor
final class PubkyForegroundUpkeepTests: XCTestCase {
    private var republished: [String] = []
    private var imports = 0

    private func upkeep(publicKey: @escaping () -> String?) -> PubkyForegroundUpkeep {
        PubkyForegroundUpkeep(
            publicKey: publicKey, republish: { self.republished.append($0) }, importShopContacts: { self.imports += 1 }
        )
    }

    func testTheOpenAppKeepsPublishingTheRecordAndLookingForNewShopContacts() async {
        let thirdRound = expectation(description: "Third round")
        var rounds = 0
        let upkeep = upkeep {
            rounds += 1
            if rounds == 3 {
                thirdRound.fulfill()
            }
            return "pubkyalice"
        }

        let running = Task { await upkeep.run(every: .milliseconds(5)) }
        await fulfillment(of: [thirdRound], timeout: 5)
        running.cancel()
        await running.value

        XCTAssertGreaterThanOrEqual(republished.count, 3)
        XCTAssertEqual(Set(republished), ["pubkyalice"])
        XCTAssertEqual(imports, republished.count)
    }

    func testNothingRunsWithoutASignedInPubkyAndASignInIsPickedUp() async {
        let signedInRound = expectation(description: "Round after the sign-in")
        var rounds = 0
        let upkeep = upkeep {
            rounds += 1
            guard rounds > 2 else {
                XCTAssertEqual(self.imports, 0)
                return nil
            }
            if rounds == 3 {
                signedInRound.fulfill()
            }
            return "pubkyalice"
        }

        let running = Task { await upkeep.run(every: .milliseconds(5)) }
        await fulfillment(of: [signedInRound], timeout: 5)
        running.cancel()
        await running.value

        XCTAssertEqual(republished.count, rounds - 2)
    }

    func testNothingRunsOnceTheAppLeavesTheForeground() async {
        let running = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await upkeep { "pubkyalice" }.run(every: .milliseconds(5))
        }
        await running.value

        XCTAssertTrue(republished.isEmpty)
        XCTAssertEqual(imports, 0)
    }
}
