@testable import Bitkit
import BitkitCore
import os
import XCTest

/// When a wallet restored from its recovery phrase hands out addresses: after the first whole sync that followed the
/// import of ldk-node's index, and a few only, until its scan ended. And how one that was updated in place differs.
final class OnchainRestoredAddressTests: XCTestCase {
    private var directory: URL!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var service: OnchainWalletService!

    private let nativeSegwit = OnchainAccount(addressType: .nativeSegwit)
    private let taproot = OnchainAccount(addressType: .taproot)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-restored-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        let log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        settings.ldkIndexes = [index("native_segwit", 30)]
        floorStore = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") })
        restartApp()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func restartApp() {
        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
    }

    private func open() async throws -> FakeOnchainWallet {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        return wallet
    }

    private func restore() async throws -> FakeOnchainWallet {
        try await service.wipeForUsedSeed(walletIndex: 0, isRestore: true)
        return try await open()
    }

    private func record() throws -> OnchainWalletFloors {
        try XCTUnwrap(floorStore.load(walletIndex: 0))
    }

    private func index(_ suffix: String, _ receive: UInt32?) -> OnchainLdkRevealIndex {
        OnchainLdkRevealIndex(storageSuffix: suffix, receiveIndex: receive, unidentifiedIndex: nil)
    }

    private func scans(_ wallet: FakeOnchainWallet) -> [String] {
        wallet.calls.filter { $0.hasPrefix("fullScan") }
    }

    private func waitForTheImport() async throws {
        for _ in 0 ..< 2000 where try !record().imported.contains(nativeSegwit.floorKey) {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(try record().imported.contains(nativeSegwit.floorKey))
    }

    private func assertHandsOut(_ index: UInt32, _ account: OnchainAccount? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let address = try await service.newAddress(account: account)
            XCTAssertEqual(address.index, index, file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }

    private func assertHandsOutNothing(
        _ account: OnchainAccount? = nil, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            let address = try await service.newAddress(account: account)
            XCTFail("index \(address.index) was handed out \(message)", file: file, line: line)
        } catch {
            XCTAssertTrue(error is OnchainWalletScanOwed, "\(error) \(message)", file: file, line: line)
        }
    }

    // MARK: - After the first whole sync

    func testTheAddressAfterTheIndexGoesOutAfterTheFirstSyncAndBeforeTheScanEnds() async throws {
        let wallet = try await restore()
        await assertHandsOutNothing()
        try await service.importLdkIndexes()
        await assertHandsOutNothing(nil, "after the import and before a sync")
        try await service.sync()

        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)
        let scan = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        await assertHandsOut(31)
        hold.release()
        let didRun = try await scan.value

        XCTAssertTrue(didRun)
        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        await assertHandsOut(32)
    }

    func testAddressesASecondPhoneWasPaidOnAreSkipped() async throws {
        let wallet = try await restore()
        wallet.syncReveals = 35
        try await service.sync()
        await assertHandsOut(36)
    }

    func testAPaymentPastTheGapIsFoundByTheScanAndTheNextAddressComesAfterIt() async throws {
        let wallet = try await restore()
        wallet.scanReveals = 60
        try await service.sync()
        await assertHandsOut(31)
        try await service.runOwedScan()
        await assertHandsOut(61)
    }

