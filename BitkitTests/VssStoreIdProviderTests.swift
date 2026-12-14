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

    func testAReadBetweenTheWipesClearAndItsKeychainWipeDoesNotReachTheRestoredWallet() async throws {
        let fixture = Fixture()
        let provider = fixture.makeProvider()
        _ = try await provider.getVssStoreId(walletIndex: 0)

        // The wipe resets its local services first.
        provider.clearCache()
        // A backup still running reads the id while the seed is in the keychain, which caches it again.
        let duringWipe = try await provider.getVssStoreId(walletIndex: 0)
        // The keychain step wipes the seed and clears again.
        fixture.secrets = nil
        provider.clearCache()
        // Another wallet is restored in the same process.
        fixture.secrets = .init(mnemonic: "wallet b", passphrase: nil)
        let restored = try await provider.getVssStoreId(walletIndex: 0)

        XCTAssertEqual(duringWipe, idA)
        XCTAssertEqual(restored, idB)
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
            bip39Passphrase: "passphrase"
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

    func testMigratingAReactNativePassphraseForgetsTheIdAndTheClientOfTheMnemonicAlone() async throws {
        // Replaces and removes the React Native wallet's own passphrase entry, which a wallet awaiting migration needs.
        try skipUnlessDestructiveTestsEnabled()
        // `MigrationsService` is also compiled into the test bundle, where it uses the bundle's own provider and client.
        let provider = VssStoreIdProvider.shared
        let rnPassphraseService = RNKeychainKey.passphrase(walletName: "wallet0").service
        let rnPassphraseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: rnPassphraseService,
            kSecAttrAccount as String: rnPassphraseService,
        ]
        addTeardownBlock {
            SecItemDelete(rnPassphraseQuery as CFDictionary)
            for key in [KeychainEntryType.bip39Mnemonic(index: 0), .bip39Passphrase(index: 0)] {
                try? Keychain.delete(key: key)
            }
            provider.clearCache()
        }
        try? Keychain.delete(key: .bip39Passphrase(index: 0))
        try Keychain.upsert(key: .bip39Mnemonic(index: 0), data: Data(Self.testMnemonic.utf8))
        provider.clearCache()
        SecItemDelete(rnPassphraseQuery as CFDictionary)
        let added = SecItemAdd(rnPassphraseQuery.merging([kSecValueData as String: Data("passphrase".utf8)]) { $1 } as CFDictionary, nil)
        XCTAssertEqual(added, errSecSuccess)
        // Read after the mnemonic was migrated and before its passphrase was.
        let idOfMnemonicAlone = try await provider.getVssStoreId(walletIndex: 0)
        let clientResetsBefore = await VssBackupClient.shared.setupGeneration

        try await MigrationsService.shared.migratePassphrase(walletIndex: 0)
        let migratedId = try await provider.getVssStoreId(walletIndex: 0)
        let clientResetsAfter = await VssBackupClient.shared.setupGeneration

        XCTAssertEqual(idOfMnemonicAlone, "\(Env.vssStoreIdPrefix)_936d91b212c1dc5c56c6202ad4e884823c8f")
        XCTAssertNotEqual(migratedId, idOfMnemonicAlone)
        XCTAssertGreaterThan(clientResetsAfter, clientResetsBefore)
    }
}
