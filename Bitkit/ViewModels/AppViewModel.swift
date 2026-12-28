import BitkitCore
import Combine
import LDKNode
import os
import enum Paykit.PaykitError
import SwiftUI

/// Published when a payment shown on the pending screen succeeds or fails.
/// SendPendingScreen observes this and navigates accordingly.
struct SendSheetPendingResolution: Equatable {
    let paymentHash: String
    let success: Bool
    let failureReason: PaymentFailureReason?
    let feePaidSats: UInt64?

    init(
        paymentHash: String,
        success: Bool,
        failureReason: PaymentFailureReason? = nil,
        feePaidSats: UInt64? = nil
    ) {
        self.paymentHash = paymentHash
        self.success = success
        self.failureReason = failureReason
        self.feePaidSats = feePaidSats
    }
}

struct ContactPaymentContext: Equatable {
    let id: UUID
    let publicKey: String
    let privatePaymentContext: PrivatePaykitPaymentContext?
    var incomingPaymentRequest: PaykitPaymentRequest?
    let isInitialSubscriptionPayment: Bool
    let endpoints: [PublicPaykitService.Endpoint]

    var requiresAssetSelection: Bool {
        endpoints.contains { $0.methodId == .usdtArbitrum } ||
            incomingPaymentRequest.map { $0.amount.asset != .btc || $0.pricing.conversion != nil } == true
    }

    /// An on-chain and a Lightning endpoint, between which the router picks, Spark's leg to the on-chain one included.
    var hasMixedBitcoinEndpoints: Bool {
        endpoints.contains { $0.methodId.onchainNetwork != nil } &&
            endpoints.contains { $0.methodId == .bitcoinLightningLnurl || $0.methodId == .bitcoinLightningBolt11 }
    }

    func initialUsdtSubscriptionPayment(at date: Date = Date()) -> PaykitRequestPricing.Payment? {
        guard isInitialSubscriptionPayment, let request = incomingPaymentRequest, request.billingPeriod != nil,
              Set(request.acceptedPaymentEndpointIdentifiers) == [PublicPaykitService.MethodId.usdtArbitrum.rawValue],
              !endpoints.isEmpty, endpoints.allSatisfy({ $0.methodId == .usdtArbitrum }),
              !request.isExpired(at: date)
        else { return nil }
        switch (request.amount.asset, request.pricing.conversion) {
        case (.usdt, nil): break
        case let (.usd, .fixed(rates)):
            let rate = rates.first { $0.asset == "usdt-arbitrum" } ?? rates.first { $0.asset == "usdt" }
            guard let rate, Decimal(string: rate.value, locale: Locale(identifier: "en_US_POSIX")) == 1 else { return nil }
        default: return nil
        }
        guard let payment = try? request.payment(using: .usdtArbitrum, at: date), payment.isValid(at: date) else { return nil }
        return payment
    }

    func prefersUsdt(
        onchainBalanceSats: UInt64,
        canSendLightning: Bool = false,
        usdtBalance: UInt64 = 0,
        isUsdtEnabled: Bool = true
    ) -> Bool {
        guard endpoints.contains(where: { $0.methodId == .usdtArbitrum }) else { return false }
        if !endpoints.contains(where: { $0.methodId != .usdtArbitrum }) {
            return true
        }
        guard isUsdtEnabled else { return false }
        if let request = incomingPaymentRequest, request.amount.asset != .btc {
            let now = Date()
            guard let payment = try? request.payment(using: .usdtArbitrum, at: now), payment.isValid(at: now) else { return false }
            return usdtBalance >= payment.amount.atomic
        }
        return onchainBalanceSats == 0 && !canSendLightning && usdtBalance > 0
    }

    init(
        id: UUID = UUID(),
        publicKey: String,
        privatePaymentContext: PrivatePaykitPaymentContext? = nil,
        incomingPaymentRequest: PaykitPaymentRequest? = nil,
        isInitialSubscriptionPayment: Bool = false,
        endpoints: [PublicPaykitService.Endpoint] = []
    ) {
        self.id = id
        self.publicKey = publicKey
        self.privatePaymentContext = privatePaymentContext
        self.incomingPaymentRequest = incomingPaymentRequest
        self.isInitialSubscriptionPayment = isInitialSubscriptionPayment
        self.endpoints = endpoints
    }
}

enum ManualEntryValidationResult: Equatable {
    case valid
    case empty
    case invalid
    case onchainOnly
    case insufficientSavings
    case insufficientSpending
    case expiredLightningOnly
    /// A Lightning node id or LNURL channel request, which asks for a connection Bitkit does not open.
    case unsupportedConnection
}

struct ScanPaymentState {
    let isNodeRunning: Bool
    let spendableOnchainBalanceSats: UInt64
    let totalLightningBalanceSats: UInt64
    let hasChannels: Bool
    let hasUsableChannels: Bool
    /// Spark sends Lightning without channels.
    var hasChannelFreeRail = false
    /// Channels known from the last time the node ran, so a wallet without any is known before the node starts.
    var hasKnownChannels = true
    /// What the channels can send, usable or not, so a channel whose peer is briefly offline is waited for only when it
    /// could pay.
    var channelOutboundSats: UInt64 = 0

    /// The stored count is written each time the node publishes its channels. Before the first such run on this
    /// install (a fresh install or a restore) it is missing, and the wallet may still have channels.
    static func mayHaveChannels(publishedChannels: [ChannelDetails]?, storedChannelCount: Int?) -> Bool {
        publishedChannels?.isEmpty == false || (storedChannelCount ?? 1) > 0
    }
}

struct ScanPaymentOperations {
    let state: () -> ScanPaymentState
    let canSendLightning: (_ amountSats: UInt64) -> Bool
    var decodeInvoice: (String) async throws -> BitkitCore.Scanner = decodeScanned
    var canRouteThroughSpark: @MainActor () -> Bool = { PaykitRouteService.canRouteThroughSpark }
    /// A QuickPay already tracks this payment hash, so a rescan replays its status.
    var hasOpenQuickPay: @MainActor (String) -> Bool = { QuickPayPaymentCoordinator.shared.hasOpen($0) }

    /// Decodes scanned or pasted text, refusing a request `ScannedPaymentRequest.isRefused` names.
    static func decodeScanned(_ text: String) async throws -> BitkitCore.Scanner {
        guard !ScannedPaymentRequest.isRefused(text) else { throw BitkitCore.DecodingError.InvalidAddress }
        return try await decode(invoice: text)
    }

    @MainActor
    static func live(lightningService: LightningService) -> ScanPaymentOperations {
        ScanPaymentOperations(
            state: {
                let channels = lightningService.channels
                return ScanPaymentState(
                    isNodeRunning: lightningService.status?.isRunning == true,
                    spendableOnchainBalanceSats: OnchainWallets.reading(node: lightningService).lastBalance?.spendableSats ?? 0,
                    totalLightningBalanceSats: (lightningService.balances?.totalLightningBalanceSats ?? 0)
                        + (lightningService.channelFreeRail?.balanceSats ?? 0),
                    hasChannels: channels?.isEmpty == false,
                    hasUsableChannels: channels?.contains(where: \.isUsable) == true,
                    hasChannelFreeRail: lightningService.channelFreeRail?.isReady == true,
                    hasKnownChannels: ScanPaymentState.mayHaveChannels(
                        publishedChannels: channels,
                        storedChannelCount: UserDefaults.standard.object(forKey: "channelCount") as? Int
                    ),
                    channelOutboundSats: (channels ?? []).map(\.outboundCapacityMsat).reduce(0, +) / 1000
                )
            },
            canSendLightning: lightningService.canSend
        )
    }
}

@MainActor
struct PostMigrationSyncOperations {
    /// The addresses ldk-node gave out are being read, which brings more history. Only a try that runs is waited for: a
    /// server that is down can leave the import owed for good.
    var waitForRunningImport: () async -> Void = {}
    var syncPayments: () async -> Void
    var markActivitiesSeen: () async -> Void
    var reapplyMetadata: (Bool) async -> Void

    static func live(migrations: MigrationsService) -> Self {
        Self(
            waitForRunningImport: { _ = await OnchainWalletService.shared.waitForRunningImport() },
            syncPayments: { try? await CoreService.shared.activity.syncLdkNodePayments(LightningService.shared.listPayments() ?? []) },
            markActivitiesSeen: { _ = await CoreService.shared.activity.markAllUnseenActivitiesAsSeen() },
            reapplyMetadata: { await migrations.reapplyMetadataAfterSync(includeLocalMetadata: $0) }
        )
    }
}

@MainActor
class AppViewModel: ObservableObject {
    private var isSyncingMigration = false
    private var isResettingMigration = false
    private(set) var postMigrationSyncTask: Task<Void, Never>?
    private let migrations: MigrationsService
    private let postMigrationSyncOperations: PostMigrationSyncOperations
    // Send flow
    @Published var scannedLightningInvoice: LightningInvoice?
    @Published var scannedOnchainInvoice: OnChainInvoice?
    @Published var selectedWalletToPayFrom: WalletType = .onchain
    @Published var manualEntryInput: String = ""
    @Published var isManualEntryInputValid: Bool = false
    @Published var manualEntryValidationResult: ManualEntryValidationResult = .empty
    @Published var contactPaymentContext: ContactPaymentContext?
    private(set) var didRejectScannedPayment = false
    @Published var paykitUsesUsdt = false
    @Published var paykitSwapRoute: PaykitSwapRoute?
    @Published var paykitRoute: PaykitRouteUi?
    /// Bumped by each routing request, so only the latest one's answer lands.
    var paykitRoutingGeneration = 0
    @Published var paykitReviewedAmount: PaykitAmount?
    @Published var paykitPaymentTerms: PaykitRequestPricing.Payment?

    var fixedLightningAmountSats: UInt64? {
        guard !paykitUsesUsdt, selectedWalletToPayFrom == .lightning else { return nil }
        if let amount = scannedLightningInvoice?.amountSatoshis, amount > 0 {
            return amount
        }
        return lnurlPayData?.isFixedAmount == true ? lnurlPayData?.minSendableSat : nil
    }

    // LNURL
    @Published var lnurlPayData: LnurlPayData?
    @Published var lnurlWithdrawData: LnurlWithdrawData?
    @Published private(set) var sendStateGeneration = UUID()
    // Only a scan started inside this presentation may transfer cleanup ownership to it.
    private(set) var sendStateOwnerID: UUID?

    @Published private(set) var pendingDeepLinkURL: URL?
    /// The next link, held while a Pubky sign-in link waits or its approval sheet is open, so it cannot drop the sign-in.
    private var deepLinkAfterPubkyAuth: URL?
    private var deepLinksRetainedWhileLocked: Set<URL> = []
    private var lockedDeepLinkRoutesInFlight = 0
    /// True while a deep link that arrived behind the PIN lock routes, so a payment opens for review instead of QuickPay.
    var isRoutingDeepLinkFromLock: Bool {
        lockedDeepLinkRoutesInFlight > 0
    }

    private var quickPaySuppressions: Set<UUID> = []
    /// Raised each time the app locks behind the PIN.
    private var appLockGeneration = 0
    /// The lock generation when QuickPay was last chosen for a request.
    private var quickPayChosenAtLockGeneration: Int?

    /// Counts app locks for checks that run off the main actor, such as the one right before a payment is submitted.
    private let appLocks = OSAllocatedUnfairLock(initialState: 0)

    /// True until the app locks behind the PIN after this call, so work that outlasts a lock can drop its result.
    func lockCheck() -> () -> Bool {
        let lockGeneration = appLockGeneration
        return { [weak self] in
            self?.appLockGeneration == lockGeneration
        }
    }

    /// Called when the app locks behind the PIN.
    func noteAppLocked() {
        appLockGeneration += 1
        appLocks.withLock { $0 += 1 }
    }

    /// A check for the moment a QuickPay payment is submitted, which can come after waits that outlast a lock and runs
    /// off the main actor: it throws once the app has locked since this call.
    func quickPaySubmissionCheck() -> @Sendable () throws -> Void {
        let appLocks = appLocks
        let seen = Self.count(appLocks)
        return {
            if Self.count(appLocks) != seen {
                throw SendStoppedBeforeSubmission()
            }
        }
    }

    private nonisolated static func count(_ locks: OSAllocatedUnfairLock<Int>) -> Int {
        locks.withLock { $0 }
    }

    /// Called when a request is routed to QuickPay.
    func noteQuickPayChosen() {
        quickPayChosenAtLockGeneration = appLockGeneration
    }

    /// Whether the app locked after QuickPay was chosen. The QuickPay screen can appear only later (for example once
    /// the node is ready), and a payment chosen before a lock must not start on its own after the unlock.
    var didLockSinceQuickPayWasChosen: Bool {
        quickPayChosenAtLockGeneration.map { $0 != appLockGeneration } ?? false
    }

    /// True while a payment request that must always be reviewed (for example one read over Bluetooth) routes.
    var isQuickPaySuppressed: Bool {
        !quickPaySuppressions.isEmpty
    }

    func suppressQuickPay(_ id: UUID) {
        quickPaySuppressions.insert(id)
    }

    /// Releasing an id that is no longer held does nothing.
    func releaseQuickPaySuppression(_ id: UUID) {
        quickPaySuppressions.remove(id)
    }

    /// The last routed deep link. On a cold start the same link reaches the app twice (`onOpenURL` and the scene
    /// delegate replay), and the startup gates can route the first delivery before the second arrives.
    private var lastRoutedDeepLink: (url: URL, date: Date)?
    static let duplicateDeepLinkWindow: TimeInterval = 3
    var currentDate: () -> Date = Date.init

