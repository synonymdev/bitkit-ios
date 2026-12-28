import BitkitCore
import SwiftUI

struct BoostConfig {
    let onchainActivity: OnchainActivity
}

struct BoostSheetItem: SheetItem, Equatable {
    let id: SheetID = .boost
    let size: SheetSize = .small
    let onchainActivity: OnchainActivity

    static func == (lhs: BoostSheetItem, rhs: BoostSheetItem) -> Bool {
        return lhs.onchainActivity.id == rhs.onchainActivity.id
    }
}

struct BoostSheet: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var wallet: WalletViewModel
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var activityList: ActivityListViewModel
    @EnvironmentObject private var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject private var navigation: NavigationViewModel
    let config: BoostSheetItem
    @ObservedObject private var onchain = OnchainReadinessSource.shared

    @State private var fee: BoostFee
    @State private var fetchingFees = false

    init(config: BoostSheetItem) {
        self.config = config
        _fee = State(initialValue: BoostFee(activity: config.onchainActivity))
    }

    private var onchainActivity: OnchainActivity {
        config.onchainActivity
    }

    private var isIncoming: Bool {
        onchainActivity.txType == .received
    }

    private var fiatFeeString: String {
        guard fee.totalSats > 0,
              let converted = currency.convert(sats: fee.totalSats)
        else {
            return ""
        }
        return converted.formattedWithSymbol(withSpace: true)
    }

    var body: some View {
        Sheet(id: .boost, data: config) {
            VStack(alignment: .leading, spacing: 0) {
                SheetHeader(title: t("wallet__boost_title"))

                VStack(alignment: .leading, spacing: 16) {
                    BodySText(t("wallet__boost_fee_recomended"))

                    // Fee display section
                    if fee.edited != nil {
                        // Edit mode UI
                        VStack(spacing: 16) {
                            HStack {
                                Button(action: { fee.lower() }) {
                                    ZStack {
                                        Image(systemName: "minus")
                                            .font(.system(size: 16, weight: .medium))
                                            .foregroundColor(fee.canLower ? Color.redAccent : .gray)
                                    }
                                    .frame(width: 32, height: 32)
                                    .background(fee.canLower ? Color.red16 : Color.gray6)
                                    .cornerRadius(200)
                                }
                                .disabled(!fee.canLower)
                                .accessibilityIdentifier("Minus")

                                Spacer()

                                VStack(spacing: 4) {
                                    BodySSBText("₿ \(fee.rate)/vbyte")
                                    if fee.rate > 0 {
                                        HStack(spacing: 6) {
                                            MoneyText(
                                                sats: Int(fee.totalSats),
                                                size: .bodySSB,
                                                symbol: true,
                                                color: Color.textSecondary
                                            )

                                            BodySSBText(
                                                TransactionSpeed.getFeeTierLocalized(
                                                    feeRate: UInt64(fee.rate),
                                                    feeEstimates: feeEstimatesManager.estimates,
                                                    variant: .description
                                                ),
                                                textColor: .textSecondary
                                            )
                                        }
                                    }
                                }

                                Spacer()

                                Button(action: { fee.raise() }) {
                                    ZStack {
                                        Image(systemName: "plus")
                                            .font(.system(size: 16, weight: .medium))
                                            .foregroundColor(fee.canRaise ? Color.greenAccent : .gray)
                                    }
                                    .frame(width: 32, height: 32)
                                    .background(fee.canRaise ? Color.green16 : Color.gray6)
                                    .cornerRadius(200)
                                }
                                .disabled(!fee.canRaise)
                                .accessibilityIdentifier("Plus")
                            }

                            CustomButton(title: "Use Suggested Fee", variant: .secondary, size: .small) {
                                fee.useRecommended()
                            }
                            .accessibilityIdentifier("RecommendedFeeButton")
                        }
                        .padding(.vertical, 12)
                        .cornerRadius(12)
                    } else {
                        // Normal display mode
                        HStack {
                            Image("timer-alt")
                                .resizable()
                                .frame(width: 24, height: 24)
                                .foregroundColor(.yellowAccent)

                            VStack(alignment: .leading, spacing: 2) {
                                BodyMSBText(t("wallet__boost"), textColor: .textPrimary)
                                BodySSBText(TransactionSpeed.fast.description, textColor: .textSecondary)
                            }

                            Spacer()

                            Button(action: { fee.edit() }) {
                                HStack(spacing: 8) {
                                    VStack(alignment: .trailing, spacing: 2) {
                                        if fee.recommended != nil {
                                            HStack(spacing: 2) {
                                                BodySSBText("₿ \(fee.totalSats)")

                                                if !fetchingFees {
                                                    Image("pencil")
                                                        .resizable()
                                                        .frame(width: 16, height: 16)
                                                        .foregroundColor(.textPrimary)
                                                }
                                            }
                                        } else if fetchingFees {
                                            ProgressView()
                                                .scaleEffect(0.8)
                                        } else {
                                            BodySSBText("--")
                                        }

                                        BodySSBText(fiatFeeString, textColor: .textSecondary)
                                    }
                                }
                            }
                            .buttonStyle(PlainButtonStyle())
                            .disabled(fee.recommended == nil || fetchingFees)
                            .accessibilityIdentifier("CustomFeeButton")
                        }
                        .padding(.vertical, 12)
                        .cornerRadius(12)
                    }
                }

                Spacer()

                SwipeButton(title: t("wallet__boost_swipe"), accentColor: .yellowAccent) {
                    try await performBoost()
                }
            }
            .padding(.horizontal, 16)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(isIncoming ? "CPFPBoost" : "RBFBoost")
        }
        .task {
            await fetchFeeRate()
        }
    }

    private func fetchFeeRate() async {
        fetchingFees = true
        defer { fetchingFees = false }
        do {
            try await wallet.setFeeRate(speed: .fast)
            let rate = try await BoostFee.recommendation(
                for: onchainActivity, fastRate: wallet.selectedFeeRateSatsPerVByte, wallet: OnchainWallets.sending
            )
            fee.recommend(rate)
            Logger.info("Recommended fee rate for the boost: \(fee.rate) sat/vB, calculated: \(rate)", context: "BoostSheet.fetchFeeRate")
        } catch {
            // The sheet was closed: there is nobody to tell
            guard !Task.isCancelled else { return }
            Logger.error("Failed to fetch fee rate for boost: \(error)", context: "BoostSheet.fetchFeeRate")
            app.toast(
                type: .error,
                title: t("common__error"),
                description: t("wallet__boost_fee_error")
            )
        }
    }

    /// The boost is over, whatever becomes of the refresh: "failed" would have the user pay the fee again.
    static func boost(
        _ boost: () async throws -> OnchainSendOutcome, refresh: () async throws -> Void
    ) async throws -> OnchainSendOutcome {
        let outcome = try await boost()
        Logger.info("Boost transaction outcome: \(outcome)", context: "BoostSheet.boost")
        do {
            try await refresh()
        } catch {
            Logger.warn("Failed to sync after a boost: \(error)", context: "BoostSheet.boost")
        }
        return outcome
    }

    private func performBoost() async throws {
        Logger.info("Starting boost transaction", context: "BoostSheet.performBoost")
        Logger.debug(
            "Transaction details - ID: \(onchainActivity.txId), Type: \(onchainActivity.txType), IsIncoming: \(isIncoming)",
            context: "BoostSheet.performBoost"
        )

        let feeRateToUse = fee.rate
        guard feeRateToUse > 0 else {
            Logger.error("Fee rate not set or invalid when attempting boost: \(feeRateToUse)", context: "BoostSheet.performBoost")
            app.toast(
                type: .error,
                title: t("common__error"),
                description: t("wallet__boost_fee_not_set")
            )
            throw AppError(message: "Fee rate not set", debugMessage: "Fee rate not set or invalid when attempting boost: \(feeRateToUse)")
        }

        // Additional validation: Check against minimum fee rate
        guard feeRateToUse >= fee.minRate else {
            Logger.error("Fee rate too low for boost: \(feeRateToUse) < \(fee.minRate) sat/vbyte", context: "BoostSheet.performBoost")
            app.toast(
                type: .error,
                title: t("common__error"),
                description: t("wallet__min_possible_fee_rate_msg")
            )
            throw AppError(message: "Fee rate too low", debugMessage: "Fee rate \(feeRateToUse) is below minimum \(fee.minRate) sat/vbyte")
        }

        Logger.info("Using fee rate: \(feeRateToUse) sat/vbyte for boost", context: "BoostSheet.performBoost")
        Logger.debug(
            "Estimated fee: \(fee.totalSats) sats", context: "BoostSheet.performBoost"
        )

        do {
            // Perform the boost operation via CoreService
            let outcome = try await Self.boost {
                try await activityList.boost(activityId: onchainActivity.id, feeRate: feeRateToUse)
            }
            refresh: {
                await OnchainWalletService.shared.drainEventsLogged()
                OnchainWalletStarter.shared.requestSync(afterChange: true)
            }

            // Refresh activity list state
            await activityList.syncState()
            Logger.debug("Activity list state synced after boost", context: "BoostSheet.performBoost")

            // Show the outcome after everything is synced
            if case .accepted = outcome {
                app.toast(
                    type: .success,
                    title: t("wallet__boost_success_title"),
                    description: t("wallet__boost_success_msg"),
                    accessibilityIdentifier: "BoostSuccessToast"
                )
            } else {
                // The boost may be out: the activity shows it once the wallet sees it.
                app.toast(
                    type: .info,
                    title: t("wallet__boost_pending_title"),
                    description: t("wallet__boost_pending_msg"),
                    accessibilityIdentifier: "BoostPendingToast"
                )
            }

            Logger.info("Boost transaction completed successfully, hiding sheet", context: "BoostSheet.performBoost")
            sheets.hideSheet()
            navigation.reset()

        } catch {
            Logger.error("Failed to boost transaction: \(error)", context: "BoostSheet.performBoost")
            Logger.debug(
                "Boost error details - Type: \(type(of: error)), Description: \(error.localizedDescription)", context: "BoostSheet.performBoost"
            )
            Logger.debug(
                "Failed boost parameters - TxID: \(onchainActivity.txId), FeeRate: \(feeRateToUse) sat/vbyte, IsIncoming: \(isIncoming)",
                context: "BoostSheet.performBoost"
            )

            app.toast(
                type: .error,
                title: t("wallet__boost_error_title"),
                description: onchain.current.sendRefusal ?? onchain.current.refusal(t("wallet__boost_error_msg")),
                accessibilityIdentifier: "BoostFailureToast"
            )

            throw error
        }
    }
}

#Preview {
    VStack {}.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.gray6)
        .sheet(
            isPresented: .constant(true),
            content: {
                BoostSheet(
                    config: BoostSheetItem(
                        onchainActivity: OnchainActivity(
                            walletId: WalletScope.default,
                            id: "test-onchain-1",
                            txType: .sent,
                            txId: "abc123",
                            value: 100_000,
                            fee: 500,
                            feeRate: 8,
                            address: "bc1...",
                            confirmed: false,
                            timestamp: UInt64(Date().timeIntervalSince1970),
                            isBoosted: false,
                            boostTxIds: [],
                            isTransfer: false,
                            doesExist: true,
                            confirmTimestamp: nil,
                            channelId: nil,
                            transferTxId: nil,
                            contact: nil,
                            createdAt: nil,
                            updatedAt: nil,
                            seenAt: nil
                        )
                    )
                )
                .environmentObject(AppViewModel())
                .environmentObject(SheetViewModel())
                .environmentObject(WalletViewModel())
                .environmentObject(CurrencyViewModel())
                .environmentObject(ActivityListViewModel())
                .environmentObject(FeeEstimatesManager())
                .presentationDetents([.height(400)])
            }
        )
        .preferredColorScheme(.dark)
}
