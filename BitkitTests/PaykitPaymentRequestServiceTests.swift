@testable import Bitkit
import BitkitCore
import Foundation
import LDKNode
import Observation
import Paykit
import SwiftUI
import UIKit
import UserNotifications
import Vision
import XCTest

@MainActor
final class PaykitPaymentRequestServiceTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try Keychain.deleteAllRetainedHwSends()
    }

    func testPreparationUsesAcceptedMethodsBeforeWalletSelection() throws {
        let usdt = PublicPaykitService.MethodId.usdtArbitrum.rawValue
        let bitcoin = PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
        let onchain = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let cases: [([String], Color)] = [
            ([usdt], .usdtAccent),
            ([bitcoin], .purpleAccent),
            ([onchain], .brandAccent),
            ([usdt, bitcoin], .textSecondary),
            ([bitcoin, onchain], .textSecondary),
        ]
        for (endpoints, accent) in cases {
            let record = try paymentRequestRecord(amount: "5", asset: "usd",
                                                  conversion: .fixed(rates: [.init(asset: "btc", value: "0.00001"),
                                                                             .init(asset: "usdt", value: "1")]),
                                                  endpoints: endpoints)
            let request = try PaykitPaymentRequest.parseIncoming(record: record, now: Date(), network: .regtest).get()
            let view = SendConfirmationView(
                navigationPath: .constant([]), isSubmittingPayment: .constant(false), hwSend: HwSendCoordinator(retainedSends: .inMemory()),
                requestPinCheck: { false }, prepareIncomingPaymentRequest: {},
                preparingRequest: request, isAmountReviewRequired: .constant(false)
            )
            XCTAssertEqual(view.accentColor, accent)
        }
    }

    func testDollarRequestsPreferUsdtOnlyWhenTheQuotedAmountIsCovered() throws {
        let bitcoin = PublicPaykitService.Endpoint(
            methodId: .regtestOnchainP2wpkh,
            value: "bcrt1qexample",
            min: nil,
            max: nil,
            rawPayload: "bcrt1qexample"
        )
        let usdt = try PaykitUsdt.endpoint(address: "0x1111111111111111111111111111111111111111")
        let endpoints = [bitcoin, usdt]
        let rates = [ConversionRate(asset: "btc", value: "0.00001"), ConversionRate(asset: "usdt", value: "1"),
                     ConversionRate(asset: "usdt-arbitrum", value: "1.2345678")]
        let record = try paymentRequestRecord(amount: "1", asset: "usd", conversion: .fixed(rates: rates),
                                              endpoints: endpoints.map(\.methodId.rawValue))
        let request = try PaykitPaymentRequest.parseIncoming(record: record, now: Date(), network: .regtest).get()
        let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request, endpoints: endpoints)
        for (balance, expected): (UInt64, Bool) in [(0, false), (1_000_000, false), (1_234_567, false), (1_234_568, true), (2_000_000, true)] {
            XCTAssertEqual(context.prefersUsdt(onchainBalanceSats: 0, usdtBalance: balance), expected, "balance \(balance)")
            XCTAssertEqual(context.prefersUsdt(onchainBalanceSats: 100_000, canSendLightning: true, usdtBalance: balance), expected)
        }
        XCTAssertFalse(context.prefersUsdt(onchainBalanceSats: 0, usdtBalance: 2_000_000, isUsdtEnabled: false))
        let usdtOnly = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request, endpoints: [usdt])
        XCTAssertTrue(usdtOnly.prefersUsdt(onchainBalanceSats: 100_000, usdtBalance: 0))
    }

    func testInitialUsdtSubscriptionAuthorizationRequiresUnchangedTermsAndSingleMethod() throws {
        let now = try XCTUnwrap(PaykitPaymentRequest.parseDate("2027-01-01T08:00:00Z"))
        let period = PaykitBillingPeriod(startsAt: now, endsAt: now.addingTimeInterval(3600))
        let usdt = try PaykitUsdt.endpoint(address: "0x1111111111111111111111111111111111111111")
        let bitcoin = PublicPaykitService.Endpoint(methodId: .regtestOnchainP2wpkh, value: "bcrt1qexample",
                                                   min: nil, max: nil, rawPayload: "bcrt1qexample")
        let cases: [(String, PaymentConversion?, Bool)] = [
            ("usdt", nil, true),
            ("usd", .fixed(rates: [.init(asset: "usdt", value: "1")]), true),
            ("usd", .fixed(rates: [.init(asset: "usdt", value: "1.0")]), true),
            ("usd", .fixed(rates: [.init(asset: "usdt", value: "1"), .init(asset: "usdt-arbitrum", value: "2")]), false),
            ("usd", .fixed(rates: [.init(asset: "usdt", value: "2")]), false),
            ("usdt", .fixed(rates: [.init(asset: "usdt", value: "2")]), false),
            ("usd", .perPeriod, false),
            ("btc", .fixed(rates: [.init(asset: "usdt", value: "100000")]), false),
        ]
        for (asset, conversion, eligible) in cases {
            let record = try paymentRequestRecord(state: .activeRecurring, amount: "1", asset: asset, conversion: conversion,
                                                  paymentDeadline: .periodStart(seconds: 60),
                                                  recurrence: .init(every: 1, unit: "month", startsAt: "2027-01-01T08:00:00Z",
                                                                    anchor: "2027-01-01T08:00:00Z", endsAt: nil),
                                                  endpoints: [usdt.methodId.rawValue])
            let subscription = try XCTUnwrap(PaykitSubscription(record: record))
            let request = PaykitPaymentRequest(subscription: subscription, billingPeriod: period, lifecycleState: .accepted)
            let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request,
                                                isInitialSubscriptionPayment: true, endpoints: [usdt])
            XCTAssertEqual(context.initialUsdtSubscriptionPayment(at: now) != nil, eligible)
            XCTAssertNil(context.initialUsdtSubscriptionPayment(at: now.addingTimeInterval(61)))
            let recurring = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request, endpoints: [usdt])
            XCTAssertNil(recurring.initialUsdtSubscriptionPayment(at: now))
            let multipleMethods = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request,
                                                        isInitialSubscriptionPayment: true, endpoints: [usdt, bitcoin])
            XCTAssertNil(multipleMethods.initialUsdtSubscriptionPayment(at: now))
        }
    }

    func testInitialSubscriptionWithMultipleAcceptedMethodsStillRequiresSelection() throws {
        let now = Date()
        let usdt = try PaykitUsdt.endpoint(address: "0x1111111111111111111111111111111111111111")
        let record = try paymentRequestRecord(
            state: .activeRecurring, amount: "1", asset: "usd",
            conversion: .fixed(rates: [.init(asset: "usdt", value: "1"), .init(asset: "btc", value: "0.00001")]),
            recurrence: .init(every: 1, unit: "month", startsAt: "2026-01-01T08:00:00Z",
                              anchor: "2026-01-01T08:00:00Z", endsAt: nil),
            endpoints: [usdt.methodId.rawValue, PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue]
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = PaykitPaymentRequest(subscription: subscription,
                                           billingPeriod: .init(startsAt: now, endsAt: now.addingTimeInterval(3600)),
                                           lifecycleState: .accepted)
        let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request,
                                            isInitialSubscriptionPayment: true, endpoints: [usdt])
        XCTAssertNil(context.initialUsdtSubscriptionPayment(at: now))
    }

    func testInitialUsdtPreparationAuthorizesOnceAndDoesNotRepeatAfterAuthenticationCancellation() async throws {
        for authorized in [true, false] {
            var events: [String] = []
            let quoted = expectation(description: "Initial quote prepared")
            let authenticated = expectation(description: "Initial payment authorization")
            let sent = expectation(description: "Initial payment submitted")
            sent.isInverted = !authorized
            let window = try hostInitialUsdtPayment(quotePayment: { _, _, _ in
                events.append("quote")
                quoted.fulfill()
                return self.initialUsdtQuote
            }, authenticatePayment: {
                events.append("authenticate")
                authenticated.fulfill()
                return authorized
            }, sendPayment: { _ in
                events.append("send")
                sent.fulfill()
            })
            defer { window.isHidden = true; window.rootViewController = nil }
            await fulfillment(of: [quoted, authenticated], timeout: 3)
            await fulfillment(of: [sent], timeout: authorized ? 3 : 0.2)
            SettingsViewModel.shared.usdtPreference = .disabled
            try await Task.sleep(for: .milliseconds(100))
            SettingsViewModel.shared.usdtPreference = .enabled
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(events, authorized ? ["quote", "authenticate", "send"] : ["quote", "authenticate"])
        }
    }

    func testInitialUsdtQuoteFailureRequiresExplicitPaymentConfirmationAfterRecovery() async throws {
        for error in [UsdtError.InsufficientBalance, .QuoteExpired] {
            var attempts = 0
            let failed = expectation(description: "Initial quote failed")
            let recovered = expectation(description: "Quote recovered")
            let authorized = expectation(description: "Automatic authorization must stay consumed")
            authorized.isInverted = true
            let window = try hostInitialUsdtPayment(quotePayment: { _, _, _ in
                attempts += 1
                if attempts == 1 {
                    failed.fulfill(); throw error
                }
                recovered.fulfill()
                return self.initialUsdtQuote
            }, authenticatePayment: {
                authorized.fulfill()
                return false
            }, sendPayment: { _ in XCTFail("A failed preparation must never submit automatically") })
            defer { window.isHidden = true; window.rootViewController = nil }
            await fulfillment(of: [failed], timeout: 3)
            SettingsViewModel.shared.usdtPreference = .disabled
            try await Task.sleep(for: .milliseconds(100))
            SettingsViewModel.shared.usdtPreference = .enabled
            await fulfillment(of: [recovered], timeout: 3)
            await fulfillment(of: [authorized], timeout: 0.2)
            XCTAssertEqual(attempts, 2)
        }
    }

    func testInitialUsdtAuthorizationSurvivesNavigationAndRemainsOneShot() async throws {
        for authorized in [false, true] {
            var quoteCount = 0
            var authorizationCount = 0
            var sendCount = 0
            var authorization: CheckedContinuation<Bool, Never>?
            var resumedAuthorizationWasCancelled: [Bool] = []
            let navigation = InitialUsdtPaymentTestNavigation()
            let manager = UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw UsdtError.InvalidCredentials })
            let window = try hostInitialUsdtPayment(manager: manager, navigation: navigation, quotePayment: { _, _, _ in
                quoteCount += 1
                return self.initialUsdtQuote
            }, authenticatePayment: {
                authorizationCount += 1
                guard authorizationCount == 1 else { return false }
                let result = await withCheckedContinuation { continuation in
                    authorization = continuation
                    navigation.path = [1]
                }
                resumedAuthorizationWasCancelled.append(Task.isCancelled)
                return result
            }, sendPayment: { _ in
                try Task.checkCancellation()
                sendCount += 1
            })
            defer {
                authorization?.resume(returning: false)
                authorization = nil
                window.isHidden = true
                window.rootViewController = nil
            }
            func waitForStage(_ stage: String, condition: @MainActor () async -> Bool) async throws {
                do {
                    try await waitUntil(condition: condition)
                } catch {
                    let diagnostics = """
                    stage=\(stage), authorized=\(authorized)
                    quoteCount=\(quoteCount), authorizationCount=\(authorizationCount), sendCount=\(sendCount)
                    path=\(navigation.path), authorizationVisible=\(navigation.authorizationVisible)
                    isSendPresented=\(manager.isSendPresented), resumedCancellation=\(resumedAuthorizationWasCancelled)
                    windowKey=\(window.isKeyWindow), windowHidden=\(window.isHidden)
                    rootAttached=\(window.rootViewController?.view.window === window)
                    navigationControllers=\(initialPaymentNavigation(window)?.viewControllers.map { String(describing: type(of: $0)) } ?? [])
                    """
                    let attachment = XCTAttachment(string: diagnostics)
                    attachment.name = "initial-usdt-authorization-\(authorized)-\(stage)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    throw NSError(domain: "InitialUsdtAuthorizationNavigation", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "\(stage) (authorized=\(authorized)) failed: \(error)",
                    ])
                }
            }
            try await waitForStage("authorization-visible") {
                navigation.authorizationVisible && !manager.isSendPresented
            }
            XCTAssertEqual(quoteCount, 1)
            XCTAssertEqual(authorizationCount, 1)
            XCTAssertEqual(sendCount, 0)
            navigation.path.removeAll()
            try await waitForStage("send-visible-after-return") { !navigation.authorizationVisible && manager.isSendPresented }
            let continuation = try XCTUnwrap(authorization)
            authorization = nil
            continuation.resume(returning: authorized)
            try await waitForStage("authorization-resumed") { !resumedAuthorizationWasCancelled.isEmpty }
            XCTAssertEqual(resumedAuthorizationWasCancelled, [false])
            if authorized {
                try await waitForStage("single-send") { sendCount == 1 }
            }
            let settings = SettingsViewModel.shared
            settings.usdtPreference = .disabled
            try await Task.sleep(for: .milliseconds(100))
            settings.usdtPreference = .enabled
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(navigation.path.isEmpty, "Returning from authorization must not authorize again")
            XCTAssertEqual(quoteCount, 1)
            XCTAssertEqual(authorizationCount, 1)
            XCTAssertEqual(sendCount, authorized ? 1 : 0)
        }
    }

    func testCancelledInitialUsdtPreparationCannotAuthorizeAfterQuoteCompletes() async throws {
        let started = expectation(description: "Quote started")
        let finished = expectation(description: "Quote finished after close")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let window = try hostInitialUsdtPayment(quotePayment: { _, _, _ in
            started.fulfill()
            for await _ in gate.stream {
                break
            }
            finished.fulfill()
            return self.initialUsdtQuote
        }, authenticatePayment: {
            XCTFail("Closing the flow must not authorize a payment")
            return false
        }, sendPayment: { _ in XCTFail("Closing the flow must not submit a payment") })
        await fulfillment(of: [started], timeout: 3)
        window.isHidden = true
        window.rootViewController = nil
        await fulfillment(of: [finished], timeout: 3)
        try await Task.sleep(for: .milliseconds(100))
    }

    func testInitialUsdtProgressRequiresAutomaticAuthorization() async throws {
        for automatic in [false, true] {
            let started = expectation(description: "Quote started")
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            var authorizations = 0
            let window = try hostInitialUsdtPayment(automatic: automatic, quotePayment: { _, _, _ in
                started.fulfill()
                for await _ in gate.stream {
                    break
                }
                return self.initialUsdtQuote
            }, authenticatePayment: {
                authorizations += 1
                return false
            }, sendPayment: { _ in XCTFail("Preparation must not send a payment") })
            defer { window.isHidden = true; window.rootViewController = nil }
            await fulfillment(of: [started], timeout: 3)
            try await Task.sleep(for: .milliseconds(200))
            let labels = try initialPaymentSnapshot(window, name: automatic ? "automatic-preparation" : "manual-preparation")
            XCTAssertEqual(labels.contains(t("subscriptions__review_and_subscribe")), automatic, "\(labels)")
            gate.continuation.yield(())
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(authorizations, automatic ? 1 : 0)
            let review = try initialPaymentSnapshot(window, name: automatic ? "automatic-cancelled" : "manual-review")
            XCTAssertTrue(review.contains(t("wallet__send_swipe")), "\(review)")
        }
    }

    func testInitialUsdtSuccessCannotNavigateBackToPaidAmount() async throws {
        let suite = "UsdtDisplay-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previousSwipeBack = SwipeBackState.allowSwipeBack
        SwipeBackState.allowSwipeBack = true
        defer { SwipeBackState.allowSwipeBack = previousSwipeBack }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mnemonic = "test test test test test test test test test test test junk"
        let manager = UsdtWalletManager(
            storageDirectory: directory,
            rpcUrl: nil,
            bundlerUrl: nil,
            defaults: defaults,
            loadCredentials: { (mnemonic, nil) }
        )
        let address = try usdtAddress(mnemonic: mnemonic, passphrase: nil)
        let snapshot = """
        {"identity":"42161:\(address)","transfers":[{"transfer":{
        "id":"subscription-quote","recipient":"\(initialUsdtQuote.recipient)","destination":"Arbitrum",
        "amount":1000000,"received_amount":1000000,"fee":20,"is_incoming":false,"status":"Confirmed","timestamp":1
        }}]}
        """
        let sent = expectation(description: "Confirmed initial payment")
        let window = try hostInitialUsdtPayment(manager: manager, pushed: true, quotePayment: { _, _, _ in self.initialUsdtQuote },
                                                authenticatePayment: { true }, sendPayment: { _ in
                                                    try await manager.restoreBackup(snapshot)
                                                    sent.fulfill()
                                                })
        defer { window.isHidden = true; window.rootViewController = nil }
        await fulfillment(of: [sent], timeout: 3)
        try await Task.sleep(for: .milliseconds(1500))
        _ = try initialPaymentSnapshot(window, name: "subscription-success")
        let stack = try XCTUnwrap(initialPaymentNavigation(window))
        XCTAssertEqual(stack.viewControllers.count, 2)
        XCTAssertTrue(stack.isNavigationBarHidden)
        XCTAssertFalse(SwipeBackState.allowSwipeBack)
    }

    func testAnAppLockDuringAUsdtSendNeverPaysAgainAndShowsItsResult() async throws {
        for sendEndsWhileLocked in [false, true] {
            var quotes = 0
            var sends = 0
            var submission: CheckedContinuation<Void, Never>?
            let session = UsdtSendSession()
            let lock = AppLock()
            let manager = UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw UsdtError.InvalidCredentials })
            let window = try hostInitialUsdtPayment(session: session, manager: manager, lock: lock, quotePayment: { _, _, _ in
                quotes += 1
                return self.initialUsdtQuote
            }, authenticatePayment: { true }, sendPayment: { _ in
                sends += 1
                guard sends == 1 else { return }
                await withCheckedContinuation { submission = $0 }
            })
            defer { window.isHidden = true; window.rootViewController = nil }
            await eventually("the payment is being sent") { submission != nil }

            lock.isLocked = true
            await eventually("the lock replaced the sheet") { !manager.isSendPresented }
            if sendEndsWhileLocked {
                submission?.resume()
                await eventually("the payment was sent") { session.payment?.isSubmitted == true }
            }
            lock.isLocked = false
            await eventually("the sheet shows again") { manager.isSendPresented }
            if !sendEndsWhileLocked {
                let sending = await recognizedTexts(once: t("wallet__payment_request"), name: "usdt-unlocked-while-sending") {
                    window.rootViewController?.view
                }
                XCTAssertFalse(sending.contains(t("usdt__submitted")), "\(sending)")
                submission?.resume()
            }
            _ = await recognizedTexts(once: t("usdt__submitted"), name: "usdt-unlocked-\(sendEndsWhileLocked ? "after" : "before")-submission") {
                window.rootViewController?.view
            }
            XCTAssertEqual(quotes, 1)
            XCTAssertEqual(sends, 1)
        }
    }

    func testAUsdtSendThatSurelyFailedBehindTheAppLockCanBeTriedAgain() async throws {
        var quotes = 0
        var sends = 0
        let session = UsdtSendSession()
        var submission: CheckedContinuation<Void, Never>?
        let lock = AppLock()
        let manager = UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw UsdtError.InvalidCredentials })
        let window = try hostInitialUsdtPayment(session: session, manager: manager, lock: lock, quotePayment: { _, _, _ in
            quotes += 1
            return self.initialUsdtQuote
        }, authenticatePayment: { true }, sendPayment: { _ in
            sends += 1
            guard sends == 1 else { return }
            await withCheckedContinuation { submission = $0 }
            throw UsdtError.InsufficientBalance
        })
        defer { window.isHidden = true; window.rootViewController = nil }
        await eventually("the payment is being sent") { submission != nil }

        lock.isLocked = true
        await eventually("the lock replaced the sheet") { !manager.isSendPresented }
        submission?.resume()
        await eventually("the payment failed") { session.payment?.isRunning == false }
        lock.isLocked = false
        await eventually("the review is quoted again") { quotes == 2 }

        let review = await recognizedTexts(once: t("wallet__send_swipe"), name: "usdt-unlocked-after-failure") { window.rootViewController?.view }
        XCTAssertTrue(review.contains(t("usdt__error_balance")), "\(review)")
        XCTAssertEqual(sends, 1, "A failed payment waits for another swipe")
        XCTAssertNil(session.payment)
    }

    func testUsdtPaymentReviewDisplaysExactAmountsBeforeAuthorization() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let view = UsdtSendView(session: UsdtSendSession(), onDetails: { _ in }, authenticatePayment: {
            XCTFail("Displaying review must not authorize payment")
            return false
        }, sendPayment: { _ in XCTFail("Displaying review must not send payment") })
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        for (amount, expected): (UInt64, String) in [(123_456, "0.123456"), (1, "0.000001")] {
            let quote = UsdtQuote(bridgeProvider: nil, id: "exact-review", recipient: initialUsdtQuote.recipient,
                                  destination: .ethereum, amount: amount, receivedAmount: amount, maximumFee: 1,
                                  expiresAt: UInt64(Date().timeIntervalSince1970) + 60)
            for details in [false, true] {
                let content = Group {
                    if details {
                        view.quoteDetails(quote)
                    } else {
                        view.confirmation(quote)
                    }
                }
                .padding(16)
                .environmentObject(currency)
                .environmentObject(SettingsViewModel.shared)
                .preferredColorScheme(.dark)
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
                window.rootViewController = UIHostingController(rootView: content)
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                window.rootViewController?.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(200))
                let labels = try initialPaymentSnapshot(window, name: "exact-review-\(amount)-\(details)")
                XCTAssertTrue(labels.contains { $0.contains(expected) }, "\(labels)")
                if details {
                    XCTAssertEqual(labels.joined(separator: " ").components(separatedBy: expected).count - 1,
                                   amount == 1 ? 3 : 2, "Payment, recipient amount and matching fee: \(labels)")
                    XCTAssertTrue(labels.contains { $0.contains("0.000001") }, "Fee: \(labels)")
                    let total = amount == 1 ? "0.000002" : "0.123457"
                    XCTAssertTrue(labels.contains { $0.contains(total) }, "Maximum total: \(labels)")
                }
            }
        }
    }

    private func initialPaymentNavigation(_ window: UIWindow) -> UINavigationController? {
        var controllers = window.rootViewController.map { [$0] } ?? []
        while !controllers.isEmpty {
            let controller = controllers.removeFirst()
            if let navigation = controller as? UINavigationController {
                return navigation
            }
            controllers.append(contentsOf: controller.children)
        }
        return nil
    }

    private func initialPaymentSnapshot(_ window: UIWindow, name: String) throws -> [String] {
        let view = try XCTUnwrap(window.rootViewController?.view)
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
    }

    private var initialUsdtQuote: UsdtQuote {
        UsdtQuote(bridgeProvider: nil, id: "subscription-quote", recipient: "0x1111111111111111111111111111111111111111",
                  destination: .arbitrum, amount: 1_000_000, receivedAmount: 1_000_000, maximumFee: 20,
                  expiresAt: UInt64(Date().timeIntervalSince1970) + 60)
    }

    private func hostInitialUsdtPayment(
        automatic: Bool = true,
        session: UsdtSendSession = UsdtSendSession(),
        manager: UsdtWalletManager? = nil,
        pushed: Bool = false,
        navigation: InitialUsdtPaymentTestNavigation? = nil,
        lock: AppLock = AppLock(),
        quotePayment: @escaping (String, String, UsdtDestination) async throws -> UsdtQuote,
        authenticatePayment: (() async -> Bool)? = nil,
        sendPayment: @escaping (UsdtQuote) async throws -> Void
    ) throws -> UIWindow {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let preference = settings.usdtPreference
        addTeardownBlock { @MainActor in settings.usdtPreference = preference }
        settings.usdtPreference = .enabled
        let now = Date()
        let endpoint = try PaykitUsdt.endpoint(address: initialUsdtQuote.recipient)
        let record = try paymentRequestRecord(
            state: .activeRecurring, amount: "1", asset: "usdt",
            recurrence: .init(every: 1, unit: "month", startsAt: "2026-01-01T08:00:00Z",
                              anchor: "2026-01-01T08:00:00Z", endsAt: nil),
            endpoints: automatic ? [endpoint.methodId.rawValue] : [
                endpoint.methodId.rawValue,
                PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            ]
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = PaykitPaymentRequest(subscription: subscription,
                                           billingPeriod: .init(startsAt: now, endsAt: now.addingTimeInterval(3600)),
                                           lifecycleState: .accepted)
        let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request,
                                            isInitialSubscriptionPayment: true, endpoints: [endpoint])
        XCTAssertEqual(context.initialUsdtSubscriptionPayment() != nil, automatic)
        let manager = manager ?? UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw UsdtError.InvalidCredentials })
        let app = AppViewModel()
        app.contactPaymentContext = context
        func view() -> some View {
            UsdtSendView(session: session, onDetails: { _ in }, initialRecipient: endpoint.value, initialAmount: "1", embedded: true,
                         paymentContext: context, quotePayment: quotePayment, authenticatePayment: authenticatePayment, sendPayment: sendPayment)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.keyWindow
        addTeardownBlock {
            await MainActor.run { previousKeyWindow?.makeKey() }
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let root = AppLockContent(lock: lock) {
            if let navigation {
                @Bindable var navigation = navigation
                NavigationStack(path: $navigation.path) {
                    view().navigationDestination(for: Int.self) { _ in
                        Color.black
                            .onAppear { navigation.authorizationVisible = true }
                            .onDisappear { navigation.authorizationVisible = false }
                    }
                }
            } else {
                NavigationStack(path: .constant(pushed ? [1] : [])) {
                    if pushed {
                        Color.black.navigationDestination(for: Int.self) { _ in view() }
                    } else {
                        view()
                    }
                }
            }
        }
        .environment(manager)
        .environment(PaykitPaymentRequestManager())
        .environmentObject(app)
        .environmentObject(ContactsManager())
        .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        .environmentObject(settings)
        .environment(\.scenePhase, .active)
        .preferredColorScheme(.dark)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return window
    }

    func testMonthlyCostCombinesAssetsUsingTheWalletRate() {
        let now = Date()
        let amounts = [
            PaykitAmount(asset: .btc, atomic: 100_000),
            PaykitAmount(asset: .usd, atomic: 200),
            PaykitAmount(asset: .usdt, atomic: 3_000_000),
        ]
        let rate = PaykitExchangeRate(price: "100000", timestamp: now)
        XCTAssertEqual(subscriptionMonthlyCostSats(amounts: amounts, rate: rate, now: now), 105_000)
        XCTAssertNil(subscriptionMonthlyCostSats(amounts: amounts, rate: nil, now: now))
        XCTAssertEqual(subscriptionMonthlyCostSats(amounts: Array(amounts.prefix(1)), rate: nil, now: now), 100_000)
    }

    func testFixedBitcoinPricingUsesRailRatesBeforeAssetRatesAndParity() throws {
        let cases: [(String, String, [ConversionRate], [String], UInt64)] = [
            ("usd", "1000", [.init(asset: "btc", value: "0.001")], ["btc-lightning-bolt11"], 100_000_000),
            ("usdt", "12.34", [.init(asset: "btc", value: "0.00002")], ["btc-lightning-lnurl"], 24680),
            ("btc", "0.001", [.init(asset: "btc", value: "0.5")], ["btc-lightning-bolt11"], 50000),
            ("btc", "0.001", [.init(asset: "btc", value: "2")], ["btc-lightning-bolt11"], 200_000),
            ("btc", "0.001", [.init(asset: "usdt", value: "1000")], ["btc-regtest-p2wpkh", "usdt-ethereum-erc20"], 100_000),
            ("btc", "0.001", [.init(asset: "btc", value: "2"), .init(asset: "btc-regtest", value: "0.5")],
             ["btc-regtest-p2wpkh"], 50000),
            ("usd", "1", [.init(asset: "btc", value: "0.000000011")], ["btc-regtest-p2wpkh"], 2),
            ("usd", "1", [.init(asset: "btc", value: "0.000000019999")], ["btc-lightning-bolt11"], 2),
            ("usd", "1", [.init(asset: "btc", value: "0.00021")],
             ["btc-regtest-p2wpkh", "btc-lightning-bolt11", "btc-lightning-lnurl"], 21000),
        ]
        for (asset, amount, rates, endpoints, expected) in cases {
            let record = try paymentRequestRecord(amount: amount, asset: asset, conversion: .fixed(rates: rates), endpoints: endpoints)
            let request = try PaykitPaymentRequest.parseIncoming(record: record, now: Date(), network: .regtest).get()
            XCTAssertEqual(request.amountValue, amount)
            XCTAssertEqual(record.terms?.amount.asset, asset)
            XCTAssertEqual(record.terms?.conversion, .fixed(rates: rates))
            for endpoint in request.acceptedPaymentEndpointIdentifiers {
                let method = try XCTUnwrap(PublicPaykitService.MethodId(rawValue: endpoint))
                XCTAssertEqual(try request.payment(using: method).amount.atomic, expected)
                XCTAssertTrue(request.acceptsPaymentAmount(expected, method: method))
                XCTAssertFalse(request.acceptsPaymentAmount(expected + 1, method: method))
                if method == .bitcoinLightningBolt11 || method == .bitcoinLightningLnurl {
                    XCTAssertTrue(request.acceptsLightningInvoiceAmount(milliSatoshis: expected * 1000))
                    XCTAssertFalse(request.acceptsLightningInvoiceAmount(milliSatoshis: expected * 1000 + 1))
                }
            }
        }
    }

    func testExternalFixedDenominationRetainsBitcoinCompatibilityAndDeadline() throws {
        let deadline = "2037-01-15T08:00:00Z"
        let endpoints = ["btc-regtest-p2wpkh", "btc-lightning-bolt11", "usdt-arbitrum-address"]
        for asset in ["eur", "gbp"] {
            let record = try paymentRequestRecord(
                amount: "10", asset: asset,
                conversion: .fixed(rates: [.init(asset: "btc", value: "0.000011"), .init(asset: "usdt", value: "2")]),
                paymentDeadline: .at(timestamp: deadline), endpoints: endpoints
            )
            let request = try PaykitPaymentRequest.parseIncoming(record: record, now: Date(), network: .regtest).get()
            XCTAssertEqual(request.amount, PaykitAmount(asset: .btc, atomic: 11000))
            XCTAssertEqual(request.acceptedPaymentEndpointIdentifiers, Array(endpoints.prefix(2)))
            XCTAssertEqual(try request.payment(using: .bitcoinLightningBolt11).amount.atomic, 11000)
            XCTAssertEqual(request.paymentDeadline?.timestamp, deadline)
            XCTAssertNil(request.pricing.conversion)
            XCTAssertEqual(record.terms?.amount.asset, asset)
            XCTAssertEqual(record.terms?.amount.value, "10")
            XCTAssertEqual(record.terms?.conversion, .fixed(rates: [.init(asset: "btc", value: "0.000011"), .init(asset: "usdt", value: "2")]))
            var history = record
            history.state = .proofSubmitted
            XCTAssertEqual(PaykitPaymentRequest(historyRecord: history, now: Date())?.amount, request.amount)
        }
    }

    func testExternalDenominationRequiresAConsistentFixedBitcoinQuote() throws {
        let conversions: [PaymentConversion?] = [
            nil, .perPeriod, .fixed(rates: [.init(asset: "usdt", value: "1")]),
            .fixed(rates: [.init(asset: "btc", value: "0.000011"), .init(asset: "btc-lightning", value: "0.000022")]),
        ]
        for conversion in conversions {
            let record = try paymentRequestRecord(amount: "10", asset: "eur", conversion: conversion,
                                                  endpoints: ["btc-regtest-p2wpkh", "btc-lightning-bolt11", "usdt-arbitrum-address"])
            guard case .failure = PaykitPaymentRequest.parseIncoming(record: record, now: Date(), network: .regtest) else {
                return XCTFail("An external denomination requires a consistent fixed Bitcoin quote")
            }
        }
    }

    func testFixedPricingRejectsRequestedAmountsBeyondCurrencyPrecision() throws {
        for amount in ["9.001", "9." + String(repeating: "0", count: 35) + "1"] {
            let record = try paymentRequestRecord(
                amount: amount, asset: "usd", conversion: .fixed(rates: [.init(asset: "btc", value: "0.00004")]),
                endpoints: ["btc-regtest-p2wpkh"]
            )
            guard case let .failure(reason) = PaykitPaymentRequest.parseIncoming(record: record, now: Date(), network: .regtest) else {
                return XCTFail("Unsupported currency precision was accepted")
            }
            XCTAssertEqual(reason, .invalidAmount)
        }
    }

    func testFixedPricingOmitsUnquotedCrossAssetRails() throws {
        let record = try paymentRequestRecord(
            amount: "1", asset: "usd", conversion: .fixed(rates: [.init(asset: "btc-regtest", value: "0.00021")]),
            endpoints: ["btc-lightning-bolt11", "btc-regtest-p2wpkh", "btc-regtest-p2tr"]
        )
        let request = try PaykitPaymentRequest.parseIncoming(record: record, now: Date(), network: .regtest).get()
        for endpoint in ["btc-regtest-p2wpkh", "btc-regtest-p2tr"] {
            let method = try XCTUnwrap(PublicPaykitService.MethodId(rawValue: endpoint))
            XCTAssertEqual(try request.payment(using: method).amount.atomic, 21000)
        }
        XCTAssertThrowsError(try request.payment(using: .bitcoinLightningBolt11))
    }

    func testUnsupportedFixedPricingCannotBecomePayable() throws {
        let rates: [[ConversionRate]] = [
            [], [.init(asset: "usdt", value: "1")],
            [.init(asset: "btc", value: "0")], [.init(asset: "btc", value: "-1")],
            [.init(asset: "btc", value: "1e-3")], [.init(asset: "btc", value: " 1")],
            [.init(asset: "btc", value: "1\n")], [.init(asset: "btc", value: "184467440738")],
            [.init(asset: "btc", value: "0.123456789012345678901234567890123456789")],
            [.init(asset: "btc", value: "1"), .init(asset: "btc", value: "2")],
        ]
        for conversion in rates.map({ PaymentConversion.fixed(rates: $0) }) + [.perPeriod] {
            let record = try paymentRequestRecord(
                amount: "1", asset: "usd", conversion: conversion,
                endpoints: ["btc-regtest-p2wpkh", "btc-lightning-bolt11"]
            )
            let request = try PaykitPaymentRequest.parseIncoming(record: record, now: Date(), network: .regtest).get()
            let method = try XCTUnwrap(PublicPaykitService.MethodId(rawValue: "btc-regtest-p2wpkh"))
            XCTAssertThrowsError(try request.payment(using: method))
            XCTAssertThrowsError(try request.payment(using: .bitcoinLightningBolt11))
        }
    }

    func testConversionSubscriptionsPreservePricingTerms() throws {
        let record = try paymentRequestRecord(
            conversion: .fixed(rates: [.init(asset: "btc", value: "0.5")]),
            recurrence: .init(every: 1, unit: "month", startsAt: "2027-01-01T00:00:00Z", anchor: "2027-01-01T00:00:00Z", endsAt: nil)
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        XCTAssertEqual(subscription.pricing.conversion, record.terms?.conversion)
    }

    func testRefreshModesLoadStoredRequestsAndControlPrivateMessageSync() async throws {
        let stored = try paymentRequestRecord(id: "stored")
        let incoming = try paymentRequestRecord(id: "incoming")
        let modes: [PaykitPaymentRequestRefreshMode] = [.stored, .inbox, .full]
        for mode in modes {
            for priority in [PaykitSdkOperationLock.Priority.ordered, .background] {
                let context = "\(mode), \(priority)"
                let sdk = PaymentRequestSdkMock(records: [stored])
                await sdk.setIncomingRecords([incoming])
                let manager = paymentRequestManager(sdk: sdk)

                await manager.refresh(mode: mode, forceFresh: priority == .ordered)

                let expectedIds = mode == .stored ? [stored.paymentRequestId] : [stored.paymentRequestId, incoming.paymentRequestId]
                XCTAssertEqual(Set(manager.pendingRequests.map(\.paymentRequestId)), Set(expectedIds), context)
                let snapshot = await sdk.snapshot()
                XCTAssertEqual(snapshot.processCallCount, mode == .full ? 1 : 0, context)
                XCTAssertEqual(snapshot.receiveCallCount, mode >= .inbox ? 1 : 0, context)
                XCTAssertEqual(snapshot.paymentRequestListCallCount, 1, context)
                let priorities = await sdk.operationPriorities
                XCTAssertEqual(priorities["pending"] ?? [], mode == .full ? [priority] : [], context)
                XCTAssertEqual(priorities["receive"] ?? [], mode >= .inbox ? [priority] : [], context)
                XCTAssertEqual(priorities["observation"], [priority], context)
                XCTAssertNil(priorities["requests"], context)
                XCTAssertNil(priorities["peers"], context)
                XCTAssertEqual(priorities["inbox"] ?? [], mode >= .inbox && priority == .background ? [.background] : [], context)
            }
        }
    }

    func testForcedAndNonBackgroundRefreshRetainSeparateReceiveAndObservation() async {
        for mode in [PaykitPaymentRequestRefreshMode.inbox, .full] {
            for priority in [PaykitSdkOperationLock.Priority.background, .ordered, .interactive] {
                let sdk = PaymentRequestSdkMock(records: [])
                let manager = paymentRequestManager(sdk: sdk)
                await manager.refresh(mode: mode, forceFresh: priority == .background, refreshPriority: priority)
                let priorities = await sdk.operationPriorities
                XCTAssertEqual(priorities["receive"], [priority])
                XCTAssertEqual(priorities["observation"], [priority])
                XCTAssertNil(priorities["inbox"])
            }
        }
    }

    func testAutomaticFullRefreshFinishesPendingDrainBeforeObservationAndStopsOnDeferral() async throws {
        for deferred in [false, true] {
            let sdk = PaymentRequestSdkMock(records: [])
            let manager = paymentRequestManager(sdk: sdk)
            await sdk.pauseNextProcess()
            if deferred {
                await sdk.failNextProcess(with: PaykitPaymentRequestError.operationInProgress)
            }
            let refresh = Task { await manager.refresh(mode: .full) }
            try await waitUntil { await sdk.processIsPaused() }
            let paused = await sdk.operationPriorities
            XCTAssertEqual(paused["pending"], [.background])
            XCTAssertNil(paused["inbox"])
            XCTAssertNil(paused["receive"])
            XCTAssertNil(paused["observation"])
            await sdk.resumeProcess()
            let result = await refresh.value
            let priorities = await sdk.operationPriorities
            XCTAssertEqual(result, !deferred)
            XCTAssertEqual(priorities["pending"], [.background])
            XCTAssertEqual(priorities["inbox"] ?? [], deferred ? [] : [.background])
            XCTAssertEqual(priorities["receive"] ?? [], deferred ? [] : [.background])
            XCTAssertEqual(priorities["observation"] ?? [], deferred ? [] : [.background])
        }
    }

    func testOverlappingRefreshesUpgradeOnlyForStrongerModes() async throws {
        let modes: [PaykitPaymentRequestRefreshMode] = [.stored, .inbox, .full]
        for initialMode in modes {
            for requestedMode in modes {
                let context = "\(initialMode) then \(requestedMode)"
                let sdk = PaymentRequestSdkMock(records: [])
                let manager = paymentRequestManager(sdk: sdk)
                await sdk.pauseNextPaymentRequestList()
                let initialRefresh = Task { await manager.refresh(mode: initialMode, messagePriority: .background) }
                try await waitUntil { await sdk.paymentRequestListIsPaused() }
                let overlappingRefreshStarted = expectation(description: context)
                let overlappingRefresh = Task {
                    overlappingRefreshStarted.fulfill()
                    return await manager.refresh(mode: requestedMode)
                }
                await fulfillment(of: [overlappingRefreshStarted], timeout: 1)

                let pausedSnapshot = await sdk.snapshot()
                XCTAssertEqual(pausedSnapshot.processCallCount, initialMode == .full ? 1 : 0, context)
                XCTAssertEqual(pausedSnapshot.receiveCallCount, initialMode >= .inbox ? 1 : 0, context)
                XCTAssertEqual(pausedSnapshot.paymentRequestListCallCount, 1, context)
                await sdk.resumePaymentRequestList()
                let initialSucceeded = await initialRefresh.value
                let overlappingSucceeded = await overlappingRefresh.value
                XCTAssertTrue(initialSucceeded, context)
                XCTAssertTrue(overlappingSucceeded, context)

                let upgrades = requestedMode > initialMode
                let snapshot = await sdk.snapshot()
                XCTAssertEqual(snapshot.processCallCount, max(initialMode, requestedMode) == .full ? 1 : 0, context)
                XCTAssertEqual(snapshot.receiveCallCount, (initialMode >= .inbox ? 1 : 0) + (upgrades ? 1 : 0), context)
                XCTAssertEqual(snapshot.paymentRequestListCallCount, upgrades ? 2 : 1, context)
                let priorities = await sdk.operationPriorities
                XCTAssertEqual(
                    priorities["pending"] ?? [],
                    initialMode == .full ? [.background] : requestedMode == .full ? [.background] : [],
                    context
                )
                XCTAssertEqual(
                    priorities["receive"] ?? [],
                    (initialMode >= .inbox ? [.background] : []) + (upgrades ? [.background] : []),
                    context
                )
            }
        }
    }

    func testStoredRefreshReportsCoalescedFailureBeforeLoadingSubscriptions() async throws {
        defer { PaykitSubscriptionNotificationTargetStore.clear() }
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: timestamp(now), anchor: timestamp(now), endsAt: nil
        )
        let record = try paymentRequestRecord(
            counterparty: "pubky\(String(repeating: "y", count: 52))", state: .activeRecurring, recurrence: recurrence
        )
        let target = try XCTUnwrap(PaykitSubscriptionNotificationTarget(userInfo: [
            "payer_identity": "pubky\(String(repeating: "z", count: 52))",
            "payment_request_id": record.paymentRequestId,
            "counterparty": record.counterparty,
            "billing_period_starts_at": PaykitSubscriptionTimestamp.string(from: now),
        ]))
        PaykitSubscriptionNotificationTargetStore.save(target)
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await sdk.setReceiveError(.receive)
        await sdk.pauseNextProcess()
        let fullRefresh = Task { await manager.refresh() }
        try await waitUntil { await sdk.processIsPaused() }

        let storedRefreshStarted = expectation(description: "Stored subscription refresh started")
        let storedRefresh = Task {
            storedRefreshStarted.fulfill()
            return await manager.refresh(mode: .stored)
        }
        await fulfillment(of: [storedRefreshStarted], timeout: 1)
        await sdk.resumeProcess()
        let fullSucceeded = await fullRefresh.value
        let storedSucceeded = await storedRefresh.value

        XCTAssertFalse(fullSucceeded)
        XCTAssertFalse(storedSucceeded)
        XCTAssertEqual(PaykitSubscriptionNotificationTargetStore.load(), target)
        XCTAssertTrue(manager.subscriptions.isEmpty)
        let failedSnapshot = await sdk.snapshot()
        XCTAssertEqual(failedSnapshot.paymentRequestListCallCount, 0)

        let retrySucceeded = await manager.refresh(mode: .stored)
        XCTAssertTrue(retrySucceeded)
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertEqual(request.paymentRequestId, record.paymentRequestId)
        XCTAssertNotNil(request.billingPeriod)
        XCTAssertTrue(target.matches(request))
        XCTAssertTrue(manager.markPresentedIfPending(request))
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertTrue(manager.requestPresentation(request))
        XCTAssertNil(PaykitSubscriptionNotificationTargetStore.load())
        XCTAssertEqual(manager.requestsForPresentation(), [request])
        XCTAssertEqual(manager.deferPresentation(request), .retryScheduled)
        PaykitSubscriptionNotificationTargetStore.save(target)
        manager.dismissPreparingRequest(request)
        XCTAssertNil(PaykitSubscriptionNotificationTargetStore.load())
        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertTrue(manager.requestPresentation(request))
    }

    func testAutomaticRefreshPausesWithoutCancellingAdmittedWorkAndResumes() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        var canRefresh = true
        await sdk.pauseNextPaymentRequestList()
        let admitted = Task { await manager.refresh(canRefresh: { canRefresh }) }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }
        let waiting = expectation(description: "Fresh refresh waiting for admitted work")
        let queued = Task {
            waiting.fulfill()
            return await manager.refresh(forceFresh: true, canRefresh: { canRefresh })
        }
        await fulfillment(of: [waiting], timeout: 1)
        canRefresh = false
        await sdk.resumePaymentRequestList()
        let admittedResult = await admitted.value
        let queuedResult = await queued.value
        let pausedResult = await manager.refresh(canRefresh: { canRefresh })
        XCTAssertTrue(admittedResult)
        XCTAssertFalse(queuedResult)
        XCTAssertFalse(pausedResult)
        let paused = await sdk.snapshot()
        XCTAssertEqual(paused.paymentRequestListCallCount, 1)

        let explicitResult = await manager.refresh(mode: .stored, forceFresh: true)
        XCTAssertTrue(explicitResult, "Explicit proof refresh is not paused")
        canRefresh = true
        let resumedResult = await manager.refresh(canRefresh: { canRefresh })
        XCTAssertTrue(resumedResult)
        let resumed = await sdk.snapshot()
        XCTAssertEqual(resumed.paymentRequestListCallCount, 3)
    }

    func testFreshRefreshRereadsRequestsChangedAfterSnapshot() async throws {
        let refreshPriorities: [PaykitSdkOperationLock.Priority?] = [nil, .background]
        for refreshPriority in refreshPriorities {
            let record = try paymentRequestRecord()
            let sdk = PaymentRequestSdkMock(records: [record])
            let manager = paymentRequestManager(sdk: sdk)
            await sdk.pauseNextPaymentRequestList()
            let first = Task { await manager.refresh(messagePriority: .background) }
            try await waitUntil { await sdk.paymentRequestListIsPaused() }

            await sdk.setRecords([])
            let refreshStarted = expectation(description: "Request state refresh started")
            let fresh = Task {
                refreshStarted.fulfill()
                await manager.refresh(forceFresh: true, messagePriority: .background, refreshPriority: refreshPriority)
            }
            await fulfillment(of: [refreshStarted], timeout: 1)
            await sdk.resumePaymentRequestList()
            _ = await first.value
            await fresh.value

            XCTAssertTrue(manager.pendingRequests.isEmpty)
            let snapshot = await sdk.snapshot()
            XCTAssertEqual(snapshot.paymentRequestListCallCount, 2)
            let priorities = await sdk.operationPriorities
            let expectedPriority = refreshPriority ?? .ordered
            XCTAssertEqual(priorities["pending"], [.background, expectedPriority])
            XCTAssertEqual(priorities["receive"], [.background, expectedPriority])
            XCTAssertEqual(priorities["observation"], [.background, expectedPriority])
        }
    }

    func testFreshRefreshRereadsProofStateChangedDuringNotificationSynchronization() async throws {
        actor InFlightPayments {
            var ids: Set<PaykitPaymentRequest.ID>

            init(_ id: PaykitPaymentRequest.ID) {
                ids = [id]
            }

            func clear() {
                ids = []
            }
        }

        let record = try paymentRequestRecord()
        let requestId = PaykitPaymentRequest.ID(paymentRequestId: record.paymentRequestId, counterparty: record.counterparty)
        let sdk = PaymentRequestSdkMock(records: [record])
        let inFlightPayments = InFlightPayments(requestId)
        let center = PaykitSubscriptionNotificationCenterMock()
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: PaymentRequestPresentationMemoryStore(),
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: PaymentRequestSubscriptionStateMemoryStore(),
            subscriptionNotificationScheduler: PaykitSubscriptionNotificationScheduler(center: center),
            completedPaymentProofKinds: { _ in [:] },
            inFlightPaymentRequestIds: { _ in await inFlightPayments.ids },
            isAvailable: { true },
            logWarning: { _ in }
        )
        manager.activate(identity: "pubky\(String(repeating: "z", count: 52))")
        await center.pauseNextPendingRequests()
        let first = Task { await manager.refresh() }
        try await waitUntil { await center.isPendingRequestsPaused }
        XCTAssertTrue(manager.pendingRequests.isEmpty)

        await inFlightPayments.clear()
        let refreshStarted = expectation(description: "Proof state refresh started")
        let afterFailure = Task {
            refreshStarted.fulfill()
            await manager.refresh(mode: .stored, forceFresh: true)
        }
        await fulfillment(of: [refreshStarted], timeout: 1)
        await center.resumePendingRequests()
        _ = await first.value
        await afterFailure.value

        XCTAssertEqual(manager.pendingRequests.map(\.id), [requestId])
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.paymentRequestListCallCount, 2)
        XCTAssertEqual(snapshot.processCallCount, 1)
        XCTAssertEqual(snapshot.receiveCallCount, 1)
    }

    func testClearInvalidatesStrongerRefreshWaitingForWeakerMode() async throws {
        let modes: [PaykitPaymentRequestRefreshMode] = [.stored, .inbox, .full]
        for initialMode in modes {
            for requestedMode in modes where requestedMode > initialMode {
                let context = "\(initialMode) then \(requestedMode)"
                let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
                let manager = paymentRequestManager(sdk: sdk)
                await sdk.pauseNextPaymentRequestList()
                let initialRefresh = Task { await manager.refresh(mode: initialMode) }
                try await waitUntil { await sdk.paymentRequestListIsPaused() }
                let overlappingRefreshStarted = expectation(description: context)
                let overlappingRefresh = Task {
                    overlappingRefreshStarted.fulfill()
                    await manager.refresh(mode: requestedMode)
                }
                await fulfillment(of: [overlappingRefreshStarted], timeout: 1)

                manager.clear()
                await sdk.resumePaymentRequestList()
                _ = await initialRefresh.value
                await overlappingRefresh.value

                XCTAssertTrue(manager.pendingRequests.isEmpty, context)
                XCTAssertTrue(manager.historyRequests.isEmpty, context)
                let snapshot = await sdk.snapshot()
                XCTAssertEqual(snapshot.processCallCount, 0, context)
                XCTAssertEqual(snapshot.receiveCallCount, initialMode == .inbox ? 1 : 0, context)
                XCTAssertEqual(snapshot.paymentRequestListCallCount, 1, context)
            }
        }
    }

    func testCanceledRefreshDoesNotUpgradeInFlightStoredRefresh() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await sdk.pauseNextPaymentRequestList()
        let storedRefresh = Task { await manager.refresh(mode: .stored) }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }
        let fullRefreshStarted = expectation(description: "Full refresh started")
        let fullRefresh = Task {
            fullRefreshStarted.fulfill()
            await manager.refresh()
        }
        await fulfillment(of: [fullRefreshStarted], timeout: 1)

        fullRefresh.cancel()
        await sdk.resumePaymentRequestList()
        _ = await storedRefresh.value
        await fullRefresh.value

        XCTAssertEqual(manager.pendingRequests.count, 1)
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.processCallCount, 0)
        XCTAssertEqual(snapshot.receiveCallCount, 0)
        XCTAssertEqual(snapshot.paymentRequestListCallCount, 1)
    }

    func testFreshRefreshDoesNotOutliveCancellationOrIdentityChange() async throws {
        let refreshPriorities: [PaykitSdkOperationLock.Priority?] = [nil, .background]
        for refreshPriority in refreshPriorities {
            for invalidation in ["cancel", "clear", "identity"] {
                let sdk = PaymentRequestSdkMock(records: [])
                let manager = paymentRequestManager(sdk: sdk)
                await sdk.pauseNextPaymentRequestList()
                let first = Task { await manager.refresh() }
                try await waitUntil { await sdk.paymentRequestListIsPaused() }
                let refreshStarted = expectation(description: invalidation)
                let fresh = Task {
                    refreshStarted.fulfill()
                    await manager.refresh(forceFresh: true, refreshPriority: refreshPriority)
                }
                await fulfillment(of: [refreshStarted], timeout: 1)

                switch invalidation {
                case "cancel": fresh.cancel()
                case "clear": manager.clear()
                default: manager.activate(identity: "pubky\(String(repeating: "y", count: 52))")
                }
                await sdk.resumePaymentRequestList()
                _ = await first.value
                await fresh.value

                let snapshot = await sdk.snapshot()
                XCTAssertEqual(snapshot.paymentRequestListCallCount, 1, invalidation)
                XCTAssertTrue(manager.pendingRequests.isEmpty, invalidation)
            }
        }
    }

    func testReceivedPaymentContactsIncludeSharedServerRequestsAndLatePayments() async throws {
        let payer = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        var record = try receivedPaymentRecord(counterparty: payer)
        record.proposalAppId = "paykit-server"
        record.state = .canceled
        let contacts = await PaykitReceivedPaymentContacts(records: [record], network: .regtest)

        XCTAssertEqual(contacts.contact(onchainAddresses: ["bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"]), payer)
        XCTAssertNil(contacts.contact(onchainAddresses: ["bcrt1qnewlist"]))
    }

    func testReceivedPaymentContactsRejectUnusableRequests() async throws {
        let valid = try receivedPaymentRecord()
        var payer = valid
        payer.localRole = .payer
        var invalid = valid
        invalid.state = .invalidConflict
        var invalidReason = valid
        invalidReason.invalidReason = "conflicting terms"
        var unknownRole = valid
        unknownRole.localRole = nil
        var noTerms = valid
        noTerms.terms = nil
        var malformed = valid
        malformed.terms?.paymentEndpoints = ["btc-regtest-p2wpkh": "not JSON"]
        var wrongAsset = valid
        wrongAsset.terms?.amount.asset = "usd"
        var wrongNetwork = valid
        wrongNetwork.terms?.acceptedPaymentEndpointIdentifiers = ["btc-bitcoin-p2wpkh"]
        wrongNetwork.terms?.paymentEndpoints = ["btc-bitcoin-p2wpkh": #"{"value":"bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"}"#]
        var badKey = valid
        badKey.counterparty = "invalid"
        var unaccepted = valid
        unaccepted.terms?.acceptedPaymentEndpointIdentifiers = []

        let contacts = await PaykitReceivedPaymentContacts(
            records: [payer, invalid, invalidReason, unknownRole, noTerms, malformed, wrongAsset, wrongNetwork, badKey, unaccepted],
            network: .regtest
        )
        XCTAssertTrue(contacts.isEmpty)
    }

    func testReceivedPaymentContactsRejectAmbiguousAddressesAndTransactions() async throws {
        let first = try receivedPaymentRecord()
        var sameContact = first
        sameContact.counterparty = String(first.counterparty.dropFirst(5))
        var other = try receivedPaymentRecord(counterparty: "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o")
        let repeated = await PaykitReceivedPaymentContacts(records: [first, sameContact], network: .regtest)
        XCTAssertEqual(repeated.contact(onchainAddresses: ["bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"]), first.counterparty)
        let reused = await PaykitReceivedPaymentContacts(records: [first, other], network: .regtest)
        XCTAssertNil(reused.contact(onchainAddresses: ["bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"]))

        other.terms?.paymentEndpoints = ["btc-regtest-p2wpkh": #"{"value":"bcrt1qpsps9chsjnnd3veems9phzlvw42em682rsj8hh"}"#]
        let batched = await PaykitReceivedPaymentContacts(records: [first, other], network: .regtest)
        XCTAssertNil(batched.contact(onchainAddresses: [
            "bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd",
            "bcrt1qpsps9chsjnnd3veems9phzlvw42em682rsj8hh",
        ]))
    }

    func testReceivedPaymentContactsMatchExactLightningInvoiceOnCorrectNetwork() async throws {
        let invoice = "lnbcrt200n1p5hn4c8dqqnp4qwrgh4a03djj2sl34465uwnxhva0gtpjm4u8kvzgc5jergrkm9syypp55lwcgfpkdwuknmekjgte" +
            "d72n0ddl5qtaha7knk7c9n7yrjr4auassp5jgqw0a9w33e2ta4j7gyjrvsvu0lv844w895305nd8spnknq3f2hq9qyysgqcqzp2x" +
            "qyz5vqrzjq29gjy9sqjrrp48tz7hj2e5vm4l2dukc4csf2mn6qm32u3hted5leapyqqqqqqqtcsqqqqlgqqqqqqgq2qd2gk64eg2" +
            "kfxtdaryrlh98hvu97jdaxz2ma7aeyuy2uy9vkn9x5qft47p9taju297xnrehva20xcfml7wacuv737xv3xjjzyrtplcxqpfpu9dt"
        var record = try receivedPaymentRecord()
        record.terms?.acceptedPaymentEndpointIdentifiers = ["btc-lightning-bolt11"]
        record.terms?.paymentEndpoints = try ["btc-lightning-bolt11": PublicPaykitService.serializePayload(value: invoice)]
        let contacts = await PaykitReceivedPaymentContacts(records: [record], network: .regtest)
        let paymentHash = try await Bolt11.parse(invoice).paymentHash
        XCTAssertEqual(contacts.contact(paymentHash: paymentHash.uppercased()), record.counterparty)
        XCTAssertNil(contacts.contact(paymentHash: String(repeating: "0", count: 64)))
        let payment = LightningActivity(
            walletId: WalletScope.default, id: paymentHash, txType: .received, status: .succeeded,
            value: 20, fee: nil, invoice: "No invoice", message: "", timestamp: 123, preimage: nil,
            contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
        )
        guard case let .lightning(updated) = contacts.attributing(.lightning(payment)) else {
            return XCTFail("Expected contact from the exact payment hash")
        }
        XCTAssertEqual(updated.contact, record.counterparty)
        let unmatched1 = await PaykitReceivedPaymentContacts(records: [record], network: .bitcoin)
        XCTAssertTrue(unmatched1.isEmpty)
        record.terms?.paymentEndpoints = ["btc-lightning-bolt11": #"{"value":"lnbcrt1invalid"}"#]
        let unmatched2 = await PaykitReceivedPaymentContacts(records: [record], network: .regtest)
        XCTAssertTrue(unmatched2.isEmpty)
    }

    func testReceivedPaymentContactsUseEndpointNetworkForSignetAddresses() async throws {
        let address = "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"
        var record = try receivedPaymentRecord()
        record.terms?.acceptedPaymentEndpointIdentifiers = ["btc-signet-p2wpkh"]
        record.terms?.paymentEndpoints = try ["btc-signet-p2wpkh": PublicPaykitService.serializePayload(value: address)]
        let signet = await PaykitReceivedPaymentContacts(records: [record], network: .signet)
        XCTAssertEqual(signet.contact(onchainAddresses: [address]), record.counterparty)
        let unmatched1 = await PaykitReceivedPaymentContacts(records: [record], network: .bitcoin)
        XCTAssertTrue(unmatched1.isEmpty)
        let unmatched2 = await PaykitReceivedPaymentContacts(records: [record], network: .testnet)
        XCTAssertTrue(unmatched2.isEmpty)
    }

    func testReceivedPaymentAttributionPreservesExistingContactsAndMetadata() async throws {
        let record = try receivedPaymentRecord()
        let contacts = await PaykitReceivedPaymentContacts(records: [record], network: .regtest)
        var payment = receivedOnchainActivity()
        XCTAssertNil(contacts.attributing(.onchain(payment)), "Wait for complete transaction outputs")
        guard case let .onchain(updated) = contacts.attributing(.onchain(payment), outputAddresses: [payment.address]) else {
            return XCTFail("Expected received contact attribution")
        }
        XCTAssertEqual(updated.contact, record.counterparty)
        XCTAssertEqual(updated.value, payment.value)
        XCTAssertEqual(updated.seenAt, payment.seenAt)
        XCTAssertEqual(updated.confirmTimestamp, payment.confirmTimestamp)
        payment.contact = "already assigned"
        XCTAssertNil(contacts.attributing(.onchain(payment), outputAddresses: [payment.address]))
        payment.contact = nil
        payment.txType = .sent
        XCTAssertNil(contacts.attributing(.onchain(payment), outputAddresses: [payment.address]))
    }

    func testReceivedPaymentAttributionRequiresReceivingAddressInRequestAndOutputs() async throws {
        let contacts = try await PaykitReceivedPaymentContacts(records: [receivedPaymentRecord()], network: .regtest)
        var payment = receivedOnchainActivity()
        let requestAddress = payment.address
        let otherAddress = "bcrt1qpsps9chsjnnd3veems9phzlvw42em682rsj8hh"
        XCTAssertNil(contacts.attributing(.onchain(payment), outputAddresses: [otherAddress]))
        payment.address = otherAddress
        XCTAssertNil(contacts.attributing(.onchain(payment), outputAddresses: [otherAddress, requestAddress]))
    }

    func testReceivedPaymentAttributionKeepsAmbiguityVetoAcrossOutputs() async throws {
        let payment = receivedOnchainActivity()
        var other = try receivedPaymentRecord(counterparty: "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o")
        let otherAddress = "bcrt1qpsps9chsjnnd3veems9phzlvw42em682rsj8hh"
        other.terms?.paymentEndpoints = try ["btc-regtest-p2wpkh": PublicPaykitService.serializePayload(value: otherAddress)]
        let contacts = try await PaykitReceivedPaymentContacts(records: [receivedPaymentRecord(), other], network: .regtest)
        XCTAssertNil(contacts.attributing(.onchain(payment), outputAddresses: [payment.address, otherAddress]))
    }

    func testReceivedPaymentAttributionMatchesLateServerInvoiceAfterChangeOutput() async throws {
        var record = try receivedPaymentRecord()
        record.proposalAppId = "paykit-server"
        record.state = .canceled
        let payment = receivedOnchainActivity()
        let contacts = await PaykitReceivedPaymentContacts(records: [record], network: .regtest)
        guard case let .onchain(updated) = contacts.attributing(
            .onchain(payment), outputAddresses: ["bcrt1qpsps9chsjnnd3veems9phzlvw42em682rsj8hh", payment.address]
        ) else { return XCTFail("Expected the receiving server invoice to identify its contact") }
        XCTAssertEqual(updated.contact, record.counterparty)
    }

    private func receivedOnchainActivity() -> OnchainActivity {
        OnchainActivity(
            walletId: WalletScope.default, id: "received", txType: .received, txId: "tx", value: 15000,
            fee: 0, feeRate: 0, address: "bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd", confirmed: true, timestamp: 123,
            isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: 124,
            channelId: nil, transferTxId: nil, contact: nil, createdAt: 123, updatedAt: 124, seenAt: 125
        )
    }

    func testReceivedPaymentContactsRefreshAndClearWithIdentity() async throws {
        var record = try receivedPaymentRecord()
        record.proposalAppId = "paykit-server"
        let sdk = PaymentRequestSdkMock(records: [])
        let manager = paymentRequestManager(sdk: sdk)
        manager.activate(identity: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg")
        await sdk.setActiveIdentity("pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg")
        await manager.refresh()
        XCTAssertTrue(manager.receivedPaymentContacts.isEmpty)
        await sdk.setRecords([record])
        let visibleRequests = await sdk.paymentRequests()
        XCTAssertTrue(visibleRequests.isEmpty)
        await manager.refresh()
        XCTAssertEqual(
            manager.receivedPaymentContacts.contact(onchainAddresses: ["bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"]),
            record.counterparty
        )
        XCTAssertTrue(manager.historyRequests.isEmpty)
        manager.activate(identity: "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o")
        XCTAssertTrue(manager.receivedPaymentContacts.isEmpty)
    }

    private func receivedPaymentRecord(
        counterparty: String = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
    ) throws -> PaymentRequestRecord {
        try paymentRequestRecord(
            counterparty: counterparty, role: .payee,
            endpoints: ["btc-regtest-p2wpkh"], paymentEndpoints: ["btc-regtest-p2wpkh": #"{"value":"bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"}"#]
        )
    }

    func testRequestEndpointsKeepSeparateAddressesWithoutChangingContactListState() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let service = PrivatePaykitService()
        let publicKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let method = PublicPaykitService.onchainMethodId(for: "bcrt1qinvoice")
        let addresses = ["invoice-a": "bcrt1qinvoicea", "invoice-b": "bcrt1qinvoiceb"]
        try await service.consumePrivatePaymentList(
            publicKey: publicKey,
            context: PrivatePaykitPaymentContext(paymentAppsByEndpoint: [:], paymentListVersion: 7),
            attemptId: UUID()
        )

        for (index, id) in ["invoice-a", "invoice-b", "invoice-a"].enumerated() {
            let address = try XCTUnwrap(addresses[id])
            let endpointData = try PublicPaykitService.serializePayload(value: address)
            let record = try paymentRequestRecord(
                id: id,
                counterparty: publicKey,
                endpoints: [method.rawValue],
                paymentEndpoints: [method.rawValue: endpointData]
            )
            let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
            let latest = try PublicPaykitService.Endpoint(
                methodId: method,
                value: "current-list-target-\(index)",
                min: nil,
                max: nil,
                rawPayload: PublicPaykitService.serializePayload(value: "current-list-target-\(index)")
            )
            await service.cacheResolvedEndpoints([latest], publicKey: publicKey)
            let resolution = try boundResolution(publicKey: publicKey, method: method, payload: endpointData)
            let result = await service.privatePaymentResult(
                publicKey: publicKey,
                paymentRequest: request,
                resolution: resolution,
                validateEndpoints: { endpoints, allowUsedOnchainAddress in
                    XCTAssertFalse(allowUsedOnchainAddress)
                    XCTAssertEqual(endpoints.map(\.value), [address])
                    return endpoints
                }
            )
            guard case let .opened(target, context, _) = result else { return XCTFail("Expected the bound invoice") }
            XCTAssertEqual(target, address)
            let paymentContext = try XCTUnwrap(context)
            XCTAssertNil(paymentContext.paymentListVersion)
            XCTAssertEqual(try paymentContext.paymentAppId(for: method.rawValue), "bitkit")
            try await service.consumePrivatePaymentList(publicKey: publicKey, context: paymentContext, attemptId: UUID())
            let contact = await service.state.contacts[publicKey]
            XCTAssertEqual(contact?.consumedPrivatePaymentListVersion, 7)
            XCTAssertEqual(contact?.cachedResolvedEndpoints.map(\.endpointData), [latest.rawPayload])
        }
    }

    func testReleaseGivesBackOnlyAListItsOwnAttemptConsumed() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let service = PrivatePaykitService()
        let publicKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        try await service.consumePrivatePaymentList(publicKey: publicKey, context: listContext(version: 6), attemptId: UUID())
        try await service.consumePrivatePaymentList(publicKey: publicKey, context: listContext(version: 7), attemptId: UUID(), owner: "attempt-a")

        try await service.releaseConsumedPaymentList(publicKey: publicKey, version: 7, previousVersion: 6, owner: "attempt-b")
        let afterOtherOwner = await service.state.contacts[publicKey]
        try await service.releaseConsumedPaymentList(publicKey: publicKey, version: 7, previousVersion: 6, owner: "attempt-a")
        let afterOwner = await service.state.contacts[publicKey]

        XCTAssertEqual(afterOtherOwner?.consumedPrivatePaymentListVersion, 7)
        XCTAssertEqual(afterOwner?.consumedPrivatePaymentListVersion, 6)
        XCTAssertNil(afterOwner?.consumedPrivatePaymentListOwner)
    }

    func testReleaseLeavesAManualPaymentsConsumptionOfTheSameVersion() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let service = PrivatePaykitService()
        let publicKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        try await service.consumePrivatePaymentList(publicKey: publicKey, context: listContext(version: 7), attemptId: UUID())

        // An automatic attempt journaled version 7 but a restart came before it consumed the list.
        try await service.releaseConsumedPaymentList(publicKey: publicKey, version: 7, previousVersion: nil, owner: "attempt-a")

        let contact = await service.state.contacts[publicKey]
        XCTAssertEqual(contact?.consumedPrivatePaymentListVersion, 7)
    }

    func testConsumeFailsWhenTheListChangedSinceItsPreviousVersionWasRead() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let service = PrivatePaykitService()
        let publicKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        try await service.consumePrivatePaymentList(publicKey: publicKey, context: listContext(version: 6), attemptId: UUID())

        do {
            try await service.consumePrivatePaymentList(
                publicKey: publicKey,
                context: listContext(version: 7),
                attemptId: UUID(),
                owner: "attempt-a",
                expectedPreviousVersion: .some(nil)
            )
            XCTFail("A list consumed since the attempt read it must not be consumed over")
        } catch PrivatePaykitError.paymentListAlreadyConsumed {}

        let contact = await service.state.contacts[publicKey]
        XCTAssertEqual(contact?.consumedPrivatePaymentListVersion, 6)
        XCTAssertNil(contact?.consumedPrivatePaymentListOwner)
    }

    func testContactStateSavedBeforeListOwnersDecodes() throws {
        let saved = #"{"cachedResolvedEndpoints":[],"consumedPrivatePaymentListVersion":3,"receivedInvoicePaymentHashes":[],"hasPublishedPrivatePaymentList":false}"#

        let contact = try JSONDecoder().decode(PrivatePaykitService.ContactState.self, from: Data(saved.utf8))

        XCTAssertEqual(contact.consumedPrivatePaymentListVersion, 3)
        XCTAssertNil(contact.consumedPrivatePaymentListOwner)
    }

    private func listContext(version: UInt64) -> PrivatePaykitPaymentContext {
        PrivatePaykitPaymentContext(paymentAppsByEndpoint: [:], paymentListVersion: version)
    }

    func testUsdtOnlyPrivateContactRetainsItsEndpointAndListVersion() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let service = PrivatePaykitService()
        let publicKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let endpoint = try PaykitUsdt.endpoint(address: "0x1111111111111111111111111111111111111111")
        var resolution = try boundResolution(publicKey: publicKey, method: .usdtArbitrum, payload: endpoint.rawPayload)
        resolution.privatePaymentListVersion = 7
        let result = await service.privatePaymentResult(
            publicKey: publicKey, paymentRequest: nil, resolution: resolution,
            validateEndpoints: { endpoints, _ in
                XCTAssertEqual(endpoints.map(\.methodId), [.usdtArbitrum])
                return endpoints
            }
        )
        guard case let .opened(target, context, endpoints) = result else { return XCTFail("Expected the private USDT endpoint") }
        XCTAssertEqual(target, PaykitUsdt.paymentURI(address: endpoint.value))
        XCTAssertEqual(context?.paymentListVersion, 7)
        XCTAssertEqual(endpoints.map(\.value), [endpoint.value])
    }

    func testPaykitServerRequestsAreMerchantRequests() throws {
        let personal = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(), now: Date()))
        let merchant = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(proposalAppId: "paykit-server"), now: Date()))
        let other = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(proposalAppId: "marketplace"), now: Date()))

        XCTAssertFalse(personal.isMerchantRequest)
        XCTAssertTrue(merchant.isMerchantRequest)
        XCTAssertTrue(merchant.updatingLifecycleState(.accepted).isMerchantRequest)
        XCTAssertFalse(other.isMerchantRequest)
        let outgoing = try XCTUnwrap(PaykitPaymentRequest(
            historyRecord: paymentRequestRecord(role: .payee, proposalAppId: "paykit-server"),
            now: Date()
        ))
        XCTAssertFalse(outgoing.isMerchantRequest)
    }

    func testRequestEndpointUsesOnlyPayableResolvedCandidates() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let service = PrivatePaykitService()
        let method = PublicPaykitService.onchainMethodId(for: "bcrt1qinvoice")
        let payload = try PublicPaykitService.serializePayload(value: "bcrt1qinvoice")
        let record = try paymentRequestRecord(endpoints: [method.rawValue], paymentEndpoints: [method.rawValue: payload])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        var resolution = try boundResolution(publicKey: request.counterparty, method: method, payload: payload)
        let rejected = await service.privatePaymentResult(
            publicKey: request.counterparty,
            paymentRequest: request,
            resolution: resolution,
            validateEndpoints: { _, _ in [] }
        )
        guard case .notOpened = rejected else { return XCTFail("Wallet validation must reject the target") }
        let generic = await service.privatePaymentResult(
            publicKey: request.counterparty,
            paymentRequest: nil,
            resolution: resolution,
            validateEndpoints: { endpoints, _ in endpoints }
        )
        guard case .notOpened = generic else { return XCTFail("Contact payments require a list version") }
        resolution.payableEndpoints = []
        let missing = await service.privatePaymentResult(
            publicKey: request.counterparty,
            paymentRequest: request,
            resolution: resolution,
            validateEndpoints: { endpoints, _ in endpoints }
        )
        guard case .noEndpoint = missing else { return XCTFail("Missing bound endpoints must not fall back") }
    }

    func testUsedOnchainAddressIsPayableOnlyForBoundRecurringRequest() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let service = PrivatePaykitService()
        let address = "bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"
        let method = PublicPaykitService.MethodId.regtestOnchainP2wpkh
        let payload = try PublicPaykitService.serializePayload(value: address)
        let now = try XCTUnwrap(PaykitPaymentRequest.parseDate("2027-01-15T08:00:00Z"))
        let record = try paymentRequestRecord(
            counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg",
            state: .activeRecurring,
            recurrence: PaymentRequestRecurrence(
                every: 1, unit: "month", startsAt: "2027-01-01T08:00:00Z", anchor: "2027-01-01T08:00:00Z", endsAt: nil
            ),
            endpoints: [method.rawValue],
            paymentEndpoints: [method.rawValue: payload]
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let recurring = try XCTUnwrap(subscription.requests(through: now, acceptedAt: PaykitPreciseInstant(date: now)).first)
        let oneTime = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(
            counterparty: record.counterparty, endpoints: [method.rawValue], paymentEndpoints: [method.rawValue: payload]
        ), now: now))
        let cases: [(request: PaykitPaymentRequest?, version: UInt64?, opens: Bool)] = [
            (recurring, nil, true),
            (recurring, 7, false),
            (oneTime, nil, false),
            (oneTime, 7, false),
            (nil, 7, false),
        ]

        for testCase in cases {
            var resolution = try boundResolution(publicKey: record.counterparty, method: method, payload: payload)
            resolution.privatePaymentListVersion = testCase.version
            var usageChecks = 0
            let result = await service.privatePaymentResult(
                publicKey: record.counterparty,
                paymentRequest: testCase.request,
                resolution: resolution,
                validateEndpoints: { endpoints, allowUsedOnchainAddress in
                    XCTAssertEqual(allowUsedOnchainAddress, testCase.opens)
                    return await service.privatePayableEndpoints(
                        from: endpoints,
                        publicKey: record.counterparty,
                        allowUsedOnchainAddress: allowUsedOnchainAddress,
                        isAddressUsed: {
                            XCTAssertEqual($0, address)
                            usageChecks += 1
                            return true
                        }
                    )
                }
            )
            XCTAssertEqual(usageChecks, testCase.opens ? 0 : 1)
            if testCase.opens {
                guard case let .opened(target, context, _) = result else { return XCTFail("Expected the recurring fixed address") }
                XCTAssertEqual(target, address)
                XCTAssertNil(try XCTUnwrap(context).paymentListVersion)
            } else {
                guard case .notOpened = result else { return XCTFail("Used list and one-time addresses must remain unavailable") }
            }
        }
    }

    func testRequestEndpointCannotBypassExecutionClaimRejection() async throws {
        let method = PublicPaykitService.onchainMethodId(for: "bcrt1qinvoice")
        var record = try paymentRequestRecord(
            endpoints: [method.rawValue],
            paymentEndpoints: [method.rawValue: PublicPaykitService.serializePayload(value: "bcrt1qinvoice")]
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        record.executionClaimAppId = "other-app"
        await sdk.setRecords([record])
        var consumed = false

        do {
            try await manager.prepareForPayment(request) { consumed = true }
            XCTFail("Expected execution claim rejection")
        } catch {
            XCTAssertEqual(error as? PaymentRequestSdkMockError, .requestMissing)
        }

        XCTAssertFalse(consumed)
        XCTAssertFalse(manager.isApprovedForPayment(request))
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
    }

    func testReleasedRequestCanBeHandledWithoutTakingAnotherAppsClaim() throws {
        var record = try paymentRequestRecord()
        record.payerAppId = "other-app"
        for state in [Paykit.PaymentRequestLifecycleState.accepted, .activeRecurring] {
            record.state = state
            record.executionClaimAppId = nil
            XCTAssertTrue(PaykitSdkService.isBitkitPaymentRequest(record))
            record.executionClaimAppId = "other-app"
            XCTAssertFalse(PaykitSdkService.isBitkitPaymentRequest(record))
            record.executionClaimAppId = "bitkit"
            XCTAssertTrue(PaykitSdkService.isBitkitPaymentRequest(record))
        }
        record.executionClaimAppId = nil
        record.state = .rejected
        XCTAssertFalse(PaykitSdkService.isBitkitPaymentRequest(record))
        record.payerAppId = "bitkit"
        XCTAssertTrue(PaykitSdkService.isBitkitPaymentRequest(record))
    }

    private func boundResolution(
        publicKey: String,
        method: PublicPaykitService.MethodId,
        payload: String
    ) throws -> PrivateContactPaymentResolution {
        let payload = PaymentPayload(text: payload)
        return PrivateContactPaymentResolution(
            status: .payable,
            state: .available,
            privatePaymentListVersion: nil,
            payableEndpoints: [ResolvedPrivatePaymentEndpoint(
                counterparty: publicKey,
                appId: "bitkit",
                identifier: method.rawValue,
                payload: payload,
                target: PaymentTarget(payload: payload)
            )]
        )
    }

    func testPaymentRequestErrorsHaveUserFacingDescriptions() {
        let errors: [PaykitPaymentRequestError] = [
            .requestUnavailable,
            .requestExpired,
            .operationInProgress,
            .amountMismatch,
        ]

        for error in errors {
            XCTAssertNotNil(error.errorDescription)
        }
    }

    func testSubscriptionNotificationTargetRoundTripsExactBillingPeriod() throws {
        defer { PaykitSubscriptionNotificationTargetStore.clear() }
        PaykitSubscriptionNotificationTargetStore.clear()
        let counterparty = "pubky\(String(repeating: "y", count: 52))"
        let payerIdentity = "pubky\(String(repeating: "z", count: 52))"
        let userInfo: [AnyHashable: Any] = [
            "payer_identity": payerIdentity,
            "payment_request_id": "subscription-id",
            "counterparty": counterparty,
            "billing_period_starts_at": "2026-08-25T12:00:00Z",
        ]

        let target = try XCTUnwrap(PaykitSubscriptionNotificationTarget(userInfo: userInfo))
        PaykitSubscriptionNotificationTargetStore.save(target)

        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "week",
            startsAt: "2026-08-25T12:00:00Z",
            anchor: "2026-08-25T12:00:00Z",
            endsAt: nil
        )
        let record = try paymentRequestRecord(
            id: "subscription-id",
            counterparty: counterparty,
            state: .activeRecurring,
            recurrence: recurrence
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let acceptedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-24T12:00:00Z"))
        let through = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-08-26T12:00:00Z"))
        let request = try XCTUnwrap(
            subscription.requests(through: through, acceptedAt: PaykitPreciseInstant(date: acceptedAt)).first
        )

        XCTAssertEqual(PaykitSubscriptionNotificationTargetStore.load(), target)
        XCTAssertTrue(target.matches(identity: payerIdentity))
        XCTAssertTrue(target.matches(request))
        PaykitSubscriptionNotificationTargetStore.clear()
        XCTAssertNil(PaykitSubscriptionNotificationTargetStore.load())
    }

    func testSubscriptionNotificationIdentifiersAreScopedToPayerIdentity() throws {
        let startsAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-01T08:00:00Z"))
        let requestId = PaykitPaymentRequest.ID(
            paymentRequestId: "subscription",
            counterparty: "pubkypayee",
            billingPeriodStartsAt: startsAt
        )

        XCTAssertNotEqual(
            PaykitSubscriptionNotificationIdentifier.identifier(identity: "pubkypayer-a", requestId: requestId),
            PaykitSubscriptionNotificationIdentifier.identifier(identity: "pubkypayer-b", requestId: requestId)
        )
    }

    func testSubscriptionAcceptanceHistoryDistinguishesRejectedProposalFromCanceledSubscription() throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let rejectedProposal = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .rejected,
            recurrence: recurrence
        )))
        let canceledSubscription = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .canceled,
            recurrence: recurrence,
            acceptedEventId: "accepted-event"
        )))

        XCTAssertFalse(rejectedProposal.wasAccepted)
        XCTAssertTrue(canceledSubscription.wasAccepted)
    }

    func testCanceledSubscriptionDoesNotRetainNotificationFromStaleSynchronization() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "week",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .activeRecurring,
            recurrence: recurrence
        )))
        let center = PaykitSubscriptionNotificationCenterMock()
        let scheduler = PaykitSubscriptionNotificationScheduler(center: center)
        await center.pauseNextAdd()

        let synchronization = Task {
            await scheduler.synchronize(
                [subscription],
                acceptedAt: [subscription.id: PaykitPreciseInstant(date: now)],
                pendingRequestIds: [],
                payerIdentity: "pubky\(String(repeating: "z", count: 52))",
                notificationsEnabled: true,
                now: now
            )
        }
        try await waitUntil { await center.isAddPaused }
        await scheduler.cancel()
        await center.resumeAdd()
        await synchronization.value

        let pendingIdentifiers = await center.pendingIdentifiers
        XCTAssertTrue(pendingIdentifiers.isEmpty)
    }

    func testDisablingNotificationsRemovesPendingSubscriptionPeriodNotification() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "week",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .activeRecurring,
            recurrence: recurrence
        )))
        let request = try XCTUnwrap(subscription.paymentDueOnAcceptance(at: now))
        let payerIdentity = "pubky\(String(repeating: "z", count: 52))"
        let identifier = try XCTUnwrap(
            PaykitSubscriptionNotificationIdentifier.identifier(identity: payerIdentity, requestId: request.id)
        )
        let center = PaykitSubscriptionNotificationCenterMock()
        try await center.add(UNNotificationRequest(
            identifier: identifier,
            content: UNMutableNotificationContent(),
            trigger: nil
        ))
        let scheduler = PaykitSubscriptionNotificationScheduler(center: center)

        await scheduler.synchronize(
            [subscription],
            acceptedAt: [subscription.id: PaykitPreciseInstant(date: now)],
            pendingRequestIds: [request.id],
            payerIdentity: payerIdentity,
            notificationsEnabled: false,
            now: now
        )

        let pendingIdentifiers = await center.pendingIdentifiers
        XCTAssertTrue(pendingIdentifiers.isEmpty)
    }

    func testClockOffsetReschedulesPendingSubscriptionNotification() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:30Z"))
        let subscription = try weeklySubscription()
        let payerIdentity = "pubky\(String(repeating: "z", count: 52))"
        let acceptedAt = [subscription.id: PaykitPreciseInstant(date: now)]
        let nextPeriod = try XCTUnwrap(subscription.recurrence.upcomingPeriods(after: now, limit: 1).first)
        let identifier = PaykitSubscriptionNotificationIdentifier.identifier(
            identity: payerIdentity,
            subscription: subscription,
            period: nextPeriod
        )
        let center = PaykitSubscriptionNotificationCenterMock()
        let scheduler = PaykitSubscriptionNotificationScheduler(center: center)

        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: [],
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: now
        )
        var triggers = await center.calendarTriggers()
        XCTAssertEqual(triggers[identifier]?.day, 22)

        let offset: TimeInterval = 3 * 24 * 60 * 60
        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: [],
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: now.addingTimeInterval(offset),
            clockOffset: offset
        )
        triggers = await center.calendarTriggers()
        XCTAssertEqual(triggers[identifier]?.day, 19)
        XCTAssertEqual(triggers[identifier]?.hour, 8)
    }

    func testClockOffsetNotifiesPeriodThatBecomesDueFromTheJump() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:30Z"))
        let subscription = try weeklySubscription()
        let payerIdentity = "pubky\(String(repeating: "z", count: 52))"
        let acceptedAt = [subscription.id: PaykitPreciseInstant(date: now)]
        let center = PaykitSubscriptionNotificationCenterMock()
        let scheduler = PaykitSubscriptionNotificationScheduler(center: center)
        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: [],
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: now
        )

        let offset: TimeInterval = 10 * 24 * 60 * 60
        let shiftedNow = now.addingTimeInterval(offset)
        let dueRequests = try subscription.requests(through: shiftedNow, acceptedAt: XCTUnwrap(acceptedAt[subscription.id]))
        let jumpedRequest = try XCTUnwrap(dueRequests.first { $0.billingPeriod?.sdkValue.startsAt == "2027-01-22T08:00:00Z" })
        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: Set(dueRequests.map(\.id)),
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: shiftedNow,
            clockOffset: offset
        )

        let identifier = try XCTUnwrap(
            PaykitSubscriptionNotificationIdentifier.identifier(identity: payerIdentity, requestId: jumpedRequest.id)
        )
        let triggers = await center.calendarTriggers()
        let jumped = try XCTUnwrap(triggers[identifier])
        XCTAssertEqual(jumped.day, 15)
        XCTAssertEqual(jumped.second, 32)
    }

    func testClockOffsetNotifiesOnePeriodPerSubscriptionAndStaysWithinTheNotificationCap() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:30Z"))
        let subscription = try weeklySubscription(unit: "day")
        let payerIdentity = "pubky\(String(repeating: "z", count: 52))"
        let acceptedAt = [subscription.id: PaykitPreciseInstant(date: now)]
        let center = PaykitSubscriptionNotificationCenterMock()
        let scheduler = PaykitSubscriptionNotificationScheduler(center: center)
        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: [],
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: now
        )

        let offset: TimeInterval = 365 * 24 * 60 * 60
        let shiftedNow = now.addingTimeInterval(offset)
        let dueRequests = try subscription.requests(through: shiftedNow, acceptedAt: XCTUnwrap(acceptedAt[subscription.id]))
        XCTAssertGreaterThan(dueRequests.count, 300)
        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: Set(dueRequests.map(\.id)),
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: shiftedNow,
            clockOffset: offset
        )

        let triggers = await center.calendarTriggers()
        XCTAssertEqual(triggers.values.filter { $0.day == 15 && $0.second == 32 }.count, 1)
        XCTAssertLessThanOrEqual(triggers.count, 32)
    }

    func testClockOffsetCatchUpAlertsServeEverySubscriptionBeforeTheCap() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:30Z"))
        let busy = try weeklySubscription(id: "busy", unit: "day")
        let quiet = try weeklySubscription(id: "quiet", endsAt: "2027-01-29T08:00:00Z")
        let subscriptions = [busy, quiet]
        let payerIdentity = "pubky\(String(repeating: "z", count: 52))"
        let acceptedAt = Dictionary(uniqueKeysWithValues: subscriptions.map { ($0.id, PaykitPreciseInstant(date: now)) })
        let center = PaykitSubscriptionNotificationCenterMock()
        let scheduler = PaykitSubscriptionNotificationScheduler(center: center)
        await scheduler.synchronize(
            subscriptions,
            acceptedAt: acceptedAt,
            pendingRequestIds: [],
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: now
        )

        let offset: TimeInterval = 60 * 24 * 60 * 60
        let shiftedNow = now.addingTimeInterval(offset)
        let dueIds = Set(subscriptions.flatMap { $0.requests(through: shiftedNow, acceptedAt: acceptedAt[$0.id]!).map(\.id) })
        await scheduler.synchronize(
            subscriptions,
            acceptedAt: acceptedAt,
            pendingRequestIds: dueIds,
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: shiftedNow,
            clockOffset: offset
        )

        let catchUpIdentifiers = await center.calendarTriggers().filter { $0.value.day == 15 && $0.value.second == 32 }.keys
        XCTAssertEqual(catchUpIdentifiers.count, 2)
        XCTAssertTrue(catchUpIdentifiers.contains { $0.contains("|busy|") })
        XCTAssertTrue(catchUpIdentifiers.contains { $0.contains("|quiet|") })
    }

    func testClockOffsetNotifiesPeriodDueAfterTheJumpCrossesTheSubscriptionEnd() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:30Z"))
        let subscription = try weeklySubscription(endsAt: "2027-01-29T08:00:00Z")
        let payerIdentity = "pubky\(String(repeating: "z", count: 52))"
        let acceptedAt = [subscription.id: PaykitPreciseInstant(date: now)]
        let center = PaykitSubscriptionNotificationCenterMock()
        let scheduler = PaykitSubscriptionNotificationScheduler(center: center)
        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: [],
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: now
        )

        let offset: TimeInterval = 20 * 24 * 60 * 60
        let shiftedNow = now.addingTimeInterval(offset)
        let dueRequests = try subscription.requests(through: shiftedNow, acceptedAt: XCTUnwrap(acceptedAt[subscription.id]))
        XCTAssertFalse(subscription.isActive(at: shiftedNow))
        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: Set(dueRequests.map(\.id)),
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: shiftedNow,
            clockOffset: offset
        )

        let triggers = await center.calendarTriggers()
        XCTAssertEqual(triggers.values.filter { $0.day == 15 && $0.second == 32 }.count, 1)
    }

    func testSupersededSynchronizationDoesNotConsumeTheClockJump() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:30Z"))
        let subscription = try weeklySubscription()
        let payerIdentity = "pubky\(String(repeating: "z", count: 52))"
        let acceptedAt = [subscription.id: PaykitPreciseInstant(date: now)]
        let center = PaykitSubscriptionNotificationCenterMock()
        let scheduler = PaykitSubscriptionNotificationScheduler(center: center)
        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: [],
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: now
        )

        let offset: TimeInterval = 10 * 24 * 60 * 60
        let shiftedNow = now.addingTimeInterval(offset)
        let dueIds = try Set(subscription.requests(through: shiftedNow, acceptedAt: XCTUnwrap(acceptedAt[subscription.id])).map(\.id))
        await center.pauseNextPendingRequests()
        let first = Task {
            await scheduler.synchronize(
                [subscription],
                acceptedAt: acceptedAt,
                pendingRequestIds: dueIds,
                payerIdentity: payerIdentity,
                notificationsEnabled: true,
                now: shiftedNow,
                clockOffset: offset
            )
        }
        try await waitUntil { await center.isPendingRequestsPaused }
        await scheduler.synchronize(
            [subscription],
            acceptedAt: acceptedAt,
            pendingRequestIds: dueIds,
            payerIdentity: payerIdentity,
            notificationsEnabled: true,
            now: shiftedNow,
            clockOffset: offset
        )
        await center.resumePendingRequests()
        await first.value

        let triggers = await center.calendarTriggers()
        XCTAssertEqual(triggers.values.filter { $0.day == 15 && $0.second == 32 }.count, 1)
    }

    func testHardwareResolutionDoesNotReapplyOriginalContact() {
        let app = AppViewModel()
        let resolution = PaykitOnchainPaymentResolution(
            identity: "payer", requestId: .init(paymentRequestId: "original", counterparty: "original-peer"),
            transactionId: "original-tx", walletId: "trezor:wallet"
        )
        app.addPendingContactPaymentContext("original-tx", context: ContactPaymentContext(publicKey: "original-peer"))
        app.addPendingContactPaymentContext("other-tx", context: ContactPaymentContext(publicKey: "new-peer"))
        app.prepareResolvedOnchainContactContext(resolution, isHardware: true)
        XCTAssertNil(app.contactPaymentContext(forPendingPaymentHash: "original-tx"))
        XCTAssertEqual(app.contactPaymentContext(forPendingPaymentHash: "other-tx")?.publicKey, "new-peer")
        app.prepareResolvedOnchainContactContext(resolution, isHardware: false)
        XCTAssertEqual(app.contactPaymentContext(forPendingPaymentHash: "original-tx")?.publicKey, "original-peer")
    }

    func testContactPaymentContextClaimIsExclusiveAndIdentityBased() {
        let app = AppViewModel()
        let first = ContactPaymentContext(publicKey: "pubkycontact")
        let second = ContactPaymentContext(publicKey: "pubkycontact")

        XCTAssertTrue(app.claimContactPaymentContext(first))
        XCTAssertTrue(app.ownsContactPaymentContext(first))
        XCTAssertFalse(app.ownsContactPaymentContext(second))
        XCTAssertFalse(app.claimContactPaymentContext(second))

        app.resetSendState(preservingContactPaymentContext: true)
        XCTAssertTrue(app.ownsContactPaymentContext(first))
        app.resetSendState()
        XCTAssertFalse(app.ownsContactPaymentContext(first))
        XCTAssertTrue(app.claimContactPaymentContext(second))
    }

    private func contactSelectionApp(decodeInvoice: @escaping (String) async throws -> BitkitCore.Scanner) -> AppViewModel {
        AppViewModel(
            sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: { ScanPaymentState(spendableOnchainBalanceSats: 100_000,
                                          totalLightningBalanceSats: 0) },
                canSendLightning: { _ in false },
                decodeInvoice: decodeInvoice
            )
        )
    }

    func testReturningToContactPickerReleasesOnlyTheAbandonedSelection() async throws {
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let app = contactSelectionApp { _ in
            .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
        }
        let presentationID = UUID()

        for publicKey in ["pubkycontact", "pubkycontact", "pubkyother"] {
            let context = ContactPaymentContext(publicKey: publicKey)
            XCTAssertTrue(app.claimContactPaymentContext(context))
            try await app.handleScannedData("bitcoin:\(address)", claimedContactPaymentContext: context, sendPresentationID: presentationID)
            XCTAssertNotNil(app.scannedOnchainInvoice)
            XCTAssertFalse(app.claimContactPaymentContext(ContactPaymentContext(publicKey: "pubkyother")))

            // Another send, or a context that replaced the selection, is not released.
            XCTAssertFalse(app.releaseAbandonedContactSelection(contextID: UUID(), ownerID: presentationID))
            XCTAssertFalse(app.releaseAbandonedContactSelection(contextID: context.id, ownerID: UUID()))
            XCTAssertFalse(app.releaseAbandonedContactSelection(contextID: context.id, ownerID: nil))
            XCTAssertTrue(app.ownsContactPaymentContext(context))
            XCTAssertNotNil(app.scannedOnchainInvoice)

            let generation = app.sendStateGeneration
            XCTAssertTrue(app.releaseAbandonedContactSelection(contextID: context.id, ownerID: presentationID))
            XCTAssertNil(app.contactPaymentContext)
            XCTAssertNil(app.scannedOnchainInvoice)
            XCTAssertFalse(app.hasSendPaymentTarget)
            XCTAssertNotEqual(app.sendStateGeneration, generation)
            XCTAssertEqual(app.sendStateOwnerID, presentationID)
            XCTAssertFalse(app.releaseAbandonedContactSelection(contextID: context.id, ownerID: presentationID))
        }
    }

    func testReturningToContactPickerKeepsScanInFlight() async throws {
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let (decodeStarted, decodeStartedContinuation) = AsyncStream.makeStream(of: Void.self)
        let (decodeResult, decodeResultContinuation) = AsyncStream.makeStream(of: Void.self)
        let app = contactSelectionApp { _ in
            decodeStartedContinuation.yield()
            for await _ in decodeResult {
                break
            }
            return .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
        }
        let presentationID = UUID()
        app.resetSendState(ownerID: presentationID)

        let context = ContactPaymentContext(publicKey: "pubkycontact")
        XCTAssertTrue(app.claimContactPaymentContext(context))
        let scan = Task { @MainActor in
            try await app.handleScannedData("bitcoin:\(address)", claimedContactPaymentContext: context, sendPresentationID: presentationID)
        }
        for await _ in decodeStarted {
            break
        }
        XCTAssertTrue(app.isHandlingScannedData)
        XCTAssertFalse(app.releaseAbandonedContactSelection(contextID: context.id, ownerID: presentationID))
        XCTAssertTrue(app.ownsContactPaymentContext(context))
        // A second selection cannot start while the first is still resolving.
        XCTAssertFalse(app.claimContactPaymentContext(ContactPaymentContext(publicKey: "pubkyother")))
        decodeResultContinuation.yield()
        try await scan.value
        XCTAssertTrue(app.ownsContactPaymentContext(context))
        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertTrue(app.releaseAbandonedContactSelection(contextID: context.id, ownerID: presentationID))
    }

    func testReturningToContactPickerKeepsPaymentRequest() async throws {
        let app = contactSelectionApp { _ in throw CancellationError() }
        let presentationID = UUID()
        app.resetSendState(ownerID: presentationID)

        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)
        let requestContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        XCTAssertTrue(app.claimContactPaymentContext(requestContext))
        XCTAssertFalse(app.releaseAbandonedContactSelection(contextID: requestContext.id, ownerID: presentationID))
        XCTAssertTrue(app.ownsContactPaymentContext(requestContext))
    }

    func testFailedContactResolutionLetsTheNextPickClaim() async throws {
        struct DecodeFailure: Error {}
        let app = contactSelectionApp { _ in throw DecodeFailure() }
        let presentationID = UUID()
        app.resetSendState(ownerID: presentationID)

        let failed = ContactPaymentContext(publicKey: "pubkycontact")
        XCTAssertTrue(app.claimContactPaymentContext(failed))
        do {
            try await app.handleScannedData("bitcoin:invalid", claimedContactPaymentContext: failed, sendPresentationID: presentationID)
            XCTFail("Expected the decode to fail")
        } catch {}
        XCTAssertFalse(app.isHandlingScannedData)
        XCTAssertFalse(app.hasSendPaymentTarget)

        // A failed decode leaves the claim in place; the release before the next pick drops it.
        XCTAssertTrue(app.ownsContactPaymentContext(failed))
        XCTAssertFalse(app.claimContactPaymentContext(ContactPaymentContext(publicKey: "pubkyother")))
        let flow = SendPresentationState(initialRoute: .options)
        flow.navigationPath = [.contact]
        flow.contactSelectionContextID = failed.id
        XCTAssertTrue(flow.releaseContactSelection(app: app, presentationID: presentationID, canRelease: true))
        XCTAssertNil(flow.contactSelectionContextID)
        XCTAssertTrue(app.claimContactPaymentContext(ContactPaymentContext(publicKey: "pubkyother")))
    }

    func testCancelledContactResolutionLetsTheNextPickClaim() async throws {
        let (decodeStarted, decodeStartedContinuation) = AsyncStream.makeStream(of: Void.self)
        let app = contactSelectionApp { _ in
            decodeStartedContinuation.yield()
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        let presentationID = UUID()
        app.resetSendState(ownerID: presentationID)

        let cancelled = ContactPaymentContext(publicKey: "pubkycontact")
        XCTAssertTrue(app.claimContactPaymentContext(cancelled))
        let scan = Task { @MainActor in
            try await app.handleScannedData("bitcoin:any", claimedContactPaymentContext: cancelled, sendPresentationID: presentationID)
        }
        for await _ in decodeStarted {
            break
        }
        XCTAssertFalse(app.releaseAbandonedContactSelection(contextID: cancelled.id, ownerID: presentationID))
        scan.cancel()
        do {
            try await scan.value
            XCTFail("Expected the scan to be cancelled")
        } catch {}
        XCTAssertFalse(app.isHandlingScannedData)
        XCTAssertFalse(app.hasSendPaymentTarget)

        XCTAssertTrue(app.ownsContactPaymentContext(cancelled))
        let flow = SendPresentationState(initialRoute: .options)
        flow.navigationPath = [.contact]
        flow.contactSelectionContextID = cancelled.id
        XCTAssertTrue(flow.releaseContactSelection(app: app, presentationID: presentationID, canRelease: true))
        XCTAssertTrue(app.claimContactPaymentContext(ContactPaymentContext(publicKey: "pubkyother")))
    }

    func testContactPickerVisitEndsWhenThePickerLeavesTheTop() {
        XCTAssertTrue(SendSheet.didLeaveContactPicker(root: .options, oldPath: [.contact], newPath: []))
        XCTAssertTrue(SendSheet.didLeaveContactPicker(root: .options, oldPath: [.contact], newPath: [.contact, .amount]))
        XCTAssertTrue(SendSheet.didLeaveContactPicker(root: .options, oldPath: [.contact], newPath: [.amount]))
        XCTAssertFalse(SendSheet.didLeaveContactPicker(root: .options, oldPath: [], newPath: [.contact]))
        XCTAssertFalse(SendSheet.didLeaveContactPicker(root: .options, oldPath: [.contact, .amount], newPath: [.contact]))
        XCTAssertFalse(SendSheet.didLeaveContactPicker(root: .options, oldPath: [.contact, .amount], newPath: []))
    }

    func testLateContactPickFromAnEarlierPickerVisitDoesNotMatch() {
        let flow = SendPresentationState(initialRoute: .options)
        func navigate(to path: [SendRoute]) -> Bool {
            let old = flow.navigationPath
            flow.navigationPath = path
            return flow.noteContactPickerNavigation(oldPath: old, newPath: path)
        }
        XCTAssertNil(flow.currentContactPickerVisit)
        XCTAssertFalse(navigate(to: [.contact]))
        let picked = flow.currentContactPickerVisit
        XCTAssertNotNil(picked)

        // Back to options while the contact resolves, then Contact again: the picker is on top, the earlier pick is stale.
        XCTAssertFalse(navigate(to: []))
        XCTAssertNil(flow.currentContactPickerVisit)
        XCTAssertFalse(navigate(to: [.contact]))
        XCTAssertNotNil(flow.currentContactPickerVisit)
        XCTAssertNotEqual(flow.currentContactPickerVisit, picked)

        // A pick that opened Amount ends its visit too; popping back is reported so the selection is released.
        let second = flow.currentContactPickerVisit
        XCTAssertFalse(navigate(to: [.contact, .amount]))
        XCTAssertNil(flow.currentContactPickerVisit)
        XCTAssertTrue(navigate(to: [.contact]))
        XCTAssertNotEqual(flow.currentContactPickerVisit, second)
    }

    func testSendFlowReleasesTheRecordedContactSelection() async throws {
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let app = contactSelectionApp { _ in
            .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
        }
        let presentationID = UUID()
        let flow = SendPresentationState(initialRoute: .options)
        flow.navigationPath = [.contact]
        XCTAssertFalse(flow.releaseContactSelection(app: app, presentationID: presentationID, canRelease: true))

        let context = ContactPaymentContext(publicKey: "pubkycontact")
        XCTAssertTrue(app.claimContactPaymentContext(context))
        flow.contactSelectionContextID = context.id
        try await app.handleScannedData("bitcoin:\(address)", claimedContactPaymentContext: context, sendPresentationID: presentationID)
        flow.isAmountReviewRequired = true
        flow.hasValidatedAfterSync = true
        flow.syncTimedOut = true
        let reload = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        flow.feeRateReloadTask = reload

        // A refused release keeps everything, including the recorded context, so it is tried again before the next pick.
        XCTAssertFalse(flow.releaseContactSelection(app: app, presentationID: presentationID, canRelease: false))
        XCTAssertFalse(flow.releaseContactSelection(app: app, presentationID: UUID(), canRelease: true))
        XCTAssertEqual(flow.contactSelectionContextID, context.id)
        XCTAssertTrue(app.ownsContactPaymentContext(context))
        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertTrue(flow.isAmountReviewRequired)
        XCTAssertFalse(reload.isCancelled)

        XCTAssertTrue(flow.releaseContactSelection(app: app, presentationID: presentationID, canRelease: true))
        XCTAssertNil(flow.contactSelectionContextID)
        XCTAssertNil(app.contactPaymentContext)
        XCTAssertNil(app.scannedOnchainInvoice)
        XCTAssertEqual(flow.ownedSendStateGeneration, app.sendStateGeneration)
        XCTAssertFalse(flow.isAmountReviewRequired)
        XCTAssertFalse(flow.hasValidatedAfterSync)
        XCTAssertFalse(flow.syncTimedOut)
        XCTAssertTrue(reload.isCancelled)
        XCTAssertNil(flow.feeRateReloadTask)
        XCTAssertFalse(flow.releaseContactSelection(app: app, presentationID: presentationID, canRelease: true))
    }

    func testSendFlowForgetsAReplacedContactSelectionWithoutTouchingIt() {
        let app = contactSelectionApp { _ in throw CancellationError() }
        let presentationID = UUID()
        app.resetSendState(ownerID: presentationID)
        let flow = SendPresentationState(initialRoute: .options)

        // Another context replaced the selection: nothing is released or reset.
        let replacement = ContactPaymentContext(publicKey: "pubkyother")
        XCTAssertTrue(app.claimContactPaymentContext(replacement))
        flow.contactSelectionContextID = UUID()
        flow.isAmountReviewRequired = true
        XCTAssertFalse(flow.releaseContactSelection(app: app, presentationID: presentationID, canRelease: true))
        XCTAssertNil(flow.contactSelectionContextID)
        XCTAssertTrue(app.ownsContactPaymentContext(replacement))
        XCTAssertTrue(flow.isAmountReviewRequired)

        // The context is already gone: this send's leftovers are cleared, another send's are not.
        app.resetSendState(ownerID: presentationID)
        flow.contactSelectionContextID = UUID()
        XCTAssertTrue(flow.releaseContactSelection(app: app, presentationID: presentationID, canRelease: true))
        XCTAssertFalse(flow.isAmountReviewRequired)
        flow.contactSelectionContextID = UUID()
        flow.isAmountReviewRequired = true
        XCTAssertFalse(flow.releaseContactSelection(app: app, presentationID: UUID(), canRelease: true))
        XCTAssertNil(flow.contactSelectionContextID)
        XCTAssertTrue(flow.isAmountReviewRequired)
    }

    func testReloadedFeeRateIsAppliedOnlyWhileTheSendStillWaitsForIt() {
        func canApply(owns: Bool = true, speed: TransactionSpeed = .normal, rate: UInt32? = nil, submitting: Bool = false) -> Bool {
            SendSheet.canApplyReloadedFeeRate(
                ownsSend: owns, selectedSpeed: speed, defaultSpeed: .normal, feeRate: rate, isSubmittingPayment: submitting
            )
        }
        XCTAssertTrue(canApply())
        XCTAssertFalse(canApply(owns: false))
        // A speed picked on Confirm since the reload started keeps its own rate.
        XCTAssertFalse(canApply(speed: .fast))
        XCTAssertFalse(canApply(speed: .custom(satsPerVByte: 9)))
        XCTAssertFalse(canApply(rate: 4))
        XCTAssertFalse(canApply(submitting: true))
    }

    func testContactSelectionIsNotReleasedDuringOrAfterAPayment() {
        func canRelease(current: Bool = true, finished: Bool = false, submitting: Bool = false, active: Bool = false) -> Bool {
            SendSheet.canReleaseContactSelection(
                isCurrentPresentation: current, didFinish: finished, isSubmittingPayment: submitting, isPaymentActive: active
            )
        }
        XCTAssertTrue(canRelease())
        XCTAssertFalse(canRelease(current: false))
        XCTAssertFalse(canRelease(finished: true))
        XCTAssertFalse(canRelease(submitting: true))
        XCTAssertFalse(canRelease(active: true))
    }

    func testFeeRateSurvivesContactReleaseOnlyForTheDefaultSpeed() {
        func keeps(_ selected: TransactionSpeed, rate: UInt32? = 2, failed: Bool = false) -> Bool {
            SendSheet.keepsFeeRateAfterContactRelease(
                selectedSpeed: selected, defaultSpeed: .normal, feeRate: rate, feeRateLoadFailed: failed
            )
        }
        XCTAssertTrue(keeps(.normal))
        // Without a kept rate the sheet reloads it, so Confirm is not left waiting.
        XCTAssertFalse(keeps(.normal, rate: nil))
        XCTAssertFalse(keeps(.normal, failed: true))
        XCTAssertFalse(keeps(.fast))
        XCTAssertFalse(keeps(.custom(satsPerVByte: 9)))
    }

    func testContactPickerReturnIsDetectedOnlyWhenPoppingBackToIt() {
        XCTAssertTrue(SendSheet.didReturnToContactPicker(root: .options, oldPath: [.contact, .amount], newPath: [.contact]))
        XCTAssertTrue(SendSheet.didReturnToContactPicker(root: .options, oldPath: [.contact, .amount, .confirm], newPath: [.contact]))
        XCTAssertTrue(SendSheet.didReturnToContactPicker(root: .contact, oldPath: [.amount], newPath: []))
        XCTAssertFalse(SendSheet.didReturnToContactPicker(root: .options, oldPath: [], newPath: [.contact]))
        XCTAssertFalse(SendSheet.didReturnToContactPicker(root: .options, oldPath: [.contact], newPath: [.contact, .amount]))
        XCTAssertFalse(SendSheet.didReturnToContactPicker(root: .options, oldPath: [.contact, .amount], newPath: []))
        XCTAssertFalse(SendSheet.didReturnToContactPicker(root: .options, oldPath: [.manual, .amount], newPath: [.contact]))
        XCTAssertFalse(SendSheet.didReturnToContactPicker(root: .options, oldPath: [.contact, .amount, .confirm], newPath: [.contact, .amount]))
    }

    func testBlockingPeerHidesRequestsFromAnEarlierSnapshot() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let record = try paymentRequestRecord(
            counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy",
            expiresAt: timestamp(now.addingTimeInterval(60))
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refresh()
        XCTAssertEqual(manager.pendingRequests.count, 1)
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: record.counterparty, state: .blocked)],
            requestCapabilitiesByPublicKey: [:]
        )
        await manager.refresh()
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        await sdk.setRecords([])
        await manager.refresh()
        XCTAssertTrue(manager.historyRequests.isEmpty)
    }

    func testBlockedPeerHidesACanceledSubscriptionStillPaidThrough() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let period = BillingPeriod(startsAt: "2027-01-01T08:00:00Z", endsAt: "2027-02-01T08:00:00Z")
        let record = try paymentRequestRecord(
            counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy",
            state: .canceled,
            recurrence: PaymentRequestRecurrence(
                every: 1,
                unit: "month",
                startsAt: period.startsAt,
                anchor: period.startsAt,
                endsAt: nil
            ),
            paymentProofs: [paymentProofRecord(
                endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                kind: .lightning,
                billingPeriod: period
            )]
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refresh()
        let subscription = try XCTUnwrap(manager.subscriptions.first)
        XCTAssertTrue(subscription.runsUntilPaidThrough(at: now))

        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: record.counterparty, state: .blocked)],
            requestCapabilitiesByPublicKey: [:]
        )
        await manager.refresh()
        XCTAssertTrue(manager.subscriptions.isEmpty)
        let sections = subscriptionSections(subscriptions: manager.subscriptions, now: now)
        XCTAssertTrue(sections.active.isEmpty && sections.created.isEmpty && sections.expired.isEmpty)
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: manager.subscriptions, now: now).first?.atomic, 0)
    }

    func testBlockingAnAlreadyPresentedAcceptedRequestPreventsPayment() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let record = try paymentRequestRecord(
            counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy",
            state: .accepted
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now), acceptedRecords: [record])
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: record.counterparty, state: .blocked)],
            requestCapabilitiesByPublicKey: [:]
        )
        var consumed = false
        do {
            try await manager.prepareForPayment(request) { consumed = true }
            XCTFail("Expected the deleted contact's request to be unavailable")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        XCTAssertFalse(consumed)
        XCTAssertFalse(manager.isApprovedForPayment(request))
    }

    @MainActor
    func testFeeRefusalOnConfirmConsumesThePaymentListAgainBeforeTheReapprovedSend() async throws {
        for swipesAgain in [true, false] {
            let record = try paymentRequestRecord(counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy")
            let sdk = PaymentRequestSdkMock(records: [record])
            let manager = paymentRequestManager(sdk: sdk)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            let app = AppViewModel()
            let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request, endpoints: [])
            app.contactPaymentContext = context
            let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
            let sender = PreparedAttemptNodeMock()
            sender.amount = 1000
            sender.miningFee = 212
            sender.result = .accepted(txid: sender.txid)
            var isListConsumed = false
            var consumptions = 0
            let consume = {
                XCTAssertFalse(isListConsumed)
                isListConsumed = true
                consumptions += 1
            }
            func swipe(reviewedFee: UInt64, reapproved: String?) async throws -> OnchainSendOutcome {
                let current = try XCTUnwrap(app.contactPaymentContext?.incomingPaymentRequest)
                try await manager.prepareForPayment(current, consumePrivatePaymentList: consume)
                return try await attempts.send(
                    using: sender, address: "bcrt1qexample", amountSats: 1000, satsPerVbyte: 1, utxosToSpend: nil,
                    isMaxAmount: false, requestId: current.id, paymentIdentity: "payer",
                    reviewedMiningFeeSats: reviewedFee, reapprovedCandidateTxid: reapproved,
                    beforeBroadcastAttempt: {
                        XCTAssertTrue(isListConsumed, "The payment list must be consumed before the transaction is sent")
                        XCTAssertEqual(sender.broadcasts, 0)
                    },
                    onPreDispatchFailure: { _ in }
                )
            }

            var candidateTxid: String?
            do {
                _ = try await swipe(reviewedFee: 203, reapproved: nil)
                XCTFail("A 212 sat transaction went out under a 203 sat approval")
            } catch let OnchainSendAttemptError.preDispatch(error) {
                candidateTxid = (error as? OnchainSendFeeIncreased)?.candidateTxid
            }
            XCTAssertEqual(consumptions, 1)
            // The refusal is a definite pre-broadcast failure, which releases the list.
            isListConsumed = false
            try await sdk.setRecords([paymentRequestRecord(counterparty: record.counterparty, state: .accepted)])
            let isCurrent = await SendConfirmationView.restoreRequestForAnotherSwipe(context, app: app, manager: manager) { true }
            XCTAssertTrue(isCurrent)
            XCTAssertEqual(app.contactPaymentContext?.id, context.id)

            guard swipesAgain else {
                XCTAssertFalse(isListConsumed, "A cancelled review must leave the list released")
                XCTAssertEqual(sender.broadcasts, 0)
                continue
            }
            let result = try await swipe(reviewedFee: 212, reapproved: XCTUnwrap(candidateTxid))
            XCTAssertEqual(result, .accepted(txid: sender.txid))
            XCTAssertEqual(consumptions, 2, "The second swipe must consume the released list again, once")
            XCTAssertTrue(isListConsumed)
            XCTAssertEqual(sender.preparations, 1)
            XCTAssertEqual(sender.broadcasts, 1)
            let accepted = await sdk.snapshot().acceptedRequests
            XCTAssertEqual(accepted.count, 1, "The request must not be accepted a second time")
        }
    }

    @MainActor
    func testFeeRefusalIsDroppedWhenAnotherSendStartsWhileItsRequestIsRestored() async throws {
        let record = try paymentRequestRecord(counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy")
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let app = AppViewModel()
        let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request, endpoints: [])
        app.contactPaymentContext = context
        try await manager.prepareForPayment(request)
        try await sdk.setRecords([paymentRequestRecord(counterparty: record.counterparty, state: .accepted)])
        await sdk.pauseNextPaymentRequestList()

        var ownsFlow = true
        let restore = Task { @MainActor in
            await SendConfirmationView.restoreRequestForAnotherSwipe(context, app: app, manager: manager) { ownsFlow }
        }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }
        // The sheet is replaced by another payment while the refused one waits on the SDK.
        let replacement = ContactPaymentContext(publicKey: "pubkyother")
        app.contactPaymentContext = replacement
        ownsFlow = false
        await sdk.resumePaymentRequestList()

        let isCurrent = await restore.value
        XCTAssertFalse(isCurrent, "A refusal must not write its fee and amount into another payment")
        XCTAssertEqual(app.contactPaymentContext?.id, replacement.id, "The restored request must not replace the new payment's context")
        XCTAssertFalse(manager.isApprovedForPayment(request))
    }

    func testApprovedPaymentRechecksBlockingInEachSoftwareSendRouteWithoutRepeatingAcceptance() async throws {
        let record = try paymentRequestRecord(counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy")
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        var consumedCount = 0
        try await manager.prepareForPayment(request) { consumedCount += 1 }
        try await manager.prepareForPayment(request) { consumedCount += 1 }
        XCTAssertEqual(consumedCount, 1)
        let accepted = await sdk.snapshot().acceptedRequests
        XCTAssertEqual(accepted.count, 1)
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: record.counterparty, state: .blocked)],
            requestCapabilitiesByPublicKey: [:]
        )
        var lightningSendCalls = 0
        var lnurlSendCalls = 0
        var onchainPreparationCalls = 0
        var onchainAuthorizationCalls = 0
        var onchainSendCalls = 0
        var authorizationFailureCalls = 0
        do {
            try await SendConfirmationView.sendLightningPayment(
                invoiceAmountSats: 1000,
                reviewedAmountSats: 1000,
                request: request,
                authorize: { try await manager.ensurePaymentAllowed($0) },
                onAuthorizationFailure: { _ in authorizationFailureCalls += 1 }
            ) { _ in
                lightningSendCalls += 1
            }
            XCTFail("Expected the Lightning send to be rejected")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        do {
            try await LnurlPayConfirm.sendLightningPayment(
                request: request,
                authorize: { try await manager.ensurePaymentAllowed($0) },
                onAuthorizationFailure: { _ in authorizationFailureCalls += 1 }
            ) { _ in
                lnurlSendCalls += 1
            }
            XCTFail("Expected the LNURL send to be rejected")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        do {
            try await SendConfirmationView.sendOnchainPayment(
                request: request,
                prepareBroadcast: { _ in onchainPreparationCalls += 1 },
                authorize: { try await manager.ensurePaymentAllowed($0) },
                onAuthorizationFailure: { _ in authorizationFailureCalls += 1 },
                onAuthorized: { _ in onchainAuthorizationCalls += 1 },
                send: { beforeBroadcastAttempt in
                    try await beforeBroadcastAttempt()
                    onchainSendCalls += 1
                }
            )
            XCTFail("Expected the on-chain send to be rejected")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        XCTAssertEqual(consumedCount, 1)
        XCTAssertEqual(lightningSendCalls, 0)
        XCTAssertEqual(lnurlSendCalls, 0)
        XCTAssertEqual(onchainPreparationCalls, 1)
        XCTAssertEqual(onchainAuthorizationCalls, 0)
        XCTAssertEqual(onchainSendCalls, 0)
        XCTAssertEqual(authorizationFailureCalls, 3)
        XCTAssertFalse(manager.isApprovedForPayment(request))
    }

    func testLightningSendRechecksAuthorizationBeforeSubmissionAfterItsAwaits() async throws {
        for route in ["lightning", "lnurl"] {
            let record = try paymentRequestRecord(counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy")
            let sdk = PaymentRequestSdkMock(records: [record])
            let manager = paymentRequestManager(sdk: sdk)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            try await manager.prepareForPayment(request)
            var sent = false
            var authorizationFailureCalls = 0
            let authorize: (PaykitPaymentRequest) async throws -> Void = { try await manager.ensurePaymentAllowed($0) }
            let onFailure: (Error) async -> Void = { _ in authorizationFailureCalls += 1 }
            // Allowed up front, then the contact is blocked while the send awaits.
            let send: (@escaping () async throws -> Void) async throws -> Void = { recheckBeforeSubmission in
                await sdk.configureRecipients(
                    peers: [self.linkedPeer(counterparty: record.counterparty, state: .blocked)],
                    requestCapabilitiesByPublicKey: [:]
                )
                try await recheckBeforeSubmission()
                sent = true
            }
            do {
                if route == "lightning" {
                    try await SendConfirmationView.sendLightningPayment(
                        invoiceAmountSats: 1000, reviewedAmountSats: 1000,
                        request: request, authorize: authorize, onAuthorizationFailure: onFailure, send: send
                    )
                } else {
                    try await LnurlPayConfirm.sendLightningPayment(
                        request: request, authorize: authorize, onAuthorizationFailure: onFailure, send: send
                    )
                }
                XCTFail("Expected the \(route) send to be refused before submission")
            } catch {
                XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable, route)
            }
            XCTAssertFalse(sent, route)
            XCTAssertEqual(authorizationFailureCalls, 1, route)
            XCTAssertFalse(manager.isApprovedForPayment(request), route)
        }
    }

    func testLightningRecheckRefusalOfARetryInDoubtStaysPending() async throws {
        for route in ["lightning", "lnurl"] {
            let record = try paymentRequestRecord(counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy")
            let sdk = PaymentRequestSdkMock(records: [record])
            let manager = paymentRequestManager(sdk: sdk)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            try await manager.prepareForPayment(request)
            var authorizationFailureCalls = 0
            let authorize: (PaykitPaymentRequest) async throws -> Void = { try await manager.ensurePaymentAllowed($0) }
            let onFailure: (Error) async -> Void = { _ in authorizationFailureCalls += 1 }
            // Refused at the recheck, but an earlier attempt of the invoice is in doubt, so the send reports it pending.
            let pending = NodeError.DuplicatePayment(message: "An earlier attempt is still pending")
            let send: (@escaping () async throws -> Void) async throws -> Void = { recheckBeforeSubmission in
                await sdk.configureRecipients(
                    peers: [self.linkedPeer(counterparty: record.counterparty, state: .blocked)],
                    requestCapabilitiesByPublicKey: [:]
                )
                do {
                    try await recheckBeforeSubmission()
                } catch {
                    throw pending
                }
            }
            do {
                if route == "lightning" {
                    try await SendConfirmationView.sendLightningPayment(
                        invoiceAmountSats: 1000, reviewedAmountSats: 1000,
                        request: request, authorize: authorize, onAuthorizationFailure: onFailure, send: send
                    )
                } else {
                    try await LnurlPayConfirm.sendLightningPayment(
                        request: request, authorize: authorize, onAuthorizationFailure: onFailure, send: send
                    )
                }
                XCTFail("Expected the \(route) send to come back pending")
            } catch {
                guard case .DuplicatePayment = error as? NodeError else {
                    return XCTFail("Expected the pending error for \(route), got \(error)")
                }
            }
            XCTAssertEqual(authorizationFailureCalls, 0, route)
        }
    }

    func testOnchainSendRechecksAuthorizationAfterItsAttemptIsMarkedSending() async throws {
        let record = try paymentRequestRecord(counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy")
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        try await manager.prepareForPayment(request)
        var sent = false
        var authorizationFailureCalls = 0
        do {
            try await SendConfirmationView.sendOnchainPayment(
                request: request,
                prepareBroadcast: { _ in },
                authorize: { try await manager.ensurePaymentAllowed($0) },
                onAuthorizationFailure: { _ in authorizationFailureCalls += 1 },
                onAuthorized: { _ in
                    // Allowed up front, then the contact is blocked while the allowance attempt is marked sending.
                    await sdk.configureRecipients(
                        peers: [self.linkedPeer(counterparty: record.counterparty, state: .blocked)],
                        requestCapabilitiesByPublicKey: [:]
                    )
                },
                send: { beforeBroadcastAttempt in
                    try await beforeBroadcastAttempt()
                    sent = true
                }
            )
            XCTFail("Expected the on-chain send to be refused before its broadcast")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        XCTAssertFalse(sent)
        XCTAssertEqual(authorizationFailureCalls, 1, "The started proof fails before the send's guard is cleared")
        XCTAssertFalse(manager.isApprovedForPayment(request))
    }

    func testOnchainSendWhoseAttemptCannotBeMarkedSendingBroadcastsNothingAndFreesItsCoins() async throws {
        struct NotSaved: Error {}
        let request = try PaykitAllowanceFixtures.paymentRequest()
        let store = MemoryAttemptStore()
        let service = OnchainSendAttemptService(store: store)
        let sender = PreparedAttemptNodeMock()
        var steps: [String] = []
        do {
            _ = try await SendConfirmationView.sendOnchainPayment(
                request: request,
                prepareBroadcast: { _ in steps.append("proof started") },
                authorize: { _ in steps.append("authorized") },
                onAuthorizationFailure: { _ in steps.append("rolled back") },
                onAuthorized: { _ in throw NotSaved() },
                send: { beforeBroadcastAttempt in
                    try await service.send(
                        using: sender, address: "bcrt1qexample", amountSats: sender.amount, satsPerVbyte: 1,
                        utxosToSpend: nil, isMaxAmount: false, requestId: request.id,
                        beforeBroadcastAttempt: beforeBroadcastAttempt
                    )
                }
            )
            XCTFail("Expected the send to end before its broadcast")
        } catch let OnchainSendAttemptError.preDispatch(error) {
            XCTAssertTrue(error is NotSaved, "Refused with \(error)")
        }
        XCTAssertEqual(steps, ["proof started", "authorized", "rolled back"])
        XCTAssertEqual(sender.broadcasts, 0)
        XCTAssertEqual(sender.releases, [sender.txid], "Its coins are free again")
        XCTAssertTrue(store.snapshot().isEmpty, "Nothing blocks the next payment of the request")
    }

    func testRefreshMapsSupportedOneTimeBitcoinRequest() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let currentOnchain = PublicPaykitService.MethodId.onchainMethodId(network: Bitkit.Env.network, scriptType: .p2wpkh)
        let otherOnchain: PublicPaykitService.MethodId = Env.network == .bitcoin ? .testnetOnchainP2wpkh : .bitcoinOnchainP2wpkh
        let record = try paymentRequestRecord(
            amount: "0.00100000000",
            expiresAt: timestamp(now.addingTimeInterval(60)),
            endpoints: [
                PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                currentOnchain.rawValue,
                otherOnchain.rawValue,
                "btc-unsupported-method",
            ],
            metadata: #"{"order":"123"}"#
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let clock = PaymentRequestTestClock(now)
        let manager = paymentRequestManager(sdk: sdk, clock: clock)

        await manager.refresh()

        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertEqual(manager.pendingRequests.count, 1)
        XCTAssertEqual(request.paymentRequestId, record.paymentRequestId)
        XCTAssertEqual(request.amountValue, "0.001")
        XCTAssertEqual(request.amount.atomic, 100_000)
        XCTAssertEqual(
            request.acceptedPaymentEndpointIdentifiers,
            [PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue, currentOnchain.rawValue]
        )
    }

    func testRecoveryRequiredIncomingRequestUsesUnderlyingUnpaidLifecycle() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let proposal = try XCTUnwrap(PaykitPaymentRequest(
            record: paymentRequestRecord(state: .recoveryRequired),
            now: now
        ))
        let accepted = try XCTUnwrap(PaykitPaymentRequest(
            record: paymentRequestRecord(
                state: .recoveryRequired,
                expiresAt: timestamp(now.addingTimeInterval(-1)),
                acceptedEventId: "accepted"
            ),
            now: now
        ))

        XCTAssertEqual(proposal.lifecycleState, .proposed)
        XCTAssertTrue(proposal.requiresAcceptance)
        XCTAssertEqual(accepted.lifecycleState, .accepted)
        XCTAssertFalse(accepted.requiresAcceptance)
    }

    func testSubmissionDeadlineUsesTheSelectedQuoteAndRequestLimits() throws {
        let start = "2027-01-01T08:00:00.123456789Z"
        let now = try XCTUnwrap(PaykitPaymentRequest.parseDate(start))
        let period = try XCTUnwrap(PaykitBillingPeriod(sdkPeriod: BillingPeriod(
            startsAt: start, endsAt: "2027-02-01T08:00:00.123456789Z"
        )))
        let quoteExpiry = try XCTUnwrap(PaykitPreciseInstant(timestamp: "2027-01-01T08:01:00.123456789Z"))
        let quote = PaymentConversionQuoteRecord(
            eventId: "original", billingPeriod: period.sdkValue, rates: [.init(asset: "btc", value: "0.00002")],
            validFrom: start, expiresAt: quoteExpiry.timestamp, outboundStatus: nil
        )
        var later = quote
        later.eventId = "later"
        later.expiresAt = "2027-01-01T08:02:00Z"
        for seconds in [UInt64(30), 120] {
            var record = try paymentRequestRecord(
                state: .activeRecurring, amount: "1", asset: "usd", conversion: .perPeriod,
                paymentDeadline: .periodStart(seconds: seconds),
                recurrence: PaymentRequestRecurrence(every: 1, unit: "month", startsAt: start, anchor: start, endsAt: nil)
            )
            record.conversionQuotes = [quote, later]
            let subscription = try XCTUnwrap(PaykitSubscription(record: record))
            let request = PaykitPaymentRequest(subscription: subscription, billingPeriod: period, lifecycleState: .activeRecurring)
            let deadline = try XCTUnwrap(request.submissionDeadline(quoteId: quote.eventId))
            XCTAssertEqual(deadline, try min(XCTUnwrap(request.paymentDeadline), quoteExpiry))
            XCTAssertEqual(deadline.nanoseconds, 123_456_789)
            XCTAssertEqual(try request.submissionDeadline(quoteId: nil), request.paymentDeadline)
            XCTAssertNoThrow(try PaykitPaymentRequest.checkPaymentDeadline(deadline, at: now))
            XCTAssertThrowsError(try PaykitPaymentRequest.checkPaymentDeadline(deadline, at: deadline.date.addingTimeInterval(1)))
            XCTAssertThrowsError(try request.submissionDeadline(quoteId: "unknown"))
        }
    }

    func testRecoveryRequiredIncomingRequestRejectsTerminalOrExpiredEvidence() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cases: [(PaymentRequestRecord, PaykitPaymentRequest.ParseFailure)] = try [
            (
                paymentRequestRecord(state: .recoveryRequired, expiresAt: timestamp(now)),
                .expired
            ),
            (
                paymentRequestRecord(state: .recoveryRequired, rejectedEventId: "rejected"),
                .nonActionableState
            ),
            (
                paymentRequestRecord(state: .recoveryRequired, canceledEventId: "canceled"),
                .nonActionableState
            ),
            (
                paymentRequestRecord(
                    state: .recoveryRequired,
                    acceptedEventId: "accepted",
                    paymentProofs: [paymentProofRecord(
                        endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                        kind: .lightning
                    )]
                ),
                .nonActionableState
            ),
        ]

        for (record, expectedFailure) in cases {
            guard case let .failure(failure) = PaykitPaymentRequest.parseIncoming(record: record, now: now) else {
                XCTFail("Expected \(record.paymentRequestId) to fail parsing")
                continue
            }
            XCTAssertEqual(failure, expectedFailure)
        }
    }

    func testIncomingParseFailuresAreReasonSpecific() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cases: [(PaymentRequestRecord, PaykitPaymentRequest.ParseFailure)] = try [
            (paymentRequestRecord(id: "missing-role", role: nil), .missingLocalRole),
            (paymentRequestRecord(id: "outgoing", role: .payee), .outgoingRequest),
            (paymentRequestRecord(id: "unknown-role", role: .unknown), .unsupportedLocalRole),
            (paymentRequestRecord(id: "missing-terms"), .missingTerms),
            (paymentRequestRecord(id: "wrong-asset", asset: "BTC"), .unsupportedAsset),
            (
                paymentRequestRecord(id: "payment-deadline", paymentDeadline: .periodStart(seconds: 3600)),
                .unsupportedPaymentDeadline
            ),
            (paymentRequestRecord(id: "invalid-deadline", paymentDeadline: .at(timestamp: "invalid")), .invalidPaymentDeadline),
            (paymentRequestRecord(id: "invalid-amount", amount: "not-bitcoin"), .invalidAmount),
            (paymentRequestRecord(id: "amount-out-of-range", amount: "184467440737.09551615"), .amountOutOfRange),
            (paymentRequestRecord(id: "unsupported-endpoint", endpoints: ["btc-unsupported-method"]), .noSupportedEndpoint),
            (paymentRequestRecord(id: "invalid-expiration", expiresAt: "not-a-timestamp"), .invalidExpiration),
            (paymentRequestRecord(id: "expired", expiresAt: timestamp(now)), .expired),
        ].map { record, failure in
            if record.paymentRequestId == "missing-terms" {
                var record = record
                record.terms = nil
                return (record, failure)
            }
            return (record, failure)
        }

        for (record, expectedFailure) in cases {
            guard case let .failure(failure) = PaykitPaymentRequest.parseIncoming(record: record, now: now) else {
                XCTFail("Expected \(record.paymentRequestId) to fail parsing")
                continue
            }
            XCTAssertEqual(failure, expectedFailure)
        }
    }

    func testAbsolutePaymentDeadlineIsInclusiveAndIndependentOfProposalExpiry() throws {
        let now = try XCTUnwrap(PaykitPaymentRequest.parseDate("2027-01-15T08:00:00.500Z"))
        let cases: [(String, Bool)] = [
            ("2027-01-15T08:00:01Z", true),
            ("2027-01-15T08:00:00.500000001Z", true),
            ("2027-01-15T08:00:00.500Z", true),
            ("2027-01-15T08:00:00.499999999Z", false),
            ("2027-01-15T08:00:00Z", false),
            ("2027-01-15T08:00:01+00:00", false),
            ("not-a-timestamp", false),
        ]
        for (deadline, isTimely) in cases {
            for state in [PaymentRequestLifecycleState.proposed, .accepted] {
                let record = try paymentRequestRecord(
                    state: state,
                    expiresAt: timestamp(now.addingTimeInterval(state == .accepted ? -60 : 60)),
                    paymentDeadline: .at(timestamp: deadline)
                )
                let request = PaykitPaymentRequest(record: record, now: now)
                XCTAssertEqual(request != nil, isTimely, "\(state), \(deadline)")
                if let request {
                    XCTAssertFalse(request.isExpired(at: now))
                    XCTAssertEqual(request.paymentDeadline, PaykitPreciseInstant(timestamp: deadline))
                    XCTAssertEqual(request.updatingLifecycleState(.accepted).paymentDeadline, request.paymentDeadline)
                }
            }
        }
    }

    func testPaymentDeadlineCrossingDuringPreparationDoesNotApprovePayment() async throws {
        for stage in ["before", "consume", "accept"] {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = PaymentRequestTestClock(now)
            let record = try paymentRequestRecord(paymentDeadline: .at(timestamp: timestamp(now.addingTimeInterval(1))))
            let sdk = PaymentRequestSdkMock(records: [record])
            let manager = paymentRequestManager(sdk: sdk, clock: clock)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            if stage == "before" {
                clock.advance(by: 2)
            }
            if stage == "accept" {
                await sdk.pauseNextAccept()
            }

            let preparation = Task {
                try await manager.prepareForPayment(request) {
                    if stage == "consume" {
                        clock.advance(by: 2)
                    }
                }
            }
            if stage == "accept" {
                try await waitUntil { await sdk.acceptIsPaused() }
                clock.advance(by: 2)
                await sdk.resumeAccept()
            }
            do {
                try await preparation.value
                XCTFail("Expired preparation must not approve payment: \(stage)")
            } catch {
                XCTAssertEqual(error as? PaykitPaymentRequestError, .requestExpired, stage)
            }
            XCTAssertFalse(manager.isApprovedForPayment(request), stage)
            let accepted = await sdk.snapshot().acceptedRequests
            XCTAssertEqual(accepted.count, stage == "accept" ? 1 : 0, stage)
        }
    }

    func testPaymentDeadlineIsRecheckedAfterAuthorizationInEverySoftwareSendRoute() async throws {
        for route in ["lightning", "lnurl", "onchain"] {
            for expiryStage in ["timely", "preparation", "authorization"] {
                let crossesDeadline = expiryStage != "timely"
                let now = Date(timeIntervalSince1970: 1_800_000_000)
                let clock = PaymentRequestTestClock(now)
                let record = try paymentRequestRecord(
                    expiresAt: timestamp(now.addingTimeInterval(1)),
                    paymentDeadline: .at(timestamp: timestamp(now.addingTimeInterval(10)))
                )
                let sdk = PaymentRequestSdkMock(records: [record])
                let manager = paymentRequestManager(sdk: sdk, clock: clock)
                await manager.refresh()
                let request = try XCTUnwrap(manager.pendingRequests.first)
                try await manager.prepareForPayment(request)
                clock.advance(by: 10)
                XCTAssertTrue(manager.isApprovedForPayment(request), "Acceptance survives proposal expiry")
                // Fee calculation, PIN confirmation and LNURL retrieval all finish before this authorization.
                if expiryStage == "preparation" {
                    clock.advance(by: 0.001)
                } else {
                    await sdk.pauseNextLinkedPeers()
                }

                var sent = false
                var authorizationFailed = false
                let authorize: (PaykitPaymentRequest) async throws -> Void = { try await manager.ensurePaymentAllowed($0) }
                let onFailure: (Error) async -> Void = { _ in authorizationFailed = true }
                let execution = Task {
                    switch route {
                    case "lightning":
                        try await SendConfirmationView.sendLightningPayment(
                            invoiceAmountSats: 1000, reviewedAmountSats: 1000,
                            request: request, authorize: authorize, onAuthorizationFailure: onFailure
                        ) { _ in sent = true }
                    case "lnurl":
                        try await LnurlPayConfirm.sendLightningPayment(
                            request: request, authorize: authorize, onAuthorizationFailure: onFailure
                        ) { _ in sent = true }
                    default:
                        try await SendConfirmationView.sendOnchainPayment(
                            request: request, prepareBroadcast: { _ in }, authorize: authorize,
                            onAuthorizationFailure: onFailure, onAuthorized: { _ in },
                            send: { beforeBroadcastAttempt in
                                try await beforeBroadcastAttempt()
                                sent = true
                            }
                        )
                    }
                }
                if expiryStage != "preparation" {
                    try await waitUntil { await sdk.linkedPeersIsPaused() }
                    if expiryStage == "authorization" {
                        clock.advance(by: 0.001)
                    }
                    await sdk.resumeLinkedPeers()
                }
                do {
                    try await execution.value
                    XCTAssertFalse(crossesDeadline, route)
                } catch {
                    XCTAssertTrue(crossesDeadline, route)
                    XCTAssertEqual(error as? PaykitPaymentRequestError, .requestExpired, route)
                }
                XCTAssertEqual(sent, !crossesDeadline, route)
                XCTAssertEqual(authorizationFailed, crossesDeadline, route)
            }
        }
    }

    func testExpiredAcceptedRequestIsNotReinsertedAfterSdkLookup() async throws {
        for isRetry in [false, true] {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = PaymentRequestTestClock(now)
            var record = try paymentRequestRecord(paymentDeadline: .at(timestamp: timestamp(now.addingTimeInterval(1))))
            let sdk = PaymentRequestSdkMock(records: [record])
            let manager = paymentRequestManager(sdk: sdk, clock: clock)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            try await manager.prepareForPayment(request)
            record.state = .accepted
            await sdk.setRecords([record])
            XCTAssertTrue(manager.pendingRequests.isEmpty)
            await sdk.pauseNextPaymentRequestList()
            let lookup = Task {
                if isRetry {
                    let retried = await manager.paymentRequestForRetry(request.id)
                    XCTAssertNil(retried)
                } else {
                    await manager.finishPayment(request)
                }
            }
            try await waitUntil { await sdk.paymentRequestListIsPaused() }
            clock.advance(by: 2)
            await sdk.resumePaymentRequestList()
            await lookup.value
            XCTAssertTrue(manager.pendingRequests.isEmpty)
            XCTAssertFalse(manager.isApprovedForPayment(request))
        }
    }

    func testSynchronizeLogsRedactedParseFailuresWithoutRequestData() async throws {
        let counterparty = "pubky\(String(repeating: "y", count: 52))"
        let outgoingCounterparty = "pubky\(String(repeating: "p", count: 52))"
        let unknownRoleCounterparty = "pubky\(String(repeating: "u", count: 52))"
        let secretNote = "do-not-log-this-note"
        let records = try [
            paymentRequestRecord(
                id: "do-not-log-outgoing-id",
                counterparty: outgoingCounterparty,
                role: .payee
            ),
            paymentRequestRecord(
                id: "do-not-log-unknown-role-id",
                counterparty: unknownRoleCounterparty,
                role: .unknown
            ),
            paymentRequestRecord(
                id: "do-not-log-this-id",
                counterparty: counterparty,
                asset: "BTC",
                metadata: "{\"note\":\"\(secretNote)\"}"
            ),
            paymentRequestRecord(
                id: "do-not-log-this-endpoint-id",
                counterparty: counterparty,
                endpoints: ["btc-private-unsupported-endpoint"]
            ),
            paymentRequestRecord(
                id: "do-not-log-invalid-counterparty-id",
                counterparty: "do-not-log-invalid-counterparty",
                asset: "BTC"
            ),
        ]
        let recorder = PaymentRequestLogRecorder()
        let service = PaykitPaymentRequestService(
            sdk: PaymentRequestSdkMock(records: records),
            logWarning: { recorder.append($0) }
        )

        let snapshot = try await service.synchronize()
        let firstMessages = recorder.messages
        _ = try await service.synchronize()

        XCTAssertTrue(snapshot.incoming.isEmpty)
        let output = recorder.messages.joined(separator: "\n")
        XCTAssertEqual(recorder.messages, firstMessages)
        XCTAssertTrue(output.contains("category=parse reason=unsupported_asset"))
        XCTAssertTrue(output.contains("category=parse reason=no_supported_endpoint"))
        XCTAssertFalse(output.contains("category=parse reason=unsupported_local_role"))
        XCTAssertTrue(output.contains("counterparty=\(PaykitPaymentRequestDiagnostics.redactedCounterparty(counterparty))"))
        XCTAssertFalse(output.contains("counterparty=\(PaykitPaymentRequestDiagnostics.redactedCounterparty(unknownRoleCounterparty))"))
        XCTAssertFalse(output.contains(PaykitPaymentRequestDiagnostics.redactedCounterparty(outgoingCounterparty)))
        XCTAssertTrue(output.contains("counterparty=<invalid>"))
        XCTAssertFalse(output.contains(counterparty))
        XCTAssertFalse(output.contains("do-not-log-this-id"))
        XCTAssertFalse(output.contains("do-not-log-this-endpoint-id"))
        XCTAssertFalse(output.contains("do-not-log-outgoing-id"))
        XCTAssertFalse(output.contains("do-not-log-unknown-role-id"))
        XCTAssertFalse(output.contains(secretNote))
        XCTAssertFalse(output.contains("btc-private-unsupported-endpoint"))
        XCTAssertFalse(output.contains("do-not-log-invalid-counterparty"))
    }

    func testRefreshDropsExpiredAndUnsupportedRequests() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: timestamp(now),
            anchor: timestamp(now),
            endsAt: nil
        )
        let records = try [
            paymentRequestRecord(id: "valid"),
            paymentRequestRecord(id: "sdk-expired", state: .proposalExpired),
            paymentRequestRecord(id: "timestamp-expired", expiresAt: timestamp(now)),
            paymentRequestRecord(id: "malformed-expiry", expiresAt: "not-a-timestamp"),
            paymentRequestRecord(id: "wrong-role", role: .payee),
            paymentRequestRecord(id: "recurring", recurrence: recurrence),
            paymentRequestRecord(id: "wrong-asset", asset: "eth"),
            paymentRequestRecord(id: "sub-satoshi", amount: "0.000000001"),
            paymentRequestRecord(id: "zero", amount: "0"),
            paymentRequestRecord(id: "unsupported-endpoint", endpoints: ["btc-unsupported-method"]),
        ]
        let sdk = PaymentRequestSdkMock(records: records)
        let clock = PaymentRequestTestClock(now)
        let manager = paymentRequestManager(sdk: sdk, clock: clock)

        await manager.refresh()

        XCTAssertEqual(manager.pendingRequests.map(\.paymentRequestId), ["valid"])
    }

    func testRefreshKeepsOneTimeBitcoinLifecycleHistory() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let records = try [
            paymentRequestRecord(id: "incoming", state: .proposed),
            paymentRequestRecord(id: "accepted", state: .accepted),
            paymentRequestRecord(id: "rejected", state: .rejected),
            paymentRequestRecord(id: "expired", state: .proposalExpired, expiresAt: timestamp(now)),
            paymentRequestRecord(id: "outgoing", state: .proposed, role: .payee),
            paymentRequestRecord(id: "recurring", state: .activeRecurring),
            paymentRequestRecord(id: "unsupported", state: .canceled, endpoints: ["btc-unsupported-method"]),
            paymentRequestRecord(id: "deadline-proposed", paymentDeadline: .at(timestamp: timestamp(now.addingTimeInterval(-1)))),
            paymentRequestRecord(id: "deadline-accepted", state: .accepted, paymentDeadline: .at(timestamp: timestamp(now.addingTimeInterval(-1)))),
            paymentRequestRecord(id: "deadline-paid", state: .proofSubmitted, paymentDeadline: .at(timestamp: timestamp(now.addingTimeInterval(-1)))),
            paymentRequestRecord(id: "deadline-canceled", state: .canceled, paymentDeadline: .at(timestamp: timestamp(now.addingTimeInterval(-1)))),
            paymentRequestRecord(id: "deadline-rejected", state: .rejected, paymentDeadline: .at(timestamp: timestamp(now.addingTimeInterval(-1)))),
        ]
        let manager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: records),
            clock: PaymentRequestTestClock(now)
        )

        await manager.refresh()

        XCTAssertEqual(manager.pendingRequests.map(\.paymentRequestId), ["incoming"])
        XCTAssertEqual(
            Set(manager.historyRequests.map(\.paymentRequestId)),
            Set([
                "incoming", "accepted", "rejected", "expired", "outgoing", "unsupported",
                "deadline-proposed", "deadline-accepted", "deadline-paid", "deadline-canceled", "deadline-rejected",
            ])
        )
        XCTAssertEqual(
            manager.historyRequests.first { $0.paymentRequestId == "accepted" }?.lifecycleState,
            .accepted
        )
        XCTAssertEqual(
            manager.historyRequests.first { $0.paymentRequestId == "outgoing" }?.direction,
            .outgoing
        )
    }

    func testStoredRefreshMapsActiveRecurringRequestAndCurrentUnpaidPeriod() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let record = try paymentRequestRecord(
            id: "recurring",
            state: .activeRecurring,
            recurrence: recurrence,
            metadata: #"{"note":"Mobile plan","subscription":{"version":1,"description":"10 GB every month","benefits":["Roaming"]}}"#
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))

        await manager.refresh(mode: .stored)

        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.processCallCount, 0)
        XCTAssertEqual(snapshot.receiveCallCount, 0)
        let subscription = try XCTUnwrap(manager.subscriptions.first)
        XCTAssertEqual(subscription.note, "Mobile plan")
        XCTAssertEqual(subscription.metadata.description, "10 GB every month")
        XCTAssertEqual(subscription.metadata.benefits, ["Roaming"])
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertEqual(request.paymentRequestId, "recurring")
        XCTAssertFalse(request.requiresAcceptance)
        XCTAssertEqual(request.billingPeriod?.startsAt, try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-01T08:00:00Z")))
        XCTAssertEqual(request.billingPeriod?.endsAt, try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-01T08:00:00Z")))
    }

    func testPaidSubscriptionPeriodStaysBlockedWhileNextUnpaidPeriodIsAuthorized() async throws {
        actor InFlightPayments {
            var ids = Set<PaykitPaymentRequest.ID>()

            func insert(_ id: PaykitPaymentRequest.ID) {
                ids.insert(id)
            }

            func clear() {
                ids = []
            }
        }

        let clock = try PaymentRequestTestClock(XCTUnwrap(PaykitPaymentRequest.parseDate("2027-01-15T08:00:00Z")))
        let method = PublicPaykitService.MethodId.regtestOnchainP2wpkh
        var record = try paymentRequestRecord(
            state: .activeRecurring,
            recurrence: PaymentRequestRecurrence(
                every: 1, unit: "month", startsAt: "2027-01-01T08:00:00Z", anchor: "2027-01-01T08:00:00Z", endsAt: nil
            ),
            endpoints: [method.rawValue],
            paymentEndpoints: [method.rawValue: PublicPaykitService.serializePayload(value: "bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd")]
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let inFlightPayments = InFlightPayments()
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, now: { clock.now() }, logWarning: { _ in }),
            presentationStore: PaymentRequestPresentationMemoryStore(),
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: PaymentRequestSubscriptionStateMemoryStore(),
            completedPaymentProofKinds: { _ in [:] },
            inFlightPaymentRequestIds: { _ in await inFlightPayments.ids },
            now: { clock.now() },
            isAvailable: { true },
            logWarning: { _ in }
        )
        manager.activate(identity: "pubky\(String(repeating: "z", count: 52))")
        await manager.refresh()
        let firstPeriod = try XCTUnwrap(manager.pendingRequests.first)
        try await manager.prepareForPayment(firstPeriod)
        try await manager.ensurePaymentAllowed(firstPeriod)
        await inFlightPayments.insert(firstPeriod.id)
        await manager.refresh()
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        try await manager.ensurePaymentAllowed(firstPeriod)
        await manager.finishPayment(firstPeriod)
        await inFlightPayments.clear()
        await manager.refresh(mode: .stored)
        XCTAssertEqual(manager.pendingRequests.map(\.id), [firstPeriod.id])
        record.paymentProofs = try [paymentProofRecord(
            endpoint: method.rawValue, kind: .onchain, billingPeriod: XCTUnwrap(firstPeriod.billingPeriod).sdkValue
        )]
        record.paymentProofs[0].outboundStatus = .pending
        await sdk.setRecords([record])
        XCTAssertTrue(try XCTUnwrap(manager.subscriptions.first).paidPeriods.isEmpty)
        do {
            try await manager.prepareForPayment(firstPeriod) {
                XCTFail("A paid billing period must not consume another payment destination")
            }
            XCTFail("A queued proof must prevent another payment before refreshing")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        clock.advance(by: 31 * 24 * 60 * 60)
        await manager.refresh()

        do {
            try await manager.ensurePaymentAllowed(firstPeriod)
            XCTFail("A paid billing period must not authorize another payment")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        do {
            try await manager.prepareForPayment(firstPeriod)
            XCTFail("A paid billing period must not be approved again")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        let nextPeriod = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertEqual(nextPeriod.billingPeriod?.sdkValue.startsAt, "2027-02-01T08:00:00Z")
        try await manager.prepareForPayment(nextPeriod)
        try await manager.ensurePaymentAllowed(nextPeriod)
    }

    func testCanceledSubscriptionCannotAuthorizeAnApprovedPeriod() async throws {
        let clock = try PaymentRequestTestClock(XCTUnwrap(PaykitPaymentRequest.parseDate("2027-01-15T08:00:00Z")))
        var record = try paymentRequestRecord(
            state: .activeRecurring,
            recurrence: PaymentRequestRecurrence(
                every: 1, unit: "month", startsAt: "2027-01-01T08:00:00Z", anchor: "2027-01-01T08:00:00Z", endsAt: nil
            )
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        try await manager.prepareForPayment(request)
        XCTAssertTrue(manager.isApprovedForPayment(request))
        await sdk.pauseNextLinkedPeers()

        let authorization = Task { try await manager.ensurePaymentAllowed(request) }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        record.state = .canceled
        await sdk.setRecords([record])
        await manager.refresh(mode: .stored)
        await sdk.resumeLinkedPeers()

        XCTAssertFalse(manager.isApprovedForPayment(request))
        do {
            try await authorization.value
            XCTFail("A canceled subscription must not authorize payment")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        do {
            try await manager.prepareForPayment(request)
            XCTFail("A canceled subscription must not be approved again")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
    }

    func testRefreshKeepsCreatorSubscriptionWithoutGeneratingPayerPayment() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let record = try paymentRequestRecord(
            id: "creator-recurring",
            state: .activeRecurring,
            role: .payee,
            recurrence: recurrence,
            metadata: #"{"note":"Creator plan","subscription":{"version":1,"description":"Monthly support","benefits":[],"icon_uri":"pubky://creator/icon"}}"#
        )
        let manager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [record]),
            clock: PaymentRequestTestClock(now)
        )

        await manager.refresh()

        let subscription = try XCTUnwrap(manager.subscriptions.first)
        XCTAssertTrue(subscription.isCreatedByUser)
        XCTAssertEqual(subscription.note, "Creator plan")
        XCTAssertEqual(subscription.metadata.description, "Monthly support")
        XCTAssertEqual(subscription.metadata.iconURI, "pubky://creator/icon")
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertTrue(manager.historyRequests.isEmpty)
    }

    func testCreatorPaymentsAggregateDuplicateProofEventsForOneBillingPeriod() throws {
        let period = BillingPeriod(startsAt: "2027-01-01T08:00:00Z", endsAt: "2027-02-01T08:00:00Z")
        let first = try paymentProofRecord(
            endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning,
            billingPeriod: period
        )
        var second = first
        second.eventId = "850e8400-e29b-41d4-a716-446655440000"
        var offSchedule = first
        offSchedule.eventId = "950e8400-e29b-41d4-a716-446655440000"
        offSchedule.billingPeriod = BillingPeriod(startsAt: period.startsAt, endsAt: "2027-02-02T08:00:00Z")
        let record = try paymentRequestRecord(
            state: .activeRecurring,
            role: .payee,
            recurrence: PaymentRequestRecurrence(
                every: 1,
                unit: "month",
                startsAt: period.startsAt,
                anchor: period.startsAt,
                endsAt: nil
            ),
            paymentProofs: [first, second, offSchedule]
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        XCTAssertEqual(subscription.payments.count, 1)
        let received = subscription.receivedPaymentRequests()
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.direction, .outgoing)
        XCTAssertEqual(received.first?.lifecycleState, .proofSubmitted)
        XCTAssertEqual(received.first?.paymentProofKind, .lightning)
    }

    func testExpiredCreatorSubscriptionsKeepPaidHistoryAccessible() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-15T08:00:00Z"))
        let period = BillingPeriod(startsAt: "2027-01-01T08:00:00Z", endsAt: "2027-02-01T08:00:00Z")
        let proof = try paymentProofRecord(
            endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning,
            billingPeriod: period
        )
        for state in [PaymentRequestLifecycleState.canceled, .activeRecurring] {
            for hasPayments in [false, true] {
                let record = try paymentRequestRecord(
                    state: state,
                    role: .payee,
                    recurrence: PaymentRequestRecurrence(
                        every: 1,
                        unit: "month",
                        startsAt: period.startsAt,
                        anchor: period.startsAt,
                        endsAt: state == .activeRecurring ? period.endsAt : nil
                    ),
                    paymentProofs: hasPayments ? [proof] : []
                )
                let manager = paymentRequestManager(sdk: PaymentRequestSdkMock(records: [record]), clock: PaymentRequestTestClock(now))
                await manager.refresh()
                let subscription = try XCTUnwrap(manager.subscriptions.first)
                XCTAssertFalse(subscription.isCreatedVisible(at: now))
                XCTAssertEqual(subscription.isExpiredVisible(at: now), hasPayments)
                XCTAssertEqual(subscription.receivedPaymentRequests().count, hasPayments ? 1 : 0)
                XCTAssertFalse(subscription.canCancel(at: now))
                XCTAssertTrue(manager.pendingRequests.isEmpty)
            }
        }
    }

    func testFractionalBillingProofsRemainPaidForCreatorAndPayer() throws {
        for fraction in ["123", "123456789", "999999999"] {
            let first = BillingPeriod(
                startsAt: "2027-01-15T08:00:00.\(fraction)Z",
                endsAt: "2027-02-15T08:00:00.\(fraction)Z"
            )
            let second = BillingPeriod(
                startsAt: first.endsAt,
                endsAt: "2027-03-15T08:00:00.\(fraction)Z"
            )
            let proofs = try [first, second].map {
                try paymentProofRecord(
                    endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                    kind: .lightning,
                    billingPeriod: $0
                )
            }
            for role in [PaymentRequestLocalRole.payee, .payer] {
                let record = try paymentRequestRecord(
                    state: .activeRecurring,
                    role: role,
                    recurrence: PaymentRequestRecurrence(
                        every: 1,
                        unit: "month",
                        startsAt: first.startsAt,
                        anchor: first.startsAt,
                        endsAt: nil
                    ),
                    paymentProofs: proofs
                )
                let subscription = try XCTUnwrap(PaykitSubscription(record: record))
                XCTAssertEqual(subscription.payments.count, 2)
                let requests = if role == .payee {
                    subscription.receivedPaymentRequests()
                } else {
                    try subscription.requests(
                        through: XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-16T08:00:00Z")),
                        acceptedAt: PaykitPreciseInstant(
                            date: XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:01Z"))
                        )
                    )
                }
                XCTAssertEqual(requests.count, 2)
                XCTAssertTrue(requests.allSatisfy { $0.lifecycleState == .proofSubmitted })
            }
        }
    }

    func testCreatorProposalBuildsRecurringTermsAndStaysQueuedUntilDelivery() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let expiresAt = now.addingTimeInterval(60)
        let savings = PublicPaykitService.MethodId.onchainMethodId(network: Bitkit.Env.network, scriptType: .p2wpkh).rawValue
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        try await sdk.setProposalResult(paymentRequestRecord(
            id: "creator-proposal",
            counterparty: publicKey,
            role: .payee
        ))
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])

        let subscription = try await manager.proposeSubscription(
            PaykitSubscriptionDraft(amount: PaykitAmount(asset: .btc, atomic: 100_000),
                                    acceptedPaymentEndpointIdentifiers: [savings],
                                    name: " Monthly support ",
                                    description: " Thank you ",
                                    frequency: .month,
                                    expiresAt: expiresAt,
                                    iconData: nil),
            to: XCTUnwrap(manager.eligibleTargets.first)
        )

        let snapshot = await sdk.snapshot()
        let proposed = try XCTUnwrap(snapshot.proposedRequests.first)
        XCTAssertEqual(proposed.amount, "0.001")
        XCTAssertEqual(proposed.asset, PaykitIssuerInterop.bitcoinAsset)
        XCTAssertEqual(proposed.endpointIdentifiers, [savings])
        XCTAssertNil(subscription.pricing.conversion)
        XCTAssertEqual(proposed.expiresAt, timestamp(expiresAt))
        XCTAssertEqual(proposed.recurrence?.every, 1)
        XCTAssertEqual(proposed.recurrence?.unit, "month")
        XCTAssertEqual(proposed.recurrence?.startsAt, timestamp(now))
        XCTAssertEqual(proposed.recurrence?.anchor, timestamp(now))
        XCTAssertNil(proposed.recurrence?.endsAt)
        let metadataData = try XCTUnwrap(proposed.metadata.data(using: .utf8))
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: metadataData) as? [String: Any])
        XCTAssertEqual(metadata["note"] as? String, "Monthly support")
        let subscriptionMetadata = try XCTUnwrap(metadata["subscription"] as? [String: Any])
        XCTAssertEqual(subscriptionMetadata["description"] as? String, "Thank you")
        XCTAssertTrue(subscription.isCreatedByUser)
        XCTAssertEqual(subscription.deliveryStatus, .queued)
        XCTAssertEqual(manager.subscriptions, [subscription])
    }

    func testDollarSubscriptionRequiresUsdtReceivingAndFixesParityForFuturePayments() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let originalPreference = UserDefaults.standard.object(forKey: UsdtPreference.key)
        UserDefaults.standard.set(UsdtPreference.enabled.rawValue, forKey: UsdtPreference.key)
        defer { UserDefaults.standard.set(originalPreference, forKey: UsdtPreference.key) }
        let key = PublicPaykitService.usdtPaymentOptionEnabledKey
        let original = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(original, forKey: key) }
        for enabled in [false, true] {
            UserDefaults.standard.set(enabled, forKey: key)
            let sdk = PaymentRequestSdkMock(records: [])
            await sdk.configureRecipients(
                peers: [linkedPeer(counterparty: publicKey, state: .linked)],
                requestCapabilitiesByPublicKey: [publicKey: true]
            )
            try await sdk.setProposalResult(paymentRequestRecord(role: .payee))
            let service = PaykitPaymentRequestService(sdk: sdk, now: { now }, isPrivatePaymentPublishingEnabled: { true },
                                                      canReceiveLightning: { true }, marketRate: { nil })
            do {
                let subscription = try await service.proposeSubscription(
                    PaykitSubscriptionDraft(amount: PaykitAmount(asset: .usd, atomic: 500), name: "Monthly support",
                                            description: "", frequency: .month, expiresAt: now.addingTimeInterval(60), iconData: nil),
                    to: PaykitPaymentRequestTarget(publicKey: publicKey),
                    savedPublicKeys: [publicKey], expectedIdentity: "pubky\(String(repeating: "z", count: 52))", validateBeforeProposing: {}
                )
                XCTAssertTrue(enabled && Env.isUsdtEnabled)
                XCTAssertEqual(subscription.acceptedPaymentEndpointIdentifiers, [PublicPaykitService.MethodId.usdtArbitrum.rawValue])
                XCTAssertEqual(subscription.pricing.conversion, .fixed(rates: [ConversionRate(asset: "usdt", value: "1")]))
                let later = now.addingTimeInterval(40 * 86400)
                let period = try XCTUnwrap(subscription.recurrence.periods(through: later, acceptedAt: PaykitPreciseInstant(date: now)).last)
                let payment = try subscription.pricing.payment(
                    requested: subscription.amount,
                    endpoint: "usdt-arbitrum-address",
                    period: period,
                    at: later
                )
                XCTAssertEqual(payment.amount.value, "5")
                XCTAssertNil(payment.quoteId)
                XCTAssertTrue(payment.isValid(at: later))
                XCTAssertTrue(subscription.pricing.quotes.isEmpty)
            } catch {
                XCTAssertFalse(enabled && Env.isUsdtEnabled)
                XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
                let snapshot = await sdk.snapshot()
                XCTAssertTrue(snapshot.proposedRequests.isEmpty)
            }
        }
    }

    func testCreatedSubscriptionSurvivesContactChangesButNotSessionChanges() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let otherKey = "pubky\(String(repeating: "a", count: 52))"
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        for change in ["reordered", "removed", "added", "cleared", "identity"] {
            let sdk = PaymentRequestSdkMock(records: [])
            await sdk.configureRecipients(
                peers: [linkedPeer(counterparty: publicKey, state: .linked)],
                requestCapabilitiesByPublicKey: [publicKey: true]
            )
            try await sdk.setProposalResult(paymentRequestRecord(role: .payee))
            let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
            await manager.refreshEligibleTargets(savedPublicKeys: [publicKey, otherKey])
            let target = try XCTUnwrap(manager.eligibleTargets.first)
            await sdk.pauseNextProcess()
            let proposal = Task {
                try await manager.proposeSubscription(
                    PaykitSubscriptionDraft(amount: PaykitAmount(asset: .btc, atomic: 1000), name: "Support", description: "", frequency: .month,
                                            expiresAt: now.addingTimeInterval(60), iconData: nil),
                    to: target
                )
            }
            try await waitUntil { await sdk.processIsPaused() }
            switch change {
            case "reordered": await manager.refreshEligibleTargets(savedPublicKeys: [otherKey, publicKey])
            case "removed": await manager.refreshEligibleTargets(savedPublicKeys: [])
            case "added": await manager.refreshEligibleTargets(savedPublicKeys: [publicKey, otherKey, String(repeating: "o", count: 52)])
            case "cleared": manager.clear()
            default: manager.activate(identity: otherKey)
            }
            await sdk.resumeProcess()
            let subscription = try await proposal.value
            let snapshot = await sdk.snapshot()
            XCTAssertEqual(snapshot.proposedRequests.count, 1, change)
            XCTAssertEqual(manager.subscriptions, ["cleared", "identity"].contains(change) ? [] : [subscription], change)
            XCTAssertFalse(manager.isCreatingRequest, change)
        }
    }

    func testSubscriptionRevalidatesAfterIconUploadBeforeEnqueue() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.purple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let iconData = try XCTUnwrap(image.pngData())
        let optionKey = PublicPaykitService.lightningPaymentOptionEnabledKey
        let previousOption = UserDefaults.standard.object(forKey: optionKey)
        defer { UserDefaults.standard.set(previousOption, forKey: optionKey) }

        for change in ["unchanged", "expired", "removed", "unlinked", "unsupported", "endpoint", "cleared"] {
            UserDefaults.standard.set(true, forKey: optionKey)
            let clock = PaymentRequestTestClock(now)
            let sdk = PaymentRequestSdkMock(records: [])
            await sdk.configureRecipients(
                peers: [linkedPeer(counterparty: publicKey, state: .linked)],
                requestCapabilitiesByPublicKey: [publicKey: true]
            )
            try await sdk.setProposalResult(paymentRequestRecord(role: .payee))
            let manager = paymentRequestManager(sdk: sdk, clock: clock)
            await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
            let target = try XCTUnwrap(manager.eligibleTargets.first)
            await sdk.pauseNextUpload()
            let proposal = Task {
                try await manager.proposeSubscription(
                    PaykitSubscriptionDraft(amount: PaykitAmount(asset: .btc, atomic: 1000), name: "Support", description: "", frequency: .month,
                                            expiresAt: now.addingTimeInterval(60), iconData: iconData),
                    to: target
                )
            }
            try await waitUntil(before: proposal) { await sdk.uploadIsPaused() }
            switch change {
            case "expired": clock.advance(by: 60)
            case "removed": await manager.refreshEligibleTargets(savedPublicKeys: [])
            case "unlinked": await sdk.configureRecipients(peers: [], requestCapabilitiesByPublicKey: [publicKey: true])
            case "unsupported":
                await sdk.configureRecipients(
                    peers: [linkedPeer(counterparty: publicKey, state: .linked)],
                    requestCapabilitiesByPublicKey: [:]
                )
            case "endpoint": UserDefaults.standard.set(false, forKey: optionKey)
            case "cleared": manager.clear()
            default: break
            }
            await sdk.resumeUpload()
            do {
                _ = try await proposal.value
                XCTAssertEqual(change, "unchanged")
            } catch {
                XCTAssertNotEqual(change, "unchanged")
                XCTAssertEqual(error as? PaykitPaymentRequestError, change == "expired" ? .requestExpired : .requestUnavailable, change)
            }
            let snapshot = await sdk.snapshot()
            XCTAssertEqual(snapshot.uploadCount, 1, change)
            XCTAssertEqual(snapshot.proposedRequests.count, change == "unchanged" ? 1 : 0, change)
            XCTAssertEqual(manager.subscriptions.count, change == "unchanged" ? 1 : 0, change)
            XCTAssertFalse(manager.isCreatingRequest, change)
        }
    }

    func testOversizedCreatorProposalIsRejectedBeforeIconUploadOrEnqueue() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)

        for iconData in [nil, Data([0, 1, 2])] as [Data?] {
            do {
                _ = try await manager.proposeSubscription(
                    PaykitSubscriptionDraft(amount: PaykitAmount(asset: .btc, atomic: 1000),
                                            name: "Support",
                                            description: String(repeating: "💜", count: 256),
                                            frequency: .month,
                                            expiresAt: now.addingTimeInterval(60),
                                            iconData: iconData),
                    to: target
                )
                XCTFail("Oversized proposals must be rejected before external writes")
            } catch {
                XCTAssertEqual(error as? PaykitPaymentRequestError, .subscriptionTooLong)
            }
        }

        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.uploadCount, 0)
        XCTAssertTrue(snapshot.proposedRequests.isEmpty)
        XCTAssertTrue(manager.subscriptions.isEmpty)
        XCTAssertFalse(manager.isCreatingRequest)
    }

    func testProposalTooLargeForOneMessageAsksToShortenWhatTheUserWrote() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        let tooLarge: PaykitError = .Protocol(
            code: "message_too_large",
            context: "Private Application Message (1024 bytes) exceeds pubky-noise message size (1000 bytes)"
        )
        await sdk.setProposalError(tooLarge)
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)

        do {
            _ = try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: String(repeating: "💜", count: 256),
                                          expiresAt: now.addingTimeInterval(60)),
                to: target
            )
            XCTFail("A proposal that does not fit one message must not be created")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .noteTooLong)
        }
        do {
            _ = try await manager.proposeSubscription(
                PaykitSubscriptionDraft(amount: PaykitAmount(asset: .btc, atomic: 1000), name: "Support", description: "Monthly",
                                        frequency: .month, expiresAt: now.addingTimeInterval(60), iconData: nil),
                to: target
            )
            XCTFail("A subscription that does not fit one message must not be created")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .subscriptionTooLong)
        }

        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.proposedRequests.isEmpty)
        XCTAssertTrue(manager.historyRequests.isEmpty)
        XCTAssertTrue(manager.subscriptions.isEmpty)
        XCTAssertFalse(manager.isCreatingRequest)
    }

    func testOtherProposalProtocolErrorsAreNotReportedAsTooLong() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        let refusal: PaykitError = .Protocol(code: "protocol_error", context: "Invalid terms")
        await sdk.setProposalError(refusal)
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)

        do {
            _ = try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "Coffee", expiresAt: now.addingTimeInterval(60)),
                to: target
            )
            XCTFail("The SDK refusal must reach the caller")
        } catch {
            XCTAssertEqual(error as? PaykitError, refusal)
        }
    }

    func testCreatorPendingProposalCanBeDeletedButFixedEndProposalCannot() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let openEnded = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            role: .payee,
            expiresAt: timestamp(now.addingTimeInterval(60)),
            recurrence: PaymentRequestRecurrence(
                every: 1,
                unit: "month",
                startsAt: timestamp(now),
                anchor: timestamp(now),
                endsAt: nil
            )
        )))
        let fixedEnd = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            role: .payee,
            expiresAt: timestamp(now.addingTimeInterval(60)),
            recurrence: PaymentRequestRecurrence(
                every: 1,
                unit: "month",
                startsAt: timestamp(now),
                anchor: timestamp(now),
                endsAt: timestamp(now.addingTimeInterval(3600))
            )
        )))

        XCTAssertTrue(openEnded.canCancel(at: now))
        XCTAssertFalse(fixedEnd.canCancel(at: now))
    }

    func testEndedSubscriptionKeepsItsUnpaidPeriodAvailable() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: "2027-01-10T08:00:00Z"
        )
        let record = try paymentRequestRecord(
            state: .activeRecurring,
            recurrence: recurrence,
            lastEventAt: "2027-01-01T08:00:00Z"
        )
        let manager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [record]),
            clock: PaymentRequestTestClock(now)
        )

        await manager.refresh()

        XCTAssertTrue(try XCTUnwrap(manager.subscriptions.first).isExpired(at: now))
        XCTAssertEqual(manager.pendingRequests.first?.billingPeriod?.endsAt, recurrence.endsAt.flatMap(PaykitPaymentRequest.parseDate))
    }

    func testAcceptingSubscriptionSurfacesCurrentPeriodAndCancelRemovesIt() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(id: "recurring", recurrence: recurrence)])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refresh()

        let subscription = try XCTUnwrap(manager.subscriptions.first)
        let dueRequest = try await manager.accept(subscription)

        XCTAssertEqual(dueRequest?.paymentRequestId, "recurring")
        let request = try XCTUnwrap(dueRequest)
        XCTAssertFalse(request.requiresAcceptance)
        try await manager.prepareForPayment(request)
        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertTrue(manager.isApprovedForPayment(request))
        await manager.finishPayment(request)
        XCTAssertFalse(manager.isApprovedForPayment(request))
        try await manager.cancel(XCTUnwrap(manager.subscriptions.first))
        XCTAssertTrue(manager.subscriptions.isEmpty)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testSubscriptionClockOffsetSurfacesNextSubscriptionPeriodAndKeepsOneTimeRequestsOnRealTime() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let oneMonthLater = now.addingTimeInterval(31 * 24 * 60 * 60)
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-15T08:00:00Z",
            anchor: "2027-01-15T08:00:00Z",
            endsAt: nil
        )
        let firstPeriod = BillingPeriod(startsAt: "2027-01-15T08:00:00Z", endsAt: "2027-02-15T08:00:00Z")
        let records = try [
            paymentRequestRecord(
                id: "recurring",
                state: .activeRecurring,
                recurrence: recurrence,
                acceptedEventId: "accepted",
                paymentProofs: [paymentProofRecord(
                    endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                    kind: .lightning,
                    billingPeriod: firstPeriod
                )]
            ),
            paymentRequestRecord(id: "one-time", expiresAt: "2027-01-22T08:00:00Z"),
        ]

        let realTimeManager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: records),
            clock: PaymentRequestTestClock(now)
        )
        await realTimeManager.refresh()
        XCTAssertEqual(realTimeManager.pendingRequests.map(\.paymentRequestId), ["one-time"])

        let offsetManager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: records),
            clock: PaymentRequestTestClock(now),
            subscriptionClock: PaymentRequestTestClock(oneMonthLater)
        )
        await offsetManager.refresh()

        let renewal = try XCTUnwrap(offsetManager.pendingRequests.first { $0.paymentRequestId == "recurring" })
        XCTAssertEqual(renewal.billingPeriod?.sdkValue, BillingPeriod(startsAt: "2027-02-15T08:00:00Z", endsAt: "2027-03-15T08:00:00Z"))
        XCTAssertTrue(offsetManager.pendingRequests.contains { $0.paymentRequestId == "one-time" })
        let subscription = try XCTUnwrap(offsetManager.subscriptions.first)
        XCTAssertEqual(subscription.paidPeriods, [PaykitBillingPeriod(sdkPeriod: firstPeriod)])
        XCTAssertTrue(subscription.isActive(at: oneMonthLater))
    }

    func testSubscriptionClockOffsetKeepsProposedRecurrenceOnRealTime() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let oneMonthLater = now.addingTimeInterval(31 * 24 * 60 * 60)
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        try await sdk.setProposalResult(paymentRequestRecord(
            id: "creator-proposal",
            counterparty: publicKey,
            role: .payee
        ))
        let manager = paymentRequestManager(
            sdk: sdk,
            clock: PaymentRequestTestClock(now),
            subscriptionClock: PaymentRequestTestClock(oneMonthLater)
        )
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)
        var draft = PaykitSubscriptionDraft(
            amount: PaykitAmount(asset: .btc, atomic: 2000),
            name: "Tee Club",
            description: "",
            frequency: .month,
            expiresAt: now.addingTimeInterval(7 * 24 * 60 * 60),
            iconData: nil
        )

        draft.expiresAt = now.addingTimeInterval(-60)
        do {
            _ = try await manager.proposeSubscription(draft, to: target)
            XCTFail("A proposal that expired in real time must be refused")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestExpired)
        }

        draft.expiresAt = now.addingTimeInterval(7 * 24 * 60 * 60)
        _ = try await manager.proposeSubscription(draft, to: target)

        let snapshot = await sdk.snapshot()
        let proposed = try XCTUnwrap(snapshot.proposedRequests.first)
        XCTAssertEqual(proposed.recurrence?.startsAt, timestamp(now))
        XCTAssertEqual(proposed.recurrence?.anchor, timestamp(now))
    }

    func testReviewNamesTheFirstPeriodThatAcceptingPaysUnderTheClockOffset() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-02T08:00:30Z"))
        let oneMonthLater = now.addingTimeInterval(31 * 24 * 60 * 60)
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-02T08:00:00Z",
            anchor: "2027-01-02T08:00:00Z",
            endsAt: nil
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(recurrence: recurrence)))

        let reviewed = try XCTUnwrap(subscription.paymentDueOnAcceptance(at: oneMonthLater, acceptedAt: now))

        XCTAssertEqual(reviewed.billingPeriod?.sdkValue.startsAt, "2027-01-02T08:00:00Z")
        XCTAssertEqual(reviewed.billingPeriod?.sdkValue.endsAt, "2027-02-02T08:00:00Z")
    }

    func testAcceptingSubscriptionWithClockOffsetKeepsFirstPeriodDue() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-01T08:00:30Z"))
        let oneMonthLater = now.addingTimeInterval(31 * 24 * 60 * 60)
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(id: "recurring", recurrence: recurrence)])
        let manager = paymentRequestManager(
            sdk: sdk,
            clock: PaymentRequestTestClock(now),
            subscriptionClock: PaymentRequestTestClock(oneMonthLater)
        )
        await manager.refresh()

        let dueRequest = try await manager.accept(XCTUnwrap(manager.subscriptions.first))

        XCTAssertEqual(dueRequest?.billingPeriod?.sdkValue.startsAt, "2027-01-01T08:00:00Z")
        XCTAssertEqual(
            manager.pendingRequests.compactMap { $0.billingPeriod?.sdkValue.startsAt }.sorted(),
            ["2027-01-01T08:00:00Z", "2027-02-01T08:00:00Z"]
        )
    }

    func testInitialUsdtSubscriptionPaymentPreservesContextInsideSubscriptionSheet() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let originalPreference = settings.usdtPreference
        settings.usdtPreference = .enabled
        defer { settings.usdtPreference = originalPreference }
        let now = Date()
        let start = timestamp(now.addingTimeInterval(-60))
        let recurrence = PaymentRequestRecurrence(every: 1, unit: "month", startsAt: start, anchor: start, endsAt: nil)
        let endpoint = PublicPaykitService.Endpoint(
            methodId: .usdtArbitrum, value: "0x1111111111111111111111111111111111111111",
            min: nil, max: nil, rawPayload: ""
        )
        let record = try paymentRequestRecord(
            amount: "2", asset: "usd", conversion: .fixed(rates: [.init(asset: "usdt", value: "1")]),
            recurrence: recurrence, endpoints: [endpoint.methodId.rawValue]
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refresh()
        let dueRequest = try await manager.accept(XCTUnwrap(manager.subscriptions.first))
        let request = try XCTUnwrap(dueRequest)
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .subscription, data: nil)
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
        let context = ContactPaymentContext(
            publicKey: request.counterparty, incomingPaymentRequest: request,
            isInitialSubscriptionPayment: true, endpoints: [endpoint]
        )
        XCTAssertTrue(app.claimContactPaymentContext(context))
        app.paykitUsesUsdt = true
        let wallet = PaymentRequestSendWallet()
        let view = SubscriptionSheet(config: SubscriptionSheetItem(route: .payment(.amount)))
            .environment(manager)
            .environment(UsdtWalletManager(loadCredentials: { throw CancellationError() }))
            .environment(HwWalletManager())
            .environment(TrezorManager())
            .environmentObject(app)
            .environmentObject(wallet as WalletViewModel)
            .environmentObject(sheets)
            .environmentObject(NetworkMonitor())
            .environmentObject(settings)
            .environmentObject(TagManager())
            .environmentObject(PubkyProfileManager())
            .environmentObject(ActivityListViewModel())
            .environmentObject(ContactsManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(FeeEstimatesManager())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            ToastWindowManager.shared.hideToast()
        }
        try await waitUntil { wallet.selectedFeeRateSatsPerVByte != nil }
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(app.contactPaymentContext, context)
        XCTAssertTrue(app.paykitUsesUsdt)
        XCTAssertNil(wallet.sendAmountSats)
        XCTAssertEqual(try request.payment(using: app.paykitPaymentMethod).amount, PaykitAmount(asset: .usdt, atomic: 2_000_000))
        XCTAssertEqual(manager.subscriptions.first?.lifecycleState, .activeRecurring)
        XCTAssertTrue(manager.pendingRequests.contains(where: { $0.id == request.id }))

        window.rootViewController = UIHostingController(rootView: Color.clear)
        try await waitUntil { app.contactPaymentContext == nil }
        XCTAssertFalse(app.paykitUsesUsdt)
        XCTAssertNil(wallet.sendAmountSats)
    }

    func testSubscriptionPaymentCanBeReopenedForManualRetry() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let manager = try paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [paymentRequestRecord(state: .activeRecurring, recurrence: recurrence)]),
            clock: PaymentRequestTestClock(now)
        )
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        let retriedRequest = await manager.paymentRequestForRetry(request.id)
        XCTAssertEqual(retriedRequest, request)
        XCTAssertTrue(manager.requestPresentation(request))
        XCTAssertEqual(manager.requestedPresentationId, request.id)
    }

    func testAcceptedRequestPastProposalExpirationDoesNotRescheduleExpiration() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let record = try paymentRequestRecord(
            state: .accepted,
            expiresAt: timestamp(now.addingTimeInterval(-60))
        )
        let manager = paymentRequestManager(sdk: PaymentRequestSdkMock(records: [record]), clock: clock, acceptedRecords: [record])

        await manager.refresh()

        XCTAssertEqual(manager.pendingRequests.count, 1)
        let baseline = clock.invocationCount()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThan(clock.invocationCount() - baseline, 10)
        manager.clear()
    }

    func testAcceptingSubscriptionSelectsPeriodFromMatchingCounterpartyAndPath() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let first = try paymentRequestRecord(id: "shared", counterparty: "first", recurrence: recurrence)
        let second = try paymentRequestRecord(
            id: "shared",
            counterparty: "second",
            recurrence: recurrence
        )
        let manager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [first, second]),
            clock: PaymentRequestTestClock(now)
        )
        await manager.refresh()

        let subscription = try XCTUnwrap(manager.subscriptions.first { $0.counterparty == "second" })
        let acceptedRequest = try await manager.accept(subscription)
        let dueRequest = try XCTUnwrap(acceptedRequest)

        XCTAssertEqual(dueRequest.counterparty, "second")
    }

    func testOneTimeAcceptanceRequiresTheReviewedProposalStreamItem() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var record = try paymentRequestRecord()
        record.proposalStreamItemId = 41
        let reviewed = try XCTUnwrap(PaykitPaymentRequest(record: record, now: now))
        let sdk = PaymentRequestSdkMock(records: [record])
        let service = PaykitPaymentRequestService(sdk: sdk, now: { now })

        record.proposalStreamItemId = 42
        await sdk.setRecords([record])
        do {
            try await service.accept(reviewed)
            XCTFail("A replacement proposal must not receive the previous approval")
        } catch {}
        let rejected = await sdk.snapshot()
        XCTAssertTrue(rejected.acceptedRequests.isEmpty)

        let replacement = try XCTUnwrap(PaykitPaymentRequest(record: record, now: now))
        try await service.accept(replacement)
        let accepted = await sdk.snapshot()
        XCTAssertEqual(accepted.acceptedRequests.count, 1)
    }

    func testMissingOneTimeProposalCannotBeAccepted() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var record = try paymentRequestRecord()
        record.proposalStreamItemId = nil
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: now))
        let sdk = PaymentRequestSdkMock(records: [record])
        let service = PaykitPaymentRequestService(sdk: sdk, now: { now })

        do {
            try await service.accept(request)
            XCTFail("Acceptance requires the reviewed proposal")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
    }

    func testSubscriptionAcceptanceRequiresTheReviewedProposalStreamItem() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: "2027-01-01T08:00:00Z", anchor: "2027-01-01T08:00:00Z", endsAt: nil
        )
        var record = try paymentRequestRecord(recurrence: recurrence)
        record.proposalStreamItemId = 41
        let reviewed = try XCTUnwrap(PaykitSubscription(record: record))
        let sdk = PaymentRequestSdkMock(records: [record])
        let service = PaykitPaymentRequestService(sdk: sdk, now: { now })

        record.proposalStreamItemId = 42
        await sdk.setRecords([record])
        do {
            _ = try await service.accept(reviewed)
            XCTFail("A replacement subscription must require a new approval")
        } catch {}
        let rejected = await sdk.snapshot()
        XCTAssertTrue(rejected.acceptedRequests.isEmpty)

        let replacement = try XCTUnwrap(PaykitSubscription(record: record))
        _ = try await service.accept(replacement)
        let accepted = await sdk.snapshot()
        XCTAssertEqual(accepted.acceptedRequests.count, 1)
    }

    func testMissingSubscriptionProposalCannotBeAccepted() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: "2027-01-01T08:00:00Z", anchor: "2027-01-01T08:00:00Z", endsAt: nil
        )
        var record = try paymentRequestRecord(recurrence: recurrence)
        record.proposalStreamItemId = nil
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let sdk = PaymentRequestSdkMock(records: [record])
        let service = PaykitPaymentRequestService(sdk: sdk, now: { now })

        do {
            _ = try await service.accept(subscription)
            XCTFail("Acceptance requires the reviewed proposal")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
    }

    func testAcceptingSubscriptionRejectsTermsChangedAfterReview() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(recurrence: recurrence)])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refresh()
        let reviewedSubscription = try XCTUnwrap(manager.subscriptions.first)

        try await sdk.setRecords([paymentRequestRecord(amount: "0.002", recurrence: recurrence)])
        await manager.refresh()

        do {
            _ = try await manager.accept(reviewedSubscription)
            XCTFail("Expected changed subscription terms to require another review")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
    }

    func testDismissedSubscriptionPeriodStaysOutOfQueueAfterRefresh() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let manager = try paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [paymentRequestRecord(state: .activeRecurring, recurrence: recurrence)]),
            clock: PaymentRequestTestClock(now)
        )
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        XCTAssertTrue(manager.dismissSubscriptionPayment(request))
        XCTAssertTrue(manager.pendingRequests.isEmpty)

        await manager.refresh()

        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testFailedSubscriptionDismissalKeepsPeriodQueued() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: timestamp(now), anchor: timestamp(now), endsAt: nil
        )
        let store = PaymentRequestSubscriptionStateMemoryStore()
        let manager = try paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [paymentRequestRecord(state: .activeRecurring, recurrence: recurrence)]),
            clock: PaymentRequestTestClock(now),
            subscriptionStateStore: store
        )
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        manager.requestPresentation(request)
        store.shouldFailSave = true

        XCTAssertFalse(manager.dismissSubscriptionPayment(request))
        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertEqual(manager.requestedPresentationId, request.id)
        await manager.refresh()
        XCTAssertEqual(manager.pendingRequests, [request])

        store.shouldFailSave = false
        XCTAssertTrue(manager.dismissSubscriptionPayment(request))
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testSubscriptionStateLoadFailureLeavesIdentityInactiveUntilRetry() async throws {
        let subscriptionStore = PaymentRequestSubscriptionStateMemoryStore()
        subscriptionStore.shouldFailLoad = true
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(recurrence: recurrence)])
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(
                sdk: sdk,
                logWarning: { _ in }
            ),
            presentationStore: PaymentRequestPresentationMemoryStore(),
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: subscriptionStore,
            isAvailable: { true },
            logWarning: { _ in }
        )
        let identity = "pubky\(String(repeating: "z", count: 52))"

        manager.activate(identity: identity)
        await manager.refresh()

        XCTAssertTrue(manager.subscriptions.isEmpty)
        XCTAssertEqual(subscriptionStore.saveCallCount, 0)

        subscriptionStore.shouldFailLoad = false
        manager.activate(identity: identity)
        await manager.refresh()

        XCTAssertEqual(manager.subscriptions.count, 1)
        XCTAssertEqual(subscriptionStore.saveCallCount, 0)
    }

    func testSubscriptionDeadlinesExpireWithoutAnotherRefresh() async throws {
        let deadline = Date().addingTimeInterval(2)
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: timestamp(Date()), anchor: timestamp(Date()), endsAt: timestamp(deadline)
        )
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(id: "proposal-deadline", expiresAt: timestamp(deadline), recurrence: PaymentRequestRecurrence(
                every: 1, unit: "month", startsAt: timestamp(Date()), anchor: timestamp(Date()), endsAt: nil
            )),
            paymentRequestRecord(id: "schedule-end", recurrence: recurrence),
        ])
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: PaymentRequestPresentationMemoryStore(),
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: PaymentRequestSubscriptionStateMemoryStore(),
            isAvailable: { true },
            logWarning: { _ in }
        )
        manager.activate(identity: "pubky\(String(repeating: "z", count: 52))")
        await manager.refresh()
        XCTAssertEqual(manager.subscriptions.count, 2)
        XCTAssertNotNil(manager.subscriptionProposalForPresentation())

        try await waitUntil(timeout: .seconds(5)) {
            manager.subscriptions.allSatisfy { $0.lifecycleState == .proposalExpired }
        }
        XCTAssertNil(manager.subscriptionProposalForPresentation())
    }

    func testUnpaidSubscriptionDeadlineMovesToHistoryWithoutAnotherRefresh() async throws {
        let start = timestamp(Date())
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(
            state: .activeRecurring, paymentDeadline: .periodStart(seconds: 2),
            recurrence: PaymentRequestRecurrence(every: 1, unit: "month", startsAt: start, anchor: start, endsAt: nil),
            lastEventAt: start
        )])
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: PaymentRequestPresentationMemoryStore(),
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: PaymentRequestSubscriptionStateMemoryStore(),
            isAvailable: { true },
            logWarning: { _ in }
        )
        defer { manager.clear() }
        manager.activate(identity: "pubky\(String(repeating: "z", count: 52))")
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        try await waitUntil(timeout: .seconds(5)) { manager.pendingRequests.isEmpty }
        XCTAssertEqual(manager.historyRequests, [request])
    }

    func testCompletedSubscriptionPaymentAwaitingProofSubmissionIsNotOfferedAgain() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let record = try paymentRequestRecord(
            state: .activeRecurring, recurrence: recurrence
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.requests(through: now, acceptedAt: PaykitPreciseInstant(date: now)).first)
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(
            sdk: sdk,
            clock: PaymentRequestTestClock(now),
            completedPaymentProofKinds: [request.id: .lightning]
        )

        await manager.refresh(mode: .stored, forceFresh: true)

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertEqual(manager.historyRequests.first?.id, request.id)
        XCTAssertEqual(manager.historyRequests.first?.lifecycleState, .proofSubmitted)
        XCTAssertEqual(manager.historyRequests.first?.paymentProofKind, .lightning)
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.processCallCount, 0)
        XCTAssertEqual(snapshot.receiveCallCount, 0)
    }

    func testCompletedOneTimePaymentAwaitingProofSubmissionKeepsPaymentProofKind() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let record = try paymentRequestRecord(state: .accepted)
        let request = try XCTUnwrap(PaykitPaymentRequest(historyRecord: record, now: now))

        for proofKind in [PaykitPaymentProofKind.lightning, .onchain] {
            let manager = paymentRequestManager(
                sdk: PaymentRequestSdkMock(records: [record]),
                clock: PaymentRequestTestClock(now),
                completedPaymentProofKinds: [request.id: proofKind]
            )

            await manager.refresh()

            XCTAssertTrue(manager.pendingRequests.isEmpty)
            XCTAssertEqual(manager.historyRequests.first?.id, request.id)
            XCTAssertEqual(manager.historyRequests.first?.lifecycleState, .proofSubmitted)
            XCTAssertEqual(manager.historyRequests.first?.paymentProofKind, proofKind)
            let isAvailable = manager.pendingRequests.contains { $0.id == request.id } || manager.isApprovedForPayment(request)
            XCTAssertFalse(isAvailable)
            XCTAssertFalse(SendSheet.shouldDismissUnavailableRequest(
                root: .confirm, path: [], isSubmittingPayment: true, isAvailable: isAvailable
            ))
            for result in [SendRoute.pending(paymentHash: nil, retryRoute: .confirm, paymentRequest: nil), .success(paymentId: "payment")] {
                XCTAssertFalse(SendSheet.shouldDismissUnavailableRequest(
                    root: .confirm, path: [result], isSubmittingPayment: false, isAvailable: isAvailable
                ))
            }
        }
    }

    func testARequestHasEndedOnlyInAnEndStateOfPaykitWhileNothingPaysIt() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let states: [(PaymentRequestLifecycleState, hasEnded: Bool)] = [
            (.proofSubmitted, true), (.proposalExpired, true), (.rejected, true), (.canceled, true),
            (.proposed, false), (.accepted, false), (.recoveryRequired, false),
        ]
        for (state, hasEnded) in states {
            let record = try paymentRequestRecord(state: state)
            let id = PaykitPaymentRequest.ID(paymentRequestId: record.paymentRequestId, counterparty: record.counterparty)
            let clock = PaymentRequestTestClock(now)
            let idle = paymentRequestManager(sdk: PaymentRequestSdkMock(records: [record]), clock: clock)
            XCTAssertEqual(idle.endedRequestIds, [])
            await idle.refresh()
            XCTAssertEqual(idle.endedRequestIds, hasEnded ? [id] : [], "\(state)")

            let paying = paymentRequestManager(
                sdk: PaymentRequestSdkMock(records: [record]), clock: clock, inFlightPaymentRequestIds: [id]
            )
            await paying.refresh()
            XCTAssertEqual(paying.endedRequestIds, [], "\(state)")

            // Shown as paid, but its proof is not delivered yet
            let paidHere = paymentRequestManager(
                sdk: PaymentRequestSdkMock(records: [record]), clock: clock, completedPaymentProofKinds: [id: .lightning]
            )
            await paidHere.refresh()
            XCTAssertEqual(paidHere.endedRequestIds, [], "\(state)")
        }
    }

    func testOneTimeHistoryKeepsPaymentProofKind() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let cases: [(PublicPaykitService.MethodId, PaykitPaymentProofKind)] = [
            (.bitcoinLightningBolt11, .lightning),
            (.regtestOnchainP2wpkh, .onchain),
        ]

        for (method, proofKind) in cases {
            let proof = try paymentProofRecord(endpoint: method.rawValue, kind: proofKind)
            let record = try paymentRequestRecord(
                state: .proofSubmitted,
                endpoints: [method.rawValue],
                paymentProofs: [proof]
            )
            let request = try XCTUnwrap(PaykitPaymentRequest(historyRecord: record, now: now))

            XCTAssertEqual(request.paymentProofKind, proofKind)
        }
    }

    func testDeadlineSubscriptionsPreserveHistoryAndEnforceEachPaymentDeadline() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: "2027-01-01T08:00:00Z", anchor: "2027-01-01T08:00:00Z", endsAt: nil
        )
        let proof = try paymentProofRecord(
            endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning,
            billingPeriod: BillingPeriod(startsAt: "2027-01-01T08:00:00Z", endsAt: "2027-02-01T08:00:00Z")
        )
        let records = try [PaymentRequestLocalRole.payer, .payee].map { (role: PaymentRequestLocalRole) in
            try paymentRequestRecord(
                id: "deadline-\(role)", state: .activeRecurring, role: role,
                paymentDeadline: .periodStart(seconds: 3600), recurrence: recurrence, paymentProofs: [proof]
            )
        }
        let center = PaykitSubscriptionNotificationCenterMock()
        let scheduler = PaykitSubscriptionNotificationScheduler(center: center)
        let sdk = PaymentRequestSdkMock(records: records)
        let manager = paymentRequestManager(
            sdk: sdk, clock: PaymentRequestTestClock(now)
        )

        await manager.refresh()

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        let payerSubscription = try XCTUnwrap(manager.subscriptions.first { $0.isPayer })
        let unpaid = try XCTUnwrap(payerSubscription.paymentDueOnAcceptance(at: now))
        XCTAssertFalse(try unpaid.payment(using: .bitcoinLightningBolt11, at: now).isValid(at: now))
        XCTAssertTrue(unpaid.isPaymentDeadlineExpired(at: now))
        XCTAssertEqual(unpaid.paymentDeadline?.timestamp, "2027-02-01T09:00:00Z")
        XCTAssertEqual(manager.subscriptions.count, 2)
        for subscription in manager.subscriptions {
            XCTAssertEqual(subscription.paidPeriods.count, 1)
            XCTAssertTrue(subscription.canCancel(at: now))
            if subscription.isPayer {
                XCTAssertNotNil(subscription.paymentDueOnAcceptance(at: now))
            }
        }
        let paid = try XCTUnwrap(manager.historyRequests.first { $0.lifecycleState == .proofSubmitted })
        XCTAssertEqual(manager.historyRequests.count, 2)
        XCTAssertTrue(manager.historyRequests.contains { $0.id == unpaid.id && $0.isExpired(at: now) })
        XCTAssertEqual(paid.lifecycleState, .proofSubmitted)
        XCTAssertEqual(paid.paymentProofKind, .lightning)
        XCTAssertEqual(subscriptionPayments(subscription: payerSubscription, history: manager.historyRequests), [paid])
        let creatorSubscription = try XCTUnwrap(manager.subscriptions.first { $0.isCreatedByUser })
        let received = subscriptionPayments(subscription: creatorSubscription, history: manager.historyRequests)
        XCTAssertEqual(received, creatorSubscription.receivedPaymentRequests())
        XCTAssertEqual(received.count, 1)
        await scheduler.synchronize(
            manager.subscriptions,
            acceptedAt: Dictionary(uniqueKeysWithValues: manager.subscriptions.map { ($0.id, PaykitPreciseInstant(date: now)) }),
            pendingRequestIds: [], payerIdentity: "payer", notificationsEnabled: true, now: now
        )
        let pendingNotifications = await center.pendingIdentifiers
        XCTAssertFalse(pendingNotifications.isEmpty)
        try await sdk.setRecords([paymentRequestRecord(
            id: "deadline-\(PaymentRequestLocalRole.payer)", state: .canceled,
            paymentDeadline: .periodStart(seconds: 3600), recurrence: recurrence,
            lastEventAt: "2027-01-02T08:00:00Z", paymentProofs: [proof]
        )])
        await manager.refresh()
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.historyRequests.map(\.id), [paid.id], "Cancellation must not generate unpaid periods")
    }

    func testInFlightSubscriptionPaymentIsNotOfferedOrMarkedPaid() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let record = try paymentRequestRecord(state: .activeRecurring, recurrence: recurrence)
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.paymentDueOnAcceptance(at: now))
        let manager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [record]),
            clock: PaymentRequestTestClock(now),
            inFlightPaymentRequestIds: [request.id]
        )

        await manager.refresh()

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertTrue(manager.historyRequests.isEmpty)
    }

    func testSubscriptionCannotBeCanceledWhilePaymentProofIsPending() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let record = try paymentRequestRecord(state: .activeRecurring, recurrence: recurrence)
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.paymentDueOnAcceptance(at: now))
        let manager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [record]),
            clock: PaymentRequestTestClock(now),
            protectedRequestIdsForSubscriptionCancellation: [request.id]
        )

        await manager.refresh()
        do {
            try await manager.cancel(XCTUnwrap(manager.subscriptions.first))
            XCTFail("Expected cancellation to wait for the pending proof")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .operationInProgress)
        }

        XCTAssertEqual(manager.subscriptions.count, 1)
    }

    func testSubscriptionCancellationBlocksPaymentAuthorizationAndDoesNotUseStaleIdentityAfterClear() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let record = try paymentRequestRecord(state: .activeRecurring, recurrence: recurrence)
        let sdk = PaymentRequestSdkMock(records: [record])
        let gate = PaymentProofProtectionGate()
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, now: { now }, logWarning: { _ in }),
            presentationStore: PaymentRequestPresentationMemoryStore(),
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: PaymentRequestSubscriptionStateMemoryStore(),
            protectedRequestIdsForSubscriptionCancellation: { _, _ in await gate.wait() },
            now: { now },
            isAvailable: { true },
            logWarning: { _ in }
        )
        manager.activate(identity: "pubky\(String(repeating: "z", count: 52))")
        await manager.refresh()
        let subscription = try XCTUnwrap(manager.subscriptions.first)

        let request = try XCTUnwrap(manager.pendingRequests.first)
        try await manager.prepareForPayment(request)
        XCTAssertTrue(manager.isApprovedForPayment(request))
        let cancellation = Task { try await manager.cancel(subscription) }
        try await waitUntil { await gate.isWaiting }
        do {
            try await manager.ensurePaymentAllowed(request)
            XCTFail("A cancellation already in progress must prevent payment submission")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        manager.clear()
        manager.activate(identity: "pubky\(String(repeating: "a", count: 52))")
        await gate.resume()
        try await cancellation.value

        let remainingRecords = await sdk.paymentRequests()
        XCTAssertEqual(remainingRecords.count, 1)
    }

    func testExpiredSubscriptionEndDateFallsBackToLastPaidPeriod() throws {
        let firstPeriod = BillingPeriod(startsAt: "2027-01-01T08:00:00Z", endsAt: "2027-02-01T08:00:00Z")
        let secondPeriod = BillingPeriod(startsAt: "2027-02-01T08:00:00Z", endsAt: "2027-03-01T08:00:00Z")
        var second = try paymentProofRecord(
            endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning,
            billingPeriod: secondPeriod
        )
        second.eventId = "850e8400-e29b-41d4-a716-446655440000"
        let first = try paymentProofRecord(
            endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning,
            billingPeriod: firstPeriod
        )
        let openEnded = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .activeRecurring,
            role: .payee,
            recurrence: PaymentRequestRecurrence(
                every: 1,
                unit: "month",
                startsAt: firstPeriod.startsAt,
                anchor: firstPeriod.startsAt,
                endsAt: nil
            ),
            paymentProofs: [first, second]
        )))

        XCTAssertEqual(
            subscriptionEndDate(subscription: openEnded),
            ISO8601DateFormatter().date(from: "2027-03-01T08:00:00Z")
        )
    }

    func testSubscriptionEndDatePrefersItsOwnEndDateOverPaidPeriods() throws {
        let period = BillingPeriod(startsAt: "2027-01-01T08:00:00Z", endsAt: "2027-02-01T08:00:00Z")
        let proof = try paymentProofRecord(
            endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
            kind: .lightning,
            billingPeriod: period
        )
        let fixedEnd = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .activeRecurring,
            role: .payee,
            recurrence: PaymentRequestRecurrence(
                every: 1,
                unit: "month",
                startsAt: period.startsAt,
                anchor: period.startsAt,
                endsAt: "2027-06-01T08:00:00Z"
            ),
            paymentProofs: [proof]
        )))

        XCTAssertEqual(
            subscriptionEndDate(subscription: fixedEnd),
            ISO8601DateFormatter().date(from: "2027-06-01T08:00:00Z")
        )
    }

    private func canceledSubscription(
        paid: Bool,
        endsAt: String? = nil,
        role: PaymentRequestLocalRole = .payer
    ) throws -> PaykitSubscription {
        let period = BillingPeriod(startsAt: "2027-01-01T08:00:00Z", endsAt: "2027-02-01T08:00:00Z")
        return try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .canceled,
            role: role,
            amount: "0.000012",
            recurrence: PaymentRequestRecurrence(
                every: 1,
                unit: "month",
                startsAt: period.startsAt,
                anchor: period.startsAt,
                endsAt: endsAt
            ),
            paymentProofs: paid ? [paymentProofRecord(
                endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                kind: .lightning,
                billingPeriod: period
            )] : []
        )))
    }

    func testCanceledSubscriptionStaysActiveUntilItsPaidPeriodEnds() throws {
        let canceled = try canceledSubscription(paid: true)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let paidThrough = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-01T08:00:00Z"))
        let expiresDate = t("subscriptions__expires_date", variables: ["date": paidThrough.formatted(.dateTime.month(.wide).day())])

        XCTAssertEqual(canceled.statusLabel(at: now), t("subscriptions__active"))
        XCTAssertEqual(canceled.rowSubtitle(at: now), expiresDate)
        XCTAssertEqual(canceled.timingTitle(at: now), t("subscriptions__expires"))
        XCTAssertTrue(canceled.showsTiming(at: now))
        XCTAssertFalse(canceled.canCancel(at: now))

        XCTAssertEqual(canceled.statusLabel(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(canceled.rowSubtitle(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(canceled.timingTitle(at: paidThrough), t("subscriptions__expired"))
    }

    func testCanceledSubscriptionMovesFromActiveToExpiredSectionAtThePaidThroughDate() throws {
        let canceled = try canceledSubscription(paid: true)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let paidThrough = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-01T08:00:00Z"))

        var sections = subscriptionSections(subscriptions: [canceled], now: now)
        XCTAssertEqual(sections.active.map(\.id), [canceled.id])
        XCTAssertTrue(sections.expired.isEmpty)
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [canceled], now: now).first?.atomic, 1200)

        sections = subscriptionSections(subscriptions: [canceled], now: paidThrough)
        XCTAssertTrue(sections.active.isEmpty)
        XCTAssertEqual(sections.expired.map(\.id), [canceled.id])
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [canceled], now: paidThrough).first?.atomic, 0)
    }

    func testCanceledSubscriptionEndsAtItsLastPaidPeriodWhateverItsFixedEndDate() throws {
        let canceled = try canceledSubscription(paid: true, endsAt: "2027-06-01T08:00:00Z")
        let beforePaidThrough = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let paidThrough = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-01T08:00:00Z"))

        XCTAssertEqual(subscriptionEndDate(subscription: canceled), paidThrough)
        XCTAssertEqual(canceled.statusLabel(at: beforePaidThrough), t("subscriptions__active"))
        XCTAssertEqual(canceled.timingTitle(at: beforePaidThrough), t("subscriptions__expires"))
        XCTAssertEqual(subscriptionNextTransitionDate(subscriptions: [canceled], now: beforePaidThrough), paidThrough)

        XCTAssertEqual(canceled.statusLabel(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(canceled.timingTitle(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(
            canceled.rowSubtitle(at: paidThrough),
            t("subscriptions__expires_date", variables: ["date": paidThrough.formatted(.dateTime.month(.wide).day())])
        )
        XCTAssertTrue(subscriptionSections(subscriptions: [canceled], now: paidThrough).active.isEmpty)
        XCTAssertEqual(subscriptionSections(subscriptions: [canceled], now: paidThrough).expired.map(\.id), [canceled.id])
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [canceled], now: paidThrough).first?.atomic, 0)
    }

    func testCanceledSubscriptionCreatedByTheUserStaysCreatedUntilPaidThroughThenExpires() throws {
        let canceled = try canceledSubscription(paid: true, role: .payee)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let paidThrough = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-01T08:00:00Z"))
        let expiresDate = t("subscriptions__expires_date", variables: ["date": paidThrough.formatted(.dateTime.month(.wide).day())])

        var sections = subscriptionSections(subscriptions: [canceled], now: now)
        XCTAssertEqual(sections.created.map(\.id), [canceled.id])
        XCTAssertTrue(sections.active.isEmpty)
        XCTAssertTrue(sections.expired.isEmpty)
        XCTAssertEqual(canceled.statusLabel(at: now), t("subscriptions__active"))
        XCTAssertEqual(canceled.rowSubtitle(at: now), expiresDate)
        XCTAssertEqual(canceled.timingTitle(at: now), t("subscriptions__expires"))
        XCTAssertEqual(subscriptionNextTransitionDate(subscriptions: [canceled], now: now), paidThrough)
        XCTAssertEqual(subscriptionMonthlyCosts(subscriptions: [canceled], now: now).first?.atomic, 0)
        XCTAssertFalse(canceled.canCancel(at: now))

        sections = subscriptionSections(subscriptions: [canceled], now: paidThrough)
        XCTAssertTrue(sections.created.isEmpty)
        XCTAssertTrue(sections.active.isEmpty)
        XCTAssertEqual(sections.expired.map(\.id), [canceled.id])
        XCTAssertEqual(canceled.statusLabel(at: paidThrough), t("subscriptions__expired"))
        XCTAssertEqual(canceled.timingTitle(at: paidThrough), t("subscriptions__expired"))
    }

    func testCanceledCreatorSubscriptionWithoutPaymentsStaysUnlisted() throws {
        let canceled = try canceledSubscription(paid: false, role: .payee)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))

        let sections = subscriptionSections(subscriptions: [canceled], now: now)
        XCTAssertTrue(sections.created.isEmpty)
        XCTAssertTrue(sections.active.isEmpty)
        XCTAssertTrue(sections.expired.isEmpty)
    }

    func testCanceledSubscriptionTimerFlipsAtThePaidThroughDate() throws {
        let canceled = try canceledSubscription(paid: true)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))

        XCTAssertEqual(
            subscriptionNextTransitionDate(subscriptions: [canceled], now: now),
            ISO8601DateFormatter().date(from: "2027-02-01T08:00:00Z")
        )
    }

    func testCanceledSubscriptionWithoutPaidPeriodIsExpiredWithoutEndDate() throws {
        let canceled = try canceledSubscription(paid: false)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))

        XCTAssertNil(subscriptionEndDate(subscription: canceled))
        XCTAssertFalse(canceled.showsTiming(at: now))
        XCTAssertEqual(canceled.statusLabel(at: now), t("subscriptions__expired"))
        XCTAssertEqual(canceled.rowSubtitle(at: now), t("subscriptions__expired"))
        XCTAssertNil(subscriptionNextTransitionDate(subscriptions: [canceled], now: now))
    }

    func testRejectedSubscriptionWithFutureEndDateStaysExpired() throws {
        let rejected = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .rejected,
            recurrence: PaymentRequestRecurrence(
                every: 1,
                unit: "month",
                startsAt: "2027-01-01T08:00:00Z",
                anchor: "2027-01-01T08:00:00Z",
                endsAt: "2027-06-01T08:00:00Z"
            )
        )))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))

        XCTAssertEqual(rejected.statusLabel(at: now), t("subscriptions__expired"))
        XCTAssertEqual(rejected.timingTitle(at: now), t("subscriptions__expired"))
    }

    func testActiveAndEndedSubscriptionsKeepTheirStatusAndTiming() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        func subscription(endsAt: String?) throws -> PaykitSubscription {
            try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
                state: .activeRecurring,
                recurrence: PaymentRequestRecurrence(
                    every: 1,
                    unit: "month",
                    startsAt: "2027-01-01T08:00:00Z",
                    anchor: "2027-01-01T08:00:00Z",
                    endsAt: endsAt
                )
            )))
        }
        let openEnded = try subscription(endsAt: nil)
        let fixedEnd = try subscription(endsAt: "2027-06-01T08:00:00Z")
        let ended = try subscription(endsAt: "2027-01-10T08:00:00Z")

        XCTAssertEqual(openEnded.statusLabel(at: now), t("subscriptions__active"))
        XCTAssertEqual(openEnded.timingTitle(at: now), t("subscriptions__renews"))
        XCTAssertEqual(fixedEnd.timingTitle(at: now), t("subscriptions__expires"))
        XCTAssertEqual(ended.statusLabel(at: now), t("subscriptions__expired"))
        XCTAssertEqual(ended.timingTitle(at: now), t("subscriptions__expired"))
    }

    func testActiveSubscriptionTransitionUsesNextPeriodBoundary() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let weekly = PaymentRequestRecurrence(
            every: 1,
            unit: "week",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let yearly = PaymentRequestRecurrence(
            every: 1,
            unit: "year",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let weeklySubscription = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(state: .activeRecurring, recurrence: weekly)))
        let yearlySubscription = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(state: .activeRecurring, recurrence: yearly)))

        XCTAssertEqual(
            subscriptionNextTransitionDate(subscriptions: [weeklySubscription], now: now),
            ISO8601DateFormatter().date(from: "2027-01-22T08:00:00Z")
        )
        XCTAssertEqual(
            subscriptionNextTransitionDate(subscriptions: [yearlySubscription], now: now),
            ISO8601DateFormatter().date(from: "2028-01-01T08:00:00Z")
        )
    }

    func testMonthlySubscriptionCostNormalizesRecurrenceFrequencies() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let cases: [(unit: String, every: UInt32, amount: String, expectedSats: Int)] = [
            ("day", 1, "0.000012", 36500),
            ("week", 1, "0.000012", 5200),
            ("month", 1, "0.000012", 1200),
            ("month", 2, "0.000012", 600),
            ("year", 1, "0.000012", 100),
        ]

        for testCase in cases {
            let recurrence = PaymentRequestRecurrence(
                every: testCase.every,
                unit: testCase.unit,
                startsAt: "2027-01-01T08:00:00Z",
                anchor: "2027-01-01T08:00:00Z",
                endsAt: nil
            )
            let subscription = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
                state: .activeRecurring,
                amount: testCase.amount,
                recurrence: recurrence
            )))

            XCTAssertEqual(
                try Int(clamping: XCTUnwrap(subscriptionMonthlyCosts(subscriptions: [subscription], now: now).first?.atomic)),
                testCase.expectedSats,
                "Unexpected monthly cost for every \(testCase.every) \(testCase.unit)"
            )
        }

        let lowCostYearlySubscriptions = try (0 ..< 3).map { index in
            try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
                id: "low-cost-\(index)",
                state: .activeRecurring,
                amount: "0.0000001",
                recurrence: PaymentRequestRecurrence(
                    every: 1,
                    unit: "year",
                    startsAt: "2027-01-01T08:00:00Z",
                    anchor: "2027-01-01T08:00:00Z",
                    endsAt: nil
                )
            )))
        }
        XCTAssertEqual(try Int(clamping: XCTUnwrap(subscriptionMonthlyCosts(subscriptions: lowCostYearlySubscriptions, now: now).first?.atomic)), 3)
    }

    func testMonthlySubscriptionCostIncludesPaidActiveSubscriptionsOnly() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let paidPeriod = BillingPeriod(
            startsAt: "2027-01-01T08:00:00Z",
            endsAt: "2027-02-01T08:00:00Z"
        )
        let paidActive = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .activeRecurring,
            amount: "0.000012",
            recurrence: recurrence,
            paymentProofs: [paymentProofRecord(
                endpoint: PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                kind: .lightning,
                billingPeriod: paidPeriod
            )]
        )))
        let canceled = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .canceled,
            amount: "0.000012",
            recurrence: recurrence
        )))
        let proposed = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            state: .proposed,
            amount: "0.000012",
            recurrence: recurrence
        )))

        XCTAssertEqual(
            try Int(clamping: XCTUnwrap(subscriptionMonthlyCosts(subscriptions: [paidActive, canceled, proposed], now: now).first?.atomic)),
            1200
        )
    }

    func testCommittedSubscriptionAcceptanceSurvivesImmediateRefreshFailure() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(id: "recurring", recurrence: recurrence)])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refresh()
        await sdk.setReceiveError(.receive)

        let request = try await manager.accept(XCTUnwrap(manager.subscriptions.first))

        XCTAssertEqual(manager.subscriptions.first?.lifecycleState, .activeRecurring)
        XCTAssertEqual(request, manager.pendingRequests.first)
    }

    func testSubscriptionAcceptanceCompletionAfterClearDoesNotRepopulateManager() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(id: "recurring", recurrence: recurrence)])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refresh()
        await sdk.pauseNextAccept()

        let acceptance = Task {
            try await manager.accept(XCTUnwrap(manager.subscriptions.first))
        }
        try await waitUntil { await sdk.acceptIsPaused() }
        manager.clear()
        await sdk.resumeAccept()

        let dueRequest = try await acceptance.value
        XCTAssertNil(dueRequest)
        XCTAssertTrue(manager.subscriptions.isEmpty)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testMonthlyRecurrenceKeepsAnchorDayAfterShortMonth() throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-31T08:00:00Z",
            anchor: "2027-01-31T08:00:00Z",
            endsAt: nil
        )
        let schedule = try XCTUnwrap(PaykitSubscriptionRecurrence(recurrence))
        let acceptedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-31T08:00:00Z"))
        let through = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-03-15T08:00:00Z"))

        let periods = schedule.periods(through: through, acceptedAt: PaykitPreciseInstant(date: acceptedAt))

        XCTAssertEqual(periods.count, 2)
        XCTAssertEqual(periods[0].endsAt, try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-02-28T08:00:00Z")))
        XCTAssertEqual(periods[1].endsAt, try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-03-31T08:00:00Z")))
    }

    func testRecurrenceUsesFirstAnchorBoundaryAfterStart() throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-15T08:00:00Z",
            endsAt: nil
        )
        let schedule = try XCTUnwrap(PaykitSubscriptionRecurrence(recurrence))
        let acceptedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-01T08:00:00Z"))
        let through = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-10T08:00:00Z"))

        let period = try XCTUnwrap(
            schedule.periods(through: through, acceptedAt: PaykitPreciseInstant(date: acceptedAt)).first
        )

        XCTAssertEqual(period.startsAt, acceptedAt)
        XCTAssertEqual(period.endsAt, try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")))
    }

    func testTravelAndDaylightSavingChangesPreserveUTCBillingReminders() async throws {
        let original = NSTimeZone.default
        defer { NSTimeZone.default = original }
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-03-13T09:00:00Z"))
        let expected = try [
            XCTUnwrap(ISO8601DateFormatter().date(from: "2027-03-14T08:00:00Z")),
            XCTUnwrap(ISO8601DateFormatter().date(from: "2027-03-15T08:00:00Z")),
        ]
        for zone in ["America/New_York", "Pacific/Kiritimati", "Pacific/Pago_Pago"] {
            NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: zone))
            let recurrence = PaymentRequestRecurrence(
                every: 1, unit: "day", startsAt: "2027-03-13T08:00:00Z",
                anchor: "2027-03-13T08:00:00Z", endsAt: "2027-03-16T08:00:00Z"
            )
            let subscription = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
                state: .activeRecurring, recurrence: recurrence
            )))
            let periods = subscription.recurrence.upcomingPeriods(after: now, limit: 2)
            XCTAssertEqual(periods.map(\.startsAt), expected, zone)
            let center = PaykitSubscriptionNotificationCenterMock()
            let scheduler = PaykitSubscriptionNotificationScheduler(center: center)
            let identifier = PaykitSubscriptionNotificationIdentifier.identifier(
                identity: "pubky_test", subscription: subscription, period: periods[0]
            )
            try await center.add(UNNotificationRequest(
                identifier: identifier, content: UNMutableNotificationContent(),
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 60, repeats: false)
            ))

            for clock in [now, now.addingTimeInterval(-3600)] {
                await scheduler.synchronize(
                    [subscription], acceptedAt: [subscription.id: PaykitPreciseInstant(date: now)], pendingRequestIds: [],
                    payerIdentity: "pubky_test", notificationsEnabled: true, now: clock
                )
                let requests = await center.pendingNotificationRequests()
                let request = try XCTUnwrap(requests.first { $0.identifier == identifier })
                let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
                XCTAssertEqual(trigger.dateComponents.timeZone?.secondsFromGMT(), 0)
                XCTAssertEqual(trigger.dateComponents.date, expected[0], zone)
                XCTAssertFalse(trigger.repeats)
            }
        }
    }

    func testRecurrenceReturnsConsecutiveUpcomingPeriods() throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "week",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let schedule = try XCTUnwrap(PaykitSubscriptionRecurrence(recurrence))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-02T08:00:00Z"))

        let periods = schedule.upcomingPeriods(after: now, limit: 3)

        XCTAssertEqual(periods.map(\.startsAt), try [
            XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-08T08:00:00Z")),
            XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")),
            XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-22T08:00:00Z")),
        ])
    }

    func testOldDailyRecurrenceFindsNextPeriodDirectly() throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "day",
            startsAt: "2020-01-01T08:00:00Z",
            anchor: "2020-01-01T08:00:00Z",
            endsAt: nil
        )
        let schedule = try XCTUnwrap(PaykitSubscriptionRecurrence(recurrence))
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-14T12:00:00Z"))

        let period = try XCTUnwrap(schedule.nextPeriod(after: date))

        XCTAssertEqual(period.startsAt, try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")))
        XCTAssertEqual(period.endsAt, try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-16T08:00:00Z")))
    }

    func testRecurrencePreservesNanosecondBillingBoundaries() throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "day",
            startsAt: "2027-01-01T08:00:00.123100Z",
            anchor: "2027-01-01T08:00:00.123900Z",
            endsAt: nil
        )
        let schedule = try XCTUnwrap(PaykitSubscriptionRecurrence(recurrence))
        let through = try XCTUnwrap(PaykitPaymentRequest.parseDate("2027-01-01T08:00:01Z"))
        let acceptedAt = try XCTUnwrap(PaykitPaymentRequest.parseDate("2027-01-01T08:00:00Z"))

        let period = try XCTUnwrap(
            schedule.periods(through: through, acceptedAt: PaykitPreciseInstant(date: acceptedAt)).first
        )

        XCTAssertEqual(period.sdkValue.startsAt, "2027-01-01T08:00:00.123100Z")
        XCTAssertEqual(period.sdkValue.endsAt, "2027-01-01T08:00:00.123900Z")
    }

    func testSubscriptionTimestampsPreserveFractionalOffset() throws {
        let startsAt = "2027-01-01T08:00:00.500+01:00"
        let endsAt = "2027-02-01T08:00:00.500+01:00"
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: startsAt,
            anchor: startsAt,
            endsAt: nil
        )
        let schedule = try XCTUnwrap(PaykitSubscriptionRecurrence(recurrence))
        let expectedStart = try XCTUnwrap(PaykitPaymentRequest.parseDate("2027-01-01T07:00:00.500Z"))
        let period = try XCTUnwrap(PaykitBillingPeriod(sdkPeriod: BillingPeriod(startsAt: startsAt, endsAt: endsAt)))

        XCTAssertEqual(schedule.startsAt.timeIntervalSince1970, expectedStart.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(period.startsAt.timeIntervalSince1970, expectedStart.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(period.sdkValue.startsAt, startsAt)
    }

    func testSubscriptionTimestampUsesCanonicalInstantPrecision() {
        XCTAssertEqual(PaykitSubscriptionTimestamp.canonical("2027-01-01T08:00:00.1Z"), "2027-01-01T08:00:00.100Z")
        XCTAssertEqual(PaykitSubscriptionTimestamp.canonical("2027-01-01T08:00:00.1000Z"), "2027-01-01T08:00:00.100Z")
        XCTAssertEqual(
            PaykitSubscriptionTimestamp.canonical("2027-01-01T08:00:00.123456789Z"),
            "2027-01-01T08:00:00.123456789Z"
        )
    }

    func testRecurrenceDoesNotInventPeriodWhenAnchorSearchExceedsLimit() throws {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "day",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2077-01-01T08:00:00Z",
            endsAt: nil
        )
        let schedule = try XCTUnwrap(PaykitSubscriptionRecurrence(recurrence))
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-01T08:00:00Z"))

        XCTAssertTrue(schedule.periods(through: start, acceptedAt: PaykitPreciseInstant(date: start)).isEmpty)
        XCTAssertFalse(schedule.canMaterializePeriods)
    }

    func testRecurringProposalRejectsMalformedExpiryAndDisablesUnsupportedPaymentDetails() async throws {
        let expiration = Date(timeIntervalSince1970: 1_800_000_000)
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let endedRecurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: timestamp(expiration)
        )
        let manager = try paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [
                paymentRequestRecord(id: "malformed", expiresAt: "not-a-timestamp", recurrence: recurrence),
                paymentRequestRecord(id: "deadline", paymentDeadline: .periodStart(seconds: 3600), recurrence: recurrence),
                paymentRequestRecord(id: "unsupported", recurrence: recurrence, endpoints: ["btc-unsupported-method"]),
                paymentRequestRecord(id: "ended", recurrence: endedRecurrence),
            ]),
            clock: PaymentRequestTestClock(expiration)
        )

        await manager.refresh()

        let deadlineSubscription = try XCTUnwrap(manager.subscriptions.first { $0.paymentRequestId == "deadline" })
        let subscription = try XCTUnwrap(manager.subscriptions.first { $0.paymentRequestId == "unsupported" })
        XCTAssertFalse(subscription.isProposalActionable(at: expiration))
        XCTAssertTrue(deadlineSubscription.isProposalActionable(at: expiration))
        XCTAssertNotNil(deadlineSubscription.paymentDueOnAcceptance(at: expiration))
        XCTAssertEqual(manager.subscriptionProposalForPresentation()?.id, deadlineSubscription.id)
        _ = try await manager.accept(deadlineSubscription)
        XCTAssertEqual(
            manager.subscriptions.first { $0.paymentRequestId == "ended" }?.lifecycleState,
            .proposalExpired
        )
        XCTAssertFalse(manager.subscriptions.first { $0.paymentRequestId == "ended" }?.isProposalActionable(at: expiration) ?? true)

        let expiring = try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            id: "expiring",
            expiresAt: timestamp(expiration),
            recurrence: recurrence
        )))
        XCTAssertEqual(expiring.withExpiredLifecycle(at: expiration).lifecycleState, .proposalExpired)
    }

    func testRefreshRejectsAmountsOutsideTheAppPaymentRange() async throws {
        let records = try [
            paymentRequestRecord(id: "one-sat", amount: "0.00000001"),
            paymentRequestRecord(id: "millisatoshi-safe-max", amount: "184467440.73709551"),
            paymentRequestRecord(id: "millisatoshi-overflow", amount: "184467440.73709552"),
            paymentRequestRecord(id: "int-max", amount: "92233720368.54775807"),
            paymentRequestRecord(id: "int-overflow", amount: "92233720368.54775808"),
            paymentRequestRecord(id: "uint64-max", amount: "184467440737.09551615"),
            paymentRequestRecord(id: "uint64-overflow", amount: "184467440737.09551616"),
        ]
        let manager = paymentRequestManager(sdk: PaymentRequestSdkMock(records: records))

        await manager.refresh()

        XCTAssertEqual(manager.pendingRequests.map(\.paymentRequestId), ["one-sat", "millisatoshi-safe-max"])
        XCTAssertEqual(manager.pendingRequests.map(\.amount.atomic), [1, UInt64.max / 1000])
    }

    func testPaymentAndLightningInvoiceAmountsMustMatchRequest() throws {
        let request = try XCTUnwrap(PaykitPaymentRequest(
            record: paymentRequestRecord(amount: "0.000025"),
            now: Date()
        ))

        XCTAssertTrue(request.acceptsPaymentAmount(2500, method: .bitcoinLightningBolt11))
        XCTAssertFalse(request.acceptsPaymentAmount(0, method: .bitcoinLightningBolt11))
        XCTAssertFalse(request.acceptsPaymentAmount(2501, method: .bitcoinLightningBolt11))
        XCTAssertTrue(request.acceptsLightningInvoiceAmount(milliSatoshis: nil))
        XCTAssertTrue(request.acceptsLightningInvoiceAmount(milliSatoshis: 2_500_000))
        XCTAssertFalse(request.acceptsLightningInvoiceAmount(milliSatoshis: 2_499_999))
        XCTAssertFalse(request.acceptsLightningInvoiceAmount(milliSatoshis: 2_500_001))
        XCTAssertTrue(request.acceptsLightningInvoiceAmount(satoshis: 0))
        XCTAssertTrue(request.acceptsLightningInvoiceAmount(satoshis: 2500))
        XCTAssertFalse(request.acceptsLightningInvoiceAmount(satoshis: 2501))
    }

    func testLnurlRequestValidatesBoundsAndCapacityBeforeOpeningPayment() throws {
        let request = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(amount: "0.000025"), now: Date()))
        var hasCapacity = false
        var checkedAmount: UInt64?
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        spendableOnchainBalanceSats: 0,
                        totalLightningBalanceSats: 10000
                    )
                },
                canSendLightning: {
                    checkedAmount = $0
                    return hasCapacity
                }
            )
        )
        XCTAssertTrue(app.claimContactPaymentContext(ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)))
        var data = LnurlPayData(
            uri: "https://example.com/pay", callback: "https://example.com/callback",
            minSendable: 1_000_000, maxSendable: 5_000_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )

        try app.handleLnurlPayInvoice(data)
        XCTAssertEqual(checkedAmount, request.amount.atomic)
        XCTAssertTrue(app.didRejectScannedPayment)
        XCTAssertNil(app.lnurlPayData)

        hasCapacity = true
        for bounds in [(UInt64(1_000_000), UInt64(2_000_000)), (3_000_000, 5_000_000)] {
            data.minSendable = bounds.0
            data.maxSendable = bounds.1
            XCTAssertThrowsError(try app.handleLnurlPayInvoice(data)) {
                XCTAssertEqual($0 as? PaykitPaymentRequestError, .amountMismatch)
            }
            XCTAssertNil(app.lnurlPayData)
        }

        data.minSendable = 1_000_000
        data.maxSendable = 5_000_000
        try app.handleLnurlPayInvoice(data)
        XCTAssertNotNil(app.lnurlPayData)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
    }

    @MainActor
    func testAScannedLnurlPaymentWaitsForSparkInTheSendSheet() throws {
        var awaitsSpark = true
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: { ScanPaymentState(awaitsSpark: awaitsSpark, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 0) },
                canSendLightning: { _ in false }
            )
        )
        let data = LnurlPayData(
            uri: "https://example.com/pay", callback: "https://example.com/callback",
            minSendable: 1_000_000, maxSendable: 5_000_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )

        try app.handleLnurlPayInvoice(data)
        XCTAssertNotNil(app.lnurlPayData)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
        XCTAssertTrue(AppViewModel.lacksCapacity(for: data, spendingSats: 999))
        XCTAssertFalse(AppViewModel.lacksCapacity(for: data, spendingSats: 1000))

        app.lnurlPayData = nil
        awaitsSpark = false
        try app.handleLnurlPayInvoice(data)
        XCTAssertNil(app.lnurlPayData)
    }

    func testDeferredRefreshPreservesRequestsAndAllowsRecoveryAndRetry() async throws {
        for forceFresh in [false, true] {
            let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
            let manager = paymentRequestManager(sdk: sdk)
            let loaded = await manager.refresh(mode: .stored)
            XCTAssertTrue(loaded)
            let pending = manager.pendingRequests
            await sdk.failNextProcess(with: PaykitPaymentRequestError.operationInProgress)
            let deferred = await manager.refresh(forceFresh: forceFresh, refreshPriority: forceFresh ? .background : nil)
            XCTAssertFalse(deferred)
            XCTAssertEqual(manager.pendingRequests, pending)
            let skipped = await sdk.snapshot()
            XCTAssertEqual(skipped.receiveCallCount, 0)
            let deferredPriorities = await sdk.operationPriorities
            XCTAssertEqual(deferredPriorities["pending"], [.background])
            let recovered = await manager.refresh(forceFresh: true)
            XCTAssertTrue(recovered)
            let priorities = await sdk.operationPriorities
            XCTAssertEqual(priorities["observation"], [.background, .ordered])
            await sdk.setRecords([])
            let retried = await manager.refresh()
            XCTAssertTrue(retried)
            XCTAssertTrue(manager.pendingRequests.isEmpty)
        }
    }

    func testBackgroundStateChangeRefreshDefersWithoutConsumingSnapshotOrBlockingRecovery() async throws {
        let record = try paymentRequestRecord()
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk)
        let loaded = await manager.refresh(mode: .stored)
        XCTAssertTrue(loaded)
        let pending = manager.pendingRequests
        await sdk.pauseNextPaymentRequestList()
        let admitted = Task { await manager.refresh(mode: .stored) }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }
        let started = expectation(description: "Proof display refresh waiting for admitted snapshot")
        let fresh = Task {
            started.fulfill()
            return await manager.refresh(mode: .stored, forceFresh: true, refreshPriority: .background)
        }
        await fulfillment(of: [started], timeout: 1)
        await sdk.setBackgroundObservationDeferred(true)
        await sdk.setRecords([])
        await sdk.resumePaymentRequestList()
        let admittedResult = await admitted.value
        let deferredResult = await fresh.value
        XCTAssertTrue(admittedResult)
        XCTAssertFalse(deferredResult)
        XCTAssertEqual(manager.pendingRequests, pending)

        let recovered = await manager.refresh(mode: .stored, forceFresh: true)
        XCTAssertTrue(recovered)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        await sdk.setBackgroundObservationDeferred(false)
        let latest = try paymentRequestRecord(id: "latest-request")
        await sdk.setRecords([latest])
        let retried = await manager.refresh(mode: .stored)
        XCTAssertTrue(retried)
        XCTAssertEqual(manager.pendingRequests.map(\.paymentRequestId), [latest.paymentRequestId])
        let priorities = await sdk.operationPriorities
        XCTAssertEqual(priorities["observation"], [.background, .background, .background, .ordered, .background])
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.paymentRequestListCallCount, 4)
        XCTAssertEqual(snapshot.processCallCount, 0)
        XCTAssertEqual(snapshot.receiveCallCount, 0)
    }

    func testRefreshContinuesWhenPendingResponseDeliveryFails() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        await sdk.failNextProcess()
        let manager = paymentRequestManager(sdk: sdk)

        await manager.refresh(messagePriority: .background)

        XCTAssertEqual(manager.pendingRequests.count, 1)
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.processCallCount, 1)
        XCTAssertEqual(snapshot.receiveCallCount, 1)
        let priorities = await sdk.operationPriorities
        XCTAssertEqual(priorities["pending"], [.background])
        XCTAssertEqual(priorities["receive"], [.background])
    }

    func testStoredRequestsRemainObservableWhileRefreshIsHeld() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh(mode: .stored)
        let pending = manager.pendingRequests
        let history = manager.historyRequests
        let request = try XCTUnwrap(pending.first)
        await sdk.setRecords([])
        await sdk.pauseNextPaymentRequestList()
        let refresh = Task { await manager.refresh(mode: .stored) }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }
        try await Task.sleep(for: .milliseconds(250))

        let started = ContinuousClock.now
        XCTAssertEqual(manager.pendingRequests, pending)
        XCTAssertEqual(manager.historyRequests, history)
        XCTAssertFalse(manager.isApprovedForPayment(request))
        let delay = started.duration(to: .now)
        let timing = XCTAttachment(string: "synthetic_refresh_hold_seconds=0.25\nobservation_delay=\(delay)")
        timing.lifetime = .keepAlways
        add(timing)

        await sdk.resumePaymentRequestList()
        let refreshed = await refresh.value
        XCTAssertTrue(refreshed)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertTrue(manager.historyRequests.isEmpty)
    }

    func testRefreshRejectsAnotherIdentityObservation() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh(mode: .stored)
        let pending = manager.pendingRequests
        let history = manager.historyRequests
        await sdk.setActiveIdentity("pubky" + String(repeating: "r", count: 52))
        await sdk.setRecords([])

        let refreshed = await manager.refresh(mode: .stored)

        XCTAssertFalse(refreshed)
        XCTAssertEqual(manager.pendingRequests, pending)
        XCTAssertEqual(manager.historyRequests, history)
    }

    func testFailedRefreshKeepsPreviouslyLoadedRequests() async throws {
        for failsObservation in [false, true] {
            let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
            let manager = paymentRequestManager(sdk: sdk)
            await manager.refresh()
            let pending = manager.pendingRequests
            let history = manager.historyRequests
            await sdk.setRecords([])
            if failsObservation {
                await sdk.setLinkedPeersError(.linkedPeers)
            } else {
                await sdk.setReceiveError(.receive)
            }

            let refreshed = await manager.refresh()

            XCTAssertFalse(refreshed)
            XCTAssertEqual(manager.pendingRequests, pending)
            XCTAssertEqual(manager.historyRequests, history)
            await sdk.setReceiveError(nil)
            await sdk.setLinkedPeersError(nil)
            await manager.refresh()
            XCTAssertTrue(manager.pendingRequests.isEmpty)
            XCTAssertTrue(manager.historyRequests.isEmpty)
        }
    }

    func testAutomaticInboxKeepsIntakeDiagnosticsAndTimeBeforeFailedObservation() async throws {
        for deferred in [false, true] {
            let record = try paymentRequestRecord()
            let sdk = PaymentRequestSdkMock(records: [record])
            await sdk.setReceiveReports([
                PrivateStreamCounterpartyIntakeReport(
                    counterparty: record.counterparty, report: nil, error: PaymentRequestIntakeError(noPointer: .init())
                ),
            ])
            if deferred {
                await sdk.setBackgroundObservationDeferred(true)
            } else {
                await sdk.setLinkedPeersError(.linkedPeers)
            }
            let recorder = PaymentRequestLogRecorder()
            let service = PaykitPaymentRequestService(sdk: sdk, now: {
                recorder.append("synchronization-date")
                return Date()
            }, logWarning: { recorder.append($0) })
            do {
                _ = try await service.synchronize(
                    mode: .inbox, priority: .background, messagePriority: .background,
                    expectedIdentity: "pubky\(String(repeating: "z", count: 52))", combineReceiveObservation: true
                )
                XCTFail("Expected observation failure")
            } catch PaykitPaymentRequestError.operationInProgress {
                XCTAssertTrue(deferred)
            } catch PaymentRequestSdkMockError.linkedPeers {
                XCTAssertFalse(deferred)
            }
            XCTAssertEqual(recorder.messages.count, 2)
            XCTAssertTrue(recorder.messages[0].hasPrefix("Failed to receive Paykit private messages"))
            XCTAssertEqual(recorder.messages[1], "synchronization-date")
            let snapshot = await sdk.snapshot()
            XCTAssertEqual(snapshot.receiveCallCount, 1)
        }
    }

    func testPeerIntakeFailureDoesNotDropReceivedRequests() async throws {
        let record = try paymentRequestRecord()
        let sdk = PaymentRequestSdkMock(records: [record])
        await sdk.setReceiveReports([
            PrivateStreamCounterpartyIntakeReport(
                counterparty: record.counterparty,
                report: nil,
                error: PaymentRequestIntakeError(noPointer: .init())
            ),
        ])
        let manager = paymentRequestManager(sdk: sdk)

        await manager.refresh()

        XCTAssertEqual(manager.pendingRequests.count, 1)
    }

    func testManagerDropsRequestWhenItExpiresWithoutAnotherRefresh() async throws {
        let expiresAt = Date().addingTimeInterval(2)
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(expiresAt: timestamp(expiresAt))])
        let now: @Sendable () -> Date = { Date() }
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, now: now, logWarning: { _ in }),
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: PaymentRequestSubscriptionStateMemoryStore(),
            completedPaymentProofKinds: { _ in [:] },
            now: now,
            logWarning: { _ in }
        )
        manager.activate(identity: "pubky\(String(repeating: "z", count: 52))")
        await manager.refresh()

        XCTAssertEqual(manager.pendingRequests.count, 1)
        try await waitUntil(timeout: .seconds(5)) { manager.pendingRequests.isEmpty }
        XCTAssertEqual(manager.historyRequests.count, 1)
    }

    func testPresentedRequestRemainsPendingWithoutBeingPresentedAgain() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)

        XCTAssertTrue(manager.markPresentedIfPending(request))
        await manager.refresh()

        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
    }

    func testUnpayableEndpointEndsPreparationAndAllowsManualRetry() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)

        for isRequested in [false, true] {
            if isRequested {
                XCTAssertTrue(manager.requestPresentation(request))
            }
            let feedback = IncomingPaykitPaymentRequestPresentationDispatcher.feedback(
                deferring: request,
                reason: .endpointNotPayable,
                with: manager
            )

            XCTAssertTrue(feedback.isTerminal)
            XCTAssertEqual(feedback.diagnosticReason, .endpointNotPayable)
            XCTAssertEqual(feedback.toast?.accessibilityIdentifier, "PaymentRequestUnavailableToast")
            XCTAssertEqual(feedback.toast?.isInformational, false)
            XCTAssertNil(manager.requestedPresentationId)
            XCTAssertFalse(manager.isWaitingForPresentationRetry(request))
            await manager.refresh()
            XCTAssertEqual(manager.pendingRequests, [request])
            XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        }
        XCTAssertTrue(manager.requestPresentation(request))
    }

    func testPendingPrivateLinkRecoveryReleasesRequestedPresentationForRetry() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))

        let feedback = try XCTUnwrap(
            IncomingPaykitPaymentRequestPresentationDispatcher.finishPendingPrivateLink(for: request, with: manager)
        )

        XCTAssertNil(manager.requestedPresentationId)
        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertEqual(feedback.diagnosticReason, .paymentDetailsPending)
        XCTAssertNotNil(feedback.toast)
        XCTAssertTrue(manager.requestPresentation(request))
    }

    func testResolutionFailureEndsARequestedPresentationWithAToast() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))

        let feedback = try XCTUnwrap(
            IncomingPaykitPaymentRequestPresentationDispatcher.finishRequestedPresentationAfterResolutionFailure(
                for: request,
                with: manager
            )
        )

        XCTAssertNil(manager.requestedPresentationId)
        XCTAssertFalse(manager.isWaitingForPresentationRetry(request))
        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertNotNil(feedback.toast)
    }

    func testResolutionFailureLeavesAutomaticPresentationToRetry() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)

        XCTAssertNil(
            IncomingPaykitPaymentRequestPresentationDispatcher.finishRequestedPresentationAfterResolutionFailure(
                for: request,
                with: manager
            )
        )
    }

    func testPendingPrivateLinkRecoveryStopsAutomaticPresentationWithoutToast() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)

        let feedback = try XCTUnwrap(
            IncomingPaykitPaymentRequestPresentationDispatcher.finishPendingPrivateLink(for: request, with: manager)
        )

        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertNil(feedback.toast)
    }

    func testPendingPrivateLinkRecoverySurvivesRecoveryRefreshAndManagerRecreation() async throws {
        let identity = "pubky\(String(repeating: "y", count: 52))"
        let record = try paymentRequestRecord(state: .accepted, acceptedEventId: "accepted")
        let sdk = PaymentRequestSdkMock(records: [record])
        await sdk.setActiveIdentity(identity)
        let presentationStore = PaymentRequestPresentationMemoryStore()
        let acceptanceStore = PaymentRequestPresentationMemoryStore()
        try acceptanceStore.save(
            [PaykitPaymentRequest.ID(paymentRequestId: record.paymentRequestId, counterparty: record.counterparty)],
            identity: identity
        )
        let subscriptionStore = PaymentRequestSubscriptionStateMemoryStore()
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: presentationStore,
            acceptanceStore: acceptanceStore,
            subscriptionStateStore: subscriptionStore,
            logWarning: { _ in }
        )
        manager.activate(identity: identity)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))
        XCTAssertNotNil(IncomingPaykitPaymentRequestPresentationDispatcher.finishPendingPrivateLink(for: request, with: manager))

        try await sdk.setRecords([
            paymentRequestRecord(state: .recoveryRequired, acceptedEventId: "accepted"),
        ])
        await manager.refresh()

        let recoveryRequest = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertEqual(recoveryRequest.lifecycleState, .accepted)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)

        let restoredManager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: presentationStore,
            acceptanceStore: acceptanceStore,
            subscriptionStateStore: subscriptionStore,
            logWarning: { _ in }
        )
        restoredManager.activate(identity: identity)
        await restoredManager.refresh()

        let restoredRequest = try XCTUnwrap(restoredManager.pendingRequests.first)
        XCTAssertEqual(restoredRequest.lifecycleState, .accepted)
        XCTAssertTrue(restoredManager.requestsForPresentation().isEmpty)
        XCTAssertTrue(restoredManager.requestPresentation(restoredRequest))
        XCTAssertEqual(restoredManager.requestsForPresentation(), [restoredRequest])
    }

    func testRefusedHardwareReceiptReopensAcceptedRequestFromListAfterRestart() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(
            state: .accepted, amount: "50", asset: "usd",
            conversion: .fixed(rates: [.init(asset: "btc", value: "0.00002")]),
            endpoints: [endpoint], acceptedEventId: "accepted"
        )
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let payment = try request.payment(using: .regtestOnchainP2wpkh)
        let raw = "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300"
        var proof = try PendingPaykitPaymentProof(
            identity: "pubky" + String(repeating: "z", count: 52), requestId: request.id,
            paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain,
            paymentStarted: true, paymentIdentifier: SignedTransactionId.fromHex(raw), proofData: nil,
            onchainAddress: "original-address", onchainAmountSats: payment.amount.atomic, onchainWalletId: "jade:wallet"
        )
        proof.hardwareSignedTransaction = raw
        proof.hardwareMiningFeeSats = 120
        proof.hardwareFeeRate = 2
        proof.hardwareTotalSpent = payment.amount.atomic + 120
        proof.hardwareDispatchAttempted = true
        proof.hardwareRefusedForNavigation = true
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(
            sdk: sdk, inFlightPaymentRequestIds: [request.id],
            retainedHardwareRetries: [request.id: proof], acceptedRecords: [record]
        )
        await manager.refresh()
        XCTAssertEqual(manager.historyRequests.first?.lifecycleState, .accepted, "Accepted remains SDK lifecycle, not backend acceptance")
        XCTAssertEqual(manager.pendingRequests, [request], "List/details must expose the original retained retry")
        XCTAssertTrue(manager.requestsForPresentation().isEmpty, "Retained retry requires explicit reopening")
        XCTAssertTrue(manager.requestPresentation(request), "Details Pay must reopen the original request")
        XCTAssertEqual(manager.requestsForPresentation(), [request])
        XCTAssertEqual(manager.retainedHardwareRetries[request.id]?.hardwareSignedTransaction, raw)
        XCTAssertFalse(manager.canDismiss(request), "Cards/details must omit Dismiss for this retained payment")
        var dismissError: Error?
        do { try await manager.dismiss(request) } catch { dismissError = error }
        let canceled = await sdk.canceledPaymentRequestIds()
        XCTAssertTrue(canceled.isEmpty, "Dismiss must not cancel the retained signed transaction's request")
        XCTAssertEqual(dismissError as? PaykitPaymentRequestError, .operationInProgress)
        XCTAssertEqual(manager.pendingRequests, [request], "Original retry must remain reachable")
        XCTAssertEqual(manager.retainedHardwareRetries[request.id]?.hardwareSignedTransaction, raw)
        let unknownSdk = PaymentRequestSdkMock(records: [record])
        let unknown = paymentRequestManager(sdk: unknownSdk, inFlightPaymentRequestIds: [request.id], acceptedRecords: [record])
        await unknown.refresh()
        var unknownDismissError: Error?
        do { try await unknown.dismiss(request) } catch { unknownDismissError = error }
        let unknownCanceled = await unknownSdk.canceledPaymentRequestIds()
        XCTAssertTrue(unknownCanceled.isEmpty, "An alternate/stale dismissal must not cancel a durable unresolved payment")
        XCTAssertEqual(unknownDismissError as? PaykitPaymentRequestError, .operationInProgress)
        let preview = HwSendCoordinator(walletId: proof.onchainWalletId, retainedSends: .inMemory())
        preview.seedAvailable(walletId: "jade:wallet", availableSats: 0, retainedFeeSats: 120)
        XCTAssertEqual(preview.walletId, proof.onchainWalletId)
        XCTAssertEqual(preview.availableSats, 0, "Spent balance stays zero; this is an original transaction route")
        XCTAssertEqual(preview.previewFeeSats, 120)
        XCTAssertFalse(preview.isFundingSourceLoading)
        let app = AppViewModel()
        let contact = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        XCTAssertTrue(app.claimContactPaymentContext(contact))
        try app.handleRetainedHardwarePayment(proof, context: contact)
        XCTAssertEqual(app.scannedOnchainInvoice?.address, proof.onchainAddress)
        XCTAssertEqual(app.scannedOnchainInvoice?.amountSatoshis, payment.amount.atomic)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
        XCTAssertEqual(app.paykitPaymentTerms, payment)
        XCTAssertEqual(app.paykitReviewedAmount, payment.amount)
        XCTAssertEqual(
            PaymentNavigationHelper.contactPaymentRoute(app: app, currency: CurrencyViewModel(), settings: .shared),
            .confirm
        )
        let launch = try XCTUnwrap(PrivatePaykitService.retainedHardwarePaymentLaunchResult(proof: proof, request: request))
        guard case let .opened(target, context, _) = launch else { return XCTFail("Original receipt must reopen") }
        XCTAssertEqual(target, "bitcoin:original-address")
        XCTAssertEqual(try XCTUnwrap(context).paymentAppId(for: endpoint), proof.paymentAppId)
        try await manager.prepareForPayment(request)
        try await manager.ensurePaymentAllowed(request)

        for invalid in ["request", "amount", "billing", "endpoint", "identity", "unknown", "completed"] {
            var changed = PendingPaykitPaymentProof(
                identity: invalid == "identity" ? "pubky" + String(repeating: "y", count: 52) : proof.identity,
                requestId: invalid == "request" ? .init(paymentRequestId: "another-request", counterparty: request.counterparty) : proof.requestId,
                paymentAppId: proof.paymentAppId,
                paymentEndpointIdentifier: invalid == "endpoint" ? "different-endpoint" : proof.paymentEndpointIdentifier,
                kind: proof.kind,
                billingPeriod: invalid == "billing" ? PaykitBillingPeriod(sdkPeriod: BillingPeriod(
                    startsAt: "2027-01-01T00:00:00Z", endsAt: "2027-02-01T00:00:00Z"
                )) : proof.billingPeriod,
                paymentStarted: true, paymentIdentifier: proof.paymentIdentifier, proofData: nil,
                onchainAddress: proof.onchainAddress, onchainAmountSats: proof.onchainAmountSats,
                onchainWalletId: proof.onchainWalletId
            )
            changed.hardwareSignedTransaction = raw
            changed.hardwareMiningFeeSats = 120
            changed.hardwareFeeRate = 2
            changed.hardwareTotalSpent = proof.hardwareTotalSpent
            changed.hardwareDispatchAttempted = true
            changed.hardwareRefusedForNavigation = true
            if invalid == "amount" {
                changed.onchainAmountSats = payment.amount.atomic + 1
                changed.hardwareTotalSpent = payment.amount.atomic + 121
            } else if invalid == "unknown" {
                changed.hardwareRefusedForNavigation = false
            } else if invalid == "completed" {
                changed.proofData = changed.paymentIdentifier
                changed.onchainAcceptanceVerified = true
            }
            let guarded = paymentRequestManager(
                sdk: PaymentRequestSdkMock(records: [record]), inFlightPaymentRequestIds: [request.id],
                retainedHardwareRetries: [request.id: changed], acceptedRecords: [record]
            )
            await guarded.refresh()
            XCTAssertTrue(guarded.pendingRequests.isEmpty, invalid)
            XCTAssertTrue(guarded.retainedHardwareRetries.isEmpty, invalid)
            XCTAssertFalse(guarded.requestPresentation(request), invalid)
        }
        let revised = try paymentRequestRecord(state: .accepted, amount: "0.002", endpoints: [endpoint], acceptedEventId: "accepted")
        let revisedRequest = try XCTUnwrap(PaykitPaymentRequest(record: revised, now: Date()))
        let revisedManager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [revised]), inFlightPaymentRequestIds: [request.id],
            retainedHardwareRetries: [request.id: proof], acceptedRecords: [revised]
        )
        await revisedManager.refresh()
        XCTAssertTrue(revisedManager.pendingRequests.isEmpty, "Changed SDK terms cannot reopen the original receipt as a new payment")
        XCTAssertNil(PrivatePaykitService.retainedHardwarePaymentLaunchResult(proof: proof, request: revisedRequest))
    }

    func testRefusedHardwareReceiptReopensOriginalUnpaidRecurringPeriodAfterRestart() async throws {
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-16T08:00:00Z"))
        let clock = PaymentRequestTestClock(date)
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "week", startsAt: "2027-01-01T08:00:00Z", anchor: "2027-01-01T08:00:00Z", endsAt: nil
        )
        let record = try paymentRequestRecord(
            state: .activeRecurring, recurrence: recurrence, endpoints: [endpoint], acceptedEventId: "accepted"
        )
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.requests(through: date, acceptedAt: PaykitPreciseInstant(date: date)).first)
        let period = try XCTUnwrap(request.billingPeriod)
        let raw = "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300"
        func receipt(_ invalid: String = "") throws -> PendingPaykitPaymentProof {
            let alteredPeriod = invalid == "period" || invalid == "request"
                ? PaykitBillingPeriod(sdkPeriod: BillingPeriod(startsAt: "2027-01-22T08:00:00Z", endsAt: "2027-01-29T08:00:00Z"))
                : period
            var proof = try PendingPaykitPaymentProof(
                identity: "pubky" + String(repeating: invalid == "identity" ? "y" : "z", count: 52),
                requestId: invalid == "request" ? .init(paymentRequestId: "other", counterparty: request.counterparty) : request.id,
                paymentAppId: "bitkit", paymentEndpointIdentifier: invalid == "endpoint" ? "other" : endpoint,
                kind: .onchain, billingPeriod: alteredPeriod, paymentStarted: true,
                paymentIdentifier: SignedTransactionId.fromHex(raw), proofData: invalid == "completed" ? "proof" : nil,
                onchainAddress: "original-recurring-address", onchainAmountSats: request.amount.atomic + (invalid == "amount" ? 1 : 0),
                onchainWalletId: "jade:wallet"
            )
            proof.hardwareSignedTransaction = raw
            proof.hardwareMiningFeeSats = 120
            proof.hardwareFeeRate = 2
            proof.hardwareTotalSpent = try XCTUnwrap(proof.onchainAmountSats) + 120
            proof.hardwareDispatchAttempted = true
            proof.hardwareRefusedForNavigation = invalid != "unknown"
            return proof
        }
        func manager(_ record: PaymentRequestRecord, proof: PendingPaykitPaymentProof,
                     completed: Bool = false) throws -> PaykitPaymentRequestManager
        {
            let store = PaymentRequestSubscriptionStateMemoryStore()
            try store.save(PaykitSubscriptionState(acceptedAt: [subscription.id: PaykitPreciseInstant(date: date)]), identity: proof.identity)
            return paymentRequestManager(
                sdk: PaymentRequestSdkMock(records: [record]), clock: clock, subscriptionStateStore: store,
                completedPaymentProofKinds: completed ? [request.id: .onchain] : [:],
                inFlightPaymentRequestIds: [request.id], retainedHardwareRetries: [request.id: proof]
            )
        }
        let proof = try receipt()
        let restored = try manager(record, proof: proof)
        await restored.refresh()
        XCTAssertEqual(restored.pendingRequests, [request], "Original unpaid recurring period must remain reachable after restart")
        XCTAssertEqual(restored.retainedHardwareRetries[request.id], proof)
        XCTAssertTrue(restored.requestsForPresentation().isEmpty, "Retained recurring receipt must not auto-popup")
        XCTAssertTrue(restored.requestPresentation(request), "Details Pay must reopen this exact period")
        XCTAssertEqual(restored.requestsForPresentation(), [request])
        XCTAssertFalse(restored.isApprovedForPayment(request), "Reopening does not authorize a new payment")
        XCTAssertFalse(restored.canDismiss(request), "Recurring retained payment cannot expose Dismiss")
        var recurringDismissError: Error?
        do { try await restored.dismiss(request) } catch { recurringDismissError = error }
        XCTAssertEqual(recurringDismissError as? PaykitPaymentRequestError, .operationInProgress)
        XCTAssertFalse(restored.dismissSubscriptionPayment(request), "Alternate recurring dismissal must retain the original retry")
        XCTAssertEqual(restored.pendingRequests, [request])
        let launch = try XCTUnwrap(PrivatePaykitService.retainedHardwarePaymentLaunchResult(proof: proof, request: request))
        guard case let .opened(target, context, _) = launch else { return XCTFail("Original retained receipt must reopen") }
        XCTAssertEqual(target, "bitcoin:original-recurring-address")
        XCTAssertEqual(try XCTUnwrap(context).paymentAppId(for: endpoint), proof.paymentAppId)
        XCTAssertEqual(restored.retainedHardwareRetries[request.id]?.onchainWalletId, "jade:wallet")
        XCTAssertEqual(restored.retainedHardwareRetries[request.id]?.hardwareSignedTransaction, raw)
        XCTAssertEqual(restored.retainedHardwareRetries[request.id]?.billingPeriod, period)

        for invalid in [
            "request",
            "period",
            "amount",
            "endpoint",
            "identity",
            "unknown",
            "completed",
            "local-paid",
            "sdk-paid",
            "changed-amount",
            "changed-endpoint",
            "inactive",
        ] {
            let changed = try receipt(invalid)
            let revised: PaymentRequestRecord = switch invalid {
            case "sdk-paid":
                try paymentRequestRecord(
                    state: .activeRecurring, recurrence: recurrence, endpoints: [endpoint], acceptedEventId: "accepted",
                    paymentProofs: [paymentProofRecord(endpoint: endpoint, kind: .onchain, billingPeriod: period.sdkValue)]
                )
            case "changed-amount":
                try paymentRequestRecord(state: .activeRecurring, amount: "0.002", recurrence: recurrence, endpoints: [endpoint])
            case "changed-endpoint":
                try paymentRequestRecord(state: .activeRecurring, recurrence: recurrence, endpoints: ["other"])
            case "inactive":
                try paymentRequestRecord(state: .canceled, recurrence: recurrence, endpoints: [endpoint])
            default:
                record
            }
            let guarded = try manager(revised, proof: changed, completed: invalid == "local-paid")
            await guarded.refresh()
            XCTAssertFalse(guarded.pendingRequests.contains { $0.id == request.id }, invalid)
            XCTAssertNil(guarded.retainedHardwareRetries[request.id], invalid)
            XCTAssertFalse(guarded.requestPresentation(request), invalid)
        }
    }

    func testRecoveryRequiredIncomingRequestHonorsLocalPaymentProtection() async throws {
        let record = try paymentRequestRecord(state: .recoveryRequired, acceptedEventId: "accepted")
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let unpaidManager = paymentRequestManager(sdk: PaymentRequestSdkMock(records: [record]), acceptedRecords: [record])
        let completedManager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [record]),
            completedPaymentProofKinds: [request.id: .lightning],
            acceptedRecords: [record]
        )
        let inFlightManager = paymentRequestManager(
            sdk: PaymentRequestSdkMock(records: [record]),
            inFlightPaymentRequestIds: [request.id],
            acceptedRecords: [record]
        )

        await unpaidManager.refresh()
        await completedManager.refresh()
        await inFlightManager.refresh()

        XCTAssertEqual(unpaidManager.pendingRequests, [request])
        XCTAssertTrue(completedManager.pendingRequests.isEmpty)
        XCTAssertTrue(inFlightManager.pendingRequests.isEmpty)
    }

    func testPaymentRequestDisplayOnlyShowsMovementAfterPaymentProof() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        XCTAssertNil(PaymentRequestDisplay.paymentDirection(for: request))
        XCTAssertEqual(
            PaymentRequestDisplay.statusKey(for: request, isActionable: true),
            "wallet__payment_request_waiting"
        )
        XCTAssertEqual(
            PaymentRequestDisplay.statusKey(for: request, isActionable: false),
            "wallet__payment_request_status_unavailable"
        )

        let paidRequest = request.updatingLifecycleState(.proofSubmitted, paymentProofKind: .onchain)
        XCTAssertEqual(PaymentRequestDisplay.paymentDirection(for: paidRequest), .incoming)
        XCTAssertEqual(
            PaymentRequestDisplay.statusKey(for: paidRequest, isActionable: false),
            "wallet__payment_request_status_proof_submitted"
        )
    }

    func testExpiredSubscriptionPeriodRemainsInHistoryAcrossRefreshAndRestart() async throws {
        let start = "2027-01-01T00:00:00Z"
        let date = try XCTUnwrap(PaykitPaymentRequest.parseDate(start))
        let nextPeriod = try XCTUnwrap(PaykitPaymentRequest.parseDate("2027-02-01T00:00:00Z"))
        let clock = PaymentRequestTestClock(date)
        let store = PaymentRequestSubscriptionStateMemoryStore()
        let record = try paymentRequestRecord(
            state: .activeRecurring, amount: "2", asset: "usdt", paymentDeadline: .periodStart(seconds: 60),
            recurrence: PaymentRequestRecurrence(every: 1, unit: "month", startsAt: start, anchor: start, endsAt: nil),
            endpoints: ["usdt-arbitrum"], lastEventAt: start
        )
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, clock: clock, subscriptionStateStore: store)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertEqual(PaymentRequestDisplay.statusKey(for: request, isActionable: true, now: clock.now()), "wallet__payment_request_waiting")

        clock.advance(by: 60)
        manager.reconcileExpiredRequests()
        XCTAssertEqual(manager.pendingRequests, [request], "The payment deadline is inclusive")
        clock.advance(by: 1)
        manager.reconcileExpiredRequests()
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.historyRequests, [request])
        XCTAssertTrue(try subscriptionPayments(
            subscription: XCTUnwrap(manager.subscriptions.first), history: manager.historyRequests
        ).isEmpty)
        XCTAssertEqual(
            try PaymentRequestDisplay.statusKey(for: XCTUnwrap(manager.historyRequests.first), isActionable: false, now: clock.now()),
            "wallet__payment_request_status_expired"
        )
        XCTAssertFalse(manager.requestPresentation(request))
        do {
            try await manager.ensurePaymentAllowed(request)
            XCTFail("Expired history must not authorize a payment")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestExpired)
        }
        await manager.refresh()
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.historyRequests, [request])
        XCTAssertTrue(try subscriptionPayments(
            subscription: XCTUnwrap(manager.subscriptions.first), history: manager.historyRequests
        ).isEmpty)
        manager.clear()
        XCTAssertTrue(manager.historyRequests.isEmpty)

        let restored = paymentRequestManager(sdk: sdk, clock: clock, subscriptionStateStore: store)
        defer { restored.clear() }
        await restored.refresh()
        XCTAssertTrue(restored.pendingRequests.isEmpty)
        XCTAssertEqual(restored.historyRequests, [request])
        XCTAssertTrue(try subscriptionPayments(
            subscription: XCTUnwrap(restored.subscriptions.first), history: restored.historyRequests
        ).isEmpty)
        clock.advance(by: nextPeriod.timeIntervalSince(clock.now()))
        await restored.refresh()
        let next = try XCTUnwrap(restored.pendingRequests.first)
        XCTAssertEqual(restored.pendingRequests.count, 1)
        XCTAssertNotEqual(next.id, request.id)
        XCTAssertEqual(next.billingPeriod?.startsAt, nextPeriod)
        XCTAssertFalse(next.isExpired(at: clock.now()))
        XCTAssertEqual(restored.historyRequests, [request])
        XCTAssertTrue(try subscriptionPayments(
            subscription: XCTUnwrap(restored.subscriptions.first), history: restored.historyRequests
        ).isEmpty)
    }

    func testBelowMinimumOnchainRequestShowsMinimumAndRemainsRetryable() async throws {
        for isSparkReady in [false, true] {
            for amount in ["0.00000001", "0.000001", "0.00000546"] {
                let method = PublicPaykitService.MethodId.onchainMethodId(network: Bitkit.Env.network, scriptType: .p2wpkh)
                let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(amount: amount, endpoints: [method.rawValue])])
                let manager = paymentRequestManager(sdk: sdk)
                await manager.refresh()
                let request = try XCTUnwrap(manager.requestsForPresentation().first)
                let app = AppViewModel(
                    sheetViewModel: SheetViewModel(),
                    navigationViewModel: NavigationViewModel(),
                    scanPaymentOperations: ScanPaymentOperations(
                        state: {
                            ScanPaymentState(
                                awaitsSpark: !isSparkReady,
                                spendableOnchainBalanceSats: 100_000,
                                totalLightningBalanceSats: 0
                            )
                        },
                        canSendLightning: { _ in false }
                    )
                )
                defer { ToastWindowManager.shared.hideToast() }

                for _ in 0 ..< 2 {
                    let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
                    XCTAssertTrue(app.claimContactPaymentContext(context))
                    try await app.handleScannedData(
                        "bitcoin:bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x",
                        claimedContactPaymentContext: context
                    )

                    XCTAssertNil(app.scannedOnchainInvoice)
                    XCTAssertNil(app.scannedLightningInvoice)
                    XCTAssertTrue(app.didRejectScannedPayment)
                    let toast = try XCTUnwrap(ToastWindowManager.shared.currentToast)
                    XCTAssertEqual(toast.accessibilityIdentifier, "PaymentRequestAmountTooLowToast")
                    XCTAssertEqual(toast.title, t("wallet__lnurl_pay__error_min__title"))
                    XCTAssertEqual(toast.description, t(
                        "wallet__lnurl_pay__error_min__description",
                        variables: ["amount": CurrencyFormatter.formatSats(547)]
                    ))
                    var didResetWalletSendState = false
                    PaykitPaymentRequestPresentationCoordinator.handleUnavailablePaymentRoute(
                        request, app: app, manager: manager,
                        resetWalletSendState: { didResetWalletSendState = true }
                    )
                    XCTAssertTrue(didResetWalletSendState)
                    XCTAssertNil(app.contactPaymentContext)
                    XCTAssertEqual(manager.pendingRequests, [request])
                    XCTAssertTrue(manager.requestsForPresentation().isEmpty)
                    XCTAssertTrue(manager.requestPresentation(request))
                }
                let snapshot = await sdk.snapshot()
                XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
            }
        }
    }

    func testInitialQuotedBitcoinMinimumRoutesBeforeSheetSetup() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        settings.usdtPreference = .disabled
        addTeardownBlock { @MainActor in Bitkit.SparkManager.shared.isAwaitedForTests = nil }
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let onchain = PublicPaykitService.onchainMethodId(for: address)
        for rail in ["savings", "spendingUnavailable", "lnurl", "lnurlWithSavings"] {
            let usesLnurl = rail == "lnurl" || rail == "lnurlWithSavings"
            let offersSavings = rail != "lnurl"
            let offersLightning = rail != "savings"
            let lightning: PublicPaykitService.MethodId = usesLnurl ? .bitcoinLightningLnurl : .bitcoinLightningBolt11
            let minimum = usesLnurl ? 1000 : 547
            for sats in [minimum - 1, minimum] {
                let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(
                    amount: "1", asset: "usd",
                    conversion: .fixed(rates: [ConversionRate(asset: "btc", value: String(format: "0.%08d", sats))]),
                    endpoints: [offersSavings ? onchain.rawValue : lightning.rawValue] +
                        (offersSavings && offersLightning ? [lightning.rawValue] : [])
                )])
                let manager = paymentRequestManager(sdk: sdk)
                await manager.refresh()
                defer { manager.clear() }
                let request = try XCTUnwrap(manager.requestsForPresentation().first)
                let sheets = SheetViewModel()
                let app = AppViewModel(
                    sheetViewModel: sheets, navigationViewModel: NavigationViewModel(),
                    scanPaymentOperations: ScanPaymentOperations(
                        state: { ScanPaymentState(spendableOnchainBalanceSats: 100_000,
                                                  totalLightningBalanceSats: 100_000) },
                        canSendLightning: { _ in rail != "spendingUnavailable" },
                        decodeInvoice: { value in
                            if value.contains(address) {
                                return .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
                            }
                            if usesLnurl {
                                return .lnurlPay(data: LnurlPayData(
                                    uri: "https://example.com/pay", callback: "https://example.com/callback",
                                    minSendable: 1_000_000, maxSendable: 100_000_000,
                                    metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
                                ))
                            }
                            return .lightning(invoice: LightningInvoice(
                                bolt11: "test-invoice", paymentHash: Data(), amountSatoshis: 0,
                                timestampSeconds: 0, expirySeconds: 0, isExpired: false,
                                description: nil, networkType: .regtest, payeeNodeId: nil
                            ))
                        }
                    )
                )
                var endpoints: [PublicPaykitService.Endpoint] = []
                if offersSavings {
                    endpoints.append(.init(methodId: onchain, value: address, min: nil, max: nil, rawPayload: ""))
                }
                if offersLightning {
                    endpoints.append(.init(methodId: lightning, value: "https://example.com/pay", min: nil, max: nil, rawPayload: ""))
                }
                let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request, endpoints: endpoints)
                XCTAssertTrue(app.claimContactPaymentContext(context))
                try await app.handleScannedData(address, claimedContactPaymentContext: context)
                let expectedRoute: SendRoute = sats < minimum || rail == "lnurlWithSavings" ? .amount : usesLnurl ? .lnurlPayConfirm : .confirm
                XCTAssertEqual(PaymentNavigationHelper.contactPaymentRoute(
                    app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()), settings: settings
                ), expectedRoute, "\(rail) \(sats)")
                if sats < minimum {
                    XCTAssertNil(app.paykitPaymentTerms, "\(rail) \(sats)")
                    XCTAssertNil(app.paykitReviewedAmount, "\(rail) \(sats)")
                }
                guard expectedRoute == .amount else { continue }

                PaymentNavigationHelper.openPaymentSheet(
                    app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()), settings: settings, sheetViewModel: sheets
                )
                let config = try XCTUnwrap(sheets.sendSheetItem)
                let wallet = PaymentRequestSendWallet()
                Bitkit.SparkManager.shared.isAwaitedForTests = true
                let view = SendSheet(config: config)
                    .environment(manager)
                    .environment(UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw CancellationError() }))
                    .environment(HwWalletManager()).environment(TrezorManager())
                    .environmentObject(app).environmentObject(wallet as WalletViewModel).environmentObject(sheets).environmentObject(NetworkMonitor())
                    .environmentObject(settings).environmentObject(TagManager()).environmentObject(PubkyProfileManager())
                    .environmentObject(ActivityListViewModel()).environmentObject(ContactsManager())
                    .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService())).environmentObject(FeeEstimatesManager())
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
                window.rootViewController = UIHostingController(rootView: view)
                window.makeKeyAndVisible()
                defer {
                    window.isHidden = true
                    window.rootViewController = nil
                    sheets.hideSheet(reason: "Test cleanup")
                    ToastWindowManager.shared.hideToast()
                }
                let setupDeadline = ContinuousClock.now + .seconds(3)
                while !config.state.didStartSetup || config.state.isSetupPending, ContinuousClock.now < setupDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertTrue(config.state.didStartSetup)
                XCTAssertFalse(config.state.isSetupPending)
                XCTAssertGreaterThan(wallet.feeRateLoadCount, 0)
                Bitkit.SparkManager.shared.isAwaitedForTests = false
                let deadline = ContinuousClock.now + .seconds(3)
                while !config.state.hasValidatedAfterSync, sheets.activeSheetConfiguration != nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(config.state.rootRoute, .amount, "\(rail) \(sats)")
                XCTAssertTrue(config.state.navigationPath.isEmpty)
                XCTAssertTrue(config.state.hasValidatedAfterSync)
                XCTAssertNotNil(sheets.activeSheetConfiguration, "Initial minimum fallback must survive sheet setup")
            }
        }
    }

    func testBelowMinimumQuotedRequestWaitsForSyncBeforeFallback() async throws {
        let onchainMethod = PublicPaykitService.MethodId.onchainMethodId(network: Bitkit.Env.network, scriptType: .p2wpkh)
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(
            amount: "0.10", asset: "usd", conversion: .fixed(rates: [ConversionRate(asset: "btc", value: "0.00001")]),
            endpoints: [onchainMethod.rawValue, PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue]
        )])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)
        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
        let wallet = PaymentRequestSendWallet()
        Bitkit.SparkManager.shared.isAwaitedForTests = true
        addTeardownBlock { @MainActor in Bitkit.SparkManager.shared.isAwaitedForTests = nil }
        let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request, endpoints: [
            .init(methodId: onchainMethod, value: "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x", min: nil, max: nil, rawPayload: ""),
        ])
        XCTAssertTrue(app.claimContactPaymentContext(context))
        app.selectedWalletToPayFrom = .lightning
        app.scannedOnchainInvoice = OnChainInvoice(
            address: "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x", amountSatoshis: 0, label: nil, message: nil, params: nil
        )
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "test-invoice", paymentHash: String(repeating: "00", count: 32).hexaData,
            amountSatoshis: 0, timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.paykitPaymentTerms = try request.payment(using: .bitcoinLightningBolt11)
        app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
        sheets.showSheet(.send, data: SendConfig(view: .confirm, onDismiss: {
            manager.dismissPreparingRequest(request)
            app.resetSendState()
        }))
        let view = SendSheet(config: SendSheetItem(initialRoute: .confirm))
            .environment(manager)
            .environment(HwWalletManager())
            .environment(TrezorManager())
            .environmentObject(app)
            .environmentObject(wallet as WalletViewModel)
            .environmentObject(sheets)
            .environmentObject(NetworkMonitor())
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(TagManager())
            .environmentObject(PubkyProfileManager())
            .environmentObject(ActivityListViewModel())
            .environmentObject(ContactsManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(FeeEstimatesManager())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            ToastWindowManager.shared.hideToast()
        }
        try await waitUntil { wallet.sendAmountSats == app.paykitPaymentTerms?.amount.atomic }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(sheets.activeSheetConfiguration, "Confirmation must wait for Spark")

        Bitkit.SparkManager.shared.isAwaitedForTests = false
        try await waitUntil { sheets.activeSheetConfiguration == nil }

        let toast = try XCTUnwrap(ToastWindowManager.shared.currentToast)
        XCTAssertEqual(toast.accessibilityIdentifier, "PaymentRequestAmountTooLowToast")
        XCTAssertEqual(toast.description, t(
            "wallet__lnurl_pay__error_min__description",
            variables: ["amount": CurrencyFormatter.formatSats(547)]
        ))
        XCTAssertNil(app.contactPaymentContext)
        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertTrue(manager.requestPresentation(request))
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
    }

    func testMinimumOnchainRequestCanOpenPayment() async throws {
        let method = PublicPaykitService.MethodId.onchainMethodId(network: Bitkit.Env.network, scriptType: .p2wpkh)
        let request = try XCTUnwrap(PaykitPaymentRequest(
            record: paymentRequestRecord(amount: "0.00000547", endpoints: [method.rawValue]), now: Date()
        ))
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        spendableOnchainBalanceSats: 100_000,
                        totalLightningBalanceSats: 0
                    )
                },
                canSendLightning: { _ in false }
            )
        )
        let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        XCTAssertTrue(app.claimContactPaymentContext(context))

        try await app.handleScannedData(
            "bitcoin:bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x",
            claimedContactPaymentContext: context
        )

        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertFalse(app.didRejectScannedPayment)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
        XCTAssertTrue(app.ownsContactPaymentContext(context))
    }

    func testLightningRequestBelowOnchainMinimumCanOpenPayment() throws {
        let request = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(amount: "0.000001"), now: Date()))
        var checkedAmount: UInt64?
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        spendableOnchainBalanceSats: 0,
                        totalLightningBalanceSats: 10000
                    )
                },
                canSendLightning: {
                    checkedAmount = $0
                    return true
                }
            )
        )
        XCTAssertTrue(app.claimContactPaymentContext(ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)))
        let data = LnurlPayData(
            uri: "https://example.com/pay", callback: "https://example.com/callback",
            minSendable: 1000, maxSendable: 5_000_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )

        try app.handleLnurlPayInvoice(data)

        XCTAssertEqual(checkedAmount, 100)
        XCTAssertNotNil(app.lnurlPayData)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
        XCTAssertFalse(app.didRejectScannedPayment)
    }

    func testUnaffordableRequestUsesRequestedAmountAndStopsAutomaticPresentation() async throws {
        let clock = PaymentRequestTestClock(Date())
        let onchainMethod = PublicPaykitService.MethodId.onchainMethodId(network: Bitkit.Env.network, scriptType: .p2wpkh)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(amount: "0.00001", endpoints: [onchainMethod.rawValue]),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)
        let savings = OnchainReadinessSource()
        savings.current = .ready
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        spendableOnchainBalanceSats: 100,
                        totalLightningBalanceSats: 0
                    )
                },
                canSendLightning: { _ in false }
            ),
            onchainReadiness: savings
        )
        let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        XCTAssertTrue(app.claimContactPaymentContext(context))

        await sdk.pauseNextPaymentRequestList()
        let refresh = Task { await manager.refresh() }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }

        try await app.handleScannedData(
            "bitcoin:bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x",
            claimedContactPaymentContext: context
        )

        XCTAssertNil(app.scannedOnchainInvoice)
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertTrue(app.didRejectScannedPayment)

        var didResetWalletSendState = false
        PaykitPaymentRequestPresentationCoordinator.handleUnavailablePaymentRoute(
            request,
            app: app,
            manager: manager,
            resetWalletSendState: { didResetWalletSendState = true }
        )
        clock.advance(by: 2)

        XCTAssertTrue(didResetWalletSendState)
        XCTAssertNil(app.contactPaymentContext)
        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)

        await sdk.resumePaymentRequestList()
        _ = await refresh.value
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertTrue(manager.requestPresentation(request))
        XCTAssertEqual(manager.requestsForPresentation(), [request])
    }

    func testAmountMismatchIsVisibleAndStopsAutomaticPresentationUntilExplicitRetry() async throws {
        for userRequested in [false, true] {
            let clock = PaymentRequestTestClock(Date())
            let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
            let manager = paymentRequestManager(sdk: sdk, clock: clock)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            if userRequested {
                XCTAssertTrue(manager.requestPresentation(request))
            }
            var shownErrors: [PaykitPaymentRequestError] = []

            XCTAssertTrue(PaykitPaymentRequestPresentationCoordinator.handleAmountMismatch(
                PaykitPaymentRequestError.amountMismatch,
                request: request,
                manager: manager,
                showError: {
                    if let error = $0 as? PaykitPaymentRequestError {
                        shownErrors.append(error)
                    }
                }
            ))

            XCTAssertEqual(shownErrors, [.amountMismatch])
            clock.advance(by: 300)
            await manager.refresh()
            XCTAssertEqual(manager.pendingRequests, [request])
            XCTAssertTrue(manager.requestsForPresentation().isEmpty)
            XCTAssertTrue(manager.requestPresentation(request))
            XCTAssertEqual(manager.requestsForPresentation(), [request])
        }
    }

    func testTransientPresentationErrorRemainsRetryableWithoutMismatchToast() async throws {
        let clock = PaymentRequestTestClock(Date())
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)

        XCTAssertFalse(PaykitPaymentRequestPresentationCoordinator.handleAmountMismatch(
            PaykitPaymentRequestError.requestUnavailable,
            request: request,
            manager: manager,
            showError: { _ in XCTFail("Transient errors must not show a mismatch toast") }
        ))
        manager.deferPresentation(request)
        clock.advance(by: 2)
        XCTAssertEqual(manager.requestsForPresentation(), [request])
    }

    func testPresentationRetryUsesElapsedTimeAcrossWallClockChanges() async throws {
        for shift in [TimeInterval(-30 * 86400), TimeInterval(30 * 86400)] {
            let clock = PaymentRequestTestClock(Date())
            let manager = try paymentRequestManager(sdk: PaymentRequestSdkMock(records: [paymentRequestRecord()]), clock: clock)
            await manager.refresh()
            let request = try XCTUnwrap(manager.requestsForPresentation().first)
            manager.deferPresentation(request)

            clock.shiftWallClock(by: shift)
            XCTAssertTrue(manager.requestsForPresentation().isEmpty)
            clock.advance(by: 2)
            XCTAssertEqual(manager.requestsForPresentation(), [request])
        }
    }

    func testDeferredRequestUsesIncreasingPresentationBackoff() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)

        manager.deferPresentation(request)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)

        clock.advance(by: 2)
        XCTAssertEqual(manager.requestsForPresentation(), [request])

        manager.deferPresentation(request)
        clock.advance(by: 1)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)

        clock.advance(by: 1)
        XCTAssertEqual(manager.requestsForPresentation(), [request])
    }

    func testAutomaticDeferredRequestFallsBackToLowFrequencyRetries() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)

        for _ in 0 ..< 14 {
            XCTAssertEqual(manager.deferPresentation(request), .retryScheduled)
            XCTAssertTrue(manager.requestsForPresentation().isEmpty)
            clock.advance(by: 2)
            XCTAssertEqual(manager.requestsForPresentation(), [request])
        }

        XCTAssertEqual(manager.deferPresentation(request), .retryScheduled)
        clock.advance(by: 119)

        XCTAssertTrue(manager.requestsForPresentation().isEmpty)

        clock.advance(by: 1)

        XCTAssertEqual(manager.requestsForPresentation(), [request])
        XCTAssertEqual(manager.pendingRequests, [request])
    }

    func testRequestedDeferredRequestStopsAfterConfiguredRetries() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))

        for _ in 0 ..< 14 {
            XCTAssertEqual(manager.deferPresentation(request), .retryScheduled)
            XCTAssertTrue(manager.isWaitingForPresentationRetry(request))
            XCTAssertTrue(manager.requestsForPresentation().isEmpty)
            clock.advance(by: 2)
            XCTAssertEqual(manager.requestsForPresentation(), [request])
        }

        XCTAssertEqual(manager.deferPresentation(request), .requestedPresentationEnded)
        XCTAssertFalse(manager.isWaitingForPresentationRetry(request))

        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertNil(manager.requestedPresentationId)
        XCTAssertEqual(manager.pendingRequests, [request])
    }

    func testRequestedDeferredRequestReportsExpirationInsteadOfRetryExhaustion() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(1))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))

        clock.advance(by: 1)

        XCTAssertEqual(manager.deferPresentation(request), .requestExpired(wasRequested: true))
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertNil(manager.requestedPresentationId)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.requestedPresentationExpirationTrigger, 0)
        XCTAssertNil(manager.consumeExpiredRequestedPresentation())
        XCTAssertEqual(manager.silentExpirationTrigger, 0)
    }

    func testPendingRequestExpiringUnopenedIsReportedAsSilentExpiration() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertEqual(manager.silentExpirationTrigger, 0)

        clock.advance(by: 60)
        manager.reconcileExpiredRequests()

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.silentExpirationTrigger, 1)
        XCTAssertEqual(manager.silentlyExpiredRequests, [request])
        XCTAssertEqual(manager.requestedPresentationExpirationTrigger, 0)
    }

    func testOpeningAnExpiredRequestIsNotReportedAsSilentExpiration() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        clock.advance(by: 60)

        XCTAssertFalse(manager.requestPresentation(request))
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.silentExpirationTrigger, 0)
    }

    func testRefreshAfterExpiryReportsSilentExpiration() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        clock.advance(by: 60)
        await manager.refresh(forceFresh: true)

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.silentExpirationTrigger, 1)
        XCTAssertEqual(manager.silentlyExpiredRequests, [request])
    }

    func testReinstatedExpiredRequestIsReportedOnce() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()

        clock.shiftWallClock(by: 60)
        manager.reconcileExpiredRequests()
        XCTAssertEqual(manager.silentExpirationTrigger, 1)

        // A refresh taken before the expiry puts the request back, then it expires again.
        clock.shiftWallClock(by: -30)
        _ = await manager.refresh(forceFresh: true)
        XCTAssertEqual(manager.pendingRequests.count, 1)
        clock.shiftWallClock(by: 30)
        manager.reconcileExpiredRequests()

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.silentExpirationTrigger, 1)
    }

    func testRequestExpiringWhileBeingActedOnIsNotReportedAsSilentExpiration() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        await sdk.pauseNextAccept()

        let preparation = Task { try await manager.prepareForPayment(request) }
        try await waitUntil { await sdk.acceptIsPaused() }
        clock.shiftWallClock(by: 60)
        manager.reconcileExpiredRequests()
        await sdk.resumeAccept()
        _ = try? await preparation.value

        XCTAssertEqual(manager.silentExpirationTrigger, 0)
    }

    func testRequestedExpiryRestoredByRefreshIsNotReportedAgain() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))

        clock.shiftWallClock(by: 60)
        manager.reconcileExpiredRequests()
        XCTAssertEqual(manager.consumeExpiredRequestedPresentation(), request)

        // A refresh taken before the expiry puts the request back, then it expires again.
        clock.shiftWallClock(by: -30)
        _ = await manager.refresh(forceFresh: true)
        XCTAssertEqual(manager.pendingRequests.count, 1)
        clock.shiftWallClock(by: 30)
        manager.reconcileExpiredRequests()

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.silentExpirationTrigger, 0)
    }

    func testDismissingAnExpiredRequestIsNotReportedAsSilentExpiration() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        clock.advance(by: 60)

        do {
            try await manager.dismiss(request)
            XCTFail("Expected requestExpired")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestExpired)
        }
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.silentExpirationTrigger, 0)
    }

    func testRequestedExpirationSurvivesSuspendedResolution() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))
        var continuation: CheckedContinuation<Void, Never>?

        let presentationTask = Task {
            await manager.presentRequests { requests in
                XCTAssertEqual(requests, [request])
                await withCheckedContinuation { continuation = $0 }
            }
        }
        try await waitUntil { continuation != nil }
        XCTAssertTrue(manager.isCurrentPresentation(request))

        clock.advance(by: 60)
        manager.reconcileExpiredRequests()

        XCTAssertFalse(manager.isCurrentPresentation(request))
        XCTAssertNil(manager.requestedPresentationId)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.requestedPresentationExpirationTrigger, 1)
        XCTAssertEqual(manager.consumeExpiredRequestedPresentation(), request)
        XCTAssertNil(manager.consumeExpiredRequestedPresentation())
        XCTAssertEqual(manager.silentExpirationTrigger, 0)

        continuation?.resume()
        _ = await presentationTask.value
    }

    func testRequestedExpirationSurvivesPresentationRetryBackoff() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(1))),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))
        XCTAssertEqual(manager.deferPresentation(request), .retryScheduled)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)

        clock.advance(by: 1)
        manager.reconcileExpiredRequests()

        XCTAssertNil(manager.requestedPresentationId)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.requestedPresentationExpirationTrigger, 1)
        XCTAssertEqual(manager.consumeExpiredRequestedPresentation(), request)
        XCTAssertNil(manager.consumeExpiredRequestedPresentation())
    }

    func testPresentationDispatcherSurfacesExpirationAndRetryExhaustionToasts() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let expiredSdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(id: "expired-request", expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let expiredManager = paymentRequestManager(sdk: expiredSdk, clock: clock)
        await expiredManager.refresh()
        let expiredRequest = try XCTUnwrap(expiredManager.pendingRequests.first)
        XCTAssertTrue(expiredManager.requestPresentation(expiredRequest))

        let previousExpirationState = IncomingPaykitPaymentRequestPresentationState(expiredManager)
        clock.advance(by: 60)
        expiredManager.reconcileExpiredRequests()
        let expiredDispatches = IncomingPaykitPaymentRequestPresentationDispatcher.handleStateChange(
            from: previousExpirationState,
            to: IncomingPaykitPaymentRequestPresentationState(expiredManager),
            manager: expiredManager
        )

        XCTAssertEqual(
            expiredDispatches,
            [
                .presentFeedback(
                    IncomingPaykitPaymentRequestPresentationFeedback(
                        deferral: .requestExpired(wasRequested: true),
                        fallbackReason: .resolutionFailed
                    ),
                    expiredRequest
                ),
                .presentNext,
            ]
        )
        XCTAssertNil(expiredManager.consumeExpiredRequestedPresentation())

        let retrySdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let retryManager = paymentRequestManager(sdk: retrySdk, clock: clock)
        await retryManager.refresh()
        let retryRequest = try XCTUnwrap(retryManager.pendingRequests.first)
        XCTAssertTrue(retryManager.requestPresentation(retryRequest))

        for _ in 0 ..< 14 {
            XCTAssertEqual(retryManager.deferPresentation(retryRequest), .retryScheduled)
            clock.advance(by: 2)
        }

        let exhaustedFeedback = IncomingPaykitPaymentRequestPresentationDispatcher.feedback(
            deferring: retryRequest,
            reason: .resolutionFailed,
            with: retryManager
        )
        XCTAssertEqual(exhaustedFeedback.diagnosticReason, .resolutionFailed)
        XCTAssertTrue(exhaustedFeedback.isTerminal)
        XCTAssertEqual(exhaustedFeedback.toast?.titleKey, "wallet__payment_request")
        XCTAssertEqual(exhaustedFeedback.toast?.descriptionKey, "wallet__payment_request_unavailable")
        XCTAssertEqual(exhaustedFeedback.toast?.accessibilityIdentifier, "PaymentRequestUnavailableToast")
        XCTAssertNotNil(exhaustedFeedback.diagnosticMessage(for: retryRequest))
    }

    func testPresentationDispatcherLogsFirstAutomaticFailurePerReasonAndLifecycle() async throws {
        let counterparty = "pubky\(String(repeating: "y", count: 52))"
        let record = try paymentRequestRecord(counterparty: counterparty)
        let sdk = PaymentRequestSdkMock(records: [record])
        let clock = PaymentRequestTestClock(Date())
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        let firstFeedback = IncomingPaykitPaymentRequestPresentationDispatcher.feedback(
            deferring: request,
            reason: .noSupportedEndpoint,
            with: manager
        )
        clock.advance(by: 2)
        let repeatedFeedback = IncomingPaykitPaymentRequestPresentationDispatcher.feedback(
            deferring: request,
            reason: .noSupportedEndpoint,
            with: manager
        )
        clock.advance(by: 2)
        let changedReasonFeedback = IncomingPaykitPaymentRequestPresentationDispatcher.feedback(
            deferring: request,
            reason: .invalidPaymentTarget,
            with: manager
        )

        let firstMessage = try XCTUnwrap(firstFeedback.diagnosticMessage(for: request))
        XCTAssertFalse(firstFeedback.isTerminal)
        XCTAssertNil(firstFeedback.toast)
        XCTAssertEqual(
            firstMessage,
            "Rejected incoming Paykit payment request presentation: category=resolution reason=no_supported_endpoint " +
                "counterparty=\(PaykitPaymentRequestDiagnostics.redactedCounterparty(counterparty))"
        )
        XCTAssertFalse(firstMessage.contains(counterparty))
        XCTAssertNil(repeatedFeedback.diagnosticMessage(for: request))
        XCTAssertEqual(
            changedReasonFeedback.diagnosticMessage(for: request),
            "Rejected incoming Paykit payment request presentation: category=presentation reason=invalid_payment_target " +
                "counterparty=\(PaykitPaymentRequestDiagnostics.redactedCounterparty(counterparty))"
        )

        await sdk.setRecords([])
        await manager.refresh()
        await sdk.setRecords([record])
        await manager.refresh()
        let reappearedRequest = try XCTUnwrap(manager.pendingRequests.first)
        let reappearedFeedback = IncomingPaykitPaymentRequestPresentationDispatcher.feedback(
            deferring: reappearedRequest,
            reason: .noSupportedEndpoint,
            with: manager
        )

        XCTAssertNotNil(reappearedFeedback.diagnosticMessage(for: reappearedRequest))
    }

    func testPresentationDispatcherAdvancesQueueAfterRequestedExpiration() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(id: "request-a", expiresAt: timestamp(now.addingTimeInterval(1))),
            paymentRequestRecord(
                id: "request-b",
                counterparty: "pubkypayee-b",
                expiresAt: timestamp(now.addingTimeInterval(60))
            ),
        ])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let requestA = try XCTUnwrap(manager.pendingRequests.first { $0.paymentRequestId == "request-a" })
        let requestB = try XCTUnwrap(manager.pendingRequests.first { $0.paymentRequestId == "request-b" })
        XCTAssertTrue(manager.requestPresentation(requestA))
        XCTAssertEqual(manager.deferPresentation(requestA), .retryScheduled)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)

        let previous = IncomingPaykitPaymentRequestPresentationState(manager)
        clock.advance(by: 1)
        manager.reconcileExpiredRequests()

        XCTAssertNil(manager.requestedPresentationId)
        XCTAssertEqual(manager.requestsForPresentation(), [requestB])

        let dispatches = IncomingPaykitPaymentRequestPresentationDispatcher.handleStateChange(
            from: previous,
            to: IncomingPaykitPaymentRequestPresentationState(manager),
            manager: manager
        )
        XCTAssertEqual(
            dispatches,
            [
                .presentFeedback(
                    IncomingPaykitPaymentRequestPresentationFeedback(
                        deferral: .requestExpired(wasRequested: true),
                        fallbackReason: .resolutionFailed
                    ),
                    requestA
                ),
                .presentNext,
            ]
        )
        XCTAssertNil(manager.consumeExpiredRequestedPresentation())
    }

    func testPendingRequestArrivalDispatchesPresentationBeforeRefreshFinishes() async throws {
        let sdk = PaymentRequestSdkMock(records: [])
        let notificationCenter = PaykitSubscriptionNotificationCenterMock()
        let manager = paymentRequestManager(
            sdk: sdk,
            subscriptionNotificationScheduler: PaykitSubscriptionNotificationScheduler(center: notificationCenter)
        )
        await manager.refresh()
        let previous = IncomingPaykitPaymentRequestPresentationState(manager)
        try await sdk.setRecords([paymentRequestRecord()])
        await notificationCenter.pauseNextPendingRequests()
        let refreshTask = Task { await manager.refresh() }
        try await waitUntil { await notificationCenter.isPendingRequestsPaused }

        let current = IncomingPaykitPaymentRequestPresentationState(manager)
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let dispatches = IncomingPaykitPaymentRequestPresentationDispatcher.handleStateChange(
            from: previous,
            to: current,
            manager: manager
        )
        XCTAssertEqual(dispatches, [.presentNext])
        XCTAssertEqual(manager.requestsForPresentation(), [request])
        XCTAssertTrue(IncomingPaykitPaymentRequestPresentationDispatcher.handleStateChange(
            from: current,
            to: IncomingPaykitPaymentRequestPresentationState(manager),
            manager: manager
        ).isEmpty)

        await notificationCenter.resumePendingRequests()
        _ = await refreshTask.value
    }

    func testRefreshPreservesUnavailableOutcomeForRequestedPresentation() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))

        var continuation: CheckedContinuation<Void, Never>?
        let presentationTask = Task {
            await manager.presentRequests { requests in
                XCTAssertEqual(requests, [request])
                await withCheckedContinuation { continuation = $0 }
            }
        }
        try await waitUntil { continuation != nil }
        XCTAssertTrue(manager.isCurrentPresentation(request))

        let previous = IncomingPaykitPaymentRequestPresentationState(manager)
        await sdk.setRecords([])
        await manager.refresh()

        XCTAssertFalse(manager.isCurrentPresentation(request))
        XCTAssertNil(manager.requestedPresentationId)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertEqual(manager.requestedPresentationUnavailableTrigger, 1)

        let dispatches = IncomingPaykitPaymentRequestPresentationDispatcher.handleStateChange(
            from: previous,
            to: IncomingPaykitPaymentRequestPresentationState(manager),
            manager: manager
        )
        XCTAssertEqual(
            dispatches,
            [
                .presentFeedback(
                    IncomingPaykitPaymentRequestPresentationFeedback(
                        deferral: .requestedPresentationEnded,
                        fallbackReason: .resolutionFailed
                    ),
                    request
                ),
            ]
        )
        XCTAssertNil(manager.consumeUnavailableRequestedPresentation())

        continuation?.resume()
        _ = await presentationTask.value
    }

    func testRefreshRecordsUnavailableBeforeSuspendedNotificationSynchronization() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60))),
        ])
        let notificationCenter = PaykitSubscriptionNotificationCenterMock()
        let notificationScheduler = PaykitSubscriptionNotificationScheduler(center: notificationCenter)
        let manager = paymentRequestManager(
            sdk: sdk,
            clock: clock,
            subscriptionNotificationScheduler: notificationScheduler
        )
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.requestPresentation(request))

        let previous = IncomingPaykitPaymentRequestPresentationState(manager)
        await sdk.setRecords([])
        await notificationCenter.pauseNextPendingRequests()
        let refreshTask = Task { await manager.refresh() }
        try await waitUntil { await notificationCenter.isPendingRequestsPaused }

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertNil(manager.requestedPresentationId)
        XCTAssertEqual(manager.requestedPresentationUnavailableTrigger, 1)

        clock.advance(by: 60)
        manager.reconcileExpiredRequests()

        XCTAssertEqual(manager.requestedPresentationExpirationTrigger, 0)
        await notificationCenter.resumePendingRequests()
        _ = await refreshTask.value

        let dispatches = IncomingPaykitPaymentRequestPresentationDispatcher.handleStateChange(
            from: previous,
            to: IncomingPaykitPaymentRequestPresentationState(manager),
            manager: manager
        )
        XCTAssertEqual(
            dispatches,
            [
                .presentFeedback(
                    IncomingPaykitPaymentRequestPresentationFeedback(
                        deferral: .requestedPresentationEnded,
                        fallbackReason: .resolutionFailed
                    ),
                    request
                ),
            ]
        )
        XCTAssertNil(manager.consumeUnavailableRequestedPresentation())
    }

    func testRetryDuringSuspendedNotificationSynchronizationStaysPresented() async throws {
        let record = try paymentRequestRecord(state: .accepted)
        let sdk = PaymentRequestSdkMock(records: [record])
        let notificationCenter = PaykitSubscriptionNotificationCenterMock()
        let notificationScheduler = PaykitSubscriptionNotificationScheduler(center: notificationCenter)
        let manager = paymentRequestManager(
            sdk: sdk,
            subscriptionNotificationScheduler: notificationScheduler,
            acceptedRecords: [record]
        )
        await manager.refresh()
        let acceptedRequest = try XCTUnwrap(manager.historyRequests.first)

        await notificationCenter.pauseNextPendingRequests()
        let refreshTask = Task { await manager.refresh() }
        try await waitUntil { await notificationCenter.isPendingRequestsPaused }

        let retryRequest = await manager.paymentRequestForRetry(acceptedRequest.id)
        let retriedRequest = try XCTUnwrap(retryRequest)
        XCTAssertTrue(manager.markPresentedIfPending(retriedRequest))
        XCTAssertEqual(manager.pendingRequests, [retriedRequest])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)

        await notificationCenter.resumePendingRequests()
        _ = await refreshTask.value

        XCTAssertEqual(manager.pendingRequests, [retriedRequest])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
    }

    func testInlineRequestClaimsDuringAcceptanceWithoutSeparateClaim() async throws {
        let sdk = try PaymentRequestSdkMock(records: [
            paymentRequestRecord(counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy"),
        ])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let peerReadsBeforeAcceptance = await sdk.linkedPeersCalls()

        try await manager.prepareForPayment(request)

        let snapshot = await sdk.snapshot()
        let peerReadsAfterAcceptance = await sdk.linkedPeersCalls()
        XCTAssertEqual(peerReadsAfterAcceptance, peerReadsBeforeAcceptance)
        XCTAssertEqual(snapshot.executionClaimCallCount, 0)
        XCTAssertEqual(snapshot.acceptedRequests.map(\.paymentRequestId), [request.paymentRequestId])
        XCTAssertTrue(manager.isApprovedForPayment(request))

        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: request.counterparty, state: .blocked)],
            requestCapabilitiesByPublicKey: [:]
        )
        do {
            try await manager.ensurePaymentAllowed(request)
            XCTFail("The final authorization must reject a newly blocked peer")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        XCTAssertFalse(manager.isApprovedForPayment(request))
    }

    func testInlineAcceptanceRejectsPeerBlockedWhileSdkAcceptanceIsPending() async throws {
        let record = try paymentRequestRecord(counterparty: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy")
        let sdk = PaymentRequestSdkMock(records: [record])
        let store = PaymentRequestPresentationMemoryStore()
        let manager = paymentRequestManager(sdk: sdk, acceptanceStore: store)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let peerReadsBeforeAcceptance = await sdk.linkedPeersCalls()
        await sdk.pauseNextAccept()

        let acceptance = Task { try await manager.prepareForPayment(request) }
        try await waitUntil { await sdk.acceptIsPaused() }
        let peerReadsDuringAcceptance = await sdk.linkedPeersCalls()
        XCTAssertEqual(peerReadsDuringAcceptance, peerReadsBeforeAcceptance)
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: request.counterparty, state: .blocked)],
            requestCapabilitiesByPublicKey: [:]
        )
        await sdk.resumeAccept()

        do {
            try await acceptance.value
            XCTFail("Atomic acceptance must reject the current blocked peer")
        } catch {
            guard case PaykitError.Policy = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
        XCTAssertEqual(snapshot.executionClaimCallCount, 0)
        XCTAssertFalse(manager.isApprovedForPayment(request))
        XCTAssertTrue(try store.load(identity: "pubky\(String(repeating: "z", count: 52))").isEmpty)
    }

    func testInlineRequestCannotAcceptAnotherAppsExecutionClaim() async throws {
        var record = try paymentRequestRecord()
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        record.executionClaimAppId = "other-app"
        await sdk.setRecords([record])

        do {
            try await manager.prepareForPayment(request)
            XCTFail("Expected execution claim rejection")
        } catch {
            XCTAssertEqual(error as? PaymentRequestSdkMockError, .requestMissing)
        }

        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.executionClaimCallCount, 0)
        XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
        XCTAssertFalse(manager.isApprovedForPayment(request))
    }

    func testPreparationConsumesBeforeAccepting() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        var didConsume = false

        try await manager.prepareForPayment(request) {
            let snapshot = await sdk.snapshot()
            XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
            XCTAssertEqual(snapshot.executionClaimCallCount, 1)
            didConsume = true
        }

        XCTAssertTrue(didConsume)
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.acceptedRequests.map(\.paymentRequestId), [request.paymentRequestId])
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testPreparationFailureDefersPresentedRequest() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.markPresentedIfPending(request))

        do {
            try await manager.prepareForPayment(request) {
                throw PaymentRequestSdkMockError.preparation
            }
            XCTFail("Expected payment preparation to fail")
        } catch {
            XCTAssertEqual(error as? PaymentRequestSdkMockError, .preparation)
        }

        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.acceptedRequests.isEmpty)

        clock.advance(by: 2)
        XCTAssertEqual(manager.requestsForPresentation(), [request])
    }

    func testHardwareFailureCleanupReleasesConsumptionAfterPrivateServiceRestart() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let counterparty = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(counterparty: counterparty, endpoints: [endpoint])])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let privateContext = PrivatePaykitPaymentContext(paymentAppsByEndpoint: [endpoint: "bitkit"], paymentListVersion: 7)
        let context = ContactPaymentContext(publicKey: counterparty, privatePaymentContext: privateContext, incomingPaymentRequest: request)
        let app = AppViewModel()
        XCTAssertTrue(app.claimContactPaymentContext(context))
        let privateService = PrivatePaykitService()
        let priorContext = PrivatePaykitPaymentContext(paymentAppsByEndpoint: [endpoint: "bitkit"], paymentListVersion: 6)
        try await privateService.consumePrivatePaymentList(publicKey: counterparty, context: priorContext, attemptId: UUID())
        let store = HardwarePaymentProofMemoryStore()
        let identity = "pubky" + String(repeating: "z", count: 52)
        let walletId = "trezor:original-ios-wallet"
        let proofService = PaykitPaymentProofService(
            sdk: sdk,
            store: store,
            hardwareTransactionLookup: PaymentProofHardwareLookup(result: .failure(NSError(domain: "fixture", code: 1))),
            logInfo: { _ in },
            logWarning: { _ in }
        )
        try await proofService.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        let previousVersion = await privateService.consumedPaymentListVersion(publicKey: counterparty)
        XCTAssertEqual(previousVersion, 6)
        try await manager.prepareForPayment(request) {
            try await privateService.consumePrivatePaymentList(publicKey: counterparty, context: privateContext, attemptId: context.id)
        }
        let signed = HwFundingSignedTx(
            serializedTx: "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300",
            miningFeeSats: 141,
            feeRate: 2,
            totalSpent: request.amount.atomic + 141
        )
        try await proofService.markOnchainPaymentStarted(
            request,
            address: "bcrt1qhardwarecleanup",
            hardwareWalletId: walletId,
            paymentIdentity: identity,
            signedTx: signed,
            privatePaymentListVersion: privateContext.paymentListVersion,
            previousPrivatePaymentListVersion: previousVersion
        )
        let snapshot = try await proofService.backupSnapshot()
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode([PaykitPaymentStateBackup.Proof].self, from: encoded)
        let restored = try decoded.map { try $0.restored() }
        XCTAssertEqual(restored.first?.privatePaymentListVersion, 7)
        XCTAssertEqual(restored.first?.previousPrivatePaymentListVersion, 6)
        try await store.save(restored)
        // A new private service loads durable consumption but has no in-memory attempt ledger.
        let restartedPrivateService = PrivatePaykitService()
        let consumedBefore = await restartedPrivateService.state.contacts[counterparty]?.consumedPrivatePaymentListVersion
        XCTAssertEqual(consumedBefore, 7)
        await store.failNextSave()
        await SendSheet.cancelHardwareContactPayment(
            context, outcome: .definitePreBroadcastFailure, app: app, manager: manager,
            privatePaykitService: restartedPrivateService, paymentProofService: proofService, hardwareWalletId: walletId, paymentIdentity: identity
        )
        let retainedAfterFailure = await store.load()
        XCTAssertEqual(retainedAfterFailure, restored, "Failed proof deletion must retain the original receipt for retry")
        await SendSheet.cancelHardwareContactPayment(
            context, outcome: .definitePreBroadcastFailure, app: app, manager: manager,
            privatePaykitService: restartedPrivateService, paymentProofService: proofService, hardwareWalletId: walletId, paymentIdentity: identity
        )
        let remaining = await store.load()
        XCTAssertTrue(remaining.isEmpty)
        let consumedAfter = await PrivatePaykitService().state.contacts[counterparty]?.consumedPrivatePaymentListVersion
        XCTAssertEqual(consumedAfter, 6,
                       "Cancelling the unsent version must preserve the previously consumed boundary")
        let newerContext = PrivatePaykitPaymentContext(paymentAppsByEndpoint: [endpoint: "bitkit"], paymentListVersion: 8)
        try await restartedPrivateService.consumePrivatePaymentList(publicKey: counterparty, context: newerContext, attemptId: UUID())
        try await restartedPrivateService.releaseUnsentPaymentListVersion(publicKey: counterparty, version: 7)
        let newerVersion = await restartedPrivateService.state.contacts[counterparty]?.consumedPrivatePaymentListVersion
        XCTAssertEqual(newerVersion, 8, "Cleanup of the original receipt cannot release a newer version")
    }

    func testQueuedHardwareExpiryRestoresPreviousConsumptionAfterRestart() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
        let counterparty = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(counterparty: counterparty, endpoints: [endpoint])])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let privateContext = PrivatePaykitPaymentContext(paymentAppsByEndpoint: [endpoint: "bitkit"], paymentListVersion: 7)
        let context = ContactPaymentContext(publicKey: counterparty, privatePaymentContext: privateContext, incomingPaymentRequest: request)
        let app = AppViewModel()
        XCTAssertTrue(app.claimContactPaymentContext(context))
        let privateService = PrivatePaykitService()
        let priorContext = PrivatePaykitPaymentContext(paymentAppsByEndpoint: [endpoint: "bitkit"], paymentListVersion: 6)
        try await privateService.consumePrivatePaymentList(publicKey: counterparty, context: priorContext, attemptId: UUID())
        let store = HardwarePaymentProofMemoryStore()
        let identity = "pubky" + String(repeating: "z", count: 52)
        let walletId = "trezor:original-ios-wallet"
        let proofService = PaykitPaymentProofService(
            sdk: sdk,
            store: store,
            hardwareTransactionLookup: PaymentProofHardwareLookup(result: .failure(NSError(domain: "fixture", code: 1))),
            logInfo: { _ in },
            logWarning: { _ in }
        )
        try await proofService.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        let previousVersion = await privateService.consumedPaymentListVersion(publicKey: counterparty)
        XCTAssertEqual(previousVersion, 6)
        try await manager.prepareForPayment(request) {
            try await privateService.consumePrivatePaymentList(publicKey: counterparty, context: privateContext, attemptId: context.id)
        }
        let signed = HwFundingSignedTx(
            serializedTx: "02000000000101f7c5a048189164c6b05b07516b5dbb9c826c601d12dc4ed97f0069618b8b7c160100000000fdffffff024179010000000000160014f066a63663b0d464b31a7a88619beae011c3fb7be80300000000000016001483ea855bb508cb08ed9e8cf9152d8927871c19aa02473044022052c5a15ade616af16f314bcc2ae15bf4ef4996e0f2315794e647ba6c955745b602200f3095f4a7deb39a94716c0fd2001a2fbff1861a8ff0c2015739a40a62891c22012102cb13c86b55418d0e3bccf29115394e1fb6a9f209d3f59dc9bbb0805b253464cb724c0300",
            miningFeeSats: 141,
            feeRate: 2,
            totalSpent: request.amount.atomic + 141
        )
        try await proofService.markOnchainPaymentStarted(
            request,
            address: "bcrt1qhardwarecleanup",
            hardwareWalletId: walletId,
            paymentIdentity: identity,
            signedTx: signed,
            privatePaymentListVersion: privateContext.paymentListVersion,
            previousPrivatePaymentListVersion: previousVersion
        )
        let snapshot = try await proofService.backupSnapshot()
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode([PaykitPaymentStateBackup.Proof].self, from: encoded)
        let restored = try decoded.map { try $0.restored() }
        XCTAssertEqual(restored.first?.privatePaymentListVersion, 7)
        XCTAssertEqual(restored.first?.previousPrivatePaymentListVersion, 6)
        try await store.save(restored)
        // A new private service loads durable consumption but has no in-memory attempt ledger.
        let restartedPrivateService = PrivatePaykitService()
        let consumedBefore = await restartedPrivateService.state.contacts[counterparty]?.consumedPrivatePaymentListVersion
        XCTAssertEqual(consumedBefore, 7)
        await store.failNextSave()
        let failed = await proofService.clearHardwareCandidateBeforeDispatch(
            requestId: request.id, paymentIdentity: identity, walletId: walletId,
            serializedTx: signed.serializedTx, privatePaykitService: restartedPrivateService
        )
        XCTAssertFalse(failed)
        let retainedAfterFailure = await store.load()
        XCTAssertEqual(retainedAfterFailure, restored)
        let retainedVersion = await PrivatePaykitService().state.contacts[counterparty]?.consumedPrivatePaymentListVersion
        XCTAssertEqual(retainedVersion, 7, "A failed deletion must retain consumption with the signed receipt")
        // A process can restart after the version release but before proof removal finishes.
        try await restartedPrivateService.releaseUnsentPaymentListVersion(publicKey: counterparty, version: 7, previousVersion: 6)
        let recoveredPrivateService = PrivatePaykitService()
        let recoveredReceipt = try await proofService.retainedHardwareOnchainPayment(
            requestId: request.id, paymentIdentity: identity, walletId: walletId,
            address: "bcrt1qhardwarecleanup", amountSats: request.amount.atomic,
            privatePaykitService: recoveredPrivateService
        )
        XCTAssertEqual(recoveredReceipt?.signedTx, signed)
        let recoveredVersion = await PrivatePaykitService().state.contacts[counterparty]?.consumedPrivatePaymentListVersion
        XCTAssertEqual(recoveredVersion, 7, "Restored receipt must consume its original version before retry")
        let cleared = await proofService.clearHardwareCandidateBeforeDispatch(
            requestId: request.id, paymentIdentity: identity, walletId: walletId,
            serializedTx: signed.serializedTx, privatePaykitService: recoveredPrivateService
        )
        XCTAssertTrue(cleared)
        let remaining = await store.load()
        XCTAssertTrue(remaining.isEmpty)
        let consumedAfter = await PrivatePaykitService().state.contacts[counterparty]?.consumedPrivatePaymentListVersion
        XCTAssertEqual(consumedAfter, 6,
                       "Cancelling the unsent version must preserve the previously consumed boundary")
        let newerContext = PrivatePaykitPaymentContext(paymentAppsByEndpoint: [endpoint: "bitkit"], paymentListVersion: 8)
        try await restartedPrivateService.consumePrivatePaymentList(publicKey: counterparty, context: newerContext, attemptId: UUID())
        try await restartedPrivateService.releaseUnsentPaymentListVersion(publicKey: counterparty, version: 7)
        let newerVersion = await restartedPrivateService.state.contacts[counterparty]?.consumedPrivatePaymentListVersion
        XCTAssertEqual(newerVersion, 8, "Cleanup of the original receipt cannot release a newer version")
    }

    func testHardwareFailureCleanupPreservesConsumptionProofAndRetryOwnership() async throws {
        snapshotAppDefaultsDomain()
        let counterparty = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let cases: [(outcome: PrivatePaymentListSendOutcome, started: Bool, ownsContext: Bool, paid: Bool)] = [
            (.definitePreBroadcastFailure, true, true, false),
            (.definitePreBroadcastFailure, false, true, false),
            (.uncertain, true, true, false),
            (.definitePreBroadcastFailure, true, false, false),
            (.definitePreBroadcastFailure, true, true, true),
        ]

        for testCase in cases {
            UserDefaults.standard.removeObject(forKey: PrivatePaykitService.cacheStateKey)
            let privateService = PrivatePaykitService()
            let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(counterparty: counterparty, endpoints: [endpoint])])
            let manager = paymentRequestManager(sdk: sdk)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            let app = AppViewModel()
            let privateContext = PrivatePaykitPaymentContext(paymentAppsByEndpoint: [endpoint: "bitkit"], paymentListVersion: 7)
            let context = ContactPaymentContext(
                publicKey: counterparty,
                privatePaymentContext: privateContext,
                incomingPaymentRequest: request,
                isInitialSubscriptionPayment: true
            )
            XCTAssertTrue(app.claimContactPaymentContext(context))
            let proofStore = HardwarePaymentProofMemoryStore()
            let proofService = PaykitPaymentProofService(
                sdk: sdk,
                store: proofStore,
                logInfo: { _ in },
                logWarning: { _ in }
            )
            try await proofService.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
            try await manager.prepareForPayment(request) {
                try await privateService.consumePrivatePaymentList(publicKey: counterparty, context: privateContext, attemptId: context.id)
            }
            if testCase.started {
                try await proofService.markOnchainPaymentStarted(request, address: "bcrt1qhardwarecleanup")
            }
            let preparedProofs = await proofStore.load()
            XCTAssertEqual(preparedProofs.count, 1)
            let acceptedRecord = try paymentRequestRecord(
                counterparty: counterparty,
                state: testCase.paid ? .proofSubmitted : .accepted,
                endpoints: [endpoint]
            )
            await sdk.setRecords([acceptedRecord])
            if !testCase.paid {
                await sdk.setLinkedPeersError(.linkedPeers)
                do {
                    try await manager.ensurePaymentAllowed(request)
                    XCTFail("Expected final authorization to fail")
                } catch {
                    XCTAssertEqual(error as? PaymentRequestSdkMockError, .linkedPeers)
                }
                await sdk.setLinkedPeersError(nil)
                try await manager.ensurePaymentAllowed(request)
            }
            if !testCase.ownsContext {
                app.contactPaymentContext = ContactPaymentContext(publicKey: counterparty)
            }
            let contextBeforeCleanup = app.contactPaymentContext

            await SendSheet.cancelHardwareContactPayment(
                context,
                outcome: testCase.outcome,
                app: app,
                manager: manager,
                privatePaykitService: privateService,
                paymentProofService: proofService
            )

            let persistedVersion = await PrivatePaykitService().state.contacts[counterparty]?
                .consumedPrivatePaymentListVersion
            let remainingProofs = await proofStore.load()
            if testCase.outcome == .uncertain {
                XCTAssertEqual(persistedVersion, privateContext.paymentListVersion)
                XCTAssertEqual(remainingProofs, preparedProofs)
                XCTAssertEqual(app.contactPaymentContext, contextBeforeCleanup)
                do {
                    try await privateService.consumePrivatePaymentList(publicKey: counterparty, context: privateContext, attemptId: UUID())
                    XCTFail("Uncertain sends must keep the private list consumed")
                } catch PrivatePaykitError.paymentListAlreadyConsumed {}
                let restartedProofService = PaykitPaymentProofService(sdk: sdk, store: proofStore, logInfo: { _ in }, logWarning: { _ in })
                do {
                    try await restartedProofService.prepare(
                        request: request,
                        paymentAppId: "bitkit",
                        paymentEndpointIdentifier: endpoint,
                        kind: .onchain
                    )
                    XCTFail("An uncertain started proof must prevent a new preparation")
                } catch PaykitPaymentRequestError.operationInProgress {}
            } else {
                XCTAssertNil(persistedVersion)
                XCTAssertTrue(remainingProofs.isEmpty)
                if testCase.ownsContext, !testCase.paid {
                    let retriedContext = try XCTUnwrap(app.contactPaymentContext)
                    let retriedRequest = try XCTUnwrap(retriedContext.incomingPaymentRequest)
                    XCTAssertEqual(retriedContext.id, context.id)
                    XCTAssertEqual(retriedContext.publicKey, context.publicKey)
                    XCTAssertEqual(retriedContext.privatePaymentContext, context.privatePaymentContext)
                    XCTAssertEqual(retriedContext.isInitialSubscriptionPayment, context.isInitialSubscriptionPayment)
                    XCTAssertEqual(retriedRequest.lifecycleState, .accepted)
                    try await proofService.prepare(
                        request: retriedRequest,
                        paymentAppId: "bitkit",
                        paymentEndpointIdentifier: endpoint,
                        kind: .onchain
                    )
                    try await manager.prepareForPayment(retriedRequest) {
                        try await privateService.consumePrivatePaymentList(
                            publicKey: counterparty, context: privateContext, attemptId: retriedContext.id
                        )
                    }
                    XCTAssertTrue(manager.isApprovedForPayment(retriedRequest))
                } else {
                    XCTAssertEqual(app.contactPaymentContext, contextBeforeCleanup)
                }
            }
            let snapshot = await sdk.snapshot()
            XCTAssertEqual(snapshot.acceptedRequests.map(\.paymentRequestId), [request.paymentRequestId])
        }
    }

    func testFailedAcceptanceDropsRequestRemovedFromAuthoritativeQueue() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        await sdk.failNextAcceptAfterRemoval()
        await sdk.setReceiveError(.process)
        let beforeFailure = await sdk.snapshot()

        do {
            try await manager.prepareForPayment(request)
            XCTFail("Expected payment request acceptance to fail")
        } catch {
            XCTAssertEqual(error as? PaymentRequestSdkMockError, .process)
        }

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        XCTAssertFalse(manager.isApprovedForPayment(request))
        let afterFailure = await sdk.snapshot()
        XCTAssertEqual(afterFailure.processCallCount, beforeFailure.processCallCount)
        XCTAssertEqual(afterFailure.receiveCallCount, beforeFailure.receiveCallCount)
        XCTAssertEqual(afterFailure.paymentRequestListCallCount, beforeFailure.paymentRequestListCallCount + 1)

        let firstFullRefresh = await manager.refresh()
        XCTAssertFalse(firstFullRefresh, "The inbox transport failure belongs to the next full refresh")
        let afterFullRefresh = await sdk.snapshot()
        XCTAssertEqual(afterFullRefresh.processCallCount, beforeFailure.processCallCount + 1)
        await sdk.setReceiveError(nil)
        let next = try paymentRequestRecord(id: "next")
        await sdk.setIncomingRecords([next])
        let recovered = await manager.refresh()
        XCTAssertTrue(recovered)
        XCTAssertEqual(manager.pendingRequests.map(\.paymentRequestId), [next.paymentRequestId])
    }

    func testPreparationFailureRefreshKeepsProcessingGuardAndRejectsReplacementIdentity() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        await sdk.pauseNextPaymentRequestList()
        let preparation = Task {
            try await manager.prepareForPayment(request) {
                throw PaymentRequestSdkMockError.preparation
            }
        }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }
        XCTAssertFalse(manager.requestPresentation(request))
        do {
            try await manager.prepareForPayment(request)
            XCTFail("A pending failure refresh must keep the request in flight")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .operationInProgress)
        }
        let replacementIdentity = "pubky\(String(repeating: "y", count: 52))"
        manager.clear()
        manager.activate(identity: replacementIdentity)
        await sdk.setActiveIdentity(replacementIdentity)
        await sdk.resumePaymentRequestList()
        do {
            try await preparation.value
            XCTFail("Expected the original preparation failure")
        } catch {
            XCTAssertEqual(error as? PaymentRequestSdkMockError, .preparation)
        }
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertTrue(manager.historyRequests.isEmpty)
        XCTAssertFalse(manager.isApprovedForPayment(request))
    }

    func testDismissedRequestIsNotPresentedAgainWhenTheSdkListsItAsProposedAgain() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)
        XCTAssertTrue(manager.markPresentedIfPending(request))

        try await manager.dismiss(request)
        try await sdk.setRecords([paymentRequestRecord(state: .rejected)])
        await manager.refresh()
        XCTAssertTrue(manager.pendingRequests.isEmpty)

        try await sdk.setRecords([paymentRequestRecord()])
        await manager.refresh()
        XCTAssertEqual(manager.pendingRequests.map(\.id), [request.id])
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
    }

    func testFailedRejectionDropsRequestRemovedFromAuthoritativeQueue() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        await sdk.failNextRejectAfterRemoval()
        let beforeFailure = await sdk.snapshot()

        do {
            try await manager.reject(request)
            XCTFail("Expected payment request rejection to fail")
        } catch {
            XCTAssertEqual(error as? PaymentRequestSdkMockError, .process)
        }

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        let afterFailure = await sdk.snapshot()
        XCTAssertEqual(afterFailure.processCallCount, beforeFailure.processCallCount + 1)
        XCTAssertEqual(afterFailure.receiveCallCount, beforeFailure.receiveCallCount + 1)
    }

    func testInterruptedPreparationRemainsImmediatelyPresentableAfterForegroundOrUnlock() async throws {
        for interruption in [(isSceneActive: false, isUnlocked: true), (isSceneActive: true, isUnlocked: false)] {
            for userRequested in [false, true] {
                let clock = PaymentRequestTestClock(Date())
                let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
                let manager = paymentRequestManager(sdk: sdk, clock: clock)
                await manager.refresh()
                let request = try XCTUnwrap(manager.requestsForPresentation().first)
                if userRequested {
                    XCTAssertTrue(manager.requestPresentation(request))
                }
                let sheets = SheetViewModel()
                let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
                let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
                let invoice = OnChainInvoice(address: "bcrt1qexample", amountSatoshis: 0, label: nil, message: nil, params: nil)
                var isSceneActive = true
                var isUnlocked = true
                var walletResetCount = 0
                var continuation: CheckedContinuation<Void, Never>?

                let preparation = Task {
                    await manager.presentRequests { _ in
                        XCTAssertTrue(app.claimContactPaymentContext(context))
                        await withCheckedContinuation { continuation = $0 }
                        app.scannedOnchainInvoice = invoice
                        if PaykitPaymentRequestPresentationCoordinator.canPresentPreparedRequest(
                            isSceneActive: isSceneActive,
                            isUnlocked: isUnlocked,
                            context: context,
                            app: app,
                            resetWalletSendState: { walletResetCount += 1 }
                        ) {
                            sheets.showSheet(.send, data: SendConfig(view: .confirm))
                        }
                    }
                }
                try await waitUntil { continuation != nil }
                isSceneActive = interruption.isSceneActive
                isUnlocked = interruption.isUnlocked
                continuation?.resume()
                let interrupted = await preparation.value
                XCTAssertTrue(interrupted)

                XCTAssertNil(sheets.activeSheetConfiguration)
                XCTAssertNil(app.contactPaymentContext)
                XCTAssertFalse(app.hasSendPaymentTarget)
                XCTAssertEqual(walletResetCount, 1)
                XCTAssertEqual(manager.pendingRequests, [request])
                XCTAssertEqual(manager.requestsForPresentation(), [request])
                XCTAssertEqual(manager.requestedPresentationId, userRequested ? request.id : nil)

                isSceneActive = true
                isUnlocked = true
                let presented = await manager.presentRequests { requests in
                    XCTAssertEqual(requests, [request])
                    XCTAssertTrue(app.claimContactPaymentContext(context))
                    app.scannedOnchainInvoice = invoice
                    if PaykitPaymentRequestPresentationCoordinator.canPresentPreparedRequest(
                        isSceneActive: isSceneActive,
                        isUnlocked: isUnlocked,
                        context: context,
                        app: app,
                        resetWalletSendState: { walletResetCount += 1 }
                    ) {
                        sheets.showSheet(.send, data: SendConfig(view: .confirm))
                    }
                }
                XCTAssertTrue(presented)
                XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
                XCTAssertTrue(app.ownsContactPaymentContext(context))
                XCTAssertEqual(app.scannedOnchainInvoice?.address, invoice.address)
                XCTAssertEqual(walletResetCount, 1)
            }
        }
    }

    func testInterruptedPreparationPreservesReplacementPaymentContext() {
        let app = AppViewModel()
        let interruptedContext = ContactPaymentContext(publicKey: "pubkyold")
        let replacementContext = ContactPaymentContext(publicKey: "pubkynew")
        XCTAssertTrue(app.claimContactPaymentContext(interruptedContext))
        app.resetSendState()
        XCTAssertTrue(app.claimContactPaymentContext(replacementContext))
        app.scannedOnchainInvoice = OnChainInvoice(
            address: "bcrt1qreplacement", amountSatoshis: 0, label: nil, message: nil, params: nil
        )

        XCTAssertFalse(PaykitPaymentRequestPresentationCoordinator.canPresentPreparedRequest(
            isSceneActive: false,
            isUnlocked: false,
            context: interruptedContext,
            app: app,
            resetWalletSendState: { XCTFail("A replaced context must not reset wallet send state") }
        ))
        XCTAssertTrue(app.ownsContactPaymentContext(replacementContext))
        XCTAssertEqual(app.scannedOnchainInvoice?.address, "bcrt1qreplacement")
    }

    func testPresentationOperationIsNotReentered() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        var presentationCount = 0
        var continuation: CheckedContinuation<Void, Never>?

        let presentationTask = Task {
            await manager.presentRequests { _ in
                presentationCount += 1
                await withCheckedContinuation { continuation = $0 }
            }
        }
        try await waitUntil { continuation != nil }

        await manager.presentRequests { _ in presentationCount += 1 }
        XCTAssertEqual(presentationCount, 1)

        continuation?.resume()
        _ = await presentationTask.value
        await manager.presentRequests { _ in presentationCount += 1 }
        XCTAssertEqual(presentationCount, 2)
    }

    func testPreparingSheetRequiresCurrentPresentationSessionAndContext() async throws {
        let expiresAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up) + 60)
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(
            expiresAt: PaykitSubscriptionTimestamp.string(from: expiresAt)
        )])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let profile = PubkyProfileManager()
        profile.publicKey = "pubky\(String(repeating: "z", count: 52))"
        let session = try XCTUnwrap(profile.currentSession)

        await manager.presentRequests { requests in
            guard let request = requests.first else {
                XCTFail("Expected an incoming payment request")
                return
            }
            let preparation = IncomingPaykitPaymentRequestPreparation(request: request, session: session)
            XCTAssertEqual(preparation.visibleRequest(manager: manager, session: session, paymentContext: nil), request)
            XCTAssertNil(preparation.visibleRequest(manager: manager, session: nil, paymentContext: nil))
            profile.publicKey = "pubky\(String(repeating: "y", count: 52))"
            XCTAssertNil(preparation.visibleRequest(manager: manager, session: profile.currentSession, paymentContext: nil))
            XCTAssertNil(preparation.visibleRequest(manager: manager, session: session, paymentContext: nil, now: expiresAt))

            let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            preparation.paymentContext = context
            XCTAssertEqual(preparation.visibleRequest(manager: manager, session: session, paymentContext: context), request)
            XCTAssertNil(preparation.visibleRequest(manager: manager, session: session, paymentContext: nil))
            XCTAssertNil(preparation.visibleRequest(
                manager: manager,
                session: session,
                paymentContext: ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            ))

            XCTAssertTrue(manager.isCurrentPresentation(request))
            XCTAssertEqual(manager.deferPresentation(request), .retryScheduled)
            XCTAssertEqual(preparation.visibleRequest(manager: manager, session: session, paymentContext: context), request)
            manager.clear()
            XCTAssertFalse(manager.isCurrentPresentation(request))
            XCTAssertNil(preparation.visibleRequest(manager: manager, session: session, paymentContext: context))
        }
    }

    func testPreparingSheetClearsWhileCanceledPreparationIsStillSuspended() async throws {
        for manuallyRequested in [false, true] {
            let manager = try paymentRequestManager(sdk: PaymentRequestSdkMock(records: [paymentRequestRecord(
                metadata: #"{"note":"Dinner"}"#
            )]))
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            if manuallyRequested {
                XCTAssertTrue(manager.requestPresentation(request))
            }
            let profile = PubkyProfileManager()
            profile.publicKey = "pubky\(String(repeating: "z", count: 52))"
            let session = try XCTUnwrap(profile.currentSession)
            let preparation = IncomingPaykitPaymentRequestPreparation(request: request, session: session)
            var continuation: CheckedContinuation<Void, Never>?
            var preparationFinished = false
            let task = Task {
                await manager.presentRequests { requests in
                    XCTAssertEqual(requests, [request])
                    defer { preparation.clear() }
                    do {
                        try await preparation.whilePreparing {
                            await withCheckedContinuation { continuation = $0 }
                        }
                        XCTFail("Canceled preparation must not advance to confirmation")
                    } catch is CancellationError {
                    } catch {
                        XCTFail("Unexpected preparation error: \(error)")
                    }
                    preparationFinished = true
                }
            }
            defer { continuation?.resume() }
            try await waitUntil { continuation != nil }

            let visible = preparation.visibleRequest(manager: manager, session: session, paymentContext: nil)
            XCTAssertEqual(visible, request)
            XCTAssertEqual(visible?.note, "Dinner")
            XCTAssertEqual(manager.requestsForPresentation(), [request])
            XCTAssertFalse(manager.isApprovedForPayment(request))

            task.cancel()
            try await waitUntil { preparation.request == nil }
            XCTAssertFalse(preparationFinished)
            continuation?.resume()
            continuation = nil
            _ = await task.value
            XCTAssertNil(preparation.request)
            XCTAssertEqual(manager.requestsForPresentation(), [request])
        }
    }

    func testCanceledPreparationThrowsBeforeScheduledCleanup() async throws {
        let manager = try paymentRequestManager(sdk: PaymentRequestSdkMock(records: [paymentRequestRecord()]))
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let preparation = IncomingPaykitPaymentRequestPreparation(request: request, session: nil)
        let task = Task {
            do {
                try await preparation.whilePreparing {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                XCTFail("Canceled work returned before its scheduled UI cleanup")
            } catch is CancellationError {
            } catch {
                XCTFail("Unexpected preparation error: \(error)")
            }
        }
        await task.value
    }

    func testClosingPreparingSheetIgnoresLateCompletionAndLeavesNextRequestAvailable() async throws {
        for manuallyRequested in [false, true] {
            let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(id: "first"), paymentRequestRecord(id: "second")])
            let store = PaymentRequestPresentationMemoryStore()
            let manager = paymentRequestManager(sdk: sdk, presentationStore: store)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first { $0.paymentRequestId == "first" })
            let next = try XCTUnwrap(manager.pendingRequests.first { $0.paymentRequestId == "second" })
            if manuallyRequested {
                XCTAssertTrue(manager.requestPresentation(request))
            }
            let profile = PubkyProfileManager()
            profile.publicKey = "pubky\(String(repeating: "z", count: 52))"
            let session = try XCTUnwrap(profile.currentSession)
            let preparation = IncomingPaykitPaymentRequestPreparation(request: request, session: session)
            let sheets = SheetViewModel()
            let app = AppViewModel()
            let identity = try XCTUnwrap(profile.publicKey)
            let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            XCTAssertTrue(app.claimContactPaymentContext(context))
            preparation.paymentContext = context
            sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation, onDismiss: {
                manager.dismissPreparingRequest(request)
                preparation.clear()
            }))
            var continuation: CheckedContinuation<Void, Never>?
            let task = Task {
                await manager.presentRequests { _ in
                    if manuallyRequested {
                        XCTAssertEqual(manager.deferPresentation(request), .retryScheduled)
                    }
                    await withCheckedContinuation { continuation = $0 }
                    XCTAssertFalse(preparation.complete(route: .confirm, manager: manager, session: session, app: app, sheets: sheets))
                }
            }
            try await waitUntil { continuation != nil }
            XCTAssertEqual(preparation.visibleRequest(manager: manager, session: session, paymentContext: context), request)

            if manuallyRequested {
                sheets.hideSheet()
            } else {
                sheets.sendSheetItem = nil
            }
            app.resetSendState()
            XCTAssertEqual(Set(manager.pendingRequests.map(\.id)), [request.id, next.id])
            XCTAssertEqual(manager.requestsForPresentation(), [next])
            XCTAssertNil(manager.requestedPresentationId)
            XCTAssertTrue(try store.load(identity: identity).isEmpty)
            XCTAssertFalse(manager.isApprovedForPayment(request))

            continuation?.resume()
            _ = await task.value
            await manager.presentRequests { XCTAssertEqual($0, [next]) }
            await manager.refresh()
            XCTAssertEqual(manager.requestsForPresentation(), [next])
            XCTAssertTrue(try store.load(identity: identity).isEmpty)

            let restored = paymentRequestManager(sdk: sdk, presentationStore: store)
            await restored.refresh()
            XCTAssertEqual(Set(restored.requestsForPresentation().map(\.id)), [request.id, next.id])
            XCTAssertTrue(manager.requestPresentation(request))
            XCTAssertEqual(manager.requestsForPresentation(), [request])
            await manager.presentRequests { _ in manager.dismissPreparingRequest(request) }
            manager.activate(identity: "pubky\(String(repeating: "y", count: 52))")
            manager.activate(identity: identity)
            await manager.refresh()
            XCTAssertEqual(Set(manager.requestsForPresentation().map(\.id)), [request.id, next.id])
        }
    }

    func testPreparingRequestBecomesReadyInTheSameSendSheetAndPreservesExplicitRetry() async throws {
        let store = PaymentRequestPresentationMemoryStore()
        let clock = PaymentRequestTestClock(Date())
        let manager = try paymentRequestManager(sdk: PaymentRequestSdkMock(records: [paymentRequestRecord()]), clock: clock, presentationStore: store)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let profile = PubkyProfileManager()
        profile.publicKey = "pubky\(String(repeating: "z", count: 52))"
        let session = try XCTUnwrap(profile.currentSession)
        let preparation = IncomingPaykitPaymentRequestPreparation(request: request, session: session)
        let sheets = SheetViewModel()
        let app = AppViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation, onDismiss: {
            if preparation.resolvedRoute == nil, preparation.matchesSession(profile.currentSession), let request = preparation.request {
                manager.dismissPreparingRequest(request)
            }
            preparation.clear()
        }))
        let presentationID = sheets.activeSheetConfiguration?.presentationID
        XCTAssertTrue(sheets.sendSheetItem?.preparation === preparation)
        XCTAssertNil(app.contactPaymentContext)
        XCTAssertFalse(app.hasSendPaymentTarget)

        for _ in 0 ..< 2 {
            await manager.presentRequests { _ in
                XCTAssertEqual(manager.deferPresentation(request), .retryScheduled)
                XCTAssertFalse(manager.isCurrentPresentation(request))
                XCTAssertEqual(preparation.visibleRequest(manager: manager, session: session, paymentContext: nil), request)
            }
            XCTAssertEqual(preparation.visibleRequest(manager: manager, session: session, paymentContext: nil), request)
            XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, presentationID)
            XCTAssertFalse(manager.isApprovedForPayment(request))
            XCTAssertTrue(try store.load(identity: "pubky\(String(repeating: "z", count: 52))").isEmpty)
            clock.advance(by: 2)
        }

        await manager.presentRequests { _ in
            XCTAssertFalse(preparation.complete(route: .confirm, manager: manager, session: session, app: app, sheets: sheets))
            let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            XCTAssertTrue(app.claimContactPaymentContext(context))
            preparation.paymentContext = context
            let otherProfile = PubkyProfileManager()
            otherProfile.publicKey = "pubky\(String(repeating: "y", count: 52))"
            XCTAssertFalse(preparation.complete(route: .confirm, manager: manager, session: otherProfile.currentSession, app: app, sheets: sheets))
            app.scannedOnchainInvoice = OnChainInvoice(
                address: "bcrt1qrequest",
                amountSatoshis: request.amount.atomic,
                label: nil,
                message: nil,
                params: nil
            )
            XCTAssertTrue(preparation.complete(route: .confirm, manager: manager, session: session, app: app, sheets: sheets))
        }
        XCTAssertEqual(preparation.resolvedRoute, .confirm)
        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, presentationID)
        XCTAssertTrue(sheets.sendSheetItem?.preparation === preparation)
        XCTAssertEqual(manager.requestsForPresentation(), [request])
        XCTAssertFalse(manager.isApprovedForPayment(request))
        XCTAssertTrue(try store.load(identity: "pubky\(String(repeating: "z", count: 52))").isEmpty)
        XCTAssertTrue(manager.markPresentedIfPending(request))
        XCTAssertEqual(try store.load(identity: "pubky\(String(repeating: "z", count: 52))"), [request.id])

        app.resetSendState()
        XCTAssertTrue(manager.requestPresentation(request))
        sheets.hideSheet(reason: "Retrying incoming payment request with fresh private payment details")

        XCTAssertNil(preparation.request)
        XCTAssertNil(sheets.activeSheetConfiguration)
        XCTAssertEqual(manager.requestedPresentationId, request.id)
        XCTAssertEqual(manager.requestsForPresentation(), [request])
        XCTAssertFalse(manager.isApprovedForPayment(request))
        XCTAssertEqual(try store.load(identity: "pubky\(String(repeating: "z", count: 52))"), [request.id])
    }

    func testAppLockRemountsReadyRequestAndDismissalClearsItInEitherOrder() async throws {
        for (entryRoute, reviewPath, dismissBeforeDisappearance): (SendRoute, [SendRoute], Bool) in [
            (.confirm, [], false), (.confirm, [], true),
            (.amount, [.confirm], false), (.amount, [.confirm], true),
            (.amount, [.confirm, .pin], false), (.amount, [.confirm, .pin], true),
        ] {
            let selectsAsset = entryRoute == .amount
            let record: PaymentRequestRecord = if selectsAsset {
                try paymentRequestRecord(
                    amount: "1", asset: "usd",
                    conversion: .fixed(rates: [.init(asset: "btc", value: "0.00001"), .init(asset: "usdt", value: "1")]),
                    endpoints: [PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue, PublicPaykitService.MethodId.usdtArbitrum.rawValue]
                )
            } else {
                try paymentRequestRecord()
            }
            let sdk = PaymentRequestSdkMock(records: [record])
            let manager = paymentRequestManager(sdk: sdk)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            let profile = PubkyProfileManager()
            profile.publicKey = "pubky\(String(repeating: "z", count: 52))"
            let session = try XCTUnwrap(profile.currentSession)
            let preparation = IncomingPaykitPaymentRequestPreparation(request: request, session: session)
            let sheets = SheetViewModel()
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            let wallet = PaymentRequestSendWallet()
            let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            XCTAssertEqual(context.requiresAssetSelection, selectsAsset)
            let terms = try request.payment(using: .bitcoinLightningBolt11)
            XCTAssertTrue(app.claimContactPaymentContext(context))
            app.selectedWalletToPayFrom = .lightning
            app.paykitPaymentTerms = terms
            app.paykitReviewedAmount = terms.amount
            app.scannedLightningInvoice = LightningInvoice(
                bolt11: "test-invoice", paymentHash: String(repeating: "00", count: 32).hexaData,
                amountSatoshis: terms.amount.atomic, timestampSeconds: 0, expirySeconds: 0, isExpired: false,
                description: nil, networkType: .regtest, payeeNodeId: nil
            )
            preparation.paymentContext = context
            sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation, onDismiss: {
                preparation.dismiss(app: app, wallet: wallet, speed: .normal)
            }))
            await manager.presentRequests { _ in
                XCTAssertTrue(preparation.complete(route: entryRoute, manager: manager, session: session, app: app, sheets: sheets))
            }
            XCTAssertEqual(preparation.resolvedRoute, entryRoute)
            preparation.suspendForAppLock(sheets: sheets)
            XCTAssertTrue(preparation.isSuspendedForAppLock)
            XCTAssertTrue(preparation.retainReviewOnAppLock(
                root: entryRoute, path: reviewPath, isSubmittingPayment: false, isHardwarePayment: false,
                session: session, app: app, sheets: sheets
            ))
            XCTAssertEqual(preparation.resolvedRoute, .confirm)
            let presentationID = sheets.activeSheetConfiguration?.presentationID
            let item = try XCTUnwrap(sheets.sendSheetItem)
            let view = SendSheet(config: item)
                .environment(\.scenePhase, .active)
                .environment(manager)
                .environment(HwWalletManager())
                .environment(TrezorManager())
                .environmentObject(app)
                .environmentObject(wallet as WalletViewModel)
                .environmentObject(sheets)
                .environmentObject(NetworkMonitor())
                .environmentObject(SettingsViewModel.shared)
                .environmentObject(TagManager())
                .environmentObject(profile)
                .environmentObject(ActivityListViewModel())
                .environmentObject(ContactsManager())
                .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
                .environmentObject(FeeEstimatesManager())
            let host = UIHostingController(rootView: AnyView(view))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                ToastWindowManager.shared.hideToast()
            }
            try await waitUntil { wallet.feeRateLoadCount == 1 && PaykitPaymentActivity.shared.shouldDeferRefresh }
            XCTAssertEqual(wallet.sendAmountSats, terms.amount.atomic)
            XCTAssertFalse(manager.isApprovedForPayment(request))

            preparation.suspendForAppLock(sheets: sheets)
            host.rootView = AnyView(Color.clear)
            host.view.layoutIfNeeded()
            try await waitUntil { !PaykitPaymentActivity.shared.shouldDeferRefresh }
            XCTAssertEqual(app.contactPaymentContext, context)
            XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, presentationID)
            XCTAssertEqual(preparation.resolvedRoute, .confirm)

            host.rootView = AnyView(view)
            host.view.layoutIfNeeded()
            try await waitUntil { wallet.feeRateLoadCount == 2 && PaykitPaymentActivity.shared.shouldDeferRefresh }
            XCTAssertFalse(preparation.isSuspendedForAppLock)
            XCTAssertEqual(wallet.sendAmountSats, terms.amount.atomic)
            XCTAssertEqual(app.contactPaymentContext, context)
            XCTAssertEqual(app.scannedLightningInvoice?.bolt11, "test-invoice")
            XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
            XCTAssertEqual(app.paykitPaymentTerms, terms)
            XCTAssertEqual(app.paykitReviewedAmount, terms.amount)
            XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 2)
            XCTAssertFalse(manager.isApprovedForPayment(request))
            let snapshot = await sdk.snapshot()
            XCTAssertTrue(snapshot.acceptedRequests.isEmpty)

            preparation.suspendForAppLock(sheets: sheets)
            if dismissBeforeDisappearance {
                sheets.hideSheet()
            }
            host.rootView = AnyView(Color.clear)
            host.view.layoutIfNeeded()
            try await waitUntil { !PaykitPaymentActivity.shared.shouldDeferRefresh }
            if !dismissBeforeDisappearance {
                XCTAssertEqual(app.contactPaymentContext, context)
                sheets.hideSheet()
            }
            XCTAssertNil(app.contactPaymentContext)
            XCTAssertNil(wallet.sendAmountSats)
            XCTAssertNil(preparation.request)
            XCTAssertNil(sheets.activeSheetConfiguration)
            XCTAssertEqual(manager.pendingRequests, [request])
            XCTAssertTrue(manager.requestsForPresentation().isEmpty)
            XCTAssertFalse(manager.isApprovedForPayment(request))
            XCTAssertTrue(manager.requestPresentation(request))
            XCTAssertEqual(manager.requestsForPresentation(), [request])
        }
    }

    func testAppLockKeepsOtherRequestScreensUntilDismissal() async throws {
        for (entryRoute, usesUsdt): (SendRoute, Bool) in [(.amount, false), (.confirm, true)] {
            let record: PaymentRequestRecord = if entryRoute == .amount {
                try paymentRequestRecord(
                    amount: "1", asset: "usd",
                    conversion: .fixed(rates: [.init(asset: "btc", value: "0.00001"), .init(asset: "usdt", value: "1")]),
                    endpoints: [PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue, PublicPaykitService.MethodId.usdtArbitrum.rawValue]
                )
            } else {
                try paymentRequestRecord()
            }
            let sdk = PaymentRequestSdkMock(records: [record])
            let manager = paymentRequestManager(sdk: sdk)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            let profile = PubkyProfileManager()
            profile.publicKey = "pubky\(String(repeating: "z", count: 52))"
            let session = try XCTUnwrap(profile.currentSession)
            let preparation = IncomingPaykitPaymentRequestPreparation(request: request, session: session)
            let sheets = SheetViewModel()
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            let wallet = PaymentRequestSendWallet()
            let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            let terms = try request.payment(using: .bitcoinLightningBolt11)
            XCTAssertTrue(app.claimContactPaymentContext(context))
            app.selectedWalletToPayFrom = .lightning
            app.paykitPaymentTerms = terms
            app.paykitReviewedAmount = terms.amount
            app.paykitUsesUsdt = usesUsdt
            app.scannedLightningInvoice = LightningInvoice(
                bolt11: "test-invoice", paymentHash: String(repeating: "00", count: 32).hexaData,
                amountSatoshis: terms.amount.atomic, timestampSeconds: 0, expirySeconds: 0, isExpired: false,
                description: nil, networkType: .regtest, payeeNodeId: nil
            )
            preparation.paymentContext = context
            sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation, onDismiss: {
                preparation.dismiss(app: app, wallet: wallet, speed: .normal)
            }))
            await manager.presentRequests { _ in
                XCTAssertTrue(preparation.complete(route: entryRoute, manager: manager, session: session, app: app, sheets: sheets))
            }
            let presentationID = sheets.activeSheetConfiguration?.presentationID
            let item = try XCTUnwrap(sheets.sendSheetItem)
            var disappeared = false
            let view = SendSheet(config: item)
                .environment(\.scenePhase, .active)
                .environment(manager)
                .environment(HwWalletManager())
                .environment(TrezorManager())
                .environment(UsdtWalletManager(loadCredentials: { throw CancellationError() }))
                .environmentObject(app)
                .environmentObject(wallet as WalletViewModel)
                .environmentObject(sheets)
                .environmentObject(NetworkMonitor())
                .environmentObject(SettingsViewModel.shared)
                .environmentObject(TagManager())
                .environmentObject(profile)
                .environmentObject(ActivityListViewModel())
                .environmentObject(ContactsManager())
                .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
                .environmentObject(FeeEstimatesManager())
                .onDisappear { disappeared = true }
            let host = UIHostingController(rootView: AnyView(view))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                ToastWindowManager.shared.hideToast()
            }
            try await waitUntil {
                wallet.feeRateLoadCount == 1 && wallet.sendAmountSats == terms.amount.atomic && !item.state.isSetupPending
            }
            let amount = wallet.sendAmountSats
            XCTAssertEqual(amount, terms.amount.atomic)

            preparation.suspendForAppLock(sheets: sheets)
            host.rootView = AnyView(Color.clear)
            host.view.layoutIfNeeded()
            try await waitUntil { disappeared }
            XCTAssertTrue(preparation.isSuspendedForAppLock)
            XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, presentationID)
            XCTAssertEqual(app.contactPaymentContext, context)
            XCTAssertEqual(wallet.sendAmountSats, amount)
            XCTAssertEqual(app.paykitPaymentTerms, terms)
            XCTAssertFalse(item.state.didFinish)

            host.rootView = AnyView(view)
            host.view.layoutIfNeeded()
            try await waitUntil { !preparation.isSuspendedForAppLock }
            XCTAssertTrue(preparation.ownsResolvedContext(session: session, app: app, sheets: sheets))
            XCTAssertEqual(app.contactPaymentContext, context)
            XCTAssertEqual(wallet.sendAmountSats, amount)
            XCTAssertEqual(app.paykitPaymentTerms, terms)
            XCTAssertFalse(item.state.didFinish)
            XCTAssertFalse(manager.isApprovedForPayment(request))
            let snapshot = await sdk.snapshot()
            XCTAssertTrue(snapshot.acceptedRequests.isEmpty)

            sheets.hideSheet()
            XCTAssertNil(app.contactPaymentContext)
            XCTAssertNil(wallet.sendAmountSats)
            XCTAssertNil(preparation.request)
            XCTAssertNil(sheets.activeSheetConfiguration)
            XCTAssertEqual(manager.pendingRequests, [request])
        }
    }

    func testAppLockReviewRetentionRequiresCurrentUnsubmittedBitcoinContext() async throws {
        let record = try paymentRequestRecord(amount: "1", asset: "usd", conversion: .fixed(rates: [.init(asset: "btc", value: "0.00001")]))
        let manager = paymentRequestManager(sdk: PaymentRequestSdkMock(records: [record]))
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let profile = PubkyProfileManager()
        profile.publicKey = "pubky\(String(repeating: "z", count: 52))"
        let session = try XCTUnwrap(profile.currentSession)
        let preparation = IncomingPaykitPaymentRequestPreparation(request: request, session: session)
        let sheets = SheetViewModel()
        let app = AppViewModel()
        let wallet = PaymentRequestSendWallet()
        let context = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        XCTAssertTrue(app.claimContactPaymentContext(context))
        preparation.paymentContext = context
        sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: preparation))
        preparation.suspendForAppLock(sheets: sheets)
        XCTAssertFalse(preparation.isSuspendedForAppLock)
        await manager.presentRequests { _ in
            XCTAssertTrue(preparation.complete(route: .amount, manager: manager, session: session, app: app, sheets: sheets))
        }

        func retains(_ root: SendRoute = .confirm, path: [SendRoute] = [], submitting: Bool = false, hardware: Bool = false) -> Bool {
            preparation.retainReviewOnAppLock(
                root: root, path: path, isSubmittingPayment: submitting, isHardwarePayment: hardware,
                session: profile.currentSession, app: app, sheets: sheets
            )
        }

        XCTAssertFalse(retains())
        preparation.suspendForAppLock(sheets: sheets)
        XCTAssertTrue(preparation.isSuspendedForAppLock)
        XCTAssertEqual(preparation.resolvedRoute, .amount)
        XCTAssertFalse(retains(submitting: true))
        XCTAssertFalse(retains(hardware: true))
        let pending = OnchainSendPendingContext(attemptId: UUID(), walletId: "wallet", txid: nil)
        for route in [SendRoute.amount, .utxoSelection, .feeRate, .lnurlPayConfirm, .usdt(recipient: "recipient", amount: "1"),
                      .hardwareSign, .pending(paymentHash: nil, retryRoute: .confirm, paymentRequest: nil),
                      .onchainOperationPending(pending, requestId: request.id), .success(paymentId: "paid")]
        {
            XCTAssertFalse(retains(route))
            XCTAssertFalse(retains(route, path: [.pin]))
        }
        XCTAssertFalse(retains(.amount, path: [.lnurlPayConfirm, .pin]))
        XCTAssertFalse(retains(.confirm, path: [.lnurlPayConfirm, .pin]))
        XCTAssertFalse(retains(.pin))
        app.paykitUsesUsdt = true
        XCTAssertFalse(retains())
        app.paykitUsesUsdt = false
        XCTAssertEqual(preparation.resolvedRoute, .amount)
        XCTAssertTrue(retains(.amount, path: [.confirm, .pin]))
        XCTAssertTrue(retains(.confirm, path: [.pin]))
        XCTAssertEqual(preparation.resolvedRoute, .confirm)
        XCTAssertTrue(retains())

        let presentation = sheets.activeSheetConfiguration
        sheets.activeSheetConfiguration = SheetConfiguration(
            id: .send, data: SendConfig(view: .confirm, preparation: IncomingPaykitPaymentRequestPreparation(request: request, session: session))
        )
        XCTAssertFalse(retains())
        sheets.activeSheetConfiguration = presentation
        XCTAssertTrue(retains())
        profile.publicKey = "pubky\(String(repeating: "y", count: 52))"
        XCTAssertFalse(retains())
        XCTAssertFalse(preparation.ownsResolvedContext(session: profile.currentSession, app: app, sheets: sheets))
        profile.publicKey = session.publicKey
        XCTAssertTrue(retains())
        app.contactPaymentContext = nil
        XCTAssertFalse(retains())
        app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        XCTAssertFalse(retains())
        var changedRequestContext = context
        changedRequestContext.incomingPaymentRequest = nil
        app.contactPaymentContext = changedRequestContext
        XCTAssertFalse(retains())

        let replacementContext = ContactPaymentContext(publicKey: "other")
        app.contactPaymentContext = replacementContext
        wallet.sendAmountSats = 42
        preparation.dismiss(app: app, wallet: wallet, speed: .normal)
        XCTAssertEqual(app.contactPaymentContext, replacementContext)
        XCTAssertEqual(wallet.sendAmountSats, 42)
        XCTAssertNil(preparation.request)
        XCTAssertFalse(preparation.isSuspendedForAppLock)
        XCTAssertFalse(retains())
    }

    func testManualPaymentRetainsUnrelatedReminderThroughConfirmationAndRetry() async throws {
        defer { PaykitSubscriptionNotificationTargetStore.clear() }
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let manualRecord = try paymentRequestRecord(id: "manual")
        let reminderRecord = try paymentRequestRecord(
            id: "reminder", counterparty: "pubky\(String(repeating: "y", count: 52))", state: .activeRecurring,
            recurrence: PaymentRequestRecurrence(every: 1, unit: "month", startsAt: timestamp(now), anchor: timestamp(now), endsAt: nil)
        )
        let target = try XCTUnwrap(PaykitSubscriptionNotificationTarget(userInfo: [
            "payer_identity": "pubky\(String(repeating: "z", count: 52))",
            "payment_request_id": reminderRecord.paymentRequestId,
            "counterparty": reminderRecord.counterparty,
            "billing_period_starts_at": PaykitSubscriptionTimestamp.string(from: now),
        ]))
        let sdk = PaymentRequestSdkMock(records: [manualRecord])
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refresh(mode: .stored)
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let sheets = SheetViewModel()
        let app = AppViewModel()
        PaykitSubscriptionNotificationTargetStore.save(target)
        XCTAssertTrue(manager.requestPresentation(request))

        await IncomingPaykitPaymentRequestPresentationDispatcher.presentNextItem(
            manager: manager, sheets: sheets, canRetryPreparation: false,
            handleSubscriptionNotification: { XCTFail("A reminder must not block explicit Pay") },
            presentPaymentRequest: {
                XCTAssertEqual(manager.requestsForPresentation(), [request])
                sheets.showSheet(.send, data: SendConfig(view: .confirm))
            }
        )
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
        XCTAssertEqual(PaykitSubscriptionNotificationTargetStore.load(), target)

        var retriedPreparation = false
        await IncomingPaykitPaymentRequestPresentationDispatcher.presentNextItem(
            manager: manager, sheets: sheets, canRetryPreparation: true,
            handleSubscriptionNotification: { XCTFail("The preparing payment still owns the sheet") },
            presentPaymentRequest: { retriedPreparation = true }
        )
        XCTAssertTrue(retriedPreparation)
        XCTAssertTrue(app.claimContactPaymentContext(ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)))
        XCTAssertTrue(manager.markPresentedIfPending(request))

        await sdk.setRecords([manualRecord, reminderRecord])
        await manager.refresh(mode: .stored)
        let reminder = try XCTUnwrap(manager.pendingRequests.first(where: target.matches))
        XCTAssertFalse(IncomingPaykitPaymentRequestPresentationDispatcher.canHandleSubscriptionNotification(
            manager: manager,
            app: app,
            sheets: sheets
        ))
        await IncomingPaykitPaymentRequestPresentationDispatcher.presentNextItem(
            manager: manager, sheets: sheets, canRetryPreparation: false,
            handleSubscriptionNotification: { XCTFail("A ready reminder must not replace confirmation") },
            presentPaymentRequest: { XCTFail("Confirmation must retain its payment") }
        )
        XCTAssertEqual(PaykitSubscriptionNotificationTargetStore.load(), target)

        app.resetSendState()
        XCTAssertTrue(manager.requestPresentation(request))
        sheets.hideSheet(reason: "Retrying incoming payment request with fresh private payment details")
        await IncomingPaykitPaymentRequestPresentationDispatcher.presentNextItem(
            manager: manager, sheets: sheets, canRetryPreparation: false,
            handleSubscriptionNotification: { XCTFail("Explicit retry must keep priority over the ready reminder") },
            presentPaymentRequest: {
                XCTAssertEqual(manager.requestsForPresentation(), [request])
                sheets.showSheet(.send, data: SendConfig(view: .confirm, onDismiss: { manager.dismissPreparingRequest(request) }))
            }
        )
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
        XCTAssertEqual(PaykitSubscriptionNotificationTargetStore.load(), target)

        sheets.hideSheet()
        XCTAssertTrue(IncomingPaykitPaymentRequestPresentationDispatcher.canHandleSubscriptionNotification(
            manager: manager,
            app: app,
            sheets: sheets
        ))
        await IncomingPaykitPaymentRequestPresentationDispatcher.presentNextItem(
            manager: manager, sheets: sheets, canRetryPreparation: false,
            handleSubscriptionNotification: {
                XCTAssertEqual(PaykitSubscriptionNotificationTargetStore.load(), target)
                XCTAssertTrue(manager.requestPresentation(reminder))
                sheets.showSheet(.send, data: SendConfig(view: .confirm))
            },
            presentPaymentRequest: { XCTFail("The reminder handler owns its presentation") }
        )
        XCTAssertEqual(manager.requestedPresentationId, reminder.id)
        XCTAssertNil(PaykitSubscriptionNotificationTargetStore.load())
    }

    func testSubscriptionNotificationWaitsForExplicitSelectionAndActivePaymentOwnership() async throws {
        let manager = try paymentRequestManager(sdk: PaymentRequestSdkMock(records: [paymentRequestRecord()]))
        await manager.refresh(mode: .stored)
        let request = try XCTUnwrap(manager.pendingRequests.first)
        let sheets = SheetViewModel()
        let app = AppViewModel()
        func canHandleNotification() -> Bool {
            IncomingPaykitPaymentRequestPresentationDispatcher.canHandleSubscriptionNotification(manager: manager, app: app, sheets: sheets)
        }
        XCTAssertTrue(canHandleNotification())
        XCTAssertTrue(manager.requestPresentation(request))
        XCTAssertFalse(canHandleNotification())
        manager.dismissPreparingRequest(request)
        XCTAssertTrue(canHandleNotification())

        XCTAssertTrue(app.claimContactPaymentContext(ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)))
        XCTAssertFalse(canHandleNotification())
        app.resetSendState()
        XCTAssertTrue(canHandleNotification())
        for sheet in [SheetID.send, .scanner] {
            sheets.showSheet(sheet)
            XCTAssertFalse(canHandleNotification())
            await IncomingPaykitPaymentRequestPresentationDispatcher.presentNextItem(
                manager: manager, sheets: sheets, canRetryPreparation: false,
                handleSubscriptionNotification: { XCTFail("The active sheet must retain ownership") },
                presentPaymentRequest: { XCTFail("The active sheet must retain ownership") }
            )
            XCTAssertEqual(sheets.activeSheetConfiguration?.id, sheet)
            sheets.hideSheet()
            XCTAssertTrue(canHandleNotification())
        }
    }

    func testManualPresentationSupersedesInFlightAutomaticPresentation() async throws {
        let first = try paymentRequestRecord(id: "first")
        let second = try paymentRequestRecord(id: "second")
        let manager = paymentRequestManager(sdk: PaymentRequestSdkMock(records: [first, second]))
        await manager.refresh()
        let secondRequest = try XCTUnwrap(manager.pendingRequests.first { $0.paymentRequestId == "second" })
        let profile = PubkyProfileManager()
        profile.publicKey = "pubky\(String(repeating: "z", count: 52))"
        let session = try XCTUnwrap(profile.currentSession)
        var continuation: CheckedContinuation<Void, Never>?
        var automaticPresentationRemainedCurrent = true
        var preparation: IncomingPaykitPaymentRequestPreparation?

        let task = Task {
            await manager.presentRequests { requests in
                guard let automaticRequest = requests.first else {
                    XCTFail("Expected an incoming payment request")
                    return
                }
                preparation = IncomingPaykitPaymentRequestPreparation(request: automaticRequest, session: session)
                await withCheckedContinuation { continuation = $0 }
                automaticPresentationRemainedCurrent = manager.isCurrentPresentation(automaticRequest)
            }
        }
        try await waitUntil { continuation != nil }

        XCTAssertNotNil(preparation?.visibleRequest(manager: manager, session: session, paymentContext: nil))
        XCTAssertTrue(manager.requestPresentation(secondRequest))
        XCTAssertNil(preparation?.visibleRequest(manager: manager, session: session, paymentContext: nil))
        continuation?.resume()
        _ = await task.value

        XCTAssertFalse(automaticPresentationRemainedCurrent)
        XCTAssertEqual(manager.requestsForPresentation(), [secondRequest])
    }

    func testRequestBeingAcceptedIsExcludedFromAutomaticPresentation() async throws {
        let first = try paymentRequestRecord(id: "first")
        let second = try paymentRequestRecord(id: "second")
        let sdk = PaymentRequestSdkMock(records: [first, second])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let firstRequest = try XCTUnwrap(manager.pendingRequests.first { $0.paymentRequestId == "first" })
        await sdk.pauseNextAccept()

        let task = Task { try await manager.prepareForPayment(firstRequest) }
        try await waitUntil { await sdk.acceptIsPaused() }

        XCTAssertEqual(manager.requestsForPresentation().map(\.paymentRequestId), ["second"])

        await sdk.resumeAccept()
        try await task.value
    }

    func testAcceptedRequestRemainsRetryableAfterSendFlowFinishes() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        try await manager.prepareForPayment(request)
        try await sdk.setRecords([paymentRequestRecord(state: .accepted)])

        XCTAssertTrue(manager.isApprovedForPayment(request))
        await manager.finishPayment(request)
        XCTAssertFalse(manager.isApprovedForPayment(request))
        XCTAssertEqual(manager.pendingRequests, [request.updatingLifecycleState(.accepted)])
    }

    func testPaidRequestIsNotRequeuedAfterSendFlowFinishes() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        try await manager.prepareForPayment(request)
        try await sdk.setRecords([paymentRequestRecord(state: .proofSubmitted)])

        await manager.finishPayment(request)
        XCTAssertFalse(manager.isApprovedForPayment(request))
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testPaidRequestIsNotReopenedForRetry() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        try await manager.prepareForPayment(request)
        await manager.finishPayment(request)
        try await sdk.setRecords([paymentRequestRecord(state: .proofSubmitted)])

        let retriedRequest = await manager.paymentRequestForRetry(request.id)
        XCTAssertNil(retriedRequest)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testPaidPendingRequestIsNotReopenedForRetry() async throws {
        let record = try paymentRequestRecord(state: .accepted)
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, acceptedRecords: [record])
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        try await manager.prepareForPayment(request)
        XCTAssertEqual(manager.pendingRequests, [request])
        try await sdk.setRecords([paymentRequestRecord(state: .proofSubmitted)])

        let retriedRequest = await manager.paymentRequestForRetry(request.id)
        XCTAssertNil(retriedRequest)
    }

    func testUnpaidPendingRequestIsReopenedForRetry() async throws {
        let record = try paymentRequestRecord(state: .accepted)
        let sdk = PaymentRequestSdkMock(records: [record])
        let manager = paymentRequestManager(sdk: sdk, acceptedRecords: [record])
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        try await manager.prepareForPayment(request)

        let retriedRequest = await manager.paymentRequestForRetry(request.id)
        XCTAssertEqual(retriedRequest, request)
        XCTAssertFalse(manager.isApprovedForPayment(request))
    }

    func testOnlyAcceptingInstallCanResumeOneTimePayment() async throws {
        var record = try paymentRequestRecord()
        let sdk = PaymentRequestSdkMock(records: [record])
        let store = PaymentRequestPresentationMemoryStore()
        let first = paymentRequestManager(sdk: sdk, acceptanceStore: store)
        let second = paymentRequestManager(sdk: sdk)
        await first.refresh()
        await second.refresh()
        let request = try XCTUnwrap(first.pendingRequests.first)
        let staleRequest = try XCTUnwrap(second.pendingRequests.first)

        try await first.prepareForPayment(request)
        record.state = .accepted
        await sdk.setRecords([record])
        do {
            try await second.prepareForPayment(staleRequest)
            XCTFail("A stale proposal must not bypass SDK acceptance")
        } catch {}
        await second.refresh()
        XCTAssertTrue(second.pendingRequests.isEmpty)
        XCTAssertTrue(second.requestsForPresentation().isEmpty)
        let accepted = try XCTUnwrap(second.historyRequests.first)
        do {
            try await second.ensurePaymentAllowed(accepted)
            XCTFail("Another install's acceptance must not authorize payment")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
        }
        await second.finishPayment(accepted)
        let retry = await second.paymentRequestForRetry(accepted.id)
        XCTAssertNil(retry)

        let restored = paymentRequestManager(sdk: sdk, acceptanceStore: store)
        await restored.refresh()
        let resumable = try XCTUnwrap(restored.pendingRequests.first)
        try await restored.prepareForPayment(resumable)
        XCTAssertTrue(restored.isApprovedForPayment(resumable))
        let acceptedCalls = await sdk.snapshot().acceptedRequests
        XCTAssertEqual(acceptedCalls.count, 1)
    }

    func testAcceptanceCleanupOnlyRemovesConfirmedFinishedRequests() async throws {
        let identity = "pubky\(String(repeating: "z", count: 52))"
        let records = try [
            paymentRequestRecord(id: "paid", state: .proofSubmitted),
            paymentRequestRecord(id: "canceled", state: .canceled),
            paymentRequestRecord(id: "rejected", state: .rejected),
            paymentRequestRecord(id: "retry", state: .accepted, expiresAt: "2020-01-01T00:00:00Z"),
            paymentRequestRecord(id: "recovery", state: .recoveryRequired),
            paymentRequestRecord(id: "conflict", state: .invalidConflict),
        ]
        let missingId = PaykitPaymentRequest.ID(paymentRequestId: "missing", counterparty: "pubkypayee")
        let ids = Set(records.map { PaykitPaymentRequest.ID(paymentRequestId: $0.paymentRequestId, counterparty: $0.counterparty) })
            .union([missingId])
        let store = PaymentRequestPresentationMemoryStore(ids: ids)
        let sdk = PaymentRequestSdkMock(records: [])
        let manager = paymentRequestManager(sdk: sdk, acceptanceStore: store)

        await manager.refresh()
        XCTAssertEqual(try store.load(identity: identity), ids, "An empty refresh must not remove execution ownership")
        await sdk.setRecords(records)
        await manager.refresh()

        let remaining = try store.load(identity: identity)
        XCTAssertEqual(Set(remaining.map(\.paymentRequestId)), ["retry", "recovery", "conflict", "missing"])
        let restarted = paymentRequestManager(sdk: sdk, acceptanceStore: store)
        await restarted.refresh()
        let retry = try XCTUnwrap(restarted.pendingRequests.first)
        XCTAssertEqual(retry.paymentRequestId, "retry")
        try await restarted.prepareForPayment(retry)
        try await restarted.ensurePaymentAllowed(retry)
    }

    func testFailedAcceptanceCleanupRetainsIdsAndRetries() async throws {
        let identity = "pubky\(String(repeating: "z", count: 52))"
        let record = try paymentRequestRecord(state: .proofSubmitted)
        let id = PaykitPaymentRequest.ID(paymentRequestId: record.paymentRequestId, counterparty: record.counterparty)
        let store = PaymentRequestPresentationMemoryStore(ids: [id])
        store.shouldFailSave = true
        let manager = paymentRequestManager(sdk: PaymentRequestSdkMock(records: [record]), acceptanceStore: store)

        await manager.refresh()
        XCTAssertEqual(try store.load(identity: identity), [id])
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        store.shouldFailSave = false
        await manager.refresh()
        XCTAssertTrue(try store.load(identity: identity).isEmpty)
    }

    func testPreparedOneTimePaymentRequiresAcceptedHistory() async throws {
        let cases: [(PaymentRequestRecord?, Bool)] = try [
            (paymentRequestRecord(state: .accepted), true),
            (paymentRequestRecord(state: .canceled), false),
            (paymentRequestRecord(state: .proofSubmitted), false),
            (paymentRequestRecord(state: .rejected), false),
            (nil, false),
            (paymentRequestRecord(state: .recoveryRequired, acceptedEventId: "accepted"), true),
            (paymentRequestRecord(state: .recoveryRequired), false),
            (paymentRequestRecord(state: .recoveryRequired, acceptedEventId: "accepted", canceledEventId: "canceled"), false),
            (paymentRequestRecord(state: .recoveryRequired, acceptedEventId: "accepted", rejectedEventId: "rejected"), false),
            (paymentRequestRecord(state: .recoveryRequired, acceptedEventId: "accepted", paymentProofs: [
                paymentProofRecord(endpoint: "btc-lightning-bolt11", kind: .lightning),
            ]), false),
        ]
        for (record, isAccepted) in cases {
            let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
            let manager = paymentRequestManager(sdk: sdk)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            try await manager.prepareForPayment(request)
            XCTAssertTrue(manager.isApprovedForPayment(request))
            XCTAssertTrue(manager.pendingRequests.isEmpty)
            await sdk.pauseNextLinkedPeers()

            let authorization = Task { try await manager.ensurePaymentAllowed(request) }
            try await waitUntil { await sdk.linkedPeersIsPaused() }
            let approvalChanged = isAccepted ? nil : expectation(description: "Prepared request history changed")
            XCTAssertTrue(withObservationTracking {
                manager.isApprovedForPayment(request)
            } onChange: {
                approvalChanged?.fulfill()
            })
            let records = record.map { [$0] } ?? []
            await sdk.setRecords(records)
            await manager.refresh(mode: .stored)
            if let approvalChanged {
                await fulfillment(of: [approvalChanged], timeout: 1)
            }
            XCTAssertTrue(manager.pendingRequests.isEmpty)
            XCTAssertEqual(manager.isApprovedForPayment(request), isAccepted, "\(String(describing: record?.state))")
            for root in [SendRoute.confirm, .lnurlPayConfirm] {
                let isAvailable = manager.isApprovedForPayment(request)
                XCTAssertEqual(SendSheet.shouldDismissUnavailableRequest(
                    root: root, path: [], isSubmittingPayment: false, isAvailable: isAvailable
                ), !isAccepted)
                XCTAssertFalse(SendSheet.shouldDismissUnavailableRequest(
                    root: root, path: [], isSubmittingPayment: true, isAvailable: isAvailable
                ))
                let retainedRoutes: [SendRoute] = [
                    .pending(paymentHash: nil, retryRoute: .confirm, paymentRequest: nil),
                    .success(paymentId: "payment"),
                    .failure(SendFailureContext(error: PaykitPaymentRequestError.requestUnavailable, retryRoute: .confirm)),
                    .hardwareSign,
                    .quickpay,
                ]
                for result in retainedRoutes {
                    XCTAssertFalse(SendSheet.shouldDismissUnavailableRequest(
                        root: root, path: [result], isSubmittingPayment: false, isAvailable: isAvailable
                    ))
                    XCTAssertFalse(SendSheet.shouldDismissUnavailableRequest(
                        root: result, path: [], isSubmittingPayment: false, isAvailable: isAvailable
                    ))
                }
            }
            await sdk.resumeLinkedPeers()

            do {
                try await authorization.value
                XCTAssertTrue(isAccepted, "Refreshed one-time history must still be accepted")
            } catch {
                XCTAssertFalse(isAccepted)
                XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
            }
            guard !isAccepted else { continue }

            let peerReads = await sdk.linkedPeersCalls()
            do {
                try await manager.ensurePaymentAllowed(request)
                XCTFail("Unavailable history must not authorize payment")
            } catch {
                XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
            }
            let peerReadsAfterRejection = await sdk.linkedPeersCalls()
            XCTAssertEqual(peerReadsAfterRejection, peerReads)
            do {
                try await manager.prepareForPayment(request) {
                    XCTFail("Unavailable history must not consume another payment destination")
                }
                XCTFail("Unavailable history must not be prepared again")
            } catch {
                XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
            }
        }
    }

    func testIdentitySwitchPreventsExecutionOfPreparedProposal() async throws {
        for switchDuringAuthorization in [false, true] {
            let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
            let manager = paymentRequestManager(sdk: sdk)
            await manager.refresh()
            let proposal = try XCTUnwrap(manager.pendingRequests.first)
            try await manager.prepareForPayment(proposal)
            try await manager.ensurePaymentAllowed(proposal)

            if switchDuringAuthorization {
                await sdk.pauseNextLinkedPeers()
            } else {
                manager.activate(identity: "pubky\(String(repeating: "y", count: 52))")
            }
            let authorization = Task { try await manager.ensurePaymentAllowed(proposal) }
            if switchDuringAuthorization {
                try await waitUntil { await sdk.linkedPeersIsPaused() }
                manager.activate(identity: "pubky\(String(repeating: "y", count: 52))")
                await sdk.resumeLinkedPeers()
            }

            do {
                try await authorization.value
                XCTFail("The previous identity's prepared proposal must not authorize payment")
            } catch {
                XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
            }
            XCTAssertFalse(manager.isApprovedForPayment(proposal))
        }
    }

    func testFailedAcceptancePersistenceDoesNotAuthorizePayment() async throws {
        var record = try paymentRequestRecord()
        let sdk = PaymentRequestSdkMock(records: [record])
        let store = PaymentRequestPresentationMemoryStore()
        store.shouldFailSave = true
        let manager = paymentRequestManager(sdk: sdk, acceptanceStore: store)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)

        do {
            try await manager.prepareForPayment(request)
            XCTFail("Payment must wait for durable local acceptance")
        } catch {
            XCTAssertEqual(error as? PaymentRequestSdkMockError, .process)
        }
        XCTAssertFalse(manager.isApprovedForPayment(request))
        let calls = await sdk.snapshot().acceptedRequests
        XCTAssertTrue(calls.isEmpty, "Do not accept remotely until the local intent is durable")
        record.state = .accepted
        await sdk.setRecords([record])
        await manager.refresh()
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testUnreadableAcceptanceStatePreventsActivation() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let store = PaymentRequestPresentationMemoryStore()
        store.shouldFailLoad = true
        let manager = paymentRequestManager(sdk: sdk, acceptanceStore: store)

        await manager.refresh()

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
    }

    func testInterruptedAcceptanceCanResumeAfterRefresh() async throws {
        for error in [
            PaykitError.Transport(code: "transport_error", context: "response lost"),
            PaykitError.ConcurrentUpdate(code: "concurrent_update", context: "response read locked"),
            PaykitError.SharedStateBusy(code: "shared_state_busy", context: "response read busy"),
        ] {
            let record = try paymentRequestRecord()
            let sdk = PaymentRequestSdkMock(records: [record])
            let store = PaymentRequestPresentationMemoryStore()
            let manager = paymentRequestManager(sdk: sdk, acceptanceStore: store)
            await manager.refresh()
            let request = try XCTUnwrap(manager.pendingRequests.first)
            var accepted = record
            accepted.state = .accepted
            accepted.acceptedEventId = "accepted"
            accepted.executionClaimAppId = "bitkit"
            await sdk.setAcceptanceResponseError(error, committedRecord: accepted)
            let beforeFailure = await sdk.snapshot()

            do {
                try await manager.prepareForPayment(request)
                XCTFail("The interrupted call must not authorize execution")
            } catch {}
            XCTAssertFalse(manager.isApprovedForPayment(request))
            XCTAssertEqual(try store.load(identity: "pubky\(String(repeating: "z", count: 52))"), [request.id])
            XCTAssertEqual(manager.pendingRequests.map(\.id), [request.id])
            XCTAssertEqual(manager.historyRequests.first?.lifecycleState, .accepted)
            let afterFailure = await sdk.snapshot()
            XCTAssertEqual(afterFailure.processCallCount, beforeFailure.processCallCount)
            XCTAssertEqual(afterFailure.receiveCallCount, beforeFailure.receiveCallCount)
            XCTAssertEqual(afterFailure.paymentRequestListCallCount, beforeFailure.paymentRequestListCallCount + 1)
            let restarted = paymentRequestManager(sdk: sdk, acceptanceStore: store)
            await restarted.refresh()
            let retry = try XCTUnwrap(restarted.pendingRequests.first)
            try await restarted.prepareForPayment(retry)
            try await restarted.ensurePaymentAllowed(retry)
        }
    }

    func testFailedAcceptancePreservesAnotherRequestsIntent() async throws {
        let identity = "pubky\(String(repeating: "z", count: 52))"
        let firstRecord = try paymentRequestRecord(id: "first")
        var secondRecord = try paymentRequestRecord(id: "second")
        let sdk = PaymentRequestSdkMock(records: [firstRecord, secondRecord])
        let store = PaymentRequestPresentationMemoryStore()
        let manager = paymentRequestManager(sdk: sdk, acceptanceStore: store)
        await manager.refresh()
        let first = try XCTUnwrap(manager.pendingRequests.first { $0.paymentRequestId == "first" })
        let second = try XCTUnwrap(manager.pendingRequests.first { $0.paymentRequestId == "second" })
        await sdk.pauseNextAccept()

        let acceptance = Task { try await manager.prepareForPayment(first) }
        try await waitUntil { await sdk.acceptIsPaused() }
        try await manager.prepareForPayment(second)
        await sdk.failNextAcceptAfterRemoval()
        await sdk.resumeAccept()
        do {
            try await acceptance.value
            XCTFail("Expected the first acceptance to fail")
        } catch {
            XCTAssertEqual(error as? PaymentRequestSdkMockError, .process)
        }

        XCTAssertEqual(try store.load(identity: identity), [second.id])
        secondRecord.state = .accepted
        await sdk.setRecords([secondRecord])
        let restarted = paymentRequestManager(sdk: sdk, acceptanceStore: store)
        await restarted.refresh()
        XCTAssertEqual(restarted.pendingRequests.map(\.id), [second.id])
    }

    func testFailedAcceptanceDoesNotRemoveIntentFromNewManagerGeneration() async throws {
        let identity = "pubky\(String(repeating: "z", count: 52))"
        let record = try paymentRequestRecord()
        let sdk = PaymentRequestSdkMock(records: [record])
        let store = PaymentRequestPresentationMemoryStore()
        let manager = paymentRequestManager(sdk: sdk, acceptanceStore: store)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        await sdk.pauseNextAccept()

        let acceptance = Task { try await manager.prepareForPayment(request) }
        try await waitUntil { await sdk.acceptIsPaused() }
        manager.clear()
        manager.activate(identity: identity)
        await manager.refresh()
        let current = try XCTUnwrap(manager.pendingRequests.first)
        try await manager.prepareForPayment(current)
        await sdk.resumeAccept()
        do {
            try await acceptance.value
            XCTFail("Expected the superseded acceptance to fail")
        } catch {
            XCTAssertEqual(error as? PaymentRequestSdkMockError, .requestMissing)
        }

        XCTAssertEqual(try store.load(identity: identity), [current.id])
        XCTAssertTrue(manager.isApprovedForPayment(current))
    }

    func testClearingDuringRetryDoesNotReopenRequest() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        try await manager.prepareForPayment(request)
        try await sdk.setRecords([paymentRequestRecord(state: .accepted)])
        await sdk.pauseNextPaymentRequestList()

        let retry = Task { await manager.paymentRequestForRetry(request.id) }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }
        manager.clear()
        await sdk.resumePaymentRequestList()
        let retriedRequest = await retry.value

        XCTAssertNil(retriedRequest)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testClearingDuringSendFlowFinishDoesNotRequeueRequest() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        try await manager.prepareForPayment(request)
        try await sdk.setRecords([paymentRequestRecord(state: .accepted)])
        await sdk.pauseNextPaymentRequestList()

        let finish = Task { await manager.finishPayment(request) }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }
        manager.clear()
        await sdk.resumePaymentRequestList()
        await finish.value

        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testRefreshKeepsRequestVisibleWhileAcceptanceIsFinishing() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        await sdk.pauseNextAccept()

        let acceptance = Task { try await manager.prepareForPayment(request) }
        try await waitUntil { await sdk.acceptIsPaused() }
        await manager.refresh()

        XCTAssertEqual(manager.pendingRequests, [request])
        XCTAssertFalse(manager.isApprovedForPayment(request))

        await sdk.resumeAccept()
        try await acceptance.value
        XCTAssertTrue(manager.pendingRequests.isEmpty)
        XCTAssertTrue(manager.isApprovedForPayment(request))
    }

    func testManualPresentationRetriesWhenPrivateDetailsBecomeAvailable() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let clock = PaymentRequestTestClock(Date())
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.markPresentedIfPending(request))
        XCTAssertTrue(manager.requestPresentation(request))

        manager.deferPresentation(request)

        XCTAssertEqual(manager.requestedPresentationId, request.id)
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
        try await waitUntil(timeout: .seconds(4)) { manager.presentationRetryTrigger > 0 }
        clock.advance(by: 2)
        XCTAssertEqual(manager.requestsForPresentation(), [request])
    }

    func testExpiredRequestCannotBeMarkedPresented() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60)))])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.requestsForPresentation().first)
        clock.advance(by: 61)

        XCTAssertFalse(manager.markPresentedIfPending(request))
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testAcceptQueuesResponseAndRemovesRequest() async throws {
        let sharedId = "550e8400-e29b-41d4-a716-446655440000"
        let firstRecord = try paymentRequestRecord(id: sharedId)
        let thirdRecord = try paymentRequestRecord(id: sharedId, counterparty: "pubkyother")
        let fourthRecord = try paymentRequestRecord(id: "650e8400-e29b-41d4-a716-446655440000")
        let remainingIds = [thirdRecord, fourthRecord].map {
            PaykitPaymentRequest.ID(
                paymentRequestId: $0.paymentRequestId,
                counterparty: $0.counterparty
            )
        }
        let sdk = PaymentRequestSdkMock(records: [firstRecord, thirdRecord, fourthRecord])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh(messagePriority: .background)
        let request = try XCTUnwrap(manager.pendingRequests.first(where: {
            $0.paymentRequestId == firstRecord.paymentRequestId &&
                $0.counterparty == firstRecord.counterparty
        }))

        try await manager.prepareForPayment(request)

        XCTAssertEqual(manager.pendingRequests.map(\.id), remainingIds)
        XCTAssertEqual(
            manager.historyRequests.first { $0.id == request.id }?.lifecycleState,
            .accepted
        )
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(
            snapshot.acceptedRequests,
            [PaymentRequestInvocation(
                counterparty: request.counterparty,
                paymentRequestId: request.paymentRequestId
            )]
        )
        let priorities = await sdk.operationPriorities
        XCTAssertEqual(priorities["pending"], [.background])
    }

    func testAcceptRechecksExpirationImmediatelyBeforeAction() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = PaymentRequestTestClock(now)
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(expiresAt: timestamp(now.addingTimeInterval(60)))])
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        clock.advance(by: 61)

        do {
            try await manager.prepareForPayment(request)
            XCTFail("Expected the expired request to be rejected locally")
        } catch {
            XCTAssertEqual(error as? PaykitPaymentRequestError, .requestExpired)
        }

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.acceptedRequests.isEmpty)
    }

    func testAcceptanceDefersScopedDeliveryWithoutDrainingMessagesAndDropsWorkAfterIdentityChanges() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))
        let recurrence = PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: "2027-01-01T08:00:00Z", anchor: "2027-01-01T08:00:00Z", endsAt: nil
        )
        for (recurring, changesIdentity) in [(false, false), (false, true), (true, false), (true, true)] {
            let record = try paymentRequestRecord(recurrence: recurring ? recurrence : nil)
            let sdk = PaymentRequestSdkMock(records: [record])
            let activity = PaykitPaymentActivity()
            let payment = activity.begin()
            defer { activity.end(payment) }
            var scheduledPeers: [String] = []
            let scheduled = expectation(description: "Acceptance delivery scheduled")
            scheduled.isInverted = changesIdentity
            let manager = paymentRequestManager(sdk: sdk, scheduleAcceptedRequestDelivery: {
                scheduledPeers.append($0)
                scheduled.fulfill()
            }, paymentActivity: activity, clock: PaymentRequestTestClock(now))
            await manager.refresh(mode: .stored)
            if recurring {
                let dueRequest = try await manager.accept(XCTUnwrap(manager.subscriptions.first))
                XCTAssertNotNil(dueRequest)
                XCTAssertEqual(manager.subscriptions.first?.lifecycleState, .activeRecurring)
            } else {
                let request = try XCTUnwrap(manager.pendingRequests.first)
                try await manager.prepareForPayment(request)
                XCTAssertTrue(manager.pendingRequests.isEmpty)
                XCTAssertTrue(manager.isApprovedForPayment(request))
            }
            let snapshot = await sdk.snapshot()
            XCTAssertEqual(snapshot.acceptedRequests.map(\.paymentRequestId), [record.paymentRequestId])
            XCTAssertEqual(snapshot.processCallCount, 0)
            XCTAssertTrue(snapshot.processedCounterparties.isEmpty)
            XCTAssertTrue(scheduledPeers.isEmpty)

            if changesIdentity {
                manager.clear()
            }
            activity.end(payment)
            await fulfillment(of: [scheduled], timeout: changesIdentity ? 0.1 : 2)
            XCTAssertEqual(scheduledPeers, changesIdentity ? [] : [record.counterparty])
        }
    }

    func testOnchainResolutionRemainsAvailableForTheMatchingSendUntilConsumed() throws {
        let app = AppViewModel()
        let identity = "pubky" + String(repeating: "y", count: 52)
        let otherIdentity = "pubky" + String(repeating: "b", count: 52)
        let request = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(), now: Date()))
        app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        let resolution = PaykitOnchainPaymentResolution(identity: identity, requestId: request.id, transactionId: "resolved-tx")
        let unrelated = PaykitOnchainPaymentResolution(
            identity: identity,
            requestId: PaykitPaymentRequest.ID(paymentRequestId: "other", counterparty: request.counterparty),
            transactionId: "other-tx"
        )
        var publications = 0
        let subscription = app.$paykitOnchainPaymentResolution.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel() }

        app.retainPaykitOnchainPaymentResolution(resolution, identity: otherIdentity)
        XCTAssertNil(app.paykitOnchainPaymentResolution)
        app.retainPaykitOnchainPaymentResolution(resolution, identity: identity)
        app.retainPaykitOnchainPaymentResolution(resolution, identity: identity)
        XCTAssertEqual(publications, 1)
        app.retainPaykitOnchainPaymentResolution(unrelated, identity: identity)
        app.consumePaykitOnchainPaymentResolution(unrelated)
        app.resetSendState(preservingContactPaymentContext: true)
        XCTAssertEqual(app.paykitOnchainPaymentResolution, resolution)
        app.consumePaykitOnchainPaymentResolution(resolution)
        XCTAssertNil(app.paykitOnchainPaymentResolution)

        app.retainPaykitOnchainPaymentResolution(resolution, identity: identity)
        app.resetSendState()
        XCTAssertNil(app.paykitOnchainPaymentResolution)
    }

    func testOnchainResolutionCoalescesReplaysUntilFollowupFinishes() async throws {
        let app = AppViewModel()
        let request = try XCTUnwrap(PaykitPaymentRequest(record: paymentRequestRecord(), now: Date()))
        let resolution = PaykitOnchainPaymentResolution(identity: "identity", requestId: request.id, transactionId: "tx")
        let (started, signalStarted) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        var handled: [PaykitOnchainPaymentResolution] = []
        let first = Task {
            await app.withPaykitOnchainPaymentResolution(resolution) {
                handled.append(resolution)
                signalStarted.yield()
                for await _ in gate {
                    break
                }
            }
        }
        defer { release.finish(); first.cancel() }
        for await _ in started {
            break
        }
        for _ in 0 ..< 20 {
            await app.withPaykitOnchainPaymentResolution(resolution) {
                XCTFail("A replay must not start another activity sync while follow-up is pending")
            }
        }
        let distinct = [
            PaykitOnchainPaymentResolution(identity: "other", requestId: request.id, transactionId: "tx"),
            PaykitOnchainPaymentResolution(identity: "identity", requestId: .init(paymentRequestId: "other", counterparty: request.counterparty),
                                           transactionId: "tx"),
            PaykitOnchainPaymentResolution(identity: "identity", requestId: .init(paymentRequestId: request.paymentRequestId, counterparty: "other"),
                                           transactionId: "tx"),
            PaykitOnchainPaymentResolution(identity: "identity", requestId: .init(paymentRequestId: request.paymentRequestId,
                                                                                  counterparty: request.counterparty,
                                                                                  billingPeriodStartsAt: Date(timeIntervalSince1970: 1)),
                                           transactionId: "tx"),
            PaykitOnchainPaymentResolution(identity: "identity", requestId: request.id, transactionId: "other"),
            PaykitOnchainPaymentResolution(identity: "identity", requestId: request.id, transactionId: "tx", walletId: "hardware"),
        ]
        for next in distinct {
            await app.withPaykitOnchainPaymentResolution(next) { handled.append(next) }
        }
        XCTAssertEqual(handled, [resolution] + distinct)
        release.finish()
        await first.value
        await app.withPaykitOnchainPaymentResolution(resolution) { handled.append(resolution) }
        XCTAssertEqual(handled, [resolution] + distinct + [resolution], "A later recovery attempt must remain possible")
    }

    func testAcceptInvalidatesAnOverlappingRefreshSnapshot() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        await sdk.pauseNextPaymentRequestList()

        let refreshTask = Task { await manager.refresh() }
        try await waitUntil { await sdk.paymentRequestListIsPaused() }
        try await manager.prepareForPayment(request)
        await sdk.resumePaymentRequestList()
        let refreshed = await refreshTask.value

        XCTAssertFalse(refreshed)
        XCTAssertTrue(manager.pendingRequests.isEmpty)
    }

    func testClearSuppressesStateChangesFromAnInFlightAccept() async throws {
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()
        let request = try XCTUnwrap(manager.pendingRequests.first)
        await sdk.pauseNextAccept()

        let acceptTask = Task { try await manager.prepareForPayment(request) }
        try await waitUntil { await sdk.acceptIsPaused() }
        manager.clear()
        await sdk.resumeAccept()
        try await acceptTask.value

        XCTAssertTrue(manager.pendingRequests.isEmpty)
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.receiveCallCount, 1)
    }

    func testPresentedRequestStaysQueuedWithoutAutoPresentingAfterManagerRecreation() async throws {
        let identity = "pubky\(String(repeating: "y", count: 52))"
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        await sdk.setActiveIdentity(identity)
        let store = PaymentRequestPresentationMemoryStore()
        let subscriptionStore = PaymentRequestSubscriptionStateMemoryStore()
        let firstManager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: store,
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: subscriptionStore,
            logWarning: { _ in }
        )
        firstManager.activate(identity: identity)
        await firstManager.refresh()
        let request = try XCTUnwrap(firstManager.pendingRequests.first)
        XCTAssertTrue(firstManager.markPresentedIfPending(request))

        let restoredManager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: store,
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: subscriptionStore,
            logWarning: { _ in }
        )
        restoredManager.activate(identity: identity)
        await restoredManager.refresh()

        XCTAssertEqual(restoredManager.pendingRequests, [request])
        XCTAssertTrue(restoredManager.requestsForPresentation().isEmpty)
        XCTAssertTrue(restoredManager.requestPresentation(request))
        XCTAssertEqual(restoredManager.requestsForPresentation(), [request])
    }

    func testPresentedSubscriptionStaysAvailableWithoutAutoPresentingAfterManagerRecreation() async throws {
        let identity = "pubky\(String(repeating: "y", count: 52))"
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: "month",
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: nil
        )
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord(id: "subscription", recurrence: recurrence)])
        await sdk.setActiveIdentity(identity)
        let presentationStore = PaymentRequestPresentationMemoryStore()
        let subscriptionStore = PaymentRequestSubscriptionStateMemoryStore()
        let firstManager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: presentationStore,
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: subscriptionStore,
            logWarning: { _ in }
        )
        firstManager.activate(identity: identity)
        await firstManager.refresh()
        let subscription = try XCTUnwrap(firstManager.subscriptionProposalForPresentation())
        firstManager.markSubscriptionProposalPresented(subscription)

        let restoredManager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: presentationStore,
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: subscriptionStore,
            logWarning: { _ in }
        )
        restoredManager.activate(identity: identity)
        await restoredManager.refresh()

        let restoredSubscription = try XCTUnwrap(restoredManager.subscriptions.first)
        XCTAssertNil(restoredManager.subscriptionProposalForPresentation())
        restoredManager.requestSubscriptionPresentation(restoredSubscription)
        XCTAssertEqual(restoredManager.subscriptionProposalForPresentation(), restoredSubscription)
    }

    func testRejectRemovesOnlyMatchingRequestAndQueuesResponse() async throws {
        let firstRecord = try paymentRequestRecord(id: "first")
        let secondRecord = try paymentRequestRecord(id: "second")
        let sdk = PaymentRequestSdkMock(records: [firstRecord, secondRecord])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refresh()

        try await manager.reject(XCTUnwrap(manager.pendingRequests.first(where: { $0.paymentRequestId == "first" })))

        XCTAssertEqual(manager.pendingRequests.map(\.paymentRequestId), ["second"])
        XCTAssertEqual(
            manager.historyRequests.first { $0.paymentRequestId == "first" }?.lifecycleState,
            .rejected
        )
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.rejectedRequests.map(\.paymentRequestId), ["first"])
        XCTAssertEqual(snapshot.processCallCount, 2)
    }

    func testEligibleTargetsRequireSavedLinkedPaymentRequestCapableContact() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let unsavedKey = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [
                linkedPeer(counterparty: savedKey, state: .linking),
                linkedPeer(counterparty: savedKey, state: .linked),
                linkedPeer(counterparty: unsavedKey, state: .linked),
            ],
            requestCapabilitiesByPublicKey: [
                savedKey: true,
                unsavedKey: true,
            ]
        )
        let manager = paymentRequestManager(sdk: sdk)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertEqual(
            manager.eligibleTargets,
            [PaykitPaymentRequestTarget(publicKey: savedKey)]
        )
        let priorities = await sdk.operationPriorities
        XCTAssertEqual(priorities["identity"], [.background])
        XCTAssertEqual(priorities["peers"], [.background])
    }

    func testCapabilityDiscoveryBoundsConcurrentReadsWithoutWaitingForSlowPeer() async throws {
        let keys = "ybndrfg8ejkmcpqxot".map { "pubky" + String(repeating: String($0), count: 52) }
        let sdk = PaymentRequestSdkMock(records: [])
        var supported = Dictionary(uniqueKeysWithValues: keys.map { ($0, true) })
        supported[keys[5]] = false
        await sdk.configureRecipients(
            peers: keys.map { linkedPeer(counterparty: $0, state: .linked) },
            requestCapabilitiesByPublicKey: supported
        )
        await sdk.setCapabilityLookupFailing(true, for: keys[2])
        let (slowGate, releaseSlow) = AsyncStream<Void>.makeStream()
        let (batchGate, releaseBatch) = AsyncStream<Void>.makeStream()
        defer { releaseSlow.finish(); releaseBatch.finish() }
        await sdk.setCapabilityLookupGate { key in
            let gate = key == keys[0] ? slowGate : batchGate
            for await _ in gate {}
        }
        let service = PaykitPaymentRequestService(sdk: sdk, isPrivatePaymentPublishingEnabled: { true }, logWarning: { _ in })
        let discovery = Task {
            try await service.discoverEligibleTargets(
                savedPublicKeys: keys + [keys[0]],
                expectedIdentity: "pubky\(String(repeating: "z", count: 52))",
                previousTargets: [PaykitPaymentRequestTarget(publicKey: keys[2])]
            )
        }
        try await waitUntil { await sdk.activeCapabilityLookups == 8 }
        let initialLookups = await sdk.capabilityLookupPublicKeys
        XCTAssertEqual(Set(initialLookups), Set(keys.prefix(8)))
        releaseBatch.finish()
        try await waitUntil {
            let lookups = await sdk.capabilityLookups()
            let active = await sdk.activeCapabilityLookups
            return lookups == keys.count && active == 1
        }
        let highWaterMark = await sdk.maxConcurrentCapabilityLookups
        XCTAssertEqual(highWaterMark, 8)

        releaseSlow.finish()
        let result = try await discovery.value
        XCTAssertEqual(result.targets.map(\.publicKey), keys.filter { $0 != keys[5] })
        XCTAssertFalse(result.isComplete)
        XCTAssertEqual(result.capabilityCheckedPublicKeys, Set(keys).subtracting([keys[2]]))
    }

    func testCancelledCapabilityDiscoveryDoesNotStartAnotherBatch() async throws {
        let keys = "ybndrfg8ejkmcpqxot".map { "pubky" + String(repeating: String($0), count: 52) }
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: keys.map { linkedPeer(counterparty: $0, state: .linked) },
            requestCapabilitiesByPublicKey: Dictionary(uniqueKeysWithValues: keys.map { ($0, true) })
        )
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await sdk.setCapabilityLookupGate { _ in for await _ in gate {} }
        let service = PaykitPaymentRequestService(sdk: sdk, isPrivatePaymentPublishingEnabled: { true })
        let discovery = Task {
            try await service.discoverEligibleTargets(
                savedPublicKeys: keys, expectedIdentity: "pubky\(String(repeating: "z", count: 52))"
            )
        }
        try await waitUntil { await sdk.activeCapabilityLookups == 8 }
        discovery.cancel()
        release.finish()
        do {
            _ = try await discovery.value
            XCTFail("Cancelled discovery must not return partial eligibility")
        } catch is CancellationError {}
        let lookups = await sdk.capabilityLookups()
        XCTAssertEqual(lookups, 8)
    }

    func testEligibleTargetsRequireLivePaykitSession() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        await sdk.setLiveSessionAvailable(false)
        let manager = paymentRequestManager(sdk: sdk)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testEligibleTargetsRequireTheActiveIdentity() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        await sdk.setActiveIdentity("pubky\(String(repeating: "a", count: 52))")
        let manager = paymentRequestManager(sdk: sdk)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testEligibleTargetsRequirePrivatePaymentPublication() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk, isPrivatePaymentPublishingEnabled: false)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testEligibleTargetsStatusLoadsUntilDiscoveryFindsNoEligibleContact() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: false]
        )
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await sdk.setCapabilityLookupGate { _ in for await _ in gate {} }
        let manager = paymentRequestManager(sdk: sdk)
        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)

        let refresh = Task { await manager.refreshEligibleTargets(savedPublicKeys: [savedKey]) }
        try await waitUntil { await sdk.activeCapabilityLookups == 1 }
        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)

        release.finish()
        await refresh.value

        XCTAssertTrue(manager.eligibleTargets.isEmpty)
        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
    }

    func testEligibleTargetsStatusFailsWhenLinkedPeersCannotBeRead() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        await sdk.setLinkedPeersError(.linkedPeers)
        let manager = paymentRequestManager(sdk: sdk)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertTrue(manager.eligibleTargets.isEmpty)
        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
    }

    func testEligibleTargetsStatusFailsWhenCapabilityLookupFails() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        await sdk.setCapabilityLookupFailing(true, for: savedKey)
        let manager = paymentRequestManager(sdk: sdk)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertTrue(manager.eligibleTargets.isEmpty)
        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
    }

    func testEligibleTargetsStatusLoadsAgainWhileRetryingFailedDiscovery() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        await sdk.setCapabilityLookupFailing(true, for: savedKey)
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
        await sdk.setCapabilityLookupFailing(false, for: savedKey)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await sdk.setCapabilityLookupGate { _ in for await _ in gate {} }

        let retry = Task { await manager.refreshEligibleTargets(savedPublicKeys: [savedKey]) }
        try await waitUntil { await sdk.activeCapabilityLookups == 1 }
        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)

        release.finish()
        await retry.value

        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: savedKey)])
        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
    }

    func testEligibleTargetsStatusStaysLoadedWhileLaterDiscoveryRuns() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await sdk.setCapabilityLookupGate { _ in for await _ in gate {} }

        let refresh = Task { await manager.refreshEligibleTargets(savedPublicKeys: [savedKey]) }
        try await waitUntil { await sdk.activeCapabilityLookups == 1 }
        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)

        release.finish()
        await refresh.value
        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
    }

    func testEligibleTargetsStatusResetsToLoadingWhenCleared() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)

        manager.clearEligibleTargets()

        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)
    }

    func testEligibleTargetsStatusFailsWhenAnotherOperationBlocksFirstDiscovery() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        await sdk.setLinkedPeersBlocked(true)
        let manager = paymentRequestManager(sdk: sdk)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
    }

    func testEligibleTargetsStatusStaysLoadedWhenAnotherOperationBlocksLaterDiscovery() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        await sdk.setLinkedPeersBlocked(true)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: savedKey)])
    }

    func testEligibleTargetsStatusRestoresWhenDiscoveryIsCancelled() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        await sdk.setCapabilityLookupFailing(true, for: savedKey)
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
        await sdk.setCapabilityLookupGate { _ in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        let refresh = Task { await manager.refreshEligibleTargets(savedPublicKeys: [savedKey]) }
        try await waitUntil { await sdk.activeCapabilityLookups == 1 }
        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)
        refresh.cancel()
        await refresh.value

        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
    }

    func testEligibleTargetsRefreshAgainWhenSavedContactsChangeMidDiscovery() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let addedKey = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked), linkedPeer(counterparty: addedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true, addedKey: true]
        )
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await sdk.setCapabilityLookupGate { _ in for await _ in gate {} }
        let manager = paymentRequestManager(sdk: sdk)

        let refresh = Task { await manager.refreshEligibleTargets(savedPublicKeys: [savedKey]) }
        try await waitUntil { await sdk.activeCapabilityLookups == 1 }
        manager.updateSavedPublicKeys([savedKey, addedKey])
        release.finish()
        await refresh.value

        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
        XCTAssertEqual(
            Set(manager.eligibleTargets),
            [PaykitPaymentRequestTarget(publicKey: savedKey), PaykitPaymentRequestTarget(publicKey: addedKey)]
        )
    }

    func testEligibleTargetsStatusFailsWhenIdentityCannotBeActivated() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let acceptanceStore = PaymentRequestPresentationMemoryStore()
        acceptanceStore.shouldFailLoad = true
        let manager = paymentRequestManager(sdk: sdk, acceptanceStore: acceptanceStore)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
    }

    func testOpeningPickerAfterSavingContactChecksTheNewContact() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let addedKey = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked), linkedPeer(counterparty: addedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true, addedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: savedKey)])

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey, addedKey])

        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
        XCTAssertEqual(
            Set(manager.eligibleTargets),
            [PaykitPaymentRequestTarget(publicKey: savedKey), PaykitPaymentRequestTarget(publicKey: addedKey)]
        )
    }

    func testReopeningPickerAfterCancelledRefreshLoads() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let isGated = PaymentRequestTestFlag(true)
        await sdk.setCapabilityLookupGate { _ in
            while isGated.value, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let manager = paymentRequestManager(sdk: sdk)
        let dismissedPicker = Task { await manager.refreshEligibleTargets(savedPublicKeys: [savedKey]) }
        try await waitUntil { await sdk.activeCapabilityLookups == 1 }
        dismissedPicker.cancel()
        await dismissedPicker.value
        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)

        isGated.value = false
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: savedKey)])
    }

    func testOpeningPickerDuringRunningRefreshStartsItsOwnCheck() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await sdk.setCapabilityLookupGate { _ in for await _ in gate {} }
        let manager = paymentRequestManager(sdk: sdk)
        let backgroundRefresh = Task { await manager.refreshEligibleTargets(savedPublicKeys: [savedKey]) }
        try await waitUntil { await sdk.activeCapabilityLookups == 1 }

        let pickerRefresh = Task { await manager.refreshEligibleTargets(savedPublicKeys: [savedKey]) }
        try await waitUntil { await sdk.activeCapabilityLookups == 2 }
        release.finish()
        await backgroundRefresh.value
        await pickerRefresh.value

        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: savedKey)])
    }

    func testClearedEligibleTargetsDoNotRetryInFlightRefresh() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await sdk.setCapabilityLookupGate { _ in for await _ in gate {} }
        let manager = paymentRequestManager(sdk: sdk)
        let refresh = Task { await manager.refreshEligibleTargets(savedPublicKeys: [savedKey]) }
        try await waitUntil { await sdk.activeCapabilityLookups == 1 }

        manager.clearEligibleTargets()
        release.finish()
        await refresh.value

        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
        let peerReads = await sdk.linkedPeersCalls()
        XCTAssertEqual(peerReads, 1)
    }

    func testEligibleTargetsStatusFailsWhenPaykitIsUnavailableBeforeFirstLoad() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        let manager = paymentRequestManager(sdk: sdk)
        manager.clear()
        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
        let peerReads = await sdk.linkedPeersCalls()
        XCTAssertEqual(peerReads, 0)
    }

    private static let pickerProfileKey = "pubky\(String(repeating: "z", count: 52))"

    private func pickerContactRecord(_ publicKey: String) -> ContactRecord {
        ContactRecord(
            publicKey: publicKey, label: "Saved",
            profile: PaykitProfile(displayName: "Saved", imageUri: nil, extraJson: nil),
            profileFetchedAt: nil, createdAt: "2026-09-29T00:00:00Z", updatedAt: "2026-09-29T00:00:00Z",
            publicContactMarkerStatus: .notPublished,
            publicContactPublishedAt: nil, publicContactRemovedAt: nil, publicContactLastError: nil
        )
    }

    func testPickerRefreshWaitsForRunningContactsLoad() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        let contactsManager = ContactsManager()
        contactsManager.isLoading = true

        let pickerRefresh = Task {
            await manager.refreshEligibleTargets(contactsManager: contactsManager, profilePublicKey: Self.pickerProfileKey)
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)
        var peerReads = await sdk.linkedPeersCalls()
        XCTAssertEqual(peerReads, 0)

        contactsManager.contacts = [PubkyContact(publicKey: savedKey, profile: PubkyProfile.placeholder(publicKey: savedKey))]
        contactsManager.hasLoaded = true
        contactsManager.isLoading = false
        await pickerRefresh.value

        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: savedKey)])
        peerReads = await sdk.linkedPeersCalls()
        XCTAssertEqual(peerReads, 1)
    }

    func testPickerRefreshFailsAsSoonAsRunningContactsLoadEndsWithoutContacts() async throws {
        let sdk = PaymentRequestSdkMock(records: [])
        let manager = paymentRequestManager(sdk: sdk)
        let contactsManager = ContactsManager()
        contactsManager.isLoading = true
        let pickerRefresh = Task {
            await manager.refreshEligibleTargets(
                contactsManager: contactsManager, profilePublicKey: Self.pickerProfileKey, waitingAtMost: .seconds(60)
            )
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)

        contactsManager.isLoading = false
        let start = ContinuousClock.now
        await pickerRefresh.value

        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
    }

    func testReopeningPickerRetriesFailedContactsLoadAndShowsLoading() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        manager.markEligibleTargetsUnknown()
        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
        let record = pickerContactRecord(savedKey)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let hostKeys = [PublicPaykitService.cleanupPendingKey, PrivatePaykitService.cleanupPendingKey]
        let hostValues = hostKeys.map { UserDefaults.standard.object(forKey: $0) as? Bool }
        var prunedKeys: [[String]] = []
        let contactsManager = ContactsManager(
            contactRecords: {
                for await _ in gate {}
                return [record]
            },
            fetchRemoteProfile: { _, _ in nil },
            pruneUnsavedContactState: { keys, _ in prunedKeys.append(keys) }
        )
        contactsManager.loadErrorMessage = "offline"

        let reopenedPicker = Task {
            await manager.refreshEligibleTargets(contactsManager: contactsManager, profilePublicKey: Self.pickerProfileKey)
        }
        try await waitUntil { contactsManager.isLoading }
        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)
        release.finish()
        await reopenedPicker.value

        XCTAssertTrue(contactsManager.hasLoaded)
        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: savedKey)])
        XCTAssertEqual(prunedKeys, [[savedKey]])
        XCTAssertEqual(hostKeys.map { UserDefaults.standard.object(forKey: $0) as? Bool }, hostValues)
    }

    func testReopenedPickerKeepsContactsLoadStartedByCancelledPicker() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        let record = pickerContactRecord(savedKey)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let contactsManager = ContactsManager(
            contactRecords: {
                for await _ in gate {}
                return [record]
            },
            fetchRemoteProfile: { _, _ in nil },
            pruneUnsavedContactState: { _, _ in }
        )

        let closedPicker = Task {
            await manager.refreshEligibleTargets(contactsManager: contactsManager, profilePublicKey: Self.pickerProfileKey)
        }
        try await waitUntil { contactsManager.isLoading }
        closedPicker.cancel()
        let reopenedPicker = Task {
            await manager.refreshEligibleTargets(contactsManager: contactsManager, profilePublicKey: Self.pickerProfileKey)
        }
        try await Task.sleep(for: .milliseconds(20))
        release.finish()
        await closedPicker.value
        await reopenedPicker.value

        XCTAssertTrue(contactsManager.hasLoaded)
        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: savedKey)])
    }

    func testActivatingAnIdentityAfterTheNoProfileAnswerShowsLoading() {
        let sdk = PaymentRequestSdkMock(records: [])
        let manager = paymentRequestManager(sdk: sdk)
        manager.clear()
        manager.markNoEligibleTargets()
        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)

        manager.activate(identity: "pubky\(String(repeating: "x", count: 52))")

        XCTAssertEqual(manager.eligibleTargetsStatus, .loading)
    }

    func testPickerWithoutProfileShowsNoEligibleTargetsAtOnce() async {
        let sdk = PaymentRequestSdkMock(records: [])
        let manager = paymentRequestManager(sdk: sdk)
        manager.clear()

        await manager.refreshEligibleTargets(contactsManager: ContactsManager(), profilePublicKey: nil, waitingAtMost: .seconds(60))

        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testPickerWhileProfileSignInIsPendingFailsAtOnce() async {
        let sdk = PaymentRequestSdkMock(records: [])
        let manager = paymentRequestManager(sdk: sdk)
        manager.clear()
        let start = ContinuousClock.now

        await manager.refreshEligibleTargets(
            contactsManager: ContactsManager(), profilePublicKey: nil, isProfileSignInPending: true, waitingAtMost: .seconds(60)
        )

        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(manager.eligibleTargetsStatus, .failed)
    }

    func testRecipientEmptyStateWaitsForFinishedDiscovery() {
        func state(_ query: String, _ status: PaykitPaymentRequestTargetsStatus, hasTargets: Bool = false) -> PaykitRecipientEmptyState? {
            PaykitRecipientEmptyState(hasRecipients: false, hasEligibleTargets: hasTargets, query: query, status: status)
        }
        XCTAssertNil(PaykitRecipientEmptyState(hasRecipients: true, hasEligibleTargets: true, query: "", status: .loading))
        XCTAssertNil(PaykitRecipientEmptyState(hasRecipients: true, hasEligibleTargets: true, query: "", status: .failed))
        XCTAssertEqual(state("", .loading), .loading)
        XCTAssertEqual(state("bob", .loading), .loading)
        XCTAssertEqual(state("", .failed), .failed)
        XCTAssertEqual(state("bob", .failed), .failed)
        XCTAssertEqual(state("bob", .failed, hasTargets: true), .noMatch)
        XCTAssertEqual(state("", .failed, hasTargets: true), .failed)
        XCTAssertEqual(state(" ", .loaded), .unavailable)
        XCTAssertEqual(state("bob", .loaded), .noMatch)
    }

    func testEligibleTargetsKeepPreviousTargetWhenCapabilityLookupFails() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let target = PaykitPaymentRequestTarget(publicKey: savedKey)
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        await sdk.setCapabilityLookupFailing(true, for: savedKey)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertEqual(manager.eligibleTargets, [target])
    }

    func testEligibleTargetsSurviveLinkedPeerLookupFailure() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let target = PaykitPaymentRequestTarget(publicKey: savedKey)
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        await sdk.setLinkedPeersError(.linkedPeers)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])

        XCTAssertEqual(manager.eligibleTargets, [target])
    }

    func testSingleEligibilityRefreshAddsNewlyEligibleContact() async {
        let firstKey = "pubky\(String(repeating: "a", count: 52))"
        let secondKey = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: firstKey, state: .linked)],
            requestCapabilitiesByPublicKey: [firstKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [firstKey, secondKey])
        await sdk.configureRecipients(
            peers: [
                linkedPeer(counterparty: firstKey, state: .linked),
                linkedPeer(counterparty: secondKey, state: .linked),
            ],
            requestCapabilitiesByPublicKey: [
                firstKey: true,
                secondKey: true,
            ]
        )

        let target = await manager.refreshEligibleTarget(publicKey: secondKey)

        let expected = PaykitPaymentRequestTarget(publicKey: secondKey)
        XCTAssertEqual(target, expected)
        XCTAssertEqual(
            manager.eligibleTargets,
            [PaykitPaymentRequestTarget(publicKey: firstKey), expected]
        )
    }

    func testSelectedRecipientCanRefreshBeforeFullContactDiscovery() async {
        let selected = "pubky\(String(repeating: "a", count: 52))"
        let unrelated = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: selected, state: .linked), linkedPeer(counterparty: unrelated, state: .linked)],
            requestCapabilitiesByPublicKey: [selected: true, unrelated: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        manager.updateSavedPublicKeys([selected, unrelated])

        let target = await manager.refreshEligibleTarget(publicKey: selected)

        XCTAssertEqual(target, PaykitPaymentRequestTarget(publicKey: selected))
        let lookups = await sdk.capabilityLookupPublicKeys
        XCTAssertEqual(lookups, [selected])
    }

    func testSavedContactUpdateImmediatelyRemovesTargetWithoutNetworkDiscovery() async {
        let key = "pubky\(String(repeating: "a", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: key, state: .linked)],
            requestCapabilitiesByPublicKey: [key: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [key])

        manager.updateSavedPublicKeys([])
        let target = await manager.refreshEligibleTarget(publicKey: key)

        XCTAssertNil(target)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
        let lookups = await sdk.capabilityLookupPublicKeys
        XCTAssertEqual(lookups, [key])
    }

    func testOnlyTheRefreshOfEverySavedContactReadsCapabilitiesInBulk() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        try await sdk.setProposalResult(paymentRequestRecord(
            id: "outgoing",
            counterparty: savedKey,
            role: .payee,
            expiresAt: timestamp(expiresAt)
        ))
        let manager = paymentRequestManager(sdk: sdk)

        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        let target = await manager.refreshEligibleTarget(publicKey: savedKey)
        _ = try await manager.propose(
            PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "Coffee", expiresAt: expiresAt),
            to: XCTUnwrap(target)
        )

        let priorities = await sdk.capabilityReadPriorities()
        XCTAssertEqual(
            priorities,
            [.bulk, .interactive, .interactive],
            "Contact detail's Pay check and a proposal must not queue behind the Contacts list's bulk reads"
        )
    }

    func testSingleEligibilityRefreshRemovesContactThatIsNoLongerLinked() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        await sdk.configureRecipients(peers: [], requestCapabilitiesByPublicKey: [savedKey: true])

        let target = await manager.refreshEligibleTarget(publicKey: savedKey)

        XCTAssertNil(target)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testSingleEligibilityRefreshIgnoresUnsavedContact() async {
        let unsavedKey = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: unsavedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [unsavedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)

        let target = await manager.refreshEligibleTarget(publicKey: unsavedKey)

        XCTAssertNil(target)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testWaitingForEligibleTargetCancelsLookupAtTimeout() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await sdk.setLinkedPeersError(.linkedPeers)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        await sdk.setLinkedPeersError(nil)
        await sdk.pauseNextLinkedPeers()

        let target = await manager.eligibleTarget(publicKey: savedKey, waitingAtMost: .milliseconds(50))

        XCTAssertNil(target)
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        let abandonedRefresh = manager.startEligibleTargetRefresh(publicKey: savedKey)
        await sdk.resumeLinkedPeers()
        let abandonedTarget = await abandonedRefresh.value
        XCTAssertNil(abandonedTarget)
        let lookups = await sdk.capabilityLookups()
        XCTAssertEqual(lookups, 0)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)

        let refreshed = await manager.startEligibleTargetRefresh(publicKey: savedKey).value
        XCTAssertEqual(refreshed, PaykitPaymentRequestTarget(publicKey: savedKey))
    }

    func testSingleEligibilityRefreshRemovesContactThatStoppedAcceptingRequests() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: false]
        )

        let target = await manager.refreshEligibleTarget(publicKey: savedKey)

        XCTAssertNil(target)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testFailedEligibilityRefreshDropsDeletedContacts() async {
        let keptKey = "pubky\(String(repeating: "a", count: 52))"
        let deletedKey = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [
                linkedPeer(counterparty: keptKey, state: .linked),
                linkedPeer(counterparty: deletedKey, state: .linked),
            ],
            requestCapabilitiesByPublicKey: [
                keptKey: true,
                deletedKey: true,
            ]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [keptKey, deletedKey])

        await sdk.setLinkedPeersError(.linkedPeers)
        await manager.refreshEligibleTargets(savedPublicKeys: [keptKey])

        XCTAssertEqual(
            manager.eligibleTargets,
            [PaykitPaymentRequestTarget(publicKey: keptKey)]
        )
    }

    func testFailedFullRefreshCannotRemoveNewlySavedEligibleTarget() async throws {
        let firstKey = "pubky\(String(repeating: "a", count: 52))"
        let addedKey = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: addedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [addedKey: true]
        )
        await sdk.setLinkedPeersError(.linkedPeers)
        await sdk.pauseNextLinkedPeers()
        let manager = paymentRequestManager(sdk: sdk)

        let fullRefresh = Task {
            await manager.refreshEligibleTargets(savedPublicKeys: [firstKey])
        }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        manager.updateSavedPublicKeys([firstKey, addedKey])
        await sdk.setLinkedPeersError(nil)
        let target = await manager.refreshEligibleTarget(publicKey: addedKey)
        await sdk.resumeLinkedPeers()
        await fullRefresh.value

        XCTAssertEqual(target, PaykitPaymentRequestTarget(publicKey: addedKey))
        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: addedKey)])
        let immediateTarget = await manager.eligibleTarget(publicKey: addedKey, waitingAtMost: .seconds(2))
        XCTAssertEqual(immediateTarget, target)
        // The superseded full refresh runs again so the picker's first load can finish.
        let lookups = await sdk.capabilityLookupPublicKeys
        XCTAssertEqual(lookups, [addedKey, addedKey])
        XCTAssertEqual(manager.eligibleTargetsStatus, .loaded)
    }

    func testReorderedSavedKeysAllowPendingEligibilityRefreshToComplete() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let otherKey = "pubky\(String(repeating: "a", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        await sdk.pauseNextLinkedPeers()
        let manager = paymentRequestManager(sdk: sdk)

        let fullRefresh = Task {
            await manager.refreshEligibleTargets(savedPublicKeys: [savedKey, otherKey])
        }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        manager.updateSavedPublicKeys([otherKey, savedKey])
        await sdk.resumeLinkedPeers()
        await fullRefresh.value

        XCTAssertEqual(manager.eligibleTargets, [PaykitPaymentRequestTarget(publicKey: savedKey)])
    }

    func testSingleEligibilityRefreshCannotOverwriteNewerFullRefresh() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        await sdk.pauseNextLinkedPeers()

        let singleRefresh = Task {
            await manager.refreshEligibleTarget(publicKey: savedKey)
        }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        await sdk.configureRecipients(peers: [], requestCapabilitiesByPublicKey: [savedKey: true])
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        await sdk.resumeLinkedPeers()
        let target = await singleRefresh.value

        XCTAssertNil(target)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testOlderFullRefreshCannotOverwriteNewerSingleRefresh() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        await sdk.pauseNextLinkedPeers()

        let fullRefresh = Task {
            await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        await sdk.configureRecipients(peers: [], requestCapabilitiesByPublicKey: [savedKey: true])
        let target = await manager.refreshEligibleTarget(publicKey: savedKey)
        await sdk.resumeLinkedPeers()
        await fullRefresh.value

        XCTAssertNil(target)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testFullRefreshKeepsOtherContactsWhenSingleRefreshFinishesFirst() async throws {
        let refreshedKey = "pubky\(String(repeating: "a", count: 52))"
        let otherKey = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: refreshedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [refreshedKey: true, otherKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [refreshedKey, otherKey])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: otherKey, state: .linked)],
            requestCapabilitiesByPublicKey: [refreshedKey: true, otherKey: true]
        )
        await sdk.pauseNextLinkedPeers()

        let fullRefresh = Task {
            await manager.refreshEligibleTargets(savedPublicKeys: [refreshedKey, otherKey])
        }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        await sdk.configureRecipients(
            peers: [
                linkedPeer(counterparty: refreshedKey, state: .linked),
                linkedPeer(counterparty: otherKey, state: .linked),
            ],
            requestCapabilitiesByPublicKey: [refreshedKey: true, otherKey: true]
        )
        _ = await manager.refreshEligibleTarget(publicKey: refreshedKey)
        await sdk.resumeLinkedPeers()
        await fullRefresh.value

        XCTAssertEqual(
            Set(manager.eligibleTargets),
            [
                PaykitPaymentRequestTarget(publicKey: refreshedKey),
                PaykitPaymentRequestTarget(publicKey: otherKey),
            ]
        )
    }

    func testFailedSingleRefreshDoesNotOverrideOverlappingFullRefresh() async throws {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        await sdk.pauseNextLinkedPeers()

        let fullRefresh = Task {
            await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        await sdk.setCapabilityLookupFailing(true, for: savedKey)
        let target = await manager.refreshEligibleTarget(publicKey: savedKey)
        await sdk.setCapabilityLookupFailing(false, for: savedKey)
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: false]
        )
        await sdk.resumeLinkedPeers()
        await fullRefresh.value

        XCTAssertEqual(target, PaykitPaymentRequestTarget(publicKey: savedKey))
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testWaitingForEligibleTargetSkipsRecentlyCheckedContact() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let clock = PaymentRequestTestClock(Date())
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: false]
        )
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        let callsAfterRefresh = await sdk.linkedPeersCalls()

        let target = await manager.eligibleTarget(publicKey: savedKey, waitingAtMost: .seconds(2))

        XCTAssertNil(target)
        let callsAfterWait = await sdk.linkedPeersCalls()
        XCTAssertEqual(callsAfterWait, callsAfterRefresh)
    }

    func testWaitingForEligibleTargetRechecksContactThatWasStillLinking() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        for fullRefresh in [false, true] {
            let sdk = PaymentRequestSdkMock(records: [])
            await sdk.configureRecipients(
                peers: [linkedPeer(counterparty: savedKey, state: .linking)],
                requestCapabilitiesByPublicKey: [savedKey: true]
            )
            let manager = paymentRequestManager(sdk: sdk)
            manager.updateSavedPublicKeys([savedKey])
            if fullRefresh {
                await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
            } else {
                _ = await manager.refreshEligibleTarget(publicKey: savedKey)
            }
            await sdk.configureRecipients(
                peers: [linkedPeer(counterparty: savedKey, state: .linked)],
                requestCapabilitiesByPublicKey: [savedKey: true]
            )

            let target = await manager.eligibleTarget(publicKey: savedKey, waitingAtMost: .seconds(2))

            XCTAssertEqual(target, PaykitPaymentRequestTarget(publicKey: savedKey))
            let lookups = await sdk.capabilityLookupPublicKeys
            XCTAssertEqual(lookups, [savedKey])
        }
    }

    func testWaitingForEligibleTargetRechecksAfterRecentWindow() async {
        let savedKey = "pubky\(String(repeating: "y", count: 52))"
        let clock = PaymentRequestTestClock(Date())
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: false]
        )
        let manager = paymentRequestManager(sdk: sdk, clock: clock)
        await manager.refreshEligibleTargets(savedPublicKeys: [savedKey])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: savedKey, state: .linked)],
            requestCapabilitiesByPublicKey: [savedKey: true]
        )
        clock.advance(by: 31)

        let target = await manager.eligibleTarget(publicKey: savedKey, waitingAtMost: .seconds(2))

        XCTAssertEqual(target, PaykitPaymentRequestTarget(publicKey: savedKey))
    }

    func testOlderEligibilityRefreshCannotOverwriteNewerContacts() async throws {
        let firstKey = "pubky\(String(repeating: "a", count: 52))"
        let secondKey = "pubky\(String(repeating: "b", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: firstKey, state: .linked)],
            requestCapabilitiesByPublicKey: [firstKey: true]
        )
        await sdk.pauseNextLinkedPeers()
        let manager = paymentRequestManager(sdk: sdk)

        let olderRefresh = Task {
            await manager.refreshEligibleTargets(savedPublicKeys: [firstKey])
        }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: secondKey, state: .linked)],
            requestCapabilitiesByPublicKey: [secondKey: true]
        )
        await manager.refreshEligibleTargets(savedPublicKeys: [secondKey])
        await sdk.resumeLinkedPeers()
        await olderRefresh.value

        XCTAssertEqual(
            manager.eligibleTargets,
            [PaykitPaymentRequestTarget(publicKey: secondKey)]
        )
    }

    func testProposeBuildsOneTimeBitcoinTermsAndDrainsOutbox() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        try await sdk.setProposalResult(paymentRequestRecord(
            id: "outgoing",
            counterparty: publicKey,
            role: .payee,
            expiresAt: timestamp(expiresAt)
        ))
        let activity = PaykitPaymentActivity()
        let manager = paymentRequestManager(sdk: sdk, paymentActivity: activity)
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)

        let wasPaused = await PrivatePaykitService.shared.isBackgroundWorkPaused
        addTeardownBlock { await PrivatePaykitService.shared.setBackgroundWorkPaused(wasPaused) }
        await sdk.pauseNextLinkedPeers()
        await sdk.pauseNextProposal()
        await sdk.pauseNextProcess()
        let proposal = Task {
            try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "Coffee", expiresAt: expiresAt),
                to: target
            )
        }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        XCTAssertTrue(activity.shouldDeferRefresh)
        XCTAssertFalse(activity.isActive)
        await sdk.resumeLinkedPeers()
        try await waitUntil { await sdk.proposalIsPaused() }
        XCTAssertTrue(activity.shouldDeferRefresh)
        await PrivatePaykitService.shared.setBackgroundWorkPaused(true)
        await sdk.resumeProposal()
        try await waitUntil { await sdk.processIsPaused() }
        XCTAssertTrue(activity.shouldDeferRefresh)
        let otherReview = activity.beginReview()
        await sdk.resumeProcess()
        let request = try await proposal.value
        XCTAssertTrue(activity.shouldDeferRefresh)
        activity.endReview(otherReview)
        XCTAssertFalse(activity.shouldDeferRefresh)
        XCTAssertFalse(manager.isCreatingRequest)

        XCTAssertEqual(request.amount.atomic, 1)
        XCTAssertEqual(request.note, "Coffee")
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.proposedRequests.count, 1)
        XCTAssertEqual(snapshot.proposedRequests.first?.counterparty, publicKey)
        XCTAssertEqual(snapshot.proposedRequests.first?.amount, "0.00000001")
        XCTAssertEqual(snapshot.proposedRequests.first?.asset, "btc")
        XCTAssertNil(snapshot.proposedRequests.first?.recurrence)
        XCTAssertEqual(snapshot.proposedRequests.first?.metadata, #"{"note":"Coffee"}"#)
        XCTAssertTrue(snapshot.proposedRequests.first?.endpointIdentifiers.contains(
            PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
        ) == true)
        XCTAssertTrue(snapshot.proposedRequests.first?.endpointIdentifiers.allSatisfy {
            PublicPaykitService.MethodId(rawValue: $0)?.onchainNetwork.map { $0 == Bitkit.Env.network } ?? true
        } == true)
        XCTAssertEqual(snapshot.processCallCount, 0)
        XCTAssertEqual(snapshot.processedCounterparties, [publicKey])
        let priorities = await sdk.operationPriorities
        XCTAssertEqual(priorities["identity"], [.background, .interactive])
        XCTAssertEqual(priorities["peers"], [.background, .interactive])
        XCTAssertEqual(priorities["delivery"], [.interactive])
    }

    func testCancelledProposalReleasesReviewAndAllowsAnotherCreation() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        try await sdk.setProposalResult(paymentRequestRecord(
            id: "outgoing", counterparty: publicKey, role: .payee, expiresAt: timestamp(expiresAt)
        ))
        let activity = PaykitPaymentActivity()
        let manager = paymentRequestManager(sdk: sdk, paymentActivity: activity)
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)
        let draft = PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "", expiresAt: expiresAt)
        await sdk.pauseNextLinkedPeers()
        let proposal = Task { try await manager.propose(draft, to: target) }
        try await waitUntil { await sdk.linkedPeersIsPaused() }
        XCTAssertTrue(activity.shouldDeferRefresh)

        proposal.cancel()
        await sdk.resumeLinkedPeers()
        do {
            _ = try await proposal.value
            XCTFail("Expected cancelled recipient discovery")
        } catch is CancellationError {}
        XCTAssertFalse(activity.shouldDeferRefresh)
        XCTAssertFalse(manager.isCreatingRequest)
        let cancelledSnapshot = await sdk.snapshot()
        XCTAssertTrue(cancelledSnapshot.proposedRequests.isEmpty)
        XCTAssertTrue(cancelledSnapshot.processedCounterparties.isEmpty)

        let request = try await manager.propose(draft, to: target)
        XCTAssertEqual(request.paymentRequestId, "outgoing")
        XCTAssertFalse(activity.shouldDeferRefresh)
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.proposedRequests.count, 1)
        XCTAssertEqual(snapshot.processedCounterparties, [publicKey])
    }

    func testProposalsOnlyInspectAndDrainSelectedSavedTarget() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let unrelatedKey = "pubky\(String(repeating: "a", count: 52))"
        let expectedIdentity = "pubky\(String(repeating: "z", count: 52))"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiresAt = now.addingTimeInterval(60)
        let target = PaykitPaymentRequestTarget(publicKey: publicKey)
        let savedPublicKeys = [unrelatedKey, String(publicKey.dropFirst(5)), publicKey]

        for isSubscription in [false, true] {
            let sdk = PaymentRequestSdkMock(records: [])
            await sdk.configureRecipients(
                peers: [
                    linkedPeer(counterparty: unrelatedKey, state: .linked),
                    linkedPeer(counterparty: publicKey, state: .linked),
                ],
                requestCapabilitiesByPublicKey: [publicKey: true, unrelatedKey: true]
            )
            await sdk.setCapabilityLookupFailing(true, for: unrelatedKey)
            try await sdk.setProposalResult(paymentRequestRecord(
                counterparty: publicKey, role: .payee, proposalOutboundMessageId: 7
            ))
            await sdk.setProcessReports([OutboundPrivateCounterpartySendReport(
                counterparty: publicKey,
                report: OutboundPrivateSendReport(
                    attempted: [7], sent: [7], failed: [], reservationCleanupFailures: [], recoveryMarkerFailures: []
                ),
                error: nil
            )])
            await sdk.pauseNextProcess(for: unrelatedKey)
            let service = PaykitPaymentRequestService(
                sdk: sdk, now: { now }, isPrivatePaymentPublishingEnabled: { true },
                marketRate: { PaykitExchangeRate(price: "100000", timestamp: now) }, logWarning: { _ in }
            )

            let completed = expectation(description: "Selected proposal completes without unrelated delivery")
            let proposal = Task {
                let status: PaykitPaymentRequest.DeliveryStatus? = if isSubscription {
                    try await service.proposeSubscription(
                        PaykitSubscriptionDraft(
                            amount: PaykitAmount(asset: .btc, atomic: 1000), name: "Support", description: "", frequency: .month,
                            expiresAt: expiresAt, iconData: nil
                        ),
                        to: target, savedPublicKeys: savedPublicKeys, expectedIdentity: expectedIdentity,
                        validateBeforeProposing: {}
                    ).deliveryStatus
                } else {
                    try await service.propose(
                        PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1000), note: "Support", expiresAt: expiresAt),
                        to: target, savedPublicKeys: savedPublicKeys, expectedIdentity: expectedIdentity
                    ).deliveryStatus
                }
                completed.fulfill()
                return status
            }
            await fulfillment(of: [completed], timeout: 1)
            await sdk.resumeProcess()
            let status = try await proposal.value

            XCTAssertEqual(status, .sent)
            let lookups = await sdk.capabilityLookupPublicKeys
            XCTAssertEqual(lookups, isSubscription ? [publicKey, publicKey] : [publicKey])
            let snapshot = await sdk.snapshot()
            XCTAssertEqual(snapshot.proposedRequests.map(\.counterparty), [publicKey])
            XCTAssertEqual(snapshot.processedCounterparties, [publicKey])
            XCTAssertEqual(snapshot.processCallCount, 0)
            XCTAssertEqual(snapshot.paymentRequestListCallCount, 0)
        }
    }

    func testProposalsUseFreshDeliveryStatusOnlyForTheCommittedProposal() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let expectedIdentity = "pubky\(String(repeating: "z", count: 52))"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiresAt = now.addingTimeInterval(60)
        let record = try paymentRequestRecord(counterparty: publicKey, role: .payee, proposalOutboundMessageId: 7)
        var sent = record
        sent.proposalOutboundStatus = .sent
        var otherMessage = sent
        otherMessage.proposalOutboundMessageId = 8
        var otherRequest = sent
        otherRequest.paymentRequestId = "another-request"
        var otherPeer = sent
        otherPeer.counterparty = expectedIdentity
        var otherRole = sent
        otherRole.localRole = .payer
        let cases: [(PaymentRequestRecord?, UInt64?, Bool, PaykitPaymentRequest.DeliveryStatus)] = [
            (sent, nil, false, .sent), (record, nil, false, .queued), (nil, nil, false, .queued),
            (otherMessage, nil, false, .queued), (otherRequest, nil, false, .queued),
            (otherPeer, nil, false, .queued), (otherRole, nil, false, .queued),
            (record, 7, false, .queued), (sent, 8, false, .sent), (sent, nil, true, .sent),
        ]

        for isSubscription in [false, true] {
            for (freshRecord, failedMessageId, processFails, expectedStatus) in cases {
                let sdk = PaymentRequestSdkMock(records: [])
                await sdk.configureRecipients(
                    peers: [linkedPeer(counterparty: publicKey, state: .linked)],
                    requestCapabilitiesByPublicKey: [publicKey: true]
                )
                await sdk.setProposalResult(record)
                if let failedMessageId {
                    await sdk.setProcessReports([OutboundPrivateCounterpartySendReport(
                        counterparty: publicKey,
                        report: OutboundPrivateSendReport(
                            attempted: [failedMessageId], sent: [],
                            failed: [OutboundPrivateSendFailure(
                                outboundMessageId: failedMessageId, error: PaymentRequestIntakeError(noPointer: .init())
                            )],
                            reservationCleanupFailures: [], recoveryMarkerFailures: []
                        ),
                        error: nil
                    )])
                }
                if processFails {
                    await sdk.failNextProcess()
                }
                await sdk.pauseNextProcess()
                let service = PaykitPaymentRequestService(
                    sdk: sdk, now: { now }, isPrivatePaymentPublishingEnabled: { true },
                    marketRate: { PaykitExchangeRate(price: "100000", timestamp: now) }, logWarning: { _ in }
                )
                let target = PaykitPaymentRequestTarget(publicKey: publicKey)
                let proposal = Task {
                    if isSubscription {
                        return try await service.proposeSubscription(
                            PaykitSubscriptionDraft(
                                amount: PaykitAmount(asset: .btc, atomic: 1000), name: "Support", description: "", frequency: .month,
                                expiresAt: expiresAt, iconData: nil
                            ),
                            to: target, savedPublicKeys: [publicKey], expectedIdentity: expectedIdentity,
                            validateBeforeProposing: {}
                        ).deliveryStatus
                    }
                    return try await service.propose(
                        PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1000), note: "Support", expiresAt: expiresAt),
                        to: target, savedPublicKeys: [publicKey], expectedIdentity: expectedIdentity
                    ).deliveryStatus
                }
                try await waitUntil { await sdk.processIsPaused() }
                await sdk.setRecords(freshRecord.map { [$0] } ?? [])
                await sdk.resumeProcess()

                let status = try await proposal.value
                XCTAssertEqual(status, expectedStatus)
                let snapshot = await sdk.snapshot()
                XCTAssertEqual(snapshot.proposedRequests.count, 1)
                XCTAssertEqual(snapshot.paymentRequestListCallCount, failedMessageId == 7 ? 0 : 1)
            }
        }
    }

    func testProposeRemainsCreatedWhenDeliveryStatusReadFails() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        for error in [PaymentRequestSdkMockError.process, CancellationError()] as [Error] {
            let sdk = PaymentRequestSdkMock(records: [])
            await sdk.configureRecipients(
                peers: [linkedPeer(counterparty: publicKey, state: .linked)],
                requestCapabilitiesByPublicKey: [publicKey: true]
            )
            try await sdk.setProposalResult(paymentRequestRecord(
                id: "outgoing", counterparty: publicKey, role: .payee, proposalOutboundMessageId: 7
            ))
            await sdk.setPaymentRequestListError(error)
            let activity = PaykitPaymentActivity()
            let manager = paymentRequestManager(sdk: sdk, paymentActivity: activity)
            await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])

            let request = try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "", expiresAt: expiresAt),
                to: XCTUnwrap(manager.eligibleTargets.first)
            )

            XCTAssertFalse(activity.shouldDeferRefresh)
            XCTAssertFalse(manager.isCreatingRequest)
            XCTAssertEqual(request.deliveryStatus, .queued)
            XCTAssertEqual(manager.outgoingRequests.map(\.paymentRequestId), ["outgoing"])
            let snapshot = await sdk.snapshot()
            XCTAssertEqual(snapshot.proposedRequests.count, 1)
        }
    }

    func testProposalDoesNotUseDeliveryStatusFromAReplacementIdentity() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        var record = try paymentRequestRecord(
            id: "outgoing", counterparty: publicKey, role: .payee, proposalOutboundMessageId: 7
        )
        await sdk.setProposalResult(record)
        await sdk.pauseNextProcess()
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)
        let proposal = Task {
            try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "", expiresAt: expiresAt), to: target
            )
        }
        try await waitUntil { await sdk.processIsPaused() }
        let replacementIdentity = "pubky\(String(repeating: "a", count: 52))"
        manager.activate(identity: replacementIdentity)
        await sdk.setActiveIdentity(replacementIdentity)
        record.proposalOutboundStatus = .sent
        await sdk.setRecords([record])
        await sdk.resumeProcess()

        let request = try await proposal.value
        XCTAssertEqual(request.deliveryStatus, .queued)
        XCTAssertTrue(manager.outgoingRequests.isEmpty)
        let snapshot = await sdk.snapshot()
        XCTAssertEqual(snapshot.proposedRequests.count, 1)
        XCTAssertEqual(snapshot.paymentRequestListCallCount, 0)
    }

    func testProposalsRejectUnsavedSelectedTarget() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let unrelatedKey = "pubky\(String(repeating: "a", count: 52))"
        let expectedIdentity = "pubky\(String(repeating: "z", count: 52))"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiresAt = now.addingTimeInterval(60)
        let target = PaykitPaymentRequestTarget(publicKey: publicKey)

        for isSubscription in [false, true] {
            let sdk = PaymentRequestSdkMock(records: [])
            await sdk.configureRecipients(
                peers: [
                    linkedPeer(counterparty: publicKey, state: .linked),
                    linkedPeer(counterparty: unrelatedKey, state: .linked),
                ],
                requestCapabilitiesByPublicKey: [publicKey: true, unrelatedKey: true]
            )
            try await sdk.setProposalResult(paymentRequestRecord(counterparty: publicKey, role: .payee))
            let service = PaykitPaymentRequestService(
                sdk: sdk, now: { now }, isPrivatePaymentPublishingEnabled: { true }, logWarning: { _ in }
            )

            do {
                if isSubscription {
                    _ = try await service.proposeSubscription(
                        PaykitSubscriptionDraft(
                            amount: PaykitAmount(asset: .btc, atomic: 1000), name: "Support", description: "", frequency: .month,
                            expiresAt: expiresAt, iconData: nil
                        ),
                        to: target, savedPublicKeys: [unrelatedKey], expectedIdentity: expectedIdentity,
                        validateBeforeProposing: {}
                    )
                } else {
                    _ = try await service.propose(
                        PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1000), note: "Support", expiresAt: expiresAt),
                        to: target, savedPublicKeys: [unrelatedKey], expectedIdentity: expectedIdentity
                    )
                }
                XCTFail("Expected the unsaved target to be rejected, subscription: \(isSubscription)")
            } catch {
                XCTAssertEqual(error as? PaykitPaymentRequestError, .requestUnavailable)
            }

            let lookups = await sdk.capabilityLookupPublicKeys
            XCTAssertTrue(lookups.isEmpty)
            let snapshot = await sdk.snapshot()
            XCTAssertTrue(snapshot.proposedRequests.isEmpty)
            XCTAssertEqual(snapshot.uploadCount, 0)
        }
    }

    func testProposeRemainsCreatedWhenImmediateDeliveryFails() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        for cancelled in [false, true] {
            let sdk = PaymentRequestSdkMock(records: [])
            await sdk.configureRecipients(
                peers: [linkedPeer(counterparty: publicKey, state: .linked)],
                requestCapabilitiesByPublicKey: [publicKey: true]
            )
            try await sdk.setProposalResult(paymentRequestRecord(
                id: "outgoing",
                counterparty: publicKey,
                role: .payee,
                expiresAt: timestamp(expiresAt),
                proposalOutboundMessageId: 7
            ))
            if cancelled {
                await sdk.cancelNextProcess()
            } else {
                await sdk.failNextProcess()
            }
            let activity = PaykitPaymentActivity()
            let manager = paymentRequestManager(sdk: sdk, paymentActivity: activity)
            await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])

            let request = try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "", expiresAt: expiresAt),
                to: XCTUnwrap(manager.eligibleTargets.first)
            )

            XCTAssertFalse(activity.shouldDeferRefresh)
            XCTAssertFalse(manager.isCreatingRequest)
            XCTAssertEqual(request.deliveryStatus, .queued)
            XCTAssertEqual(manager.outgoingRequests.map(\.paymentRequestId), ["outgoing"])
            let snapshot = await sdk.snapshot()
            XCTAssertEqual(snapshot.proposedRequests.count, 1)
            XCTAssertEqual(snapshot.processCallCount, 0)
            XCTAssertEqual(snapshot.processedCounterparties, [publicKey])
            XCTAssertEqual(snapshot.paymentRequestListCallCount, cancelled ? 0 : 1)
        }
    }

    func testProposeRevalidatesTargetBeforeEnqueueing() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        try await sdk.setProposalResult(paymentRequestRecord(
            id: "outgoing",
            counterparty: publicKey,
            role: .payee,
            expiresAt: timestamp(expiresAt)
        ))
        let activity = PaykitPaymentActivity()
        let manager = paymentRequestManager(sdk: sdk, paymentActivity: activity)
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)

        await sdk.configureRecipients(peers: [], requestCapabilitiesByPublicKey: [publicKey: true])

        do {
            _ = try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "", expiresAt: expiresAt),
                to: target
            )
            XCTFail("Expected the stale target to be rejected")
        } catch let error as PaykitPaymentRequestError {
            XCTAssertEqual(error, .requestUnavailable)
        }
        XCTAssertFalse(activity.shouldDeferRefresh)
        XCTAssertFalse(manager.isCreatingRequest)
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.proposedRequests.isEmpty)
    }

    func testExpiredDraftIsRejectedBeforeEnqueueing() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        let manager = paymentRequestManager(sdk: sdk, clock: PaymentRequestTestClock(now))
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)

        do {
            _ = try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "", expiresAt: now),
                to: target
            )
            XCTFail("Expected the expired draft to be rejected")
        } catch let error as PaykitPaymentRequestError {
            XCTAssertEqual(error, .requestExpired)
        }
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.proposedRequests.isEmpty)
    }

    func testProposalCompletionAfterClearDoesNotRepopulateManager() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        try await sdk.setProposalResult(paymentRequestRecord(
            id: "outgoing",
            counterparty: publicKey,
            role: .payee,
            expiresAt: timestamp(expiresAt)
        ))
        await sdk.pauseNextProposal()
        let activity = PaykitPaymentActivity()
        let manager = paymentRequestManager(sdk: sdk, paymentActivity: activity)
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)

        let task = Task {
            try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "", expiresAt: expiresAt),
                to: target
            )
        }
        try await waitUntil { await sdk.proposalIsPaused() }
        XCTAssertTrue(activity.shouldDeferRefresh)
        manager.clear()
        await sdk.resumeProposal()

        let committedRequest = try await task.value
        XCTAssertFalse(activity.shouldDeferRefresh)
        XCTAssertEqual(committedRequest.paymentRequestId, "outgoing")
        XCTAssertTrue(manager.outgoingRequests.isEmpty)
        XCTAssertTrue(manager.eligibleTargets.isEmpty)
    }

    func testProposalDoesNotCommitAfterSdkIdentityChanges() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        try await sdk.setProposalResult(paymentRequestRecord(
            id: "outgoing",
            counterparty: publicKey,
            role: .payee,
            expiresAt: timestamp(expiresAt)
        ))
        await sdk.pauseNextProposal()
        let activity = PaykitPaymentActivity()
        let manager = paymentRequestManager(sdk: sdk, paymentActivity: activity)
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)

        let proposal = Task {
            try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "", expiresAt: expiresAt),
                to: target
            )
        }
        try await waitUntil { await sdk.proposalIsPaused() }
        XCTAssertTrue(activity.shouldDeferRefresh)
        await sdk.setActiveIdentity("pubky\(String(repeating: "a", count: 52))")
        await sdk.resumeProposal()

        do {
            _ = try await proposal.value
            XCTFail("Expected the identity change to cancel the proposal")
        } catch let error as PaykitPaymentRequestError {
            XCTAssertEqual(error, .requestUnavailable)
        }
        XCTAssertFalse(activity.shouldDeferRefresh)
        XCTAssertFalse(manager.isCreatingRequest)
        let snapshot = await sdk.snapshot()
        XCTAssertTrue(snapshot.proposedRequests.isEmpty)
        XCTAssertTrue(manager.outgoingRequests.isEmpty)
    }

    func testProposalReportsConfirmedDelivery() async throws {
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        let messageId: UInt64 = 7
        let sdk = PaymentRequestSdkMock(records: [])
        await sdk.configureRecipients(
            peers: [linkedPeer(counterparty: publicKey, state: .linked)],
            requestCapabilitiesByPublicKey: [publicKey: true]
        )
        try await sdk.setProposalResult(paymentRequestRecord(
            id: "outgoing",
            counterparty: publicKey,
            role: .payee,
            expiresAt: timestamp(expiresAt),
            proposalOutboundMessageId: messageId
        ))
        await sdk.setProcessReports([
            OutboundPrivateCounterpartySendReport(
                counterparty: publicKey,
                report: OutboundPrivateSendReport(
                    attempted: [messageId],
                    sent: [messageId],
                    failed: [],
                    reservationCleanupFailures: [],
                    recoveryMarkerFailures: []
                ),
                error: nil
            ),
        ])
        let manager = paymentRequestManager(sdk: sdk)
        await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
        let target = try XCTUnwrap(manager.eligibleTargets.first)

        let request = try await manager.propose(
            PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .btc, atomic: 1), note: "", expiresAt: expiresAt),
            to: target
        )

        XCTAssertEqual(request.deliveryStatus, .sent)
    }

    func testManualPresentationDoesNotFallThroughToAutomaticRequest() async throws {
        let first = try paymentRequestRecord(id: "first")
        let second = try paymentRequestRecord(id: "second")
        let manager = paymentRequestManager(sdk: PaymentRequestSdkMock(records: [first, second]))
        await manager.refresh()
        let secondRequest = try XCTUnwrap(manager.pendingRequests.first { $0.paymentRequestId == "second" })

        XCTAssertTrue(manager.requestPresentation(secondRequest))
        XCTAssertEqual(manager.requestsForPresentation(), [secondRequest])
    }

    func testSurfacedRequestsRemainScopedAcrossIdentitySwitches() async throws {
        let identityA = "pubky\(String(repeating: "a", count: 52))"
        let identityB = "pubky\(String(repeating: "b", count: 52))"
        let sdk = try PaymentRequestSdkMock(records: [paymentRequestRecord()])
        let store = PaymentRequestPresentationMemoryStore()
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: { _ in },
            service: PaykitPaymentRequestService(sdk: sdk, logWarning: { _ in }),
            presentationStore: store,
            acceptanceStore: PaymentRequestPresentationMemoryStore(),
            subscriptionStateStore: PaymentRequestSubscriptionStateMemoryStore(),
            isAvailable: { true },
            logWarning: { _ in }
        )

        manager.activate(identity: identityA)
        await sdk.setActiveIdentity(identityA)
        await manager.refresh()
        let requestForIdentityA = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.markPresentedIfPending(requestForIdentityA))

        manager.activate(identity: identityB)
        await sdk.setActiveIdentity(identityB)
        await manager.refresh()
        XCTAssertEqual(manager.requestsForPresentation().count, 1)
        let requestForIdentityB = try XCTUnwrap(manager.pendingRequests.first)
        XCTAssertTrue(manager.markPresentedIfPending(requestForIdentityB))

        manager.activate(identity: identityA)
        await sdk.setActiveIdentity(identityA)
        await manager.refresh()
        XCTAssertTrue(manager.requestsForPresentation().isEmpty)
    }

    func testReopenedRecoveryUsesDurableOriginalWithoutNewApproval() async throws {
        let identity = "pubky" + String(repeating: "z", count: 52)
        let onchainAddress = "bcrt1qoriginal"
        let endpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
        let record = try paymentRequestRecord(counterparty: "pubky" + String(repeating: "y", count: 52), state: .accepted, endpoints: [endpoint])
        let request = try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date()))
        let store = PaymentProofMemoryStore()
        let attemptsStore = MemoryAttemptStore()
        let attempts = OnchainSendAttemptService(store: attemptsStore)
        let sender = PreparedAttemptNodeMock()
        sender.amount = request.amount.atomic
        let service = PaykitPaymentProofService(
            sdk: PaymentProofSdkMock(identity: identity, records: [record]), store: store, attemptService: attempts, logInfo: { _ in },
            logWarning: { _ in }
        )
        try await service.prepare(request: request, paymentAppId: "bitkit", paymentEndpointIdentifier: endpoint, kind: .onchain)
        _ = try await attempts.send(
            using: sender, address: onchainAddress, amountSats: request.amount.atomic, satsPerVbyte: 2,
            utxosToSpend: nil, isMaxAmount: false, requestId: request.id, paymentIdentity: identity,
            beforeBroadcastAttempt: {
                try await service.markOnchainPaymentStarted(request, address: onchainAddress, paymentIdentity: identity)
            }
        )
        let attempt = try XCTUnwrap(attemptsStore.snapshot().first)
        let manager = PaykitPaymentRequestManager(service: PaykitPaymentRequestService(sdk: PaymentRequestSdkMock(records: [record])))
        manager.activate(identity: identity)
        XCTAssertFalse(manager.isApprovedForPayment(request))
        let beforeProofs = await store.snapshot()
        let authorized = try await manager.ensureOnchainRecoveryAllowed(attempt, proofService: service).request
        XCTAssertEqual(authorized.id, request.id)
        XCTAssertEqual(authorized.amount.atomic, attempt.amountSats)
        let afterProofs = await store.snapshot()
        XCTAssertEqual(afterProofs, beforeProofs)
        XCTAssertFalse(manager.isApprovedForPayment(request), "Recovery must not grant approval for a new payment")
        manager.activate(identity: "pubky" + String(repeating: "y", count: 52))
        do {
            _ = try await manager.ensureOnchainRecoveryAllowed(attempt, proofService: service)
            XCTFail("Foreign payer must not recover the original payment")
        } catch {}
        XCTAssertEqual(sender.broadcasts, 1)
        XCTAssertEqual(attemptsStore.snapshot().first, attempt)
    }

    // MARK: - Sending a payment again

    private let sendAgainPayer = "pubky" + String(repeating: "z", count: 52)
    private let sendAgainPayee = "pubky" + String(repeating: "y", count: 52)
    private let sendAgainTxids = [String(repeating: "a1", count: 32), String(repeating: "b2", count: 32)]
    private let sendAgainEndpoint = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue

    private func sendAgain(
        isClosed: Bool, orderId: String? = nil, requestId: PaykitPaymentRequest.ID? = nil, amountSats: UInt64 = 100_000
    ) -> OnchainSendAgain {
        let closed = OnchainSendAgain(
            closedTo: "bcrt1qoriginal", amountSats: amountSats, txids: sendAgainTxids, orderId: orderId, requestId: requestId, payer: sendAgainPayer,
            walletIndex: 0
        )
        guard !isClosed else { return closed }
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: closed.attempt.walletId, requestId: requestId, orderId: orderId, address: "bcrt1qoriginal", amountSats: amountSats,
            isMaxAmount: false, status: .unknown, txid: sendAgainTxids.last
        )
        attempt.recoveryContext = closed.attempt.recoveryContext
        return OnchainSendAgain(open: attempt)
    }

    /// Runs the checks for a request with this record, stored proofs and payee. Nil when they refuse.
    private func authorizeSendAgain(
        isClosed: Bool, record: PaymentRequestRecord?, stored: [PendingPaykitPaymentProof], active: String? = nil, isBlocked: Bool = false,
        failsStore: Bool = false, attempt: OnchainSendAttempt? = nil
    ) async throws -> PaykitPreciseInstant?? {
        let attempts = MemoryAttemptStore()
        try attempts.save([attempt].compactMap { $0 })
        let store = PaymentProofMemoryStore()
        await store.seed(stored)
        if failsStore {
            await store.failNextLoad()
        }
        let records = [record].compactMap { $0 }
        let proofs = PaykitPaymentProofService(
            sdk: PaymentProofSdkMock(identity: active ?? sendAgainPayer, records: records), store: store,
            attemptService: OnchainSendAttemptService(store: attempts), logInfo: { _ in }, logWarning: { _ in }
        )
        let sdk = PaymentRequestSdkMock(records: records)
        if isBlocked {
            await sdk.configureRecipients(peers: [linkedPeer(counterparty: sendAgainPayee, state: .blocked)], requestCapabilitiesByPublicKey: [:])
        }
        let manager = PaykitPaymentRequestManager(service: PaykitPaymentRequestService(sdk: sdk))
        manager.activate(identity: active ?? sendAgainPayer)
        let id = PaykitPaymentRequest.ID(paymentRequestId: "550e8400-e29b-41d4-a716-446655440000", counterparty: sendAgainPayee)
        let result: PaykitPreciseInstant??
        do {
            result = try await .some(sendAgain(isClosed: isClosed, requestId: id).authorize(requests: manager, proofs: proofs, exit: { _ in }))
        } catch {
            result = nil
        }
        if !failsStore {
            let after = await store.snapshot()
            XCTAssertEqual(after, stored, "the checks change no proof")
        }
        return result
    }

    private func sendAgainProof(_ txid: String?, proofData: String? = nil) -> PendingPaykitPaymentProof {
        PendingPaykitPaymentProof(
            identity: sendAgainPayer,
            requestId: PaykitPaymentRequest.ID(paymentRequestId: "550e8400-e29b-41d4-a716-446655440000", counterparty: sendAgainPayee),
            paymentAppId: "bitkit", paymentEndpointIdentifier: sendAgainEndpoint, kind: .onchain, paymentStarted: true, paymentIdentifier: txid,
            proofData: proofData, onchainAddress: "bcrt1qoriginal", onchainAmountSats: 100_000
        )
    }

    private func sendAgainRecord(
        state: PaymentRequestLifecycleState = .accepted, deadline: Date? = nil, delivered: [String] = []
    ) throws -> PaymentRequestRecord {
        try paymentRequestRecord(
            counterparty: sendAgainPayee, state: state,
            paymentDeadline: deadline.map { .at(timestamp: ISO8601DateFormatter().string(from: $0)) }, endpoints: [sendAgainEndpoint],
            paymentProofs: delivered.map {
                try PaymentProofRecord(
                    eventId: "750e8400-e29b-41d4-a716-446655440000", outboundMessageId: nil, outboundStatus: nil, streamItemId: 2,
                    paymentReference: PaymentReference(text: "invoice-123"), billingPeriod: nil, paymentAppId: "bitkit",
                    paymentEndpointIdentifier: sendAgainEndpoint, allowanceId: nil, conversionQuoteId: nil,
                    proof: PrivateJsonObject(text: "{\"data\":\"\($0)\",\"type\":\"\(PaykitPaymentProofKind.onchain.rawValue)\"}"),
                    recordedAt: "2027-01-15T08:01:00Z"
                )
            }
        )
    }

    func testTheRequestOfAPaymentIsFoundInAWaitingAndInADeliveredProof() async throws {
        let id = PaykitPaymentRequest.ID(paymentRequestId: "550e8400-e29b-41d4-a716-446655440000", counterparty: sendAgainPayee)
        func request(
            stored: [PendingPaykitPaymentProof] = [], delivered: [String] = [], hasProfile: Bool = true, failsStore: Bool = false
        ) async throws -> PaykitPaymentRequest.ID? {
            let store = PaymentProofMemoryStore()
            await store.seed(stored)
            if failsStore {
                await store.failNextLoad()
            }
            let proofs = try PaykitPaymentProofService(
                sdk: PaymentProofSdkMock(identity: hasProfile ? sendAgainPayer : "", records: [sendAgainRecord(delivered: delivered)]),
                store: store, attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()), logInfo: { _ in }, logWarning: { _ in }
            )
            guard let found = try await proofs.requestOfOnchainPayment(sendAgainTxids) else { return nil }
            XCTAssertTrue(PubkyPublicKeyFormat.matches(found.payer, sendAgainPayer))
            return found.id
        }
        let other = String(repeating: "c3", count: 32)

        var found = try await request(stored: [sendAgainProof(other), sendAgainProof(sendAgainTxids[0].uppercased())])
        XCTAssertEqual(found, id)
        found = try await request(delivered: [other, sendAgainTxids[1]])
        XCTAssertEqual(found, id)
        found = try await request(stored: [sendAgainProof(other)], delivered: [other])
        XCTAssertNil(found)
        found = try await request(delivered: [sendAgainTxids[1]], hasProfile: false)
        XCTAssertNil(found, "the records belong to a profile")
        do {
            _ = try await request(failsStore: true)
            XCTFail("a store that cannot be read says nothing about the payment")
        } catch {}
    }

    func testAnOrderAndAnExitThatNoLongerAsksRefuseToSendAPaymentAgain() async throws {
        let manager = PaykitPaymentRequestManager(service: PaykitPaymentRequestService(sdk: PaymentRequestSdkMock(records: [])))
        let proofs = PaykitPaymentProofService(
            sdk: PaymentProofSdkMock(identity: sendAgainPayer, records: []), store: PaymentProofMemoryStore(),
            attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()), logInfo: { _ in }, logWarning: { _ in }
        )
        for isClosed in [false, true] {
            let order = sendAgain(isClosed: isClosed, orderId: "order")
            XCTAssertThrowsError(try order.checkOrder()) { XCTAssertTrue($0 is OnchainSendAgain.TransferUnavailable) }
            do {
                _ = try await order.authorize(requests: manager, proofs: proofs, exit: { _ in XCTFail("the order is refused first") })
                XCTFail("paid an order again")
            } catch is OnchainSendAgain.TransferUnavailable {}

            // The check of an exit throws when the exit no longer asks and when it cannot be read
            var asked: OnchainSendAttempt?
            do {
                _ = try await sendAgain(isClosed: isClosed).authorize(requests: manager, proofs: proofs, exit: {
                    asked = $0
                    throw CancellationError()
                })
                XCTFail("paid an exit that no longer asks")
            } catch is CancellationError {}
            XCTAssertEqual(asked?.address, "bcrt1qoriginal")
            XCTAssertEqual(asked?.mayFundSparkExit, true)
            XCTAssertEqual(asked?.candidateTxids, Set(sendAgainTxids))

            let deadline = try await sendAgain(isClosed: isClosed).authorize(requests: manager, proofs: proofs, exit: { _ in })
            XCTAssertNil(deadline, "an ordinary payment passes")
        }
    }

    func testARetryIsCheckedBeforeTheApprovalAndAgainRightBeforeTheBroadcast() async {
        struct Refused: Error {}
        let attempt = sendAgain(isClosed: false).attempt
        let deadline = PaykitPreciseInstant(date: Date().addingTimeInterval(3600))
        // Runs a retry whose checks give these answers, one after the other, and returns what happened.
        func run(_ answers: [Result<PaykitPreciseInstant?, Error>]) async -> [String] {
            var steps: [String] = []
            var answers = answers
            do {
                try await OnchainSendAgain.retry(
                    attempt,
                    check: { payment, isApproved in
                        XCTAssertEqual(payment.attempt, attempt)
                        steps.append("check \(isApproved)")
                        return try answers.removeFirst().get()
                    },
                    authenticate: { steps.append("PIN") },
                    send: { given, authorize in
                        XCTAssertEqual(given, deadline)
                        steps.append("approval")
                        try await authorize(attempt)
                        steps.append("broadcast")
                    }
                )
            } catch {
                steps.append("refused")
            }
            return steps
        }
        let sent = await run([.success(deadline), .success(deadline)])
        XCTAssertEqual(sent, ["check false", "approval", "PIN", "check true", "broadcast"])
        let early = await run([.failure(Refused())])
        XCTAssertEqual(early, ["check false", "refused"], "nobody is asked for a retry that is refused")
        for late in [.failure(Refused()), .success(nil)] as [Result<PaykitPreciseInstant?, Error>] {
            let steps = await run([.success(deadline), late])
            XCTAssertEqual(steps, ["check false", "approval", "PIN", "check true", "refused"])
        }
    }

    func testTheCheckBeforeTheApprovalChangesNoProof() async throws {
        var proof = sendAgainProof(sendAgainTxids[0])
        proof.paymentStarted = false
        let record = try sendAgainRecord()
        let store = PaymentProofMemoryStore()
        await store.seed([proof])
        let proofs = PaykitPaymentProofService(
            sdk: PaymentProofSdkMock(identity: sendAgainPayer, records: [record]), store: store,
            attemptService: OnchainSendAttemptService(store: MemoryAttemptStore()), logInfo: { _ in }, logWarning: { _ in }
        )
        let manager = PaykitPaymentRequestManager(service: PaykitPaymentRequestService(sdk: PaymentRequestSdkMock(records: [record])))
        manager.activate(identity: sendAgainPayer)
        let payment = sendAgain(isClosed: false, requestId: proof.requestId)
        _ = try await payment.authorize(isApproved: false, requests: manager, proofs: proofs, exit: { _ in })
        let before = await store.snapshot()
        XCTAssertEqual(before, [proof])
        _ = try await payment.authorize(requests: manager, proofs: proofs, exit: { _ in })
        let after = await store.snapshot()
        XCTAssertEqual(after.map(\.paymentStarted), [true])
    }

    func testARequestThatIsGoneBlockedExpiredOrOfAnotherPayerRefusesToSendItsPaymentAgain() async throws {
        let proof = sendAgainProof(sendAgainTxids[0])
        let later = Date().addingTimeInterval(3600)
        for isClosed in [false, true] {
            let allowed = try await authorizeSendAgain(isClosed: isClosed, record: sendAgainRecord(deadline: later), stored: [proof])
            XCTAssertNotNil(allowed ?? nil, "closed: \(isClosed), with the request's deadline")

            let refused: [(String, PaykitPreciseInstant??)] = try await [
                ("gone", authorizeSendAgain(isClosed: isClosed, record: nil, stored: [proof])),
                ("canceled", authorizeSendAgain(isClosed: isClosed, record: sendAgainRecord(state: .canceled), stored: [proof])),
                ("rejected", authorizeSendAgain(isClosed: isClosed, record: sendAgainRecord(state: .rejected), stored: [proof])),
                ("another payer", authorizeSendAgain(isClosed: isClosed, record: sendAgainRecord(), stored: [proof], active: sendAgainPayee)),
                ("blocked", authorizeSendAgain(isClosed: isClosed, record: sendAgainRecord(), stored: [proof], isBlocked: true)),
                ("expired", authorizeSendAgain(
                    isClosed: isClosed, record: sendAgainRecord(deadline: Date().addingTimeInterval(-60)), stored: [proof]
                )),
                ("unreadable proofs", authorizeSendAgain(isClosed: isClosed, record: sendAgainRecord(), stored: [proof], failsStore: true)),
                ("no proof", authorizeSendAgain(isClosed: isClosed, record: sendAgainRecord(), stored: [])),
                ("a proof of another payment", authorizeSendAgain(
                    isClosed: isClosed, record: sendAgainRecord(), stored: [sendAgainProof(String(repeating: "c3", count: 32))]
                )),
            ]
            for (name, result) in refused {
                XCTAssertTrue(result == nil, "\(name), closed: \(isClosed)")
            }
        }
    }

    func testAClosedPaymentPassesWithAProofOfOneOfItsTransactionsWrittenOrDelivered() async throws {
        let (first, second, foreign) = (sendAgainTxids[0], sendAgainTxids[1], String(repeating: "c3", count: 32))
        let written = sendAgainProof(first, proofData: first.uppercased())
        var unstarted = sendAgainProof(nil)
        unstarted.paymentStarted = false
        var unstartedForAnother = sendAgainProof(foreign)
        unstartedForAnother.paymentStarted = false
        var signedElsewhere = unstarted
        signedElsewhere.hardwareSignedTransaction = "00"
        let cases: [(String, [PendingPaykitPaymentProof], [String], Bool)] = [
            ("written", [written], [], true),
            ("written and delivered", [written], [second], true),
            ("delivered", [], [first], true),
            ("delivered for another payment", [], [foreign], false),
            ("written for this one and delivered for another", [written], [foreign], false),
            ("delivered for both", [], [first, foreign], false),
            ("a proof that names nothing yet", [sendAgainProof(nil)], [], false),
            ("a proof that names nothing yet beside a delivered one", [sendAgainProof(nil)], [first], false),
            ("a proof that was only prepared beside a delivered one", [unstarted], [first], true),
            ("a proof that was only prepared beside a written one", [written, unstarted], [], true),
            ("only a proof that was prepared", [unstarted], [], false),
            ("a proof that names another payment and is not marked as started", [unstartedForAnother], [first], false),
            ("a proof that a hardware wallet signed", [signedElsewhere], [first], false),
        ]
        for (name, stored, delivered, passes) in cases {
            let record = try sendAgainRecord(state: delivered.isEmpty ? .accepted : .proofSubmitted, delivered: delivered)
            let closed = try await authorizeSendAgain(isClosed: true, record: record, stored: stored)
            XCTAssertEqual(closed != nil, passes, name)
            if !stored.contains(where: { $0.proofData == nil }) {
                let open = try await authorizeSendAgain(isClosed: false, record: record, stored: stored)
                XCTAssertTrue(open == nil, "\(name): an open attempt is refused as before")
            }
        }
    }

    /// The app ended after it noted an attempt and before it marked the proof as started.
    func testAClosedPaymentIsRefusedWhileAnotherAttemptPaysItsRequest() async throws {
        var unstarted = sendAgainProof(nil)
        unstarted.paymentStarted = false
        let record = try sendAgainRecord(state: .proofSubmitted, delivered: [sendAgainTxids[0]])
        for (txid, passes) in [(String(repeating: "c3", count: 32), false), (sendAgainTxids[1], true)] {
            var attempt = OnchainSendAttempt(
                id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: unstarted.requestId, orderId: nil,
                address: "bcrt1qoriginal", amountSats: 100_000, isMaxAmount: false, status: .unknown, txid: txid
            )
            attempt.recoveryContext = sendAgain(isClosed: false).attempt.recoveryContext
            let closed = try await authorizeSendAgain(isClosed: true, record: record, stored: [unstarted], attempt: attempt)
            XCTAssertEqual(closed != nil, passes, txid)
        }
    }

    private func paymentRequestManager(
        sdk: PaymentRequestSdkMock,
        scheduleAcceptedRequestDelivery: @escaping @MainActor (String) async -> Void = { _ in },
        paymentActivity: PaykitPaymentActivity? = nil,
        clock: PaymentRequestTestClock = PaymentRequestTestClock(Date()),
        subscriptionClock: PaymentRequestTestClock? = nil,
        subscriptionStateStore: PaymentRequestSubscriptionStateMemoryStore = PaymentRequestSubscriptionStateMemoryStore(),
        subscriptionNotificationScheduler: PaykitSubscriptionNotificationScheduler = PaykitSubscriptionNotificationScheduler(),
        isPrivatePaymentPublishingEnabled: Bool = true,
        completedPaymentProofKinds: [PaykitPaymentRequest.ID: PaykitPaymentProofKind] = [:],
        inFlightPaymentRequestIds: Set<PaykitPaymentRequest.ID> = [],
        retainedHardwareRetries: [PaykitPaymentRequest.ID: PendingPaykitPaymentProof] = [:],
        protectedRequestIdsForSubscriptionCancellation: Set<PaykitPaymentRequest.ID> = [],
        presentationStore: PaymentRequestPresentationMemoryStore = PaymentRequestPresentationMemoryStore(),
        acceptanceStore: PaymentRequestPresentationMemoryStore? = nil,
        acceptedRecords: [PaymentRequestRecord] = [],
        canReceiveLightning: Bool = true
    ) -> PaykitPaymentRequestManager {
        let now: @Sendable () -> Date = { clock.now() }
        let acceptanceStore = acceptanceStore ?? PaymentRequestPresentationMemoryStore(ids: Set(acceptedRecords.map {
            PaykitPaymentRequest.ID(paymentRequestId: $0.paymentRequestId, counterparty: $0.counterparty)
        }))
        let subscriptionNow: (@Sendable () -> Date)? = subscriptionClock.map { subscriptionClock in { @Sendable in subscriptionClock.now() } }
        let manager = PaykitPaymentRequestManager(
            scheduleAcceptedRequestDelivery: scheduleAcceptedRequestDelivery,
            paymentActivity: paymentActivity ?? PaykitPaymentActivity(),
            service: PaykitPaymentRequestService(
                sdk: sdk,
                now: now,
                subscriptionNow: subscriptionNow,
                isPrivatePaymentPublishingEnabled: { isPrivatePaymentPublishingEnabled },
                canReceiveLightning: { canReceiveLightning },
                marketRate: { PaykitExchangeRate(price: "100000", timestamp: now()) },
                logWarning: { _ in }
            ),
            presentationStore: presentationStore,
            acceptanceStore: acceptanceStore,
            subscriptionStateStore: subscriptionStateStore,
            subscriptionNotificationScheduler: subscriptionNotificationScheduler,
            completedPaymentProofKinds: { _ in completedPaymentProofKinds },
            inFlightPaymentRequestIds: { _ in inFlightPaymentRequestIds },
            retainedHardwarePaymentsForRetry: { _ in retainedHardwareRetries },
            protectedRequestIdsForSubscriptionCancellation: { _, _ in protectedRequestIdsForSubscriptionCancellation },
            now: now,
            subscriptionNow: subscriptionNow,
            retryNow: { clock.retryNow() },
            isAvailable: { true },
            logWarning: { _ in }
        )
        manager.activate(identity: "pubky\(String(repeating: "z", count: 52))")
        return manager
    }

    func testProposalDefaultsToAvailableMethodsAndHonorsRestrictions() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(UsdtPreference.enabled.rawValue, forKey: UsdtPreference.key)
        UserDefaults.standard.set(true, forKey: PublicPaykitService.usdtPaymentOptionEnabledKey)
        UserDefaults.standard.set(true, forKey: PublicPaykitService.lightningPaymentOptionEnabledKey)
        UserDefaults.standard.set(true, forKey: PublicPaykitService.onchainPaymentOptionEnabledKey)
        let publicKey = "pubky\(String(repeating: "y", count: 52))"
        let onchain = PublicPaykitService.MethodId.onchainMethodId(network: Bitkit.Env.network, scriptType: .p2wpkh).rawValue
        let lightning = PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
        let expiresAt = Date(timeIntervalSince1970: 1_900_000_000)
        for (canReceiveLightning, restriction) in [(false, nil), (true, nil), (true, [onchain])] as [(Bool, [String]?)] {
            let sdk = PaymentRequestSdkMock(records: [])
            await sdk.configureRecipients(
                peers: [linkedPeer(counterparty: publicKey, state: .linked)],
                requestCapabilitiesByPublicKey: [publicKey: true]
            )
            try await sdk.setProposalResult(paymentRequestRecord(role: .payee, expiresAt: timestamp(expiresAt)))
            let manager = paymentRequestManager(sdk: sdk, canReceiveLightning: canReceiveLightning)
            await manager.refreshEligibleTargets(savedPublicKeys: [publicKey])
            _ = try await manager.propose(
                PaykitPaymentRequestDraft(amount: PaykitAmount(asset: .usd, atomic: 5),
                                          acceptedPaymentEndpointIdentifiers: restriction, note: "", expiresAt: expiresAt),
                to: XCTUnwrap(manager.eligibleTargets.first)
            )
            let snapshot = await sdk.snapshot()
            let accepted = try XCTUnwrap(snapshot.proposedRequests.first?.endpointIdentifiers)
            if let restriction {
                XCTAssertEqual(accepted, restriction)
            } else {
                XCTAssertTrue(accepted.contains(onchain))
                XCTAssertEqual(accepted.contains(lightning), canReceiveLightning)
                XCTAssertEqual(accepted.contains(PublicPaykitService.MethodId.usdtArbitrum.rawValue), Env.isUsdtEnabled)
            }
        }
    }

    func testUsdtReferenceAgreesForBothParticipantsAndBindsTheRequest() throws {
        let payer = "pubky1rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let payee = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let endpoint = PublicPaykitService.MethodId.usdtArbitrum.rawValue
        let incomingRecord = try paymentRequestRecord(
            id: "550e8400-e29b-41d4-a716-446655440000",
            counterparty: payee,
            amount: "0.05",
            asset: "usd",
            endpoints: [endpoint]
        )
        let outgoingRecord = try paymentRequestRecord(
            id: "550e8400-e29b-41d4-a716-446655440000",
            counterparty: payer,
            role: .payee,
            amount: "0.05",
            asset: "usd",
            endpoints: [endpoint]
        )
        let incoming = try XCTUnwrap(PaykitPaymentRequest(historyRecord: incomingRecord, now: Date()))
        let outgoing = try XCTUnwrap(PaykitPaymentRequest(historyRecord: outgoingRecord, now: Date()))
        let reference = try PaykitUsdtPaymentService.binding(request: incoming, identity: payer, paymentAppId: "bitkit", quoteId: nil, period: nil)
        XCTAssertEqual(
            reference,
            try PaykitUsdtPaymentService.binding(request: outgoing, identity: payee, paymentAppId: "bitkit", quoteId: nil, period: nil)
        )
        XCTAssertTrue(reference.paymentReference == "invoice-123")
        let period = BillingPeriod(startsAt: "2027-01-01T08:00:00.000Z", endsAt: "2027-02-01T08:00:00.000Z")
        let recurring = try PaykitUsdtPaymentService.binding(
            request: outgoing,
            identity: payee,
            paymentAppId: "bitkit",
            quoteId: "quote",
            period: period
        )
        XCTAssertEqual(recurring.periodStartsAt, period.startsAt)
        XCTAssertEqual(recurring.periodEndsAt, period.endsAt)
        XCTAssertEqual(recurring.conversionQuoteId, "quote")
        var changed = incomingRecord
        changed.paymentRequestId = UUID().uuidString
        XCTAssertNotEqual(reference, try PaykitUsdtPaymentService.binding(
            request: XCTUnwrap(PaykitPaymentRequest(historyRecord: changed, now: Date())), identity: payer, paymentAppId: "bitkit", quoteId: nil,
            period: nil
        ))
    }

    func testPaymentApprovalRequiresTheApprovedAmountAndUnexpiredTerms() throws {
        var record = try paymentRequestRecord(amount: "5", asset: "usd", paymentDeadline: .at(timestamp: "2027-01-15T08:10:00Z"))
        record.terms?.conversion = .fixed(rates: [
            ConversionRate(asset: "btc", value: "0.00002"),
            ConversionRate(asset: "btc-lightning", value: "0.00001"),
            ConversionRate(asset: "usdt", value: "1"),
        ])
        let now = try XCTUnwrap(PaykitPaymentRequest.parseDate("2027-01-15T08:00:00Z"))
        let request = try XCTUnwrap(PaykitPaymentRequest(historyRecord: record, now: now))
        let approved = try request.payment(using: .bitcoinLightningBolt11, at: now)
        XCTAssertTrue(request.acceptsPaymentAmount(5000, method: .bitcoinLightningBolt11, paymentTerms: approved, at: now))
        XCTAssertFalse(request.acceptsPaymentAmount(5001, method: .bitcoinLightningBolt11, paymentTerms: approved, at: now))
        XCTAssertFalse(request.acceptsPaymentAmount(5000, method: .bitcoinLightningBolt11, paymentTerms: approved, at: now.addingTimeInterval(601)))
        let onchain = try request.payment(using: .bitcoinOnchainP2wpkh, at: now)
        XCTAssertEqual(onchain.amount.atomic, 10000)
        XCTAssertFalse(request.acceptsPaymentAmount(10000, method: .bitcoinOnchainP2wpkh, paymentTerms: approved, at: now))
        XCTAssertTrue(request.acceptsPaymentAmount(10000, method: .bitcoinOnchainP2wpkh, paymentTerms: onchain, at: now))
        let usdt = try request.payment(using: .usdtArbitrum, at: now)
        XCTAssertTrue(request.acceptsPayment(usdt.amount, method: .usdtArbitrum, paymentTerms: usdt, at: now))
        XCTAssertFalse(request.acceptsPayment(usdt.amount, method: .usdtArbitrum, paymentTerms: nil, at: now))
        XCTAssertFalse(request.acceptsPayment(usdt.amount, method: .usdtArbitrum, paymentTerms: usdt, at: now.addingTimeInterval(601)))
        XCTAssertFalse(request.acceptsPayment(
            PaykitAmount(asset: .usdt, atomic: usdt.amount.atomic + 1),
            method: .usdtArbitrum,
            paymentTerms: usdt,
            at: now
        ))
        record.terms?.conversion = .fixed(rates: [ConversionRate(asset: "btc", value: "0.00002")])
        let changed = try XCTUnwrap(PaykitPaymentRequest(historyRecord: record, now: now))
        XCTAssertFalse(changed.acceptsPaymentAmount(10000, method: .bitcoinLightningBolt11, paymentTerms: approved, at: now))
    }

    func testReceivedUsdtProofsRequireSatisfiedReceiptsForPaidThroughAndStatus() throws {
        let period = BillingPeriod(startsAt: "2027-01-01T08:00:00Z", endsAt: "2027-02-01T08:00:00Z")
        let proof = try paymentProofRecord(endpoint: PublicPaykitService.MethodId.usdtArbitrum.rawValue, kind: .usdt, billingPeriod: period)
        let record = try paymentRequestRecord(state: .canceled, role: .payee, amount: "5", asset: "usd",
                                              recurrence: PaymentRequestRecurrence(every: 1, unit: "month", startsAt: period.startsAt,
                                                                                   anchor: period.startsAt, endsAt: nil),
                                              endpoints: [PublicPaykitService.MethodId.usdtArbitrum.rawValue],
                                              paymentProofs: [proof])
        let subscription = try XCTUnwrap(PaykitSubscription(record: record))
        let request = try XCTUnwrap(subscription.receivedPaymentRequests().first)
        XCTAssertEqual(subscription.payments.count, 1)
        XCTAssertTrue(subscription.paidPeriods.isEmpty)
        XCTAssertNil(subscription.canceledPaidThrough)
        XCTAssertEqual(PaymentRequestDisplay.status(for: request, isActionable: false, receipt: nil), t("wallet__payment_request_status_pending"))
        let satisfied = try subscription.withVerifiedUsdtPayments([request.id: [XCTUnwrap(request.paymentProofEventId)]])
        XCTAssertEqual(satisfied.paidPeriods, try [XCTUnwrap(PaykitBillingPeriod(sdkPeriod: period))])
        XCTAssertEqual(satisfied.canceledPaidThrough, PaykitPaymentRequest.parseDate(period.endsAt))
        XCTAssertTrue(satisfied.withVerifiedUsdtPayments([:]).paidPeriods.isEmpty)
        XCTAssertTrue(subscription.withVerifiedUsdtPayments([request.id: ["superseded-proof"]]).paidPeriods.isEmpty)
        let otherRequestId = PaykitPaymentRequest.ID(paymentRequestId: "other-request", counterparty: request.counterparty)
        XCTAssertTrue(subscription.withVerifiedUsdtPayments([otherRequestId: [proof.eventId]]).paidPeriods.isEmpty)
        let priorReceipt = PaykitUsdtPaymentService.Receipt(wallet: "wallet", identity: "identity", requestId: request.id,
                                                            paymentId: "payment", proofEventId: "superseded-proof", verified: true,
                                                            transferId: "transfer", amount: PaykitAmount(asset: .usdt, atomic: 5_000_000),
                                                            receivedAt: Date(), underpaid: false, afterExpiry: false)
        XCTAssertEqual(PaymentRequestDisplay.status(for: request, isActionable: false, receipt: priorReceipt),
                       t("wallet__payment_request_status_pending"))
    }

    func testUsdtEndpointRequiresThePinnedNetworkTokenAndDirectAddress() throws {
        let address = "0x1111111111111111111111111111111111111111"
        let endpoint = try PaykitUsdt.endpoint(address: address)
        XCTAssertEqual(PaykitUsdt.address(from: endpoint.rawPayload), address)
        let invalidPayloads = [
            endpoint.rawPayload.replacingOccurrences(of: "42161", with: "1"),
            endpoint.rawPayload.replacingOccurrences(of: PaykitUsdt.token, with: address),
            endpoint.rawPayload.replacingOccurrences(of: "\"42161\"", with: "42161"),
            endpoint.rawPayload.replacingOccurrences(of: address, with: "0x" + String(repeating: "0", count: 40)),
            endpoint.rawPayload.replacingOccurrences(of: address, with: PaykitUsdt.paymentURI(address: address)),
        ]
        for invalid in invalidPayloads {
            XCTAssertNil(PaykitUsdt.address(from: invalid))
        }
    }

    private func weeklySubscription(
        id: String = "550e8400-e29b-41d4-a716-446655440000",
        unit: String = "week",
        endsAt: String? = nil
    ) throws -> PaykitSubscription {
        let recurrence = PaymentRequestRecurrence(
            every: 1,
            unit: unit,
            startsAt: "2027-01-01T08:00:00Z",
            anchor: "2027-01-01T08:00:00Z",
            endsAt: endsAt
        )
        return try XCTUnwrap(PaykitSubscription(record: paymentRequestRecord(
            id: id,
            state: .activeRecurring,
            recurrence: recurrence
        )))
    }

    func testUsdtProofFailureDoesNotBlockLaterProofsOrReceiptVerification() async throws {
        defer { try? Keychain.delete(key: .paykitUsdtPayments) }
        let identity = "pubky1rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let contact = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let endpoint = PublicPaykitService.MethodId.usdtArbitrum.rawValue
        let proof = UsdtPaymentProof(chainId: "42161", transactionHash: "transaction", receiptLogIndex: "0", signature: "signature")
        let attempts = try (0 ... 1).map { index in
            let record = try paymentRequestRecord(id: "550e8400-e29b-41d4-a716-44665544000\(index)", counterparty: contact,
                                                  amount: "0.05", asset: "usdt", endpoints: [endpoint])
            let request = try XCTUnwrap(PaykitPaymentRequest(historyRecord: record, now: Date()))
            let binding = try PaykitUsdtPaymentService.binding(request: request, identity: identity, paymentAppId: "bitkit",
                                                               quoteId: nil, period: nil)
            return PaykitUsdtPaymentService.Attempt(quoteId: "quote-\(index)", wallet: "wallet", identity: identity,
                                                    contact: contact, requestId: request.id, binding: binding, billingPeriod: nil)
        }
        let receivedProof = try PaymentProofRecord(
            eventId: "750e8400-e29b-41d4-a716-446655440000", outboundMessageId: nil, outboundStatus: nil, streamItemId: 2,
            paymentReference: PaymentReference(text: "invoice-123"), billingPeriod: nil, paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint, allowanceId: nil, conversionQuoteId: nil,
            proof: PrivateJsonObject(text: String(decoding: JSONEncoder().encode(PaykitUsdtPaymentService.Proof(proof)), as: UTF8.self)),
            recordedAt: "2027-01-15T08:01:00Z"
        )
        let received = try paymentRequestRecord(id: "550e8400-e29b-41d4-a716-446655440002", counterparty: contact,
                                                state: .proofSubmitted, role: .payee, amount: "0.05", asset: "usdt",
                                                endpoints: [endpoint], paymentProofs: [receivedProof])
        for generationFails in [true, false] {
            try Keychain.delete(key: .paykitUsdtPayments)
            let service = PaykitUsdtPaymentService()
            try service.restoreBackup(PaykitUsdtStateBackup(attempts: attempts.map(PaykitUsdtStateBackup.Attempt.init), receipts: []))
            var verified = 0
            var backupChanges = 0
            let observation = PaykitUsdtPaymentService.walletBackupDataChangedPublisher.sink { backupChanges += 1 }
            defer { observation.cancel() }
            for iteration in 0 ... 1 {
                backupChanges = 0
                await service.reconcile(
                    context: { ("wallet", identity) },
                    storedTransfer: { id in self.usdtTransfer(id, status: .confirmed) },
                    paymentProof: { id, _ in
                        if generationFails, id == "quote-0" {
                            throw UsdtError.InvalidCredentials
                        }
                        return proof
                    },
                    submitProof: { $0.paymentIdentifier != "quote-0" },
                    paymentRequests: { [received] },
                    verifyPayment: { _, _ in
                        verified += 1
                        return UsdtVerifiedPayment(paymentId: "42161:transaction:0", transferId: "transaction:0", sender: contact,
                                                   recipient: "wallet", amount: 50000, timestamp: 1_800_000_000)
                    }
                )
                XCTAssertFalse(try XCTUnwrap(service.attempts.first { $0.quoteId == "quote-0" }).proofQueued)
                XCTAssertTrue(try XCTUnwrap(service.attempts.first { $0.quoteId == "quote-1" }).proofQueued)
                XCTAssertEqual(service.receipts.count, 1)
                XCTAssertTrue(try XCTUnwrap(service.receipts.first).satisfied)
                if iteration == 1 {
                    XCTAssertEqual(backupChanges, 0)
                }
            }
            XCTAssertEqual(verified, 2)
        }
    }

    func testUsdtTransferMadeBeforeTheRequestWasRecordedDoesNotPayIt() async throws {
        defer { try? Keychain.delete(key: .paykitUsdtPayments) }
        let identity = "pubky1rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let contact = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let endpoint = PublicPaykitService.MethodId.usdtArbitrum.rawValue
        let proof = UsdtPaymentProof(chainId: "42161", transactionHash: "transaction", receiptLogIndex: "0", signature: "signature")
        let receivedProof = try PaymentProofRecord(
            eventId: "750e8400-e29b-41d4-a716-446655440000", outboundMessageId: nil, outboundStatus: nil, streamItemId: 2,
            paymentReference: PaymentReference(text: "invoice-123"), billingPeriod: nil, paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint, allowanceId: nil, conversionQuoteId: nil,
            proof: PrivateJsonObject(text: String(decoding: JSONEncoder().encode(PaykitUsdtPaymentService.Proof(proof)), as: UTF8.self)),
            recordedAt: "2027-01-15T08:01:00Z"
        )
        let transferredAt = Date(timeIntervalSince1970: 1_800_000_000)
        let tolerance = PaykitUsdtPaymentService.transferTimeTolerance
        // The SDK writes RFC 3339 with an offset and up to nine fraction digits.
        func sdkTimestamp(_ date: Date) -> String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.string(from: date).replacingOccurrences(of: "Z", with: ".123456789+00:00")
        }
        let cases: [(proposalRecordedAt: String?, isBeforeRequest: Bool)] = [
            (timestamp(transferredAt.addingTimeInterval(tolerance + 60)), true),
            (sdkTimestamp(transferredAt.addingTimeInterval(tolerance + 60)), true),
            (timestamp(transferredAt.addingTimeInterval(tolerance - 60)), false),
            (sdkTimestamp(transferredAt.addingTimeInterval(tolerance - 60)), false),
            (timestamp(transferredAt.addingTimeInterval(-60)), false),
            (nil, false),
            ("not a time", false),
        ]
        for testCase in cases {
            try Keychain.delete(key: .paykitUsdtPayments)
            var received = try paymentRequestRecord(id: "550e8400-e29b-41d4-a716-446655440002", counterparty: contact,
                                                    state: .proofSubmitted, role: .payee, amount: "0.05", asset: "usdt",
                                                    endpoints: [endpoint], paymentProofs: [receivedProof])
            received.proposalRecordedAt = testCase.proposalRecordedAt
            let service = PaykitUsdtPaymentService()
            await service.reconcile(
                context: { ("wallet", identity) },
                storedTransfer: { id in self.usdtTransfer(id, status: .confirmed) },
                paymentProof: { _, _ in nil },
                submitProof: { _ in false },
                paymentRequests: { [received] },
                verifyPayment: { _, _ in
                    UsdtVerifiedPayment(paymentId: "42161:transaction:0", transferId: "transaction:0", sender: contact,
                                        recipient: "wallet", amount: 50000, timestamp: UInt64(transferredAt.timeIntervalSince1970))
                }
            )

            let receipt = try XCTUnwrap(service.receipts.first, "\(testCase)")
            XCTAssertEqual(receipt.beforeRequest, testCase.isBeforeRequest, "\(testCase)")
            XCTAssertEqual(receipt.satisfied, !testCase.isBeforeRequest, "\(testCase)")
            XCTAssertEqual(try service.satisfiedProofs(identity: identity).isEmpty, testCase.isBeforeRequest, "\(testCase)")
            let request = try XCTUnwrap(PaykitPaymentRequest(historyRecord: received, now: transferredAt))
            let status = PaymentRequestDisplay.status(for: request, isActionable: false, receipt: receipt)
            XCTAssertEqual(
                status.hasPrefix(t(testCase.isBeforeRequest ? "wallet__payment_request_before_request" : "wallet__payment_request_payment_verified")),
                true,
                "\(testCase): \(status)"
            )
            if testCase.isBeforeRequest {
                let alsoLate = PaykitUsdtPaymentService.Receipt(
                    wallet: receipt.wallet, identity: receipt.identity, requestId: receipt.requestId, paymentId: receipt.paymentId,
                    proofEventId: receipt.proofEventId, verified: true, transferId: receipt.transferId, amount: receipt.amount,
                    receivedAt: receipt.receivedAt, underpaid: true, afterExpiry: true, beforeRequest: true
                )
                XCTAssertTrue(PaymentRequestDisplay.status(for: request, isActionable: false, receipt: alsoLate)
                    .hasPrefix(t("wallet__payment_request_before_request")))
            }
        }
    }

    func testUsdtProofCancellationStopsLaterAttemptsAndReceiptVerification() async throws {
        defer { try? Keychain.delete(key: .paykitUsdtPayments) }
        let identity = "pubky1rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let contact = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let record = try paymentRequestRecord(counterparty: contact, amount: "0.05", asset: "usdt",
                                              endpoints: [PublicPaykitService.MethodId.usdtArbitrum.rawValue])
        let request = try XCTUnwrap(PaykitPaymentRequest(historyRecord: record, now: Date()))
        let binding = try PaykitUsdtPaymentService.binding(request: request, identity: identity, paymentAppId: "bitkit", quoteId: nil, period: nil)
        let attempt = PaykitUsdtPaymentService.Attempt(quoteId: "quote", wallet: "wallet", identity: identity, contact: contact,
                                                       requestId: request.id, binding: binding, billingPeriod: nil)
        let service = PaykitUsdtPaymentService()
        try service.restoreBackup(PaykitUsdtStateBackup(attempts: [.init(attempt)], receipts: []))
        var submitted = false
        var loadedReceipts = false
        await service.reconcile(
            context: { ("wallet", identity) }, storedTransfer: { id in self.usdtTransfer(id, status: .confirmed) },
            paymentProof: { _, _ in throw CancellationError() },
            submitProof: { _ in submitted = true; return true },
            paymentRequests: { loadedReceipts = true; return [] }, verifyPayment: { _, _ in nil }
        )
        XCTAssertFalse(submitted)
        XCTAssertFalse(loadedReceipts)
        XCTAssertFalse(try XCTUnwrap(service.attempts.first).proofQueued)
        XCTAssertTrue(service.hasBinding(for: request.id))
    }

    private func usdtTransfer(_ id: String, status: UsdtTransferStatus) -> UsdtTransfer {
        UsdtTransfer(sender: nil, id: id, txHash: nil, userOperationHash: nil, bridgeGuid: nil, orchestra: nil,
                     recipient: "recipient", destination: .arbitrum, amount: 50000, receivedAmount: 50000,
                     fee: nil, isIncoming: false, status: status, timestamp: 1)
    }

    private func paymentRequestRecord(
        id: String = "550e8400-e29b-41d4-a716-446655440000",
        counterparty: String = "pubkypayee",
        state: PaymentRequestLifecycleState = .proposed,
        role: PaymentRequestLocalRole? = .payer,
        amount: String = "0.001",
        asset: String = "btc",
        conversion: PaymentConversion? = nil,
        expiresAt: String? = nil,
        paymentDeadline: PaymentDeadline? = nil,
        recurrence: PaymentRequestRecurrence? = nil,
        endpoints: [String] = [PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue],
        paymentEndpoints: [String: String]? = nil,
        metadata: String = "{}",
        lastEventAt: String = "2027-01-15T08:00:00Z",
        proposalOutboundMessageId: UInt64? = nil,
        proposalOutboundStatus: OutboundPrivateMessageStatus? = nil,
        acceptedEventId: String? = nil,
        rejectedEventId: String? = nil,
        canceledEventId: String? = nil,
        paymentProofs: [PaymentProofRecord] = [],
        proposalAppId: String = "bitkit"
    ) throws -> PaymentRequestRecord {
        try PaymentRequestRecord(
            counterparty: counterparty,
            paymentRequestId: id,
            localRole: role,
            state: state,
            proposalStreamItemId: 1,
            proposalOutboundMessageId: proposalOutboundMessageId,
            proposalOutboundStatus: proposalOutboundStatus,
            proposalEventId: "650e8400-e29b-41d4-a716-446655440000",
            proposalAppId: proposalAppId,
            proposalRecordedAt: nil,
            payerAppId: nil,
            executionClaimAppId: nil,
            terms: PaymentRequestTerms(
                amount: PaymentRequestAmount(value: amount, asset: asset),
                paymentReference: PaymentReference(text: "invoice-123"),
                proposalExpiresAt: expiresAt,
                recurrence: recurrence,
                acceptedPaymentEndpointIdentifiers: endpoints,
                paymentEndpoints: paymentEndpoints,
                requiredAppId: "bitkit",
                conversion: conversion,
                paymentDeadline: paymentDeadline,
                metadata: PrivateJsonObject(text: metadata)
            ),
            acceptedEventId: acceptedEventId,
            acceptedOutboundStatus: nil,
            acceptanceRecordedAt: nil,
            rejectedEventId: rejectedEventId,
            rejectedOutboundStatus: nil,
            canceledEventId: canceledEventId,
            canceledOutboundStatus: nil,
            conversionQuotes: [],
            paymentProofs: paymentProofs,
            lastStreamItemId: 1,
            lastOutboundMessageId: nil,
            lastOutboundStatus: nil,
            lastEventAt: lastEventAt,
            invalidReason: nil
        )
    }

    private func paymentProofRecord(
        endpoint: String,
        kind: PaykitPaymentProofKind,
        billingPeriod: BillingPeriod? = nil
    ) throws -> PaymentProofRecord {
        try PaymentProofRecord(
            eventId: "750e8400-e29b-41d4-a716-446655440000",
            outboundMessageId: nil,
            outboundStatus: nil,
            streamItemId: 2,
            paymentReference: PaymentReference(text: "invoice-123"),
            billingPeriod: billingPeriod,
            paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint,
            allowanceId: nil,
            conversionQuoteId: nil,
            proof: PrivateJsonObject(text: "{\"data\":\"proof\",\"type\":\"\(kind.rawValue)\"}"),
            recordedAt: "2027-01-15T08:01:00Z"
        )
    }

    private func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func linkedPeer(counterparty: String, state: LinkedPeerState) -> LinkedPeerRecord {
        LinkedPeerRecord(
            counterparty: counterparty,
            state: state,
            lastSyncAt: nil,
            lastPrivateReceiveAt: nil,
            failureCount: 0,
            localRecoveryAttemptId: nil,
            localRecoveryMarkerCreatedAt: nil,
            localRecoveryMarkerLastError: nil,
            remoteRecoveryAttemptId: nil,
            remoteRecoveryMarkerObservedAt: nil
        )
    }
}

private final class PaymentRequestPresentationMemoryStore: PaykitPaymentRequestIdStoring {
    private var states: [String: Set<PaykitPaymentRequest.ID>] = [:]
    var shouldFailSave = false
    var shouldFailLoad = false

    init(ids: Set<PaykitPaymentRequest.ID> = []) {
        states["pubky\(String(repeating: "z", count: 52))"] = ids
    }

    func load(identity: String) throws -> Set<PaykitPaymentRequest.ID> {
        if shouldFailLoad {
            throw PaymentRequestSdkMockError.process
        }
        return states[identity] ?? []
    }

    func save(_ ids: Set<PaykitPaymentRequest.ID>, identity: String) throws {
        if shouldFailSave {
            throw PaymentRequestSdkMockError.process
        }
        states[identity] = ids
    }
}

private final class PaymentRequestLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var messages: [String] {
        lock.withLock { storage }
    }

    func append(_ message: String) {
        lock.withLock { storage.append(message) }
    }
}

private final class PaymentRequestSubscriptionStateMemoryStore: PaykitSubscriptionStateStoring {
    private var states: [String: PaykitSubscriptionState] = [:]
    var shouldFailLoad = false
    var shouldFailSave = false
    private(set) var saveCallCount = 0

    func load(identity: String) throws -> PaykitSubscriptionState {
        if shouldFailLoad {
            throw PaymentRequestSdkMockError.preparation
        }
        return states[identity] ?? PaykitSubscriptionState()
    }

    func save(_ subscriptionState: PaykitSubscriptionState, identity: String) throws {
        if shouldFailSave {
            throw PaymentRequestSdkMockError.preparation
        }
        saveCallCount += 1
        states[identity] = subscriptionState
    }
}

private actor PaymentRequestSdkMock: PaykitPaymentRequestSdkHandling, PaykitPaymentProofSdkHandling {
    private(set) var operationPriorities: [String: [PaykitSdkOperationLock.Priority]] = [:]
    private var activeIdentity = "pubky\(String(repeating: "z", count: 52))"
    private var records: [PaymentRequestRecord]
    private var incomingRecords: [PaymentRequestRecord] = []
    private var paymentRequestListCallCount = 0
    private var paymentRequestListError: Error?
    private var isBackgroundObservationDeferred = false
    private var peerRecords: [LinkedPeerRecord] = []
    private var requestCapabilitiesByPublicKey: [String: Bool] = [:]
    private var liveSessionAvailable = true
    private var linkedPeersError: PaymentRequestSdkMockError?
    private var isLinkedPeersBlocked = false
    private var linkedPeersCallCount = 0
    private(set) var capabilityLookupPublicKeys: [String] = []
    private(set) var activeCapabilityLookups = 0
    private(set) var maxConcurrentCapabilityLookups = 0
    private var capabilityLookupGate: (@Sendable (String) async -> Void)?
    private var failingCapabilityKeys: Set<String> = []
    private var capabilityLookupPriorities: [PaykitPublicReadPriority] = []
    private var proposalResult: PaymentRequestRecord?
    private var proposalError: Error?
    private var uploadCount = 0
    private var shouldPauseNextUpload = false
    private var isUploadPaused = false
    private var uploadContinuation: CheckedContinuation<Void, Never>?
    private var processCallCount = 0
    private var processedCounterparties: [String] = []
    private var receiveCallCount = 0
    private var processFailuresRemaining = 0
    private var processFailure: Error = PaymentRequestSdkMockError.process
    private var processCancellationsRemaining = 0
    private var processReports: [OutboundPrivateCounterpartySendReport] = []
    private var shouldPauseNextProcess = false
    private var pausedProcessCounterparty: String?
    private var isProcessPaused = false
    private var processContinuation: CheckedContinuation<Void, Never>?
    private var receiveError: PaymentRequestSdkMockError?
    private var receiveReports: [PrivateStreamCounterpartyIntakeReport] = []
    private var acceptedRequests: [PaymentRequestInvocation] = []
    private var executionClaimCallCount = 0
    private var rejectedRequests: [PaymentRequestInvocation] = []
    private var acceptFailuresAfterRemoval = 0
    private var acceptanceResponseError: Error?
    private var acceptanceCommittedRecord: PaymentRequestRecord?

    private var rejectFailuresAfterRemoval = 0
    private var proposedRequests: [ProposedPaymentRequestInvocation] = []
    private var shouldPauseNextPaymentRequestList = false
    private var isPaymentRequestListPaused = false
    private var paymentRequestListContinuation: CheckedContinuation<Void, Never>?
    private var shouldPauseNextAccept = false
    private var isAcceptPaused = false
    private var acceptContinuation: CheckedContinuation<Void, Never>?
    private var shouldPauseNextProposal = false
    private var isProposalPaused = false
    private var proposalContinuation: CheckedContinuation<Void, Never>?
    private var shouldPauseNextLinkedPeers = false
    private var isLinkedPeersPaused = false
    private var linkedPeersContinuation: CheckedContinuation<Void, Never>?

    init(records: [PaymentRequestRecord]) {
        self.records = records
    }

    func processPendingPrivateMessages() async throws -> [OutboundPrivateCounterpartySendReport] {
        try await processPendingPrivateMessages(priority: .ordered)
    }

    func processPendingPrivateMessages(priority: PaykitSdkOperationLock.Priority) async throws -> [OutboundPrivateCounterpartySendReport] {
        operationPriorities["pending", default: []].append(priority)
        processCallCount += 1
        try await processMessages()
        return processReports
    }

    func processOutboundPrivateMessages(
        counterparty: String, priority: PaykitSdkOperationLock.Priority, expectedIdentity: String?
    ) async throws -> OutboundPrivateSendReport {
        try await processOutboundPrivateMessages(counterparty: counterparty, priority: priority)
    }

    func processOutboundPrivateMessages(counterparty: String) async throws -> OutboundPrivateSendReport {
        processedCounterparties.append(counterparty)
        try await processMessages(counterparty: counterparty)
        return processReports.first { $0.counterparty == counterparty }?.report ?? OutboundPrivateSendReport(
            attempted: [], sent: [], failed: [], reservationCleanupFailures: [], recoveryMarkerFailures: []
        )
    }

    func processOutboundPrivateMessages(counterparty: String, priority: PaykitSdkOperationLock.Priority) async throws -> OutboundPrivateSendReport {
        operationPriorities["delivery", default: []].append(priority)
        return try await processOutboundPrivateMessages(counterparty: counterparty)
    }

    private func processMessages(counterparty: String? = nil) async throws {
        if shouldPauseNextProcess,
           counterparty == nil || pausedProcessCounterparty == nil || counterparty == pausedProcessCounterparty
        {
            shouldPauseNextProcess = false
            isProcessPaused = true
            await withCheckedContinuation { processContinuation = $0 }
            isProcessPaused = false
        }
        if processCancellationsRemaining > 0 {
            processCancellationsRemaining -= 1
            throw CancellationError()
        }
        guard processFailuresRemaining > 0 else { return }
        processFailuresRemaining -= 1
        throw processFailure
    }

    func receivePrivateMessagesFromLinkedPeers(priority: PaykitSdkOperationLock.Priority) throws -> [PrivateStreamCounterpartyIntakeReport] {
        operationPriorities["receive", default: []].append(priority)
        receiveCallCount += 1
        if let receiveError {
            throw receiveError
        }
        records.append(contentsOf: incomingRecords)
        incomingRecords = []
        return receiveReports
    }

    func receiveAndObserveState(
        expectedIdentity: String,
        onReceive: @Sendable ([PrivateStreamCounterpartyIntakeReport]) -> Date
    ) async throws -> (observation: PaykitStateObservation, synchronizationDate: Date) {
        operationPriorities["inbox", default: []].append(.background)
        let reports = try receivePrivateMessagesFromLinkedPeers(priority: .background)
        let synchronizationDate = onReceive(reports)
        let observation = try await observeState(priority: .background, expectedIdentity: expectedIdentity)
        return (observation, synchronizationDate)
    }

    func readPaymentRequests(counterparty: String, expectedIdentity: String?) async -> PaymentRequestRead {
        let status = identityStatus()
        guard status?.capability == .privateLinkCapable,
              expectedIdentity == nil || PubkyPublicKeyFormat.matches(status?.publicKey, expectedIdentity)
        else { return PaymentRequestRead(identityStatus: status, paymentRequests: []) }
        let records = await paymentRequests().filter { PubkyPublicKeyFormat.matches($0.counterparty, counterparty) }
        return PaymentRequestRead(identityStatus: status, paymentRequests: records)
    }

    func paymentRequests() async -> [PaymentRequestRecord] {
        await sharedPaymentRequests().filter(PaykitSdkService.isBitkitPaymentRequest)
    }

    func observeState(priority: PaykitSdkOperationLock.Priority, expectedIdentity: String?) async throws -> PaykitStateObservation {
        operationPriorities["observation", default: []].append(priority)
        if priority == .background, isBackgroundObservationDeferred {
            throw PaykitPaymentRequestError.operationInProgress
        }
        let identity = activeIdentity
        if let expectedIdentity {
            guard PubkyPublicKeyFormat.matches(identity, expectedIdentity) else { throw PubkyServiceError.identityChanged }
        }
        let peers = peerRecords
        if let linkedPeersError {
            throw linkedPeersError
        }
        let requests = await sharedPaymentRequests()
        return PaykitStateObservation(
            publicKey: identity, keyGeneration: 1, observedAt: "2027-01-15T08:00:00Z",
            contacts: [], linkedPeers: peers, paymentRequests: requests, receipts: []
        )
    }

    func sharedPaymentRequests() async -> [PaymentRequestRecord] {
        paymentRequestListCallCount += 1
        let snapshot = records
        guard shouldPauseNextPaymentRequestList else { return snapshot }

        shouldPauseNextPaymentRequestList = false
        isPaymentRequestListPaused = true
        await withCheckedContinuation { paymentRequestListContinuation = $0 }
        isPaymentRequestListPaused = false
        return snapshot
    }

    func sharedPaymentRequests(priority: PaykitSdkOperationLock.Priority) async -> [PaymentRequestRecord] {
        operationPriorities["requests", default: []].append(priority)
        return await sharedPaymentRequests()
    }

    func sharedPaymentRequests(expectedIdentity: String) async throws -> [PaymentRequestRecord] {
        guard PubkyPublicKeyFormat.matches(activeIdentity, expectedIdentity) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        if let paymentRequestListError {
            throw paymentRequestListError
        }
        return await sharedPaymentRequests()
    }

    func setPaymentRequestListError(_ error: Error) {
        paymentRequestListError = error
    }

    func setBackgroundObservationDeferred(_ deferred: Bool) {
        isBackgroundObservationDeferred = deferred
    }

    func identityStatus() -> IdentityStatus? {
        IdentityStatus(publicKey: activeIdentity, capability: liveSessionAvailable ? .privateLinkCapable : .signedOut)
    }

    func identityStatus(priority: PaykitSdkOperationLock.Priority) -> IdentityStatus? {
        operationPriorities["identity", default: []].append(priority)
        return identityStatus()
    }

    func submitPaymentProof(
        counterparty _: String,
        paymentRequestId _: String,
        proof _: PaymentProofSubmission,
        priority _: PaykitSdkOperationLock.Priority
    ) throws -> PaymentRequestRecord {
        XCTFail("Failure cleanup must not submit a payment proof")
        throw PaymentRequestSdkMockError.process
    }

    func linkedPeers() async throws -> [LinkedPeerRecord] {
        linkedPeersCallCount += 1
        let error = linkedPeersError
        let snapshot = peerRecords
        if shouldPauseNextLinkedPeers {
            shouldPauseNextLinkedPeers = false
            isLinkedPeersPaused = true
            await withCheckedContinuation { linkedPeersContinuation = $0 }
            isLinkedPeersPaused = false
        }
        if let error {
            throw error
        }
        if isLinkedPeersBlocked {
            throw PaykitPaymentRequestError.operationInProgress
        }
        return snapshot
    }

    func linkedPeers(priority: PaykitSdkOperationLock.Priority) async throws -> [LinkedPeerRecord] {
        operationPriorities["peers", default: []].append(priority)
        return try await linkedPeers()
    }

    func canReceivePaymentRequests(publicKey: String, priority: PaykitPublicReadPriority) async throws -> Bool {
        capabilityLookupPublicKeys.append(publicKey)
        capabilityLookupPriorities.append(priority)
        activeCapabilityLookups += 1
        maxConcurrentCapabilityLookups = max(maxConcurrentCapabilityLookups, activeCapabilityLookups)
        defer { activeCapabilityLookups -= 1 }
        await capabilityLookupGate?(publicKey)
        if failingCapabilityKeys.contains(publicKey) {
            throw PaymentRequestSdkMockError.receive
        }
        return requestCapabilitiesByPublicKey[publicKey] ?? false
    }

    func pauseNextUpload() {
        shouldPauseNextUpload = true
    }

    func uploadIsPaused() -> Bool {
        isUploadPaused
    }

    func resumeUpload() {
        uploadContinuation?.resume()
        uploadContinuation = nil
    }

    func uploadProfileAvatar(bytes _: Data, contentType _: String, expectedIdentity: String?) async throws -> String {
        if shouldPauseNextUpload {
            shouldPauseNextUpload = false
            isUploadPaused = true
            await withCheckedContinuation { uploadContinuation = $0 }
            isUploadPaused = false
        }
        guard expectedIdentity == nil || PubkyPublicKeyFormat.matches(activeIdentity, expectedIdentity ?? "") else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        uploadCount += 1
        return "pubky://\(activeIdentity)/pub/paykit/blobs/subscription-icon.jpg"
    }

    func proposePaymentRequest(
        counterparty: String,
        terms: PaymentRequestTerms,
        expectedIdentity: String
    ) async throws -> PaymentRequestRecord {
        if shouldPauseNextProposal {
            shouldPauseNextProposal = false
            isProposalPaused = true
            await withCheckedContinuation { proposalContinuation = $0 }
            isProposalPaused = false
        }
        guard PubkyPublicKeyFormat.matches(activeIdentity, expectedIdentity) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        if let proposalError {
            throw proposalError
        }
        guard var result = proposalResult else {
            throw PaymentRequestSdkMockError.requestMissing
        }
        result.counterparty = counterparty
        result.terms = terms
        records.append(result)
        proposedRequests.append(ProposedPaymentRequestInvocation(
            counterparty: counterparty,
            amount: terms.amount.value,
            asset: terms.amount.asset,
            expiresAt: terms.proposalExpiresAt,
            recurrence: terms.recurrence,
            endpointIdentifiers: terms.acceptedPaymentEndpointIdentifiers,
            metadata: terms.metadata.exportText()
        ))
        return result
    }

    func claimPaymentRequestForExecution(counterparty: String, paymentRequestId: String) throws -> PaymentRequestRecord {
        executionClaimCallCount += 1
        return try claimExecution(counterparty: counterparty, paymentRequestId: paymentRequestId)
    }

    private func claimExecution(counterparty: String, paymentRequestId: String) throws -> PaymentRequestRecord {
        guard let index = records.firstIndex(where: {
            $0.counterparty == counterparty && $0.paymentRequestId == paymentRequestId
        }), records[index].executionClaimAppId == nil || records[index].executionClaimAppId == "bitkit" else {
            throw PaymentRequestSdkMockError.requestMissing
        }
        records[index].executionClaimAppId = "bitkit"
        return records[index]
    }

    func acceptPaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        expectedProposalStreamItemId: UInt64
    ) async throws -> PaymentRequestRecord {
        if shouldPauseNextAccept {
            shouldPauseNextAccept = false
            isAcceptPaused = true
            await withCheckedContinuation { acceptContinuation = $0 }
            isAcceptPaused = false
        }

        if peerRecords.contains(where: {
            $0.state == .blocked && PubkyPublicKeyFormat.matches($0.counterparty, counterparty)
        }) {
            throw PaykitError.Policy(code: "policy", context: "counterparty is blocked")
        }
        _ = try claimExecution(counterparty: counterparty, paymentRequestId: paymentRequestId)
        let record: PaymentRequestRecord
        guard records.contains(where: {
            $0.counterparty == counterparty && $0.paymentRequestId == paymentRequestId &&
                $0.proposalStreamItemId == expectedProposalStreamItemId && $0.state == .proposed
        }) else { throw PaymentRequestSdkMockError.requestMissing }
        if let index = records.firstIndex(where: {
            $0.counterparty == counterparty &&
                $0.paymentRequestId == paymentRequestId &&
                $0.terms?.recurrence != nil
        }) {
            records[index].state = .activeRecurring
            record = records[index]
        } else {
            record = try removeRecord(
                counterparty: counterparty,
                id: paymentRequestId
            )
        }
        if let acceptanceResponseError {
            if let acceptanceCommittedRecord {
                records.append(acceptanceCommittedRecord)
            }
            throw acceptanceResponseError
        }
        if acceptFailuresAfterRemoval > 0 {
            acceptFailuresAfterRemoval -= 1
            throw PaymentRequestSdkMockError.process
        }
        acceptedRequests.append(PaymentRequestInvocation(
            counterparty: counterparty,
            paymentRequestId: paymentRequestId
        ))
        return record
    }

    func rejectPaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        reason _: String?
    ) throws -> PaymentRequestRecord {
        let record = try removeRecord(
            counterparty: counterparty,
            id: paymentRequestId
        )
        if rejectFailuresAfterRemoval > 0 {
            rejectFailuresAfterRemoval -= 1
            throw PaymentRequestSdkMockError.process
        }
        rejectedRequests.append(PaymentRequestInvocation(
            counterparty: counterparty,
            paymentRequestId: paymentRequestId
        ))
        return record
    }

    private var canceledRequests: [String] = []

    func canceledPaymentRequestIds() -> [String] {
        canceledRequests
    }

    func cancelPaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        reason _: String?
    ) throws -> PaymentRequestRecord {
        canceledRequests.append(paymentRequestId)
        return try removeRecord(
            counterparty: counterparty,
            id: paymentRequestId
        )
    }

    func failNextProcess(with error: Error = PaymentRequestSdkMockError.process) {
        processFailure = error
        processFailuresRemaining += 1
    }

    func setAcceptanceResponseError(_ error: Error, committedRecord: PaymentRequestRecord? = nil) {
        acceptanceResponseError = error
        acceptanceCommittedRecord = committedRecord
    }

    func pauseNextProcess(for counterparty: String? = nil) {
        shouldPauseNextProcess = true
        pausedProcessCounterparty = counterparty
    }

    func processIsPaused() -> Bool {
        isProcessPaused
    }

    func resumeProcess() {
        processContinuation?.resume()
        processContinuation = nil
    }

    func cancelNextProcess() {
        processCancellationsRemaining += 1
    }

    func pauseNextPaymentRequestList() {
        shouldPauseNextPaymentRequestList = true
    }

    func paymentRequestListIsPaused() -> Bool {
        isPaymentRequestListPaused
    }

    func resumePaymentRequestList() {
        paymentRequestListContinuation?.resume()
        paymentRequestListContinuation = nil
    }

    func pauseNextAccept() {
        shouldPauseNextAccept = true
    }

    func failNextAcceptAfterRemoval() {
        acceptFailuresAfterRemoval += 1
    }

    func failNextRejectAfterRemoval() {
        rejectFailuresAfterRemoval += 1
    }

    func acceptIsPaused() -> Bool {
        isAcceptPaused
    }

    func resumeAccept() {
        acceptContinuation?.resume()
        acceptContinuation = nil
    }

    func setRecords(_ records: [PaymentRequestRecord]) {
        self.records = records
    }

    func setIncomingRecords(_ records: [PaymentRequestRecord]) {
        incomingRecords = records
    }

    func configureRecipients(
        peers: [LinkedPeerRecord],
        requestCapabilitiesByPublicKey: [String: Bool]
    ) {
        peerRecords = peers
        self.requestCapabilitiesByPublicKey = requestCapabilitiesByPublicKey
    }

    func setLiveSessionAvailable(_ value: Bool) {
        liveSessionAvailable = value
    }

    func linkedPeersCalls() -> Int {
        linkedPeersCallCount
    }

    func capabilityLookups() -> Int {
        capabilityLookupPublicKeys.count
    }

    func setCapabilityLookupGate(_ gate: @escaping @Sendable (String) async -> Void) {
        capabilityLookupGate = gate
    }

    func capabilityReadPriorities() -> [PaykitPublicReadPriority] {
        capabilityLookupPriorities
    }

    func setLinkedPeersError(_ error: PaymentRequestSdkMockError?) {
        linkedPeersError = error
    }

    func setLinkedPeersBlocked(_ isBlocked: Bool) {
        isLinkedPeersBlocked = isBlocked
    }

    func setCapabilityLookupFailing(_ isFailing: Bool, for publicKey: String) {
        if isFailing {
            failingCapabilityKeys.insert(publicKey)
        } else {
            failingCapabilityKeys.remove(publicKey)
        }
    }

    func setActiveIdentity(_ identity: String) {
        activeIdentity = identity
    }

    func setProposalResult(_ record: PaymentRequestRecord) {
        proposalResult = record
    }

    func setProposalError(_ error: Error?) {
        proposalError = error
    }

    func setProcessReports(_ reports: [OutboundPrivateCounterpartySendReport]) {
        processReports = reports
    }

    func pauseNextProposal() {
        shouldPauseNextProposal = true
    }

    func proposalIsPaused() -> Bool {
        isProposalPaused
    }

    func resumeProposal() {
        proposalContinuation?.resume()
        proposalContinuation = nil
    }

    func pauseNextLinkedPeers() {
        shouldPauseNextLinkedPeers = true
    }

    func linkedPeersIsPaused() -> Bool {
        isLinkedPeersPaused
    }

    func resumeLinkedPeers() {
        linkedPeersContinuation?.resume()
        linkedPeersContinuation = nil
    }

    func setReceiveError(_ error: PaymentRequestSdkMockError?) {
        receiveError = error
    }

    func setReceiveReports(_ reports: [PrivateStreamCounterpartyIntakeReport]) {
        receiveReports = reports
    }

    func snapshot() -> PaymentRequestSdkSnapshot {
        PaymentRequestSdkSnapshot(
            uploadCount: uploadCount,
            processCallCount: processCallCount,
            processedCounterparties: processedCounterparties,
            receiveCallCount: receiveCallCount,
            paymentRequestListCallCount: paymentRequestListCallCount,
            acceptedRequests: acceptedRequests,
            executionClaimCallCount: executionClaimCallCount,
            rejectedRequests: rejectedRequests,
            proposedRequests: proposedRequests
        )
    }

    private func removeRecord(
        counterparty: String,
        id: String
    ) throws -> PaymentRequestRecord {
        guard let index = records.firstIndex(where: {
            $0.counterparty == counterparty &&
                $0.paymentRequestId == id
        }) else {
            throw PaymentRequestSdkMockError.requestMissing
        }
        return records.remove(at: index)
    }
}

private struct PaymentRequestSdkSnapshot {
    let uploadCount: Int
    let processCallCount: Int
    let processedCounterparties: [String]
    let receiveCallCount: Int
    let paymentRequestListCallCount: Int
    let acceptedRequests: [PaymentRequestInvocation]
    let executionClaimCallCount: Int
    let rejectedRequests: [PaymentRequestInvocation]
    let proposedRequests: [ProposedPaymentRequestInvocation]
}

private struct ProposedPaymentRequestInvocation {
    let counterparty: String
    let amount: String
    let asset: String
    let expiresAt: String?
    let recurrence: PaymentRequestRecurrence?
    let endpointIdentifiers: [String]
    let metadata: String
}

private struct PaymentRequestInvocation: Equatable {
    let counterparty: String
    let paymentRequestId: String
}

private enum PaymentRequestSdkMockError: Error, Equatable {
    case linkedPeers
    case preparation
    case process
    case receive
    case requestMissing
}

private final class PaymentRequestTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    private var retryInstant = ContinuousClock.now
    private var invocations = 0

    init(_ date: Date) {
        self.date = date
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        invocations += 1
        return date
    }

    func invocationCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return invocations
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        date = date.addingTimeInterval(interval)
        retryInstant = retryInstant.advanced(by: .seconds(interval))
    }

    func shiftWallClock(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        date = date.addingTimeInterval(interval)
    }

    func retryNow() -> ContinuousClock.Instant {
        lock.lock()
        defer { lock.unlock() }
        return retryInstant
    }
}

private enum PaymentRequestTestError: Error {
    case timedOut
    case endedFirst
}

private actor PaymentProofProtectionGate {
    private var continuation: CheckedContinuation<Void, Never>?

    var isWaiting: Bool {
        continuation != nil
    }

    func wait() async -> Set<PaykitPaymentRequest.ID> {
        await withCheckedContinuation { continuation = $0 }
        return []
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

private actor PaykitSubscriptionNotificationCenterMock: PaykitSubscriptionNotificationCenter {
    private var requests: [String: UNNotificationRequest] = [:]
    private var shouldPauseNextAdd = false
    private var addContinuation: CheckedContinuation<Void, Never>?
    private var shouldPauseNextPendingRequests = false
    private var pendingRequestsContinuation: CheckedContinuation<Void, Never>?

    var isAddPaused: Bool {
        addContinuation != nil
    }

    var pendingIdentifiers: Set<String> {
        Set(requests.keys)
    }

    func calendarTriggers() -> [String: DateComponents] {
        requests.compactMapValues { ($0.trigger as? UNCalendarNotificationTrigger)?.dateComponents }
    }

    var isPendingRequestsPaused: Bool {
        pendingRequestsContinuation != nil
    }

    func pauseNextAdd() {
        shouldPauseNextAdd = true
    }

    func pauseNextPendingRequests() {
        shouldPauseNextPendingRequests = true
    }

    func pendingNotificationRequests() async -> [UNNotificationRequest] {
        if shouldPauseNextPendingRequests {
            shouldPauseNextPendingRequests = false
            await withCheckedContinuation { pendingRequestsContinuation = $0 }
        }
        return Array(requests.values)
    }

    func add(_ request: UNNotificationRequest) async throws {
        if shouldPauseNextAdd {
            shouldPauseNextAdd = false
            await withCheckedContinuation { addContinuation = $0 }
        }
        requests[request.identifier] = request
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        for identifier in identifiers {
            requests.removeValue(forKey: identifier)
        }
    }

    func resumeAdd() {
        addContinuation?.resume()
        addContinuation = nil
    }

    func resumePendingRequests() {
        pendingRequestsContinuation?.resume()
        pendingRequestsContinuation = nil
    }
}

private final class PaymentRequestIntakeError: PrivateOperationError, @unchecked Sendable {
    override func redactedContext() -> String {
        "transport failure"
    }
}

/// Polls with no time limit, as on a slow runner `condition` can take seconds to hold, and fails at once when `operation`
/// ends without it holding.
@MainActor
private func waitUntil(before operation: Task<some Sendable, Error>, condition: @MainActor () async -> Bool) async throws {
    let ended = OperationEndFlag()
    Task { @MainActor in
        _ = await operation.result
        ended.isSet = true
    }
    while await !condition() {
        guard !ended.isSet else {
            guard await condition() else { throw PaymentRequestTestError.endedFirst }
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
private final class OperationEndFlag {
    var isSet = false
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(2),
    condition: @MainActor () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while await !condition() {
        guard clock.now < deadline else { throw PaymentRequestTestError.timedOut }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private actor HardwarePaymentProofMemoryStore: PaykitPaymentProofStoring {
    private var proofs: [PendingPaykitPaymentProof] = []
    private var shouldFailSave = false

    func failNextSave() {
        shouldFailSave = true
    }

    func load() -> [PendingPaykitPaymentProof] {
        proofs
    }

    func save(_ proofs: [PendingPaykitPaymentProof]) throws {
        if shouldFailSave {
            shouldFailSave = false
            throw NSError(domain: "proof-store-fixture", code: 1)
        }
        self.proofs = proofs
    }
}

@MainActor
private final class PaymentRequestSendWallet: WalletViewModel {
    private(set) var feeRateLoadCount = 0

    override func setFeeRate(speed: TransactionSpeed, isCurrentSend: () -> Bool = { true }) async throws {
        feeRateLoadCount += 1
        selectedFeeRateSatsPerVByte = 2
    }
}

@Observable
@MainActor
private final class InitialUsdtPaymentTestNavigation {
    var path: [Int] = []
    var authorizationVisible = false
}

private final class PaymentRequestTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool

    init(_ value: Bool) {
        storage = value
    }

    var value: Bool {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
