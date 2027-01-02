import BitkitCore
import Combine
import LDKNode
import os
import enum Paykit.DispatchApprovalError
import enum Paykit.HomeserverError
import enum Paykit.MethodError
import struct Paykit.ResumedAppApproval
import enum Paykit.StorageError
import enum Paykit.WalletError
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

/// A payment to a contact, or of a request a contact sent, and the ways Paykit offers to pay it.
struct ContactPaymentContext: Equatable {
    let id: UUID
    let publicKey: String
    let incomingPaymentRequest: PaykitIncomingRequest?
    /// The wallet's first choice first. Each carries what it is paid: a request's price, or for a contact the amount asked for
    /// last, the smallest one until the user entered it.
    var destinations: [PaykitDestination]
    /// What the user was asked before a payment to a contact with earlier ones still open.
    var payAgain: PaykitPayAgainConsent?
    private let toastRemovals = ToastWindowManager.paymentToastRemovals

    /// `payAgain` as it stands: what the user agreed to ends once the app locks or the identity that pays leaves.
    var askedPayAgain: PaykitPayAgain? {
        payAgain.map {
            var asked = $0.again
            asked.isAgreed = asked.isAgreed && isPayerSignedIn && $0.isBeforeLock()
            return asked
        }
    }

    /// Whether the identity that pays hasn't left since it chose to, after which nothing says how its payment ended any more.
    var isPayerSignedIn: Bool {
        toastRemovals == ToastWindowManager.paymentToastRemovals
    }

    var requiresAssetSelection: Bool {
        destinations.contains { $0.kind == .usdt } || isPricedByRate
    }

    /// The request asks for another currency than it is paid in, at a rate its payee set.
    var isPricedByRate: Bool {
        guard let request = incomingPaymentRequest else { return false }
        return request.asset != PaykitBitcoin.asset || destinations.contains { $0.amount.asset != request.asset }
    }

    /// An on-chain and a Lightning endpoint, between which the router picks, Spark's leg to the on-chain one included.
    var hasMixedBitcoinEndpoints: Bool {
        destinations.contains { $0.kind == .onchain } && destinations.contains { $0.kind?.isLightning == true }
    }

    /// The destination of `kind`, at `value` when the contact lists more than one.
    func destination(_ kind: PaykitDestinationKind, value: String? = nil) -> PaykitDestination? {
        destinations.first { destination in
            guard destination.kind == kind else { return false }
            guard let value else { return true }
            // A decoder may write either in lower case.
            return kind == .onchain
                ? OnchainAddress.isSame(destination.value, value)
                : destination.value.caseInsensitiveCompare(value) == .orderedSame
        }
    }

    /// What paying the request at a destination of `kind` costs, in whole sats; nil for a contact, whose amount the user enters.
    func requestedSats(_ kind: PaykitDestinationKind, value: String? = nil) -> UInt64? {
        guard incomingPaymentRequest != nil else { return nil }
        return destination(kind, value: value)?.units
    }

    /// What paying the request at its LNURL costs exactly; nil for a contact.
    var requestedLnurlMsats: UInt64? {
        guard incomingPaymentRequest != nil else { return nil }
        return destination(.lnurl).flatMap { PaykitBitcoin.msats($0.amount) }
    }

    /// Whether an invoice for `satoshis`, as decoded, asks for what the request does. One without an amount takes any.
    func acceptsLightningInvoiceAmount(satoshis: UInt64) -> Bool {
        guard incomingPaymentRequest != nil, satoshis > 0, let requested = destination(.bolt11) else { return true }
        // The decoder rounds a fraction of a sat up too.
        return requested.units == satoshis
    }

    func prefersUsdt(
        onchainBalanceSats: UInt64,
        canSendLightning: Bool = false,
        usdtBalance: UInt64 = 0,
        isUsdtEnabled: Bool = true
    ) -> Bool {
        guard let usdt = destination(.usdt) else { return false }
        if destinations.allSatisfy({ $0.kind == .usdt }) {
            return true
        }
        guard isUsdtEnabled else { return false }
        if let request = incomingPaymentRequest, request.asset != PaykitBitcoin.asset {
            return usdt.units.map { usdtBalance >= $0 } ?? false
        }
        return onchainBalanceSats == 0 && !canSendLightning && usdtBalance > 0
    }

    init(
        id: UUID = UUID(),
        publicKey: String,
        incomingPaymentRequest: PaykitIncomingRequest? = nil,
        destinations: [PaykitDestination] = []
    ) {
        self.id = id
        self.publicKey = publicKey
        self.incomingPaymentRequest = incomingPaymentRequest
        self.destinations = destinations
    }

    static func == (lhs: ContactPaymentContext, rhs: ContactPaymentContext) -> Bool {
        lhs.id == rhs.id && lhs.incomingPaymentRequest?.id == rhs.incomingPaymentRequest?.id && lhs.destinations == rhs.destinations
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
    /// Whether Spark alone pays this invoice while the node is off, so its review doesn't wait for the node.
    var sparkAlonePays: (_ bolt11: String, _ amountSats: UInt64?) -> Bool = { _, _ in false }
    var canRouteThroughSpark: @MainActor () -> Bool = { PaykitRouteService.canRouteThroughSpark }
    var isSparkConnecting: @MainActor () -> Bool = { false }
    var isNodeStarting: @MainActor () -> Bool = { false }
    /// How many seconds what starts or reconnects is waited for.
    var startingLimit: TimeInterval = 10
    /// A QuickPay already tracks this payment hash, so a rescan replays its status.
    var hasOpenQuickPay: @MainActor (String) -> Bool = { QuickPayPaymentCoordinator.shared.hasOpen($0) }
    /// Whether this invoice has a Lightning payment that went through or still can, nil where that can't be told.
    var wasSent: @MainActor (_ bolt11: String, _ paymentHash: String) async -> Bool? = { _, _ in false }
    /// How long that is waited for. It can't be told then.
    var wasSentLimit: Duration = .seconds(3)
    /// As `wasSent`, and whether it went through.
    var earlierPayment: @MainActor (_ bolt11: String, _ paymentHash: String) async -> EarlierLightningPayment? = { _, _ in .unsent }
    /// Whether a payment of this invoice was reported as gone through. That can happen while the two above are still asked.
    var wasReportedPaid: (_ paymentHash: String) -> Bool = { _ in false }
    /// Whether the app keeps a send of this invoice, for where `earlierPayment` can't tell or one began since.
    var keepsSend: @MainActor (_ paymentHash: String) -> Bool = { _ in false }
    var detailsLimit = LnurlHelper.detailsLimit

    /// Decodes scanned or pasted text, refusing a request `ScannedPaymentRequest.isRefused` names.
    static func decodeScanned(_ text: String) async throws -> BitkitCore.Scanner {
        guard !ScannedPaymentRequest.isRefused(text) else { throw BitkitCore.DecodingError.InvalidAddress }
        return try await decode(invoice: text)
    }

    @MainActor
    static func live(lightningService: LightningService, isNodeStarting: @escaping @MainActor () -> Bool = { false }) -> ScanPaymentOperations {
        ScanPaymentOperations(
            state: {
                let channels = lightningService.channels
                return ScanPaymentState(
                    isNodeRunning: lightningService.status?.isRunning == true,
                    spendableOnchainBalanceSats: lightningService.balances?.spendableOnchainBalanceSats ?? 0,
                    totalLightningBalanceSats: (lightningService.balances?.totalLightningBalanceSats ?? 0)
                        + (lightningService.channelFreeRail?.balanceSats ?? 0),
                    hasChannels: channels?.isEmpty == false,
                    hasUsableChannels: channels?.contains(where: \.isUsable) == true,
                    hasChannelFreeRail: lightningService.channelFreeRail?.isReady == true,
                    hasKnownChannels: ScanPaymentState.mayHaveChannels(
                        publishedChannels: channels,
                        storedChannelCount: UserDefaults.standard.object(forKey: "channelCount") as? Int
                    ),
                    channelOutboundSats: LightningService.outboundSats(channels ?? [])
                )
            },
            canSendLightning: lightningService.canSend,
            sparkAlonePays: lightningService.sparkAlonePays,
            isSparkConnecting: {
                let spark = SparkManager.shared
                return spark.isSupported && !spark.isReady && !spark.hasStartFailed && !spark.isExiting
            },
            isNodeStarting: isNodeStarting,
            wasSent: { await lightningService.wasSent(bolt11: $0, paymentHash: $1) },
            earlierPayment: { await lightningService.earlierPayment(bolt11: $0, paymentHash: $1) },
            wasReportedPaid: lightningService.wasReportedPaid,
            keepsSend: { lightningService.keepsSend(paymentHash: $0) }
        )
    }
}

@MainActor
struct PostMigrationSyncOperations {
    var syncPayments: () async -> Void
    var markActivitiesSeen: () async -> Void
    var reapplyMetadata: (Bool) async -> Void

