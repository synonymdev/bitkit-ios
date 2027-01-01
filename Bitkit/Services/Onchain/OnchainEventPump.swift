import BitkitCore
import Foundation
import os

// This file must stay out of the notification extension target, like the wallet service that owns the pump: events
// are read by one process and in one place.

/// What the app tells the user about an on-chain event. The pump decides it, the wiring shows it.
enum OnchainEventNotice: Equatable, Sendable {
    /// An incoming payment that the user was not told about yet.
    case received(txid: String, sats: UInt64)
    /// An incoming payment was replaced by its sender.
    case receivedReplaced(txid: String)
    /// A payment of this wallet was replaced by a transaction this wallet did not make.
    case sentReplaced(txid: String)
    /// A confirmed transaction lost its block.
    case unconfirmed(txid: String)
    /// A transaction left the mempool and nothing replaced it.
    case removed(txid: String)
}

/// The rule for announcing an incoming payment. It has no state: everything it looks at is in `Receive`.
enum OnchainEventRules {
    /// How far a block's time may be from the device clock for a payment told as confirmed to count as new, as in
    /// the released apps. A sync that reaches addresses it did not ask about before, or an address type that is
    /// shown again, tells old payments without `history`, and those stay silent.
    static let maxConfirmedAge: TimeInterval = 60 * 60

    struct Receive: Equatable {
        /// Received minus sent, as the event has it.
        var amountSats: Int64
        var own: Bool
        var history: Bool
        /// The block's time, for a `Confirmed` event.
        var blockTime: UInt64?
        /// The activity as it is after the events were applied. None when core made none.
        var activity: ActivityFacts?
        /// The payment replaces one of the same value to the same address that was announced, or is never news.
        var replacesAnnounced = false
        /// It pays an address the app has saved or showed last. The app leaves an address once it was paid, so of the
        /// payments a scan finds only one that is news to the user does.
        var paysShownAddress = false
        /// It was in a block before a restored wallet first knew all of its payments. Also when it pays the shown address:
        /// that address can have been paid before the restore.
        var isBeforeRestoreEnded = false
        /// It is in no block, and a restored wallet still owes the look of its restore, see
        /// `OnchainWalletFloors.owesRestoreLook`: it can be from before the restore, and nothing tells.
        var isInRestoreLook = false
        /// What the receive screen told the user of this payment before its first event, in sats.
        var alreadyTold: UInt64 = 0

        /// What the user was not told yet.
        var untoldSats: UInt64 {
            let sats = UInt64(max(0, amountSats))
            return sats - min(sats, alreadyTold)
        }

        /// It counts as one the user knows from before, unless it pays the address they were shown.
        var isHistory: Bool {
            (history || isInRestoreLook) && !paysShownAddress
        }
    }

    struct ActivityFacts: Equatable {
        var isTransfer = false
        var hasChannel = false
        var doesExist = true
    }

    /// Whether the user is told "payment received" now. `seenAt` of the activity is the one record that a payment was
    /// announced, so the answer for an announced payment is no, whoever announced it. Every input is the same when an
    /// event is read a second time.
    static func announces(_ receive: Receive, now: Date) -> Bool {
        guard receive.untoldSats > 0, !receive.own, !receive.isBeforeRestoreEnded, !receive.isHistory,
              let activity = receive.activity, activity.doesExist,
              !activity.isTransfer, !activity.hasChannel, !receive.replacesAnnounced else { return false }
        if let blockTime = receive.blockTime {
            return abs(now.timeIntervalSince1970 - TimeInterval(blockTime)) <= maxConfirmedAge
        }
        return true
    }
}

/// What the rest of the app does when the wallet's list of transactions changes, see `OnchainWalletWiring`.
///
/// Plain functions that cannot suspend or throw: they are called inside the pump's turn, and `wipe` and the step that
/// hides unlisted activities hold the wallet service's store turn while they wait for that turn. A receiver that
/// waited for the wallet would never end. One that needs the wallet, the main actor or the network starts a task of
/// its own and returns, and it must not block with a synchronous wait either (a lock held elsewhere,
/// `DispatchQueue.sync`).
struct OnchainEventEffects: Sendable {
    /// A transaction is listed, unconfirmed or in a block. Called at least once per event, so it must hold when
    /// repeated: the send attempt that made the transaction and the address reservations follow it.
    /// `isHistory` is for work that must not run once per transaction of a first scan.
    var listed: @Sendable (_ txid: String, _ isConfirmed: Bool, _ isHistory: Bool, _ outputAddresses: [String]) -> Void = { _, _, _, _ in }
    /// A transaction left the list or lost its block. Called at least once per event.
    var unlisted: @Sendable (_ txid: String) -> Void = { _ in }
    /// Called at most once per notice.
    var notice: @Sendable (OnchainEventNotice) -> Void = { _ in }
}

