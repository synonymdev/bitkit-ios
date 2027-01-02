import BitkitCore
import Combine
import Foundation
import LDKNode
import os

/// Wallet scoping for bitkit-core's wallet-scoped activity storage (added in core 0.3.x).
/// The app's normal on-chain/Lightning wallet uses the core default (`"bitkit"`); paired
/// hardware wallets use their own derived id (see `HwWalletId`).
///
/// Defined here (rather than its own file) because `CoreService.swift` is shared with the
/// notification and widget extension targets, so the type must live in a file those targets
/// already compile.
enum WalletScope {
    /// The default Bitkit wallet id (`DEFAULT_WALLET_ID` in bitkit-core).
    static let `default`: String = getDefaultWalletId()
}

// MARK: - Local Types (removed from BitkitCore in Trezor module rewrite)

/// Address info with usage data
struct AddressInfo {
    let address: String
    let path: String
    let transfers: UInt32
}

/// Grouped account addresses by usage
struct AccountAddresses {
    let used: [AddressInfo]
    let unused: [AddressInfo]
    let change: [AddressInfo]
}

// MARK: - Activity Service

enum ReceiveTagMutation {
    case add([String])
    case remove([String])
    case reset
}

class ActivityService {
    typealias ReceiptContactValidation = @Sendable () -> Bool
    typealias ReceiptOperationBody = @Sendable (@escaping ReceiptContactValidation) async throws -> Void
    typealias ReceiptOperation = @Sendable (@escaping ReceiptOperationBody) async throws -> Void

    private let coreService: CoreService
    private let bumpFeeByRbf: (String, UInt32) async throws -> String
    private static let detachedContactsKey = "activityDetachedContacts"

    func isContactDetached(activityId: String, walletId: String) -> Bool {
        let detached = UserDefaults.standard.dictionary(forKey: Self.detachedContactsKey) as? [String: [String]] ?? [:]
        return detached[walletId]?.contains(activityId) == true
    }

    func setContactDetached(_ detached: Bool, activityId: String, walletId: String) {
        var entries = UserDefaults.standard.dictionary(forKey: Self.detachedContactsKey) as? [String: [String]] ?? [:]
        var ids = Set(entries[walletId] ?? [])
        guard ids.contains(activityId) != detached else { return }
        if detached {
            ids.insert(activityId)
        } else {
            ids.remove(activityId)
        }
        entries[walletId] = ids.isEmpty ? nil : Array(ids)
        UserDefaults.standard.set(entries, forKey: Self.detachedContactsKey)
        if detached {
            Self.keptHardwareContacts["\(walletId):\(activityId)"] = nil
        }
        metadataChangedSubject.send()
    }

    func detachedContactsBackupSnapshot() -> Set<String> {
        let entries = UserDefaults.standard.dictionary(forKey: Self.detachedContactsKey) as? [String: [String]] ?? [:]
        return Set(entries.flatMap { walletId, ids in ids.map { "\(walletId):\($0)" } })
    }

    func restoreDetachedContacts(_ scopedIds: Set<String>) {
        var entries: [String: [String]] = [:]
        for scopedId in scopedIds {
            guard let separator = scopedId.lastIndex(of: ":") else { continue }
            let walletId = String(scopedId[..<separator])
            let activityId = String(scopedId[scopedId.index(after: separator)...])
            guard !walletId.isEmpty, !activityId.isEmpty else { continue }
            entries[walletId, default: []].append(activityId)
        }
        UserDefaults.standard.set(entries, forKey: Self.detachedContactsKey)
    }

