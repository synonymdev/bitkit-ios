@testable import Bitkit
import XCTest

final class OnchainRevealFloorStoreTests: XCTestCase {
    private var directory: URL!
    private var store: OnchainRevealFloorStore!

    private let nativeSegwit = OnchainAccount(addressType: .nativeSegwit)
    private let taproot = OnchainAccount(addressType: .taproot)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("floors-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        store = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors.json") })
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func fileUrl(_ walletIndex: Int) -> URL {
        directory.appendingPathComponent("wallet\(walletIndex)/floors.json")
    }

    func testAWalletWithoutAFileHasNoFloorsAndIsComplete() throws {
        XCTAssertEqual(try store.load(walletIndex: 0), OnchainRevealFloors())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileUrl(0).path))
    }

    func testAFloorOnlyRises() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 5)
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 3)
        XCTAssertEqual(try store.load(walletIndex: 0).floors, [nativeSegwit: 5])

        try store.raise(walletIndex: 0, account: nativeSegwit, to: 6)
        XCTAssertEqual(try store.load(walletIndex: 0).floors, [nativeSegwit: 6])
    }

    func testIndexZeroIsAFloor() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 0)
        XCTAssertEqual(try store.load(walletIndex: 0).floors, [nativeSegwit: 0])
    }

    func testFloorsAreKeptPerWalletAndAccount() throws {
        let watchOnly = OnchainAccount(addressType: .nativeSegwit, accountIndex: 3)
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)
        try store.raise(walletIndex: 0, account: taproot, to: 9)
        try store.raise(walletIndex: 0, account: watchOnly, to: 999)
        try store.raise(walletIndex: 1, account: nativeSegwit, to: 1)

        XCTAssertEqual(try store.load(walletIndex: 0).floors, [nativeSegwit: 4, taproot: 9, watchOnly: 999])
        XCTAssertEqual(try store.load(walletIndex: 1).floors, [nativeSegwit: 1])
    }

    func testFloorsSurviveANewStoreObject() throws {
        try store.raise(walletIndex: 0, account: taproot, to: 7)
        let directory = try XCTUnwrap(directory)
        let reopened = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors.json") })
        XCTAssertEqual(try reopened.load(walletIndex: 0).floors, [taproot: 7])
    }

    func testAdoptKeepsTheFloorsOfTheSameWallet() throws {
        XCTAssertEqual(try store.adopt(walletIndex: 0, walletTag: "a").walletTag, "a")
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)

        let floors = try store.adopt(walletIndex: 0, walletTag: "a")
        XCTAssertEqual(floors.floors, [nativeSegwit: 4])
        XCTAssertEqual(floors.walletTag, "a")
    }

    func testAdoptTakesOverFloorsWrittenBeforeAnyWalletWasNamed() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)
        XCTAssertEqual(try store.adopt(walletIndex: 0, walletTag: "a").floors, [nativeSegwit: 4])
    }

    func testAdoptDropsTheFloorsOfAnotherWallet() throws {
        _ = try store.adopt(walletIndex: 0, walletTag: "a")
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 40)
        try store.setFullScanPending(walletIndex: 0, true)

        let floors = try store.adopt(walletIndex: 0, walletTag: "b")
        XCTAssertEqual(floors.floors, [:])
        XCTAssertEqual(floors.walletTag, "b")
        XCTAssertTrue(floors.isComplete)
        XCTAssertTrue(floors.isFullScanPending, "the store that was replaced still needs its scan")
        XCTAssertEqual(try store.load(walletIndex: 0), floors)
    }

    func testAnOwedScanKeepsItsWideGapWhenTheFloorsOfAnotherWalletAreDropped() throws {
        try FileManager.default.createDirectory(at: fileUrl(0).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"floors\":{},\"walletTag\":\"a\",\"isComplete\":false,\"isFullScanPending\":true}".utf8).write(to: fileUrl(0))

        let floors = try store.adopt(walletIndex: 0, walletTag: "b")
        XCTAssertTrue(floors.isFullScanPending)
        XCTAssertFalse(floors.isComplete)
    }

    func testAFloorNoWalletCanTakeIsSkippedAndTheFloorsCountAsIncomplete() throws {
        try FileManager.default.createDirectory(at: fileUrl(0).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"floors\":{\"taproot:0\":3,\"nativeSegwit:0\":2147483648,\"legacy:0\":2147483647}}".utf8).write(to: fileUrl(0))

        let floors = try store.load(walletIndex: 0)
        XCTAssertEqual(floors.floors, [taproot: 3, OnchainAccount(addressType: .legacy): 2_147_483_647])
        XCTAssertFalse(floors.isComplete)
    }

    func testAnOwedScanKeepsTheWiderStopGapUntilItIsCleared() throws {
        XCTAssertNil(try store.setFullScanPending(walletIndex: 0, true).fullScanStopGap)
        XCTAssertEqual(try store.setFullScanPending(walletIndex: 0, true, stopGap: 1000).fullScanStopGap, 1000)
        XCTAssertEqual(try store.setFullScanPending(walletIndex: 0, true, stopGap: 200).fullScanStopGap, 1000)
        XCTAssertEqual(try store.setFullScanPending(walletIndex: 0, true).fullScanStopGap, 1000)
        XCTAssertEqual(try store.adopt(walletIndex: 0, walletTag: "a").fullScanStopGap, 1000)
        XCTAssertEqual(try store.adopt(walletIndex: 0, walletTag: "b").fullScanStopGap, 1000)

        let cleared = try store.setFullScanPending(walletIndex: 0, false)
        XCTAssertFalse(cleared.isFullScanPending)
        XCTAssertNil(cleared.fullScanStopGap)
        XCTAssertEqual(try store.setFullScanPending(walletIndex: 0, true, stopGap: 200).fullScanStopGap, 200)
        XCTAssertNil(try store.setFullScanPending(walletIndex: 1, true, stopGap: 20).fullScanStopGap, "20 is bitkit-core's own gap")
    }

    func testThePendingFullScanIsStored() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 2)
        try store.setFullScanPending(walletIndex: 0, true)
        XCTAssertTrue(try store.load(walletIndex: 0).isFullScanPending)
        XCTAssertEqual(try store.load(walletIndex: 0).floors, [nativeSegwit: 2])

        try store.setFullScanPending(walletIndex: 0, false)
        XCTAssertFalse(try store.load(walletIndex: 0).isFullScanPending)
    }

    func testClearRemovesOneWalletsFloors() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)
        try store.raise(walletIndex: 1, account: nativeSegwit, to: 8)

        try store.clear(walletIndex: 0)
        try store.clear(walletIndex: 0)

        XCTAssertEqual(try store.load(walletIndex: 0), OnchainRevealFloors())
        XCTAssertEqual(try store.load(walletIndex: 1).floors, [nativeSegwit: 8])
    }

    func testAFileThatMakesNoSenseStartsAgainMarkedIncomplete() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)
        try Data("{\"floors\":".utf8).write(to: fileUrl(0))

        let floors = try store.load(walletIndex: 0)
        XCTAssertEqual(floors.floors, [:])
        XCTAssertFalse(floors.isComplete)

        // The mark is on disk and stays through later writes
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 1)
        _ = try store.adopt(walletIndex: 0, walletTag: "a")
        let later = try store.load(walletIndex: 0)
        XCTAssertFalse(later.isComplete)
        XCTAssertEqual(later.floors, [nativeSegwit: 1])
    }

    func testAnEmptyFileIsNotTakenForAWalletWithoutFloors() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)
        try Data().write(to: fileUrl(0))
        XCTAssertFalse(try store.load(walletIndex: 0).isComplete)
    }

    func testAFileThatCannotBeReadThrowsAndIsLeftAlone() throws {
        // A directory where the file should be: reading fails, and it is not a missing file
        try FileManager.default.createDirectory(at: fileUrl(0), withIntermediateDirectories: true)

        XCTAssertThrowsError(try store.load(walletIndex: 0))
        XCTAssertThrowsError(try store.raise(walletIndex: 0, account: nativeSegwit, to: 1))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileUrl(0).path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testAFileWithFewerFieldsIsRead() throws {
        try FileManager.default.createDirectory(at: fileUrl(0).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"floors\":{\"taproot:0\":3,\"nativeSegwit:2\":11}}".utf8).write(to: fileUrl(0))

        let floors = try store.load(walletIndex: 0)
        XCTAssertEqual(floors.floors, [taproot: 3, OnchainAccount(addressType: .nativeSegwit, accountIndex: 2): 11])
        XCTAssertTrue(floors.isComplete)
        XCTAssertFalse(floors.isFullScanPending)
        XCTAssertNil(floors.walletTag)
    }

    func testAFloorOfAnUnknownAccountIsSkippedAndKeptInTheFile() throws {
        try FileManager.default.createDirectory(at: fileUrl(0).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"floors\":{\"taproot:0\":3,\"future:0\":8}}".utf8).write(to: fileUrl(0))

        XCTAssertEqual(try store.load(walletIndex: 0).floors, [taproot: 3])
        try store.raise(walletIndex: 0, account: taproot, to: 4)

        let written = try XCTUnwrap(String(data: Data(contentsOf: fileUrl(0)), encoding: .utf8))
        XCTAssertTrue(written.contains("\"future:0\":8"), written)
        XCTAssertTrue(written.contains("\"taproot:0\":4"), written)
    }

    func testAWriteLeavesNoTemporaryFile() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 5)
        let names = try FileManager.default.contentsOfDirectory(atPath: fileUrl(0).deletingLastPathComponent().path)
        XCTAssertEqual(names, ["floors.json"])
    }

    func testAnUnchangedFloorIsNotWrittenAgain() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)
        let before = try FileManager.default.attributesOfItem(atPath: fileUrl(0).path)[.systemFileNumber] as? UInt64

        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 2)

        // A write puts a new file in place, so the same file number means there was none
        let after = try FileManager.default.attributesOfItem(atPath: fileUrl(0).path)[.systemFileNumber] as? UInt64
        XCTAssertNotNil(before)
        XCTAssertEqual(before, after)
    }

    func testTheFloorFileStaysInDeviceBackups() throws {
        try store.raise(walletIndex: 0, account: nativeSegwit, to: 4)
        let values = try fileUrl(0).deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, false)
    }
}
