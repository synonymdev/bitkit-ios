import BitkitCore
import SwiftUI

struct MainNavView: View {
    private let canHandleDeepLinks: Bool

    @EnvironmentObject private var app: AppViewModel
    @Environment(CameraManager.self) private var cameraManager
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var notificationManager: PushNotificationManager
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager
    @EnvironmentObject private var scannerManager: ScannerManager
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var wallet: WalletViewModel
    @EnvironmentObject private var transfer: TransferViewModel
    @Environment(TrezorManager.self) private var trezorManager
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(UsdtWalletManager.self) private var usdt
    @Environment(\.scenePhase) var scenePhase

    @State private var usdtReceipts = UsdtReceiptQueue()
    @State private var sparkTransfer = SparkTransferFlow()
    @State private var showClipboardAlert = false
    @State private var clipboardUri: String?
    @State private var didResumePendingPubkyProfileSetup = false
    init(canHandleDeepLinks: Bool = true) {
        self.canHandleDeepLinks = canHandleDeepLinks
    }

    private func isContactDeepLinkReady(for linkPublicKey: String? = nil) -> Bool {
        canRoutePubkyContactLink(
            isPaykitUIActive: PaykitFeatureFlags.isUIEnabled,
            isPubkyInitialized: pubkyProfile.isInitialized,
            hasLoadedContacts: contactsManager.hasLoaded,
            hasSignedInIdentity: pubkyProfile.isAuthenticated,
            isOwnLink: PubkyPublicKeyFormat.matches(linkPublicKey, pubkyProfile.publicKey)
        )
    }

    private var canPrepareContactDeepLink: Bool {
        !PaykitFeatureFlags.isUIEnabled || (pubkyProfile.isInitialized && !pubkyProfile.isRestoringSession)
    }

    private var pendingProfileSetupResumeState: PendingProfileSetupResumeState {
        resolvePendingProfileSetupResumeState(
            isProfileSetupPending: pubkyProfile.isProfileSetupPending,
            isAuthenticated: pubkyProfile.isAuthenticated,
            hasActiveSheet: sheets.activeSheetConfiguration != nil,
            isReplacingSheet: sheets.isReplacingSheet,
            currentRoute: navigation.currentRoute
        )
    }

    private var canPresentUsdtReceipt: Bool {
        scenePhase == .active && !wallet.isRestoringWallet && !usdt.isSendPresented
            && sheets.canPresentReceivedTx && navigation.currentRoute != .usdtDepositHistory
    }

    private func presentUsdtReceipt() {
        guard let tx = usdtReceipts.takeNext(canPresent: canPresentUsdtReceipt) else { return }
        sheets.showSheet(.receivedTx, data: ReceivedTxSheetDetails(type: .onchain, usdtAmount: tx.amount, usdtTransferId: tx.id))
    }

    // Delay constants for clipboard processing
    private static let nodeReadyDelayNanoseconds: UInt64 = 500_000_000 // 0.5 seconds
    private static let statePropagationDelayNanoseconds: UInt64 = 500_000_000 // 0.5 seconds

    private var navigationStack: some View {
        NavigationStack(path: $navigation.path) {
            navigationContent
        }
        .environment(sparkTransfer)
        .onChange(of: SparkManager.shared.isReady, initial: true) { _, isReady in
            // A relaunch cut short the claims it took back; they go on once Spark can quote them.
            if isReady {
                sparkTransfer.resumeSentDeposits()
            }
        }
        .onReceive(OnchainSendAttemptService.localResolutionPublisher.receive(on: DispatchQueue.main)) { resolution in
            // The swipe's funding can resolve while another screen of the transfer shows.
            guard resolution.isSparkFunding else { return }
            _ = sparkTransfer.followIfOwned(txid: resolution.txid, attemptId: resolution.attemptId)
        }
        .onChange(of: pendingProfileSetupResumeState, initial: true) { _, resumeState in
            guard resumeState.shouldResume(didResume: &didResumePendingPubkyProfileSetup) else { return }
            navigation.navigate(.createProfile)
        }
    }

