@testable import Bitkit
import XCTest

@MainActor
final class SheetViewModelTests: XCTestCase {
    func testSendStateBelongsToThePresentationRatherThanTheConfig() throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.send)
        let ordinary = try XCTUnwrap(sheets.sendSheetItem)
        XCTAssertTrue(sheets.sendSheetItem?.state === ordinary.state)
        sheets.hideSheet()
        let config = SendConfig(view: .lnurlPayAmount)
        sheets.showSheet(.send, data: config)
        let first = try XCTUnwrap(sheets.sendSheetItem)
        first.state.navigationPath = [.lnurlPayConfirm]
        sheets.hideSheet()
        sheets.showSheet(.send, data: config)
        let second = try XCTUnwrap(sheets.sendSheetItem)
        XCTAssertFalse(first.state === second.state)
        XCTAssertTrue(second.state.navigationPath.isEmpty)
        XCTAssertFalse(second.state.didStartSetup)
    }

    func testSendPresentationIdentityIsStableUntilTheNextSend() throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let first = try XCTUnwrap(sheets.sendSheetItem)
        XCTAssertEqual(first.id, sheets.sendSheetItem?.id)
        XCTAssertEqual(first.presentationID, sheets.activeSheetConfiguration?.presentationID)

        sheets.hideSheet(reason: "Close previous send")
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        let replacement = try XCTUnwrap(sheets.sendSheetItem)
        XCTAssertNotEqual(first.id, replacement.id)
        XCTAssertEqual(replacement.id, sheets.sendSheetItem?.id)
        XCTAssertEqual(replacement.initialRoute, .lnurlPayConfirm)
    }

    func testWorkWaitingForTheSheetsRunsOnlyOnceTheLastHasFinishedClosing() async {
        let sheets = SheetViewModel()
        var runs = 0
        sheets.performWhenSheetsClosed { runs += 1 }
        XCTAssertEqual(runs, 1, "With no sheet open it runs at once")

        sheets.showSheet(.receive)
        sheets.performWhenSheetsClosed { runs += 1 }
        sheets.hideSheet()
        XCTAssertEqual(runs, 1, "Not while the closed sheet still animates out")
        // Another sheet opens and closes before the first one's delay ends: the wait restarts from the last close.
        sheets.showSheet(.quickpay)
        sheets.hideSheet()
        try? await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds * 0.6))
        XCTAssertEqual(runs, 1)
        let closed = expectation(description: "The last close's delay passed")
        DispatchQueue.main.asyncAfter(deadline: .now() + SheetViewModel.replacementDelaySeconds) { closed.fulfill() }
        await fulfillment(of: [closed], timeout: 3)
        XCTAssertEqual(runs, 2)

        sheets.showSheet(.receive)
        sheets.performWhenSheetsClosed { runs += 1 }
        sheets.showSheet(.quickpay)
        let replaced = expectation(description: "The replacement opened")
        DispatchQueue.main.asyncAfter(deadline: .now() + SheetViewModel.replacementDelaySeconds + 0.2) { replaced.fulfill() }
        await fulfillment(of: [replaced], timeout: 3)
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .quickpay)
        XCTAssertEqual(runs, 2, "A replacement is not a close: the sheet it opened is still up")
    }

    func testWorkAskedForWhileASheetAnimatesOutWaitsForItToFinish() async {
        let sheets = SheetViewModel()
        var runs = 0
        sheets.showSheet(.receive)
        sheets.hideSheet()
        XCTAssertFalse(sheets.areSheetsClosed, "Closed, but still animating out")

        sheets.performWhenSheetsClosed { runs += 1 }
        XCTAssertEqual(runs, 0)
        let closed = expectation(description: "The close's delay passed")
        DispatchQueue.main.asyncAfter(deadline: .now() + SheetViewModel.replacementDelaySeconds + 0.1) { closed.fulfill() }
        await fulfillment(of: [closed], timeout: 3)

        XCTAssertEqual(runs, 1)
        XCTAssertTrue(sheets.areSheetsClosed)
    }

    func testReceivedTransactionCanReplaceOnlyReceive() {
        let sheets = SheetViewModel()
        XCTAssertTrue(sheets.canPresentReceivedTx)
        for id in SheetID.allCases {
            sheets.activeSheetConfiguration = SheetConfiguration(id: id, data: nil)
            XCTAssertEqual(sheets.canPresentReceivedTx, id == .receive, id.rawValue)
        }
    }

    func testLateDismissOfPreviousSheetKeepsNextSheetOpen() {
        let sheets = SheetViewModel()

        sheets.showSheet(.quickpay)
        sheets.hideSheet(reason: "Quickpay later")
        sheets.showSheet(.receive)

        // SwiftUI runs the quickpay sheet's onDismiss after its dismiss animation,
        // by which time the receive sheet is already active.
        sheets.hideSheetIfActive(.quickpay, reason: "Quickpay sheet dismissed")

        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .receive)
        XCTAssertNotNil(sheets.receiveSheetItem)
    }

    func testDismissOfActiveSheetHidesIt() {
        let sheets = SheetViewModel()

        sheets.showSheet(.quickpay)
        sheets.hideSheetIfActive(.quickpay, reason: "Quickpay sheet dismissed")

        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    func testReplacementSheetOpensOnlyWhileItsRouteIsCurrent() async throws {
        for isCurrentWhenDue in [true, false] {
            let sheets = SheetViewModel()
            sheets.showSheet(.scanner)
            var isCurrent = true

            sheets.showSheet(.lnurlAuth, isCurrent: { isCurrent })
            XCTAssertNil(sheets.activeSheetConfiguration)
            isCurrent = isCurrentWhenDue
            try await Task.sleep(nanoseconds: UInt64((SheetViewModel.replacementDelaySeconds + 0.3) * 1_000_000_000))

            XCTAssertEqual(sheets.activeSheetConfiguration?.id, isCurrentWhenDue ? .lnurlAuth : nil)
            XCTAssertFalse(sheets.isReplacingSheet)
            XCTAssertNil(sheets.replacingSheetID)
        }
    }

    func testDeferredActionIsDiscardedWhenAnotherSheetOpens() async {
        for closesCompetingSheet in [false, true] {
            let sheets = SheetViewModel()
            sheets.showSheet(.receive)
            let discarded = expectation(description: "Replacement discarded")
            sheets.hideSheetBeforePerforming(reason: "Opening contact payment", onDiscard: { discarded.fulfill() }) {
                XCTFail("The abandoned action must not replace another sheet")
            }
            sheets.showSheet(.scanner)
            if closesCompetingSheet {
                sheets.hideSheet()
            }

            await fulfillment(of: [discarded], timeout: 3)
            XCTAssertEqual(sheets.activeSheetConfiguration?.id, closesCompetingSheet ? nil : .scanner)
        }
    }

    func testOldDeferredActionDoesNotRunWhileANewerReplacementIsQueued() async {
        let sheets = SheetViewModel()
        sheets.showSheet(.receive)
        let discarded = expectation(description: "Contact Pay handoff discarded")
        let replacement = expectation(description: "New handoff opened")
        sheets.hideSheetBeforePerforming(reason: "Opening contact payment", onDiscard: { discarded.fulfill() }) {
            XCTFail("The old handoff must not open between newer sheets")
            sheets.showSheet(.send)
        }
        sheets.showSheet(.scanner)
        sheets.hideSheetBeforePerforming(reason: "Replace scanner") {
            sheets.showSheet(.security)
            replacement.fulfill()
        }

        await fulfillment(of: [discarded, replacement], timeout: 3, enforceOrder: true)
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .security)
    }

    func testDeferredActionOpensSendAfterReceiveCloses() async {
        let sheets = SheetViewModel()
        sheets.showSheet(.receive)
        let opened = expectation(description: "Send opened")
        opened.assertForOverFulfill = true
        sheets.hideSheetBeforePerforming(reason: "Opening contact payment", onDiscard: { XCTFail("Valid handoff was discarded") }) {
            sheets.showSheet(.send, data: SendConfig(view: .amount))
            opened.fulfill()
        }

        XCTAssertNil(sheets.activeSheetConfiguration)
        await fulfillment(of: [opened], timeout: 3)
        XCTAssertEqual(sheets.sendSheetItem?.initialRoute, .amount)
    }

    func testLateDismissOfReplacedSheetKeepsNewerSheetWithSameID() throws {
        let sheets = SheetViewModel()

        sheets.showSheet(.pubkyAuthApproval)
        let replaced = try XCTUnwrap(sheets.activeSheetConfiguration)
        sheets.hideSheet(reason: "Same link handled again")
        sheets.showSheet(.pubkyAuthApproval)
        let current = try XCTUnwrap(sheets.activeSheetConfiguration)

        // The replaced sheet disappears after its successor is shown, and both share the sheet ID.
        sheets.hideSheetIfActive(presentationID: replaced.presentationID, reason: "Pubky auth approval sheet dismissed")

        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, current.presentationID)

        sheets.hideSheetIfActive(presentationID: current.presentationID, reason: "Pubky auth approval sheet dismissed")

        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    func testReplacedSheetDismissKeepsNewerSheetWhicheverCallbackRunsFirst() throws {
        for replacementAppearsFirst in [false, true] {
            let sheets = SheetViewModel()

            sheets.showSheet(.pubkyAuthApproval)
            let replaced = try XCTUnwrap(sheets.activeSheetConfiguration)
            sheets.markSheetShown(presentationID: replaced.presentationID)
            sheets.hideSheet(reason: "Same link handled again")
            sheets.showSheet(.pubkyAuthApproval)
            let current = try XCTUnwrap(sheets.activeSheetConfiguration)

            if replacementAppearsFirst {
                sheets.markSheetShown(presentationID: current.presentationID)
                sheets.hideDismissedSheet(reason: "Replaced sheet dismissed")
            } else {
                sheets.hideDismissedSheet(reason: "Replaced sheet dismissed")
                sheets.markSheetShown(presentationID: current.presentationID)
            }
            XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, current.presentationID)

            // The current sheet appearing again, as after its PIN check closes, still dismisses once.
            sheets.markSheetShown(presentationID: current.presentationID)
            sheets.hideDismissedSheet(reason: "Current sheet dismissed")
            XCTAssertNil(sheets.activeSheetConfiguration)
        }
    }
}
