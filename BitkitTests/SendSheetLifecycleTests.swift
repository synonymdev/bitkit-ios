@testable import Bitkit
import BitkitCore
import LDKNode
import Observation
import Paykit
import SwiftUI
import XCTest

/// Seconds an invoice stays valid that isn't to expire in a test.
private let notExpiring: UInt64 = 4_000_000_000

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
        try await checkExternalLnurlHandoff(duringStartup: false)
    }

    func testExternalLnurlHandoffDuringSendStartupPreservesPaymentTarget() async throws {
        try await checkExternalLnurlHandoff(duringStartup: true)
    }

    func testExternalLnurlHandoffDuringConfirmationStartupPreservesPaymentTarget() async throws {
        try await checkExternalLnurlHandoff(duringStartup: true, originalRoute: .lnurlPayConfirm)
    }

    private func checkExternalLnurlHandoff(duringStartup: Bool, originalRoute: SendRoute = .options) async throws {
        var decoder: CheckedContinuation<BitkitCore.Scanner, Error>?
        let operations = ScanPaymentOperations(
            state: {
                ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 1_000_000,
                                 hasChannels: true, hasUsableChannels: true)
            },
            canSendLightning: { _ in true },
            decodeInvoice: { _ in try await withCheckedThrowingContinuation { decoder = $0 } }
        )
        let tags = TagManager()
        let (app, sheets, mount, window, wallet) = makeHost(scanPaymentOperations: operations, tags: tags)
        tags.addTagToSelection("previous payment")
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        SettingsViewModel.shared.storeQuickpaySettings(enabled: false)
        mount.isSendMounted = !duringStartup
        if originalRoute == .lnurlPayConfirm {
            app.lnurlPayData = makeLnurlData()
            app.selectedWalletToPayFrom = .lightning
        }
        wallet.sendAmountSats = 123
        sheets.showSheet(.send, data: SendConfig(view: originalRoute))
        let previousID = try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)
        let previousFlow = try XCTUnwrap(sheets.sendSheetItem?.state)
        if duringStartup {
            XCTAssertFalse(previousFlow.didStartSetup)
        } else {
            await eventually("the open Send owns its state") {
                previousFlow.didStartSetup && previousFlow.ownedSendStateGeneration == app.sendStateGeneration
            }
        }
        let previousGeneration = app.sendStateGeneration

        let scanner = ScannerManager {}
        scanner.configure(app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                          settings: SettingsViewModel.shared, sheets: sheets)
        let scan = Task { await scanner.handleScan("lnurl1externalhandoff", context: .main) }
        await eventually("the external decode starts") { decoder != nil }
        let pendingDecode = try XCTUnwrap(decoder)
        let scanGeneration = app.sendStateGeneration
        XCTAssertNotEqual(scanGeneration, previousGeneration)
        mount.isSendMounted = true
        await eventually("the original Send runs setup") { previousFlow.didStartSetup }
        XCTAssertNil(wallet.sendAmountSats, "The original Send must initialize its wallet UI while the external decode is pending")
        XCTAssertTrue(tags.selectedTags.isEmpty, "Old tags must not carry over to the next payment")
        XCTAssertEqual(app.sendStateGeneration, scanGeneration, "Late setup must preserve the in-flight scan")
        XCTAssertNotEqual(previousFlow.ownedSendStateGeneration, scanGeneration)
        pendingDecode.resume(returning: .lnurlPay(data: makeLnurlData()))
        await scan.value

        await eventually("the replacement presents its LNURL confirmation") {
            sheets.sendSheetItem?.initialRoute == .lnurlPayConfirm && sheets.sendSheetItem?.state.didStartSetup == true
        }
        XCTAssertNotEqual(sheets.activeSheetConfiguration?.presentationID, previousID)
        XCTAssertEqual(sheets.sendSheetItem?.initialRoute, .lnurlPayConfirm)
        XCTAssertEqual(app.lnurlPayData?.minSendable, 222_222, "Retiring Send must preserve the external target")
        sheets.hideSheet(reason: "Close external replacement")
        XCTAssertNil(app.lnurlPayData, "The replacement must clean up its own state")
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

    func testAManualContinueRoutesOnlyForTheRecipientStillTyped() {
        func owns(_ recipient: String) -> Bool {
            SendEnterManuallyView.continueOwnsVisit(
                isShowing: true, pathAtContinue: [.manual], path: [.manual], continuedRecipient: "alice@example.com", recipient: recipient
            )
        }
        XCTAssertTrue(owns("alice@example.com"))
        XCTAssertFalse(owns("bcrt1qrequest"), "Replaced while its lookup runs")
        XCTAssertFalse(owns("alice@example.co"), "Still being typed")
    }

    func testAManualContinueRunsOnceAtATimeForARecipient() async {
        let visit = SendEnterManuallyView.Visit()
        var runs: [String] = []

        await visit.continueOnce("alice@example.com") {
            runs.append("first tap")
            await visit.continueOnce("alice@example.com") { runs.append("second tap") }
            await visit.continueOnce("bob@example.com") { runs.append("another recipient") }
        }
        await visit.continueOnce("alice@example.com") { runs.append("once it ended") }

        XCTAssertEqual(runs, ["first tap", "another recipient", "once it ended"])
    }

    func testAManualContinueRunsAgainOnceAnotherRecipientContinued() async {
        let visit = SendEnterManuallyView.Visit()
        var runs: [String] = []
        let loading = Gate()
        let first = Task {
            await visit.continueOnce("alice@example.com") {
                runs.append("alice")
                await loading.wait()
            }
        }
        await eventually { loading.isWaitedOn }

        await visit.continueOnce("bob@example.com") {
            runs.append("bob")
            await visit.continueOnce("alice@example.com") {
                runs.append("alice again")
                loading.open()
                await first.value
                await visit.continueOnce("alice@example.com") { runs.append("second tap") }
            }
        }
        loading.open()
        await first.value

        XCTAssertEqual(runs, ["alice", "bob", "alice again"])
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

    /// Read by the camera or typed, and found paid then or as the device is about to sign.
    func testACodeAHardwareWalletDoesntPayIsExplainedAndNothingOfItStaysInSend() async throws {
        typealias Alert = (title: String, text: String)
        let paid: Alert = ("Already Paid", "This invoice has already been paid via Lightning.")
        let pending: Alert = (
            "Payment Pending", "A Lightning payment for this invoice is still pending. Paying again could result in a double payment."
        )
        let cases: [(earlier: EarlierLightningPayment, isTyped: Bool, isSigning: Bool, says: Alert)] = [
            (.paid, false, false, paid), (.pending, true, false, pending), (.paid, true, true, paid), (.pending, false, true, pending),
        ]
        for (earlier, isTyped, isSigning, says) in cases {
            let name = "\(earlier), typed: \(isTyped), signing: \(isSigning)"
            var answer: EarlierLightningPayment = isSigning ? .unsent : earlier
            let send = try await openHardwareSend(name) { answer }
            let (app, wallet, flow) = (send.app, send.wallet, send.flow)
            defer { close(send.sheets, send.window) }
            let entry: [SendRoute] = isTyped ? [.manual] : []
            flow.navigationPath = entry
            app.manualEntryInput = isTyped ? Self.hardwareCode : ""

            try await send.scan(Self.hardwareCode)
            if isSigning {
                XCTAssertNil(app.hardwareCodeRefusal, name)
                let reviewed = try send.openSign()
                try await Task.sleep(for: .seconds(1))
                answer = earlier
                await assertThrowsAsync { try await send.check(reviewed) }
            }

            await eventually("\(name): the alert") { send.alert != nil }
            let shown = try XCTUnwrap(send.alert, name)
            XCTAssertEqual(shown.title, says.title, name)
            XCTAssertEqual(shown.message, says.text, name)
            XCTAssertEqual(shown.actions.map(\.title), [t("common__ok")], name)

            let refusal = app.hardwareCodeRefusal
            let scanner = ScannerManager {}
            scanner.configure(
                app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()), settings: SettingsViewModel.shared,
                sheets: send.sheets
            )
            await scanner.handleSendScan(Self.hardwareCode, scope: .onchainPayments) { XCTAssertNil($0, "\(name): behind the alert") }
            XCTAssertEqual(app.hardwareCodeRefusal, refusal, "\(name): a code read behind the alert is dropped")

            try press(t("common__ok"), in: shown)
            await eventually("\(name): OK is taken") { app.hardwareCodeRefusal == nil }
            XCTAssertEqual(shown.title, says.title, "\(name): while the alert closes")
            XCTAssertEqual(shown.message, says.text, "\(name): while the alert closes")

            XCTAssertEqual(flow.navigationPath, entry, name)
            XCTAssertFalse(app.hasSendPaymentTarget, name)
            XCTAssertNil(app.hardwareCodeInvoice, name)
            XCTAssertEqual(app.manualEntryInput, "", name)
            XCTAssertNil(wallet.sendAmountSats, name)
            XCTAssertEqual(wallet.selectedSpeed, .normal, name)
            await eventually("\(name): the rate of that speed") { wallet.selectedFeeRateSatsPerVByte == HardwareSend.normalRate }
            XCTAssertEqual(send.tags.selectedTagsArray, [], name)
            XCTAssertEqual(flow.hwSend?.walletId, send.walletId, "\(name): the next code is for the same wallet")
            XCTAssertNotNil(send.sheets.sendSheetItem, name)
        }
    }

    /// As one for a passphrase or a photo, which iOS doesn't open an alert over.
    func testARefusedHardwareCodeIsExplainedOnceAnotherSheetHasClosed() async throws {
        let send = try await openHardwareSend { .paid }
        defer { close(send.sheets, send.window) }
        let sheet = try XCTUnwrap(send.window.rootViewController?.presentedViewController)
        let other = UIViewController()
        sheet.present(other, animated: false)
        await eventually("the other sheet") { other.view.window != nil }

        try await send.scan(Self.hardwareCode)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(send.app.hardwareCodeRefusal)
        XCTAssertNil(send.alert)
        XCTAssertNil(other.presentedViewController)

        other.dismiss(animated: true)
        await eventually("the alert") { send.alert != nil }
        XCTAssertEqual(send.alert?.title, "Already Paid")
    }

    /// A link takes over what the app sends as it is read, and one that can't be read leaves Send open.
    func testARefusalWhileSigningIsExplainedAndLeavesTheLinkReadMeanwhile() async throws {
        let link = OnChainInvoice(address: "bcrt1qlink", amountSatoshis: 7, label: nil, message: nil, params: nil)
        for isReadable in [false, true] {
            let name = "readable: \(isReadable)"
            var answer = EarlierLightningPayment.unsent
            let send = try await openHardwareSend(name) { answer }
            let app = send.app
            defer { close(send.sheets, send.window) }
            try await send.scan(Self.hardwareCode)
            let reviewed = try send.openSign()
            try await Task.sleep(for: .seconds(1))
            await assertThrowsAsync { try await app.handleScannedData("unreadable") }
            app.scannedOnchainInvoice = isReadable ? link : nil

            answer = .paid
            await assertThrowsAsync { try await send.check(reviewed) }
            await eventually("\(name): the alert") { send.alert != nil }
            try press(t("common__ok"), in: XCTUnwrap(send.alert, name))
            await eventually("\(name): OK is taken") { app.hardwareCodeRefusal == nil }

            XCTAssertEqual(app.scannedOnchainInvoice?.address, isReadable ? link.address : nil, name)
            XCTAssertEqual(send.flow.navigationPath, [], name)
            XCTAssertNil(send.wallet.sendAmountSats, name)
            XCTAssertEqual(send.tags.selectedTagsArray, [], name)
            XCTAssertEqual(send.wallet.selectedSpeed, .normal, name)
            await eventually("\(name): the rate of that speed") { send.wallet.selectedFeeRateSatsPerVByte == HardwareSend.normalRate }
            answer = .unsent
            try await send.scan(Self.hardwareCode)
            XCTAssertNotNil(app.hardwareCodeInvoice, "\(name): the next code is read")
        }
    }

    func testARefusalEndsWithItsSendAndDoesntShowInTheNextOne() async throws {
        let send = try await openHardwareSend { .paid }
        let (app, sheets) = (send.app, send.sheets)
        defer { close(sheets, send.window) }
        try await send.scan(Self.hardwareCode)
        await eventually("the alert") { send.alert != nil }

        // As a link does, which first takes over what the app sends and then opens its own Send
        app.resetSendState()
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qlink", amountSatoshis: 7, label: nil, message: nil, params: nil)
        XCTAssertNotNil(app.hardwareCodeRefusal, "The link leaves it to its Send")
        sheets.showSheet(.send, data: SendConfig(view: .amount))
        await eventually("the link's Send") { sheets.sendSheetItem.map { $0.state !== send.flow } == true }
        await eventually("the refusal is over") { app.hardwareCodeRefusal == nil }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertNil(send.alert)
        XCTAssertEqual(app.scannedOnchainInvoice?.address, "bcrt1qlink")
    }

    private static let hardwareCode = "bitcoin:bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3?lightning=\(PosNfcFixtures.squareInvoice)"

    /// The open Send of a hardware wallet.
    private struct HardwareSend {
        static let normalRate: UInt32 = 2

        let app: AppViewModel
        let sheets: SheetViewModel
        let window: UIWindow
        let wallet: WalletViewModel
        let tags: TagManager
        let walletId: String
        let flow: SendPresentationState
        let presentationID: UUID

        /// The alert in front, if any.
        @MainActor var alert: UIAlertController? {
            var front = window.rootViewController
            while let presented = front?.presentedViewController {
                front = presented
            }
            return front as? UIAlertController
        }

        @MainActor
        func scan(_ code: String) async throws {
            try await app.handleScannedData(code, scope: .onchainPayments, sendPresentationID: presentationID)
        }

        /// As the swipe on Confirm does, with an amount, a tag and a fee picked for the code.
        @MainActor
        func openSign() throws -> HwSendSignView.ReviewedSend {
            wallet.sendAmountSats = 1500
            wallet.selectedSpeed = .fast
            wallet.selectedFeeRateSatsPerVByte = 77
            tags.addTagToSelection("coffee")
            let send = try XCTUnwrap(HwSendSignView.ReviewedSend(app: app, wallet: wallet, tags: tags.selectedTagsArray))
            flow.navigationPath.append(.hardwareSign(send))
            return send
        }

        /// The look before the device signs.
        @MainActor
        func check(_ send: HwSendSignView.ReviewedSend) async throws {
            try await app.checkHardwareCode(send.codeInvoice, in: presentationID) {
                sheets.activeSheetConfiguration?.presentationID == presentationID
            }
        }
    }

    private func openHardwareSend(
        _ name: String = "", feeRatesAfter rates: Gate? = nil, earlier: @escaping () -> EarlierLightningPayment
    ) async throws -> HardwareSend {
        var operations = NodeStub().operations()
        operations.decodeInvoice = { text in
            guard text != "unreadable" else { throw BitkitCore.DecodingError.InvalidFormat }
            guard text.hasPrefix("bitcoin:") else { return Self.invoice(sats: 1500) }
            return .onChain(invoice: OnChainInvoice(
                address: "bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3", amountSatoshis: 1500, label: nil, message: nil,
                params: ["lightning": PosNfcFixtures.squareInvoice]
            ))
        }
        operations.earlierPayment = { _, _ in earlier() }
        let (hardware, tags) = try (fundedHardware(sats: 50000), TagManager())
        let rates = rates ?? Gate()
        rates.open()
        let (app, sheets, _, window, wallet) = makeHost(
            scanPaymentOperations: operations, hardware: hardware, tags: tags, feeRatesAfter: rates
        )
        FeeEstimatesManager().devOverrideFeeEstimates = false
        SettingsViewModel.shared.defaultTransactionSpeed = .normal
        // Alerts and navigation transitions need a scene-backed window.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let walletId = try XCTUnwrap(hardware.wallets.first?.id)
        sheets.showSheet(.send, data: SendConfig(hardwareWalletId: walletId))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        let presentationID = try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)
        await eventually("\(name): Send is set up") { flow.didStartSetup }
        try await Task.sleep(for: .seconds(1))
        return HardwareSend(
            app: app, sheets: sheets, window: window, wallet: wallet, tags: tags, walletId: walletId, flow: flow, presentationID: presentationID
        )
    }

    /// A link can replace the app's send before the screen is there, and while it is.
    func testTheHardwareSignScreenKeepsTheSendApprovedOnConfirm() async throws {
        let hardware = try fundedHardware(sats: 50000)
        let (app, sheets, _, window, wallet) = makeHost(hardware: hardware)
        defer { close(sheets, window) }
        // Navigation transitions need a scene-backed window.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        func open(_ address: String, sats: UInt64) {
            app.scannedOnchainInvoice = OnChainInvoice(address: address, amountSatoshis: sats, label: nil, message: nil, params: nil)
            wallet.sendAmountSats = sats
        }
        func shownText() -> String {
            ((try? renderedText(window)) ?? "").replacingOccurrences(of: " ", with: "")
        }
        sheets.showSheet(.send, data: SendConfig(view: .confirm, hardwareWalletId: hardware.wallets.first?.id))
        try await Task.sleep(for: .seconds(1))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        open("bcrt1qreviewed", sats: 42000)

        flow.navigationPath = try [.hardwareSign(XCTUnwrap(.init(app: app, wallet: wallet, tags: [])))]
        open("bcrt1qlink", sats: 7)

        var text = ""
        let title = t("hardware__send_sign_title").lowercased().replacingOccurrences(of: " ", with: "")
        await eventually("the sign screen opens", pollEvery: .milliseconds(200)) {
            text = shownText()
            return text.contains(title)
        }
        XCTAssertTrue(text.contains("reviewed"), text)
        XCTAssertTrue(text.contains("42000"), text)

        open("bcrt1qother", sats: 8)
        try await Task.sleep(for: .milliseconds(200))

        text = shownText()
        XCTAssertTrue(text.contains("reviewed"), text)
        XCTAssertTrue(text.contains("42000"), text)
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

    /// Priced in another currency, a request often asks for a fraction of a sat, and an LNURL takes that to the millisat.
    func testARequestForAFractionOfASatGoesByTheExactLimitsOfItsLnurl() async throws {
        let spark = SparkStub()
        defer { withExtendedLifetime(spark) {} }
        connect(spark)
        let context = requestContext(
            price: Amount(asset: PaykitBitcoin.asset, value: "0.000005005"), on: [(PaykitBitcoin.lightningLnurl, "lnurl")]
        )
        let tooHigh = t("wallet__lnurl_pay__error_max__description")
        let tooLow = t("wallet__lnurl_pay__error_min__description", variables: ["amount": "502"])
        let limits: [(least: UInt64, most: UInt64, toast: String?, text: String?)] = [
            (1000, 500_499, "LnurlPayAmountTooHighToast", tooHigh), (1000, 500_500, nil, nil),
            (501_001, 900_000, "LnurlPayAmountTooLowToast", tooLow), (500_500, 900_000, nil, nil),
            // Its minimum reads as the 501 sats asked for.
            (500_501, 900_000, "LnurlPayAmountTooLowToast", nil),
        ]
        for (least, most, toast, text) in limits {
            let node = NodeStub()
            node.lnurlLimits = (least, most)
            node.isRunning = true
            let (app, sheets, _, window, _) = makeHost(scanPaymentOperations: node.operations(spark: spark))
            defer { close(sheets, window) }
            func assertSaid(_ when: String) {
                let shown = ToastWindowManager.shared.currentToast
                XCTAssertEqual(shown?.accessibilityIdentifier, toast, "\(least) to \(most), \(when)")
                XCTAssertEqual(shown?.description, text, "\(least) to \(most), \(when)")
                ToastWindowManager.shared.hideToast()
            }
            let name = "\(least) to \(most)"
            XCTAssertTrue(app.claimContactPaymentContext(context), name)
            try await app.handleScannedData("lnurl", claimedContactPaymentContext: context)
            assertSaid("opened")
            XCTAssertEqual(app.didRejectScannedPayment, toast != nil, name)
            XCTAssertEqual(app.lnurlPayData == nil, toast != nil, name)

            // Send checks what it pays once more.
            app.contactPaymentContext = context
            app.lnurlPayData = LnurlPayData(
                uri: "lnurl", callback: "https://example.com/callback", minSendable: least, maxSendable: most, metadataStr: "[]",
                commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
            )
            app.selectedWalletToPayFrom = .lightning
            sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
            let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
            try await waitUntil { flow.hasValidatedAfterSync || sheets.activeSheetConfiguration == nil }
            XCTAssertEqual(sheets.activeSheetConfiguration?.id, toast == nil ? .send : nil, name)
            XCTAssertTrue(toast != nil || flow.hasValidatedAfterSync, name)
            assertSaid("reviewed")
        }

        // Its limits can have changed when it is read again with the node.
        let node = NodeStub()
        let (app, sheets, _, window, wallet) = makeHost(scanPaymentOperations: node.operations(spark: spark))
        defer { close(sheets, window) }
        _ = try await openHeldPayment(context, route: .lnurlPayConfirm, app: app, sheets: sheets, wallet: wallet)
        node.lnurlLimits = (1000, 500_499)
        node.start(wallet)
        try await waitUntil { sheets.activeSheetConfiguration == nil }
        XCTAssertNil(sheets.activeSheetConfiguration)
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "LnurlPayAmountTooHighToast")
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

    func testAnLnurlScannedWhileTheNodeIsOffIsCheckedOnceItRuns() async throws {
        for canPay in [true, false] {
            let node = NodeStub()
            let spark = SparkStub()
            spark.isReady = false
            let (app, sheets, _, window, wallet) = makeHost(scanPaymentOperations: node.operations(spark: spark))
            defer { close(sheets, window) }
            wallet.nodeLifecycleState = .starting
            try await app.handleScannedData("lnurl")
            XCTAssertNotNil(app.lnurlPayData)
            sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
            let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
            await eventually("Send is set up") { flow.didStartSetup && !flow.isSetupPending }
            XCTAssertFalse(flow.hasValidatedAfterSync)

            spark.isReady = canPay
            node.start(wallet)

            await eventually("Send checks the LNURL") { flow.hasValidatedAfterSync }
            XCTAssertEqual(sheets.activeSheetConfiguration?.id, canPay ? .send : nil)
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, canPay ? nil : "LnurlPayNoCapacityToast")
        }
    }

    func testAnLnurlOpensWhenTheNodeRunsAndALargerChannelStillConnects() async throws {
        let node = NodeStub()
        let (app, sheets, _, window, wallet) = makeHost(scanPaymentOperations: ScanPaymentOperations(
            state: {
                ScanPaymentState(
                    isNodeRunning: node.isRunning, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 5100, hasChannels: true,
                    hasUsableChannels: node.isRunning, channelOutboundSats: 5100
                )
            },
            canSendLightning: { _ in false },
            decodeInvoice: node.operations().decodeInvoice
        ))
        defer { close(sheets, window) }
        wallet.nodeLifecycleState = .starting
        try await app.handleScannedData("lnurl")
        XCTAssertTrue(app.lnurlPayAwaitsChannels)
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        await eventually("Send is set up") { flow.didStartSetup && !flow.isSetupPending }

        node.start(wallet)

        await eventually("Send doesn't wait for it") { flow.hasValidatedAfterSync }
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
        XCTAssertFalse(app.lnurlPayAwaitsChannels)
    }

    /// Savings can't be read while the node is off, which is no reason to pay from the hardware wallet.
    func testARequestOpenedWhileTheNodeIsOffWaitsForItAndIsThenReadAgain() async throws {
        let node = NodeStub()
        let (app, sheets, _, window, wallet) = try makeHost(scanPaymentOperations: node.operations(), hardware: fundedHardware(sats: 50000))
        defer { close(sheets, window) }
        let flow = try await openHeldPayment(requestContext(sats: 1500), app: app, sheets: sheets, wallet: wallet)

        XCTAssertNotEqual(flow.hwSend?.isActive, true, "The payer's hardware wallet was picked while Savings can't be read")
        XCTAssertFalse(flow.hasValidatedAfterSync)
        XCTAssertEqual(node.reads, 1)

        await waitForReread(node, flow: flow) { node.start(wallet) }

        XCTAssertEqual(node.reads, 2, "What can pay it is read again with the node")
        XCTAssertFalse(app.contactPaymentAwaitsNode)
        XCTAssertEqual(flow.hwSend?.isActive, true, "The hardware wallet pays what Savings can't")
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
    }

    /// The node can start as the sheet opens, so the sheet's own setup still runs when the request is read again.
    func testARequestReadAgainCantBePaidBeforeItsHardwareWalletIsPicked() async throws {
        let node = NodeStub()
        let composing = Gate()
        let (app, sheets, _, window, wallet) = try makeHost(
            scanPaymentOperations: node.operations(), hardware: fundedHardware(sats: 50000, whileComposing: { await composing.wait() })
        )
        defer { close(sheets, window) }
        try await openWithoutNode(requestContext(sats: 1500), app: app, sheets: sheets, wallet: wallet) {
            node.isRunning = true
            wallet.nodeLifecycleState = .running
        }
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)

        XCTAssertEqual(node.reads, 2)
        XCTAssertNotEqual(flow.hwSend?.isActive, true)
        XCTAssertTrue(flow.isSetupPending || flow.isReadingHeldPayment, "It could be paid from Savings before the hardware wallet was picked")

        composing.open()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(flow.hwSend?.isActive, true)
        XCTAssertFalse(flow.isSetupPending || flow.isReadingHeldPayment)
    }

    func testNothingIsPickedForARequestWhoseNodeStopsWhileItIsReadAgain() async throws {
        let node = NodeStub()
        let (app, sheets, prompt, window, wallet) = try makeHost(scanPaymentOperations: node.operations(), hardware: fundedHardware(sats: 50000))
        defer { close(sheets, window) }
        let flow = try await openHeldPayment(requestContext(sats: 1500), app: app, sheets: sheets, wallet: wallet)
        let stopped = expectation(description: "Send observes the stop before the node restarts")
        prompt.onNodeChange = { state in
            if state == .stopped {
                stopped.fulfill()
            }
        }
        node.whileReading = {
            node.isRunning = false
            wallet.nodeLifecycleState = .stopped
        }
        await waitForReread(node, flow: flow) { node.start(wallet) }
        await fulfillment(of: [stopped], timeout: 5)

        XCTAssertEqual(node.reads, 2)
        XCTAssertTrue(app.contactPaymentAwaitsNode)
        XCTAssertNotEqual(flow.hwSend?.isActive, true, "The payer's hardware wallet was picked while Savings can't be read")

        node.whileReading = nil
        await waitForReread(node, flow: flow) { node.start(wallet) }

        XCTAssertEqual(node.reads, 3)
        XCTAssertEqual(flow.hwSend?.isActive, true)
    }

    /// The server of the fee rates may not answer until its time limit, and Spending needs none of them.
    func testARequestPaidFromSpendingDoesntWaitForTheFeeRates() async throws {
        let rates = Gate()
        let spark = SparkStub()
        let (app, sheets, _, window, wallet) = makeHost(feeRatesAfter: rates)
        defer {
            rates.open()
            close(sheets, window)
            // The service holds it weakly
            withExtendedLifetime(spark) {}
        }
        connect(spark)
        app.scannedLightningInvoice = Self.lightningInvoice(sats: 1500)
        app.selectedWalletToPayFrom = .lightning
        let flow = try await openRequest(on: [(PaykitBitcoin.lightningBolt11, "invoice")], app: app, sheets: sheets)

        try await waitUntil { !flow.isSetupPending }
        XCTAssertFalse(flow.isSetupPending, "The swipe waited for the fee rates")
        XCTAssertTrue(flow.hasValidatedAfterSync)
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)

        rates.open()
        try await waitUntil { wallet.selectedFeeRateSatsPerVByte != nil }
        XCTAssertNotNil(wallet.selectedFeeRateSatsPerVByte, "Savings can still be picked")
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
    }

    func testFeeRatesThatComeLateDontReachTheSendThatReplacedTheirs() async throws {
        let rates = Gate()
        let spark = SparkStub()
        let (app, sheets, _, window, wallet) = makeHost(feeRatesAfter: rates)
        defer {
            rates.open()
            close(sheets, window)
            // The service holds it weakly
            withExtendedLifetime(spark) {}
        }
        connect(spark)
        app.scannedLightningInvoice = Self.lightningInvoice(sats: 1500)
        app.selectedWalletToPayFrom = .lightning
        let flow = try await openRequest(on: [(PaykitBitcoin.lightningBolt11, "invoice")], app: app, sheets: sheets)
        try await waitUntil { !flow.isSetupPending }
        let load = try XCTUnwrap(flow.setupFeeRateTask)

        app.resetSendState(ownerID: UUID())
        rates.open()
        await load.value

        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
    }

    /// A payment by hand clears the rate, and one left before its own lookup ends marks no failure, so Confirm of the next
    /// recipient has to ask.
    func testConfirmOfASavingsPaymentWithoutAFeeRateAsksForIt() async throws {
        let rates = Gate()
        rates.open()
        let (app, sheets, _, window, wallet) = makeHost(feeRatesAfter: rates)
        FeeEstimatesManager().devOverrideFeeEstimates = false
        // Navigation transitions need a scene-backed window.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        defer { close(sheets, window) }
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        try await waitUntil { flow.setupTask != nil && !flow.isSetupPending }

        wallet.resetSendState(speed: .normal)
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .onchain
        wallet.sendAmountSats = 1500
        flow.navigationPath = [.confirm]

        try await waitUntil { wallet.selectedFeeRateSatsPerVByte != nil }
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 2)
    }

    func testASpeedLeftOnAFeePageBeforeItsRateCameIsNotTaken() async throws {
        let rates = Gate()
        rates.open()
        let (app, sheets, _, window, wallet) = makeHost(feeRatesAfter: rates)
        FeeEstimatesManager().devOverrideFeeEstimates = false
        // Without a first sync the sync overlay covers Confirm
        wallet.hasSyncedOnchainSinceStart = true
        // Navigation transitions need a scene-backed window.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        defer { close(sheets, window) }
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        try await waitUntil { flow.setupTask != nil && !flow.isSetupPending }

        wallet.resetSendState(speed: .normal)
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .onchain
        wallet.sendAmountSats = 1500
        flow.navigationPath = [.confirm]
        try await waitUntil { wallet.selectedFeeRateSatsPerVByte != nil }
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 2)
        flow.navigationPath = [.confirm, .feeRate]
        try await Task.sleep(for: .milliseconds(500))
        // What a tap on a speed does before its rate comes
        let choice = wallet.beginFeeRateChoice(.fast)

        flow.navigationPath = [.confirm]

        try await waitUntil { wallet.selectedSpeed == .normal }
        XCTAssertEqual(wallet.selectedSpeed, .normal)
        XCTAssertFalse(wallet.isCurrentFeeRateChoice(choice, speed: .fast))
    }

    func testOpeningTheCustomFeeBeforeAPickedRateCameTakesThePickBack() async throws {
        let rates = Gate()
        rates.open()
        let (app, sheets, _, window, wallet) = makeHost(feeRatesAfter: rates)
        FeeEstimatesManager().devOverrideFeeEstimates = false
        // Without a first sync the sync overlay covers Confirm
        wallet.hasSyncedOnchainSinceStart = true
        // Navigation transitions need a scene-backed window.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        defer { close(sheets, window) }
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        try await waitUntil { flow.setupTask != nil && !flow.isSetupPending }

        wallet.resetSendState(speed: .normal)
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .onchain
        wallet.sendAmountSats = 1500
        flow.navigationPath = [.confirm]
        try await waitUntil { wallet.selectedFeeRateSatsPerVByte != nil }
        flow.navigationPath = [.confirm, .feeRate]
        try await Task.sleep(for: .milliseconds(500))
        // What a tap on a speed does before its rate comes
        let choice = wallet.beginFeeRateChoice(.fast)

        flow.navigationPath = [.confirm, .feeRate, .feeCustom]

        try await waitUntil { wallet.selectedSpeed == .normal }
        XCTAssertEqual(wallet.selectedSpeed, .normal)
        XCTAssertFalse(wallet.isCurrentFeeRateChoice(choice, speed: .fast))
    }

    func testBackFromManualEntryLeavesAConfirmWithoutAPayment() async throws {
        let lnurl = LnurlPayData(
            uri: "lnurl1xyz", callback: "https://example.com/callback", minSendable: 1000, maxSendable: 9_000_000, metadataStr: "[]",
            commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        // Nothing was read yet, or an LNURL was
        for read in [nil, lnurl] {
            let rates = Gate()
            rates.open()
            let (app, sheets, _, window, wallet) = makeHost(feeRatesAfter: rates)
            FeeEstimatesManager().devOverrideFeeEstimates = false
            wallet.hasSyncedOnchainSinceStart = true
            // Navigation transitions need a scene-backed window.
            window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            defer { close(sheets, window) }
            sheets.showSheet(.send, data: SendConfig(view: .options))
            let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
            try await waitUntil { flow.setupTask != nil && !flow.isSetupPending }

            wallet.resetSendState(speed: .normal)
            app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
            app.selectedWalletToPayFrom = .onchain
            wallet.sendAmountSats = 1500
            flow.navigationPath = [.confirm, .manual]
            try await Task.sleep(for: .milliseconds(500))
            // What Continue does to the payment before it has read the new recipient
            app.resetSendState()
            app.lnurlPayData = read
            // As after a node start or Savings sync during that read, whose check stops where there is no payment
            flow.missedValidationOnRecipientStep = read == nil

            flow.navigationPath = [.confirm]

            try await waitUntil { flow.navigationPath.isEmpty }
            XCTAssertEqual(flow.navigationPath, [])
            XCTAssertEqual(flow.rootRoute, .options)
        }
    }

    func testOnlyAConfirmThatLostItsPaymentIsLeftAfterManualEntry() {
        func leaves(root: SendRoute = .confirm, from: [SendRoute] = [.manual], to: [SendRoute] = [], hasTarget: Bool = false) -> Bool {
            SendSheet.returnsToEmptiedConfirm(root: root, oldPath: from, newPath: to, hasPaymentTarget: hasTarget)
        }
        XCTAssertTrue(leaves())
        XCTAssertTrue(leaves(root: .options, from: [.confirm, .manual], to: [.confirm]))
        XCTAssertFalse(leaves(hasTarget: true))
        XCTAssertFalse(leaves(root: .options), "Back to the ways to enter a recipient")
        XCTAssertFalse(leaves(from: [.feeRate]))
        XCTAssertFalse(leaves(from: [], to: [.manual]))
    }

    func testARateThatCouldNotBeLoadedIsAskedForAgainUnlessAPaymentIsSigned() {
        func offers(_ walletType: WalletType = .onchain, signed: Bool = false, rate: UInt32? = nil, failed: Bool = true) -> Bool {
            SendConfirmationView.offersFeeRateRetry(walletType: walletType, hasSignedPayment: signed, feeRate: rate, loadFailed: failed)
        }
        XCTAssertTrue(offers())
        XCTAssertFalse(offers(.lightning))
        XCTAssertFalse(offers(signed: true))
        XCTAssertFalse(offers(rate: 2))
        XCTAssertFalse(offers(failed: false))
    }

    /// Dropping a pick puts the speed back while Confirm may be loading the rate of the picked one.
    func testConfirmAsksAgainWhenTheSpeedItNamesChangesWhileItsRateLoads() async throws {
        let rates = Gate()
        // The sheet's setup loads a rate of its own, which has to be through before Confirm's can be told apart
        rates.open()
        let (app, sheets, _, window, wallet) = makeHost(feeRatesAfter: rates)
        FeeEstimatesManager().devOverrideFeeEstimates = false
        // Without a first sync the sync overlay covers Confirm
        wallet.hasSyncedOnchainSinceStart = true
        // Navigation transitions need a scene-backed window.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        defer {
            rates.open()
            close(sheets, window)
        }
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        try await waitUntil { flow.setupTask != nil && !flow.isSetupPending }
        XCTAssertFalse(flow.isSetupPending)

        wallet.resetSendState(speed: .normal)
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .onchain
        wallet.sendAmountSats = 1500
        rates.close()
        flow.navigationPath = [.confirm]
        try await waitUntil { rates.isWaitedOn }
        XCTAssertTrue(rates.isWaitedOn, "Confirm asks for the missing rate")

        wallet.selectedSpeed = .slow
        try await Task.sleep(for: .milliseconds(100))
        rates.open()

        try await waitUntil { wallet.selectedFeeRateSatsPerVByte != nil }
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 1)
    }

    /// A hardware wallet's Confirm asks for no rate as it opens. Fee and Speed, left before the rate of a pick came, and
    /// Savings, on-chain like the hardware wallet, each have to load it.
    func testAMissingFeeRateLoadsOnceAHardwareWalletsPickIsDroppedOrSavingsPays() async throws {
        let rates = Gate()
        rates.open()
        let (app, sheets, _, window, wallet) = try makeHost(hardware: fundedHardware(sats: 50000), feeRatesAfter: rates)
        FeeEstimatesManager().devOverrideFeeEstimates = false
        // Navigation transitions need a scene-backed window.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        defer { close(sheets, window) }
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        try await waitUntil { flow.setupTask != nil && !flow.isSetupPending }
        let hwSend = try XCTUnwrap(flow.hwSend)

        wallet.resetSendState(speed: .normal)
        let hardwareWalletId = try HwWalletId.derive(xpubs: ["nativeSegwit": "zpubSend"])
        hwSend.selectWallet(hardwareWalletId, initialAvailableSats: 49000, showsLoading: true)
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .onchain
        wallet.sendAmountSats = 1500
        flow.navigationPath = [.confirm]
        // Confirm's review ends the loading, so it has opened with the hardware wallet
        try await waitUntil { !hwSend.isFundingSourceLoading }
        XCTAssertFalse(hwSend.isFundingSourceLoading)
        XCTAssertEqual(hwSend.walletId, hardwareWalletId)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte, "The hardware wallet's Confirm loads no rate of its own")

        flow.navigationPath = [.confirm, .feeRate]
        try await Task.sleep(for: .milliseconds(500))
        // What a tap on a speed does before its rate comes
        _ = wallet.beginFeeRateChoice(.fast)
        flow.navigationPath = [.confirm]
        try await waitUntil { hwSend.previewFeeSats > 0 }
        XCTAssertEqual(wallet.selectedSpeed, .normal)
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 2)
        XCTAssertEqual(hwSend.previewFeeSats, 141, "The hardware wallet's review can be confirmed")

        wallet.selectedFeeRateSatsPerVByte = nil
        hwSend.selectWallet(nil)

        try await waitUntil { wallet.selectedFeeRateSatsPerVByte != nil }
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 2)
    }

    /// The scan ends the load Amount started for the code before.
    func testACodeScannedWhileTheRateOfAHardwareWalletPickedOnAmountLoadsCanBePaid() async throws {
        let rates = Gate()
        let send = try await openHardwareSend(feeRatesAfter: rates) { .unsent }
        let (app, wallet, flow) = (send.app, send.wallet, send.flow)
        defer {
            rates.open()
            close(send.sheets, send.window)
        }
        // What Amount does as the hardware wallet is picked for a payment from Spending
        app.selectedWalletToPayFrom = .lightning
        wallet.selectedSpeed = .instant
        rates.close()
        SendAmountView.selectWallet(of: .hardware(walletId: send.walletId), app: app, wallet: wallet)
        await eventually("the rate loads") { rates.isWaitedOn }

        try await send.scan(Self.hardwareCode)
        wallet.prepareFixedAmountOnchainSend(amountSats: 1500)
        flow.navigationPath = [.confirm]
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
        rates.open()

        await eventually("the review can be confirmed") { flow.hwSend?.previewFeeSats == 141 }
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, HardwareSend.normalRate)
    }

    func testAFeeRateLoadThatOutlivesItsSendFillsAndMarksNothing() async throws {
        for answers in [true, false] {
            let rates = Gate()
            let wallet = makeWallet { _ in
                await rates.wait()
                return answers ? FeeRates(fast: 3, mid: 2, slow: 1) : nil
            }
            var isCurrentSend = true
            wallet.resetSendState(speed: .normal)
            let load = Task { await wallet.loadMissingFeeRate(retryDelay: .milliseconds(1), isCurrentSend: { isCurrentSend }) }
            try await waitUntil { rates.isWaitedOn }

            // The next send starts at the same speed
            isCurrentSend = false
            wallet.resetSendState(speed: .normal)
            rates.open()
            await load.value

            XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
            XCTAssertFalse(wallet.feeRateLoadFailed)
        }
    }

    func testAFeeRateThatEndsAfterAnotherSpeedWasPickedIsDropped() async throws {
        let rates = Gate()
        let wallet = makeWallet { _ in
            await rates.wait()
            return FeeRates(fast: 3, mid: 2, slow: 1)
        }
        wallet.resetSendState(speed: .normal)
        let tryAgain = Task { await wallet.loadMissingFeeRate(isCurrentSend: { true }) }
        try await waitUntil { rates.isWaitedOn }

        _ = wallet.beginFeeRateChoice(.slow)
        rates.open()
        await tryAgain.value

        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte, "The rate of the speed asked for would stand under the one picked")
        XCTAssertFalse(wallet.feeRateLoadFailed)
    }

    func testAMissingFeeRateIsAskedForTwiceBeforeItIsMarkedFailed() async {
        var freshAsks = 0
        let wallet = makeWallet { refresh in
            freshAsks += refresh ? 1 : 0
            return nil
        }
        wallet.resetSendState(speed: .normal)

        await wallet.loadMissingFeeRate(retryDelay: .milliseconds(1), isCurrentSend: { true })

        XCTAssertEqual(freshAsks, 2)
        XCTAssertTrue(wallet.feeRateLoadFailed)
    }

    func testAContinueWhoseRateCannotBeReadHasItLoadedAgain() async {
        let wallet = makeWallet { _ in nil }
        wallet.resetSendState(speed: .normal)
        var loads = 0

        for (isCurrent, expected) in [(false, 0), (true, 1)] {
            await SendEnterManuallyView.loadContinueFeeRate(
                wallet, speed: .normal, isCurrentContinue: { isCurrent }, isSameSend: { true }
            ) { loads += 1 }
            XCTAssertEqual(loads, expected, "An abandoned Continue loads it as it is dropped")
        }
    }

    func testAnAbandonedContinueFillsTheRateOfItsOwnSendOnly() async {
        for isSameSend in [true, false] {
            let wallet = makeWallet { _ in FeeRates(fast: 3, mid: 2, slow: 1) }
            wallet.resetSendState(speed: .normal)

            await SendEnterManuallyView.loadContinueFeeRate(
                wallet, speed: .normal, isCurrentContinue: { false }, isSameSend: { isSameSend }
            ) { XCTFail("Only a Continue that still runs loads it again") }

            XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, isSameSend ? 2 : nil, "Same send: \(isSameSend)")
        }
    }

    func testARequestPaidFromSavingsWaitsForTheFeeRates() async throws {
        let rates = Gate()
        let (app, sheets, _, window, wallet) = try makeHost(hardware: fundedHardware(sats: 50000), feeRatesAfter: rates)
        defer {
            rates.open()
            close(sheets, window)
        }
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .onchain
        let flow = try await openRequest(on: [("btc-regtest-p2wpkh", "bcrt1qrequest")], app: app, sheets: sheets)

        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(flow.isSetupPending)
        XCTAssertNotEqual(flow.hwSend?.isActive, true)

        rates.open()
        try await waitUntil { !flow.isSetupPending }
        XCTAssertFalse(flow.isSetupPending)
        XCTAssertNotNil(wallet.selectedFeeRateSatsPerVByte)
        XCTAssertEqual(flow.hwSend?.isActive, true, "The hardware wallet pays what Savings can't")
    }

    func testFeeRatesThatComeLateLeaveTheSpeedThePayerPicked() async throws {
        let rates = Gate()
        let (app, sheets, _, window, wallet) = try makeHost(hardware: fundedHardware(sats: 50000), feeRatesAfter: rates)
        defer {
            rates.open()
            close(sheets, window)
        }
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .onchain
        let flow = try await openRequest(on: [("btc-regtest-p2wpkh", "bcrt1qrequest")], app: app, sheets: sheets)
        XCTAssertTrue(flow.isSetupPending)

        wallet.selectedSpeed = .custom(satsPerVByte: 7)
        wallet.selectedFeeRateSatsPerVByte = 7
        rates.open()

        try await waitUntil { !flow.isSetupPending }
        XCTAssertFalse(flow.isSetupPending)
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 7)
        XCTAssertEqual(flow.hwSend?.isActive, true, "The request is checked all the same")
    }

    /// The hardware wallet is picked by what it can pay at the fee rate.
    func testARequestThatFallsBackToSavingsWaitsForTheFeeRates() async throws {
        let rates = Gate()
        let (app, sheets, _, window, _) = try makeHost(hardware: fundedHardware(sats: 50000), feeRatesAfter: rates)
        defer {
            rates.open()
            close(sheets, window)
        }
        app.scannedLightningInvoice = Self.lightningInvoice(sats: 1500)
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .lightning
        let flow = try await openRequest(
            on: [(PaykitBitcoin.lightningBolt11, "invoice"), ("btc-regtest-p2wpkh", "bcrt1qrequest")], app: app, sheets: sheets
        )

        try await waitUntil { !flow.isSetupPending }
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
        XCTAssertTrue(flow.isFallbackFundingPending, "It could be paid from Savings before the hardware wallet was picked")
        XCTAssertNotEqual(flow.hwSend?.isActive, true)

        rates.open()
        try await waitUntil { flow.hwSend?.isActive == true && !flow.isFallbackFundingPending }
        XCTAssertFalse(flow.isFallbackFundingPending)
        XCTAssertEqual(flow.hwSend?.isActive, true)
    }

    /// The node runs after the review opened, and Spending turns out not to cover the code, which a hardware wallet would.
    func testACodeSpendingCantPayGoesToSavingsOnlyIfItsInvoiceWasNeverSent() async throws {
        let cases: [(route: SendRoute, wasSent: Bool?, isExpired: Bool)] = [
            (.confirm, true, false), (.quickpay, true, false), (.confirm, nil, false), (.quickpay, nil, false), (.confirm, false, false),
            (.confirm, false, true),
        ]
        for (route, wasSent, isExpired) in cases {
            let name = "\(route), \(String(describing: wasSent)), expired: \(isExpired)"
            var asked = 0
            var operations = NodeStub().operations()
            operations.wasSent = { _, _ in
                asked += 1
                return wasSent
            }
            let (app, sheets, _, window, wallet) = try makeHost(scanPaymentOperations: operations, hardware: fundedHardware(sats: 50000))
            defer { close(sheets, window) }
            let spark = SparkStub()
            if isExpired {
                // Spark covers the amount, but not an expired invoice
                connect(spark)
            }
            wallet.nodeLifecycleState = .starting
            app.scannedLightningInvoice = Self.lightningInvoice(sats: 1500, isExpired: isExpired)
            app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
            app.selectedWalletToPayFrom = .lightning
            sheets.showSheet(.send, data: SendConfig(view: route))
            let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
            try await waitUntil { flow.setupTask != nil }
            XCTAssertEqual(asked, 0)

            wallet.nodeLifecycleState = .running
            try await waitUntil { asked > 0 && flow.earlierSendQuestion == nil }

            XCTAssertEqual(asked, 1, name)
            XCTAssertEqual(app.selectedWalletToPayFrom, wasSent == false ? .onchain : .lightning, name)
            XCTAssertEqual(app.scannedLightningInvoice == nil, wasSent == false, name)
            XCTAssertEqual(app.scannedOnchainInvoice == nil, wasSent == true, name)
            if wasSent != false {
                XCTAssertEqual(flow.navigationPath.last ?? flow.rootRoute, .confirm, name)
                XCTAssertFalse(flow.syncTimedOut, name)
            }
            XCTAssertNotNil(sheets.sendSheetItem, "Send stays open: \(name)")
            withExtendedLifetime(spark) {}
        }
    }

    /// A channel that covers the amount doesn't pay an expired invoice, so it doesn't end the wait for Savings either. The invoice
    /// can also have expired since it was read.
    func testAnExpiredCodeWaitsForSavingsAndIsAskedAboutOnce() async throws {
        for (isExpired, expirySeconds) in [(true, notExpiring), (false, 3600)] {
            let name = "expired when read: \(isExpired)"
            var asked = 0
            var operations = NodeStub().operations()
            operations.wasSent = { _, _ in
                asked += 1
                return false
            }
            let (app, sheets, _, window, wallet) = makeHost(scanPaymentOperations: operations)
            defer { close(sheets, window) }
            wallet.channels = [.mock(isChannelReady: true)]
            let flow = try await openCode(app: app, sheets: sheets, wallet: wallet, isExpired: isExpired, expirySeconds: expirySeconds)
            wallet.nodeLifecycleState = .running
            try await waitUntil { flow.fallbackAwaitsSavings }
            try await Task.sleep(for: .milliseconds(200))

            XCTAssertTrue(flow.fallbackAwaitsSavings, name)
            XCTAssertNil(flow.earlierSendQuestion, name)
            XCTAssertEqual(asked, 1, name)
        }
    }

    /// Amount keeps its number field while the overlay covers it, with what was typed for Spending. The wallet holds that only
    /// once Continue took it on. Fee and Speed left the instant speed selected and the rate of the speed picked before it.
    func testACodeThatFallsBackToSavingsPaysAndShowsWhatItsAddressAsksFor() async throws {
        for walletSats in [8000, 2000] as [UInt64] {
            let name = "the wallet holds \(walletSats)"
            var operations = NodeStub().operations()
            operations.wasSent = { _, _ in false }
            let rates = Gate()
            rates.open()
            let (app, sheets, _, window, wallet) = try makeHost(
                scanPaymentOperations: operations, hardware: fundedHardware(sats: 50000), feeRatesAfter: rates
            )
            defer { close(sheets, window) }
            FeeEstimatesManager().devOverrideFeeEstimates = false
            SettingsViewModel.shared.defaultTransactionSpeed = .normal
            wallet.nodeLifecycleState = .starting
            app.scannedLightningInvoice = Self.lightningInvoice(sats: 0)
            app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 2000, label: nil, message: nil, params: nil)
            app.selectedWalletToPayFrom = .lightning
            sheets.showSheet(.send, data: SendConfig(view: .amount))
            let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
            try await waitUntil { flow.setupTask != nil && !flow.isSetupPending }
            await flow.setupFeeRateTask?.value
            let input = flow.amountInput(for: app.sendStateGeneration)
            input.isSeeded = true
            input.updateFromSats(8000, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()))
            wallet.sendAmountSats = walletSats
            wallet.selectedSpeed = .instant
            wallet.selectedFeeRateSatsPerVByte = 3

            wallet.nodeLifecycleState = .running
            try await waitUntil {
                app.selectedWalletToPayFrom == .onchain && input.amountSats != 8000 && wallet.selectedFeeRateSatsPerVByte == 2
            }

            XCTAssertEqual(app.selectedWalletToPayFrom, .onchain, name)
            XCTAssertNil(app.scannedLightningInvoice, name)
            XCTAssertEqual(wallet.sendAmountSats, 2000, name)
            XCTAssertTrue(flow.draftAmountInput === input, name)
            XCTAssertEqual(input.amountSats, 2000, name)
            XCTAssertEqual(wallet.selectedSpeed, .normal, name)
            XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 2, name)
        }
    }

    /// The fallback then still waits for the first Savings sync, which nothing else ends.
    func testAWaitThatRunsOutWhileACodesInvoiceIsLookedUpShowsConnectionIssues() async throws {
        let answer = Gate()
        var operations = NodeStub().operations()
        operations.wasSentLimit = .seconds(60)
        operations.wasSent = { _, _ in
            await answer.wait()
            return false
        }
        let (app, sheets, _, window, wallet) = makeHost(scanPaymentOperations: operations)
        defer {
            answer.open()
            close(sheets, window)
        }
        let flow = try await openCode(app: app, sheets: sheets, wallet: wallet)
        wallet.nodeLifecycleState = .running
        try await waitUntil { answer.isWaitedOn }
        XCTAssertNotNil(flow.earlierSendQuestion)
        XCTAssertFalse(flow.syncTimedOut)

        flow.channelWaitExpired = true
        answer.open()
        try await waitUntil { flow.earlierSendQuestion == nil }

        XCTAssertTrue(flow.fallbackAwaitsSavings)
        XCTAssertTrue(flow.syncTimedOut)
    }

    /// The overlay would hide the swipe's PIN, and the answer change the source or the code it was approved with.
    func testASwipeGoesBeforeTheLookForAnEarlierSend() async throws {
        for wasSent in [false, true] {
            let answer = Gate()
            var answers = 0
            var operations = NodeStub().operations()
            operations.wasSentLimit = .seconds(60)
            operations.wasSent = { _, _ in
                await answer.wait()
                answers += 1
                return wasSent
            }
            let (app, sheets, _, window, wallet) = try makeHost(scanPaymentOperations: operations, hardware: fundedHardware(sats: 50000))
            defer {
                answer.open()
                close(sheets, window)
            }
            let flow = try await openCode(app: app, sheets: sheets, wallet: wallet)
            wallet.nodeLifecycleState = .running
            try await waitUntil { answer.isWaitedOn }
            XCTAssertNotNil(flow.earlierSendQuestion)

            flow.confirmSwipeRuns(true)
            XCTAssertNil(flow.earlierSendQuestion)
            answer.open()
            try await waitUntil { answers == 1 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(flow.rechecksSpendingOnConfirm)
            XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
            XCTAssertNotNil(app.scannedOnchainInvoice)
            XCTAssertEqual(app.wasSentBefore, false)

            flow.confirmSwipeRuns(false)
            try await waitUntil { wasSent ? app.wasSentBefore == true : app.selectedWalletToPayFrom == .onchain }
            XCTAssertEqual(app.selectedWalletToPayFrom, wasSent ? .lightning : .onchain, "Decided again once the swipe ended without paying")
            XCTAssertEqual(app.scannedOnchainInvoice == nil, wasSent)
        }
    }

    /// Spending can pay such a code once its channel is back. Otherwise Savings is on offer at once, and it is after the wait.
    func testACodeWaitsOnceForAChannelThatCouldPayWhileItsEarlierSendCantBeTold() {
        func waits(_ wasSent: Bool?, channelsCouldPay: Bool = true, hasWaited: Bool = false) -> Bool {
            SendSheet.waitsForChannels(wasSentBefore: wasSent, channelsCouldPay: channelsCouldPay, hasWaited: hasWaited)
        }
        XCTAssertTrue(waits(nil))
        XCTAssertFalse(waits(nil, channelsCouldPay: false))
        XCTAssertFalse(waits(nil, hasWaited: true))
        XCTAssertFalse(waits(true))
        XCTAssertTrue(waits(false, channelsCouldPay: false, hasWaited: true), "As every other payment")
    }

    func testAQuestionAboutAnEarlierCodeNeitherHoldsNorEndsTheNextOnes() async throws {
        let gates = [Gate(), Gate()]
        var (asked, answered) = (0, 0)
        var operations = NodeStub().operations()
        operations.wasSentLimit = .seconds(60)
        operations.wasSent = { _, _ in
            let gate = gates[min(asked, 1)]
            asked += 1
            await gate.wait()
            answered += 1
            return true
        }
        let (app, sheets, prompt, window, wallet) = makeHost(scanPaymentOperations: operations)
        defer {
            gates.forEach { $0.open() }
            close(sheets, window)
        }
        let flow = try await openCode(app: app, sheets: sheets, wallet: wallet)
        wallet.nodeLifecycleState = .running
        try await waitUntil { asked == 1 }
        XCTAssertNotNil(flow.earlierSendQuestion)

        app.resetSendState(ownerID: sheets.activeSheetConfiguration?.presentationID)
        showCode(in: app)
        try await waitUntil { flow.earlierSendQuestion == nil }
        XCTAssertNil(flow.earlierSendQuestion, "The new code waits for the old one's answer")

        var hasStopped = false
        prompt.onNodeChange = { hasStopped = hasStopped || $0 == .starting }
        wallet.nodeLifecycleState = .starting
        try await waitUntil { hasStopped }
        wallet.nodeLifecycleState = .running
        try await waitUntil { asked == 2 }
        gates[0].open()
        try await waitUntil { answered == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(flow.earlierSendQuestion, "The old answer ended the new question")
        XCTAssertNotNil(app.scannedOnchainInvoice)

        gates[1].open()
        try await waitUntil { flow.earlierSendQuestion == nil }
        XCTAssertNil(flow.earlierSendQuestion)
        XCTAssertEqual(app.wasSentBefore, true)
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    /// Opens the review of a code with an address and an invoice, which Spending can't pay, while the node starts.
    private func openCode(
        app: AppViewModel, sheets: SheetViewModel, wallet: WalletViewModel, isExpired: Bool = false, expirySeconds: UInt64 = notExpiring
    ) async throws -> SendPresentationState {
        wallet.nodeLifecycleState = .starting
        showCode(in: app, isExpired: isExpired, expirySeconds: expirySeconds)
        sheets.showSheet(.send, data: SendConfig(view: .confirm))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        try await waitUntil { flow.setupTask != nil }
        return flow
    }

    private func showCode(in app: AppViewModel, isExpired: Bool = false, expirySeconds: UInt64 = notExpiring) {
        app.scannedLightningInvoice = Self.lightningInvoice(sats: 1500, isExpired: isExpired, expirySeconds: expirySeconds)
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qrequest", amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .lightning
    }

    func testAHeldLightningPaymentGoesOnOnceSparkIsReady() async throws {
        let node = NodeStub()
        let spark = SparkStub()
        spark.isReady = false
        let operations = node.operations(decoding: Self.invoice(sats: 50000), spark: spark)
        let (app, sheets, prompt, window, wallet) = makeHost(scanPaymentOperations: operations)
        defer { close(sheets, window) }
        connect(spark)
        wallet.channelCount = 1
        let flow = try await openHeldPayment(
            contactContext([(PaykitBitcoin.lightningBolt11, "invoice")]), app: app, sheets: sheets, wallet: wallet
        )
        await startWithPendingChannel(node, wallet: wallet, prompt: prompt, flow: flow)
        XCTAssertEqual(node.reads, 1, "Its channel may still come up")

        await waitForReread(node, flow: flow) { spark.isReady = true }

        XCTAssertEqual(node.reads, 2, "Spark pays it without the channel")
        XCTAssertFalse(app.contactPaymentAwaitsNode)
    }

    /// A contact names no amount, but its invoice or LNURL can.
    func testAHeldLightningPaymentWaitsForItsChannelUnlessSparkCoversItsAmount() async throws {
        let lnurl = LnurlPayData(
            uri: "lnurl", callback: "https://example.com/callback", minSendable: 50_000_000, maxSendable: 90_000_000, metadataStr: "[]",
            commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        let endpoints: [(String, BitkitCore.Scanner)] = [
            (PaykitBitcoin.lightningBolt11, Self.invoice(sats: 50000)), (PaykitBitcoin.lightningLnurl, .lnurlPay(data: lnurl)),
        ]
        for (endpoint, decoded) in endpoints {
            let node = NodeStub()
            let spark = SparkStub()
            spark.balanceSats = 100
            let (app, sheets, prompt, window, wallet) = makeHost(scanPaymentOperations: node.operations(decoding: decoded, spark: spark))
            defer { close(sheets, window) }
            connect(spark)
            wallet.channelCount = 1
            let flow = try await openHeldPayment(contactContext([(endpoint, "lightning")]), app: app, sheets: sheets, wallet: wallet)
            await startWithPendingChannel(node, wallet: wallet, prompt: prompt, flow: flow)

            XCTAssertEqual(node.reads, 1, "\(endpoint): 100 sats on Spark can't pay 50,000")
            XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)

            await waitForReread(node, flow: flow) { spark.balanceSats = 100_000 }
            XCTAssertEqual(node.reads, 2, endpoint)
        }
    }

    func testAPaymentReadAgainStaysChecked() async throws {
        let node = NodeStub()
        let (app, sheets, _, window, wallet) = makeHost(scanPaymentOperations: node.operations(canRouteThroughSpark: true))
        defer { close(sheets, window) }
        try await openWithoutNode(
            contactContext([(PaykitBitcoin.lightningLnurl, "lnurl"), ("btc-regtest-p2wpkh", "bcrt1qcontact")]),
            route: .amount, app: app, sheets: sheets, wallet: wallet
        )
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        XCTAssertFalse(flow.hasValidatedAfterSync)

        node.isRunning = true
        wallet.nodeLifecycleState = .running
        try await Task.sleep(for: .seconds(1))

        XCTAssertFalse(app.contactPaymentAwaitsNode)
        XCTAssertTrue(flow.hasValidatedAfterSync, "Reading it again counted as a new target after its check")
    }

    /// Without its channel the wait for it ends after a while, and mustn't start over once Savings is what pays.
    func testAHeldPaymentWhoseChannelWaitExpiredIsReadWithoutTheChannel() async throws {
        let node = NodeStub()
        let (app, sheets, prompt, window, wallet) = makeHost(scanPaymentOperations: node.operations(canRouteThroughSpark: true))
        defer { close(sheets, window) }
        wallet.channelCount = 1
        let flow = try await openHeldPayment(
            contactContext([(PaykitBitcoin.lightningLnurl, "lnurl"), ("btc-regtest-p2wpkh", "bcrt1qcontact")]),
            route: .amount, app: app, sheets: sheets, wallet: wallet
        )
        await startWithPendingChannel(node, wallet: wallet, prompt: prompt, flow: flow)
        XCTAssertTrue(app.contactPaymentAwaitsNode, "Its channel may still come up")

        await waitForReread(node, flow: flow) { flow.channelWaitExpired = true }

        XCTAssertFalse(app.contactPaymentAwaitsNode)
        XCTAssertTrue(flow.channelWaitExpired)
    }

    /// A request opened before Spark is ready, on a wallet without channels.
    func testARequestHeldWithoutTheNodeIsReadAgainOnceSparkAlonePaysItAndStaysAsReviewed() async throws {
        let node = NodeStub()
        let spark = SparkStub()
        spark.isReady = false
        let operations = node.operations(decoding: Self.invoice(sats: 1500), spark: spark, sparkAlone: true)
        let (app, sheets, prompt, window, wallet) = makeHost(scanPaymentOperations: operations)
        defer { close(sheets, window) }
        connect(spark)
        wallet.channelCount = 0
        let flow = try await openHeldPayment(
            requestContext(sats: 1500, on: [(PaykitBitcoin.lightningBolt11, "invoice")]), app: app, sheets: sheets, wallet: wallet
        )
        XCTAssertEqual(node.reads, 1)

        await waitForReread(node, flow: flow) { spark.isReady = true }

        XCTAssertEqual(node.reads, 2, "Read again without the node")
        XCTAssertFalse(app.contactPaymentAwaitsNode)
        XCTAssertFalse(flow.isReadingHeldPayment)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
        XCTAssertEqual(wallet.sendAmountSats, 1500)

        let running = expectation(description: "Send observes the running node")
        prompt.onNodeChange = { state in
            if state == .running {
                running.fulfill()
            }
        }
        node.start(wallet)
        await fulfillment(of: [running], timeout: 5)
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(node.reads, 2, "The open review isn't read again")
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
        XCTAssertEqual(wallet.sendAmountSats, 1500)
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
    }

    /// The node's start can't change that, and it is said in the words used once it runs.
    func testARequestSparkCantCoverIsRefusedAndItsSheetClosedWithoutTheNode() async throws {
        let node = NodeStub()
        let spark = SparkStub()
        spark.balanceSats = 100
        let operations = node.operations(decoding: Self.invoice(sats: 1500), spark: spark, knowsNoChannel: true)
        let (app, sheets, _, window, wallet) = makeHost(scanPaymentOperations: operations)
        defer { close(sheets, window) }
        connect(spark)
        try await knowNoChannel()
        ToastWindowManager.shared.hideToast()

        try await showWithoutNode(
            requestContext(sats: 1500, on: [(PaykitBitcoin.lightningBolt11, ChannelFreeRailTests.invoice)]), route: .confirm, app: app,
            sheets: sheets, wallet: wallet,
            beforeSend: {
                XCTAssertNil(ToastWindowManager.shared.currentToast, "Send decides, not the scan")
                XCTAssertNotNil(app.scannedLightningInvoice)
            }
        )
        try await waitUntil { sheets.activeSheetConfiguration == nil }

        XCTAssertNil(sheets.activeSheetConfiguration)
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.title, t("other__pay_insufficient_spending"))
        XCTAssertEqual(node.reads, 1)
        withExtendedLifetime(spark) {}
    }

    /// Savings can hold a deposit that only the node's sync tells of.
    func testARequestThatAlsoTakesAnAddressWaitsForTheNodeAlsoWhereSparkCantCoverIt() async throws {
        let node = NodeStub()
        let spark = SparkStub()
        spark.balanceSats = 100
        let (app, sheets, _, window, wallet) = makeHost(scanPaymentOperations: node.operations(decoding: Self.invoice(sats: 1500)))
        defer { close(sheets, window) }
        connect(spark)
        try await knowNoChannel()
        ToastWindowManager.shared.hideToast()

        let flow = try await openHeldPayment(
            requestContext(sats: 1500, on: [
                (PaykitBitcoin.lightningBolt11, ChannelFreeRailTests.invoice), ("btc-regtest-p2wpkh", "bcrt1qrequest"),
            ]),
            app: app, sheets: sheets, wallet: wallet
        )
        // Send is set up, which is when it looks whether to refuse.
        XCTAssertTrue(flow.didStartSetup)
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
        XCTAssertNil(ToastWindowManager.shared.currentToast)
        XCTAssertTrue(app.contactPaymentAwaitsNode)
        withExtendedLifetime(spark) {}
    }

    /// The node ran, listed no channel and all its sends, and the invoice is still valid.
    private func knowNoChannel() async throws {
        // The refusal also reads the app's own Spark, where an earlier test can have left a deposit on its way. A wipe
        // clears it, and also deletes the app's preferences, Spark's records and the exit reminders, which are kept.
        snapshotAppDefaultsDomain()
        keepExitReminders()
        try keepSparkRecords()
        let spark = SparkManager.shared
        let (connected, stateChanged) = (spark.sdk, spark.onStateChanged)
        (spark.sdk, spark.onStateChanged) = (nil, nil)
        try? await spark.wipe(walletIndex: 97)
        (spark.sdk, spark.onStateChanged) = (connected, stateChanged)
        XCTAssertFalse(SparkManager.shared.isBalanceFromBeforeAway, "The app went to the background")
        XCTAssertEqual(SparkManager.shared.pendingDepositSats, 0)
        XCTAssertFalse(SparkManager.shared.isExiting)
        let service = Bitkit.LightningService.shared
        let (attempts, storedCount, now) = (service.railAttemptsStore, service.storedChannelCount, service.now)
        let store = UserDefaults(suiteName: "SendSheetLifecycleTests")!
        store.set(1, forKey: "ldkAttemptedPaymentHashesListedAt")
        service.railAttemptsStore = store
        service.storedChannelCount = { 0 }
        // Other tests can leave a transfer under way behind, for which a request waits.
        let transfers = UserDefaults.standard.data(forKey: "transfers")
        UserDefaults.standard.removeObject(forKey: "transfers")
        let created = (try? Bolt11Invoice.fromStr(invoiceStr: ChannelFreeRailTests.invoice))?.secondsSinceEpoch() ?? 0
        service.now = { Date(timeIntervalSince1970: TimeInterval(created) + 1) }
        addTeardownBlock { @MainActor in
            store.removePersistentDomain(forName: "SendSheetLifecycleTests")
            UserDefaults.standard.set(transfers, forKey: "transfers")
            service.railAttemptsStore = attempts
            service.storedChannelCount = storedCount
            service.now = now
        }
    }

    /// Without channels and without Spark nothing pays it, which the node then says as before.
    func testARequestSparkNeverGetsReadyForIsReadAgainWithTheNode() async throws {
        let node = NodeStub()
        let spark = SparkStub()
        spark.isReady = false
        let operations = node.operations(decoding: Self.invoice(sats: 1500), spark: spark, sparkAlone: true)
        let (app, sheets, _, window, wallet) = makeHost(scanPaymentOperations: operations)
        defer { close(sheets, window) }
        connect(spark)
        wallet.channelCount = 0
        _ = try await openHeldPayment(
            requestContext(sats: 1500, on: [(PaykitBitcoin.lightningBolt11, "invoice")]), app: app, sheets: sheets, wallet: wallet
        )
        XCTAssertEqual(node.reads, 1)

        node.start(wallet)
        try await waitUntil { sheets.activeSheetConfiguration == nil }

        XCTAssertEqual(node.reads, 2)
        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    /// The node off, the node started before the app saw it run, and the node running.
    func testAReviewSparkAlonePaysNeverWaitsWhileTheNodeComesUp() {
        func waits(isNodeRunning: Bool, isPaykitPayment: Bool) -> Bool {
            SendSheet.waitsForNode(
                isNodeRunning: isNodeRunning, isLightningPayment: true, hasAnyChannels: false, hasUsableChannels: false, sparkCanPay: true,
                isPaykitPayment: isPaykitPayment
            )
        }
        for isNodeRunning in [false, true] {
            XCTAssertFalse(waits(isNodeRunning: isNodeRunning, isPaykitPayment: false))
        }
        XCTAssertTrue(waits(isNodeRunning: false, isPaykitPayment: true), "A Paykit payment Spark alone can't make")
    }

    /// Every channel is disconnected, and Spark's balance is short of a Lightning fee.
    func testARequestThatOnlyTakesAnAddressWaitsForTheNodeButForNoChannel() {
        func waits(_ context: ContactPaymentContext?, isNodeRunning: Bool = true, paysBySwap: Bool = false) -> Bool {
            SendSheet.waitsForNode(
                isNodeRunning: isNodeRunning, isLightningPayment: true, hasAnyChannels: SendSheet.channelCanPay(context, paysBySwap: paysBySwap),
                hasUsableChannels: false, sparkCanPay: false, isPaykitPayment: context != nil
            )
        }
        let address = ("btc-regtest-p2wpkh", "bcrt1qrequest")
        let addressOnly = requestContext(sats: 1500, on: [address])
        XCTAssertFalse(waits(addressOnly))
        XCTAssertTrue(waits(addressOnly, isNodeRunning: false))
        XCTAssertTrue(waits(addressOnly, paysBySwap: true), "A swap is paid over a channel")
        for lightning in [(PaykitBitcoin.lightningBolt11, "invoice"), (PaykitBitcoin.lightningLnurl, "lnurl")] {
            XCTAssertTrue(waits(requestContext(sats: 1500, on: [address, lightning])), lightning.0)
        }
        XCTAssertTrue(waits(nil), "A scanned invoice")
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
        XCTAssertTrue(SendSheet.canReadContactPaymentAgain(
            isNodeRunning: false, takesLightning: true, hasAnyChannels: false, hasUsableChannels: false, sparkCanPay: true,
            ignoreChannelWait: false, sparkAlonePays: true
        ))
    }

    /// Reads a contact's payment while the node is off and opens it in Send.
    private func showWithoutNode(
        _ context: ContactPaymentContext, route: SendRoute, app: AppViewModel, sheets: SheetViewModel, wallet: WalletViewModel,
        beforeSend: () -> Void = {}
    ) async throws {
        FeeEstimatesManager().devOverrideFeeEstimates = true
        wallet.nodeLifecycleState = .starting
        XCTAssertTrue(app.claimContactPaymentContext(context))
        try await app.handleScannedData(PaykitDestination.paymentRequest(from: context.destinations), claimedContactPaymentContext: context)
        XCTAssertTrue(app.contactPaymentAwaitsNode)
        beforeSend()
        sheets.showSheet(.send, data: SendConfig(view: route))
    }

    private func openWithoutNode(
        _ context: ContactPaymentContext, route: SendRoute = .confirm, app: AppViewModel, sheets: SheetViewModel, wallet: WalletViewModel,
        beforeSend: () -> Void = {}
    ) async throws {
        try await showWithoutNode(context, route: route, app: app, sheets: sheets, wallet: wallet, beforeSend: beforeSend)
        try await Task.sleep(for: .seconds(2))
    }

    private func openHeldPayment(
        _ context: ContactPaymentContext, route: SendRoute = .confirm, app: AppViewModel, sheets: SheetViewModel, wallet: WalletViewModel
    ) async throws -> SendPresentationState {
        try await showWithoutNode(context, route: route, app: app, sheets: sheets, wallet: wallet)
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        if flow.setupTask == nil {
            let started = expectation(description: "Send setup starts")
            withObservationTracking {
                _ = flow.setupTask
            } onChange: { started.fulfill() }
            await fulfillment(of: [started], timeout: 5)
        }
        let setup = try XCTUnwrap(flow.setupTask)
        await setup.value
        return flow
    }

    private func startWithPendingChannel(_ node: NodeStub, wallet: WalletViewModel, prompt: ScanPromptState, flow: SendPresentationState) async {
        let running = expectation(description: "Send observes the running node")
        prompt.onNodeChange = { state in
            if state == .running {
                running.fulfill()
            }
        }
        let setup = flow.setupTask
        node.start(wallet)
        await fulfillment(of: [running], timeout: 5)
        XCTAssertEqual(flow.setupTask, setup, "A pending channel must not start a new read")
    }

    private func waitForReread(_ node: NodeStub, flow: SendPresentationState, trigger: () -> Void) async {
        let reading = expectation(description: "Send reads the held payment again")
        let previous = flow.setupTask
        node.nextRead = reading
        trigger()
        await fulfillment(of: [reading], timeout: 5)
        guard let reread = flow.setupTask, reread != previous else {
            return XCTFail("Send did not start a new task for the held payment")
        }
        // One payment can have two endpoints. The task finishes after both have been read.
        await reread.value
    }

    /// Opens a request over 1500 sats, whose scan already set what pays it, in Send.
    private func openRequest(on endpoints: [(String, String)], app: AppViewModel, sheets: SheetViewModel) async throws -> SendPresentationState {
        app.contactPaymentContext = requestContext(sats: 1500, on: endpoints)
        sheets.showSheet(.send, data: SendConfig(view: .confirm))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        try await waitUntil { flow.setupTask != nil }
        XCTAssertNotNil(flow.setupTask)
        return flow
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func close(_ sheets: SheetViewModel, _ window: UIWindow) {
        ToastWindowManager.shared.hideToast()
        sheets.hideSheet(reason: "Test cleanup")
        window.isHidden = true
        window.rootViewController = nil
    }

    private func connect(_ spark: SparkStub) {
        let service = Bitkit.LightningService.shared
        let previous = service.channelFreeRail
        service.channelFreeRail = spark
        addTeardownBlock { @MainActor in service.channelFreeRail = previous }
    }

    private static func invoice(sats: UInt64) -> BitkitCore.Scanner {
        .lightning(invoice: lightningInvoice(sats: sats))
    }

    private static func lightningInvoice(sats: UInt64, isExpired: Bool = false, expirySeconds: UInt64 = notExpiring) -> LightningInvoice {
        LightningInvoice(
            bolt11: "invoice", paymentHash: Data([1]), amountSatoshis: sats, timestampSeconds: 1, expirySeconds: expirySeconds,
            isExpired: isExpired, description: nil, networkType: .regtest, payeeNodeId: nil
        )
    }

    private func contactContext(_ endpoints: [(String, String)]) -> ContactPaymentContext {
        ContactPaymentContext(publicKey: "contact", destinations: endpoints.map { endpoint, payload in
            PaykitDestination(
                appId: Data([4]), endpoint: endpoint, payload: payload, payloadHash: Data([5]), amount: PaykitBitcoin.amount(sats: 0)
            )
        })
    }

    /// A paired hardware wallet whose coins cover `sats`, composing every payment for a 141 sat fee.
    private func fundedHardware(sats: UInt64, whileComposing: @escaping @MainActor () async -> Void = {}) throws -> HwWalletManager {
        let xpubs = ["nativeSegwit": "zpubSend"]
        let manager = HwWalletManager(
            watcherService: NoopWatcher(), monitoredTypes: { ["nativeSegwit"] }, electrumUrl: { "ssl://test:1" }, network: { .regtest },
            composeProvider: { _ in
                await whileComposing()
                return [.success(psbt: "psbt", fee: 141, feeRate: 1, totalSpent: 1641)]
            },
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

    private func requestContext(
        sats: UInt64, on endpoints: [(String, String)] = [("btc-regtest-p2wpkh", "bcrt1qrequest")]
    ) -> ContactPaymentContext {
        requestContext(price: PaykitBitcoin.amount(sats: sats), on: endpoints)
    }

    private func requestContext(price: Amount, on endpoints: [(String, String)]) -> ContactPaymentContext {
        let request = PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: price, paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open,
                held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "payee"
        )
        return ContactPaymentContext(publicKey: request.payee, incomingPaymentRequest: request, destinations: endpoints.map { endpoint, payload in
            PaykitDestination(appId: Data([4]), endpoint: endpoint, payload: payload, payloadHash: Data([5]), amount: price)
        })
    }

    func testTheSheetCantBeDraggedAwayWhileAUsdtPaymentIsBeingSent() async throws {
        let settings = SettingsViewModel.shared
        let preference = settings.usdtPreference
        addTeardownBlock { @MainActor in settings.usdtPreference = preference }
        let (_, sheets, _, window, _) = makeHost()
        settings.usdtPreference = .enabled
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        let recipient = "0x1111111111111111111111111111111111111111"
        sheets.showSheet(.send, data: SendConfig(view: .usdtAddress(recipient: recipient, amount: "")))
        let payment = UsdtSendPayment()
        payment.entry = UsdtSendPayment.Entry(
            initialRecipient: recipient, initialAmount: "", recipient: recipient, amount: "5", destination: .arbitrum,
            fundingSource: .usdt, isSourcePicked: false, isMaximumAmount: false, fixedAmountRecipient: nil
        )
        payment.quote = UsdtQuote(bridgeProvider: nil, id: "sending", recipient: recipient, destination: .arbitrum, amount: 5_000_000,
                                  receivedAmount: 5_000_000, maximumFee: 20, expiresAt: .max)
        payment.isBusy = true
        try XCTUnwrap(sheets.sendSheetItem).state.usdtSend.payment = payment

        let sheet = { window.rootViewController?.presentedViewController }
        await eventually("the sheet stays while the payment is being sent") { sheet()?.isModalInPresentation == true }

        payment.isSubmitted = true
        payment.isBusy = false
        await eventually("the result can be dragged away") { sheet()?.isModalInPresentation == false }
    }

    func testAReviewThatClosesAsItsRequestEndedSaysWhy() async throws {
        let ended: [(name: String, list: [PaykitIncomingRequest], elapsed: TimeInterval, toast: PaymentRequestObstacle)] = [
            ("expired", [oneTimeRequest()], 3601, .expired),
            ("canceled", [oneTimeRequest(status: .cancelled)], 0, .unavailable),
            ("no longer listed, as once its subscription is deleted", [], 0, .unavailable),
            ("no longer listed once it expired", [], 3601, .expired),
            ("paid", [oneTimeRequest(status: .paid)], 0, .alreadyPaid),
            ("may have been paid", [oneTimeRequest(status: .mayBePaid)], 0, .mayBePaid),
            ("taken by another wallet", [oneTimeRequest(status: .beingHandledByOtherWallet)], 0, .beingPaid),
        ]
        for (name, list, elapsed, obstacle) in ended {
            let review = try await openListedRequest()
            defer { close(review.sheets, review.window) }

            review.host.incoming = list
            review.clock.elapsed = elapsed
            await review.requests.load()

            await eventually("\(name): Send closes") { review.sheets.activeSheetConfiguration == nil }
            assertToast(of: obstacle, name)
            XCTAssertEqual(review.requests.expired, [], "\(name): no other notice of it waits")
        }
    }

    func testARequestThatEndedBeforeItsReviewWasSetUpSaysWhy() async throws {
        let review = try await openListedRequest(endingAs: [oneTimeRequest(status: .cancelled)])
        defer { close(review.sheets, review.window) }

        await eventually("Send closes") { review.sheets.activeSheetConfiguration == nil }
        assertToast(of: .unavailable, "canceled")
    }

    func testARequestThatEndsAfterTheUserClosedItsReviewSaysNothing() async throws {
        let review = try await openListedRequest()
        defer { close(review.sheets, review.window) }

        review.sheets.hideSheet(reason: "The user closes Send")
        review.host.incoming = []
        await review.requests.load()
        try await Task.sleep(for: .seconds(1))

        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    /// The sender takes the first request back as it opens, so its Send closes while it still slides in. The next request's
    /// Send comes up before that closing is over.
    func testARequestThatEndsAsItOpensLeavesTheNextOneUpUntilTheUserClosesIt() async throws {
        let (_, sheets, _, window, _) = makeHost()
        defer { close(sheets, window) }
        // Sheets slide only in a window of the scene.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        func open(_ request: PaykitIncomingRequest) throws -> UUID {
            let preparation = PaymentRequestPreparation(request: request, identity: "payer")
            sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation))
            return try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)
        }
        try await Task.sleep(for: .milliseconds(300))

        _ = try open(oneTimeRequest())
        try await Task.sleep(for: .milliseconds(70))
        sheets.hideSheet(reason: "The first request ended")
        try await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds))
        let next = try open(oneTimeRequest(hash: 4))
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, next, "The next request stays open")

        try swipeAwaySheet(of: window)
        await eventually("the user's swipe closes it") { sheets.activeSheetConfiguration == nil }
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(sheets.activeSheetConfiguration)
        XCTAssertNil(window.rootViewController?.presentedViewController)
    }

    /// Closed by the user while its details are read, a request waits in the list. One that the app closed opens again.
    func testOnlyTheUsersOwnClosingOfARequestCountsAsTheirs() async throws {
        let (_, sheets, _, window, _) = makeHost()
        defer { close(sheets, window) }
        // Sheets slide only in a window of the scene.
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        try await Task.sleep(for: .milliseconds(300))
        // Send isn't told when another sheet takes its place.
        let closings: [(name: String, isUsers: Bool, told: Bool?, close: () throws -> Void)] = [
            ("the app closes it", false, false, { sheets.hideSheet(reason: "The request ended") }),
            ("another sheet takes its place", false, nil, { sheets.showSheet(.receive) }),
            ("the user swipes it away", true, true, { try self.swipeAwaySheet(of: window) }),
        ]
        for (index, (name, isUsers, told, close)) in closings.enumerated() {
            let preparation = PaymentRequestPreparation(request: oneTimeRequest(hash: UInt8(index + 1)), identity: "payer")
            var toldAsUsers: Bool?
            sheets.showSheet(.send, data: SendConfig(
                view: .confirm, preparation: preparation, onDismiss: { toldAsUsers = preparation.isClosedByUser }
            ))
            await eventually("\(name): Send is on screen") { window.rootViewController?.presentedViewController != nil }
            try await Task.sleep(for: .seconds(1))

            try close()

            await eventually("\(name): Send is gone") { window.rootViewController?.presentedViewController == nil }
            try await Task.sleep(for: .seconds(1))
            XCTAssertEqual(preparation.isClosedByUser, isUsers, name)
            XCTAssertEqual(toldAsUsers, told, name)
            sheets.hideSheet(reason: "Next one")
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    private func swipeAwaySheet(of window: UIWindow) throws {
        let sheet = try XCTUnwrap(window.rootViewController?.presentedViewController, "Send is on screen")
        let presentation = try XCTUnwrap(sheet.presentationController)
        sheet.dismiss(animated: true)
        presentation.delegate?.presentationControllerDidDismiss?(presentation)
    }

    /// The way to pay it can take long to find, and the user can close Send before that.
    func testARequestOpenedByHandCountsAsShownOnceSendShowsItAlsoBeforeItCanBePaid() async throws {
        let shown = PaykitShownRequests.keychain
        try? Keychain.delete(key: .paykitShownPaymentRequests)
        addTeardownBlock { try? Keychain.delete(key: .paykitShownPaymentRequests) }
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let request = oneTimeRequest()
        let startMs = Date().paykitMs
        let subscription = try XCTUnwrap(PaykitSubscription(RecurringRequest(
            id: request.id.request, record: Data([3]), amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym",
            proposalExpiresAtMs: nil, acceptanceCreatedAtMs: nil, status: .open,
            recurrence: Recurrence(every: 1, unit: .month, anchor: startMs, startsAt: startMs, endsAt: nil), periods: []
        ), payee: "payee"))
        let firstPayment = SubscriptionFirstPayment(subscription, request: request.id)
        let openings: [(name: String, UUID?, SubscriptionFirstPayment?)] = [
            ("by itself", nil, nil), ("the first payment of a subscription", UUID(), firstPayment), ("by hand", UUID(), nil),
        ]
        for (name, openingId, firstPayment) in openings {
            let (_, sheets, prompt, window, _) = makeHost()
            defer { close(sheets, window) }
            prompt.isSendMounted = false
            let preparation = PaymentRequestPreparation(
                request: request, identity: identity, openingId: openingId, firstPayment: firstPayment
            )
            sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation))
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(shown.load(identity), [], "\(name): Send never came up, so it still opens later")

            prompt.isSendMounted = true
            if openingId == nil || firstPayment != nil {
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertEqual(shown.load(identity), [], "\(name): it opens again later when it can't be paid yet")
            } else {
                await eventually("the request counts as shown") { shown.load(identity) == [request.id] }
            }
        }
    }

    private final class Clock {
        let start = Date()
        var elapsed: TimeInterval = 0
    }

    /// Opens the review of a listed request that expires in an hour. With `endingAs` the list changes before Send is set up.
    private func openListedRequest(endingAs ended: [PaykitIncomingRequest]? = nil) async throws
        -> (host: AnsweringHost, requests: PaymentRequestsModel, clock: Clock, sheets: SheetViewModel, window: UIWindow)
    {
        let clock = Clock()
        let host = AnsweringHost()
        host.incoming = [oneTimeRequest()]
        let checks = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let requests = PaymentRequestsModel(
            host: host, checks: PaykitPaymentChecks(url: checks), isWalletPaused: { false },
            now: { clock.start.addingTimeInterval(clock.elapsed) }
        )
        await requests.load()
        let (app, sheets, _, window, _) = makeHost(requests: requests)
        ToastWindowManager.shared.hideToast()
        let listed = try XCTUnwrap(requests.incoming.first)
        app.contactPaymentContext = ContactPaymentContext(
            publicKey: listed.payee, incomingPaymentRequest: listed, destinations: requestContext(sats: 1500).destinations
        )
        if let ended {
            host.incoming = ended
            await requests.load()
            sheets.showSheet(.send, data: SendConfig(view: .confirm))
        } else {
            sheets.showSheet(.send, data: SendConfig(view: .confirm))
            let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
            try await waitUntil { flow.incomingPaymentRequest != nil }
            XCTAssertNotNil(flow.incomingPaymentRequest, "Send shows the request")
        }
        return (host, requests, clock, sheets, window)
    }

    private func oneTimeRequest(hash: UInt8 = 2, status: OneTimeRequestStatus = .open) -> PaykitIncomingRequest {
        PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([3]),
                amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil,
                proposalExpiresAtMs: Date().addingTimeInterval(3600).paykitMs, status: status, held: nil, manualOnly: true,
                divergent: false, receipt: nil
            ),
            payee: "payee"
        )
    }

    private func assertToast(of obstacle: PaymentRequestObstacle, _ name: String, line: UInt = #line) {
        let shown = ToastWindowManager.shared.currentToast
        ToastWindowManager.shared.hideToast()
        obstacle.toast(in: AppViewModel())
        let expected = ToastWindowManager.shared.currentToast
        ToastWindowManager.shared.hideToast()
        XCTAssertNotNil(expected, name, line: line)
        XCTAssertEqual(shown?.title, expected?.title, name, line: line)
        XCTAssertEqual(shown?.description, expected?.description, name, line: line)
    }

    private func makeLnurlData() -> LnurlPayData {
        LnurlPayData(uri: "https://example.com/current", callback: "https://example.com/callback",
                     minSendable: 222_222, maxSendable: 222_222, metadataStr: "[]",
                     commentAllowed: nil, allowsNostr: false, nostrPubkey: nil)
    }

    /// A wallet that gets its fee rates from `fetch`, whatever the developer settings keep.
    private func makeWallet(feeRates fetch: @escaping (_ refresh: Bool) async throws -> FeeRates?) -> WalletViewModel {
        snapshotAppDefaultsDomain()
        FeeEstimatesManager().devOverrideFeeEstimates = false
        return WalletViewModel(
            transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(fetch: fetch)
        )
    }

    private func makeHost(
        scanPaymentOperations: ScanPaymentOperations? = nil, hardware: HwWalletManager? = nil, tags: TagManager? = nil,
        feeRatesAfter feeRates: Gate? = nil, requests: PaymentRequestsModel? = nil
    ) -> (AppViewModel, SheetViewModel, ScanPromptState, UIWindow, WalletViewModel) {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let camera = CameraManager.shared
        let hadCameraPermission = camera.hasPermission
        addTeardownBlock { @MainActor in camera.hasPermission = hadCameraPermission }
        // Keep hosted navigation tests from requesting system camera permission.
        camera.hasPermission = true
        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel(), scanPaymentOperations: scanPaymentOperations)
        let wallet = feeRates.map { gate in
            WalletViewModel(
                transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
                feeEstimatesManager: FeeEstimatesManager(fetch: { _ in
                    await gate.wait()
                    return FeeRates(fast: 3, mid: 2, slow: 1)
                })
            )
        } ?? WalletViewModel()
        wallet.channelCount = 0
        wallet.channels = []
        wallet.nodeLifecycleState = .running
        let prompt = ScanPromptState()
        let root = SendPresentationHarness(sheets: sheets, prompt: prompt)
            .environment(hardware ?? HwWalletManager())
            .environment(requests ?? PaymentRequestsModel())
            .environment(TrezorManager())
            .environment(UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw CancellationError() }))
            .environment(camera)
            .environmentObject(app)
            .environmentObject(wallet)
            .environmentObject(NetworkMonitor())
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(tags ?? TagManager())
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
    @EnvironmentObject private var wallet: WalletViewModel
    var body: some View {
        Color.black
            .sheet(item: $sheets.scannerSheetItem, onDismiss: {
                sheets.hideSheetIfActive(.scanner, reason: "Scanner sheet dismissed")
            }) { _ in
                Text("Scanner fixture")
                    .sheet(isPresented: $prompt.isPresented) { Text("Manual entry fixture") }
            }
            .sheet(item: $sheets.sendSheetItem, onDismiss: {
                sheets.hideDismissedSheet(.send, reason: "Send sheet dismissed")
            }) { config in
                if prompt.isSendMounted {
                    SendSheet(config: config)
                        .onAppear { sheets.markSheetShown(.send, presentationID: config.id) }
                        .environmentObject(sheets)
                        .onChange(of: wallet.nodeLifecycleState) { _, state in prompt.onNodeChange?(state) }
                }
            }
    }
}

