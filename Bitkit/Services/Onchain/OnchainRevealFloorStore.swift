import Combine
import Foundation

/// What the app has to know about one on-chain wallet when its store is gone, kept in a file outside that store.
struct OnchainWalletFloors: Codable, Equatable {
    /// The stop gaps bitkit-core scans with. A gap outside them could never be paid.
    static let stopGaps: ClosedRange<UInt32> = 1 ... 1000

    /// The gap owed after anything was lost: a store, or what this record said. It is the widest one, because what
    /// the lost store or record knew is not known.
    static let recoveryGap = stopGaps.upperBound

    /// What stands in for a record that is gone or cannot be made sense of: no floors, and every account owes the
    /// recovery scan and the import.
    static let lost = OnchainWalletFloors().withLostRecord()

    /// The highest receive index handed out per account, by `OnchainAccount.floorKey`. An account without one handed
    /// out nothing.
    var floors: [String: UInt32] = [:]
    /// Set for good once the seed was used before this store existed, or a store or record of it was lost: the stop
    /// gap a full scan needs before an account hands out an address. It only goes up, and only a wipe removes it.
    var requiredGap: UInt32?
    /// The accounts a full scan with at least `requiredGap` has covered. Without a `requiredGap` no account needs a
    /// scan and this is not read.
    var scanned: Set<String> = []
    /// The gap this open asks for unless the record turns out to be of the wallet that opens. It is computed again at
    /// every open, and on disk from before the store is opened until the record is adopted.
    var requestedGap: UInt32?
    /// Names the seed and network the record belongs to, without giving either away. A record of another wallet,
    /// left by a wipe that did not finish, is dropped and not applied.
    var walletTag: String?
    /// Set for good once ldk-node may have run this seed: it was not created here, or the record was lost.
    /// ldk-node handed out addresses the new store knows nothing of. Only a wipe removes it.
    var importOwed = false
    /// The accounts whose ldk-node indexes are in `floors`, or were found to be none, or could not become a floor and
    /// are left to the recovery scan. Without `importOwed` this is not read.
    var imported: Set<String> = []
    /// Set once the unconfirmed activities the store does not list were hidden, see `OnchainEventPump.hideUnlisted`.
    /// A store that replaces a lost one does it again.
    var unlistedHidden = false
    /// Set when this record began beside ldk-node's files, without a store and without a created mark: the app was
    /// updated in place, and only ldk-node handed out addresses of the seed until then.
    var nodeIndexCurrent = false
    /// Set when the seed was used before it came here, by a restore from a recovery phrase or by the import from React
    /// Native, until the store or the record is lost. Not set for a wallet that is found without a record.
    var isRestored = false
    /// ldk-node started on this phone. The index in VSS can be one it wrote here, and not the last one of the phones
    /// before a restore.
    var nodeStarted = false
    /// The accounts whose floor covers the index ldk-node stored, while `nodeIndexCurrent` was set, or after a restore
    /// before `nodeStarted` was. The address after that floor is the one ldk-node would have given next, so they hand out
    /// addresses before their scan. After a restore there are limits to it, see `mayHandOut`.
    var indexed: Set<String> = []
    /// How many addresses an account of a restored wallet handed out before its scan.
    var handedOutEarly: [String: UInt32] = [:]
    /// Set once a sync ended without an error, or nothing was owed at the open. Until then the store may know less
    /// than the balance the app saved.
    var syncedOnce = false
    /// Set once the wallet has asked for every address it can have handed out, see `OnchainWalletService.sync` and its
    /// owed scan. Until then nothing is sent. An account added later or an import that raises a floor later does not
    /// clear it: a wallet that misses a coin leaves it where it is.
    var completeOnce = false
    /// The chain's height at the end of the first sync or scan of a restored wallet that ended without an error. An older
    /// version of the app did not store it.
    var restoreTip: UInt32?
    /// The accounts whose floor rose to an index known from elsewhere, until a sync that began after that. It is
    /// written together with the floor. A lost store does not clear it: the scan the wallet then owes does.
    var syncOwed: Set<String> = []
    /// The accounts whose stored index of ldk-node was refused and that owed a scan for it. The index is read again at
    /// each start of the node, and the same refusal must not cost a scan each time.
    var refusedIndex: Set<String> = []
    /// A scan that owed the look of a restore is on record, and the events up to its end were not all read yet. They are
    /// from before that end, whichever drain reads them, also when the app starts again in between. A lost store clears it.
    var scanEventsUnread = false
    /// The accounts of which ldk-node stored no index: it handed out no address of them.
    var unused: Set<String> = []
    /// Set once the address types that are switched off were looked at, see `OnchainWalletService.offTypesLook`. A store
    /// that replaces a lost one does it again.
    var offTypesLooked = false
    /// The highest receive indexes a backup named at a restore, by `OnchainAccount.floorKey`, until each became a floor or
    /// was dropped. The account hands out nothing until then.
    var restoredIndexes: [String: UInt32] = [:]
    /// The syncs after the owed scan that could not decide on a number in `restoredIndexes`.
    var undecidedSyncs: [String: Int] = [:]
    static let maxUndecidedSyncs = 3
    /// The highest receive index of each main account that is known to have received coins, by `OnchainAccount.floorKey`.
    /// For the backup only.
    var paidIndexes: [String: UInt32] = [:]
    /// The accounts and transactions `paidIndexes` was last looked up for, as a digest. Nil when one could not be read.
    var paidLook: String?

