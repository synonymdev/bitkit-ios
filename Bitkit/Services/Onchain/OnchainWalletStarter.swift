import BitkitCore
import Combine
import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// The calls of `OnchainWalletService` the starter makes, so that a test can stand in for it.
protocol OnchainStarterWallet: Sendable {
    var openWalletIndex: Int? { get async }
    func setEventEffects(_ effects: OnchainEventEffects) async
    func setSyncOwedHandler(_ handler: @escaping @Sendable () -> Void) async
    func open(walletIndex: Int) async throws -> OnchainWalletOpenResult
    func stop() async throws
    func moveStoreAside(walletIndex: Int) async throws

    func facts() async throws -> OnchainWalletFacts
    func sync() async throws
    func runOwedScan() async throws -> Bool
    func importLdkIndexes(reread: Bool) async throws
    func waitForRunningImport() async -> Bool
    func applyReservations() async throws
    func extendWatchOnlyLookAhead() async throws
    func recordPaidIndexes() async
    func serverUrl() async throws -> String
    func addressBalanceSats(address: String, electrumUrl: String) async throws -> UInt64

    func monitoredAddressTypes() async throws -> [AddressType]
    func setPrimaryAddressType(_ type: AddressType) async throws
    func addMonitoredAddressType(_ type: AddressType) async throws
}

extension OnchainWalletService: OnchainStarterWallet {}

/// Opens bitkit-core's on-chain wallet and keeps it up to date: the one caller of `OnchainWalletService.open` and
/// `runOwedScan`, and the one place that decides when to sync.
///
/// - `ensureOpen` runs before every start of ldk-node and never throws into one: Lightning and Spark money stay usable
///   when the on-chain store cannot be opened. A failed open is tried again.
/// - In front, a sync follows 10 s after the last sync or scan ended, so that a payment shows within that time on every
///   screen. bitkit-core has no subscription.
/// - An owed scan can take minutes. It starts only in front and after a sync that succeeded, and never under a screen
///   that needs syncs, see `holdScan`. While it runs there are no syncs.
///
/// Everything here is on the main actor and only starts work: nothing of the wallet runs there.
@MainActor
final class OnchainWalletStarter: ObservableObject {
    static let shared: OnchainWalletStarter = .init(wallet: OnchainWalletService.shared, environment: .live)

    /// The screens that hold an owed scan back.
    enum Hold: Hashable {
        /// Shows an on-chain address somebody may pay now. Not while it waits for a scan itself.
        case receive
        /// Offers to cancel a send, which no scan may run beside.
        case cancel
    }

    enum Interval {
        static let sync: TimeInterval = 10
        static let addressPoll: TimeInterval = 5
        /// How long the receive screen waits for one answer. bitkit-core itself can wait much longer.
        static let addressAnswer: TimeInterval = 10
        /// A sync that runs for longer is too slow to be the one that tells of a payment.
        static let longSync: TimeInterval = 5
        /// How long screens hold an owed scan back in all, per start of the app.
        static let hold: TimeInterval = 600
        /// How long a wallet that is not open yet says nothing about it.
        static let opening: TimeInterval = 5
        static let openRetries: [TimeInterval] = [1, 2, 4, 8, 16, 30]
        static let scanRetries: [TimeInterval] = [60, 120, 240, 480, 600]
    }

    /// So many address requests nobody waits for any more may be open at one server, of closed screens too.
    static let maxAbandonedPolls = 3

    private static let context = "OnchainWalletStarter"

    @Published private(set) var readiness = OnchainReadiness()

    private let wallet: any OnchainStarterWallet
    private let environment: OnchainWalletStarterEnvironment
    private var effects = OnchainEventEffects()
    private var hasHandlers = false

    /// Until `start` every call of this class leaves the wallet alone.
    private var isStarted = false
    private var isInFront = false
    private var isOnline = true

    private var openTask: Task<Bool, Never>?
    /// Counts the opens that were given up. What one of them still brings is dropped.
    private var givenUp = 0
    private var openRetry: Task<Void, Never>?
    private var openingTimer: Task<Void, Never>?
    /// The user has been waiting for the first look at the wallet for longer than `Interval.opening`.
    private var isOpeningLate = false
    private var openFailures = 0
    private var didMoveStoreAside = false
    /// The last open failed for a reason that another try does not change.
    private var isOpenFinal = false

