import Combine
import SwiftUI
import UserNotifications

struct IncomingPaykitPaymentRequestPresentationFeedback: Equatable {
    struct Toast: Equatable {
        let titleKey: String
        let descriptionKey: String
        let accessibilityIdentifier: String
        let isInformational: Bool
    }

    let diagnosticReason: IncomingPaykitPaymentRequestFailureReason
    let isTerminal: Bool
    let shouldLogDiagnostic: Bool
    let toast: Toast?

    init(
        deferral: PaykitPaymentRequestPresentationDeferral,
        fallbackReason: IncomingPaykitPaymentRequestFailureReason,
        shouldLogNonTerminalDiagnostic: Bool = false
    ) {
        switch deferral {
        case .requestedPresentationEnded:
            diagnosticReason = fallbackReason
            isTerminal = true
            shouldLogDiagnostic = true
            toast = Toast(
                titleKey: "wallet__payment_request",
                descriptionKey: "wallet__payment_request_unavailable",
                accessibilityIdentifier: "PaymentRequestUnavailableToast",
                isInformational: false
            )
        case let .requestExpired(wasRequested):
            diagnosticReason = .requestExpired
            isTerminal = true
            shouldLogDiagnostic = true
            toast = wasRequested ? Toast(
                titleKey: "wallet__payment_request",
                descriptionKey: "wallet__payment_request_expired",
                accessibilityIdentifier: "PaymentRequestExpiredToast",
                isInformational: false
            ) : nil
        case .retryScheduled:
            diagnosticReason = fallbackReason
            isTerminal = false
            shouldLogDiagnostic = shouldLogNonTerminalDiagnostic
            toast = nil
        case .ignored:
            diagnosticReason = fallbackReason
            isTerminal = false
            shouldLogDiagnostic = false
            toast = nil
        }
    }

    init(paymentDetailsPendingWasRequested: Bool) {
        diagnosticReason = .paymentDetailsPending
        isTerminal = false
        shouldLogDiagnostic = true
        toast = paymentDetailsPendingWasRequested ? Toast(
            titleKey: "wallet__payment_request",
            descriptionKey: "wallet__payment_request_waiting_for_details",
            accessibilityIdentifier: "PaymentRequestWaitingForDetailsToast",
            isInformational: true
        ) : nil
    }

    func diagnosticMessage(for request: PaykitPaymentRequest) -> String? {
        guard shouldLogDiagnostic else { return nil }
        let outcome = diagnosticReason == .paymentDetailsPending ? "Deferred" : "Rejected"
        return "\(outcome) incoming Paykit payment request presentation: category=\(diagnosticReason.category) " +
            "reason=\(diagnosticReason.rawValue) " +
            "counterparty=\(PaykitPaymentRequestDiagnostics.redactedCounterparty(request.counterparty))"
    }
}

struct IncomingPaykitPaymentRequestPresentationState: Equatable {
    let requestedPresentationId: PaykitPaymentRequest.ID?
    let retryTrigger: Int
    let expirationTrigger: Int
    let unavailableTrigger: Int
    let pendingRequestIds: [PaykitPaymentRequest.ID]

    init(
        requestedPresentationId: PaykitPaymentRequest.ID?,
        retryTrigger: Int,
        expirationTrigger: Int,
        unavailableTrigger: Int,
        pendingRequestIds: [PaykitPaymentRequest.ID] = []
    ) {
        self.requestedPresentationId = requestedPresentationId
        self.retryTrigger = retryTrigger
        self.expirationTrigger = expirationTrigger
        self.unavailableTrigger = unavailableTrigger
        self.pendingRequestIds = pendingRequestIds
    }

    @MainActor
    init(_ manager: PaykitPaymentRequestManager) {
        self.init(
            requestedPresentationId: manager.requestedPresentationId,
            retryTrigger: manager.presentationRetryTrigger,
            expirationTrigger: manager.requestedPresentationExpirationTrigger,
            unavailableTrigger: manager.requestedPresentationUnavailableTrigger,
            pendingRequestIds: manager.pendingRequests.map(\.id)
        )
    }
}

enum IncomingPaykitPaymentRequestPresentationDispatch: Equatable {
    case presentFeedback(IncomingPaykitPaymentRequestPresentationFeedback, PaykitPaymentRequest)
    case presentNext
}

@Observable @MainActor
final class IncomingPaykitPaymentRequestPreparation {
    private(set) var request: PaykitPaymentRequest?
    private(set) var resolvedRoute: SendRoute?
    private let session: PubkyProfileManager.SignedInSession?
    var paymentContext: ContactPaymentContext?
    var isSuspendedForAppLock = false

    init(request: PaykitPaymentRequest, session: PubkyProfileManager.SignedInSession?) {
        self.request = request
        self.session = session
    }

    func visibleRequest(
        manager: PaykitPaymentRequestManager,
        session: PubkyProfileManager.SignedInSession?,
        paymentContext: ContactPaymentContext?,
        now: Date = Date()
    ) -> PaykitPaymentRequest? {
        guard let request, matchesSession(session),
              paymentContext == self.paymentContext,
              manager.isCurrentPresentation(request) || manager.isWaitingForPresentationRetry(request),
              !request.isExpired(at: now)
        else { return nil }
        return request
    }

    func matchesSession(_ session: PubkyProfileManager.SignedInSession?) -> Bool {
        session != nil && session == self.session
    }

    func clear() {
        request = nil
        resolvedRoute = nil
        isSuspendedForAppLock = false
    }

    func dismiss(app: AppViewModel, wallet: WalletViewModel, speed: TransactionSpeed) {
        if isSuspendedForAppLock, let paymentContext, app.ownsContactPaymentContext(paymentContext) {
            app.resetSendState()
            wallet.resetSendState(speed: speed)
        }
        clear()
    }

    func ownsSheet(_ sheets: SheetViewModel) -> Bool {
        sheets.activeSheetConfiguration?.id == .send &&
            (sheets.activeSheetConfiguration?.data as? SendConfig)?.preparation === self && !sheets.isReplacingSheet
    }

    func ownsResolvedContext(session: PubkyProfileManager.SignedInSession?, app: AppViewModel, sheets: SheetViewModel) -> Bool {
        guard resolvedRoute != nil, let request, let paymentContext else { return false }
        return matchesSession(session) && ownsSheet(sheets) &&
            app.contactPaymentContext == paymentContext &&
            paymentContext.incomingPaymentRequest?.id == request.id
    }

    func suspendForAppLock(sheets: SheetViewModel) {
        guard resolvedRoute != nil, ownsSheet(sheets) else { return }
        isSuspendedForAppLock = true
    }

    func retainReviewOnAppLock(
        root: SendRoute,
        path: [SendRoute],
        isSubmittingPayment: Bool,
        isHardwarePayment: Bool,
        session: PubkyProfileManager.SignedInSession?,
        app: AppViewModel,
        sheets: SheetViewModel
    ) -> Bool {
        let route = path.last ?? root
        let reviewRoute = route == .pin ? path.dropLast().last ?? root : route
        guard isSuspendedForAppLock, reviewRoute == .confirm,
              !isSubmittingPayment, !isHardwarePayment, !app.paykitUsesUsdt,
              ownsResolvedContext(session: session, app: app, sheets: sheets)
        else { return false }
        resolvedRoute = .confirm
        return true
    }

    func complete(
        route: SendRoute,
        manager: PaykitPaymentRequestManager,
        session: PubkyProfileManager.SignedInSession?,
        app: AppViewModel,
        sheets: SheetViewModel
    ) -> Bool {
        guard !Task.isCancelled, ownsSheet(sheets), paymentContext != nil,
              let request = visibleRequest(manager: manager, session: session, paymentContext: app.contactPaymentContext),
              manager.isCurrentPresentation(request)
        else { return false }
        resolvedRoute = route
        return true
    }

    func whilePreparing<T>(_ operation: () async throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result = try await operation()
            try Task.checkCancellation()
            return result
        } onCancel: {
            Task { @MainActor [weak self] in self?.clear() }
        }
    }
}

@MainActor
enum IncomingPaykitPaymentRequestPresentationDispatcher {
    static func canHandleSubscriptionNotification(
        manager: PaykitPaymentRequestManager,
        app: AppViewModel,
        sheets: SheetViewModel
    ) -> Bool {
        manager.requestedPresentationId == nil &&
            sheets.activeSheetConfiguration == nil &&
            !sheets.isReplacingSheet &&
            app.contactPaymentContext == nil
    }

