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
    /// Whether `bolt11` carries this wallet's own Spark address, false while the rail isn't connected.
    func carriesOwnSparkAddress(bolt11: String) async -> Bool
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

    static func restoredInvoiceUnverified() -> ChannelFreeRailSendRefused {
        ChannelFreeRailSendRefused(reason: t("wallet__payment_restored_invoice"), isRestoredInvoiceUnverified: true)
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
    func setup(walletIndex: Int, electrumServerUrl: String?, rgsServerUrl: String?) async throws
    func start(onEvent: (@MainActor (NodeEvent) -> Void)?) async throws
    func stop(clearEventCallback: Bool) async throws
    func isNodeRunning() async -> Bool
    func hasStoppedNode() async -> Bool
    func discardStoppedNode() async
    func wipeStorage(walletIndex: Int) async throws
}

class LightningService: NodeLifecycleService {
    private var configuredNode: (node: Node, electrumServerUrl: String)? {
        didSet {
            if configuredNode?.node !== oldValue?.node {
                cancelEventLoop(unlessServing: configuredNode?.node)
            }
        }
    }

    /// The node a start was last tried on, which a node that is only built is not.
    private weak var startTriedNode: Node?

    private var node: Node? {
        setupLock.withLock { configuredNode?.node }
    }

    /// Paykit Server accounts and other extra wallets sync on their own, less often than the wallet.
    private static let additionalWalletSyncIntervalSecs: UInt64 = 60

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

    var currentWalletIndex: Int = 0

    private let syncStatusChangedSubject = PassthroughSubject<UInt64, Never>()

    private var channelCache: [String: ChannelDetails] = [:]

    // Cached values to avoid blocking LDK calls on main thread
    // MainActor isolated to prevent data races between background writes and UI reads
    @MainActor private var cachedStatus: NodeStatus?
    @MainActor private var cachedBalances: BalanceDetails?
    @MainActor private var cachedChannels: [ChannelDetails]?

