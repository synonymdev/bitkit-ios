@testable import Bitkit
import LDKNode
import XCTest

private struct NodeFailure: Error {}

private final class FakeNodeLifecycle: Bitkit.NodeLifecycleService {
    private let lock = NSLock()
    private var _events: [String] = []
    var hasNode = false
    var hasPendingRestart = false
    var isRunning = false
    var isStoppedByApp = false
    var startError: Error?
    var stopError: Error?
    var stopReleasesNode = true
    /// Runs inside `setup`, to hold a start in flight.
    var duringSetup: (() async -> Void)?

    var events: [String] {
        lock.withLock { _events }
    }

    private func record(_ event: String) {
        lock.withLock { _events.append(event) }
    }

    func setup(walletIndex _: Int, electrumServerUrl _: String?, rgsServerUrl _: String?, channelMigration _: ChannelDataMigration?) async throws {
        record("setup")
        await duringSetup?()
        hasNode = true
    }

    func start(onEvent _: (@MainActor (Event) -> Void)?) async throws {
        record("start")
        if let startError {
            throw startError
        }
        isRunning = true
    }

    func stop(clearEventCallback _: Bool) async throws {
        record("stop")
        if let stopError {
            throw stopError
        }
        isRunning = false
        if stopReleasesNode {
            hasNode = false
        }
    }

    func isNodeRunning() async -> Bool {
        isRunning
    }

    func hasStoppedNode() async -> Bool {
        hasNode && !isRunning && !isStoppedByApp
    }

    func discardStoppedNode() async {
        guard hasNode, !isRunning, !isStoppedByApp else { return }
        record("discard")
        hasNode = false
    }

    func wipeStorage(walletIndex _: Int) async throws {
        guard !hasNode else { throw Bitkit.AppError(serviceError: .nodeStillRunning) }
        record("wipeStorage")
    }
}

@MainActor
final class WalletViewModelWipeTests: XCTestCase {
    private func serviceError(_ error: Error) -> Bitkit.CustomServiceError? {
        (error as? Bitkit.AppError)?.underlyingError as? Bitkit.CustomServiceError
    }

    private func makeWallet(
        _ node: FakeNodeLifecycle,
        nodeLifecycleWipeTimeout: Duration = WalletViewModel.nodeLifecycleWipeTimeout
    ) -> WalletViewModel {
        // A start would otherwise run the one-time network graph cleanup against VSS.
        snapshotAppDefaults("legacyNetworkGraphCleanupDone")
        UserDefaults.standard.set(true, forKey: "legacyNetworkGraphCleanupDone")
        return WalletViewModel(
            nodeLifecycle: node,
            transferService: Bitkit.TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            nodeLifecycleWipeTimeout: nodeLifecycleWipeTimeout
        )
    }

    func testWipeStopsANodeLeftBuiltByAFailedStartThenWipesItsStorage() async throws {
        // `wipe()` resets the cached balances and invoices, which live in the host app's preferences.
        snapshotAppDefaultsDomain()
        let node = FakeNodeLifecycle()
        node.hasNode = true
        let wallet = makeWallet(node)
        wallet.nodeLifecycleState = .errorStarting(cause: NodeFailure())

        try await wallet.stopForWipe()
        try await wallet.wipe()

        XCTAssertEqual(node.events, ["stop", "wipeStorage"])
        XCTAssertFalse(node.hasNode)
        XCTAssertEqual(wallet.nodeLifecycleState, .stopped)
    }

    func testWipeGivesUpOnAStartThatHangsAndTouchesNothing() async throws {
        let node = FakeNodeLifecycle()
        let (setupReleased, releaseSetup) = AsyncStream<Void>.makeStream()
        let (setupEntered, enterSetup) = AsyncStream<Void>.makeStream()
        node.duringSetup = {
            enterSetup.yield()
            for await _ in setupReleased {
                break
            }
        }
        node.startError = NodeFailure()
        let wallet = makeWallet(node, nodeLifecycleWipeTimeout: .milliseconds(100))
        wallet.nodeLifecycleState = .initializing
        let start = Task { try await wallet.start() }
        for await _ in setupEntered {
            break
        }

        do {
            try await wallet.stopForWipe()
            XCTFail("Expected the wipe to give up waiting for the start")
        } catch is WipeWaitTimeoutError {}
        XCTAssertEqual(node.events, ["setup"], "A wipe that gave up must not stop or wipe the node")

        releaseSetup.yield()
        await assertThrowsAsync { try await start.value }
        try await wallet.stopForWipe()
        try await wallet.wipe()
        XCTAssertEqual(node.events, ["setup", "start", "stop", "wipeStorage"])
    }

