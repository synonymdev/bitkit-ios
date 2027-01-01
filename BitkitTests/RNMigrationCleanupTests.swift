@testable import Bitkit
import Security
import XCTest

/// Tests for RN (React Native) migration cleanup functionality.
/// These tests verify the detection of orphaned RN keychain data and proper cleanup
/// of RN data after migration.
final class RNMigrationCleanupTests: XCTestCase {
    private let migrations = MigrationsService.shared
    private let fileManager = FileManager.default

    /// RN wallet name used by the migration service
    private let rnWalletName = "wallet0"

    /// The directory `MigrationsService` uses in tests instead of Documents, where RN stored its data
    private var sandboxDocuments: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("unit-tests")
    }

    private var rnMmkvPath: URL {
        sandboxDocuments.appendingPathComponent("mmkv")
    }

    private var rnLdkPath: URL {
        sandboxDocuments.appendingPathComponent("ldk")
    }

    /// `tearDown` runs even when `setUpWithError` skips, so it must not clean up a run that never
    /// started — that is the destructive part.
    private var didRunDestructiveSetUp = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        // `cleanupRNKeychain` deletes RN keychain items by service with no access-group filter. On a
        // device mid-migration from React-Native Bitkit that is the migration source, so unlike the
        // native keychain this cannot be namespaced away — it has to be opted into.
        try skipUnlessDestructiveTestsEnabled()
        didRunDestructiveSetUp = true
        // Clean up any existing test data
        cleanupRNTestData()
        try? Keychain.wipeEntireKeychain()
    }

    override func tearDown() {
        if didRunDestructiveSetUp {
            // Clean up after tests
            cleanupRNTestData()
            try? Keychain.wipeEntireKeychain()
        }
        super.tearDown()
    }

    // MARK: - Helper Methods

    private func cleanupRNTestData() {
        // Clean up RN keychain entries
        migrations.cleanupRNKeychain()

        // Clean up RN files
        try? fileManager.removeItem(at: rnMmkvPath)
        try? fileManager.removeItem(at: rnLdkPath)
    }

    private func createRNKeychainEntry(walletName: String, mnemonic: String) {
        // Simulate RN keychain storage format
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: walletName,
            kSecAttrAccount as String: walletName,
            kSecValueData as String: mnemonic.data(using: .utf8)!,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    private func createRNMmkvDirectory() throws {
        // Create MMKV directory structure as RN would
        let mmkvDefaultPath = rnMmkvPath.appendingPathComponent("mmkv.default")
        try fileManager.createDirectory(at: rnMmkvPath, withIntermediateDirectories: true)
        // Create a dummy mmkv.default file
        try "dummy_mmkv_data".data(using: .utf8)!.write(to: mmkvDefaultPath)
    }

    private func createRNLdkDirectory() throws {
        // Create LDK directory structure as RN would
        let accountPath = rnLdkPath.appendingPathComponent("\(rnWalletName)bitcoinRegtestldkaccountv3")
        try fileManager.createDirectory(at: accountPath, withIntermediateDirectories: true)
        // Create a dummy channel_manager.bin file
        let channelManagerPath = accountPath.appendingPathComponent("channel_manager.bin")
        try "dummy_channel_manager".data(using: .utf8)!.write(to: channelManagerPath)
    }

    // MARK: - Orphaned RN Keychain Detection Tests

    func testHasOrphanedRNKeychainReturnsFalseWhenNoData() {
        // No RN keychain data, no RN files
        XCTAssertFalse(migrations.hasOrphanedRNKeychain())
    }

    func testHasOrphanedRNKeychainReturnsTrueWhenOnlyKeychain() {
        // Setup: RN keychain exists but no MMKV or LDK files
        createRNKeychainEntry(walletName: rnWalletName, mnemonic: "test mnemonic words here")

        // Should detect as orphaned (keychain without files)
        XCTAssertTrue(migrations.hasOrphanedRNKeychain())
    }

    func testHasOrphanedRNKeychainReturnsFalseWhenMmkvExists() throws {
        // Setup: RN keychain AND MMKV files exist (valid RN data)
        createRNKeychainEntry(walletName: rnWalletName, mnemonic: "test mnemonic words here")
        try createRNMmkvDirectory()

        // Should NOT be orphaned (has corresponding files)
        XCTAssertFalse(migrations.hasOrphanedRNKeychain())
    }

    func testHasOrphanedRNKeychainReturnsFalseWhenLdkExists() throws {
        // Setup: RN keychain AND LDK files exist (valid RN data)
        createRNKeychainEntry(walletName: rnWalletName, mnemonic: "test mnemonic words here")
        try createRNLdkDirectory()

        // Should NOT be orphaned (has corresponding files)
        XCTAssertFalse(migrations.hasOrphanedRNKeychain())
    }

    func testHasOrphanedRNKeychainReturnsFalseWhenBothFilesExist() throws {
        // Setup: RN keychain AND both MMKV and LDK files exist
        createRNKeychainEntry(walletName: rnWalletName, mnemonic: "test mnemonic words here")
        try createRNMmkvDirectory()
        try createRNLdkDirectory()

        // Should NOT be orphaned (has corresponding files)
        XCTAssertFalse(migrations.hasOrphanedRNKeychain())
    }

    // MARK: - RN Keychain Cleanup Tests

    func testCleanupRNKeychainDeletesEntries() throws {
        // Setup: Create RN keychain entries
        createRNKeychainEntry(walletName: rnWalletName, mnemonic: "test mnemonic")

        // Also create passphrase entry
        let passphraseQuery: [String: Any] = try [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(rnWalletName)passphrase",
            kSecAttrAccount as String: "\(rnWalletName)passphrase",
            kSecValueData as String: XCTUnwrap("test passphrase".data(using: .utf8)),
        ]
        SecItemAdd(passphraseQuery as CFDictionary, nil)

        // Verify entries exist
        XCTAssertTrue(migrations.hasRNWalletData())

        // Clean up
        migrations.cleanupRNKeychain()

        // Verify entries are deleted
        XCTAssertFalse(migrations.hasRNWalletData())
    }

    func testCleanupRNKeychainHandlesMissingEntries() {
        // No RN keychain entries exist
        XCTAssertFalse(migrations.hasRNWalletData())

        // Cleanup should not throw even with no entries
        migrations.cleanupRNKeychain()

        // Still no data (no crash)
        XCTAssertFalse(migrations.hasRNWalletData())
    }

    // MARK: - After the import

    /// An earlier version imported this wallet and was closed before it had finished the rest.
    func testALaunchAfterAnInterruptedMigrationDeletesTheImportedKeychainAndNothingElse() throws {
        let words = "test mnemonic"
        let defaults = try makeDefaults(isCompleted: true)
        let pending = Data("pending".utf8)
        defaults.set(true, forKey: "rnNeedsPostMigrationSync")
        defaults.set(pending, forKey: "rnPendingChannelMigration")
        createRNKeychainEntry(walletName: rnWalletName, mnemonic: words)
        try createRNMmkvDirectory()
        try createRNLdkDirectory()
        try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: words)
        let service = MigrationsService(userDefaults: defaults)

        service.removeImportedRNKeychain()

        XCTAssertFalse(try service.hasRNMnemonic())
        XCTAssertEqual(try Keychain.loadString(key: .bip39Mnemonic(index: 0)), words)
        XCTAssertTrue(service.hasRNMmkvData())
        XCTAssertTrue(service.hasRNLdkData())
        XCTAssertEqual(defaults.data(forKey: "rnPendingChannelMigration"), pending)
        XCTAssertTrue(service.isMigrationChecked, "nothing is imported again")
    }

    func testTheReactNativeKeychainStaysWithoutAnImportOfItsSeed() throws {
        createRNKeychainEntry(walletName: rnWalletName, mnemonic: "test mnemonic")
        let imported = try MigrationsService(userDefaults: makeDefaults(isCompleted: true))
        imported.removeImportedRNKeychain()
        XCTAssertTrue(try imported.hasRNMnemonic(), "no seed is saved")

        try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: "another mnemonic")
        imported.removeImportedRNKeychain()
        XCTAssertTrue(try imported.hasRNMnemonic(), "the saved seed is another one")

        try Keychain.delete(key: .bip39Mnemonic(index: 0))
        try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: "test mnemonic")
        try MigrationsService(userDefaults: makeDefaults(isCompleted: false)).removeImportedRNKeychain()
        XCTAssertTrue(try imported.hasRNMnemonic(), "the import did not end")
    }

    /// The phrase alone can be restored on a phone whose old passphrase exists nowhere else.
    func testTheReactNativeKeychainStaysWhenItsPassphraseIsAnotherOrUnreadable() throws {
        let service = try MigrationsService(userDefaults: makeDefaults(isCompleted: true))
        let entry: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(rnWalletName)passphrase",
            kSecAttrAccount as String: "\(rnWalletName)passphrase",
        ]
        try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: "test mnemonic")
        let mine = Data("mine".utf8)
        let cases: [(old: Data?, saved: String?, isDeleted: Bool)] = [
            (mine, nil, false), (mine, "other", false), (nil, "other", false), (Data([0xFF, 0xFE]), nil, false),
            (mine, "mine", true), (nil, nil, true), (Data(), nil, true),
        ]
        for (index, test) in cases.enumerated() {
            migrations.cleanupRNKeychain()
            try Keychain.delete(key: .bip39Passphrase(index: 0))
            createRNKeychainEntry(walletName: rnWalletName, mnemonic: "test mnemonic")
            if let old = test.old {
                SecItemAdd(entry.merging([kSecValueData as String: old]) { $1 } as CFDictionary, nil)
            }
            if let saved = test.saved {
                try Keychain.saveString(key: .bip39Passphrase(index: 0), str: saved)
            }
            service.removeImportedRNKeychain()
            XCTAssertEqual(try service.hasRNMnemonic(), !test.isDeleted, "case \(index)")
            if !test.isDeleted {
                XCTAssertEqual(try service.loadFromRNKeychain(key: .passphrase(walletName: rnWalletName)), test.old, "case \(index)")
            }
        }
    }

    /// The app dies once the seed is saved, or before it is.
    private func dieInTheImport(_ service: MigrationsService, savesSeed: Bool) async {
        struct DiedHere: Error {}
        createRNKeychainEntry(walletName: rnWalletName, mnemonic: importedWords)
        createRNKeychainEntry(walletName: "pin", mnemonic: "1234")
        try? await service.migrateFromReactNative { mnemonic, _, beforeSave in
            if savesSeed {
                beforeSave()
                try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: mnemonic)
            }
            throw DiedHere()
        }
    }

    private let importedWords = "legal winner thank year wave sausage worth useful legal winner thank yellow"

    func testTheLaunchAfterADeathBetweenTheSeedAndThePinImportsThePin() async throws {
        let defaults = try makeDefaults(isCompleted: false)
        await dieInTheImport(MigrationsService(userDefaults: defaults), savesSeed: true)
        XCTAssertFalse(try Keychain.exists(key: .securityPin))
        // It can also have died after the PIN
        for savedPin in [nil, "1234"] {
            if let savedPin {
                try Keychain.upsert(key: .securityPin, data: Data(savedPin.utf8))
                await dieInTheImport(MigrationsService(userDefaults: defaults), savesSeed: true)
            }
            let next = MigrationsService(userDefaults: defaults)
            XCTAssertFalse(next.isMigrationChecked)

            XCTAssertEqual(try next.checkNativeWallet(), .foundAndPinImported)

            XCTAssertEqual(try Keychain.loadString(key: .securityPin), "1234")
            XCTAssertTrue(next.isMigrationChecked)
            XCTAssertFalse(try next.hasRNMnemonic(), "the import ended, so the old copies go")
            XCTAssertNil(try next.loadFromRNKeychain(key: .pin))
            XCTAssertFalse(try next.finishInterruptedImport(), "once")
            defaults.removeObject(forKey: "rnMigrationChecked")
            try Keychain.delete(key: .bip39Mnemonic(index: 0))
        }
    }

    func testAPinThatCannotBeImportedEndsTheImportAndKeepsNothingThisAppHas() async throws {
        struct Full: Error {}
        let passphraseKey = RNKeychainKey.passphrase(walletName: rnWalletName)
        for isUnreadable in [true, false] {
            for hasOtherPassphrase in [false, true] {
                for diesBeforeThePin in [false, true] {
                    let name = "unreadable: \(isUnreadable), other: \(hasOtherPassphrase), died: \(diesBeforeThePin)"
                    migrations.cleanupRNKeychain()
                    try? Keychain.wipeEntireKeychain()
                    let defaults = try makeDefaults(isCompleted: false)
                    let service = MigrationsService(userDefaults: defaults, savePin: { _ in throw Full() })
                    createRNKeychainEntry(walletName: rnWalletName, mnemonic: importedWords)
                    createRNKeychainEntry(walletName: passphraseKey.service, mnemonic: "mine")
                    let pin: [String: Any] = [
                        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "pin", kSecAttrAccount as String: "pin",
                        kSecValueData as String: isUnreadable ? Data([0xFF, 0xFE]) : Data("1234".utf8),
                    ]
                    XCTAssertEqual(SecItemAdd(pin as CFDictionary, nil), errSecSuccess, name)

                    do {
                        try await service.migrateFromReactNative { mnemonic, _, beforeSave in
                            beforeSave()
                            try Keychain.saveString(key: .bip39Passphrase(index: 0), str: hasOtherPassphrase ? "other" : "mine")
                            try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: mnemonic)
                            if diesBeforeThePin {
                                throw CancellationError()
                            }
                        }
                        XCTFail("The error is lost, \(name)")
                    } catch {
                        XCTAssertEqual(error is CancellationError, diesBeforeThePin, name)
                    }
                    if diesBeforeThePin {
                        XCTAssertEqual(try service.checkNativeWallet(), .found, name)
                    }

                    XCTAssertTrue(service.isMigrationChecked, name)
                    XCTAssertNil(defaults.object(forKey: "rnPinImportOwed"), "no further try, \(name)")
                    XCTAssertFalse(try Keychain.exists(key: .securityPin), name)
                    XCTAssertEqual(try Keychain.loadString(key: .bip39Mnemonic(index: 0)), importedWords, name)
                    for key in [RNKeychainKey.mnemonic(walletName: rnWalletName), passphraseKey, .pin] {
                        XCTAssertEqual(try service.loadFromRNKeychain(key: key) != nil, hasOtherPassphrase, "\(key.service), \(name)")
                    }
                }
            }
        }
    }

    /// A note can outlive its import when the keychain could not be read, and the user made a wallet or a PIN meanwhile.
    func testANoteFinishesTheImportOfItsOwnWalletOnly() throws {
        let passphrase = RNKeychainKey.passphrase(walletName: rnWalletName).service
        let cases: [(name: String, phrase: String, passphrase: String?, pin: String?, result: MigrationsService.NativeWallet, pinAfter: String?)] = [
            ("another phrase", "another mnemonic", "mine", nil, .found, nil),
            ("another passphrase", importedWords, "other", nil, .found, nil),
            ("no passphrase", importedWords, nil, nil, .found, nil),
            ("a PIN set meanwhile", importedWords, "mine", "9999", .foundAndPinImported, "9999"),
            ("its own", importedWords, "mine", nil, .foundAndPinImported, "1234"),
        ]
        for test in cases {
            migrations.cleanupRNKeychain()
            try? Keychain.wipeEntireKeychain()
            let defaults = try makeDefaults(isCompleted: false)
            defaults.set(true, forKey: "rnPinImportOwed")
            for (service, value) in [(rnWalletName, importedWords), (passphrase, "mine"), ("pin", "1234")] {
                createRNKeychainEntry(walletName: service, mnemonic: value)
            }
            try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: test.phrase)
            if let value = test.passphrase {
                try Keychain.saveString(key: .bip39Passphrase(index: 0), str: value)
            }
            if let pin = test.pin {
                try Keychain.saveString(key: .securityPin, str: pin)
            }

            let service = MigrationsService(userDefaults: defaults)
            XCTAssertEqual(try service.checkNativeWallet(), test.result, test.name)

            XCTAssertEqual(try Keychain.loadString(key: .securityPin), test.pinAfter, test.name)
            XCTAssertTrue(service.isMigrationChecked, test.name)
            XCTAssertNil(defaults.object(forKey: "rnPinImportOwed"), test.name)
            XCTAssertEqual(try service.hasRNMnemonic(), test.result == .found, test.name)
        }
    }

    func testAnOldKeychainThatCannotBeReadLeavesTheNoteToTheNextLaunch() throws {
        let defaults = try makeDefaults(isCompleted: false)
        defaults.set(true, forKey: "rnPinImportOwed")
        createRNKeychainEntry(walletName: rnWalletName, mnemonic: importedWords)
        createRNKeychainEntry(walletName: "pin", mnemonic: "1234")
        let unreadable: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(rnWalletName)passphrase", kSecAttrAccount as String: "\(rnWalletName)passphrase",
            kSecValueData as String: Data([0xFF, 0xFE]),
        ]
        XCTAssertEqual(SecItemAdd(unreadable as CFDictionary, nil), errSecSuccess)
        try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: importedWords)
        let service = MigrationsService(userDefaults: defaults)

        XCTAssertThrowsError(try service.checkNativeWallet())

        XCTAssertFalse(service.isMigrationChecked)
        XCTAssertTrue(defaults.bool(forKey: "rnPinImportOwed"))
        XCTAssertFalse(try Keychain.exists(key: .securityPin))
        XCTAssertTrue(try service.hasRNMnemonic())
    }

    func testAWalletThatWasNotImportedNeverGetsTheOldPin() async throws {
        let defaults = try makeDefaults(isCompleted: false)
        let service = MigrationsService(userDefaults: defaults)
        await dieInTheImport(service, savesSeed: false)
        try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: "another mnemonic")
        XCTAssertFalse(try service.finishInterruptedImport())

        // An import that failed is over
        try Keychain.delete(key: .bip39Mnemonic(index: 0))
        await dieInTheImport(service, savesSeed: true)
        service.markMigrationChecked()
        XCTAssertFalse(try service.finishInterruptedImport())
        XCTAssertFalse(try Keychain.exists(key: .securityPin))
        XCTAssertTrue(try service.hasRNMnemonic())
    }

    private func makeDefaults(isCompleted: Bool) throws -> UserDefaults {
        let suite = "RNMigrationCleanup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(isCompleted, forKey: "rnMigrationCompleted")
        defaults.set(isCompleted, forKey: "rnMigrationChecked")
        return defaults
    }
}
