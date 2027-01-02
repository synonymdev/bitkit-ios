import Combine
import LDKNode
import Paykit
import SwiftUI
import UserNotifications

/// What the root of the app shows. The wipe gate wins over every other state, so nothing can be reached above it while a
/// wipe is pending or the lockout state cannot be verified.
enum AppRootContent: Equatable {
    case wipeGate
    case trezorEmulatorTest
    case migrationLoading
    case recovery
    case criticalUpdate
    case wallet

    static func resolve(
        isWipeGateUp: Bool,
        isTrezorEmulatorTesting: Bool,
        isShowingMigrationLoading: Bool,
        isRecoveryShown: Bool,
        hasCriticalUpdate: Bool
    ) -> AppRootContent {
        if isWipeGateUp {
            return .wipeGate
        }
        if isTrezorEmulatorTesting {
            return .trezorEmulatorTest
        }
        if isShowingMigrationLoading {
            return .migrationLoading
        }
        if isRecoveryShown {
            return .recovery
        }
        if hasCriticalUpdate {
            return .criticalUpdate
        }
        return .wallet
    }
}

/// What an existing wallet shows. Only its main view presents sheets, so nothing comes up by itself over the others.
enum ExistingWalletContent: Equatable {
    case connectionRecovery
    case initializing
    case restoreSuccess
    case pinCheck
    case main

    static func resolve(isEditingConnection: Bool, isInitializing: Bool, isRestoringWallet: Bool, isLocked: Bool) -> ExistingWalletContent {
        if isEditingConnection {
            return .connectionRecovery
        }
        // The wallet is being created or restored.
        if isInitializing {
            return .initializing
        }
        // Restored from backup, until its screen ends isRestoringWallet.
        if isRestoringWallet {
            return .restoreSuccess
        }
        return isLocked ? .pinCheck : .main
    }
}

struct AppScene: View {
    @Environment(\.scenePhase) var scenePhase
    @EnvironmentObject private var session: SessionManager
    @ObservedObject private var updates = AppUpdateService.shared

    @StateObject private var app: AppViewModel
    @StateObject private var navigation = NavigationViewModel()
    @StateObject private var network = NetworkMonitor()
    @StateObject private var sheets = SheetViewModel()
    @StateObject private var wallet: WalletViewModel
    @StateObject private var currency = CurrencyViewModel()
    @StateObject private var activity: ActivityListViewModel
    @StateObject private var feeEstimatesManager: FeeEstimatesManager
    @StateObject private var transfer: TransferViewModel
    @StateObject private var widgets = WidgetsViewModel()
    @State private var cameraManager = CameraManager.shared
    @StateObject private var pushManager = PushNotificationManager.shared
    @StateObject private var scannerManager = ScannerManager()
    @StateObject private var settings = SettingsViewModel.shared
    @StateObject private var suggestionsManager = SuggestionsManager()
    @StateObject private var tagManager = TagManager()
    @StateObject private var transferTracking: TransferTrackingManager
    @StateObject private var channelDetails = ChannelDetailsViewModel.shared
    @StateObject private var migrations = MigrationsService.shared
    @StateObject private var wipeCoordinator = WipeCoordinator.shared
    @StateObject private var languageManager = LanguageManager.shared
    @StateObject private var pubkyProfile: PubkyProfileManager
    @StateObject private var contactsManager: ContactsManager
    @State private var keyboardManager = KeyboardManager()
    @State private var trezorManager: TrezorManager
    @State private var trezorViewModel: TrezorViewModel
    @State private var jadeManager: JadeManager
    @State private var hwWalletManager: HwWalletManager
    @State private var calculatorInputManager = CalculatorInputManager()

    @State private var hideSplash = false
    @State private var removeSplash = false
    @State private var isOrphanedKeychainKept = false
    @State private var walletIsInitializing: Bool? = nil
    @State private var isWalletBackupRestoreRunning = false
    @State private var didWalletBackupRestoreFail = false
    /// Set once the backup restore of the wallet being restored in this process finished, so a retried start skips it.
    @State private var didCompleteWalletBackupRestore = false
    /// Set once a restored wallet's swap routes were recovered; recovery needs a running node.
    @State private var pubkySwapsRecovery = PubkySwapsRecovery()
    @State private var isRestoringPubkySwaps = false
    /// Why the last backup restore failed, shown on the connection recovery screen after its retry.
    @State private var restoreFailureMessage: String?
    @ObservedObject private var connectionRecovery = ConnectionRecoveryService.shared
    @State private var connectionEditor: ConnectionRecoveryService.Editor?
    @State private var isPinVerified: Bool = false
    /// What Pubky Ring answered about a shop behind the lock screen, which would hide the messages about it.
    @State private var ringAnswerBehindLock: (link: String, ending: PaykitRingShopApproval.Ending)?
    @State private var showRecoveryScreen = false
    /// Lets only a return from the background retry a failed node start, not a brief inactive phase.
    @State private var foregroundReturnTracker = ForegroundReturnTracker()
    /// What waits for the app to be active, after a background push launched it or a start came while in the background.
    @State private var deferredWalletStart: DeferredWalletStart?
    @State private var failedStartRetry = FailedStartRetry()
    @State private var isContactRefreshForeground = false
    /// `scenePhase` mirrored, so a task reads it live rather than the value its copy of the scene held.
    @State private var isSceneActive = false
    @AppStorage("showDevSettings") private var showDevSettings = Env.isDebug
    @AppStorage(PaykitFeatureFlags.allowancesEnabledKey) private var allowancesOverride: Bool?
    @State private var isSheetSlidingOut = false
    @State private var contactImport: (id: UUID, task: Task<Void, Never>)?
    /// The Paykit wallet's shutdown the Dev Settings switch asked for last.
    @State private var paykitShutdown: Task<Void, Never>?
    @State private var paymentRequests: PaymentRequestsModel
    @State private var paymentRequestPresenter = PaymentRequestPresenter()
    @State private var checkAfterPayments = PaykitReadAfterPayments()
    @State private var paymentRequestPreparation: PaymentRequestPreparation?
    @State private var hasPendingExpiryToast = false
    @State private var pendingReviewNotice: (identity: String, obstacle: PaymentRequestObstacle)?
    @State private var allowanceMessage = PaykitAllowanceMessage()

    private var nodeRestarter: NodeRestarter {
        NodeRestarter(
            nodeState: { wallet.nodeLifecycleState },
            isConnected: { network.isConnected },
            walletExists: { wallet.walletExists },
            isRecoveryShown: { showRecoveryScreen },
            appState: { UIApplication.shared.applicationState },
            start: { playsErrorHaptic in await startWallet(playsErrorHaptic: playsErrorHaptic) },
            stop: { try await wallet.stopLightningNode() }
        )
    }

    /// Check if there's a critical update available
    private var hasCriticalUpdate: Bool {
        updates.availableUpdate == .required && !Env.isDebug
    }

    init(sessionManager: SessionManager) {
        let sheetViewModel = SheetViewModel()
        let navigationViewModel = NavigationViewModel()
        let transferService = TransferService(
            lightningService: LightningService.shared
        )

        // Run app data migrations before any feature code loads migrated state
        AppDataMigrations.run()
        // Before any receive can hand Paykit's payment outcomes to the host, which acknowledges each one it handles.
        PaykitOutcomeEffectsRegistry.shared.effects = PaykitAppOutcomeEffects.live

        _sheets = StateObject(wrappedValue: sheetViewModel)
        _navigation = StateObject(wrappedValue: navigationViewModel)
        let feeEstimatesManager = FeeEstimatesManager()
        let pubkyProfile = PubkyProfileManager()
        _pubkyProfile = StateObject(wrappedValue: pubkyProfile)
        // Contacts load only while the sign-in they were asked for is still the current one.
        let contactsManager = ContactsManager(
            currentSignIn: { [weak pubkyProfile] in pubkyProfile?.currentSession.map(AnyHashable.init) }
        )
        _contactsManager = StateObject(wrappedValue: contactsManager)
        let walletVm = WalletViewModel(
            transferService: transferService,
            sheetViewModel: sheetViewModel,
            feeEstimatesManager: feeEstimatesManager,
            pubkyProfile: pubkyProfile,
            receiveSessionIsCurrent: sessionManager.receiveSessionIsCurrent
        )
        _app = StateObject(wrappedValue: AppViewModel(
            sheetViewModel: sheetViewModel,
            navigationViewModel: navigationViewModel,
            scanPaymentOperations: ScanPaymentOperations.live(
                lightningService: .shared, isNodeStarting: { walletVm.nodeLifecycleState == .starting }
            ),
            usdtBalance: { walletVm.usdtWallet.balance }
        ))
        _wallet = StateObject(wrappedValue: walletVm)
        _currency = StateObject(wrappedValue: CurrencyViewModel())
        _feeEstimatesManager = StateObject(wrappedValue: feeEstimatesManager)
        _paymentRequests = State(initialValue: PaymentRequestsModel(
            legacyImport: contactsManager.legacyPaykitImport.progress, prepareFeeRates: { feeEstimatesManager.prepareRefresh() }
        ))
        _activity = StateObject(wrappedValue: ActivityListViewModel(transferService: transferService))

        // Created ahead of `transfer` so the hardware-wallet transfer flow can reach the funding
        // (compose/sign/broadcast) and device-session (reconnect) capabilities.
        let trezorManager = TrezorManager()
        let jadeManager = JadeManager()
        let hwWalletManager = HwWalletManager(trezorSession: trezorManager, jadeSession: jadeManager)

        _transfer = StateObject(wrappedValue: TransferViewModel(
            transferService: transferService,
            sheetViewModel: sheetViewModel,
            onBalanceRefresh: { await walletVm.updateBalanceState() }
        ))
        _widgets = StateObject(wrappedValue: WidgetsViewModel())
        _settings = StateObject(wrappedValue: SettingsViewModel.shared)

        _transferTracking = StateObject(wrappedValue: TransferTrackingManager(service: transferService))

        let trezorViewModel = TrezorViewModel(connection: trezorManager)
        _trezorManager = State(initialValue: trezorManager)
        _trezorViewModel = State(initialValue: trezorViewModel)
        // Held here because `HwWalletManager` keeps its vendor sessions weakly.
        _jadeManager = State(initialValue: jadeManager)
        _hwWalletManager = State(initialValue: hwWalletManager)
    }

    var body: some View {
        appEventContent
    }

