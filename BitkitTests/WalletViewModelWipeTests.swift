@testable import Bitkit
import LDKNode
import UIKit
import XCTest

private struct NodeFailure: Error {}

/// Blocks the calling thread the way a VSS library call does: no suspension point, no cancellation.
private func blockCurrentThread(seconds: TimeInterval) {
    Thread.sleep(forTimeInterval: seconds)
}

/// Blocks the calling thread the same way until the test releases it, for at most ten seconds.
private func blockCurrentThread(until released: DispatchSemaphore) {
    _ = released.wait(timeout: .now() + 10)
}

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
    /// What the last start gave to be called with the node's events.
    var onEvent: (@MainActor (Bitkit.NodeEvent) -> Void)?

    var events: [String] {
        lock.withLock { _events }
    }

    /// Thrown by the wipe of the on-chain wallet, which the tests run in the same order as the node's steps.
    var onchainWipeError: Error?

    func wipeOnchainWallet() throws {
        record("wipeOnchain")
        if let onchainWipeError {
            throw onchainWipeError
        }
    }

    private func record(_ event: String) {
        lock.withLock { _events.append(event) }
    }

    func setup(walletIndex _: Int, electrumServerUrl _: String?, rgsServerUrl _: String?, channelMigration _: ChannelDataMigration?) async throws {
        record("setup")
        await duringSetup?()
        hasNode = true
    }

    func start(onEvent: (@MainActor (Bitkit.NodeEvent) -> Void)?) async throws {
        record("start")
        self.onEvent = onEvent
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
        onchainReader: (any OnchainReader)? = nil,
        nodeLifecycleWipeTimeout: Duration = WalletViewModel.nodeLifecycleWipeTimeout,
        onchainWallet: OnchainWalletService? = nil
    ) -> WalletViewModel {
        // A start would otherwise run the one-time routing data cleanup against VSS, and one that fails forgets the
        // Electrum server the app last reached.
        let cleanupDoneKey = WalletViewModel.routingDataCleanupDoneKey(walletIndex: 0)
        snapshotAppDefaults(cleanupDoneKey, ElectrumConfigService.reachedServerKey)
        UserDefaults.standard.set(true, forKey: cleanupDoneKey)
        return WalletViewModel(
            onchainReader: onchainReader,
            nodeLifecycle: node,
            transferService: Bitkit.TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(),
            nodeLifecycleWipeTimeout: nodeLifecycleWipeTimeout,
            wipeOnchainWallet: {
                try node.wipeOnchainWallet()
                try await onchainWallet?.wipe(walletIndex: $0)
            }
        )
    }

    /// Through the events a start listens to: each of the five refreshes the wallet, and private Paykit follows with the
    /// new balance already published.
    func testEachOnchainEventOfTheNodeRefreshesTheWalletThenPrivatePaykit() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(true, forKey: PaykitFeatureFlags.uiEnabledKey)
        let node = FakeNodeLifecycle()
        let reader = FakeOnchainReader()
        let wallet = makeWallet(node, onchainReader: reader)
        var calls: [(addresses: [String]?, spendable: Int)] = []
        wallet.privatePaykitOnchainActivity.received = { calls.append(($0, $1.spendableOnchainBalanceSats)) }
        wallet.privatePaykitOnchainActivity.changed = { calls.append((nil, $0.spendableOnchainBalanceSats)) }
        try await wallet.start()
        let send = try XCTUnwrap(node.onEvent)
        defer { node.onEvent = nil }

        let txid = String(repeating: "ab", count: 32)
        let outputs = ["first", nil, "second"].enumerated().map { index, address in
            LDKNode.TxOutput(scriptpubkey: "0014", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: address, value: 1, n: UInt32(index))
        }
        let details = LDKNode.TransactionDetails(amountSats: 1000, inputs: [], outputs: outputs)
        let cases: [(LDKNode.Event, [String]?)] = [
            (.onchainTransactionReceived(txid: txid, details: details), ["first", "second"]),
            (
                .onchainTransactionConfirmed(txid: txid, blockHash: "hash", blockHeight: 900, confirmationTime: 1, details: details),
                ["first", "second"]
            ),
            (.onchainTransactionReplaced(txid: txid, conflicts: ["cd"]), nil),
            (.onchainTransactionReorged(txid: txid), nil),
            (.onchainTransactionEvicted(txid: txid), nil),
        ]
        for (index, (event, addresses)) in cases.enumerated() {
            let spendable = (index + 1) * 1000
            reader.set(total: UInt64(spendable), spendable: UInt64(spendable))
            send(Bitkit.NodeEvent(ldk: event))
            XCTAssertEqual(calls.count, index, "Private Paykit waits for the refresh")
            for _ in 0 ..< 500 where calls.count == index {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard calls.count == index + 1 else { return XCTFail("Nothing followed event \(index)") }
            XCTAssertEqual(calls[index].addresses, addresses)
            XCTAssertEqual(calls[index].spendable, spendable)
        }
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

        XCTAssertEqual(node.events, ["stop", "wipeOnchain", "wipeStorage"])
        XCTAssertFalse(node.hasNode)
        XCTAssertEqual(wallet.nodeLifecycleState, .stopped)
    }

    /// Until the app uses the bitkit-core wallet ldk-node uses the seed, so a mark would say that nothing is owed when the
    /// scan and the import are, and nothing opens the store.
    func testNoFlowMarksAWalletAsCreatedOrOpensTheOnchainWallet() async throws {
        snapshotAppDefaultsDomain()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-flows-\(UUID().uuidString)")
        let seed = KeychainEntryType.bip39Mnemonic(index: 0)
        let passphrase = KeychainEntryType.bip39Passphrase(index: 0)
        let earlier = try (Keychain.loadString(key: seed), Keychain.loadString(key: passphrase))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            for (key, value) in [(seed, earlier.0), (passphrase, earlier.1)] {
                try? Keychain.delete(key: key)
                if let value {
                    try? Keychain.saveString(key: key, str: value)
                }
            }
        }
        try? Keychain.delete(key: seed)

        let log = CallLog()
        let core = FakeOnchainCore(log: log)
        let settings = FakeSettings(directory: directory, log: log)
        let service = OnchainWalletService(
            core: core.seam, environment: settings.seam,
            floorStore: OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") }),
            createdMark: settings.createdMark
        )
        let writer = WalletSeedWriter(
            stopOnchainWallet: { try await service.stop() }, replaceOnchainWallet: { try await service.wipeForUsedSeed(walletIndex: $0) }
        )
        let wallet = makeWallet(FakeNodeLifecycle(), onchainWallet: service)
        func expectUntouched(_ flow: String) async {
            XCTAssertFalse(FileManager.default.fileExists(atPath: FakeSettings.markUrl(directory).path), flow)
            XCTAssertFalse(FileManager.default.fileExists(atPath: OnchainWalletStorage.createdMarkUrl(walletIndex: 0).path), flow)
            XCTAssertEqual(core.opens.count, 0, flow)
            let index = await service.openWalletIndex
            XCTAssertNil(index, flow)
            XCTAssertFalse(OnchainWalletStarter.shared.readiness.isOpen, flow)
        }

        _ = try await StartupHandler.createNewWallet(bip39Passphrase: nil, writer: writer)
        await expectUntouched("create")
        try await wallet.wipe()
        try Keychain.delete(key: seed)
        await expectUntouched("wipe")
        try await StartupHandler.restoreWallet(
            mnemonic: FakeSettings.mnemonic, bip39Passphrase: nil, monitorsAllAddressTypes: true, writer: writer
        )
        await expectUntouched("restore")
        try Keychain.delete(key: seed)
        // What the import from React Native runs
        try await StartupHandler.restoreWallet(mnemonic: FakeSettings.mnemonic, bip39Passphrase: nil, writer: writer)
        await expectUntouched("import")
    }

    /// Without its record, the next wallet would pass for one updated in place as long as ldk-node's files are there.
    func testAWipeWhoseOnchainStoreCannotBeDeletedKeepsTheNodesFilesAndCanRunAgain() async throws {
        snapshotAppDefaultsDomain()
        let node = FakeNodeLifecycle()
        let wallet = makeWallet(node)
        node.onchainWipeError = NodeFailure()
        await assertThrowsAsync { try await wallet.wipe() } _: { XCTAssertTrue($0 is NodeFailure) }
        XCTAssertEqual(node.events, ["wipeOnchain"])

        node.onchainWipeError = nil
        try await wallet.wipe()
        XCTAssertEqual(node.events, ["wipeOnchain", "wipeOnchain", "wipeStorage"])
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
        XCTAssertEqual(node.events, ["setup", "start", "stop", "wipeOnchain", "wipeStorage"])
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

    // MARK: Start

    /// Stands in for the system's background tasks, which the app sets on `BackgroundTime` at launch.
    private final class FakeBackgroundTasks: @unchecked Sendable {
        private let lock = NSLock()
        private var nextIdentifier = 1
        private var identifiers: [String: UIBackgroundTaskIdentifier] = [:]
        private var beginCounts: [String: Int] = [:]
        private var endedIdentifiers: Set<UIBackgroundTaskIdentifier> = []

        func begin(name: String) -> UIBackgroundTaskIdentifier {
            lock.withLock {
                let identifier = UIBackgroundTaskIdentifier(rawValue: nextIdentifier)
                nextIdentifier += 1
                identifiers[name] = identifier
                beginCounts[name, default: 0] += 1
                return identifier
            }
        }

        func end(_ identifier: UIBackgroundTaskIdentifier) {
            lock.withLock { _ = endedIdentifiers.insert(identifier) }
        }

        func beginCount(_ name: String) -> Int {
            lock.withLock { beginCounts[name, default: 0] }
        }

        /// Nil before a task with this name began.
        func isRunning(_ name: String) -> Bool? {
            lock.withLock { identifiers[name].map { !endedIdentifiers.contains($0) } }
        }
    }

    private func installFakeBackgroundTasks() -> FakeBackgroundTasks {
        let tasks = FakeBackgroundTasks()
        let (begin, end) = (Bitkit.BackgroundTime.beginTask, Bitkit.BackgroundTime.endTask)
        addTeardownBlock {
            Bitkit.BackgroundTime.beginTask = begin
            Bitkit.BackgroundTime.endTask = end
        }
        Bitkit.BackgroundTime.beginTask = { name, _ in tasks.begin(name: name) }
        Bitkit.BackgroundTime.endTask = { tasks.end($0) }
        return tasks
    }

    func testAStartInFlightHoldsBackgroundTimeUntilItSettles() async throws {
        // A started wallet goes on to refresh its cached state in the host app's preferences.
        snapshotAppDefaultsDomain()
        let tasks = installFakeBackgroundTasks()
        let node = FakeNodeLifecycle()
        let (setupEntered, enterSetup) = AsyncStream<Void>.makeStream()
        let (setupReleased, releaseSetup) = AsyncStream<Void>.makeStream()
        node.duringSetup = {
            enterSetup.yield()
            for await _ in setupReleased {
                break
            }
        }
        let wallet = makeWallet(node)
        XCTAssertNil(tasks.isRunning(WalletViewModel.nodeStartBackgroundTaskName))

        let start = Task { try await wallet.start() }
        for await _ in setupEntered {
            break
        }
        XCTAssertEqual(tasks.isRunning(WalletViewModel.nodeStartBackgroundTaskName), true)

        releaseSetup.yield()
        try await start.value
        XCTAssertEqual(tasks.isRunning(WalletViewModel.nodeStartBackgroundTaskName), false)
        XCTAssertEqual(wallet.nodeLifecycleState, .running)
    }

    func testBackgroundTimeBeginsOnlyOnceAStartHoldsTheLifecycleLock() async throws {
        // A started wallet goes on to refresh its cached state in the host app's preferences.
        snapshotAppDefaultsDomain()
        let tasks = installFakeBackgroundTasks()
        let node = FakeNodeLifecycle()
        let (setupEntered, enterSetup) = AsyncStream<Void>.makeStream()
        let (setupReleased, releaseSetup) = AsyncStream<Void>.makeStream()
        node.duringSetup = {
            enterSetup.yield()
            for await _ in setupReleased {
                break
            }
        }
        let wallet = makeWallet(node)
        let first = Task { try await wallet.start() }
        for await _ in setupEntered {
            break
        }

        // Waits for the lock the first start holds.
        let second = Task { try await wallet.start() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(tasks.beginCount(WalletViewModel.nodeStartBackgroundTaskName), 1)

        releaseSetup.yield()
        try await first.value
        try await second.value
        XCTAssertEqual(tasks.beginCount(WalletViewModel.nodeStartBackgroundTaskName), 2)
        XCTAssertEqual(tasks.isRunning(WalletViewModel.nodeStartBackgroundTaskName), false)
        XCTAssertEqual(node.events, ["setup", "start"])
    }

    func testAFailedStartEndsItsBackgroundTime() async {
        let tasks = installFakeBackgroundTasks()
        let node = FakeNodeLifecycle()
        node.startError = NodeFailure()
        let wallet = makeWallet(node)

        await assertThrowsAsync { try await wallet.start() }

        XCTAssertEqual(tasks.isRunning(WalletViewModel.nodeStartBackgroundTaskName), false)
        XCTAssertEqual(wallet.nodeLifecycleState, .errorStarting(cause: NodeFailure()))
    }

    func testAStartRemembersTheElectrumServerItReached() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: ElectrumConfigService.reachedServerKey)
        let wallet = makeWallet(FakeNodeLifecycle())
        XCTAssertFalse(wallet.hasReachedCurrentElectrumServer)

        try await wallet.start()

        XCTAssertTrue(wallet.hasReachedCurrentElectrumServer)
    }

    func testAStartThatFailedOnceTheNodeWasBuiltForgetsTheElectrumServer() async throws {
        let failures: [Error] = [NodeError.ConnectionFailed(message: "Failed to connect to Electrum server"), NodeFailure()]
        for failure in failures {
            snapshotAppDefaultsDomain()
            let node = FakeNodeLifecycle()
            let wallet = makeWallet(node)
            try await wallet.start()
            try await wallet.stopLightningNode()
            XCTAssertTrue(wallet.hasReachedCurrentElectrumServer)

            node.startError = failure
            await assertThrowsAsync { try await wallet.start() }

            XCTAssertFalse(wallet.hasReachedCurrentElectrumServer, "\(failure)")
        }
    }

    func testABuildThatFailedBeforeConnectingKeepsTheElectrumServer() async throws {
        snapshotAppDefaultsDomain()
        let node = FakeNodeLifecycle()
        let wallet = makeWallet(node)
        try await wallet.start()
        try await wallet.stopLightningNode()

        node.startError = BuildError.ReadFailed(message: "")
        await assertThrowsAsync { try await wallet.start() }

        XCTAssertTrue(wallet.hasReachedCurrentElectrumServer)
    }

    /// Stands in for the slow-start timer's wait, which lasts until the test ends it and ignores cancellation.
    @MainActor
    private final class HeldSleep {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        var isWaiting: Bool {
            !waiters.isEmpty
        }

        func sleep(_: Duration) async throws {
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    /// Fails instead of hanging when `condition` never holds.
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0 ..< 10000 where !condition() {
            await Task.yield()
        }
        XCTAssertTrue(condition(), "Timed out waiting", file: file, line: line)
    }

    /// A wallet that reached its Electrum server, with a start held in setup and the slow-start timer in its wait.
    private func startHeldInSetup(_ node: FakeNodeLifecycle, _ sleep: HeldSleep) async throws
        -> (wallet: WalletViewModel, start: Task<Void, Error>, releaseSetup: () -> Void)
    {
        let wallet = makeWallet(node)
        try await wallet.start()
        try await wallet.stopLightningNode()
        let (setupEntered, enterSetup) = AsyncStream<Void>.makeStream()
        let (setupReleased, releaseSetup) = AsyncStream<Void>.makeStream()
        node.duringSetup = {
            enterSetup.yield()
            for await _ in setupReleased {
                break
            }
        }
        wallet.nodeStartSlowSleep = sleep.sleep

        let start = Task { try await wallet.start() }
        for await _ in setupEntered {
            break
        }
        await waitUntil { sleep.isWaiting }
        return (wallet, start, { releaseSetup.yield() })
    }

    func testAStartThatTakesLongStopsCountingOnTheLastStartsElectrumResult() async throws {
        snapshotAppDefaultsDomain()
        let sleep = HeldSleep()
        let (wallet, start, releaseSetup) = try await startHeldInSetup(FakeNodeLifecycle(), sleep)
        XCTAssertTrue(wallet.hasReachedCurrentElectrumServer, "A start that just began shows the last result")

        sleep.release()
        await waitUntil { wallet.isNodeStartSlow }
        XCTAssertFalse(wallet.hasReachedCurrentElectrumServer)

        releaseSetup()
        try await start.value
        XCTAssertFalse(wallet.isNodeStartSlow)
        XCTAssertTrue(wallet.hasReachedCurrentElectrumServer)
    }

    func testAFailedStartClearsTheSlowStartFlag() async throws {
        snapshotAppDefaultsDomain()
        let node = FakeNodeLifecycle()
        let sleep = HeldSleep()
        let (wallet, start, releaseSetup) = try await startHeldInSetup(node, sleep)
        sleep.release()
        await waitUntil { wallet.isNodeStartSlow }

        node.startError = NodeFailure()
        releaseSetup()
        await assertThrowsAsync { try await start.value }

        XCTAssertFalse(wallet.isNodeStartSlow)
    }

    func testASlowStartTimerThatOutlivesItsStartDoesNotSetTheFlag() async throws {
        snapshotAppDefaultsDomain()
        let sleep = HeldSleep()
        let (wallet, start, releaseSetup) = try await startHeldInSetup(FakeNodeLifecycle(), sleep)

        releaseSetup()
        try await start.value
        // The timer's wait ends only now, after its start did.
        sleep.release()
        for _ in 0 ..< 100 {
            await Task.yield()
        }

        XCTAssertFalse(wallet.isNodeStartSlow)
        XCTAssertTrue(wallet.hasReachedCurrentElectrumServer)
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

    // MARK: Routing data cleanup

    private let routingDataCleanupDoneKey = WalletViewModel.routingDataCleanupDoneKey(walletIndex: 0)
    private let routingDataCleanupAttemptsKey = WalletViewModel.routingDataCleanupAttemptsKey(walletIndex: 0)

    /// A wallet whose one-time cleanup is still due, with `cleanup` in place of the VSS network graph delete and the
    /// other deletes doing nothing.
    private func makeWalletDueForRoutingDataCleanup(
        _ node: FakeNodeLifecycle,
        cleanup: @escaping () async throws -> Void
    ) -> WalletViewModel {
        makeWalletDueForRoutingDataCleanup(
            node,
            deletes: .init(vssNetworkGraph: cleanup, localNetworkGraph: {}, vssScorer: {})
        )
    }

    private func makeWalletDueForRoutingDataCleanup(
        _ node: FakeNodeLifecycle,
        deletes: WalletViewModel.RoutingDataDeletes
    ) -> WalletViewModel {
        // A started wallet goes on to refresh its cached state in the host app's preferences.
        snapshotAppDefaultsDomain()
        WalletViewModel.forgetRoutingDataCleanupFailureOfThisLaunch()
        let wallet = makeWallet(node)
        UserDefaults.standard.removeObject(forKey: routingDataCleanupDoneKey)
        UserDefaults.standard.removeObject(forKey: routingDataCleanupAttemptsKey)
        wallet.routingDataDeletesForTesting = deletes
        addTeardownBlock { @MainActor in WalletViewModel.forgetRoutingDataCleanupFailureOfThisLaunch() }
        return wallet
    }

    /// A failed attempt is retried only by a later launch of the app.
    private func simulateRelaunch() {
        WalletViewModel.forgetRoutingDataCleanupFailureOfThisLaunch()
    }

    func testAStartAfterAFailedAttemptOfTheSameLaunchSkipsTheCleanupWithoutCounting() async throws {
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle()) {
            runs += 1
            throw NodeFailure()
        }

        try await wallet.start()
        try await wallet.stopLightningNode()
        XCTAssertEqual(UserDefaults.standard.integer(forKey: routingDataCleanupAttemptsKey), 1)
        // Retries of the same session: pull to refresh, the Retry buttons.
        for _ in 1 ... 3 {
            try await wallet.start()
            try await wallet.stopLightningNode()
        }

        XCTAssertEqual(runs, 1)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: routingDataCleanupAttemptsKey), 1)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))

        simulateRelaunch()
        try await wallet.start()
        XCTAssertEqual(runs, 2)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: routingDataCleanupAttemptsKey), 2)
    }

    func testTheTwoVssDeletesAreSentTogether() async throws {
        let (graphStarted, graphDidStart) = AsyncStream<Void>.makeStream()
        let (scorerStarted, scorerDidStart) = AsyncStream<Void>.makeStream()
        var graphSawScorerStart = false
        var scorerSawGraphStart = false
        // Each delete waits for the other to start. Run in sequence, in either order, the first one waits until the
        // cleanup times out, which ends its stream without a value.
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle(), deletes: .init(
            vssNetworkGraph: {
                graphDidStart.yield()
                for await _ in scorerStarted {
                    graphSawScorerStart = true
                    break
                }
            },
            localNetworkGraph: {},
            vssScorer: {
                scorerDidStart.yield()
                for await _ in graphStarted {
                    scorerSawGraphStart = true
                    break
                }
            }
        ))
        wallet.routingDataCleanupTimeout = .seconds(10)

        try await wallet.start()

        XCTAssertTrue(graphSawScorerStart, "The graph delete must still be out when the scorer delete starts")
        XCTAssertTrue(scorerSawGraphStart, "The scorer delete must still be out when the graph delete starts")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testAScorerDeleteThatHangsIsGivenUpOnAndItsWorkReturns() async throws {
        let node = FakeNodeLifecycle()
        var localDeletes = 0
        let wallet = makeWalletDueForRoutingDataCleanup(node, deletes: .init(
            vssNetworkGraph: {},
            localNetworkGraph: { localDeletes += 1 },
            vssScorer: { try await Task.sleep(for: .seconds(60)) }
        ))
        wallet.routingDataCleanupTimeout = .milliseconds(50)

        try await wallet.start()

        XCTAssertEqual(node.events, ["setup", "start"])
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
        await waitUntilRoutingDataCleanupWorkReturned()
        XCTAssertEqual(localDeletes, 0)
    }

    func testRoutingDataCleanupRunsOncePerWalletBeforeTheNodeIsBuilt() async throws {
        let node = FakeNodeLifecycle()
        var eventsAtCleanup: [[String]] = []
        let wallet = makeWalletDueForRoutingDataCleanup(node) { eventsAtCleanup.append(node.events) }

        try await wallet.start()
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
        try await wallet.stopLightningNode()
        try await wallet.start()

        XCTAssertEqual(eventsAtCleanup, [[]], "The cleanup runs once, before the first build")
        XCTAssertEqual(node.events, ["setup", "start", "stop", "setup", "start"])
    }

    func testAFailedRoutingDataCleanupDoesNotFailTheStartAndRunsAgainOnTheNext() async throws {
        let node = FakeNodeLifecycle()
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(node) {
            runs += 1
            if runs == 1 {
                throw NodeFailure()
            }
        }

        try await wallet.start()
        XCTAssertEqual(wallet.nodeLifecycleState, .running)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey), "A failed cleanup is not recorded as done")

        try await wallet.stopLightningNode()
        simulateRelaunch()
        try await wallet.start()

        XCTAssertEqual(runs, 2)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testARoutingDataCleanupThatHangsIsGivenUpOnAndTheNodeStarts() async throws {
        let node = FakeNodeLifecycle()
        let wallet = makeWalletDueForRoutingDataCleanup(node) { try await Task.sleep(for: .seconds(60)) }
        wallet.routingDataCleanupTimeout = .milliseconds(50)

        try await wallet.start()

        XCTAssertEqual(node.events, ["setup", "start"])
        XCTAssertEqual(wallet.nodeLifecycleState, .running)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
        // The flag is shared by the process: the cancelled work returns before the next test starts.
        await waitUntilRoutingDataCleanupWorkReturned()
    }

    func testRoutingDataCleanupWaitsForAStartWithNoNodeStillBuilt() async throws {
        let node = FakeNodeLifecycle()
        // A built node the app stopped is not discarded by the start, and would store its scores again.
        node.hasNode = true
        node.isStoppedByApp = true
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(node) { runs += 1 }

        try await wallet.start()

        XCTAssertEqual(runs, 0)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testTheLocalGraphIsDeletedLastAfterTheVssDeletesReturned() async throws {
        var order: [String] = []
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle(), deletes: .init(
            vssStoreUsesCurrentKeySchema: {
                order.append("schema")
                return true
            },
            vssNetworkGraph: {
                // The local delete must not have run while this one is still out.
                await Task.yield()
                order.append("vss graph")
            },
            localNetworkGraph: { order.append("local graph") },
            vssScorer: {
                await Task.yield()
                order.append("vss scorer")
            }
        ))

        try await wallet.start()

        // The two VSS deletes are sent together, in no set order.
        XCTAssertEqual(order.first, "schema")
        XCTAssertEqual(Set(order.dropFirst().prefix(2)), ["vss graph", "vss scorer"])
        XCTAssertEqual(order.last, "local graph")
        XCTAssertEqual(order.count, 4)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testAStoreOnTheFirstKeySchemaKeepsItsLocalGraphAndIsMarkedDone() async throws {
        var deletes: [String] = []
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle(), deletes: .init(
            vssStoreUsesCurrentKeySchema: { false },
            vssNetworkGraph: { deletes.append("vss graph") },
            localNetworkGraph: { deletes.append("local graph") },
            vssScorer: { deletes.append("vss scorer") }
        ))

        try await wallet.start()

        XCTAssertEqual(deletes, [], "The VSS deletes cannot address this store, and without the local file the build reads its graph")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testASchemaCheckThatFailsDeletesNothingAndLeavesTheCleanupDue() async throws {
        var deletes: [String] = []
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle(), deletes: .init(
            vssStoreUsesCurrentKeySchema: { throw NodeFailure() },
            vssNetworkGraph: { deletes.append("vss graph") },
            localNetworkGraph: { deletes.append("local graph") },
            vssScorer: { deletes.append("vss scorer") }
        ))

        try await wallet.start()

        XCTAssertEqual(deletes, [])
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testAVssCallThatBlocksItsThreadDoesNotHoldTheStartPastTheTimeout() async throws {
        let node = FakeNodeLifecycle()
        var localDeletes = 0
        let blockedFor: TimeInterval = 2
        let vssCallReturned = expectation(description: "The blocked VSS call returned")
        let wallet = makeWalletDueForRoutingDataCleanup(node, deletes: .init(
            vssNetworkGraph: {
                // The VSS library blocks the thread it is called on and cannot be cancelled.
                await Task.detached { blockCurrentThread(seconds: blockedFor) }.value
                vssCallReturned.fulfill()
            },
            localNetworkGraph: { localDeletes += 1 },
            vssScorer: {}
        ))
        wallet.routingDataCleanupTimeout = .milliseconds(50)
        let started = ContinuousClock.now

        try await wallet.start()

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(blockedFor), "The start must not wait for the blocked call")
        XCTAssertEqual(node.events, ["setup", "start"])
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
        XCTAssertTrue(WalletViewModel.isRoutingDataCleanupWorkOut)

        // Once the blocked call returns, late, the cleanup that was given up on deletes nothing more.
        await fulfillment(of: [vssCallReturned], timeout: 30)
        await waitUntilRoutingDataCleanupWorkReturned()
        XCTAssertEqual(localDeletes, 0)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    /// Bounded: gives up after about 10 s, and the assertion after it then fails.
    private func waitUntilRoutingDataCleanupWorkReturned() async {
        for _ in 0 ..< 1000 where WalletViewModel.isRoutingDataCleanupWorkOut {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(WalletViewModel.isRoutingDataCleanupWorkOut)
    }

    func testAViewModelBuiltWhileABlockedCleanupHasNotReturnedSendsNoOther() async throws {
        var blockedCalls = 0
        var nextCalls = 0
        let vssCallReturned = expectation(description: "The blocked VSS call returned")
        let released = DispatchSemaphore(value: 0)
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle(), deletes: .init(
            vssNetworkGraph: {
                blockedCalls += 1
                await Task.detached { blockCurrentThread(until: released) }.value
                vssCallReturned.fulfill()
            },
            localNetworkGraph: {},
            vssScorer: {}
        ))
        wallet.routingDataCleanupTimeout = .milliseconds(50)
        try await wallet.start()
        try await wallet.stopLightningNode()
        // So that only the work still out holds the next cleanup back.
        simulateRelaunch()

        // The app scene builds a new view model on a session change, as after a wipe or a graph reset.
        let nextWallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle(), deletes: .init(
            vssNetworkGraph: { nextCalls += 1 },
            localNetworkGraph: {},
            vssScorer: {}
        ))
        try await nextWallet.start()
        try await nextWallet.stopLightningNode()
        XCTAssertEqual(nextCalls, 0)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))

        released.signal()
        await fulfillment(of: [vssCallReturned], timeout: 30)
        await waitUntilRoutingDataCleanupWorkReturned()
        simulateRelaunch()
        try await nextWallet.start()

        XCTAssertEqual(blockedCalls, 1)
        XCTAssertEqual(nextCalls, 1)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testNoOtherCleanupIsSentWhileABlockedOneHasNotReturned() async throws {
        let node = FakeNodeLifecycle()
        var vssCalls = 0
        let vssCallReturned = expectation(description: "The blocked VSS call returned")
        let released = DispatchSemaphore(value: 0)
        let wallet = makeWalletDueForRoutingDataCleanup(node, deletes: .init(
            vssNetworkGraph: {
                vssCalls += 1
                guard vssCalls == 1 else { return }
                await Task.detached { blockCurrentThread(until: released) }.value
                vssCallReturned.fulfill()
            },
            localNetworkGraph: {},
            vssScorer: {}
        ))
        wallet.routingDataCleanupTimeout = .milliseconds(50)

        try await wallet.start()
        try await wallet.stopLightningNode()
        // So that only the work still out holds the next cleanup back.
        simulateRelaunch()
        // A retry while the first call still blocks its thread must not park another one.
        try await wallet.start()
        try await wallet.stopLightningNode()
        XCTAssertEqual(vssCalls, 1)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))

        released.signal()
        await fulfillment(of: [vssCallReturned], timeout: 30)
        await waitUntilRoutingDataCleanupWorkReturned()
        simulateRelaunch()
        try await wallet.start()

        XCTAssertEqual(vssCalls, 2)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testRoutingDataCleanupIsSkippedAndNotMarkedWhileOffline() async throws {
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle()) { runs += 1 }
        wallet.isNetworkConnected = { false }

        try await wallet.start()
        XCTAssertEqual(runs, 0)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))

        try await wallet.stopLightningNode()
        wallet.isNetworkConnected = { true }
        try await wallet.start()

        XCTAssertEqual(runs, 1)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testACleanupThatKeepsFailingIsGivenUpAfterThreeAttempts() async throws {
        let node = FakeNodeLifecycle()
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(node) {
            runs += 1
            throw NodeFailure()
        }

        for attempt in 1 ... 2 {
            try await wallet.start()
            try await wallet.stopLightningNode()
            simulateRelaunch()
            XCTAssertEqual(UserDefaults.standard.integer(forKey: routingDataCleanupAttemptsKey), attempt)
            XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
        }
        try await wallet.start()
        try await wallet.stopLightningNode()
        XCTAssertEqual(runs, 3)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey), "The third failure gives the cleanup up")
        XCTAssertNil(UserDefaults.standard.object(forKey: routingDataCleanupAttemptsKey))

        try await wallet.start()
        XCTAssertEqual(runs, 3, "A cleanup given up on does not hold back later starts")
    }

    func testACleanupThatKeepsTimingOutIsGivenUpAfterThreeAttempts() async throws {
        let node = FakeNodeLifecycle()
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(node) {
            runs += 1
            try await Task.sleep(for: .seconds(60))
        }
        wallet.routingDataCleanupTimeout = .milliseconds(50)

        for _ in 1 ... 4 {
            try await wallet.start()
            try await wallet.stopLightningNode()
            await waitUntilRoutingDataCleanupWorkReturned()
            simulateRelaunch()
        }

        XCTAssertEqual(runs, 3)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testACleanupThatSucceedsForgetsItsFailedAttempts() async throws {
        let node = FakeNodeLifecycle()
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(node) {
            runs += 1
            if runs == 1 {
                throw NodeFailure()
            }
        }

        try await wallet.start()
        try await wallet.stopLightningNode()
        XCTAssertEqual(UserDefaults.standard.integer(forKey: routingDataCleanupAttemptsKey), 1)
        simulateRelaunch()
        try await wallet.start()

        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: routingDataCleanupAttemptsKey))
    }

    func testASkippedCleanupIsNotCountedAsAnAttempt() async throws {
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle()) {}
        wallet.isNetworkConnected = { false }

        for _ in 1 ... 4 {
            try await wallet.start()
            try await wallet.stopLightningNode()
        }

        XCTAssertNil(UserDefaults.standard.object(forKey: routingDataCleanupAttemptsKey))
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testTheKeychainStepOfTheWipeLetsTheNextWalletOfTheSameLaunchRunItsCleanup() async throws {
        let kept: [KeychainEntryType] = [.securityPin, .pinFailedAttempts, .wipePending]
        addTeardownBlock {
            for key in kept {
                try? Keychain.delete(key: key)
            }
        }
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle()) {
            runs += 1
            if runs == 1 {
                throw NodeFailure()
            }
        }
        try await wallet.start()
        try await wallet.stopLightningNode()
        XCTAssertTrue(WalletViewModel.didRoutingDataCleanupFailThisLaunch)

        try AppReset.wipeKeychain()
        // The wallet restored next, in the same launch.
        try await wallet.start()

        XCTAssertEqual(runs, 2)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testTheKeychainStepOfTheWipeMakesTheCleanupDueAgain() throws {
        snapshotAppDefaults(routingDataCleanupDoneKey, routingDataCleanupAttemptsKey)
        let kept: [KeychainEntryType] = [.securityPin, .pinFailedAttempts, .wipePending]
        addTeardownBlock {
            for key in kept {
                try? Keychain.delete(key: key)
            }
        }
        UserDefaults.standard.set(true, forKey: routingDataCleanupDoneKey)
        UserDefaults.standard.set(2, forKey: routingDataCleanupAttemptsKey)

        // A wipe that fails after this step never reaches the settings step, which clears every preference.
        try AppReset.wipeKeychain()

        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: routingDataCleanupAttemptsKey), "The next wallet starts with all its attempts")
    }

    func testTheLocalGraphIsKeptWhenTheVssGraphDeleteFails() async throws {
        var localDeletes = 0
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle(), deletes: .init(
            vssNetworkGraph: { throw NodeFailure() },
            localNetworkGraph: { localDeletes += 1 },
            vssScorer: {}
        ))

        try await wallet.start()

        XCTAssertEqual(localDeletes, 0, "Without the local file the build would read the graph still in VSS")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
        XCTAssertEqual(wallet.nodeLifecycleState, .running)
    }

    func testAFailedScorerDeleteLeavesTheCleanupDue() async throws {
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle(), deletes: .init(
            vssNetworkGraph: {},
            localNetworkGraph: {},
            vssScorer: { throw NodeFailure() }
        ))

        try await wallet.start()

        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testRoutingDataCleanupIsSkippedAndNotMarkedForAnotherWalletIndex() async throws {
        let node = FakeNodeLifecycle()
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(node) { runs += 1 }
        let otherWalletKey = WalletViewModel.routingDataCleanupDoneKey(walletIndex: 1)
        UserDefaults.standard.removeObject(forKey: otherWalletKey)

        try await wallet.start(walletIndex: 1)

        XCTAssertEqual(runs, 0, "The VSS client the deletes go through is wallet 0's")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: otherWalletKey))
        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
        XCTAssertEqual(node.events, ["setup", "start"])
    }

    func testAWalletMarkedByTheFormerAppWideCleanupStillGetsThisOne() async throws {
        var runs = 0
        let wallet = makeWalletDueForRoutingDataCleanup(FakeNodeLifecycle()) { runs += 1 }
        // Set by earlier versions even when their cleanup failed, and their VSS delete never matched ldk-node's object.
        UserDefaults.standard.set(true, forKey: "legacyNetworkGraphCleanupDone")

        try await wallet.start()

        XCTAssertEqual(runs, 1)
    }

    func testTheCleanupIsDueAgainAfterTheWipeClearsThePreferences() throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(true, forKey: routingDataCleanupDoneKey)

        // What the wipe's settings step does.
        try UserDefaults.standard.removePersistentDomain(forName: XCTUnwrap(Bundle.main.bundleIdentifier))

        XCTAssertFalse(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey))
    }

    func testAWalletCreatedOnThisDeviceIsMarkedDoneAtCreation() async throws {
        // Creating a wallet also writes its address types to the host app's preferences.
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: routingDataCleanupDoneKey)
        addTeardownBlock {
            try? Keychain.delete(key: .bip39Mnemonic(index: 0))
        }
        try? Keychain.delete(key: .bip39Mnemonic(index: 0))

        _ = try await StartupHandler.createNewWallet(bip39Passphrase: nil)

        XCTAssertTrue(UserDefaults.standard.bool(forKey: routingDataCleanupDoneKey), "A new wallet has no stored routing data to delete")
    }
}
