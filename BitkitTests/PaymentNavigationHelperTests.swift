@testable import Bitkit
import BitkitCore
import struct LDKNode.BestBlock
import struct LDKNode.NodeStatus
import os
import Paykit
import SwiftUI
import UIKit
import XCTest

@MainActor
final class PaymentNavigationHelperTests: XCTestCase {
    private let settings = SettingsViewModel.shared
    private var spendDefaults: UserDefaults!
    private var spendSuiteName: String!
    private var spendStore: QuickPaySpendStore!

    override func setUp() {
        super.setUp()
        // Building a `CurrencyViewModel` syncs the display currency into the shared group.bitkit
        // suite from its initializer, which the widget extension reads.
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        // Snapshot from disk, not from `SettingsViewModel.shared`. Its `@AppStorage` properties do not
        // observe `setPersistentDomain`, so after an earlier suite's `resetToDefaults()` the singleton
        // still reports the defaults — capturing those as "originals" and writing them back in
        // tearDown overwrote the user's values that the domain restore had just put back.
        snapshotAppDefaults(
            "primaryDisplay",
            "cached_fx_rates",
            "enableQuickpay",
            "quickpayAmount",
            "quickpayDailyLimitMultiplier",
            "pinEnabled",
            "requirePinForPayments",
            "usdtPreference"
        )

        spendSuiteName = "PaymentNavigationHelperTests.\(UUID().uuidString)"
        spendDefaults = UserDefaults(suiteName: spendSuiteName)
        spendStore = QuickPaySpendStore(defaults: spendDefaults)

        settings.storeQuickpaySettings(enabled: true, amount: 5, dailyLimitMultiplier: 5)
        guard let encodedRates = try? JSONEncoder().encode([usdRate]) else {
            XCTFail("Failed to encode the QuickPay test exchange rate")
            return
        }
        UserDefaults.standard.set(encodedRates, forKey: "cached_fx_rates")
    }

    override func tearDown() {
        // No settings restored here: teardown blocks run before this, so writing the singleton's
        // values back would land on top of the snapshot's restore.
        spendDefaults.removePersistentDomain(forName: spendSuiteName)
        spendDefaults = nil
        spendStore = nil
        super.tearDown()
    }

    func testPaymentPinDoesNotChangeEligibleQuickpayRoute() {
        settings.pinEnabled = true
        settings.requirePinForPayments = true

        XCTAssertEqual(sendRoute(for: appWithEligibleInvoice), .quickpay)
    }

