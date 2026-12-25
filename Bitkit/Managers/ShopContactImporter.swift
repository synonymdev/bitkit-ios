import Combine
import Foundation
import enum Paykit.StorageError

@MainActor
final class ShopContactImporter {
    static let markerPath = "/pub/pubky.app/migrations/seller-auto-follow/v1/"
    static let shopPath = "/pub/pubky.app/marketplace/v1/shop.json"
    static let pageSize: UInt16 = 10

    private let listPage: (String, String?, UInt16) async throws -> [String]
    private let fetchFile: (String, UInt64) async throws -> Data
    private let saveContacts: ([String], String, @escaping @Sendable () async -> Bool) async throws -> Bool
    private var owner: String?
    private var cursor: String?
    private var handled: Set<String> = []
    /// Sellers whose marker or storefront was read and doesn't count. The listing doesn't tell when one changed, so they are
    /// read again at the next launch or sign-in.
    private var refused: Set<String> = []
    private var refreshPending = false
    /// The generation of the import running now; a reset starts a new generation, whose import runs even while a cancelled
    /// one's read still waits.
    private var runningGeneration: UUID?
    private var generation = UUID()

    init(
        listPage: @escaping (String, String?, UInt16) async throws -> [String] = PubkyService.listPublicDirectoryPage,
        fetchFile: @escaping (String, UInt64) async throws -> Data = PubkyService.fetchFile,
        saveContacts: @escaping ([String], String, @escaping @Sendable () async -> Bool) async throws -> Bool = ShopContactImporter
            .saveContacts(to: PaykitWalletContacts.shared)
    ) {
        self.listPage = listPage
        self.fetchFile = fetchFile
        self.saveContacts = saveContacts
    }

    /// Saves the sellers that are neither contacts already, deleted by the user nor blocked, and returns whether it saved any.
    /// `readDeletions` adds what the user deleted on another device, before each seller; when it fails no more are saved.
    nonisolated static func saveContacts(
        to host: any PaykitContactsHost, deleted: DeletedContacts = DeletedContacts(),
        readDeletions: @escaping @Sendable () async throws -> Void = { try await BackupService.shared.mergeStoredDeletedContacts() }
    ) -> ([String], String, @escaping @Sendable () async -> Bool) async throws -> Bool {
        { publicKeys, owner, isStillCurrent in
            guard !publicKeys.isEmpty else { return false }
            let saved = try await Set(host.contacts().map { PubkyPublicKeyFormat.normalized($0.publicKey) ?? $0.publicKey })
            let new = publicKeys.filter {
                !saved.contains(PubkyPublicKeyFormat.normalized($0) ?? $0) && !deleted.contains($0, of: owner)
            }
            guard !new.isEmpty else { return false }
            var changed = false
            for publicKey in new {
                try Task.checkCancellation()
                try await readDeletions()
                // Read for each seller: the user can delete one while the page is saved.
                if try await host.saveContactUnlessBlocked(
                    publicKey: publicKey, isDeleted: { deleted.contains(publicKey, of: owner) }, isStillCurrent: isStillCurrent
                ) {
                    changed = true
                }
            }
            return changed
        }
    }

    func reset() {
        owner = nil
        cursor = nil
        handled = []
        refused = []
        refreshPending = false
        generation = UUID()
    }