    /// The contacts a backup or another device brought for hardware wallets' payments, keyed `<wallet id>:<activity id>` and
    /// kept until a wallet shows the payment. Written only on the core queue, but for a restore.
    private static var keptHardwareContacts: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "hwActivityContacts") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "hwActivityContacts") }
    }

    /// The contacts of hardware wallets' payments for the metadata backup, as no backup holds their activities: those the
    /// payments have, and those kept for payments a wallet has yet to show. Without a hardware wallet there are only the
    /// latter, so `isWalletPaired` spares reading every payment.
    func hardwareContacts(isWalletPaired: Bool = true) async throws -> [String: String] {
        try await ServiceQueue.background(.core) {
            var contacts = Self.keptHardwareContacts
            guard isWalletPaired else { return contacts }
            for walletId in try Self.storedWalletIds().subtracting([WalletScope.default]) {
                for payment in try Self.storedOnchainActivities(walletId: walletId) where payment.contact != nil {
                    contacts["\(walletId):\(payment.id)"] = payment.contact
                }
            }
            return contacts
        }
    }

    /// Sets `contacts`, as `hardwareContacts` gives them, on the hardware payments without one, and keeps those of payments
    /// still to be shown. A contact the user set or removed here stays that way. Those of the payments in `removed`, where
    /// another device's user removed the contact, are kept no longer, unless a payment here has its own. Returns whether
    /// anything changed; without `notify` the caller marks the backup required.
    @discardableResult
    func keepHardwareContacts(_ contacts: [String: String], removed: Set<String> = [], notify: Bool = true) async throws -> Bool {
        guard !contacts.isEmpty || !removed.isEmpty else { return false }
        return try await ServiceQueue.background(.core) {
            guard try self.addHardwareContacts(contacts, removed: removed) else { return false }
            if notify {
                self.metadataChangedSubject.send()
            }
            return true
        }
    }

    /// Runs on the core queue. Stored only once the payments shown have theirs, so what Core couldn't store is tried again
    /// when it comes again.
    private func addHardwareContacts(_ contacts: [String: String], removed: Set<String> = []) throws -> Bool {
        let detached = detachedContactsBackupSnapshot()
        let before = Self.keptHardwareContacts
        var kept = before.filter { !removed.contains($0.key) }
            .merging(contacts.filter { !detached.contains($0.key) }) { own, _ in own }
        guard kept != before else { return false }
        var shown: [Activity] = []
        for walletId in try Self.storedWalletIds().subtracting([WalletScope.default]) {
            for var payment in try Self.storedOnchainActivities(walletId: walletId) {
                let key = "\(walletId):\(payment.id)"
                guard let contact = kept[key] ?? before[key] else { continue }
                if let own = payment.contact {
                    kept[key] = own
                } else if kept[key] != nil {
                    payment.contact = contact
                    shown.append(.onchain(payment))
                }
            }
        }
        if !shown.isEmpty {
            try upsertActivities(activities: shown)
            activitiesChangedSubject.send()
        }
        Self.keptHardwareContacts = kept
        return !shown.isEmpty || kept != before
    }

    /// Moves the contacts kept under a wallet's older id with its tags, in one step, so one kept there meanwhile isn't lost.
    func moveHardwareContacts(fromWalletId: String, toWalletId: String) async throws {
        guard fromWalletId != toWalletId else { return }
        try await ServiceQueue.background(.core) {
            let moving = Self.keptHardwareContacts.filter { $0.key.hasPrefix("\(fromWalletId):") }
            guard !moving.isEmpty else { return }
            _ = try self.addHardwareContacts(Dictionary(uniqueKeysWithValues: moving.map {
                ("\(toWalletId):\($0.key.dropFirst(fromWalletId.count + 1))", $0.value)
            }))
            Self.keptHardwareContacts = Self.keptHardwareContacts.filter { moving[$0.key] == nil }
            self.metadataChangedSubject.send()
        }
    }

    /// Replaces the contacts kept for the payments of a wallet that is removed with `contacts`, those it showed if its data
    /// is kept, by the id it is found under again.
    func replaceHardwareContacts(ofWallet walletId: String, with contacts: [String: String]) async throws {
        try await ServiceQueue.background(.core) {
            let detached = self.detachedContactsBackupSnapshot()
            Self.keptHardwareContacts = Self.keptHardwareContacts.filter { !$0.key.hasPrefix("\(walletId):") }
                .merging(contacts.filter { !detached.contains($0.key) }) { $1 }
            self.metadataChangedSubject.send()
        }
    }

    /// The wallets that contacts are kept for.
    var keptContactWalletIds: Set<String> {
        Set(Self.keptHardwareContacts.keys.compactMap { key in key.lastIndex(of: ":").map { String(key[..<$0]) } })
    }

    private let activitiesChangedSubject = PassthroughSubject<Void, Never>()

    var activitiesChangedPublisher: AnyPublisher<Void, Never> {
        activitiesChangedSubject.eraseToAnyPublisher()
    }

    /// Notify observers that activities changed after a write made directly through BitkitCore
    /// (bypassing this service), e.g. hardware-wallet watcher persistence.
    func notifyActivitiesChanged() {
        activitiesChangedSubject.send()
    }

    private let metadataChangedSubject = PassthroughSubject<Void, Never>()

    var metadataChangedPublisher: AnyPublisher<Void, Never> {
        metadataChangedSubject.eraseToAnyPublisher()
    }

    private var privateInvoiceContactResolver: (@Sendable (String) async -> String?)?
    private var privateOnchainAddressContactResolver: (@Sendable (String, [String]) async -> String?)?
    private var receiptOperation: ReceiptOperation?

    /// Runs once a sync stored a new inbound on-chain payment, so whatever reads address usage sees it. Set from the main
    /// actor and read on the core queue.
    private let onchainActivitiesSynced = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)

    func setOnchainActivitiesSynced(_ hook: (@Sendable () async -> Void)?) {
        onchainActivitiesSynced.withLock { $0 = hook }
    }

    func setPrivatePaykitContactResolvers(
        invoice: (@Sendable (String) async -> String?)?,
        onchainAddresses: (@Sendable (String, [String]) async -> String?)?,
        receiptOperation: ReceiptOperation? = nil
    ) {
        privateInvoiceContactResolver = invoice
        privateOnchainAddressContactResolver = onchainAddresses
        self.receiptOperation = receiptOperation
    }

    func withPaymentSync(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        if let receiptOperation {
            try await receiptOperation { _ in try await operation() }
        } else {
            try await operation()
        }
    }

    private func withReceiptContacts(for payment: PaymentDetails, _ operation: @escaping ReceiptOperationBody) async throws {
        if payment.direction == .inbound, let receiptOperation {
            try await receiptOperation(operation)
        } else {
            try await operation { true }
        }
    }

    // MARK: - Constants

    private let addressSearchCoordinator: AddressSearchCoordinator
    private let channelLookup: ((String, PaymentDirection, BitkitCore.TransactionDetails?) async -> String?)?
    private let nodeTransactionLookup: ((String) async -> LDKNode.TransactionDetails?)?

    // MARK: - BoostTxIds Cache

    /// Cached transaction IDs that appear in boostTxIds, per wallet id (for filtering replaced
    /// transactions). Scoped because a boost chain only ever exists within one wallet.
    private let boostTxIdsCache = BoostTxIdsCache()

    /// Get the set of transaction IDs that appear in boostTxIds (cached for performance)
    func getTxIdsInBoostTxIds(walletId: String = WalletScope.default) async -> Set<String> {
        await boostTxIdsCache.get(walletId: walletId) { [self] in
            await loadBoostTxIds(walletId: walletId)
        }
    }

    private func updateBoostTxIdsCache(for activity: Activity) {
        guard case let .onchain(onchain) = activity, !onchain.boostTxIds.isEmpty else { return }
        boostTxIdsCache.merge(onchain.boostTxIds, walletId: onchain.walletId)
    }

    private func refreshBoostTxIdsCache(walletId: String = WalletScope.default) async {
        _ = await boostTxIdsCache.get(walletId: walletId, forceRefresh: true) { [self] in
            await loadBoostTxIds(walletId: walletId)
        }
    }

    private func loadBoostTxIds(walletId: String) async -> Set<String>? {
        do {
            let allOnchainActivities = try await get(filter: .onchain, walletId: walletId)
            var txIds: Set<String> = []
            for activity in allOnchainActivities {
                if case let .onchain(onchain) = activity {
                    txIds.formUnion(onchain.boostTxIds)
                }
            }
            return txIds
        } catch {
            Logger.error("Failed to refresh boostTxIds cache for '\(walletId)': \(error)", context: "ActivityService")
            return nil
        }
    }

    private func mapToCoreTransactionDetails(txid: String, _ details: LDKNode.TransactionDetails) -> BitkitCore.TransactionDetails {
        let inputs = details.inputs.map { input in
            BitkitCore.TxInput(
                txid: input.txid,
                vout: input.vout,
                scriptsig: input.scriptsig,
                witness: input.witness,
                sequence: input.sequence
            )
        }

        let outputs = details.outputs.map { output in
            BitkitCore.TxOutput(
                scriptpubkey: output.scriptpubkey,
                scriptpubkeyType: output.scriptpubkeyType,
                scriptpubkeyAddress: output.scriptpubkeyAddress,
                value: output.value,
                n: output.n
            )
        }

        return BitkitCore.TransactionDetails(
            walletId: WalletScope.default,
            txId: txid,
            amountSats: details.amountSats,
            inputs: inputs,
            outputs: outputs
        )
    }

    private func fetchTransactionDetails(txid: String) async -> BitkitCore.TransactionDetails? {
        do {
            return try await ServiceQueue.background(.core) {
                try BitkitCore.getTransactionDetails(walletId: WalletScope.default, txId: txid)
            }
        } catch {
            Logger.warn("Failed to fetch stored transaction details for \(txid): \(error)", context: "ActivityService")
            return nil
        }
    }

    func getTransactionDetails(txid: String, walletId: String = WalletScope.default) async throws -> BitkitCore.TransactionDetails? {
        if let stored = try await ServiceQueue.background(.core, {
            try BitkitCore.getTransactionDetails(walletId: walletId, txId: txid)
        }) {
            return stored
        }

        guard walletId == WalletScope.default,
              txid.utf8.count == 64,
              txid.utf8.allSatisfy({ (48 ... 57).contains($0) || (65 ... 70).contains($0) || (97 ... 102).contains($0) })
        else { return nil }

        // Restored history can outlive the cached details written by payment events.
        // Read the matching node's local wallet without adding network work or a delayed database write.
        let details = if let nodeTransactionLookup {
            await nodeTransactionLookup(txid)
        } else {
            await LightningService.shared.getTransactionDetails(txid: txid, walletIndex: coreService.walletIndex)
        }
        return details.map { mapToCoreTransactionDetails(txid: txid, $0) }
    }

    // MARK: - Seen Tracking

    func isActivitySeen(id: String, walletId: String = WalletScope.default) async -> Bool {
        do {
            if let activity = try BackgroundTime.during("isActivitySeen", { try getActivityById(walletId: walletId, activityId: id) }) {
                switch activity {
                case let .onchain(onchain):
                    return onchain.seenAt != nil
                case let .lightning(lightning):
                    return lightning.seenAt != nil
                }
            }
        } catch {
            Logger.error("Failed to check seen status for activity \(id): \(error)", context: "ActivityService")
        }
        return false
    }

    func isOnchainActivitySeen(txid: String, walletId: String = WalletScope.default) async -> Bool {
        let activity = try? await getOnchainActivityByTxId(txid: txid, walletId: walletId)
        return activity?.seenAt != nil
    }

    func markActivityAsSeen(id: String, walletId: String = WalletScope.default, seenAt: UInt64? = nil) async {
        let timestamp = seenAt ?? UInt64(Date().timeIntervalSince1970)

        do {
            try await ServiceQueue.background(.core) {
                try BitkitCore.markActivityAsSeen(walletId: walletId, activityId: id, seenAt: timestamp)
                self.activitiesChangedSubject.send()
            }
        } catch {
            Logger.error("Failed to mark activity \(id) as seen: \(error)", context: "ActivityService")
        }
    }

    func markOnchainActivityAsSeen(txid: String, walletId: String = WalletScope.default, seenAt: UInt64? = nil) async {
        do {
            guard let activity = try await getOnchainActivityByTxId(txid: txid, walletId: walletId) else {
                return
            }
            await markActivityAsSeen(id: activity.id, walletId: activity.walletId, seenAt: seenAt)
        } catch {
            Logger.error("Failed to mark onchain activity for \(txid) as seen: \(error)", context: "ActivityService")
        }
    }

    /// Marks every unseen activity across all wallets as seen, each under its own wallet id.
    ///
    /// `startedBefore` limits the pass to activity that already existed at that time. The restore
    /// sweep passes the moment the restore began, so a payment that genuinely arrives while the
    /// restore is still running keeps its unseen state and still notifies the user. #588
    ///
    /// Returns `false` when the pass did not complete, so callers can keep any suppression they hold.
    @discardableResult
    func markAllUnseenActivitiesAsSeen(startedBefore cutoff: UInt64? = nil) async -> Bool {
        let timestamp = UInt64(Date().timeIntervalSince1970)

        do {
            let activities = try await get(walletId: nil)
            var didMarkAny = false

            for activity in activities {
                let id: String
                let walletId: String
                let isSeen: Bool
                let createdAt: UInt64

                switch activity {
                case let .onchain(onchain):
                    id = onchain.id
                    walletId = onchain.walletId
                    isSeen = onchain.seenAt != nil
                    createdAt = onchain.timestamp
                case let .lightning(lightning):
                    id = lightning.id
                    walletId = lightning.walletId
                    isSeen = lightning.seenAt != nil
                    createdAt = lightning.timestamp
                }

                if let cutoff, createdAt > cutoff {
                    continue
                }

                if !isSeen {
                    try await ServiceQueue.background(.core) {
                        try BitkitCore.markActivityAsSeen(walletId: walletId, activityId: id, seenAt: timestamp)
                    }
                    didMarkAny = true
                }
            }

            if didMarkAny {
                activitiesChangedSubject.send()
            }

            return true
        } catch {
            Logger.error("Failed to mark all activities as seen: \(error)", context: "ActivityService")
            return false
        }
    }

    // MARK: - Transaction Status Checks

    func wasTransactionReplaced(txid: String) async -> Bool {
        // Check if the activity exists and is marked as replaced
        if let onchain = try? await getOnchainActivityByTxId(txid: txid),
           !onchain.doesExist
        {
            return true
        }

        return false
    }

    func shouldShowReceivedSheet(txid: String, value: UInt64) async -> Bool {
        if value == 0 {
            return false
        }

        // Don't show sheet for channel closure transactions (commitment tx)
        if await findClosedChannelForTransaction(txid: txid, transactionDetails: nil) != nil {
            Logger.info("Skipping received sheet for channel close transaction \(txid)", context: "CoreService.shouldShowReceivedSheet")
            return false
        }

        let onchainActivity = try? await getOnchainActivityByTxId(txid: txid)

        // Don't show sheet for transfer transactions (channel open/close)
        if let onchainActivity, onchainActivity.isTransfer {
            Logger.info("Skipping received sheet for transfer transaction \(txid)", context: "CoreService.shouldShowReceivedSheet")
            return false
        }

        // Don't show sheet for transactions with a channel ID (part of a channel lifecycle)
        if let onchainActivity, onchainActivity.channelId != nil {
            Logger.info("Skipping received sheet for channel-related transaction \(txid)", context: "CoreService.shouldShowReceivedSheet")
            return false
        }

        if let onchainActivity, onchainActivity.seenAt != nil {
            return false
        }

        // If this is a replacement transaction with same value as original, skip the sheet
        if let boostTxIds = onchainActivity?.boostTxIds, !boostTxIds.isEmpty {
            for replacedTxid in boostTxIds {
                if let replaced = try? await getOnchainActivityByTxId(txid: replacedTxid),
                   replaced.value == value
                {
                    Logger.info(
                        "Skipping received sheet for replacement transaction \(txid) with same value as replaced transaction \(replacedTxid)",
                        context: "CoreService.shouldShowReceivedSheet"
                    )
                    return false
                }
            }
        }

        return true
    }

    func isReceivedTransaction(txid: String) async -> Bool {
        guard let payments = await LightningService.shared.listPayments(),
              let payment = payments.first(where: { payment in
                  if case let .onchain(paymentTxid, _) = payment.kind {
                      return paymentTxid == txid
                  }
                  return false
              })
        else { return false }

        return payment.direction == .inbound
    }

    /// Get doesExist status for boostTxIds to determine RBF vs CPFP. RBF transactions have doesExist = false (replaced), CPFP transactions have
    /// doesExist = true (child transactions).
    func getBoostTxDoesExist(boostTxIds: [String], walletId: String = WalletScope.default) async -> [String: Bool] {
        var doesExistMap: [String: Bool] = [:]
        for boostTxId in boostTxIds {
            if let boostActivity = try? await getOnchainActivityByTxId(txid: boostTxId, walletId: walletId) {
                doesExistMap[boostTxId] = boostActivity.doesExist
            }
        }
        return doesExistMap
    }

    func isCpfpChildTransaction(txId: String, walletId: String = WalletScope.default) async -> Bool {
        guard await getTxIdsInBoostTxIds(walletId: walletId).contains(txId),
              let activity = try? await getOnchainActivityByTxId(txid: txId, walletId: walletId)
        else {
            return false
        }
        return activity.doesExist && !activity.isBoosted
    }

    init(
        coreService: CoreService,
        channelLookup: ((String, PaymentDirection, BitkitCore.TransactionDetails?) async -> String?)? = nil,
        nodeTransactionLookup: ((String) async -> LDKNode.TransactionDetails?)? = nil,
        bumpFeeByRbf: @escaping (String, UInt32) async throws -> String = { txid, feeRate in
            try await LightningService.shared.bumpFeeByRbf(txid: txid, satsPerVbyte: feeRate)
        }
    ) {
        self.coreService = coreService
        self.channelLookup = channelLookup
        self.nodeTransactionLookup = nodeTransactionLookup
        self.bumpFeeByRbf = bumpFeeByRbf
        addressSearchCoordinator = AddressSearchCoordinator()
    }

    /// Deletes every activity in every wallet, including paired hardware wallets.
    func removeAll() async throws {
        try await ServiceQueue.background(.core) {
            // Get all activities and delete them one by one
            let activities = try getActivities(
                walletId: nil,
                filter: .all,
                txType: nil,
                tags: nil,
                search: nil,
                minDate: nil,
                maxDate: nil,
                limit: nil,
                sortDirection: nil
            )
            for activity in activities {
                _ = try deleteActivityById(
                    walletId: ActivityScope.walletId(of: activity),
                    activityId: ActivityScope.id(of: activity)
                )
            }

            // Clear cache since all activities are deleted
            self.boostTxIdsCache.invalidateAll()
            self.activitiesChangedSubject.send()
        }
    }

    func insert(_ activity: Activity) async throws {
        try await ServiceQueue.background(.core) {
            try insertActivity(activity: activity)
            self.updateBoostTxIdsCache(for: activity)
            self.activitiesChangedSubject.send()
        }
    }

    /// Inserts the `activities` this database does not hold yet, reading and writing in one core-queue step, so a row a
    /// payment sync stores meanwhile is never written over with an older copy.
    func insertMissing(_ activities: [Activity]) async throws {
        let inserted = try await ServiceQueue.background(.core) { () -> Bool in
            let missing = try activities.filter { activity in
                let (walletId, id) = switch activity {
                case let .lightning(lightning): (lightning.walletId, lightning.id)
                case let .onchain(onchain): (onchain.walletId, onchain.id)
                }
                return try getActivityById(walletId: walletId, activityId: id) == nil
            }
            guard !missing.isEmpty else { return false }
            try upsertActivities(activities: missing)
            return true
        }
        guard inserted else { return }
        try await ServiceQueue.background(.core) {
            await self.refreshBoostTxIdsCache()
            self.activitiesChangedSubject.send()
        }
    }

    func upsertList(_ activities: [Activity]) async throws {
        try await ServiceQueue.background(.core) {
            try upsertActivities(activities: activities)
            await self.refreshBoostTxIdsCache()
            self.activitiesChangedSubject.send()
        }
    }

    /// Replace the complete stored on-chain snapshot for a watch-only hardware wallet.
    ///
    /// `pruneMissing` must be false unless `activities` merges *every* watcher belonging to the
    /// wallet: anything scoped to `walletId` that a prunable snapshot no longer contains is deleted,
    /// which is how a reorged or replaced transaction stops showing. Locally written transfer
    /// metadata survives either way (see `HwSnapshotMerge`).
    func replaceHwSnapshot(
        walletId: String,
        activities: [Activity],
        transactionDetails: [BitkitCore.TransactionDetails],
        pruneMissing: Bool,
        transferChannelIdsByFundingTxId: [String: String] = [:]
    ) async throws {
        // The closure must stay non-async. `ServiceQueue.background`'s async overload is
        // `queue.async { Task { … } }`, whose Task hops straight off the core queue — the
        // read → delete → upsert below would then run unserialized, and a concurrent
        // `markOnchainActivityAsTransfer` could interleave with it. Anything needing `await` runs
        // after this returns.
        let removedActivities = try await ServiceQueue.background(.core) {
            return try Self.applyHwSnapshot(
                walletId: walletId,
                activities: activities,
                transactionDetails: transactionDetails,
                pruneMissing: pruneMissing,
                currentTimestamp: UInt64(Date().timeIntervalSince1970),
                transferChannelIdsByFundingTxId: transferChannelIdsByFundingTxId
            )
        }

        // Rows may have been pruned, so drop the cached set rather than rebuilding it here: a
        // rebuild is a full-wallet scan on every watcher poll, hardware rows never carry boostTxIds
        // (boosting is gated off for watch-only wallets), and `getTxIdsInBoostTxIds` rebuilds
        // lazily on the next read. Rebuilding inside the block above would also deadlock — it
        // re-enters the core queue.
        boostTxIdsCache.invalidate(walletId: walletId)
        activitiesChangedSubject.send()

        // A deletion cascades into `activity_tags`, so the metadata envelope carrying this wallet's
        // tags is now stale. A plain upsert cannot drop a tag, which is why the ordinary watcher
        // poll must not re-upload it.
        if removedActivities {
            metadataChangedSubject.send()
        }
    }

    /// One core-queue transaction: read what is stored, then apply the plan. Deliberately non-async
    /// and static, so it cannot reach instance state and reintroduce an `await` in the queue block.
    /// Returns whether any activity was deleted; the caller turns that into the metadata backup
    /// signal, since it cannot reach `metadataChangedSubject` from here.
    private static func applyHwSnapshot(
        walletId: String,
        activities: [Activity],
        transactionDetails: [BitkitCore.TransactionDetails],
        pruneMissing: Bool,
        currentTimestamp: UInt64,
        transferChannelIdsByFundingTxId: [String: String]
    ) throws -> Bool {
        let plan = try HwSnapshotMerge.plan(
            existing: storedOnchainActivities(walletId: walletId),
            incoming: activities,
            pruneMissing: pruneMissing,
            currentTimestamp: currentTimestamp,
            transferChannelIdsByFundingTxId: transferChannelIdsByFundingTxId,
            keptContacts: keptHardwareContacts
        )

        for activity in plan.toDelete {
            _ = try deleteActivityById(walletId: walletId, activityId: activity.id)
            _ = try deleteTransactionDetails(walletId: walletId, txId: activity.txId)
        }

        if !plan.toUpsert.isEmpty {
            try upsertActivities(activities: plan.toUpsert)
        }

        if !transactionDetails.isEmpty {
            try PaidOutputsRead.store(transactionDetails)
        }

        return !plan.toDelete.isEmpty
    }

    private static func storedOnchainActivities(walletId: String) throws -> [OnchainActivity] {
        try getActivities(
            walletId: walletId,
            filter: .onchain,
            txType: nil,
            tags: nil,
            search: nil,
            minDate: nil,
            maxDate: nil,
            limit: nil,
            sortDirection: nil
        ).compactMap { activity in
            guard case let .onchain(onchain) = activity else { return nil }
            return onchain
        }
    }

    /// Whether the activity, a hardware wallet's too, shows a sent transaction that pays `address`.
    func hasSentOnchain(to address: String) async throws -> Bool {
        try await ServiceQueue.background(.core) {
            try getActivities(
                walletId: nil, filter: .onchain, txType: .sent, tags: nil, search: nil, minDate: nil, maxDate: nil, limit: nil, sortDirection: nil
            ).contains { activity in
                guard case let .onchain(sent) = activity, sent.doesExist else { return false }
                if OnchainAddress.isSame(sent.address, address) {
                    return true
                }
                // A restored or watched payment's row can lack the address, which its stored transaction holds.
                let details = try BitkitCore.getTransactionDetails(walletId: sent.walletId, txId: sent.txId)
                return details?.outputs.contains { $0.scriptpubkeyAddress.map { OnchainAddress.isSame($0, address) } == true } == true
            }
        }
    }

    /// Delete every activity scoped to a watch-only hardware wallet, e.g. when the device is
    /// unpaired. The contacts kept for its payments stay, see `replaceHardwareContacts`. Returns the number of rows removed.
    @discardableResult
    func deleteByWalletId(_ walletId: String) async throws -> UInt32 {
        try await ServiceQueue.background(.core) {
            let deleted = try deleteActivitiesByWalletId(walletId: walletId)
            self.activitiesChangedSubject.send()
            self.notifyHardwareMetadataChanged(walletId: walletId)
            return deleted
        }
    }

    func closedChannels(sortDirection: SortDirection = .asc) async throws -> [ClosedChannelDetails] {
        try await ServiceQueue.background(.core) {
            try getAllClosedChannels(sortDirection: sortDirection)
        }
    }

    func upsertClosedChannelList(_ closedChannels: [ClosedChannelDetails]) async throws {
        try await ServiceQueue.background(.core) {
            try upsertClosedChannels(channels: closedChannels)
        }
    }

    func upsertClosedChannel(_ closedChannel: ClosedChannelDetails) async throws {
        try await ServiceQueue.background(.core) {
            try BitkitCore.upsertClosedChannel(channel: closedChannel)
        }
    }

    // MARK: - Payment Processing

    private func processOnchainPayment(
        _ payment: PaymentDetails,
        transactionDetails: BitkitCore.TransactionDetails? = nil
    ) async throws {
        try await withReceiptContacts(for: payment) { canAttribute in
            try await self.storeOnchainPayment(payment, transactionDetails: transactionDetails, canAttribute: canAttribute)
        }
    }

    private func storeOnchainPayment(
        _ payment: PaymentDetails,
        transactionDetails: BitkitCore.TransactionDetails?,
        canAttribute: @escaping ReceiptContactValidation
    ) async throws {
        guard case let .onchain(txid, txStatus) = payment.kind else { return }
        let paymentTimestamp = payment.latestUpdateTimestamp
        let snapshot = try await getOnchainActivityByTxId(txid: txid)
        let ldkConfirmed = if case .confirmed = txStatus {
            true
        } else {
            false
        }
        if let snapshot, (snapshot.updatedAt ?? 0) > paymentTimestamp,
           snapshot.confirmed == ldkConfirmed,
           !(snapshot.contact == nil && payment.direction == .inbound)
        {
            return
        }
        let resolvedChannelId: String? = if snapshot?.channelId == nil || snapshot?.isTransfer != true {
            await findChannelForTransaction(txid: txid, direction: payment.direction, transactionDetails: transactionDetails)
        } else {
            nil
        }
        var resolvedAddress: String?
        var resolvedContact: String?
        if payment.direction == .inbound {
            do {
                resolvedAddress = try await findReceivingAddress(
                    for: txid,
                    value: max(snapshot?.value ?? 0, payment.amountSats ?? 0),
                    transactionDetails: transactionDetails
                )
            } catch {
                Logger.error("Failed to find address for txid \(txid): \(error)", context: "CoreService.processOnchainPayment")
            }
            if snapshot?.contact == nil,
               !isContactDetached(activityId: snapshot?.id ?? payment.id, walletId: WalletScope.default)
            {
                let details: BitkitCore.TransactionDetails? = if let transactionDetails {
                    transactionDetails
                } else {
                    await fetchTransactionDetails(txid: txid)
                }
                let outputs = details?.outputs.compactMap(\.scriptpubkeyAddress) ?? []
                if details != nil {
                    resolvedContact = await privateOnchainAddressContactResolver?(resolvedAddress ?? snapshot?.address ?? "Loading...", outputs)
                }
                // Any output of the transaction may be a sent request's address, as one paying several of this wallet's.
                if resolvedContact == nil {
                    let addresses = [resolvedAddress ?? snapshot?.address].compactMap { $0 } + outputs
                    resolvedContact = Self.sentRequestPayerForAddresses(addresses)
                }
            }
        }

        try await ServiceQueue.background(.core) {
            // Look for existing activity by id first, then by txid (for migrated activities)
            var existingActivity = try getActivityById(walletId: WalletScope.default, activityId: payment.id)
            if existingActivity == nil {
                existingActivity = try BitkitCore.getActivityByTxId(walletId: WalletScope.default, txId: txid).map { .onchain($0) }
            }

            // Determine if confirmation status is changing
            let ldkConfirmed = if case .confirmed = txStatus {
                true
            } else {
                false
            }

            // Skip if existing activity has newer timestamp, unless confirmation status is changing
            if let existingActivity, case let .onchain(existing) = existingActivity {
                let existingUpdatedAt = existing.updatedAt ?? 0
                let confirmationStatusChanging = existing.confirmed != ldkConfirmed
                let needsPrivateContactAttribution = existing.contact == nil && payment.direction == .inbound

                if existingUpdatedAt > paymentTimestamp && !confirmationStatusChanging && !needsPrivateContactAttribution {
                    return
                }
            }

            // Determine confirmation status from payment's txStatus
            var blockTimestamp: UInt64?
            let isConfirmed: Bool
            if case let .onchain(_, txStatus) = payment.kind,
               case let .confirmed(_, _, bts) = txStatus
            {
                isConfirmed = true
                blockTimestamp = bts
            } else {
                isConfirmed = false
            }

            // Extract existing activity data
            let existingOnchain: OnchainActivity? = {
                if let existingActivity, case let .onchain(existing) = existingActivity {
                    return existing
                }
                return nil
            }()

            let isBoosted = existingOnchain?.isBoosted ?? false
            let boostTxIds = existingOnchain?.boostTxIds ?? []
            let isTransfer = (existingOnchain?.isTransfer ?? false) || resolvedChannelId != nil
            let channelId = existingOnchain?.channelId ?? resolvedChannelId
            let transferTxId = existingOnchain?.transferTxId
            var contact = existingOnchain?.contact ?? (canAttribute() ? resolvedContact : nil)
            if contact == nil, payment.direction == .outbound {
                contact = Self.sentPaymentContacts.contact(forPayment: txid)
            }
            let feeRate = existingOnchain?.feeRate ?? 1
            let address = resolvedAddress ?? existingOnchain?.address ?? "Loading..."
            let doesExist = existingOnchain?.doesExist ?? true
            let seenAt = existingOnchain?.seenAt

            // Preserve existing value if it's larger than what LDK reports
            let ldkValue = payment.amountSats ?? 0
            let value: UInt64 = if let existingValue = existingOnchain?.value, existingValue > ldkValue {
                existingValue
            } else {
                ldkValue
            }

            let activityId = existingOnchain?.id ?? payment.id
            if self.isContactDetached(activityId: activityId, walletId: WalletScope.default) {
                contact = nil
            }

            // Build and save the activity
            let finalDoesExist = isConfirmed ? true : doesExist

            let activityTimestamp: UInt64 = {
                let baseTimestamp = existingOnchain?.timestamp ?? paymentTimestamp

                if let bts = blockTimestamp, bts < baseTimestamp {
                    return bts
                }
                return baseTimestamp
            }()

            let onchain = OnchainActivity(
                walletId: WalletScope.default,
                id: activityId,
                txType: payment.direction == .outbound ? .sent : .received,
                txId: txid,
                value: value,
                fee: (payment.feePaidMsat ?? 0) / 1000,
                feeRate: feeRate,
                address: address,
                confirmed: isConfirmed,
                timestamp: activityTimestamp,
                isBoosted: isBoosted,
                boostTxIds: boostTxIds,
                isTransfer: isTransfer,
                doesExist: finalDoesExist,
                confirmTimestamp: blockTimestamp,
                channelId: channelId,
                transferTxId: transferTxId,
                contact: contact,
                createdAt: UInt64(payment.creationTime.timeIntervalSince1970),
                updatedAt: paymentTimestamp,
                seenAt: seenAt
            )

            try BitkitCore.upsertOnchainActivityPreservingFeeRate(activity: onchain)
            self.updateBoostTxIdsCache(for: .onchain(onchain))
            if payment.direction == .outbound {
                Self.sentPaymentContacts.forget(payment: txid)
            }
            self.activitiesChangedSubject.send()
        }
    }

    // MARK: - Onchain Event Handlers

    private func processOnchainTransaction(txid: String, details: BitkitCore.TransactionDetails, context: String) async throws {
        guard let payments = await LightningService.shared.listPayments() else {
            Logger.warn("No payments available for transaction \(txid)", context: context)
            return
        }

        guard let payment = payments.first(where: { payment in
            if case let .onchain(paymentTxid, _) = payment.kind {
                return paymentTxid == txid
            }
            return false
        }) else {
            Logger.warn(
                "Payment not found for transaction \(txid) - activity not created (see docs/ldk-onchain-activity-timing-issue.md)",
                context: context
            )
            return
        }

        try await processOnchainPayment(payment, transactionDetails: details)
    }

    func handleOnchainTransactionReceived(txid: String, details: LDKNode.TransactionDetails) async throws {
        try await withPaymentSync { [self] in
            let coreDetails = mapToCoreTransactionDetails(txid: txid, details)

            try await ServiceQueue.background(.core) {
                try PaidOutputsRead.store([coreDetails])
                try await self.processOnchainTransaction(txid: txid, details: coreDetails, context: "CoreService.handleOnchainTransactionReceived")
            }
        }
    }

    func handleOnchainTransactionConfirmed(txid: String, details: LDKNode.TransactionDetails) async throws {
        try await withPaymentSync { [self] in
            let coreDetails = mapToCoreTransactionDetails(txid: txid, details)

            try await ServiceQueue.background(.core) {
                try PaidOutputsRead.store([coreDetails])
                try await self.processOnchainTransaction(txid: txid, details: coreDetails, context: "CoreService.handleOnchainTransactionConfirmed")
            }
        }
    }

    func handleOnchainTransactionReplaced(txid: String, conflicts: [String]) async throws {
        try await withPaymentSync { [self] in
            try await ServiceQueue.background(.core) {
                // Find the activity for the replaced transaction
                let replacedActivity = try await self.getOnchainActivityByTxId(txid: txid)

                if var existing = replacedActivity {
                    Logger.info(
                        "Transaction \(txid) replaced by \(conflicts.count) conflict(s): \(conflicts.joined(separator: ", "))",
                        context: "CoreService.handleOnchainTransactionReplaced"
                    )

                    // Mark the replaced transaction as not existing
                    existing.doesExist = false
                    existing.isBoosted = false
                    existing.updatedAt = UInt64(Date().timeIntervalSince1970)
                    try await self.upsertOnchainActivityPreservingFeeRate(existing)
                    Logger.info("Marked transaction \(txid) as replaced", context: "CoreService.handleOnchainTransactionReplaced")
                } else {
                    Logger.info(
                        "Activity not found for replaced transaction \(txid) - will be created when transaction is processed",
                        context: "CoreService.handleOnchainTransactionReplaced"
                    )
                }

                // For each replacement transaction, update its boostTxIds to include the replaced txid
                for conflictTxid in conflicts {
                    // Try to get the replacement activity, or process it if it doesn't exist
                    var replacementActivity = try? await self.getOnchainActivityByTxId(txid: conflictTxid)

                    if replacementActivity == nil,
                       let payments = await LightningService.shared.listPayments(),
                       let replacementPayment = payments.first(where: { payment in
                           if case let .onchain(paymentTxid, _) = payment.kind {
                               return paymentTxid == conflictTxid
                           }
                           return false
                       })
                    {
                        Logger.info(
                            "Processing replacement transaction \(conflictTxid) that was already in payments list",
                            context: "CoreService.handleOnchainTransactionReplaced"
                        )
                        do {
                            try await self.processOnchainPayment(replacementPayment, transactionDetails: nil)
                            replacementActivity = try? await self.getOnchainActivityByTxId(txid: conflictTxid)
                        } catch {
                            Logger.error(
                                "Failed to process replacement transaction \(conflictTxid): \(error)",
                                context: "CoreService.handleOnchainTransactionReplaced"
                            )
                            continue
                        }
                    }

                    // Update the replacement transaction's boostTxIds to include the replaced txid
                    if var activity = replacementActivity,
                       !activity.boostTxIds.contains(txid)
                    {
                        activity.boostTxIds.append(txid)
                        activity.isBoosted = true
                        activity.contact = activity.contact ?? replacedActivity?.contact
                        activity.updatedAt = UInt64(Date().timeIntervalSince1970)
                        try await self.upsertOnchainActivityPreservingFeeRate(activity)

                        // Move tags from the replaced transaction
                        if let replacedActivity {
                            do {
                                let replacedTags = try await self.tags(forActivity: replacedActivity.id)
                                if !replacedTags.isEmpty {
                                    try await self.appendTags(toActivity: activity.id, replacedTags)
                                }
                            } catch {
                                Logger.error(
                                    "Failed to copy tags from replaced transaction \(txid) to replacement transaction \(conflictTxid): \(error)",
                                    context: "CoreService.handleOnchainTransactionReplaced"
                                )
                            }
                        }

                        Logger.info(
                            "Updated replacement transaction \(conflictTxid) with boostTxId \(txid)",
                            context: "CoreService.handleOnchainTransactionReplaced"
                        )
                    }
                }

                self.activitiesChangedSubject.send()
            }
        }
    }

    func handleOnchainTransactionReorged(txid: String) async throws {
        try await ServiceQueue.background(.core) {
            guard var onchain = try await self.getOnchainActivityByTxId(txid: txid) else {
                Logger.warn("Activity not found for reorged transaction \(txid)", context: "CoreService.handleOnchainTransactionReorged")
                return
            }

            onchain.confirmed = false
            onchain.confirmTimestamp = nil
            onchain.updatedAt = UInt64(Date().timeIntervalSince1970)

            try await self.upsertOnchainActivityPreservingFeeRate(onchain)
        }
    }

    func handleOnchainTransactionEvicted(txid: String) async throws {
        try await ServiceQueue.background(.core) {
            guard var onchain = try await self.getOnchainActivityByTxId(txid: txid) else {
                Logger.warn("Activity not found for evicted transaction \(txid)", context: "CoreService.handleOnchainTransactionEvicted")
                return
            }

            onchain.doesExist = false
            onchain.updatedAt = UInt64(Date().timeIntervalSince1970)

            try await self.upsertOnchainActivityPreservingFeeRate(onchain)
        }
    }

    // MARK: - Lightning Event Handlers

    /// Handle a single payment event by processing the specific payment
    func handlePaymentEvent(paymentHash: String) async throws {
        try await withPaymentSync { [self] in
            guard let payments = await LightningService.shared.listPayments() else {
                Logger.warn("No payments available for hash \(paymentHash)", context: "CoreService.handlePaymentEvent")
                return
            }

            try await ServiceQueue.background(.core) {
                if let payment = payments.first(where: { $0.id == paymentHash }) {
                    try await self.processLightningPayment(Self.withPaymentsMadeAgain([payment])[0])
                } else {
                    Logger.info("Payment not found for hash \(paymentHash) - syncing all payments", context: "CoreService.handlePaymentEvent")
                    try await self.syncLdkNodePayments(payments)
                }
            }
        }
    }

    /// The node's `payments`, with each failure whose invoice an open Paykit payment pays again as that payment: the node keeps that
    /// record until it saves the later one, and says nothing of it before.
    private static func withPaymentsMadeAgain(_ payments: [PaymentDetails]) -> [PaymentDetails] {
        guard payments.contains(where: { $0.status == .failed }) else { return payments }
        let open = paymentsMadeAgain()
        return payments.map { payment in
            guard payment.status == .failed, let again = open[payment.id.lowercased()],
                  again.earlierRecordMs == payment.latestUpdateTimestamp * 1000
            else { return payment }
            var shown = payment
            shown.status = .pending
            shown.amountMsat = again.msats ?? payment.amountMsat
            shown.latestUpdateTimestamp = again.createdAtMs / 1000
            return shown
        }
    }

    /// Records a Lightning payment the channel-free rail sent or received the way an LDK payment is recorded, so it keeps
    /// its Paykit contact and seen state across syncs. A USDT send passes Orchestra's record of its delivery.
    func recordChannelFreeRailPayment(_ payment: PaymentDetails, crossChain: CrossChainTransfer? = nil) async throws {
        try await ServiceQueue.background(.core) {
            try await self.processLightningPayment(payment, rail: .channelFree, crossChain: crossChain)
        }
    }

    /// Contacts of Lightning sends, by payment hash, kept from before the payment goes out until its activity is saved,
    /// so a send recorded after the app was killed mid-payment still names its contact.
    nonisolated(unsafe) static var sentPaymentContacts = SentPaymentContacts(defaults: .standard)
    /// How a sent Lightning payment shows when it is a Paykit payment's Pubky Swap hold payment; nil for others. Set at launch.
    nonisolated(unsafe) static var swapHoldActivity: (LightningActivity) -> LightningActivity? = { _ in nil }
    /// The note of the payment request this wallet sent with the invoice of a payment hash, which a received payment of
    /// it shows; nil for others. Set at launch.
    nonisolated(unsafe) static var sentRequestNote: (String) -> String? = { _ in nil }
    /// The note of the payment request this wallet paid with the invoice of a payment hash, which the payment sent shows;
    /// nil for others. Set at launch.
    nonisolated(unsafe) static var paidRequestNote: (String) -> String? = { _ in nil }

    /// An open Paykit payment of an invoice whose earlier failure the node recorded at `earlierRecordMs`.
    struct PaymentMadeAgain {
        let earlierRecordMs: UInt64
        let msats: UInt64?
        let createdAtMs: UInt64
        /// Who it pays, which its row shows while it is open; nil in one an older version began.
        let contact: String?
    }

    /// The open Paykit payments that pay an invoice again whose earlier failure the node may still have on record, by lowercase payment
    /// hash. Set at launch.
    nonisolated(unsafe) static var paymentsMadeAgain: () -> [String: PaymentMadeAgain] = { [:] }
    /// The payer of the payment request this wallet sent with the invoice of a payment hash, which a received payment of it
    /// shows as its contact; nil for others. Set at launch.
    nonisolated(unsafe) static var sentRequestPayer: (String) -> String? = { _ in nil }
    /// The payer of the payment requests this wallet sent with the on-chain addresses one transaction pays, which it shows
    /// as its contact; nil for others and for requests of more than one payer. Set at launch.
    nonisolated(unsafe) static var sentRequestPayerForAddresses: ([String]) -> String? = { _ in nil }

    /// Whether a Lightning activity keeps its status against an update: a settled payment stays settled, and a failure
    /// from the rail that didn't carry the latest attempt is stale.
    static func keepsLightningStatus(existing: BitkitCore.PaymentState, update: BitkitCore.PaymentState, isStaleRailFailure: Bool) -> Bool {
        if existing == .succeeded, update != .succeeded {
            return true
        }
        return update == .failed && existing != .failed && isStaleRailFailure
    }

    /// Whether a USDT send from Spending keeps its settled status against a pending update, so an older view read
    /// before the settle never lands over it. A Lightning payment may retry after a failure, so this holds only for
    /// USDT sends, whose invoice is the recipient's payment URI.
    static func keepsUsdtSendStatus(existing: BitkitCore.PaymentState, update: BitkitCore.PaymentState, invoice: String) -> Bool {
        existing != .pending && update == .pending && invoice.lowercased().hasPrefix("ethereum:")
    }

    /// `existing` with the fee `payment` brings, nil where it brings none that is missing: Spark can report a send before it
    /// knows its fee, and the stored payment then shows what it would for this one with no fee.
    static func addingMissingFee(of payment: PaymentDetails, to existing: LightningActivity) -> LightningActivity? {
        // Attempts to pay one invoice share their activity, and only one of them settles. A USDT send has its own, which
        // Spark reports as pending until the delivery, or for good where that can't be read.
        let isUsdtSend = existing.invoice.lowercased().hasPrefix("ethereum:")
        let isSameAttempt = isUsdtSend
            ? existing.status != .failed && payment.status != .failed
            : existing.status == .succeeded && payment.status == .succeeded
        let feeSats = (payment.feePaidMsat ?? 0) / 1000
        guard isSameAttempt, existing.txType == .sent, payment.direction == .outbound, feeSats > 0 else { return nil }
        var reported = existing
        (reported.value, reported.fee) = (payment.amountSats ?? 0, 0)
        // A swap's hold payment shows the delivered amount, and the swap's cost as its fee.
        guard [reported, swapHoldActivity(reported)].contains(where: { $0?.value == existing.value && $0?.fee == existing.fee ?? 0 })
        else { return nil }
        reported.fee = feeSats
        let shown = swapHoldActivity(reported) ?? reported
        var updated = existing
        (updated.value, updated.fee) = (shown.value, shown.fee)
        return updated
    }

    /// The cross-chain record to keep on an activity written with `update`: the stored one when there is no update or
    /// the update is an older open read of a settled order, else the update, keeping the stored source key, and for the
    /// same settled order the delivered amount and transaction, it lacks.
    static func storedCrossChain(_ update: CrossChainTransfer?, over existing: CrossChainTransfer?) -> CrossChainTransfer? {
        guard var update else { return existing }
        guard let existing else { return update }
        let isOpen: (CrossChainTransferStatus) -> Bool = { $0 == .pending || $0 == .refundNeeded }
        if existing.orderId == update.orderId, !isOpen(existing.status), isOpen(update.status) {
            return existing
        }
        update.sourcePubkey = update.sourcePubkey ?? existing.sourcePubkey
        if existing.orderId == update.orderId, !isOpen(existing.status) {
            update.deliveredAmount = update.deliveredAmount ?? existing.deliveredAmount
            update.txHash = update.txHash ?? existing.txHash
        }
        return update
    }

    /// Saves a Lightning payment's activity. An update without a cross-chain record keeps the one stored, so a USDT
    /// send's delivery stays on its row.
    private func processLightningPayment(
        _ payment: PaymentDetails,
        rail: LightningPaymentRail = .ldk,
        crossChain: CrossChainTransfer? = nil
    ) async throws {
        try await withReceiptContacts(for: payment) { canAttribute in
            try await self.storeLightningPayment(payment, rail: rail, crossChain: crossChain, canAttribute: canAttribute)
        }
    }

    /// Stores only the fee an older report of a sent payment brings. The row is read and written in one step, so whatever
    /// changed on it since the report was read stays.
    private func storeMissingFee(of payment: PaymentDetails) async throws {
        try await ServiceQueue.background(.core) {
            guard case let .lightning(existing)? = try getActivityById(walletId: WalletScope.default, activityId: payment.id),
                  let updated = Self.addingMissingFee(of: payment, to: existing)
            else { return }
            try updateActivity(activityId: payment.id, activity: .lightning(updated))
            self.activitiesChangedSubject.send()
        }
    }

    private func storeLightningPayment(
        _ payment: PaymentDetails,
        rail: LightningPaymentRail,
        crossChain: CrossChainTransfer?,
        canAttribute: @escaping ReceiptContactValidation
    ) async throws {
        guard case let .bolt11(_, preimage, _, description, bolt11) = payment.kind else { return }

        // Skip pending inbound payments - just means they created an invoice
        guard !(payment.status == .pending && payment.direction == .inbound) else { return }

        let paymentTimestamp = UInt64(payment.latestUpdateTimestamp)
        let existingActivity = try getActivityById(walletId: WalletScope.default, activityId: payment.id)
        let existingLightning: LightningActivity? = if let existingActivity, case let .lightning(ln) = existingActivity {
            ln
        } else {
            nil
        }

        let state: BitkitCore.PaymentState = switch payment.status {
        case .failed: .failed
        case .pending: .pending
        case .succeeded: .succeeded
        }

        if let existing = existingLightning,
           Self.keepsLightningStatus(
               existing: existing.status,
               update: state,
               isStaleRailFailure: LightningService.shared.isStaleFailure(paymentHash: payment.id, from: rail)
           )
        {
            return
        }

        // The row of the earlier failure can have no contact, and the payment's end, which gives it one, is still to come.
        let openContact = payment.status == .pending && payment.direction == .outbound && existingLightning?.contact == nil
            && !isContactDetached(activityId: payment.id, walletId: WalletScope.default)
            ? Self.paymentsMadeAgain()[payment.id.lowercased()]?.contact : nil

        // Skip if existing activity has newer timestamp, unless payment status or a USDT send's delivery is changing
        if let existing = existingLightning, let existingUpdatedAt = existing.updatedAt {
            let statusChanging = existing.status != state
            // Seeing a row moves its `updatedAt` past Spark's payment time, so an order turning to refund-needed would
            // otherwise never reach the stored record.
            let crossChainChanging = Self.storedCrossChain(crossChain, over: existing.crossChain) != existing.crossChain
            let needsPrivateContactAttribution = existing.contact == nil && payment.direction == .inbound || openContact != nil
            // Spark dates each attempt at its start: of two failed attempts, the later one's amount, fee and time stay.
            let isRailFailureOverFailure = rail == .channelFree && state == .failed && existing.status == .failed
            if isRailFailureOverFailure, existing.timestamp > paymentTimestamp {
                return
            }
            let isLaterRailFailure = isRailFailureOverFailure && paymentTimestamp > existing.timestamp
            if existingUpdatedAt > paymentTimestamp && !statusChanging && !crossChainChanging && !needsPrivateContactAttribution &&
                !isLaterRailFailure
            {
                try await storeMissingFee(of: payment)
                return
            }
        }

        let contact = if let existingContact = existingLightning?.contact {
            existingContact
        } else if payment.direction == .outbound, let sentContact = Self.sentPaymentContacts.contact(forPayment: payment.id) {
            sentContact
        } else if let openContact {
            openContact
        } else {
            await privatePaykitContactPublicKey(
                forReceivedInvoicePaymentHash: payment.id,
                direction: payment.direction
            )
        }

        let message = Self.rowMessage(description ?? "", existing: existingLightning) {
            Self.requestMessage(description ?? "", paymentHash: payment.id, direction: payment.direction)
        }
        var ln = LightningActivity(
            walletId: WalletScope.default,
            id: payment.id,
            txType: payment.direction == .outbound ? .sent : .received,
            status: state,
            value: UInt64(payment.amountSats ?? 0),
            fee: (payment.feePaidMsat ?? 0) / 1000,
            invoice: bolt11 ?? "No invoice",
            message: message,
            timestamp: paymentTimestamp,
            preimage: preimage,
            contact: contact,
            createdAt: paymentTimestamp,
            updatedAt: paymentTimestamp,
            seenAt: existingLightning?.seenAt
        )
        ln.crossChain = Self.storedCrossChain(crossChain, over: existingLightning?.crossChain)
        if payment.direction == .outbound, let shown = Self.swapHoldActivity(ln) {
            ln = shown
        }

        try await ServiceQueue.background(.core) {
            let latestActivity = try getActivityById(walletId: ln.walletId, activityId: payment.id)
            guard let latestActivity else {
                var inserted = ln
                if !canAttribute() || self.isContactDetached(activityId: payment.id, walletId: ln.walletId) {
                    inserted.contact = nil
                }
                try upsertActivity(activity: .lightning(inserted))
                self.updateBoostTxIdsCache(for: .lightning(inserted))
                self.activitiesChangedSubject.send()
                return
            }
            // Checked on this serial write, as the reads before it can interleave with another write.
            if case let .lightning(latest) = latestActivity,
               Self.keepsUsdtSendStatus(existing: latest.status, update: ln.status, invoice: ln.invoice)
            {
                return
            }
            var updated = ln
            if case let .lightning(latest) = latestActivity {
                updated.crossChain = Self.storedCrossChain(crossChain, over: latest.crossChain)
                if Self.takesStoredNote(latest.message, over: updated.message) {
                    updated.message = latest.message
                }
            }
            if existingLightning?.contact == nil, !canAttribute() {
                updated.contact = nil
            }
            if case let .lightning(latest) = latestActivity, latest.contact != existingLightning?.contact {
                updated.contact = latest.contact
            }
            if self.isContactDetached(activityId: payment.id, walletId: ln.walletId) {
                updated.contact = nil
            }
            try updateActivity(activityId: payment.id, activity: .lightning(updated))
            self.activitiesChangedSubject.send()
        }
        if payment.direction == .outbound, ln.contact != nil, payment.status != .pending {
            Self.sentPaymentContacts.forget(payment: payment.id)
        }
    }

    private func privatePaykitContactPublicKey(forReceivedInvoicePaymentHash paymentHash: String, direction: PaymentDirection) async -> String? {
        guard direction == .inbound, !isContactDetached(activityId: paymentHash, walletId: WalletScope.default) else { return nil }
        if let payer = Self.sentRequestPayer(paymentHash) {
            return payer
        }
        return await privateInvoiceContactResolver?(paymentHash)
    }

    /// Sync all LDK node payments to activities
    /// Use for initial wallet load, manual refresh, or after operations that create new payments.
    /// Events handle individual payment updates, so this should not be called on every event.
    func syncLdkNodePayments(_ payments: [PaymentDetails]) async throws {
        try await withPaymentSync { [self] in
            try await ServiceQueue.background(.core) {
                var addedCount = 0
                var updatedCount = 0
                var latestCaughtError: Error?
                var storedInboundOnchainPayment = false

                for payment in Self.withPaymentsMadeAgain(payments) {
                    if case let .onchain(txid, _) = payment.kind {
                        do {
                            // By txid too, as processOnchainPayment finds a migrated activity stored under another id.
                            let hadExistingActivity = try getActivityById(walletId: WalletScope.default, activityId: payment.id) != nil
                                || BitkitCore.getActivityByTxId(walletId: WalletScope.default, txId: txid) != nil
                            try await self.processOnchainPayment(payment, transactionDetails: nil)
                            if hadExistingActivity {
                                updatedCount += 1
                            } else {
                                addedCount += 1
                                storedInboundOnchainPayment = storedInboundOnchainPayment || payment.direction == .inbound
                            }
                        } catch {
                            Logger.error("Error processing onchain payment \(txid): \(error)", context: "CoreService.syncLdkNodePayments")
                            latestCaughtError = error
                        }
                    } else if case .bolt11 = payment.kind {
                        do {
                            let hadExistingActivity = try getActivityById(walletId: WalletScope.default, activityId: payment.id) != nil
                            try await self.processLightningPayment(payment)
                            if hadExistingActivity {
                                updatedCount += 1
                            } else {
                                addedCount += 1
                            }
                        } catch {
                            Logger.error("Error processing lightning payment \(payment.id): \(error)", context: "CoreService.syncLdkNodePayments")
                            latestCaughtError = error
                        }
                    }
                }

                if storedInboundOnchainPayment, let hook = self.onchainActivitiesSynced.withLock({ $0 }) {
                    await hook()
                }

                // If any of the inserts failed, we want to throw the error up
                if let error = latestCaughtError {
                    throw error
                }

                Logger.info("Synced LDK payments - Added: \(addedCount) - Updated: \(updatedCount)", context: "CoreService")
                self.activitiesChangedSubject.send()
            }
        }
    }

    /// Marks replacement transactions (with originalTxId in boostTxIds) as doesExist = false when original confirms
    /// Finds the channel ID associated with a transaction based on its direction
    private func findChannelForTransaction(
        txid: String,
        direction: PaymentDirection,
        transactionDetails: BitkitCore.TransactionDetails? = nil
    ) async -> String? {
        if let channelLookup {
            return await channelLookup(txid, direction, transactionDetails)
        }
        switch direction {
        case .inbound:
            // Check if this transaction is a channel close by checking if it spends a closed channel's funding UTXO
            return await findClosedChannelForTransaction(txid: txid, transactionDetails: transactionDetails)
        case .outbound:
            // Check if this transaction is a channel open by checking if it's the funding transaction for an open channel
            return await findOpenChannelForTransaction(txid: txid)
        }
    }

    /// Check if a transaction spends a closed channel's funding UTXO or is a force close sweep
    private func findClosedChannelForTransaction(txid: String, transactionDetails: BitkitCore.TransactionDetails? = nil) async -> String? {
        do {
            // First, check if this txid is a known sweep transaction using LDK's pending sweep balances
            let pendingSweeps = await MainActor.run { LightningService.shared.balances?.pendingBalancesFromChannelClosures }
            if let pendingSweeps {
                for sweepBalance in pendingSweeps {
                    switch sweepBalance {
                    case let .broadcastAwaitingConfirmation(channelId, _, latestSpendingTxid, _):
                        if latestSpendingTxid.description == txid, let channelId {
                            return channelId.description
                        }
                    case let .awaitingThresholdConfirmations(channelId, latestSpendingTxid, _, _, _):
                        if latestSpendingTxid.description == txid, let channelId {
                            return channelId.description
                        }
                    case .pendingBroadcast:
                        // No txid yet, skip
                        break
                    }
                }
            }

            let closedChannels = try BackgroundTime.during("findClosedChannelForTransaction") {
                try getAllClosedChannels(sortDirection: .desc)
            }
            guard !closedChannels.isEmpty else { return nil }

            let details = if let provided = transactionDetails {
                provided
            } else {
                await fetchTransactionDetails(txid: txid)
            }
            guard let details else {
                Logger.warn("Transaction details not available for \(txid)", context: "CoreService.findClosedChannelForTransaction")
                return nil
            }

            // Check if any input spends a closed channel's funding UTXO (commitment transaction)
            for input in details.inputs {
                let inputTxid = input.txid
                let inputVout = Int(input.vout)

                if let matchingChannel = closedChannels.first(where: { channel in
                    channel.fundingTxoTxid == inputTxid && channel.fundingTxoIndex == UInt32(inputVout)
                }) {
                    return matchingChannel.channelId
                }
            }
        } catch {
            Logger.warn(
                "Failed to check if transaction \(txid) spends closed channel funding UTXO: \(error)",
                context: "CoreService.findClosedChannelForTransaction"
            )
        }

        return nil
    }

    /// Check if a transaction is the funding transaction for an open channel
    private func findOpenChannelForTransaction(txid: String) async -> String? {
        let channels = await MainActor.run { LightningService.shared.channels }
        guard let channels, !channels.isEmpty else {
            return nil
        }

        // First, check if the transaction matches any channel's funding transaction directly
        if let channel = channels.first(where: { $0.fundingTxo?.txid.description == txid }) {
            return channel.channelId.description
        }

        // If no direct match, check Blocktank orders for payment transactions
        do {
            let orders = try await coreService.blocktank.orders()

            // Find order with matching payment transaction
            guard let order = orders.first(where: { order in
                order.payment?.onchain?.transactions.contains { $0.txId == txid } ?? false
            }) else {
                return nil
            }

            // Find channel that matches this order's channel funding transaction
            guard let orderChannel = order.channel else {
                return nil
            }

            if let channel = channels.first(where: { channel in
                channel.fundingTxo?.txid.description == orderChannel.fundingTx.id
            }) {
                return channel.channelId.description
            }
        } catch {
            Logger.warn(
                "Failed to fetch Blocktank orders: \(error)",
                context: "CoreService.findOpenChannelForTransaction"
            )
        }

        return nil
    }

    /// Check pre-activity metadata for addresses in the transaction
    private func findAddressInPreActivityMetadata(details: BitkitCore.TransactionDetails, value: UInt64) async -> String? {
        for output in details.outputs {
            guard let address = output.scriptpubkeyAddress else { continue }
            if let metadata = try? await getPreActivityMetadata(searchKey: address, searchByAddress: true),
               metadata.isReceive
            {
                return address
            }
        }

        return nil
    }

    /// Find the receiving address for an onchain transaction
    private func findReceivingAddress(
        for txid: String,
        value: UInt64,
        transactionDetails: BitkitCore.TransactionDetails? = nil
    ) async throws -> String? {
        let details = if let provided = transactionDetails {
            provided
        } else {
            await fetchTransactionDetails(txid: txid)
        }
        guard let details else {
            Logger.warn("Transaction details not available for \(txid)", context: "CoreService.findReceivingAddress")
            return nil
        }

        if let address = await findAddressInPreActivityMetadata(details: details, value: value) {
            return address
        }

        let currentWalletAddress = UserDefaults.standard.string(forKey: "onchainAddress") ?? ""
        let selectedAddressType = LDKNode.AddressType.fromStorage(UserDefaults.standard.string(forKey: "selectedAddressType"))

        return try await addressSearchCoordinator.runAddressSearch(
            details: details,
            value: value,
            currentWalletAddress: currentWalletAddress,
            selectedAddressType: selectedAddressType
        )
    }

    func getActivity(id: String, walletId: String = WalletScope.default) async throws -> Activity? {
        try await ServiceQueue.background(.core) {
            try getActivityById(walletId: walletId, activityId: id)
        }
    }

    func getOnchainActivityByTxId(txid: String, walletId: String = WalletScope.default) async throws -> OnchainActivity? {
        try await ServiceQueue.background(.core) {
            try BitkitCore.getActivityByTxId(walletId: walletId, txId: txid)
        }
    }

    /// Checks if an on-chain activity exists for a given txid (e.g., a sweep tx has been synced)
    func hasOnchainActivityForTxid(txid: String) async -> Bool {
        await (try? getOnchainActivityByTxId(txid: txid)) != nil
    }

    /// Received and still existing only: the channel's funding send carries the same channel ID, and a receipt that left
    /// the mempool, such as a cooperative close a force close replaced, never reaches Savings.
    func hasOnchainActivityForChannel(channelId: String) async -> Bool {
        guard let activities = try? await get(filter: .onchain, limit: 50, sortDirection: .desc) else {
            return false
        }
        return activities.contains { activity in
            if case let .onchain(onchain) = activity {
                return onchain.channelId == channelId && onchain.txType == .received && onchain.doesExist
            }
            return false
        }
    }

    /// Fetch activities. `walletId` defaults to the normal Bitkit wallet; pass `nil` to query
    /// every wallet globally (Bitkit + watch-only hardware wallets) for the merged Home / All
    /// Activity lists.
    func get(
        filter: ActivityFilter? = nil,
        txType: PaymentType? = nil,
        tags: [String]? = nil,
        search: String? = nil,
        minDate: UInt64? = nil,
        maxDate: UInt64? = nil,
        limit: UInt32? = nil,
        sortDirection: SortDirection? = nil,
        walletId: String? = WalletScope.default
    ) async throws -> [Activity] {
        try await ServiceQueue.background(.core) {
            try getActivities(
                walletId: walletId,
                filter: filter,
                txType: txType,
                tags: tags,
                search: search,
                minDate: minDate,
                maxDate: maxDate,
                limit: limit,
                sortDirection: sortDirection
            )
        }
    }

    func get(contact publicKey: String, sortDirection: SortDirection = .desc) async throws -> [Activity] {
        let normalizedKey = PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
        // TODO: push contact filtering into BitkitCore once the activity store exposes it.
        // walletId nil → global. Contacts can be assigned to hardware activities, so scoping this to
        // the default wallet would let the assignment succeed and then hide the row it was made on.
        let matches = try await get(filter: .all, sortDirection: sortDirection, walletId: nil)
            .filter { activity in
                switch activity {
                case let .lightning(lightning):
                    return PubkyPublicKeyFormat.matches(lightning.contact, normalizedKey)
                case let .onchain(onchain):
                    return PubkyPublicKeyFormat.matches(onchain.contact, normalizedKey)
                }
            }

        // Boost chains never cross wallets, so each wallet is checked against its own cached set —
        // one shared set would test a hardware row against the normal wallet's boost ids. Resolved
        // after contact filtering so only the wallets that actually matched are warmed.
        var txIdsInBoostTxIdsByWallet: [String: Set<String>] = [:]
        for walletId in Set(matches.map(ActivityScope.walletId(of:))) {
            txIdsInBoostTxIdsByWallet[walletId] = await getTxIdsInBoostTxIds(walletId: walletId)
        }

        return matches.filter {
            !isReplacedSentTransaction($0, txIdsInBoostTxIds: txIdsInBoostTxIdsByWallet[ActivityScope.walletId(of: $0)] ?? [])
        }
    }

    private func isReplacedSentTransaction(_ activity: Activity, txIdsInBoostTxIds: Set<String>) -> Bool {
        guard case let .onchain(onchain) = activity else { return false }
        return !onchain.doesExist && onchain.txType == .sent && txIdsInBoostTxIds.contains(onchain.txId)
    }

    /// Marks the stored Lightning send `id` failed while it is still pending, read, checked and written in one core-queue
    /// operation, so a change saved meanwhile isn't overwritten. Returns the send's status after it, nil when none is stored.
    @discardableResult
    func failPendingLightningSend(id: String) async throws -> PaymentState? {
        try await ServiceQueue.background(.core) {
            guard case let .lightning(activity) = try getActivityById(walletId: WalletScope.default, activityId: id),
                  activity.txType == .sent
            else { return nil }
            guard activity.status == .pending else { return activity.status }
            var failed = activity
            failed.status = .failed
            try updateActivity(activityId: id, activity: .lightning(failed))
            self.activitiesChangedSubject.send()
            return .failed
        }
    }

    func update(id: String, activity: Activity) async throws {
        try await ServiceQueue.background(.core) {
            try updateActivity(activityId: id, activity: activity)
            self.updateBoostTxIdsCache(for: activity)
            self.activitiesChangedSubject.send()
        }
    }

    /// A Lightning payment's message: the invoice's description, else the note of the payment request this wallet sent
    /// with that invoice for a received payment, or paid with it for a sent one, which a note too long for an invoice's
    /// description reaches only this way.
    static func requestMessage(
        _ description: String,
        paymentHash: String,
        direction: LDKNode.PaymentDirection,
        sentRequestNote: (String) -> String? = { ActivityService.sentRequestNote($0) },
        paidRequestNote: (String) -> String? = { ActivityService.paidRequestNote($0) }
    ) -> String {
        guard description.isEmpty || isDescriptionHash(description),
              let note = direction == .inbound ? sentRequestNote(paymentHash) : paidRequestNote(paymentHash)
        else { return description }
        return note
    }

    /// The message of a Lightning payment's row, `requestMessage` unless the row has a note already. That note, one from a
    /// request this wallet sent or another device's, stays once its source is gone. An invoice that isn't paid yet can be sent
    /// again for something else, whose note then replaces it.
    static func rowMessage(_ description: String, existing: LightningActivity?, requestMessage: () -> String) -> String {
        guard let existing, takesStoredNote(existing.message, over: description) else { return requestMessage() }
        guard existing.status != .succeeded else { return existing.message }
        let message = requestMessage()
        return takesStoredNote(existing.message, over: message) ? existing.message : message
    }

    /// A stored note replaces only an empty message or the description hash LDK reports as a description-hash invoice's
    /// message, so an invoice's own description is kept, and a stored note that is itself such a hash is no note.
    static func takesStoredNote(_ note: String, over message: String) -> Bool {
        !note.isEmpty && !isDescriptionHash(note) && (message.isEmpty || isDescriptionHash(message))
    }

    private static func isDescriptionHash(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// Stores `note`, a payment note another device on the same wallet backed up, on the Lightning activity `id` as
    /// `takesStoredNote` allows. The row is read and written in one core-queue step, so a payment sync never
    /// has its status written over from an older read. Returns whether the note was stored.
    func setStoredNoteIfEmpty(id: String, walletId: String, note: String) async throws -> Bool {
        try await ServiceQueue.background(.core) {
            guard case var .lightning(current) = try getActivityById(walletId: walletId, activityId: id),
                  Self.takesStoredNote(note, over: current.message)
            else { return false }
            current.message = note
            try updateActivity(activityId: id, activity: .lightning(current))
            self.activitiesChangedSubject.send()
            return true
        }
    }

    /// Gives an activity the contact another device backed up for it, unless it has one or the user removed it here.
    func setStoredContactIfMissing(_ contact: String, id: String, walletId: String) async throws -> Bool {
        try await ServiceQueue.background(.core) {
            guard let current = try getActivityById(walletId: walletId, activityId: id),
                  !self.isContactDetached(activityId: id, walletId: walletId)
            else { return false }
            switch current {
            case var .lightning(lightning) where lightning.contact == nil:
                lightning.contact = contact
                try updateActivity(activityId: id, activity: .lightning(lightning))
            case var .onchain(onchain) where onchain.contact == nil:
                onchain.contact = contact
                try updateActivity(activityId: id, activity: .onchain(onchain))
            default:
                return false
            }
            self.activitiesChangedSubject.send()
            return true
        }
    }

    /// The Lightning activity `local` with the settled USDT delivery another device backed up in `stored`, or nil when
    /// `stored` settles nothing `local` still holds open: a USDT send from Spending whose delivery here is pending, or
    /// missing, takes the stored settled delivery, its status, delivered amount and transaction, and never the reverse;
    /// one settled here takes the stored status and the delivered amount or transaction it lacks.
    static func settledUsdtDelivery(stored: LightningActivity, over local: LightningActivity) -> LightningActivity? {
        guard local.txType == .sent, local.invoice.lowercased().hasPrefix("ethereum:"), let delivery = stored.crossChain,
              !isOpenDelivery(delivery.status)
        else { return nil }
        if let own = local.crossChain, own.orderId != delivery.orderId {
            return nil
        }
        var merged = local
        if let own = local.crossChain, !isOpenDelivery(own.status) {
            merged.crossChain = storedCrossChain(own, over: delivery)
        } else {
            merged.crossChain = storedCrossChain(delivery, over: local.crossChain)
        }
        if keepsUsdtSendStatus(existing: stored.status, update: local.status, invoice: local.invoice) {
            merged.status = stored.status
        }
        return merged == local ? nil : merged
    }

    private static func isOpenDelivery(_ status: CrossChainTransferStatus) -> Bool {
        status == .pending || status == .refundNeeded
    }

    /// Stores on the Lightning activity `stored.id` the settled USDT delivery another device backed up, as
    /// `settledUsdtDelivery` allows. The row is read and written in one core-queue step, so a payment sync never has its
    /// status written over from an older read. Returns whether the delivery was stored.
    func setStoredSettledUsdtDelivery(_ stored: LightningActivity) async throws -> Bool {
        try await ServiceQueue.background(.core) {
            guard case let .lightning(current) = try getActivityById(walletId: stored.walletId, activityId: stored.id),
                  let merged = Self.settledUsdtDelivery(stored: stored, over: current)
            else { return false }
            try updateActivity(activityId: stored.id, activity: .lightning(merged))
            self.activitiesChangedSubject.send()
            return true
        }
    }

    func upsert(_ activity: Activity) async throws {
        try await ServiceQueue.background(.core) {
            try upsertActivity(activity: activity)
            self.updateBoostTxIdsCache(for: activity)
            self.activitiesChangedSubject.send()
        }
    }

    func upsertOnchainActivityPreservingFeeRate(_ onchain: OnchainActivity) async throws {
        try await ServiceQueue.background(.core) {
            try BitkitCore.upsertOnchainActivityPreservingFeeRate(activity: onchain)
            self.updateBoostTxIdsCache(for: .onchain(onchain))
            self.activitiesChangedSubject.send()
        }
    }

    private func recordRbfBoost(originalActivityId: String, replacementTxid: String, feeRate: UInt32) async throws {
        try await ServiceQueue.background(.core) {
            try BitkitCore.recordRbfBoost(
                walletId: WalletScope.default, originalActivityId: originalActivityId,
                replacementTxId: replacementTxid, feeRate: UInt64(feeRate)
            )
            self.metadataChangedSubject.send()
            self.activitiesChangedSubject.send()
        }
    }

    /// Create sent onchain activity from send result so it appears immediately; LDK events update it later (e.g. confirmation).
    ///
    /// `walletId` scopes the row: a transfer funded from a watch-only hardware wallet is written
    /// under that wallet's id, so the merged activity list shows one hardware-owned transfer row
    /// rather than a main-wallet row plus a hardware duplicate.
    @discardableResult
    func createSentOnchainActivityFromSendResult(
        txid: String,
        address: String,
        amount: UInt64,
        fee: UInt64,
        feeRate: UInt32,
        isTransfer: Bool = false,
        contact: String? = nil,
        walletId: String = WalletScope.default,
        feeIsExact: Bool = false,
        preserveExistingContact: Bool = false
    ) async -> Bool {
        do {
            return try await ServiceQueue.background(.core) {
                // A payment Paykit reported paid before its activity was written left its payee.
                let contact = contact ?? Self.sentPaymentContacts.contact(forPayment: txid)
                let normalizedContact = contact.map { PubkyPublicKeyFormat.normalized($0) ?? $0 }
                if let existing = try? BitkitCore.getActivityByTxId(walletId: walletId, txId: txid) {
                    var updated = existing
                    if feeIsExact {
                        updated.fee = fee
                        updated.feeRate = UInt64(feeRate)
                    }
                    if isTransfer {
                        updated.isTransfer = true
                    }
                    let preserveContact = preserveExistingContact && existing.txType == .sent
                        && (existing.contact != nil || self.isContactDetached(activityId: existing.id, walletId: existing.walletId))
                    if let normalizedContact, !preserveContact {
                        updated.contact = normalizedContact
                    }
                    if updated != existing {
                        try updateActivity(activityId: existing.id, activity: .onchain(updated))
                        self.activitiesChangedSubject.send()
                    }
                    Logger.debug("Activity already exists for txid \(txid), skipping immediate creation", context: "ActivityService")
                    return true
                }
                let now = UInt64(Date().timeIntervalSince1970)
                let onchain = OnchainActivity(
                    walletId: walletId,
                    id: txid,
                    txType: .sent,
                    txId: txid,
                    value: amount,
                    fee: fee,
                    feeRate: UInt64(feeRate),
                    address: address,
                    confirmed: false,
                    timestamp: now,
                    isBoosted: false,
                    boostTxIds: [],
                    isTransfer: isTransfer,
                    doesExist: true,
                    confirmTimestamp: nil,
                    channelId: nil,
                    transferTxId: nil,
                    contact: normalizedContact,
                    createdAt: now,
                    updatedAt: now,
                    seenAt: now
                )
                try upsertActivity(activity: .onchain(onchain))
                self.updateBoostTxIdsCache(for: .onchain(onchain))
                Self.sentPaymentContacts.forget(payment: txid)
                self.activitiesChangedSubject.send()
                Logger.info("Created sent onchain activity for txid \(txid) from send result", context: "ActivityService")
                return true
            }
        } catch {
            Logger.error("Failed to create sent onchain activity for txid \(txid): \(error)", context: "ActivityService")
            return false
        }
    }

    /// Atomically mark the on-chain activity for `txId` as a transfer associated with `channelId`,
    /// in a single core-queue transaction so a concurrent watcher sync can't clobber it. No-op when
    /// no matching activity exists or it is already correctly tagged.
    ///
    /// The funding transaction can live under the normal wallet or, when it was signed on a
    /// hardware wallet, under that device's wallet id, so every scope is searched.
    func markOnchainActivityAsTransfer(txId: String, channelId: String) async {
        do {
            try await ServiceQueue.background(.core) {
                guard let existing = try Self.findOnchainActivityAcrossWallets(txId: txId) else { return }
                if existing.isTransfer, existing.channelId == channelId {
                    return
                }
                var updated = existing
                updated.isTransfer = true
                updated.channelId = channelId
                try updateActivity(activityId: existing.id, activity: .onchain(updated))
                self.activitiesChangedSubject.send()
                Logger.debug("Marked activity \(existing.id) as transfer for channel \(channelId)", context: "ActivityService")
            }
        } catch {
            Logger.error("Failed to mark activity as transfer for \(txId): \(error)", context: "ActivityService")
        }
    }

    /// Marks a sent on-chain activity the node doesn't watch, such as a Spark withdrawal to a contact, as confirmed once
    /// its sender reports it complete.
    func markOnchainActivityAsConfirmed(txId: String) async {
        do {
            try await ServiceQueue.background(.core) {
                guard let existing = try BitkitCore.getActivityByTxId(walletId: WalletScope.default, txId: txId),
                      !existing.confirmed
                else { return }
                var updated = existing
                updated.confirmed = true
                try updateActivity(activityId: existing.id, activity: .onchain(updated))
                self.activitiesChangedSubject.send()
            }
        } catch {
            Logger.error("Failed to mark activity as confirmed for \(txId): \(error)", context: "ActivityService")
        }
    }

    /// Marks the on-chain activity for `txId` as a transfer between Savings and Spending that has no channel,
    /// such as a Spark deposit or withdrawal. No-op until the activity exists or once it is marked.
    func markOnchainActivityAsTransfer(txId: String) async {
        do {
            try await ServiceQueue.background(.core) {
                guard let existing = try BitkitCore.getActivityByTxId(walletId: WalletScope.default, txId: txId),
                      !existing.isTransfer
                else { return }
                var updated = existing
                updated.isTransfer = true
                try updateActivity(activityId: existing.id, activity: .onchain(updated))
                self.activitiesChangedSubject.send()
            }
        } catch {
            Logger.error("Failed to mark activity as transfer for \(txId): \(error)", context: "ActivityService")
        }
    }

    /// Resolve the on-chain activity for `txId`, preferring the row that most likely represents the
    /// transfer: one already flagged as a transfer, then a hardware-wallet send (the hardware
    /// funding path), then whatever else matches.
    private static func findOnchainActivityAcrossWallets(txId: String) throws -> OnchainActivity? {
        let defaultMatch = try? BitkitCore.getActivityByTxId(walletId: WalletScope.default, txId: txId)
        // The normal wallet sorts first in the preference order below, so a row it already flags as
        // a transfer is the answer. Skip the cross-wallet scan, which has to read every stored
        // activity in every wallet — core exposes no wallet-id enumeration. This is the common
        // path: the normal transfer flow writes the row through
        // `createSentOnchainActivityFromSendResult(isTransfer: true)` before this runs.
        if let defaultMatch, defaultMatch.isTransfer {
            return defaultMatch
        }

        var matches: [OnchainActivity] = []
        if let defaultMatch {
            matches.append(defaultMatch)
        }
        matches += try storedWalletIds().subtracting([WalletScope.default]).sorted()
            .compactMap { try? BitkitCore.getActivityByTxId(walletId: $0, txId: txId) }

        return matches.first { $0.isTransfer }
            ?? matches.first { $0.walletId != WalletScope.default && $0.txType == .sent }
            ?? matches.first
    }

    private static func storedWalletIds() throws -> Set<String> {
        let activities = try getActivities(
            walletId: nil,
            filter: .all,
            txType: nil,
            tags: nil,
            search: nil,
            minDate: nil,
            maxDate: nil,
            limit: nil,
            sortDirection: nil
        )
        return Set(activities.map(ActivityScope.walletId(of:)))
    }

    /// Sets the contact of an activity, or removes it for nil. With `onlyIfNone`, for a contact the user didn't choose, one
    /// the activity has stays, and one the user removed stays away.
    func setContact(
        _ publicKey: String?,
        forActivity id: String,
        walletId: String = WalletScope.default,
        onlyIfNone: Bool = false
    ) async throws {
        let normalizedContact = publicKey.map { PubkyPublicKeyFormat.normalized($0) ?? $0 }

        try await ServiceQueue.background(.core) {
            guard let activity = try getActivityById(walletId: walletId, activityId: id) ?? (try? BitkitCore.getActivityByTxId(
                walletId: walletId,
                txId: id
            )).map(Activity.onchain) else {
                throw AppError(message: "Activity not found", debugMessage: "Activity with ID \(id) not found")
            }

            let activityId = ActivityScope.id(of: activity)
            if onlyIfNone {
                let current = switch activity {
                case let .lightning(lightning): lightning.contact
                case let .onchain(onchain): onchain.contact
                }
                guard !self.isContactDetached(activityId: activityId, walletId: walletId),
                      current == nil || PubkyPublicKeyFormat.matches(current, normalizedContact)
                else { return }
            } else {
                self.setContactDetached(normalizedContact == nil, activityId: activityId, walletId: walletId)
            }
            switch activity {
            case var .lightning(lightning):
                guard lightning.contact != normalizedContact else { return }
                lightning.contact = normalizedContact
                lightning.updatedAt = UInt64(Date().timeIntervalSince1970)
                try updateActivity(activityId: lightning.id, activity: .lightning(lightning))
                self.activitiesChangedSubject.send()

            case var .onchain(onchain):
                let contactChanged = onchain.contact != normalizedContact
                if contactChanged {
                    onchain.contact = normalizedContact
                    onchain.updatedAt = UInt64(Date().timeIntervalSince1970)
                    try updateActivity(activityId: onchain.id, activity: .onchain(onchain))
                }

                let replacementContactChanged = try self.updateReplacementContactIfNeeded(
                    for: onchain,
                    normalizedContact: normalizedContact,
                    walletId: walletId,
                    onlyIfNone: onlyIfNone
                )
                // The contact kept for the payment follows, or it would come back once the payment is stored anew.
                let key = "\(walletId):\(onchain.id)"
                if Self.keptHardwareContacts[key] != nil {
                    Self.keptHardwareContacts[key] = normalizedContact
                }
                if contactChanged || replacementContactChanged {
                    self.activitiesChangedSubject.send()
                    self.notifyHardwareMetadataChanged(walletId: walletId)
                }
            }
        }
    }

    private func updateReplacementContactIfNeeded(
        for activity: OnchainActivity,
        normalizedContact: String?,
        walletId: String,
        onlyIfNone: Bool
    ) throws -> Bool {
        guard !activity.doesExist, activity.txType == .sent else { return false }

        let activities = try getActivities(
            walletId: walletId,
            filter: .onchain,
            txType: nil,
            tags: nil,
            search: nil,
            minDate: nil,
            maxDate: nil,
            limit: nil,
            sortDirection: nil
        )
        var didUpdate = false
        for case var .onchain(replacement) in activities where replacement.boostTxIds.contains(activity.txId) {
            guard replacement.contact != normalizedContact else { continue }
            if onlyIfNone, replacement.contact != nil || isContactDetached(activityId: replacement.id, walletId: walletId) {
                continue
            }
            replacement.contact = normalizedContact
            replacement.updatedAt = UInt64(Date().timeIntervalSince1970)
            try updateActivity(activityId: replacement.id, activity: .onchain(replacement))
            didUpdate = true
        }
        return didUpdate
    }

    func delete(id: String, walletId: String = WalletScope.default) async throws -> Bool {
        try await ServiceQueue.background(.core) {
            // Rebuild cache if deleting an onchain activity with boostTxIds
            let activity = try? getActivityById(walletId: walletId, activityId: id)
            if let activity, case let .onchain(onchain) = activity, !onchain.boostTxIds.isEmpty {
                await self.refreshBoostTxIdsCache(walletId: walletId)
            }

            let result = try deleteActivityById(walletId: walletId, activityId: id)
            self.activitiesChangedSubject.send()
            self.notifyHardwareMetadataChanged(walletId: walletId)
            return result
        }
    }

    // MARK: - Tag Methods

    func appendTags(toActivity id: String, _ tags: [String], walletId: String = WalletScope.default) async throws {
        try await ServiceQueue.background(.core) {
            try addTags(walletId: walletId, activityId: id, tags: tags)
            self.activitiesChangedSubject.send()
            self.notifyHardwareMetadataChanged(walletId: walletId)
        }
    }

    func dropTags(fromActivity id: String, _ tags: [String], walletId: String = WalletScope.default) async throws {
        try await ServiceQueue.background(.core) {
            try removeTags(walletId: walletId, activityId: id, tags: tags)
            self.activitiesChangedSubject.send()
            self.notifyHardwareMetadataChanged(walletId: walletId)
        }
    }

    /// Hardware wallet tags and contacts ride in the metadata backup rather than the activity one, so a
    /// change to them has to mark that envelope stale. Default-wallet ones are carried by the activity
    /// backup, which `activitiesChangedSubject` already covers.
    private func notifyHardwareMetadataChanged(walletId: String) {
        guard walletId != WalletScope.default else { return }
        metadataChangedSubject.send()
    }

    func tags(forActivity id: String, walletId: String = WalletScope.default) async throws -> [String] {
        try await ServiceQueue.background(.core) {
            try getTags(walletId: walletId, activityId: id)
        }
    }

    func allPossibleTags() async throws -> [String] {
        try await ServiceQueue.background(.core) {
            try getAllUniqueTags()
        }
    }

    /// Tags for the normal Bitkit wallet only. Watch-only hardware wallets are re-derived from the
    /// device on pairing, so their activities are left out of the backup payload — and a tag whose
    /// activity is missing would fail core's foreign key on restore. Their tags travel in the
    /// metadata backup instead, see `tagMetadataSnapshot`.
    func getAllActivitiesTags() async throws -> [ActivityTags] {
        try await ServiceQueue.background(.core) {
            try BitkitCore.getAllActivitiesTags().filter { $0.walletId == WalletScope.default }
        }
    }

    /// The main wallet's activities, their tags and the closed channels in one core-queue step, so a payment stored in
    /// between can't leave the backup a tag for an activity it lacks, which would fail restoring every tag.
    func activityBackupSnapshot() async throws -> (activities: [Activity], tags: [ActivityTags], closedChannels: [ClosedChannelDetails]) {
        try await ServiceQueue.background(.core) {
            let activities = try getActivities(
                walletId: WalletScope.default,
                filter: nil,
                txType: nil,
                tags: nil,
                search: nil,
                minDate: nil,
                maxDate: nil,
                limit: nil,
                sortDirection: nil
            )
            let tags = try BitkitCore.getAllActivitiesTags().filter { $0.walletId == WalletScope.default }
            return try (activities, tags, getAllClosedChannels(sortDirection: .asc))
        }
    }

    /// The hardware tags, shaped as `PreActivityMetadata` for the metadata backup (see `HwActivityTagBackup` for why they
    /// cannot ride the activity backup), and the stored tag rows, read in one core-queue block so a hardware snapshot
    /// that moves a row onto its activity lands before or after both reads, never between them.
    func tagMetadataSnapshot() async throws -> (hardware: [BitkitCore.PreActivityMetadata], stored: [BitkitCore.PreActivityMetadata]) {
        try await ServiceQueue.background(.core) {
            try (Self.hardwareTagsAsPreActivityMetadata(), BitkitCore.getAllPreActivityMetadata())
        }
    }

    private static func hardwareTagsAsPreActivityMetadata() throws -> [BitkitCore.PreActivityMetadata] {
        // The wrapper above is filtered to the default wallet; this needs its inverse, and
        // calling the wrapper from here would re-enter the core queue.
        let hardwareTags = try BitkitCore.getAllActivitiesTags().filter { $0.walletId != WalletScope.default }
        guard !hardwareTags.isEmpty else { return [] }

        let activities = try Set(hardwareTags.map(\.walletId)).sorted().flatMap { walletId in
            try storedOnchainActivities(walletId: walletId)
        }

        return HwActivityTagBackup.preActivityMetadata(activities: activities, tags: hardwareTags)
    }

    /// The slice of the metadata backup's tag data that belongs to `walletId`, built the same way the
    /// envelope builds it so a caller can preserve a wallet's tags across a deletion.
    ///
    /// Both sources are needed: core drops a wallet's stored `PreActivityMetadata` along with its
    /// activities, and those rows are not covered by the rendered set, which only shapes tags that
    /// already reached an activity.
    func tagMetadata(forWallet walletId: String) async throws -> [BitkitCore.PreActivityMetadata] {
        try await ServiceQueue.background(.core) { () throws -> [BitkitCore.PreActivityMetadata] in
            let stored = try BitkitCore.getAllPreActivityMetadata().filter { $0.walletId == walletId }
            let hardwareTags = try BitkitCore.getAllActivitiesTags().filter { $0.walletId == walletId }
            let rendered = try hardwareTags.isEmpty
                ? []
                : HwActivityTagBackup.preActivityMetadata(
                    activities: Self.storedOnchainActivities(walletId: walletId),
                    tags: hardwareTags
                )

            // Rendered first, matching the envelope build and for the same reason: a stored row can
            // outlive the activity it was meant for and hold tags the user has since edited, and
            // keeping a wallet's tags means keeping what the user currently sees.
            return HwActivityTagBackup.deduplicated(rendered + stored)
        }
    }

    func upsertTags(_ activityTags: [ActivityTags]) async throws {
        try await ServiceQueue.background(.core) {
            try BitkitCore.upsertTags(activityTags: activityTags)
        }
    }

    // MARK: - Pre-Activity Metadata Methods

    func addPreActivityMetadata(
        _ preActivityMetadata: BitkitCore.PreActivityMetadata, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws {
        try await ServiceQueue.background(.core) {
            guard isCurrent() else { return }
            try BitkitCore.addPreActivityMetadata(preActivityMetadata: preActivityMetadata)
            self.metadataChangedSubject.send()
        }
    }

    /// Keeps `metadata` for its payment and answers what was kept before, without waiting for the queue, as a payment's last
    /// step before it goes out can't.
    func replacePreActivityMetadata(_ metadata: BitkitCore.PreActivityMetadata) throws -> BitkitCore.PreActivityMetadata? {
        let earlier = try BackgroundTime.during("replacePreActivityMetadata") {
            let earlier = try BitkitCore.getPreActivityMetadata(
                walletId: metadata.walletId, searchKey: metadata.paymentId, searchByAddress: false
            )
            try BitkitCore.addPreActivityMetadata(preActivityMetadata: metadata)
            return earlier
        }
        metadataChangedSubject.send()
        return earlier
    }

    func mutateReceiveMetadataTags(
        paymentId: String?, address: String, mutation: ReceiveTagMutation, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws {
        try await ServiceQueue.background(.core) {
            guard isCurrent() else { return }
            var metadata: BitkitCore.PreActivityMetadata?
            if let paymentId, !paymentId.isEmpty {
                metadata = try BitkitCore.getPreActivityMetadata(walletId: WalletScope.default, searchKey: paymentId, searchByAddress: false)
            }
            if metadata == nil, !address.isEmpty {
                metadata = try BitkitCore.getPreActivityMetadata(walletId: WalletScope.default, searchKey: address, searchByAddress: true)
            }
            guard let metadata else { throw AppError(
                message: "Receive metadata not available",
                debugMessage: "No metadata for the committed receive invoice or address"
            ) }
            guard isCurrent() else { return }
            switch mutation {
            case let .add(tags):
                try BitkitCore.addPreActivityMetadataTags(walletId: WalletScope.default, paymentId: metadata.paymentId, tags: tags)
            case let .remove(tags):
                try BitkitCore.removePreActivityMetadataTags(walletId: WalletScope.default, paymentId: metadata.paymentId, tags: tags)
            case .reset:
                try BitkitCore.resetPreActivityMetadataTags(walletId: WalletScope.default, paymentId: metadata.paymentId)
            }
            self.metadataChangedSubject.send()
        }
    }

    func addPreActivityMetadataTags(paymentId: String, tags: [String]) async throws {
        try await ServiceQueue.background(.core) {
            try BitkitCore.addPreActivityMetadataTags(walletId: WalletScope.default, paymentId: paymentId, tags: tags)
            self.metadataChangedSubject.send()
        }
    }

    func removePreActivityMetadataTags(paymentId: String, tags: [String]) async throws {
        try await ServiceQueue.background(.core) {
            try BitkitCore.removePreActivityMetadataTags(walletId: WalletScope.default, paymentId: paymentId, tags: tags)
            self.metadataChangedSubject.send()
        }
    }

    func getPreActivityMetadata(searchKey: String, searchByAddress: Bool = false) async throws -> BitkitCore.PreActivityMetadata? {
        try await ServiceQueue.background(.core) {
            try BitkitCore.getPreActivityMetadata(walletId: WalletScope.default, searchKey: searchKey, searchByAddress: searchByAddress)
        }
    }

    func deletePreActivityMetadata(paymentId: String) async throws {
        try await ServiceQueue.background(.core) {
            try BitkitCore.deletePreActivityMetadata(walletId: WalletScope.default, paymentId: paymentId)
            self.metadataChangedSubject.send()
        }
    }

    // MARK: - Pre-Activity Metadata Methods (for backup service)

    func upsertPreActivityMetadata(_ preActivityMetadata: [BitkitCore.PreActivityMetadata]) async throws {
        try await ServiceQueue.background(.core) {
            try BitkitCore.upsertPreActivityMetadata(preActivityMetadata: preActivityMetadata)
            // Rows written back after a hardware wallet's delete cascade have to reach the next
            // envelope; a restore's own upsert is inert here, since `shouldSkipBackup` gates it.
            self.metadataChangedSubject.send()
        }
    }

    /// Moves every pre-activity metadata row of `fromWalletId` onto `toWalletId` in one core-queue step. A payment the
    /// target wallet already holds gets the tags on its activity, as Core does when a payment arrives; a row the target
    /// holds for the same payment gets them added. Hardware wallet rows are kept per payment, never per address.
    func movePreActivityMetadata(fromWalletId: String, toWalletId: String) async throws {
        try await ServiceQueue.background(.core) {
            let all = try BitkitCore.getAllPreActivityMetadata()
            let moving = all.filter { $0.walletId == fromWalletId }
            guard fromWalletId != toWalletId, !moving.isEmpty else { return }
            let target = all.filter { $0.walletId == toWalletId }
            let byPaymentId = Dictionary(target.map { ($0.paymentId, $0) }) { first, _ in first }
            var rows: [String: BitkitCore.PreActivityMetadata] = [:]
            var tagged = false
            // Tags already put onto activities are announced even when a later write fails.
            defer {
                if tagged {
                    self.activitiesChangedSubject.send()
                }
            }
            for var row in moving {
                row.tags = row.tags.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                var activityId = try [row.paymentId, row.paymentHash].compactMap { $0 }
                    .first { try getActivityById(walletId: toWalletId, activityId: $0) != nil }
                if activityId == nil, let txId = row.txId {
                    activityId = try BitkitCore.getActivityByTxId(walletId: toWalletId, txId: txId)?.id
                }
                if let activityId {
                    let own = try getTags(walletId: toWalletId, activityId: activityId)
                    let added = row.tags.filter { !own.contains($0) }
                    if !added.isEmpty {
                        try addTags(walletId: toWalletId, activityId: activityId, tags: added)
                        tagged = true
                    }
                    continue
                }
                var base = rows[row.paymentId] ?? byPaymentId[row.paymentId] ?? row
                base.walletId = toWalletId
                base.tags += row.tags.filter { !base.tags.contains($0) }
                rows[base.paymentId] = base
            }
            if !rows.isEmpty {
                try BitkitCore.upsertPreActivityMetadata(preActivityMetadata: Array(rows.values))
            }
            for row in moving {
                try BitkitCore.deletePreActivityMetadata(walletId: fromWalletId, paymentId: row.paymentId)
            }
            self.metadataChangedSubject.send()
        }
    }

    /// Puts each main-wallet row's tags onto the activity that already holds its payment, matched by payment id, payment hash
    /// or transaction id, and a receive row by its address when exactly one on-chain receipt is there. A full restore
    /// stores activities before these rows, and Core takes a receive's row only when its activity is first stored, so a
    /// tag held only in the metadata copy would otherwise never reach it. A matched receive's row goes, as Core drops it;
    /// a send's row stays for the send check until the next sync takes it.
    func copyPreActivityTagsToActivities(_ rows: [BitkitCore.PreActivityMetadata]) async throws {
        try await ServiceQueue.background(.core) {
            var applied = false
            var removed = false
            defer {
                if applied {
                    self.activitiesChangedSubject.send()
                }
                if removed {
                    self.metadataChangedSubject.send()
                }
            }
            var receipts: [OnchainActivity]?
            for row in rows where row.walletId == WalletScope.default {
                var activityId = try [row.paymentId, row.paymentHash].compactMap { $0 }
                    .first { try getActivityById(walletId: row.walletId, activityId: $0) != nil }
                if activityId == nil, let txId = row.txId {
                    activityId = try BitkitCore.getActivityByTxId(walletId: row.walletId, txId: txId)?.id
                }
                if activityId == nil, row.isReceive {
                    if receipts == nil {
                        receipts = try Self.onchainReceipts()
                    }
                    activityId = Self.onlyReceiptAt(row, in: receipts ?? [])
                }
                guard let activityId else { continue }
                let own = try getTags(walletId: row.walletId, activityId: activityId)
                let added = row.tags.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !own.contains($0) }
                if !added.isEmpty {
                    try addTags(walletId: row.walletId, activityId: activityId, tags: added)
                    applied = true
                }
                if row.isReceive {
                    try BitkitCore.deletePreActivityMetadata(walletId: row.walletId, paymentId: row.paymentId)
                    removed = true
                }
            }
        }
    }

    /// The main wallet's on-chain receipts that still exist. Call on the core queue.
    private static func onchainReceipts() throws -> [OnchainActivity] {
        try getActivities(
            walletId: WalletScope.default, filter: .onchain, txType: .received, tags: nil, search: nil,
            minDate: nil, maxDate: nil, limit: nil, sortDirection: nil
        ).compactMap { activity in
            guard case let .onchain(onchain) = activity, onchain.doesExist else { return nil }
            return onchain
        }
    }

    /// The id of the only main-wallet receipt at a receive row's address, as Core matches a row by its address; with two
    /// receipts at the address the row's payment is unknown. A receipt dated well before the row paid an earlier request
    /// at a reused address, so it is no match. A receipt's time can be its block's, a little before the row, hence the
    /// slack, and Android writes a row's time in milliseconds.
    static func onlyReceiptAt(_ row: BitkitCore.PreActivityMetadata, in receipts: [OnchainActivity]) -> String? {
        guard row.walletId == WalletScope.default, let address = row.address, !address.isEmpty else { return nil }
        let rowSeconds = row.createdAt > 100_000_000_000 ? row.createdAt / 1000 : row.createdAt
        let earliest = rowSeconds > receiptTimeSlack ? rowSeconds - receiptTimeSlack : 0
        let matches = receipts.filter { $0.address == address && $0.timestamp >= earliest }
        return matches.count == 1 ? matches[0].id : nil
    }

    private static let receiptTimeSlack: UInt64 = 2 * 60 * 60

    func getAllPreActivityMetadata() async throws -> [BitkitCore.PreActivityMetadata] {
        try await ServiceQueue.background(.core) {
            try BitkitCore.getAllPreActivityMetadata()
        }
    }

    /// Reads every pre-activity metadata row, writes the rows `merge` builds from them, and returns whether it changed a
    /// row, all in one core-queue step, so a tag added here meanwhile is never written over from an older read.
    /// `merge` gets `applyToActivity`, which puts a row's tags onto the activity that already holds its payment, as Core
    /// does when the payment arrives, and returns whether there was one.
    func mergePreActivityMetadata(
        _ merge: @escaping (
            [BitkitCore.PreActivityMetadata],
            (BitkitCore.PreActivityMetadata) throws -> Bool
        ) throws -> [BitkitCore.PreActivityMetadata]
    ) async throws -> Bool {
        try await ServiceQueue.background(.core) {
            var receipts: [OnchainActivity]?
            var applied = false
            // Tags already put onto activities are announced even when a later write fails.
            defer {
                if applied {
                    self.activitiesChangedSubject.send()
                }
            }
            // Lookup errors throw like a failed write, so the merge fails and runs again instead of re-adding the row.
            let activityId = { (row: BitkitCore.PreActivityMetadata) throws -> String? in
                if let id = try [row.paymentId, row.paymentHash].compactMap({ $0 })
                    .first(where: { try getActivityById(walletId: row.walletId, activityId: $0) != nil })
                {
                    return id
                }
                if let txId = row.txId, let onchain = try BitkitCore.getActivityByTxId(walletId: row.walletId, txId: txId) {
                    return onchain.id
                }
                guard row.isReceive else { return nil }
                if receipts == nil {
                    receipts = try Self.onchainReceipts()
                }
                return Self.onlyReceiptAt(row, in: receipts ?? [])
            }
            // Hardware wallet tags travel as rows for activities both devices hold, so only default-wallet rows count.
            let applyToActivity = { (row: BitkitCore.PreActivityMetadata) throws -> Bool in
                guard row.walletId == WalletScope.default, let id = try activityId(row) else { return false }
                let own = try getTags(walletId: row.walletId, activityId: id)
                let added = row.tags.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !own.contains($0) }
                guard !added.isEmpty else { return true }
                // A failed write throws and fails the whole merge, so the stored copy is merged again later.
                try addTags(walletId: row.walletId, activityId: id, tags: added)
                applied = true
                return true
            }
            let changed = try merge(BitkitCore.getAllPreActivityMetadata(), applyToActivity)
            if !changed.isEmpty {
                try BitkitCore.upsertPreActivityMetadata(preActivityMetadata: changed)
                self.metadataChangedSubject.send()
            }
            // Main-wallet tags put onto an activity travel in the activity backup, so only changed rows count here.
            return !changed.isEmpty
        }
    }

    func boostOnchainTransaction(activityId: String, feeRate: UInt32) async throws -> String {
        return try await ServiceQueue.background(.core) {
            // Get the existing activity
            guard let existingActivity = try getActivityById(walletId: WalletScope.default, activityId: activityId) else {
                throw AppError(message: "Activity not found", debugMessage: "Activity with ID \(activityId) not found")
            }

            // Only onchain activities can be boosted
            guard case var .onchain(onchainActivity) = existingActivity else {
                throw AppError(message: "Only onchain activities can be boosted", debugMessage: "Activity \(activityId) is not an onchain activity")
            }

            let txid: String

            if onchainActivity.txType == .received {
                Logger.info("Executing CPFP boost for incoming transaction", context: "CoreService.boostOnchainTransaction")
                Logger.debug("Parent transaction ID: \(onchainActivity.txId)", context: "CoreService.boostOnchainTransaction")

                // Use CPFP for incoming transactions
                txid = try await LightningService.shared.accelerateByCpfp(
                    txid: onchainActivity.txId,
                    satsPerVbyte: feeRate
                )

                Logger.info("CPFP transaction created successfully: \(txid)", context: "CoreService.boostOnchainTransaction")

                // For CPFP, mark the original activity as boosted (parent transaction still exists)
                onchainActivity.isBoosted = true
                onchainActivity.boostTxIds.append(txid)
                try await self.update(id: activityId, activity: .onchain(onchainActivity))
                Logger.info("Successfully marked activity \(activityId) as boosted via CPFP", context: "CoreService.boostOnchainTransaction")
            } else {
                Logger.info("Executing RBF boost for outgoing transaction", context: "CoreService.boostOnchainTransaction")
                Logger.debug("Original transaction ID: \(onchainActivity.txId)", context: "CoreService.boostOnchainTransaction")

                // Use RBF for outgoing transactions
                txid = try await self.bumpFeeByRbf(onchainActivity.txId, feeRate)

                Logger.info("RBF transaction created successfully: \(txid)", context: "CoreService.boostOnchainTransaction")

                // The replacement is already broadcast, so a failed record must not report the boost as failed.
                do {
                    try await self.recordRbfBoost(originalActivityId: activityId, replacementTxid: txid, feeRate: feeRate)
                    Logger.info(
                        "Successfully marked activity \(activityId) as replaced by fee",
                        context: "CoreService.boostOnchainTransaction"
                    )
                } catch {
                    Logger.warn(
                        "Failed to record RBF boost of activity \(activityId) for broadcast replacement \(txid): \(error)",
                        context: "CoreService.boostOnchainTransaction"
                    )
                }
            }

            return txid
        }
    }

    func generateRandomTestData() async throws {
        let testDataSets = generateTestDataSets()

        try await ServiceQueue.background(.core) {
            var activityId = 0

            for (periodName, baseTimestamp, activities) in testDataSets {
                Logger.info("Generating \(periodName) test data with \(activities.count) activities", context: "CoreService")

                for template in activities {
                    let timestamp = baseTimestamp + UInt64.random(in: 0 ... 3600) // Add some randomness within the day
                    let id = "test-\(periodName.lowercased())-\(template.type.rawValue)-\(activityId)"

                    let activity: Activity = switch template.type {
                    case .lightning:
                        .lightning(
                            LightningActivity(
                                walletId: WalletScope.default,
                                id: id,
                                txType: template.txType,
                                status: template.status,
                                value: template.value,
                                fee: UInt64.random(in: 1 ... 1000),
                                invoice: "lnbc\(template.value)",
                                message: template.message,
                                timestamp: timestamp,
                                preimage: template.status == .succeeded ? "preimage\(activityId)" : nil,
                                contact: nil,
                                createdAt: timestamp,
                                updatedAt: timestamp,
                                seenAt: nil
                            )
                        )
                    case .onchain:
                        .onchain(
                            OnchainActivity(
                                walletId: WalletScope.default,
                                id: id,
                                txType: template.txType,
                                txId: String(repeating: "a", count: 64),
                                value: template.value,
                                fee: UInt64.random(in: 100 ... 200),
                                feeRate: UInt64.random(in: 1 ... 5),
                                address: "bc1...\(activityId)",
                                confirmed: template.confirmed ?? false,
                                timestamp: timestamp,
                                isBoosted: template.isBoosted ?? false,
                                boostTxIds: template.boostTxIds,
                                isTransfer: template.isTransfer ?? false,
                                doesExist: true,
                                confirmTimestamp: template.confirmed == true ? timestamp + 3600 : nil,
                                channelId: nil,
                                transferTxId: nil,
                                contact: nil,
                                createdAt: timestamp,
                                updatedAt: timestamp,
                                seenAt: nil
                            )
                        )
                    }

                    // Insert activity
                    try insertActivity(activity: activity)

                    // Add tags
                    if !template.tags.isEmpty {
                        try await self.appendTags(toActivity: id, template.tags)
                    }

                    activityId += 1
                }
            }

            Logger.info("Generated \(activityId) test activities across all time periods", context: "CoreService")
            self.activitiesChangedSubject.send()
        }
    }
}