    func testWipeWaitsForAFailingStartInFlightBeforeStopping() async throws {
        let node = FakeNodeLifecycle()
        node.startError = NodeFailure()
        let wallet = makeWallet(node)

        let start = try await startThenWipeWhileStartIsInFlight(wallet, node)

        await assertThrowsAsync { try await start.value }
        XCTAssertEqual(node.events, ["setup", "start", "stop"])
        XCTAssertFalse(node.hasNode)
    }

    func testWipeWaitsForASucceedingStartInFlightBeforeStopping() async throws {
        // A started wallet goes on to refresh its cached state in the host app's preferences.
        snapshotAppDefaultsDomain()
        let node = FakeNodeLifecycle()
        let wallet = makeWallet(node)

        let start = try await startThenWipeWhileStartIsInFlight(wallet, node)

        try await start.value
        XCTAssertEqual(node.events, ["setup", "start", "stop"])
        XCTAssertFalse(node.hasNode)
        XCTAssertFalse(node.isRunning)
    }

    private func startThenWipeWhileStartIsInFlight(
        _ wallet: WalletViewModel,
        _ node: FakeNodeLifecycle
    ) async throws -> Task<Void, Error> {
        let (setupEntered, enterSetup) = AsyncStream<Void>.makeStream()
        let (setupReleased, releaseSetup) = AsyncStream<Void>.makeStream()
        node.duringSetup = {
            enterSetup.yield()
            for await _ in setupReleased {
                break
            }
        }
        wallet.nodeLifecycleState = .initializing

        let start = Task { try await wallet.start() }
        for await _ in setupEntered {
            break
        }
        let wipe = Task { try await wallet.stopForWipe() }
        await Task.yield()
        releaseSetup.yield()

        try await wipe.value
        return start
    }

    func testStartIsRefusedOnceAWipeHasBegun() async {
        let node = FakeNodeLifecycle()
        let wallet = makeWallet(node)

        wallet.closeStartAdmissionForWipe()

        await assertThrowsAsync { try await wallet.start() } _: { error in
            XCTAssertEqual(self.serviceError(error), .wipeInProgress)
        }
        XCTAssertTrue(node.events.isEmpty, "A refused start must not build a node")
        XCTAssertEqual(wallet.nodeLifecycleState, .stopped)
    }

    func testNodeStillHeldAfterTheStopFailsTheWipeAndLeavesStorage() async {
        let node = FakeNodeLifecycle()
        node.hasNode = true
        node.stopReleasesNode = false
        let wallet = makeWallet(node)

        await assertThrowsAsync { try await wallet.stopForWipe() } _: { error in
            XCTAssertEqual(self.serviceError(error), .nodeStillRunning)
        }
        await assertThrowsAsync { try await wallet.wipe() } _: { error in
            XCTAssertEqual(self.serviceError(error), .nodeStillRunning)
        }

        XCTAssertFalse(node.events.contains("wipeStorage"))
    }

    func testFailedStopOfANodeThatIsNotRunningDoesNotReportRunning() async {
        let node = FakeNodeLifecycle()
        node.hasNode = true
        node.stopError = NodeFailure()
        let wallet = makeWallet(node)
        wallet.nodeLifecycleState = .errorStarting(cause: NodeFailure())

        await assertThrowsAsync { try await wallet.stopLightningNode() }

        XCTAssertEqual(wallet.nodeLifecycleState, .stopped)
    }

