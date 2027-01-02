import BitkitCore
import Combine
import LDKNode
import os
import SwiftUI

@MainActor
class WalletViewModel: ObservableObject {
    let usdtWallet: UsdtWalletManager
    @Published var walletExists: Bool? = nil
    private var cancellables = Set<AnyCancellable>()
    @Published var isSyncingWallet = false // Syncing both LN and on chain
    /// Set while `sync()` runs, which clears `isSyncingWallet` itself once every pass it joined finishes.
    var isManualSyncInFlight = false
    @AppStorage("totalBalanceSats") var totalBalanceSats: Int = 0 // Combined onchain and LN
    @AppStorage("totalOnchainSats") var totalOnchainSats: Int = 0 // The total balance of our on-chain wallet
    @AppStorage("totalLightningSats") var totalLightningSats: Int = 0 // Combined LN
    @AppStorage("spendableOnchainBalanceSats") var spendableOnchainBalanceSats: Int = 0 // The spendable balance of our on-chain wallet
    /// Last reported channel limit, seeded from the legacy Spending limit before the first separate snapshot.
    @AppStorage("maxSendChannelSats") private var maxSendChannelSats: Int = -1
    nonisolated static let satsWithoutSparkKey = "satsWithoutSpark"
    /// What `totalLightningSats` and `totalBalanceSats` hold besides Spark, as the node last reported it; nil while unknown.
    /// One stored value, so both are always of the same report.
    private var satsWithoutSpark: (lightning: Int, all: Int, toSpending: Int)? {
        get {
            guard let sats = UserDefaults.standard.array(forKey: Self.satsWithoutSparkKey) as? [Int], sats.count == 3 else { return nil }
            return (sats[0], sats[1], sats[2])
        }
        set {
            UserDefaults.standard.set(newValue.map { [$0.lightning, $0.all, $0.toSpending] }, forKey: Self.satsWithoutSparkKey)
        }
    }

    /// Savings and Spending as last read, also while the totals wait for the node after money moved. Unknown until an update.
    /// `spendable` is what the on-chain wallet could send at that read, as `spendableOnchainBalanceSats` can be of another.
    private var liveSats: (readAt: ContinuousClock.Instant, savings: Int, spendable: Int, spending: Int)?

    /// Money moves between Savings and Spark. What the node last reported besides Spark's may then hold what Spark's
    /// balance holds too, or miss what left it, so it is forgotten and the last totals stay until the node reports again.
    nonisolated static func forgetSatsWithoutSpark() {
        LightningService.shared.noteSparkMove()
        UserDefaults.standard.removeObject(forKey: satsWithoutSparkKey)
    }

    /// Call right before money goes out between Savings and Spark, and `sparkMoveEnds` once that call has ended, however it
    /// ended. What the node reports in between never counts, also where the app stops before the end.
    nonisolated static func sparkMoveBegins() {
        LightningService.shared.sparkMovesUnderWay.withLock { $0 += 1 }
        forgetSatsWithoutSpark()
    }

    nonisolated static func sparkMoveEnds() {
        forgetSatsWithoutSpark()
        let last = LightningService.shared.sparkMovesUnderWay.withLock {
            $0 -= 1
            return $0 == 0
        }
        if last {
            PaykitAutomaticPayments.shared.recheckPostedNotices()
        }
    }

    /// Counts the wipes, so an update that began before one shows nothing after it, also one of an earlier view model.
    private static var balanceWipes = 0
    @AppStorage("maxSendLightningSats") var maxSendLightningSats: Int = 0 // Maximum amount that can be sent via lightning (outbound capacity)
    @AppStorage("channelFundableBalanceSats") var channelFundableBalanceSats: Int = 0 // Balance usable for channel funding (excludes Legacy UTXOs)

    // Receive flow
    @AppStorage("onchainAddress") var onchainAddress = ""
    @AppStorage("bolt11") var bolt11 = ""
    @AppStorage("bip21") var bip21 = ""
    @Published private(set) var isReceiveInvoiceUpdating = false
    @Published private(set) var isOpeningReceiveReadyForEdit = false
    @Published private(set) var receiveInvoiceError: String?
    private let receiveRefreshRevision = OSAllocatedUnfairLock(initialState: UUID())
    private var receiveRefreshID: UUID {
        get { receiveRefreshRevision.withLock { $0 } }
        set { receiveRefreshRevision.withLock { $0 = newValue } }
    }

    private let receiveSessionIsCurrent: OSAllocatedUnfairLock<Bool>
    /// A request another device's reservations replaced, kept until the request that replaces it is saved with its tags.
    private var replacedReceiveRequest: ReplacedReceiveRequest?

    private struct ReplacedReceiveRequest {
        let id = UUID()
        let invoice: String
        let address: String
    }

    @Published private var receiveAddressTypeChange = ReceiveAddressTypeChange.ready(UUID())
    private var pendingReceiveAddress: ReceiveAddressAllocation?

    private enum ReceiveAddressTypeChange {
        case ready(UUID)
        case changing
        case awaitingRequest(UUID)
    }

    private struct ReceiveAddressAllocation {
        let id: UUID
        let addressType: LDKNode.AddressType
        let task: Task<String, Error>
    }

    private var sparkReadiness = SparkReadinessTransition()
    private var receiveCommitID = UUID()

    var hasCoherentReceiveInvoice: Bool {
        guard !bolt11.isEmpty,
              let query = URLComponents(string: bip21)?.queryItems
        else { return false }
        return query.first(where: { $0.name == "lightning" })?.value == bolt11
    }

    @AppStorage("channelCount") var channelCount: Int = 0 // Keeping a cached version of this so we can better anticipate the receive flow UI

    // Send flow
    @Published var sendAmountSats: UInt64?
    @Published var selectedFeeRateSatsPerVByte: UInt32?
    /// True once the send flow gave up loading the fee rate, so the confirmation offers a retry instead of waiting forever.
    @Published private(set) var feeRateLoadFailed = false
    @Published var selectedSpeed: TransactionSpeed = .normal {
        didSet { speedBeforeChoice = nil }
    }

    private var feeRateChoice: UUID?
    /// The speed to go back to while choices wait for their rate; setting a speed any other way ends it.
    private var speedBeforeChoice: TransactionSpeed?
    /// Whether there was no rate when those choices began, so one that another load wrote since is not the earlier speed's.
    private var hadNoRateBeforeChoice = false
    @Published var selectedUtxos: [SpendableUtxo]? {
        didSet { selectionPredatesSync = false }
    }

    /// Whether the automatic coin selection was made from stored coins before this run's on-chain sync, which can miss
    /// a deposit or a spend made while the app was closed; Confirm selects again once the sync lands.
    private(set) var selectionPredatesSync = false
    @Published var availableUtxos: [SpendableUtxo] = []
    @Published var isMaxAmountSend: Bool = false
    /// Cached Lightning routing fee estimate for the active send (confirmation, fee picker instant row).
    @Published var routingFeeEstimateSats: UInt64 = 0

    /// LNURL withdraw flow
    @Published var lnurlWithdrawAmount: UInt64?

    // For bolt11 details and bip21 params
    var invoiceAmountSats: UInt64 = 0
    var invoiceNote: String = ""

    @Published var nodeLifecycleState: NodeLifecycleState = .stopped {
        didSet {
            if nodeLifecycleState != .running {
                hasSyncedOnchainSinceStart = false
            }
        }
    }

    /// Until the node's on-chain wallet syncs after it starts, its Savings balance can predate a deposit.
    @Published var hasSyncedOnchainSinceStart = false {
        didSet { PaykitContactLists.shared.nodeSynced(hasSyncedOnchainSinceStart) }
    }

    @Published var nodeStatus: NodeStatus?

    /// Whether the running node knows the wallet's coins, from a sync of this run or an earlier one: ldk-node keeps the time
    /// of its last on-chain sync across restarts. False for a new or restored wallet until its first sync ends.
    var hasSavingsHistory: Bool {
        Self.hasSavingsHistory(
            isNodeRunning: nodeLifecycleState == .running,
            hasSyncedSinceStart: hasSyncedOnchainSinceStart,
            latestOnchainSyncTimestamp: nodeStatus?.latestOnchainWalletSyncTimestamp
        )
    }

    nonisolated static func hasSavingsHistory(isNodeRunning: Bool, hasSyncedSinceStart: Bool, latestOnchainSyncTimestamp: UInt64?) -> Bool {
        // The flag resets whenever the node stops; a cached status can outlive the node it came from
        hasSyncedSinceStart || (isNodeRunning && latestOnchainSyncTimestamp != nil)
    }

    @Published var nodeId: String?
    @Published var balanceDetails: BalanceDetails?
    @Published var peers: [PeerDetails]?
    @Published var channels: [ChannelDetails]?
    private var eventHandlers: [String: (Event) -> Void] = [:]
    private(set) var watchSendContinuations: [String: CheckedContinuation<SettledLightningPayment, Error>] = [:]
    private var sentPaymentBalanceUpdate: Task<Void, Never>?
    private var updatesSentPaymentBalanceAgain = false
    private var probeOutcomes: [PaymentId: ProbeOutcome] = [:]

    private static let channelUsabilityRefreshDelay: UInt64 = 5_000_000_000

    private let nodeLifecycleWipeTimeout: Duration
    private let lightningService: LightningService
    private let receiveAddressReservations: ReceiveAddressReservationStore
    private let nodeLifecycle: NodeLifecycleService
    private let coreService: CoreService
    private let electrumConfigService: ElectrumConfigService
    private let rgsConfigService: RgsConfigService
    private let balanceManager: BalanceManager
    private let transferService: TransferService
    private let onchainAttemptService: OnchainSendAttemptService
    /// The accepted sends' settle after a start, which a wipe cancels and waits out before it touches storage.
    private(set) var acceptedSendSettle: Task<Void, Never>?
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
    nonisolated static let nodeStartBackgroundTaskName = "node start"

