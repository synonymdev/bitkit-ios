import BitkitCore
import SwiftUI

struct SendFeeRate: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager

    @Binding var navigationPath: [SendRoute]
    let hwSend: HwSendCoordinator

    @State private var transactionFees: [TransactionSpeed: UInt64] = [:]
    /// The most savings, or the coins the user picked, can send at each speed.
    @State private var maximums: [TransactionSpeed: UInt64] = [:]

    /// Both on-chain and Lightning options exist and the user can pay from either (BIP21 / unified invoice).
    private var canSwitchWallet: Bool {
        guard !hwSend.isActive, app.scannedOnchainInvoice != nil, app.scannedLightningInvoice != nil else { return false }
        let amount = wallet.sendAmountSats ?? app.scannedOnchainInvoice?.amountSatoshis ?? 0
        return wallet.canSwitchWalletForUnifiedInvoice(amountSats: amount)
    }

    private var currentCustomFeeRate: UInt32 {
        if case let .custom(rate) = wallet.selectedSpeed {
            return rate
        }
        if case let .custom(rate) = settings.defaultTransactionSpeed {
            return rate
        }
        if let estimates = feeEstimatesManager.estimates {
            return estimates.slow
        }
        return 1
    }

    private func getFee(for speed: TransactionSpeed) -> UInt64 {
        return transactionFees[speed] ?? 0
    }

    private func isDisabled(for speed: TransactionSpeed) -> Bool {
        guard let amount = wallet.sendAmountSats else { return true }

        guard wallet.selectedSpeed != speed else { return false }
        return !Self.covers(
            amountSats: amount,
            feeSats: transactionFees[speed],
            maximumSats: hwSend.isActive ? nil : maximums[speed],
            balanceSats: hwSend.walletId.map { hwWalletManager.fundingBalance(walletId: $0) }
                ?? UInt64(clamping: wallet.spendableOnchainBalanceSats)
        )
    }

    /// The fee of a payment that could not be priced: unknown for savings, never a guess. A hardware wallet has the estimate
    /// of a typical transaction.
    static func feeWithoutPrice(satsPerVByte: UInt32, isHardwarePayment: Bool) -> UInt64? {
        isHardwarePayment ? UInt64(satsPerVByte) * 250 : nil
    }

    /// Whether the balance can pay the amount at a speed. Without a known maximum or fee the balance alone counts, and the
    /// payment's own price decides later.
    static func covers(amountSats: UInt64, feeSats: UInt64?, maximumSats: UInt64?, balanceSats: UInt64) -> Bool {
        if let maximumSats {
            return amountSats <= maximumSats
        }
        return amountSats.saturatingAdd(feeSats ?? 0) <= balanceSats
    }

    private func selectFee(_ speed: TransactionSpeed) {
        let choice = wallet.beginFeeRateChoice(speed)

        Task { @MainActor in
            do {
                if speed == .instant {
                    app.selectedWalletToPayFrom = .lightning
                    navigationPath.removeLast()
                } else {
                    // A rate that lands after a later choice or for an earlier payment is dropped, and so is its navigation.
                    try await wallet.setFeeRate(speed: speed) { wallet.isCurrentFeeRateChoice(choice, speed: speed) }
                    app.selectedWalletToPayFrom = .onchain
                    if navigationPath.last == .feeRate {
                        navigationPath.removeLast()
                    }
                    await refreshHardwareMaxIfNeeded()
                }
            } catch is CancellationError {
                return
            } catch {
                Logger.error("Error setting fee rate: \(error)", context: "SendFeeRate")
            }
        }
    }

    /// Tier-based range for custom fee (e.g. "10–20 min") from current estimates.
    private var customFeeRangeOverride: String {
        TransactionSpeed.getFeeTierLocalized(
            feeRate: UInt64(currentCustomFeeRate),
            feeEstimates: feeEstimatesManager.estimates,
            variant: .range
        )
    }

    private func loadFeeEstimates() async {
        await feeEstimatesManager.getEstimates()
        await calculateTransactionFees()
    }

    private func calculateTransactionFees() async {
        guard let estimates = feeEstimatesManager.estimates,
              let address = app.scannedOnchainInvoice?.address,
              let amountSats = wallet.sendAmountSats
        else {
            return
        }

        let speeds: [TransactionSpeed] = [.fast, .normal, .slow, .custom(satsPerVByte: currentCustomFeeRate)]
        var newFees: [TransactionSpeed: UInt64] = [:]
        var newMaximums: [TransactionSpeed: UInt64] = [:]

        for speed in speeds {
            let feeRate = speed.getFeeRate(from: estimates)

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
                        utxosToSpend: wallet.coins(atRate: feeRate, algorithm: settings.coinSelectionAlgorithm, payment: app.newOnchainPayment)
                    )
                }
                newFees[speed] = fee
            } catch {
                Logger.error("Error calculating fee for \(speed): \(error)", context: "SendFeeRate")
                newFees[speed] = Self.feeWithoutPrice(satsPerVByte: feeRate, isHardwarePayment: hwSend.isActive)
            }
            if !hwSend.isActive {
                newMaximums[speed] = try? await wallet.quoteSendAll(
                    address: address, satsPerVByte: feeRate, coins: wallet.coinsLimitingTheSend(settings.coinSelectionMethod)
                ).recipientAmountSats
            }
        }

        await MainActor.run {
            transactionFees = newFees
            maximums = newMaximums
        }
    }

    private func refreshHardwareMaxIfNeeded() async {
        guard hwSend.isActive,
              let address = app.scannedOnchainInvoice?.address,
              let feeRate = wallet.selectedFeeRateSatsPerVByte
        else {
            return
        }
        await hwSend.refreshAvailable(
            manager: hwWalletManager,
            destinationAddress: address,
            satsPerVByte: UInt64(feeRate)
        )
        if wallet.isMaxAmountSend {
            wallet.sendAmountSats = hwSend.availableSats
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__send_fee_speed"), showBackButton: true)
                .padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 0) {
                CaptionMText(t("wallet__send_fee_and_speed"))
                    .padding(.bottom, 16)
                    .padding(.horizontal, 16)

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        if canSwitchWallet {
                            FeeItem(
                                speed: .instant,
                                amount: wallet.routingFeeEstimateSats,
                                isSelected: wallet.selectedSpeed == .instant,
                                isDisabled: false
                            ) {
                                selectFee(.instant)
                            }
                        }

                        FeeItem(
                            speed: .fast,
                            amount: getFee(for: .fast),
                            isSelected: wallet.selectedSpeed == .fast,
                            isDisabled: isDisabled(for: .fast)
                        ) {
                            selectFee(.fast)
                        }

                        FeeItem(
                            speed: .normal,
                            amount: getFee(for: .normal),
                            isSelected: wallet.selectedSpeed == .normal,
                            isDisabled: isDisabled(for: .normal)
                        ) {
                            selectFee(.normal)
                        }

                        FeeItem(
                            speed: .slow,
                            amount: getFee(for: .slow),
                            isSelected: wallet.selectedSpeed == .slow,
                            isDisabled: isDisabled(for: .slow)
                        ) {
                            selectFee(.slow)
                        }

                        FeeItem(
                            speed: .custom(satsPerVByte: currentCustomFeeRate),
                            amount: getFee(for: .custom(satsPerVByte: currentCustomFeeRate)),
                            isSelected: wallet.selectedSpeed == .custom(satsPerVByte: currentCustomFeeRate),
                            isDisabled: isDisabled(for: .custom(satsPerVByte: currentCustomFeeRate)),
                            rangeOverride: customFeeRangeOverride
                        ) {
                            navigationPath.append(.feeCustom)
                        }
                    }
                }

                Spacer()

                CustomButton(title: t("common__continue")) {
                    navigationPath.removeLast()
                }
                .padding(.horizontal, 16)
            }
        }
        .navigationBarHidden(true)
        .sheetBackground()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { @MainActor in
            if app.selectedWalletToPayFrom == .lightning, canSwitchWallet {
                wallet.selectedSpeed = .instant
            }
            await loadFeeEstimates()
        }
        .onChange(of: wallet.selectedFeeRateSatsPerVByte) {
            Task {
                await calculateTransactionFees()
            }
        }
    }
}
