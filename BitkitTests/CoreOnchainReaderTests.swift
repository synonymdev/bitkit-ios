@testable import Bitkit
import BitkitCore
import XCTest

/// What the app reads of the on-chain wallet, and the balance derived from it.
@MainActor
final class CoreOnchainReaderTests: XCTestCase {
    private let txid = String(repeating: "ab", count: 32)
    private let wallet = ReadableWallet()

    private func makeReader() throws -> CoreOnchainReader {
        let suite = "CoreOnchainReaderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return CoreOnchainReader(wallet: wallet, defaults: defaults)
    }

    // MARK: - bitkit-core's side

    func testTheAppReadsTheBitkitCoreWallet() {
        XCTAssertTrue(OnchainWallets.reading is CoreOnchainReader)
    }

    func testABalanceIsTheWallets() async throws {
        let read = try await makeReader().balance()
        XCTAssertEqual(read, OnchainBalance(totalSats: 5000, spendableSats: 4000))
    }

    /// An empty list or a balance of 0 there is not what the user has.
    func testNothingIsKnownBeforeTheFirstSyncOrWhileTheWalletIsClosed() async throws {
        let reader = try makeReader()
        for isClosed in [false, true] {
            wallet.isClosed = isClosed
            wallet.syncedOnce = isClosed
            let read = await reader.balance()
            XCTAssertNil(read)
            let heights = await reader.confirmationHeights(txids: ["abcd"])
            XCTAssertNil(heights)
        }
    }

    func testTheLastNumbersAreTheOnesTheAppShows() throws {
        let reader = try makeReader()
        XCTAssertNil(reader.lastBalance)
        reader.defaults.set(5000, forKey: "totalOnchainSats")
        reader.defaults.set(4000, forKey: "spendableOnchainBalanceSats")
        XCTAssertEqual(reader.lastBalance, OnchainBalance(totalSats: 5000, spendableSats: 4000))
    }

    func testTheWalletsTransactionsAreItsList() async throws {
        let reader = try makeReader()
        wallet.listed = ["abcd": 0, "ef01": 900]
        let heights = await reader.confirmationHeights(txids: ["abcd", "EF01", "beef"])
        XCTAssertEqual(heights, ["abcd": 0, "EF01": 900], "By the asked spelling, without what the wallet does not list")
        wallet.listed = nil
        let unreadable = await reader.confirmationHeights(txids: ["abcd"])
        XCTAssertNil(unreadable, "A list that cannot be read is not an empty one")
    }

    func testConfirmationsOfADepositCountItsOwnBlock() async {
        let reader = FakeOnchainReader()
        reader.heights = ["mempool": 0, "mined": 900]
        let cases: [(String, UInt32?, UInt32?)] = [
            ("mined", 900, 1), ("mined", 902, 3), ("mined", 899, 0), ("mined", nil, nil),
            ("mempool", 900, 0), ("mempool", nil, 0), ("unknown", 900, nil),
        ]
        for (txid, tip, expected) in cases {
            let confirmations = await SparkManager.onchainConfirmations(txids: [txid], tip: tip, reader: reader)
            XCTAssertEqual(confirmations[txid], expected, "\(txid) at \(tip.map(String.init) ?? "-")")
        }
    }

    func testTheWalletsListIsReadOnceForAllDepositsAndNotWithoutOne() async throws {
        let reader = try makeReader()
        wallet.listed = ["first": 0, "second": 900]

        let three = await SparkManager.onchainConfirmations(txids: ["first", "second", "third"], tip: 901, reader: reader)
        XCTAssertEqual(three, ["first": 0, "second": 2])
        XCTAssertEqual(wallet.listReads, 1)
        let none = await SparkManager.onchainConfirmations(txids: [], tip: 901, reader: reader)
        XCTAssertEqual(none, [:])
        XCTAssertEqual(wallet.listReads, 1)
    }

    // MARK: - Savings, Spending and what is on its way

