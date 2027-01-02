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
        guard case let .pending(paymentHash, retryRoute, _) = route else {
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

    func testLockWhileTheRailWaitsToSubmitOpensReviewWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        let app = appWithInvoice
        app.noteQuickPayChosen()
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, _ in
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

    func testStopWrappedByTheLdkQueueOpensReviewWithoutSending() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        let app = appWithInvoice
        app.noteQuickPayChosen()
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, _ in
            app.noteAppLocked()
            // The LDK send runs its check on `ServiceQueue`, which wraps what it throws.
            return try await Bitkit.LightningService.submitPayment(beforeSubmission: beforeSubmission) {
                sendCount += 1
                return invoiceHash
            }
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
        var reviews = 0
        var continuation: CheckedContinuation<Void, Never>?
        func waitToSubmit() async {
            await withCheckedContinuation { continuation = $0 }
        }
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, _ in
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
        await eventually("the payment waits to be sent") { continuation != nil }
        // The QuickPay screen reattaches while the payment waits to be submitted, then the app locks.
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in }, onConfirm: { _ in reviews += 1 }),
                        sessionID: session)
        app.noteAppLocked()
        try XCTUnwrap(continuation).resume()

        await eventually("the review opens") { reviews == 1 }
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testLockStopAfterARescanOpensReviewOnTheRescannedScreen() async throws {
        let invoiceHash = try Self.invoiceHash
        let app = appWithInvoice
        let invoice = app.scannedLightningInvoice
        app.noteQuickPayChosen()
        var reviews = 0
        var continuation: CheckedContinuation<Void, Never>?
        func waitToSubmit() async {
            await withCheckedContinuation { continuation = $0 }
        }
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, _ in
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
        await eventually("the payment waits to be sent") { continuation != nil }

        // The payer rescans the same invoice while its payment waits: a new send attaches to the open payment.
        app.resetSendState()
        app.scannedLightningInvoice = invoice
        app.noteQuickPayChosen()
        let rescanSession = QuickPayPaymentCoordinator.SessionID(
            presentationID: UUID(), sendStateGeneration: app.sendStateGeneration, attempt: 0
        )
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in }, onConfirm: { _ in reviews += 1 }),
                        sessionID: rescanSession)
        await eventually("the new send joins the open payment") { app.isQuickPayActive }
        app.noteAppLocked()
        try XCTUnwrap(continuation).resume()

        await eventually("the rescanned screen opens the review") { reviews == 1 }
        XCTAssertFalse(app.isQuickPayActive)
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testLockStopAfterAnotherSendTookOverLeavesItAlone() async throws {
        let invoiceHash = try Self.invoiceHash
        let app = appWithInvoice
        app.noteQuickPayChosen()
        var continuation: CheckedContinuation<Void, Never>?
        func waitToSubmit() async {
            await withCheckedContinuation { continuation = $0 }
        }
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, _ in
            await waitToSubmit()
            try beforeSubmission()
            return invoiceHash
        }, listRows: { [] })
        defer { coordinator.detach() }
        coordinator.pay(
            app: app, wallet: WalletViewModel(), settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(onRoute: { _ in }, onConfirm: { _ in XCTFail("A replaced send must not navigate") })
        )
        await eventually("the payment waits to be sent") { continuation != nil }
        // Another send takes over and starts its own QuickPay, then the app locks.
        app.resetSendState()
        app.beginQuickPay(paymentHash: "other")
        app.noteAppLocked()
        try XCTUnwrap(continuation).resume()
        await eventually("the stopped payment is over") { store.record(matching: invoiceHash) == nil }

        XCTAssertTrue(app.isQuickPayActive, "The other send's QuickPay must stay marked")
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
        var reviews = 0
        coordinator.pay(
            app: appWithInvoice,
            wallet: WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(onRoute: { XCTFail("Unexpected route \($0)") }, onConfirm: { _ in reviews += 1 }),
            recoveryOnly: true
        )
        await eventually("the review opens") { reviews == 1 }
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

    func testASendThatThrowsAfterItsSuccessWasHandledGoesToSuccess() async throws {
        let invoiceHash = try Self.invoiceHash
        let wallet = WalletViewModel()
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                _ = holder.coordinator?.complete(paymentId: nil, paymentHash: invoiceHash, success: true, feePaidMsat: 12000)
                throw NodeError.PersistenceFailed(message: "io")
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

    func testAnInvoiceReportedPaidGoesToSuccessWithoutCountingAgainstTheDailyLimit() async throws {
        let invoiceHash = try Self.invoiceHash
        let wallet = WalletViewModel()
        var sendCount = 0
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                sendCount += 1
                return invoiceHash
            },
            listRows: { [] },
            reportedPaidFeeSats: { $0 == invoiceHash ? 12 : nil }
        )

        let route = await firstRoute(from: coordinator, wallet: wallet)

        guard case .success = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertEqual(sendCount, 0)
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.backupSnapshot().spentCents, 0)
        XCTAssertEqual(wallet.sendAmountSats, 1012)
    }

    /// The send finds the invoice paid and returns without its submission check. The node lists the earlier payment, as after a
    /// restart, or tells of its success while the send is checked.
    func testAnInvoiceThatWasPaidBeforeGoesToSuccessWithItsFeeWithoutCountingAgain() async throws {
        let invoiceHash = try Self.invoiceHash
        let service = Bitkit.LightningService.shared
        let (nodePayments, attemptRail) = (service.nodePayments, service.attemptRail(paymentHash: invoiceHash))
        defer {
            service.nodePayments = nodePayments
            service.noteAttempt(on: attemptRail ?? .channelFree, paymentHash: invoiceHash)
        }
        service.noteAttempt(on: .ldk, paymentHash: invoiceHash)
        let paid = LDKNode.PaymentDetails(
            id: invoiceHash, kind: .bolt11(hash: invoiceHash, preimage: nil, secret: nil, description: nil, bolt11: ""),
            amountMsat: 1_000_000, feePaidMsat: 12000, direction: .outbound, status: .succeeded, latestUpdateTimestamp: 0
        )
        for isToldMeanwhile in [false, true] {
            service.nodePayments = { isToldMeanwhile ? [] : [paid] }
            let wallet = WalletViewModel()
            let holder = CoordinatorHolder()
            let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, _, _ in
                if isToldMeanwhile {
                    _ = holder.coordinator?.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: true, feePaidMsat: 12000)
                }
                return invoiceHash
            }, listRows: { [] })
            holder.coordinator = coordinator

            let route = await firstRoute(from: coordinator, wallet: wallet)

            guard case .success = route else {
                return XCTFail("Expected success, got \(String(describing: route)), told meanwhile: \(isToldMeanwhile)")
            }
            XCTAssertNil(store.record(matching: invoiceHash))
            XCTAssertEqual(store.spentCentsToday(), 0, "Told meanwhile: \(isToldMeanwhile)")
            XCTAssertEqual(wallet.sendAmountSats, 1012)
        }
    }

    /// Its failure arrives while the payments are read, which still show it as pending.
    func testAPaymentRefusedAsADuplicateEndsWithTheEarlierPaymentsFailure() async throws {
        let invoiceHash = try Self.invoiceHash
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            submit: { _, _, _ in throw NodeError.DuplicatePayment(message: "dup") },
            listRows: {
                _ = holder.coordinator?.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: false)
                return [Self.row(invoiceHash, .pending)]
            }
        )
        holder.coordinator = coordinator

        let route = await firstRoute(from: coordinator)

        guard case .failure = route else {
            return XCTFail("Expected failure, got \(String(describing: route))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    /// Its failure arrives before the send is refused, and the payments still show it as pending when they are first read.
    func testAStalePendingRowIsReadAgainAfterAFailureToldBeforeARefusedDuplicate() async throws {
        let invoiceHash = try Self.invoiceHash
        var reads = 0
        let route = await routeOfARefusedDuplicateAfterAFailure(listRows: {
            reads += 1
            return [Self.row(invoiceHash, reads == 1 ? .pending : .failed)]
        })

        guard case .failure = route else {
            return XCTFail("Expected failure, got \(String(describing: route))")
        }
        XCTAssertEqual(reads, 2)
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    func testAPaymentListedAsPendingStaysPendingAfterAFailureToldBeforeARefusedDuplicate() async throws {
        let invoiceHash = try Self.invoiceHash
        var reads = 0
        let route = await routeOfARefusedDuplicateAfterAFailure(listRows: {
            reads += 1
            return [Self.row(invoiceHash, .pending)]
        })

        guard case .pending = route else {
            return XCTFail("Expected pending, got \(String(describing: route))")
        }
        XCTAssertEqual(reads, 4)
        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertGreaterThan(store.spentCentsToday(), 0)
    }

    func testAListThatCantBeReadStaysPendingAfterAFailureToldBeforeARefusedDuplicate() async throws {
        let invoiceHash = try Self.invoiceHash
        var reads = 0
        let route = await routeOfARefusedDuplicateAfterAFailure(listRows: {
            reads += 1
            return nil
        })

        guard case .pending = route else {
            return XCTFail("Expected pending, got \(String(describing: route))")
        }
        XCTAssertEqual(reads, 4)
        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertGreaterThan(store.spentCentsToday(), 0)
    }

    func testALookUpThatEndsAfterTheInvoiceWasPaidAgainLeavesTheNewReservation() async throws {
        let invoiceHash = try Self.invoiceHash
        let holder = CoordinatorHolder()
        var sends = 0
        var reads = 0
        var heldRead: CheckedContinuation<Void, Never>?
        var heldSend: CheckedContinuation<Void, Never>?
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, _ in
            sends += 1
            if sends == 1 {
                _ = holder.coordinator?.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: false)
                try beforeSubmission()
                throw NodeError.DuplicatePayment(message: "dup")
            }
            await withCheckedContinuation { heldSend = $0 }
            throw NodeError.InvalidInvoice(message: "over")
        }, listRows: {
            reads += 1
            if reads == 1 {
                return [Self.row(invoiceHash, .pending)]
            }
            await withCheckedContinuation { heldRead = $0 }
            return [Self.row(invoiceHash, .failed)]
        })
        holder.coordinator = coordinator
        defer { coordinator.detach() }
        let wallet = WalletViewModel()
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        coordinator.pay(app: appWithInvoice, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in }, onConfirm: { _ in }))
        await eventually("the list is read again") { heldRead != nil }
        // The failure arrives during that read, and the invoice is scanned again.
        coordinator.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: false)
        XCTAssertNil(store.record(matching: invoiceHash))
        coordinator.detach()
        coordinator.pay(app: appWithInvoice, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in }, onConfirm: { _ in }))
        await eventually("the second payment waits to be sent") { heldSend != nil }

        try XCTUnwrap(heldRead).resume()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertGreaterThan(store.spentCentsToday(), 0)
        try XCTUnwrap(heldSend).resume()
        await eventually("the second payment ends") { store.record(matching: invoiceHash) == nil }
    }

    func testAnotherSendsSuccessDuringTheLookUpOfARefusedDuplicateIsntCounted() async throws {
        let invoiceHash = try Self.invoiceHash
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, _ in
            try beforeSubmission()
            throw NodeError.DuplicatePayment(message: "dup")
        }, listRows: {
            _ = holder.coordinator?.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: true)
            return [Self.row(invoiceHash, .pending)]
        })
        holder.coordinator = coordinator

        _ = await firstRoute(from: coordinator)

        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    func testAnotherSendsSuccessAfterARefusedDuplicateOpenedPendingIsntCounted() async throws {
        let invoiceHash = try Self.invoiceHash
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            submit: { _, _, _ in throw NodeError.DuplicatePayment(message: "dup") },
            listRows: { [Self.row(invoiceHash, .pending)] }
        )

        let route = await firstRoute(from: coordinator)

        guard case .pending = route else {
            return XCTFail("Expected pending, got \(String(describing: route))")
        }
        XCTAssertGreaterThan(store.spentCentsToday(), 0, "Held while the outcome is open")
        coordinator.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: true)
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    /// The node looks for a repeat only after the send is admitted. Spark can refuse a retry of an attempt that went out.
    func testADuplicateRefusedAfterAdmissionIsntCountedOnlyWhenTheNodeRefusedIt() async throws {
        let invoiceHash = try Self.invoiceHash
        for (rail, isCounted) in [(Bitkit.LightningPaymentRail.ldk, false), (.channelFree, true)] {
            defaults.removePersistentDomain(forName: suiteName)
            let coordinator = QuickPayPaymentCoordinator(
                store: store,
                submit: { _, beforeSubmission, onAdmitted in
                    try beforeSubmission()
                    onAdmitted(rail)
                    throw NodeError.DuplicatePayment(message: "dup")
                },
                listRows: { [Self.row(invoiceHash, .pending)] }
            )

            let route = await firstRoute(from: coordinator)

            guard case .pending = route else {
                return XCTFail("Expected pending, got \(String(describing: route))")
            }
            let outcome = coordinator.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: true)
            XCTAssertNil(store.record(matching: invoiceHash))
            XCTAssertEqual(store.spentCentsToday() > 0, isCounted, "\(rail)")
            XCTAssertEqual(outcome.shownFeeSats(feePaidMsat: 12000), 12, "Sent shows it, counted or not")
        }
    }

    /// Sent before the app was ended: nothing is sent again, and it counts once.
    func testQuickPaysOwnSendOpenedAgainAfterARestartIsCountedOnce() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        let spent = store.spentCentsToday()
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                XCTFail("Nothing is sent again")
                return invoiceHash
            },
            listRows: { [Self.row(invoiceHash, .pending)] }
        )

        _ = await firstRoute(from: coordinator)
        coordinator.complete(paymentId: "pid", paymentHash: invoiceHash, success: true)

        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), spent)
    }

    func testARefusedDuplicateReportedPaidSinceIsntCountedWhenItIsOpenedAgain() async throws {
        let invoiceHash = try Self.invoiceHash
        var isPaid = false
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            submit: { _, _, _ in throw NodeError.DuplicatePayment(message: "dup") },
            listRows: { [Self.row(invoiceHash, .pending)] },
            reportedPaidFeeSats: { _ in isPaid ? 12 : nil }
        )
        let first = await firstRoute(from: coordinator)
        guard case .pending = first else {
            return XCTFail("Expected pending, got \(String(describing: first))")
        }

        isPaid = true
        coordinator.detach()
        let second = await firstRoute(from: coordinator)

        guard case .success = second else {
            return XCTFail("Expected success, got \(String(describing: second))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    /// The send returns the hash another send of the invoice paid, without having been admitted itself.
    func testAnotherSendsPaymentReturnedAfterARefusalIsntCounted() async throws {
        let invoiceHash = try Self.invoiceHash
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, _ in
            try beforeSubmission()
            _ = holder.coordinator?.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: true)
            return invoiceHash
        }, listRows: { [] })
        holder.coordinator = coordinator

        let route = await firstRoute(from: coordinator)

        guard case .success = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    func testAFailureToldBeforeTheSendLeavesDoesntEndIt() async throws {
        let invoiceHash = try Self.invoiceHash
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, onAdmitted in
            // An earlier attempt's.
            let outcome = holder.coordinator?.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: false)
            XCTAssertEqual(outcome, QuickPayCompletionOutcome.none)
            try beforeSubmission()
            onAdmitted(.ldk)
            _ = holder.coordinator?.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: true, feePaidMsat: 12000)
            return invoiceHash
        }, listRows: { [] })
        holder.coordinator = coordinator

        let route = await firstRoute(from: coordinator)

        guard case .success = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertGreaterThan(store.spentCentsToday(), 0, "It counts")
    }

    func testAnOpenRecordOfAnInvoiceReportedPaidGoesToSuccessWithTheReportedFee() async throws {
        let invoiceHash = try Self.invoiceHash
        let failed = QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: invoiceHash, isOutboundBolt11: true, status: .failed)
        for listed in [nil, [failed]] {
            store = QuickPaySpendStore(defaults: defaults, dayKey: { "2026-08-15" })
            try reserveSubmittedRecord(invoiceHash)
            let spentCents = store.backupSnapshot().spentCents
            let wallet = WalletViewModel()
            var sendCount = 0
            let coordinator = QuickPayPaymentCoordinator(
                store: store,
                sendBolt11: { _ in
                    sendCount += 1
                    return invoiceHash
                },
                listRows: { listed },
                reportedPaidFeeSats: { $0 == invoiceHash ? 12 : nil }
            )

            let route = await firstRoute(from: coordinator, wallet: wallet)

            guard case .success = route else {
                return XCTFail("Expected success, got \(String(describing: route))")
            }
            XCTAssertEqual(sendCount, 0)
            XCTAssertNil(store.record(matching: invoiceHash))
            XCTAssertEqual(store.backupSnapshot().spentCents, spentCents)
            XCTAssertEqual(wallet.sendAmountSats, 1012)
        }
    }

    func testAnEndThatArrivesWhileAnOpenRecordIsLookedUpShowsSentWithItsFee() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        let wallet = WalletViewModel()
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in invoiceHash },
            listRows: {
                _ = holder.coordinator?.complete(paymentId: "pid", paymentHash: invoiceHash, success: true, feePaidMsat: 12000)
                return []
            },
            reportedPaidFeeSats: { _ in nil }
        )
        holder.coordinator = coordinator

        let route = await firstRoute(from: coordinator, wallet: wallet)

        guard case .success = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertEqual(wallet.sendAmountSats, 1012)
    }

    /// The failure is an earlier attempt's, told before Spark reports the payment.
    func testAReportedPaymentBeatsAFailureToldBeforeItWhileItsRecordIsLookedUp() async throws {
        let invoiceHash = try Self.invoiceHash
        for isReservedAnew in [false, true] {
            store = QuickPaySpendStore(defaults: defaults, dayKey: { "2026-08-15" })
            try reserveSubmittedRecord(invoiceHash)
            let spentCents = store.spentCentsToday()
            let wallet = WalletViewModel()
            let holder = CoordinatorHolder()
            var isReported = false
            let coordinator = QuickPayPaymentCoordinator(
                store: store,
                sendBolt11: { _ in invoiceHash },
                listRows: { [self] in
                    _ = holder.coordinator?.complete(paymentId: "pid", paymentHash: invoiceHash, success: false)
                    if isReservedAnew {
                        try reserveSubmittedRecord(invoiceHash)
                        _ = holder.coordinator?.complete(paymentId: "pid", paymentHash: invoiceHash, success: true)
                    }
                    isReported = true
                    return []
                },
                reportedPaidFeeSats: { _ in isReported ? 12 : nil }
            )
            holder.coordinator = coordinator

            let route = await firstRoute(from: coordinator, wallet: wallet)

            guard case .success = route else {
                return XCTFail("Expected success, got \(String(describing: route))")
            }
            XCTAssertEqual(wallet.sendAmountSats, 1012)
            XCTAssertEqual(store.spentCentsToday(), spentCents, "reserved anew: \(isReservedAnew)")
        }
    }

    func testAnInvoiceReportedPaidAsItsSendThrowsShowsTheReportedFee() async throws {
        let invoiceHash = try Self.invoiceHash
        for status in [nil, .pending, .failed, .succeeded] as [QuickPayReconcileRow.Status?] {
            store = QuickPaySpendStore(defaults: defaults, dayKey: { "2026-08-15" })
            let spentCents = store.spentCentsToday()
            let wallet = WalletViewModel()
            var isReported = false
            let coordinator = QuickPayPaymentCoordinator(
                store: store,
                sendBolt11: { _ in
                    isReported = true
                    throw URLError(.networkConnectionLost)
                },
                listRows: { status.map { [Self.row(invoiceHash, $0)] } },
                reportedPaidFeeSats: { _ in isReported ? 12 : nil }
            )

            let route = await firstRoute(from: coordinator, wallet: wallet)

            guard case .success = route else {
                return XCTFail("Listed as \(String(describing: status)): expected success, got \(String(describing: route))")
            }
            XCTAssertEqual(wallet.sendAmountSats, 1012)
            XCTAssertNil(store.record(matching: invoiceHash))
            XCTAssertGreaterThan(store.spentCentsToday(), spentCents, "It counts against the daily limit")
        }
    }

    /// An earlier attempt's failure gave the amount back before Spark reported the payment.
    func testAPaymentReportedPaidAfterAToldFailureShowsAsPaidAndCounts() async throws {
        let invoiceHash = try Self.invoiceHash
        for sendThrows in [false, true] {
            store = QuickPaySpendStore(defaults: defaults, dayKey: { "2026-08-15" })
            let spentCents = store.spentCentsToday()
            let wallet = WalletViewModel()
            let holder = CoordinatorHolder()
            var isReported = false
            let coordinator = QuickPayPaymentCoordinator(
                store: store,
                sendBolt11: { _ in
                    _ = holder.coordinator?.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: false)
                    isReported = true
                    if sendThrows {
                        throw URLError(.networkConnectionLost)
                    }
                    return invoiceHash
                },
                listRows: { [] },
                reportedPaidFeeSats: { _ in isReported ? 12 : nil }
            )
            holder.coordinator = coordinator

            let route = await firstRoute(from: coordinator, wallet: wallet)

            guard case .success = route else {
                return XCTFail("The send throws: \(sendThrows), got \(String(describing: route))")
            }
            XCTAssertEqual(wallet.sendAmountSats, 1012)
            XCTAssertGreaterThan(store.spentCentsToday(), spentCents, "It counts against the daily limit")
        }
    }

    func testAPendingInvoiceReportedPaidSinceGoesToSuccessWhenItIsOpenedAgain() async throws {
        let invoiceHash = try Self.invoiceHash
        for isClosedBefore in [false, true] {
            store = QuickPaySpendStore(defaults: defaults, dayKey: { "2026-08-15" })
            let holder = CoordinatorHolder()
            var (sendCount, isListed, isReported) = (0, false, false)
            let coordinator = QuickPayPaymentCoordinator(
                store: store,
                sendBolt11: { _ in
                    sendCount += 1
                    if isClosedBefore {
                        holder.coordinator?.detach()
                    }
                    throw URLError(.networkConnectionLost)
                },
                listRows: {
                    isListed = true
                    return [Self.row(invoiceHash, .pending)]
                },
                reportedPaidFeeSats: { _ in isReported ? 12 : nil }
            )
            holder.coordinator = coordinator
            var first: SendRoute?
            coordinator.pay(
                app: appWithInvoice,
                wallet: WalletViewModel(),
                settings: settings,
                currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                presentation: presentation(onRoute: { first = $0 }, onConfirm: { _ in })
            )
            await eventually("its outcome is unknown") { isListed && (isClosedBefore || first != nil) }
            XCTAssertNotNil(store.record(matching: invoiceHash))
            let spentCents = store.spentCentsToday()
            coordinator.detach()
            isReported = true
            let wallet = WalletViewModel()

            let second = await firstRoute(from: coordinator, wallet: wallet)

            guard case .success = second else {
                return XCTFail("Closed before: \(isClosedBefore), expected success, got \(String(describing: second))")
            }
            XCTAssertEqual(wallet.sendAmountSats, 1012)
            XCTAssertEqual(sendCount, 1)
            XCTAssertNil(store.record(matching: invoiceHash))
            XCTAssertEqual(store.spentCentsToday(), spentCents)
        }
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
            let context = ContactPaymentContext(publicKey: "contact", destinations: [])
            app.contactPaymentContext = context
            await app.followPendingPayment("abcd", attemptId: "a1", context: context) {
                SendSheetPendingResolution(paymentHash: "abcd", success: true, feePaidSats: 12)
            }
            wallet.sendAmountSats = 7000
            var path: [SendRoute] = []
            let view = SendPendingScreen(
                paymentHash: "abcd", retryRoute: .quickpay, paymentRequest: nil, routingCacheResetAttempted: false, ownsSend: { ownsSend },
                navigationPath: Binding(get: { path }, set: { path = $0 })
            )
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

    func testALateFailureOfAPaymentStillListedAsUnderWayEndsNothing() async throws {
        let invoiceHash = try Self.invoiceHash
        for status in [QuickPayReconcileRow.Status.pending, .succeeded] {
            store = QuickPaySpendStore(defaults: defaults, dayKey: { "2026-08-15" })
            try reserveSubmittedRecord(invoiceHash)
            let spent = store.spentCentsToday()
            let coordinator = QuickPayPaymentCoordinator(store: store, listRows: { [Self.row(invoiceHash, status)] })
            var ends: [QuickPayCompletionOutcome] = []

            await coordinator.completeFailure(paymentId: "pid", paymentHash: invoiceHash) { ends.append($0) }?.value

            XCTAssertTrue(ends.isEmpty)
            XCTAssertNotNil(store.record(matching: invoiceHash))
            XCTAssertEqual(store.spentCentsToday(), spent)

            XCTAssertTrue(coordinator.complete(paymentId: "pid", paymentHash: invoiceHash, success: true).wasQuickPay)
            XCTAssertNil(store.record(matching: invoiceHash))
            XCTAssertEqual(store.spentCentsToday(), spent)
        }
    }

    func testAFailureOfAPaymentListedAsFailedGivesTheAmountBack() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        let coordinator = QuickPayPaymentCoordinator(store: store, listRows: { [Self.row(invoiceHash, .failed)] })
        var ends: [QuickPayCompletionOutcome] = []

        await coordinator.completeFailure(paymentId: "pid", paymentHash: invoiceHash) { ends.append($0) }?.value

        XCTAssertEqual(ends.map(\.wasQuickPay), [true])
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 0)
    }

    func testAFailureEndsAPaymentLeftPendingOnceThePaymentsCanBeRead() async throws {
        let invoiceHash = try Self.invoiceHash
        let cases: [(unread: () throws -> [QuickPayReconcileRow]?, read: [QuickPayReconcileRow])] = [
            ({ nil }, [Self.row(invoiceHash, .failed)]),
            // Not listed at all, as a send that Spark returned.
            ({ throw NodeError.PersistenceFailed(message: "io") }, []),
        ]
        for (unread, read) in cases {
            var isRead = false
            var ends: [QuickPayCompletionOutcome] = []
            let (route, coordinator) = await routeOfAFailureToldWhileThePaymentIsWaitedFor(
                listRows: { try isRead ? read : unread() },
                onEnd: { ends.append($0) }
            )
            guard case .pending = route else {
                return XCTFail("Expected pending, got \(String(describing: route))")
            }

            await coordinator.reconcileAgainstLdk().value

            XCTAssertTrue(ends.isEmpty)
            XCTAssertNotNil(store.record(matching: invoiceHash))
            XCTAssertEqual(store.spentCentsToday(), 100)

            isRead = true
            await coordinator.reconcileAgainstLdk().value

            XCTAssertEqual(ends.map(\.wasQuickPay), [true])
            XCTAssertFalse(coordinator.hasOpen(invoiceHash), "A retry would only show it as pending")
            XCTAssertEqual(store.spentCentsToday(), 0)
        }
    }

    /// Its end isn't told in this run of the app, so only a list that shows it ends the payment. An event that comes later doesn't
    /// end it again.
    func testAPaymentFoundPendingFromBeforeEndsOnceItsEndIsListed() async throws {
        let invoiceHash = try Self.invoiceHash
        let ends: [(isPaid: Bool, row: QuickPayReconcileRow)] = [
            (false, Self.row(invoiceHash, .failed)),
            (true, QuickPayReconcileRow(railPayment: Bitkit.ChannelFreeRailPayment(
                paymentHash: invoiceHash, direction: .outbound, status: .succeeded, preimage: nil, feeSats: 2
            ))),
            (true, QuickPayReconcileRow(payment: LDKNode.PaymentDetails(
                id: invoiceHash, kind: .bolt11(hash: invoiceHash, preimage: nil, secret: nil, description: nil, bolt11: ""),
                amountMsat: 1_000_000, feePaidMsat: 2000, direction: .outbound, status: .succeeded, latestUpdateTimestamp: 0
            ))),
        ]
        for (isPaid, end) in ends {
            try reserveSubmittedRecord(invoiceHash)
            var rows: [QuickPayReconcileRow]?
            var reads = 0
            let coordinator = QuickPayPaymentCoordinator(store: store, listRows: {
                reads += 1
                return rows
            })
            let app = appWithInvoice
            app.addPendingPaymentHash(invoiceHash)
            let outcome = await firstOutcome(from: coordinator, app: app)
            guard case .route(.pending) = outcome else {
                return XCTFail("Expected pending, got \(String(describing: outcome))")
            }

            rows = []
            reads = 0
            for look in [coordinator.reconcileAgainstLdk(), coordinator.reconcileAgainstLdk()] {
                await look.value
            }

            XCTAssertEqual(reads, 1, "Every sync would read all payments again for each one held")
            XCTAssertNil(app.sendSheetPendingResolutions[invoiceHash])
            XCTAssertNotNil(store.record(matching: invoiceHash))

            rows = [end]
            await coordinator.reconcileAgainstLdk().value

            XCTAssertEqual(
                app.consumeSendSheetPendingResolution(paymentHash: invoiceHash),
                SendSheetPendingResolution(paymentHash: invoiceHash, success: isPaid, feePaidSats: isPaid ? 2 : nil),
                "Its screen stays on pending, or shows another total"
            )
            XCTAssertFalse(coordinator.hasOpen(invoiceHash))
            XCTAssertEqual(store.spentCentsToday(), isPaid ? 500 : 0)

            if isPaid {
                XCTAssertEqual(
                    coordinator.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: true, feePaidMsat: 1000),
                    QuickPayCompletionOutcome.none,
                    "It ends twice"
                )
                XCTAssertEqual(store.spentCentsToday(), 500)
                app.handleLdkNodeEvent(
                    .paymentSuccessful(paymentId: invoiceHash, paymentHash: invoiceHash, paymentPreimage: nil, feePaidMsat: 1000)
                )
                XCTAssertNil(app.sendSheetPendingResolutions[invoiceHash], "It ends twice")
            }
        }
    }

    /// The invoice can be paid anew once its payment ended, and that one's screen isn't this failure's.
    func testALaterLookLeavesAPaymentThatEndsWhileItReadsAlone() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        let holder = CoordinatorHolder()
        var rows: [QuickPayReconcileRow]?
        let coordinator = QuickPayPaymentCoordinator(store: store, listRows: {
            if rows != nil {
                _ = holder.coordinator?.complete(paymentId: "pid", paymentHash: invoiceHash, success: false)
            }
            return rows
        })
        holder.coordinator = coordinator
        let app = appWithInvoice
        let outcome = await firstOutcome(from: coordinator, app: app)
        guard case .route(.pending) = outcome else {
            return XCTFail("Expected pending, got \(String(describing: outcome))")
        }
        app.addPendingPaymentHash(invoiceHash)

        rows = [Self.row(invoiceHash, .failed)]
        await coordinator.reconcileAgainstLdk().value

        XCTAssertFalse(coordinator.hasOpen(invoiceHash))
        XCTAssertNil(app.sendSheetPendingResolutions[invoiceHash], "The new payment shows as failed while it can still go through")
    }

    func testAFailureEndsAPaymentWhoseIdIsNotedWhileThePaymentsAreRead() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        let store: QuickPaySpendStore = store
        let coordinator = QuickPayPaymentCoordinator(store: store, listRows: {
            store.markSubmitted(invoicePaymentHash: invoiceHash, paymentId: invoiceHash)
            return [Self.row(invoiceHash, .failed)]
        })
        var ends: [QuickPayCompletionOutcome] = []

        await coordinator.completeFailure(paymentId: invoiceHash, paymentHash: invoiceHash) { ends.append($0) }?.value

        XCTAssertEqual(ends.map(\.wasQuickPay), [true])
        XCTAssertNil(store.record(matching: invoiceHash))
    }

    func testALateFailureWhileThePaymentIsWaitedForGoesToPending() async throws {
        let invoiceHash = try Self.invoiceHash
        for rows in [[Self.row(invoiceHash, .pending)], nil] as [[QuickPayReconcileRow]?] {
            let (route, _) = await routeOfAFailureToldWhileThePaymentIsWaitedFor(
                listRows: { rows },
                onEnd: { _ in XCTFail("It didn't end") }
            )

            guard case .pending = route else {
                return XCTFail("Expected pending, got \(String(describing: route))")
            }
            XCTAssertNotNil(store.record(matching: invoiceHash))
            XCTAssertEqual(store.spentCentsToday(), 100)
            store.releaseBound(paymentHash: invoiceHash)
        }
    }

    func testAFailureToldWhileThePaymentStillShowsAsPendingGivesTheAmountBackOnceItDoesnt() async throws {
        let invoiceHash = try Self.invoiceHash
        // The second isn't listed anymore, as a send that Spark returned.
        for later in [[Self.row(invoiceHash, .failed)], []] {
            var (reads, ends) = (0, 0)

            let (route, coordinator) = await routeOfAFailureToldWhileThePaymentIsWaitedFor(
                listRows: {
                    reads += 1
                    return reads == 1 ? [Self.row(invoiceHash, .pending)] : later
                },
                onEnd: { _ in ends += 1 }
            )

            guard case .failure = route else {
                return XCTFail("Expected failure, got \(String(describing: route))")
            }
            XCTAssertEqual(ends, 1)
            XCTAssertFalse(coordinator.hasOpen(invoiceHash), "A retry would only show it as pending")
            XCTAssertEqual(store.spentCentsToday(), 0)
        }
    }

    func testALateFailureLeavesAPaymentTriedAnewMeanwhileAlone() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        let earlier = store.record(matching: invoiceHash)?.id
        let coordinator = QuickPayPaymentCoordinator(store: store, listRows: { [self] in
            store.releaseBound(paymentHash: invoiceHash)
            try reserveSubmittedRecord(invoiceHash)
            return [Self.row(invoiceHash, .failed)]
        })
        var ends: [QuickPayCompletionOutcome] = []

        await coordinator.completeFailure(paymentId: "pid", paymentHash: invoiceHash) { ends.append($0) }?.value

        XCTAssertTrue(ends.isEmpty)
        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertNotEqual(store.record(matching: invoiceHash)?.id, earlier)
        XCTAssertEqual(store.spentCentsToday(), 500)
    }

    func testReconcileKeepsAPaymentReportedPaidSinceTheListWasRead() async throws {
        let invoiceHash = try Self.invoiceHash
        try reserveSubmittedRecord(invoiceHash)
        var isListed = false
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            listRows: {
                isListed = true
                return [Self.row(invoiceHash, .failed)]
            },
            reportedPaidFeeSats: { _ in isListed ? 1 : nil }
        )

        await coordinator.reconcileAgainstLdk().value

        XCTAssertTrue(isListed)
        XCTAssertNotNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 500)
    }

    func testAnOwnSendRefusedOnItsRetryAndListedAsSucceededIsCounted() async throws {
        let invoiceHash = try Self.invoiceHash
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, onAdmitted in
            try beforeSubmission()
            onAdmitted(.channelFree)
            throw NodeError.DuplicatePayment(message: "dup")
        }, listRows: { [Self.row(invoiceHash, .succeeded)] })

        let route = await firstRoute(from: coordinator)

        guard case .success = route else {
            return XCTFail("Expected success, got \(String(describing: route))")
        }
        XCTAssertNil(store.record(matching: invoiceHash))
        XCTAssertEqual(store.spentCentsToday(), 100)
    }

    func testAmbiguousDispatchWithOpenRecordGoesPending() async throws {
        let invoiceHash = try Self.invoiceHash
        let route = await firstRoute(
            sendBolt11: { _ in
                throw NodeError.PersistenceFailed(message: "io")
            }
        )

        guard case let .pending(paymentHash, retryRoute, _) = route else {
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

        guard case let .pending(paymentHash, retryRoute, _) = route else {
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

        guard case let .pending(paymentHash, _, _) = route else {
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

    /// Nothing was sent then, so it doesn't count.
    func testADuplicateOfAPaymentReportedPaidReleasesItsReserveAndFails() async throws {
        let invoiceHash = try Self.invoiceHash
        for status in [nil, .pending] as [QuickPayReconcileRow.Status?] {
            var isReported = false
            let coordinator = QuickPayPaymentCoordinator(
                store: store,
                sendBolt11: { _ in
                    isReported = true
                    throw NodeError.DuplicatePayment(message: "dup")
                },
                listRows: { status.map { [Self.row(invoiceHash, $0)] } },
                reportedPaidFeeSats: { _ in isReported ? 12 : nil }
            )

            let route = await firstRoute(from: coordinator)

            guard case .failure = route else {
                return XCTFail("Expected failure, got \(String(describing: route))")
            }
            XCTAssertNil(store.record(matching: invoiceHash))
            XCTAssertEqual(store.spentCentsToday(), 0)
        }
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

    func testAPaymentTheFirstLookShowsAsPaidIsShownWithItsFee() async throws {
        let invoiceHash = try Self.invoiceHash
        let spark = QuickPayReconcileRow(railPayment: Bitkit.ChannelFreeRailPayment(
            paymentHash: invoiceHash, direction: .outbound, status: .succeeded, preimage: nil, feeSats: 2
        ))
        let node = QuickPayReconcileRow(payment: PaymentDetails(
            id: invoiceHash, kind: .bolt11(hash: invoiceHash, preimage: nil, secret: nil, description: nil, bolt11: ""),
            amountMsat: 1_000_000, feePaidMsat: 2000, direction: .outbound, status: .succeeded, latestUpdateTimestamp: 0
        ))
        // A send that threw, and one from before the app restarted.
        for (paid, isRestarted) in [(spark, false), (spark, true), (node, false), (node, true)] {
            if isRestarted {
                try reserveSubmittedRecord(invoiceHash)
            }
            let wallet = WalletViewModel()
            let coordinator = QuickPayPaymentCoordinator(
                store: store,
                sendBolt11: { _ in throw NodeError.PersistenceFailed(message: "io") },
                listRows: { [paid] }
            )

            let route = await firstRoute(from: coordinator, wallet: wallet)

            guard case .success = route else {
                return XCTFail("Expected success, got \(String(describing: route))")
            }
            XCTAssertEqual(wallet.sendAmountSats, 1002, "\(paid), restarted: \(isRestarted)")
            XCTAssertNil(store.record(matching: invoiceHash))
        }
    }

    /// The payment can be reported right after the list was read.
    func testAPaymentReportedWhileItIsSettledIsShownWithItsFee() async throws {
        let invoiceHash = try Self.invoiceHash
        for reportedFrom in 2 ... 5 {
            try reserveSubmittedRecord(invoiceHash)
            var reads = 0
            let wallet = WalletViewModel()
            let coordinator = QuickPayPaymentCoordinator(
                store: store,
                sendBolt11: { _ in throw NodeError.PersistenceFailed(message: "io") },
                listRows: {
                    [QuickPayReconcileRow(railPayment: Bitkit.ChannelFreeRailPayment(
                        paymentHash: invoiceHash, direction: .outbound, status: .succeeded, preimage: nil, feeSats: 2
                    ))]
                },
                reportedPaidFeeSats: { _ in
                    reads += 1
                    return reads >= reportedFrom ? 2 : nil
                }
            )

            let route = await firstRoute(from: coordinator, wallet: wallet)

            guard case .success = route else {
                return XCTFail("Expected success, got \(String(describing: route))")
            }
            XCTAssertEqual(wallet.sendAmountSats, 1002, "Reported from read \(reportedFrom)")
            XCTAssertNil(store.record(matching: invoiceHash))
        }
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

        guard case let .pending(paymentHash, _, _) = route else {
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
        guard case let .pending(paymentHash, _, _) = second else {
            return XCTFail("Expected pending replay, got \(String(describing: second))")
        }
        XCTAssertEqual(paymentHash, invoiceHash)
        XCTAssertEqual(sendCount, 1)
        XCTAssertGreaterThan(store.spentCentsToday(), 0)
        XCTAssertNotNil(store.record(matching: invoiceHash))
    }

    func testZombieRescanReplaysPendingAfterDetach() async throws {
        let invoiceHash = try Self.invoiceHash
        var sendCount = 0
        var didConfirm = false
        var sendCont: CheckedContinuation<String, Never>?
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                sendCount += 1
                return await withCheckedContinuation { sendCont = $0 }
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
        await eventually("the payment is sent") { sendCont != nil }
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
        var sendCount = 0
        var sendCont: CheckedContinuation<String, Never>?
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                sendCount += 1
                return await withCheckedContinuation { sendCont = $0 }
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
        await eventually("the payment is sent") { sendCont != nil }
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
        var deliveries = 0
        var continuation: CheckedContinuation<Void, Never>?
        var sendCount = 0
        let coordinator = QuickPayPaymentCoordinator(store: store, sendBolt11: { _ in
            sendCount += 1
            await withCheckedContinuation { continuation = $0 }
            throw NodeError.InvalidInvoice(message: "Fixture rejection")
        }, listRows: { [] })
        defer { coordinator.detach() }
        let wallet = WalletViewModel()
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in XCTFail("Retired callback must not navigate") }, onConfirm: { _ in }),
                        sessionID: session)
        await eventually("the payment waits to be sent") { continuation != nil }
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { route in
                            guard case .failure = route else { return XCTFail("Expected rejection result") }
                            deliveries += 1
                        }, onConfirm: { _ in }), sessionID: session)
        try XCTUnwrap(continuation).resume()
        await eventually("the result is delivered") { deliveries == 1 }
        XCTAssertEqual(sendCount, 1)
    }

    func testSameSessionReattachesAfterEarlySettlement() async throws {
        let invoiceHash = try Self.invoiceHash
        let app = appWithInvoice
        let session = QuickPayPaymentCoordinator.SessionID(
            presentationID: UUID(), sendStateGeneration: app.sendStateGeneration, attempt: 0
        )
        var deliveries = 0
        var continuation: CheckedContinuation<Void, Never>?
        let coordinator = QuickPayPaymentCoordinator(store: store, sendBolt11: { _ in
            await withCheckedContinuation { continuation = $0 }
            return invoiceHash
        }, listRows: { [] })
        defer { coordinator.detach() }
        let wallet = WalletViewModel()
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { _ in XCTFail("Retired callback must not navigate") }, onConfirm: { _ in }),
                        sessionID: session)
        await eventually("the payment waits to be sent") { continuation != nil }
        XCTAssertTrue(coordinator.complete(paymentId: nil, paymentHash: invoiceHash, success: true).wasQuickPay)
        coordinator.pay(app: app, wallet: wallet, settings: settings, currency: currency,
                        presentation: presentation(onRoute: { route in
                            guard case .success = route else { return XCTFail("Expected settled result") }
                            deliveries += 1
                        }, onConfirm: { _ in }), sessionID: session)
        try XCTUnwrap(continuation).resume()
        await eventually("the result is delivered") { deliveries == 1 }
    }

    func testHasOpenIsTrueForLiveOpOrRecoveredRow() async throws {
        let invoiceHash = try Self.invoiceHash
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in throw NodeError.PersistenceFailed(message: "io") },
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
        var sendCont: CheckedContinuation<String, Never>?
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                return await withCheckedContinuation { sendCont = $0 }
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
        await eventually("the payment is sent") { sendCont != nil }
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
        var routes = 0
        var sendCount = 0
        var didConfirm = false
        var sendCont: CheckedContinuation<Void, Never>?

        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { [store] _ in
                sendCount += 1
                await withCheckedContinuation { sendCont = $0 }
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
                onRoute: { _ in routes += 1 },
                onConfirm: { _ in didConfirm = true }
            )
        )
        await eventually("the payment is sent") { sendCont != nil }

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
        await eventually("the first payment settles") { routes == 1 }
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

        coordinator.reconcileAgainstLdk()
        await eventually("the failed payment is over") { store.record(matching: invoiceHash) == nil }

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
        guard case let .pending(paymentHash, _, _) = route else {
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

    private static func row(_ invoiceHash: String, _ status: QuickPayReconcileRow.Status) -> QuickPayReconcileRow {
        QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: invoiceHash, isOutboundBolt11: true, status: status)
    }

    /// An earlier payment's failure is told while the send is checked, and the send is then refused as its duplicate.
    private func routeOfARefusedDuplicateAfterAFailure(
        listRows: @escaping () async throws -> [QuickPayReconcileRow]?
    ) async -> SendRoute? {
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(store: store, submit: { _, beforeSubmission, _ in
            let invoiceHash = try Self.invoiceHash
            _ = holder.coordinator?.complete(paymentId: invoiceHash, paymentHash: invoiceHash, success: false)
            try beforeSubmission()
            throw NodeError.DuplicatePayment(message: "dup")
        }, listRows: listRows)
        holder.coordinator = coordinator
        return await firstRoute(from: coordinator)
    }

    /// The failure is told once while the send returns, when `listRows` doesn't show the payment as failed, and again in the wait.
    private func routeOfAFailureToldWhileThePaymentIsWaitedFor(
        listRows: @escaping () async throws -> [QuickPayReconcileRow]?,
        onEnd: @escaping @MainActor (QuickPayCompletionOutcome) -> Void
    ) async -> (route: SendRoute?, coordinator: QuickPayPaymentCoordinator) {
        let holder = CoordinatorHolder()
        let coordinator = QuickPayPaymentCoordinator(
            store: store,
            sendBolt11: { _ in
                let invoiceHash = try Self.invoiceHash
                _ = holder.coordinator?.completeFailure(paymentId: invoiceHash, paymentHash: invoiceHash, onEnd: onEnd)
                return invoiceHash
            },
            listRows: listRows
        )
        holder.coordinator = coordinator
        let wallet = WalletViewModel()
        let invoiceHash = try? Self.invoiceHash
        var routes: [SendRoute] = []
        coordinator.pay(
            app: appWithInvoice,
            wallet: wallet,
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(onRoute: { routes.append($0) }, onConfirm: { _ in })
        )
        await eventually("the wait hears of the failure") {
            wallet.notifyEventHandlers(.paymentFailed(paymentId: invoiceHash, paymentHash: invoiceHash, reason: nil))
            return !routes.isEmpty
        }
        return (routes.first, coordinator)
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
        var outcomes: [PayOutcome] = []
        coordinator.pay(
            app: app ?? appWithInvoice,
            wallet: wallet ?? WalletViewModel(),
            settings: settings,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            presentation: presentation(
                onRoute: { outcomes.append(.route($0)) },
                onConfirm: { outcomes.append(.confirm($0)) }
            )
        )
        await eventually("QuickPay opens its next screen") { !outcomes.isEmpty }
        XCTAssertLessThan(outcomes.count, 2)
        return outcomes.first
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
            try String(Bolt11Invoice.fromStr(invoiceStr: regtestBolt11).paymentHash())
        }
    }

    private final class CoordinatorHolder {
        var coordinator: QuickPayPaymentCoordinator?
    }

    private static let regtestBolt11 =
        "lnbcrt200n1p5hn4c8dqqnp4qwrgh4a03djj2sl34465uwnxhva0gtpjm4u8kvzgc5jergrkm9syypp55lwcgfpkdwuknmekjgted72n0ddl5qtaha7knk7c9n7yrjr4auassp5jgqw0a9w33e2ta4j7gyjrvsvu0lv844w895305nd8spnknq3f2hq9qyysgqcqzp2xqyz5vqrzjq29gjy9sqjrrp48tz7hj2e5vm4l2dukc4csf2mn6qm32u3hted5leapyqqqqqqqtcsqqqqlgqqqqqqgq2qd2gk64eg2kfxtdaryrlh98hvu97jdaxz2ma7aeyuy2uy9vkn9x5qft47p9taju297xnrehva20xcfml7wacuv737xv3xjjzyrtplcxqpfpu9dt"
}