    /// Guards the event callback and the rail events waiting for it, which the node and the rail set from different threads.
    private let eventCallbackLock = NSLock()
    private var storedEventCallback: (@MainActor (NodeEvent) -> Void)?
    /// Rail events that arrived before the node's event callback was set, delivered once it is.
    private var pendingChannelFreeRailEvents: [PaymentEvent] = []
    /// The rail each payment hash's latest attempt went out on, so a stale failure from the other rail can't settle a
    /// retry of the same invoice.
    private var attemptRails: [String: LightningPaymentRail] = [:]
    /// Payment hashes inside a rail send, which Spark lists only once it returns.
    private var railSendsInFlight: Set<String> = []
    /// How many rail sends of each invoice started, so a check can tell one started since it read.
    private var railSendStarts: [String: Int] = [:]
    /// Per payment hash, the latest time Spark dated a failed attempt of it, from its list or its events, so a send's
    /// start is saved after it and that failure never reads as the send's own.
    private var railFailureCreatedAt: [String: UInt64] = [:]
    /// Counts attempts recorded in this run, so a listing drops a hash just when the hash was recorded before the
    /// listing was read, never a retry recorded while it was read.
    private var attemptRecords = 0
    /// The `attemptRecords` count at each hash's latest record.
    private var attemptRecordedAt: [String: Int] = [:]
    weak var channelFreeRail: ChannelFreeLightningRail?
    /// The rail whose payments the duplicate-payment check reads, kept while an emergency exit takes Spark off
    /// Lightning: an invoice Spark paid or is paying is not reported unpaid.
    weak var channelFreePaymentHistory: ChannelFreeLightningRail?
    /// Writes the Activity row of a rail send Spark never settled once its invoice expired: from Spark's own attempt of it
    /// when listed, otherwise by failing the stored pending row. Returns the status saved, nil when the row wasn't.
    var railSendExpired: ((String) async -> PaymentStatus?)?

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
        rgsServerUrl: String? = nil
    ) async throws {
        _ = try await setupNode(
            walletIndex: walletIndex,
            electrumServerUrl: electrumServerUrl,
            rgsServerUrl: rgsServerUrl
        )
    }

    /// Returns the node this call built, or nil when another setup is running or a node is already set up.
    private func setupNode(
        walletIndex: Int,
        electrumServerUrl: String? = nil,
        rgsServerUrl: String? = nil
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
        config.addressType = selectedAddressType.ldk
        config.addressTypesToMonitor = monitoredTypes.filter { $0 != selectedAddressType }.map(\.ldk)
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

    /// Right before every start of a node, which may write to VSS. The app sets it (`WalletViewModel`); the notification
    /// extension never opens the on-chain wallet and leaves it out.
    var beforeNodeStarts: (_ walletIndex: Int) async -> Void = { _ in }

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
    func start(onEvent: (@MainActor (NodeEvent) -> Void)? = nil) async throws {
        // It can take seconds, so the node is asked for after it
        await beforeNodeStarts(currentWalletIndex)
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }

        if let onEvent {
            setEventCallback(onEvent)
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
            throw error
        }

        await refreshChannelCache()
        await refreshCache()

        Logger.info("Node started")
    }

    private func refreshChannelCache() async {
        guard let node else { return }

        let channels = try? await ServiceQueue.background(.ldk) {
            node.listChannels()
        }

        await MainActor.run {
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
            return
        }

        Logger.warn("Wiping on lighting wallet...")
        try FileManager.default.removeItem(at: directory)
        forgetNodeSends()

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
    func exportWatchOnlyAccountXpub(accountIndex: UInt32, addressType: AddressType) async throws -> String {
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

    func receive(amountSats: UInt64? = nil, description: String, expirySecs: UInt32 = 3600) async throws -> String {
        try await receiveMsats(amountMsats: amountSats.map { $0 * 1000 }, description: description, expirySecs: expirySecs)
    }

    private var ownInvoices: SparkOwnInvoices {
        SparkOwnInvoices(store: railAttemptsStore)
    }

    /// Whether this wallet's Spark made `bolt11`, and it has not expired. A list that can't be read doesn't show it did.
    func isRailInvoice(_ bolt11: String) -> Bool {
        guard let hash = try? Bolt11Invoice.fromStr(invoiceStr: bolt11).paymentHash() else { return false }
        return ownInvoices.contains(paymentHash: String(hash), now: Int(now().timeIntervalSince1970)) ?? false
    }

    /// Whether paying `bolt11` would pay this wallet itself. A list that can't be read counts as holding it.
    func isOwnInvoice(_ bolt11: String) async -> Bool {
        if let hash = try? Bolt11Invoice.fromStr(invoiceStr: bolt11).paymentHash(),
           ownInvoices.contains(paymentHash: String(hash), now: Int(now().timeIntervalSince1970)) ?? true
        {
            return true
        }
        return await channelFreeRail?.carriesOwnSparkAddress(bolt11: bolt11) ?? false
    }

    /// Spark makes the invoice, or this throws. It is remembered as the wallet's own before it is handed out.
    func receiveMsats(amountMsats: UInt64? = nil, description: String, expirySecs: UInt32 = 3600) async throws -> String {
        // Spark's invoices are whole sats, so any other amount is refused rather than invoiced for less than asked.
        guard (amountMsats ?? 0) % 1000 == 0 else {
            throw AppError(
                message: t("other__lnurl_withdr_error_no_capacity"),
                debugMessage: "Spark invoices are whole sats, not \(amountMsats ?? 0) msat"
            )
        }
        guard let rail = channelFreeRail, await rail.isReady else { throw ChannelFreeRailUnavailable() }
        let amountSats = amountMsats.flatMap { $0 > 0 ? $0 / 1000 : nil }
        let bolt11 = try await rail.receive(amountSats: amountSats, description: description, expirySecs: expirySecs)
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: bolt11)
        ownInvoices.add(
            paymentHash: String(invoice.paymentHash()), expiresAt: Self.expiresAt(invoice), now: Int(now().timeIntervalSince1970)
        )
        return bolt11
    }

    /// In seconds since 1970, `Int.max` for an expiry past it.
    private static func expiresAt(_ invoice: Bolt11Invoice) -> Int {
        Int(clamping: min(invoice.secondsSinceEpoch(), .max - invoice.expiryTimeSeconds()) + invoice.expiryTimeSeconds())
    }

    private static func paymentAmountSats(bolt11: String, sats: UInt64?) -> UInt64? {
        sats ?? (try? Bolt11Invoice.fromStr(invoiceStr: bolt11).amountMilliSatoshis()).flatMap { $0 }.map { $0 / 1000 }
    }

    /// LDK's routing fee limit when a caller sets none, 1% + 50 sats, so a send over the rail is capped the same way.
    private static func defaultMaxFeeSats(amountSats: UInt64) -> UInt64 {
        amountSats / 100 + 50
    }

    /// Whether Spark can pay the amount and its fee. An amountless invoice still needs funds there.
    @MainActor
    func canSend(amountSats: UInt64) -> Bool {
        guard let rail = channelFreeRail, rail.isReady else { return false }
        return rail.sendableSats >= max(1, amountSats)
    }

    func send(
        bolt11: String,
        sats: UInt64? = nil,
        params: RouteParametersConfig? = nil,
        recheckBeforeSubmission: @escaping () async throws -> Void = {},
        beforeSubmission: @escaping () throws -> Void = {}
    ) async throws -> PaymentHash {
        let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11)
        let paymentHash = invoice.map { String($0.paymentHash()) }
        let expiresAt = invoice.map(Self.expiresAt)
        if await isOwnInvoice(bolt11) {
            throw ChannelFreeRailSendRefused(reason: t("other__pay_self_invoice_description"))
        }
        // Read before the checks, so another send of the invoice admitted after them refuses this one at submission.
        let mark = attemptMark
        if let paid = try await settledEarlierAttempt(
            paymentHash: paymentHash,
            bolt11: bolt11,
            sats: sats,
            invoiceCreatedAt: invoice?.secondsSinceEpoch(),
            invoiceExpiresAt: expiresAt
        ) {
            return paid
        }
        guard let rail = channelFreeRail, await rail.isReady else {
            try throwPendingIfInDoubt(paymentHash: paymentHash)
            throw ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"), underlying: ChannelFreeRailUnavailable())
        }
        guard beginRailSend(paymentHash: paymentHash) else { throw Self.pendingDuplicate(paymentHash: paymentHash) }
        var isRailSendEnded = false
        defer {
            if !isRailSendEnded {
                endRailSend(paymentHash: paymentHash)
            }
        }
        // Spark takes no route parameters, so a caller's routing fee cap is checked against its estimate instead.
        if let maxFeeMsat = params?.maxTotalRoutingFeeMsat {
            let feeSats: UInt64
            do {
                feeSats = try await rail.estimateRoutingFees(bolt11: bolt11, amountSats: sats)
            } catch {
                Logger.warn("Spark fee estimate failed: \(error)", context: "LightningService")
                try throwPendingIfInDoubt(paymentHash: paymentHash)
                throw error as? ChannelFreeRailSendRefused ?? ChannelFreeRailSendRefused(
                    reason: t("wallet__payment_failed_description"),
                    underlying: error
                )
            }
            guard feeSats * 1000 <= maxFeeMsat else {
                Logger.info("Spark routing fee of \(feeSats) sats exceeds the limit of \(maxFeeMsat / 1000) sats", context: "LightningService")
                try throwPendingIfInDoubt(paymentHash: paymentHash)
                throw ChannelFreeRailSendRefused(reason: t("wallet__max_possible_fee_rate"))
            }
        }
        var isRefusedAtAdmission = false
        var didRecordAttempt = false
        do {
            return try await rail.send(
                bolt11: bolt11,
                sats: sats,
                maxFeeSats: params?.maxTotalRoutingFeeMsat.map { $0 / 1000 }
                    ?? Self.paymentAmountSats(bolt11: bolt11, sats: sats).map(Self.defaultMaxFeeSats),
                recheckBeforeSubmission: recheckBeforeSubmission,
                beforeSubmission: { [weak self] in
                    try beforeSubmission()
                    // Spark checks again before it retries the same attempt, which is already admitted.
                    guard !didRecordAttempt else { return }
                    do {
                        try self?.admitSend(paymentHash: paymentHash, since: mark)
                    } catch {
                        isRefusedAtAdmission = true
                        throw error
                    }
                    // Noted once admitted, so a refused attempt never takes the place of the one that went out.
                    self?.noteAttempt(on: .channelFree, bolt11: bolt11)
                    self?.recordRailAttempt(paymentHash: paymentHash, expiresAt: expiresAt)
                    didRecordAttempt = true
                    // Kept until Spark settles the attempt, so no retry of the invoice starts meanwhile, also after a
                    // relaunch.
                    if let paymentHash {
                        self?.markRailSendUncertain(paymentHash: paymentHash, since: mark)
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
            throw refusal
        } catch where isRefusedAtAdmission {
            // Nothing of this send left. Refused for a Spark send recorded since the checks, its caller gets that
            // send's outcome, as it may miss its completion.
            guard let paymentHash, eventCallbackLock.withLock({
                attemptsRecorded(since: mark.records).contains(paymentHash.lowercased())
            }) else { throw error }
            endRailSend(paymentHash: paymentHash)
            isRailSendEnded = true
            guard let paid = try await settledRecordedRailSend(paymentHash: paymentHash, since: mark) else { throw error }
            return paid
        } catch {
            // A send that failed once submitted may still go out, so its outcome waits for a later sync. One that
            // failed before it recorded its attempt never reached Spark.
            if let paymentHash, didRecordAttempt {
                markRailSendUncertain(paymentHash: paymentHash, since: mark)
            } else {
                try throwPendingIfInDoubt(paymentHash: paymentHash)
            }
            throw error
        }
    }

    /// The node's payment list; tests replace it, as they run without a node.
    lazy var nodePayments: () async -> [PaymentDetails]? = { [unowned self] in await listPayments() }

    /// Reads a stored activity; tests replace it.
    var storedActivity: (String) async throws -> Activity? = { try await CoreService.shared.activity.getActivity(id: $0) }

    var storedPayments: StoredLightningPayments {
        StoredLightningPayments(store: railAttemptsStore, activity: storedActivity)
    }

    /// Whether this build runs the channel-free rail, so a rail that isn't connected may still hold payments; the app
    /// sets it, as extensions build this service without the rail.
    var channelFreeRailSupported: () async -> Bool = { false }

    /// Payment hashes sent over the rail, kept across launches: while the rail can't list its payments, only these may
    /// have an attempt there that a node payment would repeat.
    var railAttemptsStore: UserDefaults = .standard
    /// The clock a trim checks invoice expiries against; tests set it.
    var now: () -> Date = Date.init
    private static let railAttemptsKey = "channelFreeRailAttemptedPaymentHashes"
    private static let railAttemptExpiriesKey = railAttemptsKey + "Expiries"
    /// Rail sends Spark hasn't settled yet, from submission until Spark reports or lists their attempt succeeded or failed,
    /// or their invoice expired, by hash, with the time they were submitted in seconds since 1970. No other
    /// send of the invoice starts meanwhile. Kept across launches, as Spark may still resume one after a relaunch.
    private static let uncertainRailSendsKey = "channelFreeRailUncertainSendFailedAt"
    /// A listing drops the hashes it shows failed only, or paid once the invoice has expired, so the other rail can't
    /// pay it again, and ones it doesn't show once the invoice expired `unlistedAttemptSettleSeconds` ago. Paid or
    /// unlisted hashes with no known expiry (kept before expiries were, or whose invoice can't be parsed) are dropped
    /// oldest first only past this many per key. A hash whose payment may still be pending always stays.
    private static let railAttemptsLimit = 500
    /// No send starts after its invoice expires, and one settles within its HTLC timeout, which LDK caps at 1008
    /// blocks (about a week). Spark's routes are shorter, so twice that cap leaves room for slow blocks.
    private static let unlistedAttemptSettleSeconds = 14 * 24 * 60 * 60

    /// When the wallet was restored, in seconds since 1970, until Spark lists its sends after a sync since. No backup
    /// keeps `railAttemptsKey`, so that listing fills it, and the sends Spark listed hold their invoices after a relaunch.
    static let sparkHistoryUnseededSinceKey = "sparkHistoryUnseededSince"

    /// Called as a wallet is restored, before Spark starts.
    func markSparkHistoryUnseeded() {
        let since = Int(now().timeIntervalSince1970)
        eventCallbackLock.withLock {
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

    /// Reads Spark's sends after its sync, which keeps the ones made before a restore in `railAttemptsKey`.
    func listRailSendsIfUnseeded() async {
        guard sparkHistoryUnseededSince != nil else { return }
        _ = try? await channelFreeRailPayments()
    }

    /// `expiresAt` is the invoice's expiry in seconds since 1970, kept beside the hashes.
    /// A retry of a kept hash moves it to the newest end, so a trim working from a listing read before the retry
    /// drops older hashes first.
    func recordRailAttempt(paymentHash: String?, expiresAt: Int? = nil) {
        guard let paymentHash = paymentHash?.lowercased() else { return }
        eventCallbackLock.withLock {
            var hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) ?? []
            hashes.removeAll { $0 == paymentHash }
            hashes.append(paymentHash)
            railAttemptsStore.set(hashes, forKey: Self.railAttemptsKey)
            attemptRecords += 1
            attemptRecordedAt[paymentHash] = attemptRecords
            var expiries = attemptExpiries()
            expiries[paymentHash] = expiresAt
            railAttemptsStore.set(expiries, forKey: Self.railAttemptExpiriesKey)
        }
    }

    /// Callers hold `eventCallbackLock`.
    private func attemptExpiries() -> [String: Int] {
        railAttemptsStore.dictionary(forKey: Self.railAttemptExpiriesKey) as? [String: Int] ?? [:]
    }

    /// Drops the hashes a listing showed as `failed` only, or as `paid` with an expired invoice, ones it didn't show
    /// (`listed` is every hash it shows) whose invoice expired past `unlistedAttemptSettleSeconds`, and past the limit
    /// the oldest paid or unlisted ones with no known expiry. A hash whose payment may still be pending (`live`) keeps
    /// holding the other rail, as does a paid one whose invoice can still be paid. Callers hold `eventCallbackLock`.
    private func trimSettledAttempts(paid: Set<String>, failed: Set<String>, listed: Set<String>, live: Set<String>) {
        guard let hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey) else { return }
        let expiries = attemptExpiries()
        let nowSeconds = Int(now().timeIntervalSince1970)
        // Against now minus the window, as an invoice that never expires is kept at Int.max.
        let isExpired = { (hash: String, settleSeconds: Int) in expiries[hash].map { $0 <= nowSeconds - settleSeconds } == true }
        let live = live.union(uncertainRailSendFailedAt().keys)
        let unsettled = hashes.filter { hash in
            live.contains(hash) || !(failed.contains(hash) || paid.contains(hash) && isExpired(hash, 0)
                || !listed.contains(hash) && isExpired(hash, Self.unlistedAttemptSettleSeconds))
        }
        var excess = unsettled.count - Self.railAttemptsLimit
        var kept: [String] = []
        for hash in unsettled {
            if excess > 0, !live.contains(hash), expiries[hash] == nil, paid.contains(hash) || !listed.contains(hash) {
                excess -= 1
            } else {
                kept.append(hash)
            }
        }
        guard kept.count < hashes.count else { return }
        let keptSet = Set(kept)
        railAttemptsStore.set(kept, forKey: Self.railAttemptsKey)
        railAttemptsStore.set(expiries.filter { keptSet.contains($0.key) }, forKey: Self.railAttemptExpiriesKey)
        attemptRecordedAt = attemptRecordedAt.filter { keptSet.contains($0.key) }
    }

    /// Called once the rail reports the attempt failed or lists none, so a channel retry isn't held while it can't list.
    /// With `unlessInFlight`, skipped while a rail send of the invoice is in flight, as that retry holds it again.
    /// With `since`, skipped too when the hash was in flight when `attemptMark` was read, or recorded after it, as a
    /// retry that ended or was recorded while a listing was read holds it again.
    func releaseRailAttempt(paymentHash: String, unlessInFlight: Bool = true, since mark: AttemptMark? = nil) {
        let hash = paymentHash.lowercased()
        eventCallbackLock.withLock {
            guard !unlessInFlight || !railSendsInFlight.contains(hash) else { return }
            // A send whose outcome is unknown may still go out, whatever an earlier attempt's state.
            guard uncertainRailSendFailedAt()[hash] == nil else { return }
            if let mark, attemptsLive(since: mark).contains(hash) {
                return
            }
            removeAttempts([hash])
        }
    }

    /// The attempts recorded so far and the sends in flight, read before a listing so a trim or release from it skips
    /// the retries recorded since, and the ones in flight then that ended while it was read.
    var attemptMark: AttemptMark {
        eventCallbackLock.withLock { AttemptMark(records: attemptRecords, railInFlight: railSendsInFlight) }
    }

    /// Callers hold `eventCallbackLock`.
    private func removeAttempts(_ removed: Set<String>) {
        guard var hashes = railAttemptsStore.stringArray(forKey: Self.railAttemptsKey), hashes.contains(where: removed.contains) else { return }
        hashes.removeAll { removed.contains($0) }
        railAttemptsStore.set(hashes, forKey: Self.railAttemptsKey)
        railAttemptsStore.set(attemptExpiries().filter { !removed.contains($0.key) }, forKey: Self.railAttemptExpiriesKey)
        removed.forEach { attemptRecordedAt[$0] = nil }
    }

    /// The hashes recorded after `attemptRecords` read `records`. Callers hold `eventCallbackLock`.
    private func attemptsRecorded(since records: Int) -> Set<String> {
        Set(attemptRecordedAt.filter { $0.value > records }.keys)
    }

    /// The hashes that may still be pending since `mark`: in flight now or then, or recorded after it.
    /// Callers hold `eventCallbackLock`.
    private func attemptsLive(since mark: AttemptMark) -> Set<String> {
        railSendsInFlight.union(mark.railInFlight).union(attemptsRecorded(since: mark.records))
    }

    private func hasRailAttempt(paymentHash: String) -> Bool {
        eventCallbackLock.withLock {
            railAttemptsStore.stringArray(forKey: Self.railAttemptsKey)?.contains(paymentHash.lowercased()) ?? false
        }
    }

    /// Called when the rail's wallet is wiped, as its payments and invoices go with it.
    func forgetRailAttempts() {
        eventCallbackLock.withLock {
            railAttemptsStore.removeObject(forKey: Self.uncertainRailSendsKey)
            railAttemptsStore.removeObject(forKey: Self.railAttemptsKey)
            railAttemptsStore.removeObject(forKey: Self.railAttemptExpiriesKey)
            attemptRecordedAt = [:]
            railFailureCreatedAt = [:]
        }
        ownInvoices.clear()
    }

    /// Called when the node's wallet is wiped, as its payments go with it.
    func forgetNodeSends() {
        railAttemptsStore.removeObject(forKey: StoredLightningPayments.nodeSendsKey)
        railAttemptsStore.removeObject(forKey: StoredLightningPayments.nodeSendsKey + "Expiries")
    }

    /// Trims the rail's settled hashes, so a payment that may still be pending, a send in flight when the listing was
    /// read (`mark`) or since, or one recorded after it keeps holding its invoice. Returns those live hashes.
    private func keepRailAttempts(from payments: [ChannelFreeRailPayment], since mark: AttemptMark) -> Set<String> {
        let outbound = payments.filter { $0.direction == .outbound }
        let hashes = { (status: PaymentStatus) in Set(outbound.filter { $0.status == status }.map { $0.paymentHash.lowercased() }) }
        return eventCallbackLock.withLock {
            // A send Spark hasn't settled keeps its record and expiry, whatever its earlier attempts show.
            let live = hashes(.pending).union(attemptsLive(since: mark))
                .union(uncertainRailSendFailedAt().keys)
            let paid = hashes(.succeeded).subtracting(live)
            let listed = Set(outbound.map { $0.paymentHash.lowercased() })
            trimSettledAttempts(
                paid: paid, failed: hashes(.failed).subtracting(paid).subtracting(live), listed: listed, live: live
            )
            return live
        }
    }

    /// An invoice must never be paid twice. One the app's stored payments or Spark's list show paid returns its hash. One
    /// that may have gone out refuses the payment as a duplicate: a send of the node while the invoice is valid, or one of Spark
    /// by its list, or by its record while it can't list. A stored pending row counts only when Spark doesn't know the
    /// payment, as Spark's own checks decide its sends. A failed or unknown one lets the payment go.
    /// After a restore, a still-valid invoice created (`invoiceCreatedAt`) before it that Spark's list doesn't show
    /// pending or paid is refused unless Spark's operators show no live or paid send of it
    /// (`refuseUnverifiedRestoredInvoice`).
    private func settledEarlierAttempt(
        paymentHash: String?,
        bolt11: String,
        sats: UInt64?,
        invoiceCreatedAt: UInt64?,
        invoiceExpiresAt: Int?
    ) async throws -> PaymentHash? {
        guard let paymentHash else { return nil }
        let stored = await storedPayments.sendCheck(
            paymentHash: paymentHash, expiresAt: invoiceExpiresAt, now: Int(now().timeIntervalSince1970)
        )
        if case .paid = stored {
            Logger.info("Skipped paying '\(paymentHash)', its stored payment is paid", context: "LightningService")
            return paymentHash
        }
        let mark = attemptMark
        let payments = await readableRailPayments()
        let live = payments.map { keepRailAttempts(from: $0, since: mark) } ?? []
        let payment = payments.flatMap { ChannelFreeRailPayment.latestOutboundAttempt($0, paymentHash: paymentHash) }
        if payment?.status == .succeeded {
            Logger.info("Skipped paying '\(paymentHash)', an earlier attempt already paid it", context: "LightningService")
            // Only a settled row ends the unknown send: a pending one may be the synthetic row it is listed as.
            endRailSendUncertainty(paymentHash: paymentHash)
            return paymentHash
        }
        if case .pending = stored {
            Logger.warn("Refused paying '\(paymentHash)', the node may have sent it", context: "LightningService")
            throw Self.pendingDuplicate(paymentHash: paymentHash)
        }
        guard payments != nil else {
            if hasRailAttempt(paymentHash: paymentHash) || isRailSendInFlight(paymentHash: paymentHash) || stored.isPendingRow {
                Logger.warn("Refused paying '\(paymentHash)', Spark can't list the earlier attempt now", context: "LightningService")
                throw Self.pendingDuplicate(paymentHash: paymentHash)
            }
            let restoredSends = try await refuseUnverifiedRestoredInvoice(
                paymentHash: paymentHash, bolt11: bolt11, sats: sats,
                invoiceCreatedAt: invoiceCreatedAt, invoiceExpiresAt: invoiceExpiresAt
            )
            // A Spark send's start must come after every failure Spark dated for the invoice, which only its list
            // shows after a relaunch, so it doesn't go out unlisted, unless Spark's operators show no send of it.
            guard restoredSends == .noSend else {
                Logger.warn("Refused paying '\(paymentHash)' over Spark, Spark can't list its payments now", context: "LightningService")
                throw restoredSends == .allFailed
                    ? ChannelFreeRailSendRefused.restoredInvoiceUnverified()
                    : ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"))
            }
            return nil
        }
        // A send in doubt under its derived key goes out again under that key, which can't pay twice: the operators
        // return the transfer it committed, if any.
        if isKeyedRailSendInDoubt(paymentHash: paymentHash) {
            Logger.info("Retrying '\(paymentHash)' over Spark under its earlier key", context: "LightningService")
            return nil
        }
        var isPending = payment?.status == .pending || live.contains(paymentHash.lowercased())
            || isRailSendInFlight(paymentHash: paymentHash) || payment == nil && stored.isPendingRow
        if !isPending, await !railSyncedSinceUncertainSend(paymentHash: paymentHash) {
            Logger.info("Held '\(paymentHash)' until Spark syncs after its unknown send", context: "LightningService")
            isPending = true
        }
        if isPending {
            Logger.info("Refused paying '\(paymentHash)', an earlier attempt is still pending", context: "LightningService")
            throw Self.pendingDuplicate(paymentHash: paymentHash)
        }
        // A retry recorded while Spark synced keeps its attempt.
        releaseRailAttempt(paymentHash: paymentHash, since: mark)
        try await refuseUnverifiedRestoredInvoice(
            paymentHash: paymentHash, bolt11: bolt11, sats: sats,
            invoiceCreatedAt: invoiceCreatedAt, invoiceExpiresAt: invoiceExpiresAt
        )
        return nil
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
                throw ChannelFreeRailSendRefused.restoredInvoiceUnverified()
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
    private func isKeyedRailSendInDoubt(paymentHash: String) -> Bool {
        guard !isRailSendInFlight(paymentHash: paymentHash),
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

    /// A rail send about to be submitted, or that failed after it was, until Spark settles its attempt or a sync after its
    /// invoice's expiry settles it. The expiry is the one kept beside the hash, and the time the one it was submitted at,
    /// which a later failure of its call leaves as it is. That time is past the clock margin after any failed attempt
    /// Spark dated for the hash so far, so that failure reads as an earlier attempt's, also after a relaunch.
    private func markRailSendUncertain(paymentHash: String, since mark: AttemptMark) {
        let hash = paymentHash.lowercased()
        let now = Int64(max(0, now().timeIntervalSince1970))
        eventCallbackLock.withLock {
            guard attemptsRecorded(since: mark.records).contains(hash) else { return }
            var uncertain = uncertainRailSendFailedAt()
            guard uncertain[hash] == nil else { return }
            let afterKnownFailure = railFailureCreatedAt[hash].map { Int64(clamping: $0) + Self.railClockSkewSeconds + 1 } ?? 0
            uncertain[hash] = Int(clamping: max(now, afterKnownFailure))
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
            let expiries = attemptExpiries()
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
            uncertainRailSendFailedAt()[hash].map { (startedAt: $0, expiresAt: attemptExpiries()[hash]) }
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
        // Its Activity row is written first, so a stop in between finds the send held and writes it again.
        var status = PaymentStatus.failed
        if let record = railSendExpired {
            guard let recorded = await record(hash) else { return false }
            status = recorded
        }
        let didEnd = endRailSendUncertainty(paymentHash: hash) {
            $0 == uncertain.startedAt && !railSendsInFlight.contains(hash) && railSendStarts[hash] ?? 0 == starts
        }
        // Reported as failed, so a send screen left on Pending resolves; a retry in flight reports its own outcome, and
        // a send Spark lists paid or pending reports by Spark's own event.
        if didEnd, status == .failed, !isRailSendInFlight(paymentHash: hash) {
            deliverChannelFreeRailEvent(.failed(paymentId: hash, paymentHash: hash, reason: nil))
        }
        // A hold kept for a retry, or a retry's own, still holds the invoice.
        return didEnd || eventCallbackLock.withLock { uncertainRailSendFailedAt()[hash] == nil }
    }

    /// Ends the sends Spark never settled whose invoice expired since, once a sync after the grace reached Spark.
    func endExpiredRailSendUncertainties() async {
        let hashes = eventCallbackLock.withLock { Array(uncertainRailSendFailedAt().keys) }
        for hash in hashes {
            _ = await railSyncedSinceUncertainSend(paymentHash: hash)
        }
    }

    /// A retry of a send still in doubt that never went out leaves that send pending, not failed, as it may have paid:
    /// a failure would release its Paykit proof, allowance and QuickPay charge.
    private func throwPendingIfInDoubt(paymentHash: String?) throws {
        guard let paymentHash, eventCallbackLock.withLock({ uncertainRailSendFailedAt()[paymentHash.lowercased()] != nil }) else { return }
        throw Self.pendingDuplicate(paymentHash: paymentHash)
    }

    private static func pendingDuplicate(paymentHash: String?) -> NodeError {
        .DuplicatePayment(message: "An earlier attempt to pay '\(paymentHash ?? "")' is still pending")
    }

    func beginRailSend(paymentHash: String?) -> Bool {
        guard let paymentHash else { return true }
        let hash = paymentHash.lowercased()
        return eventCallbackLock.withLock {
            guard railSendsInFlight.insert(hash).inserted else { return false }
            railSendStarts[hash, default: 0] += 1
            return true
        }
    }

    /// The last check before a send leaves, as Spark doesn't refuse a repeat: of two sends of one invoice only the first
    /// recorded since `mark` goes out.
    func admitSend(paymentHash: String?, since mark: AttemptMark) throws {
        guard let hash = paymentHash?.lowercased() else { return }
        try eventCallbackLock.withLock {
            guard attemptsRecorded(since: mark.records).contains(hash) else { return }
            Logger.warn("Refused paying '\(hash)', Spark sent it meanwhile", context: "LightningService")
            throw Self.pendingDuplicate(paymentHash: hash)
        }
    }

    /// The outcome of the Spark send of `paymentHash` recorded since `mark` that refused this one at admission: its hash
    /// once Spark lists it paid, the failure once it lists it failed with no send of the invoice live before or after
    /// the listing is read and none recorded while it is, otherwise nil, as it may still pay.
    private func settledRecordedRailSend(paymentHash: String, since mark: AttemptMark) async throws -> PaymentHash? {
        let hash = paymentHash.lowercased()
        // Read before the liveness check, so a send recorded right after that check still counts as recorded meanwhile.
        let listingMark = attemptMark
        let wasLive = isRailSendInFlight(paymentHash: hash)
        guard let payments = await readableRailPayments(),
              let send = ChannelFreeRailPayment.latestOutboundAttempt(payments, paymentHash: hash)
        else { return nil }
        let isLive = wasLive || isRailSendInFlight(paymentHash: hash) || eventCallbackLock.withLock {
            attemptsRecorded(since: listingMark.records).contains(hash)
        }
        switch send.status {
        case .succeeded:
            Logger.info("Settled the refused Spark send '\(hash)' as paid", context: "LightningService")
            return paymentHash
        case .failed where !isLive:
            Logger.info("Settled the refused Spark send '\(hash)' as failed", context: "LightningService")
            throw ChannelFreeRailSendRefused(reason: t("wallet__payment_failed_description"))
        default:
            return nil
        }
    }

    func endRailSend(paymentHash: String?) {
        guard let paymentHash else { return }
        _ = eventCallbackLock.withLock { railSendsInFlight.remove(paymentHash.lowercased()) }
    }

    private func isRailSendInFlight(paymentHash: String) -> Bool {
        eventCallbackLock.withLock { railSendsInFlight.contains(paymentHash.lowercased()) }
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
    var nodeId: String? {
        node?.nodeId()
    }

    var hasNode: Bool {
        node != nil
    }

    /// A node is being built, was built and not started yet, or is being replaced. It has read the address types already, or
    /// is about to, so a change of them can pass it by.
    var isStarting: Bool {
        if hasPendingRestart {
            return true
        }
        return setupLock.withLock { isSettingUp || (configuredNode != nil && configuredNode?.node !== startTriedNode) }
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

    @MainActor var channels: [ChannelDetails]? {
        cachedChannels
    }

    func listPayments() async -> [PaymentDetails]? {
        try? await ServiceQueue.background(.ldk) { [self] in
            node?.listPayments()
        }
    }

    /// Refresh all cached values asynchronously
    /// Fetches from LDK on background queue, updates cache on main actor
    func refreshCache() async {
        // Skip if node isn't set up yet - don't block on the LDK queue
        guard let node else { return }

        do {
            // Fetch all values in a single background queue call
            let (newStatus, newBalances, newChannels) = try await ServiceQueue.background(.ldk) {
                (
                    node.status(),
                    node.listBalances(),
                    node.listChannels()
                )
            }

            // Update cache on main actor
            await MainActor.run {
                // A node released meanwhile would put back the status its stop cleared
                guard isConfigured(node) else { return }
                cachedStatus = newStatus
                cachedBalances = newBalances
                cachedChannels = newChannels
            }
        } catch {
            Logger.error("Failed to refresh cache: \(error)", context: "LightningService")
        }
    }

    /// Clear cached values - only call when wiping storage or resetting the wallet.
    @MainActor
    func clearCache() {
        cachedStatus = nil
        cachedBalances = nil
        cachedChannels = nil
    }

    /// Replaces the cached status in tests, which have no node to read one from.
    @MainActor
    func setCachedStatusForTesting(_ status: NodeStatus?) {
        cachedStatus = status
    }

    /// Replaces the cached balances in tests, which have no node to read them from.
    @MainActor
    func setCachedBalancesForTesting(_ balances: BalanceDetails?) {
        cachedBalances = balances
    }

    func addAddressTypeToMonitor(_ addressType: LDKNode.AddressType) async throws {
        guard let node else {
            throw AppError(serviceError: .nodeNotSetup)
        }
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: currentWalletIndex)) else {
            throw CustomServiceError.mnemonicNotFound
        }
        let passphraseRaw = try? Keychain.loadString(key: .bip39Passphrase(index: currentWalletIndex))
        let passphrase = passphraseRaw?.isEmpty == true ? nil : passphraseRaw

        try await Self.afterWalletSyncs {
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

    /// Builds the node config. LSP peers are not trusted for zero-conf channels or to broadcast our force
    /// closes: Blocktank no longer serves channels, so our node must broadcast and fee-bump its own closes.
    static func nodeConfig(walletIndex: Int) -> Config {
        var config = defaultConfig()
        config.storageDirPath = Env.ldkStorage(walletIndex: walletIndex).path
        config.network = Env.network.ldk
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
        -> (selectedType: AddressType, monitoredTypes: [AddressType])
    {
        let selectedType = AddressType.fromStorage(defaults.string(forKey: "selectedAddressType"))
        let monitoredString = defaults.string(forKey: "addressTypesToMonitor") ?? "nativeSegwit"
        var monitoredTypes = AddressType.parseCommaSeparated(monitoredString)
        if !monitoredTypes.contains(.nativeSegwit) {
            monitoredTypes.append(.nativeSegwit)
            defaults.set(monitoredTypes.map(\.stringValue).joined(separator: ","), forKey: "addressTypesToMonitor")
        }
        return (selectedType, monitoredTypes)
    }

    /// The funding outputs of the channels the node had since it started. A closed one stays until its record is written.
    @MainActor var knownFundingOutputs: [(channelId: String, txid: String, vout: UInt32)] {
        channelCache.values.compactMap { channel in
            channel.fundingTxo.map { (channel.channelId.description, $0.txid.description, $0.vout) }
        }
    }

    @MainActor var channelCacheCount: Int {
        channelCache.count
    }
}

// MARK: Events

extension LightningService {
    /// Delivers a channel-free rail's payment as the node's own payments are, so flows that wait on node events cover both rails.
    /// Sets the callback node and rail events are delivered to, and delivers the rail events that arrived before it.
    func setEventCallback(_ onEvent: @escaping @MainActor (NodeEvent) -> Void) {
        let pending = eventCallbackLock.withLock {
            storedEventCallback = onEvent
            defer { pendingChannelFreeRailEvents = [] }
            return pendingChannelFreeRailEvents
        }
        Self.deliverOnMainActor(pending, to: onEvent)
    }

    /// The node's event callback runs on the main actor; rail events from elsewhere hop there, in order.
    private static func deliverOnMainActor(_ events: [PaymentEvent], to callback: @escaping @MainActor (NodeEvent) -> Void) {
        guard !events.isEmpty else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { events.forEach { callback(.payment($0)) } }
        } else {
            Task { @MainActor in events.forEach { callback(.payment($0)) } }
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
    func emitChannelFreeRailEvent(_ event: PaymentEvent, paymentCreatedAt: UInt64? = nil) {
        switch event {
        case let .failed(_, paymentHash?, _):
            // An attempt before the send Spark hasn't settled yet ended: that send may still pay, so nothing changes.
            // Otherwise the event settles a send whose outcome was unknown, so retries of its invoice are no longer held.
            guard endRailSendByFailure(paymentHash: paymentHash, createdAt: paymentCreatedAt) else {
                Logger.info("Ignored a Spark failure of an attempt before an unsettled send: \(event)", context: "LightningService")
                return
            }
            // The failure of the send itself, which may arrive while its send call is still returning.
            releaseRailAttempt(paymentHash: paymentHash, unlessInFlight: false)
        case let .successful(_, paymentHash, _, _):
            endRailSendUncertainty(paymentHash: paymentHash)
        default:
            break
        }
        if isStaleFailure(event, from: .channelFree) {
            Logger.info("Ignored a Spark failure for a payment retried over a channel: \(event)", context: "LightningService")
            return
        }
        let callback = eventCallbackLock.withLock {
            if storedEventCallback == nil {
                pendingChannelFreeRailEvents.append(event)
            }
            return storedEventCallback
        }
        if let callback {
            Self.deliverOnMainActor([event], to: callback)
        }
    }

    /// Passes `event` to the app without settling any hold, as for a send whose hold already ended.
    private func deliverChannelFreeRailEvent(_ event: PaymentEvent) {
        let callback = eventCallbackLock.withLock {
            if storedEventCallback == nil {
                pendingChannelFreeRailEvents.append(event)
            }
            return storedEventCallback
        }
        if let callback {
            Self.deliverOnMainActor([event], to: callback)
        }
    }

    func noteAttempt(on rail: LightningPaymentRail, paymentHash: String) {
        eventCallbackLock.withLock { attemptRails[paymentHash.lowercased()] = rail }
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

    func isStaleFailure(_ event: PaymentEvent, from rail: LightningPaymentRail) -> Bool {
        guard case let .failed(paymentId, paymentHash, _) = event, let hash = paymentHash ?? paymentId else { return false }
        return isStaleFailure(paymentHash: hash, from: rail)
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
            let recordedDuringRead = eventCallbackLock.withLock { attemptsLive(since: mark) }
            let paidHashes = Set(payments.filter { $0.direction == .outbound && $0.status == .succeeded }.map { $0.paymentHash.lowercased() })
            let heldDuringRead = Set(holdsAfter.filter { heldBefore[$0.key] != $0.value }.keys)
                .union(recordedDuringRead.subtracting(paidHashes))
                .subtracting(unsettledHashes).sorted()
                .map { ChannelFreeRailPayment(paymentHash: $0, direction: .outbound, status: .pending, preimage: nil) }
            if let since = sparkHistoryUnseededSince, await rail.hasSynced(after: UInt64(clamping: since)) {
                // Kept, so after a relaunch the sends Spark listed hold their invoices until Spark syncs again.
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

                if case let .payment(payment) = NodeEvent(ldk: event), self.isStaleFailure(payment, from: .ldk) {
                    Logger.info("Ignored an LDK failure for a payment retried over Spark: \(event)", context: "LightningService")
                    continue
                }

                // Read per event, so a callback set or cleared after the loop started applies to the next event.
                await self.eventCallbackLock.withLock { self.storedEventCallback }?(NodeEvent(ldk: event))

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
                case let .channelPending(channelId, userChannelId, formerTemporaryChannelId, counterpartyNodeId, _):
                    Logger.info(
                        "⏳ Channel pending: channelId: \(channelId) userChannelId: \(userChannelId) formerTemporaryChannelId: \(formerTemporaryChannelId) counterpartyNodeId: \(counterpartyNodeId)"
                    )
                    await refreshChannelCache()
                case let .channelReady(channelId, userChannelId, counterpartyNodeId, _):
                    Logger.info(
                        "👐 Channel ready: channelId: \(channelId) userChannelId: \(userChannelId) counterpartyNodeId: \(counterpartyNodeId ?? "?")"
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

                case .onchainTransactionReceived, .onchainTransactionConfirmed, .onchainTransactionReplaced,
                     .onchainTransactionReorged, .onchainTransactionEvicted:
                    // Savings are bitkit-core's, which announces its own transactions
                    break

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

// MARK: Fees

extension LightningService {
    func estimateRoutingFees(bolt11: String, amountSats: UInt64? = nil) async throws -> UInt64 {
        guard let rail = channelFreeRail, await rail.isReady else { throw ChannelFreeRailUnavailable() }
        return try await rail.estimateRoutingFees(bolt11: bolt11, amountSats: amountSats)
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
}

/// The attempts recorded and the sends in flight on each rail when a listing was about to be read.
// MARK: - Network conversion

extension Network {
    var ldk: LDKNode.Network {
        switch self {
        case .bitcoin: .bitcoin
        case .testnet: .testnet
        case .signet: .signet
        case .regtest: .regtest
        }
    }
}

// MARK: - Address type conversion

extension AddressType {
    init(ldk addressType: LDKNode.AddressType) {
        switch addressType {
        case .legacy: self = .legacy
        case .nestedSegwit: self = .nestedSegwit
        case .nativeSegwit: self = .nativeSegwit
        case .taproot: self = .taproot
        }
    }

    var ldk: LDKNode.AddressType {
        switch self {
        case .legacy: .legacy
        case .nestedSegwit: .nestedSegwit
        case .nativeSegwit: .nativeSegwit
        case .taproot: .taproot
        }
    }
}

struct AttemptMark {
    let records: Int
    let railInFlight: Set<String>
}

/// Carries the node into the sync queue's closures; ldk-node's `Node` can be called from any thread.
private struct SyncingNode: @unchecked Sendable {
    let node: Node
}
