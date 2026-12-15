import SwiftUI

enum SendRetryRoute: Hashable {
    /// Back to the amount, where Continue asks for a fresh swap quote.
    case amount
    case confirm
    case quickpay
    case lnurlPayConfirm

    var sendRoute: SendRoute {
        switch self {
        case .amount: .amount
        case .confirm: .confirm
        case .quickpay: .quickpay
        case .lnurlPayConfirm: .lnurlPayConfirm
        }
    }
}

struct SendFailureContext: Hashable {
    let message: String?
    let retryRoute: SendRetryRoute
    let resetRoutingCachesOnRetry: Bool
    let failureType: String
    let paymentRequest: String?
    let routingCacheResetAttempted: Bool

    init(
        error: Error,
        retryRoute: SendRetryRoute,
        routingCacheResetAttempted: Bool = false,
        paymentRequest: String? = nil
    ) {
        let shouldResetRoutingCaches = shouldResetRoutingCachesOnRetry(for: error)

        message = sendFailureMessage(for: error)
        self.retryRoute = retryRoute
        resetRoutingCachesOnRetry = shouldResetRoutingCaches && !routingCacheResetAttempted
        failureType = sendFailureType(for: error)
        self.paymentRequest = paymentRequest
        self.routingCacheResetAttempted = routingCacheResetAttempted
    }
}

enum SendRoute: Hashable {
    case options
    case comingSoon
    case contact
    case manual
    case amount
    case usdt(recipient: String, amount: String)
    case usdtAddress(recipient: String, amount: String)
    case utxoSelection
    case confirm
    case hardwareSign
    case feeRate
    case feeCustom
    case tag
    case quickpay
    case pin
    case pending(paymentHash: String?, retryRoute: SendRetryRoute, paymentRequest: String?)
    case onchainPending(OnchainSendPendingContext)
    case sparkWithdrawalPending(SparkWithdrawalAttempt)
    case onchainOperationPending(OnchainSendPendingContext)
    case success(paymentId: String, walletId: String = WalletScope.default)
    case recoveredSuccess(paymentId: String, walletId: String)
    case failure(SendFailureContext)
    case lnurlPayAmount
    case lnurlPayConfirm
    case lnurlWithdrawAmount
    case lnurlWithdrawConfirm
    case lnurlWithdrawFailure(amount: UInt64)
}

@Observable
final class SendPresentationState {
    var rootRoute: SendRoute
    var rootRouteGeneration = 0
    var navigationPath: [SendRoute] = []
    var rootOverride: SendRoute?
    var quickPaySession = 0
    let quickPayPresentationID = UUID()
    var hasValidatedAfterSync = false
    var isSubmittingPayment = false
    /// Confirm screens a running swipe holds; the sheet's drag waits for them too.
    var confirmSwipeHolds = 0
    var isConfirmLocked: Bool {
        confirmSwipeHolds > 0
    }

    var isAmountReviewRequired = false
    var pendingEmbeddedRetryRoute: SendRoute?
    var routingCacheResetAttempted = false
    var syncTimedOut = false
    var isResumingAcceptedOrdinarySend = false
    var pinCheckContinuations: [CheckedContinuation<Bool, Never>] = []
    var setupTask: Task<Void, Never>?
    var usdtDetails: String?
    var isSetupPending = true
    var isFallbackFundingPending = false
    var ownedSendStateGeneration: UUID?
    @ObservationIgnored var feeRateReloadTask: Task<Void, Never>?
    var didStartSetup = false
    var didFinish = false
    var onDismiss: (() -> Void)?
    @ObservationIgnored var hwSend: HwSendCoordinator?
    @ObservationIgnored private(set) var lnurlAmountInput: AmountInputViewModel?
    @ObservationIgnored private var lnurlAmountGeneration: UUID?

    var amountNavigationPath: Binding<[SendRoute]> {
        Binding(
            get: { self.navigationPath },
            set: { path in
                let currentRoot = self.rootOverride ?? self.rootRoute
                if self.isAmountReviewRequired,
                   (self.navigationPath.last ?? currentRoot) == .amount,
                   path.count > self.navigationPath.count, path.starts(with: self.navigationPath)
                {
                    self.isAmountReviewRequired = false
                    if currentRoot == .confirm {
                        // Continuing a fallback review must retire the failed root confirmation.
                        self.rootOverride = .amount
                        self.navigationPath = Array(path.dropFirst())
                        self.rootRouteGeneration &+= 1
                        return
                    }
                }
                self.navigationPath = path
            }
        )
    }

