import SwiftUI

struct SavingsConfirmView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var transfer: TransferViewModel
    @EnvironmentObject var wallet: WalletViewModel

    @State private var swipe = SavingsConfirmSwipe()

    private var sparkSats: UInt64 {
        SparkManager.shared.isExiting ? 0 : SparkManager.shared.balanceSats
    }

    private var state: SavingsConfirmState {
        swipe.shown(transfer.savingsConfirmState(sparkSats: sparkSats))
    }

    /// Spark is priced while it holds a balance, also once too small to move, so a receive can bring it back in.
    private var pricesSpark: Bool {
        sparkSats > 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationBar(title: t("lightning__transfer__nav_title"))
                .padding(.bottom, 16)

            GeometryReader { geo in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        DisplayText(t("lightning__transfer__confirm"), accentColor: .brandAccent)
                            .fixedSize(horizontal: false, vertical: true)

                        CaptionMText(t("lightning__savings_confirm__label"))
                            .padding(.top, 32)
                            .padding(.bottom, 16)

                        MoneyText(sats: Int(state.headlineSats), size: .display, symbol: true)

                        sparkSection

                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: geo.size.height)
                }
            }

            let shown = state
            SwipeButton(
                title: t("lightning__transfer__swipe"),
                accentColor: .brandAccent,
                isLoading: shown.isSwipeLoading
            ) {
                try await swipe.accept(shown) {
                    try await confirmSwipe()
                } openProgress: {
                    navigation.navigate(.savingsProgress)
                }
            }
            .disabled(!shown.canSwipe)
            .id(shown.withdrawsSpark)
            .id(swipe.visit)
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .bottomSafeAreaPadding()
        .offlineOverlay(title: t("lightning__transfer__nav_title"))
        .onAppear {
            // Opened in another way than Transfer to Savings while a transfer runs or its result was not shown yet.
            if transfer.savingsProgress != nil, swipe.acceptedState == nil {
                navigation.navigate(.savingsProgress)
            }
            swipe.thaw(hasTransfer: transfer.savingsProgress != nil)
        }
        .onChange(of: transfer.savingsProgress) { _, progress in
            swipe.thaw(hasTransfer: progress != nil)
        }
        .task {
            // So that a payment received a moment ago is in the amount
            await wallet.updateBalanceState()
        }
        .onChange(of: pricesSpark ? sparkSats : nil, initial: true) { _, balanceSats in
            guard let balanceSats else { return }
            transfer.loadSparkWithdrawFee(balanceSats: balanceSats, savingsAddress: wallet.onchainAddress)
        }
    }

    /// Spark's withdrawal fee, or why it could not be priced, below the headline.
    @ViewBuilder
    private var sparkSection: some View {
        if state.showsSparkFee {
            FeeDisplayRow(
                label: t("lightning__savings_confirm__spark_fee"),
                amount: state.sparkFeeSats,
                isLoading: state.isPricingSpark
            )
            .padding(.top, 32)
            .accessibilityIdentifier("SavingsSparkFee")
        } else if state.showsSparkFeeError {
            sparkFeeError
                .padding(.top, 16)
        }
    }

    /// Spark's withdrawal fee could not be priced, so it can be retried here, and the swipe waits. A balance too small
    /// to move after its fee has nothing to retry.
    @ViewBuilder
    private var sparkFeeError: some View {
        if state.isSparkTooSmall {
            BodyMText(t("lightning__savings_confirm__amount_too_low"), textColor: .redAccent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("SavingsSparkTooLow")
        } else {
            sparkFeeRetry
        }
    }

    private var sparkFeeRetry: some View {
        HStack(alignment: .center, spacing: 16) {
            BodyMText(t("lightning__spending_confirm__error_quote"), textColor: .redAccent)
                .frame(maxWidth: .infinity, alignment: .leading)
            CustomButton(title: t("common__retry"), size: .small) {
                transfer.loadSparkWithdrawFee(balanceSats: sparkSats, savingsAddress: wallet.onchainAddress)
            }
            .fixedSize()
            .accessibilityIdentifier("SavingsSparkFeeRetry")
        }
    }

    /// Commits the swipe. Asks for another swipe when Spark's withdrawal fee rose since it was shown, or is being priced
    /// again for a new balance, which the swipe shows as loading.
    private func confirmSwipe() async throws {
        do {
            try await transfer.confirmSavingsSwipe()
        } catch is SavingsCommitRefused {
            throw SavingsCommitRefused()
        } catch let increase as SparkWithdrawalFeeIncreased {
            app.toast(
                type: .info,
                title: t("lightning__spending_confirm__fees_changed_title"),
                description: t(
                    "lightning__spending_confirm__fees_changed_network",
                    variables: ["amount": currency.primaryAmountText(sats: increase.feeSats - increase.shownFeeSats)]
                )
            )
            throw SpendingFeesIncreasedError()
        } catch {
            app.toast(error)
            throw error
        }
    }
}

#Preview {
    NavigationStack {
        SavingsConfirmView()
            .environmentObject(WalletViewModel())
            .environmentObject(AppViewModel())
            .environmentObject(CurrencyViewModel())
            .environmentObject(TransferViewModel())
            .environmentObject(NavigationViewModel())
    }
    .preferredColorScheme(.dark)
}
