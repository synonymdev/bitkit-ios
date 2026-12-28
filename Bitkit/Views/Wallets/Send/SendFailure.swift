import LDKNode
import SwiftUI

/// The invoice, or another one with its payment hash, was already paid, so paying it now would send nothing to its payee.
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

    if error is LnurlPayInvoiceMismatchError {
        return t("wallet__payment_request_mismatch")
    }

    if let reason = (error as? AppError)?.paymentFailureReason {
        return PaymentFailureReason.userMessage(for: reason)
    }

    if let refused = error as? PaykitSendRefused {
        return refused.message
    }

    return fallbackMessage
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

    if let refused = error as? PaykitSendRefused {
        return refused.reason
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

    let context: SendFailureContext
    /// Whether it is the payment a subscription started with, which goes on without it.
    var isFirstPayment = false
    let onRetryReady: (Bool) async -> Void

    private var title: String {
        if isFirstPayment {
            return t("subscriptions__first_payment_failed")
        }
        switch context.retryRoute {
        case .confirm:
            let isLightning = !app.paykitUsesUsdt && app.selectedWalletToPayFrom == .lightning
            return t(isLightning ? "wallet__send_instant_failed" : "wallet__send_error_tx_failed")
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

                    BodyMText(
                        isFirstPayment
                            ? t("subscriptions__first_payment_failed_description")
                            : context.message ?? t("wallet__payment_failed_description")
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("SendFailureMessage")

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
                            title: isFirstPayment ? t("wallet__payment_requests_not_now") : t("wallet__send_error_support"),
                            variant: .secondary,
                            isDisabled: wallet.isRetryingLightningPayment
                        ) {
                            if isFirstPayment {
                                sheets.hideSheet(reason: "First subscription payment deferred")
                            } else {
                                contactSupport()
                            }
                        }
                        .accessibilityIdentifier(isFirstPayment ? "NotNow" : "Support")

                        CustomButton(
                            title: isFirstPayment ? t("subscriptions__retry_payment") : t("common__try_again"),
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

    /// The Bitcoin wallet picked before USDT stays selected.
    static func paymentMethod(in app: AppViewModel) -> String {
        app.paykitUsesUsdt ? "usdt" : "\(app.selectedWalletToPayFrom)"
    }

    private func supportMessage() -> String {
        return """
        I need help with a failed send payment.

        Failure type: \(context.failureType)
        Payment method: \(Self.paymentMethod(in: app))
        Routing cache reset attempted: \(context.routingCacheResetAttempted ? "Yes" : "No")

        Payment request: \(context.paymentRequest ?? Self.supportPaymentRequest(in: app))

        Please investigate this payment failure.
        """
    }

    /// The invoice or LNURL of a contact that takes other ways too stays set when one of those is paid.
    static func supportPaymentRequest(in app: AppViewModel) -> String {
        if app.paykitUsesUsdt || app.contactPaymentContext != nil && app.paykitPaymentMethod == .onchain {
            return app.paykitDestination?.value ?? "Unavailable"
        }

        if let invoice = app.scannedLightningInvoice {
            return invoice.bolt11
        }

        if let lnurlPayData = app.lnurlPayData {
            return "LNURL: \(lnurlPayData.uri)"
        }

        return "Unavailable"
    }
}
