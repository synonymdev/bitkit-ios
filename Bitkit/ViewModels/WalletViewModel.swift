import BitkitCore
import Combine
import LDKNode
import SwiftUI

/// The swap updates stream did not stop within `WalletViewModel.swapUpdatesWipeStopTimeout`.
struct SwapUpdatesStopTimeoutError: Error {}

@MainActor
class WalletViewModel: ObservableObject {
    let usdtWallet: UsdtWalletManager
    @Published var walletExists: Bool? = nil
    private var cancellables = Set<AnyCancellable>()
    @Published var isSyncingWallet = false // Syncing both LN and on chain
    @AppStorage("totalBalanceSats") var totalBalanceSats: Int = 0 // Combined onchain and LN
    @AppStorage("totalOnchainSats") var totalOnchainSats: Int = 0 // The total balance of our on-chain wallet
    @AppStorage("totalLightningSats") var totalLightningSats: Int = 0 // Combined LN
    @AppStorage("spendableOnchainBalanceSats") var spendableOnchainBalanceSats: Int = 0 // The spendable balance of our on-chain wallet
    @AppStorage("maxSendLightningSats") var maxSendLightningSats: Int = 0 // Maximum amount that can be sent via lightning (outbound capacity)
    @AppStorage("channelFundableBalanceSats") var channelFundableBalanceSats: Int = 0 // Balance usable for channel funding (excludes Legacy UTXOs)

    // Receive flow
    @AppStorage("onchainAddress") var onchainAddress = ""
    @AppStorage("bolt11") var bolt11 = ""
    @AppStorage("bip21") var bip21 = ""
    @Published private(set) var isReceiveInvoiceUpdating = false
    @Published private(set) var receiveInvoiceError: String?
    private var receiveRefreshID = UUID()
    private var sparkReadiness = SparkReadinessTransition()
    private var receiveCommitID = UUID()

    var hasCoherentReceiveInvoice: Bool {
        guard !bolt11.isEmpty,
              let query = URLComponents(string: bip21)?.queryItems
        else { return false }
        return query.first(where: { $0.name == "lightning" })?.value == bolt11
    }

    @AppStorage("publicPaykitBolt11") var publicPaykitBolt11 = ""
    @AppStorage("publicPaykitBolt11PaymentHash") var publicPaykitBolt11PaymentHash = ""
    @AppStorage("publicPaykitBolt11ExpiresAt") var publicPaykitBolt11ExpiresAt = 0.0
    private(set) var publicPaykitInvoiceRevision = UUID()
    private var pendingPublicPaykitInvoiceRefresh: (@MainActor () -> Bool)?
    @AppStorage("channelCount") var channelCount: Int = 0 // Keeping a cached version of this so we can better anticipate the receive flow UI

    // Send flow
    @Published var sendAmountSats: UInt64?
    @Published var selectedFeeRateSatsPerVByte: UInt32?
    /// True once the send flow gave up loading the fee rate, so the confirmation offers a retry instead of waiting forever.
    @Published private(set) var feeRateLoadFailed = false
    @Published var selectedSpeed: TransactionSpeed = .normal
    private var feeRateChoice: UUID?
    @Published var selectedUtxos: [SpendableUtxo]?
    @Published var availableUtxos: [SpendableUtxo] = []
    @Published var isMaxAmountSend: Bool = false
    /// Cached Lightning routing fee estimate for the active send (confirmation, fee picker instant row).
    @Published var routingFeeEstimateSats: UInt64 = 0

    /// Shared eligibility check for the unified invoice switch UI.
    /// - Parameter amountSats: The amount the user intends to send (on-chain invoice amount or current entered amount).
    /// - Returns: True when the amount is >= dust and can be paid from both on-chain (spendable) and Lightning (max send).
    func canSwitchWalletForUnifiedInvoice(amountSats: UInt64) -> Bool {
        guard amountSats >= UInt64(Env.dustLimit), spendableOnchainBalanceSats >= 0, maxSendLightningSats >= 0 else { return false }

        return amountSats <= UInt64(spendableOnchainBalanceSats) && amountSats <= UInt64(maxSendLightningSats)
    }

    /// LNURL withdraw flow
    @Published var lnurlWithdrawAmount: UInt64?

    // For bolt11 details and bip21 params
    var invoiceAmountSats: UInt64 = 0
    var invoiceNote: String = ""

    @Published var nodeLifecycleState: NodeLifecycleState = .stopped
    @Published var nodeStatus: NodeStatus?
    @Published var nodeId: String?
    @Published var balanceDetails: BalanceDetails?
    @Published var peers: [PeerDetails]?
    @Published var channels: [ChannelDetails]?
    private var eventHandlers: [String: (Event) -> Void] = [:]
    private(set) var watchSendContinuations: [String: CheckedContinuation<SettledLightningPayment, Error>] = [:]
    private var probeOutcomes: [PaymentId: ProbeOutcome] = [:]

    @AppStorage("legacyNetworkGraphCleanupDone") private var legacyNetworkGraphCleanupDone = false
    @AppStorage(PaykitFeatureFlags.uiEnabledKey) private var isPaykitUIEnabled = PaykitFeatureFlags.uiEnabledByDefault
    @AppStorage(PublicPaykitService.publishingEnabledKey) private var sharesPublicPaykitEndpoints = false

    private static let publicPaykitInvoiceRefreshBufferSeconds: TimeInterval = 30 * 60
    private static let paykitChannelUsabilityRefreshDelay: UInt64 = 5_000_000_000

    private var isPaykitUIActive: Bool {
        PaykitFeatureFlags.isUIAvailable && isPaykitUIEnabled
    }

    private let swapUpdatesStream: SwapUpdatesStreaming
    private let swapUpdatesWipeStopTimeout: Duration
    private let nodeLifecycleWipeTimeout: Duration
    private let lightningService: LightningService
    private let nodeLifecycle: NodeLifecycleService
    private let coreService: CoreService
    private let electrumConfigService: ElectrumConfigService
    private let rgsConfigService: RgsConfigService
    private let balanceManager: BalanceManager
    private let transferService: TransferService
    private let sheetViewModel: SheetViewModel
    private let feeEstimatesManager: FeeEstimatesManager
    private let pubkyProfile: PubkyProfileManager?

    @Published var isRestoringWallet = false
    @Published var balanceInTransferToSavings: Int = 0
    @Published var balanceInTransferToSpending: Int = 0
    @Published var forceCloseClaimableAtHeight: UInt32?
    @Published var currentBlockHeight: UInt32 = 0
    @Published var isRetryingLightningPayment = false

    private var isNodeLifecycleOperationActive = false
    private var nodeLifecycleWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    /// How long a wipe waits for a start or stop in flight, which a hung node start could otherwise hold forever.
    nonisolated static let nodeLifecycleWipeTimeout: Duration = .seconds(30)
    private var isStartAdmissionClosedForWipe = false

