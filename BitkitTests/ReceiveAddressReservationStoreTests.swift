@testable import Bitkit
import LDKNode
import XCTest

private final class StoreHolder: @unchecked Sendable {
    weak var store: ReceiveAddressReservationStore?
}

final class ReceiveAddressReservationStoreTests: XCTestCase {
    private let bob = "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o"

    func testReservedAddressesStayOutOfReceiveAndAcrossABackupRestore() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [0, 1])
        let wallet = AddressWallet()
        defaults.set(AddressWallet.address(5), forKey: "onchainAddress")
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        let firstUnavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(0))
        let secondUnavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(1))
        let receiveUnavailable = await store.isUnavailableForReusableReceive(address: receive)
        XCTAssertEqual(receive, AddressWallet.address(2))
        XCTAssertTrue(firstUnavailable)
        XCTAssertTrue(secondUnavailable)
        XCTAssertFalse(receiveUnavailable)
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), AddressWallet.address(5), "An unreserved cached address stays")

        let snapshot = await store.backupSnapshot()
        XCTAssertEqual(snapshot, ["nativeSegwit": 1])
        let restoredWallet = AddressWallet()
        let restored = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: restoredWallet.operations)
        await restored.restoreBackup(snapshot)
        let restoredReceive = try await restored.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: restoredWallet.derive)
        XCTAssertFalse([AddressWallet.address(0), AddressWallet.address(1)].contains(restoredReceive))
        let restoredUnavailable = await restored.isUnavailableForReusableReceive(address: AddressWallet.address(1))
        XCTAssertTrue(restoredUnavailable, "An address under a restored ceiling stays out of Receive")
    }

    func testARequestsAddressIsNeverOfferedAgainEitherSideOfARestore() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        var changes = 0
        let observation = ReceiveAddressReservationStore.walletBackupDataChangedPublisher.sink { changes += 1 }

        let first = try await store.requestAddress(addressType: .nativeSegwit, derive: wallet.derive)
        observation.cancel()
        XCTAssertGreaterThan(changes, 0, "A new reservation reaches the wallet backup")
        let second = try await store.requestAddress(addressType: .nativeSegwit, derive: wallet.derive)
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        XCTAssertEqual(Set([first, second, receive]).count, 3)
        let isUnavailable = await store.isUnavailableForReusableReceive(address: first)
        XCTAssertTrue(isUnavailable)

        // Neither request was paid, so the restored wallet's sync finds nothing at their addresses.
        let snapshot = await store.backupSnapshot()
        let restoredWallet = AddressWallet()
        let restored = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: restoredWallet.operations)
        await restored.restoreBackup(snapshot)
        let nextRequest = try await restored.requestAddress(addressType: .nativeSegwit, derive: restoredWallet.derive)
        let nextReceive = try await restored.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: restoredWallet.derive)

        XCTAssertTrue(Set([first, second]).isDisjoint(with: [nextRequest, nextReceive]))
        XCTAssertNotEqual(nextRequest, nextReceive)
    }

    func testARequestNeverTakesTheAddressReceiveShows() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set(AddressWallet.address(0), forKey: "onchainAddress")
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let request = try await store.requestAddress(addressType: .nativeSegwit, derive: wallet.derive)

        XCTAssertEqual(request, AddressWallet.address(1))
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), AddressWallet.address(0))
    }

    func testEveryMonitoredTypeIsRevealedUpToItsHighestReservedAddress() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set("nativeSegwit", forKey: "selectedAddressType")
        defaults.set("nativeSegwit,taproot", forKey: "addressTypesToMonitor")
        let revealed = Revealed()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { addressType, index in AddressWallet.address(index, addressType: addressType) },
            reveal: { addressType, index, _ in await revealed.add("\(addressType.stringValue) \(index)") }
        ))
        await store.restoreBackup(["taproot": 7, "legacy": 3, "nativeSegwit": 2])

        await store.revealReserved()

        let reveals = await revealed.all
        XCTAssertEqual(reveals.sorted(), ["nativeSegwit 2", "taproot 7"], "A type the wallet doesn't monitor stays as it is")
    }

    func testAWipeDuringTheRevealStopsItBeforeTheNextType() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set("nativeSegwit", forKey: "selectedAddressType")
        defaults.set("nativeSegwit,taproot", forKey: "addressTypesToMonitor")
        let revealed = Revealed()
        let holder = StoreHolder()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { addressType, index in AddressWallet.address(index, addressType: addressType) },
            reveal: { addressType, index, isCurrent in
                await revealed.add("\(addressType.stringValue) \(index)")
                await holder.store?.clear()
                XCTAssertFalse(isCurrent(), "The wiped wallet's reveal is no longer current")
            }
        ))
        holder.store = store
        await store.restoreBackup(["taproot": 7, "nativeSegwit": 2])

        await store.revealReserved()

        let reveals = await revealed.all
        XCTAssertEqual(reveals.count, 1, "Nothing more is revealed once the wallet was wiped")
    }

    func testTheReservedCheckWalksTheRestoredCeilingAndExplicitIndexesOnceEach() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [1, 2, 4], restoredCeiling: 2)
        let resolved = ResolvedIndexes()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { addressType, index in
                await resolved.add(index)
                return AddressWallet.address(index, addressType: addressType)
            },
            reveal: { _, _, _ in }
        ))

        let freeUnavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(3))
        let freeWalk = await resolved.take()
        let underCeiling = await store.isUnavailableForReusableReceive(address: AddressWallet.address(1))
        let explicitAbove = await store.isUnavailableForReusableReceive(address: AddressWallet.address(4))

        XCTAssertFalse(freeUnavailable)
        XCTAssertEqual(freeWalk, [0, 1, 2, 4], "The ceiling's range, then only the explicit indexes above it")
        XCTAssertTrue(underCeiling)
        XCTAssertTrue(explicitAbove)
    }

    func testACallerCancelledDuringTheWalkNeverCallsTheAddressFree() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [], restoredCeiling: 0)
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { addressType, index in
                enteredContinuation.yield()
                try? await Task.sleep(for: .seconds(30))
                return AddressWallet.address(index, addressType: addressType)
            },
            reveal: { _, _, _ in }
        ))

        let check = Task { await store.isUnavailableForReusableReceive(address: AddressWallet.address(7)) }
        for await _ in entered {
            break
        }
        check.cancel()
        let unavailable = await check.value

        XCTAssertTrue(unavailable, "Cancelled in the last resolve, the address still counts as unavailable")
    }

    func testAReservedIndexThatCantBeResolvedNeverLetsTheAddressCountAsFree() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [3])
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { _, _ in throw URLError(.notConnectedToInternet) },
            reveal: { _, _, _ in }
        ))

        let unavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(7))

        XCTAssertTrue(unavailable, "A stopped node can't say which address is reserved, so none is offered")
    }

    func testOlderBackupCannotReleaseKnownPublicExclusions() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [0, 1])
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)
        defaults.set([AddressWallet.address(8)], forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey)
        let originalFloor = await store.backupSnapshot()
        for incoming in [nil, ["nativeSegwit": UInt32(0)]] {
            defaults.set(AddressWallet.address(0), forKey: "onchainAddress")
            await store.restoreBackup(incoming, legacyPublicAddresses: [AddressWallet.address(9)])
            let retainedFloor = await store.backupSnapshot()
            let retainedLegacy = await store.legacyPublicAddressesSnapshot()
            XCTAssertEqual(retainedFloor, originalFloor)
            XCTAssertEqual(retainedLegacy, [AddressWallet.address(8), AddressWallet.address(9)])
            XCTAssertNil(defaults.string(forKey: "onchainAddress"))
        }
        await store.restoreBackup(nil)
        let wallet = AddressWallet()
        let restarted = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        let receive = try await restarted.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        XCTAssertFalse([AddressWallet.address(0), AddressWallet.address(1)].contains(receive))
        let retainedLegacy = await restarted.legacyPublicAddressesSnapshot()
        XCTAssertEqual(retainedLegacy, [AddressWallet.address(8), AddressWallet.address(9)])
    }

    func testLegacyPublicAddressIsExcludedFromReceive() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        await store.restoreBackup(nil, legacyPublicAddresses: [AddressWallet.address(0)])

        let unavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(0))
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        XCTAssertTrue(unavailable)
        XCTAssertEqual(receive, AddressWallet.address(1))
        let floor = await store.backupSnapshot()
        XCTAssertEqual(floor, ["nativeSegwit": 0], "The skipped legacy index is kept in the backup floor")
        let legacy = await store.legacyPublicAddressesSnapshot()
        XCTAssertEqual(legacy, [AddressWallet.address(0)])
    }

    func testExistingPaykitLedgerRemainsCompatible() async throws {
        let defaults = try makeIsolatedDefaults()
        let oldLedger: [String: Any] = [
            "version": 1,
            "reservedReceiveIndexesByAddressType": ["nativeSegwit": [0]],
            "contactAssignments": [bob: ["addressType": "nativeSegwit", "receiveIndex": 0]],
            "contactAssignmentHistory": [:],
            "restoredReservedReceiveIndexCeilingsByAddressType": [:],
            "publicAssignments": ["pubky" + String(repeating: "y", count: 52): ["addressType": "nativeSegwit", "receiveIndex": 0]],
        ]
        try defaults.set(JSONSerialization.data(withJSONObject: oldLedger), forKey: "privatePaykitAddressReservations")
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let unavailable = await store.isUnavailableForReusableReceive(address: AddressWallet.address(0))
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        let snapshot = await store.backupSnapshot()
        XCTAssertTrue(unavailable)
        XCTAssertNotEqual(receive, AddressWallet.address(0))
        XCTAssertEqual(snapshot, ["nativeSegwit": 0])
    }

    func testClearReleasesReservationsAndLegacyAddresses() async throws {
        let defaults = try makeIsolatedDefaults()
        try seedLedger(defaults, reservedIndexes: [0])
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: AddressWallet().operations)
        await store.restoreBackup(nil, legacyPublicAddresses: [AddressWallet.address(3)])

        await store.clear()

        let snapshot = await store.backupSnapshot()
        let legacy = await store.legacyPublicAddressesSnapshot()
        XCTAssertNil(snapshot)
        XCTAssertNil(legacy)
        XCTAssertNil(defaults.data(forKey: "privatePaykitAddressReservations"))
    }

    func testReservationChangesMarkTheWalletBackup() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)
        defaults.set([AddressWallet.address(0)], forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey)
        var changes = 0
        let observation = ReceiveAddressReservationStore.walletBackupDataChangedPublisher.sink { changes += 1 }
        defer { observation.cancel() }

        _ = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        XCTAssertGreaterThanOrEqual(changes, 1, "Reserving a skipped legacy address changes the wallet backup")

        let changesBeforeClear = changes
        await store.clear()
        XCTAssertGreaterThan(changes, changesBeforeClear, "Releasing reservations changes the wallet backup")
    }

    func testThePublicAddressStaysUntilUsedAndNeverComesBackToReceive() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        defaults.set(AddressWallet.address(0), forKey: "onchainAddress")
        await wallet.reveal(0)
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let first = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        let again = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        XCTAssertEqual(first, AddressWallet.address(1), "The cached Receive address is never published")
        XCTAssertEqual(again, first)
        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)
        let unavailable = await store.isUnavailableForReusableReceive(address: first)
        XCTAssertNotEqual(receive, first)
        XCTAssertTrue(unavailable)

        await wallet.use(first)
        let rotated = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        XCTAssertNotEqual(rotated, first)
        let kept = try await store.publicAddress(for: bob, addressType: .taproot) { _ in true }
        XCTAssertEqual(kept, rotated, "A new Receive type leaves a monitored public address in place")
        let switched = try await store.publicAddress(for: bob, addressType: .taproot) { $0 != .nativeSegwit }
        XCTAssertEqual(switched, AddressWallet.address(4, addressType: .taproot))
        let snapshot = await store.backupSnapshot()
        XCTAssertEqual(snapshot?["nativeSegwit"], 3)
    }

    func testTheSelectedTypesPublicAddressStaysThoughItIsOutOfTheMonitoredList() async throws {
        let defaults = try makeIsolatedDefaults()
        // As a restore can leave it: the node monitors the selected type, which the list leaves out.
        defaults.set("taproot", forKey: "selectedAddressType")
        defaults.set("nativeSegwit", forKey: "addressTypesToMonitor")
        let wallet = AddressWallet()
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: wallet.operations)

        let first = try await store.publicAddress(for: bob)
        let again = try await store.publicAddress(for: bob)

        XCTAssertEqual(again, first, "An unused address of the selected type is kept, not replaced at each sync")
    }

    func testANewPublicAddressSkipsOneAlreadyUsed() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        // Restored history the wallet's sync has not reached yet.
        await wallet.use(AddressWallet.address(0))

        let published = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }

        XCTAssertEqual(published, AddressWallet.address(1))
    }

    func testReceiveSkipsAnAddressAlreadyUsed() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        // Restored history the wallet's sync has not reached yet.
        await wallet.use(AddressWallet.address(0))

        let receive = try await store.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: wallet.derive)

        XCTAssertEqual(receive, AddressWallet.address(1))
    }

    func testRotatedPublicAddressesStayOutOfReceiveAfterABackupRestore() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)
        let first = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        await wallet.use(first)
        let second = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        let snapshot = await store.backupSnapshot()

        let restoredWallet = AddressWallet()
        let restored = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: restoredWallet.operations)
        await restored.restoreBackup(snapshot)
        let receive = try await restored.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: restoredWallet.derive)
        XCTAssertFalse([first, second].contains(receive))
    }

    func testAPublicAddressForACallerNoLongerCurrentIsNeitherDerivedNorKept() async throws {
        let wallet = AddressWallet()
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: wallet.operations)

        do {
            _ = try await store.publicAddress(for: bob, addressType: .nativeSegwit, isMonitored: { _ in true }, isCurrent: { false })
            XCTFail("A caller no longer current gets no address")
        } catch is CancellationError {}
        let snapshot = await store.backupSnapshot()
        XCTAssertNil(snapshot?["nativeSegwit"])
        let derived = await wallet.derivedCount
        XCTAssertEqual(derived, 0, "Nothing was derived for a caller no longer current")
    }

    func testAClearWhileThePublicAddressResolvesKeepsNothingOfIt() async throws {
        let wallet = AddressWallet()
        var operations = wallet.operations
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        let derive = operations.derive
        operations.derive = { addressType, isCurrent in
            enteredContinuation.yield()
            for await _ in gate {
                break
            }
            return try await derive(addressType, isCurrent)
        }
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        let resolving = Task { try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true } }
        for await _ in entered {
            break
        }

        await store.clear()
        gateContinuation.yield()

        do {
            _ = try await resolving.value
            XCTFail("An address resolved across a clear is not kept")
        } catch is CancellationError {}
        let snapshot = await store.backupSnapshot()
        XCTAssertNil(snapshot?["nativeSegwit"])
    }

    func testAPublicAddressAnotherPhoneReservedMeanwhileIsSkipped() async throws {
        let wallet = AddressWallet()
        var operations = wallet.operations
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
        operations.isUsed = { address in
            if address == AddressWallet.address(0) {
                enteredContinuation.yield()
                for await _ in gate {
                    break
                }
            }
            return false
        }
        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: operations)
        let resolving = Task { try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true } }
        for await _ in entered {
            break
        }

        await store.mergeBackup(["nativeSegwit": 2], legacyPublicAddresses: [])
        gateContinuation.yield()

        let published = try await resolving.value
        XCTAssertEqual(published, AddressWallet.address(3), "The other phone may have handed out every address up to its highest")
    }

    func testAFailedUsageLookupNeitherRotatesNorReleasesThePublicAddress() async throws {
        let defaults = try makeIsolatedDefaults()
        let wallet = AddressWallet()
        var operations = wallet.operations
        let store = ReceiveAddressReservationStore(defaults: defaults, operations: operations)
        let first = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }

        operations.isUsed = { _ in throw URLError(.notConnectedToInternet) }
        let failing = ReceiveAddressReservationStore(defaults: defaults, operations: operations)
        do {
            _ = try await failing.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
            XCTFail("A failed lookup throws")
        } catch {}

        let again = try await store.publicAddress(for: bob, addressType: .nativeSegwit) { _ in true }
        let unavailable = await failing.isUnavailableForReusableReceive(address: first)
        XCTAssertEqual(again, first)
        XCTAssertTrue(unavailable)
    }

    private func makeIsolatedDefaults() throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
    }

    private func seedLedger(_ defaults: UserDefaults, reservedIndexes: [UInt32], restoredCeiling: UInt32? = nil) throws {
        let ledger: [String: Any] = [
            "version": 1,
            "reservedReceiveIndexesByAddressType": ["nativeSegwit": reservedIndexes],
            "contactAssignments": [:],
            "contactAssignmentHistory": [:],
            "restoredReservedReceiveIndexCeilingsByAddressType": restoredCeiling.map { ["nativeSegwit": $0] } ?? [:],
        ]
        try defaults.set(JSONSerialization.data(withJSONObject: ledger), forKey: "privatePaykitAddressReservations")
    }

    private actor Revealed {
        private(set) var all: [String] = []

        func add(_ reveal: String) {
            all.append(reveal)
        }
    }

    private actor ResolvedIndexes {
        private var indexes: [UInt32] = []

        func add(_ index: UInt32) {
            indexes.append(index)
        }

        func take() -> [UInt32] {
            defer { indexes = [] }
            return indexes
        }
    }

    /// Derives addresses the way LDK does: a reveal moves the next index past it.
    private actor AddressWallet {
        private var nextIndex: UInt32 = 0
        private var used: Set<String> = []
        private(set) var derivedCount = 0

        nonisolated var operations: ReceiveAddressReservationStore.AddressOperations {
            .init(
                resolve: { addressType, index in Self.address(index, addressType: addressType) },
                reveal: { _, index, _ in await self.reveal(index) },
                isUsed: { await self.isUsed($0) },
                derive: { addressType, _ in await self.next(addressType: addressType) }
            )
        }

        func use(_ address: String) {
            used.insert(address)
        }

        func isUsed(_ address: String) -> Bool {
            used.contains(address)
        }

        nonisolated var derive: ReceiveAddressReservationStore.Derive {
            { addressType, _ in await self.next(addressType: addressType) }
        }

        static func address(_ index: UInt32, addressType: LDKNode.AddressType = .nativeSegwit) -> String {
            let isMainnet = Env.network == .bitcoin
            let prefix: String = switch addressType {
            case .legacy: isMainnet ? "1" : "m"
            case .nestedSegwit: isMainnet ? "3" : "2"
            case .nativeSegwit: isMainnet ? "bc1q" : "bcrt1q"
            case .taproot: isMainnet ? "bc1p" : "bcrt1p"
            }
            return "\(prefix)reserved\(index)"
        }

        func next(addressType: LDKNode.AddressType) -> Bitkit.LightningService.AddressDerivationInfo {
            derivedCount += 1
            defer { nextIndex += 1 }
            return .init(address: Self.address(nextIndex, addressType: addressType), index: nextIndex)
        }

        func reveal(_ index: UInt32) {
            nextIndex = max(nextIndex, index + 1)
        }
    }
}