    // Onboarding
    @AppStorage("hasDismissedWidgetsOnboardingHint") var hasDismissedWidgetsOnboardingHint: Bool = false
    @AppStorage("hasSeenContactsIntro") var hasSeenContactsIntro: Bool = false
    @AppStorage("hasSeenProfileIntro") var hasSeenProfileIntro: Bool = false
    @AppStorage("hasSeenNotificationsIntro") var hasSeenNotificationsIntro: Bool = false
    @AppStorage("hasSeenQuickpayIntro") var hasSeenQuickpayIntro: Bool = false
    @AppStorage("hasSeenNfcIntro") var hasSeenNfcIntro: Bool = false
    @AppStorage("hasSeenShopIntro") var hasSeenShopIntro: Bool = false
    @AppStorage("hasSeenTransferIntro") var hasSeenTransferIntro: Bool = false
    @AppStorage("hasSeenTransferToSpendingIntro") var hasSeenTransferToSpendingIntro: Bool = false
    @AppStorage("hasSeenTransferToSavingsIntro") var hasSeenTransferToSavingsIntro: Bool = false
    @AppStorage("hasSeenWidgetsIntro") var hasSeenWidgetsIntro: Bool = false

    /// App update tracking
    @AppStorage("appUpdateIgnoreTimestamp") var appUpdateIgnoreTimestamp: TimeInterval = 0

    // Backup warning tracking
    @AppStorage("backupVerified") var backupVerified: Bool = false
    @AppStorage("backupIgnoreTimestamp") var backupIgnoreTimestamp: TimeInterval = 0

    // High balance warning tracking
    @AppStorage("highBalanceIgnoreCount") var highBalanceIgnoreCount: Int = 0
    @AppStorage("highBalanceIgnoreTimestamp") var highBalanceIgnoreTimestamp: TimeInterval = 0

    /// Drawer menu
    @Published var showDrawer = false

    @Published var requestedHomePage: Int?

    /// Payment hashes for which we navigated to the pending screen.
    /// When payment succeeds/fails, we show toast and publish resolution so SendPendingScreen can navigate.
    private var pendingPaymentHashes: Set<String> = []
    private var pendingContactPaymentContexts: [String: ContactPaymentContext] = [:]
    private(set) var isQuickPayActive = false
    private var quickPayPaymentHash: String?

    /// Txids for which a received-sheet presentation has already been started this session.
    /// The received and confirmed LDK events for the same tx each call the presenter, so this
    /// reserves the txid synchronously on the MainActor (before any await) to guarantee the sheet
    /// is presented at most once and avoid a double-notification race. See issue #455.
    private var receivedSheetInFlightTxids: Set<String> = []

    /// On-chain receives that arrived while the restore sweep ran, in arrival order, to present once
    /// the hold lifts. Whatever the first restore sync emitted is dropped instead: it cannot tell a
    /// payment arriving mid-scan from an unconfirmed one the scan replays. #588
    private(set) var restoreHeldReceives: [RestoreHeldReceive] = []

    /// Whether the post-restore sweep is running, so a later sync cannot start a second one.
    private var isCompletingRestoreHold = false
    /// The height of the wallet's own first pass after the restore, once it dropped the receives it
    /// replayed. Held confirmations above it arrived after the restore scan.
    private var restoreScanTip: UInt32?
    private(set) var restorePruneTask: Task<Void, Never>?

    /// When a payment that was shown on the pending screen succeeds or fails, this is set so SendPendingScreen can navigate.
    /// Consumed by SendPendingScreen via consumeSendSheetPendingResolution.
    @Published var sendSheetPendingResolution: SendSheetPendingResolution?
    @Published private(set) var paykitOnchainPaymentResolution: PaykitOnchainPaymentResolution?
    private var handlingPaykitOnchainResolutions: Set<PaykitOnchainPaymentResolution> = []

    /// App status init - shows "ready" until node is actually running
    /// This prevents flashing error status during startup/background transitions
    @Published var appStatusInit: Bool = false

    /// Called when node reaches running state
    func markAppStatusInit() {
        appStatusInit = true
    }

    func retainDeepLink(_ url: URL, whileLocked: Bool = false) {
        if let lastRoutedDeepLink, lastRoutedDeepLink.url == url,
           currentDate().timeIntervalSince(lastRoutedDeepLink.date) < Self.duplicateDeepLinkWindow
        {
            Logger.debug("Ignoring duplicate delivery of a routed deep link", context: "AppViewModel")
            return
        }
        if whileLocked {
            deepLinksRetainedWhileLocked.insert(url)
        }
        let isPubkyAuth = Self.isPubkyAuthDeepLink(url)
        if let pending = pendingDeepLinkURL, pending != url {
            let pendingIsPubkyAuth = Self.isPubkyAuthDeepLink(pending)
            if pendingIsPubkyAuth, !isPubkyAuth {
                deepLinkAfterPubkyAuth = url
                Logger.debug("Holding a deep link until the pending sign-in link is handled", context: "AppViewModel")
                return
            }
            if !pendingIsPubkyAuth, isPubkyAuth {
                deepLinkAfterPubkyAuth = pending
                pendingDeepLinkURL = url
                return
            }
        } else if pendingDeepLinkURL == nil, deepLinkAfterPubkyAuth != nil, !isPubkyAuth {
            deepLinkAfterPubkyAuth = url
            return
        }
        pendingDeepLinkURL = url
    }

    func routePendingDeepLinkIfReady(
        _ isReady: Bool,
        nodeIsRunning: Bool = false,
        pubkyContactsAreReady: Bool = true,
        handler: (URL) async -> Void
    ) async {
        guard isReady else { return }
        // A link held behind a sign-in link whose sheet has just closed is only promoted here. Its change of
        // `pendingDeepLinkURL` routes it through the caller's own preparation, such as a contact link waiting for a
        // restore or a deletion.
        guard !promoteDeepLinkAfterPubkyAuthIfIdle(), let url = pendingDeepLinkURL else { return }
        if sheetViewModel.isPubkyAuthApprovalShownOrPending, !Self.isPubkyAuthDeepLink(url) {
            return
        }
        if PubkyContactLink.publicKey(from: url) != nil, !pubkyContactsAreReady {
            return
        }
        if Self.requiresLightningNode(url), !nodeIsRunning {
            return
        }
        pendingDeepLinkURL = nil
        lastRoutedDeepLink = (url, currentDate())
        let isFromLock = deepLinksRetainedWhileLocked.remove(url) != nil
        if isFromLock {
            lockedDeepLinkRoutesInFlight += 1
        }
        await handler(url)
        if isFromLock {
            lockedDeepLinkRoutesInFlight -= 1
        }
        deepLinksRetainedWhileLocked.formIntersection([pendingDeepLinkURL, deepLinkAfterPubkyAuth].compactMap { $0 })
        promoteDeepLinkAfterPubkyAuthIfIdle()
    }

    @discardableResult
    private func promoteDeepLinkAfterPubkyAuthIfIdle() -> Bool {
        guard pendingDeepLinkURL == nil, !sheetViewModel.isPubkyAuthApprovalShownOrPending,
              let next = deepLinkAfterPubkyAuth
        else { return false }
        deepLinkAfterPubkyAuth = nil
        pendingDeepLinkURL = next
        return true
    }

    private static func isPubkyAuthDeepLink(_ url: URL) -> Bool {
        PubkyAuthRequest.isProtocolURL(url.absoluteString.removingLightningSchemes())
    }

    /// Whether what the user pasted waits for the node before it is read. Text that is no URL can be anything.
    static func requiresLightningNode(pasted text: String) -> Bool {
        URL(string: text).map(requiresLightningNode) ?? true
    }

    static func requiresLightningNode(_ url: URL) -> Bool {
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            return false
        }
        if PubkyContactLink.matches(url) {
            return false
        }
        if url.scheme?.lowercased() == "bitkit",
           url.host?.lowercased() == "pubky-auth",
           ["/setup", "/signin"].contains(url.path)
        {
            return false
        }
        if SamRockSetupRequest.isProtocolURL(url.absoluteString) {
            return false
        }
        if let scheme = url.scheme?.lowercased(), scheme == "bitcoin" || scheme == "ethereum" {
            return false
        }
        if isBolt11Invoice(url) {
            return false
        }
        // A retired gift link fails to decode, so its error toast shows without waiting for the node.
        if url.scheme?.lowercased() == "bitkit",
           url.host?.lowercased().hasPrefix("gift-") == true
        {
            return false
        }
        return !PubkyAuthRequest.isProtocolURL(url.absoluteString.removingLightningSchemes())
    }

    private static func isBolt11Invoice(_ url: URL) -> Bool {
        let invoice = url.absoluteString.removingLightningSchemes().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return invoice.hasPrefix("lnbc") || invoice.hasPrefix("lntb")
    }

    private let lightningService: LightningService
    private let onchainReadiness: OnchainReadinessSource
    /// See `WalletViewModel.savings(atLeast:)`, which the app sets here. Nil without a wallet view model.
    var savingsAtLeast: ((UInt64) async -> UInt64)?
    /// Whether the app is in front and no loading screen covers its sheets.
    var canSeeSheets: () -> Bool = {
        UIApplication.shared.applicationState != .background && !MigrationsService.shared.isShowingMigrationLoading
    }

    /// The received sheet that was shown while nobody could see it.
    private var waitingReceivedSheet: UUID?
    private var onchainReadinessCancellable: AnyCancellable?
    private let coreService: CoreService
    private let sheetViewModel: SheetViewModel
    private let navigationViewModel: NavigationViewModel
    private let scanPaymentOperations: ScanPaymentOperations
    private let usdtBalance: () -> UInt64?
    private var contactPaymentPreparation: (id: UUID, isCurrent: () -> Bool)?
    @Published private var scannedDataHandlingId: UUID?
    var isHandlingScannedData: Bool {
        scannedDataHandlingId != nil
    }

    private var manualEntryValidationSequence: UInt64 = 0

    // Combine infrastructure for debounced validation
    private var manualEntryValidationCancellable: AnyCancellable?
    private let manualEntryValidationSubject = PassthroughSubject<(String, Int, Int, ScanHandlingScope, UInt64), Never>()

    init(
        lightningService: LightningService = .shared,
        coreService: CoreService = .shared,
        sheetViewModel: SheetViewModel,
        navigationViewModel: NavigationViewModel,
        scanPaymentOperations: ScanPaymentOperations? = nil,
        usdtBalance: @escaping () -> UInt64? = { nil },
        migrations: MigrationsService = .shared,
        postMigrationSyncOperations: PostMigrationSyncOperations? = nil,
        onchainReadiness: OnchainReadinessSource? = nil
    ) {
        self.migrations = migrations
        self.postMigrationSyncOperations = postMigrationSyncOperations ?? .live(migrations: migrations)
        self.lightningService = lightningService
        self.onchainReadiness = onchainReadiness ?? .shared
        self.coreService = coreService
        self.sheetViewModel = sheetViewModel
        self.navigationViewModel = navigationViewModel
        self.scanPaymentOperations = scanPaymentOperations ?? .live(lightningService: lightningService)
        self.usdtBalance = usdtBalance

        sheetViewModel.onSendRequested = { [weak self] state, presentationID in
            guard let self else { return }
            if state.rootRoute == .options {
                resetSendState(ownerID: presentationID)
            }
            // A later external scan can start before SwiftUI mounts this presentation.
            state.ownedSendStateGeneration = sendStateGeneration
        }
        setupManualEntryValidationDebounce()
        onchainReadinessCancellable = self.onchainReadiness.$current
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.startWorkAfterOnchainSync() }

        Task {
            // Check for app updates on startup
            await AppUpdateService.shared.checkForAppUpdate()
        }
    }

    private func setupManualEntryValidationDebounce() {
        manualEntryValidationCancellable = manualEntryValidationSubject
            .debounce(for: .milliseconds(1000), scheduler: DispatchQueue.main)
            .sink { [weak self] rawValue, savingsBalanceSats, spendingBalanceSats, scope, queuedSequence in
                guard let self else { return }
                Task {
                    // Skip if sequence changed (reset was called or new validation queued).
                    guard queuedSequence == self.manualEntryValidationSequence else { return }
                    await self.performValidation(
                        rawValue, savingsBalanceSats: savingsBalanceSats, spendingBalanceSats: spendingBalanceSats, scope: scope
                    )
                }
            }
    }

    /// Shows insufficient spending balance toast with amount-specific or generic description
    private func showInsufficientSpendingToast(invoiceAmount: UInt64, spendingBalance: UInt64) {
        didRejectScannedPayment = true
        let amountNeeded = invoiceAmount > spendingBalance ? invoiceAmount - spendingBalance : 0
        let description = amountNeeded > 0
            ? t(
                "other__pay_insufficient_spending_amount_description",
                variables: ["amount": CurrencyFormatter.formatSats(amountNeeded)]
            )
            : t("other__pay_insufficient_spending_description")

        toast(
            type: .error,
            title: t("other__pay_insufficient_spending"),
            description: description,
            accessibilityIdentifier: "InsufficientSpendingToast"
        )
    }

    /// A scanned amount below the on-chain minimum cannot be paid, and Amount does not open to change it.
    private func validateIncomingOnchainPaymentRequestAmount(_ amount: UInt64) -> Bool {
        let isPaymentRequest = contactPaymentContext?.incomingPaymentRequest != nil
        guard amount < Env.dustLimit, isPaymentRequest || amount > 0 else { return true }
        didRejectScannedPayment = true
        toast(
            type: .error,
            title: t("wallet__lnurl_pay__error_min__title"),
            description: t(
                "wallet__lnurl_pay__error_min__description",
                variables: ["amount": CurrencyFormatter.formatSats(UInt64(Env.dustLimit))]
            ),
            accessibilityIdentifier: isPaymentRequest ? "PaymentRequestAmountTooLowToast" : "AmountTooLowToast"
        )
        return false
    }

    /// Validates the onchain request amount and balance, showing feedback when invalid.
    /// `waitsForSavings`: Savings that do not cover the amount are read again after the sync that runs, as they can predate
    /// a deposit. The caller asks afterwards whether it still owns the scan.
    private func validateOnchainBalance(
        invoiceAmount: UInt64, onchainBalance: UInt64, waitsForSavings: Bool, isCurrent: () -> Bool
    ) async throws -> Bool {
        guard validateIncomingOnchainPaymentRequestAmount(invoiceAmount) else { return false }
        var onchainBalance = onchainBalance
        if waitsForSavings, onchainBalance < max(invoiceAmount, 1), let savingsAtLeast {
            onchainBalance = await max(onchainBalance, savingsAtLeast(invoiceAmount))
            guard isCurrent() else { throw CancellationError() }
        }
        if invoiceAmount > 0 {
            guard onchainBalance >= invoiceAmount else {
                didRejectScannedPayment = true
                let amountNeeded = invoiceAmount - onchainBalance
                let text = onchainReadiness.insufficientSavings(t(
                    "other__pay_insufficient_savings_amount_description",
                    variables: ["amount": CurrencyFormatter.formatSats(amountNeeded)]
                ))
                toast(
                    type: .error,
                    title: text.title,
                    description: text.description,
                    accessibilityIdentifier: "InsufficientSavingsToast"
                )
                return false
            }
        } else {
            // Zero-amount invoice: user must have some balance to proceed
            guard onchainBalance > 0 else {
                didRejectScannedPayment = true
                let text = onchainReadiness.insufficientSavings(t("other__pay_insufficient_savings_description"))
                toast(
                    type: .error,
                    title: text.title,
                    description: text.description,
                    accessibilityIdentifier: "InsufficientSavingsToast"
                )
                return false
            }
        }
        return true
    }

    private func showValidationErrorToast(for result: ManualEntryValidationResult) {
        switch result {
        case .invalid:
            toast(
                type: .error,
                title: t("other__scan_err_decoding"),
                description: t("other__scan__error__generic"),
                accessibilityIdentifier: "InvalidAddressToast"
            )
        case .onchainOnly:
            showHardwareOnchainOnlyToast()
        case .insufficientSavings:
            let text = onchainReadiness.insufficientSavings(t("other__pay_insufficient_savings_description"))
            toast(
                type: .error,
                title: text.title,
                description: text.description,
                accessibilityIdentifier: "InsufficientSavingsToast"
            )
        case .insufficientSpending:
            toast(
                type: .error,
                title: t("other__pay_insufficient_spending"),
                description: t("other__pay_insufficient_savings_description"),
                accessibilityIdentifier: "InsufficientSpendingToast"
            )
        case .expiredLightningOnly:
            toast(
                type: .error,
                title: t("other__scan_err_decoding"),
                description: t("other__scan__error__expired"),
                accessibilityIdentifier: "ExpiredLightningToast"
            )
        case .unsupportedConnection:
            showConnectionUnsupportedToast()
        case .valid, .empty:
            break
        }
    }

    private func showConnectionUnsupportedToast() {
        toast(
            type: .warning,
            title: t("other__connection_unsupported_title"),
            description: t("other__connection_unsupported_text"),
            accessibilityIdentifier: "ConnectionUnsupportedToast"
        )
    }

    /// Convenience initializer for previews and testing
    convenience init() {
        self.init(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel()
        )
    }

    deinit {}

    func wipe() async throws {
        hasSeenContactsIntro = false
        hasSeenProfileIntro = false
        hasSeenNotificationsIntro = false
        hasSeenQuickpayIntro = false
        hasSeenNfcIntro = false
        hasSeenShopIntro = false
        hasSeenTransferIntro = false
        hasSeenTransferToSpendingIntro = false
        hasSeenTransferToSavingsIntro = false
        hasSeenWidgetsIntro = false
        hasDismissedWidgetsOnboardingHint = false
        appUpdateIgnoreTimestamp = 0
        backupVerified = false
        backupIgnoreTimestamp = 0
        highBalanceIgnoreCount = 0
        highBalanceIgnoreTimestamp = 0
    }
}

