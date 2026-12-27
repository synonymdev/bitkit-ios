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

        let mnemonic = try await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: walletIndex)

        XCTAssertEqual(mnemonic.split(separator: " ").count, 12)
        XCTAssertNoThrow(try validateMnemonic(mnemonicPhrase: mnemonic))
        XCTAssertEqual(try Keychain.loadString(key: key), mnemonic)
        // Until the app opens the bitkit-core wallet, one created now is used by ldk-node and owes the scan and the
        // import. The mark would say it does not.
        XCTAssertFalse(FileManager.default.fileExists(atPath: OnchainWalletStorage.createdMarkUrl(walletIndex: walletIndex).path))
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

        let mnemonic = try await StartupHandler.createNewWallet(bip39Passphrase: "first", walletIndex: walletIndex)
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
            hasSeed: { _ in false }, stopOnchainWallet: {}, replaceOnchainWallet: { _ in }, deletePassphrase: { _ in },
            savePassphrase: { _, _ in }, saveSeed: { _, _ in
                atSeed.withLock {
                    $0 = ["addressTypesToMonitor", "onchainAddress", "totalOnchainSats"].map { UserDefaults.standard.string(forKey: $0) ?? "" }
                }
                throw DiedHere()
            }
        )
        func leaveAnEarlierWallet() {
            defaults.set("taproot", forKey: "addressTypesToMonitor")
            defaults.set("bc1qold", forKey: "onchainAddress")
            defaults.set(5000, forKey: "totalOnchainSats")
        }

        leaveAnEarlierWallet()
        try? await StartupHandler.restoreWallet(
            mnemonic: FakeSettings.mnemonic, bip39Passphrase: nil, monitorsAllAddressTypes: true, walletIndex: 97, writer: writer
        )
        XCTAssertEqual(atSeed.withLock { $0 }, ["legacy,nestedSegwit,nativeSegwit,taproot", "", "0"])

        leaveAnEarlierWallet()
        _ = try? await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: 97, writer: writer)
        XCTAssertEqual(atSeed.withLock { $0 }, ["nativeSegwit", "", "0"])
    }

    func testARestoreRefusesAWrongNumberOfWordsBeforeItTouchesAnything() async {
        let writer = WalletSeedWriter(
            replaceOnchainWallet: { _ in XCTFail("Replaced the on-chain wallet") },
            deletePassphrase: { _ in XCTFail("Deleted the passphrase") }
        )
        do {
            try await StartupHandler.restoreWallet(mnemonic: "one two three", bip39Passphrase: nil, walletIndex: 97, writer: writer)
            XCTFail("Restored three words")
        } catch {
            XCTAssertTrue(error is Bitkit.AppError)
        }
    }

    // MARK: - Import from React Native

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