/// An event that could not be applied, kept on disk so that it is counted across restarts and not dropped unseen.
struct OnchainEventFailures: Codable, Equatable {
    struct Failing: Codable, Equatable {
        var id: UInt64
        var txid: String
        var attempts: Int
    }

    struct Skipped: Codable, Equatable {
        let id: UInt64
        let txid: String
        let kind: String
        let at: UInt64
        let error: String
    }

    /// The oldest pending event, while it fails on its own.
    var failing: Failing?
    /// The last events that were given up, newest last.
    var skipped: [Skipped] = []

    static let maxSkippedKept = 50
}

struct OnchainEventDrainResult: Equatable, Sendable {
    /// Events applied and acknowledged.
    var applied = 0
    /// The transactions of events that were given up after `maxAttempts`.
    var skippedTxids: [String] = []
    /// The wallet was closed meanwhile, or had more events than one drain reads.
    var leftSome = false
}

/// The app's own part of the activity work, as calls a test can stand in for.
struct OnchainEventPumpEnvironment: Sendable {
    /// The wallet id the activities of the app's own wallet have.
    var walletId: @Sendable () -> String
    /// bitkit-core's `applyOnchainWalletEvents`: one database transaction.
    var apply: @Sendable (_ walletId: String, _ events: [OnchainWalletEvent]) async throws -> Void
    /// The proof that the database takes a write: the stored transaction-details row of the event's transaction
    /// written again unchanged. When it is not stored, a row for the event that is deleted again.
    var writeDetails: @Sendable (_ walletId: String, _ event: OnchainWalletEvent) async throws -> Void
    var activity: @Sendable (_ walletId: String, _ txid: String) async throws -> OnchainActivity?
    /// Stores that the payments were announced, or will never be. A notice is given only after this succeeded.
    var markSeen: @Sendable (_ activities: [OnchainActivity]) async throws -> Void
    /// Sets the contact of an incoming payment that has none, when the address belongs to one.
    var attributeContact: @Sendable (_ walletId: String, _ txid: String, _ address: String, _ outputAddresses: [String]) async -> Void
    /// The transactions that sweep closed channels, lowercased, each with a channel it pays, as far as the app knows them.
    /// From memory and never from the node, which can hold its answer back for long: the pump's turn waits for this.
    var sweepChannels: @Sendable () async -> [String: String]
    /// The funding outputs of the channels, with their channel ids. An open one counts too: the wallet can find a close
    /// before the node has told it.
    var closedChannelFundings: @Sendable () async -> [OnchainOutpoint: String]
    /// The transactions that are withdrawals from Spending, as far as the app knows them now.
    var sparkWithdrawalTxids: @Sendable () async -> Set<String>
    /// The transactions this app sent as deposits to Spending. Spark keeps its own record of them by the state of
    /// their activity.
    var sparkDepositTxids: @Sendable () async -> Set<String>
    var markTransfer: @Sendable (_ txid: String, _ channelId: String?) async -> Void
    /// The on-chain activities of the wallet that are unconfirmed and exist.
    var unconfirmedActivities: @Sendable (_ walletId: String) async throws -> [OnchainActivity]
    /// Sets `doesExist` to false and leaves the rest of the activity as it is.
    var markRemoved: @Sendable (_ activity: OnchainActivity) async throws -> Void
    /// The addresses the user may have given to a payer.
    var shownAddresses: @Sendable () -> Set<String>
    /// See `OnchainShownAddresses.takeTold`.
    var takeTold: @Sendable (_ paid: [String: OnchainPaidActivity]) -> UInt64
    /// See `OnchainShownAddresses.tell`.
    var tell: @Sendable (_ address: String, _ sats: UInt64, _ listed: [OnchainPaidActivity]) -> UInt64
    /// The received payments on record that pay an address, with what each pays to it.
    var paidTo: @Sendable (_ walletId: String, _ address: String) async throws -> [OnchainPaidActivity]
    var loadFailures: @Sendable (_ walletIndex: Int) -> OnchainEventFailures
    /// False when the record could not be written.
    var saveFailures: @Sendable (_ walletIndex: Int, OnchainEventFailures) -> Bool
    var now: @Sendable () -> Date = { Date() }
    /// A time that only goes forward, also while the device sleeps, for "a day of the same launch". Not the wall
    /// clock, which the user can set, and not the system's uptime, which stands still during sleep.
    var elapsedTime: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// Asks the node for what `sweepChannels` answers from. Nobody waits for it.
    var refreshSweeps: @Sendable () -> Void = {}

    static func channelFundings(
        closed: [OnchainOutpoint: String], known: [(channelId: String, txid: String, vout: UInt32)]
    ) -> [OnchainOutpoint: String] {
        closed.merging(known.map { (OnchainOutpoint(txid: $0.txid, vout: $0.vout), $0.channelId) }) { closed, _ in closed }
    }

