import BitkitCore
import CryptoKit
import Foundation

// This file must stay out of the notification extension target. Only one process may open a wallet store: a second
// one would hand out the same addresses and overwrite the first one's indexes.

/// The on-chain wallet of bitkit-core. It owns the one open wallet object and nothing else holds it.
///
/// Wallet calls are not queued: bitkit-core runs them side by side and lets balance, address and quote calls through
/// while a sync is on the network. An actor only guards the fields below, and every call into the wallet suspends, so
/// the actor is free while it runs. The three places that do take turns say why.
///
/// A store that was lost is replaced by a new one, revealed up to the floors of `OnchainRevealFloorStore`. The lost
/// store may have known payments above a floor, because a sync reveals up to each payment it finds. So an account of
/// such a wallet hands out no address until a full scan has covered it, and what says so is kept outside the store.
///
/// A seed that was used before may have been run by ldk-node, which handed out addresses this store knows nothing of.
/// The indexes ldk-node revealed are read from VSS and become floors, see `importLdkIndexes`. On a phone that was
/// updated in place an account with such an index hands out addresses again at once. After a restore from a recovery
/// phrase it hands out a few after the first whole sync, see `OnchainWalletFloors.mayHandOut`. Elsewhere it waits for its
/// scan.
///
/// Until the wallet has looked everywhere it can have been paid once, it sends nothing, see
/// `OnchainWalletFloors.completeOnce`.
actor OnchainWalletService: OnchainBackend {
    static let shared = OnchainWalletService()

    private static let context = "OnchainWalletService"

    /// One open, and one more after each of: a deleted corrupt store, a store in use, accounts left out.
    private static let maxOpenAttempts = 4

    /// The highest index `revealReceiveAddresses` takes. bitkit-core derives every revealed address again at each open
    /// (about 10 s for 100,000), so an index beyond what a wallet can have reached would slow every later open.
    static let maxRevealIndex: UInt32 = 100_000

    /// The highest index a derivation path has. A floor above it was not written by this app.
    static let maxIndex = UInt32(Int32.max)

    /// How long a sync leaves the import alone after it failed, so that a VSS server that is down or slow is not asked
    /// at every sync.
    static let importRetryInterval: TimeInterval = 60
    /// How far released versions revealed a watch-only account in advance. Its floor when ldk-node's index for it
    /// cannot be had.
    static let watchOnlyPreReveal: UInt32 = 999
    /// How often a sync is repeated at once because it found payments, see `syncAndRecord`.
    static let maxSyncRepeats = 10
    /// How many of the addresses a restored wallet hands out before its scan contacts leave for the receive screen.
    static let leftForReceive: UInt32 = 1
    /// A watch-only account with fewer revealed addresses than this above its highest paid one gets more.
    static let watchOnlyLookAheadLeft: UInt32 = 500

    private let core: OnchainWalletCore
    private let environment: OnchainWalletEnvironment
    private let floorStore: OnchainRevealFloorStore
    private let createdMark: OnchainCreatedMark
    /// The wallets whose ldk-node was started since the app was, see `OnchainWalletFloors.nodeStarted`.
    private var startedNodes: Set<Int> = []
    /// The one reader of the wallet's events. Nothing else lists, applies or acknowledges them.
    private let pump: OnchainEventPump

    /// Opening, stopping, wiping, handing out an address and writing to the floor record take turns. A store may
    /// have one open wallet only, and an open beside a stop or another open could leave two, or delete a store that a
    /// wallet still writes to. An address is handed out together with its floor, and a store is replaced together with
    /// the note that its accounts owe a scan, so neither can fall between the two halves of the other. None of these
    /// calls waits for the network.
    private let storeTurn = OnchainTurnGate()

    /// A server change is "set, sync, set back on failure". Two at once could each set the other's server back and
    /// leave the wallet on a server the settings do not name.
    private let serverChange = OnchainTurnGate()
    /// Changes of the server that are not saved yet, see `whileChoosingServer`.
    private var serverChoices = 0

    private var opened: OpenedWallet? {
        didSet {
            sendingMirror.set(walletIndex: opened?.walletIndex, wallet: opened?.wallet)
            if opened?.wallet !== oldValue?.wallet {
                openCount += 1
                cancelAddresses = [:]
                spenderMemory.reset()
            }
        }
    }

    /// Changes with each wallet that opens or closes.
    private(set) var openCount = 0

    /// What the send journal reads of the open wallet without waiting for the service.
    private let sendingMirror = OnchainSendingMirror()
    private let spenderMemory = OnchainSpenderMemory()
    /// The addresses handed to cancels, by attempt. Emptied when the wallet stops.
    private var cancelAddresses: [UUID: String] = [:]

    /// Told when an account comes to owe a sync, see `setSyncOwedHandler`.
    private var onSyncOwed: @Sendable () -> Void = {}

    /// Wallets whose stop failed. They may still hold their store, so they are stopped again when a store is in use.
    private var unstopped: [any OnchainWalletHandle] = []

    init(
        core: OnchainWalletCore = .live(),
        environment: OnchainWalletEnvironment = .live,
        floorStore: OnchainRevealFloorStore = OnchainRevealFloorStore(),
        createdMark: OnchainCreatedMark = OnchainCreatedMark(),
        pump: OnchainEventPump = OnchainEventPump()
    ) {
        self.core = core
        self.environment = environment
        self.floorStore = floorStore
        self.createdMark = createdMark
        self.pump = pump
    }

    // MARK: - Lifecycle

    /// Opens the wallet of `walletIndex` from its store, without a network call, after stopping the one that is open.
    ///
    /// A corrupt store is replaced. No other failure deletes a store. Watch-only accounts that do not load are left
    /// out and reported, so that they cannot keep the wallet closed. A store of another seed or network is an error
    /// and stays where it is.
    ///
    /// What the wallet owes is found out here and not told by the caller:
    ///
    /// - A record that an earlier open of this seed wrote says what is owed.
    /// - Without one, a seed with a matching `OnchainCreatedMark` is new and owes nothing.
    /// - Every other seed was used before, here or on another phone: it was restored, ldk-node ran it, or the record
    ///   was lost. It owes the import and a full scan with `OnchainWalletFloors.recoveryGap`, for good until a wipe.
    ///
    /// The mark goes before the wallet is handed over, so before the first address can leave.
    func open(walletIndex: Int) async throws -> OnchainWalletOpenResult {
        let result = try await storeTurn.withTurn { try await openLocked(walletIndex: walletIndex) }
        // What the last session stored and did not get to apply
        await drainEventsLogged()
        return result
    }

    /// The index of the wallet that is open.
    var openWalletIndex: Int? {
        opened?.walletIndex
    }

    /// `handler` runs each time an account's floor rose to an index known from elsewhere, and when a sync has to be
    /// repeated: the account hands out no address before the next sync. It is called in the store turn, so it returns at once and calls nothing here.
    func setSyncOwedHandler(_ handler: @escaping @Sendable () -> Void) {
        onSyncOwed = handler
    }

    func stop() async throws {
        try await stop(within: nil)
    }

    /// Stops the open wallet, if any. After it every wallet call fails until `open`. Throws `OnchainTurnGate.TimedOut`,
    /// with nothing stopped, when it does not get the store within `limit`.
    func stop(within limit: Duration?) async throws {
        try await storeTurn.withTurn(within: limit) { try await stopLocked() }
    }

    /// Takes the store of `walletIndex` out of the way when an open found that it is of another seed or network, so
    /// that the next open begins a new one. Nothing is deleted but a store that was moved before: a mistake in that
    /// comparison would otherwise cost every wallet its store. What the new store owes the next open finds out.
    ///
    /// Refused with `storeInUse` while a wallet may still use the store.
    func moveStoreAside(walletIndex: Int) async throws {
        try await storeTurn.withTurn {
            await stopUnstopped()
            guard opened?.walletIndex != walletIndex, unstopped.isEmpty else { throw OnchainWalletOpenError.storeInUse }
            try core.moveStoreAside(environment.storeUrl(walletIndex).path)
            // The store that follows numbers its events from the start
            try await pump.forgetFailures(walletIndex: walletIndex)
        }
        Logger.warn("Moved the store of on-chain wallet \(walletIndex) aside: it is of another wallet", context: Self.context)
    }

    /// Stops the wallet of `walletIndex` if it is open, then deletes its created mark, its store and its floor record.
    /// A wipe that failed part of the way can be called again.
    ///
    /// Throws `OnchainTurnGate.TimedOut` when others hold the store or the events for longer than `limit`, each. Nothing is
    /// deleted then: from the first delete on it runs to its end.
    func wipe(walletIndex: Int, within limit: Duration? = nil) async throws {
        try await storeTurn.withTurn(within: limit) { try await wipeLocked(walletIndex: walletIndex, within: limit) }
        Logger.info("Wiped on-chain wallet \(walletIndex)", context: Self.context)
    }

    /// Before a seed is saved that was used before: a wipe, and an empty record. The wallet then owes the scan and the
    /// import, and ldk-node's files, which say nothing about this seed, never make it pass for one updated in place.
    /// Also for the import from React Native, see `OnchainWalletFloors.isRestored`.
    /// `limit`: as for `wipe`.
    func wipeForUsedSeed(walletIndex: Int, within limit: Duration? = nil) async throws {
        try await storeTurn.withTurn(within: limit) {
            try await wipeLocked(walletIndex: walletIndex, within: limit)
            var floors = OnchainWalletFloors()
            floors.isRestored = true
            startedNodes.remove(walletIndex)
            try floorStore.update(walletIndex: walletIndex) { _ in floors }
        }
        Logger.info("Wiped on-chain wallet \(walletIndex) for a restored seed", context: Self.context)
    }

    /// Keeps the highest receive indexes that a backup named, for the first open after a restore. They count only for a wallet
    /// that is being restored and was not opened yet, so another phone's backup changes nothing during use.
    func keepRestoredIndexes(_ indexes: OnchainReceiveIndexes?, walletIndex: Int) async {
        guard let indexes else { return }
        do {
            _ = try await storeTurn.withTurn {
                try floorStore.update(walletIndex: walletIndex) { stored in
                    guard var floors = stored, floors.isRestored, !floors.isOfAStore else { return stored }
                    for (type, index) in indexes.byAddressType {
                        floors.restoredIndexes[OnchainAccount(addressType: type).floorKey] = index
                    }
                    return floors
                }
            }
        } catch {
            Logger.error("Failed to keep the address indexes of the backup: \(Self.redacted(error))", context: Self.context)
        }
    }

    /// The highest receive indexes handed out, for the backup. Nil when there are none or the record cannot be read.
    func receiveIndexesForBackup(walletIndex: Int) -> OnchainReceiveIndexes? {
        do {
            return try floorStore.load(walletIndex: walletIndex).flatMap { OnchainReceiveIndexes($0.receiveIndexes) }
        } catch {
            Logger.warn("The backup names no address indexes: \(Self.redacted(error))", context: Self.context)
            return nil
        }
    }

    /// The indexes that are `reserved` for contacts, raised per address type to the highest one that received coins. v3.2.1
    /// knows only this field: after a restore it looks for no payment above it. An address that was only shown does not count,
    /// as another phone on the seed gives up its own address for every rise.
    func reservedIndexesForBackup(_ reserved: [String: UInt32]?, walletIndex: Int) -> [String: UInt32]? {
        let record: OnchainWalletFloors?
        do {
            record = try floorStore.load(walletIndex: walletIndex)
        } catch {
            Logger.warn("The backup does not cover the paid addresses: \(Self.redacted(error))", context: Self.context)
            return reserved
        }
        var indexes = reserved ?? [:]
        for type in AddressType.allAddressTypes {
            guard let paid = record?.paidIndexes[OnchainAccount(addressType: type).floorKey] else { continue }
            indexes[type.stringValue] = max(indexes[type.stringValue] ?? 0, paid)
        }
        return indexes.isEmpty ? nil : indexes
    }

    /// Removes the record of `walletIndex`, which has no seed. A restore that gave up leaves one that says the wallet was
    /// restored. For a new wallet whose created mark cannot be written, as nothing else would tell them apart.
    func forgetRecord(walletIndex: Int, within limit: Duration? = nil) async throws {
        try await storeTurn.withTurn(within: limit) { try floorStore.remove(walletIndex: walletIndex) }
    }

    private func wipeLocked(walletIndex: Int, within limit: Duration?) async throws {
        if opened?.walletIndex == walletIndex {
            try await stopLocked()
        }
        // A wallet whose stop failed may still hold the store, which then could never be deleted
        await stopUnstopped()
        // The events go with the store, and a new store counts its events from the start again. The last wait for others,
        // and so before the first delete
        try await pump.forgetFailures(walletIndex: walletIndex, within: limit)
        try createdMark.delete(walletIndex: walletIndex)
        let storePath = environment.storeUrl(walletIndex).path
        try await core.deleteStore(storePath)
        try core.deleteMovedStore(storePath)
        // Whatever the record holds, also one that cannot be read. When this fails the record is one whose
        // store is gone: the same seed then owes the recovery scan, and the next wipe removes it.
        try floorStore.remove(walletIndex: walletIndex)
    }

    // MARK: - Sync

    /// Brings the store up to date with the Electrum server. A call made while a sync runs joins it. It never scans,
    /// see `runOwedScan`, and while a scan runs it throws `OnchainScanRunning` at once: bitkit-core would let it wait
    /// for the end of the scan, which can take minutes.
    ///
    /// While the import of ldk-node's indexes is pending it is tried first, so that the sync asks for what it reveals.
    /// The sync waits `ldkImportGrace` for it and no longer: a restored wallet shows its balance without the VSS
    /// server. An import that ends later is left to the next sync. A failed import does not fail the sync.
    ///
    /// A sync that began with every account at its floor and nothing to import has asked for every address that was
    /// handed out: the wallet is then complete and may send, also while a scan is still owed.
    ///
    /// The settings name the server. When the wallet has another one, which a replayed or restored setting leaves behind,
    /// this moves it there in place of the sync and fails when that fails: nothing more is asked of the old server.
    func sync() async throws {
        let open = try requireOpen()
        guard try await !followServerSetting(open) else { return }
        guard !open.work.isScanning else { throw OnchainScanRunning() }
        let isJoining = open.work.syncs > 0
        // From here on, so also while it waits for the import, no scan starts that the sync would end up behind
        open.work.syncs += 1
        defer { open.work.syncs -= 1 }
        // A wallet with no account left to import starts no import, and so waits for no read
        if (try? floors(open).importOwed) == true, await (try? accountsToImport(open, reread: false).isEmpty) == false {
            let task = Task { await importDuringSync(open) }
            _ = try? await OnchainLdkIndexImport.withDeadline(environment.ldkImportGrace) { await task.value }
        }
        do {
            try await syncCore(open)
        } catch {
            // A sync that fails half way stored what it found until then
            await drainEventsLogged()
            throw error
        }
        await drainEventsLogged()
        // For a store whose scan was recorded and whose steps after it failed or never ran
        await settleRestoredIndexes(open, isAnotherSync: !isJoining)
        await hideUnlistedOnce(open)
    }

    /// The one place that calls bitkit-core's sync, so that every sync records what it found out about the wallet.
    private func syncCore(_ open: OpenedWallet) async throws {
        var repeats = 0
        while try await syncAndRecord(open, mayRepeat: repeats < Self.maxSyncRepeats) {
            repeats += 1
        }
    }

    /// Answers whether another sync has to follow. bitkit-core's first sync goes on until 20 addresses in a row are unused.
    /// Every later one asks for the revealed addresses and 25 more, once. When that finds payments there can be more
    /// behind them, so an account that hands out addresses ahead of its scan needs one that finds none.
    private func syncAndRecord(_ open: OpenedWallet, mayRepeat: Bool) async throws -> Bool {
        let view = try await viewBeforeSync(open)
        let syncId = UUID()
        if !view.aheadOfScan.isEmpty {
            open.work.txidsBeforeSync[syncId] = view.txids ?? []
        }
        defer { open.work.txidsBeforeSync[syncId] = nil }
        pump.refreshSweeps()
        let result = try await open.wallet.sync()
        let scanned = Set(result.syncedAccounts.filter { $0.kind == .fullScan }.map { OnchainAccount(core: $0.account) })
        var unsettled: [OnchainAccount] = []
        if !view.aheadOfScan.isEmpty {
            let txids = await Self.txids(open.wallet)
            if txids == nil || txids != view.txids {
                unsettled = view.aheadOfScan.filter { !scanned.contains($0) }
            }
        }
        try await recordSync(open, view, tip: result.tipHeight, unsettled: unsettled, mayRepeat: mayRepeat)
        return mayRepeat && !unsettled.isEmpty
    }

    /// bitkit-core does not tell the last revealed index. It moves only with a new transaction.
    private static func txids(_ wallet: any OnchainWalletHandle) async -> Set<String>? {
        await (try? wallet.listTransactions()).map { Set($0.map(\.txid)) }
    }

    /// Tries again to reveal the accounts below their floor. Returns what the sync that follows covers.
    private func viewBeforeSync(_ open: OpenedWallet) async throws -> SyncView {
        try await storeTurn.withTurn {
            let floors = try floors(open)
            let accounts = try await Self.loadedAccounts(open.wallet)
            var atFloor: [OnchainAccount: Int] = [:]
            for account in accounts {
                do {
                    try await Self.revealToFloor(open.wallet, floors, account)
                    atFloor[account] = opened?.floorRaises[account] ?? 0
                } catch {
                    Logger.error("Failed to reveal \(account.floorKey) before a sync: \(Self.redacted(error))", context: Self.context)
                }
            }
            let isWhole = atFloor.count == accounts.count && !accounts.contains(where: floors.isImportOwed)
            let aheadOfScan = accounts.filter(floors.isAheadOfScan)
            return await SyncView(
                accounts: accounts, atFloor: atFloor, isWhole: isWhole, importRaises: opened?.importRaises ?? 0,
                aheadOfScan: aheadOfScan, txids: aheadOfScan.isEmpty ? nil : Self.txids(open.wallet)
            )
        }
    }

    private func recordSync(
        _ open: OpenedWallet, _ view: SyncView, tip: UInt32, unsettled: [OnchainAccount], mayRepeat: Bool
    ) async throws {
        try await storeTurn.withTurn {
            // An import that raised a floor during the sync added addresses it did not ask for
            let isWhole = view.isWhole && view.importRaises == opened?.importRaises
            let covered = view.atFloor.filter { $0.value == opened?.floorRaises[$0.key] ?? 0 }.map(\.key)
            try updateFloors(open) {
                var floors = $0.synced(covered)
                floors.syncedOnce = true
                // Asked of the record again: it may have been lost during the sync
                if isWhole, !view.accounts.contains(where: floors.isImportOwed) {
                    floors.completeOnce = true
                }
                floors = floors.withRestoreTip(tip)
                for account in unsettled where floors.isAheadOfScan(account) {
                    // Without an end the scan has to tell
                    floors = mayRepeat ? floors.oweSync(account) : floors.unindexed(account)
                }
                return floors
            }
            if mayRepeat, !unsettled.isEmpty {
                // An address refused until the repeat ended is asked for again
                onSyncOwed()
            }
        }
    }

    /// Scans every account with the gap the wallet requires, when a loaded one owes that. Returns true when a scan ran
    /// to its end, and false when none was owed or a sync, a scan, a server change or an import was running. A
    /// scan that fails stays owed.
    ///
    /// The address types that are off and still to be looked at are loaded first, so that this scan is theirs too.
    ///
    /// The scan runs on when the caller is cancelled. Only a stop, a wipe or a server change ends it.
    @discardableResult
    func runOwedScan() async throws -> Bool {
        let open = try requireOpen()
        // An import that still runs can say that a type was never used
        if open.work.imports == 0 {
            try await loadOffTypes(open)
        }
        guard let stopGap = try await owedScanStopGap(open) else { return false }
        let serverUrl = try await open.wallet.status().electrumUrl
        // Nothing suspends between these checks and the flag, so of a sync and a scan only one begins
        guard isOpen(open.wallet) else { throw OnchainWalletNotOpen() }
        // The next sync moves the wallet to the server of the settings first
        guard serverUrl == environment.electrumUrl(), !open.work.isScanning, open.work.syncs == 0, open.work.serverChanges == 0,
              open.work.imports == 0 else { return false }
        open.work.isScanning = true
        try await Task {
            try await scan(open, stopGap: stopGap)
            await settleRestoredIndexes(open, isAnotherSync: false)
            await hideUnlistedOnce(open)
        }.value
        return true
    }

    private func owedScanStopGap(_ open: OpenedWallet) async throws -> UInt32? {
        let floors = try floors(open)
        guard let requiredGap = floors.requiredGap else { return nil }
        return try await Self.loadedAccounts(open.wallet).contains(where: floors.isScanOwed) ? requiredGap : nil
    }

    private func scan(_ open: OpenedWallet, stopGap: UInt32) async throws {
        do {
            // Cleared once the result is on record and before the events are applied, which syncs need not wait for
            defer { open.work.isScanning = false }
            try await scanAndRecord(open, stopGap: stopGap)
        } catch {
            // A scan that fails half way stored what it found until then
            await drainEventsLogged()
            throw error
        }
        await drainEventsLogged()
    }

    private func scanAndRecord(_ open: OpenedWallet, stopGap: UInt32) async throws {
        let wallet = open.wallet
        // Fixed before the scan starts: a scan says how far past the revealed addresses nothing was paid, so it counts
        // for an account that was revealed to its floor then. A watch-only account that the caller revealed further
        // meanwhile owes another; a main account whose floor rose meanwhile owes a sync, see `reserved`
        let ready: [OnchainAccount: ReadyAccount] = try await storeTurn.withTurn {
            let accounts = try await Self.loadedAccounts(wallet)
            try applyReservedIndexesLogged(open, accounts)
            let floors = try floors(open)
            var ready: [OnchainAccount: ReadyAccount] = [:]
            for account in accounts {
                do {
                    try await Self.revealToFloor(wallet, floors, account)
                    ready[account] = ReadyAccount(reveals: opened?.reveals[account] ?? 0, floorRaises: opened?.floorRaises[account] ?? 0)
                } catch {
                    Logger.error("Failed to reveal \(account.floorKey) before a scan: \(Self.redacted(error))", context: Self.context)
                }
            }
            return ready
        }
        pump.refreshSweeps()
        let result = try await wallet.fullScan(stopGap: stopGap)
        try await storeTurn.withTurn {
            // Only for the wallet that was scanned: a store replaced or wiped meanwhile needs a scan of its own
            guard let current = opened, current.wallet === wallet else { return }
            // bitkit-core leaves out an account that was loaded after the scan began
            let scanned = result.syncedAccounts.filter { $0.kind == .fullScan }.map { OnchainAccount(core: $0.account) }
            let covered = scanned.filter { ready[$0]?.reveals == current.reveals[$0] ?? 0 }
            let synced = scanned.filter { ready[$0]?.floorRaises == current.floorRaises[$0] ?? 0 }
            let loaded = try await Self.loadedAccounts(wallet)
            try updateFloors(open) {
                var floors = $0.scanned(stopGap: stopGap, accounts: covered).synced(synced)
                // Also for an event of before that an earlier drain could not apply
                floors.scanEventsUnread = $0.owesRestoreLook(of: loaded)
                // In the same write: a wallet that owes no scan and is not complete would never become complete
                if !loaded.contains(where: floors.isScanOwed) {
                    floors.completeOnce = true
                }
                return floors.withRestoreTip(result.tipHeight)
            }
            open.work.scansRecorded += 1
            Logger.info("Ran full scan with stop gap \(stopGap) of \(covered.count) accounts", context: Self.context)
        }
    }

    /// Moves the open wallet to another Electrum server and syncs with it. When that sync fails, or the caller was
    /// cancelled meanwhile, the wallet goes back to the server it had and this throws. The caller saves the setting
    /// after this returns, so that the next `open` names the server the wallet closed with.
    ///
    /// The wallet is not reopened with the new server: only this call makes it forget what the old server missed.
    ///
    /// A scan that runs is ended by bitkit-core at its next request and stays owed. The server the wallet has already
    /// ends no scan and is not given to bitkit-core again, whose sync would wait for the scan. That server was not asked
    /// then, and this returns false: the caller must not report a success.
    @discardableResult
    func setElectrumServer(_ url: String) async throws -> Bool {
        try await serverChange.withTurn { try await moveServer(requireOpen(), to: url) }
    }

    /// Runs `change`, which moves the wallet to a server the settings do not name yet and saves it afterwards. No sync
    /// takes the wallet back to the saved server meanwhile.
    func whileChoosingServer<T>(_ change: () async throws -> T) async rethrows -> T {
        serverChoices += 1
        defer { serverChoices -= 1 }
        return try await change()
    }

    /// True when the wallet had another server than the settings name, and was moved there and synced.
    private func followServerSetting(_ open: OpenedWallet) async throws -> Bool {
        guard serverChoices == 0, try await open.wallet.status().electrumUrl != environment.electrumUrl() else { return false }
        return try await serverChange.withTurn {
            // Asked again: a change that held the turn may have been saved, or another one may have begun
            guard serverChoices == 0 else { return false }
            guard isOpen(open.wallet) else { throw OnchainWalletNotOpen() }
            return try await moveServer(open, to: environment.electrumUrl())
        }
    }

    private func moveServer(_ open: OpenedWallet, to url: String) async throws -> Bool {
        open.work.serverChanges += 1
        defer { open.work.serverChanges -= 1 }
        let wallet = open.wallet
        let previousUrl = try await wallet.status().electrumUrl
        guard url != previousUrl else { return false }
        try await wallet.setElectrumServer(electrumUrl: url)
        do {
            // A cancelled caller never saves the new server, so the wallet must not stay on it. bitkit-core
            // finishes the call above also when the caller was cancelled during it.
            try Task.checkCancellation()
            try await syncCore(open)
            await drainEventsLogged()
            try Task.checkCancellation()
        } catch {
            // A sync that fails half way stored what it found until then
            await drainEventsLogged()
            do {
                try await wallet.setElectrumServer(electrumUrl: previousUrl)
            } catch {
                Logger.error("Failed to restore Electrum server: \(Self.redacted(error))", context: Self.context)
            }
            throw error
        }
        return true
    }

    // MARK: - Events

    /// Applies the wallet's pending events to the activities and acknowledges them, see `OnchainEventPump`. `open`,
    /// `sync`, `runOwedScan` and `setElectrumServer` do this themselves and only log a failure; this call reports it.
    @discardableResult
    func drainEvents() async throws -> OnchainEventDrainResult {
        let open = try requireOpen()
        let scansBefore = open.work.scansRecorded
        let owesLook = try await owesRestoreLook(open)
        let result = try await pump.drain(
            open.wallet, walletIndex: open.walletIndex, historyHeight: floors(open).historyHeight, owesRestoreLook: owesLook
        ) { [weak self] in
            await self?.isOpen(open.wallet) == true
        }
        // A scan recorded meanwhile can have left more. Its own drain ends the mark, or the next one when this write fails
        if !result.leftSome, open.work.scansRecorded == scansBefore, (try? floors(open).scanEventsUnread) == true {
            do {
                try updateFloors(open) {
                    var floors = $0
                    floors.scanEventsUnread = false
                    return floors
                }
            } catch {
                Logger.warn("Failed to record that the events of a scan were read: \(Self.redacted(error))", context: Self.context)
            }
        }
        return result
    }

    private func owesRestoreLook(_ open: OpenedWallet) async throws -> Bool {
        let floors = try floors(open)
        // Nothing more is asked of any other wallet
        guard floors.isRestored, !floors.unlistedHidden || floors.scanEventsUnread else { return false }
        return try await floors.owesRestoreLook(of: Self.loadedAccounts(open.wallet))
    }

    private func isOpen(_ wallet: any OnchainWalletHandle) -> Bool {
        opened?.wallet === wallet
    }

    /// See `OnchainEventPump.whileNoEventIsApplied`.
    func whileNoEventIsApplied(_ work: @Sendable () async throws -> Void) async throws {
        try await pump.whileNoEventIsApplied(work)
    }

    /// See `OnchainEventPump.tellShown`.
    func tellShown(address: String, sats: UInt64) async -> UInt64 {
        await pump.tellShown(address: address, sats: sats)
    }

    /// What the rest of the app does when the list of transactions changes. Without it the events only reach the
    /// activities.
    func setEventEffects(_ effects: OnchainEventEffects) async {
        await pump.setEffects(effects)
    }

    /// Once per store of a seed that was used before, when every loaded account has had its scan: the
    /// wallet's list is then everything the seed has, and an unconfirmed activity that is not in it belongs to a
    /// transaction that is gone, see `OnchainEventPump.hideUnlisted`. The store keeps what its full scan found, so
    /// the list is as complete after a later sync, and a step that failed or that the app did not live to run is
    /// made up for then. Nothing else depends on it: a failure is logged and leaves the mark unset.
    private func hideUnlistedOnce(_ open: OpenedWallet) async {
        do {
            try await storeTurn.withTurn {
                guard let current = opened, current.wallet === open.wallet else { return }
                let floors = try floors(open)
                guard floors.requiredGap != nil, !floors.unlistedHidden else { return }
                let loaded = try await Self.loadedAccounts(open.wallet)
                // An owed import holds nothing back, it may never be read. It asks for a look of its own when it raises a floor
                guard !loaded.contains(where: { floors.isScanOwed($0) || floors.isSyncOwed($0) }) else { return }
                // The same for a used address type that is switched off, until it was looked at once
                guard offTypesToLoad(floors, loaded: loaded).isEmpty else { return }
                // The payments of a watch-only account that did not load are activities of this wallet, and it does not
                // list them. Accounts that cannot be read are not known to be loaded.
                let tracked = try environment.watchOnlyAccounts(open.walletIndex)
                guard tracked.allSatisfy({ record in
                    AddressType.from(string: record.addressType).map {
                        loaded.contains(OnchainAccount(addressType: $0, accountIndex: record.accountIndex))
                    } ?? false
                }) else {
                    return
                }
                try await pump.hideUnlisted(open.wallet)
                try updateFloors(open) {
                    var floors = $0
                    floors.unlistedHidden = true
                    return floors
                }
            }
        } catch {
            Logger.warn("Failed to hide activities the wallet does not list: \(Self.redacted(error))", context: Self.context)
        }
    }

    /// As `drainEvents`, for whoever does not depend on it: a failure is logged, and the next sync applies what is left.
    func drainEventsLogged() async {
        guard opened != nil else { return }
        do {
            let skipped = try await drainEvents().skippedTxids
            if !skipped.isEmpty {
                Logger.warn("Gave up \(skipped.count) on-chain events", context: Self.context)
            }
        } catch {
            Logger.warn("Failed to apply on-chain events: \(Self.redacted(error))", context: Self.context)
        }
        // In its own task: it reads and writes activities, which the caller does not wait for
        Task { await self.repairCpfpLinks() }
        Task { await environment.eventsDrained() }
    }

    /// Writes the link from a boosted received transaction to its child where it is missing: the app died after the
    /// child was sent, or its outcome was unknown. Takes away the link to a child that the network dropped.
    /// The children come from the wallet's broadcast records, their
    /// parents from the inputs the event pump stored.
    func repairCpfpLinks() async {
        guard let open = opened else { return }
        do {
            for (child, parents, isDropped) in try await sender(open).cpfpChildren() {
                if isDropped {
                    await environment.unlinkCpfpChild(child, parents)
                } else {
                    await environment.linkCpfpChild(child, parents)
                }
            }
        } catch {
            Logger.warn("Failed to read boosts for their links: \(Self.redacted(error))", context: Self.context)
        }
    }

    // MARK: - Balance

    /// Over all loaded accounts. Read from the store, no network.
    func balance() async throws -> OnchainBalance {
        let balance = try await wallet().balance()
        return OnchainBalance(totalSats: balance.totalSats, spendableSats: balance.spendableSats)
    }

    func balance(account: OnchainAccount) async throws -> OnchainBalance {
        let balance = try await wallet().getBalanceForOnchainWalletAccount(
            addressType: account.addressType.core, accountIndex: account.accountIndex
        )
        return OnchainBalance(totalSats: balance.totalSats, spendableSats: balance.spendableSats)
    }

    /// Asks the wallet's server; the address need not be the wallet's.
    func addressBalanceSats(address: String) async throws -> UInt64 {
        try await core.addressBalanceSats(address, wallet().status().electrumUrl)
    }

    /// The server the wallet has now.
    func serverUrl() async throws -> String {
        try await wallet().status().electrumUrl
    }

    /// As `addressBalanceSats(address:)`, asked of the server the caller names.
    func addressBalanceSats(address: String, electrumUrl: String) async throws -> UInt64 {
        _ = try wallet()
        return try await core.addressBalanceSats(address, electrumUrl)
    }

    // MARK: - Addresses

    /// Fails with `OnchainWalletScanOwed` while the account may not hand one out, see `OnchainWalletFloors.mayHandOut`.
    /// Returns no address at or below the account's floor, and none whose floor is not written.
    func newAddress(account: OnchainAccount?) async throws -> OnchainAddress {
        try await nextAddress(of: account, isCurrent: nil)
    }

    /// As `newAddress(account:)`. `isCurrent` is asked inside the wallet's turn, right before the address is revealed:
    /// a request that is no longer wanted throws `CancellationError` and uses up no address.
    func newAddress(account: OnchainAccount, isCurrent: @escaping @Sendable () -> Bool) async throws -> OnchainAddress {
        try await nextAddress(of: account, isCurrent: isCurrent)
    }

    /// Of the few addresses a restored wallet hands out before its scan, contacts leave one for the receive screen.
    func newContactAddress(account: OnchainAccount, isCurrent: @escaping @Sendable () -> Bool) async throws -> OnchainAddress {
        try await nextAddress(of: account, leaving: Self.leftForReceive, isCurrent: isCurrent)
    }

    private func nextAddress(of account: OnchainAccount?, leaving left: UInt32 = 0,
                             isCurrent: (@Sendable () -> Bool)?) async throws -> OnchainAddress
    {
        try await storeTurn.withTurn {
            let open = try requireOpen()
            // Named, so that the floor is written for the account the address came from
            let target: OnchainAccount = if let account {
                account
            } else {
                try await Self.primaryAccount(open.wallet)
            }
            // Read here too: another device's reservations can arrive while the wallet is open
            try applyReservedIndexes(open, [target])
            let floors = try floors(open)
            guard floors.mayHandOut(target, leaving: left) else { throw OnchainWalletScanOwed(refusesSends: !floors.completeOnce) }
            // The reveal at the open or at the account's load may have failed. bitkit-core does nothing when the
            // store is there already.
            try await Self.revealToFloor(open.wallet, floors, target)
            if let isCurrent, !isCurrent() {
                throw CancellationError()
            }
            let info = try await open.wallet.newAddressInfoForAccount(
                addressType: target.addressType.core, accountIndex: target.accountIndex
            )
            if floors.isAheadOfScan(target), await hasMovedInSync(open) {
                // It can be from the middle of what a second phone was paid on
                try raiseMainFloor(open, target, to: info.index)
                throw OnchainWalletScanOwed(refusesSends: !floors.completeOnce)
            }
            // No address leaves without its floor on disk. Neither call here ends early when the caller is cancelled,
            // so a revealed address is not left without its floor that way either.
            try updateFloors(open) { $0.raise(target, to: info.index).handedOut(target, count: 1) }
            return OnchainAddress(core: info)
        }
    }

    /// bitkit-core moves an account as soon as it has the answer of a sync, and the record learns of it a moment later.
    private func hasMovedInSync(_ open: OpenedWallet) async -> Bool {
        guard !open.work.txidsBeforeSync.isEmpty else { return false }
        let txids = await Self.txids(open.wallet)
        return txids == nil || open.work.txidsBeforeSync.values.contains { $0 != txids }
    }

    func addressAt(account: OnchainAccount, keychain: OnchainKeychain, index: UInt32) async throws -> OnchainAddress {
        try await OnchainAddress(core: wallet().addressInfoForAccountAtIndex(
            addressType: account.addressType.core, accountIndex: account.accountIndex, keychain: keychain.core, index: index
        ))
    }

    /// `count` addresses from `start`, derived without revealing them.
    func addresses(account: OnchainAccount, keychain: OnchainKeychain, start: UInt32, count: UInt32) async throws -> [OnchainAddress] {
        try await wallet().addressInfosForAccount(
            addressType: account.addressType.core, accountIndex: account.accountIndex, keychain: keychain.core, startIndex: start, count: count
        ).map(OnchainAddress.init(core:))
    }

    /// The addresses up to `toIndex` count as handed out. The account owes a sync afterwards, because the addresses it
    /// now has may have been paid, and a watch-only account of a wallet that requires a gap owes a scan. An index
    /// above `maxRevealIndex` is refused with `OnchainRevealLimitError`.
    ///
    /// A caller reveals addresses to give them to payers. So an index above the floor is refused with
    /// `OnchainWalletScanOwed` when `newAddress` would be. At or below the floor it returns in every state.
    func revealReceiveAddresses(account: OnchainAccount, toIndex: UInt32) async throws {
        try await revealReceiveAddresses(account: account, toIndex: toIndex, isCurrent: { true })
    }

    /// As `revealReceiveAddresses(account:toIndex:)`. `isCurrent` is asked inside the wallet's turn, right before
    /// addresses are revealed: a request that is no longer wanted throws `CancellationError` and reveals nothing.
    func revealReceiveAddresses(account: OnchainAccount, toIndex: UInt32, isCurrent: @escaping @Sendable () -> Bool) async throws {
        try await storeTurn.withTurn {
            let open = try requireOpen()
            guard toIndex <= Self.maxRevealIndex else { throw OnchainRevealLimitError() }
            // Nothing new is revealed, so no scan is owed for it. `newAddress` sees to the store being at the floor.
            let floors = try floors(open)
            if let floor = floors.floorOf(account), toIndex <= floor {
                return
            }
            try applyReservedIndexes(open, [account])
            let current = try self.floors(open)
            // It can be the reserved index itself
            if let floor = current.floorOf(account), toIndex <= floor {
                return
            }
            let count = current.floorOf(account).map { toIndex - $0 } ?? toIndex + 1
            guard current.mayHandOut(account, count: count) else { throw OnchainWalletScanOwed(refusesSends: !current.completeOnce) }
            guard isCurrent() else { throw CancellationError() }
            try await raiseFloor(open, account, to: toIndex, isLoaded: true) { $0.handedOut(account, count: count) }
        }
    }

    /// Makes `index` the floor of `account` and reveals up to it; `then` is written together with the floor. For an
    /// account that is not loaded only the floor is written, and the wallet reveals up to it when the account loads.
    private func raiseFloor(
        _ open: OpenedWallet, _ account: OnchainAccount, to index: UInt32, isLoaded: Bool,
        then: (OnchainWalletFloors) -> OnchainWalletFloors
    ) async throws {
        guard account.accountIndex == 0 else {
            return try await raiseWatchOnlyFloor(open, account, to: index, isLoaded: isLoaded, then: then)
        }
        try raiseMainFloor(open, account, to: index, then: then)
        if isLoaded {
            // When it fails the floor stands and the account hands out nothing: every sync and scan reveals again
            try await Self.reveal(open.wallet, account, to: index)
        }
    }

    /// Before the wallet has the addresses, and what they owe in the same write: a death at any point costs a sync and
    /// never an address. A sync or scan that runs now does not pay for it.
    private func raiseMainFloor(
        _ open: OpenedWallet, _ account: OnchainAccount, to index: UInt32, then: (OnchainWalletFloors) -> OnchainWalletFloors = { $0 }
    ) throws {
        opened?.floorRaises[account, default: 0] += 1
        try updateFloors(open) { then($0.reserved(account, upTo: index)) }
        onSyncOwed()
    }

    /// Keeps the revealed addresses of each watch-only account far enough ahead of its highest paid one. bitkit-core
    /// itself looks 20 past the last revealed address, and whoever hands these addresses out can skip more unpaid
    /// ones than that; ldk-node looked 1000 ahead.
    ///
    /// The floor rises in steps, and only for an account that had its scan: every index below the new floor is then
    /// asked for by the next sync, so the raise owes that and no scan.
    func extendWatchOnlyLookAhead() async throws {
        let open = try requireOpen()
        let isWaiting = try await !lookAheadAccounts(open).isEmpty
        guard isWaiting else { return }
        let paid = try await paidAddresses(open)
        try await storeTurn.withTurn {
            guard isOpen(open.wallet) else { return }
            for account in try await lookAheadAccounts(open) {
                let floor = try floors(open).floorOf(account)
                let paidIndex = try await highestPaidIndex(of: account, floor: floor, in: open.wallet, paid: paid)
                let left = floor.map { floor in paidIndex.map { floor > $0 ? floor - $0 : 0 } ?? floor + 1 } ?? 0
                guard left < Self.watchOnlyLookAheadLeft else { continue }
                let index = min((paidIndex ?? 0) + Self.watchOnlyPreReveal, Self.maxRevealIndex)
                guard floor.map({ index > $0 }) ?? true else { continue }
                try raiseMainFloor(open, account, to: index)
                try await Self.reveal(open.wallet, account, to: index)
                Logger.info("Revealed \(account.floorKey) further, up to \(index)", context: Self.context)
            }
        }
    }

    private func lookAheadAccounts(_ open: OpenedWallet) async throws -> [OnchainAccount] {
        let floors = try floors(open)
        return try await Self.loadedAccounts(open.wallet).filter { $0.accountIndex > 0 && !floors.isScanOwed($0) }
    }

    /// The addresses the wallet's transactions pay. bitkit-core does not tell which addresses were used, so they come
    /// from the stored details, each transaction read once while the wallet is open.
    private func paidAddresses(_ open: OpenedWallet) async throws -> Set<String> {
        let known = opened?.readForLookAhead ?? []
        var read: Set<String> = []
        var addresses: Set<String> = []
        for transaction in try await open.wallet.listTransactions() where !known.contains(transaction.txid) {
            guard let details = await environment.transactionDetails(transaction.txid) else { continue }
            read.insert(transaction.txid)
            addresses.formUnion(details.outputs.compactMap(\.scriptpubkeyAddress))
        }
        guard isOpen(open.wallet) else { throw OnchainWalletNotOpen() }
        opened?.readForLookAhead.formUnion(read)
        opened?.paidAddresses.formUnion(addresses)
        return opened?.paidAddresses ?? []
    }

    /// Looks only where a paid address would call for a raise: at the last addresses up to the floor, and past it as
    /// far as a payment can have moved the wallet since.
    private func highestPaidIndex(
        of account: OnchainAccount, floor: UInt32?, in wallet: any OnchainWalletHandle, paid: Set<String>
    ) async throws -> UInt32? {
        guard !paid.isEmpty else { return nil }
        // They are derived again only when the floor moved, which is when a payment came near enough to it
        if let known = opened?.lookAheadAddresses[account], known.floor == floor {
            return known.indexes.filter { paid.contains($0.key) }.values.max()
        }
        let start = floor.map { $0 > Self.watchOnlyLookAheadLeft ? $0 - Self.watchOnlyLookAheadLeft : 0 } ?? 0
        let infos = try await wallet.addressInfosForAccount(
            addressType: account.addressType.core, accountIndex: account.accountIndex, keychain: .external, startIndex: start,
            count: Self.watchOnlyLookAheadLeft + Self.watchOnlyPreReveal
        )
        let indexes = Dictionary(infos.map { ($0.address, $0.index) }, uniquingKeysWith: max)
        opened?.lookAheadAddresses[account] = (floor, indexes)
        return indexes.filter { paid.contains($0.key) }.values.max()
    }

    private func raiseWatchOnlyFloor(
        _ open: OpenedWallet, _ account: OnchainAccount, to index: UInt32, isLoaded: Bool,
        then: (OnchainWalletFloors) -> OnchainWalletFloors
    ) async throws {
        // Before the wallet has the addresses, so that a death in between costs a scan and not an address. A scan
        // that runs now does not count for the account either, see `scan`.
        opened?.reveals[account, default: 0] += 1
        let wasScanned = try floors(open).scanned.contains(account.floorKey)
        try updateFloors(open) { $0.unscanned(account) }
        if isLoaded {
            do {
                // The wallet before the floor: a floor of a loaded account is only ever an index the wallet accepted
                try await Self.reveal(open.wallet, account, to: index)
            } catch {
                // Nothing of it is handed out and the floor stays, so the scan the account had stands. A reveal that
                // fails at every try would otherwise cost a scan each time.
                if wasScanned {
                    try updateFloors(open) { $0.scannedStill(account) }
                }
                throw error
            }
        }
        try updateFloors(open) { then($0.raise(account, to: index)) }
    }

    // MARK: - Import of ldk-node's indexes

    /// Reads from VSS how far ldk-node revealed the receive addresses of each account, and makes those indexes the
    /// floors. ldk-node kept that only in VSS, and it handed out addresses the app never saw (for channel closes and
    /// refunds), so nothing on the device can stand in for it.
    ///
    /// It does nothing for a wallet that is new, and nothing once every account was imported, so it can be called at
    /// any time. `sync` calls it. Throws when the indexes could not be read; the import then stays pending, and the
    /// wallet completes with a sync after it, or with its scan. It deletes and writes nothing in VSS.
    ///
    /// `reread` reads the accounts that were imported before as well. It is for an app that still runs ldk-node
    /// beside this wallet: the node reveals addresses on its own, and each start has to pick up the ones since the
    /// last read. An account whose index went up owes a sync, a watch-only one a scan.
    ///
    /// - An account ldk-node has no index for revealed nothing there.
    /// - Account 0 of every address type is asked for each time.
    /// - An answer that can never change does not hold the wallet: a store with nothing of ldk-node in it, which is
    ///   also what a store of another wallet looks like, a value that cannot be decrypted or decoded, and an index
    ///   above `maxRevealIndex`, which no wallet reaches and which is refused before it becomes a floor. The wallet
    ///   then owes the recovery scan, its accounts count as imported and hand out no address until that scan covered
    ///   them. A watch-only account gets the floor `watchOnlyPreReveal` in that case.
    /// - Only a failure that can pass keeps the import pending: no connection, no answer in time, a rejected login,
    ///   a server error.
    func importLdkIndexes(reread: Bool = false) async throws {
        let open = try requireOpen()
        guard try reread || floors(open).importOwed else { return }
        try await open.importTurn.withTurn { try await importPending(open, reread: reread) }
    }

    /// Before each start of ldk-node, which may write an index of its own: what the import reads after this is no longer the
    /// index of a restored wallet. An import that is still owed after a restore gets `ldkImportGrace` to end first.
    func nodeStarts(walletIndex: Int) async {
        if let floors = try? floorStore.load(walletIndex: walletIndex), floors.isRestored, !floors.nodeStarted,
           opened?.walletIndex == walletIndex
        {
            let task = Task { try await importLdkIndexes() }
            _ = try? await OnchainLdkIndexImport.withDeadline(environment.ldkImportGrace) { try await task.value }
        }
        // Also when it cannot be written: every later write of the record brings it along
        startedNodes.insert(walletIndex)
        do {
            // Also for a wallet that did not open. In a turn, so not between the steps of an answer that is applied
            _ = try await storeTurn.withTurn {
                try floorStore.update(walletIndex: walletIndex) { $0.map { nodeStarted($0, walletIndex) } }
            }
        } catch {
            Logger.error("Failed to record the start of the node: \(Self.redacted(error))", context: Self.context)
        }
    }

    private func nodeStarted(_ floors: OnchainWalletFloors, _ walletIndex: Int) -> OnchainWalletFloors {
        guard startedNodes.contains(walletIndex) else { return floors }
        var copy = floors
        copy.nodeStarted = true
        return copy
    }

    /// Waits for an import that is running, and answers whether one was. No scan starts beside it.
    func waitForRunningImport() async -> Bool {
        guard let open = opened, open.work.imports > 0 else { return false }
        await open.importTurn.withTurn {}
        return true
    }

    /// Makes the indexes reserved for contacts floors now, after a backup brought them, and not at the next address.
    func applyReservations() async throws {
        let open = try requireOpen()
        try await storeTurn.withTurn {
            try await applyReservedIndexesLogged(open, Self.loadedAccounts(open.wallet))
        }
    }

    /// What is known and owed of the open wallet, for what the app shows and lets the user do.
    func facts() async throws -> OnchainWalletFacts {
        let open = try requireOpen()
        let accounts = try await Self.loadedAccounts(open.wallet)
        let floors = try floors(open)
        return OnchainWalletFacts(
            syncedOnce: floors.syncedOnce,
            completeOnce: floors.completeOnce,
            // The scan loads the address types that are still to be looked at, see `runOwedScan`
            scanOwed: accounts.contains(where: floors.isScanOwed) || offTypesToLoad(floors, loaded: accounts).contains {
                !isGivenUp($0.addressType)
            },
            importOwed: accounts.contains(where: floors.isImportOwed),
            syncOwed: accounts.contains(where: floors.isSyncOwed),
            isAddressUndecided: accounts.contains { floors.restoredIndexes[$0.floorKey] != nil },
            isRestored: floors.isRestored,
            offTypesLookOwed: floors.owesOffTypesLook
        )
    }

    private func importDuringSync(_ open: OpenedWallet) async {
        do {
            try await open.importTurn.withTurn {
                // Read in the turn: a sync that waited for a failed import does not try again right after it.
                // A time further away than the pause comes from a clock that was set back.
                if let importRetryAt = opened?.importRetryAt, case let wait = importRetryAt.timeIntervalSince(environment.now()),
                   wait > 0, wait <= Self.importRetryInterval
                {
                    return
                }
                try await importPending(open)
            }
        } catch is OnchainWalletNotOpen {
            // Stopped or wiped meanwhile: there is nothing left to import for
        } catch {
            Logger.warn("Import of ldk-node's address indexes is pending: \(Self.redacted(error))", context: Self.context)
        }
    }

    private func importPending(_ open: OpenedWallet, reread: Bool = false) async throws {
        // No scan starts meanwhile: an index that arrives during one makes it count for nothing
        open.work.imports += 1
        defer { open.work.imports -= 1 }
        do {
            let pending = try await accountsToImport(open, reread: reread)
            guard !pending.isEmpty else { return }
            let owesImport = try floors(open).importOwed
            let walletIndex = open.walletIndex
            guard let mnemonic = try environment.mnemonic(walletIndex) else { throw OnchainWalletOpenError.mnemonicNotFound }
            let passphrase = try environment.passphrase(walletIndex).flatMap { $0.isEmpty ? nil : $0 }
            // The stored seed may have been replaced since the open, as a restore does. Indexes of another seed
            // must not become floors of this wallet.
            guard Self.seedMark(mnemonic, passphrase) == open.seedMark else { throw OnchainLdkImportError.seedChanged }
            let suffixes = OnchainLdkIndexImport.storageSuffixes(pending)
            let reader = environment.readLdkIndexes
            // `nil` when the store has no answer and never will
            var indexes: [String: OnchainLdkRevealIndex]?
            var noAnswer = OnchainLdkImportError.emptyStore
            do {
                let answer = try await OnchainLdkIndexImport.withDeadline(environment.ldkImportTimeout) {
                    try await reader(walletIndex, suffixes, mnemonic, passphrase)
                }
                let bySuffix = try OnchainLdkIndexImport.bySuffix(answer, asked: suffixes)
                indexes = bySuffix.values.allSatisfy { $0.state == .absent } ? nil : bySuffix
            } catch let error as OnchainLdkImportError where error.isFinal {
                noAnswer = error
            }
            try await storeTurn.withTurn {
                let loaded = try await Self.loadedAccounts(open.wallet)
                // One account that fails does not hold back the others
                var firstError: Error?
                for account in pending {
                    // `nil` also for an account whose value could not be read beside others that could
                    let entry = indexes?[account.ldkStorageSuffix]
                    if case let .unreadable(reason) = entry?.state {
                        // The client's text has no index in it. Digits are masked all the same, so that none
                        // reaches the log if that ever changes.
                        let masked = String(reason.map { $0.isNumber ? "#" : $0 })
                        Logger.error("Could not read ldk-node's index of \(account.floorKey): \(masked)", context: Self.context)
                    }
                    let stored = entry?.storedIndexes
                    do {
                        try await applyImport(
                            open, account, stored, isLoaded: loaded.contains(account), isWatchOnly: account.accountIndex > 0,
                            isUnused: entry?.isUnused == true
                        )
                    } catch let error as OnchainWalletNotOpen {
                        throw error
                    } catch {
                        firstError = firstError ?? error
                    }
                }
                if let firstError {
                    throw firstError
                }
            }
            if opened?.wallet === open.wallet {
                opened?.importRetryAt = nil
            }
            if indexes == nil, owesImport {
                Logger.error("No index of ldk-node to import (\(noAnswer)): the recovery scan stands in", context: Self.context)
            } else if indexes == nil {
                Logger.info("Read ldk-node's address indexes again and found none (\(noAnswer))", context: Self.context)
            } else {
                Logger.info("Imported ldk-node's address indexes of \(pending.count) accounts", context: Self.context)
            }
        } catch {
            // Not for a wallet that was opened meanwhile: its first sync tries
            if opened?.wallet === open.wallet {
                opened?.importRetryAt = environment.now().addingTimeInterval(Self.importRetryInterval)
            }
            throw error
        }
    }

    /// Account 0 of every address type, loaded or not, the loaded accounts and the watch-only accounts on record, as
    /// far as they were not imported, or all of them for `reread`. Empty for a wallet that owes no import.
    private func accountsToImport(_ open: OpenedWallet, reread: Bool) async throws -> [OnchainAccount] {
        try await storeTurn.withTurn {
            let floors = try floors(open)
            guard reread || floors.importOwed else { return [] }
            // Also the watch-only accounts that did not load: their floor is there when they do
            let accounts = try await OnchainLdkIndexImport.mainAccounts + Self.loadedAccounts(open.wallet)
                + watchOnlyAccountsOnRecord(open.walletIndex)
            var pending: [OnchainAccount] = []
            for account in accounts where (reread || floors.isImportOwed(account)) && !pending.contains(account) {
                pending.append(account)
            }
            return pending
        }
    }

    private func watchOnlyAccountsOnRecord(_ walletIndex: Int) -> [OnchainAccount] {
        ((try? environment.watchOnlyAccounts(walletIndex)) ?? []).compactMap { record in
            AddressType.from(string: record.addressType).map { OnchainAccount(addressType: $0, accountIndex: record.accountIndex) }
        }
    }

    /// One account's part of the import, in the service's store turn. An account above 0 is a watch-only one: that
    /// is decided from its index and not from the account store, which may fail to read. `stored` is what ldk-node
    /// stored for it, and `nil` when the store has no answer. Every step is written when it is done, so an import that dies or fails
    /// half way goes on from there, and one that is repeated changes nothing.
    private func applyImport(
        _ open: OpenedWallet, _ account: OnchainAccount, _ stored: [UInt32]?, isLoaded: Bool, isWatchOnly: Bool, isUnused: Bool
    ) async throws {
        let floors = try floors(open)
        // No answer says nothing new about an account that was imported
        guard stored != nil || floors.isImportOwed(account) else { return }
        let inRange = (stored ?? []).filter { $0 <= Self.maxRevealIndex }
        var index = inRange.max()
        var isIndexed = index != nil
        if stored == nil || inRange.count < (stored ?? []).count {
            if stored != nil {
                // Not an index a wallet reaches. As a floor it would slow every later open, and it says nothing true
                // about what was handed out. An index in range beside it still counts.
                Logger.error("Refused the index ldk-node stored for \(account.floorKey): out of range", context: Self.context)
            }
            let isRefusal = stored != nil && !floors.refusedIndex.contains(account.floorKey)
            if isRefusal {
                // A scan that runs now does not cover it either
                opened?.reveals[account, default: 0] += 1
            }
            // What ldk-node handed out is not known, so the widest scan stands in for it
            try updateFloors(open) {
                let floors = $0.requireGap(OnchainWalletFloors.recoveryGap).unindexed(account)
                return isRefusal ? floors.refusedIndex(account) : floors
            }
            isIndexed = false
            if isWatchOnly {
                index = max(index ?? 0, Self.watchOnlyPreReveal)
            }
        } else if floors.refusedIndex.contains(account.floorKey), index != nil {
            try updateFloors(open) { $0.acceptedIndex(account) }
        }
        if let restored = floors.plausibleRestoredIndex(account, above: index), restored <= Self.maxRevealIndex {
            index = max(index ?? 0, restored)
        }
        guard let index, floors.floorOf(account).map({ index > $0 }) ?? true else {
            // ldk-node revealed nothing of this account, or nothing above its floor, so no scan is owed for it
            try updateFloors(open) { $0.imported(account, isIndexed: isIndexed, isUnused: isUnused) }
            return
        }
        // A sync that runs now does not ask for these addresses, see `recordSync`
        opened?.importRaises += 1
        try await raiseFloor(open, account, to: index, isLoaded: isLoaded) { $0.imported(account, isIndexed: isIndexed) }
    }

    /// Decides on the indexes a backup named that were too far above the import, once the account had its scan: one that is
    /// at most as far above a paid address or the floor as the scan looked becomes the floor, and any other is dropped for
    /// good. Each sync that leaves one undecided counts, for whatever reason, and the last one drops it.
    private func settleRestoredIndexes(_ open: OpenedWallet, isAnotherSync: Bool) async {
        do {
            try await decideRestoredIndexes(open)
        } catch {
            Logger.warn("The backup's address indexes are not decided: \(Self.redacted(error))", context: Self.context)
        }
        guard isAnotherSync else { return }
        do {
            try await storeTurn.withTurn {
                for account in try await accountsToSettle(open) {
                    if try updateFloors(open, { $0.leftUndecided(account) }).restoredIndexes[account.floorKey] == nil {
                        Logger.warn("Dropped the backup's address index of \(account.floorKey): undecided too long", context: Self.context)
                    }
                }
            }
        } catch {
            Logger.warn("Failed to count an undecided address index: \(Self.redacted(error))", context: Self.context)
        }
    }

    private func decideRestoredIndexes(_ open: OpenedWallet) async throws {
        guard try await !accountsToSettle(open).isEmpty else { return }
        let paid = try await paidAddresses(open)
        let isRead = try await open.wallet.listTransactions().allSatisfy { opened?.readForLookAhead.contains($0.txid) ?? false }
        guard try await !hasUnappliedEvents(), isRead else {
            // It may be the payment near an index
            Logger.warn("The backup's address indexes are not decided: a payment cannot be read", context: Self.context)
            return
        }
        try await storeTurn.withTurn {
            for account in try await accountsToSettle(open) {
                let floors = try floors(open)
                guard let index = floors.restoredIndexes[account.floorKey] else { continue }
                var isTaken = floors.plausibleRestoredIndex(account, above: nil) != nil && index <= Self.maxRevealIndex
                if !isTaken {
                    isTaken = try await isNearPaidAddress(index, of: account, in: open.wallet, paid: paid)
                }
                if isTaken {
                    try await raiseFloor(open, account, to: index, isLoaded: true) { $0.withoutRestoredIndex(account) }
                } else {
                    Logger.warn("Dropped the backup's address index of \(account.floorKey): no payment near it", context: Self.context)
                    try updateFloors(open) { $0.withoutRestoredIndex(account) }
                }
            }
        }
    }

    private func accountsToSettle(_ open: OpenedWallet) async throws -> [OnchainAccount] {
        let floors = try floors(open)
        guard !floors.restoredIndexes.isEmpty else { return [] }
        return try await Self.loadedAccounts(open.wallet).filter { floors.restoredIndexes[$0.floorKey] != nil && !floors.isScanOwed($0) }
    }

    private func isNearPaidAddress(
        _ index: UInt32, of account: OnchainAccount, in wallet: any OnchainWalletHandle, paid: Set<String>
    ) async throws -> Bool {
        guard index <= Self.maxRevealIndex else { return false }
        let start = index - min(index, OnchainWalletFloors.recoveryGap)
        return try await wallet.addressInfosForAccount(
            addressType: account.addressType.core, accountIndex: account.accountIndex, keychain: .external, startIndex: start,
            count: index - start + 1
        ).contains { paid.contains($0.address) }
    }

    // MARK: - The addresses that received coins

    /// bitkit-core answers nothing else, a send included, while it derives the addresses of one call.
    private static let paidLookStep: UInt32 = 100

    /// Puts the highest receive index of each loaded main account that received coins on record, for the backup. Called after a
    /// sync, which does not wait for it. It looks only when the transactions or the accounts changed since the last look, and
    /// again after the next sync when a transaction could not be read.
    func recordPaidIndexes() async {
        do {
            let open = try requireOpen()
            guard !open.work.isLookingForPaid else { return }
            open.work.isLookingForPaid = true
            defer { open.work.isLookingForPaid = false }
            let accounts = try await Self.loadedAccounts(open.wallet).filter { $0.accountIndex == 0 }
            let txids = try await open.wallet.listTransactions().map(\.txid)
            let look = Self.digest(ofLookAt: accounts, txids)
            let lastLook: String? = try await storeTurn.withTurn { () throws -> String? in try self.floors(open).paidLook }
            guard !txids.isEmpty, lastLook != look else { return }
            let start = ContinuousClock.now
            let paid = try await paidAddresses(open)
            let isWhole = opened?.readForLookAhead.isSuperset(of: txids) ?? false
            var indexes: [OnchainAccount: UInt32] = [:]
            for account in accounts {
                indexes[account] = try await highestPaidReceiveIndex(open, account, paid: paid)
            }
            try await storeTurn.withTurn {
                _ = try updateFloors(open) { stored in
                    var floors = stored
                    for (account, index) in indexes {
                        floors = floors.paid(account, at: index)
                    }
                    floors.paidLook = isWhole ? look : nil
                    return floors
                }
            }
            let (seconds, attoseconds) = start.duration(to: .now).components
            Logger.info(
                "Looked for paid addresses in \(seconds * 1000 + attoseconds / 1_000_000_000_000_000) ms: \(txids.count) transactions",
                context: Self.context
            )
        } catch {
            Logger.warn("The paid addresses are not on record: \(Self.redacted(error))", context: Self.context)
        }
    }

    private static func digest(ofLookAt accounts: [OnchainAccount], _ txids: [String]) -> String {
        let text = (accounts.map(\.floorKey).sorted() + txids.sorted()).joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Looks as far past the floor and the highest paid address as the recovery scan does. Each address is derived once while
    /// the wallet is open.
    private func highestPaidReceiveIndex(_ open: OpenedWallet, _ account: OnchainAccount, paid: Set<String>) async throws -> UInt32? {
        let record: OnchainWalletFloors = try await storeTurn.withTurn { () throws -> OnchainWalletFloors in try self.floors(open) }
        let floor: UInt32 = record.floorOf(account) ?? 0
        var highest: UInt32? = record.paidIndexes[account.floorKey]
        var look = opened?.paidLooks[account] ?? PaidLook(next: highest.map { $0 + 1 } ?? 0)
        while true {
            for (address, index) in look.indexes where paid.contains(address) {
                highest = max(highest ?? 0, index)
            }
            let known: UInt32 = max(floor, highest ?? 0)
            let end: UInt32 = min(known, Self.maxRevealIndex) + OnchainWalletFloors.recoveryGap
            guard look.next <= end else { break }
            let infos: [OnchainAddressInfo] = try await open.wallet.addressInfosForAccount(
                addressType: account.addressType.core, accountIndex: 0, keychain: .external, startIndex: look.next,
                count: min(end - look.next + 1, Self.paidLookStep)
            )
            guard isOpen(open.wallet) else { throw OnchainWalletNotOpen() }
            guard !infos.isEmpty else { break }
            for info in infos {
                look.indexes[info.address] = info.index
                look.next = max(look.next, info.index + 1)
            }
        }
        opened?.paidLooks[account] = look
        return highest
    }

    // MARK: - The look at the address types that are off

    /// How often one run of the app tries to load a type for the look.
    static let maxTypeLoads = 3

    /// The used address types that are switched off and not loaded, while the look at them is owed. Money of the wallet may be
    /// there: a payment an earlier version of the app sent has no record in bitkit-core, and its coins can come back at any
    /// time. Reserved indexes that cannot be read may be of any type.
    private func offTypesToLoad(_ floors: OnchainWalletFloors, loaded: [OnchainAccount]) -> [OnchainAccount] {
        guard floors.owesOffTypesLook else { return [] }
        let decided = opened?.decidedTypes ?? []
        let reserved = try? environment.reservedIndexes()
        return OnchainLdkIndexImport.mainAccounts.filter {
            let type = $0.addressType
            guard !loaded.contains($0), !isOn(type), !decided.contains(type) else { return false }
            return !floors.isUnused($0) || reserved?.keys.contains(type) ?? true
        }
    }

    private func isGivenUp(_ type: AddressType) -> Bool {
        opened?.failedTypeLoads[type, default: 0] ?? 0 >= Self.maxTypeLoads
    }

    private func isOn(_ type: AddressType) -> Bool {
        let settings = environment.addressTypes()
        return type == settings.selected || settings.monitored.contains(type)
    }

    /// Loads the types to look at, beside those that are on. One that did not load `maxTypeLoads` times is tried again when
    /// the wallet is opened the next time. Until then the look stays owed, no type can be switched off and nothing unlisted is
    /// hidden, and the wallet's view counts as complete for the types that are loaded.
    private func loadOffTypes(_ open: OpenedWallet) async throws {
        for account in try await offTypesToLoad(floors(open), loaded: Self.loadedAccounts(open.wallet))
            where !isGivenUp(account.addressType)
        {
            do {
                try await loadAccount(account) {
                    guard !isOn(account.addressType) else { return }
                    try await $0.addAddressTypeToMonitor(addressType: account.addressType.core)
                    // Set before anything after it can fail: only this keeps the type apart from those that are on
                    opened?.lookedTypes.append(account.addressType)
                    opened?.lookBeganAt = opened?.lookBeganAt ?? environment.now()
                    // A type that had its scan before the app ended may have been paid since
                    try updateFloors(open) { $0.isScanOwed(account) ? $0 : $0.oweSync(account) }
                }
            } catch let error as OnchainWalletNotOpen {
                throw error
            } catch {
                if opened?.wallet === open.wallet, opened?.lookedTypes.contains(account.addressType) != true {
                    opened?.failedTypeLoads[account.addressType, default: 0] += 1
                }
                Logger.error("Failed to load \(account.floorKey) for a look: \(Self.redacted(error))", context: Self.context)
            }
        }
    }

    /// The loaded types that are off, once the wallet has looked everywhere for coins of them and its events are applied.
    /// Nil when nothing is to be decided, or not yet. The caller turns on those in use and ends the look with
    /// `endOffTypesLook`. An app that dies before that loads them again at the next start.
    func offTypesLook() async throws -> OnchainOffTypesLook? {
        let open = try requireOpen()
        return try await storeTurn.withTurn {
            guard let current = opened, current.wallet === open.wallet else { return nil }
            let floors = try floors(open)
            guard floors.owesOffTypesLook else { return nil }
            let loaded = try await Self.loadedAccounts(open.wallet)
            let isScanned = !loaded.contains { $0.accountIndex == 0 && (floors.isScanOwed($0) || floors.isSyncOwed($0)) }
            let missing = offTypesToLoad(floors, loaded: loaded).map(\.addressType)
            guard isScanned, missing.allSatisfy(isGivenUp), try await !hasUnappliedEvents() else { return nil }
            let types = current.lookedTypes.filter { !isOn($0) }
            // With a type that did not load the look cannot end, only the others are decided
            guard missing.isEmpty || !types.isEmpty else { return nil }
            return OnchainOffTypesLook(types: types, beganAt: current.lookBeganAt)
        }
    }

    /// Unloads the looked-at types that are still off, and records that the look of this store is done, unless a type did not
    /// load: then the next open looks at them again. Throws, with the look
    /// still owed, when one cannot be unloaded or got money meanwhile. bitkit-core keeps the data of an unloaded type.
    func endOffTypesLook() async throws {
        let open = try requireOpen()
        try await storeTurn.withTurn {
            for type in opened?.lookedTypes ?? [] {
                if !isOn(type), try await open.wallet.listMonitoredAddressTypes().contains(type.core) {
                    guard try await balance(account: OnchainAccount(addressType: type)).totalSats == 0 else { throw AddressTypeInUse() }
                    try await open.wallet.removeAddressTypeFromMonitor(addressType: type.core)
                }
                opened?.lookedTypes.removeAll { $0 == type }
                opened?.decidedTypes.insert(type)
            }
            guard try await offTypesToLoad(floors(open), loaded: Self.loadedAccounts(open.wallet)).isEmpty else { return }
            try updateFloors(open) {
                var floors = $0
                floors.offTypesLooked = true
                return floors
            }
        }
    }

    /// bitkit-core stores what it found as events first, and the details of a transaction come with them.
    func hasUnappliedEvents() async throws -> Bool {
        try await !wallet().listPendingEvents(limit: 1).isEmpty
    }

    // MARK: - Address types and accounts

    /// The primary address type first, without those that are only loaded for a look.
    /// Waits for a wallet that is being opened.
    func monitoredAddressTypes() async throws -> [AddressType] {
        try await storeTurn.withTurn {
            let types = try await wallet().listMonitoredAddressTypes().map(AddressType.init(core:))
            return types.filter { !(opened?.lookedTypes.contains($0) ?? false) }
        }
    }

    func setPrimaryAddressType(_ type: AddressType) async throws {
        try await loadAccount(OnchainAccount(addressType: type)) {
            try await $0.setPrimaryAddressType(addressType: type.core)
            opened?.lookedTypes.removeAll { $0 == type }
        }
    }

    func addMonitoredAddressType(_ type: AddressType) async throws {
        try await loadAccount(OnchainAccount(addressType: type)) {
            guard opened?.lookedTypes.contains(type) != true else {
                // Loaded already, and from now on for good
                opened?.lookedTypes.removeAll { $0 == type }
                return
            }
            try await $0.addAddressTypeToMonitor(addressType: type.core)
        }
    }

    func removeMonitoredAddressType(_ type: AddressType) async throws {
        try await wallet().removeAddressTypeFromMonitor(addressType: type.core)
    }

    /// The loaded accounts at index 1 and above.
    func accounts() async throws -> [OnchainAccount] {
        try await wallet().listOnchainWalletAccounts().map(OnchainAccount.init(core:))
    }

    /// Loads a watch-only account. bitkit-core refuses an `xpub` that this wallet's seed does not give.
    ///
    /// `revealToIndex` reveals the account's receive addresses up to that index in the same turn, for a caller that gives
    /// addresses out in advance. It works in every state, unlike `revealReceiveAddresses`: a new account owes a scan
    /// anyway, and this way one scan covers the account and what was revealed. No address comes out of it; the
    /// account hands one out when `newAddress` would. An index above `maxRevealIndex` is refused with
    /// `OnchainRevealLimitError` before the account is loaded.
    func addAccount(_ account: OnchainAccount, xpub: String, revealToIndex: UInt32? = nil) async throws {
        if let revealToIndex, revealToIndex > Self.maxRevealIndex {
            throw OnchainRevealLimitError()
        }
        try await loadAccount(account) {
            try await $0.addOnchainWalletAccount(addressType: account.addressType.core, accountIndex: account.accountIndex, xpub: xpub)
        } then: { open in
            guard let index = revealToIndex, try self.floors(open).floorOf(account).map({ index > $0 }) ?? true else { return }
            try await self.raiseFloor(open, account, to: index, isLoaded: true) { $0 }
        }
    }

    func removeAccount(_ account: OnchainAccount) async throws {
        try await wallet().removeOnchainWalletAccount(addressType: account.addressType.core, accountIndex: account.accountIndex)
    }

    // MARK: - Transactions

    /// The chain's height at the wallet's last sync, nil before the first one.
    func tipHeight() async throws -> UInt32? {
        let height = try await wallet().status().tipHeight
        return height > 0 ? height : nil
    }

    /// Every transaction the wallet lists, in lower case, with the height of its block, 0 while unconfirmed.
    func listedTransactions() async throws -> [String: UInt32] {
        try await Dictionary(
            wallet().listTransactions().map { ($0.txid.lowercased(), $0.isConfirmed ? $0.confirmationHeight ?? 0 : 0) },
            uniquingKeysWith: { max($0, $1) }
        )
    }

    /// The whole list as bitkit-core gives it.
    func transactions() async throws -> [OnchainWalletTransaction] {
        try await wallet().listTransactions()
    }

    // MARK: - Coins and quotes

    func spendableOutputs() async throws -> [OnchainUtxo] {
        try await wallet().listSpendableOutputs().map(OnchainUtxo.init(core:))
    }

    func selectUtxos(
        targetSats: UInt64, satsPerVByte: UInt64, algorithm: OnchainCoinSelection, from: [OnchainOutpoint]?
    ) async throws -> [OnchainUtxo] {
        try await wallet().selectUtxosWithAlgorithm(
            targetAmountSats: targetSats,
            feeRate: Self.feeRate(satsPerVByte: satsPerVByte),
            algorithm: algorithm.core,
            utxos: from?.map(\.core)
        ).map(OnchainUtxo.init(core:))
    }

    func totalFee(address: String, amountSats: UInt64, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?) async throws -> UInt64 {
        try await wallet().calculateTotalFee(
            address: address, amountSats: amountSats, feeRate: Self.feeRate(satsPerVByte: satsPerVByte), utxosToSpend: utxos?.map(\.core)
        )
    }

    // MARK: - Sending

    nonisolated var currentWalletIndex: Int {
        sendingMirror.walletIndex
    }

    nonisolated var sendingWallet: AnyObject? {
        sendingMirror.wallet
    }

    nonisolated func beforeWalletStops(_ action: @escaping () async -> Void) {
        sendingMirror.setBeforeStop(action)
    }

    func prepareSend(
        address: String, amountSats: UInt64, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?, deadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend {
        try await readySender().prepareSend(
            address: address, amountSats: amountSats, satsPerVByte: satsPerVByte, utxos: utxos, deadline: deadline
        )
    }

    func prepareSendAll(
        address: String, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?, deadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend {
        try await readySender().prepareSendAll(address: address, satsPerVByte: satsPerVByte, utxos: utxos, deadline: deadline)
    }

    func prepareRetry(_ attempt: OnchainSendAttempt, satsPerVByte: UInt64, deadline: PaykitPreciseInstant?) async throws -> PreparedOnchainSend {
        try await readySender().prepareRetry(attempt, satsPerVByte: satsPerVByte, deadline: deadline)
    }

    func prepareCancel(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSend {
        try await readySender().prepareCancel(attempt)
    }

    func prepareCancelWithRemainingCoins(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSend {
        try await readySender().prepareCancel(attempt, onlyRemaining: true)
    }

    func canCancelWithRemainingCoins(_ attempt: OnchainSendAttempt, syncsFirst: Bool) async throws -> Bool {
        guard attempt.canCancelWithRemainingCoins, attempt.walletId == OnchainSendAttemptService.walletId(index: currentWalletIndex),
              await environment.readiness().isViewComplete
        else { return false }
        if syncsFirst {
            try await syncBeforeCancel()
        }
        guard let missing = try await readySender().missingCoins(attempt), await areTypesOn(missing),
              await environment.readiness().isViewComplete,
              try await confirmedSpender(of: attempt.recoveryContext?.inputs ?? [], notIn: attempt.candidateTxids) == nil
        else { return false }
        return try await !isCoinGone(attempt)
    }

    /// A type that is switched off does not show its coins: one of those only seems to be missing.
    private func areTypesOn(_ coins: Set<OnchainOutpoint>) async -> Bool {
        let types = environment.addressTypes()
        for coin in coins {
            guard let type = await OnchainSpentTypes.type(of: coin, details: environment.transactionDetails),
                  type == types.selected || types.monitored.contains(type)
            else { return false }
        }
        return true
    }

    func prepareBumpFeeByRbf(txid: String, satsPerVByte: UInt64) async throws -> PreparedOnchainSend {
        try await readySender().prepareBumpFeeByRbf(txid: txid, satsPerVByte: satsPerVByte)
    }

    func prepareAccelerateByCpfp(txid: String, satsPerVByte: UInt64) async throws -> PreparedOnchainSend {
        try await readySender().prepareAccelerateByCpfp(txid: txid, satsPerVByte: satsPerVByte)
    }

    func pendingBroadcasts() async throws -> [OnchainBroadcastEntry] {
        try await sender(requireOpen()).pendingBroadcasts()
    }

    func sendAgain(txid: String, deadline: PaykitPreciseInstant?) async throws -> OnchainSendOutcome {
        try await readySender().broadcastAgain(txid, deadline: deadline)
    }

    func broadcastStatus(txids: [String]) async throws -> OnchainBroadcastStatus {
        try await sender(requireOpen()).broadcastStatus(txids: txids)
    }

    /// Syncs first: only a fresh view shows that no transaction of the payment is at the server. Throws
    /// `OnchainScanRunning` as it is while a scan runs, for the server is not the reason then.
    func candidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt) async throws -> Bool {
        guard attempt.walletId == OnchainSendAttemptService.walletId(index: currentWalletIndex) else { return false }
        try await syncBeforeCancel()
        return try await readySender().candidatesNeverReachedNetwork(attempt)
    }

    private func syncBeforeCancel() async throws {
        do {
            try await sync()
        } catch let error as OnchainScanRunning {
            throw error
        } catch {
            throw OnchainSendAbandonError.syncUnavailable
        }
    }

    func confirmedSpender(of coins: [OnchainOutpoint], notIn candidates: Set<String>) async throws -> OnchainSpender? {
        try await sender(requireOpen()).confirmedSpender(of: coins, notIn: candidates)
    }

    /// Only the view of a sync that succeeded in this run of the app can tell: a height from before a reorg cannot.
    func isCoinGone(_ attempt: OnchainSendAttempt) async throws -> Bool {
        guard attempt.walletId == OnchainSendAttemptService.walletId(index: currentWalletIndex),
              await environment.readiness().isViewFresh
        else { return false }
        return try await readySender().isCoinGone(attempt)
    }

    /// The one check every prepare, fee bump and child passes: the wallet sends nothing before it was complete once,
    /// because until then it may not know the transactions an earlier app sent. A scan that is still owed can only
    /// find coins the wallet does not know, and those stay where they are.
    private func readySender() async throws -> OnchainCoreSend {
        let open = try requireOpen()
        guard try floors(open).completeOnce else { throw OnchainWalletScanOwed() }
        return sender(open)
    }

    private func sender(_ open: OpenedWallet) -> OnchainCoreSend {
        OnchainCoreSend(
            wallet: open.wallet,
            isOpen: { [weak self] in await self?.isOpen(open.wallet) == true },
            cancelAddress: { [weak self] attempt in
                guard let self else { throw OnchainWalletNotOpen() }
                return try await cancelAddress(for: attempt, of: open.wallet)
            },
            storedDetails: environment.transactionDetails,
            spenderMemory: spenderMemory,
            requestSync: environment.requestSync
        )
    }

    /// One address per cancelled attempt, so that building a cancel again reveals no further address. Kept while the
    /// wallet is open; a new one after a restart costs one address.
    ///
    /// While the primary account hands out no address, for an owed scan or sync or for reservations that cannot be read,
    /// it pays to the address of one of the coins it spends.
    private func cancelAddress(for attempt: OnchainSendAttempt, of wallet: any OnchainWalletHandle) async throws -> String {
        let attemptId = attempt.id
        if let known = cancelAddresses[attemptId] {
            return known
        }
        let address: String
        do {
            address = try await newAddress(account: nil).address
        } catch where error is OnchainWalletScanOwed || error is OnchainReservedIndexesUnreadable {
            // A coin the wallet does not list cannot be spent by the cancel either
            guard let own = try await Self.addressOfOwnCoin(of: attempt, in: wallet) else { throw OnchainWalletError.UtxoNotSpendable }
            address = own
        }
        guard isOpen(wallet) else { throw OnchainWalletNotOpen() }
        // Another cancel of the attempt may have stored its address while this one waited
        if let known = cancelAddresses[attemptId] {
            return known
        }
        cancelAddresses[attemptId] = address
        return address
    }

    /// The address of one of the attempt's coins that the wallet lists, a coin on the change keychain first. It is
    /// revealed and the wallet's own, which is not known of any other address before the scan.
    private static func addressOfOwnCoin(of attempt: OnchainSendAttempt, in wallet: any OnchainWalletHandle) async throws -> String? {
        let inputs = Set(attempt.recoveryContext?.inputs ?? [])
        let coins = try await wallet.listSpendableOutputs().filter { $0.address != nil && inputs.contains(OnchainUtxo(core: $0).outpoint) }
        return (coins.first { $0.keychain == .internal } ?? coins.first)?.address
    }

    /// What a send of everything, or of `utxos`, would pay and deliver now, and what it would leave in the wallet.
    func quoteSendAll(address: String, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?) async throws -> OnchainSendAllQuote {
        let quote = try await wallet().quoteSendAll(
            address: address, feeRate: Self.feeRate(satsPerVByte: satsPerVByte), utxosToSpend: utxos?.map(\.core)
        )
        return OnchainSendAllQuote(
            feeSats: quote.feeSats,
            recipientAmountSats: quote.recipientAmountSats,
            leftOutInputs: quote.leftOutInputs,
            leftOutSats: quote.leftOutSats
        )
    }

    func cpfpFeeRate(parentTxid: String, ownSatsPerVByte: UInt64?) async throws -> UInt64 {
        let open = try wallet()
        do {
            do {
                return try await Self.satsPerVByteCeil(open.calculateCpfpFeeRate(parentTxid: parentTxid, urgent: true, destinationAddress: nil))
            } catch OnchainWalletError.FeeEstimateUnavailable {
                guard let ownSatsPerVByte, ownSatsPerVByte > 0 else { throw OnchainWalletError.FeeEstimateUnavailable }
                Logger.info("The server has no fee estimate, using the app's rate for the boost", context: Self.context)
                return try await Self.satsPerVByteCeil(open.calculateCpfpFeeRateForTarget(
                    parentTxid: parentTxid, targetFeeRate: Self.feeRate(satsPerVByte: ownSatsPerVByte), destinationAddress: nil
                ))
            }
        } catch OnchainWalletError.TransactionFeeUnknown {
            // No rate for both together can be told, so the child pays the app's rate for itself
            guard let ownSatsPerVByte, ownSatsPerVByte > 0 else { throw OnchainWalletError.TransactionFeeUnknown }
            Logger.info("The fee of the received payment is not known, boosting it at the app's rate", context: Self.context)
            return ownSatsPerVByte
        }
    }

    // MARK: - Fee rates

    private static let satPerKwuPerSatPerVByte: UInt64 = 250

    /// bitkit-core takes sat per 1000 weight units. A rate too high for 64 bits saturates, and bitkit-core refuses it.
    static func feeRate(satsPerVByte: UInt64) -> OnchainFeeRate {
        let (rate, overflow) = satsPerVByte.multipliedReportingOverflow(by: satPerKwuPerSatPerVByte)
        return OnchainFeeRate(satPerKwu: overflow ? .max : rate)
    }

    static func satsPerVByteCeil(_ rate: OnchainFeeRate) -> UInt64 {
        rate.satPerKwu / satPerKwuPerSatPerVByte + (rate.satPerKwu % satPerKwuPerSatPerVByte == 0 ? 0 : 1)
    }

    // MARK: - Open

    private func requireOpen() throws -> OpenedWallet {
        guard let opened else { throw OnchainWalletNotOpen() }
        return opened
    }

    private func wallet() throws -> any OnchainWalletHandle {
        try requireOpen().wallet
    }

    private func openLocked(walletIndex: Int) async throws -> OnchainWalletOpenResult {
        // In the store turn, which the wipe's step waits for
        guard await environment.allowsOpen() else { throw OnchainWalletOpenError.wipePending }
        // A failed stop is kept in `unstopped` and tried again when the store turns out to be in use
        try? await stopLocked()
        let request = try openRequest(walletIndex: walletIndex)
        try markLostStore(request)
        return try await openMarked(request)
    }

    private func openMarked(_ request: OpenRequest) async throws -> OnchainWalletOpenResult {
        let walletIndex = request.walletIndex
        let store = try await openStore(request)
        do {
            // Before the record is adopted and any address can leave. A mark that stayed would call the wallet new
            // again after it was used.
            try createdMark.delete(walletIndex: walletIndex)
            var failedAccounts = request.unsupportedAccounts
            if store.accountsLeftOut {
                failedAccounts += await addAccountsOneByOne(store.wallet, request.accounts)
            }
            for failure in failedAccounts {
                Logger.error("Failed to load watch-only account \(failure.recordId): \(Self.redacted(failure.error))", context: Self.context)
            }
            var floors = try await adoptFloors(store.wallet, walletIndex: walletIndex)
            let accounts = try await Self.loadedAccounts(store.wallet)
            do {
                // Before the first scan, so that one scan covers them too
                let reserved = try reservedAboveFloor(floors, accounts)
                if !reserved.isEmpty {
                    floors = try floorStore.update(walletIndex: walletIndex) { stored in
                        reserved.reduce(stored ?? floors) { $0.reserved($1.0, upTo: $1.1) }
                    } ?? floors
                }
            } catch is OnchainReservedIndexesUnreadable {
                logUnreadableReservations()
            }
            var accountsBelowFloor: [OnchainAccount] = []
            for account in accounts {
                do {
                    try await Self.revealToFloor(store.wallet, floors, account)
                } catch {
                    // Balance and history do not need the reveal. `newAddress` tries it again for this account and
                    // hands out nothing until it works.
                    Logger.error("Failed to reveal \(account.floorKey) to its floor: \(Self.redacted(error))", context: Self.context)
                    accountsBelowFloor.append(account)
                }
            }
            // bitkit-core opened the store although the caller was cancelled; the wallet is stopped below
            try Task.checkCancellation()
            let owedScanStopGap = accounts.contains(where: floors.isScanOwed) ? floors.requiredGap : nil
            let importPending = accounts.contains(where: floors.isImportOwed)
            opened = OpenedWallet(
                wallet: store.wallet, walletIndex: walletIndex, walletTag: floors.walletTag,
                seedMark: Self.seedMark(request.mnemonic, request.passphrase), floors: floors.floors
            )
            Logger.info(
                "Opened on-chain wallet \(walletIndex), owed stop gap \(owedScanStopGap.map(String.init) ?? "none"), import pending \(importPending)",
                context: Self.context
            )
            return OnchainWalletOpenResult(
                replacedCorruptStore: store.replacedCorruptStore,
                owedScanStopGap: owedScanStopGap,
                importPending: importPending,
                accountsBelowFloor: accountsBelowFloor,
                failedAccounts: failedAccounts,
                accountStoreError: request.accountStoreError
            )
        } catch {
            // A wallet that is not handed over must not keep the store
            await stopHandle(store.wallet)
            throw error
        }
    }

    private func openRequest(walletIndex: Int) throws -> OpenRequest {
        guard !environment.isRestorePending() else { throw OnchainWalletOpenError.restorePending }
        guard let mnemonic = try environment.mnemonic(walletIndex) else { throw OnchainWalletOpenError.mnemonicNotFound }
        // An empty passphrase is no passphrase
        let passphrase = try environment.passphrase(walletIndex).flatMap { $0.isEmpty ? nil : $0 }

        var accounts: [OpenRequest.Account] = []
        var unsupportedAccounts: [OnchainAccountLoadFailure] = []
        var accountStoreError: Error?
        do {
            for record in try environment.watchOnlyAccounts(walletIndex) {
                if let addressType = AddressType.from(string: record.addressType) {
                    let config = OnchainWalletAccountConfig(addressType: addressType.core, accountIndex: record.accountIndex, xpub: record.xpub)
                    accounts.append(OpenRequest.Account(recordId: record.id, config: config))
                } else {
                    unsupportedAccounts.append(OnchainAccountLoadFailure(recordId: record.id, error: OnchainWalletOpenError.unsupportedAccount))
                }
            }
        } catch {
            // The records cannot be read, so the wallet opens without them and says so
            Logger.error("Failed to read watch-only accounts: \(Self.redacted(error))", context: Self.context)
            accountStoreError = error
        }

        let storeUrl = environment.storeUrl(walletIndex)
        try environment.prepareStoreDirectory(storeUrl)
        return OpenRequest(
            walletIndex: walletIndex,
            mnemonic: mnemonic,
            passphrase: passphrase,
            isCreatedHere: createdMark.matches(walletIndex: walletIndex, mnemonic: mnemonic, passphrase: passphrase),
            config: Self.walletConfig(environment.addressTypes()),
            accounts: accounts,
            unsupportedAccounts: unsupportedAccounts,
            accountStoreError: accountStoreError,
            electrumUrl: environment.electrumUrl(),
            storePath: storeUrl.path
        )
    }

    /// The account 0 part of the config. Unconfirmed payments of others count as spendable, as in ldk-node.
    static func walletConfig(_ addressTypes: (selected: AddressType, monitored: [AddressType])) -> OnchainWalletConfig {
        var monitored: [AddressType] = []
        for type in addressTypes.monitored where type != addressTypes.selected && !monitored.contains(type) {
            monitored.append(type)
        }
        return OnchainWalletConfig(
            addressType: addressTypes.selected.core,
            addressTypesToMonitor: monitored.map(\.core),
            onchainWalletAccounts: [],
            includeUntrustedPendingInSpendable: true
        )
    }

    private func openStore(_ request: OpenRequest) async throws -> OpenedStore {
        var accounts = request.accounts.map(\.config)
        var replacedCorruptStore = false
        var stoppedLeftovers = false
        for _ in 0 ..< Self.maxOpenAttempts {
            // No wallet is open between two attempts, so ending here leaves none behind
            try Task.checkCancellation()
            do {
                var config = request.config
                config.onchainWalletAccounts = accounts
                // bitkit-core does not end this call early when the caller is cancelled, so the wallet it opens always
                // comes back here and can be stopped
                let wallet = try await core.open(request.mnemonic, request.passphrase, config, request.electrumUrl, request.storePath)
                return OpenedStore(
                    wallet: wallet,
                    replacedCorruptStore: replacedCorruptStore,
                    accountsLeftOut: accounts.count < request.accounts.count
                )
            } catch let error as OnchainWalletError {
                switch error {
                case let .StoreCorrupt(reason) where !replacedCorruptStore:
                    Logger.error("On-chain store of wallet \(request.walletIndex) is corrupt: \(Self.redacted(reason))", context: Self.context)
                    try await deleteCorruptStore(request)
                    replacedCorruptStore = true
                case .StoreInUse where !stoppedLeftovers:
                    stoppedLeftovers = true
                    await stopUnstopped()
                case .StoreInUse:
                    throw OnchainWalletOpenError.storeInUse
                case .SeedMismatch, .NetworkMismatch:
                    throw OnchainWalletOpenError.storeOfAnotherWallet
                case let .StoreUnsupportedVersion(found):
                    throw OnchainWalletOpenError.appUpdateRequired(storeVersion: found)
                case .StoreCorrupt, .InvalidMnemonic, .InvalidServerUrl:
                    // None of these is about a watch-only account, and a second corrupt store is not deleted
                    throw error
                default:
                    guard !accounts.isEmpty else { throw error }
                    // The error does not say which account it is about, so the wallet opens without the watch-only
                    // ones and they are loaded one by one after it, which names the ones that fail
                    Logger.error("Failed to open on-chain wallet with watch-only accounts: \(Self.redacted(error))", context: Self.context)
                    accounts = []
                }
            }
        }
        // Every failure above either ends the open or can happen once
        throw OnchainWalletOpenError.storeInUse
    }

    /// Written before the store is opened: afterwards a new store looks like the one that was lost. bitkit-core opens
    /// a missing or empty store file as a new store, without an error.
    ///
    /// The gap a seed that is not new owes is written here too, apart from the rest, because whether the record is of
    /// this wallet is known only once it is open. It is set at every open, so none is left over from an earlier one.
    private func markLostStore(_ request: OpenRequest) throws {
        let storeExists = core.storeExists(request.storePath)
        if !storeExists {
            deleteStrayMovedJournal(request)
        }
        let walletIndex = request.walletIndex
        try floorStore.update(walletIndex: walletIndex) { floors in
            var marked: OnchainWalletFloors
            if let floors, floors.walletTag == nil, request.isCreatedHere, !storeExists {
                // No open of this seed ended, and nothing of it is there that could be lost
                marked = OnchainWalletFloors()
            } else if let floors, storeExists || !floors.isOfAStore {
                marked = floors
            } else if let floors {
                // The record is of a wallet that had a store, and the store is gone or empty. What took it may have
                // put back an old floor file too, as a device backup does.
                Logger.error("Lost on-chain store of wallet \(walletIndex)", context: Self.context)
                marked = floors.withLostStore()
            } else if storeExists {
                // A store without its record: what was handed out and what was scanned is not known
                Logger.error("Found on-chain store of wallet \(walletIndex) without its floors", context: Self.context)
                marked = .lost
            } else {
                // The first open. The empty record says that the store which follows is new.
                marked = OnchainWalletFloors()
                marked.nodeIndexCurrent = !request.isCreatedHere && environment.ldkNodeRan(walletIndex)
            }
            marked.requestedGap = request.isCreatedHere ? nil : OnchainWalletFloors.recoveryGap
            return marked
        }
    }

    /// The only place that deletes a store because of an error. That the store is lost is written before it goes, so
    /// it is known however far the rest gets. A failure to write it leaves the store where it is.
    private func deleteCorruptStore(_ request: OpenRequest) async throws {
        try floorStore.update(walletIndex: request.walletIndex) { ($0 ?? OnchainWalletFloors()).withLostStore() }
        Logger.error("Deleting corrupt on-chain store of wallet \(request.walletIndex)", context: Self.context)
        deleteStrayMovedJournal(request)
        try await core.deleteStore(request.storePath)
        // The store that follows numbers its events from the start
        try await pump.forgetFailures(walletIndex: request.walletIndex)
    }

    /// See `OnchainStoreFiles`. The open does not depend on it: only a store that is moved aside later does.
    private func deleteStrayMovedJournal(_ request: OpenRequest) {
        do {
            try core.deleteStrayMovedJournal(request.storePath)
        } catch {
            Logger.warn("Failed to delete a left moved journal: \(Self.redacted(error))", context: Self.context)
        }
    }

    private func addAccountsOneByOne(_ wallet: any OnchainWalletHandle, _ accounts: [OpenRequest.Account]) async -> [OnchainAccountLoadFailure] {
        var failures: [OnchainAccountLoadFailure] = []
        for account in accounts {
            do {
                try await wallet.addOnchainWalletAccount(
                    addressType: account.config.addressType, accountIndex: account.config.accountIndex, xpub: account.config.xpub
                )
            } catch {
                failures.append(OnchainAccountLoadFailure(recordId: account.recordId, error: error))
            }
        }
        return failures
    }

    // MARK: - Floors

    /// The record gets the tag of the wallet that opened. A record that has it already is this wallet's: what it owes
    /// is owed, and the requested gap is discarded. For any other record the request is applied, with the import: the
    /// seed was used before and not created here, so ldk-node may have run it.
    ///
    /// A record with another tag is of another seed or network: a wipe removed that wallet's store and not its record.
    /// Its floors, its scans and its gap say nothing about this wallet. A record with floors and no tag is not one this
    /// service wrote, and whose floors they are is not known: they are dropped, and the wallet owes the recovery scan
    /// as after a lost store.
    private func adoptFloors(_ wallet: any OnchainWalletHandle, walletIndex: Int) async throws -> OnchainWalletFloors {
        let tag = try await Self.walletTag(wallet)
        let adopted = try floorStore.update(walletIndex: walletIndex) { floors in
            var own = floors.flatMap { $0.walletTag == nil || $0.walletTag == tag ? $0 : nil }
            if let untagged = own, untagged.walletTag == nil, !untagged.floors.isEmpty {
                // They may as well be this wallet's, so what it handed out is no longer known
                own = untagged.withLostRecord()
                own?.floors = [:]
            }
            if floors != nil, own?.floors != floors?.floors {
                Logger.warn("Dropped floors of another wallet at index \(walletIndex)", context: Self.context)
            }
            var kept = (own ?? OnchainWalletFloors()).withoutFloorsAbove(Self.maxIndex)
            kept.walletTag = tag
            kept.requestedGap = nil
            guard floors?.walletTag != tag, let requestedGap = floors?.requestedGap else { return kept.completeWhenNothingIsOwed() }
            // Nothing else in a record that no open of this wallet adopted is taken over
            var used = OnchainWalletFloors(walletTag: tag)
            used.nodeIndexCurrent = kept.nodeIndexCurrent
            used.isRestored = kept.isRestored
            used.nodeStarted = kept.nodeStarted
            used.restoredIndexes = kept.restoredIndexes
            return used.requireGap(requestedGap).oweImport()
        }
        return adopted ?? .lost
    }

    /// The record of the open wallet. One that is gone while the wallet is open was lost, and is not started again
    /// as if nothing had been handed out or owed.
    private func floors(_ open: OpenedWallet) throws -> OnchainWalletFloors {
        try updateFloors(open) { $0 }
    }

    @discardableResult
    private func updateFloors(_ open: OpenedWallet, _ transform: (OnchainWalletFloors) -> OnchainWalletFloors) throws -> OnchainWalletFloors {
        // Not for a wallet that was stopped or wiped meanwhile: this would bring back the record a wipe removed
        guard opened?.wallet === open.wallet else { throw OnchainWalletNotOpen() }
        let updated = try floorStore.update(walletIndex: open.walletIndex) {
            // A record that was lost while the wallet is open gets back the floors and the tag this session knows.
            // Without the tag another seed would take the floors for its own.
            var floors = $0 ?? .lost
            floors.floors.merge(opened?.floors ?? [:]) { max($0, $1) }
            floors.walletTag = open.walletTag
            return transform(nodeStarted(floors, open.walletIndex))
        } ?? .lost
        opened?.floors = updated.floors
        return updated
    }

    /// Loads an account and reveals it up to its floor in one turn, so that no address comes from it in between.
    /// bitkit-core keeps the stored data of an account that was unloaded, so one that was scanned stays scanned.
    private func loadAccount(
        _ account: OnchainAccount, _ load: (any OnchainWalletHandle) async throws -> Void,
        then: (OpenedWallet) async throws -> Void = { _ in }
    ) async throws {
        try await storeTurn.withTurn {
            let open = try requireOpen()
            try await load(open.wallet)
            try applyReservedIndexesLogged(open, [account])
            // When this fails the account stays loaded, and `newAddress` reveals again before it hands anything out
            try await Self.revealToFloor(open.wallet, floors(open), account)
            try await then(open)
        }
    }

    /// Makes the indexes that are reserved for contacts floors of the loaded main accounts, so that the wallet gives
    /// none of them to somebody else and its scan looks beyond them. A restore brings them, and another device on the
    /// wallet. It hands out nothing, so it works while a scan is owed. The caller reveals up to the floors after it.
    ///
    /// Called in the store turn. Throws `OnchainReservedIndexesUnreadable` when they cannot be read.
    private func applyReservedIndexes(_ open: OpenedWallet, _ accounts: [OnchainAccount]) throws {
        for (account, index) in try reservedAboveFloor(floors(open), accounts) {
            // See `recordSync`
            opened?.importRaises += 1
            try raiseMainFloor(open, account, to: index)
        }
    }

    /// The reserved indexes above the floors, of main accounts: watch-only ones have no reservations.
    private func reservedAboveFloor(_ floors: OnchainWalletFloors, _ accounts: [OnchainAccount]) throws -> [(OnchainAccount, UInt32)] {
        let accounts = accounts.filter { $0.accountIndex == 0 }
        guard !accounts.isEmpty else { return [] }
        let reserved: [AddressType: UInt32]
        do {
            reserved = try environment.reservedIndexes()
        } catch {
            throw OnchainReservedIndexesUnreadable()
        }
        return accounts.compactMap { account in
            guard let index = reserved[account.addressType], floors.floorOf(account).map({ index > $0 }) ?? true else { return nil }
            guard index <= Self.maxRevealIndex else {
                Logger.error("Refused the reserved index of \(account.floorKey): out of range", context: Self.context)
                return nil
            }
            return (account, index)
        }
    }

    /// For the steps that hand out nothing: they go on without the reserved indexes, and `newAddress` asks again.
    private func applyReservedIndexesLogged(_ open: OpenedWallet, _ accounts: [OnchainAccount]) throws {
        do {
            try applyReservedIndexes(open, accounts)
        } catch is OnchainReservedIndexesUnreadable {
            logUnreadableReservations()
        }
    }

    private func logUnreadableReservations() {
        Logger.error("The indexes reserved for contacts cannot be read: no new address until they can", context: Self.context)
    }

    /// Reveals at every open, load, scan and new address, with no record of what was revealed before: bitkit-core
    /// ignores an index at or below the one its store has, and a record could say "revealed" about a store that was
    /// replaced since.
    private static func revealToFloor(_ wallet: any OnchainWalletHandle, _ floors: OnchainWalletFloors, _ account: OnchainAccount) async throws {
        guard let floor = floors.floorOf(account) else { return }
        try await reveal(wallet, account, to: floor)
    }

    /// One call of bitkit-core goes a limited way ahead (10,000) and names how far. This goes there and asks again,
    /// while that gets further, and stops between two steps when the caller was cancelled.
    private static func reveal(_ wallet: any OnchainWalletHandle, _ account: OnchainAccount, to index: UInt32) async throws {
        var reachedIndex: UInt32?
        while true {
            do {
                return try await wallet.revealReceiveAddressesToAccount(
                    addressType: account.addressType.core, accountIndex: account.accountIndex, index: index
                )
            } catch let OnchainWalletError.RevealLimitExceeded(maxIndex) {
                if let reachedIndex, maxIndex <= reachedIndex {
                    throw OnchainRevealLimitError()
                }
                try Task.checkCancellation()
                try await wallet.revealReceiveAddressesToAccount(
                    addressType: account.addressType.core, accountIndex: account.accountIndex, index: maxIndex
                )
                reachedIndex = maxIndex
            }
        }
    }

    /// Tells the wallets of two seeds or networks apart without storing anything of either: a hash of an account
    /// public key. The key itself is never logged or stored by the app.
    /// New in every process, never stored or logged, so that the mark says nothing outside it.
    private static let seedSalt = Data((0 ..< 32).map { _ in UInt8.random(in: .min ... .max) })

    private static func seedMark(_ mnemonic: String, _ passphrase: String?) -> String {
        let seed = seedSalt + Data(mnemonic.utf8) + [0] + Data((passphrase ?? "").utf8)
        return SHA256.hash(data: seed).map { String(format: "%02x", $0) }.joined()
    }

    private static func walletTag(_ wallet: any OnchainWalletHandle) async throws -> String {
        let xpub = try await wallet.exportOnchainWalletAccountXpub(addressType: .nativeSegwit, accountIndex: 0)
        return SHA256.hash(data: Data(xpub.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func primaryAccount(_ wallet: any OnchainWalletHandle) async throws -> OnchainAccount {
        guard let primary = try await wallet.listMonitoredAddressTypes().first else { throw OnchainWalletNotOpen() }
        return OnchainAccount(addressType: AddressType(core: primary))
    }

    private static func loadedAccounts(_ wallet: any OnchainWalletHandle) async throws -> [OnchainAccount] {
        let mainAccounts = try await wallet.listMonitoredAddressTypes().map { OnchainAccount(addressType: AddressType(core: $0)) }
        return try await mainAccounts + wallet.listOnchainWalletAccounts().map(OnchainAccount.init(core:))
    }

    // MARK: - Logs

    /// An error as it goes to the log. bitkit-core's errors carry no key today, but their text comes from the
    /// libraries below it, so anything shaped like an extended key, a transaction id or a SegWit address is cut out.
    static func redacted(_ error: Error) -> String {
        redacted(String(describing: error))
    }

    static func redacted(_ text: String) -> String {
        [
            ("[A-Za-z]p(ub|rv)[1-9A-HJ-NP-Za-km-z]{20,}", "<key>"), ("\\b[0-9A-Fa-f]{64}\\b", "<txid>"),
            ("\\b(bc|tb|bcrt)1[0-9a-z]{20,}", "<address>"),
        ].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: .regularExpression) }
    }

    // MARK: - Stop

    private func stopLocked() async throws {
        guard let current = opened else { return }
        // A send kept for a renewed approval is dropped while its wallet can still free its coins
        await sendingMirror.beforeStop?()
        opened = nil
        if let error = await stopHandle(current.wallet) {
            throw error
        }
    }

    @discardableResult
    private func stopHandle(_ wallet: any OnchainWalletHandle) async -> Error? {
        do {
            try await wallet.stop()
            return nil
        } catch {
            unstopped.append(wallet)
            Logger.error("Failed to stop on-chain wallet: \(Self.redacted(error))", context: Self.context)
            return error
        }
    }

    private func stopUnstopped() async {
        let wallets = unstopped
        unstopped = []
        for wallet in wallets {
            await stopHandle(wallet)
        }
    }
}

// MARK: - Results and errors

/// What `OnchainWalletService.open` did besides opening.
struct OnchainWalletOpenResult {
    /// The store could not be read and was replaced by a new one.
    var replacedCorruptStore = false
    /// Not `nil` while a loaded account hands out no address, see `OnchainWalletScanOwed`.
    var owedScanStopGap: UInt32?
    /// True while what ldk-node handed out of a loaded account is not known.
    var importPending = false
    /// The accounts that could not be revealed to their floor. Each hands out no address until that works.
    var accountsBelowFloor: [OnchainAccount] = []
    /// The watch-only accounts that did not load. The wallet is open without them.
    var failedAccounts: [OnchainAccountLoadFailure] = []
    /// Why the watch-only accounts could not be read. The wallet is open without any of them.
    var accountStoreError: Error?
}

/// A watch-only account the wallet was opened without, by the id of its record.
struct OnchainAccountLoadFailure {
    let recordId: UUID
    let error: Error
}

enum OnchainWalletOpenError: Error, Equatable {
    /// A wallet restore has not finished, so the settings the wallet opens with are not final.
    case restorePending
    /// A wipe is asked for, which would not delete a store that is made after its own step.
    case wipePending
    case mnemonicNotFound
    /// The store was written with another seed or for another network. It is left as it is.
    case storeOfAnotherWallet
    /// The store was written by a newer version of the app. It is left as it is.
    case appUpdateRequired(storeVersion: UInt32)
    /// The store stayed in use after the wallets this service knows of were stopped.
    case storeInUse
    /// The record names an address type the wallet does not have.
    case unsupportedAccount
}

struct OnchainWalletNotOpen: Error {}

/// The seed was used before this store existed, or a store of it was lost. For an address: no full scan has covered the
/// account since, or no sync since its floor rose, and its next address could be one that was handed out, or paid,
/// before. For a send: the wallet has not looked everywhere once, see `OnchainWalletFloors.completeOnce`.
struct OnchainWalletScanOwed: Error, Equatable {
    /// Nothing can be sent either, for the same reason.
    var refusesSends = true
}

/// A full scan of the wallet is running, and no sync until it ended.
struct OnchainScanRunning: Error, Equatable {}

/// Which receive indexes are reserved for contacts cannot be read, so the next address could be one of them. No
/// address is handed out; balance, sends and scans go on.
struct OnchainReservedIndexesUnreadable: Error, Equatable {}

/// What `OnchainWalletService.facts` answers.
struct OnchainWalletFacts: Equatable, Sendable {
    /// The wallet's own balance can be shown.
    let syncedOnce: Bool
    /// The wallet may send.
    let completeOnce: Bool
    /// A loaded account owes a full scan, so more may be found.
    let scanOwed: Bool
    /// What ldk-node handed out of a loaded account is not known.
    let importOwed: Bool
    /// The floor of a loaded account rose, and it hands out no address before the next sync.
    let syncOwed: Bool
    /// A loaded account hands out no address until a sync decided on the index a backup named. It asks for no sync.
    var isAddressUndecided = false
    /// The wallet was restored from its recovery phrase on this phone.
    var isRestored = false
    /// It is not decided yet which of the address types that are off have to be on, see `OnchainWalletService.offTypesLook`.
    var offTypesLookOwed = false
}

/// What `OnchainWalletService.offTypesLook` answers.
struct OnchainOffTypesLook: Equatable, Sendable {
    let types: [AddressType]
    /// Nil when no type was loaded for the look.
    var beganAt: Date?
}

/// The index is further than `revealReceiveAddresses` takes, or the wallet did not get closer to it.
struct OnchainRevealLimitError: Error, Equatable {}

struct OnchainSendAllQuote: Equatable, Sendable {
    let feeSats: UInt64
    /// What arrives at the address.
    let recipientAmountSats: UInt64
    /// Coins that stay in the wallet because each costs more in fee than it holds, and their value.
    let leftOutInputs: UInt32
    let leftOutSats: UInt64
}

private struct OpenedWallet {
    let wallet: any OnchainWalletHandle
    let walletIndex: Int
    /// The tag the record got at the open.
    let walletTag: String?
    /// A salted hash of the seed the wallet was opened with. Kept in memory only.
    let seedMark: String
    /// A failed import is not tried again by a sync before this. It ends with the wallet: a new open tries at once.
    var importRetryAt: Date?
    /// One import at a time for this wallet. A wallet opened later has its own, and so does not wait for a read that
    /// is still on the network for this one.
    let importTurn = OnchainTurnGate()
    /// The floors as this session last read or wrote them.
    var floors: [String: UInt32]
    /// How often an account came to owe a scan that one that runs now does not pay for. Changed during the service's
    /// store turn, as the two below.
    var reveals: [OnchainAccount: Int] = [:]
    /// How often the floor of a main account rose. A sync or scan that runs now does not pay for the sync it then owes.
    var floorRaises: [OnchainAccount: Int] = [:]
    /// The address types that are off and loaded only to be looked at, and when the first of them was loaded.
    var lookedTypes: [AddressType] = []
    var lookBeganAt: Date?
    /// How often a type failed to load, and the types that were decided although the look cannot end for that.
    var failedTypeLoads: [AddressType: Int] = [:]
    var decidedTypes: Set<AddressType> = []
    /// How often an import or the reservation ledger raised a floor. A sync that runs now does not make the wallet
    /// complete.
    var importRaises = 0
    /// The transactions whose outputs are in `paidAddresses`, see `extendWatchOnlyLookAhead` and `recordPaidIndexes`.
    var readForLookAhead: Set<String> = []
    var paidAddresses: Set<String> = []
    /// The addresses of each watch-only account in which a payment would call for a raise, and the floor they go with.
    var lookAheadAddresses: [OnchainAccount: (floor: UInt32?, indexes: [String: UInt32])] = [:]
    /// What was derived of each main account to look for paid addresses.
    var paidLooks: [OnchainAccount: PaidLook] = [:]
    /// Shared by every copy of this value. A wallet opened later has its own, so its syncs do not wait for the scan of
    /// a stopped one, which ends only at its next request.
    let work = NetworkWork()
}

/// The receive addresses of an account from the highest paid one on, and the first index that was not derived yet.
private struct PaidLook {
    var next: UInt32
    var indexes: [String: UInt32] = [:]
}

/// What runs on the network for one opened wallet. Only the service reads and changes it.
private final class NetworkWork: @unchecked Sendable {
    var isScanning = false
    /// Not on the network: see `recordPaidIndexes`.
    var isLookingForPaid = false
    /// Counts the scans on record, for a drain that has to know of one that ended meanwhile.
    var scansRecorded = 0
    /// Syncs that began and did not end, also those that wait for the import.
    var syncs = 0
    var serverChanges = 0
    /// The transactions known when each running sync began, while an account hands out addresses ahead of its scan.
    var txidsBeforeSync: [UUID: Set<String>] = [:]
    /// Imports that read ldk-node's indexes, also after the sync that began one went on without it.
    var imports = 0
}

/// What a sync covers: the accounts loaded when it began, revealed up to what was known by then.
private struct SyncView {
    let accounts: [OnchainAccount]
    /// Those that were at their floor, with their count of `floorRaises`.
    let atFloor: [OnchainAccount: Int]
    /// No account stayed below its floor or owed the import.
    let isWhole: Bool
    let importRaises: Int
    /// Those that hand out addresses before their scan, and the transactions of the wallet when there are any.
    let aheadOfScan: [OnchainAccount]
    let txids: Set<String>?
}

/// The counts of an account that was at its floor when a scan began.
private struct ReadyAccount {
    let reveals: Int
    let floorRaises: Int
}

private struct OpenedStore {
    let wallet: any OnchainWalletHandle
    let replacedCorruptStore: Bool
    let accountsLeftOut: Bool
}

/// It holds the mnemonic, the passphrase and the xpubs, so it shows none of its fields to `print`, string
/// interpolation or `dump`.
private struct OpenRequest: CustomReflectable {
    struct Account {
        let recordId: UUID
        let config: OnchainWalletAccountConfig
    }

    let walletIndex: Int
    let mnemonic: String
    let passphrase: String?
    /// The created mark is of this seed: no address of it was handed out on this installation.
    let isCreatedHere: Bool
    let config: OnchainWalletConfig
    let accounts: [Account]
    let unsupportedAccounts: [OnchainAccountLoadFailure]
    let accountStoreError: Error?
    let electrumUrl: String
    let storePath: String

    var customMirror: Mirror {
        Mirror(self, children: [])
    }
}

// MARK: - Seams

/// The calls of bitkit-core's `OnchainWallet` this service uses, so that a test can stand in for the wallet.
protocol OnchainWalletHandle: AnyObject, Sendable {
    func sync() async throws -> OnchainSyncResult
    func fullScan(stopGap: UInt32?) async throws -> OnchainSyncResult
    func setElectrumServer(electrumUrl: String) async throws
    func status() async throws -> OnchainWalletStatus
    func stop() async throws

    func listTransactions() async throws -> [OnchainWalletTransaction]
    func listPendingEvents(limit: UInt32) async throws -> [OnchainWalletEvent]
    func acknowledgeEvents(upToId: UInt64) async throws

    func balance() async throws -> OnchainWalletBalance
    func getBalanceForOnchainWalletAccount(addressType: OnchainAddressType, accountIndex: UInt32) async throws -> OnchainAddressTypeBalance

    func newAddressInfoForAccount(addressType: OnchainAddressType, accountIndex: UInt32) async throws -> OnchainAddressInfo
    func addressInfoForAccountAtIndex(
        addressType: OnchainAddressType, accountIndex: UInt32, keychain: OnchainKeychainKind, index: UInt32
    ) async throws -> OnchainAddressInfo
    func addressInfosForAccount(
        addressType: OnchainAddressType, accountIndex: UInt32, keychain: OnchainKeychainKind, startIndex: UInt32, count: UInt32
    ) async throws -> [OnchainAddressInfo]
    func revealReceiveAddressesToAccount(addressType: OnchainAddressType, accountIndex: UInt32, index: UInt32) async throws

    func listMonitoredAddressTypes() async throws -> [OnchainAddressType]
    func addAddressTypeToMonitor(addressType: OnchainAddressType) async throws
    func removeAddressTypeFromMonitor(addressType: OnchainAddressType) async throws
    func setPrimaryAddressType(addressType: OnchainAddressType) async throws
    func exportOnchainWalletAccountXpub(addressType: OnchainAddressType, accountIndex: UInt32) async throws -> String
    func addOnchainWalletAccount(addressType: OnchainAddressType, accountIndex: UInt32, xpub: String) async throws
    func removeOnchainWalletAccount(addressType: OnchainAddressType, accountIndex: UInt32) async throws
    func listOnchainWalletAccounts() async throws -> [OnchainWalletAccount]

    func listSpendableOutputs() async throws -> [OnchainWalletUtxo]
    func selectUtxosWithAlgorithm(
        targetAmountSats: UInt64, feeRate: OnchainFeeRate, algorithm: OnchainCoinSelectionAlgorithm, utxos: [OnchainOutPoint]?
    ) async throws -> [OnchainWalletUtxo]
    func calculateTotalFee(address: String, amountSats: UInt64, feeRate: OnchainFeeRate, utxosToSpend: [OnchainOutPoint]?) async throws -> UInt64
    func quoteSendAll(address: String, feeRate: OnchainFeeRate, utxosToSpend: [OnchainOutPoint]?) async throws -> BitkitCore.OnchainSendAllQuote
    func calculateCpfpFeeRate(parentTxid: String, urgent: Bool, destinationAddress: String?) async throws -> OnchainFeeRate
    func calculateCpfpFeeRateForTarget(
        parentTxid: String, targetFeeRate: OnchainFeeRate, destinationAddress: String?
    ) async throws -> OnchainFeeRate

    func listPendingBroadcasts() async throws -> [OnchainPendingBroadcast]
    func rebroadcastTransaction(txid: String) async throws -> OnchainRebroadcastResult
    func preparedSend(
        address: String, amountSats: UInt64, feeRate: OnchainFeeRate, utxos: [OnchainOutPoint]?
    ) async throws -> any PreparedOnchainSendProtocol
    func preparedSendAll(address: String, feeRate: OnchainFeeRate, utxos: [OnchainOutPoint]?) async throws -> any PreparedOnchainSendProtocol
    func preparedBump(txid: String, feeRate: OnchainFeeRate) async throws -> any PreparedOnchainSendProtocol
    func preparedChild(txid: String, feeRate: OnchainFeeRate, destinationAddress: String?) async throws -> any PreparedOnchainSendProtocol
}

/// The prepare calls return the object's protocol, so that a test can stand in for a prepared send too.
extension OnchainWallet: OnchainWalletHandle {
    func preparedSend(
        address: String, amountSats: UInt64, feeRate: OnchainFeeRate, utxos: [OnchainOutPoint]?
    ) async throws -> any PreparedOnchainSendProtocol {
        try await prepareSendToAddress(address: address, amountSats: amountSats, feeRate: feeRate, utxosToSpend: utxos)
    }

    func preparedSendAll(address: String, feeRate: OnchainFeeRate, utxos: [OnchainOutPoint]?) async throws -> any PreparedOnchainSendProtocol {
        try await prepareSendAllToAddress(address: address, feeRate: feeRate, utxosToSpend: utxos)
    }

    func preparedBump(txid: String, feeRate: OnchainFeeRate) async throws -> any PreparedOnchainSendProtocol {
        try await prepareBumpFeeByRbf(txid: txid, feeRate: feeRate)
    }

    func preparedChild(txid: String, feeRate: OnchainFeeRate, destinationAddress: String?) async throws -> any PreparedOnchainSendProtocol {
        try await prepareAccelerateByCpfp(txid: txid, feeRate: feeRate, destinationAddress: destinationAddress)
    }
}

/// The open wallet as the send journal reads it from outside the service's actor.
private final class OnchainSendingMirror: @unchecked Sendable {
    private let lock = NSLock()
    private var index = 0
    private weak var handle: AnyObject?
    private var stopAction: (() async -> Void)?

    var walletIndex: Int {
        lock.withLock { index }
    }

    var wallet: AnyObject? {
        lock.withLock { handle }
    }

    var beforeStop: (() async -> Void)? {
        lock.withLock { stopAction }
    }

    func set(walletIndex: Int?, wallet: AnyObject?) {
        lock.withLock {
            index = walletIndex ?? index
            handle = wallet
        }
    }

    func setBeforeStop(_ action: @escaping () async -> Void) {
        lock.withLock { stopAction = action }
    }
}

/// The calls of bitkit-core that take no wallet object.
struct OnchainWalletCore: Sendable {
    var open: @Sendable (
        _ mnemonic: String, _ passphrase: String?, _ config: OnchainWalletConfig, _ electrumUrl: String, _ storagePath: String
    ) async throws -> any OnchainWalletHandle
    var deleteStore: @Sendable (_ storagePath: String) async throws -> Void
    /// Whether the store directory holds a store file that is not empty.
    var storeExists: @Sendable (_ storagePath: String) -> Bool
    /// What an address holds, asked of the server at `electrumUrl`.
    var addressBalanceSats: @Sendable (_ address: String, _ electrumUrl: String) async throws -> UInt64
    /// See `OnchainStoreFiles`.
    var moveStoreAside: @Sendable (_ storagePath: String) throws -> Void = { try OnchainStoreFiles.moveStoreAside($0) }
    var deleteMovedStore: @Sendable (_ storagePath: String) throws -> Void = { try OnchainStoreFiles.deleteMovedStore($0) }
    var deleteStrayMovedJournal: @Sendable (_ storagePath: String) throws -> Void = { try OnchainStoreFiles.deleteStrayMovedJournal($0) }

    /// The file bitkit-core keeps a store in.
    static let storeFileName = "onchain_wallet.sqlite"

    static func live(network: BitkitCore.Network = Env.bitkitCoreNetwork) -> OnchainWalletCore {
        OnchainWalletCore(
            open: { mnemonic, passphrase, config, electrumUrl, storagePath in
                try await OnchainWallet.open(
                    mnemonic: mnemonic,
                    passphrase: passphrase,
                    network: network,
                    config: config,
                    electrumUrl: electrumUrl,
                    storagePath: storagePath
                )
            },
            deleteStore: { try await onchainWalletDeleteStore(storagePath: $0) },
            storeExists: {
                let file = URL(fileURLWithPath: $0).appendingPathComponent(storeFileName).path
                let size = (try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? UInt64
                return (size ?? 0) > 0
            },
            addressBalanceSats: { try await onchainGetAddressInfo(address: $0, electrumUrl: $1, network: network).balance }
        )
    }
}

/// What the wallet opens with: the seed, the settings and where its store is.
struct OnchainWalletEnvironment: Sendable {
    /// False from the moment a wipe is asked for until it ended.
    var allowsOpen: @MainActor @Sendable () -> Bool = { true }
    var isRestorePending: @Sendable () -> Bool
    var mnemonic: @Sendable (_ walletIndex: Int) throws -> String?
    var passphrase: @Sendable (_ walletIndex: Int) throws -> String?
    var addressTypes: @Sendable () -> (selected: AddressType, monitored: [AddressType])
    /// The records to load: tracked, and set up or being set up.
    var watchOnlyAccounts: @Sendable (_ walletIndex: Int) throws -> [WatchOnlyAccountRecord]
    /// The highest receive index of each address type that is reserved for a contact, here or on another device on the
    /// wallet. It must not wait for whoever reserves them, who waits for this wallet.
    var reservedIndexes: @Sendable () throws -> [AddressType: UInt32]
    var electrumUrl: @Sendable () -> String
    var storeUrl: @Sendable (_ walletIndex: Int) -> URL
    var prepareStoreDirectory: @Sendable (URL) throws -> Void
    /// Whether anything on the device says that ldk-node ran this wallet. It only tells an update in place from a
    /// restored seed, see `OnchainWalletFloors.nodeIndexCurrent`, and must never be true because of something the
    /// bitkit-core wallet wrote. The app's value is "ldk-node's directory of the wallet holds a file".
    var ldkNodeRan: @Sendable (_ walletIndex: Int) -> Bool
    var readLdkIndexes: OnchainLdkIndexReader
    /// How long the import waits for the VSS server, in seconds.
    var ldkImportTimeout: TimeInterval = 30
    /// How long a sync waits for the import, in seconds.
    var ldkImportGrace: TimeInterval = 3
    var now: @Sendable () -> Date = { Date() }
    /// The inputs and outputs the event pump stored for a transaction of the main wallet.
    var transactionDetails: @Sendable (_ txid: String) async -> BitkitCore.TransactionDetails? = { txid in
        let stored = try? await ServiceQueue.background(.core) { try BitkitCore.getTransactionDetails(walletId: WalletScope.default, txId: txid) }
        // A row without inputs and outputs is what the pump's write probe can leave: it counts as missing
        return stored.flatMap { $0.inputs.isEmpty && $0.outputs.isEmpty ? nil : $0 }
    }

    /// Marks the received activities of `parents` as boosted by the child.
    var linkCpfpChild: @Sendable (_ childTxid: String, _ parents: Set<String>) async -> Void = {
        await CoreService.shared.activity.linkCpfpChild($0, parents: $1)
    }

    /// Takes the child from the received activities of `parents`.
    var unlinkCpfpChild: @Sendable (_ childTxid: String, _ parents: Set<String>) async -> Void = {
        await CoreService.shared.activity.unlinkCpfpChild($0, parents: $1)
    }

    /// What the app knows of this wallet's last sync. Nothing is known by default.
    var readiness: @MainActor @Sendable () -> OnchainReadiness = { OnchainReadiness() }
    /// Asks for a sync after a payment was handed over again, or was found not to be dropped any more.
    var requestSync: @Sendable () -> Void = {}
    /// Called after each read of the wallet's events: after an open, a sync and a send.
    var eventsDrained: @Sendable () async -> Void = {}

    static let live: OnchainWalletEnvironment = .init(
        // A unit test that does not bring its own wallet must not get the one of the simulator it runs on
        allowsOpen: { !Env.isUnitTest && WipeCoordinator.shared.allowsWalletWork },
        isRestorePending: { BackupService.shared.hasPendingWalletRestore() },
        mnemonic: { try Keychain.loadString(key: .bip39Mnemonic(index: $0)) },
        passphrase: { try Keychain.loadString(key: .bip39Passphrase(index: $0)) },
        addressTypes: {
            let state = LightningService.addressTypeStateFromUserDefaults()
            return (state.selectedType, state.monitoredTypes)
        },
        watchOnlyAccounts: { try WatchOnlyAccountStore.enabledAccounts(for: $0) },
        reservedIndexes: { try PrivatePaykitAddressReservationStore.storedReservedIndexes() },
        electrumUrl: { ElectrumConfigService().getCurrentServer().fullUrl },
        storeUrl: { OnchainWalletStorage.storeUrl(walletIndex: $0) },
        prepareStoreDirectory: { try OnchainWalletStorage.prepareDirectory($0, isBackedUp: false) },
        ldkNodeRan: { OnchainLdkIndexImport.ldkNodeLeftFiles(walletIndex: $0) },
        readLdkIndexes: OnchainLdkIndexImport.liveReader,
        readiness: { OnchainReadinessSource.shared.current },
        requestSync: { Task { @MainActor in OnchainWalletStarter.shared.requestSync(afterChange: true) } },
        eventsDrained: { await OnchainOpenPayments.shared.refresh() }
    )
}

/// Where the wallet keeps its files: the app's own Application Support directory, not the app group.
///
/// - The notification extension cannot reach this directory, so it cannot open the store.
/// - iOS ends a suspended app that holds a file lock only for files in a shared container. A write to the store that
///   a suspension cuts in two therefore waits for the app to run again, or is rolled back by SQLite when the app is
///   ended for another reason, and needs no background task.
enum OnchainWalletStorage {
    static var rootUrl: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Tests run inside the app, so they get a directory of their own
        return Env.isUnitTest ? applicationSupport.appendingPathComponent("unit-tests") : applicationSupport
    }

    /// The directory of the bitkit-core wallet store. Only one open wallet may use it at a time.
    static func storeUrl(walletIndex: Int) -> URL {
        walletUrl(walletIndex).appendingPathComponent("onchain")
    }

    static func revealFloorsUrl(walletIndex: Int) -> URL {
        walletUrl(walletIndex).appendingPathComponent("onchain-floors").appendingPathComponent("reveal-floors.json")
    }

    static func createdMarkUrl(walletIndex: Int) -> URL {
        walletUrl(walletIndex).appendingPathComponent("onchain-created").appendingPathComponent("mark")
    }

    /// The events `OnchainEventPump` could not apply.
    static func eventFailuresUrl(walletIndex: Int) -> URL {
        walletUrl(walletIndex).appendingPathComponent("onchain-events").appendingPathComponent("failures.json")
    }

    private static func walletUrl(_ walletIndex: Int) -> URL {
        rootUrl.appendingPathComponent(Env.networkName).appendingPathComponent("wallet\(walletIndex)")
    }

    /// Creates the directory, if needed, with the settings its files take over.
    ///
    /// - Protection until the first unlock, like the keychain item of the seed: the wallet writes while the phone is
    ///   locked, when a sync that started before the lock ends, and stricter protection would fail those writes.
    /// - `isBackedUp` false keeps the directory out of iCloud and device backups. A store from a backup is older than
    ///   the wallet: it has revealed fewer addresses than were handed out, and it lacks the transactions sent since,
    ///   which the wallet needs to keep a payment from being made twice. A new store that is scanned is right; an old
    ///   one looks right and is not. The seed is not in a backup either, so a restored store would come without it.
    static func prepareDirectory(_ url: URL, isBackedUp: Bool) throws {
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: protection)
        try FileManager.default.setAttributes(protection, ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = !isBackedUp
        var url = url
        try url.setResourceValues(values)
    }
}

/// Lets one caller at a time through a section that suspends. A wait cannot be cancelled: the callers here stop and
/// delete wallets, which must not be skipped. It can have a limit.
final class OnchainTurnGate: @unchecked Sendable {
    /// Another caller kept the turn for longer than the limit. The work did not run.
    struct TimedOut: Error {}

    private let lock = NSLock()
    private var isTaken = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    func withTurn<T>(_ work: () async throws -> T) async rethrows -> T {
        _ = await take(UUID())
        defer { giveBack() }
        return try await work()
    }

    /// Without a `limit` it waits as long as it takes.
    func withTurn<T>(within limit: Duration?, _ work: () async throws -> T) async throws -> T {
        guard let limit else { return try await withTurn(work) }
        let id = UUID()
        let timer = Task {
            try await Task.sleep(for: limit)
            giveUp(id)
        }
        let isMine = await take(id)
        timer.cancel()
        guard isMine else { throw TimedOut() }
        defer { giveBack() }
        return try await work()
    }

    private func take(_ id: UUID) async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isTaken {
                waiters.append((id, continuation))
                lock.unlock()
            } else {
                isTaken = true
                lock.unlock()
                continuation.resume(returning: true)
            }
        }
    }

    /// Nothing when the turn was given to the caller meanwhile.
    private func giveUp(_ id: UUID) {
        let waiter = lock.withLock {
            waiters.firstIndex { $0.id == id }.map { waiters.remove(at: $0) }
        }
        waiter?.continuation.resume(returning: false)
    }

    private func giveBack() {
        lock.lock()
        if waiters.isEmpty {
            isTaken = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.continuation.resume(returning: true)
        }
    }
}

// MARK: - bitkit-core types

extension AddressType {
    init(core type: OnchainAddressType) {
        switch type {
        case .legacy: self = .legacy
        case .nestedSegwit: self = .nestedSegwit
        case .nativeSegwit: self = .nativeSegwit
        case .taproot: self = .taproot
        }
    }

    var core: OnchainAddressType {
        switch self {
        case .legacy: .legacy
        case .nestedSegwit: .nestedSegwit
        case .nativeSegwit: .nativeSegwit
        case .taproot: .taproot
        }
    }
}

extension OnchainKeychain {
    init(core keychain: OnchainKeychainKind) {
        switch keychain {
        case .external: self = .receive
        case .internal: self = .change
        }
    }

    var core: OnchainKeychainKind {
        switch self {
        case .receive: .external
        case .change: .internal
        }
    }
}

extension OnchainCoinSelection {
    var core: OnchainCoinSelectionAlgorithm {
        switch self {
        case .branchAndBound: .branchAndBound
        case .largestFirst: .largestFirst
        case .oldestFirst: .oldestFirst
        case .singleRandomDraw: .singleRandomDraw
        }
    }
}

extension OnchainAccount {
    init(core account: OnchainWalletAccount) {
        self.init(addressType: AddressType(core: account.addressType), accountIndex: account.accountIndex)
    }
}

extension OnchainAddress {
    init(core info: OnchainAddressInfo) {
        self.init(address: info.address, index: info.index, keychain: OnchainKeychain(core: info.keychain))
    }
}

extension OnchainOutpoint {
    init(core outpoint: OnchainOutPoint) {
        self.init(txid: outpoint.txid, vout: outpoint.vout)
    }

    var core: OnchainOutPoint {
        OnchainOutPoint(txid: txid, vout: vout)
    }
}

extension OnchainUtxo {
    init(core utxo: OnchainWalletUtxo) {
        self.init(outpoint: OnchainOutpoint(txid: utxo.txid, vout: utxo.vout), valueSats: utxo.valueSats, isConfirmed: utxo.isConfirmed)
    }
}