    /// As many unused addresses after the known index as the first sync asks for.
    static let maxHandedOutEarly: UInt32 = 20

    /// False for the record written before a wallet's first store exists.
    var isOfAStore: Bool {
        walletTag != nil || !floors.isEmpty || requiredGap != nil || !scanned.isEmpty
    }

    func floorOf(_ account: OnchainAccount) -> UInt32? {
        floors[account.floorKey]
    }

    /// A floor never goes down.
    func raise(_ account: OnchainAccount, to index: UInt32) -> OnchainWalletFloors {
        guard floors[account.floorKey].map({ $0 < index }) ?? true else { return self }
        var copy = self
        copy.floors[account.floorKey] = index
        return copy
    }

    /// It never goes down either, also when the payment is dropped later.
    func paid(_ account: OnchainAccount, at index: UInt32) -> OnchainWalletFloors {
        guard paidIndexes[account.floorKey].map({ $0 < index }) ?? true else { return self }
        var copy = self
        copy.paidIndexes[account.floorKey] = index
        return copy
    }

    /// The floor rises to an index that is known from elsewhere: a contact's address, one ldk-node handed out, one the
    /// caller gives to a payer. The account owes a sync for it and hands out nothing before. No scan: a sync asks for
    /// every revealed address and some past it, so a scan that was done stays good. For main accounts, and
    /// for a watch-only one only where the raise continues what is revealed, as bitkit-core looks less far ahead there.
    func reserved(_ account: OnchainAccount, upTo index: UInt32) -> OnchainWalletFloors {
        guard floors[account.floorKey].map({ $0 < index }) ?? true else { return self }
        var copy = raise(account, to: index)
        copy.syncOwed.insert(account.floorKey)
        return copy
    }

    /// A sync or full scan ended without an error that began with `accounts` revealed up to their floors of now.
    func synced(_ accounts: [OnchainAccount]) -> OnchainWalletFloors {
        var copy = self
        copy.syncOwed.subtract(accounts.map(\.floorKey))
        return copy
    }

    func isSyncOwed(_ account: OnchainAccount) -> Bool {
        syncOwed.contains(account.floorKey)
    }

    /// Floors above `maxIndex` are not ones this app wrote. They are dropped, and what was handed out is no longer
    /// known, as after a lost store.
    func withoutFloorsAbove(_ maxIndex: UInt32) -> OnchainWalletFloors {
        let kept = floors.filter { $0.value <= maxIndex }
        guard kept.count != floors.count else { return self }
        var copy = withLostRecord()
        copy.floors = kept
        return copy
    }

    /// The required gap never shrinks. When it grows, the scans so far did not look far enough.
    func requireGap(_ stopGap: UInt32) -> OnchainWalletFloors {
        guard requiredGap.map({ $0 < stopGap }) ?? true else { return self }
        var copy = self
        copy.requiredGap = stopGap
        copy.scanned = []
        return copy
    }