    func testTheScanStillCoversEveryAccountAndOneWithoutAnIndexWaitsForIt() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot, .legacy])
        settings.ldkIndexes = [index("native_segwit", 30), index("taproot", 4)]
        let wallet = try await restore()
        try await service.sync()
        await assertHandsOut(31)
        await assertHandsOut(5, taproot)
        let legacy = OnchainAccount(addressType: .legacy)
        await assertHandsOutNothing(legacy)
        let owed = try await service.facts().scanOwed
        XCTAssertTrue(owed)

        try await service.runOwedScan()

        XCTAssertEqual(scans(wallet), ["fullScan(1000)"])
        XCTAssertEqual(try record().scanned, [nativeSegwit.floorKey, taproot.floorKey, legacy.floorKey])
        await assertHandsOut(0, legacy)
    }

    func testAnIndexThatArrivesAfterTheGraceNeedsASecondSync() async throws {
        let readHold = Hold()
        settings.ldkReadHold = readHold
        restartApp()
        let wallet = try await restore()
        let syncHold = Hold()
        wallet.syncHold = syncHold
        let service = try XCTUnwrap(service)
        let sync = Task { try await service.sync() }
        await syncHold.waitUntilReached()
        await assertHandsOutNothing(nil, "during the first sync")
        // The index is there while the sync that did not ask for it still runs
        readHold.release()
        try await waitForTheImport()
        await assertHandsOutNothing(nil, "after the import")
        wallet.syncHold = nil
        syncHold.release()
        try await sync.value
        await assertHandsOutNothing(nil, "after the first sync")

        _ = await service.waitForRunningImport()
        try await service.sync()

        await assertHandsOut(31)
        XCTAssertTrue(scans(wallet).isEmpty)
    }

    func testAnIndexThatRaisesNothingStillNeedsAWholeSync() async throws {
        // A contact's address already reserved the index
        settings.reservedIndexes = [.nativeSegwit: 30]
        settings.ldkReadError = URLError(.timedOut)
        let wallet = try await restore()
        // It pays for the reservation. What ldk-node handed out was not known when it began
        try await service.sync()
        XCTAssertEqual(try record().syncOwed, [])
        settings.ldkReadError = nil
        try await service.importLdkIndexes()
        XCTAssertEqual(try record().indexed, [nativeSegwit.floorKey])
        XCTAssertEqual(try record().syncOwed, [])
        await assertHandsOutNothing()

        wallet.syncError = URLError(.timedOut)
        try? await service.sync()
        await assertHandsOutNothing(nil, "after a sync that failed")

        wallet.syncError = nil
        try await service.sync()
        await assertHandsOut(31)
    }

    // MARK: - A second phone's payments past the reach of one sync

    /// The first sync found nothing past index 4, and the import ended after it.
    private func restoreWithALateImport(paid: Set<UInt32>) async throws -> FakeOnchainWallet {
        settings.ldkReadError = URLError(.timedOut)
        let wallet = try await restore()
        wallet.paid = paid
        try await service.sync()
        settings.ldkReadError = nil
        try await service.importLdkIndexes()
        await assertHandsOutNothing(nil, "after the late import")
        return wallet
    }

    func testASyncThatFoundPaymentsIsRepeatedBeforeAnAddressGoesOut() async throws {
        let wallet = try await restoreWithALateImport(paid: Set(0 ... 4).union(31 ... 70))
        let before = wallet.calls.filter { $0 == "sync" }.count
        try await service.sync()
        // To 55, to 70, and one that finds nothing
        XCTAssertEqual(wallet.calls.filter { $0 == "sync" }.count - before, 3)
        await assertHandsOut(71)
    }

    /// The wallet has the sync's answer, and the record does not know of it yet.
    func testAnAddressTakenWhileASyncMovesTheAccountIsNotHandedOut() async throws {
        let wallet = try await restore()
        try await service.sync()
        await assertHandsOut(31)
        wallet.paid = Set(32 ... 70)
        let service = try XCTUnwrap(service)
        var lists = 0
        var refusals = 0
        wallet.onListRead = { read in
            guard read == .transactions else { return }
            lists += 1
            // The one after the sync's first answer
            guard lists == 2 else { return }
            do {
                let address = try await service.newAddress(account: nil)
                XCTFail("index \(address.index) was handed out")
            } catch {
                XCTAssertTrue(error is OnchainWalletScanOwed, "\(error)")
                refusals += 1
            }
        }
        try await service.sync()
        wallet.onListRead = nil
        XCTAssertEqual(refusals, 1)
        await assertHandsOut(71)
    }

    /// The receive screen asks again when a sync that was owed ended, so it has to know that one is.
    func testTheScreensAreToldThatASyncIsRepeated() async throws {
        _ = try await restoreWithALateImport(paid: Set(31 ... 70))
        let told = OSAllocatedUnfairLock(initialState: 0)
        await service.setSyncOwedHandler { told.withLock { $0 += 1 } }
        try await service.sync()
        XCTAssertEqual(told.withLock { $0 }, 2, "after each of the two that found payments")
        try await service.sync()
        XCTAssertEqual(told.withLock { $0 }, 2)
    }

    func testARepeatThatFailsLeavesTheDebtToTheNextSync() async throws {
        let wallet = try await restoreWithALateImport(paid: Set(31 ... 70))
        wallet.failingSync = 3
        do {
            try await service.sync()
            XCTFail("synced")
        } catch {}
        await assertHandsOutNothing(nil, "after the repeat failed")
        try await service.sync()
        await assertHandsOut(71)
    }

    func testTheSameAfterAReservationRaisedTheFloor() async throws {
        let wallet = try await restore()
        wallet.paid = Set(60 ... 90)
        try await service.sync()
        await assertHandsOut(31)
        settings.reservedIndexes = [.nativeSegwit: 45]
        await assertHandsOutNothing(nil, "after the reservation")
        try await service.sync()
        await assertHandsOut(91)
    }

    func testAnAccountWhosePaymentsDoNotEndWaitsForTheScan() async throws {
        let wallet = try await restoreWithALateImport(paid: Set(31 ... 900))
        let before = wallet.calls.filter { $0 == "sync" }.count
        try await service.sync()
        XCTAssertEqual(wallet.calls.filter { $0 == "sync" }.count - before, 1 + OnchainWalletService.maxSyncRepeats)
        await assertHandsOutNothing(nil, "at the limit")
        for _ in 0 ..< 4 {
            try await service.sync()
        }
        await assertHandsOutNothing(nil, "after later syncs")
        wallet.scanReveals = 900
        try await service.runOwedScan()
        await assertHandsOut(901)
    }

    func testNoSyncIsRepeatedOnceTheScanEnded() async throws {
        let wallet = try await restore()
        try await service.sync()
        try await service.runOwedScan()
        wallet.paid = [40]
        let before = wallet.calls.filter { $0 == "sync" }.count
        try await service.sync()
        XCTAssertEqual(wallet.calls.filter { $0 == "sync" }.count - before, 1)
        await assertHandsOut(41)
    }

    // MARK: - Updated in place

    private func openUpdated() async throws -> FakeOnchainWallet {
        try settings.forgetCreation()
        settings.ldkNodeRan = true
        let wallet = try await open()
        XCTAssertTrue(try record().nodeIndexCurrent)
        return wallet
    }

    private func syncs(_ wallet: FakeOnchainWallet) -> Int {
        wallet.calls.filter { $0 == "sync" }.count
    }

    func testAnUpdatedWalletGivesAnAddressAfterOneSyncThatFoundAPayment() async throws {
        let wallet = try await openUpdated()
        try await service.sync()
        await assertHandsOut(31)
        wallet.paid = [31]
        let told = OSAllocatedUnfairLock(initialState: 0)
        await service.setSyncOwedHandler { told.withLock { $0 += 1 } }
        let before = syncs(wallet)
        try await service.sync()

        XCTAssertEqual(syncs(wallet) - before, 1)
        XCTAssertEqual(told.withLock { $0 }, 0)
        XCTAssertEqual(try record().syncOwed, [])
        XCTAssertTrue(try record().isScanOwed(nativeSegwit))
        await assertHandsOut(32)
    }

    /// The wallet has the sync's answer, and the record does not know of it yet.
    func testAnUpdatedWalletGivesAnAddressWhileASyncMovesTheAccount() async throws {
        let wallet = try await openUpdated()
        try await service.sync()
        await assertHandsOut(31)
        wallet.paid = [31]
        wallet.onSyncAnswered = { await self.assertHandsOut(32) }
        try await service.sync()
        wallet.onSyncAnswered = nil

        XCTAssertEqual(try record().floorOf(nativeSegwit), 32)
        XCTAssertEqual(try record().syncOwed, [])
        await assertHandsOut(33)
    }

    func testAnUpdatedWalletStillOwesTheSyncAfterItsImport() async throws {
        settings.ldkReadError = URLError(.timedOut)
        let wallet = try await openUpdated()
        try await service.sync()
        await assertHandsOutNothing(nil, "before the import")
        settings.ldkReadError = nil
        try await service.importLdkIndexes()
        XCTAssertEqual(try record().syncOwed, [nativeSegwit.floorKey])
        await assertHandsOutNothing(nil, "after the import and before a sync")
        wallet.syncError = URLError(.timedOut)
        try? await service.sync()
        await assertHandsOutNothing(nil, "after a sync that failed")
        wallet.syncError = nil
        try await service.sync()
        await assertHandsOut(31)
    }

    func testAnUpdatedWalletNeverHandsOutAnAddressAgainOrOneItKnowsAsPaid() async throws {
        let wallet = try await openUpdated()
        try await service.sync()
        // Each address is paid as soon as it is shown. The last three are asked for before the sync that lists the payment
        for index in UInt32(31) ... 36 {
            await assertHandsOut(index)
            wallet.paid.insert(index)
            if index < 34 {
                try await service.sync()
            }
        }
        // Another phone was paid further on
        wallet.paid.insert(45)
        try await service.sync()
        await assertHandsOut(46)
        try await service.runOwedScan()
        await assertHandsOut(47)
    }

    // MARK: - Who waits for the scan

    func testWithoutAnIndexNoAddressGoesOutBeforeTheScan() async throws {
        let cases: [(String, Bool, () -> Void)] = [
            ("empty", true, { self.settings.ldkIndexes = [] }),
            ("not reachable", true, { self.settings.ldkReadError = URLError(.timedOut) }),
            ("out of range", true, { self.settings.ldkIndexes = [self.index("native_segwit", 150_000)] }),
            ("another account only", true, { self.settings.ldkIndexes = [self.index("taproot", 3)] }),
            ("from React Native", false, {}),
        ]
        for (name, isRestore, prepare) in cases {
            settings.ldkIndexes = [index("native_segwit", 30)]
            settings.ldkReadError = nil
            prepare()
            restartApp()
            try await service.wipeForUsedSeed(walletIndex: 0, isRestore: isRestore)
            let wallet = try await open()
            try await service.sync()
            try await service.sync()
            await assertHandsOutNothing(nil, name)
            wallet.scanReveals = 40
            try await service.runOwedScan()
            await assertHandsOut(41)
        }
    }

    /// Its floor owes a scan and no sync, and the wallet it is added to is complete.
    func testAWatchOnlyAccountWaitsForTheScan() async throws {
        let account = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        _ = try await restore()
        try await service.sync()
        settings.ldkIndexes = [index("native_segwit", 30), index("native_segwit_1", 5)]
        try await service.addAccount(account, xpub: "xpub-1")
        try await service.importLdkIndexes()
        XCTAssertEqual(try record().floorOf(account), 5)
        await assertHandsOutNothing(account, "before a sync after its import")
        try await service.sync()
        await assertHandsOutNothing(account, "before the scan")
        await assertHandsOut(31)
    }

    func testALostStoreOrRecordWaitsForTheScanAgain() async throws {
        let losses: [(String, () throws -> Void)] = [
            ("store", { self.core.storeExists = false }),
            ("record", {
                self.core.storeExists = true
                try FileManager.default.removeItem(at: self.directory.appendingPathComponent("wallet0/floors/floors.json"))
            }),
        ]
        for (name, lose) in losses {
            restartApp()
            _ = try await restore()
            try await service.sync()
            await assertHandsOut(31)
            try await service.stop()
            try lose()
            restartApp()
            _ = try await open()
            await assertHandsOutNothing(nil, name)
            try await service.sync()
            await assertHandsOutNothing(nil, "\(name), after a sync")
            try await service.runOwedScan()
            // After a lost record only ldk-node's index is known, and the fake store kept nothing
            await assertHandsOut(name == "store" ? 32 : 31)
        }
    }

    // MARK: - The start of the node

    /// The node can write an index of its own over an empty store.
    func testAnIndexReadAfterTheNodeStartedIsNotTheOneOfTheRestore() async throws {
        settings.ldkReadError = URLError(.timedOut)
        _ = try await restore()
        try await service.sync()
        await service.nodeStarts(walletIndex: 0)
        XCTAssertTrue(try record().nodeStarted)

        settings.ldkReadError = nil
        settings.ldkIndexes = [index("native_segwit", 1)]
        try await service.importLdkIndexes(reread: true)
        try await service.sync()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 1])
        await assertHandsOutNothing()
        try await service.runOwedScan()
        await assertHandsOut(2)
    }

    func testTheStartOfTheNodeLeavesWhatWasReadBeforeAndItsLimits() async throws {
        _ = try await restore()
        try await service.importLdkIndexes()
        await service.nodeStarts(walletIndex: 0)
        await assertHandsOutNothing(nil, "before a sync")
        try await service.sync()
        for index in UInt32(31) ... 50 {
            await assertHandsOut(index)
        }
        await assertHandsOutNothing(nil, "the 21st")
    }

    func testTheStartOfTheNodeWaitsForTheImportNoLongerThanTheGrace() async throws {
        settings.ldkImportGrace = 20
        let hold = Hold()
        settings.ldkReadHold = hold
        restartApp()
        _ = try await restore()
        let service = try XCTUnwrap(service)
        let end = Task { await service.nodeStarts(walletIndex: 0) }
        await hold.waitUntilReached()
        XCTAssertFalse(try record().nodeStarted)
        hold.release()
        await end.value
        XCTAssertEqual(try record().indexed, [nativeSegwit.floorKey])
        XCTAssertTrue(try record().nodeStarted)

        // An answer after the grace comes too late
        settings.ldkImportGrace = 0.05
        let lateHold = Hold()
        settings.ldkReadHold = lateHold
        restartApp()
        _ = try await restore()
        await self.service.nodeStarts(walletIndex: 0)
        XCTAssertTrue(try record().nodeStarted)
        lateHold.release()
        try await waitForTheImport()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 30])
        XCTAssertEqual(try record().indexed, [])
    }

    /// The mark cannot be written. The index is not trusted all the same, and the next write of the record brings it along.
    func testAStartOfTheNodeThatCannotBeRecordedCountsAllTheSame() async throws {
        settings.ldkReadError = URLError(.timedOut)
        _ = try await restore()
        try await service.sync()
        let folder = directory.appendingPathComponent("wallet0/floors").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        await service.nodeStarts(walletIndex: 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        XCTAssertFalse(try record().nodeStarted, "the write must have failed")

        settings.ldkReadError = nil
        settings.ldkIndexes = [index("native_segwit", 1)]
        try await service.importLdkIndexes()
        XCTAssertTrue(try record().nodeStarted)
        XCTAssertEqual(try record().indexed, [])
        try await service.sync()
        await assertHandsOutNothing()

        // The next restore on this phone starts anew
        try await service.stop()
        settings.ldkIndexes = [index("native_segwit", 30)]
        _ = try await restore()
        try await service.sync()
        await assertHandsOut(31)
    }

    func testAWalletThatDidNotOpenBeforeTheNodeStartedWaitsForTheScan() async throws {
        try await service.wipeForUsedSeed(walletIndex: 0, isRestore: true)
        await service.nodeStarts(walletIndex: 0)
        _ = try await open()
        try await service.sync()
        await assertHandsOutNothing()
    }

    // MARK: - During the scan

    func testAReservationDuringTheScanHoldsAddressesBackUntilTheSyncAfterIt() async throws {
        let wallet = try await restore()
        try await service.sync()
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)
        let scan = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        await assertHandsOut(31)
        settings.reservedIndexes = [.nativeSegwit: 45]
        await assertHandsOutNothing(nil, "during the scan")
        hold.release()
        _ = try await scan.value
        await assertHandsOutNothing(nil, "after the scan and before a sync")
        try await service.sync()
        await assertHandsOut(46)
    }

    func testNoMoreThanTwentyAddressesGoOutBeforeTheScanEnds() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [index("native_segwit", 30), index("taproot", 4)]
        let wallet = try await restore()
        try await service.sync()
        for index in UInt32(31) ... 49 {
            await assertHandsOut(index)
        }
        // Two more in one go would be 21
        do {
            try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 51)
            XCTFail("revealed")
        } catch {
            XCTAssertTrue(error is OnchainWalletScanOwed, "\(error)")
        }
        await assertHandsOut(50)
        await assertHandsOutNothing(nil, "the 21st")

        // Neither a restart nor another sync gives more, and each account has its own twenty
        core.storeExists = true
        restartApp()
        let revealed = wallet.revealed
        let reopened = core.willOpen()
        reopened.restore(revealed)
        _ = try await service.open(walletIndex: 0)
        await assertHandsOutNothing(nil, "after a restart")
        try await service.sync()
        await assertHandsOutNothing(nil, "after another sync")
        await assertHandsOut(5, taproot)

        try await service.runOwedScan()
        await assertHandsOut(51)
        await assertHandsOut(52)
    }

    func testContactsLeaveOneOfTheTwentyForTheReceiveScreen() async throws {
        _ = try await restore()
        try await service.sync()
        for index in UInt32(31) ... 49 {
            let address = try await service.newContactAddress(account: nativeSegwit) { true }
            XCTAssertEqual(address.index, index)
        }
        do {
            _ = try await service.newContactAddress(account: nativeSegwit) { true }
            XCTFail("a contact got the last one")
        } catch {
            XCTAssertTrue(error is OnchainWalletScanOwed, "\(error)")
        }
        await assertHandsOut(50)
        await assertHandsOutNothing()
        try await service.runOwedScan()
        let address = try await service.newContactAddress(account: nativeSegwit) { true }
        XCTAssertEqual(address.index, 51)
    }

    func testAddressesRevealedInOneGoCountEach() async throws {
        _ = try await restore()
        try await service.sync()
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 48)
        XCTAssertEqual(try record().handedOutEarly, [nativeSegwit.floorKey: 18])
        try await service.sync()
        await assertHandsOut(49)
        await assertHandsOut(50)
        await assertHandsOutNothing()
    }

    func testAnAppThatDiesDuringTheScanGoesOnAfterItsLastAddressAndStillOwesTheScan() async throws {
        let wallet = try await restore()
        try await service.sync()
        let hold = Hold()
        wallet.fullScanHold = hold
        let dead = try XCTUnwrap(service)
        let scan = Task { try await dead.runOwedScan() }
        await hold.waitUntilReached()
        await assertHandsOut(31)

        core.storeExists = true
        restartApp()
        let revealed = wallet.revealed
        let reopened = core.willOpen()
        reopened.restore(revealed)
        _ = try await service.open(walletIndex: 0)
        let facts = try await service.facts()
        XCTAssertTrue(facts.scanOwed)
        XCTAssertTrue(facts.completeOnce)
        XCTAssertTrue(facts.isRestored)
        // The address the app shows stays revealed, and nobody else gets it
        XCTAssertEqual(try record().floorOf(nativeSegwit), 31)
        await assertHandsOut(32)
        try await service.syncAndScan()
        XCTAssertEqual(scans(reopened), ["fullScan(1000)"])
        hold.release()
        _ = try? await scan.value
    }

    func testARestoreThatDiedBeforeItsFirstOpenEndedIsStillOne() async throws {
        try await service.wipeForUsedSeed(walletIndex: 0, isRestore: true)
        core.willFail(.Internal(reason: "disk"))
        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("opened")
        } catch {}
        restartApp()
        _ = try await open()
        try await service.sync()
        await assertHandsOut(31)
    }
}
