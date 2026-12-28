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
