import BitkitCore
import SwiftUI

struct SendSuccess: View {
    @EnvironmentObject var activityListViewModel: ActivityListViewModel
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel

    let paymentId: String // The payment hash or txid from the successful payment
    let walletId: String
    let isInitialSubscriptionPayment: Bool
    let isRecoveredPayment: Bool
    /// Says so, because the user may have wanted to make another payment.
    let isEarlierPayment: Bool

    init(
        paymentId: String,
        walletId: String = WalletScope.default,
        isInitialSubscriptionPayment: Bool = false,
        isRecoveredPayment: Bool = false,
        isEarlierPayment: Bool = false
    ) {
        self.paymentId = paymentId
        self.walletId = walletId
        self.isInitialSubscriptionPayment = isInitialSubscriptionPayment
        self.isRecoveredPayment = isRecoveredPayment
        self.isEarlierPayment = isEarlierPayment
    }

    @State private var foundActivity: Activity?

    private var paymentProofKind: PaykitPaymentProofKind {
        app.selectedWalletToPayFrom == .onchain ? .onchain : .lightning
    }

    private var successDisplaySats: Int? {
        Self.displayAmountSats(isRecoveredPayment: isRecoveredPayment, activity: foundActivity, draftAmount: draftAmountSats)
    }

    static func displayAmountSats(isRecoveredPayment: Bool, activity: Activity?, draftAmount: @autoclosure () -> Int?) -> Int? {
        if isRecoveredPayment {
            guard case let .onchain(activity) = activity else { return nil }
            return Int(exactly: activity.value)
        }
        return draftAmount()
    }

    private var draftAmountSats: Int? {
        if let sendAmountSats = wallet.sendAmountSats {
            return Int(sendAmountSats)
        }
        if let lnurlPayData = app.lnurlPayData {
            return Int(lnurlPayData.minSendableSat)
        }
        if let invoice = app.scannedLightningInvoice, invoice.amountSatoshis > 0 {
            return Int(invoice.amountSatoshis)
        }
        if let invoice = app.scannedOnchainInvoice, invoice.amountSatoshis > 0 {
            return Int(invoice.amountSatoshis)
        }
        return nil
    }

    var body: some View {
        Group {
            if isInitialSubscriptionPayment {
                SubscriptionSuccessView(paymentProofKind: paymentProofKind) {
                    sheets.hideSheet(reason: "Initial subscription payment completed")
                }
            } else {
                standardSuccess
            }
        }
        .navigationBarHidden(true)
        .allowSwipeBack(false)
        .sheetBackground()
        .task { await searchForActivity() }
    }

    private var standardSuccess: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                PaymentCelebration(isOnchain: isRecoveredPayment || app.selectedWalletToPayFrom == .onchain, isReceived: false)

                VStack(alignment: .leading, spacing: 0) {
                    SheetHeader(title: t("wallet__send_sent"), showBackButton: false)
                        .accessibilityIdentifier("SendSuccess")

                    if isEarlierPayment {
                        BodySSBText(t("wallet__onchain_earlier_payment"))
                            .accessibilityIdentifier("EarlierOnchainPayment")
                    }

                    if let sats = successDisplaySats {
                        MoneyStack(sats: sats, showSymbol: true)
                    }

                    Spacer()

                    Image("check")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 256, height: 256)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Spacer()

                    HStack(spacing: 16) {
                        CustomButton(
                            title: t("wallet__send_details"),
                            variant: .secondary,
                            isDisabled: foundActivity == nil
                        ) {
                            if let foundActivity {
                                navigation.navigate(.activityDetail(foundActivity))
                            }
                            sheets.hideSheet()
                        }
                        .accessibilityIdentifier("Details")

                        CustomButton(title: t("common__close")) {
                            sheets.hideSheet()
                        }
                        .accessibilityIdentifier("Close")
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func searchForActivity() async {
        do {
            let activity = try await tryNTimes(
                toTry: {
                    try await findActivity()
                },
                times: 12,
                interval: 5
            )

            await applyPendingContactContextIfNeeded()
            let updatedActivity = try? await findActivity()
            foundActivity = updatedActivity ?? activity
        } catch {
            Logger.warn("Could not find activity for payment ID: \(paymentId) after 12 attempts")
        }
    }

    private func findActivity() async throws -> Activity {
        if isRecoveredPayment {
            return try await Self.findRecoveredActivity(paymentId: paymentId, walletId: walletId)
        }
        return try await activityListViewModel.findActivity(byPaymentId: paymentId, walletId: walletId)
    }

    static func findRecoveredActivity(paymentId: String, walletId: String) async throws -> Activity {
        guard let activity = try await CoreService.shared.activity.getOnchainActivityByTxId(txid: paymentId, walletId: walletId) else {
            throw AppError(message: "Activity not found", debugMessage: "Could not find recovered activity for payment ID: \(paymentId)")
        }
        return .onchain(activity)
    }

    private func applyPendingContactContextIfNeeded() async {
        guard let contactPublicKey = app.contactPaymentContext(forPendingPaymentHash: paymentId)?.publicKey else {
            return
        }

        do {
            try await activityListViewModel.setContact(
                contactPublicKey,
                forPaymentId: paymentId,
                walletId: walletId,
                syncLdkPayments: false
            )
            app.consumeContactPaymentContext(forPendingPaymentHash: paymentId)
        } catch {
            Logger.warn("Failed to set pending contact for payment \(paymentId): \(error)", context: "SendSuccess")
        }
    }
}
