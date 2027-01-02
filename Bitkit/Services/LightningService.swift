import BitkitCore
import Combine
import Foundation
import LDKNode
import os

// TODO: catch all errors and pass a readable error message to the UI

/// A Lightning rail that needs no channels (Breez SDK on Spark). The main app sets it; the notification
/// extension leaves it unset, so only LDK runs there.
protocol ChannelFreeLightningRail: AnyObject {
    @MainActor var isReady: Bool { get }
    @MainActor var balanceSats: UInt64 { get }
    /// What the rail can send now once its fee is paid, nil while it isn't ready; asked from any thread.
    var readySendableSats: UInt64? { get }
    func receive(amountSats: UInt64?, description: String, expirySecs: UInt32) async throws -> String
    /// Refuses before sending when the prepared fee is above `maxFeeSats`, runs `recheckBeforeSubmission` after its last
    /// await before the payment goes out, and `beforeSubmission` right before it does, as the node path does.
    func send(
        bolt11: String,
        sats: UInt64?,
        maxFeeSats: UInt64?,
        recheckBeforeSubmission: @escaping () async throws -> Void,
        beforeSubmission: @escaping () throws -> Void
    ) async throws -> PaymentHash
    func estimateRoutingFees(bolt11: String, amountSats: UInt64?) async throws -> UInt64
    /// Throws when the rail could not list its payments, so a duplicate-payment check can tell that from none.
    func lightningPayments() async throws -> [ChannelFreeRailPayment]
    /// Whether the rail's last wallet sync reached it, and started after `seconds` since 1970 when given. The rail
    /// finishes an interrupted send only on such a sync, so before one its list can lack a send that went out.
    func hasSynced(after seconds: UInt64?) async -> Bool
    /// What the operators show of this wallet's Lightning sends of `bolt11`, nil when they show none. Throws when they
    /// can't be asked or the answer can't be read.
    func lightningSendStatus(bolt11: String) async throws -> PaymentStatus?
    /// Whether this app would have paid `bolt11` by a direct Spark transfer, which `lightningSendStatus` can't see.
    func mayPayBySparkTransfer(bolt11: String, sats: UInt64?) async throws -> Bool
    /// Whether this build sent the invoice with `paymentHash` under a derived key, so a retry under that key can't pay twice.
    func hasKeyedSend(paymentHash: String) -> Bool
    /// The number of this build's latest attempt at the invoice with `paymentHash`, -1 when it made none.
    func latestSendNumber(paymentHash: String) -> Int
    /// Whether Spark lists this build's latest send of the invoice with `paymentHash`, by its derived key, as returned to
    /// the wallet before it was paid, and no other send of the invoice that is pending or paid. False unless that send's
    /// attempt is numbered after `previousNumber`, the latest kept before the send asked about.
    func hasReturnedSend(paymentHash: String, after previousNumber: Int) async -> Bool
}

@MainActor
extension ChannelFreeLightningRail {
    /// The most the rail can send once its fee is paid, so a payment near the full balance isn't offered and then refused.
    var sendableSats: UInt64 {
        ChannelFreeRailFees.sendableSats(balanceSats: balanceSats)
    }
}

enum ChannelFreeRailFees {
    /// Spark keeps 0.25% of a Lightning send as its service fee, on top of routing.
    static let serviceFeePpm: UInt64 = 2500

    static func sendableSats(balanceSats: UInt64) -> UInt64 {
        // The fee on the sent amount, rounded up, must fit beside it: amount + ceil(amount * ppm / 1e6) <= balance.
        let scaled = balanceSats.multipliedFullWidth(by: 1_000_000)
        let sendable = (1_000_000 + serviceFeePpm).dividingFullWidth((scaled.high, scaled.low)).quotient
        let fee = sendable / 1_000_000 * serviceFeePpm + (sendable % 1_000_000 * serviceFeePpm + 999_999) / 1_000_000
        return sendable + fee <= balanceSats || sendable == 0 ? sendable : sendable - 1
    }
}

/// The channel-free rail refused a payment before anything left the wallet: the rail was not connected, could not
/// prepare the payment, or its fee was over the caller's limit. A Paykit request or allowance can then end as failed.
/// The rail runs here but isn't connected, so its payments are unknown rather than none.
struct ChannelFreeRailUnavailable: Error {}

/// A caller's `beforeSubmission` check stopped a send before it was submitted, so nothing left the wallet.
struct SendStoppedBeforeSubmission: Error {}

struct ChannelFreeRailSendRefused: LocalizedError {
    let reason: String
    var underlying: Error?
    /// A still-valid invoice created before the restore, as Spark can't show it didn't pay it then.
    var isRestoredInvoiceUnverified = false
    /// What Spark's operators show of a send of that invoice, sent or pending. Nil where they show none or couldn't answer.
    var restoredSendStatus: PaymentStatus?
    /// The rail got no quote for the payment.
    var isFailedQuote = false
    /// The fee of a quote whose amount and fee the balance can't cover.
    var quotedFeeSats: UInt64?

    static func restoredInvoiceUnverified(sendStatus: PaymentStatus? = nil) -> ChannelFreeRailSendRefused {
        ChannelFreeRailSendRefused(
            reason: t("wallet__payment_restored_invoice"), isRestoredInvoiceUnverified: true, restoredSendStatus: sendStatus
        )
    }

    /// Always the user copy in `reason`; the underlying error is for logs.
    var errorDescription: String? {
        reason
    }
}

/// A Lightning payment the channel-free rail sent or received, for checks that would otherwise read only LDK's payments.
struct ChannelFreeRailPayment: Equatable {
    let paymentHash: String
    let direction: PaymentDirection
    let status: PaymentStatus
    let preimage: String?
    var timestamp: UInt64 = 0
    var feeSats: UInt64 = 0
    var amountSats: UInt64 = 0

    /// The attempt that decides an outbound payment of `paymentHash`: a retried invoice is listed once per attempt,
    /// so a pending or settled one wins over failed ones, then the newest.
    static func latestOutboundAttempt(_ payments: [ChannelFreeRailPayment], paymentHash: String) -> ChannelFreeRailPayment? {
        payments
            .filter { $0.direction == .outbound && $0.paymentHash.caseInsensitiveCompare(paymentHash) == .orderedSame }
            .max { ($0.status == .failed ? 0 : 1, $0.timestamp) < ($1.status == .failed ? 0 : 1, $1.timestamp) }
    }
}

/// The rail a Lightning payment attempt went out on.
enum LightningPaymentRail {
    case ldk
    case channelFree
}

/// The node lifecycle `WalletViewModel` drives, apart from the rest of `LightningService` so its ordering can be tested.
protocol NodeLifecycleService: AnyObject {
    var hasNode: Bool { get }
    /// A restart asked of the service itself (a server change) has not finished; it builds a node outside the caller's lock.
    var hasPendingRestart: Bool { get }
    func setup(walletIndex: Int, electrumServerUrl: String?, rgsServerUrl: String?, channelMigration: ChannelDataMigration?) async throws
    func start(onEvent: (@MainActor (Event) -> Void)?) async throws
    func stop(clearEventCallback: Bool) async throws
    func isNodeRunning() async -> Bool
    func hasStoppedNode() async -> Bool
    func discardStoppedNode() async
    func wipeStorage(walletIndex: Int) async throws
}

class LightningService: NodeLifecycleService {
    private static let watchOnlyAccountHighestPreRevealedAddressIndex: UInt32 = 999

    private var configuredNode: (node: Node, electrumServerUrl: String)? {
        didSet {
            if configuredNode?.node !== oldValue?.node {
                cancelEventLoop(unlessServing: configuredNode?.node)
            }
        }
    }

    /// The node a start was last tried on, which a node that is only built is not.
    private weak var startTriedNode: Node?
    /// The node a Paykit Server account loader is running for.
    private weak var watchOnlyAccountsLoadNode: Node?

    private var node: Node? {
        setupLock.withLock { configuredNode?.node }
    }

    /// Paykit Server accounts and other extra wallets sync on their own, less often than the wallet.
    private static let additionalWalletSyncIntervalSecs: UInt64 = 60

    private let onchainSyncLock = NSLock()
    private var onchainSyncTracker = OnchainSyncTracker()

    /// The lowest height every on-chain wallet has synced to since the node started, once each has.
    var allOnchainWalletsSyncedHeight: UInt32? {
        onchainSyncLock.withLock { onchainSyncTracker.allWalletsSyncedHeight }
    }

    /// The height of the wallet's own latest on-chain pass since the node started.
    var walletOnchainSyncedHeight: UInt32? {
        onchainSyncLock.withLock { onchainSyncTracker.walletSyncedHeight }
    }

    func recordOnchainSync(_ syncType: SyncType, height: UInt32, hasAdditionalWallets: Bool) {
        onchainSyncLock.withLock { onchainSyncTracker.record(syncType, height: height, hasAdditionalWallets: hasAdditionalWallets) }
    }

    func resetOnchainSyncs() {
        onchainSyncLock.withLock { onchainSyncTracker.reset() }
    }

    var activeElectrumServerUrl: String? {
        setupLock.withLock { configuredNode?.electrumServerUrl }
    }

    private func isConfigured(_ node: Node) -> Bool {
        setupLock.withLock { configuredNode?.node === node }
    }

    /// Releases `node` and its lightning lock only while it is still the configured node, so a stop that finishes late
    /// cannot clear its replacement. Unlocks under `setupLock`, before a next `setup()` can see no node and take the lock.
    /// Returns false when `node` was already released or replaced.
    @discardableResult
    private func releaseAndUnlock(_ node: Node) -> Bool {
        setupLock.withLock {
            guard configuredNode?.node === node else { return false }
            configuredNode = nil
            try? StateLocker.unlock(.lightning)
            return true
        }
    }

    /// Releases `node` after its native stop failed, once its event loop ended.
    private func releaseAfterFailedStop(of node: Node) async {
        await endEventLoop(of: node)
        await releaseClearingStatus(node)
    }

    /// Releases `node` and drops its last status, which would still read as running until a next node refreshes it. Both happen in
    /// one main actor step, so a cache refresh can't write the stopped node's status back in between.
    @MainActor
    private func releaseClearingStatus(_ node: Node) {
        if releaseAndUnlock(node) {
            cachedStatus = nil
        }
    }

    private let restartLock = NSLock()
    private var lastRestart: Task<Void, Error>?
    /// Counts the stops callers asked for, so a recovery start can tell that one came in after it began.
    private var requestedStops = 0
    /// Restarts asked for and not finished, which replace the node themselves.
    private var pendingRestarts = 0
    /// Starts while a stopped node's VSS writes keep the store busy; each build waits up to 60 s for them.
    static let busyStoreStartAttempts = 5

    private let eventLoopLock = NSLock()
    /// The current event loop and the node it serves, so only that node's lifecycle can cancel it.
    private var eventLoop: (node: Node, task: Task<Void, Never>)?
    /// The loop a stop cancelled, so a concurrent stop of the same node waits for it too.
    private var stoppedEventLoop: (node: Node, task: Task<Void, Never>)?
    private static let eventPollInterval: Duration = .milliseconds(100)
    /// Bounds the wait for the loop's last iteration, as `eventHandled()` can block on a stuck VSS write.
    private static let eventLoopStopTimeout: Duration = .seconds(5)

    private let beforeNodeStopLock = NSLock()
    private var beforeNodeStopAction: (() async -> Void)?
    /// Runs before the node stops, while its wallet can still release what was prepared on it.
    var beforeNodeStop: (() async -> Void)? {
        get { beforeNodeStopLock.withLock { beforeNodeStopAction } }
        set { beforeNodeStopLock.withLock { beforeNodeStopAction = newValue } }
    }

    var onchainDispatchNode: AnyObject? {
        node
    }

    var currentWalletIndex: Int = 0

    func getTransactionDetails(txid: String, walletIndex: Int) async -> LDKNode.TransactionDetails? {
        guard currentWalletIndex == walletIndex, let node else { return nil }
        let details = try? await ServiceQueue.background(.ldk) { () -> LDKNode.TransactionDetails? in
            guard self.currentWalletIndex == walletIndex, self.node === node else { return nil }
            return node.getTransactionDetails(txid: txid)
        }
        guard currentWalletIndex == walletIndex, self.node === node else { return nil }
        return details
    }

    private let syncStatusChangedSubject = PassthroughSubject<UInt64, Never>()
    /// The payment hash of each Lightning payment the node or the channel-free rail reports as paid or failed.
    let paymentEnds = PassthroughSubject<String, Never>()

    /// The fee in sats of each hash the node or the channel-free rail told of as paid since launch, under `eventCallbackLock`.
    private var reportedPaidFees: [String: UInt64] = [:]

    private func noteReportedPaid(_ paymentHash: String, feePaidMsat: UInt64?) {
        eventCallbackLock.withLock { reportedPaidFees[paymentHash.lowercased()] = (feePaidMsat ?? 0) / 1000 }
    }

    func wasReportedPaid(paymentHash: String) -> Bool {
        reportedPaidFeeSats(paymentHash: paymentHash) != nil
    }

    /// The fee reported with the success of `paymentHash`, nil when none was reported.
    func reportedPaidFeeSats(paymentHash: String) -> UInt64? {
        eventCallbackLock.withLock { reportedPaidFees[paymentHash.lowercased()] }
    }

    private func noteEnd(_ event: Event) {
        switch event {
        case let .paymentSuccessful(_, paymentHash, _, feePaidMsat):
            // Before the news, whose reader asks for it.
            noteReportedPaid(paymentHash, feePaidMsat: feePaidMsat)
            paymentEnds.send(paymentHash)
        case let .paymentFailed(paymentId, paymentHash, _):
            if let hash = paymentHash ?? paymentId {
                paymentEnds.send(hash)
            }
        default:
            break
        }
    }

    private var channelCache: [String: ChannelDetails] = [:]

    // Cached values to avoid blocking LDK calls on main thread
    // MainActor isolated to prevent data races between background writes and UI reads
    /// How often a wallet's Lightning data was wiped, so a read begun before a wipe isn't kept for the next wallet.
    @MainActor private(set) var wipeCount = 0
    @MainActor private var cachedBalances: BalanceDetails?
    /// When the node was read for them. The reads take turns, but each task that asked goes on by itself.
    @MainActor private(set) var balancesReadAt = ContinuousClock.now
    /// The wallet's spendable outputs as last read together with its balances, which a sweep is found in without the node too.
    @MainActor private(set) var cachedOutputs: [SpendableUtxo] = []
    @MainActor private var cachedPeers: [PeerDetails]?
    /// The app can resume a deferred notice check. Other targets have no observer.
    @MainActor var noticeChannelsUpdated: (@MainActor @Sendable (_ mayBeFunded: Bool) -> Void)?
    @MainActor var noticeChannelsMismatch: (@MainActor @Sendable (_ cacheUpdatedDuringRead: Bool) -> Void)?
    @MainActor private var channelCacheVersion = 0
    @MainActor private var cachedChannels: [ChannelDetails]? {
        didSet {
            let sats = Self.outboundSats((cachedChannels ?? []).filter(\.isUsable))
            usableChannelsOutbound.withLock { $0 = sats }
            channelCacheVersion += 1
            noticeChannelsUpdated?(Self.noticeCapacityImproved(from: oldValue, to: cachedChannels))
        }
    }

    private let usableChannelsOutbound = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// What the usable channels can send as last read, for callers off the main actor.
    var usableChannelsSendableSats: UInt64 {
        usableChannelsOutbound.withLock { $0 }
    }

    @MainActor private var cachedStatus: NodeStatus? {
        didSet {
            let isRunning = cachedStatus?.isRunning == true
            runningState.withLock { state in
                if isRunning, !state.isRunning {
                    state.starts += 1
                }
                state.isRunning = isRunning
            }
        }
    }

    private let runningState = OSAllocatedUnfairLock(initialState: (isRunning: false, starts: 0))

    /// Whether there is a node and its cached status says that it runs, for callers off the main actor that can't wait for the
    /// LDK queue.
    var isRunning: Bool {
        hasNode && runningState.withLock { $0.isRunning }
    }

    /// How often `isRunning` became true, whoever started the node, so that a caller can tell whether it was off in between.
    var nodeStarts: Int {
        runningState.withLock { $0.starts }
    }

    private static let lastSparkMoveKey = "lastSparkMove"
    private static let sparkMoveBeforeBalancesKey = "sparkMoveBeforeBalances"

    /// Another one each time money begins or ends to move between Savings and Spark, nil before any did. Kept across
    /// launches like `sparkMoveBeforeBalances`, as a node that doesn't start answers with what it knew in an earlier one.
    var lastSparkMove: String? {
        UserDefaults.standard.string(forKey: Self.lastSparkMoveKey)
    }

    /// What `lastSparkMove` was before a running node's balances were last read, once those hold what it moved.
    @MainActor private(set) var sparkMoveBeforeBalances: String? {
        get { UserDefaults.standard.string(forKey: Self.sparkMoveBeforeBalancesKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.sparkMoveBeforeBalancesKey) }
    }

    /// The balances read until now are then from before the move.
    func noteSparkMove() {
        UserDefaults.standard.set(UUID().uuidString, forKey: Self.lastSparkMoveKey)
    }

    /// When the node's on-chain wallet last ended a sync, as seen since `move`, and whether one has ended since. In memory only,
    /// so the next launch counts its own.
    @MainActor private var syncSinceSparkMove: (move: String, lastEnd: UInt64, hasOneEnded: Bool)?

    /// Whether the balances of a running node that last synced at `syncedAt` hold what `move` moved. The first sync to end after
    /// it can have begun before, so the second one counts. The node syncs by itself, and only the total shown waits for that.
    @MainActor
    private func hasSynced(since move: String?, syncedAt: UInt64?) -> Bool {
        guard let move, move != sparkMoveBeforeBalances else { return true }
        guard let syncedAt else { return false }
        guard let seen = syncSinceSparkMove, seen.move == move else {
            syncSinceSparkMove = (move, syncedAt, false)
            return false
        }
        guard syncedAt != seen.lastEnd else { return false }
        guard seen.hasOneEnded else {
            syncSinceSparkMove = (move, syncedAt, true)
            return false
        }
        syncSinceSparkMove = nil
        return true
    }

    /// How many moves between Savings and Spark are under way. In memory only, as the app takes none up again.
    let sparkMovesUnderWay = OSAllocatedUnfairLock(initialState: 0)

    /// Guards the event callback and the rail events waiting for it, which the node and the rail set from different threads.
    private let eventCallbackLock = NSLock()
    private(set) var storedEventCallback: (@MainActor (Event) -> Void)?
    /// Rail events that arrived before the node's event callback was set, delivered once it is.
    private var pendingChannelFreeRailEvents: [Event] = []
    /// The rail each payment hash's latest attempt went out on, so a stale failure from the other rail can't settle a
    /// retry of the same invoice.
    private var attemptRails: [String: LightningPaymentRail] = [:]
    /// Why the node's latest attempt to pay a hash failed, from the node's own event.
    private var nodeFailureReasons: [String: PaymentFailureReason] = [:]
    /// Payment hashes inside a rail send, which Spark lists only once it returns.
    private var railSendsInFlight: Set<String> = []
    /// How many rail sends of each invoice started, so a check can tell one started since it read.
    private var railSendStarts: [String: Int] = [:]
    /// The returned sends whose row is being ended, which no retry of the invoice may start beside.
    private var railSendsReturning: Set<String> = []
    /// Per payment hash, the latest time Spark dated a failed attempt of it, from its list or its events, so a send's
    /// start is saved after it and that failure never reads as the send's own.
    private var railFailureCreatedAt: [String: UInt64] = [:]
    /// Counts attempts recorded in this run, so a listing drops a hash just when the hash was recorded before the
    /// listing was read, never a retry recorded while it was read.
    private var attemptRecords = 0
    private var ldkWipes = 0
    /// Per store key, the `attemptRecords` count at each hash's latest record.
    private var attemptRecordedAt: [String: [String: Int]] = [:]
    /// Node sends under way, counted per hash, so a listing that shows only an earlier failed attempt doesn't drop their
    /// hash, and one send ending leaves a repeat send of the invoice in flight.
    private var ldkSendsInFlight: [String: Int] = [:]
    weak var channelFreeRail: ChannelFreeLightningRail?
    /// The rail whose payments the duplicate-payment check reads, kept while an emergency exit takes Spark off
    /// Lightning: an invoice Spark paid or is paying is never paid again over a channel.
    weak var channelFreePaymentHistory: ChannelFreeLightningRail?
    /// Writes the Activity row of a rail send Spark never settled once its invoice expired: from Spark's own attempt of it
    /// when listed, otherwise by failing the stored pending row. Returns the status saved, nil when the row wasn't.
    @LockedHook var railSendExpired: (@Sendable (String) async -> PaymentStatus?)? = nil
    // The hooks below are set on the main actor and read where the node runs its events and starts, so each is locked.
    @LockedHook var onchainTransactionConfirmed: (@Sendable (String) async -> Void)? = nil
    @LockedHook var onchainTransactionReceived: (@Sendable (String) async -> Void)? = nil
    /// Runs once an on-chain event's activity is stored.
    @LockedHook var onchainActivityStored: (@Sendable () async -> Void)? = nil
    /// Runs after every node start, the restarts' included, once its channels are read.
    @LockedHook var nodeStarted: (@Sendable () async -> Void)? = nil

    var syncStatusChangedPublisher: AnyPublisher<UInt64, Never> {
        syncStatusChangedSubject.eraseToAnyPublisher()
    }

    static var shared = LightningService()

    private static let scoringBasePenaltyMsat: UInt64 = 40000
    private static let scoringLiquidityPenaltyMultiplierMsat: UInt64 = 10000
    private static let scoringLiquidityPenaltyAmountMultiplierMsat: UInt64 = 10000
    private static let scoringHistoricalLiquidityPenaltyAmountMultiplierMsat: UInt64 = 20000
    private static let scoringConsideredImpossiblePenaltyMsat: UInt64 = 1_000_000_000_000

    private static let defaultScoringFeeParameters = ScoringFeeParameters(
        basePenaltyMsat: 1024,
        basePenaltyAmountMultiplierMsat: 131_072,
        liquidityPenaltyMultiplierMsat: 0,
        liquidityPenaltyAmountMultiplierMsat: 0,
        historicalLiquidityPenaltyMultiplierMsat: 10000,
        historicalLiquidityPenaltyAmountMultiplierMsat: 1250,
        antiProbingPenaltyMsat: 250,
        consideredImpossiblePenaltyMsat: 100_000_000_000,
        linearSuccessProbability: false,
        probingDiversityPenaltyMsat: 0
    )

    private init() {}

    /// Flag and lock to prevent concurrent setup calls
    private var isSettingUp = false
    private let setupLock = NSLock()

    func setup(
        walletIndex: Int,
        electrumServerUrl: String? = nil,
        rgsServerUrl: String? = nil,
        channelMigration: ChannelDataMigration? = nil
    ) async throws {
        _ = try await setupNode(
            walletIndex: walletIndex,
            electrumServerUrl: electrumServerUrl,
            rgsServerUrl: rgsServerUrl,
            channelMigration: channelMigration
        )
    }

