import CoreBluetooth
import SwiftUI

struct HardwareConnectSheetItem: SheetItem {
    let id: SheetID = .hardwareConnect
    let size: SheetSize = .large
}

/// Entry point for the Connect Hardware flow.
struct HardwareConnectSheet: View {
    @Environment(TrezorManager.self) private var trezorManager
    @Environment(JadeManager.self) private var jadeManager
    @Environment(HwWalletManager.self) private var hwWalletManager
    let config: HardwareConnectSheetItem

    var body: some View {
        HardwareConnectFlow(
            service: HwConnectService(trezorManager: trezorManager, jadeManager: jadeManager, hwWalletManager: hwWalletManager),
            config: config
        )
    }
}

private struct HardwareConnectFlow: View {
    @Environment(TrezorManager.self) private var trezorManager
    @Environment(JadeManager.self) private var jadeManager
    @Environment(HwWalletManager.self) private var hwWalletManager
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var navigation: NavigationViewModel

    let config: HardwareConnectSheetItem

    @State private var viewModel: HwConnectViewModel
    @State private var showBluetoothAlert = false

    init(service: HwConnectServicing, config: HardwareConnectSheetItem) {
        self.config = config
        _viewModel = State(initialValue: HwConnectViewModel(service: service))
    }

    var body: some View {
        Sheet(id: .hardwareConnect, data: config) {
            ZStack {
                currentPhaseView
                    .id(viewModel.phase)
                    .transition(pushTransition)
            }
            .animation(.easeInOut(duration: 0.3), value: viewModel.phase)
        }
        .onChange(of: trezorManager.pairingCodeRequestID) { _, _ in
            if trezorManager.showPairingCode {
                viewModel.onPairingCodeRequested()
            }
        }
        .onChange(of: jadeManager.isUnlocking) { _, isUnlocking in
            viewModel.onUnlockingChanged(isUnlocking)
        }
        .onChange(of: viewModel.isConnecting) { _, connecting in
            sheets.hardwareConnectHandlesPairing = connecting
        }
        .onChange(of: connectedWalletKey) { _, _ in
            viewModel.onWalletsUpdated(hwWalletManager.wallets)
        }
        .task {
            viewModel.onFinished = {
                sheets.hideSheet()
                navigation.reset()
                app.requestedHomePage = 0
            }
        }
        .onChange(of: sheets.activeSheetConfiguration?.id) { _, id in
            // As the sheet starts closing, before its animation ends, so a photo still being read is dropped.
            if id != .hardwareConnect {
                viewModel.reset()
            }
        }
        .onDisappear {
            viewModel.reset()
            sheets.hardwareConnectHandlesPairing = false
        }
        .alert(bluetoothAlertTitle, isPresented: $showBluetoothAlert) {
            Button(t("common__cancel"), role: .cancel) {}
            Button(t("hardware__bluetooth_open_settings")) { openSettings() }
            // A Jade in QR mode needs no Bluetooth.
            Button(t("hardware__connect_qr")) { viewModel.onUseQrCode() }
        } message: {
            Text(bluetoothAlertMessage)
        }
    }

    @ViewBuilder
    private var currentPhaseView: some View {
        switch viewModel.phase {
        case .intro:
            introStep
        case .searching:
            HwSearchingView(
                errorMessage: viewModel.errorMessage,
                onUseQrCode: viewModel.onUseQrCode,
                onCancel: { sheets.hideSheet() }
            )
        case .qrScan:
            HwQrScanView(
                pinReply: viewModel.qrPinReply,
                isWorking: viewModel.isConnecting,
                errorMessage: viewModel.errorMessage,
                onScanned: viewModel.onQrScanned,
                onPinReplyDone: viewModel.onQrPinReplyDone,
                onCancel: {
                    viewModel.reset()
                    sheets.hideSheet()
                }
            )
        case .found:
            HwFoundView(
                deviceModel: foundDeviceModel,
                vendor: viewModel.vendor,
                isConnecting: viewModel.isConnecting,
                isUnlocking: viewModel.isUnlocking,
                errorMessage: viewModel.errorMessage,
                onConnect: viewModel.onConnect,
                onCancel: {
                    viewModel.cancelConnect()
                    sheets.hideSheet()
                }
            )
        case .paired:
            HwPairedView(
                deviceName: viewModel.deviceName,
                balanceSats: viewModel.balanceSats,
                isBalanceLoaded: viewModel.isBalanceLoaded,
                labelText: labelBinding,
                onPassphrase: viewModel.onPassphraseClick,
                onFinish: viewModel.onFinish,
                vendor: viewModel.vendor
            )
        case .passphrase:
            HwPassphraseView(
                passphrase: passphraseBinding,
                isSubmitting: viewModel.isSubmittingPassphrase,
                errorMessage: viewModel.errorMessage,
                onBack: viewModel.onPassphraseBack,
                onContinue: viewModel.onPassphraseSubmit
            )
        case .passphrasePaired:
            HwPairedView(
                deviceName: viewModel.deviceName,
                balanceSats: viewModel.balanceSats,
                isBalanceLoaded: viewModel.isBalanceLoaded,
                labelText: labelBinding,
                onPassphrase: viewModel.onPassphraseClick,
                onFinish: viewModel.onFinish,
                vendor: viewModel.vendor,
                isPassphraseWallet: true
            )
        case .pairCode:
            HwPairCodeView(onSubmit: { trezorManager.submitPairingCode($0) })
                .id(trezorManager.pairingCodeRequestID)
        }
    }

