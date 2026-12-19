import BitkitCore
import SwiftUI

enum ReceiveRoute: Hashable {
    case usdt
    case qr(tab: ReceiveQr.ReceiveTab?)
    case edit(tab: ReceiveQr.ReceiveTab, onchainOnly: Bool, keepsTagsInDraft: Bool = false)
    case tag

    var requiresInvoiceRefresh: Bool {
        switch self {
        case .qr, .edit, .tag:
            return true
        case .usdt:
            return false
        }
    }
}

struct ReceiveConfig {
    let initialRoute: ReceiveRoute
    let hardwareWalletId: String?

    init(view: ReceiveRoute = .qr(tab: nil), hardwareWalletId: String? = nil) {
        initialRoute = view
        self.hardwareWalletId = hardwareWalletId
    }
}

struct ReceiveSheetItem: SheetItem {
    let id: UUID
    let size: SheetSize = .large
    let initialRoute: ReceiveRoute
    let hardwareWalletId: String?

    init(id: UUID = UUID(), initialRoute: ReceiveRoute = .qr(tab: nil), hardwareWalletId: String? = nil) {
        self.id = id
        self.initialRoute = initialRoute
        self.hardwareWalletId = hardwareWalletId
    }
}

struct ReceiveSheet: View {
    @EnvironmentObject private var tagManager: TagManager
    @EnvironmentObject private var wallet: WalletViewModel
    @Environment(TrezorManager.self) private var trezorManager

    let config: ReceiveSheetItem

    @State private var navigationPath: [ReceiveRoute] = []
    @State private var isUsdtSelected: Bool?
    @State private var presentationIsReady = false

    private var usesUsdtHeader: Bool {
        switch navigationPath.last ?? config.initialRoute {
        case .usdt: isUsdtSelected ?? true
        case let .qr(tab): isUsdtSelected ?? (tab == .usdt)
        default: false
        }
    }

    var body: some View {
        Sheet(id: .receive, data: config, dragIndicatorInset: usesUsdtHeader ? 8 : 12) {
            NavigationStack(path: $navigationPath) {
                viewForRoute(config.initialRoute)
                    .navigationDestination(for: ReceiveRoute.self) { route in
                        viewForRoute(route)
                    }
            }
            .id(config.id)
        }
        .offlineSheetOverlay(title: t("wallet__receive"), isEnabled: config.initialRoute != .usdt)
        .sheet(isPresented: reconnectPairingBinding) {
            HardwarePairingSheet(config: HardwarePairingSheetItem())
        }
        .onAppear {
            navigationPath = []
            wallet.invoiceAmountSats = 0
            wallet.invoiceNote = ""
            tagManager.clearSelectedTags()
            presentationIsReady = true
        }
        .task(id: presentationIsReady ? config.id : nil) {
            guard presentationIsReady, config.initialRoute.requiresInvoiceRefresh else { return }
            // The QR owns the refresh while that page is visible.
            if case .qr = config.initialRoute {
                return
            }
            _ = try? await wallet.refreshReceiveRequest(forceRefreshBolt11: true, resetTags: true)
        }
        .onDisappear {
            presentationIsReady = false
        }
    }

    private var reconnectPairingBinding: Binding<Bool> {
        Binding(
            get: { trezorManager.showPairingCode },
            set: { isPresented in
                if !isPresented, trezorManager.showPairingCode {
                    trezorManager.cancelPairingCode()
                }
            }
        )
    }

    @ViewBuilder
    private func viewForRoute(_ route: ReceiveRoute) -> some View {
        switch route {
        case .usdt:
            ReceiveQr(
                navigationPath: $navigationPath, tab: .usdt, hardwareWalletId: config.hardwareWalletId,
                presentationIsReady: presentationIsReady, onUsdtSelectionChange: { isUsdtSelected = $0 }
            )
        case let .qr(tab):
            ReceiveQr(
                navigationPath: $navigationPath,
                tab: tab,
                hardwareWalletId: config.hardwareWalletId,
                presentationIsReady: presentationIsReady,
                onUsdtSelectionChange: { isUsdtSelected = $0 }
            )
        case let .edit(tab, onchainOnly, keepsTagsInDraft):
            ReceiveEdit(navigationPath: $navigationPath, sourceTab: tab, onchainOnly: onchainOnly, keepsTagsInDraft: keepsTagsInDraft)
        case .tag:
            ReceiveTag(navigationPath: $navigationPath, keepsTagsInDraft: tagEditorUsesDraft)
        }
    }

    private var tagEditorUsesDraft: Bool {
        guard case let .edit(_, _, keepsTagsInDraft) = navigationPath.dropLast().last ?? config.initialRoute else {
            return false
        }
        return keepsTagsInDraft
    }
}
