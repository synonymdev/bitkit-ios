import SwiftUI

struct SendFeeCustom: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager

    @Binding var navigationPath: [SendRoute]
    let hwSend: HwSendCoordinator

    @State private var feeRate: UInt32 = 1
    @State private var maxFee: UInt32 = 999
    @State private var minFee: UInt32 = 1
    @State private var transactionFee: UInt64 = 0
    @State private var isPresetSelected = true

    private var isValid: Bool {
        return feeRate != 0
    }

    private var totalFeeText: String {
        if let fiatAmount = currency.convert(sats: transactionFee) {
            return t(
                "wallet__send_fee_total_fiat",
                variables: [
                    "feeSats": String(transactionFee),
                    "fiatSymbol": fiatAmount.symbol,
                    "fiatFormatted": fiatAmount.formatted,
                ]
            )
        } else {
            return t("wallet__send_fee_total", variables: ["feeSats": String(transactionFee)])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__send_fee_custom"), showBackButton: true)

            VStack(alignment: .leading, spacing: 0) {
                CaptionMText(t("common__sat_vbyte"))
                    .padding(.bottom, 16)

                MoneyText(sats: Int(feeRate), symbol: true, color: feeRate == 0 ? .textSecondary : .textPrimary, fillsWidth: false)
                    .presetSelection(isPresetSelected)
                    .padding(.bottom, 16)

                if isValid {
                    BodyMText(totalFeeText)
                        .padding(.bottom, 32)
                }

                Spacer()

                NumberPad { key in
                    handleNumberPadInput(key)
                }

                CustomButton(title: t("common__continue")) {
                    onContinue()
                }
                .padding(.top, 16)
            }
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .sheetBackground()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await loadFeeLimits()
            await initializeFee()
        }
    }

    private func loadFeeLimits() async {
        let limits = await wallet.getFeeLimits()
        minFee = limits.minFee
        maxFee = limits.maxFee
    }

    private func initializeFee() async {
        if case let .custom(rate) = wallet.selectedSpeed {
            feeRate = rate
        } else if case let .custom(rate) = settings.defaultTransactionSpeed {
            feeRate = rate
        } else if let estimates = feeEstimatesManager.estimates {
            feeRate = estimates.slow
        } else {
            feeRate = 1
        }
        isPresetSelected = feeRate > 0

        // Calculate the initial fee
        await calculateTransactionFee()
    }

    private func calculateTransactionFee() async {
        guard feeRate > 0 else {
            transactionFee = 0
            return
        }

        // The sheet can close, taking the payment with it, while this page is still loading
        guard let address = app.scannedOnchainInvoice?.address, let amountSats = app.onchainAmountSats(wallet.sendAmountSats)
        else { return }

        do {
            let fee = if let walletId = hwSend.walletId {
                try await hwWalletManager.estimateOfflineFundingMiningFee(
                    walletId: walletId,
                    address: address,
                    sats: amountSats,
                    satsPerVByte: UInt64(feeRate)
                )
            } else {
                try await wallet.calculateTotalFee(
                    address: address,
                    amountSats: amountSats,
                    satsPerVByte: feeRate,
                    utxosToSpend: wallet.selectedUtxos
                )
            }

            await MainActor.run {
                transactionFee = fee
            }
        } catch {
            Logger.error("Failed to calculate actual fee: \(error)")
            // Fall back to estimated calculation
            await MainActor.run {
                let estimatedTxSize: UInt64 = 250 // vbytes - typical transaction size
                transactionFee = UInt64(feeRate) * estimatedTxSize
            }
        }
    }

    private func handleNumberPadInput(_ key: String) {
        feeRate = customFeeRate(after: key, from: feeRate, replacing: isPresetSelected)
        isPresetSelected = false

        // Recalculate the transaction fee when fee rate changes
        Task {
            await calculateTransactionFee()
        }
    }

    private func validateFeeRate() -> Bool {
        if feeRate > maxFee {
            app.toast(
                type: .info,
                title: t("wallet__max_possible_fee_rate"),
                description: t("wallet__max_possible_fee_rate_msg")
            )
            return false
        }

        if feeRate < minFee {
            app.toast(
                type: .info,
                title: t("wallet__min_possible_fee_rate"),
                description: t("wallet__min_possible_fee_rate_msg")
            )
            return false
        }

        return true
    }

    private func onContinue() {
        if !validateFeeRate() {
            return
        }

        let speed = TransactionSpeed.custom(satsPerVByte: feeRate)
        let choice = wallet.beginFeeRateChoice(speed)

        // Set the custom fee rate
        Task {
            do {
                // A rate that lands after a later choice or for an earlier payment is dropped, and so is its navigation.
                try await wallet.setFeeRate(speed: speed) { wallet.isCurrentFeeRateChoice(choice, speed: speed) }
                wallet.keepFeeRateChoice(choice, speed: speed)
                app.payOnchain(from: wallet)
                if navigationPath.last == .feeCustom {
                    navigationPath.removeLast()
                }
                await refreshHardwareMaxIfNeeded()
            } catch is CancellationError {
                return
            } catch {
                wallet.dropFeeRateChoice(choice, speed: speed)
                Logger.error("Failed to set custom fee rate: \(error)")
                app.toast(
                    type: .warning,
                    title: t("wallet__send_fee_error"),
                    description: error.localizedDescription
                )
            }
        }
    }

    private func refreshHardwareMaxIfNeeded() async {
        guard hwSend.isActive,
              let address = app.scannedOnchainInvoice?.address,
              let selectedFeeRate = wallet.selectedFeeRateSatsPerVByte
        else {
            return
        }
        await hwSend.refreshAvailable(
            manager: hwWalletManager,
            destinationAddress: address,
            satsPerVByte: UInt64(selectedFeeRate)
        )
        if wallet.isMaxAmountSend {
            wallet.sendAmountSats = hwSend.availableSats
        }
    }
}

/// Next custom fee rate after a number pad key; while the preset is selected, a digit replaces it and delete clears it.
func customFeeRate(after key: String, from rate: UInt32, replacing: Bool) -> UInt32 {
    let current = replacing || rate == 0 ? "" : String(rate)
    if key == "delete" {
        return UInt32(current.dropLast()) ?? 0
    }
    // Limit to 3 digits (max 999 sat/vB)
    let next = current + key
    return next.count <= 3 ? UInt32(next) ?? rate : rate
}

extension View {
    /// Highlights a preset fee as selected text, so the user sees the next key replaces it.
    func presetSelection(_ selected: Bool) -> some View {
        background(selected ? Color.brand32 : .clear, in: RoundedRectangle(cornerRadius: 4))
    }
}
