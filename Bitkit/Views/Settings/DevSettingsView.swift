import SwiftUI
import UIKit

struct DevSettingsView: View {
    @AppStorage(PaykitFeatureFlags.allowancesEnabledKey) private var allowancesOverride: Bool?
    @AppStorage(ToastWindowManager.disableAllToastsKey) private var disableAllToasts = false

    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var activity: ActivityListViewModel
    @EnvironmentObject var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var wallet: WalletViewModel

    @State private var showPaykitWarning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationBar(title: t("settings__dev_title"))
                .padding(.horizontal, 16)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    if Env.network == .regtest {
                        SettingsRow(
                            title: "Override Fees",
                            rightIcon: nil,
                            toggle: $feeEstimatesManager.devOverrideFeeEstimates
                        )
                    }

                    NavigationLink(value: Route.ldkDebug) {
                        SettingsRow(title: "LDK")
                    }

                    NavigationLink(value: Route.vssDebug) {
                        SettingsRow(title: "VSS")
                    }

                    NavigationLink(value: Route.probingTool) {
                        SettingsRow(title: "Probing Tool")
                    }

                    NavigationLink(value: Route.trezor) {
                        SettingsRow(title: "Trezor Hardware Wallet")
                    }
                    .accessibilityIdentifier("Trezor")

                    SettingsRow(
                        title: "Disable All Toasts",
                        rightIcon: nil,
                        toggle: $disableAllToasts,
                        testIdentifier: "DisableAllToastsToggle"
                    )
                    .onChange(of: disableAllToasts) { _, isDisabled in
                        if isDisabled {
                            app.hideToast()
                        }
                    }

                    if Env.isDebug {
                        WakeDevSettingsSection()
                    }

                    SettingsSectionHeader("RECOVERY")
                        .padding(.top, 16)

                    NavigationLink(value: Route.legacyRnRecovery) {
                        SettingsRow(title: "Legacy Close Recovery")
                            .accessibilityIdentifier("LegacyRnRecovery")
                    }

                    if PaykitFeatureFlags.isUIAvailable {
                        SettingsSectionHeader("PAYKIT")
                            .padding(.top, 16)

                        SettingsRow(
                            title: "Enable Paykit UI",
                            rightIcon: nil,
                            toggle: Binding(
                                get: { PaykitFeatureFlags.uiSwitch.isOn },
                                set: { isOn in
                                    if isOn {
                                        showPaykitWarning = true
                                    } else {
                                        PaykitFeatureFlags.uiSwitch.isOn = false
                                        app.toast(
                                            type: .success, title: "Paykit UI disabled", accessibilityIdentifier: "PaykitUiDisabledToast"
                                        )
                                    }
                                }
                            ),
                            testIdentifier: "PaykitUiToggle"
                        )

                        SettingsRow(
                            title: "Enable Allowances",
                            rightIcon: nil,
                            toggle: Binding(
                                get: { allowancesOverride ?? PaykitFeatureFlags.allowancesEnabledByDefault },
                                set: { isOn in
                                    PaykitAutomaticPayments.shared.noteSwitch()
                                    allowancesOverride = isOn
                                }
                            ),
                            testIdentifier: "AllowancesToggle"
                        )
                    }

                    Button {
                        Task {
                            do {
                                try await CoreService.shared.activity.generateRandomTestData()
                                await activity.syncState()
                                app.toast(type: .success, title: "Success", description: "Generated test activities")
                            } catch {
                                app.toast(type: .error, title: "Error", description: "Failed to generate activities: \(error.localizedDescription)")
                            }
                        }
                    } label: {
                        SettingsRow(title: "Generate Test Activities", rightIcon: nil)
                    }

                    Button {
                        Task {
                            do {
                                try await CoreService.shared.activity.removeAll()
                                await activity.syncState()
                                app.toast(type: .success, title: "Success", description: "All activities removed")
                            } catch {
                                app.toast(type: .error, title: "Error", description: "Failed to remove activities: \(error.localizedDescription)")
                            }
                        }
                    } label: {
                        SettingsRow(title: "Reset All Activities", rightIcon: nil)
                    }

                    NavigationLink(value: Route.logs) {
                        SettingsRow(title: "Show Logs")
                    }

                    Button {
                        if !LogService.shared.shareLogs() {
                            app.toast(type: .error, title: "Error", description: "Failed to create log zip file")
                        }
                    } label: {
                        SettingsRow(title: "Export Logs", rightIcon: nil)
                    }

                    Button {
                        fatalError("Simulate Crash")
                    } label: {
                        SettingsRow(title: "Simulate Crash", rightIcon: nil)
                    }

                    Button {
                        AppReset.begin(.dev, app: app)
                    } label: {
                        SettingsRow(title: "Wipe Wallet", rightIcon: nil)
                    }
                }
                .padding(.horizontal, 16)
                .bottomSafeAreaPadding()
            }
        }
        .navigationBarHidden(true)
        .alert("Enable Paykit UI?", isPresented: $showPaykitWarning) {
            Button("Cancel", role: .cancel) {}
            Button("Enable") {
                PaykitFeatureFlags.uiSwitch.isOn = true
                app.toast(type: .success, title: "Paykit UI enabled", accessibilityIdentifier: "PaykitUiEnabledToast")
            }
        } message: {
            Text("Paykit features are experimental and may not work reliably.")
        }
    }
}

#Preview {
    DevSettingsView()
        .environmentObject(AppViewModel())
        .environmentObject(PubkyProfileManager())
        .environmentObject(ActivityListViewModel())
        .environmentObject(FeeEstimatesManager())
        .environmentObject(NavigationViewModel())
        .environmentObject(WalletViewModel())
        .environmentObject(WidgetsViewModel())
        .preferredColorScheme(.dark)
}
