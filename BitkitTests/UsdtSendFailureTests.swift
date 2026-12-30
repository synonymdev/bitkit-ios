@testable import Bitkit
import BitkitCore
import Paykit
import SwiftUI
import XCTest

@MainActor
final class UsdtSendFailureTests: XCTestCase {
    func testBackupFailureExplainsRecoveryWithoutClaimingRequestExpired() {
        let failure = UsdtSendView.submissionFailure(for: UsdtError.BackupUnavailable)
        XCTAssertEqual(failure.title, t("common__error"))
        XCTAssertEqual(failure.message, t("usdt__error_backup"))
        XCTAssertNotEqual(failure.title, t("wallet__payment_request_expired"))
        XCTAssertTrue(failure.canRetryRecovery)
    }

    func testRecoveryRemainsRetryableWhenTheLatestFailureIsRateLimitedOrOffline() {
        for error: UsdtError in [.RateLimited, .NetworkUnavailable] {
            let failure = UsdtSendView.submissionFailure(for: error, transferStatus: .pending, isRecoveryAttempt: true)
            XCTAssertTrue(failure.canRetryRecovery)
            XCTAssertEqual(failure.message, UsdtWalletManager.message(for: error))
            XCTAssertTrue(failure.isCurrent(for: .pending))
            XCTAssertFalse(failure.isCurrent(for: .confirmed))
            XCTAssertFalse(UsdtSendView.submissionFailure(for: error, transferStatus: .pending).canRetryRecovery)
        }
    }

    func testExpiredSubmissionKeepsItsSpecificExplanation() {
        let failure = UsdtSendView.submissionFailure(for: UsdtError.SubmissionDeadlineExpired)
        XCTAssertEqual(failure.title, t("wallet__payment_request_expired"))
        XCTAssertEqual(failure.message, t("wallet__payment_request_expired"))
    }

    func testPaymentRequestFailureKeepsItsLocalizedExplanation() {
        enum RequestFailure: LocalizedError {
            case unavailable
            var errorDescription: String? {
                "The request could not be updated."
            }
        }
        let failure = UsdtSendView.submissionFailure(for: RequestFailure.unavailable)
        XCTAssertEqual(failure.title, t("common__error"))
        XCTAssertEqual(failure.message, RequestFailure.unavailable.errorDescription)
    }

    /// Its own description is `WalletError(<redacted>)`.
    func testAPaykitErrorWithoutWordsIsShownAsAFailedConnection() {
        let failure = PaykitFakeFailure(code: "transport")
        let errors: [WalletError] = [
            .NotSent(failure: failure), .Permanent(failure: failure), .RetryLater(failure: failure), .NeedsUser(failure: failure),
            .OutcomeUnknown(failure: failure), .Recovery(failure: failure), .Storage(failure: .Unknown), .NotJoined,
        ]
        for error in errors {
            for status in [nil, UsdtTransferStatus.pending] {
                let shown = UsdtSendView.submissionFailure(for: error, transferStatus: status)
                XCTAssertEqual(shown.title, t("common__error"))
                XCTAssertEqual(shown.message, t("usdt__error_network"))
            }
        }
    }

    func testBackupFailureDoesNotMaskLaterProgressOrTerminalStatus() {
        let failure = UsdtSendView.submissionFailure(for: UsdtError.BackupUnavailable, transferStatus: .pending)

        XCTAssertTrue(failure.isCurrent(for: .pending))
        XCTAssertFalse(failure.isCurrent(for: nil))
        let updatedStatuses: [UsdtTransferStatus] = [.bridging, .bridgeNeedsAttention, .bridgeFailed, .bridgeRefunded, .failed, .replaced, .confirmed]
        for status in updatedStatuses {
            XCTAssertFalse(failure.isCurrent(for: status))
        }
    }

    func testExpiredSubmissionExplainsItsRecordedFailureButNeverMasksConfirmation() {
        let failure = UsdtSendView.submissionFailure(for: UsdtError.SubmissionDeadlineExpired, transferStatus: .failed)

        XCTAssertTrue(failure.isCurrent(for: .failed))
        XCTAssertFalse(failure.isCurrent(for: .confirmed))
        let alreadyConfirmed = UsdtSendView.submissionFailure(for: UsdtError.BackupUnavailable, transferStatus: .confirmed)
        XCTAssertFalse(alreadyConfirmed.isCurrent(for: .confirmed))
    }