    static func presentNextItem(
        manager: PaykitPaymentRequestManager,
        sheets: SheetViewModel,
        canRetryPreparation: Bool,
        handleSubscriptionNotification: () async -> Void,
        allowanceProposal: () -> PaykitAllowanceEntry? = { nil },
        presentPaymentRequest: () async -> Void
    ) async {
        guard sheets.activeSheetConfiguration == nil || canRetryPreparation,
              !sheets.isReplacingSheet
        else { return }
        if canRetryPreparation || manager.requestedPresentationId != nil {
            await presentPaymentRequest()
            return
        }
        if PaykitSubscriptionNotificationTargetStore.load() != nil {
            await handleSubscriptionNotification()
            guard PaykitSubscriptionNotificationTargetStore.load() == nil,
                  sheets.activeSheetConfiguration == nil,
                  !sheets.isReplacingSheet
            else { return }
        }
        if let subscription = manager.subscriptionProposalForPresentation() {
            sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .review(subscription)))
            return
        }
        if let allowance = allowanceProposal() {
            sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .allowanceReview(allowance)))
            return
        }
        await presentPaymentRequest()
    }

    static func feedback(
        deferring request: PaykitPaymentRequest,
        reason: IncomingPaykitPaymentRequestFailureReason,
        with manager: PaykitPaymentRequestManager
    ) -> IncomingPaykitPaymentRequestPresentationFeedback {
        if reason == .endpointNotPayable {
            manager.dismissPreparingRequest(request)
            return IncomingPaykitPaymentRequestPresentationFeedback(
                deferral: .requestedPresentationEnded,
                fallbackReason: reason
            )
        }
        let result = manager.deferPresentation(request, diagnosticReason: reason)
        return IncomingPaykitPaymentRequestPresentationFeedback(
            deferral: result.deferral,
            fallbackReason: reason,
            shouldLogNonTerminalDiagnostic: result.shouldLogDiagnostic
        )
    }

    static func finishPendingPrivateLink(
        for request: PaykitPaymentRequest,
        with manager: PaykitPaymentRequestManager
    ) -> IncomingPaykitPaymentRequestPresentationFeedback? {
        let wasRequested = manager.requestedPresentationId == request.id
        guard manager.markPresentedIfPending(request) else { return nil }
        return IncomingPaykitPaymentRequestPresentationFeedback(paymentDetailsPendingWasRequested: wasRequested)
    }

    /// Ends a presentation the user asked for once its payment details fail to resolve, so the send sheet stops loading
    /// and the user sees why; the request stays in Payment Requests to try again. Automatic presentations keep retrying.
    static func finishRequestedPresentationAfterResolutionFailure(
        for request: PaykitPaymentRequest,
        with manager: PaykitPaymentRequestManager
    ) -> IncomingPaykitPaymentRequestPresentationFeedback? {
        guard manager.requestedPresentationId == request.id else { return nil }
        return finishPendingPrivateLink(for: request, with: manager)
    }

    static func handleStateChange(
        from previous: IncomingPaykitPaymentRequestPresentationState,
        to current: IncomingPaykitPaymentRequestPresentationState,
        manager: PaykitPaymentRequestManager
    ) -> [IncomingPaykitPaymentRequestPresentationDispatch] {
        var dispatches: [IncomingPaykitPaymentRequestPresentationDispatch] = []
        if current.expirationTrigger != previous.expirationTrigger {
            while let request = manager.consumeExpiredRequestedPresentation() {
                dispatches.append(
                    .presentFeedback(
                        IncomingPaykitPaymentRequestPresentationFeedback(
                            deferral: .requestExpired(wasRequested: true),
                            fallbackReason: .resolutionFailed
                        ),
                        request
                    )
                )
            }
        }
        if current.unavailableTrigger != previous.unavailableTrigger {
            while let request = manager.consumeUnavailableRequestedPresentation() {
                dispatches.append(
                    .presentFeedback(
                        IncomingPaykitPaymentRequestPresentationFeedback(
                            deferral: .requestedPresentationEnded,
                            fallbackReason: .resolutionFailed
                        ),
                        request
                    )
                )
            }
        }
        if current.retryTrigger != previous.retryTrigger ||
            previous.requestedPresentationId != current.requestedPresentationId && current.requestedPresentationId != nil ||
            current.expirationTrigger != previous.expirationTrigger ||
            current.pendingRequestIds.contains(where: { !previous.pendingRequestIds.contains($0) })
        {
            dispatches.append(.presentNext)
        }
        return dispatches
    }
}

enum PaykitPaymentRequestPollingRound: Equatable {
    case skip
    case refreshInbox
    case refreshInboxAndMaintenance
}

struct PaykitPaymentRequestPollingSchedule {
    let nextDelay: Duration = .seconds(10)
    private static let maintenanceIntervals: [Duration] = [.seconds(30), .seconds(60)]
    private var maintenanceIntervalIndex = 0
    private var nextMaintenance: ContinuousClock.Instant

    init(now: ContinuousClock.Instant = .now) {
        nextMaintenance = now.advanced(by: Self.maintenanceIntervals[0])
    }

    mutating func takeRound(isConnected: Bool, now: ContinuousClock.Instant = .now) -> PaykitPaymentRequestPollingRound {
        guard isConnected else { return .skip }

        guard now >= nextMaintenance else { return .refreshInbox }
        maintenanceIntervalIndex = min(maintenanceIntervalIndex + 1, Self.maintenanceIntervals.count - 1)
        nextMaintenance = now.advanced(by: Self.maintenanceIntervals[maintenanceIntervalIndex])
        return .refreshInboxAndMaintenance
    }
}

/// What the root of the app shows. The wipe gate wins over every other state, so nothing can be reached above it while a
/// wipe is pending or the lockout state cannot be verified.
enum AppRootContent: Equatable {
    case wipeGate
    case trezorEmulatorTest
    case profileRecovery
    case migrationLoading
    case recovery
    case criticalUpdate
    case wallet

