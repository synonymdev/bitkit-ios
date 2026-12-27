@testable import Bitkit
import BitkitCore
import XCTest

/// A store of another wallet that is moved out of the way: on real files, with every point at which the app can die.
final class OnchainStoreFilesTests: XCTestCase {
    private var directory: URL!
    private let store = "onchain_wallet.sqlite"
    private let moved = "onchain_wallet.other.sqlite"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    private func put(_ files: [String: String]) throws {
        for (name, text) in files {
            try Data(text.utf8).write(to: directory.appendingPathComponent(name))
        }
    }

    private func files() throws -> [String: String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).reduce(into: [:]) { result, name in
            result[name] = try String(decoding: Data(contentsOf: directory.appendingPathComponent(name)), as: UTF8.self)
        }
    }

    func testAStoreMovesWithItsJournalAndReplacesAnOlderOne() throws {
        try put([store: "new", store + "-journal": "new j", moved: "old", moved + "-journal": "old j", "else": "x"])
        try OnchainStoreFiles.moveStoreAside(directory.path)
        XCTAssertEqual(try files(), [moved: "new", moved + "-journal": "new j", "else": "x"])
    }

    func testAnOlderJournalDoesNotEndBesideAStoreWithoutOne() throws {
        try put([store: "new", moved: "old", moved + "-journal": "old j"])
        try OnchainStoreFiles.moveStoreAside(directory.path)
        XCTAssertEqual(try files(), [moved: "new"])
    }

    func testAMoveThatDiedBetweenItsRenamesIsFinishedByTheNext() throws {
        try put([store: "new", moved + "-journal": "new j"])
        try OnchainStoreFiles.moveStoreAside(directory.path)
        XCTAssertEqual(try files(), [moved: "new", moved + "-journal": "new j"])
    }

    func testWithoutAStoreNothingMoves() throws {
        try put([moved: "old", moved + "-journal": "old j"])
        try OnchainStoreFiles.moveStoreAside(directory.path)
        XCTAssertEqual(try files(), [moved: "old", moved + "-journal": "old j"])
        // Nor without a directory
        try OnchainStoreFiles.moveStoreAside(directory.path + "/none")
        try OnchainStoreFiles.deleteMovedStore(directory.path + "/none")
        try OnchainStoreFiles.deleteStrayMovedJournal(directory.path + "/none")
    }

    func testOnlyTheMovedFilesAreDeleted() throws {
        let own = [store: "own", store + "-journal": "own j", "else": "x"]
        try put(own.merging([moved: "old", moved + "-journal": "old j"]) { $1 })
        try OnchainStoreFiles.deleteStrayMovedJournal(directory.path)
        XCTAssertEqual(try files().count, 5, "the journal has its store")
        try OnchainStoreFiles.deleteMovedStore(directory.path)
        XCTAssertEqual(try files(), own)
        try put([moved + "-journal": "left"])
        try OnchainStoreFiles.deleteStrayMovedJournal(directory.path)
        XCTAssertEqual(try files(), own)
    }

    // MARK: - Through the service

    private func service(_ core: FakeOnchainCore, _ settings: FakeSettings) throws -> OnchainWalletService {
        let directory = try XCTUnwrap(directory)
        return OnchainWalletService(
            core: core.seam, environment: settings.seam,
            floorStore: OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("record\($0)/floors.json") }),
            createdMark: settings.createdMark
        )
    }

    /// Moves the test's directory to where the service keeps the store of wallet 0.
    private func useStoreDirectory(_ settings: FakeSettings) throws {
        directory = settings.seam.storeUrl(0)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func testAStoreOfAnotherWalletIsMovedAsideAndTheNextOpenOwesTheScan() async throws {
        let log = CallLog()
        let core = FakeOnchainCore(log: log)
        let settings = try FakeSettings(directory: XCTUnwrap(directory), log: log)
        let service = try service(core, settings)
        try useStoreDirectory(settings)
        try put([store: "other"])
        core.storeExists = true
        core.willFail(.SeedMismatch)
        do {
            _ = try await service.open(walletIndex: 0)
            XCTFail("a store of another seed was opened")
        } catch {
            XCTAssertEqual(error as? OnchainWalletOpenError, .storeOfAnotherWallet)
        }
        XCTAssertEqual(try files(), [store: "other"])

        try await service.moveStoreAside(walletIndex: 0)
        core.storeExists = false
        XCTAssertEqual(try files(), [moved: "other"])
        core.willOpen()
        let result = try await service.open(walletIndex: 0)
        XCTAssertEqual(result.owedScanStopGap, 1000)
        XCTAssertTrue(core.deletes.isEmpty)

        // Not under an open wallet
        do {
            try await service.moveStoreAside(walletIndex: 0)
            XCTFail("the store of an open wallet was moved")
        } catch {
            XCTAssertEqual(error as? OnchainWalletOpenError, .storeInUse)
        }

        // A wipe takes the moved store with it, after the wallet's own
        core.onDelete = { [self] in XCTAssertEqual(try? files(), [moved: "other"]) }
        try await service.wipe(walletIndex: 0)
        XCTAssertEqual(try files(), [:])
    }

    func testAWalletWhoseStopFailedKeepsItsStoreInPlace() async throws {
        let log = CallLog()
        let core = FakeOnchainCore(log: log)
        let settings = try FakeSettings(directory: XCTUnwrap(directory), log: log)
        let service = try service(core, settings)
        try useStoreDirectory(settings)
        try put([store: "own"])
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.stopError = OnchainWalletError.Timeout
        _ = try? await service.stop()
        do {
            try await service.moveStoreAside(walletIndex: 0)
            XCTFail("moved under a wallet that may still use it")
        } catch {
            XCTAssertEqual(error as? OnchainWalletOpenError, .storeInUse)
        }
        XCTAssertEqual(try files(), [store: "own"])
        wallet.stopError = nil
        try await service.moveStoreAside(walletIndex: 0)
        XCTAssertEqual(try files(), [moved: "own"])
    }

    func testAReplacedOrLostStoreLeavesNoJournalOfAMoveThatDied() async throws {
        for isCorrupt in [true, false] {
            try setUpWithError()
            let log = CallLog()
            let core = FakeOnchainCore(log: log)
            let settings = try FakeSettings(directory: XCTUnwrap(directory), log: log)
            let service = try service(core, settings)
            try useStoreDirectory(settings)
            try put([moved + "-journal": "left"])
            core.storeExists = isCorrupt
            if isCorrupt {
                core.willFail(.StoreCorrupt(reason: "bad"))
            }
            core.willOpen()
            _ = try await service.open(walletIndex: 0)
            XCTAssertEqual(try files(), [:], "\(isCorrupt)")
        }
    }
}
