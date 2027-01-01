@testable import Bitkit
import BitkitCore
import Combine
import XCTest

/// The highest receive index a wallet backup names, so that a restored wallet gives nobody an address it gave out before.
final class OnchainRestoredIndexTests: XCTestCase {
    private var directory: URL!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var service: OnchainWalletService!
    private let paid = PaidAddresses()

    private let nativeSegwit = OnchainAccount(addressType: .nativeSegwit)
    private let taproot = OnchainAccount(addressType: .taproot)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-index-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        let log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        floorStore = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") })
        restartApp()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func restartApp() {
        var environment = settings.seam
        environment.transactionDetails = { [paid] in paid.details($0) }
        service = OnchainWalletService(core: core.seam, environment: environment, floorStore: floorStore, createdMark: settings.createdMark)
    }

    private func open() async throws -> FakeOnchainWallet {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        return wallet
    }

    /// A restore whose backup names `indexes`, with what ldk-node stored for native segwit.
    private func restore(_ indexes: [Bitkit.AddressType: UInt32], node: UInt32? = nil) async throws -> FakeOnchainWallet {
        try setUpWithError()
        settings.ldkIndexes = node.map { [index("native_segwit", $0)] } ?? []
        try await service.wipeForUsedSeed(walletIndex: 0)
        await service.keepRestoredIndexes(OnchainReceiveIndexes(indexes), walletIndex: 0)
        return try await open()
    }

    private func index(_ suffix: String, _ receive: UInt32?) -> OnchainLdkRevealIndex {
        OnchainLdkRevealIndex(storageSuffix: suffix, receiveIndex: receive, unidentifiedIndex: nil)
    }

    private func record() throws -> OnchainWalletFloors {
        try XCTUnwrap(floorStore.load(walletIndex: 0))
    }

    private func pay(_ index: UInt32, in wallet: FakeOnchainWallet) {
        paid.pay("tx\(index)", "nativeSegwit/0/\(index)")
        wallet.listedTxids.append("tx\(index)")
        wallet.scanReveals = index
    }

    /// Nil when the account may give none.
    private func nextIndex(_ account: OnchainAccount? = nil) async throws -> UInt32? {
        do {
            return try await service.newAddress(account: account).index
        } catch is OnchainWalletScanOwed {
            return nil
        }
    }

    // MARK: - At a restore

    func testAWalletThatLdkNodeNeverRanGivesTheAddressAfterItsLastOne() async throws {
        _ = try await restore([.nativeSegwit: 29])
        try await service.sync()
        var next = try await nextIndex()
        XCTAssertNil(next, "before the scan")
        try await service.runOwedScan()
        next = try await nextIndex()
        XCTAssertEqual(next, 30)
        XCTAssertEqual(try record().restoredIndexes, [:])
    }

