@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

/// The numbers the app reads of the on-chain wallet without a call to it, and the reading the balance is derived from.
@MainActor
final class LdkOnchainReaderTests: XCTestCase {
    private let txid = String(repeating: "ab", count: 32)

    private func setCaches(balances: BalanceDetails?, lastSync: UInt64?) {
        let service = Bitkit.LightningService.shared
        let (oldBalances, oldStatus) = (service.balances, service.status)
        addTeardownBlock { @MainActor in
            service.setCachedBalancesForTesting(oldBalances)
            service.setCachedStatusForTesting(oldStatus)
        }
        service.setCachedBalancesForTesting(balances)
        service.setCachedStatusForTesting(lastSync.map { FakeOnchainReader.status(lastOnchainSync: $0) })
    }

    // MARK: - ldk-node's side

    func testTheNumbersAreTheOnesTheNodeServiceKeeps() async throws {
        let reader = OnchainWallets.reading
        setCaches(balances: FakeOnchainReader.balances(total: 5000, spendable: 4000, lightning: 300), lastSync: 1_790_000_000)

        XCTAssertEqual(reader.lastBalance, OnchainBalance(totalSats: 5000, spendableSats: 4000))
        XCTAssertEqual(reader.lastSyncTime, 1_790_000_000)
        let read = await reader.balanceReading()
        let reading = try XCTUnwrap(read)
        XCTAssertEqual(reading.onchain, OnchainBalance(totalSats: 5000, spendableSats: 4000))
        XCTAssertEqual(reading.node?.totalLightningBalanceSats, 300)
        XCTAssertEqual(reading.outputs, [])
    }

    func testNothingIsKnownBeforeTheFirstRead() async throws {
        try XCTSkipIf(Bitkit.LightningService.shared.hasNode, "The host app built a node")
        setCaches(balances: nil, lastSync: nil)
        let reader = OnchainWallets.reading

        XCTAssertNil(reader.lastBalance)
        XCTAssertNil(reader.lastSyncTime)
        let reading = await reader.balanceReading()
        XCTAssertNil(reading)
        let withOutputs = await reader.balanceReadingWithOutputs()
        XCTAssertNil(withOutputs)
        let details = await reader.transactionDetails(txid: txid, walletIndex: 0)
        XCTAssertNil(details)
    }

    func testSyncedHeightsAreTheNodeServicesOwn() {
        let service = Bitkit.LightningService.shared
        addTeardownBlock { service.resetOnchainSyncs() }
        service.resetOnchainSyncs()
        let reader = OnchainWallets.reading
        XCTAssertNil(reader.ownAccountsSyncedHeight)
        XCTAssertNil(reader.allAccountsSyncedHeight)

        // The wallet's own accounts synced, the accounts beside them not yet
        service.recordOnchainSync(.onchainWallet, height: 900, hasAdditionalWallets: true)
        XCTAssertEqual(reader.ownAccountsSyncedHeight, 900)
        XCTAssertNil(reader.allAccountsSyncedHeight)
        service.resetOnchainSyncs()
        service.recordOnchainSync(.onchainWallet, height: 901, hasAdditionalWallets: false)
        XCTAssertEqual(reader.allAccountsSyncedHeight, 901)
    }

    // MARK: - The wallet's transactions

    private func payment(_ kind: LDKNode.PaymentKind) -> LDKNode.PaymentDetails {
        .init(id: "id", kind: kind, amountMsat: 1000, feePaidMsat: nil, direction: .inbound, status: .pending, latestUpdateTimestamp: 0)
    }

    private func listing(_ payments: [LDKNode.PaymentDetails]?) -> LdkOnchainReader {
        LdkOnchainReader(lightning: Bitkit.LightningService.shared, listPayments: { payments })
    }

    func testTheWalletsTransactionsAreTheNodesOnchainPayments() async {
        let reader = listing([
            payment(.onchain(txid: "ABCD", status: .unconfirmed)),
            payment(.onchain(txid: "ef01", status: .confirmed(blockHash: "hash", height: 900, timestamp: 1))),
            payment(.spontaneous(hash: "beef", preimage: nil)),
        ])

        let txids = await reader.walletTxids()
        XCTAssertEqual(txids, ["abcd", "ef01"])
        let heights = await reader.confirmationHeights(txids: ["abcd", "EF01", "beef"])
        XCTAssertEqual(heights, ["abcd": 0, "EF01": 900], "By the asked spelling, without what is no on-chain payment")
    }