// MARK: Toast notifications

extension AppViewModel {
    func showHardwareOnchainOnlyToast() {
        toast(
            type: .error,
            title: t("hardware__send_onchain_only_title"),
            description: t("hardware__send_onchain_only_text"),
            accessibilityIdentifier: "HardwareOnchainOnlyToast"
        )
    }

    func toast(
        type: Toast.ToastType,
        title: String,
        description: String? = nil,
        autoHide: Bool = true,
        visibilityTime: Double = 4.0,
        accessibilityIdentifier: String? = nil,
        interruptible: Bool = true
    ) {
        guard !ToastWindowManager.areToastsDisabled() else { return }

        switch type {
        case .error:
            Haptics.notify(.error)
        case .success:
            Haptics.notify(.success)
        case .info:
            Haptics.play(.heavy)
        case .lightning:
            Haptics.play(.rigid)
        case .warning:
            Haptics.notify(.warning)
        }

        let toast = Toast(
            type: type,
            title: title,
            description: description,
            autoHide: autoHide,
            visibilityTime: visibilityTime,
            accessibilityIdentifier: accessibilityIdentifier,
            interruptible: interruptible
        )
        ToastWindowManager.shared.showToast(toast)
    }

    func toast(_ error: Error) {
        if error is CancellationError || error.isHwUserCancellation() {
            return
        }
        guard !showHardwareSendScanError(error) else { return }
        toast(type: .error, title: t("common__error"), description: Self.toastDescription(for: error))
    }

    func showHardwareSendScanError(_ error: Error) -> Bool {
        guard let result = Self.hardwareSendValidationResult(for: error) else { return false }
        showValidationErrorToast(for: result)
        return true
    }

    /// Paykit errors describe themselves as the raw Swift enum (`Paykit.PaykitError.Transport(code: ..., context: ...)`),
    /// so they are logged and shown as a retry hint instead.
    static func toastDescription(for error: Error) -> String {
        if let jadeMessage = HwErrorPresenter.jadeMessage(from: error) {
            return jadeMessage
        }
        let underlyingError = (error as? AppError)?.underlyingError ?? error
        if underlyingError is PaykitError {
            Logger.error("Paykit error shown as toast: \(underlyingError)", context: "AppViewModel")
            return t("other__try_again")
        }
        return error.localizedDescription
    }

    func toast(_ error: HwTransferError) {
        switch error {
        case let .reconnect(isBluetooth):
            if isBluetooth {
                // BLE devices advertise intermittently; a reconnect miss is usually a locked/asleep
                // device, so surface the softer INFO guidance rather than a hard error.
                toast(
                    type: .info,
                    title: t("hardware__connect_title"),
                    description: t("hardware__connect_error")
                )
            } else {
                toast(
                    type: .error,
                    title: t("lightning__transfer_hw__reconnect_error_title"),
                    description: t("lightning__transfer_hw__reconnect_error_description")
                )
            }
        case .signingTimeout:
            toast(type: .error, title: t("common__error"), description: t("wallet__payment_timeout"))
        case .broadcastUncertain:
            toast(
                type: .warning,
                title: t("lightning__transfer_hw__broadcast_uncertain_title"),
                description: t("lightning__transfer_hw__broadcast_uncertain_description")
            )
        case .broadcastConnectivity:
            toast(
                type: .warning,
                title: t("hardware__send_broadcast_failed_title"),
                description: t("hardware__send_broadcast_failed_text")
            )
        case let .deviceBusy(vendor):
            toast(type: .info, title: HwErrorPresenter.deviceBusyMessage(for: vendor))
        case .firmwareReconnect:
            toast(
                type: .error,
                title: t("lightning__transfer_hw__reconnect_error_title"),
                description: t("lightning__transfer_hw__reconnect_error_description")
            )
        case .passphraseMismatch:
            toast(type: .error, title: t("common__error"), description: t("hardware__passphrase_mismatch"))
        case .walletMismatch:
            toast(type: .error, title: t("common__error"), description: t("hardware__wallet_mismatch"))
        case let .funding(message):
            toast(type: .error, title: t("common__error"), description: message ?? t("common__error_body"))
        case let .generic(message):
            toast(type: .error, title: t("common__error"), description: message ?? t("common__error_body"))
        }
    }

    func hideToast() {
        ToastWindowManager.shared.hideToast()
    }
}

// MARK: Pending payment tracking

extension AppViewModel {
    func addPendingPaymentHash(_ hash: String, contactPaymentContext: ContactPaymentContext? = nil) {
        pendingPaymentHashes.insert(hash)

        if let contactPaymentContext {
            pendingContactPaymentContexts[hash] = contactPaymentContext
        }
    }

    /// Fails a pending send whose payment can no longer settle, as the payment's own failure event would.
    func failPendingPayment(_ hash: String) {
        guard pendingPaymentHashes.remove(hash) != nil else { return }
        sendSheetPendingResolution = SendSheetPendingResolution(paymentHash: hash, success: false, failureReason: nil)
        toast(
            type: .error,
            title: t("wallet__toast_payment_failed_title"),
            description: t("wallet__payment_failed_description"),
            accessibilityIdentifier: "PaymentFailedToast"
        )
    }

    func addPendingContactPaymentContext(_ hash: String, context: ContactPaymentContext?) {
        guard let context else { return }
        pendingContactPaymentContexts[hash] = context
    }

    func prepareResolvedOnchainContactContext(_ resolution: PaykitOnchainPaymentResolution, isHardware: Bool) {
        if isHardware {
            // Verified hardware activity already owns its contact, including later user edits.
            consumeContactPaymentContext(forPendingPaymentHash: resolution.transactionId)
        } else {
            addPendingContactPaymentContext(
                resolution.transactionId, context: ContactPaymentContext(publicKey: resolution.requestId.counterparty)
            )
        }
    }

    func contactPaymentContext(forPendingPaymentHash hash: String) -> ContactPaymentContext? {
        pendingContactPaymentContexts[hash]
    }

    func consumeContactPaymentContext(forPendingPaymentHash hash: String) {
        pendingContactPaymentContexts.removeValue(forKey: hash)
    }

    /// Called by SendPendingScreen when it consumes a resolution. Clears the published value.
    func consumeSendSheetPendingResolution(paymentHash hash: String) {
        guard sendSheetPendingResolution?.paymentHash == hash else { return }
        sendSheetPendingResolution = nil
    }

    func retainPaykitOnchainPaymentResolution(_ resolution: PaykitOnchainPaymentResolution, identity: String?) {
        guard PubkyPublicKeyFormat.matches(resolution.identity, identity),
              contactPaymentContext?.incomingPaymentRequest?.id == resolution.requestId,
              paykitOnchainPaymentResolution != resolution
        else { return }
        paykitOnchainPaymentResolution = resolution
    }

    func withPaykitOnchainPaymentResolution(_ resolution: PaykitOnchainPaymentResolution, operation: () async -> Void) async {
        guard handlingPaykitOnchainResolutions.insert(resolution).inserted else { return }
        defer { handlingPaykitOnchainResolutions.remove(resolution) }
        await operation()
    }

    func consumePaykitOnchainPaymentResolution(_ resolution: PaykitOnchainPaymentResolution) {
        guard paykitOnchainPaymentResolution == resolution else { return }
        paykitOnchainPaymentResolution = nil
    }

    func beginQuickPay(paymentHash: String) {
        isQuickPayActive = true
        quickPayPaymentHash = paymentHash
    }

    func isQuickPayHandling(paymentHash: String) -> Bool {
        isQuickPayActive && quickPayPaymentHash == paymentHash
    }

    func resetQuickPay() {
        isQuickPayActive = false
        quickPayPaymentHash = nil
    }
}

extension AppViewModel {
    var paykitPaymentMethod: PublicPaykitService.MethodId {
        if paykitUsesUsdt {
            return .usdtArbitrum
        }
        return paykitBitcoinMethod(for: selectedWalletToPayFrom)
    }

    /// The method a send prices with. Spending with no Lightning payment to make funds the Spark leg to the on-chain
    /// endpoint, so it takes that endpoint's price, the one the leg and its proof pay.
    /// Amount picks the source and the asset: for a contact that lists USDT or is priced in another asset, and for a mixed
    /// Bitcoin contact while Spark can carry a leg, so an amount no Lightning endpoint takes still reaches the router.
    var contactPaymentPicksSource: Bool {
        guard let context = contactPaymentContext else { return false }
        return context.requiresAssetSelection || (context.hasMixedBitcoinEndpoints && paykitRoute?.offersSparkLeg == true)
    }