// MARK: - Boost history cache

/// Coalesces cold boost-history reads per wallet without holding a lock across an await.
/// Synchronous mutations also use this lock because they run inside the core service queue.
final class BoostTxIdsCache: @unchecked Sendable {
    enum LoadResult: Sendable {
        case loaded(Set<String>)
        case invalidated
    }

    enum Read: Sendable {
        case cached(Set<String>)
        case loading(Task<LoadResult, Never>)
    }

    private struct Flight {
        let id: UUID
        let task: Task<LoadResult, Never>
    }

    private struct Entry {
        var value: Set<String>?
        var flight: Flight?
        var pendingTxIds: Set<String> = []
    }

    private let entries = OSAllocatedUnfairLock(initialState: [String: Entry]())

    func get(walletId: String, forceRefresh: Bool = false, load: @escaping @Sendable () async -> Set<String>?) async -> Set<String> {
        var nextRead = read(walletId: walletId, forceRefresh: forceRefresh, load: load)
        while true {
            switch nextRead {
            case let .cached(value):
                return value
            case let .loading(task):
                switch await task.value {
                case let .loaded(value): return value
                case .invalidated: nextRead = read(walletId: walletId, load: load)
                }
            }
        }
    }

    func read(walletId: String, forceRefresh: Bool = false, load: @escaping @Sendable () async -> Set<String>?) -> Read {
        entries.withLock { entries in
            if !forceRefresh {
                if let flight = entries[walletId]?.flight {
                    return .loading(flight.task)
                }
                if let value = entries[walletId]?.value {
                    return .cached(value)
                }
            }

            let id = UUID()
            let task = Task {
                let value = await load()
                return self.complete(value, walletId: walletId, flightId: id)
            }
            // Preserve the last successful value only for refresh failures; invalidation removes it entirely.
            entries[walletId] = Entry(value: entries[walletId]?.value, flight: Flight(id: id, task: task))
            return .loading(task)
        }
    }

