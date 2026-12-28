@testable import Bitkit
import LDKNode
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

    func testAWipeThatStartsDuringAReplacementDropsTheScannedSheet() async throws {
        var allowsWalletWork = true
        let sheets = SheetViewModel(allowsWalletWork: { allowsWalletWork })
        sheets.showSheet(.scanner)
        sheets.showSheet(.lnurlAuth)
        XCTAssertTrue(sheets.isReplacingSheet)

        allowsWalletWork = false
        try await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds + 0.3))

        XCTAssertNil(sheets.activeSheetConfiguration, "A sheet a scan or deep link asked for never opens over a wipe")
        XCTAssertFalse(sheets.isReplacingSheet)
    }

    func testAWipeThatStartsDuringTheCloseDropsTheActionAfterIt() async throws {
        var allowsWalletWork = true
        let sheets = SheetViewModel(allowsWalletWork: { allowsWalletWork })
        sheets.showSheet(.scanner)
        var ran = false
        var discarded = false
        sheets.hideSheetBeforePerforming(reason: "Scanner routed a payment", onDiscard: { discarded = true }) { ran = true }

        allowsWalletWork = false
        try await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds + 0.3))

        XCTAssertFalse(ran, "Nothing a scan routed runs once a wipe has started")
        XCTAssertTrue(discarded)
    }

    func testQueuedSendCannotReplaceANewerLnurlConfirmation() async throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        sheets.showSheet(.send, data: SendConfig(view: .options))
        XCTAssertTrue(sheets.isReplacingSheet)
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        let confirmation = try XCTUnwrap(sheets.sendSheetItem)
        // Drain the queued replacement on the same main queue.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + SheetViewModel.replacementDelaySeconds) {
                continuation.resume()
            }
        }
        XCTAssertEqual(sheets.sendSheetItem?.id, confirmation.id)
        XCTAssertEqual(sheets.sendSheetItem?.initialRoute, .lnurlPayConfirm)
    }

    func testReceivedTransactionCanReplaceOnlyReceive() {
        let sheets = SheetViewModel()
        XCTAssertTrue(sheets.canPresentReceivedTx)
        for id in SheetID.allCases {
            sheets.activeSheetConfiguration = SheetConfiguration(id: id, data: nil)
            XCTAssertEqual(sheets.canPresentReceivedTx, id == .receive, id.rawValue)
        }
    }

    func testPaymentRequestsWaitWhileDeleteProfileAsks() {
        let sheets = SheetViewModel()
        XCTAssertTrue(sheets.canPresentPaymentRequest)

        sheets.isProfileDeletionOpen = true

        XCTAssertFalse(sheets.canPresentPaymentRequest)
        XCTAssertFalse(sheets.canPresentReceivedTx)

        sheets.isProfileDeletionOpen = false

        XCTAssertTrue(sheets.canPresentPaymentRequest)
        XCTAssertTrue(sheets.canPresentReceivedTx)
        sheets.showSheet(.receive)
        XCTAssertFalse(sheets.canPresentPaymentRequest)
    }

    /// The payment counts as seen by then, so nothing shows it later.
    func testAPaymentReceivedWhileDeleteProfileAsksShowsAfterThat() {
        let sheets = SheetViewModel()
        sheets.isProfileDeletionOpen = true
        for sats: UInt64 in [1000, 2000] {
            sheets.showSheet(.receivedTx, data: ReceivedTxSheetDetails(type: .lightning, sats: sats))
            XCTAssertNil(sheets.activeSheetConfiguration)
        }

        sheets.isProfileDeletionOpen = false

        XCTAssertEqual(sheets.receivedTxSheetItem?.details.sats, 2000, "The last one, as at any other time")
        XCTAssertFalse(sheets.canPresentPaymentRequest, "A payment request waits for it")
        sheets.hideSheet()
        sheets.isProfileDeletionOpen = true
        sheets.isProfileDeletionOpen = false
        XCTAssertNil(sheets.activeSheetConfiguration, "It shows once")
    }

    func testAPaymentThatIsGoneBeforeItsSheetOpensDoesNotShow() async {
        let events: [(name: String, of: (_ txid: String) -> Event)] = [
            ("evicted", { .onchainTransactionEvicted(txid: $0) }),
            ("replaced", { .onchainTransactionReplaced(txid: $0, conflicts: ["cc"]) }),
        ]
        for event in events {
            for (isAsking, isReady) in [(false, false), (true, false), (true, true), (false, true)] {
                let name = "\(event.name), Delete Profile asks: \(isAsking), the sheet was ready: \(isReady)"
                let sheets = SheetViewModel()
                let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
                sheets.isProfileDeletionOpen = isAsking
                let (gone, other) = (UUID().uuidString, UUID().uuidString)
                let showing = app.presentReceivedSheetForOnchainTransaction(txid: gone, amountSats: 1000)
                if isReady {
                    await showing?.value
                }

                app.handleLdkNodeEvent(event.of(gone))
                await showing?.value
                sheets.isProfileDeletionOpen = false

                let shown = isReady && !isAsking ? gone : nil
                XCTAssertEqual(sheets.receivedTxSheetItem?.details.receiptPayment, shown, "\(name): only one that shows already stays")
                sheets.hideSheet()
                sheets.isProfileDeletionOpen = isAsking
                let showingOther = app.presentReceivedSheetForOnchainTransaction(txid: other, amountSats: 1000)
                app.handleLdkNodeEvent(event.of(gone))
                await showingOther?.value
                sheets.isProfileDeletionOpen = false
                XCTAssertEqual(sheets.receivedTxSheetItem?.details.receiptPayment, other, name)
            }
        }
    }

    func testAPaymentThatWaitsForDeleteProfileDoesNotShowOverAWipe() {
        var allowsWalletWork = true
        let sheets = SheetViewModel(allowsWalletWork: { allowsWalletWork })
        sheets.isProfileDeletionOpen = true
        sheets.showSheet(.receivedTx, data: ReceivedTxSheetDetails(type: .lightning, sats: 1000))

        allowsWalletWork = false
        sheets.isProfileDeletionOpen = false

        XCTAssertNil(sheets.activeSheetConfiguration)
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
        for (id, replacementAppearsFirst) in [
            (SheetID.pubkyAuthApproval, false),
            (.pubkyAuthApproval, true),
            (.forceTransfer, false),
            (.forceTransfer, true),
        ] {
            let sheets = SheetViewModel()

            sheets.showSheet(id)
            let replaced = try XCTUnwrap(sheets.activeSheetConfiguration)
            sheets.markSheetShown(id, presentationID: replaced.presentationID)
            sheets.hideSheet(reason: "Same link handled again")
            sheets.showSheet(id)
            let current = try XCTUnwrap(sheets.activeSheetConfiguration)

            if replacementAppearsFirst {
                sheets.markSheetShown(id, presentationID: current.presentationID)
                sheets.hideDismissedSheet(id, reason: "Replaced sheet dismissed")
            } else {
                sheets.hideDismissedSheet(id, reason: "Replaced sheet dismissed")
                sheets.markSheetShown(id, presentationID: current.presentationID)
            }
            XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, current.presentationID)

            // The current sheet appearing again, as after its PIN check closes, still dismisses once.
            sheets.markSheetShown(id, presentationID: current.presentationID)
            sheets.hideDismissedSheet(id, reason: "Current sheet dismissed")
            XCTAssertNil(sheets.activeSheetConfiguration)
        }
    }

    func testASheetsDismissDoesNotCountForAnotherSheet() throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.pubkyAuthApproval)
        try sheets.markSheetShown(.pubkyAuthApproval, presentationID: XCTUnwrap(sheets.activeSheetConfiguration).presentationID)
        sheets.hideSheet(reason: "Its dismiss callback is still to come")
        sheets.showSheet(.forceTransfer)
        let prompt = try XCTUnwrap(sheets.activeSheetConfiguration)
        sheets.markSheetShown(.forceTransfer, presentationID: prompt.presentationID)

        sheets.hideDismissedSheet(.pubkyAuthApproval)
        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, prompt.presentationID)
        sheets.hideDismissedSheet(.pubkyAuthApproval)
        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, prompt.presentationID)

        sheets.hideDismissedSheet(.forceTransfer)
        XCTAssertNil(sheets.activeSheetConfiguration)
    }
}