    func paykitBitcoinMethod(for wallet: WalletType) -> PublicPaykitService.MethodId {
        if wallet == .lightning {
            // A routed Spark leg pays its on-chain endpoint, whatever Lightning endpoint the contact also has.
            if let leg = paykitRoute?.serviceLeg, let method = PublicPaykitService.MethodId(rawValue: leg.endpoint.methodId) {
                return method
            }
            if lnurlPayData != nil {
                return .bitcoinLightningLnurl
            }
            if scannedLightningInvoice == nil, let address = scannedOnchainInvoice?.address {
                return PublicPaykitService.onchainMethodId(for: address)
            }
            return .bitcoinLightningBolt11
        }
        return PublicPaykitService.onchainMethodId(for: scannedOnchainInvoice?.address ?? "")
    }
}

// MARK: Scanning/pasting handling

extension AppViewModel {
    func handleScannedData(
        _ uri: String,
        claimedContactPaymentContext: ContactPaymentContext? = nil,
        scope: ScanHandlingScope = .unrestricted,
        alternativeOnchainBalanceSats: UInt64 = 0,
        sendPresentationID: UUID? = nil,
        isCurrentScan: () -> Bool = { true }
    ) async throws {
        guard isCurrentScan(), !Task.isCancelled else { throw CancellationError() }
        var expectedGeneration = sendStateGeneration
        func isCurrentScanGeneration() -> Bool {
            isCurrentScan() && sendStateGeneration == expectedGeneration
        }
        let handlingId = claimedContactPaymentContext?.id ?? UUID()
        if let claimedContactPaymentContext {
            guard ownsContactPaymentContext(claimedContactPaymentContext), scannedDataHandlingId == nil else {
                throw CancellationError()
            }
        }
        scannedDataHandlingId = handlingId
        didRejectScannedPayment = false
        defer {
            if scannedDataHandlingId == handlingId {
                scannedDataHandlingId = nil
            }
        }

        if let context = claimedContactPaymentContext, scope != .onchainPayments,
           context.requiresAssetSelection || context.hasMixedBitcoinEndpoints && scanPaymentOperations.canRouteThroughSpark()
        {
            resetSendState(preservingContactPaymentContext: true, ownerID: sendPresentationID)
            expectedGeneration = sendStateGeneration
            for endpoint in context.endpoints where endpoint.methodId != .usdtArbitrum {
                let data = try await scanPaymentOperations.decodeInvoice(endpoint.paymentRequest)
                try ensureScannedDataHandlingOwnership(handlingId, claimedContactPaymentContext: context, isCurrentScan: isCurrentScanGeneration)
                switch data {
                case let .onChain(invoice): scannedOnchainInvoice = invoice
                case let .lightning(invoice): scannedLightningInvoice = invoice
                case let .lnurlPay(data): lnurlPayData = data
                default: break
                }
            }
            let state = scanPaymentOperations.state()
            let lightningMethod: PublicPaykitService.MethodId = lnurlPayData == nil ? .bitcoinLightningBolt11 : .bitcoinLightningLnurl
            let lightningAmount = (try? context.incomingPaymentRequest?.payment(using: lightningMethod).amount.atomic) ??
                scannedLightningInvoice?.amountSatoshis ?? lnurlPayData?.minSendableSat ?? 0
            let hasLightning = scannedLightningInvoice != nil || lnurlPayData != nil
            let canUseLightning = hasLightning && scanPaymentOperations.canSendLightning(max(1, lightningAmount))
            paykitUsesUsdt = context.prefersUsdt(
                onchainBalanceSats: max(state.spendableOnchainBalanceSats, alternativeOnchainBalanceSats),
                canSendLightning: canUseLightning,
                usdtBalance: usdtBalance() ?? 0,
                isUsdtEnabled: SettingsViewModel.shared.isUsdtEnabled
            ) || context.incomingPaymentRequest.map { PaykitUsdtPaymentService.shared.hasBinding(for: $0.id) } == true
            selectedWalletToPayFrom = canUseLightning || (hasLightning && scannedOnchainInvoice == nil) ? .lightning : .onchain
            // A Spark leg can pay the on-chain endpoint from Spending here too, whatever Lightning can pay now: an amount
            // entered later can pass Lightning's limit, and the router still picks a direct payment that works.
            if scannedOnchainInvoice != nil,
               let route = PaykitRouteService.routeUi(for: context, canRouteThroughSpark: scanPaymentOperations.canRouteThroughSpark()),
               route.offersSparkLeg
            {
                paykitRoute = route
                // A request keeps its source here; its Confirm asks the router.
                if !hasLightning, context.incomingPaymentRequest == nil,
                   max(state.spendableOnchainBalanceSats, alternativeOnchainBalanceSats) <= UInt64(Env.dustLimit)
                {
                    selectedWalletToPayFrom = .lightning
                }
            }
            let canSelectUsdt = SettingsViewModel.shared.isUsdtEnabled && context.endpoints.contains { $0.methodId == .usdtArbitrum }
            if !paykitUsesUsdt, !canSelectUsdt, let request = context.incomingPaymentRequest {
                do {
                    let terms = try request.payment(using: paykitPaymentMethod)
                    let minimumAmount = selectedWalletToPayFrom == .lightning ? max(1, lnurlPayData?.minSendableSat ?? 1) : UInt64(Env.dustLimit)
                    guard terms.isValid(at: Date()), terms.amount.atomic >= minimumAmount else { return }
                    paykitPaymentTerms = terms
                    paykitReviewedAmount = terms.amount
                } catch PaykitAmountError.rateUnavailable {
                    return
                }
            }
            return
        }

        let rawUri: String
        if scope == .onchainPayments, let context = claimedContactPaymentContext, !context.endpoints.isEmpty {
            guard let endpoint = context.endpoints.first(where: { $0.methodId.onchainNetwork != nil }) else {
                throw ScanHandlingError.unsupportedRequest
            }
            rawUri = endpoint.paymentRequest
        } else {
            rawUri = uri
        }
        let sourceURI = Self.normalizePaymentInput(rawUri)
        let uri = PubkyAuthRequest.normalizedProtocolURL(sourceURI)
        if let claimedContactPaymentContext, PubkyAuthRequest.isProtocolURL(sourceURI) {
            releaseContactPaymentContext(claimedContactPaymentContext)
            throw ScanHandlingError.pubkyAuthRequest
        }
        if PubkyAuthRequest.isProtocolURL(uri), !PubkyAuthRequest.isProtocolURL(rawUri) {
            throw ScanHandlingError.pubkyAuthRequest
        }
        let prevalidatedPaymentRequest: BitkitCore.Scanner?
        if scope == .paymentRequests {
            if PubkyAuthRequest.isProtocolURL(uri) {
                throw ScanHandlingError.pubkyAuthRequest
            }
            guard SamRockSetupRequest.parse(uri) == nil,
                  !SamRockSetupRequest.isProtocolURL(uri)
            else {
                throw ScanHandlingError.unsupportedRequest
            }
            let data = try await scanPaymentOperations.decodeInvoice(uri)
            try ensureScannedDataHandlingOwnership(
                handlingId,
                claimedContactPaymentContext: claimedContactPaymentContext,
                isCurrentScan: isCurrentScanGeneration
            )
            guard ShopPaymentRequest.isSupported(data) else { throw ScanHandlingError.unsupportedRequest }
            prevalidatedPaymentRequest = data
        } else {
            prevalidatedPaymentRequest = nil
        }

        // Reset send state before handling new data
        resetSendState(preservingContactPaymentContext: claimedContactPaymentContext != nil, ownerID: sendPresentationID)
        expectedGeneration = sendStateGeneration

        if scope == .unrestricted, let samRockSetup = SamRockSetupRequest.parse(uri) {
            handleBTCPayConnection(samRockSetup)
            return
        }

        if scope == .unrestricted, SamRockSetupRequest.isProtocolURL(uri) {
            handleInvalidBTCPayConnection(uri)
            return
        }

        if PubkyAuthRequest.isProtocolURL(uri) {
            guard scope == .unrestricted else {
                throw ScanHandlingError.pubkyAuthRequest
            }
            guard PaykitFeatureFlags.isUIEnabled else {
                toast(
                    type: .error,
                    title: t("other__scan_err_decoding"),
                    description: t("other__scan__error__generic"),
                    accessibilityIdentifier: "InvalidAddressToast"
                )
                return
            }
            await handlePubkyAuthApproval(sourceURI)
            return
        }

        let data: BitkitCore.Scanner
        if let prevalidatedPaymentRequest {
            data = prevalidatedPaymentRequest
        } else {
            guard !Self.isRefusedBeforeDecoding(uri, scope: scope) else { throw BitkitCore.DecodingError.InvalidAddress }
            data = try await scanPaymentOperations.decodeInvoice(uri)
            try ensureScannedDataHandlingOwnership(
                handlingId,
                claimedContactPaymentContext: claimedContactPaymentContext,
                isCurrentScan: isCurrentScanGeneration
            )
        }
        let paymentState = scanPaymentOperations.state()

        if scope == .onchainPayments, !ShopPaymentRequest.isOnchainPayment(data) {
            throw Self.hardwareSendLightningError(for: data) ?? .unsupportedRequest
        }

        switch data {
        // BIP21 (Unified) invoice handling
        case let .onChain(invoice):
            let requestedAmount = try contactPaymentContext?.incomingPaymentRequest?.payment(
                using: PublicPaykitService.onchainMethodId(for: invoice.address)
            ).amount.atomic
            // Check network first - treat wrong network as decoding error
            let addressValidation = try? validateBitcoinAddress(address: invoice.address)
            let addressNetwork: Network? = addressValidation.map { NetworkValidationHelper.convertNetworkType($0.network) }
            if NetworkValidationHelper.isNetworkMismatch(addressNetwork: addressNetwork, currentNetwork: Env.network) {
                toast(
                    type: .error,
                    title: t("other__scan_err_decoding"),
                    description: t("other__scan__error__generic"),
                    accessibilityIdentifier: "InvalidAddressToast"
                )
                return
            }

            if scope != .onchainPayments, let lnInvoice = invoice.params?["lightning"] {
                // Lightning invoice param found, prefer lightning payment if invoice is valid
                let lightningData = try await scanPaymentOperations.decodeInvoice(lnInvoice)
                try ensureScannedDataHandlingOwnership(
                    handlingId,
                    claimedContactPaymentContext: claimedContactPaymentContext,
                    isCurrentScan: isCurrentScanGeneration
                )
                if case let .lightning(lightningInvoice) = lightningData {
                    // Check lightning invoice network
                    let lnNetwork = NetworkValidationHelper.convertNetworkType(lightningInvoice.networkType)
                    let lnNetworkMatch = !NetworkValidationHelper.isNetworkMismatch(addressNetwork: lnNetwork, currentNetwork: Env.network)

                    // Still being paid over Lightning, so Savings is not offered: it would pay the code a second time.
                    // Asked before expiry and capacity, since a payment in flight can outlast its invoice and holds its amount.
                    if lnNetworkMatch, tracksQuickPay(lightningInvoice) {
                        guard !lightningInvoice.isExpired || replaysQuickPay else {
                            rejectExpiredInvoiceScan()
                            return
                        }
                        handleScannedLightningInvoice(lightningInvoice, bolt11: lnInvoice)
                        return
                    }

                    if lnNetworkMatch, !lightningInvoice.isExpired,
                       contactPaymentContext?.incomingPaymentRequest?
                           .acceptsLightningInvoiceAmount(satoshis: lightningInvoice.amountSatoshis) != false
                    {
                        let nodeIsRunning = paymentState.isNodeRunning
                        let lightningAmount = try contactPaymentContext?.incomingPaymentRequest?
                            .payment(using: .bitcoinLightningBolt11).amount.atomic ?? lightningInvoice.amountSatoshis

                        if nodeIsRunning {
                            // Node is running → we have fresh balances; validate immediately.
                            // Prefer lightning; if insufficient or no channels/capacity, fall back to onchain.
                            let canSendLightning = scanPaymentOperations.canSendLightning(lightningAmount)

                            if canSendLightning {
                                handleScannedLightningInvoice(lightningInvoice, bolt11: lnInvoice, onchainInvoice: invoice)
                                return
                            }

                            // Channels exist but none are usable (e.g. peer offline) and they could pay once it is
                            // back: still prefer lightning. The send sheet shows the sync overlay and either proceeds
                            // over lightning when the peer reconnects or falls back to onchain after its timeout.
                            if paymentState.hasChannels, !paymentState.hasUsableChannels,
                               paymentState.channelOutboundSats >= max(1, lightningAmount)
                            {
                                handleScannedLightningInvoice(lightningInvoice, bolt11: lnInvoice, onchainInvoice: invoice)
                                return
                            }

                            // Lightning insufficient for any other reason (no channels at all, or
                            // usable channels without capacity).
                            // Fall back to onchain and validate onchain balance immediately.
                            let onchainBalance = max(
                                paymentState.spendableOnchainBalanceSats,
                                alternativeOnchainBalanceSats
                            )
                            guard try await validateOnchainBalance(
                                invoiceAmount: requestedAmount ?? invoice.amountSatoshis,
                                onchainBalance: onchainBalance,
                                waitsForSavings: true,
                                isCurrent: { isCurrentScanGeneration() }
                            ) else {
                                return
                            }

                            // Onchain is sufficient → proceed with onchain flow, do not open lightning flow.
                            handleScannedOnchainInvoice(invoice)
                            return
                        }

                        // Without channels only Spark pays Lightning, and the node starting cannot change that
                        if Self.onlySparkCanPayAndCannot(
                            paymentState,
                            canSendLightning: scanPaymentOperations.canSendLightning(lightningAmount)
                        ), !scanPaymentOperations.hasOpenQuickPay(lightningInvoice.paymentHash.hex) {
                            handleScannedOnchainInvoice(invoice)
                            return
                        }

                        // Node not running: proceed with lightning; validation/fallback will happen in SendSheet after sync.
                        handleScannedLightningInvoice(lightningInvoice, bolt11: lnInvoice, onchainInvoice: invoice)
                        return
                    }

                    // If Lightning is expired or wrong network, fall back to on-chain silently (no toast)
                }
            }

            // Fallback to on-chain if address is available
            guard !invoice.address.isEmpty, validateIncomingOnchainPaymentRequestAmount(requestedAmount ?? invoice.amountSatoshis) else { return }

            // An on-chain contact payment opens with Spending as a source while Spark can carry it there, whether or
            // not Savings covers it; Spending is the default when Savings holds no more than dust.
            if let context = contactPaymentContext, scope != .onchainPayments,
               let route = PaykitRouteService.routeUi(for: context, canRouteThroughSpark: scanPaymentOperations.canRouteThroughSpark()),
               route.offersSparkLeg
            {
                handleScannedOnchainInvoice(invoice)
                paykitRoute = route
                if max(paymentState.spendableOnchainBalanceSats, alternativeOnchainBalanceSats) <= UInt64(Env.dustLimit) {
                    selectedWalletToPayFrom = .lightning
                }
                return
            }

            // Without a Spark leg, a Pubky Swaps provider can pay it from Spending: the router weighs swaps after service legs.
            if let context = contactPaymentContext, let route = PubkySwapsRouteService.route(
                for: context,
                address: invoice.address,
                onchainBalanceSats: max(paymentState.spendableOnchainBalanceSats, alternativeOnchainBalanceSats),
                lightningBalanceSats: paymentState.totalLightningBalanceSats
            ) {
                handleScannedOnchainInvoice(invoice)
                paykitSwapRoute = route
                selectedWalletToPayFrom = .lightning
                return
            }

            // Savings that cannot send yet are explained by the send sheet
            if onchainReadiness.current.sendRefusal == nil {
                let onchainBalance = max(
                    paymentState.spendableOnchainBalanceSats,
                    alternativeOnchainBalanceSats
                )
                guard try await validateOnchainBalance(
                    invoiceAmount: requestedAmount ?? invoice.amountSatoshis,
                    onchainBalance: onchainBalance,
                    waitsForSavings: scope != .onchainPayments,
                    isCurrent: { isCurrentScanGeneration() }
                ) else {
                    return
                }
            }

            handleScannedOnchainInvoice(invoice)
        case let .lightning(invoice):
            let requestedAmount = try contactPaymentContext?.incomingPaymentRequest?.payment(using: .bitcoinLightningBolt11).amount.atomic
            // Check network first - treat wrong network as decoding error
            let invoiceNetwork = NetworkValidationHelper.convertNetworkType(invoice.networkType)
            if NetworkValidationHelper.isNetworkMismatch(addressNetwork: invoiceNetwork, currentNetwork: Env.network) {
                toast(
                    type: .error,
                    title: t("other__scan_err_decoding"),
                    description: t("other__scan__error__generic"),
                    accessibilityIdentifier: "InvalidAddressToast"
                )
                return
            }

            // A rescan of a payment QuickPay still tracks only replays its status, so neither the invoice's expiry nor the
            // capacity its own payment holds refuses it
            let tracksOpenQuickPay = tracksQuickPay(invoice)
            guard !invoice.isExpired || tracksOpenQuickPay && replaysQuickPay else {
                rejectExpiredInvoiceScan()
                return
            }

            guard contactPaymentContext?.incomingPaymentRequest?.acceptsLightningInvoiceAmount(satoshis: invoice.amountSatoshis) != false else {
                throw PaykitPaymentRequestError.amountMismatch
            }

            // If node is running, we can check for channels and validate immediately
            if paymentState.isNodeRunning, !tracksOpenQuickPay {
                let paymentAmount = requestedAmount ?? invoice.amountSatoshis
                // If user has no channels at all, they can never pay a pure lightning invoice.
                // Show insufficient spending toast and do not navigate to the send flow.
                if !paymentState.hasChannels, !paymentState.hasChannelFreeRail {
                    showInsufficientSpendingToast(invoiceAmount: paymentAmount, spendingBalance: paymentState.totalLightningBalanceSats)
                    return
                }

                // If channels are usable or Spark can pay, validate capacity immediately
                if paymentState.hasUsableChannels || paymentState.hasChannelFreeRail {
                    guard scanPaymentOperations.canSendLightning(paymentAmount) else {
                        showInsufficientSpendingToast(invoiceAmount: paymentAmount, spendingBalance: paymentState.totalLightningBalanceSats)
                        return
                    }
                }
            }

            // Without channels only Spark pays, so its refusal does not wait for the node
            let paymentAmount = requestedAmount ?? invoice.amountSatoshis
            if !paymentState.isNodeRunning, Self.onlySparkCanPayAndCannot(
                paymentState,
                canSendLightning: scanPaymentOperations.canSendLightning(paymentAmount)
            ), !scanPaymentOperations.hasOpenQuickPay(invoice.paymentHash.hex) {
                showInsufficientSpendingToast(invoiceAmount: paymentAmount, spendingBalance: paymentState.totalLightningBalanceSats)
                return
            }

            // Proceed with lightning payment (validation will happen in SendSheet if node not ready)
            handleScannedLightningInvoice(invoice, bolt11: uri)
        case let .lnurlPay(data: lnurlPayData):
            Logger.debug("LNURL: \(lnurlPayData)")
            try handleLnurlPayInvoice(lnurlPayData)
        case let .lnurlWithdraw(data: lnurlWithdrawData):
            Logger.debug("LNURL: \(lnurlWithdrawData)")
            handleLnurlWithdraw(lnurlWithdrawData)
        case let .lnurlAuth(data: lnurlAuthData):
            Logger.debug("LNURL: \(lnurlAuthData)")
            handleLnurlAuth(lnurlAuthData, lnurl: uri)
        case .lnurlChannel, .nodeId:
            refuseNodeConnection()
        case .pubkyAuth:
            guard PubkyAuthRequest.isProtocolURL(rawUri) else {
                if let claimedContactPaymentContext {
                    releaseContactPaymentContext(claimedContactPaymentContext)
                }
                throw ScanHandlingError.pubkyAuthRequest
            }
            guard PaykitFeatureFlags.isUIEnabled else {
                toast(
                    type: .error,
                    title: t("other__scan_err_decoding"),
                    description: t("other__scan__error__generic"),
                    accessibilityIdentifier: "InvalidAddressToast"
                )
                return
            }
            await handlePubkyAuthApproval(sourceURI)
        default:
            Logger.warn("Unhandled invoice type: \(data)")
            toast(type: .error, title: "Unsupported", description: "This type of invoice is not supported yet")
        }
    }