/// Holds whoever waits, cancelled or not, until it is opened.
@MainActor
private final class Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var isWaitedOn: Bool {
        !waiting.isEmpty
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func close() {
        isOpen = false
    }
}

/// A node as a scan sees it, which a test starts and stops, in a wallet without funds of its own.
@MainActor
private final class NodeStub {
    var isRunning = false
    private(set) var reads = 0
    var whileReading: (() -> Void)?
    var nextRead: XCTestExpectation?
    /// What an LNURL takes, in millisats.
    var lnurlLimits: (least: UInt64, most: UInt64) = (1000, 90_000_000)

    func start(_ wallet: WalletViewModel) {
        isRunning = true
        wallet.nodeLifecycleState = .running
    }

    /// Every payment reads as `decoded`, or by its text without one.
    func operations(
        decoding decoded: BitkitCore.Scanner? = nil, spark: SparkStub? = nil, canRouteThroughSpark: Bool = false, sparkAlone: Bool = false,
        knowsNoChannel: Bool = false
    ) -> ScanPaymentOperations {
        ScanPaymentOperations(
            state: { [self] in
                ScanPaymentState(
                    isNodeRunning: isRunning, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: spark?.balanceSats ?? 0,
                    hasChannels: false, hasUsableChannels: false, hasChannelFreeRail: spark?.isReady == true, hasKnownChannels: !knowsNoChannel
                )
            },
            canSendLightning: { spark?.isReady == true && $0 <= spark?.sendableSats ?? 0 },
            decodeInvoice: { [self] (text: String) async throws -> BitkitCore.Scanner in
                reads += 1
                whileReading?()
                nextRead?.fulfill()
                nextRead = nil
                if let decoded {
                    return decoded
                }
                return text.hasPrefix("lnurl")
                    ? .lnurlPay(data: LnurlPayData(
                        uri: text, callback: "https://example.com/callback", minSendable: lnurlLimits.least, maxSendable: lnurlLimits.most,
                        metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
                    ))
                    : .onChain(invoice: OnChainInvoice(address: text, amountSatoshis: 0, label: nil, message: nil, params: nil))
            },
            sparkAlonePays: { _, sats in sparkAlone && spark?.isReady == true && (sats ?? 0) <= spark?.sendableSats ?? 0 },
            canRouteThroughSpark: { canRouteThroughSpark }
        )
    }
}

