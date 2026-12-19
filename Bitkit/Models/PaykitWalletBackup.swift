import Foundation
import os

/// Paykit v0.2's wallet as the wallet backup holds it: the App ID, the SDK's own backup and the outcomes the host handled.
/// Bitkit Android reads and writes the same JSON.
struct PaykitWalletBackup: Codable, Equatable {
    /// The installation's App ID in lowercase hex, which the restore needs beside the bytes.
    let appId: String
    /// The SDK's backup in base64.
    let state: String
    /// The strongest outcome handled per attempt, so outcomes the restore brings back are acted on once.
    let outcomes: [String: PaykitOutcomeRank]
    /// The Pubky identity the wallet belongs to, so another identity never restores it; nil in older backups.
    let identity: String?

    private enum CodingKeys: String, CodingKey {
        case appId, state, outcomes, identity
    }

    /// Android writes the ranks by its enum's names.
    private static let names: [PaykitOutcomeRank: String] = [.open: "OPEN", .needsCheck: "NEEDS_CHECK", .failed: "FAILED", .paid: "PAID"]

    init(appId: String, state: String, outcomes: [String: PaykitOutcomeRank] = [:], identity: String? = nil) {
        self.appId = appId
        self.state = state
        self.outcomes = outcomes
        self.identity = identity
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appId = try container.decode(String.self, forKey: .appId)
        state = try container.decode(String.self, forKey: .state)
        let named = try container.decodeIfPresent([String: String].self, forKey: .outcomes) ?? [:]
        outcomes = try named.mapValues { name in
            guard let rank = Self.names.first(where: { $0.value == name })?.key else {
                throw DecodingError.dataCorruptedError(forKey: .outcomes, in: container, debugDescription: "Unknown outcome rank \(name)")
            }
            return rank
        }
        identity = try container.decodeIfPresent(String.self, forKey: .identity)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(appId, forKey: .appId)
        try container.encode(state, forKey: .state)
        try container.encode(outcomes.mapValues { Self.names[$0] ?? "OPEN" }, forKey: .outcomes)
        try container.encodeIfPresent(identity, forKey: .identity)
    }
}

/// The latest Paykit wallet backup: what the last upload or restore held, so an upload taken while the wallet is closed
/// writes it back unchanged, and whether a restore still waits to install it. In the keychain, which the wipe clears.
struct PaykitWalletBackupRecord: Codable, Equatable {
    var backup: PaykitWalletBackup
    /// Set by a wallet restore; the wallet is restored from `backup` once the user says who has the device it came from.
    var restorePending = false

    struct Storage {
        var load: () throws -> Data?
        private let write: (Data) throws -> Void
        /// Counts the writes, so a reader can tell a write that left the same bytes behind from none. Each write runs under
        /// it, so a compare and its write can't interleave with another.
        private let writes = OSAllocatedUnfairLock(initialState: 0)

        init(load: @escaping () throws -> Data?, save: @escaping (Data) throws -> Void) {
            self.load = load
            write = save
        }

        var writeCount: Int {
            writes.withLock { $0 }
        }

        func save(_ data: Data) throws {
            try writes.withLockUnchecked { count in
                count += 1
                try write(data)
            }
        }

        /// Writes `data` only when nothing wrote since `writeCount` read `expected`; false when something did.
        func save(_ data: Data, ifWriteCount expected: Int) throws -> Bool {
            try writes.withLockUnchecked { count in
                guard count == expected else { return false }
                count += 1
                try write(data)
                return true
            }
        }

        static let keychain = Storage(
            load: { try Keychain.load(key: .paykitWalletBackup) },
            save: { try Keychain.upsert(key: .paykitWalletBackup, data: $0) }
        )
    }

    /// Kept when the stored backup had no Paykit wallet, so it isn't read again for every upload.
    private static let noneStored = Data("none".utf8)

    static func load(from storage: Storage = .keychain) throws -> Self? {
        try decoded(storage.load())
    }

    private static func decoded(_ data: Data?) throws -> Self? {
        guard let data, data != noneStored else { return nil }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func save(to storage: Storage = .keychain) throws {
        try storage.save(JSONEncoder().encode(self))
    }

    /// Saves only when nothing wrote to `storage` since `writeCount` read `expected`.
    func save(to storage: Storage, ifWriteCount expected: Int) throws -> Bool {
        try storage.save(JSONEncoder().encode(self), ifWriteCount: expected)
    }

    /// The identity leaving this device takes its wallet backup with it, and the stored backup's isn't read back while no
    /// wallet is open. An abandoned sign-up leaves a restore that waits
    /// (`keepingPendingRestore`): it belongs to the identity it names, which would otherwise enroll anew at its sign-in.
    static func forget(keepingPendingRestore: Bool = false, storage: Storage = .keychain) throws {
        if keepingPendingRestore, try load(from: storage)?.restorePending == true {
            return
        }
        try storage.save(noneStored)
    }

    /// What the wallet backup writes: a waiting restore's backup, else the open wallet's (saved as the latest), else the
    /// latest one. With none kept here, the stored backup's is read and kept: an upload never writes none over one it
    /// hasn't read.
    static func forUpload(
        storage: Storage = .keychain,
        open: () async throws -> PaykitWalletBackup?,
        stored: () async throws -> Data?
    ) async throws -> PaykitWalletBackup? {
        while true {
            let writesAtStart = storage.writeCount
            let kept = try storage.load()
            let record = try decoded(kept)
            if record?.restorePending == true {
                return record?.backup
            }
            let fresh = try await open()
            // A sign-out, restore or wallet that wrote meanwhile wins, even one that wrote the same bytes back: the upload
            // starts again from what it wrote. Each write compares under the storage's lock.
            if let fresh {
                guard try Self(backup: fresh).save(to: storage, ifWriteCount: writesAtStart) else { continue }
                return fresh
            }
            guard storage.writeCount == writesAtStart else { continue }
            if let record {
                return record.backup
            }
            guard kept != noneStored else { return nil }
            let data = try await stored()
            // A stored backup that can't be read throws rather than counting as one without a wallet.
            guard let data, let backup = try JSONDecoder().decode(StoredFields.self, from: data).paykitWallet else {
                guard try storage.save(noneStored, ifWriteCount: writesAtStart) else { continue }
                return nil
            }
            guard try Self(backup: backup).save(to: storage, ifWriteCount: writesAtStart) else { continue }
            return backup
        }
    }

    private struct StoredFields: Decodable {
        let paykitWallet: PaykitWalletBackup?
    }
}
