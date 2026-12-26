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
    /// What the caller of an open asked `requiredGap` to be, on disk from before the store is opened until the open
    /// ends, so that it is still owed when the app dies in between.
    var requestedGap: UInt32?
    /// Names the seed and network the record belongs to, without giving either away. A record of another wallet,
    /// left by a wipe that did not finish, is dropped and not applied.
    var walletTag: String?
    /// Set for good once ldk-node may have run this seed: a caller asked for a gap at an open, or the record was lost.
    /// ldk-node handed out addresses the new store knows nothing of, so an account hands out none until the indexes
    /// ldk-node revealed are in `floors`. Only a wipe removes it.
    var importOwed = false
    /// The accounts whose ldk-node indexes are in `floors`, or were found to be none, or could not become a floor and
    /// are left to the recovery scan. Without `importOwed` this is not read.
    var imported: Set<String> = []
    /// Set once the unconfirmed activities the store does not list were hidden, see `OnchainEventPump.hideUnlisted`.
    /// A store that replaces a lost one does it again.
    var unlistedHidden = false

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

    /// True while `account` must not hand out an address.
    func isScanOwed(_ account: OnchainAccount) -> Bool {
        requiredGap != nil && !scanned.contains(account.floorKey)
    }

    /// No scan so far says anything about `account`.
    func unscanned(_ account: OnchainAccount) -> OnchainWalletFloors {
        var copy = self
        copy.scanned.remove(account.floorKey)
        return copy
    }

    /// A new store knows nothing of what a scan of the lost one found, and the lost one may have known payments any
    /// distance above a floor.
    func withLostStore() -> OnchainWalletFloors {
        var copy = self
        copy.requiredGap = Self.recoveryGap
        copy.scanned = []
        copy.unlistedHidden = false
        return copy
    }

    /// What the record said is gone as well: the floors that are left may lack what ldk-node handed out, so it is
    /// read again.
    func withLostRecord() -> OnchainWalletFloors {
        var copy = withLostStore()
        copy.importOwed = true
        copy.imported = []
        return copy
    }

    /// True while `account` must not hand out an address because what ldk-node handed out of it is not known.
    func isImportOwed(_ account: OnchainAccount) -> Bool {
        importOwed && !imported.contains(account.floorKey)
    }

    /// ldk-node may have run this seed. Accounts that were imported before stay so.
    func oweImport() -> OnchainWalletFloors {
        var copy = self
        copy.importOwed = true
        return copy
    }

    /// What ldk-node revealed of `account` is in the floors, or is left to the scan the record owes.
    func imported(_ account: OnchainAccount) -> OnchainWalletFloors {
        var copy = self
        copy.imported.insert(account.floorKey)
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
        try lock.withLock {
            let stored = try read(walletIndex)
            let next = transform(stored)
            guard next != stored else { return next }
            if let next {
                try write(next, walletIndex)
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
        let url = fileUrl(walletIndex)
        var removed = false
        for file in [url, url.appendingPathExtension("tmp")] {
            do {
                try FileManager.default.removeItem(at: file)
                removed = true
            } catch CocoaError.fileNoSuchFile {
                continue
            }
        }
        if removed {
            try Self.flushDirectory(url.deletingLastPathComponent())
        }
    }

    /// The new content is on disk under another name before it takes the place of the old one, so a crash or a power
    /// cut leaves one of the two whole. A file cut short would lose every floor.
    private func write(_ file: OnchainWalletFloors, _ walletIndex: Int) throws {
        let url = fileUrl(walletIndex)
        try OnchainWalletStorage.prepareDirectory(url.deletingLastPathComponent(), isBackedUp: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(file)

        let temporaryUrl = url.appendingPathExtension("tmp")
        let descriptor = Darwin.open(temporaryUrl.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard descriptor >= 0 else { throw Self.posixError() }
        do {
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(descriptor, buffer.baseAddress?.advanced(by: offset), buffer.count - offset)
                    if written < 0, errno == EINTR {
                        continue
                    }
                    guard written > 0 else { throw Self.posixError() }
                    offset += written
                }
            }
            // fsync leaves the data in the drive's cache on Apple systems. F_FULLFSYNC writes it out.
            guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else { throw Self.posixError() }
        } catch {
            close(descriptor)
            unlink(temporaryUrl.path)
            throw error
        }
        guard close(descriptor) == 0, rename(temporaryUrl.path, url.path) == 0 else {
            let error = Self.posixError()
            unlink(temporaryUrl.path)
            throw error
        }
        try Self.flushDirectory(url.deletingLastPathComponent())
    }

    /// A new name is only on disk once its directory is. Without this a power cut could bring the old file back.
    private static func flushDirectory(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw posixError() }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else { throw posixError() }
    }

    private static func posixError() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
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
    }
}
