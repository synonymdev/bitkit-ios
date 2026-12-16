import SwiftUI

/// Manages all paired hardware wallets, reachable from Settings ▸ General ▸ Payments. Lists each
/// paired device with a connection badge, name, balance and a per-row delete; an intro-style empty
/// state when none are paired; and an "Add Hardware Wallet" button that opens the existing intro
/// flow. Tapping a row opens the device's `HardwareWalletScreen`.
struct HardwareWalletsSettingsScreen: View {
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(TrezorManager.self) private var trezorManager
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var sheets: SheetViewModel

    @State private var pendingRemoval: HwWallet?
    @State private var keepBackupDataOnRemoval = true

    private var wallets: [HwWallet] {
        hwWalletManager.wallets
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("settings__hardware_wallets__nav_title"))
                .padding(.horizontal, 16)

            if wallets.isEmpty {
                emptyState
            } else {
                deviceList
            }

            CustomButton(
                title: t("settings__hardware_wallets__add_button"),
                shouldExpand: true
            ) {
                sheets.showSheet(.hardwareConnect)
            }
            .accessibilityIdentifier("AddHardwareWallet")
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .navigationBarHidden(true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HardwareWalletsScreen")
        .removeHwWalletDialog(
            walletName: pendingRemoval?.name,
            keepBackupData: $keepBackupDataOnRemoval,
            onConfirm: {
                guard let wallet = pendingRemoval else { return }
                Task { await remove(wallet) }
            },
            onDismiss: { pendingRemoval = nil }
        )
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            // Figma's empty state box: full width by 311 (343 x 311), 64 above the text, with the whole
            // angled Trezor fitted inside.
            Color.clear
                .aspectRatio(343 / 311, contentMode: .fit)
                .overlay {
                    Image("trezor-angled")
                        .resizable()
                        .scaledToFit()
                }
                .padding(.horizontal, 16)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .layoutPriority(-1)
                .padding(.bottom, 64)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                DisplayText(t("hardware__intro_header"), accentColor: .blueAccent)
                BodyMText(t("hardware__intro_text"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
        }
    }

    private var deviceList: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 0) {
                ForEach(wallets) { wallet in
                    HwWalletRow(
                        wallet: wallet,
                        onRename: {
                            sheets.showSheet(
                                .renameHardwareWallet,
                                data: RenameHardwareWalletConfig(walletId: wallet.id, currentName: wallet.name)
                            )
                        },
                        // Reset on open rather than on dismiss, so a cancel, a failed removal or
                        // another wallet picked from the list all start from the default.
                        onRemove: {
                            keepBackupDataOnRemoval = true
                            pendingRemoval = wallet
                        }
                    )
                    CustomDivider()
                }
            }
            .padding(.top, 14)
            .padding(.horizontal, 16)

            // As in the Figma frame: the angled Trezor, 311 wide, 64 below the list.
            Image("trezor-angled")
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 311)
                .padding(.top, 64)
                .padding(.horizontal, 32)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func remove(_ wallet: HwWallet) async {
        let keepBackupData = keepBackupDataOnRemoval
        pendingRemoval = nil
        do {
            try await hwWalletManager.removeWallet(walletId: wallet.id, keepBackupData: keepBackupData)
        } catch {
            app.toast(type: .error, title: t("common__error"), description: RemoveHwWalletDialog.errorDescription(for: error))
        }
    }
}

/// A paired hardware wallet row: connection badge, name, balance and a trailing delete. Tapping the
/// name opens the rename sheet; the trash button removes the device.
private struct HwWalletRow: View {
    let wallet: HwWallet
    let onRename: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            HwConnectionBadge(isConnected: wallet.isConnected, isQr: wallet.isQr)

            BodyMText(wallet.name, textColor: .textPrimary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: onRename)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("HardwareWalletRowName\(wallet.id)")

            MoneyText(
                sats: Int(clamping: wallet.balanceSats),
                size: .bodyMSB,
                symbol: true,
                color: .white64,
                symbolColor: .white64
            )

            Image("trash")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .foregroundColor(.white)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .onTapGesture(perform: onRemove)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("HardwareWalletRowDelete_\(wallet.id)")
        }
        .frame(height: 50)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HardwareWalletRow_\(wallet.id)")
    }
}

/// Circular connection badge tinting the connection glyph green when connected or added by QR code,
/// gray otherwise.
private struct HwConnectionBadge: View {
    let isConnected: Bool
    var isQr = false

    var body: some View {
        ZStack {
            Circle()
                .fill(isConnected || isQr ? Color.green16 : Color.white16)
                .frame(width: 32, height: 32)

            HwWalletConnectionIcon(isConnected: isConnected, isQr: isQr)
                .frame(width: 16, height: 16)
        }
    }
}

#Preview("With devices") {
    NavigationStack {
        HardwareWalletsSettingsScreen()
            .environment(HwWalletManager())
            .environment(TrezorManager())
            .environmentObject(AppViewModel())
            .environmentObject(SheetViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(CurrencyViewModel())
            .environmentObject(SettingsViewModel.shared)
    }
    .preferredColorScheme(.dark)
}

#Preview("Empty") {
    NavigationStack {
        HardwareWalletsSettingsScreen()
            .environment(HwWalletManager())
            .environment(TrezorManager())
            .environmentObject(AppViewModel())
            .environmentObject(SheetViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(CurrencyViewModel())
            .environmentObject(SettingsViewModel.shared)
    }
    .preferredColorScheme(.dark)
}