    /// The compiler takes too long for one chain of all these modifiers, so each property adds some to the one before it.
    private var contentWithStateChanges: some View {
        mainContent
            .sheet(
                item: $sheets.forgotPinSheetItem,
                onDismiss: { sheets.hideSheetIfActive(.forgotPin, reason: "Forgot PIN sheet dismissed") }
            ) {
                config in ForgotPinSheet(config: config)
            }
            .sheet(
                item: $sheets.appUpdateSheetItem,
                onDismiss: {
                    sheets.hideSheetIfActive(.appUpdate, reason: "App update sheet dismissed")
                    app.ignoreAppUpdate()
                }
            ) {
                config in AppUpdateSheet(config: config)
            }
            .task(priority: .userInitiated, setupTask)
            .task(id: [
                scenePhase == .active,
                wallet.walletExists == true,
                isWalletBackupRestoreRunning,
                network.isConnected,
                wipeCoordinator.isGateUp,
            ]) {
                guard scenePhase == .active, wallet.walletExists == true, !wipeCoordinator.isGateUp,
                      !isWalletBackupRestoreRunning, !BackupService.shared.hasPendingWalletRestore()
                else { return }
                await pubkyProfile.retrySessionRestoration()
            }
            .task(id: [scenePhase == .active, SparkExitManager.shared.needsDriving]) {
                guard scenePhase == .active else { return }
                await SparkExitManager.shared.runWhileActive()
            }
            .task(id: [
                SparkExitManager.shared.opensProgress,
                SparkExitManager.shared.showsResult,
                SparkExitManager.shared.hasLoadedRecord,
                isLockedForDeepLinks,
                wallet.walletExists == true,
            ]) {
                // A tapped exit notification opens the exit once the wallet is unlocked and its record is loaded.
                let exit = SparkExitManager.shared
                guard exit.opensProgress, wallet.walletExists == true, !isLockedForDeepLinks else { return }
                switch SparkExitManager.notificationOpen(
                    opensProgress: exit.opensProgress,
                    showsResult: exit.showsResult,
                    hasLoadedRecord: exit.hasLoadedRecord
                ) {
                case .wait:
                    return
                case .drop:
                    exit.opensProgress = false
                case .open:
                    exit.opensProgress = false
                    navigation.reset()
                    navigation.navigate(.sparkExitProgress)
                }
            }
            .task(id: PaykitSubscriptionReminders.Tap.shared.due) { await openDueSubscriptionPayment() }
            .task(id: PaykitPushTap.Pending.shared.tap) { await openNotifiedRequest() }
            .onChange(of: sheets.uncoveredSentRequest(isCovered: sentRequestIsCovered)) { _, presentation in
                // A tap may have arrived while delivery or hardware pairing was still in progress.
                if presentation != nil, PaykitPushTap.Pending.shared.tap != nil {
                    presentIfReady()
                }
            }
            .task(id: wakeRegistrationInputs) { await updateRequestNotifications() }
            .onReceive(contactsManager.$contacts) { _ in
                if Env.paykitPushRelayOrigin != nil {
                    Task { await updateRequestNotifications() }
                }
            }
            .task(id: wakeRegistrationInputs) { await WakeManager.shared.registerIfAllowed(wakeRegistrationInputs) }
            .task(id: [scenePhase == .active, network.isConnected, wipeCoordinator.isGateUp]) {
                guard scenePhase == .active, network.isConnected, !wipeCoordinator.isGateUp else { return }
                await PubkyForegroundUpkeep(publicKey: pubkyForUpkeep, importContacts: startContactImport).run()
            }
            // Offline the contacts listed last show. Going online again loads them from the Dispatch and reads pubky.app.
            .task(id: [localContactSession, foregroundContactSession]) {
                contactImport?.task.cancel()
                contactImport = nil
                await refreshForegroundContacts()
            }
            .onChange(of: currency.hasStaleData) { _, newValue in handleCurrencyStaleData(newValue) }
            .onChange(of: wallet.walletExists) { _, newValue in handleWalletExistsChange(newValue) }
            .onChange(of: wallet.nodeLifecycleState) { _, newValue in handleNodeLifecycleChange(newValue) }
            .onChange(of: scenePhase, initial: true) { _, newValue in handleScenePhaseChange(newValue) }
            .onChange(of: network.isConnected) { _, isConnected in handleNetworkChange(isConnected) }
            .onChange(of: wipeCoordinator.gate) { previous, gate in handleWipeGateChange(from: previous, to: gate) }
            .onOpenURL { url in receiveDeepLink(url) }
    }

    private var configuredContent: some View {
        contentWithStateChanges
            // Bridge the vendor managers' device state into the watch-only manager without coupling them:
            // each bumps devicesRevision on any device or connection change.
            .onChange(of: trezorManager.devicesRevision) { _, _ in pushHardwareDevices() }
            .onChange(of: jadeManager.devicesRevision) { _, _ in pushHardwareDevices() }
            // A merge that renamed a paired wallet wrote storage only; the managers hold their own entries.
            .onReceive(HwKnownDeviceStorage.renamesAppliedPublisher.receive(on: DispatchQueue.main)) { _ in
                trezorManager.loadStoredNames()
                jadeManager.loadStoredNames()
            }
            // A wallet added by QR code shows its device steps above every sheet.
            .onChange(of: HwQrSigner.shared.request) { _, _ in updateHwQrOverlay() }
            .onChange(of: wipeCoordinator.isGateUp) { _, _ in updateHwQrOverlay() }
            .onChange(of: isPinVerified) { _, verified in
                updateHwQrOverlay()
                if verified {
                    app.noteAppUnlocked()
                    continueRingShopApproval(ringAnswerBehindLock)
                    ringAnswerBehindLock = nil
                    // First, as the others wait behind it.
                    showPendingAllowanceMessage()
                    showPendingRequestToasts()
                    showPendingProfileUpdateToast()
                    showPendingSubscriptionsEndedToast()
                    Task { await hwWalletManager.reconnectOnForeground() }
                }
            }
            .onReceive(ToastWindowManager.shared.becameFree) { showPendingSubscriptionsEndedToast() }
            .onReceive(settings.settingsPublisher) { _ in hwWalletManager.reconcileForSettingsChange() }
            .onChange(of: migrations.isShowingMigrationLoading) { _, isLoading in
                if !isLoading {
                    SettingsViewModel.shared.updatePinEnabledState()
                    widgets.loadSavedWidgets()
                    suggestionsManager.reloadDismissed()
                    tagManager.reloadLastUsedTags()
                    if UserDefaults.standard.bool(forKey: "pinOnLaunch") && settings.pinEnabled {
                        isPinVerified = false
                    }

                    if migrations.needsPostMigrationSync {
                        app.toast(
                            type: .warning,
                            title: t("migration__network_required_title"),
                            description: t("migration__network_required_msg"),
                            visibilityTime: 8.0
                        )
                    }
                }
            }
            .environmentObject(app)
            .environmentObject(navigation)
            .environmentObject(network)
            .environmentObject(sheets)
            .environmentObject(wallet)
            .environmentObject(currency)
            .environmentObject(feeEstimatesManager)
            .environmentObject(activity)
            .environmentObject(transfer)
            .environmentObject(widgets)
            .environment(cameraManager)
            .environmentObject(pushManager)
            .environmentObject(scannerManager)
            .environmentObject(settings)
            .environmentObject(suggestionsManager)
            .environmentObject(tagManager)
            .environmentObject(transferTracking)
            .environmentObject(channelDetails)
            .environmentObject(pubkyProfile)
            .environmentObject(contactsManager)
            .environment(\.startContactImport, startContactImport)
            .environment(keyboardManager)
            .environment(trezorManager)
            .environment(trezorViewModel)
            .environment(jadeManager)
            .environment(hwWalletManager)
            .environment(wallet.usdtWallet)
            .environment(calculatorInputManager)
            .environment(paymentRequests)
    }

    private var contentWithPaymentRequests: some View {
        configuredContent
            .onChange(of: wallet.usdtWallet.hasFundsOrPendingTransfers, initial: true) { _, hasFundsOrPendingTransfers in
                settings.protectUsdtFunds(hasFundsOrPendingTransfers)
            }
            .onChange(of: scenePhase) { _, phase in
                showPendingAllowanceMessage(isActive: phase == .active)
                showPendingRequestToasts()
                showPendingProfileUpdateToast()
                showPendingSubscriptionsEndedToast(isActive: phase == .active)
                if phase == .active {
                    presentIfReady()
                    Task { await PaykitAutomaticPayments.shared.payWaiting() }
                }
            }
            .onChange(of: SparkManager.shared.sendableNowSats) { before, now in
                Task { await PaykitAutomaticPayments.shared.sparkSendableChanged(from: before, to: now) }
            }
            // The whole balance can rise while what is sendable stays, and it counts against an amount with its fee limit.
            .onChange(of: SparkManager.shared.balanceSats) { before, now in
                if now > before {
                    PaykitAutomaticPayments.shared.recheckPostedNotices()
                }
            }
            .onReceive(TransferStorage.shared.transfersChangedPublisher.receive(on: DispatchQueue.main)) {
                PaykitAutomaticPayments.shared.recheckPostedNotices()
            }
            .onChange(of: SparkManager.shared.isBalanceSettled) { before, now in
                if !before, now {
                    PaykitAutomaticPayments.shared.sparkBalanceSettled()
                    Task { await PaykitAutomaticPayments.shared.checkInsufficientBalanceNotices() }
                }
            }
            .onChange(of: showRecoveryScreen, initial: true) { _, isShown in PaykitWalletService.isRecoveryModeShown = isShown }
            .onChange(of: isMainViewShown) { _, isShown in
                if isShown {
                    presentIfReady()
                }
            }
            .onReceive(PaykitWalletService.feedReadPublisher) {
                presentIfReady()
                if Env.paykitPushRelayOrigin != nil {
                    Task { await updateRequestNotifications() }
                    clearSettledOffers()
                }
            }
            .onReceive(PaykitWalletRequests.changedPublisher) { clearSettledOffers() }
            .onReceive(PaykitWalletAllowances.changedPublisher) { clearSettledOffers() }
            .onChange(of: areAllowancesEnabled) { _, enabled in
                Task { await updateRequestNotifications() }
                clearSettledOffers()
                if !enabled {
                    PaykitAllowanceNotifier.removeAllInsufficientBalance()
                }
            }
            .onReceive(PaykitAutomaticPayments.handBackPublisher) { presentIfReady() }
            .onReceive(PaykitWalletAllowances.eventPublisher) { event in
                handlePaykitAllowanceEvent(event)
            }
            .onNewPaymentRequest(in: paymentRequests) { presentIfReady() }
            .onChange(of: settledRequestsWithAlerts) { _, settled in
                guard let context = PaykitPushContext.load() else { return }
                Task { await PaykitPushWake.clearSettled(settled, of: context) }
            }
            // As master does: once a sheet has closed and finished sliding out, the next request comes up. Until then a
            // sheet counts as up; a new sheet or replacement meanwhile cancels the wait.
            .task(id: PaymentRequestSheetState(
                presentationID: sheets.activeSheetConfiguration?.presentationID,
                isReplacing: sheets.isReplacingSheet
            )) {
                await Self.finishSheetDismissal(in: sheets, setSlidingOut: { isSheetSlidingOut = $0 }, presentIfReady: presentIfReady)
            }
            .onChange(of: PaykitFeatureFlags.isUIEnabled) { _, isEnabled in handlePaykitSwitch(isEnabled) }
            .task(id: PaykitFeatureFlags.isUIEnabled) {
                if PaykitFeatureFlags.isUIEnabled {
                    await paymentRequests.follow()
                }
            }
            .task(id: PaykitFeatureFlags.isUIEnabled) {
                if PaykitFeatureFlags.isUIEnabled {
                    await PaykitReceipts.shared.follow()
                }
            }
            .task(id: PaykitFeatureFlags.isUIEnabled) {
                guard PaykitFeatureFlags.isUIEnabled else { return }
                let changes = CoreService.shared.activity.activitiesChangedPublisher
                    .throttle(for: .seconds(2), scheduler: DispatchQueue.main, latest: true)
                for await _ in changes.values {
                    Task { await PaykitWalletRequests.shared.checkReceivedPayments() }
                    Task { await PaykitContactLists.shared.paymentsChanged() }
                }
            }
    }

