import SwiftUI

/// What the user can enter on the amount screen of a transfer from savings.
struct SpendingAmountLimit: Equatable {
    /// What arrives when all savings are sent. Nil until it is known, and when there is no price for that.
    private(set) var maximumSats: UInt64?
    private var hasFailed = false

    mutating func calculated(_ sats: UInt64) {
        maximumSats = sats
        hasFailed = false
    }

    /// A send of everything has no price, as with too many coins for one transaction. A smaller amount can still have one,
    /// which Continue asks for.
    mutating func failed() {
        maximumSats = nil
        hasFailed = true
    }

    /// Nil until the maximum was asked for.
    func limitSats(spendableSats: Int) -> UInt64? {
        maximumSats ?? (hasFailed ? UInt64(max(0, spendableSats)) : nil)
    }

    func allows(_ amountSats: UInt64, spendableSats: Int) -> Bool {
        guard let limit = limitSats(spendableSats: spendableSats) else { return false }
        return amountSats > 0 && amountSats <= limit
    }

    /// Whether the amount is sent as everything that savings hold.
    func isMaximum(_ amountSats: UInt64) -> Bool {
        maximumSats.map { amountSats >= $0 } ?? false
    }
}

struct SpendingAmount: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(SparkTransferFlow.self) private var flow

    @ObservedObject private var onchain = OnchainReadinessSource.shared
    @State private var amountViewModel = AmountInputViewModel()
    @State private var isCalculatingMax = true
    @State private var limit = SpendingAmountLimit()
    @State private var maxAttempt = 0
    @State private var isPricing = false

    private var amountSats: UInt64 {
        amountViewModel.amountSats
    }

    private var isValidAmount: Bool {
        limit.allows(amountSats, spendableSats: wallet.spendableOnchainBalanceSats)
    }

    private var limitSats: UInt64? {
        limit.limitSats(spendableSats: wallet.spendableOnchainBalanceSats)
    }

    /// Inputs the max depends on: a new balance or a retry restarts the calculation.
    private struct MaxCalcInputs: Equatable {
        let isRefused: Bool
        let spendableOnchainBalanceSats: Int
        let attempt: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationBar(title: t("lightning__transfer__nav_title"))
                .padding(.bottom, 16)

            DisplayText(t("lightning__spending_amount__title"), accentColor: .purpleAccent)
                .fixedSize(horizontal: false, vertical: true)

            NumberPadTextField(
                viewModel: amountViewModel,
                showConversion: false,
                testIdentifier: "SpendingAmountNumberField"
            )
            .onTapGesture {
                amountViewModel.togglePrimaryDisplay(currency: currency)
            }
            .padding(.top, 32)

            HStack(alignment: .bottom) {
                availableAmount

                Spacer()

                actionButtons
            }
            .padding(.top, 32)
            .padding(.bottom, 16)

            SavingsNotReadyNote()

            Divider()

            Spacer()

            NumberPad(
                type: amountViewModel.getNumberPadType(currency: currency),
                errorKey: amountViewModel.errorKey,
                isDisabled: isCalculatingMax || limitSats == nil || onchain.current.sendRefusal != nil
            ) { key in
                amountViewModel.handleNumberPadInput(key, currency: currency)
            }

            CustomButton(
                title: t("common__continue"),
                isDisabled: !isValidAmount,
                isLoading: isPricing
            ) {
                await onContinue()
            }
            .accessibilityIdentifier("SpendingAmountContinue")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SpendingAmount")
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .bottomSafeAreaPadding()
        .offlineOverlay(title: t("lightning__transfer__nav_title"))
        .onAppear { flow.beginIfBroadcast() }
        .task(id: MaxCalcInputs(
            isRefused: onchain.current.sendRefusal != nil,
            spendableOnchainBalanceSats: wallet.spendableOnchainBalanceSats,
            attempt: maxAttempt
        )) {
            isCalculatingMax = true
            await calculateMaxTransferAmount()
            if !Task.isCancelled {
                isCalculatingMax = false
            }
        }
        // The confirm screen's fees switch the display unit, so the kept amount follows it on the way back.
        .onAppear { amountViewModel.refreshDisplay(currency: currency) }
        .onChange(of: limitSats) { updateInputCap() }
        .onChange(of: amountViewModel.maxExceededCount) { onMaxExceeded() }
    }

    @ViewBuilder
    private var availableAmount: some View {
        if isCalculatingMax {
            HStack(spacing: 4) {
                CaptionMText(t("wallet__send_available"))
                ProgressView()
                    .scaleEffect(0.7)
            }
        } else if let max = limit.maximumSats {
            AvailableAmount(
                label: t("wallet__send_available"),
                amount: Int(max),
                testIdentifier: "SpendingAmountAvailable"
            )
        } else {
            Button {
                maxAttempt += 1
            } label: {
                CaptionMText(t("lightning__spending_amount__error_fee"), textColor: .redAccent)
                    .multilineTextAlignment(.leading)
            }
            .accessibilityIdentifier("SpendingAmountRetry")
        }
    }

    private func updateInputCap() {
        amountViewModel.maxAmountOverride = limitSats
    }

    private func onMaxExceeded() {
        if let limitSats {
            amountViewModel.updateFromSats(limitSats, currency: currency)
        }
        app.toast(
            type: .warning,
            title: t("lightning__spending_amount__error_max__title"),
            description: t(
                "lightning__spending_amount__error_max__description",
                variables: ["amount": CurrencyFormatter.formatSats(limitSats ?? 0)]
            ),
            visibilityTime: Toast.visibilityTimeShort,
            accessibilityIdentifier: "SpendingAmountExceededToast"
        )
    }

    private var actionButtons: some View {
        HStack(spacing: 8) {
            NumberPadActionButton(
                text: currency.primaryDisplay == .bitcoin ? "Bitcoin" : currency.selectedCurrency,
                imageName: "arrow-up-down"
            ) {
                withAnimation {
                    amountViewModel.togglePrimaryDisplay(currency: currency)
                }
            }

            NumberPadActionButton(text: t("lightning__spending_amount__quarter")) {
                guard let cap = limitSats else { return }
                let quarter = UInt64(max(0, wallet.spendableOnchainBalanceSats)) / 4
                amountViewModel.updateFromSats(min(quarter, cap), currency: currency)
            }
            .disabled(limitSats == nil)
            .accessibilityIdentifier("SpendingAmountQuarter")

            NumberPadActionButton(text: t("common__max")) {
                guard let max = limit.maximumSats else { return }
                amountViewModel.updateFromSats(max, currency: currency)
            }
            .disabled(limit.maximumSats == nil)
            .accessibilityIdentifier("SpendingAmountMax")
        }
    }

    /// Prices the transfer first, so an amount below the claim minimum stays here with a toast, as on Android.
    private func onContinue() async {
        guard isValidAmount, !isPricing else { return }
        flow.start(amountSats: amountSats, isMaxAmount: limit.isMaximum(amountSats))
        isPricing = true
        defer { isPricing = false }
        let shownPath = navigation.path
        if let quote = await flow.refreshQuote(wallet: wallet, feeEstimatesManager: feeEstimatesManager), !quote.coversClaimFee {
            if navigation.path == shownPath {
                app.toastBelowClaimFee(quote)
            }
            return
        }
        // Back while the quote was loading leaves this screen, so the transfer stays closed.
        navigation.navigate(.spendingConfirm, from: shownPath)
    }

    /// The most savings can send to the Spark deposit address after the fast-rate network fee for sending all of it.
    private func calculateMaxTransferAmount() async {
        guard onchain.current.sendRefusal == nil, wallet.spendableOnchainBalanceSats > 0 else {
            limit.calculated(0)
            return
        }
        do {
            let address = try await SparkManager.shared.depositAddress()
            guard let feeRates = await feeEstimatesManager.getEstimates(refresh: false) else {
                throw AppError(message: t("lightning__spending_amount__error_fee"), debugMessage: "No fee estimates")
            }
            let rate = TransactionSpeed.fast.getFeeRate(from: feeRates)
            let max = try await wallet.calculateMaxSendableAmount(address: address, satsPerVByte: rate)
            guard !Task.isCancelled else { return }
            limit.calculated(max)
        } catch {
            Logger.warn("Failed to estimate the most a transfer to spending can send: \(error)", context: "SpendingAmount")
            guard !Task.isCancelled else { return }
            limit.failed()
        }
    }
}

#Preview {
    NavigationStack {
        SpendingAmount()
            .environmentObject(AppViewModel())
            .environmentObject(CurrencyViewModel())
            .environmentObject(FeeEstimatesManager())
            .environmentObject(NavigationViewModel())
            .environmentObject(WalletViewModel())
            .environment(SparkTransferFlow())
    }
    .preferredColorScheme(.dark)
}
