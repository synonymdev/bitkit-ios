@testable import Bitkit
import LDKNode
import XCTest

/// What each of ldk-node's on-chain events tells the user and changes in the wallet, and in which order.
@MainActor
final class LdkOnchainEventAdapterTests: XCTestCase {
    private let txid = String(repeating: "ab", count: 32)
    private var calls: [String] = []
    private var holds = false
    private var isNew = true
    private var isReceived = false
    private var wasReplaced = false

    private var adapter: LdkOnchainEventAdapter {
        LdkOnchainEventAdapter(effects: OnchainEventEffects(
            listed: { txid, isConfirmed, isHistory, addresses in
                MainActor.assumeIsolated { self.calls.append("listed \(txid.prefix(2)) \(isConfirmed) \(isHistory) \(addresses)") }
            },
            unlisted: { txid in MainActor.assumeIsolated { self.calls.append("unlisted \(txid.prefix(2))") } },
            notice: { notice in MainActor.assumeIsolated { self.calls.append("notice \(notice)") } }
        ))
    }

    private var checks: LdkOnchainEventAdapter.Checks {
        LdkOnchainEventAdapter.Checks(
            holdsReceive: { _, sats, height, time in
                self.calls.append("hold \(sats) \(height.map(String.init) ?? "-") \(time.map(String.init) ?? "-")")
                return self.holds
            },
            isNewConfirmedReceive: { time, height in
                self.calls.append("new \(time) \(height)")
                return self.isNew
            },
            isReceived: { _ in await MainActor.run { self.isReceived } },
            wasReplaced: { _ in await MainActor.run { self.wasReplaced } }
        )
    }

    private func details(_ amountSats: Int64) -> LDKNode.TransactionDetails {
        func output(_ address: String?, _ n: UInt32) -> LDKNode.TxOutput {
            .init(scriptpubkey: "0014", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: address, value: 1, n: n)
        }
        return .init(amountSats: amountSats, inputs: [], outputs: [output("first", 0), output(nil, 1), output("second", 2)])
    }

    private func received(_ sats: Int64 = 1000) -> LDKNode.Event {
        .onchainTransactionReceived(txid: txid, details: details(sats))
    }

    private func confirmed(_ sats: Int64 = 1000) -> LDKNode.Event {
        .onchainTransactionConfirmed(txid: txid, blockHash: "hash", blockHeight: 900, confirmationTime: 1_790_000_000, details: details(sats))
    }

    private func notice(_ notice: OnchainEventNotice) -> String {
        "notice \(notice)"
    }

    private func announce(_ event: LDKNode.Event) -> [String] {
        calls = []
        adapter.announce(event, checks: checks)
        return calls
    }

