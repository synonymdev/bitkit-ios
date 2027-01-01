@testable import Bitkit
import BitkitCore
import XCTest

/// The address types that are off at the first scan of a store: which are loaded beside the others, when the look at them
/// can be decided, and what an interruption leaves.
final class OnchainOffTypesLookTests: XCTestCase {
    private var directory: URL!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var service: OnchainWalletService!
    private var activities: FakeActivityStore!

    private let taproot = OnchainAccount(addressType: .taproot)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-look-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        let log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        settings.ldkIndexes = [index("native_segwit", 3), index("taproot", 2)]
        floorStore = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") })
        activities = FakeActivityStore(now: settings.now)
        service = makeService()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeService() -> OnchainWalletService {
        OnchainWalletService(
            core: core.seam, environment: settings.seam, floorStore: floorStore, createdMark: settings.createdMark,
            pump: OnchainEventPump(environment: activities.environment)
        )
    }

    private func index(_ suffix: String, _ receive: UInt32?) -> OnchainLdkRevealIndex {
        OnchainLdkRevealIndex(storageSuffix: suffix, receiveIndex: receive, unidentifiedIndex: nil)
    }

    private func record() throws -> OnchainWalletFloors {
        try XCTUnwrap(floorStore.load(walletIndex: 0))
    }

    /// The first open after an update: the seed was used before this store.
    private func openUpdated() async throws -> FakeOnchainWallet {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        return wallet
    }

    private func loaded(_ wallet: FakeOnchainWallet) async throws -> Set<Bitkit.AddressType> {
        try await Set(wallet.listMonitoredAddressTypes().map(Bitkit.AddressType.init(core:)))
    }

    private func scans(_ wallet: FakeOnchainWallet) -> Int {
        wallet.calls.filter { $0.hasPrefix("fullScan") }.count
    }