    func testAListThatCannotBeReadIsNotAnEmptyOne() async {
        let unreadable = await listing(nil).walletTxids()
        XCTAssertNil(unreadable)
        let heights = await listing(nil).confirmationHeights(txids: ["abcd"])
        XCTAssertNil(heights)
        let empty = await listing([]).walletTxids()
        XCTAssertEqual(empty, [])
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

    func testTheWalletsListIsReadOnceForAllDepositsAndNotWithoutOne() async {
        var reads = 0
        let payments = [
            payment(.onchain(txid: "first", status: .unconfirmed)),
            payment(.onchain(txid: "second", status: .confirmed(blockHash: "hash", height: 900, timestamp: 1))),
        ]
        let reader = LdkOnchainReader(lightning: Bitkit.LightningService.shared, listPayments: {
            reads += 1
            return payments
        })

        let three = await SparkManager.onchainConfirmations(txids: ["first", "second", "third"], tip: 901, reader: reader)
        XCTAssertEqual(three, ["first": 0, "second": 2])
        XCTAssertEqual(reads, 1)
        let none = await SparkManager.onchainConfirmations(txids: [], tip: 901, reader: reader)
        XCTAssertEqual(none, [:])
        XCTAssertEqual(reads, 1)
    }

    // MARK: - Transaction details

    func testTheAppGivesActivitiesTheWalletsDetailsAtLaunch() {
        XCTAssertNotNil(Bitkit.ActivityService.walletTransactionDetails)
    }

    func testDetailsThatAreNotStoredAreAskedOfTheWallet() async throws {
        let old = Bitkit.ActivityService.walletTransactionDetails
        addTeardownBlock { Bitkit.ActivityService.walletTransactionDetails = old }
        let unknown = String(repeating: "5a", count: 32)
        let expected = BitkitCore.TransactionDetails(walletId: WalletScope.default, txId: unknown, amountSats: 5, inputs: [], outputs: [])
        Bitkit.ActivityService.walletTransactionDetails = { txid, walletIndex in
            txid == unknown && walletIndex == 0 ? expected : nil
        }

        let details = try await Bitkit.ActivityService(coreService: .shared).getTransactionDetails(txid: unknown)

        XCTAssertEqual(details, expected)
    }

    // MARK: - The balance derived from a reading

    private func manager(_ reader: FakeOnchainReader) throws -> BalanceManager {
        let suite = "LdkOnchainReaderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return BalanceManager(
            onchainReader: reader,
            transferService: TransferService(storage: Bitkit.TransferStorage(defaults: defaults), lightningService: .shared)
        )
    }

    /// ldk-node gives both halves or none. The bitkit-core wallet and the node are read apart.
    func testABalanceNeedsBothHalvesOfTheReading() async throws {
        let whole = FakeOnchainReader.reading(total: 5000, spendable: 4000)
        let reader = FakeOnchainReader()
        for half in [OnchainBalanceReading(node: whole.node, onchain: nil), OnchainBalanceReading(node: nil, onchain: whole.onchain)] {
            reader.reading = half
            do {
                _ = try await manager(reader).deriveBalanceState()
                XCTFail("A balance was derived from one half")
            } catch {
                XCTAssertEqual((error as? Bitkit.AppError)?.message, "Balance details unavailable")
            }
        }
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

        // Only a half can be read now: the first reading stays
        reader.withOutputs = OnchainBalanceReading(node: nil, onchain: reader.withOutputs?.onchain)
        state = try await manager(reader).deriveBalanceState()
        XCTAssertEqual(state.totalOnchainSats, 5000)
        // The coins cannot be read now
        reader.withOutputs = nil
        state = try await manager(reader).deriveBalanceState()
        XCTAssertEqual(state.totalOnchainSats, 5000)
    }

    // MARK: - The wallet view model

    func testANumberThatCannotBeReadLeavesTheLastOne() {
        snapshotAppDefaultsDomain()
        let reader = FakeOnchainReader()
        reader.set(total: 5000, spendable: 4000)
        let wallet = WalletViewModel.reading(from: reader)
        wallet.syncState()
        XCTAssertEqual(wallet.spendableOnchainBalanceSats, 4000)

        reader.reading = nil
        wallet.syncState()
        XCTAssertEqual(wallet.spendableOnchainBalanceSats, 4000)
    }

    func testSavingsHistoryFollowsTheLastSyncTakenWithTheNodesStatus() {
        snapshotAppDefaultsDomain()
        let reader = FakeOnchainReader()
        let wallet = WalletViewModel.reading(from: reader)
        wallet.nodeLifecycleState = .running
        wallet.syncState()
        XCTAssertFalse(wallet.hasSavingsHistory)

        reader.syncTime = 1_790_000_000
        XCTAssertFalse(wallet.hasSavingsHistory, "Published with the node's status, not in between")
        wallet.syncState()
        XCTAssertTrue(wallet.hasSavingsHistory)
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
    static func reading(from reader: any OnchainReader) -> WalletViewModel {
        WalletViewModel(
            onchainReader: reader, transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager()
        )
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

    static func status(lastOnchainSync: UInt64?) -> NodeStatus {
        NodeStatus(
            isRunning: false, currentBestBlock: BestBlock(blockHash: String(repeating: "0", count: 64), height: 0),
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

    func balanceReading() async -> OnchainBalanceReading? {
        reading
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
