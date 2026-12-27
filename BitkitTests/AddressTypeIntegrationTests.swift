@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

/// The address types of a real ldk-node, which pays closed channels to its own addresses.
@MainActor
final class AddressTypeIntegrationTests: XCTestCase {
    let walletIndex = 0
    let settings = SettingsViewModel.shared

    override func setUp() async throws {
        try await super.setUp()
        // `resetToDefaults()` writes ~30 real keys. The keychain wipe and LDK storage are namespaced
        // under test; the app's preferences are not, so snapshot the domain and restore it afterwards.
        snapshotAppDefaultsDomain()
        // A running node persists address-search indexes as transactions arrive. Teardown blocks run
        // last-in, first-out, so stopping it here lands before the restore above; `tearDown()` runs
        // after both and would stop it too late.
        addTeardownBlock { [settings] in
            let lightning = await MainActor.run { settings.lightningService }
            let isRunning = await MainActor.run { lightning.status?.isRunning == true }
            if isRunning {
                try? await lightning.stop()
            }
        }
        // Reset here rather than in tearDown. The domain restore only fixes disk, and
        // `SettingsViewModel.shared`'s `@AppStorage` does not observe it, so the types of an earlier
        // test would go into the node's setup.
        await MainActor.run {
            settings.resetToDefaults()
        }
        Logger.test("Starting address type integration test setup", context: "AddressTypeIntegrationTests")
        try Keychain.wipeEntireKeychain()
    }

    override func tearDown() async throws {
        let lightning = await MainActor.run { settings.lightningService }
        lightning.dumpLdkLogs()
        try Keychain.wipeEntireKeychain()
        let isRunning = await MainActor.run { lightning.status?.isRunning == true }
        if isRunning {
            try? await lightning.stop()
        }
        try? await lightning.wipeStorage(walletIndex: walletIndex)
        try await super.tearDown()
    }

    /// Skip if not regtest - integration tests require regtest
    private func skipIfNotRegtest() throws {
        guard Env.network == .regtest else {
            throw XCTSkip("Address type integration tests require regtest")
        }
    }

    /// Shared setup: create wallet, start lightning node, sync
    private func setupWalletAndNode() async throws {
        try skipIfNotRegtest()
        let mnemonic = try await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: walletIndex)
        XCTAssertFalse(mnemonic.isEmpty)
        let lightning = await MainActor.run { settings.lightningService }
        try await lightning.setup(walletIndex: walletIndex)
        try await lightning.start()
        try await syncWithRetry()
    }

    // MARK: - Retry Helpers

    private static let retryDelayNanoseconds: UInt64 = 2_000_000_000

    /// LDK wallet operations time out under load on CI runners (`NodeError.WalletOperationTimeout`),
    /// which is a property of the runner rather than of the code under test.
    private func withRetry(_ label: String, attempts: Int = 3, operation: () async throws -> Void) async throws {
        for attempt in 1 ... attempts {
            do {
                try await operation()
                return
            } catch {
                Logger.test("\(label) attempt \(attempt)/\(attempts) failed: \(error)", context: "AddressTypeIntegrationTests")
                guard attempt < attempts else { throw error }
                try await Task.sleep(nanoseconds: Self.retryDelayNanoseconds)
            }
        }
    }

    private func syncWithRetry() async throws {
        let lightning = await MainActor.run { settings.lightningService }
        try await withRetry("Sync") { try await lightning.sync() }
    }

    /// A retry after a change that was applied and then timed out finds the node where it should be.
    private func change(_ label: String, to types: Set<Bitkit.AddressType>, operation: () async throws -> Void) async throws {
        try await withRetry(label) {
            guard try await monitored() != types else { return }
            try await operation()
        }
    }

    private func monitored() async throws -> Set<Bitkit.AddressType> {
        try await Set(LdkAddressTypes.shared.monitoredAddressTypes())
    }

    // MARK: - Address types

    func testARunningNodeAddsSelectsAndRemovesAnAddressType() async throws {
        try await setupWalletAndNode()
        let node = LdkAddressTypes.shared
        let atStart = try await monitored()
        XCTAssertEqual(atStart, [.nativeSegwit])

        try await change("Add taproot", to: [.nativeSegwit, .taproot]) { try await node.addMonitoredAddressType(.taproot) }
        let added = try await monitored()
        XCTAssertEqual(added, [.nativeSegwit, .taproot])

        try await withRetry("Select taproot") { try await node.setPrimaryAddressType(.taproot) }
        let selected = try await monitored()
        XCTAssertEqual(selected, [.nativeSegwit, .taproot], "The type that was selected before stays monitored")

        try await withRetry("Select nativeSegwit") { try await node.setPrimaryAddressType(.nativeSegwit) }
        try await change("Remove taproot", to: [.nativeSegwit]) { try await node.removeMonitoredAddressType(.taproot) }
        let removed = try await monitored()
        XCTAssertEqual(removed, [.nativeSegwit])
    }
}
