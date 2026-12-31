import BackgroundTasks
import BitkitCore
import BreezSdkSpark
import Foundation
import Observation
import UserNotifications

/// Runs a Spark emergency exit: the quote, the fee funding, then the driver until every step is on-chain. The exit
/// survives restarts through `SparkExitStore`, and is driven while Bitkit is open and by background runs while it
/// is closed (`BGAppRefreshTask` and `BGProcessingTask`, Spark SDK only). Reminders, scheduled ahead of each step,
/// bring the user back when those runs do not get to a step in time.
@Observable @MainActor
final class SparkExitManager {
    static let shared = SparkExitManager()
    nonisolated static let backgroundTaskId = "to.bitkit.spark-exit"
    nonisolated static let processingTaskId = "to.bitkit.spark-exit.processing"
    private nonisolated static let notificationPrefix = "spark-exit"
    /// Reminder ids with their fire dates, so one that fired is not posted again on the next run.
    private nonisolated static let remindersKey = "sparkExitReminders"
    private nonisolated static let walletIndexKey = "sparkExitWalletIndex"
    /// The `bitkit_action` of the exit's notifications, so tapping one opens the exit.
    nonisolated static let notificationAction = "spark_exit"
    private static let foregroundTickSeconds: UInt64 = 60
    /// How long a foreground tick waits for Spark to connect again before it goes on without the SDK.
    private static let reconnectTimeoutSeconds: TimeInterval = 20

    private(set) var record: SparkExitRecord? {
        didSet { noteBalanceInputs() }
    }

    private(set) var quote: SparkExitQuote?
    /// Funding addresses earlier exits left coins at, or may still receive them at: kept change and cancelled exits'.
    private(set) var earlierAddresses: [SparkExitEarlierAddress] = []
    private(set) var quoteError: String?
    private(set) var isQuoting = false
    private(set) var tipHeight: UInt32?
    /// Confirmed or not, what reached the funding address and is not a funding input yet.
    private(set) var fundingSeenSats: UInt64 = 0 {
        didSet { noteBalanceInputs() }
    }

    /// How many payments make up `fundingSeenSats` on the pre-start funding screen.
    private(set) var fundingSeenCount = 0
    /// The network's rates now, read on every tick: the SDK's recommendation, or the chain host's without the SDK.
    private(set) var networkFees: SparkExitNetworkFees?
    /// The higher rates a fee bump offers, priced against the running exit.
    private(set) var feeBumpOptions: [SparkExitFeeBumpOption] = []
    private(set) var isPricingFeeBump = false
    private(set) var feeBumpError: String?
    /// Every higher rate would leave leaves on Spark, so none is offered.
    private(set) var isFeeBumpLeavingLeaves = false
    /// What the running exit shows about its fee funding while it lacks some.
    var fundingState: SparkExitFundingState? {
        guard Self.isFundingOfExit(fundingExitCreatedAt, record: record) else { return nil }
        return Self.currentFundingState(storedFundingState, record: record)
    }

    /// A payment the exit forgot or adopted since the funding was read, as a background run or a tick may, no longer
    /// holds the ask: Progress reads the record's own state until the next read.
    nonisolated static func currentFundingState(_ stored: SparkExitFundingState?, record: SparkExitRecord?) -> SparkExitFundingState? {
        if case let .paid(txid) = stored, record?.isAwaitingOwnPayment != true || record?.fundingPaymentTxid != txid {
            return nil
        }
        return stored
    }

    /// The full funding the Progress top-up asks for, every extra payment's input fee included.
    var fundingAskTotal: UInt64? {
        Self.isFundingOfExit(fundingExitCreatedAt, record: record) ? storedFundingAskTotal : nil
    }

    private var storedFundingState: SparkExitFundingState?
    private var storedFundingAskTotal: UInt64?
    /// The exit `fundingState` and `fundingAskTotal` were read for.
    private var fundingExitCreatedAt: Date?
    private(set) var fundingAddress: String?
    private(set) var lastError: String?
    /// Set when the user tapped an exit notification, until the app shows the exit or the loaded record shows none.
    var opensProgress = false
    /// The record of this wallet was read (there may be none), so a tapped notification no longer waits for it.
    private(set) var hasLoadedRecord = false

    /// The funding choice made on the funding screen, used when the exit starts.
    @ObservationIgnored var fundFromSavings = false
    @ObservationIgnored var savingsFeeRate: UInt32 = 0
    @ObservationIgnored var savingsFeeSats: UInt64 = 0
    /// The savings fee a higher-fee payment was refused for, by rate.
    @ObservationIgnored private var feeBumpRefusedFees: [UInt64: UInt64] = [:]
    /// The savings fee the start's funding payment was refused for: the next funding prices and approves at least that.
    @ObservationIgnored private(set) var savingsFundingRefusedFeeSats: UInt64?
    @ObservationIgnored private var walletIndex = 0
    @ObservationIgnored private var isTicking = false
    /// The exit a start is still settling: no tick or background run drives it until its optimization wait, requote
    /// and reconnect end, since optimization may still swap the leaves it exits.
    @ObservationIgnored private var startingCreatedAt: Date?
    @ObservationIgnored private(set) var pendingDestination: String?
    @ObservationIgnored private var pendingFeeRate: UInt64?
    @ObservationIgnored private(set) var pendingFundingIndex: UInt32?

    /// Recomputes the wallet's totals, through Spark's state hook, when what they read from the exit changed.
    @ObservationIgnored private let balanceWatch = SparkExitBalanceWatch { SparkManager.shared.onStateChanged?() }

    /// The chain a test drives the exit on, in place of the network's hosts.
    @ObservationIgnored private let testChain: SparkExitChain?
    @ObservationIgnored private let attemptService: OnchainSendAttemptService

    /// The app uses `shared`; tests make their own, on a wallet index no wallet uses, optionally on their own chain and
    /// send journal.
    init(
        walletIndex: Int = 0,
        chain: SparkExitChain? = nil,
        attempts: OnchainSendAttemptService = .shared,
        currentWalletIndex: @escaping () -> Int = { LightningService.shared.currentWalletIndex }
    ) {
        self.walletIndex = walletIndex
        testChain = chain
        attemptService = attempts
        self.currentWalletIndex = currentWalletIndex
    }

    /// The wallet whose sends the journal holds now.
    @ObservationIgnored private let currentWalletIndex: () -> Int

    private func noteBalanceInputs() {
        balanceWatch.update(record: record, fundingSeenSats: fundingSeenSats, sparkBalanceSats: SparkManager.shared.balanceSats)
    }

    /// The fee rate of the quote on screen.
    var quoteFeeRate: UInt64? {
        pendingFeeRate
    }

    /// What paying the fee funding from savings costs: that payment's own fee, and the total that leaves savings. Nil
    /// when another wallet pays, or there is nothing to fund.
    var savingsPayment: (feeSats: UInt64, totalSats: UInt64)? {
        guard fundFromSavings else { return nil }
        let sats = savingsSats
        guard sats > 0 else { return nil }
        return (savingsFeeSats, sats + savingsFeeSats)
    }

    /// What savings pays for the quote on screen: what the funding address still lacks, with the input fee of the
    /// savings payment when it completes a payment from another wallet.
    var savingsSats: UInt64 {
        guard let quote else { return 0 }
        return Self.savingsFundingSats(
            confirmed: quote,
            fresh: quote,
            seenSats: fundingSeenSats,
            seenCount: fundingSeenCount,
            feeRate: pendingFeeRate ?? 0
        )
    }

    var isExiting: Bool {
        record?.isActive == true
    }

    /// The exit runs, or its leftover fee funding is still on its way to savings.
    var needsDriving: Bool {
        record?.needsDriving == true
    }

    /// Emergency exit opens this exit's progress or result instead of a new exit.
    var showsResult: Bool {
        record?.showsResult == true
    }

    /// The earlier exits' addresses to show: one the current exit uses again is that exit's while Emergency exit opens
    /// its progress or result, which shows it there.
    var shownEarlierAddresses: [SparkExitEarlierAddress] {
        Self.shownEarlierAddresses(earlierAddresses, record: record)
    }

    nonisolated static func shownEarlierAddresses(_ entries: [SparkExitEarlierAddress], record: SparkExitRecord?) -> [SparkExitEarlierAddress] {
        let shown = entries.filter(\.isShown)
        guard let record, record.showsResult, let current = record.funding.first?.address else { return shown }
        return shown.filter { $0.address != current }
    }

    private var earlierAddressStore: SparkExitEarlierAddressStore {
        SparkExitEarlierAddressStore(walletIndex: walletIndex)
    }

    /// Reads the watched earlier exit addresses, kept change and cancelled exits' for a late payment, and shows what
    /// each holds.
    func refreshEarlierAddresses() async {
        do {
            try await Self.recoverFunding(fundingRecovery, now: Date())
        } catch {
            Logger.warn("Failed to look for earlier exits' funding after a restore: \(error)", context: "SparkExitManager")
        }
        let store = earlierAddressStore
        earlierAddresses = (try? store.load()) ?? earlierAddresses
        guard let chain else { return }
        let refreshed = await Self.refreshEarlierAddresses(store: store, fallback: earlierAddresses, now: Date()) {
            try await chain.utxos(address: $0)
        }
        if let refreshed {
            earlierAddresses = refreshed
        }
    }

    /// The store's entries with what each watched address holds, saved; nil when nothing changed. The balances read
    /// go into the store as it is once the reads are done, so an address added meanwhile stays.
    nonisolated static func refreshEarlierAddresses(
        store: SparkExitEarlierAddressStore,
        fallback: [SparkExitEarlierAddress],
        now: Date,
        utxos: (String) async throws -> [EsploraUtxo]
    ) async -> [SparkExitEarlierAddress]? {
        let stored = (try? store.load()) ?? fallback
        guard stored.contains(where: \.isWatched) else { return nil }
        let balances = await SparkExitEarlierAddress.balances(stored, utxos: utxos)
        let current = (try? store.load()) ?? stored
        let refreshed = SparkExitEarlierAddress.updating(current, balances: balances, now: now)
        guard refreshed != current else { return nil }
        do {
            try store.save(refreshed)
        } catch {
            Logger.warn("Failed to save the earlier Spark exit addresses: \(error)", context: "SparkExitManager")
        }
        return refreshed
    }

    private var store: SparkExitStore {
        SparkExitStore(walletIndex: walletIndex)
    }

    private var lostLeafStore: SparkExitLostLeafStore {
        SparkExitLostLeafStore(walletIndex: walletIndex)
    }

    /// Saves the record, and keeps the leaves it lost to an older state for every later exit of the wallet. The lost-leaf
    /// list is best effort: it never fails the save the driver relies on.
    private var saveRecord: (SparkExitRecord) throws -> Void {
        Self.gatedSave(store: store, lostLeafStore: lostLeafStore, earlierAddressStore: earlierAddressStore, gate: writeGate)
    }

    /// Writes from ticks and background runs, closed for good once the wallet is wiped: a tick still running then can
    /// never write the deleted exit back.
    @ObservationIgnored private var writeGate = SparkExitWriteGate()

    nonisolated static func gatedSave(
        store: SparkExitStore,
        lostLeafStore: SparkExitLostLeafStore,
        earlierAddressStore: SparkExitEarlierAddressStore? = nil,
        gate: SparkExitWriteGate
    ) -> (SparkExitRecord) throws -> Void {
        {
            guard gate.isOpen else { throw SparkExitWriteGate.Closed() }
            try store.save($0)
            do {
                try lostLeafStore.add(lostIn: $0)
            } catch {
                Logger.warn("Failed to keep the Spark exit's lost leaves: \(error)", context: "SparkExitManager")
            }
            // Kept change stays reachable after a later exit replaced this record. Best effort, as the lost leaves.
            if let earlierAddressStore, let kept = SparkExitEarlierAddress.keptChange($0, network: Env.bitkitCoreNetwork, at: Date()) {
                do {
                    try earlierAddressStore.add(kept)
                } catch {
                    Logger.warn("Failed to keep the Spark exit's kept change address: \(error)", context: "SparkExitManager")
                }
            }
        }
    }

    private var chain: SparkExitChain? {
        if let testChain {
            return testChain
        }
        guard let network = SparkManager.exitNetwork else { return nil }
        return EsploraSparkExitChain.network(network)
    }

    // MARK: Lifecycle

