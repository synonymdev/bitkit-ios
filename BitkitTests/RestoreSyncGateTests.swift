@testable import Bitkit
import LDKNode
import XCTest

/// After a restore, the empty address type prune and the restore hold wait for every on-chain wallet: ldk-node syncs
/// the extra wallets in their own pass, after which the wallet's own pass no longer means they are synced.
@MainActor
final class RestoreSyncGateTests: XCTestCase {
    /// The test target compiles its own copy of `LightningService`; `AppViewModel` reads the app's.
    override func setUp() {
        super.setUp()
        snapshotAppDefaults("pendingRestoreActivitySeenSince", "pendingRestoreAddressTypePrune", "restoreSyncedBlockHeight")
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 0
        SettingsViewModel.shared.pendingRestoreAddressTypePrune = false
        Bitkit.LightningService.shared.resetOnchainSyncs()
    }

    override func tearDown() {
        Bitkit.LightningService.shared.resetOnchainSyncs()
        super.tearDown()
    }

    func testPruneWaitsForTheExtraWalletsPass() throws {
        SettingsViewModel.shared.pendingRestoreAddressTypePrune = true
        let app = try makeApp()

        sync(app, .onchainWallet, height: 100)
        sync(app, .lightningWallet, height: 100)
        XCTAssertNil(app.restorePruneTask)

        sync(app, .additionalOnchainWallets, height: 98)
        XCTAssertNotNil(app.restorePruneTask)
        // Never prune the host wallet's address types.
        app.restorePruneTask?.cancel()
        XCTAssertTrue(SettingsViewModel.shared.pendingRestoreAddressTypePrune, "an app that dies in the wait has not pruned")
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

    func testRestoreHoldWaitsForTheExtraWalletsPassAndRecordsTheirLowerHeight() async throws {
        // Activities started before 1 s past the epoch: the sweep marks none of the host's activities seen.
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 1
        let app = try makeApp()
        XCTAssertTrue(app.holdReceiveDuringRestore(txid: "tx", amountSats: 1000))

        sync(app, .onchainWallet, height: 100)
        sync(app, .lightningWallet, height: 100)
        XCTAssertTrue(app.restoreHeldReceives.isEmpty)

        sync(app, .additionalOnchainWallets, height: 98)
        XCTAssertTrue(app.restoreHeldReceives.isEmpty)
        for _ in 0 ..< 50 where SettingsViewModel.shared.pendingRestoreActivitySeen {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertFalse(SettingsViewModel.shared.pendingRestoreActivitySeen)
        XCTAssertEqual(SettingsViewModel.shared.restoreSyncedBlockHeight, 98)
    }

    func testReceiveAfterTheWalletPassIsPresentedWhenTheExtraWalletsPassOpensTheGate() async throws {
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 1
        let app = try makeApp()
        XCTAssertTrue(app.holdReceiveDuringRestore(txid: "history", amountSats: 1000))

        // The wallet's own pass ends the restore scan; the extra wallets' first scan is still running.
        sync(app, .onchainWallet, height: 100)
        XCTAssertNil(Bitkit.LightningService.shared.allOnchainWalletsSyncedHeight)

        // A later wallet pass, inside the hold, sees a new payment.
        XCTAssertTrue(app.holdReceiveDuringRestore(txid: "new", amountSats: 1000))

        // The extra wallets' pass opens the gate, with a spy in place of the received sheet.
        Bitkit.LightningService.shared.recordOnchainSync(.additionalOnchainWallets, height: 98, hasAdditionalWallets: true)
        let height = try XCTUnwrap(Bitkit.LightningService.shared.allOnchainWalletsSyncedHeight)
        XCTAssertTrue(app.beginCompletingPendingRestoreActivitySeen())
        var presented: [String] = []
        await app.completePendingRestoreActivitySeen(
            syncedBlockHeight: height,
            markAllSeen: { _ in true },
            presentReceive: { txid, _ in presented.append(txid) }
        )

        XCTAssertEqual(presented, ["new"])
    }

    func testAFailedSweepKeepsTheReceivesHeldAfterTheWalletPassForTheRetry() async throws {
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 1
        let app = try makeApp()
        sync(app, .onchainWallet, height: 100)
        XCTAssertTrue(app.holdReceiveDuringRestore(txid: "new", amountSats: 1000))

        Bitkit.LightningService.shared.recordOnchainSync(.additionalOnchainWallets, height: 98, hasAdditionalWallets: true)
        XCTAssertTrue(app.beginCompletingPendingRestoreActivitySeen())
        await app.completePendingRestoreActivitySeen(syncedBlockHeight: 98, markAllSeen: { _ in false }, presentReceive: { _, _ in })
        XCTAssertTrue(SettingsViewModel.shared.pendingRestoreActivitySeen)

        // The next wallet pass must not drop it as restore history.
        app.dropRestoreScanReceivesIfNeeded(syncType: .onchainWallet, syncedBlockHeight: 101)
        XCTAssertEqual(app.restoreHeldReceives.count, 1)
        XCTAssertTrue(app.beginCompletingPendingRestoreActivitySeen())
        var presented: [String] = []
        await app.completePendingRestoreActivitySeen(
            syncedBlockHeight: 98,
            markAllSeen: { _ in true },
            presentReceive: { txid, _ in presented.append(txid) }
        )

        XCTAssertEqual(presented, ["new"])
    }

    func testAConfirmationAfterTheWalletPassIsPresentedWhenTheExtraWalletsFinishHigher() async throws {
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 1
        let app = try makeApp()
        sync(app, .onchainWallet, height: 100)
        let now = UInt64(Date().timeIntervalSince1970)
        XCTAssertTrue(app.holdReceiveDuringRestore(txid: "new", amountSats: 1000, blockHeight: 101, confirmationTime: now))

        Bitkit.LightningService.shared.recordOnchainSync(.onchainWallet, height: 101, hasAdditionalWallets: true)
        Bitkit.LightningService.shared.recordOnchainSync(.additionalOnchainWallets, height: 101, hasAdditionalWallets: true)
        let height = try XCTUnwrap(Bitkit.LightningService.shared.allOnchainWalletsSyncedHeight)
        XCTAssertTrue(app.beginCompletingPendingRestoreActivitySeen())
        var presented: [String] = []
        await app.completePendingRestoreActivitySeen(
            syncedBlockHeight: height,
            markAllSeen: { _ in true },
            presentReceive: { txid, _ in presented.append(txid) }
        )

        XCTAssertEqual(presented, ["new"])
        XCTAssertEqual(SettingsViewModel.shared.restoreSyncedBlockHeight, 101)
    }

    func testAConfirmationAtTheWalletPassStaysQuietWhenTheExtraWalletsFinishLower() async throws {
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 1
        let app = try makeApp()
        sync(app, .onchainWallet, height: 100)
        let now = UInt64(Date().timeIntervalSince1970)
        XCTAssertTrue(app.holdReceiveDuringRestore(txid: "history", amountSats: 1000, blockHeight: 100, confirmationTime: now))

        Bitkit.LightningService.shared.recordOnchainSync(.additionalOnchainWallets, height: 98, hasAdditionalWallets: true)
        XCTAssertTrue(app.beginCompletingPendingRestoreActivitySeen())
        var presented: [String] = []
        await app.completePendingRestoreActivitySeen(
            syncedBlockHeight: 98,
            markAllSeen: { _ in true },
            presentReceive: { txid, _ in presented.append(txid) }
        )

        XCTAssertTrue(presented.isEmpty)
    }

    func testTheWalletPassHeightCountsWhenTheExtraWalletsEventIsHandledFirst() async throws {
        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 1
        let app = try makeApp()
        // Both passes recorded, the wallet's own event still queued behind the extra wallets'.
        XCTAssertTrue(app.beginCompletingPendingRestoreActivitySeen(walletSyncedHeight: 102))
        let now = UInt64(Date().timeIntervalSince1970)
        // The wallet's restore history, delivered during the sweep.
        XCTAssertTrue(app.holdReceiveDuringRestore(txid: "history", amountSats: 1000, blockHeight: 101, confirmationTime: now))
        app.dropRestoreScanReceivesIfNeeded(syncType: .onchainWallet, syncedBlockHeight: 102)

        var presented: [String] = []
        await app.completePendingRestoreActivitySeen(
            syncedBlockHeight: 98,
            markAllSeen: { _ in true },
            presentReceive: { txid, _ in presented.append(txid) }
        )

        XCTAssertTrue(presented.isEmpty)
    }

    func testLightningSyncDoesNotEndTheRestoreHold() throws {
        let app = try makeApp()
        sync(app, .onchainWallet, height: 100)
        sync(app, .additionalOnchainWallets, height: 98)

        SettingsViewModel.shared.pendingRestoreActivitySeenSince = 1
        XCTAssertTrue(app.holdReceiveDuringRestore(txid: "tx", amountSats: 1000))
        sync(app, .lightningWallet, height: 100)
        XCTAssertEqual(app.restoreHeldReceives.count, 1)
    }

    /// An app with its own migration state, so the host's never runs a post-migration sync here.
    private func makeApp() throws -> AppViewModel {
        let suite = "RestoreSyncGate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppViewModel(
            sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel(),
            migrations: Bitkit.MigrationsService(userDefaults: defaults),
            postMigrationSyncOperations: PostMigrationSyncOperations(syncPayments: {}, markActivitiesSeen: {}, reapplyMetadata: { _ in })
        )
    }

    private func sync(_ app: AppViewModel, _ syncType: SyncType, height: UInt32) {
        if OnchainSyncTracker.isOnchain(syncType) {
            Bitkit.LightningService.shared.recordOnchainSync(syncType, height: height, hasAdditionalWallets: true)
        }
        app.handleNodeEvent(.ldk(.syncCompleted(syncType: syncType, syncedBlockHeight: height)))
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
