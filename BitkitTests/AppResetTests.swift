@testable import Bitkit
import XCTest

@MainActor
final class AppResetTests: XCTestCase {
    func testAWipeResetsContactsBeforeThePaykitWalletStops() async throws {
        let contacts = ContactsManager()
        contacts.shouldOpenAddContactSheet = true
        var resetBeforeStop: Bool?

        try await AppReset.withPubkySessionsHeld(PubkySessionService(), contacts: contacts, stopPaykitWallet: {
            resetBeforeStop = !contacts.shouldOpenAddContactSheet
        }) {}

        XCTAssertEqual(resetBeforeStop, true)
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
}