    /// Steps slide in from the trailing edge as the flow advances, mirroring the push transitions of
    /// the app's other multi-step sheets, without a `NavigationStack` (which would draw its own
    /// background over the sheet gradient). Cancel and back still dismiss the sheet.
    private var pushTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: .trailing),
            removal: .move(edge: .leading)
        )
    }

    // MARK: - Intro step

    private var introStep: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("hardware__intro_title"))
                .padding(.horizontal, 16)

            Image(decorative: "hw-intro-devices")
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 256, maxHeight: 256)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 32)
                .layoutPriority(-1)

            VStack(alignment: .leading, spacing: 0) {
                DisplayText(t("hardware__intro_header"), accentColor: .blueAccent)

                BodyMText(t("hardware__intro_text"))
                    .padding(.top, 8)

                HStack(spacing: 16) {
                    CustomButton(title: t("common__cancel"), variant: .secondary, shouldExpand: true) {
                        sheets.hideSheet()
                    }
                    .accessibilityIdentifier("HardwareWalletIntroCancel")

                    CustomButton(title: t("common__continue"), shouldExpand: true) {
                        onContinueTapped()
                    }
                    .accessibilityIdentifier("HardwareWalletIntroContinue")
                }
                .padding(.top, 32)
                .padding(.bottom, 16)
            }
            .padding(.horizontal, 16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HardwareWalletIntroScreen")
    }

    private func onContinueTapped() {
        if isBluetoothUsable {
            viewModel.onIntroContinue()
        } else {
            showBluetoothAlert = true
        }
    }

    // MARK: - Helpers

    private var foundDeviceModel: String {
        viewModel.foundDeviceModel.isEmpty ? viewModel.vendor.modelName : viewModel.foundDeviceModel
    }

    private var labelBinding: Binding<String> {
        Binding(get: { viewModel.labelInput }, set: { viewModel.onLabelChange($0) })
    }

    private var passphraseBinding: Binding<String> {
        Binding(get: { viewModel.passphraseInput }, set: { viewModel.onPassphraseChange($0) })
    }

    /// Changes whenever the wallet list changes for the paired device, so the Paired step picks up
    /// its balance and its newly watched passphrase wallets as they land.
    private var connectedWalletKey: String {
        guard let deviceId = viewModel.pairedDeviceId else { return "" }
        return hwWalletManager.wallets
            .filter { $0.deviceIds.contains(deviceId) }
            // The load state too: an empty wallet's first report changes nothing else, and the Paired copy waits on it.
            .map { "\($0.id)\u{1}\($0.name)\u{1}\($0.balanceSats)\u{1}\($0.isBalanceLoaded)" }
            .joined(separator: "\u{1f}")
    }

    private var isBluetoothUsable: Bool {
        // The Jade emulator is reached over TCP, so a simulator without Bluetooth can still connect.
        if Env.jadeEmulatorEnabled {
            return true
        }
        switch trezorManager.bluetoothState {
        case .poweredOn, .unknown, .resetting:
            return true
        default:
            return false
        }
    }

    private var bluetoothAlertTitle: String {
        switch trezorManager.bluetoothState {
        case .poweredOff: return t("hardware__bluetooth_off_title")
        case .unauthorized: return t("hardware__bluetooth_unauthorized_title")
        case .unsupported: return t("hardware__bluetooth_unsupported_title")
        default: return t("hardware__bluetooth_unavailable_title")
        }
    }

    private var bluetoothAlertMessage: String {
        switch trezorManager.bluetoothState {
        case .poweredOff: return t("hardware__bluetooth_off_text")
        case .unauthorized: return t("hardware__bluetooth_unauthorized_text")
        case .unsupported: return t("hardware__bluetooth_unsupported_text")
        default: return t("hardware__bluetooth_unavailable_text")
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
