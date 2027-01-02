import BitkitCore
import Paykit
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
    let incomingPaymentRequestId: PaykitIncomingRequest.ID?

    init(
        error: Error,
        retryRoute: SendRetryRoute,
        routingCacheResetAttempted: Bool = false,
        paymentRequest: String? = nil,
        contactPaymentContext: ContactPaymentContext? = nil
    ) {
        let shouldResetRoutingCaches = shouldResetRoutingCachesOnRetry(for: error)

        message = sendFailureMessage(for: error)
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
    case hardwareSign(HwSendSignView.ReviewedSend)
    case feeRate
    case feeCustom
    case tag
    case quickpay
    case pin
    case pending(paymentHash: String?, retryRoute: SendRetryRoute, paymentRequest: String?)
    case onchainPending(OnchainSendPendingContext)
    case sparkWithdrawalPending(SparkWithdrawalAttempt)
    case onchainOperationPending(OnchainSendPendingContext)
    /// A payment a hardware wallet signed, whose broadcast has no clear answer yet.
    case hardwarePending(attemptId: String, walletId: String, transactionId: String)
    /// A payment that may have gone out, with nothing to follow it by. It is never paid again from here.
    case unclearPending
    case success(paymentId: String, walletId: String = WalletScope.default)
    /// `paysFor` names the request or Billing Period the payment is for, when it has one.
    case recoveredSuccess(paymentId: String, walletId: String, paysFor: String? = nil)
    case failure(SendFailureContext)
    case lnurlPayAmount
    case lnurlPayConfirm
    case lnurlWithdrawAmount
    case lnurlWithdrawConfirm
    case lnurlWithdrawFailure(amount: UInt64)
}

@Observable
final class SendPresentationState {
    var rootRoute: SendRoute {
        didSet { onStepChange?() }
    }

    var rootRouteGeneration = 0
    var navigationPath: [SendRoute] = [] {
        didSet { onStepChange?() }
    }