    private func makeStorage() throws -> (Bitkit.TransferStorage, UserDefaults) {
        let suite = "CoreOnchainReaderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (Bitkit.TransferStorage(defaults: defaults), defaults)
    }

    /// Whatever the rows of an earlier version say, only a Spark exit is on its way to Savings.
    func testOnlySparkExitsAreOnTheirWayToSavings() throws {
        let (storage, defaults) = try makeStorage()
        for (index, type) in [Bitkit.TransferType.forceClose, .coopClose, .toSavings, .toSpending, .manualSetup].enumerated() {
            let shares = [txid: Bitkit.SweepShare(channelSats: 500, totalSats: 500)]
            try storage.insert(Bitkit.Transfer(id: "\(index)", type: type, amountSats: 500, channelId: "c", createdAt: 1, sweepShares: shares))
        }
        func launch() -> BalanceManager {
            BalanceManager(onchainReader: FakeOnchainReader(), transferService: TransferService(storage: storage), defaults: defaults)
        }
        XCTAssertEqual(launch().inTransferToSavings(), 0)

        try storage.insert(Bitkit.Transfer(id: "exit", type: .sparkExit, amountSats: 300, createdAt: 1))
        XCTAssertEqual(launch().inTransferToSavings(), 300)
        XCTAssertEqual(launch().inTransferToSavings(exitInTransfer: ("exit", 100)), 100, "The exit knows what arrived")
        XCTAssertEqual(launch().inTransferToSavings(), 100, "Kept until the exit is read again")
        try storage.markSettled(id: "exit", settledAt: 2)
        XCTAssertEqual(launch().inTransferToSavings(), 0)
    }

    private func launch(_ reader: FakeOnchainReader) -> WalletViewModel {
        let wallet = WalletViewModel.reading(from: reader)
        wallet.sparkSpending = { nil }
        wallet.sparkSatsOutsideExit = { nil }
        wallet.hasSpark = { true }
        wallet.hasSparkFailed = { false }
        return wallet
    }

    private func savingsReader(_ savings: UInt64) -> FakeOnchainReader {
        let reader = FakeOnchainReader()
        reader.set(total: savings, spendable: savings)
        return reader
    }

    /// Version 3.2.1 saved 3700 as one number, 700 of it in a channel.
    private func startAfterTheUpdate(savedSats: Int = 3700) {
        snapshotAppDefaultsDomain()
        SavedOnchainDisplay.clear()
        UserDefaults.standard.set(savedSats, forKey: "totalLightningSats")
    }

    func testMoneyBetweenSparkAndSavingsCountsOnce() async throws {
        startAfterTheUpdate()
        let reader = savingsReader(5000)
        let wallet = launch(reader)
        func publish(savings: UInt64, spark: UInt64, deposit: UInt64 = 0) async {
            reader.set(total: savings, spendable: savings)
            wallet.sparkSpending = { .init(sats: spark, toSpendingSats: deposit) }
            await wallet.publishSavings()
        }
        func numbers() -> [Int] {
            [wallet.totalOnchainSats, wallet.totalLightningSats, wallet.balanceInTransferToSavings, wallet.balanceInTransferToSpending]
        }
        await publish(savings: 5000, spark: 3000)
        XCTAssertEqual(numbers(), [5000, 3000, 0, 0])
        await publish(savings: 6000, spark: 2000)
        XCTAssertEqual(numbers(), [6000, 2000, 0, 0], "withdrawal")
        await publish(savings: 4500, spark: 2000, deposit: 1500)
        XCTAssertEqual(numbers(), [4500, 2000, 0, 1500], "deposit")
        try Bitkit.TransferStorage.shared.insert(Bitkit.Transfer(id: "exit", type: .sparkExit, amountSats: 2000, createdAt: 1))
        await publish(savings: 4500, spark: 0, deposit: 1500)
        XCTAssertEqual(numbers(), [4500, 0, 2000, 1500], "exit")
        XCTAssertEqual(wallet.totalBalanceSats, 8000)
    }