    func merge(_ txIds: [String], walletId: String) {
        entries.withLock { entries in
            // A cold cache must not be seeded with a partial, single-activity snapshot.
            guard var entry = entries[walletId] else { return }
            if entry.value != nil {
                entry.value?.formUnion(txIds)
            }
            if entry.flight != nil {
                entry.pendingTxIds.formUnion(txIds)
            }
            entries[walletId] = entry
        }
    }

    func invalidate(walletId: String) {
        entries.withLock { $0[walletId] = nil }
    }

    func invalidateAll() {
        entries.withLock { $0.removeAll() }
    }

    private func complete(_ value: Set<String>?, walletId: String, flightId: UUID) -> LoadResult {
        entries.withLock { entries in
            guard let entry = entries[walletId], entry.flight?.id == flightId else { return .invalidated }
            guard let value else {
                entries[walletId] = entry.value.map { Entry(value: $0) }
                return .loaded(entry.value ?? [])
            }
            let mergedValue = value.union(entry.pendingTxIds)
            entries[walletId] = Entry(value: mergedValue)
            return .loaded(mergedValue)
        }
    }
}

// MARK: - Address search (actor for single-flight concurrency)

actor AddressSearchCoordinator {
    private var isSearching = false
    private var waitQueue: [CheckedContinuation<Void, Never>] = []
    private let defaults: UserDefaults
    private let listAccounts: @Sendable () async throws -> [LDKNode.OnchainWalletAccount]
    private let deriveAddresses: @Sendable (LDKNode.OnchainWalletAccount, LDKNode.KeychainKind, UInt32, UInt32) async throws
        -> [LightningService.AddressDerivationInfo]

    init(
        defaults: UserDefaults = .standard,
        listAccounts: @escaping @Sendable () async throws -> [LDKNode.OnchainWalletAccount] = {
            try await LightningService.shared.listOnchainWalletAccounts()
        },
        deriveAddresses: @escaping @Sendable (LDKNode.OnchainWalletAccount, LDKNode.KeychainKind, UInt32, UInt32) async throws
            -> [LightningService.AddressDerivationInfo] = {
                account, keychain, startIndex, count in
                try await LightningService.shared.addressInfosForType(
                    account.addressType, keychain: keychain, startIndex: startIndex, count: count, accountIndex: account.accountIndex
                )
            }
    ) {
        self.defaults = defaults
        self.listAccounts = listAccounts
        self.deriveAddresses = deriveAddresses
    }

    /// Runs the batch address search at most one at a time. Enqueues if a search is already in progress.
    func runAddressSearch(
        details: BitkitCore.TransactionDetails,
        value: UInt64,
        currentWalletAddress: String,
        selectedAddressType: LDKNode.AddressType
    ) async throws -> String? {
        if isSearching {
            await withCheckedContinuation { waitQueue.append($0) }
        }
        isSearching = true
        defer {
            isSearching = false
            if !waitQueue.isEmpty {
                waitQueue.removeFirst().resume()
            }
        }
        return try await searchReceivingAddress(
            details: details, value: value,
            currentWalletAddress: currentWalletAddress,
            selectedAddressType: selectedAddressType
        )
    }

    private func searchReceivingAddress(
        details: BitkitCore.TransactionDetails,
        value: UInt64,
        currentWalletAddress: String,
        selectedAddressType: LDKNode.AddressType
    ) async throws -> String? {
        let batchSize: UInt32 = 200
        let searchWindow: UInt32 = 1000

        func matchesTransaction(_ address: String) -> Bool {
            details.outputs.contains { $0.scriptpubkeyAddress == address }
        }

        func findMatch(in addresses: [LightningService.AddressDerivationInfo]) -> LightningService.AddressDerivationInfo? {
            if let exact = details.outputs.first(where: { $0.value == value }),
               let match = addresses.first(where: { $0.address == exact.scriptpubkeyAddress })
            {
                return match
            }
            return addresses.first { matchesTransaction($0.address) }
        }

        if !currentWalletAddress.isEmpty, matchesTransaction(currentWalletAddress) {
            return currentWalletAddress
        }

        let addressTypesToSearch = LDKNode.AddressType.prioritized(selected: selectedAddressType)

        let keychains: [(isChange: Bool, keychain: LDKNode.KeychainKind)] = [
            (false, .external),
            (true, .internal),
        ]
        var primaryAccounts = addressTypesToSearch.map { LDKNode.OnchainWalletAccount(addressType: $0, accountIndex: 0) }
        let companionAccounts: [LDKNode.OnchainWalletAccount]
        do {
            let accounts = try await listAccounts()
            primaryAccounts = primaryAccounts.filter { primary in
                accounts.contains { $0.accountIndex == 0 && $0.addressType == primary.addressType }
            }
            companionAccounts = accounts.filter { $0.accountIndex > 0 }.sorted {
                ($0.accountIndex, $0.addressType.stringValue) < ($1.accountIndex, $1.addressType.stringValue)
            }
        } catch {
            Logger.warn("Failed to list wallet accounts for address search: \(error)", context: "CoreService.AddressSearch")
            companionAccounts = []
        }
        // Preserve account-zero priority, including its change addresses, before searching companion accounts.
        let searches = [primaryAccounts, companionAccounts].flatMap { accounts in
            keychains.flatMap { isChange, keychain in
                accounts.map { (account: $0, isChange: isChange, keychain: keychain) }
            }
        }

        for (account, isChange, keychain) in searches {
            let addressType = account.addressType
            let baseKey = isChange
                ? "addressSearch_lastUsedChangeIndex_\(addressType.stringValue)"
                : "addressSearch_lastUsedReceiveIndex_\(addressType.stringValue)"
            let key = account.accountIndex == 0 ? baseKey : "\(baseKey)_account\(account.accountIndex)"
            let lastUsed: UInt32? = (defaults.object(forKey: key) as? Int).flatMap {
                guard $0 >= 0, $0 <= Int(UInt32.max) else { return nil }
                return UInt32($0)
            }
            // Include the address exactly searchWindow indexes after the last match.
            let endIndex = lastUsed.map { $0 > UInt32.max - searchWindow - 1 ? UInt32.max : $0 + searchWindow + 1 } ?? searchWindow

            var index: UInt32 = 0
            var currentAddressBatch: UInt32?
            while index < endIndex {
                let count = min(batchSize, endIndex - index)
                let addresses: [LightningService.AddressDerivationInfo]
                do {
                    addresses = try await deriveAddresses(account, keychain, index, count)
                } catch {
                    Logger.warn(
                        "Skipping \(addressType.stringValue) account \(account.accountIndex) " +
                            "\(isChange ? "change" : "receive") address search batch \(index): \(error)",
                        context: "CoreService.AddressSearch"
                    )
                    break
                }

                if !currentWalletAddress.isEmpty, currentAddressBatch == nil, addresses.contains(where: { $0.address == currentWalletAddress }) {
                    currentAddressBatch = index
                }
                if let match = findMatch(in: addresses) {
                    defaults.set(Int(match.index), forKey: key)
                    return match.address
                }
                if let found = currentAddressBatch {
                    let stopIndex = found > UInt32.max - batchSize ? UInt32.max : found + batchSize
                    if index >= stopIndex {
                        break
                    }
                }
                index += count
            }
        }
        return nil
    }
}