    /// True while no scan has covered `account`.
    func isScanOwed(_ account: OnchainAccount) -> Bool {
        requiredGap != nil && !scanned.contains(account.floorKey)
    }

    /// The one test for a new address of `account`. An owed import comes with an owed scan, so it needs no test of its
    /// own: when the scan is done first, the next address is the one after the last that was paid. A floor that rose
    /// needs a sync first: another phone may have been paid on the addresses after it.
    ///
    /// After a restore the index in VSS can be older than the last address that was paid. So a whole sync after the import
    /// comes first, and only as many addresses go out before the scan as that sync asked for. `count`: how many are to be
    /// handed out now. `leaving`: how many must be left after that.
    func mayHandOut(_ account: OnchainAccount, count: UInt32 = 1, leaving left: UInt32 = 0) -> Bool {
        guard !isSyncOwed(account), restoredIndexes[account.floorKey] == nil else { return false }
        guard isScanOwed(account) else { return true }
        guard indexed.contains(account.floorKey) else { return false }
        guard !nodeIndexCurrent else { return true }
        let early = handedOutEarly[account.floorKey] ?? 0
        return completeOnce && early <= Self.maxHandedOutEarly && count + left <= Self.maxHandedOutEarly - early
    }

    /// Whether `account` of a restored wallet needs no scan for its next address. What it hands out then rests on the syncs
    /// alone. Not for a wallet that was updated in place: its index is the last one this phone handed out.
    func isAheadOfScan(_ account: OnchainAccount) -> Bool {
        !nodeIndexCurrent && isScanOwed(account) && indexed.contains(account.floorKey)
    }

    /// The account hands out nothing before another sync.
    func oweSync(_ account: OnchainAccount) -> OnchainWalletFloors {
        var copy = self
        copy.syncOwed.insert(account.floorKey)
        return copy
    }

    /// Written together with the floor of the addresses that were handed out.
    func handedOut(_ account: OnchainAccount, count: UInt32) -> OnchainWalletFloors {
        guard isScanOwed(account), indexed.contains(account.floorKey) else { return self }
        var copy = self
        copy.handedOutEarly[account.floorKey, default: 0] += count
        return copy
    }

    /// A payment in a block up to here was made before the wallet was restored, or so soon after it that the two cannot be
    /// told apart: it is listed and not announced. Nil for a wallet that was not restored.
    var historyHeight: UInt32? {
        isRestored ? restoreTip ?? .max : nil
    }

    /// True from a restore until a full scan with the required gap has covered every main account that is loaded, also one
    /// that was loaded during the first scan. Until then a payment without a block can be from before the restore, whichever
    /// sync finds it. `unlistedHidden` is set after that and stays, so a scan owed later does not make this true again. It is
    /// not set before the used address types that are switched off were loaded for their look.
    /// A watch-only account does not count, it owes a scan again whenever it is revealed further.
    /// The look ends with the last event it stored, see `scanEventsUnread`.
    func owesRestoreLook(of accounts: [OnchainAccount]) -> Bool {
        scanEventsUnread || isRestored && !unlistedHidden && accounts.contains { $0.accountIndex == 0 && isScanOwed($0) }
    }

    /// A sync or a scan ended with the chain at `tip`. The first one counts, also of a wallet that is not complete: whichever
    /// look finds a payment from before the restore, its block is not above that.
    func withRestoreTip(_ tip: UInt32) -> OnchainWalletFloors {
        guard isRestored, restoreTip == nil else { return self }
        var copy = self
        copy.restoreTip = tip
        return copy
    }

    /// Nothing is owed, so a new wallet has everything there is.
    func completeWhenNothingIsOwed() -> OnchainWalletFloors {
        guard requiredGap == nil, !importOwed else { return self }
        var copy = self
        copy.syncedOnce = true
        copy.completeOnce = true
        return copy
    }

    /// No scan so far says anything about `account`.
    func unscanned(_ account: OnchainAccount) -> OnchainWalletFloors {
        var copy = self
        copy.scanned.remove(account.floorKey)
        return copy
    }

    /// Takes back `unscanned`: nothing about `account` changed after all.
    func scannedStill(_ account: OnchainAccount) -> OnchainWalletFloors {
        var copy = self
        copy.scanned.insert(account.floorKey)
        return copy
    }