    var rootOverride: SendRoute? {
        didSet { onStepChange?() }
    }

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
    /// Before that, the wallet is asked whether the invoice was sent before. Each question has its own id, as one of an earlier
    /// send can still be open.
    var earlierSendQuestion: UUID?
    /// The first Savings sync found the Spending review unpayable while a screen on top of Confirm showed, so it is
    /// decided again when Confirm shows.
    var rechecksSpendingOnConfirm = false
    /// The send generation and source whose contact payment Confirm has routed, after which a Savings route waits for its sync.
    var settledContactRoute: SettledContactRoute?
    /// The hardware send whose exact preview found no wallet that can fund it before the first Savings sync, so the
    /// Savings wait and its timeout stay for it.
    var unfundableHardwareSend: HardwareSendProbe?
    var incomingPaymentRequest: PaykitIncomingRequest?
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
        isSubmittingPayment || confirmSwipeHolds > 0 || runningConfirmSwipes > 0
    }

    /// A swipe goes before the look for an earlier send of the invoice, so its screens don't wait behind that and the answer
    /// changes nothing it pays. That is decided again once the swipe ends without paying.
    func confirmSwipeRuns(_ isRunning: Bool) {
        runningConfirmSwipes += isRunning ? 1 : -1
        if isRunning, earlierSendQuestion != nil {
            earlierSendQuestion = nil
            rechecksSpendingOnConfirm = true
        }
    }

    var isAmountReviewRequired = false
    var routingCacheResetAttempted = false
    var syncTimedOut = false
    /// The channel wait timed out for the current target, so a later validation (the first on-chain sync) falls back
    /// without waiting for the channel again.
    var channelWaitExpired = false
    var isResumingAcceptedOrdinarySend = false
    var pinCheckContinuations: [CheckedContinuation<Bool, Never>] = []
    var setupTask: Task<Void, Never>?
    /// The fee rate a payment from Spending loads beside its setup, for a change to Savings.
    @ObservationIgnored var setupFeeRateTask: Task<Void, Never>?
    var usdtDetails: String?
    /// The USDT payment ended. Its screen shows how, with no route of its own for that.
    var isUsdtSubmitted = false {
        didSet { onStepChange?() }
    }

    /// Whether the send shows how its payment ended: sent, pending or failed.
    var showsResult: Bool {
        let route = navigationPath.last ?? rootOverride ?? rootRoute
        return isUsdtSubmitted || route != .quickpay && SendSheet.isPastReview(route)
    }

    var isSetupPending = true
    /// A contact's payment that was read while the node was off is being read again, until what pays it is picked.
    var isReadingHeldPayment = false
    /// The request read again without the node because Spark alone pays it, which happens once.
    var sparkAloneReadContextId: UUID?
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
    /// Told of every step, also while the lock screen is in the place of the sheet.
    @ObservationIgnored var onStepChange: (() -> Void)?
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
        setupFeeRateTask?.cancel()
        setupFeeRateTask = nil
        feeRateReloadTask?.cancel()
        feeRateReloadTask = nil
        ownedSendStateGeneration = app.sendStateGeneration
        isAmountReviewRequired = false
        hasValidatedAfterSync = false
        fallbackAwaitsSavings = false
        earlierSendQuestion = nil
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
    let preparation: PaymentRequestPreparation?
    let onDismiss: (() -> Void)?

    init(
        view: SendRoute = .options,
        hardwareWalletId: String? = nil,
        preparation: PaymentRequestPreparation? = nil,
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
    let preparation: PaymentRequestPreparation?

    init(
        presentationID: UUID? = nil,
        state: SendPresentationState? = nil,
        initialRoute: SendRoute = .options,
        hardwareWalletId: String? = nil,
        preparation: PaymentRequestPreparation? = nil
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
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var tagManager: TagManager
    @EnvironmentObject private var wallet: WalletViewModel
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager
    @Environment(PaymentRequestsModel.self) private var paymentRequests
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
        let hwSend = config.state.hwSend ?? HwSendCoordinator(
            walletId: config.hardwareWalletId,
            retainedSends: config.preparation == nil ? .shared : HwRetainedSendService(store: HwSheetRetainedSends())
        )
        config.state.hwSend = hwSend
        _hwSend = State(initialValue: hwSend)
    }

    private var currentRoot: SendRoute {
        flow.rootOverride ?? flow.rootRoute
    }

    /// Keep the fixed summary while loading and when the request cannot be funded. Neither may start a payment.
    private var isPreparingRequest: Bool {
        config.preparation != nil && (flow.incomingPaymentRequest == nil || config.preparation?.unfundedSource != nil)
    }

    /// Whether the fee rate and the funding source of a review are still worked out.
    private var isConfirmSetupPending: Bool {
        flow.isSetupPending || flow.isFallbackFundingPending || holdsContactPayment
    }

    private var isMissingLnurlPayData: Bool {
        guard app.lnurlPayData == nil, !app.isHandlingScannedData, !flow.isSubmittingPayment,
              config.preparation?.unfundedSource == nil else { return false }
        return Self.isLnurlPayRoute(flow.navigationPath.last ?? currentRoot)
    }

    private static func isLnurlPayRoute(_ route: SendRoute) -> Bool {
        route == .lnurlPayAmount || route == .lnurlPayConfirm
    }

    private var shouldDismissUnavailableRequest: Bool {
        // AppScene owns the read-only review even if it never reached setup.
        guard config.preparation?.unfundedSource == nil, let request = flow.incomingPaymentRequest else { return false }
        return Self.shouldDismissUnavailableRequest(
            root: currentRoot,
            path: flow.navigationPath,
            isSubmittingPayment: flow.isSubmittingPayment,
            isAvailable: !paymentRequests.isOver(request.id)
        )
    }

    /// Whether Back left manual entry for a Confirm that no longer has a payment.
    static func returnsToEmptiedConfirm(root: SendRoute, oldPath: [SendRoute], newPath: [SendRoute], hasPaymentTarget: Bool) -> Bool {
        !hasPaymentTarget && oldPath.last == .manual && newPath.count < oldPath.count && (newPath.last ?? root) == .confirm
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
        isSubmittingPayment: Bool
    ) -> Bool {
        isCurrentPresentation && !didFinish && !isSubmittingPayment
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
            isSubmittingPayment: flow.isSubmittingPayment
        )
        guard flow.releaseContactSelection(app: app, presentationID: config.presentationID, canRelease: canRelease) else { return }
        resetRecipientChoices()
    }

    /// Clears what was picked for a recipient that is gone, also its fee.
    private func resetRecipientChoices() {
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
        // The reset cleared the rate and setup does not run again, so Confirm would wait for it forever. A link that can't be
        // read leaves this sheet open with the app's Send no longer its own, and the next code needs the rate then too.
        loadMissingFeeRate()
    }

    private func loadMissingFeeRate() {
        flow.feeRateReloadTask = Task {
            await wallet.loadMissingFeeRate(isCurrentSend: { isCurrentPresentation && !flow.didFinish && !flow.isSubmittingPayment })
        }
    }

    private func canApplyFeeRate(defaultSpeed: TransactionSpeed) -> Bool {
        Self.canApplyReloadedFeeRate(
            ownsSend: isCurrentPresentation && !flow.didFinish && ownsSendState,
            selectedSpeed: wallet.selectedSpeed,
            defaultSpeed: defaultSpeed,
            feeRate: wallet.selectedFeeRateSatsPerVByte,
            isSubmittingPayment: flow.isSubmittingPayment
        )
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
    static let syncTimeoutSeconds: TimeInterval = 20

    /// Show sync overlay when node is not ready for payments
    /// For lightning: need node running AND at least one usable channel (peer connected).
    /// If there are no channels at all, we should NOT wait behind the sync UI – that's a capacity issue, not a sync issue.
    /// For onchain: only need node running.
    private var shouldShowSyncOverlay: Bool {
        if isPreparingRequest || hwSend.isActive || flow.isResumingAcceptedOrdinarySend || app.paykitUsesUsdt {
            return false
        }
        let route = flow.navigationPath.last ?? currentRoot
        // A Spark payment can be submitted before the node runs, and its balance then no longer covers it
        if !Self.reviewsBitcoinTarget(route) || hasSubmittedPayment {
            return false
        }
        if let waits = Self.contactPaymentWaits(
            awaitsNode: holdsContactPayment,
            picksSourceOnAmount: app.contactPaymentPicksSource && currentRoot == .amount && flow.navigationPath.isEmpty,
            isNodeRunning: wallet.nodeLifecycleState == .running
        ) {
            return waits
        }
        if flow.earlierSendQuestion != nil {
            return true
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
            hasAnyChannels: Self.channelCanPay(app.contactPaymentContext, paysBySwap: app.paykitSwapRoute != nil)
                && ((wallet.channels?.isEmpty == false) || wallet.channelCount > 0)
                && Self.waitsForChannels(
                    wasSentBefore: app.wasSentBefore,
                    channelsCouldPay: channelsCouldPayScannedInvoice,
                    hasWaited: flow.channelWaitExpired
                ),
            hasUsableChannels: wallet.hasUsableChannels,
            sparkCanPay: sparkCanPayScannedInvoice || (route == .amount && sparkTakesScannedAmount),
            isPaykitPayment: app.contactPaymentContext != nil && !sparkAlonePaysScannedInvoice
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
        flow.didFinish || flow.isSubmittingPayment || Self.isPastSubmission(
            flow.navigationPath.last ?? currentRoot,
            quickPayStarted: Self.hasQuickPayStarted(
                sessionID: quickPaySessionID,
                paymentHash: app.scannedLightningInvoice?.paymentHash.hex ?? ""
            )
        )
    }

    /// Whether this send ends once an earlier payment to its contact went through: not after it submitted one of its own, whose end it
    /// shows.
    static func closesForEarlierPayment(_ flow: SendPresentationState, hasSubmitted: Bool) -> Bool {
        !hasSubmitted && !flow.showsResult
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
             .unclearPending, .success, .recoveredSuccess, .failure, .quickpay, .lnurlWithdrawFailure:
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

    /// A Lightning payment Spark can pay goes ahead without the node, unless it is made through Paykit, which pays nothing
    /// before the node runs but what Spark alone pays. Otherwise the node must run, and a Lightning payment over channels waits
    /// for a usable one. With no channels at all there is nothing to sync into, so validation reports the missing capacity instead.
    static func waitsForNode(
        isNodeRunning: Bool, isLightningPayment: Bool, hasAnyChannels: Bool, hasUsableChannels: Bool, sparkCanPay: Bool,
        isPaykitPayment: Bool = false
    ) -> Bool {
        if isLightningPayment, sparkCanPay, isNodeRunning || !isPaykitPayment {
            return false
        }
        guard isNodeRunning else { return true }
        guard isLightningPayment, hasAnyChannels, !sparkCanPay else { return false }
        return !hasUsableChannels
    }

    /// Whether the review waits for channels that still connect. It doesn't once its invoice was sent. While that can't be told,
    /// it waits once and only for channels that could pay, as Savings is on offer meanwhile.
    static func waitsForChannels(wasSentBefore: Bool?, channelsCouldPay: Bool, hasWaited: Bool) -> Bool {
        guard let wasSentBefore else { return channelsCouldPay && !hasWaited }
        return !wasSentBefore
    }

    /// Whether a channel can pay from Spending. A contact or a request that only takes an address is paid by Spark, or by a swap
    /// over a channel.
    static func channelCanPay(_ context: ContactPaymentContext?, paysBySwap: Bool) -> Bool {
        guard let context, !paysBySwap else { return true }
        return context.destinations.contains { $0.kind?.isLightning == true }
    }

    /// Whether a request Spark surely can't send over Lightning is refused before the node runs. One that also takes an address
    /// waits, as only the node's sync tells of a deposit that came while the app was closed. So does one while a transfer runs,
    /// as the node may find its channel open, and one while Spark hasn't synced since the app was away. A channel the node read
    /// counts also before its number is saved.
    static func refusesWithoutNode(
        takesAddress: Bool, takesUsdt: Bool, sparkDepositSats: UInt64, isSparkExiting: Bool, isSparkBalanceOld: Bool,
        hasKnownChannel: Bool, hasActiveTransfer: Bool
    ) -> Bool {
        !takesAddress && !takesUsdt && sparkDepositSats == 0 && !isSparkExiting && !isSparkBalanceOld && !hasKnownChannel
            && !hasActiveTransfer
    }

    /// Whether a contact's payment waits before its review, nil when the rules for every payment decide. One read while the
    /// node was off is read again first. Amount, where the source is picked, waits only for the node, which tells what each
    /// source can send.
    static func contactPaymentWaits(awaitsNode: Bool, picksSourceOnAmount: Bool, isNodeRunning: Bool) -> Bool? {
        if awaitsNode {
            return true
        }
        return picksSourceOnAmount ? !isNodeRunning : nil
    }

    /// Whether a contact's payment read while the node was off can be read again: Spark alone pays it, or the node runs, and
    /// a channel is usable when only a channel could pay its Lightning endpoint. After the wait for one timed out it is read
    /// without.
    static func canReadContactPaymentAgain(
        isNodeRunning: Bool, takesLightning: Bool, hasAnyChannels: Bool, hasUsableChannels: Bool, sparkCanPay: Bool, ignoreChannelWait: Bool,
        sparkAlonePays: Bool = false
    ) -> Bool {
        sparkAlonePays || isNodeRunning && (ignoreChannelWait || !takesLightning || !hasAnyChannels || hasUsableChannels || sparkCanPay)
    }

    /// Nothing judges, funds or pays a contact's payment read while the node was off until it was read again.
    private var holdsContactPayment: Bool {
        app.contactPaymentAwaitsNode || flow.isReadingHeldPayment || config.preparation?.unfundedSource != nil
    }

    /// A request's invoice that Spark alone pays doesn't wait for the node, as any other invoice Spark can pay.
    private var sparkAlonePaysScannedInvoice: Bool {
        // Asked first: it reads what the view observes of Spark and of the selected source.
        guard sparkCanPayScannedInvoice, app.contactPaymentContext?.incomingPaymentRequest != nil, app.lnurlPayData == nil,
              let invoice = app.scannedLightningInvoice
        else { return false }
        return app.sparkAlonePays(bolt11: invoice.bolt11, amountSats: requestedSats)
    }

    /// Whether Spark alone pays the request that waits for the node, so it is read again without it.
    private func sparkAlonePaysHeldRequest(_ context: ContactPaymentContext) -> Bool {
        guard flow.sparkAloneReadContextId != context.id, context.incomingPaymentRequest != nil,
              let bolt11 = context.destination(.bolt11)?.value
        else { return false }
        return app.sparkAlonePays(bolt11: bolt11, amountSats: context.requestedSats(.bolt11))
    }

    /// Spending can't pay a code whose invoice expired, also while the code waited, such as for a channel. A review that was
    /// checked, or is being swiped, no longer changes for that.
    private var isExpiredCode: Bool {
        guard let invoice = app.unifiedInvoiceOnLightning else { return false }
        return invoice.isExpired || !flow.hasValidatedAfterSync && !flow.swipeHoldsSource && invoice.hasExpiredByNow
    }

    /// Spark pays without channels, so a channel that is still reconnecting is no reason to wait.
    private var sparkCanPayScannedInvoice: Bool {
        guard !isExpiredCode, Self.spendingPays(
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
        !isExpiredCode && LightningService.channelsCover(amountSats: scannedLightningAmountSats, channels: wallet.channels ?? [])
    }

    /// As `channelsCanPayScannedInvoice`, but once their peers are back, too. Channels that aren't read yet may.
    private var channelsCouldPayScannedInvoice: Bool {
        !isExpiredCode && wallet.channels.map { LightningService.outboundSats($0) > scannedLightningAmountSats } ?? true
    }

    private var scannedLightningAmountSats: UInt64 {
        Self.deferredLightningAmount(
            requested: nil,
            invoiceSats: app.scannedLightningInvoice?.amountSatoshis ?? 0,
            enteredSats: wallet.sendAmountSats
        )
    }

    /// Spark only pays when Spending does: a unified invoice switched to Savings keeps its Lightning invoice, so Savings
    /// still waits for the node, as `sparkTakesScannedAmount` does.
    static func spendingPays(hasOnchainInvoice: Bool, paysFromSpending: Bool) -> Bool {
        !hasOnchainInvoice || paysFromSpending
    }

    /// The LNURL that is paid, whose limits and balance the first sync checks: none for a payment that goes on-chain from
    /// Savings, or from Spending through Spark.
    static func paidLnurl(app: AppViewModel) -> LnurlPayData? {
        let paysFromSpending = app.selectedWalletToPayFrom == .lightning
        guard app.paykitRoute?.serviceLeg == nil,
              spendingPays(hasOnchainInvoice: app.scannedOnchainInvoice != nil, paysFromSpending: paysFromSpending) else { return nil }
        return app.lnurlPayData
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
        Sheet(id: .send, data: config) {
            content
                .onChange(of: flow.navigationPath.last ?? currentRoot) { _, route in
                    config.preparation?.firstPayment?.opened(route)
                }
        }
        .animation(.easeInOut(duration: 0.3), value: shouldShowSyncOverlay)
        .interactiveDismissDisabled(!hwSend.canLeave || flow.holdsDrag)
        .modifier(PayAgainAlert(
            presentationID: config.presentationID,
            canLeave: { isCurrentPresentation && Self.closesForEarlierPayment(flow, hasSubmitted: hasSubmittedPayment) }
        ))
        .modifier(HardwareCodeRefusalAlert(refusal: codeRefusal, onRead: leaveRefusedCode))
        .onChange(of: flow.swipeHoldsSource) { _, holds in
            // A swipe that ended under the overlay without paying hands its pending recheck back to Confirm
            if !holds {
                runDeferredSpendingRecheck()
            }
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
            guard shouldDismiss, let request = flow.incomingPaymentRequest else { return }
            closeReview(of: request)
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
            // A speed picked on a fee page is not taken when the payer leaves that page before its rate has come, or goes
            // on from the list to the custom fee
            if let left = oldPath.last, left == .feeRate || left == .feeCustom,
               newPath.count < oldPath.count || newPath.last == .feeCustom
            {
                wallet.dropPendingFeeRateChoice()
                // The rate of the speed that is back can have come during the pick and was dropped. Savings' Confirm asks for
                // it again, a hardware wallet's doesn't.
                if hwSend.isActive {
                    loadMissingFeeRate()
                }
            }
            // Continue drops the payment before it has read the new recipient, so Back can find a Confirm with nothing on it. Nor
            // does Confirm show an LNURL it read, which has pages of its own.
            // This comes before the checks below, which stop where there is no payment.
            if Self.returnsToEmptiedConfirm(
                root: currentRoot, oldPath: oldPath, newPath: newPath,
                hasPaymentTarget: app.paykitUsesUsdt || app.scannedLightningInvoice != nil || app.scannedOnchainInvoice != nil
            ) {
                replaceRootRoute(with: .options)
            }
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
                adoptSendState()
                // The scan ends the load Amount started for the code before. Savings' Confirm asks for a missing rate itself,
                // a hardware wallet's doesn't.
                if hwSend.isActive, !wallet.feeRateLoadFailed {
                    loadMissingFeeRate()
                }
            }
        }
        .task(id: config.preparation?.resolvedRoute) {
            if let preparation = config.preparation {
                preparation.appeared()
                if preparation.unfundedSource != nil {
                    preparation.isSuspendedForAppLock = false
                    return
                }
                guard let route = preparation.resolvedRoute,
                      preparation.ownsResolvedContext(identity: PaykitWalletService.openWalletIdentity, app: app, sheets: sheets)
                else { return }
                preparation.isSuspendedForAppLock = false
                flow.rootRoute = route
            }
            setUpSend()
        }
        .onChange(of: canReadHeldPayment, initial: true) {
            readHeldPayment()
        }
        .onChange(of: heldRequestTooLow, initial: true) { _, amountSats in
            guard let amountSats else { return }
            Logger.info("A payment request lacks Spending funds", context: "SendSheet")
            // The same words as once the node runs.
            showInsufficientSpendingToast(invoiceAmount: amountSats, spendingBalance: SparkManager.shared.balanceSats)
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
        } else if config.preparation?.unfundedSource != nil {
            viewForRoute(.confirm)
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

    /// Why the hardware wallet doesn't pay the last code of this Send, while no other Send took its place.
    private var codeRefusal: HardwareCodeRefusal? {
        guard isCurrentPresentation, let refusal = app.hardwareCodeRefusal, refusal.presentationID == config.presentationID else { return nil }
        return refusal
    }

    /// Back to where the code was entered, with nothing of it left.
    private func leaveRefusedCode() {
        guard codeRefusal != nil else { return }
        app.endHardwareCodeRefusal(in: config.presentationID)
        app.resetManualEntryInput()
        // Otherwise a link came meanwhile, and what it brings stays
        if ownsSendState {
            app.resetSendState(ownerID: config.presentationID)
        }
        // The amount, tags and fee are this Send's also then, as a link's own Send starts without any
        resetRecipientChoices()
        flow.navigationPath = Array(flow.navigationPath.prefix(while: { $0 == .manual }))
    }

    private func cleanup() {
        // Content recreation keeps the presentation, its setup and its payment operation alive.
        guard !isCurrentPresentation || config.preparation?.isSuspendedForAppLock == true,
              !flow.didFinish else { return }
        flow.feeRateReloadTask?.cancel()
        flow.feeRateReloadTask = nil
        let retainsReview = config.preparation?.retainReviewOnAppLock(
            root: currentRoot,
            path: flow.navigationPath,
            isSubmittingPayment: flow.isSubmittingPayment || flow.isReadingHeldPayment,
            isHardwarePayment: hwSend.isActive,
            identity: PaykitWalletService.openWalletIdentity,
            app: app,
            sheets: sheets
        ) == true
        if isCurrentPresentation, !retainsReview {
            return
        }
        flow.setupTask?.cancel()
        flow.setupTask = nil
        flow.setupFeeRateTask?.cancel()
        flow.setupFeeRateTask = nil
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
        app.endHardwareCodeRefusal(in: config.presentationID)
        if isPreparingRequest {
            return
        }
        flow.incomingPaymentRequest = nil
        // A scan may have replaced this send's state before its dismiss animation finishes. The reset's owner is available
        // synchronously, even before SwiftUI delivers onChange.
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
        // Prepared requests bind after resolution. Embedded presentations bind on first setup.
        let canUsePayment = config.preparation != nil || flow.ownedSendStateGeneration == nil || ownsSendState
        let request = app.contactPaymentContext?.incomingPaymentRequest
        if canUsePayment, let request {
            if !tagManager.consumePreservedTags(for: request.id) {
                tagManager.clearSelectedTags()
            }
            guard !paymentRequests.isOver(request.id) else {
                app.resetSendState(ownerID: config.presentationID)
                closeReview(of: request)
                return
            }
            if let identity = PaykitWalletService.openWalletIdentity {
                PaykitShownRequests.keychain.markShown(request.id, identity: identity)
            }
            wallet.sendAmountSats = requestedSats
            flow.incomingPaymentRequest = request
        } else if request == nil {
            tagManager.clearSelectedTags()
        }
        flow.hasValidatedAfterSync = false
        flow.fallbackAwaitsSavings = false
        flow.earlierSendQuestion = nil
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
        flow.setupFeeRateTask?.cancel()
        flow.setupFeeRateTask = nil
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
                            replaceRootRoute(with: .onchainOperationPending(context))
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
            let speed = settings.defaultTransactionSpeed
            if app.selectedWalletToPayFrom == .lightning {
                // Spending needs no fee rate, and its server can take half a minute to not answer
                flow.setupFeeRateTask = Task { await loadSetupFeeRate(speed: speed) }
            } else {
                await loadSetupFeeRate(speed: speed)
            }
            guard !Task.isCancelled else { return }
            // Savings can't be read while the node is off, which would look like a reason to pay from a hardware wallet
            if !holdsContactPayment, await pickRequestFunding(), !shouldShowSyncOverlay {
                validatePaymentAfterSync()
            }
        }
    }

    private func loadSetupFeeRate(speed: TransactionSpeed) async {
        do {
            try await wallet.loadFeeRateWithRetry(speed: speed, isCurrentSend: { canApplyFeeRate(defaultSpeed: speed) })
        } catch is CancellationError {
            return
        } catch {
            Logger.error("Failed to set default fee rate: \(error)")
        }
    }

    /// A new target gets its own deferred validation, channel timeout and QuickPay hold, not the previous target's.
    private func adoptSendState() {
        guard flow.ownedSendStateGeneration != app.sendStateGeneration else { return }
        flow.ownedSendStateGeneration = app.sendStateGeneration
        flow.hasValidatedAfterSync = false
        flow.fallbackAwaitsSavings = false
        flow.earlierSendQuestion = nil
        flow.rechecksSpendingOnConfirm = false
        flow.channelWaitExpired = false
        flow.quickPayAwaitsValidation = false
    }

    /// Picks the hardware wallet for a request Savings can't pay. Returns whether the request can be validated then.
    private func pickRequestFunding() async -> Bool {
        guard let request = flow.incomingPaymentRequest,
              app.contactPaymentContext?.requiresAssetSelection != true || app.paykitPaymentTerms != nil,
              isCurrentIncomingRequest(request.id), let amount = (app.paykitPaymentTerms ?? app.paykitDestination)?.units,
              await selectHardwareFundingSourceIfNeeded(amountSats: amount, requestId: request.id)
        else { return false }
        return isCurrentIncomingRequest(request.id)
    }

    /// Whether a contact's payment that was opened while the node was off can be read again. The sheet observes this, so it
    /// is read as soon as the node, a channel or Spark allows it.
    private var canReadHeldPayment: Bool {
        guard app.contactPaymentAwaitsNode, !flow.isReadingHeldPayment, !app.isHandlingScannedData, flow.didStartSetup,
              isCurrentPresentation, !isPreparingRequest, !hasSubmittedPayment, !flow.isResumingAcceptedOrdinarySend,
              Self.reviewsBitcoinTarget(flow.navigationPath.last ?? currentRoot), let context = app.contactPaymentContext
        else { return false }
        // Asked for here so it is observed: until Spark connects, `LightningService` has no rail to observe.
        _ = (SparkManager.shared.isReady, SparkManager.shared.balanceSats, SparkManager.shared.canPayAlone)
        return Self.canReadContactPaymentAgain(
            isNodeRunning: wallet.nodeLifecycleState == .running,
            takesLightning: context.destinations.contains { $0.kind?.isLightning == true },
            hasAnyChannels: (wallet.channels?.isEmpty == false) || wallet.channelCount > 0,
            hasUsableChannels: wallet.hasUsableChannels,
            sparkCanPay: LightningService.shared.canSend(amountSats: app.contactLightningSats(context)),
            ignoreChannelWait: flow.channelWaitExpired,
            sparkAlonePays: sparkAlonePaysHeldRequest(context)
        )
    }

    /// A held request the node's start can't make payable can show its shortfall at once.
    private var heldRequestTooLow: UInt64? {
        guard app.contactPaymentAwaitsNode, wallet.nodeLifecycleState != .running, !flow.isReadingHeldPayment,
              !app.isHandlingScannedData, flow.didStartSetup, isCurrentPresentation, !isPreparingRequest, !hasSubmittedPayment,
              !flow.isResumingAcceptedOrdinarySend, Self.reviewsBitcoinTarget(flow.navigationPath.last ?? currentRoot),
              let context = app.contactPaymentContext, context.incomingPaymentRequest != nil,
              let amountSats = [PaykitDestinationKind.bolt11, .lnurl].compactMap({ context.requestedSats($0) }).min()
        else { return nil }
        let spark = SparkManager.shared
        // Asked for here so it is observed: until Spark connects, `LightningService` has no rail to observe.
        _ = (spark.isReady, spark.balanceSats, spark.canPayAlone)
        guard Self.refusesWithoutNode(
            takesAddress: context.destination(.onchain) != nil,
            takesUsdt: context.destination(.usdt) != nil && settings.isUsdtEnabled,
            sparkDepositSats: spark.pendingDepositSats,
            isSparkExiting: spark.isExiting,
            isSparkBalanceOld: spark.isBalanceFromBeforeAway,
            hasKnownChannel: wallet.channels?.isEmpty == false,
            hasActiveTransfer: (try? TransferStorage.shared.getActiveTransfers().isEmpty) != true
        ), LightningService.shared.sparkAloneCannotPay(amountSats: amountSats, bolt11: context.destination(.bolt11)?.value)
        else { return nil }
        return amountSats
    }

    /// Reads a contact's payment that was opened while the node was off again, as if it was opened now, since what can pay
    /// it is only known with the node. It stays held until its source is picked, and longer if the node stops meanwhile.
    private func readHeldPayment() {
        guard canReadHeldPayment, let context = app.contactPaymentContext else { return }

        func isCurrent() -> Bool {
            !Task.isCancelled && isCurrentPresentation && !hasSubmittedPayment && !flow.isResumingAcceptedOrdinarySend &&
                app.ownsContactPaymentContext(context)
        }
        let ignoresChannelWait = flow.channelWaitExpired
        if wallet.nodeLifecycleState != .running {
            flow.sparkAloneReadContextId = context.id
        }
        let setupTask = flow.setupTask
        flow.isReadingHeldPayment = true
        flow.setupTask = Task {
            defer { flow.isReadingHeldPayment = false }
            await setupTask?.value
            guard isCurrent() else { return }
            do {
                try await app.handleScannedData(
                    PaykitDestination.paymentRequest(from: context.destinations),
                    claimedContactPaymentContext: context,
                    alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats,
                    hasSyncedSavings: wallet.hasSyncedOnchainSinceStart,
                    sendPresentationID: config.presentationID,
                    isCurrentScan: isCurrent
                )
            } catch {
                guard isCurrent(), !(error is CancellationError) else { return }
                Logger.warn("Failed to read a contact's payment again: \(error)", context: "SendSheet")
                closeHeldPayment(context, error: error)
                return
            }
            guard isCurrent(), !app.contactPaymentAwaitsNode else { return }
            guard let route = PaymentNavigationHelper.contactPaymentRoute(app: app, currency: currency, settings: settings) else {
                closeHeldPayment(context, error: nil)
                return
            }
            // Before the change is observed, which would take back what is decided here
            adoptSendState()
            flow.channelWaitExpired = ignoresChannelWait
            showHeldPayment(at: route)
            if context.incomingPaymentRequest != nil {
                wallet.sendAmountSats = requestedSats
                guard await pickRequestFunding() else { return }
            }
            flow.isReadingHeldPayment = false
            if ignoresChannelWait || !shouldShowSyncOverlay {
                validatePaymentAfterSync(ignoreChannelWait: ignoresChannelWait)
            }
        }
    }

    /// Closes the review of a request that can't be paid any more, and says why. Once the user closed Send there is nothing
    /// to close or say.
    private func closeReview(of request: PaykitIncomingRequest) {
        guard isCurrentPresentation else { return }
        paymentRequests.obstacleClosingReview(of: request).toast(in: app)
        sheets.hideSheetIfActive(.send, reason: "Incoming payment request is no longer available")
    }

    private func showHeldPayment(at route: SendRoute) {
        if config.preparation?.resolvedRoute != nil {
            _ = config.preparation?.complete(route: route, identity: PaykitWalletService.openWalletIdentity, app: app, sheets: sheets)
        }
        guard route != flow.navigationPath.last ?? currentRoot else { return }
        if flow.navigationPath.isEmpty {
            replaceRootRoute(with: route)
        } else {
            flow.navigationPath = flow.navigationPath.dropLast() + [route]
        }
    }

    /// Says why the payment can't be made now that the node runs, unless reading it did already.
    private func closeHeldPayment(_ context: ContactPaymentContext, error: Error?) {
        guard config.preparation?.unfundedSource == nil else { return }
        if context.incomingPaymentRequest != nil {
            if error == nil, let source = app.unfundedSource, keepUnfundedRequest(source) {
                return
            }
            if let error = error as? PaykitAmountError {
                app.toast(error)
            } else if !app.didRejectScannedPayment, let request = context.incomingPaymentRequest {
                paymentRequests.obstacleClosingReview(of: request).toast(in: app)
            }
        } else if let error {
            PaymentNavigationHelper.tellContactUnread(error, in: app)
        }
        sheets.hideSheet()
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
                storedBalanceSats: LightningService.shared.balances?.spendableOnchainBalanceSats ?? 0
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
        // Without a channel, only an on-chain endpoint can still be paid, and the payment is read again for it
        if app.contactPaymentAwaitsNode, wallet.nodeLifecycleState == .running, app.contactPaymentContext?.destination(.onchain) != nil {
            flow.channelWaitExpired = true
            return
        }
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
            // Its answer goes on with the timeout
            guard flow.earlierSendQuestion == nil else { return }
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
        max(LightningService.shared.balances?.spendableOnchainBalanceSats ?? 0, hwWalletManager.maximumFundingBalanceSats)
    }

    /// The node's Savings can predate a deposit until its on-chain wallet syncs after it starts, so a refusal waits for
    /// that sync, and the validation runs again when it lands.
    static func defersSavingsRefusal(invoiceAmount: UInt64, onchainBalance: UInt64, hasSyncedOnchain: Bool) -> Bool {
        guard !hasSyncedOnchain else { return false }
        return invoiceAmount > 0 ? onchainBalance < invoiceAmount : onchainBalance == 0
    }

    /// Validates the onchain request amount and balance, showing setup failure feedback when invalid.
    private func validateOnchainBalance(invoiceAmount: UInt64, onchainBalance: UInt64) -> Bool {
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
                showPaymentSetupFailure(
                    title: t("other__pay_insufficient_savings"),
                    description: t(
                        "other__pay_insufficient_savings_amount_description",
                        variables: ["amount": CurrencyFormatter.formatSats(amountNeeded)]
                    ),
                    accessibilityIdentifier: "InsufficientSavingsToast",
                    unfundedSource: .onchain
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
            accessibilityIdentifier: "InsufficientSpendingToast",
            unfundedSource: .lightning
        )
    }

    private func keepUnfundedRequest(_ source: WalletType) -> Bool {
        guard isCurrentPresentation, !hasSubmittedPayment, !isExpiredCode, let preparation = config.preparation,
              let request = preparation.request, !paymentRequests.isOver(request.id) else { return false }
        return preparation.showUnfundedRequest(source, identity: PaykitWalletService.openWalletIdentity, app: app, sheets: sheets)
    }

    private func showPaymentSetupFailure(
        title: String, description: String, accessibilityIdentifier: String, unfundedSource: WalletType? = nil
    ) {
        guard config.preparation?.unfundedSource == nil else { return }
        app.toast(
            type: .error,
            title: title,
            description: description,
            accessibilityIdentifier: accessibilityIdentifier
        )
        if let unfundedSource, keepUnfundedRequest(unfundedSource) {
            return
        }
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
    /// A unified invoice falls back only with `isSurelyUnsent`, which `askForEarlierSend` passes.
    @discardableResult
    private func validatePaymentAfterSync(ignoreChannelWait: Bool = false, isSurelyUnsent: Bool = false) -> PaymentValidationResult {
        guard !flow.isResumingAcceptedOrdinarySend, app.wasSentBefore != true else { return .ready }
        guard !holdsContactPayment else { return .waiting }
        flow.fallbackAwaitsSavings = false
        if app.paykitUsesUsdt || (app.contactPaymentPicksSource && currentRoot == .amount && flow.navigationPath.isEmpty) {
            flow.hasValidatedAfterSync = true
            return .ready
        }
        let request = app.contactPaymentContext?.incomingPaymentRequest
        let requestedAmount = requestedSats
        if request != nil && requestedAmount == nil {
            app.toast(PaykitAmountError.rateUnavailable)
            return .failed
        }

        if let lnurlPayData = Self.paidLnurl(app: app), let requestedAmount {
            guard app.validateLnurlAmount(lnurlPayData, amountSats: requestedAmount) else {
                sheets.hideSheet()
                flow.hasValidatedAfterSync = true
                return .failed
            }
            guard LightningService.shared.canSend(amountSats: requestedAmount) else {
                if app.requestAwaitsChannel(amountSats: requestedAmount, ignoreChannelWait: ignoreChannelWait) {
                    return .waiting
                }
                let spendingBalance = (LightningService.shared.balances?.totalLightningBalanceSats ?? 0)
                    + (LightningService.shared.channelFreeRail?.balanceSats ?? 0)
                showInsufficientSpendingToast(invoiceAmount: requestedAmount, spendingBalance: spendingBalance)
                flow.hasValidatedAfterSync = true
                return .failed
            }

            flow.hasValidatedAfterSync = true
            return .ready
        }

        if app.lnurlPayAwaitsChannels, let lnurlPayData = Self.paidLnurl(app: app) {
            switch app.lnurlPayRoom(lnurlPayData) {
            case .soon where app.sendAwaitsChannels:
                return .waiting
            case .now, .soon:
                app.lnurlPayAwaitsChannels = false
            case .never:
                app.showLnurlPayNoCapacity()
                sheets.hideSheet()
                flow.hasValidatedAfterSync = true
                return .failed
            }
        }

        // Validate lightning payment if present
        if let lightningInvoice = app.scannedLightningInvoice {
            // For lightning, if we have channels but none are usable yet, wait for them
            // to become usable. If there are no channels at all, or channels are already
            // usable, proceed with validation/fallback.
            // Use channelCount as fallback in case channels array is nil but count is cached
            let hasAnyChannels = (wallet.channels?.isEmpty == false) || wallet.channelCount > 0
            if hasAnyChannels, !wallet.hasUsableChannels, !ignoreChannelWait, !sparkCanPayScannedInvoice, !isExpiredCode {
                // We have channels but none usable yet → wait
                return .waiting
            }

            // Check if we can afford the lightning payment
            let paymentAmount = Self.deferredLightningAmount(
                requested: requestedAmount,
                invoiceSats: lightningInvoice.amountSatoshis,
                enteredSats: wallet.sendAmountSats
            )
            let canSend = !isExpiredCode && LightningService.shared.canSend(amountSats: paymentAmount)

            if !canSend {
                // For unified invoices, fall back to onchain
                if let onchainInvoice = app.scannedOnchainInvoice {
                    if !isSurelyUnsent, app.unifiedInvoiceOnLightning != nil {
                        askForEarlierSend()
                        return .waiting
                    }
                    let savingsAmount = request == nil
                        ? onchainInvoice.amountSatoshis
                        : app.contactPaymentContext?.requestedSats(.onchain) ?? onchainInvoice.amountSatoshis
                    // A request below the on-chain minimum is refused on its amount alone
                    if request == nil || savingsAmount >= Env.dustLimit, Self.defersSavingsRefusal(
                        invoiceAmount: savingsAmount,
                        onchainBalance: currentOnchainBalanceSats,
                        hasSyncedOnchain: wallet.hasSyncedOnchainSinceStart
                    ) {
                        // Confirm routes a contact payment itself
                        flow.fallbackAwaitsSavings = app.contactPaymentContext == nil
                        return .waiting
                    }

                    // Switch to onchain wallet type, for the amount the address of a code asks for
                    let paidInstantly = wallet.selectedSpeed == .instant
                    app.payOnchain(from: wallet)
                    if paidInstantly {
                        loadMissingFeeRate()
                    }
                    app.scannedOnchainInvoice = onchainInvoice
                    app.scannedLightningInvoice = nil

                    let onchainAmount = requestedSats
                    if request != nil && onchainAmount == nil {
                        return .failed
                    }
                    if let onchainAmount {
                        wallet.sendAmountSats = onchainAmount
                    }

                    // Validate onchain balance BEFORE navigating
                    let onchainBalance = max(
                        LightningService.shared.balances?.spendableOnchainBalanceSats ?? 0,
                        hwWalletManager.maximumFundingBalanceSats
                    )
                    guard validateOnchainBalance(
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
                    // A pure Lightning invoice has no Savings fallback.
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
            guard validateOnchainBalance(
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

    /// A unified invoice Spending can't pay stays on Lightning where it was sent before or that can't be told, and is otherwise
    /// validated again, which falls back to Savings.
    private func askForEarlierSend() {
        guard flow.earlierSendQuestion == nil else { return }
        let question = UUID()
        flow.earlierSendQuestion = question
        let generation = app.sendStateGeneration
        Task {
            let staysOnLightning = await app.staysOnLightning(ifStillAsked: {
                flow.earlierSendQuestion == question && !flow.swipeHoldsSource
            })
            guard flow.earlierSendQuestion == question else { return }
            flow.earlierSendQuestion = nil
            guard isCurrentPresentation, app.sendStateGeneration == generation else { return }
            guard !flow.swipeHoldsSource else {
                flow.rechecksSpendingOnConfirm = true
                return
            }
            let route = flow.navigationPath.last ?? currentRoot
            guard !staysOnLightning else {
                if app.wasSentBefore != false, route == .quickpay {
                    showHeldPayment(at: .confirm)
                }
                return
            }
            guard Self.reviewsBitcoinTarget(route), wallet.nodeLifecycleState == .running, !hasSubmittedPayment else { return }
            // The wait for a channel can have run out during the question, which then left the rest to it
            let result = validatePaymentAfterSync(ignoreChannelWait: flow.channelWaitExpired, isSurelyUnsent: true)
            if flow.channelWaitExpired, shouldShowSyncOverlay, Self.timeoutShowsConnectionIssues(fallback: result) {
                flow.syncTimedOut = true
            }
        }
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

    /// What the request costs in sats the way Send pays it now; nil without a request, and for one paid in USDT.
    private var requestedSats: UInt64? {
        guard app.contactPaymentContext?.incomingPaymentRequest != nil, !app.paykitUsesUsdt else { return nil }
        return app.paykitDestination?.units
    }

    private func isCurrentIncomingRequest(_ requestId: PaykitIncomingRequest.ID) -> Bool {
        !Task.isCancelled && isCurrentPresentation && config.preparation?.unfundedSource == nil
            && !hasSubmittedPayment && !paymentRequests.isOver(requestId)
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
    /// reaches Confirm, which routes it from Spending, as a pure on-chain payment's check does. Before this start's first
    /// sync Savings may hold more than it shows, so Confirm waits for that.
    static func rejectsUnfundedOnchainRequest(route: PaykitRouteUi?, hasSyncedSavings: Bool) -> Bool {
        hasSyncedSavings && route?.offersSparkLeg != true
    }

    /// The fee estimate captures the balance before it reads the coins. Repeat once if the first sync overtook it.
    static func requestSavingsEstimate(
        hasSynced: () -> Bool, estimate: () async throws -> UInt64
    ) async throws -> (available: UInt64, synced: Bool) {
        let synced = hasSynced()
        let available = try await estimate()
        if !synced, hasSynced() {
            try Task.checkCancellation()
            let updated = try await estimate()
            return (updated, true)
        }
        return (available, synced)
    }

    private func selectHardwareFundingSourceIfNeeded(
        amountSats: UInt64,
        requestId: PaykitIncomingRequest.ID
    ) async -> Bool {
        guard isCurrentIncomingRequest(requestId) else { return false }
        guard app.selectedWalletToPayFrom == .onchain else { return true }
        // A payment that was to be paid from Spending didn't wait for the rate
        await flow.setupFeeRateTask?.value
        await flow.feeRateReloadTask?.value
        guard isCurrentIncomingRequest(requestId) else { return false }
        guard app.selectedWalletToPayFrom == .onchain,
              let invoice = app.scannedOnchainInvoice,
              let satsPerVByte = wallet.selectedFeeRateSatsPerVByte
        else { return true }

        func isCurrent() -> Bool {
            isCurrentIncomingRequest(requestId) && app.selectedWalletToPayFrom == .onchain &&
                app.scannedOnchainInvoice?.address == invoice.address && wallet.selectedFeeRateSatsPerVByte == satsPerVByte
        }
        let savingsAvailable: UInt64?
        let synced: Bool
        do {
            let result = try await Self.requestSavingsEstimate(hasSynced: { wallet.hasSyncedOnchainSinceStart }) {
                guard isCurrent() else { throw CancellationError() }
                return try await wallet.calculateMaxSendableAmount(
                    address: invoice.address, satsPerVByte: satsPerVByte, isCurrentSend: isCurrent
                )
            }
            savingsAvailable = result.available
            synced = result.synced
        } catch is CancellationError {
            return false
        } catch {
            savingsAvailable = nil
            synced = false
            Logger.error(error, context: "SendSheet failed to estimate Savings availability")
        }
        guard isCurrent() else { return false }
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
                    guard isCurrent() else { return false }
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
                guard isCurrent() else { return false }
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
            guard isCurrent() else { return false }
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
        guard !hasUnavailableSource, Self.rejectsUnfundedOnchainRequest(
            route: app.paykitRoute, hasSyncedSavings: synced && wallet.hasSyncedOnchainSinceStart
        ) else { return true }
        let maximumAvailable = max(savingsAvailable ?? 0, hardwareSources.map(\.available).max() ?? 0)
        _ = validateOnchainBalance(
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
            }, onSubmitted: {
                flow.isUsdtSubmitted = true
            }, initialRecipient: recipient, initialAmount: amount, embedded: true, paymentContext: app.contactPaymentContext,
            nodeState: wallet.nodeLifecycleState,
            sendPayment: app.contactPaymentContext.map { context in { try await payUsdt($0, context: context) } },
            firstPayment: config.preparation?.firstPayment, onBack: {
                if flow.navigationPath.isEmpty {
                    sheets.hideSheet()
                } else {
                    flow.navigationPath.removeLast()
                }
            }, onClose: { sheets.hideSheet() })
                .id(recipient)
        case let .usdtAddress(recipient, amount):
            UsdtSendView(session: flow.usdtSend, onDetails: { id in
                flow.usdtDetails = id
            }, onSubmitted: {
                flow.isUsdtSubmitted = true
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
                preparingRequest: isPreparingRequest ? config.preparation?.request : nil,
                requestPreparation: config.preparation,
                isAmountReviewRequired: $flow.isAmountReviewRequired,
                amountIsRoot: currentRoot == .amount,
                isSetupPending: isConfirmSetupPending,
                firstPayment: config.preparation?.firstPayment,
                onLockChange: { flow.confirmSwipeHolds += $0 ? 1 : -1 },
                onRunChange: { flow.confirmSwipeRuns($0) },
                sheetHasSwipe: { flow.runningConfirmSwipes > 0 },
                onContactRouteSettled: { flow.settledContactRoute = SettledContactRoute(generation: app.sendStateGeneration, source: $0) },
                onDestinationChanged: { await reviewChangedDestination($0) },
                ownsSend: { config.preparation?.unfundedSource == nil && ownsSendState }
            )
        case let .hardwareSign(send):
            HwSendSignView(
                navigationPath: $flow.navigationPath, isSubmittingPayment: $flow.isSubmittingPayment, hwSend: hwSend, send: send,
                presentationID: config.presentationID, isShown: { isCurrentPresentation },
                onDestinationChanged: { await reviewChangedDestination($0) }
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
        case let .pending(paymentHash, retryRoute, paymentRequest):
            SendPendingScreen(
                paymentHash: paymentHash,
                retryRoute: retryRoute,
                paymentRequest: paymentRequest,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                ownsSend: { ownsSendState },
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
        case let .hardwarePending(attemptId, walletId, transactionId):
            SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil,
                routingCacheResetAttempted: flow.routingCacheResetAttempted,
                hardware: .init(attemptId: attemptId, walletId: walletId, transactionId: transactionId),
                navigationPath: $flow.navigationPath
            )
        case .unclearPending:
            SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil,
                routingCacheResetAttempted: flow.routingCacheResetAttempted, isUnclear: true, navigationPath: $flow.navigationPath
            )
        case let .success(paymentId, walletId):
            SendSuccess(paymentId: paymentId, walletId: walletId, isFirstPayment: config.preparation?.firstPayment != nil)
        case let .recoveredSuccess(paymentId, walletId, paysFor):
            SendSuccess(
                paymentId: paymentId,
                walletId: walletId,
                isRecoveredPayment: true,
                // An earlier payment that blocked the first one can end on this screen too.
                isFirstPayment: config.preparation?.firstPayment?.isPaid(by: paysFor) == true
            )
        case let .failure(context):
            SendFailure(
                context: context,
                isFirstPayment: config.preparation?.firstPayment != nil,
                onRetryReady: { didResetRoutingCaches in
                    if didResetRoutingCaches {
                        flow.routingCacheResetAttempted = true
                    }
                    if let requestId = context.incomingPaymentRequestId {
                        await retryIncomingPaymentRequest(requestId)
                    } else {
                        resetNavigationForRetry(context.retryRoute)
                    }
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
                isSetupPending: isConfirmSetupPending,
                firstPayment: config.preparation?.firstPayment,
                onLockChange: { flow.confirmSwipeHolds += $0 ? 1 : -1 },
                onRunChange: { flow.confirmSwipeRuns($0) },
                onDestinationChanged: { await reviewChangedDestination($0) },
                ownsSend: { config.preparation?.unfundedSource == nil && ownsSendState }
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

    /// Pays the reviewed USDT quote through Paykit. Returns once the transfer may be on its way, and throws only when nothing
    /// was sent, so the review is never paid a second time.
    private func payUsdt(_ quote: UsdtQuote, context: ContactPaymentContext) async throws {
        flow.isSubmittingPayment = true
        defer { flow.isSubmittingPayment = false }
        let isShown = { app.ownsContactPaymentContext(context) }
        do {
            let payment = try await PaykitSend(context: context).pay(
                usdt: quote, for: flow.usdtSend, isShown: isShown, onOpen: { flow.navigationPath.append($0) }
            )
            if isShown(), let attempt = payment.attempt {
                app.followPayment(attemptId: attempt.attemptId, context: context)
            }
        } catch is PaykitDestinationChanged {
            await reviewChangedDestination(context)
            // Resets the swipe, so the details now shown get their own swipe.
            throw CancellationError()
        } catch let earlier as PaykitEarlierPaymentOpen {
            await app.askToPayAgain(earlier, for: context)
            throw CancellationError()
        }
    }

    /// Nothing was paid, as the payee's details are others than those reviewed: shows the review again with where the payment
    /// goes now. The user approves that one anew.
    private func reviewChangedDestination(_ context: ContactPaymentContext) async {
        if let request = context.incomingPaymentRequest {
            if await !retryIncomingPaymentRequest(request.id) {
                sheets.hideSheetIfActive(.send, reason: "The request whose payment details changed can't be paid any more")
            }
            return
        }
        guard isCurrentPresentation else { return await PaykitSend(context: context).tellUnsent() }
        guard app.ownsContactPaymentContext(context) else {
            // A link that couldn't be read emptied Send while the hardware wallet signed, so no review is left to show again.
            PaymentNavigationHelper.tellContactNotOpened(.error, t("wallet__contact_pay_refused"), in: app)
            sheets.hideSheetIfActive(.send, reason: "The payment a hardware wallet signed can't be reviewed again")
            return
        }
        let amount = app.paykitUsesUsdt ? app.paykitReviewedAmount : wallet.sendAmountSats.map { PaykitAmount(asset: .btc, atomic: $0) }
        guard let amount else { return }
        let method = app.paykitPaymentMethod
        let isQuoted = app.paykitSwapRoute != nil || app.paykitRoute?.serviceLeg != nil
        do {
            let isUnchanged = try await app.previewContactPayment(amount, again: true, hwSend: hwSend)
            guard isCurrentPresentation, app.ownsContactPaymentContext(context) else { throw CancellationError() }
            // Another way to pay has its own fee or limits, and a service's quote was for the old address, so those start
            // from the amount again.
            let review: SendRoute? = if isUnchanged || !isQuoted && app.paykitPaymentMethod == method {
                contactReview(amount: amount)
            } else {
                PaymentNavigationHelper.contactPaymentRoute(app: app, currency: currency, settings: settings)
            }
            showContactReview(review ?? .amount)
        } catch {
            guard isCurrentPresentation, app.ownsContactPaymentContext(context) else {
                // Send left the payment before it could show the new review, so nothing else says that it sent nothing.
                return await PaykitSend(context: context).tellUnsent()
            }
            guard !(error is CancellationError) else { return }
            Logger.warn("No new review for a contact's payment: \(error)", context: "SendSheet")
            PaymentNavigationHelper.tellContactNotOpened(.error, AppViewModel.toastDescription(for: error), in: app)
        }
    }

    private func contactReview(amount: PaykitAmount) -> SendRoute? {
        switch app.paykitPaymentMethod {
        case .usdt: app.paykitDestination.map { .usdt(recipient: $0.value, amount: amount.inputValue) }
        case .lnurl: .lnurlPayConfirm
        case .bolt11, .onchain: .confirm
        }
    }

    private func showContactReview(_ route: SendRoute) {
        let next = PaymentNavigationHelper.replacingReview(in: flow.navigationPath, root: currentRoot, with: route)
        if next.root != currentRoot {
            replaceRootRoute(with: next.root)
        }
        flow.navigationPath = next.path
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

    /// Where a contact is paid that replaced its LNURL by other details, starting from the amount again; nil when nothing is
    /// left to pay.
    static func routeWithoutLnurl(app: AppViewModel, currency: CurrencyViewModel, settings: SettingsViewModel) -> SendRoute? {
        guard let context = app.contactPaymentContext, context.incomingPaymentRequest == nil else { return nil }
        return PaymentNavigationHelper.contactPaymentRoute(app: app, currency: currency, settings: settings)
    }

    private func exitMissingLnurlPayment() {
        if let route = Self.routeWithoutLnurl(app: app, currency: currency, settings: settings) {
            showContactReview(route)
            return
        }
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

    /// Opens the request again with the ways to pay it now. False, after the user was told why, when it can't be paid any more.
    @discardableResult
    private func retryIncomingPaymentRequest(_ requestId: PaykitIncomingRequest.ID) async -> Bool {
        // The payment that failed can have changed it.
        await paymentRequests.loadForRetry(of: requestId)
        guard isCurrentPresentation else { return true }
        if let obstacle = paymentRequests.obstacle(toPaying: requestId) {
            obstacle.toast(in: app)
            return false
        }
        guard let request = paymentRequests.incoming.first(where: { $0.id == requestId }) else { return true }
        app.resetSendState(ownerID: config.presentationID)
        wallet.resetSendState(speed: settings.defaultTransactionSpeed)
        paymentRequests.open(
            request, inPlaceOfSheetIn: sheets, reason: "Retrying incoming payment request with fresh payment details"
        )
        return true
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
        OnchainAddress.isSame(address, other.address) && amountSats == other.amountSats && hardwareFunding == other.hardwareFunding
    }
}

struct SettledContactRoute: Equatable {
    let generation: UUID
    let source: WalletType
}