    /// Returns the node this call built, or nil when another setup is running or a node is already set up.
    private func setupNode(
        walletIndex: Int,
        electrumServerUrl: String? = nil,
        rgsServerUrl: String? = nil,
        channelMigration: ChannelDataMigration? = nil
    ) async throws -> Node? {
        // Guard against concurrent setup calls
        let shouldProceed: Bool = setupLock.withLock {
            guard !isSettingUp && configuredNode == nil else {
                Logger.debug("Node already setting up or already set up, skipping")
                return false
            }
            isSettingUp = true
            return true
        }
        guard shouldProceed else { return nil }
        defer { setupLock.withLock { isSettingUp = false } }

        Logger.debug("Checking lightning process lock...")
        try await StateLocker.lock(.lightning, wait: 30) // Wait 30 seconds to lock because maybe extension is still running
        // Unlock if setup fails before a node exists. After a successful build the node keeps the lock until stop.
        var shouldReleaseLightningLock = true
        defer {
            if shouldReleaseLightningLock {
                try? StateLocker.unlock(.lightning)
            }
        }

        guard var mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)) else {
            throw CustomServiceError.mnemonicNotFound
        }

        // Normalize empty strings to nil - empty passphrase should be treated as no passphrase
        let passphraseRaw = try Keychain.loadString(key: .bip39Passphrase(index: walletIndex))
        var passphrase = passphraseRaw?.isEmpty == true ? nil : passphraseRaw

        currentWalletIndex = walletIndex

        var config = Self.nodeConfig(walletIndex: walletIndex)
        Logger.debug("Using LDK storage path: \(config.storageDirPath)")

        let (selectedAddressType, monitoredTypes) = Self.addressTypeStateFromUserDefaults()
        config.addressType = selectedAddressType
        config.addressTypesToMonitor = monitoredTypes.filter { $0 != selectedAddressType }
        // No Paykit Server account at build: each adds about 2 s to it, so they load into the running node after start.

        let resolvedElectrumServerUrl = electrumServerUrl ?? Env.electrumServerUrl

        Logger.debug("Building node...")
        let storeId = try await VssStoreIdProvider.shared.getVssStoreId(walletIndex: walletIndex)

        let vssUrl = Env.vssServerUrl
        let lnurlAuthServerUrl = Env.lnurlAuthServerUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        Logger.debug("Building ldk-node with vssUrl: '\(vssUrl)'")
        let lnurlAuthKeyDomain = Env.lnurlAuthKeyDomain
        Logger.debug("Building ldk-node with lnurlAuthServerUrl: '\(lnurlAuthServerUrl)', keyDomain: '\(lnurlAuthKeyDomain ?? "")'")

        guard !lnurlAuthServerUrl.isEmpty else {
            throw CustomServiceError.vssAuthRequired
        }

        let entropyMnemonic = mnemonic
        let entropyPassphrase = passphrase
        let buildNode = { (config: Config) throws -> Node in
            let builder = Builder.fromConfig(config: config)
            builder.setCustomLogger(logWriter: LdkLogWriter())

            let electrumConfig = ElectrumSyncConfig(
                backgroundSyncConfig: .init(
                    onchainWalletSyncIntervalSecs: Env.walletSyncIntervalSecs,
                    lightningWalletSyncIntervalSecs: Env.walletSyncIntervalSecs,
                    feeRateCacheUpdateIntervalSecs: Env.walletSyncIntervalSecs,
                    additionalWalletSyncIntervalSecs: Self.additionalWalletSyncIntervalSecs
                ),
                connectionTimeoutSecs: 10,
                additionalWalletFullScanBatchSize: 100,
                additionalWalletFullScanStopGap: 1000
            )
            Logger.info("Using Electrum server: \(resolvedElectrumServerUrl)")
            builder.setChainSourceElectrum(serverUrl: resolvedElectrumServerUrl, config: electrumConfig)

            // Set pathfinding scores source from external scorer
            if let scorerUrl = Env.ldkScorerUrl {
                Logger.info("Setting pathfinding scores source from scorer url: \(scorerUrl)")
                builder.setPathfindingScoresSource(url: scorerUrl)
            }

            builder.setScoringFeeParams(params: Self.scoringFeeParameters(config: config))

            // Configure gossip source from current settings
            self.configureGossipSource(builder: builder, rgsServerUrl: rgsServerUrl)

            if let channelMigration {
                builder.setChannelDataMigration(migration: channelMigration)
                Logger.info("Applied channel migration: \(channelMigration.channelMonitors.count) monitors", context: "Migration")
            }

            builder.setEntropyBip39Mnemonic(mnemonic: entropyMnemonic, passphrase: entropyPassphrase)

            if let lnurlAuthKeyDomain {
                return try builder.buildWithVssStoreAndLnurlAuthKeyDomain(
                    vssUrl: vssUrl,
                    storeId: storeId,
                    lnurlAuthServerUrl: lnurlAuthServerUrl,
                    keyDomain: lnurlAuthKeyDomain,
                    fixedHeaders: [:]
                )
            }
            return try builder.buildWithVssStore(
                vssUrl: vssUrl,
                storeId: storeId,
                lnurlAuthServerUrl: lnurlAuthServerUrl,
                fixedHeaders: [:]
            )
        }

        let node = try await ServiceQueue.background(.ldk) {
            let node = try buildNode(config)
            self.setupLock.withLock { self.configuredNode = (node, resolvedElectrumServerUrl) }
            return node
        }
        shouldReleaseLightningLock = false

        Logger.info("LDK node setup")

        // Clear memory
        mnemonic = ""
        passphrase = nil
        return node
    }

    /// Runs after any restart already in progress, so overlapping restarts cannot stop or replace each other's node midway.
    func restart(electrumServerUrl: String? = nil, rgsServerUrl: String? = nil) async throws {
        let restart: Task<Void, Error> = restartLock.withLock {
            let previous = lastRestart
            // A stop requested from here on wins, also while this restart waits behind the previous one or stops the old node.
            let stopsBefore = requestedStops
            let restart = Task {
                _ = await previous?.result
                try await self.restartNode(electrumServerUrl: electrumServerUrl, rgsServerUrl: rgsServerUrl, stopsBefore: stopsBefore)
            }
            lastRestart = restart
            pendingRestarts += 1
            return restart
        }
        defer { restartLock.withLock { pendingRestarts -= 1 } }
        try await restart.value
    }

    private func restartNode(electrumServerUrl: String?, rgsServerUrl: String?, stopsBefore: Int) async throws {
        Logger.info("Restarting node with current configuration")
        let stopRequested = { self.restartLock.withLock { self.requestedStops != stopsBefore } }

        try await stopCurrentNode(unless: stopRequested)

        try await Self.applyConfigChange(
            stopRequested: stopRequested,
            start: {
                let built = try await self.setupNode(
                    walletIndex: self.currentWalletIndex,
                    electrumServerUrl: electrumServerUrl,
                    rgsServerUrl: rgsServerUrl
                )
                try await Self.startUnlessStopRequested(stopRequested: stopRequested, release: { try await self.releaseNode(builtBy: built) }) {
                    try await self.start()
                }
            },
            recover: { try await self.restartWithPreviousConfig(stopsBefore: stopsBefore) }
        )
    }

    /// Starts the node with a changed config, retrying while the store is busy with the stopped node's VSS writes, which have
    /// nothing to do with the new config. Any other failure, or a busy store past every attempt, runs `recover` and rethrows.
    static func applyConfigChange(
        stopRequested: () -> Bool,
        start: () async throws -> Void,
        recover: () async throws -> Void
    ) async throws {
        do {
            try await startRetryingBusyStore(stopRequested: stopRequested, start: start)
            Logger.info("Node restarted successfully", context: "LightningService")
        } catch {
            // A stop that ended the change wins over the recovery too.
            guard !stopRequested() else { throw error }
            Logger.warn("Failed ldk-node config change, attempting recovery…", context: "LightningService")
            // If recovery fails, log it but still throw the original error
            do {
                try await recover()
            } catch {
                Logger.error("Recovery attempt also failed: \(error)", context: "LightningService")
            }
            throw error
        }
    }

    /// The saved servers recovery restarts with, as a normal start uses them; nil means the network defaults. The app sets it
    /// (`WalletViewModel`); the notification extension has no server settings and keeps the defaults.
    var savedServerUrls: () -> (electrum: String?, rgs: String?) = { (nil, nil) }

    /// Restarts the node with the previous stored configuration (recovery method)
    /// This is called when a config change fails to restore the node to a working state
    private func restartWithPreviousConfig(stopsBefore: Int) async throws {
        Logger.debug("Stopping node for recovery attempt")
        let stopRequested = { self.restartLock.withLock { self.requestedStops != stopsBefore } }
        try await stopCurrentNode(unless: stopRequested)

        Logger.debug("Starting node with previous config for recovery")

        do {
            // The stopped node's VSS writes can keep retrying for minutes, past one build's wait for them.
            try await Self.startRetryingBusyStore(stopRequested: stopRequested) {
                let servers = self.savedServerUrls()
                let built = try await self.setupNode(
                    walletIndex: self.currentWalletIndex,
                    electrumServerUrl: servers.electrum,
                    rgsServerUrl: servers.rgs
                )
                try await Self.startUnlessStopRequested(stopRequested: stopRequested, release: { try await self.releaseNode(builtBy: built) }) {
                    try await self.start()
                }
            }
            Logger.debug("Successfully started node with previous config")
        } catch {
            Logger.error("Failed starting node with previous config: \(error)")
            throw error
        }
    }

    /// Runs `start` again while it fails because the store is still busy with a stopped node's VSS writes, up to
    /// `busyStoreStartAttempts` times. A stop requested meanwhile wins: no further start runs.
    static func startRetryingBusyStore(
        attempts: Int = busyStoreStartAttempts,
        stopRequested: () -> Bool,
        start: () async throws -> Void
    ) async throws {
        var attempt = 0
        while true {
            guard !stopRequested() else {
                Logger.info("Skipped node start because a stop was requested", context: "LightningService")
                throw AppError(serviceError: .nodeNotSetup)
            }
            attempt += 1
            if attempt > 1 {
                Logger.warn("Retrying node start on a busy store '\(attempt)/\(attempts)'", context: "LightningService")
            }
            do {
                try await start()
                return
            } catch where isKvStoreSetupFailure(error) && attempt < attempts {
                continue
            }
        }
    }

    /// A stop requested while a restart waited in the queue wins before the restart touches the current node, which may be one
    /// another start built after that stop.
    static func stopCurrentNodeUnlessStopRequested(stopRequested: () -> Bool, stopCurrent: () async throws -> Void) async throws {
        guard !stopRequested() else {
            Logger.info("Skipped a queued restart because a stop was requested while it waited", context: "LightningService")
            throw AppError(serviceError: .nodeNotSetup)
        }
        try await stopCurrent()
    }

    /// A stop requested while the node was being built found no node to stop, so it wins here: the built node is released
    /// instead of started.
    static func startUnlessStopRequested(
        stopRequested: () -> Bool,
        release: () async throws -> Void,
        start: () async throws -> Void
    ) async throws {
        guard !stopRequested() else {
            try await release()
            Logger.info("Released the built node because a stop was requested during setup", context: "LightningService")
            throw AppError(serviceError: .nodeNotSetup)
        }
        try await start()
    }

    static func isKvStoreSetupFailure(_ error: Error) -> Bool {
        let underlying = (error as? AppError)?.underlyingError ?? error
        if case BuildError.KvStoreSetupFailed = underlying {
            return true
        }
        return false
    }

    /// Pass onEvent when being used in the background to listen for payments, channels, closes, etc
    /// - Parameter onEvent: Triggered on any LDK node event
    func start(onEvent: (@MainActor (Event) -> Void)? = nil) async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        if let onEvent {
            setEventCallback(onEvent)
        }

        // A node already running keeps what it synced.
        if !node.status().isRunning {
            resetOnchainSyncs()
        }

        guard let startedLoop = listenForEvents(for: node) else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        Logger.debug("Starting node...")
        do {
            try await Self.afterWalletSyncs { [self] in
                defer { setupLock.withLock { startTriedNode = node } }
                try node.start()
            }
        } catch {
            // A node that is already running keeps the loop started above. Otherwise this start ends only its own loop, and waits
            // for it, so a retry or wipe that follows does not overlap an event it took.
            if !Self.isAlreadyRunning(error) {
                await endEventLoop(of: node, onlyIf: startedLoop)
            }
            #if !BITKIT_NOTIFICATION_EXTENSION
                if Self.isAlreadyRunning(error) {
                    loadWatchOnlyAccountsInBackground(into: node)
                }
            #endif
            throw error
        }

        #if !BITKIT_NOTIFICATION_EXTENSION
            loadWatchOnlyAccountsInBackground(into: node)
        #endif

        await refreshChannelCache()
        await refreshCache()
        await listNodePaymentsKeepingAttempts()

        Logger.info("Node started")
        await nodeStarted?()
    }

    private func refreshChannelCache() async {
        guard let node else { return }

        let wipes = await MainActor.run { wipeCount }
        let channels = try? await ServiceQueue.background(.ldk) {
            node.listChannels()
        }

        await MainActor.run {
            if let channels {
                keepChannelCount(channels.count, readAfterWipes: wipes)
            }
            let newChannels = Dictionary(uniqueKeysWithValues: (channels ?? []).map { ($0.channelId.description, $0) })
            for (key, value) in newChannels {
                channelCache[key] = value
            }
        }
    }

    func stop(clearEventCallback: Bool = false) async throws {
        restartLock.withLock { requestedStops += 1 }
        try await stopNode(clearEventCallback: clearEventCallback)
    }

    /// Reads the current node before checking for a stop: `stop()` counts a stop before it releases that node, so a node another
    /// start built after the stop is never the one stopped here. Errors are ignored, as the node may already be stopped.
    private func stopCurrentNode(unless stopRequested: () -> Bool) async throws {
        let current = node
        try await Self.stopCurrentNodeUnlessStopRequested(stopRequested: stopRequested) {
            guard let current else { return }
            do {
                try await stopNode(only: current)
            } catch {
                Logger.debug("Node was already stopped or failed to stop: \(error)")
                await releaseAfterFailedStop(of: current)
            }
        }
    }

    /// Stops the node a restart's own setup built, and nothing when that setup found a node already set up.
    private func releaseNode(builtBy built: Node?) async throws {
        guard let built else { return }
        try await stopNode(only: built)
    }

    /// Stops the node without counting as a requested stop, for the restart and its recovery. With `only`, stops that node
    /// alone, never one another start configured since.
    private func stopNode(only expected: Node? = nil, clearEventCallback: Bool = false) async throws {
        guard let node = expected ?? node else {
            Logger.warn("Node not started, nothing to stop")
            return
        }
        guard isConfigured(node) else {
            Logger.info("Node already released, nothing to stop")
            return
        }

        Logger.debug("Stopping node...")
        await beforeNodeStop?()
        // A node whose native stop fails stays configured and keeps the lightning lock; a restart releases it after its loop ends.
        try await ServiceQueue.background(.ldk) { [self] in
            // A node the app stops is not one that stopped itself. Unmarked on the queue, after a start still running there.
            let wasStartTried = setupLock.withLock {
                guard startTriedNode === node else { return false }
                startTriedNode = nil
                return true
            }
            do {
                try Self.stopAfterWalletSync(node.stop)
            } catch {
                if wasStartTried {
                    setupLock.withLock { startTriedNode = node }
                }
                throw error
            }
        }
        // An event the loop took is handled, and its removal from the queue persisted, before the node is cleared and a next node
        // can load that queue.
        await endEventLoop(of: node)
        // A stop that finishes after its node was released or replaced leaves the lock, callback and channels to their owner.
        guard isConfigured(node) else {
            Logger.info("Node stopped after it was released")
            return
        }

        // Each step runs only while the node is still configured, so a concurrent stop that released it and started a next
        // node keeps that node's callback and channels.
        if clearEventCallback {
            self.clearEventCallback()
        }

        await MainActor.run {
            if isConfigured(node) {
                channelCache.removeAll()
            }
        }
        await releaseClearingStatus(node)

        Logger.info("Node stopped")
    }

    /// Wallet syncs run on their own queue, so a send waits for every sync requested before it to spend from the synced wallet.
    /// Like a sync, it queues there from the LDK queue, so the LDK queue's order is the sync queue's order.
    static func waitForWalletSync() async throws {
        await withCheckedContinuation { continuation in
            ServiceQueue.ServiceTypes.ldk.queue.async {
                ServiceQueue.ServiceTypes.ldkSync.queue.async { continuation.resume() }
            }
        }
    }

    /// Runs `body` on the LDK queue once every wallet sync requested before it has ended, with no sync running alongside it.
    static func afterWalletSyncs<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await ServiceQueue.background(.ldk) {
            try ServiceQueue.ServiceTypes.ldkSync.queue.sync(execute: body)
        }
    }

    /// Wallet syncs run on their own queue, and ldk-node's `stop()` does not wait for a running sync, so the stop waits for it there.
    static func stopAfterWalletSync(_ stop: () throws -> Void) throws {
        try ServiceQueue.ServiceTypes.ldkSync.queue.sync {
            try stopReleasingFinishedNode(stop)
        }
    }

    /// ldk-node's `stop()` fails with `NotRunning` for a node whose `start()` failed, which leaves it built but not running, so
    /// that releases it. Any other failure keeps the node, and a retried stop then finds it not running.
    static func stopReleasingFinishedNode(_ stop: () throws -> Void) throws {
        do {
            try stop()
        } catch NodeError.NotRunning {
            Logger.info("Node was not running, releasing it", context: "LightningService")
        }
    }

    /// Reads the node itself rather than the cached status, which can lag behind a failed start or stop.
    func isNodeRunning() async -> Bool {
        guard let node else { return false }
        return await (try? ServiceQueue.background(.ldk) { node.status().isRunning }) ?? false
    }

    /// Whether a node a start was tried on is not running without the app stopping it. ldk-node stops a node after a panic,
    /// and that node refuses to start again.
    func hasStoppedNode() async -> Bool {
        await stoppedNode() != nil
    }

    private func stoppedNode() async -> Node? {
        guard let current = node else { return nil }
        // Read on the queue, so no start or stop runs between the mark and the status.
        let isStopped = await (try? ServiceQueue.background(.ldk) { [self] in
            setupLock.withLock { startTriedNode === current } && !current.status().isRunning
        }) ?? false
        // A stop or restart can begin during the await, so the mark is read again.
        let isStillStopped = isStopped && restartLock.withLock {
            pendingRestarts == 0 && setupLock.withLock { configuredNode?.node === current && startTriedNode === current }
        }
        return isStillStopped ? current : nil
    }

    /// Releases a node that stopped itself, so the next setup builds a new one.
    func discardStoppedNode() async {
        guard let stopped = await stoppedNode() else { return }
        // Stops only the node checked above, never one a restart configured since.
        do {
            try await stopNode(only: stopped)
        } catch {
            Logger.debug("Failed to stop a node that was not running: \(error)")
            await releaseAfterFailedStop(of: stopped)
        }
    }

    func wipeStorage(walletIndex: Int) async throws {
        guard node == nil else {
            throw AppError(serviceError: .nodeStillRunning)
        }

        let directory = Env.ldkStorage(walletIndex: walletIndex)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            Logger.warn("No directory found to wipe: \(directory.path)")
            // The app may have ended right after the folder was removed.
            forgetLdkAttempts()
            return
        }

        Logger.warn("Wiping on lighting wallet...")
        try FileManager.default.removeItem(at: directory)
        forgetLdkAttempts()

        await MainActor.run {
            clearCache()
            channelCache.removeAll()
        }

        Logger.info("Lightning wallet wiped")
    }

    func deleteNetworkGraph(walletIndex: Int? = nil) async throws {
        let graphPath = Env.ldkStorage(walletIndex: walletIndex ?? currentWalletIndex).appendingPathComponent("network_graph_cache")
        guard FileManager.default.fileExists(atPath: graphPath.path) else {
            Logger.warn("Network graph cache not found at: \(graphPath.path)")
            return
        }
        try FileManager.default.removeItem(at: graphPath)
        Logger.info("Deleted network graph cache at: \(graphPath.path)")
    }

    func networkGraphCacheModificationDate() -> Date? {
        let graphPath = Env.ldkStorage(walletIndex: currentWalletIndex).appendingPathComponent("network_graph_cache")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: graphPath.path),
              let modificationDate = attributes[.modificationDate] as? Date
        else { return nil }

        return modificationDate
    }

    /// Disconnects stored peers we have nothing pending with, which also drops them from the peer store.
    /// Skips the run while any closed channel still awaits its sweep, as a sweep does not name its peer.
    func disconnectIdlePeers() async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        try await ServiceQueue.background(.ldk) {
            let balances = node.listBalances()
            let idlePeerIds = Self.idlePeerIds(
                peers: node.listPeers(),
                channels: node.listChannels(),
                lightningBalances: balances.lightningBalances,
                pendingSweeps: balances.pendingBalancesFromChannelClosures
            )
            for nodeId in idlePeerIds {
                do {
                    try node.disconnect(nodeId: nodeId)
                    Logger.info("Disconnected idle peer: \(nodeId)")
                } catch {
                    Logger.warn("Failed to disconnect idle peer: \(nodeId)")
                }
            }
        }
    }

    private static func counterpartyNodeId(of balance: LightningBalance) -> PublicKey {
        switch balance {
        case let .claimableOnChannelClose(_, counterpartyNodeId, _, _, _, _, _, _),
             let .claimableAwaitingConfirmations(_, counterpartyNodeId, _, _, _),
             let .contentiousClaimable(_, counterpartyNodeId, _, _, _, _),
             let .maybeTimeoutClaimableHtlc(_, counterpartyNodeId, _, _, _, _),
             let .maybePreimageClaimableHtlc(_, counterpartyNodeId, _, _, _),
             let .counterpartyRevokedOutputClaimable(_, counterpartyNodeId, _):
            return counterpartyNodeId
        }
    }

    /// Returns the stored peers with no channel and no claimable balance, or none while any sweep is pending.
    static func idlePeerIds(
        peers: [PeerDetails],
        channels: [ChannelDetails],
        lightningBalances: [LightningBalance],
        pendingSweeps: [PendingSweepBalance]
    ) -> [PublicKey] {
        guard pendingSweeps.isEmpty else { return [] }
        let busyPeerIds = Set(channels.map(\.counterpartyNodeId) + lightningBalances.map(counterpartyNodeId(of:)))
        return peers.filter { $0.isPersisted && !busyPeerIds.contains($0.nodeId) }.map(\.nodeId)
    }

    func connectPeer(peer: LnPeer, persist: Bool = true) async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        do {
            try await ServiceQueue.background(.ldk) {
                try node.connect(nodeId: peer.nodeId, address: peer.address, persist: persist)
            }
            Logger.info("Connected to peer: \(peer.nodeId)@\(peer.address)")
        } catch {
            Logger.error(error, context: "Failed to connect peer: \(peer.nodeId)@\(peer.address)")
            throw error
        }
    }

    func reconnectPeers() async {
        guard let node else {
            Logger.debug("Node not setup, skipping peer reconnection", context: "LightningService")
            return
        }

        let peers = node.listPeers()
        Logger.debug("Reconnecting to \(peers.count) peers", context: "LightningService")
        for peer in peers {
            do {
                // A stored peer keeps its stored address, so reconnecting never persists it again.
                try await ServiceQueue.background(.ldk) {
                    try node.connect(nodeId: peer.nodeId, address: peer.address, persist: !peer.isPersisted)
                }
                Logger.info("Reconnected to peer: \(peer.nodeId)@\(peer.address)", context: "LightningService")
            } catch {
                Logger.error(error, context: "Failed to reconnect to peer: \(peer.nodeId)@\(peer.address)")
            }
        }

        Logger.debug("Finished peer reconnection attempt", context: "LightningService")
    }

    /// Temp fix for regtest where nodes might not agree on current fee rates
    private func setMaxDustHtlcExposureForCurrentChannels() throws {
        guard Env.network == .regtest else {
            Logger.debug("Not updating channel config for non-regtest network")
            return
        }

        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        for channel in node.listChannels() {
            var config = channel.config
            config.maxDustHtlcExposure = .fixedLimit(limitMsat: 999_999 * 1000)
            try? node.updateChannelConfig(userChannelId: channel.userChannelId, counterpartyNodeId: channel.counterpartyNodeId, channelConfig: config)
            Logger.info("Updated channel config for: \(channel.userChannelId)")
        }
    }

    func sync() async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        Logger.debug("Syncing LDK...")
        // The sync queues on the sync queue from the LDK queue: it runs after a start queued before it, and a stop, send or
        // address type change queued later on the LDK queue waits for it.
        let syncing = SyncingNode(node: node)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ServiceQueue.ServiceTypes.ldk.queue.async {
                ServiceQueue.ServiceTypes.ldkSync.queue.async {
                    do {
                        try syncing.node.syncWallets()
                        continuation.resume()
                    } catch {
                        let appError = AppError(error: error)
                        Logger.error("\(appError.message) [\(appError.debugMessage ?? "")]", context: "ServiceQueue: ldkSync")
                        continuation.resume(throwing: appError)
                    }
                }
            }
        }
        Logger.info("LDK synced")

        await refreshChannelCache()
        await refreshCache()

        // Emit state change with sync timestamp from node status
        let nodeStatus = node.status()
        if let latestSyncTimestamp = nodeStatus.latestLightningWalletSyncTimestamp {
            let syncTimestamp = UInt64(latestSyncTimestamp)
            syncStatusChangedSubject.send(syncTimestamp)
        } else {
            let syncTimestamp = UInt64(Date().timeIntervalSince1970)
            syncStatusChangedSubject.send(syncTimestamp)
        }
    }

    /// Derives the account xpub from the wallet mnemonic instead of asking the node, so a Pubky auth approval does not
    /// depend on the node being built and started. The result must equal `Node.exportOnchainWalletAccountXpub`, which
    /// `Node.addOnchainWalletAccount` compares as a string; see `WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor:network:)`.
    func exportWatchOnlyAccountXpub(accountIndex: UInt32, addressType: LDKNode.AddressType) async throws -> String {
        guard addressType == .nativeSegwit else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }
        let walletIndex = currentWalletIndex
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)) else {
            throw CustomServiceError.mnemonicNotFound
        }
        let passphraseRaw = try Keychain.loadString(key: .bip39Passphrase(index: walletIndex))
        let passphrase = passphraseRaw?.isEmpty == true ? nil : passphraseRaw

        let descriptor = try await ServiceQueue.background(.core) {
            try BitkitCore.deriveOnchainDescriptor(
                mnemonicPhrase: mnemonic,
                network: Env.bitkitCoreNetwork,
                bip39Passphrase: passphrase,
                accountType: .nativeSegwit,
                accountIndex: accountIndex
            )
        }
        return try WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor: descriptor, network: Env.network)
    }

    func setWatchOnlyAccountTracking(
        accountIndex: UInt32,
        addressType: LDKNode.AddressType,
        xpub: String,
        enabled: Bool
    ) async throws {
        // Without a node (not built yet, or stopped) only the caller's store changes: the accounts load from the store
        // after the next start.
        guard let node else {
            // Journeys read this line to prove an approval finished before the node was built.
            Logger.info("Paykit Server account \(accountIndex) tracking stored without a node; it loads when the node starts")
            return
        }

        try await ServiceQueue.background(.ldk) {
            let isTracked = node.listOnchainWalletAccounts().contains {
                $0.addressType == addressType && $0.accountIndex == accountIndex
            }

            if enabled {
                var didAddAccount = false
                do {
                    if !isTracked {
                        try node.addOnchainWalletAccount(addressType: addressType, accountIndex: accountIndex, xpub: xpub)
                        didAddAccount = true
                    }
                    try node.onchainPayment().revealReceiveAddressesToAccount(
                        addressType: addressType,
                        accountIndex: accountIndex,
                        index: Self.watchOnlyAccountHighestPreRevealedAddressIndex
                    )
                    // Registration and address revelation establish tracking locally. LDK's
                    // periodic sync fetches history without making authorization depend on
                    // the network availability of every wallet account.
                } catch {
                    if didAddAccount {
                        do {
                            try node.removeOnchainWalletAccount(addressType: addressType, accountIndex: accountIndex)
                        } catch let cleanupError {
                            Logger.error(cleanupError, context: "Failed to roll back Paykit Server account tracking")
                        }
                    }
                    throw error
                }
            } else if !enabled, isTracked {
                try node.removeOnchainWalletAccount(addressType: addressType, accountIndex: accountIndex)
            }
        }
    }

    #if !BITKIT_NOTIFICATION_EXTENSION
        func reconcileWatchOnlyAccounts() async throws {
            try await WatchOnlyAccountManager.shared.reconcileTracking()
        }

        static let watchOnlyAccountsLoadRetryDelay: Duration = .seconds(15)

        /// Loads the Paykit Server accounts into `node`, which is built without them so its start does not grow with their
        /// number, unloads the ones the store dropped, then syncs the wallet so their funds and activity show. Each attempt
        /// holds background time, which keeps the load going when the app closes right after start. A transient failure is
        /// retried while `node` runs; an xpub the node rejects is not.
        private func loadWatchOnlyAccountsInBackground(into node: Node) {
            // A repeated start of a running node keeps the loader it already has.
            let isLoading = setupLock.withLock {
                defer { watchOnlyAccountsLoadNode = node }
                return watchOnlyAccountsLoadNode === node
            }
            guard !isLoading else { return }
            let walletIndex = currentWalletIndex
            Task.detached { [weak self, weak node] in
                defer {
                    self?.setupLock.withLock {
                        if self?.watchOnlyAccountsLoadNode === node {
                            self?.watchOnlyAccountsLoadNode = nil
                        }
                    }
                }
                // Read under the lifecycle lock, so an approval that began before the node ran has saved its tracking.
                guard let snapshot = try? await WatchOnlyAccountManager.shared.reconciliationSnapshot(),
                      snapshot.managedAccounts.contains(where: { $0.walletIndex == walletIndex })
                else { return }
                let walletRecords = snapshot.accounts.filter { $0.walletIndex == walletIndex }
                let hasAccountsToLoad = !((try? Self.watchOnlyAccountConfigs(records: walletRecords)) ?? []).isEmpty
                await Self.loadWatchOnlyAccounts(
                    isCurrent: { [weak self, weak node] in node != nil && self?.node === node },
                    reconcile: { [weak self] in try await self?.reconcileWatchOnlyAccounts() },
                    sync: {
                        [weak self] in if hasAccountsToLoad {
                            try await self?.sync()
                        }
                    }
                )
            }
        }

        static func loadWatchOnlyAccounts(
            isCurrent: () -> Bool,
            reconcile: () async throws -> Void,
            sync: () async throws -> Void,
            retryDelay: Duration = watchOnlyAccountsLoadRetryDelay
        ) async {
            while isCurrent() {
                let isDone = await BackgroundTime.during("load Paykit Server accounts") { () async -> Bool in
                    // `reconcileWatchOnlyAccountTracking` logs each failure.
                    var isLoaded = false
                    do {
                        try await reconcile()
                        isLoaded = true
                    } catch {
                        guard isRejectedPaykitServerAccount(error) else {
                            guard isCurrent() else { return true }
                            Logger.info("Retrying Paykit Server accounts that failed to load")
                            return false
                        }
                        Logger.info("Skipped Paykit Server accounts the node rejects")
                    }
                    // The node may have been stopped or replaced while the accounts loaded.
                    guard isCurrent() else {
                        Logger.info("Skipped loading Paykit Server accounts: node stopped")
                        return true
                    }
                    if isLoaded {
                        Logger.info("Loaded Paykit Server accounts")
                    }
                    do {
                        try await sync()
                    } catch {
                        Logger.warn("Failed to sync wallet after loading Paykit Server accounts: \(error)")
                    }
                    return true
                }
                if isDone {
                    return
                }
                try? await Task.sleep(for: retryDelay)
            }
        }

        /// Whether ldk-node rejected a Paykit Server account's xpub for this seed, which no retry can fix.
        static func isRejectedPaykitServerAccount(_ error: Error) -> Bool {
            let underlying = (error as? AppError)?.underlyingError ?? error
            if case NodeError.InvalidSeedBytes = underlying {
                return true
            }
            if case WatchOnlyAccountError.invalidExtendedPublicKey = underlying {
                return true
            }
            return false
        }

        func reconcileWatchOnlyAccountTracking(
            records: [WatchOnlyAccountRecord],
            managedRecords: [WatchOnlyAccountRecord]
        ) async throws {
            guard let node else {
                throw AppError(serviceError: .nodeNotSetup)
            }
            let walletRecords = records.filter { $0.walletIndex == currentWalletIndex }
            let managedWalletRecords = managedRecords.filter { $0.walletIndex == currentWalletIndex }
            let desiredConfigs = try Self.watchOnlyAccountConfigs(records: walletRecords)

            let managedKeys = Set(managedWalletRecords.map { "\($0.addressType):\($0.accountIndex)" })
            let desiredKeys = Set(desiredConfigs.map { "\($0.addressType.stringValue):\($0.accountIndex)" })
            // The node may be stopped or replaced between hops; nothing more loads into it then, and the throw keeps the
            // pending unloads for the next node.
            do {
                try await ServiceQueue.background(.ldk) {
                    guard self.node === node else { throw AppError(serviceError: .nodeNotSetup) }
                    for trackedAccount in node.listOnchainWalletAccounts() {
                        let key = "\(trackedAccount.addressType.stringValue):\(trackedAccount.accountIndex)"
                        if managedKeys.contains(key), !desiredKeys.contains(key) {
                            try node.removeOnchainWalletAccount(
                                addressType: trackedAccount.addressType,
                                accountIndex: trackedAccount.accountIndex
                            )
                        }
                    }
                }
            } catch {
                Logger.error(error, context: "Failed to unload Paykit Server accounts")
                throw error
            }

            // Each account loads in its own LDK queue hop: one takes about 2 s, and sends must not wait behind all of them.
            // One account the node rejects must not keep the others from loading; a transient failure is rethrown ahead
            // of a rejected xpub so the caller retries it.
            var failures: [Error] = []
            for config in desiredConfigs {
                guard self.node === node else { throw AppError(serviceError: .nodeNotSetup) }
                do {
                    try await ServiceQueue.background(.ldk) {
                        guard self.node === node else { throw AppError(serviceError: .nodeNotSetup) }
                        let isTracked = node.listOnchainWalletAccounts().contains {
                            $0.addressType == config.addressType && $0.accountIndex == config.accountIndex
                        }
                        if !isTracked {
                            try node.addOnchainWalletAccount(
                                addressType: config.addressType,
                                accountIndex: config.accountIndex,
                                xpub: config.xpub
                            )
                        }
                        try node.onchainPayment().revealReceiveAddressesToAccount(
                            addressType: config.addressType,
                            accountIndex: config.accountIndex,
                            index: Self.watchOnlyAccountHighestPreRevealedAddressIndex
                        )
                    }
                } catch {
                    guard self.node === node else { throw error }
                    Logger.error(error, context: "Failed to load Paykit Server account \(config.accountIndex)")
                    failures.append(error)
                }
            }
            if let failure = Self.watchOnlyAccountLoadFailure(failures) {
                throw failure
            }
        }

        /// The failure to report for an account load: a transient one ahead of a rejected xpub, so the caller retries it.
        static func watchOnlyAccountLoadFailure(_ failures: [Error]) -> Error? {
            failures.first(where: { !isRejectedPaykitServerAccount($0) }) ?? failures.first
        }

        private static func watchOnlyAccountConfigs(records: [WatchOnlyAccountRecord]) throws -> [OnchainWalletAccountConfig] {
            try records.filter {
                ($0.setupState == .active || $0.setupState == .authorizing) && $0.isTrackingEnabled
            }.map { record in
                guard let addressType = LDKNode.AddressType.from(string: record.addressType) else {
                    throw WatchOnlyAccountError.invalidExtendedPublicKey
                }
                return OnchainWalletAccountConfig(
                    addressType: addressType,
                    accountIndex: record.accountIndex,
                    xpub: record.xpub
                )
            }
        }
    #endif

    func newAddress() async throws -> String {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            try node.onchainPayment().newAddress()
        }
    }

    func newAddressForType(_ addressType: LDKNode.AddressType) async throws -> String {
        let addressInfo = try await newAddressInfoForType(addressType)
        return addressInfo.address
    }

    struct AddressDerivationInfo {
        let address: String
        let index: UInt32
    }

    func newAddressInfoForType(
        _ addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> AddressDerivationInfo {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            guard isCurrent() else { throw CancellationError() }
            let addressInfo = try node.onchainPayment().newAddressInfoForType(addressType: addressType)
            return AddressDerivationInfo(address: addressInfo.address, index: addressInfo.index)
        }
    }

    func addressInfoForType(
        _ addressType: LDKNode.AddressType,
        keychain: LDKNode.KeychainKind = .external,
        atIndex index: UInt32
    ) async throws -> AddressDerivationInfo {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            let addressInfo = try node.onchainPayment().addressInfoForTypeAtIndex(addressType: addressType, keychain: keychain, index: index)
            return AddressDerivationInfo(address: addressInfo.address, index: addressInfo.index)
        }
    }

    func listOnchainWalletAccounts() async throws -> [LDKNode.OnchainWalletAccount] {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            node.listOnchainWalletAccounts()
        }
    }

    func addressInfosForType(
        _ addressType: LDKNode.AddressType,
        keychain: LDKNode.KeychainKind,
        startIndex: UInt32,
        count: UInt32,
        accountIndex: UInt32 = 0
    ) async throws -> [AddressDerivationInfo] {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            try node.onchainPayment()
                .addressInfosForAccount(
                    addressType: addressType, accountIndex: accountIndex, keychain: keychain, startIndex: startIndex, count: count
                )
                .map { AddressDerivationInfo(address: $0.address, index: $0.index) }
        }
    }

    func revealReceiveAddresses(
        to receiveIndex: UInt32, forType addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        try await ServiceQueue.background(.ldk) {
            guard isCurrent() else { throw CancellationError() }
            try node.onchainPayment().revealReceiveAddressesTo(addressType: addressType, index: receiveIndex)
        }
    }

    /// `isPaykitEndpoint` marks the amountless invoice published as a Paykit Lightning endpoint, which contacts pay any
    /// amount: it goes to the channel-free rail unless the channels' inbound covers `paykitEndpointNodeInboundSats`.
    func receive(amountSats: UInt64? = nil, description: String, expirySecs: UInt32 = 3600, isPaykitEndpoint: Bool = false) async throws -> String {
        try await receiveMsats(
            amountMsats: amountSats.map { $0 * 1000 },
            description: description,
            expirySecs: expirySecs,
            isPaykitEndpoint: isPaykitEndpoint
        )
    }

    private let railInvoicesLock = NSLock()
    private var railInvoices: Set<String> = []

    private func noteRailInvoice(_ invoice: String) {
        railInvoicesLock.withLock { _ = railInvoices.insert(invoice.lowercased()) }
    }

    /// Whether the channel-free rail made `invoice` since the app started, so it can be paid while the node is down.
    func isRailInvoice(_ invoice: String) -> Bool {
        railInvoicesLock.withLock { railInvoices.contains(invoice.lowercased()) }
    }

    func receiveMsats(
        amountMsats: UInt64? = nil,
        description: String,
        expirySecs: UInt32 = 3600,
        isPaykitEndpoint: Bool = false
    ) async throws -> String {
        if let rail = channelFreeRail {
            // Kept by contacts for weeks, so it goes by what the channels hold now, not at the last sync.
            if isPaykitEndpoint {
                await refreshCache()
            }
            // Judged on the amount rounded up, so channels that can't take the last part of a sat don't get it.
            let railTakes = await shouldReceiveWithRail(rail, amountSats: amountMsats.map { ($0 + 999) / 1000 }, isPaykitEndpoint: isPaykitEndpoint)
            switch Self.receiveRoute(amountMsats: amountMsats, railTakes: railTakes) {
            case let .rail(amountSats):
                let invoice = try await rail.receive(amountSats: amountSats, description: description, expirySecs: expirySecs)
                noteRailInvoice(invoice)
                return invoice
            case .refused:
                throw AppError(
                    message: t("other__lnurl_withdr_error_no_capacity"),
                    debugMessage: "Spark invoices are whole sats, and no channel can receive \(amountMsats ?? 0) msat"
                )
            case .node:
                break
            }
        }
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        let bolt11 = try await ServiceQueue.background(.ldk) {
            if let amountMsats {
                try node
                    .bolt11Payment()
                    .receive(
                        amountMsat: amountMsats,
                        description: Bolt11InvoiceDescription.direct(description: description),
                        expirySecs: expirySecs
                    )
            } else {
                try node
                    .bolt11Payment()
                    .receiveVariableAmount(
                        description: Bolt11InvoiceDescription.direct(description: description),
                        expirySecs: expirySecs
                    )
            }
        }

        return bolt11.description
    }

    enum ReceiveRoute: Equatable {
        case rail(amountSats: UInt64?)
        case node
        /// Neither rail can receive the exact amount.
        case refused
    }

    /// Where an invoice for `amountMsats` is made, given whether the channel-free rail takes it. The rail's invoices
    /// are whole sats, so an amount with a part of a sat goes to the channels, or is refused when they can't take it,
    /// rather than invoicing less than asked.
    static func receiveRoute(amountMsats: UInt64?, railTakes: Bool) -> ReceiveRoute {
        guard railTakes else { return .node }
        guard let amountMsats, amountMsats > 0 else { return .rail(amountSats: nil) }
        return amountMsats % 1000 == 0 ? .rail(amountSats: amountMsats / 1000) : .refused
    }

    /// What route hints call the node's channels; nil while the node isn't running, as its channels aren't read yet.
    @MainActor
    func runningNodesChannelIds() -> Set<UInt64>? {
        guard node != nil, status?.isRunning == true, let channels else { return nil }
        return Set(channels.flatMap { [$0.shortChannelId, $0.inboundScidAlias] }.compactMap(\.self))
    }

    /// Whether a public Paykit invoice made now goes to the channel-free rail (`paykitEndpointGoesToRail(isNodeRunning:...)`).
    @MainActor
    func paykitEndpointGoesToRail() -> Bool? {
        let isNodeRunning = node != nil && status?.isRunning == true
        let readyChannels = isNodeRunning ? (channels ?? []).filter(\.isChannelReady) : []
        let inboundSats: UInt64? = readyChannels.isEmpty ? nil : readyChannels.map(\.inboundCapacityMsat).reduce(0, +) / 1000
        return Self.paykitEndpointGoesToRail(
            isNodeRunning: isNodeRunning, isRailReady: channelFreeRail?.isReady == true, readyInboundSats: inboundSats
        )
    }

    /// Nil while it can't be judged, which keeps the published invoice: before the node runs, as its channels aren't read
    /// yet, and while the rail isn't ready or its state isn't known, as when the node starts before Spark connects.
    /// Channels with `paykitEndpointNodeInboundSats` of ready inbound take it whatever Spark's state.
    static func paykitEndpointGoesToRail(isNodeRunning: Bool, isRailReady: Bool, readyInboundSats: UInt64?) -> Bool? {
        guard isNodeRunning else { return nil }
        if let readyInboundSats, readyInboundSats >= paykitEndpointNodeInboundSats {
            return false
        }
        guard isRailReady else { return nil }
        return receivesOnRail(amountSats: nil, readyInboundSats: readyInboundSats, isPaykitEndpoint: true)
    }

    /// Receives on the channel-free rail when no ready channel has the inbound capacity for the amount.
    @MainActor
    private func shouldReceiveWithRail(_ rail: ChannelFreeLightningRail, amountSats: UInt64?, isPaykitEndpoint: Bool) -> Bool {
        guard rail.isReady else { return false }
        // Before the node runs its channels can't take an invoice, so the rail takes it whenever it can.
        let isNodeRunning = node != nil && status?.isRunning == true
        let readyChannels = isNodeRunning ? (channels ?? []).filter(\.isChannelReady) : []
        let inboundSats: UInt64? = readyChannels.isEmpty ? nil : readyChannels.map(\.inboundCapacityMsat).reduce(0, +) / 1000
        return Self.receivesOnRail(amountSats: amountSats, readyInboundSats: inboundSats, isPaykitEndpoint: isPaykitEndpoint)
    }

    /// Below this channel inbound, a contact's amountless Paykit invoice goes to the channel-free rail, so a small
    /// channel can't cap what contacts can pay.
    static let paykitEndpointNodeInboundSats: UInt64 = 1_000_000

    /// Whether a ready channel-free rail takes an invoice, given the ready channels' total inbound (nil without any).
    /// An amount the channels can't receive goes to the rail; an amountless invoice does only when no channel can
    /// receive at all, except a Paykit endpoint, which does below `paykitEndpointNodeInboundSats`.
    static func receivesOnRail(amountSats: UInt64?, readyInboundSats: UInt64?, isPaykitEndpoint: Bool) -> Bool {
        guard let inboundSats = readyInboundSats else { return true }
        guard let amountSats, amountSats > 0 else {
            return isPaykitEndpoint ? inboundSats < paykitEndpointNodeInboundSats : inboundSats == 0
        }
        return amountSats > inboundSats
    }

    @MainActor
    private func covers(_ rail: ChannelFreeLightningRail, bolt11: String, sats: UInt64?) -> Bool {
        guard rail.isReady, let amountSats = Self.paymentAmountSats(bolt11: bolt11, sats: sats) else { return false }
        return rail.sendableSats >= amountSats
    }

    /// Pays on the channel-free rail when no channel has the outbound capacity and the rail's balance covers the amount.
    @MainActor
    private func shouldPayWithRail(_ rail: ChannelFreeLightningRail, bolt11: String, sats: UInt64?) -> Bool {
        guard rail.isReady, let amountSats = Self.paymentAmountSats(bolt11: bolt11, sats: sats) else { return false }
        return !canSendWithChannels(amountSats: amountSats) && rail.sendableSats >= amountSats
    }

    static func paymentAmountSats(bolt11: String, sats: UInt64?) -> UInt64? {
        sats ?? (try? Bolt11Invoice.fromStr(invoiceStr: bolt11).amountMilliSatoshis()).flatMap { $0 }.map { $0 / 1000 }
    }

    /// LDK's routing fee limit when a caller sets none, 1% + 50 sats, so a send over the rail is capped the same way.
    /// The routing fee a Lightning send may pay when its caller sets no limit: 1% of the amount plus 50 sats.
    static func defaultMaxFeeSats(amountSats: UInt64) -> UInt64 {
        amountSats / 100 + 50
    }

    /// Checks if we have the correct outbound capacity to send the amount
    /// - Parameter amountSats: Amount to send in satoshis
    /// - Returns: True if we can send the amount
    /// Note: Uses cached channels for fast, non-blocking checks
    @MainActor
    func canSend(amountSats: UInt64) -> Bool {
        // An amountless invoice still needs funds on Spark, as the channels need capacity above the amount.
        if let rail = channelFreeRail, rail.isReady, rail.sendableSats >= max(1, amountSats), !canSendWithChannels(amountSats: amountSats) {
            return true
        }
        return canSendWithChannels(amountSats: amountSats)
    }

    /// As `canSend`, for a payment nobody looks at: where no channel covers it, Spark must also have listed its payments.
    /// It refuses to pay before that, and a refused automatic payment becomes the user's to make.
    @MainActor
    func canSendAtOnce(amountSats: UInt64) -> Bool {
        if let sendable = channelFreeRail?.readySendableSats, sendable >= max(1, amountSats) {
            return true
        }
        return canSendWithChannels(amountSats: amountSats)
    }

    @MainActor
    private func canSendWithChannels(amountSats: UInt64) -> Bool {
        guard let channels, channels.contains(where: \.isUsable) else {
            return false
        }

        guard Self.channelsCover(amountSats: amountSats, channels: channels) else {
            Logger.warn(
                "canSend: insufficient capacity: \(Self.outboundSats(channels.filter(\.isUsable))) < \(amountSats)", context: "LightningService"
            )
            return false
        }

        return true
    }

    nonisolated static func channelsCover(amountSats: UInt64, channels: [ChannelDetails]) -> Bool {
        outboundSats(channels.filter(\.isUsable)) > amountSats
    }

    /// What `channels` can send, which each also tells while its peer is offline.
    nonisolated static func outboundSats(_ channels: [ChannelDetails]) -> UInt64 {
        channels.map(\.nextOutboundHtlcLimitMsat).reduce(0, +) / 1000
    }

    private static func convertVByteToKwu(satsPerVByte: UInt32) -> FeeRate {
        // 1 vbyte = 4 weight units, so 1 sats/vbyte = 250 sats/kwu
        let satPerKwu = UInt64(satsPerVByte) * 250
        // Ensure we're above the minimum relay fee
        return .fromSatPerKwu(satKwu: max(satPerKwu, 253)) // FEERATE_FLOOR_SATS_PER_KW is 253 in LDK
    }

    func send(
        address: String,
        sats: UInt64,
        satsPerVbyte: UInt32,
        utxosToSpend: [SpendableUtxo]? = nil,
        isMaxAmount: Bool = false,
        expectedWalletIndex: Int? = nil,
        expectedNode: AnyObject? = nil,
        beforeSubmission: @escaping () throws -> Void = {}
    ) async throws -> OnchainSendResult {
        guard let node else {
            throw NodeError.NotRunning(message: "Node not set up")
        }

        Logger.info("Sending \(sats) sats to \(address) with fee rate \(satsPerVbyte) sats/vbyte (isMaxAmount: \(isMaxAmount))")
        try await Self.waitForWalletSync()

        do {
            return try await ServiceQueue.background(.ldk, wrapErrors: false) {
                if let expectedWalletIndex {
                    guard self.currentWalletIndex == expectedWalletIndex, self.node === node, expectedNode === node else {
                        throw NodeError.NotRunning(message: "Wallet or node changed before on-chain dispatch")
                    }
                }
                try beforeSubmission()
                if isMaxAmount {
                    return try node.onchainPayment().sendAllToAddressWithBroadcastResult(
                        address: address,
                        retainReserves: true,
                        feeRate: Self.convertVByteToKwu(satsPerVByte: satsPerVbyte)
                    )
                } else {
                    return try node.onchainPayment().sendToAddressWithBroadcastResult(
                        address: address,
                        amountSats: sats,
                        feeRate: Self.convertVByteToKwu(satsPerVByte: satsPerVbyte),
                        utxosToSpend: utxosToSpend
                    )
                }
            }
        } catch {
            dumpLdkLogs()
            throw error
        }
    }

    /// Returns the hash of an invoice an earlier send already paid without sending it again. A Spark send of the invoice in
    /// doubt goes out again under its own key unless `retriesSendInDoubt` is false, which refuses this one as a duplicate.
    /// `onAdmitted` runs only for a send that goes out itself, with its rail right before it is submitted; one that throws
    /// there sends nothing. `sparkOnly` sends over Spark or not at all, and without waiting for a node that isn't running:
    /// the node's payments are then judged by the hashes kept of them. While the node isn't running, a send that Spark
    /// alone pays is such a one also where the caller doesn't say so.
    func send(
        bolt11: String,
        sats: UInt64? = nil,
        params: RouteParametersConfig? = nil,
        sparkOnly: Bool = false,
        retriesSendInDoubt: Bool = true,
        recheckBeforeSubmission: @escaping () async throws -> Void = {},
        beforeSubmission: @escaping () throws -> Void = {},
        onAdmitted: @escaping (LightningPaymentRail) throws -> Void = { _ in }
    ) async throws -> PaymentHash {
        let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11)
        let paymentHash = invoice.map { String($0.paymentHash()) }
        let expiresAt = invoice.map(Self.expiresAt)
        // Read before the checks, so a send on the other rail admitted after them refuses this one at submission.
        let mark = attemptMark
        // Read once, and before the kept hashes. One that starts meanwhile is refused at submission if it sent the invoice.
        let isNodeRunning = isRunning
        var sparkOnly = sparkOnly
        var spark: ChannelFreeLightningRail?
        if let rail = channelFreeRail {
            if sparkOnly {
                spark = await covers(rail, bolt11: bolt11, sats: sats) ? rail : nil
            } else if !isNodeRunning, try await sparkPaysWithoutNode(bolt11, sats), await covers(rail, bolt11: bolt11, sats: sats) {
                // Only once Spark covers it, so this never refuses a send that could wait for the node.
                sparkOnly = true
                spark = rail
            } else if await shouldPayWithRail(rail, bolt11: bolt11, sats: sats) {
                spark = rail
            }
        }
        if sparkOnly, spark == nil {
            throw ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"))
        }
        let asksNode = !sparkOnly || isNodeRunning
        Logger.info(
            "Sending over \(spark == nil ? "the node" : asksNode ? "Spark, after the node's list" : "Spark, without the node")",
            context: "LightningService"
        )
        if let rail = spark {
            // LDK refuses its own repeats; Spark doesn't, so a Spark send checks both rails.
            if let paid = try await settledEarlierAttempt(
                paymentHash: paymentHash,
                on: [.ldk, .channelFree],
                bolt11: bolt11,
                sats: sats,
                invoiceCreatedAt: invoice?.secondsSinceEpoch(),
                invoiceExpiresAt: expiresAt,
                sendsOverRail: true,
                retriesSendInDoubt: retriesSendInDoubt,
                asksNode: asksNode
            ) {
                return paid
            }
            guard beginRailSend(paymentHash: paymentHash) else { throw Self.pendingDuplicate(paymentHash: paymentHash) }
            var isRailSendEnded = false
            defer {
                if !isRailSendEnded {
                    endRailSend(paymentHash: paymentHash)
                }
            }
            // Read before Spark keeps this send's own. No other send of the invoice starts meanwhile.
            let previousNumber = paymentHash.map { rail.latestSendNumber(paymentHash: $0) } ?? -1
            var isRefusedAtAdmission = false
            var didRecordAttempt = false
            do {
                return try await rail.send(
                    bolt11: bolt11,
                    sats: sats,
                    // Spark takes no route parameters, so it checks a caller's routing fee cap against the quote it sends.
                    maxFeeSats: params?.maxTotalRoutingFeeMsat.map { $0 / 1000 }
                        ?? Self.paymentAmountSats(bolt11: bolt11, sats: sats).map(Self.defaultMaxFeeSats),
                    recheckBeforeSubmission: recheckBeforeSubmission,
                    beforeSubmission: { [weak self] in
                        try beforeSubmission()
                        // Spark checks again before it retries the same attempt, which is already admitted. The node may have
                        // listed a send of the invoice since.
                        guard !didRecordAttempt else {
                            try self?.refuseKeptLdkAttempt(paymentHash: paymentHash, asksNode: asksNode)
                            return
                        }
                        do {
                            try self?.admitSend(paymentHash: paymentHash, on: .channelFree, since: mark, asksNode: asksNode)
                        } catch {
                            isRefusedAtAdmission = true
                            throw error
                        }
                        try onAdmitted(.channelFree)
                        // Noted once admitted, so a refused attempt never takes the place of the one that went out.
                        self?.noteAttempt(on: .channelFree, bolt11: bolt11)
                        self?.recordRailAttempt(paymentHash: paymentHash, expiresAt: expiresAt)
                        didRecordAttempt = true
                        // Kept until Spark settles the attempt, so no retry of the invoice starts meanwhile, also after a
                        // relaunch.
                        if let paymentHash {
                            self?.markRailSendUncertain(paymentHash: paymentHash, after: previousNumber, since: mark)
                        }
                    }
                )
            } catch let refusal as ChannelFreeRailSendRefused {
                // Nothing left the wallet. Refused before submission, this send recorded nothing, so another send's
                // attempt and hold of the invoice stay.
                if let paymentHash, didRecordAttempt {
                    endRailSendUncertainty(paymentHash: paymentHash)
                    releaseRailAttempt(paymentHash: paymentHash, unlessInFlight: false)
                }
                try throwPendingIfInDoubt(paymentHash: paymentHash)
                throw Self.refusal(refusal, underFeeLimitMsat: params?.maxTotalRoutingFeeMsat)
            } catch where isRefusedAtAdmission {
                // Nothing of this send left. Refused for a Spark send recorded since the checks, its caller gets that
                // send's outcome, as it may miss its completion.
                guard let paymentHash, eventCallbackLock.withLock({
                    attemptsRecorded(since: mark.records, key: Self.railAttemptsKey).contains(paymentHash.lowercased())
                }) else { throw error }
                endRailSend(paymentHash: paymentHash)
                isRailSendEnded = true
                guard let paid = try await settledRecordedRailSend(paymentHash: paymentHash, since: mark) else { throw error }
                return paid
            } catch {
                // A send that failed once submitted may still go out, so its outcome waits for a later sync. One that
                // failed before it recorded its attempt never reached Spark.
                if let paymentHash, didRecordAttempt {
                    markRailSendUncertain(paymentHash: paymentHash, after: previousNumber, since: mark)
                } else {
                    try throwPendingIfInDoubt(paymentHash: paymentHash)
                }
                throw error
            }
        }
        // The node's list is read first where an earlier send over it is unclear, as it can show that one by now.
        let isUnclear = paymentHash.map { unsavedLdkSends.contains($0.lowercased()) } == true
        do {
            if let paid = try await settledEarlierAttempt(
                paymentHash: paymentHash,
                on: isUnclear ? [.ldk, .channelFree] : [.channelFree],
                bolt11: bolt11,
                sats: sats,
                invoiceCreatedAt: invoice?.secondsSinceEpoch(),
                invoiceExpiresAt: expiresAt
            ) {
                return paid
            }
        } catch let refusal as ChannelFreeRailSendRefused where refusal.isRestoredInvoiceUnverified {
            // The node would refuse a repeat of a send of its own that may still be paid.
            guard let paymentHash, await nodeMayStillPay(paymentHash: paymentHash) else { throw refusal }
            throw Self.pendingDuplicate(paymentHash: paymentHash)
        }
        guard let nodeSend else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        Logger.info("Paying bolt11: \(bolt11)")

        let sendKey = paymentHash?.lowercased()
        // Only an admitted send is counted in flight, so a refused one must not end another's.
        var isAdmitted = false
        // Whether no earlier send of the invoice over the node was kept.
        var isFirst = false
        defer {
            if isAdmitted {
                endLdkSend(paymentHash: sendKey)
            }
        }
        // After this send's last await before the queue, so a refusal since the caller's checks leaves nothing recorded.
        try await recheckBeforeSubmission()
        do {
            return try await Self.submitPayment(beforeSubmission: { [weak self] in
                try beforeSubmission()
                guard let self else { return }
                try admitSend(paymentHash: sendKey, on: .ldk, since: mark)
                isAdmitted = true
                try onAdmitted(.ldk)
                noteAttempt(on: .ldk, bolt11: bolt11)
                if let paymentHash {
                    isFirst = !hasLdkAttempt(paymentHash: paymentHash)
                }
                recordLdkAttempt(paymentHash: paymentHash, expiresAt: expiresAt)
            }) { [self] in
                try keepingUnclearSend(paymentHash: paymentHash, isFirst: isFirst) { try nodeSend(bolt11, sats, params) }
            }
        } catch {
            dumpLdkLogs()
            dumpNetworkGraphInfo(bolt11: bolt11)
            // The node refuses this wallet's own invoice as a duplicate too, and sent nothing of it.
            if isFirst, let paymentHash, case .DuplicatePayment = ((error as? AppError)?.underlyingError ?? error) as? NodeError,
               await isListedOnlyAsReceived(paymentHash: paymentHash)
            {
                dropLdkAttempt(paymentHash: paymentHash)
            }
            throw error
        }
    }

    /// The node's own send of an invoice, nil without a node; tests replace it, as they run without one.
    var nodeSend: NodeSend? {
        get {
            replacedNodeSend.withLockUnchecked { $0 } ?? node.map { node in
                { bolt11, sats, params in
                    if let sats {
                        try node.bolt11Payment().sendUsingAmount(
                            invoice: .fromStr(invoiceStr: bolt11), amountMsat: sats * 1000, routeParameters: params
                        )
                    } else {
                        try node.bolt11Payment().send(invoice: .fromStr(invoiceStr: bolt11), routeParameters: params)
                    }
                }
            }
        }
        set { replacedNodeSend.withLockUnchecked { $0 = newValue } }
    }

    typealias NodeSend = (_ bolt11: String, _ sats: UInt64?, _ params: RouteParametersConfig?) throws -> PaymentHash
    private let replacedNodeSend = OSAllocatedUnfairLock<NodeSend?>(uncheckedState: nil)

    /// The node's payment list; tests replace it, as they run without a node.
    var nodePayments: () async -> [PaymentDetails]? {
        get { replacedNodePayments.withLockUnchecked { $0 } ?? { [unowned self] in await listPayments() } }
        set { replacedNodePayments.withLockUnchecked { $0 = newValue } }
    }

    private let replacedNodePayments = OSAllocatedUnfairLock<(() async -> [PaymentDetails]?)?>(uncheckedState: nil)

    /// Whether this build runs the channel-free rail, so a rail that isn't connected may still hold payments; the app
    /// sets it, as extensions build this service without the rail.
    @LockedHook var channelFreeRailSupported: @Sendable () async -> Bool = { false }

    /// Whether Spark alone pays an ordinary send of `bolt11`, which then needn't wait for a node that isn't running. Throws
    /// when the send was cancelled meanwhile. The app sets it, as what tells isn't part of the other targets that have this
    /// class.
    @LockedHook var sparkPaysWithoutNode: @MainActor @Sendable (_ bolt11: String, _ sats: UInt64?) async throws -> Bool = { _, _ in false }

    /// The lowercased payment hashes of the invoices QuickPay has yet to settle. The app sets it, as QuickPay isn't part of the
    /// other targets that have this class. Never asked under `eventCallbackLock`, as QuickPay asks this class under its own lock.
    @LockedHook var openQuickPayHashes: @Sendable () -> Set<String> = { [] }

    /// Payment hashes sent over the rail, kept across launches: while the rail can't list its payments, only these may
    /// have an attempt there that a node payment would repeat.
    var railAttemptsStore: UserDefaults = .standard
    /// How many channels the node last published for this wallet, nil before it first did on this install.
    var storedChannelCount: () -> Int? = { UserDefaults.standard.object(forKey: "channelCount") as? Int }

    /// Saved as soon as the node's channels are read, so a new channel still counts after the app was killed.
    @MainActor
    func keepChannelCount(_ count: Int, readAfterWipes wipes: Int) {
        guard wipes == wipeCount else { return }
        UserDefaults.standard.set(count, forKey: "channelCount")
    }

    /// The clock a trim checks invoice expiries against; tests set it.
    var now: () -> Date = Date.init
    private static let railAttemptsKey = "channelFreeRailAttemptedPaymentHashes"
    /// Rail sends Spark hasn't settled yet, from submission until Spark reports or lists their attempt succeeded or failed,
    /// or their invoice expired, by hash, with the time they were submitted in seconds since 1970. No other
    /// send of the invoice starts meanwhile. Kept across launches, as Spark may still resume one after a relaunch.
    private static let uncertainRailSendsKey = "channelFreeRailUncertainSendFailedAt"
    /// By payment hash, the number of the latest attempt kept before each held rail send started.
    private static let uncertainRailSendsAfterKey = "channelFreeRailUncertainSendAfter"
    /// No send starts after its invoice expires, and one settles within its HTLC timeout, which LDK caps at 1008
    /// blocks (about a week). Spark's routes are shorter, so twice that cap leaves room for slow blocks.
    private static let unlistedAttemptSettleSeconds = 14 * 24 * 60 * 60

    /// Payment hashes sent over the node, kept across launches: while the node can't list its payments (stopped or not
    /// started yet), only these may have an attempt there that a Spark payment would repeat.
    private static let ldkAttemptsKey = "ldkAttemptedPaymentHashes"
    /// Set once the node's own list has filled `ldkAttemptsKey`, as node payments made before it was kept carry no hash
    /// there. Until then an unlistable node refuses every Spark payment.
    static let ldkAttemptsSeededKey = "ldkAttemptedPaymentHashesSeeded"
    /// When, in seconds, the last node listing was read, which left every pending and paid send of the node kept; no value
    /// before one was.
    static let ldkAttemptsListedAtKey = "ldkAttemptedPaymentHashesListedAt"
    /// The hashes in `ldkAttemptsKey` with a send the node may have handed out without saving it, so a failure it lists can be
    /// another send's.
    private static let unsavedLdkSendsKey = "ldkUncertainPaymentHashes"
    /// How far before the last listing a send may have changed and still be added by the next one.
    private static let ldkAttemptsListingOverlapSeconds = 86400
    /// When the wallet was restored, in seconds since 1970, until Spark lists its sends after a sync since. No backup
    /// keeps `railAttemptsKey`, so that listing fills it, and the sends Spark listed hold the node after a relaunch.
    static let sparkHistoryUnseededSinceKey = "sparkHistoryUnseededSince"

    /// Called as a wallet is restored, before the node or Spark starts. A backup of the device brings the preferences without
    /// the wallet, so what they say of the node's sends, channels and balance may be out of date: all are unknown until it lists
    /// and publishes them again. The kept hashes stay, as they only hold more.
    func markSparkHistoryUnseeded() {
        let since = Int(now().timeIntervalSince1970)
        UserDefaults.standard.removeObject(forKey: "channelCount")
        // The key, not `WalletViewModel`, which the other targets that compile this file don't have.
        UserDefaults.standard.removeObject(forKey: "satsWithoutSpark")
        UserDefaults.standard.removeObject(forKey: Self.lastSparkMoveKey)
        UserDefaults.standard.removeObject(forKey: Self.sparkMoveBeforeBalancesKey)
        eventCallbackLock.withLock {
            railAttemptsStore.removeObject(forKey: Self.ldkAttemptsSeededKey)
            railAttemptsStore.removeObject(forKey: Self.ldkAttemptsListedAtKey)
            railAttemptsStore.set(since, forKey: Self.sparkHistoryUnseededSinceKey)
            railAttemptsStore.set(since, forKey: Self.sparkRestoredAtKey)
        }
    }

    /// When the wallet was restored, in seconds since 1970. Spark can report a sync while its payment history failed to
    /// sync, so its list can lack a send it made before then, and a still-valid invoice created before it that Spark
    /// hasn't listed as pending or paid is refused on either rail until it expires, unless Spark's operators show no
    /// live or paid send of it.
    static let sparkRestoredAtKey = "sparkRestoredAt"

    var sparkRestoredAt: Int? {
        eventCallbackLock.withLock { railAttemptsStore.object(forKey: Self.sparkRestoredAtKey) as? Int }
    }

    /// Called when a restore fails before the wallet exists, so nothing stays held for it.
    func clearSparkRestore() {
        clearSparkHistoryUnseeded()
        eventCallbackLock.withLock { railAttemptsStore.removeObject(forKey: Self.sparkRestoredAtKey) }
    }

    func clearSparkHistoryUnseeded() {
        eventCallbackLock.withLock { railAttemptsStore.removeObject(forKey: Self.sparkHistoryUnseededSinceKey) }
    }

    var sparkHistoryUnseededSince: Int? {
        eventCallbackLock.withLock { railAttemptsStore.object(forKey: Self.sparkHistoryUnseededSinceKey) as? Int }
    }

    /// Whether this restored wallet hasn't read Spark's own list since, so nothing here shows what Spark paid before.
    /// Never for a wallet that runs no Spark.
    func isSparkHistoryUnread() async -> Bool {
        guard sparkHistoryUnseededSince != nil else { return false }
        return await channelFreeRailSupported()
    }

    /// Whether Spark's list can lack payments this wallet made before it was restored, for good: Spark also reports a sync
    /// whose payment history failed, and tells the app nothing that sets the two apart. Never for a wallet that runs no
    /// Spark.
    func mayLackSparkPayments() async -> Bool {
        guard sparkRestoredAt != nil else { return false }
        return await channelFreeRailSupported()
    }

    /// Reads Spark's sends after its sync, which keeps the ones made before a restore in `railAttemptsKey`.
    func listRailSendsIfUnseeded() async {
        guard sparkHistoryUnseededSince != nil else { return }
        _ = try? await channelFreeRailPayments()
    }

    /// `expiresAt` is the invoice's expiry in seconds since 1970, kept beside each key's hashes.
    func recordRailAttempt(paymentHash: String?, expiresAt: Int? = nil) {
        recordAttempt(paymentHash: paymentHash, expiresAt: expiresAt, key: Self.railAttemptsKey)
    }

    func recordLdkAttempt(paymentHash: String?, expiresAt: Int? = nil) {
        recordAttempt(paymentHash: paymentHash, expiresAt: expiresAt, key: Self.ldkAttemptsKey)
    }

    private static func expiriesKey(_ key: String) -> String {
        key + "Expiries"
    }

    /// Callers hold `eventCallbackLock`.
    private func attemptExpiries(key: String) -> [String: Int] {
        railAttemptsStore.dictionary(forKey: Self.expiriesKey(key)) as? [String: Int] ?? [:]
    }

    /// A later expiry that is already kept stays.
    private func recordAttempt(paymentHash: String?, expiresAt: Int?, key: String) {
        guard let paymentHash = paymentHash?.lowercased() else { return }
        eventCallbackLock.withLock {
            var hashes = railAttemptsStore.stringArray(forKey: key) ?? []
            hashes.removeAll { $0 == paymentHash }
            hashes.append(paymentHash)
            railAttemptsStore.set(hashes, forKey: key)
            attemptRecords += 1
            attemptRecordedAt[key, default: [:]][paymentHash] = attemptRecords
            guard let expiresAt else { return }
            var expiries = attemptExpiries(key: key)
            expiries[paymentHash] = max(expiresAt, expiries[paymentHash] ?? expiresAt)
            railAttemptsStore.set(expiries, forKey: Self.expiriesKey(key))
        }
    }

    /// Drops the hashes a listing showed as `failed` only, or as `paid` with an expired invoice, and ones it didn't show
    /// (`listed` is every hash it shows) whose invoice expired past `unlistedAttemptSettleSeconds`. A hash whose payment
    /// may still be pending (`live`) keeps holding the other rail, as does one whose invoice can still be paid, or whose
    /// expiry isn't known (kept before expiries were, or whose invoice can't be parsed). A paid one also stays until QuickPay
    /// has settled its invoice (`openQuickPays`). Callers hold `eventCallbackLock`.
    private func trimSettledAttempts(
        paid: Set<String>, failed: Set<String>, listed: Set<String>, live: Set<String>, openQuickPays: Set<String>, key: String
    ) {
        guard let hashes = railAttemptsStore.stringArray(forKey: key) else { return }
        let expiries = attemptExpiries(key: key)
        let nowSeconds = Int(now().timeIntervalSince1970)
        // Against now minus the window, as an invoice that never expires is kept at Int.max.
        let isExpired = { (hash: String, settleSeconds: Int) in expiries[hash].map { $0 <= nowSeconds - settleSeconds } == true }
        let live = key == Self.railAttemptsKey ? live.union(uncertainRailSendFailedAt().keys) : live
        let paid = paid.subtracting(openQuickPays)
        let kept = hashes.filter { hash in
            live.contains(hash) || !(failed.contains(hash) || paid.contains(hash) && isExpired(hash, 0)
                || !listed.contains(hash) && isExpired(hash, Self.unlistedAttemptSettleSeconds))
        }
        guard kept.count < hashes.count else { return }
        let keptSet = Set(kept)
        railAttemptsStore.set(kept, forKey: key)
        // A held send can be left without its hash, and ends only by its expiry.
        railAttemptsStore.set(expiries.filter { keptSet.contains($0.key) || live.contains($0.key) }, forKey: Self.expiriesKey(key))
        attemptRecordedAt[key] = attemptRecordedAt[key]?.filter { keptSet.contains($0.key) }
    }

    /// Called once the rail reports the attempt failed or lists none, so a channel retry isn't held while it can't list.
    /// With `unlessInFlight`, skipped while a rail send of the invoice is in flight, as that retry holds it again.
    /// With `since`, skipped too when the hash was in flight when `attemptMark` was read, or recorded after it, as a
    /// retry that ended or was recorded while a listing was read holds it again.
    func releaseRailAttempt(paymentHash: String, unlessInFlight: Bool = true, since mark: AttemptMark? = nil) {
        let hash = paymentHash.lowercased()
        eventCallbackLock.withLock {
            guard !unlessInFlight || !railSendsInFlight.contains(hash) else { return }
            // Reported paid, so the failure is an earlier attempt's.
            guard reportedPaidFees[hash] == nil else { return }
            // A send whose outcome is unknown may still go out, whatever an earlier attempt's state.
            guard uncertainRailSendFailedAt()[hash] == nil else { return }
            if let mark, attemptsLive(since: mark, key: Self.railAttemptsKey).contains(hash) {
                return
            }
            removeAttempt(paymentHash: hash, key: Self.railAttemptsKey)
        }
    }

    /// The attempts recorded so far and the sends in flight, read before a listing so a trim or release from it skips
    /// the retries recorded since, and the ones in flight then that ended while it was read.
    var attemptMark: AttemptMark {
        eventCallbackLock.withLock {
            AttemptMark(records: attemptRecords, wipes: ldkWipes, railInFlight: railSendsInFlight, ldkInFlight: Set(ldkSendsInFlight.keys))
        }
    }

    /// Skipped when a node send of the invoice is in flight, or was recorded since `mark`, as that send holds it again.
    private func releaseLdkAttempt(paymentHash: String, since mark: AttemptMark) {
        let hash = paymentHash.lowercased()
        eventCallbackLock.withLock {
            guard !attemptsLive(since: mark, key: Self.ldkAttemptsKey).contains(hash) else { return }
            removeAttempt(paymentHash: hash, key: Self.ldkAttemptsKey)
        }
    }

    /// Callers hold `eventCallbackLock`.
    private func removeAttempt(paymentHash hash: String, key: String) {
        removeAttempts([hash], key: key)
    }

    /// Callers hold `eventCallbackLock`.
    private func removeAttempts(_ removed: Set<String>, key: String) {
        guard var hashes = railAttemptsStore.stringArray(forKey: key), hashes.contains(where: removed.contains) else { return }
        hashes.removeAll { removed.contains($0) }
        railAttemptsStore.set(hashes, forKey: key)
        railAttemptsStore.set(attemptExpiries(key: key).filter { !removed.contains($0.key) }, forKey: Self.expiriesKey(key))
        removed.forEach { attemptRecordedAt[key]?[$0] = nil }
    }

    /// The hashes recorded under `key` after `attemptRecords` read `records`. Callers hold `eventCallbackLock`.
    private func attemptsRecorded(since records: Int, key: String) -> Set<String> {
        Set((attemptRecordedAt[key] ?? [:]).filter { $0.value > records }.keys)
    }

    /// The hashes under `key` that may still be pending since `mark`: in flight now or then, or recorded after it.
    /// Callers hold `eventCallbackLock`.
    private func attemptsLive(since mark: AttemptMark, key: String) -> Set<String> {
        let inFlight = key == Self.railAttemptsKey ? railSendsInFlight.union(mark.railInFlight) : mark.ldkInFlight.union(ldkSendsInFlight.keys)
        return inFlight.union(attemptsRecorded(since: mark.records, key: key))
    }

    /// Whether a send of `paymentHash` over Spark is kept.
    func hasRailAttempt(paymentHash: String) -> Bool {
        hasAttempt(paymentHash: paymentHash, key: Self.railAttemptsKey)
    }

    /// Whether a send of `paymentHash` over the node is kept.
    func hasLdkAttempt(paymentHash: String) -> Bool {
        hasAttempt(paymentHash: paymentHash, key: Self.ldkAttemptsKey)
    }

    private func hasAttempt(paymentHash: String, key: String) -> Bool {
        eventCallbackLock.withLock {
            railAttemptsStore.stringArray(forKey: key)?.contains(paymentHash.lowercased()) ?? false
        }
    }

    /// Called when the rail's wallet is wiped, as its payments and invoices go with it.
    func forgetRailAttempts() {
        eventCallbackLock.withLock {
            railAttemptsStore.removeObject(forKey: Self.uncertainRailSendsKey)
            railAttemptsStore.removeObject(forKey: Self.uncertainRailSendsAfterKey)
            railAttemptsStore.removeObject(forKey: Self.railAttemptsKey)
            railAttemptsStore.removeObject(forKey: Self.expiriesKey(Self.railAttemptsKey))
            attemptRecordedAt[Self.railAttemptsKey] = nil
            railFailureCreatedAt = [:]
            reportedPaidFees = [:]
        }
        railInvoicesLock.withLock { railInvoices.removeAll() }
    }

    /// Called when the node's wallet is wiped, as its payments go with it.
    func forgetLdkAttempts() {
        eventCallbackLock.withLock {
            railAttemptsStore.removeObject(forKey: Self.ldkAttemptsKey)
            railAttemptsStore.removeObject(forKey: Self.unsavedLdkSendsKey)
            railAttemptsStore.removeObject(forKey: Self.expiriesKey(Self.ldkAttemptsKey))
            attemptRecordedAt[Self.ldkAttemptsKey] = nil
            reportedPaidFees = [:]
            railAttemptsStore.set(true, forKey: Self.ldkAttemptsSeededKey)
            railAttemptsStore.removeObject(forKey: Self.ldkAttemptsListedAtKey)
            ldkWipes += 1
        }
    }

    /// The hashes with a send that may be out although the node doesn't list it.
    var unsavedLdkSends: Set<String> {
        eventCallbackLock.withLock { lockedUnsavedLdkSends() }
    }

    /// Callers hold `eventCallbackLock`.
    private func lockedUnsavedLdkSends() -> Set<String> {
        Set(railAttemptsStore.stringArray(forKey: Self.unsavedLdkSendsKey) ?? [])
    }

    /// Keeps those of `hashes` that are kept as attempts, and writes only a change. Callers hold `eventCallbackLock`.
    private func lockedKeepUnsavedLdkSends(_ hashes: Set<String>) {
        let unsaved = hashes.intersection(railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey) ?? [])
        guard unsaved != lockedUnsavedLdkSends() else { return }
        railAttemptsStore.set(unsaved.sorted(), forKey: Self.unsavedLdkSendsKey)
    }

    /// Runs the node's own send of a recorded attempt. The node saves a send only after handing it out, so one it couldn't save may
    /// be out. It stays unclear until the node lists it, and no other send of the invoice starts meanwhile (`admitSend`). One the
    /// node refused before it handed anything out isn't kept where it `isFirst`, as then no earlier one is.
    private func keepingUnclearSend(paymentHash: String?, isFirst: Bool, send: () throws -> PaymentHash) throws -> PaymentHash {
        do {
            return try send()
        } catch let error as NodeError {
            switch error {
            case .PersistenceFailed:
                guard let hash = paymentHash?.lowercased() else { break }
                eventCallbackLock.withLock { lockedKeepUnsavedLdkSends(lockedUnsavedLdkSends().union([hash])) }
            case .NotRunning, .InvalidInvoice, .InvalidAmount:
                guard isFirst, let paymentHash else { break }
                dropLdkAttempt(paymentHash: paymentHash)
            default:
                break
            }
            throw error
        }
    }

    /// Takes back the record of a send that left nothing.
    private func dropLdkAttempt(paymentHash: String) {
        eventCallbackLock.withLock { removeAttempt(paymentHash: paymentHash.lowercased(), key: Self.ldkAttemptsKey) }
    }

    /// Whether the node lists the invoice, and only as received: this wallet made it.
    private func isListedOnlyAsReceived(paymentHash: String) async -> Bool {
        let rows = await nodePayments()?.filter { $0.id.caseInsensitiveCompare(paymentHash) == .orderedSame } ?? []
        return !rows.isEmpty && rows.allSatisfy { $0.direction == .inbound }
    }

    /// Whether the node refused to send the invoice as it is this wallet's own, with no send of it kept on either rail. Asks the
    /// node only where the latest send went to it.
    func isRefusedAsOwnInvoice(paymentHash: String) async -> Bool {
        let hash = paymentHash.lowercased()
        guard attemptRail(paymentHash: hash) == .ldk, !hasLdkAttempt(paymentHash: hash), !hasRailAttempt(paymentHash: hash),
              railSendHolds[hash] == nil
        else { return false }
        return await isListedOnlyAsReceived(paymentHash: hash)
    }

    /// Whether a send over the node, listed or not, may still pay the invoice.
    private func nodeMayStillPay(paymentHash: String) async -> Bool {
        let hash = paymentHash.lowercased()
        if unsavedLdkSends.contains(hash) {
            return true
        }
        return await listNodePaymentsKeepingAttempts()?.live.contains(hash) ?? false
    }

    /// The node's payments, after keeping its attempts from them, with the hashes still holding Spark (`live`); nil
    /// while the node can't list them.
    @discardableResult
    func listNodePaymentsKeepingAttempts() async -> (payments: [PaymentDetails], live: Set<String>, mark: AttemptMark)? {
        let mark = attemptMark
        let readAt = Int(now().timeIntervalSince1970)
        guard let payments = await nodePayments() else { return nil }
        let live = keepLdkAttempts(from: payments, since: mark, readAt: readAt)
        return (payments, live, mark)
    }

    /// Keeps the hashes of the node's pending and paid outbound payments (`addListedSends`), so those made before hashes
    /// were kept, or by the same wallet elsewhere, hold Spark while the node can't list them. Then drops the ones listed
    /// only as failed that were recorded before the listing was read (`mark`), and paid ones whose invoice expired. One
    /// the node may have sent unsaved counts as not listed while it shows as failed, until it shows as pending or paid.
    /// Returns the hashes still live. On-chain sends have no invoice to hold.
    private func keepLdkAttempts(from payments: [PaymentDetails], since mark: AttemptMark, readAt: Int) -> Set<String> {
        let outbound = payments.filter { payment in
            if case .onchain = payment.kind {
                return false
            }
            return payment.direction == .outbound
        }
        let sends = outbound
            .filter { $0.status != .failed }
            .sorted { $0.latestUpdateTimestamp < $1.latestUpdateTimestamp }
        let hashes = { (status: PaymentStatus) in Set(outbound.filter { $0.status == status }.map { $0.id.lowercased() }) }
        let openQuickPays = openQuickPayHashes()
        return eventCallbackLock.withLock {
            // A listing read before a wipe is the old wallet's.
            guard mark.wipes == ldkWipes else { return hashes(.pending) }
            addListedSends(sends)
            railAttemptsStore.set(readAt, forKey: Self.ldkAttemptsListedAtKey)
            let recorded = attemptsLive(since: mark, key: Self.ldkAttemptsKey)
            let live = hashes(.pending).union(recorded)
            let paid = hashes(.succeeded).subtracting(live)
            let unsaved = lockedUnsavedLdkSends().subtracting(hashes(.pending).union(paid).subtracting(recorded))
            let failed = hashes(.failed).subtracting(paid).subtracting(live).subtracting(unsaved)
            let listed = Set(outbound.map { $0.id.lowercased() }).subtracting(unsaved)
            trimSettledAttempts(
                paid: paid, failed: failed, listed: listed, live: live, openQuickPays: openQuickPays, key: Self.ldkAttemptsKey
            )
            lockedKeepUnsavedLdkSends(unsaved)
            return live.union(lockedUnsavedLdkSends())
        }
    }

    /// Adds the node's pending and paid sends that aren't kept, with their expiries: all of them while no listing left them
    /// all kept, and on the first one ever, otherwise those that changed since the last listing, as when the same wallet
    /// paid on another phone. So old invoices aren't parsed at every start. Under `eventCallbackLock`.
    private func addListedSends(_ sends: [PaymentDetails]) {
        let listedAt = railAttemptsStore.object(forKey: Self.ldkAttemptsListedAtKey) as? Int
        let isFirst = listedAt == nil || !railAttemptsStore.bool(forKey: Self.ldkAttemptsSeededKey)
        let changedSince = isFirst ? 0 : max(0, (listedAt ?? 0) - Self.ldkAttemptsListingOverlapSeconds)
        let recent = sends.filter { $0.latestUpdateTimestamp >= UInt64(changedSince) }
        let kept = railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey) ?? []
        let known = Set(kept)
        let added = recent.map { $0.id.lowercased() }.filter { !known.contains($0) }
        railAttemptsStore.set(kept + added, forKey: Self.ldkAttemptsKey)
        railAttemptsStore.set(true, forKey: Self.ldkAttemptsSeededKey)
        keepExpiries(of: recent, key: Self.ldkAttemptsKey)
    }

    /// Keeps the expiry of each listed send's invoice, unless a later one is kept. Under `eventCallbackLock`.
    private func keepExpiries(of sends: [PaymentDetails], key: String) {
        var expiries = attemptExpiries(key: key)
        for send in sends {
            guard case let .bolt11(_, _, _, _, bolt11?) = send.kind, let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11) else {
                continue
            }
            let hash = send.id.lowercased()
            let expiresAt = Self.expiresAt(invoice)
            expiries[hash] = max(expiresAt, expiries[hash] ?? expiresAt)
        }
        railAttemptsStore.set(expiries, forKey: Self.expiriesKey(key))
    }

    /// Trims the rail's settled hashes, so a payment that may still be pending, a send in flight when the listing was
    /// read (`mark`) or since, or one recorded after it keeps holding the node. Returns those live hashes.
    private func keepRailAttempts(from payments: [ChannelFreeRailPayment], since mark: AttemptMark) -> Set<String> {
        let outbound = payments.filter { $0.direction == .outbound }
        let hashes = { (status: PaymentStatus) in Set(outbound.filter { $0.status == status }.map { $0.paymentHash.lowercased() }) }
        let openQuickPays = openQuickPayHashes()
        return eventCallbackLock.withLock {
            // A send Spark hasn't settled keeps its record and expiry, whatever its earlier attempts show.
            let live = hashes(.pending).union(attemptsLive(since: mark, key: Self.railAttemptsKey))
                .union(uncertainRailSendFailedAt().keys)
            let paid = hashes(.succeeded).subtracting(live)
            // The list can still show only an earlier attempt of an invoice reported paid.
            let failed = hashes(.failed).subtracting(paid).subtracting(live).subtracting(reportedPaidFees.keys)
            let listed = Set(outbound.map { $0.paymentHash.lowercased() })
            trimSettledAttempts(
                paid: paid, failed: failed, listed: listed, live: live, openQuickPays: openQuickPays, key: Self.railAttemptsKey
            )
            return live
        }
    }

    /// The channel cache can predate a foreground return or an incoming payment. A notice needs
    /// the live outbound limit to agree with the cached one used for the decision.
    @MainActor
    private func channelsCurrentForNotice(nodeRunning: Bool) async -> Bool {
        guard let node else { return !nodeRunning }
        let version = channelCacheVersion
        guard let snapshot = try? await ServiceQueue.background(.ldk, {
            (node.status().isRunning, node.listChannels())
        }), isConfigured(node), snapshot.0 == nodeRunning else { return false }
        guard nodeRunning else { return snapshot.1.isEmpty }
        let current = Self.noticeCapacityMatches(cached: channels, live: snapshot.1)
        // A cache update during the live read already supplied the wake. Recheck once the wallet is free.
        if !current {
            noticeChannelsMismatch?(version != channelCacheVersion)
        }
        return current
    }

    /// A channel can receive more sats without becoming unusable in between.
    nonisolated static func noticeCapacityImproved(from before: [ChannelDetails]?, to now: [ChannelDetails]?) -> Bool {
        guard let now, now.allSatisfy({ $0.isChannelReady && $0.isUsable }) else { return false }
        guard let before, before.allSatisfy({ $0.isChannelReady && $0.isUsable }) else { return true }
        return outboundSats(now) > outboundSats(before)
    }

    nonisolated static func noticeCapacityMatches(cached: [ChannelDetails]?, live: [ChannelDetails]) -> Bool {
        guard let cached, cached.count == live.count, live.allSatisfy({ $0.isChannelReady && $0.isUsable }) else { return false }
        return outboundSats(cached) == outboundSats(live)
    }

    /// A stopped node can't disprove an earlier send. With a live list, also exclude
    /// sends admitted while it was being read and Spark sends still in doubt.
    @MainActor
    func spendingSendsSettled(nodeRunning: Bool, requireFreshChannels: Bool = false) async -> Bool {
        let mark = attemptMark
        let known: Set<String>
        if nodeRunning {
            guard let payments = await nodePayments() else { return false }
            let outgoing = payments.filter { payment in
                if case .onchain = payment.kind {
                    return false
                }
                return payment.direction == .outbound
            }
            guard !outgoing.contains(where: { $0.status == .pending }) else { return false }
            known = Set(outgoing.map { $0.id.lowercased() })
        } else {
            guard hasCompleteLdkAttempts else { return false }
            known = []
        }
        if requireFreshChannels, await !channelsCurrentForNotice(nodeRunning: nodeRunning) {
            return false
        }
        return eventCallbackLock.withLock {
            let attempts = railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey) ?? []
            return attempts.allSatisfy(known.contains) && mark.wipes == ldkWipes && mark.records == attemptRecords
                && mark.ldkInFlight.isEmpty && mark.railInFlight.isEmpty
                && ldkSendsInFlight.isEmpty && railSendsInFlight.isEmpty && railSendsReturning.isEmpty
                && uncertainRailSendFailedAt().isEmpty
        }
    }

    var hasCompleteLdkAttempts: Bool {
        eventCallbackLock.withLock { railAttemptsStore.object(forKey: Self.ldkAttemptsListedAtKey) != nil }
    }

    /// What the kept hashes say of a node send of an invoice while the node's list isn't asked.
    enum KeptLdkAttempt {
        case held
        /// Not held, but the kept hashes aren't all of the node's sends yet.
        case unlisted
        case clear
    }

    /// Both are read at once, as a listing between two reads could add the hash and complete the list. A send that doesn't
    /// ask the node goes by the kept hashes alone, so those must be all of them.
    func keptLdkAttempt(paymentHash: String, asksNode: Bool) -> KeptLdkAttempt {
        eventCallbackLock.withLock { lockedKeptLdkAttempt(paymentHash: paymentHash, asksNode: asksNode) }
    }

    /// Callers hold `eventCallbackLock`.
    private func lockedKeptLdkAttempt(paymentHash: String, asksNode: Bool) -> KeptLdkAttempt {
        if railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey)?.contains(paymentHash.lowercased()) == true {
            return .held
        }
        let isComplete = asksNode
            ? railAttemptsStore.bool(forKey: Self.ldkAttemptsSeededKey)
            : railAttemptsStore.object(forKey: Self.ldkAttemptsListedAtKey) != nil
        return isComplete ? .clear : .unlisted
    }

    /// Refuses a send of an invoice whose node sends the kept hashes don't clear.
    private func refuseKeptLdkAttempt(_ kept: KeptLdkAttempt, paymentHash: String) throws {
        switch kept {
        case .held:
            Logger.warn("Refused paying '\(paymentHash)', the node can't list the earlier attempt now", context: "LightningService")
            throw Self.pendingDuplicate(paymentHash: paymentHash)
        case .unlisted:
            Logger.warn("Refused paying '\(paymentHash)' until the node lists its earlier payments", context: "LightningService")
            throw AppError(serviceError: .nodeNotStarted)
        case .clear:
            break
        }
    }

    /// The look at the kept hashes right before a Spark send, and before Spark tries one again.
    private func refuseKeptLdkAttempt(paymentHash: String?, asksNode: Bool) throws {
        guard let hash = paymentHash?.lowercased() else { return }
        try eventCallbackLock.withLock { try lockedRefuseKeptLdkAttempt(paymentHash: hash, asksNode: asksNode) }
    }

    /// Callers hold `eventCallbackLock`.
    private func lockedRefuseKeptLdkAttempt(paymentHash hash: String, asksNode: Bool) throws {
        let kept = lockedKeptLdkAttempt(paymentHash: hash, asksNode: asksNode)
        if !asksNode || kept == .held {
            try refuseKeptLdkAttempt(kept, paymentHash: hash)
        }
    }

    /// An invoice must never go out on both rails: an earlier attempt still pending on `rails` refuses the payment as a
    /// duplicate, as LDK does its own, and a settled one returns its hash as paid. A failed or unknown one lets the
    /// payment go. While either rail can't list its payments, an invoice it was sent over is refused as pending too.
    /// After a restore, a still-valid invoice created (`invoiceCreatedAt`) before it that Spark's list doesn't show
    /// pending or paid is refused unless Spark's operators show no live or paid send of it
    /// (`refuseUnverifiedRestoredInvoice`).
    private func settledEarlierAttempt(
        paymentHash: String?,
        on rails: [LightningPaymentRail],
        bolt11: String,
        sats: UInt64?,
        invoiceCreatedAt: UInt64?,
        invoiceExpiresAt: Int?,
        sendsOverRail: Bool = false,
        retriesSendInDoubt: Bool = false,
        asksNode: Bool = true
    ) async throws -> PaymentHash? {
        guard let paymentHash else { return nil }
        var statuses: [PaymentStatus] = rails.contains(.channelFree) && isRailSendInFlight(paymentHash: paymentHash) ? [.pending] : []
        if rails.contains(.ldk) {
            // The node's list answers only once its start ended, so without it the kept hashes do.
            if asksNode, let (payments, live, mark) = await listNodePaymentsKeepingAttempts() {
                let payment = payments.first {
                    $0.direction == .outbound && $0.id.caseInsensitiveCompare(paymentHash) == .orderedSame
                }
                if let payment {
                    statuses.append(payment.status)
                }
                // A retry in flight, or one recorded while the listing was read, holds the invoice as pending.
                if payment == nil || payment?.status == .failed {
                    if live.contains(paymentHash.lowercased()) {
                        statuses.append(.pending)
                    } else {
                        releaseLdkAttempt(paymentHash: paymentHash, since: mark)
                    }
                }
            } else {
                try refuseKeptLdkAttempt(keptLdkAttempt(paymentHash: paymentHash, asksNode: asksNode), paymentHash: paymentHash)
            }
        }
        // The node's paid row is final, so no uncertainty about Spark's pre-restore sends refuses it.
        let isPaidOverTheNode = statuses.contains(.succeeded)
        if rails.contains(.channelFree) {
            let mark = attemptMark
            let listed = await readableRailPayments()
            // Asked after the list is read, as that can still show only an earlier attempt of an invoice already reported paid.
            if wasReportedPaid(paymentHash: paymentHash) {
                Logger.info("Skipped paying '\(paymentHash)', it was reported paid", context: "LightningService")
                return paymentHash
            }
            if let payments = listed {
                let live = keepRailAttempts(from: payments, since: mark)
                let payment = ChannelFreeRailPayment.latestOutboundAttempt(payments, paymentHash: paymentHash)
                // A send in doubt under its derived key goes out again under that key over Spark, which can't pay twice:
                // the operators return the transfer it committed, if any.
                let isKeyedRetry = retriesSendInDoubt && payment?.status != .succeeded
                    && isKeyedRailSendInDoubt(paymentHash: paymentHash, sendsOverRail: sendsOverRail)
                if let payment, !isKeyedRetry {
                    statuses.append(payment.status)
                }
                if isKeyedRetry {
                    Logger.info("Retrying '\(paymentHash)' over Spark under its earlier key", context: "LightningService")
                } else if payment == nil || payment?.status == .failed {
                    if live.contains(paymentHash.lowercased()) || isRailSendInFlight(paymentHash: paymentHash) {
                        statuses.append(.pending)
                    } else if await !railSyncedSinceUncertainSend(paymentHash: paymentHash) {
                        Logger.info("Held '\(paymentHash)' until Spark syncs after its unknown send", context: "LightningService")
                        statuses.append(.pending)
                    } else {
                        // A retry recorded while Spark synced keeps its attempt.
                        releaseRailAttempt(paymentHash: paymentHash, since: mark)
                        // An invoice the node may still be paying is refused as a repeat below.
                        if !isPaidOverTheNode, !statuses.contains(.pending) {
                            try await refuseUnverifiedRestoredInvoice(
                                paymentHash: paymentHash, bolt11: bolt11, sats: sats,
                                invoiceCreatedAt: invoiceCreatedAt, invoiceExpiresAt: invoiceExpiresAt
                            )
                        }
                    }
                } else if payment?.status == .succeeded {
                    // Only a settled row ends the unknown send: a pending one may be the synthetic row it is listed as.
                    endRailSendUncertainty(paymentHash: paymentHash)
                }
            } else if hasRailAttempt(paymentHash: paymentHash) {
                Logger.warn("Refused paying '\(paymentHash)', Spark can't list the earlier attempt now", context: "LightningService")
                throw Self.pendingDuplicate(paymentHash: paymentHash)
            } else if isPaidOverTheNode {
                Logger.info("Skipped Spark's restore checks of '\(paymentHash)', the node already paid it", context: "LightningService")
            } else if statuses.contains(.pending) {
                Logger.info("Skipped Spark's restore checks of '\(paymentHash)', the node may still be paying it", context: "LightningService")
            } else {
                let restoredSends = try await refuseUnverifiedRestoredInvoice(
                    paymentHash: paymentHash, bolt11: bolt11, sats: sats,
                    invoiceCreatedAt: invoiceCreatedAt, invoiceExpiresAt: invoiceExpiresAt
                )
                // A Spark send's start must come after every failure Spark dated for the invoice, which only its list
                // shows after a relaunch, so it doesn't go out unlisted, unless Spark's operators show no send of it.
                if sendsOverRail, restoredSends != .noSend {
                    Logger.warn("Refused paying '\(paymentHash)' over Spark, Spark can't list its payments now", context: "LightningService")
                    throw restoredSends == .allFailed
                        ? ChannelFreeRailSendRefused.restoredInvoiceUnverified()
                        : ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"))
                }
            }
        }
        if statuses.contains(.succeeded) {
            Logger.info("Skipped paying '\(paymentHash)', an earlier attempt already paid it", context: "LightningService")
            return paymentHash
        }
        if statuses.contains(.pending) {
            Logger.info("Refused paying '\(paymentHash)', an earlier attempt is still pending", context: "LightningService")
            throw Self.pendingDuplicate(paymentHash: paymentHash)
        }
        return nil
    }

    /// In seconds since 1970.
    private static func expiresAt(_ invoice: Bolt11Invoice) -> Int {
        Int(clamping: min(invoice.secondsSinceEpoch(), .max - invoice.expiryTimeSeconds()) + invoice.expiryTimeSeconds())
    }

    /// What a send of `bolt11` asks `rail` first: the payment hash where an earlier one paid it, `DuplicatePayment` where one
    /// still can, another error where that can't be told, nil where there is none that didn't fail. Without `asksNode` the
    /// node's kept hashes answer for it. An invoice from before a restore is asked about after its expiry too, as a code's
    /// address doesn't expire with it.
    func earlierSend(bolt11: String, over rail: LightningPaymentRail, asksNode: Bool) async throws -> PaymentHash? {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: bolt11)
        return try await settledEarlierAttempt(
            paymentHash: String(invoice.paymentHash()),
            on: [rail],
            bolt11: bolt11,
            sats: nil,
            invoiceCreatedAt: invoice.secondsSinceEpoch(),
            invoiceExpiresAt: nil,
            asksNode: asksNode
        )
    }

    /// After a restore, refuses a still-valid invoice created before it, as Spark's list can lack a send it made then,
    /// unless Spark's operators show no live or paid Lightning send of it and it can't have been paid by a direct Spark
    /// transfer, which they can't see. A send they show sent or pending, or no answer, refuses it until it expires. A
    /// failed one counts as unsent, as they show it failed only once every attempt at the hash was returned. Returns
    /// what they show of a pre-restore invoice's sends, nil for any other invoice.
    @discardableResult
    private func refuseUnverifiedRestoredInvoice(
        paymentHash: String,
        bolt11: String,
        sats: UInt64?,
        invoiceCreatedAt: UInt64?,
        invoiceExpiresAt: Int?
    ) async throws -> RestoredInvoiceSends? {
        guard let restoredAt = sparkRestoredAt, Self.holdsRestoredInvoice(
            restoredAt: restoredAt,
            invoiceCreatedAt: invoiceCreatedAt,
            invoiceExpiresAt: invoiceExpiresAt,
            now: Int(now().timeIntervalSince1970)
        ) else { return nil }
        let rail = channelFreeRail ?? channelFreePaymentHistory
        let sparkRuns = rail != nil ? true : await channelFreeRailSupported()
        guard sparkRuns else { return nil }
        do {
            guard let rail else { throw ChannelFreeRailUnavailable() }
            let status = try await rail.lightningSendStatus(bolt11: bolt11)
            if let status, status != .failed {
                Logger.warn("Refused paying '\(paymentHash)', a pre-restore invoice Spark shows as '\(status)'", context: "LightningService")
                throw ChannelFreeRailSendRefused.restoredInvoiceUnverified(sendStatus: status)
            }
            if try await rail.mayPayBySparkTransfer(bolt11: bolt11, sats: sats) {
                Logger.warn("Refused paying '\(paymentHash)', a pre-restore invoice Spark may have paid by transfer", context: "LightningService")
                throw ChannelFreeRailSendRefused.restoredInvoiceUnverified()
            }
            Logger.info("Found no live or paid Spark operator send of pre-restore invoice '\(paymentHash)'", context: "LightningService")
            return status == nil ? .noSend : .allFailed
        } catch let refusal as ChannelFreeRailSendRefused {
            throw refusal
        } catch {
            Logger.warn(
                "Refused paying '\(paymentHash)', Spark couldn't show its sends of a pre-restore invoice: \(error)",
                context: "LightningService"
            )
            throw ChannelFreeRailSendRefused.restoredInvoiceUnverified()
        }
    }

    /// What Spark's operators show of a pre-restore invoice's sends that leaves it payable.
    enum RestoredInvoiceSends {
        /// No send of it.
        case noSend
        /// Sends that all failed.
        case allFailed
    }

    /// An unknown time counts as before the restore and never expiring.
    static func holdsRestoredInvoice(restoredAt: Int, invoiceCreatedAt: UInt64?, invoiceExpiresAt: Int?, now: Int) -> Bool {
        Int(clamping: invoiceCreatedAt ?? 0) < restoredAt && invoiceExpiresAt.map { now < $0 } ?? true
    }

    /// Whether a send of `paymentHash` this build made under a derived key is in doubt and none is in flight, so a send
    /// over Spark may go out again under that key.
    private func isKeyedRailSendInDoubt(paymentHash: String, sendsOverRail: Bool) -> Bool {
        guard sendsOverRail, !isRailSendInFlight(paymentHash: paymentHash),
              channelFreeRail?.hasKeyedSend(paymentHash: paymentHash) == true
        else { return false }
        let hash = paymentHash.lowercased()
        return eventCallbackLock.withLock { uncertainRailSendFailedAt()[hash] != nil }
    }

    /// Nil while the rail's payments can't be read: listing them failed, or the rail runs here but isn't connected.
    private func readableRailPayments() async -> [ChannelFreeRailPayment]? {
        try? await channelFreeRailPayments()
    }

    /// Callers hold `eventCallbackLock`.
    private func uncertainRailSendFailedAt() -> [String: Int] {
        railAttemptsStore.dictionary(forKey: Self.uncertainRailSendsKey) as? [String: Int] ?? [:]
    }

    /// Callers hold `eventCallbackLock`.
    private func uncertainRailSendAfter() -> [String: Int] {
        railAttemptsStore.dictionary(forKey: Self.uncertainRailSendsAfterKey) as? [String: Int] ?? [:]
    }

    /// A rail send about to be submitted, or that failed after it was, until Spark settles its attempt or a sync after its
    /// invoice's expiry settles it. The expiry is the one kept beside the hash, and the time the one it was submitted at,
    /// which a later failure of its call leaves as it is. That time is past the clock margin after any failed attempt
    /// Spark dated for the hash so far, so that failure reads as an earlier attempt's, also after a relaunch. It keeps
    /// `previousNumber`, the latest attempt's before it, so an earlier attempt's return never ends it.
    private func markRailSendUncertain(paymentHash: String, after previousNumber: Int, since mark: AttemptMark) {
        let hash = paymentHash.lowercased()
        let now = Int64(max(0, now().timeIntervalSince1970))
        eventCallbackLock.withLock {
            guard attemptsRecorded(since: mark.records, key: Self.railAttemptsKey).contains(hash) else { return }
            var uncertain = uncertainRailSendFailedAt()
            guard uncertain[hash] == nil else { return }
            let afterKnownFailure = railFailureCreatedAt[hash].map { Int64(clamping: $0) + Self.railClockSkewSeconds + 1 } ?? 0
            uncertain[hash] = Int(clamping: max(now, afterKnownFailure))
            var after = uncertainRailSendAfter().filter { uncertain[$0.key] != nil }
            after[hash] = previousNumber
            railAttemptsStore.set(after, forKey: Self.uncertainRailSendsAfterKey)
            railAttemptsStore.set(uncertain, forKey: Self.uncertainRailSendsKey)
        }
    }

    /// How far before a send's start, by this device's clock, Spark may date the send's own attempt.
    static let railClockSkewSeconds: Int64 = 10

    /// Whether a Spark attempt of `paymentHash` created at `createdAt`, in seconds since 1970, came before the send of it
    /// Spark hasn't settled yet: Spark dates an attempt at its start, and a retry starts only once the attempts before it
    /// failed. Its failure settles nothing of that send, so it is ignored.
    func isEarlierRailAttempt(paymentHash: String, createdAt: UInt64?) -> Bool {
        guard let createdAt else { return false }
        return eventCallbackLock.withLock {
            uncertainRailSendFailedAt()[paymentHash.lowercased()].map { !Self.isOwnRailAttempt(createdAt: createdAt, startedAt: $0) } ?? false
        }
    }

    /// Whether Spark dated an attempt at or after a send's start, less the clock margin: that send's own.
    private static func isOwnRailAttempt(createdAt: UInt64, startedAt: Int) -> Bool {
        Int64(clamping: createdAt) >= Int64(startedAt) - railClockSkewSeconds
    }

    private static func listsResult(_ payments: [ChannelFreeRailPayment], paymentHash: String, startedAt: Int?) -> Bool {
        payments.contains { payment in
            guard payment.direction == .outbound, payment.paymentHash.lowercased() == paymentHash.lowercased() else { return false }
            if payment.status == .succeeded {
                return true
            }
            guard payment.status == .failed, let startedAt else { return false }
            return isOwnRailAttempt(createdAt: payment.timestamp, startedAt: startedAt)
        }
    }

    /// The held rail sends and when each started, read before a listing so it settles only those.
    var railSendHolds: [String: Int] {
        eventCallbackLock.withLock { uncertainRailSendFailedAt() }
    }

    /// The payment hash of `bolt11` when Spark or the node may still pay it, or Spark paid it meanwhile, although sending it
    /// threw. Nil when that error is the payment's end. A send refused as a repeat leaves the one before it unsettled, which this
    /// wallet's own invoice doesn't have.
    func unsettledRailSend(bolt11: String, isRepeat: Bool = false) async -> PaymentHash? {
        guard let hash = try? String(Bolt11Invoice.fromStr(invoiceStr: bolt11).paymentHash()) else { return nil }
        if isRepeat, await isRefusedAsOwnInvoice(paymentHash: hash) {
            return nil
        }
        // Known without Spark's list, which can't be read while Spark isn't connected.
        if isRepeat || railSendHolds[hash.lowercased()] != nil || unsavedLdkSends.contains(hash.lowercased()) {
            return hash
        }
        let payments = await (try? channelFreeRailPayments()) ?? []
        let status = ChannelFreeRailPayment.latestOutboundAttempt(payments, paymentHash: hash)?.status
        // Asked after the list is read: a success reported meanwhile ends the hold, and the list can still show only an earlier
        // attempt.
        return status == .pending || status == .succeeded || wasReportedPaid(paymentHash: hash) ? hash : nil
    }

    /// Ends the sends Spark lists a settled attempt of: a success, or a failure of the send's own attempt. Only the holds
    /// in `heldBefore`, read before the listing, as one taken since started after Spark's list was read.
    func settleListedRailSends(_ payments: [ChannelFreeRailPayment], heldBefore: [String: Int]) {
        let settled = eventCallbackLock.withLock {
            for payment in payments where payment.direction == .outbound && payment.status == .failed {
                noteRailFailure(paymentHash: payment.paymentHash, createdAt: payment.timestamp)
            }
            let uncertain = uncertainRailSendFailedAt()
            return payments.reduce(into: [String: Int]()) { settled, payment in
                let hash = payment.paymentHash.lowercased()
                guard payment.direction == .outbound, payment.status != .pending, let startedAt = uncertain[hash],
                      heldBefore[hash] == startedAt,
                      payment.status == .succeeded || Self.isOwnRailAttempt(createdAt: payment.timestamp, startedAt: startedAt)
                else { return }
                settled[hash] = startedAt
            }
        }
        for (hash, startedAt) in settled {
            endRailSendUncertainty(paymentHash: hash, startedAt: startedAt)
        }
    }

    /// Rail sends whose outcome stayed unknown, listed as pending until a sync after them reaches the rail: Spark may
    /// still finish one, while its own list shows only an earlier attempt, or nothing.
    private func unsettledUncertainRailSends() async -> [ChannelFreeRailPayment] {
        let hashes = eventCallbackLock.withLock { Array(uncertainRailSendFailedAt().keys) }
        var pending: [ChannelFreeRailPayment] = []
        for hash in hashes {
            if await !railSyncedSinceUncertainSend(paymentHash: hash) {
                pending.append(ChannelFreeRailPayment(paymentHash: hash, direction: .outbound, status: .pending, preimage: nil))
            }
        }
        return pending
    }

    /// Spark's kept sends whose invoice is unexpired. A sync can still resume one Spark committed but lists no row for,
    /// also after a relaunch, so it is pending until its invoice expires, the rule `railSyncedSinceUncertainSend` holds.
    private func unexpiredRailAttempts() -> Set<String> {
        let seconds = Int(now().timeIntervalSince1970)
        return eventCallbackLock.withLock {
            let expiries = attemptExpiries(key: Self.railAttemptsKey)
            let hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
            return Set(hashes.filter { hash in expiries[hash].map { $0 > seconds } ?? false })
        }
    }

    private func endRailSendUncertainty(paymentHash: String) {
        endRailSendUncertainty(paymentHash: paymentHash) { _ in true }
    }

    /// Ends the send held since `startedAt` only: once it ended, a retry may hold the invoice again, and that retry stays
    /// held.
    @discardableResult
    private func endRailSendUncertainty(paymentHash: String, startedAt: Int) -> Bool {
        endRailSendUncertainty(paymentHash: paymentHash) { $0 == startedAt }
    }

    /// Returns whether it ended a hold.
    @discardableResult
    private func endRailSendUncertainty(paymentHash: String, where isEnded: (Int) -> Bool) -> Bool {
        let hash = paymentHash.lowercased()
        return eventCallbackLock.withLock {
            var uncertain = uncertainRailSendFailedAt()
            guard let startedAt = uncertain[hash], isEnded(startedAt) else { return false }
            uncertain.removeValue(forKey: hash)
            railAttemptsStore.set(uncertain, forKey: Self.uncertainRailSendsKey)
            return true
        }
    }

    /// Callers hold `eventCallbackLock`.
    private func noteRailFailure(paymentHash: String, createdAt: UInt64) {
        let hash = paymentHash.lowercased()
        railFailureCreatedAt[hash] = max(railFailureCreatedAt[hash] ?? 0, createdAt)
    }

    /// Whether a Spark failure, of an attempt created at `createdAt`, is the failure of the invoice's send, ending its hold
    /// if it has one, in one step, so a retry that holds the invoice meanwhile is judged by its own hold. Not when Spark
    /// dated it before the send Spark hasn't settled yet, or while a send in Spark's send call wasn't submitted yet, as
    /// nothing of it reached Spark: an earlier attempt's, while that send may still pay.
    private func endRailSendByFailure(paymentHash: String, createdAt: UInt64?) -> Bool {
        let hash = paymentHash.lowercased()
        return eventCallbackLock.withLock {
            if let createdAt {
                noteRailFailure(paymentHash: hash, createdAt: createdAt)
            }
            var uncertain = uncertainRailSendFailedAt()
            guard let startedAt = uncertain[hash] else { return !railSendsInFlight.contains(hash) }
            if let createdAt, !Self.isOwnRailAttempt(createdAt: createdAt, startedAt: startedAt) {
                return false
            }
            uncertain.removeValue(forKey: hash)
            railAttemptsStore.set(uncertain, forKey: Self.uncertainRailSendsKey)
            return true
        }
    }

    /// True unless the hash's last rail send failed after it was submitted and may still go out: its invoice hasn't
    /// expired, or no sync has reached the rail since it did.
    private func railSyncedSinceUncertainSend(paymentHash: String) async -> Bool {
        let hash = paymentHash.lowercased()
        let uncertain = eventCallbackLock.withLock {
            uncertainRailSendFailedAt()[hash].map { (startedAt: $0, expiresAt: attemptExpiries(key: Self.railAttemptsKey)[hash]) }
        }
        guard let uncertain else { return true }
        // Spark keeps a send it committed but didn't finish in a cache no call exposes, and a sync that reached Spark
        // can still fail to resume it, so only an expired invoice shows a missing send will never go out.
        guard let expiresAt = uncertain.expiresAt, Int(now().timeIntervalSince1970) >= expiresAt else { return false }
        // During an exit Spark no longer sends but still syncs its history, which settles the send the same way.
        guard let rail = channelFreeRail ?? channelFreePaymentHistory, await rail.hasSynced(after: UInt64(max(uncertain.startedAt, expiresAt))) else {
            return false
        }
        // A retry under the send's key, in flight or started since, settles it by its own outcome, or leaves the hold to
        // a later sync.
        let starts = eventCallbackLock.withLock { railSendsInFlight.contains(hash) ? nil : railSendStarts[hash] ?? 0 }
        guard let starts else { return false }
        // Its Activity row is written first, so a stop in between finds the send held and writes it again. A node send's row and
        // failure are its own, so then only the hold ends.
        var status = PaymentStatus.failed
        if let record = railSendExpired, !eventCallbackLock.withLock({ hasNodeSend(hash) }) {
            guard let recorded = await record(hash) else { return false }
            status = recorded
        }
        let didEnd = endRailSendUncertainty(paymentHash: hash) {
            $0 == uncertain.startedAt && !railSendsInFlight.contains(hash) && railSendStarts[hash] ?? 0 == starts
        }
        // Reported as failed, so a send screen left on Pending resolves; a retry in flight reports its own outcome, and
        // a send Spark lists paid or pending reports by Spark's own event.
        if didEnd, status == .failed, !isRailSendInFlight(paymentHash: hash), !eventCallbackLock.withLock({ hasNodeSend(hash) }) {
            deliverChannelFreeRailEvent(.paymentFailed(paymentId: hash, paymentHash: hash, reason: nil))
        }
        // A hold kept for a retry, or a retry's own, still holds the invoice.
        return didEnd || eventCallbackLock.withLock { uncertainRailSendFailedAt()[hash] == nil }
    }

    /// Whether the invoice went out over the node since its held Spark send, also before a relaunch, so its row and its failure
    /// would be that send's. None goes out over Spark while a node send is kept. Callers hold `eventCallbackLock`.
    private func hasNodeSend(_ hash: String) -> Bool {
        ldkSendsInFlight[hash] != nil || attemptRails[hash] == .ldk
            || railAttemptsStore.stringArray(forKey: Self.ldkAttemptsKey)?.contains(hash) == true
    }

    /// Ends the held send of `hash` once Spark lists it as returned, which is final while its invoice is still valid too.
    /// The invoice can be paid again, so no retry starts while the send's row ends, which would be the retry's by then. It
    /// stays held while that row isn't saved as failed.
    private func endReturnedRailSend(hash: String) async {
        // A retry in Spark's send call holds the invoice before it keeps its own key, so Spark would be asked of an earlier
        // send.
        let held = eventCallbackLock.withLock { () -> (startedAt: Int, previousNumber: Int, starts: Int)? in
            guard !railSendsInFlight.contains(hash), let startedAt = uncertainRailSendFailedAt()[hash],
                  let previousNumber = uncertainRailSendAfter()[hash]
            else { return nil }
            return (startedAt, previousNumber, railSendStarts[hash] ?? 0)
        }
        guard let held, let rail = channelFreeRail ?? channelFreePaymentHistory, let record = railSendExpired,
              await rail.hasReturnedSend(paymentHash: hash, after: held.previousNumber)
        else { return }
        let isTaken = eventCallbackLock.withLock {
            guard uncertainRailSendFailedAt()[hash] == held.startedAt, reportedPaidFees[hash] == nil,
                  !railSendsInFlight.contains(hash), railSendStarts[hash] ?? 0 == held.starts,
                  !hasNodeSend(hash)
            else { return false }
            return railSendsReturning.insert(hash).inserted
        }
        guard isTaken else { return }
        defer { _ = eventCallbackLock.withLock { railSendsReturning.remove(hash) } }
        guard await record(hash) == .failed, endReturnedRailHold(hash: hash, startedAt: held.startedAt) else { return }
        Logger.info("Ended '\(hash)', which Spark returned", context: "LightningService")
        // Handled before a retry can start, which it would read as the end of.
        let failure = Event.paymentFailed(paymentId: hash, paymentHash: hash, reason: nil)
        if let callback = railEventCallback(for: failure) {
            await callback(failure)
        } else {
            await deliverWaitingRailEvents()
        }
    }

    /// Ends the hold since `startedAt` of a send Spark returned and its kept hash in one step, unless the invoice was
    /// reported paid. The hash goes first and its expiry last, so a stop in between leaves the hold with its expiry, and a later
    /// sync ends it.
    private func endReturnedRailHold(hash: String, startedAt: Int) -> Bool {
        eventCallbackLock.withLock {
            var uncertain = uncertainRailSendFailedAt()
            guard uncertain[hash] == startedAt, reportedPaidFees[hash] == nil else { return false }
            let hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
            railAttemptsStore.set(hashes.filter { $0 != hash }, forKey: Self.railAttemptsKey)
            uncertain.removeValue(forKey: hash)
            railAttemptsStore.set(uncertain, forKey: Self.uncertainRailSendsKey)
            railAttemptsStore.set(uncertainRailSendAfter().filter { $0.key != hash }, forKey: Self.uncertainRailSendsAfterKey)
            let expiries = attemptExpiries(key: Self.railAttemptsKey)
            railAttemptsStore.set(expiries.filter { $0.key != hash }, forKey: Self.expiriesKey(Self.railAttemptsKey))
            attemptRecordedAt[Self.railAttemptsKey]?[hash] = nil
            return true
        }
    }

    /// Whether Spark returned the last send of the invoice with `paymentHash`, numbered after `previousNumber`, and none is
    /// held or in Spark's send call, so nothing of it can still go out. Spark lists such a send without its invoice, so the
    /// rail's payments lack it.
    func hasReturnedRailSend(paymentHash: String, after previousNumber: Int) async -> Bool {
        let hash = paymentHash.lowercased()
        func startsWhileNoneIsOpen() -> Int? {
            eventCallbackLock.withLock {
                guard !railSendsInFlight.contains(hash), uncertainRailSendFailedAt()[hash] == nil else { return nil }
                return railSendStarts[hash] ?? 0
            }
        }
        guard let starts = startsWhileNoneIsOpen(), let rail = channelFreeRail ?? channelFreePaymentHistory,
              await rail.hasReturnedSend(paymentHash: hash, after: previousNumber)
        else { return false }
        return startsWhileNoneIsOpen() == starts
    }

    /// Ends the sends Spark never settled that it returned, or whose invoice expired since, once a sync after the grace
    /// reached Spark.
    func endExpiredRailSendUncertainties() async {
        let hashes = eventCallbackLock.withLock { Array(uncertainRailSendFailedAt().keys) }
        for hash in hashes {
            if await !railSyncedSinceUncertainSend(paymentHash: hash) {
                await endReturnedRailSend(hash: hash)
            }
        }
    }

    /// A retry of a send still in doubt that never went out leaves that send pending, not failed, as it may have paid:
    /// a failure would release its Paykit proof, allowance and QuickPay charge.
    private func throwPendingIfInDoubt(paymentHash: String?) throws {
        guard let paymentHash, eventCallbackLock.withLock({ uncertainRailSendFailedAt()[paymentHash.lowercased()] != nil }) else { return }
        throw Self.pendingDuplicate(paymentHash: paymentHash)
    }

    /// What a caller that set its own fee limit is told: a payment the rail got no quote for only failed, and a quote over
    /// that limit says so, also when the balance can't cover it either.
    private static func refusal(_ refusal: ChannelFreeRailSendRefused, underFeeLimitMsat limit: UInt64?) -> ChannelFreeRailSendRefused {
        guard let limit else { return refusal }
        if refusal.isFailedQuote {
            return ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"), underlying: refusal.underlying ?? refusal)
        }
        if let feeSats = refusal.quotedFeeSats, feeSats > limit / 1000 {
            return ChannelFreeRailSendRefused(reason: t("wallet__max_possible_fee_rate"))
        }
        return refusal
    }

    private static func pendingDuplicate(paymentHash: String?) -> NodeError {
        .DuplicatePayment(message: "An earlier attempt to pay '\(paymentHash ?? "")' is still pending")
    }

    func beginRailSend(paymentHash: String?) -> Bool {
        guard let paymentHash else { return true }
        let hash = paymentHash.lowercased()
        return eventCallbackLock.withLock {
            guard !railSendsReturning.contains(hash), railSendsInFlight.insert(hash).inserted else { return false }
            railSendStarts[hash, default: 0] += 1
            return true
        }
    }

    /// The last check before a send leaves on `rail`, under the same lock that marks the other rail's sends in flight,
    /// so of two sends of one invoice only the first admitted goes out. Refuses while the other rail has one in flight,
    /// or recorded one since `mark`, and a Spark send also once Spark recorded one since `mark`, as Spark doesn't refuse
    /// a repeat. A Spark send goes by the kept hashes again, as a node list may have added the invoice since: where they
    /// hold it, and for one that didn't ask the node also while they aren't all of its sends. A node send is refused while an
    /// earlier one is unclear (`unsavedLdkSends`). Stops one from before a wipe, so nothing of it is kept for the next wallet. An
    /// admitted node send stays in flight until `endLdkSend`; a Spark send already is.
    func admitSend(paymentHash: String?, on rail: LightningPaymentRail, since mark: AttemptMark, asksNode: Bool = true) throws {
        guard let hash = paymentHash?.lowercased() else { return }
        try eventCallbackLock.withLock {
            guard mark.wipes == ldkWipes else {
                Logger.warn("Refused paying '\(hash)', its wallet was wiped meanwhile", context: "LightningService")
                throw SendStoppedBeforeSubmission()
            }
            let otherInFlight = rail == .ldk ? railSendsInFlight.union(railSendsReturning) : Set(ldkSendsInFlight.keys)
            let otherKey = rail == .ldk ? Self.railAttemptsKey : Self.ldkAttemptsKey
            if otherInFlight.contains(hash) || attemptsRecorded(since: mark.records, key: otherKey).contains(hash) {
                Logger.warn("Refused paying '\(hash)', the other rail sent it meanwhile", context: "LightningService")
                throw Self.pendingDuplicate(paymentHash: hash)
            }
            if rail == .channelFree, attemptsRecorded(since: mark.records, key: Self.railAttemptsKey).contains(hash) {
                Logger.warn("Refused paying '\(hash)', Spark sent it meanwhile", context: "LightningService")
                throw Self.pendingDuplicate(paymentHash: hash)
            }
            if rail == .channelFree {
                try lockedRefuseKeptLdkAttempt(paymentHash: hash, asksNode: asksNode)
            }
            if rail == .ldk {
                guard !lockedUnsavedLdkSends().contains(hash) else {
                    Logger.warn("Refused paying '\(hash)', an earlier send over the node is unclear", context: "LightningService")
                    throw Self.pendingDuplicate(paymentHash: hash)
                }
                ldkSendsInFlight[hash, default: 0] += 1
            }
        }
    }

    /// The outcome of the Spark send of `paymentHash` recorded since `mark` that refused this one at admission: its hash
    /// once Spark lists it paid or the invoice was reported paid, the failure once Spark lists it failed with no send of
    /// the invoice live before or after the listing is read and none recorded while it is, otherwise nil, as it may still
    /// pay.
    private func settledRecordedRailSend(paymentHash: String, since mark: AttemptMark) async throws -> PaymentHash? {
        let hash = paymentHash.lowercased()
        // Read before the liveness check, so a send recorded right after that check still counts as recorded meanwhile.
        let listingMark = attemptMark
        let wasLive = isSendLive(paymentHash: hash, since: mark)
        let listed = await readableRailPayments()
        let send = listed.flatMap { ChannelFreeRailPayment.latestOutboundAttempt($0, paymentHash: hash) }
        let isLive = wasLive || isSendLive(paymentHash: hash, since: mark) || eventCallbackLock.withLock {
            attemptsRecorded(since: listingMark.records, key: Self.railAttemptsKey).contains(hash)
        }
        // Asked after the list is read, as that can still show only an earlier attempt of an invoice already reported paid.
        if send?.status == .succeeded || wasReportedPaid(paymentHash: hash) {
            Logger.info("Settled the refused Spark send '\(hash)' as paid", context: "LightningService")
            return paymentHash
        }
        guard send?.status == .failed, !isLive else { return nil }
        Logger.info("Settled the refused Spark send '\(hash)' as failed", context: "LightningService")
        throw ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"))
    }

    /// Whether a send of `hash` is in flight on either rail, or the node recorded one since `mark`.
    private func isSendLive(paymentHash hash: String, since mark: AttemptMark) -> Bool {
        eventCallbackLock.withLock {
            railSendsInFlight.contains(hash) || ldkSendsInFlight[hash] != nil
                || attemptsRecorded(since: mark.records, key: Self.ldkAttemptsKey).contains(hash)
        }
    }

    func beginLdkSend(paymentHash: String?) {
        guard let paymentHash else { return }
        eventCallbackLock.withLock { ldkSendsInFlight[paymentHash.lowercased(), default: 0] += 1 }
    }

    func endLdkSend(paymentHash: String?) {
        guard let paymentHash else { return }
        let hash = paymentHash.lowercased()
        eventCallbackLock.withLock {
            guard let count = ldkSendsInFlight[hash] else { return }
            ldkSendsInFlight[hash] = count > 1 ? count - 1 : nil
        }
    }

    func endRailSend(paymentHash: String?) {
        guard let paymentHash else { return }
        _ = eventCallbackLock.withLock { railSendsInFlight.remove(paymentHash.lowercased()) }
    }

    private func isRailSendInFlight(paymentHash: String) -> Bool {
        eventCallbackLock.withLock { railSendsInFlight.contains(paymentHash.lowercased()) }
    }

    static func submitPayment<Result>(
        beforeSubmission: @escaping () throws -> Void,
        send: @escaping () throws -> Result
    ) async throws -> Result {
        try await ServiceQueue.background(.ldk) {
            // Authorization can precede a queue wait; only the actual submission time is relevant here.
            try beforeSubmission()
            return try send()
        }
    }

    func closeChannel(userChannelId: ChannelId, counterpartyNodeId: PublicKey, force: Bool = false, forceCloseReason: String? = nil) async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotStarted)
        }

        return try await ServiceQueue.background(.ldk) {
            Logger.debug("Initiating channel close (force=\(force)): userChannelId=\(userChannelId)", context: "LightningService")

            if force {
                try node.forceCloseChannel(
                    userChannelId: userChannelId,
                    counterpartyNodeId: counterpartyNodeId,
                    reason: forceCloseReason ?? ""
                )
            } else {
                try node.closeChannel(
                    userChannelId: userChannelId,
                    counterpartyNodeId: counterpartyNodeId
                )
            }
        }
    }

    func closeChannel(_ channel: ChannelDetails, force: Bool = false, forceCloseReason: String? = nil) async throws {
        guard node != nil else {
            throw AppError(serviceError: .nodeNotStarted)
        }

        Logger.debug("closeChannel called to channel=\(channel), force=\(force)", context: "LightningService")

        return try await closeChannel(
            userChannelId: channel.userChannelId,
            counterpartyNodeId: channel.counterpartyNodeId,
            force: force,
            forceCloseReason: forceCloseReason
        )
    }

    func disconnectPeer(peer: PeerDetails) async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        let uri = "\(peer.nodeId)@\(peer.address)"
        Logger.debug("Disconnecting peer: \(uri)")

        do {
            try await ServiceQueue.background(.ldk) {
                try node.disconnect(nodeId: peer.nodeId)
            }
            Logger.info("Peer disconnected: \(uri)")
        } catch {
            Logger.warn("Peer disconnect error: \(uri)")
            throw error
        }
    }

    func sign(message: String) async throws -> String {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        guard let msg = message.data(using: .utf8) else {
            throw AppError(serviceError: .invalidNodeSigningMessage)
        }

        return try await ServiceQueue.background(.ldk) {
            node.signMessage(msg: [UInt8](msg))
        }
    }

    func openChannel(peer: LnPeer, channelAmountSats: UInt64, pushToCounterpartySats: UInt64? = nil, channelConfig: ChannelConfig? = nil) async throws
        -> UserChannelId
    {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }
        try await Self.waitForWalletSync()

        return try await ServiceQueue.background(.ldk) {
            try node.openChannel(
                nodeId: peer.nodeId,
                address: peer.address,
                channelAmountSats: channelAmountSats,
                pushToCounterpartyMsat: pushToCounterpartySats == nil ? nil : pushToCounterpartySats! * 1000,
                channelConfig: channelConfig
            )
        }
    }

    func dumpLdkLogs() {
        let logFilePath = Logger.sessionLogFile
        let fileURL = URL(fileURLWithPath: logFilePath)

        do {
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            print("*****LDK-NODE LOG******")
            for line in lines.suffix(20) {
                print(line)
            }
        } catch {
            Logger.error(error, context: "failed to load ldk log file: \(logFilePath)")
        }
    }

    func dumpNetworkGraphInfo(bolt11: String) {
        guard let node else {
            Logger.error("Node not available for network graph dump", context: "LightningService")
            return
        }

        let nodeIdPreviewLength = 20
        var sb = ""

        sb += "\n\n=== NETWORK GRAPH DUMP ===\n"

        // 1. Invoice Info
        do {
            let invoice = try Bolt11Invoice.fromStr(invoiceStr: bolt11)
            sb += "\nInvoice Info:\n"
            sb += "  - Payment Hash: \(invoice.paymentHash())\n"
            sb += "  - Invoice: \(bolt11)\n"
        } catch {
            sb += "\nFailed to parse bolt11 invoice: \(error)\n"
        }

        // 2. Our Node Info
        sb += "\nOur Node Info:\n"
        sb += "  - Node ID: \(node.nodeId())\n"

        // 3. Our Channels
        sb += "\nOur Channels:\n"
        let channels = node.listChannels()
        sb += "  Total channels: \(channels.count)\n"

        var totalOutboundMsat: UInt64 = 0
        var totalInboundMsat: UInt64 = 0
        var usableChannels = 0
        var announcedChannels = 0

        for (index, channel) in channels.enumerated() {
            totalOutboundMsat += channel.outboundCapacityMsat
            totalInboundMsat += channel.inboundCapacityMsat
            if channel.isUsable {
                usableChannels += 1
            }
            if channel.isAnnounced {
                announcedChannels += 1
            }

            sb += "  Channel \(index + 1):\n"
            sb += "    - Channel ID: \(channel.channelId)\n"
            sb += "    - Counterparty: \(channel.counterpartyNodeId)\n"
            sb += "    - Ready: \(channel.isChannelReady), Usable: \(channel.isUsable), Announced: \(channel.isAnnounced)\n"
            sb += "    - Outbound: \(channel.outboundCapacityMsat) msat, Inbound: \(channel.inboundCapacityMsat) msat\n"
        }

        sb += "\n  Channel Summary:\n"
        sb += "    - Usable channels: \(usableChannels)/\(channels.count)\n"
        sb += "    - Announced channels: \(announcedChannels)/\(channels.count)\n"
        sb += "    - Total Outbound: \(totalOutboundMsat) msat\n"
        sb += "    - Total Inbound: \(totalInboundMsat) msat\n"

        // 4. Our Peers
        sb += "\nOur Peers:\n"
        let peers = node.listPeers()
        sb += "  Total peers: \(peers.count)\n"

        for (index, peer) in peers.enumerated() {
            let nodeIdPreview = String(peer.nodeId.prefix(nodeIdPreviewLength))
            sb += "  Peer \(index + 1): \(nodeIdPreview)... @ \(peer.address)\n"
        }

        // 5. RGS Configuration
        sb += "\nRGS Configuration:\n"
        sb += "  - RGS Server URL: \(Env.ldkRgsServerUrl ?? "Not configured")\n"

        let nodeStatus = node.status()
        if let rgsTimestamp = nodeStatus.latestRgsSnapshotTimestamp {
            let date = Date(timeIntervalSince1970: TimeInterval(rgsTimestamp))
            let timeAgo = Date().timeIntervalSince(date)
            let hoursAgo = Int(timeAgo / 3600)
            let minutesAgo = Int((timeAgo.truncatingRemainder(dividingBy: 3600)) / 60)

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            formatter.timeZone = TimeZone(abbreviation: "UTC")

            sb += "  - Last RGS Snapshot: \(formatter.string(from: date))\n"
            if hoursAgo > 0 {
                sb += "  - Time since update: \(hoursAgo)h \(minutesAgo)m ago\n"
            } else {
                sb += "  - Time since update: \(minutesAgo)m ago\n"
            }
            sb += "  - Timestamp: \(rgsTimestamp)\n"
        } else {
            sb += "  - Last RGS Snapshot: Never synced\n"
            sb += "  - WARNING: Network graph may be empty or stale!\n"
        }

        // 6. Network Graph Data
        sb += "\nRGS Network Graph Data:\n"
        let networkGraph = node.networkGraph()
        let allNodes = networkGraph.listNodes()
        let allChannels = networkGraph.listChannels()

        sb += "  Total nodes: \(allNodes.count)\n"
        sb += "  Total channels: \(allChannels.count)\n"

        // Show first 10 nodes
        let nodesToShow = min(10, allNodes.count)
        sb += "\n  First \(nodesToShow) nodes:\n"
        for (index, nodeId) in allNodes.prefix(nodesToShow).enumerated() {
            sb += "    \(index + 1). \(nodeId.description)\n"
        }
        if allNodes.count > nodesToShow {
            sb += "    ... and \(allNodes.count - nodesToShow) more nodes\n"
        }

        sb += "\n=== END NETWORK GRAPH DUMP ===\n"

        Logger.info(sb, context: "LightningService")
    }

    func logNetworkGraphInfo() async throws -> String {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        let nodeStatus = node.status()
        let networkGraph = node.networkGraph()
        let allNodes = networkGraph.listNodes()
        let lastRgsSync = nodeStatus.latestRgsSnapshotTimestamp

        var lastRgsSyncString = "Never"
        if let lastRgsSync {
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            dateFormatter.timeZone = TimeZone(abbreviation: "UTC")
            lastRgsSyncString = dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(lastRgsSync)))
        }

        return "Nodes: \(allNodes.count), Last Synced: \(lastRgsSyncString)"
    }

    // MARK: - Configuration Helpers

    private func configureGossipSource(builder: Builder, rgsServerUrl: String?) {
        let rgsUrl = rgsServerUrl ?? Env.ldkRgsServerUrl
        if let rgsUrl, !rgsUrl.isEmpty {
            Logger.info("Using gossip source rgs url: \(rgsUrl)")
            builder.setGossipSourceRgs(rgsServerUrl: rgsUrl)
        } else {
            Logger.info("Using gossip source p2p")
            builder.setGossipSourceP2p()
        }
    }
}