    func testAStartReplacesANodeThatStoppedItself() async throws {
        // A started wallet goes on to refresh its cached state in the host app's preferences.
        snapshotAppDefaultsDomain()
        let node = FakeNodeLifecycle()
        node.hasNode = true
        let wallet = makeWallet(node)
        wallet.nodeLifecycleState = .running

        try await wallet.start()

        XCTAssertEqual(node.events, ["discard", "setup", "start"])
        XCTAssertEqual(wallet.nodeLifecycleState, .running)
    }

    // MARK: Scorer reset

    /// Counts the scorer deletes a wallet runs in place of the VSS ones.
    private func countScorerDeletes(_ wallet: WalletViewModel) -> () -> Int {
        var deletes = 0
        wallet.scorerCacheDeleteForTesting = { deletes += 1 }
        return { deletes }
    }

    func testScorerIsDeletedOnceTheNodeIsStoppedAndReleased() async throws {
        let node = FakeNodeLifecycle()
        node.hasNode = true
        node.isRunning = true
        let wallet = makeWallet(node)
        wallet.nodeLifecycleState = .running
        let deletes = countScorerDeletes(wallet)

        try await wallet.stopLightningNode()
        try await wallet.deleteScorerCacheWhileNodeIsReleased()

        XCTAssertEqual(deletes(), 1)
        XCTAssertEqual(node.events, ["stop"])
    }

    func testScorerIsDeletedAfterAStopWhoseCachedStatusWasRunning() async throws {
        // Releasing the node leaves its last status in the cache of the service the wallet reads.
        let service = Bitkit.LightningService.shared
        let cachedStatus = service.status
        addTeardownBlock { @MainActor in service.setCachedStatusForTesting(cachedStatus) }
        service.setCachedStatusForTesting(NodeStatus(
            isRunning: true,
            currentBestBlock: BestBlock(blockHash: String(repeating: "0", count: 64), height: 0),
            latestLightningWalletSyncTimestamp: nil,
            latestOnchainWalletSyncTimestamp: nil,
            latestFeeRateCacheUpdateTimestamp: nil,
            latestRgsSnapshotTimestamp: nil,
            latestPathfindingScoresSyncTimestamp: nil,
            latestNodeAnnouncementBroadcastTimestamp: nil,
            latestChannelMonitorArchivalHeight: nil
        ))
        let node = FakeNodeLifecycle()
        node.hasNode = true
        node.isRunning = true
        let wallet = makeWallet(node)
        wallet.nodeLifecycleState = .running
        let deletes = countScorerDeletes(wallet)

        try await wallet.stopLightningNode()
        XCTAssertEqual(wallet.nodeLifecycleState, .stopped)
        try await wallet.deleteScorerCacheWhileNodeIsReleased()

        XCTAssertEqual(deletes(), 1)
        XCTAssertEqual(node.events, ["stop"])
    }

    func testScorerIsDeletedAfterAFailedStartThatLeftNoNode() async throws {
        let wallet = makeWallet(FakeNodeLifecycle())
        wallet.nodeLifecycleState = .errorStarting(cause: NodeFailure())
        let deletes = countScorerDeletes(wallet)

        try await wallet.deleteScorerCacheWhileNodeIsReleased()

        XCTAssertEqual(deletes(), 1)
    }

    func testScorerIsKeptWhileANodeIsBuilt() async {
        for state in [NodeLifecycleState.running, .stopped, .stopping, .errorStarting(cause: NodeFailure())] {
            let node = FakeNodeLifecycle()
            node.hasNode = true
            let wallet = makeWallet(node)
            wallet.nodeLifecycleState = state
            let deletes = countScorerDeletes(wallet)

            await assertThrowsAsync { try await wallet.deleteScorerCacheWhileNodeIsReleased() }

            XCTAssertEqual(deletes(), 0, "\(state)")
        }
    }

    func testScorerIsKeptWhileAStartIsBuildingANode() async {
        for state in [NodeLifecycleState.starting, .initializing, .running, .stopping] {
            let wallet = makeWallet(FakeNodeLifecycle())
            wallet.nodeLifecycleState = state
            let deletes = countScorerDeletes(wallet)

            await assertThrowsAsync { try await wallet.deleteScorerCacheWhileNodeIsReleased() }

            XCTAssertEqual(deletes(), 0, "\(state)")
        }
    }