    /// How long a start may take before App Status stops showing what the last start reached.
    var nodeStartSlowAfter: Duration = .seconds(15)
    /// Waits out `nodeStartSlowAfter`; tests pass their own.
    var nodeStartSlowSleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// Set while a start has been in flight for longer than `nodeStartSlowAfter`.
    @Published private(set) var isNodeStartSlow = false
    private var nodeStartSlowTimer: Task<Void, Never>?

    /// Whether an emergency exit moves Spark's balance to savings; tests pass their own.
    var isSparkExiting: () -> Bool = { SparkManager.shared.isExiting }

    /// Has the Paykit feed read at once; tests pass their own.
    var readPaykitFeed: () -> Void = { PaykitWalletService.readFeedNow() }
    /// What a running exit still brings to Savings; tests pass their own.
    var sparkExitInTransfer: () -> (transferId: String, sats: UInt64)? = { SparkExitManager.shared.inTransfer }

    /// The public Paykit endpoints a received payment or a closed channel changes; tests pass their own.
    var publicEndpoints = PaykitPublicEndpoints.shared
    var publishPublicEndpoints: () async -> Void = { await PaykitWalletService.shared.syncPublicEndpoints() }

    /// App Status shows this for Electrum while the node is being built, before the node has tried to connect. A build
    /// that takes long, as a hung one does, no longer counts on the last start's result.
    var hasReachedCurrentElectrumServer: Bool {
        !isNodeStartSlow && electrumConfigService.hasReachedCurrentServer
    }

    private func beginNodeStartSlowTimer() {
        endNodeStartSlowTimer()
        nodeStartSlowTimer = Task { [weak self, nodeStartSlowAfter, nodeStartSlowSleep] in
            do {
                try await nodeStartSlowSleep(nodeStartSlowAfter)
            } catch {
                return
            }
            // A start that ended meanwhile cancelled this timer.
            guard !Task.isCancelled else { return }
            self?.isNodeStartSlow = true
        }
    }