    private func waitForCalls(_ count: Int) async throws {
        for _ in 0 ..< 200 where calls.count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - What the user is told

    func testAPaymentInTheMempoolIsToldBeforeTheHandlingOfTheEventReturns() {
        XCTAssertEqual(announce(received()), ["hold 1000 - -", notice(.received(txid: txid, sats: 1000))])
    }

    func testAConfirmedPaymentIsToldWhenItIsNew() {
        XCTAssertEqual(
            announce(confirmed()),
            ["hold 1000 900 1790000000", "new 1790000000 900", notice(.received(txid: txid, sats: 1000))]
        )
        isNew = false
        XCTAssertEqual(announce(confirmed()), ["hold 1000 900 1790000000", "new 1790000000 900"])
    }

    func testAPaymentHeldDuringARestoreIsNotTold() {
        holds = true
        XCTAssertEqual(announce(received()), ["hold 1000 - -"])
        XCTAssertEqual(announce(confirmed()), ["hold 1000 900 1790000000"], "Its age is not looked at before the hold lifts")
    }

    func testATransactionWithoutAnIncomingAmountIsNotTold() {
        for sats in [Int64(0), -1000] {
            XCTAssertEqual(announce(received(sats)), ["hold \(sats) - -"])
            XCTAssertEqual(announce(confirmed(sats)), ["hold \(sats) 900 1790000000", "new 1790000000 900"])
        }
    }

    func testAReplacedTransactionIsToldAsReceivedOrSent() async throws {
        let event = LDKNode.Event.onchainTransactionReplaced(txid: txid, conflicts: ["cd"])
        XCTAssertEqual(announce(event), [], "The activity is read first")
        try await waitForCalls(1)
        XCTAssertEqual(calls, [notice(.sentReplaced(txid: txid))])

        isReceived = true
        _ = announce(event)
        try await waitForCalls(1)
        XCTAssertEqual(calls, [notice(.receivedReplaced(txid: txid))])
    }

    func testAReorgIsToldBeforeTheHandlingOfTheEventReturns() {
        XCTAssertEqual(announce(.onchainTransactionReorged(txid: txid)), [notice(.unconfirmed(txid: txid))])
    }

    func testARemovedTransactionIsToldUnlessItWasReplaced() async throws {
        let event = LDKNode.Event.onchainTransactionEvicted(txid: txid)
        XCTAssertEqual(announce(event), [], "The activity is read first")
        try await waitForCalls(1)
        XCTAssertEqual(calls, [notice(.removed(txid: txid))])

        wasReplaced = true
        _ = announce(event)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(calls, [])
    }

    // MARK: - What the wallet does

    func testListedAndUnlistedAreCalledBeforeTheHandlingOfTheEventReturns() {
        let cases: [(LDKNode.Event, String)] = [
            (received(), #"listed ab false false ["first", "second"]"#),
            (confirmed(), #"listed ab true false ["first", "second"]"#),
            (.onchainTransactionReplaced(txid: txid, conflicts: ["cd"]), "unlisted ab"),
            (.onchainTransactionReorged(txid: txid), "unlisted ab"),
            (.onchainTransactionEvicted(txid: txid), "unlisted ab"),
        ]
        for (event, expected) in cases {
            calls = []
            adapter.list(event)
            XCTAssertEqual(calls, [expected])
        }
    }

    func testOtherEventsCallNothing() {
        let events: [LDKNode.Event] = [
            .syncCompleted(syncType: .onchainWallet, syncedBlockHeight: 900),
            .balanceChanged(
                oldSpendableOnchainBalanceSats: 0, newSpendableOnchainBalanceSats: 1, oldTotalOnchainBalanceSats: 0,
                newTotalOnchainBalanceSats: 1, oldTotalLightningBalanceSats: 0, newTotalLightningBalanceSats: 0
            ),
        ]
        for event in events {
            XCTAssertEqual(announce(event), [])
            adapter.list(event)
            XCTAssertEqual(calls, [])
        }
    }

    // MARK: - The view models behind it

    func testWorkRunsAtOnceOnTheMainActorAndLaterElsewhere() async throws {
        var ran = 0
        onMainActorNowOrSoon { ran += 1 }
        XCTAssertEqual(ran, 1)

        await Task.detached {
            onMainActorNowOrSoon {
                XCTAssertTrue(Thread.isMainThread)
                self.calls.append("late")
            }
        }.value
        try await waitForCalls(1)
        XCTAssertEqual(calls, ["late"])
    }

    func testEachNoticeShowsItsToast() {
        snapshotAppDefaults(ToastWindowManager.disableAllToastsKey)
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let app = AppViewModel()
        let cases: [(OnchainEventNotice, String, String, String)] = [
            (.receivedReplaced(txid: txid), "ReceivedTransactionReplacedToast",
             "wallet__toast_received_transaction_replaced_title", "wallet__toast_received_transaction_replaced_description"),
            (.sentReplaced(txid: txid), "TransactionReplacedToast",
             "wallet__toast_transaction_replaced_title", "wallet__toast_transaction_replaced_description"),
            (.unconfirmed(txid: txid), "TransactionUnconfirmedToast",
             "wallet__toast_transaction_unconfirmed_title", "wallet__toast_transaction_unconfirmed_description"),
            (.removed(txid: txid), "TransactionRemovedToast",
             "wallet__toast_transaction_removed_title", "wallet__toast_transaction_removed_description"),
        ]
        for (notice, identifier, title, description) in cases {
            ToastWindowManager.shared.currentToast = nil
            app.showOnchainNotice(notice)
            let toast = ToastWindowManager.shared.currentToast
            XCTAssertEqual(toast?.accessibilityIdentifier, identifier)
            XCTAssertEqual(toast?.title, t(title))
            XCTAssertEqual(toast?.description, t(description))
        }
        ToastWindowManager.shared.currentToast = nil
        app.showOnchainNotice(.received(txid: txid, sats: 0))
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    /// Through the app's own event handler: the toast is there when the handler returns.
    func testAReorgEventReachesTheUserThroughTheAppsHandler() {
        snapshotAppDefaults(ToastWindowManager.disableAllToastsKey)
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let app = AppViewModel()
        ToastWindowManager.shared.currentToast = nil

        app.handleNodeEvent(Bitkit.NodeEvent(ldk: .onchainTransactionReorged(txid: txid)))

        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "TransactionUnconfirmedToast")
        ToastWindowManager.shared.currentToast = nil
    }

    /// Through the app's own event handler: a restore keeps the payment with what its event said, and tells nothing.
    func testAReceiveDuringARestoreIsKeptWithItsBlock() {
        snapshotAppDefaults("pendingRestoreActivitySeenSince")
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 1_700_000_000
        let app = AppViewModel()

        app.handleNodeEvent(Bitkit.NodeEvent(ldk: confirmed()))

        XCTAssertEqual(app.restoreHeldReceives.map(\.txid), [txid])
        XCTAssertEqual(app.restoreHeldReceives.first?.amountSats, 1000)
        XCTAssertEqual(app.restoreHeldReceives.first?.blockHeight, 900)
        XCTAssertEqual(app.restoreHeldReceives.first?.confirmationTime, 1_790_000_000)
    }

    func testAReceiveIsHeldWhenTheViewModelIsGone() throws {
        snapshotAppDefaults("pendingRestoreActivitySeenSince")
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 0
        var app: AppViewModel? = AppViewModel()
        let checks = try XCTUnwrap(app?.ldkOnchainEventChecks)
        XCTAssertFalse(checks.holdsReceive(txid, 1000, nil, nil))
        app = nil
        XCTAssertTrue(checks.holdsReceive(txid, 1000, nil, nil), "Nobody is left to show the sheet")
    }

    func testAListedOrUnlistedTransactionRefreshesTheBalance() async throws {
        snapshotAppDefaultsDomain()
        for unlists in [false, true] {
            let reader = FakeOnchainReader()
            reader.set(total: 1000, spendable: 900)
            let wallet = WalletViewModel.reading(from: reader)
            // Both are kept in the preferences, where the first pass left what the second one waits for
            wallet.totalOnchainSats = 0
            wallet.spendableOnchainBalanceSats = 0
            reader.set(total: 7000, spendable: 6000)

            if unlists {
                wallet.onchainEventEffects.unlisted(txid)
            } else {
                wallet.onchainEventEffects.listed(txid, false, false, [])
            }

            for _ in 0 ..< 500 where wallet.spendableOnchainBalanceSats != 6000 || wallet.totalOnchainSats != 7000 {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(wallet.totalOnchainSats, 7000)
            XCTAssertEqual(wallet.spendableOnchainBalanceSats, 6000)
        }
    }
}