    private var navigationWithGeneralSheets: some View {
        navigationStack
            .sheet(
                item: $sheets.addTagSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.addTag, reason: "Add tag sheet dismissed")
                }
            ) {
                config in AddTagSheet(config: config)
            }
            .sheet(
                item: $sheets.boostSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.boost, reason: "Boost sheet dismissed")
                }
            ) {
                config in BoostSheet(config: config)
            }
            .sheet(
                item: $sheets.backupSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.backup, reason: "Backup sheet dismissed")
                    app.ignoreBackup()
                }
            ) {
                config in BackupSheet(config: config)
            }
            .sheet(
                item: $sheets.connectionClosedSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.connectionClosed, reason: "Connection closed sheet dismissed")
                }
            ) {
                config in ConnectionClosedSheet(config: config)
            }
            .sheet(
                item: $sheets.transferUnavailableSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.transferUnavailable, reason: "Transfer unavailable sheet dismissed")
                }
            ) {
                config in TransferUnavailableSheet(config: config)
            }
            .sheet(
                item: $sheets.highBalanceSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.highBalance, reason: "High balance sheet dismissed")
                    app.ignoreHighBalance()
                }
            ) {
                config in HighBalanceSheet(config: config)
            }
            .sheet(
                item: $sheets.lnurlAuthSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.lnurlAuth, reason: "LNURL auth sheet dismissed")
                }
            ) {
                config in LnurlAuthSheet(config: config)
            }
            .sheet(
                item: $sheets.pubkyAuthApprovalSheetItem,
                onDismiss: {
                    sheets.hideDismissedSheet(.pubkyAuthApproval, reason: "Pubky auth approval sheet dismissed")
                }
            ) { config in
                PubkyAuthApprovalSheet(config: config)
                    .onAppear { sheets.markSheetShown(.pubkyAuthApproval, presentationID: config.presentationID) }
            }
            .sheet(
                item: $sheets.lnurlWithdrawSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.lnurlWithdraw, reason: "LNURL withdraw sheet dismissed")
                }
            ) {
                config in LnurlWithdrawSheet(config: config)
            }
            .sheet(
                item: $sheets.notificationsSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.notifications, reason: "Notifications sheet dismissed")
                    app.hasSeenNotificationsIntro = true
                }
            ) {
                config in NotificationsSheet(config: config)
            }
    }

    private var navigationWithPaykitSheets: some View {
        navigationWithGeneralSheets
            .sheet(
                item: $sheets.paymentRequestsSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.paymentRequests, reason: "Payment requests sheet dismissed")
                }
            ) {
                config in PaymentRequestsSheet(config: config)
            }
            .sheet(
                item: $sheets.subscriptionSheetItem,
                // By presentation, so a late dismissal never closes the next subscription sheet shown in its place.
                onDismiss: { sheets.hideDismissedSheet(.subscription, reason: "Subscription sheet dismissed") },
                content: subscriptionSheet
            )
    }

    private func subscriptionSheet(_ config: SubscriptionSheetItem) -> some View {
        SubscriptionSheet(config: config)
            .onAppear { sheets.markSheetShown(.subscription, presentationID: config.presentationID) }
    }

    private var navigationWithReceiveSheets: some View {
        navigationWithPaykitSheets
            .sheet(
                item: $sheets.receiveSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.receive, reason: "Receive sheet dismissed")
                }
            ) {
                config in ReceiveSheet(config: config)
            }
            .sheet(
                item: $sheets.receivedTxSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.receivedTx, reason: "Received transaction sheet dismissed")
                    usdtReceipts.didDismiss()
                    presentUsdtReceipt()
                }
            ) {
                config in ReceivedTx(config: config)
            }
            .sheet(
                item: $sheets.btcpayConnectionSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.btcpayConnection, reason: "BTCPay connection sheet dismissed")
                }
            ) {
                config in BTCPayConnectionSheet(config: config)
            }
            .sheet(
                item: $sheets.scannerSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.scanner, reason: "Scanner sheet dismissed")
                }
            ) {
                config in ScannerSheet(config: config)
            }
            .sheet(
                item: $sheets.securitySheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.security, reason: "Security sheet dismissed")
                }
            ) {
                config in SecuritySheet(config: config)
            }
    }

    private var navigationWithPaymentSheets: some View {
        navigationWithReceiveSheets
            .sheet(item: $sheets.usdtIntroSheetItem, onDismiss: {
                sheets.hideSheetIfActive(.usdtIntro, reason: "USDT intro dismissed")
            }) { config in
                UsdtIntroSheet(config: config)
            }
            .sheet(item: $sheets.contactRestartSheetItem, onDismiss: {
                sheets.hideSheetIfActive(.contactRestart, reason: "Contact restart dismissed")
            }) { config in
                ContactRestartSheet(config: config)
            }
            .sheet(
                item: $sheets.quickpaySheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.quickpay, reason: "Quickpay sheet dismissed")
                    app.hasSeenQuickpayIntro = true
                }
            ) {
                config in QuickpaySheet(config: config)
            }
            .sheet(
                item: $sheets.nfcIntroSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.nfcIntro, reason: "NFC intro sheet dismissed")
                    app.hasSeenNfcIntro = true
                }
            ) {
                config in NfcIntroSheet(config: config)
            }
            .sheet(
                item: $sheets.sendSheetItem,
                // By presentation: one that closed while it still slid in is dismissed only after the next Send came up.
                onDismiss: {
                    sheets.hideDismissedSheet(.send, reason: "Send sheet dismissed")
                }
            ) { config in
                SendSheet(config: config)
                    .onAppear { sheets.markSheetShown(.send, presentationID: config.id) }
            }
            .sheet(
                item: $sheets.forceTransferSheetItem,
                onDismiss: {
                    sheets.hideDismissedSheet(.forceTransfer, reason: "Force transfer sheet dismissed")
                }
            ) { config in
                ForceTransferSheet(config: config)
                    .onAppear { sheets.markSheetShown(.forceTransfer, presentationID: config.presentationID) }
            }
            .sheet(
                item: $sheets.widgetsSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.widgets, reason: "Widgets sheet dismissed")
                }
            ) {
                config in WidgetsSheet(config: config)
            }
    }

    private var navigationWithHardwareSheets: some View {
        navigationWithPaymentSheets
            .sheet(
                item: $sheets.hardwareConnectSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.hardwareConnect, reason: "Hardware connect sheet dismissed")
                }
            ) {
                config in HardwareConnectSheet(config: config)
            }
            .sheet(
                item: $sheets.hardwarePairingSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.hardwarePairing, reason: "Hardware pairing sheet dismissed")
                }
            ) {
                config in HardwarePairingSheet(config: config)
            }
            .sheet(
                item: $sheets.renameHardwareWalletSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.renameHardwareWallet, reason: "Rename hardware wallet sheet dismissed")
                }
            ) {
                config in RenameHardwareWalletSheet(config: config)
            }
            .onChange(of: trezorManager.showPairingCode) { _, needsCode in
                // A hardware device asked for its one-time pairing code (e.g. during reconnect);
                // surface the app-wide Pair Device sheet. Hidden again once submitted/cancelled.
                if needsCode {
                    guard !sheets.hardwareConnectHandlesPairing else { return }
                    if let activeId = sheets.activeSheetConfiguration?.id,
                       activeId == .send || activeId == .receive
                    {
                        return
                    }
                    sheets.showSheet(.hardwarePairing)
                } else {
                    sheets.hideSheetIfActive(.hardwarePairing, reason: "Pairing code resolved")
                }
            }
    }

    private var navigationWithReceipts: some View {
        navigationWithHardwareSheets
            .task(id: scenePhase) {
                guard usdt.isConfigured, scenePhase == .active else { return }
                while !Task.isCancelled {
                    if usdt.shouldRefresh(enabled: settings.isUsdtEnabled) {
                        await usdt.refresh(includeHistory: true)
                    }
                    let pending = usdt.transfers.contains { $0.status == .pending }
                    try? await Task.sleep(for: .seconds(pending ? 10 : 30))
                }
            }
            .onReceive(usdt.receivedTxPublisher) { tx in
                guard !wallet.isRestoringWallet else { return }
                usdtReceipts.append(tx)
                presentUsdtReceipt()
            }
            .onChange(of: canPresentUsdtReceipt) { _, ready in
                if ready {
                    presentUsdtReceipt()
                }
            }
            .onChange(of: wallet.isRestoringWallet) { _, restoring in
                if restoring {
                    usdtReceipts.removeAll()
                }
            }
            .onReceive(hwWalletManager.receivedTxPublisher) { tx in
                // New inbound transaction to a watched hardware wallet — show the received celebration.
                sheets.showSheet(.receivedTx, data: ReceivedTxSheetDetails(type: .onchain, sats: tx.sats))
            }
            .accentColor(.white)
            .overlay {
                TabBar()
                    .ignoresSafeArea(.keyboard)
                DrawerView()
            }
            .onChange(of: sheets.activeSheetConfiguration?.id) { _, sheet in
                if sheet == .receivedTx {
                    usdtReceipts.didPresent()
                }
                if sheet != nil {
                    app.showDrawer = false
                }
            }
    }

    var body: some View {
        deepLinkTriggers
            .alert(
                t("other__clipboard_redirect_title"),
                isPresented: $showClipboardAlert
            ) {
                Button(t("common__ok")) {
                    processClipboardUri()
                }
                Button(t("common__dialog_cancel"), role: .cancel) {
                    clipboardUri = nil
                }
            } message: {
                Text(t("other__clipboard_redirect_msg"))
            }
            .modifier(PayAgainAlert())
    }

    /// The modifiers come in groups, each its own `some View`, so no one expression grows too long to type-check in time.
    private var permissionObservers: some View {
        navigationWithReceipts
            .onChange(of: scenePhase, initial: true) { _, newPhase in
                if newPhase == .active {
                    // The user can have changed them in OS settings. This view comes up later than the app, as after a PIN.
                    notificationManager.updateNotificationPermission()
                    cameraManager.refreshPermission()
                }
            }
            .onChange(of: scenePhase, initial: true) { _, newPhase in
                guard newPhase == .active else { return }
                handleClipboardIfEnabled()
            }
            .onChange(of: notificationManager.authorizationStatus) { _, newStatus in
                // Handle notification permission changes
                if newStatus == .authorized {
                    if Env.paykitPushRelayOrigin != nil {
                        guard settings.enableNotifications else { return }
                        PushNotificationManager.registerIfEnabled(authorized: true)
                    } else {
                        settings.enableNotifications = true
                        notificationManager.requestPermission(enableOnGrant: false)
                    }
                    refreshSubscriptionReminders()
                } else {
                    settings.enableNotifications = false
                    notificationManager.unregister()
                    Task { await WakeManager.shared.unregister() }
                }
            }
            .onChange(of: settings.enableNotifications) { _, newValue in
                // Handle notification enable/disable
                if newValue {
                    // Request permission in case user was not prompted yet
                    notificationManager.requestPermission(enableOnGrant: false)
                    refreshSubscriptionReminders()
                } else {
                    // Disable notifications (unregister)
                    notificationManager.unregister()
                    Task { await WakeManager.shared.unregister() }
                    PaykitSubscriptionReminders.fromScreen(refresh: false)
                    PaykitAllowanceNotifier.removeAllInsufficientBalance()
                }
            }
    }

    private var sessionLinkTriggers: some View {
        permissionObservers
            .onAppear { app.contactLinks.mounted(isSceneActive: scenePhase == .active) }
            .onDisappear { app.contactLinks.unmounted() }
            .task(id: canHandleDeepLinks) {
                guard canHandleDeepLinks else { return }
                await handlePendingDeepLink()
            }
            .onChange(of: app.pendingDeepLinkURL) { _, url in
                guard canHandleDeepLinks, url != nil else { return }
                Task { await handlePendingDeepLink() }
            }
            .onChange(of: pubkyProfile.isDeletingProfile) {
                // A deletion that starts ends a contact link's preparation; one that ends starts it again.
                guard canHandleDeepLinks, let url = app.pendingDeepLinkURL, PubkyContactLink.matches(url) else { return }
                Task { await handlePendingDeepLink() }
            }
            .onReceive(PubkyProfileManager.sessionSettledPublisher) { _ in
                // A contact link a sign-out or sign-in overtook routes for the session it settled on.
                guard canHandleDeepLinks, let url = app.pendingDeepLinkURL, PubkyContactLink.matches(url) else { return }
                Task { await handlePendingDeepLink() }
            }
    }

    private var sceneLinkTriggers: some View {
        sessionLinkTriggers
            .onChange(of: sheets.isPubkyAuthApprovalShownOrPending) { _, isShownOrPending in
                pubkyAuthApprovalChanged(isShownOrPending: isShownOrPending)
            }
            .onChange(of: scenePhase) { _, phase in
                app.contactLinks.sceneChanged(isActive: phase == .active)
            }
            .task(id: scenePhase == .active) { await handleContactLinkOnActiveScene() }
    }

    private func pubkyAuthApprovalChanged(isShownOrPending: Bool) {
        guard canHandleDeepLinks, !isShownOrPending else { return }
        Task {
            try? await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds))
            await handlePendingDeepLink()
        }
    }

    private func handleContactLinkOnActiveScene() async {
        guard scenePhase == .active, canHandleDeepLinks,
              let url = app.pendingDeepLinkURL, PubkyContactLink.matches(url)
        else { return }
        await handlePendingDeepLink()
    }

    private var deepLinkTriggers: some View {
        sceneLinkTriggers
            .task(id: wallet.nodeLifecycleState == .running) {
                guard canHandleDeepLinks,
                      wallet.nodeLifecycleState == .running,
                      let url = app.pendingDeepLinkURL,
                      !PubkyContactLink.matches(url)
                else { return }
                await handlePendingDeepLink()
            }
            .onChange(of: canPrepareContactDeepLink) { _, canPrepare in
                guard canHandleDeepLinks, canPrepare, let url = app.pendingDeepLinkURL, PubkyContactLink.matches(url) else { return }
                Task { await handlePendingDeepLink() }
            }
            .onChange(of: isContactDeepLinkReady()) { _, isReady in
                guard canHandleDeepLinks, isReady, let url = app.pendingDeepLinkURL, PubkyContactLink.matches(url) else { return }
                Task { await handlePendingDeepLink() }
            }
    }

    // MARK: - Loading View

    private var pubkyLoadingView: some View {
        VStack {
            Spacer()
            ActivityIndicator()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pubkyInitializationErrorView(message: String) -> some View {
        VStack(spacing: 16) {
            Spacer()

            BodyMText(t("other__try_again"))

            BodySText(message, textColor: .white64)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)

            CustomButton(title: t("common__retry"), variant: .secondary) {
                await pubkyProfile.initialize()
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var navigationContent: some View {
        HomeScreen()
            .navigationDestination(for: Route.self) { destination(for: $0) }
    }

    /// The routes come in groups, each its own `some View`, so no one switch grows too long to type-check in time.
    @ViewBuilder
    private func destination(for route: Route) -> some View {
        switch route {
        case .contacts, .contactsIntro, .contactDetail, .contactSaved, .contactActivity, .assignActivityContact,
             .contactImportOverview, .contactImportSelect, .addContact, .editContact, .profile, .profileIntro,
             .pubkyChoice, .createProfile, .editProfile, .authorizedApps, .payContacts, .paymentRequests, .paymentRequestDetail,
             .subscriptions, .subscriptionDetail:
            contactsDestination(route)
        case .settings, .support, .languageSettings, .currencySettings, .unitSettings, .transactionSpeedSettings,
             .quickpay, .quickpayIntro, .customSpeedSettings, .tagSettings, .widgetsSettings, .notifications,
             .notificationsIntro, .hardwareWalletsSettings, .changePin, .dataBackups, .reset, .reportIssue,
             .appStatus, .coinSelection, .addressTypePreference, .connections, .connectionDetail,
             .sparkConnectionDetail, .sparkExitIntro, .sparkExitQuote, .sparkExitFunding, .sparkExitPay,
             .sparkExitConfirm, .sparkExitProgress, .sparkExitFeeBump, .closeConnection, .node,
             .electrumSettings, .rgsSettings, .addressViewer, .watchOnlyAccounts, .devSettings, .ldkDebug,
             .vssDebug, .probingTool, .legacyRnRecovery, .logs, .trezor:
            settingsDestination(route)
        default:
            walletDestination(route)
        }
    }

    private func walletDestination(_ route: Route) -> AnyView {
        switch route {
        case .activityList: return AnyView(AllActivityView())
        case let .activityDetail(activity): return AnyView(ActivityItemView(item: activity))
        case let .activityExplorer(activity): return AnyView(ActivityExplorerView(item: activity))
        case .buyBitcoin: return AnyView(BuyBitcoinView())
        case .savingsWallet: return AnyView(SavingsWalletScreen())
        case .spendingWallet: return AnyView(SpendingWalletScreen())
        case let .hardwareWallet(walletId): return AnyView(HardwareWalletScreen(walletId: walletId))
        case let .usdtWallet(send), let .usdtPayment(send): return AnyView(UsdtWalletScreen(send: send))
        case let .usdtActivity(transferId): return AnyView(UsdtActivityDetail(transferId: transferId))
        case .usdtDepositHistory: return AnyView(UsdtDepositHistoryView())
        case .scanner: return AnyView(ScannerScreen())

        // Transfer
        case .transferIntro: return AnyView(TransferIntroView())
        case .fundingOptions: return AnyView(FundingOptions())
        case .spendingIntro: return AnyView(SpendingIntroView())
        case let .spendingIntroHw(walletId): return AnyView(SpendingIntroView(walletId: walletId))
        case .spendingAmount: return AnyView(SpendingAmount())
        case let .spendingAmountHw(walletId): return AnyView(SpendingAmountHw(walletId: walletId))
        case let .spendingHwSign(walletId): return AnyView(SpendingHwSign(walletId: walletId))
        case .spendingHwSigned: return AnyView(SpendingHwSigned())
        case .spendingConfirm: return AnyView(SpendingConfirm())
        case .transferLearnMore: return AnyView(TransferLearnMoreView())
        case .settingUp: return AnyView(SettingUpView())
        case let .fundManual(nodeUri): return AnyView(FundManualSetupView(initialNodeUri: nodeUri))
        case let .fundManualAmount(lnPeer): return AnyView(FundManualAmountView(lnPeer: lnPeer))
        case let .fundManualConfirm(lnPeer, amountSats): return AnyView(FundManualConfirmView(lnPeer: lnPeer, amountSats: amountSats))
        case .fundManualSuccess: return AnyView(FundManualSuccessView())
        case let .lnurlChannel(channelData): return AnyView(LnurlChannel(channelData: channelData))
        case .savingsIntro: return AnyView(SavingsIntroView())
        case .savingsAvailability: return AnyView(SavingsAvailabilityView())
        case .savingsConfirm: return AnyView(SavingsConfirmView())
        case .savingsAdvanced: return AnyView(SavingsAdvancedView())
        case .savingsProgress: return AnyView(SavingsProgressView())

        // Shop
        case .shopIntro: return AnyView(ShopIntro())
        case .shopDiscover: return AnyView(ShopDiscover())
        case let .shopMain(page): return AnyView(ShopMain(page: page))

        // Widgets
        case .widgetsIntro: return AnyView(WidgetsIntroView())
        default:
            assertionFailure("No destination for \(route)")
            return AnyView(EmptyView())
        }
    }

    private func contactsDestination(_ route: Route) -> AnyView {
        switch route {
        // Profile & Contacts
        case .contacts:
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    ContactsDestinationView()
                } else {
                    ComingSoonScreen()
                }
            })
        case .contactsIntro:
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    ContactsIntroView()
                } else {
                    ComingSoonScreen()
                }
            })
        case let .contactDetail(publicKey):
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    ContactDetailView(publicKey: publicKey)
                } else {
                    paykitDisabledRedirectView
                }
            })
        case let .contactSaved(publicKey):
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    ContactDetailView(publicKey: publicKey, showsDeleteAction: true)
                } else {
                    paykitDisabledRedirectView
                }
            })
        case let .contactActivity(publicKey):
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    ContactActivityView(publicKey: publicKey)
                } else {
                    paykitDisabledRedirectView
                }
            })
        case let .assignActivityContact(activityId, walletId):
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    AssignActivityContactView(activityId: activityId, walletId: walletId)
                } else {
                    paykitDisabledRedirectView
                }
            })
        case .contactImportOverview:
            return AnyView(Group {
                if !PaykitFeatureFlags.isUIEnabled {
                    paykitDisabledRedirectView
                } else if let fallbackRoute = fallbackRouteForMissingPendingImport(hasPendingImport: contactsManager.hasPendingImport) {
                    missingPendingImportView(fallbackRoute: fallbackRoute)
                } else if let profile = contactsManager.pendingImportProfile {
                    ContactImportOverviewView(
                        profile: profile,
                        contacts: contactsManager.pendingImportContacts
                    )
                } else {
                    missingPendingImportView(fallbackRoute: .contacts)
                }
            })
        case .contactImportSelect:
            return AnyView(Group {
                if !PaykitFeatureFlags.isUIEnabled {
                    paykitDisabledRedirectView
                } else if let fallbackRoute = fallbackRouteForMissingPendingImport(hasPendingImport: contactsManager.hasPendingImport) {
                    missingPendingImportView(fallbackRoute: fallbackRoute)
                } else {
                    ContactImportSelectView(contacts: contactsManager.pendingImportContacts)
                }
            })
        case let .addContact(publicKey):
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    AddContactView(publicKey: publicKey)
                } else {
                    paykitDisabledRedirectView
                }
            })
        case let .editContact(publicKey):
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    EditContactView(publicKey: publicKey)
                } else {
                    paykitDisabledRedirectView
                }
            })
        case .profile:
            return AnyView(Group {
                if let initializationErrorMessage = pubkyProfile.initializationErrorMessage {
                    pubkyInitializationErrorView(message: initializationErrorMessage)
                } else if !pubkyProfile.isInitialized {
                    pubkyLoadingView
                } else {
                    ProfileDestinationView(hasSeenIntro: app.hasSeenProfileIntro)
                }
            })
        case .profileIntro: return AnyView(ProfileIntroView())
        case .pubkyChoice: return AnyView(PubkyChoiceView())
        case .createProfile: return AnyView(CreateProfileView())
        case .editProfile: return AnyView(EditProfileView())
        case .authorizedApps:
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    AuthorizedAppsView()
                } else {
                    paykitDisabledRedirectView
                }
            })
        case .payContacts:
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    PayContactsView()
                } else {
                    paykitDisabledRedirectView
                }
            })
        case .paymentRequests:
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    PaymentRequestsScreen()
                } else {
                    paykitDisabledRedirectView
                }
            })
        case let .paymentRequestDetail(id):
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    PaymentRequestDetailView(id: id)
                } else {
                    paykitDisabledRedirectView
                }
            })
        case let .subscriptions(showPayments):
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    SubscriptionsView(showPayments: showPayments)
                } else {
                    paykitDisabledRedirectView
                }
            })
        case let .subscriptionDetail(id):
            return AnyView(Group {
                if PaykitFeatureFlags.isUIEnabled {
                    SubscriptionDetailView(id: id)
                } else {
                    paykitDisabledRedirectView
                }
            })
        default:
            assertionFailure("No destination for \(route)")
            return AnyView(EmptyView())
        }
    }

    private func settingsDestination(_ route: Route) -> AnyView {
        switch route {
        // Settings
        case .settings: return AnyView(MainSettingsScreen())
        case .support: return AnyView(SupportScreen())

        // General settings
        case .languageSettings: return AnyView(LanguageSettingsScreen())
        case .currencySettings: return AnyView(LocalCurrencySettingsView())
        case .unitSettings: return AnyView(DefaultUnitSettingsView())
        case .transactionSpeedSettings: return AnyView(TransactionSpeedSettingsView())
        case .quickpay: return AnyView(QuickpaySettings())
        case .quickpayIntro: return AnyView(QuickpayIntroView())
        case .customSpeedSettings: return AnyView(CustomSpeedView())
        case .tagSettings: return AnyView(TagSettingsView())
        case .widgetsSettings: return AnyView(WidgetsSettingsScreen())
        case .notifications: return AnyView(NotificationsSettings())
        case .notificationsIntro: return AnyView(NotificationsIntro())
        case .hardwareWalletsSettings: return AnyView(HardwareWalletsSettingsScreen())

        // Security settings
        case .changePin: return AnyView(ChangePinScreen())

        // Backup settings
        case .dataBackups: return AnyView(DataBackupsScreen())
        case .reset: return AnyView(ResetScreen())

        // Support settings
        case let .reportIssue(prefill): return AnyView(ReportIssue(prefill: prefill))
        case .appStatus: return AnyView(AppStatusView())

        // Advanced settings
        case .coinSelection: return AnyView(CoinSelectionSettingsView())
        case .addressTypePreference: return AnyView(AddressTypePreferenceView())
        case .connections: return AnyView(LightningConnectionsView())
        case let .connectionDetail(channelId): return AnyView(LightningConnectionDetailView(channelId: channelId))
        case .sparkConnectionDetail: return AnyView(SparkConnectionDetailView())
        case .sparkExitIntro: return AnyView(SparkExitIntroView())
        case .sparkExitQuote: return AnyView(SparkExitQuoteView())
        case .sparkExitFunding: return AnyView(SparkExitFundingView())
        case .sparkExitPay: return AnyView(SparkExitPayView())
        case .sparkExitConfirm: return AnyView(SparkExitConfirmView())
        case .sparkExitProgress: return AnyView(SparkExitProgressView())
        case .sparkExitFeeBump: return AnyView(SparkExitFeeBumpView())
        case let .closeConnection(channel: channel): return AnyView(CloseConnectionConfirmation(channel: channel))
        case .node: return AnyView(NodeStateView())
        case .electrumSettings: return AnyView(ElectrumSettingsScreen())
        case .rgsSettings: return AnyView(RgsSettingsScreen())
        case .addressViewer: return AnyView(AddressViewer())
        case .watchOnlyAccounts: return AnyView(WatchOnlyAccountsView())
        case .devSettings: return AnyView(DevSettingsView())

        // Dev settings
        case .ldkDebug: return AnyView(LdkDebugScreen())
        case .vssDebug: return AnyView(VssDebugScreen())
        case .probingTool: return AnyView(ProbingToolScreen())
        case .legacyRnRecovery: return AnyView(LegacyRnRecoveryScreen())
        case .logs: return AnyView(LogView())
        case .trezor: return AnyView(TrezorRootView())
        default:
            assertionFailure("No destination for \(route)")
            return AnyView(EmptyView())
        }
    }

    private func missingPendingImportView(fallbackRoute: Route) -> some View {
        Color.customBlack
            .task {
                guard navigation.currentRoute?.isContactImportRoute == true else {
                    return
                }

                navigation.path = [fallbackRoute]
            }
    }

    private var paykitDisabledRedirectView: some View {
        Color.customBlack
            .task {
                navigation.reset()
            }
    }

    private func refreshSubscriptionReminders() {
        PaykitSubscriptionReminders.fromScreen(refresh: true)
    }

    private func handleClipboardIfEnabled() {
        guard settings.readClipboard, !showClipboardAlert, !sheets.isAnySheetOpen, !sheets.isReplacingSheet,
              !usdt.isSendPresented else { return }

        Task { @MainActor in
            let pasteboard = UIPasteboard.general
            let history = ClipboardPromptHistory()
            let changeCount = pasteboard.changeCount
            guard history.shouldInspect(changeCount: changeCount) else { return }

            let uri = pasteboard.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isSupported = if let uri, !uri.isEmpty {
                await ClipboardPromptValidator.isSupportedURI(
                    uri,
                    ownPublicKey: pubkyProfile.publicKey,
                    contacts: contactsManager.contacts,
                    isUsdtEnabled: settings.isUsdtEnabled && !usdt.isSendPresented
                )
            } else {
                false
            }

            guard scenePhase == .active, settings.readClipboard, !showClipboardAlert,
                  !sheets.isAnySheetOpen, !sheets.isReplacingSheet, !usdt.isSendPresented else { return }
            guard pasteboard.changeCount == changeCount else {
                handleClipboardIfEnabled()
                return
            }

            let shouldOffer = history.recordInspection(changeCount: changeCount, supportedValue: isSupported ? uri : nil)
            guard shouldOffer, isSupported, let uri else { return }

            clipboardUri = uri
            showClipboardAlert = true
        }
    }

    private func processClipboardUri() {
        guard let uri = clipboardUri else { return }

        Task { @MainActor in
            do {
                if let route = try resolveUsdtPaymentRoute(input: uri) {
                    guard !usdt.isSendPresented else { return }
                    let path = navigation.path
                    sheets.hideSheetBeforePerforming(reason: "Clipboard routed USDT payment") {
                        guard !usdt.isSendPresented, navigation.path == path else { return }
                        navigation.navigate(route)
                    }
                    clipboardUri = nil
                    return
                }
                if let route = resolvePastedPubkyRoute(
                    input: uri,
                    ownPublicKey: pubkyProfile.publicKey,
                    contacts: contactsManager.contacts
                ) {
                    navigation.navigate(route)
                    clipboardUri = nil
                    return
                }

                await wallet.waitForNodeToRun()
                try await Task.sleep(nanoseconds: Self.nodeReadyDelayNanoseconds)
                try await app.handleScannedData(
                    uri,
                    alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats
                )

                try await Task.sleep(nanoseconds: Self.statePropagationDelayNanoseconds)
                if shouldOpenPaymentSheet(for: uri) {
                    PaymentNavigationHelper.openPaymentSheet(
                        app: app,
                        currency: currency,
                        settings: settings,
                        sheetViewModel: sheets
                    )
                }
            } catch {
                if !(error is CancellationError) {
                    Logger.error(error, context: "Failed to read data from clipboard")
                    showScanError()
                }
            }

            // Clear stored URI after processing
            clipboardUri = nil
        }
    }

    private func shouldOpenPaymentSheet(for uri: String) -> Bool {
        !SamRockSetupRequest.isProtocolURL(uri) && !PubkyAuthRequest.isProtocolURL(uri)
    }

    private func handlePendingDeepLink() async {
        await app.contactLinks.handle(app: app, profile: pubkyProfile, contacts: contactsManager) {
            await app.routePendingDeepLinkIfReady(
                canHandleDeepLinks,
                nodeIsRunning: wallet.nodeLifecycleState == .running,
                pubkyContactsAreReady: isContactDeepLinkReady(for: app.pendingDeepLinkURL.flatMap(PubkyContactLink.publicKey))
            ) { url in
                await handleDeepLink(url)
            }
        }
    }

    private func handleDeepLink(_ url: URL) async {
        Logger.info("Received deeplink: \(sanitizedDeeplinkDescription(url))")

        // Web URLs from widgets (e.g. news article tap) bypass payment handling
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            await UIApplication.shared.open(url)
            return
        }

        do {
            if let route = try resolveUsdtPaymentRoute(input: url.absoluteString) {
                guard !usdt.isSendPresented else { return }
                let path = navigation.path
                sheets.hideSheetBeforePerforming(reason: "Deeplink routed USDT payment") {
                    guard !usdt.isSendPresented, navigation.path == path else { return }
                    navigation.navigate(route)
                }
                return
            }
            if PubkyContactLink.matches(url) {
                guard let publicKey = try pubkyContactPublicKeyForRouting(from: url, isPaykitUIActive: PaykitFeatureFlags.isUIEnabled)
                else { return }
                guard pubkyProfile.initializationErrorMessage == nil,
                      isContactDeepLinkReady(for: publicKey)
                else { throw ContactsManagerError.invalidPublicKey }

                routeContactLink(publicKey: publicKey)
                return
            }
            try await app.handleDeepLinkData(
                url.absoluteString,
                alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats
            )
            if shouldOpenPaymentSheet(for: url.absoluteString) {
                PaymentNavigationHelper.openPaymentSheet(
                    app: app,
                    currency: currency,
                    settings: settings,
                    sheetViewModel: sheets
                )
            }
        } catch is CancellationError {
            return
        } catch {
            Logger.error(error, context: "Failed to handle deeplink")
            app.toast(
                type: .error,
                title: t("other__scan_err_decoding"),
                description: t("other__scan__error__generic"),
                accessibilityIdentifier: "InvalidAddressToast"
            )
        }
    }

    /// Routes a contact link once nothing it started under has changed: the sign-in, the lock, the screen and the scan.
    private func routeContactLink(publicKey: String) {
        // A scan the user started, or a sheet still being replaced, keeps the screen; the link is not routed over it.
        guard !scannerManager.isUserScanRunning, !sheets.isReplacingSheet, !pubkyProfile.isRestoringSession else { return }
        let isUnlocked = app.lockCheck()
        let wasSignedOut = !pubkyProfile.isAuthenticated
        let session = pubkyProfile.currentSession
        let path = navigation.path
        let isCurrent = contactLinkCheck(isUnlocked: isUnlocked, session: session)
        // Signed out, it opens only as the public link of a wallet with no identity. Signed in, it needs the session
        // it started with; a sign-out or sign-in in flight leaves none and routes nothing, closing no sheet.
        guard isCurrent(), wasSignedOut || session != nil else { return }
        // The link routes from under any open sheet, as a USDT link does, only if nothing changed while it closed.
        sheets.hideSheetBeforePerforming(reason: "Deeplink routed contact") {
            guard isCurrent(), navigation.path == path, isContactDeepLinkReady(for: publicKey), !scannerManager.isUserScanRunning
            else { return }
            if wasSignedOut {
                _ = routePublicContactIfSignedOut(publicKey: publicKey, profile: pubkyProfile, navigation: navigation)
                return
            }
            scannerManager.configure(
                app: app,
                contactsManager: contactsManager,
                currency: currency,
                settings: settings,
                navigation: navigation,
                pubkyProfile: pubkyProfile,
                sheets: sheets,
                wallet: wallet,
                hwWalletManager: hwWalletManager
            )
            // Checked again on the turn the scan starts, after any work queued before it, and through the scan.
            Task {
                guard isCurrent(), navigation.path == path, isContactDeepLinkReady(for: publicKey), !scannerManager.isUserScanRunning,
                      !sheets.isAnySheetOpen, !sheets.isReplacingSheet
                else { return }
                await scannerManager.handleScan(publicKey, context: .main, isCurrent: isCurrent)
            }
        }
    }

    /// Whether a contact link is still the one the user opened: the app unlocked and active, no restore or deletion running,
    /// and the session it started with still signed in.
    private func contactLinkCheck(isUnlocked: @escaping () -> Bool, session: PubkyProfileManager.SignedInSession?) -> () -> Bool {
        let profile = pubkyProfile
        return {
            guard isUnlocked(), UIApplication.shared.applicationState == .active, !profile.isRestoringSession,
                  !profile.isDeletingProfile else { return false }
            return profile.currentSession == session
        }
    }

    private func showScanError() {
        app.toast(type: .error, title: t("other__qr_error_header"), description: t("other__qr_error_text"))
    }

    private func sanitizedDeeplinkDescription(_ url: URL) -> String {
        if let description = SamRockSetupRequest.sanitizedDescription(url.absoluteString) {
            return description
        }

        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.scheme ?? "unknown"
        }

        guard components.host != nil else {
            return components.scheme ?? "unknown"
        }

        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil

        return components.string ?? (url.scheme ?? "unknown")
    }
}

struct UsdtReceiptQueue {
    private var transfers: [UsdtTransfer] = []
    private var isPresenting = false

    mutating func append(_ transfer: UsdtTransfer) {
        guard !transfers.contains(where: { $0.id == transfer.id }) else { return }
        transfers.append(transfer)
    }

    mutating func takeNext(canPresent: Bool) -> UsdtTransfer? {
        guard canPresent, !isPresenting, !transfers.isEmpty else { return nil }
        didPresent()
        return transfers.removeFirst()
    }

    mutating func didPresent() {
        isPresenting = true
    }

    mutating func didDismiss() {
        isPresenting = false
    }

    mutating func removeAll() {
        transfers.removeAll()
    }
}