    func testContactPaymentErrorsDoNotExposeSdkDetails() {
        for error: Error in [
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "private request failed")),
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "blocked")),
            WalletError.Storage(failure: .Unknown),
        ] {
            XCTAssertEqual(PaymentNavigationHelper.contactPaymentErrorDescription(error), t("other__try_again"))
            XCTAssertEqual(PaymentNavigationHelper.contactPaymentErrorDescription(Bitkit.AppError(error: error)), t("other__try_again"))
        }
        XCTAssertNil(PaymentNavigationHelper.contactPaymentErrorDescription(CancellationError()))
        XCTAssertNil(PaymentNavigationHelper.contactPaymentErrorDescription(Bitkit.AppError(error: CancellationError())))
        let error = PaykitRequestsError.invalidPublicKey
        XCTAssertEqual(PaymentNavigationHelper.contactPaymentErrorDescription(error), error.localizedDescription)
    }

    func testContactPaymentDoesNotClaimAfterDismissalStartsBeforeTheSheetBindingClears() async throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.receive, data: ReceiveConfig(view: .requestOrPay(publicKey: "pubkycontact")))
        let presentation = try XCTUnwrap(sheets.receiveSheetItem)
        let resolution = ContactPaymentGate()
        let app = contactPayApp(sheets: sheets) { _ in
            XCTFail("A dismissed payment should not reach the decoder")
            return self.contactPayInvoice
        }
        let view = RequestOrPayView(publicKey: "pubkycontact", presentationID: presentation.id, isCurrentRoute: { true }) { _ in }
            .environmentObject(app)
            .environmentObject(ContactsManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(settings)
            .environmentObject(sheets)
            .environmentObject(WalletViewModel())
            .environment(HwWalletManager())
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previousKeyWindow = scene.keyWindow
        let root = UIViewController()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        let host = ContactPaySheetHost(rootView: view)
        host.modalPresentationStyle = .pageSheet
        let shown = expectation(description: "UIKit sheet is visible")
        root.present(host, animated: false) { shown.fulfill() }
        await fulfillment(of: [shown], timeout: 3)
        host.view.layoutIfNeeded()
        let probe = try XCTUnwrap(contactPayDismissalProbe(in: host), "Request or Pay should install its dismissal probe")
        let isCurrentSheet = { probe.canOpenPayment(in: sheets, presentationID: presentation.id) }
        guard isCurrentSheet() else {
            XCTFail("The probe should be attached to a visible sheet")
            return
        }

        let pay = Task {
            await openContactPayment(app: app, isCurrent: isCurrentSheet) {
                await resolution.suspend()
                return self.contactPayResult
            } present: { _, _ in
                XCTFail("A dismissing sheet must not open Send")
            }
        }
        await resolution.waitUntilSuspended()
        let dismissalStarted = expectation(description: "UIKit started dismissal")
        host.onWillDisappear = {
            XCTAssertEqual(sheets.receiveSheetItem?.id, presentation.id)
            XCTAssertTrue(probe.viewIfLoaded?.window === window)
            XCTAssertFalse(isCurrentSheet())
            dismissalStarted.fulfill()
            resolution.resume()
        }
        let dismissed = expectation(description: "UIKit finished dismissal")
        host.dismiss(animated: true) { dismissed.fulfill() }
        await fulfillment(of: [dismissalStarted], timeout: 3)
        resolution.resume() // Let the task finish even if UIKit never calls the callback.
        await pay.value
        await fulfillment(of: [dismissed], timeout: 3)

        XCTAssertFalse(isCurrentSheet())
        XCTAssertEqual(sheets.receiveSheetItem?.id, presentation.id)
        XCTAssertNil(app.contactPaymentContext)
        XCTAssertFalse(app.hasSendPaymentTarget)
    }

    func testAContactPickedOnAScreenLeftSinceOpensAndSaysNothing() async {
        let leaves: [(String, (AppViewModel, SheetViewModel, NavigationViewModel) -> Void)] = [
            ("locked", { app, _, _ in app.noteAppLocked() }),
            ("another screen", { _, _, navigation in navigation.navigateBack() }),
            ("back on it", { _, _, navigation in
                navigation.navigateBack()
                navigation.navigate(.contacts)
            }),
            ("another sheet", { _, sheets, _ in sheets.showSheet(.receive) }),
            ("signed out", { _, _, _ in ToastWindowManager.shared.removePaymentToasts() }),
        ]
        defer { ToastWindowManager.shared.hideToast() }

        for (name, leave) in leaves {
            for isPayable in [true, false] {
                ToastWindowManager.shared.hideToast()
                let sheets = SheetViewModel()
                let navigation = NavigationViewModel()
                navigation.navigate(.contacts)
                let app = contactPayApp(sheets: sheets) { _ in self.contactPayInvoice }

                await openContactPayment(
                    app: app,
                    isCurrent: PaymentNavigationHelper.contactPickCheck(app: app, sheets: sheets, visit: { navigation.pathGeneration })
                ) {
                    leave(app, sheets, navigation)
                    return isPayable ? self.contactPayResult : .failure(messageKey: "slashtags__error_pay_empty_msg")
                } present: { _, _ in
                    XCTFail("\(name): opened Send")
                }

                XCTAssertNil(ToastWindowManager.shared.currentToast, name)
                XCTAssertNil(app.contactPaymentContext, name)
            }
        }
    }

    /// Also when it waits behind how an earlier payment ended.
    func testWhyAContactCantBePaidGoesWithTheIdentity() async {
        let app = contactPayApp(sheets: SheetViewModel()) { _ in self.contactPayInvoice }
        for waits in [false, true] {
            await hideToasts()
            if waits {
                PaykitAppOutcomeEffects.show(.contactPaymentFailed)
            }
            await openContactPayment(app: app) {
                .failure(messageKey: "usdt__error_pending")
            } present: { _, _ in
                XCTFail("Opened Send")
            }
            let shown = ToastWindowManager.shared.currentToast?.description
            XCTAssertEqual(shown, t(waits ? "wallet__payment_request_failed" : "usdt__error_pending"))

            ToastWindowManager.shared.removePaymentToasts()

            let left = await hideToasts()
            XCTAssertEqual(left, [], "waits: \(waits)")
        }
    }

    func testAContactPickedOnTheScreenStillShownOpens() async {
        let sheets = SheetViewModel()
        let navigation = NavigationViewModel()
        let app = contactPayApp(sheets: sheets) { _ in self.contactPayInvoice }
        var opened: [SendRoute] = []

        await openContactPayment(
            app: app,
            isCurrent: PaymentNavigationHelper.contactPickCheck(app: app, sheets: sheets, visit: { navigation.pathGeneration })
        ) {
            self.contactPayResult
        } present: { route, _ in
            opened.append(route)
        }

        XCTAssertEqual(opened, [.amount])
    }

    func testReplacingSheetDuringContactDecodeLetsRetryOpenOnceBeforeOldDecoderReturns() async throws {
        let sheets = SheetViewModel()
        let receive = ReceiveConfig(view: .requestOrPay(publicKey: "pubkycontact"))
        sheets.showSheet(.receive, data: receive)
        let first = try XCTUnwrap(sheets.receiveSheetItem)
        let decode = ContactPaymentGate()
        var decodeCount = 0
        let app = contactPayApp(sheets: sheets) { _ in
            decodeCount += 1
            if decodeCount == 1 {
                await decode.suspend()
            }
            return self.contactPayInvoice
        }
        let pay = Task {
            await openContactPayment(app: app, isCurrent: {
                sheets.receiveSheetItem?.id == first.id
            }) {
                self.contactPayResult
            } present: { _, _ in
                XCTFail("The old sheet must not open Send")
            }
        }
        await decode.waitUntilSuspended()

        sheets.receiveSheetItem = nil
        sheets.showSheet(.receive, data: receive)
        let second = try XCTUnwrap(sheets.receiveSheetItem)
        XCTAssertNotEqual(first.id, second.id)

        var openedRoutes: [SendRoute] = []
        for _ in 0 ..< 2 {
            await openContactPayment(app: app, isCurrent: {
                sheets.receiveSheetItem?.id == second.id
            }) {
                self.contactPayResult
            } present: { route, context in
                XCTAssertTrue(app.ownsContactPaymentContext(context))
                openedRoutes.append(route)
            }
        }
        XCTAssertEqual(openedRoutes, [.amount])
        XCTAssertTrue(app.hasSendPaymentTarget)
        XCTAssertEqual(decodeCount, 2, "The duplicate claim should never start another decode")
        let retryContext = app.contactPaymentContext
        let retryGeneration = app.sendStateGeneration

        decode.resume()
        await pay.value

        XCTAssertEqual(sheets.receiveSheetItem?.id, second.id)
        XCTAssertTrue(try app.ownsContactPaymentContext(XCTUnwrap(retryContext)))
        XCTAssertEqual(app.sendStateGeneration, retryGeneration)
        XCTAssertTrue(app.hasSendPaymentTarget)
    }

    func testStaleContactDecodeDoesNotResetNewerPayment() async throws {
        let sheets = SheetViewModel()
        let decode = ContactPaymentGate()
        var decodeCount = 0
        let app = contactPayApp(sheets: sheets) { _ in
            decodeCount += 1
            if decodeCount == 1 {
                await decode.suspend()
            }
            return self.contactPayInvoice
        }
        let pay = Task {
            await openContactPayment(app: app) {
                self.contactPayResult
            } present: { _, _ in
                XCTFail("A stale contact claim must not open Send")
            }
        }
        await decode.waitUntilSuspended()

        try await app.handleScannedData(contactPayAddress)
        let replacement = ContactPaymentContext(publicKey: "next-contact")
        XCTAssertTrue(app.claimContactPaymentContext(replacement))
        let replacementGeneration = app.sendStateGeneration
        decode.resume()
        await pay.value

        XCTAssertTrue(app.ownsContactPaymentContext(replacement))
        XCTAssertEqual(app.sendStateGeneration, replacementGeneration)
        XCTAssertTrue(app.hasSendPaymentTarget)
    }

    func testARequestOpenedWhileSendReadsAnotherPaymentIsNotCalledGone() async throws {
        let decode = ContactPaymentGate()
        let app = contactPayApp(sheets: SheetViewModel()) { _ in
            await decode.suspend()
            return self.contactPayInvoice
        }
        let read = Task { try await app.handleScannedData(contactPayAddress) }
        await decode.waitUntilSuspended()

        XCTAssertEqual(try openRequest(in: app).obstacle, .refused)

        decode.resume()
        try await read.value
        XCTAssertNil(try openRequest(in: app).obstacle, "It opens once Send is free")
    }

    func testARequestWithNoWayToPayItLeftIsCalledGone() throws {
        let app = contactPayApp(sheets: SheetViewModel()) { _ in self.contactPayInvoice }
        XCTAssertEqual(try openRequest(in: app, destinations: []).obstacle, .unavailable)
        XCTAssertNil(app.contactPaymentContext, "Send stays free")
    }

    /// The server of an LNURL may never answer, and nothing ends its read.
    func testARequestClosedWhileItIsReadOpensAgain() async throws {
        let decode = ContactPaymentGate()
        let app = contactPayApp(sheets: SheetViewModel()) { _ in
            await decode.suspend()
            return self.contactPayInvoice
        }
        let closed = try openRequest(in: app)
        let read = Task { try await app.handleScannedData(contactPayAddress, claimedContactPaymentContext: closed.context) }
        await decode.waitUntilSuspended()
        closed.preparation.clear()
        closed.preparation.releaseSend(app: app, wallet: WalletViewModel(), speed: .normal)

        let reopened = try openRequest(in: app)
        XCTAssertNil(reopened.obstacle)

        decode.resume()
        _ = await read.result
        XCTAssertTrue(app.ownsContactPaymentContext(reopened.context))
        XCTAssertNil(app.scannedOnchainInvoice, "The closed one's answer is not for this one")
    }

    /// As the app reads a request. One that was left meanwhile gives no obstacle, so it opens by itself again.
    func testWhatIsNoPaymentTakesSendsPlaceOnlyWhileTheRequestIsStillThere() async throws {
        let node = Bitkit.LightningService.shared
        let status = node.status
        defer { node.setCachedStatusForTesting(status) }
        node.setCachedStatusForTesting(NodeStatus(
            isRunning: true, currentBestBlock: BestBlock(blockHash: String(repeating: "0", count: 64), height: 0),
            latestLightningWalletSyncTimestamp: nil, latestOnchainWalletSyncTimestamp: nil, latestFeeRateCacheUpdateTimestamp: nil,
            latestRgsSnapshotTimestamp: nil, latestPathfindingScoresSyncTimestamp: nil, latestNodeAnnouncementBroadcastTimestamp: nil,
            latestChannelMonitorArchivalHeight: nil
        ))
        for isLeft in [false, true] {
            let sheets = SheetViewModel()
            var isCurrent = true
            let app = contactPayApp(sheets: sheets) {
                isCurrent = !isLeft
                return .nodeId(url: $0, network: .regtest)
            }
            let (context, preparation, obstacle) = try openRequest(in: app, destinations: [destination(PaykitBitcoin.lightningLnurl, "node")])
            XCTAssertNil(obstacle)
            sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation))

            do {
                try await app.handleScannedData("node", claimedContactPaymentContext: context, isCurrentScan: { isCurrent })
                XCTAssertFalse(isLeft)
            } catch {
                XCTAssertTrue(isLeft)
                XCTAssertNil(PaymentRequestObstacle(opening: error))
            }

            XCTAssertEqual(preparation.ownsSheet(sheets), isLeft, "left: \(isLeft)")
        }
    }

    private func openRequest(
        in app: AppViewModel, destinations: [PaykitDestination]? = nil
    ) throws -> (context: ContactPaymentContext, preparation: PaymentRequestPreparation, obstacle: PaymentRequestObstacle?) {
        let context = requestContext(destinations ?? [destination(onchainEndpoint, contactPayAddress)])
        let preparation = try PaymentRequestPreparation(request: XCTUnwrap(context.incomingPaymentRequest), identity: nil)
        return (context, preparation, preparation.claimSend(for: context, app: app))
    }

    func testAnAbandonedManualContinueLeavesTheReplacementRecipient() async throws {
        let abandoned = "bcrt1qabandonedmanualrecipient"
        let replacement = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: { ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 100_000,
                                          totalLightningBalanceSats: 0, hasChannels: false, hasUsableChannels: false) },
                canSendLightning: { _ in false },
                decodeInvoice: { uri in
                    .onChain(invoice: OnChainInvoice(
                        address: uri, amountSatoshis: uri == abandoned ? 111 : 222, label: nil, message: nil, params: nil
                    ))
                }
            )
        )
        // Continue on Manual, then Back before its fee lookup returns
        let visit = SendEnterManuallyView.Visit()
        let pathAtContinue: [SendRoute] = [.manual]
        visit.isShowing = false
        // Paste on Send options opens the replacement's Confirm
        app.scannedOnchainInvoice = OnChainInvoice(address: replacement, amountSatoshis: 222, label: nil, message: nil, params: nil)
        let path: [SendRoute] = [.confirm]
        let replacementGeneration = app.sendStateGeneration

        // The old Continue resumes and scans with the visit check it now carries
        do {
            try await app.handleScannedData(abandoned, isCurrentScan: {
                SendEnterManuallyView.continueOwnsVisit(
                    isShowing: visit.isShowing, pathAtContinue: pathAtContinue, path: path, continuedRecipient: abandoned,
                    recipient: abandoned
                )
            })
            XCTFail("An abandoned Manual Continue must not scan")
        } catch is CancellationError {}

        XCTAssertEqual(app.scannedOnchainInvoice?.address, replacement)
        XCTAssertEqual(app.scannedOnchainInvoice?.amountSatoshis, 222)
        XCTAssertEqual(app.sendStateGeneration, replacementGeneration)
    }

    func testLockCheckTurnsFalseOnceTheAppLocks() {
        let app = AppViewModel()
        let isBeforeLock = app.lockCheck()
        XCTAssertTrue(isBeforeLock())
        app.noteAppLocked()
        XCTAssertFalse(isBeforeLock(), "Work started before the lock must drop its result")
        XCTAssertTrue(app.lockCheck()())
    }

    func testQuickpayChosenBeforeALockWaitsForReview() {
        let app = appWithEligibleInvoice
        let session = QuickPayPaymentCoordinator.SessionID(presentationID: UUID(), sendStateGeneration: UUID(), attempt: 0)
        let coordinator = QuickPayPaymentCoordinator(store: spendStore, sendBolt11: { _ in "" }, listRows: { [] })
        XCTAssertEqual(sendRoute(for: app), .quickpay)
        XCTAssertTrue(SendQuickpay.startsAutomatically(app: app, sessionID: session, coordinator: coordinator))

        // The Send sheet waits for the node, and the app locks and unlocks before the QuickPay screen appears.
        app.noteAppLocked()
        XCTAssertFalse(SendQuickpay.startsAutomatically(app: app, sessionID: session, coordinator: coordinator))

        // A request routed after the unlock starts as usual.
        XCTAssertEqual(sendRoute(for: app), .quickpay)
        XCTAssertTrue(SendQuickpay.startsAutomatically(app: app, sessionID: session, coordinator: coordinator))
    }

    func testAHeldSheetKeepsANewQuickpayFromStartingButNotATrackedOne() throws {
        let hash = "aabbccdd"
        let rates = QuickPaySpendRates.live(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        let coordinator = QuickPayPaymentCoordinator(store: spendStore, sendBolt11: { _ in hash }, listRows: { [] })
        let session = QuickPayPaymentCoordinator.SessionID(presentationID: UUID(), sendStateGeneration: UUID(), attempt: 0)
        let app = appWithInvoice(paymentHash: hash)

        XCTAssertTrue(SendQuickpay.waitsForHold(isHeld: true, app: app, sessionID: session, coordinator: coordinator))
        XCTAssertFalse(SendQuickpay.waitsForHold(isHeld: false, app: app, sessionID: session, coordinator: coordinator))

        // A rescan of a payment in progress replays its status while the sheet waits.
        XCTAssertNotNil(try spendStore.reserveBound(paymentHash: hash, amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertFalse(SendQuickpay.waitsForHold(isHeld: true, app: app, sessionID: session, coordinator: coordinator))
    }

    func testARescanOfATrackedPaymentOnlyReplaysIt() throws {
        let hash = "aabbccdd"
        let rates = QuickPaySpendRates.live(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        let coordinator = QuickPayPaymentCoordinator(store: spendStore, sendBolt11: { _ in "" }, listRows: { [] })
        let session = QuickPayPaymentCoordinator.SessionID(presentationID: UUID(), sendStateGeneration: UUID(), attempt: 0)
        let app = appWithInvoice(paymentHash: hash)
        XCTAssertFalse(SendQuickpay.isRecoveryOnly(app: app, sessionID: session, coordinator: coordinator))

        // Tracked when the start runs, held or not: should it end before the coordinator reads it, nothing new is sent
        XCTAssertNotNil(try spendStore.reserveBound(paymentHash: hash, amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertTrue(SendQuickpay.isRecoveryOnly(app: app, sessionID: session, coordinator: coordinator))
    }

    func testATrackedQuickpayCountsAsSubmittedSoTheSheetDoesNotHideIt() throws {
        let hash = "aabbccdd"
        let rates = QuickPaySpendRates.live(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        let coordinator = QuickPayPaymentCoordinator(store: spendStore, sendBolt11: { _ in hash }, listRows: { [] })
        let session = QuickPayPaymentCoordinator.SessionID(presentationID: UUID(), sendStateGeneration: UUID(), attempt: 0)
        XCTAssertFalse(SendSheet.hasQuickPayStarted(sessionID: session, paymentHash: hash, coordinator: coordinator))

        XCTAssertNotNil(try spendStore.reserveBound(paymentHash: hash, amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertTrue(SendSheet.hasQuickPayStarted(sessionID: session, paymentHash: hash, coordinator: coordinator))
        XCTAssertFalse(SendSheet.hasQuickPayStarted(sessionID: session, paymentHash: "", coordinator: coordinator))
    }

    func testEligibleInvoiceUsesQuickpayUnderDailyCap() {
        XCTAssertEqual(sendRoute(for: appWithEligibleInvoice), .quickpay)
    }

    func testSuppressedRequestNeverChoosesQuickpay() {
        let app = appWithEligibleInvoice
        let scanID = UUID()
        // A Bluetooth request routes with QuickPay suppressed: the payer reviews it.
        app.suppressQuickPay(scanID)
        XCTAssertNotEqual(sendRoute(for: app), .quickpay)
        app.releaseQuickPaySuppression(scanID)
        XCTAssertEqual(sendRoute(for: app), .quickpay)
    }

    func testAnInvoiceThatMayHaveBeenSentIsReviewedNotPaidByQuickpay() async {
        for wasSent in [true, nil] {
            let app = AppViewModel(
                sheetViewModel: SheetViewModel(),
                navigationViewModel: NavigationViewModel(),
                scanPaymentOperations: ScanPaymentOperations(
                    state: { ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 0,
                                              hasChannels: false, hasUsableChannels: false) },
                    canSendLightning: { _ in false },
                    wasSent: { _, _ in wasSent }
                )
            )
            app.scannedLightningInvoice = appWithEligibleInvoice.scannedLightningInvoice
            app.scannedOnchainInvoice = OnChainInvoice(address: contactPayAddress, amountSatoshis: 0, label: nil, message: nil, params: nil)
            app.selectedWalletToPayFrom = .lightning
            XCTAssertEqual(sendRoute(for: app), .quickpay)

            let stays = await app.staysOnLightning()

            XCTAssertTrue(stays)
            XCTAssertEqual(sendRoute(for: app), .confirm, "\(String(describing: wasSent))")
        }
    }

    func testSkipsQuickpayWhenDailySpendCapIsExceeded() throws {
        let rates = QuickPaySpendRates.live(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        for i in 0 ..< 5 {
            XCTAssertNotNil(
                try spendStore.reserveBound(
                    paymentHash: "cap\(i)",
                    amountSats: 5000,
                    enabled: true,
                    thresholdUsd: 5,
                    multiplier: 5,
                    rates: rates
                )
            )
        }

        XCTAssertEqual(sendRoute(for: appWithEligibleInvoice), .confirm)
    }

    func testAllowsQuickpayWhenSpendPlusAmountEqualsDailyCap() throws {
        let rates = QuickPaySpendRates.live(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        for i in 0 ..< 4 {
            XCTAssertNotNil(
                try spendStore.reserveBound(paymentHash: "under\(i)", amountSats: 5000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates)
            )
        }
        XCTAssertNotNil(
            try spendStore.reserveBound(paymentHash: "under4", amountSats: 4000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates)
        )

        XCTAssertEqual(sendRoute(for: appWithEligibleInvoice), .quickpay)
    }

    func testUsesQuickpayWhenHashIsAlreadyOpenEvenIfDisabled() throws {
        settings.storeQuickpaySettings(enabled: false)
        let hash = "aabbccdd"
        XCTAssertNotNil(
            try spendStore.reserveBound(
                paymentHash: hash,
                amountSats: 1000,
                enabled: true,
                thresholdUsd: 5,
                multiplier: 5,
                rates: QuickPaySpendRates.live(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            )
        )
        let coordinator = QuickPayPaymentCoordinator(store: spendStore, sendBolt11: { _ in hash }, listRows: { [] })

        XCTAssertEqual(sendRoute(for: appWithInvoice(paymentHash: hash), coordinator: coordinator), .quickpay)
    }

    func testRescanOfAnOpenQuickpayAfterALockStaysOnRecovery() throws {
        settings.storeQuickpaySettings(enabled: false)
        let hash = "aabbccdd"
        let rates = QuickPaySpendRates.live(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        XCTAssertNotNil(try spendStore.reserveBound(paymentHash: hash, amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        let coordinator = QuickPayPaymentCoordinator(store: spendStore, sendBolt11: { _ in hash }, listRows: { [] })
        let app = appWithInvoice(paymentHash: hash)
        // A new Send presentation for the rescanned invoice, so a session the coordinator has not seen.
        let session = QuickPayPaymentCoordinator.SessionID(presentationID: UUID(), sendStateGeneration: UUID(), attempt: 0)
        XCTAssertEqual(sendRoute(for: app, coordinator: coordinator), .quickpay)

        // The app locks while the new Send sheet waits for the node.
        app.noteAppLocked()

        XCTAssertTrue(
            SendQuickpay.startsAutomatically(app: app, sessionID: session, coordinator: coordinator),
            "The payment in progress must replay its status, not ask to pay again"
        )
        settings.storeQuickpaySettings(enabled: true)
        let newInvoice = appWithInvoice(paymentHash: "eeff0011")
        XCTAssertEqual(sendRoute(for: newInvoice, coordinator: coordinator), .quickpay)
        newInvoice.noteAppLocked()
        XCTAssertFalse(SendQuickpay.startsAutomatically(app: newInvoice, sessionID: session, coordinator: coordinator))
    }

    func testUsesQuickpayWhenHashIsOpenEvenIfDailyCapIsExceeded() throws {
        settings.storeQuickpaySettings(dailyLimitMultiplier: 1)
        let rates = QuickPaySpendRates.live(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        let hash = "aabbccdd"
        XCTAssertNotNil(try spendStore.reserveBound(paymentHash: hash, amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 1, rates: rates))
        XCTAssertNotNil(
            try spendStore.reserveBound(paymentHash: "cap0", amountSats: 4000, enabled: true, thresholdUsd: 5, multiplier: 1, rates: rates)
        )
        let coordinator = QuickPayPaymentCoordinator(store: spendStore, sendBolt11: { _ in hash }, listRows: { [] })

        XCTAssertEqual(sendRoute(for: appWithInvoice(paymentHash: hash), coordinator: coordinator), .quickpay)
    }

    func testContactPaymentSkipsQuickpayEvenWhenHashIsOpen() throws {
        let hash = "c0c0c0c0"
        XCTAssertNotNil(
            try spendStore.reserveBound(
                paymentHash: hash,
                amountSats: 1000,
                enabled: true,
                thresholdUsd: 5,
                multiplier: 5,
                rates: QuickPaySpendRates.live(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            )
        )
        let coordinator = QuickPayPaymentCoordinator(store: spendStore, sendBolt11: { _ in hash }, listRows: { [] })
        let app = appWithInvoice(paymentHash: hash)

        XCTAssertEqual(
            PaymentNavigationHelper.contactPaymentRoute(
                app: app,
                currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                settings: settings,
                spendStore: spendStore,
                coordinator: coordinator
            ),
            .confirm
        )
    }

    func testIncomingRequestWithAmountlessLightningInvoiceOpensConfirm() {
        let app = appWithInvoice(paymentHash: "incoming", amountSatoshis: 0)
        app.contactPaymentContext = requestContext([destination(PaykitBitcoin.lightningBolt11, "test-invoice")])

        XCTAssertEqual(contactPaymentRoute(for: app), .confirm)
    }

    func testIncomingRequestWithAmountlessOnchainInvoiceOpensConfirm() {
        let app = appWithOnchainInvoice(amountSatoshis: 0)
        app.contactPaymentContext = requestContext([destination(onchainEndpoint, "bcrt1qexample")])

        XCTAssertEqual(contactPaymentRoute(for: app), .confirm)
    }

    func testFixedDollarRequestPreparesExactBitcoinTermsForConfirmation() async throws {
        let context = requestContext([destination(onchainEndpoint, contactPayAddress, sats: 2500)], amount: Amount(asset: "usd", value: "2.50"))
        for enabled in [false, true] {
            settings.usdtPreference = enabled ? .enabled : .disabled
            let app = AppViewModel()
            XCTAssertTrue(app.claimContactPaymentContext(context))
            try await app.handleScannedData(contactPayAddress, claimedContactPaymentContext: context)

            XCTAssertEqual(app.paykitPaymentTerms?.units, 2500)
            XCTAssertEqual(app.paykitReviewedAmount, app.paykitPaymentTerms?.price)
            XCTAssertEqual(contactPaymentRoute(for: app), .confirm)
            XCTAssertFalse(app.paykitUsesUsdt)
            let send = PaykitSend(context: context)
            XCTAssertNoThrow(try send.plan(rail: .onchain, sats: 2500, destination: app.paykitDestination))
            XCTAssertThrowsError(try send.plan(rail: .onchain, sats: 2501, destination: app.paykitDestination))
            app.resetSendState()
            XCTAssertNil(app.paykitPaymentTerms)
            XCTAssertNil(app.paykitReviewedAmount)
        }
    }

    func testQuotedLnurlRequestKeepsFundingSelectionWhenSavingsIsAvailable() {
        settings.usdtPreference = .disabled
        let lnurl = destination(PaykitBitcoin.lightningLnurl, "https://example.com/pay", sats: 2500)
        let onchain = destination(onchainEndpoint, "bcrt1qexample", sats: 5000)
        for offersSavings in [false, true] {
            let app = AppViewModel()
            app.contactPaymentContext = requestContext(offersSavings ? [lnurl, onchain] : [lnurl], amount: Amount(asset: "usd", value: "2.50"))
            app.lnurlPayData = LnurlPayData(
                uri: "https://example.com/pay", callback: "https://example.com/callback",
                minSendable: 1000, maxSendable: 100_000_000,
                metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
            )
            app.selectedWalletToPayFrom = .lightning
            app.paykitPaymentTerms = app.paykitDestination
            app.paykitReviewedAmount = app.paykitPaymentTerms?.price
            XCTAssertEqual(app.paykitReviewedAmount?.atomic, 2500)
            if offersSavings {
                app.scannedOnchainInvoice = OnChainInvoice(
                    address: "bcrt1qexample", amountSatoshis: 0, label: nil, message: nil, params: nil
                )
                XCTAssertEqual(app.paykitDestination(for: .onchain)?.units, 5000)
            }
            XCTAssertEqual(contactPaymentRoute(for: app), offersSavings ? .amount : .lnurlPayConfirm)
        }
    }

    func testDollarRequestOffersAssetSelectionOnlyWhenUsdtIsEnabled() async throws {
        let context = requestContext(
            [destination(onchainEndpoint, contactPayAddress, sats: 2500), usdtDestination], amount: Amount(asset: "usd", value: "2.50")
        )
        for enabled in [false, true] {
            settings.usdtPreference = enabled ? .enabled : .disabled
            let app = AppViewModel()
            XCTAssertTrue(app.claimContactPaymentContext(context))
            try await app.handleScannedData(contactPayAddress, claimedContactPaymentContext: context)
            XCTAssertEqual(contactPaymentRoute(for: app), enabled ? .amount : .confirm)
            XCTAssertEqual(app.paykitPaymentTerms == nil, enabled)
        }
    }

    func testABitcoinRequestPaidInUsdtIsReviewedAndPaidForTheUsdtItsRateGives() async throws {
        settings.usdtPreference = .enabled
        for others in [[], [destination(onchainEndpoint, contactPayAddress, sats: 2500)]] {
            let context = requestContext(others + [usdtDestination], amount: PaykitBitcoin.amount(sats: 2500))
            let app = AppViewModel()
            XCTAssertTrue(app.claimContactPaymentContext(context))
            try await app.handleScannedData(PaykitDestination.paymentRequest(from: context.destinations), claimedContactPaymentContext: context)

            XCTAssertEqual(contactPaymentRoute(for: app), .amount)
            XCTAssertEqual(app.paykitUsesUsdt, others.isEmpty)
            app.paykitUsesUsdt = true
            XCTAssertEqual(app.paykitDestination?.price, PaykitAmount(asset: .usdt, atomic: 2_500_000))
            let send = PaykitSend(context: context)
            XCTAssertEqual(try send.plan(usdt: usdtQuote(units: 2_500_000)).usdtUnits, 2_500_000)
            XCTAssertThrowsError(try send.plan(usdt: usdtQuote(units: 2500)), "The sats asked for are never paid as USDT units")
        }
    }

    /// Paykit gives no price once the payee's rate expired, or when the payee set none.
    func testDollarRequestWithoutARateOpensRateReview() async throws {
        settings.usdtPreference = .disabled
        let dollars = Amount(asset: "usd", value: "2.50")
        let unpriced = PaykitDestination(
            appId: Data([4]), endpoint: onchainEndpoint, payload: contactPayAddress, payloadHash: Data([5]), amount: dollars
        )
        let context = requestContext([unpriced], amount: dollars)
        let app = AppViewModel()
        XCTAssertTrue(app.claimContactPaymentContext(context))
        try await app.handleScannedData(contactPayAddress, claimedContactPaymentContext: context)
        XCTAssertNil(app.paykitPaymentTerms)
        XCTAssertNil(app.paykitReviewedAmount)
        XCTAssertEqual(contactPaymentRoute(for: app), .amount)
    }

    func testRequestForAFractionOfASatOpensItsInvoice() async throws {
        settings.usdtPreference = .disabled
        // Asks for 500.5 sats.
        let invoice =
            "lnbcrt5005000p1p4d5kcvpp5ldcnltt7re50tv7a7jjxv0nzh9xl3e3ktuxqzf09nh2tgxdqdnmssp5xzj6kuaug34a3aqgdvnqge85vdhy9rmsvxnq8s5wpct0u2fxe49shp5plegz60wa3rk9cxru5wtzfdxq32hh50rga6aa6eeh2gl6q0z9g8qxqrrsscqpj9qyysgqt6m4mumhw8emmnw9rcrfhazxk9pewm30yyhhf9ynzl039jwt5xfn4u3n79m6z77pteygwqs57qljk26ztlm27jr5644zfm8spp3yvvqqhv2z5w"
        let priced = PaykitDestination(
            appId: Data([4]), endpoint: PaykitBitcoin.lightningBolt11, payload: invoice, payloadHash: Data([5]),
            amount: Amount(asset: PaykitBitcoin.asset, value: "0.000005005")
        )
        let context = requestContext([priced], amount: priced.amount)
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: { ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 0,
                                          totalLightningBalanceSats: 10000, hasChannels: true, hasUsableChannels: true) },
                canSendLightning: { $0 <= 10000 },
                decodeInvoice: {
                    guard case var .lightning(decoded) = try await decode(invoice: $0) else { throw PaykitAmountError.invalidAmount }
                    decoded.isExpired = false
                    return .lightning(invoice: decoded)
                }
            )
        )

        XCTAssertTrue(app.claimContactPaymentContext(context))
        try await app.handleScannedData(invoice, claimedContactPaymentContext: context)

        XCTAssertEqual(contactPaymentRoute(for: app), .confirm)
        XCTAssertEqual(app.scannedLightningInvoice?.bolt11, invoice)
        XCTAssertEqual(context.requestedSats(.bolt11), 501)
        XCTAssertFalse(context.acceptsLightningInvoiceAmount(satoshis: 500))
    }

    func testAnUnfundedRequestStaysReadableWithoutBecomingASend() async throws {
        defer { ToastWindowManager.shared.hideToast() }
        let lightning = LightningInvoice(
            bolt11: "invoice", paymentHash: Data([1]), amountSatoshis: 1000, timestampSeconds: 1, expirySeconds: 3600, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        let cases: [(WalletType, PaykitDestination, BitkitCore.Scanner)] = [
            (.lightning, destination(PaykitBitcoin.lightningBolt11, "invoice"), .lightning(invoice: lightning)),
            (.onchain, destination(onchainEndpoint, contactPayAddress), contactPayInvoice),
        ]
        for (source, target, invoice) in cases {
            let stores = PaykitStoreBackups(directory: FileManager.default.temporaryDirectory)
            let payments = PaykitAutomaticPayments(wallet: { nil }, isEnabled: { false })
            let sheets = SheetViewModel(allowsWalletWork: { true }, paykitStores: stores, automaticPayments: payments)
            defer { sheets.hideSheetIfActive(.send) }
            let app = AppViewModel(
                sheetViewModel: sheets, navigationViewModel: NavigationViewModel(),
                scanPaymentOperations: ScanPaymentOperations(
                    state: { ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 0,
                                              totalLightningBalanceSats: 0, hasChannels: false, hasUsableChannels: false) },
                    canSendLightning: { _ in false }, decodeInvoice: { _ in invoice }, canRouteThroughSpark: { false }
                )
            )
            let context = requestContext([target])
            let request = try XCTUnwrap(context.incomingPaymentRequest)
            let preparation = PaymentRequestPreparation(request: request, identity: "payer")
            sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation) {
                preparation.dismiss(app: app, wallet: WalletViewModel(), speed: .normal)
            })
            XCTAssertNil(preparation.claimSend(for: context, app: app))
            try await app.handleScannedData(target.value, claimedContactPaymentContext: context)
            let refused = try XCTUnwrap(app.unfundedSource)
            XCTAssertEqual(refused, source)
            XCTAssertFalse(preparation.showUnfundedRequest(refused, identity: "other", app: app, sheets: sheets))
            func isCurrent(_ phase: ScenePhase, unlocked: Bool, identity: String = "payer") -> Bool {
                preparation.isCurrent(isSceneActive: phase == .active, isUnlocked: unlocked, identity: identity, app: app, sheets: sheets)
            }
            XCTAssertFalse(isCurrent(.inactive, unlocked: true))
            if source == .onchain {
                // The fee check can find the shortfall after Send already has a route.
                XCTAssertTrue(preparation.complete(route: .confirm, identity: "payer", app: app, sheets: sheets))
            }
            XCTAssertTrue(preparation.showUnfundedRequest(refused, identity: "payer", app: app, sheets: sheets))
            XCTAssertTrue(isCurrent(.inactive, unlocked: true))
            preparation.suspendForAppLock(sheets: sheets)
            XCTAssertTrue(isCurrent(.background, unlocked: false))
            XCTAssertTrue(preparation.retainReviewOnAppLock(
                root: .confirm, path: [], isSubmittingPayment: false, isHardwarePayment: false, identity: "payer", app: app, sheets: sheets
            ))
            preparation.isSuspendedForAppLock = false
            XCTAssertTrue(isCurrent(.active, unlocked: true))
            XCTAssertFalse(isCurrent(.active, unlocked: true, identity: "other"))
            XCTAssertEqual(preparation.unfundedSource, source)
            XCTAssertEqual(preparation.request?.id, request.id)
            XCTAssertFalse(preparation.complete(route: .confirm, identity: "payer", app: app, sheets: sheets))
            XCTAssertNil(preparation.resolvedRoute)
            XCTAssertFalse(app.hasSendPaymentTarget)
            sheets.hideSheet()
            XCTAssertNil(app.contactPaymentContext)
        }
    }

    func testARequestDoesNotReportInsufficientSavingsBeforeTheFirstSync() async throws {
        let context = requestContext([destination(onchainEndpoint, contactPayAddress)])
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: { ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 0,
                                          totalLightningBalanceSats: 0, hasChannels: false, hasUsableChannels: false) },
                canSendLightning: { _ in false }, decodeInvoice: { _ in self.contactPayInvoice }, canRouteThroughSpark: { false }
            )
        )
        XCTAssertTrue(app.claimContactPaymentContext(context))
        try await app.handleScannedData(contactPayAddress, claimedContactPaymentContext: context, hasSyncedSavings: false)
        XCTAssertFalse(app.didRejectScannedPayment)
        XCTAssertNotNil(app.scannedOnchainInvoice)
    }

    func testOnchainRequestCanMoveToSparkBeforeSavingsSyncs() throws {
        let context = requestContext([destination(onchainEndpoint, contactPayAddress)])
        let pending = SendSheet.contactRoutePending(
            hasContactPayment: true, settled: nil, generation: UUID(), source: .onchain
        )
        XCTAssertFalse(SendSheet.waitsForSavingsSync(
            route: .confirm, paysFromSavings: true, hasSavingsHistory: false, isContactPayment: pending
        ))
        // Confirm can ask again once Spark starts, even though Savings still has no coins.
        for ready in [false, true] {
            let route = try XCTUnwrap(PaykitRouteService.routeUi(for: context, canRouteThroughSpark: ready))
            XCTAssertEqual(SendConfirmationView.requestStartsOnSpending(
                savingsSendableSats: 0, amountSats: 1000, offersSparkLeg: route.offersSparkLeg
            ), ready)
        }
    }

    func testSpendingShortfallWaitsForSparkOnAmount() {
        for starting in [true, false] {
            XCTAssertEqual(SendAmountView.canShowSpendingShortfall(
                amountSats: 1000, isSparkStarting: starting, hasUsableChannels: false, channelCount: 0, outboundSats: nil
            ), !starting)
        }
    }

    func testSpendingShortfallWaitsForAChannelThatCouldPayOnlyWhileNoneIsUsable() {
        XCTAssertFalse(SendAmountView.canShowSpendingShortfall(
            amountSats: 21000, isSparkStarting: false, hasUsableChannels: false, channelCount: 1, outboundSats: 30000
        ))
        // A smaller channel is already usable, even though most outbound capacity is offline.
        XCTAssertTrue(SendAmountView.canShowSpendingShortfall(
            amountSats: 21000, isSparkStarting: false, hasUsableChannels: true, channelCount: 2, outboundSats: 31000
        ))
    }

    func testSavingsShortfallWithoutAnEstimateNeedsASyncedBalanceBelowTheRequest() {
        func shows(balance: Int, synced: Bool, currentMaximum: Bool = false) -> Bool {
            SendAmountView.canShowSavingsShortfall(
                amountSats: 21000, spendableSats: balance, hasSynced: synced, maximumIncludesFirstSync: currentMaximum
            )
        }
        XCTAssertFalse(shows(balance: 0, synced: false))
        XCTAssertTrue(shows(balance: 0, synced: true))
        XCTAssertTrue(shows(balance: 100, synced: true))
        XCTAssertFalse(shows(balance: 50000, synced: true))
        XCTAssertTrue(shows(balance: 21000, synced: true, currentMaximum: true))
    }

    func testSavingsEstimateRepeatsOnlyWhenTheFirstSyncOvertakesIt() async throws {
        for syncDuringEstimate in [false, true] {
            var synced = false
            var reads = 0
            let result = try await SendSheet.requestSavingsEstimate(hasSynced: { synced }) {
                reads += 1
                let balance: UInt64 = synced ? 50000 : 5000
                synced = syncDuringEstimate
                return balance
            }
            XCTAssertEqual(reads, syncDuringEstimate ? 2 : 1)
            XCTAssertEqual(result.available, syncDuringEstimate ? 50000 : 5000)
            XCTAssertEqual(result.synced, syncDuringEstimate)
            XCTAssertFalse(result.available < 21000 && SendSheet.rejectsUnfundedOnchainRequest(route: nil, hasSyncedSavings: result.synced))
        }
    }

    func testALnurlRequestWaitsOnlyForAChannelThatCouldPay() {
        defer { ToastWindowManager.shared.hideToast() }
        for (outbound, hasUsable) in [(0, false), (10000, false), (10000, true)] {
            let app = AppViewModel(
                sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
                scanPaymentOperations: ScanPaymentOperations(
                    state: { ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 0,
                                              totalLightningBalanceSats: 10000, hasChannels: true, hasUsableChannels: hasUsable,
                                              channelOutboundSats: UInt64(outbound)) },
                    canSendLightning: { _ in false }
                )
            )
            app.contactPaymentContext = requestContext([destination(PaykitBitcoin.lightningLnurl, "lnurl1xyz")])
            app.handleLnurlPayInvoice(LnurlPayData(
                uri: "lnurl1xyz", callback: "", minSendable: 1000, maxSendable: 9_000_000, metadataStr: "", commentAllowed: nil,
                allowsNostr: false, nostrPubkey: nil
            ))
            // A usable channel keeps the existing immediate decision even if a larger peer stays offline.
            let waits = outbound > 0 && !hasUsable
            XCTAssertEqual(app.didRejectScannedPayment, !waits)
            XCTAssertEqual(app.lnurlPayData != nil, waits)
            // A Savings sync before reconnection must not turn the channel wait into a refusal.
            XCTAssertEqual(app.requestAwaitsChannel(amountSats: 1000, ignoreChannelWait: false), waits)
            XCTAssertFalse(app.requestAwaitsChannel(amountSats: 1000, ignoreChannelWait: true))
        }
    }

    func testAScannedLnurlIsRefusedOnlyWhenNothingCanStillPayIt() async {
        let cases: [(name: String, state: ScanPaymentState, sendableSats: UInt64, isTaken: Bool, isCheckedLater: Bool)] = [
            ("node off", lnurlState(isNodeRunning: false), 0, true, true),
            ("node off, and only Spark could pay", lnurlState(isNodeRunning: false, hasChannels: false, hasSpark: true), 0, false, false),
            ("node off, and Spark pays", lnurlState(isNodeRunning: false, hasChannels: false, hasSpark: true), 1000, true, false),
            // 600 sats in the channels and 600 in Spark
            ("neither rail has enough", lnurlState(totalSats: 1200, outboundSats: 600, hasUsableChannels: true, hasSpark: true), 600, false, false),
            ("channel connects", lnurlState(totalSats: 5000, outboundSats: 5000), 0, true, true),
            ("channel connects that can't pay", lnurlState(totalSats: 1200, outboundSats: 600), 0, false, false),
            ("a larger channel connects beside one that can't pay", lnurlState(totalSats: 5100, outboundSats: 5100, hasUsableChannels: true), 100,
             true, false),
            ("channel holds just the amount", lnurlState(totalSats: 1000, outboundSats: 1000, hasUsableChannels: true), 999, true, false),
            ("channel pays", lnurlState(totalSats: 5000, outboundSats: 5000, hasUsableChannels: true), 5000, true, false),
        ]
        for (name, state, sendableSats, isTaken, isCheckedLater) in cases {
            await hideToasts()
            let app = AppViewModel(
                sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
                scanPaymentOperations: ScanPaymentOperations(state: { state }, canSendLightning: { $0 <= sendableSats })
            )

            app.handleLnurlPayInvoice(LnurlPayData(
                uri: "lnurl1xyz", callback: "", minSendable: 1_000_000, maxSendable: 9_000_000, metadataStr: "", commentAllowed: nil,
                allowsNostr: false, nostrPubkey: nil
            ))

            XCTAssertEqual(app.lnurlPayData != nil, isTaken, name)
            XCTAssertEqual(app.lnurlPayAwaitsChannels, isCheckedLater, name)
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, isTaken ? nil : "LnurlPayNoCapacityToast", name)
        }
        await hideToasts()
    }

    func testAnLnurlOnlySparkCanPayIsDecidedOnceSparkConnectedOrFailed() async throws {
        let lnurl = LnurlPayData(
            uri: "lnurl1xyz", callback: "", minSendable: 1_000_000, maxSendable: 9_000_000, metadataStr: "", commentAllowed: nil,
            allowsNostr: false, nostrPubkey: nil
        )
        for (isNodeRunning, connects) in [(true, true), (true, false), (false, true)] {
            await hideToasts()
            let state = lnurlState(isNodeRunning: isNodeRunning, hasChannels: false)
            var isSparkReady = false
            var asked = 0
            let app = AppViewModel(
                sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
                scanPaymentOperations: ScanPaymentOperations(
                    state: { state },
                    canSendLightning: { _ in isSparkReady },
                    decodeInvoice: { _ in .lnurlPay(data: lnurl) },
                    isSparkConnecting: {
                        asked += 1
                        isSparkReady = connects
                        return asked == 1
                    }
                )
            )

            try await app.handleScannedData("lnurl1xyz")

            XCTAssertEqual(asked > 1, !connects)
            XCTAssertEqual(app.lnurlPayData != nil, connects, "node running: \(isNodeRunning)")
            XCTAssertFalse(app.lnurlPayAwaitsChannels)
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, connects ? nil : "LnurlPayNoCapacityToast")
        }
        await hideToasts()
    }

    func testAnLnurlWaitsForALargerChannelBesideOneThatCannotPayAndThenOpens() async throws {
        let lnurl = LnurlPayData(
            uri: "lnurl1xyz", callback: "", minSendable: 1_000_000, maxSendable: 9_000_000, metadataStr: "", commentAllowed: nil,
            allowsNostr: false, nostrPubkey: nil
        )
        let state = lnurlState(totalSats: 5100, outboundSats: 5100, hasUsableChannels: true)
        for reconnects in [true, false] {
            await hideToasts()
            var checks = 0
            let app = AppViewModel(
                sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
                scanPaymentOperations: ScanPaymentOperations(
                    state: { state },
                    canSendLightning: { _ in
                        checks += 1
                        // A round asks before and after it reads the channels, so the peer is back in the second one.
                        return reconnects && checks > 2
                    },
                    decodeInvoice: { _ in .lnurlPay(data: lnurl) },
                    startingLimit: reconnects ? 10 : 0
                )
            )

            try await app.handleScannedData("lnurl1xyz")

            XCTAssertNotNil(app.lnurlPayData)
            XCTAssertFalse(app.lnurlPayAwaitsChannels, "Send opens")
            XCTAssertEqual(checks, reconnects ? 4 : 3, "One is for opening it")
            XCTAssertNil(ToastWindowManager.shared.currentToast)
        }
    }

    private func lnurlState(
        isNodeRunning: Bool = true, totalSats: UInt64 = 0, outboundSats: UInt64 = 0, hasChannels: Bool = true, hasUsableChannels: Bool = false,
        hasSpark: Bool = false
    ) -> ScanPaymentState {
        ScanPaymentState(
            isNodeRunning: isNodeRunning, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: totalSats, hasChannels: hasChannels,
            hasUsableChannels: hasUsableChannels, hasChannelFreeRail: hasSpark, hasKnownChannels: hasChannels, channelOutboundSats: outboundSats
        )
    }

    func testARequestOpenedWhileItsChannelConnectsGoesOnToConfirm() async throws {
        let context = requestContext([destination(PaykitBitcoin.lightningBolt11, "invoice")])
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: { ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 0,
                                          totalLightningBalanceSats: 10000, hasChannels: true, hasUsableChannels: false,
                                          hasChannelFreeRail: true, channelOutboundSats: 10000) },
                canSendLightning: { _ in false },
                decodeInvoice: { .lightning(invoice: LightningInvoice(
                    bolt11: $0, paymentHash: Data([1]), amountSatoshis: 1000, timestampSeconds: 1, expirySeconds: 3600, isExpired: false,
                    description: nil, networkType: .regtest, payeeNodeId: nil
                )) }
            )
        )

        XCTAssertTrue(app.claimContactPaymentContext(context))
        try await app.handleScannedData("invoice", claimedContactPaymentContext: context)

        XCTAssertFalse(app.didRejectScannedPayment, "Refused, it would never open by itself again")
        XCTAssertEqual(contactPaymentRoute(for: app), .confirm)
    }

    func testOnchainInvoiceWithAmountOpensConfirm() {
        let app = appWithOnchainInvoice(amountSatoshis: 10000)

        XCTAssertEqual(sendRoute(for: app), .confirm)
        XCTAssertEqual(paymentSheetRoute(for: app), .confirm)
    }

    func testOnchainInvoiceWithoutAmountOpensAmount() {
        let app = appWithOnchainInvoice(amountSatoshis: 0)

        XCTAssertEqual(sendRoute(for: app), .amount)
        XCTAssertEqual(paymentSheetRoute(for: app), .amount)
    }

    func testScannedOnchainAmountBelowMinimumIsRejected() async throws {
        let app = AppViewModel()
        try await app.handleScannedData("bitcoin:bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x?amount=0.000005")
        XCTAssertTrue(app.didRejectScannedPayment)
    }

    func testAnExpiredInvoiceIsRejected() async throws {
        let expired = LightningInvoice(
            bolt11: "invoice", paymentHash: Data([1]), amountSatoshis: 1000, timestampSeconds: 1, expirySeconds: 3600, isExpired: true,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        let state = ScanPaymentState(
            isNodeRunning: true, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 10000, hasChannels: true, hasUsableChannels: true
        )
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: { state }, canSendLightning: { _ in true }, decodeInvoice: { _ in .lightning(invoice: expired) }
            )
        )
        try await app.handleScannedData("invoice")
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertTrue(app.didRejectScannedPayment, "Its opener would say a second time that it can't be paid")
        XCTAssertNil(app.unfundedSource)
    }

    func testOnchainInvoiceBelowMinimumOpensAmount() {
        let app = appWithOnchainInvoice(amountSatoshis: UInt64(Env.dustLimit) - 1)

        XCTAssertEqual(sendRoute(for: app), .amount)
        XCTAssertEqual(paymentSheetRoute(for: app), .amount)
    }

    func testOnchainInvoiceAtMinimumOpensConfirm() {
        let app = appWithOnchainInvoice(amountSatoshis: UInt64(Env.dustLimit))

        XCTAssertEqual(sendRoute(for: app), .confirm)
    }

    func testOnchainInvoiceWithAmountSkipsQuickpay() {
        let app = appWithOnchainInvoice(amountSatoshis: 1000)

        XCTAssertEqual(sendRoute(for: app), .confirm)
    }

    func testContactOnchainInvoiceWithAmountKeepsAmount() {
        let app = appWithOnchainInvoice(amountSatoshis: 10000)
        app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkycontact")

        XCTAssertEqual(contactPaymentRoute(for: app), .amount)
    }

    func testIncomingRequestWithOnchainAmountOpensConfirm() {
        let app = appWithOnchainInvoice(amountSatoshis: 1000)
        app.contactPaymentContext = requestContext([destination(onchainEndpoint, "bcrt1qexample")])

        XCTAssertEqual(contactPaymentRoute(for: app), .confirm)
    }

    func testContactWithUsdtLocksOnlyFixedLightningFunding() {
        let app = appWithInvoice(paymentHash: "fixed", amountSatoshis: 10000)
        app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkycontact", destinations: [usdtDestination])
        XCTAssertEqual(contactPaymentRoute(for: app), .amount)
        app.selectedWalletToPayFrom = .lightning
        XCTAssertEqual(app.fixedLightningAmountSats, 10000)
        app.paykitUsesUsdt = true
        XCTAssertNil(app.fixedLightningAmountSats)
        app.paykitUsesUsdt = false
        app.selectedWalletToPayFrom = .onchain
        XCTAssertNil(app.fixedLightningAmountSats)
        app.selectedWalletToPayFrom = .lightning
        XCTAssertEqual(app.fixedLightningAmountSats, 10000)
        app.scannedLightningInvoice = appWithInvoice(paymentHash: "amountless", amountSatoshis: 0).scannedLightningInvoice
        XCTAssertNil(app.fixedLightningAmountSats)
    }

    func testAnApprovedPaymentSkipsAmountOnlyWhenUsdtIsTheOnlyWay() {
        let usdt = requestContext([usdtDestination], amount: usdtDestination.amount)
        let mixed = requestContext([usdtDestination, destination(onchainEndpoint, contactPayAddress)])

        XCTAssertEqual(
            PaymentNavigationHelper.approvedUsdtRoute(usdt), .usdt(recipient: usdtDestination.payload, amount: "2.50")
        )
        XCTAssertNil(PaymentNavigationHelper.approvedUsdtRoute(mixed), "The user picks what to pay with")
        XCTAssertNil(PaymentNavigationHelper.approvedUsdtRoute(requestContext([])))
    }

    func testFixedLightningAmountOnlyAppliesToFixedLightningFunding() {
        let app = appWithInvoice(paymentHash: "fixed", amountSatoshis: 10000)
        app.selectedWalletToPayFrom = .lightning
        XCTAssertEqual(app.fixedLightningAmountSats, 10000)
        app.selectedWalletToPayFrom = .onchain
        XCTAssertNil(app.fixedLightningAmountSats)
        app.selectedWalletToPayFrom = .lightning
        XCTAssertEqual(app.fixedLightningAmountSats, 10000)
        app.scannedLightningInvoice = appWithInvoice(paymentHash: "amountless", amountSatoshis: 0).scannedLightningInvoice
        XCTAssertNil(app.fixedLightningAmountSats)
    }

    func testReserveRaceFallsBackToConfirm() {
        XCTAssertEqual(
            PaymentNavigationHelper.confirmRouteAfterQuickPayCap(app: appWithEligibleInvoice),
            .confirm
        )
    }

    func testReplacingQuickPayRootLeavesConfirmWithoutABackTarget() {
        let next = PaymentNavigationHelper.replacingQuickPay(in: [], root: .quickpay, with: .confirm)

        XCTAssertEqual(next.root, .confirm)
        XCTAssertTrue(next.path.isEmpty)
    }

    func testReplacingQuickPayOnThePathKeepsTheExistingRoot() {
        let next = PaymentNavigationHelper.replacingQuickPay(
            in: [.amount, .quickpay],
            root: .options,
            with: .confirm
        )

        XCTAssertEqual(next.root, .options)
        XCTAssertEqual(next.path, [.amount, .confirm])
    }

    private func sendRoute(for app: AppViewModel, coordinator: QuickPayPaymentCoordinator? = nil) -> SendRoute? {
        PaymentNavigationHelper.appropriateSendRoute(
            app: app,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: settings,
            spendStore: spendStore,
            coordinator: coordinator
        )
    }

    /// Paykit's waits are ended only for a user who still waits.
    func testAContactsDetailsAreWaitedForOnlyWhileTheirScreenIsUp() async {
        let isOpen = OSAllocatedUnfairLock(initialState: true)
        var shown: [Bool] = []

        await openContactPayment(app: AppViewModel(), isCurrent: { isOpen.withLock { $0 } }, resolvePayment: {
            shown.append(PaykitDispatchWait.isShown())
            isOpen.withLock { $0 = false }
            shown.append(PaykitDispatchWait.isShown())
            return .failure(messageKey: "wallet__contact_pay_refused")
        }, present: { _, _ in XCTFail("The user left") })

        XCTAssertEqual(shown, [true, false])
    }

    func testAContactWhoseLnurlGivesNoAnswerCantBeCheckedNow() async {
        let lnurl = destination(PaykitBitcoin.lightningLnurl, "lnurl1xyz")
        let data = LnurlPayData(
            uri: "lnurl1xyz", callback: "", minSendable: 1000, maxSendable: 9_000_000, metadataStr: "", commentAllowed: nil,
            allowsNostr: false, nostrPubkey: nil
        )
        let app = contactPayApp(sheets: SheetViewModel(), detailsLimit: .milliseconds(50)) { _ in
            try await Task { try await Task.sleep(for: .seconds(10)) }.value
            return .lnurlPay(data: data)
        }
        // With an address as well, each is read by itself where Spark can pay it.
        for ways in [[lnurl], [lnurl, destination(onchainEndpoint, contactPayAddress)]] {
            await hideToasts()

            await openContactPayment(app: app) { .open(ways) } present: { _, _ in XCTFail("Opened Send") }

            let toast = ToastWindowManager.shared.currentToast
            XCTAssertEqual(toast?.description, t("wallet__payment_request_identity_unconfirmed"), "\(ways.count) ways")
        }
        await hideToasts()
    }

    func testNoSendOpensOnceAnEarlierPaymentWentThroughWhileTheDetailsWereRead() async throws {
        let host = AnsweringHost()
        host.earlier = [.submitting]
        let app = contactPayApp(sheets: SheetViewModel()) { _ in
            host.earlier = [.paid]
            return self.contactPayInvoice
        }
        let again = PaykitPayAgain(payer: Data([1]), payee: Data([2]), attemptIds: ["a1"])
        let opening = Task {
            await openContactPayment(app: app, host: host) { agreed in
                agreed == nil ? .earlierOpen(again) : self.contactPayResult
            } present: { _, _ in XCTFail("Opened Send") }
        }
        await eventually("the user is asked") { app.payAgainPrompt != nil }

        try app.answerPayAgain(true, for: XCTUnwrap(app.payAgainPrompt?.id))

        await opening.value
        XCTAssertEqual(host.earlier, [.paid])
        XCTAssertNil(app.contactPaymentContext)
    }

    private func openContactPayment(
        app: AppViewModel,
        isCurrent: @escaping () -> Bool = { true },
        resolvePayment: () async throws -> PaykitContactPayment,
        present: (SendRoute, ContactPaymentContext) -> Void
    ) async {
        await openContactPayment(app: app, isCurrent: isCurrent, resolvePayment: { _ in try await resolvePayment() }, present: present)
    }

    private func openContactPayment(
        app: AppViewModel,
        host: PaykitRequestsHost = PaykitWalletRequests.shared,
        isCurrent: @escaping () -> Bool = { true },
        resolvePayment: (PaykitPayAgain?) async throws -> PaykitContactPayment,
        present: (SendRoute, ContactPaymentContext) -> Void
    ) async {
        await PaymentNavigationHelper.openPrivateContactPayment(
            publicKey: "pubkycontact",
            app: app,
            currency: CurrencyViewModel(),
            settings: settings,
            alternativeOnchainBalanceSats: 0,
            host: host,
            isCurrent: isCurrent,
            resolvePayment: resolvePayment,
            present: present
        )
    }

    private let contactPayAddress = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"

    private var contactPayResult: PaykitContactPayment {
        .open([destination(onchainEndpoint, contactPayAddress)])
    }

    private var contactPayInvoice: BitkitCore.Scanner {
        .onChain(invoice: OnChainInvoice(address: contactPayAddress, amountSatoshis: 0, label: nil, message: nil, params: nil))
    }

    private func contactPayApp(
        sheets: SheetViewModel, detailsLimit: Duration = LnurlHelper.detailsLimit, decode: @escaping (String) async throws -> BitkitCore.Scanner
    ) -> AppViewModel {
        AppViewModel(
            sheetViewModel: sheets,
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: { ScanPaymentState(isNodeRunning: true, spendableOnchainBalanceSats: 100_000,
                                          totalLightningBalanceSats: 0, hasChannels: false, hasUsableChannels: false) },
                canSendLightning: { _ in false },
                decodeInvoice: decode,
                canRouteThroughSpark: { true },
                detailsLimit: detailsLimit
            )
        )
    }

    private final class ContactPaymentGate {
        private let started = AsyncStream.makeStream(of: Void.self)
        private let finished = AsyncStream.makeStream(of: Void.self)

        func suspend() async {
            started.continuation.yield()
            _ = await finished.stream.first { _ in true }
        }

        func waitUntilSuspended() async {
            _ = await started.stream.first { _ in true }
        }

        func resume() {
            finished.continuation.yield()
        }
    }

    private func contactPayDismissalProbe(in controller: UIViewController) -> SheetDismissalProbe? {
        if let probe = controller as? SheetDismissalProbe {
            return probe
        }
        return controller.children.lazy.compactMap { self.contactPayDismissalProbe(in: $0) }.first
    }

    private final class ContactPaySheetHost<Content: View>: UIHostingController<Content> {
        var onWillDisappear: (() -> Void)?

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            onWillDisappear?()
        }
    }

    private func contactPaymentRoute(for app: AppViewModel) -> SendRoute? {
        PaymentNavigationHelper.contactPaymentRoute(
            app: app,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: settings,
            spendStore: spendStore
        )
    }

    private let onchainEndpoint = "btc-regtest-p2wpkh"

    private var usdtDestination: PaykitDestination {
        PaykitDestination(
            appId: Data([4]), endpoint: PaykitUsdt.identifier, payload: "0x1111111111111111111111111111111111111111", payloadHash: Data([6]),
            amount: PaykitUsdt.amount(units: 2_500_000)
        )
    }

    private func usdtQuote(units: UInt64) -> UsdtQuote {
        UsdtQuote(
            bridgeProvider: nil, id: "quote", recipient: usdtDestination.payload, destination: .arbitrum,
            amount: units, receivedAmount: units, maximumFee: 20, expiresAt: 120
        )
    }

    private func destination(_ endpoint: String, _ payload: String, sats: UInt64 = 1000) -> PaykitDestination {
        PaykitDestination(
            appId: Data([4]), endpoint: endpoint, payload: payload, payloadHash: Data([5]), amount: PaykitBitcoin.amount(sats: sats)
        )
    }

    private func requestContext(
        _ destinations: [PaykitDestination], amount: Amount = PaykitBitcoin.amount(sats: 1000)
    ) -> ContactPaymentContext {
        let request = PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: amount, paymentReference: "invoice-123", label: nil, proposalExpiresAtMs: nil, status: .open, held: nil,
                manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "pubkycontact"
        )
        return ContactPaymentContext(publicKey: request.payee, incomingPaymentRequest: request, destinations: destinations)
    }

    private func paymentSheetRoute(for app: AppViewModel) -> SendRoute? {
        let sheets = SheetViewModel()
        PaymentNavigationHelper.openPaymentSheet(
            app: app,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: settings,
            sheetViewModel: sheets,
            spendStore: spendStore
        )
        return (sheets.activeSheetConfiguration?.data as? SendConfig)?.initialRoute
    }

    private func appWithOnchainInvoice(amountSatoshis: UInt64) -> AppViewModel {
        let app = AppViewModel()
        app.scannedOnchainInvoice = OnChainInvoice(
            address: "bcrt1qexample",
            amountSatoshis: amountSatoshis,
            label: nil,
            message: nil,
            params: nil
        )
        return app
    }

    private var appWithEligibleInvoice: AppViewModel {
        appWithInvoice(paymentHash: "")
    }

    private func appWithInvoice(paymentHash: String, amountSatoshis: UInt64 = 1000) -> AppViewModel {
        let app = AppViewModel()
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "test-invoice",
            paymentHash: paymentHash.hexaData,
            amountSatoshis: amountSatoshis,
            timestampSeconds: 0,
            expirySeconds: 0,
            isExpired: false,
            description: nil,
            networkType: .regtest,
            payeeNodeId: nil
        )
        return app
    }

    private var usdRate: FxRate {
        FxRate(
            symbol: "BTCUSD",
            lastPrice: "100000",
            base: "BTC",
            baseName: "Bitcoin",
            quote: "USD",
            quoteName: "US Dollar",
            currencySymbol: "$",
            currencyFlag: "🇺🇸",
            lastUpdatedAt: 0
        )
    }
}