    /// Handles the payment or sign-in data of a deep link. A lookup (e.g. an LNURL) that outlasts a PIN lock is
    /// dropped, so neither its sheet nor its error shows after the unlock.
    func handleDeepLinkData(_ uri: String, alternativeOnchainBalanceSats: UInt64 = 0) async throws {
        let isBeforeLock = lockCheck()
        do {
            try await handleScannedData(uri, alternativeOnchainBalanceSats: alternativeOnchainBalanceSats, isCurrentScan: isBeforeLock)
        } catch {
            guard isBeforeLock() else { throw CancellationError() }
            throw error
        }
    }

    private func ensureScannedDataHandlingOwnership(
        _ handlingId: UUID,
        claimedContactPaymentContext: ContactPaymentContext?,
        isCurrentScan: () -> Bool
    ) throws {
        guard scannedDataHandlingId == handlingId, isCurrentScan(), !Task.isCancelled else { throw CancellationError() }
        if let claimedContactPaymentContext {
            guard ownsContactPaymentContext(claimedContactPaymentContext) else { throw CancellationError() }
        }
    }

    private func handleBTCPayConnection(_ setup: SamRockSetupRequest) {
        guard setup.requestsBitcoinOnchain else {
            toast(
                type: .warning,
                title: t("btcpay__unsupported_title"),
                description: t("btcpay__unsupported_text")
            )
            return
        }

        showScannedRouteSheet(.btcpayConnection, data: BTCPayConnectionConfig(setup: setup))
    }

    /// Opens the setup or approval sheet a scanned route asks for. When it replaces an open sheet (the scanner or Send),
    /// it opens after the replacement delay; a PIN lock in that delay drops it, so it does not open after the unlock.
    private func showScannedRouteSheet(_ id: SheetID, data: Any) {
        sheetViewModel.showSheet(id, data: data, isCurrent: lockCheck())
    }

    private func handleInvalidBTCPayConnection(_ uri: String) {
        toast(
            type: .warning,
            title: t("btcpay__unsupported_title"),
            description: SamRockSetupRequest.isPublicHTTPProtocolURL(uri) ? t("btcpay__unsupported_http_text") : t("btcpay__invalid_link_text")
        )
    }

    /// Whether QuickPay still tracks a payment to this invoice, so scanning it again must not start another payment.
    private func tracksQuickPay(_ invoice: LightningInvoice) -> Bool {
        contactPaymentContext == nil && invoice.amountSatoshis > 0 && scanPaymentOperations.hasOpenQuickPay(invoice.paymentHash.hex)
    }

    /// Whether a tracked QuickPay payment replays its status here; behind the lock or a suppression it opens for review.
    private var replaysQuickPay: Bool {
        !isRoutingDeepLinkFromLock && !isQuickPaySuppressed
    }

    private func rejectExpiredInvoiceScan() {
        toast(
            type: .error,
            title: t("other__scan_err_decoding"),
            description: t("other__scan__error__expired"),
            accessibilityIdentifier: "ExpiredLightningToast"
        )
    }

    private func handleScannedLightningInvoice(_ invoice: LightningInvoice, bolt11: String, onchainInvoice: OnChainInvoice? = nil) {
        scannedLightningInvoice = invoice
        scannedOnchainInvoice = onchainInvoice // Keep onchain invoice if provided
        selectedWalletToPayFrom = .lightning

        if invoice.amountSatoshis > 0 {
            Logger.debug("Found amount in invoice, proceeding with payment")
        } else {
            Logger.debug("No amount found in invoice, proceeding entering amount manually")
        }
    }

    func handleRetainedHardwarePayment(_ proof: PendingPaykitPaymentProof, context: ContactPaymentContext) throws {
        guard ownsContactPaymentContext(context), let request = context.incomingPaymentRequest,
              context.publicKey == request.counterparty,
              PrivatePaykitService.retainedHardwarePaymentLaunchResult(proof: proof, request: request) != nil,
              let address = proof.onchainAddress, let amount = proof.onchainAmountSats,
              let method = PublicPaykitService.MethodId(rawValue: proof.paymentEndpointIdentifier)
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        paykitPaymentTerms = try request.payment(using: method, quoteId: proof.conversionQuoteId)
        paykitReviewedAmount = paykitPaymentTerms?.amount
        // This route submits an existing transaction, so it never admits fresh inputs against a balance.
        handleScannedOnchainInvoice(OnChainInvoice(
            address: address, amountSatoshis: amount, label: nil, message: nil, params: nil
        ))
    }

    /// A wallet without channels pays Lightning only through Spark, which runs without the node. When Spark is ready and
    /// cannot pay, waiting for the node changes nothing, so the decision is made before it starts.
    nonisolated static func onlySparkCanPayAndCannot(_ state: ScanPaymentState, canSendLightning: Bool) -> Bool {
        !state.isNodeRunning && state.hasChannelFreeRail && !state.hasKnownChannels && !canSendLightning
    }

    private func handleScannedOnchainInvoice(_ invoice: OnChainInvoice) {
        selectedWalletToPayFrom = .onchain
        scannedOnchainInvoice = invoice
        scannedLightningInvoice = nil
    }

    func handleLnurlPayInvoice(_ data: LnurlPayData) throws {
        let requestedAmount = try contactPaymentContext?.incomingPaymentRequest?.payment(using: .bitcoinLightningLnurl, at: Date()).amount.atomic
        if let requestedAmount,
           requestedAmount < data.minSendableSat || requestedAmount > data.maxSendableSat
        {
            throw PaykitPaymentRequestError.amountMismatch
        }

        let paymentState = scanPaymentOperations.state()
        guard paymentState.isNodeRunning else {
            toast(type: .error, title: "Lightning not running", description: "Please try again later.")
            return
        }

        let lightningBalance = paymentState.totalLightningBalanceSats
        if let requestedAmount, !scanPaymentOperations.canSendLightning(requestedAmount) {
            showInsufficientSpendingToast(invoiceAmount: requestedAmount, spendingBalance: lightningBalance)
            return
        }
        if lightningBalance < max(1, data.minSendableSat) {
            toast(
                type: .warning,
                title: t("other__lnurl_pay_error"),
                description: t("other__lnurl_pay_error_no_capacity"),
                accessibilityIdentifier: "LnurlPayNoCapacityToast"
            )
            return
        }

        selectedWalletToPayFrom = .lightning
        lnurlPayData = data
    }

    /// Whether the channel-free rail takes an LNURL withdrawal without the node: it receives any whole-sat amount of at
    /// least a sat, so a withdrawal under a sat, or a fixed amount with a part of a sat, waits for the node's channels.
    static func isWithdrawReceivedOnRail(_ data: LnurlWithdrawData, isRailReady: Bool) -> Bool {
        isRailReady && data.maxWithdrawable >= Env.msatsPerSat
            && (!data.isFixedAmount || data.maxWithdrawable % Env.msatsPerSat == 0)
    }