    func testPendingDeadlineExpiryRemainsExplainedWhenRecoveryMarksItFailed() {
        let failure = UsdtSendView.submissionFailure(for: UsdtError.SubmissionDeadlineExpired, transferStatus: .pending)

        XCTAssertTrue(failure.isCurrent(for: .pending))
        XCTAssertTrue(failure.isCurrent(for: .failed))
        XCTAssertEqual(failure.title, t("wallet__payment_request_expired"))
        XCTAssertEqual(failure.message, t("wallet__payment_request_expired"))
        XCTAssertFalse(failure.isCurrent(for: nil))
        let resolvedStatuses: [UsdtTransferStatus] = [.confirmed, .replaced, .bridging, .bridgeNeedsAttention, .bridgeFailed, .bridgeRefunded]
        for status in resolvedStatuses {
            XCTAssertFalse(failure.isCurrent(for: status))
        }
    }

    /// Send no longer offers Paykit's way to pay once a link took it over, while the review with its swipe is still there.
    func testARequestIsNeverPaidWithoutPaykit() async throws {
        let core = CountingUsdtWallet(noPointer: .init())
        let app = AppViewModel()

        let payment = try await payRequest(in: app, core: core, sendPayment: nil).firstPayment

        XCTAssertEqual(core.sends, 0, "The request would stay open, and could be paid again")
        XCTAssertFalse(payment.isAutomatic, "The swipe is reset")
    }

    func testAFirstPaymentIsNotMadeForAnotherPaymentThatCameMeanwhile() async throws {
        let app = AppViewModel()
        var paid: [String] = []

        let payment = try await payRequest(in: app, core: CountingUsdtWallet(noPointer: .init()), whileQuoting: {
            app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkyother")
        }, sendPayment: { paid.append($0.id) }).firstPayment

        XCTAssertEqual(paid, [])
        XCTAssertFalse(payment.isAutomatic, "It waits for its own swipe")
    }

    /// The review is still there until the link's own comes.
    func testAPaymentThatEndsAfterALinkTookOverShowsAsSubmittedOnlyWhenItMayHaveGoneOut() async throws {
        let ends: [(result: PaykitPayResult, mayHaveGoneOut: Bool)] = [
            (.refused(code: "blocked"), false), (.outcome(.failed(attemptId: "a1", reason: "no balance")), false),
            (.mayBePaid, false), (.outcome(.pending(attemptId: "a1")), true), (.unknown, true),
        ]
        for (result, mayHaveGoneOut) in ends {
            let app = AppViewModel()
            let host = AnsweringHost()
            host.answer = .success(PaykitPayment(result: result, attempt: nil))
            host.whilePaying = { await MainActor.run { app.contactPaymentContext = nil } }
            let effects = PaykitAppOutcomeEffects(
                checks: PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")),
                linkContact: { _, _ in }, notify: { _ in true }, onchainSend: { _ in nil }
            )

            let end = try await payRequest(in: app, core: CountingUsdtWallet(noPointer: .init()), sendPayment: { quote in
                let context = try XCTUnwrap(app.contactPaymentContext)
                _ = try await PaykitSend(context: context, host: host, effects: effects)
                    .pay(usdt: quote, for: UsdtSendSession(), isShown: { app.ownsContactPaymentContext(context) }, onOpen: { _ in })
            })

            XCTAssertEqual(host.paid.count, 1, "\(result)")
            XCTAssertEqual(end.isSubmitted, mayHaveGoneOut, "\(result)")
            XCTAssertEqual(end.firstPayment.isAutomatic, mayHaveGoneOut, "The swipe is reset only when nothing was sent: \(result)")
        }
    }

