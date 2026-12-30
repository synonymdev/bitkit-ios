@testable import Bitkit
import XCTest

@MainActor
final class AppResetTests: XCTestCase {
    func testAWipeDoesNotRunBesideAWalletThatIsBeingSetUp() async throws {
        let turn = WalletIdentityTurn()
        let hold = Hold()
        let setup = Task { await turn.withTurn { await hold.wait() } }
        await hold.waitUntilReached()
        await assertThrowsAsync {
            try await AppReset.withWalletSetupStopped(turn: turn, timeout: .milliseconds(20)) { XCTFail("wiped") }
        } _: { XCTAssertTrue($0 is WipeBlockedByWalletSetup) }
        hold.release()
        await setup.value
        var didRun = false
        try await AppReset.withWalletSetupStopped(turn: turn, timeout: .seconds(5)) { didRun = true }
        XCTAssertTrue(didRun)
    }

    func testRemoteCleanupThatIgnoresCancellationDoesNotHoldTheWipe() async {
        let started = ContinuousClock.now

        await AppReset.runRemoteCleanup(timeout: .milliseconds(50)) {
            await Task.detached { try? await Task.sleep(for: .seconds(3)) }.value
        }

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testRemoteCleanupThatFinishesInTimeRuns() async {
        var didRun = false

        await AppReset.runRemoteCleanup(timeout: .seconds(5)) {
            didRun = true
        }

        XCTAssertTrue(didRun)
    }

    func testPrivateEndpointRemovalTheWipeStoppedWaitingForRecordsNoPendingCleanup() async {
        snapshotAppDefaults(PublicPaykitService.cleanupPendingKey, PrivatePaykitService.cleanupPendingKey)
        PublicPaykitService.setCleanupPending(false)
        PrivatePaykitService.setContactSharingCleanupPending(false)

        let removal = Task { await PubkyProfileManager.removePrivatePaykitEndpointsForWipe(context: "AppResetTests") }
        removal.cancel()
        await removal.value

        XCTAssertFalse(PublicPaykitService.isCleanupPending)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: PrivatePaykitService.cleanupPendingKey))
    }

    func testABoundedWaitThatRunsOverFailsTheStep() async {
        let started = ContinuousClock.now

        await assertThrowsAsync {
            try await AppReset.bounded("test", timeout: .milliseconds(50)) {
                await Task.detached { try? await Task.sleep(for: .seconds(3)) }.value
            }
        }

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testTheKeychainStepKeepsThePinItsCounterAndTheIntent() throws {
        let kept: [KeychainEntryType] = [.securityPin, .pinFailedAttempts, .wipePending]
        snapshotAppDefaults(
            WalletViewModel.routingDataCleanupDoneKey(walletIndex: 0),
            WalletViewModel.routingDataCleanupAttemptsKey(walletIndex: 0)
        )
        addTeardownBlock {
            for key in kept + [.bip39Mnemonic(index: 0)] {
                try? Keychain.delete(key: key)
            }
        }
        for key in kept {
            try Keychain.upsert(key: key, data: Data("kept".utf8))
        }
        try Keychain.upsert(key: .bip39Mnemonic(index: 0), data: Data("seed".utf8))

        try AppReset.wipeKeychain()

        for key in kept {
            XCTAssertEqual(try Keychain.loadString(key: key), "kept", "\(key.storageKey) must outlive the keychain step")
        }
        XCTAssertNil(try Keychain.loadString(key: .bip39Mnemonic(index: 0)))
    }

    /// A wipe cut short runs this step again at the next launch, before a wallet can be created or restored.
    func testTheSettingsStepForgetsTheReceiveAddressTheRequestAndTheAddressTypes() async throws {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        let wallet = WalletViewModel()
        let session = SessionManager()
        AppReset.register(app: app, wallet: wallet, session: session, hardwareWallets: HwWalletManager())
        let defaults = UserDefaults.standard
        defaults.set("bcrt1pold", forKey: "onchainAddress")
        defaults.set("bitcoin:bcrt1pold", forKey: "bip21")
        SettingsViewModel.shared.selectedAddressType = .taproot
        SettingsViewModel.shared.addressTypesToMonitor = [.nativeSegwit, .taproot]

        let steps = try XCTUnwrap(AppReset.attached())
        // It ends with checks of the Paykit state, which other tests may have left
        try? await steps.run(.resetSettings)

        XCTAssertEqual(defaults.string(forKey: "onchainAddress") ?? "", "")
        XCTAssertEqual(defaults.string(forKey: "bip21") ?? "", "")
        XCTAssertEqual(SettingsViewModel.shared.selectedAddressType, .nativeSegwit)
        XCTAssertEqual(SettingsViewModel.shared.addressTypesToMonitor, [.nativeSegwit])
        XCTAssertNotEqual(defaults.string(forKey: "selectedAddressType"), "taproot")
        withExtendedLifetime((app, wallet, session)) {}
    }

    // MARK: - Files of the React Native app

    private static let neighbours = oldAppFiles.filter { !$0.hasPrefix("ldk/") && !$0.hasPrefix("mmkv/") }

    func testAWipeDeletesTheTwoFoldersOfTheOldAppAndTheLockoutDoesToo() async throws {
        let old = Bitkit.MigrationsService.shared
        try XCTSkipIf(old.loadFromRNKeychain(key: .mnemonic(walletName: "wallet0")) != nil, "This simulator holds a React Native wallet")
        addTeardownBlock { Bitkit.MigrationsService.shared = old }
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        let wallet = WalletViewModel()
        let session = SessionManager()
        AppReset.register(app: app, wallet: wallet, session: session, hardwareWallets: HwWalletManager())

        for isLockout in [false, true] {
            let documents = try makeOldAppFiles()
            Bitkit.MigrationsService.shared = Bitkit.MigrationsService(documentsUrl: documents)
            let store = FakePinLockoutStore()
            store.pin = "1234"
            let coordinator = WipeCoordinator(store: store, makeExecutor: { SettingsStepOnly() }, retryDelays: [])
            if isLockout {
                store.failedAttempts = Env.pinAttempts
                _ = await coordinator.prepareForLaunch()
                XCTAssertEqual(store.intentReason, .pinAttemptsExceeded)
            } else {
                try coordinator.begin(.userReset)
                await coordinator.waitForCurrentAttempt()
            }
            XCTAssertEqual(try oldAppFiles(in: documents), Self.neighbours, "lockout: \(isLockout)")
            XCTAssertTrue(Bitkit.MigrationsService.shared.isMigrationChecked)

            // A wipe that was cut short runs the step again
            try? await XCTUnwrap(AppReset.attached()).run(.resetSettings)
            XCTAssertEqual(try oldAppFiles(in: documents), Self.neighbours)
        }
        withExtendedLifetime((app, wallet, session)) {}
    }

    /// No import ended here, as when 3.2.1 was cut short in the middle of one.
    func testAWipeDeletesTheOldKeychainAndFilesOnlyOfTheSameWallet() async throws {
        let old = Bitkit.MigrationsService.shared
        let keys: [Bitkit.RNKeychainKey] = [.mnemonic(walletName: "wallet0"), .passphrase(walletName: "wallet0"), .pin]
        for key in keys {
            try XCTSkipIf(old.loadFromRNKeychain(key: key) != nil, "This simulator holds a React Native wallet")
        }
        snapshotAppDefaultsDomain()
        addTeardownBlock {
            Bitkit.MigrationsService.shared = old
            old.cleanupRNKeychain()
            for key in [KeychainEntryType.bip39Mnemonic(index: 0), .bip39Passphrase(index: 0)] {
                try? Keychain.delete(key: key)
            }
        }
        let app = AppViewModel()
        let wallet = WalletViewModel()
        let session = SessionManager()
        AppReset.register(app: app, wallet: wallet, session: session, hardwareWallets: HwWalletManager())

        let mine = Data("mine".utf8)
        let cases: [(name: String, phrase: String?, oldPassphrase: Data, isDeleted: Bool)] = [
            ("the same wallet", "old words", mine, true),
            ("another phrase", "new words", mine, false),
            ("another passphrase", "old words", Data("other".utf8), false),
            ("unreadable", "old words", Data([0xFF, 0xFE]), false),
            ("cut short after this app's keychain was gone", nil, mine, false),
        ]
        for test in cases {
            old.cleanupRNKeychain()
            let documents = try makeOldAppFiles()
            let migrations = Bitkit.MigrationsService(documentsUrl: documents)
            Bitkit.MigrationsService.shared = migrations
            UserDefaults.standard.removeObject(forKey: "rnMigrationCompleted")
            for (key, value) in zip(keys, [Data("old words".utf8), test.oldPassphrase, Data("1234".utf8)]) {
                let entry: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: key.service,
                    kSecAttrAccount as String: key.service, kSecValueData as String: value,
                ]
                XCTAssertEqual(SecItemAdd(entry as CFDictionary, nil), errSecSuccess, test.name)
            }
            try Keychain.delete(key: .bip39Mnemonic(index: 0))
            try Keychain.delete(key: .bip39Passphrase(index: 0))
            if let phrase = test.phrase {
                try Keychain.saveString(key: .bip39Passphrase(index: 0), str: "mine")
                try Keychain.saveString(key: .bip39Mnemonic(index: 0), str: phrase)
            }
            migrations.removeImportedRNKeychain()
            XCTAssertTrue(try migrations.hasRNMnemonic(), "a launch deletes nothing without an import, \(test.name)")

            try AppReset.wipeKeychain()
            // It ends with checks of the Paykit state, which other tests may have left
            try? await XCTUnwrap(AppReset.attached()).run(.resetSettings)

            for key in keys {
                XCTAssertEqual(try migrations.loadFromRNKeychain(key: key) == nil, test.isDeleted, "\(key.service), \(test.name)")
            }
            XCTAssertEqual(try oldAppFiles(in: documents), test.isDeleted ? Self.neighbours : Self.oldAppFiles, test.name)
            // The next launch imports nothing, and takes nothing for the keychain of a deleted app
            XCTAssertTrue(migrations.isMigrationChecked, test.name)
            XCTAssertFalse(try migrations.checkOrphanedRNKeychain(), test.name)
        }
        withExtendedLifetime((app, wallet, session)) {}
    }

    /// The app died after the phrase was deleted, or the two could not be deleted then.
    func testTheOldPassphraseAndPinGoWhenTheirPhraseIsGone() throws {
        let real = Bitkit.MigrationsService.shared
        let rest: [Bitkit.RNKeychainKey] = [.passphrase(walletName: "wallet0"), .pin]
        for key in rest + [.mnemonic(walletName: "wallet0")] {
            try XCTSkipIf(real.loadFromRNKeychain(key: key) != nil, "This simulator holds a React Native wallet")
        }
        let suite = "AppReset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            real.cleanupRNKeychain()
            defaults.removePersistentDomain(forName: suite)
        }
        func add(_ key: Bitkit.RNKeychainKey, _ value: Data) {
            let entry: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: key.service,
                kSecAttrAccount as String: key.service, kSecValueData as String: value,
            ]
            XCTAssertEqual(SecItemAdd(entry as CFDictionary, nil), errSecSuccess)
        }
        let unreadable: () throws -> Data? = { throw KeychainError.failedToLoad }
        enum Phrase: CaseIterable { case absent, unreadable, noText, empty }
        for phrase in Phrase.allCases {
            for (isWipe, isCompleted) in [(true, false), (false, true), (false, false)] {
                real.cleanupRNKeychain()
                defaults.set(isCompleted, forKey: "rnMigrationCompleted")
                for key in rest {
                    add(key, Data("old".utf8))
                }
                if phrase == .noText {
                    add(.mnemonic(walletName: "wallet0"), Data([0xFF, 0xFE]))
                } else if phrase == .empty {
                    add(.mnemonic(walletName: "wallet0"), Data())
                }
                let migrations = Bitkit.MigrationsService(
                    userDefaults: defaults, loadOldPhrase: phrase == .unreadable ? unreadable : nil
                )

                migrations.removeImportedRNKeychain(isWipe: isWipe)

                let isDeleted = phrase == .absent && (isWipe || isCompleted)
                for key in rest {
                    XCTAssertEqual(
                        try real.loadFromRNKeychain(key: key) == nil, isDeleted,
                        "\(key.service), phrase \(phrase), wipe \(isWipe), completed \(isCompleted)"
                    )
                }
            }
        }
    }

    /// Without the files the next launch takes the phrase for one of a deleted app and deletes it with its passphrase.
    func testAWipeKeepsTheFilesWhileTheOldPhraseIsThereOrUnknown() throws {
        let documents = try makeOldAppFiles()
        for phrase in [{ Data("words".utf8) }, { Data([0xFF, 0xFE]) }, { throw KeychainError.failedToLoad }] as [() throws -> Data?] {
            Bitkit.MigrationsService(documentsUrl: documents, loadOldPhrase: phrase).deleteOldAppFiles()
            XCTAssertEqual(try oldAppFiles(in: documents), Self.oldAppFiles)
        }
        Bitkit.MigrationsService(documentsUrl: documents, loadOldPhrase: { nil }).deleteOldAppFiles()
        XCTAssertEqual(try oldAppFiles(in: documents), Self.neighbours)
    }

    func testAnOldFileThatCannotBeDeletedDoesNotHoldTheWipe() throws {
        let documents = try makeOldAppFiles()
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: documents.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: documents.path) }

        Bitkit.MigrationsService(documentsUrl: documents, loadOldPhrase: { nil }).deleteOldAppFiles()

        XCTAssertTrue(manager.fileExists(atPath: documents.appendingPathComponent("mmkv").path))
        XCTAssertTrue(manager.fileExists(atPath: documents.appendingPathComponent("ldk").path))
    }
}

/// Runs the real settings step, and none that deletes a keychain or a database.
@MainActor
private struct SettingsStepOnly: WipeStepExecutor {
    func withWipeScope(permitsRemoteCleanup _: Bool, _ steps: () async throws -> Void) async throws {
        try await steps()
    }

    func withLocalStateWipeScope(_ steps: () async throws -> Void) async throws {
        try await steps()
    }

    func run(_ step: WipeStep) async throws {
        guard step == .resetSettings else { return }
        // It ends with checks of the Paykit state, which other tests may have left
        try? await AppReset.attached()?.run(step)
    }

    func finish(reason _: WipeReason?) {}
}
