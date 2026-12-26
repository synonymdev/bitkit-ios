import LDKNode
import SwiftUI

struct SavingsConfirmView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var transfer: TransferViewModel
    @EnvironmentObject var wallet: WalletViewModel

    @State private var hideSwipeButton = false

    private var readyChannels: [ChannelDetails] {
        wallet.channels?.filter(\.isChannelReady) ?? []
    }

    private var sparkSats: UInt64 {
        SparkManager.shared.isExiting ? 0 : SparkManager.shared.balanceSats
    }

    private var selection: SavingsSelection {
        transfer.savingsSelection(readyChannelIds: readyChannels.map(\.channelId), sparkSats: sparkSats)
    }

    /// Spark is priced while it holds a balance, also once too small to move, so a receive can bring it back in.
    private var pricesSpark: Bool {
        sparkSats > 0
    }

    private var channels: [ChannelDetails] {
        let ids = selection.channelIds
        return readyChannels.filter { ids.contains($0.channelId) }
    }

    private var totalSats: UInt64 {
        channels.reduce(0) { $0 + $1.balanceOnCloseSats }
    }

    private var headlineSats: UInt64 {
        totalSats + (selection.withdrawsSpark ? sparkSats : 0)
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

                        MoneyText(sats: Int(headlineSats), size: .display, symbol: true)

                        sparkSection

                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: geo.size.height)
                }
            }

            if !hideSwipeButton {
                let shown = selection
                SwipeButton(
                    title: t("lightning__transfer__swipe"),
                    accentColor: .brandAccent,
                    isLoading: shown.withdrawsSpark && transfer.isPricingSparkWithdrawal
                ) {
                    try await confirmSwipe(shown)
                    do {
                        try await Task.sleep(nanoseconds: 300_000_000)

                        navigation.navigate(.savingsProgress)

                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            hideSwipeButton = true
                        }
                    } catch {
                        app.toast(error)
                        throw error
                    }
                }
                .disabled(shown.isEmpty || !transfer.isSparkWithdrawalPriced(withdrawsSpark: shown.withdrawsSpark))
                // A swipe under way when Spark joins or leaves the transfer starts over, so it approves what is shown.
                .id(shown.withdrawsSpark)
            }
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .bottomSafeAreaPadding()
        .offlineOverlay(title: t("lightning__transfer__nav_title"))
        .task {
            // Pull the latest node balances so a just-received payment is reflected.
            await wallet.syncStateAsync()
        }
        .onChange(of: pricesSpark ? sparkSats : nil, initial: true) { _, balanceSats in
            guard let balanceSats else { return }
            transfer.loadSparkWithdrawFee(balanceSats: balanceSats, savingsAddress: wallet.onchainAddress)
        }
    }

    /// Spark's withdrawal fee, or why it could not be priced, below the headline, and that Spark's balance
    /// stays when only the channels move.
    @ViewBuilder
    private var sparkSection: some View {
        if selection.withdrawsSpark, transfer.sparkWithdrawFeeSats != nil || transfer.isPricingSparkWithdrawal {
            FeeDisplayRow(
                label: t("lightning__savings_confirm__spark_fee"),
                amount: transfer.sparkWithdrawFeeSats ?? 0,
                isLoading: transfer.isPricingSparkWithdrawal
            )
            .padding(.top, 32)
            .accessibilityIdentifier("SavingsSparkFee")
        } else if selection.withdrawsSpark || pricesSpark && transfer.hasSparkQuoteFailed
            || selection.isEmpty && pricesSpark && transfer.isSparkWithdrawTooSmall
        {
            sparkFeeError
                .padding(.top, 16)
        }

        if selection.leavesSpark(sparkSats: sparkSats) {
            BodyMText(t(sparkStaysKey))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 16)
                .accessibilityIdentifier("SavingsSparkStays")
        }
    }

    private var sparkStaysKey: String {
        transfer.hasSparkQuoteFailed || transfer.isSparkWithdrawTooSmall
            ? "lightning__savings_spark_failed__text"
            : "lightning__savings_confirm__spark_pending"
    }

    /// Spark's withdrawal fee could not be priced, so it can be retried here. Meanwhile the swipe moves only the channels,
    /// or waits when there are none. A balance too small to move after its fee has nothing to retry.
    @ViewBuilder
    private var sparkFeeError: some View {
        if transfer.isSparkWithdrawTooSmall {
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
    private func confirmSwipe(_ shown: SavingsSelection) async throws {
        do {
            try await transfer.confirmSavingsSwipe(
                channels: readyChannels.filter { shown.channelIds.contains($0.channelId) },
                withdrawsSpark: shown.withdrawsSpark
            )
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
