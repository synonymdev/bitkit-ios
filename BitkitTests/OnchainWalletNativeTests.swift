@testable import Bitkit
import BitkitCore
import Network
import XCTest

/// `OnchainWalletService` on the real bitkit-core library, with a store in a temporary folder and no server: opening
/// and deriving addresses need none. The seed is the public BIP84 test vector.
final class OnchainWalletNativeTests: XCTestCase {
    private static let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    private static let otherMnemonic = "legal winner thank year wave sausage worth useful legal winner thank yellow"
    private static let firstReceive = "bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu"
    private static let secondReceive = "bc1qnjg0jd8228aq7egyzacy8cys3knf9xvrerkf9g"
    private static let firstChange = "bc1q8c6fshw2dlwun7ekn9qwf37cu2rn755upcp6el"
    /// Nothing listens there, so a call that needs the server fails at once.
    private static let unreachableServer = "tcp://127.0.0.1:1"

    private var serverUrl = OnchainWalletNativeTests.unreachableServer

    private var directory: URL!
    private var handles: Handles!
    /// What the read of ldk-node's indexes answers.
    private let ldkIndexes = LdkIndexes()
    private var service: OnchainWalletService!

    private let nativeSegwit = OnchainAccount(addressType: .nativeSegwit)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-native-\(UUID().uuidString)")
        handles = Handles()
        try createdMark.write(walletIndex: 0, mnemonic: Self.mnemonic, passphrase: nil)
        service = makeService(mnemonic: Self.mnemonic)
    }

    override func tearDown() async throws {
        try? await service.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private var storeUrl: URL {
        directory.appendingPathComponent("onchain")
    }

    private var storeFile: URL {
        storeUrl.appendingPathComponent("onchain_wallet.sqlite")
    }

    private var createdMark: OnchainCreatedMark {
        let url = directory.appendingPathComponent("created/mark")
        return OnchainCreatedMark(fileUrl: { _ in url })
    }

    private func makeService(mnemonic: String) -> OnchainWalletService {
        let storeUrl = storeUrl
        let floorsUrl = directory.appendingPathComponent("floors/reveal-floors.json")
        let createdMark = createdMark
        let live = OnchainWalletCore.live(network: .bitcoin)
        let handles = handles!
        let ldkIndexes = ldkIndexes
        let serverUrl = serverUrl
        let core = OnchainWalletCore(
            open: { mnemonic, passphrase, config, electrumUrl, storagePath in
                let wallet = try await live.open(mnemonic, passphrase, config, electrumUrl, storagePath)
                handles.add(wallet)
                return wallet
            },
            deleteStore: live.deleteStore,
            storeExists: live.storeExists,
            addressBalanceSats: live.addressBalanceSats
        )
        let environment = OnchainWalletEnvironment(
            isRestorePending: { false },
            mnemonic: { _ in mnemonic },
            passphrase: { _ in nil },
            addressTypes: { (.nativeSegwit, [.nativeSegwit]) },
            watchOnlyAccounts: { _ in [] },
            reservedIndexes: { [:] },
            electrumUrl: { serverUrl },
            storeUrl: { _ in storeUrl },
            prepareStoreDirectory: { try OnchainWalletStorage.prepareDirectory($0, isBackedUp: false) },
            ldkNodeRan: { _ in false },
            readLdkIndexes: { _, suffixes, _, _ in
                let indexes = ldkIndexes.value
                let named = Set(indexes.map(\.storageSuffix))
                return indexes + suffixes.filter { !named.contains($0) }.map { OnchainLdkRevealIndex(storageSuffix: $0, state: .absent) }
            }
        )
        return OnchainWalletService(
            core: core,
            environment: environment,
            floorStore: OnchainRevealFloorStore(fileUrl: { _ in floorsUrl }),
            createdMark: createdMark
        )
    }

    func testAddressesFollowBip84AndTheNextOneSurvivesAReopen() async throws {
        let opened = try await service.open(walletIndex: 0)
        XCTAssertFalse(opened.replacedCorruptStore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeFile.path))

        let first = try await service.newAddress(account: nil)
        XCTAssertEqual(first, OnchainAddress(address: Self.firstReceive, index: 0, keychain: .receive))
        let change = try await service.addressAt(account: nativeSegwit, keychain: .change, index: 0)
        XCTAssertEqual(change.address, Self.firstChange)
        let balance = try await service.balance()
        XCTAssertEqual(balance, OnchainBalance(totalSats: 0, spendableSats: 0))
        let monitored = try await service.monitoredAddressTypes()
        XCTAssertEqual(monitored, [.nativeSegwit])

        try await service.stop()
        let stopped = try XCTUnwrap(handles.all.last)
        do {
            _ = try await stopped.balance()
            XCTFail("a stopped wallet answered")
        } catch OnchainWalletError.WalletStopped {}

        let reopened = try await service.open(walletIndex: 0)
        XCTAssertFalse(reopened.replacedCorruptStore)
        XCTAssertNil(reopened.owedScanStopGap)
        let second = try await service.newAddress(account: nil)
        XCTAssertEqual(second, OnchainAddress(address: Self.secondReceive, index: 1, keychain: .receive))
    }

    /// The receive screen asks for an address at any time, and the starter syncs every 10 s.
    func testAnAddressDoesNotWaitForASyncThatHangs() async throws {
        let server = try NWListener(using: .tcp, on: .any)
        let connected = expectation(description: "the sync reached the server")
        connected.assertForOverFulfill = false
        let ready = expectation(description: "the server listens")
        let connections = Connections()
        // Takes the connection and never answers
        server.newConnectionHandler = {
            connections.add($0)
            $0.start(queue: .global())
            connected.fulfill()
        }
        server.stateUpdateHandler = {
            if case .ready = $0 {
                ready.fulfill()
            }
        }
        server.start(queue: .global())
        await fulfillment(of: [ready], timeout: 5)
        serverUrl = try "tcp://127.0.0.1:\(XCTUnwrap(server.port).rawValue)"
        let service = makeService(mnemonic: Self.mnemonic)
        self.service = service
        _ = try await service.open(walletIndex: 0)

        let isSyncing = Flag()
        let sync = Task {
            isSyncing.value = true
            _ = try? await service.sync()
            isSyncing.value = false
        }
        await fulfillment(of: [connected], timeout: 10)
        let first = try await service.newAddress(account: nil)
        let earlier = try await service.addressAt(account: nativeSegwit, keychain: .receive, index: 0)
        XCTAssertEqual(first.address, Self.firstReceive)
        XCTAssertEqual(earlier.address, Self.firstReceive)
        XCTAssertTrue(isSyncing.value, "The sync must still hang, or this shows nothing")

        connections.cancelAll()
        server.cancel()
        await sync.value
    }

    func testTheOpenStoreIsRefusedToASecondWalletUntilStop() async throws {
        _ = try await service.open(walletIndex: 0)

        let live = OnchainWalletCore.live(network: .bitcoin)
        let config = OnchainWalletService.walletConfig((.nativeSegwit, []))
        do {
            _ = try await live.open(Self.mnemonic, nil, config, Self.unreachableServer, storeUrl.path)
            XCTFail("the store was opened twice")
        } catch OnchainWalletError.StoreInUse {}
        do {
            try await live.deleteStore(storeUrl.path)
            XCTFail("an open store was deleted")
        } catch OnchainWalletError.StoreInUse {}

        try await service.stop()
        let second = try await live.open(Self.mnemonic, nil, config, Self.unreachableServer, storeUrl.path)
        try await second.stop()
    }

    func testAStoreOfAnotherSeedIsRefusedAndKept() async throws {
        _ = try await service.open(walletIndex: 0)
        _ = try await service.newAddress(account: nil)
        try await service.stop()
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: storeFile.path)[.size] as? UInt64)

        let other = makeService(mnemonic: Self.otherMnemonic)
        do {
            _ = try await other.open(walletIndex: 0)
            XCTFail("the store of another seed was opened")
        } catch {
            XCTAssertEqual(error as? OnchainWalletOpenError, .storeOfAnotherWallet, "\(error)")
        }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: storeFile.path)[.size] as? UInt64, size)

        // The store is still good for its own seed
        _ = try await service.open(walletIndex: 0)
        let next = try await service.newAddress(account: nil)
        XCTAssertEqual(next.address, Self.secondReceive)
    }

    func testAStoreThatIsNotADatabaseIsReplacedAndRevealedToTheFloors() async throws {
        _ = try await service.open(walletIndex: 0)
        _ = try await service.newAddress(account: nil)
        _ = try await service.newAddress(account: nil)
        try await service.stop()
        try Data(repeating: 0x5A, count: 8192).write(to: storeFile)

        let result = try await service.open(walletIndex: 0)

        XCTAssertTrue(result.replacedCorruptStore)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        try await assertRevealedToIndexOneAndNoNewAddress()
    }

    func testAStoreThatGoesMissingBeforeTheFirstAddressIsALostStore() async throws {
        _ = try await service.open(walletIndex: 0)
        try await service.stop()
        try FileManager.default.removeItem(at: storeFile)

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        do {
            _ = try await service.newAddress(account: nil)
            XCTFail("an address was handed out before the scan")
        } catch {
            XCTAssertTrue(error is OnchainWalletScanOwed, "\(error)")
        }
    }

    func testAStoreFileThatIsEmptyOrGoneIsALostStore() async throws {
        _ = try await service.open(walletIndex: 0)
        _ = try await service.newAddress(account: nil)
        _ = try await service.newAddress(account: nil)
        try await service.stop()

        // bitkit-core opens an empty file as a new store, without an error
        try Data().write(to: storeFile)
        let afterEmpty = try await service.open(walletIndex: 0)
        XCTAssertEqual(afterEmpty.owedScanStopGap, 1000)
        XCTAssertFalse(afterEmpty.replacedCorruptStore)
        try await assertRevealedToIndexOneAndNoNewAddress()
        try await service.stop()

        try FileManager.default.removeItem(at: storeFile)
        let afterGone = try await service.open(walletIndex: 0)
        XCTAssertEqual(afterGone.owedScanStopGap, 1000)
        try await assertRevealedToIndexOneAndNoNewAddress()
    }

    /// Index 0 and 1 were handed out before the store was lost. The new store is revealed up to them and hands out
    /// nothing until it has been scanned.
    private func assertRevealedToIndexOneAndNoNewAddress(file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await service.newAddress(account: nil)
            XCTFail("an address was handed out before the scan", file: file, line: line)
        } catch {
            XCTAssertTrue(error is OnchainWalletScanOwed, "\(error)", file: file, line: line)
        }
        let second = try await service.addressAt(account: nativeSegwit, keychain: .receive, index: 1)
        XCTAssertEqual(second.address, Self.secondReceive, file: file, line: line)
        // Asked past the service, the new store continues after the floor
        let wallet = try XCTUnwrap(handles.all.last, file: file, line: line)
        let next = try await wallet.newAddressInfoForAccount(addressType: .nativeSegwit, accountIndex: 0)
        XCTAssertEqual(next.index, 2, file: file, line: line)
    }

    func testAStopGapAboveWhatTheLibraryTakesIsNotPassedOn() async throws {
        try createdMark.delete(walletIndex: 0)
        _ = try await service.open(walletIndex: 0)
        let wallet = try XCTUnwrap(handles.all.last)
        let refusedGap = await Self.error { _ = try await wallet.fullScan(stopGap: 1001) }
        let noServer = await Self.error { _ = try await wallet.fullScan(stopGap: 1000) }
        XCTAssertNotEqual(refusedGap, noServer, "the library takes 1000 and refuses 1001")

        let owed = await Self.error { try await self.service.sync() }

        XCTAssertEqual(owed, noServer, "the owed scan fails for want of a server, not for its gap")
    }

    private static func error(_ work: () async throws -> Void) async -> String? {
        do {
            try await work()
            return nil
        } catch {
            return String(describing: error)
        }
    }

    func testALostStoreIsRevealedToAFloorPastWhatOneCallTakes() async throws {
        _ = try await service.open(walletIndex: 0)
        try await service.revealReceiveAddresses(account: nativeSegwit, toIndex: 25000)
        try await service.stop()
        try FileManager.default.removeItem(at: storeFile)

        let result = try await service.open(walletIndex: 0)

        XCTAssertEqual(result.owedScanStopGap, 1000)
        let wallet = try XCTUnwrap(handles.all.last)
        let next = try await wallet.newAddressInfoForAccount(addressType: .nativeSegwit, accountIndex: 0)
        XCTAssertEqual(next.index, 25001)
    }

    func testTheImportRevealsUpToAndIncludingTheIndexLdkNodeStored() async throws {
        // ldk-node's stored index is its last revealed one. Its own test data has, for this seed on mainnet, this
        // address at a stored index of 19 (vss-rust-client-ffi `src/ldk_onchain/vectors.json`, and bitkit-core's
        // pinned vectors).
        ldkIndexes.value = [OnchainLdkRevealIndex(storageSuffix: "native_segwit", receiveIndex: 19, unidentifiedIndex: nil)]
        try createdMark.delete(walletIndex: 0)
        let opened = try await service.open(walletIndex: 0)
        XCTAssertTrue(opened.importPending)
        await assertNoNewAddress { $0 is OnchainWalletScanOwed }

        try await service.importLdkIndexes()

        let pending = try await service.facts().importOwed
        XCTAssertFalse(pending)
        // The scan it owes needs a server; the import does not
        await assertNoNewAddress { $0 is OnchainWalletScanOwed }
        let last = try await service.addressAt(account: nativeSegwit, keychain: .receive, index: 19)
        XCTAssertEqual(last.address, "bc1q27yd7vz8m5kz230wuyncfe3pyazez6ah58yzy0")
        // Asked past the service: the store's next address is the one after ldk-node's last
        let wallet = try XCTUnwrap(handles.all.last)
        let next = try await wallet.newAddressInfoForAccount(addressType: .nativeSegwit, accountIndex: 0)
        XCTAssertEqual(next.index, 20)

        // After a stop the record and the store agree, and nothing is read again
        try await service.stop()
        ldkIndexes.value = []
        let reopened = try await service.open(walletIndex: 0)
        XCTAssertFalse(reopened.importPending)
        XCTAssertEqual(reopened.owedScanStopGap, 1000)
    }

    private func assertNoNewAddress(file: StaticString = #filePath, line: UInt = #line, _ isExpected: (Error) -> Bool) async {
        do {
            let address = try await service.newAddress(account: nil)
            XCTFail("index \(address.index) was handed out", file: file, line: line)
        } catch {
            XCTAssertTrue(isExpected(error), "\(error)", file: file, line: line)
        }
    }

    func testWipeRemovesTheStoreAndTheNextWalletStartsAtIndexZero() async throws {
        _ = try await service.open(walletIndex: 0)
        _ = try await service.newAddress(account: nil)

        try await service.wipe(walletIndex: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeFile.path))

        try createdMark.write(walletIndex: 0, mnemonic: Self.mnemonic, passphrase: nil)
        _ = try await service.open(walletIndex: 0)
        let first = try await service.newAddress(account: nil)
        XCTAssertEqual(first.address, Self.firstReceive)
    }
}

private final class LdkIndexes: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [OnchainLdkRevealIndex] = []

    var value: [OnchainLdkRevealIndex] {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class Handles: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [any OnchainWalletHandle] = []

    var all: [any OnchainWalletHandle] {
        lock.withLock { stored }
    }

    func add(_ handle: any OnchainWalletHandle) {
        lock.withLock { stored.append(handle) }
    }
}

private final class Connections: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [NWConnection] = []

    func add(_ connection: NWConnection) {
        lock.withLock { all.append(connection) }
    }

    func cancelAll() {
        lock.withLock { all.forEach { $0.cancel() } }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false

    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
