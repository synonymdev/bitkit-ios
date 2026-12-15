import Foundation
import VssRustClientFfi

/// Derives a wallet's VSS store id from its mnemonic and passphrase and keeps it in memory, never on disk.
///
/// A wrong store id makes the node and the backups read and write another wallet's store, so `clearCache` takes effect
/// before it returns, and a derivation in flight across a clear does not store its result.
final class VssStoreIdProvider: @unchecked Sendable {
    static let shared = VssStoreIdProvider()

    struct Secrets {
        let mnemonic: String
        /// Nil when the wallet has no passphrase; an empty one counts as none.
        let passphrase: String?
    }

    private let loadSecrets: (_ walletIndex: Int) throws -> Secrets
    private let derive: (Secrets) throws -> String

    private let lock = NSLock()
    /// Raised by every clear. A derivation keeps its result only if this is unchanged since it began.
    private var generation = 0
    private var cachedStoreIds: [Int: String] = [:]

    init(
        loadSecrets: @escaping (_ walletIndex: Int) throws -> Secrets = VssStoreIdProvider.loadSecretsFromKeychain,
        derive: @escaping (Secrets) throws -> String = VssStoreIdProvider.deriveStoreId
    ) {
        self.loadSecrets = loadSecrets
        self.derive = derive
    }

    func getVssStoreId(walletIndex: Int) async throws -> String {
        let (cached, startGeneration) = lock.withLock { (cachedStoreIds[walletIndex], generation) }
        if let cached {
            Logger.info("VSS store id: '\(cached)' (cached)", context: "VssStoreIdProvider")
            return cached
        }

        let secrets = try loadSecrets(walletIndex)
        let storeId = try derive(secrets)

        lock.withLock {
            // Cleared since the secrets were read: the caller still gets the id of the secrets it read, but it is not kept.
            guard generation == startGeneration else { return }
            cachedStoreIds[walletIndex] = storeId
        }

        Logger.info("VSS store id: '\(storeId)'", context: "VssStoreIdProvider")
        return storeId
    }

    /// Forgets every id before it returns, including the one a derivation still in flight would have stored.
    func clearCache() {
        lock.withLock {
            generation += 1
            cachedStoreIds.removeAll()
        }
    }

    func clearCache(walletIndex: Int) {
        lock.withLock {
            generation += 1
            cachedStoreIds.removeValue(forKey: walletIndex)
        }
    }

    static func loadSecretsFromKeychain(walletIndex: Int) throws -> Secrets {
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)) else {
            throw CustomServiceError.mnemonicNotFound
        }

        // Normalize empty strings to nil - empty passphrase should be treated as no passphrase
        let passphrase = try Keychain.loadString(key: .bip39Passphrase(index: walletIndex))
        return Secrets(mnemonic: mnemonic, passphrase: passphrase?.isEmpty == true ? nil : passphrase)
    }

    static func deriveStoreId(from secrets: Secrets) throws -> String {
        try vssDeriveStoreId(
            prefix: Env.vssStoreIdPrefix,
            mnemonic: secrets.mnemonic,
            passphrase: secrets.passphrase
        )
    }
}