    func testTheNumberOfTheEarlierVersionShowsUntilSparksFirstAnswer() async {
        startAfterTheUpdate()
        let reader = savingsReader(5000)
        let wallet = launch(reader)
        await wallet.publishSavings()
        XCTAssertEqual([wallet.totalLightningSats, wallet.totalBalanceSats], [3700, 8700])
        XCTAssertNil(BalanceManager.savedSparkSpending())
        XCTAssertEqual(NodeRemovalRecorder.shared.record?.spending?.totalSats, 3700, "On record before it is replaced")

        wallet.sparkSpending = { .init(sats: 3000, toSpendingSats: 0) }
        await wallet.publishSavings()
        XCTAssertEqual([wallet.totalLightningSats, wallet.totalBalanceSats], [3000, 8000])
        XCTAssertEqual(NodeRemovalRecorder.shared.record?.spending?.estimatedNodeSats, 700)

        // The next launch shows what Spark said last, also when it cannot connect
        let next = launch(reader)
        next.hasSparkFailed = { true }
        await next.publishSavings()
        XCTAssertEqual(next.totalLightningSats, 3000)
    }

    func testTheNumberOfTheEarlierVersionDropsWhenSparksFirstStartFailsOnline() async {
        for isOnline in [false, true] {
            startAfterTheUpdate()
            let reader = savingsReader(5000)
            let wallet = launch(reader)
            wallet.hasSparkFailed = { true }
            wallet.isNetworkConnected = { isOnline }
            await wallet.publishSavings()
            XCTAssertEqual(wallet.totalLightningSats, isOnline ? 0 : 3700)

            let next = launch(reader)
            await next.publishSavings()
            XCTAssertEqual(next.totalLightningSats, isOnline ? 0 : 3700, "It does not come back")
        }
    }