    func load(walletIndex: Int) {
        self.walletIndex = walletIndex
        do {
            record = try Self.loadRecord(store: store, lostLeafStore: lostLeafStore)
            earlierAddresses = (try? earlierAddressStore.load()) ?? []
            hasLoadedRecord = true
        } catch is SparkExitStore.Unavailable {
            // Before the first unlock the file is there but cannot be read yet: it is read again on the next load.
            Logger.warn("The Spark exit record cannot be read yet", context: "SparkExitManager")
            record = nil
        } catch {
            // Names no active exit it could rebuild: kept aside for support, so a new exit never overwrites it.
            Logger.error("Failed to read the Spark exit record: \(error)", context: "SparkExitManager")
            try? store.setAside()
            record = nil
            hasLoadedRecord = true
        }
        if isExiting {
            SparkManager.shared.detachForExit()
        }
        let record = record
        Task {
            // Progress says at once whether a savings payment may still land, before the first tick's network reads.
            await refreshSends()
            // A savings payment a stop left unsaved is kept from the journal, under the ticks' lock so no tick or cancel
            // changes the record meanwhile.
            if record?.savingsSendStarted != nil {
                await keepSavingsSendLocked()
            }
            if let record {
                await settleIfFinished(record)
            }
            await settleOrphanedTransfers(record)
        }
    }

    /// Loads the stored exit and adds its lost leaves to the lost-leaf list, ended exits included, so leaves an exit
    /// lost before that list existed stay out of the next quote too.
    /// A record of an unknown version, or one that does not decode, is not forgotten while it names an active exit:
    /// what it still tells is kept, the exit rebuilds from the chain with its funding, and the original stays aside.
    nonisolated static func loadRecord(store: SparkExitStore, lostLeafStore: SparkExitLostLeafStore) throws -> SparkExitRecord? {
        guard let data = try store.loadData() else { return nil }
        let record: SparkExitRecord
        do {
            record = try SparkExitRecordCoder.decode(data)
        } catch {
            guard let salvaged = SparkExitRecordCoder.salvage(data) else { throw error }
            Logger.warn("Rebuilding the Spark exit from the chain, its record could not be read: \(error)", context: "SparkExitManager")
            // The original is copied aside first and the salvaged record then replaces it in one write.
            try store.keepCopyAside()
            try store.save(salvaged)
            record = salvaged
        }
        try? lostLeafStore.add(lostIn: record)
        return record
    }