// MARK: UI Helpers (Published via WalletViewModel)

extension LightningService {
    struct ProbeDispatch {
        let paymentIds: Set<PaymentId>
    }

    var nodeId: String? {
        node?.nodeId()
    }

    var hasNode: Bool {
        node != nil
    }

    var hasPendingRestart: Bool {
        restartLock.withLock { pendingRestarts > 0 }
    }

    /// Use cached values to avoid blocking LDK calls on main thread
    @MainActor var balances: BalanceDetails? {
        cachedBalances
    }

    @MainActor var status: NodeStatus? {
        cachedStatus
    }

    @MainActor var peers: [PeerDetails]? {
        cachedPeers
    }

    @MainActor var channels: [ChannelDetails]? {
        cachedChannels
    }

    /// The wallet's balances with its spendable outputs, read until the outputs before and after the balances agree, so
    /// the outputs match what the balances include. Both come from the wallet's current view, which drops a transaction
    /// evicted from the mempool, unlike the payment store. After three tries the last outputs read are used. Both
    /// are kept as the cached ones, so nothing goes back to an earlier read. `readAt` is as `balancesReadAt`.
    func balancesAndOutputs() async -> (readAt: ContinuousClock.Instant, balances: BalanceDetails, outputs: [SpendableUtxo])? {
        let wipes = await MainActor.run { wipeCount }
        guard let node else { return nil }
        let read = try? await ServiceQueue.background(.ldk) {
            let outpoints: ([SpendableUtxo]) -> Set<String> = { Set($0.map { "\($0.outpoint.txid):\($0.outpoint.vout)" }) }
            var outputs = try node.onchainPayment().listSpendableOutputs()
            var (readAt, balances) = (ContinuousClock.now, node.listBalances())
            for _ in 0 ..< 3 {
                let outputsAfter = try node.onchainPayment().listSpendableOutputs()
                if outpoints(outputsAfter) == outpoints(outputs) {
                    break
                }
                outputs = outputsAfter
                (readAt, balances) = (ContinuousClock.now, node.listBalances())
            }
            return (readAt: readAt, balances: balances, outputs: outputs)
        }
        return await MainActor.run {
            if let read, wipes == wipeCount, read.readAt >= balancesReadAt {
                (cachedBalances, cachedOutputs, balancesReadAt) = (read.balances, read.outputs, read.readAt)
            }
            return read
        }
    }