    func testARefusalOnThisPhoneIsNoFailedAnswerOfSpark() async {
        startAfterTheUpdate()
        let isFailed = SparkManager.isConnectFailure(CustomServiceError.mnemonicNotFound, reachedConnect: false, isOnline: true)
        XCTAssertFalse(isFailed)
        XCTAssertFalse(SparkManager.isConnectFailure(CancellationError(), reachedConnect: true, isOnline: true), "A wipe began")

        let wallet = launch(savingsReader(5000))
        wallet.hasSparkFailed = { isFailed }
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalLightningSats, 3700)
    }

    func testAFailedFirstRefreshDropsTheNumberOnlyOnline() async {
        for isOnline in [true, false] {
            startAfterTheUpdate()
            var isFailed = false
            do {
                _ = try await SparkManager.startConnected(
                    activitiesSynced: false, refresh: { throw URLError(.timedOut) }, syncActivities: {}
                )
                XCTFail("Refreshed")
            } catch {
                isFailed = SparkManager.isConnectFailure(error, reachedConnect: true, isOnline: isOnline)
            }

            // The network can be back before the next try
            let wallet = launch(savingsReader(5000))
            wallet.hasSparkFailed = { isFailed }
            await wallet.publishSavings()
            XCTAssertEqual(wallet.totalLightningSats, isOnline ? 0 : 3700)
        }
    }

    func testTheNumberOfTheEarlierVersionDropsWithoutSpark() async {
        startAfterTheUpdate()
        let wallet = launch(savingsReader(5000))
        wallet.hasSpark = { false }
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalLightningSats, 0)
    }

    /// It can hold money of the node, which nothing can send.
    func testTheNumberOfTheEarlierVersionIsNeverALimitForASend() async {
        startAfterTheUpdate()
        UserDefaults.standard.set(3600, forKey: "maxSendLightningSats")
        let wallet = launch(savingsReader(5000))
        XCTAssertEqual(wallet.maxSendLightningSats, 0)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalLightningSats, 3700)
        XCTAssertEqual(wallet.maxSendLightningSats, 0)
        // The send sheet offers Spending for no amount, whatever it shows
        XCTAssertTrue(wallet.spendableOnchainBalanceSats >= 3000)
        XCTAssertFalse(wallet.canSwitchWalletForUnifiedInvoice(amountSats: 3000))
        XCTAssertEqual(PaykitRouteService.lightningSpendableSats(source: .spending, maxSendLightningSats: wallet.maxSendLightningSats), 0)
    }

    /// A build between the two versions saved Spark's part. Only the record uses it to tell the node's.
    func testTheRecordTakesSparksSavedPart() async {
        startAfterTheUpdate()
        BalanceManager.saveSparkSpending(.init(sats: 3000, toSpendingSats: 0))
        let wallet = launch(savingsReader(5000))
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalLightningSats, 3000)
        XCTAssertEqual(NodeRemovalRecorder.shared.record?.spending?.totalSats, 3700)
        XCTAssertEqual(NodeRemovalRecorder.shared.record?.spending?.estimatedNodeSats, 700)
    }

    func testSpendingShowsWhileSavingsCannotBeRead() async {
        startAfterTheUpdate()
        let reader = savingsReader(5000)
        let wallet = launch(reader)
        wallet.sparkSpending = { .init(sats: 2000, toSpendingSats: 0) }
        await wallet.publishSavings()

        reader.onchain = nil
        wallet.sparkSpending = { .init(sats: 1000, toSpendingSats: 0) }
        let isPublished = await wallet.publishSavings()
        XCTAssertFalse(isPublished)
        XCTAssertEqual([wallet.totalOnchainSats, wallet.totalLightningSats, wallet.totalBalanceSats], [5000, 1000, 6000])
    }

    func testSparksLastAnswerShowsUntilItAnswersAgain() async {
        startAfterTheUpdate(savedSats: 0)
        let reader = savingsReader(5000)
        var wallet = launch(reader)
        wallet.sparkSpending = { .init(sats: 3000, toSpendingSats: 50) }
        await wallet.publishSavings()

        wallet = launch(reader)
        await wallet.publishSavings()
        XCTAssertEqual([wallet.totalLightningSats, wallet.balanceInTransferToSpending], [3000, 50])
        // An exit that began after the last save takes all but 400
        wallet.sparkSatsOutsideExit = { 400 }
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalLightningSats, 400)

        // An answer of 0 is one
        wallet = launch(reader)
        wallet.sparkSpending = { .init(sats: 0, toSpendingSats: 0) }
        await wallet.publishSavings()
        wallet = launch(reader)
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalLightningSats, 0)

        BalanceManager.saveSparkSpending(.init(sats: 9, toSpendingSats: 9))
        SavedOnchainDisplay.clear()
        XCTAssertNil(BalanceManager.savedSparkSpending(), "Another wallet")
        XCTAssertNil(NodeRemovalRecorder.shared.record)
    }

    /// The app died after a funding was broadcast and before the next balance. Spark is not read yet.
    func testADepositSentBeforeADeathCountsOnceBeforeSparkIsRead() async {
        startAfterTheUpdate(savedSats: 0)
        BalanceManager.saveSparkSpending(.init(sats: 3000, toSpendingSats: 50))
        for (pending, shown) in [(UInt64(1500), 1500), (50, 50), (0, 50)] {
            let wallet = launch(savingsReader(5000))
            wallet.pendingSparkDepositSats = { pending }
            await wallet.publishSavings()
            XCTAssertEqual([wallet.totalLightningSats, wallet.balanceInTransferToSpending], [3000, shown])
        }
    }

    func testInTransferIsKeptAcrossLaunchesAndNotForAnotherWallet() {
        snapshotAppDefaultsDomain()
        let wallet = WalletViewModel.reading(from: FakeOnchainReader())
        wallet.balanceInTransferToSavings = 800
        wallet.balanceInTransferToSpending = 200
        var next = WalletViewModel.reading(from: FakeOnchainReader())
        XCTAssertEqual([next.balanceInTransferToSavings, next.balanceInTransferToSpending], [800, 200])
        SavedOnchainDisplay.clear()
        next = WalletViewModel.reading(from: FakeOnchainReader())
        XCTAssertEqual([next.balanceInTransferToSavings, next.balanceInTransferToSpending], [0, 0])
    }

    /// An earlier reading that could read Savings ends after a later one that could not.
    func testAnOlderSpendingNeverReplacesANewerOne() async {
        startAfterTheUpdate(savedSats: 0)
        let reader = savingsReader(5000)
        let wallet = launch(reader)
        wallet.sparkSpending = { .init(sats: 2000, toSpendingSats: 0) }
        var isFirst = true
        reader.afterReading = {
            guard isFirst else { return }
            isFirst = false
            reader.onchain = nil
            wallet.sparkSpending = { .init(sats: 1000, toSpendingSats: 0) }
            await wallet.publishSavings()
        }
        await wallet.publishSavings()
        XCTAssertEqual([wallet.totalOnchainSats, wallet.totalLightningSats], [5000, 1000])
    }

    // MARK: - The wallet view model

    func testANumberThatCannotBeReadLeavesTheLastOne() async {
        snapshotAppDefaultsDomain()
        let reader = FakeOnchainReader()
        reader.set(total: 5000, spendable: 4000)
        let wallet = WalletViewModel.reading(from: reader)
        let isPublished = await wallet.publishSavings()
        XCTAssertTrue(isPublished)
        XCTAssertEqual(wallet.totalOnchainSats, 5000)
        XCTAssertEqual(wallet.spendableOnchainBalanceSats, 4000)

        reader.onchain = nil
        let isPublishedAgain = await wallet.publishSavings()
        XCTAssertFalse(isPublishedAgain)
        XCTAssertEqual(wallet.totalOnchainSats, 5000)
        XCTAssertEqual(wallet.spendableOnchainBalanceSats, 4000)
    }

    /// The first reading of a launch hangs. What the last launch saved shows meanwhile, and the new numbers once it ends.
    func testTheSavedNumbersShowWhileTheFirstReadingHangs() async {
        snapshotAppDefaultsDomain()
        SavedOnchainDisplay.clear()
        let defaults = UserDefaults.standard
        defaults.set(5000, forKey: "totalOnchainSats")
        defaults.set(4000, forKey: "spendableOnchainBalanceSats")
        defaults.set(700, forKey: "totalLightningSats")
        defaults.set(5700, forKey: "totalBalanceSats")

        let reader = FakeOnchainReader()
        reader.set(total: 6000, spendable: 6000)
        let hangs = expectation(description: "The reading hangs")
        let (gate, openGate) = AsyncStream.makeStream(of: Void.self)
        reader.afterReading = {
            hangs.fulfill()
            for await _ in gate {}
        }
        let wallet = WalletViewModel.reading(from: reader)
        wallet.sparkSpending = { nil }
        func numbers() -> [Int] {
            [wallet.totalOnchainSats, wallet.spendableOnchainBalanceSats, wallet.totalLightningSats, wallet.totalBalanceSats]
        }
        XCTAssertEqual(numbers(), [5000, 4000, 700, 5700], "Before any reading")

        let publishing = Task { await wallet.publishSavings() }
        await fulfillment(of: [hangs], timeout: 5)
        XCTAssertEqual(numbers(), [5000, 4000, 700, 5700], "While the reading hangs")

        openGate.finish()
        let isPublished = await publishing.value
        XCTAssertTrue(isPublished)
        XCTAssertEqual(numbers(), [6000, 6000, 700, 6700])
    }

    /// Two calls overlap, and the one that read first ends last.
    func testAnOlderBalanceNeverReplacesANewerOne() async {
        snapshotAppDefaultsDomain()
        let reader = FakeOnchainReader()
        reader.set(total: 5000, spendable: 4000)
        let wallet = WalletViewModel.reading(from: reader)
        var isFirst = true
        reader.afterReading = {
            guard isFirst else { return }
            isFirst = false
            reader.set(total: 6000, spendable: 6000)
            let isPublished = await wallet.publishSavings()
            XCTAssertTrue(isPublished)
        }
        let isPublished = await wallet.publishSavings()
        XCTAssertTrue(isPublished, "Newer numbers show")
        XCTAssertEqual(wallet.totalOnchainSats, 6000)
        XCTAssertEqual(wallet.spendableOnchainBalanceSats, 6000)

        reader.set(total: 7000, spendable: 7000)
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalOnchainSats, 7000)
    }

    // MARK: - Savings that a sync may still raise

    func testSavingsThatCoverAnAmountOrNeverWillAreToldAtOnce() async {
        snapshotAppDefaultsDomain()
        let source = OnchainReadinessSource()
        var syncs = 0
        let wallet = WalletViewModel.reading(from: FakeOnchainReader(), readiness: source) { syncs += 1 }
        wallet.spendableOnchainBalanceSats = 1000
        var sats = await wallet.savings(atLeast: 1000)
        XCTAssertEqual(sats, 1000)
        wallet.hasSyncedOnchainSinceStart = true
        sats = await wallet.savings(atLeast: 5000)
        XCTAssertEqual(sats, 1000, "A sync of this run has ended")
        XCTAssertEqual(syncs, 0)

        // Nothing is spendable: any amount asks
        wallet.hasSyncedOnchainSinceStart = false
        wallet.spendableOnchainBalanceSats = 0
        XCTAssertTrue(wallet.savingsMayGrow(to: 0))
    }

    func testSavingsThatLackAnAmountWaitForTheSyncAndNoLonger() async {
        snapshotAppDefaultsDomain()
        let source = OnchainReadinessSource()
        let reader = FakeOnchainReader()
        let wallet = WalletViewModel.reading(from: reader, readiness: source) {
            reader.set(total: 9000, spendable: 8000)
            source.current.lastSyncAt = Date()
        }
        wallet.spendableOnchainBalanceSats = 1000
        var sats = await wallet.savings(atLeast: 5000)
        XCTAssertEqual(sats, 8000)
        XCTAssertTrue(wallet.hasSyncedOnchainSinceStart)

        let hold = Hold()
        let slow = WalletViewModel.reading(from: FakeOnchainReader()) { await hold.wait() }
        slow.spendableOnchainBalanceSats = 1000
        slow.savingsWaitLimit = .milliseconds(50)
        let start = ContinuousClock.now
        sats = await slow.savings(atLeast: 5000)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(sats, 1000)
        XCTAssertFalse(slow.hasSyncedOnchainSinceStart)
        hold.release()
    }

    /// After an update in place the first sync can end before the import of ldk-node's indexes counts.
    func testSavingsThatSyncedAndStillCatchUpAreWaitedForUntilTheyAreComplete() async {
        snapshotAppDefaultsDomain()
        let source = OnchainReadinessSource()
        source.current.state = .catchingUp
        let reader = FakeOnchainReader()
        var syncs = 0
        let wallet = WalletViewModel.reading(from: reader, readiness: source) {
            syncs += 1
            guard syncs == 1 else { return }
            // The starter runs the later ones itself
            Task {
                source.current.lastSyncAt = Date()
                try? await Task.sleep(for: .milliseconds(50))
                source.current.syncedOnce = true
                try? await Task.sleep(for: .milliseconds(50))
                reader.set(total: 9000, spendable: 8000)
                source.current.state = .ready
            }
        }
        wallet.hasSyncedOnchainSinceStart = true
        wallet.spendableOnchainBalanceSats = 0
        let sats = await wallet.savings(atLeast: 5000)
        XCTAssertEqual(sats, 8000)
        XCTAssertEqual(syncs, 1)
        XCTAssertFalse(wallet.savingsMayGrow(to: 9000), "Nothing is owed any more")
        XCTAssertFalse(wallet.awaitsSavingsSync)
    }

    func testSavingsThatNeverCatchUpAreWaitedForUpToTheLimitAndNothingStaysBehind() async throws {
        snapshotAppDefaultsDomain()
        let source = OnchainReadinessSource()
        source.current.state = .catchingUp
        var wallet: WalletViewModel? = .reading(from: FakeOnchainReader(), readiness: source)
        wallet?.hasSyncedOnchainSinceStart = true
        wallet?.spendableOnchainBalanceSats = 1000
        wallet?.savingsWaitLimit = .milliseconds(200)
        let start = ContinuousClock.now
        let sats = await wallet?.savings(atLeast: 5000)
        XCTAssertEqual(sats, 1000)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(200))

        // A wait that goes on would hold the wallet
        let isHeld = { [weak wallet] in wallet != nil }
        wallet = nil
        for _ in 0 ..< 100 where isHeld() {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(isHeld())
    }

    func testSavingsWhoseSyncFailsOrThatAreScannedAreToldAtOnce() async {
        snapshotAppDefaultsDomain()
        for fails in [true, false] {
            let source = OnchainReadinessSource()
            source.current.state = .catchingUp
            var syncs = 0
            let wallet = WalletViewModel.reading(from: FakeOnchainReader(), readiness: source) {
                syncs += 1
                source.current.lastSyncFailed = fails
                source.current.scanRunning = !fails
            }
            wallet.hasSyncedOnchainSinceStart = true
            wallet.spendableOnchainBalanceSats = 1000
            let start = ContinuousClock.now
            let sats = await wallet.savings(atLeast: 5000)
            XCTAssertEqual(sats, 1000)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(5), fails ? "The sync failed" : "A scan runs")
            XCTAssertEqual(syncs, 1)
        }
    }

    func testASendWaitsForSavingsOnceUntilTheirStateChanges() async {
        snapshotAppDefaultsDomain()
        struct Short: Error {}
        let source = OnchainReadinessSource()
        source.current.state = .catchingUp
        var syncs = 0
        let wallet = WalletViewModel.reading(from: FakeOnchainReader(), readiness: source) { syncs += 1 }
        wallet.hasSyncedOnchainSinceStart = true
        wallet.spendableOnchainBalanceSats = 0
        wallet.savingsWaitLimit = .milliseconds(50)
        var send = UUID()
        wallet.sendGeneration = { send }
        for _ in 1 ... 2 {
            await assertThrowsAsync {
                try await wallet.retryingAfterSavingsSync { throw Short() }
            }
        }
        XCTAssertEqual(syncs, 1, "The second step fails at once")

        send = UUID()
        _ = await wallet.savings(atLeast: 5000)
        XCTAssertEqual(syncs, 2, "Another send")

        wallet.hasSyncedOnchainSinceStart = false
        _ = await wallet.savings(atLeast: 5000)
        XCTAssertEqual(syncs, 3, "Another state")
    }

    func testWorkIsTriedAgainOnlyWhenASyncCanBringCoins() async throws {
        snapshotAppDefaultsDomain()
        struct Short: Error {}
        let source = OnchainReadinessSource()
        let reader = FakeOnchainReader()
        let wallet = WalletViewModel.reading(from: reader, readiness: source) {
            reader.set(total: 9000, spendable: 8000)
            source.current.lastSyncAt = Date()
        }
        wallet.spendableOnchainBalanceSats = 0
        var tries = 0
        let result = try await wallet.retryingAfterSavingsSync {
            tries += 1
            guard wallet.spendableOnchainBalanceSats > 0 else { throw Short() }
            return tries
        }
        XCTAssertEqual(result, 2)

        for error in [Short(), CancellationError()] as [Error] {
            wallet.hasSyncedOnchainSinceStart = error is Short
            tries = 0
            await assertThrowsAsync {
                try await wallet.retryingAfterSavingsSync {
                    tries += 1
                    throw error
                }
            }
            XCTAssertEqual(tries, 1)
        }
    }

    /// Whoever waits for the flag reads the balance next.
    func testAWalletCountsAsSyncedOnlyWithItsBalance() async {
        snapshotAppDefaultsDomain()
        let source = OnchainReadinessSource()
        source.current.lastSyncAt = Date()
        let reader = FakeOnchainReader()
        let wallet = WalletViewModel.reading(from: reader, readiness: source)
        wallet.hasSyncedOnchainSinceStart = false
        await wallet.publishSavings()
        XCTAssertFalse(wallet.hasSyncedOnchainSinceStart)
        reader.set(total: 5000, spendable: 4000)
        wallet.spendableOnchainBalanceSats = 0
        var shown: [Int] = []
        let following = wallet.$hasSyncedOnchainSinceStart.filter { $0 }.sink { _ in shown.append(wallet.spendableOnchainBalanceSats) }
        await wallet.publishSavings()
        XCTAssertEqual(shown, [4000])
        following.cancel()
    }

    // MARK: - Balances of addresses

    func testAnAddressWhoseBalanceCannotBeReadIsLeftOut() async {
        let backend = ObservingBackend()
        backend.addressBalances = ["first": 0, "second": 1200]

        let balances = await backend.addressBalances(of: ["first", "unreadable", "second"])

        XCTAssertEqual(balances, ["first": 0, "second": 1200])
    }
}

