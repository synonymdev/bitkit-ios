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

    private func raise(_ walletIndex: Int, _ account: OnchainAccount, to index: UInt32) throws {
        try store.update(walletIndex: walletIndex) { ($0 ?? OnchainWalletFloors()).raise(account, to: index) }
    }

    private func write(_ json: String, _ walletIndex: Int = 0) throws {
        try FileManager.default.createDirectory(at: fileUrl(walletIndex).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: fileUrl(walletIndex))
    }

    // MARK: - File

    func testAWalletWithoutAFileHasNoRecord() throws {
        XCTAssertNil(try store.load(walletIndex: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileUrl(0).path))
    }

    func testAFloorOnlyRises() throws {
        try raise(0, nativeSegwit, to: 5)
        try raise(0, nativeSegwit, to: 3)
        XCTAssertEqual(try store.load(walletIndex: 0)?.floorOf(nativeSegwit), 5)

        try raise(0, nativeSegwit, to: 6)
        XCTAssertEqual(try store.load(walletIndex: 0)?.floorOf(nativeSegwit), 6)
    }

    func testIndexZeroIsAFloor() throws {
        try raise(0, nativeSegwit, to: 0)
        XCTAssertEqual(try store.load(walletIndex: 0)?.floors, [nativeSegwit.floorKey: 0])
    }

    /// Test builds that ran ldk-node beside this wallet wrote two more fields.
    func testARecordWithFieldsThatAreGoneIsRead() throws {
        try write(#"{"floors":{"nativeSegwit:0":5},"importOwed":true,"isRestored":true,"nodeStarted":true,"refusedIndex":["legacy:0"]}"#)
        let record = try XCTUnwrap(store.load(walletIndex: 0))
        XCTAssertEqual(record.floorOf(nativeSegwit), 5)
        XCTAssertTrue(record.importOwed)
        XCTAssertTrue(record.isRestored)
        XCTAssertEqual(record.imported(nativeSegwit, isIndexed: true).indexed, [nativeSegwit.floorKey])
    }

    func testRecordsAreKeptPerWalletAndAccount() throws {
        let second = OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)
        try raise(0, nativeSegwit, to: 1)
        try raise(0, taproot, to: 2)
        try raise(0, second, to: 3)
        try raise(1, nativeSegwit, to: 9)

        XCTAssertEqual(try store.load(walletIndex: 0)?.floors, ["nativeSegwit:0": 1, "taproot:0": 2, "nativeSegwit:1": 3])
        XCTAssertEqual(try store.load(walletIndex: 1)?.floors, ["nativeSegwit:0": 9])
    }

    func testEveryFieldSurvivesANewStoreObject() throws {
        var record = OnchainWalletFloors(floors: ["taproot:0": 7], requiredGap: 50, scanned: ["taproot:0"], requestedGap: 200, walletTag: "tag")
        record.syncOwed = ["taproot:0"]
        record.scanEventsUnread = true
        try store.update(walletIndex: 0) { _ in record }

        let directory = try XCTUnwrap(directory)
        let reopened = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors.json") })
        XCTAssertEqual(try reopened.load(walletIndex: 0), record)
    }

    func testAnUpdateToNothingRemovesOneWalletsRecord() throws {
        try raise(0, nativeSegwit, to: 4)
        try raise(1, nativeSegwit, to: 5)

        try store.update(walletIndex: 0) { _ in nil }
        try store.update(walletIndex: 2) { _ in nil }

        XCTAssertNil(try store.load(walletIndex: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileUrl(0).path))
        XCTAssertEqual(try store.load(walletIndex: 1)?.floorOf(nativeSegwit), 5)
    }

    func testAFileThatMakesNoSenseStartsAgainAsALostRecord() throws {
        try raise(0, nativeSegwit, to: 4)
        try write("{ not json")

        XCTAssertEqual(try store.load(walletIndex: 0), .lost)

        // That is written, so a later record cannot look as if nothing was lost
        try raise(0, nativeSegwit, to: 1)
        let floors = try XCTUnwrap(store.load(walletIndex: 0))
        XCTAssertEqual(floors.requiredGap, 1000)
        XCTAssertTrue(floors.isScanOwed(nativeSegwit))
        XCTAssertEqual(floors.floorOf(nativeSegwit), 1)
    }

    func testAnEmptyOrShortenedFileIsNotTakenForAWalletWithoutARecord() throws {
        try write("")
        XCTAssertEqual(try store.load(walletIndex: 0), .lost)

        try store.update(walletIndex: 1) { _ in OnchainWalletFloors(floors: ["nativeSegwit:0": 4], requiredGap: 50) }
        let data = try Data(contentsOf: fileUrl(1))
        try data.prefix(data.count - 3).write(to: fileUrl(1))
        XCTAssertEqual(try store.load(walletIndex: 1), .lost)
    }

    func testAFileThatCannotBeReadThrowsAndIsLeftAlone() throws {
        try FileManager.default.createDirectory(at: fileUrl(0), withIntermediateDirectories: true)

        XCTAssertThrowsError(try store.load(walletIndex: 0))
        XCTAssertThrowsError(try raise(0, nativeSegwit, to: 1))
        XCTAssertThrowsError(try store.update(walletIndex: 0) { _ in nil })
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileUrl(0).path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testAFileWithFewerFieldsIsRead() throws {
        try write(#"{"floors":{"nativeSegwit:0":4}}"#)

        XCTAssertEqual(try store.load(walletIndex: 0), OnchainWalletFloors(floors: ["nativeSegwit:0": 4]))
    }

    func testAFloorOfAnUnknownAccountIsKept() throws {
        try write(#"{"floors":{"future:0":8,"taproot:0":4}}"#)

        try raise(0, taproot, to: 5)

        XCTAssertEqual(try store.load(walletIndex: 0)?.floors, ["future:0": 8, "taproot:0": 5])
    }

    func testAStopGapOutsideWhatAScanTakesIsBroughtIntoIt() throws {
        try write(#"{"floors":{},"requiredGap":5000}"#)
        try write(#"{"floors":{},"requiredGap":0}"#, 1)

        XCTAssertEqual(try store.load(walletIndex: 0)?.requiredGap, 1000)
        XCTAssertEqual(try store.load(walletIndex: 1)?.requiredGap, 1)
    }

    func testAWriteLeavesNoTemporaryFile() throws {
        try raise(0, nativeSegwit, to: 4)
        try raise(0, nativeSegwit, to: 5)
        let names = try FileManager.default.contentsOfDirectory(atPath: fileUrl(0).deletingLastPathComponent().path)
        XCTAssertEqual(names, ["floors.json"])
    }

    func testAWriteThatDiedBeforeItsRenameLeavesTheOldRecord() throws {
        try raise(0, nativeSegwit, to: 4)
        try Data("{ half a rec".utf8).write(to: fileUrl(0).appendingPathExtension("tmp"))

        XCTAssertEqual(try store.load(walletIndex: 0)?.floorOf(nativeSegwit), 4)
        try raise(0, nativeSegwit, to: 5)
        XCTAssertEqual(try store.load(walletIndex: 0)?.floorOf(nativeSegwit), 5)
    }

    func testAnUnchangedRecordIsNotWrittenAgain() throws {
        try raise(0, nativeSegwit, to: 4)
        let before = try FileManager.default.attributesOfItem(atPath: fileUrl(0).path)[.systemFileNumber] as? UInt64

        try raise(0, nativeSegwit, to: 4)
        try raise(0, nativeSegwit, to: 2)

        // A write puts a new file in place, so the same file number means there was none
        let after = try FileManager.default.attributesOfItem(atPath: fileUrl(0).path)[.systemFileNumber] as? UInt64
        XCTAssertNotNil(before)
        XCTAssertEqual(before, after)
    }

    func testTheFloorFileStaysInDeviceBackups() throws {
        try raise(0, nativeSegwit, to: 4)
        let values = try fileUrl(0).deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, false)
    }

    // MARK: - Record

    func testNoAccountOwesAScanWithoutARequiredGap() {
        let floors = OnchainWalletFloors()

        XCTAssertFalse(floors.isScanOwed(nativeSegwit))
        XCTAssertEqual(floors.scanned(stopGap: 1000, accounts: [nativeSegwit]), floors, "there is nothing to record")
    }

    func testAnAccountOwesAScanUntilOneThatLooksFarEnoughCoveredIt() {
        let floors = OnchainWalletFloors().requireGap(50)
        XCTAssertTrue(floors.isScanOwed(nativeSegwit))

        XCTAssertTrue(floors.scanned(stopGap: 49, accounts: [nativeSegwit]).isScanOwed(nativeSegwit))
        let scanned = floors.scanned(stopGap: 50, accounts: [nativeSegwit])
        XCTAssertFalse(scanned.isScanOwed(nativeSegwit))
        XCTAssertTrue(scanned.isScanOwed(taproot))
        XCTAssertTrue(scanned.isScanOwed(OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)))
        XCTAssertTrue(scanned.unscanned(nativeSegwit).isScanOwed(nativeSegwit))
        XCTAssertTrue(scanned.withLostStore().isScanOwed(nativeSegwit))
        XCTAssertEqual(scanned.withLostStore().requiredGap, 1000, "a lost store owes the recovery gap, whatever was required before")
        XCTAssertEqual(OnchainWalletFloors.lost, OnchainWalletFloors(requiredGap: 1000, importOwed: true))
    }

    func testTheRequiredGapOnlyRisesAndAWiderOneIsOwedAgain() {
        let scanned = OnchainWalletFloors().requireGap(200).scanned(stopGap: 200, accounts: [nativeSegwit])

        XCTAssertEqual(scanned.requireGap(50), scanned)
        XCTAssertEqual(scanned.requireGap(200), scanned)
        let wider = scanned.requireGap(1000)
        XCTAssertEqual(wider.requiredGap, 1000)
        XCTAssertTrue(wider.isScanOwed(nativeSegwit))
    }

    func testFloorsAboveALimitAreDroppedAndTheRecordCountsAsLost() {
        let floors = OnchainWalletFloors(floors: ["nativeSegwit:0": 9, "taproot:0": 11], requiredGap: 20, scanned: ["nativeSegwit:0"])

        XCTAssertEqual(floors.withoutFloorsAbove(11), floors)
        let cut = floors.withoutFloorsAbove(10)
        XCTAssertEqual(cut.floors, ["nativeSegwit:0": 9])
        XCTAssertEqual(cut.requiredGap, 1000)
        XCTAssertEqual(cut.scanned, [])
    }
}