    static func live(migrations: MigrationsService) -> Self {
        Self(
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
    private let askForPause: () async -> Void
    // Send flow
    @Published var scannedLightningInvoice: LightningInvoice?
    @Published var scannedOnchainInvoice: OnChainInvoice?
    @Published var selectedWalletToPayFrom: WalletType = .onchain
    @Published var manualEntryInput: String = ""
    @Published var isManualEntryInputValid: Bool = false
    @Published var manualEntryValidationResult: ManualEntryValidationResult = .empty
    @Published var contactPaymentContext: ContactPaymentContext? {
        didSet { tellUnshownEnds() }
    }

    /// Asks whether to pay a contact while an earlier payment to it can still go through.
    @Published private(set) var payAgainPrompt: PayAgainPrompt?
    private var payAgainAnswer: CheckedContinuation<Bool, Never>?
    private var payAgainEnds: AnyCancellable?

    private enum ScanRefusal {
        case insufficientFunds(WalletType)
        case other
    }

    private var scanRefusal: ScanRefusal?
    var didRejectScannedPayment: Bool {
        scanRefusal != nil
    }

    var unfundedSource: WalletType? {
        guard case let .insufficientFunds(source) = scanRefusal else { return nil }
        return source
    }

    /// Whether the invoice of the scanned code was sent before, as last asked. The code is then only reviewed over Lightning,
    /// where the swipe shows the earlier payment. While it can't be told, which is nil, the code stays there too, but Savings
    /// and hardware wallets are still offered, and choosing one asks again.
    @Published private(set) var wasSentBefore: Bool? = false
    /// The invoice of a code that a hardware wallet's own Send pays to its address, asked about again before the device signs.
    private(set) var hardwareCodeInvoice: LightningInvoice?
    /// Set until the user has read it, that Send reads another code, or it closes.
    @Published private(set) var hardwareCodeRefusal: HardwareCodeRefusal?
    /// The last tap whose move away from Lightning waits for that answer.
    private var leavingLightning: UUID?
    /// What was entered on Spending for the scanned code, before Savings or a hardware wallet took its address's amount.
    private var enteredSpendingSats: UInt64?
    /// The amount another source brought to the review, until Amount shows it.
    private var switchedAmountSats: UInt64?
    /// The contact's payment was read while the node was off, so what can pay it isn't known: Send waits for the node and
    /// reads it again.
    @Published private(set) var contactPaymentAwaitsNode = false
    @Published var paykitUsesUsdt = false
    @Published var paykitSwapRoute: PaykitSwapRoute?
    @Published var paykitRoute: PaykitRouteUi?
    /// Bumped by each routing request, so only the latest one's answer lands.
    var paykitRoutingGeneration = 0
    @Published var paykitReviewedAmount: PaykitAmount?
    /// The destination of a request the review shows, at the price it shows.
    @Published var paykitPaymentTerms: PaykitDestination?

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
    /// What the contact lists for `lnurlPayData`, nil until one of its LNURLs was picked among others.
    var contactLnurlPayload: String?
    /// `lnurlPayData` opened before the node ran or its channels connected, so Send checks then whether it can be paid.
    var lnurlPayAwaitsChannels = false
    @Published private(set) var sendStateGeneration = UUID()
    // Only a scan started inside this presentation may transfer cleanup ownership to it.
    private(set) var sendStateOwnerID: UUID?

    @Published private(set) var pendingDeepLinkURL: URL?
    /// Prepares a pending contact link; it outlives the main view, which the app lock takes away.
    let contactLinks = ContactLinkRouter()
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
    private(set) var isLocked = false
    private var afterUnlock: ((AppViewModel) -> Void)?
    /// The look-up of the latest failure told for a payment QuickPay holds, nil when that one needed none.
    private(set) var quickPayFailureCheck: Task<Void, Never>?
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
        isLocked = true
        endPayAgain(false)
    }

    func noteAppUnlocked() {
        isLocked = false
        let tell = afterUnlock
        afterUnlock = nil
        tell?(self)
    }

    /// Runs `tell` now or, while the app is locked, after the unlock: a toast would come and go behind the PIN screen. Only
    /// the latest one is kept.
    func onceUnlocked(_ tell: @escaping (AppViewModel) -> Void) {
        guard isLocked else { return tell(self) }
        afterUnlock = tell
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
    /// The Paykit payments `followPendingPayment` follows, by attempt.
    private var followedPayments: [String: FollowedPayment] = [:]
    /// The followed attempt that the open pending screen names. It shows how that one ends also once a link emptied Send.
    var attemptOnScreen: String? {
        didSet { tellUnshownEnds() }
    }

    /// The app that follows Paykit payments, which Paykit's own notices ask before they tell how one ended.
    private(set) weak static var followingPayments: AppViewModel?
    private(set) var isQuickPayActive = false
    private var quickPayPaymentHash: String?

    /// Txids for which a received-sheet presentation has already been started this session.
    /// The received and confirmed LDK events for the same tx each call the presenter, so this
    /// reserves the txid synchronously on the MainActor (before any await) to guarantee the sheet
    /// is presented at most once and avoid a double-notification race. See issue #455.
    /// One that is dropped for good leaves again, so a sheet that isn't open yet doesn't open for it.
    private var receivedSheetInFlightTxids: Set<String> = []
    /// Transactions that another one replaced, until they are reported as evicted too, which comes after that. Their sheet still
    /// opens, as a replacement of the same amount gets none.
    private var replacedTxids: Set<String> = []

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

    /// How the payments shown on a pending screen ended, by payment hash, so SendPendingScreen can navigate. Each stays until
    /// its own screen takes it via consumeSendSheetPendingResolution, as payments can overlap.
    @Published private(set) var sendSheetPendingResolutions: [String: SendSheetPendingResolution] = [:]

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

    /// Drops a held link that can't be routed, so it isn't tried again.
    func dropPendingDeepLink(_ url: URL) {
        guard pendingDeepLinkURL == url else { return }
        pendingDeepLinkURL = nil
        deepLinksRetainedWhileLocked.remove(url)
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

    private static func requiresLightningNode(_ url: URL) -> Bool {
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
    private let coreService: CoreService
    let sheetViewModel: SheetViewModel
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
        askForPause: @escaping () async -> Void = { await PaykitWalletService.shared.askForPause() }
    ) {
        self.askForPause = askForPause
        self.migrations = migrations
        self.postMigrationSyncOperations = postMigrationSyncOperations ?? .live(migrations: migrations)
        self.lightningService = lightningService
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
        scanRefusal = .insufficientFunds(.lightning)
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
        scanRefusal = .other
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
    /// Before the first on-chain sync the Savings balance can predate a deposit, so its refusal is left to the send
    /// sheet, which decides it once that sync lands.
    private func validateOnchainBalance(invoiceAmount: UInt64, onchainBalance: UInt64, hasSyncedSavings: Bool = true) -> Bool {
        guard validateIncomingOnchainPaymentRequestAmount(invoiceAmount) else { return false }
        guard hasSyncedSavings else { return true }
        if invoiceAmount > 0 {
            guard onchainBalance >= invoiceAmount else {
                scanRefusal = .insufficientFunds(.onchain)
                let amountNeeded = invoiceAmount - onchainBalance
                toast(
                    type: .error,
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
                scanRefusal = .other
                toast(
                    type: .error,
                    title: t("other__pay_insufficient_savings"),
                    description: t("other__pay_insufficient_savings_description"),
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
            toast(
                type: .error,
                title: t("other__pay_insufficient_savings"),
                description: t("other__pay_insufficient_savings_description"),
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
        case .valid, .empty:
            break
        }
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
        guard !showHardwareSendScanError(error), !showWalletPaused(error) else { return }
        toast(type: .error, title: t("common__error"), description: Self.toastDescription(for: error))
    }

    /// Says why an Allowance wasn't set, answered, ended or resumed. A wipe or sign-out that ended the call has nothing to report.
    func toastAllowanceFailure(_ error: Error) {
        guard !PaykitRequestsError.isQuietEnd(error, isShown: true) else { return }
        // The app ended the wait for the user's Dispatch, and nothing changed.
        let isWaitEnded = (error as? WalletError).flatMap(PaykitWalletRequests.failure(of:))?.code() == "wait_ended"
        guard isWaitEnded || PaykitWalletService.lacksConnection(error) else { return toast(error) }
        Logger.error("Allowance may not have changed: \(PaykitWalletService.describe(error))", context: "AppViewModel")
        let description = t(isWaitEnded ? "other__try_again" : "pubky_auth__identity_unavailable_desc")
        toast(type: .error, title: t("common__error"), description: description)
    }

    /// Says that another phone took over the Paykit wallet when that is why it refused, and returns whether it was.
    func showWalletPaused(_ error: Error) -> Bool {
        guard PaykitWalletPause.isRefusal((error as? AppError)?.underlyingError ?? error) else { return false }
        toastWalletPaused()
        return true
    }

    /// Says that a change of a contact may still go through when that is all that is known of it, and returns whether it was.
    func showContactUnconfirmed(_ error: Error) -> Bool {
        guard error as? PaykitContactsError == .unconfirmed else { return false }
        toast(
            type: .info, title: t("subscriptions__pending"), description: t("subscriptions__unanswered_description"),
            accessibilityIdentifier: "ContactUnconfirmedToast"
        )
        return true
    }

    /// As `showWalletPaused(_:)`, before the call: whether another phone goes on with the Paykit wallet as far as this one knows.
    func showWalletPaused() -> Bool {
        guard PaykitWalletPause.shared.stands else { return false }
        toastWalletPaused()
        return true
    }

    /// The session a contact change starts in. Without one it says why, so a tap on Save, Edit or Delete is never ignored
    /// silently.
    func sessionForContactChange(
        _ profile: PubkyProfileManager
    ) -> (session: PubkyProfileManager.SignedInSession, isCurrent: @MainActor () -> Bool)? {
        if let refusal = profile.contactChangeRefusal {
            toast(type: .warning, title: refusal)
        }
        return profile.sessionCheck()
    }

    func toastWalletPaused() {
        // Whichever call was refused, the card that offers to carry on here shows now, not with the next read of the feed.
        Task { await askForPause() }
        toast(
            type: .error, title: t("subscriptions__phone_paused_title"), description: t("subscriptions__phone_paused_description"),
            accessibilityIdentifier: "WalletPausedToast"
        )
    }

    func showHardwareSendScanError(_ error: Error) -> Bool {
        guard let result = Self.hardwareSendValidationResult(for: error) else { return false }
        showValidationErrorToast(for: result)
        return true
    }

    /// Pubky and Paykit errors describe themselves as the raw Swift enum (`BitkitCore.PubkyError.Transport(reason: ...)`),
    /// so they are logged and shown as a retry hint instead.
    nonisolated static func toastDescription(for error: Error) -> String {
        if let jadeMessage = HwErrorPresenter.jadeMessage(from: error) {
            return jadeMessage
        }
        let underlyingError = (error as? AppError)?.underlyingError ?? error
        if underlyingError is PubkyError {
            Logger.error("Pubky error shown as toast: \(underlyingError)", context: "AppViewModel")
            return t("other__try_again")
        }
        if isPaykitError(underlyingError) {
            Logger.error("Paykit error shown as toast: \(PaykitWalletService.describe(underlyingError))", context: "AppViewModel")
            if case WalletError.UpdateRequired = underlyingError {
                return t("profile__update_required")
            }
            if PaykitWalletPause.isRefusal(underlyingError) {
                return t("subscriptions__phone_paused_description")
            }
            return t("other__try_again")
        }
        return error.localizedDescription
    }

    private nonisolated static func isPaykitError(_ error: Error) -> Bool {
        error is WalletError || error is DispatchApprovalError || error is MethodError || error is StorageError || error is HomeserverError
            || error is PaykitSignerRestoreUsed || error is PaykitRingRemoval.RemovedByRing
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

// MARK: Paying a contact with an earlier payment still open

extension AppViewModel {
    /// Asks on the screen in front whether to pay beside the payments `again` names. Nil unless the user goes on, also once one of them
    /// went through or all ended, the app locks or the identity leaves, and without one to ask about. The answer pays nothing.
    func agreesToPayAgain(_ again: PaykitPayAgain, host: PaykitRequestsHost = PaykitWalletRequests.shared) async -> PaykitPayAgainConsent? {
        guard !again.attemptIds.isEmpty else { return nil }
        let prompt = PayAgainPrompt(again: again, presentationID: sheetViewModel.activeSheetConfiguration?.presentationID)
        let isBeforeLock = lockCheck()
        let goesOn = await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                endPayAgain(false)
                guard !Task.isCancelled, !isLocked else { return answer.resume(returning: false) }
                payAgainAnswer = answer
                payAgainPrompt = prompt
                // Also asks at once, as one can have ended since `again` was read.
                payAgainEnds = host.paymentEnds.map { _ in false }.merge(with: ToastWindowManager.paymentToastsRemoved.map { _ in true })
                    .receive(on: DispatchQueue.main).prepend(false)
                    .sink { [weak self] isPayerGone in
                        let earlier = host.earlierPayments(again)
                        let isOver = !earlier.isEmpty && (earlier.contains(.paid) || !earlier.contains(.submitting))
                        if isPayerGone || isOver {
                            self?.answerPayAgain(false, for: prompt.id)
                        }
                    }
                if payAgainAnswer == nil {
                    payAgainEnds = nil
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.answerPayAgain(false, for: prompt.id)
            }
        }
        guard goesOn, isBeforeLock() else { return nil }
        var agreed = again
        agreed.isAgreed = true
        return PaykitPayAgainConsent(again: agreed, isBeforeLock: isBeforeLock)
    }

    /// Ends the question of `promptId`, and not one that took its place. Only its button that goes on says yes. Returns whether it was
    /// still asked.
    @discardableResult
    func answerPayAgain(_ goesOn: Bool, for promptId: UUID) -> Bool {
        guard payAgainPrompt?.id == promptId else { return false }
        endPayAgain(goesOn)
        return true
    }

    private func endPayAgain(_ goesOn: Bool) {
        let answer = payAgainAnswer
        payAgainAnswer = nil
        payAgainEnds = nil
        if payAgainPrompt != nil {
            payAgainPrompt = nil
        }
        answer?.resume(returning: goesOn)
    }

    /// The review of `context` paid nothing for `earlier`. Once the user agrees, its next swipe pays. What was asked stays with it
    /// whatever the answer, and it closes when one of those payments went through.
    func askToPayAgain(
        _ earlier: PaykitEarlierPaymentOpen, for context: ContactPaymentContext, host: PaykitRequestsHost = PaykitWalletRequests.shared
    ) async {
        guard ownsContactPaymentContext(context) else { return }
        guard !earlier.again.attemptIds.isEmpty else { return closePayingAgain() }
        contactPaymentContext?.payAgain = PaykitPayAgainConsent(again: earlier.again, isBeforeLock: lockCheck())
        let agreed = await agreesToPayAgain(earlier.again, host: host)
        guard ownsContactPaymentContext(context) else { return }
        if let agreed {
            contactPaymentContext?.payAgain = agreed
        } else {
            leavePayingAgain(host: host)
        }
    }

    /// Closes a Send that would pay beside an earlier payment once that went through, which the app tells by itself.
    @discardableResult
    func leavePayingAgain(host: PaykitRequestsHost = PaykitWalletRequests.shared) -> Bool {
        guard let asked = contactPaymentContext?.payAgain?.again, host.earlierPayments(asked).contains(.paid) else { return false }
        closePayingAgain()
        return true
    }

    private func closePayingAgain() {
        sheetViewModel.hideSheetIfActive(.send, reason: "An earlier payment to the contact went through")
    }
}

// MARK: Pending payment tracking

extension AppViewModel {
    func addPendingPaymentHash(_ hash: String) {
        // An earlier payment of the same invoice may have ended with no screen open to take its end.
        consumeSendSheetPendingResolution(paymentHash: hash)
        pendingPaymentHashes.insert(hash)
    }

    /// A Paykit payment told of once: by its pending screen while Send is still on `context`, by a toast after that.
    private struct FollowedPayment {
        /// Nil when its screen finds out by itself how it ends.
        let paymentHash: String?
        let context: ContactPaymentContext
        /// How the user was told that it ended, nil until then.
        var isPaid: Bool?
        /// How it ended, which its screen still has to show.
        var unshownEnd: Bool?
    }

    /// Follows a Paykit attempt before its pending screen opens. `end` reads how it ended if that came in before.
    func followPendingPayment(
        _ hash: String, attemptId: String, context: ContactPaymentContext, end: () async -> SendSheetPendingResolution?
    ) async {
        followedPayments = followedPayments.filter { $0.value.paymentHash != hash || $0.value.isPaid != nil }
        followedPayments[attemptId] = FollowedPayment(paymentHash: hash, context: context)
        Self.followingPayments = self
        addPendingPaymentHash(hash)
        guard let end = await end() else { return }
        endPendingPayment(end)
    }

    /// Follows a Paykit attempt whose screen finds out by itself how it ends.
    func followPayment(attemptId: String, context: ContactPaymentContext) {
        followedPayments[attemptId] = FollowedPayment(paymentHash: nil, context: context)
        Self.followingPayments = self
    }

    /// What a followed attempt pays, also once a link emptied Send.
    func followedContext(ofAttempt attemptId: String) -> ContactPaymentContext? {
        followedPayments[attemptId]?.context
    }

    /// Whether Send is still on a followed attempt and shows how it ends: only the one its screen names, if it names one.
    private func isOnScreen(_ attemptId: String, _ context: ContactPaymentContext) -> Bool {
        attemptOnScreen.map { $0 == attemptId } ?? ownsContactPaymentContext(context)
    }

    /// Send showed how the payment it is on ended, so nothing tells it again once Send closes.
    func showedPaymentEnd(isPaid: Bool) {
        for (attemptId, followed) in followedPayments
            where followed.paymentHash == nil && followed.isPaid == nil && isOnScreen(attemptId, followed.context)
        {
            followedPayments[attemptId]?.isPaid = isPaid
        }
    }

    /// Whether the user is told here that a followed attempt ended as Paykit says, now or when its payment's event came.
    func tellsEnd(ofAttempt attemptId: String, isPaid: Bool) -> Bool {
        guard let followed = followedPayments[attemptId] else { return false }
        if followed.isPaid == nil {
            if let paymentHash = followed.paymentHash {
                endPendingPayment(SendSheetPendingResolution(paymentHash: paymentHash, success: isPaid))
            } else if isOnScreen(attemptId, followed.context) {
                // Its screen shows the same while Send is still on it.
                followedPayments[attemptId]?.unshownEnd = isPaid
                return true
            }
        }
        // One shown as paid isn't told as failed any more, as for the ends left below.
        let shown = followedPayments[attemptId]?.isPaid
        return shown == true || shown == isPaid
    }

    /// Whether a followed attempt was shown as paid, or its screen still has to show that.
    func isPaid(attempt attemptId: String) -> Bool {
        guard let followed = followedPayments[attemptId] else { return false }
        return followed.isPaid == true || followed.unshownEnd == true
    }

    /// Tells the ends left to a screen of Send that is gone without having shown them.
    private func tellUnshownEnds() {
        for (attemptId, followed) in followedPayments where !isOnScreen(attemptId, followed.context) {
            guard let isPaid = followed.unshownEnd else { continue }
            followedPayments[attemptId]?.unshownEnd = nil
            if followed.paymentHash != nil {
                if followed.context.isPayerSignedIn {
                    toastPaymentEnd(isPaid: isPaid)
                }
            } else if followed.isPaid == nil || (isPaid && followed.isPaid == false) {
                // One shown as failed can still turn out paid, but not the other way round.
                followedPayments[attemptId]?.isPaid = isPaid
                guard followed.context.isPayerSignedIn else { continue }
                let isContact = followed.context.incomingPaymentRequest == nil
                if isPaid {
                    PaykitAppOutcomeEffects.show(isContact ? .contactPaid : .paid)
                } else {
                    PaykitAppOutcomeEffects.show(isContact ? .contactPaymentFailed : .failed)
                }
            }
        }
    }

    /// Fails a pending send whose payment can no longer settle, as the payment's own failure event would.
    func failPendingPayment(_ hash: String) {
        endPendingPayment(SendSheetPendingResolution(paymentHash: hash, success: false, failureReason: nil))
    }

    private func endPendingPayment(_ resolution: SendSheetPendingResolution) {
        if resolvePendingPayment(resolution) {
            toastPaymentEnd(isPaid: resolution.success)
        }
    }

    /// Hands the end of a pending payment to its screen. Answers whether a toast tells it as well.
    private func resolvePendingPayment(_ resolution: SendSheetPendingResolution) -> Bool {
        let hash = resolution.paymentHash
        guard pendingPaymentHashes.remove(hash) != nil else { return false }
        sendSheetPendingResolutions[hash] = resolution
        guard let (attemptId, followed) = followedPayments.first(where: { $0.value.paymentHash == hash && $0.value.isPaid == nil }) else {
            return true
        }
        followedPayments[attemptId]?.isPaid = resolution.success
        guard followed.context.isPayerSignedIn else { return false }
        guard ownsContactPaymentContext(followed.context) else { return true }
        followedPayments[attemptId]?.unshownEnd = resolution.success
        return false
    }

    /// As for the ends Paykit tells, a message about another payment waits behind it.
    private func toastPaymentEnd(isPaid: Bool) {
        if isPaid {
            toast(
                type: .lightning,
                title: t("wallet__toast_payment_success_title"),
                description: t("wallet__toast_payment_success_description"),
                accessibilityIdentifier: "PaymentSuccessToast",
                interruptible: false
            )
        } else {
            toast(
                type: .error,
                title: t("wallet__toast_payment_failed_title"),
                description: t("wallet__payment_failed_description"),
                accessibilityIdentifier: "PaymentFailedToast",
                interruptible: false
            )
        }
    }

    /// Called by SendPendingScreen to take its payment's resolution, nil while there is none.
    @discardableResult
    func consumeSendSheetPendingResolution(paymentHash hash: String) -> SendSheetPendingResolution? {
        guard sendSheetPendingResolutions[hash] != nil else { return nil }
        for (attemptId, followed) in followedPayments where followed.paymentHash == hash {
            followedPayments[attemptId]?.unshownEnd = nil
        }
        return sendSheetPendingResolutions.removeValue(forKey: hash)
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
    var paykitPaymentMethod: PaykitDestinationKind {
        paykitUsesUsdt ? .usdt : paykitBitcoinMethod(for: selectedWalletToPayFrom)
    }

    /// The contact's destination the send pays as it stands: the payment names exactly this one.
    var paykitDestination: PaykitDestination? {
        paykitDestination(for: paykitPaymentMethod)
    }

    func paykitDestination(for method: PaykitDestinationKind) -> PaykitDestination? {
        guard let context = contactPaymentContext else { return nil }
        switch method {
        case .onchain:
            return context.destination(.onchain, value: paykitRoute?.serviceLeg?.endpoint.value ?? scannedOnchainInvoice?.address)
        case .bolt11:
            return context.destination(.bolt11, value: scannedLightningInvoice?.bolt11)
        default:
            return context.destination(method)
        }
    }

    /// Amount picks the source and the asset: for a contact that lists USDT or is priced in another asset, and for a mixed
    /// Bitcoin contact while Spark can carry a leg, so an amount no Lightning endpoint takes still reaches the router.
    var contactPaymentPicksSource: Bool {
        guard let context = contactPaymentContext else { return false }
        return context.requiresAssetSelection || (context.hasMixedBitcoinEndpoints && paykitRoute?.offersSparkLeg == true)
    }

    /// Whether Spark alone pays `bolt11`, so that a request for it doesn't wait for the node.
    func sparkAlonePays(bolt11: String, amountSats: UInt64?) -> Bool {
        scanPaymentOperations.sparkAlonePays(bolt11, amountSats)
    }

    /// Whether Spark alone pays the invoice of the request decoded as `data`. A contact without a request waits for the node.
    private func sparkAlonePaysContact(_ data: BitkitCore.Scanner) -> Bool {
        let bolt11: String? = switch data {
        case let .lightning(invoice): invoice.bolt11
        case let .onChain(invoice): invoice.params?["lightning"]
        default: nil
        }
        guard let bolt11, let context = contactPaymentContext, context.incomingPaymentRequest != nil else { return false }
        return sparkAlonePays(bolt11: bolt11, amountSats: context.requestedSats(.bolt11))
    }

    /// The least a contact's payment that was read costs over Lightning: what the request asks, else its invoice's amount or
    /// its LNURL's minimum, 0 when the payer enters any amount.
    func contactLightningSats(_ context: ContactPaymentContext) -> UInt64 {
        context.requestedSats(lnurlPayData == nil ? .bolt11 : .lnurl) ??
            scannedLightningInvoice?.amountSatoshis ?? lnurlPayData?.minSendableSat ?? 0
    }

    /// The method a send prices with. Spending with no Lightning payment to make funds the Spark leg to the on-chain
    /// endpoint, so it takes that endpoint's price, the one the leg pays.
    func paykitBitcoinMethod(for wallet: WalletType) -> PaykitDestinationKind {
        guard wallet == .lightning, paykitRoute?.serviceLeg == nil else { return .onchain }
        if lnurlPayData != nil {
            return .lnurl
        }
        return scannedLightningInvoice == nil && scannedOnchainInvoice != nil ? .onchain : .bolt11
    }
}

// MARK: Scanning/pasting handling

extension AppViewModel {
    func handleScannedData(
        _ uri: String,
        claimedContactPaymentContext: ContactPaymentContext? = nil,
        scope: ScanHandlingScope = .unrestricted,
        alternativeOnchainBalanceSats: UInt64 = 0,
        hasSyncedSavings: Bool = true,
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
        scanRefusal = nil
        defer {
            if scannedDataHandlingId == handlingId {
                scannedDataHandlingId = nil
            }
        }
        func decodeListed(_ value: String) async throws -> BitkitCore.Scanner {
            try await LnurlHelper.decodeListed(value, within: scanPaymentOperations.detailsLimit, scanPaymentOperations.decodeInvoice)
        }

        if let context = claimedContactPaymentContext, scope != .onchainPayments,
           context.requiresAssetSelection || context.hasMixedBitcoinEndpoints && scanPaymentOperations.canRouteThroughSpark()
        {
            resetSendState(preservingContactPaymentContext: true, ownerID: sendPresentationID)
            expectedGeneration = sendStateGeneration
            var shownKinds: Set<PaykitDestinationKind> = []
            for destination in context.destinations where destination.kind != .usdt {
                // Of several of a kind the first is paid, so that one is shown, and the others needn't be readable.
                if let kind = destination.kind, !shownKinds.insert(kind).inserted {
                    continue
                }
                let data = try await decodeListed(destination.value)
                try ensureScannedDataHandlingOwnership(handlingId, claimedContactPaymentContext: context, isCurrentScan: isCurrentScanGeneration)
                switch data {
                case let .onChain(invoice): scannedOnchainInvoice = invoice
                case let .lightning(invoice): scannedLightningInvoice = invoice
                // The first one listed, which is also the one paid. An address or invoice is paid by the value shown.
                case let .lnurlPay(data) where lnurlPayData == nil:
                    lnurlPayData = data
                    contactLnurlPayload = destination.payload
                default: break
                }
            }
            let state = scanPaymentOperations.state()
            let hasLightning = scannedLightningInvoice != nil || lnurlPayData != nil
            let lightningAmount = contactLightningSats(context)
            let canUseLightning = hasLightning && scanPaymentOperations.canSendLightning(max(1, lightningAmount)) ||
                scannedLightningInvoice != nil && Self.awaitsChannel(state, amountSats: lightningAmount)
            paykitUsesUsdt = context.prefersUsdt(
                onchainBalanceSats: max(state.spendableOnchainBalanceSats, alternativeOnchainBalanceSats),
                // Bitcoin balances read as zero without the node, which is no reason to pay in USDT.
                canSendLightning: canUseLightning || !state.isNodeRunning,
                usdtBalance: usdtBalance() ?? 0,
                isUsdtEnabled: SettingsViewModel.shared.isUsdtEnabled
            )
            selectedWalletToPayFrom = canUseLightning || (hasLightning && scannedOnchainInvoice == nil) ? .lightning : .onchain
            let requestedSats = lightningAmount > 0 ? lightningAmount : nil
            let isPaidBySparkAlone = selectedWalletToPayFrom == .lightning && lnurlPayData == nil
                && contactPaymentContext?.incomingPaymentRequest != nil
                && scannedLightningInvoice.map { scanPaymentOperations.sparkAlonePays($0.bolt11, requestedSats) } == true
            contactPaymentAwaitsNode = !state.isNodeRunning && !paykitUsesUsdt && !isPaidBySparkAlone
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
            let canSelectUsdt = SettingsViewModel.shared.isUsdtEnabled && context.destination(.usdt) != nil
            if !paykitUsesUsdt, !canSelectUsdt, context.incomingPaymentRequest != nil {
                let minimumAmount = selectedWalletToPayFrom == .lightning ? max(1, lnurlPayData?.minSendableSat ?? 1) : UInt64(Env.dustLimit)
                guard let destination = paykitDestination, let price = destination.price, price.atomic >= minimumAmount else { return }
                paykitPaymentTerms = destination
                paykitReviewedAmount = price
            }
            return
        }

        let rawUri: String
        if scope == .onchainPayments, let context = claimedContactPaymentContext, !context.destinations.isEmpty {
            guard let destination = context.destination(.onchain) else { throw ScanHandlingError.unsupportedRequest }
            rawUri = destination.value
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
            await handlePubkyAuthApproval(sourceURI)
            return
        }

        let data: BitkitCore.Scanner
        if let prevalidatedPaymentRequest {
            data = prevalidatedPaymentRequest
        } else {
            guard !Self.isRefusedBeforeDecoding(uri, scope: scope) else { throw BitkitCore.DecodingError.InvalidAddress }
            data = try await claimedContactPaymentContext == nil ? scanPaymentOperations.decodeInvoice(uri) : decodeListed(uri)
            try ensureScannedDataHandlingOwnership(
                handlingId,
                claimedContactPaymentContext: claimedContactPaymentContext,
                isCurrentScan: isCurrentScanGeneration
            )
        }
        var paymentState = scanPaymentOperations.state()
        contactPaymentAwaitsNode = claimedContactPaymentContext != nil && scope != .onchainPayments && !paymentState.isNodeRunning
            && !sparkAlonePaysContact(data)

        if scope == .onchainPayments, !ShopPaymentRequest.isOnchainPayment(data) {
            throw Self.hardwareSendLightningError(for: data) ?? .unsupportedRequest
        }

        switch data {
        // BIP21 (Unified) invoice handling
        case let .onChain(invoice):
            let requestedAmount = contactPaymentContext?.requestedSats(.onchain, value: invoice.address)
            // Check network first - treat wrong network as decoding error
            let addressValidation = try? validateBitcoinAddress(address: invoice.address)
            let addressNetwork: LDKNode.Network? = addressValidation.map { NetworkValidationHelper.convertNetworkType($0.network) }
            if NetworkValidationHelper.isNetworkMismatch(addressNetwork: addressNetwork, currentNetwork: Env.network) {
                toast(
                    type: .error,
                    title: t("other__scan_err_decoding"),
                    description: t("other__scan__error__generic"),
                    accessibilityIdentifier: "InvalidAddressToast"
                )
                return
            }

            // Paykit tells a contact's payments apart itself.
            if scope == .onchainPayments, contactPaymentContext == nil {
                let codeInvoice = await bolt11Invoice(of: invoice)
                var earlier: EarlierLightningPayment?
                if let codeInvoice {
                    earlier = await askForEarlierPayment(of: codeInvoice)
                }
                // Also for a code without an invoice, as another one can have been read since
                try ensureScannedDataHandlingOwnership(
                    handlingId,
                    claimedContactPaymentContext: claimedContactPaymentContext,
                    isCurrentScan: isCurrentScanGeneration
                )
                guard !refusesHardwareCode(after: earlier, in: sendPresentationID) else {
                    scanRefusal = .other
                    return
                }
                hardwareCodeInvoice = codeInvoice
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

                    var isExpired = lightningInvoice.isExpired
                    // Before Spending pays it or another source is offered. Paykit tells a contact's payments apart itself.
                    if lnNetworkMatch, contactPaymentContext == nil {
                        let wasSent = await askWhetherSent(lightningInvoice)
                        try ensureScannedDataHandlingOwnership(
                            handlingId,
                            claimedContactPaymentContext: claimedContactPaymentContext,
                            isCurrentScan: isCurrentScanGeneration
                        )
                        if wasSent != false {
                            handleScannedLightningInvoice(lightningInvoice, bolt11: lnInvoice, onchainInvoice: wasSent == nil ? invoice : nil)
                            wasSentBefore = wasSent
                            return
                        }
                        // The node can have started meanwhile, and the invoice expired
                        paymentState = scanPaymentOperations.state()
                        isExpired = lightningInvoice.hasExpiredByNow
                    }

                    if lnNetworkMatch, !isExpired,
                       contactPaymentContext?.acceptsLightningInvoiceAmount(satoshis: lightningInvoice.amountSatoshis) != false
                    {
                        let nodeIsRunning = paymentState.isNodeRunning
                        let lightningAmount = contactPaymentContext?.requestedSats(.bolt11) ?? lightningInvoice.amountSatoshis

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
                            if Self.awaitsChannel(paymentState, amountSats: lightningAmount) {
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
                            guard validateOnchainBalance(
                                invoiceAmount: requestedAmount ?? invoice.amountSatoshis,
                                onchainBalance: onchainBalance,
                                hasSyncedSavings: hasSyncedSavings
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
            if let context = contactPaymentContext, scope != .onchainPayments, let route = PubkySwapsRouteService.route(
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

            // If node is running, validate balance immediately
            if paymentState.isNodeRunning {
                let onchainBalance = max(
                    paymentState.spendableOnchainBalanceSats,
                    alternativeOnchainBalanceSats
                )
                guard validateOnchainBalance(
                    invoiceAmount: requestedAmount ?? invoice.amountSatoshis,
                    onchainBalance: onchainBalance,
                    hasSyncedSavings: hasSyncedSavings
                ) else {
                    return
                }
            }

            handleScannedOnchainInvoice(invoice)
        case let .lightning(invoice):
            let requestedAmount = contactPaymentContext?.requestedSats(.bolt11)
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

            guard contactPaymentContext?.acceptsLightningInvoiceAmount(satoshis: invoice.amountSatoshis) != false else {
                throw PaykitAmountError.invalidAmount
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

                // If channels are usable or Spark can pay, validate capacity immediately. A channel that still connects and
                // could pay is waited for by the send sheet, whatever Spark holds.
                if paymentState.hasUsableChannels || paymentState.hasChannelFreeRail {
                    guard scanPaymentOperations.canSendLightning(paymentAmount) ||
                        Self.awaitsChannel(paymentState, amountSats: paymentAmount)
                    else {
                        showInsufficientSpendingToast(invoiceAmount: paymentAmount, spendingBalance: paymentState.totalLightningBalanceSats)
                        return
                    }
                }
            }

            // Without channels only Spark pays, so its refusal does not wait for the node
            let paymentAmount = requestedAmount ?? invoice.amountSatoshis
            // A request held for the node is left to Send, which knows when Spark's balance is old
            let isHeldRequest = contactPaymentAwaitsNode && claimedContactPaymentContext?.incomingPaymentRequest != nil
            if !paymentState.isNodeRunning, !isHeldRequest, Self.onlySparkCanPayAndCannot(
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
            // A payment that is held for the node is read again then.
            if !contactPaymentAwaitsNode {
                let amountSats = contactPaymentContext?.requestedSats(.lnurl) ?? max(1, lnurlPayData.minSendableSat)
                try await waitToPay(amountSats: amountSats) {
                    try ensureScannedDataHandlingOwnership(
                        handlingId,
                        claimedContactPaymentContext: claimedContactPaymentContext,
                        isCurrentScan: isCurrentScanGeneration
                    )
                }
            }
            handleLnurlPayInvoice(lnurlPayData)
        case let .lnurlWithdraw(data: lnurlWithdrawData):
            Logger.debug("LNURL: \(lnurlWithdrawData)")
            if (lnurlWithdrawData.minWithdrawable ?? 0) <= lnurlWithdrawData.maxWithdrawable {
                try await waitToReceive(amountMsats: lnurlWithdrawData.leastMsats) {
                    try ensureScannedDataHandlingOwnership(
                        handlingId,
                        claimedContactPaymentContext: claimedContactPaymentContext,
                        isCurrentScan: isCurrentScanGeneration
                    )
                }
            }
            handleLnurlWithdraw(lnurlWithdrawData)
        case let .lnurlChannel(data: lnurlChannelData):
            Logger.debug("LNURL: \(lnurlChannelData)")
            handleLnurlChannel(lnurlChannelData)
        case let .lnurlAuth(data: lnurlAuthData):
            Logger.debug("LNURL: \(lnurlAuthData)")
            handleLnurlAuth(lnurlAuthData, lnurl: uri)
        case let .nodeId(url, _):
            guard lightningService.status?.isRunning == true else {
                toast(type: .error, title: "Lightning not running", description: "Please try again later.")
                return
            }

            handleNodeUri(url)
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
        scanRefusal = .other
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

    /// A wallet without channels pays Lightning only through Spark, which runs without the node. When Spark is ready and
    /// cannot pay, waiting for the node changes nothing, so the decision is made before it starts.
    nonisolated static func onlySparkCanPayAndCannot(_ state: ScanPaymentState, canSendLightning: Bool) -> Bool {
        !state.isNodeRunning && state.hasChannelFreeRail && !state.hasKnownChannels && !canSendLightning
    }

    /// The wallet's channels still connect after a start and one may pay `amountSats` once it is usable. The send waits for
    /// that, and moves to Savings when it doesn't come.
    nonisolated static func awaitsChannel(_ state: ScanPaymentState, amountSats: UInt64) -> Bool {
        guard state.isNodeRunning else { return state.hasKnownChannels }
        return state.hasChannels && !state.hasUsableChannels && state.channelOutboundSats > amountSats
    }

    /// Savings can finish syncing while the channel for an LNURL request is still connecting.
    func requestAwaitsChannel(amountSats: UInt64, ignoreChannelWait: Bool, state: ScanPaymentState? = nil) -> Bool {
        guard !ignoreChannelWait, let request = contactPaymentContext?.incomingPaymentRequest, request.period == nil else { return false }
        return Self.awaitsChannel(state ?? scanPaymentOperations.state(), amountSats: amountSats)
    }

    private func askWhetherSent(_ invoice: LightningInvoice) async -> Bool? {
        let paymentHash = invoice.paymentHash.hex
        if scanPaymentOperations.hasOpenQuickPay(paymentHash) {
            return true
        }
        let wasSent = scanPaymentOperations.wasSent
        let answer = await withDeadline(scanPaymentOperations.wasSentLimit) { await wasSent(invoice.bolt11, paymentHash) } ?? nil
        // A look that is cut off gives no answer, also where the payment was reported meanwhile
        guard answer != true, scanPaymentOperations.wasReportedPaid(paymentHash) else { return answer }
        return true
    }

    /// The invoice of a code for this network, where its Lightning part is one. An LNURL there is not looked up.
    private func bolt11Invoice(of code: OnChainInvoice) async -> LightningInvoice? {
        guard let bolt11 = code.params?["lightning"].map(ScannedPaymentRequest.decoderDispatchInput),
              ScannedPaymentRequest.isBolt11Invoice(bolt11),
              case let .lightning(invoice) = try? await scanPaymentOperations.decodeInvoice(bolt11),
              !NetworkValidationHelper.isNetworkMismatch(
                  addressNetwork: NetworkValidationHelper.convertNetworkType(invoice.networkType), currentNetwork: Env.network
              )
        else { return nil }
        return invoice
    }

    /// As `askWhetherSent(_:)`, and whether it went through. One the app keeps is pending: where that can't be told, and also
    /// where it was unsent, as the look drops the ones that failed and any other began since.
    private func askForEarlierPayment(of invoice: LightningInvoice) async -> EarlierLightningPayment? {
        let paymentHash = invoice.paymentHash.hex
        if scanPaymentOperations.hasOpenQuickPay(paymentHash) {
            return .pending
        }
        let earlierPayment = scanPaymentOperations.earlierPayment
        let answer = await withDeadline(scanPaymentOperations.wasSentLimit) { await earlierPayment(invoice.bolt11, paymentHash) } ?? nil
        guard answer == nil || answer == .unsent else { return answer }
        if scanPaymentOperations.wasReportedPaid(paymentHash) {
            return .paid
        }
        return scanPaymentOperations.keepsSend(paymentHash) ? .pending : answer
    }

    /// Whether a hardware wallet doesn't pay a code, which its Send then says. Where it can't be told, it does.
    private func refusesHardwareCode(after earlier: EarlierLightningPayment?, in presentationID: UUID?) -> Bool {
        guard let earlier, earlier != .unsent else { return false }
        hardwareCodeRefusal = HardwareCodeRefusal(presentationID: presentationID, earlier: earlier)
        return true
    }

    /// Asks about the invoice of a code again before the device signs. Ends the signing where the code isn't paid, or its Send was
    /// closed meanwhile.
    func checkHardwareCode(_ invoice: LightningInvoice?, in presentationID: UUID?, isShown: () -> Bool) async throws {
        guard let invoice else { return }
        let earlier = await askForEarlierPayment(of: invoice)
        try Task.checkCancellation()
        guard isShown(), !refusesHardwareCode(after: earlier, in: presentationID) else { throw CancellationError() }
    }

    func endHardwareCodeRefusal(in presentationID: UUID?) {
        guard hardwareCodeRefusal?.presentationID == presentationID else { return }
        hardwareCodeRefusal = nil
    }

    /// The invoice of a code that Savings or a hardware wallet could pay too, while Spending does.
    var unifiedInvoiceOnLightning: LightningInvoice? {
        guard contactPaymentContext == nil, scannedOnchainInvoice != nil, selectedWalletToPayFrom == .lightning else { return nil }
        return scannedLightningInvoice
    }

    /// What Savings or a hardware wallet pays: the address of a code can ask for another amount than its invoice.
    func onchainAmountSats(_ reviewedSats: UInt64?) -> UInt64? {
        codeAddressSats ?? reviewedSats
    }

    /// What the address of a code asks for, while Spending pays it.
    private var codeAddressSats: UInt64? {
        guard unifiedInvoiceOnLightning != nil, let amountSats = scannedOnchainInvoice?.amountSatoshis, amountSats > 0 else { return nil }
        return amountSats
    }

    /// What Spending pays: the invoice of a code has its own amount, or gets what was entered for it. An amount entered since,
    /// in place of the address's, stays.
    func spendingAmountSats(_ reviewedSats: UInt64?) -> UInt64? {
        guard contactPaymentContext == nil, let onchainInvoice = scannedOnchainInvoice, let invoice = scannedLightningInvoice else {
            return reviewedSats
        }
        if invoice.amountSatoshis > 0 {
            return invoice.amountSatoshis
        }
        guard selectedWalletToPayFrom == .onchain, reviewedSats == onchainInvoice.amountSatoshis else { return reviewedSats }
        return enteredSpendingSats ?? reviewedSats
    }

    /// Whether Savings and Spending both hold what each of them would pay.
    func canSwitchWallet(_ wallet: WalletViewModel) -> Bool {
        guard let onchainInvoice = scannedOnchainInvoice, scannedLightningInvoice != nil else { return false }
        let reviewedSats = wallet.sendAmountSats ?? onchainInvoice.amountSatoshis
        guard let onchainSats = onchainAmountSats(reviewedSats), let spendingSats = spendingAmountSats(reviewedSats) else { return false }
        return onchainSats >= UInt64(Env.dustLimit)
            && onchainSats <= UInt64(clamping: wallet.spendableOnchainBalanceSats)
            && spendingSats <= UInt64(clamping: wallet.maxSendLightningSats)
    }

    /// Moves the payment to Savings or a hardware wallet, for the amount they pay and at a speed they have, whose rate the caller
    /// loads where it is missing then. A code loses an invoice that has expired then, as nothing can pay that anymore.
    func payOnchain(from wallet: WalletViewModel) {
        let hasExpiredInvoice = unifiedInvoiceOnLightning?.hasExpiredByNow == true
        if unifiedInvoiceOnLightning != nil {
            enteredSpendingSats = wallet.sendAmountSats
        }
        switchAmount(to: onchainAmountSats(wallet.sendAmountSats), in: wallet)
        if let codeAddressSats {
            // The wallet can hold it already while Amount shows another one, typed since its last Continue
            switchedAmountSats = codeAddressSats
        }
        wallet.leaveInstantSpeed(for: SettingsViewModel.shared.defaultTransactionSpeed)
        selectedWalletToPayFrom = .onchain
        if hasExpiredInvoice {
            scannedLightningInvoice = nil
        }
    }

    /// Moves the payment to Spending, for the amount it pays.
    func payFromSpending(_ wallet: WalletViewModel) {
        switchAmount(to: spendingAmountSats(wallet.sendAmountSats), in: wallet)
        selectedWalletToPayFrom = .lightning
    }

    private func switchAmount(to amountSats: UInt64?, in wallet: WalletViewModel) {
        guard let amountSats, amountSats != wallet.sendAmountSats else { return }
        wallet.restoreScannedSendAmount(amountSats)
        switchedAmountSats = amountSats
    }

    /// The amount Amount has to show for the source picked last, there or on Confirm. Nil once it was taken, so that an amount
    /// typed since stays.
    func takeSwitchedAmount() -> UInt64? {
        defer { switchedAmountSats = nil }
        return switchedAmountSats
    }

    /// Asked before a code moves to Savings or a hardware wallet. It doesn't where its invoice was sent before, and they are no
    /// longer offered then, nor where that can't be told. Also true once another payment or source took over meanwhile, or it
    /// is no longer asked, such as after a swipe. The answer then changes nothing.
    func staysOnLightning(ifStillAsked isStillAsked: () -> Bool = { true }) async -> Bool {
        guard let invoice = unifiedInvoiceOnLightning else { return false }
        let generation = sendStateGeneration
        let wasSent = await askWhetherSent(invoice)
        guard isStillAsked(), sendStateGeneration == generation, unifiedInvoiceOnLightning != nil else { return true }
        wasSentBefore = wasSent
        if wasSent == true {
            scannedOnchainInvoice = nil
        }
        return wasSent != false
    }

    /// Runs `leave`, which moves the payment to Savings or a hardware wallet, unless it stays on Lightning, or another tap or
    /// a swipe came meanwhile.
    func leaveLightning(_ leave: @escaping () -> Void) {
        guard unifiedInvoiceOnLightning != nil else { return leave() }
        let tap = UUID()
        leavingLightning = tap
        Task {
            if await !staysOnLightning(ifStillAsked: { leavingLightning == tap }), leavingLightning == tap {
                leave()
            }
        }
    }

    /// Called as a payment is swiped, which goes before a tap that still waits.
    func stopLeavingLightning() {
        leavingLightning = nil
    }

    private func handleScannedOnchainInvoice(_ invoice: OnChainInvoice) {
        selectedWalletToPayFrom = .onchain
        scannedOnchainInvoice = invoice
        scannedLightningInvoice = nil
    }

    func handleLnurlPayInvoice(_ data: LnurlPayData) {
        let requestedAmount = contactPaymentContext?.requestedSats(.lnurl)
        if let requestedAmount, !validateLnurlAmount(data, amountSats: requestedAmount) {
            scanRefusal = .other
            // The node wouldn't change that.
            contactPaymentAwaitsNode = false
            return
        }

        if contactPaymentAwaitsNode {
            selectedWalletToPayFrom = .lightning
            lnurlPayData = data
            return
        }
        let paymentState = scanPaymentOperations.state()
        let lightningBalance = paymentState.totalLightningBalanceSats
        // Send waits for a reconnecting channel just as it does for a BOLT11 request.
        if let requestedAmount, !scanPaymentOperations.canSendLightning(requestedAmount),
           !requestAwaitsChannel(amountSats: requestedAmount, ignoreChannelWait: false, state: paymentState)
        {
            showInsufficientSpendingToast(invoiceAmount: requestedAmount, spendingBalance: lightningBalance)
            return
        }
        let room = lnurlPayRoom(data)
        guard room != .never else {
            showLnurlPayNoCapacity()
            return
        }

        lnurlPayAwaitsChannels = room == .soon && Self.sendAwaitsChannels(paymentState)
        selectedWalletToPayFrom = .lightning
        lnurlPayData = data
    }

    /// Whether Lightning can pay or receive an amount.
    enum LightningRoom {
        case now
        /// What could still starts or reconnects.
        case soon
        case never
    }

    /// Whether the least `data` takes can be paid. One payment goes over one rail, so the channels and Spark don't add up.
    func lnurlPayRoom(_ data: LnurlPayData) -> LightningRoom {
        let leastSats = max(1, data.minSendableSat)
        if scanPaymentOperations.canSendLightning(leastSats) {
            return .now
        }
        let state = scanPaymentOperations.state()
        let mayPay = state.isNodeRunning
            ? state.channelOutboundSats >= leastSats
            : !Self.onlySparkCanPayAndCannot(state, canSendLightning: false)
        return mayPay || scanPaymentOperations.isSparkConnecting() ? .soon : .never
    }

    /// Whether Send shows that it waits for the node or for a first channel to connect.
    var sendAwaitsChannels: Bool {
        Self.sendAwaitsChannels(scanPaymentOperations.state())
    }

    private static func sendAwaitsChannels(_ state: ScanPaymentState) -> Bool {
        !state.isNodeRunning || state.hasChannels && !state.hasUsableChannels
    }

    func showLnurlPayNoCapacity() {
        toast(
            type: .warning,
            title: t("other__lnurl_pay_error"),
            description: t("other__lnurl_pay_error_no_capacity"),
            accessibilityIdentifier: "LnurlPayNoCapacityToast"
        )
    }

    /// Whether the channel-free rail takes an LNURL withdrawal without the node: it receives any whole-sat amount of at
    /// least a sat, so a withdrawal under a sat, or a fixed amount with a part of a sat, waits for the node's channels.
    static func isWithdrawReceivedOnRail(_ data: LnurlWithdrawData, isRailReady: Bool) -> Bool {
        isRailReady && data.maxWithdrawable >= Env.msatsPerSat
            && (!data.isFixedAmount || data.maxWithdrawable % Env.msatsPerSat == 0)
    }

    /// Waits while `room` says that what could pay or receive still starts or reconnects, as long as `waitForNodeOrSpark` does.
    private func waitWhileStarting(room: () async -> LightningRoom, ensureCurrent: () throws -> Void) async throws {
        let startTime = Date()
        while true {
            let current = await room()
            try ensureCurrent()
            guard current == .soon, Date().timeIntervalSince(startTime) < scanPaymentOperations.startingLimit else { return }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    /// Reads the channels again: a payment changes the inbound with no channel event, and a peer that reconnects has none either.
    private func readChannels() async {
        guard lightningService.status?.isRunning == true else { return }
        await lightningService.refreshCache()
    }

    /// Waits while Spark connects, or a larger channel reconnects beside a connected one that can't pay. For the node and its
    /// first channel Send waits itself.
    private func waitToPay(amountSats: UInt64, ensureCurrent: () throws -> Void) async throws {
        try await waitWhileStarting(
            room: {
                if scanPaymentOperations.canSendLightning(amountSats) {
                    return .now
                }
                await readChannels()
                if scanPaymentOperations.canSendLightning(amountSats) {
                    return .now
                }
                let state = scanPaymentOperations.state()
                let isReconnecting = !Self.sendAwaitsChannels(state) && state.channelOutboundSats > amountSats
                return scanPaymentOperations.isSparkConnecting() || isReconnecting ? .soon : .never
            },
            ensureCurrent: ensureCurrent
        )
    }

    private func waitToReceive(amountMsats: UInt64, ensureCurrent: () throws -> Void) async throws {
        try await waitWhileStarting(
            room: {
                if !sparkReceives(amountMsats: amountMsats) {
                    await readChannels()
                }
                return withdrawalRoom(amountMsats: amountMsats)
            },
            ensureCurrent: ensureCurrent
        )
    }

    /// Whether a withdrawal can arrive, once what could receive it started or reconnected.
    func hasRoomForWithdrawal(amountMsats: UInt64) async throws -> Bool {
        try await waitToReceive(amountMsats: amountMsats) {}
        return withdrawalRoom(amountMsats: amountMsats) == .now
    }

    /// Whether a withdrawal can arrive over Spark or over the channels. Nothing arrives through a channel before its peer is back.
    func withdrawalRoom(amountMsats: UInt64) -> LightningRoom {
        if sparkReceives(amountMsats: amountMsats) || (lightningService.readyInboundMsats(isConnected: true) ?? 0) >= amountMsats {
            return .now
        }
        let mayReceive = amountMsats % Env.msatsPerSat == 0 && scanPaymentOperations.isSparkConnecting()
            || scanPaymentOperations.isNodeStarting() || (lightningService.readyInboundMsats() ?? 0) >= amountMsats
        return mayReceive ? .soon : .never
    }

    /// Spark receives whole sats, without inbound liquidity.
    private func sparkReceives(amountMsats: UInt64) -> Bool {
        amountMsats % Env.msatsPerSat == 0 && lightningService.channelFreeRail?.isReady == true
    }

    func showLnurlWithdrawNoCapacity() {
        toast(
            type: .warning,
            title: t("other__lnurl_withdr_error"),
            description: t("other__lnurl_withdr_error_no_capacity")
        )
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

        // Confirm waits once more for a channel or Spark that took longer than the wait before this.
        guard withdrawalRoom(amountMsats: data.leastMsats) != .never else {
            showLnurlWithdrawNoCapacity()
            return
        }

        lnurlWithdrawData = data
    }

    private func handleLnurlChannel(_ data: LnurlChannelData) {
        // Check if lightning service is running
        guard lightningService.status?.isRunning == true else {
            toast(type: .error, title: "Lightning not running", description: "Please try again later.")
            return
        }

        sheetViewModel.hideSheet()
        navigationViewModel.navigate(.lnurlChannel(channelData: data))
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
            guard request.shop == nil || PaykitFeatureFlags.isUIEnabled else { throw PubkyAuthRequestError.unsupportedAppRequest }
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
        // One that was refused can still be stored, where the app closed before it was deleted.
        guard hasSession, !PaykitSessionRefusal.isNotedForOwnPubky() else {
            sheetViewModel.hideSheetIfActive(.scanner, reason: "Pubky identity is missing")
            toast(type: .warning, title: t("pubky_auth__no_identity"), description: t("pubky_auth__no_identity_desc"))
            return
        }
        // A shop is approved with the key the Paykit wallet opens with.
        let secretKeyHex = request.shop == nil ? PubkyProfileManager.activeSecretKeyHex() : PaykitWalletService.heldSecretKeyHex()
        let signerPublicKey = secretKeyHex.flatMap { try? PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: $0) }
            ?? AdoptedPubkyReference.current?.pubky
        presentPubkyAuthApproval(
            request, signerPublicKey: signerPublicKey, hasSecretKey: secretKeyHex != nil, approvedByRing: PaykitRingShopApproval.shared.approvedLink
        )
    }

    /// Opens the approval sheet for a sign-in, unless it names a pubky other than this wallet's or the key is out of reach.
    func presentPubkyAuthApproval(
        _ request: PubkyAuthRequest, signerPublicKey: String?, hasSecretKey: Bool,
        approvedByRing: String? = nil
    ) {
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
        // A sheet that is open for a link Ring approved goes on by itself.
        guard request.rawUrl != approvedByRing || sheetViewModel.pubkyAuthApprovalSheetItem?.request.rawUrl != approvedByRing else { return }
        guard hasSecretKey else {
            sheetViewModel.hideSheetIfActive(.scanner, reason: "Pubky identity requires Ring")
            toast(type: .warning, title: t("pubky_auth__use_ring"), description: t("pubky_auth__use_ring_desc"))
            return
        }

        showScannedRouteSheet(.pubkyAuthApproval, data: PubkyAuthApprovalConfig(request: request))
    }

    /// Tells that a shop's approval went through when its sheet can't show it anymore, because the user closed it or the app
    /// locked: after a lock the sheet would open again at its start.
    func tellShopApproved(presentationID: UUID, isLockedSince: Bool) {
        guard sheetViewModel.pubkyAuthApprovalSheetItem?.presentationID != presentationID || isLockedSince else { return }
        sheetViewModel.hideSheetIfActive(presentationID: presentationID, reason: "Shop approved")
        toastResumedShopApproval(.completed)
    }

    /// Tells of an approval that Bitkit finished by itself. The shop's open sheet shows or tells the success itself.
    func tellResumedShopApproval(_ approval: ResumedAppApproval) {
        if approval.outcome == .completed, sheetViewModel.pubkyAuthApprovalSheetItem?.request.shop?.appId == approval.appId {
            return
        }
        toastResumedShopApproval(approval.outcome)
    }

    /// Closes the sheet of a shop's approval that takes long when the app locked meanwhile, for the same reason. How it ends is
    /// told then.
    func shopApprovalGoesOn(presentationID: UUID, isLockedSince: Bool) {
        guard isLockedSince else { return }
        sheetViewModel.hideSheetIfActive(presentationID: presentationID, reason: "Shop approval goes on")
    }

    /// Goes on with a shop's link Pubky Ring had. One that isn't finished needs its sheet, which asks Ring for the shop or
    /// shares what the user chose.
    /// - Parameter approvedByRing: The link that still has Ring's approval. Behind a lock its approval can have ended by now.
    func continueShopApproval(link: String, after ending: PaykitRingShopApproval.Ending, approvedByRing: String?) {
        let openSheet = sheetViewModel.pubkyAuthApprovalSheetItem.flatMap { $0.request.rawUrl == link ? $0 : nil }
        switch ending {
        case .approved, .unconfirmed, .signedIn:
            // An open sheet goes on by itself, also one that shows again after a lock.
            guard openSheet == nil, approvedByRing == link, let url = URL(string: link) else { return }
            retainDeepLink(url)
        case .cancelled:
            return
        case .refused, .labelTaken, .failed, .timedOut, .unusable:
            toastShopApprovalFailure(ending)
            if let openSheet, pubkyAuthEndsShopLink(ending) {
                sheetViewModel.hideSheetIfActive(presentationID: openSheet.presentationID, reason: "Shop link is used up")
            }
        }
    }

    private func handleNodeUri(_ url: String) {
        sheetViewModel.hideSheet()
        navigationViewModel.navigate(.fundManual(nodeUri: url))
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

    func resetSendState(preservingContactPaymentContext: Bool = false, ownerID: UUID? = nil) {
        sendStateOwnerID = ownerID
        sendStateGeneration = UUID()
        contactPaymentAwaitsNode = false
        paykitUsesUsdt = false
        paykitSwapRoute = nil
        paykitRoute = nil
        paykitReviewedAmount = nil
        paykitPaymentTerms = nil
        scannedLightningInvoice = nil
        scannedOnchainInvoice = nil
        wasSentBefore = false
        hardwareCodeInvoice = nil
        endHardwareCodeRefusal(in: ownerID)
        enteredSpendingSats = nil
        switchedAmountSats = nil
        selectedWalletToPayFrom = .onchain // Reset to default
        lnurlPayData = nil
        lnurlPayAwaitsChannels = false
        contactLnurlPayload = nil
        lnurlWithdrawData = nil
        if !preservingContactPaymentContext {
            contactPaymentPreparation = nil
            contactPaymentContext = nil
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

    /// Savings stored from the last run can predate a deposit, so until the node's first on-chain sync manual entry does
    /// not refuse an address on it: Continue checks Savings after that sync. A hardware send reads its own balance.
    nonisolated static func manualEntrySavingsSats(
        storedSats: Int,
        hardwareSats: Int,
        hasSyncedSavings: Bool,
        isHardwareSend: Bool
    ) -> Int {
        guard hasSyncedSavings || isHardwareSend else { return Int.max }
        return max(storedSats, hardwareSats)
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

    /// A Pubky key or contact link typed into Send, which routes to contacts while Paykit's UI is on; nil for other input.
    static func pubkyManualEntryResult(_ input: String, isPaykitUIEnabled: Bool = PaykitFeatureFlags.isUIEnabled) -> ManualEntryValidationResult? {
        let isPubky = PubkyPublicKeyFormat.normalized(input) != nil || URL(string: input).flatMap(PubkyContactLink.publicKey(from:)) != nil
        guard isPubky else { return nil }
        return isPaykitUIEnabled ? .valid : .invalid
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

        // A hardware wallet Send takes on-chain payments only, so a Pubky key fails as other input does.
        if scope != .onchainPayments, let result = Self.pubkyManualEntryResult(normalized) {
            guard currentSequence == manualEntryValidationSequence else { return }
            manualEntryValidationResult = result
            isManualEntryInputValid = result == .valid
            if result != .valid {
                showValidationErrorToast(for: result)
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
            let addressNetwork: LDKNode.Network? = addressValidation.map { NetworkValidationHelper.convertNetworkType($0.network) }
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
                // On-chain: check savings balance
                if invoice.amountSatoshis > 0 && savingsBalanceSats < Int(invoice.amountSatoshis) {
                    result = .insufficientSavings
                } else if invoice.amountSatoshis == 0 && savingsBalanceSats == 0 {
                    // Zero-amount invoice: user must have some balance to proceed
                    result = .insufficientSavings
                }
            }

        case .lnurlPay, .lnurlWithdraw, .lnurlChannel, .lnurlAuth, .nodeId:
            // These types are valid if decoded successfully
            result = .valid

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

    @discardableResult
    func presentReceivedSheetForOnchainTransaction(txid: String, amountSats: Int64) -> Task<Void, Never>? {
        guard amountSats > 0 else { return nil }

        // Reserve the txid synchronously on the MainActor (no await between check and insert) so the
        // received and confirmed events for the same tx can't both pass the seen-check and present the
        // sheet twice. The persisted seenAt still handles cross-launch dedup; this closes the in-session
        // concurrency race.
        guard receivedSheetInFlightTxids.insert(txid).inserted else { return nil }

        let sats = UInt64(amountSats)
        let isCurrent: () -> Bool = { [weak self] in self?.receivedSheetInFlightTxids.contains(txid) == true }

        return Task {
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
            guard shouldShow, isCurrent() else { return }

            await CoreService.shared.activity.markOnchainActivityAsSeen(txid: txid)

            guard isCurrent() else { return }
            sheetViewModel.showSheet(
                .receivedTx, data: ReceivedTxSheetDetails(type: .onchain, sats: sats), isCurrent: isCurrent
            )
        }
    }

    /// Invalidates captured retries and drains queued activity writes before databases/defaults are wiped.
    func cancelMigrationSyncForWipe() async {
        isResettingMigration = true
        migrations.invalidatePendingRetries()
        postMigrationSyncTask?.cancel()
        await postMigrationSyncTask?.value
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

    /// Tells how a payment that QuickPay looked up ended, which can be as paid after a failure was told.
    func handlePaymentEnd(
        _ outcome: QuickPayCompletionOutcome,
        paymentId: String?,
        paymentHash: String?,
        reason: PaymentFailureReason?
    ) {
        let hash = paymentHash ?? outcome.invoicePaymentHash ?? paymentId
        if outcome.isPaid, let hash {
            handlePaymentSuccess(outcome, paymentHash: hash, feePaidMsat: outcome.feePaidMsat)
            return
        }
        let isToasted = hash.map {
            resolvePendingPayment(SendSheetPendingResolution(paymentHash: $0, success: false, failureReason: reason))
        } ?? false
        let isHandledByQuickPay = hash.map { isQuickPayHandling(paymentHash: $0) } ?? false
        if isToasted || outcome.wasQuickPay, !isHandledByQuickPay {
            toastPaymentEnd(isPaid: false)
        }
    }

    private func handlePaymentSuccess(_ outcome: QuickPayCompletionOutcome, paymentHash: String, feePaidMsat: UInt64?) {
        let hash = outcome.invoicePaymentHash ?? paymentHash
        let isToasted = resolvePendingPayment(SendSheetPendingResolution(
            paymentHash: hash,
            success: true,
            feePaidSats: outcome.shownFeeSats(feePaidMsat: feePaidMsat)
        ))
        if isToasted || outcome.wasQuickPay, !isQuickPayHandling(paymentHash: hash) {
            toastPaymentEnd(isPaid: true)
        }
    }

    func handleLdkNodeEvent(_ event: Event) {
        switch event {
        case let .paymentReceived(paymentId, _, amountMsat, _):
            Task {
                if let paymentId {
                    if await CoreService.shared.activity.isActivitySeen(id: paymentId) {
                        return
                    }
                    await CoreService.shared.activity.markActivityAsSeen(id: paymentId)
                }

                await MainActor.run {
                    let sats = LightningAmountConversion.satsCeil(fromMsats: amountMsat)
                    sheetViewModel.showSheet(
                        .receivedTx,
                        data: ReceivedTxSheetDetails(type: .lightning, sats: sats)
                    )
                }
            }
        case .channelPending(channelId: _, userChannelId: _, formerTemporaryChannelId: _, counterpartyNodeId: _, fundingTxo: _):
            // Only relevant for channels to external nodes
            break
        case .channelReady(channelId: _, userChannelId: _, counterpartyNodeId: _, fundingTxo: _):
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
        case .channelClosed(channelId: _, userChannelId: _, counterpartyNodeId: _, reason: _):
            break
        case let .paymentSuccessful(paymentId, paymentHash, _, feePaidMsat):
            let outcome = QuickPayPaymentCoordinator.shared.complete(
                paymentId: paymentId,
                paymentHash: paymentHash,
                success: true,
                feePaidMsat: feePaidMsat
            )
            handlePaymentSuccess(outcome, paymentHash: paymentHash, feePaidMsat: feePaidMsat)
        case let .paymentFailed(paymentId, paymentHash, reason):
            quickPayFailureCheck = QuickPayPaymentCoordinator.shared
                .completeFailure(paymentId: paymentId, paymentHash: paymentHash) { [weak self] outcome in
                    self?.handlePaymentEnd(outcome, paymentId: paymentId, paymentHash: paymentHash, reason: reason)
                }
        case .paymentClaimable:
            break
        case .paymentForwarded:
            break
        case .probeSuccessful(paymentId: _, paymentHash: _, routeFeeMsat: _):
            break
        case .probeFailed(paymentId: _, paymentHash: _, shortChannelId: _, routeFeeMsat: _):
            break

        // MARK: New Onchain Transaction Events

        case let .onchainTransactionReceived(txid, details):
            // Show notification for incoming transactions seen in the mempool, once any restore hold lifts
            if !holdReceiveDuringRestore(txid: txid, amountSats: details.amountSats) {
                presentReceivedSheetForOnchainTransaction(txid: txid, amountSats: details.amountSats)
            }
        case let .onchainTransactionConfirmed(txid, _, blockHeight, confirmationTime, details):
            Logger.info("Transaction confirmed: \(txid) at block \(blockHeight)")
            // Also notify when a tx goes straight to confirmed without a prior received event
            if holdReceiveDuringRestore(
                txid: txid,
                amountSats: details.amountSats,
                blockHeight: blockHeight,
                confirmationTime: confirmationTime
            ) {
                break
            }
            if Self.shouldPresentConfirmedOnlyReceive(confirmationTime: confirmationTime, blockHeight: blockHeight) {
                presentReceivedSheetForOnchainTransaction(txid: txid, amountSats: details.amountSats)
            } else {
                Logger.debug("Skipping received sheet for confirmed-only tx \(txid) confirmed at \(confirmationTime), height \(blockHeight)")
            }
        case let .onchainTransactionReplaced(txid, conflicts):
            Logger.info("Transaction replaced: \(txid) by \(conflicts.count) conflict(s)")
            replacedTxids.insert(txid)
            Task {
                if await CoreService.shared.activity.isReceivedTransaction(txid: txid) {
                    await MainActor.run {
                        toast(
                            type: .info,
                            title: t("wallet__toast_received_transaction_replaced_title"),
                            description: t("wallet__toast_received_transaction_replaced_description"),
                            accessibilityIdentifier: "ReceivedTransactionReplacedToast"
                        )
                    }
                } else {
                    await MainActor.run {
                        toast(
                            type: .info,
                            title: t("wallet__toast_transaction_replaced_title"),
                            description: t("wallet__toast_transaction_replaced_description"),
                            accessibilityIdentifier: "TransactionReplacedToast"
                        )
                    }
                }
            }
        case let .onchainTransactionReorged(txid):
            Logger.warn("Transaction reorged: \(txid)")
            toast(
                type: .warning,
                title: t("wallet__toast_transaction_unconfirmed_title"),
                description: t("wallet__toast_transaction_unconfirmed_description"),
                accessibilityIdentifier: "TransactionUnconfirmedToast"
            )
        case let .onchainTransactionEvicted(txid):
            if replacedTxids.remove(txid) == nil {
                receivedSheetInFlightTxids.remove(txid)
            }
            Task {
                let wasReplaced = await CoreService.shared.activity.wasTransactionReplaced(txid: txid)

                await MainActor.run {
                    if wasReplaced {
                        Logger.info("Transaction \(txid) was replaced, skipping evicted toast", context: "AppViewModel")
                        return
                    }

                    Logger.warn("Transaction removed from mempool: \(txid)")
                    toast(
                        type: .warning,
                        title: t("wallet__toast_transaction_removed_title"),
                        description: t("wallet__toast_transaction_removed_description"),
                        accessibilityIdentifier: "TransactionRemovedToast"
                    )
                }
            }

        // MARK: Splice Events

        case .splicePending, .spliceFailed:
            break

        // MARK: Sync Events

        case let .syncProgress(syncType, progressPercent, _, _):
            Logger.debug("Sync progress: \(syncType) \(progressPercent)%")
        case let .syncCompleted(syncType, syncedBlockHeight):
            Logger.info("Sync completed: \(syncType) at height \(syncedBlockHeight)")
            dropRestoreScanReceivesIfNeeded(syncType: syncType, syncedBlockHeight: syncedBlockHeight)
            // Restore work waits for every on-chain wallet: the extra wallets sync in their own pass.
            let allWalletsSyncedHeight = OnchainSyncTracker.isOnchain(syncType) ? lightningService.allOnchainWalletsSyncedHeight : nil

            // After mnemonic restore, prune empty address types once sync has completed
            if allWalletsSyncedHeight != nil, SettingsViewModel.shared.pendingRestoreAddressTypePrune {
                SettingsViewModel.shared.pendingRestoreAddressTypePrune = false
                restorePruneTask = Task { @MainActor in
                    // 30s delay after sync
                    guard await (try? Task.sleep(nanoseconds: 30 * 1_000_000_000)) != nil else { return }
                    await SettingsViewModel.shared.pruneEmptyAddressTypesAfterRestore()
                }
            }

            // After a seed restore, the first on-chain sync has now discovered the historical txs.
            // Mark them seen so they don't pop a "Received" sheet, and lift the restore suppression. #588
            if let allWalletsSyncedHeight,
               beginCompletingPendingRestoreActivitySeen(walletSyncedHeight: lightningService.walletOnchainSyncedHeight)
            {
                Task { @MainActor in
                    await self.completePendingRestoreActivitySeen(syncedBlockHeight: allWalletsSyncedHeight)
                }
            }

            if allWalletsSyncedHeight != nil {
                beginPostMigrationSync()
            }

        // MARK: Balance Events

        case let .balanceChanged(oldSpendableOnchain, newSpendableOnchain, _, _, oldLightning, newLightning):
            Logger.debug("Balance changed: onchain \(oldSpendableOnchain)->\(newSpendableOnchain) lightning \(oldLightning)->\(newLightning)")
        }
    }

    private func shouldShowFirstChannelReadyToast() async -> Bool {
        await MainActor.run {
            max(lightningService.channelCacheCount, lightningService.channels?.count ?? 0) == 1
        }
    }
}

extension LightningInvoice {
    /// `isExpired` says it for the moment the invoice was read.
    var hasExpiredByNow: Bool {
        isExpired || Date().timeIntervalSince1970 >= Double(timestampSeconds) + Double(expirySeconds)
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