    static let live = OnchainEventPumpEnvironment(
        walletId: { WalletScope.default },
        apply: { try await CoreService.shared.activity.applyOnchainWalletEvents($1, walletId: $0) },
        writeDetails: { try await CoreService.shared.activity.writeTransactionDetailsAgain(of: $1, walletId: $0) },
        activity: { try await CoreService.shared.activity.getOnchainActivityByTxId(txid: $1, walletId: $0) },
        markSeen: { try await CoreService.shared.activity.markAnnounced($0) },
        attributeContact: { walletId, txid, address, outputAddresses in
            await OnchainContactAttribution.shared.run {
                await CoreService.shared.activity.attributeOnchainReceiptContact(
                    txid: txid, address: address, outputAddresses: outputAddresses, walletId: walletId
                )
            }
        },
        sweepChannels: {
            let transfers = (try? TransferStorage.shared.getAll()) ?? []
            let pending = await MainActor.run { LightningService.shared.balances?.pendingBalancesFromChannelClosures }
            return BalanceManager.sweepChannels(transfers: transfers, pendingSweeps: pending ?? [])
        },
        closedChannelFundings: {
            let known = await MainActor.run { LightningService.shared.knownFundingOutputs }
            return await OnchainEventPumpEnvironment.channelFundings(closed: CoreService.shared.activity.closedChannelFundings(), known: known)
        },
        sparkWithdrawalTxids: { await MainActor.run { SparkManager.shared.withdrawalTxids } },
        sparkDepositTxids: { Set(SparkSentDeposits().load().flatMap { $0.value.versions(followed: $0.key) }) },
        markTransfer: { txid, channelId in
            if let channelId {
                await CoreService.shared.activity.markOnchainActivityAsTransfer(txId: txid, channelId: channelId)
            } else {
                await CoreService.shared.activity.markOnchainActivityAsTransfer(txId: txid)
            }
        },
        unconfirmedActivities: { try await CoreService.shared.activity.unconfirmedOnchainActivities(walletId: $0) },
        markRemoved: { try await CoreService.shared.activity.markOnchainActivityRemoved($0) },
        shownAddresses: { OnchainShownAddresses.shared.shown().addresses },
        takeTold: { OnchainShownAddresses.shared.takeTold($0) },
        tell: { OnchainShownAddresses.shared.tell(address: $0, sats: $1, listed: $2) },
        paidTo: { try await CoreService.shared.activity.onchainPayments(to: $1, walletId: $0) },
        loadFailures: { OnchainEventFailureFile.load(OnchainWalletStorage.eventFailuresUrl(walletIndex: $0)) },
        saveFailures: { OnchainEventFailureFile.save($1, to: OnchainWalletStorage.eventFailuresUrl(walletIndex: $0)) },
        refreshSweeps: {
            // Its queue is held for long while the node starts: one question is enough
            guard isAskingNode.withLock({ isAsking in
                defer { isAsking = true }
                return !isAsking
            }) else { return }
            Task {
                defer { isAskingNode.withLock { $0 = false } }
                let transfers = (try? TransferStorage.shared.getAll()) ?? []
                guard transfers.contains(where: { $0.type == .forceClose && !$0.isSettled }) else { return }
                await LightningService.shared.refreshCache()
            }
        }
    )

    private static let isAskingNode = OSAllocatedUnfairLock(initialState: false)
}