    private func endNodeStartSlowTimer() {
        nodeStartSlowTimer?.cancel()
        nodeStartSlowTimer = nil
        isNodeStartSlow = false
    }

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
        nodeLifecycleWipeTimeout: Duration = WalletViewModel.nodeLifecycleWipeTimeout,
        receiveAddressReservations: ReceiveAddressReservationStore = .shared,
        receiveSessionIsCurrent: OSAllocatedUnfairLock<Bool> = OSAllocatedUnfairLock(initialState: true)
    ) {
        self.nodeLifecycleWipeTimeout = nodeLifecycleWipeTimeout
        self.usdtWallet = usdtWallet ?? UsdtWalletManager()
        self.lightningService = lightningService
        self.receiveAddressReservations = receiveAddressReservations
        self.receiveSessionIsCurrent = receiveSessionIsCurrent
        self.nodeLifecycle = nodeLifecycle ?? lightningService
        self.coreService = coreService
        self.electrumConfigService = electrumConfigService
        self.rgsConfigService = rgsConfigService
        lightningService.savedServerUrls = {
            (electrumConfigService.getCurrentServer().fullUrl, rgsConfigService.getCurrentServerUrl())
        }
        self.transferService = transferService
        self.onchainAttemptService = onchainAttemptService
        self.sheetViewModel = sheetViewModel
        self.feeEstimatesManager = feeEstimatesManager
        self.pubkyProfile = pubkyProfile
        balanceManager = BalanceManager(
            lightningService: lightningService,
            transferService: transferService,
            coreService: coreService
        )
        let onchainObservation: @Sendable (String, Bool) async -> Void = { txid, isConfirmed in
            // Also a transaction that no send waits for can spend the coins of a released one.
            defer { PaykitAttemptLookups.shared.attemptMayHaveChanged() }
            let walletId = OnchainSendAttemptService.walletId(index: lightningService.currentWalletIndex)
            do {
                guard try await onchainAttemptService.observeTransaction(txid: txid, walletId: walletId, isConfirmed: isConfirmed) else { return }
                _ = try await onchainAttemptService.resumeAcceptedOrdinarySend(walletId: walletId, observedTxid: txid)
                _ = try await onchainAttemptService.resumeAcceptedTransfer(walletId: walletId)
                try await onchainAttemptService.resolveAcceptedRequestSend(walletId: walletId)
            } catch {
                Logger.warn("Observed payment local follow-up remains guarded: \(error)", context: "WalletViewModel")
            }
        }
        lightningService.onchainTransactionReceived = { await onchainObservation($0, false) }
        lightningService.onchainTransactionConfirmed = { await onchainObservation($0, true) }
        // The public address may now be used: checked once the activity that says so is stored, so the check sees it.
        lightningService.onchainActivityStored = { await PaykitPublicEndpoints.shared.markStale() }
        // A sync stores receives whose event the app missed, such as one that arrived while it was closed.
        CoreService.shared.activity.setOnchainActivitiesSynced { await PaykitPublicEndpoints.shared.markStale() }
        // Only a running node's channels say where the public invoice goes, whether or not the rail is ready.
        lightningService.nodeStarted = {
            PaykitPublicEndpoints.railBecameReady()
            // The scene can miss a restart, as one from the settings.
            PaykitPaymentResumes.shared.nodeStarted()
        }
        lightningService.channelFreeRailSupported = { await MainActor.run { SparkManager.shared.isSupported } }
        lightningService.sparkPaysWithoutNode = { [weak service = lightningService] bolt11, sats in
            try await service?.sparkAlonePaysOrdinarySend(bolt11: bolt11, amountSats: sats) == true
        }
        lightningService.openQuickPayHashes = { QuickPaySpendStore.shared.openInvoiceHashes }
        // Another device's reservations merged in: the shown request and any refresh still running may hold an address it
        // reserved, so both are dropped and the request is built again.
        let reservations = ObjectIdentifier(receiveAddressReservations)
        ReceiveAddressReservationStore.receiveAddressInvalidatedPublisher
            .filter { $0.store == reservations }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] cleared in
                guard let self, isReceiveWorkAvailable else { return }
                // The store cleared the cached request before sending this, so the request is taken from what it cleared.
                let shownInvoice = bolt11
                let shownAddress = URLComponents(string: cleared.bip21 ?? "")
                    .flatMap { $0.scheme?.lowercased() == "bitcoin" ? $0.path : nil }
                    .flatMap { $0.isEmpty ? nil : $0 } ?? cleared.address ?? ""
                // Whichever refresh commits the replacement takes this request's tags, until they are saved with it. A request
                // still held, whose tags were never saved, stays.
                if replacedReceiveRequest == nil, !shownInvoice.isEmpty || !shownAddress.isEmpty {
                    replacedReceiveRequest = ReplacedReceiveRequest(invoice: shownInvoice, address: shownAddress)
                }
                // Work still running may commit an address the other device reserved, so it stops, and the request goes.
                invalidateReceiveAddressWork()
                invalidateReceiveInvoice()
                onchainAddress = ""
                bip21 = ""
                // As Receive does: a failed invoice still commits a new on-chain address. A refresh started meanwhile builds it.
                let refreshID = receiveRefreshID
                Task { @MainActor in
                    guard self.receiveRefreshID == refreshID, self.isReceiveWorkAvailable else { return }
                    _ = try? await self.refreshReceiveRequest(forceRefreshBolt11: false, reportsError: false, allowsBitcoinFallback: true)
                }
            }
            .store(in: &cancellables)
        // A Spark funding whose outcome was unknown resolves later, from the pending screen or once the chain shows it.
        OnchainSendAttemptService.localResolutionPublisher
            .sink { resolution in
                Task { _ = await SparkFundingRecovery.follow(resolution) }
            }
            .store(in: &cancellables)
        SparkManager.shared.onStateChanged = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // The receive invoice made before Spark connected may lack it, so it is made again once Spark is ready.
                if self.sparkReadiness.becameReady(SparkManager.shared.isReady) {
                    // A ready rail can take the public Lightning invoice with no channel event, so one made off it is
                    // replaced and the endpoints publish now.
                    PaykitPublicEndpoints.railBecameReady()
                    await self.refreshAfterChannelAvailabilityChanged(forceRefreshLightning: true)
                    return
                }
                await self.updateBalanceState()
                try? await self.refreshBip21(reportsError: false)
            }
        }
    }

    /// Settles accepted sends whose follow-up is still owed once a start brought up the node that can read their fees, so
    /// after the launch's wipe checks. A start cancels and waits out the settle before it, the settle runs only while no
    /// wipe is closing the wallet, and a wipe cancels and waits it out.
    private func settleAcceptedSends(walletId: String) {
        let previous = acceptedSendSettle
        let attempts = onchainAttemptService
        previous?.cancel()
        acceptedSendSettle = Task { [weak self] in
            await previous?.value
            let isAdmitted = { self.map { !$0.isStartAdmissionClosedForWipe && !WipeCoordinator.shared.isGateUp } ?? false }
            do {
                guard isAdmitted(), !Task.isCancelled else { return }
                _ = try await attempts.resumeAcceptedTransfer(walletId: walletId)
                guard isAdmitted(), !Task.isCancelled else { return }
                try await attempts.resolveAcceptedRequestSend(walletId: walletId)
            } catch {
                Logger.warn("Accepted send local follow-up remains guarded: \(error)", context: "WalletViewModel")
            }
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
        // A start in flight when the app leaves the foreground gets background time to finish, so it is not suspended
        // mid-build while it holds the lifecycle lock. Past that time the app is suspended as before and the start goes on
        // under the same lock when the app returns.
        let didStart = try await withNodeLifecycleLock {
            try await BackgroundTime.during(Self.nodeStartBackgroundTaskName) { try await startNode(walletIndex: walletIndex) }
        }
        guard didStart else { return }
        // A start that finished late does nothing more once a wipe is under way
        guard !isStartAdmissionClosedForWipe, !WipeCoordinator.shared.isGateUp else { return }
        // The settle at launch ran before the node could read the sends' fees; with the node up it can.
        let walletId = OnchainSendAttemptService.walletId(index: walletIndex)
        settleAcceptedSends(walletId: walletId)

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

        // Fee rates are read from Blocktank's info, often from the copy saved on the device
        Task { _ = try? await coreService.blocktank.info(refresh: true) }

        Task { @MainActor in
            try? await refreshBip21()
        }

        // Always sync on start but don't need to wait for this
        Task { @MainActor in
            try? await sync()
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
        let electrumServerUrl = electrumConfigService.getCurrentServer().fullUrl
        beginNodeStartSlowTimer()
        defer { endNodeStartSlowTimer() }
        do {
            let rgsServerUrl = rgsConfigService.getCurrentServerUrl()

            try await MigrationsService.shared.withPendingChannelMigration { migration in
                let channelMigration = migration.map {
                    ChannelDataMigration(
                        channelManager: [UInt8]($0.channelManager),
                        channelMonitors: $0.channelMonitors.map { [UInt8]($0) }
                    )
                }

                await nodeLifecycle.discardStoppedNode()
                await runRoutingDataCleanupIfNeeded(walletIndex: walletIndex)
                try await nodeLifecycle.setup(
                    walletIndex: walletIndex,
                    electrumServerUrl: electrumServerUrl,
                    rgsServerUrl: rgsServerUrl.isEmpty ? nil : rgsServerUrl,
                    channelMigration: channelMigration
                )
            }
            try await nodeLifecycle.start(onEvent: { event in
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
                    Task {
                        await self.refreshAfterPaymentReceived(paymentHash: paymentHash)
                    }
                case .channelReady:
                    self.invalidateReceiveInvoice()
                    Task {
                        // The invoice is replaced once the channels are read again, so the next one carries their hints.
                        await self.refreshAfterChannelAvailabilityChanged()
                        await PaykitPublicEndpoints.shared.dropInvoice()
                        try? await Task.sleep(nanoseconds: Self.channelUsabilityRefreshDelay)
                        guard !Task.isCancelled else { return }
                        await self.refreshAfterChannelAvailabilityChanged(forceRefreshLightning: true)
                        await PaykitPublicEndpoints.shared.dropInvoice()
                    }

                case let .channelClosed(channelId, _, _, reason):
                    self.invalidateReceiveInvoice()
                    Task {
                        await self.refreshAfterChannelClosed(channelId: channelId, reason: reason)
                    }

                case .paymentSuccessful:
                    PaykitAttemptLookups.shared.attemptMayHaveChanged()
                    self.updateBalanceAfterPaymentSent()

                case .paymentFailed:
                    PaykitAttemptLookups.shared.attemptMayHaveChanged()

                // MARK: Onchain Transaction Events

                case .onchainTransactionReceived:
                    Task {
                        await self.refreshAfterOnchainTransaction(isConfirmed: false)
                    }

                case .onchainTransactionConfirmed:
                    Task {
                        await self.refreshAfterOnchainTransaction(isConfirmed: true)
                    }

                case .onchainTransactionReplaced, .onchainTransactionReorged, .onchainTransactionEvicted:
                    PaykitAttemptLookups.shared.attemptMayHaveChanged()
                    Task {
                        await self.refreshAndSyncState()
                    }

                // MARK: Sync Events

                case let .syncProgress(syncType, progressPercent, syncCurrentBlockHeight, _):
                    self.applySyncProgress(syncType, blockHeight: syncCurrentBlockHeight)
                    Logger.debug("Sync progress: \(syncType) \(progressPercent)%")

                case let .syncCompleted(syncType, syncedBlockHeight):
                    self.applySyncCompleted(syncType, blockHeight: syncedBlockHeight)
                    Logger.info("Sync completed: \(syncType) at height \(syncedBlockHeight)")
                    Task {
                        await self.refreshAndSyncState()
                        // Only once the refresh has published the synced Savings balance
                        if syncType == .onchainWallet, self.nodeLifecycleState == .running {
                            self.hasSyncedOnchainSinceStart = true
                        }
                    }

                // MARK: Balance Events

                case .balanceChanged:
                    Task {
                        await self.refreshAndSyncState()
                    }
                default:
                    break
                }
            })
        } catch {
            // Only a build failure happens before the node connects to Electrum; any other may be Electrum's.
            if !NodeStartFailure.isBuildFailure(error) {
                electrumConfigService.clearReachedServer()
            }
            nodeLifecycleState = .errorStarting(cause: error)
            throw error
        }

        electrumConfigService.markServerReached(electrumServerUrl)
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
        if let settle = acceptedSendSettle {
            settle.cancel()
            guard await withDeadline(nodeLifecycleWipeTimeout, { await settle.value }) != nil else {
                Logger.warn("An accepted send's settle held the wipe too long", context: "WalletViewModel")
                throw WipeWaitTimeoutError(wait: "accepted send settle")
            }
            acceptedSendSettle = nil
        }
        try await withNodeLifecycleLockForWipe {
            if nodeLifecycle.hasNode {
                try await stopNodeLocked(clearEventCallback: true)
            }
            guard !nodeLifecycle.hasNode else {
                throw AppError(serviceError: .nodeStillRunning)
            }
        }
    }

    func closeStartAdmissionForWipe() {
        isStartAdmissionClosedForWipe = true
        invalidateReceiveAddressWork()
    }

    private func stopNodeLocked(clearEventCallback: Bool) async throws {
        nodeLifecycleState = .stopping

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

    func createInvoice(amountSats: UInt64? = nil, note: String, expirySecs: UInt32? = nil) async throws -> String {
        let finalExpirySecs = expirySecs ?? 60 * 60 * 24
        let invoice = try await lightningService.receive(
            amountSats: amountSats,
            description: note,
            expirySecs: finalExpirySecs
        )
        return invoice.lowercased()
    }

    func createInvoiceMsats(amountMsats: UInt64, note: String, expirySecs: UInt32? = nil) async throws -> String {
        let finalExpirySecs = expirySecs ?? 60 * 60 * 24
        let invoice = try await lightningService.receiveMsats(amountMsats: amountMsats, description: note, expirySecs: finalExpirySecs)
        return invoice.lowercased()
    }

    /// Waits while the node starts, until it runs or Spark can make an invoice without it.
    func waitForNodeOrSpark(timeoutSeconds: Double = 10.0) async -> Bool {
        let startTime = Date()
        while nodeLifecycleState == .starting, !canReceiveWithSpark {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled || Date().timeIntervalSince(startTime) > timeoutSeconds {
                break
            }
        }
        return nodeLifecycleState == .running || canReceiveWithSpark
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

    /// The extra wallets' background pass is not the wallet sync `isSyncingWallet` tracks.
    func applySyncProgress(_ syncType: SyncType, blockHeight: UInt32) {
        if syncType != .additionalOnchainWallets {
            isSyncingWallet = true
        }
        if blockHeight > currentBlockHeight {
            currentBlockHeight = blockHeight
        }
    }

    /// The extra wallets' pass reports their lowest tip, which can trail the chain tip.
    func applySyncCompleted(_ syncType: SyncType, blockHeight: UInt32) {
        guard syncType != .additionalOnchainWallets else { return }
        if !isManualSyncInFlight {
            isSyncingWallet = false
        }
        currentBlockHeight = blockHeight
    }

    func sync() async throws {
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
        isManualSyncInFlight = true
        defer { isManualSyncInFlight = false }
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
        followupContext: OnchainSendFollowupContext? = nil,
        reviewedMiningFeeSats: UInt64? = nil,
        reapprovedCandidateTxid: String? = nil,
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
            followupContext: followupContext,
            reviewedMiningFeeSats: reviewedMiningFeeSats,
            reapprovedCandidateTxid: reapprovedCandidateTxid,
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
    /// `isCurrentSend` ties the load to the send that started it: once another send replaces it, the default fetch writes
    /// no rate and a failure leaves the new send's failure flag alone.
    func loadFeeRateWithRetry(
        speed: TransactionSpeed,
        retryDelay: Duration = WalletViewModel.feeRateRetryDelay,
        isCurrentSend: @escaping () -> Bool = { true },
        fetch: ((TransactionSpeed) async throws -> Void)? = nil
    ) async throws {
        feeRateLoadFailed = false
        do {
            try await Self.retry(attempts: Self.feeRateLoadAttempts, delay: retryDelay) {
                if let fetch {
                    try await fetch(speed)
                } else {
                    try await setFeeRate(speed: speed, isCurrentSend: isCurrentSend)
                }
            }
        } catch {
            if !(error is CancellationError), isCurrentSend() {
                feeRateLoadFailed = true
            }
            throw error
        }
    }

    /// Fills a missing rate at the selected speed for the send that asks, which `isCurrentSend` tells apart. It writes the
    /// rate, or marks the failure, only while that send is still there, its rate still missing and that speed still selected,
    /// so a load that ends late replaces nothing chosen since and says nothing about a later send.
    func loadMissingFeeRate(retryDelay: Duration = WalletViewModel.feeRateRetryDelay, isCurrentSend: @escaping () -> Bool) async {
        guard selectedFeeRateSatsPerVByte == nil, isCurrentSend() else { return }
        let speed = selectedSpeed
        do {
            try await loadFeeRateWithRetry(speed: speed, retryDelay: retryDelay, isCurrentSend: {
                isCurrentSend() && self.selectedSpeed == speed && self.selectedFeeRateSatsPerVByte == nil
            })
        } catch is CancellationError {
        } catch {
            Logger.error("Failed to load the fee rate: \(error)")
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

        // Read before suspending: a sync that lands while the coins are picked did not see them
        let predatesSync = !hasSyncedOnchainSinceStart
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
        selectionPredatesSync = predatesSync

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
        let feePaidSats: UInt64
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
    /// A send that threw but may still be paid is waited for the same way, so it never reads as failed too early.
    @discardableResult
    func sendWithTimeout(
        bolt11: String,
        sats: UInt64? = nil,
        timeoutSeconds: TimeInterval = 10,
        onTimeout: (@MainActor (String) -> Void)? = nil
    ) async throws -> SettledLightningPayment {
        let paymentHash: String
        let admitted = SubmissionMark()
        do {
            paymentHash = try await String(lightningService.send(bolt11: bolt11, sats: sats, onAdmitted: { _ in admitted.set() }))
        } catch {
            let isRepeat = PaykitLivePaymentRails.isDuplicatePayment(error)
            guard let unsettledHash = await lightningService.unsettledRailSend(bolt11: bolt11, isRepeat: isRepeat) else { throw error }
            if let sats, mayHaveAnotherAmount(than: sats, paymentHash: unsettledHash, leftBy: error, isAdmitted: admitted.isSet) {
                throw error
            }
            Logger.warn("Waiting for the outcome of '\(unsettledHash)', it may still be paid: \(error)", context: "WalletViewModel")
            return try await waitForLightningPayment(hash: unsettledHash, timeoutSeconds: timeoutSeconds, onTimeout: onTimeout)
        }
        // This send sent nothing, as an earlier one paid the invoice. It only reads as this one where Spark lists that it paid the
        // invoice with the same amount.
        if let sats, !admitted.isSet {
            let payments = await (try? lightningService.channelFreeRailPayments()) ?? []
            let payment = ChannelFreeRailPayment.latestOutboundAttempt(payments, paymentHash: paymentHash)
            guard payment?.status == .succeeded, payment?.amountSats == sats else { throw InvoiceAlreadyPaidError() }
        }
        return try await waitForLightningPayment(hash: paymentHash, timeoutSeconds: timeoutSeconds, onTimeout: onTimeout)
    }

    /// Whether the payment of an amountless invoice that `error` left unsettled may be an earlier one of another amount. Only
    /// Spark's amounts are kept, so one the node may have out is told from this send's own only by its error. One whose amount
    /// isn't known, as after a restore, is this send's own only if this one went out.
    func mayHaveAnotherAmount(than sats: UInt64, paymentHash: String, leftBy error: Error, isAdmitted: Bool) -> Bool {
        if case .PersistenceFailed = ((error as? AppError)?.underlyingError ?? error) as? NodeError {
            return false
        }
        if lightningService.railSendHolds[paymentHash.lowercased()] == nil, lightningService.hasLdkAttempt(paymentHash: paymentHash) {
            return true
        }
        return SparkSendAttempts.latestAmountSats(paymentHash: paymentHash).map { $0 != sats } ?? !isAdmitted
    }

    func waitForLightningPayment(
        hash: String,
        timeoutSeconds: TimeInterval = 10,
        onTimeout: (@MainActor (String) -> Void)? = nil
    ) async throws -> SettledLightningPayment {
        let eventId = Self.newWatchSendId()
        let limit = Task {
            try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            timeOutWatchSend(id: eventId, hash: hash, onTimeout: onTimeout)
        }
        defer { limit.cancel() }
        return try await watchSend(hash: hash, eventId: eventId)
    }

    /// Ends the watch and calls `onTimeout` in one step: a payment that ended before has its result returned instead, and the
    /// event of one that ends later finds the screen `onTimeout` opened.
    func timeOutWatchSend(id: String, hash: String, onTimeout: (@MainActor (String) -> Void)?) {
        guard watchSendContinuations[id] != nil else { return }
        // Reported paid meanwhile, its event can still wait for the node to start.
        if let feeSats = lightningService.reportedPaidFeeSats(paymentHash: hash) {
            finishWatchSend(id: id, result: .success(SettledLightningPayment(paymentHash: hash, feePaidSats: feeSats)))
            return
        }
        onTimeout?(hash)
        finishWatchSend(id: id, result: .failure(PaymentTimeoutError.timedOut))
    }

    /// Sends a lightning payment and waits for the result using async/await
    /// A LN payment can throw an error right away, be successful right away,
    /// or take a while to complete/fail because it's retrying different paths.
    /// So we need to handle all these cases here.
    func send(bolt11: String, sats: UInt64? = nil) async throws -> SettledLightningPayment {
        let hash = try await lightningService.send(bolt11: bolt11, sats: sats)
        return try await watchSend(hash: String(hash), eventId: Self.newWatchSendId())
    }

    /// Of its own for each watch, as a payment can be waited for twice at once.
    private static func newWatchSendId() -> String {
        "watch-send-\(UUID().uuidString)"
    }

    /// Observes task cancellation, so a cancelled caller unwinds instead of awaiting a continuation that only an LDK event
    /// would resume.
    private func watchSend(hash: String, eventId: String) async throws -> SettledLightningPayment {
        try await withTaskCancellationHandler {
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
                                feePaidSats: (feePaidMsat ?? 0) / 1000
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
        // A send skipped because the node already paid the invoice gets no new event. Without a running node its list waits
        // for the start, which a payment Spark made doesn't.
        let asksNode = lightningService.isRunning || lightningService.attemptRail(paymentHash: hash) != .channelFree
        let nodePayments = asksNode ? await lightningService.nodePayments() : nil
        if let sent = nodePayments?.first(where: {
            $0.direction == .outbound && $0.status != .failed && $0.id.caseInsensitiveCompare(hash) == .orderedSame
        }) {
            // While the node is still paying it, its own event ends the watch.
            if sent.status == .succeeded {
                let feeSats = (sent.feePaidMsat ?? 0) / 1000
                finishWatchSend(id: eventId, result: .success(SettledLightningPayment(paymentHash: hash, feePaidSats: feeSats)))
            }
            return
        }
        // A retry over a channel settles from LDK; an earlier Spark attempt's outcome doesn't decide it.
        guard !lightningService.unsavedLdkSends.contains(hash.lowercased()) else { return }
        // A failure the node reported before this watch began gets no new event, so its list tells it.
        let hasNodeFailed = nodePayments?.contains {
            $0.direction == .outbound && $0.status == .failed && $0.id.caseInsensitiveCompare(hash) == .orderedSame
        } == true
        let nodeFailure = AppError(paymentFailureReason: lightningService.nodeFailureReason(paymentHash: hash))
        let attemptRail = lightningService.attemptRail(paymentHash: hash)
        guard attemptRail != .ldk || hasNodeFailed else { return }
        let payments = try? await lightningService.channelFreeRailPayments()
        let payment = ChannelFreeRailPayment.latestOutboundAttempt(payments ?? [], paymentHash: hash)
        // Asked after the list is read: a success reported before this watch began gets no new event, and the list can still
        // show only an earlier attempt, or none.
        if payment?.status != .succeeded, let feeSats = lightningService.reportedPaidFeeSats(paymentHash: hash) {
            finishWatchSend(id: eventId, result: .success(SettledLightningPayment(paymentHash: hash, feePaidSats: feeSats)))
            return
        }
        switch payment?.status {
        case .succeeded:
            finishWatchSend(id: eventId, result: .success(SettledLightningPayment(paymentHash: hash, feePaidSats: payment?.feeSats ?? 0)))
        case .pending:
            break
        case .failed where attemptRail != .ldk:
            // A node that wasn't asked, or can't list its payments, may still be paying the one kept for it. So may one that lists no
            // end of it, where nothing tells which rail the latest send went out on.
            guard nodePayments != nil && attemptRail != nil || hasNodeFailed || !lightningService.hasLdkAttempt(paymentHash: hash) else { return }
            finishWatchSend(id: eventId, result: .failure(AppError(paymentFailureReason: nil)))
        case .failed, nil:
            // Spark can have sent it since, also from another phone, so its list has to be read. After a restart nothing tells
            // which rail the latest send went out on, so a kept one of Spark's has to be listed too.
            guard hasNodeFailed, payments != nil,
                  attemptRail == .ldk || attemptRail == nil && !lightningService.hasRailAttempt(paymentHash: hash)
            else { return }
            finishWatchSend(id: eventId, result: .failure(nodeFailure))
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

    /// The preference that records the routing data cleanup of the wallet at `walletIndex`. A wallet wipe clears it with
    /// the seed, so the wallet restored next gets its own cleanup.
    nonisolated static func routingDataCleanupDoneKey(walletIndex: Int) -> String {
        "routingDataCleanupDone.wallet\(walletIndex)"
    }

    /// The steps the routing data cleanup is made of.
    struct RoutingDataDeletes {
        /// False for a store on ldk-node's first key schema, which the VSS deletes cannot address.
        var vssStoreUsesCurrentKeySchema: () async throws -> Bool = { true }
        var vssNetworkGraph: () async throws -> Void
        var localNetworkGraph: () async throws -> Void
        var vssScorer: () async throws -> Void

        /// The local graph cache goes last, and only once the VSS deletes returned: without the local file the build
        /// reads the graph from VSS, so a local delete beside a VSS one that failed, or that could not address the
        /// store's keys, would make every build download the copy it did not read before. A caller that gave up
        /// cancels this, and each step is preceded by a cancellation check.
        func run() async throws {
            guard try await vssStoreUsesCurrentKeySchema() else {
                Logger.info("Routing data cleanup: the VSS store predates the current key schema, nothing deleted", context: "WalletViewModel")
                return
            }
            try Task.checkCancellation()
            // The two VSS deletes are independent requests, sent together. Either failing fails the cleanup.
            async let graphDeleted: Void = vssNetworkGraph()
            async let scorerDeleted: Void = vssScorer()
            _ = try await (graphDeleted, scorerDeleted)
            try Task.checkCancellation()
            try await localNetworkGraph()
        }
    }

    nonisolated static func routingDataCleanupAttemptsKey(walletIndex: Int) -> String {
        "routingDataCleanupAttempts.wallet\(walletIndex)"
    }

    /// A cleanup that failed or timed out this many times is given up on: a VSS server that stays slow would otherwise
    /// hold back every start by the timeout.
    static let routingDataCleanupMaxAttempts = 3

    /// Replaces the routing data deletes in tests, which have no VSS store.
    var routingDataDeletesForTesting: RoutingDataDeletes?

    /// How long the cleanup may hold back the one start it runs before.
    var routingDataCleanupTimeout: Duration = .seconds(5)

    /// Set by the app scene from its network monitor.
    var isNetworkConnected: @MainActor () -> Bool = { true }

    /// True from a cleanup's start until its work returns, which is after the start stopped waiting when a VSS call is
    /// stuck: such a call blocks a thread of the concurrency pool, so no other is sent after it meanwhile. Shared by
    /// every instance, as the app scene builds a new view model on each session change.
    private(set) static var isRoutingDataCleanupWorkOut = false

    /// True once an attempt of this launch failed or timed out. Later starts of the launch then skip the cleanup, so
    /// that retries during one outage neither wait for the timeout again nor use up the attempts.
    private(set) static var didRoutingDataCleanupFailThisLaunch = false

    /// For a wipe: the wallet restored next in the same launch still gets its cleanup.
    static func forgetRoutingDataCleanupFailureOfThisLaunch() {
        didRoutingDataCleanupFailThisLaunch = false
    }

    /// Deletes the stored network graph (VSS and local cache) and the scorer in VSS, once per wallet, before the build:
    /// a built node keeps both in memory and would store the scorer again. It never fails the start. A cleanup that
    /// did not complete stays due for the next launch, up to `routingDataCleanupMaxAttempts` attempts.
    private func runRoutingDataCleanupIfNeeded(walletIndex: Int) async {
        let doneKey = Self.routingDataCleanupDoneKey(walletIndex: walletIndex)
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return }
        // The VSS client the deletes go through is the one of wallet 0.
        guard walletIndex == 0 else { return }
        if let reason = routingDataCleanupSkipReason() {
            Logger.debug("Routing data cleanup skipped: \(reason)", context: "WalletViewModel")
            return
        }

        let deletes = routingDataDeletesForTesting ?? RoutingDataDeletes(
            vssStoreUsesCurrentKeySchema: { try await VssBackupClient.shared.ldkStoreUsesCurrentKeySchema() },
            vssNetworkGraph: { try await VssBackupClient.shared.deleteLdkNetworkGraph() },
            localNetworkGraph: { [lightningService] in try await lightningService.deleteNetworkGraph(walletIndex: walletIndex) },
            vssScorer: { try await VssBackupClient.shared.deleteLdkScorer() }
        )
        let startedAt = Date()
        Self.isRoutingDataCleanupWorkOut = true
        do {
            try await Self.run(deletes.run, timeout: routingDataCleanupTimeout, name: "Routing data cleanup") {
                Self.isRoutingDataCleanupWorkOut = false
            }
        } catch {
            Self.didRoutingDataCleanupFailThisLaunch = true
            let attemptsKey = Self.routingDataCleanupAttemptsKey(walletIndex: walletIndex)
            let attempts = UserDefaults.standard.integer(forKey: attemptsKey) + 1
            guard attempts < Self.routingDataCleanupMaxAttempts else {
                UserDefaults.standard.set(true, forKey: doneKey)
                UserDefaults.standard.removeObject(forKey: attemptsKey)
                Logger.warn("Routing data cleanup given up after \(attempts) attempts, the stored data stays: \(error)", context: "WalletViewModel")
                return
            }
            UserDefaults.standard.set(attempts, forKey: attemptsKey)
            Logger.warn("Routing data cleanup failed (attempt \(attempts)), the next launch retries it: \(error)", context: "WalletViewModel")
            return
        }
        UserDefaults.standard.set(true, forKey: doneKey)
        UserDefaults.standard.removeObject(forKey: Self.routingDataCleanupAttemptsKey(walletIndex: walletIndex))
        let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
        Logger.info("Routing data cleanup done in \(elapsedMs) ms", context: "WalletViewModel")
    }

    private func routingDataCleanupSkipReason() -> String? {
        if nodeLifecycle.hasNode {
            return "a node is still built"
        }
        if Self.isRoutingDataCleanupWorkOut {
            return "an earlier cleanup has not returned"
        }
        if Self.didRoutingDataCleanupFailThisLaunch {
            return "it already failed since the app was launched"
        }
        if routingDataDeletesForTesting == nil, Env.lnurlAuthServerUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "no VSS auth server is configured"
        }
        if !isNetworkConnected() {
            return "offline"
        }
        return nil
    }

    /// Manual recovery action: stop the node and clear the stored network graph. A node with a channel downloads a
    /// fresh full snapshot after the next startup; one without leaves the graph empty. Non-destructive to funds. Propagates failures
    /// since a reset that leaves the graph in VSS is ineffective. Caller should restart afterwards.
    func resetNetworkGraph() async throws {
        Logger.warn("Resetting network graph (manual)", context: "WalletViewModel")
        // Let any in-progress startup settle so a node assigned mid-setup isn't missed.
        let settled = await waitForNodeToRun(timeoutSeconds: 5.0)
        if !settled, nodeLifecycleState == .starting {
            throw AppError(message: "Node still starting", debugMessage: "resetNetworkGraph aborted: startup in flight")
        }
        if nodeLifecycle.hasNode {
            try await stopLightningNode()
        }
        try await clearNetworkGraph()
    }

    /// Replaces the VSS scorer delete in tests, which have no VSS store.
    var scorerCacheDeleteForTesting: (() async throws -> Void)?

    /// How long the scorer delete may hold the lifecycle lock, which every start and the wipe wait on.
    var scorerCacheDeleteTimeout: Duration = .seconds(20)

    /// True while a start or stop waits for the lifecycle lock.
    var isNodeLifecycleOperationWaiting: Bool {
        !nodeLifecycleWaiters.isEmpty
    }

    /// No node is built, no start is building one, and no restart of the service itself is pending.
    private var isNodeReleased: Bool {
        guard !nodeLifecycle.hasNode, !nodeLifecycle.hasPendingRestart else { return false }
        switch nodeLifecycleState {
        case .stopped, .errorStarting: return true
        case .starting, .initializing, .running, .stopping: return false
        }
    }

    /// Deletes the scorer (`scorer`, and the external scores cache the pinned ldk-node still reads) from VSS, only while
    /// the node is stopped and released: a node that is still built persists its scorer again, over the delete. A key
    /// that is already missing is not an error.
    ///
    /// The lifecycle lock keeps `start()` from building a node until the deletes are done or `scorerCacheDeleteTimeout`
    /// has passed, after which the lock is released and the reset fails. A restart of the service itself (a server
    /// change in Settings, the migration cleanup, the LDK debug screen) does not take this lock: one already pending
    /// skips the reset, but one that begins during the deletes is not held back.
    func deleteScorerCacheWhileNodeIsReleased() async throws {
        // Checked before the lock too, so a reset does not wait out a start in flight only to skip.
        try requireNodeReleasedForScorerReset()
        let delete = scorerCacheDeleteForTesting ?? { try await VssBackupClient.shared.deleteLdkScorerCache() }
        try await withNodeLifecycleLock {
            try requireNodeReleasedForScorerReset()
            try await Self.run(delete, timeout: scorerCacheDeleteTimeout, name: "Scorer cache delete")
        }
    }

    /// Returns when `operation` ends or `timeout` passes, whichever is first. An operation that timed out is cancelled
    /// and not waited for, as a VSS call can outlive its cancellation. `whenOperationReturns` runs once it does, however
    /// late.
    private static func run(
        _ operation: @escaping () async throws -> Void,
        timeout: Duration,
        name: String,
        whenOperationReturns: (@MainActor () -> Void)? = nil
    ) async throws {
        final class Race {
            var continuation: CheckedContinuation<Void, Error>?
            var timer: Task<Void, Never>?

            func settle(_ result: Result<Void, Error>) {
                timer?.cancel()
                continuation?.resume(with: result)
                continuation = nil
            }
        }

        let race = Race()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            race.continuation = continuation
            let work = Task { @MainActor in
                do {
                    try await operation()
                    whenOperationReturns?()
                    race.settle(.success(()))
                } catch {
                    whenOperationReturns?()
                    race.settle(.failure(error))
                }
            }
            race.timer = Task { @MainActor in
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                work.cancel()
                race.settle(.failure(AppError(message: "Operation timed out", debugMessage: "\(name) timed out after \(timeout)")))
            }
        }
    }

    private func requireNodeReleasedForScorerReset() throws {
        guard !isStartAdmissionClosedForWipe, !WipeCoordinator.shared.isGateUp else {
            throw AppError(serviceError: .wipeInProgress)
        }
        guard isNodeReleased else {
            throw AppError(message: "Node still running", debugMessage: "Scorer cache reset skipped: the node is not released")
        }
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
            try await deleteScorerCacheWhileNodeIsReleased()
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

    /// Clears the stored Lightning network graph: the copy ldk-node kept in VSS before it had the local cache, which it
    /// still reads at build when the local file is missing, and then the local cache file. The VSS copy is ldk-node's
    /// own object, so it is deleted through the LDK client; the app client derives other keys and cannot address it.
    /// Used by the manual recovery reset and the LDK debug screen.
    func clearNetworkGraph() async throws {
        try await VssBackupClient.shared.deleteLdkNetworkGraph()
        try await lightningService.deleteNetworkGraph()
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
            // A released node leaves its last status in the cache, which still reads as running.
            if status.isRunning && nodeLifecycleState != .running && nodeLifecycle.hasNode {
                nodeLifecycleState = .running
            } else if !status.isRunning && nodeLifecycleState == .running {
                nodeLifecycleState = .stopped
            }
        }
    }

    /// Sync channels and peers only
    private func syncChannelsAndPeers() {
        // Nil before the first read since launch, which sets the baseline: a kept invoice already has those channels' hints.
        let hadChannels = channels
        let hadUsableChannels = channels?.contains(where: \.isUsable) ?? false
        peers = lightningService.peers
        channels = lightningService.channels
        let hasUsableChannels = channels?.contains(where: \.isUsable) ?? false

        if let channels {
            channelCount = channels.count
        }

        if hasUsableChannels, !hadUsableChannels {
            Task { [weak self] in
                await self?.refreshAfterChannelAvailabilityChanged(forceRefreshLightning: true)
                await PaykitAutomaticPayments.shared.payWaiting()
                // Channels usable again after a reconnect send no `channelReady`; the public invoice takes their hints too.
                guard hadChannels != nil else { return }
                await PaykitPublicEndpoints.shared.dropInvoice()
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
        let wipes = Self.balanceWipes
        let beganExiting = isSparkExiting()
        let liveAtStart = liveSats?.readAt
        if nodeLifecycleState != .running {
            // The cache refresh waits on the LDK queue, which a node start holds: Spark's part of the limit and the totals
            // is published first, so Amount does not cap a Spark payment at a stale Spending limit meanwhile
            let spark = SparkManager.shared
            maxSendLightningSats = Self.maxSendLightningWithoutNode(
                channelSats: &maxSendChannelSats,
                currentSats: maxSendLightningSats,
                sparkSendableSats: spark.sendableSats,
                isExiting: spark.isExiting
            )
            showSparkBalanceWithoutNode()
        }
        // Ensure we have fresh data from LDK before computing balance
        await lightningService.refreshCache()

        do {
            try? await transferService.syncTransferStates()
            let state = try await balanceManager.deriveBalanceState(exitInTransfer: sparkExitInTransfer())
            guard wipes == Self.balanceWipes else { return }
            // Updates run beside each other, so one of an earlier read can get here after one of a later read. One that began after
            // that has the node's last report, also where the node is gone since and only an earlier read is left.
            if let liveSats, liveSats.readAt != liveAtStart, state.balancesReadAt < liveSats.readAt { return }
            let spark = SparkManager.shared
            // A stopped node leaves its last report, and a read can have begun before the money moved.
            let isCurrent = state.sparkMove == lightningService.lastSparkMove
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

            liveSats = (
                state.balancesReadAt, Int(state.totalOnchainSats), Int(state.spendableOnchainSats), Int(state.totalLightningSats + sparkBalanceSats)
            )
            // Update display values with adjusted balances
            if isCurrent {
                // Stored before the totals, so an app that stops in between never adds Spark's balance to an older report.
                // An exit counts part of Spark's balance in savings, also in a report from before it was cancelled, so what
                // isn't Spark's is unknown until an update without one.
                satsWithoutSpark = beganExiting || state.countsSparkExit || isSparkExiting()
                    ? nil
                    : (Int(state.totalLightningSats), Int(state.totalBalanceSats), Int(state.balanceInTransferToSpending))
                // A move noted since the check forgot the last report before this one was stored. Checked again instead of
                // under a lock, so no payment waits for it.
                if state.sparkMove == lightningService.lastSparkMove {
                    balanceInTransferToSavings = Int(state.balanceInTransferToSavings)
                    balanceInTransferToSpending = Int(state.balanceInTransferToSpending + spark.pendingDepositSats)
                    totalOnchainSats = Int(state.totalOnchainSats)
                    totalLightningSats = Int(state.totalLightningSats + sparkBalanceSats)
                    totalBalanceSats = Int(state.totalBalanceSats + sparkBalanceSats + spark.pendingDepositSats)
                } else {
                    satsWithoutSpark = nil
                }
            }
            // A payment goes over one rail, so the larger of the two balances caps it.
            maxSendChannelSats = Int(state.maxSendLightningSats)
            maxSendLightningSats = Int(max(state.maxSendLightningSats, spark.isExiting ? 0 : spark.sendableSats))

            // Update channel fundable balance (excludes Legacy UTXOs and accounts for funding tx fee)
            let (selectedType, monitoredTypes) = LightningService.addressTypeStateFromUserDefaults()
            if let fundableBalance = try? await lightningService.getChannelFundableBalance(
                selectedType: selectedType,
                monitoredTypes: monitoredTypes
            ) {
                let fundableSats = await Int(maxChannelFundableAmount(fundableBalance: fundableBalance))
                guard wipes == Self.balanceWipes else { return }
                channelFundableBalanceSats = fundableSats
            }

            guard wipes == Self.balanceWipes else { return }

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
            // The wipe leaves the channel limit unknown, which this would set to none.
            guard wipes == Self.balanceWipes else { return }
            let spark = SparkManager.shared
            maxSendLightningSats = Self.maxSendLightningWithoutNode(
                channelSats: &maxSendChannelSats,
                currentSats: maxSendLightningSats,
                sparkSendableSats: spark.sendableSats,
                isExiting: spark.isExiting
            )
        }
    }

    /// Shows Spark's balance as it is now while the node isn't running, beside what the node last reported. Always the sum
    /// of the two rather than a change of the shown total, so nothing counts twice wherever an earlier update stopped.
    private func showSparkBalanceWithoutNode() {
        guard !isSparkExiting() else {
            satsWithoutSpark = nil
            return
        }
        // Before Spark listed its payments in this run it can still read 0
        guard let sparkSats = SparkManager.shared.listedBalanceSats, let satsWithoutSpark else { return }
        let pendingSats = Int(SparkManager.shared.pendingDepositSats)
        totalLightningSats = satsWithoutSpark.lightning + Int(sparkSats)
        liveSats?.spending = totalLightningSats
        totalBalanceSats = satsWithoutSpark.all + Int(sparkSats) + pendingSats
        balanceInTransferToSpending = satsWithoutSpark.toSpending + pendingSats
    }

    /// The Savings a payment is compared with, as the shown total can still wait for the node. Savings can show a landed sweep
    /// as in transfer, so what the wallet can send counts where it is more.
    var savingsSats: UInt64 {
        UInt64(clamping: liveSats.map { max($0.savings, $0.spendable) } ?? max(totalOnchainSats, spendableOnchainBalanceSats))
    }

    /// The balance a payment of `amountSats` from Spending is compared with. Where Spark alone pays it while the node isn't
    /// running, that is what Spark holds now, as the shown total can still wait for the node.
    func spendingSats(paying amountSats: UInt64) -> UInt64 {
        if nodeLifecycleState != .running, lightningService.sparkAloneCovers(amountSats: amountSats),
           let sparkSats = SparkManager.shared.listedBalanceSats
        {
            return sparkSats
        }
        return UInt64(clamping: liveSats?.spending ?? totalLightningSats)
    }

    /// The node's balances are unknown until it runs, so its channels count as last reported and Spark as it is now.
    /// Before the channels were ever stored apart, the stored limit stands in for them.
    nonisolated static func maxSendLightningWithoutNode(
        channelSats: inout Int,
        currentSats: Int,
        sparkSendableSats: UInt64,
        isExiting: Bool
    ) -> Int {
        if channelSats < 0 {
            channelSats = currentSats
        }
        return max(channelSats, isExiting ? 0 : Int(sparkSendableSats))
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

    /// Whether Lightning can be received, through a usable channel or Spark.
    var canReceiveLightning: Bool {
        hasUsableChannels || SparkManager.shared.isReady
    }

    /// Whether Spark can make an invoice now, which it does without the node: connected, attached as the rail and not
    /// exiting.
    var canReceiveWithSpark: Bool {
        SparkManager.shared.isReceiving && LightningService.shared.channelFreeRail != nil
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

    private var receiveAddressType: LDKNode.AddressType {
        LDKNode.AddressType.fromStorage(UserDefaults.standard.string(forKey: "selectedAddressType"))
    }

    var receiveAddressTypeRefreshID: UUID? {
        switch receiveAddressTypeChange {
        case let .ready(id), let .awaitingRequest(id):
            id
        case .changing:
            nil
        }
    }

    var isReceiveAddressTypeRefreshPending: Bool {
        if case .ready = receiveAddressTypeChange {
            return false
        }
        return true
    }

    var isReceiveWorkAvailable: Bool {
        receiveSessionIsCurrent.withLock { $0 } && receiveAddressTypeRefreshID != nil &&
            !isStartAdmissionClosedForWipe && !WipeCoordinator.shared.isGateUp
    }

    func setReceiveAddressTypeChanging(_ changing: Bool) {
        if changing {
            receiveAddressTypeChange = .changing
            invalidateReceiveAddressWork()
        } else if case .changing = receiveAddressTypeChange {
            receiveAddressTypeChange = .awaitingRequest(UUID())
        }
    }

    func cancelOpeningReceiveRefreshForEdit() -> Bool {
        guard isOpeningReceiveReadyForEdit, isReceiveWorkAvailable else { return false }
        // Invalidate invoice publication before pushing Edit so its draft can reuse the validated address.
        receiveRefreshID = UUID()
        isOpeningReceiveReadyForEdit = false
        isReceiveInvoiceUpdating = false
        return true
    }

    private func invalidateReceiveAddressWork() {
        receiveRefreshID = UUID()
        pendingReceiveAddress?.task.cancel()
        pendingReceiveAddress = nil
        isOpeningReceiveReadyForEdit = false
        isReceiveInvoiceUpdating = false
        receiveInvoiceError = nil
    }

    @discardableResult
    func refreshReusableOnchainAddress() async throws -> String {
        let addressType = receiveAddressType
        let refreshID = receiveRefreshID
        try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
        var address = onchainAddress
        // The reservation check resolves addresses through the node, so while it starts an unused cached address is
        // kept, as Spark's invoice needs no node; the refresh once the node runs checks it again. A new address comes
        // from the node, so it is waited for, and another refresh may have set one meanwhile.
        if nodeLifecycleState != .running {
            if !address.isEmpty, try await !isReceiveAddressUsed(address) {
                try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
                return address
            }
            _ = await waitForNodeToRun()
            try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
            address = onchainAddress
        }
        let isUnavailable = await receiveAddressReservations.isUnavailableForReusableReceive(address: address)
        guard !address.isEmpty, !isUnavailable, try await !isReceiveAddressUsed(address) else {
            return try await allocateReusableReceiveAddress(addressType: addressType, refreshID: refreshID)
        }
        try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
        return address
    }

    /// Keep an allocation available until the BIP21 refresh commits. A newer refresh can supersede an older refresh
    /// while it waits on its Lightning invoice or metadata, after LDK has already advanced the receive index.
    private func allocateReusableReceiveAddress(addressType: LDKNode.AddressType, refreshID: UUID) async throws -> String {
        try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
        while let pending = pendingReceiveAddress, pending.addressType == addressType {
            let address = try await pending.task.value
            try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
            let isUnavailable = await receiveAddressReservations.isUnavailableForReusableReceive(address: address)
            let isUsed = isUnavailable ? false : try await isReceiveAddressUsed(address)
            try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
            if !isUnavailable, !isUsed {
                return address
            }
            if pendingReceiveAddress?.id == pending.id {
                pendingReceiveAddress = nil
            }
        }

        pendingReceiveAddress?.task.cancel()
        let id = UUID()
        let storedAddressType = UserDefaults.standard.string(forKey: "selectedAddressType")
        let wipe = WipeCoordinator.shared
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        // Checked again in the LDK queue, so a refresh retired while its derivation waits there does not advance the index.
        let canAllocate: @Sendable () -> Bool = { [receiveSessionIsCurrent] in
            !cancelled.withLock { $0 } && receiveSessionIsCurrent.withLock { $0 } && wipe.allowsWalletWork &&
                UserDefaults.standard.string(forKey: "selectedAddressType") == storedAddressType
        }
        let task = Task {
            do {
                return try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    guard isReceiveWorkAvailable else { throw CancellationError() }
                    return try await receiveAddressReservations.nextNonReservedReceiveAddress(
                        addressType: addressType, isCurrent: canAllocate
                    ) { try await self.deriveReceiveAddress(addressType: $0, isCurrent: $1) }
                } onCancel: {
                    cancelled.withLock { $0 = true }
                }
            } catch {
                if pendingReceiveAddress?.id == id {
                    pendingReceiveAddress = nil
                }
                throw error
            }
        }
        pendingReceiveAddress = ReceiveAddressAllocation(id: id, addressType: addressType, task: task)
        let address = try await task.value
        try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
        return address
    }

    /// Derives the next receive address; `isCurrent` is checked in the LDK queue right before the index advances.
    func deriveReceiveAddress(
        addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> LightningService.AddressDerivationInfo {
        try await lightningService.newAddressInfoForType(addressType, isCurrent: isCurrent)
    }

    func isReceiveAddressUsed(_ address: String) async throws -> Bool {
        try await coreService.utility.isAddressUsed(address: address)
    }

    private func isReceiveRefreshCurrent(_ refreshID: UUID, addressType: LDKNode.AddressType) -> Bool {
        receiveRefreshID == refreshID && receiveAddressType == addressType && isReceiveWorkAvailable
    }

    private func checkReceiveAddressAllocation(addressType: LDKNode.AddressType, refreshID: UUID) throws {
        try Task.checkCancellation()
        guard isReceiveRefreshCurrent(refreshID, addressType: addressType) else { throw CancellationError() }
    }

    func refreshAfterChannelAvailabilityChanged(forceRefreshLightning: Bool = false) async {
        await refreshAndSyncState()
        await PaykitContactLists.shared.railsChanged()
        try? await refreshBip21(forceRefreshBolt11: forceRefreshLightning, reportsError: false)
    }

    /// Shows the balance without a sent payment at once: the node reports a changed balance only after its next on-chain sync,
    /// which also brings the channels up to date. The payments sent while an update runs share one more after it.
    private func updateBalanceAfterPaymentSent() {
        updatesSentPaymentBalanceAgain = true
        guard sentPaymentBalanceUpdate == nil else { return }
        sentPaymentBalanceUpdate = Task {
            while updatesSentPaymentBalanceAgain {
                updatesSentPaymentBalanceAgain = false
                await updateBalanceState()
            }
            sentPaymentBalanceUpdate = nil
        }
    }

    func refreshAfterPaymentReceived(paymentHash: String) async {
        // A payment request's proof can have been read before its money was recorded, and the next read of the feed can be long after.
        readPaykitFeed()
        await refreshAndSyncState()
        try? await refreshBip21(reportsError: false)
        // A paid public invoice is dropped once the channels are read again, so the next one goes to the rail their
        // capacity picks.
        if await publicEndpoints.paymentReceived(paymentHash: paymentHash) {
            await publishPublicEndpoints()
        }
    }

    func refreshAfterOnchainTransaction(isConfirmed: Bool) async {
        if isConfirmed {
            // The receipt of a paid request waits for the confirmation, and the next read of the feed can be long after it.
            readPaykitFeed()
        }
        await refreshAndSyncState()
    }

    func refreshBip21(forceRefreshBolt11: Bool = false, reportsError: Bool = true) async throws {
        _ = try await refreshReceiveRequest(forceRefreshBolt11: forceRefreshBolt11, reportsError: reportsError)
    }

    @discardableResult
    func refreshReceiveRequest(
        forceRefreshBolt11: Bool,
        reportsError: Bool = true,
        resetTags: Bool = false,
        allowsLightning: Bool = true,
        allowsBitcoinFallback: Bool = false,
        preparesOpeningRequestForEdit: Bool = false,
        draftTags: [String]? = nil
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard isReceiveWorkAvailable else { return false }
        let addressType = receiveAddressType
        let storedAddressType = UserDefaults.standard.string(forKey: "selectedAddressType")
        let refreshID = UUID()
        let wipe = WipeCoordinator.shared
        let metadataCancelled = OSAllocatedUnfairLock(initialState: false)
        let canPersistMetadata: @Sendable () -> Bool = { [receiveSessionIsCurrent, receiveRefreshRevision] in
            !metadataCancelled.withLock { $0 } && receiveSessionIsCurrent.withLock { $0 } && wipe.allowsWalletWork &&
                receiveRefreshRevision.withLock { $0 == refreshID } &&
                UserDefaults.standard.string(forKey: "selectedAddressType") == storedAddressType
        }
        let wasUpdating = isReceiveInvoiceUpdating
        receiveRefreshID = refreshID
        isOpeningReceiveReadyForEdit = false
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
                isOpeningReceiveReadyForEdit = false
                isReceiveInvoiceUpdating = false
            }
        }

        // A new request opened in Receive starts with no tags, so it takes none from a replaced one.
        if resetTags {
            replacedReceiveRequest = nil
        }
        let replaced = replacedReceiveRequest
        var tagsSaved = false

        do {
            let oldPaymentId = await paymentId()
            var tagsToMigrate = draftTags ?? []
            if resetTags {
                try Task.checkCancellation()
                guard isReceiveRefreshCurrent(refreshID, addressType: addressType) else { return false }
                await withTaskCancellationHandler {
                    await resetReceiveInvoiceTags(paymentId: oldPaymentId, address: committedAddress, isCurrent: canPersistMetadata)
                } onCancel: {
                    metadataCancelled.withLock { $0 = true }
                }
            }
            if draftTags == nil, let oldPaymentId, !oldPaymentId.isEmpty {
                if let tags = await receiveInvoiceTags(paymentId: oldPaymentId) {
                    tagsToMigrate = tags
                } else if !committedAddress.isEmpty {
                    tagsToMigrate = await receiveInvoiceTags(paymentId: committedAddress, searchByAddress: true) ?? []
                }
            }
            if draftTags == nil, tagsToMigrate.isEmpty, let replaced {
                tagsToMigrate = await receiveRequestTags(invoice: replaced.invoice, address: replaced.address) ?? []
            }

            try Task.checkCancellation()
            guard isReceiveRefreshCurrent(refreshID, addressType: addressType) else { return false }
            let address = try await refreshReusableOnchainAddress()
            try Task.checkCancellation()
            guard isReceiveRefreshCurrent(refreshID, addressType: addressType) else { return false }
            isOpeningReceiveReadyForEdit = preparesOpeningRequestForEdit
            var invoice = ""
            var lightningError: Error?
            if allowsLightning, canCreateReceiveLightningInvoice(amountSats: amountSats) {
                do {
                    if forceRefreshBolt11 || wasUpdating || !hasMatchingInputs || cachedInvoice.isEmpty {
                        invoice = try await createInvoice(amountSats: amountSats, note: note)
                    } else if try await isReceiveInvoiceReusable(cachedInvoice) {
                        invoice = cachedInvoice
                    } else {
                        invoice = try await createInvoice(amountSats: amountSats, note: note)
                    }
                } catch {
                    guard allowsBitcoinFallback, !(error is CancellationError) else { throw error }
                    lightningError = error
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
            guard isReceiveRefreshCurrent(refreshID, addressType: addressType),
                  invoice != cachedInvoice || bolt11 == cachedInvoice else { return false }
            let hash = await receiveInvoicePaymentHash(invoice: invoice)
            try Task.checkCancellation()
            guard isReceiveRefreshCurrent(refreshID, addressType: addressType) else { return false }
            do {
                try await withTaskCancellationHandler {
                    try await persistPreActivityMetadata(
                        paymentId: hash ?? address, paymentHash: hash, address: address, tags: tagsToMigrate, isCurrent: canPersistMetadata
                    )
                } onCancel: {
                    metadataCancelled.withLock { $0 = true }
                }
                tagsSaved = true
            } catch {
                // Keep an explicit tag draft available for Retry until those tags are stored.
                if draftTags != nil {
                    throw error
                }
            }
            try Task.checkCancellation()
            guard isReceiveRefreshCurrent(refreshID, addressType: addressType),
                  invoice != cachedInvoice || bolt11 == cachedInvoice else { return false }
            if tagsSaved, let replaced, replacedReceiveRequest?.id == replaced.id {
                replacedReceiveRequest = nil
            }
            onchainAddress = address
            pendingReceiveAddress = nil
            bolt11 = invoice
            bip21 = components.string ?? ""
            if case let .awaitingRequest(id) = receiveAddressTypeChange {
                // This completes the QR task without changing its identity.
                receiveAddressTypeChange = .ready(id)
            }
            receiveCommitID = UUID()
            receiveInvoiceError = lightningError?.localizedDescription
            isReceiveInvoiceUpdating = false
            return true
        } catch {
            guard isReceiveRefreshCurrent(refreshID, addressType: addressType) else {
                if Task.isCancelled {
                    throw error
                }
                return false
            }
            if !reportsError, hasMatchingInputs, bolt11 == cachedInvoice, hasCoherentReceiveInvoice,
               invoiceAmountSats == (amountSats ?? 0), invoiceNote == note
            {
                let reusable = await (try? isReceiveInvoiceReusable(cachedInvoice)) == true
                guard isReceiveRefreshCurrent(refreshID, addressType: addressType) else {
                    if Task.isCancelled {
                        throw error
                    }
                    return false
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
        isOpeningReceiveReadyForEdit = false
        isReceiveInvoiceUpdating = false
        receiveInvoiceError = nil
        bolt11 = ""
    }

    func isReceiveInvoiceReusable(_ invoice: String) async throws -> Bool {
        guard canKeepInvoiceForNodeState(invoice), case let .lightning(decoded) = try await decode(invoice: invoice) else { return false }
        return !decoded.isExpired
    }

    /// While the node is down only the channel-free rail's invoice can be paid, so a cached node invoice is replaced.
    func canKeepInvoiceForNodeState(_ invoice: String) -> Bool {
        nodeLifecycleState == .running || lightningService.isRailInvoice(invoice)
    }

    /// The tags of the request for `invoice` and `address`, looked up as a refresh looks up the shown request's.
    private func receiveRequestTags(invoice: String, address: String) async -> [String]? {
        if let hash = await receiveInvoicePaymentHash(invoice: invoice), let tags = await receiveInvoiceTags(paymentId: hash) {
            return tags
        }
        guard !address.isEmpty else { return nil }
        if let tags = await receiveInvoiceTags(paymentId: address) {
            return tags
        }
        return await receiveInvoiceTags(paymentId: address, searchByAddress: true)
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

    func resetReceiveInvoiceTags(paymentId: String?, address: String, isCurrent: @escaping @Sendable () -> Bool) async {
        try? await coreService.activity.mutateReceiveMetadataTags(
            paymentId: paymentId, address: address, mutation: .reset, isCurrent: isCurrent
        )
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

        try? await persistPreActivityMetadata(paymentId: paymentId, paymentHash: paymentHash, address: onchainAddress, tags: tags)
    }

    func persistPreActivityMetadata(
        paymentId: String, paymentHash: String?, address: String, tags: [String], isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws {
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

        try await coreService.activity.addPreActivityMetadata(preActivityMetadata, isCurrent: isCurrent)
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

    /// A recipient picked in an open sheet replaces the send target without resetting the wallet, so the amount entered for
    /// the earlier recipient, a funding-switch draft, a Max choice and its coins are dropped before the new one opens.
    func clearAmountForNewRecipient() {
        sendAmountSats = nil
        sendAmountDraftGeneration = nil
        isMaxAmountSend = false
        selectedUtxos = nil
        availableUtxos = []
    }

    /// An in-sheet scan can open Confirm directly, so amount and coin choices from an earlier recipient must not carry over.
    func prepareFixedAmountOnchainSend(amountSats: UInt64) {
        sendAmountSats = amountSats
        isMaxAmountSend = false
        selectedUtxos = nil
        availableUtxos = []
    }

    /// The send whose funding switch saved the typed amount, an explicit clear too: within that send, a scanned BIP21
    /// amount no longer replaces it. See `SendAmountView.keepsDraft`.
    var sendAmountDraftGeneration: UUID?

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
        let earlier = speedBeforeChoice ?? selectedSpeed
        if speedBeforeChoice == nil {
            hadNoRateBeforeChoice = selectedFeeRateSatsPerVByte == nil
        }
        selectedSpeed = speed
        // Lightning needs no rate, so it is taken at once
        speedBeforeChoice = speed == .instant ? nil : earlier
        let choice = UUID()
        feeRateChoice = choice
        return choice
    }

    /// The speed is checked too: a screen that sets another speed without a choice, such as the Lightning default, ends it.
    func isCurrentFeeRateChoice(_ choice: UUID, speed: TransactionSpeed) -> Bool {
        feeRateChoice == choice && selectedSpeed == speed
    }

    /// Keeps a choice whose rate has been written, so leaving the fee pages no longer takes it back. A rate alone does not
    /// say so, as another load can write one while the choice still waits.
    func keepFeeRateChoice(_ choice: UUID, speed: TransactionSpeed) {
        guard isCurrentFeeRateChoice(choice, speed: speed) else { return }
        speedBeforeChoice = nil
    }

    /// Puts the earlier speed back after the choice's rate could not be read, unless something was chosen since.
    func dropFeeRateChoice(_ choice: UUID, speed: TransactionSpeed) {
        guard isCurrentFeeRateChoice(choice, speed: speed) else { return }
        dropPendingFeeRateChoice()
    }

    /// Takes back a choice whose rate has not come: the earlier speed returns and a rate that still comes is not written.
    func dropPendingFeeRateChoice() {
        guard let speedBeforeChoice else { return }
        feeRateChoice = nil
        if hadNoRateBeforeChoice, speedBeforeChoice != selectedSpeed {
            selectedFeeRateSatsPerVByte = nil
        }
        selectedSpeed = speedBeforeChoice
    }

    /// Only Spending pays at the instant speed, which Fee and Speed selects for it. A rate still here is that of the speed
    /// picked before Lightning, so the one of `speed` is loaded next.
    func leaveInstantSpeed(for speed: TransactionSpeed) {
        guard selectedSpeed == .instant else { return }
        selectedSpeed = speed
        selectedFeeRateSatsPerVByte = nil
    }

    func resetSendState(speed: TransactionSpeed) {
        feeRateChoice = nil
        sendAmountSats = nil
        sendAmountDraftGeneration = nil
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
        await refreshAfterChannelAvailabilityChanged()
        await withdrawUnpayablePublicInvoice(openChannels: lightningService.runningNodesChannelIds())
    }

    func withdrawUnpayablePublicInvoice(openChannels: Set<UInt64>?) async {
        if await publicEndpoints.channelClosed(openChannels: openChannels) {
            await publishPublicEndpoints()
        }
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

        // Reset AppStorage display values
        Self.balanceWipes += 1
        totalBalanceSats = 0
        totalOnchainSats = 0
        totalLightningSats = 0
        maxSendLightningSats = 0
        maxSendChannelSats = -1
        satsWithoutSpark = nil
        liveSats = nil
        // Unknown until the node runs, since a restored wallet may have channels
        UserDefaults.standard.removeObject(forKey: "channelCount")

        onchainAddress = ""
        invalidateReceiveInvoice()
        bip21 = ""
        replacedReceiveRequest = nil

        try? await coreService.activity.removeAll()

        try setWalletExistsState()

        Logger.warn("Wallet wipe completed", context: "WalletViewModel")
    }
}

/// Tells when Spark goes from not ready to ready, so work that ran without it (the receive invoice) runs once more.
struct SparkReadinessTransition {
    private var wasReady = false

    mutating func becameReady(_ isReady: Bool) -> Bool {
        defer { wasReady = isReady }
        return isReady && !wasReady
    }
}
