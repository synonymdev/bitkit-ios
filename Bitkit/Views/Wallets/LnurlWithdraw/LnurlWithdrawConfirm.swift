import SwiftUI

struct LnurlWithdrawConfirm: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    let onFailure: (UInt64) -> Void
    @State private var isLoading = false
    /// Closing the sheet clears the withdrawal while this screen still renders, so it keeps the amount it showed.
    @State private var shownAmountSats: UInt64 = 0

    var displayAmountSats: UInt64 {
        guard let withdraw = app.lnurlWithdrawData else { return shownAmountSats }
        if withdraw.isFixedAmount {
            return withdraw.minWithdrawableSat
        }
        return wallet.lnurlWithdrawAmount ?? 0
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("wallet__lnurl_w_title"), showBackButton: true)

            MoneyStack(sats: Int(displayAmountSats), showSymbol: true, testIdPrefix: "WithdrawAmount")
                .padding(.top, 16)
                .padding(.bottom, 42)
                .onAppear { shownAmountSats = displayAmountSats }

            BodyMText(t("wallet__lnurl_w_text"))
                .frame(maxWidth: .infinity, alignment: .leading)

            Spacer()

            Image("transfer-figure")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: UIScreen.main.bounds.width * 0.8)
                .frame(maxHeight: 256)

            Spacer()

            CustomButton(title: t("wallet__lnurl_w_button"), isLoading: isLoading) {
                performWithdraw()
            }
            .accessibilityIdentifier("WithdrawConfirmButton")
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .sheetBackground()
    }

    /// Closes the sheet the withdrawal started from. A Send opened after the payer dismissed it is a new presentation, so
    /// a late callback cannot close it.
    static func hideOriginatingSheet(_ sheets: SheetViewModel, presentationID: UUID?) {
        guard let presentationID else { return }
        sheets.hideSheetIfActive(presentationID: presentationID, reason: "LNURL withdraw completed")
    }

    private func performWithdraw() {
        isLoading = true
        let presentationID = sheets.activeSheetConfiguration?.presentationID

        Task {
            do {
                guard let withdrawData = app.lnurlWithdrawData else {
                    throw NSError(domain: "LNURL", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing LNURL withdraw data"])
                }

                let invoice: String = if withdrawData.isFixedAmount {
                    try await wallet.createInvoiceMsats(
                        amountMsats: withdrawData.maxWithdrawable,
                        note: withdrawData.defaultDescription,
                        expirySecs: 3600
                    )
                } else {
                    try await wallet.createInvoice(
                        amountSats: displayAmountSats,
                        note: withdrawData.defaultDescription,
                        expirySecs: 3600
                    )
                }

                // Perform the LNURL withdraw
                try await LnurlHelper.handleLnurlWithdraw(
                    params: withdrawData,
                    invoice: invoice
                )

                await MainActor.run {
                    app.toast(
                        type: .info,
                        title: t("other__lnurl_withdr_success_title"),
                        description: t("other__lnurl_withdr_success_msg")
                    )
                    isLoading = false
                    Self.hideOriginatingSheet(sheets, presentationID: presentationID)
                }

            } catch {
                await MainActor.run {
                    onFailure(displayAmountSats)
                    isLoading = false
                }
            }
        }
    }
}