/// Turns the events of the bitkit-core wallet into activities and notices. The only code that reads, applies and
/// acknowledges them, one batch at a time and in the order they were read.
///
/// bitkit-core decides what an event means for an activity: id, amount, fee, state, the link from a replacement to
/// what it replaced, and the tags and contact that go with it. The pump adds what core cannot know: the contact an
/// address was handed to, the mark of a transfer, and whether the user is told.
///
/// Dying anywhere repeats the events that were not acknowledged. Applying them again changes nothing, a payment that
/// was announced has `seenAt` and is not announced again, and the other notices are given after the acknowledgement.
actor OnchainEventPump {
    private static let context = "OnchainEventPump"

    /// The most events bitkit-core returns in one read.
    static let batchSize: UInt32 = 1000
    /// Reads per drain. A drain that still finds events after this many leaves them to the next one.
    static let maxBatches = 100
    /// How often an event may fail on its own, in drains in which the database took another write, before it is
    /// given up. One failure is counted per app launch, and per day of a launch.
    static let maxAttempts = 3
    /// After this long an event that was counted since the app started may be counted again.
    static let countAgainAfter: TimeInterval = 24 * 60 * 60

    private let environment: OnchainEventPumpEnvironment
    private var effects = OnchainEventEffects()
    private let turn = OnchainTurnGate()
    /// The failures counted since the app started and when, next to the file that keeps the count.
    private var counted: [CountedFailure: ContinuousClock.Instant] = [:]

    /// The payments of the read that is applied that the user is told about after it.
    private var waitingReceived: [WaitingReceived] = []

    private struct WaitingReceived {
        var txid: String
        var sats: UInt64
        /// The time of its block, or when it was first seen.
        var time: UInt64
        var paysShownAddress: Bool
    }

    private struct CountedFailure: Hashable {
        var walletIndex: Int
        var id: UInt64
        var txid: String
    }

    init(environment: OnchainEventPumpEnvironment = .live) {
        self.environment = environment
    }

    /// A sync or a scan begins, which can bring a sweep the app does not know yet. The answer is there when its events are
    /// applied, or `TransferService` marks the activity later.
    nonisolated func refreshSweeps() {
        environment.refreshSweeps()
    }

    func setEffects(_ effects: OnchainEventEffects) {
        self.effects = effects
    }

    /// Runs `work` between two batches of events. It must not call the pump.
    func whileNoEventIsApplied(_ work: @Sendable () async throws -> Void) async rethrows {
        try await turn.withTurn(work)
    }

    /// For a wallet whose store was deleted: a new store counts its events from the start again. Waits for a batch
    /// that is being applied, which could otherwise write the record back, for no longer than `limit`: then this throws
    /// `OnchainTurnGate.TimedOut` and forgets nothing.
    func forgetFailures(walletIndex: Int, within limit: Duration? = nil) async throws {
        try await turn.withTurn(within: limit) {
            _ = environment.saveFailures(walletIndex, OnchainEventFailures())
            counted = counted.filter { $0.key.walletIndex != walletIndex }
        }
    }

    /// For the receive screen, which sees `sats` at `address` before the wallet lists the payment: returns the part the
    /// user does not know of, 0 for none, and has stored that they are told about it. The caller shows it then, also
    /// when it is cancelled meanwhile.
    ///
    /// It is decided and stored in the pump's turn, so a payment is told here or announced there and never both. When
    /// the activities cannot be read nothing is told: the pump announces the payment once the wallet lists it.
    func tellShown(address: String, sats: UInt64) async -> UInt64 {
        guard sats > 0 else { return 0 }
        return await turn.withTurn {
            do {
                return try await environment.tell(address, sats, environment.paidTo(environment.walletId(), address))
            } catch {
                Logger.error("Failed to read what was paid to the shown address: \(OnchainWalletService.redacted(error))", context: Self.context)
                return 0
            }
        }
    }

    /// Applies every pending event of `wallet` and acknowledges it. Needs no network.
    ///
    /// The turn is taken per read, so whoever waits for it waits for one batch. `isOpen` is asked before each read
    /// and ends the drain when the wallet was stopped or replaced meanwhile.
    ///
    /// `historyHeight`, `owesRestoreLook`: see `OnchainWalletFloors`.
    ///
    /// Throws when the wallet cannot be read or acknowledged, and when an event cannot be applied yet. What was
    /// acknowledged before stays done, and the next drain goes on from there.
    @discardableResult
    func drain(
        _ wallet: any OnchainWalletHandle, walletIndex: Int, historyHeight: UInt32? = nil, owesRestoreLook: Bool = false,
        isOpen: @Sendable () async -> Bool = { true }
    ) async throws -> OnchainEventDrainResult {
        var result = OnchainEventDrainResult()
        // Kept for the whole drain: `listed` lets the app leave an address at its first payment, and a second one can
        // come in a later read
        var shown: Set<String> = []
        for _ in 0 ..< Self.maxBatches {
            let more = try await turn.withTurn {
                guard await isOpen() else {
                    result.leftSome = true
                    return false
                }
                let events = try await wallet.listPendingEvents(limit: Self.batchSize)
                guard let last = events.last else { return false }
                shown.formUnion(environment.shownAddresses())
                do {
                    try await environment.apply(environment.walletId(), events)
                } catch {
                    Logger.warn(
                        "Failed to apply \(events.count) events, applying them one by one: \(OnchainWalletService.redacted(error))",
                        context: Self.context
                    )
                    try await applyOneByOne(
                        events, wallet, walletIndex: walletIndex, shown: shown, historyHeight: historyHeight,
                        owesRestoreLook: owesRestoreLook, result: &result
                    )
                    return true
                }
                await afterApply(events, read: events, shown: shown, historyHeight: historyHeight, owesRestoreLook: owesRestoreLook)
                do {
                    try await wallet.acknowledgeEvents(upToId: last.id)
                } catch {
                    // They are stored as announced, and the next read does not announce them again
                    giveReceived()
                    throw error
                }
                result.applied += events.count
                forgetFailure(upTo: last.id, walletIndex: walletIndex)
                await giveNotices(events)
                giveReceived()
                return true
            }
            guard more else { return result }
        }
        result.leftSome = true
        return result
    }

    // MARK: - An event that fails

    /// One event per database transaction, so that the one that fails is known and the ones before it are done. The
    /// first event that cannot be applied stops the drain, because a later event of the same transaction must not be
    /// applied before it. After `maxAttempts` drains it is written down, logged and acknowledged unapplied.
    private func applyOneByOne(
        _ events: [OnchainWalletEvent], _ wallet: any OnchainWalletHandle, walletIndex: Int, shown: Set<String>, historyHeight: UInt32?,
        owesRestoreLook: Bool, result: inout OnchainEventDrainResult
    ) async throws {
        // The notices come after all of them, in the order they have when the events are applied together
        var applied: [OnchainWalletEvent] = []
        var failure: Error?
        let walletId = environment.walletId()
        do {
            for event in events {
                do {
                    try await environment.apply(walletId, [event])
                    await afterApply([event], read: events, shown: shown, historyHeight: historyHeight, owesRestoreLook: owesRestoreLook)
                } catch {
                    guard await giveUp(event, error, walletIndex: walletIndex) else { throw error }
                    try await wallet.acknowledgeEvents(upToId: event.id)
                    result.skippedTxids.append(event.txid)
                    continue
                }
                try await wallet.acknowledgeEvents(upToId: event.id)
                result.applied += 1
                forgetFailure(upTo: event.id, walletIndex: walletIndex)
                applied.append(event)
            }
        } catch {
            failure = error
        }
        await giveNotices(applied)
        giveReceived()
        if let failure {
            throw failure
        }
    }

    /// Counts a failure of `event` and says whether it is given up now.
    ///
    /// Counted only when the database takes a real write now: the transaction's details written again. Otherwise
    /// the database may be at fault and not the event, and no event is given up for a full disk. An apply proves
    /// nothing: without events, or with an event for a transaction that has no activity, it writes nothing.
    private func giveUp(_ event: OnchainWalletEvent, _ error: Error, walletIndex: Int) async -> Bool {
        // Once per launch: a disk at its limit takes the small write and not the apply, and a start has three drains.
        // After a day again, for an app that stays alive
        let key = CountedFailure(walletIndex: walletIndex, id: event.id, txid: event.txid)
        let now = environment.elapsedTime()
        if let last = counted[key], last.duration(to: now) < .seconds(Self.countAgainAfter) {
            return false
        }
        guard await (try? environment.writeDetails(environment.walletId(), event)) != nil else { return false }
        var failures = environment.loadFailures(walletIndex)
        let before = failures.failing.flatMap { $0.id == event.id && $0.txid == event.txid ? $0.attempts : nil } ?? 0
        let attempts = before + 1
        let reason = OnchainWalletService.redacted(error)
        guard attempts >= Self.maxAttempts else {
            failures.failing = .init(id: event.id, txid: event.txid, attempts: attempts)
            // An attempt whose record was not written is not counted
            guard environment.saveFailures(walletIndex, failures) else { return false }
            counted[key] = now
            Logger.warn("Failed to apply event \(event.id), attempt \(attempts): \(reason)", context: Self.context)
            return false
        }
        failures.failing = nil
        failures.skipped.append(.init(
            id: event.id, txid: event.txid, kind: Self.name(event.kind), at: UInt64(environment.now().timeIntervalSince1970), error: reason
        ))
        failures.skipped.removeFirst(max(0, failures.skipped.count - OnchainEventFailures.maxSkippedKept))
        // No event is given up without its entry
        guard environment.saveFailures(walletIndex, failures) else { return false }
        counted[key] = nil
        Logger.error(
            "Gave up event \(event.id) (\(Self.name(event.kind))) after \(attempts) attempts: \(reason)",
            context: Self.context
        )
        return true
    }

    /// An event that was applied after all is not counted any more.
    private func forgetFailure(upTo id: UInt64, walletIndex: Int) {
        var failures = environment.loadFailures(walletIndex)
        guard let failing = failures.failing, failing.id <= id else { return }
        failures.failing = nil
        _ = environment.saveFailures(walletIndex, failures)
    }

    static func name(_ kind: OnchainWalletEventKind) -> String {
        switch kind {
        case .received: "received"
        case .confirmed: "confirmed"
        case .replaced: "replaced"
        case .reorged: "reorged"
        case .evicted: "evicted"
        }
    }

    // MARK: - After the events are in the activities

    /// The app's own part. Runs before the acknowledgement, so it runs again when the app dies in between: every step
    /// reads the state it would write and leaves it alone when it is there.
    ///
    /// `read` is everything read with `events`. It differs when the events are applied one by one: a replacement is
    /// told before the event that links it to what it replaced, and the link is taken from there.
    private func afterApply(
        _ events: [OnchainWalletEvent], read: [OnchainWalletEvent], shown: Set<String>, historyHeight: UInt32?, owesRestoreLook: Bool
    ) async {
        var batch = Batch(shown: shown, historyHeight: historyHeight, owesRestoreLook: owesRestoreLook)
        for event in read {
            if case let .replaced(conflicts) = event.kind {
                for conflict in conflicts {
                    batch.replaces[conflict, default: []].append(event.txid)
                }
            }
        }
        for event in events {
            switch event.kind {
            case let .received(transaction):
                await found(event, transaction, blockTime: nil, batch: &batch)
            case let .confirmed(transaction, _, height, blockTime):
                await found(event, transaction, blockTime: blockTime, height: height, batch: &batch)
            case .replaced, .reorged, .evicted:
                effects.unlisted(event.txid)
            }
        }
        guard !batch.neverNews.isEmpty else { return }
        do {
            try await environment.markSeen(Array(batch.neverNews.values))
        } catch {
            Logger.error(
                "Failed to mark \(batch.neverNews.count) payments as seen: \(OnchainWalletService.redacted(error))",
                context: Self.context
            )
        }
    }

    /// What an activity has for an address when none was found, the second one in a released version.
    private static let unknownAddresses: Set<String> = ["", "Loading..."]

    /// What one read of events shares between its events.
    private struct Batch {
        let shown: Set<String>
        let historyHeight: UInt32?
        let owesRestoreLook: Bool
        /// The transactions each transaction replaced, by the `Replaced` events of the read.
        var replaces: [String: [String]] = [:]
        /// Read once per read, when the first incoming payment needs them.
        var sweeps: [String: String]?
        var closedChannels: [OnchainOutpoint: String]?
        var sparkWithdrawals: Set<String>?
        /// Incoming payments that were not announced and are in a block, or count as history in a restored wallet, by
        /// activity id. Such a payment is never news: without this a later block of it would announce it.
        var neverNews: [String: OnchainActivity] = [:]
        /// Those of `neverNews` that are in no block. They count as seen at once: the same read can hold their block.
        var quiet: Set<String> = []
    }

    private func found(
        _ event: OnchainWalletEvent, _ transaction: OnchainEventTransaction, blockTime: UInt64?, height: UInt32? = nil, batch: inout Batch
    ) async {
        let txid = event.txid
        let outputAddresses = transaction.outputs.compactMap(\.scriptpubkeyAddress)
        effects.listed(txid, blockTime != nil, event.history, outputAddresses)
        guard transaction.amountSats >= 0 else { return }
        do {
            let walletId = environment.walletId()
            // A payment whose own inputs were turned off since stays a payment, and the entry React Native made for
            // the CPFP of an incoming payment stays incoming: core decided, so the activity says which it is
            guard var activity = try await environment.activity(walletId, txid), activity.txType == .received else { return }
            if !activity.isTransfer {
                let sparkWithdrawals: Set<String>
                if let known = batch.sparkWithdrawals {
                    sparkWithdrawals = known
                } else {
                    sparkWithdrawals = await environment.sparkWithdrawalTxids()
                    batch.sparkWithdrawals = sparkWithdrawals
                }
                let sweeps: [String: String]
                if let known = batch.sweeps {
                    sweeps = known
                } else {
                    sweeps = await environment.sweepChannels()
                    batch.sweeps = sweeps
                }
                if sparkWithdrawals.contains(txid) {
                    await environment.markTransfer(txid, nil)
                    activity.isTransfer = true
                } else if let channelId = sweeps[txid.lowercased()] {
                    // It spends the closing transaction, not the funding output. One sweep can pay several channels: the
                    // first stays, since an activity that is a transfer does not come here
                    await environment.markTransfer(txid, channelId)
                    activity.isTransfer = true
                    activity.channelId = channelId
                } else if !transaction.inputs.isEmpty {
                    let closed: [OnchainOutpoint: String]
                    if let known = batch.closedChannels {
                        closed = known
                    } else {
                        closed = await environment.closedChannelFundings()
                        batch.closedChannels = closed
                    }
                    let spent = transaction.inputs.lazy.compactMap { closed[OnchainOutpoint(txid: $0.txid, vout: $0.vout)] }
                    if let channelId = spent.first {
                        await environment.markTransfer(txid, channelId)
                        activity.isTransfer = true
                        activity.channelId = channelId
                    }
                }
            }
            if activity.contact == nil {
                await environment.attributeContact(walletId, txid, transaction.address ?? activity.address, outputAddresses)
            }
            // Also for a payment that is not announced: the rest would hide a later one to the same address. One that was
            // announced before the screen told anything takes nothing
            var paid: [String: OnchainPaidActivity] = [:]
            for address in Set(outputAddresses).intersection(batch.shown) {
                let sats = transaction.outputs.lazy.filter { $0.scriptpubkeyAddress == address }.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.value)) }
                paid[address] = OnchainPaidActivity(txid: txid, sats: sats, isSeen: activity.seenAt != nil)
            }
            let alreadyTold = paid.isEmpty ? 0 : environment.takeTold(paid)
            guard activity.seenAt == nil, !batch.quiet.contains(activity.id) else { return }
            var replacesAnnounced = false
            for replacedTxid in activity.boostTxIds + (batch.replaces[txid] ?? []) where !replacesAnnounced {
                if let replaced = try await environment.activity(walletId, replacedTxid) {
                    // To another address it is news: that can be the one the user shows now
                    replacesAnnounced = (replaced.seenAt != nil || batch.quiet.contains(replaced.id)) && replaced.value == activity.value
                        && (Self.unknownAddresses.contains(replaced.address) || outputAddresses.contains(replaced.address))
                }
            }
            let receive = OnchainEventRules.Receive(
                amountSats: transaction.amountSats, own: event.own, history: event.history, blockTime: blockTime,
                activity: .init(isTransfer: activity.isTransfer, hasChannel: activity.channelId != nil, doesExist: activity.doesExist),
                replacesAnnounced: replacesAnnounced, paysShownAddress: !paid.isEmpty,
                isBeforeRestoreEnded: height.map { height in batch.historyHeight.map { height <= $0 } ?? false } ?? false,
                isInRestoreLook: blockTime == nil && batch.owesRestoreLook, alreadyTold: alreadyTold
            )
            guard OnchainEventRules.announces(receive, now: environment.now()) else {
                if replacesAnnounced || receive.untoldSats == 0 {
                    // The user was told all of this payment, under its first txid or by the receive screen
                    try await environment.markSeen([activity])
                } else if blockTime != nil {
                    batch.neverNews[activity.id] = activity
                } else if receive.isHistory, batch.historyHeight != nil {
                    // A restored wallet only: any other one announces the payment when it confirms in a new block
                    batch.neverNews[activity.id] = activity
                    batch.quiet.insert(activity.id)
                }
                return
            }
            // First the record, then the notice: dying between the two loses the notice and never gives it twice
            try await environment.markSeen([activity])
            batch.neverNews[activity.id] = nil
            waitingReceived.append(WaitingReceived(
                txid: txid, sats: receive.untoldSats, time: blockTime ?? transaction.firstSeen, paysShownAddress: receive.paysShownAddress
            ))
        } catch {
            Logger.error("Failed to follow up event \(event.id): \(OnchainWalletService.redacted(error))", context: Self.context)
        }
    }

    /// After the other notices, so that a sheet comes after the message that its payment replaced another. The oldest first
    /// and one to the shown address last: each sheet replaces the one before it, so that is the one that stays.
    private func giveReceived() {
        let received = waitingReceived
        waitingReceived = []
        let ordered = received.enumerated().sorted {
            ($0.element.paysShownAddress ? 1 : 0, $0.element.time, $0.offset) < (
                $1.element.paysShownAddress ? 1 : 0,
                $1.element.time,
                $1.offset
            )
        }
        for (_, payment) in ordered {
            effects.notice(.received(txid: payment.txid, sats: payment.sats))
        }
    }

    // MARK: - Outside the events

    /// Hides the unconfirmed activities whose transactions the wallet does not list, once for a store that is new for
    /// a seed that was used before, when its list is complete. An activity a released version made for a
    /// transaction that was replaced or dropped before this store existed gets no event, and would stay pending
    /// beside its replacement.
    ///
    /// Only activities made before the list was read. No transfer, which has a record of its own that follows the
    /// activity, and nothing Spark knows: a withdrawal's transaction may not have reached the server yet. An
    /// activity is matched by its txid, which its id need not be. Nothing but `doesExist` changes, and an event
    /// that lists the transaction later sets it back. Returns the transactions it hid.
    ///
    /// The turn is held from before the list is read until the last write: a drain in between could apply the
    /// `Received` of a transaction that this would then hide.
    @discardableResult
    func hideUnlisted(_ wallet: any OnchainWalletHandle) async throws -> [String] {
        try await turn.withTurn {
            let walletId = environment.walletId()
            let readAt = environment.now().timeIntervalSince1970
            let listed = try await Set(wallet.listTransactions().map(\.txid))
            let candidates = try await environment.unconfirmedActivities(walletId).filter { activity in
                !activity.isTransfer && TimeInterval(activity.createdAt ?? activity.timestamp) < readAt && !listed.contains(activity.txId)
            }
            guard !candidates.isEmpty else { return [] }
            let sparks = await environment.sparkWithdrawalTxids().union(environment.sparkDepositTxids())
            var hidden: [String] = []
            for activity in candidates where !sparks.contains(activity.txId) {
                try await environment.markRemoved(activity)
                effects.unlisted(activity.txId)
                hidden.append(activity.txId)
            }
            if !hidden.isEmpty {
                Logger.info("Hid \(hidden.count) unconfirmed activities the wallet does not list", context: Self.context)
            }
            return hidden
        }
    }

    /// The notices that have no record of their own. They are given after the acknowledgement, so a repeated event
    /// cannot give one twice, and they tell the state the activity is in now, not one a later event already undid.
    private func giveNotices(_ events: [OnchainWalletEvent]) async {
        let walletId = environment.walletId()
        for event in events where !event.own && !event.history {
            let notice: (OnchainActivity) -> OnchainEventNotice?
            switch event.kind {
            case .received, .confirmed:
                continue
            case .replaced:
                notice = { $0.doesExist ? nil : $0.txType == .received ? .receivedReplaced(txid: event.txid) : .sentReplaced(txid: event.txid) }
            case .reorged:
                notice = { $0.confirmed ? nil : .unconfirmed(txid: event.txid) }
            case .evicted:
                notice = { $0.doesExist ? nil : .removed(txid: event.txid) }
            }
            guard let activity = try? await environment.activity(walletId, event.txid), let notice = notice(activity) else { continue }
            effects.notice(notice)
        }
    }
}