    init(
        lightningService: LightningService = .shared,
        nodeLifecycle: NodeLifecycleService? = nil,
        coreService: CoreService = .shared,
        electrumConfigService: ElectrumConfigService = ElectrumConfigService(),
        rgsConfigService: RgsConfigService = RgsConfigService(),
        transferService: TransferService,
        sheetViewModel: SheetViewModel,
        feeEstimatesManager: FeeEstimatesManager,
        onchainAttemptService: OnchainSendAttemptService = .shared,
        pubkyProfile: PubkyProfileManager? = nil,
        usdtWallet: UsdtWalletManager? = nil,
        swapUpdatesStream: SwapUpdatesStreaming = BoltzService.shared,
        swapUpdatesWipeStopTimeout: Duration = WalletViewModel.swapUpdatesWipeStopTimeout,
        nodeLifecycleWipeTimeout: Duration = WalletViewModel.nodeLifecycleWipeTimeout
    ) {
        self.nodeLifecycleWipeTimeout = nodeLifecycleWipeTimeout
        self.usdtWallet = usdtWallet ?? UsdtWalletManager()
        self.swapUpdatesStream = swapUpdatesStream
        self.swapUpdatesWipeStopTimeout = swapUpdatesWipeStopTimeout
        self.lightningService = lightningService
        self.nodeLifecycle = nodeLifecycle ?? lightningService
        self.coreService = coreService
        self.electrumConfigService = electrumConfigService
        self.rgsConfigService = rgsConfigService
        lightningService.savedServerUrls = {
            (electrumConfigService.getCurrentServer().fullUrl, rgsConfigService.getCurrentServerUrl())
        }
        self.transferService = transferService
        self.sheetViewModel = sheetViewModel
        self.feeEstimatesManager = feeEstimatesManager
        self.pubkyProfile = pubkyProfile
        BackupService.shared.usdtWallet = self.usdtWallet
        balanceManager = BalanceManager(
            lightningService: lightningService,
            transferService: transferService,
            coreService: coreService
        )
        Task {
            do {
                _ = try await onchainAttemptService.resumeAcceptedTransfer(
                    walletId: OnchainSendAttemptService.walletId(index: lightningService.currentWalletIndex)
                )
            } catch {
                Logger.warn("Accepted order local follow-up remains guarded: \(error)", context: "WalletViewModel")
            }
        }
        let onchainObservation: @Sendable (String, Bool) async -> Void = { txid, isConfirmed in
            let walletId = OnchainSendAttemptService.walletId(index: lightningService.currentWalletIndex)
            do {
                guard try await onchainAttemptService.observeTransaction(txid: txid, walletId: walletId, isConfirmed: isConfirmed) else { return }
                _ = try await onchainAttemptService.resumeAcceptedOrdinarySend(walletId: walletId, observedTxid: txid)
                _ = try await onchainAttemptService.resumeAcceptedTransfer(walletId: walletId)
                await PaykitPaymentProofService.shared.reconcile()
            } catch {
                Logger.warn("Observed payment local follow-up remains guarded: \(error)", context: "WalletViewModel")
            }
        }
        lightningService.onchainTransactionReceived = { await onchainObservation($0, false) }
        lightningService.onchainTransactionConfirmed = { await onchainObservation($0, true) }
        lightningService.channelFreeRailSupported = { await MainActor.run { SparkManager.shared.isSupported } }
        // A Spark funding whose outcome was unknown resolves later, from the pending screen or once the chain shows it.
        OnchainSendAttemptService.localResolutionPublisher
            .sink { resolution in
                Task { _ = await SparkFundingRecovery.follow(resolution) }
            }
            .store(in: &cancellables)
        SparkManager.shared.onStateChanged = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Paykit may have published without a Lightning endpoint before Spark connected, so republish once
                // it becomes ready; that refresh also updates the balance and the receive invoice.
                if self.sparkReadiness.becameReady(SparkManager.shared.isReady) {
                    await self.refreshPaykitEndpointsAfterChannelAvailabilityChanged(reason: "spark-ready refresh", forceRefreshLightning: true)
                    return
                }
                await self.updateBalanceState()
                try? await self.refreshBip21(reportsError: false)
            }
        }
        lightningService.onchainActivityWillPersist = { [weak self] in
            guard let self else { return nil }
            let isSessionCurrent = publicPaykitPublicationAdmission()
            return { await self.refreshPublicPaykitAddressIfNeeded(isSessionCurrent: isSessionCurrent) }
        }
    }

    /// Convenience initializer for previews and testing
    convenience init(pubkyProfile: PubkyProfileManager? = nil, usdtWallet: UsdtWalletManager? = nil) {
        let transferService = TransferService(
            lightningService: .shared
        )
        self.init(
            transferService: transferService, sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), pubkyProfile: pubkyProfile, usdtWallet: usdtWallet
        )
    }

    func setWalletExistsState() throws {
        walletExists = try Keychain.exists(key: .bip39Mnemonic(index: 0))
    }

    /// The event streams of moves still waiting for their outcome, by listener id: `wipe` ends them, since the wiped
    /// node reports no late outcome.
    private var moveEventSinks: [String: AsyncStream<Event>.Continuation] = [:]

    func addOnEvent(id: String, handler: @escaping (Event) -> Void) {
        eventHandlers[id] = handler
    }

    func notifyEventHandlers(_ event: Event) {
        for handler in eventHandlers.values {
            handler(event)
        }
    }

    func removeOnEvent(id: String) {
        eventHandlers.removeValue(forKey: id)
    }

    func start(walletIndex: Int = 0) async throws {
        guard try await withNodeLifecycleLock({ try await startNode(walletIndex: walletIndex) }) else { return }
        // A start that finished late does nothing more once a wipe is under way
        guard !isStartAdmissionClosedForWipe, !WipeCoordinator.shared.isGateUp else { return }

        do {
            try await lightningService.disconnectIdlePeers()
        } catch {
            Logger.error("Failed to disconnect idle peers: \(error)")
        }

        // Migration only: fetch peers from remote backup (once) and persist in ldk-node
        let peerUris = await MigrationsService.shared.tryFetchMigrationPeersFromBackup(walletIndex: walletIndex)
        for uri in peerUris {
            guard let peer = try? LnPeer(connection: uri) else { continue }
            do {
                try await lightningService.connectPeer(peer: peer, persist: true)
            } catch {
                Logger.error("Failed to connect migration peer \(peer.nodeId): \(error)")
            }
        }

        // Detached, so an unreachable Blocktank never delays the start
        Task { await connectMovedPeers() }

        Task { @MainActor in
            try? await refreshBip21(syncPublicPaykit: false)
        }

        // Always sync on start but don't need to wait for this
        Task { @MainActor in
            try? await sync()
        }
    }

    /// Follows Blocktank nodes that moved, as the node only dials the address it saved for them.
    private func connectMovedPeers() async {
        var listed: [ILspNode]?
        do {
            listed = try await coreService.blocktank.info(refresh: true)?.nodes
        } catch {
            Logger.warn("Failed to fetch Blocktank nodes: \(error)", context: "WalletViewModel")
        }
        do {
            let lspNodes = listed.flatMap { $0.isEmpty ? nil : $0 } ?? Env.blocktankFallbackNodes
            try await lightningService.connectMovedPeers(lspNodes: lspNodes)
            await syncStateAsync()
        } catch {
            Logger.warn("Failed to connect moved Blocktank peers: \(error)", context: "WalletViewModel")
        }
    }

    private func startNode(walletIndex: Int) async throws -> Bool {
        guard !isStartAdmissionClosedForWipe, !WipeCoordinator.shared.isGateUp else {
            Logger.warn("Refusing to start the node while a wallet wipe is pending", context: "WalletViewModel")
            throw AppError(serviceError: .wipeInProgress)
        }

        if !nodeLifecycle.hasNode, nodeLifecycleState == .running {
            Logger.warn("Node lifecycle was running but service node is missing, restarting", context: "WalletViewModel")
            nodeLifecycleState = .stopped
        }

        if nodeLifecycleState == .running {
            await markNodeStoppedIfItStoppedItself()
        }

        // Guard against concurrent starts - only allow start from stopped, initializing, or error states
        switch nodeLifecycleState {
        case .stopped, .initializing, .errorStarting:
            break // Allowed to proceed
        case .starting, .running, .stopping:
            Logger.debug("Node already starting or running, skipping start")
            return false
        }

        if nodeLifecycleState != .initializing {
            // Initializing means it's a wallet restore or create so we need to show the loading view
            nodeLifecycleState = .starting
        }

        syncState()
        // Spark needs no node, so it starts alongside it and keeps running while the node stops.
        Task { await SparkManager.shared.start(walletIndex: walletIndex) }
        do {
            let electrumServerUrl = electrumConfigService.getCurrentServer().fullUrl
            let rgsServerUrl = rgsConfigService.getCurrentServerUrl()

            try await MigrationsService.shared.withPendingChannelMigration { migration in
                let channelMigration = migration.map {
                    ChannelDataMigration(
                        channelManager: [UInt8]($0.channelManager),
                        channelMonitors: $0.channelMonitors.map { [UInt8]($0) }
                    )
                }

                await runLegacyNetworkGraphCleanupIfNeeded()

                await nodeLifecycle.discardStoppedNode()
                try await nodeLifecycle.setup(
                    walletIndex: walletIndex,
                    electrumServerUrl: electrumServerUrl,
                    rgsServerUrl: rgsServerUrl.isEmpty ? nil : rgsServerUrl,
                    channelMigration: channelMigration
                )
            }
            try await nodeLifecycle.start(onEvent: { event in
                Task { @MainActor in
                    self.notifyEventHandlers(event)

                    // Handle specific events for targeted UI updates
                    switch event {
                    case let .probeSuccessful(paymentId, paymentHash: paymentHash, routeFeeMsat: routeFeeMsat):
                        self.cacheProbeOutcome(
                            success: true,
                            paymentId: paymentId,
                            paymentHash: paymentHash,
                            shortChannelId: nil,
                            routeFeeMsat: routeFeeMsat
                        )
                    case let .probeFailed(paymentId, paymentHash: paymentHash, shortChannelId: shortChannelId, routeFeeMsat: routeFeeMsat):
                        self.cacheProbeOutcome(
                            success: false,
                            paymentId: paymentId,
                            paymentHash: paymentHash,
                            shortChannelId: shortChannelId.map(String.init),
                            routeFeeMsat: routeFeeMsat
                        )
                    case let .paymentReceived(_, paymentHash, _, _):
                        self.invalidateReceiveInvoice()
                        let rotatedPublicInvoice = self.isPaykitUIActive && self.rotatePublicPaykitInvoiceIfNeeded(paymentHash: paymentHash)
                        let isSessionCurrent = self.publicPaykitPublicationAdmission()
                        Task {
                            await self.refreshAfterPaymentReceived(
                                paymentHash: paymentHash, rotatedPublicInvoice: rotatedPublicInvoice, isSessionCurrent: isSessionCurrent
                            )
                        }
                    case .channelReady:
                        self.invalidateReceiveInvoice()
                        Task {
                            await self.refreshAndSyncState()
                            try? await self.refreshBip21(reportsError: false)
                            await self.refreshPaykitEndpointsAfterChannelAvailabilityChanged(reason: "channel-ready refresh")
                            try? await Task.sleep(nanoseconds: Self.paykitChannelUsabilityRefreshDelay)
                            guard !Task.isCancelled else { return }
                            await self.refreshAndSyncState()
                            try? await self.refreshBip21(reportsError: false)
                            await self.refreshPaykitEndpointsAfterChannelAvailabilityChanged(
                                reason: "channel-ready delayed refresh",
                                forceRefreshLightning: true
                            )
                        }

                    case let .channelClosed(channelId, _, _, reason):
                        self.invalidateReceiveInvoice()
                        Task {
                            await self.refreshAfterChannelClosed(channelId: channelId, reason: reason)
                        }

                    // MARK: Onchain Transaction Events

                    case let .onchainTransactionReceived(_, details):
                        Task {
                            await self.refreshAndSyncState()
                            if self.isPaykitUIActive {
                                await PrivatePaykitService.shared.handleOnchainActivity(
                                    receivedAddresses: details.outputs.compactMap(\.scriptpubkeyAddress),
                                    wallet: self
                                )
                            }
                        }

                    case let .onchainTransactionConfirmed(_, _, _, _, details):
                        Task {
                            await self.refreshAndSyncState()
                            if self.isPaykitUIActive {
                                await PrivatePaykitService.shared.handleOnchainActivity(
                                    receivedAddresses: details.outputs.compactMap(\.scriptpubkeyAddress),
                                    wallet: self
                                )
                            }
                        }

                    case .onchainTransactionReplaced, .onchainTransactionReorged, .onchainTransactionEvicted:
                        Task {
                            await self.refreshAndSyncState()
                            if self.isPaykitUIActive {
                                await PrivatePaykitService.shared.handleOnchainActivity(wallet: self)
                            }
                        }

                    // MARK: Sync Events

                    case let .syncProgress(syncType, progressPercent, syncCurrentBlockHeight, _):
                        self.isSyncingWallet = true
                        if syncCurrentBlockHeight > self.currentBlockHeight {
                            self.currentBlockHeight = syncCurrentBlockHeight
                        }
                        Logger.debug("Sync progress: \(syncType) \(progressPercent)%")

                    case let .syncCompleted(syncType, syncedBlockHeight):
                        self.isSyncingWallet = false
                        self.currentBlockHeight = syncedBlockHeight
                        Logger.info("Sync completed: \(syncType) at height \(syncedBlockHeight)")
                        let isSessionCurrent = self.publicPaykitPublicationAdmission()
                        Task {
                            await self.refreshAndSyncState()
                            await self.refreshPublicPaykitAddressIfNeeded(isSessionCurrent: isSessionCurrent)
                        }

                    // MARK: Balance Events

                    case .balanceChanged:
                        Task {
                            await self.refreshAndSyncState()
                        }
                    default:
                        break
                    }
                }
            })
        } catch {
            nodeLifecycleState = .errorStarting(cause: error)
            throw error
        }

        nodeLifecycleState = .running

        syncState()
        return true
    }

    /// Fetches orphaned channel monitors from RN remote backup before LDK setup.
    /// Returns (migration data if found, whether all monitors were successfully retrieved).
    private func fetchOrphanedChannelMonitorsIfNeeded(walletIndex: Int) async -> (PendingChannelMigration?, Bool) {
        let migrations = MigrationsService.shared
        guard !migrations.isChannelRecoveryChecked else { return (nil, true) }

        Logger.info("Running pre-startup channel monitor recovery check", context: "WalletViewModel")

        do {
            guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)) else {
                Logger.debug("Channel recovery: no mnemonic, skipping", context: "WalletViewModel")
                migrations.isChannelRecoveryChecked = true
                return (nil, true)
            }
            let passphrase = try? Keychain.loadString(key: .bip39Passphrase(index: walletIndex))

            RNBackupClient.shared.reset()
            try await RNBackupClient.shared.setup(mnemonic: mnemonic, passphrase: passphrase)

            let allRetrieved = await migrations.fetchRNRemoteLdkData()

            if let migration = migrations.pendingChannelMigration {
                Logger.info(
                    "Found \(migration.channelMonitors.count) monitors on RN backup for pre-startup recovery",
                    context: "WalletViewModel"
                )
                return (migration, allRetrieved)
            } else {
                Logger.info("No channel monitors found on RN backup", context: "WalletViewModel")
                return (nil, allRetrieved)
            }
        } catch {
            Logger.error("Pre-startup channel monitor fetch failed: \(error)", context: "WalletViewModel")
            return (nil, false)
        }
    }

    func stopLightningNode(clearEventCallback: Bool = false) async throws {
        try await withNodeLifecycleLock {
            try await stopNodeLocked(clearEventCallback: clearEventCallback)
        }
    }

    /// Refuses every later start, then stops whatever node is built once a start in flight has settled, whatever state
    /// it reports: a start that failed leaves a node that is built but not running.
    func stopForWipe() async throws {
        closeStartAdmissionForWipe()
        try await withNodeLifecycleLockForWipe {
            // With or without a node, as a swap flow opens the stream without one. First, so a stop that times out fails the
            // wipe with the node untouched.
            try await stopSwapUpdatesForWipe()
            if nodeLifecycle.hasNode {
                try await stopNodeLocked(clearEventCallback: true, swapUpdatesStopped: true)
            }
            guard !nodeLifecycle.hasNode else {
                throw AppError(serviceError: .nodeStillRunning)
            }
        }
    }

    func closeStartAdmissionForWipe() {
        isStartAdmissionClosedForWipe = true
        cancelPaykitPostSync()
    }

    private func stopNodeLocked(clearEventCallback: Bool, swapUpdatesStopped: Bool = false) async throws {
        nodeLifecycleState = .stopping
        if !swapUpdatesStopped {
            // Stop the swap updates stream with the node; it restarts on the next wallet start.
            await stopSwapUpdates()
        }

        do {
            try await nodeLifecycle.stop(clearEventCallback: clearEventCallback)
        } catch {
            Logger.warn("Failed to stop Lightning node: \(error)", context: "WalletViewModel")
            nodeLifecycleState = await nodeLifecycle.isNodeRunning() ? .running : .stopped
            syncState()
            throw error
        }

        nodeLifecycleState = .stopped
        probeOutcomes.removeAll()
        syncState()
    }

    private func withNodeLifecycleLock<T>(_ operation: () async throws -> T) async rethrows -> T {
        _ = await acquireNodeLifecycleLock(timeout: nil)
        defer { releaseNodeLifecycleLock() }
        return try await operation()
    }

    private func withNodeLifecycleLockForWipe<T>(_ operation: () async throws -> T) async throws -> T {
        guard await acquireNodeLifecycleLock(timeout: nodeLifecycleWipeTimeout) else {
            Logger.warn("A node start or stop in flight held the wipe too long", context: "WalletViewModel")
            throw WipeWaitTimeoutError(wait: "node lifecycle")
        }
        defer { releaseNodeLifecycleLock() }
        return try await operation()
    }

    private func acquireNodeLifecycleLock(timeout: Duration?) async -> Bool {
        guard isNodeLifecycleOperationActive else {
            isNodeLifecycleOperationActive = true
            return true
        }

        let id = UUID()
        return await withCheckedContinuation { continuation in
            nodeLifecycleWaiters.append((id, continuation))
            guard let timeout else { return }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.abandonNodeLifecycleWait(id)
            }
        }
    }

    private func abandonNodeLifecycleWait(_ id: UUID) {
        guard let index = nodeLifecycleWaiters.firstIndex(where: { $0.id == id }) else { return }
        nodeLifecycleWaiters.remove(at: index).continuation.resume(returning: false)
    }

    private func releaseNodeLifecycleLock() {
        guard !nodeLifecycleWaiters.isEmpty else {
            isNodeLifecycleOperationActive = false
            return
        }

        nodeLifecycleWaiters.removeFirst().continuation.resume(returning: true)
    }

    // MARK: - Boltz swap updates stream

    /// Base backoff between swap updates stream attempts; scales linearly per attempt.
    private static let swapUpdatesRetryDelay: TimeInterval = 5
    /// Upper bound for the backoff between swap updates stream attempts.
    private static let swapUpdatesRetryCap: TimeInterval = 60
    /// Ceiling on swap updates stream start attempts per run (~14 min of backoff). Giving up is
    /// safe: the stream is retried on the next node start and when entering a swap flow.
    private static let swapUpdatesMaxAttempts = 20
    /// Upper bound on how long a wipe waits for the stream to stop. bitkit-core subscribes each pending swap while it holds
    /// the lock its stop takes, for up to about 10 s a swap while Boltz is unreachable.
    nonisolated static let swapUpdatesWipeStopTimeout: Duration = .seconds(30)

    private var swapUpdatesTask: Task<Void, Never>?
    private var paykitPostSyncTask: Task<Void, Never>?
    private var pendingPaykitPostSyncSession: (@MainActor () -> Bool)?
    /// Replaces the Paykit follow-up of a sync in tests, so a pass can be held open without a homeserver.
    var paykitPostSyncOperationForTesting: (@MainActor (@escaping @MainActor () -> Bool) async -> Void)?
    private var swapEventsTask: Task<Void, Never>?
    private var swapUpdatesRunning = false

    /// Ensure the swap updates stream is running so pending LN -> onchain swaps are tracked and
    /// auto-claimed. A live stream is left untouched: restarting it would abort bitkit-core's
    /// background tasks and could race an in-flight claim. Safe to call repeatedly. Runs only
    /// where swaps are supported and enabled in dev settings, see `BoltzService.isSwapEnabled`.
    func ensureSwapUpdatesRunning() {
        // The stream holds the wallet's mnemonic, so once a wipe starts nothing opens it again.
        guard !isStartAdmissionClosedForWipe, swapUpdatesStream.isSwapEnabled else { return }
        collectSwapEventsOnce()
        guard !swapUpdatesRunning, swapUpdatesTask == nil else { return }
        swapUpdatesTask = Task { [weak self] in
            await self?.startSwapUpdatesWithRetry()
        }
    }

    /// Open the swap updates stream so any pending LN -> onchain swaps resume and auto-claim.
    /// Uses the wallet's current fee rate for the claim tx. Retries up to a ceiling: without the
    /// stream a paid swap has nothing to broadcast its claim, so give up only after
    /// `swapUpdatesMaxAttempts` and leave the next trigger to retry. Once started, bitkit-core
    /// keeps the WebSocket alive with its own reconnect loop.
    private func startSwapUpdatesWithRetry() async {
        var attempt = 0
        while !Task.isCancelled, attempt < Self.swapUpdatesMaxAttempts {
            do {
                var feeRate: Double?
                if let rates = await feeEstimatesManager.getEstimates() {
                    feeRate = Double(SettingsViewModel.shared.defaultTransactionSpeed.getFeeRate(from: rates))
                }
                try await swapUpdatesStream.startUpdates(feeRateSatPerVb: feeRate, acceptZeroConf: true)
                swapUpdatesRunning = true
                return
            } catch {
                attempt += 1
                Logger.warn("Failed to start swap updates, attempt \(attempt)", context: "WalletViewModel")
                let delay = min(Self.swapUpdatesRetryDelay * Double(attempt), Self.swapUpdatesRetryCap)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        if !Task.isCancelled {
            Logger.warn("Gave up starting swap updates after \(attempt) attempts", context: "WalletViewModel")
            // Free the slot so the next trigger (node start or entering a swap flow) can retry;
            // a parked spent task would keep ensureSwapUpdatesRunning from ever starting one.
            swapUpdatesTask = nil
        }
    }

    /// Refresh balances when a swap lands on-chain so savings reflect it without a manual sync.
    private func collectSwapEventsOnce() {
        guard swapEventsTask == nil else { return }
        swapEventsTask = Task { [weak self, swapUpdatesStream] in
            for await event in swapUpdatesStream.events() {
                if case let .claimed(swapId, _) = event {
                    Logger.info("Savings swap claimed: \(swapId)", context: "WalletViewModel")
                    await self?.syncStateAsync()
                }
            }
        }
    }

    /// With `awaitingStart`, returns only once no start can land any more: a start handed to bitkit-core cannot be cancelled,
    /// and one landing after the stop would keep the stream running. A node stop does not wait, as the next start reopens it.
    private func stopSwapUpdates(awaitingStart: Bool = false) async {
        let startTask = swapUpdatesTask
        startTask?.cancel()
        if awaitingStart {
            await startTask?.value
        }
        swapUpdatesTask = nil
        swapUpdatesRunning = false
        await swapUpdatesStream.stopUpdates()
    }

    /// Bounded, so a wipe fails before it deletes anything instead of waiting on Boltz. The stop goes on after a timeout,
    /// and a retried wipe waits for it again.
    private func stopSwapUpdatesForWipe() async throws {
        guard await withDeadline(swapUpdatesWipeStopTimeout, { await self.stopSwapUpdates(awaitingStart: true) }) != nil else {
            throw SwapUpdatesStopTimeoutError()
        }
    }

    func createInvoice(amountSats: UInt64? = nil, note: String, expirySecs: UInt32? = nil, isPaykitEndpoint: Bool = false) async throws -> String {
        let finalExpirySecs = expirySecs ?? 60 * 60 * 24
        let invoice = try await lightningService.receive(
            amountSats: amountSats,
            description: note,
            expirySecs: finalExpirySecs,
            isPaykitEndpoint: isPaykitEndpoint
        )
        return invoice.lowercased()
    }

    func createInvoiceMsats(amountMsats: UInt64, note: String, expirySecs: UInt32? = nil) async throws -> String {
        let finalExpirySecs = expirySecs ?? 60 * 60 * 24
        let invoice = try await lightningService.receiveMsats(amountMsats: amountMsats, description: note, expirySecs: finalExpirySecs)
        return invoice.lowercased()
    }

    @discardableResult
    func waitForNodeToRun(timeoutSeconds: Double = 10.0) async -> Bool {
        guard nodeLifecycleState != .running else { return true }

        if nodeLifecycleState != .starting {
            return false
        }

        let startTime = Date()

        while nodeLifecycleState == .starting {
            try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 second delay

            // Check for timeout
            if Date().timeIntervalSince(startTime) > timeoutSeconds {
                return false
            }

            // Break if task cancelled
            if Task.isCancelled {
                break
            }
        }

        return nodeLifecycleState == .running
    }

    func sync() async throws {
        let isSessionCurrent = publicPaykitPublicationAdmission()
        syncState()

        if isSyncingWallet {
            Logger.warn("Sync already in progress, waiting for existing sync.")
            while isSyncingWallet {
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            return
        }

        if MigrationsService.shared.isShowingMigrationLoading {
            return
        }

        isSyncingWallet = true
        syncState()

        do {
            try await lightningService.sync()
        } catch {
            isSyncingWallet = false
            throw error
        }

        isSyncingWallet = false
        syncState()
        QuickPayPaymentCoordinator.shared.reconcileAgainstLdk()
        schedulePaykitPostSync(isSessionCurrent: isSessionCurrent)
    }

    /// Runs the Paykit follow-up of a node sync off the caller's path: each step can wait on a homeserver write lock,
    /// so a caller such as pull-to-refresh must not wait for it. A sync that lands while one runs queues one more pass.
    func schedulePaykitPostSync(isSessionCurrent: @escaping @MainActor () -> Bool) {
        guard !isPaykitPostSyncBlockedByWipe else { return }
        pendingPaykitPostSyncSession = isSessionCurrent
        guard paykitPostSyncTask == nil else { return }
        paykitPostSyncTask = Task { [weak self] in
            while let self, !Task.isCancelled, !isPaykitPostSyncBlockedByWipe, let session = pendingPaykitPostSyncSession {
                pendingPaykitPostSyncSession = nil
                if let operation = paykitPostSyncOperationForTesting {
                    await operation(session)
                } else {
                    await runPaykitPostSync(isSessionCurrent: session)
                }
            }
            if !Task.isCancelled {
                self?.paykitPostSyncTask = nil
            }
        }
    }

    private func runPaykitPostSync(isSessionCurrent: @escaping @MainActor () -> Bool) async {
        await refreshPublicPaykitAddressIfNeeded(isSessionCurrent: isSessionCurrent)
        guard !Task.isCancelled, isPaykitUIActive else { return }
        await PrivatePaykitService.shared.reconcileReceivedPayments(wallet: self)
        guard !Task.isCancelled, isPaykitUIActive else { return }
        await PrivatePaykitService.shared.handleOnchainActivity(wallet: self)
    }

    /// Waits for the Paykit follow-up of earlier syncs, including a pass queued while one ran. For callers that must
    /// act after it, such as the foreground endpoint refresh, which would otherwise race its publication.
    func waitForPaykitPostSync() async {
        while let task = paykitPostSyncTask, !Task.isCancelled {
            await task.value
        }
    }

    private var isPaykitPostSyncBlockedByWipe: Bool {
        isStartAdmissionClosedForWipe || WipeCoordinator.shared.isGateUp
    }

    private func cancelPaykitPostSync() {
        pendingPaykitPostSyncSession = nil
        paykitPostSyncTask?.cancel()
        paykitPostSyncTask = nil
    }

    /// Sends bitcoin to an on-chain address
    /// - Parameters:
    ///   - address: The bitcoin address to send to
    ///   - sats: The amount in satoshis to send
    ///   - isMaxAmount: Whether this is a max amount send (uses sendAllToAddress)
    /// - Returns: The backend's broadcast result and the attempted transaction ID
    /// - Throws: An error if the transaction fails or if fee rates cannot be retrieved
    func send(
        address: String,
        sats: UInt64,
        isMaxAmount: Bool = false,
        requestId: PaykitPaymentRequest.ID? = nil,
        paymentIdentity: String? = nil,
        followupContext: OnchainSendFollowupContext? = nil,
        reviewedMiningFeeSats: UInt64? = nil,
        reapprovedCandidateTxid: String? = nil,
        paymentDeadline: PaykitPreciseInstant? = nil,
        beforeBroadcastAttempt: () async throws -> Void = {},
        onPreDispatchFailure: (Error) async throws -> Void = { _ in throw OnchainSendAttemptError.preDispatchCleanupFailed }
    ) async throws -> OnchainSendResult {
        guard let selectedFeeRateSatsPerVByte else {
            throw AppError(message: "Fee rate not set", debugMessage: "Please set a fee rate before selecting UTXOs.")
        }

        if let selectedUtxos {
            Logger.info("Using selected UTXO for send: \(selectedUtxos)")
        } else {
            Logger.warn("No UTXO selected, using default selection algorithm.")
        }

        let result = try await OnchainSendAttemptService.shared.send(
            using: lightningService,
            address: address,
            amountSats: sats,
            satsPerVbyte: selectedFeeRateSatsPerVByte,
            utxosToSpend: selectedUtxos,
            isMaxAmount: isMaxAmount,
            requestId: requestId,
            paymentIdentity: paymentIdentity,
            followupContext: followupContext,
            reviewedMiningFeeSats: reviewedMiningFeeSats,
            reapprovedCandidateTxid: reapprovedCandidateTxid,
            paymentDeadline: paymentDeadline,
            beforeBroadcastAttempt: beforeBroadcastAttempt,
            onPreDispatchFailure: onPreDispatchFailure
        )

        if case .accepted = result {
            Task {
                try? await sync()
            }
        }

        return result
    }

    func resolvedAcceptedOnchainTransfer(context: OnchainSendPendingContext, attempts: OnchainSendAttemptService) async throws
        -> OnchainSendLocalResolution?
    {
        try await attempts.resolvedAcceptedTransfer(context: context)
    }

    /// Sets the fee rate for the send flow
    /// - Parameter speed: The transaction speed determining the fee rate. If nil, the user's default transaction speed will be used.
    func setFeeRate(speed: TransactionSpeed, isCurrentSend: () -> Bool = { true }) async throws {
        var feeEstimates = await feeEstimatesManager.getEstimates(refresh: true)
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        if feeEstimates == nil {
            Logger.warn("Failed to fetch fresh fee rate, using cached rate.")
            feeEstimates = await feeEstimatesManager.getEstimates(refresh: false)
            guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        }

        guard let feeEstimates else {
            throw AppError(message: "Fees unavailable from bitkit-core", debugMessage: nil)
        }

        selectedFeeRateSatsPerVByte = speed.getFeeRate(from: feeEstimates)
        feeRateLoadFailed = false

        Logger.info("Selected fee rate: \(selectedFeeRateSatsPerVByte ?? 0) sats/vbyte for speed: \(speed)")
    }

    static let feeRateLoadAttempts = 2
    nonisolated static let feeRateRetryDelay: Duration = .seconds(2)

    /// Loads the send flow's fee rate, retrying a failed fetch once. Sets `feeRateLoadFailed` when it still fails.
    func loadFeeRateWithRetry(
        speed: TransactionSpeed,
        retryDelay: Duration = WalletViewModel.feeRateRetryDelay,
        fetch: ((TransactionSpeed) async throws -> Void)? = nil
    ) async throws {
        feeRateLoadFailed = false
        do {
            try await Self.retry(attempts: Self.feeRateLoadAttempts, delay: retryDelay) {
                if let fetch {
                    try await fetch(speed)
                } else {
                    try await setFeeRate(speed: speed)
                }
            }
        } catch {
            if !(error is CancellationError) {
                feeRateLoadFailed = true
            }
            throw error
        }
    }

    /// Runs `operation` up to `attempts` times, waiting `delay` between failures. Cancellation is never retried.
    static func retry(attempts: Int, delay: Duration, operation: () async throws -> Void) async throws {
        var attempt = 1
        while true {
            do {
                try await operation()
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < attempts else { throw error }
                Logger.warn("Fee rate load failed (attempt \(attempt) of \(attempts)): \(error)")
                attempt += 1
                try await Task.sleep(for: delay)
            }
        }
    }

    func loadAvailableUtxos(isCurrentSend: () -> Bool = { true }) async throws {
        let utxos = try await lightningService.listSpendableOutputs()
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        availableUtxos = utxos
    }

    /// Sets the UTXO selection for the send flow using the specified coin selection algorithm.based on chosen fee and target amount
    func setUtxoSelection(
        coinSelectionAlgorythm: CoinSelectionAlgorithm,
        isCurrentSend: () -> Bool = { true },
        listSpendable: (() async throws -> [SpendableUtxo])? = nil,
        selectForAmount: ((UInt64, UInt32, CoinSelectionAlgorithm) async throws -> [SpendableUtxo])? = nil
    ) async throws {
        guard let selectedFeeRateSatsPerVByte else {
            throw AppError(message: "Fee rate not set", debugMessage: "Please set a fee rate before selecting UTXOs.")
        }

        guard let sendAmountSats else {
            throw AppError(message: "Send amount not set", debugMessage: "Please set a send amount before selecting UTXOs.")
        }

        Logger.info(
            "Selecting UTXOs with algorithm: \(coinSelectionAlgorythm), target amount: \(sendAmountSats) sats, fee rate: \(selectedFeeRateSatsPerVByte) sats/vbyte"
        )

        let select = selectForAmount ?? { amount, rate, algorithm in
            try await self.lightningService.selectUtxosWithAlgorithm(
                targetAmountSats: amount, satsPerVbyte: rate, coinSelectionAlgorythm: algorithm, utxos: nil
            )
        }
        let utxos: [SpendableUtxo] = if isMaxAmountSend {
            // A drain amount already accounts for its exact fee. The fixed-payment selector
            // adds conservative recipient overhead and can reject an otherwise valid drain.
            try await (listSpendable ?? { try await self.lightningService.listSpendableOutputs() })()
        } else {
            try await select(sendAmountSats, selectedFeeRateSatsPerVByte, coinSelectionAlgorythm)
        }
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        selectedUtxos = utxos

        Logger.info("Selected UTXOs: \(String(describing: selectedUtxos))")
    }

    /// Gets fee limits for custom fee input
    /// - Returns: Tuple with (minFee, maxFee) in sat/vB
    func getFeeLimits() async -> (minFee: UInt32, maxFee: UInt32) {
        guard let feeEstimates = await feeEstimatesManager.getEstimates(refresh: false) else {
            return (minFee: 1, maxFee: 999)
        }

        let slowRate = TransactionSpeed.slow.getFeeRate(from: feeEstimates)
        let fastRate = TransactionSpeed.fast.getFeeRate(from: feeEstimates)

        // Set minimum to slow rate, maximum to 3x fast rate (capped at 999)
        let minFee = slowRate
        // TODO: check what the max fee rate should be
        let maxFee = min(fastRate * 3, 999)

        return (minFee: minFee, maxFee: maxFee)
    }

    /// Calculates the fee for a transaction
    /// - Parameters:
    ///   - address: The destination address
    ///   - amountSats: The amount to send in satoshis
    ///   - satsPerVByte: The fee rate in satoshis per virtual byte
    ///   - utxosToSpend: Optional specific UTXOs to spend
    /// - Returns: The actual fee in satoshis
    /// - Throws: Error if calculation fails
    func calculateTotalFee(
        address: String,
        amountSats: UInt64,
        satsPerVByte: UInt32,
        utxosToSpend: [SpendableUtxo]? = nil
    ) async throws -> UInt64 {
        return try await lightningService.calculateTotalFee(
            address: address,
            amountSats: amountSats,
            satsPerVByte: satsPerVByte,
            utxosToSpend: utxosToSpend
        )
    }

    /// Estimates the fee for a send-all (drain) transaction
    func estimateSendAllFee(
        address: String,
        satsPerVByte: UInt32
    ) async throws -> UInt64 {
        return try await lightningService.estimateSendAllFee(
            address: address,
            satsPerVByte: satsPerVByte
        )
    }

    private func maxChannelFundableAmount(fundableBalance: UInt64) async -> UInt64 {
        guard fundableBalance > 0 else { return 0 }

        do {
            guard let feeEstimates = await feeEstimatesManager.getEstimates(refresh: false) else {
                return fundableBalance
            }
            let feeRate = TransactionSpeed.normal.getFeeRate(from: feeEstimates)
            let fee = try await lightningService.estimateSendAllFee(address: onchainAddress, satsPerVByte: feeRate)
            return fundableBalance >= fee ? fundableBalance - fee : 0
        } catch {
            Logger.debug("Could not calculate channel funding fee", context: "WalletViewModel")
            return fundableBalance
        }
    }

    /// Calculates the maximum sendable amount for onchain transactions
    /// - Parameters:
    ///   - address: The destination address
    ///   - satsPerVByte: The fee rate in satoshis per virtual byte
    /// - Returns: The maximum amount that can be sent (balance minus fees)
    /// - Throws: Error if calculation fails
    func calculateMaxSendableAmount(
        address: String,
        satsPerVByte: UInt32,
        isCurrentSend: () -> Bool = { true }
    ) async throws -> UInt64 {
        let spendableBalance = UInt64(spendableOnchainBalanceSats)
        try await loadAvailableUtxos(isCurrentSend: isCurrentSend)

        let fee = try await lightningService.estimateSendAllFee(
            address: address,
            satsPerVByte: satsPerVByte
        )

        // Use spendableBalance (not utxoTotal) to respect anchor channel reserves
        return spendableBalance >= fee ? spendableBalance - fee : 0
    }

    /// Estimates the routing fees for a lightning payment
    func estimateRoutingFees(bolt11: String, amountSats: UInt64? = nil) async throws -> UInt64 {
        return try await lightningService.estimateRoutingFees(bolt11: bolt11, amountSats: amountSats)
    }

    /// Refreshes `routingFeeEstimateSats` for the send UI.
    func refreshRoutingFeeEstimate(bolt11: String, amountSats: UInt64?) async {
        do {
            let fee = try await estimateRoutingFees(bolt11: bolt11, amountSats: amountSats)
            routingFeeEstimateSats = fee
            Logger.info("Estimated routing fees: \(fee) sat")
        } catch {
            Logger.error("Failed to calculate routing fees: \(error)", context: "WalletViewModel")
            routingFeeEstimateSats = 0
        }
    }

    struct ProbeOutcome {
        let success: Bool
        let paymentId: PaymentId
        let paymentHash: PaymentHash
        let shortChannelId: String?
        let routeFeeMsat: UInt64?
    }

    struct SettledLightningPayment {
        let paymentHash: PaymentHash
        let feePaidMsat: UInt64

        var feePaidSats: UInt64 {
            feePaidMsat / 1000
        }
    }

    /// Waits for probe results that match one of the returned probe `paymentId`s.
    /// If any matching probe succeeds, this resolves success immediately.
    /// If all matching probes fail, this resolves with the final failed probe event.
    func waitForProbeOutcome(paymentIds: Set<PaymentId>) async throws -> ProbeOutcome {
        guard !paymentIds.isEmpty else {
            throw AppError(message: "No probe handles returned", debugMessage: "Cannot wait for probe outcome without payment IDs")
        }

        if let immediate = consumeProbeOutcomeIfReady(paymentIds: paymentIds) {
            return immediate
        }

        let eventId = "probe-outcome-\(UUID().uuidString)"
        var pendingPaymentIds = paymentIds
        var lastFailure: ProbeOutcome?

        return await withCheckedContinuation { (continuation: CheckedContinuation<ProbeOutcome, Never>) in
            var resumed = false

            addOnEvent(id: eventId) { event in
                guard !resumed else { return }
                switch event {
                case let .probeSuccessful(paymentId, paymentHash: paymentHash, routeFeeMsat: routeFeeMsat):
                    guard pendingPaymentIds.contains(paymentId) else { return }
                    resumed = true
                    self.removeOnEvent(id: eventId)
                    continuation.resume(returning: .init(
                        success: true,
                        paymentId: paymentId,
                        paymentHash: paymentHash,
                        shortChannelId: nil,
                        routeFeeMsat: routeFeeMsat
                    ))
                case let .probeFailed(paymentId, paymentHash: paymentHash, shortChannelId: shortChannelId, routeFeeMsat: routeFeeMsat):
                    guard pendingPaymentIds.remove(paymentId) != nil else { return }
                    lastFailure = .init(
                        success: false,
                        paymentId: paymentId,
                        paymentHash: paymentHash,
                        shortChannelId: shortChannelId.map(String.init),
                        routeFeeMsat: routeFeeMsat
                    )
                    if pendingPaymentIds.isEmpty, let lastFailure {
                        resumed = true
                        self.removeOnEvent(id: eventId)
                        continuation.resume(returning: lastFailure)
                    }
                default:
                    break
                }
            }
        }
    }

    private func cacheProbeOutcome(success: Bool, paymentId: PaymentId, paymentHash: PaymentHash, shortChannelId: String?, routeFeeMsat: UInt64?) {
        probeOutcomes[paymentId] = ProbeOutcome(
            success: success,
            paymentId: paymentId,
            paymentHash: paymentHash,
            shortChannelId: shortChannelId,
            routeFeeMsat: routeFeeMsat
        )
    }

    private func consumeProbeOutcomeIfReady(paymentIds: Set<PaymentId>) -> ProbeOutcome? {
        let matched = paymentIds.compactMap { probeOutcomes[$0] }
        guard !matched.isEmpty, matched.count == paymentIds.count else { return nil }

        for paymentId in paymentIds {
            probeOutcomes.removeValue(forKey: paymentId)
        }

        if let firstSuccess = matched.first(where: \.success) {
            return firstSuccess
        }
        return matched.last
    }

    /// Sends a lightning payment with an optional timeout.
    /// If the payment does not complete within `timeoutSeconds`, throws `PaymentTimeoutError.timedOut`.
    /// The payment continues in the background; caller should navigate to pending screen on timeout.
    /// `onTimeout` is called when the timeout fires (before throwing), so the UI can navigate even if the throw doesn't propagate.
    @discardableResult
    func sendWithTimeout(
        bolt11: String,
        sats: UInt64? = nil,
        timeoutSeconds: TimeInterval = 10,
        paymentDeadline: PaykitPreciseInstant? = nil,
        recheckBeforeSubmission: @escaping () async throws -> Void = {},
        afterListening: (@MainActor (String) -> Void)? = nil,
        onTimeout: (@MainActor (String) -> Void)? = nil
    ) async throws -> SettledLightningPayment {
        let hash = try await lightningService.send(
            bolt11: bolt11, sats: sats,
            recheckBeforeSubmission: recheckBeforeSubmission,
            beforeSubmission: { try PaykitPaymentRequest.checkPaymentDeadline(paymentDeadline) }
        )
        let paymentHash = String(hash)
        afterListening?(paymentHash)
        return try await waitForLightningPayment(
            hash: paymentHash,
            timeoutSeconds: timeoutSeconds,
            onTimeout: onTimeout
        )
    }

    func waitForLightningPayment(
        hash: String,
        timeoutSeconds: TimeInterval = 10,
        onTimeout: (@MainActor (String) -> Void)? = nil
    ) async throws -> SettledLightningPayment {
        try await withThrowingTaskGroup(of: SettledLightningPayment.self) { group in
            group.addTask { try await self.watchSend(hash: hash) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                if let onTimeout {
                    await MainActor.run { onTimeout(hash) }
                }
                throw PaymentTimeoutError.timedOut
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    /// Sends a lightning payment and waits for the result using async/await
    /// A LN payment can throw an error right away, be successful right away,
    /// or take a while to complete/fail because it's retrying different paths.
    /// So we need to handle all these cases here.
    func send(bolt11: String, sats: UInt64? = nil) async throws -> SettledLightningPayment {
        let hash = try await lightningService.send(bolt11: bolt11, sats: sats)
        return try await watchSend(hash: String(hash))
    }

    /// Pays from the channels only, with the routing fee capped at `maxFeeMsat`, and waits for the payment to settle.
    /// Pays `bolt11` from the channels only and waits up to `timeout` for its outcome; `nil` means it is still in flight.
    /// It listens before sending, so an outcome LDK reports before the send returns is not missed, and it matches a
    /// failure by payment id as well as by hash, since LDK can report one without its hash. After a timeout it keeps
    /// listening: a failure that arrives later calls `onLateFailure`, and a success `onLateSuccess`.
    func sendOverChannels(
        bolt11: String,
        sats: UInt64,
        maxFeeMsat: UInt64,
        timeout: Duration = .seconds(120),
        beforeSubmission: @escaping () throws -> Void = {},
        onTimeout: @escaping @MainActor () -> Void = {},
        onLateFailure: @escaping @MainActor () -> Void = {},
        onLateSuccess: @escaping @MainActor (SettledLightningPayment) -> Void = { _ in }
    ) async throws -> SettledLightningPayment? {
        // LDK's default route parameters, with the routing fee capped.
        let params = RouteParametersConfig(
            maxTotalRoutingFeeMsat: maxFeeMsat,
            maxTotalCltvExpiryDelta: 1008,
            maxPathCount: 10,
            maxChannelSaturationPowerOfHalf: 2
        )
        let listenerId = "move-to-spark-\(UUID().uuidString)"
        let (events, sink) = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
        addOnEvent(id: listenerId) { sink.yield($0) }
        moveEventSinks[listenerId] = sink
        let id: String
        do {
            id = try await String(lightningService.send(
                bolt11: bolt11,
                sats: sats,
                params: params,
                channelsOnly: true,
                beforeSubmission: beforeSubmission
            ))
        } catch {
            removeOnEvent(id: listenerId)
            moveEventSinks.removeValue(forKey: listenerId)
            sink.finish()
            throw error
        }
        return try await Self.settle(
            paymentId: id,
            events: events,
            timeout: timeout,
            onTimeout: onTimeout,
            onLateFailure: onLateFailure,
            onLateSuccess: onLateSuccess,
            onEnd: { [weak self] in
                self?.removeOnEvent(id: listenerId)
                self?.moveEventSinks.removeValue(forKey: listenerId)
                sink.finish()
            }
        )
    }

    /// Waits for the payment `paymentId`'s outcome in `events`, or `nil` after `timeout`. `onTimeout` runs in the same
    /// step that gives up waiting, so an outcome that arrives right after already finds the caller's in-flight state
    /// and goes to `onLateFailure` or `onLateSuccess`.
    static func settle(
        paymentId id: String,
        events: AsyncStream<Event>,
        timeout: Duration,
        onTimeout: @escaping @MainActor () -> Void,
        onLateFailure: @escaping @MainActor () -> Void,
        onLateSuccess: @escaping @MainActor (SettledLightningPayment) -> Void,
        onEnd: @escaping @MainActor () -> Void = {}
    ) async throws -> SettledLightningPayment? {
        try await withCheckedThrowingContinuation { continuation in
            var isAnswered = false
            Task { @MainActor in
                defer { onEnd() }
                for await event in events {
                    let outcome: Result<SettledLightningPayment?, Error>
                    switch event {
                    case let .paymentSuccessful(_, paymentHash, _, feePaidMsat) where paymentHash == id:
                        outcome = .success(SettledLightningPayment(paymentHash: paymentHash, feePaidMsat: feePaidMsat ?? 0))
                    case let .paymentFailed(paymentId, paymentHash, reason) where paymentHash == id || paymentId == id:
                        outcome = .failure(AppError(paymentFailureReason: reason))
                    default:
                        continue
                    }
                    if isAnswered {
                        switch outcome {
                        case let .success(settled?): onLateSuccess(settled)
                        case .success: break
                        case .failure: onLateFailure()
                        }
                    } else {
                        isAnswered = true
                        continuation.resume(with: outcome)
                    }
                    return
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                guard !isAnswered else { return }
                isAnswered = true
                onTimeout()
                continuation.resume(returning: nil)
            }
        }
    }

    /// Observes task cancellation so `waitForLightningPayment`'s task group can unwind after its
    /// timeout instead of awaiting a continuation that only an LDK event would resume.
    private func watchSend(hash: String) async throws -> SettledLightningPayment {
        let eventId = hash

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SettledLightningPayment, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                watchSendContinuations[eventId] = continuation
                addOnEvent(id: eventId) { [weak self] event in
                    switch event {
                    case let .paymentSuccessful(_, paymentHash, _, feePaidMsat):
                        if paymentHash == hash {
                            self?.finishWatchSend(id: eventId, result: .success(SettledLightningPayment(
                                paymentHash: paymentHash,
                                feePaidMsat: feePaidMsat ?? 0
                            )))
                        }
                    case .paymentFailed(paymentId: _, let paymentHash, let reason):
                        if paymentHash == hash {
                            self?.finishWatchSend(id: eventId, result: .failure(AppError(paymentFailureReason: reason)))
                        }
                    default:
                        break
                    }
                }

                syncState()
                Task { [weak self] in
                    await self?.finishWatchSendIfRailAlreadySettled(hash: hash, eventId: eventId)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishWatchSend(id: eventId, result: .failure(CancellationError()))
            }
        }
    }

    /// A Spark-to-Spark payment settles inside the send call, so its completion event can fire before `watchSend`
    /// starts listening; the rail's own payment list still has the outcome.
    private func finishWatchSendIfRailAlreadySettled(hash: String, eventId: String) async {
        // A send skipped because the node already paid the invoice gets no new event.
        if let paid = await lightningService.nodePayments()?.first(where: {
            $0.direction == .outbound && $0.status == .succeeded && $0.id.caseInsensitiveCompare(hash) == .orderedSame
        }) {
            finishWatchSend(id: eventId, result: .success(SettledLightningPayment(paymentHash: hash, feePaidMsat: paid.feePaidMsat ?? 0)))
            return
        }
        // A retry over a channel settles from LDK; an earlier Spark attempt's outcome doesn't decide it.
        guard lightningService.attemptRail(paymentHash: hash) != .ldk else { return }
        let payments = await (try? lightningService.channelFreeRailPayments()) ?? []
        let payment = ChannelFreeRailPayment.latestOutboundAttempt(payments, paymentHash: hash)
        switch payment?.status {
        case .succeeded:
            finishWatchSend(id: eventId, result: .success(SettledLightningPayment(paymentHash: hash, feePaidMsat: (payment?.feeSats ?? 0) * 1000)))
        case .failed:
            finishWatchSend(id: eventId, result: .failure(AppError(paymentFailureReason: nil)))
        case .pending, nil:
            break
        }
    }

    private func finishWatchSend(id: String, result: Result<SettledLightningPayment, Error>) {
        guard let continuation = watchSendContinuations.removeValue(forKey: id) else { return }
        removeOnEvent(id: id)
        continuation.resume(with: result)
    }

    func closeChannel(_ channel: ChannelDetails, force: Bool = false, forceCloseReason: String? = nil) async throws {
        try await lightningService.closeChannel(
            userChannelId: channel.userChannelId,
            counterpartyNodeId: channel.counterpartyNodeId,
            force: force,
            forceCloseReason: forceCloseReason
        )
        syncState()
    }

    func disconnectPeer(_ peer: PeerDetails) async throws {
        try await lightningService.disconnectPeer(peer: peer)
        syncState()
    }

    func connectPeer(_ peer: LnPeer) async throws {
        try await lightningService.connectPeer(peer: peer)
        syncState()
    }

    /// Sync all state (node status, channels, peers, balances)
    /// Use this for initial load or after sync operations
    /// Note: Uses cached values from LightningService - call syncStateAsync() for fresh data
    func syncState() {
        syncNodeStatus()
        syncChannelsAndPeers()
        syncBalances()
    }

    /// Async version that refreshes the cache before syncing state
    /// Use this when you need guaranteed fresh data from the LDK node
    func syncStateAsync() async {
        await lightningService.refreshCache()
        syncState()
    }

    /// One-time cleanup: remove network graph data from VSS and local cache.
    private func runLegacyNetworkGraphCleanupIfNeeded() async {
        guard !legacyNetworkGraphCleanupDone else { return }
        Logger.info("Running legacy network graph cleanup", context: "WalletViewModel")
        do {
            try await clearNetworkGraph()
        } catch {
            Logger.debug("Legacy network graph cleanup: \(error)", context: "WalletViewModel")
        }
        legacyNetworkGraphCleanupDone = true
    }

    /// Manual recovery action: stop the node and clear the cached network graph so a fresh full
    /// snapshot is downloaded on the next startup. Non-destructive to funds. Propagates failures
    /// since a reset that leaves the graph in VSS is ineffective. Caller should restart afterwards.
    func resetNetworkGraph() async throws {
        Logger.warn("Resetting network graph (manual)", context: "WalletViewModel")
        // Let any in-progress startup settle so a node assigned mid-setup isn't missed.
        let settled = await waitForNodeToRun(timeoutSeconds: 5.0)
        if !settled, nodeLifecycleState == .starting {
            throw AppError(message: "Node still starting", debugMessage: "resetNetworkGraph aborted: startup in flight")
        }
        if lightningService.hasNode {
            try await stopLightningNode()
        }
        try await clearNetworkGraph()
    }

    func resetPaymentRoutingCaches() async throws {
        Logger.warn("Resetting payment routing caches", context: "WalletViewModel")
        var resetErrors: [Error] = []

        do {
            try await resetNetworkGraph()
        } catch {
            resetErrors.append(error)
        }

        do {
            try await VssBackupClient.shared.deleteLdkScorerCache()
        } catch {
            resetErrors.append(error)
        }

        if let firstError = resetErrors.first {
            throw firstError
        }
    }

    func waitForPaymentRoutingDataRefresh(startedAt: Date, timeoutSeconds: Double = 20.0) async throws {
        let startedAtTimestamp = UInt64(startedAt.timeIntervalSince1970)
        let requiresRgsRefresh = Env.network != .regtest && !rgsConfigService.getCurrentServerUrl().isEmpty
        let requiresScorerRefresh = Env.ldkScorerUrl != nil

        guard requiresRgsRefresh || requiresScorerRefresh else { return }

        let startTime = Date()

        while Date().timeIntervalSince(startTime) <= timeoutSeconds {
            await lightningService.refreshCache()
            if let status = lightningService.status {
                let graphCacheModificationDate = lightningService.networkGraphCacheModificationDate()
                let rgsFresh = !requiresRgsRefresh || (graphCacheModificationDate ?? .distantPast) > startedAt

                let scorerFresh = !requiresScorerRefresh || (status.latestPathfindingScoresSyncTimestamp ?? 0) >= startedAtTimestamp

                if rgsFresh, scorerFresh {
                    Logger.info("Payment routing data refreshed", context: "WalletViewModel")
                    return
                }
            }

            try await Task.sleep(nanoseconds: 500_000_000)
        }

        throw AppError(
            message: "wallet__payment_failed_description",
            debugMessage: "Timed out waiting for RGS and scorer data before retrying payment"
        )
    }

    /// Clears the cached Lightning network graph: the local cache file and the VSS backup copy.
    /// Shared by the legacy one-time startup cleanup, the manual recovery reset, and the LDK debug screen.
    func clearNetworkGraph() async throws {
        try await lightningService.deleteNetworkGraph()
        _ = try await VssBackupClient.shared.deleteKey("network_graph")
        Logger.info("Cleared network graph from VSS", context: "WalletViewModel")
    }

    /// Refreshes cache and syncs all UI state including balance
    /// Use this for any event that may have changed balances or channel state
    func refreshAndSyncState() async {
        await updateBalanceState()
        syncState()
    }

    /// Marks the node stopped when it stopped itself, which ldk-node does after a panic: nothing else notices until a later
    /// state sync. Returns true when it did.
    @discardableResult
    func markNodeStoppedIfItStoppedItself() async -> Bool {
        guard await hasStoppedNodeWhileUp() else { return false }
        // The cached status still reads as running, and the next sync would take it.
        await lightningService.refreshCache()
        // A start or stop can finish during the refresh.
        guard await hasStoppedNodeWhileUp() else { return false }
        nodeLifecycleState = .stopped
        return true
    }

    private func hasStoppedNodeWhileUp() async -> Bool {
        guard await nodeLifecycle.hasStoppedNode() else { return false }
        // Read after the await, which a start or stop can overtake.
        return nodeLifecycleState == .running || nodeLifecycleState == .stopped
    }

    /// Sync node status, ID and lifecycle state
    private func syncNodeStatus() {
        nodeStatus = lightningService.status
        nodeId = lightningService.nodeId

        // Sync lifecycle state based on service status
        if let status = lightningService.status {
            if status.isRunning && nodeLifecycleState != .running {
                nodeLifecycleState = .running
            } else if !status.isRunning && nodeLifecycleState == .running {
                nodeLifecycleState = .stopped
            }
        }
    }

    /// Sync channels and peers only
    private func syncChannelsAndPeers() {
        let hadUsableChannels = channels?.contains(where: \.isUsable) ?? false
        peers = lightningService.peers
        channels = lightningService.channels
        let hasUsableChannels = channels?.contains(where: \.isUsable) ?? false

        if let channels {
            channelCount = channels.count
        }

        if hasUsableChannels, !hadUsableChannels {
            Task { [weak self] in
                await self?.refreshPaykitEndpointsAfterChannelAvailabilityChanged(
                    reason: "channel-usable refresh",
                    forceRefreshLightning: true
                )
            }
        }
    }

    /// Sync balance details only
    private func syncBalances() {
        // Only update balanceDetails if we have valid data (don't overwrite with nil during restart)
        if let newBalances = lightningService.balances {
            balanceDetails = newBalances
            spendableOnchainBalanceSats = Int(newBalances.spendableOnchainBalanceSats)
        }

        Task { @MainActor in
            await updateBalanceState()
        }
    }

    /// Spark's part of Spending: its balance, or while an exit runs only what it holds beyond the exit's leaves.
    nonisolated static func spendingSparkSats(isExiting: Bool, balanceSats: UInt64, outsideExitSats: UInt64?) -> UInt64 {
        isExiting ? (outsideExitSats ?? 0) : balanceSats
    }

    func updateBalanceState() async {
        // Ensure we have fresh data from LDK before computing balance
        await lightningService.refreshCache()

        do {
            try? await transferService.syncTransferStates()
            let state = try await balanceManager.deriveBalanceState(exitInTransfer: SparkExitManager.shared.inTransfer)
            let spark = SparkManager.shared
            balanceInTransferToSavings = Int(state.balanceInTransferToSavings)
            balanceInTransferToSpending = Int(state.balanceInTransferToSpending + spark.pendingDepositSats)
            // During an emergency exit the exit's leaves are on their way to savings and counted there instead; what
            // Spark holds beyond them stays in Spending.
            let outsideExitSats = SparkExitManager.shared.record.flatMap {
                SparkExitMath.outsideExitSats(sparkBalanceSats: spark.balanceSats, record: $0)
            }
            let sparkBalanceSats = Self.spendingSparkSats(
                isExiting: spark.isExiting,
                balanceSats: spark.shownBalanceSats,
                outsideExitSats: outsideExitSats
            )

            // Update display values with adjusted balances
            totalOnchainSats = Int(state.totalOnchainSats)
            totalLightningSats = Int(state.totalLightningSats + sparkBalanceSats)
            totalBalanceSats = Int(state.totalBalanceSats + sparkBalanceSats + spark.pendingDepositSats)
            // A payment goes over one rail, or over Spark once the channels' balance is updated to it.
            maxSendLightningSats = Int(max(
                state.maxSendLightningSats,
                MoveToSparkMath.maxSendSats(channels: lightningService.channels, spark: .live)
            ))

            // Update channel fundable balance (excludes Legacy UTXOs and accounts for funding tx fee)
            let (selectedType, monitoredTypes) = LightningService.addressTypeStateFromUserDefaults()
            if let fundableBalance = try? await lightningService.getChannelFundableBalance(
                selectedType: selectedType,
                monitoredTypes: monitoredTypes
            ) {
                channelFundableBalanceSats = await Int(maxChannelFundableAmount(fundableBalance: fundableBalance))
            }

            // Get force close timelock from active transfers
            let activeTransfers = try? transferService.getActiveTransfers()
            let forceCloseTransfer = activeTransfers?.first {
                $0.type == .forceClose && !$0.isSettled
            } ?? activeTransfers?.first {
                $0.type == .sparkExit && !$0.isSettled
            }
            forceCloseClaimableAtHeight = forceCloseTransfer?.claimableAtHeight
        } catch {
            Logger.error("Failed to update balance state: \(error)", context: "WalletViewModel")
        }
    }

    var totalInboundLightningSats: UInt64? {
        guard let channels else {
            return nil
        }

        var capacity: UInt64 = 0
        for channel in channels {
            capacity += channel.inboundCapacityMsat / 1000
        }
        return capacity
    }

    var totalReadyInboundLightningSats: UInt64? {
        guard let channels else {
            return nil
        }

        var capacity: UInt64 = 0
        for channel in channels where channel.isChannelReady {
            capacity += channel.inboundCapacityMsat / 1000
        }
        return capacity
    }

    /// Returns true if there's at least one channel that is ready
    var hasReadyChannels: Bool {
        return channels?.contains(where: \.isChannelReady) ?? false
    }

    /// Returns true if there's at least one usable channel (ready AND peer connected)
    var hasUsableChannels: Bool {
        return channels?.contains(where: \.isUsable) ?? false
    }

    /// Whether Lightning can be received, through a usable channel or Spark; Paykit publishes a Lightning endpoint only then.
    var canReceiveLightning: Bool {
        hasUsableChannels || SparkManager.shared.isReady
    }

    var canCreateReceiveLightningInvoice: Bool {
        let amountSats = invoiceAmountSats > 0 ? invoiceAmountSats : nil
        return canCreateReceiveLightningInvoice(amountSats: amountSats)
    }

    func canCreateReceiveLightningInvoice(amountSats: UInt64?) -> Bool {
        SparkManager.shared.isReady || ReceiveLiquidityDecision.canCreateLightningInvoice(
            hasReadyChannels: hasReadyChannels,
            inboundCapacitySats: totalReadyInboundLightningSats,
            invoiceAmountSats: amountSats
        )
    }

    @discardableResult
    func refreshReusableOnchainAddress() async throws -> String {
        let addressType = LDKNode.AddressType.fromStorage(UserDefaults.standard.string(forKey: "selectedAddressType"))
        let address = onchainAddress
        let isUnavailable = await PrivatePaykitAddressReservationStore.shared.isUnavailableForReusableReceive(address: address)
        if address.isEmpty || isUnavailable {
            return try await PrivatePaykitAddressReservationStore.shared.nextNonReservedReceiveAddress(addressType: addressType)
        }
        if try await coreService.utility.isAddressUsed(address: address) {
            return try await PrivatePaykitAddressReservationStore.shared.nextNonReservedReceiveAddress(addressType: addressType)
        }
        return address
    }

    struct PublicPaykitEndpoints {
        let onchainSnapshot: PrivatePaykitAddressReservationStore.PublicAddressSnapshot?
        let bolt11: String

        var onchainAddress: String {
            onchainSnapshot?.address ?? ""
        }
    }

    var publicPaykitSession: PubkyProfileManager.SignedInSession? {
        pubkyProfile?.currentSession
    }

    func refreshPublicPaykitEndpoints(
        forceRefreshBolt11: Bool = false,
        includeOnchain: Bool = true,
        includeLightning: Bool = true
    ) async throws -> PublicPaykitEndpoints {
        guard isPaykitUIActive else {
            return PublicPaykitEndpoints(onchainSnapshot: nil, bolt11: "")
        }

        let initialInvoiceRevision = publicPaykitInvoiceRevision
        let session = pubkyProfile?.currentSession
        let wasSharing = sharesPublicPaykitEndpoints
        let publicOnchainSnapshot: PrivatePaykitAddressReservationStore.PublicAddressSnapshot?
        if includeOnchain {
            guard let session else { throw PubkyServiceError.sessionNotActive }
            publicOnchainSnapshot = try await publicPaykitOnchainAddressSnapshot(for: session.publicKey)
            // A reservation committed before cancellation still needs publication or reconciliation.
            if isPaykitUIActive, sharesPublicPaykitEndpoints, pubkyProfile?.currentSession == session {
                PublicPaykitService.setCleanupPending(true)
            }
        } else {
            publicOnchainSnapshot = nil
        }

        for attempt in 0 ..< 2 {
            let invoiceRevision = attempt == 0 ? initialInvoiceRevision : publicPaykitInvoiceRevision
            let canCommitInvoice = { () async throws -> Bool in
                if attempt > 0 {
                    guard await !PrivatePaykitService.shared.isDeletingProfile else { throw PubkyServiceError.sessionNotActive }
                }
                guard !Task.isCancelled, self.isPaykitUIActive,
                      attempt == 0 || self.pubkyProfile?.isDeletingProfile != true,
                      self.pubkyProfile?.currentSession == session && self.sharesPublicPaykitEndpoints == wasSharing
                else { throw PubkyServiceError.sessionNotActive }
                return self.publicPaykitInvoiceRevision == invoiceRevision
            }
            if attempt > 0 {
                guard try await canCommitInvoice() else { continue }
            }
            if includeLightning, canReceiveLightning {
                let hasReusableInvoice = await hasReusablePublicPaykitInvoice()
                guard try await canCommitInvoice() else { continue }
                let shouldRefreshBolt11 = forceRefreshBolt11 || !hasReusableInvoice
                if shouldRefreshBolt11 {
                    do {
                        guard try await refreshPublicPaykitBolt11(canCommitInvoice: canCommitInvoice) else { continue }
                    } catch let error as PublicPaykitError {
                        guard case .routeHintsUnavailable = error else {
                            throw error
                        }
                        Logger.warn(
                            "Public Paykit Lightning invoice has no route hints; publishing on-chain endpoint only",
                            context: "WalletViewModel"
                        )
                    }
                }
            } else if includeLightning {
                guard try await canCommitInvoice() else { continue }
                clearPublicPaykitBolt11()
            }

            return PublicPaykitEndpoints(onchainSnapshot: publicOnchainSnapshot, bolt11: includeLightning ? publicPaykitBolt11 : "")
        }
        throw PublicPaykitError.publicationFailed
    }

    func publicPaykitOnchainAddressSnapshot(for publicKey: String) async throws -> PrivatePaykitAddressReservationStore.PublicAddressSnapshot {
        try await PrivatePaykitAddressReservationStore.shared.currentOrRotatedPublicAddressSnapshot(for: publicKey)
    }

    func needsPublicPaykitAddressRotation(for publicKey: String) async throws -> Bool {
        try await PrivatePaykitAddressReservationStore.shared.needsPublicAddressRotation(for: publicKey)
    }

    func refreshPublicPaykitAddressIfNeeded(isSessionCurrent: (@MainActor () -> Bool)? = nil) async {
        let isSessionCurrent = isSessionCurrent ?? publicPaykitPublicationAdmission()
        let canPublish = {
            !Task.isCancelled && isSessionCurrent() && self.isPaykitUIActive && self.sharesPublicPaykitEndpoints &&
                self.pubkyProfile?.isDeletingProfile != true && PublicPaykitService.isOnchainPaymentOptionEnabled()
        }
        guard canPublish(), let session = pubkyProfile?.automaticPaykitSession,
              await !PrivatePaykitService.shared.isDeletingProfile
        else { return }
        do {
            guard try await needsPublicPaykitAddressRotation(for: session.publicKey),
                  canPublish(), pubkyProfile?.automaticPaykitSession == session,
                  await !PrivatePaykitService.shared.isDeletingProfile
            else { return }
            PublicPaykitService.setCleanupPending(true)
            try await syncReceivePublicPaykitEndpoints(isSessionCurrent: canPublish)
        } catch {
            guard canPublish(), pubkyProfile?.automaticPaykitSession == session else { return }
            PublicPaykitService.setCleanupPending(true)
            Logger.warn("Failed to refresh public Paykit address: \(error)", context: "WalletViewModel")
        }
    }

    func refreshPublicPaykitEndpointsOnForeground(isSessionCurrent: @escaping @MainActor () -> Bool) async {
        guard !Task.isCancelled, isSessionCurrent(), isPaykitUIActive, sharesPublicPaykitEndpoints else { return }
        do {
            try await PublicPaykitService.syncCurrentPublishedEndpoints(wallet: self, isSessionCurrent: {
                !Task.isCancelled && isSessionCurrent() && self.isPaykitUIActive && self.sharesPublicPaykitEndpoints
            })
        } catch is CancellationError {
            return
        } catch PubkyServiceError.sessionNotActive {
            return
        } catch {
            guard !Task.isCancelled, isSessionCurrent(), isPaykitUIActive, sharesPublicPaykitEndpoints else { return }
            PublicPaykitService.setCleanupPending(true)
            Logger.warn("Failed to refresh public Paykit endpoints on foreground: \(error)", context: "WalletViewModel")
        }
    }

    func refreshPaykitEndpointsAfterChannelAvailabilityChanged(reason: String, forceRefreshLightning: Bool = false) async {
        if forceRefreshLightning, !Task.isCancelled, isPaykitUIActive, sharesPublicPaykitEndpoints,
           PublicPaykitService.isLightningPaymentOptionEnabled()
        {
            if pubkyProfile?.authState == .authenticated, pubkyProfile?.currentSession != nil {
                pendingPublicPaykitInvoiceRefresh = nil
                invalidatePublicPaykitInvoice()
                PublicPaykitService.setCleanupPending(true)
            } else if let profile = pubkyProfile, let isCurrent = profile.storedIdentityGuard() {
                pendingPublicPaykitInvoiceRefresh = { [weak self, weak profile] in
                    self?.pubkyProfile === profile && isCurrent()
                }
            }
        }
        let isSessionCurrent = publicPaykitPublicationAdmission()
        await refreshAndSyncState()
        try? await refreshBip21(forceRefreshBolt11: forceRefreshLightning, syncPublicPaykit: false, reportsError: false)

        guard isPaykitUIActive, await !PrivatePaykitService.shared.isDeletingProfile else { return }

        if sharesPublicPaykitEndpoints {
            do {
                try await publishPublicPaykitEndpoints(refreshIfNeeded: canReceiveLightning, isSessionCurrent: isSessionCurrent)
            } catch {
                Logger.warn("Failed to refresh public Paykit endpoints after channel availability changed: \(error)", context: "WalletViewModel")
            }
        }

        await PrivatePaykitService.shared.refreshKnownSavedContactEndpoints(
            wallet: self,
            reason: reason,
            forceRefreshLightning: forceRefreshLightning
        )
    }

    func preparePendingPublicPaykitInvoiceRefresh() {
        guard let isCurrent = pendingPublicPaykitInvoiceRefresh else { return }
        guard isCurrent() else {
            pendingPublicPaykitInvoiceRefresh = nil
            return
        }
        guard !Task.isCancelled, isPaykitUIActive, sharesPublicPaykitEndpoints,
              PublicPaykitService.isLightningPaymentOptionEnabled(), pubkyProfile?.automaticPaykitSession != nil
        else { return }
        pendingPublicPaykitInvoiceRefresh = nil
        invalidatePublicPaykitInvoice()
        PublicPaykitService.setCleanupPending(true)
    }

    private func hasReusablePublicPaykitInvoice() async -> Bool {
        guard !publicPaykitBolt11.isEmpty, publicPaykitBolt11ExpiresAt > Date().timeIntervalSince1970 + Self.publicPaykitInvoiceRefreshBufferSeconds,
              case let .lightning(lightningInvoice) = try? await decode(invoice: publicPaykitBolt11) else { return false }
        return !lightningInvoice.isExpired &&
            lightningInvoice.amountSatoshis == 0 &&
            (lightningInvoice.description ?? "").isEmpty &&
            PublicPaykitService.hasLightningRouteHints(bolt11: publicPaykitBolt11)
    }

    private func refreshPublicPaykitBolt11(canCommitInvoice: () async throws -> Bool) async throws -> Bool {
        let invoice = try await createInvoice(amountSats: nil, note: "", isPaykitEndpoint: true)
        let decodedInvoice = try await decode(invoice: invoice)
        guard try await canCommitInvoice() else { return false }
        guard case let .lightning(lightningInvoice) = decodedInvoice else {
            clearPublicPaykitBolt11()
            throw PublicPaykitError.invalidPayload
        }
        guard PublicPaykitService.hasLightningRouteHints(bolt11: invoice) else {
            clearPublicPaykitBolt11()
            throw PublicPaykitError.routeHintsUnavailable
        }

        PublicPaykitService.setCleanupPending(true)
        publicPaykitBolt11 = invoice
        publicPaykitBolt11PaymentHash = lightningInvoice.paymentHash.hex
        publicPaykitBolt11ExpiresAt = Double(lightningInvoice.timestampSeconds + lightningInvoice.expirySeconds)
        return true
    }

    private func clearPublicPaykitBolt11() {
        publicPaykitBolt11 = ""
        publicPaykitBolt11PaymentHash = ""
        publicPaykitBolt11ExpiresAt = 0
    }

    private func invalidatePublicPaykitInvoice() {
        publicPaykitInvoiceRevision = UUID()
        clearPublicPaykitBolt11()
    }

    @discardableResult
    func rotatePublicPaykitInvoiceIfNeeded(paymentHash: String) -> Bool {
        guard !publicPaykitBolt11PaymentHash.isEmpty,
              publicPaykitBolt11PaymentHash == paymentHash
        else { return false }

        invalidatePublicPaykitInvoice()
        if sharesPublicPaykitEndpoints {
            PublicPaykitService.setCleanupPending(true)
        }
        return true
    }

    func refreshAfterPaymentReceived(
        paymentHash: String, rotatedPublicInvoice: Bool, isSessionCurrent: @escaping @MainActor () -> Bool
    ) async {
        if isPaykitUIActive {
            await PrivatePaykitService.shared.handleReceivedPayment(paymentHash: paymentHash, wallet: self)
        }
        await refreshAndSyncState()
        try? await refreshBip21(reportsError: false)
        guard rotatedPublicInvoice else { return }
        try? await syncReceivePublicPaykitEndpoints(isSessionCurrent: isSessionCurrent)
    }

    func refreshBip21(forceRefreshBolt11: Bool = false, syncPublicPaykit: Bool = true, reportsError: Bool = true) async throws {
        let isSessionCurrent = publicPaykitPublicationAdmission()
        let refreshID = UUID()
        let wasUpdating = isReceiveInvoiceUpdating
        receiveRefreshID = refreshID
        isReceiveInvoiceUpdating = true
        receiveInvoiceError = nil
        let amountSats = invoiceAmountSats > 0 ? invoiceAmountSats : nil
        let note = invoiceNote
        let cachedInvoice = bolt11
        let cachedComponents = URLComponents(string: bip21)
        let invoiceAddress = cachedComponents?.scheme?.lowercased() == "bitcoin" ? cachedComponents?.path : nil
        let committedAddress = invoiceAddress.flatMap { $0.isEmpty ? nil : $0 } ?? onchainAddress
        let cachedQuery = URLComponents(string: bip21)?.queryItems ?? []
        let cachedAmount = cachedQuery.first(where: { $0.name == "amount" })?.value
        let cachedNote = cachedQuery.first(where: { $0.name == "message" })?.value ?? ""
        let hasMatchingInputs = cachedAmount == amountSats.map(Self.formatBitcoinAmount) && cachedNote == note && hasCoherentReceiveInvoice
        defer {
            if receiveRefreshID == refreshID {
                isReceiveInvoiceUpdating = false
            }
        }

        do {
            let oldPaymentId = await paymentId()
            var tagsToMigrate: [String] = []
            if let oldPaymentId, !oldPaymentId.isEmpty {
                if let tags = await receiveInvoiceTags(paymentId: oldPaymentId) {
                    tagsToMigrate = tags
                } else if !committedAddress.isEmpty {
                    tagsToMigrate = await receiveInvoiceTags(paymentId: committedAddress, searchByAddress: true) ?? []
                }
            }

            try Task.checkCancellation()
            guard receiveRefreshID == refreshID else { return }
            let address = try await refreshReusableOnchainAddress()
            try Task.checkCancellation()
            guard receiveRefreshID == refreshID else { return }
            var invoice = ""
            if canCreateReceiveLightningInvoice(amountSats: amountSats) {
                if forceRefreshBolt11 || wasUpdating || !hasMatchingInputs || cachedInvoice.isEmpty {
                    invoice = try await createInvoice(amountSats: amountSats, note: note)
                } else if try await isReceiveInvoiceReusable(cachedInvoice) {
                    invoice = cachedInvoice
                } else {
                    invoice = try await createInvoice(amountSats: amountSats, note: note)
                }
            }

            var components = URLComponents()
            components.scheme = "bitcoin"
            components.path = address
            var query: [URLQueryItem] = []
            if !invoice.isEmpty {
                query.append(URLQueryItem(name: "lightning", value: invoice))
            }
            if let amountSats {
                query.append(URLQueryItem(name: "amount", value: Self.formatBitcoinAmount(sats: amountSats)))
            }
            if !note.isEmpty {
                query.append(URLQueryItem(name: "message", value: note))
            }
            components.queryItems = query.isEmpty ? nil : query

            try Task.checkCancellation()
            guard receiveRefreshID == refreshID, invoice != cachedInvoice || bolt11 == cachedInvoice else { return }
            let hash = await receiveInvoicePaymentHash(invoice: invoice)
            try Task.checkCancellation()
            guard receiveRefreshID == refreshID else { return }
            await persistPreActivityMetadata(paymentId: hash ?? address, paymentHash: hash, address: address, tags: tagsToMigrate)
            try Task.checkCancellation()
            guard receiveRefreshID == refreshID, invoice != cachedInvoice || bolt11 == cachedInvoice else { return }
            onchainAddress = address
            bolt11 = invoice
            bip21 = components.string ?? ""
            receiveCommitID = UUID()
            isReceiveInvoiceUpdating = false

            if syncPublicPaykit, isSessionCurrent() {
                PublicPaykitService.queueEndpointReconciliation()
            }
        } catch {
            guard receiveRefreshID == refreshID else {
                if error is CancellationError {
                    throw error
                }
                return
            }
            if !reportsError, hasMatchingInputs, bolt11 == cachedInvoice, hasCoherentReceiveInvoice,
               invoiceAmountSats == (amountSats ?? 0), invoiceNote == note
            {
                let reusable = await (try? isReceiveInvoiceReusable(cachedInvoice)) == true
                guard receiveRefreshID == refreshID else {
                    if error is CancellationError {
                        throw error
                    }
                    return
                }
                if reusable, bolt11 == cachedInvoice, hasCoherentReceiveInvoice,
                   invoiceAmountSats == (amountSats ?? 0), invoiceNote == note
                {
                    throw error
                }
            }
            receiveInvoiceError = error.localizedDescription
            throw error
        }
    }

    func invalidateReceiveInvoice() {
        receiveRefreshID = UUID()
        isReceiveInvoiceUpdating = false
        receiveInvoiceError = nil
        bolt11 = ""
    }

    func isReceiveInvoiceReusable(_ invoice: String) async throws -> Bool {
        guard case let .lightning(decoded) = try await decode(invoice: invoice) else { return false }
        return !decoded.isExpired
    }

    func syncReceivePublicPaykitEndpoints(isSessionCurrent: @escaping @MainActor () -> Bool) async throws {
        guard await !PrivatePaykitService.shared.isDeletingProfile else { return }
        try await publishPublicPaykitEndpoints(refreshIfNeeded: false, isSessionCurrent: isSessionCurrent)
    }

    func publishPublicPaykitEndpoints(refreshIfNeeded: Bool, isSessionCurrent: @escaping @MainActor () -> Bool) async throws {
        guard isSessionCurrent() else { return }
        if refreshIfNeeded {
            try await PublicPaykitService.syncPublishedEndpoints(wallet: self, publish: true, isSessionCurrent: isSessionCurrent)
        } else {
            try await PublicPaykitService.syncCurrentPublishedEndpoints(wallet: self, isSessionCurrent: isSessionCurrent)
        }
    }

    private func publicPaykitPublicationAdmission() -> @MainActor () -> Bool {
        let session = pubkyProfile?.automaticPaykitSession
        return {
            guard let session else { return false }
            return !Task.isCancelled && self.isPaykitUIActive && self.sharesPublicPaykitEndpoints &&
                self.pubkyProfile?.automaticPaykitSession == session
        }
    }

    func receiveInvoiceTags(paymentId: String, searchByAddress: Bool = false) async -> [String]? {
        await (try? coreService.activity.getPreActivityMetadata(searchKey: paymentId, searchByAddress: searchByAddress))?.tags
    }

    func receiveInvoicePaymentHash(invoice: String) async -> String? {
        guard !invoice.isEmpty, case let .lightning(decoded) = try? await decode(invoice: invoice) else { return nil }
        return decoded.paymentHash.hex
    }

    /// Payment hash from the current bolt11 invoice, if available
    private func paymentHash() async -> String? {
        guard !bolt11.isEmpty, case let .lightning(lightningInvoice) = try? await decode(invoice: bolt11) else { return nil }
        return lightningInvoice.paymentHash.hex
    }

    /// Payment ID for the current invoice/address
    func paymentId() async -> String? {
        if let paymentHash = await paymentHash() {
            return paymentHash
        }
        return onchainAddress.isEmpty ? nil : onchainAddress
    }

    func mutateReceiveTags(_ mutation: ReceiveTagMutation) async throws {
        let invoice = bolt11
        let components = URLComponents(string: bip21)
        let invoiceAddress = components?.scheme?.lowercased() == "bitcoin" ? components?.path : nil
        let address = invoiceAddress.flatMap { $0.isEmpty ? nil : $0 } ?? onchainAddress
        let paymentId = await receiveInvoicePaymentHash(invoice: invoice)
        try await mutateReceiveMetadataTags(paymentId: paymentId, address: address, mutation: mutation)
    }

    func mutateReceiveMetadataTags(paymentId: String?, address: String, mutation: ReceiveTagMutation) async throws {
        try await coreService.activity.mutateReceiveMetadataTags(paymentId: paymentId, address: address, mutation: mutation)
    }

    func persistPreActivityMetadata(tags: [String] = []) async {
        guard let paymentId = await paymentId(), !paymentId.isEmpty else { return }

        let paymentHash = await paymentHash()

        await persistPreActivityMetadata(paymentId: paymentId, paymentHash: paymentHash, address: onchainAddress, tags: tags)
    }

    func persistPreActivityMetadata(paymentId: String, paymentHash: String?, address: String, tags: [String]) async {
        let currentTime = UInt64(Date().timeIntervalSince1970)
        let preActivityMetadata = BitkitCore.PreActivityMetadata(
            walletId: WalletScope.default,
            paymentId: paymentId,
            tags: tags,
            paymentHash: paymentHash,
            txId: nil,
            address: address,
            isReceive: true,
            feeRate: 0,
            isTransfer: false,
            channelId: nil,
            createdAt: currentTime
        )

        try? await coreService.activity.addPreActivityMetadata(preActivityMetadata)
    }

    /// Formats satoshi amount to Bitcoin decimal format for BIP21 URIs
    /// - Parameter sats: Amount in satoshis
    /// - Returns: Formatted Bitcoin amount as string (e.g., "0.00123000")
    nonisolated static func formatBitcoinAmount(sats: UInt64) -> String {
        let btcAmount = Double(sats) / 100_000_000.0
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 8
        formatter.minimumFractionDigits = 0
        formatter.usesGroupingSeparator = false
        formatter.decimalSeparator = "."
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: NSNumber(value: btcAmount)) ?? "0"
    }

    /// An in-sheet scan can open Confirm directly, so amount and coin choices from an earlier recipient must not carry over.
    func prepareFixedAmountOnchainSend(amountSats: UInt64) {
        sendAmountSats = amountSats
        isMaxAmountSend = false
        selectedUtxos = nil
        availableUtxos = []
    }

    /// Amount restores the scanned amount over an edited one; coins and a Max choice made for the edit no longer fit,
    /// and a Confirm opened directly from the scan keeps them unless they are cleared here.
    func restoreScannedSendAmount(_ amountSats: UInt64) {
        if sendAmountSats != amountSats {
            selectedUtxos = nil
            isMaxAmountSend = false
        }
        sendAmountSats = amountSats
    }

    /// Selects a fee speed and returns the token of this choice. A later choice, of the same speed too, and a reset of
    /// the send replace it, so a rate fetched for an earlier choice is neither applied nor allowed to navigate.
    func beginFeeRateChoice(_ speed: TransactionSpeed) -> UUID {
        selectedSpeed = speed
        let choice = UUID()
        feeRateChoice = choice
        return choice
    }

    /// The speed is checked too: a screen that sets another speed without a choice, such as the Lightning default, ends it.
    func isCurrentFeeRateChoice(_ choice: UUID, speed: TransactionSpeed) -> Bool {
        feeRateChoice == choice && selectedSpeed == speed
    }

    func resetSendState(speed: TransactionSpeed) {
        feeRateChoice = nil
        sendAmountSats = nil
        selectedFeeRateSatsPerVByte = nil
        feeRateLoadFailed = false
        selectedUtxos = nil
        availableUtxos = []
        selectedSpeed = speed
        isMaxAmountSend = false
        routingFeeEstimateSats = 0
        Task { await OnchainSendAttemptService.shared.discardHeldCandidate() }
    }

    func refreshAfterChannelClosed(channelId: LDKNode.ChannelId, reason: LDKNode.ClosureReason?) async {
        await refreshAndSyncState()
        await handleChannelClosed(channelId: channelId, reason: reason)
        await refreshPaykitEndpointsAfterChannelAvailabilityChanged(reason: "channel-closed refresh")
    }

    private func handleChannelClosed(channelId: LDKNode.ChannelId, reason: LDKNode.ClosureReason?) async {
        let channelIdString = channelId.description
        let reasonString = reason.map { String(describing: $0) } ?? ""

        Logger.info("Handling channel close: channelId=\(channelIdString) reason=\(reasonString)", context: "WalletViewModel")

        guard let reason else { return }

        let (isCounterpartyClose, isForceClose) = classifyClosureReason(reason)

        if isCounterpartyClose {
            Logger.info("Detected counterparty-initiated channel close (force=\(isForceClose))", context: "WalletViewModel")

            let transferType: TransferType = isForceClose ? .forceClose : .coopClose

            // Find the lightning balance for this channel
            // First try to get from lightningBalances (for already-claimed force closes)
            let allBalances = lightningService.balances?.lightningBalances ?? []
            let channelLightningBalance = allBalances.first { $0.channelIdString == channelIdString }
            var channelBalance = channelLightningBalance?.amountSats ?? 0

            // The sweep holds what the close actually paid us
            if channelBalance == 0 {
                channelBalance = lightningService.balances?.pendingBalancesFromChannelClosures
                    .filter { $0.sweepChannelId == channelIdString }
                    .reduce(0) { $0 + $1.sweepAmountSats } ?? 0
            }

            // Last resort, from the record kept at close: outbound capacity plus our reserve, which overstates a
            // balance below the reserve, but never the channel capacity
            if channelBalance == 0, let closedChannels = try? await coreService.activity.closedChannels(sortDirection: .desc),
               let closedChannel = closedChannels.first(where: { $0.channelId == channelIdString })
            {
                channelBalance = closedChannel.balanceOnCloseSats
            }

            // For force closes, get the timelock height
            let claimableAtHeight: UInt32? = isForceClose ? channelLightningBalance?.claimableAtHeight : nil

            if channelBalance > 0 {
                do {
                    let transferId = try await transferService.createTransfer(
                        type: transferType,
                        amountSats: channelBalance,
                        channelId: channelIdString,
                        claimableAtHeight: claimableAtHeight
                    )
                    Logger.info(
                        "Created transfer for LSP-initiated close: \(transferId) claimableAtHeight=\(claimableAtHeight ?? 0)",
                        context: "WalletViewModel"
                    )
                } catch {
                    Logger.error("Failed to create transfer for LSP close: \(error)", context: "WalletViewModel")
                }
            }

            sheetViewModel.showSheet(.connectionClosed)
        }
    }

    private func classifyClosureReason(_ reason: LDKNode.ClosureReason) -> (isCounterpartyClose: Bool, isForceClose: Bool) {
        let reasonString = String(describing: reason).lowercased()

        if reasonString.contains("commitmenttxconfirmed") {
            return (true, true)
        }
        if reasonString.contains("counterpartyforceclosed") {
            return (true, true)
        }
        if reasonString.contains("counterpartyinitiatedcooperativeclosure") {
            return (true, false)
        }
        if reasonString.contains("counterpartycopclosedunfundedchannel") {
            return (true, false)
        }
        if reasonString.contains("counterparty") {
            return (true, reasonString.contains("force"))
        }

        return (false, false)
    }

    /// Deletes the wallet's Lightning storage and display state. Throws when a node is still held: call `stopForWipe` first.
    func wipe() async throws {
        Logger.warn("Starting wallet wipe", context: "WalletViewModel")
        try await withNodeLifecycleLockForWipe {
            try await nodeLifecycle.wipeStorage(walletIndex: 0)
        }

        try await SparkManager.shared.wipe(walletIndex: 0)

        probeOutcomes.removeAll()
        // A move's late outcome belongs to the wiped wallet, and its node is gone: stop waiting for it
        for sink in moveEventSinks.values {
            sink.finish()
        }
        moveEventSinks.removeAll()

        // Reset AppStorage display values
        totalBalanceSats = 0
        totalOnchainSats = 0
        totalLightningSats = 0
        maxSendLightningSats = 0
        channelCount = 0

        onchainAddress = ""
        invalidateReceiveInvoice()
        bip21 = ""
        clearPublicPaykitBolt11()

        try? await coreService.activity.removeAll()

        try setWalletExistsState()

        Logger.warn("Wallet wipe completed", context: "WalletViewModel")
    }
}

/// Tells when Spark goes from not ready to ready, so work that ran without it (Paykit endpoints) runs once more.
struct SparkReadinessTransition {
    private var wasReady = false

    mutating func becameReady(_ isReady: Bool) -> Bool {
        defer { wasReady = isReady }
        return isReady && !wasReady
    }
}
