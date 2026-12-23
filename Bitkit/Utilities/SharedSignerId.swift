import Foundation
import Security

/// The ID Bitkit signs a Pubky Ring pubky's account with, shared with Ring on this phone in the `pubky.shared` keychain
/// access group. The account's public `identity.json` names its signer's ID, so Ring can tell that it is this Bitkit and
/// offer to manage the pubky itself. Kept apart from `SharedPubkyKeychain`, whose every account Ring takes for a pubky
/// made in Bitkit. As there, each build writes and deletes only the accounts with its own source app's prefix.
enum SharedSignerId {
    /// Under test, records live under their own service so a suite never touches the records Pubky Ring reads.
    static let service = Env.isUnitTest ? "unit-tests.pubky.signer.v1" : "pubky.signer.v1"
    private static let accountPrefix = "\(SharedPubkyKeychain.ownSourceApp):"
    /// Every build used to write under this one, now only the released app's.
    private static let formerAccountPrefix = "to.bitkit:"

    private static let baseQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccessGroup as String: Env.sharedKeychainGroup,
    ]

    private static func query(_ pubky: String, prefix: String = accountPrefix) -> [String: Any] {
        let key = PubkyPublicKeyFormat.normalized(pubky).map { String($0.dropFirst("pubky".count)) } ?? pubky
        return baseQuery.merging([kSecAttrAccount as String: prefix + key]) { $1 }
    }

    static func shared(for pubky: String) -> String? {
        value(query(pubky))
    }

    private static func value(_ query: [String: Any]) -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Writes only what differs. Best effort: an entry that can't be written now is written at the next start.
    static func share(_ signerId: Data, for pubky: String) {
        let former = query(pubky, prefix: formerAccountPrefix)
        if formerAccountPrefix != accountPrefix, value(former) == signerId.hex {
            SecItemDelete(former as CFDictionary)
        }
        guard shared(for: pubky) != signerId.hex else { return }
        let data = Data(signerId.hex.utf8)
        var item = query(pubky)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrSynchronizable as String] = false
        item[kSecValueData as String] = data
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(pubky) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        if status != errSecSuccess {
            Logger.error("Failed to share a signer ID. \(status.description)", context: "SharedSignerId")
        }
    }

    static func remove(for pubky: String) {
        SecItemDelete(query(pubky) as CFDictionary)
    }

    static func removeAll() {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [[String: Any]] else { return }
        for case let account as String in items.map({ $0[kSecAttrAccount as String] }) where account.hasPrefix(accountPrefix) {
            SecItemDelete(baseQuery.merging([kSecAttrAccount as String: account]) { $1 } as CFDictionary)
        }
    }
}