    @MainActor
    func amountInput(for generation: UUID) -> AmountInputViewModel {
        if lnurlAmountGeneration == generation, let lnurlAmountInput {
            return lnurlAmountInput
        }
        let input = AmountInputViewModel()
        lnurlAmountInput = input
        lnurlAmountGeneration = generation
        return input
    }

    init(initialRoute: SendRoute) {
        rootRoute = initialRoute
    }
}

struct SendConfig {
    let initialRoute: SendRoute
    let hardwareWalletId: String?
    let onDismiss: (() -> Void)?

    init(
        view: SendRoute = .options,
        hardwareWalletId: String? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        initialRoute = view
        self.hardwareWalletId = hardwareWalletId
        self.onDismiss = onDismiss
    }
}

struct SendSheetItem: SheetItem {
    let state: SendPresentationState
    let id: UUID
    let presentationID: UUID?
    let size: SheetSize = .large
    let initialRoute: SendRoute
    let hardwareWalletId: String?

    init(
        presentationID: UUID? = nil,
        state: SendPresentationState? = nil,
        initialRoute: SendRoute = .options,
        hardwareWalletId: String? = nil
    ) {
        self.presentationID = presentationID
        self.state = state ?? SendPresentationState(initialRoute: initialRoute)
        id = presentationID ?? UUID()
        self.initialRoute = initialRoute
        self.hardwareWalletId = hardwareWalletId
    }
}

