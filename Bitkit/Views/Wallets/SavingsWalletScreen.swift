import SwiftUI

struct SavingsWalletScreen: View {
    @EnvironmentObject var activity: ActivityListViewModel
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @ObservedObject private var onchain = OnchainReadinessSource.shared

    private var shouldShowOnboarding: Bool {
        let hasOnchainActivities = activity.onchainActivities?.isEmpty == false
        return wallet.totalOnchainSats == 0 && wallet.spendableOnchainBalanceSats == 0 && !hasOnchainActivities
    }

    /// Calculate remaining duration for force close transfers
    private var forceCloseRemainingDuration: String? {
        guard let claimableAtHeight = wallet.forceCloseClaimableAtHeight,
              wallet.currentBlockHeight > 0
        else {
            return nil
        }
        let blocksRemaining = BlockTimeHelpers.blocksRemaining(until: claimableAtHeight, currentHeight: wallet.currentBlockHeight)
        guard blocksRemaining > 0 else { return nil }
        return BlockTimeHelpers.getDurationForBlocks(blocksRemaining)
    }

    var body: some View {
        ZStack(alignment: .top) {
            NavigationBar(title: t("wallet__savings__title"), icon: "btc")
                .padding(.horizontal, 16)

            VStack(spacing: 0) {
                ScrollView(showsIndicators: false) {
                    MoneyStack(
                        sats: wallet.totalOnchainSats,
                        showSymbol: true,
                        showEyeIcon: false,
                        enableSwipeGesture: true,
                        enableHide: true,
                        testIdPrefix: "TotalBalance"
                    )
                    .overlay(alignment: .topTrailing) {
                        if onchain.current.isSyncing {
                            ActivityIndicator(size: 20)
                                .accessibilityIdentifier("SavingsSyncing")
                        }
                    }

                    if wallet.balanceInTransferToSavings > 0 {
                        IncomingTransfer(
                            amount: UInt64(wallet.balanceInTransferToSavings),
                            remainingDuration: forceCloseRemainingDuration
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 16)
                    }

                    if !shouldShowOnboarding {
                        transferButton
                            .transition(.move(edge: .leading).combined(with: .opacity))
                            .padding(.top, 28)

                        ActivityList(viewType: .onchain)

                        CustomButton(title: t("common__show_all"), variant: .tertiary) {
                            navigation.navigate(.activityList)
                        }
                    }
                }
                .contentMargins(.top, ScreenLayout.topPaddingWithoutSafeArea)
                .contentMargins(.bottom, ScreenLayout.bottomPaddingWithSafeArea)
                .accessibilityIdentifier("HomeScrollView")
                .refreshable {
                    await WalletPullRefresh.sync(wallet: wallet, activity: activity, app: app)
                }
                .frame(maxWidth: .infinity, minHeight: 400)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
            .padding(.horizontal)
            .background(alignment: .topTrailing) {
                Image("piggybank")
                    .resizable()
                    .frame(width: 256, height: 256)
                    .offset(x: 118)
            }

            VStack {
                Spacer()

                if shouldShowOnboarding {
                    WalletOnboardingView(type: .savings)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                        .padding(.bottom, ScreenLayout.bottomPaddingWithSafeArea)
                        .padding(.horizontal, 16)
                }
            }
            .ignoresSafeArea(edges: .bottom)

            // Bottom gradient: black 0% to black 100%
            VStack {
                Spacer()
                LinearGradient(
                    colors: [.black.opacity(0), .black],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: ScreenLayout.bottomPaddingWithSafeArea)
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
        .navigationBarHidden(true)
        .animation(.spring(response: 0.3), value: wallet.totalOnchainSats)
    }

    var transferButton: some View {
        CustomButton(
            title: t("lightning__transfer_to_spending_button"),
            variant: .secondary,
            icon: Image("arrow-up-down")
                .resizable()
                .scaledToFit()
                .frame(width: 16, height: 16)
                .foregroundColor(.white80)
        ) {
            if !SparkManager.shared.canFundFromChain {
                sheets.showSheet(.transferUnavailable)
            } else if app.hasSeenTransferToSpendingIntro {
                navigation.navigate(.spendingAmount)
            } else {
                navigation.navigate(.spendingIntro)
            }
        }
        .accessibilityIdentifier("TransferToSpending")
    }
}

#Preview {
    NavigationStack {
        SavingsWalletScreen()
    }
    .environmentObject(WalletViewModel())
    .environmentObject(AppViewModel())
    .environmentObject(CurrencyViewModel())
    .environmentObject(ActivityListViewModel())
    .preferredColorScheme(.dark)
}