    /// A new store knows nothing of what a scan of the lost one found, and the lost one may have known payments any
    /// distance above a floor.
    func withLostStore() -> OnchainWalletFloors {
        var copy = self
        copy.requiredGap = Self.recoveryGap
        copy.scanned = []
        copy.unlistedHidden = false
        copy.offTypesLooked = false
        copy.nodeIndexCurrent = false
        copy.isRestored = false
        copy.restoreTip = nil
        copy.nodeStarted = false
        copy.indexed = []
        copy.scanEventsUnread = false
        copy.handedOutEarly = [:]
        copy.syncedOnce = false
        copy.completeOnce = false
        copy.undecidedSyncs = [:]
        return copy
    }

    /// What the record said is gone as well: the floors that are left may lack what ldk-node handed out, so it is
    /// read again.
    func withLostRecord() -> OnchainWalletFloors {
        var copy = withLostStore()
        copy.importOwed = true
        copy.imported = []
        copy.unused = []
        return copy
    }

    /// True when no address of `account` went out, as far as the record and ldk-node's index tell. What cannot be told may
    /// have been used.
    func isUnused(_ account: OnchainAccount) -> Bool {
        floorOf(account) == nil && restoredIndexes[account.floorKey] == nil && (!importOwed || unused.contains(account.floorKey))
    }

    /// The address types that are switched off have not been looked at in this store. A wallet that never owed a scan was
    /// created here, and nothing of it is unknown.
    var owesOffTypesLook: Bool {
        requiredGap != nil && !offTypesLooked
    }

    /// True while what ldk-node handed out of `account` is not known.
    func isImportOwed(_ account: OnchainAccount) -> Bool {
        importOwed && !imported.contains(account.floorKey)
    }

    /// ldk-node may have run this seed. Accounts that were imported before stay so.
    func oweImport() -> OnchainWalletFloors {
        var copy = self
        copy.importOwed = true
        return copy
    }

    /// What ldk-node revealed of `account` is in the floors, or is left to the scan the record owes. `isIndexed` when
    /// it is in the floors and all of it is known. `isUnused` when ldk-node has no index of it.
    ///
    /// After a restore only main accounts count: a watch-only one can be added when the wallet is complete, and its floor
    /// owes a scan and no sync, so nothing would make it wait for a sync.
    func imported(_ account: OnchainAccount, isIndexed: Bool = false, isUnused: Bool = false) -> OnchainWalletFloors {
        var copy = self
        copy.imported.insert(account.floorKey)
        if isUnused {
            copy.unused.insert(account.floorKey)
        }
        if isIndexed, nodeIndexCurrent || isRestored && !nodeStarted && account.accountIndex == 0 {
            copy.indexed.insert(account.floorKey)
        }
        if let restored = restoredIndexes[account.floorKey], let floor = floorOf(account), restored <= floor {
            return copy.withoutRestoredIndex(account)
        }
        return copy
    }

    /// The index a backup named for `account`, when it is not too far above what else is known: at most as far as the
    /// recovery scan looks past it.
    func plausibleRestoredIndex(_ account: OnchainAccount, above index: UInt32?) -> UInt32? {
        let known = max(index ?? 0, floorOf(account) ?? 0)
        return restoredIndexes[account.floorKey].flatMap { $0 <= known + Self.recoveryGap ? $0 : nil }
    }

    func withoutRestoredIndex(_ account: OnchainAccount) -> OnchainWalletFloors {
        var copy = self
        copy.restoredIndexes[account.floorKey] = nil
        copy.undecidedSyncs[account.floorKey] = nil
        return copy
    }

    /// Another sync could not decide on the restored index of `account`. The last one drops it: an account that hands out
    /// nothing for good is worse than an address that is handed out twice.
    func leftUndecided(_ account: OnchainAccount) -> OnchainWalletFloors {
        let syncs = (undecidedSyncs[account.floorKey] ?? 0) + 1
        guard syncs < Self.maxUndecidedSyncs else { return withoutRestoredIndex(account) }
        var copy = self
        copy.undecidedSyncs[account.floorKey] = syncs
        return copy
    }