// MARK: - Test Data Generation (Development Only)

private struct ActivityTemplate {
    enum ActivityType: String {
        case lightning
        case onchain
    }

    let type: ActivityType
    let txType: PaymentType
    let status: BitkitCore.PaymentState
    let value: UInt64
    let message: String
    let tags: [String]
    let confirmed: Bool?
    let isBoosted: Bool?
    let boostTxIds: [String]
    let isTransfer: Bool?

    init(
        type: ActivityType,
        txType: PaymentType,
        status: BitkitCore.PaymentState,
        value: UInt64,
        message: String,
        tags: [String] = [],
        confirmed: Bool? = nil,
        isBoosted: Bool? = nil,
        isTransfer: Bool? = nil,
        boostTxIds: [String] = []
    ) {
        self.type = type
        self.txType = txType
        self.status = status
        self.value = value
        self.message = message
        self.tags = tags
        self.confirmed = confirmed
        self.isBoosted = isBoosted
        self.isTransfer = isTransfer
        self.boostTxIds = boostTxIds
    }
}

private func generateTestDataSets() -> [(String, UInt64, [ActivityTemplate])] {
    let now = UInt64(Date().timeIntervalSince1970)
    let today = now
    let yesterday = now - 86400 // 24 hours ago
    let thisWeek = now - 3 * 86400 // 3 days ago
    let thisMonth = now - 15 * 86400 // 15 days ago
    let thisYear = now - 90 * 86400 // 90 days ago
    let earlier = now - 300 * 86400 // 300 days ago

    // swiftformat:disable all
    return [
        ("Today", today, [
            // Lightning activities for today
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 50000, message: "Coffee at Starbucks", tags: ["coffee"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .succeeded, value: 25000, message: "", tags: ["work"]),
            ActivityTemplate(type: .lightning, txType: .sent, status: .pending, value: 15000, message: "", tags: ["transport"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .failed, value: 10000, message: "", tags: []),
            
            // Onchain activities for today
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 800000, message: "Monthly rent", tags: ["work"], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 20000, message: "", tags: [], confirmed: false, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 30000, message: "", tags: [], confirmed: false, isBoosted: true, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 100000, message: "", tags: [], confirmed: false, isBoosted: false, isTransfer: true),
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 200000, message: "", tags: [], confirmed: false, isBoosted: true, isTransfer: true),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 75000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 20000, message: "", tags: [], confirmed: false, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 30000, message: "", tags: [], confirmed: false, isBoosted: true, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 100000, message: "", tags: [], confirmed: false, isBoosted: false, isTransfer: true),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 200000, message: "", tags: [], confirmed: false, isBoosted: true, isTransfer: true),
        ]),
        
        ("Yesterday", yesterday, [
            // Lightning activities for yesterday
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 35000, message: "Lunch with friends", tags: ["food", "friends"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .succeeded, value: 8000, message: "", tags: ["entertainment"]),
            ActivityTemplate(type: .lightning, txType: .sent, status: .failed, value: 12000, message: "", tags: ["food", "shopping"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .pending, value: 5000, message: "", tags: []),
            
            // Onchain activities for yesterday
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 200000, message: "Large purchase", tags: ["shopping"], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 50000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 15000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: true),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 25000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: true),
        ]),
        
        ("This Week", thisWeek, [
            // Lightning activities for this week
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 45000, message: "Gas station", tags: ["transport"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .succeeded, value: 18000, message: "Freelance work", tags: ["work"]),
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 22000, message: "Online shopping", tags: ["shopping"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .failed, value: 12000, message: "", tags: []),
            
            // Onchain activities for this week
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 150000, message: "Car payment", tags: ["transport"], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 80000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 25000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: true),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 30000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: true),
        ]),
        
        ("This Month", thisMonth, [
            // Lightning activities for this month
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 60000, message: "Restaurant dinner", tags: ["food"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .succeeded, value: 35000, message: "", tags: ["work"]),
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 28000, message: "", tags: ["entertainment"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .failed, value: 15000, message: "", tags: ["shopping"]),
            
            // Onchain activities for this month
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 300000, message: "Investment", tags: ["work"], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 120000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 50000, message: "", tags: [], confirmed: true, isBoosted: true, isTransfer: true),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 40000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: true),
        ]),
        
        ("This Year", thisYear, [
            // Lightning activities for this year
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 80000, message: "Vacation booking", tags: ["travel"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .succeeded, value: 120000, message: "", tags: ["work"]),
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 45000, message: "", tags: ["shopping"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .failed, value: 25000, message: "", tags: ["family"]),
            
            // Onchain activities for this year
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 500000, message: "Home improvement", tags: ["work"], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 200000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 75000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: true),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 60000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: true),
        ]),
        
        ("Earlier", earlier, [
            // Lightning activities for earlier
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 100000, message: "Major purchase", tags: ["shopping"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .succeeded, value: 150000, message: "", tags: ["work"]),
            ActivityTemplate(type: .lightning, txType: .sent, status: .succeeded, value: 60000, message: "", tags: ["travel"]),
            ActivityTemplate(type: .lightning, txType: .received, status: .failed, value: 40000, message: "", tags: ["work"]),
            
            // Onchain activities for earlier
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 1000000, message: "Real estate", tags: ["work"], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 500000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: false),
            ActivityTemplate(type: .onchain, txType: .sent, status: .succeeded, value: 100000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: true),
            ActivityTemplate(type: .onchain, txType: .received, status: .succeeded, value: 80000, message: "", tags: [], confirmed: true, isBoosted: false, isTransfer: true),
        ]),
    ]
    // swiftformat:enable all
}

