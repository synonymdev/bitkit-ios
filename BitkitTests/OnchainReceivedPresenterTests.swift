@testable import Bitkit
import XCTest

@MainActor
final class OnchainReceivedPresenterTests: XCTestCase {
    private let sheets = SheetViewModel()

    private func makeApp() -> AppViewModel {
        AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
    }

    private var shown: ReceivedTxSheetDetails? {
        sheets.activeSheetConfiguration?.data as? ReceivedTxSheetDetails
    }

    func testANoticeOfThePumpShowsTheSheetAtOnceWithItsAmount() {
        let app = makeApp()
        app.showWalletNotice(.received(txid: "txid", sats: 1234))
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .receivedTx)
        XCTAssertEqual(shown?.sats, 1234)
        XCTAssertEqual(shown?.paymentId, "txid")
    }

    func testASecondPaymentDoesNotReplaceOneThatWaitsForTheUser() async throws {
        let app = makeApp()
        app.canSeeSheets = { false }
        app.showWalletNotice(.received(txid: "first", sats: 1000))
        app.showWalletNotice(.received(txid: "second", sats: 2000))
        XCTAssertEqual(shown?.paymentId, "first")
        XCTAssertNil(sheets.replacingSheetID)

        // The user is back: a new payment shows as always
        app.canSeeSheets = { true }
        app.showWalletNotice(.received(txid: "third", sats: 3000))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(shown?.paymentId, "third")

        // One the user saw is not waiting any more
        app.canSeeSheets = { false }
        app.showWalletNotice(.received(txid: "fourth", sats: 4000))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(shown?.paymentId, "fourth")
    }

    /// Payments of one sync while the receive screen is open: each takes the place of the one that waits for it to close.
    func testTheLastPaymentShowsWhenSeveralWaitForAnotherSheetToClose() async throws {
        let app = makeApp()
        app.canSeeSheets = { true }
        sheets.showSheet(.receive)
        app.showWalletNotice(.received(txid: "first", sats: 1000))
        app.showWalletNotice(.received(txid: "second", sats: 2000))
        app.showWalletNotice(.received(txid: "third", sats: 3000))
        XCTAssertNil(shown, "Nothing opens before the receive screen is closed")
        for _ in 0 ..< 15 {
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(shown == nil || shown?.paymentId == "third", "A payment that waited must not open or come back")
        }
        XCTAssertEqual(shown?.paymentId, "third")
        XCTAssertFalse(sheets.isReplacingSheet)
    }

    /// The user came back, left the sheet open and went away again.
    func testASheetTheUserSawDoesNotKeepTheNextOneBack() async throws {
        let app = makeApp()
        app.canSeeSheets = { false }
        app.showWalletNotice(.received(txid: "first", sats: 1000))
        app.noteSheetsSeen()
        app.showWalletNotice(.received(txid: "second", sats: 2000))
        XCTAssertEqual(shown?.paymentId, "first", "Nobody saw it")

        app.canSeeSheets = { true }
        app.noteSheetsSeen()
        app.canSeeSheets = { false }
        app.showWalletNotice(.received(txid: "third", sats: 3000))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(shown?.paymentId, "third")
    }

    func testNothingIsShownForNothing() {
        let app = makeApp()
        app.presentOnchainReceived(txid: "txid", sats: 0)
        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    func testTheOtherNoticesShowNoSheet() {
        let app = makeApp()
        app.showWalletNotice(.removed(txid: "txid"))
        XCTAssertNil(sheets.activeSheetConfiguration)
    }
}
