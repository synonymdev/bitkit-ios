@testable import Bitkit
import BitkitCore
import Paykit
import SwiftUI
import XCTest

@MainActor
final class SendSheetLifecycleTests: XCTestCase {
    func testScannerReplacementPreservesLnurlConfirmation() async throws {
        let (app, sheets, prompt, window, _) = makeHost()
        defer {
            sheets.hideSheet(reason: "Test cleanup")
            window.isHidden = true
            window.rootViewController = nil
        }
        sheets.showSheet(.send, data: SendConfig(view: .options))
        try await Task.sleep(for: .seconds(1))
        sheets.hideSheet(reason: "Close previous send")
        // A new scan can resolve while the previous send is still animating out.
        sheets.showSheet(.scanner)
        app.resetSendState()
        app.lnurlPayData = LnurlPayData(
            uri: "https://example.com/replacement", callback: "https://example.com/callback",
            minSendable: 222_538, maxSendable: 222_538,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(app.lnurlPayData?.minSendable, 222_538, "The retiring send must not clear the replacement scan")
        sheets.hideSheet(reason: "Close replacement")
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(app.lnurlPayData, "Closing the current send must still clean up its state")
        for amount: UInt64 in [222_000, 222_538, 222_222, 500_500] {
            sheets.showSheet(.scanner)
            try await Task.sleep(for: .seconds(1))
            prompt.isPresented = true
            try await Task.sleep(for: .milliseconds(500))
            app.lnurlPayData = LnurlPayData(
                uri: "https://example.com/pay", callback: "https://example.com/callback",
                minSendable: amount, maxSendable: amount,
                metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
            )
            app.selectedWalletToPayFrom = .lightning
            sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
            prompt.isPresented = false
            try await Task.sleep(for: .seconds(2))
            XCTAssertEqual(app.lnurlPayData?.minSendable, amount)
            XCTAssertEqual(sheets.sendSheetItem?.initialRoute, .lnurlPayConfirm)
            // Scanning again inside the current send transfers ownership to its new state.
            let current = app.lnurlPayData
            app.resetSendState(ownerID: sheets.activeSheetConfiguration?.presentationID)
            app.lnurlPayData = current
            app.selectedWalletToPayFrom = .lightning
            try await Task.sleep(for: .milliseconds(100))
            sheets.hideSheet(reason: "Close LNURL send")
            try await Task.sleep(for: .seconds(1))
            XCTAssertNil(app.lnurlPayData, "Closing the current send must still clean up its state")
        }
    }

    func testExternalLnurlHandoffDoesNotTransferOwnershipToOpenSend() async throws {
        let (app, sheets, _, window, _) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        SettingsViewModel.shared.storeQuickpaySettings(enabled: false)
        sheets.showSheet(.send, data: SendConfig(view: .options))
        try await Task.sleep(for: .seconds(1))
        let previousID = try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)
        let previousFlow = try XCTUnwrap(sheets.sendSheetItem?.state)
        let previousGeneration = app.sendStateGeneration

        // External handleScannedData resets before awaiting decode while the old Send is still current.
        app.resetSendState()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(previousFlow.ownedSendStateGeneration, previousGeneration,
                       "An unrelated scan must not transfer its state to the open Send")
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        PaymentNavigationHelper.openPaymentSheet(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheetViewModel: sheets
        )
        try await Task.sleep(for: .seconds(1))
        XCTAssertNotEqual(sheets.activeSheetConfiguration?.presentationID, previousID)
        XCTAssertEqual(sheets.sendSheetItem?.initialRoute, .lnurlPayConfirm)
        XCTAssertEqual(app.lnurlPayData?.minSendable, 222_222,
                       "Retiring Send must not clear the external replacement target")
        sheets.hideSheet(reason: "Close external replacement")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(app.lnurlPayData, "The replacement must still clean up its own state")
    }

