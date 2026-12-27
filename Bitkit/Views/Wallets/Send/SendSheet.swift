import BitkitCore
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
    /// Stands under the message.
    let note: String?
    let retryRoute: SendRetryRoute
    let resetRoutingCachesOnRetry: Bool
    let failureType: String
    let paymentRequest: String?
    let routingCacheResetAttempted: Bool
    let incomingPaymentRequestId: PaykitPaymentRequest.ID?
    let isInitialSubscriptionPayment: Bool

    init(
        error: Error,
        retryRoute: SendRetryRoute,
        routingCacheResetAttempted: Bool = false,
        paymentRequest: String? = nil,
        contactPaymentContext: ContactPaymentContext? = nil,
        note: String? = nil
    ) {
        self.note = note
        let shouldResetRoutingCaches = shouldResetRoutingCachesOnRetry(for: error)

        isInitialSubscriptionPayment = contactPaymentContext?.isInitialSubscriptionPayment == true
        message = isInitialSubscriptionPayment
            ? t("subscriptions__first_payment_failed_description")
            : sendFailureMessage(for: error)
        self.retryRoute = retryRoute
        resetRoutingCachesOnRetry = shouldResetRoutingCaches && !routingCacheResetAttempted
        failureType = sendFailureType(for: error)
        self.paymentRequest = paymentRequest
        self.routingCacheResetAttempted = routingCacheResetAttempted
        incomingPaymentRequestId = contactPaymentContext?.incomingPaymentRequest?.id
    }
}

enum SendRoute: Hashable {
    case options
    case contact
    case comingSoon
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
    case pending(
        paymentHash: String?,
        retryRoute: SendRetryRoute,
        paymentRequest: String?,
        paykitPaymentRequestId: PaykitPaymentRequest.ID? = nil
    )
    case onchainPending(OnchainSendPendingContext)
    case sparkWithdrawalPending(SparkWithdrawalAttempt)
    case onchainOperationPending(OnchainSendPendingContext, requestId: PaykitPaymentRequest.ID?)
    case hardwarePending(requestId: PaykitPaymentRequest.ID, walletId: String, transactionId: String, paymentIdentity: String?)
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
    let usdtSend = UsdtSendSession()
    var hasValidatedAfterSync = false
    /// The node started or Savings synced while a recipient step showed, so the target that step goes on to may have
    /// been decided before it, and is validated when it opens.
    var missedValidationOnRecipientStep = false
    /// A QuickPay root that waited behind the sync overlay, which then stays up until the late validation has run.
    var quickPayAwaitsValidation = false
    /// A unified invoice Spending can't pay waits for the first Savings sync before it falls back, with Spending still selected.
    var fallbackAwaitsSavings = false
    /// The first Savings sync found the Spending review unpayable while a screen on top of Confirm showed, so it is
    /// decided again when Confirm shows.
    var rechecksSpendingOnConfirm = false
    /// The send generation and source whose contact payment Confirm has routed, after which a Savings route waits for its sync.
    var settledContactRoute: SettledContactRoute?
    /// The hardware send whose exact preview found no wallet that can fund it before the first Savings sync, so the
    /// Savings wait and its timeout stay for it.
    var unfundableHardwareSend: HardwareSendProbe?
    var incomingPaymentRequest: PaykitPaymentRequest?
    var isSubmittingPayment = false
    /// Confirm screens a running swipe holds; the sheet's drag waits for them too.
    var confirmSwipeHolds = 0
    var isConfirmLocked: Bool {
        confirmSwipeHolds > 0
    }

    /// The sheet can't be dragged away while a swipe runs, nor while a USDT payment is sent, until its result shows.
    var holdsDrag: Bool {
        isConfirmLocked || usdtSend.payment?.isBusy == true
    }

    /// Swipes still running, Confirm shown or not: the sync overlay can replace Confirm while a swipe's authentication
    /// waits, and the swipe then pays from the source it was approved with.
    var runningConfirmSwipes = 0
    /// A source change now would reach a swipe that is still deciding or paying.
    var swipeHoldsSource: Bool {
        confirmSwipeHolds > 0 || runningConfirmSwipes > 0
    }

    var isAmountReviewRequired = false
    var paymentReview: UUID?
    var isReviewingUsdtPayment = false
    var pendingEmbeddedRetryRoute: SendRoute?
    var routingCacheResetAttempted = false
    var syncTimedOut = false
    /// The channel wait timed out for the current target, so a later validation (the first on-chain sync) falls back
    /// without waiting for the channel again.
    var channelWaitExpired = false
    var isResumingAcceptedOrdinarySend = false
    var pinCheckContinuations: [CheckedContinuation<Bool, Never>] = []
    var setupTask: Task<Void, Never>?
    var usdtDetails: String?
    var isSetupPending = true
    var isFallbackFundingPending = false
    var ownedSendStateGeneration: UUID?
    /// The context claimed by the last contact picked in this send, until the picker is shown again.
    var contactSelectionContextID: UUID?
    /// Changes each time the contact picker stops being the top screen, so a contact still resolving from an earlier visit opens nothing.
    var contactPickerVisit = 0
    @ObservationIgnored var feeRateReloadTask: Task<Void, Never>?
    var didStartSetup = false
    var didFinish = false
    var onDismiss: (() -> Void)?
    @ObservationIgnored var hwSend: HwSendCoordinator?
    /// The keypad of this send's Amount step. The sheet keeps it, so the step showing again for the same recipient, such as
    /// after the sync overlay covered it, keeps the amount typed so far.
    @ObservationIgnored private(set) var draftAmountInput: AmountInputViewModel?
    @ObservationIgnored private var draftAmountGeneration: UUID?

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
        if draftAmountGeneration == generation, let draftAmountInput {
            return draftAmountInput
        }
        let input = AmountInputViewModel()
        draftAmountInput = input
        draftAmountGeneration = generation
        return input
    }

    func beginQuickPayRetry() {
        quickPaySession += 1
        quickPayAwaitsValidation = false
        hasValidatedAfterSync = false
    }

    init(initialRoute: SendRoute) {
        rootRoute = initialRoute
    }

    /// The picker visit a contact pick belongs to, or nil when the picker is not the top screen.
    var currentContactPickerVisit: Int? {
        SendSheet.contactPickerVisit(root: rootOverride ?? rootRoute, path: navigationPath, visit: contactPickerVisit)
    }

    /// Ends the picker visit when the picker stops being the top screen. Returns whether the path popped back to the picker.
    func noteContactPickerNavigation(oldPath: [SendRoute], newPath: [SendRoute]) -> Bool {
        let root = rootOverride ?? rootRoute
        if SendSheet.didLeaveContactPicker(root: root, oldPath: oldPath, newPath: newPath) {
            contactPickerVisit &+= 1
        }
        return SendSheet.didReturnToContactPicker(root: root, oldPath: oldPath, newPath: newPath)
    }

    /// Whether Send still holds what this sheet opened with or scanned itself. A link takes Send over while the sheet is open.
    @MainActor
    func ownsSendState(of app: AppViewModel, presentationID: UUID?) -> Bool {
        ownedSendStateGeneration == app.sendStateGeneration ||
            (app.sendStateOwnerID != nil && app.sendStateOwnerID == presentationID)
    }

    /// Releases the context the last picked contact claimed and resets this send's per-payment flags.
    /// Returns whether the selection's leftover state was dropped, so the caller clears the amount, tags and fee state too.
    /// The recorded context is forgotten only after a release or once it no longer is the active context.
    @MainActor
    func releaseContactSelection(app: AppViewModel, presentationID: UUID?, canRelease: Bool) -> Bool {
        guard let contextID = contactSelectionContextID else { return false }
        if app.contactPaymentContext?.id == contextID {
            guard canRelease, app.releaseAbandonedContactSelection(contextID: contextID, ownerID: presentationID) else { return false }
            contactSelectionContextID = nil
        } else {
            contactSelectionContextID = nil
            // The context is already gone; this send's own leftovers are still cleared, another send's and a scan in flight are not.
            guard canRelease, app.contactPaymentContext == nil, !app.isHandlingScannedData,
                  let presentationID, app.sendStateOwnerID == presentationID
            else { return false }
        }
        feeRateReloadTask?.cancel()
        feeRateReloadTask = nil
        ownedSendStateGeneration = app.sendStateGeneration
        isAmountReviewRequired = false
        hasValidatedAfterSync = false
        fallbackAwaitsSavings = false
        rechecksSpendingOnConfirm = false
        missedValidationOnRecipientStep = false
        syncTimedOut = false
        channelWaitExpired = false
        return true
    }
}

struct SendConfig {
    let initialRoute: SendRoute
    let hardwareWalletId: String?
    let preparation: IncomingPaykitPaymentRequestPreparation?
    let onDismiss: (() -> Void)?

