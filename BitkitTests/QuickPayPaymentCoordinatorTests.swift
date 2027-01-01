@testable import Bitkit
import BitkitCore
import LDKNode
import SwiftUI
import XCTest

@MainActor
final class QuickPayPaymentCoordinatorTests: XCTestCase {
    private let settings = SettingsViewModel.shared
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var store: QuickPaySpendStore!
    private let rates = QuickPaySpendRates(
        satsToUsdCents: { sats in Int64(sats) / 2 },
        usdToSats: { usd in UInt64(usd * 200) }
    )

    override func setUp() {
        super.setUp()
        // Building a `CurrencyViewModel` syncs the display currency into the shared group.bitkit
        // suite from its initializer, which the widget extension reads.
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        // Snapshot from disk rather than from `SettingsViewModel.shared`: its `@AppStorage` properties
        // do not observe `setPersistentDomain`, so after an earlier suite's `resetToDefaults()` the
        // singleton still reports the defaults, and writing those back in tearDown landed on top of
        // the snapshot's restore.
        snapshotAppDefaults(
            "primaryDisplay",
            "cached_fx_rates",
            "enableQuickpay",
            "quickpayAmount",
            "quickpayDailyLimitMultiplier"
        )
        suiteName = "QuickPayPaymentCoordinatorTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        store = QuickPaySpendStore(defaults: defaults, dayKey: { "2026-08-15" })
        settings.storeQuickpaySettings(enabled: true, amount: 5, dailyLimitMultiplier: 5)
        guard let encodedRates = try? JSONEncoder().encode([usdRate]) else {
            XCTFail("Failed to encode the QuickPay test exchange rate")
            return
        }
        UserDefaults.standard.set(encodedRates, forKey: "cached_fx_rates")
    }

    override func tearDown() {
        // No settings restored here: teardown blocks run first, so this would overwrite the restore.
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        store = nil
        super.tearDown()
    }

    func testDuplicatePaymentIsNotHardReject() {
        XCTAssertFalse(QuickPayPaymentCoordinator.isHardReject(NodeError.DuplicatePayment(message: "dup")))
    }

    func testInvalidInvoiceIsHardReject() {
        XCTAssertTrue(QuickPayPaymentCoordinator.isHardReject(NodeError.InvalidInvoice(message: "bad")))
    }

    func testPersistenceIsNotHardReject() {
        XCTAssertFalse(QuickPayPaymentCoordinator.isHardReject(NodeError.PersistenceFailed(message: "io")))
    }

    func testWrappedInvalidInvoiceIsHardReject() {
        XCTAssertTrue(QuickPayPaymentCoordinator.isHardReject(Bitkit.AppError(error: NodeError.InvalidInvoice(message: "bad"))))
    }

    func testWrappedDuplicatePaymentIsDuplicateNotHardReject() {
        let wrapped = Bitkit.AppError(error: NodeError.DuplicatePayment(message: "dup"))
        XCTAssertTrue(QuickPayPaymentCoordinator.isDuplicatePayment(wrapped))
        XCTAssertFalse(QuickPayPaymentCoordinator.isHardReject(wrapped))
    }

    func testQuickPayHandlingTracksExactHashUntilReset() {
        let app = AppViewModel()
        app.beginQuickPay(paymentHash: "active")

        XCTAssertTrue(app.isQuickPayHandling(paymentHash: "active"))
        XCTAssertFalse(app.isQuickPayHandling(paymentHash: "other"))

        app.resetQuickPay()
        XCTAssertFalse(app.isQuickPayHandling(paymentHash: "active"))
    }

    func testWrappedPersistenceIsNotHardReject() {
        XCTAssertFalse(QuickPayPaymentCoordinator.isHardReject(Bitkit.AppError(error: NodeError.PersistenceFailed(message: "io"))))
    }