    func listPayments() async -> [PaymentDetails]? {
        try? await ServiceQueue.background(.ldk) { [self] in
            nodePaymentsInQueue()
        }
    }

    /// The node's payment list for what already runs in its queue, as `onAdmitted` of a send over it does.
    func nodePaymentsInQueue() -> [PaymentDetails]? {
        node?.listPayments()
    }

    /// Whether the node ever synced its on-chain wallet. Until then, as right after a restore, it lists none of its
    /// on-chain payments.
    func hasSyncedOnchain() async -> Bool {
        await lastOnchainSync() != nil
    }

    /// When the node last synced its on-chain wallet, in this run or an earlier one, in Unix seconds.
    func lastOnchainSync() async -> UInt64? {
        await (try? ServiceQueue.background(.ldk) { [self] in
            node?.status().latestOnchainWalletSyncTimestamp
        }) ?? nil
    }

    /// Refresh all cached values asynchronously
    /// Fetches from LDK on background queue, updates cache on main actor
    func refreshCache() async {
        // Skip if node isn't set up yet - don't block on the LDK queue
        guard let node else { return }

        do {
            let wipes = await MainActor.run { wipeCount }
            let move = lastSparkMove
            // A report from during a move can miss the money, so the total never counts it, not even in the next launch
            let isMoving = sparkMovesUnderWay.withLock { $0 > 0 }
            // Fetch all values in a single background queue call
            let (readAt, newStatus, newBalances, newPeers, newChannels) = try await ServiceQueue.background(.ldk) {
                (
                    ContinuousClock.now,
                    node.status(),
                    node.listBalances(),
                    node.listPeers(),
                    node.listChannels()
                )
            }

            // Update cache on main actor
            await MainActor.run {
                // A node released meanwhile would put back the status its stop cleared
                guard isConfigured(node) else { return }
                cachedStatus = newStatus
                let isCurrent = !isMoving && move == lastSparkMove
                // One from before or during a move can get here after a later one, which then stays
                let isLatest = readAt >= balancesReadAt
                if isLatest {
                    // Outputs of another balance can hold one that is gone.
                    if newBalances.totalOnchainBalanceSats != cachedBalances?.totalOnchainBalanceSats {
                        cachedOutputs = []
                    }
                    (cachedBalances, balancesReadAt) = (newBalances, readAt)
                }
                // A node whose start failed, or that stopped itself, answers with what it knew before the move
                if isCurrent, isLatest, newStatus.isRunning, hasSynced(since: move, syncedAt: newStatus.latestOnchainWalletSyncTimestamp) {
                    sparkMoveBeforeBalances = move
                }
                cachedPeers = newPeers
                cachedChannels = newChannels
                // This read can be older than the one that saved a new channel, so it never saves none. A count too high
                // only has a payment wait for the node.
                if !newChannels.isEmpty {
                    keepChannelCount(newChannels.count, readAfterWipes: wipes)
                }
            }
        } catch {
            Logger.error("Failed to refresh cache: \(error)", context: "LightningService")
        }
    }