    func testRoutingCacheResetKeepsTheScorerWhenTheNodeCouldNotBeStopped() async {
        let node = FakeNodeLifecycle()
        node.hasNode = true
        node.isRunning = true
        node.stopError = NodeFailure()
        let wallet = makeWallet(node)
        wallet.nodeLifecycleState = .running
        let deletes = countScorerDeletes(wallet)

        await assertThrowsAsync { try await wallet.resetPaymentRoutingCaches() } _: { error in
            XCTAssertTrue(error is NodeFailure, "The stop's own failure is the one reported")
        }

        XCTAssertEqual(deletes(), 0)
        XCTAssertEqual(node.events, ["stop"])
        XCTAssertEqual(wallet.nodeLifecycleState, .running)
    }

    func testAStartWaitsForTheScorerDeleteToFinish() async throws {
        // A started wallet goes on to refresh its cached state in the host app's preferences.
        snapshotAppDefaultsDomain()
        let node = FakeNodeLifecycle()
        let wallet = makeWallet(node)
        let (deleteEntered, enterDelete) = AsyncStream<Void>.makeStream()
        let (deleteReleased, releaseDelete) = AsyncStream<Void>.makeStream()
        wallet.scorerCacheDeleteForTesting = {
            enterDelete.yield()
            for await _ in deleteReleased {
                break
            }
        }

        let reset = Task { try await wallet.deleteScorerCacheWhileNodeIsReleased() }
        for await _ in deleteEntered {
            break
        }
        var didStartSettle = false
        let start = Task {
            defer { didStartSettle = true }
            try await wallet.start()
        }
        while !wallet.isNodeLifecycleOperationWaiting {
            await Task.yield()
        }
        // Past the point where a start that did not wait would have built its node.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(wallet.isNodeLifecycleOperationWaiting, "The start waits for the lock the delete holds")
        XCTAssertFalse(didStartSettle)
        XCTAssertEqual(node.events, [], "No node is built while the scorer is being deleted")

        releaseDelete.yield()
        try await reset.value
        try await start.value
        XCTAssertTrue(didStartSettle)
        XCTAssertEqual(node.events, ["setup", "start"])
    }

    func testScorerIsKeptOnceAWipeHasBegun() async {
        let wallet = makeWallet(FakeNodeLifecycle())
        let deletes = countScorerDeletes(wallet)
        wallet.closeStartAdmissionForWipe()

        await assertThrowsAsync { try await wallet.deleteScorerCacheWhileNodeIsReleased() } _: { error in
            XCTAssertEqual(self.serviceError(error), .wipeInProgress)
        }

        XCTAssertEqual(deletes(), 0)
    }

    func testScorerIsKeptWhenAWipeBeginsWhileTheResetWaitsForTheLock() async throws {
        let wallet = makeWallet(FakeNodeLifecycle())
        var deletes = 0
        let (deleteEntered, enterDelete) = AsyncStream<Void>.makeStream()
        let (deleteReleased, releaseDelete) = AsyncStream<Void>.makeStream()
        wallet.scorerCacheDeleteForTesting = {
            deletes += 1
            enterDelete.yield()
            for await _ in deleteReleased {
                break
            }
        }
        // A first reset holds the lock, so the second passes its early check and waits.
        let first = Task { try await wallet.deleteScorerCacheWhileNodeIsReleased() }
        for await _ in deleteEntered {
            break
        }
        let second = Task { try await wallet.deleteScorerCacheWhileNodeIsReleased() }
        while !wallet.isNodeLifecycleOperationWaiting {
            await Task.yield()
        }

        wallet.closeStartAdmissionForWipe()
        releaseDelete.yield()

        try await first.value
        await assertThrowsAsync { try await second.value } _: { error in
            XCTAssertEqual(self.serviceError(error), .wipeInProgress)
        }
        XCTAssertEqual(deletes, 1)
    }

    func testScorerIsKeptWhileAServiceRestartIsPending() async {
        let node = FakeNodeLifecycle()
        node.hasPendingRestart = true
        let wallet = makeWallet(node)
        let deletes = countScorerDeletes(wallet)

        await assertThrowsAsync { try await wallet.deleteScorerCacheWhileNodeIsReleased() }

        XCTAssertEqual(deletes(), 0)
    }

