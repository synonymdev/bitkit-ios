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

    /// Without the files the next launch takes the phrase for one of a deleted app and deletes it with its passphrase.
    func testAWipeKeepsTheFilesWhileTheOldPhraseIsThereOrUnknown() throws {
        let documents = try makeOldAppFiles()
        let migrations = Bitkit.MigrationsService(documentsUrl: documents)
        for phrase in [{ Data("words".utf8) }, { Data([0xFF, 0xFE]) }, { throw KeychainError.failedToLoad }] as [() throws -> Data?] {
            migrations.deleteOldAppFiles(oldPhrase: phrase)
            XCTAssertEqual(try oldAppFiles(in: documents), Self.oldAppFiles)
        }
        migrations.deleteOldAppFiles(oldPhrase: { nil })
        XCTAssertEqual(try oldAppFiles(in: documents), Self.neighbours)
    }

    func testAnOldFileThatCannotBeDeletedDoesNotHoldTheWipe() throws {
        let documents = try makeOldAppFiles()
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: documents.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: documents.path) }

        Bitkit.MigrationsService(documentsUrl: documents).deleteOldAppFiles(oldPhrase: { nil })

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