    /// The app lock takes the sheet away and builds it anew. The swipe that subscribed approved the payment, so none is asked for again.
    func testAFirstPaymentGoesOnAndShowsItsResultAfterTheAppLock() async throws {
        for endsWhileLocked in [false, true] {
            let (app, session, lock, core) = (AppViewModel(), UsdtSendSession(), AppLock(), CountingUsdtWallet(noPointer: .init()))
            core.knowsTransfer = true
            var (quotes, sends, submissions) = (0, 0, 0)
            var submission: CheckedContinuation<Void, Never>?
            let (window, payment, usdt) = try hostRequest(
                in: app, core: core, session: session, lock: lock, whileQuoting: { quotes += 1 },
                onSubmitted: { submissions += 1 }, sendPayment: { _ in
                    sends += 1
                    guard sends == 1 else { return }
                    await withCheckedContinuation { submission = $0 }
                    try app.followPayment(attemptId: "a1", context: XCTUnwrap(app.contactPaymentContext))
                }
            )
            defer { close(window) }
            await eventually("the payment is being sent") { submission != nil }

            lock.isLocked = true
            await eventually("the lock replaced the sheet") { !usdt.isSendPresented }
            if endsWhileLocked {
                submission?.resume()
                await eventually("the payment was sent") { session.payment?.isSubmitted == true }
                // As Paykit finds out how it ended.
                await usdt.waitForTransfer("quote")
            }
            lock.isLocked = false
            if !endsWhileLocked {
                XCTAssertEqual(submissions, 0)
                // It is sent while the sheet is built again, and how it ended is known only after the sheet shows it as sent.
                let (answer, giveAnswer) = AsyncStream.makeStream(of: Void.self)
                core.beforeAnswer = { for await _ in answer {} }
                submission?.resume()
                await eventually("the sheet shows it as sent") { submissions == 1 }
                giveAnswer.finish()
            }
            await eventually("the sheet shows again") { usdt.isSendPresented }

            _ = await recognizedTexts(once: t("subscriptions__subscribed"), name: "first-usdt-payment-\(endsWhileLocked)") {
                window.rootViewController?.view
            }
            XCTAssertEqual([quotes, sends, submissions], [1, 1, 1], "Ended while locked: \(endsWhileLocked)")
            XCTAssertTrue(payment.isAutomatic, "Its review never waits for a swipe")
            app.contactPaymentContext = nil
            XCTAssertTrue(app.tellsEnd(ofAttempt: "a1", isPaid: true), "Send showed it, so nothing tells it again")
        }
    }

    func testAFirstPaymentThatFailedBehindTheAppLockIsLeftToTheUser() async throws {
        let (session, lock) = (UsdtSendSession(), AppLock())
        var (quotes, sends, submissions) = (0, 0, 0)
        var submission: CheckedContinuation<Void, Never>?
        let (window, payment, usdt) = try hostRequest(
            in: AppViewModel(), core: CountingUsdtWallet(noPointer: .init()), session: session, lock: lock, whileQuoting: { quotes += 1 },
            onSubmitted: { submissions += 1 }, sendPayment: { _ in
                sends += 1
                guard sends == 1 else { return }
                await withCheckedContinuation { submission = $0 }
                throw UsdtError.InsufficientBalance
            }
        )
        defer { close(window) }
        await eventually("the payment is being sent") { submission != nil }

        lock.isLocked = true
        await eventually("the lock replaced the sheet") { !usdt.isSendPresented }
        submission?.resume()
        await eventually("the payment failed") { !payment.isAutomatic }
        lock.isLocked = false
        await eventually("the review is quoted again") { quotes == 2 }

        let review = await recognizedTexts(once: t("wallet__send_swipe"), name: "first-usdt-payment-failed") { window.rootViewController?.view }
        XCTAssertTrue(review.contains(t("usdt__error_balance")), "\(review)")
        XCTAssertEqual([sends, submissions], [1, 0], "It waits for a swipe")
        XCTAssertNil(session.payment)
    }