    /// Clear cached values - only call when wiping storage or resetting the wallet.
    @MainActor
    func clearCache() {
        wipeCount += 1
        cachedStatus = nil
        cachedBalances = nil
        cachedOutputs = []
        cachedPeers = nil
        cachedChannels = nil
    }

    /// Sets up a test's own node, or none.
    func setNodeForTesting(_ node: Node?) {
        setupLock.withLock { configuredNode = node.map { ($0, "") } }
    }

    /// Replaces the cached status in tests, which have no node to read one from.
    @MainActor
    func setCachedStatusForTesting(_ status: NodeStatus?) {
        cachedStatus = status
    }

    /// Replaces the cached balances in tests, which have no node to read them from.
    @MainActor
    func setCachedBalancesForTesting(_ balances: BalanceDetails?) {
        (cachedBalances, balancesReadAt, sparkMoveBeforeBalances) = (balances, .now, lastSparkMove)
    }

    /// Replaces the cached channels in tests, which have no node to read them from.
    @MainActor
    func setCachedChannelsForTesting(_ channels: [ChannelDetails]?) {
        cachedChannels = channels
    }

    /// Get balance for a specific address in satoshis
    /// - Parameter address: The Bitcoin address to check
    /// - Returns: The current balance in satoshis
    /// - Throws: AppError if node is not setup
    func getAddressBalance(address: String) async throws -> UInt64 {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            try node.getAddressBalance(addressStr: address)
        }
    }

    func getBalanceForAddressType(_ addressType: LDKNode.AddressType) async throws -> AddressTypeBalance {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await Self.afterWalletSyncs {
            try node.getBalanceForAddressType(addressType: addressType)
        }
    }

    func addAddressTypeToMonitor(_ addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool = { true }) async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: currentWalletIndex)) else {
            throw CustomServiceError.mnemonicNotFound
        }
        let passphraseRaw = try? Keychain.loadString(key: .bip39Passphrase(index: currentWalletIndex))
        let passphrase = passphraseRaw?.isEmpty == true ? nil : passphraseRaw

        try await Self.afterWalletSyncs {
            guard isCurrent() else { throw CancellationError() }
            try node.addAddressTypeToMonitorWithMnemonic(addressType: addressType, mnemonic: mnemonic, passphrase: passphrase)
        }
    }

    func removeAddressTypeFromMonitor(_ addressType: LDKNode.AddressType) async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        try await Self.afterWalletSyncs {
            try node.removeAddressTypeFromMonitor(addressType: addressType)
        }
    }

    func listMonitoredAddressTypes() -> [LDKNode.AddressType] {
        guard let node else { return [] }
        return node.listMonitoredAddressTypes()
    }

    func setPrimaryAddressType(_ addressType: LDKNode.AddressType) async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: currentWalletIndex)) else {
            throw CustomServiceError.mnemonicNotFound
        }
        let passphraseRaw = try? Keychain.loadString(key: .bip39Passphrase(index: currentWalletIndex))
        let passphrase = passphraseRaw?.isEmpty == true ? nil : passphraseRaw

        // A sync in flight would apply its result to the new type and skip that type's first full scan.
        try await Self.afterWalletSyncs {
            try node.setPrimaryAddressTypeWithMnemonic(addressType: addressType, mnemonic: mnemonic, passphrase: passphrase)
        }
    }

    /// Sum of spendable on-chain balance for non-legacy address types (selected + monitored), for channel funding.
    /// - Parameters:
    ///   - selectedType: Current primary address type.
    ///   - monitoredTypes: Address types currently monitored (from settings).
    func getChannelFundableBalance(selectedType: LDKNode.AddressType, monitoredTypes: [LDKNode.AddressType]) async throws -> UInt64 {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        var typesToSum = Set<LDKNode.AddressType>()
        if selectedType != .legacy {
            typesToSum.insert(selectedType)
        }
        for type in monitoredTypes where type != .legacy {
            typesToSum.insert(type)
        }

        var totalFundable: UInt64 = 0

        for addressType in typesToSum {
            do {
                let balance = try await ServiceQueue.background(.ldk) {
                    try node.getBalanceForAddressType(addressType: addressType)
                }
                totalFundable += balance.spendableSats
            } catch {
                Logger.warn("Failed to get balance for \(addressType) when calculating channel fundable balance: \(error)")
            }
        }

        return totalFundable
    }

    /// Builds the node config. LSP peers are not trusted for zero-conf channels or to broadcast our force
    /// closes: Blocktank no longer serves channels, so our node must broadcast and fee-bump its own closes.
    static func nodeConfig(walletIndex: Int) -> Config {
        var config = defaultConfig()
        config.storageDirPath = Env.ldkStorage(walletIndex: walletIndex).path
        config.network = Env.network
        config.probingLiquidityLimitMultiplier = 1
        config.trustedPeers0conf = []
        config.anchorChannelsConfig = .init(
            trustedPeersNoReserve: [],
            perChannelReserveSats: 1
        )
        config.includeUntrustedPendingInSpendable = true
        return config
    }

    /// Reads selected and monitored address types from UserDefaults and keeps native SegWit enabled
    /// so delayed Blocktank refund payments remain detectable.
    static func addressTypeStateFromUserDefaults(_ defaults: UserDefaults = .standard)
        -> (selectedType: LDKNode.AddressType, monitoredTypes: [LDKNode.AddressType])
    {
        let selectedType = LDKNode.AddressType.fromStorage(defaults.string(forKey: "selectedAddressType"))
        let monitoredString = defaults.string(forKey: "addressTypesToMonitor") ?? "nativeSegwit"
        var monitoredTypes = LDKNode.AddressType.parseCommaSeparated(monitoredString)
        if !monitoredTypes.contains(.nativeSegwit) {
            monitoredTypes.append(.nativeSegwit)
            defaults.set(monitoredTypes.map(\.stringValue).joined(separator: ","), forKey: "addressTypesToMonitor")
        }
        return (selectedType, monitoredTypes)
    }

    @MainActor var channelCacheCount: Int {
        channelCache.count
    }
}