/// Spark as the sheet sees it, which a test connects and funds.
@Observable
private final class SparkStub: Bitkit.ChannelFreeLightningRail {
    var isReady = true
    nonisolated var readySendableSats: UInt64? {
        MainActor.assumeIsolated { isReady ? Bitkit.ChannelFreeRailFees.sendableSats(balanceSats: balanceSats) : nil }
    }

    var balanceSats: UInt64 = 100_000

    func receive(amountSats _: UInt64?, description _: String, expirySecs _: UInt32) async throws -> String {
        throw CancellationError()
    }

    func send(
        bolt11 _: String, sats _: UInt64?, maxFeeSats _: UInt64?, recheckBeforeSubmission _: @escaping () async throws -> Void,
        beforeSubmission _: @escaping () throws -> Void
    ) async throws -> PaymentHash {
        throw CancellationError()
    }

    func estimateRoutingFees(bolt11 _: String, amountSats _: UInt64?) async throws -> UInt64 {
        0
    }

    func lightningPayments() async throws -> [Bitkit.ChannelFreeRailPayment] {
        []
    }

    func hasSynced(after _: UInt64?) async -> Bool {
        true
    }

    func lightningSendStatus(bolt11 _: String) async throws -> LDKNode.PaymentStatus? {
        nil
    }

    func mayPayBySparkTransfer(bolt11 _: String, sats _: UInt64?) async throws -> Bool {
        false
    }

    func latestSendNumber(paymentHash _: String) -> Int {
        -1
    }

    func hasKeyedSend(paymentHash _: String) -> Bool {
        false
    }

    func hasReturnedSend(paymentHash _: String, after _: Int) async -> Bool {
        false
    }
}

private final class NoopWatcher: OnChainWatcherServicing, @unchecked Sendable {
    func startWatcher(params _: WatcherParams, listener _: EventListener) async throws {}
    func stopWatcher(watcherId _: String) throws {}
    func stopAllWatchers() {}
}

private final class ScanPromptState: ObservableObject {
    var onNodeChange: ((NodeLifecycleState) -> Void)?
    @Published var isPresented = false
    @Published var isSendMounted = true
}