// MARK: - Blocktank Service

/// Reads the Blocktank orders saved on the device, which Blocktank no longer creates, restores old backups' orders and CJIT
/// entries, and reads Blocktank's info for fee rates.
class BlocktankService {
    private let coreService: CoreService

    init(coreService: CoreService) {
        self.coreService = coreService
    }

    func info(refresh: Bool = true) async throws -> IBtInfo? {
        try await ServiceQueue.background(.core) {
            try await getInfo(refresh: refresh)
        }
    }

    func fees(refresh: Bool = true) async throws -> FeeRates? {
        try await info(refresh: refresh)?.onchain.feeRates
    }

    func setInfo(_ info: IBtInfo) async throws {
        try await ServiceQueue.background(.core) {
            try await upsertInfo(info: info)
        }
    }

    func orders(orderIds: [String]? = nil, filter: BtOrderState2? = nil) async throws -> [IBtOrder] {
        try await ServiceQueue.background(.core) {
            try await getOrders(orderIds: orderIds, filter: filter)
        }
    }

    func upsertOrdersList(_ orders: [IBtOrder]) async throws {
        try await ServiceQueue.background(.core) {
            try await upsertOrders(orders: orders)
        }
    }

    func upsertCjitEntriesList(_ cjitEntries: [IcJitEntry]) async throws {
        try await ServiceQueue.background(.core) {
            try await upsertCjitEntries(entries: cjitEntries)
        }
    }
}

