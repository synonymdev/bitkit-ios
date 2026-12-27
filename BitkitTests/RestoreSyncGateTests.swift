@testable import Bitkit
import XCTest

/// After a restore, empty address types are switched off once the on-chain wallet has found every earlier payment.
@MainActor
final class RestoreSyncGateTests: XCTestCase {
    override func setUp() {
        super.setUp()
        snapshotAppDefaults("pendingRestoreActivitySeenSince", "pendingRestoreAddressTypePrune", "restoreSyncedBlockHeight")
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 0
        SettingsViewModel.shared.pendingRestoreAddressTypePrune = false
    }

    func testPruneWaitsUntilTheHistoryIsComplete() async throws {
        SettingsViewModel.shared.pendingRestoreAddressTypePrune = true
        let source = OnchainReadinessSource()
        let app = try makeApp(source)

        for change in [{ $0.isOpen = false }, { $0.syncedOnce = false }, { $0.scanOwed = true },
                       { $0.importOwed = true }] as [(inout OnchainReadiness)
            -> Void]
        {
            var readiness = OnchainReadiness.ready
            change(&readiness)
            source.current = readiness
            await nextMainTurn()
            XCTAssertNil(app.restorePruneTask, "\(readiness)")
        }
        // The node's syncs say nothing about the on-chain wallet
        app.handleNodeEvent(.ldk(.syncCompleted(syncType: .onchainWallet, syncedBlockHeight: 100)))
        XCTAssertNil(app.restorePruneTask)

        source.current = .ready
        await nextMainTurn()
        XCTAssertNotNil(app.restorePruneTask)
        // Never prune the host wallet's address types.
        app.restorePruneTask?.cancel()
        XCTAssertTrue(SettingsViewModel.shared.pendingRestoreAddressTypePrune, "an app that dies in the wait has not pruned")
    }

    private func nextMainTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    func testTheRequestToPruneIsKeptUntilThePruneLookedAtEveryType() async throws {
        SettingsViewModel.shared.pendingRestoreAddressTypePrune = true
        let app = try makeApp()
        let prune = FakePrune(results: [false, true])

        app.startRestorePrune(delay: .zero, prune: prune.run)
        await app.restorePruneTask?.value
        XCTAssertTrue(SettingsViewModel.shared.pendingRestoreAddressTypePrune)
        XCTAssertNil(app.restorePruneTask)

        app.startRestorePrune(delay: .zero, prune: prune.run)
        await app.restorePruneTask?.value
        XCTAssertFalse(SettingsViewModel.shared.pendingRestoreAddressTypePrune)
        XCTAssertEqual(prune.wasRequested, [true, true], "the request stands while the prune runs")

        app.startRestorePrune(delay: .zero, prune: prune.run)
        XCTAssertNil(app.restorePruneTask, "nothing is pruned without the request")
    }

    func testSyncsThatFollowDoNotStartASecondPrune() async throws {
        SettingsViewModel.shared.pendingRestoreAddressTypePrune = true
        let app = try makeApp()
        let prune = FakePrune(results: [false, false, false])
        let first = Task { @MainActor in
            for _ in 0 ..< 3 {
                app.startRestorePrune(delay: .milliseconds(50), prune: prune.run)
            }
            await app.restorePruneTask?.value
        }
        await first.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(prune.wasRequested.count, 1)
    }

    func testAWipeEndsThePruneThatWaits() async throws {
        SettingsViewModel.shared.pendingRestoreAddressTypePrune = true
        let app = try makeApp()
        let prune = FakePrune(results: [true, true])
        app.startRestorePrune(delay: .seconds(60), prune: prune.run)
        await app.cancelMigrationSyncForWipe()
        XCTAssertNil(app.restorePruneTask)
        app.startRestorePrune(delay: .zero, prune: prune.run)
        XCTAssertNil(app.restorePruneTask, "a wipe is under way")
        XCTAssertEqual(prune.wasRequested, [])
        XCTAssertTrue(SettingsViewModel.shared.pendingRestoreAddressTypePrune)
    }

    /// An app with its own migration state, so the host's never runs a post-migration sync here.
    private func makeApp(_ readiness: OnchainReadinessSource? = nil) throws -> AppViewModel {
        let suite = "RestoreSyncGate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppViewModel(
            sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
            migrations: Bitkit.MigrationsService(userDefaults: defaults),
            postMigrationSyncOperations: PostMigrationSyncOperations(syncPayments: {}, markActivitiesSeen: {}, reapplyMetadata: { _ in }),
            onchainReadiness: readiness ?? OnchainReadinessSource()
        )
    }
}

@MainActor
private final class FakePrune {
    private var results: [Bool]
    /// Whether the request stood, for each run.
    private(set) var wasRequested: [Bool] = []

    init(results: [Bool]) {
        self.results = results
    }

    func run() async -> Bool {
        wasRequested.append(SettingsViewModel.shared.pendingRestoreAddressTypePrune)
        return results.removeFirst()
    }
}
