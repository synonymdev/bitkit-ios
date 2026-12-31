@testable import Bitkit
import XCTest

final class SavingsConfirmSwipeTests: XCTestCase {
    private func confirmState(sparkSats: UInt64 = 5000, sparkFeeSats: UInt64?) -> SavingsConfirmState {
        SavingsConfirmState(sparkSats: sparkSats, sparkFeeSats: sparkFeeSats, isPricingSpark: sparkFeeSats == nil, isSparkTooSmall: false)
    }

    @MainActor
    func testAnAcceptedSwipeKeepsWhatItShowedUntilTheTransferEnded() async throws {
        let swipe = SavingsConfirmSwipe()
        let approved = confirmState(sparkFeeSats: 1250)
        let later = confirmState(sparkSats: 6000, sparkFeeSats: 1300)
        XCTAssertEqual(swipe.shown(later), later)
        swipe.thaw(hasTransfer: false)
        let firstVisit = swipe.visit

        var shownAsProgressOpens: SavingsConfirmState?
        try await swipe.accept(approved, commit: {}, openProgress: { shownAsProgressOpens = swipe.shown(later) })

        XCTAssertEqual(shownAsProgressOpens, approved, "The accepted screen changed before progress opened")
        XCTAssertEqual(swipe.shown(later).headlineSats, 5000)

        swipe.thaw(hasTransfer: true)
        XCTAssertEqual(swipe.shown(later), approved, "The screen went live while its transfer runs")
        XCTAssertEqual(swipe.visit, firstVisit, "A fresh swipe button came while the transfer runs")

        swipe.thaw(hasTransfer: false)
        XCTAssertEqual(swipe.shown(later), later, "The screen stayed frozen after its transfer ended")
        XCTAssertNotEqual(swipe.visit, firstVisit, "The used swipe button stayed after its transfer ended")
    }

    @MainActor
    func testARefusedSwipeLeavesTheScreenLiveAndOpensNoProgress() async {
        let swipe = SavingsConfirmSwipe()
        let approved = confirmState(sparkFeeSats: 1250)
        let later = confirmState(sparkFeeSats: nil)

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
                confirmState(sparkFeeSats: 1250),
                commit: {},
                openProgress: { progressOpened.fulfill() }
            )
        }
        accepting.cancel()

        await fulfillment(of: [progressOpened], timeout: 2)
    }
}
