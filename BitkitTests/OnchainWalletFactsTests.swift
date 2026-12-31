@testable import Bitkit
import BitkitCore
import XCTest

/// When a wallet shows its own balance, may send, and hands out addresses: the facts of the floor record. On the real
/// record and mark files, with a stand-in for bitkit-core and for the read of ldk-node's indexes.
final class OnchainWalletFactsTests: XCTestCase {
    private var directory: URL!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var service: OnchainWalletService!

    private let nativeSegwit = OnchainAccount(addressType: .nativeSegwit)
    private let taproot = OnchainAccount(addressType: .taproot)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-facts-\(UUID().uuidString)")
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
        service = OnchainWalletService(core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark)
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

    private func index(_ suffix: String, _ receive: UInt32?) -> OnchainLdkRevealIndex {
        OnchainLdkRevealIndex(storageSuffix: suffix, receiveIndex: receive, unidentifiedIndex: nil)
    }

    private func assertFacts(synced: Bool, complete: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let facts = try await service.facts()
        XCTAssertEqual(facts.syncedOnce, synced, "syncedOnce", file: file, line: line)
        XCTAssertEqual(facts.completeOnce, complete, "completeOnce", file: file, line: line)
        // A send is refused exactly while the wallet is not complete
        do {
            _ = try await service.prepareSend(address: "bcrt1qto", amountSats: 1, satsPerVByte: 1, utxos: nil, deadline: nil)
            XCTAssertTrue(complete, "a send was built", file: file, line: line)
        } catch {
            XCTAssertEqual(error is OnchainWalletScanOwed, !complete, "\(error)", file: file, line: line)
        }
    }

    private func assertHandsOut(_ index: UInt32, _ account: OnchainAccount? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let address = try await service.newAddress(account: account)
            XCTAssertEqual(address.index, index, file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }

    private func assertHandsOutNothing(_ account: OnchainAccount? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let address = try await service.newAddress(account: account)
            XCTFail("index \(address.index) was handed out", file: file, line: line)
        } catch {
            XCTAssertTrue(error is OnchainWalletScanOwed, "\(error)", file: file, line: line)
        }
        do {
            try await service.revealReceiveAddresses(account: account ?? nativeSegwit, toIndex: 5000)
            XCTFail("revealed", file: file, line: line)
        } catch {
            XCTAssertTrue(error is OnchainWalletScanOwed, "\(error)", file: file, line: line)
        }
    }

    // MARK: - The facts

    func testANewWalletHasBothFactsAtItsFirstOpen() async throws {
        try settings.markCreated()
        try await open()
        try await assertFacts(synced: true, complete: true)
        restartApp()
        try await open()
        try await assertFacts(synced: true, complete: true)
    }

    func testAUsedWalletShowsItsBalanceAfterASyncAndSendsAfterOneThatFollowsTheImport() async throws {
        settings.ldkReadError = URLError(.timedOut)
        try await open()
        try await assertFacts(synced: false, complete: false)
        try await service.sync()
        try await assertFacts(synced: true, complete: false)

        // Once VSS answers, the sync after the import asks for ldk-node's addresses
        settings.ldkReadError = nil
        settings.ldkIndexes = [index("native_segwit", 5)]
        try await service.importLdkIndexes()
        try await assertFacts(synced: true, complete: false)
        try await service.sync()
        try await assertFacts(synced: true, complete: true)
        let facts = try await service.facts()
        XCTAssertTrue(facts.scanOwed, "the scan is still owed")
        XCTAssertFalse(facts.importOwed)
        restartApp()
        try await open()
        try await assertFacts(synced: true, complete: true)
    }

    func testAnImportThatAnswersInTimeCompletesTheWalletWithTheSameSync() async throws {
        settings.ldkIndexes = [index("native_segwit", 5)]
        let wallet = try await open()
        try await service.sync()
        XCTAssertEqual(wallet.calls.filter { $0 == "sync" || $0.hasPrefix("reveal") }, ["reveal nativeSegwit/0 to 5", "sync"])
        try await assertFacts(synced: true, complete: true)
    }

    func testASyncThatFailsSetsNothing() async throws {
        settings.ldkIndexes = [index("native_segwit", 5)]
        let wallet = try await open()
        wallet.syncError = OnchainWalletError.Timeout
        for _ in 0 ..< 2 {
            _ = try? await service.sync()
            try await assertFacts(synced: false, complete: false)
        }
    }

