import Foundation

/// What the floor file of one wallet holds.
struct OnchainRevealFloors: Equatable {
    /// Names the seed and network the floors belong to, without giving either away. `nil` until a wallet adopted the file.
    var walletTag: String?
    /// The highest revealed receive index per account. An account without one revealed nothing.
    var floors: [OnchainAccount: UInt32] = [:]
    /// False once the file was unreadable and started again, so indexes revealed before are missing.
    var isComplete = true
    /// A full scan is owed: the store replaced a lost one, or the seed was used before, and no scan has succeeded yet.
    var isFullScanPending = false
    /// The stop gap of that scan when it is wider than bitkit-core's own.
    var fullScanStopGap: UInt32?
}

/// The highest receive index the app revealed per account, in a file outside the wallet store.
///
/// The store is the only other place that knows which addresses were handed out. After the store is lost the wallet
/// reveals up to these indexes again: otherwise it would hand the same addresses to another payer and stop looking for
/// payments to them.
///
/// A floor is a lower bound, so an older copy of the file is still true. That is why the file, unlike the store, may be
/// part of a device backup. It names its wallet by a tag, and floors of another wallet are dropped, because revealing
/// them would move the first addresses of that wallet past what a restore from the seed looks through.
final class OnchainRevealFloorStore: @unchecked Sendable {
    private let fileUrl: @Sendable (Int) -> URL
    private let lock = NSLock()

    init(fileUrl: @escaping @Sendable (Int) -> URL = { OnchainWalletStorage.revealFloorsUrl(walletIndex: $0) }) {
        self.fileUrl = fileUrl
    }

    /// Throws when the file is there and cannot be read. A file that is read and makes no sense starts again, marked as
    /// not complete, and that is written before this returns.
    func load(walletIndex: Int) throws -> OnchainRevealFloors {
        try lock.withLock { try read(walletIndex).floorsByAccount }
    }

    /// Makes the file the one of the wallet `walletTag` names. Floors of another wallet are dropped.
    func adopt(walletIndex: Int, walletTag: String) throws -> OnchainRevealFloors {
        try update(walletIndex) { file in
            if let current = file.walletTag, current != walletTag {
                Logger.warn("Dropping reveal floors of another wallet at index \(walletIndex)", context: Self.context)
                // A scan that is owed stays owed, with its stop gap
                file = FloorFile(
                    isComplete: file.isComplete || !file.isFullScanPending,
                    isFullScanPending: file.isFullScanPending,
                    fullScanStopGap: file.fullScanStopGap
                )
            }
            file.walletTag = walletTag
        }
    }

    /// Raises the floor of `account` to `index`. A floor never goes down.
    func raise(walletIndex: Int, account: OnchainAccount, to index: UInt32) throws {
        _ = try update(walletIndex) { file in
            let key = Self.key(account)
            guard file.floors[key].map({ $0 < index }) ?? true else { return }
            file.floors[key] = index
        }
    }

    /// Writes that a full scan is owed, or that it was done. A scan that is already owed keeps the wider stop gap.
    @discardableResult
    func setFullScanPending(walletIndex: Int, _ isPending: Bool, stopGap: UInt32? = nil) throws -> OnchainRevealFloors {
        try update(walletIndex) { file in
            let owedGap = file.isFullScanPending ? file.fullScanStopGap : nil
            file.isFullScanPending = isPending
            file.fullScanStopGap = isPending ? OnchainPendingFullScan.wider(owedGap, stopGap) : nil
        }
    }

    /// Forgets the floors of a wallet that was wiped.
    func clear(walletIndex: Int) throws {
        try lock.withLock {
            do {
                try FileManager.default.removeItem(at: fileUrl(walletIndex))
            } catch CocoaError.fileNoSuchFile {
                return
            }
        }
    }

    // MARK: - File

    private static let context = "OnchainRevealFloorStore"

    /// The highest index a derivation path has.
    static let maxIndex = UInt32(Int32.max)

    fileprivate struct FloorFile: Codable, Equatable {
        var walletTag: String?
        var floors: [String: UInt32] = [:]
        var isComplete = true
        var isFullScanPending = false
        var fullScanStopGap: UInt32?

        var floorsByAccount: OnchainRevealFloors {
            var result = OnchainRevealFloors(
                walletTag: walletTag, isComplete: isComplete, isFullScanPending: isFullScanPending, fullScanStopGap: fullScanStopGap
            )
            for (key, index) in floors {
                guard let account = OnchainRevealFloorStore.account(key) else {
                    Logger.error("Skipping reveal floor with unknown account '\(key)'", context: OnchainRevealFloorStore.context)
                    continue
                }
                // The service only writes indexes the wallet took. One it cannot take was not written by it, so the
                // real floor of the account is not known.
                guard index <= OnchainRevealFloorStore.maxIndex else {
                    Logger.error("Skipping reveal floor \(index) of '\(key)'", context: OnchainRevealFloorStore.context)
                    result.isComplete = false
                    continue
                }
                result.floors[account] = index
            }
            return result
        }
    }

    private func update(_ walletIndex: Int, _ change: (inout FloorFile) -> Void) throws -> OnchainRevealFloors {
        try lock.withLock {
            let stored = try read(walletIndex)
            var file = stored
            change(&file)
            if file != stored {
                try write(file, walletIndex)
            }
            return file.floorsByAccount
        }
    }

    private func read(_ walletIndex: Int) throws -> FloorFile {
        let data: Data
        do {
            data = try Data(contentsOf: fileUrl(walletIndex))
        } catch CocoaError.fileReadNoSuchFile {
            return FloorFile()
        }
        do {
            return try JSONDecoder().decode(FloorFile.self, from: data)
        } catch {
            Logger.error("Replacing unreadable reveal floors of wallet \(walletIndex): \(error)", context: Self.context)
            let file = FloorFile(isComplete: false)
            try write(file, walletIndex)
            return file
        }
    }

    /// The new content is on disk under another name before it takes the place of the old one, so a crash or a power
    /// cut leaves one of the two whole. A file cut short would lose every floor.
    private func write(_ file: FloorFile, _ walletIndex: Int) throws {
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
    }

    private static func posixError() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func key(_ account: OnchainAccount) -> String {
        "\(account.addressType.stringValue):\(account.accountIndex)"
    }

    private static func account(_ key: String) -> OnchainAccount? {
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let addressType = AddressType.from(string: String(parts[0])), let accountIndex = UInt32(parts[1]) else {
            return nil
        }
        return OnchainAccount(addressType: addressType, accountIndex: accountIndex)
    }
}

/// Only `floors` has to be there, so that a file from a version with fewer fields is not taken for an unreadable one.
private extension OnchainRevealFloorStore.FloorFile {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            walletTag: container.decodeIfPresent(String.self, forKey: .walletTag),
            floors: container.decode([String: UInt32].self, forKey: .floors),
            isComplete: container.decodeIfPresent(Bool.self, forKey: .isComplete) ?? true,
            isFullScanPending: container.decodeIfPresent(Bool.self, forKey: .isFullScanPending) ?? false,
            fullScanStopGap: container.decodeIfPresent(UInt32.self, forKey: .fullScanStopGap)
        )
    }
}