/// The file of `OnchainEventFailures`. A file that is missing or cannot be read counts as no failure.
enum OnchainEventFailureFile {
    static func load(_ url: URL) -> OnchainEventFailures {
        guard let data = try? Data(contentsOf: url) else { return OnchainEventFailures() }
        return (try? JSONDecoder().decode(OnchainEventFailures.self, from: data)) ?? OnchainEventFailures()
    }

    static func save(_ failures: OnchainEventFailures, to url: URL) -> Bool {
        do {
            if failures == OnchainEventFailures() {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                return true
            }
            try OnchainWalletStorage.prepareDirectory(url.deletingLastPathComponent(), isBackedUp: false)
            try JSONEncoder().encode(failures).write(to: url, options: .atomic)
            return true
        } catch {
            Logger.error("Failed to store the on-chain event failures: \(error)", context: "OnchainEventPump")
            return false
        }
    }
}

/// Here and not in CoreService.swift, which is compiled into the notification extension: that target has no
/// `OnchainOutpoint`.
extension ActivityService {
    /// See `OnchainEventPumpEnvironment.writeDetails`.
    func writeTransactionDetailsAgain(of event: OnchainWalletEvent, walletId: String) async throws {
        try await ServiceQueue.background(.core) {
            if let stored = try ActivityService.storedTransactionDetails(walletId: walletId, txId: event.txid) {
                return try BitkitCore.upsertTransactionDetails(detailsList: [stored])
            }
            // Not stored: a row that does not stay, so that none is left that bitkit-core did not write. An app that
            // dies before the delete leaves it; it counts as missing, and this or the next apply removes it
            var transaction: OnchainEventTransaction?
            switch event.kind {
            case let .received(found): transaction = found
            case let .confirmed(found, _, _, _): transaction = found
            case .replaced, .reorged, .evicted: break
            }
            try BitkitCore.upsertTransactionDetails(detailsList: [TransactionDetails(
                walletId: walletId, txId: event.txid, amountSats: transaction?.amountSats ?? 0, inputs: transaction?.inputs ?? [],
                outputs: transaction?.outputs ?? []
            )])
            _ = try BitkitCore.deleteTransactionDetails(walletId: walletId, txId: event.txid)
        }
    }

