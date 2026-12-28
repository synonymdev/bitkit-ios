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

    func testEachNoticeShowsItsToast() {
        snapshotAppDefaults(ToastWindowManager.disableAllToastsKey)
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let app = makeApp()
        let cases: [(OnchainEventNotice, String, String, String)] = [
            (.receivedReplaced(txid: "txid"), "ReceivedTransactionReplacedToast",
             "wallet__toast_received_transaction_replaced_title", "wallet__toast_received_transaction_replaced_description"),
            (.sentReplaced(txid: "txid"), "TransactionReplacedToast",
             "wallet__toast_transaction_replaced_title", "wallet__toast_transaction_replaced_description"),
            (.unconfirmed(txid: "txid"), "TransactionUnconfirmedToast",
             "wallet__toast_transaction_unconfirmed_title", "wallet__toast_transaction_unconfirmed_description"),
            (.removed(txid: "txid"), "TransactionRemovedToast",
             "wallet__toast_transaction_removed_title", "wallet__toast_transaction_removed_description"),
        ]
        for (notice, identifier, title, description) in cases {
            ToastWindowManager.shared.currentToast = nil
            app.showWalletNotice(notice)
            let toast = ToastWindowManager.shared.currentToast
            XCTAssertEqual(toast?.accessibilityIdentifier, identifier)
            XCTAssertEqual(toast?.title, t(title))
            XCTAssertEqual(toast?.description, t(description))
        }
        ToastWindowManager.shared.currentToast = nil
        app.showWalletNotice(.received(txid: "txid", sats: 0))
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    /// The on-chain wallet announces its own transactions, and nobody is told twice.
    func testTheAppTellsNothingForAnOnchainEventOfTheNode() {
        snapshotAppDefaults(ToastWindowManager.disableAllToastsKey)
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let app = makeApp()
        ToastWindowManager.shared.currentToast = nil

        app.handleNodeEvent(Bitkit.NodeEvent(ldk: .onchainTransactionReorged(txid: "txid")))
        app.handleNodeEvent(Bitkit.NodeEvent(ldk: .onchainTransactionConfirmed(
            txid: "txid", blockHash: "hash", blockHeight: 900, confirmationTime: UInt64(Date().timeIntervalSince1970),
            details: .init(amountSats: 1000, inputs: [], outputs: [])
        )))

        XCTAssertNil(ToastWindowManager.shared.currentToast)
        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    func testAnOnchainChangeIsPublishedWithoutTheNode() async {
        snapshotAppDefaultsDomain()
        let reader = FakeOnchainReader()
        let wallet = WalletViewModel.reading(from: reader)
        reader.reading = OnchainBalanceReading(node: nil, onchain: OnchainBalance(totalSats: 7000, spendableSats: 6000))
        await wallet.onchainRouterActions(notice: { _ in }).refreshBalance()
        XCTAssertEqual(wallet.totalOnchainSats, 7000)
        XCTAssertEqual(wallet.spendableOnchainBalanceSats, 6000)
    }
}