    func testAUsedTypeThatIsOffIsPartOfTheOneScan() async throws {
        let wallet = try await openUpdated()
        try await service.sync()
        var types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit], "the first balance does not wait for it")
        let early = try await service.offTypesLook()
        XCTAssertNil(early)

        try await service.runOwedScan()
        types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit, .taproot], "a type without an index is not loaded")
        XCTAssertEqual(scans(wallet), 1)
        XCTAssertTrue(wallet.calls.contains("reveal taproot/0 to 2"))
        // The rest of the app does not take it for a type that is on
        let monitored = try await service.monitoredAddressTypes()
        XCTAssertEqual(monitored, [.nativeSegwit])
        let look = try await service.offTypesLook()
        XCTAssertEqual(look, OnchainOffTypesLook(types: [.taproot], beganAt: settings.now))
        let facts = try await service.facts()
        XCTAssertFalse(facts.scanOwed)
        XCTAssertTrue(facts.offTypesLookOwed, "no type can be switched off yet")
        XCTAssertFalse(try record().offTypesLooked)
    }

    func testATypeThatStaysOffIsUnloadedAndNotLookedAtAgain() async throws {
        let wallet = try await openUpdated()
        try await service.syncAndScan()
        try await service.endOffTypesLook()
        var types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit])
        XCTAssertTrue(try record().offTypesLooked)
        let facts = try await service.facts()
        XCTAssertFalse(facts.offTypesLookOwed)
        let look = try await service.offTypesLook()
        XCTAssertNil(look)

        try await service.syncAndScan()
        types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit])
        XCTAssertEqual(scans(wallet), 1)

        // Turned on later it needs a sync and no scan of its own: bitkit-core kept what the first one found
        let syncs = wallet.calls.filter { $0 == "sync" }.count
        try await service.addMonitoredAddressType(.taproot)
        settings.addressTypes = (.nativeSegwit, [.nativeSegwit, .taproot])
        try await service.syncAndScan()
        types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit, .taproot])
        XCTAssertEqual(scans(wallet), 1)
        XCTAssertEqual(wallet.calls.filter { $0 == "sync" }.count, syncs + 1)
    }

    func testATypeThatIsTurnedOnDuringTheLookStaysLoaded() async throws {
        for isSelected in [false, true] {
            try setUpWithError()
            let wallet = try await openUpdated()
            try await service.syncAndScan()
            if isSelected {
                try await service.setPrimaryAddressType(.taproot)
                settings.addressTypes = (.taproot, [.nativeSegwit, .taproot])
            } else {
                try await service.addMonitoredAddressType(.taproot)
                settings.addressTypes = (.nativeSegwit, [.nativeSegwit, .taproot])
            }
            let monitored = try await service.monitoredAddressTypes()
            XCTAssertEqual(Set(monitored), [.nativeSegwit, .taproot])
            let look = try await service.offTypesLook()
            XCTAssertEqual(look?.types, [])
            try await service.endOffTypesLook()
            let types = try await loaded(wallet)
            XCTAssertEqual(types, [.nativeSegwit, .taproot], "\(isSelected)")
        }
    }

    /// A backup can bring the setting before the wallet hears of it.
    func testATypeTheSettingsNameByNowIsNotUnloaded() async throws {
        let wallet = try await openUpdated()
        try await service.syncAndScan()
        settings.addressTypes = (.nativeSegwit, [.nativeSegwit, .taproot])
        let look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [])
        try await service.endOffTypesLook()
        let types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit, .taproot])
        let monitored = try await service.monitoredAddressTypes()
        XCTAssertEqual(Set(monitored), [.nativeSegwit, .taproot])
    }

    func testATypeThatGotMoneyMeanwhileOrCannotBeUnloadedLeavesTheLookOwed() async throws {
        let wallet = try await openUpdated()
        try await service.syncAndScan()
        wallet.accountBalances["taproot/0"] = (5, 0)
        do {
            try await service.endOffTypesLook()
            XCTFail("a type with money was unloaded")
        } catch is AddressTypeInUse {}
        wallet.accountBalances = [:]
        wallet.removeTypeError = OnchainWalletError.Persistence(reason: "broken")
        do {
            try await service.endOffTypesLook()
            XCTFail("the look ended")
        } catch OnchainWalletError.Persistence {}
        XCTAssertFalse(try record().offTypesLooked)
        var look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot])

        wallet.removeTypeError = nil
        try await service.endOffTypesLook()
        look = try await service.offTypesLook()
        XCTAssertNil(look)
    }

    func testEveryTypeThatIsOffIsLookedAtWhenTheIndexesCannotBeRead() async throws {
        settings.ldkReadError = OnchainWalletError.Connection(reason: "down")
        let wallet = try await openUpdated()
        try await service.syncAndScan()
        let types = try await loaded(wallet)
        XCTAssertEqual(types, Set(Bitkit.AddressType.allAddressTypes))
        let look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot, .nestedSegwit, .legacy])
    }

    /// The sync after the scan runs beside the look, which unloads the types that stay off.
    @MainActor
    func testATypeThatIsUnloadedDuringASyncIsNoFailedSync() async throws {
        let wallet = core.willOpen()
        let starter = OnchainWalletStarter(wallet: service, environment: OnchainWalletStarterEnvironment(
            allowsWork: { true }, addressTypes: { (.nativeSegwit, [.nativeSegwit]) }, reconcileAccounts: {},
            // No timer ends, so that nothing but the starter's own answer brings another sync
            sleep: { _ in try await Task.sleep(for: .seconds(3600)) }
        ))
        starter.start()
        starter.setInFront(true)
        await starter.ensureOpen()
        for _ in 0 ..< 500 where !starter.readiness.isOpen || starter.readiness.scanOwed || starter.readiness.scanRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
        await starter.sync()
        let look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot])
        XCTAssertFalse(starter.readiness.lastSyncFailed)

        let last = try XCTUnwrap(starter.readiness.lastSyncAt), hold = Hold()
        wallet.syncHold = hold
        starter.requestSync()
        await hold.waitUntilReached()
        try await service.endOffTypesLook()
        wallet.syncHold = nil
        hold.release()
        // Joins the sync that runs
        await starter.sync()
        XCTAssertFalse(starter.readiness.lastSyncFailed)
        XCTAssertGreaterThan(try XCTUnwrap(starter.readiness.lastSyncAt), last)
        await starter.stop()
    }

    /// An address of a contact may be of any type then. The look must not wait for the ledger.
    func testAnUnreadableLedgerOfReservedAddressesHoldsBackOnlyNewAddresses() async throws {
        settings.reservedError = FakeFailure()
        let wallet = try await openUpdated()
        try await service.syncAndScan()
        var types = try await loaded(wallet)
        XCTAssertEqual(types, Set(Bitkit.AddressType.allAddressTypes))
        let look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot, .nestedSegwit, .legacy])
        try await service.endOffTypesLook()

        try await service.syncAndScan()
        types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit])
        XCTAssertEqual(scans(wallet), 1, "each type is looked at once")
        XCTAssertTrue(try record().offTypesLooked)
        let facts = try await service.facts()
        XCTAssertFalse(facts.scanOwed)
        XCTAssertFalse(facts.offTypesLookOwed)
        do {
            _ = try await service.newAddress(account: nil)
            XCTFail("an address was handed out")
        } catch is OnchainReservedIndexesUnreadable {}

        settings.reservedError = nil
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 4)
    }

    func testATypeWithAChangeAddressOnlyOrAnUnreadableIndexIsLookedAt() async throws {
        var change = index("nested_segwit", nil)
        change.hasChangeIndex = true
        settings.ldkIndexes = [
            index("native_segwit", 3), index("taproot", nil), change, OnchainLdkRevealIndex(storageSuffix: "legacy", state: .unreadable(reason: "")),
        ]
        let wallet = try await openUpdated()
        try await service.syncAndScan()
        let types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit, .nestedSegwit, .legacy])
    }

    /// The node, still running beside the wallet, handed out the first address of a type that is off.
    func testATypeThatWasUsedSinceTheScanGetsAnotherOneWhileTheLookIsOwed() async throws {
        settings.ldkIndexes = [index("native_segwit", 3)]
        let wallet = try await openUpdated()
        try await service.syncAndScan()
        var types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit])
        XCTAssertEqual(scans(wallet), 1)

        settings.ldkIndexes.append(index("taproot", 2))
        try await service.importLdkIndexes(reread: true)
        XCTAssertEqual(try record().floors[taproot.floorKey], 2)
        var facts = try await service.facts()
        XCTAssertTrue(facts.scanOwed)

        try await service.sync()
        try await service.runOwedScan()
        types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit, .taproot])
        XCTAssertTrue(wallet.calls.contains("reveal taproot/0 to 2"))
        XCTAssertEqual(scans(wallet), 2)
        facts = try await service.facts()
        XCTAssertFalse(facts.scanOwed)
        let look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot])
    }

    func testAScanThatFailsLeavesTheLookOwed() async throws {
        let wallet = try await openUpdated()
        wallet.fullScanError = OnchainWalletError.Connection(reason: "down")
        try? await service.syncAndScan()
        var look = try await service.offTypesLook()
        XCTAssertNil(look)
        XCTAssertFalse(try record().offTypesLooked)

        wallet.fullScanError = nil
        try await service.syncAndScan()
        look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot])
    }

    func testAnAppThatDiedBeforeTheDecisionLoadsTheTypesAgainWithoutAnotherScan() async throws {
        _ = try await openUpdated()
        try await service.syncAndScan()

        service = makeService()
        let wallet = try await openUpdated()
        var facts = try await service.facts()
        XCTAssertTrue(facts.scanOwed, "the starter asks for the scan, which loads them")
        try await service.syncAndScan()
        facts = try await service.facts()
        XCTAssertFalse(facts.scanOwed)
        XCTAssertEqual(scans(wallet), 0)
        var look = try await service.offTypesLook()
        XCTAssertNil(look, "no sync has asked for the type since")
        try await service.sync()
        look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot])
    }

    func testATypeThatDoesNotLoadIsTriedAgainAtTheNextOpenAndHoldsUpOnlyTheLook() async throws {
        settings.ldkIndexes.append(index("legacy", 1))
        var wallet = try await openUpdated()
        wallet.addTypeErrors = ["legacy": OnchainWalletError.Persistence(reason: "broken")]
        for _ in 0 ..< OnchainWalletService.maxTypeLoads {
            let facts = try await service.facts()
            XCTAssertTrue(facts.scanOwed)
            let look = try await service.offTypesLook()
            XCTAssertNil(look)
            try await service.syncAndScan()
        }
        let facts = try await service.facts()
        XCTAssertFalse(facts.scanOwed, "the view is complete for what is loaded")
        XCTAssertTrue(facts.completeOnce)
        XCTAssertTrue(facts.offTypesLookOwed)
        var look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot])
        try await service.endOffTypesLook()
        XCTAssertFalse(try record().offTypesLooked)
        look = try await service.offTypesLook()
        XCTAssertNil(look)
        try await service.syncAndScan()
        let types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit], "the one that was decided is not loaded again")
        XCTAssertEqual(wallet.calls.filter { $0 == "addAddressType legacy" }.count, OnchainWalletService.maxTypeLoads)

        try await service.stop()
        wallet = try await openUpdated()
        try await service.syncAndScan()
        try await service.sync()
        look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot, .legacy])
        try await service.endOffTypesLook()
        XCTAssertTrue(try record().offTypesLooked)
    }

    func testTheLookWaitsForTheEventsOfTheScan() async throws {
        let wallet = try await openUpdated()
        wallet.acknowledgeError = OnchainWalletError.Persistence(reason: "broken")
        wallet.fullScanEvents = [OnchainEventPumpTests.received(1)]
        try await service.syncAndScan()
        var isUnapplied = try await service.hasUnappliedEvents()
        XCTAssertTrue(isUnapplied)
        var look = try await service.offTypesLook()
        XCTAssertNil(look)

        wallet.acknowledgeError = nil
        try await service.sync()
        isUnapplied = try await service.hasUnappliedEvents()
        XCTAssertFalse(isUnapplied)
        look = try await service.offTypesLook()
        XCTAssertEqual(look?.types, [.taproot])
    }

    func testALostStoreIsLookedAtAgainAndAWalletMadeHereNever() async throws {
        _ = try await openUpdated()
        try await service.syncAndScan()
        try await service.endOffTypesLook()
        try await service.stop()
        core.storeExists = false
        let wallet = try await openUpdated()
        try await service.syncAndScan()
        let types = try await loaded(wallet)
        XCTAssertEqual(types, [.nativeSegwit, .taproot])

        try setUpWithError()
        try settings.markCreated()
        let created = try await openUpdated()
        try await service.syncAndScan()
        let own = try await loaded(created)
        XCTAssertEqual(own, [.nativeSegwit])
        let look = try await service.offTypesLook()
        XCTAssertNil(look)
    }

    func testTheRecordKeepsTheLookAndTheUnusedTypes() throws {
        var floors = OnchainWalletFloors()
        floors.requiredGap = 1000
        XCTAssertTrue(floors.owesOffTypesLook)
        floors.offTypesLooked = true
        floors = floors.oweImport().imported(taproot, isUnused: true)
        let stored = try JSONDecoder().decode(OnchainWalletFloors.self, from: JSONEncoder().encode(floors))
        XCTAssertEqual(stored, floors)
        XCTAssertTrue(stored.isUnused(taproot))
        XCTAssertFalse(stored.owesOffTypesLook)
        XCTAssertTrue(stored.withLostStore().owesOffTypesLook)
        XCTAssertTrue(stored.withLostStore().isUnused(taproot))
        XCTAssertFalse(stored.withLostRecord().isUnused(taproot))
        XCTAssertFalse(stored.raise(taproot, to: 0).isUnused(taproot))
        let older = try JSONDecoder().decode(OnchainWalletFloors.self, from: Data(#"{"requiredGap":1000}"#.utf8))
        XCTAssertTrue(older.owesOffTypesLook)
    }
}
