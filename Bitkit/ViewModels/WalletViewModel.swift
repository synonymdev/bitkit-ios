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
    @AppStorage("maxSendLightningSats") var maxSendLightningSats: Int = 0 // Maximum amount that can be sent via lightning (outbound capacity)

    // Receive flow

    @AppStorage("onchainAddress") var onchainAddress = ""
    /// The on-chain wallet hands out no address before its scan ended.
    @Published private(set) var missingReceiveAddress: MissingReceiveAddress?
    var isWaitingForReceiveAddress: Bool {
        missingReceiveAddress != nil
    }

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
    /// False while a wipe runs. A test stands in for the shared coordinator, whose wipe would be a real one.
    var allowsWalletWork: @Sendable () -> Bool = { [wipe = WipeCoordinator.shared] in wipe.allowsWalletWork }

    private enum ReceiveAddressTypeChange {
        case ready(UUID)
        case changing
        case awaitingRequest(UUID)
    }

    private struct ReceiveAddressAllocation {
        let id: UUID
        let addressType: AddressType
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
    /// The lowest rate in sat/vB the wallet named for this send, which the custom fee starts from.
    var namedFeeRate: UInt64?
    private var feeRateChoice: UUID?
    @Published var selectedUtxos: [OnchainUtxo]? {
        didSet {
            selectionPredatesSync = false
            isEveryCoinSelected = false
            automaticCoinsRate = nil
            automaticCoinsDropped = []
        }
    }

    /// The fee rate the app picked the coins of a typed amount for. Nil for coins the user picked, and for a send of
    /// everything, which has the same coins at every rate.
    private(set) var automaticCoinsRate: UInt32?

    /// The dropped payments, by their newest transaction, that were known when the app picked the coins.
    private var automaticCoinsDropped: Set<String> = []

    /// A payment was dropped, or is no longer, since the app picked the coins. Coins the user picked stay.
    var hasOutdatedCoins: Bool {
        automaticCoinsRate != nil && automaticCoinsDropped != openPayments.droppedTxids
    }

    /// The coins are all there are, for a send of everything, and not picked by the user.
    private(set) var isEveryCoinSelected = false

    /// The coins a send of everything names, and its quote with it. None unless the user picked them: the on-chain wallet
    /// leaves out a coin that cannot go yet, and refuses the send when it is named.
    var coinsForSendingAll: [OnchainOutpoint]? {
        isEveryCoinSelected ? nil : selectedUtxos?.map(\.outpoint)
    }

    /// The coins that limit what can be sent at another speed: those the user picked, which the send uses then too. The app's
    /// own choice for a typed amount is no limit.
    func coinsLimitingTheSend(_ method: CoinSelectionMethod) -> [OnchainOutpoint]? {
        isMaxAmountSend || method == .manual ? coinsForSendingAll : nil
    }

    /// Whether the automatic coin selection was made from stored coins before this run's on-chain sync, which can miss
    /// a deposit or a spend made while the app was closed; Confirm selects again once the sync lands.
    private(set) var selectionPredatesSync = false
    @Published var availableUtxos: [OnchainUtxo] = []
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

    /// The on-chain wallet synced since it was opened and its balance is published. Until then Savings can predate a
    /// deposit.
    @Published var hasSyncedOnchainSinceStart = false
    @Published var nodeStatus: NodeStatus?

    @Published var balanceDetails: BalanceDetails?
    @Published var channels: [ChannelDetails]?
    private var eventHandlers: [String: (NodeEvent) -> Void] = [:]
    private(set) var watchSendContinuations: [String: CheckedContinuation<SettledLightningPayment, Error>] = [:]

    @AppStorage(PaykitFeatureFlags.uiEnabledKey) private var isPaykitUIEnabled = PaykitFeatureFlags.uiEnabledByDefault
    @AppStorage(PublicPaykitService.publishingEnabledKey) private var sharesPublicPaykitEndpoints = false

    private static let publicPaykitInvoiceRefreshBufferSeconds: TimeInterval = 30 * 60
    private static let paykitChannelUsabilityRefreshDelay: UInt64 = 5_000_000_000

    private var isPaykitUIActive: Bool {
        PaykitFeatureFlags.isUIAvailable && isPaykitUIEnabled
    }

    private let nodeLifecycleWipeTimeout: Duration
    private let lightningService: LightningService
    private let onchainBackend: any OnchainBackend
    private let onchainReader: any OnchainReader
    private let onchainAttemptService: OnchainSendAttemptService
    private let openPayments: OnchainOpenPayments
    private let wipeOnchainWallet: @Sendable (Int) async throws -> Void
    private let onchainReadiness: OnchainReadinessSource
    /// Opens the on-chain wallet, and answers when it is open or failed to.
    private let openOnchainWallet: @MainActor () async -> Void
    /// ldk-node started and may have revealed addresses.
    private let afterNodeStarted: @MainActor () async -> Void
    /// Brings the on-chain wallet up to date, or joins the sync that runs.
    private let syncOnchainWallet: @MainActor () async -> Void
    private let receiveAddressReservations: PrivatePaykitAddressReservationStore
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
    // Saved with the balance, so that money on its way does not disappear between a launch and the node's first answer
    @AppStorage("balanceInTransferToSavings") var balanceInTransferToSavings: Int = 0
    @AppStorage("balanceInTransferToSpending") var balanceInTransferToSpending: Int = 0
    @Published var forceCloseClaimableAtHeight: UInt32?
    @Published var currentBlockHeight: UInt32 = 0
    @Published var isRetryingLightningPayment = false

    /// What Spark holds now, a seam for tests. Nil until Spark was read in this launch.
    var sparkSpending: () -> SparkSpending? = { SparkManager.shared.isReady ? WalletViewModel.currentSparkSpending() : nil }
    /// Whether this build has Spark at all, a seam for tests.
    var hasSpark: () -> Bool = { SparkManager.shared.isSupported }
    /// The deposits this phone sent, known before Spark is read.
    var pendingSparkDepositSats: () -> UInt64 = { SparkManager.shared.pendingDepositSats }
    /// What a running exit leaves in Spending, as its record says it without Spark. Nil when none runs. A seam for tests.
    var sparkSatsOutsideExit: () -> UInt64? = {
        guard SparkManager.shared.isExiting, let record = SparkExitManager.shared.record else { return nil }
        return SparkExitMath.outsideExitSats(sparkBalanceSats: 0, record: record) ?? 0
    }

    /// Numbers the readings of `publishSavings` in the order they began, and the last one that was published.
    private var savingsReadings = 0
    private var publishedSavingsReading = 0
    /// Counts how often `publishSavings` published.
    private var savingsRevision = 0
    private var nodeRefreshTask: Task<Void, Never>?
    private var needsNodeRefresh = false
    /// How long a payment waits for a sync before it is refused for want of Savings.
    var savingsWaitLimit: Duration = .seconds(10)
    /// The send that waits for savings, `AppViewModel.sendStateGeneration`, which the app sets here.
    var sendGeneration: () -> UUID? = { nil }
    /// The wait that reached `savingsWaitLimit` last.
    private var expiredSavingsWait: SavingsWait?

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
        onchainBackend: any OnchainBackend = OnchainWallets.sending,
        onchainReader: (any OnchainReader)? = nil,
        nodeLifecycle: NodeLifecycleService? = nil,
        coreService: CoreService = .shared,
        electrumConfigService: ElectrumConfigService = ElectrumConfigService(),
        rgsConfigService: RgsConfigService = RgsConfigService(),
        transferService: TransferService,
        sheetViewModel: SheetViewModel,
        feeEstimatesManager: FeeEstimatesManager,
        onchainAttemptService: OnchainSendAttemptService = .shared,
        openPayments: OnchainOpenPayments = .shared,
        pubkyProfile: PubkyProfileManager? = nil,
        usdtWallet: UsdtWalletManager? = nil,
        nodeLifecycleWipeTimeout: Duration = WalletViewModel.nodeLifecycleWipeTimeout,
        receiveAddressReservations: PrivatePaykitAddressReservationStore = .shared,
        receiveSessionIsCurrent: OSAllocatedUnfairLock<Bool> = OSAllocatedUnfairLock(initialState: true),
        onchainReadiness: OnchainReadinessSource? = nil,
        openOnchainWallet: @escaping @MainActor () async -> Void = { await OnchainWalletStarter.shared.ensureOpen() },
        afterNodeStarted: @escaping @MainActor () async -> Void = { await OnchainWalletStarter.shared.afterNodeStarted() },
        syncOnchainWallet: @escaping @MainActor () async -> Void = {
            guard await OnchainWalletStarter.shared.ensureOpen() else { return }
            await OnchainWalletStarter.shared.sync()
        },
        wipeOnchainWallet: @escaping @Sendable (Int) async throws -> Void = {
            try await WalletViewModel.wipeOnchainWallet($0, service: .shared, starter: .shared)
        }
    ) {
        self.wipeOnchainWallet = wipeOnchainWallet
        let onchainReadiness = onchainReadiness ?? .shared
        self.onchainReadiness = onchainReadiness
        self.openOnchainWallet = openOnchainWallet
        self.afterNodeStarted = afterNodeStarted
        self.syncOnchainWallet = syncOnchainWallet
        self.nodeLifecycleWipeTimeout = nodeLifecycleWipeTimeout
        self.usdtWallet = usdtWallet ?? UsdtWalletManager()
        self.lightningService = lightningService
        self.onchainBackend = onchainBackend
        self.onchainAttemptService = onchainAttemptService
        self.openPayments = openPayments
        let onchainReader = onchainReader ?? OnchainWallets.reading(node: lightningService)
        self.onchainReader = onchainReader
        self.receiveAddressReservations = receiveAddressReservations
        self.receiveSessionIsCurrent = receiveSessionIsCurrent
        self.nodeLifecycle = nodeLifecycle ?? lightningService
        self.coreService = coreService
        self.electrumConfigService = electrumConfigService
        self.rgsConfigService = rgsConfigService
        lightningService.beforeNodeStarts = { await OnchainWalletService.shared.nodeStarts(walletIndex: $0) }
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
            onchainReader: onchainReader,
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
        onchainReadiness.$current
            .scan((OnchainReadiness(), OnchainReadiness())) { ($0.1, $1) }
            .filter { previous, current in previous.scanOwed && !current.scanOwed && current.isOpen }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.publishAddressesAfterScan() }
            }
            .store(in: &cancellables)
        lightningService.channelFreeRailSupported = { await MainActor.run { SparkManager.shared.isSupported } }
        // Another device's reservations merged in: the shown request and any refresh still running may hold an address it
        // reserved, so both are dropped and the request is built again.
        let reservations = ObjectIdentifier(receiveAddressReservations)
        PrivatePaykitAddressReservationStore.receiveAddressInvalidatedPublisher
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

    /// Runs `save`, which stores the seed the user restores. When it fails there is no restore: a wallet created next must
    /// not start as a restored one.
    func restoreSeed(_ save: () async throws -> Void) async throws {
        let state = nodeLifecycleState
        nodeLifecycleState = .initializing
        isRestoringWallet = true

        // Prevent settings changes from triggering backups before the actual restore runs
        BackupService.shared.setRestoring(true)

        // No backup keeps which invoices Spark paid, so node sends of older invoices wait for Spark's list.
        LightningService.shared.markSparkHistoryUnseeded()

        do {
            try await save()
            try setWalletExistsState()
        } catch {
            isRestoringWallet = false
            nodeLifecycleState = state
            LightningService.shared.clearSparkRestore()
            BackupService.shared.setRestoring(false)
            throw error
        }
    }

    func setWalletExistsState() throws {
        walletExists = try Keychain.exists(key: .bip39Mnemonic(index: 0))
    }

    func addOnEvent(id: String, handler: @escaping (NodeEvent) -> Void) {
        eventHandlers[id] = handler
    }

    func notifyEventHandlers(_ event: NodeEvent) {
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

        do {
            try await lightningService.disconnectIdlePeers()
        } catch {
            Logger.error("Failed to disconnect idle peers: \(error)")
        }

        // Fee rates are read from Blocktank's info, often from the copy saved on the device
        Task { _ = try? await coreService.blocktank.info(refresh: true) }

        Task { @MainActor in
            try? await refreshBip21(syncPublicPaykit: false)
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
        // Before the node hands out addresses. A wallet that does not open keeps no node from starting
        await openOnchainWallet()
        guard !isStartAdmissionClosedForWipe, !WipeCoordinator.shared.isGateUp else {
            Logger.warn("A wallet wipe began while the on-chain wallet opened, the node does not start", context: "WalletViewModel")
            nodeLifecycleState = .stopped
            throw AppError(serviceError: .wipeInProgress)
        }
        let electrumServerUrl = electrumConfigService.getCurrentServer().fullUrl
        beginNodeStartSlowTimer()
        defer { endNodeStartSlowTimer() }
        do {
            let rgsServerUrl = rgsConfigService.getCurrentServerUrl()

            await nodeLifecycle.discardStoppedNode()
            await runRoutingDataCleanupIfNeeded(walletIndex: walletIndex)
            try await nodeLifecycle.setup(
                walletIndex: walletIndex,
                electrumServerUrl: electrumServerUrl,
                rgsServerUrl: rgsServerUrl.isEmpty ? nil : rgsServerUrl
            )
            try await nodeLifecycle.start(onEvent: { event in
                self.notifyEventHandlers(event)

                // Handle specific events for targeted UI updates
                switch event {
                case let .payment(.received(_, paymentHash, _)):
                    self.invalidateReceiveInvoice()
                    let rotatedPublicInvoice = self.isPaykitUIActive && self.rotatePublicPaykitInvoiceIfNeeded(paymentHash: paymentHash)
                    let isSessionCurrent = self.publicPaykitPublicationAdmission()
                    Task {
                        await self.refreshAfterPaymentReceived(
                            paymentHash: paymentHash, rotatedPublicInvoice: rotatedPublicInvoice, isSessionCurrent: isSessionCurrent
                        )
                    }
                case .ldk(.channelReady):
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

                case let .ldk(.channelClosed(channelId, _, _, reason)):
                    self.invalidateReceiveInvoice()
                    Task {
                        await self.refreshAfterChannelClosed(channelId: channelId, reason: reason)
                    }

                // MARK: Sync Events

                case let .ldk(.syncProgress(syncType, progressPercent, syncCurrentBlockHeight, _)):
                    self.applySyncProgress(syncType, blockHeight: syncCurrentBlockHeight)
                    Logger.debug("Sync progress: \(syncType) \(progressPercent)%")

                case let .ldk(.syncCompleted(syncType, syncedBlockHeight)):
                    self.applySyncCompleted(syncType, blockHeight: syncedBlockHeight)
                    Logger.info("Sync completed: \(syncType) at height \(syncedBlockHeight)")
                    let isSessionCurrent = self.publicPaykitPublicationAdmission()
                    Task {
                        await self.refreshAndSyncState()
                        await self.refreshPublicPaykitAddressIfNeeded(isSessionCurrent: isSessionCurrent)
                    }

                // MARK: Balance Events

                case .ldk(.balanceChanged):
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
        Task { await afterNodeStarted() }

        syncState()
        return true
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
        cancelPaykitPostSync()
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

    private var paykitPostSyncTask: Task<Void, Never>?
    private var pendingPaykitPostSyncSession: (@MainActor () -> Bool)?
    /// Replaces the Paykit follow-up of a sync in tests, so a pass can be held open without a homeserver.
    var paykitPostSyncOperationForTesting: (@MainActor (@escaping @MainActor () -> Bool) async -> Void)?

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

    var isSavingsOpen: Bool {
        onchainReadiness.current.isOpen
    }

    /// What is known of the wallet is forgotten only once its store is gone: a wipe that gives up before leaves it, and
    /// the next start opens the wallet again either way.
    static func wipeOnchainWallet(_ walletIndex: Int, service: OnchainWalletService, starter: OnchainWalletStarter) async throws {
        do {
            try await service.wipe(walletIndex: walletIndex, within: AppReset.waitTimeout)
        } catch is OnchainTurnGate.TimedOut {
            throw WipeWaitTimeoutError(wait: "on-chain wallet")
        }
        starter.reset()
    }

    /// Opens the on-chain wallet when it is closed, and answers whether it is open.
    func waitForSavings() async -> Bool {
        await openOnchainWallet()
        return isSavingsOpen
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
        let isSessionCurrent = publicPaykitPublicationAdmission()
        syncState()

        if isSyncingWallet {
            Logger.warn("Sync already in progress, waiting for existing sync.")
            while isSyncingWallet {
                try await Task.sleep(nanoseconds: 500_000_000)
            }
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
        onPreDispatchFailure: (Error) async throws -> Void = { _ in throw OnchainSendAttemptError.preDispatchCleanupFailed },
        approvePrepared: (PreparedOnchainSend) async throws -> Void = { _ in }
    ) async throws -> OnchainSendOutcome {
        guard let selectedFeeRateSatsPerVByte else {
            throw AppError(message: "Fee rate not set", debugMessage: "Please set a fee rate before selecting UTXOs.")
        }

        if let selectedUtxos {
            Logger.info("Using \(selectedUtxos.count) selected UTXOs for the send")
        } else {
            Logger.warn("No UTXO selected, using default selection algorithm.")
        }

        let result = try await OnchainSendAttemptService.shared.send(
            using: onchainBackend,
            address: address,
            amountSats: sats,
            satsPerVbyte: selectedFeeRateSatsPerVByte,
            utxosToSpend: isMaxAmount ? coinsForSendingAll : selectedUtxos?.map(\.outpoint),
            isMaxAmount: isMaxAmount,
            requestId: requestId,
            paymentIdentity: paymentIdentity,
            followupContext: followupContext,
            reviewedMiningFeeSats: reviewedMiningFeeSats,
            reapprovedCandidateTxid: reapprovedCandidateTxid,
            paymentDeadline: paymentDeadline,
            beforeBroadcastAttempt: beforeBroadcastAttempt,
            onPreDispatchFailure: onPreDispatchFailure,
            approvePrepared: approvePrepared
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
        let utxos = try await onchainBackend.spendableOutputs()
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        availableUtxos = utxos
    }

    /// Whether a coin of the send cannot be spent any more. False when that cannot be read.
    func hasLostCoin() async -> Bool {
        do {
            let spendable = try await Set(onchainBackend.spendableOutputs().map(\.outpoint.lowercased))
            return !spendable.isSuperset(of: (selectedUtxos ?? []).map(\.outpoint.lowercased))
        } catch {
            Logger.warn("Failed to read the coins again: \(OnchainWalletService.redacted(error))", context: "WalletViewModel")
            return false
        }
    }

    /// Takes the coins the user picked. A send of everything delivers what those bring, which a coin left out makes less.
    func pickCoins(_ coins: [OnchainUtxo], address: String?, isCurrentSend: () -> Bool = { true }) async throws {
        var maximum: UInt64?
        if isMaxAmountSend, let address, let selectedFeeRateSatsPerVByte {
            maximum = try await quoteSendAll(
                address: address, satsPerVByte: selectedFeeRateSatsPerVByte, coins: coins.map(\.outpoint)
            ).recipientAmountSats
        }
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        selectedUtxos = coins
        if let maximum, maximum > 0 {
            sendAmountSats = maximum
        }
    }

    /// Sets the UTXO selection for the send flow using the specified coin selection algorithm.based on chosen fee and target amount
    /// - Parameter payment: Whom the send pays, which decides about the coins of dropped payments.
    func setUtxoSelection(
        coinSelectionAlgorythm: OnchainCoinSelection,
        payment: OnchainNewPayment = OnchainNewPayment(),
        isCurrentSend: () -> Bool = { true },
        listSpendable: (() async throws -> [OnchainUtxo])? = nil,
        selectForAmount: ((UInt64, UInt32, OnchainCoinSelection) async throws -> [OnchainUtxo])? = nil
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
        let dropped = openPayments.droppedTxids
        let sendsAll = isMaxAmountSend
        let utxos: [OnchainUtxo] = if sendsAll {
            // A drain amount already accounts for its exact fee. The fixed-payment selector
            // adds conservative recipient overhead and can reject an otherwise valid drain.
            try await (listSpendable ?? { try await self.onchainBackend.spendableOutputs() })()
        } else if let selectForAmount {
            try await selectForAmount(sendAmountSats, selectedFeeRateSatsPerVByte, coinSelectionAlgorythm)
        } else {
            try await automaticCoins(
                for: payment, amountSats: sendAmountSats, satsPerVByte: selectedFeeRateSatsPerVByte, algorithm: coinSelectionAlgorythm
            )
        }
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        selectedUtxos = utxos
        selectionPredatesSync = predatesSync
        isEveryCoinSelected = sendsAll
        automaticCoinsRate = sendsAll ? nil : selectedFeeRateSatsPerVByte
        automaticCoinsDropped = dropped

        Logger.info("Selected UTXOs: \(selectedUtxos?.count ?? 0)")
    }

    /// The one place that picks coins for an amount, for the review and for the prices of other rates.
    private func automaticCoins(
        for payment: OnchainNewPayment, amountSats: UInt64, satsPerVByte: UInt32, algorithm: OnchainCoinSelection
    ) async throws -> [OnchainUtxo] {
        try await OnchainCoinPicker(wallet: onchainBackend, openPayments: openPayments).pick(for: payment) { coins in
            try await onchainBackend.totalFee(
                address: payment.address ?? "", amountSats: amountSats, satsPerVByte: UInt64(satsPerVByte), utxos: coins
            )
        } select: { coins in
            try await onchainBackend.selectUtxos(
                targetSats: amountSats, satsPerVByte: UInt64(satsPerVByte), algorithm: algorithm, from: coins
            )
        }
    }

    /// Another fee rate can need other coins, so those the app picked are picked again for it, and when a payment was
    /// dropped meanwhile. The user's stay.
    /// The selector reserves a little more than some payments need. When it finds no coins, the ones picked before stay,
    /// and the price tells whether they can pay.
    func pickAutomaticCoinsForNewRate(
        algorithm: OnchainCoinSelection, payment: OnchainNewPayment = OnchainNewPayment(), isCurrentSend: () -> Bool = { true }
    ) async throws {
        guard let automaticCoinsRate, let selectedFeeRateSatsPerVByte,
              automaticCoinsRate != selectedFeeRateSatsPerVByte || hasOutdatedCoins
        else { return }
        do {
            try await setUtxoSelection(coinSelectionAlgorythm: algorithm, payment: payment, isCurrentSend: isCurrentSend)
        } catch {
            guard !Task.isCancelled, isCurrentSend(), !(error is CancellationError) else { throw CancellationError() }
            Logger.warn(
                "No new coins for \(selectedFeeRateSatsPerVByte) sat/vB, keeping those picked before: \(OnchainWalletService.redacted(error))"
            )
            Logger.debug("No new coins: \(error)")
        }
    }

    /// The coins the send would use at `satsPerVByte`, to price a rate that is not chosen yet.
    func coins(
        atRate satsPerVByte: UInt32, algorithm: OnchainCoinSelection, payment: OnchainNewPayment = OnchainNewPayment()
    ) async throws -> [OnchainUtxo]? {
        guard let automaticCoinsRate, let sendAmountSats, automaticCoinsRate != satsPerVByte || hasOutdatedCoins else { return selectedUtxos }
        do {
            return try await automaticCoins(for: payment, amountSats: sendAmountSats, satsPerVByte: satsPerVByte, algorithm: algorithm)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { throw CancellationError() }
            return selectedUtxos
        }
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
        utxosToSpend: [OnchainUtxo]? = nil
    ) async throws -> UInt64 {
        return try await onchainBackend.totalFee(
            address: address,
            amountSats: amountSats,
            satsPerVByte: UInt64(satsPerVByte),
            utxos: utxosToSpend?.map(\.outpoint)
        )
    }

    /// What a send of all savings, or of `coins`, pays and delivers now. Savings that hold nothing worth sending deliver 0.
    func quoteSendAll(address: String, satsPerVByte: UInt32, coins: [OnchainOutpoint]? = nil) async throws -> OnchainSendAllQuote {
        do {
            return try await onchainBackend.quoteSendAll(address: address, satsPerVByte: UInt64(satsPerVByte), utxos: coins)
        } catch {
            guard let kind = OnchainError.of(error)?.kind else { throw error }
            switch kind {
            case .coinsNotWorthFee, .insufficientFunds, .amountBelowDust:
                return OnchainSendAllQuote(feeSats: 0, recipientAmountSats: 0, leftOutInputs: 0, leftOutSats: 0)
            default:
                throw error
            }
        }
    }

    /// What savings can send now when that is less than the maximum under review, nil when it is not less, cannot be read,
    /// or is nothing at all: the send itself then says why.
    func shrunkMaximum(address: String) async throws -> UInt64? {
        guard isMaxAmountSend, let sendAmountSats, let selectedFeeRateSatsPerVByte else { return nil }
        do {
            let maximum = try await quoteSendAll(address: address, satsPerVByte: selectedFeeRateSatsPerVByte, coins: coinsForSendingAll)
                .recipientAmountSats
            return maximum > 0 && maximum < sendAmountSats ? maximum : nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { throw CancellationError() }
            Logger.warn("Failed to read the maximum again: \(OnchainWalletService.redacted(error))", context: "WalletViewModel")
            return nil
        }
    }

    /// The most a payment of a fixed amount can be, beside its own price from `calculateTotalFee`. bitkit-core prices an
    /// amount that only lacks its fee as a send of everything; the quote tells that case apart. Where no send of everything
    /// can be made, as with too many coins for one transaction, a price is the payment's own, and there is no limit.
    func maximumOfPricedPayment(address: String, satsPerVByte: UInt32) async -> UInt64 {
        do {
            return try await quoteSendAll(address: address, satsPerVByte: satsPerVByte).recipientAmountSats
        } catch {
            Logger.info("No send of all savings can be made, so a priced payment stands: \(error)", context: "WalletViewModel")
            return .max
        }
    }

    /// Whether savings can pay the amount and its fee now.
    func canPayFromSavings(address: String, amountSats: UInt64, satsPerVByte: UInt32) async throws -> Bool {
        do {
            _ = try await calculateTotalFee(address: address, amountSats: amountSats, satsPerVByte: satsPerVByte)
        } catch {
            switch OnchainError.of(error)?.kind {
            case .coinsNotWorthFee, .insufficientFunds, .amountBelowDust: return false
            default: throw error
            }
        }
        let maximum = await maximumOfPricedPayment(address: address, satsPerVByte: satsPerVByte)
        try Task.checkCancellation()
        return maximum >= amountSats
    }

    /// What savings count for when the source of a payment is chosen: what they can send to the address after the fee, or all
    /// that is spendable while that has no price. The payment itself decides then.
    func savingsSendableSats(address: String?) async -> UInt64 {
        let balance = UInt64(max(0, spendableOnchainBalanceSats))
        guard let address, let rate = selectedFeeRateSatsPerVByte else { return balance }
        return await (try? calculateMaxSendableAmount(address: address, satsPerVByte: rate)) ?? balance
    }

    /// Calculates the maximum sendable amount for onchain transactions
    /// - Parameters:
    ///   - address: The destination address
    ///   - satsPerVByte: The fee rate in satoshis per virtual byte
    /// - Returns: What arrives when everything is sent. Coins that cost more than they hold are not part of it.
    /// - Throws: Error if calculation fails
    func calculateMaxSendableAmount(
        address: String,
        satsPerVByte: UInt32,
        coins: [OnchainOutpoint]? = nil,
        isCurrentSend: () -> Bool = { true }
    ) async throws -> UInt64 {
        try await loadAvailableUtxos(isCurrentSend: isCurrentSend)
        return try await quoteSendAll(address: address, satsPerVByte: satsPerVByte, coins: coins).recipientAmountSats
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

    struct SettledLightningPayment {
        let paymentHash: PaymentHash
        let feePaidSats: UInt64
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
                    case let .payment(.successful(_, paymentHash, _, feePaidMsat)):
                        if paymentHash == hash {
                            self?.finishWatchSend(id: eventId, result: .success(SettledLightningPayment(
                                paymentHash: paymentHash,
                                feePaidSats: (feePaidMsat ?? 0) / 1000
                            )))
                        }
                    case let .payment(.failed(_, paymentHash, reason)):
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
            finishWatchSend(id: eventId, result: .success(SettledLightningPayment(paymentHash: hash, feePaidSats: (paid.feePaidMsat ?? 0) / 1000)))
            return
        }
        // A retry over a channel settles from LDK; an earlier Spark attempt's outcome doesn't decide it.
        guard lightningService.attemptRail(paymentHash: hash) != .ldk else { return }
        let payments = await (try? lightningService.channelFreeRailPayments()) ?? []
        let payment = ChannelFreeRailPayment.latestOutboundAttempt(payments, paymentHash: hash)
        switch payment?.status {
        case .succeeded:
            finishWatchSend(id: eventId, result: .success(SettledLightningPayment(paymentHash: hash, feePaidSats: payment?.feeSats ?? 0)))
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

    /// Sync all state (node status, channels, balances)
    /// Use this for initial load or after sync operations
    /// Note: Uses cached values from LightningService - call syncStateAsync() for fresh data
    func syncState() {
        syncNodeStatus()
        syncChannels()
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
    /// Used by the manual recovery reset.
    func clearNetworkGraph() async throws {
        try await VssBackupClient.shared.deleteLdkNetworkGraph()
        try await lightningService.deleteNetworkGraph()
    }

    /// Records what became of the open send attempt after the wallet listed `listed`, and finishes the local work of one
    /// that was paid.
    nonisolated static func settleOnchainSend(
        listed: Set<String>, attempts: OnchainSendAttemptService, wallet: any OnchainSendWallet, walletIndex: Int
    ) async {
        let walletId = OnchainSendAttemptService.walletId(index: walletIndex)
        do {
            // The wallet says which transaction is the payment; the event only says that something changed.
            let settled = try await attempts.settle(using: wallet)
            let observed = try await attempts.acceptedTransaction(observed: listed, walletId: walletId)
            guard let winner = settled ?? observed else { return }
            _ = try await attempts.resumeAcceptedOrdinarySend(walletId: walletId, observedTxid: winner)
            _ = try await attempts.resumeAcceptedTransfer(walletId: walletId)
            await PaykitPaymentProofService.shared.reconcile()
        } catch {
            Logger.warn("Observed payment local follow-up remains guarded: \(error)", context: "WalletViewModel")
        }
    }

    /// What this view model does for the bitkit-core wallet's events. `notice` is the app view model's.
    func onchainRouterActions(notice: @escaping @Sendable (OnchainEventNotice) async -> Void) -> OnchainEffectsRouter.Actions {
        let attempts = onchainAttemptService
        let backend = onchainBackend
        return OnchainEffectsRouter.Actions(
            settle: {
                await Self.settleOnchainSend(listed: $0, attempts: attempts, wallet: backend, walletIndex: backend.currentWalletIndex)
                await PaykitPaymentProofService.shared.endConfirmedCancel(wallet: backend)
            },
            refreshBalance: { [weak self] in await self?.refreshAfterOnchainChange() },
            refreshReceiveAddress: { [weak self] in
                await self?.refreshReceiveRequest(ifPaid: $0)
                await self?.refreshPublicPaykitAddressIfNeeded()
            },
            replacePaidContactAddresses: { [weak self] in await self?.replaceContactAddresses(among: $0) },
            replaceUsedContactAddresses: { [weak self] in await self?.replaceContactAddresses(among: nil) },
            reconcilePaykit: {
                guard PaykitFeatureFlags.isUIEnabled else { return }
                await PaykitReceiptService.shared.reconcile()
                await PaykitPaymentProofService.shared.reconcile()
            },
            notice: notice
        )
    }

    /// The address on the receive screen is not shown again once it was paid.
    func refreshReceiveRequest(ifPaid addresses: Set<String>) async {
        guard addresses.contains(onchainAddress) else { return }
        try? await refreshBip21(reportsError: false)
    }

    private func replaceContactAddresses(among addresses: Set<String>?) async {
        guard isPaykitUIActive else { return }
        await updatePrivatePaykit(receivedAddresses: addresses.map(Array.init))
    }

    /// Private Paykit's two answers to an on-chain change. Tests replace them, as they have no contacts with reserved
    /// addresses.
    struct PrivatePaykitOnchainActivity {
        /// Looks only for the contacts whose reserved addresses are among `addresses`.
        var received: @MainActor (_ addresses: [String], _ wallet: WalletViewModel) async -> Void = {
            await PrivatePaykitService.shared.handleOnchainActivity(receivedAddresses: $0, wallet: $1)
        }

        /// Looks for every contact whose reserved address was used.
        var changed: @MainActor (_ wallet: WalletViewModel) async -> Void = {
            await PrivatePaykitService.shared.handleOnchainActivity(wallet: $0)
        }
    }

    var privatePaykitOnchainActivity = PrivatePaykitOnchainActivity()

    private func updatePrivatePaykit(receivedAddresses: [String]?) async {
        if let receivedAddresses {
            await privatePaykitOnchainActivity.received(receivedAddresses, self)
        } else {
            await privatePaykitOnchainActivity.changed(self)
        }
    }

    /// Publishes Savings at once and the rest when the node answers, which a node start can hold up for minutes.
    func refreshAfterOnchainChange() async {
        await publishSavings()
        needsNodeRefresh = true
        guard nodeRefreshTask == nil else { return }
        nodeRefreshTask = Task { [weak self] in
            while let self, needsNodeRefresh {
                needsNodeRefresh = false
                await refreshAndSyncState()
            }
            self?.nodeRefreshTask = nil
        }
    }

    /// Reads the on-chain wallet, which waits for no node, and publishes its balance. False when it cannot be read: the
    /// numbers stay.
    @discardableResult
    func publishSavings() async -> Bool {
        let hasSynced = onchainReadiness.current.lastSyncAt != nil
        savingsReadings += 1
        let reading = savingsReadings
        // Read together, so that money which moves between Spark and Savings counts once
        let (spark, exitInTransfer) = (sparkSpending(), SparkExitManager.shared.inTransfer)
        guard let savings = await balanceManager.deriveSavings(exitInTransfer: exitInTransfer) else {
            // What an exit takes from Spending shows as on its way to Savings, which only a full reading tells
            if let spark, exitInTransfer == nil, reading > publishedSavingsReading {
                publishSpending(spark)
                totalBalanceSats = totalOnchainSats + totalLightningSats + balanceInTransferToSavings + balanceInTransferToSpending
            }
            return false
        }
        // A later reading has ended first: this one is older
        guard reading > publishedSavingsReading else { return true }
        publishedSavingsReading = reading
        if let spark {
            publishSpending(spark)
        }
        savingsRevision += 1
        spendableOnchainBalanceSats = Int(savings.spendableSats)
        totalOnchainSats = Int(savings.totalSats)
        balanceInTransferToSavings = Int(savings.inTransferToSavingsSats)
        totalBalanceSats = totalOnchainSats + totalLightningSats + balanceInTransferToSavings + balanceInTransferToSpending
        // After the balance: whoever waits for it reads the balance next
        if hasSynced, !hasSyncedOnchainSinceStart {
            hasSyncedOnchainSinceStart = true
        }
        return true
    }

    /// Spark's part of Spending and of In Transfer to Spending.
    typealias SparkSpending = BalanceManager.SpendingShare

    private static func currentSparkSpending() -> SparkSpending {
        let spark = SparkManager.shared
        // During an emergency exit the exit's leaves are on their way to savings and counted there instead; what Spark
        // holds beyond them stays in Spending.
        let outsideExitSats = SparkExitManager.shared.record.flatMap {
            SparkExitMath.outsideExitSats(sparkBalanceSats: spark.balanceSats, record: $0)
        }
        return SparkSpending(
            sats: spendingSparkSats(isExiting: spark.isExiting, balanceSats: spark.shownBalanceSats, outsideExitSats: outsideExitSats),
            toSpendingSats: spark.pendingDepositSats
        )
    }

    /// The node's part as it said last, and Spark's as it is now. The version before saved both as one number: until the node
    /// answers, its part is told from that number. That is a guess, shown and never saved as the node's.
    private func publishSpending(_ spark: SparkSpending) {
        let node = balanceManager.savedNodeSpending ?? shownSpending.minus(BalanceManager.savedSparkSpending() ?? spark)
        let spending = node.plus(spark)
        totalLightningSats = Int(spending.sats)
        balanceInTransferToSpending = Int(spending.toSpendingSats)
        BalanceManager.saveSparkSpending(spark)
    }

    private var shownSpending: BalanceManager.SpendingShare {
        .init(sats: UInt64(max(0, totalLightningSats)), toSpendingSats: UInt64(max(0, balanceInTransferToSpending)))
    }

    /// Spark's part beside a node that answered. Until Spark was read it is the saved one, and never 0 for want of an answer.
    /// The version before saved none: then it is what the shown number holds beyond `node`, the node's part of that number.
    /// That can be a channel that closed since, until Spark answers. Without Spark in this build it is 0.
    private func sparkSpending(besideNode node: BalanceManager.SpendingShare) -> SparkSpending {
        if let spark = sparkSpending() {
            BalanceManager.saveSparkSpending(spark)
            return spark
        }
        guard hasSpark() else { return SparkSpending(sats: 0, toSpendingSats: 0) }
        let last = BalanceManager.savedSparkSpending() ?? shownSpending.minus(node)
        // The exit can have begun after the last save. What it takes counts in In Transfer to Savings
        let sats = sparkSatsOutsideExit() ?? last.sats
        // A deposit sent before the app died can be missing in the saved share. One that is in both counts once
        return SparkSpending(sats: sats, toSpendingSats: max(last.toSpendingSats, pendingSparkDepositSats()))
    }

    /// No sync of this run has ended, or the wallet still catches up: after an update the first sync can end before it
    /// counts as complete, and the starter runs the next one.
    var awaitsSavingsSync: Bool {
        !hasSyncedOnchainSinceStart || onchainReadiness.current.state == .catchingUp
    }

    /// What a wait for savings belongs to: the send, and what was known of savings.
    private struct SavingsWait: Equatable {
        let send: UUID?
        let state: OnchainReadiness.State
        let hasSynced: Bool
    }

    private var currentSavingsWait: SavingsWait {
        SavingsWait(send: sendGeneration(), state: onchainReadiness.current.state, hasSynced: hasSyncedOnchainSinceStart)
    }

    /// Whether a sync can still bring what savings lack for `sats`. False once a wait of this send has reached its limit,
    /// until the state of savings changes: each step of the send would wait as long again.
    func savingsMayGrow(to sats: UInt64) -> Bool {
        UInt64(max(0, spendableOnchainBalanceSats)) < max(sats, 1) && awaitsSavingsSync
            && onchainReadiness.current.unavailableText == nil && expiredSavingsWait != currentSavingsWait
    }

    /// `work` on the coins of the store, and once more when it failed and a sync can still bring coins. For what is about
    /// to be refused, as `savings(atLeast:)`.
    func retryingAfterSavingsSync<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch {
            guard !(error is CancellationError), savingsMayGrow(to: .max) else { throw error }
            _ = await savings(atLeast: .max)
            try Task.checkCancellation()
            return try await work()
        }
    }

    /// The spendable Savings, for an amount that is about to be refused as too high: when they do not cover `sats` and a
    /// sync can still raise them, it waits for the one that runs, and after it until the wallet has caught up.
    /// `savingsWaitLimit` at most for both.
    func savings(atLeast sats: UInt64) async -> UInt64 {
        guard savingsMayGrow(to: sats) else { return UInt64(max(0, spendableOnchainBalanceSats)) }
        let send = sendGeneration()
        let sync = Task {
            await syncOnchainWallet()
            await onchainReadiness.waitWhileCatchingUp()
        }
        guard await sync.value(within: savingsWaitLimit) != nil else {
            // Nobody waits any more. The sync itself goes on
            sync.cancel()
            if send == sendGeneration() {
                expiredSavingsWait = currentSavingsWait
            }
            return UInt64(max(0, spendableOnchainBalanceSats))
        }
        await publishSavings()
        return UInt64(max(0, spendableOnchainBalanceSats))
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

    /// Sync node status and lifecycle state
    private func syncNodeStatus() {
        nodeStatus = lightningService.status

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

    /// Sync channels only
    private func syncChannels() {
        let hadUsableChannels = channels?.contains(where: \.isUsable) ?? false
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
        await publishSavings()
        if nodeLifecycleState != .running {
            // The cache refresh waits on the LDK queue, which a node start holds: Spark's part of the limit is
            // published first, so Amount does not cap a Spark payment at a stale Spending limit meanwhile
            let spark = SparkManager.shared
            maxSendLightningSats = Self.maxSendLightningWithoutNode(
                channelSats: &maxSendChannelSats,
                currentSats: maxSendLightningSats,
                sparkSendableSats: spark.sendableSats,
                isExiting: spark.isExiting
            )
        }
        // Ensure we have fresh data from LDK before computing balance
        await lightningService.refreshCache()

        do {
            try? await transferService.syncTransferStates()
            let nodeBefore = balanceManager.savedNodeSpending
            // Read again when Savings were published meanwhile, so that an older number never replaces a newer one
            var state: BalanceState
            var revision: Int
            repeat {
                revision = savingsRevision
                state = try await balanceManager.deriveBalanceState(
                    exitInTransfer: SparkExitManager.shared.inTransfer, shownSavingsSats: UInt64(max(0, totalOnchainSats))
                )
            } while revision != savingsRevision
            let spark = SparkManager.shared
            let sparkPart = sparkSpending(
                besideNode: nodeBefore ?? .init(sats: state.totalLightningSats, toSpendingSats: state.balanceInTransferToSpending)
            )
            balanceInTransferToSavings = Int(state.balanceInTransferToSavings)
            balanceInTransferToSpending = Int(state.balanceInTransferToSpending + sparkPart.toSpendingSats)

            // Update display values with adjusted balances
            totalOnchainSats = Int(state.totalOnchainSats)
            totalLightningSats = Int(state.totalLightningSats + sparkPart.sats)
            totalBalanceSats = Int(state.totalBalanceSats + sparkPart.sats + sparkPart.toSpendingSats)
            // A payment goes over one rail, so the larger of the two balances caps it.
            maxSendChannelSats = Int(state.maxSendLightningSats)
            maxSendLightningSats = Int(max(state.maxSendLightningSats, spark.isExiting ? 0 : spark.sendableSats))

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
            let spark = SparkManager.shared
            maxSendLightningSats = Self.maxSendLightningWithoutNode(
                channelSats: &maxSendChannelSats,
                currentSats: maxSendLightningSats,
                sparkSendableSats: spark.sendableSats,
                isExiting: spark.isExiting
            )
        }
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

    private var receiveAddressType: AddressType {
        AddressType.fromStorage(UserDefaults.standard.string(forKey: "selectedAddressType"))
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

    /// The saved address the last look found used or taken. Another one replaces it. It is stored, so that the address does
    /// not show again after a restart when no other could be made.
    @AppStorage("spentReceiveAddress") private var spentReceiveAddress = ""

    /// The saved address with the amount and the note, for Savings to show while the look for "used" still runs. Nil when
    /// that look refused it, or it is of another type.
    var savedOnchainRequest: String? {
        guard !onchainAddress.isEmpty, onchainAddress != spentReceiveAddress, !isWaitingForReceiveAddress,
              !isReceiveAddressTypeRefreshPending, receiveAddressType.matchesAddressFormat(onchainAddress, network: Env.network)
        else { return nil }
        return Bip21Utils.hardwareInvoice(address: onchainAddress, amountSats: invoiceAmountSats, message: invoiceNote)
    }

    /// The saved address was paid and the user was told. It stays only until the wallet hands out another.
    var isReceiveAddressTold: Bool {
        !onchainAddress.isEmpty && onchainReadiness.requests.isTold(onchainAddress)
    }

    @discardableResult
    func refreshReusableOnchainAddress() async throws -> String {
        let addressType = receiveAddressType
        let refreshID = receiveRefreshID
        try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
        let address = onchainAddress
        let isUnavailable = await receiveAddressReservations.isUnavailableForReusableReceive(address: address)
        // The wallet may not list the payment yet
        let isTold = !isUnavailable && isReceiveAddressTold
        guard !address.isEmpty, !isUnavailable, !isTold, try await !coreService.utility.isAddressUsed(address: address) else {
            spentReceiveAddress = address
            do {
                return try await allocateReusableReceiveAddress(addressType: addressType, refreshID: refreshID)
            } catch {
                guard isTold, !(error is CancellationError) else { throw error }
                try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
                // It can be paid again, so it stays until the wallet hands out another
                Logger.info("Kept a paid receive address, as there is no other yet: \(error)", context: "WalletViewModel")
                spentReceiveAddress = ""
                return address
            }
        }
        try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
        return address
    }

    /// Keep an allocation available until the BIP21 refresh commits. A newer refresh can supersede an older refresh
    /// while it waits on its Lightning invoice or metadata, after LDK has already advanced the receive index.
    private func allocateReusableReceiveAddress(addressType: AddressType, refreshID: UUID) async throws -> String {
        try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
        while let pending = pendingReceiveAddress, pending.addressType == addressType {
            let address = try await pending.task.value
            try checkReceiveAddressAllocation(addressType: addressType, refreshID: refreshID)
            let isUnavailable = await receiveAddressReservations.isUnavailableForReusableReceive(address: address)
            let isUsed = isUnavailable ? false : try await coreService.utility.isAddressUsed(address: address)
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
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let canAllocate: @Sendable () -> Bool = { [receiveSessionIsCurrent, allowsWalletWork] in
            !cancelled.withLock { $0 } && receiveSessionIsCurrent.withLock { $0 } && allowsWalletWork() &&
                UserDefaults.standard.string(forKey: "selectedAddressType") == storedAddressType
        }
        let task = Task {
            do {
                return try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    guard isReceiveWorkAvailable else { throw CancellationError() }
                    return try await receiveAddressReservations.nextNonReservedReceiveAddress(addressType: addressType, isCurrent: canAllocate)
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

    private func isReceiveRefreshCurrent(_ refreshID: UUID, addressType: AddressType) -> Bool {
        receiveRefreshID == refreshID && receiveAddressType == addressType && isReceiveWorkAvailable
    }

    private func checkReceiveAddressAllocation(addressType: AddressType, refreshID: UUID) throws {
        try Task.checkCancellation()
        guard isReceiveRefreshCurrent(refreshID, addressType: addressType) else { throw CancellationError() }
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
        try await ProfileOperationAdmission.shared.withOperation {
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
                if let scope = ProfileOperationAdmission.current,
                   (try? ProfileOperationAdmission.shared.validate(scope)) != nil ||
                   (try? ProfileOperationAdmission.shared.validateCancelledPreference(scope)) != nil,
                   isPaykitUIActive, sharesPublicPaykitEndpoints, pubkyProfile?.currentSession == session
                {
                    PublicPaykitService.setCleanupPending(true)
                }
                try ProfileOperationAdmission.shared.checkCurrent()
            } else {
                publicOnchainSnapshot = nil
            }

            for attempt in 0 ..< 2 {
                let invoiceRevision = attempt == 0 ? initialInvoiceRevision : publicPaykitInvoiceRevision
                let canCommitInvoice = { () async throws -> Bool in
                    try ProfileOperationAdmission.shared.checkCurrent()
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
    }

    func publicPaykitOnchainAddressSnapshot(for publicKey: String) async throws -> PrivatePaykitAddressReservationStore.PublicAddressSnapshot {
        try await PrivatePaykitAddressReservationStore.shared.currentOrRotatedPublicAddressSnapshot(for: publicKey)
    }

    func needsPublicPaykitAddressRotation(for publicKey: String) async throws -> Bool {
        try await PrivatePaykitAddressReservationStore.shared.needsPublicAddressRotation(for: publicKey)
    }

    func refreshPublicPaykitAddressIfNeeded(isSessionCurrent: (@MainActor () -> Bool)? = nil) async {
        try? await ProfileOperationAdmission.shared.withOperation {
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
                try ProfileOperationAdmission.shared.checkCurrent()
                PublicPaykitService.setCleanupPending(true)
                try await syncReceivePublicPaykitEndpoints(isSessionCurrent: canPublish)
            } catch {
                guard (try? ProfileOperationAdmission.shared.checkCurrent()) != nil,
                      canPublish(), pubkyProfile?.automaticPaykitSession == session else { return }
                PublicPaykitService.setCleanupPending(true)
                Logger.warn("Failed to refresh public Paykit address: \(error)", context: "WalletViewModel")
            }
        }
    }

    func refreshPublicPaykitEndpointsOnForeground(isSessionCurrent: @escaping @MainActor () -> Bool) async {
        try? await ProfileOperationAdmission.shared.withOperation {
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
                guard (try? ProfileOperationAdmission.shared.checkCurrent()) != nil,
                      !Task.isCancelled, isSessionCurrent(), isPaykitUIActive, sharesPublicPaykitEndpoints else { return }
                PublicPaykitService.setCleanupPending(true)
                Logger.warn("Failed to refresh public Paykit endpoints on foreground: \(error)", context: "WalletViewModel")
            }
        }
    }

    var publishAfterScanForTesting: (@MainActor () async -> Void)?

    /// Before the scan of a restored wallet there are few addresses or none, so the public endpoints and those of contacts
    /// may have been published without one.
    private func publishAddressesAfterScan() async {
        if let publishAfterScanForTesting {
            return await publishAfterScanForTesting()
        }
        guard isPaykitUIActive, await !PrivatePaykitService.shared.isDeletingProfile else { return }
        await refreshPublicPaykitEndpointsOnForeground(isSessionCurrent: publicPaykitPublicationAdmission())
        await PrivatePaykitService.shared.refreshContactEndpointsAfterScan(wallet: self)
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
              canKeepInvoiceForNodeState(publicPaykitBolt11),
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
        _ = try await refreshReceiveRequest(forceRefreshBolt11: forceRefreshBolt11, syncPublicPaykit: syncPublicPaykit, reportsError: reportsError)
    }

    @discardableResult
    func refreshReceiveRequest(
        forceRefreshBolt11: Bool,
        syncPublicPaykit: Bool = true,
        reportsError: Bool = true,
        resetTags: Bool = false,
        allowsLightning: Bool = true,
        allowsBitcoinFallback: Bool = false,
        preparesOpeningRequestForEdit: Bool = false,
        draftTags: [String]? = nil
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard isReceiveWorkAvailable else { return false }
        let isSessionCurrent = publicPaykitPublicationAdmission()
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
            // Until the wallet lists a told payment, which takes its tags by the address
            var keepsToldTags = onchainReadiness.requests.isTold(committedAddress)
            if keepsToldTags {
                keepsToldTags = await (try? coreService.utility.isAddressUsed(address: committedAddress)) != true
            }
            let toldTags = keepsToldTags ? await receiveRequestTags(invoice: cachedInvoice, address: committedAddress) : nil
            if resetTags, !keepsToldTags {
                try Task.checkCancellation()
                guard isReceiveRefreshCurrent(refreshID, addressType: addressType) else { return false }
                await withTaskCancellationHandler {
                    await resetReceiveInvoiceTags(paymentId: oldPaymentId, address: committedAddress, isCurrent: canPersistMetadata)
                } onCancel: {
                    metadataCancelled.withLock { $0 = true }
                }
            }
            if keepsToldTags {
                tagsToMigrate = draftTags ?? (resetTags ? nil : toldTags) ?? []
            } else if draftTags == nil, let oldPaymentId, !oldPaymentId.isEmpty {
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
            let address: String
            var missingAddress: MissingReceiveAddress?
            do {
                address = try await refreshReusableOnchainAddress()
            } catch {
                missingAddress = MissingReceiveAddress(error)
                guard missingAddress != nil else { throw error }
                // Lightning and Spark can receive meanwhile. An address of before that was paid, or is of another type,
                // is not shown again
                address = ""
            }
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
            // Without an address and an invoice there is nothing the tags could belong to yet
            if hash != nil || !address.isEmpty {
                var rowHash = hash
                if let toldTags, address == committedAddress {
                    // bitkit-core has one row for an address, so the request shares it. When the request adds no tags, a
                    // Lightning payment must not take the row from the told payment
                    if Set(tagsToMigrate).isSubset(of: toldTags) {
                        rowHash = nil
                    }
                    tagsToMigrate += toldTags.filter { !tagsToMigrate.contains($0) }
                }
                let (tags, paymentHash) = (tagsToMigrate, rowHash)
                do {
                    try await withTaskCancellationHandler {
                        // First, as an invoice that is used again has one row, which moves to the new address
                        if let toldTags, address != committedAddress {
                            try await persistPreActivityMetadata(
                                paymentId: committedAddress, paymentHash: nil, address: committedAddress, tags: toldTags,
                                isCurrent: canPersistMetadata
                            )
                        }
                        try await persistPreActivityMetadata(
                            paymentId: paymentHash ?? address, paymentHash: paymentHash, address: address, tags: tags, isCurrent: canPersistMetadata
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
            }
            try Task.checkCancellation()
            guard isReceiveRefreshCurrent(refreshID, addressType: addressType),
                  invoice != cachedInvoice || bolt11 == cachedInvoice else { return false }
            if tagsSaved, let replaced, replacedReceiveRequest?.id == replaced.id {
                replacedReceiveRequest = nil
            }
            onchainAddress = address
            spentReceiveAddress = ""
            pendingReceiveAddress = nil
            bolt11 = invoice
            bip21 = address.isEmpty && invoice.isEmpty ? "" : components.string ?? ""
            missingReceiveAddress = missingAddress
            if case let .awaitingRequest(id) = receiveAddressTypeChange {
                // This completes the QR task without changing its identity.
                receiveAddressTypeChange = .ready(id)
            }
            receiveCommitID = UUID()
            receiveInvoiceError = lightningError?.localizedDescription
            isReceiveInvoiceUpdating = false

            if syncPublicPaykit, isSessionCurrent() {
                PublicPaykitService.queueEndpointReconciliation()
            }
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
        sendAmountDraftGeneration = nil
        selectedFeeRateSatsPerVByte = nil
        feeRateLoadFailed = false
        namedFeeRate = nil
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
            // Before the activities, which a drain still running would write into again, and before ldk-node's files:
            // without its record the next wallet would pass for one updated in place while they are there
            try await wipeOnchainWallet(0)
            try await nodeLifecycle.wipeStorage(walletIndex: 0)
        }

        try await SparkManager.shared.wipe(walletIndex: 0)

        // Reset AppStorage display values
        totalBalanceSats = 0
        balanceInTransferToSavings = 0
        balanceInTransferToSpending = 0
        BalanceManager.clearInTransfer()
        missingReceiveAddress = nil
        totalOnchainSats = 0
        spendableOnchainBalanceSats = 0
        hasSyncedOnchainSinceStart = false
        expiredSavingsWait = nil
        totalLightningSats = 0
        maxSendLightningSats = 0
        maxSendChannelSats = -1
        // Unknown until the node runs, since a restored wallet may have channels
        UserDefaults.standard.removeObject(forKey: "channelCount")

        onchainAddress = ""
        spentReceiveAddress = ""
        invalidateReceiveInvoice()
        bip21 = ""
        replacedReceiveRequest = nil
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