    private var contentWithSession: some View {
        contentWithPaymentRequests
            .onChange(of: paymentRequests.expirations) { queueExpiryToast() }
            .onChange(of: app.showDrawer) { _, isShowing in
                if !isShowing {
                    presentIfReady()
                }
            }
            .onChange(of: sheets.isProfileDeletionOpen) { _, isOpen in
                if !isOpen {
                    presentIfReady()
                }
            }
            .onChange(of: pubkyProfile.automaticPaykitSession, initial: true) {
                paymentRequestPresenter.forgetFailed()
                presentIfReady()
                if Env.paykitPushRelayOrigin != nil {
                    Task { await updateRequestNotifications() }
                }
                LightningService.shared.noticeChannelsUpdated = { mayBeFunded in
                    PaykitAutomaticPayments.shared.resumeDeferredNotices(channelsUpdated: true)
                    if mayBeFunded {
                        PaykitAutomaticPayments.shared.recheckPostedNotices()
                    }
                }
                LightningService.shared.noticeChannelsMismatch = { updated in
                    PaykitAutomaticPayments.deferNotice.get()?(updated ? .wallet : .channels)
                }
                PaykitAutomaticPayments.profile = pubkyProfile
                Task { await PaykitAutomaticPayments.shared.payWaiting() }
            }
            .onChange(of: paymentRequests.opening?.id) {
                guard let opening = paymentRequests.opening, !openPaymentRequest(opening.request, opening: opening) else { return }
                paymentRequests.endOpening(opening.id)
                if sheets.isProfileDeletionOpen, let start = opening.request.id.periodStart {
                    // A tapped reminder waits for the end of Delete Profile's question.
                    PaykitSubscriptionReminders.Tap.shared.due = .init(requestHash: opening.request.requestId.requestHash, periodStart: start)
                }
            }
            .onChange(of: isPaymentRequestPreparationInvalid) { _, isInvalid in
                guard isInvalid, let paymentRequestPreparation else { return }
                Self.endPaymentRequestPreparation(
                    paymentRequestPreparation, current: $paymentRequestPreparation, app: app, wallet: wallet,
                    speed: settings.defaultTransactionSpeed, sheets: sheets, paymentRequests: paymentRequests,
                    invalidatedFor: PaykitWalletService.openWalletIdentity
                ) { notice in
                    pendingReviewNotice = notice
                    showPendingRequestToasts()
                }
            }
            .onChange(of: pubkyProfile.sessionRestorationFailed) { _, failed in
                if failed {
                    pubkyProfile.sessionRestorationFailed = false
                    app.toast(type: .error, title: t("profile__session_expired_title"), description: t("profile__session_expired_description"))
                }
            }
            .onChange(of: pubkyProfile.sessionRestorationNeedsUpdate) { showPendingProfileUpdateToast() }
            .onChange(of: contactsManager.hasLoaded) { _, hasLoaded in handleContactsLoaded(hasLoaded) }
            .onChange(of: pubkyProfile.authState) { _, authState in
                if authState == .idle {
                    contactsManager.reset()
                    paymentRequestPresenter.reset()
                    ToastWindowManager.shared.removePaymentToasts()
                }
            }
            .onReceive(PaykitRingRemoval.removedPublisher) {
                Task { await pubkyProfile.disconnectRemovedIdentity() }
            }
            .onReceive(PubkyProfileManager.sessionSettledPublisher) {
                Task { await refreshForegroundContacts() }
                // The session becomes active as its last change ends, which no published value may show.
                presentIfReady()
                Task { await PaykitAutomaticPayments.shared.payWaiting() }
            }
    }

    private var appEventContent: some View {
        contentWithSession
            .onReceive(PaykitAppApproval.ended) { app.tellResumedShopApproval($0) }
            // A read got through to the Dispatch, so an approval that couldn't may now.
            .onReceive(PaykitWalletService.feedReadPublisher) { resumeAppChanges(onlyPendingApprovals: true) }
            // A reminder tapped before the wallet opened waits for it.
            .onReceive(PaykitWalletService.walletOpenedPublisher) { Task { await openDueSubscriptionPayment() } }
            .onReceive(PaykitWalletService.walletOpenedPublisher) {
                resumeAppChanges()
                reloadContacts()
            }
            // The Dispatch answers again, so contacts it couldn't give before load now.
            .onReceive(PaykitWalletService.feedReadPublisher) {
                if contactsManager.isLoadMissing {
                    reloadContacts()
                }
            }
            // In the background nothing shows them, and the return to the foreground reads them again.
            .onReceive(PaykitLocksReaders.savedPublisher) {
                guard let session = localContactSession else { return }
                Task { try? await contactsManager.refreshContacts(for: session.publicKey) }
            }
            .discardsPendingImportOnLeaving(route: navigation.currentRoute, contactsManager: contactsManager)
            .onChange(of: pubkyProfile.adoptedSourceLost) { _, lost in
                if lost {
                    pubkyProfile.adoptedSourceLost = false
                    app.toast(type: .error, title: t("profile__source_lost_title"), description: t("profile__source_lost_description"))
                    if navigation.path.contains(where: \.isPubkyIdentityRoute) {
                        navigation.path = [.pubkyChoice]
                    }
                }
            }
            .onAppear {
                if !settings.pinEnabled {
                    isPinVerified = true
                } else if !isPinVerified {
                    app.noteAppLocked()
                }

                if let url = DeepLinkRouter.shared.consume() {
                    receiveDeepLink(url)
                }

                // Listen for quick action notifications
                NotificationCenter.default.addObserver(
                    forName: .quickActionSelected,
                    object: nil,
                    queue: .main
                ) { notification in
                    handleQuickAction(notification)
                }
                NotificationCenter.default.addObserver(
                    forName: .deepLinkReceived,
                    object: nil,
                    queue: .main
                ) { notification in
                    handleDeepLinkNotification(notification)
                }
            }
            .onReceive(BackupService.shared.backupFailurePublisher) { intervalMinutes in
                handleBackupFailure(intervalMinutes: intervalMinutes)
            }
            .onReceive(PaykitAccountLoss.changedPublisher) {
                if PaykitAccountLoss.shared.offered == .none {
                    sheets.hideSheetIfActive(.contactRestart, reason: "Contact payments work again")
                } else if PaykitAccountLoss.shared.asksUser {
                    TimedSheetManager.shared.reevaluate()
                }
            }
            .onChange(of: updates.availableUpdate) { _, update in
                if update == .optional {
                    TimedSheetManager.shared.reevaluate()
                } else if sheets.appUpdateSheetItem != nil {
                    sheets.hideSheetIfActive(.appUpdate, reason: "Update no longer optional")
                }
            }
    }

    private func handleDeepLinkNotification(_ notification: Notification) {
        if let retainedURL = DeepLinkRouter.shared.consume() {
            receiveDeepLink(retainedURL)
            return
        }
        if let receivedURL = notification.object as? URL {
            receiveDeepLink(receivedURL)
        }
    }

    /// A return from Pubky Ring only wakes the sign-in or the shop that waits for it: it is never routed, shown or logged.
    private func receiveDeepLink(_ url: URL) {
        guard PaykitRingLink.isReturn(url) else {
            app.retainDeepLink(url, whileLocked: isLockedForDeepLinks)
            return
        }
        // A wipe ends the sign-in, and nothing may show over its gate.
        guard !wipeCoordinator.isGateUp else { return }
        Task {
            if await PaykitWalletService.shared.ringSignIn.receive(url) {
                await resumeRingSignIn()
            } else {
                continueRingShopApproval(PaykitRingShopApproval.shared.receive(url))
            }
        }
    }

    private func continueRingShopApproval(_ answer: (link: String, ending: PaykitRingShopApproval.Ending)?) {
        guard let answer else { return }
        guard !isLockedForDeepLinks else {
            ringAnswerBehindLock = answer
            return
        }
        app.continueShopApproval(link: answer.link, after: answer.ending, approvedByRing: PaykitRingShopApproval.shared.approvedLink)
    }

    private func resumeRingSignIn() async {
        do {
            guard let result = try await pubkyProfile.resumeRingSignIn() else { return }
            continueRingShopApproval(PaykitRingShopApproval.shared.signedIn())
            guard result == .signedIn else { return }
            await PubkyChoiceView.leaveAfterResumedSignIn(
                navigation: navigation, pubkyProfile: pubkyProfile, contactsManager: contactsManager,
                hasSeenProfileIntro: app.hasSeenProfileIntro, hasSeenContactsIntro: app.hasSeenContactsIntro
            )
        } catch is CancellationError {
            return
        } catch {
            app.toast(type: .error, title: t("profile__adopt_error_title"), description: AppViewModel.toastDescription(for: error))
        }
    }

    private var isLockedForDeepLinks: Bool {
        settings.pinEnabled && !isPinVerified
    }

    private var rootContent: AppRootContent {
        AppRootContent.resolve(
            isWipeGateUp: wipeCoordinator.isGateUp,
            isTrezorEmulatorTesting: Env.isTrezorEmulatorTesting,
            isShowingMigrationLoading: migrations.isShowingMigrationLoading,
            isRecoveryShown: showRecoveryScreen,
            hasCriticalUpdate: hasCriticalUpdate
        )
    }

    private var existingWallet: ExistingWalletContent {
        ExistingWalletContent.resolve(
            isEditingConnection: connectionEditor.map(connectionRecovery.isCurrent) == true,
            isInitializing: walletIsInitializing == true,
            isRestoringWallet: wallet.isRestoringWallet,
            isLocked: !isPinVerified && settings.pinEnabled
        )
    }

    private var isMainViewShown: Bool {
        rootContent == .wallet && !isOrphanedKeychainKept && wallet.walletExists == true && existingWallet == .main
    }

    private var mainContent: some View {
        ZStack {
            switch rootContent {
            case .wipeGate:
                WipeGateView(coordinator: wipeCoordinator)
            case .trezorEmulatorTest:
                trezorEmulatorTestContent
            case .migrationLoading:
                migrationLoadingContent
            case .recovery:
                RecoveryRouter()
                    .accentColor(.white)
            case .criticalUpdate:
                AppUpdateScreen()
            case .wallet:
                walletContent
            }

            // The launch that would remove the splash does not run behind the wipe gate.
            if !Env.isTrezorEmulatorTesting, !wipeCoordinator.isGateUp, !removeSplash, !session.skipSplashOnce {
                SplashView()
                    .opacity(hideSplash ? 0 : 1)
            }
        }
    }