    /// Forgets the exit of a wallet being wiped: closes the writes of any tick still running, waits for it to stop, then
    /// deletes the record, so the exit can't come back.
    func wipe() async {
        writeGate.close()
        while isTicking {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        writeGate = SparkExitWriteGate()
        do {
            try store.deleteWithCopies()
        } catch {
            Logger.error("Failed to delete the wiped wallet's Spark exit record: \(error)", context: "SparkExitManager")
        }
        try? lostLeafStore.delete()
        try? earlierAddressStore.delete()
        earlierAddresses = []
        record = nil
        hasLoadedRecord = false
        quote = nil
        // The quote's destination and funding belong to the wiped wallet: the next wallet's exit never pays to them.
        pendingDestination = nil
        pendingFeeRate = nil
        pendingFundingIndex = nil
        fundingAddress = nil
        fundFromSavings = false
        savingsFeeRate = 0
        savingsFeeSats = 0
        savingsFundingRefusedFeeSats = nil
        fundingSeenSats = 0
        fundingSeenCount = 0
        Self.clearReminders()
    }

    /// Stops an exit that has not built anything and whose funding address received nothing, so leaving it
    /// costs nothing: Spark comes back as it was.
    var canCancel: Bool {
        guard let record else { return false }
        return Self.canCancel(record, fundingSeenSats: fundingSeenSats, unresolvedSendAddress: unresolvedSendAddress)
    }

    /// The address of an unresolved savings send, read on every tick and before a cancel.
    private(set) var unresolvedSendAddress: String?
    /// The address of a savings send the node accepted, read with `unresolvedSendAddress`: the record may not hold its
    /// txid yet, after a stop or a failed save.
    private(set) var acceptedSendAddress: String?
    /// The savings payment of the start that a node refused, read on every tick: progress says so and offers to pay
    /// again.
    private(set) var refusedSavingsPayment: OnchainSendAttempt?

    var isSavingsPaymentRefused: Bool {
        record.map { Self.isSavingsPaymentRefused($0, attempt: refusedSavingsPayment, fundingSeenSats: fundingSeenSats) } ?? false
    }

    /// The exit waits for its own savings payment, which the send journal has not seen accepted yet: it may still land,
    /// so Progress says to wait for it before paying from another wallet.
    var isSavingsSendLanding: Bool {
        record.map { Self.isSavingsSendLanding($0, unresolvedSendAddress: unresolvedSendAddress) } ?? false
    }

    /// Only while `record` still waits for that payment: once the own-payment wait forgets it, the ask comes back.
    /// A refused payment is never awaited (its txid is not kept), so a refusal needs no check of its own.
    nonisolated static func isSavingsSendLanding(_ record: SparkExitRecord, unresolvedSendAddress: String?) -> Bool {
        guard record.isAwaitingOwnPayment, let unresolvedSendAddress else { return false }
        return record.funding.contains { $0.address == unresolvedSendAddress }
    }

    /// A node refused the savings payment of `record`'s fee funding, and none was adopted since: only before the exit
    /// is funded, for the payment the start made. Never once funding from another wallet reached the address, as the
    /// last read of it saw: the same payment again would fund it twice.
    nonisolated static func isSavingsPaymentRefused(
        _ record: SparkExitRecord,
        attempt: OnchainSendAttempt?,
        fundingSeenSats: UInt64 = 0
    ) -> Bool {
        guard fundingSeenSats == 0, record.fundedSats == 0,
              record.isActive, case .awaitingFunding = record.phase, record.fundingPaymentTxid == nil,
              let address = record.funding.first?.address, let attempt
        else { return false }
        return attempt.address == address && attempt.status == .rejected
    }

    /// Pays a refused savings payment again: the same attempt, re-signed at the rate the user approved over the inputs
    /// it already spends. Every version spends those inputs, so at most one ever confirms, and nothing waits for the
    /// refused one to be known gone from the mempool first. The txid to wait for, or nil when it was refused again.
    nonisolated static func payRefusedAgain(
        _ refused: OnchainSendAttempt,
        record: SparkExitRecord,
        fundingSeenSats: UInt64 = 0,
        retrySamePayment: (OnchainSendPendingContext) async throws -> OnchainSendOutcome
    ) async throws -> (txid: String, isAccepted: Bool)? {
        guard isSavingsPaymentRefused(record, attempt: refused, fundingSeenSats: fundingSeenSats), refused.canRetrySamePayment else {
            throw OnchainSendAttemptError.unresolved
        }
        let result = try await retrySamePayment(OnchainSendPendingContext(attemptId: refused.id, walletId: refused.walletId, txid: refused.txid))
        guard let txid = fundingTxid(result) else { return nil }
        if case .accepted = result {
            return (txid, true)
        }
        return (txid, false)
    }

    func retrySavingsPayment() async throws {
        // Under the ticks' lock from the check to the saved txid, as the start's payment: a cancel either ends the exit
        // before savings pays again or finds the payment and refuses.
        while isTicking {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        isTicking = true
        defer { isTicking = false }
        if let stored = try? Self.loadRecord(store: store, lostLeafStore: lostLeafStore) {
            record = stored
        }
        // Read again under the lock: a retry from Send Pending may have sent it since the last tick.
        await refreshRefusedSavingsPayment()
        guard let current = record, let refused = refusedSavingsPayment else { return }
        // Funded or forgotten while this waited for the lock: nothing left to pay.
        guard Self.isSavingsPaymentRefused(current, attempt: refused) else { return }
        // Read under the lock, as the funding is paid: another wallet may have funded the address since the last tick.
        // Nothing is sent without that read, and once funding is there Progress shows it and stops offering savings.
        guard let chain, await refreshFundingSeen(chain: chain, record: current) != nil else {
            throw AppError(message: t("wallet__send_error_tx_failed"), debugMessage: "Spark exit funding address could not be read")
        }
        guard Self.isSavingsPaymentRefused(current, attempt: refused, fundingSeenSats: fundingSeenSats) else { return }
        let attempts = attemptService
        let exit = SparkExitFundingRelease.Exit(record: current, earlier: earlierAddresses)
        // The retried attempt is the journal's current one, and this payment.
        try markSavingsSend(current, address: refused.address, earlierAttemptId: nil)
        let paidAgain: (txid: String, isAccepted: Bool)?
        do {
            paidAgain = try await Self.payRefusedAgain(refused, record: current, fundingSeenSats: fundingSeenSats) { context in
                try await attempts.retrySamePayment(
                    using: OnchainWallets.sending, context: context,
                    // The ticks' lock is held here: a save that waits for it would wait for good
                    handOn: { try await self.handOnUnderHeldLock($0) }
                ) { attempt, _ in
                    guard attempt.id == refused.id, attempt.address == refused.address, attempt.status == .rejected
                    else { throw OnchainSendAttemptError.unresolved }
                    // Funding from another wallet may have reached the address while the payment was prepared.
                    try await SparkExitFundingRelease.authorizePayAgain(attempt, exit: exit, chain: chain)
                }
            }
        } catch {
            await refreshSends()
            await settleSavingsSend(after: error)
            await refreshRefusedSavingsPayment()
            throw error
        }
        await refreshRefusedSavingsPayment()
        guard let (txid, isAccepted) = paidAgain else {
            // A node refused it again: its own retry pays it.
            clearSavingsSend()
            throw AppError(message: t("wallet__send_error_tx_failed"), debugMessage: "Spark exit savings payment refused again")
        }
        // Only an accepted payment ends its send: one of unknown outcome may still land, and Progress says so.
        if isAccepted {
            _ = try? await attempts.resumeAcceptedOrdinarySend(walletId: refused.walletId, observedTxid: txid)
        }
        await refreshSends()
        guard var paid = record, paid.createdAt == current.createdAt, paid.isActive else { return }
        paid.setFundingPayment(txid)
        paid.savingsRefusal = nil
        paid.savingsSendStarted = nil
        // Kept as paid even when the save fails, so progress never offers to pay it again.
        do {
            try saveRecord(paid)
        } catch {
            Logger.error("Failed to save the Spark exit funding payment: \(error)", context: "SparkExitManager")
        }
        record = paid
        setFunding(SparkExitMath.fundingState(paid, utxos: nil), for: paid)
        refusedSavingsPayment = nil
        Logger.info("Paid the Spark exit funding from savings again", context: "SparkExitManager")
        Task { await tick() }
    }

    /// How long a payment waits for a tick to end before its replacement is saved. After that it is not sent.
    nonisolated static let handOnLimit: Duration = .seconds(20)

    /// Saves the replacement of a payment from savings to the exit beside its earlier transactions, before it goes out.
    /// Nil when the payment is not the exit's funding, which is read without the ticks' lock first, so no other payment
    /// waits for a tick. Throws when the exit cannot be read, the tick does not end in `limit` or the save fails: the
    /// payment holds the send journal meanwhile, and a tick can wait for that.
    func handOnFunding(_ replacement: OnchainReplacement, limit: Duration = SparkExitManager.handOnLimit) async throws -> OnchainHandedOn? {
        let stored: SparkExitRecord?
        do {
            stored = try SparkExitStore(walletIndex: replacement.walletIndex).load()
        } catch {
            throw AppError(message: t("wallet__send_error_tx_failed"), debugMessage: "The Spark exit could not be read")
        }
        guard stored?.isFunded(by: replacement) == true else { return nil }
        try await waitForTick(limit: limit)
        // Reads the record at once and waits for nothing
        if !hasLoadedRecord || walletIndex != replacement.walletIndex {
            load(walletIndex: replacement.walletIndex)
            guard record != nil else {
                throw AppError(message: t("wallet__send_error_tx_failed"), debugMessage: "The Spark exit could not be read")
            }
        }
        guard let previous = try saveReplacement(replacement) else { return nil }
        return OnchainHandedOn(
            onNotSent: { [weak self] in await self?.takeBack(replacement, previous: previous, keepsVersion: false, limit: limit) },
            onRefused: { [weak self] in await self?.takeBack(replacement, previous: previous, keepsVersion: true, limit: limit) }
        )
    }

    /// The save of the exit's own retry, which already holds the ticks' lock. Nothing else may use it.
    private func handOnUnderHeldLock(_ replacement: OnchainReplacement) throws -> OnchainHandedOn {
        guard let previous = try saveReplacement(replacement) else {
            throw AppError(message: t("wallet__send_error_tx_failed"), debugMessage: "The Spark exit is not paid by this payment")
        }
        return OnchainHandedOn(
            onNotSent: { [weak self] in await self?.undoReplacement(replacement, previous: previous, keepsVersion: false) },
            onRefused: { [weak self] in await self?.undoReplacement(replacement, previous: previous, keepsVersion: true) }
        )
    }

    /// Waits until no tick runs, for `limit` at most. The caller goes on without giving up the main actor in between.
    private func waitForTick(limit: Duration) async throws {
        let deadline = ContinuousClock.now + limit
        while isTicking {
            guard ContinuousClock.now < deadline else {
                throw AppError(message: t("wallet__send_error_tx_failed"), debugMessage: "The Spark exit is busy")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Under the ticks' lock, in one write. The record from before, or nil when this is not the exit's payment.
    private func saveReplacement(_ replacement: OnchainReplacement) throws -> SparkExitRecord? {
        guard let previous = record, previous.isFunded(by: replacement) else { return nil }
        var replaced = previous
        replaced.replaceFundingPayment(replacement.earlierTxids, with: replacement.txid)
        try saveRecord(replaced)
        record = replaced
        return previous
    }

    /// Its own task, so that a caller that was cancelled still tells the exit. Left in place the ID is one more
    /// transaction to look for, and the next ticks show a known one.
    private func takeBack(
        _ replacement: OnchainReplacement, previous: SparkExitRecord, keepsVersion: Bool, limit: Duration
    ) async {
        await Task {
            do {
                try await waitForTick(limit: limit)
                undoReplacement(replacement, previous: previous, keepsVersion: keepsVersion)
            } catch {
                Logger.warn("Failed to take back a Spark exit payment: \(error)", context: "SparkExitManager")
            }
        }.value
    }

    /// Under the ticks' lock. The exit shows the payment as before; with `keepsVersion` it still looks for the
    /// replacement too.
    private func undoReplacement(_ replacement: OnchainReplacement, previous: SparkExitRecord, keepsVersion: Bool) {
        guard var undone = record, undone.createdAt == previous.createdAt else { return }
        if undone.fundingPaymentTxid == replacement.txid {
            undone.fundingPaymentTxid = previous.fundingPaymentTxid
        }
        if !keepsVersion {
            let versions = (undone.fundingPaymentTxids ?? []).filter { $0 != replacement.txid }
            undone.fundingPaymentTxids = versions.count > 1 ? versions : nil
        }
        // Kept in memory even when the save fails; a later tick saves it.
        do {
            try saveRecord(undone)
        } catch {
            Logger.warn("Failed to save a Spark exit payment taken back: \(error)", context: "SparkExitManager")
        }
        record = undone
    }

    /// A savings send to the exit's funding address went out and is unresolved or refused by a node, which its own
    /// retry pays again.
    var hasSavingsSend: Bool {
        guard let record else { return false }
        return Self.hasSavingsSend(
            record,
            isRefused: isSavingsPaymentRefused,
            sendAddresses: [unresolvedSendAddress, acceptedSendAddress]
        )
    }

    /// A savings send to the funding address went out: refused by a node, unresolved, or accepted.
    nonisolated static func hasSavingsSend(_ record: SparkExitRecord, isRefused: Bool, sendAddresses: [String?]) -> Bool {
        isRefused || record.funding.contains { sendAddresses.contains($0.address) }
    }

    /// The start's savings payment of `record`'s fee funding that was refused before it went out, for a fee above the
    /// one confirmed, while progress can offer to pay it at the new fee: before the exit holds any funding, while
    /// nothing reached the funding address, and while no savings send to it went out (`hasSavingsSend`). Funding seen
    /// before (`fundingSeenSats`) stays seen when a later address read fails: never offered over it.
    nonisolated static func savingsRefusal(
        _ record: SparkExitRecord,
        fundingState: SparkExitFundingState?,
        hasSavingsSend: Bool,
        fundingSeenSats: UInt64 = 0
    ) -> SparkExitRecord.SavingsRefusal? {
        guard record.isActive, case .awaitingFunding = record.phase, record.fundingPaymentTxid == nil, !hasSavingsSend,
              !record.isSavingsSendUnsaved, record.fundingShortfallSats != nil, record.fundedSats == 0, fundingSeenSats == 0
        else { return nil }
        switch fundingState {
        case nil, .ask(_, 0): return record.savingsRefusal
        default: return nil
        }
    }

    /// The refused payment to pay at `feeSats` now, read under the ticks' lock over what the funding address holds
    /// (`utxos`, nil when it could not be read): none once funding reached it or the fee is below the refused one.
    nonisolated static func savingsRefusalToPay(
        _ record: SparkExitRecord,
        utxos: [EsploraUtxo]?,
        hasSavingsSend: Bool,
        feeSats: UInt64
    ) -> SparkExitRecord.SavingsRefusal? {
        guard let utxos,
              let refusal = savingsRefusal(record, fundingState: SparkExitMath.fundingState(record, utxos: utxos), hasSavingsSend: hasSavingsSend),
              refusal.feeSats <= feeSats
        else { return nil }
        return refusal
    }

    /// `record` after its savings payment of `sats` failed with `error`: noted as refused when it was refused before it
    /// went out for a higher fee, so progress offers it at that fee; forgotten when it may have gone out, as its own
    /// retry or the exit's wait takes over; nil when nothing changes.
    nonisolated static func refusing(_ record: SparkExitRecord, sats: UInt64, after error: Error) -> SparkExitRecord? {
        var refusing = record
        switch error {
        case let OnchainSendAttemptError.preDispatch(refused):
            guard let feeSats = (refused as? SparkFundingChanged)?.preparedFeeSats else { return nil }
            refusing.savingsRefusal = .init(sats: sats, feeSats: feeSats)
        case OnchainSendAttemptError.blocked, OnchainSendAttemptError.duplicate:
            // Nothing of this payment went out.
            return nil
        default:
            refusing.savingsRefusal = nil
        }
        return refusing.savingsRefusal == record.savingsRefusal ? nil : refusing
    }

    /// Notes what `error` means for the start's refused savings payment (`refusing`).
    private func noteSavingsRefusal(_ record: SparkExitRecord, sats: UInt64, after error: Error) {
        guard let refusing = Self.refusing(record, sats: sats, after: error) else { return }
        do {
            try saveRecord(refusing)
            self.record = refusing
        } catch {
            Logger.error("Failed to save the refused Spark exit savings payment: \(error)", context: "SparkExitManager")
        }
    }

    /// Pays the start's refused savings payment at `feeSats`, the fee progress showed, which it never exceeds: a higher
    /// one is refused again and noted for the next price.
    func paySavingsRefusal(satsPerVbyte: UInt32, feeSats: UInt64) async throws {
        // Under the ticks' lock from the check to the saved txid, as the start's payment: a cancel either ends the exit
        // before savings pays or finds the payment and refuses.
        while isTicking {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        isTicking = true
        defer { isTicking = false }
        if let stored = try? Self.loadRecord(store: store, lostLeafStore: lostLeafStore) {
            record = stored
        }
        // The send attempt itself, as a tick reads it: not read yet after a relaunch.
        await refreshSends()
        await refreshRefusedSavingsPayment()
        // A lost payment is kept: it was paid, so nothing is due.
        if let current = record, await keepSavingsSend(current).fundingPaymentTxid != nil {
            Task { await tick() }
            return
        }
        // Checked under the lock, over the address read now: funding may have reached it since the last tick.
        let address = record?.funding.first?.address
        let utxos: [EsploraUtxo]? = if let address {
            try? await chain?.utxos(address: address)
        } else {
            nil
        }
        // Progress shows what the read found, so it stops offering savings once funding arrived.
        if let current = record, current.fundingShortfallSats != nil, let utxos {
            noteFundingSeen(current, utxos: utxos)
        }
        guard let current = record, let address,
              let refusal = Self.savingsRefusalToPay(current, utxos: utxos, hasSavingsSend: hasSavingsSend, feeSats: feeSats)
        else {
            throw AppError(message: t("wallet__send_error_tx_failed"), debugMessage: "No refused Spark exit savings payment")
        }
        let earlierAttemptId = try await attemptService.journalAttempt()?.id.uuidString
        let marked = try markSavingsSend(current, address: address, earlierAttemptId: earlierAttemptId)
        let txid: String
        do {
            txid = try await payFunding(address: address, sats: refusal.sats, satsPerVbyte: satsPerVbyte, feeSats: feeSats)
        } catch {
            // A payment that went out and failed shows as such, with its own retry.
            await refreshSends()
            await settleSavingsSend(after: error)
            if let settled = record, settled.fundingPaymentTxid == nil {
                noteSavingsRefusal(settled, sats: refusal.sats, after: error)
            }
            await refreshRefusedSavingsPayment()
            throw error
        }
        var paid = record ?? marked
        paid.setFundingPayment(txid)
        paid.savingsRefusal = nil
        paid.savingsSendStarted = nil
        // Kept as paid even when the save fails, so progress never offers to pay it again.
        do {
            try saveRecord(paid)
        } catch {
            Logger.error("Failed to save the Spark exit funding payment: \(error)", context: "SparkExitManager")
        }
        record = paid
        savingsFundingRefusedFeeSats = nil
        setFunding(SparkExitMath.fundingState(paid, utxos: nil), for: paid)
        Task { await tick() }
    }

    /// Keeps a savings payment that went out, whose txid a stop or failed save lost, as the exit's payment
    /// (`keepingSavingsSend`), as paid even when the save fails, as after the payment; forgets a started one that never
    /// went out. Only after the journal is read, before a later send can take its place there; under the ticks' lock,
    /// so it never runs between marking a payment and its admission to the journal. The record now.
    @discardableResult
    private func keepSavingsSend(_ current: SparkExitRecord) async -> SparkExitRecord {
        guard Self.canKeepSavingsSend(current) else { return current }
        // The journal's attempt to any address: one elsewhere says the journal moved on, not that nothing went out.
        let journalWallet = currentWalletIndex()
        let attempt: OnchainSendAttempt?
        do {
            attempt = try await attemptService.journalAttempt()
        } catch {
            return current
        }
        if attempt == nil, journalWallet == walletIndex, await isStartedSendNeverSent(current) {
            Logger.info("Forgetting the started Spark exit savings payment the journal never sent", context: "SparkExitManager")
            clearSavingsSend()
            return record ?? current
        }
        guard let updated = Self.keepingSavingsSend(current, attempt: attempt) else { return current }
        guard updated.fundingPaymentTxid != nil else {
            Logger.info("Forgetting the started Spark exit savings payment that never went out", context: "SparkExitManager")
            clearSavingsSend()
            return record ?? current
        }
        Logger.warn("Keeping a Spark exit funding the record lost", context: "SparkExitManager")
        do {
            try saveRecord(updated)
        } catch {
            Logger.error("Failed to save the Spark exit funding payment: \(error)", context: "SparkExitManager")
        }
        record = updated
        setFunding(SparkExitMath.fundingState(updated, utxos: nil), for: updated)
        return updated
    }

    /// `keepSavingsSend` under the ticks' lock.
    func keepSavingsSendLocked() async {
        while isTicking {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        isTicking = true
        defer { isTicking = false }
        if let current = record {
            await keepSavingsSend(current)
        }
    }

    /// Whether the started savings payment of `record` never went out, once the send journal holds no attempt: the
    /// journal belongs to the exit's wallet and saves a send before it goes out, and no transaction ever reached the
    /// started payment's address. The address read covers a payment the journal no longer holds: one a later send
    /// replaced before that send was dropped, or one from a journal a restore did not bring back.
    private func isStartedSendNeverSent(_ record: SparkExitRecord) async -> Bool {
        guard let address = record.savingsSendStarted?.address, currentWalletIndex() == walletIndex, let chain,
              let isUsed = try? await chain.isAddressUsed(address: address) else { return false }
        return !isUsed
    }

    /// Saves `current` marked before a savings payment of its funding to `address` goes out: nothing goes out unless
    /// the mark is saved. Its height comes from the next tick's tip: the one in memory may be an earlier exit's or stale.
    @discardableResult
    private func markSavingsSend(_ current: SparkExitRecord, address: String, earlierAttemptId: String?) throws -> SparkExitRecord {
        var marked = current
        marked.savingsSendStarted = .init(address: address, atHeight: nil, earlierAttemptId: earlierAttemptId)
        try saveRecord(marked)
        record = marked
        setFunding(SparkExitMath.fundingState(marked, utxos: nil), for: marked)
        return marked
    }

    /// Ends the hold of a started savings payment: the ask shows until the next read of the address.
    private func clearSavingsSend() {
        guard var cleared = record, cleared.savingsSendStarted != nil else { return }
        cleared.savingsSendStarted = nil
        // Kept in memory even when the save fails; a later tick saves it.
        do {
            try saveRecord(cleared)
        } catch {
            Logger.warn("Failed to clear the started Spark exit savings payment: \(error)", context: "SparkExitManager")
        }
        record = cleared
        if case .paid = storedFundingState, !cleared.isAwaitingOwnPayment {
            setFunding(nil, for: cleared)
        }
    }

    /// After a savings payment of the funding failed with `error`: one that sent nothing ends the hold; else the
    /// journal, read again, tells whether it went out.
    private func settleSavingsSend(after error: Error) async {
        if Self.sentNothing(error) {
            clearSavingsSend()
        } else if let current = record {
            await keepSavingsSend(current)
        }
    }

    /// The savings payment that failed with `error` never went out.
    nonisolated static func sentNothing(_ error: Error) -> Bool {
        switch error {
        case OnchainSendAttemptError.preDispatch, OnchainSendAttemptError.blocked, OnchainSendAttemptError.duplicate: true
        default: false
        }
    }

    /// The savings sends in the journal, from one read of it.
    private func refreshSends() async {
        let sends = await attemptService.sendAddresses()
        unresolvedSendAddress = sends.unresolved
        acceptedSendAddress = sends.accepted?.address
    }

    nonisolated static func canKeepSavingsSend(_ record: SparkExitRecord) -> Bool {
        guard record.isActive, case .awaitingFunding = record.phase, record.fundingPaymentTxid == nil else { return false }
        return record.savingsRefusal != nil || record.savingsSendStarted != nil
    }

    /// `record` keeping the savings payment to its funding address that the journal's `attempt` went out with, when a
    /// stop or failed save lost its txid, or without a started payment that never went out; nil when nothing changes.
    /// Only while a refusal or a started payment is on record, so a payment the exit forgot since (dropped, or short)
    /// is never kept again.
    nonisolated static func keepingSavingsSend(_ record: SparkExitRecord, attempt: OnchainSendAttempt?) -> SparkExitRecord? {
        guard canKeepSavingsSend(record), let address = record.funding.first?.address else { return nil }
        let started = record.savingsSendStarted
        // The journal's attempt from before the started payment is never it.
        let own = attempt.flatMap { $0.address == address && $0.id.uuidString != started?.earlierAttemptId ? $0 : nil }
        let isNoAnswer = own?.status == .pending || own?.status == .unknown
        if let own, let txid = own.txid, own.status == .accepted || (started != nil && isNoAnswer) {
            var paid = record
            paid.fundingPaymentTxid = txid
            // Any of its transactions can be the one that lands
            paid.fundingPaymentTxids = own.recoveryContext.flatMap { $0.candidateTxids.count > 1 ? $0.candidateTxids : nil }
            paid.savingsRefusal = nil
            paid.savingsSendStarted = nil
            return paid
        }
        // Only the earlier attempt: nothing was admitted, so nothing went out. One a node refused is paid again by its
        // own retry. No attempt at all proves nothing here: only the journal's wallet and an unused address rule out
        // a payment the journal no longer holds.
        let isNotSent = (attempt != nil && attempt?.id.uuidString == started?.earlierAttemptId) || own?.status == .rejected
        guard started != nil, isNotSent else { return nil }
        var cleared = record
        cleared.savingsSendStarted = nil
        return cleared
    }

    func refreshRefusedSavingsPayment() async {
        let attempt = try? await attemptService.blockingAttempt()
        refusedSavingsPayment = attempt?.status == .rejected ? attempt : nil
    }

    /// What the exit still brings to savings, for its own transfer's in-transfer amount; nil without one.
    var inTransfer: (transferId: String, sats: UInt64)? {
        guard let record, let transferId = record.transferId else { return nil }
        return (transferId, SparkExitMath.inTransferSats(record, fundingSeenSats: fundingSeenSats))
    }

    /// Nothing built, nothing paid from savings and nothing seen at the funding address, and no unresolved savings send
    /// to that address: such a send can still be retried from Send, always to the same address, which a forgotten exit
    /// would no longer watch.
    nonisolated static func canCancel(_ record: SparkExitRecord, fundingSeenSats: UInt64, unresolvedSendAddress: String? = nil) -> Bool {
        guard record.recovery == nil, record.fundedSats == 0, fundingSeenSats == 0, record.fundingPaymentTxid == nil,
              !record.isSavingsSendUnsaved
        else { return false }
        if let unresolvedSendAddress, record.funding.contains(where: { $0.address == unresolvedSendAddress }) {
            return false
        }
        if case .awaitingFunding = record.phase {
            return true
        }
        return false
    }

    enum CancelOutcome: Equatable {
        /// Nothing reached the funding address: the exit is forgotten and Spark comes back.
        case forget
        /// Funding reached it after all: the exit ends and sends that funding back to savings.
        case sweepFunding([SparkExitRecord.Leftover])
        /// The address could not be read: nothing changes.
        case keep
        /// The exit can no longer be cancelled, such as once a tick adopted its funding: nothing changes.
        case notCancellable
    }

    /// What cancelling does, given what the funding address holds now (nil when it could not be read).
    /// What a tapped exit notification does now.
    enum NotificationOpen: Equatable {
        case wait, open, drop
    }

    /// It waits for the record to load, opens the exit while it shows a result, and is let go once the loaded record
    /// shows none, so a later result never jumps to Progress.
    nonisolated static func notificationOpen(opensProgress: Bool, showsResult: Bool, hasLoadedRecord: Bool) -> NotificationOpen {
        guard opensProgress else { return .drop }
        if showsResult {
            return .open
        }
        return hasLoadedRecord ? .drop : .wait
    }

    /// The funding index counter once an exit using `index` is forgotten.
    /// Given back when it is the last one used, so the next exit watches that address again.
    nonisolated static func fundingCounterAfterForget(_ counter: Int, index: UInt32) -> Int {
        counter == Int(index) + 1 ? Int(index) : counter
    }

    nonisolated static func cancelOutcome(utxos: [EsploraUtxo]?) -> CancelOutcome {
        guard let utxos else { return .keep }
        guard !utxos.isEmpty else { return .forget }
        return .sweepFunding(utxos.map { SparkExitRecord.Leftover(txid: $0.txid, vout: $0.vout, valueSats: $0.value) })
    }

    /// Notes that the user opened the result of an exit that failed or lost leaves, so Emergency exit starts a new
    /// one next time.
    func markResultSeen() {
        guard var record, record.hasUnseenResult else { return }
        record.isResultSeen = true
        do {
            try store.save(record)
            self.record = record
        } catch {
            Logger.error("Failed to save the seen Spark exit result: \(error)", context: "SparkExitManager")
        }
    }

    /// Reads the funding address first: a payment that arrived since the last tick is never orphaned. With funding there
    /// the record stays, ends as cancelled and its leftover sweep returns the funding to savings.
    /// Holds the same lock as the driver's ticks and the background run for the whole cancel, and decides on the record
    /// as stored now: one a tick funded, built or published meanwhile is never cancelled.
    @discardableResult
    func cancel() async -> CancelOutcome {
        while isTicking {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        isTicking = true
        defer { isTicking = false }
        if let stored = try? Self.loadRecord(store: store, lostLeafStore: lostLeafStore) {
            record = stored
        }
        await refreshSends()
        // A savings payment the record lost is kept first, so it stops the cancel.
        if let current = record {
            await keepSavingsSend(current)
        }
        guard canCancel, var record, let address = record.funding.first?.address else { return .notCancellable }
        let utxos = try? await chain?.utxos(address: address)
        let outcome = Self.cancelOutcome(utxos: utxos)
        switch outcome {
        case .keep:
            Logger.warn("Spark exit not cancelled: its funding address could not be read", context: "SparkExitManager")
            return outcome
        case .notCancellable:
            return outcome
        case let .sweepFunding(leftover):
            record.phase = .failed(reason: SparkExitRecord.cancelledReason)
            record.isCancelled = true
            record.isResultSeen = true
            record.leftover = leftover
            record = record.withAddressWatch(from: Date())
            do {
                try saveRecord(record)
            } catch {
                Logger.error("Failed to save the cancelled Spark exit: \(error)", context: "SparkExitManager")
                return .keep
            }
            self.record = record
            if let transferId = record.transferId {
                try? await TransferService(lightningService: .shared).markSettled(id: transferId)
            }
            await reattachSpark(isCancel: true)
            Logger.info("Cancelled the Spark exit after funding arrived; sweeping it back to savings", context: "SparkExitManager")
            // After the lock is released by this function's return.
            Task { await tick() }
            return outcome
        case .forget:
            break
        }
        // Its address stays listed, and is read for a late payment while the app is in the foreground for four weeks.
        if let cancelled = SparkExitEarlierAddress.cancelledFunding(record, network: Env.bitkitCoreNetwork, at: Date()) {
            do {
                earlierAddresses = try earlierAddressStore.add(cancelled)
            } catch {
                Logger.warn("Failed to keep the cancelled Spark exit's address: \(error)", context: "SparkExitManager")
            }
        }
        try? store.delete()
        self.record = nil
        Self.clearReminders()
        // A payment that lands at the forgotten address late is then seen by the next exit, which uses it again.
        let counter = UserDefaults.standard.integer(forKey: fundingIndexKey)
        UserDefaults.standard.set(Self.fundingCounterAfterForget(counter, index: record.fundingIndex), forKey: fundingIndexKey)
        // The counter rides the metadata backup, which its dynamic key does not mark by itself.
        SettingsViewModel.shared.notifyAppStateChanged()
        if let transferId = record.transferId {
            try? await TransferService(lightningService: .shared).markSettled(id: transferId)
        }
        await reattachSpark(isCancel: true)
        Logger.info("Cancelled the Spark exit before it was funded", context: "SparkExitManager")
        return .forget
    }

    /// Ticks every minute while the app is active and an exit runs. Each step of an exit needs Bitkit to publish it.
    func runWhileActive() async {
        await refreshEarlierAddresses()
        await lookAtEndedAddress(now: Date())
        while !Task.isCancelled, needsDriving {
            await tick()
            try? await Task.sleep(nanoseconds: Self.foregroundTickSeconds * 1_000_000_000)
        }
    }

    /// Reads the funding address of an ended exit for coins that arrived since, whatever transaction paid them: they join
    /// its leftover, which the loop then sweeps to savings. It reads for about four weeks and ends with the first read
    /// that works at or after them, but not while a sweep is out or the leftover waits. The look alone neither shows the
    /// exit as running nor asks for background runs.
    func lookAtEndedAddress(now: Date) async {
        guard !isTicking, let ended = record, !ended.isActive, ended.isAddressWatchOver != true else { return }
        let watched = ended.withAddressWatch(from: now)
        let utxos: [EsploraUtxo]? = if let address = ended.funding.first?.address {
            try? await chain?.utxos(address: address)
        } else {
            nil
        }
        // Read without the ticks' lock: what a tick or a cancel changed meanwhile counts, and the next look comes
        guard !isTicking, record == ended else { return }
        let looked = utxos.map { watched.withAddressLooked($0, at: now) } ?? watched
        guard looked != ended else { return }
        do {
            try saveRecord(looked)
        } catch {
            Logger.warn("Failed to save the look at an ended Spark exit's address: \(error)", context: "SparkExitManager")
            return
        }
        record = looked
        if looked.needsDriving, !ended.needsDriving {
            Logger.info("Adding coins that reached an ended Spark exit to its leftover", context: "SparkExitManager")
        }
    }

    /// `updated` with the end of its address reads set once the exit ended.
    private func watchingAddress(_ updated: SparkExitRecord) -> SparkExitRecord {
        let watched = updated.withAddressWatch(from: Date())
        guard watched != updated else { return updated }
        do {
            try saveRecord(watched)
        } catch {
            // The first look sets it then
            Logger.warn("Failed to save how long an ended Spark exit's address is read: \(error)", context: "SparkExitManager")
        }
        return watched
    }

    func tick() async {
        // Every tick asks for the next background run, so one failed or skipped tick never ends the chain.
        defer {
            if needsDriving {
                Self.scheduleBackgroundRuns()
            }
        }
        guard !isTicking, var current = record, Self.canDrive(current, startingCreatedAt: startingCreatedAt), let chain else { return }
        isTicking = true
        defer { isTicking = false }
        let store = store
        let walletIndex = walletIndex
        // A reconnect for the exit that failed leaves Spark ready but disconnected: the tick connects it again.
        if SparkManager.shared.isReady, !SparkManager.shared.isConnected {
            _ = await SparkManager.shared.connectForExit(walletIndex: walletIndex, timeout: Self.reconnectTimeoutSeconds)
        }
        let driver = SparkExitDriver(
            chain: chain,
            recovering: SparkManager.shared.exitRecovering,
            makeSigner: { try Self.signer(walletIndex: walletIndex, index: $0) },
            save: saveRecord,
            trustedFeeRate: Self.trustedFeeRate
        )
        do {
            tipHeight = await (try? chain.tipHeight()) ?? tipHeight
            await refreshSends()
            // Kept before a later send can take its place in the journal.
            current = await keepSavingsSend(current)
            await refreshRefusedSavingsPayment()
            await refreshNetworkFees(chain: chain)
            let seen = await refreshFundingSeen(chain: chain, record: current)
            var updated = try await watchingAddress(driver.tick(current))
            // A tick that adopted the funding and came up short would otherwise keep showing that payment as seen, and
            // one that forgot the exit's own payment would keep hiding the ask.
            // So does one that stopped waiting for an unsaved savings payment.
            if updated.phase != current.phase || updated.fundingPaymentTxid != current.fundingPaymentTxid ||
                updated.isSavingsSendUnsaved != current.isSavingsSendUnsaved
            {
                await refreshFundingSeen(chain: chain, record: updated, earlier: seen)
            }
            // The result may have been opened while this tick ran; a reset the driver made, such as for change kept
            // after the result was opened, stays.
            if record?.isResultSeen == true, current.isResultSeen != true, updated.isResultSeen != true {
                updated.isResultSeen = true
                try? store.save(updated)
            }
            record = updated
            if Self.isFundingAskWithdrawn(updated, previous: current) {
                Self.dismissDeliveredFundingNotifications(record: updated)
            }
            earlierAddresses = (try? earlierAddressStore.load()) ?? earlierAddresses
            lastError = nil
            await afterTick(updated, wasActive: current.isActive)
        } catch {
            lastError = error.localizedDescription
            Logger.error("Spark exit tick failed: \(error)", context: "SparkExitManager")
            // The driver saved along the way: the next tick starts from what is on disk, never from the copy it began with.
            let stored = (try? Self.loadRecord(store: store, lostLeafStore: lostLeafStore)) ?? current
            record = stored
            await scheduleReminders(stored)
        }
    }

    private func afterTick(_ record: SparkExitRecord, wasActive: Bool) async {
        if let transferId = record.transferId {
            try? TransferStorage.shared.updateClaimableAtHeight(id: transferId, claimableAtHeight: record.claimableAtHeight)
        }
        await settleIfFinished(record)
        await scheduleReminders(record)
        if wasActive, !record.isActive {
            await reattachSpark()
        }
    }

    /// Ends the exit's transfer once the sweep reaches savings or once the exit ended, so its amount is never counted
    /// both as in transfer and in the on-chain balance. Runs on every tick and launch until it holds. A sweep of a
    /// generation the failed-leaf retry replaced is looked for too.
    private func settleIfFinished(_ record: SparkExitRecord) async {
        guard let transferId = record.transferId, let transfer = try? TransferStorage.shared.getById(transferId) else { return }
        let activity = CoreService.shared.activity
        var isSweepSeen = false
        // The sweep's activity is marked as a transfer even after the transfer settled: it may reach the activity
        // list only later.
        for txid in SparkExitMath.sweepTxids(record) {
            guard await activity.hasOnchainActivityForTxid(txid: txid) else { continue }
            await activity.markOnchainActivityAsTransfer(txId: txid)
            isSweepSeen = true
        }
        guard Self.isTransferFinished(record, isSweepSeen: isSweepSeen), !transfer.isSettled else { return }
        try? await TransferService(lightningService: .shared).markSettled(id: transferId)
    }

    /// The exit's transfer ends once the exit ended, or once its sweep reached savings and no leaf is outstanding (a
    /// failed cooperative one before or during its retry, or one a build skipped): the value those leaves hold stays in
    /// transfer, less what already reached savings (`inTransferSats`).
    nonisolated static func isTransferFinished(_ record: SparkExitRecord, isSweepSeen: Bool) -> Bool {
        !record.isActive || (isSweepSeen && !record.hasLeavesOutstanding)
    }

    /// Settles exit transfers no running exit owns, so their amount never stays in transfer to savings for good.
    private func settleOrphanedTransfers(_ record: SparkExitRecord?) async {
        guard let active = try? TransferStorage.shared.getActiveTransfers() else { return }
        for id in SparkExitMath.orphanedTransferIds(active, record: record) {
            Logger.warn("Settling Spark exit transfer \(id) with no running exit", context: "SparkExitManager")
            try? await TransferService(lightningService: .shared).markSettled(id: id)
        }
    }

    private func reattachSpark(isCancel: Bool = false) async {
        let spark = SparkManager.shared
        await spark.reconnectForExit(isCancel: isCancel)
        // A Spark the reconnect left disconnected stays off the rail, so Lightning keeps paying through LDK.
        if LightningService.shared.channelFreeRail == nil, spark.isReady, spark.isConnected {
            LightningService.shared.channelFreeRail = spark
        }
        spark.onStateChanged?()
    }

    /// Only new funding counts: the adopted inputs and the CPFP change at the address are already part of the exit.
    /// Reads the funding address for `record`, falling back to `earlier` when the read fails; the UTXOs it went by, or
    /// nil when it could not be read or the exit has nothing to fund.
    @discardableResult
    private func refreshFundingSeen(
        chain: SparkExitChain, record: SparkExitRecord, earlier: [EsploraUtxo]? = nil
    ) async -> [EsploraUtxo]? {
        guard let address = record.funding.first?.address else { return nil }
        fundingAddress = address
        guard record.fundingShortfallSats != nil else {
            // Adopted, or nothing to fund: what was seen is part of the exit now, never funding still to count.
            fundingSeenSats = 0
            fundingSeenCount = 0
            setFunding(nil, for: record)
            return nil
        }
        let utxos = await Self.fundingReread(try? chain.utxos(address: address), earlier: earlier)
        noteFundingSeen(record, utxos: utxos)
        return utxos
    }

    /// The funding address read again after a tick changed the exit, or the tick's first read when that one failed: a
    /// short savings payment the first read saw still counts, so the ask is for the rest, never the whole shortfall.
    nonisolated static func fundingReread(_ read: [EsploraUtxo]?, earlier: [EsploraUtxo]?) -> [EsploraUtxo]? {
        read ?? earlier
    }

    /// What `utxos` at the funding address, nil when unread, says the exit still needs.
    private func noteFundingSeen(_ record: SparkExitRecord, utxos: [EsploraUtxo]?) {
        if let utxos {
            fundingSeenSats = SparkExitMath.newFunding(utxos, record: record).reduce(0) { $0 + $1.value }
        }
        setFunding(SparkExitMath.fundingState(record, utxos: utxos), askTotal: SparkExitMath.fundingAskTotal(record, utxos: utxos), for: record)
    }

    private func setFunding(_ state: SparkExitFundingState?, askTotal: UInt64? = nil, for record: SparkExitRecord) {
        storedFundingState = state
        storedFundingAskTotal = askTotal
        fundingExitCreatedAt = record.createdAt
    }

    /// Whether funding read for the exit created at `createdAt` belongs to `record`: a cancelled exit's savings
    /// payment or funding ask never shows for the next one.
    nonisolated static func isFundingOfExit(_ createdAt: Date?, record: SparkExitRecord?) -> Bool {
        createdAt != nil && createdAt == record?.createdAt
    }

    private func refreshNetworkFees(chain: SparkExitChain) async {
        if SparkManager.shared.exitRecovering != nil, let fees = try? await SparkManager.shared.exitNetworkFees() {
            networkFees = fees
        } else if let fees = try? await chain.networkFees() {
            networkFees = fees
        }
    }

    // MARK: Fee bump

    /// Whether the running exit can move to a higher fee: it is underpriced (refused under the mempool's minimum, or
    /// accepted and unconfirmed for more than `unconfirmedBlocksToSurface` blocks), or the network's next-block rate
    /// is above its own. Not while it rebuilds or waits for funding, and not once only leaves the operators hold are left.
    var canPayHigherFee: Bool {
        guard let record else { return false }
        return Self.canPayHigherFee(record, tip: tipHeight, isNetworkAboveExitRate: isNetworkAboveExitRate)
    }

    /// A recovery of the exit's own still has a step to confirm: a failed-leaf retry that built one counts too, its
    /// timing kept for the leaves still outstanding. One waiting only on the operators has nothing to speed up.
    nonisolated static func canPayHigherFee(_ record: SparkExitRecord, tip: UInt32?, isNetworkAboveExitRate: Bool) -> Bool {
        guard record.phase == .running, !record.isRebuilding, let recovery = record.recovery?.response else { return false }
        let hasStepToConfirm = recovery.transactions.contains {
            if case .confirmed = $0.status {
                return false
            }
            return true
        }
        guard !record.isRetryingFailedLeaves || hasStepToConfirm else { return false }
        return record.underpricedStep(tip: tip) != nil || isNetworkAboveExitRate
    }

    /// The network's next-block rate is above the exit's.
    var isNetworkAboveExitRate: Bool {
        guard let record, let networkFees else { return false }
        return networkFees.fastest > record.feeRateSatPerVbyte
    }

    /// Prices each higher rate against what the exit's funding holds now.
    func loadFeeBumpOptions() async {
        guard let record, let chain else { return }
        isPricingFeeBump = true
        feeBumpError = nil
        isFeeBumpLeavingLeaves = false
        defer { isPricingFeeBump = false }
        await refreshNetworkFees(chain: chain)
        guard let networkFees else {
            feeBumpError = t("lightning__spark_exit__fee_bump_error")
            return
        }
        let walletIndex = walletIndex
        let driver = SparkExitDriver(
            chain: chain,
            recovering: SparkManager.shared.exitRecovering,
            makeSigner: { try Self.signer(walletIndex: walletIndex, index: $0) },
            save: { _ in }
        )
        var options = SparkExitFeeBumpOption.options(exitRate: record.feeRateSatPerVbyte, fees: networkFees)
        var leavesBehind = false
        for i in options.indices {
            do {
                options[i].extraSats = try await driver.feeBumpShortfall(record, rate: options[i].rate)
            } catch let SparkExitFeeBumpError.leavesBehind(sats) {
                leavesBehind = true
                Logger.info(
                    "Spark exit fee bump to \(options[i].rate) sat/vB would leave \(sats) sats on Spark; not offered",
                    context: "SparkExitManager"
                )
            } catch {
                Logger.warn("Failed to price a Spark exit fee bump to \(options[i].rate) sat/vB: \(error)", context: "SparkExitManager")
            }
        }
        feeBumpOptions = options.filter { $0.extraSats != nil }
        if feeBumpOptions.isEmpty {
            if leavesBehind {
                isFeeBumpLeavingLeaves = true
            } else {
                feeBumpError = t("lightning__spark_exit__fee_bump_error")
            }
        }
    }

    /// An ended exit keeps a savings payment that went out after it ended as pending, so the exit is driven until the
    /// payment reaches the funding address and joins the leftover sweep (`followEndedPayment`). Nil while the exit is
    /// active (its funding adopts the payment), without a txid, or while an earlier payment is still followed.
    nonisolated static func followingLatePayment(_ record: SparkExitRecord, txid: String?) -> SparkExitRecord? {
        guard !record.isActive, let txid, !record.isEndedPaymentPending else { return nil }
        var record = record
        record.setFundingPayment(txid)
        record.fundingPaymentSeenAtHeight = nil
        record.fundingPaymentMissingSince = nil
        return record
    }

    /// Notes what savings pays in fees to send the extra funding of `rate`; nil when it cannot.
    func setFeeBumpPaymentFee(rate: UInt64, sats: UInt64?) {
        guard let i = feeBumpOptions.firstIndex(where: { $0.rate == rate }) else { return }
        feeBumpOptions[i].paymentFeeSats = sats.map { Self.feeBumpPaymentFee(priced: $0, refusedFeeSats: feeBumpRefusedFees[rate]) }
    }

    /// Notes the savings fee the start's funding payment was refused for, so the next funding prices and approves it.
    func noteSavingsFundingRefused(preparedFeeSats: UInt64?) {
        savingsFundingRefusedFeeSats = preparedFeeSats
    }

    /// Notes the savings fee a higher-fee payment at `rate` was refused for, so the next confirm approves it.
    func noteFeeBumpRefused(rate: UInt64, preparedFeeSats: UInt64?) {
        feeBumpRefusedFees[rate] = preparedFeeSats
    }

    /// The fee a higher-fee payment is confirmed at: coin selection can need more than the estimate, so after a refusal
    /// at least the fee it was refused for.
    nonisolated static func feeBumpPaymentFee(priced: UInt64, refusedFeeSats: UInt64?) -> UInt64 {
        max(priced, refusedFeeSats ?? 0)
    }

    /// Moves the exit to `option`'s rate: pays its extra funding from savings at `savingsFeeRate` first, then rebuilds
    /// what has not confirmed at the new rate, which replaces it on the network.
    func payHigherFee(_ option: SparkExitFeeBumpOption, savingsFeeRate: UInt32) async throws {
        guard let extraSats = option.extraSats, let address = record?.funding.first?.address, canPayHigherFee else {
            throw AppError(message: t("lightning__spark_exit__fee_bump_error"), debugMessage: "No fee bump to pay")
        }
        var txid: String?
        if extraSats > 0 {
            // The payment goes out on Bitkit's chain: while Spark reads another, the exit would never see it.
            guard SparkManager.shared.canFundFromChain else {
                throw AppError(message: t("lightning__spark_exit__fee_bump_error"), debugMessage: "Spark does not read Bitkit's chain")
            }
            guard let paymentFeeSats = option.paymentFeeSats else {
                throw AppError(message: t("lightning__spark_exit__fee_bump_error"), debugMessage: "Fee bump payment not priced")
            }
            txid = try await payFunding(address: address, sats: extraSats, satsPerVbyte: savingsFeeRate, feeSats: paymentFeeSats)
        }
        // Written between ticks, so a tick in flight never saves over it.
        while isTicking {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard var record else { return }
        // The exit may have ended while savings paid: the extra stays at the funding address for the leftover sweep.
        guard record.phase == .running, !record.isRebuilding else {
            Logger.warn("Spark exit ended while its higher fee was paid; the payment goes back with the leftover", context: "SparkExitManager")
            if let followed = Self.followingLatePayment(record, txid: txid) {
                try saveRecord(followed)
                self.record = followed
                Task { await tick() }
            }
            return
        }
        record.applyFeeBump(rate: option.rate, extraSats: extraSats, paymentTxid: txid)
        try saveRecord(record)
        self.record = record
        setFunding(SparkExitMath.fundingState(record, utxos: nil), askTotal: storedFundingAskTotal, for: record)
        Logger.info("Spark exit moves to \(option.rate) sat/vB with \(extraSats) sats more funding", context: "SparkExitManager")
        Task { await tick() }
    }

    // MARK: Quote

    func loadQuote() async {
        isQuoting = true
        quoteError = nil
        defer { isQuoting = false }
        do {
            guard let recovering = SparkManager.shared.exitRecovering else {
                throw AppError(message: "Spark is not connected", debugMessage: nil)
            }
            // Value an interrupted leaf optimization still owes the wallet would otherwise stay out of the quote.
            await SparkManager.shared.settleForExit()
            let feeRate = try await SparkManager.shared.exitFeeRate()
            let destination: String = if let pendingDestination {
                pendingDestination
            } else {
                try await newSavingsAddress()
            }
            let newQuote = try await SparkExitQuote.prepare(
                recovering,
                feeRateSatPerVbyte: feeRate,
                destination: destination,
                lostLeafIds: (try? lostLeafStore.load()) ?? []
            )
            let fundingIndex = if let pendingFundingIndex {
                pendingFundingIndex
            } else {
                try await nextFundingIndex()
            }
            let fundingAddress = try Self.fundingKey(walletIndex: walletIndex, index: fundingIndex).address
            useQuote(newQuote, destination: destination, feeRate: feeRate, fundingIndex: fundingIndex, fundingAddress: fundingAddress)
        } catch {
            Logger.error("Failed to quote the Spark exit: \(error)", context: "SparkExitManager")
            quote = nil
            quoteError = t("lightning__spark_exit__quote_error")
        }
    }

    /// The quote the funding and confirm screens show, and `start()` starts from.
    func useQuote(_ quote: SparkExitQuote, destination: String, feeRate: UInt64, fundingIndex: UInt32, fundingAddress: String) {
        // What reached another address, an earlier exit's, is not this exit's funding.
        if self.fundingAddress != fundingAddress {
            fundingSeenSats = 0
            fundingSeenCount = 0
        }
        pendingDestination = destination
        pendingFeeRate = feeRate
        pendingFundingIndex = fundingIndex
        self.quote = quote
        self.fundingAddress = fundingAddress
    }

    /// Watches the funding address while the user pays the emergency fees from another wallet, calling `onRead` after
    /// each read that succeeded.
    func watchFundingAddress(onRead: () -> Void = {}) async {
        while !Task.isCancelled {
            if await readFundingAddress() != nil {
                onRead()
            }
            try? await Task.sleep(nanoseconds: 15 * 1_000_000_000)
        }
    }

    /// Reads the funding address once: what reached it, or nil when it could not be read.
    @discardableResult
    func readFundingAddress() async -> UInt64? {
        guard let chain, let fundingAddress, let utxos = try? await chain.utxos(address: fundingAddress) else { return nil }
        noteFundingSeen(utxos)
        return fundingSeenSats
    }

    /// What reached the funding address before the exit starts.
    func noteFundingSeen(_ utxos: [EsploraUtxo]) {
        fundingSeenSats = utxos.reduce(0) { $0 + $1.value }
        fundingSeenCount = utxos.count
    }

    // MARK: Start

    /// Keeps the address of the ended exit this start replaces listed and read while a late payment can reach it, so that
    /// Send Pending releases an unresolved savings send to it instead of retrying it. A record or journal that can't be
    /// read, or a failed write, refuses the start.
    func keepEndedExitAddress() async throws {
        guard let stored = try store.load(), !stored.isActive else { return }
        let walletId = OnchainSendAttemptService.walletId(index: walletIndex)
        let unresolvedSendAddress = try await attemptService.unresolvedAttempt(walletId: walletId)
            .flatMap { $0.status.blocksNewSend && $0.mayFundSparkExit ? $0.address : nil }
        guard let ended = Self.endedExitAddress(stored: stored, unresolvedSendAddress: unresolvedSendAddress, at: Date()) else { return }
        earlierAddresses = try earlierAddressStore.add(ended)
    }

    nonisolated static func endedExitAddress(stored: SparkExitRecord?, unresolvedSendAddress: String?, at date: Date) -> SparkExitEarlierAddress? {
        guard let stored, !stored.isActive else { return nil }
        let isSendOpen = unresolvedSendAddress != nil && stored.funding.first?.address == unresolvedSendAddress
        guard isSendOpen || stored.isAddressWatchOver != true else { return nil }
        var ended = SparkExitEarlierAddress.cancelledFunding(stored, network: Env.bitkitCoreNetwork, at: date)
        ended?.isHiddenWhileEmpty = isSendOpen ? nil : true
        return ended
    }

    /// Starts the exit for the current quote: writes its record, moves the Spark balance into transfer to savings
    /// and, with `fundFromSavings`, pays the fee funding from savings at `savingsFeeRate`.
    func start() async throws {
        guard !isExiting, let quote, let destination = pendingDestination, let feeRate = pendingFeeRate,
              let fundingIndex = pendingFundingIndex, let network = SparkManager.exitNetwork
        else {
            throw AppError(message: t("lightning__spark_exit__quote_error"), debugMessage: "No quote to start from")
        }
        let key = try Self.fundingKey(walletIndex: walletIndex, index: fundingIndex)
        try await keepEndedExitAddress()
        // A send that passed its exit check before the hold may still spend leaves. One still sending after the wait
        // refuses the start before anything is saved, so the quote stays and the user starts again once it ended.
        // The record holds Spark from its save on.
        defer { SparkManager.shared.releaseSpendsHold() }
        try await SparkManager.shared.holdSpendsForExit()
        var record = SparkExitRecord(
            network: "\(network)",
            createdAt: Date(),
            phase: .awaitingFunding(requiredSats: quote.fundingSats),
            feeRateSatPerVbyte: feeRate,
            destination: destination,
            leafIds: quote.leafIds,
            leafTotalSats: quote.leafTotalSats,
            funding: [.init(index: fundingIndex, address: key.address, pubkey: key.pubkey)],
            expectedSats: quote.incomingSats,
            skippedLeafCount: quote.prepared.skipped.count
        )
        record.fundingStrategy = SparkExitRecord.perNodeStrategy
        record.outsideSats = SparkExitMath.outsideSats(sparkBalanceSats: SparkManager.shared.balanceSats, quote: quote)
        record.leafSats = quote.leafSats
        let transfers = TransferService(lightningService: .shared)
        let store = store
        record = try await Self.writeStart(
            record,
            incomingSats: quote.incomingSats,
            createTransfer: { try await transfers.createTransfer(type: .sparkExit, amountSats: $0) },
            save: { try store.save($0) },
            markSettled: { try? await transfers.markSettled(id: $0) }
        )
        UserDefaults.standard.set(walletIndex, forKey: Self.walletIndexKey)
        // Never lowers a counter a restore's scan moved past this quote's index.
        UserDefaults.standard.set(max(UserDefaults.standard.integer(forKey: fundingIndexKey), Int(fundingIndex) + 1), forKey: fundingIndexKey)
        SettingsViewModel.shared.notifyAppStateChanged()
        pendingFundingIndex = nil
        startingCreatedAt = record.createdAt
        defer { startingCreatedAt = nil }
        self.record = record
        // In the same step the exit shows: a refresh before the reconnect below would read Spark as exiting.
        SparkManager.shared.holdKeptBalanceForExit()
        SparkManager.shared.detachForExit()
        // Reconnecting cuts an optimization short, which would leave its counter-swap unclaimed for a while.
        await SparkManager.shared.waitForOptimization()
        // The rest runs under the ticks' lock, on this exit as stored: one cancelled during the wait above is never
        // reconnected for or paid to.
        while isTicking {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        isTicking = true
        defer { isTicking = false }
        let stored = try? Self.loadRecord(store: store, lostLeafStore: lostLeafStore)
        guard var started = Self.startedExit(stored: stored, createdAt: record.createdAt) else {
            Logger.info("Spark exit was cancelled before it started; nothing paid", context: "SparkExitManager")
            throw SparkExitStartCancelled()
        }
        // An optimization since the quote swapped leaves: the exit is quoted again over the leaves Spark holds now.
        var exitQuote = quote
        if let recovering = SparkManager.shared.exitRecovering,
           let fresh = await Self.requote(
               recovering,
               confirmed: quote,
               feeRate: feeRate,
               destination: destination,
               lostLeafIds: (try? lostLeafStore.load()) ?? []
           ),
           let requoted = Self.requoted(started, fresh: fresh, sparkBalanceSats: SparkManager.shared.balanceSats)
        {
            let transfers = TransferService(lightningService: .shared)
            let store = store
            let written = await Self.writeRequote(
                requoted,
                replacing: started,
                incomingSats: fresh.incomingSats,
                createTransfer: { try await transfers.createTransfer(type: .sparkExit, amountSats: $0) },
                save: { try store.save($0) },
                markSettled: { try? await transfers.markSettled(id: $0) }
            )
            if let written {
                started = written
                self.record = written
                exitQuote = fresh
            }
        }
        await SparkManager.shared.reconnectForExit()
        Logger.info("Started Spark exit of \(exitQuote.exitSats) sats over \(exitQuote.leafIds.count) leaves", context: "SparkExitManager")

        let savingsSats = Self.savingsFundingSats(
            confirmed: quote,
            fresh: exitQuote,
            seenSats: fundingSeenSats,
            seenCount: fundingSeenCount,
            feeRate: feeRate
        )
        if fundFromSavings, savingsSats > 0 {
            let earlierAttemptId = try await attemptService.journalAttempt()?.id.uuidString
            started = try markSavingsSend(started, address: key.address, earlierAttemptId: earlierAttemptId)
            let txid: String
            do {
                txid = try await payFunding(address: key.address, sats: savingsSats, satsPerVbyte: savingsFeeRate, feeSats: savingsFeeSats)
            } catch {
                await refreshSends()
                await settleSavingsSend(after: error)
                started = self.record ?? started
                // A refused payment shows on progress at once, with the offer to pay again.
                if started.fundingPaymentTxid == nil {
                    noteSavingsRefusal(started, sats: savingsSats, after: error)
                }
                await refreshRefusedSavingsPayment()
                throw error
            }
            // Saved before the lock is released, so a cancel after the payment finds it and refuses.
            started = self.record ?? started
            started.setFundingPayment(txid)
            started.savingsSendStarted = nil
            do {
                try store.save(started)
            } catch {
                Logger.error("Failed to save the Spark exit funding payment: \(error)", context: "SparkExitManager")
            }
            self.record = started
            setFunding(SparkExitMath.fundingState(started, utxos: nil), for: started)
            savingsFundingRefusedFeeSats = nil
        }
        Task { await tick() }
    }

    /// The exit quoted again at its start, when the leaves Spark holds changed since the confirmed quote; nil when they
    /// did not, when none is left, or when the quote fails (the exit then goes on with the confirmed one).
    nonisolated static func requote(
        _ recovering: SparkExitRecovering,
        confirmed: SparkExitQuote,
        feeRate: UInt64,
        destination: String,
        lostLeafIds: Set<String>
    ) async -> SparkExitQuote? {
        do {
            let fresh = try await SparkExitQuote.prepare(recovering, feeRateSatPerVbyte: feeRate, destination: destination, lostLeafIds: lostLeafIds)
            guard !fresh.leafIds.isEmpty, Set(fresh.leafIds) != Set(confirmed.leafIds) else { return nil }
            Logger.warn("Quoting the Spark exit again: its leaves changed since the quote", context: "SparkExitManager")
            return fresh
        } catch {
            Logger.warn("Failed to quote the Spark exit again at its start: \(error)", context: "SparkExitManager")
            return nil
        }
    }

    /// The started exit over the fresh quote's leaves, amount and funding, and what `sparkBalanceSats` holds beyond them.
    nonisolated static func requoted(_ record: SparkExitRecord, fresh: SparkExitQuote, sparkBalanceSats: UInt64) -> SparkExitRecord? {
        guard case .awaitingFunding = record.phase else { return nil }
        var record = record
        record.phase = .awaitingFunding(requiredSats: fresh.fundingSats)
        record.leafIds = fresh.leafIds
        record.leafTotalSats = fresh.leafTotalSats
        record.expectedSats = fresh.incomingSats
        record.skippedLeafCount = fresh.prepared.skipped.count
        record.leafSats = fresh.leafSats
        record.outsideSats = SparkExitMath.outsideSats(sparkBalanceSats: sparkBalanceSats, quote: fresh)
        return record
    }

    /// The new exit stored with its transfer in one write, so no running exit is ever stored without the transfer
    /// counting it. A failed save settles the transfer again; one a killed start left behind is settled as an orphan
    /// on the next load.
    nonisolated static func writeStart(
        _ record: SparkExitRecord,
        incomingSats: UInt64,
        createTransfer: (UInt64) async throws -> String,
        save: (SparkExitRecord) throws -> Void,
        markSettled: (String) async -> Void
    ) async throws -> SparkExitRecord {
        var record = record
        let transferId = try await createTransfer(incomingSats)
        record.transferId = transferId
        do {
            try save(record)
        } catch {
            await markSettled(transferId)
            throw error
        }
        return record
    }

    /// The started exit moved onto the fresh quote: a transfer for its amount, saved, and the confirmed quote's transfer
    /// settled. Nil when that write fails, with a transfer made for it settled again: the start goes on with the
    /// confirmed quote, as after a failed requote, so it still reconnects, pays and ticks.
    nonisolated static func writeRequote(
        _ requoted: SparkExitRecord,
        replacing started: SparkExitRecord,
        incomingSats: UInt64,
        createTransfer: (UInt64) async throws -> String,
        save: (SparkExitRecord) throws -> Void,
        markSettled: (String) async -> Void
    ) async -> SparkExitRecord? {
        var requoted = requoted
        do {
            requoted.transferId = try await createTransfer(incomingSats)
        } catch {
            Logger.warn("Failed to create the requoted Spark exit transfer, going on with the confirmed quote: \(error)", context: "SparkExitManager")
            return nil
        }
        do {
            try save(requoted)
        } catch {
            Logger.warn("Failed to save the requoted Spark exit, going on with the confirmed quote: \(error)", context: "SparkExitManager")
            if let created = requoted.transferId {
                await markSettled(created)
            }
            return nil
        }
        if let replaced = started.transferId {
            await markSettled(replaced)
        }
        return requoted
    }

    /// Whether a tick may drive the exit now: not while its start still settles it (`startingCreatedAt`).
    nonisolated static func canDrive(_ record: SparkExitRecord, startingCreatedAt: Date?) -> Bool {
        record.needsDriving && record.createdAt != startingCreatedAt
    }

    /// Savings pays at most the funding the user confirmed: a higher fresh amount goes through the shortfall flow on
    /// Progress, which asks for the rest.
    /// Funding another wallet already sent to the address (`seenSats`) is not paid again. What is still missing is
    /// paid at least at the dust limit, as the Progress top-up asks for it: the onchain wallet refuses less.
    nonisolated static func savingsFundingSats(
        confirmed: SparkExitQuote,
        fresh: SparkExitQuote,
        seenSats: UInt64,
        seenCount: Int,
        feeRate: UInt64
    ) -> UInt64 {
        let total = SparkExitMath.prestartFunding(
            fundingSats: min(confirmed.fundingSats, fresh.fundingSats),
            payments: seenCount,
            receivedSats: seenSats,
            feeRate: feeRate
        ).toSend
        let missing = total.saturatingSub(seenSats)
        return missing > 0 ? max(missing, SparkExitMath.fundingDustSats) : 0
    }

    /// The exit a start began, still stored and active (not cancelled meanwhile); nil otherwise. The store keeps
    /// dates to the millisecond.
    nonisolated static func startedExit(stored: SparkExitRecord?, createdAt: Date) -> SparkExitRecord? {
        guard let stored, stored.isActive else { return nil }
        let millis = { (date: Date) in (date.timeIntervalSince1970 * 1000).rounded() }
        return millis(stored.createdAt) == millis(createdAt) ? stored : nil
    }

    /// Keeps the savings payment in the record, so the exit waits for it instead of asking for the funding again.
    /// Written between ticks, so a tick in flight never saves over it.
    /// The funding key index of the next exit: one no exit of this wallet used, so leftover of an earlier exit never
    /// mixes into a new one. A scan's result rides the next metadata backup.
    private func nextFundingIndex() async throws -> UInt32 {
        let recovery = fundingRecovery
        let wasKept = recovery.defaults.object(forKey: recovery.key) != nil && !recovery.defaults.bool(forKey: recovery.pendingKey)
        let index = try await Self.nextFundingIndex(recovery, now: Date())
        if !wasKept {
            SettingsViewModel.shared.notifyAppStateChanged()
        }
        return index
    }

    /// One wallet's exit funding as a restore leaves it: the counter at `key`, the stored record, the earlier exit
    /// addresses, and each funding index's address and path.
    struct FundingRecovery {
        let defaults: UserDefaults
        let key: String
        let pendingKey: String
        let record: SparkExitRecord?
        let chain: SparkExitChain?
        let earlierAddressStore: SparkExitEarlierAddressStore
        let funding: (UInt32) throws -> (address: String, path: String)
    }

    private var fundingRecovery: FundingRecovery {
        let walletIndex = walletIndex
        return FundingRecovery(
            defaults: .standard,
            key: fundingIndexKey,
            pendingKey: SparkExitFundingIndexes.recoveryPendingKey(network: "\(Env.network)", walletIndex: walletIndex),
            record: record,
            chain: chain,
            earlierAddressStore: earlierAddressStore,
            funding: { index in
                let key = try Self.fundingKey(walletIndex: walletIndex, index: index)
                return (key.address, SparkExitFundingKey.path(index: index, network: Env.bitkitCoreNetwork))
            }
        )
    }

    /// From the counter the last start left and the stored record. While a restore is pending, as after a restore from
    /// the phrase or from a backup, from a scan of the funding addresses first: a restored counter can predate the last
    /// exit's funding. A scan the chain fails throws and keeps nothing, so no quote reuses that funding address.
    static func nextFundingIndex(_ recovery: FundingRecovery, now: Date) async throws -> UInt32 {
        try await recoverFunding(recovery, now: now)
        return SparkExitMath.nextFundingIndex(counter: recovery.defaults.integer(forKey: recovery.key), record: recovery.record)
    }

    /// Finds earlier exits' funding after a restore. Scans for the next index and keeps it: from 0 with no counter kept
    /// and no record, else from the counter a restore brought back, reading each funding address below it once too.
    /// Each funding address that still holds coins and nothing watches is listed as kept change, so it is watched for
    /// good. Throws when a read or that listing fails, keeping no counter and the restore pending, so it runs again on
    /// the next start.
    ///
    /// Returns the index the scan found, nil when no restore was pending.
    @discardableResult
    static func recoverFunding(_ recovery: FundingRecovery, now: Date) async throws -> UInt32? {
        let defaults = recovery.defaults
        let kept = defaults.object(forKey: recovery.key) as? Int
        let isPending = kept == nil ? recovery.record == nil : defaults.bool(forKey: recovery.pendingKey)
        guard isPending, let chain = recovery.chain else { return nil }
        var derived: [UInt32: (address: String, path: String)] = [:]
        func funding(_ index: UInt32) throws -> (address: String, path: String) {
            if let known = derived[index] {
                return known
            }
            let found = try recovery.funding(index)
            derived[index] = found
            return found
        }
        var used: [UInt32] = []
        let restored = kept.map { UInt32(clamping: max(0, $0)) }
        // A restored index can predate the last exit's funding, when its backup didn't land, so the scan goes on from it.
        let scanned = try await SparkExitMath.scanNextFundingIndex(from: restored ?? 0) { index in
            let isUsed = try await chain.isAddressUsed(address: funding(index).address)
            if isUsed {
                used.append(index)
            }
            return isUsed
        }
        let candidates = restored.map { Array(0 ..< $0) + used } ?? used
        // A forgotten exit's funding address is no longer watched once the scan moves the counter past it, so one that
        // holds coins is listed again, as kept change.
        let listed = ((try? recovery.earlierAddressStore.load()) ?? []).filter { $0.kind != .cancelledFunding }
        let watched = Set(listed.map(\.address) + (recovery.record?.funding.map(\.address) ?? []))
        for index in candidates {
            let (address, path) = try funding(index)
            guard !watched.contains(address) else { continue }
            let sats = try await chain.utxos(address: address).reduce(0) { $0 + $1.value }
            guard sats > 0 else { continue }
            try recovery.earlierAddressStore.add(SparkExitEarlierAddress(address: address, path: path, kind: .keptChange, sats: sats, date: now))
        }
        defaults.set(max(defaults.integer(forKey: recovery.key), Int(scanned)), forKey: recovery.key)
        defaults.removeObject(forKey: recovery.pendingKey)
        return scanned
    }

    private var fundingIndexKey: String {
        SparkExitFundingIndexes.defaultsKey(network: "\(Env.network)", walletIndex: walletIndex)
    }

    /// The fast rate of Bitkit's own fee source, the ceiling of a leftover sweep with the exit's own rate.
    nonisolated static func trustedFeeRate() async -> UInt64? {
        await (try? CoreService.shared.blocktank.fees())?.map { UInt64($0.fast) }
    }

    private func newSavingsAddress() async throws -> String {
        await OnchainWalletStarter.shared.ensureOpen()
        return try await OnchainWallets.sending.newAddress(account: nil).address
    }

    /// Pays the fee funding from savings. It shows as an ordinary payment, not as a transfer to spending.
    @discardableResult
    func payFunding(address: String, sats: UInt64, satsPerVbyte: UInt32, feeSats: UInt64) async throws -> String {
        await OnchainWalletStarter.shared.ensureOpen()
        let wallet = OnchainWallets.sending
        let attempts = attemptService
        let result = try await Self.sendFunding(
            using: wallet, attempts: attempts, address: address, sats: sats, satsPerVbyte: satsPerVbyte, feeSats: feeSats
        )
        // An unknown outcome may still have gone out: it is kept as paid (pending), so the exit, and its address, stay
        // until the payment lands or the own-payment expiry forgets it.
        guard let txid = Self.fundingTxid(result) else {
            throw AppError(message: t("wallet__send_error_tx_failed"), debugMessage: "Spark exit funding outcome: \(result)")
        }
        if case .accepted = result {
            _ = try? await attempts.resumeAcceptedOrdinarySend(
                walletId: OnchainSendAttemptService.walletId(index: wallet.currentWalletIndex),
                observedTxid: txid
            )
            Logger.info("Funded the Spark exit with \(sats) sats", context: "SparkExitManager")
        } else {
            Logger.warn("The Spark exit funding has an unknown outcome; kept as pending", context: "SparkExitManager")
        }
        // Progress says at once whether the payment may still land.
        await refreshSends()
        return txid
    }

    /// Sends the fee funding from savings for the mining fee `feeSats` the user confirmed, which it never exceeds: a higher
    /// one is refused before broadcast (`SparkFundingChanged`) and asks again.
    nonisolated static func sendFunding(
        using sender: any OnchainSendWallet,
        attempts: OnchainSendAttemptService,
        address: String,
        sats: UInt64,
        satsPerVbyte: UInt32,
        feeSats: UInt64
    ) async throws -> OnchainSendOutcome {
        try await attempts.send(
            using: sender,
            address: address,
            amountSats: sats,
            satsPerVbyte: satsPerVbyte,
            utxosToSpend: nil,
            isMaxAmount: false,
            followupContext: OnchainSendFollowupContext(
                feeSats: feeSats,
                feeRate: satsPerVbyte,
                tags: [],
                contact: nil,
                createdAt: UInt64(Date().timeIntervalSince1970)
            ),
            approvedMiningFeeSats: feeSats
        )
    }

    /// The funding payment's txid to keep as paid: accepted, or unknown (it may still have gone out). A refused one is none.
    nonisolated static func fundingTxid(_ result: OnchainSendOutcome) -> String? {
        switch result {
        case let .accepted(txid), let .unknown(txid): txid
        case .rejected: nil
        }
    }

    // MARK: Keys

    private nonisolated static func fundingKey(walletIndex: Int, index: UInt32) throws -> SparkExitFundingKey.Derived {
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)) else {
            throw CustomServiceError.mnemonicNotFound
        }
        let passphrase = try Keychain.loadString(key: .bip39Passphrase(index: walletIndex))
        return try SparkExitFundingKey.derive(index: index, mnemonic: mnemonic, passphrase: passphrase, network: Env.bitkitCoreNetwork)
    }

    private nonisolated static func signer(walletIndex: Int, index: UInt32) throws -> CpfpSigner {
        try singleKeyCpfpSigner(secretKeyBytes: fundingKey(walletIndex: walletIndex, index: index).secretKey)
    }

    // MARK: Background

    /// One background run from a cold launch or a suspended app, with no UI: the keyless pass, then the Spark SDK
    /// only (never the node) for the check, the signing and the broadcast, then the reminders and the next runs.
    /// Waits for a foreground tick in flight instead of skipping, so the run never reports work it did not do.
    @discardableResult
    func runInBackground(deadline: Date) async -> SparkExitBackgroundRun.Outcome {
        defer {
            if needsDriving {
                Self.scheduleBackgroundRuns()
            }
        }
        if record == nil {
            load(walletIndex: UserDefaults.standard.integer(forKey: Self.walletIndexKey))
            // Before the first unlock after a restart the record cannot be read yet: this run ends, and the next one
            // comes once it can.
            if record == nil, FileManager.default.fileExists(atPath: store.url.path) {
                Logger.info("Spark exit background run waits for the first unlock", context: "SparkExitManager")
                Self.scheduleBackgroundRuns()
                return .init(record: nil)
            }
        }
        while isTicking, !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard !isTicking, startingCreatedAt == nil, let chain else { return .init(record: record) }
        let previous = record
        let wasActive = record?.isActive == true
        isTicking = true
        defer { isTicking = false }
        let store = store
        let lostLeafStore = lostLeafStore
        let saveRecord = saveRecord
        let walletIndex = walletIndex
        let run = SparkExitBackgroundRun(
            load: { try Self.loadRecord(store: store, lostLeafStore: lostLeafStore) },
            makeDriver: { chain, recovering in
                SparkExitDriver(
                    chain: chain,
                    recovering: recovering,
                    makeSigner: { try Self.signer(walletIndex: walletIndex, index: $0) },
                    save: saveRecord,
                    trustedFeeRate: Self.trustedFeeRate
                )
            },
            chain: chain,
            connected: SparkManager.shared.exitRecovering,
            connect: { timeout in await SparkManager.shared.connectForExit(walletIndex: walletIndex, timeout: timeout) },
            deadline: deadline
        )
        tipHeight = await (try? chain.tipHeight()) ?? tipHeight
        let outcome = await run.run()
        let seconds = SparkExitBackgroundRun.Step.allCases.compactMap { step in
            outcome.seconds[step].map { "\(step.rawValue)=\(String(format: "%.2f", $0))s" }
        }
        Logger.info(
            "Spark exit background run: connected=\(outcome.isConnected) phase=\(String(describing: outcome.record?.phase)) "
                + "\(seconds.joined(separator: " ")) footprint=\(Self.footprintMegabytes())MB",
            context: "SparkExitManager"
        )
        if let updated = outcome.record.map(watchingAddress) {
            record = updated
            // As after a tick: a run that forgot the exit's own payment (it confirmed short) or changed the phase reads
            // the address, so Progress asks only for the rest.
            if updated.phase != previous?.phase || updated.fundingPaymentTxid != previous?.fundingPaymentTxid ||
                updated.isSavingsSendUnsaved != previous?.isSavingsSendUnsaved
            {
                await refreshFundingSeen(chain: chain, record: updated)
            }
            if let previous, Self.isFundingAskWithdrawn(updated, previous: previous) {
                Self.dismissDeliveredFundingNotifications(record: updated)
            }
            await afterTick(updated, wasActive: wasActive)
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastBackgroundRunKey)
        return outcome
    }

    private nonisolated static let lastBackgroundRunKey = "sparkExitLastBackgroundRun"

    /// The process's physical footprint, as `footprint` and Xcode's memory gauge report it.
    nonisolated static func footprintMegabytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }

    /// Registers the background runs that drive an exit while Bitkit is closed. Must run before launch finishes.
    nonisolated static func registerBackgroundTask() {
        // The OS ends a refresh after about 30 seconds and a processing task after a few minutes.
        register(backgroundTaskId, seconds: 25)
        register(processingTaskId, seconds: 4 * 60)
    }

    private nonisolated static func register(_ identifier: String, seconds: TimeInterval) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            let completion = SparkExitTaskCompletion(task)
            let work = Task { @MainActor in
                await SparkExitManager.shared.runInBackground(deadline: Date(timeIntervalSinceNow: seconds))
                completion.complete(success: !Task.isCancelled)
            }
            // The driver stops before its next SDK call or broadcast and has saved every broadcast, so the record on
            // disk is whole whenever the OS suspends the app.
            task.expirationHandler = {
                work.cancel()
                completion.complete(success: false)
            }
        }
    }

    nonisolated static func scheduleBackgroundRuns() {
        // The refresh moves out on every run; the processing task is left alone while pending, or runs ticking more
        // often than its floor would keep it from ever coming due.
        BGTaskScheduler.shared.getPendingTaskRequests { pending in
            let refresh = BGAppRefreshTaskRequest(identifier: backgroundTaskId)
            refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
            var requests: [BGTaskRequest] = [refresh]
            if !pending.contains(where: { $0.identifier == processingTaskId }) {
                let processing = BGProcessingTaskRequest(identifier: processingTaskId)
                processing.requiresNetworkConnectivity = true
                processing.requiresExternalPower = false
                processing.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
                requests.append(processing)
            }
            for request in requests {
                do {
                    try BGTaskScheduler.shared.submit(request)
                } catch {
                    Logger.warn("Failed to schedule Spark exit run \(request.identifier): \(error)", context: "SparkExitManager")
                }
            }
        }
    }

    // MARK: Reminders

    /// Schedules a reminder ahead of each step, so it fires even when no background run gets to that step: at each
    /// timelock's maturity plus a grace well inside the ~50 blocks after which the operators may publish their own
    /// version, after a grace for steps ready to publish now, and at once when the exit needs more fee funding or a
    /// step keeps being rejected. Each run (foreground or background) recomputes them, which drops the reminders of
    /// steps it published or that confirmed, and of an exit that ended.
    private func scheduleReminders(_ record: SparkExitRecord) async {
        let center = UNUserNotificationCenter.current()
        let now = Date()
        let remembered = Self.rememberedReminders()
        let planned = SparkExitMath.reminders(record, tip: tipHeight, now: now, network: Env.network)
        var kept: [String: TimeInterval] = [:]
        var requests: [UNNotificationRequest] = []
        for reminder in planned {
            let id = Self.notificationId(reminder, record: record)
            let date = Self.reminderDate(reminder, rememberedAt: remembered[id].map(Date.init(timeIntervalSince1970:)), now: now)
            kept[id] = date.remembered?.timeIntervalSince1970
            guard let fireAt = date.fireAt else { continue }
            let content = UNMutableNotificationContent()
            content.userInfo = ["bitkit_action": Self.notificationAction]
            content.title = t("lightning__spark_exit__notification_title")
            content.body = if reminder.isLostLeaves {
                t("lightning__spark_exit__notification_lost", variables: ["amount": "₿ \(CurrencyFormatter.formatSats(record.lostSats))"])
            } else if reminder.isFailed {
                t("lightning__spark_exit__notification_failed")
            } else if reminder.isNotMoving {
                t("lightning__spark_exit__notification_not_moving")
            } else {
                t(reminder.isFunding ? "lightning__spark_exit__notification_funding" : "lightning__spark_exit__notification_body")
            }
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: fireAt.timeIntervalSince(now), repeats: false)
            requests.append(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(Self.notificationPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: pending)
        for request in requests {
            try? await center.add(request)
        }
        UserDefaults.standard.set(Self.keepingFired(kept, remembered: remembered, now: now), forKey: Self.remindersKey)
    }

    /// When `reminder` posts, nil once it fired, and the date remembered for it. A reminder that fired is not posted
    /// again. One still ahead keeps its earliest date, so runs that do not publish its step never push it out.
    /// A date guessed without the tip keeps the remembered one and is never remembered itself, so a later run with the
    /// tip still plans the reminder at maturity.
    nonisolated static func reminderDate(_ reminder: SparkExitReminder, rememberedAt: Date?, now: Date) -> (fireAt: Date?, remembered: Date?) {
        if let rememberedAt, rememberedAt <= now {
            return (nil, rememberedAt)
        }
        if reminder.isEstimated {
            return (max(now.addingTimeInterval(1), rememberedAt ?? reminder.fireAt), rememberedAt)
        }
        let fireAt = max(now.addingTimeInterval(1), min(reminder.fireAt, rememberedAt ?? reminder.fireAt))
        return (fireAt, fireAt)
    }

    /// How long a fired reminder stays remembered after it left the plan, so a plan that drops an id for one run (a
    /// tip that could not be read, a phase that flickered) never posts it again.
    nonisolated static let firedReminderMemory: TimeInterval = 30 * 24 * 60 * 60

    /// `kept` plus every reminder that already fired within `firedReminderMemory`, whether or not it is planned now.
    nonisolated static func keepingFired(_ kept: [String: TimeInterval], remembered: [String: TimeInterval], now: Date) -> [String: TimeInterval] {
        var result = kept
        for (id, firedAt) in remembered where result[id] == nil {
            let age = now.timeIntervalSince1970 - firedAt
            if age >= 0, age < firedReminderMemory {
                result[id] = firedAt
            }
        }
        return result
    }

    /// A reminder's notification id, scoped to its exit (its creation time), so a later exit's `failed`, `lost-1` or
    /// `1-rebuild` is never taken for one an earlier exit already fired.
    nonisolated static func notificationId(_ reminder: SparkExitReminder, record: SparkExitRecord) -> String {
        "\(notificationPrefix)-\(Int64(record.createdAt.timeIntervalSince1970 * 1000))-\(reminder.id)"
    }

    private nonisolated static func rememberedReminders() -> [String: TimeInterval] {
        UserDefaults.standard.dictionary(forKey: remindersKey) as? [String: TimeInterval] ?? [:]
    }

    /// A fee ask the tick from `previous` withdrew: an unverified rebuild's, as the valid generation needs nothing more,
    /// or one of a Redo rebuild, asked before or during it, that runs with no new funding, on the Redo's tick or a later
    /// one, as the held funding pays for it.
    nonisolated static func isFundingAskWithdrawn(_ record: SparkExitRecord, previous: SparkExitRecord) -> Bool {
        guard case .needsFunding = previous.phase, record.phase == .running else { return false }
        let isRedoAsk = (previous.isRedoAsk == true || record.isRedoAsk == true || previous.isRedoRebuild == true)
            && record.funding == previous.funding
        return previous.isUnverifiedAsk == true || isRedoAsk
    }

    /// Takes back the exit's delivered fee asks, which no longer hold, and forgets they fired, so a later ask for the
    /// same amount posts again.
    private nonisolated static func dismissDeliveredFundingNotifications(record: SparkExitRecord) {
        UserDefaults.standard.set(forgettingFundingReminders(rememberedReminders(), record: record), forKey: remindersKey)
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let ids = delivered.map(\.request.identifier).filter { isFundingNotificationId($0, record: record) }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// `remembered` without the exit's fee asks.
    nonisolated static func forgettingFundingReminders(_ remembered: [String: TimeInterval], record: SparkExitRecord) -> [String: TimeInterval] {
        remembered.filter { !isFundingNotificationId($0.key, record: record) }
    }

    private nonisolated static func isFundingNotificationId(_ id: String, record: SparkExitRecord) -> Bool {
        id.hasPrefix(notificationId(SparkExitReminder(id: "", fireAt: Date()), record: record)) && id.contains("funding-")
    }

    private nonisolated static func clearReminders() {
        UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
            UNUserNotificationCenter.current()
                .removePendingNotificationRequests(withIdentifiers: requests.map(\.identifier).filter { $0.hasPrefix(notificationPrefix) })
        }
        UserDefaults.standard.removeObject(forKey: remindersKey)
    }
}

/// Completes a background task once, whichever comes first: the run finishing or the OS expiring it.
private final class SparkExitTaskCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var task: BGTask?

    init(_ task: BGTask) {
        self.task = task
    }

    func complete(success: Bool) {
        let task = lock.withLock {
            defer { self.task = nil }
            return self.task
        }
        task?.setTaskCompleted(success: success)
    }
}

/// A start whose exit was cancelled while it waited: nothing was paid and Spark was not taken off Lightning.
struct SparkExitStartCancelled: Error {}

/// Lets the exit's writes through until a wipe closes it.
final class SparkExitWriteGate: @unchecked Sendable {
    struct Closed: Error {}

    private let lock = NSLock()
    private var closed = false

    var isOpen: Bool {
        lock.withLock { !closed }
    }

    func close() {
        lock.withLock { closed = true }
    }
}

/// What the wallet's totals read from the exit: its transfer, what is still in transfer to savings and what stays on
/// Spark. A funding payment seen at the address or a record write changes them without any Spark state change, so
/// the watch asks the wallet to recompute when they changed, and only then.
struct SparkExitBalanceInputs: Equatable {
    let transferId: String?
    let inTransferSats: UInt64?
    let outsideExitSats: UInt64?

    init(record: SparkExitRecord?, fundingSeenSats: UInt64, sparkBalanceSats: UInt64) {
        transferId = record?.transferId
        inTransferSats = record.map { SparkExitMath.inTransferSats($0, fundingSeenSats: fundingSeenSats) }
        outsideExitSats = record.flatMap { SparkExitMath.outsideExitSats(sparkBalanceSats: sparkBalanceSats, record: $0) }
    }
}

@MainActor
final class SparkExitBalanceWatch {
    private var last: SparkExitBalanceInputs?
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    func update(record: SparkExitRecord?, fundingSeenSats: UInt64, sparkBalanceSats: UInt64) {
        let inputs = SparkExitBalanceInputs(record: record, fundingSeenSats: fundingSeenSats, sparkBalanceSats: sparkBalanceSats)
        guard inputs != last else { return }
        last = inputs
        onChange()
    }
}