    /// The highest receive index per address type of account 0, for the backup. One of an earlier backup that is not a floor
    /// yet counts, so that a backup made meanwhile does not name a lower one.
    var receiveIndexes: [AddressType: UInt32] {
        AddressType.allAddressTypes.reduce(into: [:]) { indexes, type in
            let key = OnchainAccount(addressType: type).floorKey
            indexes[type] = [floors[key], restoredIndexes[key]].compactMap { $0 }.max()
        }
    }

    /// What ldk-node handed out of `account` is not all known, so its addresses wait for the scan.
    func unindexed(_ account: OnchainAccount) -> OnchainWalletFloors {
        var copy = self
        copy.indexed.remove(account.floorKey)
        return copy
    }

    /// ldk-node's index of `account` is not one a wallet reaches, so what it handed out is not known and no scan so far
    /// says that nothing was paid there. For the first such answer only, see the field.
    func refusedIndex(_ account: OnchainAccount) -> OnchainWalletFloors {
        var copy = unscanned(account)
        copy.refusedIndex.insert(account.floorKey)
        return copy
    }

    func acceptedIndex(_ account: OnchainAccount) -> OnchainWalletFloors {
        var copy = self
        copy.refusedIndex.remove(account.floorKey)
        return copy
    }

    /// Records a full scan of `accounts` that succeeded with `stopGap`. Too small a scan changes nothing.
    func scanned(stopGap: UInt32, accounts: [OnchainAccount]) -> OnchainWalletFloors {
        guard let requiredGap, stopGap >= requiredGap else { return self }
        var copy = self
        copy.scanned.formUnion(accounts.map(\.floorKey))
        return copy
    }
}

extension OnchainAccount {
    var floorKey: String {
        "\(addressType.stringValue):\(accountIndex)"
    }
}

/// One record per wallet (`OnchainWalletFloors`), each in its own file outside the wallet store.
///
/// The store is the only other place that knows which addresses were handed out. After the store is lost the wallet
/// reveals up to these floors again: otherwise it would hand the same addresses to another payer and stop looking for
/// payments to them.
///
/// A floor is a lower bound, so an older copy of the file is still true. That is why the file, unlike the store, may be
/// part of a device backup.
final class OnchainRevealFloorStore: @unchecked Sendable {
    private static let walletBackupDataChangedSubject = PassthroughSubject<Void, Never>()
    static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        walletBackupDataChangedSubject.eraseToAnyPublisher()
    }

    private let fileUrl: @Sendable (Int) -> URL
    private let lock = NSLock()

    init(fileUrl: @escaping @Sendable (Int) -> URL = { OnchainWalletStorage.revealFloorsUrl(walletIndex: $0) }) {
        self.fileUrl = fileUrl
    }

    /// The record of `walletIndex`, or `nil` when the app never opened that wallet or has wiped it.
    ///
    /// Throws when the file is there and cannot be read. A file that is read and makes no sense starts again as
    /// `OnchainWalletFloors.lost`, and that is written before this returns.
    func load(walletIndex: Int) throws -> OnchainWalletFloors? {
        try lock.withLock { try read(walletIndex) }
    }

    /// Replaces the record of `walletIndex` in one write and returns the new one. `nil` removes the record.
    @discardableResult
    func update(walletIndex: Int, _ transform: (OnchainWalletFloors?) -> OnchainWalletFloors?) throws -> OnchainWalletFloors? {
        var isBackupChanged = false
        // Not under the lock: whoever hears of it may read the record
        defer {
            if isBackupChanged {
                Self.walletBackupDataChangedSubject.send()
            }
        }
        return try lock.withLock {
            let stored = try read(walletIndex)
            let next = transform(stored)
            guard next != stored else { return next }
            if let next {
                try write(next, walletIndex)
                let before = stored?.receiveIndexes ?? [:]
                isBackupChanged = next.receiveIndexes.contains { type, index in before[type].map { $0 < index } ?? true }
                    || next.paidIndexes != stored?.paidIndexes ?? [:]
            } else {
                try remove(walletIndex)
            }
            return next
        }
    }

    /// Removes the record of `walletIndex` without reading it, so also one that cannot be read, and the temporary
    /// copy that a write that died left behind.
    func remove(walletIndex: Int) throws {
        try lock.withLock { try remove(walletIndex) }
    }

    // MARK: - File

    private static let context = "OnchainRevealFloorStore"

    private func read(_ walletIndex: Int) throws -> OnchainWalletFloors? {
        let data: Data
        do {
            data = try Data(contentsOf: fileUrl(walletIndex))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        do {
            return try JSONDecoder().decode(OnchainWalletFloors.self, from: data)
        } catch {
            Logger.error("Replacing unreadable reveal floors of wallet \(walletIndex): \(error)", context: Self.context)
            try write(.lost, walletIndex)
            return .lost
        }
    }

    private func remove(_ walletIndex: Int) throws {
        try OnchainDurableFile.remove(fileUrl(walletIndex))
    }

    /// A file cut short would lose every floor.
    private func write(_ file: OnchainWalletFloors, _ walletIndex: Int) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try OnchainDurableFile.write(encoder.encode(file), to: fileUrl(walletIndex), isBackedUp: true)
    }
}