    private func handleLnurlWithdraw(_ data: LnurlWithdrawData) {
        let isRailReady = lightningService.channelFreeRail?.isReady == true && !SparkManager.shared.isExiting
        guard lightningService.status?.isRunning == true || Self.isWithdrawReceivedOnRail(data, isRailReady: isRailReady) else {
            toast(type: .error, title: "Lightning not running", description: "Please try again later.")
            return
        }

        if (data.minWithdrawable ?? 0) > data.maxWithdrawable {
            toast(
                type: .warning,
                title: t("other__lnurl_withdr_error"),
                description: t("other__lnurl_withdr_error_minmax")
            )
            return
        }

        // Spark receives without inbound liquidity, so only a channel-only wallet can lack the capacity.
        let lightningBalance = lightningService.balances?.totalLightningBalanceSats ?? 0
        if lightningService.channelFreeRail?.isReady != true, lightningBalance < max(1, data.minWithdrawableSat) {
            toast(
                type: .warning,
                title: t("other__lnurl_withdr_error"),
                description: t("other__lnurl_withdr_error_no_capacity")
            )
            return
        }

        lnurlWithdrawData = data
    }

    private func handleLnurlAuth(_ data: LnurlAuthData, lnurl: String) {
        // Check if lightning service is running
        guard lightningService.status?.isRunning == true else {
            toast(type: .error, title: "Lightning not running", description: "Please try again later.")
            return
        }

        showScannedRouteSheet(.lnurlAuth, data: LnurlAuthConfig(lnurl: lnurl, authData: data))
    }

    private func handlePubkyAuthApproval(_ authUrl: String) async {
        let request: PubkyAuthRequest

        do {
            request = try PubkyAuthRequest.parse(url: authUrl)
        } catch {
            Logger.error("Failed to parse pubky auth URL: \(error)", context: "AppViewModel")
            sheetViewModel.hideSheetIfActive(.scanner, reason: "Invalid Pubky auth request")
            toast(
                type: .error,
                title: t("pubky_auth__invalid_request"),
                accessibilityIdentifier: "PubkyAuthInvalidRequestToast"
            )
            return
        }

        if request.isSignup {
            do {
                let hasIdentity = try PubkyProfileManager.hasStoredIdentity()
                if hasIdentity, !request.isGrantSignup {
                    sheetViewModel.hideSheetIfActive(.scanner, reason: "Pubky identity already exists")
                    toast(type: .info, title: t("pubky_auth__already_signed_in"))
                    return
                }
                if !hasIdentity {
                    showScannedRouteSheet(.pubkyAuthApproval, data: PubkyAuthApprovalConfig(request: request))
                    return
                }
            } catch {
                Logger.error("Failed to read stored Pubky identity: \(error)", context: "AppViewModel")
                sheetViewModel.hideSheetIfActive(.scanner, reason: "Pubky identity check failed")
                toast(type: .error, title: t("pubky_auth__approval_failed"), description: error.localizedDescription)
                return
            }
        }

        let hasSession = (try? Keychain.loadString(key: .paykitSession))?.isEmpty == false
        guard hasSession else {
            sheetViewModel.hideSheetIfActive(.scanner, reason: "Pubky identity is missing")
            toast(type: .warning, title: t("pubky_auth__no_identity"), description: t("pubky_auth__no_identity_desc"))
            return
        }
        let secretKeyHex = PubkyProfileManager.activeSecretKeyHex()
        let signerPublicKey = secretKeyHex.flatMap { try? PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: $0) }
            ?? AdoptedPubkyReference.current?.pubky
        presentPubkyAuthApproval(request, signerPublicKey: signerPublicKey, hasSecretKey: secretKeyHex != nil)
    }

    /// Opens the approval sheet for a sign-in, unless it names a pubky other than this wallet's or the key is out of reach.
    func presentPubkyAuthApproval(_ request: PubkyAuthRequest, signerPublicKey: String?, hasSecretKey: Bool) {
        if let expectedSigner = request.expectedSigner, let signerPublicKey,
           !PubkyAuthRequest.isExpectedSigner(expectedSigner, publicKey: signerPublicKey)
        {
            Logger.warn("Refused pubky auth request for another pubky", context: "AppViewModel")
            sheetViewModel.hideSheetIfActive(.scanner, reason: "Pubky auth request names another pubky")
            toast(
                type: .error,
                title: t("pubky_auth__approval_failed"),
                description: pubkyAuthOtherPubkyDescription(expectedSigner),
                accessibilityIdentifier: "PubkyAuthOtherPubkyToast"
            )
            return
        }
        guard hasSecretKey else {
            sheetViewModel.hideSheetIfActive(.scanner, reason: "Pubky identity requires Ring")
            toast(type: .warning, title: t("pubky_auth__use_ring"), description: t("pubky_auth__use_ring_desc"))
            return
        }

        showScannedRouteSheet(.pubkyAuthApproval, data: PubkyAuthApprovalConfig(request: request))
    }

    /// A scanned node or LNURL channel request asks for a connection to another Lightning node.
    private func refuseNodeConnection() {
        Logger.info("Refused a scanned Lightning node or channel request", context: "AppViewModel")
        sheetViewModel.hideSheet()
        showConnectionUnsupportedToast()
    }

    func claimContactPaymentContext(_ context: ContactPaymentContext, isPreparationCurrent: (() -> Bool)? = nil) -> Bool {
        if let preparation = contactPaymentPreparation, !preparation.isCurrent() {
            discardContactPaymentPreparation(id: preparation.id)
        }
        guard contactPaymentContext == nil, scannedDataHandlingId == nil else { return false }
        contactPaymentContext = context
        contactPaymentPreparation = isPreparationCurrent.map { (context.id, $0) }
        return true
    }

    func finishContactPaymentPreparation(id: UUID) {
        if contactPaymentPreparation?.id == id {
            contactPaymentPreparation = nil
        }
    }

    /// Reclaims a dismissed contact's scan even if its decoder has not responded to task cancellation.
    func discardContactPaymentPreparation(id: UUID) {
        guard contactPaymentContext?.id == id, scannedDataHandlingId == nil || scannedDataHandlingId == id else { return }
        resetSendState()
        if scannedDataHandlingId == id {
            scannedDataHandlingId = nil
        }
    }

    func ownsContactPaymentContext(_ context: ContactPaymentContext) -> Bool {
        contactPaymentContext?.id == context.id
    }

    private func releaseContactPaymentContext(_ context: ContactPaymentContext) {
        guard ownsContactPaymentContext(context) else { return }
        finishContactPaymentPreparation(id: context.id)
        contactPaymentContext = nil
    }

    /// Drops the context and decoded payment a contact selection left behind once the user is back on the contact picker.
    /// A scan in flight, a payment request, another send's state and a replacement context are kept.
    @discardableResult
    func releaseAbandonedContactSelection(contextID: UUID, ownerID: UUID?) -> Bool {
        guard let context = contactPaymentContext, context.id == contextID, context.incomingPaymentRequest == nil,
              scannedDataHandlingId == nil, let ownerID, sendStateOwnerID == ownerID else { return false }
        resetSendState(ownerID: ownerID)
        return true
    }

    var hasSendPaymentTarget: Bool {
        paykitUsesUsdt || scannedLightningInvoice != nil || scannedOnchainInvoice != nil || lnurlPayData != nil
    }

    /// The send a swipe on a review is for. There is none before a payment is decoded, nor once a link took Send over: until the
    /// link's own review opens, Send holds the link's payment with the amount before it.
    func reviewedSendGeneration(ownsSend: Bool) -> UUID? {
        ownsSend && hasSendPaymentTarget ? sendStateGeneration : nil
    }

    /// For after a payment's warnings and authentication: a link opened meanwhile may have replaced the send of `generation`. What
    /// is shown now gets its own swipe, so this one is reset.
    func ensurePaysReviewed(of generation: UUID) throws {
        guard sendStateGeneration == generation else { throw CancellationError() }
    }

    func resetSendState(preservingContactPaymentContext: Bool = false, ownerID: UUID? = nil) {
        sendStateOwnerID = ownerID
        sendStateGeneration = UUID()
        paykitUsesUsdt = false
        paykitSwapRoute = nil
        paykitRoute = nil
        paykitReviewedAmount = nil
        paykitPaymentTerms = nil
        scannedLightningInvoice = nil
        scannedOnchainInvoice = nil
        selectedWalletToPayFrom = .onchain // Reset to default
        lnurlPayData = nil
        lnurlWithdrawData = nil
        if !preservingContactPaymentContext {
            contactPaymentPreparation = nil
            contactPaymentContext = nil
            paykitOnchainPaymentResolution = nil
        }
        resetQuickPay()
    }
}

// MARK: Manual entry validation

extension AppViewModel {
    private static func normalizePaymentInput(_ input: String) -> String {
        input.removingLightningSchemes()
    }

    /// Whether a hardware-wallet send refuses `uri` before decoding it: a `bitcoin:` URI without an address whose
    /// Lightning request is not a BOLT11 invoice, which the decoder would resolve over the network although the send
    /// cannot pay it.
    private static func isRefusedBeforeDecoding(_ uri: String, scope: ScanHandlingScope) -> Bool {
        scope == .onchainPayments && ScannedPaymentRequest.isAddresslessWithoutInvoice(uri)
    }

    private static func hardwareSendLightningError(for data: BitkitCore.Scanner) -> ScanHandlingError? {
        switch data {
        case let .lightning(invoice):
            let network = NetworkValidationHelper.convertNetworkType(invoice.networkType)
            if NetworkValidationHelper.isNetworkMismatch(addressNetwork: network, currentNetwork: Env.network) {
                return .wrongLightningNetwork
            }
            return invoice.isExpired ? .expiredLightningInvoice : .onchainAddressRequired
        case .lnurlPay:
            return .onchainAddressRequired
        default:
            return nil
        }
    }

    private static func hardwareSendValidationResult(for error: Error) -> ManualEntryValidationResult? {
        switch error {
        case ScanHandlingError.onchainAddressRequired: .onchainOnly
        case ScanHandlingError.expiredLightningInvoice: .expiredLightningOnly
        case ScanHandlingError.wrongLightningNetwork: .invalid
        default: nil
        }
    }

    func normalizeManualEntry(_ value: String) -> String {
        value.filter { !$0.isWhitespace }
    }

    func invalidateManualEntryValidation() {
        manualEntryValidationSequence &+= 1
    }

    func resetManualEntryInput() {
        invalidateManualEntryValidation()
        manualEntryInput = ""
        isManualEntryInputValid = false
        manualEntryValidationResult = .empty
    }

    /// Queue validation with debounce
    func validateManualEntryInput(
        _ rawValue: String,
        savingsBalanceSats: Int,
        spendingBalanceSats: Int,
        scope: ScanHandlingScope = .unrestricted
    ) {
        // Increment sequence first so any pending debounced requests become stale
        invalidateManualEntryValidation()
        let currentSequence = manualEntryValidationSequence

        let normalized = normalizeManualEntry(rawValue)

        // Immediately update state for empty input (no debounce needed)
        guard !normalized.isEmpty else {
            manualEntryValidationResult = .empty
            isManualEntryInputValid = false
            return
        }

        let paymentInput = normalized.removingLightningSchemes().lowercased()
        if scope == .onchainPayments, paymentInput.hasPrefix("ethereum:") || paymentInput.hasPrefix("0x") {
            manualEntryValidationResult = .onchainOnly
            isManualEntryInputValid = false
            showValidationErrorToast(for: .onchainOnly)
            return
        }

        // Queue the validation with debounce, including the sequence to detect stale requests
        manualEntryValidationSubject.send((rawValue, savingsBalanceSats, spendingBalanceSats, scope, currentSequence))
    }

