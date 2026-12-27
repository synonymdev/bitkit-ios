@testable import Bitkit
import BitkitCore
import XCTest

/// Receive indexes that are reserved for contacts, here or by another device on the wallet: the wallet gives none of
/// them to anybody else, whoever asks.
final class OnchainReservedIndexTests: XCTestCase {
    private var directory: URL!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var service: OnchainWalletService!

    private let nativeSegwit = OnchainAccount(addressType: .nativeSegwit)
    private let taproot = OnchainAccount(addressType: .taproot)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-reserved-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        let log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        floorStore = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") })
        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private func open() async throws -> FakeOnchainWallet {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        return wallet
    }

    private func record() throws -> OnchainWalletFloors {
        try XCTUnwrap(floorStore.load(walletIndex: 0))
    }

    private func scans(_ wallet: FakeOnchainWallet) -> [String] {
        wallet.calls.filter { $0.hasPrefix("fullScan") }
    }

    private func assertHandsOutNothing(
        _ account: OnchainAccount? = nil, file: StaticString = #filePath, line: UInt = #line, _ isExpected: (Error) -> Bool
    ) async {
        do {
            let address = try await service.newAddress(account: account)
            XCTFail("index \(address.index) was handed out", file: file, line: line)
        } catch {
            XCTAssertTrue(isExpected(error), "\(error)", file: file, line: line)
        }
    }

    func testARestoredWalletScansOnceForItsReservedIndexesAndHandsOutTheNext() async throws {
        settings.reservedIndexes = [.nativeSegwit: 7, .taproot: 3]
        let wallet = try await open()
        // Known at the open, before the scan. An address type that is not loaded waits for its load
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 7])
        XCTAssertTrue(wallet.calls.contains("reveal nativeSegwit/0 to 7"))
        await assertHandsOutNothing { $0 is OnchainWalletScanOwed }

        try await service.syncAndScan()
        let first = try await service.newAddress(account: nil)
        XCTAssertEqual(first.index, 8)
        try await service.syncAndScan()
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])

        try await service.addMonitoredAddressType(.taproot)
        XCTAssertEqual(try record().floors[taproot.floorKey], 3)
        try await service.syncAndScan()
        let second = try await service.newAddress(account: taproot)
        XCTAssertEqual(second.index, 4)
        XCTAssertEqual(scans(wallet).count, 2, "one scan for the account that was loaded later")
    }

    func testTheImportCanComeBeforeAndAfterTheReservedIndexes() async throws {
        for ldkIndex in [UInt32(4), 7, 9] {
            try setUpWithError()
            settings.reservedIndexes = [.nativeSegwit: 7]
            settings.ldkIndexes = [OnchainLdkRevealIndex(storageSuffix: "native_segwit", receiveIndex: ldkIndex, unidentifiedIndex: nil)]
            let wallet = try await open()
            try await service.syncAndScan()
            let address = try await service.newAddress(account: nil)
            XCTAssertEqual(address.index, max(7, ldkIndex) + 1)
            XCTAssertEqual(scans(wallet).count, 1)
        }
    }

    func testANewWalletOwesNoScanForReservedIndexes() async throws {
        try settings.markCreated()
        settings.reservedIndexes = [.nativeSegwit: 2]
        try await open()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 3)
        let facts = try await service.facts()
        XCTAssertFalse(facts.scanOwed)
    }

    func testReservationsThatArriveWhileTheWalletIsOpenAreNotHandedOut() async throws {
        let wallet = try await open()
        try await service.syncAndScan()
        settings.reservedIndexes = [.nativeSegwit: 5]
        await assertHandsOutNothing { $0 is OnchainWalletScanOwed }
        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 4)
        } catch {
            XCTFail("an index below the floor needs nothing: \(error)")
        }
        try await service.syncAndScan()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 6)
        XCTAssertEqual(scans(wallet).count, 2)
    }

    func testReservationsThatArriveDuringAScanAreNotCoveredByIt() async throws {
        let wallet = try await open()
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)
        let scan = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        settings.reservedIndexes = [.nativeSegwit: 5]
        await assertHandsOutNothing { $0 is OnchainWalletScanOwed }
        wallet.fullScanHold = nil
        hold.release()
        _ = try await scan.value
        await assertHandsOutNothing { $0 is OnchainWalletScanOwed }
        try await service.runOwedScan()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 6)
    }

    func testReservationsAreReadAgainRightBeforeTheScan() async throws {
        let wallet = try await open()
        settings.reservedIndexes = [.nativeSegwit: 5]
        try await service.runOwedScan()
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 6)
        XCTAssertEqual(scans(wallet).count, 1)
    }

    func testAnUnreadableLedgerHoldsBackOnlyAddresses() async throws {
        settings.reservedError = FakeFailure()
        let wallet = try await open()
        _ = try await service.balance()
        try await service.syncAndScan()
        XCTAssertEqual(scans(wallet).count, 1)
        _ = try await service.prepareSend(address: "bcrt1qto", amountSats: 1, satsPerVByte: 1, utxos: nil, deadline: nil)
        try await service.addMonitoredAddressType(.taproot)
        await assertHandsOutNothing { $0 is OnchainReservedIndexesUnreadable }
        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 3)
            XCTFail("addresses were revealed for a payer")
        } catch {
            XCTAssertTrue(error is OnchainReservedIndexesUnreadable, "\(error)")
        }
        XCTAssertNil(try record().floors[nativeSegwit.floorKey])

        settings.reservedError = nil
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 0)
    }

    func testAnIndexNoWalletReachesIsRefused() async throws {
        settings.reservedIndexes = [.nativeSegwit: OnchainWalletService.maxRevealIndex + 1]
        try await open()
        XCTAssertNil(try record().floors[nativeSegwit.floorKey])
        try await service.syncAndScan()
        _ = try await service.newAddress(account: nil)
    }
}
