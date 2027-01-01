@testable import Bitkit
import BitkitCore
import LDKNode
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

    private func setNodeBalances(_ balances: BalanceDetails?) {
        let service = Bitkit.LightningService.shared
        let old = service.balances
        addTeardownBlock { @MainActor in service.setCachedBalancesForTesting(old) }
        service.setCachedBalancesForTesting(balances)
    }

    // MARK: - bitkit-core's side

    func testTheAppReadsTheBitkitCoreWallet() {
        XCTAssertTrue(OnchainWallets.reading is CoreOnchainReader)
    }

    func testABalanceIsTheWalletsWithTheNodesChannelsOrWithoutThem() async throws {
        let reader = try makeReader()
        for node in [FakeOnchainReader.balances(total: 1, spendable: 1, lightning: 300), nil] {
            setNodeBalances(node)
            var read = await reader.balanceReading()
            XCTAssertEqual(read?.onchain, OnchainBalance(totalSats: 5000, spendableSats: 4000))
            XCTAssertEqual(read?.node?.totalLightningBalanceSats, node == nil ? nil : 300)
            XCTAssertEqual(read?.outputs, [])
            read = await reader.balanceReadingWithOutputs()
            XCTAssertEqual(read?.onchain, OnchainBalance(totalSats: 5000, spendableSats: 4000))
            XCTAssertEqual(read?.outputs, wallet.outputs)
        }
    }

    /// An empty list or a balance of 0 there is not what the user has.
    func testNothingIsKnownBeforeTheFirstSyncOrWhileTheWalletIsClosed() async throws {
        let reader = try makeReader()
        setNodeBalances(FakeOnchainReader.balances(total: 1, spendable: 1, lightning: 300))
        for isClosed in [false, true] {
            wallet.isClosed = isClosed
            wallet.syncedOnce = isClosed
            let read = await reader.balanceReading()
            XCTAssertNil(read?.onchain)
            XCTAssertEqual(read?.node?.totalLightningBalanceSats, 300)
            let coins = await reader.balanceReadingWithOutputs()
            XCTAssertNil(coins)
            let txids = await reader.walletTxids()
            XCTAssertNil(txids)
            let heights = await reader.confirmationHeights(txids: ["abcd"])
            XCTAssertNil(heights)
        }
    }

    func testCoinsAreReadBetweenTwoEqualBalances() async throws {
        let reader = try makeReader()
        let (old, new) = (OnchainBalance(totalSats: 1, spendableSats: 1), OnchainBalance(totalSats: 2, spendableSats: 2))
        wallet.balances = [old, new, new]
        let read = await reader.balanceReadingWithOutputs()
        XCTAssertEqual(read?.onchain, new)
        XCTAssertEqual(wallet.outputReads, 2)

        wallet.balances = [old, new, old, new, old]
        let restless = await reader.balanceReadingWithOutputs()
        XCTAssertNil(restless)
    }

    func testTheLastNumbersAreTheOnesTheAppShows() throws {
        let reader = try makeReader()
        XCTAssertNil(reader.lastBalance)
        XCTAssertNil(reader.lastSyncTime)
        reader.defaults.set(5000, forKey: "totalOnchainSats")
        reader.defaults.set(4000, forKey: "spendableOnchainBalanceSats")
        CoreOnchainReader.saveSyncTime(Date(timeIntervalSince1970: 1_790_000_000), defaults: reader.defaults)
        XCTAssertEqual(reader.lastBalance, OnchainBalance(totalSats: 5000, spendableSats: 4000))
        XCTAssertEqual(reader.lastSyncTime, 1_790_000_000)
        CoreOnchainReader.clearSyncTime(defaults: reader.defaults)
        XCTAssertNil(reader.lastSyncTime)
    }

    func testTheWalletsTransactionsAreItsList() async throws {
        let reader = try makeReader()
        wallet.listed = ["abcd": 0, "ef01": 900]
        let txids = await reader.walletTxids()
        XCTAssertEqual(txids, ["abcd", "ef01"])
        let heights = await reader.confirmationHeights(txids: ["abcd", "EF01", "beef"])
        XCTAssertEqual(heights, ["abcd": 0, "EF01": 900], "By the asked spelling, without what the wallet does not list")
        wallet.listed = nil
        let unreadable = await reader.walletTxids()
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

    // MARK: - The balance derived from a reading

    private func manager(_ reader: FakeOnchainReader) throws -> BalanceManager {
        let suite = "CoreOnchainReaderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return BalanceManager(
            onchainReader: reader,
            transferService: TransferService(storage: Bitkit.TransferStorage(defaults: defaults), lightningService: .shared), defaults: defaults
        )
    }

    func testAWalletThatCannotBeReadKeepsTheSavingsShown() async throws {
        let whole = FakeOnchainReader.reading(total: 5000, spendable: 4000)
        let reader = FakeOnchainReader()
        reader.reading = OnchainBalanceReading(node: whole.node, onchain: nil)
        let state = try await manager(reader).deriveBalanceState(shownSavingsSats: 777)
        XCTAssertEqual(state.totalOnchainSats, 777)

        reader.reading = OnchainBalanceReading(node: nil, onchain: whole.onchain)
        do {
            _ = try await manager(reader).deriveBalanceState()
            XCTFail("Channels were derived without the node")
        } catch {
            XCTAssertEqual((error as? Bitkit.AppError)?.message, "Balance details unavailable")
        }
        let savings = try await manager(reader).deriveSavings()
        XCTAssertEqual(savings?.totalSats, 5000, "Savings need no node")
        XCTAssertEqual(savings?.spendableSats, 4000)
        XCTAssertEqual(savings?.inTransferToSavingsSats, 0)
    }

    /// The close stays in transfer and its sweep out of Savings, as the node said last, until the close has its activity.
    func testASweepIsCountedOnceWhileTheNodeIsStopped() async throws {
        let suite = "CoreOnchainReaderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = Bitkit.TransferStorage(defaults: defaults)
        try storage.insert(Bitkit.Transfer(id: "t", type: .forceClose, amountSats: 500, channelId: "closed-\(suite)", createdAt: 1))
        let reader = FakeOnchainReader()
        let manager = BalanceManager(
            onchainReader: reader,
            transferService: TransferService(storage: storage, lightningService: .shared),
            defaults: defaults
        )
        let sweep = PendingSweepBalance.broadcastAwaitingConfirmation(
            channelId: "closed-\(suite)", latestBroadcastHeight: 1, latestSpendingTxid: txid, amountSatoshis: 500
        )
        reader.set(total: 5000, spendable: 5000, sweeps: [sweep])
        reader.withOutputs = reader.reading
        let state = try await manager.deriveBalanceState()
        XCTAssertEqual(state.totalOnchainSats, 5000)
        XCTAssertEqual(state.balanceInTransferToSavings, 500)

        // The node stops, and the wallet finds the sweep
        let coin = OnchainUtxo(ldk: SpendableUtxo(outpoint: OutPoint(txid: txid, vout: 0), valueSats: 480))
        let onchain = OnchainBalance(totalSats: 5480, spendableSats: 5480)
        reader.reading = OnchainBalanceReading(node: nil, onchain: onchain)
        reader.withOutputs = OnchainBalanceReading(node: nil, onchain: onchain, outputs: [coin])
        let savings = await manager.deriveSavings()
        XCTAssertEqual(savings?.totalSats, 5000)
        XCTAssertEqual(savings?.spendableSats, 5480)
        XCTAssertEqual(savings?.inTransferToSavingsSats, 500)

        // Without the coins the sweep may be counted twice, so nothing is published
        reader.withOutputs = nil
        let unknown = await manager.deriveSavings()
        XCTAssertNil(unknown)
    }

    func testTheBalanceIsDerivedFromTheReadersNumbers() async throws {
        let reader = FakeOnchainReader()
        reader.set(total: 5000, spendable: 4000)

        let state = try await manager(reader).deriveBalanceState()

        XCTAssertEqual(state.totalOnchainSats, 5000)
        XCTAssertEqual(reader.readingsWithOutputs, 0, "The coins are only read for a sweep")
    }

    func testABalanceThatWasNeverReadFailsAsBefore() async throws {
        do {
            _ = try await manager(FakeOnchainReader()).deriveBalanceState()
            XCTFail("A balance was derived from nothing")
        } catch {
            let error = try XCTUnwrap(error as? Bitkit.AppError)
            XCTAssertEqual(error.message, "Balance details unavailable")
            XCTAssertEqual(error.debugMessage, "LightningService.balances is nil")
        }
    }

    /// Each step is a new launch but the last, where the node answers. The total stays, and the money is on its way or there.
    func testMoneyOnItsWayShowsAfterALaunchAndTheTotalStays() async throws {
        let suite = "CoreOnchainReaderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = Bitkit.TransferStorage(defaults: defaults)
        try storage.insert(Bitkit.Transfer(id: "t", type: .forceClose, amountSats: 500, channelId: suite, createdAt: 1))
        try storage.insert(Bitkit.Transfer(id: "exit", type: .sparkExit, amountSats: 300, createdAt: 1))
        let reader = FakeOnchainReader()
        func launch() -> BalanceManager {
            BalanceManager(
                onchainReader: reader, transferService: TransferService(storage: storage, lightningService: .shared), defaults: defaults
            )
        }
        let sweep = PendingSweepBalance.broadcastAwaitingConfirmation(
            channelId: suite, latestBroadcastHeight: 1, latestSpendingTxid: txid, amountSatoshis: 500
        )
        func read(node: Bool, total: UInt64, coins: [OnchainUtxo] = []) {
            reader.reading = OnchainBalanceReading(
                node: node ? FakeOnchainReader.balances(total: 1, spendable: 1, lightning: 0, sweeps: [sweep]) : nil,
                onchain: OnchainBalance(totalSats: total, spendableSats: total), outputs: coins
            )
            reader.withOutputs = reader.reading
        }
        read(node: true, total: 5000)
        let before = try await launch().deriveBalanceState()
        XCTAssertEqual([before.totalOnchainSats, before.balanceInTransferToSavings], [5000, 800])

        read(node: false, total: 5000)
        var savings = await launch().deriveSavings()
        XCTAssertEqual(savings, .init(totalSats: 5000, spendableSats: 5000, inTransferToSavingsSats: 800))

        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: txid, vout: 0), valueSats: 500)
        read(node: false, total: 5500, coins: [coin])
        savings = await launch().deriveSavings()
        XCTAssertEqual(savings, .init(totalSats: 5000, spendableSats: 5500, inTransferToSavingsSats: 800))

        read(node: true, total: 5500, coins: [coin])
        let after = try await launch().deriveBalanceState()
        XCTAssertEqual([after.totalOnchainSats, after.balanceInTransferToSavings], [5000, 800])

        // The exit ends while the node is stopped, and its money is in the wallet
        try storage.markSettled(id: "exit", settledAt: 2)
        read(node: false, total: 5800, coins: [coin])
        savings = await launch().deriveSavings()
        XCTAssertEqual(savings, .init(totalSats: 5300, spendableSats: 5800, inTransferToSavingsSats: 500))
    }

    /// The node said last that 300 sats were on their way, and does not answer. The exit itself knows that 200 are there.
    func testExitMoneyThatArrivedIsNotCountedTwice() async throws {
        let suite = "CoreOnchainReaderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = Bitkit.TransferStorage(defaults: defaults)
        try storage.insert(Bitkit.Transfer(id: "exit", type: .sparkExit, amountSats: 300, createdAt: 1))
        let reader = FakeOnchainReader()
        reader.set(total: 5000, spendable: 5000)
        let manager = BalanceManager(
            onchainReader: reader, transferService: TransferService(storage: storage, lightningService: .shared), defaults: defaults
        )
        let before = try await manager.deriveBalanceState(exitInTransfer: ("exit", 300))
        XCTAssertEqual([before.totalOnchainSats, before.balanceInTransferToSavings], [5000, 300])

        reader.reading = OnchainBalanceReading(node: nil, onchain: OnchainBalance(totalSats: 5200, spendableSats: 5200))
        let savings = await manager.deriveSavings(exitInTransfer: ("exit", 100))
        XCTAssertEqual(savings, .init(totalSats: 5200, spendableSats: 5200, inTransferToSavingsSats: 100))
    }

    /// The app died after it settled the close and before it saved the balance again.
    func testACloseThatWasSettledIsNoLongerInTransfer() async throws {
        let suite = "CoreOnchainReaderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = Bitkit.TransferStorage(defaults: defaults)
        try storage.insert(Bitkit.Transfer(id: "t", type: .forceClose, amountSats: 500, channelId: suite, createdAt: 1))
        let reader = FakeOnchainReader()
        let sweep = PendingSweepBalance.broadcastAwaitingConfirmation(
            channelId: suite, latestBroadcastHeight: 1, latestSpendingTxid: txid, amountSatoshis: 500
        )
        reader.set(total: 5000, spendable: 5000, sweeps: [sweep])
        reader.withOutputs = reader.reading
        let manager = BalanceManager(
            onchainReader: reader, transferService: TransferService(storage: storage, lightningService: .shared), defaults: defaults
        )
        let state = try await manager.deriveBalanceState()
        XCTAssertEqual(state.balanceInTransferToSavings, 500)

        try storage.markSettled(id: "t", settledAt: 2)
        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: txid, vout: 0), valueSats: 500)
        let onchain = OnchainBalance(totalSats: 5500, spendableSats: 5500)
        reader.reading = OnchainBalanceReading(node: nil, onchain: onchain, outputs: [coin])
        reader.withOutputs = reader.reading
        let savings = await manager.deriveSavings()
        XCTAssertEqual(savings, .init(totalSats: 5500, spendableSats: 5500, inTransferToSavingsSats: 0))
    }

    /// A withdrawal, a deposit and an exit, each while the node does not answer in this launch. Then it answers.
    func testMoneyBetweenSparkAndSavingsCountsOnceWhileTheNodeIsDown() async throws {
        snapshotAppDefaultsDomain()
        SavedOnchainDisplay.clear()
        let reader = FakeOnchainReader()
        func read(savings: UInt64, node: Bool) {
            reader.reading = OnchainBalanceReading(
                node: node ? FakeOnchainReader.balances(total: 1, spendable: 1, lightning: 700) : nil,
                onchain: OnchainBalance(totalSats: savings, spendableSats: savings)
            )
        }
        let storage = Bitkit.TransferStorage.shared
        let node = BalanceManager(onchainReader: reader, transferService: TransferService(storage: storage, lightningService: .shared))
        read(savings: 5000, node: true)
        // The last launch
        _ = try await node.deriveBalanceState()

        let wallet = WalletViewModel.reading(from: reader)
        func publish(savings: UInt64, spark: UInt64, deposit: UInt64 = 0) async {
            read(savings: savings, node: false)
            wallet.sparkSpending = { .init(sats: spark, toSpendingSats: deposit) }
            await wallet.publishSavings()
        }
        func numbers() -> [Int] {
            [wallet.totalOnchainSats, wallet.totalLightningSats, wallet.balanceInTransferToSavings, wallet.balanceInTransferToSpending]
        }
        await publish(savings: 5000, spark: 3000)
        XCTAssertEqual(numbers(), [5000, 3700, 0, 0])
        await publish(savings: 6000, spark: 2000)
        XCTAssertEqual(numbers(), [6000, 2700, 0, 0], "withdrawal")
        await publish(savings: 4500, spark: 2000, deposit: 1500)
        XCTAssertEqual(numbers(), [4500, 2700, 0, 1500], "deposit")
        try storage.insert(Bitkit.Transfer(id: "exit", type: .sparkExit, amountSats: 2000, createdAt: 1))
        await publish(savings: 4500, spark: 0, deposit: 1500)
        XCTAssertEqual(numbers(), [4500, 700, 2000, 1500], "exit")
        XCTAssertEqual(wallet.totalBalanceSats, 8700)

        read(savings: 4500, node: true)
        let state = try await node.deriveBalanceState()
        XCTAssertEqual(
            [state.totalOnchainSats, state.totalLightningSats, state.balanceInTransferToSavings, state.balanceInTransferToSpending],
            [4500, 700, 2000, 0], "The same with the node, Spark's parts aside"
        )
        await publish(savings: 4500, spark: 0, deposit: 1500)
        XCTAssertEqual(wallet.totalBalanceSats, 8700)
    }

    func testSpendingFollowsSparkOnceItWasRead() async {
        snapshotAppDefaultsDomain()
        SavedOnchainDisplay.clear()
        let reader = FakeOnchainReader()
        let wallet = WalletViewModel.reading(from: reader)
        let onchain = OnchainBalance(totalSats: 5000, spendableSats: 5000)
        reader.reading = OnchainBalanceReading(node: nil, onchain: onchain)
        // From the version before, which saved one number
        wallet.totalLightningSats = 3700
        wallet.sparkSpending = { nil }
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalLightningSats, 3700, "Spark was not read yet")
        wallet.sparkSpending = { .init(sats: 3000, toSpendingSats: 0) }
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalLightningSats, 3700)
        wallet.sparkSpending = { .init(sats: 2000, toSpendingSats: 0) }
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalLightningSats, 2700)

        // Savings cannot be read
        reader.reading = nil
        wallet.sparkSpending = { .init(sats: 1000, toSpendingSats: 0) }
        let isPublished = await wallet.publishSavings()
        XCTAssertFalse(isPublished)
        XCTAssertEqual([wallet.totalLightningSats, wallet.totalBalanceSats], [1700, 6700])
    }

    /// Spending is 3700: 700 in channels and 3000 on Spark. The node and Spark answer in any order, or not at all.
    func testSpendingKeepsThePartOfWhoeverHasNotAnswered() async {
        snapshotAppDefaultsDomain()
        SavedOnchainDisplay.clear()
        let reader = FakeOnchainReader()
        let onchain = OnchainBalance(totalSats: 5000, spendableSats: 5000)
        func nodeAnswers(_ sats: UInt64?) {
            let node = sats.map { FakeOnchainReader.balances(total: 1, spendable: 1, lightning: $0) }
            reader.reading = OnchainBalanceReading(node: node, onchain: onchain)
        }
        func launch() -> WalletViewModel {
            let wallet = WalletViewModel.reading(from: reader)
            wallet.sparkSpending = { nil }
            wallet.sparkSatsOutsideExit = { nil }
            wallet.hasSpark = { true }
            return wallet
        }
        var wallet = launch()
        nodeAnswers(700)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalLightningSats, 700, "A wallet without Spark")
        XCTAssertNil(BalanceManager.savedSparkSpending())
        wallet.sparkSpending = { .init(sats: 3000, toSpendingSats: 50) }
        await wallet.updateBalanceState()
        XCTAssertEqual([wallet.totalLightningSats, wallet.balanceInTransferToSpending, wallet.totalBalanceSats], [3700, 50, 8750])

        // The node first, and Spark cannot connect. The next launch is the same
        for _ in 1 ... 2 {
            wallet = launch()
            nodeAnswers(600)
            await wallet.updateBalanceState()
            XCTAssertEqual([wallet.totalLightningSats, wallet.balanceInTransferToSpending, wallet.totalBalanceSats], [3600, 50, 8650])
        }
        // An exit that began after the last save takes all but 400
        wallet.sparkSatsOutsideExit = { 400 }
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalLightningSats, 1000)

        // Spark first
        wallet = launch()
        nodeAnswers(nil)
        wallet.sparkSpending = { .init(sats: 2000, toSpendingSats: 0) }
        await wallet.publishSavings()
        XCTAssertEqual(wallet.totalLightningSats, 2600)
        // An answer of 0 is one
        wallet.sparkSpending = { .init(sats: 0, toSpendingSats: 0) }
        await wallet.publishSavings()
        wallet = launch()
        nodeAnswers(600)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalLightningSats, 600)

        BalanceManager.saveSparkSpending(.init(sats: 9, toSpendingSats: 9))
        SavedOnchainDisplay.clear()
        XCTAssertNil(BalanceManager.savedSparkSpending())
        wallet = launch()
        nodeAnswers(100)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalLightningSats, 100, "Another wallet")
    }

    /// The app died after a funding was broadcast and before the next balance. Spark is not read yet.
    func testADepositSentBeforeADeathCountsOnceBeforeSparkIsRead() async {
        snapshotAppDefaultsDomain()
        SavedOnchainDisplay.clear()
        let reader = FakeOnchainReader()
        reader.reading = OnchainBalanceReading(
            node: FakeOnchainReader.balances(total: 1, spendable: 1, lightning: 700), onchain: OnchainBalance(totalSats: 5000, spendableSats: 5000)
        )
        BalanceManager.saveSparkSpending(.init(sats: 3000, toSpendingSats: 50))
        for (pending, shown) in [(UInt64(1500), 1500), (50, 50), (0, 50)] {
            let wallet = WalletViewModel.reading(from: reader)
            wallet.sparkSpending = { nil }
            wallet.sparkSatsOutsideExit = { nil }
            wallet.hasSpark = { true }
            wallet.pendingSparkDepositSats = { pending }
            await wallet.updateBalanceState()
            XCTAssertEqual([wallet.totalLightningSats, wallet.balanceInTransferToSpending], [3700, shown])
        }
    }

    /// The version before saved 3700 as one number. Spark received 500 before it was read again.
    func testTheSplitOfTheOldNumberIsNeverSaved() async {
        for isSparkFirst in [true, false] {
            snapshotAppDefaultsDomain()
            SavedOnchainDisplay.clear()
            let reader = FakeOnchainReader()
            let onchain = OnchainBalance(totalSats: 5000, spendableSats: 5000)
            let nodeAnswer = OnchainBalanceReading(
                node: FakeOnchainReader.balances(total: 1, spendable: 1, lightning: 700), onchain: onchain
            )
            let wallet = WalletViewModel.reading(from: reader)
            wallet.sparkSpending = { nil }
            wallet.sparkSatsOutsideExit = { nil }
            wallet.hasSpark = { true }
            wallet.totalLightningSats = 3700
            let saved = BalanceManager(onchainReader: reader, transferService: TransferService(lightningService: .shared))
            if isSparkFirst {
                reader.reading = OnchainBalanceReading(node: nil, onchain: onchain)
                wallet.sparkSpending = { .init(sats: 3500, toSpendingSats: 0) }
                await wallet.publishSavings()
                XCTAssertEqual(wallet.totalLightningSats, 3700)
                XCTAssertNil(saved.savedNodeSpending)
                reader.reading = nodeAnswer
            } else {
                reader.reading = nodeAnswer
                await wallet.updateBalanceState()
                XCTAssertEqual(wallet.totalLightningSats, 3700)
                XCTAssertNil(BalanceManager.savedSparkSpending())
                wallet.sparkSpending = { .init(sats: 3500, toSpendingSats: 0) }
            }
            await wallet.updateBalanceState()
            XCTAssertEqual(wallet.totalLightningSats, 4200)
            XCTAssertEqual(saved.savedNodeSpending, .init(sats: 700, toSpendingSats: 0))
        }
    }

    /// The version before showed 700 in a channel that closed since.
    func testAClosedChannelIsNotTakenForSparkWithoutSpark() async {
        for hasSpark in [true, false] {
            snapshotAppDefaultsDomain()
            SavedOnchainDisplay.clear()
            let reader = FakeOnchainReader()
            reader.reading = OnchainBalanceReading(
                node: FakeOnchainReader.balances(total: 1, spendable: 1, lightning: 0),
                onchain: OnchainBalance(totalSats: 5000, spendableSats: 5000)
            )
            let wallet = WalletViewModel.reading(from: reader)
            wallet.sparkSpending = { nil }
            wallet.sparkSatsOutsideExit = { nil }
            wallet.hasSpark = { hasSpark }
            wallet.totalLightningSats = 700
            await wallet.updateBalanceState()
            XCTAssertEqual(wallet.totalLightningSats, hasSpark ? 700 : 0)
            XCTAssertNil(BalanceManager.savedSparkSpending())
        }
    }

    /// The version before saved no parts of the number. The open transfers know them.
    func testMoneyOnItsWayShowsAfterTheUpdate() async throws {
        let suite = "CoreOnchainReaderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = Bitkit.TransferStorage(defaults: defaults)
        let shares = [txid: Bitkit.SweepShare(channelSats: 500, totalSats: 500)]
        try storage.insert(Bitkit.Transfer(id: "t", type: .forceClose, amountSats: 500, channelId: suite, createdAt: 1, sweepShares: shares))
        let reader = FakeOnchainReader()
        let onchain = OnchainBalance(totalSats: 5500, spendableSats: 5500)
        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: txid, vout: 0), valueSats: 500)
        reader.reading = OnchainBalanceReading(node: nil, onchain: onchain)
        reader.withOutputs = OnchainBalanceReading(node: nil, onchain: onchain, outputs: [coin])
        let manager = BalanceManager(
            onchainReader: reader, transferService: TransferService(storage: storage, lightningService: .shared), defaults: defaults
        )
        let savings = await manager.deriveSavings()
        XCTAssertEqual(savings, .init(totalSats: 5000, spendableSats: 5500, inTransferToSavingsSats: 500))
        BalanceManager.clearInTransfer(defaults: defaults)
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

    /// In whatever order bitkit-core finds the sweeps, the node reports them again and the node stops: each is counted
    /// once, in transfer or in Savings.
    func testSavingsAndTransferNeverCountASweepTwiceOrDropIt() async throws {
        var random = EventGenerator(seed: 248)
        for round in 0 ..< 60 {
            let suite = "CoreOnchainReaderTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let storage = Bitkit.TransferStorage(defaults: defaults)
            let reader = FakeOnchainReader()
            let manager = BalanceManager(
                onchainReader: reader,
                transferService: TransferService(storage: storage, lightningService: .shared),
                defaults: defaults
            )
            var sweeps: [PendingSweepBalance] = []
            var coins: [OnchainUtxo] = []
            var expected: UInt64 = 10000
            for index in 0 ..< Int.random(in: 1 ... 3, using: &random) {
                let (channel, sats) = ("\(suite)-\(index)", UInt64.random(in: 400 ... 5000, using: &random))
                let sweepTxid = String(repeating: String(index + 1), count: 64)
                try storage.insert(Bitkit.Transfer(id: channel, type: .forceClose, amountSats: sats, channelId: channel, createdAt: 1))
                sweeps.append(.broadcastAwaitingConfirmation(
                    channelId: channel, latestBroadcastHeight: 1, latestSpendingTxid: sweepTxid, amountSatoshis: sats
                ))
                coins.append(OnchainUtxo(ldk: SpendableUtxo(outpoint: OutPoint(txid: sweepTxid, vout: 0), valueSats: sats)))
                expected += sats
            }
            var held: [OnchainUtxo] = []
            // The node reported the closes once, before the wallet found any sweep
            for step in 0 ..< 8 {
                if step > 0, let coin = coins.randomElement(using: &random), !held.contains(coin) {
                    held.append(coin)
                }
                let total = held.reduce(10000) { $0 + $1.valueSats }
                let isNodeRunning = step == 0 || Bool.random(using: &random)
                let onchain = OnchainBalance(totalSats: total, spendableSats: total)
                reader.reading = OnchainBalanceReading(
                    node: isNodeRunning ? FakeOnchainReader.balances(total: 1, spendable: 1, lightning: 0, sweeps: sweeps) : nil, onchain: onchain
                )
                reader.withOutputs = OnchainBalanceReading(node: reader.reading?.node, onchain: onchain, outputs: held)
                let savings: UInt64
                let toSavings: UInt64
                if isNodeRunning {
                    let state = try await manager.deriveBalanceState()
                    (savings, toSavings) = (state.totalOnchainSats, state.balanceInTransferToSavings)
                } else {
                    let derived = await manager.deriveSavings()
                    let state = try XCTUnwrap(derived)
                    (savings, toSavings) = (state.totalSats, state.inTransferToSavingsSats)
                }
                XCTAssertEqual(savings + toSavings, expected, "round \(round), step \(step), node running: \(isNodeRunning)")
            }
        }
    }

    func testWithASweepTheReadingWithCoinsReplacesTheFirstOne() async throws {
        let sweep = PendingSweepBalance.broadcastAwaitingConfirmation(
            channelId: "channel", latestBroadcastHeight: 1, latestSpendingTxid: txid, amountSatoshis: 500
        )
        let reader = FakeOnchainReader()
        reader.set(total: 5000, spendable: 4000, sweeps: [sweep])
        reader.withOutputs = FakeOnchainReader.reading(total: 5400, spendable: 4400, sweeps: [sweep])

        var state = try await manager(reader).deriveBalanceState()
        XCTAssertEqual(state.totalOnchainSats, 5400)
        XCTAssertEqual(reader.readingsWithOutputs, 1)

        // The node stopped between the two readings: its first answer stays
        reader.withOutputs = OnchainBalanceReading(node: nil, onchain: reader.withOutputs?.onchain)
        state = try await manager(reader).deriveBalanceState()
        XCTAssertEqual(state.totalOnchainSats, 5400)
        // Without the coins the first number may count the sweep twice
        reader.withOutputs = nil
        do {
            _ = try await manager(reader).deriveBalanceState(shownSavingsSats: 777)
            XCTFail("A balance was derived from numbers of two moments")
        } catch {
            XCTAssertTrue(error is OnchainBalanceNotSteady, "\(error)")
        }
        // A wallet that cannot be read at all holds up nothing of the node
        reader.reading = OnchainBalanceReading(node: reader.reading?.node, onchain: nil)
        state = try await manager(reader).deriveBalanceState(shownSavingsSats: 777)
        XCTAssertEqual(state.totalOnchainSats, 777)
    }

    /// The balance changed at every try. All numbers stay as they were, and the next refresh brings the new ones.
    func testNoSteadyReadingLeavesAllNumbersAsTheyWere() async {
        snapshotAppDefaultsDomain()
        SavedOnchainDisplay.clear()
        let sweep = PendingSweepBalance.broadcastAwaitingConfirmation(
            channelId: "channel", latestBroadcastHeight: 1, latestSpendingTxid: txid, amountSatoshis: 500
        )
        func read(_ sats: UInt64, lightning: UInt64) -> OnchainBalanceReading {
            OnchainBalanceReading(
                node: FakeOnchainReader.balances(total: 1, spendable: 1, lightning: lightning, sweeps: [sweep]),
                onchain: OnchainBalance(totalSats: sats, spendableSats: sats)
            )
        }
        let reader = FakeOnchainReader()
        let wallet = WalletViewModel.reading(from: reader)
        wallet.sparkSpending = { .init(sats: 0, toSpendingSats: 0) }
        func numbers() -> [Int] {
            [wallet.totalOnchainSats, wallet.totalLightningSats, wallet.balanceInTransferToSavings, wallet.totalBalanceSats]
        }
        reader.reading = read(5000, lightning: 700)
        reader.withOutputs = reader.reading
        await wallet.updateBalanceState()
        let before = numbers()
        XCTAssertEqual(before, [5000, 700, 0, 5700])

        reader.reading = read(5000, lightning: 200)
        reader.withOutputs = nil
        await wallet.updateBalanceState()
        XCTAssertEqual(numbers(), before)

        reader.withOutputs = reader.reading
        await wallet.updateBalanceState()
        XCTAssertEqual(numbers(), [5000, 200, 0, 5200])
    }

    /// A stopped node says nothing of its sweeps, and the saved ones are known all the same.
    func testTheSweepsOnRecordNeedNoNode() {
        let transfer = Bitkit.Transfer(
            id: "t", type: .forceClose, amountSats: 500, channelId: "saved-channel", createdAt: 1,
            sweepShares: [txid: Bitkit.SweepShare(channelSats: 500, totalSats: 500)]
        )
        XCTAssertEqual(BalanceManager.sweepChannels(transfers: [transfer], pendingSweeps: []), [txid: "saved-channel"])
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

        reader.reading = nil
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
            onchainReader: reader, transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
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
    var outputs = [OnchainUtxo(ldk: SpendableUtxo(outpoint: OutPoint(txid: "ab", vout: 1), valueSats: 4000))]
    /// Nil when the list cannot be read.
    var listed: [String: UInt32]? = [:]
    private(set) var outputReads = 0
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

    func spendableOutputs() async throws -> [OnchainUtxo] {
        try checkOpen()
        outputReads += 1
        return outputs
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
    var reading: OnchainBalanceReading?
    var withOutputs: OnchainBalanceReading?
    var syncTime: UInt64?
    var txids: Set<String>?
    var heights: [String: UInt32] = [:]
    private(set) var readingsWithOutputs = 0

    func set(total: UInt64, spendable: UInt64, sweeps: [PendingSweepBalance] = []) {
        reading = Self.reading(total: total, spendable: spendable, sweeps: sweeps)
    }

    /// The node's own on-chain numbers are other ones, so that a reader of them is found out.
    static func reading(total: UInt64, spendable: UInt64, sweeps: [PendingSweepBalance] = []) -> OnchainBalanceReading {
        OnchainBalanceReading(
            node: balances(total: 1, spendable: 1, lightning: 0, sweeps: sweeps),
            onchain: OnchainBalance(totalSats: total, spendableSats: spendable)
        )
    }

    static func balances(total: UInt64, spendable: UInt64, lightning: UInt64, sweeps: [PendingSweepBalance] = []) -> BalanceDetails {
        BalanceDetails(
            totalOnchainBalanceSats: total, spendableOnchainBalanceSats: spendable, totalAnchorChannelsReserveSats: 0,
            totalLightningBalanceSats: lightning, lightningBalances: [], pendingBalancesFromChannelClosures: sweeps
        )
    }

    static func status(lastOnchainSync: UInt64?, isRunning: Bool = false) -> NodeStatus {
        NodeStatus(
            isRunning: isRunning, currentBestBlock: BestBlock(blockHash: String(repeating: "0", count: 64), height: 0),
            latestLightningWalletSyncTimestamp: nil, latestOnchainWalletSyncTimestamp: lastOnchainSync,
            latestFeeRateCacheUpdateTimestamp: nil, latestRgsSnapshotTimestamp: nil, latestPathfindingScoresSyncTimestamp: nil,
            latestNodeAnnouncementBroadcastTimestamp: nil, latestChannelMonitorArchivalHeight: nil
        )
    }

    @MainActor var lastBalance: OnchainBalance? {
        reading?.onchain
    }

    @MainActor var lastSyncTime: UInt64? {
        syncTime
    }

    let allAccountsSyncedHeight: UInt32? = nil
    let ownAccountsSyncedHeight: UInt32? = nil

    /// Runs after the numbers were read and before they are answered.
    var afterReading: (@MainActor () async -> Void)?

    func balanceReading() async -> OnchainBalanceReading? {
        let answer = reading
        await afterReading?()
        return answer
    }

    func balanceReadingWithOutputs() async -> OnchainBalanceReading? {
        readingsWithOutputs += 1
        return withOutputs
    }

    func walletTxids() async -> Set<String>? {
        txids
    }

    func confirmationHeights(txids: [String]) async -> [String: UInt32]? {
        heights.filter { txids.contains($0.key) }
    }

    func transactionDetails(txid _: String, walletIndex _: Int) async -> BitkitCore.TransactionDetails? {
        nil
    }
}
