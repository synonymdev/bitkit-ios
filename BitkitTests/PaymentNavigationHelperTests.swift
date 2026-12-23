@testable import Bitkit
import BitkitCore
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
                SendEnterManuallyView.continueOwnsVisit(isShowing: visit.isShowing, pathAtContinue: pathAtContinue, path: path)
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