@MainActor
extension WalletViewModel {
    static func reading(
        from reader: any OnchainReader, readiness: OnchainReadinessSource? = nil,
        sync: @escaping @MainActor () async -> Void = {}
    ) -> WalletViewModel {
        let wallet = WalletViewModel(
            onchainReader: reader, transferService: TransferService(), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), onchainReadiness: readiness ?? OnchainReadinessSource(), openOnchainWallet: {},
            afterNodeStarted: {},
            syncOnchainWallet: sync
        )
        // No kept deposit of another test or run
        wallet.pendingSparkDepositSats = { 0 }
        return wallet
    }
}

/// The bitkit-core wallet as the reader asks it. Used on the main actor.
final class ReadableWallet: OnchainReadableWallet, @unchecked Sendable {
    var isClosed = false
    var syncedOnce = true
    var completeOnce = true
    /// The answers in their order. The last one stays.
    var balances = [OnchainBalance(totalSats: 5000, spendableSats: 4000)]
    /// Nil when the list cannot be read.
    var listed: [String: UInt32]? = [:]
    private(set) var listReads = 0

    private func checkOpen() throws {
        if isClosed {
            throw OnchainWalletNotOpen()
        }
    }

    func facts() async throws -> OnchainWalletFacts {
        try checkOpen()
        return OnchainWalletFacts(syncedOnce: syncedOnce, completeOnce: completeOnce, scanOwed: false, importOwed: false, syncOwed: false)
    }

    func balance() async throws -> OnchainBalance {
        try checkOpen()
        return balances.count > 1 ? balances.removeFirst() : balances[0]
    }

    func listedTransactions() async throws -> [String: UInt32] {
        try checkOpen()
        listReads += 1
        guard let listed else { throw OnchainWalletNotOpen() }
        return listed
    }
}

/// An on-chain reader with numbers of the test's choice. Used on the main actor.
final class FakeOnchainReader: OnchainReader, @unchecked Sendable {
    /// Nil when the wallet cannot be read.
    var onchain: OnchainBalance?
    var heights: [String: UInt32] = [:]

    func set(total: UInt64, spendable: UInt64) {
        onchain = OnchainBalance(totalSats: total, spendableSats: spendable)
    }

    @MainActor var lastBalance: OnchainBalance? {
        onchain
    }

    /// Runs after the numbers were read and before they are answered.
    var afterReading: (@MainActor () async -> Void)?

    func balance() async -> OnchainBalance? {
        let answer = onchain
        await afterReading?()
        return answer
    }

    func confirmationHeights(txids: [String]) async -> [String: UInt32]? {
        heights.filter { txids.contains($0.key) }
    }
}
