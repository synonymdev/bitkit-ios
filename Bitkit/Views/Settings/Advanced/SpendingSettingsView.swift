import SwiftUI

/// Where the spending balance is held: the Spark wallet, or how to fund it while there is none.
struct SpendingSettingsView: View {
    enum Content {
        case spark
        case connecting
        case empty
    }

    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var network: NetworkMonitor
    @EnvironmentObject var wallet: WalletViewModel

    @State private var isRefreshing = false

    private var content: Content {
        Self.content(isSparkListed: SparkConnectionRow.isVisible, sparkStatus: AppStatusHelper.sparkStatus(network: network))
    }

    /// While Spark connects, its missing wallet may only not be loaded yet, so the screen does not call it empty.
    nonisolated static func content(isSparkListed: Bool, sparkStatus: HealthStatus?) -> Content {
        if isSparkListed {
            return .spark
        }
        return sparkStatus == .pending ? .connecting : .empty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationBar(title: t("lightning__funding__nav_title"))
                .padding(.bottom, 16)

            GeometryReader { geometry in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        switch content {
                        case .spark:
                            SparkConnectionRow()
                                .padding(.top, 16)
                        case .connecting:
                            ActivityIndicator()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        async let sparkRefresh: Void = SparkManager.shared.refreshState()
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
            .environmentObject(NavigationViewModel())
            .environmentObject(NetworkMonitor())
            .environmentObject(WalletViewModel())
    }
    .preferredColorScheme(.dark)
}