    init(
        view: SendRoute = .options,
        hardwareWalletId: String? = nil,
        preparation: IncomingPaykitPaymentRequestPreparation? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        initialRoute = view
        self.hardwareWalletId = hardwareWalletId
        self.preparation = preparation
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
    let preparation: IncomingPaykitPaymentRequestPreparation?

    init(
        presentationID: UUID? = nil,
        state: SendPresentationState? = nil,
        initialRoute: SendRoute = .options,
        hardwareWalletId: String? = nil,
        preparation: IncomingPaykitPaymentRequestPreparation? = nil
    ) {
        self.presentationID = presentationID
        self.state = state ?? SendPresentationState(initialRoute: initialRoute)
        id = presentationID ?? UUID()
        self.initialRoute = initialRoute
        self.hardwareWalletId = hardwareWalletId
        self.preparation = preparation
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
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager
    @Environment(PaykitPaymentRequestManager.self) private var paykitPaymentRequestManager
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(TrezorManager.self) private var trezorManager

    let config: SendSheetItem
    let isEmbedded: Bool
    /// Tells a sheet embedding this flow when the flow holds the drag, as that sheet's own dismiss rule wins.
    var onConfirmLockChange: (Bool) -> Void = { _ in }

    @State private var flow: SendPresentationState
    @State private var hwSend: HwSendCoordinator

    private var isCurrentPresentation: Bool {
        guard let presentationID = config.presentationID else {
            return sheets.activeSheetConfiguration?.id == (isEmbedded ? .subscription : .send)
        }
        return sheets.activeSheetConfiguration?.presentationID == presentationID
    }

    init(config: SendSheetItem, isEmbedded: Bool = false, onConfirmLockChange: @escaping (Bool) -> Void = { _ in }) {
        self.config = config
        self.isEmbedded = isEmbedded
        self.onConfirmLockChange = onConfirmLockChange
        _flow = State(initialValue: config.state)
        let hwSend = config.state.hwSend ?? HwSendCoordinator(walletId: config.hardwareWalletId)
        config.state.hwSend = hwSend
        _hwSend = State(initialValue: hwSend)
    }

    private var currentRoot: SendRoute {
        flow.rootOverride ?? flow.rootRoute
    }

    private var isReviewingPayment: Bool {
        guard isCurrentPresentation, !flow.didFinish, scenePhase != .background,
              config.preparation?.isSuspendedForAppLock != true else { return false }
        switch flow.navigationPath.last ?? currentRoot {
        case .confirm, .pin, .hardwareSign: return true
        case .usdt, .usdtAddress: return flow.isReviewingUsdtPayment
        default: return false
        }
    }

    private func updatePaymentReview(_ reviewing: Bool) {
        if reviewing, flow.paymentReview == nil {
            if !isEmbedded {
                flow.onDismiss = { cleanup() }
            }
            flow.paymentReview = PaykitPaymentActivity.shared.beginReview()
        } else if !reviewing, let paymentReview = flow.paymentReview {
            PaykitPaymentActivity.shared.endReview(paymentReview)
            flow.paymentReview = nil
        }
    }

    private var isPreparingRequest: Bool {
        config.preparation != nil && flow.incomingPaymentRequest == nil
    }

    private var isMissingLnurlPayData: Bool {
        guard app.lnurlPayData == nil, !app.isHandlingScannedData, !flow.isSubmittingPayment else { return false }
        return Self.isLnurlPayRoute(flow.navigationPath.last ?? currentRoot)
    }

    private static func isLnurlPayRoute(_ route: SendRoute) -> Bool {
        route == .lnurlPayAmount || route == .lnurlPayConfirm
    }

    private var shouldDismissUnavailableRequest: Bool {
        guard let request = flow.incomingPaymentRequest else { return false }
        return Self.shouldDismissUnavailableRequest(
            root: currentRoot,
            path: flow.navigationPath,
            isSubmittingPayment: flow.isSubmittingPayment,
            isAvailable: paykitPaymentRequestManager.pendingRequests.contains(where: { $0.id == request.id }) ||
                paykitPaymentRequestManager.isApprovedForPayment(request)
        )
    }

    static func didReturnToContactPicker(root: SendRoute, oldPath: [SendRoute], newPath: [SendRoute]) -> Bool {
        (newPath.last ?? root) == .contact && newPath.count < oldPath.count && oldPath.starts(with: newPath)
    }

    static func didLeaveContactPicker(root: SendRoute, oldPath: [SendRoute], newPath: [SendRoute]) -> Bool {
        (oldPath.last ?? root) == .contact && (newPath.last ?? root) != .contact
    }

    /// The picker visit a contact pick belongs to, or nil when the picker is not the top screen.
    static func contactPickerVisit(root: SendRoute, path: [SendRoute], visit: Int) -> Int? {
        (path.last ?? root) == .contact ? visit : nil
    }

    static func canReleaseContactSelection(
        isCurrentPresentation: Bool,
        didFinish: Bool,
        isSubmittingPayment: Bool,
        isPaymentActive: Bool
    ) -> Bool {
        isCurrentPresentation && !didFinish && !isSubmittingPayment && !isPaymentActive
    }

    /// The loaded rate still fits the next contact when it is the default speed's; a speed picked for the abandoned payment is reloaded.
    static func keepsFeeRateAfterContactRelease(
        selectedSpeed: TransactionSpeed,
        defaultSpeed: TransactionSpeed,
        feeRate: UInt32?,
        feeRateLoadFailed: Bool
    ) -> Bool {
        feeRate != nil && !feeRateLoadFailed && selectedSpeed == defaultSpeed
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

    /// Drops what the last picked contact left behind once the picker is shown again, so the next pick can claim its own context.
    /// Runs when the path pops back to the picker and again before each pick, which covers a release that was refused earlier.
    private func releaseAbandonedContactSelection() {
        let canRelease = Self.canReleaseContactSelection(
            isCurrentPresentation: isCurrentPresentation,
            didFinish: flow.didFinish,
            isSubmittingPayment: flow.isSubmittingPayment,
            isPaymentActive: PaykitPaymentActivity.shared.isActive
        )
        guard flow.releaseContactSelection(app: app, presentationID: config.presentationID, canRelease: canRelease) else { return }
        tagManager.clearSelectedTags()

        let defaultSpeed = settings.defaultTransactionSpeed
        let feeRate = wallet.selectedFeeRateSatsPerVByte
        let keepsFeeRate = Self.keepsFeeRateAfterContactRelease(
            selectedSpeed: wallet.selectedSpeed,
            defaultSpeed: defaultSpeed,
            feeRate: feeRate,
            feeRateLoadFailed: wallet.feeRateLoadFailed
        )
        wallet.resetSendState(speed: defaultSpeed)
        if keepsFeeRate {
            wallet.selectedFeeRateSatsPerVByte = feeRate
            return
        }
        // The reset cleared the rate and setup does not run again, so Confirm would wait for it forever.
        let presentationID = config.presentationID
        func canApply() -> Bool {
            Self.canApplyReloadedFeeRate(
                ownsSend: isCurrentPresentation && !flow.didFinish && app.sendStateOwnerID == presentationID,
                selectedSpeed: wallet.selectedSpeed,
                defaultSpeed: defaultSpeed,
                feeRate: wallet.selectedFeeRateSatsPerVByte,
                isSubmittingPayment: flow.isSubmittingPayment || PaykitPaymentActivity.shared.isActive
            )
        }
        flow.feeRateReloadTask = Task {
            do {
                try await wallet.loadFeeRateWithRetry(speed: defaultSpeed, fetch: {
                    try await wallet.setFeeRate(speed: $0, isCurrentSend: canApply)
                })
            } catch is CancellationError {
                return
            } catch {
                Logger.error("Failed to reload the fee rate after a contact change: \(error)", context: "SendSheet")
            }
        }
    }

    static func shouldDismissUnavailableRequest(root: SendRoute, path: [SendRoute], isSubmittingPayment: Bool, isAvailable: Bool) -> Bool {
        guard !isAvailable, !isSubmittingPayment else { return false }
        switch path.last ?? root {
        case .confirm, .lnurlPayConfirm, .amount, .utxoSelection, .feeRate, .feeCustom, .tag, .pin:
            return true
        default:
            return false
        }
    }

    /// How long the sync overlay may wait for channels to become usable before falling back
    private static let syncTimeoutSeconds: TimeInterval = 20

    /// Show sync overlay when node is not ready for payments
    /// For lightning: need node running AND at least one usable channel (peer connected).
    /// If there are no channels at all, we should NOT wait behind the sync UI – that's a capacity issue, not a sync issue.
    /// For onchain: only need node running.
    private var shouldShowSyncOverlay: Bool {
        if isPreparingRequest || hwSend.isActive || flow.isResumingAcceptedOrdinarySend || app.paykitUsesUsdt ||
            (app.contactPaymentPicksSource && currentRoot == .amount && flow.navigationPath.isEmpty)
        {
            return false
        }
        let route = flow.navigationPath.last ?? currentRoot
        // A Spark payment can be submitted before the node runs, and its balance then no longer covers it
        if !Self.reviewsBitcoinTarget(route) || hasSubmittedPayment {
            return false
        }
        // QuickPay pays as it appears, which comes before the node-start validation can pick another route
        if Self.holdsQuickPay(
            route: route,
            awaitsValidation: flow.quickPayAwaitsValidation,
            hasValidated: flow.hasValidatedAfterSync,
            sparkCanPay: sparkCanPayScannedInvoice
        ) {
            return true
        }
        if Self.holdsConfirmForSavingsFallback(
            route: route,
            fallbackAwaitsSavings: flow.fallbackAwaitsSavings,
            hasSynced: wallet.hasSyncedOnchainSinceStart,
            sparkCanPay: sparkCanPayScannedInvoice,
            channelsCanPay: channelsCanPayScannedInvoice,
            hardwareCovers: Self.hardwareCovers(
                amountSats: nil,
                invoiceAmountSats: app.scannedOnchainInvoice?.amountSatoshis,
                hardwareFundingSats: hwWalletManager.maximumFundingBalanceSats
            )
        ) {
            return true
        }

        // Spark receives a withdrawal without the node, as the standalone scanner does
        let spark = SparkManager.shared
        if Self.sparkReceivesWithdraw(route: route, withdraw: app.lnurlWithdrawData, isRailReady: spark.isReady && !spark.isExiting) {
            return false
        }

        let isLightningPayment = Self.isLightningPayment(
            hasLightningInvoice: app.scannedLightningInvoice != nil,
            hasLnurlPay: app.lnurlPayData != nil,
            hasOnchainInvoice: app.scannedOnchainInvoice != nil,
            paysFromSpending: app.selectedWalletToPayFrom == .lightning
        )
        if waitsForSavingsSync(route: route, isLightningPayment: isLightningPayment) {
            return true
        }
        return Self.waitsForNode(
            isNodeRunning: wallet.nodeLifecycleState == .running,
            isLightningPayment: isLightningPayment,
            hasAnyChannels: (wallet.channels?.isEmpty == false) || wallet.channelCount > 0,
            hasUsableChannels: wallet.hasUsableChannels,
            sparkCanPay: sparkCanPayScannedInvoice || (route == .amount && sparkTakesScannedAmount)
        )
    }

    /// Only a scan in flight decided its target before the node start or sync. A target left on a recipient step was
    /// abandoned with Back, and a later route (a USDT address) must not validate it.
    static func notesMissedValidation(route: SendRoute, isScanInFlight: Bool) -> Bool {
        isRecipientStep(route) && isScanInFlight
    }

    /// A node start or Savings sync that landed on a recipient step is validated once the payer leaves it for a target.
    static func validatesOnLeavingRecipientStep(missedValidation: Bool, route: SendRoute) -> Bool {
        missedValidation && reviewsBitcoinTarget(route)
    }

    /// The steps before a payment is decoded: choosing, scanning or typing a recipient. Nothing there needs the node,
    /// and a Lightning invoice Spark can pay must get through them, so the sync overlay waits for the next step.
    /// Whether the route shows the scanned Bitcoin target. A standalone USDT form does not, though an abandoned Bitcoin
    /// target can remain in app state behind it, so neither the sync wait nor a deferred validation applies there.
    static func reviewsBitcoinTarget(_ route: SendRoute) -> Bool {
        switch route {
        case .usdt, .usdtAddress: return false
        default: return !isRecipientStep(route)
        }
    }

    /// A withdrawal has no outgoing invoice. When Spark can receive it, its steps need no node.
    static func sparkReceivesWithdraw(route: SendRoute, withdraw: LnurlWithdrawData?, isRailReady: Bool) -> Bool {
        switch route {
        case .lnurlWithdrawAmount, .lnurlWithdrawConfirm:
            guard let withdraw else { return false }
            return AppViewModel.isWithdrawReceivedOnRail(withdraw, isRailReady: isRailReady)
        default:
            return false
        }
    }

    static func isRecipientStep(_ route: SendRoute) -> Bool {
        switch route {
        case .options, .contact, .manual, .comingSoon: return true
        default: return false
        }
    }

    /// This sheet's current QuickPay attempt, as the payment coordinator tracks it.
    private var quickPaySessionID: QuickPayPaymentCoordinator.SessionID {
        QuickPayPaymentCoordinator.SessionID(
            presentationID: flow.quickPayPresentationID,
            sendStateGeneration: app.sendStateGeneration,
            attempt: flow.quickPaySession
        )
    }

    /// Whether this send was already submitted, so a late node start must not validate it again.
    private var hasSubmittedPayment: Bool {
        flow.didFinish || flow.isSubmittingPayment || PaykitPaymentActivity.shared.isActive || Self.isPastSubmission(
            flow.navigationPath.last ?? currentRoot,
            quickPayStarted: Self.hasQuickPayStarted(
                sessionID: quickPaySessionID,
                paymentHash: app.scannedLightningInvoice?.paymentHash.hex ?? ""
            )
        )
    }

    /// A rescan of a payment QuickPay already tracks was submitted before, so no hold or late validation may hide its
    /// status.
    static func hasQuickPayStarted(
        sessionID: QuickPayPaymentCoordinator.SessionID,
        paymentHash: String,
        coordinator: QuickPayPaymentCoordinator? = nil
    ) -> Bool {
        let coordinator = coordinator ?? .shared
        return coordinator.isAttached(to: sessionID) || coordinator.hasOpen(paymentHash)
    }

    /// Savings Confirm has no coins or fee to approve before the wallet's first on-chain sync ever, so it waits behind the
    /// overlay, which shows Connection issues if that sync stalls. A wallet synced on an earlier run estimates from its
    /// stored coins, and a send swiped before this run's sync ends waits for it in the service.
    /// A contact payment is excluded until Confirm, which picks its funding source, has routed it: Spark may pay it
    /// without Savings. One left on Savings then waits like any other.
    /// So is a payer with a funded hardware wallet, which Confirm's From selects without the software sync; the swipe
    /// still waits for that sync while software Savings pays.
    static func waitsForSavingsSync(
        route: SendRoute,
        paysFromSavings: Bool,
        hasSavingsHistory: Bool,
        isContactPayment: Bool = false,
        hasHardwareFunding: Bool = false
    ) -> Bool {
        route == .confirm && paysFromSavings && !hasSavingsHistory && !isContactPayment && !hasHardwareFunding
    }

    /// Whether Confirm can estimate from the wallet's stored coins before this run's sync: they must exist and cover the
    /// amount, since a deposit that landed while the app was closed shows only after the sync.
    static func storedCoinsCover(hasSavingsHistory: Bool, hasSyncedOnchain: Bool, amountSats: UInt64, storedBalanceSats: UInt64) -> Bool {
        hasSavingsHistory
            && !defersSavingsRefusal(invoiceAmount: amountSats, onchainBalance: storedBalanceSats, hasSyncedOnchain: hasSyncedOnchain)
    }

    /// The smallest fee a hardware send composes: one native SegWit input and one native SegWit output, with no change,
    /// at 1 sat/vbyte (110 vbytes, as the hardware compose sizes it). A lower bound only, so From is never hidden from a
    /// wallet the exact hardware preview can pay.
    static let minimalHardwareSendFeeSats: UInt64 = 110

    /// Only a hardware wallet that can pay the send and at least the smallest fee is a way out of the software Savings
    /// wait; the hardware preview on Confirm decides the real fee. Before Confirm has seeded the amount from a fixed
    /// invoice, the invoice's own amount is the send's.
    static func hardwareCovers(amountSats: UInt64?, invoiceAmountSats: UInt64?, hardwareFundingSats: UInt64) -> Bool {
        let amount = amountSats ?? invoiceAmountSats ?? 0
        // Subtract rather than add: a scanned amount can sit at UInt64's bound, and adding the fee would trap
        return amount > 0 && hardwareFundingSats >= amount && hardwareFundingSats - amount >= minimalHardwareSendFeeSats
    }

    /// A contact payment is settled only for the source Confirm routed it on; selecting another source unsettles it until
    /// that source's route settles too.
    static func contactRoutePending(
        hasContactPayment: Bool,
        settled: SettledContactRoute?,
        generation: UUID,
        source: WalletType
    ) -> Bool {
        hasContactPayment && settled != SettledContactRoute(generation: generation, source: source)
    }

    static func isActiveQuickPayRoute(path: [SendRoute], root: SendRoute) -> Bool {
        (path.last ?? root) == .quickpay
    }

    static func holdsQuickPayForValidation(_ result: PaymentValidationResult, route: SendRoute) -> Bool {
        route == .quickpay && result == .waiting
    }

    static func holdsPushedQuickPay(isWaiting: Bool, missedValidation: Bool) -> Bool {
        isWaiting || missedValidation
    }

    /// Spark becoming ready can pay it without the node, so it releases the hold like the validation would.
    static func holdsQuickPay(route: SendRoute, awaitsValidation: Bool, hasValidated: Bool, sparkCanPay: Bool) -> Bool {
        route == .quickpay && awaitsValidation && !hasValidated && !sparkCanPay
    }

    /// An unsubmitted Spending review of a unified invoice that neither the usable channels nor Spark can pay any
    /// more. However it was validated before the first Savings sync, the sync decides it again.
    static func spendingReviewLostCover(
        isUnified: Bool, paysFromSpending: Bool, channelsCanPay: Bool, sparkCanPay: Bool, hasSubmitted: Bool
    ) -> Bool {
        isUnified && paysFromSpending && !channelsCanPay && !sparkCanPay && !hasSubmitted
    }

    enum SpendingRecheck: Equatable {
        case now
        case onConfirm
        case none
    }

    /// The sync timeout runs for a review not yet validated, one validated before the first Savings sync, one whose
    /// recheck waits for a Confirm the overlay hides, and a validated Spending review whose channels dropped later.
    static func timeoutRuns(
        hasValidatedAfterSync: Bool,
        hasSyncedOnchain: Bool,
        rechecksSpendingOnConfirm: Bool,
        spendingLostCover: Bool = false
    ) -> Bool {
        !hasValidatedAfterSync || !hasSyncedOnchain || rechecksSpendingOnConfirm || spendingLostCover
    }

    /// A timeout for a Spending review that lost its cover while a swipe waits on its warning or authentication leaves the
    /// source alone until the swipe ends.
    static func timeoutDefersToSwipe(spendingLostCover: Bool, isConfirmLocked: Bool) -> Bool {
        spendingLostCover && isConfirmLocked
    }

    enum FirstSyncStep: Equatable {
        case validate, deferToConfirm, fallBack, none
    }

    /// What the first Savings sync does with the review. A Spending review that lost its cover under a screen on top of
    /// Confirm, or under a running swipe, waits for Confirm whether or not it was validated, so nothing re-routes that
    /// screen. Otherwise a lost cover is decided at once, and a review not yet validated is validated now.
    /// When the channel wait has already timed out and its overlay hides the screen, the fallback runs at once instead.
    static func firstSyncStep(
        lostCover: Bool,
        recheck: SpendingRecheck,
        hasValidatedAfterSync: Bool,
        overlayHidesExpiredWait: Bool = false,
        isConfirmLocked: Bool = false
    ) -> FirstSyncStep {
        if lostCover {
            switch recheck {
            case .now: return .validate
            // A running swipe keeps its source until it pays or is cancelled; its release runs the recheck on Confirm
            case .onConfirm: return overlayHidesExpiredWait && !isConfirmLocked ? .fallBack : .deferToConfirm
            case .none: break
            }
        }
        return hasValidatedAfterSync ? .none : .validate
    }

    /// When the review is decided again: at once on an idle Confirm; once Confirm shows again from a screen on top of
    /// it, or once a swipe still waiting on its warning or authentication ends without paying.
    static func spendingRecheck(root: SendRoute, path: [SendRoute], isConfirmLocked: Bool = false) -> SpendingRecheck {
        let route = path.last ?? root
        if route == .confirm {
            return isConfirmLocked ? .onConfirm : .now
        }
        switch route {
        // A PIN the payer cancels returns to Confirm; one they approve pays, which leaves the review alone
        case .tag, .feeRate, .feeCustom, .utxoSelection, .pin:
            return (root == .confirm || path.contains(.confirm)) ? .onConfirm : .none
        default:
            return .none
        }
    }

    /// Runs a recheck the first Savings sync left for Confirm, once Confirm shows idle with the node running. A swipe that
    /// paid meanwhile is submitted, so the recheck leaves it alone.
    /// A running swipe pays from the source it was approved with, so a channel or node change under it waits for the swipe
    /// to end and is rechecked then.
    private func validateUnlessSwipeHoldsSource() {
        if flow.swipeHoldsSource {
            flow.rechecksSpendingOnConfirm = true
        } else {
            validatePaymentAfterSync()
        }
    }

    private func runDeferredSpendingRecheck() {
        guard flow.rechecksSpendingOnConfirm, (flow.navigationPath.last ?? currentRoot) == .confirm, !flow.swipeHoldsSource,
              !isPreparingRequest, app.hasSendPaymentTarget, wallet.nodeLifecycleState == .running else { return }
        flow.rechecksSpendingOnConfirm = false
        if spendingReviewLostCover {
            flow.hasValidatedAfterSync = false
            validatePaymentAfterSync(ignoreChannelWait: flow.channelWaitExpired)
        } else if spendingLostCoverForTimeout {
            if !syncTimeoutPhase.isActive, wallet.hasUsableChannels {
                // A channel came back under the swipe: the capacity check it deferred runs now, as it would have
                // without the swipe, and reports a Lightning target the channels cannot pay
                flow.hasValidatedAfterSync = false
                validatePaymentAfterSync(ignoreChannelWait: flow.channelWaitExpired)
            } else if flow.channelWaitExpired, syncTimeoutPhase.isActive {
                // A Lightning target with no Savings fallback: the wait the swipe held has expired, so it ends now
                flow.hasValidatedAfterSync = false
                handleSyncTimeout()
            }
        }
    }

    /// Any Spending review whose channels and Spark can no longer pay it, a Lightning-only invoice, LNURL Pay and a
    /// contact's invoice included: its new channel wait still times out, and the timeout decides whether the target has
    /// a Savings fallback or shows Connection issues.
    private var spendingLostCoverForTimeout: Bool {
        Self.spendingReviewLostCover(
            isUnified: app.scannedLightningInvoice != nil || app.lnurlPayData != nil,
            paysFromSpending: app.selectedWalletToPayFrom == .lightning,
            channelsCanPay: channelsCanPayScannedInvoice,
            sparkCanPay: sparkCanPayScannedInvoice,
            hasSubmitted: hasSubmittedPayment
        )
    }

    private var spendingReviewLostCover: Bool {
        Self.spendingReviewLostCover(
            isUnified: app.scannedLightningInvoice != nil && app.scannedOnchainInvoice != nil && app.contactPaymentContext == nil,
            paysFromSpending: app.selectedWalletToPayFrom == .lightning,
            channelsCanPay: channelsCanPayScannedInvoice,
            sparkCanPay: sparkCanPayScannedInvoice,
            hasSubmitted: hasSubmittedPayment
        )
    }

    /// Confirm would offer a Spending payment that can't succeed while the fallback to Savings waits for its first sync.
    /// Spark, a hardware wallet or another channel, whose balances can arrive later, is a way to pay without that sync.
    static func holdsConfirmForSavingsFallback(
        route: SendRoute, fallbackAwaitsSavings: Bool, hasSynced: Bool, sparkCanPay: Bool, channelsCanPay: Bool, hardwareCovers: Bool
    ) -> Bool {
        route == .confirm && fallbackAwaitsSavings && !hasSynced && !sparkCanPay && !channelsCanPay && !hardwareCovers
    }

    /// The routes after a payment was submitted, which a late validation must not navigate away from. QuickPay waits
    /// behind the sync overlay and pays only once it shows, so until then its send is not submitted.
    static func isPastSubmission(_ route: SendRoute, quickPayStarted: Bool) -> Bool {
        route == .quickpay ? quickPayStarted : isPastReview(route)
    }

    static func isPastReview(_ route: SendRoute) -> Bool {
        switch route {
        case .pending, .onchainPending, .sparkWithdrawalPending, .onchainOperationPending, .hardwarePending,
             .success, .recoveredSuccess, .failure, .quickpay, .lnurlWithdrawFailure:
            return true
        default:
            return false
        }
    }

    /// An amountless Lightning invoice's amount can be entered without the node when Spark can send, since an amount
    /// within its balance pays without channels. An LNURL payment still waits for the node.
    private var sparkTakesScannedAmount: Bool {
        guard let invoice = app.scannedLightningInvoice, app.lnurlPayData == nil else { return false }
        let paysLightning = app.scannedOnchainInvoice == nil || app.selectedWalletToPayFrom == .lightning
        let spark = SparkManager.shared
        return paysLightning && Self.sparkTakesAmount(
            invoiceSats: invoice.amountSatoshis, isReady: spark.isReady && !spark.isExiting, balanceSats: spark.balanceSats
        )
    }

    static func sparkTakesAmount(invoiceSats: UInt64, isReady: Bool, balanceSats: UInt64) -> Bool {
        invoiceSats == 0 && isReady && ChannelFreeRailFees.sendableSats(balanceSats: balanceSats) > 0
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
        guard Self.spendingPays(
            hasOnchainInvoice: app.scannedOnchainInvoice != nil,
            paysFromSpending: app.selectedWalletToPayFrom == .lightning
        ) else { return false }
        let spark = SparkManager.shared
        let amountSats = Self.sparkAdmissionAmount(
            invoiceSats: app.scannedLightningInvoice?.amountSatoshis ?? 0,
            enteredSats: wallet.sendAmountSats
        )
        return !spark.isExiting && Self.sparkCanPay(amountSats: amountSats, isReady: spark.isReady, balanceSats: spark.balanceSats)
    }

    private var channelsCanPayScannedInvoice: Bool {
        LightningService.channelsCover(
            amountSats: Self.deferredLightningAmount(
                requested: nil,
                invoiceSats: app.scannedLightningInvoice?.amountSatoshis ?? 0,
                enteredSats: wallet.sendAmountSats
            ),
            channels: wallet.channels ?? []
        )
    }

    /// Spark only pays when Spending does: a unified invoice switched to Savings keeps its Lightning invoice, so Savings
    /// still waits for the node, as `sparkTakesScannedAmount` does.
    static func spendingPays(hasOnchainInvoice: Bool, paysFromSpending: Bool) -> Bool {
        !hasOnchainInvoice || paysFromSpending
    }

    /// A unified invoice, or a contact's LNURL beside an on-chain endpoint, switched to Savings keeps its Lightning
    /// target but pays on-chain, so it waits only for the node, never for a channel.
    static func isLightningPayment(
        hasLightningInvoice: Bool,
        hasLnurlPay: Bool,
        hasOnchainInvoice: Bool,
        paysFromSpending: Bool
    ) -> Bool {
        let targetPaysLightning = (hasLightningInvoice || hasLnurlPay) && spendingPays(
            hasOnchainInvoice: hasOnchainInvoice,
            paysFromSpending: paysFromSpending
        )
        return targetPaysLightning || paysFromSpending
    }

    /// A fixed invoice pays its own amount; an entered amount, which can be left from an earlier recipient, counts only
    /// for an amountless one.
    static func sparkAdmissionAmount(invoiceSats: UInt64, enteredSats: UInt64?) -> UInt64 {
        invoiceSats > 0 ? invoiceSats : enteredSats ?? 0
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
        /// A new target restarts the window
        let sendGeneration: UUID
    }

    private var syncTimeoutPhase: SyncTimeoutPhase {
        SyncTimeoutPhase(
            isActive: shouldShowSyncOverlay && network.isConnected,
            isNodeRunning: wallet.nodeLifecycleState == .running,
            sendGeneration: app.sendStateGeneration
        )
    }

    var body: some View {
        Group {
            if isEmbedded {
                content
            } else {
                Sheet(id: .send, data: config) {
                    content
                }
            }
        }
        .animation(.easeInOut(duration: 0.3), value: shouldShowSyncOverlay)
        .interactiveDismissDisabled(!hwSend.canLeave || flow.holdsDrag)
        .onChange(of: flow.swipeHoldsSource) { _, holds in
            // A swipe that ended under the overlay without paying hands its pending recheck back to Confirm
            if !holds {
                runDeferredSpendingRecheck()
            }
        }
        .onChange(of: flow.holdsDrag) { _, holds in
            onConfirmLockChange(holds)
        }
        .onChange(of: flow.isConfirmLocked) {
            runDeferredSpendingRecheck()
        }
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
            isEnabled: !isPreparingRequest && !flow.isResumingAcceptedOrdinarySend
        )
        .onChange(of: shouldDismissUnavailableRequest) { _, shouldDismiss in
            guard shouldDismiss else { return }
            sheets.hideSheetIfActive(isEmbedded ? .subscription : .send, reason: "Incoming payment request is no longer available")
        }
        .onChange(of: isReviewingPayment, initial: true) { _, reviewing in
            updatePaymentReview(reviewing)
        }
        .onChange(of: isMissingLnurlPayData, initial: true) { _, isMissing in
            guard isMissing, isCurrentPresentation else { return }
            exitMissingLnurlPayment()
        }
        .onChange(of: shouldShowSyncOverlay, initial: true) { _, isShowing in
            Logger.debug("shouldShowSyncOverlay: \(isShowing) (node: \(wallet.nodeLifecycleState))", context: "SendSheet")
            if isShowing, (flow.navigationPath.last ?? currentRoot) == .quickpay {
                flow.quickPayAwaitsValidation = true
            }
        }
        .onChange(of: flow.navigationPath) { oldPath, newPath in
            runDeferredSpendingRecheck()
            if flow.noteContactPickerNavigation(oldPath: oldPath, newPath: newPath) {
                releaseAbandonedContactSelection()
            }
            if Self.validatesOnLeavingRecipientStep(
                missedValidation: flow.missedValidationOnRecipientStep,
                route: newPath.last ?? currentRoot
            ) {
                flow.missedValidationOnRecipientStep = false
                guard !isPreparingRequest, app.hasSendPaymentTarget, wallet.nodeLifecycleState == .running,
                      !flow.hasValidatedAfterSync, !hasSubmittedPayment else { return }
                let result = validatePaymentAfterSync(ignoreChannelWait: flow.channelWaitExpired)
                // A Savings fallback waiting for the first sync keeps the pushed QuickPay behind the overlay until then
                if Self.holdsQuickPayForValidation(result, route: newPath.last ?? currentRoot) {
                    flow.quickPayAwaitsValidation = true
                }
            }
        }
        .onChange(of: app.sendStateGeneration) {
            // External links can decode while this sheet is still open; only adopt our own scans.
            if isCurrentPresentation, let ownerID = app.sendStateOwnerID, ownerID == config.presentationID {
                flow.ownedSendStateGeneration = app.sendStateGeneration
                // A new target gets its own deferred validation, channel timeout and QuickPay hold, not the previous
                // target's
                flow.hasValidatedAfterSync = false
                flow.fallbackAwaitsSavings = false
                flow.rechecksSpendingOnConfirm = false
                flow.channelWaitExpired = false
                flow.quickPayAwaitsValidation = false
            }
        }
        .task(id: config.preparation?.resolvedRoute) {
            if let preparation = config.preparation {
                guard let route = preparation.resolvedRoute,
                      preparation.ownsResolvedContext(session: pubkyProfile.currentSession, app: app, sheets: sheets)
                else { return }
                preparation.isSuspendedForAppLock = false
                flow.rootRoute = route
            }
            setUpSend()
        }
        .onChange(of: wallet.nodeLifecycleState) { _, state in
            runDeferredSpendingRecheck()
            // A scan in flight has cleared the previous target and not yet set its own, so the miss is noted first.
            if state == .running, Self.notesMissedValidation(
                route: flow.navigationPath.last ?? currentRoot,
                isScanInFlight: app.isHandlingScannedData
            ) {
                flow.missedValidationOnRecipientStep = true
            }
            guard !isPreparingRequest else { return }
            // When the node becomes running and we have a scanned invoice, run deferred validation.
            // This covers:
            // - Pure onchain invoices (node was not running at scan time)
            // - Unified invoices where we may need to fall back from lightning to onchain
            // Lightning-first flows where the node was already running are handled in AppViewModel.
            let hasScannedInvoice = app.scannedLightningInvoice != nil
                || app.scannedOnchainInvoice != nil
                || app.lnurlPayData != nil
            guard hasScannedInvoice else { return }

            // Spark can pay before the node runs, so a send may already be paying or settled when it starts
            guard !hasSubmittedPayment else { return }

            // A target the payer went Back from is no longer being reviewed, so it can neither open nor close anything.
            if state == .running, !flow.hasValidatedAfterSync, Self.reviewsBitcoinTarget(flow.navigationPath.last ?? currentRoot) {
                validateUnlessSwipeHoldsSource()
            }
        }
        .onChange(of: wallet.hasSyncedOnchainSinceStart) { _, hasSynced in
            // A Savings refusal deferred until the on-chain sync is decided now
            // A target the payer went Back from is no longer being reviewed, so it can neither open nor close anything.
            guard hasSynced else { return }
            // A scan or Manual Continue in flight decided its target before this sync, and has cleared the previous
            // target meanwhile, so the miss is noted before the target checks and validated when the target opens.
            guard !Self.isRecipientStep(flow.navigationPath.last ?? currentRoot) else {
                if Self.notesMissedValidation(route: flow.navigationPath.last ?? currentRoot, isScanInFlight: app.isHandlingScannedData) {
                    flow.missedValidationOnRecipientStep = true
                }
                return
            }
            let route = flow.navigationPath.last ?? currentRoot
            // A Spending review validated before this sync on channels that have since gone is decided as if it had
            // waited. Clearing the validation also lets a wait for the channels time out into Savings.
            let step = Self.firstSyncStep(
                lostCover: spendingReviewLostCover,
                recheck: Self.spendingRecheck(root: currentRoot, path: flow.navigationPath, isConfirmLocked: flow.swipeHoldsSource),
                hasValidatedAfterSync: flow.hasValidatedAfterSync,
                overlayHidesExpiredWait: flow.channelWaitExpired && shouldShowSyncOverlay,
                isConfirmLocked: flow.swipeHoldsSource
            )
            switch step {
            case .fallBack:
                // The timeout already ran and the overlay hides the way back to Confirm, so nothing would run it later
                flow.hasValidatedAfterSync = false
                handleSyncTimeout()
                return
            case .deferToConfirm:
                flow.rechecksSpendingOnConfirm = true
                return
            case .none:
                return
            case .validate:
                flow.hasValidatedAfterSync = false
            }
            guard Self.reviewsBitcoinTarget(route), !isPreparingRequest,
                  app.hasSendPaymentTarget, wallet.nodeLifecycleState == .running, !hasSubmittedPayment else { return }
            validatePaymentAfterSync(ignoreChannelWait: flow.channelWaitExpired)
        }
        .onChange(of: wallet.hasUsableChannels) { _, hasUsable in
            guard !isPreparingRequest else { return }
            // Only validate if channels just became usable and we have a scanned invoice
            // (Validation already happened in AppViewModel if channels were already usable)
            guard app.hasSendPaymentTarget else { return }

            // A unified invoice switched to Savings pays on-chain: a channel coming up must not revalidate its Lightning
            // target, which could replace the open Savings review with Amount.
            let isLightningPayment = Self.isLightningPayment(
                hasLightningInvoice: app.scannedLightningInvoice != nil,
                hasLnurlPay: app.lnurlPayData != nil,
                hasOnchainInvoice: app.scannedOnchainInvoice != nil,
                paysFromSpending: app.selectedWalletToPayFrom == .lightning
            )

            // A target the payer went Back from is no longer being reviewed, so it can neither open nor close anything.
            if isLightningPayment, hasUsable, wallet.nodeLifecycleState == .running, !flow.hasValidatedAfterSync,
               !hasSubmittedPayment, Self.reviewsBitcoinTarget(flow.navigationPath.last ?? currentRoot)
            {
                validateUnlessSwipeHoldsSource()
            }
        }
        .onChange(of: flow.fallbackAwaitsSavings && channelsCanPayScannedInvoice) { _, isReleased in
            // Another channel can make the invoice payable while `hasUsableChannels` stays true. Validating it here keeps
            // the first Savings sync from deciding it again under the payer's review.
            guard isReleased, Self.reviewsBitcoinTarget(flow.navigationPath.last ?? currentRoot), !isPreparingRequest,
                  app.hasSendPaymentTarget, wallet.nodeLifecycleState == .running,
                  !flow.hasValidatedAfterSync, !hasSubmittedPayment else { return }
            validatePaymentAfterSync(ignoreChannelWait: flow.channelWaitExpired)
        }
        .task(id: hardwareSendProbe) {
            guard let probe = hardwareSendProbe else { return }
            await previewHardwareSend(probe)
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
            // A validated send still waiting for its first Savings sync times out too
            guard !Task.isCancelled, syncTimeoutPhase.isActive,
                  Self.timeoutRuns(
                      hasValidatedAfterSync: flow.hasValidatedAfterSync,
                      hasSyncedOnchain: wallet.hasSyncedOnchainSinceStart,
                      rechecksSpendingOnConfirm: flow.rechecksSpendingOnConfirm,
                      spendingLostCover: spendingLostCoverForTimeout
                  )
            else { return }
            if Self.timeoutDefersToSwipe(spendingLostCover: spendingLostCoverForTimeout, isConfirmLocked: flow.swipeHoldsSource) {
                // The swipe keeps the source it was approved with. Its release without paying rechecks Confirm, and the
                // expired wait sends that recheck straight to Savings for a fresh review.
                flow.channelWaitExpired = true
                flow.rechecksSpendingOnConfirm = true
                return
            }
            // The overlay hides the screen on top of Confirm, so the recheck waiting for Confirm runs as the timeout
            flow.rechecksSpendingOnConfirm = false
            if spendingLostCoverForTimeout {
                // Channels that validated this review have dropped since, so it is decided again as a new wait
                flow.hasValidatedAfterSync = false
            }

            handleSyncTimeout()
        }
        .onDisappear(perform: cleanup)
    }

    @ViewBuilder
    private var content: some View {
        if isPreparingRequest, config.preparation?.request == nil {
            Color.clear
        } else if shouldShowSyncOverlay {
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

    private var ownsSendState: Bool {
        flow.ownsSendState(of: app, presentationID: config.presentationID)
    }

    private func cleanup() {
        // Content recreation keeps the presentation, its setup and its payment operation alive.
        guard isEmbedded || !isCurrentPresentation || config.preparation?.isSuspendedForAppLock == true,
              !flow.didFinish else { return }
        flow.feeRateReloadTask?.cancel()
        flow.feeRateReloadTask = nil
        updatePaymentReview(false)
        let retainsReview = config.preparation?.retainReviewOnAppLock(
            root: currentRoot,
            path: flow.navigationPath,
            isSubmittingPayment: flow.isSubmittingPayment || PaykitPaymentActivity.shared.isActive,
            isHardwarePayment: hwSend.isActive,
            session: pubkyProfile.currentSession,
            app: app,
            sheets: sheets
        ) == true
        if !isEmbedded, isCurrentPresentation, !retainsReview {
            return
        }
        flow.setupTask?.cancel()
        flow.setupTask = nil
        if retainsReview {
            flow.didStartSetup = false
            flow.isSetupPending = true
            flow.rootOverride = nil
            flow.navigationPath = []
            resolvePinCheck(false)
            return
        }
        flow.didFinish = true
        flow.onDismiss = nil
        config.preparation?.isSuspendedForAppLock = false
        hwSend.cancel()
        if isPreparingRequest {
            return
        }
        // The reset's owner is available synchronously, even before SwiftUI delivers onChange.
        if let request = flow.incomingPaymentRequest ?? (ownsSendState ? app.contactPaymentContext?.incomingPaymentRequest : nil) {
            Task { await paykitPaymentRequestManager.finishPayment(request) }
        }
        flow.incomingPaymentRequest = nil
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
        if !isEmbedded {
            flow.onDismiss = { cleanup() }
        }
        wallet.resetSendState(speed: settings.defaultTransactionSpeed)
        if let walletId = config.hardwareWalletId {
            let balance = hwWalletManager.fundingBalance(walletId: walletId)
            let reserve = HwFundingSigner.feeReserve(
                balanceSats: balance,
                satsPerVByte: wallet.selectedFeeRateSatsPerVByte.map(UInt64.init)
            )
            hwSend.seedAvailable(walletId: walletId, availableSats: balance > reserve ? balance - reserve : 0)
        }
        // Prepared requests bind after resolution. Embedded presentations bind on first setup.
        let canUsePayment = config.preparation != nil || flow.ownedSendStateGeneration == nil || ownsSendState
        let request = app.contactPaymentContext?.incomingPaymentRequest
        if canUsePayment, let request {
            if !tagManager.consumePreservedTags(for: request.id) {
                tagManager.clearSelectedTags()
            }
            guard paykitPaymentRequestManager.markPresentedIfPending(request) else {
                app.resetSendState(ownerID: config.presentationID)
                sheets.hideSheetIfActive(isEmbedded ? .subscription : .send, reason: "Incoming payment request is no longer available")
                return
            }
            if PaykitSubscriptionNotificationTargetStore.load()?.matches(request) == true {
                PaykitSubscriptionNotificationTargetStore.clear()
            }
            let payment = try? request.payment(
                using: app.paykitPaymentMethod,
                quoteId: app.paykitPaymentTerms?.quoteId
            )
            wallet.sendAmountSats = payment?.amount.asset == .btc ? payment?.amount.atomic : nil
            flow.incomingPaymentRequest = request
        } else if request == nil {
            tagManager.clearSelectedTags()
        }
        flow.hasValidatedAfterSync = false
        flow.fallbackAwaitsSavings = false
        flow.rechecksSpendingOnConfirm = false
        flow.quickPayAwaitsValidation = false
        // This runs after the overlay's first change, so a QuickPay opened while the node syncs is caught here
        flow.quickPayAwaitsValidation = (flow.navigationPath.last ?? currentRoot) == .quickpay && shouldShowSyncOverlay
        flow.syncTimedOut = false
        flow.channelWaitExpired = false
        if canUsePayment {
            if currentRoot == .options, flow.ownedSendStateGeneration == nil {
                app.resetSendState(ownerID: config.presentationID)
            }
            flow.ownedSendStateGeneration = app.sendStateGeneration
        }
        flow.setupTask?.cancel()
        flow.isSetupPending = true
        flow.setupTask = Task {
            defer {
                if !Task.isCancelled {
                    flow.isSetupPending = false
                }
            }
            if flow.incomingPaymentRequest == nil, config.hardwareWalletId == nil,
               currentRoot == .options || app.selectedWalletToPayFrom == .onchain
            {
                do {
                    if let attempt = try await OnchainSendAttemptService.shared.unresolvedAttempt(
                        walletId: OnchainSendAttemptService.walletId(index: LightningService.shared.currentWalletIndex)
                    ) {
                        guard !Task.isCancelled, isCurrentPresentation else { return }
                        let context = OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
                        if attempt.requestId != nil || attempt.orderId != nil || attempt.status != .accepted {
                            flow.hasValidatedAfterSync = true
                            replaceRootRoute(with: .onchainOperationPending(context, requestId: attempt.requestId))
                            return
                        }
                        flow.isResumingAcceptedOrdinarySend = true
                        flow.hasValidatedAfterSync = true
                        if ownsSendState {
                            app.selectedWalletToPayFrom = .onchain
                        }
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
            if let request = flow.incomingPaymentRequest, app.contactPaymentContext?.requiresAssetSelection != true || app.paykitPaymentTerms != nil {
                guard isCurrentIncomingRequest(request.id), let amount = try? request.payment(
                          using: app.paykitPaymentMethod,
                          quoteId: app.paykitPaymentTerms?.quoteId
                      ).amount.atomic,
                      await selectHardwareFundingSourceIfNeeded(amountSats: amount, requestId: request.id),
                      isCurrentIncomingRequest(request.id) else { return }
                if !shouldShowSyncOverlay {
                    validatePaymentAfterSync()
                }
            }
        }
    }

    private func waitsForSavingsSync(route: SendRoute, isLightningPayment: Bool) -> Bool {
        Self.waitsForSavingsSync(
            route: route,
            paysFromSavings: !isLightningPayment,
            hasSavingsHistory: Self.storedCoinsCover(
                hasSavingsHistory: wallet.hasSavingsHistory,
                hasSyncedOnchain: wallet.hasSyncedOnchainSinceStart,
                amountSats: wallet.sendAmountSats ?? app.scannedOnchainInvoice?.amountSatoshis ?? 0,
                // A hardware wallet that can pay is counted through hasHardwareFunding below
                storedBalanceSats: OnchainWallets.reading.lastBalance?.spendableSats ?? 0
            ),
            isContactPayment: Self.contactRoutePending(
                hasContactPayment: app.contactPaymentContext != nil,
                settled: flow.settledContactRoute,
                generation: app.sendStateGeneration,
                source: app.selectedWalletToPayFrom
            ),
            hasHardwareFunding: Self.hardwareFundsSend(probe: hardwareSendProbe, unfundable: flow.unfundableHardwareSend)
        )
    }

    /// The hardware send to preview while the first Savings sync is pending, once some wallet's balance clears the floor.
    /// A selected hardware wallet previews its own fee and lifts the wait, and a Spending payment never waits for Savings.
    private var hardwareSendProbe: HardwareSendProbe? {
        guard !wallet.hasSyncedOnchainSinceStart, !hwSend.isActive, app.selectedWalletToPayFrom != .lightning,
              let address = app.scannedOnchainInvoice?.address,
              Self.hardwareCovers(
                  amountSats: wallet.sendAmountSats,
                  invoiceAmountSats: app.scannedOnchainInvoice?.amountSatoshis,
                  hardwareFundingSats: hwWalletManager.maximumFundingBalanceSats
              )
        else { return nil }
        return HardwareSendProbe(
            address: address,
            amountSats: wallet.sendAmountSats ?? app.scannedOnchainInvoice?.amountSatoshis ?? 0,
            hardwareFunding: hardwareFundingState,
            satsPerVByte: UInt64(wallet.selectedFeeRateSatsPerVByte ?? 1)
        )
    }

    /// Every hardware wallet's coins, so a wallet that loads or a deposit that lands previews the send again.
    private var hardwareFundingState: Int {
        var hasher = Hasher()
        for wallet in hwWalletManager.wallets.sorted(by: { $0.walletId < $1.walletId }) {
            hasher.combine(wallet.walletId)
            hasher.combine(hwWalletManager.fundingStateFingerprint(walletId: wallet.walletId))
        }
        return hasher.finalize()
    }

    /// The floor only bounds the fee from below: a balance spread over several coins needs more. A hardware wallet is a
    /// way out of the Savings wait until its exact preview finds that none can fund the send. A new fee rate previews
    /// again behind the wait, which only a funded preview lifts; a new amount, address or balance starts over.
    static func hardwareFundsSend(probe: HardwareSendProbe?, unfundable: HardwareSendProbe?) -> Bool {
        guard let probe else { return false }
        return unfundable.map { !probe.isSameSend(as: $0) } ?? true
    }

    /// Composes the send offline on each hardware wallet that clears the floor; when none can fund it, the Savings wait
    /// comes back with its timeout.
    private func previewHardwareSend(_ probe: HardwareSendProbe) async {
        // A signed transaction kept from an earlier attempt retries without composing, even at a fee rate a new one can't meet
        for hardwareWallet in hwWalletManager.wallets {
            let retained = await hwSend.hasRetainedSend(walletId: hardwareWallet.walletId, address: probe.address, sats: probe.amountSats)
            guard !Task.isCancelled else { return }
            if retained {
                flow.unfundableHardwareSend = nil
                return
            }
        }
        let candidates = hwWalletManager.wallets.filter {
            Self.hardwareCovers(amountSats: probe.amountSats, invoiceAmountSats: nil, hardwareFundingSats: $0.fundingBalanceSats)
        }
        for candidate in candidates {
            let fee = try? await hwWalletManager.estimateOfflineFundingMiningFee(
                walletId: candidate.walletId,
                address: probe.address,
                sats: probe.amountSats,
                satsPerVByte: probe.satsPerVByte
            )
            guard !Task.isCancelled else { return }
            if fee != nil {
                flow.unfundableHardwareSend = nil
                return
            }
        }
        Logger.info("No hardware wallet can fund \(probe.amountSats) sats before the Savings sync", context: "SendSheet")
        flow.unfundableHardwareSend = probe
    }

    /// Called when the sync overlay has been visible for `syncTimeoutSeconds` without channels becoming usable.
    /// Unified invoices fall back to onchain; everything else shows the connection-issues screen
    /// (via the forced `offlineSheetOverlay`) and keeps waiting for the peer.
    private func handleSyncTimeout() {
        let isWaitingForSavings = waitsForSavingsSync(
            route: flow.navigationPath.last ?? currentRoot,
            isLightningPayment: Self.isLightningPayment(
                hasLightningInvoice: app.scannedLightningInvoice != nil,
                hasLnurlPay: app.lnurlPayData != nil,
                hasOnchainInvoice: app.scannedOnchainInvoice != nil,
                paysFromSpending: app.selectedWalletToPayFrom == .lightning
            )
        )
        let canFallBackToOnchain = !isWaitingForSavings && wallet.nodeLifecycleState == .running
            && app.scannedLightningInvoice != nil
            && app.scannedOnchainInvoice != nil

        var fallback: PaymentValidationResult?
        if canFallBackToOnchain {
            flow.channelWaitExpired = true
            fallback = validatePaymentAfterSync(ignoreChannelWait: true)
        }
        if Self.timeoutShowsConnectionIssues(fallback: fallback, isWaitingForSavings: isWaitingForSavings) {
            flow.syncTimedOut = true
        }
    }

    /// A timeout with no on-chain fallback shows Connection issues, and so does a fallback still waiting for the first
    /// Savings sync, which may never land while the node cannot reach its chain source.
    /// Savings chosen for a unified invoice waits for that sync too, whatever its Lightning leg could pay.
    static func timeoutShowsConnectionIssues(fallback: PaymentValidationResult?, isWaitingForSavings: Bool = false) -> Bool {
        isWaitingForSavings || fallback == nil || fallback == .waiting
    }

    private var currentOnchainBalanceSats: UInt64 {
        max(OnchainWallets.reading.lastBalance?.spendableSats ?? 0, hwWalletManager.maximumFundingBalanceSats)
    }

    /// The node's Savings can predate a deposit until its on-chain wallet syncs after it starts, so a refusal waits for
    /// that sync, and the validation runs again when it lands.
    static func defersSavingsRefusal(invoiceAmount: UInt64, onchainBalance: UInt64, hasSyncedOnchain: Bool) -> Bool {
        guard !hasSyncedOnchain else { return false }
        return invoiceAmount > 0 ? onchainBalance < invoiceAmount : onchainBalance == 0
    }

    /// Validates the onchain request amount and balance, showing setup failure feedback when invalid.
    private func validateOnchainBalanceAndDismissIfInsufficient(invoiceAmount: UInt64, onchainBalance: UInt64) -> Bool {
        if app.contactPaymentContext?.incomingPaymentRequest != nil, invoiceAmount < Env.dustLimit {
            showPaymentSetupFailure(
                title: t("wallet__lnurl_pay__error_min__title"),
                description: t(
                    "wallet__lnurl_pay__error_min__description",
                    variables: ["amount": CurrencyFormatter.formatSats(UInt64(Env.dustLimit))]
                ),
                accessibilityIdentifier: "PaymentRequestAmountTooLowToast"
            )
            return false
        }
        if invoiceAmount > 0 {
            guard onchainBalance >= invoiceAmount else {
                let amountNeeded = invoiceAmount - onchainBalance
                let text = OnchainReadinessSource.shared.insufficientSavings(t(
                    "other__pay_insufficient_savings_amount_description",
                    variables: ["amount": CurrencyFormatter.formatSats(amountNeeded)]
                ))
                showPaymentSetupFailure(
                    title: text.title,
                    description: text.description,
                    accessibilityIdentifier: "InsufficientSavingsToast"
                )
                return false
            }
        } else {
            // Zero-amount invoice: user must have some balance to proceed
            guard onchainBalance > 0 else {
                let text = OnchainReadinessSource.shared.insufficientSavings(t("other__pay_insufficient_savings_description"))
                showPaymentSetupFailure(
                    title: text.title,
                    description: text.description,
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
        if let context = app.contactPaymentContext, context.isInitialSubscriptionPayment {
            let error = AppError(message: title, debugMessage: description)
            let failureRoute = SendRoute.failure(SendFailureContext(
                error: error,
                retryRoute: app.lnurlPayData == nil ? .confirm : .lnurlPayConfirm,
                paymentRequest: app.scannedLightningInvoice?.bolt11,
                contactPaymentContext: context
            ))
            if isEmbedded {
                replaceRootRoute(with: failureRoute)
            } else {
                flow.navigationPath.append(failureRoute)
            }
            return
        }

        app.toast(
            type: .error,
            title: title,
            description: description,
            accessibilityIdentifier: accessibilityIdentifier
        )
        sheets.hideSheet()
    }

    enum PaymentValidationResult {
        case ready
        case waiting
        case failed
    }

    /// Validates payment affordability after sync completes
    /// For lightning: falls back to onchain for unified invoices, shows error for pure lightning invoices
    /// For onchain: validates balance and shows error if insufficient
    /// Pass `ignoreChannelWait: true` to validate even while channels are unusable (sync timeout).
    @discardableResult
    private func validatePaymentAfterSync(ignoreChannelWait: Bool = false) -> PaymentValidationResult {
        guard !flow.isResumingAcceptedOrdinarySend else { return .ready }
        let result = performPaymentValidationAfterSync(ignoreChannelWait: ignoreChannelWait)
        guard let route = flow.pendingEmbeddedRetryRoute else { return result }

        switch result {
        case .ready:
            flow.pendingEmbeddedRetryRoute = nil
            replaceRootRoute(with: route)
        case .failed:
            flow.pendingEmbeddedRetryRoute = nil
        case .waiting:
            break
        }
        return result
    }

    private func performPaymentValidationAfterSync(ignoreChannelWait: Bool) -> PaymentValidationResult {
        flow.fallbackAwaitsSavings = false
        if let request = flow.incomingPaymentRequest,
           let proof = paykitPaymentRequestManager.retainedHardwareRetries[request.id],
           proof.retainedHardwareRetry != nil, proof.onchainWalletId == hwSend.walletId,
           proof.onchainAddress == app.scannedOnchainInvoice?.address,
           proof.onchainAmountSats == wallet.sendAmountSats
        {
            // Original signed bytes only; new-payment balance admission does not apply.
            return .ready
        }
        if app
            .paykitUsesUsdt || (app.contactPaymentPicksSource && currentRoot == .amount && flow.navigationPath.isEmpty)
        {
            flow.hasValidatedAfterSync = true
            return .ready
        }
        let request = app.contactPaymentContext?.incomingPaymentRequest
        let requestedAmount = try? request?.payment(using: app.paykitPaymentMethod, at: Date()).amount.atomic
        if request != nil && requestedAmount == nil {
            app.toast(PaykitAmountError.rateUnavailable)
            return .failed
        }

        if let lnurlPayData = app.lnurlPayData, app.paykitRoute?.serviceLeg == nil, let requestedAmount {
            let minimumAmount = max(1, lnurlPayData.minSendableSat)
            guard requestedAmount >= minimumAmount else {
                showPaymentSetupFailure(
                    title: t("wallet__lnurl_pay__error_min__title"),
                    description: t(
                        "wallet__lnurl_pay__error_min__description",
                        variables: ["amount": CurrencyFormatter.formatSats(minimumAmount)]
                    ),
                    accessibilityIdentifier: "LnurlPayAmountTooLowToast"
                )
                flow.hasValidatedAfterSync = true
                return .failed
            }
            guard requestedAmount <= lnurlPayData.maxSendableSat else {
                showPaymentSetupFailure(
                    title: t("wallet__lnurl_pay__error_max__title"),
                    description: t("wallet__lnurl_pay__error_max__description"),
                    accessibilityIdentifier: "LnurlPayAmountTooHighToast"
                )
                flow.hasValidatedAfterSync = true
                return .failed
            }
            guard LightningService.shared.canSend(amountSats: requestedAmount) else {
                let spendingBalance = (LightningService.shared.balances?.totalLightningBalanceSats ?? 0)
                    + (LightningService.shared.channelFreeRail?.balanceSats ?? 0)
                showInsufficientSpendingToast(invoiceAmount: requestedAmount, spendingBalance: spendingBalance)
                flow.hasValidatedAfterSync = true
                return .failed
            }

            flow.hasValidatedAfterSync = true
            return .ready
        }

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
            let paymentAmount = Self.deferredLightningAmount(
                requested: requestedAmount,
                invoiceSats: lightningInvoice.amountSatoshis,
                enteredSats: wallet.sendAmountSats
            )
            let canSend = LightningService.shared.canSend(amountSats: paymentAmount)

            if !canSend {
                // For unified invoices, fall back to onchain
                if let onchainInvoice = app.scannedOnchainInvoice {
                    if request == nil, Self.defersSavingsRefusal(
                        invoiceAmount: onchainInvoice.amountSatoshis,
                        onchainBalance: currentOnchainBalanceSats,
                        hasSyncedOnchain: wallet.hasSyncedOnchainSinceStart
                    ) {
                        // Confirm routes a contact payment itself
                        flow.fallbackAwaitsSavings = app.contactPaymentContext == nil
                        return .waiting
                    }

                    // Switch to onchain wallet type
                    app.selectedWalletToPayFrom = .onchain
                    app.scannedOnchainInvoice = onchainInvoice
                    app.scannedLightningInvoice = nil

                    let onchainAmount = try? request?.payment(using: app.paykitPaymentMethod).amount.atomic
                    if request != nil && onchainAmount == nil {
                        return .failed
                    }
                    if let onchainAmount {
                        wallet.sendAmountSats = onchainAmount
                    }

                    // Validate onchain balance BEFORE navigating
                    let onchainBalance = max(
                        OnchainWallets.reading.lastBalance?.spendableSats ?? 0,
                        hwWalletManager.maximumFundingBalanceSats
                    )
                    guard validateOnchainBalanceAndDismissIfInsufficient(
                        invoiceAmount: onchainAmount ?? onchainInvoice.amountSatoshis,
                        onchainBalance: onchainBalance
                    ) else {
                        flow.hasValidatedAfterSync = true
                        return .failed
                    }

                    // Onchain balance is sufficient → navigate to amount screen
                    // (the sheet may have opened with .confirm or .quickpay route)
                    if currentRoot == .quickpay {
                        // QuickPay pays as soon as its root shows, so it must leave the stack, not sit under Amount
                        replaceRootRoute(with: requestedAmount == nil ? .amount : .confirm)
                        // Its hold went with it, and must not hold back a later QuickPay in this sheet
                        flow.quickPayAwaitsValidation = false
                    } else if requestedAmount == nil {
                        // An amountless invoice already has Amount as its root, so it is not pushed a second time
                        flow.navigationPath = currentRoot == .amount ? [] : [.amount]
                    }
                    if let onchainAmount {
                        selectHardwareFundingSourceAfterOnchainFallback(amountSats: onchainAmount)
                    }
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

        // Validate onchain payment balance (for pure onchain invoices); a swap route or a Spark route can pay it from spending
        if app.paykitSwapRoute == nil, app.paykitRoute?.offersSparkLeg != true, let onchainInvoice = app.scannedOnchainInvoice {
            let onchainBalance = currentOnchainBalanceSats
            let invoiceAmount = requestedAmount ?? onchainInvoice.amountSatoshis
            // A request below the on-chain minimum is refused on its amount alone, without waiting for the sync
            let isBelowRequestMinimum = request != nil && invoiceAmount < Env.dustLimit
            if !isBelowRequestMinimum, Self.defersSavingsRefusal(
                invoiceAmount: invoiceAmount,
                onchainBalance: onchainBalance,
                hasSyncedOnchain: wallet.hasSyncedOnchainSinceStart
            ) {
                return .waiting
            }
            guard validateOnchainBalanceAndDismissIfInsufficient(
                invoiceAmount: requestedAmount ?? onchainInvoice.amountSatoshis,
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
        if approved {
            // The payer authorized the review as it was, so a recheck left by the first sync must not re-route it
            flow.rechecksSpendingOnConfirm = false
        }
        let continuations = flow.pinCheckContinuations
        flow.pinCheckContinuations.removeAll()
        continuations.forEach { $0.resume(returning: approved) }

        if flow.navigationPath.last == .pin {
            flow.navigationPath.removeLast()
        }
    }

    private func isCurrentIncomingRequest(_ requestId: PaykitPaymentRequest.ID) -> Bool {
        !Task.isCancelled
            && sheets.activeSheetConfiguration?.id == (isEmbedded ? .subscription : .send)
            && flow.incomingPaymentRequest?.id == requestId
            && app.contactPaymentContext?.incomingPaymentRequest?.id == requestId
    }

    private func selectHardwareFundingSourceAfterOnchainFallback(amountSats: UInt64) {
        guard let request = flow.incomingPaymentRequest else { return }
        flow.isFallbackFundingPending = true
        Task {
            _ = await selectHardwareFundingSourceIfNeeded(amountSats: amountSats, requestId: request.id)
            flow.isFallbackFundingPending = false
        }
    }

    /// Whether a request Savings and the hardware wallets can't cover is rejected before Confirm. One Spark can carry
    /// reaches Confirm, which routes it from Spending, as a pure on-chain payment's check does.
    static func rejectsUnfundedOnchainRequest(route: PaykitRouteUi?) -> Bool {
        route?.offersSparkLeg != true
    }

    private func selectHardwareFundingSourceIfNeeded(
        amountSats: UInt64,
        requestId: PaykitPaymentRequest.ID
    ) async -> Bool {
        guard isCurrentIncomingRequest(requestId) else { return false }
        guard app.selectedWalletToPayFrom == .onchain,
              let invoice = app.scannedOnchainInvoice,
              let satsPerVByte = wallet.selectedFeeRateSatsPerVByte
        else { return true }

        if let request = flow.incomingPaymentRequest,
           let proof = try? await PaykitPaymentProofService.shared.retainedHardwarePaymentForRetry(request: request),
           let walletId = proof.onchainWalletId
        {
            guard isCurrentIncomingRequest(requestId), proof.onchainAddress == invoice.address,
                  (try? hwWalletManager.getFundingAccount(walletId: walletId)) != nil
            else { return false }
            hwSend.selectWallet(walletId, initialAvailableSats: hwWalletManager.fundingBalance(walletId: walletId))
            hwSend.seedAvailable(
                walletId: walletId, availableSats: hwWalletManager.fundingBalance(walletId: walletId),
                retainedFeeSats: proof.hardwareMiningFeeSats
            )
            return true
        }

        let savingsAvailable: UInt64?
        do {
            savingsAvailable = try await wallet.calculateMaxSendableAmount(
                address: invoice.address,
                satsPerVByte: satsPerVByte
            )
        } catch is CancellationError {
            return false
        } catch {
            savingsAvailable = nil
            Logger.error(error, context: "SendSheet failed to estimate Savings availability")
        }
        guard isCurrentIncomingRequest(requestId) else { return false }
        if let savingsAvailable, savingsAvailable >= amountSats {
            return true
        }

        var hardwareSources: [(wallet: HwWallet, available: UInt64)] = []
        var hasUnavailableSource = savingsAvailable == nil
        let hardwareWallets = hwWalletManager.wallets.sorted {
            hwWalletManager.fundingBalance(walletId: $0.walletId) > hwWalletManager.fundingBalance(walletId: $1.walletId)
        }
        for hardwareWallet in hardwareWallets {
            // Composing the exact payment both proves this wallet can pay and gives the confirmation
            // its fee, so the confirmation does not compose the same payment a second time.
            let balance = hwWalletManager.fundingBalance(walletId: hardwareWallet.walletId)
            let fundingState = hwWalletManager.fundingStateFingerprint(walletId: hardwareWallet.walletId)
            if balance >= amountSats {
                do {
                    let fee = try await hwWalletManager.estimateOfflineFundingMiningFee(
                        walletId: hardwareWallet.walletId,
                        address: invoice.address,
                        sats: amountSats,
                        satsPerVByte: UInt64(satsPerVByte)
                    )
                    guard isCurrentIncomingRequest(requestId) else { return false }
                    hwSend.selectWallet(
                        hardwareWallet.walletId,
                        initialAvailableSats: balance > fee ? balance - fee : 0
                    )
                    hwSend.seedPreview(
                        walletId: hardwareWallet.walletId,
                        address: invoice.address,
                        sats: amountSats,
                        satsPerVByte: UInt64(satsPerVByte),
                        fundingState: fundingState,
                        feeSats: fee
                    )
                    return true
                } catch is CancellationError {
                    return false
                } catch {
                    // Usually the balance cannot also cover the fee. The max estimate below says how
                    // much it can cover, for the insufficient-funds check.
                    Logger.warn("Hardware wallet cannot compose the request: \(error)", context: "SendSheet")
                }
                guard isCurrentIncomingRequest(requestId) else { return false }
            }
            do {
                let available = try await hwWalletManager.maxSpendableFunding(
                    walletId: hardwareWallet.walletId,
                    destinationAddress: invoice.address,
                    satsPerVByte: UInt64(satsPerVByte)
                )
                hardwareSources.append((wallet: hardwareWallet, available: available))
            } catch is CancellationError {
                return false
            } catch {
                hasUnavailableSource = true
                Logger.error(error, context: "SendSheet failed to estimate hardware availability")
            }
            guard isCurrentIncomingRequest(requestId) else { return false }
        }
        if let source = hardwareSources
            .filter({ $0.available >= amountSats })
            .max(by: { $0.available < $1.available })
        {
            hwSend.selectWallet(
                source.wallet.walletId,
                initialAvailableSats: source.available
            )
            return true
        }

        // A failed estimate is not proof of insufficient funds. Keep the sheet open so the normal
        // confirmation path can retry instead of rejecting a payable request.
        guard !hasUnavailableSource, Self.rejectsUnfundedOnchainRequest(route: app.paykitRoute) else { return true }
        let maximumAvailable = max(savingsAvailable ?? 0, hardwareSources.map(\.available).max() ?? 0)
        _ = validateOnchainBalanceAndDismissIfInsufficient(
            invoiceAmount: amountSats,
            onchainBalance: maximumAvailable
        )
        return false
    }

    @ViewBuilder
    private func viewForRoute(_ route: SendRoute) -> some View {
        switch route {
        case .options:
            SendOptionsView(navigationPath: $flow.navigationPath, hwSend: hwSend)
        case .contact:
            SendContactSelectView(
                navigationPath: $flow.navigationPath,
                hwSend: hwSend,
                currentVisit: { flow.currentContactPickerVisit },
                onBeforeClaim: { releaseAbandonedContactSelection() },
                onContextClaimed: { flow.contactSelectionContextID = $0 }
            )
        case .comingSoon:
            SendComingSoonView()
        case .manual:
            SendEnterManuallyView(navigationPath: $flow.navigationPath, hwSend: hwSend, onAbandonedContinue: {
                // A sync it noted belongs to the dropped target; a later route, such as USDT, must not validate it
                if !app.isHandlingScannedData {
                    flow.missedValidationOnRecipientStep = false
                }
            })
        case .amount:
            SendAmountView(
                navigationPath: flow.amountNavigationPath,
                hwSend: hwSend,
                amountViewModel: flow.amountInput(for: app.sendStateGeneration)
            )
            .id(app.sendStateGeneration)
        case let .usdt(recipient, amount):
            UsdtSendView(session: flow.usdtSend, onDetails: { id in
                flow.usdtDetails = id
            }, initialRecipient: recipient, initialAmount: amount, embedded: true, paymentContext: app.contactPaymentContext,
            sendPayment: { quote in
                guard let context = app.contactPaymentContext else { throw PaykitPaymentRequestError.requestUnavailable }
                let paymentTerms = app.paykitPaymentTerms
                try await PaykitUsdtPaymentService.shared.prepare(context: context, quote: quote, wallet: wallet.usdtWallet,
                                                                  amount: app.paykitReviewedAmount, paymentTerms: paymentTerms)
                guard app.ownsContactPaymentContext(context) else { throw PaykitPaymentRequestError.requestUnavailable }
                try await prepareIncomingPaymentRequest()
                guard app.ownsContactPaymentContext(context) else { throw PaykitPaymentRequestError.requestUnavailable }
                try await PaykitUsdtPaymentService.shared.send(quote, sendID: flow.usdtSend.id, context: context, paymentTerms: paymentTerms,
                                                               wallet: wallet.usdtWallet)
                {
                    if let request = context.incomingPaymentRequest {
                        try await paykitPaymentRequestManager.ensurePaymentAllowed(request)
                    }
                    guard app.ownsContactPaymentContext(context) else { throw PaykitPaymentRequestError.requestUnavailable }
                }
            }, onReviewChange: { flow.isReviewingUsdtPayment = $0 }, onBack: {
                if flow.navigationPath.isEmpty {
                    sheets.hideSheet()
                } else {
                    flow.navigationPath.removeLast()
                }
            }, onClose: { sheets.hideSheet() })
        case let .usdtAddress(recipient, amount):
            UsdtSendView(session: flow.usdtSend, onDetails: { id in
                flow.usdtDetails = id
            }, initialRecipient: recipient, initialAmount: amount, hosted: true,
            onReviewChange: { flow.isReviewingUsdtPayment = $0 },
            onBack: { flow.navigationPath.removeLast() }, onClose: { sheets.hideSheet() })
        case .utxoSelection:
            SendUtxoSelectionView(navigationPath: $flow.navigationPath)
        case .confirm:
            SendConfirmationView(
                navigationPath: $flow.navigationPath,
                isSubmittingPayment: $flow.isSubmittingPayment,
                hwSend: hwSend,
                requestPinCheck: requestPinCheck,
                prepareIncomingPaymentRequest: prepareIncomingPaymentRequest,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                preparingRequest: isPreparingRequest ? config.preparation?.request : nil,
                isAmountReviewRequired: $flow.isAmountReviewRequired,
                amountIsRoot: currentRoot == .amount,
                isSetupPending: flow.isSetupPending || flow.isFallbackFundingPending,
                onLockChange: { flow.confirmSwipeHolds += $0 ? 1 : -1 },
                onRunChange: { flow.runningConfirmSwipes += $0 ? 1 : -1 },
                onContactRouteSettled: { flow.settledContactRoute = SettledContactRoute(generation: app.sendStateGeneration, source: $0) },
                ownsSend: { ownsSendState }
            )
        case .hardwareSign:
            let contactContext = app.contactPaymentContext
            let address = app.scannedOnchainInvoice?.address
            let walletId = hwSend.walletId
            let paymentIdentity = pubkyProfile.publicKey
            HwSendSignView(
                navigationPath: $flow.navigationPath,
                hwSend: hwSend,
                contactPaymentRequestId: contactContext?.incomingPaymentRequest?.id,
                contactPaymentIdentity: paymentIdentity,
                prepareContactPayment: { signedTx in
                    try await prepareHardwareContactPayment(
                        context: contactContext,
                        address: address,
                        walletId: walletId,
                        paymentIdentity: paymentIdentity,
                        signedTx: signedTx
                    )
                },
                authorizeContactPayment: {
                    try await authorizeHardwareContactPayment(context: contactContext, paymentIdentity: paymentIdentity)
                },
                completeContactPayment: { txid in
                    await completeHardwareContactPayment(context: contactContext, walletId: walletId, paymentIdentity: paymentIdentity, txid: txid)
                },
                cancelContactPayment: { outcome in
                    await cancelHardwareContactPayment(
                        context: contactContext,
                        walletId: walletId,
                        paymentIdentity: paymentIdentity,
                        outcome: outcome
                    )
                }
            )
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
                sessionID: quickPaySessionID,
                // A validation that replaced this route while it was held leaves the screen fading out, and it must not
                // start then
                isCurrentPresentation: {
                    isCurrentPresentation && Self.isActiveQuickPayRoute(path: flow.navigationPath, root: currentRoot)
                },
                // A node start or sync during the scan is validated as this route opens, and may pick Savings instead
                isHeld: Self.holdsPushedQuickPay(isWaiting: shouldShowSyncOverlay, missedValidation: flow.missedValidationOnRecipientStep)
            )
            .id(flow.quickPaySession)
        case .pin:
            SendPinScreen(onCancel: { resolvePinCheck(false) }, onPinVerified: { resolvePinCheck(true) })
        case let .pending(paymentHash, retryRoute, paymentRequest, paykitPaymentRequestId):
            SendPendingScreen(
                paymentHash: paymentHash,
                retryRoute: retryRoute,
                paymentRequest: paymentRequest,
                paykitPaymentRequestId: paykitPaymentRequestId,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                ownsSend: { ownsSendState },
                navigationPath: $flow.navigationPath
            )
        case let .sparkWithdrawalPending(attempt):
            SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: attempt.requestId,
                routingCacheResetAttempted: flow.routingCacheResetAttempted, sparkWithdrawal: attempt,
                navigationPath: $flow.navigationPath
            )
        case let .onchainPending(context):
            SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: nil,
                routingCacheResetAttempted: flow.routingCacheResetAttempted, ordinaryPendingContext: context,
                requestPinCheck: requestPinCheck, navigationPath: $flow.navigationPath
            )
        case let .onchainOperationPending(context, requestId):
            SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: requestId,
                routingCacheResetAttempted: flow.routingCacheResetAttempted, ordinaryPendingContext: context,
                requestPinCheck: requestPinCheck, navigationPath: $flow.navigationPath
            )
        case let .hardwarePending(requestId, walletId, transactionId, paymentIdentity):
            SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, paykitPaymentRequestId: requestId,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                hardwareWalletId: walletId, hardwareTransactionId: transactionId,
                hardwarePaymentIdentity: paymentIdentity,
                navigationPath: $flow.navigationPath
            )
        case let .success(paymentId, walletId):
            SendSuccess(
                paymentId: paymentId,
                walletId: walletId,
                isInitialSubscriptionPayment: app.contactPaymentContext?.isInitialSubscriptionPayment == true
            )
        case let .recoveredSuccess(paymentId, walletId):
            SendSuccess(
                paymentId: paymentId,
                walletId: walletId,
                isInitialSubscriptionPayment: app.contactPaymentContext?.isInitialSubscriptionPayment == true,
                isRecoveredPayment: true
            )
        case let .failure(context):
            SendFailure(
                context: context,
                onRetryReady: { didResetRoutingCaches in
                    if didResetRoutingCaches {
                        flow.routingCacheResetAttempted = true
                    }
                    if let requestId = context.incomingPaymentRequestId {
                        await retryIncomingPaymentRequest(
                            requestId,
                            isInitialSubscriptionPayment: context.isInitialSubscriptionPayment
                        )
                    } else {
                        resetNavigationForRetry(context.retryRoute)
                    }
                },
                onSecondaryAction: context.isInitialSubscriptionPayment
                    ? { sheets.hideSheet(reason: "Initial subscription payment deferred") }
                    : nil
            )
        case .lnurlPayAmount:
            LnurlPayAmount(navigationPath: $flow.navigationPath, amountViewModel: flow.amountInput(for: app.sendStateGeneration))
                .id(app.sendStateGeneration)
        case .lnurlPayConfirm:
            LnurlPayConfirm(
                navigationPath: $flow.navigationPath,
                isSubmittingPayment: $flow.isSubmittingPayment,
                requestPinCheck: requestPinCheck,
                prepareIncomingPaymentRequest: prepareIncomingPaymentRequest,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                onLockChange: { flow.confirmSwipeHolds += $0 ? 1 : -1 },
                onRunChange: { flow.runningConfirmSwipes += $0 ? 1 : -1 },
                ownsSend: { ownsSendState }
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

    private func prepareIncomingPaymentRequest() async throws {
        try await prepareIncomingPaymentRequest(context: app.contactPaymentContext)
    }

    private func prepareIncomingPaymentRequest(context: ContactPaymentContext?) async throws {
        guard let context,
              let request = context.incomingPaymentRequest
        else { return }
        // A durable USDT attempt must keep its recovery and payment proof on the same rail.
        guard app.paykitUsesUsdt || !PaykitUsdtPaymentService.shared.hasBinding(for: request.id) else {
            throw PaykitPaymentRequestError.operationInProgress
        }

        guard !app.paykitUsesUsdt, let privatePaymentContext = context.privatePaymentContext,
              privatePaymentContext.paymentListVersion != nil
        else {
            try await paykitPaymentRequestManager.prepareForPayment(request)
            return
        }
        try await paykitPaymentRequestManager.prepareForPayment(request) {
            try await PrivatePaykitService.shared.consumePrivatePaymentList(
                publicKey: context.publicKey,
                context: privatePaymentContext,
                attemptId: context.id
            )
        }
    }

    private func prepareHardwareContactPayment(
        context: ContactPaymentContext?,
        address: String?,
        walletId: String?,
        paymentIdentity: String?,
        signedTx: HwFundingSignedTx
    ) async throws {
        guard let request = context?.incomingPaymentRequest else {
            try await prepareIncomingPaymentRequest(context: context)
            return
        }
        guard let address, let walletId, let paymentIdentity,
              PubkyPublicKeyFormat.matches(pubkyProfile.publicKey, paymentIdentity)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        _ = try hwWalletManager.getFundingAccount(walletId: walletId)

        let paymentTerms = app.paykitPaymentTerms
        let endpointIdentifier = PublicPaykitService.onchainMethodId(for: address).rawValue
        guard let privateContext = context?.privatePaymentContext else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        try await PaykitPaymentProofService.shared.prepare(
            request: request,
            paymentAppId: privateContext.paymentAppId(for: endpointIdentifier),
            paymentEndpointIdentifier: endpointIdentifier,
            kind: .onchain,
            paymentTerms: paymentTerms
        )
        let previousVersion = await PrivatePaykitService.shared.consumedPaymentListVersion(publicKey: request.counterparty, attemptId: context?.id)
        do {
            try await prepareIncomingPaymentRequest(context: context)
            guard context.map(app.ownsContactPaymentContext) == true, !request.isExpired(at: Date()),
                  signedTx.totalSpent >= signedTx.miningFeeSats,
                  paymentTerms != nil || request.amount.asset == .btc,
                  request.acceptsPaymentAmount(
                      signedTx.totalSpent - signedTx.miningFeeSats,
                      method: PublicPaykitService.onchainMethodId(for: address),
                      paymentTerms: paymentTerms
                  )
            else { throw PaykitPaymentRequestError.amountMismatch }
            try await PaykitPaymentProofService.shared.markOnchainPaymentStarted(
                request, address: address, hardwareWalletId: walletId, paymentIdentity: paymentIdentity,
                signedTx: signedTx, privatePaymentListVersion: privateContext.paymentListVersion,
                previousPrivatePaymentListVersion: previousVersion
            )
        } catch {
            _ = await paykitPaymentRequestManager.paymentRequestForRetry(request.id)
            await context?.resolvePrivatePaymentListConsumption(.definitePreBroadcastFailure)
            await PaykitPaymentProofService.shared.cancelPreparation(request)
            throw error
        }
    }

    private func authorizeHardwareContactPayment(context: ContactPaymentContext?, paymentIdentity: String?) async throws {
        guard let request = context?.incomingPaymentRequest else { return }
        guard PubkyPublicKeyFormat.matches(pubkyProfile.publicKey, paymentIdentity)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        if try await PaykitPaymentProofService.shared.retainedHardwarePaymentForRetry(request: request) != nil,
           !paykitPaymentRequestManager.isApprovedForPayment(request)
        {
            // Fresh authorization for the original signed payment; its list version is already retained.
            try await paykitPaymentRequestManager.prepareForPayment(request)
        }
        try await paykitPaymentRequestManager.ensurePaymentAllowed(request)
    }

    private func completeHardwareContactPayment(context: ContactPaymentContext?, walletId: String?, paymentIdentity: String?,
                                                txid: String) async -> Bool
    {
        guard let request = context?.incomingPaymentRequest else { return true }
        guard let walletId, let paymentIdentity else { return false }

        let verified = await PaykitPaymentProofService.shared.completeHardwareOnchainPayment(
            request,
            paymentIdentity: paymentIdentity,
            walletId: walletId,
            txid: txid
        )
        await context?.resolvePrivatePaymentListConsumption(verified ? .succeeded : .uncertain)
        return verified
    }

    private func cancelHardwareContactPayment(context: ContactPaymentContext?, walletId: String?, paymentIdentity: String?,
                                              outcome: PrivatePaymentListSendOutcome) async
    {
        await Self.cancelHardwareContactPayment(
            context, outcome: outcome, app: app, manager: paykitPaymentRequestManager,
            hardwareWalletId: walletId, paymentIdentity: paymentIdentity
        )
    }

    @MainActor
    static func cancelHardwareContactPayment(
        _ context: ContactPaymentContext?,
        outcome: PrivatePaymentListSendOutcome,
        app: AppViewModel,
        manager: PaykitPaymentRequestManager,
        privatePaykitService: PrivatePaykitService = .shared,
        paymentProofService: PaykitPaymentProofService = .shared,
        hardwareWalletId: String? = nil,
        paymentIdentity: String? = nil
    ) async {
        guard let request = context?.incomingPaymentRequest else { return }
        await context?.resolvePrivatePaymentListConsumption(outcome, service: privatePaykitService)
        guard outcome == .definitePreBroadcastFailure else { return }
        if let hardwareWalletId {
            guard let paymentIdentity else { return }
            await paymentProofService.cancelHardwarePaymentBeforeDispatch(
                request, paymentIdentity: paymentIdentity, walletId: hardwareWalletId,
                privatePaykitService: privatePaykitService
            )
        } else {
            await paymentProofService.failOnchainPayment(request)
        }
        await paymentProofService.cancelPreparation(request)
        if let context {
            await restoreHardwareContactPaymentForRetry(context, app: app, manager: manager)
        }
    }

    @MainActor
    static func restoreHardwareContactPaymentForRetry(
        _ context: ContactPaymentContext,
        app: AppViewModel,
        manager: PaykitPaymentRequestManager
    ) async {
        guard let request = context.incomingPaymentRequest,
              let retriedRequest = await manager.paymentRequestForRetry(request.id),
              app.ownsContactPaymentContext(context)
        else { return }

        app.contactPaymentContext = ContactPaymentContext(
            id: context.id,
            publicKey: context.publicKey,
            privatePaymentContext: context.privatePaymentContext,
            incomingPaymentRequest: retriedRequest,
            isInitialSubscriptionPayment: context.isInitialSubscriptionPayment,
            endpoints: context.endpoints
        )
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
            flow.beginQuickPayRetry()
        }
        if route == config.initialRoute || currentRoot == route {
            if route == config.initialRoute {
                flow.rootOverride = nil
            }
            flow.navigationPath = []
        } else {
            flow.navigationPath = [route]
        }

        if retryRoute == .quickpay {
            flow.quickPayAwaitsValidation = shouldShowSyncOverlay
        }
        // A node that started while the payment was in flight skipped its validation, and does not start again
        let hasScannedInvoice = app.scannedLightningInvoice != nil || app.scannedOnchainInvoice != nil
        if Self.revalidatesRetry(
            hasScannedInvoice: hasScannedInvoice,
            isNodeRunning: wallet.nodeLifecycleState == .running,
            hasValidated: flow.hasValidatedAfterSync,
            isWaiting: shouldShowSyncOverlay,
            sparkCanPay: sparkCanPayScannedInvoice
        ) {
            validatePaymentAfterSync()
        }
    }

    /// The amount deferred validation checks: a payment request's, the invoice's own, or for an amountless invoice the
    /// amount entered once the payer has supplied one, so an amount above Spark can still fall back to Savings.
    static func deferredLightningAmount(requested: UInt64?, invoiceSats: UInt64, enteredSats: UInt64?) -> UInt64 {
        if let requested {
            return requested
        }
        if invoiceSats > 0 {
            return invoiceSats
        }
        return enteredSats ?? 0
    }

    /// A retry that Spark cannot pay runs the node-start validation now when it was skipped, so a unified invoice
    /// can still fall back to Savings; one still waiting for the node is validated when the node is ready.
    static func revalidatesRetry(
        hasScannedInvoice: Bool,
        isNodeRunning: Bool,
        hasValidated: Bool,
        isWaiting: Bool,
        sparkCanPay: Bool
    ) -> Bool {
        hasScannedInvoice && isNodeRunning && !hasValidated && !isWaiting && !sparkCanPay
    }

    private func exitMissingLnurlPayment() {
        if !Self.isLnurlPayRoute(currentRoot), let index = flow.navigationPath.firstIndex(where: Self.isLnurlPayRoute) {
            flow.navigationPath.removeSubrange(index...)
        } else {
            sheets.hideSheetIfActive(isEmbedded ? .subscription : .send, reason: "LNURL payment data is no longer available")
        }
    }

    private func replaceRootRoute(with route: SendRoute) {
        flow.rootOverride = nil
        flow.rootRoute = route
        flow.navigationPath = []
        flow.rootRouteGeneration &+= 1
    }

    @MainActor
    private func retryIncomingPaymentRequest(
        _ requestId: PaykitPaymentRequest.ID,
        isInitialSubscriptionPayment: Bool
    ) async {
        guard let request = await paykitPaymentRequestManager.paymentRequestForRetry(requestId) else {
            app.toast(PaykitPaymentRequestError.requestUnavailable)
            return
        }

        if isEmbedded, isInitialSubscriptionPayment {
            await retryEmbeddedInitialSubscriptionPayment(request)
            return
        }

        app.resetSendState(ownerID: config.presentationID)
        wallet.resetSendState(speed: settings.defaultTransactionSpeed)
        _ = paykitPaymentRequestManager.requestPresentation(request)
        sheets.hideSheet(reason: "Retrying incoming payment request with fresh private payment details")
    }

    @MainActor
    private func retryEmbeddedInitialSubscriptionPayment(_ request: PaykitPaymentRequest) async {
        guard sheets.activeSheetConfiguration?.id == .subscription else { return }

        app.resetSendState(ownerID: config.presentationID)
        wallet.resetSendState(speed: settings.defaultTransactionSpeed)

        let resolution: PublicPaykitPaymentLaunchResult
        do {
            resolution = try await PrivatePaykitService.shared.beginPaymentRequestWaitingForUpdatedList(request)
        } catch {
            showEmbeddedInitialPaymentFailure(request, error: error)
            return
        }

        guard case let .opened(paymentTarget, privatePaymentContext, endpoints) = resolution else {
            showEmbeddedInitialPaymentFailure(request, error: PaykitPaymentRequestError.requestUnavailable)
            return
        }
        guard sheets.activeSheetConfiguration?.id == .subscription else { return }

        let context = ContactPaymentContext(
            publicKey: request.counterparty,
            privatePaymentContext: privatePaymentContext,
            incomingPaymentRequest: request,
            isInitialSubscriptionPayment: true, endpoints: endpoints
        )
        guard app.claimContactPaymentContext(context) else {
            app.toast(PaykitPaymentRequestError.operationInProgress)
            return
        }

        do {
            try await app.handleScannedData(
                paymentTarget,
                claimedContactPaymentContext: context,
                alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats,
                sendPresentationID: config.presentationID
            )
        } catch {
            guard sheets.activeSheetConfiguration?.id == .subscription,
                  app.ownsContactPaymentContext(context)
            else {
                if app.ownsContactPaymentContext(context) {
                    app.resetSendState(ownerID: config.presentationID)
                }
                return
            }
            showEmbeddedInitialPaymentFailure(request, error: error, context: context)
            return
        }

        // The retry task outlives the sheet, so it must not set the rate of a send opened after it.
        func isCurrentRetry() -> Bool {
            sheets.activeSheetConfiguration?.id == .subscription && app.ownsContactPaymentContext(context)
        }
        // `resetSendState` cleared the rate and setup does not run again, so the automatic payment would wait for it forever.
        if isCurrentRetry() {
            do {
                try await wallet.loadFeeRateWithRetry(speed: settings.defaultTransactionSpeed, fetch: {
                    try await wallet.setFeeRate(speed: $0, isCurrentSend: isCurrentRetry)
                })
            } catch is CancellationError {
                // The ownership check below releases a retry that no longer owns the send.
            } catch {
                Logger.error("Failed to set default fee rate for retry: \(error)")
            }
        }

        guard sheets.activeSheetConfiguration?.id == .subscription,
              app.ownsContactPaymentContext(context)
        else {
            if app.ownsContactPaymentContext(context) {
                app.resetSendState(ownerID: config.presentationID)
            }
            return
        }
        guard app.hasSendPaymentTarget else {
            showEmbeddedInitialPaymentFailure(
                request,
                error: PaykitPaymentRequestError.requestUnavailable,
                context: context
            )
            return
        }

        if !context.requiresAssetSelection {
            do {
                wallet.sendAmountSats = try request.payment(using: app.paykitPaymentMethod).amount.atomic
            } catch {
                showEmbeddedInitialPaymentFailure(request, error: error, context: context)
                return
            }
        }
        if app.paykitUsesUsdt, let terms = context.initialUsdtSubscriptionPayment(), let recipient = context.endpoints.first?.value {
            app.paykitPaymentTerms = terms
            app.paykitReviewedAmount = terms.amount
            flow.pendingEmbeddedRetryRoute = .usdt(recipient: recipient, amount: terms.amount.value)
        } else {
            flow.pendingEmbeddedRetryRoute = context.requiresAssetSelection ? .amount : app.lnurlPayData == nil ? .confirm : .lnurlPayConfirm
        }
        flow.hasValidatedAfterSync = false
        guard !shouldShowSyncOverlay else { return }
        validatePaymentAfterSync()
    }

    @MainActor
    private func showEmbeddedInitialPaymentFailure(
        _ request: PaykitPaymentRequest,
        error: Error,
        context existingContext: ContactPaymentContext? = nil
    ) {
        guard sheets.activeSheetConfiguration?.id == .subscription else {
            if let existingContext, app.ownsContactPaymentContext(existingContext) {
                app.resetSendState(ownerID: config.presentationID)
            }
            return
        }

        let context = existingContext ?? ContactPaymentContext(
            publicKey: request.counterparty,
            incomingPaymentRequest: request,
            isInitialSubscriptionPayment: true
        )
        if !app.ownsContactPaymentContext(context), !app.claimContactPaymentContext(context) {
            app.toast(PaykitPaymentRequestError.operationInProgress)
            return
        }

        let failure = SendFailureContext(
            error: error,
            retryRoute: .confirm,
            routingCacheResetAttempted: flow.routingCacheResetAttempted,
            contactPaymentContext: context
        )
        replaceRootRoute(with: .failure(failure))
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

struct HardwareSendProbe: Equatable {
    let address: String
    let amountSats: UInt64
    /// The paired hardware wallets and their coins.
    let hardwareFunding: Int
    let satsPerVByte: UInt64

    /// The same send to the same funds, whatever fee rate it was previewed at.
    func isSameSend(as other: HardwareSendProbe) -> Bool {
        address == other.address && amountSats == other.amountSats && hardwareFunding == other.hardwareFunding
    }
}

struct SettledContactRoute: Equatable {
    let generation: UUID
    let source: WalletType
}