    func testWrappedHardRejectReleasesSpendAndFails() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw Bitkit.AppError(error: NodeError.InvalidInvoice(message: "bad"))
            }
        )

        guard case .failure = route else {
            return XCTFail("Expected failure, got \(String(describing: route))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    func testSparkRefusalReleasesSpendAndFails() async throws {
        let invoiceHash = try Self.invoiceHash
        // Spark refuses only before anything leaves the wallet, as when its balance can't cover the payment.
        let route = await firstRoute(
            sendBolt11: { _ in
                throw Bitkit.ChannelFreeRailSendRefused(reason: "Spark balance can't cover the payment")
            }
        )

        guard case .failure = route else {
            return XCTFail("Expected failure, got \(String(describing: route))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    func testWrappedDuplicateDispatchWithSucceededLdkReleasesFreshReserveAndFails() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw Bitkit.AppError(error: NodeError.DuplicatePayment(message: "dup"))
            },
            listRows: {
                [
                    QuickPayReconcileRow(
                        paymentId: "pid",
                        invoicePaymentHash: invoiceHash,
                        isOutboundBolt11: true,
                        status: .succeeded
                    ),
                ]
            }
        )

        guard case .failure = route else {
            return XCTFail("Expected failure, got \(String(describing: route))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    /// A payment nobody knows of gives no row, so its record stays and keeps counting.
    func testReconcilingWaitsWhileSparkCannotListItsPayments() async throws {
        struct Unlistable: Error {}
        let suite = "QuickPayReconcileRows"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stored = Bitkit.StoredLightningPayments(store: defaults) { _ in nil }
        let records = [QuickPayLedgerRecord(amountCents: 100, dayKey: "2026-11-06", invoicePaymentHash: "cc", paymentId: "cc")]

        do {
            _ = try await QuickPayPaymentCoordinator.reconcileRows(records: records, stored: stored) { throw Unlistable() }
            XCTFail("Read as a list without the payment")
        } catch {
            XCTAssertTrue(error is Unlistable, "\(error)")
        }
        let rows = try await QuickPayPaymentCoordinator.reconcileRows(records: records, stored: stored) { [] }
        XCTAssertTrue(rows.isEmpty)
    }

    func testLeftoverRecordGoesPendingWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        var sent = false
        XCTAssertNotNil(
            try store.reserveBound(
                paymentHash: invoiceHash,
                amountSats: 1000,
                enabled: true,
                thresholdUsd: 5,
                multiplier: 5,
                rates: rates
            )
        )

        let route = await firstRoute(
            sendBolt11: { _ in
                sent = true
                return invoiceHash
            }
        )

        XCTAssertFalse(sent)
        guard case let .pending(paymentHash, retryRoute, _, _) = route else {
            return XCTFail("Expected pending, got \(String(describing: route))")
        }
        XCTAssertEqual(paymentHash, invoiceHash)
        XCTAssertEqual(retryRoute, .quickpay)
        XCTAssertNotNil(store.record(matching: invoiceHash))
    }

    func testLockWhileTheInvoiceIsPreparedOpensReviewWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        let app = appWithInvoice
        app.noteQuickPayChosen()
        // The screen allowed the start; the app then locked while the invoice was prepared (for example an LNURL
        // fetch), so whoever unlocks did not choose this payment.
        app.noteAppLocked()
        let coordinator = QuickPayPaymentCoordinator(store: store, sendBolt11: { _ in
            sendCount += 1
            return invoiceHash
        }, listRows: { [] })
        let outcome = await firstOutcome(from: coordinator, app: app)
        guard case .confirm = outcome else {
            return XCTFail("Expected the review, got \(String(describing: outcome))")
        }
        XCTAssertEqual(sendCount, 0)
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testAnEarlierPaymentToThePersonOpensReviewWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        var asked: [String?] = []
        let app = appWithInvoice
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.noteQuickPayChosen()
        let coordinator = QuickPayPaymentCoordinator(store: store, sendBolt11: { _ in
            sendCount += 1
            return invoiceHash
        }, listRows: { [] }, hasEarlierPayment: {
            asked.append($0.contact)
            return true
        })
        let outcome = await firstOutcome(from: coordinator, app: app)
        guard case .confirm = outcome else {
            return XCTFail("Expected the review, got \(String(describing: outcome))")
        }
        XCTAssertEqual(asked, ["contact"])
        XCTAssertEqual(sendCount, 0)
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testLockWhileEarlierPaymentsAreReadOpensReviewWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        let app = appWithInvoice
        app.noteQuickPayChosen()
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission in
            try beforeSubmission()
            sendCount += 1
            return invoiceHash
        }, listRows: { [] }, hasEarlierPayment: { _ in
            app.noteAppLocked()
            return false
        })
        let outcome = await firstOutcome(from: coordinator, app: app)
        guard case .confirm = outcome else {
            return XCTFail("Expected the review, got \(String(describing: outcome))")
        }
        XCTAssertEqual(sendCount, 0)
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    /// Whatever waits before the submission, the check counts from the choice of QuickPay.
    func testTheSubmissionCheckSeesALockBeforeItWasMade() {
        let app = appWithInvoice
        app.noteQuickPayChosen()
        XCTAssertNoThrow(try app.quickPaySubmissionCheck()())
        app.noteAppLocked()
        XCTAssertThrowsError(try app.quickPaySubmissionCheck()())
        app.noteQuickPayChosen()
        XCTAssertNoThrow(try app.quickPaySubmissionCheck()(), "Chosen again after the unlock")
    }

    func testAPaymentReportsToTheScreenThatCameWhileEarlierPaymentsWereRead() async {
        let app = appWithInvoice
        app.noteQuickPayChosen()
        let session = QuickPayPaymentCoordinator.SessionID(
            presentationID: UUID(), sendStateGeneration: app.sendStateGeneration, attempt: 0
        )
        let wait = Hold()
        var isReading = false
        var shown: [String] = []
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, _ in
            throw Bitkit.ChannelFreeRailSendRefused(reason: "refused")
        }, listRows: { [] }, hasEarlierPayment: { _ in
            isReading = true
            await wait.wait()
            return false
        })
        func show(_ name: String) {
            coordinator.pay(
                app: app, wallet: WalletViewModel(), settings: settings, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                presentation: presentation(onRoute: { _ in shown.append(name) }, onConfirm: { _ in shown.append(name) }), sessionID: session
            )
        }
        show("first")
        await eventually("earlier payments are read") { isReading }
        show("second")
        wait.release()
        await eventually("the payment reports") { !shown.isEmpty }
        XCTAssertEqual(shown, ["second"])
    }

    func testLockWhileTheRailWaitsToSubmitOpensReviewWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        let app = appWithInvoice
        app.noteQuickPayChosen()
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission in
            // The app locks while the rail prepares the payment or waits for its queue.
            app.noteAppLocked()
            try beforeSubmission()
            sendCount += 1
            return invoiceHash
        }, listRows: { [] })
        let outcome = await firstOutcome(from: coordinator, app: app)
        guard case .confirm = outcome else {
            return XCTFail("Expected the review, got \(String(describing: outcome))")
        }
        XCTAssertEqual(sendCount, 0)
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testLockStopOnAReattachedQuickPayOpensReviewOnTheCurrentScreen() async throws {
        let invoiceHash = try Self.invoiceHash
        let app = appWithInvoice
        app.noteQuickPayChosen()
        let session = QuickPayPaymentCoordinator.SessionID(
            presentationID: UUID(), sendStateGeneration: app.sendStateGeneration, attempt: 0
        )
        let started = expectation(description: "Submission waiting")
        let reviewed = expectation(description: "Current screen opens the review")
        var continuation: CheckedContinuation<Void, Never>?
        func waitToSubmit() async {
            await withCheckedContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission in
            await waitToSubmit()
            try beforeSubmission()
            return invoiceHash
        }, listRows: { [] })
        defer { coordinator.detach() }
        let wallet = WalletViewModel()
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in }, onConfirm: { _ in XCTFail("Retired screen must not navigate") }),
                        sessionID: session)
        await fulfillment(of: [started], timeout: 2)
        // The QuickPay screen reattaches while the payment waits to be submitted, then the app locks.
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in }, onConfirm: { _ in reviewed.fulfill() }),
                        sessionID: session)
        app.noteAppLocked()
        try XCTUnwrap(continuation).resume()

        await fulfillment(of: [reviewed], timeout: 2)
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testLockStopAfterARescanOpensReviewOnTheRescannedScreen() async throws {
        let invoiceHash = try Self.invoiceHash
        let app = appWithInvoice
        let invoice = app.scannedLightningInvoice
        app.noteQuickPayChosen()
        let started = expectation(description: "Submission waiting")
        let reviewed = expectation(description: "Rescanned screen opens the review")
        var continuation: CheckedContinuation<Void, Never>?
        func waitToSubmit() async {
            await withCheckedContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission in
            await waitToSubmit()
            try beforeSubmission()
            return invoiceHash
        }, listRows: { [] })
        defer { coordinator.detach() }
        let wallet = WalletViewModel()
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        let firstSession = QuickPayPaymentCoordinator.SessionID(
            presentationID: UUID(), sendStateGeneration: app.sendStateGeneration, attempt: 0
        )
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in }, onConfirm: { _ in XCTFail("Retired screen must not navigate") }),
                        sessionID: firstSession)
        await fulfillment(of: [started], timeout: 2)

        // The payer rescans the same invoice while its payment waits: a new send attaches to the open payment.
        app.resetSendState()
        app.scannedLightningInvoice = invoice
        app.noteQuickPayChosen()
        let rescanSession = QuickPayPaymentCoordinator.SessionID(
            presentationID: UUID(), sendStateGeneration: app.sendStateGeneration, attempt: 0
        )
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in }, onConfirm: { _ in reviewed.fulfill() }),
                        sessionID: rescanSession)
        try await Task.sleep(nanoseconds: 200_000_000)
        app.noteAppLocked()
        try XCTUnwrap(continuation).resume()

        await fulfillment(of: [reviewed], timeout: 2)
        XCTAssertFalse(app.isQuickPayActive)
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testLockStopAfterAnotherSendTookOverLeavesItAlone() async throws {
        let invoiceHash = try Self.invoiceHash
        let app = appWithInvoice
        app.noteQuickPayChosen()
        let started = expectation(description: "Submission waiting")
        let stopped = expectation(description: "Submission stopped")
        var continuation: CheckedContinuation<Void, Never>?
        func waitToSubmit() async {
            await withCheckedContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission in
            await waitToSubmit()
            defer { stopped.fulfill() }
            try beforeSubmission()
            return invoiceHash
        }, listRows: { [] })
        defer { coordinator.detach() }
        coordinator.pay(
            app: app, wallet: WalletViewModel(), settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(onRoute: { _ in }, onConfirm: { _ in XCTFail("A replaced send must not navigate") })
        )
        await fulfillment(of: [started], timeout: 2)
        // Another send takes over and starts its own QuickPay, then the app locks.
        app.resetSendState()
        app.beginQuickPay(paymentHash: "other")
        app.noteAppLocked()
        try XCTUnwrap(continuation).resume()
        await fulfillment(of: [stopped], timeout: 2)
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(app.isQuickPayActive, "The other send's QuickPay must stay marked")
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testRecoveryOnlyStartWhoseRecordIsGoneOpensReviewWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        // The screen allowed the start only because the invoice was tracked after a lock; reconciliation removed
        // the record before the coordinator ran.
        XCTAssertNil(store.record(matching: invoiceHash))
        let coordinator = QuickPayPaymentCoordinator(store: store, sendBolt11: { _ in
            sendCount += 1
            return invoiceHash
        }, listRows: { [] })
        let reviewed = expectation(description: "Falls back to review")
        coordinator.pay(
            app: appWithInvoice,
            wallet: WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(onRoute: { XCTFail("Unexpected route \($0)") }, onConfirm: { _ in reviewed.fulfill() }),
            recoveryOnly: true
        )
        await fulfillment(of: [reviewed], timeout: 2)
        XCTAssertEqual(sendCount, 0)
        XCTAssertNil(store.record(matching: invoiceHash))

        // A normal start still sends.
        let route = await firstRoute(sendBolt11: { [store] _ in
            sendCount += 1
            store?.signalCompletion(paymentId: nil, paymentHash: invoiceHash, success: true)
            return invoiceHash
        })
        XCTAssertEqual(sendCount, 1, "A normal start sends; got \(String(describing: route))")
    }

    func testSendAfterSignalCompletionGoesToSuccess() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { [store] _ in
                store?.signalCompletion(paymentId: nil, paymentHash: invoiceHash, success: true)
                return invoiceHash
            }
        )

        guard case let .success(paymentId, _) = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertEqual(paymentId, invoiceHash)
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testCompleteSuccessAppliesRoutingFee() async throws {
        let invoiceHash = try Self.invoiceHash
        let wallet = WalletViewModel()
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                _ = holder.coordinator?.complete(
                    paymentId: nil,
                    paymentHash: invoiceHash,
                    success: true,
                    feePaidMsat: 12000
                )
                return invoiceHash
            },
            listRows: { [] }
        )
        holder.coordinator = coordinator

        let route = await firstRoute(from: coordinator, wallet: wallet)
        guard case .success = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertEqual(wallet.sendAmountSats, 1012)
    }

    func testAnEndingPaymentLeavesAnotherSendsAmountAlone() async throws {
        let invoiceHash = try Self.invoiceHash
        let (app, wallet) = (appWithInvoice, WalletViewModel())
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                app.resetSendState()
                wallet.sendAmountSats = 7000
                _ = holder.coordinator?.complete(paymentId: nil, paymentHash: invoiceHash, success: true, feePaidMsat: 12000)
                return invoiceHash
            },
            listRows: { [] }
        )
        holder.coordinator = coordinator

        let outcome = await firstOutcome(from: coordinator, app: app, wallet: wallet)
        guard case .route(.success) = outcome else {
            return XCTFail("Expected success, got \(String(describing: outcome))")
        }
        XCTAssertEqual(wallet.sendAmountSats, 7000)
    }

    func testAPendingPaymentThatEndsLeavesAnotherSendsAmountAlone() async {
        for ownsSend in [true, false] {
            let (app, wallet) = (AppViewModel(), WalletViewModel())
            app.sendSheetPendingResolution = SendSheetPendingResolution(paymentHash: "abcd", success: true, feePaidSats: 12)
            wallet.sendAmountSats = 7000
            var path: [SendRoute] = []
            let view = SendPendingScreen(
                paymentHash: "abcd", retryRoute: .quickpay, paymentRequest: nil, paykitPaymentRequestId: nil,
                routingCacheResetAttempted: false, ownsSend: { ownsSend },
                navigationPath: Binding(get: { path }, set: { path = $0 })
            )
            .environment(PaykitPaymentRequestManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(settings)
            .environmentObject(ActivityListViewModel())
            .environmentObject(app)
            .environmentObject(NavigationViewModel())
            .environmentObject(PubkyProfileManager())
            .environmentObject(SheetViewModel())
            .environmentObject(wallet)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = UIHostingController(rootView: view)
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }

            await eventually("the payment ends") { path == [.success(paymentId: "abcd")] }
            XCTAssertEqual(wallet.sendAmountSats, ownsSend ? 7012 : 7000)
        }
    }

    func testCompleteFailureAfterSendGoesToFailure() async throws {
        let invoiceHash = try Self.invoiceHash
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                _ = holder.coordinator?.complete(
                    paymentId: nil,
                    paymentHash: invoiceHash,
                    success: false
                )
                return invoiceHash
            },
            listRows: { [] }
        )
        holder.coordinator = coordinator

        let route = await firstRoute(from: coordinator)
        guard case .failure = route else {
            return XCTFail("Expected failure, got \(String(describing: route))")
        }
    }

    func testAmbiguousDispatchWithOpenRecordGoesPending() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw NodeError.PersistenceFailed(message: "io")
            }
        )

        guard case let .pending(paymentHash, retryRoute, _, _) = route else {
            return XCTFail("Expected pending, got \(String(describing: route))")
        }
        XCTAssertEqual(paymentHash, invoiceHash)
        XCTAssertEqual(retryRoute, .quickpay)
        XCTAssertNotNil(store.record(matching: invoiceHash))
    }

    func testAmbiguousDispatchWithFailedRowGoesToFailure() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw NodeError.PersistenceFailed(message: "io")
            },
            listRows: {
                [
                    QuickPayReconcileRow(
                        paymentId: "pid",
                        invoicePaymentHash: invoiceHash,
                        isOutboundBolt11: true,
                        status: .failed
                    ),
                ]
            }
        )

        guard case .failure = route else {
            return XCTFail("Expected failure, got \(String(describing: route))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testDuplicateDispatchWithOpenRecordGoesPending() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw NodeError.DuplicatePayment(message: "dup")
            }
        )

        guard case let .pending(paymentHash, retryRoute, _, _) = route else {
            return XCTFail("Expected pending, got \(String(describing: route))")
        }
        XCTAssertEqual(paymentHash, invoiceHash)
        XCTAssertEqual(retryRoute, .quickpay)
        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertGreaterThan(store.spentCentsToday(), 0)
    }

    func testDuplicateDispatchWithPendingLdkKeepsSpend() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw NodeError.DuplicatePayment(message: "dup")
            },
            listRows: {
                [
                    QuickPayReconcileRow(
                        paymentId: "pid",
                        invoicePaymentHash: invoiceHash,
                        isOutboundBolt11: true,
                        status: .pending
                    ),
                ]
            }
        )

        guard case let .pending(paymentHash, _, _, _) = route else {
            return XCTFail("Expected pending, got \(String(describing: route))")
        }
        XCTAssertEqual(paymentHash, invoiceHash)
        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertGreaterThan(store.spentCentsToday(), 0)
    }

    func testDuplicateDispatchWithSucceededLdkReleasesFreshReserveAndFails() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw NodeError.DuplicatePayment(message: "dup")
            },
            listRows: {
                [
                    QuickPayReconcileRow(
                        paymentId: "pid",
                        invoicePaymentHash: invoiceHash,
                        isOutboundBolt11: true,
                        status: .succeeded
                    ),
                ]
            }
        )

        guard case .failure = route else {
            return XCTFail("Expected failure, got \(String(describing: route))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    func testAmbiguousDispatchWithSucceededLdkKeepsSpend() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw NodeError.PersistenceFailed(message: "io")
            },
            listRows: {
                [
                    QuickPayReconcileRow(
                        paymentId: "pid",
                        invoicePaymentHash: invoiceHash,
                        isOutboundBolt11: true,
                        status: .succeeded
                    ),
                ]
            }
        )

        guard case let .success(paymentId, _) = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertEqual(paymentId, invoiceHash)
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertGreaterThan(store.spentCentsToday(), 0)
    }

    func testRepayOfSettledHashFailsWithoutDoubleCounting() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { [store] _ in
                sendCount += 1
                if sendCount == 1 {
                    store?.signalCompletion(paymentId: nil, paymentHash: invoiceHash, success: true)
                    return invoiceHash
                }
                throw NodeError.DuplicatePayment(message: "dup")
            },
            listRows: {
                [
                    QuickPayReconcileRow(
                        paymentId: "pid",
                        invoicePaymentHash: invoiceHash,
                        isOutboundBolt11: true,
                        status: .succeeded
                    ),
                ]
            }
        )

        let first = await firstRoute(from: coordinator)
        guard case .success = first else {
            return XCTFail("Expected success, got \(String(describing: first))")
        }
        let spent = store.spentCentsToday()
        XCTAssertGreaterThan(spent, 0)
        coordinator.detach()

        let second = await firstRoute(from: coordinator)
        guard case .failure = second else {
            return XCTFail("Expected failure, got \(String(describing: second))")
        }
        XCTAssertEqual(sendCount, 2)
        XCTAssertEqual(store.spentCentsToday(), spent)
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testLookupThrowOnDuplicateStillEmitsPending() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw NodeError.DuplicatePayment(message: "dup")
            },
            listRows: {
                throw NSError(domain: "QuickPayLookup", code: 1)
            }
        )

        guard case let .pending(paymentHash, _, _, _) = route else {
            return XCTFail("Expected pending, got \(String(describing: route))")
        }
        XCTAssertEqual(paymentHash, invoiceHash)
        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertGreaterThan(store.spentCentsToday(), 0)
    }

    func testRescanOfPendingHashReplaysPendingToNewSession() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                sendCount += 1
                throw NodeError.DuplicatePayment(message: "dup")
            },
            listRows: {
                [
                    QuickPayReconcileRow(
                        paymentId: "pid",
                        invoicePaymentHash: invoiceHash,
                        isOutboundBolt11: true,
                        status: .pending
                    ),
                ]
            }
        )

        let first = await firstRoute(from: coordinator)
        guard case .pending = first else {
            return XCTFail("Expected pending, got \(String(describing: first))")
        }
        coordinator.detach()
        let second = await firstRoute(from: coordinator)
        guard case let .pending(paymentHash, _, _, _) = second else {
            return XCTFail("Expected pending replay, got \(String(describing: second))")
        }
        XCTAssertEqual(paymentHash, invoiceHash)
        XCTAssertEqual(sendCount, 1)
        XCTAssertGreaterThan(store.spentCentsToday(), 0)
        XCTAssertNotNil(store.record(matching: invoiceHash))
    }

    func testZombieRescanReplaysPendingAfterDetach() async throws {
        let invoiceHash = try Self.invoiceHash
        let sendStarted = expectation(description: "send started")
        var sendCount = 0
        var didConfirm = false
        var sendCont: CheckedContinuation<String, Never>?
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                sendCount += 1
                return await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                    sendCont = cont
                    sendStarted.fulfill()
                }
            },
            listRows: { [] }
        )

        coordinator.pay(
            app: appWithInvoice,
            wallet: WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(onRoute: { _ in }, onConfirm: { _ in })
        )
        await fulfillment(of: [sendStarted], timeout: 2)
        coordinator.detach()

        var liveSendShouldNotEmit = true
        coordinator.pay(
            app: appWithInvoice,
            wallet: WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(
                onRoute: { _ in
                    if liveSendShouldNotEmit {
                        XCTFail("Live send should not emit yet")
                    }
                },
                onConfirm: { _ in didConfirm = true }
            )
        )
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(sendCount, 1)
        XCTAssertFalse(didConfirm)
        liveSendShouldNotEmit = false
        coordinator.detach()
        sendCont?.resume(returning: invoiceHash)
        XCTAssertNotNil(store.record(matching: invoiceHash))
    }

    func testPayIgnoresReentryUntilDetach() async throws {
        let invoiceHash = try Self.invoiceHash
        let sendStarted = expectation(description: "send started")
        var sendCount = 0
        var sendCont: CheckedContinuation<String, Never>?
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                sendCount += 1
                return await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                    sendCont = cont
                    sendStarted.fulfill()
                }
            },
            listRows: { [] }
        )

        coordinator.pay(
            app: appWithInvoice,
            wallet: WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(onRoute: { _ in }, onConfirm: { _ in })
        )
        await fulfillment(of: [sendStarted], timeout: 2)
        coordinator.pay(
            app: appWithInvoice,
            wallet: WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(onRoute: { _ in XCTFail("Re-entry should not emit") }, onConfirm: { _ in })
        )
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(sendCount, 1)
        coordinator.detach()
        sendCont?.resume(returning: invoiceHash)
    }

    func testSameSessionReattachesResultWithoutDispatchingAgain() async throws {
        let app = appWithInvoice
        let session = QuickPayPaymentCoordinator.SessionID(
            presentationID: UUID(), sendStateGeneration: app.sendStateGeneration, attempt: 0
        )
        let started = expectation(description: "Dispatch suspended")
        let delivered = expectation(description: "Reattached result delivered")
        var continuation: CheckedContinuation<Void, Never>?
        var sendCount = 0
        let coordinator = QuickPayPaymentCoordinator(store: store, sendBolt11: { _ in
            sendCount += 1
            await withCheckedContinuation {
                continuation = $0
                started.fulfill()
            }
            throw NodeError.InvalidInvoice(message: "Fixture rejection")
        }, listRows: { [] })
        defer { coordinator.detach() }
        let wallet = WalletViewModel()
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in XCTFail("Retired callback must not navigate") }, onConfirm: { _ in }),
                        sessionID: session)
        await fulfillment(of: [started], timeout: 2)
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { route in
                            guard case .failure = route else { return XCTFail("Expected rejection result") }
                            delivered.fulfill()
                        }, onConfirm: { _ in }), sessionID: session)
        try XCTUnwrap(continuation).resume()
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(sendCount, 1)
    }

    func testSameSessionReattachesAfterEarlySettlement() async throws {
        let invoiceHash = try Self.invoiceHash
        let app = appWithInvoice
        let session = QuickPayPaymentCoordinator.SessionID(
            presentationID: UUID(), sendStateGeneration: app.sendStateGeneration, attempt: 0
        )
        let started = expectation(description: "Dispatch suspended before return")
        let delivered = expectation(description: "Reattached settled result delivered")
        var continuation: CheckedContinuation<Void, Never>?
        let coordinator = QuickPayPaymentCoordinator(store: store, sendBolt11: { _ in
            await withCheckedContinuation {
                continuation = $0
                started.fulfill()
            }
            return invoiceHash
        }, listRows: { [] })
        defer { coordinator.detach() }
        let wallet = WalletViewModel()
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in XCTFail("Retired callback must not navigate") }, onConfirm: { _ in }),
                        sessionID: session)
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(coordinator.complete(paymentId: nil, paymentHash: invoiceHash, success: true).wasQuickPay)
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { route in
                            guard case .success = route else { return XCTFail("Expected settled result") }
                            delivered.fulfill()
                        }, onConfirm: { _ in }), sessionID: session)
        try XCTUnwrap(continuation).resume()
        await fulfillment(of: [delivered], timeout: 2)
    }

    func testHasOpenIsTrueForLiveOpOrRecoveredRow() async throws {
        let invoiceHash = try Self.invoiceHash
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in throw NodeError.DuplicatePayment(message: "dup") },
            listRows: { [] }
        )
        XCTAssertFalse(coordinator.hasOpen(invoiceHash))

        _ = await firstRoute(from: coordinator)
        XCTAssertTrue(coordinator.hasOpen(invoiceHash))

        XCTAssertNotNil(
            try store.reserveBound(
                paymentHash: "recovered-hash",
                amountSats: 500,
                enabled: true,
                thresholdUsd: 5,
                multiplier: 5,
                rates: rates
            )
        )
        XCTAssertTrue(coordinator.hasOpen("recovered-hash"))
        XCTAssertTrue(coordinator.complete(paymentId: nil, paymentHash: invoiceHash, success: true).wasQuickPay)
        XCTAssertFalse(coordinator.hasOpen(invoiceHash))
    }

    func testUnattributableFailedEventAgainstSubmittingRetains() throws {
        let invoiceHash = try Self.invoiceHash
        XCTAssertNotNil(
            try store.reserveBound(
                paymentHash: invoiceHash,
                amountSats: 1000,
                enabled: true,
                thresholdUsd: 5,
                multiplier: 5,
                rates: rates
            )
        )
        let coordinator = QuickPayPaymentCoordinator(store: store, sendBolt11: { _ in invoiceHash }, listRows: { [] })

        let outcome = coordinator.complete(paymentId: "stale-pid", paymentHash: invoiceHash, success: false)

        XCTAssertEqual(outcome, .none)
        XCTAssertEqual(store.spentCentsToday(), 500)
        XCTAssertNotNil(store.record(matching: invoiceHash))
    }

    func testReconcileDuringLiveDispatchedOpDoesNotStealCompletion() async throws {
        let invoiceHash = try Self.invoiceHash
        let sendStarted = expectation(description: "send started")
        var sendCont: CheckedContinuation<String, Never>?
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                return await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                    sendCont = cont
                    sendStarted.fulfill()
                }
            },
            listRows: {
                [
                    QuickPayReconcileRow(
                        paymentId: "pid",
                        invoicePaymentHash: invoiceHash,
                        isOutboundBolt11: true,
                        status: .succeeded
                    ),
                ]
            }
        )

        coordinator.pay(
            app: appWithInvoice,
            wallet: WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(onRoute: { _ in }, onConfirm: { _ in })
        )
        await fulfillment(of: [sendStarted], timeout: 2)
        XCTAssertNotNil(store.record(matching: invoiceHash))
        let spent = store.spentCentsToday()
        XCTAssertGreaterThan(spent, 0)

        store.reconcile(
            rows: [
                QuickPayReconcileRow(
                    paymentId: "pid",
                    invoicePaymentHash: invoiceHash,
                    isOutboundBolt11: true,
                    status: .succeeded
                ),
            ],
            liveSubmittingHashes: coordinator.liveSubmittingHashes
        )
        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), spent)

        let outcome = coordinator.complete(paymentId: "pid", paymentHash: invoiceHash, success: true)
        XCTAssertTrue(outcome.wasQuickPay)
        XCTAssertEqual(store.spentCentsToday(), spent)
        XCTAssertNil(store.record(matching: invoiceHash))
        sendCont?.resume(returning: invoiceHash)
    }

    func testRecoveredHashThatLdkSucceededGoesToSuccess() async throws {
        let invoiceHash = try Self.invoiceHash
        var sent = false
        XCTAssertNotNil(
            try store.reserveBound(
                paymentHash: invoiceHash,
                amountSats: 1000,
                enabled: true,
                thresholdUsd: 5,
                multiplier: 5,
                rates: rates
            )
        )

        let route = await firstRoute(
            sendBolt11: { _ in
                sent = true
                return invoiceHash
            },
            listRows: {
                [
                    QuickPayReconcileRow(
                        paymentId: "pid",
                        invoicePaymentHash: invoiceHash,
                        isOutboundBolt11: true,
                        status: .succeeded
                    ),
                ]
            }
        )

        XCTAssertFalse(sent)
        guard case let .success(paymentId, _) = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertEqual(paymentId, invoiceHash)
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 500)
    }

    func testSecondPayOfInFlightHashDoesNotFallBackToConfirm() async throws {
        let invoiceHash = try Self.invoiceHash
        let sendStarted = expectation(description: "send started")
        let firstSettled = expectation(description: "first settled")
        var sendCount = 0
        var didConfirm = false
        var sendCont: CheckedContinuation<Void, Never>?

        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { [store] _ in
                sendCount += 1
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    sendCont = cont
                    sendStarted.fulfill()
                }
                store?.signalCompletion(paymentId: nil, paymentHash: invoiceHash, success: true)
                return invoiceHash
            },
            listRows: { [] }
        )

        coordinator.pay(
            app: appWithInvoice,
            wallet: WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(
                onRoute: { _ in firstSettled.fulfill() },
                onConfirm: { _ in didConfirm = true }
            )
        )
        await fulfillment(of: [sendStarted], timeout: 2)

        coordinator.pay(
            app: appWithInvoice,
            wallet: WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(
                onRoute: { _ in XCTFail("Second pay should not emit a route") },
                onConfirm: { _ in didConfirm = true }
            )
        )
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(sendCount, 1)
        XCTAssertFalse(didConfirm)

        sendCont?.resume()
        await fulfillment(of: [firstSettled], timeout: 2)
        XCTAssertEqual(sendCount, 1)
        XCTAssertFalse(didConfirm)
    }

    func testDisabledFreshPaymentFallsBackToConfirmWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        settings.storeQuickpaySettings(enabled: false)
        var sent = false
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                sent = true
                return invoiceHash
            },
            listRows: { [] }
        )

        let outcome = await firstOutcome(from: coordinator)

        XCTAssertFalse(sent)
        guard case .confirm(.confirm) = outcome else {
            return XCTFail("Expected confirm fallback, got \(String(describing: outcome))")
        }
        XCTAssertFalse(coordinator.hasOpen(invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    func testDisabledRepayAfterFailedRecordIsReconciledAwayFallsBackToConfirm() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        settings.storeQuickpaySettings(enabled: false)
        var sent = false
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                sent = true
                return invoiceHash
            },
            listRows: {
                [QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: invoiceHash, isOutboundBolt11: true, status: .failed)]
            }
        )
        // Routing still opens QuickPay for the saved hash while it is disabled.
        XCTAssertTrue(coordinator.hasOpen(invoiceHash))

        coordinator.reconcileOpenPayments()
        for _ in 0 ..< 200 where store.record(matching: invoiceHash) != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(store.record(matching: invoiceHash))

        let outcome = await firstOutcome(from: coordinator)

        XCTAssertFalse(sent)
        guard case .confirm(.confirm) = outcome else {
            return XCTFail("Expected confirm fallback, got \(String(describing: outcome))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    func testDisabledSubmittedPendingRecordStaysPendingWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        settings.storeQuickpaySettings(enabled: false)
        var sent = false

        let route = await firstRoute(
            sendBolt11: { _ in
                sent = true
                return invoiceHash
            },
            listRows: {
                [QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: invoiceHash, isOutboundBolt11: true, status: .pending)]
            }
        )

        XCTAssertFalse(sent)
        guard case let .pending(paymentHash, _, _, _) = route else {
            return XCTFail("Expected pending, got \(String(describing: route))")
        }
        XCTAssertEqual(paymentHash, invoiceHash)
        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 500)
    }

    func testDisabledSubmittedRecordThatLdkSucceededSettlesWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        settings.storeQuickpaySettings(enabled: false)
        var sent = false

        let route = await firstRoute(
            sendBolt11: { _ in
                sent = true
                return invoiceHash
            },
            listRows: {
                [QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: invoiceHash, isOutboundBolt11: true, status: .succeeded)]
            }
        )

        XCTAssertFalse(sent)
        guard case .success = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 500)
    }

    func testDisabledLnurlFallsBackToConfirmBeforeFetchingInvoice() async {
        settings.storeQuickpaySettings(enabled: false)
        var sent = false
        let app = AppViewModel()
        let wallet = WalletViewModel()
        // The `.invalid` callback never resolves, so a fetch would surface as a failure route instead of the fallback.
        app.lnurlPayData = LnurlPayData(
            uri: "https://lnurl.invalid/pay", callback: "https://lnurl.invalid/callback",
            minSendable: 1_000_000, maxSendable: 1_000_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { bolt11 in
                sent = true
                return bolt11
            },
            listRows: { [] }
        )

        let outcome = await firstOutcome(from: coordinator, app: app, wallet: wallet)

        XCTAssertFalse(sent)
        guard case .confirm(.lnurlPayConfirm) = outcome else {
            return XCTFail("Expected LNURL confirm fallback, got \(String(describing: outcome))")
        }
        XCTAssertNil(wallet.sendAmountSats)
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    private func reserveSubmittedRecord(_ invoiceHash: String) throws {
        XCTAssertNotNil(
            try store.reserveBound(
                paymentHash: invoiceHash,
                amountSats: 1000,
                enabled: true,
                thresholdUsd: 5,
                multiplier: 5,
                rates: rates
            )
        )
        store.markSubmitted(invoicePaymentHash: invoiceHash, paymentId: "pid")
    }

    private func firstRoute(
        sendBolt11: @escaping (String) async throws -> String,
        listRows: @escaping () async throws -> [QuickPayReconcileRow]? = { [] }
    ) async -> SendRoute? {
        let coordinator = QuickPayPaymentCoordinator(store: store, sendBolt11: sendBolt11, listRows: listRows)
        return await firstRoute(from: coordinator)
    }

    private func firstRoute(from coordinator: QuickPayPaymentCoordinator, wallet: WalletViewModel? = nil) async -> SendRoute? {
        guard case let .route(route) = await firstOutcome(from: coordinator, wallet: wallet) else { return nil }
        return route
    }

    private enum PayOutcome {
        case route(SendRoute)
        case confirm(SendRoute)
    }

    private func firstOutcome(
        from coordinator: QuickPayPaymentCoordinator,
        app: AppViewModel? = nil,
        wallet: WalletViewModel? = nil
    ) async -> PayOutcome? {
        var outcome: PayOutcome?
        let exp = expectation(description: "outcome")
        coordinator.pay(
            app: app ?? appWithInvoice,
            wallet: wallet ?? WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(
                onRoute: {
                    outcome = .route($0)
                    exp.fulfill()
                },
                onConfirm: {
                    outcome = .confirm($0)
                    exp.fulfill()
                }
            )
        )
        await fulfillment(of: [exp], timeout: 2)
        return outcome
    }

    private func presentation(
        onRoute: @escaping (SendRoute) -> Void,
        onConfirm: @escaping (SendRoute) -> Void
    ) -> QuickPayPaymentCoordinator.Presentation {
        QuickPayPaymentCoordinator.Presentation(
            appendRoute: onRoute,
            replaceQuickPay: onConfirm,
            addPendingPaymentHash: { _ in },
            routingCacheResetAttempted: false
        )
    }

    private var appWithInvoice: AppViewModel {
        let app = AppViewModel()
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: Self.regtestBolt11,
            paymentHash: Data(),
            amountSatoshis: 1000,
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

    private static var invoiceHash: String {
        get throws {
            try Bolt11.parse(regtestBolt11).paymentHash
        }
    }

    private final class CoordinatorHolder {
        var coordinator: QuickPayPaymentCoordinator?
    }

    private static let regtestBolt11 =
        "lnbcrt200n1p5hn4c8dqqnp4qwrgh4a03djj2sl34465uwnxhva0gtpjm4u8kvzgc5jergrkm9syypp55lwcgfpkdwuknmekjgted72n0ddl5qtaha7knk7c9n7yrjr4auassp5jgqw0a9w33e2ta4j7gyjrvsvu0lv844w895305nd8spnknq3f2hq9qyysgqcqzp2xqyz5vqrzjq29gjy9sqjrrp48tz7hj2e5vm4l2dukc4csf2mn6qm32u3hted5leapyqqqqqqqtcsqqqqlgqqqqqqgq2qd2gk64eg2kfxtdaryrlh98hvu97jdaxz2ma7aeyuy2uy9vkn9x5qft47p9taju297xnrehva20xcfml7wacuv737xv3xjjzyrtplcxqpfpu9dt"
}
