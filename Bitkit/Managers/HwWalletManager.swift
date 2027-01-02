import BitkitCore
import Combine
import Foundation

/// Production hardware-wallet business layer. Tracks paired Trezor and Jade wallets as watch-only
/// balances by running one on-chain xpub watcher per (wallet, address type), aggregating the
/// per-wallet balance in memory, and persisting each wallet's on-chain activity into
/// bitkit-core scoped by its `walletId` (core 0.3.x wallet-scoped storage).
///
/// Keyed by wallet identity, not by device: a Trezor with passphrase protection holds its standard
/// wallet plus one identity per hidden wallet, all reached over the same transport id.
///
/// Tile and watcher state come solely from `updateDevices(...)`, fed by the composition root
/// (`AppScene`). The identity-aware session operations (opening a passphrase wallet, proving the
/// live session belongs to the wallet being spent from) additionally read the device through the
/// injected `TrezorSessioning` and `JadeSessioning` seams, and read the stored entries fresh from
/// them: a connect that just wrote one lands there before the push does. Never references a vendor
/// manager concretely.
///
/// Every device call is routed by the vendor stored on the wallet's entries. Only one vendor holds a
/// session at a time: the operations that open one run under a FIFO session lock and release the
/// other vendor's session first, so the two never compete for the radio.
@Observable
@MainActor
final class HwWalletManager: Sendable {
    typealias AccountInfoProvider = @MainActor (
        String,
        String,
        TrezorCoinType,
        UInt32,
        AccountType
    ) async throws -> AccountInfoResult
    typealias AddressProvider = @MainActor (TrezorGetAddressParams) async throws -> TrezorAddressResponse
    typealias ComposeProvider = @MainActor (ComposeParams) async throws -> [ComposeResult]

    /// How long reaching a wallet's device may take before the flow gives up. A Jade may be waiting
    /// for its PIN, which is entered on the device.
    static let trezorReconnectTimeout: Double = 30
    static let jadeReconnectTimeout: Double = 300

    private enum Constants {
        static let watcherIdSeparator = "|"
        static let watcherStartRetryDelay: Duration = .seconds(30)
        static let defaultGapLimit: UInt32 = 20
    }

    // MARK: - Published state

    /// Paired hardware wallets, one per wallet identity, with aggregated balance.
    private(set) var wallets: [HwWallet] = []

    /// Sum of every paired wallet's balance.
    private(set) var totalSats: UInt64 = 0

    /// Largest funding-account balance held by one paired hardware wallet. Hardware and software
    /// balances are separate funding sources; fee-adjusted availability is resolved in the send flow.
    var maximumFundingBalanceSats: UInt64 {
        wallets.map(\.fundingBalanceSats).max() ?? 0
    }

    /// bitkit-core wallet ids for the paired hardware wallets — the activity list queries these.
    private(set) var hwWalletIds: Set<String> = []

    /// Whether the known-device store has been read at least once.
    private(set) var walletsLoaded = false

    /// Inbound transactions detected by a running watcher after its initial history sync.
    let receivedTxPublisher = PassthroughSubject<HwWalletReceivedTx, Never>()

    // MARK: - Dependencies

    private let watcherService: OnChainWatcherServicing
    private let monitoredTypesProvider: () -> Set<String>
    private let electrumUrlProvider: () -> String
    private let networkProvider: () -> TrezorCoinType
    private let accountInfoProvider: AccountInfoProvider
    private let addressProvider: AddressProvider
    private let composeProvider: ComposeProvider
    private let persistSnapshot: @MainActor (HwWalletSnapshot) async throws -> Void
    private let deleteActivities: @MainActor (String) async throws -> Void
    private let readTagMetadata: @MainActor (String) async throws -> [PreActivityMetadata]
    private let writeTagMetadata: @MainActor ([PreActivityMetadata]) async throws -> Void
    private let readPaymentContacts: @MainActor () async throws -> [String: String]
    private let replacePaymentContacts: @MainActor (String, [String: String]) async throws -> Void
    private let retainedSends: HwRetainedSendService

    /// The live device sessions, one per vendor. Only the identity-aware operations need them; tile
    /// and watcher state still come solely from `updateDevices(...)`. Nil in previews and in tests
    /// that don't reach the device. Weak because the composition root owns the vendor managers.
    private weak var trezorSession: TrezorSessioning?
    private weak var jadeSession: JadeSessioning?

    /// One chain per wallet id, shared by both writes: a snapshot landing after the delete it was
    /// racing would resurrect the wallet `removeDevice` just wiped.
    private let persistQueue = SnapshotPersistQueue()

    /// Moves of a Jade's kept tags onto its wallet id, which a removal of that wallet waits out.
    private let keptTagMoves: SnapshotPersistQueue

    // MARK: - Internal state

    private var knownDevices: [HwKnownDevice] = []
    private var connectedDeviceId: String?
    private var connectedWalletId: String?
    private var watcherData: [String: HwWatcherData] = [:]
    private var activeWatchers: Set<String> = []
    /// The server and key each running watcher started with; a change to either restarts it.
    private var activeWatcherSources: [String: WatcherSource] = [:]
    private var retryingWatcherStarts: Set<String> = []

    /// Watchers whose async start is dispatched but not yet confirmed in `activeWatchers`.
    /// Guards against a second `syncWatchers()` double-starting the same watcher in that window.
    private var pendingWatcherStarts: Set<String> = []

    /// Last watcher-relevant settings seen by `reconcileForSettingsChange()`, so an unrelated
    /// settings change (theme, currency, …) doesn't trigger a needless watcher reconcile.
    private var lastSyncedMonitored: Set<String>?
    private var lastSyncedElectrumUrl: String?

    /// Memoized `HwWalletId.derive` results keyed by vendor and xpubs signature. The mapping is
    /// deterministic and immutable, so caching avoids repeated FFI derivations on every watcher
    /// event and sync. Pruned to the live device set on `updateDevices`/`removeDevice`.
    private var walletIdCache: [String: String] = [:]

    /// Cache key of the last snapshot persisted per group wallet id, so an unchanged watcher event
    /// doesn't re-write the whole history to core and fire a redundant activity-list reload. The key
    /// carries `isComplete`, so a group that just became complete re-persists even when its merged
    /// content is byte-identical — that write is what applies the deletions the partial ones deferred.
    private var lastPersisted: [String: HwWalletSnapshot] = [:]

    /// Tag metadata a removal asked to keep, re-applied after every delete of its wallet. Read at the
    /// moment each delete runs rather than captured, so a later removal replaces it — or clears it,
    /// when that one keeps nothing.
    ///
    /// Deliberately outlives the removal: a cleanup delete can arrive long afterwards, from a push
    /// that re-added the wallet and then dropped it again, and re-applying is what keeps it from
    /// taking the rows with it.
    private var keptBackupMetadata: [String: [PreActivityMetadata]] = [:]

    private var emittedReceivedTxIds: Set<String> = []
    private var listeners: [String: TrezorEventListener] = [:]
    private var staleSessionCleanupTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var isSessionOperationActive = false
    @ObservationIgnored private var sessionOperationWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var isAppActive = true
    @ObservationIgnored private var jadeBluetoothPoweredOnSubscription: AnyCancellable?