// MARK: Events

extension LightningService {
    /// Delivers a channel-free rail's payment as an LDK event, so flows that wait on node events cover both rails.
    /// Sets the callback node and rail events are delivered to, and delivers the rail events that arrived before it.
    func setEventCallback(_ onEvent: @escaping @MainActor (Event) -> Void) {
        eventCallbackLock.withLock { storedEventCallback = onEvent }
        if Thread.isMainThread {
            MainActor.assumeIsolated { deliverWaitingRailEvents() }
        } else {
            Task { @MainActor in deliverWaitingRailEvents() }
        }
    }

    /// The events leave the queue only as they are handled, so a retry that starts before that still drops an earlier
    /// attempt's failure.
    @MainActor private func deliverWaitingRailEvents() {
        let waiting = eventCallbackLock.withLock { () -> (events: [Event], callback: @MainActor (Event) -> Void)? in
            guard let callback = storedEventCallback else { return nil }
            defer { pendingChannelFreeRailEvents = [] }
            return (pendingChannelFreeRailEvents, callback)
        }
        guard let waiting else { return }
        waiting.events.forEach(waiting.callback)
    }

    /// Whether a rail event has to wait: there is no callback, or earlier events still wait for theirs to handle them.
    /// Callers hold `eventCallbackLock`.
    private var railEventsWait: Bool {
        storedEventCallback == nil || !pendingChannelFreeRailEvents.isEmpty
    }

