import SwiftUI

/// Another invoice with the same payment hash was already paid, so paying this one would send nothing to its payee.
struct InvoiceAlreadyPaidError: Error {}

func sendFailureMessage(for error: Error) -> String {
    let fallbackMessage = t("wallet__payment_failed_description")

    if isRestoredInvoiceRefusal(error) {
        return t("wallet__payment_restored_invoice")
    }

    if error is QuickPayConversionError {
        return t("wallet__send_quickpay__currency_conversion")
    }

    if error is InvoiceAlreadyPaidError {
        return t("wallet__send_quickpay__already_paid")
    }

    if let reason = (error as? AppError)?.paymentFailureReason {
        return PaymentFailureReason.userMessage(for: reason)
    }

    if let requestError = error as? PaykitPaymentRequestError {
        return requestError.localizedDescription
    }

    // Only what stopped a payment from Savings before it was handed over has these texts
    if case OnchainSendAttemptError.preDispatch = error, let refusal = OnchainError.of(error)?.refusalOnSend {
        return refusal.text
    }

    if isUnsentWithoutServer(error) {
        return t("wallet__send_server_unreachable")
    }

    return fallbackMessage
}

/// Nothing left savings, because the server could not be reached. Only a send refused before its broadcast says so for sure.
func isUnsentWithoutServer(_ error: Error) -> Bool {
    guard case let OnchainSendAttemptError.preDispatch(reason) = error else { return false }
    return OnchainError.of(reason)?.kind == .connection
}

/// Also when the refusal is wrapped in another error.
func isRestoredInvoiceRefusal(_ error: Error) -> Bool {
    var current: Error? = error
    for _ in 0 ..< 8 {
        guard let error = current else { return false }
        if let refusal = error as? ChannelFreeRailSendRefused {
            if refusal.isRestoredInvoiceUnverified {
                return true
            }
            current = refusal.underlying
        } else {
            current = (error as? AppError)?.underlyingError
        }
    }
    return false
}

func shouldResetRoutingCachesOnRetry(for error: Error) -> Bool {
    guard let reason = (error as? AppError)?.paymentFailureReason else {
        return false
    }

    return reason.shouldResetRoutingCachesOnRetry
}

func sendFailureType(for error: Error) -> String {
    if let reason = (error as? AppError)?.paymentFailureReason {
        return compactFailureType(String(describing: reason))
    }

    if let requestError = error as? PaykitPaymentRequestError {
        return compactFailureType(String(describing: requestError))
    }

    if let appError = error as? AppError, let underlyingError = appError.underlyingError {
        return compactFailureType(String(describing: underlyingError))
    }

    return compactFailureType(String(describing: error))
}

private func compactFailureType(_ value: String) -> String {
    var result = value

    if result.hasPrefix("Optional("), result.hasSuffix(")") {
        result = String(result.dropFirst("Optional(".count).dropLast())
    }

    if let parenthesisIndex = result.firstIndex(of: "(") {
        result = String(result[..<parenthesisIndex])
    }

    if let lastComponent = result.split(separator: ".").last {
        result = String(lastComponent)
    }

    return result.trimmingCharacters(in: .whitespacesAndNewlines)
}

struct SendFailure: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @ObservedObject private var onchain = OnchainReadinessSource.shared

    let context: SendFailureContext
    let onRetryReady: (Bool) async -> Void
    let onSecondaryAction: (() -> Void)?

    private var title: String {
        if context.isInitialSubscriptionPayment {
            return t("subscriptions__first_payment_failed")
        }
        switch context.retryRoute {
        case .confirm:
            return app.selectedWalletToPayFrom == .lightning ? t("wallet__send_instant_failed") : t("wallet__send_error_tx_failed")
        case .amount, .quickpay, .lnurlPayConfirm:
            return t("wallet__send_instant_failed")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                VStack(alignment: .leading, spacing: 0) {
                    SheetHeader(title: title, showBackButton: false)
                        .accessibilityIdentifier("SendFailure")

                    BodyMText(context.message ?? t("wallet__payment_failed_description"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("SendFailureMessage")

                    // Only while it is true: the same try can work once the scan ended
                    if let note = context.note, onchain.current.scanRunning {
                        BodyMText(note)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 16)
                            .keepsScreenAwake()
                            .accessibilityIdentifier("SendFailureNote")
                    }

                    Spacer()

                    Image("cross")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 256, height: 256)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Spacer()

                    VStack(spacing: 16) {
                        CustomButton(
                            title: context.isInitialSubscriptionPayment ? t("wallet__payment_requests_not_now") : t("wallet__send_error_support"),
                            variant: .secondary,
                            isDisabled: wallet.isRetryingLightningPayment
                        ) {
                            if let onSecondaryAction {
                                onSecondaryAction()
                            } else {
                                contactSupport()
                            }
                        }
                        .accessibilityIdentifier(context.isInitialSubscriptionPayment ? "NotNow" : "Support")

                        CustomButton(
                            title: context.isInitialSubscriptionPayment ? t("subscriptions__retry_payment") : t("common__try_again"),
                            isLoading: wallet.isRetryingLightningPayment
                        ) {
                            retryPayment()
                        }
                        .accessibilityIdentifier("Retry")
                    }
                }
                .padding(.horizontal, 16)
            }
            .navigationBarHidden(true)
            .allowSwipeBack(false)
            .sheetBackground()
        }
    }

    private func retryPayment() {
        guard !wallet.isRetryingLightningPayment else { return }
        wallet.isRetryingLightningPayment = true

        Task { @MainActor in
            defer {
                wallet.isRetryingLightningPayment = false
            }

            do {
                if context.resetRoutingCachesOnRetry {
                    var cacheResetError: Error?
                    do {
                        try await wallet.resetPaymentRoutingCaches()
                    } catch {
                        cacheResetError = error
                    }

                    try await wallet.start()
                    let refreshStartedAt = Date()

                    if let cacheResetError {
                        throw cacheResetError
                    }

                    try await wallet.waitForPaymentRoutingDataRefresh(startedAt: refreshStartedAt)
                }

                await onRetryReady(context.resetRoutingCachesOnRetry)
            } catch {
                Logger.error("Failed to reset routing caches before payment retry: \(error)", context: "SendFailure")
                app.toast(error)
            }
        }
    }

    private func contactSupport() {
        sheets.hideSheet()
        navigation.navigate(.reportIssue(ReportIssuePrefill(message: supportMessage())))
    }

    private func supportMessage() -> String {
        return """
        I need help with a failed send payment.

        Failure type: \(context.failureType)
        Payment method: \(app.selectedWalletToPayFrom)
        Routing cache reset attempted: \(context.routingCacheResetAttempted ? "Yes" : "No")

        Payment request: \(context.paymentRequest ?? supportPaymentRequest())

        Please investigate this payment failure.
        """
    }

    private func supportPaymentRequest() -> String {
        if let invoice = app.scannedLightningInvoice {
            return invoice.bolt11
        }

        if let lnurlPayData = app.lnurlPayData {
            return "LNURL: \(lnurlPayData.uri)"
        }

        return "Unavailable"
    }
}