    /// Counts the opened wallets. Work that began for an earlier one changes nothing here when it ends.
    private var session = 0
    private var isOpened = false

    private var syncTask: Task<Void, Never>?
    private var syncTimer: Task<Void, Never>?
    private var syncStartedAt: Date?
    /// By the server that was asked, so that one that does not answer does not count against the next one.
    private var abandonedPolls: [String: Int] = [:]
    /// Something changed that the sync that runs did not ask for.
    private var needsAnotherSync = false
    private var didRaise = false
    /// Called after each sync and each scan that ended without error: the wallet may know now what became of a send.
    /// See `OnchainEffectsRouter.requestSettle`.
    var onSyncEnded: () -> Void = {}

    /// A sync succeeded since the wallet was opened or the app came to the front.
    private var isFresh = false

    private var scanTask: Task<Void, Never>?
    private var scanFailures = 0
    private var nextScanAt: Date?
    private var addedAccounts = 0
    /// A watch-only account did not load, for a reason that can pass. The next sync tries again.
    private var isAccountLoadOwed = false

    /// Each of its own: when a screen moves on to another address the hold for that one can come before the first is
    /// given back.
    private var holds: [UUID: Hold] = [:]
    /// The receive screen of a restored wallet holds no scan back: it shows an address before the scan, and money can be
    /// missing until the scan ended.
    private var isRestoredWallet = false
    private var heldSince: Date?
    private var heldBefore: TimeInterval = 0
    private var holdTimer: Task<Void, Never>?

    init(wallet: any OnchainStarterWallet, environment: OnchainWalletStarterEnvironment) {
        self.wallet = wallet
        self.environment = environment
    }

    /// What the app does with the wallet's events. Set before the first open, which applies what an earlier run of the
    /// app left.
    func setEventEffects(_ effects: OnchainEventEffects) {
        self.effects = effects
        hasHandlers = false
    }

    /// The app uses this wallet from now on.
    func start() {
        isStarted = true
    }

    /// Back to where nothing here reaches the wallet, and closes it: the recovery screen shows, which offers to delete the
    /// wallet or its data. The next launch calls `start`.
    func stop() async {
        isStarted = false
        reset()
        await closeWallet()
    }