    /// Has Send pay a request for 1 USDT by itself, as the first payment of a subscription, and waits for its end.
    private func payRequest(
        in app: AppViewModel, core: UsdtWallet, whileQuoting: @escaping () -> Void = {}, sendPayment: ((UsdtQuote) async throws -> Void)?
    ) async throws -> (firstPayment: SubscriptionFirstPayment, isSubmitted: Bool) {
        var isSubmitted = false
        let (window, payment, _) = try hostRequest(
            in: app, core: core, whileQuoting: whileQuoting, onSubmitted: { isSubmitted = true }, sendPayment: sendPayment
        )
        defer { close(window) }
        let deadline = ContinuousClock.now + .seconds(3)
        while payment.isAutomatic, !isSubmitted, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return (payment, isSubmitted)
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func hostRequest(
        in app: AppViewModel, core: UsdtWallet, session: UsdtSendSession = UsdtSendSession(), lock: AppLock = AppLock(),
        whileQuoting: @escaping () -> Void, onSubmitted: @escaping () -> Void, sendPayment: ((UsdtQuote) async throws -> Void)?
    ) throws -> (window: UIWindow, payment: SubscriptionFirstPayment, usdt: UsdtWalletManager) {
        try XCTSkipUnless(Env.isUsdtEnabled)
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let (pinEnabled, preference) = (settings.pinEnabled, settings.usdtPreference)
        addTeardownBlock { @MainActor in (settings.pinEnabled, settings.usdtPreference) = (pinEnabled, preference) }
        (settings.pinEnabled, settings.usdtPreference) = (false, .enabled)

        let id = RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32))
        let startMs = Date().paykitMs
        let payment = try SubscriptionFirstPayment(XCTUnwrap(PaykitSubscription(RecurringRequest(
            id: id, record: Data([3]), amount: PaykitUsdt.amount(units: 1_000_000), paymentReference: "Gym", proposalExpiresAtMs: nil,
            acceptanceCreatedAtMs: nil, status: .open,
            recurrence: Recurrence(every: 1, unit: .month, anchor: startMs, startsAt: startMs, endsAt: nil), periods: []
        ), payee: "pubkycontact")), request: .init(request: id))
        let context = ContactPaymentContext(publicKey: "pubkycontact", incomingPaymentRequest: PaykitIncomingRequest(
            OneTimeRequest(
                id: id, record: Data([3]), amount: PaykitUsdt.amount(units: 1_000_000), paymentReference: "Gym", label: nil,
                proposalExpiresAtMs: nil, status: .open, held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "pubkycontact"
        ), destinations: [PaykitDestination(
            appId: Data([4]), endpoint: PaykitUsdt.identifier, payload: "recipient", payloadHash: Data([6]),
            amount: PaykitUsdt.amount(units: 1_000_000)
        )])
        app.contactPaymentContext = context
        let usdt = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: core, loadCredentials: {
            ("test test test test test test test test test test test junk", nil)
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = UIHostingController(
            rootView: AppLockContent(lock: lock) {
                UsdtSendView(
                    session: session, onDetails: { _ in }, onSubmitted: onSubmitted, initialRecipient: "recipient", initialAmount: "1",
                    embedded: true, paymentContext: context,
                    quotePayment: { recipient, _, _ in
                        whileQuoting()
                        return UsdtQuote(
                            bridgeProvider: nil, id: "quote", recipient: recipient, destination: .arbitrum, amount: 1_000_000,
                            receivedAmount: 1_000_000, maximumFee: 20, expiresAt: UInt64.max
                        )
                    },
                    sendPayment: sendPayment, firstPayment: payment
                )
            }
            .environment(usdt)
            .environmentObject(app)
            .environmentObject(ContactsManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(settings)
            .environmentObject(NavigationViewModel())
            .environment(\.scenePhase, .active)
        )
        window.makeKeyAndVisible()
        return (window, payment, usdt)
    }
}

private final class CountingUsdtWallet: UsdtWallet, @unchecked Sendable {
    private(set) var sends = 0
    /// Whether it knows the transfer of a quote, as confirmed.
    var knowsTransfer = false
    /// Runs before it says what it knows of a transfer.
    var beforeAnswer: (@Sendable () async -> Void)?

    override func history() throws -> [UsdtTransfer] {
        []
    }

    override func balance() async throws -> UInt64 {
        0
    }

    override func checkRecentExecution(id: String) async throws -> UsdtTransfer? {
        guard knowsTransfer else { return nil }
        await beforeAnswer?()
        return UsdtTransfer(
            sender: nil, id: id, txHash: nil, userOperationHash: nil, bridgeGuid: nil, orchestra: nil, recipient: "recipient",
            destination: .arbitrum, amount: 1_000_000, receivedAmount: 1_000_000, fee: nil, isIncoming: false, status: .confirmed, timestamp: 1
        )
    }

    override func sendWithDeadline(quoteId _: String, mnemonic _: String, passphrase _: String?,
                                   submissionDeadline _: String?) async throws -> UsdtTransfer
    {
        sends += 1
        throw UsdtError.NetworkUnavailable
    }
}
