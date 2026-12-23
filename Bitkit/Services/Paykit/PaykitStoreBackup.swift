import Foundation

/// Paykit's own backup of each identity's wallet, as the wallet backup keeps it under a key of its own, in the format both
/// apps share. A wallet restored from it is the same Paykit app as before, so its Allowances go on. It holds that wallet's
/// keys: it is never logged, and never saved on this device.
struct PaykitStoreBackup: Codable, Equatable {
    static let currentVersion = 1
    /// The backup server takes 20 MB in one request.
    static let maxSize = 15_000_000

    /// How far a wallet had read its feed.
    struct Cursor: Codable, Comparable {
        let generation: UInt64
        let sequence: UInt64

        static func < (one: Self, other: Self) -> Bool {
            (one.generation, one.sequence) < (other.generation, other.sequence)
        }
    }

    struct Store: Codable, Equatable {
        /// In lowercase hex, as Paykit's `restore` needs it beside the bytes.
        let appId: String
        let generation: UInt64
        let sequence: UInt64
        let data: Data

        init(appId: Data, cursor: Cursor, data: Data) {
            self.appId = appId.hex
            generation = cursor.generation
            sequence = cursor.sequence
            self.data = data
        }

        var cursor: Cursor {
            Cursor(generation: generation, sequence: sequence)
        }
    }

    enum Refusal: Error {
        /// A later version of the app wrote the stored copy.
        case newerVersion
        /// The stored copy is of the same Paykit app, further on.
        case olderStore
        case tooLarge
    }

    private(set) var version = Self.currentVersion
    /// In Unix milliseconds.
    private(set) var createdAt: UInt64 = 0
    /// By the identity's public key in lowercase hex.
    private var stores: [String: Store] = [:]

    init() {}

    /// A stored copy that can't be read counts as an empty one. Throws for one a later version of the app wrote.
    init(stored: Data) throws {
        struct Version: Decodable { let version: Int }
        let decoder = JSONDecoder()
        if let version = try? decoder.decode(Version.self, from: stored).version, version > Self.currentVersion {
            throw Refusal.newerVersion
        }
        self = (try? decoder.decode(Self.self, from: stored)) ?? Self()
    }

    func store(of identity: Data) -> Store? {
        stores[identity.hex]
    }

    /// Puts `store` in the place of the one `identity` has, and leaves those of other identities.
    mutating func set(_ store: Store, of identity: Data, at now: Date = Date()) throws {
        if let stored = self.store(of: identity), stored.appId == store.appId, stored.cursor > store.cursor {
            throw Refusal.olderStore
        }
        stores[identity.hex] = store
        createdAt = UInt64(now.timeIntervalSince1970 * 1000)
    }

    func encoded() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maxSize else { throw Refusal.tooLarge }
        return data
    }
}
