import SwiftUI

/// Where the spending balance is held: the Spark wallet and any open channels, or how to fund it while there is none.
struct SpendingSettingsView: View {
    enum Content {
        case spark
        case connecting
        /// Spark could not be reached, so what it holds is unknown.
        case unreachable
        /// Spark is unused, and channels hold the balance.
        case balanceOnly
        case empty
    }

    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var network: NetworkMonitor
    @EnvironmentObject var wallet: WalletViewModel

    @State private var isRefreshing = false

    private var spark: SparkManager {
        .shared
    }

    /// Home still shows the number an earlier version saved, which can hold more than Spark does.
    private var hasBalanceOutsideSpark: Bool {
        UInt64(max(0, wallet.totalLightningSats)) > spark.shownSpendingSats
    }

    private var content: Content {
        Self.content(
            isSparkListed: SparkConnectionRow.isVisible,
            isSparkReady: spark.isReady,
            sparkStatus: AppStatusHelper.sparkStatus(network: network),
            hasBalanceOutsideSpark: hasBalanceOutsideSpark
        )
    }

    /// Only a Spark wallet that was read, or a build without Spark, can be called empty.
    nonisolated static func content(
        isSparkListed: Bool,
        isSparkReady: Bool,
        sparkStatus: HealthStatus?,
        hasBalanceOutsideSpark: Bool
    ) -> Content {
        if isSparkListed {
            return .spark
        }
        guard isSparkReady || sparkStatus == nil else {
            return sparkStatus == .error ? .unreachable : .connecting
        }
        return hasBalanceOutsideSpark ? .balanceOnly : .empty
    }

    private var offersRetry: Bool {
        Self.offersRetry(isSparkReady: spark.isReady, sparkStatus: AppStatusHelper.sparkStatus(network: network))
    }

    /// Also while an emergency exit keeps an unread Spark listed.
    nonisolated static func offersRetry(isSparkReady: Bool, sparkStatus: HealthStatus?) -> Bool {
        !isSparkReady && sparkStatus == .error
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationBar(title: t("lightning__funding__nav_title"))
                .padding(.bottom, 16)

            GeometryReader { geometry in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        if hasBalanceOutsideSpark {
                            balanceSection
                        }

                        switch content {
                        case .spark:
                            SparkConnectionRow()
                                .padding(.top, 16)
                        case .connecting:
                            ActivityIndicator()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        case .unreachable:
                            sparkUnreachable
                                .padding(.top, 16)
                        case .balanceOnly:
                            EmptyView()
                        case .empty:
                            SpendingEmptyState()
                        }

                        Spacer(minLength: 32)

                        HStack(spacing: 16) {
                            CustomButton(title: t("lightning__conn_button_export_logs"), variant: .secondary) {
                                exportLogs()
                            }
                            .accessibilityIdentifier("export_logs_button")

                            if content == .empty {
                                CustomButton(title: t("lightning__conn_onboarding_button")) {
                                    navigation.navigate(.fundingOptions)
                                }
                                .accessibilityIdentifier("add_connection_button")
                            } else if offersRetry {
                                CustomButton(title: t("common__retry")) {
                                    await startSpark()
                                }
                                .accessibilityIdentifier("SpendingSettingsRetry")
                            }
                        }
                    }
                    .frame(minHeight: geometry.size.height)
                    .bottomSafeAreaPadding()
                }
                .refreshable {
                    await refresh()
                }
            }
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SpendingSettings")
    }

    private var balanceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("lightning__spending_label"))
            MoneyText(sats: wallet.totalLightningSats, size: .title, symbol: true)
        }
        .padding(.top, 16)
        .padding(.bottom, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SpendingSettingsBalance")
    }

    /// Worded as Spark's row on App Status.
    private var sparkUnreachable: some View {
        VStack(alignment: .leading, spacing: 4) {
            SubtitleText(t("settings__status__spark__title"))
            BodySText(t("settings__status__spark__error"), textColor: .redAccent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("SpendingSettingsUnreachable")
    }

    private func startSpark() async {
        await spark.start(walletIndex: spark.walletIndex)
    }

    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        async let sparkRefresh: Void = spark.isReady ? spark.refreshState() : startSpark()
        do {
            try await wallet.sync()
        } catch {
            Logger.error("Failed to sync wallet: \(error)", context: "SpendingSettingsView")
        }
        await sparkRefresh
    }

    private func exportLogs() {
        if !LogService.shared.shareLogs() {
            app.toast(type: .error, title: "Error", description: "Failed to create log zip file")
        }
    }
}

private struct SpendingEmptyState: View {
    var body: some View {
        VStack {
            Image("lightning")
                .resizable()
                .scaledToFit()
                .frame(width: 256, height: 256)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)

            VStack(alignment: .leading, spacing: 14) {
                DisplayText(t("lightning__conn_onboarding_title"), accentColor: .purpleAccent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                BodyMText(t("lightning__conn_onboarding_text"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

#Preview {
    NavigationStack {
        SpendingSettingsView()
            .environmentObject(AppViewModel())
            .environmentObject(CurrencyViewModel())
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(NavigationViewModel())
            .environmentObject(NetworkMonitor())
            .environmentObject(WalletViewModel())
    }
    .preferredColorScheme(.dark)
}