    private func closeWallet() async {
        do {
            try await wallet.stop()
        } catch {
            Logger.warn("Failed to close the on-chain wallet: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
    }

    // MARK: - Open

    /// Opens the wallet unless it is open, and answers whether it is. Joins an open that runs. Refused while a wipe is
    /// asked for. A failure is in `readiness`, and the next try is under way.
    @discardableResult
    func ensureOpen(walletIndex: Int = 0) async -> Bool {
        guard isStarted, environment.allowsWork() else { return false }
        if let openTask {
            return await openTask.value
        }
        openRetry?.cancel()
        openRetry = nil
        startOpeningTimer()
        let run = givenUp
        let task = Task { await open(walletIndex, run) }
        openTask = task
        return await task.value
    }

    /// Opens a wallet that is closed. An open one is left alone, also while the rest of its open still runs, which may wait
    /// for the caller.
    func openIfClosed(walletIndex: Int = 0) async {
        guard await wallet.openWalletIndex != walletIndex else { return }
        await ensureOpen(walletIndex: walletIndex)
    }

    private func open(_ walletIndex: Int, _ run: Int) async -> Bool {
        defer {
            if run == givenUp {
                openTask = nil
            }
        }
        if isOpened, await wallet.openWalletIndex == walletIndex {
            return run == givenUp
        }
        if !hasHandlers {
            hasHandlers = true
            await wallet.setEventEffects(effects)
            await wallet.setSyncOwedHandler { [weak self] in
                Task { @MainActor [weak self] in self?.floorRose() }
            }
        }
        guard run == givenUp else { return false }
        do {
            try await openOrMoveAside(walletIndex, run)
        } catch {
            if run == givenUp {
                openFailed(error, walletIndex)
            }
            return false
        }
        guard run == givenUp else {
            // It came after the stop
            if !isStarted {
                await closeWallet()
            }
            return false
        }
        await opened()
        return run == givenUp
    }

    /// An open is a matter of a moment, and nothing is said about it until it takes longer.
    private func startOpeningTimer() {
        guard readiness.state == .opening, openingTimer == nil else { return }
        openingTimer = Task {
            guard await sleep(Interval.opening) else { return }
            openingTimer = nil
            isOpeningLate = true
            if readiness.state == .opening {
                readiness.state = .catchingUp
            }
        }
    }

    private func stopOpeningTimer() {
        openingTimer?.cancel()
        openingTimer = nil
        isOpeningLate = false
    }

    private func openOrMoveAside(_ walletIndex: Int, _ run: Int) async throws {
        do {
            try await logged(wallet.open(walletIndex: walletIndex))
        } catch OnchainWalletOpenError.storeOfAnotherWallet where !didMoveStoreAside && run == givenUp {
            // The seed in the keychain is the wallet the user has. Once: a second time the comparison is at fault
            didMoveStoreAside = true
            try await wallet.moveStoreAside(walletIndex: walletIndex)
            // A wipe can have run its on-chain step meanwhile. It would not delete a store that is made after it
            guard environment.allowsWork(), run == givenUp else { throw OnchainWalletOpenError.wipePending }
            try await logged(wallet.open(walletIndex: walletIndex))
        }
    }

    private func logged(_ result: OnchainWalletOpenResult) {
        if !result.failedAccounts.isEmpty || result.accountStoreError != nil {
            Logger.warn("Opened the on-chain wallet without \(result.failedAccounts.count) watch-only accounts", context: Self.context)
        }
    }

    private func opened() async {
        closeSession()
        startOpeningTimer()
        isOpened = true
        didMoveStoreAside = false
        isOpenFinal = false
        openFailures = 0
        let session = session
        await reconcileWithSettings()
        guard session == self.session else { return }
        await refreshFacts()
        guard session == self.session else { return }
        requestSync()
    }

    private func openFailed(_ error: Error, _ walletIndex: Int) {
        closeSession()
        Logger.error("Failed to open the on-chain wallet: \(OnchainWalletService.redacted(error))", context: Self.context)
        switch error {
        case OnchainWalletOpenError.restorePending, OnchainWalletOpenError.wipePending:
            // Not a failure: the settings it opens with are on their way, or the wallet is on its way out
            break
        case OnchainWalletOpenError.appUpdateRequired:
            isOpenFinal = true
            readiness.state = .unavailable(.updateRequired)
        case OnchainWalletOpenError.storeOfAnotherWallet:
            isOpenFinal = true
            readiness.state = .unavailable(.otherWallet)
        case OnchainWalletOpenError.mnemonicNotFound:
            isOpenFinal = true
            readiness.state = .unavailable(.other)
        case OnchainWalletError.Persistence:
            readiness.state = .unavailable(.storage)
        default:
            readiness.state = .unavailable(.other)
        }
        guard !isOpenFinal else { return }
        let delay = Interval.openRetries[min(openFailures, Interval.openRetries.count - 1)]
        openFailures += 1
        openRetry = Task {
            guard await sleep(delay) else { return }
            openRetry = nil
            await ensureOpen(walletIndex: walletIndex)
        }
    }

    /// Forgets what is known of the wallet, which was stopped or wiped, and stops asking for it. Called after the store was
    /// closed. An open that still runs is given up.
    func reset() {
        givenUp += 1
        openTask = nil
        openRetry?.cancel()
        openRetry = nil
        openFailures = 0
        isOpenFinal = false
        stopOpeningTimer()
        closeSession()
    }

    private func closeSession() {
        session += 1
        isOpened = false
        syncTimer?.cancel()
        syncTimer = nil
        syncTask = nil
        syncStartedAt = nil
        scanTask = nil
        needsAnotherSync = false
        didRaise = false
        isFresh = false
        scanFailures = 0
        nextScanAt = nil
        isAccountLoadOwed = false
        stopHoldClock()
        readiness = OnchainReadiness(state: isOpeningLate ? .catchingUp : .opening, isOffline: !isOnline)
    }

    // MARK: - Settings

    /// Adds the address types the settings name and the open wallet lacks, sets the primary type and has the tracked
    /// watch-only accounts loaded. A backup can bring them after the open. It removes no address type.
    func reconcileWithSettings() async {
        guard isOpened else { return }
        do {
            let types = environment.addressTypes()
            let loaded = try await wallet.monitoredAddressTypes()
            var didAdd = false
            if loaded.first != types.selected {
                try await wallet.setPrimaryAddressType(types.selected)
                didAdd = !loaded.contains(types.selected)
            }
            for type in types.monitored where type != types.selected && !loaded.contains(type) {
                try await wallet.addMonitoredAddressType(type)
                didAdd = true
            }
            if didAdd {
                accountAdded()
            }
        } catch {
            Logger.error("Failed to load what the settings name: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
        await loadAccounts()
    }

    private func loadAccounts() async {
        let session = session
        var isOwed = false
        do {
            try await environment.reconcileAccounts()
        } catch {
            Logger.error("Failed to load the watch-only accounts: \(OnchainWalletService.redacted(error))", context: Self.context)
            isOwed = OnchainWatchOnlyAccounts.canRetry(error)
        }
        if session == self.session {
            isAccountLoadOwed = isOwed
        }
    }

    /// An address type was switched on or an account added: somebody waits for its first address.
    func accountAdded() {
        addedAccounts += 1
        somebodyWaits()
    }

    /// A backup was merged: it can bring address types, accounts and indexes that are reserved for contacts.
    func afterBackupRestored() async {
        guard await ensureOpen() else { return }
        await reconcileWithSettings()
        do {
            try await wallet.applyReservations()
        } catch {
            Logger.error("Failed to apply reserved indexes: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
        if await refreshFacts()?.syncOwed == true {
            requestSync(afterChange: true)
        }
    }

    // MARK: - Triggers

    func setInFront(_ isInFront: Bool) {
        guard self.isInFront != isInFront else { return }
        self.isInFront = isInFront
        if isInFront {
            isFresh = false
            resetScanDelay()
            openAndSync()
        } else {
            syncTimer?.cancel()
            syncTimer = nil
            stopHoldClock()
        }
    }

    func setOnline(_ isOnline: Bool) {
        guard self.isOnline != isOnline else { return }
        self.isOnline = isOnline
        readiness.isOffline = !isOnline
        if isOnline {
            // What failed without a network says nothing of the try that follows
            readiness.lastSyncFailed = false
            readiness.lastScanFailed = false
            resetScanDelay()
            openAndSync()
        }
    }

    private func openAndSync() {
        // An open that failed for good is not repeated because the app came back
        guard isOpened || openRetry != nil else { return }
        Task {
            guard await ensureOpen() else { return }
            requestSync()
        }
    }

    /// ldk-node revealed addresses on its own while it started.
    func afterNodeStarted() async {
        guard await ensureOpen() else { return }
        do {
            try await wallet.importLdkIndexes(reread: true)
        } catch {
            Logger.warn("Failed to read ldk-node's address indexes again: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
        await refreshFacts()
        requestSync()
    }

    /// Pull to refresh. It ends at once while a first sync or a scan runs, which can take minutes.
    func refresh() async {
        guard readiness.syncedOnce, scanTask == nil else { return requestSync() }
        await sync()
    }

    /// Syncs, or joins the sync that runs, and returns when it ended.
    func sync() async {
        requestSync()
        await syncTask?.value
    }

    /// The retry button of a screen that waits for the wallet.
    func retry() async {
        guard await ensureOpen() else { return }
        readiness.lastSyncFailed = false
        readiness.lastScanFailed = false
        resetScanDelay()
        do {
            try await wallet.importLdkIndexes(reread: false)
        } catch {
            Logger.warn("Failed to read ldk-node's address indexes: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
        requestSync(afterChange: true)
    }

    /// A screen shows its loading state for want of a sync or a scan: the next try does not wait.
    func somebodyWaits() {
        resetScanDelay()
        requestSync(afterChange: true)
    }

    // MARK: - Sync

    /// `afterChange`: a sync that runs already did not see what changed, so another one follows it. None begins while the
    /// app is in the background; the return to the front asks for one.
    func requestSync(afterChange: Bool = false) {
        guard isOpened, isInFront, environment.allowsWork() else { return }
        syncTimer?.cancel()
        syncTimer = nil
        if syncTask != nil {
            needsAnotherSync = needsAnotherSync || afterChange
            return
        }
        // A sync follows every scan
        guard scanTask == nil else { return }
        let session = session
        syncTask = Task { await runSyncs(session) }
    }

    private func floorRose() {
        didRaise = true
        // A screen that waits for the sync asks again when this ends, so it has to see it begin
        if isOpened, !readiness.syncOwed {
            readiness.syncOwed = true
        }
        if syncTask == nil {
            requestSync()
        }
    }

    private func runSyncs(_ session: Int) async {
        // The settings, or a screen, can ask for a sync before `opened` has read what is owed
        if !readiness.isOpen {
            await refreshFacts()
            guard session == self.session else { return }
        }
        if isAccountLoadOwed {
            await loadAccounts()
            guard session == self.session else { return }
        }
        var didSucceed: Bool
        repeat {
            needsAnotherSync = false
            didRaise = false
            let owedImport = readiness.importOwed
            didSucceed = await syncOnce(session)
            guard session == self.session else { return }
            let facts = await refreshFacts()
            guard session == self.session else { return }
            // Only what succeeded is repeated at once, so that nothing here can spin
            if didSucceed, didRaise, facts?.syncOwed == true {
                needsAnotherSync = true
            }
            // The import ended after bitkit-core's sync had begun, which does not count for sends then. One more does,
            // and a scan can take minutes. Once per import, as nothing is owed the next time
            if didSucceed, owedImport, let facts, !facts.importOwed, !facts.completeOnce {
                needsAnotherSync = true
            }
        } while didSucceed && needsAnotherSync && isInFront
        syncTask = nil
        startTimer()
        if didSucceed {
            // After all that shows what the sync found
            await wallet.recordPaidIndexes()
            guard session == self.session else { return }
            await startScanAfterImport(session)
        }
    }

    /// The wallet lists what a sync finds only when it ended.
    var isSyncLong: Bool {
        syncStartedAt.map { environment.now().timeIntervalSince($0) >= Interval.longSync } ?? false
    }

    private func syncOnce(_ session: Int) async -> Bool {
        syncStartedAt = environment.now()
        defer {
            if session == self.session {
                syncStartedAt = nil
            }
        }
        do {
            do {
                try await wallet.sync()
            } catch OnchainWalletError.SyncSuperseded where session == self.session && isInFront && environment.allowsWork() {
                // An account was unloaded or the server changed meanwhile, as at the end of the look at the types that are off
                try await wallet.sync()
            }
        } catch {
            guard session == self.session else { return false }
            if error is OnchainWalletNotOpen {
                closeSession()
                startOpeningTimer()
            } else if case OnchainWalletError.SyncSuperseded = error {
                // No failure, and not synced either: the timer brings the next one
                Logger.info("On-chain sync ended by a change of the accounts or the server", context: Self.context)
            } else if !(error is OnchainScanRunning) {
                readiness.lastSyncFailed = true
                Logger.warn("On-chain sync failed: \(OnchainWalletService.redacted(error))", context: Self.context)
            }
            return false
        }
        guard session == self.session else { return false }
        isFresh = true
        readiness.lastSyncFailed = false
        readiness.lastSyncAt = environment.now()
        onSyncEnded()
        do {
            try await wallet.extendWatchOnlyLookAhead()
        } catch {
            Logger.warn("Failed to reveal further watch-only addresses: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
        return true
    }

    private func startTimer() {
        syncTimer?.cancel()
        syncTimer = nil
        guard isInFront, isOpened, scanTask == nil else { return }
        syncTimer = Task {
            guard await sleep(Interval.sync) else { return }
            syncTimer = nil
            // The return of the network syncs
            guard isOnline else { return }
            requestSync()
        }
    }

    @discardableResult
    private func refreshFacts() async -> OnchainWalletFacts? {
        let session = session
        guard let facts = try? await wallet.facts(), session == self.session, isOpened else { return nil }
        var next = readiness
        next.state = facts.completeOnce ? .ready : .catchingUp
        next.syncedOnce = facts.syncedOnce
        next.scanOwed = facts.scanOwed
        next.importOwed = facts.importOwed
        next.syncOwed = facts.syncOwed
        next.isAddressUndecided = facts.isAddressUndecided
        next.isOpen = true
        isRestoredWallet = facts.isRestored
        if next != readiness {
            readiness = next
        }
        stopOpeningTimer()
        if !facts.scanOwed {
            stopHoldClock()
        }
        return facts
    }

    // MARK: - The owed scan

    /// A try of the import that is still running ends first: an answer that comes a second late would otherwise wait for
    /// the whole scan. When it brought the indexes one more sync goes before the scan.
    private func startScanAfterImport(_ session: Int) async {
        guard readiness.scanOwed else { return }
        if await wallet.waitForRunningImport() {
            guard session == self.session else { return }
            let owedImport = readiness.importOwed
            guard let facts = await refreshFacts() else { return }
            if owedImport, !facts.importOwed {
                return requestSync()
            }
        }
        guard session == self.session else { return }
        startScan()
    }

    private func startScan() {
        guard isOpened, isInFront, isFresh, readiness.scanOwed, scanTask == nil, syncTask == nil, environment.allowsWork() else { return }
        if let nextScanAt, environment.now() < nextScanAt {
            return
        }
        guard !isHeldBack() else { return }
        syncTimer?.cancel()
        syncTimer = nil
        readiness.scanRunning = true
        let session = session
        scanTask = Task { await runScan(session) }
    }

    private func runScan(_ session: Int) async {
        let added = addedAccounts
        var didEnd = true
        do {
            let didRun = try await wallet.runOwedScan()
            guard session == self.session else { return }
            // Not started beside a server change or an import: the next sync tries again
            didEnd = didRun
            let facts = await refreshFacts()
            guard session == self.session else { return }
            if didRun {
                onSyncEnded()
                readiness.lastScanFailed = false
                scanFailures = 0
                nextScanAt = nil
                if facts?.scanOwed == true, added == addedAccounts {
                    // It looked everywhere and still does not count, as for an account that cannot be revealed to its floor
                    delayNextScan()
                }
            } else if let facts, facts.syncOwed, !facts.scanOwed {
                // It loaded an address type that had its scan before the app ended
                didEnd = true
            }
        } catch {
            guard session == self.session else { return }
            Logger.warn("Full scan failed: \(OnchainWalletService.redacted(error))", context: Self.context)
            if case OnchainWalletError.SyncSuperseded = error {
                // Ended by a server change
            } else {
                readiness.lastScanFailed = true
                delayNextScan()
            }
        }
        scanTask = nil
        readiness.scanRunning = false
        if didEnd {
            requestSync()
        } else {
            startTimer()
        }
    }

    private func delayNextScan() {
        let delay = Interval.scanRetries[min(scanFailures, Interval.scanRetries.count - 1)]
        scanFailures += 1
        nextScanAt = environment.now().addingTimeInterval(delay)
    }

    private func resetScanDelay() {
        scanFailures = 0
        nextScanAt = nil
    }

    /// Keeps an owed scan from starting while the screen is shown, for `Interval.hold` in all.
    func holdScan(_ hold: Hold) -> UUID {
        let id = UUID()
        holds[id] = hold
        return id
    }

    func releaseScan(_ id: UUID) {
        guard holds.removeValue(forKey: id) != nil else { return }
        stopHoldClock()
        startScan()
    }

    /// Only the time counts in which a scan that could start is held back.
    private func isHeldBack() -> Bool {
        // Without a complete wallet no cancel is offered: the scan is what makes it possible
        guard !isRestoredWallet && holds.values.contains(.receive) || holds.values.contains(.cancel) && readiness.state == .ready else {
            stopHoldClock()
            return false
        }
        let heldNow = heldSince.map { environment.now().timeIntervalSince($0) } ?? 0
        let left = Interval.hold - heldBefore - heldNow
        guard left > 0 else {
            stopHoldClock()
            return false
        }
        if heldSince == nil {
            heldSince = environment.now()
            holdTimer = Task {
                guard await sleep(left) else { return }
                holdTimer = nil
                startScan()
            }
        }
        return true
    }

    private func stopHoldClock() {
        if let heldSince {
            heldBefore += environment.now().timeIntervalSince(heldSince)
        }
        heldSince = nil
        holdTimer?.cancel()
        holdTimer = nil
    }

    // MARK: - The shown address

    /// Asks the server what `address` holds, at once and every 5 s, until the caller's task ends. `onBalance` gets the
    /// last answer after each look, also when that one brought none: what it means can have changed. A sync follows a
    /// change, where one can run.
    func watchAddress(_ address: String, onBalance: (UInt64) async -> Void) async {
        var last: UInt64?
        while !Task.isCancelled {
            if isStarted, isInFront, isOnline, environment.allowsWork() {
                if let sats = await askBalance(of: address), !Task.isCancelled, sats != last {
                    if sats > 0 || last != nil {
                        requestSync(afterChange: true)
                    }
                    last = sats
                }
                if let last, !Task.isCancelled, environment.allowsWork() {
                    await onBalance(last)
                }
            }
            guard await sleep(Interval.addressPoll) else { return }
        }
    }

    /// Nil when there is no answer in time, or when too many earlier requests to the wallet's server are still open.
    /// An answer that comes later is dropped, and its request counts until then.
    private func askBalance(of address: String) async -> UInt64? {
        guard let server = try? await wallet.serverUrl(), abandonedPolls[server, default: 0] < Self.maxAbandonedPolls else { return nil }
        let poll = AddressPoll { [weak self] in self?.abandonedPolls[server, default: 0] += 1 }
        Task {
            let sats = try? await wallet.addressBalanceSats(address: address, electrumUrl: server)
            if !poll.answer(sats) {
                abandonedPolls[server, default: 0] -= 1
            }
        }
        let limit = Task {
            if await sleep(Interval.addressAnswer) {
                poll.abandon()
            }
        }
        defer { limit.cancel() }
        return await withTaskCancellationHandler {
            await poll.value()
        } onCancel: {
            Task { @MainActor in poll.abandon() }
        }
    }

    /// False when the task was cancelled.
    private func sleep(_ seconds: TimeInterval) async -> Bool {
        do {
            try await environment.sleep(seconds)
        } catch {
            return false
        }
        return !Task.isCancelled
    }
}

/// One request for the balance of an address, and who waits for it.
@MainActor
private final class AddressPoll {
    private var waiter: CheckedContinuation<UInt64?, Never>?
    private var result: UInt64??
    private let onAbandon: () -> Void

    init(onAbandon: @escaping () -> Void) {
        self.onAbandon = onAbandon
    }

    func value() async -> UInt64? {
        await withCheckedContinuation { continuation in
            if let result {
                continuation.resume(returning: result)
            } else {
                waiter = continuation
            }
        }
    }

    /// False when nobody waits any more.
    func answer(_ sats: UInt64?) -> Bool {
        end(sats)
    }

    func abandon() {
        if end(nil) {
            onAbandon()
        }
    }

    private func end(_ sats: UInt64?) -> Bool {
        guard result == nil else { return false }
        result = .some(sats)
        waiter?.resume(returning: sats)
        waiter = nil
        return true
    }
}

struct OnchainWalletStarterEnvironment: Sendable {
    /// False from the moment a wipe is asked for until it ended.
    var allowsWork: @MainActor @Sendable () -> Bool
    var addressTypes: @Sendable () -> (selected: AddressType, monitored: [AddressType])
    /// Loads the tracked watch-only accounts and unloads the others.
    var reconcileAccounts: @MainActor @Sendable () async throws -> Void
    var now: @Sendable () -> Date = { Date() }
    /// Throws when its task is cancelled.
    var sleep: @Sendable (_ seconds: TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
}

extension OnchainWalletStarterEnvironment {
    static let live = OnchainWalletStarterEnvironment(
        allowsWork: OnchainWalletEnvironment.live.allowsOpen,
        addressTypes: OnchainWalletEnvironment.live.addressTypes,
        reconcileAccounts: { try await WatchOnlyAccountManager.shared.reconcileTracking() }
    )
}
