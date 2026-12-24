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

        let payment = try await payRequest(in: app, core: core, sendPayment: nil)

        XCTAssertEqual(core.sends, 0, "The request would stay open, and could be paid again")
        XCTAssertFalse(payment.isAutomatic, "The swipe is reset")
    }

    func testAFirstPaymentIsNotMadeForAnotherPaymentThatCameMeanwhile() async throws {
        let app = AppViewModel()
        var paid: [String] = []

        let payment = try await payRequest(in: app, core: CountingUsdtWallet(noPointer: .init()), whileQuoting: {
            app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkyother")
        }, sendPayment: { paid.append($0.id) })

        XCTAssertEqual(paid, [])
        XCTAssertFalse(payment.isAutomatic, "It waits for its own swipe")
    }

    /// Has Send pay a request for 1 USDT by itself, as the first payment of a subscription, and waits for its end.
    private func payRequest(
        in app: AppViewModel, core: UsdtWallet, whileQuoting: @escaping () -> Void = {}, sendPayment: ((UsdtQuote) async throws -> Void)?
    ) async throws -> SubscriptionFirstPayment {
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
        ))
        app.contactPaymentContext = context
        let usdt = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: core, loadCredentials: {
            ("test test test test test test test test test test test junk", nil)
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(
            rootView: UsdtSendView(
                onDetails: { _ in }, initialRecipient: "recipient", initialAmount: "1", embedded: true, paymentContext: context,
                quotePayment: { recipient, _, _ in
                    whileQuoting()
                    return UsdtQuote(
                        bridgeProvider: nil, id: "quote", recipient: recipient, destination: .arbitrum, amount: 1_000_000,
                        receivedAmount: 1_000_000, maximumFee: 20, expiresAt: UInt64.max
                    )
                },
                sendPayment: sendPayment, firstPayment: payment
            )
            .environment(usdt)
            .environmentObject(app)
            .environmentObject(ContactsManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(settings)
            .environmentObject(NavigationViewModel())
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
        return payment
    }
}

private final class CountingUsdtWallet: UsdtWallet, @unchecked Sendable {
    private(set) var sends = 0

    override func history() throws -> [UsdtTransfer] {
        []
    }

    override func sendWithDeadline(quoteId _: String, mnemonic _: String, passphrase _: String?,
                                   submissionDeadline _: String?) async throws -> UsdtTransfer
    {
        sends += 1
        throw UsdtError.NetworkUnavailable
    }
}
