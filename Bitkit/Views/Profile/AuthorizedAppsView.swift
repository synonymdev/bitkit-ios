import Paykit
import SwiftUI

extension PaykitAuthorizedApp {
    var title: String {
        if status == .thisDevice {
            return "Bitkit"
        }
        return displayName ?? Self.unnamedTitle(appId: appId)
    }

    static func unnamedTitle(appId: Data) -> String {
        t("authorized_apps__unnamed", variables: ["id": shortId(appId)])
    }

    /// Nil when the title already shows the App ID.
    var subtitle: String? {
        guard status == .thisDevice || displayName != nil else { return nil }
        return t("authorized_apps__app_id_short", variables: ["id": Self.shortId(appId)])
    }

    var displayName: String? {
        name.flatMap(Self.displayName)
    }

    /// An app chose its name itself, so it is shown literally. Nil when nothing of it can be seen.
    static func displayName(_ name: String) -> String? {
        let text = pubkyAuthLiteralText(name).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    var statusText: String? {
        switch status {
        case .thisDevice: t("authorized_apps__this_device")
        case .connected: nil
        case .expired: t("authorized_apps__expired")
        case .disconnected: t("authorized_apps__disconnected")
        }
    }

    var canDisconnect: Bool {
        switch status {
        case .connected, .expired: true
        case .thisDevice, .disconnected: false
        }
    }

    var disconnectDescription: String {
        switch kind {
        case .service: t("authorized_apps__disconnect_service", variables: ["name": title])
        case .wallet, .unknown: t("authorized_apps__disconnect_wallet")
        }
    }

    private static func shortId(_ appId: Data) -> String {
        "\(appId.hex.prefix(4))…\(appId.hex.suffix(4))"
    }
}

struct AuthorizedAppsView: View {
    enum Content: Equatable {
        case loading
        case apps([PaykitAuthorizedApp])
        /// Another app signs for this pubky, and only that one can list its apps.
        case otherSigner
        /// A newer Bitkit signed for this pubky.
        case updateRequired
        case failed

        init(_ error: Error) {
            self = switch error {
            case WalletError.NotSigner: .otherSigner
            case WalletError.UpdateRequired: .updateRequired
            default: .failed
            }
        }

        /// What shows after the apps couldn't be read. With `keepsShown`, what the user already sees stays: the list, unless nothing
        /// of it can be disconnected from here any more, or that another app manages the pubky.
        func afterFailedLoad(_ error: Error, keepsShown: Bool) -> Content {
            let failed = Content(error)
            guard keepsShown, failed.refusal == nil else { return failed }
            return switch self {
            case .apps, .otherSigner: self
            case .loading, .updateRequired, .failed: failed
            }
        }

        /// Whether the way to Pubky Ring is offered below the sentence: the Ring on this phone lists the apps.
        @MainActor func offersRing(
            publicKey: () -> String? = { PaykitWalletService.heldIdentity() },
            isManagedByRing: @MainActor (String?) -> Bool = { PubkyProfileManager.isManagedByRing(publicKey: $0) }
        ) -> Bool {
            self == .otherSigner && isManagedByRing(publicKey())
        }

        /// Whether the button to have Bitkit manage the pubky is offered below the sentence: its key is Bitkit's own.
        func offersManageHere(canManage: () -> Bool = { PaykitManageHere.canManage() }) -> Bool {
            self == .otherSigner && canManage()
        }

        /// What the screen says instead of the apps, without a way to try again.
        var refusal: String? {
            switch self {
            case .otherSigner: t("authorized_apps__other_signer")
            case .updateRequired: t("profile__update_required")
            case .loading, .apps, .failed: nil
            }
        }
    }

    private static let context = "AuthorizedAppsView"

    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var settings: SettingsViewModel

    var authorizedApps = PaykitAuthorizedApps()

    @State private var content = Content.loading
    @State private var offersRing = false
    @State private var offersManageHere = false
    @State private var isManaging = false
    @State private var isAskingBiometrics = false
    @State private var isCheckingPin = false
    @State private var isShown = false
    @State private var selectedApp: PaykitAuthorizedApp?
    @State private var disconnecting: Set<Data> = []

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("authorized_apps__title"))
                .padding(.horizontal, 16)