    static func resolve(
        isWipeGateUp: Bool,
        isTrezorEmulatorTesting: Bool,
        isShowingMigrationLoading: Bool,
        isRecoveryShown: Bool,
        hasCriticalUpdate: Bool,
        isProfileRecoveryBlocking: Bool = false
    ) -> AppRootContent {
        if isWipeGateUp {
            return .wipeGate
        }
        if isTrezorEmulatorTesting {
            return .trezorEmulatorTest
        }
        if isProfileRecoveryBlocking, !hasCriticalUpdate {
            return .profileRecovery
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
    @StateObject private var migrations = MigrationsService.shared
    @StateObject private var wipeCoordinator = WipeCoordinator.shared
    @ObservedObject private var onchain = OnchainReadinessSource.shared
    @StateObject private var languageManager = LanguageManager.shared
    @StateObject private var pubkyProfile: PubkyProfileManager
    @StateObject private var contactsManager = ContactsManager()
    @State private var keyboardManager = KeyboardManager()
    @State private var trezorManager: TrezorManager
    @State private var trezorViewModel: TrezorViewModel
    @State private var jadeManager: JadeManager
    @State private var hwWalletManager: HwWalletManager
    @State private var calculatorInputManager = CalculatorInputManager()
    @State private var paykitPaymentRequestManager = PaykitPaymentRequestManager()
    @State private var paykitProofRefresh = PaykitPaymentProofRefreshState()
    @State private var incomingPaymentRequestPreparation: IncomingPaykitPaymentRequestPreparation?
    @State private var receivedPaymentBackfillCache = PaykitReceivedPaymentBackfillCache(
        activityChanges: CoreService.shared.activity.activitiesChangedPublisher
    )
    @State private var paykitAllowanceManager = PaykitAllowanceManager()
    @State private var activatedAutomaticPaykitIdentity: String?
    @AppStorage("showDevSettings") private var showDevSettings = Env.isDebug
    @AppStorage(PaykitFeatureFlags.allowancesEnabledKey) private var allowancesOverride: Bool?

    @State private var hideSplash = false
    @State private var removeSplash = false
    @State private var isOrphanedKeychainKept = false
    @State private var walletIsInitializing: Bool? = nil
    @State private var isWalletBackupRestoreRunning = false
    @State private var didWalletBackupRestoreFail = false
    /// Set once the backup restore of the wallet being restored in this process finished, so a retried start skips it.
    @State private var didCompleteWalletBackupRestore = false
    /// Set once a restored wallet's swap routes were recovered; recovery needs a running node.
    @State private var didRestorePubkySwaps = false
    @State private var isRestoringPubkySwaps = false
    /// Why the last backup restore failed, shown on the connection recovery screen after its retry.
    @State private var restoreFailureMessage: String?
    @ObservedObject private var connectionRecovery = ConnectionRecoveryService.shared
    @State private var connectionEditor: ConnectionRecoveryService.Editor?
    @State private var isPinVerified: Bool = false
    @State private var showRecoveryScreen = false
    /// Lets only a return from the background retry a failed node start, not a brief inactive phase.
    @State private var foregroundReturnTracker = ForegroundReturnTracker()
    @State private var paykitLifecycleTask: Task<Void, Never>?
    @State private var isPaykitSceneActive = false
    @State private var hasPendingExpiryToast = false
    @State private var isContactRefreshForeground = false
    @State private var shopContactImport: (id: UUID, task: Task<Void, Never>)?
    @State private var foregroundWalletSync: Task<Void, Never>?
    /// What waits for the app to be active, after a background push launched it or a start came while in the background.
    @State private var deferredWalletStart: DeferredWalletStart?
    @State private var failedStartRetry = FailedStartRetry()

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
        PaykitFeatureFlags.enforceBuildAvailability()
        ContactPaymentsService.enableAllPaymentOptions()

        _sheets = StateObject(wrappedValue: sheetViewModel)
        _navigation = StateObject(wrappedValue: navigationViewModel)
        let feeEstimatesManager = FeeEstimatesManager()
        let pubkyProfile = PubkyProfileManager()
        _pubkyProfile = StateObject(wrappedValue: pubkyProfile)
        let walletVm = WalletViewModel(
            transferService: transferService,
            sheetViewModel: sheetViewModel,
            feeEstimatesManager: feeEstimatesManager,
            pubkyProfile: pubkyProfile,
            receiveSessionIsCurrent: sessionManager.receiveSessionIsCurrent
        )
        let appVm = AppViewModel(
            sheetViewModel: sheetViewModel,
            navigationViewModel: navigationViewModel,
            usdtBalance: { walletVm.usdtWallet.balance }
        )
        _app = StateObject(wrappedValue: appVm)
        _wallet = StateObject(wrappedValue: walletVm)
        _currency = StateObject(wrappedValue: CurrencyViewModel())
        _feeEstimatesManager = StateObject(wrappedValue: feeEstimatesManager)
        _activity = StateObject(wrappedValue: ActivityListViewModel(transferService: transferService))

        // Created ahead of `transfer` so the hardware-wallet transfer flow can reach the funding
        // (compose/sign/broadcast) and device-session (reconnect) capabilities.
        let trezorManager = TrezorManager()
        let jadeManager = JadeManager()
        let hwWalletManager = HwWalletManager(trezorSession: trezorManager, jadeSession: jadeManager)

        let transferVm = TransferViewModel(
            transferService: transferService,
            sheetViewModel: sheetViewModel,
            onBalanceRefresh: { await walletVm.updateBalanceState() }
        )
        transferVm.onSavingsFailure = { appVm.toast(type: .error, title: t("lightning__savings_spark_failed__toast"), description: $0) }
        _transfer = StateObject(wrappedValue: transferVm)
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

    private func configurePrivatePaykitContactResolvers() {
        CoreService.shared.activity.setPrivatePaykitContactResolvers(
            invoice: { paymentHash in
                await PrivatePaykitService.shared.contactPublicKeyForReceipt(paymentHash: paymentHash)
            },
            onchainAddresses: { @MainActor address, outputAddresses in
                guard (try? ProfileOperationAdmission.shared.checkReceiptAttribution()) != nil else { return nil }
                let identity = pubkyProfile.publicKey
                let reservations = PrivatePaykitAddressReservationStore.shared
                let revision = await reservations.attributionRevision
                let contacts = pubkyProfile.authState == .authenticated
                    ? paykitPaymentRequestManager.receivedPaymentContacts : PaykitReceivedPaymentContacts()
                guard let combined = try? await reservations.contactsForReceipt(
                          contacts,
                          outputAddresses: outputAddresses,
                          expectedRevision: revision
                      ),
                      identity == pubkyProfile.publicKey,
                      contacts == (pubkyProfile.authState == .authenticated
                          ? paykitPaymentRequestManager.receivedPaymentContacts : PaykitReceivedPaymentContacts())
                else { return nil }
                return combined.contact(receivingAddress: address, outputAddresses: outputAddresses)
            },
            receiptOperation: { operation in
                try await ProfileOperationAdmission.shared.withReceiptAttribution(operation)
            }
        )
    }

    private var areAllowancesEnabled: Bool {
        PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: showDevSettings, override: allowancesOverride)
    }

    var body: some View {
        appEventContent
    }

    /// The modifiers are split over three properties: in one chain they are too long for the compiler to type-check.
    private var contentWithTasks: some View {
        mainContent
            .appSheet(
                sheets, item: $sheets.forgotPinSheetItem,
                onDismiss: { sheets.hideDismissedSheet(reason: "Forgot PIN sheet dismissed") }
            ) {
                config in ForgotPinSheet(config: config)
            }
            .appSheet(
                sheets, item: $sheets.appUpdateSheetItem,
                onDismiss: {
                    sheets.hideDismissedSheet(reason: "App update sheet dismissed")
                    app.ignoreAppUpdate()
                }
            ) {
                config in AppUpdateSheet(config: config)
            }
            .task(id: pubkyProfile.removalRecovery.blocksWalletStartup, priority: .userInitiated, setupTask)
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
            .task(id: [scenePhase == .active, network.isConnected, wipeCoordinator.isGateUp]) { await pollIncomingPaykitPaymentRequests() }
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
            .task(id: wakeRegistrationInputs) { await WakeManager.shared.registerIfAllowed(wakeRegistrationInputs) }
            .task(id: foregroundContactSession) {
                shopContactImport?.task.cancel()
                shopContactImport = nil
                await refreshForegroundContacts()
            }
            .task(id: publicPaykitForegroundSession) {
                await refreshForegroundPublicPaykitEndpoints()
                await ensureContactPaymentsEnabled()
            }
            .onChange(of: pubkyProfile.isDeletingProfile) { _, isDeleting in
                guard !isDeleting, isPaykitSceneActive else { return }
                Task {
                    await refreshForegroundPublicPaykitEndpoints()
                    await refreshForegroundContacts()
                    await prepareSavedPaykitContacts()
                    await refreshIncomingPaykitPaymentRequests(onlyWhileActive: true)
                }
            }
            .task { await handlePendingPaykitSubscriptionNotification() }
    }

    private var contentWithHandlers: some View {
        contentWithTasks
            .onChange(of: currency.hasStaleData) { _, newValue in handleCurrencyStaleData(newValue) }
            .onChange(of: wallet.walletExists) { _, newValue in handleWalletExistsChange(newValue) }
            .onChange(of: wallet.nodeLifecycleState) { _, newValue in handleNodeLifecycleChange(newValue) }
            .onChange(of: scenePhase, initial: true) { _, newValue in handleScenePhaseChange(newValue) }
            .onChange(of: network.isConnected) { _, isConnected in handleNetworkChange(isConnected) }
            .onChange(of: onchain.current.state, initial: true) { tellUnavailableSavings() }
            .keepsScreenAwake(scenePhase == .active && onchain.current.keepsScreenAwake)
            .onChange(of: wipeCoordinator.gate) { previous, gate in handleWipeGateChange(from: previous, to: gate) }
            .onOpenURL { url in app.retainDeepLink(url, whileLocked: isLockedForDeepLinks) }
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
                    showPendingExpiryToast()
                    showPendingPaykitUpdateToast()
                    Task { await hwWalletManager.reconnectOnForeground() }
                    Task { await presentNextIncomingPaykitItem() }
                }
            }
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
    }

    private var configuredContent: some View {
        contentWithHandlers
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
            .environmentObject(pubkyProfile)
            .environmentObject(contactsManager)
            .environment(keyboardManager)
            .environment(trezorManager)
            .environment(trezorViewModel)
            .environment(jadeManager)
            .environment(hwWalletManager)
            .environment(wallet.usdtWallet)
            .environment(calculatorInputManager)
            .environment(paykitPaymentRequestManager)
            .environment(paykitAllowanceManager)
    }

    private var paykitEventContent: some View {
        configuredContent
            .onChange(of: pubkyProfile.authState, initial: true) { _, authState in
                receivedPaymentBackfillCache.invalidate()
                if authState == .authenticated, let pk = pubkyProfile.publicKey {
                    paykitPaymentRequestManager.activate(identity: pk)
                    startAutomaticPaykitSession()
                } else if authState == .idle {
                    activatedAutomaticPaykitIdentity = nil
                    contactsManager.reset()
                    paykitPaymentRequestManager.clear()
                    paykitAllowanceManager.deactivate()
                    hasPendingExpiryToast = false
                }
            }
            // A sign-in, or a session that was still changing or being deleted, has no automatic session yet when
            // authState turns authenticated; activate allowances and load contacts once it appears.
            .onReceive(PubkyProfileManager.sessionSettledPublisher) { startAutomaticPaykitSession() }
            .onChange(of: areAllowancesEnabled) { _, enabled in
                guard enabled else {
                    paykitAllowanceManager.pause(identity: activatedAutomaticPaykitIdentity)
                    return
                }
                guard let pk = activatedAutomaticPaykitIdentity else { return }
                do {
                    try pubkyProfile.scheduleAutomaticPaykitSession { session in
                        guard areAllowancesEnabled, PubkyPublicKeyFormat.matches(pk, session.publicKey) else { return }
                        await paykitAllowanceManager.activate(identity: pk)
                    }
                } catch {
                    Logger.debug("Allowance activation was not admitted: \(error)", context: "AppScene")
                }
            }
            .onChange(of: pubkyProfile.isDeletingProfile) { _, isDeleting in
                if !isDeleting {
                    startAutomaticPaykitSession()
                }
            }
            .onReceive(contactsManager.savedContactsChangedPublisher) { contacts in
                let publicKeys = contacts.map(\.publicKey)
                guard PaykitFeatureFlags.isUIEnabled,
                      wallet.walletExists == true,
                      pubkyProfile.authState == .authenticated, let pk = pubkyProfile.publicKey
                else { return }
                paykitPaymentRequestManager.updateSavedPublicKeys(publicKeys)
                Task {
                    await prepareSavedPaykitContacts(expectedIdentity: pk)
                    guard isPaykitSceneActive, pubkyProfile.authState == .authenticated,
                          PubkyPublicKeyFormat.matches(pk, pubkyProfile.publicKey)
                    else { return }
                    await refreshIncomingPaykitPaymentRequests(forceFresh: true, refreshPriority: .background, onlyWhileActive: true)
                }
            }
            .onReceive(PrivatePaykitService.contactLinkCompletedPublisher.receive(on: DispatchQueue.main)) { completion in
                guard isPaykitSceneActive, pubkyProfile.automaticPaykitSession != nil,
                      PubkyPublicKeyFormat.matches(completion.identity, pubkyProfile.publicKey),
                      contactsManager.contacts.contains(where: { PubkyPublicKeyFormat.matches($0.publicKey, completion.publicKey) })
                else { return }
                paykitPaymentRequestManager.startEligibleTargetRefresh(publicKey: completion.publicKey)
            }
            .onReceive(PaykitPaymentProofService.proofStateChangedPublisher
                .merge(with: PaykitUsdtPaymentService.paymentProtectionChangedPublisher)
                .receive(on: DispatchQueue.main))
            {
                paykitProofRefresh.invalidate(session: pubkyProfile.currentSession)
            }
            .onChange(of: pubkyProfile.currentSession) { _, session in
                paykitProofRefresh.discard(unlessSession: session)
            }
            .task(id: pendingPaykitProofRefresh) {
                guard let request = pendingPaykitProofRefresh else { return }
                do {
                    try await PaykitPaymentActivity.shared.waitUntilIdle(includingReviews: true)
                } catch { return }
                guard !Task.isCancelled, request == pendingPaykitProofRefresh else { return }
                let refreshed = await refreshIncomingPaykitPaymentRequests(
                    mode: .stored, forceFresh: true, refreshPriority: .background, automatic: false
                )
                guard !Task.isCancelled, refreshed else { return }
                paykitProofRefresh.complete(request)
            }
            .onReceive(PaykitAllowanceExecutor.eventPublisher.receive(on: DispatchQueue.main)) { event in
                handlePaykitAllowanceEvent(event)
            }
            .onReceive(PaykitPaymentProofService.onchainPaymentResolutionPublisher) { resolution in
                Task { @MainActor in
                    await app.withPaykitOnchainPaymentResolution(resolution) {
                        app.retainPaykitOnchainPaymentResolution(resolution, identity: pubkyProfile.publicKey)
                        await associateResolvedPaykitOnchainPayment(resolution)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .paykitSubscriptionPaymentDue)) { _ in
                Task { await handlePendingPaykitSubscriptionNotification() }
            }
    }

    private var appEventContent: some View {
        paykitEventContent
            .onChange(of: wallet.usdtWallet.hasFundsOrPendingTransfers, initial: true) { _, hasFundsOrPendingTransfers in
                settings.protectUsdtFunds(hasFundsOrPendingTransfers)
            }
            .onChange(of: settings.usdtPreference) { _, _ in
                PublicPaykitService.setCleanupPending(true)
                Task {
                    await retryPendingPaykitEndpointRemoval()
                    let keys = contactsManager.contacts.map(\.publicKey)
                    await PrivatePaykitService.shared.refreshSavedContactEndpoints(for: keys, savedPublicKeys: keys, wallet: wallet)
                }
            }
            .onChange(of: sheets.activeSheetConfiguration?.id) { _, activeSheetId in
                guard activeSheetId == nil, !sheets.isReplacingSheet else { return }
                scheduleNextIncomingPaykitItemPresentation()
            }
            .onChange(of: isIncomingPaymentRequestPreparationInvalid) { _, invalid in
                guard invalid, let preparation = incomingPaymentRequestPreparation else { return }
                endIncomingPaymentRequestPreparation(preparation)
            }
            .onChange(of: app.showDrawer) { _, isShowing in
                if !isShowing {
                    Task { await presentNextIncomingPaykitItem() }
                }
            }
            .onChange(of: paykitAllowanceManager.isUpdating) { _, isUpdating in
                // A request held back while allowances were updating is presented as soon as they settle.
                if !isUpdating {
                    Task { await presentNextIncomingPaykitItem() }
                }
            }
            .onChange(of: incomingPaykitPaymentRequestPresentationState) { previous, current in
                handleIncomingPaykitPaymentRequestPresentationStateChange(from: previous, to: current)
            }
            .onChange(of: paykitPaymentRequestManager.silentExpirationTrigger) {
                queueSilentExpiryToast()
            }
            .onChange(of: scenePhase) {
                showPendingExpiryToast()
                showPendingPaykitUpdateToast()
            }
            .onChange(of: navigation.currentRoute) { oldRoute, newRoute in
                guard shouldDiscardPendingImport(currentRoute: oldRoute, destination: newRoute) else {
                    return
                }

                contactsManager.clearPendingImport()
            }
            .onChange(of: pubkyProfile.sessionRestorationFailed) { _, failed in
                if failed {
                    pubkyProfile.sessionRestorationFailed = false
                    app.toast(type: .error, title: t("profile__session_expired_title"), description: t("profile__session_expired_description"))
                }
            }
            .onChange(of: pubkyProfile.sessionRestorationNeedsUpdate) { showPendingPaykitUpdateToast() }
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
                }

                if let url = DeepLinkRouter.shared.consume() {
                    app.retainDeepLink(url, whileLocked: isLockedForDeepLinks)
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
            app.retainDeepLink(retainedURL, whileLocked: isLockedForDeepLinks)
            return
        }
        if let receivedURL = notification.object as? URL {
            app.retainDeepLink(receivedURL, whileLocked: isLockedForDeepLinks)
        }
    }

    private var isLockedForDeepLinks: Bool {
        pubkyProfile.removalRecovery.blocksWalletStartup || (settings.pinEnabled && !isPinVerified)
    }

    private var mainContent: some View {
        ZStack {
            switch AppRootContent.resolve(
                isWipeGateUp: wipeCoordinator.isGateUp,
                isTrezorEmulatorTesting: Env.isTrezorEmulatorTesting,
                isShowingMigrationLoading: migrations.isShowingMigrationLoading,
                isRecoveryShown: showRecoveryScreen,
                hasCriticalUpdate: hasCriticalUpdate,
                isProfileRecoveryBlocking: pubkyProfile.removalRecovery.blocksWalletStartup
            ) {
            case .wipeGate:
                WipeGateView(coordinator: wipeCoordinator)
            case .trezorEmulatorTest:
                trezorEmulatorTestContent
            case .profileRecovery:
                NavigationStack { ProfileRemovalRecoveryView() }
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
            if !Env.isTrezorEmulatorTesting, !wipeCoordinator.isGateUp, !pubkyProfile.removalRecovery.blocksWalletStartup, !removeSplash,
               !session.skipSplashOnce
            {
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
        .keepsScreenAwake()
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
        if let connectionEditor, connectionRecovery.isCurrent(connectionEditor) {
            WalletConnectionRecoveryView(
                editor: connectionEditor,
                onBack: { self.connectionEditor = nil },
                onRetry: retryWalletStart,
                recovery: connectionRecovery
            )
        } else if walletIsInitializing == true {
            // New wallet is being created or restored
            initializingContent
        } else if wallet.isRestoringWallet {
            // Wallet exists and has been restored from backup. isRestoringWallet is set to false inside below component
            WalletRestoreSuccess()
        } else {
            if !isPinVerified && settings.pinEnabled {
                AuthCheck(
                    onCancel: nil,
                    onPinVerified: {
                        isPinVerified = true
                    }
                )
            } else {
                MainNavView()
            }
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
        guard !pubkyProfile.removalRecovery.blocksWalletStartup else { return }

        // Don't start wallet if we're in recovery mode
        guard !showRecoveryScreen else { return }

        guard !WalletLaunchPolicy.defersStart(applicationState: UIApplication.shared.applicationState) else {
            Logger.info("Launched in the background, starting the wallet once the app is active", context: "AppScene")
            deferredWalletStart = .launch
            return
        }

        wallet.addOnEvent(id: "toasts-and-sheets") { [weak app] event in
            app?.handleNodeEvent(event)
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
            }

            await startWallet()
            await initializePubkyTask.value
        }
    }

    private func startWallet(completingBackupRestore: Bool = false, playsErrorHaptic: Bool = true) async {
        guard !pubkyProfile.removalRecovery.blocksWalletStartup else { return }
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
        guard !pubkyProfile.removalRecovery.blocksWalletStartup else { return }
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

        // Savings wait neither for the network nor for the node
        Task { await OnchainWalletStarter.shared.ensureOpen() }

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
            await Self.finishStart(
                syncPayments: { try await activity.syncLdkNodePayments() },
                // After wallet create/restore, to prevent epoch dates in backup status
                scheduleFullBackup: { await BackupService.shared.scheduleFullBackup() }
            )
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

    /// Activities that cannot be read from the node are no reason to go without a full backup.
    static func finishStart(syncPayments: () async throws -> Void, scheduleFullBackup: () async -> Void) async {
        do {
            try await syncPayments()
        } catch {
            Logger.warn("Failed to sync payments after the start: \(error)", context: "AppScene")
        }
        await scheduleFullBackup()
    }

    @Sendable
    private func setupTask() async {
        configurePrivatePaykitContactResolvers()
        AppReset.register(app: app, wallet: wallet, session: session, hardwareWallets: hwWalletManager)
        connectOnchainWallet()

        // Ahead of the orphaned keychain check, migration and wallet state: a pending wipe resumes here, even after a
        // reinstall, and a lockout state that cannot be read holds the launch.
        guard await wipeCoordinator.prepareForLaunch() else { return }
        pubkyProfile.refreshRemovalRecovery()
        guard !pubkyProfile.removalRecovery.blocksWalletStartup, checkOrphanedKeychain() else { return }
        await continueLaunch()
    }

    /// The view models of this session do what bitkit-core's wallet asks for. A wipe or a reset makes new ones.
    private func connectOnchainWallet() {
        let wiring = OnchainWalletWiring.shared
        wiring.connect(wallet.onchainRouterActions { [weak app] in await app?.showWalletNotice($0) })
        wallet.sendGeneration = { [weak app] in app?.sendStateGeneration }
        app.savingsAtLeast = { [weak wallet] in await wallet?.savings(atLeast: $0) ?? 0 }
        wiring.starter.setOnline(network.isConnected)
        if !showRecoveryScreen {
            wiring.starter.start()
        }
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
                currencyViewModel: currency,
                paykitPaymentRequestManager: paykitPaymentRequestManager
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
            try await migrations.migrateFromReactNative { mnemonic, passphrase in
                try await StartupHandler.restoreWallet(mnemonic: mnemonic, bip39Passphrase: passphrase, isImport: true)
            }
        } catch WalletSeedError.refused {
            // A wipe is asked for: nothing was imported, and the next launch looks again
            Logger.warn("RN migration refused", context: "AppScene")
            await MainActor.run { migrations.isShowingMigrationLoading = false }
        } catch {
            Logger.error("RN migration failed: \(error)", context: "AppScene")
            migrations.markMigrationChecked()
            await MainActor.run { migrations.isShowingMigrationLoading = false }
            app.toast(
                type: .error,
                title: "Migration Failed",
                description: Self.migrationFailureText(error)
            )
        }
    }

    private func tellUnavailableSavings() {
        guard let text = onchain.takeUnavailableNotice() else { return }
        app.toast(type: .warning, title: t("wallet__savings__title"), description: text)
    }

    static func migrationFailureText(_ error: Error) -> String {
        if case RNMigrationError.passphraseUnreadable = error {
            return t("migration__passphrase_unreadable")
        }
        return "Please restore your wallet manually using your recovery phrase"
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
        guard !isWalletBackupRestoreRunning, !wipeCoordinator.isGateUp, !pubkyProfile.removalRecovery.blocksWalletStartup else { return }
        isWalletBackupRestoreRunning = true
        walletIsInitializing = true
        didWalletBackupRestoreFail = false
        didCompleteWalletBackupRestore = false
        didRestorePubkySwaps = false
        restoreFailureMessage = nil
        defer { isWalletBackupRestoreRunning = false }

        var operationError: Error?
        do {
            let didRestore = try await ProfileOperationAdmission.shared.withWalletRestore {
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
                await OnchainWalletStarter.shared.afterBackupRestored()
                await PrivatePaykitAddressReservationStore.shared.reconcileReservedIndexesWithLdk()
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

    /// Finishes swap routes a restored wallet left in flight. A swap rebuilt from its provider's listing is claimed to
    /// Savings, since the contact's address did not survive the restore, so the user learns the payment came back; a
    /// swap still on record keeps its destination and is finished silently.
    private func restorePubkySwaps() {
        guard PubkySwapsRouteService.isEnabled, !didRestorePubkySwaps, !isRestoringPubkySwaps else { return }
        isRestoringPubkySwaps = true
        Task {
            defer { isRestoringPubkySwaps = false }
            // Contacts load in the Paykit session's own task, and a saved provider among them recovers its swaps.
            await contactsManager.waitUntilLoaded(timeout: .seconds(15))
            let contacts = contactsManager.contacts.map(\.publicKey)
            let swaps: (restored: [String], known: [String])
            do {
                swaps = try await PubkySwapsRouteService.restoreSwaps(contacts: contacts)
            } catch {
                Logger.warn("Failed to restore Pubky Swaps routes: \(error)", context: "AppScene")
                return
            }
            didRestorePubkySwaps = true
            Logger.info("Restored \(swaps.restored.count) Pubky Swaps routes, \(swaps.known.count) known", context: "AppScene")
            // A known swap keeps the destination it was committed with, such as the contact, so it is driven silently.
            for swapId in swaps.known {
                Task { _ = try? await PubkySwapsRouteService.awaitClaim(swapId: swapId) }
            }
            for swapId in swaps.restored {
                Task {
                    guard await (try? PubkySwapsRouteService.awaitClaim(swapId: swapId)) != nil else { return }
                    app.toast(type: .info, title: t("wallet__swap_route_restored_title"), description: t("wallet__swap_route_restored_text"))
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
        if pubkyProfile.removalRecovery.blocksWalletStartup || ProfileOperationAdmission.shared.isWalletWiping {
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
                    try await ProfileOperationAdmission.shared.withWalletRestore($0)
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
            Task {
                if !PaykitFeatureFlags.isUIEnabled {
                    await retryPendingPaykitEndpointRemoval()
                }
                guard PaykitFeatureFlags.isUIEnabled else { return }
                await paykitAllowanceManager.recoverOpenAttempts()
                guard isPaykitSceneActive else { return }
                await refreshPrivateOnlyPaykitApp()
                await PrivatePaykitAddressReservationStore.shared.reconcileReservedIndexesWithLdk()
                await prepareSavedPaykitContacts()
                await refreshIncomingPaykitPaymentRequests(onlyWhileActive: true)
            }
        } else {
            BackupService.shared.requestStopObservingBackups()
        }
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        isPaykitSceneActive = newPhase == .active
        if newPhase != .inactive {
            isContactRefreshForeground = newPhase == .active
        }
        Logger.info("Scene phase changed: \(newPhase)", context: "AppScene")
        BackupService.shared.setAppActive(newPhase == .active)
        if newPhase != .inactive {
            OnchainWalletStarter.shared.setInFront(newPhase == .active)
        }

        let returnedFromBackground = foregroundReturnTracker.scenePhaseChanged(to: newPhase)

        if newPhase != .inactive {
            let previous = paykitLifecycleTask
            paykitLifecycleTask = Task {
                await previous?.value
                await PrivatePaykitService.shared.setBackgroundWorkPaused(newPhase == .background)
            }
        }

        if newPhase == .active {
            WakeManager.shared.sceneBecameActive()
        } else if newPhase == .background {
            WakeManager.shared.sceneEnteredBackground()
        }

        if newPhase == .background {
            // A failed start is never retried in the background; the return to the foreground retries it.
            failedStartRetry.appEnteredBackground()
            if settings.pinEnabled {
                // If PIN is enabled, lock the app when the app goes to the background
                incomingPaymentRequestPreparation?.suspendForAppLock(sheets: sheets)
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
                let foregroundSync = Task {
                    if pubkyProfile.isInitialized {
                        await pubkyProfile.checkAdoptedSource()
                    }
                    async let sessionRecovery: Void = network.isConnected ? pubkyProfile.restoreSessionIfNeeded() : ()
                    await clearDeliveredNotifications()
                    await LightningService.shared.reconnectPeers()
                    try? await wallet.sync()
                    await wallet.waitForPaykitPostSync()
                    await sessionRecovery
                    await retryPendingPaykitEndpointRemoval()
                }
                foregroundWalletSync = foregroundSync
                Task {
                    await foregroundSync.value
                    guard isPaykitSceneActive else { return }
                    if PaykitFeatureFlags.isUIEnabled {
                        await refreshPrivateOnlyPaykitApp()
                        await prepareSavedPaykitContacts()
                        await refreshIncomingPaykitPaymentRequests(onlyWhileActive: true)
                    }
                }
            }
        }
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

    private var foregroundContactSession: PubkyProfileManager.SignedInSession? {
        guard isContactRefreshForeground, network.isConnected, PaykitFeatureFlags.isUIEnabled,
              wallet.walletExists == true, pubkyProfile.authState == .authenticated
        else { return nil }
        return pubkyProfile.currentSession
    }

    private var pendingPaykitProofRefresh: PaykitPaymentProofRefreshState.Request? {
        paykitProofRefresh.request(session: pubkyProfile.currentSession, isActive: scenePhase == .active)
    }

    private var publicPaykitForegroundSession: PubkyProfileManager.SignedInSession? {
        guard isPaykitSceneActive, wallet.walletExists == true, wallet.nodeLifecycleState == .running,
              pubkyProfile.authState == .authenticated
        else { return nil }
        return pubkyProfile.currentSession
    }

    private func refreshForegroundContacts() async {
        guard let session = foregroundContactSession, pubkyProfile.automaticPaykitSession == session else { return }
        startShopContactImport()
        do {
            try await contactsManager.refreshContacts(for: session.publicKey)
        } catch is CancellationError {
            return
        } catch {
            Logger.warn("Failed to refresh shared contacts: \(error)", context: "AppScene")
        }
    }

    private func refreshForegroundPublicPaykitEndpoints() async {
        guard let session = publicPaykitForegroundSession, pubkyProfile.automaticPaykitSession == session else { return }
        await foregroundWalletSync?.value
        guard !Task.isCancelled, pubkyProfile.automaticPaykitSession == session else { return }
        await wallet.refreshPublicPaykitEndpointsOnForeground {
            !Task.isCancelled && isPaykitSceneActive && pubkyProfile.automaticPaykitSession == session
        }
    }

    /// Contact payments have no setting, so each foreground turns on whichever sharing mode is off.
    private func ensureContactPaymentsEnabled() async {
        guard PaykitFeatureFlags.isUIEnabled, !wipeCoordinator.isGateUp,
              let session = publicPaykitForegroundSession, pubkyProfile.automaticPaykitSession == session
        else { return }
        await ContactPaymentsService.ensureEnabled(
            pubkyProfile: pubkyProfile,
            contactsManager: contactsManager,
            operations: .live(wallet: wallet)
        )
    }

    private func refreshPrivateOnlyPaykitApp() async {
        let publicSharingEnabled = UserDefaults.standard.bool(forKey: PublicPaykitService.publishingEnabledKey)
        let privateSharingEnabled = UserDefaults.standard.bool(forKey: PrivatePaykitService.publishingEnabledKey)
        guard privateSharingEnabled, !publicSharingEnabled,
              let session = pubkyProfile.automaticPaykitSession, await PubkyService.currentPublicKey() != nil,
              pubkyProfile.automaticPaykitSession == session else { return }

        do {
            try await PublicPaykitService.syncPaykitApp()
        } catch {
            Logger.warn("Failed to refresh private Paykit app registration: \(error)", context: "AppScene")
        }
    }

    private func prepareSavedPaykitContacts(expectedIdentity: String? = nil) async {
        guard let session = pubkyProfile.automaticPaykitSession,
              expectedIdentity == nil || PubkyPublicKeyFormat.matches(expectedIdentity, session.publicKey)
        else { return }
        let snapshot = contactsManager.savedContactsSnapshot()
        await PrivatePaykitService.shared.prepareSavedContacts(
            snapshot.publicKeys, wallet: wallet, isSessionCurrent: {
                pubkyProfile.automaticPaykitSession == session && snapshot.isCurrent()
            }
        )
    }

    @discardableResult
    private func refreshIncomingPaykitPaymentRequests(
        presentItems: Bool = true,
        mode: PaykitPaymentRequestRefreshMode = .full,
        forceFresh: Bool = false,
        messagePriority: PaykitSdkOperationLock.Priority = .background,
        refreshPriority: PaykitSdkOperationLock.Priority? = nil,
        onlyWhileActive: Bool = false,
        automatic: Bool = true
    ) async -> Bool {
        guard PaykitFeatureFlags.isUIEnabled,
              wallet.walletExists == true,
              !wipeCoordinator.isGateUp,
              pubkyProfile.authState == .authenticated
        else {
            paykitPaymentRequestManager.clearEligibleTargets()
            return false
        }

        guard let session = pubkyProfile.currentSession else { return false }
        let canRefresh = {
            !Task.isCancelled && (!onlyWhileActive || isPaykitSceneActive) &&
                (automatic ? pubkyProfile.automaticPaykitSession : pubkyProfile.currentSession) == session
        }
        guard canRefresh() else { return false }
        if automatic, mode == .full {
            do {
                try await PaykitPaymentActivity.shared.waitUntilIdle()
            } catch { return false }
            guard canRefresh(), PaykitFeatureFlags.isUIEnabled, wallet.walletExists == true else { return false }
        }
        paykitPaymentRequestManager.updateSavedPublicKeys(contactsManager.contacts.map(\.publicKey))
        if mode == .full {
            await PaykitPaymentProofService.shared.reconcile()
            await PaykitUsdtPaymentService.shared.reconcile(wallet: wallet.usdtWallet)
        }
        guard canRefresh() else { return false }
        let identity = session.publicKey
        let refreshed = await paykitPaymentRequestManager.refresh(
            mode: mode, forceFresh: forceFresh, messagePriority: messagePriority,
            refreshPriority: refreshPriority, canRefresh: canRefresh
        )
        guard refreshed else { return false }
        if mode == .full {
            await PaykitReceiptService.shared.reconcile()
        }
        // Deleting the profile withdraws the payment lists an automatic payment would consume.
        if canRefresh(), pubkyProfile.automaticPaykitSession == session, !pubkyProfile.isDeletingProfile {
            await paykitAllowanceManager.refresh()
            let isAutomaticSession = { pubkyProfile.automaticPaykitSession == session && !pubkyProfile.isDeletingProfile }
            let acceptedOffers = await paykitAllowanceManager.acceptOffersFromAllowers(
                canContinue: { canRefresh() && isAutomaticSession() },
                canAnnounce: isAutomaticSession
            )
            announceAcceptedAllowanceOffers(acceptedOffers)
            // A request whose manual sheet is already open stays with the user.
            let manualRequestId = incomingPaymentRequestPreparation.flatMap { $0.ownsSheet(sheets) ? $0.request?.id : nil }
            let handledAutomatically = await paykitAllowanceManager.processIncomingRequests(
                paykitPaymentRequestManager.pendingRequests.filter { $0.id != manualRequestId }
            )
            let adoptedAcceptances = paykitPaymentRequestManager.reloadAcceptedRequestIds()
            if handledAutomatically || adoptedAcceptances, canRefresh() {
                await paykitPaymentRequestManager.refresh(mode: .stored, canRefresh: canRefresh)
            }
        }
        guard pubkyProfile.authState == .authenticated,
              PubkyPublicKeyFormat.matches(identity, pubkyProfile.publicKey)
        else { return false }
        let contacts = paykitPaymentRequestManager.receivedPaymentContacts
        do {
            try await CoreService.shared.activity.backfillReceivedPaykitContacts(
                contacts, identity: identity, cache: receivedPaymentBackfillCache
            ) { @MainActor in
                pubkyProfile.authState == .authenticated &&
                    PubkyPublicKeyFormat.matches(identity, pubkyProfile.publicKey) &&
                    contacts == paykitPaymentRequestManager.receivedPaymentContacts
            }
        } catch {
            Logger.warn("Failed to attribute received Paykit payments: \(error)", context: "AppScene")
        }
        if presentItems, canRefresh(), pubkyProfile.automaticPaykitSession == session {
            await presentNextIncomingPaykitItem()
        }
        if mode == .full, canRefresh(), contactsManager.hasLoaded {
            await paykitPaymentRequestManager.refreshEligibleTargets(savedPublicKeys: contactsManager.contacts.map(\.publicKey))
        }
        return refreshed
    }

    private func associateResolvedPaykitOnchainPayment(_ resolution: PaykitOnchainPaymentResolution) async {
        await Self.associateResolvedPaykitOnchainPayment(resolution, activeIdentity: pubkyProfile.publicKey, activity: activity)
        await PaykitPaymentProofService.shared.consumeOnchainPaymentResolution(resolution, activeIdentity: pubkyProfile.publicKey)
    }

    static func associateResolvedPaykitOnchainPayment(
        _ resolution: PaykitOnchainPaymentResolution,
        activeIdentity: String?,
        activity: ActivityListViewModel
    ) async {
        // Hardware proof reconciliation already saved contact/tags in the original wallet before publishing.
        // Replaying the default-wallet association would overwrite unrelated Savings rows and later edits.
        guard resolution.walletId == WalletScope.default else { return }
        if let identity = activeIdentity,
           PubkyPublicKeyFormat.matches(resolution.identity, identity)
        {
            do {
                _ = try await tryNTimes(
                    toTry: {
                        if resolution.walletId == WalletScope.default {
                            try? await activity.syncLdkNodePayments()
                        }
                        return try await activity.findActivity(byPaymentId: resolution.transactionId, walletId: resolution.walletId)
                    },
                    times: 12,
                    interval: 2
                )
                try await activity.setContact(
                    resolution.requestId.counterparty,
                    forPaymentId: resolution.transactionId,
                    walletId: resolution.walletId,
                    syncLdkPayments: false
                )
            } catch {
                Logger.warn(
                    "Failed to associate resolved Paykit payment \(resolution.transactionId) with its contact: \(error)",
                    context: "AppScene"
                )
            }
        }
    }

    private func pollIncomingPaykitPaymentRequests() async {
        guard scenePhase == .active, network.isConnected, !wipeCoordinator.isGateUp else { return }

        if let session = pubkyProfile.automaticPaykitSession {
            await PubkyService.republishIdentityIfNeeded(publicKey: session.publicKey)
        }
        await refreshIncomingPaykitPaymentRequests(messagePriority: .background, onlyWhileActive: true)
        var schedule = PaykitPaymentRequestPollingSchedule()
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: schedule.nextDelay)
            } catch {
                return
            }
            guard !isWalletBackupRestoreRunning,
                  !BackupService.shared.hasPendingWalletRestore(),
                  !wipeCoordinator.isGateUp,
                  let session = pubkyProfile.automaticPaykitSession
            else { continue }
            let mode: PaykitPaymentRequestRefreshMode
            switch schedule.takeRound(isConnected: network.isConnected) {
            case .skip:
                continue
            case .refreshInbox:
                mode = .inbox
            case .refreshInboxAndMaintenance:
                mode = .full
            }
            startShopContactImport()
            if mode == .full {
                await PubkyService.republishIdentityIfNeeded(publicKey: pubkyProfile.publicKey)
                await retryPendingPaykitEndpointRemoval()
            }
            await refreshIncomingPaykitPaymentRequests(mode: mode, messagePriority: .background, onlyWhileActive: true)
            guard mode == .full,
                  !Task.isCancelled,
                  scenePhase == .active,
                  network.isConnected,
                  PaykitFeatureFlags.isUIEnabled,
                  session == pubkyProfile.automaticPaykitSession,
                  !app.showDrawer,
                  sheets.activeSheetConfiguration == nil,
                  !sheets.isReplacingSheet,
                  app.contactPaymentContext == nil
            else { continue }
            await PrivatePaykitService.shared.refreshKnownSavedContactEndpoints(
                wallet: wallet,
                reason: "payment request polling"
            )
        }
    }

    private func startShopContactImport() {
        guard shopContactImport == nil, let session = foregroundContactSession,
              pubkyProfile.automaticPaykitSession == session
        else { return }
        let id = UUID()
        let task = Task {
            defer {
                if shopContactImport?.id == id {
                    shopContactImport = nil
                }
            }
            do {
                try await contactsManager.importShopContacts(for: session.publicKey) {
                    foregroundContactSession == session && pubkyProfile.automaticPaykitSession == session
                }
            } catch is CancellationError {
                return
            } catch {
                Logger.warn("Failed to import Shop contacts: \(error)", context: "AppScene")
            }
        }
        shopContactImport = (id, task)
    }

    private func presentNextIncomingPaykitPaymentRequest() async {
        guard scenePhase == .active,
              isPinVerified || !settings.pinEnabled,
              PaykitFeatureFlags.isUIEnabled,
              pubkyProfile.automaticPaykitSession != nil,
              !app.showDrawer,
              sheets.activeSheetConfiguration == nil || canRetryIncomingPaymentRequestPreparation,
              !sheets.isReplacingSheet,
              app.contactPaymentContext == nil
        else { return }

        var shouldPresentNextRequest = true
        let attemptedPresentation = await paykitPaymentRequestManager.presentRequests { requests in
            guard sheets.activeSheetConfiguration == nil || canRetryIncomingPaymentRequestPreparation,
                  !sheets.isReplacingSheet, app.contactPaymentContext == nil
            else { return }
            for request in requests {
                guard paykitPaymentRequestManager.isCurrentPresentation(request) else { return }
                // A request this wallet already paid never opens, and holds back no other request.
                if paykitAllowanceManager.hasSentPayment(request) {
                    if paykitPaymentRequestManager.requestedPresentationId == request.id {
                        // An automatic payment the node may still fail reads as in progress; any other payment is "already paid".
                        let title = paykitAllowanceManager.isPayingAutomatically(request)
                            ? "subscriptions__allowance_payment_in_progress" : "subscriptions__allowance_request_already_paid"
                        app.toast(type: .info, title: t(title))
                        paykitPaymentRequestManager.releaseRequestedPresentation(request)
                    }
                    continue
                }
                if await paykitAllowanceManager.isAutomaticallyHandling(request) {
                    // The next refresh presents it if the allowance flow hands it back; presenting again now would spin on it.
                    if paykitPaymentRequestManager.requestedPresentationId == request.id {
                        app.toast(type: .info, title: t("subscriptions__allowance_payment_in_progress"))
                        paykitPaymentRequestManager.releaseRequestedPresentation(request)
                    }
                    shouldPresentNextRequest = false
                    continue
                }
                // A refresh or pass still running may hand this request to the allowance flow; a later round presents it.
                if paykitAllowanceManager.isUpdating, paykitAllowanceManager.mayCover(request) {
                    shouldPresentNextRequest = false
                    continue
                }
                let preparation: IncomingPaykitPaymentRequestPreparation
                if let current = incomingPaymentRequestPreparation, current.ownsSheet(sheets) {
                    guard current.request?.id == request.id else { continue }
                    preparation = current
                } else {
                    preparation = IncomingPaykitPaymentRequestPreparation(request: request, session: pubkyProfile.currentSession)
                    incomingPaymentRequestPreparation = preparation
                    sheets.showSheet(.send, data: SendConfig(
                        view: .confirm,
                        hardwareWalletId: paykitPaymentRequestManager.retainedHardwareRetries[request.id]?.onchainWalletId,
                        preparation: preparation,
                        onDismiss: {
                            if preparation.resolvedRoute == nil, scenePhase == .active,
                               preparation.matchesSession(pubkyProfile.currentSession), let request = preparation.request
                            {
                                paykitPaymentRequestManager.dismissPreparingRequest(request)
                            }
                            preparation.dismiss(app: app, wallet: wallet, speed: settings.defaultTransactionSpeed)
                        }
                    ))
                }
                defer {
                    if preparation.resolvedRoute == nil {
                        if !Task.isCancelled, preparation.ownsSheet(sheets),
                           preparation.matchesSession(pubkyProfile.currentSession),
                           paykitPaymentRequestManager.isWaitingForPresentationRetry(request)
                        {
                            if let context = preparation.paymentContext, app.ownsContactPaymentContext(context) {
                                app.resetSendState()
                                wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                            }
                            preparation.paymentContext = nil
                        } else {
                            endIncomingPaymentRequestPreparation(preparation)
                        }
                    }
                }
                do {
                    let started = ProcessInfo.processInfo.systemUptime
                    let result = try await preparation.whilePreparing {
                        try await PrivatePaykitService.shared.beginPaymentRequest(request)
                    }
                    let resolvedAfter = ProcessInfo.processInfo.systemUptime - started
                    guard isCurrentIncomingPaymentRequestPreparation(preparation), app.contactPaymentContext == nil
                    else { return }
                    if case .privateLinkPending = result {
                        if let feedback = IncomingPaykitPaymentRequestPresentationDispatcher.finishPendingPrivateLink(
                            for: request,
                            with: paykitPaymentRequestManager
                        ) {
                            presentIncomingPaykitPaymentRequestFeedback(feedback, for: request)
                        }
                        return
                    }
                    guard case let .opened(paymentTarget, privatePaymentContext, endpoints) = result else {
                        let isWaitingForUpdatedList = if case .waitingForUpdatedPaymentList = result {
                            true
                        } else {
                            false
                        }
                        if !isWaitingForUpdatedList,
                           let feedback = IncomingPaykitPaymentRequestPresentationDispatcher.finishRequestedPresentationAfterResolutionFailure(
                               for: request,
                               with: paykitPaymentRequestManager
                           )
                        {
                            presentIncomingPaykitPaymentRequestFeedback(feedback, for: request)
                            return
                        }
                        deferIncomingPaykitPaymentRequestPresentation(
                            request,
                            reason: result.incomingPaymentRequestFailureReason ?? .resolutionFailed
                        )
                        return
                    }

                    let contactPaymentContext = ContactPaymentContext(
                        publicKey: request.counterparty,
                        privatePaymentContext: privatePaymentContext,
                        incomingPaymentRequest: request,
                        endpoints: endpoints
                    )
                    guard app.claimContactPaymentContext(contactPaymentContext) else { return }
                    preparation.paymentContext = contactPaymentContext

                    do {
                        try await preparation.whilePreparing {
                            if let proof = paykitPaymentRequestManager.retainedHardwareRetries[request.id] {
                                try app.handleRetainedHardwarePayment(proof, context: contactPaymentContext)
                            } else {
                                try await app.handleScannedData(
                                    paymentTarget,
                                    claimedContactPaymentContext: contactPaymentContext,
                                    alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats
                                )
                            }
                        }
                        guard isCurrentIncomingPaymentRequestPreparation(preparation),
                              app.ownsContactPaymentContext(contactPaymentContext)
                        else {
                            if app.ownsContactPaymentContext(contactPaymentContext) {
                                app.resetSendState()
                                wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                            }
                            return
                        }
                        let setupTime = ProcessInfo.processInfo.systemUptime - started - resolvedAfter
                        Logger.debug("Paykit request preparation: resolveMs=\(Int(resolvedAfter * 1000)) setupMs=\(Int(setupTime * 1000))")
                        guard PaymentNavigationHelper.appropriateSendRoute(app: app, currency: currency, settings: settings) != nil else {
                            if app.didRejectScannedPayment {
                                PaykitPaymentRequestPresentationCoordinator.handleUnavailablePaymentRoute(
                                    request,
                                    app: app,
                                    manager: paykitPaymentRequestManager,
                                    resetWalletSendState: {
                                        wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                                    }
                                )
                            } else {
                                app.resetSendState()
                                wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                                deferIncomingPaykitPaymentRequestPresentation(request, reason: .paymentTargetNotRoutable)
                            }
                            shouldPresentNextRequest = false
                            return
                        }

                        guard isCurrentIncomingPaymentRequestPreparation(preparation) else {
                            app.resetSendState()
                            wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                            return
                        }
                    } catch ScanHandlingError.pubkyAuthRequest {
                        guard isCurrentIncomingPaymentRequestPreparation(preparation) else { return }
                        _ = paykitPaymentRequestManager.markPresentedIfPending(request)
                        return
                    } catch is CancellationError {
                        if app.ownsContactPaymentContext(contactPaymentContext) {
                            app.resetSendState()
                            wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                        }
                        return
                    } catch {
                        guard app.ownsContactPaymentContext(contactPaymentContext) else { return }
                        guard isCurrentIncomingPaymentRequestPreparation(preparation) else {
                            app.resetSendState()
                            wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                            return
                        }
                        app.resetSendState()
                        wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                        if PaykitPaymentRequestPresentationCoordinator.handleAmountMismatch(
                            error,
                            request: request,
                            manager: paykitPaymentRequestManager,
                            showError: { app.toast($0) }
                        ) {
                            shouldPresentNextRequest = false
                            return
                        }
                        deferIncomingPaykitPaymentRequestPresentation(request, reason: .invalidPaymentTarget)
                        return
                    }

                    guard PaykitPaymentRequestPresentationCoordinator.canPresentPreparedRequest(
                        isSceneActive: scenePhase == .active,
                        isUnlocked: isPinVerified || !settings.pinEnabled,
                        context: contactPaymentContext,
                        app: app,
                        resetWalletSendState: {
                            wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                        }
                    ) else { return }
                    guard let route = PaymentNavigationHelper.contactPaymentRoute(
                        app: app,
                        currency: currency,
                        settings: settings
                    ), paykitPaymentRequestManager.isCurrentPresentation(request)
                    else {
                        app.resetSendState()
                        wallet.resetSendState(speed: settings.defaultTransactionSpeed)
                        deferIncomingPaykitPaymentRequestPresentation(request, reason: .paymentTargetNotRoutable)
                        return
                    }
                    _ = preparation.complete(
                        route: route,
                        manager: paykitPaymentRequestManager,
                        session: pubkyProfile.currentSession,
                        app: app,
                        sheets: sheets
                    )
                    return
                } catch is CancellationError {
                    return
                } catch {
                    guard isCurrentIncomingPaymentRequestPreparation(preparation) else { return }
                    if let feedback = IncomingPaykitPaymentRequestPresentationDispatcher.finishRequestedPresentationAfterResolutionFailure(
                        for: request,
                        with: paykitPaymentRequestManager
                    ) {
                        presentIncomingPaykitPaymentRequestFeedback(feedback, for: request)
                        return
                    }
                    deferIncomingPaykitPaymentRequestPresentation(request, reason: .resolutionFailed)
                    return
                }
            }
        }

        // A request this wallet already paid never opens, so it alone schedules no further pass.
        guard attemptedPresentation,
              shouldPresentNextRequest,
              paykitPaymentRequestManager.requestedPresentationId != nil ||
              !paykitAllowanceManager.payable(paykitPaymentRequestManager.requestsForPresentation()).isEmpty,
              sheets.activeSheetConfiguration == nil,
              !sheets.isReplacingSheet,
              app.contactPaymentContext == nil
        else { return }
        scheduleNextIncomingPaykitItemPresentation()
    }

    private func isCurrentIncomingPaymentRequestPreparation(_ preparation: IncomingPaykitPaymentRequestPreparation) -> Bool {
        scenePhase == .active && (isPinVerified || !settings.pinEnabled) && PaykitFeatureFlags.isUIEnabled &&
            !app.showDrawer && preparation.ownsSheet(sheets) && preparation.visibleRequest(
                manager: paykitPaymentRequestManager,
                session: pubkyProfile.currentSession,
                paymentContext: app.contactPaymentContext
            ) != nil
    }

    private var canRetryIncomingPaymentRequestPreparation: Bool {
        guard let preparation = incomingPaymentRequestPreparation, preparation.resolvedRoute == nil else { return false }
        return isCurrentIncomingPaymentRequestPreparation(preparation)
    }

    private var isIncomingPaymentRequestPreparationInvalid: Bool {
        guard let preparation = incomingPaymentRequestPreparation else { return false }
        if preparation.resolvedRoute != nil {
            return !preparation.ownsSheet(sheets) ||
                (preparation.isSuspendedForAppLock &&
                    !preparation.ownsResolvedContext(session: pubkyProfile.currentSession, app: app, sheets: sheets))
        }
        return !isCurrentIncomingPaymentRequestPreparation(preparation)
    }

    private func endIncomingPaymentRequestPreparation(_ preparation: IncomingPaykitPaymentRequestPreparation) {
        let context = preparation.paymentContext
        preparation.clear()
        if let context, app.ownsContactPaymentContext(context) {
            app.resetSendState()
            wallet.resetSendState(speed: settings.defaultTransactionSpeed)
        }
        if preparation.ownsSheet(sheets) {
            sheets.hideSheet(reason: "Incoming payment request preparation ended")
        }
        if incomingPaymentRequestPreparation === preparation {
            incomingPaymentRequestPreparation = nil
        }
    }

    private func scheduleNextIncomingPaykitItemPresentation() {
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, sheets.activeSheetConfiguration == nil, !sheets.isReplacingSheet else { return }
            await presentNextIncomingPaykitItem()
        }
    }

    private func deferIncomingPaykitPaymentRequestPresentation(
        _ request: PaykitPaymentRequest,
        reason: IncomingPaykitPaymentRequestFailureReason
    ) {
        presentIncomingPaykitPaymentRequestFeedback(
            IncomingPaykitPaymentRequestPresentationDispatcher.feedback(
                deferring: request,
                reason: reason,
                with: paykitPaymentRequestManager
            ),
            for: request
        )
    }

    private var incomingPaykitPaymentRequestPresentationState: IncomingPaykitPaymentRequestPresentationState {
        IncomingPaykitPaymentRequestPresentationState(paykitPaymentRequestManager)
    }

    private func queueSilentExpiryToast() {
        let payingRequestId = app.contactPaymentContext?.incomingPaymentRequest?.id
        guard paykitPaymentRequestManager.silentlyExpiredRequests.contains(where: { $0.id != payingRequestId }) else { return }
        hasPendingExpiryToast = true
        showPendingExpiryToast()
    }

    /// Waits until the app is in front and unlocked, as the expiry toast does, since the profile asks for the update once.
    private func showPendingPaykitUpdateToast() {
        guard pubkyProfile.sessionRestorationNeedsUpdate,
              scenePhase == .active, isPinVerified || !settings.pinEnabled
        else { return }
        pubkyProfile.sessionRestorationNeedsUpdate = false
        app.toast(type: .error, title: t("common__error"), description: t("profile__update_required"), interruptible: false)
    }

    /// The QR overlay has its own window above the app, so it stays hidden behind the PIN lock and the wipe gate.
    private func updateHwQrOverlay() {
        let isUnlocked = !settings.pinEnabled || isPinVerified
        HwQrOverlayWindow.shared.setPresented(HwQrSigner.shared.request != nil && isUnlocked && !wipeCoordinator.isGateUp)
    }

    /// Waits until the app is in front and unlocked, so the toast isn't shown, and lost, behind the PIN screen.
    private func showPendingExpiryToast() {
        guard hasPendingExpiryToast else { return }
        guard PaykitFeatureFlags.isUIEnabled else {
            hasPendingExpiryToast = false
            return
        }
        guard scenePhase == .active, isPinVerified || !settings.pinEnabled else { return }
        hasPendingExpiryToast = false
        app.toast(
            type: .error,
            title: t("wallet__payment_request"),
            description: t("wallet__payment_request_expired"),
            accessibilityIdentifier: "PaymentRequestExpiredToast"
        )
    }

    private func handleIncomingPaykitPaymentRequestPresentationStateChange(
        from previous: IncomingPaykitPaymentRequestPresentationState,
        to current: IncomingPaykitPaymentRequestPresentationState
    ) {
        for dispatch in IncomingPaykitPaymentRequestPresentationDispatcher.handleStateChange(
            from: previous,
            to: current,
            manager: paykitPaymentRequestManager
        ) {
            switch dispatch {
            case let .presentFeedback(feedback, request):
                presentIncomingPaykitPaymentRequestFeedback(feedback, for: request)
            case .presentNext:
                Task { await presentNextIncomingPaykitItem() }
            }
        }
    }

    private func presentIncomingPaykitPaymentRequestFeedback(
        _ feedback: IncomingPaykitPaymentRequestPresentationFeedback,
        for request: PaykitPaymentRequest
    ) {
        if let diagnosticMessage = feedback.diagnosticMessage(for: request) {
            Logger.warn(diagnosticMessage, context: "AppScene")
        }

        guard let toast = feedback.toast else { return }
        app.toast(
            type: toast.isInformational ? .info : .error,
            title: t(toast.titleKey),
            description: t(toast.descriptionKey),
            accessibilityIdentifier: toast.accessibilityIdentifier
        )
    }

    private func handlePendingPaykitSubscriptionNotification() async {
        guard PaykitFeatureFlags.isUIEnabled,
              wallet.walletExists == true,
              pubkyProfile.authState == .authenticated, let target = PaykitSubscriptionNotificationTargetStore.load(),
              let session = pubkyProfile.automaticPaykitSession else { return }
        guard target.matches(identity: session.publicKey) else {
            PaykitSubscriptionNotificationTargetStore.clear()
            return
        }
        guard IncomingPaykitPaymentRequestPresentationDispatcher.canHandleSubscriptionNotification(
                  manager: paykitPaymentRequestManager, app: app, sheets: sheets
              ), await refreshIncomingPaykitPaymentRequests(presentItems: false, mode: .stored),
              !Task.isCancelled,
              pubkyProfile.automaticPaykitSession == session,
              PaykitSubscriptionNotificationTargetStore.load() == target,
              IncomingPaykitPaymentRequestPresentationDispatcher.canHandleSubscriptionNotification(
                  manager: paykitPaymentRequestManager, app: app, sheets: sheets
              )
        else { return }
        guard let request = paykitPaymentRequestManager.pendingRequests.first(where: target.matches) else {
            if paykitPaymentRequestManager.historyRequests.contains(where: target.matches) {
                PaykitSubscriptionNotificationTargetStore.clear()
            } else if paykitPaymentRequestManager.hasDismissedSubscriptionPayment(matching: target) {
                PaykitSubscriptionNotificationTargetStore.clear()
            } else if !paykitPaymentRequestManager.subscriptions.contains(where: {
                $0.paymentRequestId == target.paymentRequestId &&
                    PubkyPublicKeyFormat.matches($0.counterparty, target.counterparty) &&
                    $0.isActive(at: SubscriptionClock.subscriptionNow())
            }) {
                PaykitSubscriptionNotificationTargetStore.clear()
            }
            return
        }

        guard paykitPaymentRequestManager.requestPresentation(request) else { return }
        PaykitSubscriptionNotificationTargetStore.clear()
        await presentNextIncomingPaykitPaymentRequest()
    }

    private func handlePaykitAllowanceEvent(_ event: PaykitAllowanceEvent) {
        switch event {
        case let .paidAutomatically(counterparty, amountSats, paymentId):
            let title = t("subscriptions__allowance_executed_title")
            let description = t(
                "subscriptions__allowance_executed_description",
                variables: ["amount": AllowanceAmountText.fiat(sats: amountSats, currency: currency), "name": contactName(counterparty)]
            )
            PaykitAllowanceNotifier.post(title: title, body: description, fallback: {
                app.toast(type: .lightning, title: title, description: description, accessibilityIdentifier: "AllowancePaidToast")
            })
            Task {
                await paykitAllowanceManager.refresh()
                do {
                    try await activity.setContact(counterparty, forPaymentId: paymentId)
                } catch {
                    Logger.warn("Failed to set contact for an automatic allowance payment: \(error)", context: "AppScene")
                }
            }
        case let .limitReached(counterparty, amountSats):
            let title = t("subscriptions__allowance_limit_title")
            let description = t(
                "subscriptions__allowance_limit_description",
                variables: ["amount": AllowanceAmountText.fiat(sats: amountSats, currency: currency), "name": contactName(counterparty)]
            )
            // The Payment Request sheet opens for the same request while the app is in the foreground and unlocked; behind
            // the PIN screen the sheet waits, so the notification is posted.
            PaykitAllowanceNotifier.post(title: title, body: description, skipsWhileActive: !isLockedForDeepLinks, fallback: {
                app.toast(type: .warning, title: title, description: description, accessibilityIdentifier: "AllowanceLimitToast")
            })
        case .ledgerChanged:
            Task { await paykitAllowanceManager.refresh() }
        case .paymentLeaving:
            Task {
                // The journal now shows the payment, so the pending views drop the request before the backup runs.
                await paykitAllowanceManager.reloadLocalState()
                do {
                    try await BackupService.shared.persistWalletBackup()
                } catch {
                    Logger.warn("Failed to back up an automatic allowance payment: \(error)", context: "AppScene")
                }
            }
        }
    }

    private func startAutomaticPaykitSession() {
        do {
            try pubkyProfile.scheduleAutomaticPaykitSession { session in
                let pk = session.publicKey
                guard !PubkyPublicKeyFormat.matches(pk, activatedAutomaticPaykitIdentity) else { return }
                activatedAutomaticPaykitIdentity = pk
                if areAllowancesEnabled {
                    await paykitAllowanceManager.activate(identity: pk)
                } else {
                    paykitAllowanceManager.pause(identity: pk)
                }
                await handlePendingPaykitSubscriptionNotification()
                guard pubkyProfile.automaticPaykitSession == session else {
                    // A deletion or session change cut this start short; let the session's next appearance run it again.
                    if activatedAutomaticPaykitIdentity == pk {
                        activatedAutomaticPaykitIdentity = nil
                    }
                    // A new session for the same key may already have appeared while this one waited.
                    startAutomaticPaykitSession()
                    return
                }
                try? await contactsManager.loadContacts(for: pk)
                if !PaykitFeatureFlags.isUIEnabled, wallet.walletExists == true {
                    await retryPendingPaykitEndpointRemoval()
                }
                guard isPaykitSceneActive, pubkyProfile.authState == .authenticated,
                      PubkyPublicKeyFormat.matches(pk, pubkyProfile.publicKey)
                else { return }
                await refreshPrivateOnlyPaykitApp()
                await refreshIncomingPaykitPaymentRequests(presentItems: false, onlyWhileActive: true)
                if PaykitSubscriptionNotificationTargetStore.load() == nil {
                    await presentNextIncomingPaykitItem()
                }
            }
        } catch {
            Logger.debug("Automatic Paykit startup was not admitted: \(error)", context: "AppScene")
        }
    }

    /// One announcement for all offers accepted in a refresh, since each fallback toast would replace the one before it.
    private func announceAcceptedAllowanceOffers(_ offers: [PaykitAllowanceEntry]) {
        var counterparties: [String] = []
        for offer in offers where !counterparties.contains(where: { PubkyPublicKeyFormat.matches($0, offer.counterparty) }) {
            counterparties.append(offer.counterparty)
        }
        let names = counterparties.map(contactName)
        guard let first = names.first else { return }
        let title = t("subscriptions__allowance_offer_accepted_title")
        let description = names.count == 1
            ? t("subscriptions__allowance_offer_accepted_description", variables: ["name": first])
            : t("subscriptions__allowance_offers_accepted_description", variables: ["names": ListFormatter.localizedString(byJoining: names)])
        PaykitAllowanceNotifier.post(title: title, body: description, fallback: {
            app.toast(type: .success, title: title, description: description, accessibilityIdentifier: "AllowanceOfferAcceptedToast")
        })
    }

    private func contactName(_ publicKey: String) -> String {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }?.displayName
            ?? PubkyPublicKeyFormat.displayTruncated(publicKey)
    }

    private func presentNextIncomingPaykitItem() async {
        guard scenePhase == .active,
              pubkyProfile.automaticPaykitSession != nil,
              isPinVerified || !settings.pinEnabled
        else { return }
        await IncomingPaykitPaymentRequestPresentationDispatcher.presentNextItem(
            manager: paykitPaymentRequestManager,
            sheets: sheets,
            canRetryPreparation: canRetryIncomingPaymentRequestPreparation,
            handleSubscriptionNotification: handlePendingPaykitSubscriptionNotification,
            allowanceProposal: paykitAllowanceManager.proposalForPresentation,
            presentPaymentRequest: presentNextIncomingPaykitPaymentRequest
        )
    }

    private func retryPendingPaykitEndpointRemoval() async {
        guard let session = pubkyProfile.automaticPaykitSession else { return }
        await ContactPaymentsService.reconcilePendingEndpoints(reconcilePrivate: {
            guard pubkyProfile.automaticPaykitSession == session else { return }
            let privateCleanupPending = UserDefaults.standard.bool(forKey: PrivatePaykitService.cleanupPendingKey)
            await PrivatePaykitService.shared.retryPendingEndpointReconciliation(
                wallet: wallet,
                savedPublicKeys: contactsManager.contacts.map(\.publicKey)
            )
            if privateCleanupPending, !UserDefaults.standard.bool(forKey: PrivatePaykitService.cleanupPendingKey) {
                PublicPaykitService.setCleanupPending(true)
            }
        }) {
            if PublicPaykitService.isCleanupPending, pubkyProfile.automaticPaykitSession == session {
                do {
                    switch PublicPaykitService.pendingReconciliationMode() {
                    case .publishEndpoints:
                        try await wallet.syncReceivePublicPaykitEndpoints {
                            !Task.isCancelled && pubkyProfile.automaticPaykitSession == session &&
                                PublicPaykitService.pendingReconciliationMode() == .publishEndpoints
                        }
                    case .removePublishedState:
                        try await PublicPaykitService.retryPendingEndpointReconciliation(
                            wallet: wallet, isSessionCurrent: { pubkyProfile.automaticPaykitSession == session }
                        )
                    }
                } catch {
                    Logger.warn("Failed to reconcile public Paykit state: \(error)", context: "AppScene")
                }
            }
        }
    }

    /// Removes all delivered notifications from Notification Center so the app can handle them when opened.
    private func clearDeliveredNotifications() async {
        let center = UNUserNotificationCenter.current()
        let deliveredNotifications = await center.deliveredNotifications()
        guard !deliveredNotifications.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: deliveredNotifications.map(\.request.identifier))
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
        OnchainWalletStarter.shared.setOnline(isConnected)

        app.toast(
            type: isConnected ? .success : .warning,
            title: isConnected ? t("other__connection_back_title") : t("other__connection_issue"),
            description: isConnected ? t("other__connection_back_msg") : t("other__connection_issue_explain")
        )

        if isConnected {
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
                if scenePhase == .active, let session = pubkyProfile.automaticPaykitSession {
                    await PubkyService.republishIdentityIfNeeded(publicKey: session.publicKey)
                }
                await retryPendingPaykitEndpointRemoval()
                if PaykitFeatureFlags.isUIEnabled {
                    await prepareSavedPaykitContacts()
                }
                await refreshIncomingPaykitPaymentRequests()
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
            Task { await OnchainWalletStarter.shared.stop() }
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