struct SendSheet: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var network: NetworkMonitor
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var tagManager: TagManager
    @EnvironmentObject private var wallet: WalletViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(TrezorManager.self) private var trezorManager

    let config: SendSheetItem

    @State private var flow: SendPresentationState
    @State private var hwSend: HwSendCoordinator

    private var isCurrentPresentation: Bool {
        guard let presentationID = config.presentationID else {
            return sheets.activeSheetConfiguration?.id == .send
        }
        return sheets.activeSheetConfiguration?.presentationID == presentationID
    }

    init(config: SendSheetItem) {
        self.config = config
        _flow = State(initialValue: config.state)
        let hwSend = config.state.hwSend ?? HwSendCoordinator(walletId: config.hardwareWalletId)
        config.state.hwSend = hwSend
        _hwSend = State(initialValue: hwSend)
    }

    private var currentRoot: SendRoute {
        flow.rootOverride ?? flow.rootRoute
    }

    private var isMissingLnurlPayData: Bool {
        guard app.lnurlPayData == nil, !app.isHandlingScannedData, !flow.isSubmittingPayment else { return false }
        return Self.isLnurlPayRoute(flow.navigationPath.last ?? currentRoot)
    }

    private static func isLnurlPayRoute(_ route: SendRoute) -> Bool {
        route == .lnurlPayAmount || route == .lnurlPayConfirm
    }

    /// A reloaded default rate is written only while this send still waits for it: a speed the user picked since, a rate
    /// that arrived another way and a payment being submitted are left alone.
    static func canApplyReloadedFeeRate(
        ownsSend: Bool,
        selectedSpeed: TransactionSpeed,
        defaultSpeed: TransactionSpeed,
        feeRate: UInt32?,
        isSubmittingPayment: Bool
    ) -> Bool {
        ownsSend && selectedSpeed == defaultSpeed && feeRate == nil && !isSubmittingPayment
    }

    /// How long the sync overlay may wait for channels to become usable before falling back
    private static let syncTimeoutSeconds: TimeInterval = 20

    /// Show sync overlay when node is not ready for payments
    /// For lightning: need node running AND at least one usable channel (peer connected).
    /// If there are no channels at all, we should NOT wait behind the sync UI – that's a capacity issue, not a sync issue.
    /// For onchain: only need node running.
    private var shouldShowSyncOverlay: Bool {
        if hwSend.isActive || flow.isResumingAcceptedOrdinarySend {
            return false
        }

        let isLightningPayment = app.scannedLightningInvoice != nil
            || app.lnurlPayData != nil
            || app.selectedWalletToPayFrom == .lightning
        return Self.waitsForNode(
            isNodeRunning: wallet.nodeLifecycleState == .running,
            isLightningPayment: isLightningPayment,
            hasAnyChannels: (wallet.channels?.isEmpty == false) || wallet.channelCount > 0,
            hasUsableChannels: wallet.hasUsableChannels,
            sparkCanPay: sparkCanPayScannedInvoice
        )
    }

    /// A Lightning payment Spark can pay goes ahead without the node. Otherwise the node must run, and a Lightning
    /// payment over channels waits for a usable one. With no channels at all there is nothing to sync into, so
    /// validation reports the missing capacity instead.
    static func waitsForNode(
        isNodeRunning: Bool, isLightningPayment: Bool, hasAnyChannels: Bool, hasUsableChannels: Bool, sparkCanPay: Bool
    ) -> Bool {
        if isLightningPayment, sparkCanPay {
            return false
        }
        guard isNodeRunning else { return true }
        guard isLightningPayment, hasAnyChannels, !sparkCanPay else { return false }
        return !hasUsableChannels
    }

    /// Spark pays without channels, so a channel that is still reconnecting is no reason to wait.
    private var sparkCanPayScannedInvoice: Bool {
        let spark = SparkManager.shared
        let amountSats = wallet.sendAmountSats ?? app.scannedLightningInvoice?.amountSatoshis ?? 0
        return !spark.isExiting && Self.sparkCanPay(amountSats: amountSats, isReady: spark.isReady, balanceSats: spark.balanceSats)
    }

    /// Leaves room for Spark's fee, as `LightningService.canSend` does.
    static func sparkCanPay(amountSats: UInt64, isReady: Bool, balanceSats: UInt64) -> Bool {
        isReady && amountSats > 0 && ChannelFreeRailFees.sendableSats(balanceSats: balanceSats) >= amountSats
    }

    /// Identity for the sync timeout task. The timer only counts down while the overlay is visible
    /// and the device is online (while offline, `offlineSheetOverlay` covers the sheet and a timeout
    /// would act on stale state). Node readiness is part of the identity so the window restarts when
    /// the node reaches `.running` mid-wait and the timeout can still fall back with fresh balances.
    private struct SyncTimeoutPhase: Equatable {
        let isActive: Bool
        let isNodeRunning: Bool
    }

    private var syncTimeoutPhase: SyncTimeoutPhase {
        SyncTimeoutPhase(
            isActive: shouldShowSyncOverlay && network.isConnected,
            isNodeRunning: wallet.nodeLifecycleState == .running
        )
    }

    var body: some View {
        Sheet(id: .send, data: config) {
            content
        }
        .animation(.easeInOut(duration: 0.3), value: shouldShowSyncOverlay)
        .interactiveDismissDisabled(!hwSend.canLeave || flow.isConfirmLocked)
        .sheet(isPresented: reconnectPairingBinding) {
            HardwarePairingSheet(config: HardwarePairingSheetItem())
        }
        .sheet(isPresented: Binding(get: { flow.usdtDetails != nil }, set: {
            if !$0 {
                flow.usdtDetails = nil
            }
        })) {
            if let id = flow.usdtDetails {
                UsdtActivityDetail(transferId: id)
            }
        }
        .offlineSheetOverlay(
            title: t("wallet__send_bitcoin"),
            forceShow: flow.syncTimedOut,
            isEnabled: !flow.isResumingAcceptedOrdinarySend
        )
        .onChange(of: isMissingLnurlPayData, initial: true) { _, isMissing in
            guard isMissing, isCurrentPresentation else { return }
            exitMissingLnurlPayment()
        }
        .onChange(of: shouldShowSyncOverlay, initial: true) { _, isShowing in
            Logger.debug("shouldShowSyncOverlay: \(isShowing) (node: \(wallet.nodeLifecycleState))", context: "SendSheet")
        }
        .onChange(of: app.sendStateGeneration) {
            // External links can decode while this sheet is still open; only adopt our own scans.
            if isCurrentPresentation, let ownerID = app.sendStateOwnerID, ownerID == config.presentationID {
                flow.ownedSendStateGeneration = app.sendStateGeneration
            }
        }
        .task {
            setUpSend()
        }
        .onChange(of: wallet.nodeLifecycleState) { _, state in
            // When the node becomes running and we have a scanned invoice, run deferred validation.
            // This covers:
            // - Pure onchain invoices (node was not running at scan time)
            // - Unified invoices where we may need to fall back from lightning to onchain
            // Lightning-first flows where the node was already running are handled in AppViewModel.
            let hasScannedInvoice = app.scannedLightningInvoice != nil
                || app.scannedOnchainInvoice != nil
                || app.lnurlPayData != nil
            guard hasScannedInvoice else { return }

            if state == .running, !flow.hasValidatedAfterSync {
                validatePaymentAfterSync()
            }
        }
        .onChange(of: wallet.hasUsableChannels) { _, hasUsable in
            // Only validate if channels just became usable and we have a scanned invoice
            // (Validation already happened in AppViewModel if channels were already usable)
            guard app.hasSendPaymentTarget else { return }

            let isLightningPayment = app.scannedLightningInvoice != nil
                || app.lnurlPayData != nil
                || app.selectedWalletToPayFrom == .lightning

            if isLightningPayment, hasUsable, wallet.nodeLifecycleState == .running, !flow.hasValidatedAfterSync {
                validatePaymentAfterSync()
            }
        }
        .task(id: syncTimeoutPhase) {
            // Bound the sync overlay wait so a peer that never connects can't leave the user
            // waiting indefinitely (the onChange above only fires if channels become usable).
            guard syncTimeoutPhase.isActive else {
                // Reset the connection-issues overlay only once the sync wait actually resolves;
                // going offline merely pauses the timer and keeps the timed-out state.
                if !shouldShowSyncOverlay {
                    flow.syncTimedOut = false
                }
                return
            }

            try? await Task.sleep(for: .seconds(Self.syncTimeoutSeconds))
            guard !Task.isCancelled, syncTimeoutPhase.isActive, !flow.hasValidatedAfterSync else { return }

            handleSyncTimeout()
        }
        .onDisappear(perform: cleanup)
    }

    @ViewBuilder
    private var content: some View {
        if shouldShowSyncOverlay {
            SendSyncScreen(isOnchain: wallet.channels?.isEmpty != false)
                .transition(.opacity)
        } else {
            NavigationStack(path: $flow.navigationPath) {
                viewForRoute(currentRoot)
                    .navigationDestination(for: SendRoute.self) { route in
                        viewForRoute(route)
                    }
            }
            .id(flow.rootRouteGeneration)
            .transition(.opacity)
        }
    }

    private func cleanup() {
        // Content recreation keeps the presentation, its setup and its payment operation alive.
        guard !isCurrentPresentation, !flow.didFinish else { return }
        flow.feeRateReloadTask?.cancel()
        flow.feeRateReloadTask = nil
        flow.setupTask?.cancel()
        flow.setupTask = nil
        flow.didFinish = true
        flow.onDismiss = nil
        hwSend.cancel()
        // The reset's owner is available synchronously, even before SwiftUI delivers onChange.
        let ownsSendState = flow.ownedSendStateGeneration == app.sendStateGeneration ||
            (app.sendStateOwnerID != nil && app.sendStateOwnerID == config.presentationID)
        // A scan may have replaced this send's state before its dismiss animation finishes.
        guard ownsSendState else { return }
        app.resetSendState(ownerID: config.presentationID)
        wallet.resetSendState(speed: settings.defaultTransactionSpeed)
        app.resetQuickPay()
        QuickPayPaymentCoordinator.shared.detach()
    }

    private func setUpSend() {
        guard isCurrentPresentation, !flow.didStartSetup else { return }
        flow.didStartSetup = true
        flow.onDismiss = { cleanup() }
        wallet.resetSendState(speed: settings.defaultTransactionSpeed)
        if let walletId = config.hardwareWalletId {
            let balance = hwWalletManager.fundingBalance(walletId: walletId)
            let reserve = HwFundingSigner.feeReserve(
                balanceSats: balance,
                satsPerVByte: wallet.selectedFeeRateSatsPerVByte.map(UInt64.init)
            )
            hwSend.seedAvailable(walletId: walletId, availableSats: balance > reserve ? balance - reserve : 0)
        }
        tagManager.clearSelectedTags()
        flow.hasValidatedAfterSync = false
        flow.syncTimedOut = false
        if currentRoot == .options {
            app.resetSendState(ownerID: config.presentationID)
        }
        flow.ownedSendStateGeneration = app.sendStateGeneration
        flow.setupTask?.cancel()
        flow.isSetupPending = true
        flow.setupTask = Task {
            defer {
                if !Task.isCancelled {
                    flow.isSetupPending = false
                }
            }
            if config.hardwareWalletId == nil,
               currentRoot == .options || app.selectedWalletToPayFrom == .onchain
            {
                do {
                    if let attempt = try await OnchainSendAttemptService.shared.unresolvedAttempt(
                        walletId: OnchainSendAttemptService.walletId(index: LightningService.shared.currentWalletIndex)
                    ) {
                        let context = OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
                        if attempt.requestId != nil || attempt.orderId != nil || attempt.status != .accepted {
                            flow.hasValidatedAfterSync = true
                            replaceRootRoute(with: .onchainOperationPending(context))
                            return
                        }
                        flow.isResumingAcceptedOrdinarySend = true
                        flow.hasValidatedAfterSync = true
                        app.selectedWalletToPayFrom = .onchain
                        replaceRootRoute(with: Self.acceptedOrdinaryStartupRoute(attempt: attempt))
                        return
                    }
                } catch {
                    Logger.warn("Could not inspect retained on-chain follow-up", context: "SendSheet")
                }
            }
            do {
                try await wallet.loadFeeRateWithRetry(speed: settings.defaultTransactionSpeed)
            } catch is CancellationError {
                return
            } catch {
                Logger.error("Failed to set default fee rate: \(error)")
            }
        }
    }

    /// Called when the sync overlay has been visible for `syncTimeoutSeconds` without channels becoming usable.
    /// Unified invoices fall back to onchain; everything else shows the connection-issues screen
    /// (via the forced `offlineSheetOverlay`) and keeps waiting for the peer.
    private func handleSyncTimeout() {
        let canFallBackToOnchain = wallet.nodeLifecycleState == .running
            && app.scannedLightningInvoice != nil
            && app.scannedOnchainInvoice != nil

        if canFallBackToOnchain {
            validatePaymentAfterSync(ignoreChannelWait: true)
        } else {
            flow.syncTimedOut = true
        }
    }

    /// Validates the onchain request amount and balance, showing setup failure feedback when invalid.
    private func validateOnchainBalanceAndDismissIfInsufficient(invoiceAmount: UInt64, onchainBalance: UInt64) -> Bool {
        if invoiceAmount > 0 {
            guard onchainBalance >= invoiceAmount else {
                let amountNeeded = invoiceAmount - onchainBalance
                showPaymentSetupFailure(
                    title: t("other__pay_insufficient_savings"),
                    description: t(
                        "other__pay_insufficient_savings_amount_description",
                        variables: ["amount": CurrencyFormatter.formatSats(amountNeeded)]
                    ),
                    accessibilityIdentifier: "InsufficientSavingsToast"
                )
                return false
            }
        } else {
            // Zero-amount invoice: user must have some balance to proceed
            guard onchainBalance > 0 else {
                showPaymentSetupFailure(
                    title: t("other__pay_insufficient_savings"),
                    description: t("other__pay_insufficient_savings_description"),
                    accessibilityIdentifier: "InsufficientSavingsToast"
                )
                return false
            }
        }
        return true
    }

    static func acceptedOrdinaryStartupRoute(attempt: OnchainSendAttempt) -> SendRoute {
        .onchainPending(OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid))
    }

    /// Shows insufficient spending toast with amount-specific or generic description
    private func showInsufficientSpendingToast(invoiceAmount: UInt64, spendingBalance: UInt64) {
        let amountNeeded = invoiceAmount > spendingBalance ? invoiceAmount - spendingBalance : 0
        let description = amountNeeded > 0
            ? t("other__pay_insufficient_spending_amount_description", variables: ["amount": CurrencyFormatter.formatSats(amountNeeded)])
            : t("other__pay_insufficient_spending_description")
        showPaymentSetupFailure(
            title: t("other__pay_insufficient_spending"),
            description: description,
            accessibilityIdentifier: "InsufficientSpendingToast"
        )
    }

    private func showPaymentSetupFailure(title: String, description: String, accessibilityIdentifier: String) {
        app.toast(
            type: .error,
            title: title,
            description: description,
            accessibilityIdentifier: accessibilityIdentifier
        )
        sheets.hideSheet()
    }

    private enum PaymentValidationResult {
        case ready
        case waiting
        case failed
    }

    /// Validates payment affordability after sync completes
    /// For lightning: falls back to onchain for unified invoices, shows error for pure lightning invoices
    /// For onchain: validates balance and shows error if insufficient
    /// Pass `ignoreChannelWait: true` to validate even while channels are unusable (sync timeout).
    private func validatePaymentAfterSync(ignoreChannelWait: Bool = false) {
        guard !flow.isResumingAcceptedOrdinarySend else { return }
        let result = performPaymentValidationAfterSync(ignoreChannelWait: ignoreChannelWait)
        guard let route = flow.pendingEmbeddedRetryRoute else { return }

        switch result {
        case .ready:
            flow.pendingEmbeddedRetryRoute = nil
            replaceRootRoute(with: route)
        case .failed:
            flow.pendingEmbeddedRetryRoute = nil
        case .waiting:
            break
        }
    }

    private func performPaymentValidationAfterSync(ignoreChannelWait: Bool) -> PaymentValidationResult {
        // Validate lightning payment if present
        if let lightningInvoice = app.scannedLightningInvoice {
            // For lightning, if we have channels but none are usable yet, wait for them
            // to become usable. If there are no channels at all, or channels are already
            // usable, proceed with validation/fallback.
            // Use channelCount as fallback in case channels array is nil but count is cached
            let hasAnyChannels = (wallet.channels?.isEmpty == false) || wallet.channelCount > 0
            if hasAnyChannels, !wallet.hasUsableChannels, !ignoreChannelWait, !sparkCanPayScannedInvoice {
                // We have channels but none usable yet → wait
                return .waiting
            }

            // Check if we can afford the lightning payment
            let paymentAmount = lightningInvoice.amountSatoshis
            let canSend = LightningService.shared.canSend(amountSats: paymentAmount)

            if !canSend {
                // For unified invoices, fall back to onchain
                if let onchainInvoice = app.scannedOnchainInvoice {
                    // Switch to onchain wallet type
                    app.selectedWalletToPayFrom = .onchain
                    app.scannedOnchainInvoice = onchainInvoice
                    app.scannedLightningInvoice = nil

                    // Validate onchain balance BEFORE navigating
                    let onchainBalance = max(
                        LightningService.shared.balances?.spendableOnchainBalanceSats ?? 0,
                        hwWalletManager.maximumFundingBalanceSats
                    )
                    guard validateOnchainBalanceAndDismissIfInsufficient(
                        invoiceAmount: onchainInvoice.amountSatoshis,
                        onchainBalance: onchainBalance
                    ) else {
                        flow.hasValidatedAfterSync = true
                        return .failed
                    }

                    // Onchain balance is sufficient → navigate to amount screen
                    // (the sheet may have opened with .confirm or .quickpay route)
                    flow.navigationPath = [.amount]
                    flow.hasValidatedAfterSync = true
                    return .ready
                } else {
                    // For pure lightning invoices, show error toast and dismiss sheet
                    let spendingBalance = (LightningService.shared.balances?.totalLightningBalanceSats ?? 0)
                        + (LightningService.shared.channelFreeRail?.balanceSats ?? 0)
                    showInsufficientSpendingToast(invoiceAmount: paymentAmount, spendingBalance: spendingBalance)
                    flow.hasValidatedAfterSync = true
                    return .failed
                }
            } else {
                // Lightning payment is valid, we're done
                flow.hasValidatedAfterSync = true
                return .ready
            }
        }

        // Validate onchain payment balance (for pure onchain invoices)
        if let onchainInvoice = app.scannedOnchainInvoice {
            let onchainBalance = max(
                LightningService.shared.balances?.spendableOnchainBalanceSats ?? 0,
                hwWalletManager.maximumFundingBalanceSats
            )
            guard validateOnchainBalanceAndDismissIfInsufficient(
                invoiceAmount: onchainInvoice.amountSatoshis,
                onchainBalance: onchainBalance
            ) else {
                flow.hasValidatedAfterSync = true
                return .failed
            }
        }

        flow.hasValidatedAfterSync = true
        return .ready
    }

    private func requestPinCheck() async -> Bool {
        // Prevent stacking multiple PIN screens if already presented.
        if flow.navigationPath.last != .pin {
            flow.navigationPath.append(.pin)
        }

        return await withCheckedContinuation { continuation in
            flow.pinCheckContinuations.append(continuation)
        }
    }

    private func resolvePinCheck(_ approved: Bool) {
        let continuations = flow.pinCheckContinuations
        flow.pinCheckContinuations.removeAll()
        continuations.forEach { $0.resume(returning: approved) }

        if flow.navigationPath.last == .pin {
            flow.navigationPath.removeLast()
        }
    }

    @ViewBuilder
    private func viewForRoute(_ route: SendRoute) -> some View {
        switch route {
        case .options:
            SendOptionsView(navigationPath: $flow.navigationPath, hwSend: hwSend)
        case .comingSoon:
            SendComingSoonView()
        case .contact:
            SendContactSelectView()
        case .manual:
            SendEnterManuallyView(navigationPath: $flow.navigationPath, hwSend: hwSend)
        case .amount:
            SendAmountView(navigationPath: flow.amountNavigationPath, hwSend: hwSend)
        case let .usdt(recipient, amount):
            UsdtSendView(onDetails: { id in
                flow.usdtDetails = id
            }, initialRecipient: recipient, initialAmount: amount, embedded: true, onBack: {
                if flow.navigationPath.isEmpty {
                    sheets.hideSheet()
                } else {
                    flow.navigationPath.removeLast()
                }
            }, onClose: { sheets.hideSheet() })
        case let .usdtAddress(recipient, amount):
            UsdtSendView(onDetails: { id in
                flow.usdtDetails = id
            }, initialRecipient: recipient, initialAmount: amount, hosted: true,
            onBack: { flow.navigationPath.removeLast() }, onClose: { sheets.hideSheet() })
        case .utxoSelection:
            SendUtxoSelectionView(navigationPath: $flow.navigationPath)
        case .confirm:
            SendConfirmationView(
                navigationPath: $flow.navigationPath,
                isSubmittingPayment: $flow.isSubmittingPayment,
                hwSend: hwSend,
                requestPinCheck: requestPinCheck,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                isAmountReviewRequired: $flow.isAmountReviewRequired,
                amountIsRoot: currentRoot == .amount,
                isSetupPending: flow.isSetupPending || flow.isFallbackFundingPending,
                onLockChange: { flow.confirmSwipeHolds += $0 ? 1 : -1 }
            )
        case .hardwareSign:
            HwSendSignView(navigationPath: $flow.navigationPath, hwSend: hwSend)
        case .feeRate:
            SendFeeRate(navigationPath: $flow.navigationPath, hwSend: hwSend)
        case .feeCustom:
            SendFeeCustom(navigationPath: $flow.navigationPath, hwSend: hwSend)
        case .tag:
            SendTagScreen(navigationPath: $flow.navigationPath)
        case .quickpay:
            SendQuickpay(
                navigationPath: $flow.navigationPath,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                replaceQuickPay: replaceQuickPay(with:),
                sessionID: QuickPayPaymentCoordinator.SessionID(
                    presentationID: flow.quickPayPresentationID,
                    sendStateGeneration: app.sendStateGeneration,
                    attempt: flow.quickPaySession
                ),
                isCurrentPresentation: { isCurrentPresentation }
            )
            .id(flow.quickPaySession)
        case .pin:
            SendPinScreen(onCancel: { resolvePinCheck(false) }, onPinVerified: { resolvePinCheck(true) })
        case let .pending(paymentHash, retryRoute, paymentRequest):
            SendPendingScreen(
                paymentHash: paymentHash,
                retryRoute: retryRoute,
                paymentRequest: paymentRequest,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                navigationPath: $flow.navigationPath
            )
        case let .sparkWithdrawalPending(attempt):
            SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil,
                routingCacheResetAttempted: flow.routingCacheResetAttempted, sparkWithdrawal: attempt,
                navigationPath: $flow.navigationPath
            )
        case let .onchainPending(context):
            SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil,
                routingCacheResetAttempted: flow.routingCacheResetAttempted, ordinaryPendingContext: context,
                requestPinCheck: requestPinCheck, navigationPath: $flow.navigationPath
            )
        case let .onchainOperationPending(context):
            SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil,
                routingCacheResetAttempted: flow.routingCacheResetAttempted, ordinaryPendingContext: context,
                requestPinCheck: requestPinCheck, navigationPath: $flow.navigationPath
            )
        case let .success(paymentId, walletId):
            SendSuccess(paymentId: paymentId, walletId: walletId)
        case let .recoveredSuccess(paymentId, walletId):
            SendSuccess(
                paymentId: paymentId,
                walletId: walletId,
                isRecoveredPayment: true
            )
        case let .failure(context):
            SendFailure(
                context: context,
                onRetryReady: { didResetRoutingCaches in
                    if didResetRoutingCaches {
                        flow.routingCacheResetAttempted = true
                    }
                    resetNavigationForRetry(context.retryRoute)
                }
            )
        case .lnurlPayAmount:
            LnurlPayAmount(navigationPath: $flow.navigationPath, amountViewModel: flow.amountInput(for: app.sendStateGeneration))
                .id(app.sendStateGeneration)
        case .lnurlPayConfirm:
            LnurlPayConfirm(
                navigationPath: $flow.navigationPath,
                isSubmittingPayment: $flow.isSubmittingPayment,
                requestPinCheck: requestPinCheck,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                onLockChange: { flow.confirmSwipeHolds += $0 ? 1 : -1 }
            )
        case .lnurlWithdrawAmount:
            LnurlWithdrawAmount {
                flow.navigationPath.append(.lnurlWithdrawConfirm)
            }
        case .lnurlWithdrawConfirm:
            LnurlWithdrawConfirm { amount in
                flow.navigationPath.append(.lnurlWithdrawFailure(amount: amount))
            }
        case let .lnurlWithdrawFailure(amount):
            LnurlWithdrawFailure(amount: amount)
        }
    }

    private func replaceQuickPay(with route: SendRoute) {
        app.resetQuickPay()
        let next = PaymentNavigationHelper.replacingQuickPay(in: flow.navigationPath, root: currentRoot, with: route)
        flow.rootOverride = next.root == config.initialRoute ? nil : next.root
        flow.navigationPath = next.path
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

    private func resetNavigationForRetry(_ retryRoute: SendRetryRoute) {
        let route = retryRoute.sendRoute
        if retryRoute == .quickpay {
            app.resetQuickPay()
            // Retrying is the payer's own choice, made after any lock.
            app.noteQuickPayChosen()
            flow.quickPaySession += 1
        }
        if route == config.initialRoute || currentRoot == route {
            if route == config.initialRoute {
                flow.rootOverride = nil
            }
            flow.navigationPath = []
            return
        }

        flow.navigationPath = [route]
    }

    private func exitMissingLnurlPayment() {
        if !Self.isLnurlPayRoute(currentRoot), let index = flow.navigationPath.firstIndex(where: Self.isLnurlPayRoute) {
            flow.navigationPath.removeSubrange(index...)
        } else {
            sheets.hideSheetIfActive(.send, reason: "LNURL payment data is no longer available")
        }
    }

    private func replaceRootRoute(with route: SendRoute) {
        flow.rootOverride = nil
        flow.rootRoute = route
        flow.navigationPath = []
        flow.rootRouteGeneration &+= 1
    }
}

private struct SendComingSoonView: View {
    @EnvironmentObject private var sheets: SheetViewModel

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("coming_soon__nav_title"), showBackButton: true)

            VStack(alignment: .leading, spacing: 0) {
                Image("stopwatch")
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 48)

                DisplayText(t("coming_soon__headline"))
                    .frame(maxWidth: .infinity, alignment: .leading)

                BodyMText(t("coming_soon__description"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 14)

                CustomButton(title: t("coming_soon__button")) {
                    sheets.hideSheet()
                }
                .padding(.top, 32)
            }
        }
        .sheetBackground()
        .padding(.horizontal, 16)
    }
}
