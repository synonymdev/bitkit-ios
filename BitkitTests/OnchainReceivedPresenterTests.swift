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

    /// Two payments of one sync while the receive screen is open: the first waits for it to close.
    func testASecondPaymentDoesNotFlashWhileTheFirstWaitsForAnotherSheetToClose() async throws {
        let app = makeApp()
        app.canSeeSheets = { true }
        sheets.showSheet(.receive)
        app.showWalletNotice(.received(txid: "first", sats: 1000))
        app.showWalletNotice(.received(txid: "second", sats: 2000))
        XCTAssertNil(shown, "Nothing opens before the receive screen is closed")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(shown?.paymentId, "first")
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
