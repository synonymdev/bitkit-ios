@testable import Bitkit
import BitkitCore
import os
import Paykit
import SwiftUI
import XCTest

@MainActor
final class LnurlPayConfirmTests: XCTestCase {
    func testRecreatedConfirmationCannotStartAnotherPaymentDuringAuthorizationOrDispatch() async throws {
        for suspendedStage in ["authorization", "callback"] {
            let flow = SendPresentationState(initialRoute: .lnurlPayConfirm)
            let firstBinding = Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 })
            let started = expectation(description: "First attempt suspended at \(suspendedStage)")
            var continuation: CheckedContinuation<Void, Never>?
            var authorizations = 0
            var callbacks = 0
            var dispatches = 0
            let task = Task {
                try await LnurlPayConfirm.withSubmissionLock(isSubmitting: firstBinding) {
                    authorizations += 1
                    if suspendedStage == "authorization" {
                        await withCheckedContinuation { continuation = $0; started.fulfill() }
                    }
                    callbacks += 1
                    if suspendedStage == "callback" {
                        await withCheckedContinuation { continuation = $0; started.fulfill() }
                    }
                    dispatches += 1
                }
            }
            await fulfillment(of: [started], timeout: 2)
            XCTAssertTrue(flow.isSubmittingPayment)
            // A recreated confirmation has fresh local state but binds the same presentation.
            let remountedBinding = Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 })
            try await LnurlPayConfirm.withSubmissionLock(isSubmitting: remountedBinding) {
                authorizations += 1
                callbacks += 1
                dispatches += 1
            }
            XCTAssertTrue(flow.isSubmittingPayment, "Rejected re-entry must not release the original attempt's lock")
            XCTAssertEqual(authorizations, 1)
            XCTAssertEqual(dispatches, 0)
            try XCTUnwrap(continuation).resume()
            try await task.value
            XCTAssertEqual(callbacks, 1)
            XCTAssertEqual(dispatches, 1)
            XCTAssertFalse(flow.isSubmittingPayment)
        }
    }

    func testSubmissionFailureAndCancellationReleaseLockForExplicitRetry() async throws {
        enum Failure: Error { case callback }
        for error: Error in [Failure.callback, CancellationError()] {
            let flow = SendPresentationState(initialRoute: .lnurlPayConfirm)
            let binding = Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 })
            do {
                try await LnurlPayConfirm.withSubmissionLock(isSubmitting: binding) { throw error }
                XCTFail("The original attempt's error must propagate")
            } catch {}
            XCTAssertFalse(flow.isSubmittingPayment)
            var retries = 0
            try await LnurlPayConfirm.withSubmissionLock(isSubmitting: binding) {
                XCTAssertTrue(flow.isSubmittingPayment)
                retries += 1
            }
            XCTAssertEqual(retries, 1)
            XCTAssertFalse(flow.isSubmittingPayment)
        }
    }

    func testLockingDuringTheAmountWarningLeavesThePaymentForANewSwipe() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let rate = FxRate(
            symbol: "BTCUSD", lastPrice: "100000", base: "BTC", baseName: "Bitcoin", quote: "USD", quoteName: "US Dollar",
            currencySymbol: "$", currencyFlag: "", lastUpdatedAt: 0
        )
        try UserDefaults.standard.set(JSONEncoder().encode([rate]), forKey: "cached_fx_rates")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = true
        settings.requirePinForPayments = true
        settings.useBiometrics = false
        settings.warnWhenSendingOver100 = true
        let app = AppViewModel()
        let lnurl = "https://example.com/pay"
        app.lnurlPayData = LnurlPayData(
            uri: lnurl, callback: "https://example.com/callback", minSendable: 110_000_000, maxSendable: 110_000_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        app.selectedWalletToPayFrom = .lightning
        app.contactPaymentContext = requestContext(lnurl: lnurl, sats: 110_000)
        let payment = try firstPayment(sats: 110_000)
        let standIn = SwipeStandIn()
        let flow = SendPresentationState(initialRoute: .lnurlPayConfirm)
        let paykit = AnsweringHost()
        let lock = AppLock()
        var visits = 0
        let view = AppLockContent(lock: lock) {
            LnurlPayConfirm(
                navigationPath: Binding(get: { flow.navigationPath }, set: { flow.navigationPath = $0 }),
                isSubmittingPayment: Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 }),
                requestPinCheck: { XCTFail("An unanswered warning must not authorize payment"); return false },
                routingCacheResetAttempted: false,
                isSetupPending: standIn.isSetupPending,
                firstPayment: standIn.payment ?? payment,
                paykit: paykit,
                onLockChange: { flow.confirmSwipeHolds += $0 ? 1 : -1 },
                onRunChange: { flow.confirmSwipeRuns($0) }
            )
            .onAppear { visits += 1 }
        }
        .environmentObject(app)
        .environmentObject(WalletViewModel())
        .environmentObject(SheetViewModel())
        .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        .environmentObject(settings)
        .environmentObject(TagManager())
        .environmentObject(ContactsManager())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        await eventually("the amount warning is visible") {
            let alert = window.rootViewController?.presentedViewController as? UIAlertController
            return alert?.message == t("wallet__send_dialog1") && alert?.isBeingPresented == false
        }
        XCTAssertTrue(flow.isSubmittingPayment)
        XCTAssertTrue(flow.swipeHoldsSource)
        lock.isLocked = true
        await eventually("the interrupted swipe ends") { !payment.isAutomatic && !flow.isSubmittingPayment && !flow.swipeHoldsSource }
        lock.isLocked = false
        await eventually("the review returns without the warning") { visits == 2 && window.rootViewController?.presentedViewController == nil }
        XCTAssertFalse(flow.holdsDrag)
        XCTAssertTrue(paykit.paid.isEmpty)

        // A test can't drag the knob, so a second first payment stands in for the next swipe on this review.
        let second = try firstPayment(sats: 110_000)
        standIn.payment = second
        standIn.isSetupPending = true
        try await Task.sleep(for: .milliseconds(200))
        standIn.isSetupPending = false
        await eventually("the amount warning is visible again") {
            let alert = window.rootViewController?.presentedViewController as? UIAlertController
            return alert?.message == t("wallet__send_dialog1") && alert?.isBeingPresented == false
        }
        XCTAssertTrue(flow.isSubmittingPayment)
        XCTAssertTrue(paykit.paid.isEmpty)
        // Ends the swipe that waits for the answer.
        lock.isLocked = true
        await eventually("the second swipe ends") { !second.isAutomatic && !flow.isSubmittingPayment }
    }

    func testFaceIDOrThePinAnsweredAfterAnAppLockSendsNothing() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = true
        settings.requirePinForPayments = true
        let lnurl = "https://example.com/pay"
        for (useBiometrics, locks) in [(true, false), (true, true), (false, false), (false, true)] {
            let name = "\(useBiometrics ? "Face ID" : "PIN"), locked: \(locks)"
            settings.useBiometrics = useBiometrics
            let app = AppViewModel()
            app.lnurlPayData = LnurlPayData(
                uri: lnurl, callback: "https://example.com/callback", minSendable: 222_000, maxSendable: 222_000,
                metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
            )
            app.selectedWalletToPayFrom = .lightning
            app.contactPaymentContext = requestContext(lnurl: lnurl, sats: 222)
            var answers = 0
            func answer() {
                answers += 1
                guard locks else { return }
                // The user has unlocked again by the time the answer lands.
                app.noteAppLocked()
                app.noteAppUnlocked()
            }
            let paykit = AnsweringHost()
            let payment = try firstPayment(sats: 222)
            let flow = SendPresentationState(initialRoute: .lnurlPayConfirm)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = UIHostingController(
                rootView: LnurlPayConfirm(
                    navigationPath: Binding(get: { flow.navigationPath }, set: { flow.navigationPath = $0 }),
                    isSubmittingPayment: Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 }),
                    requestPinCheck: {
                        answer()
                        return true
                    },
                    routingCacheResetAttempted: false,
                    firstPayment: payment,
                    paykit: paykit,
                    biometrics: PaymentBiometrics(isAvailable: { true }, authenticate: {
                        answer()
                        return .success
                    })
                )
                .environmentObject(app)
                .environmentObject(WalletViewModel())
                .environmentObject(SheetViewModel())
                .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
                .environmentObject(settings)
                .environmentObject(TagManager())
                .environmentObject(ContactsManager())
            )
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }

            await eventually("the swipe ends, \(name)") {
                (!paykit.paid.isEmpty || !payment.isAutomatic) && !flow.isSubmittingPayment
            }

            XCTAssertEqual(answers, 1, name)
            XCTAssertEqual(paykit.paid.count, locks ? 0 : 1, name)
            XCTAssertEqual(payment.isAutomatic, !locks, "A new swipe is asked for, \(name)")
        }
    }

    func testAFirstPaymentAsksForThePinOnceThoughItsReviewIsBuiltAgain() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = true
        settings.requirePinForPayments = true
        settings.useBiometrics = false
        let app = AppViewModel()
        app.lnurlPayData = LnurlPayData(
            uri: "https://example.com/pay", callback: "https://example.com/callback",
            minSendable: 222_222, maxSendable: 222_222,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        app.contactPaymentContext = requestContext(lnurl: "https://example.com/pay", sats: 223)
        let payment = try firstPayment(sats: 223)
        let flow = SendPresentationState(initialRoute: .lnurlPayConfirm)
        let (wallet, sheets) = (WalletViewModel(), SheetViewModel())
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        let started = expectation(description: "The payment waits for the PIN")
        var pinContinuation: CheckedContinuation<Bool, Never>?
        var pinRequests = 0
        func makeView(isSetupPending: Bool) -> AnyView {
            AnyView(
                LnurlPayConfirm(
                    navigationPath: Binding(get: { flow.navigationPath }, set: { flow.navigationPath = $0 }),
                    isSubmittingPayment: Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 }),
                    requestPinCheck: {
                        pinRequests += 1
                        guard pinRequests == 1 else { return false }
                        return await withCheckedContinuation { pinContinuation = $0; started.fulfill() }
                    },
                    routingCacheResetAttempted: false,
                    isSetupPending: isSetupPending,
                    firstPayment: payment
                )
                .environmentObject(app)
                .environmentObject(wallet)
                .environmentObject(sheets)
                .environmentObject(currency)
                .environmentObject(settings)
                .environmentObject(TagManager())
                .environmentObject(ContactsManager())
            )
        }
        let host = UIHostingController(rootView: makeView(isSetupPending: true))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(pinRequests, 0, "The funding source comes first")

        host.rootView = makeView(isSetupPending: false)
        host.view.layoutIfNeeded()
        await fulfillment(of: [started], timeout: 3)
        host.rootView = AnyView(Color.clear)
        host.view.layoutIfNeeded()
        await Task.yield()
        host.rootView = AnyView(makeView(isSetupPending: false).id(UUID()))
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(pinRequests, 1)
        XCTAssertTrue(payment.isAutomatic)

        try XCTUnwrap(pinContinuation).resume(returning: false)
        let deadline = ContinuousClock.now + .seconds(2)
        while payment.isAutomatic, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(payment.isAutomatic, "Without the PIN the review is the user's")
        XCTAssertFalse(flow.isSubmittingPayment)
    }

    /// Paykit's wallet closes when the app goes to the background.
    func testAFirstPaymentThatEndsWithoutAScreenOfItsOwnIsLeftToTheUser() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = false
        let endings: [(name: String, answer: Result<PaykitPayment, Error>, isScreenGone: Bool)] = [
            ("The wallet closed", .failure(WalletError.Closed), false),
            ("Another payment has the screen", .success(PaykitPayment(result: .refused(code: "destination_changed"), attempt: nil)), true),
            ("The payee canceled the request", .success(PaykitPayment(result: .refused(code: "cancelled"), attempt: nil)), false),
        ]
        for (name, answer, isScreenGone) in endings {
            let (app, wallet) = (AppViewModel(), WalletViewModel())
            let lnurl = "https://example.com/pay"
            // It takes exactly what the request asks for at most, which the review shows as 223 sats.
            let price = Amount(asset: PaykitBitcoin.asset, value: "0.000002225")
            app.lnurlPayData = LnurlPayData(
                uri: lnurl, callback: "https://example.com/callback", minSendable: 1000, maxSendable: 222_500,
                metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
            )
            app.selectedWalletToPayFrom = .lightning
            app.contactPaymentContext = requestContext(lnurl: lnurl, price: price)
            wallet.sendAmountSats = 223
            let host = AnsweringHost()
            host.answer = answer
            host.whilePaying = { @MainActor [self] in
                if isScreenGone {
                    app.contactPaymentContext = requestContext(lnurl: lnurl, price: price)
                }
            }
            let payment = try firstPayment(sats: 222)
            let flow = SendPresentationState(initialRoute: .lnurlPayConfirm)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = UIHostingController(
                rootView: LnurlPayConfirm(
                    navigationPath: Binding(get: { flow.navigationPath }, set: { flow.navigationPath = $0 }),
                    isSubmittingPayment: Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 }),
                    requestPinCheck: { false },
                    routingCacheResetAttempted: false,
                    firstPayment: payment,
                    paykit: host
                )
                .environmentObject(app)
                .environmentObject(wallet)
                .environmentObject(SheetViewModel())
                .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
                .environmentObject(settings)
                .environmentObject(TagManager())
                .environmentObject(ContactsManager())
            )
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }

            let deadline = ContinuousClock.now + .seconds(3)
            while payment.isAutomatic, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertEqual(host.paid.count, 1, name)
            XCTAssertFalse(payment.isAutomatic, name)
            XCTAssertFalse(flow.isSubmittingPayment, name)
            XCTAssertTrue(flow.navigationPath.isEmpty, name)
        }
    }

    /// Send closes for a request that is over once no payment is submitted, and only the new details tell why this one isn't paid.
    func testAPaymentToChangedDetailsIsSubmittedUntilTheNewOnesWereAskedFor() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = false
        let app = AppViewModel()
        let lnurl = "https://example.com/pay"
        app.lnurlPayData = LnurlPayData(
            uri: lnurl, callback: "https://example.com/callback", minSendable: 222_000, maxSendable: 222_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        app.selectedWalletToPayFrom = .lightning
        app.contactPaymentContext = requestContext(lnurl: lnurl, sats: 222)
        let host = AnsweringHost()
        host.answer = .success(PaykitPayment(result: .refused(code: "destination_changed"), attempt: nil))
        let payment = try firstPayment(sats: 222)
        let flow = SendPresentationState(initialRoute: .lnurlPayConfirm)
        var submittedWhileAsking: [Bool] = []
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(
            rootView: LnurlPayConfirm(
                navigationPath: Binding(get: { flow.navigationPath }, set: { flow.navigationPath = $0 }),
                isSubmittingPayment: Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 }),
                requestPinCheck: { false },
                routingCacheResetAttempted: false,
                firstPayment: payment,
                paykit: host,
                onDestinationChanged: { _ in submittedWhileAsking.append(flow.isSubmittingPayment) }
            )
            .environmentObject(app)
            .environmentObject(WalletViewModel())
            .environmentObject(SheetViewModel())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(settings)
            .environmentObject(TagManager())
            .environmentObject(ContactsManager())
        )
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        await eventually("the payment ends") { !payment.isAutomatic }

        XCTAssertEqual(submittedWhileAsking, [true])
        XCTAssertFalse(flow.isSubmittingPayment)
    }

    /// The first payment's screen is still there when a link's payment is.
    func testALinkOpenedBeforeAFirstPaymentGoesOutIsNotPaid() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = true
        settings.requirePinForPayments = true
        settings.useBiometrics = false
        func data(_ lnurl: String, sats: UInt64) -> LnurlPayData {
            LnurlPayData(
                uri: lnurl, callback: "https://example.com/callback", minSendable: sats * 1000, maxSendable: sats * 1000,
                metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
            )
        }
        for isAskingForPin in [false, true] {
            let app = AppViewModel()
            app.lnurlPayData = data("https://example.com/pay", sats: 222)
            app.selectedWalletToPayFrom = .lightning
            app.contactPaymentContext = requestContext(lnurl: "https://example.com/pay", sats: 222)
            func openLink() {
                app.resetSendState()
                app.lnurlPayData = data("https://example.com/link", sats: 7000)
                app.selectedWalletToPayFrom = .lightning
            }
            let paykit = AnsweringHost()
            let payment = try firstPayment(sats: 222)
            let flow = SendPresentationState(initialRoute: .lnurlPayConfirm)
            let (wallet, sheets) = (WalletViewModel(), SheetViewModel())
            var pinRequests = 0
            func makeView(isSetupPending: Bool) -> some View {
                LnurlPayConfirm(
                    navigationPath: Binding(get: { flow.navigationPath }, set: { flow.navigationPath = $0 }),
                    isSubmittingPayment: Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 }),
                    requestPinCheck: {
                        pinRequests += 1
                        openLink()
                        return isAskingForPin
                    },
                    routingCacheResetAttempted: false,
                    isSetupPending: isSetupPending,
                    firstPayment: payment,
                    paykit: paykit
                )
                .environmentObject(app)
                .environmentObject(wallet)
                .environmentObject(sheets)
                .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
                .environmentObject(settings)
                .environmentObject(TagManager())
                .environmentObject(ContactsManager())
            }
            let host = UIHostingController(rootView: makeView(isSetupPending: true))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            try await Task.sleep(for: .milliseconds(150))
            if !isAskingForPin {
                openLink()
            }

            host.rootView = makeView(isSetupPending: false)
            let deadline = ContinuousClock.now + .seconds(3)
            while payment.isAutomatic, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertEqual(pinRequests, isAskingForPin ? 1 : 0)
            XCTAssertTrue(paykit.paid.isEmpty)
            XCTAssertFalse(payment.isAutomatic, "The link's payment asks for a swipe")
            XCTAssertFalse(flow.isSubmittingPayment)
            XCTAssertTrue(flow.navigationPath.isEmpty)
            XCTAssertEqual(app.lnurlPayData?.uri, "https://example.com/link")
        }
    }

    func testAFailedFaceIDShowsNothingOverALinkOpenedMeanwhile() async throws {
        snapshotAppDefaultsDomain()
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = true
        settings.requirePinForPayments = true
        settings.useBiometrics = true
        func data(_ lnurl: String, sats: UInt64) -> LnurlPayData {
            LnurlPayData(
                uri: lnurl, callback: "https://example.com/callback", minSendable: sats * 1000, maxSendable: sats * 1000,
                metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
            )
        }
        for opensLink in [false, true] {
            let app = AppViewModel()
            app.lnurlPayData = data("https://example.com/pay", sats: 222)
            app.selectedWalletToPayFrom = .lightning
            app.contactPaymentContext = requestContext(lnurl: "https://example.com/pay", sats: 222)
            let (paykit, payment) = try (AnsweringHost(), firstPayment(sats: 222))
            let flow = SendPresentationState(initialRoute: .lnurlPayConfirm)
            let view = LnurlPayConfirm(
                navigationPath: Binding(get: { flow.navigationPath }, set: { flow.navigationPath = $0 }),
                isSubmittingPayment: Binding(get: { flow.isSubmittingPayment }, set: { flow.isSubmittingPayment = $0 }),
                requestPinCheck: { false },
                routingCacheResetAttempted: false,
                firstPayment: payment,
                paykit: paykit,
                biometrics: PaymentBiometrics(isAvailable: { true }, authenticate: {
                    if opensLink {
                        app.resetSendState()
                        app.lnurlPayData = data("https://example.com/link", sats: 7000)
                        app.selectedWalletToPayFrom = .lightning
                    }
                    return .failed(message: "Not recognized")
                })
            )
            .environmentObject(app)
            .environmentObject(WalletViewModel())
            .environmentObject(SheetViewModel())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(settings)
            .environmentObject(TagManager())
            .environmentObject(ContactsManager())
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = UIHostingController(rootView: view)
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while payment.isAutomatic, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(500))

            let alert = window.rootViewController?.presentedViewController as? UIAlertController
            XCTAssertEqual(alert?.message, opensLink ? nil : "Not recognized")
            XCTAssertFalse(payment.isAutomatic, "The swipe is reset")
            XCTAssertTrue(paykit.paid.isEmpty)
            XCTAssertTrue(flow.navigationPath.isEmpty)
        }
    }

    private let requestId = RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32))

    private func requestContext(lnurl: String, sats: UInt64) -> ContactPaymentContext {
        requestContext(lnurl: lnurl, price: PaykitBitcoin.amount(sats: sats))
    }

    private func requestContext(lnurl: String, price: Amount) -> ContactPaymentContext {
        let request = PaykitIncomingRequest(
            OneTimeRequest(
                id: requestId, record: Data([3]), amount: price, paymentReference: "Gym", label: nil,
                proposalExpiresAtMs: nil, status: .open, held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "pubkycontact"
        )
        return ContactPaymentContext(publicKey: "pubkycontact", incomingPaymentRequest: request, destinations: [PaykitDestination(
            appId: Data([4]), endpoint: PaykitBitcoin.lightningLnurl, payload: lnurl, payloadHash: Data(lnurl.utf8), amount: price
        )])
    }

    private func firstPayment(sats: UInt64) throws -> SubscriptionFirstPayment {
        let startMs = Date().paykitMs
        return try SubscriptionFirstPayment(XCTUnwrap(PaykitSubscription(RecurringRequest(
            id: requestId, record: Data([3]),
            amount: PaykitBitcoin.amount(sats: sats), paymentReference: "Gym", proposalExpiresAtMs: nil, acceptanceCreatedAtMs: nil,
            status: .open, recurrence: Recurrence(every: 1, unit: .month, anchor: startMs, startsAt: startMs, endsAt: nil), periods: []
        ), payee: "pubkycontact")), request: .init(request: requestId))
    }

    func testWhyAContactCantBePaidGoesWithTheIdentity() async {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        await hideToasts()
        let lnurl = "https://example.com/pay"
        let app = AppViewModel()
        app.lnurlPayData = LnurlPayData(
            uri: lnurl, callback: lnurl, minSendable: 223_000, maxSendable: 223_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        // For another amount than the one to pay, so the contact's details are asked for again, and no wallet is open.
        app.contactPaymentContext = ContactPaymentContext(
            publicKey: "pubkycontact", destinations: requestContext(lnurl: lnurl, sats: 100).destinations
        )
        let view = LnurlPayConfirm(
            navigationPath: .constant([]), isSubmittingPayment: .constant(false), requestPinCheck: { false }, routingCacheResetAttempted: false
        )
        .environmentObject(app)
        .environmentObject(WalletViewModel())
        .environmentObject(SheetViewModel())
        .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        .environmentObject(SettingsViewModel.shared)
        .environmentObject(TagManager())
        .environmentObject(ContactsManager())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.rootViewController?.view.layoutIfNeeded()
        await eventually("the user hears why") { ToastWindowManager.shared.currentToast?.title == t("slashtags__error_pay_title") }

        ToastWindowManager.shared.removePaymentToasts()

        let left = await hideToasts()
        XCTAssertEqual(left, [])
    }

    func testAmountScreenSurvivesContextResetDuringDismissal() async {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let app = AppViewModel()
        let wallet = WalletViewModel()
        app.lnurlPayData = LnurlPayData(
            uri: "https://example.com/pay", callback: "https://example.com/callback",
            minSendable: 149_500, maxSendable: 200_999,
            metadataStr: "[]", commentAllowed: 12, allowsNostr: false, nostrPubkey: nil
        )
        var path: [SendRoute] = []
        let amount = AmountInputViewModel()
        wallet.maxSendLightningSats = 10000
        let view = LnurlPayAmount(navigationPath: Binding(get: { path }, set: { path = $0 }), amountViewModel: amount)
            .environmentObject(app)
            .environmentObject(wallet)
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(SettingsViewModel.shared)
        let host = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.layoutIfNeeded()
        // The context is reset under a screen that has appeared, which it shows by capping the amount.
        await eventually("the screen is up") { amount.maxAmountOverride != nil }
        app.resetSendState()
        await Task.yield()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertGreaterThan(host.sizeThatFits(in: window.bounds.size).height, 0)
        XCTAssertNil(app.lnurlPayData)
        XCTAssertNil(wallet.sendAmountSats)
        XCTAssertTrue(path.isEmpty)
    }

    /// A test can't tap Continue, so it runs `continuing` itself.
    func testContinueLooksUpOneLnurlAmountAtATimeAndAnEditFreesIt() async {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let app = AppViewModel()
        app.lnurlPayData = LnurlPayData(
            uri: "https://example.com/pay", callback: "https://example.com/callback", minSendable: 1000, maxSendable: 5_000_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        let (continuing, amount) = (SendAmountContinue(), AmountInputViewModel())
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        amount.updateFromSats(1500, currency: currency)
        let wallet = WalletViewModel()
        wallet.maxSendLightningSats = 10000
        let view = LnurlPayAmount(navigationPath: .constant([]), amountViewModel: amount, continuing: continuing)
            .environmentObject(app)
            .environmentObject(wallet)
            .environmentObject(currency)
            .environmentObject(SettingsViewModel.shared)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.rootViewController?.view.layoutIfNeeded()
        // The screen notices an edit only once it has appeared, which it shows by capping the amount.
        await eventually("the screen is up") { amount.maxAmountOverride != nil }
        let hold = AsyncStream.makeStream(of: Void.self)
        let isQuoting = OSAllocatedUnfairLock(initialState: false)
        var end: Error?
        let lookup = Task {
            await continuing.run {
                do {
                    try await continuing.quote {
                        isQuoting.withLock { $0 = true }
                        for await _ in hold.stream {}
                        throw URLError(.timedOut)
                    }
                } catch {
                    end = error
                }
            }
        }
        await eventually("the first is under way") { isQuoting.withLock { $0 } }

        await continuing.run { XCTFail("A second one began") }
        amount.updateFromSats(1600, currency: currency)

        await eventually("Continue is free") { !continuing.isRunning }
        hold.continuation.finish()
        await lookup.value
        XCTAssertTrue(end is CancellationError, "\(String(describing: end))")
    }

    func testFixedLnurlLocksReviewedAmountAndPreservesMillisatoshis() {
        let data = LnurlPayData(
            uri: "https://example.com/pay", callback: "https://example.com/callback",
            minSendable: 222_222, maxSendable: 222_538,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        let app = AppViewModel()
        app.lnurlPayData = data
        app.selectedWalletToPayFrom = .lightning
        XCTAssertEqual(app.fixedLightningAmountSats, 223)
        XCTAssertTrue(data.accepts(amountSats: 223))
        XCTAssertFalse(data.accepts(amountSats: 222))
        XCTAssertFalse(data.accepts(amountSats: 224))
        XCTAssertEqual(data.callbackAmountMsats(userSats: 223), 222_222)
        app.selectedWalletToPayFrom = .onchain
        XCTAssertNil(app.fixedLightningAmountSats)
    }

    func testVariableLnurlAcceptsOnlyAmountsWithinItsBounds() {
        let data = LnurlPayData(
            uri: "https://example.com/pay", callback: "https://example.com/callback",
            minSendable: 1_000_001, maxSendable: 5_000_999,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        XCTAssertFalse(data.accepts(amountSats: 1000))
        XCTAssertTrue(data.accepts(amountSats: 1001))
        XCTAssertTrue(data.accepts(amountSats: 5000))
        XCTAssertFalse(data.accepts(amountSats: 5001))
        XCTAssertEqual(data.callbackAmountMsats(userSats: 1001), 1_001_000)
    }

    func testResetWhileMountedDoesNotCrashOrPreparePayment() async {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let app = AppViewModel()
        let wallet = WalletViewModel()
        let lnurlPayData = LnurlPayData(
            uri: "https://example.com/pay", callback: "https://example.com/callback",
            minSendable: 1_000_000, maxSendable: 5_000_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        app.lnurlPayData = lnurlPayData
        var navigationPath: [SendRoute] = []
        var isSubmittingPayment = false
        let view = LnurlPayConfirm(
            navigationPath: Binding(get: { navigationPath }, set: { navigationPath = $0 }),
            isSubmittingPayment: Binding(get: { isSubmittingPayment }, set: { isSubmittingPayment = $0 }),
            requestPinCheck: {
                XCTFail("Rendering confirmation must not request payment authorization")
                return false
            },
            routingCacheResetAttempted: false
        )
        .environmentObject(app)
        .environmentObject(wallet)
        .environmentObject(SheetViewModel())
        .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        .environmentObject(SettingsViewModel.shared)
        let hostingController = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        hostingController.view.layoutIfNeeded()
        XCTAssertGreaterThan(hostingController.sizeThatFits(in: window.bounds.size).height, 0)
        await Task.yield()

        // Retry clears the send state before fresh payment details arrive or the sheet is dismissed.
        app.resetSendState()
        wallet.resetSendState(speed: SettingsViewModel.shared.defaultTransactionSpeed)
        XCTAssertNil(app.lnurlPayData)
        await Task.yield()
        hostingController.view.setNeedsLayout()
        hostingController.view.layoutIfNeeded()
        _ = hostingController.sizeThatFits(in: window.bounds.size)
        XCTAssertNotNil(hostingController.view.window)
        XCTAssertTrue(navigationPath.isEmpty)
        XCTAssertFalse(isSubmittingPayment)

        app.lnurlPayData = lnurlPayData
        await Task.yield()
        hostingController.view.setNeedsLayout()
        hostingController.view.layoutIfNeeded()
        XCTAssertGreaterThan(hostingController.sizeThatFits(in: window.bounds.size).height, 0)
        XCTAssertTrue(navigationPath.isEmpty)
        XCTAssertFalse(isSubmittingPayment)
    }
}

/// A first payment that takes the place of a swipe, which a test can't make.
@Observable
@MainActor
private final class SwipeStandIn {
    var payment: SubscriptionFirstPayment?
    var isSetupPending = false
}
