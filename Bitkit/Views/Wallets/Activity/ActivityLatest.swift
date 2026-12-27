import BitkitCore
import SwiftUI

struct ActivityLatest: View {
    let showsUsdtWallet: Bool
    @EnvironmentObject private var activity: ActivityListViewModel
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var wallet: WalletViewModel
    @Environment(UsdtWalletManager.self) private var usdt
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(SparkTransferFlow.self) private var sparkTransfer

    private var shouldShowBanner: Bool {
        wallet.balanceInTransferToSavings > 0 || wallet.balanceInTransferToSpending > 0 || wallet.showsPendingChannelReturn
    }

    private var bannerType: ActivityBannerType {
        if wallet.balanceInTransferToSpending > 0 {
            return .spending
        } else {
            return .savings
        }
    }

    /// Calculate remaining duration for force close transfers
    private var remainingDuration: String? {
        guard !wallet.showsPendingChannelReturn, let claimableAtHeight = wallet.forceCloseClaimableAtHeight,
              wallet.currentBlockHeight > 0
        else {
            return nil
        }
        let blocksRemaining = BlockTimeHelpers.blocksRemaining(until: claimableAtHeight, currentHeight: wallet.currentBlockHeight)
        guard blocksRemaining > 0 else { return nil }
        return BlockTimeHelpers.getDurationForBlocks(blocksRemaining)
    }

    /// Three or four vertical slots (by screen size) shared by: hardware wallet rows (two wallets per row),
    /// transfer banner, widgets onboarding and activity items; only the item count shrinks so the total stays within the cap.
    private var maxActivityItemsOnHome: Int {
        let slotCapacity = UIScreen.main.isSmall ? ActivityDisplayConstants.maxHomeActivityItems - 1 : ActivityDisplayConstants.maxHomeActivityItems
        var nonItemSlots = 0
        nonItemSlots += (hwWalletManager.wallets.count + (showsUsdtWallet ? 1 : 0) + 1) / 2
        if shouldShowBanner {
            nonItemSlots += 1
        }
        if settings.showWidgets, !app.hasDismissedWidgetsOnboardingHint {
            nonItemSlots += 1
        }
        return max(0, slotCapacity - nonItemSlots)
    }

    private var displayedActivities: [WalletActivity]? {
        let items = WalletActivity.merged(activity.latestActivities ?? [], usdt.transfers)
        guard !items.isEmpty else { return nil }
        return Array(items.prefix(maxActivityItemsOnHome))
    }

    /// Opens the progress of the transfer the banner shows, at its current step: a deposit into Spark, or Spark's
    /// emergency exit to savings.
    private func openTransferProgress() {
        switch bannerType {
        case .spending:
            guard let txid = SparkManager.shared.deposits.inProgressTxid else { return }
            sparkTransfer.showDeposit(txid: txid)
            navigation.navigate(.settingUp)
        case .savings:
            guard !wallet.showsPendingChannelReturn, SparkExitManager.shared.isExiting else { return }
            navigation.navigate(.sparkExitProgress)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if shouldShowBanner {
                ActivityBanner(type: bannerType, remainingDuration: remainingDuration)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: openTransferProgress)
                    .accessibilityIdentifier("ActivityBanner")
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }

            if let rows = displayedActivities {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(Array(zip(rows.indices, rows)), id: \.1) { index, item in
                        WalletActivityRow(item: item)
                            .accessibilityIdentifier("ActivityShort-\(index)")
                    }
                }

                CustomButton(title: t("common__show_all"), variant: .tertiary) {
                    navigation.navigate(.activityList)
                }
                .accessibilityIdentifier("ActivityShowAll")
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: shouldShowBanner)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: maxActivityItemsOnHome)
        .task {
            await feeEstimatesManager.getEstimates(refresh: false)
        }
    }
}
