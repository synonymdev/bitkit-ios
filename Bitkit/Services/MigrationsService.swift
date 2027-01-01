import BitkitCore
import Foundation
import Security

// MARK: - RN Migration Keys

enum RNKeychainKey {
    case mnemonic(walletName: String)
    case passphrase(walletName: String)
    case pin

    var service: String {
        switch self {
        case let .mnemonic(walletName):
            return walletName
        case let .passphrase(walletName):
            return "\(walletName)passphrase"
        case .pin:
            return "pin"
        }
    }
}

/// Imports the seed, passphrase and PIN of the old React Native app from this phone's keychain. Nothing else of that app is
/// read, and its files stay on the phone until a wipe.
///
/// Earlier versions imported more and kept what was left to do under other `rn...` keys (`rnNeedsPostMigrationSync` and
/// the pending ones). Nothing reads those keys, so nothing waits for them.
class MigrationsService {
    static var shared = MigrationsService()

    private static let rnMigrationCompletedKey = "rnMigrationCompleted"
    private static let rnMigrationCheckedKey = "rnMigrationChecked"
    /// Set right before the seed is saved: a wallet that is found with it was imported without its PIN.
    private static let rnPinImportOwedKey = "rnPinImportOwed"

    private let fileManager = FileManager.default
    private let userDefaults: UserDefaults
    /// Throws when this app's keychain cannot be read.
    private let hasSeed: () throws -> Bool
    private let savePin: (String) throws -> Void
    private let documentsUrl: URL
    /// Instead of the entry in the React Native keychain, for a test of one that cannot be read.
    private let loadOldPhrase: (() throws -> Data?)?

    init(
        userDefaults: UserDefaults = .standard,
        documentsUrl: URL = MigrationsService.sandboxDocumentsUrl,
        hasSeed: @escaping () throws -> Bool = { try Keychain.exists(key: .bip39Mnemonic(index: 0)) },
        savePin: @escaping (String) throws -> Void = { try Keychain.upsert(key: .securityPin, data: Data($0.utf8)) },
        loadOldPhrase: (() throws -> Data?)? = nil
    ) {
        self.userDefaults = userDefaults
        self.hasSeed = hasSeed
        self.savePin = savePin
        self.documentsUrl = documentsUrl
        self.loadOldPhrase = loadOldPhrase
    }

    /// Tests get their own directory, as for `InstallationMarker`: a wipe deletes files here.
    private static var sandboxDocumentsUrl: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return Env.isUnitTest ? documents.appendingPathComponent("unit-tests") : documents
    }

    private var rnNetworkString: String {
        switch Env.network {
        case .bitcoin:
            return "bitcoin"
        case .regtest:
            return "bitcoinRegtest"
        case .testnet:
            return "bitcoinTestnet"
        case .signet:
            return "signet"
        }
    }

    private let rnWalletName = "wallet0"
}

// MARK: - RN Keychain Access

extension MigrationsService {
    func loadFromRNKeychain(key: RNKeychainKey) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: key.service,
            kSecAttrAccount as String: key.service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: kCFBooleanTrue!,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var dataTypeRef: AnyObject?
        var status = SecItemCopyMatching(query as CFDictionary, &dataTypeRef)

        // RN keychain library may store items without kSecAttrAccount in some versions
        if status == errSecItemNotFound {
            let queryWithoutAccount: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: key.service,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
                kSecReturnData as String: kCFBooleanTrue!,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            status = SecItemCopyMatching(queryWithoutAccount as CFDictionary, &dataTypeRef)
        }

        if status == errSecItemNotFound {
            Logger.debug("RN keychain key '\(key.service)' not found", context: "Migration")
            return nil
        }

        if status != noErr {
            Logger.error("Failed to load RN keychain key '\(key.service)': \(status)", context: "Migration")
            throw KeychainError.failedToLoad
        }

