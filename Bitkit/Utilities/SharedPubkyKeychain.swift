import Foundation
import Security

/// Cross-app pubky records in the `pubky.shared` keychain access group.
///
/// Every app on the Apple team owns the accounts carrying its own `<sourceApp>:` prefix: it writes and
/// deletes only those, always per account and never service-wide. Foreign records are read-only, and a
/// secret is loaded just-in-time for the one account being used, never enumerated.
enum SharedPubkyKeychain {
    /// Under test, records live under their own service so a suite never touches the records Pubky Ring reads.
    static let service = Env.isUnitTest ? "unit-tests.pubky.shared.v1" : "pubky.shared.v1"
    static let ringSourceApp = "app.pubkyring"
    /// Bitkit Android's applicationId for the network, so a test build never touches the mainnet record.
    static let ownSourceApp: String = switch Env.network {
    case .bitcoin: "to.bitkit"
    case .testnet, .signet: "to.bitkit.tnet"
    case .regtest: "to.bitkit.dev"
    }

    private static let pubkyPrefix = "pubky"
    /// Held while Bitkit's own record is published, from the read of its key on, and while its records are removed.
    private static let ownRecords = NSLock()

    private static func account(sourceApp: String, pubky: String) -> String {
        "\(sourceApp):\(pubky)"
    }