    /// Perform the actual validation
    private func performValidation(_ rawValue: String, savingsBalanceSats: Int, spendingBalanceSats: Int, scope: ScanHandlingScope) async {
        let currentSequence = manualEntryValidationSequence

        let normalized = Self.normalizePaymentInput(normalizeManualEntry(rawValue))

        guard !normalized.isEmpty else {
            manualEntryValidationResult = .empty
            isManualEntryInputValid = false
            return
        }

        if PubkyPublicKeyFormat.normalized(normalized) != nil {
            guard currentSequence == manualEntryValidationSequence else { return }
            if PaykitFeatureFlags.isUIEnabled {
                manualEntryValidationResult = .valid
                isManualEntryInputValid = true
            } else {
                manualEntryValidationResult = .invalid
                isManualEntryInputValid = false
                showValidationErrorToast(for: .invalid)
            }
            return
        }

        if normalized.lowercased().hasPrefix("ethereum:") || normalized.lowercased().hasPrefix("0x") {
            let valid = (try? resolveUsdtPaymentRoute(input: normalized)) != nil
            manualEntryValidationResult = valid ? .valid : .invalid
            isManualEntryInputValid = valid
            if !valid {
                showValidationErrorToast(for: .invalid)
            }
            return
        }

        guard !Self.isRefusedBeforeDecoding(normalized, scope: scope),
              let decodedData = try? await scanPaymentOperations.decodeInvoice(normalized)
        else {
            guard currentSequence == manualEntryValidationSequence else { return }
            manualEntryValidationResult = .invalid
            isManualEntryInputValid = false
            showValidationErrorToast(for: .invalid)
            return
        }

        guard currentSequence == manualEntryValidationSequence else { return }

        if scope == .onchainPayments,
           let error = Self.hardwareSendLightningError(for: decodedData),
           let rejection = Self.hardwareSendValidationResult(for: error)
        {
            manualEntryValidationResult = rejection
            isManualEntryInputValid = false
            showValidationErrorToast(for: rejection)
            return
        }

        // Determine validation result based on invoice type and balance
        var result: ManualEntryValidationResult = .valid

        switch decodedData {
        case let .lightning(invoice):
            // Priority 0: Check network first - treat wrong network as invalid
            let invoiceNetwork = NetworkValidationHelper.convertNetworkType(invoice.networkType)
            if NetworkValidationHelper.isNetworkMismatch(addressNetwork: invoiceNetwork, currentNetwork: Env.network) {
                result = .invalid
                break
            }

            // Lightning-only invoice: check spending balance and expiry
            let amountSats = invoice.amountSatoshis

            // Priority 1: Insufficient spending balance (only check if amount > 0)
            if amountSats > 0 && spendingBalanceSats < Int(amountSats) {
                result = .insufficientSpending
            } else if invoice.isExpired {
                // Priority 2: Expired invoice (only after balance check passes)
                result = .expiredLightningOnly
            }

        case let .onChain(invoice):
            // Priority 0: Check network first - treat wrong network as invalid
            let addressValidation = try? validateBitcoinAddress(address: invoice.address)
            let addressNetwork: Network? = addressValidation.map { NetworkValidationHelper.convertNetworkType($0.network) }
            if NetworkValidationHelper.isNetworkMismatch(addressNetwork: addressNetwork, currentNetwork: Env.network) {
                result = .invalid
                break
            }

            // BIP21 with potential lightning parameter. A hardware-wallet send pays on-chain only, so it does not decode
            // the parameter, which could be an LNURL the decoder resolves over the network.
            var canPayLightning = false
            if scope != .onchainPayments, let lnInvoice = invoice.params?["lightning"],
               case let .lightning(lightningInvoice) = try? await scanPaymentOperations.decodeInvoice(lnInvoice)
            {
                // Check for stale request after async decode
                guard currentSequence == manualEntryValidationSequence else { return }

                // Check lightning invoice network too
                let lnNetwork = NetworkValidationHelper.convertNetworkType(lightningInvoice.networkType)
                let lnNetworkMatch = !NetworkValidationHelper.isNetworkMismatch(addressNetwork: lnNetwork, currentNetwork: Env.network)

                // Has lightning fallback - check if lightning is viable
                canPayLightning = lnNetworkMatch && !lightningInvoice.isExpired &&
                    (lightningInvoice.amountSatoshis == 0 || spendingBalanceSats >= Int(lightningInvoice.amountSatoshis))
            }

            if !canPayLightning {
                // On-chain: check savings balance. A hardware send reads its own.
                var savingsBalanceSats = savingsBalanceSats
                if scope != .onchainPayments, savingsBalanceSats < Int(max(invoice.amountSatoshis, 1)), let savingsAtLeast {
                    savingsBalanceSats = await max(savingsBalanceSats, Int(clamping: savingsAtLeast(invoice.amountSatoshis)))
                    guard currentSequence == manualEntryValidationSequence else { return }
                }
                if invoice.amountSatoshis > 0 && savingsBalanceSats < Int(invoice.amountSatoshis) {
                    result = .insufficientSavings
                } else if invoice.amountSatoshis == 0 && savingsBalanceSats == 0 {
                    // Zero-amount invoice: user must have some balance to proceed
                    result = .insufficientSavings
                }
            }

        case .lnurlPay, .lnurlWithdraw, .lnurlAuth:
            // These types are valid if decoded successfully
            result = .valid

        case .lnurlChannel, .nodeId:
            result = .unsupportedConnection

        default:
            result = .invalid
        }

        guard currentSequence == manualEntryValidationSequence else { return }

        manualEntryValidationResult = result
        isManualEntryInputValid = (result == .valid)

        // Show toast for error results
        if result != .valid && result != .empty {
            showValidationErrorToast(for: result)
        }
    }
}

// MARK: LDK Node Events

/// An on-chain receive held by the restore hold. `blockHeight` and `confirmationTime` are nil for a
/// mempool receive.
struct RestoreHeldReceive: Equatable {
    let txid: String
    let amountSats: Int64
    let blockHeight: UInt32?
    let confirmationTime: UInt64?
}

extension AppViewModel {
    /// Lifts the post-restore received-sheet suppression, once the activities the first post-restore
    /// on-chain sync replayed have actually been marked seen.
    ///
    /// The flag must outlive the marking pass: clearing it up front reopens
    /// `presentReceivedSheetForOnchainTransaction` while the pass is still running, and leaves it open
    /// for good if the pass fails, so a historical tx can pop a "Received" sheet. #588
    ///
    /// Records `syncedBlockHeight` as the restore's chain tip, so confirmations the restore already
    /// scanned stay silent after the hold too, then presents the receives held during the sweep.
    /// Call `beginCompletingPendingRestoreActivitySeen` first, synchronously in the event handler.
    @MainActor
    func completePendingRestoreActivitySeen(
        syncedBlockHeight: UInt32,
        markAllSeen: (UInt64) async -> Bool = { cutoff in
            await CoreService.shared.activity.markAllUnseenActivitiesAsSeen(startedBefore: cutoff)
        },
        presentReceive: ((String, Int64) -> Void)? = nil
    ) async {
        defer { isCompletingRestoreHold = false }
        let restoreStartedAt = SettingsViewModel.shared.pendingRestoreActivitySeenSince
        guard restoreStartedAt > 0, await markAllSeen(restoreStartedAt) else { return }
        SettingsViewModel.shared.restoreSyncedBlockHeight = syncedBlockHeight
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 0
        // Every block above the wallet's own first pass came after the restore, whatever the extra wallets reached.
        let heldTip = restoreScanTip ?? syncedBlockHeight
        restoreScanTip = nil

        let held = restoreHeldReceives
        restoreHeldReceives.removeAll()
        let present = presentReceive ?? { [weak self] txid, amountSats in
            self?.presentReceivedSheetForOnchainTransaction(txid: txid, amountSats: amountSats)
        }
        for receive in held {
            if let blockHeight = receive.blockHeight, let confirmationTime = receive.confirmationTime {
                guard Self.shouldPresentConfirmedOnlyReceive(
                    confirmationTime: confirmationTime,
                    blockHeight: blockHeight,
                    restoreSyncedBlockHeight: heldTip
                ) else { continue }
            }
            present(receive.txid, receive.amountSats)
        }
    }

    /// Starts lifting the restore hold on an on-chain `syncCompleted`, returning whether the caller
    /// should run `completePendingRestoreActivitySeen`. Runs synchronously in the event handler: unless
    /// the wallet's own pass already dropped them, the receives held so far came from the restore scan
    /// and are dropped as history, and only one sweep runs, so a later sync cannot raise the recorded
    /// restore tip. #588
    /// `walletSyncedHeight` stands in for the wallet's own pass when the extra wallets' event is handled
    /// before it: the tracker records both passes as ldk-node reports them, ahead of the handlers.
    func beginCompletingPendingRestoreActivitySeen(walletSyncedHeight: UInt32? = nil) -> Bool {
        guard SettingsViewModel.shared.pendingRestoreActivitySeen, !isCompletingRestoreHold else { return false }
        if restoreScanTip == nil {
            restoreHeldReceives.removeAll()
            restoreScanTip = walletSyncedHeight
        }
        isCompletingRestoreHold = true
        return true
    }

    /// Drops the receives the wallet's own first pass after a restore replayed. The extra wallets scan
    /// in their own pass, so a payment the wallet sees before that pass ends is kept and presented.
    /// An extra wallet's replayed unconfirmed receive is kept too: the event names no wallet.
    func dropRestoreScanReceivesIfNeeded(syncType: SyncType, syncedBlockHeight: UInt32) {
        guard syncType == .onchainWallet, SettingsViewModel.shared.pendingRestoreActivitySeen,
              !isCompletingRestoreHold, restoreScanTip == nil
        else { return }
        restoreHeldReceives.removeAll()
        restoreScanTip = syncedBlockHeight
    }

    /// Holds an on-chain receive while the restore hold is up, returning whether it was held.
    /// `blockHeight` and `confirmationTime` are set for a confirmed event, nil for a mempool one.
    @discardableResult
    func holdReceiveDuringRestore(
        txid: String,
        amountSats: Int64,
        blockHeight: UInt32? = nil,
        confirmationTime: UInt64? = nil
    ) -> Bool {
        guard SettingsViewModel.shared.pendingRestoreActivitySeen else { return false }
        guard amountSats > 0 else { return true }
        Logger.debug("Skipping received sheet for tx \(txid) until the restore sweep finishes")
        if !restoreHeldReceives.contains(where: { $0.txid == txid }) {
            restoreHeldReceives.append(
                RestoreHeldReceive(txid: txid, amountSats: amountSats, blockHeight: blockHeight, confirmationTime: confirmationTime)
            )
        }
        return true
    }

    /// What the app tells the user when the on-chain wallet's transactions change. Only `notice` is set here; the
    /// wallet view model has `listed` and `unlisted`.
    var onchainEventEffects: OnchainEventEffects {
        OnchainEventEffects(notice: { [weak self] notice in
            onMainActorNowOrSoon { [weak self] in self?.showOnchainNotice(notice) }
        })
    }

    /// The checks ldk-node's on-chain events pass before `onchainEventEffects` is called.
    var ldkOnchainEventChecks: LdkOnchainEventAdapter.Checks {
        LdkOnchainEventAdapter.Checks(
            holdsReceive: { [weak self] txid, amountSats, blockHeight, confirmationTime in
                self?.holdReceiveDuringRestore(
                    txid: txid, amountSats: amountSats, blockHeight: blockHeight, confirmationTime: confirmationTime
                ) ?? true
            },
            isNewConfirmedReceive: { Self.shouldPresentConfirmedOnlyReceive(confirmationTime: $0, blockHeight: $1) },
            isReceived: { await CoreService.shared.activity.isReceivedTransaction(txid: $0) },
            wasReplaced: { await CoreService.shared.activity.wasTransactionReplaced(txid: $0) }
        )
    }

    /// A notice of the bitkit-core wallet. The event pump decided that the payment is news and stored that it was told,
    /// so nothing is asked here again.
    func showWalletNotice(_ notice: OnchainEventNotice) {
        if case let .received(txid, sats) = notice {
            presentOnchainReceived(txid: txid, sats: sats)
        } else {
            showOnchainNotice(notice)
        }
    }

    /// The one place that shows the received sheet for the bitkit-core wallet, also while the app is not in front: the
    /// sheet is there when it returns.
    /// Without a txid for money at the shown address that the wallet does not list yet.
    func presentOnchainReceived(txid: String?, sats: UInt64) {
        guard sats > 0 else { return }
        presentReceived(ReceivedTxSheetDetails(type: .onchain, sats: sats, paymentId: txid))
    }

    /// While the user cannot see it, the sheet of a payment waits for them. A second payment does not take its place: it is
    /// in the activity list. The same while the sheet waits for another one to close: the second would open at once and
    /// be replaced by the first a moment later.
    private func presentReceived(_ details: ReceivedTxSheetDetails) {
        if sheetViewModel.replacingSheetID == .receivedTx { return }
        let isSeen = canSeeSheets()
        if !isSeen, let waitingReceivedSheet, sheetViewModel.shownOrPendingSheet?.presentationID == waitingReceivedSheet {
            return
        }
        sheetViewModel.showSheet(.receivedTx, data: details)
        let shown = sheetViewModel.shownOrPendingSheet
        waitingReceivedSheet = !isSeen && shown?.id == .receivedTx ? shown?.presentationID : nil
    }

    /// The user leaves an app that was in front and unlocked: the sheet that waited for them was seen.
    func noteSheetsSeen() {
        guard canSeeSheets(), sheetViewModel.activeSheetConfiguration?.presentationID == waitingReceivedSheet else { return }
        waitingReceivedSheet = nil
    }

    func showOnchainNotice(_ notice: OnchainEventNotice) {
        switch notice {
        case let .received(txid, sats):
            presentReceivedSheetForOnchainTransaction(txid: txid, amountSats: Int64(clamping: sats))
        case .receivedReplaced:
            toast(
                type: .info,
                title: t("wallet__toast_received_transaction_replaced_title"),
                description: t("wallet__toast_received_transaction_replaced_description"),
                accessibilityIdentifier: "ReceivedTransactionReplacedToast"
            )
        case .sentReplaced:
            toast(
                type: .info,
                title: t("wallet__toast_transaction_replaced_title"),
                description: t("wallet__toast_transaction_replaced_description"),
                accessibilityIdentifier: "TransactionReplacedToast"
            )
        case .unconfirmed:
            toast(
                type: .warning,
                title: t("wallet__toast_transaction_unconfirmed_title"),
                description: t("wallet__toast_transaction_unconfirmed_description"),
                accessibilityIdentifier: "TransactionUnconfirmedToast"
            )
        case .removed:
            toast(
                type: .warning,
                title: t("wallet__toast_transaction_removed_title"),
                description: t("wallet__toast_transaction_removed_description"),
                accessibilityIdentifier: "TransactionRemovedToast"
            )
        }
    }