    func testTransientSendUnmountKeepsCurrentLnurlState() async throws {
        let (app, sheets, prompt, window, _) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        try await Task.sleep(for: .seconds(1))
        let presentationID = try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)
        XCTAssertEqual(app.lnurlPayData?.minSendable, 222_222)
        // Nested sheet dismissal may recreate Send content without ending its presentation.
        prompt.isSendMounted = false
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, presentationID)
        XCTAssertEqual(app.lnurlPayData?.minSendable, 222_222, "A transient unmount must retain the active scan")
        prompt.isSendMounted = true
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(app.lnurlPayData?.minSendable, 222_222, "Replacement content needs the active scan")
        sheets.hideSheet(reason: "Close current presentation")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(app.lnurlPayData, "Ending the presentation must still clean up")
    }

    func testRemountDoesNotRepeatOptionsSetupAfterLnurlScan() async throws {
        let (app, sheets, prompt, window, wallet) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        sheets.showSheet(.send, data: SendConfig(view: .options))
        try await Task.sleep(for: .seconds(1))
        app.resetSendState(ownerID: sheets.activeSheetConfiguration?.presentationID)
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 150
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        flow.navigationPath = [.lnurlPayConfirm]
        try await Task.sleep(for: .milliseconds(100))
        prompt.isSendMounted = false
        try await Task.sleep(for: .milliseconds(500))
        prompt.isSendMounted = true
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(flow.rootRoute, .options)
        XCTAssertEqual(flow.navigationPath, [.lnurlPayConfirm])
        XCTAssertEqual(app.lnurlPayData?.minSendable, 222_222, "Recreated options-root Send must not clear its scanned target")
        XCTAssertEqual(wallet.sendAmountSats, 150, "Recreated Send must not reset the entered amount")
        sheets.hideSheet(reason: "Close remounted send")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(app.lnurlPayData)
        XCTAssertNil(wallet.sendAmountSats)
    }

    func testRemountPreservesVariableLnurlEnteredAmount() async throws {
        let (app, sheets, prompt, window, wallet) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.lnurlPayData = LnurlPayData(
            uri: "https://example.com/variable", callback: "https://example.com/callback",
            minSendable: 149_500, maxSendable: 200_999,
            metadataStr: "[]", commentAllowed: 12, allowsNostr: false, nostrPubkey: nil
        )
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayAmount))
        try await Task.sleep(for: .seconds(1))
        wallet.sendAmountSats = 150
        prompt.isSendMounted = false
        try await Task.sleep(for: .milliseconds(500))
        prompt.isSendMounted = true
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(app.lnurlPayData?.minSendable, 149_500)
        XCTAssertEqual(wallet.sendAmountSats, 150, "Recreated amount-root Send must retain its confirmed amount")
        sheets.hideSheet(reason: "Close remounted variable send")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(app.lnurlPayData)
        XCTAssertNil(wallet.sendAmountSats)
    }

    func testRemountRetainsLnurlNavigationAndAmountDraft() async throws {
        let (app, sheets, prompt, window, wallet) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.lnurlPayData = LnurlPayData(
            uri: "https://example.com/variable", callback: "https://example.com/callback",
            minSendable: 149_500, maxSendable: 200_999,
            metadataStr: "[]", commentAllowed: 12, allowsNostr: false, nostrPubkey: nil
        )
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayAmount))
        try await Task.sleep(for: .seconds(1))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        let input = try XCTUnwrap(flow.draftAmountInput)
        input.updateFromSats(150, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()))
        wallet.sendAmountSats = 150
        flow.navigationPath = [.lnurlPayConfirm]
        flow.routingCacheResetAttempted = true
        prompt.isSendMounted = false
        try await Task.sleep(for: .milliseconds(500))
        prompt.isSendMounted = true
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(sheets.sendSheetItem?.state === flow)
        XCTAssertEqual(flow.rootRoute, .lnurlPayAmount)
        XCTAssertEqual(flow.navigationPath, [.lnurlPayConfirm])
        XCTAssertEqual(flow.draftAmountInput?.amountSats, 150)
        XCTAssertTrue(flow.draftAmountInput === input)
        XCTAssertTrue(flow.routingCacheResetAttempted)
        XCTAssertEqual(wallet.sendAmountSats, 150)
        XCTAssertEqual(app.lnurlPayData?.minSendable, 149_500)
        sheets.hideSheet(reason: "Close remounted review")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(app.lnurlPayData)
        XCTAssertNil(wallet.sendAmountSats)
    }

    func testAmountKeepsItsTypedDraftWhenTheStepIsRebuilt() async throws {
        let (app, sheets, prompt, window, wallet) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "amountless", paymentHash: Data(), amountSatoshis: 0, timestampSeconds: 0, expirySeconds: 0,
            isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .amount))
        try await Task.sleep(for: .seconds(1))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        let input = try XCTUnwrap(flow.draftAmountInput, "Amount must type into the sheet's draft")
        input.updateFromSats(123, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()))
        // The sync overlay covering Amount rebuilds the step, as unmounting the sheet does
        prompt.isSendMounted = false
        try await Task.sleep(for: .milliseconds(500))
        prompt.isSendMounted = true
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(flow.draftAmountInput === input)
        XCTAssertEqual(flow.draftAmountInput?.amountSats, 123)

        // Continue saved 123; back on Amount the payer changes it to 12, then the step is rebuilt again
        wallet.sendAmountSats = 123
        input.updateFromSats(12, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()))
        prompt.isSendMounted = false
        try await Task.sleep(for: .milliseconds(500))
        prompt.isSendMounted = true
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(flow.draftAmountInput?.amountSats, 12, "The saved amount must not replace a later edit")
        sheets.hideSheet(reason: "Close rebuilt amount")
    }

    func testALateWithdrawalCallbackKeepsASendOpenedAfterIt() throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.send)
        let withdrawing = try XCTUnwrap(sheets.activeSheetConfiguration)
        sheets.hideSheet(reason: "Payer dismissed the withdrawal")
        sheets.showSheet(.send)
        let fresh = try XCTUnwrap(sheets.activeSheetConfiguration)

        LnurlWithdrawConfirm.hideOriginatingSheet(sheets, presentationID: withdrawing.presentationID)
        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, fresh.presentationID, "The new Send stays open")

        LnurlWithdrawConfirm.hideOriginatingSheet(sheets, presentationID: fresh.presentationID)
        XCTAssertNil(sheets.activeSheetConfiguration, "A callback for the showing sheet still closes it")
    }

    func testALateWithdrawalResultLeavesAWithdrawalScannedAfterIt() {
        let first = UUID()
        XCTAssertTrue(LnurlWithdrawConfirm.isCurrentWithdrawal(startGeneration: first, generation: first))
        XCTAssertFalse(LnurlWithdrawConfirm.isCurrentWithdrawal(startGeneration: first, generation: UUID()), "Back and a new scan")
    }

    func testAnAmountContinueRoutesOnlyFromItsOwnVisit() {
        let generation = UUID()
        XCTAssertTrue(SendAmountView.continueOwnsVisit(
            generation: generation, currentGeneration: generation, pathAtContinue: [.amount], path: [.amount], continuedAmountSats: 10000,
            amountSats: 10000
        ))
        XCTAssertFalse(SendAmountView.continueOwnsVisit(
            generation: generation, currentGeneration: generation, pathAtContinue: [.amount], path: [], continuedAmountSats: 10000, amountSats: 10000
        ), "Back while the rate loads")
        XCTAssertFalse(SendAmountView.continueOwnsVisit(
            generation: generation, currentGeneration: UUID(), pathAtContinue: [.amount], path: [.amount], continuedAmountSats: 10000,
            amountSats: 10000
        ), "A new recipient")
        XCTAssertFalse(SendAmountView.continueOwnsVisit(
            generation: generation, currentGeneration: generation, pathAtContinue: [.amount], path: [.amount],
            continuedAmountSats: 10000, amountSats: 1000
        ), "An edit while the rate loads")
    }

    func testImmediateOwnedResetDismissalReleasesContactContext() async throws {
        let (app, sheets, _, window, _) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); app.resetSendState(); window.isHidden = true; window.rootViewController = nil }
        sheets.showSheet(.send, data: SendConfig(view: .options))
        try await Task.sleep(for: .seconds(1))
        let presentationID = try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)
        XCTAssertTrue(app.claimContactPaymentContext(ContactPaymentContext(publicKey: "first-contact")))
        app.resetSendState(preservingContactPaymentContext: true, ownerID: presentationID)
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        // Real dismissal can happen before SwiftUI delivers the generation onChange.
        sheets.hideSheet(reason: "Close immediately after own scan reset")
        XCTAssertNil(app.lnurlPayData)
        XCTAssertNil(app.contactPaymentContext, "Closing must release this Send's contact operation")
        XCTAssertTrue(app.claimContactPaymentContext(ContactPaymentContext(publicKey: "next-contact")),
                      "A later contact payment must not be blocked by the dismissed Send")
    }

    func testOnlyATapOfAvailableTakesTheRecoveredMaximum() {
        XCTAssertTrue(SendAmountView.tookAvailable(tapSats: 32000, amountSats: 32000))
        XCTAssertFalse(SendAmountView.tookAvailable(tapSats: nil, amountSats: 32000), "The same number typed")
        XCTAssertFalse(SendAmountView.tookAvailable(tapSats: 32000, amountSats: 31999), "Edited after the tap")
    }

    func testAnAbandonedManualLookupFillsOnlyAMissingDefaultRate() {
        XCTAssertTrue(SendEnterManuallyView.abandonedLookupFillsRate(feeRate: nil, selectedSpeed: .normal, defaultSpeed: .normal))
        XCTAssertFalse(SendEnterManuallyView.abandonedLookupFillsRate(feeRate: 4, selectedSpeed: .normal, defaultSpeed: .normal))
        XCTAssertFalse(SendEnterManuallyView.abandonedLookupFillsRate(feeRate: nil, selectedSpeed: .fast, defaultSpeed: .normal))
    }

    func testWithdrawStepsStillRenderOnceClosingClearsTheWithdrawal() async throws {
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let app = AppViewModel()
        app.lnurlWithdrawData = nil
        let wallet = WalletViewModel()
        let screens: [AnyView] = [AnyView(LnurlWithdrawConfirm { _ in }), AnyView(LnurlWithdrawAmount {})]
        for screen in screens {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = UIHostingController(rootView: NavigationStack { screen }
                .environment(HwWalletManager())
                .environment(PaymentRequestsModel())
                .environment(UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw CancellationError() }))
                .environmentObject(app)
                .environmentObject(wallet)
                .environmentObject(SheetViewModel())
                .environmentObject(NavigationViewModel())
                .environmentObject(SettingsViewModel.shared)
                .environmentObject(NetworkMonitor())
                .environmentObject(TagManager())
                .environmentObject(ActivityListViewModel())
                .environmentObject(FeeEstimatesManager())
                .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService())))
            window.makeKeyAndVisible()
            window.rootViewController?.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    func testNewScanStartsANewAmountDraftWithinTheSamePresentation() async throws {
        let (app, sheets, _, window, _) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayAmount))
        try await Task.sleep(for: .seconds(1))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        let first = try XCTUnwrap(flow.draftAmountInput)
        first.updateFromSats(150, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()))
        app.resetSendState(ownerID: sheets.activeSheetConfiguration?.presentationID)
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        try await Task.sleep(for: .milliseconds(500))
        let second = try XCTUnwrap(flow.draftAmountInput)
        XCTAssertFalse(first === second, "A distinct scan must not inherit the old amount draft")
        XCTAssertEqual(second.amountSats, 0)
        sheets.hideSheet(reason: "Close new scan")
    }

    func testClosingUnmountedSendStillCleansPresentationState() async throws {
        let (app, sheets, prompt, window, wallet) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        try await Task.sleep(for: .seconds(1))
        wallet.sendAmountSats = 150
        prompt.isSendMounted = false
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNotNil(app.lnurlPayData)
        sheets.hideSheet(reason: "Close while content is absent")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(app.lnurlPayData)
        XCTAssertNil(wallet.sendAmountSats)
    }

    func testMissingLnurlDataClosesItsPresentation() async throws {
        let (app, sheets, _, window, _) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
        app.lnurlPayData = nil
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(sheets.activeSheetConfiguration, "A confirmation without LNURL data must close instead of staying blank")
    }

    func testMissingLnurlDataClosesAmountRootedPresentation() async throws {
        let (app, sheets, _, window, _) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.lnurlPayData = LnurlPayData(
            uri: "https://example.com/variable", callback: "https://example.com/callback",
            minSendable: 149_500, maxSendable: 200_999,
            metadataStr: "[]", commentAllowed: 12, allowsNostr: false, nostrPubkey: nil
        )
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayAmount))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
        app.lnurlPayData = nil
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(sheets.activeSheetConfiguration, "An amount root without LNURL data must close, not stay unusable")
    }

    func testMissingDataClosesAmountRootAfterContinuingToReview() async throws {
        let (app, sheets, _, window, _) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayAmount))
        try await Task.sleep(for: .seconds(1))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        flow.navigationPath = [.lnurlPayConfirm]
        try await Task.sleep(for: .milliseconds(500))
        app.lnurlPayData = nil
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(sheets.activeSheetConfiguration, "An unavailable LNURL root must close even after continuing to review")
    }

    func testMissingDataReturnsToRouteBeforeLnurlEntry() async throws {
        let (app, sheets, _, window, _) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        sheets.showSheet(.send, data: SendConfig(view: .options))
        try await Task.sleep(for: .seconds(1))
        let presentationID = try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        flow.navigationPath = [.manual, .lnurlPayAmount, .lnurlPayConfirm]
        try await Task.sleep(for: .milliseconds(500))
        app.lnurlPayData = nil
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, presentationID)
        XCTAssertEqual(flow.navigationPath, [.manual], "Leave every unavailable LNURL route and retain the preceding recipient screen")
    }

    func testMissingDataWaitsForPaymentSubmissionToFinish() async throws {
        let (app, sheets, _, window, _) = makeHost()
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        try await Task.sleep(for: .seconds(1))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        flow.isSubmittingPayment = true
        app.lnurlPayData = nil
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
        flow.isSubmittingPayment = false
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(sheets.activeSheetConfiguration, "Recheck unavailable data after the active submission ends")
    }

    func testTheFirstSyncChecksAnLnurlOnlyWhenItIsPaid() {
        let app = AppViewModel()
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .lightning
        XCTAssertEqual(SendSheet.paidLnurl(app: app), app.lnurlPayData, "It is the only way to pay")

        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        XCTAssertEqual(SendSheet.paidLnurl(app: app), app.lnurlPayData, "Spending pays it")
        app.selectedWalletToPayFrom = .onchain
        XCTAssertNil(SendSheet.paidLnurl(app: app), "Savings pays the address")
    }

    /// Savings hasn't synced yet and Spending is empty, so only the LNURL's checks could close the review now.
    func testASavingsReviewWaitsForItsSyncWhateverTheLnurlBesideItTakes() async throws {
        let (app, sheets, _, window, wallet) = makeHost()
        defer {
            ToastWindowManager.shared.hideToast()
            sheets.hideSheet(reason: "Test cleanup")
            window.isHidden = true
            window.rootViewController = nil
        }
        wallet.nodeLifecycleState = .starting
        wallet.hasSyncedOnchainSinceStart = false
        app.contactPaymentContext = requestContext(sats: 1500)
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.lnurlPayData = makeLnurlData()
        app.selectedWalletToPayFrom = .onchain
        sheets.showSheet(.send, data: SendConfig(view: .confirm))
        try await Task.sleep(for: .seconds(1))
        let presentationID = try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)

        wallet.nodeLifecycleState = .running
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, presentationID, "The LNURL's limits closed the review")
        XCTAssertEqual(sheets.sendSheetItem?.state.hasValidatedAfterSync, false, "Savings is checked once it synced")
    }

    /// Savings can't be read while the node is off, which is no reason to pay from the hardware wallet.
    func testARequestOpenedWhileTheNodeIsOffWaitsForItAndIsThenReadAgain() async throws {
        var isNodeRunning = false
        var reads = 0
        let (app, sheets, _, window, wallet) = try makeHost(
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: isNodeRunning, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 0,
                        hasChannels: false, hasUsableChannels: false
                    )
                },
                canSendLightning: { _ in false },
                decodeInvoice: { address in
                    reads += 1
                    return .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
                },
                canRouteThroughSpark: { false }
            ),
            hardware: fundedHardware(sats: 50000)
        )
        defer {
            ToastWindowManager.shared.hideToast()
            sheets.hideSheet(reason: "Test cleanup")
            window.isHidden = true
            window.rootViewController = nil
        }
        FeeEstimatesManager().devOverrideFeeEstimates = true
        wallet.nodeLifecycleState = .starting
        let context = requestContext(sats: 1500)
        XCTAssertTrue(app.claimContactPaymentContext(context))
        try await app.handleScannedData("bcrt1qrequest", claimedContactPaymentContext: context)
        sheets.showSheet(.send, data: SendConfig(view: .confirm))
        try await Task.sleep(for: .seconds(2))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)

        XCTAssertNotEqual(flow.hwSend?.isActive, true, "The payer's hardware wallet was picked while Savings can't be read")
        XCTAssertFalse(flow.hasValidatedAfterSync)
        XCTAssertEqual(reads, 1)

        isNodeRunning = true
        wallet.nodeLifecycleState = .running
        try await Task.sleep(for: .seconds(2))

        XCTAssertEqual(reads, 2, "What can pay it is read again with the node")
        XCTAssertFalse(app.contactPaymentAwaitsNode)
        XCTAssertEqual(flow.hwSend?.isActive, true, "The hardware wallet pays what Savings can't")
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
    }

    func testAContactPaymentReadWithoutTheNodeWaitsForIt() {
        XCTAssertEqual(SendSheet.contactPaymentWaits(awaitsNode: true, picksSourceOnAmount: false, isNodeRunning: false), true)
        XCTAssertEqual(
            SendSheet.contactPaymentWaits(awaitsNode: true, picksSourceOnAmount: true, isNodeRunning: true), true, "It is read again first"
        )
        XCTAssertEqual(
            SendSheet.contactPaymentWaits(awaitsNode: false, picksSourceOnAmount: true, isNodeRunning: false), true,
            "Nothing tells what Savings can send"
        )
        XCTAssertEqual(SendSheet.contactPaymentWaits(awaitsNode: false, picksSourceOnAmount: true, isNodeRunning: true), false)
        XCTAssertNil(SendSheet.contactPaymentWaits(awaitsNode: false, picksSourceOnAmount: false, isNodeRunning: false))
    }

    func testAContactPaymentIsReadAgainOnceTheNodeCanSayWhatPaysIt() {
        func canRead(
            running: Bool = true, lightning: Bool = true, channels: Bool = true, usable: Bool = false, spark: Bool = false,
            ignoresWait: Bool = false
        ) -> Bool {
            SendSheet.canReadContactPaymentAgain(
                isNodeRunning: running, takesLightning: lightning, hasAnyChannels: channels, hasUsableChannels: usable, sparkCanPay: spark,
                ignoreChannelWait: ignoresWait
            )
        }

        XCTAssertFalse(canRead(running: false, usable: true, ignoresWait: true))
        XCTAssertFalse(canRead(), "Its channels may still come up")
        XCTAssertTrue(canRead(usable: true))
        XCTAssertTrue(canRead(channels: false))
        XCTAssertTrue(canRead(lightning: false))
        XCTAssertTrue(canRead(spark: true))
        XCTAssertTrue(canRead(ignoresWait: true))
    }

    /// A paired hardware wallet whose coins cover `sats`, composing every payment for a 141 sat fee.
    private func fundedHardware(sats: UInt64) throws -> HwWalletManager {
        let xpubs = ["nativeSegwit": "zpubSend"]
        let manager = HwWalletManager(
            watcherService: NoopWatcher(), monitoredTypes: { ["nativeSegwit"] }, electrumUrl: { "ssl://test:1" }, network: { .regtest },
            composeProvider: { _ in [.success(psbt: "psbt", fee: 141, feeRate: 1, totalSpent: 1641)] },
            persistSnapshot: { _ in }, deleteActivities: { _ in }
        )
        manager.updateDevices(knownDevices: [HwKnownDevice(
            id: "dev1", name: "dev1", path: "ble:dev1", transportType: "bluetooth", label: nil, model: "Safe 5",
            lastConnectedAt: Date(timeIntervalSince1970: 1000), xpubs: xpubs
        )], connectedDeviceId: nil)
        try manager.handleWatcherEvent(watcherId: "\(HwWalletId.derive(xpubs: xpubs))|nativeSegwit", event: .transactionsChanged(
            activities: [], transactionDetails: [],
            balance: WalletBalance(confirmed: sats, immature: 0, trustedPending: 0, untrustedPending: 0, spendable: sats, total: sats),
            txCount: 0, blockHeight: 100, accountType: .nativeSegwit,
            nextUnusedExternalAddress: BitkitCore.AddressInfo(address: "bcrt1qwatcher", path: "m/84'/1'/0'/0/0", transfers: 0)
        ))
        XCTAssertEqual(manager.maximumFundingBalanceSats, sats)
        return manager
    }

    private func requestContext(sats: UInt64) -> ContactPaymentContext {
        let request = PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: PaykitBitcoin.amount(sats: sats), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open,
                held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "payee"
        )
        return ContactPaymentContext(publicKey: request.payee, incomingPaymentRequest: request, destinations: [PaykitDestination(
            appId: Data([4]), endpoint: "btc-regtest-p2wpkh", payload: "bcrt1qrequest", payloadHash: Data([5]),
            amount: PaykitBitcoin.amount(sats: sats)
        )])
    }

    private func makeLnurlData() -> LnurlPayData {
        LnurlPayData(uri: "https://example.com/current", callback: "https://example.com/callback",
                     minSendable: 222_222, maxSendable: 222_222, metadataStr: "[]",
                     commentAllowed: nil, allowsNostr: false, nostrPubkey: nil)
    }

    private func makeHost(
        scanPaymentOperations: ScanPaymentOperations? = nil, hardware: HwWalletManager? = nil
    ) -> (AppViewModel, SheetViewModel, ScanPromptState, UIWindow, WalletViewModel) {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let camera = CameraManager.shared
        let hadCameraPermission = camera.hasPermission
        addTeardownBlock { @MainActor in camera.hasPermission = hadCameraPermission }
        // Keep hosted navigation tests from requesting system camera permission.
        camera.hasPermission = true
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(), scanPaymentOperations: scanPaymentOperations
        )
        let wallet = WalletViewModel()
        wallet.channelCount = 0
        wallet.channels = []
        wallet.nodeLifecycleState = .running
        let sheets = SheetViewModel()
        let prompt = ScanPromptState()
        let root = SendPresentationHarness(sheets: sheets, prompt: prompt)
            .environment(hardware ?? HwWalletManager())
            .environment(PaymentRequestsModel())
            .environment(TrezorManager())
            .environment(UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw CancellationError() }))
            .environment(camera)
            .environmentObject(app)
            .environmentObject(wallet)
            .environmentObject(NetworkMonitor())
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(TagManager())
            .environmentObject(PubkyProfileManager())
            .environmentObject(ActivityListViewModel())
            .environmentObject(ContactsManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(FeeEstimatesManager())
            .environmentObject(ScannerManager())
            .environmentObject(NavigationViewModel())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return (app, sheets, prompt, window, wallet)
    }
}

private struct SendPresentationHarness: View {
    @ObservedObject var sheets: SheetViewModel
    @ObservedObject var prompt: ScanPromptState
    var body: some View {
        Color.black
            .sheet(item: $sheets.scannerSheetItem, onDismiss: {
                sheets.hideSheetIfActive(.scanner, reason: "Scanner sheet dismissed")
            }) { _ in
                Text("Scanner fixture")
                    .sheet(isPresented: $prompt.isPresented) { Text("Manual entry fixture") }
            }
            .sheet(item: $sheets.sendSheetItem, onDismiss: {
                sheets.hideSheetIfActive(.send, reason: "Send sheet dismissed")
            }) { config in
                if prompt.isSendMounted {
                    SendSheet(config: config)
                        .environmentObject(sheets)
                }
            }
    }
}

private final class NoopWatcher: OnChainWatcherServicing, @unchecked Sendable {
    func startWatcher(params _: WatcherParams, listener _: EventListener) async throws {}
    func stopWatcher(watcherId _: String) throws {}
    func stopAllWatchers() {}
}

private final class ScanPromptState: ObservableObject {
    @Published var isPresented = false
    @Published var isSendMounted = true
}
