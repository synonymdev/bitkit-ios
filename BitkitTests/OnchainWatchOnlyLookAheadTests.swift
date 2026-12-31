@testable import Bitkit
import BitkitCore
import XCTest

/// Whoever hands out the addresses of a watch-only account can leave many of them unpaid in a row. The wallet keeps
/// enough of them revealed to find the next payment.
final class OnchainWatchOnlyLookAheadTests: XCTestCase {
    private var directory: URL!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var service: OnchainWalletService!
    private var wallet: FakeOnchainWallet!
    private let paid = PaidAddresses()

    private let account = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-ahead-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        let log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        settings.addAccount(index: 1)
        floorStore = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") })
        var environment = settings.seam
        let paid = paid
        environment.transactionDetails = { paid.details($0) }
        service = OnchainWalletService(core: core.seam, environment: environment, floorStore: floorStore, createdMark: settings.createdMark)
        wallet = core.willOpen()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func openScanned() async throws {
        _ = try await service.open(walletIndex: 0)
        try await service.syncAndScan()
        XCTAssertEqual(try record().floorOf(account), 999)
        XCTAssertFalse(try record().isScanOwed(account))
    }

    private func pay(_ index: UInt32, account accountIndex: UInt32 = 1) {
        let txid = "\(accountIndex)-\(index)"
        paid.pay(txid, "nativeSegwit/\(accountIndex)/\(index)")
        wallet.listedTxids.append(txid)
    }

    private func record() throws -> OnchainWalletFloors {
        try XCTUnwrap(floorStore.load(walletIndex: 0))
    }

    private func reveals() -> [String] {
        wallet.calls.filter { $0.hasPrefix("reveal nativeSegwit/1 to") }
    }

    func testAPaymentPastManyUnpaidAddressesIsStillAskedFor() async throws {
        try await openScanned()
        pay(999)
        try await service.extendWatchOnlyLookAhead()
        // 501 unpaid ones in a row above it end at 1500
        XCTAssertEqual(try record().floorOf(account), 1998)
        XCTAssertEqual(reveals().last, "reveal nativeSegwit/1 to 1998")
    }

    func testTheRaiseOwesASyncAndNoScan() async throws {
        try await openScanned()
        let scans = wallet.calls.filter { $0.hasPrefix("fullScan") }
        pay(600)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(try record().syncOwed, [account.floorKey])
        XCTAssertFalse(try record().isScanOwed(account))
        do {
            _ = try await service.newAddress(account: account)
            XCTFail("an address was handed out before the sync")
        } catch is OnchainWalletScanOwed {}
        try await service.syncAndScan()
        XCTAssertEqual(try record().syncOwed, [])
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, scans)
        let address = try await service.newAddress(account: account)
        XCTAssertEqual(address.index, 1600)
    }

    func testItRisesInStepsAndNotAtEachPayment() async throws {
        try await openScanned()
        let before = reveals().count
        for index in [0, 1, 200, 499] as [UInt32] {
            pay(index)
            try await service.extendWatchOnlyLookAhead()
        }
        XCTAssertEqual(reveals().count, before, "500 are left above index 499")
        pay(500)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(try record().floorOf(account), 1499)
        try await service.extendWatchOnlyLookAhead()
        pay(501)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(reveals().count, before + 1)
    }

    func testTheAddressesAreDerivedAgainOnlyWhenTheFloorMoved() async throws {
        func derivations() -> Int {
            wallet.calls.filter { $0.hasPrefix("addresses") }.count
        }
        try await openScanned()
        let before = derivations()
        pay(3)
        for _ in 0 ..< 3 {
            try await service.extendWatchOnlyLookAhead()
        }
        pay(5, account: 0)
        pay(4)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(derivations(), before + 1)
        // A payment the first look did not have is seen, and the raise calls for a new look
        pay(700)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(try record().floorOf(account), 1699)
        XCTAssertEqual(derivations(), before + 1)
        try await service.extendWatchOnlyLookAhead()
        pay(1300)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(derivations(), before + 2)
        XCTAssertEqual(try record().floorOf(account), 2299)
    }

    func testItStopsAtTheRevealLimit() async throws {
        try floorStore.seed(
            floors: [account: 99900], scanned: [OnchainAccount(addressType: .nativeSegwit), account]
        )
        core.storeExists = true
        _ = try await service.open(walletIndex: 0)
        try await service.sync()
        pay(99890)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(try record().floorOf(account), 100_000)
        let count = reveals().count
        pay(99999)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(try record().floorOf(account), 100_000)
        XCTAssertEqual(reveals().count, count)
    }

    func testAnAccountThatOwesItsScanStaysAsItIs() async throws {
        _ = try await service.open(walletIndex: 0)
        let count = reveals().count
        let floor = try record().floorOf(account)
        pay(900)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(try record().floorOf(account), floor)
        XCTAssertTrue(try record().isScanOwed(account))
        XCTAssertEqual(reveals().count, count)
    }

    func testPaymentsToOtherAccountsRaiseNothing() async throws {
        try await openScanned()
        let floors = try record().floors
        pay(900, account: 0)
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(try record().floors, floors)
    }

    func testEachTransactionIsReadOnceAndAMissingOneAgain() async throws {
        try await openScanned()
        pay(10)
        wallet.listedTxids.append("late")
        try await service.extendWatchOnlyLookAhead()
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(paid.reads.filter { $0 == "1-10" }.count, 1)
        XCTAssertEqual(paid.reads.filter { $0 == "late" }.count, 2)
        paid.pay("late", "nativeSegwit/1/700")
        try await service.extendWatchOnlyLookAhead()
        XCTAssertEqual(try record().floorOf(account), 1699)
    }
}

final class PaidAddresses: @unchecked Sendable {
    private let lock = NSLock()
    private var addresses: [String: String] = [:]
    private var readTxids: [String] = []

    var reads: [String] {
        lock.withLock { readTxids }
    }

    func pay(_ txid: String, _ address: String) {
        lock.withLock { addresses[txid] = address }
    }

    func forget(_ txid: String) {
        lock.withLock { addresses[txid] = nil }
    }

    func details(_ txid: String) -> BitkitCore.TransactionDetails? {
        lock.withLock {
            readTxids.append(txid)
            return addresses[txid].map {
                BitkitCore.TransactionDetails(
                    walletId: Bitkit.WalletScope.default, txId: txid, amountSats: 0, inputs: [],
                    outputs: [TxOutput(scriptpubkey: "", scriptpubkeyType: nil, scriptpubkeyAddress: $0, value: 0, n: 0)]
                )
            }
        }
    }
}
