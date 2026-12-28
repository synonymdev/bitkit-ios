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

    /// Records the payments whose sheets open, in order.
    private func opened(_ seconds: Double, _ work: () -> Void) async throws -> [String] {
        var ids: [String] = []
        let following = sheets.$activeSheetConfiguration.sink {
            if let id = ($0?.data as? ReceivedTxSheetDetails)?.paymentId {
                ids.append(id)
            }
        }
        work()
        try await Task.sleep(for: .seconds(seconds))
        following.cancel()
        return ids
    }

    /// Payments of one sync while the receive screen is open: the pump gives the one to the shown address last, and its
    /// sheet is the one that comes, whatever an old payment does.
    func testTheLastPaymentShowsWhenSeveralWaitForTheReceiveScreenToClose() async throws {
        let app = makeApp()
        sheets.showSheet(.receive)
        let ids = try await opened(3) {
            app.showWalletNotice(.received(txid: "old", sats: 21000))
            app.showWalletNotice(.received(txid: "older", sats: 22000))
            app.showWalletNotice(.received(txid: "shown", sats: 6003))
            XCTAssertNil(shown, "Nothing opens before the receive screen is closed")
        }
        XCTAssertEqual(ids, ["shown"], "A payment that waited must not open or come back")
        XCTAssertEqual(shown?.sats, 6003)
        XCTAssertFalse(sheets.isReplacingSheet)
    }

    /// Also one that nobody saw yet, because the app is not in front.
    func testTheLastPaymentReplacesASheetThatIsOpen() async throws {
        let app = makeApp()
        let ids = try await opened(3) {
            app.showWalletNotice(.received(txid: "first", sats: 1000))
            app.showWalletNotice(.received(txid: "second", sats: 2000))
            app.showWalletNotice(.received(txid: "third", sats: 3000))
        }
        XCTAssertEqual(ids, ["first", "third"])
        XCTAssertEqual(shown?.paymentId, "third")
    }

    func testASheetTheUserOpensEndsTheWait() async throws {
        let app = makeApp()
        sheets.showSheet(.receive)
        let ids = try await opened(4) {
            app.showWalletNotice(.received(txid: "first", sats: 1000))
            app.showWalletNotice(.received(txid: "second", sats: 2000))
            sheets.showSheet(.scanner)
        }
        XCTAssertEqual(ids, [])
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .scanner)

        // A payment that comes later is told as always
        let later = try await opened(2) { app.showWalletNotice(.received(txid: "third", sats: 3000)) }
        XCTAssertEqual(later, ["third"])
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
