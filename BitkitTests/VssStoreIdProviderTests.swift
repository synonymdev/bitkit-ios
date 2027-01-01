@testable import Bitkit
import XCTest

final class VssStoreIdProviderTests: XCTestCase {
    private static let testMnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    /// The keychain and the derivation a provider under test uses.
    private final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var _secrets: VssStoreIdProvider.Secrets? = .init(mnemonic: "wallet a", passphrase: nil)
        private var _derivations = 0
        private var _duringNextDerivation: (() -> Void)?

        var secrets: VssStoreIdProvider.Secrets? {
            get { lock.withLock { _secrets } }
            set { lock.withLock { _secrets = newValue } }
        }

        var derivations: Int {
            lock.withLock { _derivations }
        }

        /// Runs once, in the middle of the next derivation: after the secrets were read, before the id is stored.
        var duringNextDerivation: (() -> Void)? {
            get { lock.withLock { _duringNextDerivation } }
            set { lock.withLock { _duringNextDerivation = newValue } }
        }

        static func storeId(mnemonic: String) -> String {
            "store(\(mnemonic))"
        }

        func makeProvider() -> VssStoreIdProvider {
            VssStoreIdProvider(
                loadSecrets: { [self] _ in
                    guard let secrets else { throw CustomServiceError.mnemonicNotFound }
                    return secrets
                },
                derive: { [self] secrets in
                    let midway = lock.withLock { () -> (() -> Void)? in
                        _derivations += 1
                        defer { _duringNextDerivation = nil }
                        return _duringNextDerivation
                    }
                    midway?()
                    return Self.storeId(mnemonic: secrets.mnemonic)
                }
            )
        }
    }

    private let idA = Fixture.storeId(mnemonic: "wallet a")
    private let idB = Fixture.storeId(mnemonic: "wallet b")

    func testTheIdIsDerivedOnceAndThenCached() async throws {
        let fixture = Fixture()
        let provider = fixture.makeProvider()

        let first = try await provider.getVssStoreId(walletIndex: 0)
        let second = try await provider.getVssStoreId(walletIndex: 0)

        XCTAssertEqual(first, idA)
        XCTAssertEqual(second, idA)
        XCTAssertEqual(fixture.derivations, 1)
    }

    func testAClearTakesEffectBeforeItReturns() async throws {
        let fixture = Fixture()
        let provider = fixture.makeProvider()
        _ = try await provider.getVssStoreId(walletIndex: 0)

        fixture.secrets = .init(mnemonic: "wallet b", passphrase: nil)
        provider.clearCache()
        let storeId = try await provider.getVssStoreId(walletIndex: 0)

        XCTAssertEqual(storeId, idB)
    }

    func testAClearDuringADerivationInFlightWins() async throws {
        let fixture = Fixture()
        let provider = fixture.makeProvider()
        // The wallet is replaced and the cache cleared while the first call still derives for the old wallet.
        fixture.duringNextDerivation = {
            fixture.secrets = .init(mnemonic: "wallet b", passphrase: nil)
            provider.clearCache()
        }

        // The call in flight read wallet a's secrets, so that is what it returns.
        let inFlightId = try await provider.getVssStoreId(walletIndex: 0)
        let storeId = try await provider.getVssStoreId(walletIndex: 0)
        let again = try await provider.getVssStoreId(walletIndex: 0)

        XCTAssertEqual(inFlightId, idA)
        XCTAssertEqual(storeId, idB, "The id derived across the clear must not be cached")
        XCTAssertEqual(again, idB)
        XCTAssertEqual(fixture.derivations, 2)
    }

    func testAClearOfOneWalletDuringItsDerivationWins() async throws {
        let fixture = Fixture()
        let provider = fixture.makeProvider()
        fixture.duringNextDerivation = {
            fixture.secrets = .init(mnemonic: "wallet b", passphrase: nil)
            provider.clearCache(walletIndex: 0)
        }

        _ = try await provider.getVssStoreId(walletIndex: 0)
        let storeId = try await provider.getVssStoreId(walletIndex: 0)

        XCTAssertEqual(storeId, idB)
    }

    func testWithoutAMnemonicTheIdIsReportedMissingAndNothingIsCached() async throws {
        let fixture = Fixture()
        let provider = fixture.makeProvider()
        fixture.secrets = nil

        do {
            _ = try await provider.getVssStoreId(walletIndex: 0)
            XCTFail("Expected mnemonicNotFound")
        } catch {
            guard case CustomServiceError.mnemonicNotFound = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        fixture.secrets = .init(mnemonic: "wallet a", passphrase: nil)
        let storeId = try await provider.getVssStoreId(walletIndex: 0)

        XCTAssertEqual(storeId, idA)
    }

    func testTheRealDerivationGivesTheKnownIdOfTheTestMnemonic() async throws {
        let secrets = VssStoreIdProvider.Secrets(mnemonic: Self.testMnemonic, passphrase: nil)
        let provider = VssStoreIdProvider(loadSecrets: { _ in secrets })

        let storeId = try await provider.getVssStoreId(walletIndex: 0)

        XCTAssertEqual(storeId, "\(Env.vssStoreIdPrefix)_936d91b212c1dc5c56c6202ad4e884823c8f")
    }

    @MainActor
    func testTheKeychainStepOfTheWipeForgetsTheWipedWalletsId() async throws {
        // The app's own provider, which its wipe clears; this file is also compiled into the test bundle.
        let provider = Bitkit.VssStoreIdProvider.shared
        let kept: [KeychainEntryType] = [.securityPin, .pinFailedAttempts, .wipePending]
        snapshotAppDefaults(
            WalletViewModel.routingDataCleanupDoneKey(walletIndex: 0),
            WalletViewModel.routingDataCleanupAttemptsKey(walletIndex: 0)
        )
        addTeardownBlock {
            for key in kept + [.bip39Mnemonic(index: 0), .bip39Passphrase(index: 0)] {
                try? Keychain.delete(key: key)
            }
            provider.clearCache()
        }
        try? Keychain.delete(key: .bip39Passphrase(index: 0))
        try Keychain.upsert(key: .bip39Mnemonic(index: 0), data: Data(Self.testMnemonic.utf8))
        provider.clearCache()
        let wipedWalletId = try await provider.getVssStoreId(walletIndex: 0)

        try AppReset.wipeKeychain()
        try Keychain.upsert(
            key: .bip39Mnemonic(index: 0),
            data: Data("legal winner thank year wave sausage worth useful legal winner thank yellow".utf8)
        )
        let restoredWalletId = try await provider.getVssStoreId(walletIndex: 0)

        XCTAssertEqual(wipedWalletId, "\(Env.vssStoreIdPrefix)_936d91b212c1dc5c56c6202ad4e884823c8f")
        XCTAssertNotEqual(restoredWalletId, wipedWalletId)
    }

    @MainActor
    func testTheKeychainStepOfTheWipeResetsTheVssClient() async throws {
        let kept: [KeychainEntryType] = [.securityPin, .pinFailedAttempts, .wipePending]
        snapshotAppDefaults(
            WalletViewModel.routingDataCleanupDoneKey(walletIndex: 0),
            WalletViewModel.routingDataCleanupAttemptsKey(walletIndex: 0)
        )
        addTeardownBlock {
            for key in kept {
                try? Keychain.delete(key: key)
            }
        }
        // The app's own client, which its wipe resets; this file is also compiled into the test bundle.
        let before = await Bitkit.VssBackupClient.shared.setupGeneration

        try await AppReset.wipeKeychainAndResetVssClient()

        let after = await Bitkit.VssBackupClient.shared.setupGeneration
        XCTAssertGreaterThan(after, before, "A client set up for the wiped wallet since the earlier reset must not serve the next wallet")
    }

    func testRestoringAWalletForgetsAnIdCachedBeforeItsSecretsWereSaved() async throws {
        let provider = Bitkit.VssStoreIdProvider.shared
        addTeardownBlock {
            for key in [KeychainEntryType.bip39Mnemonic(index: 0), .bip39Passphrase(index: 0)] {
                try? Keychain.delete(key: key)
            }
            provider.clearCache()
        }
        // `restoreWallet` and `createNewWallet` write the address types to the host app's preferences.
        snapshotAppDefaultsDomain()
        try? Keychain.delete(key: .bip39Passphrase(index: 0))
        try Keychain.upsert(key: .bip39Mnemonic(index: 0), data: Data(Self.testMnemonic.utf8))
        provider.clearCache()
        let staleId = try await provider.getVssStoreId(walletIndex: 0)
        try Keychain.delete(key: .bip39Mnemonic(index: 0))

        let clientResetsBefore = await Bitkit.VssBackupClient.shared.setupGeneration

        try await StartupHandler.restoreWallet(
            mnemonic: "legal winner thank year wave sausage worth useful legal winner thank yellow",
            bip39Passphrase: "passphrase", isImport: false
        )
        let restoredId = try await provider.getVssStoreId(walletIndex: 0)
        let clientResetsAfter = await Bitkit.VssBackupClient.shared.setupGeneration

        XCTAssertNotEqual(restoredId, staleId)
        XCTAssertGreaterThan(clientResetsAfter, clientResetsBefore, "A client set up between the two saves must not serve the wallet")
    }

    func testCreatingAWalletForgetsAnIdCachedBeforeItsSecretsWereSaved() async throws {
        let provider = Bitkit.VssStoreIdProvider.shared
        addTeardownBlock {
            for key in [KeychainEntryType.bip39Mnemonic(index: 0), .bip39Passphrase(index: 0)] {
                try? Keychain.delete(key: key)
            }
            provider.clearCache()
        }
        snapshotAppDefaultsDomain()
        try? Keychain.delete(key: .bip39Passphrase(index: 0))
        try Keychain.upsert(key: .bip39Mnemonic(index: 0), data: Data(Self.testMnemonic.utf8))
        provider.clearCache()
        let staleId = try await provider.getVssStoreId(walletIndex: 0)
        try Keychain.delete(key: .bip39Mnemonic(index: 0))

        let clientResetsBefore = await Bitkit.VssBackupClient.shared.setupGeneration

        _ = try await StartupHandler.createNewWallet(bip39Passphrase: "passphrase")
        let createdId = try await provider.getVssStoreId(walletIndex: 0)
        let clientResetsAfter = await Bitkit.VssBackupClient.shared.setupGeneration

        XCTAssertNotEqual(createdId, staleId)
        XCTAssertGreaterThan(clientResetsAfter, clientResetsBefore, "A client set up between the two saves must not serve the wallet")
    }

    /// The import as `AppScene` runs it. Uses the real React Native entries, so it skips where there are any.
    func testImportingAReactNativeWalletForgetsAnIdCachedBeforeItsSecretsWereSaved() async throws {
        let defaults = try makeIsolatedDefaults()
        let documents = try makeOldAppFiles()
        let migrations = Bitkit.MigrationsService(userDefaults: defaults, documentsUrl: documents)
        let mnemonicKey = Bitkit.RNKeychainKey.mnemonic(walletName: "wallet0")
        let passphraseKey = Bitkit.RNKeychainKey.passphrase(walletName: "wallet0")
        for key in [mnemonicKey, passphraseKey, .pin] {
            try XCTSkipIf(migrations.loadFromRNKeychain(key: key) != nil, "This simulator holds a React Native wallet")
        }

        let provider = Bitkit.VssStoreIdProvider.shared
        addTeardownBlock {
            for key in [KeychainEntryType.bip39Mnemonic(index: 0), .bip39Passphrase(index: 0)] {
                try? Keychain.delete(key: key)
            }
            provider.clearCache()
        }
        snapshotAppDefaultsDomain()
        try? Keychain.delete(key: .bip39Passphrase(index: 0))
        try Keychain.upsert(key: .bip39Mnemonic(index: 0), data: Data(Self.testMnemonic.utf8))
        provider.clearCache()
        let staleId = try await provider.getVssStoreId(walletIndex: 0)
        try Keychain.delete(key: .bip39Mnemonic(index: 0))

        let words = "legal winner thank year wave sausage worth useful legal winner thank yellow"
        for (key, value) in [(mnemonicKey, words), (passphraseKey, "passphrase")] {
            let entry: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: key.service,
                kSecAttrAccount as String: key.service,
            ]
            addTeardownBlock { SecItemDelete(entry as CFDictionary) }
            let added = SecItemAdd(entry.merging([kSecValueData as String: Data(value.utf8)]) { $1 } as CFDictionary, nil)
            XCTAssertEqual(added, errSecSuccess)
        }
        let clientResetsBefore = await Bitkit.VssBackupClient.shared.setupGeneration

        try await migrations.migrateFromReactNative { mnemonic, passphrase, beforeSave in
            try await StartupHandler.restoreWallet(
                mnemonic: mnemonic, bip39Passphrase: passphrase, isImport: true, beforeSave: beforeSave
            )
            XCTAssertTrue(defaults.bool(forKey: "rnPinImportOwed"), "an app that dies here has no PIN yet")
        }
        let importedId = try await provider.getVssStoreId(walletIndex: 0)
        let clientResetsAfter = await Bitkit.VssBackupClient.shared.setupGeneration

        XCTAssertEqual(try Keychain.loadString(key: .bip39Mnemonic(index: 0)), words)
        XCTAssertEqual(try Keychain.loadString(key: .bip39Passphrase(index: 0)), "passphrase")
        XCTAssertNotEqual(importedId, staleId)
        XCTAssertGreaterThan(clientResetsAfter, clientResetsBefore, "A client set up before the import must not serve the wallet")
        XCTAssertTrue(migrations.isMigrationChecked)
        XCTAssertNil(defaults.object(forKey: "rnPinImportOwed"))
        for key in [mnemonicKey, passphraseKey] {
            XCTAssertNil(try migrations.loadFromRNKeychain(key: key), "A copy left behind would outlive a wipe")
        }
        // The launches after it
        XCTAssertEqual(try migrations.checkNativeWallet(), .found)
        migrations.removeImportedRNKeychain()
        XCTAssertEqual(try oldAppFiles(in: documents), Self.oldAppFiles, "only a wipe deletes files")
    }
}
