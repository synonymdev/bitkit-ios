import Foundation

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
    nonisolated static func saveContacts(
        to host: any PaykitContactsHost, deleted: DeletedContacts = DeletedContacts()
    ) -> ([String], String, @escaping @Sendable () async -> Bool) async throws -> Bool {
        { publicKeys, owner, isStillCurrent in
            guard !publicKeys.isEmpty else { return false }
            let saved = try await Set(host.contacts().map { PubkyPublicKeyFormat.normalized($0.publicKey) ?? $0.publicKey })
            var changed = false
            for publicKey in publicKeys where !saved.contains(PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey) {
                try Task.checkCancellation()
                guard await isStillCurrent() else { throw PubkyServiceError.identityChanged }
                // Read for each seller: the user can delete one while the page is saved.
                guard !deleted.contains(publicKey, of: owner), try await host.saveContactUnlessBlocked(publicKey: publicKey) else { continue }
                // A removal during the save may have found nothing to remove yet.
                if deleted.contains(publicKey, of: owner) {
                    try await host.removeContact(publicKey: publicKey)
                } else {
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

/// The contacts each identity deleted on this phone, so the Shop import doesn't bring a deleted seller back.
struct DeletedContacts {
    static let key = "deletedContacts"
    var defaults: UserDefaults = .standard

    func contains(_ publicKey: String, of owner: String) -> Bool {
        stored[Self.normalized(owner)]?.contains(Self.normalized(publicKey)) == true
    }

    func add(_ publicKey: String, of owner: String) {
        update(owner) { $0.insert(Self.normalized(publicKey)) }
    }

    func remove(_ publicKey: String, of owner: String) {
        update(owner) { $0.remove(Self.normalized(publicKey)) }
    }

    private var stored: [String: [String]] {
        defaults.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
    }

    private func update(_ owner: String, _ change: (inout Set<String>) -> Void) {
        var all = stored
        var keys = Set(all[Self.normalized(owner)] ?? [])
        change(&keys)
        all[Self.normalized(owner)] = keys.isEmpty ? nil : keys.sorted()
        defaults.set(all, forKey: Self.key)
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