    /// See `OnchainEventPumpEnvironment.paidTo`. The stored outputs say what a payment pays to the address; without
    /// them the activity does, which knows one address.
    func onchainPayments(to address: String, walletId: String) async throws -> [OnchainPaidActivity] {
        let received = try await get(filter: .onchain, walletId: walletId).compactMap { activity -> OnchainActivity? in
            guard case let .onchain(payment) = activity, payment.txType == .received, payment.doesExist else { return nil }
            return payment
        }
        guard !received.isEmpty else { return [] }
        return try await ServiceQueue.background(.core) {
            try received.compactMap { payment in
                let outputs = try ActivityService.storedTransactionDetails(walletId: walletId, txId: payment.txId)?.outputs ?? []
                let sats = outputs.isEmpty
                    ? (payment.address == address ? payment.value : 0)
                    : outputs.filter { $0.scriptpubkeyAddress == address }.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.value)) }
                return sats > 0 ? OnchainPaidActivity(txid: payment.txId, sats: sats, isSeen: payment.seenAt != nil) : nil
            }
        }
    }

    /// The funding outputs of the closed channels on record, with their channel ids. A transaction that spends one
    /// closes that channel.
    func closedChannelFundings() async -> [OnchainOutpoint: String] {
        do {
            let channels = try await closedChannels()
            return Dictionary(
                channels.map { (OnchainOutpoint(txid: $0.fundingTxoTxid, vout: $0.fundingTxoIndex), $0.channelId) },
                uniquingKeysWith: { first, _ in first }
            )
        } catch {
            Logger.warn("Failed to read the closed channels: \(error)", context: "CoreService.closedChannelFundings")
            return [:]
        }
    }
}