    /// Shows the "received" sheet for an incoming on-chain tx, unless it was already shown.
    /// Used by both the received (mempool) and confirmed (straight-to-confirmed) LDK events so a
    /// tx that skips the mempool still notifies the user. See issue #455.
    /// Max distance between a confirmed-only tx's block time and the device clock for it to count as a new
    /// receive. A full wallet scan, as after a migration or when an address type starts being monitored,
    /// replays confirmed events for old txs, and those stay silent. Absolute because block timestamps and
    /// device clocks can each run ahead of the other. Matches `MAX_CONFIRMED_ONLY_AGE` on Android.
    static let maxConfirmedOnlyReceiveAge: TimeInterval = 60 * 60

    /// Whether a confirmed event is a new receive. Also skips any block at or below the tip the latest
    /// seed restore scanned, since a later rescan replays those with block times that can still fall
    /// inside the window. #588
    static func shouldPresentConfirmedOnlyReceive(
        confirmationTime: UInt64,
        blockHeight: UInt32,
        now: Date = Date(),
        isMigrating: Bool = MigrationsService.shared.isShowingMigrationLoading || MigrationsService.shared.needsPostMigrationSync,
        restoreSyncedBlockHeight: UInt32? = nil
    ) -> Bool {
        guard !isMigrating, blockHeight > (restoreSyncedBlockHeight ?? SettingsViewModel.shared.restoreSyncedBlockHeight) else { return false }
        let age = abs(now.timeIntervalSince1970 - TimeInterval(confirmationTime))
        return age <= maxConfirmedOnlyReceiveAge
    }

    private func presentReceivedSheetForOnchainTransaction(txid: String, amountSats: Int64) {
        guard amountSats > 0 else { return }

        // Reserve the txid synchronously on the MainActor (no await between check and insert) so the
        // received and confirmed events for the same tx can't both pass the seen-check and present the
        // sheet twice. The persisted seenAt still handles cross-launch dedup; this closes the in-session
        // concurrency race.
        guard receivedSheetInFlightTxids.insert(txid).inserted else { return }

        let sats = UInt64(amountSats)

        Task {
            // 500ms delay so the activity is written to the DB before the dedup/filter checks read it.
            try? await Task.sleep(nanoseconds: 500_000_000)

            if await CoreService.shared.activity.isOnchainActivitySeen(txid: txid) {
                return
            }

            // Spark's withdrawal to Savings is a transfer from Spending, not a payment received.
            if SparkManager.shared.isWithdrawal(txid: txid) {
                await CoreService.shared.activity.markOnchainActivityAsTransfer(txId: txid)
                return
            }

            let shouldShow = await CoreService.shared.activity.shouldShowReceivedSheet(txid: txid, value: sats)
            guard shouldShow else { return }

            await CoreService.shared.activity.markOnchainActivityAsSeen(txid: txid)

            await MainActor.run {
                sheetViewModel.showSheet(.receivedTx, data: ReceivedTxSheetDetails(type: .onchain, sats: sats, paymentId: txid))
            }
            if PaykitFeatureFlags.isUIEnabled {
                await PaykitReceiptService.shared.reconcile()
            }
        }
    }

    /// Switches off the address types a restored wallet never used, some time after the sync. The request is kept until
    /// that is done: an app that dies before, or a balance that cannot be read, leaves it to a later sync.
    func startRestorePrune(
        delay: Duration = .seconds(30),
        prune: @escaping @MainActor () async -> Bool = { await SettingsViewModel.shared.pruneEmptyAddressTypesAfterRestore() }
    ) {
        guard SettingsViewModel.shared.pendingRestoreAddressTypePrune, restorePruneTask == nil, !isResettingMigration else { return }
        restorePruneTask = Task { @MainActor in
            defer { restorePruneTask = nil }
            guard await (try? Task.sleep(for: delay)) != nil, await prune() else { return }
            SettingsViewModel.shared.pendingRestoreAddressTypePrune = false
        }
    }

    /// Invalidates captured retries and drains queued activity writes before databases/defaults are wiped.
    func cancelMigrationSyncForWipe() async {
        isResettingMigration = true
        migrations.invalidatePendingRetries()
        postMigrationSyncTask?.cancel()
        await postMigrationSyncTask?.value
        // The next wallet's address types are not this one's to judge
        restorePruneTask?.cancel()
        await restorePruneTask?.value
    }

    /// Keep the retiring app paused on success, but resume retained metadata if the wipe aborts.
    func withMigrationSyncPausedForWipe(_ wipe: () async throws -> Void) async rethrows {
        await cancelMigrationSyncForWipe()
        do {
            try await wipe()
        } catch {
            isResettingMigration = false
            throw error
        }
    }

    /// What waits until Savings are known: the end of an import from the React Native app, and switching off the address
    /// types a restored wallet never used.
    private func startWorkAfterOnchainSync() {
        let readiness = onchainReadiness.current
        if readiness.syncedOnce, lightningService.status?.isRunning == true {
            beginPostMigrationSync()
        }
        // The work of the import stays asked for, and the next sync that succeeds does it
        if readiness.lastSyncFailed, !readiness.syncedOnce, migrations.isShowingMigrationLoading {
            Logger.warn("The first sync after the import failed, so its screen ends", context: "AppViewModel")
            migrations.isShowingMigrationLoading = false
        }
        if readiness.isHistoryComplete {
            startRestorePrune()
        }
    }

    private func beginPostMigrationSync() {
        guard !isResettingMigration, !isSyncingMigration,
              migrations.needsPostMigrationSync || migrations.shouldRetryPendingMigrationData
        else { return }
        let completingMigration = migrations.needsPostMigrationSync
        let generation = migrations.retryGeneration
        isSyncingMigration = true
        postMigrationSyncTask = Task { @MainActor in
            defer {
                self.isSyncingMigration = false
                self.postMigrationSyncTask = nil
            }
            await postMigrationSyncOperations.waitForRunningImport()
            guard migrations.isRetryCurrent(generation) else { return }
            if completingMigration {
                await postMigrationSyncOperations.syncPayments()
                guard migrations.isRetryCurrent(generation) else { return }
                await postMigrationSyncOperations.markActivitiesSeen()
                guard migrations.isRetryCurrent(generation) else { return }
            }
            await postMigrationSyncOperations.reapplyMetadata(completingMigration)
            guard migrations.isRetryCurrent(generation) else { return }
            migrations.needsPostMigrationSync = false
            migrations.recordPendingMigrationRetry()

            if migrations.canCleanupAfterMigration {
                if migrations.isShowingMigrationLoading {
                    try? await LightningService.shared.restart()
                    guard migrations.isRetryCurrent(generation) else { return }
                }
                SettingsViewModel.shared.updatePinEnabledState()
                migrations.cleanupAfterMigration()
            } else {
                Logger.info("Post-migration sync incomplete, pending data will retry with backoff", context: "AppViewModel")
            }
            migrations.isRestoringFromRNRemoteBackup = false
            migrations.isShowingMigrationLoading = false
        }
    }

    func handleNodeEvent(_ event: NodeEvent) {
        switch event {
        case let .payment(.received(paymentId, paymentHash, amountMsat)):
            Task {
                if let paymentId {
                    if await CoreService.shared.activity.isActivitySeen(id: paymentId) {
                        return
                    }
                    await CoreService.shared.activity.markActivityAsSeen(id: paymentId)
                }

                await MainActor.run {
                    let sats = LightningAmountConversion.satsCeil(fromMsats: amountMsat)
                    presentReceived(ReceivedTxSheetDetails(type: .lightning, sats: sats, paymentId: paymentHash))
                }
                if PaykitFeatureFlags.isUIEnabled {
                    try? await CoreService.shared.activity.syncLdkNodePayments(LightningService.shared.listPayments() ?? [])
                    await PaykitReceiptService.shared.reconcile()
                }
            }
        case .ldk(.channelPending(channelId: _, userChannelId: _, formerTemporaryChannelId: _, counterpartyNodeId: _, fundingTxo: _)):
            // Only relevant for channels to external nodes
            break
        case .ldk(.channelReady(channelId: _, userChannelId: _, counterpartyNodeId: _, fundingTxo: _)):
            _ = Task {
                if await shouldShowFirstChannelReadyToast() {
                    toast(
                        type: .lightning,
                        title: t("lightning__channel_opened_title"),
                        description: t("lightning__channel_opened_msg"),
                        visibilityTime: 5.0,
                        accessibilityIdentifier: "SpendingBalanceReadyToast"
                    )
                }
            }
        case .ldk(.channelClosed(channelId: _, userChannelId: _, counterpartyNodeId: _, reason: _)):
            break
        case let .payment(.successful(paymentId, paymentHash, paymentPreimage, feePaidMsat)):
            Task {
                await PaykitPaymentProofService.shared.completeLightningPayment(
                    paymentHash: paymentHash,
                    preimage: paymentPreimage,
                    priority: .interactive
                )
                await PaykitAllowanceExecutor.shared.lightningPaymentSettled(paymentHash: paymentHash, succeeded: true)
            }
            let outcome = QuickPayPaymentCoordinator.shared.complete(
                paymentId: paymentId,
                paymentHash: paymentHash,
                success: true,
                feePaidMsat: feePaidMsat
            )
            let hash = outcome.invoicePaymentHash ?? paymentHash
            let awaitingSheet = pendingPaymentHashes.contains(hash)
            if awaitingSheet {
                pendingPaymentHashes.remove(hash)
                sendSheetPendingResolution = SendSheetPendingResolution(
                    paymentHash: hash,
                    success: true,
                    feePaidSats: outcome.wasQuickPay ? (feePaidMsat ?? 0) / 1000 : nil
                )
            }
            if awaitingSheet || outcome.wasQuickPay, !isQuickPayHandling(paymentHash: hash) {
                toast(
                    type: .lightning,
                    title: t("wallet__toast_payment_success_title"),
                    description: t("wallet__toast_payment_success_description"),
                    accessibilityIdentifier: "PaymentSuccessToast"
                )
            }
        case let .payment(.failed(paymentId, paymentHash, reason)):
            let outcome = QuickPayPaymentCoordinator.shared.complete(
                paymentId: paymentId,
                paymentHash: paymentHash,
                success: false
            )
            let hash = paymentHash ?? outcome.invoicePaymentHash ?? paymentId
            if let paymentHash = paymentHash ?? paymentId {
                Task {
                    await PaykitPaymentProofService.shared.failLightningPayment(paymentHash: paymentHash)
                    await PaykitAllowanceExecutor.shared.lightningPaymentSettled(paymentHash: paymentHash, succeeded: false)
                }
            }
            let awaitingSheet = hash.map { pendingPaymentHashes.contains($0) } ?? false
            if let hash, awaitingSheet {
                pendingPaymentHashes.remove(hash)
                sendSheetPendingResolution = SendSheetPendingResolution(paymentHash: hash, success: false, failureReason: reason)
            }
            let isHandledByQuickPay = hash.map { isQuickPayHandling(paymentHash: $0) } ?? false
            if awaitingSheet || outcome.wasQuickPay, !isHandledByQuickPay {
                toast(
                    type: .error,
                    title: t("wallet__toast_payment_failed_title"),
                    description: t("wallet__payment_failed_description"),
                    accessibilityIdentifier: "PaymentFailedToast"
                )
            }
        case .ldk(.paymentReceived), .ldk(.paymentSuccessful), .ldk(.paymentFailed):
            // Delivered as `.payment`.
            break
        case .ldk(.paymentClaimable):
            break
        case .ldk(.paymentForwarded):
            break
        case .ldk(.probeSuccessful(paymentId: _, paymentHash: _, routeFeeMsat: _)):
            break
        case .ldk(.probeFailed(paymentId: _, paymentHash: _, shortChannelId: _, routeFeeMsat: _)):
            break

        // MARK: New Onchain Transaction Events

        case .ldk(.onchainTransactionReceived), .ldk(.onchainTransactionConfirmed), .ldk(.onchainTransactionReplaced),
             .ldk(.onchainTransactionReorged), .ldk(.onchainTransactionEvicted):
            // Savings are bitkit-core's, which announces its own transactions
            break

        // MARK: Splice Events

        case .ldk(.splicePending), .ldk(.spliceFailed):
            break

        // MARK: Sync Events

        case let .ldk(.syncProgress(syncType, progressPercent, _, _)):
            Logger.debug("Sync progress: \(syncType) \(progressPercent)%")
        case let .ldk(.syncCompleted(syncType, syncedBlockHeight)):
            Logger.info("Sync completed: \(syncType) at height \(syncedBlockHeight)")
            // The import's channel data needs the node, and Savings may have been ready before it
            startWorkAfterOnchainSync()

        // MARK: Balance Events

        case let .ldk(.balanceChanged(oldSpendableOnchain, newSpendableOnchain, _, _, oldLightning, newLightning)):
            Logger.debug("Balance changed: onchain \(oldSpendableOnchain)->\(newSpendableOnchain) lightning \(oldLightning)->\(newLightning)")
        }
    }

    private func shouldShowFirstChannelReadyToast() async -> Bool {
        await MainActor.run {
            max(lightningService.channelCacheCount, lightningService.channels?.count ?? 0) == 1
        }
    }
}

// MARK: - Timed Sheets

extension AppViewModel {
    func ignoreAppUpdate() {
        appUpdateIgnoreTimestamp = Date().timeIntervalSince1970
    }

    func ignoreBackup() {
        backupIgnoreTimestamp = Date().timeIntervalSince1970
    }

    func ignoreHighBalance() {
        highBalanceIgnoreCount += 1
        highBalanceIgnoreTimestamp = Date().timeIntervalSince1970
    }
}