// MARK: - Utility Service

/// The addresses the stored transactions paid, read once for several address checks, and again once a transaction was stored.
final class PaidOutputsRead: Sendable {
    /// What the address checks of the work it wraps share. Without one, each reads on its own.
    @TaskLocal static var current: PaidOutputsRead?

    private static let stored = OSAllocatedUnfairLock(initialState: 0)
    private let kept = OSAllocatedUnfairLock<(count: Int, paid: Set<String>)?>(initialState: nil)

    /// Grows with each store of transaction details.
    static var storedCount: Int {
        stored.withLock { $0 }
    }

    /// The only way the app stores transaction details, so no read kept from before is used after.
    static func store(_ details: [BitkitCore.TransactionDetails]) throws {
        defer { stored.withLock { $0 += 1 } }
        try upsertTransactionDetails(detailsList: details)
    }

    func paid(_ read: () throws -> Set<String>) rethrows -> Set<String> {
        let count = Self.storedCount
        if let kept = kept.withLock({ $0 }), kept.count == count {
            return kept.paid
        }
        let paid = try read()
        kept.withLock { $0 = (count, paid) }
        return paid
    }
}

class UtilityService {
    private let coreService: CoreService

    init(coreService: CoreService) {
        self.coreService = coreService
    }

    private func recoveryWalletCredentials(walletIndex: Int) throws -> (mnemonic: String, passphrase: String?) {
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)) else {
            throw AppError(message: "Mnemonic not found", debugMessage: "Unable to load mnemonic for wallet index \(walletIndex)")
        }

        let passphrase = try Keychain.loadString(key: .bip39Passphrase(index: walletIndex))
        return (mnemonic, passphrase)
    }

    func scanLegacyRnNativeSegwitRecoveryFunds(
        walletIndex: Int = 0,
        indexLimit: UInt32,
        electrumUrl: String = Env.electrumServerUrl
    ) async throws -> LegacyRnCloseRecoveryScanResult {
        try await ServiceQueue.background(.core) {
            let credentials = try self.recoveryWalletCredentials(walletIndex: walletIndex)

            return try await BitkitCore.scanLegacyRnNativeSegwitRecoveryFunds(
                mnemonicPhrase: credentials.mnemonic,
                network: Env.bitkitCoreNetwork,
                electrumUrl: electrumUrl,
                indexLimit: indexLimit,
                bip39Passphrase: credentials.passphrase
            )
        }
    }

    func prepareLegacyRnNativeSegwitRecoverySweep(
        destinationAddress: String,
        feeRateSatsPerVbyte: UInt32?,
        walletIndex: Int = 0,
        indexLimit: UInt32,
        electrumUrl: String = Env.electrumServerUrl
    ) async throws -> LegacyRnCloseRecoverySweepPreview {
        try await ServiceQueue.background(.core) {
            let credentials = try self.recoveryWalletCredentials(walletIndex: walletIndex)

            return try await BitkitCore.prepareLegacyRnNativeSegwitRecoverySweep(
                mnemonicPhrase: credentials.mnemonic,
                network: Env.bitkitCoreNetwork,
                electrumUrl: electrumUrl,
                destinationAddress: destinationAddress,
                feeRateSatsPerVbyte: feeRateSatsPerVbyte,
                indexLimit: indexLimit,
                bip39Passphrase: credentials.passphrase
            )
        }
    }

    func broadcastRawTx(txHex: String, electrumUrl: String = Env.electrumServerUrl) async throws -> String {
        try await ServiceQueue.background(.core) {
            return try await onchainBroadcastRawTx(serializedTx: txHex, electrumUrl: electrumUrl)
        }
    }

    func getAccountAddresses(
        walletIndex: Int = 0,
        isChange: Bool? = nil,
        startIndex: UInt32? = nil,
        count: UInt32? = nil,
        addressTypeString: String? = nil
    ) async throws -> AccountAddresses {
        return try await ServiceQueue.background(.core) {
            guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)) else {
                throw AppError(message: "Mnemonic not found", debugMessage: "Unable to load mnemonic for wallet index \(walletIndex)")
            }

            let passphrase = try Keychain.loadString(key: .bip39Passphrase(index: walletIndex))

            // Create the correct derivation path based on address type and network
            let coinType = Env.network == .bitcoin ? "0" : "1"
            let addressType = LDKNode.AddressType.fromStorage(addressTypeString)
            let derivationPath = addressType.derivationPath(coinType: coinType)

            let response = try deriveBitcoinAddresses(
                mnemonicPhrase: mnemonic,
                derivationPathStr: derivationPath,
                network: Env.bitkitCoreNetwork,
                bip39Passphrase: passphrase,
                isChange: isChange,
                startIndex: startIndex,
                count: count
            )

            // Convert GetAddressesResponse to AccountAddresses
            let usedAddresses = response.addresses.compactMap { addr -> AddressInfo? in
                // You would determine if an address is used based on your logic
                // For now, we'll create a basic conversion
                return AddressInfo(
                    address: addr.address,
                    path: addr.path,
                    transfers: 0 // This would need to be determined from blockchain data
                )
            }

            let unusedAddresses = response.addresses.compactMap { addr -> AddressInfo? in
                return AddressInfo(
                    address: addr.address,
                    path: addr.path,
                    transfers: 0
                )
            }

            let changeAddresses: [AddressInfo] = []

            return AccountAddresses(
                used: usedAddresses,
                unused: unusedAddresses,
                change: changeAddresses
            )
        }
    }

    /// Check if an address appears in any stored activity or transaction output.
    /// - Parameter address: The Bitcoin address to check
    /// - Returns: true if the address has been used, false otherwise
    func isAddressUsed(address: String) async throws -> Bool {
        try await usedAddresses(among: [address]).contains(address)
    }

    /// Which of `addresses` got a payment, also when it was spent since.
    func usedAddresses(among addresses: Set<String>) async throws -> Set<String> {
        let history = PaidOutputsRead.current ?? PaidOutputsRead()
        return try await ServiceQueue.background(.core) {
            let used = try addresses.filter { try BitkitCore.isAddressUsed(address: $0) }
            guard used.count < addresses.count else { return used }
            // Batch outputs remain used after spending, even when the activity displays another address.
            let paid = try history.paid {
                try Set(BitkitCore.getAllTransactionDetails().flatMap {
                    $0.outputs.compactMap { $0.scriptpubkeyAddress.map(OnchainAddress.comparable) }
                })
            }
            return used.union(addresses.filter { paid.contains(OnchainAddress.comparable($0)) })
        }
    }

    /// Get balance for a specific address in satoshis
    /// - Parameter address: The Bitcoin address to check
    /// - Returns: The current balance in satoshis
    func getAddressBalance(address: String) async throws -> UInt64 {
        return try await LightningService.shared.getAddressBalance(address: address)
    }

    /// Get balances for multiple addresses
    /// - Parameter addresses: Array of Bitcoin addresses to check
    /// - Returns: Dictionary mapping addresses to their balances in satoshis
    func getMultipleAddressBalances(addresses: [String]) async throws -> [String: UInt64] {
        var balances: [String: UInt64] = [:]

        // Fetch balances concurrently for better performance
        await withTaskGroup(of: (String, UInt64?).self) { group in
            for address in addresses {
                group.addTask {
                    do {
                        let balance = try await self.getAddressBalance(address: address)
                        return (address, balance)
                    } catch {
                        Logger.error("Failed to get balance for address \(address): \(error)", context: "UtilityService")
                        return (address, nil)
                    }
                }
            }

            for await (address, balance) in group {
                if let balance {
                    balances[address] = balance
                }
            }
        }

        return balances
    }
}