            switch content {
            case .loading:
                ActivityIndicator(size: 32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("AuthorizedAppsLoading")
            case let .apps(apps) where !apps.isEmpty:
                list(apps)
            case .apps:
                message(t("authorized_apps__empty"))
                    .accessibilityIdentifier("AuthorizedAppsEmpty")
            case .otherSigner:
                otherSigner
            case .updateRequired:
                message(t("profile__update_required"))
                    .accessibilityIdentifier("AuthorizedAppsUpdateRequired")
            case .failed:
                failure
            }
        }
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            // Back from Ring, which may have changed who signs.
            guard content == .otherSigner, !isManaging else { return }
            Task { await load(keepsShown: true) }
        }
        .task {
            let changes = NotificationCenter.default.notifications(named: PaykitAuthorizedApps.changedNotification)
            if let running = PaykitManageHere.current {
                await load(after: running)
            } else {
                await load()
            }
            for await _ in changes {
                await load(keepsShown: true)
            }
        }
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
        .fullScreenCover(isPresented: $isCheckingPin) {
            AuthCheck(
                onCancel: { isCheckingPin = false },
                onPinVerified: {
                    isCheckingPin = false
                    Task { await manageHere() }
                }
            )
        }
        .sheet(item: $selectedApp) { selected in
            AuthorizedAppDetailsSheet(app: selected, isDisconnecting: disconnecting.contains(selected.id)) {
                Task { await disconnect(selected) }
            }
        }
    }

    private func list(_ apps: [PaykitAuthorizedApp]) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                ForEach(apps) { app in
                    Button {
                        selectedApp = app
                    } label: {
                        SettingsRow(title: app.title, subtitle: app.subtitle, rightText: app.statusText)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("AuthorizedApp_\(app.appId.hex)")
                }
            }
            .padding(16)
            .bottomSafeAreaPadding()
        }
    }

    private func message(_ text: String) -> some View {
        BodyMText(text, textColor: .white64)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var otherSigner: some View {
        VStack(spacing: 16) {
            BodyMText(t("authorized_apps__other_signer"), textColor: .white64)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("AuthorizedAppsOtherSigner")
            if offersRing {
                CustomButton(title: t("other__contact_restart__open_ring"), variant: .secondary) {
                    await openRing()
                }
                .accessibilityIdentifier("AuthorizedAppsOpenRing")
            }
            if offersManageHere {
                CustomButton(title: t("authorized_apps__manage_here"), variant: .secondary, isLoading: isManaging) {
                    await onManageHere()
                }
                .accessibilityIdentifier("AuthorizedAppsManageHere")
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openRing() async {
        guard let url = PaykitRingLink.app, await UIApplication.shared.open(url) else {
            app.toast(type: .error, title: t("common__error"), description: t("other__try_again"))
            return
        }
    }

    /// The app's own check comes first, where one is on.
    private func onManageHere() async {
        guard !isManaging, !isCheckingPin, !isAskingBiometrics else { return }
        switch resolvePubkyApprovalLocalAuthMode(
            isPinEnabled: settings.pinEnabled, isBiometricEnabled: settings.useBiometrics, isBiometrySupported: BiometricAuth.isAvailable
        ) {
        case .authCheck:
            isCheckingPin = true
        case .biometrics:
            isAskingBiometrics = true
            let result = await BiometricAuth.authenticate()
            isAskingBiometrics = false
            switch result {
            case .success: await manageHere()
            case .cancelled: return
            case let .failed(message): app.toast(type: .error, title: t("pubky_auth__biometric_failed"), description: message)
            }
        case .none:
            await manageHere()
        }
    }

    /// Goes on when the user leaves the screen: they already confirmed it.
    private func manageHere() async {
        guard !isManaging else { return }
        isManaging = true
        defer { isManaging = false }
        do {
            try await PaykitManageHere.follow(PaykitManageHere.start()) {
                guard isShown else { return }
                app.toast(type: .info, title: t("subscriptions__pending"), description: t("subscriptions__unanswered_description"))
            }
        } catch {
            Logger.warn("Bitkit doesn't manage the pubky: \(PaykitWalletService.describe(error))", context: Self.context)
            let description = if case WalletError.UpdateRequired = error {
                t("profile__update_required")
            } else {
                t("other__try_again")
            }
            app.toast(type: .error, title: t("common__error"), description: description)
        }
        // Also after a failure, as signing can have come here before it.
        await load()
    }

    /// A screen that comes back while the takeover runs loads nothing until it is over.
    private func load(after running: Task<Void, Error>) async {
        (content, offersManageHere, isManaging) = (.otherSigner, true, true)
        defer { isManaging = false }
        _ = await running.result
        await load()
    }

    private var failure: some View {
        VStack(spacing: 8) {
            Spacer()
            SubtitleText(t("authorized_apps__load_error_title"))
                .multilineTextAlignment(.center)
            BodyMText(t("authorized_apps__try_again"), textColor: .white64)
                .padding(.bottom, 16)
            CustomButton(title: t("common__retry"), variant: .secondary) {
                content = .loading
                await load()
            }
            .accessibilityIdentifier("AuthorizedAppsRetry")
            Spacer()
        }
        .padding(.horizontal, 16)
    }

    /// - Parameter keepsShown: What the user already sees stays when the apps can't be read again. Not after a takeover, which can
    /// have changed who manages the pubky.
    private func load(keepsShown: Bool = false) async {
        guard PaykitManageHere.current == nil else { return }
        do {
            try await show(.apps(authorizedApps.load()))
        } catch is CancellationError {
            return
        } catch {
            Logger.error("Failed to load the apps: \(PaykitWalletService.describe(error))", context: Self.context)
            show(content.afterFailedLoad(error, keepsShown: keepsShown))
        }
    }

    /// The details that are open follow: they close with their app.
    private func show(_ newContent: Content) {
        content = newContent
        offersRing = newContent.offersRing()
        offersManageHere = newContent.offersManageHere()
        guard let selectedApp else { return }
        self.selectedApp = if case let .apps(apps) = newContent {
            apps.first { $0.id == selectedApp.id }
        } else {
            nil
        }
    }

    /// Goes on when the user leaves the screen: they already confirmed it.
    private func disconnect(_ selected: PaykitAuthorizedApp) async {
        guard disconnecting.insert(selected.id).inserted else { return }
        defer { disconnecting.remove(selected.id) }
        do {
            try await authorizedApps.disconnect(selected.appId)
        } catch {
            Logger.error("Failed to disconnect an app: \(PaykitWalletService.describe(error))", context: Self.context)
            let refused = Content(error)
            if refused.refusal != nil {
                show(refused)
            }
            app.toast(
                type: .error,
                title: t("authorized_apps__disconnect_error_title"),
                description: refused.refusal ?? t("authorized_apps__try_again")
            )
            return
        }
        // An app with a part of its access left stays in the list, and its details say so.
        await load()
    }
}

private struct AuthorizedAppDetailsSheet: View {
    let app: PaykitAuthorizedApp
    let isDisconnecting: Bool
    let onDisconnect: () -> Void

    @State private var showsConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("authorized_apps__details_title"))

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    if let name = app.displayName {
                        detail(t("authorized_apps__calls_itself"), name)
                    }
                    detail(t("authorized_apps__app_id"), app.appId.hex)
                    section(t("authorized_apps__permissions")) { permissions }
                    if let expiresAt = app.expiresAt {
                        detail(t("authorized_apps__expires"), DateFormatterHelpers.formatter(dateStyle: .medium).string(from: expiresAt))
                    }
                    if app.status == .disconnected {
                        BodySText(t("authorized_apps__disconnect_pending"), textColor: .white64)
                            .accessibilityIdentifier("AuthorizedAppPending")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if app.canDisconnect {
                CustomButton(title: t("authorized_apps__disconnect"), variant: .secondary, isLoading: isDisconnecting) {
                    showsConfirmation = true
                }
                .accessibilityIdentifier("AuthorizedAppDisconnect")
                .padding(.vertical, 16)
            }
        }
        .padding(.horizontal, 16)
        .background(Color.customBlack)
        .presentationDetents([.height(SheetSize.medium.height)])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(32)
        .alert(t("authorized_apps__disconnect_title"), isPresented: $showsConfirmation) {
            Button(t("authorized_apps__disconnect"), role: .destructive, action: onDisconnect)
            Button(t("common__dialog_cancel"), role: .cancel) {}
        } message: {
            Text(app.disconnectDescription)
        }
    }

    @ViewBuilder
    private var permissions: some View {
        switch app.kind {
        case .service:
            PubkyServicePermissions()
            BodySText(t("authorized_apps__cannot_spend"), textColor: .white64)
        case .wallet:
            BodySText(t("authorized_apps__wallet_permissions"), textColor: .textPrimary)
        case .unknown:
            BodySText(t("authorized_apps__permissions_unavailable"), textColor: .white64)
        }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        section(label) {
            BodySText(value, textColor: .textPrimary)
                .textSelection(.enabled)
        }
    }

    private func section(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(label, textColor: .white64)
            content()
        }
    }
}