    func testScorerIsKeptWhenAServiceRestartBeginsWhileTheResetWaitsForTheLock() async throws {
        let node = FakeNodeLifecycle()
        let wallet = makeWallet(node)
        var deletes = 0
        let (deleteEntered, enterDelete) = AsyncStream<Void>.makeStream()
        let (deleteReleased, releaseDelete) = AsyncStream<Void>.makeStream()
        wallet.scorerCacheDeleteForTesting = {
            deletes += 1
            enterDelete.yield()
            for await _ in deleteReleased {
                break
            }
        }
        // A first reset holds the lock, so the second passes its early check and waits.
        let first = Task { try await wallet.deleteScorerCacheWhileNodeIsReleased() }
        for await _ in deleteEntered {
            break
        }
        let second = Task { try await wallet.deleteScorerCacheWhileNodeIsReleased() }
        while !wallet.isNodeLifecycleOperationWaiting {
            await Task.yield()
        }

        node.hasPendingRestart = true
        releaseDelete.yield()

        try await first.value
        await assertThrowsAsync { try await second.value }
        XCTAssertEqual(deletes, 1)
    }

    func testAScorerDeleteThatHangsReleasesTheLockAndFailsTheReset() async throws {
        // A started wallet goes on to refresh its cached state in the host app's preferences.
        snapshotAppDefaultsDomain()
        let node = FakeNodeLifecycle()
        let wallet = makeWallet(node)
        wallet.scorerCacheDeleteTimeout = .milliseconds(50)
        let (deleteReleased, releaseDelete) = AsyncStream<Void>.makeStream()
        var didDeleteEnd = false
        wallet.scorerCacheDeleteForTesting = {
            // Ignores its cancellation, as a VSS call may.
            await Task.detached {
                for await _ in deleteReleased {
                    break
                }
            }.value
            didDeleteEnd = true
        }

        await assertThrowsAsync { try await wallet.deleteScorerCacheWhileNodeIsReleased() }
        XCTAssertFalse(didDeleteEnd, "The reset does not wait for the delete")

        try await wallet.start()
        XCTAssertEqual(node.events, ["setup", "start"], "A start runs once the lock is released")
        releaseDelete.yield()
    }

    func testOnlyANodeThatStoppedItselfIsMarkedStopped() async {
        let node = FakeNodeLifecycle()
        node.hasNode = true
        node.isRunning = true
        let wallet = makeWallet(node)
        wallet.nodeLifecycleState = .running

        let markedWhileRunning = await wallet.markNodeStoppedIfItStoppedItself()
        node.isRunning = false
        node.isStoppedByApp = true
        let markedWhileTheAppStopsIt = await wallet.markNodeStoppedIfItStoppedItself()
        node.isStoppedByApp = false
        let markedAfterStopping = await wallet.markNodeStoppedIfItStoppedItself()

        XCTAssertFalse(markedWhileRunning)
        XCTAssertFalse(markedWhileTheAppStopsIt)
        XCTAssertTrue(markedAfterStopping)
        XCTAssertEqual(wallet.nodeLifecycleState, .stopped)

        node.hasNode = false
        let markedWithoutANode = await wallet.markNodeStoppedIfItStoppedItself()
        node.hasNode = true
        wallet.nodeLifecycleState = .starting
        let markedWhileStarting = await wallet.markNodeStoppedIfItStoppedItself()

        wallet.nodeLifecycleState = .errorStarting(cause: NodeFailure())
        let markedAfterFailedStart = await wallet.markNodeStoppedIfItStoppedItself()
        wallet.nodeLifecycleState = .stopped
        let markedWhenAlreadyStopped = await wallet.markNodeStoppedIfItStoppedItself()

        XCTAssertFalse(markedWithoutANode)
        XCTAssertFalse(markedWhileStarting)
        XCTAssertFalse(markedAfterFailedStart)
        XCTAssertTrue(markedWhenAlreadyStopped)
    }
}
