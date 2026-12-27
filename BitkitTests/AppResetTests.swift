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
}
