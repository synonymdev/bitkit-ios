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
                ScanPaymentState(spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 1_000_000)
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

    /// A contact's payment stays on Confirm while savings are waited for, so their answer can come under its swipe.
    func testSavingsKnownUnderASwipeFromSpendingAreDecidedWhenItEnds() async throws {
        enum Moment: CaseIterable { case firstSync, endOfWait }
        enum End: CaseIterable { case cancelled, failed, paid, closed }
        for moment in Moment.allCases {
            for end in End.allCases {
                try await checkSavingsKnownUnderASwipe(name: "\(moment), \(end)", waits: moment == .endOfWait) { @MainActor flow, app, sheets in
                    @MainActor func isDecided() -> Bool {
                        app.scannedLightningInvoice == nil
                    }
                    switch end {
                    case .cancelled:
                        flow.navigationPath = []
                        flow.runningConfirmSwipes = 0
                        await eventually("\(moment): a cancelled swipe ends the deferral") { isDecided() }
                    case .failed:
                        flow.navigationPath = [.failure(SendFailureContext(error: CancellationError(), retryRoute: .confirm))]
                        flow.runningConfirmSwipes = 0
                        try await Task.sleep(for: .milliseconds(300))
                        XCTAssertFalse(isDecided(), "\(moment): nothing is decided behind the failure")
                        flow.navigationPath = []
                        await eventually("\(moment): Confirm decides after a failure") { isDecided() }
                    case .paid:
                        flow.navigationPath = [.success(paymentId: "paid")]
                        flow.runningConfirmSwipes = 0
                        try await Task.sleep(for: .milliseconds(300))
                        XCTAssertFalse(isDecided(), "\(moment): a paid send is left alone")
                        XCTAssertEqual(flow.navigationPath, [.success(paymentId: "paid")])
                    case .closed:
                        sheets.hideSheet(reason: "Closed under the swipe")
                        XCTAssertFalse(flow.validatesAfterSwipe, "\(moment): a closed sheet keeps no deferral")
                        self.setUnifiedContactTarget(app)
                        flow.navigationPath = []
                        flow.runningConfirmSwipes = 0
                        try await Task.sleep(for: .milliseconds(300))
                        XCTAssertFalse(isDecided(), "\(moment): a closed sheet decides nothing for the next send")
                        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
                    }
                }
            }
        }
    }

    /// The first payment of a subscription stands in for the swipe, which a test can't make. Leaving the PIN screen cancels it.
    func testACancelledPinEndsEveryHoldOfItsSwipe() async throws {
        let settings = SettingsViewModel.shared
        let before = (settings.pinEnabled, settings.requirePinForPayments, settings.useBiometrics, settings.warnWhenSendingOver100)
        addTeardownBlock { @MainActor in
            (settings.pinEnabled, settings.requirePinForPayments, settings.useBiometrics, settings.warnWhenSendingOver100) = before
        }
        (settings.pinEnabled, settings.requirePinForPayments, settings.useBiometrics, settings.warnWhenSendingOver100) = (true, true, false, false)
        let sync = Hold()
        let (app, sheets, _, window, wallet) = makeHost(wallet: .reading(from: FakeOnchainReader()) { await sync.wait() })
        defer {
            sync.release()
            sheets.hideSheet(reason: "Test cleanup")
            app.resetSendState()
            window.isHidden = true
            window.rootViewController = nil
        }
        setUnifiedContactTarget(app)
        app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkytest", isInitialSubscriptionPayment: true)
        wallet.totalLightningSats = 1_000_000
        sheets.showSheet(.send, data: SendConfig(view: .confirm))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        await eventually("the PIN is asked for") { flow.navigationPath.last == .pin && !flow.pinCheckContinuations.isEmpty }
        XCTAssertEqual(flow.runningConfirmSwipes, 1)
        XCTAssertTrue(flow.swipeHoldsSource)
        try await Task.sleep(for: .milliseconds(500))

        flow.navigationPath.removeLast()
        await eventually("the swipe ends") { flow.runningConfirmSwipes == 0 }
        XCTAssertTrue(flow.pinCheckContinuations.isEmpty)
        XCTAssertEqual(flow.confirmSwipeHolds, 0)
        XCTAssertFalse(flow.swipeHoldsSource, "What waits for the swipe can go on")
    }

    private func setUnifiedContactTarget(_ app: AppViewModel) {
        app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkytest")
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "lnbcrt-contact", paymentHash: Data(repeating: 1, count: 32), amountSatoshis: 5000, timestampSeconds: 0,
            expirySeconds: 3600, isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qcontact", amountSatoshis: 5000, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .lightning
    }

    private func checkSavingsKnownUnderASwipe(
        name: String, waits: Bool, end: (SendPresentationState, AppViewModel, SheetViewModel) async throws -> Void
    ) async throws {
        let readiness = OnchainReadinessSource()
        readiness.current.state = waits ? .catchingUp : .ready
        let sync = Hold()
        let (app, sheets, _, window, wallet) = makeHost(
            wallet: .reading(from: FakeOnchainReader(), readiness: readiness) { await sync.wait() }
        )
        defer {
            sync.release()
            sheets.hideSheet(reason: "Test cleanup")
            app.resetSendState()
            window.isHidden = true
            window.rootViewController = nil
        }
        setUnifiedContactTarget(app)
        sheets.showSheet(.send, data: SendConfig(view: .confirm))
        let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
        await eventually("\(name): the send is set up") { flow.didStartSetup && !flow.isSetupPending }

        if waits {
            wallet.hasSyncedOnchainSinceStart = true
            await eventually("\(name): savings are waited for") { flow.savingsWait != nil }
            XCTAssertFalse(flow.hasValidatedAfterSync)
        }
        flow.runningConfirmSwipes = 1
        flow.navigationPath = [.pin]
        try await Task.sleep(for: .milliseconds(100))
        if waits {
            readiness.current.state = .ready
            sync.release()
            await eventually("\(name): the wait ends") { flow.hasEndedSavingsWait }
        } else {
            wallet.hasSyncedOnchainSinceStart = true
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning, "\(name): the swipe keeps its source")
        XCTAssertNotNil(app.scannedLightningInvoice, "\(name): the swipe keeps its invoice")
        XCTAssertNotNil(sheets.sendSheetItem, "\(name): the sheet stays open under the swipe")
        try await end(flow, app, sheets)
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

    func testRemountRetainsOnlyItsPaymentReviewUntilDismissal() async throws {
        let request = try XCTUnwrap(PaykitPaymentRequest(record: PaymentRequestRecord(
            counterparty: "pubkypayee", paymentRequestId: UUID().uuidString,
            localRole: .payer, state: .proposed, proposalStreamItemId: 1,
            proposalOutboundMessageId: nil, proposalOutboundStatus: nil,
            proposalEventId: UUID().uuidString, proposalAppId: "bitkit", proposalRecordedAt: nil,
            payerAppId: nil, executionClaimAppId: nil,
            terms: PaymentRequestTerms(
                amount: PaymentRequestAmount(value: "0.00001", asset: "btc"),
                paymentReference: PaymentReference(text: "pending-review"),
                proposalExpiresAt: nil, recurrence: nil,
                acceptedPaymentEndpointIdentifiers: [PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue],
                paymentEndpoints: nil, requiredAppId: "bitkit", conversion: nil, paymentDeadline: nil,
                metadata: PrivateJsonObject(text: "{}")
            ),
            acceptedEventId: nil, acceptedOutboundStatus: nil, acceptanceRecordedAt: nil, rejectedEventId: nil, rejectedOutboundStatus: nil,
            canceledEventId: nil, canceledOutboundStatus: nil, conversionQuotes: [], paymentProofs: [],
            lastStreamItemId: 1, lastOutboundMessageId: nil, lastOutboundStatus: nil,
            lastEventAt: nil, invalidReason: nil
        ), now: Date()))
        for preparation: IncomingPaykitPaymentRequestPreparation? in [
            nil, IncomingPaykitPaymentRequestPreparation(request: request, session: nil),
        ] {
            let (_, sheets, prompt, window, _) = makeHost(scenePhase: .active)
            let activity = PaykitPaymentActivity.shared
            XCTAssertFalse(activity.shouldDeferRefresh)
            let otherReview = activity.beginReview()
            defer {
                sheets.hideSheet(reason: "Test cleanup")
                activity.endReview(otherReview)
                window.isHidden = true
                window.rootViewController = nil
            }
            sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation))
            try await Task.sleep(for: .seconds(1))
            let flow = try XCTUnwrap(sheets.sendSheetItem?.state)
            let review = try XCTUnwrap(flow.paymentReview)
            XCTAssertEqual(flow.didStartSetup, preparation == nil)
            prompt.isSendMounted = false
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(flow.paymentReview, review)
            prompt.isSendMounted = true
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(flow.paymentReview, review, "Recreated content must not acquire a second review token")
            prompt.isSendMounted = false
            try await Task.sleep(for: .milliseconds(500))
            sheets.hideSheet(reason: "Close unmounted review")
            XCTAssertNil(flow.paymentReview)
            XCTAssertTrue(activity.shouldDeferRefresh, "Closing Send must retain another review's admission")
            activity.endReview(otherReview)
            XCTAssertFalse(activity.shouldDeferRefresh, "Closing the presentation must release its review token")
        }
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
                .environment(PaykitPaymentRequestManager())
                .environment(HwWalletManager())
                .environment(UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw CancellationError() }))
                .environmentObject(app)
                .environmentObject(wallet)
                .environmentObject(SheetViewModel())
                .environmentObject(NavigationViewModel())
                .environmentObject(SettingsViewModel.shared)
                .environmentObject(NetworkMonitor())
                .environmentObject(TagManager())
                .environmentObject(ActivityListViewModel())
                .environmentObject(ContactsManager())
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

    func testEmbeddedSendExitCleansStateWhileSubscriptionRemainsActive() async throws {
        let (app, sheets, prompt, window, _) = makeHost(isEmbedded: true, lnurlPayData: makeLnurlData())
        defer { sheets.hideSheet(reason: "Test cleanup"); window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .seconds(1))
        let presentationID = try XCTUnwrap(sheets.activeSheetConfiguration?.presentationID)
        XCTAssertEqual(app.lnurlPayData?.minSendable, 222_222)
        prompt.isSendMounted = false
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .subscription)
        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, presentationID)
        XCTAssertNil(app.lnurlPayData, "Leaving embedded Send must clean up even while its parent stays open")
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

    private func makeLnurlData() -> LnurlPayData {
        LnurlPayData(uri: "https://example.com/current", callback: "https://example.com/callback",
                     minSendable: 222_222, maxSendable: 222_222, metadataStr: "[]",
                     commentAllowed: nil, allowsNostr: false, nostrPubkey: nil)
    }

    private func makeHost(isEmbedded: Bool = false,
                          lnurlPayData: LnurlPayData? = nil,
                          scenePhase: ScenePhase? = nil,
                          scanPaymentOperations: ScanPaymentOperations? = nil,
                          tags: TagManager? = nil,
                          wallet: WalletViewModel? = nil)
        -> (AppViewModel, SheetViewModel, ScanPromptState, UIWindow, WalletViewModel)
    {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let camera = CameraManager.shared
        let hadCameraPermission = camera.hasPermission
        addTeardownBlock { @MainActor in camera.hasPermission = hadCameraPermission }
        // Keep hosted navigation tests from requesting system camera permission.
        camera.hasPermission = true
        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel(), scanPaymentOperations: scanPaymentOperations)
        if let lnurlPayData {
            app.lnurlPayData = lnurlPayData
            app.selectedWalletToPayFrom = .lightning
        }
        let wallet = wallet ?? WalletViewModel()
        wallet.channelCount = 0
        wallet.channels = []
        Bitkit.SparkManager.shared.isAwaitedForTests = false
        addTeardownBlock { @MainActor in Bitkit.SparkManager.shared.isAwaitedForTests = nil }
        if isEmbedded {
            sheets.showSheet(.subscription)
        }
        let prompt = ScanPromptState()
        let root = SendPresentationHarness(sheets: sheets, prompt: prompt, isEmbedded: isEmbedded)
            .transformEnvironment(\.scenePhase) { value in
                if let scenePhase {
                    value = scenePhase
                }
            }
            .environment(PaykitPaymentRequestManager())
            .environment(HwWalletManager())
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
    var isEmbedded = false
    var body: some View {
        if isEmbedded {
            if prompt.isSendMounted {
                SendSheet(config: SendSheetItem(presentationID: sheets.activeSheetConfiguration?.presentationID,
                                                initialRoute: .lnurlPayConfirm), isEmbedded: true)
                    .environmentObject(sheets)
            }
        } else {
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
}

private final class ScanPromptState: ObservableObject {
    @Published var isPresented = false
    @Published var isSendMounted = true
}