// MARK: - Core Service requires shared init for both activity and blocktank services

class CoreService {
    static let shared = CoreService()
    fileprivate let walletIndex: Int

    lazy var activity: ActivityService = .init(coreService: self)
    lazy var blocktank: BlocktankService = .init(coreService: self)
    lazy var utility: UtilityService = .init(coreService: self)

    private init(walletIndex: Int = 0) {
        self.walletIndex = walletIndex

        _ = try! BackgroundTime.during("initDb") { try initDb(basePath: Env.bitkitCoreStorage(walletIndex: walletIndex).path) }

        // First thing ever added to the core queue so guarenteed to run first before any of above functions on the same queue
        ServiceQueue.background(.core) {
            try initDb(basePath: Env.bitkitCoreStorage(walletIndex: walletIndex).path)
        } completion: { result in
            switch result {
            case let .success(value):
                Logger.info("bitkit-core database init: \(value)", context: "CoreService")
            case let .failure(error):
                Logger.error("bitkit-core database init failed: \(error)", context: "CoreService")
            }
        }

        ServiceQueue.background(.core) {
            try await updateBlocktankUrl(newUrl: Env.blocktankClientServer)
        } completion: { result in
            switch result {
            case .success():
                Logger.info("Blocktank URL updated to \(Env.blocktankClientServer)", context: "CoreService")
            case let .failure(error):
                Logger.error("Failed to update Blocktank URL: \(error)", context: "CoreService")
            }
        }
    }
}

/// The contact a send pays, remembered for its activity by payment hash or, on-chain, by txid.
/// Shared across actors: every read-modify-write holds `lock`.
struct SentPaymentContacts: @unchecked Sendable {
    private static let key = "sentPaymentContacts"
    /// `remember` runs on the main actor and `forget` on the core queue, so each read-modify-write holds this.
    private static let lock = NSLock()
    let defaults: UserDefaults

    func remember(_ contact: String, forPayment id: String) {
        Self.lock.withLock {
            var contacts = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
            contacts[id.lowercased()] = contact
            defaults.set(contacts, forKey: Self.key)
        }
    }

    func contact(forPayment id: String) -> String? {
        (defaults.dictionary(forKey: Self.key) as? [String: String])?[id.lowercased()]
    }

    func forget(payment id: String) {
        Self.lock.withLock {
            guard var contacts = defaults.dictionary(forKey: Self.key) as? [String: String],
                  contacts.removeValue(forKey: id.lowercased()) != nil
            else { return }
            defaults.set(contacts, forKey: Self.key)
        }
    }
}
