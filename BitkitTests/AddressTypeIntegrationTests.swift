@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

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
        // `SettingsViewModel.shared`'s `@AppStorage` does not observe it — so without this the cached
        // `selectedAddressType` carries between tests and `setMonitoring` returns early at its
        // "same as selected" guard, before the balance check the test means to exercise.
        await MainActor.run { settings.resetToDefaults() }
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

    // MARK: - Retry / Polling Helpers

    private static let retryDelayNanoseconds: UInt64 = 2_000_000_000
    private static let balancePollIntervalNanoseconds: UInt64 = 3_000_000_000
    private nonisolated static let balanceTimeout: TimeInterval = 120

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

    @MainActor
    private func addAddressTypeToMonitorWithRetry(_ addressType: LDKNode.AddressType) async throws {
        try await withRetry("Add \(addressType.stringValue) to monitor") {
            do {
                try await settings.lightningService.addAddressTypeToMonitor(addressType)
            } catch {
                // A retry after a partially applied add lands here; the node is already where we want it.
                guard Self.isAlreadyMonitored(error) else { throw error }
            }
        }
    }

    private static func isAlreadyMonitored(_ error: Error) -> Bool {
        guard let nodeError = error as? NodeError ?? (error as? Bitkit.AppError)?.underlyingError as? NodeError else {
            return false
        }

        if case .AddressTypeAlreadyMonitored = nodeError {
            return true
        }
        return false
    }

    /// Waits for funds to show up for an address type rather than assuming a fixed confirmation
    /// delay. Regtest confirms almost immediately locally but can lag well past 15s on CI.
    @discardableResult
    @MainActor
    private func waitForBalance(
        _ addressType: LDKNode.AddressType,
        atLeast minimumSats: UInt64,
        timeout: TimeInterval = AddressTypeIntegrationTests.balanceTimeout,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> UInt64 {
        let deadline = Date().addingTimeInterval(timeout)
        var lastBalance: UInt64 = 0

        repeat {
            do {
                try await syncWithRetry()
                lastBalance = try await settings.lightningService.getBalanceForAddressType(addressType).totalSats
                if lastBalance >= minimumSats {
                    return lastBalance
                }
                Logger.test(
                    "Waiting for \(addressType.stringValue) balance: \(lastBalance)/\(minimumSats) sats",
                    context: "AddressTypeIntegrationTests"
                )
            } catch {
                Logger.test("Balance poll for \(addressType.stringValue) failed, retrying: \(error)", context: "AddressTypeIntegrationTests")
            }

            try await Task.sleep(nanoseconds: Self.balancePollIntervalNanoseconds)
        } while Date() < deadline

        XCTFail(
            "Timed out after \(Int(timeout))s waiting for \(addressType.stringValue) balance of \(minimumSats) sats, last saw \(lastBalance)",
            file: file,
            line: line
        )
        return lastBalance
    }

    /// `setMonitoring` collapses LDK failures into `false`, so a transient timeout is
    /// indistinguishable from a rejection. Retry, then report the recorded cause.
    @MainActor
    private func enableMonitoring(
        _ addressType: LDKNode.AddressType,
        attempts: Int = 3,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for attempt in 1 ... attempts {
            if await settings.setMonitoring(addressType, enabled: true, wallet: nil) {
                return
            }

            Logger.test(
                "Enabling \(addressType.stringValue) monitoring failed on attempt \(attempt)/\(attempts): \(addressTypeFailureCause)",
                context: "AddressTypeIntegrationTests"
            )
            guard attempt < attempts else { break }
            try? await Task.sleep(nanoseconds: Self.retryDelayNanoseconds)
        }

        XCTFail(
            "Enabling \(addressType.stringValue) monitoring failed after \(attempts) attempts: \(addressTypeFailureCause)",
            file: file,
            line: line
        )
    }

    /// Same collapse-to-`false` problem as `setMonitoring`, on the primary address type.
    @MainActor
    private func selectAddressType(
        _ addressType: LDKNode.AddressType,
        attempts: Int = 3,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for attempt in 1 ... attempts {
            if await settings.updateAddressType(addressType, wallet: nil) {
                return
            }

            Logger.test(
                "Selecting \(addressType.stringValue) failed on attempt \(attempt)/\(attempts): \(addressTypeFailureCause)",
                context: "AddressTypeIntegrationTests"
            )
            guard attempt < attempts else { break }
            try? await Task.sleep(nanoseconds: Self.retryDelayNanoseconds)
        }

        XCTFail(
            "Selecting \(addressType.stringValue) failed after \(attempts) attempts: \(addressTypeFailureCause)",
            file: file,
            line: line
        )
    }

    @MainActor
    private var addressTypeFailureCause: String {
        settings.lastAddressTypeError.map { "\($0)" } ?? "no error recorded"
    }

    @MainActor
    func testGetBalanceForAddressType() async throws {
        try await setupWalletAndNode()

        Logger.test("Getting balance for nativeSegwit", context: "AddressTypeIntegrationTests")
        let balance = try await settings.lightningService.getBalanceForAddressType(.nativeSegwit)
        XCTAssertGreaterThanOrEqual(balance.totalSats, 0)
        Logger.test("Balance: \(balance.totalSats) sats", context: "AddressTypeIntegrationTests")
    }

    @MainActor
    func testGetChannelFundableBalance() async throws {
        try await setupWalletAndNode()

        Logger.test("Getting channel fundable balance", context: "AddressTypeIntegrationTests")
        let (selectedType, monitoredTypes) = Bitkit.LightningService.addressTypeStateFromUserDefaults()
        let fundable = try await settings.lightningService.getChannelFundableBalance(selectedType: selectedType, monitoredTypes: monitoredTypes)
        XCTAssertGreaterThanOrEqual(fundable, 0)
        Logger.test("Channel fundable: \(fundable) sats", context: "AddressTypeIntegrationTests")
    }

    @MainActor
    func testUpdateAddressType() async throws {
        try await setupWalletAndNode()

        Logger.test("Updating address type to taproot", context: "AddressTypeIntegrationTests")
        await selectAddressType(.taproot)

        XCTAssertEqual(UserDefaults.standard.string(forKey: "selectedAddressType"), "taproot")
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.taproot))
        Logger.test("Address type updated successfully", context: "AddressTypeIntegrationTests")
    }

    @MainActor
    func testUpdateAddressTypeToLegacy() async throws {
        try await setupWalletAndNode()

        Logger.test("Updating address type to legacy", context: "AddressTypeIntegrationTests")
        await selectAddressType(.legacy)

        XCTAssertEqual(UserDefaults.standard.string(forKey: "selectedAddressType"), "legacy")
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.legacy))
        Logger.test("Address type updated to legacy successfully", context: "AddressTypeIntegrationTests")
    }

    @MainActor
    func testSetMonitoringEnable() async throws {
        try await setupWalletAndNode()

        settings.addressTypesToMonitor = [.nativeSegwit]
        UserDefaults.standard.synchronize()

        Logger.test("Enabling monitoring for taproot", context: "AddressTypeIntegrationTests")
        await enableMonitoring(.taproot)
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.taproot))
    }

    @MainActor
    func testSetMonitoringDisableForEmptyTypeSucceeds() async throws {
        try await setupWalletAndNode()

        settings.addressTypesToMonitor = [.nativeSegwit]
        UserDefaults.standard.synchronize()
        await enableMonitoring(.taproot)

        Logger.test("Disabling monitoring for empty taproot type", context: "AddressTypeIntegrationTests")
        let success = await settings.setMonitoring(.taproot, enabled: false, wallet: nil)
        XCTAssertTrue(success, "Disabling empty type should succeed when nativeSegwit remains")
        XCTAssertFalse(settings.addressTypesToMonitor.contains(.taproot))
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.nativeSegwit))
    }

    @MainActor
    func testSetMonitoringDisableLastNativeWitnessFails() async throws {
        try await setupWalletAndNode()

        settings.addressTypesToMonitor = [.nativeSegwit]
        UserDefaults.standard.synchronize()

        Logger.test("Attempting to disable last native witness type", context: "AddressTypeIntegrationTests")
        let success = await settings.setMonitoring(.nativeSegwit, enabled: false, wallet: nil)
        XCTAssertFalse(success, "Disabling last native witness type should fail")
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.nativeSegwit))
    }

    @MainActor
    func testSetMonitoringDisableSelectedTypeFails() async throws {
        try await setupWalletAndNode()

        settings.addressTypesToMonitor = [.nativeSegwit]
        UserDefaults.standard.synchronize()
        await enableMonitoring(.taproot)
        await selectAddressType(.taproot)

        Logger.test("Attempting to disable selected type (taproot)", context: "AddressTypeIntegrationTests")
        let success = await settings.setMonitoring(.taproot, enabled: false, wallet: nil)
        XCTAssertFalse(success, "Disabling selected address type should fail")
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.taproot))
    }

    @MainActor
    func testPruneEmptyAddressTypesAfterRestore() async throws {
        try await setupWalletAndNode()

        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        UserDefaults.standard.synchronize()
        try await addAddressTypeToMonitorWithRetry(.taproot)
        try await syncWithRetry()

        Logger.test("Pruning empty address types after restore", context: "AddressTypeIntegrationTests")
        await settings.pruneEmptyAddressTypesAfterRestore()

        XCTAssertTrue(settings.addressTypesToMonitor.contains(.nativeSegwit))
        let monitored = settings.addressTypesToMonitor
        XCTAssertLessThanOrEqual(monitored.count, 4)
        Logger.test(
            "Pruned monitored types: \(monitored.map(\.stringValue).joined(separator: ","))",
            context: "AddressTypeIntegrationTests"
        )
    }

    func testATypeAMergeAsksForWhileTheNodeDropsItIsWatchedAgain() async throws {
        try await setupWalletAndNode()
        try await addAddressTypeToMonitorWithRetry(.taproot)
        let lightning = settings.lightningService

        // As after a restore: the removal waits for a sync, and a merge asks for the type meanwhile.
        let syncEnds = DispatchSemaphore(value: 0)
        Bitkit.ServiceQueue.ServiceTypes.ldkSync.queue.async { syncEnds.wait() }
        let removal = Task { try await lightning.removeAddressTypeFromMonitor(.taproot) }
        try await Task.sleep(for: .milliseconds(200))
        let addition = Task {
            await settings.monitorOnRunningNode([.taproot], isCurrent: { true }) {
                try await Bitkit.LightningService.shared.addAddressTypeToMonitor($0, isCurrent: $1)
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        syncEnds.signal()
        try await removal.value
        await addition.value

        XCTAssertTrue(lightning.listMonitoredAddressTypes().contains(.taproot))
    }

    // MARK: - Mutex / Concurrency

    @MainActor
    func testUpdateAddressTypeMutexReturnsImmediately() async throws {
        try await setupWalletAndNode()

        Logger.test("Testing updateAddressType mutex guard", context: "AddressTypeIntegrationTests")
        // First call should succeed
        await selectAddressType(.taproot)

        // Same type returns true (guard: addressType == selectedAddressType)
        let sameTypeResult = await settings.updateAddressType(.taproot, wallet: nil)
        XCTAssertTrue(sameTypeResult, "Same type should return true immediately")
    }

    // MARK: - Channel Fundable Balance Excludes Legacy

    @MainActor
    func testGetChannelFundableBalanceExcludesLegacy() async throws {
        try await setupWalletAndNode()

        // Enable legacy monitoring and switch to legacy
        settings.addressTypesToMonitor = [.nativeSegwit, .legacy]
        UserDefaults.standard.synchronize()
        await selectAddressType(.legacy)

        let legacyAddress = try await settings.lightningService.newAddressForType(.legacy)
        Logger.test("Funding legacy address: \(legacyAddress)", context: "AddressTypeIntegrationTests")
        let txId = try await LocalRegtest.deposit(address: legacyAddress, amountSat: 50000)
        XCTAssertFalse(txId.isEmpty)

        try await LocalRegtest.mineBlocks(6)

        // Verify legacy has balance
        try await waitForBalance(.legacy, atLeast: 1)

        // Channel fundable should NOT include legacy
        let fundable = try await settings.lightningService.getChannelFundableBalance(
            selectedType: .legacy,
            monitoredTypes: [.nativeSegwit, .legacy]
        )
        XCTAssertEqual(fundable, 0, "Channel fundable should exclude legacy even when it has balance")
        Logger.test("Channel fundable correctly excludes legacy: \(fundable)", context: "AddressTypeIntegrationTests")
    }

    // MARK: - Disable Monitoring With Balance Fails

    @MainActor
    func testSetMonitoringDisableWithBalanceFails() async throws {
        try await setupWalletAndNode()

        // Enable taproot monitoring
        settings.addressTypesToMonitor = [.nativeSegwit]
        UserDefaults.standard.synchronize()
        await enableMonitoring(.taproot)

        // Fund the taproot address
        let taprootAddress = try await settings.lightningService.newAddressForType(.taproot)
        Logger.test("Funding taproot address: \(taprootAddress)", context: "AddressTypeIntegrationTests")
        let txId = try await LocalRegtest.deposit(address: taprootAddress, amountSat: 50000)
        XCTAssertFalse(txId.isEmpty)

        try await LocalRegtest.mineBlocks(6)

        // Verify taproot has balance
        try await waitForBalance(.taproot, atLeast: 1)

        // Attempt to disable — should fail because of balance
        Logger.test("Attempting to disable taproot monitoring with balance", context: "AddressTypeIntegrationTests")
        let disableSuccess = await settings.setMonitoring(.taproot, enabled: false, wallet: nil)
        XCTAssertFalse(disableSuccess, "Disabling type with balance should fail")
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.taproot), "Taproot should remain monitored")
    }

    // MARK: - Prune Preserves Types With Balance

    @MainActor
    func testPruneEmptyPreservesTypesWithBalance() async throws {
        try await setupWalletAndNode()

        // Enable taproot monitoring
        settings.addressTypesToMonitor = [.nativeSegwit]
        UserDefaults.standard.synchronize()
        await enableMonitoring(.taproot)

        // Fund the taproot address
        let taprootAddress = try await settings.lightningService.newAddressForType(.taproot)
        Logger.test("Funding taproot for prune test: \(taprootAddress)", context: "AddressTypeIntegrationTests")
        let txId = try await LocalRegtest.deposit(address: taprootAddress, amountSat: 50000)
        XCTAssertFalse(txId.isEmpty)

        try await LocalRegtest.mineBlocks(6)
        try await waitForBalance(.taproot, atLeast: 1)

        // Add legacy (will be empty)
        await enableMonitoring(.legacy)
        XCTAssertEqual(settings.addressTypesToMonitor.count, 3)

        Logger.test("Pruning — should remove empty legacy but keep funded taproot", context: "AddressTypeIntegrationTests")
        await settings.pruneEmptyAddressTypesAfterRestore()

        XCTAssertTrue(settings.addressTypesToMonitor.contains(.nativeSegwit), "nativeSegwit should remain")
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.taproot), "Funded taproot should remain")
        XCTAssertFalse(settings.addressTypesToMonitor.contains(.legacy), "Empty legacy should be pruned")
    }

    // MARK: - Address Format Verification

    @MainActor
    func testNewAddressMatchesTypeFormat() async throws {
        try await setupWalletAndNode()

        // Enable all types so LDK creates wallets for each
        settings.addressTypesToMonitor = [.nativeSegwit]
        UserDefaults.standard.synchronize()
        for type in [LDKNode.AddressType.taproot, .nestedSegwit, .legacy] {
            await enableMonitoring(type)
        }

        // Regtest P2PKH addresses start with m or n depending on the hash, so legacy accepts both.
        let expectations: [(LDKNode.AddressType, [String], String)] = [
            (.legacy, ["m", "n"], "Legacy address should start with m or n on regtest"),
            (.nestedSegwit, ["2"], "Nested SegWit address should start with 2 on regtest"),
            (.nativeSegwit, ["bcrt1q"], "Native SegWit address should start with bcrt1q on regtest"),
            (.taproot, ["bcrt1p"], "Taproot address should start with bcrt1p on regtest"),
        ]

        for (type, prefixes, message) in expectations {
            let address = try await settings.lightningService.newAddressForType(type)
            Logger.test("\(type.stringValue) address: \(address)", context: "AddressTypeIntegrationTests")
            XCTAssertTrue(prefixes.contains(where: address.hasPrefix), "\(message), got: \(address)")
        }
    }
}
