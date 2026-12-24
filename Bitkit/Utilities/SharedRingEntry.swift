import Foundation
import Security

/// What Bitkit tells Pubky Ring on this phone about a pubky linked from it, in the `pubky.shared` keychain access group. Kept
/// apart from `SharedPubkyKeychain`, whose every account Ring takes for a pubky made in Bitkit. As there, each build writes and
/// deletes only the accounts with its own source app's prefix.
struct SharedRingEntry {
    /// The ID in hex that Bitkit signs the pubky's account with, while it does. The account's public `identity.json` names its
    /// signer's ID, so Ring can tell that it is this Bitkit and offer to manage the pubky itself.
    static let signerId = SharedRingEntry("pubky.signer.v1")
    /// Bitkit's App ID and client ID, "<App ID in hex>:<client ID>", until the pubky leaves. Nothing public tells whose App ID it
    /// is, so once Ring manages the pubky it can name Bitkit in its list of apps only by this.
    static let app = SharedRingEntry("pubky.paykit-app.v1")

    private static let accountPrefix = "\(SharedPubkyKeychain.ownSourceApp):"

    let service: String

    /// Under test, records live under their own service so a suite never touches the records Pubky Ring reads.
    private init(_ service: String) {
        self.service = Env.isUnitTest ? "unit-tests.\(service)" : service
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: Env.sharedKeychainGroup,
        ]
    }

    private func query(_ pubky: String) -> [String: Any] {
        let key = PubkyPublicKeyFormat.normalized(pubky).map { String($0.dropFirst("pubky".count)) } ?? pubky
        return baseQuery.merging([kSecAttrAccount as String: Self.accountPrefix + key]) { $1 }
    }

    func shared(for pubky: String) -> String? {
        var query = query(pubky)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Writes only what differs. Best effort: an entry that can't be written now is written at the next start.
    func share(_ value: String, for pubky: String) {
        guard shared(for: pubky) != value else { return }
        let data = Data(value.utf8)
        var item = query(pubky)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrSynchronizable as String] = false
        item[kSecValueData as String] = data
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(pubky) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        if status != errSecSuccess {
            Logger.error("Failed to share an entry under \(service). \(status.description)", context: "SharedRingEntry")
        }
    }

    func remove(for pubky: String) {
        SecItemDelete(query(pubky) as CFDictionary)
    }

    static func removeAll() {
        for entry in [signerId, app] {
            var query = entry.baseQuery
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitAll
            var result: AnyObject?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [[String: Any]] else { continue }
            for case let account as String in items.map({ $0[kSecAttrAccount as String] }) where account.hasPrefix(accountPrefix) {
                SecItemDelete(entry.baseQuery.merging([kSecAttrAccount as String: account]) { $1 } as CFDictionary)
            }
        }
    }
}
