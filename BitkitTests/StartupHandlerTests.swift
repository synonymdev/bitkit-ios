@testable import Bitkit
import BitkitCore
import os
import XCTest

final class StartupHandlerTests: XCTestCase {
    func testANewWalletSavesTwelveValidWords() async throws {
        let walletIndex = 97
        let key = KeychainEntryType.bip39Mnemonic(index: walletIndex)
        addTeardownBlock { try? Keychain.delete(key: key) }
        snapshotAppDefaultsDomain()
        try? Keychain.delete(key: key)
        addTeardownBlock { try? OnchainCreatedMark().delete(walletIndex: walletIndex) }

        let mnemonic = try await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: walletIndex)

        XCTAssertEqual(mnemonic.split(separator: " ").count, 12)
        XCTAssertNoThrow(try validateMnemonic(mnemonicPhrase: mnemonic))
        XCTAssertEqual(try Keychain.loadString(key: key), mnemonic)
        // A wallet made here owes no scan and no import
        XCTAssertTrue(OnchainCreatedMark().matches(walletIndex: walletIndex, mnemonic: mnemonic, passphrase: nil))
    }

    /// A phone set up from a backup has the kept deposits of the wallet before, and Spark's state loaded them at launch.
    func testANewOrRestoredWalletShowsNoDepositOfTheOneBefore() async throws {
        let walletIndex = 97
        let seed = KeychainEntryType.bip39Mnemonic(index: walletIndex)
        snapshotAppDefaultsDomain()
        addTeardownBlock {
            try? Keychain.delete(key: seed)
            await SparkManager.shared.forgetDeposits()
        }
        let writer = WalletSeedWriter(
            stopOnchainWallet: { _ in }, replaceOnchainWallet: { _, _ in }, markCreated: { _, _, _ in }, openOnchainWallet: { _ in },
            markRestore: {}, forgetRestore: {}
        )
        for isRestore in [false, true] {
            try Keychain.delete(key: seed)
            await SparkManager.shared.forgetDeposits()
            let generation = await SparkManager.shared.walletGeneration
            await SparkManager.shared.onDepositBroadcast(
                txid: String(repeating: "ab", count: 32), amountSats: 30000, generation: generation
            )
            var pending = await SparkManager.shared.pendingDepositSats
            XCTAssertEqual(pending, 30000)

            if isRestore {
                try await StartupHandler.restoreWallet(
                    mnemonic: FakeSettings.mnemonic, bip39Passphrase: nil, isImport: false, walletIndex: walletIndex, writer: writer
                )
            } else {
                _ = try await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: walletIndex, writer: writer)
            }

            pending = await SparkManager.shared.pendingDepositSats
            XCTAssertEqual(pending, 0, "restore: \(isRestore)")
            let isListed = await SparkManager.shared.deposits.isEmpty == false
            XCTAssertFalse(isListed)
            XCTAssertTrue(SparkSentDeposits().load().isEmpty)
        }
    }

    func testASecondCreateKeepsTheFirstWallet() async throws {
        let walletIndex = 97
        let seed = KeychainEntryType.bip39Mnemonic(index: walletIndex)
        let passphrase = KeychainEntryType.bip39Passphrase(index: walletIndex)
        addTeardownBlock {
            try? Keychain.delete(key: seed)
            try? Keychain.delete(key: passphrase)
        }
        snapshotAppDefaultsDomain()
        try Keychain.delete(key: seed)
        // As a restore leaves them that the app did not live to end
        LightningService.shared.markSparkHistoryUnseeded()

        let mnemonic = try await StartupHandler.createNewWallet(bip39Passphrase: "first", walletIndex: walletIndex)
        XCTAssertNil(LightningService.shared.sparkRestoredAt)
        XCTAssertNil(LightningService.shared.sparkHistoryUnseededSince)
        do {
            _ = try await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: walletIndex)
            XCTFail("Created a second wallet")
        } catch {
            XCTAssertEqual(error as? WalletSeedError, .walletExists)
        }

        XCTAssertEqual(try Keychain.loadString(key: seed), mnemonic)
        XCTAssertEqual(try Keychain.loadString(key: passphrase), "first")
    }

    /// The app can die right after the seed is saved, and does not run the flow again then.
    func testWhatTheWalletDependsOnIsWrittenBeforeTheSeed() async {
        struct DiedHere: Error {}
        snapshotAppDefaultsDomain()
        let defaults = UserDefaults.standard
        let atSeed = OSAllocatedUnfairLock<[String]>(initialState: [])
        let writer = WalletSeedWriter(
            hasSeed: { _ in false }, stopOnchainWallet: { _ in }, replaceOnchainWallet: { _, _ in }, markCreated: { _, _, _ in },
            openOnchainWallet: { _ in XCTFail("Opened without a seed") }, markRestore: {}, forgetRestore: {}, deletePassphrase: { _ in },
            savePassphrase: { _, _ in }, saveSeed: { _, _ in
                atSeed.withLock {
                    $0 = ["addressTypesToMonitor", "onchainAddress", "totalOnchainSats"]
                        .map { UserDefaults.standard.string(forKey: $0) ?? "" }
                }
                throw DiedHere()
            }
        )
        func leaveAnEarlierWallet() {
            defaults.set("taproot", forKey: "addressTypesToMonitor")
            defaults.set("bc1qold", forKey: "onchainAddress")
            defaults.set(5000, forKey: "totalOnchainSats")
        }

        for isImport in [false, true] {
            leaveAnEarlierWallet()
            try? await StartupHandler.restoreWallet(
                mnemonic: FakeSettings.mnemonic, bip39Passphrase: nil, isImport: isImport, walletIndex: 97, writer: writer
            )
            XCTAssertEqual(
                atSeed.withLock { $0 }, ["legacy,nestedSegwit,nativeSegwit,taproot", "", "0"], "import: \(isImport)"
            )
        }

        leaveAnEarlierWallet()
        _ = try? await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: 97, writer: writer)
        XCTAssertEqual(atSeed.withLock { $0 }, ["nativeSegwit", "", "0"])
    }

    /// A restore monitors every address type, and one that gave up must not leave that to the wallet created next.
    @MainActor
    func testAWalletCreatedAfterARestoreThatGaveUpStartsAsANewOne() async throws {
        let walletIndex = 97
        let seed = KeychainEntryType.bip39Mnemonic(index: walletIndex)
        snapshotAppDefaultsDomain()
        try Keychain.delete(key: seed)
        addTeardownBlock { try? Keychain.delete(key: seed) }
        UserDefaults.standard.removeObject(forKey: "addressTypesToMonitor")
        let writer = WalletSeedWriter(
            stopOnchainWallet: { _ in }, replaceOnchainWallet: { _, _ in throw OnchainTurnGate.TimedOut() }, markCreated: { _, _, _ in },
            openOnchainWallet: { _ in }, markRestore: {}, forgetRestore: {}
        )
        let wallet = WalletViewModel()
        do {
            try await wallet.restoreSeed {
                XCTAssertTrue(wallet.isRestoringWallet)
                try await StartupHandler.restoreWallet(
                    mnemonic: FakeSettings.mnemonic, bip39Passphrase: nil, isImport: false, walletIndex: walletIndex, writer: writer
                )
            }
            XCTFail("Restored")
        } catch {
            XCTAssertEqual(error as? WalletSeedError, .refused)
        }
        XCTAssertFalse(wallet.isRestoringWallet)
        XCTAssertFalse(wallet.isInitializing, "nothing is being set up")
        XCTAssertNil(UserDefaults.standard.string(forKey: "addressTypesToMonitor"))
        XCTAssertFalse(try Keychain.exists(key: seed))

        _ = try await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: walletIndex, writer: writer)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "addressTypesToMonitor"), "nativeSegwit")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "selectedAddressType"), "nativeSegwit")
    }

    func testARestoreRefusesAWrongNumberOfWordsBeforeItTouchesAnything() async {
        let writer = WalletSeedWriter(
            replaceOnchainWallet: { _, _ in XCTFail("Replaced the on-chain wallet") },
            markRestore: { XCTFail("Marked a restore") },
            deletePassphrase: { _ in XCTFail("Deleted the passphrase") }
        )
        do {
            try await StartupHandler.restoreWallet(mnemonic: "one two three", bip39Passphrase: nil, isImport: false, walletIndex: 97, writer: writer)
            XCTFail("Restored three words")
        } catch {
            XCTAssertTrue(error is Bitkit.AppError)
        }
    }

    // MARK: - Import from React Native

    func testAKeychainThatCannotBeReadLeavesTheImportToTheNextLaunch() throws {
        let suite = "StartupHandler.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "rnPinImportOwed")

        let locked = MigrationsService(userDefaults: defaults, hasSeed: { throw KeychainError.failedToLoad })
        XCTAssertThrowsError(try locked.checkNativeWallet())
        XCTAssertThrowsError(try locked.endFailedImport())
        XCTAssertFalse(locked.isMigrationChecked)
        XCTAssertTrue(defaults.bool(forKey: "rnPinImportOwed"))

        let empty = MigrationsService(userDefaults: defaults, hasSeed: { false })
        XCTAssertEqual(try empty.checkNativeWallet(), .none)
        XCTAssertFalse(empty.isMigrationChecked, "the import can run")
        XCTAssertTrue(defaults.bool(forKey: "rnPinImportOwed"))
        XCTAssertFalse(try empty.endFailedImport())
        XCTAssertTrue(empty.isMigrationChecked)
        XCTAssertNil(defaults.object(forKey: "rnPinImportOwed"))

        defaults.removeObject(forKey: "rnMigrationChecked")
        let saved = MigrationsService(userDefaults: defaults, hasSeed: { true })
        XCTAssertEqual(try saved.checkNativeWallet(), .found)
        XCTAssertTrue(saved.isMigrationChecked)
        XCTAssertTrue(try saved.endFailedImport())
    }

    func testAReactNativePassphraseThatCannotBeReadIsNoEmptyOne() throws {
        struct Locked: Error {}
        XCTAssertNil(try MigrationsService.rnPassphrase { nil })
        XCTAssertNil(try MigrationsService.rnPassphrase { Data() })
        XCTAssertEqual(try MigrationsService.rnPassphrase { Data("mine".utf8) }, "mine")
        for load in [{ throw Locked() }, { Data([0xFF, 0xFE]) }] as [() throws -> Data?] {
            XCTAssertThrowsError(try MigrationsService.rnPassphrase(load: load)) {
                XCTAssertEqual($0 as? RNMigrationError, .passphraseUnreadable)
            }
        }
        XCTAssertEqual(AppScene.migrationFailureText(Bitkit.RNMigrationError.passphraseUnreadable), t("migration__passphrase_unreadable"))
        XCTAssertNotEqual(AppScene.migrationFailureText(Locked()), t("migration__passphrase_unreadable"))
    }
}