    func testTheHigherOfTheBackupAndTheNodeCounts() async throws {
        for (named, node, expected) in [(40, 10, 41), (30, 30, 31), (20, 30, 31), (1030, 30, 1031)] as [(UInt32, UInt32, UInt32)] {
            let wallet = try await restore([.nativeSegwit: named], node: node)
            try await service.sync()
            let next = try await nextIndex()
            XCTAssertEqual(next, expected)
            XCTAssertEqual(try record().restoredIndexes, [:])
            XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }, [], "no scan of its own")
        }
    }

    func testAContactsAddressAboveTheBackupsIndexStillWins() async throws {
        try setUpWithError()
        settings.reservedIndexes = [.nativeSegwit: 60]
        try await service.wipeForUsedSeed(walletIndex: 0)
        await service.keepRestoredIndexes(OnchainReceiveIndexes([.nativeSegwit: 40]), walletIndex: 0)
        _ = try await open()
        try await service.syncAndScan()
        let next = try await nextIndex()
        XCTAssertEqual(next, 61)
    }

    func testAnIndexFarAboveTheNodesWaitsForTheScanAndIsDroppedWithoutAPayment() async throws {
        _ = try await restore([.nativeSegwit: 1031], node: 30)
        try await service.sync()
        var next = try await nextIndex()
        XCTAssertNil(next, "it is not known yet what was handed out")

        // The app dies before the scan
        try await service.stop()
        restartApp()
        _ = try await open()
        try await service.sync()
        next = try await nextIndex()
        XCTAssertNil(next)

        try await service.runOwedScan()
        XCTAssertEqual(try record().restoredIndexes, [:])
        next = try await nextIndex()
        XCTAssertEqual(next, 31)
    }

    func testAfterTheScanAnIndexCountsUpToAThousandAboveAPaidAddress() async throws {
        for (named, expected) in [(2650, 2651), (3000, 3001), (3001, 2001)] as [(UInt32, UInt32)] {
            let wallet = try await restore([.nativeSegwit: named])
            pay(2000, in: wallet)
            try await service.syncAndScan()
            try await service.sync()
            let next = try await nextIndex()
            XCTAssertEqual(next, expected)
            XCTAssertEqual(try record().restoredIndexes, [:])
        }
    }

    func testAnIndexIsNotDecidedWhileAPaymentCannotBeRead() async throws {
        for (named, expected) in [(2650, 2651), (3001, 2001)] as [(UInt32, UInt32)] {
            let wallet = try await restore([.nativeSegwit: named])
            wallet.scanReveals = 2000
            wallet.listedTxids = ["unread"]
            try await service.syncAndScan()
            try await service.sync()
            XCTAssertEqual(try record().restoredIndexes, [nativeSegwit.floorKey: named])
            var next = try await nextIndex()
            XCTAssertNil(next)

            paid.pay("unread", "nativeSegwit/0/2000")
            try await service.sync()
            try await service.sync()
            XCTAssertEqual(try record().restoredIndexes, [:])
            next = try await nextIndex()
            XCTAssertEqual(next, expected)
            paid.forget("unread")
        }
    }

    func testATypeGivesAnAddressAfterThreeSyncsWhenAPaymentCanNeverBeRead() async throws {
        let wallet = try await restore([.nativeSegwit: 2650])
        wallet.scanReveals = 2000
        wallet.listedTxids = ["unread"]
        try await service.syncAndScan()
        for sync in 1 ... 2 {
            try await service.sync()
            let next = try await nextIndex()
            XCTAssertNil(next, "sync \(sync)")
        }
        let waiting = try await service.facts()
        XCTAssertTrue(waiting.isAddressUndecided)
        XCTAssertFalse(waiting.syncOwed || waiting.scanOwed)
        // A restart does not count from the start again
        try await service.stop()
        restartApp()
        core.storeExists = true
        let reopened = try await open()
        reopened.syncReveals = 2000
        reopened.listedTxids = ["unread"]
        try await service.sync()
        XCTAssertEqual(try record().restoredIndexes, [:])
        XCTAssertEqual(try record().undecidedSyncs, [:])
        let decided = try await service.facts()
        XCTAssertFalse(decided.isAddressUndecided)
        let next = try await nextIndex()
        XCTAssertEqual(next, 2001)
    }

    func testADecisionThatKeepsFailingEndsAtTheThirdSyncToo() async throws {
        let wallet = try await restore([.nativeSegwit: 2650])
        pay(2000, in: wallet)
        wallet.listTransactionsError = OnchainWalletError.Connection(reason: "")
        try await service.syncAndScan()
        for sync in 1 ... 2 {
            try await service.sync()
            let next = try await nextIndex()
            XCTAssertNil(next, "sync \(sync)")
        }
        try await service.sync()
        XCTAssertEqual(try record().restoredIndexes, [:])
        let next = try await nextIndex()
        XCTAssertEqual(next, 2001)
    }

    /// The whole way with the app's own starter: nothing but the end of the wait tells Receive to ask again.
    @MainActor
    func testReceiveGetsAnAddressWithoutARestartOnceTheThirdSyncDropsTheIndex() async throws {
        try await service.wipeForUsedSeed(walletIndex: 0)
        await service.keepRestoredIndexes(OnchainReceiveIndexes([.nativeSegwit: 2650]), walletIndex: 0)
        let wallet = core.willOpen()
        wallet.scanReveals = 2000
        wallet.listedTxids = ["unread"]
        let starter = OnchainWalletStarter(wallet: service, environment: OnchainWalletStarterEnvironment(
            allowsWork: { true }, addressTypes: { (.nativeSegwit, [.nativeSegwit]) }, reconcileAccounts: {}, now: { Date() },
            // No timer ends, so only the syncs below run after the one that follows the scan
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        ))
        var seen: [OnchainReadiness] = []
        let observer = starter.$readiness.sink { seen.append($0) }
        defer { observer.cancel() }
        starter.start()
        starter.setInFront(true)
        await starter.ensureOpen()
        for _ in 0 ..< 500 where !starter.readiness.isOpen || starter.readiness.scanOwed || starter.readiness.scanRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
        // The one after the scan, or the next one when that ended already
        await starter.sync()
        XCTAssertTrue(starter.readiness.isAddressUndecided)
        XCTAssertEqual(starter.readiness.addressWait(), .loading)
        var next = try await nextIndex()
        XCTAssertNil(next)

        for _ in 0 ..< 2 {
            await starter.sync()
        }
        XCTAssertFalse(starter.readiness.isAddressUndecided)
        let end = try XCTUnwrap(zip(seen, seen.dropFirst()).first { $0.isAddressUndecided && !$1.isAddressUndecided })
        var same = end.0
        same.isAddressUndecided = false
        XCTAssertEqual(same, end.1, "nothing else changes with it")
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: end.0, to: end.1))
        next = try await nextIndex()
        XCTAssertEqual(next, 2001)
        await starter.stop()
    }

    /// The import can stay pending while the scan ends.
    func testAnIndexIsDecidedAfterTheScanWithoutTheNodesIndexes() async throws {
        try setUpWithError()
        settings.ldkReadError = URLError(.timedOut)
        try await service.wipeForUsedSeed(walletIndex: 0)
        await service.keepRestoredIndexes(OnchainReceiveIndexes([.nativeSegwit: 40]), walletIndex: 0)
        _ = try await open()
        try await service.syncAndScan()
        try await service.sync()
        let next = try await nextIndex()
        XCTAssertEqual(next, 41)
    }

    func testATypeThatIsOffKeepsItsIndex() async throws {
        try setUpWithError()
        settings.ldkIndexes = [index("native_segwit", 5), index("taproot", nil), index("nested_segwit", nil), index("legacy", nil)]
        try await service.wipeForUsedSeed(walletIndex: 0)
        await service.keepRestoredIndexes(OnchainReceiveIndexes([.taproot: 3]), walletIndex: 0)
        _ = try await open()
        try await service.sync()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 5, taproot.floorKey: 3])
        let monitored = try await service.monitoredAddressTypes()
        XCTAssertEqual(monitored, [.nativeSegwit])
        XCTAssertFalse(try record().isUnused(taproot), "it is looked at once, as a type ldk-node used")
    }

    /// The wallet's open is refused until the restore ended, and the restore must not wait for it.
    func testTheIndexesAreKeptWhileTheRestoreKeepsTheWalletClosed() async throws {
        settings.isRestorePending = true
        try await service.wipeForUsedSeed(walletIndex: 0)
        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("the wallet opened during the restore")
        } catch OnchainWalletOpenError.restorePending {}
        await service.keepRestoredIndexes(OnchainReceiveIndexes([.nativeSegwit: 3]), walletIndex: 0)
        let named = await service.receiveIndexesForBackup(walletIndex: 0)
        XCTAssertEqual(named, OnchainReceiveIndexes([.nativeSegwit: 3]))
        XCTAssertTrue(core.opens.isEmpty)
    }

    func testAnotherPhonesBackupChangesNothingDuringUse() async throws {
        _ = try await restore([:], node: 30)
        try await service.syncAndScan()
        let before = try record()
        await service.keepRestoredIndexes(OnchainReceiveIndexes([.nativeSegwit: 500]), walletIndex: 0)
        XCTAssertEqual(try record(), before)
    }

    // MARK: - In the backup

    func testTheBackupNamesTheHighestIndexOfEachTypeAndNoneOfAWatchOnlyAccount() async throws {
        settings.addAccount(index: 1)
        try settings.markCreated()
        _ = try await open()
        var named = await service.receiveIndexesForBackup(walletIndex: 0)
        XCTAssertNil(named?.byAddressType[.nativeSegwit], "nothing was handed out")
        for _ in 0 ..< 3 {
            _ = try await service.newAddress(account: nativeSegwit)
        }
        named = await service.receiveIndexesForBackup(walletIndex: 0)
        XCTAssertEqual(named?.byAddressType, [.nativeSegwit: 2])
    }

    func testAnIndexThatWaitsIsNotLostFromTheBackup() async throws {
        _ = try await restore([.nativeSegwit: 5000], node: 30)
        try await service.sync()
        let named = await service.receiveIndexesForBackup(walletIndex: 0)
        XCTAssertEqual(named?.byAddressType, [.nativeSegwit: 5000])
    }

    func testARecordThatCannotBeReadNamesNothing() async throws {
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("wallet0/floors/floors.json"), withIntermediateDirectories: true
        )
        let named = await service.receiveIndexesForBackup(walletIndex: 0)
        XCTAssertNil(named)
    }

    func testOnlyARaisedIndexMarksTheBackupAsChanged() throws {
        var changes = 0
        let heard = OnchainRevealFloorStore.walletBackupDataChangedPublisher.sink { changes += 1 }
        defer { heard.cancel() }
        let watchOnly = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        try floorStore.update(walletIndex: 0) { _ in OnchainWalletFloors().requireGap(1000) }
        try floorStore.update(walletIndex: 0) { $0?.raise(watchOnly, to: 999) }
        XCTAssertEqual(changes, 0)
        try floorStore.update(walletIndex: 0) { [nativeSegwit] in $0?.raise(nativeSegwit, to: 4) }
        try floorStore.update(walletIndex: 0) { [nativeSegwit] in $0?.raise(nativeSegwit, to: 3) }
        XCTAssertEqual(changes, 1)
    }

    // MARK: - The field

    /// The files are shared with bitkit-android.
    private func fixture(_ name: String) throws -> Data {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/receive-indexes")
        return try Data(contentsOf: Bundle(for: Self.self).url(forResource: name, withExtension: "json")
            ?? folder.appendingPathComponent("\(name).json"))
    }

    /// The wallet backup as v3.2.1 reads it.
    private struct ReleasedWalletBackup: Decodable {
        let version: Int
        let createdAt: UInt64
        let transfers: [Bitkit.Transfer]
        let privatePaykitHighestReservedReceiveIndexByAddressType: [String: UInt32]?
        let paykitSdkBackupState: String?
    }

    func testTheSharedFilesReadTheSameOnBothApps() throws {
        for (name, expected) in [
            ("wallet-receive-indexes", [.nativeSegwit: 40, .taproot: 0]), ("wallet-receive-indexes-missing", nil),
            ("wallet-receive-indexes-undecodable", [:]),
        ] as [(String, [Bitkit.AddressType: UInt32]?)] {
            let data = try fixture(name)
            let backup = try JSONDecoder().decode(WalletBackupV1.self, from: data)
            XCTAssertEqual(backup.onchainReceiveIndexes?.byAddressType, expected, name)
            XCTAssertEqual(backup.privatePaykitHighestReservedReceiveIndexByAddressType, ["nativeSegwit": 12, "taproot": 3], name)
            let released = try JSONDecoder().decode(ReleasedWalletBackup.self, from: data)
            XCTAssertEqual(released.privatePaykitHighestReservedReceiveIndexByAddressType, ["nativeSegwit": 12, "taproot": 3], name)
        }
    }

    func testTheFieldIsAnObjectOfNumbersAndLeftOutWhenEmpty() throws {
        XCTAssertNil(OnchainReceiveIndexes([:]))
        var backup = try JSONDecoder().decode(WalletBackupV1.self, from: fixture("wallet-receive-indexes-missing"))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(backup)) as? [String: Any])
        XCTAssertNil(json["onchainReceiveIndexes"])
        backup.onchainReceiveIndexes = OnchainReceiveIndexes([.nativeSegwit: 40, .nestedSegwit: 0])
        json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(backup)) as? [String: Any])
        XCTAssertEqual(json["onchainReceiveIndexes"] as? [String: Int], ["nativeSegwit": 40, "nestedSegwit": 0])
    }

    // MARK: - For earlier versions

    private let contacts: [String: UInt32] = ["nativeSegwit": 5, "taproot": 3]

    /// As the starter does it.
    private func syncAndLook() async throws {
        try await service.sync()
        await service.recordPaidIndexes()
    }

    /// v3.2.1 restores its own wallet, which knows the addresses up to 7. A transfer from Spark was paid to 8, which only
    /// this version showed. 5 is a contact's.
    func testTheReservedIndexIsRaisedToTheOneThatReceivedCoins() async throws {
        let wallet = try await restore([:], node: 7)
        try await service.syncAndScan()
        let shown = try await nextIndex()
        XCTAssertEqual(shown, 8)
        try await syncAndLook()
        var reserved = await service.reservedIndexesForBackup(contacts, walletIndex: 0)
        XCTAssertEqual(reserved, contacts, "an address that was only shown is not in it")

        pay(8, in: wallet)
        try await syncAndLook()

        reserved = await service.reservedIndexesForBackup(contacts, walletIndex: 0)
        XCTAssertEqual(reserved, ["nativeSegwit": 8, "taproot": 3])
        reserved = await service.reservedIndexesForBackup(nil, walletIndex: 0)
        XCTAssertEqual(reserved, ["nativeSegwit": 8])
        reserved = await service.reservedIndexesForBackup(["nativeSegwit": 41], walletIndex: 0)
        XCTAssertEqual(reserved, ["nativeSegwit": 41], "a higher one of a contact stays")

        // The backup may be written while the wallet is closed
        try await service.stop()
        restartApp()
        reserved = await service.reservedIndexesForBackup(contacts, walletIndex: 0)
        XCTAssertEqual(reserved, ["nativeSegwit": 8, "taproot": 3])
    }

    func testAnAddressWhoseCoinsWereSpentStillCounts() async throws {
        let wallet = try await restore([:], node: 7)
        pay(6, in: wallet)
        paid.pay("spend", "somebody else")
        wallet.listedTxids.append("spend")
        try await service.syncAndScan()
        await service.recordPaidIndexes()
        let reserved = await service.reservedIndexesForBackup(nil, walletIndex: 0)
        XCTAssertEqual(reserved, ["nativeSegwit": 6])
    }

    func testChangeAndOtherAccountsDoNotCount() async throws {
        settings.addAccount(index: 1)
        let wallet = try await restore([:], node: 7)
        for address in ["nativeSegwit/0/change/9", "nativeSegwit/1/12"] {
            paid.pay(address, address)
            wallet.listedTxids.append(address)
        }
        try await service.syncAndScan()
        await service.recordPaidIndexes()
        let reserved = await service.reservedIndexesForBackup(contacts, walletIndex: 0)
        XCTAssertEqual(reserved, contacts)
        XCTAssertEqual(try record().paidIndexes, [:])
    }

    func testPaymentsFarPastTheFloorThatAScanFoundCount() async throws {
        let wallet = try await restore([:], node: 7)
        pay(990, in: wallet)
        pay(1900, in: wallet)
        try await service.syncAndScan()
        await service.recordPaidIndexes()
        let reserved = await service.reservedIndexesForBackup(nil, walletIndex: 0)
        XCTAssertEqual(reserved, ["nativeSegwit": 1900])
    }

    func testAPaymentThatCannotBeReadYetCountsAfterTheNextSync() async throws {
        let wallet = try await restore([:], node: 7)
        pay(8, in: wallet)
        paid.forget("tx8")
        try await service.syncAndScan()
        await service.recordPaidIndexes()
        var reserved = await service.reservedIndexesForBackup(contacts, walletIndex: 0)
        XCTAssertEqual(reserved, contacts)
        paid.pay("tx8", "nativeSegwit/0/8")
        try await syncAndLook()
        reserved = await service.reservedIndexesForBackup(contacts, walletIndex: 0)
        XCTAssertEqual(reserved, ["nativeSegwit": 8, "taproot": 3])
    }

    func testNothingIsReadOrDerivedAgainWithoutANewTransaction() async throws {
        let wallet = try await restore([:], node: 7)
        pay(6, in: wallet)
        try await service.syncAndScan()
        await service.recordPaidIndexes()
        try await service.stop()
        restartApp()
        let reopened = try await open()
        reopened.listedTxids = ["tx6"]
        try await service.sync()
        let reads = paid.reads
        let derived = reopened.calls.filter { $0 == "addresses" }

        await service.recordPaidIndexes()
        XCTAssertEqual(paid.reads, reads)
        XCTAssertEqual(reopened.calls.filter { $0 == "addresses" }, derived)

        pay(9, in: reopened)
        await service.recordPaidIndexes()
        XCTAssertGreaterThan(reopened.calls.filter { $0 == "addresses" }.count, derived.count)
        let reserved = await service.reservedIndexesForBackup(nil, walletIndex: 0)
        XCTAssertEqual(reserved, ["nativeSegwit": 9])
    }

    func testWithoutARecordTheReservedIndexesStayAsTheyAre() async throws {
        var reserved = await service.reservedIndexesForBackup(contacts, walletIndex: 0)
        XCTAssertEqual(reserved, contacts)
        reserved = await service.reservedIndexesForBackup(nil, walletIndex: 0)
        XCTAssertNil(reserved)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("wallet0/floors/floors.json"), withIntermediateDirectories: true
        )
        reserved = await service.reservedIndexesForBackup(contacts, walletIndex: 0)
        XCTAssertEqual(reserved, contacts)
    }

    func testOnlyAHigherPaidIndexMarksTheBackupAsChanged() throws {
        var changes = 0
        let heard = OnchainRevealFloorStore.walletBackupDataChangedPublisher.sink { changes += 1 }
        defer { heard.cancel() }
        for index in [UInt32(0), 8, 8, 3] {
            try floorStore.update(walletIndex: 0) { [nativeSegwit] in ($0 ?? OnchainWalletFloors()).paid(nativeSegwit, at: index) }
        }
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(try record().paidIndexes, [nativeSegwit.floorKey: 8])
    }
}