    /// The node's event callback runs on the main actor; rail events from elsewhere hop there, in order.
    private static func deliverOnMainActor(_ events: [Event], to callback: @escaping @MainActor (Event) -> Void) {
        guard !events.isEmpty else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { events.forEach(callback) }
        } else {
            Task { @MainActor in events.forEach(callback) }
        }
    }

    /// Drops the event callback and the rail events waiting for it.
    func clearEventCallback() {
        eventCallbackLock.withLock {
            storedEventCallback = nil
            pendingChannelFreeRailEvents = []
        }
    }

    /// Spark runs before the node starts, so its events wait until the node's event callback is set rather than being lost.
    /// `paymentCreatedAt` is when Spark created the payment the event is about, in seconds since 1970.
    func emitChannelFreeRailEvent(_ event: Event, paymentCreatedAt: UInt64? = nil) {
        switch event {
        case let .paymentFailed(_, paymentHash?, _):
            // An attempt before the send Spark hasn't settled yet ended: that send may still pay, so nothing changes.
            // Otherwise the event settles a send whose outcome was unknown, so retries of its invoice are no longer held.
            guard endRailSendByFailure(paymentHash: paymentHash, createdAt: paymentCreatedAt) else {
                Logger.info("Ignored a Spark failure of an attempt before an unsettled send: \(event)", context: "LightningService")
                return
            }
            // The failure of the send itself, which may arrive while its send call is still returning.
            releaseRailAttempt(paymentHash: paymentHash, unlessInFlight: false)
        case let .paymentSuccessful(_, paymentHash, _, feePaidMsat):
            // Before the hold ends, so no lookup in between takes an earlier attempt's failure for this one's.
            noteReportedPaid(paymentHash, feePaidMsat: feePaidMsat)
            endRailSendUncertainty(paymentHash: paymentHash)
        default:
            break
        }
        if isStaleFailure(event, from: .channelFree) {
            Logger.info("Ignored a Spark failure for a payment retried over a channel: \(event)", context: "LightningService")
            return
        }
        noteEnd(event)
        let callback = eventCallbackLock.withLock { () -> (@MainActor (Event) -> Void)? in
            guard railEventsWait else { return storedEventCallback }
            // Paid after all, so a failure of the invoice that still waits was an earlier attempt's. Its end is this event.
            if case let .paymentSuccessful(_, paidHash, _, _) = event {
                dropWaitingRailFailures(paymentHash: paidHash)
            }
            pendingChannelFreeRailEvents.append(event)
            return nil
        }
        if let callback {
            Self.deliverOnMainActor([event], to: callback)
        }
    }

    /// Passes `event` to the app without settling any hold, as for a send whose hold already ended.
    private func deliverChannelFreeRailEvent(_ event: Event) {
        if let callback = railEventCallback(for: event) {
            Self.deliverOnMainActor([event], to: callback)
        }
    }

    /// The callback that `event` of the rail goes to; nil when the event waits instead.
    private func railEventCallback(for event: Event) -> (@MainActor (Event) -> Void)? {
        noteEnd(event)
        return eventCallbackLock.withLock {
            guard railEventsWait else { return storedEventCallback }
            pendingChannelFreeRailEvents.append(event)
            return nil
        }
    }

    /// Callers hold `eventCallbackLock`.
    private func dropWaitingRailFailures(paymentHash hash: String) {
        pendingChannelFreeRailEvents.removeAll {
            guard case let .paymentFailed(paymentId, paymentHash, _) = $0 else { return false }
            return (paymentHash ?? paymentId)?.lowercased() == hash.lowercased()
        }
    }

    func noteAttempt(on rail: LightningPaymentRail, paymentHash: String) {
        eventCallbackLock.withLock {
            attemptRails[paymentHash.lowercased()] = rail
            nodeFailureReasons[paymentHash.lowercased()] = nil
            // An earlier attempt's, which would read as the end of this one.
            dropWaitingRailFailures(paymentHash: paymentHash)
        }
    }

    func noteNodeFailure(_ event: Event) {
        guard case let .paymentFailed(paymentId, paymentHash, reason) = event, let hash = paymentHash ?? paymentId else { return }
        eventCallbackLock.withLock { nodeFailureReasons[hash.lowercased()] = reason }
    }

    /// Why the node's latest attempt to pay `paymentHash` failed, nil when it gave no reason since launch.
    func nodeFailureReason(paymentHash: String) -> PaymentFailureReason? {
        eventCallbackLock.withLock { nodeFailureReasons[paymentHash.lowercased()] }
    }

    private func noteAttempt(on rail: LightningPaymentRail, bolt11: String) {
        guard let hash = try? Bolt11Invoice.fromStr(invoiceStr: bolt11).paymentHash() else { return }
        noteAttempt(on: rail, paymentHash: String(hash))
    }

    /// The rail the latest attempt to pay `paymentHash` went out on, nil when none went out since launch.
    func attemptRail(paymentHash: String) -> LightningPaymentRail? {
        eventCallbackLock.withLock { attemptRails[paymentHash.lowercased()] }
    }

    /// A failure `rail` reports for a payment whose latest attempt went out on the other rail: it ended an earlier
    /// attempt, so it must not settle the retry.
    func isStaleFailure(paymentHash: String, from rail: LightningPaymentRail) -> Bool {
        guard let current = attemptRail(paymentHash: paymentHash) else { return false }
        return current != rail
    }

    func isStaleFailure(_ event: Event, from rail: LightningPaymentRail) -> Bool {
        guard case let .paymentFailed(paymentId, paymentHash, _) = event, let hash = paymentHash ?? paymentId else { return false }
        return isStaleFailure(paymentHash: hash, from: rail)
    }

    /// Whether Spark's list is complete up to `seconds`, by a wallet sync later than that.
    func channelFreeRailHasSynced(after seconds: UInt64) async -> Bool {
        await (channelFreeRail ?? channelFreePaymentHistory)?.hasSynced(after: seconds) ?? false
    }

    /// The rail's Lightning payments, none where the rail doesn't run; throws when the rail could not list them, runs
    /// here but isn't connected, or no sync has reached it yet, so a payment it may hold is never read as one it never
    /// made.
    func channelFreeRailPayments() async throws -> [ChannelFreeRailPayment] {
        // During an emergency exit Spark is off the rail but still lists the payments it made.
        if let rail = channelFreeRail ?? channelFreePaymentHistory {
            // A restored wallet fills its list on its first sync, so before a sync reaches Spark a missing send proves
            // nothing.
            guard await rail.hasSynced(after: nil) else { throw ChannelFreeRailUnavailable() }
            // Read before the listing, so a sync that ends while it is read can't settle a send the listing predates,
            // and a hold taken meanwhile reads as taken during the read.
            let mark = attemptMark
            let heldBefore = railSendHolds
            let unsettledBefore = await unsettledUncertainRailSends()
            let kept = unexpiredRailAttempts()
            let payments = try await rail.lightningPayments()
            // A send Spark lists a settled attempt of is no longer held; the others read pending until then.
            settleListedRailSends(payments, heldBefore: heldBefore)
            let holdsAfter = eventCallbackLock.withLock { uncertainRailSendFailedAt() }
            let stillUnsettled = Set(holdsAfter.keys)
            // A hold that ended during the read without its result in the list (a success Spark lists later) stays
            // pending, so it never reads as an earlier attempt's failure.
            let unsettled = unsettledBefore.filter {
                stillUnsettled.contains($0.paymentHash)
                    || !Self.listsResult(payments, paymentHash: $0.paymentHash, startedAt: heldBefore[$0.paymentHash])
            }
            // A retry in flight during the read, or that took a hold or recorded its attempt meanwhile, is one this list
            // predates, so it reads pending until a later list shows its result, also when it already ended.
            let unsettledHashes = Set(unsettled.map { $0.paymentHash.lowercased() })
            let recordedDuringRead = eventCallbackLock.withLock { attemptsLive(since: mark, key: Self.railAttemptsKey) }
            let paidHashes = Set(payments.filter { $0.direction == .outbound && $0.status == .succeeded }.map { $0.paymentHash.lowercased() })
            let heldDuringRead = Set(holdsAfter.filter { heldBefore[$0.key] != $0.value }.keys)
                .union(recordedDuringRead.subtracting(paidHashes))
                .subtracting(unsettledHashes).sorted()
                .map { ChannelFreeRailPayment(paymentHash: $0, direction: .outbound, status: .pending, preimage: nil) }
            if let since = sparkHistoryUnseededSince, await rail.hasSynced(after: UInt64(clamping: since)) {
                // Kept, so after a relaunch the sends Spark listed hold the node until Spark syncs again.
                let seeded = payments.filter { $0.direction == .outbound && $0.status != .failed }.map { $0.paymentHash.lowercased() }
                eventCallbackLock.withLock {
                    let hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
                    let added = Array(Set(seeded).subtracting(hashes)).sorted()
                    railAttemptsStore.set(added + hashes, forKey: Self.railAttemptsKey)
                }
                clearSparkHistoryUnseeded()
            }
            let listed = Set((payments + unsettled + heldDuringRead).filter { $0.direction == .outbound }.map { $0.paymentHash.lowercased() })
            let unlisted = kept.subtracting(listed).sorted()
                .map { ChannelFreeRailPayment(paymentHash: $0, direction: .outbound, status: .pending, preimage: nil) }
            return payments + unsettled + heldDuringRead + unlisted
        }
        if await channelFreeRailSupported() {
            throw ChannelFreeRailUnavailable()
        }
        return []
    }

    func persistOnchainActivity(_ operation: () async throws -> Void) async throws {
        try await operation()
        await onchainActivityStored?()
    }

    /// Polls instead of awaiting `nextEventAsync()`: that call cannot be cancelled and never returns once its node stops, so it would keep
    /// the stopped node, its runtime and this loop alive. The loop ends once `node` is no longer the current node.
    /// Returns the loop it started, or nil when `node` is no longer the configured node.
    @discardableResult
    private func listenForEvents(for node: Node) -> Task<Void, Never>? {
        // Taken in the order `configuredNode` takes them on a node change, so a start that lost its node to a newer one cannot
        // replace that node's loop.
        setupLock.lock()
        defer { setupLock.unlock() }
        guard configuredNode?.node === node else {
            Logger.info("Skipped the event loop of a replaced node", context: "LightningService")
            return nil
        }
        eventLoopLock.lock()
        defer { eventLoopLock.unlock() }
        let previousLoop = eventLoop?.task
        previousLoop?.cancel()
        // A loop of this node that a stop is still waiting for ends first too.
        let stoppingLoop = stoppedEventLoop?.node === node ? stoppedEventLoop?.task : nil
        let task = Task {
            // The previous loop finishes the event it took first, so both never handle the same event.
            await previousLoop?.value
            await stoppingLoop?.value
            while !Task.isCancelled, self.node === node {
                guard let event = node.nextEvent() else {
                    try? await Task.sleep(for: Self.eventPollInterval)
                    continue
                }

                do {
                    try node.eventHandled()
                } catch {
                    Logger.error(error, context: "node.eventHandled()")
                    // A node that panicked refuses the event, which stays first in the queue and would come back at once,
                    // so leave it for the next node. A running node whose write failed has removed it, and an equal
                    // event may follow, as may one while this loop runs before the node's start returns.
                    if node.nextEvent() == event, self.setupLock.withLock({ self.startTriedNode === node }), !node.status().isRunning {
                        Logger.warn("Event loop stopping: node refused a handled event", context: "LightningService")
                        break
                    }
                }

                if case .channelReady = event {
                    await refreshChannelCache()
                }

                if self.isStaleFailure(event, from: .ldk) {
                    Logger.info("Ignored an LDK failure for a payment retried over Spark: \(event)", context: "LightningService")
                    continue
                }

                self.noteNodeFailure(event)

                // Recorded before the app handles the event, which reads it.
                if case let .syncCompleted(syncType, syncedBlockHeight) = event, OnchainSyncTracker.isOnchain(syncType) {
                    self.recordOnchainSync(syncType, height: syncedBlockHeight, hasAdditionalWallets: node.listOnchainWalletAccounts().count > 1)
                }

                self.noteEnd(event)

                // Read per event, so a callback set or cleared after the loop started applies to the next event.
                await self.eventCallbackLock.withLock { self.storedEventCallback }?(event)

                switch event {
                case let .paymentSuccessful(paymentId, paymentHash, _, feePaidMsat):
                    Logger.info("✅ Payment successful: paymentId: \(paymentId ?? "?") paymentHash: \(paymentHash) feePaidMsat: \(feePaidMsat ?? 0)")
                    Task {
                        let hash = paymentId ?? paymentHash
                        do {
                            try await CoreService.shared.activity.handlePaymentEvent(paymentHash: hash)
                        } catch {
                            Logger.error("Failed to handle payment success for \(hash): \(error)", context: "LightningService")
                        }
                    }
                case let .paymentFailed(paymentId, paymentHash, reason):
                    Logger.info(
                        "❌ Payment failed: paymentId: \(paymentId ?? "?") paymentHash: \(paymentHash ?? "") reason: \(reason.debugDescription)"
                    )
                    Task {
                        if let hash = paymentId ?? paymentHash {
                            do {
                                try await CoreService.shared.activity.handlePaymentEvent(paymentHash: hash)
                            } catch {
                                Logger.error("Failed to handle payment failure for \(hash): \(error)", context: "LightningService")
                            }
                        } else {
                            Logger.warn("No paymentId or paymentHash available for failed payment", context: "LightningService")
                        }
                    }
                case let .paymentReceived(paymentId, paymentHash, amountMsat, _):
                    Logger.info("🤑 Payment received: paymentId: \(paymentId ?? "?") paymentHash: \(paymentHash) amountMsat: \(amountMsat)")
                    Task {
                        let hash = paymentId ?? paymentHash
                        do {
                            try await CoreService.shared.activity.handlePaymentEvent(paymentHash: hash)
                        } catch {
                            Logger.error("Failed to handle payment received for \(hash): \(error)", context: "LightningService")
                        }
                    }
                case let .paymentClaimable(paymentId, paymentHash, claimableAmountMsat, _, _):
                    Logger.info(
                        "🫰 Payment claimable: paymentId: \(paymentId) paymentHash: \(paymentHash) claimableAmountMsat: \(claimableAmountMsat)"
                    )
                case let .probeSuccessful(paymentId, paymentHash, _):
                    Logger.info("🤑 Probe successful: paymentId: \(paymentId) paymentHash: \(paymentHash)")
                case let .probeFailed(paymentId, paymentHash, shortChannelId, _):
                    Logger
                        .info(
                            "❌ Probe failed: paymentId: \(paymentId) paymentHash: \(paymentHash) shortChannelId: \(String(describing: shortChannelId))"
                        )
                // Payment claimable doesn't need activity update - it's still pending
                // The payment will be updated when it succeeds or fails via paymentSuccessful/paymentFailed events
                case let .channelPending(channelId, userChannelId, formerTemporaryChannelId, counterpartyNodeId, fundingTxo):
                    Logger.info(
                        "⏳ Channel pending: channelId: \(channelId) userChannelId: \(userChannelId) formerTemporaryChannelId: \(formerTemporaryChannelId) counterpartyNodeId: \(counterpartyNodeId) fundingTxo: \(fundingTxo)"
                    )
                    await refreshChannelCache()
                case let .channelReady(channelId, userChannelId, counterpartyNodeId, fundingTxo):
                    Logger.info(
                        "👐 Channel ready: channelId: \(channelId) userChannelId: \(userChannelId) counterpartyNodeId: \(counterpartyNodeId ?? "?") fundingTxo: \(fundingTxo != nil ? "\(fundingTxo!.txid):\(fundingTxo!.vout)" : "nil")"
                    )
                case let .channelClosed(channelId, userChannelId, counterpartyNodeId, reason):
                    let reasonString = reason.map { String(describing: $0) } ?? ""
                    Logger.info(
                        "⛔ Channel closed: channelId: \(channelId) userChannelId: \(userChannelId) counterpartyNodeId: \(counterpartyNodeId ?? "?") reason: \(reasonString)"
                    )

                    let channelIdString = channelId.description
                    let channel = await MainActor.run {
                        channelCache[channelIdString]
                    }

                    if let channel {
                        await registerClosedChannel(channel: channel, reason: reasonString)
                        _ = await MainActor.run {
                            channelCache.removeValue(forKey: channelIdString)
                        }
                    } else {
                        Logger.error(
                            "Could not find channel details for closed channel: channelId=\(channelIdString) userChannelId=\(userChannelId) in cache",
                            context: "LightningService"
                        )
                    }
                case .paymentForwarded:
                    break

                // MARK: New Onchain Transaction Events

                case let .onchainTransactionReceived(txid, details):
                    Logger.info("📥 Onchain transaction received: txid=\(txid) amountSats=\(details.amountSats)")
                    Task {
                        await self.onchainTransactionReceived?(txid)
                        do {
                            try await self.persistOnchainActivity {
                                try await CoreService.shared.activity.handleOnchainTransactionReceived(txid: txid, details: details)
                            }
                        } catch {
                            Logger.error("Failed to handle transaction received for \(txid): \(error)", context: "LightningService")
                        }
                    }
                case let .onchainTransactionConfirmed(txid, _, blockHeight, _, details):
                    Logger.info("✅ Onchain transaction confirmed: txid=\(txid) blockHeight=\(blockHeight) amountSats=\(details.amountSats)")
                    Task {
                        if let onchainTransactionConfirmed = self.onchainTransactionConfirmed {
                            await onchainTransactionConfirmed(txid)
                        }
                        do {
                            try await self.persistOnchainActivity {
                                try await CoreService.shared.activity.handleOnchainTransactionConfirmed(
                                    txid: txid,
                                    details: details
                                )
                            }
                        } catch {
                            Logger.error("Failed to handle transaction confirmed for \(txid): \(error)", context: "LightningService")
                        }
                    }
                case let .onchainTransactionReplaced(txid, conflicts):
                    Logger.info("🔄 Onchain transaction replaced (RBF): txid=\(txid) by \(conflicts.count) conflict(s)")
                    Task {
                        do {
                            try await self.persistOnchainActivity {
                                try await CoreService.shared.activity.handleOnchainTransactionReplaced(txid: txid, conflicts: conflicts)
                            }
                        } catch {
                            Logger.error("Failed to handle transaction replaced for \(txid): \(error)", context: "LightningService")
                        }
                    }
                case let .onchainTransactionReorged(txid):
                    Logger.warn("⚠️ Onchain transaction reorged (unconfirmed): txid=\(txid)")
                    Task {
                        do {
                            try await self.persistOnchainActivity {
                                try await CoreService.shared.activity.handleOnchainTransactionReorged(txid: txid)
                            }
                        } catch {
                            Logger.error("Failed to handle transaction reorged for \(txid): \(error)", context: "LightningService")
                        }
                    }
                case let .onchainTransactionEvicted(txid):
                    Logger.warn("🗑️ Onchain transaction removed from mempool: txid=\(txid)")
                    Task {
                        do {
                            try await self.persistOnchainActivity {
                                try await CoreService.shared.activity.handleOnchainTransactionEvicted(txid: txid)
                            }
                        } catch {
                            Logger.error("Failed to handle transaction evicted for \(txid): \(error)", context: "LightningService")
                        }
                    }

                // MARK: Sync Events

                case let .syncProgress(syncType, progressPercent, currentBlockHeight, targetBlockHeight):
                    Logger
                        .debug(
                            "🔄 Sync progress: type=\(syncType) progress=\(progressPercent)% current=\(currentBlockHeight) target=\(targetBlockHeight)"
                        )
                case let .syncCompleted(syncType, syncedBlockHeight):
                    Logger.info("✅ Sync completed: type=\(syncType) height=\(syncedBlockHeight)")
                    // Send sync status update - PassthroughSubject is thread-safe
                    syncStatusChangedSubject.send(UInt64(Date().timeIntervalSince1970))

                // MARK: Balance Events

                case let .balanceChanged(oldSpendableOnchain, newSpendableOnchain, _, _, oldLightning, newLightning):
                    Logger
                        .info("💰 Balance changed: onchain=\(oldSpendableOnchain)->\(newSpendableOnchain) lightning=\(oldLightning)->\(newLightning)")

                // MARK: Splice Events

                case let .splicePending(channelId, userChannelId, counterpartyNodeId, newFundingTxo):
                    Logger
                        .info(
                            "🔀 Splice pending: channelId=\(channelId) userChannelId=\(userChannelId) counterpartyNodeId=\(counterpartyNodeId) newFundingTxo=\(newFundingTxo)"
                        )
                    await refreshChannelCache()
                case let .spliceFailed(channelId, userChannelId, counterpartyNodeId, abandonedFundingTxo):
                    Logger
                        .warn(
                            "❌ Splice failed: channelId=\(channelId) userChannelId=\(userChannelId) counterpartyNodeId=\(counterpartyNodeId) abandonedFundingTxo=\(abandonedFundingTxo != nil ? "\(abandonedFundingTxo!.txid):\(abandonedFundingTxo!.vout)" : "nil")"
                        )
                }
            }
        }
        eventLoop = (node, task)
        return task
    }

    /// Cancels the current loop unless it serves `node`, the newly configured node.
    private func cancelEventLoop(unlessServing node: Node?) {
        eventLoopLock.withLock {
            guard let current = eventLoop, current.node !== node else { return }
            current.task.cancel()
            eventLoop = nil
        }
    }

    /// Ends `node`'s event loop and waits for it, sharing the wait with a concurrent stop of the same node. A loop serving
    /// another node is left running.
    /// With `loop`, ends the current loop only while it is that loop, so a failed start never ends another start's loop.
    private func endEventLoop(of node: Node, onlyIf loop: Task<Void, Never>? = nil) async {
        let task: Task<Void, Never>? = eventLoopLock.withLock {
            if let current = eventLoop, current.node === node, loop == nil || current.task == loop {
                current.task.cancel()
                eventLoop = nil
                stoppedEventLoop = current
            }
            guard let stopped = stoppedEventLoop, stopped.node === node else { return nil }
            return stopped.task
        }
        guard let task else { return }
        if await !Self.waitForEnd(of: task, timeout: Self.eventLoopStopTimeout) {
            Logger.warn("Event loop of the stopped node did not end in time", context: "LightningService")
        }
        eventLoopLock.withLock {
            if stoppedEventLoop?.task == task {
                stoppedEventLoop = nil
            }
        }
    }

    /// Returns whether `task` ended within `timeout`.
    static func waitForEnd(of task: Task<Void, Never>, timeout: Duration) async -> Bool {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { continuation in
            let resume = { (ended: Bool) in
                let first = resumed.withLock { resumed in
                    defer { resumed = true }
                    return !resumed
                }
                if first {
                    continuation.resume(returning: ended)
                }
            }
            let timer = Task {
                // A sleep cancelled because the task ended reports nothing, so it cannot win the race as a timeout.
                do {
                    try await Task.sleep(for: timeout)
                    resume(false)
                } catch {}
            }
            Task {
                await task.value
                resume(true)
                timer.cancel()
            }
        }
    }

    /// Whether `error` from `node.start()`, possibly wrapped by `ServiceQueue`, says the node is already running.
    static func isAlreadyRunning(_ error: Error) -> Bool {
        guard let nodeError = ((error as? AppError)?.underlyingError ?? error) as? NodeError else {
            return false
        }
        if case .AlreadyRunning = nodeError {
            return true
        }
        return false
    }

    private func registerClosedChannel(
        channel: ChannelDetails,
        reason: String
    ) async {
        do {
            let channelName: String
            if let scidAlias = channel.inboundScidAlias {
                channelName = String(scidAlias)
            } else {
                let channelIdString = channel.channelId.description
                let prefix = String(channelIdString.prefix(10))
                channelName = "\(prefix)…"
            }

            guard let fundingTxo = channel.fundingTxo else {
                Logger.error("Channel has no funding transaction", context: "LightningService")
                return
            }

            let closedChannel = ClosedChannelDetails(
                channelId: channel.channelId.description,
                counterpartyNodeId: channel.counterpartyNodeId.description,
                fundingTxoTxid: fundingTxo.txid.description,
                fundingTxoIndex: fundingTxo.vout,
                channelValueSats: channel.channelValueSats,
                closedAt: UInt64(Date().timeIntervalSince1970),
                outboundCapacityMsat: channel.outboundCapacityMsat,
                inboundCapacityMsat: channel.inboundCapacityMsat,
                counterpartyUnspendablePunishmentReserve: channel.counterpartyUnspendablePunishmentReserve,
                unspendablePunishmentReserve: channel.unspendablePunishmentReserve ?? 0,
                forwardingFeeProportionalMillionths: channel.config.forwardingFeeProportionalMillionths,
                forwardingFeeBaseMsat: channel.config.forwardingFeeBaseMsat,
                channelName: channelName,
                channelClosureReason: reason
            )

            try await CoreService.shared.activity.upsertClosedChannel(closedChannel)
            Logger.info("Registered closed channel: \(channel.userChannelId)", context: "LightningService")
        } catch {
            Logger.error("Failed to register closed channel: \(error)", context: "LightningService")
        }
    }
}

