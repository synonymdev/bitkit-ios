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

    /// Sandbox Documents directory (where RN stored its data)
    private var sandboxDocuments: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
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
        // `cleanupRNTestData` deletes the real ~/Documents/mmkv and ~/Documents/ldk, and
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

    private func makeDefaults(isCompleted: Bool) throws -> UserDefaults {
        let suite = "RNMigrationCleanup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(isCompleted, forKey: "rnMigrationCompleted")
        defaults.set(isCompleted, forKey: "rnMigrationChecked")
        return defaults
    }
}