    private var migrationLoadingContent: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("migration__title"), showBackButton: false, showMenuButton: false)

            VStack(spacing: 0) {
                VStack {
                    Spacer()

                    Image("wallet")
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .aspectRatio(1, contentMode: .fit)

                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .frame(maxHeight: .infinity)
                .layoutPriority(1)

                VStack(alignment: .leading, spacing: 14) {
                    DisplayText(t("migration__headline"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    BodyMText(t("migration__description"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                ActivityIndicator(size: 32)
                    .padding(.top, 32)
            }
            .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 16)
        .bottomSafeAreaPadding()
        .background(Color.customBlack)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    @ViewBuilder
    private var walletContent: some View {
        if isOrphanedKeychainKept {
            WalletRestoreError(
                title: t("other__error_keychain"),
                message: t("other__error_keychain_msg"),
                onRetry: { await retryOrphanedKeychainWipe() },
                onExportLogs: {
                    if !LogService.shared.shareLogs() {
                        app.toast(type: .error, title: t("lightning__error_logs"))
                    }
                }
            )
        } else if wallet.walletExists == true {
            existingWalletContent
        } else if wallet.walletExists == false {
            onboardingContent
        }
    }

    private var trezorEmulatorTestContent: some View {
        NavigationStack {
            TrezorRootView()
        }
        .accentColor(.white)
    }

    @ViewBuilder
    private var existingWalletContent: some View {
        switch existingWallet {
        case .connectionRecovery:
            if let connectionEditor {
                WalletConnectionRecoveryView(
                    editor: connectionEditor,
                    onBack: { self.connectionEditor = nil },
                    onRetry: retryWalletStart,
                    recovery: connectionRecovery
                )
            }
        case .initializing:
            initializingContent
        case .restoreSuccess:
            WalletRestoreSuccess()
        case .pinCheck:
            AuthCheck(
                onCancel: nil,
                onPinVerified: {
                    isPinVerified = true
                }
            )
        case .main:
            MainNavView()
        }
    }

    @ViewBuilder
    private var initializingContent: some View {
        if didWalletBackupRestoreFail {
            WalletRestoreError(
                onRetry: { _ = await retryWalletStart() },
                onConnectionSettings: connectionRecovery.isBusy ? nil : openConnectionRecovery
            )
        } else if case .errorStarting = wallet.nodeLifecycleState {
            WalletRestoreError(
                onRetry: { _ = await retryWalletStart() },
                onConnectionSettings: connectionRecovery.isBusy ? nil : openConnectionRecovery
            )
        } else {
            let initializationLifecycle = connectionRecovery.lifecycleID
            InitializingWalletView(nodeLifecycleState: $wallet.nodeLifecycleState) {
                Logger.debug("Wallet finished initializing but node state is \(wallet.nodeLifecycleState)")

                if connectionRecovery.canFinishInitialization(
                    lifecycle: initializationLifecycle,
                    isRunning: wallet.nodeLifecycleState == .running,
                    hasPendingRestore: BackupService.shared.hasPendingWalletRestore(),
                    didFail: didWalletBackupRestoreFail
                ) {
                    walletIsInitializing = false
                }
            }
            .id(connectionRecovery.isBusy)
        }
    }

    private var onboardingContent: some View {
        NavigationStack {
            TermsView()
        }
        .accentColor(.white)
        .onAppear {
            // Reset initialization if the wallet is wiped
            walletIsInitializing = nil

            // Only the app-update sheet qualifies without a wallet, so onboarding
            // won't surface the other (wallet-gated) timed sheets.
            TimedSheetManager.shared.onPrimaryScreenEntered()
        }
        .onDisappear {
            TimedSheetManager.shared.onPrimaryScreenExited()
        }
    }

    // MARK: - Event Handlers

    private func handleCurrencyStaleData(_: Bool) {
        if currency.hasStaleData {
            app.toast(type: .error, title: "Rates currently unavailable", description: "An error has occurred. Please try again later.")
        }
    }

    private func openConnectionRecovery() {
        guard !connectionRecovery.isBusy else { return }
        do {
            connectionEditor = try connectionRecovery.editor()
        } catch {
            app.toast(error)
        }
    }

    private func handleWalletExistsChange(_: Bool?) {
        Logger.info("Wallet exists state changed: \(wallet.walletExists?.description ?? "nil")")

        if wallet.walletExists != nil {
            withAnimation(.easeInOut(duration: 0.2).delay(0.2)) {
                hideSplash = true
            }

            // Remove splash view after animation completes
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                removeSplash = true
            }
        }

        guard wallet.walletExists == true, !wipeCoordinator.isGateUp else {
            connectionEditor = nil
            return
        }

        // Don't start wallet if we're in recovery mode
        guard !showRecoveryScreen else { return }

        guard !WalletLaunchPolicy.defersStart(applicationState: UIApplication.shared.applicationState) else {
            Logger.info("Launched in the background, starting the wallet once the app is active", context: "AppScene")
            deferredWalletStart = .launch
            return
        }

        wallet.addOnEvent(id: "toasts-and-sheets") { [weak app] lightningEvent in
            app?.handleLdkNodeEvent(lightningEvent)
        }

        let shouldRestoreWalletBackup = wallet.isRestoringWallet || BackupService.shared.hasPendingWalletRestore()
        if connectionRecovery.requiresRestrictedStartup(hasPendingRestore: shouldRestoreWalletBackup) {
            walletIsInitializing = true
        }

        Task {
            if shouldRestoreWalletBackup {
                await restoreWalletBackupAndStart()
                return
            }

            let initializePubkyTask = Task {
                await pubkyProfile.initialize()
                await continueRingShopApproval(PaykitRingShopApproval.shared.resume())
                await resumeRingSignIn()
            }

            await startWallet()
            await initializePubkyTask.value
        }
    }

    private func startWallet(completingBackupRestore: Bool = false, playsErrorHaptic: Bool = true) async {
        // Every automatic start, such as a network recovery, waits too. A restore that finishes is left to complete.
        guard completingBackupRestore || !WalletLaunchPolicy.defersStart(applicationState: UIApplication.shared.applicationState) else {
            Logger.info("In the background, starting the wallet once the app is active", context: "AppScene")
            if deferredWalletStart == nil {
                deferredWalletStart = .start
            }
            return
        }
        let lifecycle = connectionRecovery.lifecycleID
        do {
            try await connectionRecovery.perform(cancelsWithCaller: false) {
                await startAdmittedWallet(completingBackupRestore: completingBackupRestore, playsErrorHaptic: playsErrorHaptic)
            }
        } catch ConnectionRecoveryService.AdmissionError.busy {
            return
        } catch {
            guard !Task.isCancelled, connectionRecovery.isCurrentLifecycle(lifecycle) else { return }
            Logger.error(error, context: "Wallet connection recovery")
            didWalletBackupRestoreFail = true
            walletIsInitializing = true
        }
    }

    private func startAdmittedWallet(completingBackupRestore: Bool, playsErrorHaptic: Bool) async {
        let hasPendingRestore = BackupService.shared.hasPendingWalletRestore()
        if connectionRecovery.requiresRestrictedStartup(hasPendingRestore: hasPendingRestore) {
            walletIsInitializing = true
        }
        guard !WalletBackupRestoreGate.blocksWalletStart(
            isRestoreRunning: isWalletBackupRestoreRunning,
            hasPendingRestore: hasPendingRestore,
            isRestoreCompletionStart: completingBackupRestore
        ) else {
            Logger.warn("Wallet start deferred until backup restoration completes", context: "AppScene")
            return
        }

        // Check network before attempting to start - LDK hangs when VSS is unreachable
        guard network.isConnected else {
            Logger.warn("Network offline, skipping wallet start", context: "AppScene")
            if MigrationsService.shared.isShowingMigrationLoading {
                await MainActor.run {
                    MigrationsService.shared.isShowingMigrationLoading = false
                    SettingsViewModel.shared.updatePinEnabledState()
                }
            }
            return
        }

        do {
            let revision = try connectionRecovery.replay()
            if revision != nil, wallet.nodeLifecycleState != .stopped, wallet.nodeLifecycleState != .initializing {
                try await wallet.stopLightningNode()
                try connectionRecovery.checkCurrentOperation()
            }
            try await wallet.start()
            guard !wipeCoordinator.isGateUp else { return }
            try connectionRecovery.checkCurrentOperation()
            try connectionRecovery.complete(revision: revision, hasPendingRestore: BackupService.shared.hasPendingWalletRestore(),
                                            isRunning: wallet.nodeLifecycleState == .running)
            {
                didWalletBackupRestoreFail = false
                connectionEditor = nil
            }
            try await activity.syncLdkNodePayments()

            // Schedule full backup after wallet create/restore to prevent epoch dates in backup status
            await BackupService.shared.scheduleFullBackup()
        } catch {
            guard connectionRecovery.canReportOperationFailure() else { return }
            Logger.error(error, context: "Failed to start wallet")
            if walletIsInitializing == true, connectionRecovery.canReportStartupFailure() {
                didWalletBackupRestoreFail = true
            }
            if playsErrorHaptic {
                Haptics.notify(.error)
            }

            if MigrationsService.shared.isShowingMigrationLoading {
                await MainActor.run {
                    MigrationsService.shared.isShowingMigrationLoading = false
                    SettingsViewModel.shared.updatePinEnabledState()
                }
            }
        }
    }

    @Sendable
    private func setupTask() async {
        CoreService.shared.activity.namePayments()
        // Not in the view model's init: SwiftUI builds view models it then drops, and one of those would take over.
        BackupService.shared.usdtWallet = wallet.usdtWallet
        PaykitLivePaymentRails.shared.lookAtSavings = { [weak wallet = wallet] in _ = try? await wallet?.sync() }
        AppReset.register(app: app, wallet: wallet, session: session, hardwareWallets: hwWalletManager, contacts: contactsManager)

        // Ahead of the orphaned keychain check, migration and wallet state: a pending wipe resumes here, even after a
        // reinstall, and a lockout state that cannot be read holds the launch.
        guard await wipeCoordinator.prepareForLaunch(), checkOrphanedKeychain() else { return }
        await continueLaunch()
    }

    private func checkOrphanedKeychain() -> Bool {
        do {
            try OrphanedKeychainGuard.live.run()
        } catch {
            isOrphanedKeychainKept = true
            removeSplash = true
            return false
        }
        isOrphanedKeychainKept = false
        return true
    }

    private func retryOrphanedKeychainWipe() async {
        guard isOrphanedKeychainKept, checkOrphanedKeychain() else { return }
        await continueLaunch()
    }

    private func continueLaunch() async {
        wallet.isNetworkConnected = { [network] in network.isConnected }
        do {
            await checkAndPerformRNMigration()
            try wallet.setWalletExistsState()

            // Load any paired hardware devices from storage and feed the watch-only manager so its
            // watchers start at launch (no-op until a device is paired). loadKnownDevices() also
            // bumps devicesRevision, but push explicitly so the initial state is delivered.
            trezorManager.loadKnownDevices()
            jadeManager.loadKnownDevices()
            pushHardwareDevices()

            // Setup TimedSheetManager with all timed sheets
            TimedSheetManager.shared.setup(
                sheetViewModel: sheets,
                appViewModel: app,
                settingsViewModel: settings,
                walletViewModel: wallet,
                currencyViewModel: currency
            )
        } catch {
            app.toast(error)
        }
    }

    private func checkAndPerformRNMigration() async {
        let migrations = MigrationsService.shared

        guard !migrations.isMigrationChecked else {
            Logger.debug("RN migration already checked, skipping", context: "AppScene")
            return
        }

        guard !migrations.hasNativeWalletData() else {
            Logger.info("Native wallet data exists, skipping RN migration", context: "AppScene")
            migrations.markMigrationChecked()
            return
        }

        // Check if RN wallet data exists AND is not orphaned (has corresponding files)
        guard migrations.hasRNWalletData(), !migrations.hasOrphanedRNKeychain() else {
            Logger.info("No valid RN wallet data found, skipping migration", context: "AppScene")
            migrations.markMigrationChecked()
            return
        }

        await MainActor.run { migrations.isShowingMigrationLoading = true }
        Logger.info("RN wallet data found, starting migration...", context: "AppScene")

        do {
            try await migrations.migrateFromReactNative()
        } catch {
            Logger.error("RN migration failed: \(error)", context: "AppScene")
            migrations.markMigrationChecked()
            await MainActor.run { migrations.isShowingMigrationLoading = false }
            app.toast(
                type: .error,
                title: "Migration Failed",
                description: "Please restore your wallet manually using your recovery phrase"
            )
        }
    }

    private func restoreWalletBackupAndStart() async {
        let lifecycle = connectionRecovery.lifecycleID
        do {
            try await connectionRecovery.perform(cancelsWithCaller: false) {
                await restoreAdmittedWalletBackupAndStart()
            }
        } catch ConnectionRecoveryService.AdmissionError.busy {
            return
        } catch {
            guard !Task.isCancelled, connectionRecovery.isCurrentLifecycle(lifecycle) else { return }
            Logger.error(error, context: "Restore connection recovery")
            didWalletBackupRestoreFail = true
            walletIsInitializing = true
        }
    }

    private func restoreAdmittedWalletBackupAndStart() async {
        guard !isWalletBackupRestoreRunning, !wipeCoordinator.isGateUp else { return }
        isWalletBackupRestoreRunning = true
        walletIsInitializing = true
        didWalletBackupRestoreFail = false
        didCompleteWalletBackupRestore = false
        pubkySwapsRecovery = PubkySwapsRecovery()
        restoreFailureMessage = nil
        defer { isWalletBackupRestoreRunning = false }

        var operationError: Error?
        do {
            let didRestore = try await WalletOperationAdmission.shared.withWalletRestore {
                let restored: Bool = if BackupService.shared.hasPendingWalletRestore() {
                    await restoreVssBackup()
                } else {
                    await restoreFromMostRecentBackup()
                }
                do {
                    try connectionRecovery.checkCurrentOperation()
                } catch {
                    operationError = error
                    return false
                }
                guard restored else { return false }
                didCompleteWalletBackupRestore = true

                widgets.loadSavedWidgets()
                widgets.objectWillChange.send()
                pubkyProfile.scheduleInitializationAfterRestore()
                await startWallet(completingBackupRestore: true)
                return true
            }
            if let operationError {
                guard connectionRecovery.canReportOperationFailure() else { return }
                didWalletBackupRestoreFail = true
                restoreFailureMessage = AppViewModel.toastDescription(for: operationError)
                app.toast(operationError)
                return
            }
            // A successful import keeps a failure the wallet start that follows it reported.
            if didRestore {
                // Otherwise the node's next start recovers them.
                if wallet.nodeLifecycleState == .running {
                    restorePubkySwaps()
                }
            } else {
                didWalletBackupRestoreFail = true
                restoreFailureMessage = restoreFailureMessage ?? t("onboarding__restore_error_description")
            }
        } catch {
            Logger.warn("Wallet backup restore could not complete: \(error)", context: "AppScene")
            guard connectionRecovery.canReportOperationFailure() else { return }
            didWalletBackupRestoreFail = true
            restoreFailureMessage = AppViewModel.toastDescription(for: error)
        }
    }

    /// A swap provider known only as a contact can be asked once the contacts have loaded, however long that took.
    private func handleContactsLoaded(_ hasLoaded: Bool) {
        if hasLoaded, didCompleteWalletBackupRestore, wallet.nodeLifecycleState == .running {
            restorePubkySwaps()
        }
    }

    /// Finishes swap routes a restored wallet left in flight. A swap rebuilt from its provider's listing is claimed to
    /// Savings, since the payee's address did not survive the restore, so the user learns the payment came back; a
    /// swap still on record keeps its destination and is finished silently.
    private func restorePubkySwaps() {
        let recovery = pubkySwapsRecovery
        guard PubkySwapsRouteService.isEnabled, !wipeCoordinator.isGateUp, !recovery.isComplete, !isRestoringPubkySwaps else { return }
        let identity = pubkyProfile.publicKey
        let sessionID = session.id
        // A wipe, a new app session or another identity leaves the swaps to the wallet that is here now. A restore whose
        // Pubky session isn't back yet has no identity to keep: its session restoring later is no change.
        let isCurrent = { @MainActor in
            !Task.isCancelled && session.id == sessionID && !wipeCoordinator.isGateUp && wallet.walletExists == true
                && (identity == nil || pubkyProfile.publicKey == identity)
        }
        // Tracked with the swaps' other background work, which a wipe or sign-out cancels and waits for.
        isRestoringPubkySwaps = PubkySwapsRouteService.inBackground { @MainActor in
            defer { isRestoringPubkySwaps = false }
            // Contacts load in the Paykit session's own task, and a saved provider among them recovers its swaps.
            await contactsManager.waitUntilLoaded(timeout: .seconds(15))
            guard isCurrent() else { return }
            await recovery.run(
                candidates: { PubkySwapsRouteService.candidates(contacts: contactsManager.contacts.map(\.publicKey)) },
                haveContactsLoaded: { contactsManager.hasLoaded },
                isCurrent: isCurrent
            ) { restored, known in
                // A known swap keeps the destination it was committed with, such as the payee, so it is driven silently.
                for swapId in known {
                    PubkySwapsRouteService.inBackground { _ = try? await PubkySwapsRouteService.awaitClaim(swapId: swapId) }
                }
                for swapId in restored {
                    PubkySwapsRouteService.inBackground { @MainActor in
                        guard await (try? PubkySwapsRouteService.awaitClaim(swapId: swapId)) != nil, isCurrent() else { return }
                        app.toast(type: .info, title: t("wallet__swap_route_restored_title"), description: t("wallet__swap_route_restored_text"))
                    }
                }
            }
        }
    }

    /// Returns why a backup restore failed, or that an offline retry waits for the network, so the recovery screen
    /// shows that rather than the node start failure.
    private func retryWalletStart() async -> ConnectionRecoveryService.RetryResult {
        let lifecycle = connectionRecovery.lifecycleID
        restoreFailureMessage = nil
        do {
            try await connectionRecovery.perform(cancelsWithCaller: false) {
                do {
                    walletIsInitializing = true
                    didWalletBackupRestoreFail = false
                    let needsRestore = WalletBackupRestoreGate.retryNeedsRestore(
                        isRestoringWallet: wallet.isRestoringWallet,
                        didCompleteRestore: didCompleteWalletBackupRestore,
                        hasPendingRestore: BackupService.shared.hasPendingWalletRestore()
                    )
                    if !needsRestore {
                        _ = try connectionRecovery.replay()
                    }
                    try await wallet.stopLightningNode()
                    try connectionRecovery.checkCurrentOperation()
                    if needsRestore || BackupService.shared.hasPendingWalletRestore() {
                        await restoreAdmittedWalletBackupAndStart()
                    } else {
                        await startAdmittedWallet(completingBackupRestore: false, playsErrorHaptic: true)
                    }
                    try connectionRecovery.checkCurrentOperation()
                    if connectionRecovery.canReportStartupFailure() {
                        didWalletBackupRestoreFail = true
                        restoreFailureMessage = WalletBackupRestoreGate.retryFailureMessage(
                            restoreFailure: restoreFailureMessage,
                            isOnline: network.isConnected
                        )
                    }
                    if wallet.nodeLifecycleState == .running, !BackupService.shared.hasPendingWalletRestore(), !didWalletBackupRestoreFail {
                        connectionEditor = nil
                    }
                } catch {
                    guard connectionRecovery.canReportOperationFailure() else { return }
                    walletIsInitializing = true
                    didWalletBackupRestoreFail = true
                    app.toast(error)
                }
            }
        } catch ConnectionRecoveryService.AdmissionError.busy {
            return .notAdmitted
        } catch {
            guard !Task.isCancelled, connectionRecovery.isCurrentLifecycle(lifecycle) else { return .finished(failure: nil) }
            walletIsInitializing = true
            didWalletBackupRestoreFail = true
            Logger.error("Failed to start wallet on retry", context: "AppScene")
            app.toast(error)
            Haptics.notify(.error)
        }
        return .finished(failure: restoreFailureMessage)
    }

    private func retryPendingWalletRestoreIfNeeded() -> Bool {
        if WalletOperationAdmission.shared.isWalletWiping {
            return true
        }
        let retry = WalletLaunchPolicy.pendingRestoreRetry(
            isRestoreRunning: isWalletBackupRestoreRunning,
            hasPendingRestore: { BackupService.shared.hasPendingWalletRestore() },
            applicationState: UIApplication.shared.applicationState
        )
        switch retry {
        case .none:
            return false
        case .running:
            return true
        case .deferred:
            Logger.info("In the background, restoring the wallet once the app is active", context: "AppScene")
            return true
        case .start:
            Task { await restoreWalletBackupAndStart() }
            return true
        }
    }

    private func restoreFromMostRecentBackup() async -> Bool {
        BackupService.shared.setRestoring(true)
        wallet.usdtWallet.startRestoreReceiptWindow()
        defer {
            BackupService.shared.setRestoring(false)
            wallet.usdtWallet.endRestoreReceiptWindow()
        }

        guard let mnemonicData = try? Keychain.load(key: .bip39Mnemonic(index: 0)),
              let mnemonic = String(data: mnemonicData, encoding: .utf8)
        else { return false }

        let passphrase: String? = {
            guard let data = try? Keychain.load(key: .bip39Passphrase(index: 0)) else { return nil }
            return String(data: data, encoding: .utf8)
        }()

        // Check for RN backup and get its timestamp
        let hasRNBackup = await MigrationsService.shared.hasRNRemoteBackup(mnemonic: mnemonic, passphrase: passphrase)
        let rnTimestamp: UInt64? = await hasRNBackup ? (try? RNBackupClient.shared.getLatestBackupTimestamp()) : nil

        // Get VSS backup timestamp
        let vssTimestamp = await BackupService.shared.getLatestBackupTime()

        // Determine which backup is more recent
        let shouldRestoreRN: Bool = {
            guard hasRNBackup else { return false }
            guard let vss = vssTimestamp, vss > 0 else { return true } // No VSS, use RN
            guard let rn = rnTimestamp else { return false } // No RN timestamp, use VSS
            return rn >= vss // RN is same or newer
        }()

        if shouldRestoreRN {
            do {
                try await MigrationsService.shared.restoreFromRNRemoteBackup(mnemonic: mnemonic, passphrase: passphrase) {
                    try await WalletOperationAdmission.shared.withWalletRestore($0)
                }
            } catch {
                Logger.error("RN remote backup restore failed: \(error)", context: "AppScene")
                // Fall back to VSS
                return await restoreVssBackup()
            }
            do {
                try await BackupService.shared.restoreUsdtRecoveryAfterLegacyMigration()
                return true
            } catch {
                guard connectionRecovery.canReportOperationFailure() else { return false }
                restoreFailureMessage = AppViewModel.toastDescription(for: error)
                app.toast(error)
                return false
            }
        }

        return await restoreVssBackup()
    }

    private func restoreVssBackup() async -> Bool {
        do {
            try await BackupService.shared.performFullRestoreFromLatestBackup()
            return true
        } catch {
            guard connectionRecovery.canReportOperationFailure() else { return false }
            restoreFailureMessage = AppViewModel.toastDescription(for: error)
            app.toast(error)
            return false
        }
    }

    private func handleNodeLifecycleChange(_ state: NodeLifecycleState) {
        failedStartRetry.nodeStateChanged(to: state, isWipeGateUp: { WipeCoordinator.shared.isGateUp }, restarter: nodeRestarter)
        if state == .initializing {
            walletIsInitializing = true
        } else if state == .running {
            app.markAppStatusInit()
            // A restore whose first wallet start failed recovered no swaps, as that needs the node; any later start does.
            if didCompleteWalletBackupRestore {
                restorePubkySwaps()
            }
            BackupService.shared.startObservingBackups()
            QuickPayPaymentCoordinator.shared.reconcileAgainstLdk()
            Task.detached {
                // The node can now take the public invoice and address a stopped node left out.
                await PaykitPublicEndpoints.shared.markStale()
                await PaykitWalletService.shared.nodeStarted()
                await PaykitAutomaticPayments.shared.payWaiting()
            }
            Task.detached { await ReceiveAddressReservationStore.revealReservedForWallet() }
        } else {
            BackupService.shared.requestStopObservingBackups()
        }
    }

    /// The Dev Settings switch. Off ends what a sign-out ends, while the user stays signed in and keeps the profile.
    private func handlePaykitSwitch(_ isEnabled: Bool) {
        guard isEnabled else {
            if Env.paykitPushRelayOrigin != nil {
                PaykitPushRegistration.shared.suspend()
            }
            contactsManager.reset()
            paymentRequestPresenter.reset()
            paykitShutdown = Task {
                await PaykitWalletService.shared.shutdown(identityLeaves: true, keepsPause: true)
                // Without its wallet the list is empty, so nothing more expires.
                await paymentRequests.load()
            }
            return
        }
        Task {
            // Switched on again at once, the wallet must not open before the shutdown closes it.
            await paykitShutdown?.value
            PubkyProfileManager.startPaykitWallet()
        }
    }

    /// The signed-in session whose saved contacts the foreground reads, while contacts are on. Offline it is there too, for the
    /// contacts listed last. Nothing reads while a wipe runs.
    private var localContactSession: PubkyProfileManager.SignedInSession? {
        guard isContactRefreshForeground, PaykitFeatureFlags.isUIEnabled, wallet.walletExists == true, !wipeCoordinator.isGateUp,
              pubkyProfile.authState == .authenticated
        else { return nil }
        return pubkyProfile.currentSession
    }

    /// `localContactSession` while online, for the refreshes and imports that reach pubky.app.
    private var foregroundContactSession: PubkyProfileManager.SignedInSession? {
        network.isConnected ? localContactSession : nil
    }

    /// Goes on with approvals and disconnects of apps that were cut short. The user already said yes to them, so they need no unlock.
    private func resumeAppChanges(onlyPendingApprovals: Bool = false) {
        Task { @MainActor in
            await BackgroundTime.during("paykit app changes") {
                await PaykitAppApproval.tell(PaykitAppApproval().resume(onlyPending: onlyPendingApprovals))
                if !onlyPendingApprovals {
                    await PaykitAuthorizedApps().finishDisconnects()
                }
            }
        }
    }

    /// The one reload an opened wallet starts, or a read of the messages while the contacts are missing, under the foreground
    /// refresh's guards; every screen reads its contacts from the manager it fills.
    private func reloadContacts() {
        guard let session = localContactSession, pubkyProfile.automaticPaykitSession == session,
              let check = pubkyProfile.sessionCheck(), check.session == session
        else { return }
        startContactImport()
        // Tied to the sign-in alone: a read the app's going to the background interrupts still applies.
        contactsManager.reloadAfterWalletOpened(for: session.publicKey) {
            check.isCurrent() && pubkyProfile.automaticPaykitSession == session
        }
    }

    private func refreshForegroundContacts() async {
        guard let session = localContactSession, pubkyProfile.automaticPaykitSession == session else { return }
        startContactImport()
        do {
            try await contactsManager.refreshContacts(for: session.publicKey) { pubkyProfile.isCurrent(session) }
        } catch is CancellationError {
            return
        } catch {
            Logger.warn("Failed to refresh contacts: \(error)", context: "AppScene")
        }
    }

    private func pubkyForUpkeep() -> String? {
        guard !isWalletBackupRestoreRunning, !BackupService.shared.hasPendingWalletRestore() else { return nil }
        return pubkyProfile.automaticPaykitSession?.publicKey
    }

    private func startContactImport() {
        if !network.isConnected {
            contactsManager.legacyPaykitImport.waitForConnection()
        }
        guard contactImport == nil, let session = foregroundContactSession,
              pubkyProfile.automaticPaykitSession == session
        else { return }
        let id = UUID()
        let task = Task {
            defer {
                if contactImport?.id == id {
                    contactImport = nil
                }
                showPendingSubscriptionsEndedToast()
            }
            do {
                try await contactsManager.importSavedContacts(for: session.publicKey) {
                    foregroundContactSession == session && pubkyProfile.automaticPaykitSession == session
                }
            } catch is CancellationError {
                return
            } catch {
                Logger.warn("Failed to import contacts: \(PaykitWalletService.describe(error))", context: "AppScene")
            }
        }
        contactImport = (id, task)
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        isSceneActive = newPhase == .active
        if newPhase != .inactive {
            isContactRefreshForeground = newPhase == .active
        }
        Logger.info("Scene phase changed: \(newPhase)", context: "AppScene")
        BackupService.shared.setAppActive(newPhase == .active)
        PaykitBackgroundClose.shared.sceneChanged(to: newPhase)

        let returnedFromBackground = foregroundReturnTracker.scenePhaseChanged(to: newPhase)
        if returnedFromBackground {
            paymentRequestPresenter.forgetFailed()
            SparkManager.shared.appReturnedFromBackground()
        }

        if newPhase == .active {
            WakeManager.shared.sceneBecameActive()
        } else if newPhase == .background {
            WakeManager.shared.sceneEnteredBackground()
        }

        if newPhase == .background {
            // A failed start is never retried in the background; the return to the foreground retries it.
            failedStartRetry.appEnteredBackground()
            SparkManager.shared.appEnteredBackground()
            if settings.pinEnabled {
                // If PIN is enabled, lock the app when the app goes to the background
                paymentRequestPreparation?.suspendForAppLock(sheets: sheets)
                scannerManager.invalidateScansForAppLock()
                app.noteAppLocked()
                isPinVerified = false
            }
            hwWalletManager.onAppBackgrounded()
        }

        // `.inactive` is left alone: the iOS Bluetooth pairing alert puts the app there mid-connect.
        if newPhase == .active {
            if wipeCoordinator.isGateUp {
                wipeCoordinator.retry()
                guard !wipeCoordinator.isGateUp else { return }
            }

            if deferredWalletStart == .launch {
                deferredWalletStart = nil
                handleWalletExistsChange(wallet.walletExists)
            }

            resumeAppChanges()
            // A wait for Pubky Ring that its screen left, as under a PIN lock, goes on without Ring's link. Nothing while one runs.
            Task { await resumeRingSignIn() }
            // Called even behind the PIN screen, so a background release still pending is called off.
            hwWalletManager.onAppBecameActive()
            // Reconnect a known hardware device so its connection indicator turns green again;
            if isPinVerified || !settings.pinEnabled {
                Task { await hwWalletManager.reconnectOnForeground() }
            }
            if wallet.walletExists == true {
                if retryPendingWalletRestoreIfNeeded() {
                    return
                }
                let foregroundRestart = nodeRestarter.retryOnForeground(returnedFromBackground: returnedFromBackground)
                Task {
                    if await wallet.markNodeStoppedIfItStoppedItself(), network.isConnected {
                        nodeRestarter.restart(reason: "Node stopped itself")
                    }
                }
                if deferredWalletStart == .start {
                    deferredWalletStart = nil
                    let isNodeDown = switch wallet.nodeLifecycleState {
                    case .stopped, .initializing, .errorStarting: true
                    default: false
                    }
                    if isNodeDown, foregroundRestart == nil {
                        nodeRestarter.restart(reason: "App opened")
                    }
                }
                Task {
                    if pubkyProfile.isInitialized {
                        await pubkyProfile.checkAdoptedSource()
                    }
                    async let sessionRecovery: Void = network.isConnected ? pubkyProfile.restoreSessionIfNeeded() : ()
                    await clearDeliveredNotifications()
                    await LightningService.shared.reconnectPeers()
                    try? await wallet.sync()
                    await sessionRecovery
                }
            }
        }
    }

    private var areAllowancesEnabled: Bool {
        PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: showDevSettings, override: allowancesOverride)
    }

    private func updateRequestNotifications() async {
        guard Env.paykitPushRelayOrigin != nil, !wipeCoordinator.isGateUp else { return }
        await PaykitPushRegistration.shared.refresh(
            inputs: wakeRegistrationInputs, signedIn: pubkyProfile.automaticPaykitSession?.publicKey, contacts: contactsManager
        )
    }

    /// The requests in the list whose alerts go, none in a build without request notifications.
    private var settledRequestsWithAlerts: Set<PaykitPushSubject> {
        Env.paykitPushRelayOrigin == nil ? [] : PaykitPushContext.settled(paymentRequests.incoming)
    }

    /// Takes the alerts of offers away once the user answered them or they ended.
    private func clearSettledOffers() {
        guard Env.paykitPushRelayOrigin != nil, let context = PaykitPushContext.load() else { return }
        Task { await PaykitOpenOffers.clearSettled(of: context) }
    }

    private var wakeRegistrationInputs: WakeRegistrationInputs {
        WakeRegistrationInputs(
            isNodeReady: wallet.nodeLifecycleState == .running && !wipeCoordinator.isGateUp,
            pushToken: pushManager.deviceToken,
            authorizationStatus: pushManager.authorizationStatus,
            notificationsEnabled: settings.enableNotifications,
            pubkyPublicKey: pubkyProfile.publicKey
        )
    }

    /// Everything a payment request waits for except the sheets, which `SheetViewModel` tracks: the scene is active, a
    /// Paykit session is active, so no sign-out, profile deletion or launch restore is under way, and the main view is up.
    private var isReadyForPaymentRequest: Bool {
        PaykitFeatureFlags.isUIEnabled && isSceneActive && pubkyProfile.automaticPaykitSession != nil && isMainViewShown
    }

    /// Overlays can cover Sent without removing it from the Receive stack.
    private var sentRequestIsCovered: Bool {
        !network.isConnected || trezorManager.showPairingCode || HwQrSigner.shared.request != nil
    }

    static func finishSheetDismissal(
        in sheets: SheetViewModel,
        setSlidingOut: (Bool) -> Void,
        slideOut: () async -> Void = { try? await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds)) },
        presentIfReady: () -> Void
    ) async {
        guard sheets.activeSheetConfiguration == nil, !sheets.isReplacingSheet else {
            setSlidingOut(false)
            return
        }
        setSlidingOut(true)
        await slideOut()
        guard !Task.isCancelled else { return }
        setSlidingOut(false)
        presentIfReady()
    }

    /// As master's check: no sheet up or sliding out, and the drawer closed. Nor does Delete Profile ask anything.
    private var canPresentPaymentRequest: Bool {
        isReadyForPaymentRequest && sheets.canPresentPaymentRequest && !isSheetSlidingOut && !app.showDrawer
    }

    /// Presents a payable request nothing showed yet, with no sheet open, at each trigger: a session change, the scene
    /// coming to the foreground, the main view coming up, as after an unlock, a feed read, a new request in the list or a
    /// sheet closing. Everything is read again after the wallet answers. While an Allowance is about to pay, that comes first.
    private func presentIfReady() {
        if PaykitPushTap.Pending.shared.tap != nil {
            Task { await openNotifiedRequest() }
            return
        }
        guard PaykitSubscriptionReminders.Tap.shared.due == nil else {
            Task { await openDueSubscriptionPayment() }
            return
        }
        checkAfterPayments.run {
            guard await !presentSubscriptionProposal(), await !presentAllowanceProposal() else { return }
            paymentRequestPresenter.presentIfReady(PaymentRequestPresenter.Live(
                session: { pubkyProfile.automaticPaykitSession },
                identity: { $0.publicKey },
                lastFeedReadIdentity: { PaykitWalletService.lastFeedReadIdentity },
                isReady: { canPresentPaymentRequest && PaykitPushTap.Pending.shared.tap == nil && paymentRequests.opening == nil },
                present: { openPaymentRequest($0, destinations: $1) }
            ))
        }
    }

    /// A subscription a contact proposed opens its review by itself once, before anything else and under the same conditions
    /// as a payment request. Whether it did.
    private func presentSubscriptionProposal() async -> Bool {
        guard canPresentPaymentRequest, let session = pubkyProfile.automaticPaykitSession,
              PubkyPublicKeyFormat.matches(PaykitWalletService.lastFeedReadIdentity, session.publicKey),
              let proposal = try? await PaykitWalletRequests.shared.proposalForPresentation(),
              PaykitPushTap.Pending.shared.tap == nil, canPresentPaymentRequest, pubkyProfile.automaticPaykitSession == session
        else { return false }
        sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .review(proposal)))
        return true
    }

    /// An Allowance a contact asks this wallet to pay under opens its review by itself, before the next payment request and
    /// under the same conditions. Whether it did.
    private func presentAllowanceProposal() async -> Bool {
        guard canPresentPaymentRequest, let session = pubkyProfile.automaticPaykitSession,
              PubkyPublicKeyFormat.matches(PaykitWalletService.lastFeedReadIdentity, session.publicKey),
              let proposal = try? await PaykitWalletAllowances.shared.proposalForPresentation(),
              PaykitPushTap.Pending.shared.tap == nil, canPresentPaymentRequest, pubkyProfile.automaticPaykitSession == session
        else { return false }
        sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .allowanceReview(proposal)))
        return true
    }

    /// Close only the visible Sent result. Keep the tap for the usual identity and request checks after dismissal.
    @MainActor
    static func dismissSentForTap(
        _ pending: PaykitPushTap.Pending, in sheets: SheetViewModel, isCovered: Bool,
        sessionIdentity: String, feedIdentity: String?, context: @autoclosure () -> PaykitPushContext?, willDismiss: () -> Void
    ) {
        guard let tap = pending.tap, case .request = tap.subject,
              PubkyPublicKeyFormat.matches(sessionIdentity, tap.identity),
              PubkyPublicKeyFormat.matches(feedIdentity, tap.identity),
              let id = sheets.uncoveredSentRequest(isCovered: isCovered), tap.matches(context())
        else { return }
        willDismiss()
        sheets.hideSheetIfActive(presentationID: id, reason: "Opening a request from its notification")
    }

    /// A tapped alert opens the request or offer it named alone, once a payment request may be shown, or says why it can't. No other opens
    /// in its place, unless that can't be read for a while.
    private func openNotifiedRequest() async {
        let pending = PaykitPushTap.Pending.shared
        // The app can have opened the review by itself as it came to the front.
        if let tap = pending.tap, let route = sheets.subscriptionSheetItem?.route, tap.isOf(route) {
            pending.tap = nil
            return
        }
        guard let tap = pending.tap, isReadyForPaymentRequest, !isSheetSlidingOut, !app.showDrawer,
              let session = pubkyProfile.automaticPaykitSession else { return }
        if !sheets.canPresentPaymentRequest {
            Self.dismissSentForTap(
                pending, in: sheets, isCovered: sentRequestIsCovered, sessionIdentity: session.publicKey,
                feedIdentity: PaykitWalletService.lastFeedReadIdentity, context: PaykitPushContext.load()
            ) { isSheetSlidingOut = true }
            return
        }
        guard PubkyPublicKeyFormat.matches(session.publicKey, tap.identity), tap.matches(PaykitPushContext.load())
        else {
            pending.tap = nil
            if tap.subject.isOffer {
                tellOfferUnavailable(tap.subject)
            } else {
                PaymentRequestObstacle.unavailable.toast(in: app)
            }
            return
        }
        paymentRequestPresenter.reset()
        let canOpen = {
            canPresentPaymentRequest && pubkyProfile.automaticPaykitSession == session
                && PubkyPublicKeyFormat.matches(PaykitWalletService.lastFeedReadIdentity, tap.identity)
                && tap.matches(PaykitPushContext.load())
        }
        guard tap.subject.isOffer else {
            return await paymentRequests.openNotified(
                of: pending, canOpen: canOpen, onEnded: { $0.toast(in: app) }, onLetGo: presentIfReady
            )
        }
        await pending.openOffer(
            canOpen: canOpen,
            read: { try await PaykitOpenOffers.read(for: $0) },
            open: { sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: $0)) },
            onEnded: tellOfferUnavailable,
            onLetGo: presentIfReady
        )
    }

    private func tellOfferUnavailable(_ offer: PaykitPushSubject) {
        if case .allowance = offer {
            app.toast(
                type: .error, title: t("subscriptions__allowance_title"), description: t("subscriptions__allowance_error_unavailable"),
                accessibilityIdentifier: "AllowanceUnavailableToast"
            )
        } else {
            app.toast(
                type: .error, title: t("subscriptions__subscription"), description: t("subscriptions__unavailable"),
                accessibilityIdentifier: "SubscriptionUnavailableToast"
            )
        }
    }

    /// A tapped subscription reminder opens the payment it was for before any other request opens on its own, once a payment
    /// request may be shown. One paid or ended meanwhile opens nothing.
    private func openDueSubscriptionPayment() async {
        let session = pubkyProfile.automaticPaykitSession
        await paymentRequests.openDue(
            of: .shared,
            canOpen: { canPresentPaymentRequest && pubkyProfile.automaticPaykitSession == session },
            onEnded: presentIfReady
        )
    }

    private func handlePaykitAllowanceEvent(_ event: PaykitAllowanceEvent) {
        switch event {
        case let .offersAccepted(counterparties):
            announceAcceptedAllowanceOffers(from: counterparties)
        case let .paidAutomatically(counterparty, sats, delivery):
            let title = t("subscriptions__allowance_executed_title")
            let description = t(
                "subscriptions__allowance_executed_description",
                variables: [
                    "amount": AllowanceAmountText.fiat(sats: sats, currency: currency),
                    "name": contactsManager.nameInText(counterparty),
                ]
            )
            PaykitAllowanceNotifier.post(title: title, body: description, delivery: delivery) {
                tellOfAllowance(.lightning, title: title, description: description, identifier: "AllowancePaidToast", delivery: delivery)
            }
        case let .limitReached(counterparty, sats):
            let title = t("subscriptions__allowance_limit_title")
            let description = t(
                "subscriptions__allowance_limit_description",
                variables: [
                    "amount": AllowanceAmountText.fiat(sats: sats, currency: currency),
                    "name": contactsManager.nameInText(counterparty),
                ]
            )
            // The same request opens in Send while the app is in the foreground and unlocked; behind the PIN screen it waits,
            // so the notification is posted.
            PaykitAllowanceNotifier.post(title: title, body: description, skipsWhileActive: !isLockedForDeepLinks) {
                tellOfAllowance(.warning, title: title, description: description, identifier: "AllowanceLimitToast")
            }
        }
    }

    /// One announcement for all offers accepted after a feed read, since each fallback toast would replace the one before it.
    private func announceAcceptedAllowanceOffers(from publicKeys: [String]) {
        var counterparties: [String] = []
        for publicKey in publicKeys where !counterparties.contains(where: { PubkyPublicKeyFormat.matches($0, publicKey) }) {
            counterparties.append(publicKey)
        }
        let names = counterparties.map(contactsManager.nameInText)
        guard let first = names.first else { return }
        let title = t("subscriptions__allowance_offer_accepted_title")
        let description = names.count == 1
            ? t("subscriptions__allowance_offer_accepted_description", variables: ["name": first])
            : t("subscriptions__allowance_offers_accepted_description", variables: ["names": ListFormatter.localizedString(byJoining: names)])
        PaykitAllowanceNotifier.post(title: title, body: description, fallback: {
            tellOfAllowance(.success, title: title, description: description, identifier: "AllowanceOfferAcceptedToast")
        })
    }

    /// Shows the request in Send at once, which turns into its review once the ways to pay it are known. Only one the user
    /// opened, so with an `opening`, says why it can't be paid now; one that opened by itself, with its `destinations`, tries
    /// again once the app next comes back to the front. Returns whether Send shows it.
    @discardableResult
    private func openPaymentRequest(
        _ request: PaykitIncomingRequest, opening: PaymentRequestsModel.Opening? = nil, destinations: [PaykitDestination] = []
    ) -> Bool {
        guard sheets.canPresentPaymentRequest else { return false }
        if let obstacle = paymentRequests.obstacle(toPaying: request.id, opensByItself: opening == nil) {
            if opening != nil {
                obstacle.toast(in: app)
            }
            return false
        }
        let preparation = PaymentRequestPreparation(
            request: request,
            identity: PaykitWalletService.openWalletIdentity,
            openingId: opening?.id,
            firstPayment: opening?.firstPayment.map { SubscriptionFirstPayment($0.subscription, request: request.id) }
        )
        paymentRequestPreparation = preparation
        sheets.showSheet(.send, data: SendConfig(
            view: .confirm,
            preparation: preparation,
            onDismiss: {
                if preparation.isClosedByUser, isCurrent(preparation) {
                    paymentRequestPresenter.openingFailed(request.id)
                }
                preparation.dismiss(app: app, wallet: wallet, speed: settings.defaultTransactionSpeed)
            }
        ))
        Task {
            let obstacle = await prepare(request, for: preparation) { try await opening?.destinations.value ?? destinations }
            guard preparation.resolvedRoute == nil, preparation.unfundedSource == nil else {
                paymentRequests.endOpening(preparation.openingId)
                return
            }
            let wasCurrent = isCurrent(preparation)
            Self.endPaymentRequestPreparation(
                preparation, current: $paymentRequestPreparation, app: app, wallet: wallet,
                speed: settings.defaultTransactionSpeed, sheets: sheets, paymentRequests: paymentRequests
            )
            guard opening != nil else {
                // A way to pay that turns out to be something else lets go of the request, which isn't current any more then.
                if wasCurrent || obstacle != nil {
                    paymentRequestPresenter.openingFailed(request.id)
                }
                return
            }
            guard wasCurrent else { return }
            obstacle?.toast(in: app)
            if obstacle == .alreadyPaid || obstacle == .unavailable {
                PaykitWalletRequests.shared.foundEnded()
            }
        }
        return true
    }

    /// Resolves the request to its review. Returns why it can't be paid now, or nil when it can, the user was told already or
    /// Send was left meanwhile.
    private func prepare(
        _ request: PaykitIncomingRequest, for preparation: PaymentRequestPreparation, destinations: () async throws -> [PaykitDestination]
    ) async -> PaymentRequestObstacle? {
        do {
            let destinations = try await destinations()
            guard isCurrent(preparation) else { return nil }
            let context = ContactPaymentContext(publicKey: request.payee, incomingPaymentRequest: request, destinations: destinations)
            if let obstacle = preparation.claimSend(for: context, app: app) {
                return obstacle
            }
            try await app.handleScannedData(
                PaykitDestination.paymentRequest(from: destinations),
                claimedContactPaymentContext: context,
                alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats,
                hasSyncedSavings: request.period != nil || wallet.hasSyncedOnchainSinceStart,
                isCurrentScan: { isCurrent(preparation) }
            )
            // Leaving Send cancels the reading, so what was read isn't a payment and took Send's place.
            guard isCurrent(preparation), app.ownsContactPaymentContext(context) else { return .unavailable }
            let approvedRoute = preparation.firstPayment == nil ? nil : PaymentNavigationHelper.approvedUsdtRoute(context)
            guard PaymentNavigationHelper.appropriateSendRoute(app: app, currency: currency, settings: settings) != nil,
                  let route = approvedRoute ?? PaymentNavigationHelper.contactPaymentRoute(app: app, currency: currency, settings: settings)
            else {
                guard app.didRejectScannedPayment else { return .unavailable }
                if let source = app.unfundedSource, !paymentRequests.isOver(request.id) {
                    _ = preparation.showUnfundedRequest(source, identity: PaykitWalletService.openWalletIdentity, app: app, sheets: sheets)
                }
                markPaymentRequestShown(request)
                return nil
            }
            _ = preparation.complete(route: route, identity: PaykitWalletService.openWalletIdentity, app: app, sheets: sheets)
            return nil
        } catch let error as PaykitAmountError {
            guard isCurrent(preparation) else { return nil }
            markPaymentRequestShown(request)
            app.toast(error)
            return nil
        } catch {
            guard preparation.ownsSheet(sheets) else { return nil }
            return PaymentRequestObstacle(opening: error)
        }
    }

    private func markPaymentRequestShown(_ request: PaykitIncomingRequest) {
        guard let identity = PaykitWalletService.openWalletIdentity else { return }
        PaykitShownRequests.keychain.markShown(request.id, identity: identity)
    }

    private func isCurrent(_ preparation: PaymentRequestPreparation) -> Bool {
        PaykitFeatureFlags.isUIEnabled && preparation.isCurrent(
            isSceneActive: isSceneActive, isUnlocked: isPinVerified || !settings.pinEnabled,
            identity: PaykitWalletService.openWalletIdentity, app: app, sheets: sheets
        )
    }

    private var isPaymentRequestPreparationInvalid: Bool {
        guard let paymentRequestPreparation else { return false }
        if paymentRequestPreparation.unfundedSource != nil, let request = paymentRequestPreparation.request {
            return !isCurrent(paymentRequestPreparation) || paymentRequests.isOver(request.id)
        }
        if paymentRequestPreparation.resolvedRoute != nil {
            return !paymentRequestPreparation.ownsSheet(sheets) ||
                (paymentRequestPreparation.isSuspendedForAppLock &&
                    !paymentRequestPreparation.ownsResolvedContext(identity: PaykitWalletService.openWalletIdentity, app: app, sheets: sheets))
        }
        return !isCurrent(paymentRequestPreparation)
    }

    /// Why the read-only review closes, when that is because its request ended: Send has set nothing up for such a review, so it
    /// says nothing itself. Nil when something else closes it.
    static func noticeClosingUnfundedReview(
        _ preparation: PaymentRequestPreparation, identity: String?, app: AppViewModel, sheets: SheetViewModel,
        paymentRequests: PaymentRequestsModel, now: Date = Date()
    ) -> (identity: String, obstacle: PaymentRequestObstacle)? {
        guard preparation.unfundedSource != nil, preparation.ownsSheet(sheets), let identity, preparation.matchesIdentity(identity),
              preparation.paymentContext == app.contactPaymentContext,
              let request = preparation.request, paymentRequests.isOver(request.id) || request.isExpired(at: now)
        else { return nil }
        return (identity, paymentRequests.obstacleClosingReview(of: request))
    }

    static func endPaymentRequestPreparation(
        _ preparation: PaymentRequestPreparation, current: Binding<PaymentRequestPreparation?>,
        app: AppViewModel, wallet: WalletViewModel, speed: TransactionSpeed, sheets: SheetViewModel,
        paymentRequests: PaymentRequestsModel, invalidatedFor identity: String? = nil, now: Date = Date(),
        notify: ((identity: String, obstacle: PaymentRequestObstacle)) -> Void = { _ in }
    ) {
        if let identity, let notice = noticeClosingUnfundedReview(
            preparation, identity: identity, app: app, sheets: sheets, paymentRequests: paymentRequests, now: now
        ) {
            notify(notice)
        }
        preparation.clear()
        preparation.releaseSend(app: app, wallet: wallet, speed: speed)
        if preparation.ownsSheet(sheets) {
            sheets.hideSheet(reason: "Incoming payment request preparation ended")
        }
        if current.wrappedValue === preparation {
            current.wrappedValue = nil
        }
        paymentRequests.endOpening(preparation.openingId)
    }

    /// Says that a request expired before the user opened it.
    private func queueExpiryToast() {
        let openRequestId = app.contactPaymentContext?.incomingPaymentRequest?.id
        guard paymentRequests.expired.contains(where: { $0 != openRequestId }) else { return }
        hasPendingExpiryToast = true
        showPendingRequestToasts()
    }

    /// Wait for both the app and its owner to return before saying why a request closed.
    private func showPendingRequestToasts() {
        guard scenePhase == .active, isPinVerified || !settings.pinEnabled else { return }
        if let notice = pendingReviewNotice {
            pendingReviewNotice = nil
            if PaykitWalletService.openWalletIdentity == notice.identity {
                notice.obstacle.toast(in: app)
            }
        }
        if hasPendingExpiryToast {
            hasPendingExpiryToast = false
            PaymentRequestObstacle.expired.toast(in: app)
        }
    }

    /// Tells what an Allowance did in the app, at once or when it is next in front and unlocked.
    private func tellOfAllowance(
        _ type: Toast.ToastType, title: String, description: String, identifier: String, delivery: PaykitNoticeDelivery? = nil
    ) {
        allowanceMessage.tell(if: canShowAllowanceMessage(), delivery: delivery) {
            app.toast(type: type, title: title, description: description, accessibilityIdentifier: identifier, interruptible: false)
        }
    }

    private func showPendingAllowanceMessage(isActive: Bool? = nil) {
        allowanceMessage.show(if: canShowAllowanceMessage(isActive: isActive))
    }

    /// By the live phase by default, as `showPendingSubscriptionsEndedToast`.
    private func canShowAllowanceMessage(isActive: Bool? = nil) -> Bool {
        (isActive ?? isSceneActive) && (isPinVerified || !settings.pinEnabled)
    }

    private func showPendingProfileUpdateToast() {
        guard pubkyProfile.sessionRestorationNeedsUpdate,
              scenePhase == .active, isPinVerified || !settings.pinEnabled
        else { return }
        pubkyProfile.sessionRestorationNeedsUpdate = false
        app.toast(type: .error, title: t("common__error"), description: t("profile__update_required"), interruptible: false)
    }

    /// Tells once, from the import, that the update ended the user's subscriptions and allowances. It stays until closed.
    /// A task's `scenePhase` is the one it started with, so by default this goes by the live one.
    private func showPendingSubscriptionsEndedToast(isActive: Bool? = nil) {
        guard isActive ?? isSceneActive, isPinVerified || !settings.pinEnabled, let session = pubkyProfile.automaticPaykitSession
        else { return }
        contactsManager.legacyPaykitImport.showDueNotice(for: session.publicKey) {
            app.toast(
                type: .info, title: t("subscriptions__title"), description: t("subscriptions__ended_by_update"), autoHide: false,
                accessibilityIdentifier: LegacyPaykitImport.noticeIdentifier, interruptible: false
            )
        }
    }

    /// The QR overlay has its own window above the app, so it stays hidden behind the PIN lock and the wipe gate.
    private func updateHwQrOverlay() {
        let isUnlocked = !settings.pinEnabled || isPinVerified
        HwQrOverlayWindow.shared.setPresented(HwQrSigner.shared.request != nil && isUnlocked && !wipeCoordinator.isGateUp)
    }

    /// Leave the other request shortcuts available when the user opens the app or taps one request.
    private func clearDeliveredNotifications() async {
        let center = UNUserNotificationCenter.current()
        let deliveredNotifications = await center.deliveredNotifications()
        guard !deliveredNotifications.isEmpty else { return }
        let keepRequests = Env.paykitPushRelayOrigin != nil && settings.enableNotifications
        let settled = settings.enableNotifications ? PaykitPushContext.settled(paymentRequests.incoming) : []
        let isNoticeAllowed = settings.enableNotifications && areAllowancesEnabled
        let openIdentity = PaykitWalletService.openWalletIdentity
        // As after a cold start, where the wallet opens only later.
        let heldIdentity = openIdentity == nil ? PaykitWalletService.heldIdentity() : nil
        let clear = deliveredNotifications.compactMap { notification -> String? in
            let request = notification.request
            if keepRequests, PaykitPushTap.keepDelivered(request.content.userInfo, settled: settled) {
                return nil
            }
            if PaykitPushWake.keepsInsufficientBalance(
                identifier: request.identifier, info: request.content.userInfo, isAllowed: isNoticeAllowed, openIdentity: openIdentity,
                heldIdentity: heldIdentity, settled: settled
            ) {
                return nil
            }
            return request.identifier
        }
        guard !clear.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: clear)
    }

    /// Feed both vendors' device snapshots into the watch-only manager. This is the only link between
    /// the vendor managers and it, kept in the composition root so none of them references another.
    private func pushHardwareDevices() {
        let connected: (deviceId: String, walletId: String?)? = if let trezorDevice = trezorManager.connectedDevice {
            (trezorDevice.id, trezorManager.connectedWalletId)
        } else if let jadeDevice = jadeManager.connected {
            (jadeDevice.id, jadeDevice.walletId)
        } else {
            nil
        }
        hwWalletManager.updateDevices(
            knownDevices: (trezorManager.knownDevices + jadeManager.knownDevices).sorted { $0.lastConnectedAt > $1.lastConnectedAt },
            connectedDeviceId: connected?.deviceId,
            connectedWalletId: connected?.walletId
        )
    }

    private func handleNetworkChange(_ isConnected: Bool) {
        Logger.info("Network changed: \(isConnected ? "connected" : "disconnected")", context: "AppScene")

        app.toast(
            type: isConnected ? .success : .warning,
            title: isConnected ? t("other__connection_back_title") : t("other__connection_issue"),
            description: isConnected ? t("other__connection_back_msg") : t("other__connection_issue_explain")
        )

        if isConnected {
            PaykitWalletService.returned()
            guard wallet.walletExists == true, !wipeCoordinator.isGateUp else { return }
            // A background launch restores and starts nothing until the app is opened.
            guard deferredWalletStart != .launch else { return }

            if retryPendingWalletRestoreIfNeeded() {
                return
            }

            // Refresh currency rates when network is restored - critical for UI
            // to display balances (MoneyText returns "0" if rates are nil)
            Task {
                async let sessionRecovery: Void = pubkyProfile.restoreSessionIfNeeded()
                await currency.refresh()
                await sessionRecovery
            }

            // Restart node if necessary (e.g. create/restore was skipped due to offline)
            Task {
                await wallet.markNodeStoppedIfItStoppedItself()
                switch wallet.nodeLifecycleState {
                case .stopped, .initializing, .errorStarting:
                    nodeRestarter.restart(reason: "Network restored")
                default:
                    break
                }
            }
        }
    }

    private func handleQuickAction(_ notification: Notification) {
        guard !wipeCoordinator.isGateUp,
              let userInfo = notification.userInfo,
              let shortcutType = userInfo["shortcutType"] as? String
        else {
            return
        }

        switch shortcutType {
        case "Recovery":
            showRecoveryScreen = true
        default:
            break
        }
    }

    private func handleWipeGateChange(from previous: WipeCoordinator.Gate, to gate: WipeCoordinator.Gate) {
        if gate != .none {
            sheets.hideSheet(reason: "Wipe gate raised")
        } else if previous == .blocked, wipeCoordinator.didHoldLaunch {
            // The launch stopped while the lockout state could not be verified: start it over. A block raised later lifts
            // over a session that is still running, behind its own PIN check.
            session.bump()
        }
    }

    private func handleBackupFailure(intervalMinutes: Int) {
        app.toast(
            type: .error,
            title: t("settings__backup__failed_title"),
            description: tPlural("settings__backup__failed_message", arguments: ["interval": intervalMinutes])
        )
    }
}