// MARK: UTXO selection

extension LightningService {
    func listSpendableOutputs() async throws -> [SpendableUtxo] {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            try node.onchainPayment().listSpendableOutputs()
        }
    }

    func selectUtxosWithAlgorithm(
        targetAmountSats: UInt64, satsPerVbyte: UInt32, coinSelectionAlgorythm: CoinSelectionAlgorithm, utxos: [SpendableUtxo]?
    ) async throws -> [SpendableUtxo] {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            try node.onchainPayment()
                .selectUtxosWithAlgorithm(
                    targetAmountSats: targetAmountSats,
                    feeRate: Self.convertVByteToKwu(satsPerVByte: satsPerVbyte),
                    algorithm: coinSelectionAlgorythm,
                    utxos: utxos
                )
        }
    }
}

// MARK: Boost txs

extension LightningService {
    func bumpFeeByRbf(txid: String, satsPerVbyte: UInt32) async throws -> Txid {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }
        try await Self.waitForWalletSync()

        return try await ServiceQueue.background(.ldk) {
            try node.onchainPayment()
                .bumpFeeByRbf(
                    txid: txid,
                    feeRate: Self.convertVByteToKwu(satsPerVByte: satsPerVbyte)
                )
        }
    }

    func accelerateByCpfp(txid: String, satsPerVbyte: UInt32? = nil, destinationAddress: String? = nil) async throws -> Txid {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }
        try await Self.waitForWalletSync()

        return try await ServiceQueue.background(.ldk) {
            try node.onchainPayment()
                .accelerateByCpfp(
                    txid: txid,
                    feeRate: satsPerVbyte != nil ? Self.convertVByteToKwu(satsPerVByte: satsPerVbyte!) : nil,
                    destinationAddress: destinationAddress
                )
        }
    }

    func calculateCpfpFeeRate(parentTxid: String, urgent: Bool) async throws -> FeeRate {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            try node.onchainPayment()
                .calculateCpfpFeeRate(
                    parentTxid: parentTxid,
                    urgent: urgent
                )
        }
    }
}

// MARK: Fees

extension LightningService {
    /// Calculates the total fee for a transaction
    /// - Parameters:
    ///   - address: The destination address
    ///   - amountSats: The amount to send in satoshis
    ///   - satsPerVByte: The fee rate in satoshis per virtual byte
    ///   - utxosToSpend: Optional specific UTXOs to spend
    /// - Returns: The total fee in satoshis
    /// - Throws: ServiceError if node is not setup or calculation fails
    func calculateTotalFee(
        address: String,
        amountSats: UInt64,
        satsPerVByte: UInt32,
        utxosToSpend: [SpendableUtxo]? = nil
    ) async throws -> UInt64 {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            return try node.onchainPayment().calculateTotalFee(
                address: address,
                amountSats: amountSats,
                feeRate: Self.convertVByteToKwu(satsPerVByte: satsPerVByte),
                utxosToSpend: utxosToSpend
            )
        }
    }

    /// Estimates the mining fee for a send-all (drain) transaction.
    func estimateSendAllFee(
        address: String,
        satsPerVByte: UInt32
    ) async throws -> UInt64 {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            try node.onchainPayment().calculateSendAllFee(
                address: address,
                retainReserves: true,
                feeRate: Self.convertVByteToKwu(satsPerVByte: satsPerVByte)
            )
        }
    }

    func estimateRoutingFees(bolt11: String, amountSats: UInt64? = nil) async throws -> UInt64 {
        if let rail = channelFreeRail, await shouldPayWithRail(rail, bolt11: bolt11, sats: amountSats) {
            return try await rail.estimateRoutingFees(bolt11: bolt11, amountSats: amountSats)
        }
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            let invoice = try Bolt11Invoice.fromStr(invoiceStr: bolt11)
            let feesMsat: UInt64

            if let amountSats {
                let amountMsat = amountSats * 1000
                feesMsat = try node.bolt11Payment().estimateRoutingFeesUsingAmount(invoice: invoice, amountMsat: amountMsat)
            } else {
                feesMsat = try node.bolt11Payment().estimateRoutingFees(invoice: invoice)
            }

            return feesMsat / 1000
        }
    }

    // MARK: - Probing

    private static func scoringFeeParameters(config: Config) -> ScoringFeeParameters {
        let defaultParameters = config.scoringFeeParams ?? defaultScoringFeeParameters

        return ScoringFeeParameters(
            basePenaltyMsat: scoringBasePenaltyMsat,
            basePenaltyAmountMultiplierMsat: defaultParameters.basePenaltyAmountMultiplierMsat,
            liquidityPenaltyMultiplierMsat: scoringLiquidityPenaltyMultiplierMsat,
            liquidityPenaltyAmountMultiplierMsat: scoringLiquidityPenaltyAmountMultiplierMsat,
            historicalLiquidityPenaltyMultiplierMsat: defaultParameters.historicalLiquidityPenaltyMultiplierMsat,
            historicalLiquidityPenaltyAmountMultiplierMsat: scoringHistoricalLiquidityPenaltyAmountMultiplierMsat,
            antiProbingPenaltyMsat: defaultParameters.antiProbingPenaltyMsat,
            consideredImpossiblePenaltyMsat: scoringConsideredImpossiblePenaltyMsat,
            linearSuccessProbability: defaultParameters.linearSuccessProbability,
            probingDiversityPenaltyMsat: defaultParameters.probingDiversityPenaltyMsat
        )
    }

    /// Sends a probe to test if a payment route exists for the given invoice.
    /// - Parameters:
    ///   - bolt11: The Lightning invoice string (BOLT 11)
    ///   - amountSats: Optional amount in sats for variable-amount invoices
    func sendProbe(bolt11: String, amountSats: UInt64? = nil) async throws -> ProbeDispatch {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            let invoice = try Bolt11Invoice.fromStr(invoiceStr: bolt11)
            let handles: [ProbeHandle]
            if let amountSats {
                let amountMsat = amountSats * 1000
                handles = try node.bolt11Payment().sendProbesUsingAmount(invoice: invoice, amountMsat: amountMsat, routeParameters: nil)
            } else {
                handles = try node.bolt11Payment().sendProbes(invoice: invoice, routeParameters: nil)
            }

            return ProbeDispatch(paymentIds: Set(handles.map(\.paymentId)))
        }
    }

    /// Sends payment probes over all paths of a route that would be used to pay the given
    /// amount to the given nodeId.
    /// - Parameters:
    ///   - nodeId: The ID of the node to send the probe to
    ///   - amountSats: Amount in sats to send
    func sendProbesSpontaneous(nodeId: String, amountSats: UInt64) async throws -> ProbeDispatch {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        return try await ServiceQueue.background(.ldk) {
            let amountMsat = amountSats * 1000
            let handles = try node.spontaneousPayment().sendProbes(amountMsat: amountMsat, nodeId: nodeId)

            return ProbeDispatch(paymentIds: Set(handles.map(\.paymentId)))
        }
    }
}

/// The attempts recorded and the sends in flight on each rail when a listing was about to be read.
struct AttemptMark {
    let records: Int
    /// How often the node's sends had been forgotten.
    let wipes: Int
    let railInFlight: Set<String>
    let ldkInFlight: Set<String>
}

/// A hook set on one actor and read on another, behind a lock.
@propertyWrapper
final class LockedHook<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(wrappedValue: Value) {
        value = wrappedValue
    }

    var wrappedValue: Value {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Carries the node into the sync queue's closures; ldk-node's `Node` can be called from any thread.
private struct SyncingNode: @unchecked Sendable {
    let node: Node
}