    init(
        trezorSession: TrezorSessioning? = nil,
        jadeSession: JadeSessioning? = nil,
        jadeBluetoothPoweredOn: AnyPublisher<Void, Never> = JadeTransport.shared.bluetoothPoweredOn,
        watcherService: OnChainWatcherServicing = OnChainHwService.shared,
        monitoredTypes: (() -> Set<String>)? = nil,
        electrumUrl: (() -> String)? = nil,
        network: (() -> TrezorCoinType)? = nil,
        accountInfoProvider: @escaping AccountInfoProvider = { extendedKey, electrumUrl, network, gapLimit, scriptType in
            try await OnChainHwService.shared.getAccountInfo(
                extendedKey: extendedKey,
                electrumUrl: electrumUrl,
                network: network,
                gapLimit: gapLimit,
                scriptType: scriptType
            )
        },
        addressProvider: @escaping AddressProvider = { params in
            try await TrezorService.shared.getAddress(params: params)
        },
        composeProvider: @escaping ComposeProvider = { params in
            try await OnChainHwService.shared.composeTransaction(params: params)
        },
        persistSnapshot: (@MainActor (HwWalletSnapshot) async throws -> Void)? = nil,
        deleteActivities: (@MainActor (String) async throws -> Void)? = nil,
        readTagMetadata: (@MainActor (String) async throws -> [PreActivityMetadata])? = nil,
        writeTagMetadata: (@MainActor ([PreActivityMetadata]) async throws -> Void)? = nil,
        readPaymentContacts: @escaping @MainActor () async throws -> [String: String] = {
            try await CoreService.shared.activity.hardwareContacts()
        },
        replacePaymentContacts: @escaping @MainActor (String, [String: String]) async throws -> Void = {
            try await CoreService.shared.activity.replaceHardwareContacts(ofWallet: $0, with: $1)
        },
        keptTagMoves: SnapshotPersistQueue? = nil,
        retainedSends: HwRetainedSendService = .shared
    ) {
        self.trezorSession = trezorSession
        self.jadeSession = jadeSession
        self.watcherService = watcherService
        networkProvider = network ?? { OnChainHwService.appDefaultCoinType }
        monitoredTypesProvider = monitoredTypes ?? {
            Set(SettingsViewModel.shared.addressTypesToMonitor.map(\.stringValue))
        }
        electrumUrlProvider = electrumUrl ?? { OnChainHwService.getElectrumUrl() }
        self.accountInfoProvider = accountInfoProvider
        self.addressProvider = addressProvider
        self.composeProvider = composeProvider
        // Both seams are plain writes: queueing, failure handling and cache repair live in
        // `persist(_:)` / `delete(walletId:)`, so an injected seam exercises them too.
        self.persistSnapshot = persistSnapshot ?? { snapshot in
            try await CoreService.shared.activity.replaceHwSnapshot(
                walletId: snapshot.walletId,
                activities: snapshot.activities,
                transactionDetails: snapshot.transactionDetails,
                pruneMissing: snapshot.isComplete,
                transferChannelIdsByFundingTxId: Self.transferChannelIdsByFundingTxId()
            )
        }
        self.deleteActivities = deleteActivities ?? { walletId in
            _ = try await CoreService.shared.activity.deleteByWalletId(walletId)
        }
        self.readTagMetadata = readTagMetadata ?? { walletId in
            try await CoreService.shared.activity.tagMetadata(forWallet: walletId)
        }
        self.writeTagMetadata = writeTagMetadata ?? { records in
            try await CoreService.shared.activity.upsertPreActivityMetadata(records)
        }
        self.readPaymentContacts = readPaymentContacts
        self.replacePaymentContacts = replacePaymentContacts
        self.keptTagMoves = keptTagMoves ?? .keptTagMoves
        self.retainedSends = retainedSends
        // The transport publishes on its Bluetooth queue.
        jadeBluetoothPoweredOnSubscription = jadeBluetoothPoweredOn
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.onJadeBluetoothRestored()
            }
    }

    // MARK: - Device input

    /// Update the device snapshot and reconcile watchers. This is the manager's sole input: the
    /// composition root (`AppScene`) feeds it the current Trezor device list, so this type stays
    /// fully decoupled from `TrezorManager`. Also the test seam — tests drive it directly.
    ///
    /// `connectedWalletId` is the identity the live session opened. A device holds one wallet open
    /// at a time, so it is what decides which tile shows as connected.
    func updateDevices(
        knownDevices: [HwKnownDevice],
        connectedDeviceId: String?,
        connectedWalletId: String? = nil
    ) {
        let previousWalletIds = hwWalletIds
        self.knownDevices = knownDevices
        self.connectedDeviceId = connectedDeviceId
        self.connectedWalletId = connectedWalletId
        walletsLoaded = true
        syncWatchers()

        // A device that dropped out of the snapshot (e.g. the user forgot it) would otherwise
        // leave its watch-only activities orphaned in the merged activity list, which queries
        // every wallet id. syncWatchers already stopped its watcher above; delete its persisted
        // activities too. Cleans up on any removal path, keeping us decoupled from TrezorManager.
        for walletId in previousWalletIds.subtracting(hwWalletIds) {
            delete(walletId: walletId)
        }
        pruneCaches()
    }

    // MARK: - Control

    /// Stop watching a paired hardware wallet and delete its stored activities. Other wallets on the
    /// same physical device are left untouched. The caller is responsible for forgetting the stored
    /// entries (via the vendor's session).
    ///
    /// - Parameter keptMetadata: tag metadata to re-apply after each delete of this wallet, or empty
    /// to keep nothing. Passed on every call so a removal that keeps nothing clears what an earlier
    /// one left behind.
    /// - Parameter keptContacts: the contacts of its payments to keep, or empty to keep none.
    func removeDevice(walletId: String, keptMetadata: [PreActivityMetadata] = [], keptContacts: [String: String] = [:]) {
        keptBackupMetadata[walletId] = keptMetadata.isEmpty ? nil : keptMetadata
        for watcherId in activeWatchers where self.walletId(fromWatcherId: watcherId) == walletId {
            _ = stopActiveWatcher(watcherId)
        }
        delete(walletId: walletId, keptContacts: keptContacts)
        lastPersisted[walletId] = nil
        for device in knownDevices where device.resolvedWalletId == walletId {
            walletIdCache[walletIdCacheKey(xpubs: device.xpubs, vendor: device.vendor)] = nil
        }
        // Dropped here rather than left to the next `updateDevices(...)` push. Until the wallet leaves
        // `hwWalletIds`, the push's own cleanup deletes its activities a second time — after any kept
        // metadata was written back — and `deviceGroups()` still yields the group, so a watcher event
        // arriving in that window re-persists the activities this just deleted.
        knownDevices.removeAll { $0.resolvedWalletId == walletId }
        recomputeDerivedState()
    }

    /// Funding tx id → channel id for transfers the app recorded itself. `removeDevice` deletes a
    /// hardware wallet's activities but never touches these, so they are what lets a re-paired
    /// wallet's rediscovered funding tx read as a transfer again instead of a plain send. Only
    /// transfers that resolved a channel are usable; the rest are still unsettled, so
    /// `TransferService.syncTransferStates` re-marks those itself.
    ///
    /// Nothing hardware-specific is retained to make this work: the tx id comes back from the
    /// device's own watcher on re-pair, and these records belong to the still-open channel.
    private static func transferChannelIdsByFundingTxId() -> [String: String] {
        guard let transfers = try? TransferStorage.shared.getAll() else { return [:] }
        return Dictionary(
            transfers.compactMap { transfer -> (String, String)? in
                guard let fundingTxId = transfer.fundingTxId, let channelId = transfer.channelId else { return nil }
                return (fundingTxId, channelId)
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Removes a hardware wallet and forgets every stored entry that belongs to its wallet identity.
    /// Other wallets of the same physical device stay paired.
    ///
    /// - Parameter keepBackupData: whether to carry the wallet's name, tags and contacts in the backup, so
    /// re-pairing the device restores them. Core deletes a wallet's activities, its activity tags and
    /// its pre-activity metadata in one cascade, which is both of the sources the metadata envelope
    /// draws hardware tags from, so without this a removal silently empties the backup of them.
    func removeWallet(walletId: String, keepBackupData: Bool) async throws {
        // Everything here reads; nothing has been deleted yet, so a failure leaves the wallet whole.
        var keptName: String?
        var keptMetadata: [PreActivityMetadata] = []
        var keptContacts: [String: String] = [:]
        var queuedMoves: Int
        repeat {
            // A tag move a wired connect queued for this wallet lands first, so its tags follow the keep-or-drop
            // choice: read into the kept rows, or taken by the delete. Run after the delete instead, it would be
            // wiped with the wallet or write dropped tags back. A move queued while the rows are read reads them again.
            await keptTagMoves.drain(walletId: walletId)
            queuedMoves = keptTagMoves.queuedCount(walletId: walletId)
            if keepBackupData {
                keptName = entries(for: walletId)
                    .lazy
                    .compactMap { $0.customLabel?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                do {
                    keptMetadata = try await readTagMetadata(walletId)
                    keptContacts = try await readPaymentContacts().filter { $0.key.hasPrefix("\(walletId):") }
                } catch {
                    // Refused rather than reported as a failed removal: the wallet is untouched, so the
                    // choice stays with the user — retry, or remove it without keeping the data.
                    Logger.error("Failed to read the tags and contacts of HW wallet '\(walletId)': \(error)", context: "HwWalletManager")
                    throw HwWalletRemovalError.backupDataUnreadable
                }
            }
        } while keptTagMoves.queuedCount(walletId: walletId) != queuedMoves

        // A Jade paired before its id came from its native segwit account alone is kept under that id
        // instead, the one a QR export can reach: it holds no other account to rebuild this id.
        let keptWalletId = entries(for: walletId).lazy
            .compactMap { HwKnownDeviceMatching.jadeFundingWalletId(xpubs: $0.xpubs, vendor: $0.vendor) }
            .first ?? walletId
        keptMetadata = keptMetadata.map { metadata in
            var moved = metadata
            moved.walletId = keptWalletId
            moved.tags = moved.tags.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return moved
        }

        keptContacts = Dictionary(uniqueKeysWithValues: keptContacts.map {
            ("\(keptWalletId):\($0.key.dropFirst(walletId.count + 1))", $0.value)
        })

        // A Jade added by QR code leaves a name and tags an older version kept under its all-accounts id
        // there: that id is reached only by a wired connect. One paired under that id leaves what is kept under its
        // native segwit id. Keeping nothing drops them too, or they would stay in backups and come back on the next pairing.
        let olderJadeIds = keepBackupData ? [] : olderJadeWalletIds(of: walletId)

        // Read before the removal: without sessions the vendor comes from the entries it drops.
        let vendor = vendor(walletId: walletId)
        removeDevice(walletId: walletId, keptMetadata: keptMetadata, keptContacts: keptContacts)
        for olderId in olderJadeIds {
            // Tags an earlier removal kept for that id in this session would be written back after the delete.
            keptBackupMetadata[olderId] = nil
            delete(walletId: olderId, keptContacts: [:])
        }
        // The name rides the same store write that forgets the entries carrying it. A nil name is
        // passed deliberately when keeping nothing: it drops a name an earlier removal kept.
        let pendingName = PendingHwWalletName(walletId: keptWalletId, name: keptName)
        switch vendor {
        case .trezor:
            await trezorSession?.forgetWallet(walletId: walletId, pendingName: pendingName)
        case .blockstream:
            jadeSession?.dropKeptNames(walletIds: olderJadeIds)
            if !keepBackupData {
                jadeSession?.markDataDropped(walletId: keptWalletId)
            }
            await jadeSession?.forgetWallet(walletId: walletId, pendingName: pendingName)
        }
        // Last, because suspending any earlier would let a device push re-add the wallet before its entries are forgotten.
        // The user chose to forget this wallet, so a corrupt record goes too rather than warning again when it is re-paired.
        do {
            try await retainedSends.abandon(walletId: walletId)
        } catch {
            Logger.error("Failed to delete retained send of HW wallet '\(walletId)': \(type(of: error))", context: "HwWalletManager")
        }
    }

    /// Sets the Bitkit-side name of `walletId` on the entries of its vendor.
    func renameWallet(walletId: String, newName: String) {
        let previousName = HwKnownDeviceStorage.backupSnapshot()[walletId]
        switch vendor(walletId: walletId) {
        case .trezor:
            trezorSession?.renameWallet(walletId: walletId, newName: newName)
        case .blockstream:
            jadeSession?.renameWallet(walletId: walletId, newName: newName)
        }
        HwKnownDeviceStorage.recordRename(walletId: walletId, from: previousName)
    }

    // MARK: - Wallet identity & the device session

    /// Stored entries tracking one wallet identity, read fresh: a connect that just wrote one lands
    /// there before the `updateDevices(...)` push does.
    private func entries(for walletId: String) -> [HwKnownDevice] {
        storedDevices.filter { $0.resolvedWalletId == walletId }
    }

    /// The other ids of the Jade wallet `walletId` that no paired wallet holds: the all-accounts ones, where an older version
    /// kept its data, and the native segwit one, for a wallet paired before that was its id.
    private func olderJadeWalletIds(of walletId: String) -> [String] {
        let devices = storedDevices
        let held = Set(devices.compactMap(\.resolvedWalletId))
        var ids: [String] = []
        for entry in devices where entry.vendor == .blockstream && entry.resolvedWalletId == walletId {
            let olderIds = HwKnownDeviceMatching.legacyJadeWalletIds(xpubs: entry.xpubs, walletId: walletId, keptWalletIds: nil)
            let fundingId = HwKnownDeviceMatching.jadeFundingWalletId(xpubs: entry.xpubs, vendor: .blockstream)
            for id in olderIds + [fundingId].compactMap({ $0 }) where !held.contains(id) && !ids.contains(id) {
                ids.append(id)
            }
        }
        return ids
    }

    /// Every vendor's stored entries, read fresh from the sessions, or the pushed snapshot when there
    /// are none.
    private var storedDevices: [HwKnownDevice] {
        guard trezorSession != nil || jadeSession != nil else { return knownDevices }
        return (trezorSession?.storedDevices ?? []) + (jadeSession?.storedDevices ?? [])
    }

    /// The vendor of the device holding `walletId`, which decides how it is reached and signed with,
    /// or Trezor when no stored entry holds it.
    func vendor(walletId: String) -> HwWalletVendor {
        entries(for: walletId).first?.vendor ?? .trezor
    }

    /// Whether `walletId` was added by QR code only. Such a wallet never connects: its device steps are QR
    /// codes the user scans with the device. A wallet also paired over Bluetooth uses that link.
    func isQrWallet(walletId: String) -> Bool {
        let entries = entries(for: walletId)
        return !entries.isEmpty && entries.allSatisfy(\.isQr)
    }

    /// How long reaching `walletId`'s device may take before the flow gives up.
    func reconnectTimeout(walletId: String) -> Double {
        switch vendor(walletId: walletId) {
        case .trezor: Self.trezorReconnectTimeout
        case .blockstream: Self.jadeReconnectTimeout
        }
    }

    /// Transport id to reach `walletId` with: the connected entry, else the most recently used one.
    private func transportDeviceId(for walletId: String) -> String? {
        // A QR entry has no link, so a wallet also paired over Bluetooth is reached there.
        let all = entries(for: walletId)
        let linked = all.filter { !$0.isQr }
        let entries = linked.isEmpty ? all : linked
        let connectedIds = [trezorSession?.connectedDeviceId, jadeSession?.connectedDeviceId].compactMap { $0 }
        if let connected = entries.first(where: { connectedIds.contains($0.id) }) {
            return connected.id
        }
        return entries.max(by: { $0.lastConnectedAt < $1.lastConnectedAt })?.id
    }

    private func requireTransportDeviceId(for walletId: String) throws -> String {
        guard let deviceId = transportDeviceId(for: walletId) else {
            throw AppError(message: "Unknown hardware wallet", debugMessage: "No paired device for wallet '\(walletId)'")
        }
        return deviceId
    }

    /// Fails unless the live session is provably `walletId`'s.
    ///
    /// A session reports no identity precisely when its accounts could not be read, which says
    /// nothing about which seed it holds — a device that opened a hidden wallet and then failed the
    /// read looks exactly like one that opened nothing. So an unresolved session is refused rather
    /// than tolerated, and the caller either reopens the wallet or reports that it is out of reach.
    ///
    /// Only the passphrase reopens a hidden wallet, so that is what a hidden target asks for. For any
    /// other wallet the device is simply not holding it, which no passphrase can fix.
    private func requireIdentity(of walletId: String) throws {
        let opened = trezorSession?.connectedWalletId
        guard opened != walletId else { return }
        guard !entries(for: walletId).contains(where: \.passphraseProtected) else {
            throw HwPassphraseError.required
        }
        throw AppError(
            message: "Reconnect Hardware Device",
            debugMessage: "The live session holds '\(opened ?? "no resolved wallet")', not '\(walletId)'"
        )
    }

    private func watchedWalletIds() -> Set<String> {
        Set(storedDevices.compactMap(\.resolvedWalletId))
    }

    /// Fails unless the live Jade session may sign for `walletId`. No session passes, since core then
    /// reports it as not connected and the signer reconnects. A session whose accounts could not be
    /// read reports no identity, so its entry has to belong to `walletId` instead.
    ///
    /// A foreground reconnect can replace the session between composing and signing, and a different
    /// Jade would be asked to sign inputs it holds no keys for.
    private func requireJadeSession(holding walletId: String) throws {
        guard let jadeSession, let connectedDeviceId = jadeSession.connectedDeviceId else { return }
        let holdsWallet = if let opened = jadeSession.connectedWalletId {
            opened == walletId
        } else {
            entries(for: walletId).contains { $0.id == connectedDeviceId }
        }
        guard !holdsWallet else { return }
        Logger.warn("A different hardware wallet is connected than the one holding '\(walletId)'", context: "HwWalletManager")
        throw HwWalletMismatchError()
    }

    /// Opens the passphrase (hidden) wallet of an already paired device and starts watching it as
    /// its own identity, returning its wallet id. The passphrase is bound to a fresh Trezor session
    /// and is never persisted; re-entering it is what makes the wallet reachable again. A Jade has no
    /// passphrase wallets, so it is refused as a device with passphrase protection turned off.
    func connectWithPassphrase(deviceId: String, passphrase: String) async throws -> String {
        try await withSessionLock {
            let isJade = jadeSession?.connectedDeviceId == deviceId
                || storedDevices.contains { $0.id == deviceId && $0.vendor == .blockstream }
            guard !isJade else { throw HwPassphraseError.protectionDisabled }
            await disconnectOtherVendor(.trezor)
            return try await connectWithPassphraseLocked(deviceId: deviceId, passphrase: passphrase)
        }
    }

    private func connectWithPassphraseLocked(deviceId: String, passphrase: String) async throws -> String {
        guard let session = trezorSession else {
            throw AppError(message: "Unavailable", debugMessage: "No device session to open a passphrase wallet with")
        }
        await waitForStaleSessionCleanup(deviceId: deviceId)
        // Absent features mean there is nothing to read the setting from — a session that dropped
        // between pairing and this call — which is a reconnect problem and not a device that refuses
        // hidden wallets.
        guard let features = session.connectedFeatures else {
            throw AppError(
                message: "Reconnect Hardware Device",
                debugMessage: "No live session on '\(deviceId)' to open a passphrase wallet with"
            )
        }
        // A device with passphrase protection turned off ignores the passphrase and simply reopens
        // the standard wallet, which would surface as "already added" and leave the user retyping a
        // passphrase that can never take effect. A device that does not report the setting at all is
        // treated the same way, since attempting the open would fail just as silently.
        guard features.passphraseProtection == true else {
            throw HwPassphraseError.protectionDisabled
        }

        let watchedBefore = watchedWalletIds()
        try await session.connectWithWalletMode(deviceId: deviceId, mode: .passphraseHost, passphrase: passphrase)
        guard let opened = session.connectedWalletId else {
            throw AppError(
                message: "Couldn't read the passphrase wallet",
                debugMessage: "No accounts resolved for the passphrase wallet on '\(deviceId)'"
            )
        }
        guard !watchedBefore.contains(opened) else { throw HwPassphraseError.alreadyAdded }
        return opened
    }

    /// Makes the device session belong to `walletId`, not merely to its transport. A device holds one
    /// identity open at a time, so a session opened for another wallet on the same device would
    /// otherwise be accepted and sign with the wrong seed. The standard wallet needs no secret to
    /// reopen; a passphrase wallet does, which the caller has to collect.
    func ensureConnected(walletId: String) async throws {
        try await withSessionLock {
            try await ensureConnectedLocked(walletId: walletId)
        }
    }

    private func ensureConnectedLocked(walletId: String) async throws {
        // Nothing to connect: every device step of a QR wallet is a QR code the user scans.
        if isQrWallet(walletId: walletId) {
            return
        }
        if vendor(walletId: walletId) == .blockstream {
            return try await ensureJadeConnected(walletId: walletId)
        }
        guard let session = trezorSession else {
            throw AppError(message: "Unavailable", debugMessage: "No device session for wallet '\(walletId)'")
        }
        let deviceId = try requireTransportDeviceId(for: walletId)
        await disconnectOtherVendor(.trezor)
        await waitForStaleSessionCleanup(deviceId: deviceId)
        try await session.ensureConnected(deviceId: deviceId)
        if session.connectedWalletId == walletId {
            return
        }

        Logger.info("Reopening '\(walletId)': the session is not provably this wallet's", context: "HwWalletManager")
        guard !entries(for: walletId).contains(where: \.passphraseProtected) else {
            throw HwPassphraseError.required
        }
        // A wallet that needs no secret can simply be reopened, including when the session reported
        // no identity at all — reopening is what makes it provable, and it re-reads the accounts that
        // failed to resolve in the first place.
        try await session.connectWithWalletMode(deviceId: deviceId, mode: .standard, passphrase: "")
        try requireIdentity(of: walletId)
    }

    /// A Jade holds a single wallet, so a live session that resolved to another one cannot be
    /// reopened for this wallet: the device itself is the wrong one.
    private func ensureJadeConnected(walletId: String) async throws {
        guard let jadeSession else {
            throw AppError(message: "Unavailable", debugMessage: "No Jade session for wallet '\(walletId)'")
        }
        let deviceId = try requireTransportDeviceId(for: walletId)
        await disconnectOtherVendor(.blockstream)
        await waitForStaleSessionCleanup(deviceId: deviceId)
        // A cancelled send schedules the cleanup awaited above, so it must stop here rather than dial.
        try Task.checkCancellation()
        try await jadeSession.ensureConnected(deviceId: deviceId)
        if let opened = jadeSession.connectedWalletId, opened != walletId {
            Logger.warn("Device '\(deviceId)' is not holding wallet '\(walletId)'", context: "HwWalletManager")
            throw HwWalletMismatchError()
        }
    }

    /// Whether reaching `walletId` needs the passphrase again. The device only holds one hidden
    /// wallet open at a time and forgets the passphrase with the session, so a passphrase wallet that
    /// is not the live session cannot be reconnected — or signed with — without it.
    func needsPassphrase(walletId: String) -> Bool {
        entries(for: walletId).contains(where: \.passphraseProtected) && trezorSession?.connectedWalletId != walletId
    }

    func disconnectStaleSession(walletId: String) async {
        guard !isQrWallet(walletId: walletId), let deviceId = transportDeviceId(for: walletId) else { return }
        if let cleanup = staleSessionCleanupTasks[deviceId] {
            await cleanup.value
            return
        }
        await performStaleSessionCleanup(deviceId: deviceId, vendor: vendor(walletId: walletId))
    }

    /// Starts timeout recovery without blocking the current UI operation. Any subsequent connect
    /// for the same physical device waits for this task before opening a new session.
    func scheduleStaleSessionCleanup(walletId: String) {
        guard !isQrWallet(walletId: walletId), let deviceId = transportDeviceId(for: walletId),
              staleSessionCleanupTasks[deviceId] == nil else { return }
        // Captured now: a removal landing before the task runs would leave nothing to read it from.
        let vendor = vendor(walletId: walletId)

        staleSessionCleanupTasks[deviceId] = Task { @MainActor [weak self] in
            guard let self else { return }
            await performStaleSessionCleanup(deviceId: deviceId, vendor: vendor)
            staleSessionCleanupTasks[deviceId] = nil
        }
    }

    private func waitForStaleSessionCleanup(deviceId: String) async {
        await staleSessionCleanupTasks[deviceId]?.value
    }

    private func performStaleSessionCleanup(deviceId: String, vendor: HwWalletVendor) async {
        switch vendor {
        case .trezor:
            await trezorSession?.disconnectStaleSession(deviceId: deviceId)
        case .blockstream:
            await jadeSession?.disconnectStaleSession(deviceId: deviceId)
        }
    }

    func isKnownBluetoothDevice(walletId: String) -> Bool {
        guard let deviceId = transportDeviceId(for: walletId) else { return false }
        switch vendor(walletId: walletId) {
        case .trezor:
            return trezorSession?.isKnownBluetoothDevice(deviceId: deviceId) ?? false
        case .blockstream:
            return jadeSession?.isKnownBluetoothDevice(deviceId: deviceId) ?? false
        }
    }

    func warmUpConnection(walletId: String) {
        // There is nothing to warm up for a hidden wallet whose session is gone: opening it needs the
        // passphrase, which a warm-up has no way to ask for, and connecting without one opens the
        // standard wallet instead — a session the user did not ask for, on the device the transfer is
        // about to need. The prompt reopens it properly a moment later.
        guard !needsPassphrase(walletId: walletId), !isQrWallet(walletId: walletId),
              let deviceId = transportDeviceId(for: walletId),
              staleSessionCleanupTasks[deviceId] == nil else { return }
        // Best effort only: taking the radio from the other vendor is left to an explicit connect.
        let vendor = vendor(walletId: walletId)
        guard !isOtherVendorActive(vendor) else { return }
        switch vendor {
        case .trezor:
            trezorSession?.warmUpConnection(deviceId: deviceId)
        case .blockstream:
            jadeSession?.warmUpConnection(deviceId: deviceId)
        }
    }

    /// Reopens a watched passphrase wallet for signing. A wrong passphrase is not rejected by the
    /// device — it silently derives a different wallet — so the reopened session is only accepted when
    /// its accounts resolve back to `walletId`; anything else is torn down again and reported as
    /// `HwPassphraseError.mismatch` rather than signing from the wrong wallet.
    func reconnectWithPassphrase(walletId: String, passphrase: String) async throws {
        try await withSessionLock {
            guard vendor(walletId: walletId) == .trezor else { throw HwPassphraseError.protectionDisabled }
            await disconnectOtherVendor(.trezor)
            try await reconnectWithPassphraseLocked(walletId: walletId, passphrase: passphrase)
        }
    }

    private func reconnectWithPassphraseLocked(walletId: String, passphrase: String) async throws {
        guard let session = trezorSession else {
            throw AppError(message: "Unavailable", debugMessage: "No device session for wallet '\(walletId)'")
        }
        let deviceId = try requireTransportDeviceId(for: walletId)
        await waitForStaleSessionCleanup(deviceId: deviceId)
        let watchedBefore = watchedWalletIds()
        // Not `ensureConnected`: the session this reopens is usually already gone, either because the
        // app restarted or because a wrong passphrase closed it.
        try await session.connectWithWalletMode(deviceId: deviceId, mode: .passphraseHost, passphrase: passphrase)

        let opened = session.connectedWalletId
        if opened == walletId {
            return
        }

        guard let opened else {
            // Not a mismatch: the session opened but its accounts could not be read, so nothing is
            // known about which wallet it holds. Reporting a wrong passphrase would send the user to
            // re-enter one that may well have been right.
            await session.disconnectStaleSession(deviceId: deviceId)
            throw AppError(
                message: "Couldn't read the passphrase wallet",
                debugMessage: "No accounts resolved for the wallet reopened on '\(deviceId)'"
            )
        }

        Logger.warn("Rejected hardware session for '\(walletId)': opened wallet '\(opened)'", context: "HwWalletManager")
        // Reading the accounts of the wrong wallet already stored it; a mistyped passphrase must not
        // leave a stray watch-only wallet behind.
        if !watchedBefore.contains(opened) {
            // The wallet is a real one the user owns, and reading its accounts already stored it —
            // consuming any name restored for it into the entry about to be forgotten. Keeping its
            // data puts that name back where re-pairing will find it. Failing here must not replace
            // the mismatch the caller is waiting for.
            try? await removeWallet(walletId: opened, keepBackupData: true)
        }
        await session.disconnectStaleSession(deviceId: deviceId)
        throw HwPassphraseError.mismatch
    }

    // MARK: - Vendor sessions

    /// Runs `operation` with the radio to `vendor` alone, releasing the other vendor's session first.
    /// Pairing goes through here, so it queues behind the other session operations.
    func withVendorSession<T>(_ vendor: HwWalletVendor, _ operation: @MainActor () async throws -> T) async throws -> T {
        try await withSessionLock {
            await disconnectOtherVendor(vendor)
            // Releasing the other vendor can take seconds, and a cancel landing then must not dial.
            try Task.checkCancellation()
            return try await operation()
        }
    }

    /// Silently reconnects the most relevant paired device after the app returns to the foreground.
    /// Best effort: failures are logged by the vendor managers.
    func reconnectOnForeground() async {
        try? await withSessionLock {
            let target = preferredReconnectVendor()
            await disconnectOtherVendor(target)
            switch target {
            case .trezor:
                // Started rather than awaited so a scan for a Trezor that is not around does not hold
                // the lock. It reads as active before the lock is released, so the next operation
                // releases it instead of dialling alongside it.
                trezorSession?.startAutoReconnect()
            case .blockstream:
                jadeSession?.startAutoReconnect()
            }
        }
    }

    /// Starts a silent Jade reconnect once Bluetooth is back on, when a Jade is paired, the Trezor is
    /// idle and the app is in the foreground.
    func onJadeBluetoothRestored() {
        guard isAppActive, let jadeSession, !jadeSession.storedDevices.isEmpty, !isOtherVendorActive(.blockstream) else { return }
        jadeSession.startAutoReconnect()
    }

    func onAppBackgrounded() {
        isAppActive = false
        jadeSession?.onAppBackgrounded()
    }

    func onAppBecameActive() {
        isAppActive = true
        jadeSession?.onAppBecameActive()
    }

    func resetForWipe() async {
        // First, so a hung Bluetooth teardown cannot leave a QR step open.
        HwQrSigner.shared.cancel()
        await trezorSession?.resetForWipe()
        await jadeSession?.resetForWipe()
        // The push of the forgotten devices still deletes their wallets, which must write nothing back after the wipe.
        keptBackupMetadata = [:]
        await persistQueue.drainAll()
        // Nor may a move of a Jade's kept tags still running.
        await keptTagMoves.drainAll()
    }

    /// The vendor a foreground reconnect targets: the one already connected, else the one whose
    /// Bluetooth entry was used most recently. Read from the saved entries, because on a cold launch
    /// this runs before the vendor managers have loaded theirs.
    private func preferredReconnectVendor() -> HwWalletVendor {
        if trezorSession?.connectedDeviceId != nil {
            return .trezor
        }
        if jadeSession?.connectedDeviceId != nil {
            return .blockstream
        }
        return HwKnownDeviceStorage.loadAll()
            .filter { $0.transportType == "bluetooth" }
            .max { $0.lastConnectedAt < $1.lastConnectedAt }?
            .vendor ?? .trezor
    }

    private func isOtherVendorActive(_ vendor: HwWalletVendor) -> Bool {
        switch vendor {
        case .trezor: jadeSession?.isSessionActive == true
        case .blockstream: trezorSession?.isSessionActive == true
        }
    }

    /// Releases the other vendor's session so the radio and core belong to `vendor` alone. A release
    /// cannot fail from here: each vendor drops its session state even when closing the device
    /// fails, so the operation carries on regardless.
    private func disconnectOtherVendor(_ vendor: HwWalletVendor) async {
        guard isOtherVendorActive(vendor) else { return }
        switch vendor {
        case .trezor:
            await jadeSession?.releaseSession()
        case .blockstream:
            await trezorSession?.releaseSession()
        }
    }

    private func withSessionLock<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        await acquireSessionLock()
        defer { releaseSessionLock() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquireSessionLock() async {
        guard isSessionOperationActive else {
            isSessionOperationActive = true
            return
        }

        await withCheckedContinuation { continuation in
            sessionOperationWaiters.append(continuation)
        }
    }

    private func releaseSessionLock() {
        guard !sessionOperationWaiters.isEmpty else {
            isSessionOperationActive = false
            return
        }

        sessionOperationWaiters.removeFirst().resume()
    }

    // MARK: - Watcher orchestration

    /// Reconcile watchers in response to a settings change, but only when the monitored address
    /// types or the Electrum URL actually changed — `settingsPublisher` fires for every setting
    /// (theme, currency, …), and a full `syncWatchers()` re-derives each device's wallet id over
    /// the FFI, so we skip the work when nothing watcher-relevant moved.
    func reconcileForSettingsChange() {
        let monitored = monitoredTypesProvider()
        let electrumUrl = electrumUrlProvider()
        guard monitored != lastSyncedMonitored || electrumUrl != lastSyncedElectrumUrl else { return }
        lastSyncedMonitored = monitored
        lastSyncedElectrumUrl = electrumUrl
        syncWatchers()
    }

    func syncWatchers() {
        let specs = desiredWatcherSpecs()
        let desiredIds = Set(specs.map(\.watcherId))

        for spec in specs {
            // A start is already in flight for this watcher; skip so we don't launch a duplicate.
            // The next sync after it completes reconciles any electrum-url change.
            if pendingWatcherStarts.contains(spec.watcherId) {
                continue
            }
            let isActive = activeWatchers.contains(spec.watcherId)
            if isActive, activeWatcherSources[spec.watcherId] == spec.source {
                continue
            }
            if isActive, !stopActiveWatcher(spec.watcherId) {
                continue
            }
            startWatcher(spec)
        }

        // A failed stop stays active so the next sync retries it; dropping it here would leave the
        // orphaned watcher feeding watcherData as a ghost balance.
        for staleId in activeWatchers.subtracting(desiredIds) {
            _ = stopActiveWatcher(staleId)
        }

        // Stopping a stale watcher clears its cached balance/activities; recompute so the published
        // totals reflect it immediately (a started watcher recomputes again on its first event).
        recomputeDerivedState()
    }

    /// Build the watcher specs the current device/settings snapshot wants running: one per
    /// (wallet identity, monitored address type). Deduped by watcher id, which is what collapses the
    /// same wallet stored more than once into a single watcher. Entries without xpubs are skipped.
    private func desiredWatcherSpecs() -> [WatcherSpec] {
        let monitored = monitoredTypesProvider()
        let electrumUrl = electrumUrlProvider()

        var seen = Set<String>()
        var specs: [WatcherSpec] = []
        // A wallet's watcher takes its key from the first entry holding that address type. Entries the device
        // itself reported come first, so a key read from a QR code never stands in for the one it gave.
        let wiredFirst = knownDevices.filter { !$0.isQr } + knownDevices.filter(\.isQr)
        for device in wiredFirst {
            guard let walletId = resolvedWalletId(for: device) else { continue }
            for (addressType, xpub) in device.xpubs where monitored.contains(addressType) {
                let spec = WatcherSpec(walletId: walletId, addressType: addressType, xpub: xpub, electrumUrl: electrumUrl)
                guard seen.insert(spec.watcherId).inserted else { continue }
                specs.append(spec)
            }
        }
        return specs
    }

    /// Identity for deduping watchers across devices that share an (addressType, xpub). Uses a
    /// control-character separator that can't appear in either component.
    private func dedupKey(addressType: String, xpub: String) -> String {
        "\(addressType)\u{1}\(xpub)"
    }

    /// The wallet identity a stored entry belongs to: the id it was saved with, or one derived from
    /// its xpubs for entries written before the id was persisted. Returns nil when neither is
    /// available (no captured xpubs), so callers skip the entry.
    private func resolvedWalletId(for device: HwKnownDevice) -> String? {
        if let walletId = device.walletId, !walletId.isEmpty {
            return walletId
        }
        return walletId(for: device.xpubs, vendor: device.vendor)
    }

    /// Derive (and memoize) the wallet id for a device's xpubs in its vendor's namespace. Returns nil
    /// when derivation fails (e.g. no captured xpubs, as `HwWalletId.derive` throws on empty), so
    /// callers skip the device.
    private func walletId(for xpubs: [String: String], vendor: HwWalletVendor) -> String? {
        let cacheKey = walletIdCacheKey(xpubs: xpubs, vendor: vendor)
        if let cached = walletIdCache[cacheKey] {
            return cached
        }
        guard let derived = try? HwWalletId.derive(xpubs: xpubs, vendor: vendor) else { return nil }
        walletIdCache[cacheKey] = derived
        return derived
    }

    private func walletIdCacheKey(xpubs: [String: String], vendor: HwWalletVendor) -> String {
        "\(vendor.deviceType)\u{1e}\(xpubsSignature(xpubs))"
    }

    private func xpubsSignature(_ xpubs: [String: String]) -> String {
        xpubs.sorted { $0.key < $1.key }
            .map { dedupKey(addressType: $0.key, xpub: $0.value) }
            .joined(separator: "\u{1f}")
    }

    /// Drop cache entries for devices no longer in the snapshot, so the caches stay bounded to
    /// live devices.
    private func pruneCaches() {
        let liveCacheKeys = Set(
            knownDevices.filter { !$0.xpubs.isEmpty }.map { walletIdCacheKey(xpubs: $0.xpubs, vendor: $0.vendor) }
        )
        walletIdCache = walletIdCache.filter { liveCacheKeys.contains($0.key) }
        lastPersisted = lastPersisted.filter { hwWalletIds.contains($0.key) }
    }

    private func startWatcher(_ spec: WatcherSpec) {
        guard let addressType = AddressScriptType.from(string: spec.addressType) else { return }
        let network = networkProvider()
        let params = WatcherParams(
            watcherId: spec.watcherId,
            walletId: spec.walletId,
            extendedKey: spec.xpub,
            electrumUrl: spec.electrumUrl,
            network: network.coreNetwork,
            accountType: addressType.accountType,
            gapLimit: Constants.defaultGapLimit
        )
        // A replaced key restarts its watcher under the same id: a callback the old one already queued is dropped.
        weak var current: TrezorEventListener?
        let listener = TrezorEventListener { [weak self] id, event in
            guard let self, let current, listeners[id] === current else { return }
            handleWatcherEvent(watcherId: id, event: event)
        }
        current = listener
        listeners[spec.watcherId] = listener
        pendingWatcherStarts.insert(spec.watcherId)

        Task { @MainActor in
            do {
                try await watcherService.startWatcher(params: params, listener: listener)
                pendingWatcherStarts.remove(spec.watcherId)
                activeWatchers.insert(spec.watcherId)
                activeWatcherSources[spec.watcherId] = spec.source
                retryingWatcherStarts.remove(spec.watcherId)
                syncWatchers()
            } catch {
                pendingWatcherStarts.remove(spec.watcherId)
                listeners[spec.watcherId] = nil
                Logger.warn("Retrying hardware watcher '\(spec.watcherId)' after start failure: \(error)")
                scheduleWatcherStartRetry(spec.watcherId)
            }
        }
    }

    @discardableResult
    private func stopActiveWatcher(_ watcherId: String) -> Bool {
        do {
            try watcherService.stopWatcher(watcherId: watcherId)
            activeWatchers.remove(watcherId)
            activeWatcherSources[watcherId] = nil
            watcherData[watcherId] = nil
            listeners[watcherId] = nil
            return true
        } catch {
            return false
        }
    }

    private func scheduleWatcherStartRetry(_ watcherId: String) {
        guard retryingWatcherStarts.insert(watcherId).inserted else { return }
        Task { @MainActor in
            try? await Task.sleep(for: Constants.watcherStartRetryDelay)
            retryingWatcherStarts.remove(watcherId)
            syncWatchers()
        }
    }

    // MARK: - Watcher events

    /// Update aggregated state from a watcher event. The first event after a watcher starts
    /// delivers the full history (baseline); only later inbound txs are surfaced as received.
    /// Core builds the persistence-ready activities; the manager stores, aggregates, and scopes
    /// them to the wallet.
    func handleWatcherEvent(watcherId: String, event: WatcherEvent) {
        guard case let .transactionsChanged(
                  activities,
                  transactionDetails,
                  balance,
                  _,
                  _,
                  _,
                  nextUnusedExternalAddress
              ) = event,
              let addressType = AddressScriptType.from(string: addressType(fromWatcherId: watcherId))
        else { return }
        let walletId = walletId(fromWatcherId: watcherId)
        let previous = watcherData[watcherId]
        watcherData[watcherId] = HwWatcherData(
            walletId: walletId,
            balanceSats: balance.total,
            activities: activities,
            transactionDetails: transactionDetails,
            receiveAddress: HwReceiveAddress(
                address: nextUnusedExternalAddress.address,
                path: nextUnusedExternalAddress.path,
                addressType: addressType
            )
        )
        let groups = deviceGroups()
        recomputeDerivedState(groups: groups)
        persistGroupSnapshot(forWallet: walletId, groups: groups)
        emitReceivedTxs(previous: previous, activities: activities)
        markRetainedSendObserved(walletId: walletId, activities: activities)
    }

    /// A failed write leaves the record unmarked, which is the safe side: the next watcher event tries again.
    private func markRetainedSendObserved(walletId: String, activities: [Activity]) {
        let txIds = Array(onchainTxIds(in: activities, existingOnly: true))
        persistQueue.enqueue(walletId: walletId) { [retainedSends] in
            do {
                try await retainedSends.markObserved(walletId: walletId, txIds: txIds)
            } catch {
                Logger.error("Failed to mark observed send of HW wallet '\(walletId)': \(error)", context: "HwWalletManager")
            }
        }
    }

    private func emitReceivedTxs(previous: HwWatcherData?, activities: [Activity]) {
        guard let previous else { return }
        let knownTxIds = onchainTxIds(in: previous.activities)
        for activity in activities {
            guard case let .onchain(onchain) = activity, onchain.txType == .received, !knownTxIds.contains(onchain.txId),
                  emittedReceivedTxIds.insert(onchain.txId).inserted else { continue }
            receivedTxPublisher.send(HwWalletReceivedTx(txid: onchain.txId, sats: onchain.value))
        }
    }

    private func onchainTxIds(in activities: [Activity], existingOnly: Bool = false) -> Set<String> {
        Set(activities.compactMap { activity in
            guard case let .onchain(onchain) = activity, !existingOnly || onchain.doesExist else { return nil }
            return onchain.txId
        })
    }

    // MARK: - Persistence

    private func persistGroupSnapshot(forWallet walletId: String, groups: [DeviceGroup]? = nil) {
        let groups = groups ?? deviceGroups()
        guard let group = groups.first(where: { $0.walletId == walletId }) else { return }

        let missing = missingWatcherIds(for: group)
        let snapshot = mergedSnapshot(for: group, isComplete: missing.isEmpty)
        // Skip the core write + activity-list reload when nothing meaningful changed for this group.
        let cacheKey = snapshotCacheKey(for: snapshot)
        guard lastPersisted[group.walletId] != cacheKey else { return }
        lastPersisted[group.walletId] = cacheKey

        if !missing.isEmpty {
            Logger.debug(
                "Partial HW snapshot for '\(group.walletId)': deletions deferred until \(missing.sorted()) report",
                context: "HwWalletManager"
            )
        }
        persist(snapshot)
    }

    private func persist(_ snapshot: HwWalletSnapshot) {
        let cacheKey = snapshotCacheKey(for: snapshot)
        persistQueue.enqueue(walletId: snapshot.walletId) { [weak self] in
            guard let self else { return }
            do {
                try await persistSnapshot(snapshot)
            } catch {
                // `persistGroupSnapshot` recorded this snapshot as persisted before the write was
                // queued, so leaving the entry in place would dedupe away every identical retry and
                // strand the wallet — including a complete snapshot's pending deletions.
                invalidatePersistCache(walletId: snapshot.walletId, ifStill: cacheKey)
                Logger.error("Failed to persist HW snapshot for '\(snapshot.walletId)': \(error)", context: "HwWalletManager")
            }
        }
    }

    /// - Parameter keptContacts: what stays of its payments' contacts when the user removes the wallet; nil for a cleanup,
    /// which leaves those kept as they are.
    private func delete(walletId: String, keptContacts: [String: String]? = nil) {
        persistQueue.enqueue(walletId: walletId) { [weak self] in
            guard let self else { return }
            do {
                // Written before the payments go, so an app that ends in between loses none.
                if let keptContacts {
                    try await replacePaymentContacts(walletId, keptContacts)
                }
                try await deleteActivities(walletId)
            } catch {
                Logger.error("Failed to delete activities for HW wallet '\(walletId)': \(error)", context: "HwWalletManager")
            }
            await restoreKeptMetadata(walletId: walletId)
        }
    }

    /// Re-apply the tag metadata a removal asked to keep, as the tail of the delete that took it.
    /// Core drops a wallet's pre-activity metadata along with its activities whether or not any
    /// matched, so this belongs to every delete of the wallet rather than to the removal alone — a
    /// later cleanup pass then repairs itself instead of destroying the kept rows. Core re-attaches
    /// them once a watcher recreates the activities, so re-pairing the device brings the tags back.
    private func restoreKeptMetadata(walletId: String) async {
        guard let kept = keptBackupMetadata[walletId], !kept.isEmpty else { return }
        do {
            try await writeTagMetadata(kept)
        } catch {
            // The activities are already gone and the watchers already stopped, so there is nothing
            // to roll back to and reporting a failed removal would be false. The tags are lost.
            Logger.error("Failed to keep tag metadata of HW wallet '\(walletId)': \(error)", context: "HwWalletManager")
        }
    }

    /// Drop a failed write's dedupe entry so an identical watcher snapshot retries instead of being
    /// skipped. Only when a later snapshot has not already replaced it: that one supersedes this
    /// failure, so clearing its key would just force a redundant re-write.
    private func invalidatePersistCache(walletId: String, ifStill cacheKey: HwWalletSnapshot) {
        guard lastPersisted[walletId] == cacheKey else { return }
        lastPersisted[walletId] = nil
    }

    /// Await every queued write. Test seam — assertions on persisted state would otherwise race the
    /// per-wallet chain.
    func drainPendingPersists() async {
        await persistQueue.drainAll()
    }

    /// Watcher ids the current device/settings snapshot wants for this group that have not reported
    /// yet. Non-empty means a merged snapshot covers only part of the wallet, so it must not prune:
    /// deleting a row the silent watcher owns would take its tags with it (core cascades the delete
    /// into `activity_tags`, and hardware tags are left out of the backup payload).
    ///
    /// Deliberately `desiredWatcherSpecs()` and not `activeWatchers`: on cold start the sibling
    /// watcher is still mid-`startWatcher`, and a not-yet-active watcher still owns stored rows.
    /// A watcher that never manages to start therefore suspends pruning for its wallet — a lingering
    /// replaced row is cosmetic and self-heals on the first successful sync, which is the cheaper
    /// failure than destroying tags.
    private func missingWatcherIds(for group: DeviceGroup) -> Set<String> {
        Set(desiredWatcherSpecs().lazy.filter { $0.walletId == group.walletId }.map(\.watcherId))
            .subtracting(watcherData.keys)
    }

    /// An unconfirmed activity's timestamp is "now" from the watcher's perspective, so it ticks on
    /// every poll even when nothing about the transaction changed. Zeroing it keeps a mempool
    /// transaction from re-writing the whole group to core on each event.
    private func snapshotCacheKey(for snapshot: HwWalletSnapshot) -> HwWalletSnapshot {
        HwWalletSnapshot(
            walletId: snapshot.walletId,
            activities: snapshot.activities.map { activity in
                guard case var .onchain(onchain) = activity, !onchain.confirmed else { return activity }
                onchain.timestamp = 0
                return .onchain(onchain)
            },
            transactionDetails: snapshot.transactionDetails,
            isComplete: snapshot.isComplete
        )
    }

    /// Aggregate what core emitted across a device-group's watchers, scoping each activity and
    /// transaction-details row to the group's wallet id and deduping (so the same tx seen by two
    /// address-type watchers persists once). Watchers are walked in sorted `watcherId` order and the
    /// results are sorted by id, so a tx observed by multiple address-type watchers (which can carry
    /// different wallet-perspective directions) resolves to a deterministic winner — the
    /// highest-ordered watcherId — rather than depending on dictionary iteration order.
    private func mergedSnapshot(for group: DeviceGroup, isComplete: Bool) -> HwWalletSnapshot {
        let watchers = watcherData
            .filter { $0.value.walletId == group.walletId }
            .sorted { $0.key < $1.key }
            .map(\.value)

        var activitiesById: [String: Activity] = [:]
        for activity in watchers.flatMap(\.activities) {
            let scoped = scopedToWallet(activity, walletId: group.walletId)
            activitiesById[scoped.activityId] = scoped
        }

        var detailsByTxId: [String: TransactionDetails] = [:]
        for var details in watchers.flatMap(\.transactionDetails) {
            details.walletId = group.walletId
            detailsByTxId[details.txId] = details
        }

        return HwWalletSnapshot(
            walletId: group.walletId,
            activities: activitiesById.values.sorted { $0.activityId < $1.activityId },
            transactionDetails: detailsByTxId.values.sorted { $0.txId < $1.txId },
            isComplete: isComplete
        )
    }

    private func scopedToWallet(_ activity: Activity, walletId: String) -> Activity {
        switch activity {
        case var .onchain(onchain):
            onchain.walletId = walletId
            return .onchain(onchain)
        case var .lightning(lightning):
            lightning.walletId = walletId
            return .lightning(lightning)
        }
    }

    // MARK: - Aggregation

    private func recomputeDerivedState(groups: [DeviceGroup]? = nil) {
        let groups = groups ?? deviceGroups()
        let plannedWatchers = Dictionary(grouping: desiredWatcherSpecs().map(\.watcherId), by: walletId(fromWatcherId:))

        wallets = groups.map { group in
            let connectedDevice = group.devices.first { $0.id == connectedDeviceId }
            let device = connectedDevice ?? group.representative
            let walletWatchers = watcherData.values.filter { $0.walletId == group.walletId }
            return HwWallet(
                id: group.walletId,
                walletId: group.walletId,
                name: device.displayName,
                model: device.model,
                // A device holding several passphrase wallets only has a session for one of them,
                // and only that identity can sign; mark the others disconnected. A session opened
                // before its identity was resolved reports none and stays inclusive.
                isConnected: connectedDevice != nil && (connectedWalletId == nil || connectedWalletId == group.walletId),
                balanceSats: walletWatchers.reduce(UInt64(0)) { $0.saturatingAdd($1.balanceSats) },
                fundingBalanceSats: fundingBalance(group: group, addressType: hwFundingDefaultAddressType),
                deviceIds: group.ids,
                passphraseProtected: group.devices.contains { $0.passphraseProtected },
                vendor: device.vendor,
                isQr: group.devices.allSatisfy(\.isQr),
                // Every account it watches has reported: an empty account reporting first says nothing of the others.
                isBalanceLoaded: (plannedWatchers[group.walletId] ?? []).allSatisfy { watcherData[$0] != nil }
            )
        }

        totalSats = wallets.reduce(UInt64(0)) { $0.saturatingAdd($1.balanceSats) }
        hwWalletIds = Set(groups.map(\.walletId))
    }

    /// Group stored entries by wallet identity, preserving first-seen order. A passphrase wallet
    /// derives different xpubs from its device's standard wallet, so it groups on its own. Entries
    /// without captured xpubs are skipped.
    private func deviceGroups() -> [DeviceGroup] {
        var order: [String] = []
        var grouped: [String: [HwKnownDevice]] = [:]
        for device in knownDevices where !device.xpubs.isEmpty {
            guard let walletId = resolvedWalletId(for: device) else { continue }
            if grouped[walletId] == nil {
                order.append(walletId)
            }
            grouped[walletId, default: []].append(device)
        }
        return order.compactMap { walletId in
            guard let devices = grouped[walletId] else { return nil }
            return DeviceGroup(walletId: walletId, devices: devices)
        }
    }

    // MARK: - Funding (transfer to spending)

    /// The watch-only balance available to fund a transfer to spending from `walletId`, sourced from
    /// the given address-type account only (v1: native segwit). Does not require a connected device.
    func fundingBalance(walletId: String, addressType: AddressScriptType = hwFundingDefaultAddressType) -> UInt64 {
        watcherData
            .filter { $0.value.walletId == walletId && self.addressType(fromWatcherId: $0.key) == addressType.stringValue }
            .reduce(UInt64(0)) { $0.saturatingAdd($1.value.balanceSats) }
    }

    /// Changes whenever the funding account's coins can have changed: any transaction added, replaced
    /// or dropped, or a balance change. A compose result for the account stays valid only while this
    /// is unchanged; the balance alone can return to the same total over different coins.
    func fundingStateFingerprint(walletId: String, addressType: AddressScriptType = hwFundingDefaultAddressType) -> Int {
        var hasher = Hasher()
        let funding = watcherData
            .filter { $0.value.walletId == walletId && self.addressType(fromWatcherId: $0.key) == addressType.stringValue }
            .map(\.value)
        hasher.combine(funding.reduce(UInt64(0)) { $0.saturatingAdd($1.balanceSats) })
        for txId in funding.flatMap({ $0.transactionDetails.map(\.txId) }).sorted() {
            hasher.combine(txId)
        }
        return hasher.finalize()
    }

    private func fundingBalance(group: DeviceGroup, addressType: AddressScriptType) -> UInt64 {
        fundingBalance(walletId: group.walletId, addressType: addressType)
    }

    /// Resolve the funding account (xpub + watch-only balance) for a paired wallet. Does not require
    /// a connected device — the xpub is read from the stored entry and the balance from the running
    /// watchers. On a device holding several wallets, the entry that actually carries the requested
    /// account wins.
    func getFundingAccount(
        walletId: String,
        addressType: AddressScriptType = hwFundingDefaultAddressType
    ) throws -> HwFundingAccount {
        let entries = knownDevices.filter { $0.resolvedWalletId == walletId }
        guard !entries.isEmpty else {
            throw AppError(message: "Unknown hardware wallet", debugMessage: "No known wallet '\(walletId)'")
        }
        guard let xpub = entries.compactMap({ $0.xpubs[addressType.stringValue] }).first else {
            throw AppError(
                message: "Missing account",
                debugMessage: "Wallet '\(walletId)' has no '\(addressType.stringValue)' account xpub"
            )
        }
        return HwFundingAccount(
            xpub: xpub,
            addressType: addressType,
            balanceSats: fundingBalance(walletId: walletId, addressType: addressType)
        )
    }

    nonisolated static func persistedFundingAccount(walletId: String) throws -> HwFundingAccount {
        let entries = HwKnownDeviceStorage.loadAll(walletId: walletId)
        guard let xpub = entries.compactMap({ $0.xpubs[hwFundingDefaultAddressType.stringValue] }).first else {
            throw AppError(message: "Hardware wallet unavailable", debugMessage: "No stored xpub for wallet \(walletId)")
        }
        return HwFundingAccount(xpub: xpub, addressType: hwFundingDefaultAddressType, balanceSats: 0)
    }

    func watcherReceiveAddress(
        walletId: String,
        addressType: AddressScriptType = hwFundingDefaultAddressType
    ) -> HwReceiveAddress? {
        let watcherId = "\(walletId)\(Constants.watcherIdSeparator)\(addressType.stringValue)"
        return watcherData[watcherId]?.receiveAddress
    }

    /// Resolves the next unused external address from watcher state, falling back to an account scan.
    func getReceiveAddress(
        walletId: String,
        addressType: AddressScriptType = hwFundingDefaultAddressType
    ) async throws -> HwReceiveAddress {
        if let address = watcherReceiveAddress(walletId: walletId, addressType: addressType) {
            return address
        }
        let account = try getFundingAccount(walletId: walletId, addressType: addressType)
        let info = try await accountInfoProvider(
            account.xpub,
            electrumUrlProvider(),
            networkProvider(),
            Constants.defaultGapLimit,
            account.accountType
        )
        guard let unused = info.account.addresses.unused.first else {
            throw AppError(
                message: t("hardware__receive_address_error"),
                debugMessage: "No unused external address returned for wallet '\(walletId)'"
            )
        }
        let scannedAddress = HwReceiveAddress(address: unused.address, path: unused.path, addressType: addressType)
        return watcherReceiveAddress(walletId: walletId, addressType: addressType) ?? scannedAddress
    }

    /// Displays the exact address currently shown by Bitkit on the device and rejects a mismatch.
    func verifyReceiveAddress(walletId: String, receiveAddress: HwReceiveAddress) async throws {
        if isQrWallet(walletId: walletId) {
            // The device searches its own accounts for a scanned address and confirms on its screen.
            return try await HwQrSigner.shared.showAddress(receiveAddress.address)
        }
        if vendor(walletId: walletId) == .blockstream {
            return try await verifyJadeReceiveAddress(walletId: walletId, receiveAddress: receiveAddress)
        }
        try await ensureConnected(walletId: walletId)

        let response: TrezorAddressResponse
        do {
            response = try await readAddressOnDevice(receiveAddress)
        } catch {
            guard error.isTrezorSessionFailure() else { throw error }
            await disconnectStaleSession(walletId: walletId)
            try await ensureConnected(walletId: walletId)
            do {
                response = try await readAddressOnDevice(receiveAddress)
            } catch {
                if error.isTrezorSessionFailure() {
                    await disconnectStaleSession(walletId: walletId)
                }
                throw error
            }
        }

        guard response.address == receiveAddress.address else {
            throw AppError(
                message: t("hardware__verify_address_error"),
                debugMessage: "Trezor returned '\(response.address)' for '\(receiveAddress.path)', expected '\(receiveAddress.address)'"
            )
        }
    }

    /// A Jade compares on the device itself: it shows the address and answers with a mismatch error.
    private func verifyJadeReceiveAddress(walletId: String, receiveAddress: HwReceiveAddress) async throws {
        guard let jadeSession else {
            throw AppError(message: "Unavailable", debugMessage: "No Jade session for wallet '\(walletId)'")
        }
        func verifyOnDevice() async throws {
            try await jadeSession.verifyAddress(
                addressType: receiveAddress.addressType,
                derivationPath: receiveAddress.path,
                expectedAddress: receiveAddress.address
            )
        }

        do {
            try await ensureConnected(walletId: walletId)
            do {
                try await verifyOnDevice()
            } catch {
                guard error.isHwSessionFailure() else { throw error }
                await disconnectStaleSession(walletId: walletId)
                try await ensureConnected(walletId: walletId)
                try Task.checkCancellation()
                do {
                    try await verifyOnDevice()
                } catch {
                    if error.isHwSessionFailure() {
                        await disconnectStaleSession(walletId: walletId)
                    }
                    throw error
                }
            }
        } catch {
            guard case let .AddressMismatch(_, returned)? = error.underlyingJadeError else { throw error }
            throw AppError(
                message: t("hardware__verify_address_error"),
                debugMessage: "Jade returned '\(returned)' for '\(receiveAddress.path)', expected '\(receiveAddress.address)'"
            )
        }
    }

    private func readAddressOnDevice(_ receiveAddress: HwReceiveAddress) async throws -> TrezorAddressResponse {
        try await addressProvider(
            TrezorGetAddressParams(
                path: receiveAddress.path,
                coin: networkProvider(),
                showOnTrezor: true,
                scriptType: receiveAddress.addressType.trezorScriptType
            )
        )
    }

    /// The exact amount spendable from the funding account after the real coin-selection mining fee,
    /// computed offline via a `sendMax` compose. No connected device is needed — `fingerprint` is only
    /// required for signing — so this mirrors the software wallet's max-sendable estimate.
    /// `destinationAddress` is a fee-estimation destination only (never broadcast).
    func maxSpendableFunding(
        walletId: String,
        destinationAddress: String,
        satsPerVByte: UInt64,
        addressType: AddressScriptType = hwFundingDefaultAddressType
    ) async throws -> UInt64 {
        let account = try getFundingAccount(walletId: walletId, addressType: addressType)
        let params = ComposeParams(
            wallet: WalletParams(
                extendedKey: account.xpub,
                electrumUrl: electrumUrlProvider(),
                fingerprint: nil,
                network: networkProvider().coreNetwork,
                accountType: account.accountType
            ),
            outputs: [.sendMax(address: destinationAddress)],
            feeRates: [Float(satsPerVByte)],
            coinSelection: .branchAndBound
        )
        let results = try await composeProvider(params)
        for result in results {
            if case let .success(_, fee, _, totalSpent) = result {
                return totalSpent > fee ? totalSpent - fee : 0
            }
        }
        let composeError: String? = results.compactMap {
            if case let .error(error) = $0 {
                return error
            } else {
                return nil
            }
        }.first
        throw AppError(
            message: "Failed to estimate hardware funding amount",
            debugMessage: composeError ?? "No successful compose result"
        )
    }

    /// Compose the exact on-chain funding payment before prompting for the on-device signature.
    /// Requires the device to be connected (the fingerprint drives the PSBT derivation paths); the
    /// caller must ensure a Trezor is connected first (via `ensureConnected`). A Jade is connected
    /// here, since its fingerprint is read from the live session; a QR wallet uses the stored one.
    func composeFundingTransaction(
        walletId: String,
        address: String,
        sats: UInt64,
        satsPerVByte: UInt64,
        addressType: AddressScriptType = hwFundingDefaultAddressType
    ) async throws -> HwFundingTransaction {
        let fingerprint = try await signingFingerprint(walletId: walletId)
        return try await composeFundingTransactionInternal(
            walletId: walletId,
            address: address,
            sats: sats,
            satsPerVByte: satsPerVByte,
            fingerprint: fingerprint,
            addressType: addressType
        )
    }

    private func signingFingerprint(walletId: String) async throws -> String {
        guard vendor(walletId: walletId) == .blockstream else {
            return try await TrezorService.shared.getDeviceFingerprint()
        }
        if let fingerprint = try qrMasterFingerprint(walletId: walletId) {
            return fingerprint
        }
        guard let jadeSession else {
            throw AppError(message: "Unavailable", debugMessage: "No Jade session for wallet '\(walletId)'")
        }
        // Without the key origins this carries, the Jade finds nothing of its own to sign.
        try await ensureConnected(walletId: walletId)
        do {
            return try await jadeSession.masterFingerprint()
        } catch {
            // Core keeps a failed link marked connected, so release it or every retry reuses it.
            if error.isJadeSessionFailure() {
                await disconnectStaleSession(walletId: walletId)
            }
            throw error
        }
    }

    /// The root fingerprint a QR wallet's export carried; nil for a wallet that connects.
    private func qrMasterFingerprint(walletId: String) throws -> String? {
        guard isQrWallet(walletId: walletId) else { return nil }
        guard let fingerprint = entries(for: walletId).lazy.compactMap(\.masterFingerprint).first else {
            throw AppError(message: "Unavailable", debugMessage: "QR wallet '\(walletId)' has no master fingerprint")
        }
        return fingerprint
    }

    /// Offline coin-selection for the exact funding amount; returns the mining fee only.
    func estimateOfflineFundingMiningFee(
        walletId: String,
        address: String,
        sats: UInt64,
        satsPerVByte: UInt64,
        addressType: AddressScriptType = hwFundingDefaultAddressType
    ) async throws -> UInt64 {
        let funding = try await composeFundingTransactionInternal(
            walletId: walletId,
            address: address,
            sats: sats,
            satsPerVByte: satsPerVByte,
            fingerprint: nil,
            addressType: addressType
        )
        return funding.miningFeeSats
    }

    private func composeFundingTransactionInternal(
        walletId: String,
        address: String,
        sats: UInt64,
        satsPerVByte: UInt64,
        fingerprint: String?,
        addressType: AddressScriptType
    ) async throws -> HwFundingTransaction {
        let account = try getFundingAccount(walletId: walletId, addressType: addressType)
        let network = networkProvider()
        let params = ComposeParams(
            wallet: WalletParams(
                extendedKey: account.xpub,
                electrumUrl: electrumUrlProvider(),
                fingerprint: fingerprint,
                network: network.coreNetwork,
                accountType: account.accountType
            ),
            outputs: [.payment(address: address, amountSats: sats)],
            feeRates: [Float(satsPerVByte)],
            coinSelection: .branchAndBound
        )
        let results = try await composeProvider(params)
        for result in results {
            if case let .success(psbt, fee, feeRate, totalSpent) = result {
                return HwFundingTransaction(
                    psbt: psbt,
                    miningFeeSats: fee,
                    feeRate: feeRate,
                    totalSpent: totalSpent,
                    satsPerVByte: satsPerVByte
                )
            }
        }
        let composeError: String? = results.compactMap {
            if case let .error(error) = $0 {
                return error
            } else {
                return nil
            }
        }.first
        throw AppError(
            message: "Failed to compose hardware transfer",
            debugMessage: composeError ?? "No successful compose result"
        )
    }

    /// Sign a composed funding payment on the device. Requires the device to be connected. On signing
    /// failure the caller is responsible for clearing the stale session (via
    /// `disconnectStaleSession`). Broadcasting is a separate step so a device-signing
    /// timeout is never conflated with an in-flight broadcast.
    func signFunding(
        walletId: String,
        funding: HwFundingTransaction
    ) async throws -> HwFundingSignedTx {
        if vendor(walletId: walletId) == .blockstream {
            return try await signJadeFunding(walletId: walletId, funding: funding)
        }
        // The session can change between connecting and signing, and signing from the wrong seed
        // would produce signatures that do not match the inputs being spent.
        try requireIdentity(of: walletId)
        let network = networkProvider()
        let signed = try await TrezorService.shared.signTxFromPsbt(psbtBase64: funding.psbt, network: network)
        return HwFundingSignedTx(
            serializedTx: signed.serializedTx,
            miningFeeSats: funding.miningFeeSats,
            feeRate: funding.feeRate,
            totalSpent: funding.totalSpent
        )
    }

    private func signJadeFunding(walletId: String, funding: HwFundingTransaction) async throws -> HwFundingSignedTx {
        if isQrWallet(walletId: walletId) {
            let signedPsbt = try await HwQrSigner.shared.signPsbt(funding.psbt)
            // Rejects a PSBT for any other transaction, such as one signed for an earlier quote.
            let signed: CompletedTransaction
            do {
                signed = try await JadeService.shared.finalizePsbt(originalPsbt: funding.psbt, signedPsbt: signedPsbt)
            } catch {
                throw AppError(message: t("hardware__qr_sign_error"), debugMessage: error.localizedDescription)
            }
            return HwFundingSignedTx(
                serializedTx: signed.serializedTx,
                miningFeeSats: funding.miningFeeSats,
                feeRate: funding.feeRate,
                totalSpent: funding.totalSpent
            )
        }
        guard let jadeSession else {
            throw AppError(message: "Unavailable", debugMessage: "No Jade session for wallet '\(walletId)'")
        }
        try requireJadeSession(holding: walletId)
        let signed = try await jadeSession.signPsbt(funding.psbt)
        return HwFundingSignedTx(
            serializedTx: signed.serializedTx,
            miningFeeSats: funding.miningFeeSats,
            feeRate: funding.feeRate,
            totalSpent: funding.totalSpent
        )
    }

    /// Broadcast a signed funding transaction and return its txid. Does not require a connected device.
    func broadcastFunding(
        serializedTx: String,
        beforeDispatch: @escaping @MainActor @Sendable () async throws -> Void = {}
    ) async throws -> String {
        try await OnChainHwService.shared.broadcastRawTx(
            serializedTx: serializedTx,
            electrumUrl: electrumUrlProvider(),
            beforeDispatch: beforeDispatch
        )
    }

    // MARK: - Helpers

    private func walletId(fromWatcherId watcherId: String) -> String {
        guard let range = watcherId.range(of: Constants.watcherIdSeparator) else { return watcherId }
        return String(watcherId[..<range.lowerBound])
    }

    private func addressType(fromWatcherId watcherId: String) -> String {
        guard let range = watcherId.range(of: Constants.watcherIdSeparator) else { return "" }
        return String(watcherId[range.upperBound...])
    }

    // MARK: - Supporting types

    private struct WatcherSpec {
        let walletId: String
        let addressType: String
        let xpub: String
        let electrumUrl: String

        /// Keyed by wallet, not by device: a device holding several passphrase wallets would
        /// otherwise collide on one watcher id per address type.
        var watcherId: String {
            "\(walletId)\(Constants.watcherIdSeparator)\(addressType)"
        }

        var source: WatcherSource {
            WatcherSource(electrumUrl: electrumUrl, xpub: xpub)
        }
    }

    private struct WatcherSource: Equatable {
        let electrumUrl: String
        let xpub: String
    }

    private struct DeviceGroup {
        let walletId: String
        let devices: [HwKnownDevice]

        var ids: Set<String> {
            Set(devices.map(\.id))
        }

        var representative: HwKnownDevice {
            // A QR entry has no link to show, so a wallet also paired over Bluetooth shows that one.
            let linked = devices.filter { !$0.isQr }
            return (linked.isEmpty ? devices : linked).max(by: { $0.lastConnectedAt < $1.lastConnectedAt }) ?? devices[0]
        }
    }

    private struct HwWatcherData {
        let walletId: String
        let balanceSats: UInt64
        let activities: [Activity]
        let transactionDetails: [TransactionDetails]
        let receiveAddress: HwReceiveAddress
    }
}

private extension AddressScriptType {
    var trezorScriptType: TrezorScriptType {
        switch self {
        case .legacy: .spendAddress
        case .nestedSegwit: .spendP2shWitness
        case .nativeSegwit: .spendWitness
        case .taproot: .spendTaproot
        }
    }
}

/// Serialises hardware-wallet writes per wallet id. Each snapshot supersedes the previous one, so a
/// write that lands out of order would resurrect rows a later snapshot pruned — or a whole wallet
/// that `removeDevice` just deleted. MainActor-isolated, so the chaining itself is race-free.
@MainActor
final class SnapshotPersistQueue {
    private var tails: [String: Task<Void, Never>] = [:]
    private var counts: [String: Int] = [:]

    func enqueue(walletId: String, _ work: @escaping @MainActor () async -> Void) {
        counts[walletId, default: 0] += 1
        let previous = tails[walletId]
        tails[walletId] = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    /// How much work was ever queued for `walletId`, so a caller can tell whether more arrived.
    func queuedCount(walletId: String) -> Int {
        counts[walletId] ?? 0
    }

    /// Await the work queued for `walletId`, including any queued while waiting.
    func drain(walletId: String) async {
        while let tail = tails[walletId] {
            await tail.value
            guard tails[walletId] != tail else { return }
        }
    }

    /// Await every write queued so far.
    func drainAll() async {
        for task in tails.values {
            await task.value
        }
    }
}

extension SnapshotPersistQueue {
    /// Moves of a Jade's kept tags, shared by `JadeManager`, which queues them, and `HwWalletManager`,
    /// whose removal of a wallet waits for its moves. Both take it by default; tests pass their own.
    static let keptTagMoves = SnapshotPersistQueue()
}

/// Failures of a hardware-wallet removal the user can act on.
enum HwWalletRemovalError: Error, Equatable {
    /// The removal asked to keep the wallet's backup data, but its tags could not be read. Raised
    /// before anything is deleted, so the wallet is untouched and the removal can be retried or
    /// repeated without keeping the data.
    case backupDataUnreadable
}

/// The device is reachable but holds another wallet than the one asked for, as a Jade restored with
/// another seed does, so reconnecting it cannot help. Mirrors bitkit-android's `HwWalletMismatchError`.
struct HwWalletMismatchError: Error, Equatable {}

/// Failures specific to passphrase (hidden) wallets, mirroring bitkit-android's `HwPassphrase*Error`
/// types. The passphrase itself never appears in any of them.
enum HwPassphraseError: Error, Equatable {
    /// The device has passphrase protection turned off, so it cannot open a hidden wallet at all.
    case protectionDisabled
    /// The entered passphrase resolves to a wallet Bitkit already watches.
    case alreadyAdded
    /// The session belongs to another identity, and only this wallet's passphrase reopens it.
    case required
    /// The entered passphrase opened a different wallet than the one being signed from.
    case mismatch
}