/// Every field has a default, so that a file from a version with fewer fields is not taken for an unreadable one.
extension OnchainWalletFloors {
    static func clamped(_ stopGap: UInt32) -> UInt32 {
        min(max(stopGap, stopGaps.lowerBound), stopGaps.upperBound)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let requiredGap = try container.decodeIfPresent(UInt32.self, forKey: .requiredGap).map(Self.clamped)
        try self.init(
            floors: container.decodeIfPresent([String: UInt32].self, forKey: .floors) ?? [:],
            requiredGap: requiredGap,
            scanned: container.decodeIfPresent(Set<String>.self, forKey: .scanned) ?? [],
            requestedGap: container.decodeIfPresent(UInt32.self, forKey: .requestedGap).map(Self.clamped),
            walletTag: container.decodeIfPresent(String.self, forKey: .walletTag),
            // A record from before the import existed that requires a gap is of a seed that was used before
            importOwed: container.decodeIfPresent(Bool.self, forKey: .importOwed) ?? (requiredGap != nil),
            imported: container.decodeIfPresent(Set<String>.self, forKey: .imported) ?? []
        )
        unlistedHidden = try container.decodeIfPresent(Bool.self, forKey: .unlistedHidden) ?? false
        nodeIndexCurrent = try container.decodeIfPresent(Bool.self, forKey: .nodeIndexCurrent) ?? false
        isRestored = try container.decodeIfPresent(Bool.self, forKey: .isRestored) ?? false
        nodeStarted = try container.decodeIfPresent(Bool.self, forKey: .nodeStarted) ?? false
        indexed = try container.decodeIfPresent(Set<String>.self, forKey: .indexed) ?? []
        handedOutEarly = try container.decodeIfPresent([String: UInt32].self, forKey: .handedOutEarly) ?? [:]
        syncedOnce = try container.decodeIfPresent(Bool.self, forKey: .syncedOnce) ?? false
        completeOnce = try container.decodeIfPresent(Bool.self, forKey: .completeOnce) ?? false
        restoreTip = try container.decodeIfPresent(UInt32.self, forKey: .restoreTip)
        syncOwed = try container.decodeIfPresent(Set<String>.self, forKey: .syncOwed) ?? []
        refusedIndex = try container.decodeIfPresent(Set<String>.self, forKey: .refusedIndex) ?? []
        scanEventsUnread = try container.decodeIfPresent(Bool.self, forKey: .scanEventsUnread) ?? false
        unused = try container.decodeIfPresent(Set<String>.self, forKey: .unused) ?? []
        offTypesLooked = try container.decodeIfPresent(Bool.self, forKey: .offTypesLooked) ?? false
        restoredIndexes = try container.decodeIfPresent([String: UInt32].self, forKey: .restoredIndexes) ?? [:]
        undecidedSyncs = try container.decodeIfPresent([String: Int].self, forKey: .undecidedSyncs) ?? [:]
        paidIndexes = try container.decodeIfPresent([String: UInt32].self, forKey: .paidIndexes) ?? [:]
        paidLook = try container.decodeIfPresent(String.self, forKey: .paidLook)
    }
}