    private static let baseQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccessGroup as String: Env.sharedKeychainGroup,
    ]

    private static func accounts(withPrefix prefix: String) -> [String] {
        (try? readAccounts(withPrefix: prefix)) ?? []
    }

    /// Throws where the records can't be read, which `accounts` answers like none.
    private static func readAccounts(withPrefix prefix: String) throws -> [String] {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw KeychainError.failedToLoad
        }

        return items.compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { $0.hasPrefix(prefix) }
    }

    static func readRingIdentities() throws -> [String] {
        let prefix = "\(ringSourceApp):"
        return try readAccounts(withPrefix: prefix).map { String($0.dropFirst(prefix.count)) }
    }

    /// Bare z32 pubkys published by Pubky Ring.
    static func listRingIdentities() -> [String] {
        let prefix = "\(ringSourceApp):"
        return accounts(withPrefix: prefix).map { String($0.dropFirst(prefix.count)) }
    }

    static func derivedPubky(fromSecretKeyHex secretKeyHex: String) throws -> String {
        let rawKey = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
        return rawKey.hasPrefix(pubkyPrefix) ? String(rawKey.dropFirst(pubkyPrefix.count)) : rawKey
    }

    static func isValidSecret(_ hex: String, pubky: String) -> Bool {
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
            return false
        }
        return (try? derivedPubky(fromSecretKeyHex: hex)) == pubky
    }

    /// Reads one record's secret, returning it only when it really is the secret for `pubky`.
    static func loadSecret(sourceApp: String, pubky: String) -> String? {
        try? readSecret(sourceApp: sourceApp, pubky: pubky)
    }

    static func readSecret(
        sourceApp: String,
        pubky: String,
        copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
    ) throws -> String? {
        var query = baseQuery
        query[kSecAttrAccount as String] = account(sourceApp: sourceApp, pubky: pubky)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess,
              let data = result as? Data,
              let hex = String(data: data, encoding: .utf8),
              hex.count == 64, hex.allSatisfy({ $0.isHexDigit && !$0.isUppercase })
        else {
            throw KeychainError.failedToLoad
        }
        return try derivedPubky(fromSecretKeyHex: hex) == pubky ? hex : nil
    }

    /// True only when the record is provably gone; a read error means "unknown", not "removed".
    static func isDefinitelyMissing(sourceApp: String, pubky: String) -> Bool {
        var query = baseQuery
        query[kSecAttrAccount as String] = account(sourceApp: sourceApp, pubky: pubky)
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        return SecItemCopyMatching(query as CFDictionary, nil) == errSecItemNotFound
    }

    /// Publishes the record of the key that `loadSecretKey` reads and removes Bitkit's others, which a sign-out couldn't. Without a key
    /// it removes all of Bitkit's. Whoever takes the records out for good deletes the key first, so one published before that goes with
    /// them.
    static func publishOwn(delete: (CFDictionary) -> OSStatus = SecItemDelete, loadSecretKey: () throws -> String?) throws {
        ownRecords.lock()
        defer { ownRecords.unlock() }
        guard let secretKeyHex = try loadSecretKey(), !secretKeyHex.isEmpty else {
            try removeOwnRecords(delete: delete)
            return
        }
        let pubky = try derivedPubky(fromSecretKeyHex: secretKeyHex)
        publishOwn(pubky: pubky, secretKeyHex: secretKeyHex)
        do {
            try removeOwnRecords(keeping: pubky, delete: delete)
        } catch {
            Logger.warn("Failed to remove the earlier shared pubky records: \(error)", context: "SharedPubkyKeychain")
        }
    }

    static func publishOwn(pubky: String, secretKeyHex: String) {
        var query = baseQuery
        query[kSecAttrAccount as String] = account(sourceApp: ownSourceApp, pubky: pubky)

        let data = Data(secretKeyHex.utf8)
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrSynchronizable as String] = false
        item[kSecValueData as String] = data

        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }

        if status != errSecSuccess {
            Logger.error("Failed to publish shared pubky record. \(status.description)", context: "SharedPubkyKeychain")
        }
    }

    static func removeOwn(pubky: String) {
        ownRecords.lock()
        defer { ownRecords.unlock() }
        var query = baseQuery
        query[kSecAttrAccount as String] = account(sourceApp: ownSourceApp, pubky: pubky)
        SecItemDelete(query as CFDictionary)
    }

    /// Best effort: `publishOwn` removes what is left at the next start.
    static func removeAllOwn() {
        do {
            try removeAllOwnOrThrow()
        } catch {
            Logger.warn("Failed to remove the shared pubky records: \(error)", context: "SharedPubkyKeychain")
        }
    }

    /// Required local teardown must acknowledge enumeration and every owned-record deletion.
    static func removeAllOwnOrThrow(
        copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching,
        delete: (CFDictionary) -> OSStatus = SecItemDelete
    ) throws {
        ownRecords.lock()
        defer { ownRecords.unlock() }
        try removeOwnRecords(copyMatching: copyMatching, delete: delete)
    }

    private static func removeOwnRecords(
        keeping pubky: String? = nil,
        copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching,
        delete: (CFDictionary) -> OSStatus = SecItemDelete
    ) throws {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return
        }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw KeychainError.failedToLoad
        }
        let accounts = try items.map { item in
            guard let account = item[kSecAttrAccount as String] as? String else { throw KeychainError.failedToLoad }
            return account
        }
        let kept = pubky.map { account(sourceApp: ownSourceApp, pubky: $0) }
        var areRemoved = true
        for account in accounts where account.hasPrefix("\(ownSourceApp):") && account != kept {
            var item = baseQuery
            item[kSecAttrAccount as String] = account
            let result = delete(item as CFDictionary)
            areRemoved = areRemoved && (result == errSecSuccess || result == errSecItemNotFound)
        }
        guard areRemoved else { throw KeychainError.failedToDelete }
    }
}

/// The pubky Bitkit adopted from another app. Only the reference is stored; the secret stays in its owner's store.
enum AdoptedPubkyReference {
    private static let sourceAppKey = "adoptedPubkySourceApp"
    private static let pubkyKey = "adoptedPubkyPubky"

    static var current: (sourceApp: String, pubky: String)? {
        get {
            guard let sourceApp = UserDefaults.standard.string(forKey: sourceAppKey),
                  let pubky = UserDefaults.standard.string(forKey: pubkyKey)
            else {
                return nil
            }
            return (sourceApp, pubky)
        }
        set {
            UserDefaults.standard.set(newValue?.sourceApp, forKey: sourceAppKey)
            UserDefaults.standard.set(newValue?.pubky, forKey: pubkyKey)
        }
    }
}
