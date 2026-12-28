import SwiftUI

struct LnurlPayAmount: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var wallet: WalletViewModel

    @Binding var navigationPath: [SendRoute]

    @State private var amountViewModel: AmountInputViewModel
    @State private var continuing: SendAmountContinue

    init(navigationPath: Binding<[SendRoute]>, amountViewModel: AmountInputViewModel? = nil, continuing: SendAmountContinue? = nil) {
        _navigationPath = navigationPath
        _amountViewModel = State(initialValue: amountViewModel ?? AmountInputViewModel())
        _continuing = State(initialValue: continuing ?? SendAmountContinue())
    }

    var maxAmount: UInt64 {
        // TODO: subtract fee
        guard let data = app.lnurlPayData else { return 0 }
        // One payment goes over one rail, so the larger rail balance caps it.
        return min(data.maxSendableSat, UInt64(wallet.maxSendLightningSats))
    }

    var amount: UInt64 {
        amountViewModel.amountSats
    }

    var isValid: Bool {
        app.lnurlPayData != nil && amount >= 0 && amount <= maxAmount
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(
                title: t("wallet__lnurl_p_title"),
                showBackButton: true,
                action: AnyView(SendContactHeaderAvatar())
            )

            VStack(alignment: .leading, spacing: 0) {
                NumberPadTextField(viewModel: amountViewModel, testIdentifier: "SendNumberField")
                    .onTapGesture {
                        amountViewModel.togglePrimaryDisplay(currency: currency)
                    }
                    .padding(.vertical, 16)

                Spacer()

                HStack(alignment: .bottom) {
                    AvailableAmount(label: t("wallet__send_available_spending"), amount: wallet.maxSendLightningSats)
                        .onTapGesture {
                            amountViewModel.updateFromSats(UInt64(wallet.maxSendLightningSats), currency: currency)
                        }

                    Spacer()

                    NumberPadActionButton(text: t("common__max"), color: .brandAccent) {
                        amountViewModel.updateFromSats(maxAmount, currency: currency)
                    }

                    NumberPadActionButton(
                        text: currency.primaryDisplay == .bitcoin ? "Bitcoin" : currency.selectedCurrency,
                        imageName: "arrow-up-down",
                        color: .brandAccent
                    ) {
                        withAnimation {
                            amountViewModel.togglePrimaryDisplay(currency: currency)
                        }
                    }
                }
                .padding(.bottom, 12)

                Divider()

                NumberPad(
                    type: amountViewModel.getNumberPadType(currency: currency),
                    errorKey: amountViewModel.errorKey
                ) { key in
                    amountViewModel.handleNumberPadInput(key, currency: currency)
                }

                CustomButton(title: t("common__continue"), isDisabled: !isValid, isLoading: continuing.isRunning) {
                    await continuing.run(onContinue)
                }
                .accessibilityIdentifier("ContinueAmount")
            }
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .sheetBackground()
        .onChange(of: amount) { continuing.endQuote(app) }
        .onChange(of: maxAmount, initial: true) { updateInputCap() }
        .onChange(of: amountViewModel.maxExceededCount) { showMaxExceededToast() }
    }

    private func updateInputCap() {
        amountViewModel.maxAmountOverride = maxAmount > 0 ? maxAmount : nil
    }

    private func showMaxExceededToast() {
        guard let data = app.lnurlPayData else { return }
        // The cap is min(invoice max, spending balance); word the message for whichever bound is hit.
        let isInvoiceCapped = data.maxSendableSat < UInt64(wallet.maxSendLightningSats)

        app.toast(
            type: .warning,
            title: t(isInvoiceCapped ? "wallet__lnurl_pay__error_max__title" : "wallet__send_amount_exceeded__title"),
            description: t(isInvoiceCapped ? "wallet__lnurl_pay__error_max__description" : "wallet__send_amount_exceeded__description"),
            visibilityTime: Toast.visibilityTimeShort,
            accessibilityIdentifier: "SendAmountExceededToast"
        )
    }

    private func onContinue() async {
        guard let data = app.lnurlPayData else { return }
        let minSendableSats = max(1, data.minSendableSat)

        if amount < minSendableSats {
            app.toast(
                type: .error, title: t("wallet__lnurl_pay__error_min__title"),
                description: t("wallet__lnurl_pay__error_min__description", variables: ["amount": "\(minSendableSats)"]),
                accessibilityIdentifier: "LnurlPayAmountTooLowToast"
            )
            return
        }

        let entered = amount
        let path = navigationPath
        let isCurrent = { app.lnurlPayData != nil && amount == entered && navigationPath == path }
        // Also what the contact's new review starts from, when it no longer takes an LNURL.
        wallet.sendAmountSats = entered
        do {
            _ = try await continuing.quote { try await app.previewContactPayment(PaykitAmount(asset: .btc, atomic: entered)) }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent() else { return }
            PaymentNavigationHelper.tellContactNotOpened(.error, AppViewModel.toastDescription(for: error), in: app)
            return
        }
        guard isCurrent() else { return }
        navigationPath.append(.lnurlPayConfirm)
    }
}