/// A background push (`remote-notification`) can launch the app on a locked phone, where the node would start for nothing
/// and be suspended mid-start. The wallet starts once the app is opened instead.
enum WalletLaunchPolicy {
    static func defersStart(applicationState: UIApplication.State) -> Bool {
        applicationState == .background
    }

    /// A pending restore ends by starting the node, so in the background a new one waits for the app to be opened, where
    /// the `.active` path retries it. A restore already running is left to finish.
    static func pendingRestoreRetry(
        isRestoreRunning: Bool,
        hasPendingRestore: () -> Bool,
        applicationState: UIApplication.State
    ) -> PendingRestoreRetry {
        if isRestoreRunning {
            return .running
        }
        guard hasPendingRestore() else { return .none }
        return defersStart(applicationState: applicationState) ? .deferred : .start
    }
}

enum PendingRestoreRetry: Equatable {
    /// No restore is pending.
    case none
    /// A restore is already running and finishes on its own.
    case running
    /// In the background: the restore starts once the app is active.
    case deferred
    /// Start the pending restore now.
    case start
}

enum DeferredWalletStart: Equatable {
    /// A background push launched the app: the whole launch, restore included, runs once it is active.
    case launch
    /// An automatic start came while in the background: the node starts once the app is active.
    case start
}

/// What the sheet-close trigger follows: a change of either restarts its wait.
private struct PaymentRequestSheetState: Equatable {
    let presentationID: UUID?
    let isReplacing: Bool
}