    func importPage(
        publicKey: String,
        refreshContacts: () async throws -> Void = {},
        isStillCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Bool {
        if owner != publicKey, runningGeneration != generation {
            reset()
            owner = publicKey
        }
        guard runningGeneration != generation else { return false }
        let generation = generation
        runningGeneration = generation
        defer {
            if runningGeneration == generation {
                runningGeneration = nil
            }
        }
        let isCurrent: @MainActor @Sendable () -> Bool = { self.generation == generation && isStillCurrent() }
        try requireCurrent(isCurrent)
        if refreshPending {
            try await refreshContacts()
            try requireCurrent(isCurrent)
            refreshPending = false
        }
        guard let normalized = PubkyPublicKeyFormat.normalized(publicKey) else { throw PubkyServiceError.identityChanged }
        let buyer = String(normalized.dropFirst(5))
        let root = "pubky://\(buyer)\(Self.markerPath)"
        let page = try await listPage(root, cursor, Self.pageSize)
        try requireCurrent(isCurrent)
        var sellers: [String] = []
        for uri in page {
            try requireCurrent(isCurrent)
            guard uri.hasPrefix(root), uri.hasSuffix(".json") else { continue }
            let seller = String(uri.dropFirst(root.count).dropLast(5))
            guard seller.count == 52, PubkyPublicKeyFormat.normalized(seller) == "pubky\(seller)",
                  seller != buyer, !handled.contains(seller), !refused.contains(seller), !sellers.contains(seller)
            else { continue }
            do {
                let marker = try await fetchFile(uri, 4096)
                try requireCurrent(isCurrent)
                guard SellerMarker.isValid(marker, seller: seller) else {
                    refused.insert(seller)
                    continue
                }
                let shop = try await fetchFile("pubky://\(seller)\(Self.shopPath)", 65536)
                try requireCurrent(isCurrent)
                if Storefront.isValid(shop, seller: seller) {
                    sellers.append(seller)
                } else {
                    refused.insert(seller)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        try requireCurrent(isCurrent)
        // A cancelled write may have committed; refresh before further discovery on retry.
        refreshPending = !sellers.isEmpty
        let changed = try await saveContacts(sellers.map { "pubky\($0)" }, publicKey, { await isCurrent() })
        try requireCurrent(isCurrent)
        if refreshPending {
            try await refreshContacts()
            try requireCurrent(isCurrent)
            refreshPending = false
        }
        handled.formUnion(sellers)
        cursor = page.last
        return changed
    }

    private func requireCurrent(_ isStillCurrent: () -> Bool) throws {
        try Task.checkCancellation()
        guard isStillCurrent() else { throw PubkyServiceError.identityChanged }
    }
}

/// The contacts each identity deleted, so the Shop import doesn't bring a deleted seller back and no Allowance pays one who is
/// still deleted. The metadata backup carries them to the wallet's other devices. Shared across actors: every read-modify-write
/// holds `lock`.
struct DeletedContacts {
    static let key = "deletedContacts"
    private static let lock = NSLock()
    private nonisolated(unsafe) static let changed = PassthroughSubject<Void, Never>()
    private nonisolated(unsafe) static var additionCount = 0
    var defaults: UserDefaults = .standard

    /// Fires when the user deletes a contact or adds one back.
    static var changedPublisher: AnyPublisher<Void, Never> {
        changed.eraseToAnyPublisher()
    }

    /// How often deletions were added since the app started, also of contacts who were on the list already.
    static var additions: Int {
        lock.withLock { additionCount }
    }

    var all: [String: [String]] {
        stored
    }

    func contains(_ publicKey: String, of owner: String) -> Bool {
        stored[Self.normalized(owner)]?.contains(Self.normalized(publicKey)) == true
    }

    func contains(_ peer: Data, of owner: String) -> Bool {
        (try? PaykitWalletContacts.publicKey(peer)).map { contains($0, of: owner) } ?? false
    }

    /// Throws when it can't be stored, and the contact mustn't be deleted then.
    func add(_ publicKey: String, of owner: String) throws {
        Self.countAddition()
        // A read answers from memory, so only `synchronize` tells.
        if update([owner], { _, keys in keys.insert(Self.normalized(publicKey)) }), !defaults.synchronize() {
            _ = update([owner]) { _, keys in keys.remove(Self.normalized(publicKey)) }
            throw StorageError.Unavailable
        }
        // Also for one listed before: the backup may not have them, as when another device added them back since.
        Self.changed.send()
    }

    func remove(_ publicKey: String, of owner: String) {
        if update([owner], { _, keys in keys.remove(Self.normalized(publicKey)) }) {
            Self.changed.send()
        }
    }

    /// Adds the contacts a backup or another device has as deleted. One the user added back since stays a contact: the list only
    /// tells of those the wallet doesn't have. Returns whether it added any.
    @discardableResult
    func merge(_ others: [String: [String]]) -> Bool {
        if !others.isEmpty {
            Self.countAddition()
        }
        return update(Array(others.keys)) { owner, keys in keys.formUnion((others[owner] ?? []).map(Self.normalized)) }
    }

    /// Before the list has them, so whoever finds them on it has the new count.
    private static func countAddition() {
        lock.withLock { additionCount += 1 }
    }

    private var stored: [String: [String]] {
        defaults.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
    }

    /// Returns whether anything changed.
    private func update(_ owners: [String], _ change: (_ owner: String, _ keys: inout Set<String>) -> Void) -> Bool {
        Self.lock.withLock {
            let before = stored
            var all = before
            for owner in owners {
                var keys = Set(all[Self.normalized(owner)] ?? [])
                change(owner, &keys)
                all[Self.normalized(owner)] = keys.isEmpty ? nil : keys.sorted()
            }
            guard all != before else { return false }
            defaults.set(all, forKey: Self.key)
            return true
        }
    }

    private static func normalized(_ publicKey: String) -> String {
        PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
    }
}

private struct SellerMarker: Decodable {
    let seller: String
    let completedAt: Int64

    static func isValid(_ data: Data, seller: String) -> Bool {
        guard let marker = try? JSONDecoder().decode(Self.self, from: data) else { return false }
        return marker.seller == seller && marker.completedAt > 0
    }
}

private struct Storefront: Decodable {
    let schemaVersion: Int
    let recordType: String
    let ownerPubky: String

    /// A storefront identifies a seller, not the app that wrote the buyer's marker.
    static func isValid(_ data: Data, seller: String) -> Bool {
        guard let shop = try? JSONDecoder().decode(Self.self, from: data) else { return false }
        return shop.schemaVersion == 1 && shop.recordType == "shop" && shop.ownerPubky == seller
    }
}