    func testASyncWithAnAccountBelowItsFloorDoesNotCompleteTheWallet() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        try floorStore.update(walletIndex: 0) { _ in
            var floors = OnchainWalletFloors(floors: [self.taproot.floorKey: 9], requiredGap: 1000, walletTag: FakeOnchainWallet.tag)
            floors.syncedOnce = true
            return floors
        }
        core.storeExists = true
        let wallet = core.willOpen()
        wallet.revealErrors["taproot/0"] = OnchainWalletError.Internal(reason: "disk")
        _ = try await service.open(walletIndex: 0)
        try await service.sync()
        try await assertFacts(synced: true, complete: false)

        // The sync itself tries the reveal again before it asks the server
        wallet.revealErrors = [:]
        _ = try? await service.sync()
        XCTAssertEqual(wallet.revealed[OnchainWalletAccount(addressType: .taproot, accountIndex: 0)], 9)
        try await assertFacts(synced: true, complete: true)
    }

    func testAnImportThatRaisesAFloorDuringTheSyncDoesNotCompleteTheWallet() async throws {
        settings.ldkIndexes = [index("native_segwit", 5)]
        let wallet = try await open()
        try await service.importLdkIndexes()
        let hold = Hold()
        wallet.syncHold = hold
        let service = try XCTUnwrap(service)
        let sync = Task { try? await service.sync() }
        await hold.waitUntilReached()
        settings.ldkIndexes = [index("native_segwit", 8)]
        try await service.importLdkIndexes(reread: true)
        hold.release()
        _ = await sync.value
        try await assertFacts(synced: true, complete: false)

        wallet.syncHold = nil
        try await service.sync()
        try await assertFacts(synced: true, complete: true)
    }

    func testAnImportWithoutAUsableAnswerDuringTheSyncDoesNotMakeTheWalletComplete() async throws {
        settings.ldkNodeRan = true
        settings.ldkReadError = URLError(.timedOut)
        let wallet = try await open()
        let hold = Hold()
        wallet.syncHold = hold
        let service = try XCTUnwrap(service)
        let sync = Task { try? await service.sync() }
        await hold.waitUntilReached()
        // The import is through when the sync ends, and was owed when it began
        settings.ldkReadError = nil
        settings.ldkIndexes = [index("native_segwit", 150_000)]
        try await service.importLdkIndexes()
        XCTAssertFalse(try record().isImportOwed(nativeSegwit))
        hold.release()
        _ = await sync.value
        try await assertFacts(synced: true, complete: false)
    }

    func testANewAddressDuringTheSyncDoesNotKeepTheWalletIncomplete() async throws {
        settings.ldkNodeRan = true
        settings.ldkIndexes = [index("native_segwit", 5)]
        let wallet = try await open()
        try await service.sync()
        try floorStore.update(walletIndex: 0) {
            var floors = $0
            floors?.completeOnce = false
            return floors
        }
        let hold = Hold()
        wallet.syncHold = hold
        let service = try XCTUnwrap(service)
        let sync = Task { try? await service.sync() }
        await hold.waitUntilReached()
        await assertHandsOut(6)
        hold.release()
        _ = await sync.value
        try await assertFacts(synced: true, complete: true)
    }

    func testARecordLostDuringTheSyncDoesNotComeBackAsComplete() async throws {
        let wallet = try await open()
        try await service.importLdkIndexes()
        let hold = Hold()
        wallet.syncHold = hold
        settings.ldkReadError = URLError(.timedOut)
        let service = try XCTUnwrap(service)
        let sync = Task { try? await service.sync() }
        await hold.waitUntilReached()
        try FileManager.default.removeItem(at: directory.appendingPathComponent("wallet0/floors/floors.json"))
        hold.release()
        _ = await sync.value
        try await assertFacts(synced: true, complete: false)
    }

    func testTheScanCompletesAWalletWhoseImportNeverSucceeds() async throws {
        settings.ldkReadError = URLError(.timedOut)
        try await open()
        try await service.syncAndScan()
        try await assertFacts(synced: true, complete: true)
        let facts = try await service.facts()
        XCTAssertFalse(facts.scanOwed)
        XCTAssertTrue(facts.importOwed)
        // The next address is the one after the last that was paid
        await assertHandsOut(0)

        // An import that succeeds later raises the floor. That account waits for a scan again, sends do not.
        settings.ldkReadError = nil
        settings.ldkIndexes = [index("native_segwit", 5)]
        try await service.importLdkIndexes()
        try await assertFacts(synced: true, complete: true)
        await assertHandsOutNothing()
    }

    /// The scan ended the look, and the wallet hands out addresses before the import has its answer.
    func testAnImportAfterTheScanNeverHandsAnAddressOutAgain() async throws {
        for (imported, next) in [(UInt32(1), UInt32(3)), (40, 41)] {
            try await service.wipe(walletIndex: 0)
            settings.ldkReadError = URLError(.timedOut)
            try await open()
            try await service.syncAndScan()
            for expected in UInt32(0) ... 2 {
                await assertHandsOut(expected)
            }
            settings.ldkReadError = nil
            settings.ldkIndexes = [index("native_segwit", imported)]
            try await service.importLdkIndexes()
            let facts = try await service.facts()
            XCTAssertFalse(facts.importOwed)
            try await service.syncAndScan()
            await assertHandsOut(next)
        }
    }

    func testAScanAndTheFactItSetsAreOneWrite() async throws {
        settings.ldkReadError = URLError(.timedOut)
        let wallet = try await open()
        // The app dies in the drain that follows the write
        let hold = Hold()
        wallet.fullScanHold = hold
        let dead = try XCTUnwrap(service)
        let sync = Task { try? await dead.syncAndScan() }
        await hold.waitUntilReached()
        wallet.listEventsError = OnchainWalletError.Persistence(reason: "died")
        hold.release()
        _ = await sync.value
        XCTAssertEqual(try record().scanned, Set(OnchainLdkIndexImport.mainAccounts.map(\.floorKey)))
        XCTAssertTrue(try record().completeOnce)
        restartApp()
        try await open()
        try await assertFacts(synced: true, complete: true)
    }

    func testAnAccountAddedDuringTheScanLeavesTheFactToTheNextScan() async throws {
        settings.ldkReadError = URLError(.timedOut)
        let wallet = try await open()
        let hold = Hold()
        wallet.fullScanHold = hold
        wallet.scanSkips = [.init(addressType: .taproot, accountIndex: 0)]
        let service = try XCTUnwrap(service)
        let sync = Task { try? await service.syncAndScan() }
        await hold.waitUntilReached()
        try await service.addMonitoredAddressType(.taproot)
        hold.release()
        _ = await sync.value
        XCTAssertFalse(try record().completeOnce)

        wallet.fullScanHold = nil
        wallet.scanSkips = []
        try await service.syncAndScan()
        try await assertFacts(synced: true, complete: true)
    }

    func testAnAccountAddedLaterClearsNothing() async throws {
        try await open()
        // The look at the types that are off would scan it before
        try floorStore.update(walletIndex: 0) {
            var floors = $0
            floors?.offTypesLooked = true
            return floors
        }
        try await service.syncAndScan()
        try await service.addMonitoredAddressType(.taproot)
        try await assertFacts(synced: true, complete: true)
        await assertHandsOutNothing(taproot)
        await assertHandsOut(0)
    }

    func testALostStoreClearsWhatTheRecordKnewOfIt() throws {
        var floors = OnchainWalletFloors(requiredGap: 1000)
        floors.isRestored = true
        floors.syncedOnce = true
        XCTAssertEqual(floors.historyHeight, .max)
        floors = floors.withRestoreTip(7).withRestoreTip(8)
        XCTAssertEqual(floors.historyHeight, 7, "also before it is complete")
        floors.completeOnce = true
        floors = floors.imported(nativeSegwit, isIndexed: true).handedOut(nativeSegwit, count: 3)
        floors.nodeIndexCurrent = true
        floors.nodeStarted = true
        XCTAssertEqual(floors.indexed, [nativeSegwit.floorKey])
        XCTAssertEqual(floors.handedOutEarly, [nativeSegwit.floorKey: 3])
        XCTAssertEqual(floors.handedOut(nativeSegwit, count: 2).handedOutEarly, [nativeSegwit.floorKey: 5], "counted in every wallet")
        try floorStore.update(walletIndex: 0) { _ in floors }
        XCTAssertEqual(try record(), floors, "all of it is stored")
        for lost in [floors.withLostStore(), floors.withLostRecord()] {
            XCTAssertFalse(lost.nodeIndexCurrent)
            XCTAssertFalse(lost.isRestored)
            XCTAssertNil(lost.restoreTip)
            XCTAssertNil(lost.historyHeight)
            XCTAssertEqual(lost.handedOutEarly, [:])
            XCTAssertFalse(lost.syncedOnce)
            XCTAssertFalse(lost.completeOnce)
            XCTAssertEqual(lost.indexed, [])
        }
    }

    // MARK: - Addresses before the scan

    func testAnUpdateInPlaceHandsOutTheAddressAfterLdkNodesBeforeTheScan() async throws {
        settings.ldkNodeRan = true
        settings.addressTypes = (.nativeSegwit, [.taproot])
        settings.ldkIndexes = [index("native_segwit", 30)]
        let wallet = try await open()
        await assertHandsOutNothing()
        try await service.importLdkIndexes()
        await assertHandsOutNothing()
        try await service.sync()
        await assertHandsOut(31)
        // ldk-node had no index for this type
        await assertHandsOutNothing(taproot)
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 40)
        await assertHandsOutNothing()
        try await service.sync()
        await assertHandsOut(41)

        // What the node revealed since is picked up, and the account goes on after it
        settings.ldkIndexes = [index("native_segwit", 50), index("taproot", 2)]
        try await service.importLdkIndexes(reread: true)
        await assertHandsOutNothing()
        try await service.sync()
        await assertHandsOut(51)
        await assertHandsOut(3, taproot)
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("fullScan") })
        restartApp()
        try await open()
        await assertHandsOut(52)
    }

    func testAnIndexThatIsConfirmedAtTheFloorCounts() async throws {
        settings.ldkNodeRan = true
        settings.ldkIndexes = []
        try await open()
        try floorStore.update(walletIndex: 0) { $0?.raise(self.nativeSegwit, to: 30) }
        settings.ldkIndexes = [index("native_segwit", 30)]
        try await service.importLdkIndexes()
        await assertHandsOut(31)
    }

    func testNoOtherWalletHandsOutAnAddressBeforeItsScan() async throws {
        settings.ldkIndexes = [index("native_segwit", 30)]
        let cases: [(String, () throws -> Void)] = [
            ("not restored, with an index in VSS", { try self.floorStore.update(walletIndex: 0) { _ in OnchainWalletFloors() } }),
            ("reinstalled", { self.settings.ldkNodeRan = false }),
            ("lost store", { try self.floorStore.seed(floors: [self.nativeSegwit: 3], requiredGap: 1000, importOwed: true) }),
            ("lost record", { self.core.storeExists = true }),
        ]
        for (name, prepare) in cases {
            settings.ldkNodeRan = true
            core.storeExists = false
            try prepare()
            restartApp()
            try await open()
            try await service.importLdkIndexes()
            XCTAssertEqual(try record().floors[nativeSegwit.floorKey], 30, name)
            await assertHandsOutNothing()
            try await service.importLdkIndexes(reread: true)
            await assertHandsOutNothing()
            try await service.syncAndScan()
            await assertHandsOut(31)
            try await service.wipe(walletIndex: 0)
        }
    }

    func testAnIndexThatIsNotAllKnownWaitsForTheScan() async throws {
        settings.ldkNodeRan = true
        settings.addAccount(index: 1)
        let account1 = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        settings.ldkIndexes = [
            OnchainLdkRevealIndex(storageSuffix: "native_segwit", receiveIndex: 30, unidentifiedIndex: 150_000),
            OnchainLdkRevealIndex(storageSuffix: "native_segwit_1", state: .unreadable(reason: "cut")),
        ]
        try await open()
        try await service.importLdkIndexes()
        XCTAssertEqual(try record().floors, [nativeSegwit.floorKey: 30, account1.floorKey: 999])
        await assertHandsOutNothing()
        await assertHandsOutNothing(account1)
    }

    func testAnIndexThatTurnsOutOfRangeLaterTakesTheAccountsAddressesBack() async throws {
        settings.ldkNodeRan = true
        settings.ldkIndexes = [index("native_segwit", 30)]
        try await open()
        try await service.importLdkIndexes()
        try await service.sync()
        await assertHandsOut(31)
        settings.ldkIndexes = [index("native_segwit", 150_000)]
        try await service.importLdkIndexes(reread: true)
        try await service.sync()
        await assertHandsOutNothing()
    }

    // MARK: - Property

    /// A restore that gave up, and then a wallet created on a phone that could not write the created mark.
    func testAWalletWhoseRecordWasForgottenIsNoRestoredOne() async throws {
        try await service.wipeForUsedSeed(walletIndex: 0)
        XCTAssertTrue(try record().isRestored)
        try await service.forgetRecord(walletIndex: 0)
        _ = try await open()
        let facts = try await service.facts()
        XCTAssertFalse(facts.isRestored)
        XCTAssertTrue(facts.scanOwed, "nothing says that it is new")
    }

    /// While the record is kept no index is handed out twice; none at or below the last paid or imported one ever; and
    /// none at all before an import or a scan told the wallet what was handed out.
    func testNoSequenceHandsOutAnIndexTwice() async throws {
        var addresses = 0
        for seed in 1 ... 60 {
            var random = SplitMix(state: UInt64(seed) &* 7919)
            var history: [String] = []
            // What ldk-node handed out before, as VSS has it, and the highest index somebody paid
            let ldkIndex = random.next(3) == 0 ? nil : UInt32(random.next(40))
            var paid: UInt32?
            if let ldkIndex, random.next(2) == 0 {
                paid = UInt32(random.next(UInt64(ldkIndex) + 1))
            }
            settings.reservedIndexes = [:]
            settings.ldkNodeRan = random.next(2) == 0
            settings.ldkReadError = random.next(2) == 0 ? URLError(.timedOut) : nil
            settings.ldkIndexes = ldkIndex.map { [index("native_segwit", $0)] } ?? []
            let isCreated = ldkIndex == nil && random.next(2) == 0
            if isCreated {
                try settings.markCreated()
            }
            if !isCreated, random.next(2) == 0 {
                try await service.wipeForUsedSeed(walletIndex: 0)
            }
            var handedOut: Set<UInt32> = []
            var recordWasLost = false
            // The highest index the ledger got from another phone, and whether a floor rose since the last sync began
            var ceiling: UInt32?
            var isRaised = false
            func floor() throws -> Int {
                try record().floorOf(nativeSegwit).map(Int.init) ?? -1
            }
            var wallet = try await open()
            wallet.scanReveals = paid
            isRaised = try floor() >= 0

            for _ in 0 ..< 25 {
                let step = random.next(10)
                let floorBefore = try floor()
                history.append("\(step)")
                switch step {
                case 0, 1, 2:
                    let imported = try !record().isImportOwed(nativeSegwit)
                    let scanned = try !record().isScanOwed(nativeSegwit)
                    let address: Bitkit.OnchainAddress
                    do {
                        address = try await service.newAddress(account: nil)
                    } catch is OnchainWalletScanOwed {
                        isRaised = try isRaised || floor() > floorBefore
                        continue
                    }
                    addresses += 1
                    let context = "\(seed): \(history) -> \(address.index)"
                    XCTAssertTrue(isCreated || imported || scanned, context)
                    XCTAssertFalse(isRaised, "before the sync, \(context)")
                    XCTAssertGreaterThan(Int(address.index), floorBefore, context)
                    if let ceiling {
                        XCTAssertGreaterThan(address.index, ceiling, context)
                    }
                    if !recordWasLost {
                        XCTAssertTrue(handedOut.insert(address.index).inserted, context)
                    }
                    if imported, let ldkIndex {
                        XCTAssertGreaterThan(address.index, ldkIndex, context)
                    }
                    if let paid {
                        XCTAssertGreaterThan(address.index, paid, context)
                    }
                    handedOut.insert(address.index)
                    if random.next(3) == 0 {
                        paid = max(paid ?? 0, address.index)
                        wallet.scanReveals = paid
                    }
                case 3:
                    settings.ldkReadError = settings.ldkReadError == nil ? URLError(.timedOut) : nil
                case 4:
                    try? await service.importLdkIndexes(reread: random.next(2) == 0)
                case 5:
                    settings.now.addTimeInterval(61)
                    if await (try? service.syncAndScan()) != nil {
                        isRaised = false
                    }
                case 9:
                    ceiling = max(ceiling ?? 0, UInt32(random.next(60)))
                    settings.reservedIndexes = ceiling.map { [.nativeSegwit: $0] } ?? [:]
                case 6:
                    restartApp()
                    let revealed = wallet.revealed
                    wallet = core.willOpen()
                    if core.storeExists {
                        wallet.restore(revealed)
                    }
                    wallet.scanReveals = paid
                    _ = try await service.open(walletIndex: 0)
                case 7:
                    core.storeExists = false
                    restartApp()
                    wallet = core.willOpen()
                    wallet.scanReveals = paid
                    _ = try await service.open(walletIndex: 0)
                default:
                    guard random.next(3) == 0 else { continue }
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent("wallet0/floors/floors.json"))
                    core.storeExists = false
                    restartApp()
                    recordWasLost = true
                    // ldk-node's files went as well, else this looks like an update in place
                    settings.ldkNodeRan = false
                    wallet = core.willOpen()
                    wallet.scanReveals = paid
                    _ = try await service.open(walletIndex: 0)
                }
                if step > 2, step != 5 {
                    isRaised = try isRaised || floor() > floorBefore
                }
            }
            try await service.wipe(walletIndex: 0)
        }
        XCTAssertGreaterThan(addresses, 60, "the sequences hand out too little to say anything")
    }
}