        Logger.debug("RN keychain key '\(key.service)' loaded successfully", context: "Migration")
        // Nil means that there is no entry
        return dataTypeRef as? Data ?? Data()
    }

    func loadStringFromRNKeychain(key: RNKeychainKey) throws -> String? {
        guard let data = try loadFromRNKeychain(key: key) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - RN Migration Detection & Execution

enum RNMigrationError: Error {
    /// Nothing was imported.
    case passphraseUnreadable
}

extension MigrationsService {
    var isMigrationChecked: Bool {
        userDefaults.bool(forKey: Self.rnMigrationCheckedKey)
    }

    /// Throws when the React Native keychain cannot be read.
    func hasRNMnemonic() throws -> Bool {
        try loadStringFromRNKeychain(key: .mnemonic(walletName: rnWalletName))?.isEmpty == false
    }

    func hasRNWalletData() -> Bool {
        do {
            return try hasRNMnemonic()
        } catch {
            Logger.error("Error checking for RN wallet data: \(error)", context: "Migration")
            return false
        }
    }

    enum NativeWallet {
        case none, found, foundAndPinImported
    }

    /// Ends the check when this app has a wallet, and finishes an import that stopped before its PIN.
    /// Throws when the keychain cannot be read, and leaves all of it to the next launch.
    func checkNativeWallet() throws -> NativeWallet {
        guard try hasSeed() else { return .none }
        let isPinImported = try finishInterruptedImport()
        markMigrationChecked()
        return isPinImported ? .foundAndPinImported : .found
    }

    /// Ends the check after an import that failed, and answers whether its wallet was saved all the same. Throws when the
    /// keychain cannot be read, and leaves the check to the next launch.
    func endFailedImport() throws -> Bool {
        let isSaved = try hasSeed()
        markMigrationChecked()
        return isSaved
    }

    func hasRNMmkvData() -> Bool {
        fileManager.fileExists(atPath: documentsUrl.appendingPathComponent("mmkv/mmkv.default").path)
    }

    func hasRNLdkData() -> Bool {
        let rnLdkAccountPath = documentsUrl.appendingPathComponent("ldk/\(rnWalletName)\(rnNetworkString)ldkaccountv3")
        let channelManagerPath = rnLdkAccountPath.appendingPathComponent("channel_manager.bin")
        let exists = fileManager.fileExists(atPath: channelManagerPath.path)
        Logger.debug("RN LDK path: \(rnLdkAccountPath.path), channel_manager exists: \(exists)", context: "Migration")
        return exists
    }

    /// Returns true if RN keychain has mnemonic but RN app files don't exist.
    /// This indicates an orphaned keychain from a deleted RN app install.
    func hasOrphanedRNKeychain() -> Bool {
        do {
            return try checkOrphanedRNKeychain()
        } catch {
            Logger.error("Error checking for an orphaned RN keychain: \(error)", context: "Migration")
            return false
        }
    }

    /// Throws when the React Native keychain cannot be read, which may hide an orphaned seed.
    func checkOrphanedRNKeychain() throws -> Bool {
        // Check if RN keychain has mnemonic
        guard try hasRNMnemonic() else {
            return false
        }

        // If keychain has mnemonic, check if RN app files exist
        // RN app would have created MMKV or LDK files if it was actually used
        let hasRNFiles = hasRNMmkvData() || hasRNLdkData()

        // Orphaned = has keychain data but no app files
        let isOrphaned = !hasRNFiles
        if isOrphaned {
            Logger.warn("Detected orphaned RN keychain (mnemonic exists but no MMKV/LDK files)", context: "Migration")
        }
        return isOrphaned
    }

    /// Reads the React Native seed and its passphrase, both checked, before anything is written. `saveSeed` puts them
    /// into the keychain and runs `beforeSave` when nothing but the save is left; this file is also compiled into the
    /// tests, which cannot.
    func migrateFromReactNative(
        saveSeed: (_ mnemonic: String, _ passphrase: String?, _ beforeSave: () -> Void) async throws -> Void
    ) async throws {
        Logger.info("Starting RN migration", context: "Migration")

        let mnemonic = try readRNMnemonic()
        let passphrase = try Self.rnPassphrase { try loadFromRNKeychain(key: .passphrase(walletName: rnWalletName)) }
        try await saveSeed(mnemonic, passphrase) { userDefaults.set(true, forKey: Self.rnPinImportOwedKey) }
        try finishImport()
    }

    /// For a wallet that is there before the migration was checked: imports the PIN when the app died between the seed and
    /// the PIN, and answers whether it did. Another wallet than the old one never gets the old PIN, and a PIN that is here
    /// stays. One that cannot be saved does not keep the user from the wallet. Throws when a keychain cannot be read.
    func finishInterruptedImport() throws -> Bool {
        guard userDefaults.bool(forKey: Self.rnPinImportOwedKey), try hasSameWalletAsRN() else { return false }
        let hasPin = try Keychain.exists(key: .securityPin)
        do {
            try finishImport(importsPin: !hasPin)
            return true
        } catch {
            Logger.error("Failed to import the RN PIN: \(error)", context: "Migration")
            return false
        }
    }

    /// A PIN that cannot be read or saved is not tried again: the import ends without it, and the old phrase and passphrase,
    /// which would outlive a wipe, go all the same. The error is thrown after that.
    private func finishImport(importsPin: Bool = true) throws {
        let pin = Result {
            if importsPin {
                try migratePin()
            }
        }
        userDefaults.set(true, forKey: Self.rnMigrationCompletedKey)
        markMigrationChecked()
        removeImportedRNKeychain()
        try pin.get()
        Logger.info("RN migration completed", context: "Migration")
    }

    /// Whether this app has the phrase and the passphrase of the old keychain. Throws when a passphrase or a keychain cannot
    /// be read.
    private func hasSameWalletAsRN() throws -> Bool {
        guard let phrase = try loadStringFromRNKeychain(key: .mnemonic(walletName: rnWalletName)),
              try Keychain.loadString(key: .bip39Mnemonic(index: 0)) == phrase
        else { return false }
        let passphrase = try Self.rnPassphrase { try loadFromRNKeychain(key: .passphrase(walletName: rnWalletName)) }
        return try passphrase ?? "" == Keychain.loadString(key: .bip39Passphrase(index: 0)) ?? ""
    }

    private func readRNMnemonic() throws -> String {
        guard let mnemonic = try loadStringFromRNKeychain(key: .mnemonic(walletName: rnWalletName)) else {
            throw AppError(message: "No RN mnemonic found", debugMessage: nil)
        }

        let words = mnemonic.split(separator: " ")
        guard words.count == 12 || words.count == 24 else {
            throw AppError(message: "Invalid mnemonic: \(words.count) words", debugMessage: nil)
        }

        do {
            try validateMnemonic(mnemonicPhrase: mnemonic)
        } catch {
            throw AppError(message: "Invalid BIP39 mnemonic", debugMessage: nil)
        }
        return mnemonic
    }

    /// Nil only when the wallet has none. A passphrase that is there and cannot be read is an error: without it the
    /// words are those of another wallet, which would open empty.
    static func rnPassphrase(load: () throws -> Data?) throws -> String? {
        let data: Data?
        do {
            data = try load()
        } catch {
            throw RNMigrationError.passphraseUnreadable
        }
        guard let data else { return nil }
        guard let passphrase = String(data: data, encoding: .utf8) else { throw RNMigrationError.passphraseUnreadable }
        return passphrase.isEmpty ? nil : passphrase
    }

    private func migratePin() throws {
        guard let data = try loadFromRNKeychain(key: .pin), !data.isEmpty else { return }
        guard let pin = String(data: data, encoding: .utf8) else { throw KeychainError.failedToLoad }
        try savePin(pin)
    }

    func markMigrationChecked() {
        userDefaults.set(true, forKey: Self.rnMigrationCheckedKey)
        userDefaults.removeObject(forKey: Self.rnPinImportOwedKey)
    }

    // MARK: - RN Data Cleanup

    /// Delete RN keychain entries (mnemonic, passphrase, PIN)
    func cleanupRNKeychain() {
        let keysToDelete: [RNKeychainKey] = [
            .mnemonic(walletName: rnWalletName),
            .passphrase(walletName: rnWalletName),
            .pin,
        ]

        for key in keysToDelete {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: key.service,
            ]
            let status = SecItemDelete(query as CFDictionary)
            if status == noErr {
                Logger.info("Deleted RN keychain key: \(key.service)", context: "Migration")
            } else if status != errSecItemNotFound {
                Logger.warn("Failed to delete RN keychain key \(key.service): \(status)", context: "Migration")
            }
        }
    }

    /// Deletes the React Native seed, passphrase and PIN once this app has them: a wipe does not reach them, so they would
    /// outlive it. Does nothing unless the import ended and this app has the same seed and the same passphrase. Also run at
    /// each launch, for an app that died here and for wallets an earlier version imported.
    ///
    /// Without an entry for the phrase the other two are what an earlier deletion left, and belong to no wallet.
    ///
    /// `isWipe`: a wipe deletes this app's keychain next. The same wallet is enough then, also when no import ended here.
    func removeImportedRNKeychain(isWipe: Bool = false) {
        guard isWipe || userDefaults.bool(forKey: Self.rnMigrationCompletedKey) else { return }
        do {
            guard try !hasOldPhraseEntry() || hasSameWalletAsRN() else { return }
        } catch {
            Logger.warn("Kept the RN keychain, a read failed: \(error)", context: "Migration")
            return
        }
        cleanupRNKeychain()
    }

    /// Also true for an entry that is no text.
    private func hasOldPhraseEntry() throws -> Bool {
        if let loadOldPhrase {
            return try loadOldPhrase() != nil
        }
        return try loadFromRNKeychain(key: .mnemonic(walletName: rnWalletName)) != nil
    }

    /// For a wipe and nothing else: deletes the files of the React Native app, among them the key of its Lightning node.
    /// They stay while its phrase is in the keychain or that cannot be read. Without them the phrase and its passphrase would
    /// count as orphaned and be deleted too, and this app may not have the same ones. A file that cannot be deleted is
    /// logged and does not hold up the wipe.
    func deleteOldAppFiles() {
        do {
            guard try !hasOldPhraseEntry() else {
                Logger.warn("Kept the RN files: the RN keychain still holds a phrase", context: "Migration")
                return
            }
        } catch {
            Logger.warn("Kept the RN files: the RN keychain cannot be read", context: "Migration")
            return
        }
        for name in ["mmkv", "ldk"] {
            let folder = documentsUrl.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: folder.path) else { continue }
            do {
                try fileManager.removeItem(at: folder)
                Logger.info("Deleted the RN folder \(name)", context: "Migration")
            } catch {
                Logger.error("Failed to delete the RN folder \(name): \((error as NSError).code)", context: "Migration")
            }
        }
    }
}
