@testable import Bitkit
import SQLite3
import XCTest

@MainActor
final class SparkStorageTests: XCTestCase {
    private struct Interrupted: Error {}

    private var root: URL!
    private var storage: SparkStorage!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("spark-storage-\(UUID().uuidString)")
        storage = storage(walletIndex: 0)
    }

    override func tearDown() async throws {
        SparkStorage.sharedDirectoriesInUse = []
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    func testMovesTheDatabaseWithWhatOnlyItsWalHolds() throws {
        try writeDatabaseWithOpenWal(in: storage.sharedDirectory)
        XCTAssertEqual(
            try Set(contents(storage.sharedDirectory).keys), ["storage.sql", "storage.sql-wal", "storage.sql-shm"]
        )

        XCTAssertEqual(try storage.prepare(), storage.directory)

        XCTAssertFalse(exists(storage.sharedDirectory))
        XCTAssertEqual(try readRows(in: storage.directory), ["leaf-1", "leaf-2"])
    }

    func testCopiesTheDatabaseWhenItCannotBeRenamed() throws {
        try writeDatabaseWithOpenWal(in: storage.sharedDirectory)
        storage.rename = { _, _ in throw POSIXError(.EXDEV) }

        XCTAssertEqual(try storage.prepare(), storage.directory)

        XCTAssertFalse(exists(storage.sharedDirectory))
        XCTAssertEqual(try readRows(in: storage.directory), ["leaf-1", "leaf-2"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage.directory.deletingLastPathComponent().path), ["spark"])
    }

    func testFinishesACopyInterruptedHalfway() throws {
        let files = try writeFiles(in: storage.sharedDirectory)
        let staging = storage.directory.appendingPathExtension("moving")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: staging.appendingPathComponent("storage.sql"))
        storage.rename = { _, _ in throw POSIXError(.EXDEV) }

        XCTAssertEqual(try storage.prepare(), storage.directory)

        XCTAssertEqual(try contents(storage.directory), files)
        XCTAssertFalse(exists(storage.sharedDirectory))
        XCTAssertFalse(exists(staging))
    }

    func testTakesTheDatabaseOfAnOlderVersionThatRanAfterTheMove() throws {
        for rename in [storage.rename, { _, _ in throw POSIXError(.EXDEV) }] {
            relaunch()
            try writeFiles(in: storage.directory, tag: "earlier wallet")
            let files = try writeFiles(in: storage.sharedDirectory, tag: "restored wallet")
            storage.rename = rename

            XCTAssertEqual(try storage.prepare(), storage.directory)

            XCTAssertEqual(try contents(storage.directory), files)
            XCTAssertFalse(exists(storage.sharedDirectory))
        }
    }

    func testCleansUpACopiedDatabaseWhoseDeletionWasInterrupted() throws {
        let files = try writeFiles(in: storage.directory)
        let copied = storage.sharedDirectory.appendingPathExtension("moved")
        try FileManager.default.createDirectory(at: copied, withIntermediateDirectories: true)
        try Data("rest".utf8).write(to: copied.appendingPathComponent("storage.sql-wal"))

        XCTAssertEqual(try storage.prepare(), storage.directory)

        XCTAssertEqual(try contents(storage.directory), files)
        XCTAssertFalse(exists(copied))
    }

    func testANewWalletNeverOpensAnEarlierWalletsDatabase() async throws {
        let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let live = SparkStorage(walletIndex: 7)
        snapshotAppDefaultsDomain()
        try? Keychain.delete(key: .bip39Mnemonic(index: 7))
        defer {
            try? live.delete()
            try? Keychain.delete(key: .bip39Mnemonic(index: 7))
        }

        try writeFiles(in: live.directory, tag: "earlier wallet")
        _ = try await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: 7)
        XCTAssertFalse(exists(live.directory))

        // The wallet is there now: a second attempt fails and leaves its database alone.
        let files = try writeFiles(in: live.directory)
        do {
            try await StartupHandler.restoreWallet(mnemonic: mnemonic, bip39Passphrase: nil, walletIndex: 7)
            XCTFail("Restored over an existing wallet")
        } catch {}
        XCTAssertEqual(try contents(live.directory), files)

        try Keychain.delete(key: .bip39Mnemonic(index: 7))
        try await StartupHandler.restoreWallet(mnemonic: mnemonic, bip39Passphrase: nil, walletIndex: 7)
        XCTAssertFalse(exists(live.directory))
    }

    func testUsesTheAppGroupWhenItCannotReplaceTheMovedDatabase() throws {
        try writeFiles(in: storage.directory, tag: "earlier wallet")
        let files = try writeFiles(in: storage.sharedDirectory, tag: "restored wallet")
        var failing = try XCTUnwrap(storage)
        failing.rename = { _, _ in throw POSIXError(.EPERM) }
        failing.copy = { _, _ in throw POSIXError(.ENOSPC) }

        XCTAssertEqual(try contents(failing.prepare()), files)
    }

    /// Both folders are whole after this failure: the SDK writes to the App Group's, so the next launch takes that one.
    func testUsesTheAppGroupWhenItCannotBeSetAsideAfterTheCopy() throws {
        try writeFiles(in: storage.sharedDirectory)
        let copied = storage.sharedDirectory.appendingPathExtension("moved")
        var failing = try XCTUnwrap(storage)
        failing.rename = { _, _ in throw POSIXError(.EXDEV) }
        failing.copy = { source, destination in
            try FileManager.default.copyItem(at: source, to: destination)
            // A folder that is not empty can't be renamed over.
            try FileManager.default.copyItem(at: source, to: copied)
        }

        XCTAssertEqual(try failing.prepare(), storage.sharedDirectory)
        XCTAssertTrue(exists(storage.directory))
        try Data("newer".utf8).write(to: storage.sharedDirectory.appendingPathComponent("storage.sql"))
        let files = try contents(storage.sharedDirectory)

        relaunch()
        XCTAssertEqual(try storage.prepare(), storage.directory)
        XCTAssertEqual(try contents(storage.directory), files)
        XCTAssertFalse(exists(storage.sharedDirectory))
        XCTAssertFalse(exists(copied))
    }

    func testUsesTheAppGroupAfterAFailedMoveUntilTheNextLaunch() throws {
        let files = try writeFiles(in: storage.sharedDirectory)
        var failing = try XCTUnwrap(storage)
        failing.rename = { _, _ in throw POSIXError(.EPERM) }
        failing.copy = { _, _ in throw POSIXError(.ENOSPC) }

        XCTAssertEqual(try failing.prepare(), storage.sharedDirectory)
        XCTAssertEqual(try contents(storage.sharedDirectory), files)
        XCTAssertFalse(exists(storage.directory))

        // A reconnect in the same process must not move files the first connection may still be closing.
        XCTAssertEqual(try storage.prepare(), storage.sharedDirectory)
        XCTAssertEqual(try contents(storage.sharedDirectory), files)

        relaunch()
        XCTAssertEqual(try storage.prepare(), storage.directory)
        XCTAssertEqual(try contents(storage.directory), files)
        XCTAssertFalse(exists(storage.sharedDirectory))
    }

    func testLeavesAnAlreadyMovedDatabaseAsItIs() throws {
        try writeFiles(in: storage.sharedDirectory)
        _ = try storage.prepare()
        try Data("newer".utf8).write(to: storage.directory.appendingPathComponent("storage.sql"))
        let files = try contents(storage.directory)

        relaunch()
        XCTAssertEqual(try storage.prepare(), storage.directory)

        XCTAssertEqual(try contents(storage.directory), files)
    }

    func testNewInstallStartsInTheAppContainer() throws {
        XCTAssertEqual(try storage.prepare(), storage.directory)

        XCTAssertEqual(try contents(storage.directory), [:])
        XCTAssertFalse(exists(storage.sharedDirectory))
    }

    func testMovesEachWalletIndexOnItsOwn() throws {
        let second = storage(walletIndex: 1)
        let firstFiles = try writeFiles(in: storage.sharedDirectory, tag: "first")
        let secondFiles = try writeFiles(in: second.sharedDirectory, tag: "second")

        _ = try storage.prepare()
        XCTAssertEqual(try contents(second.sharedDirectory), secondFiles)
        XCTAssertFalse(exists(second.directory))
        _ = try second.prepare()

        XCTAssertEqual(try contents(storage.directory), firstFiles)
        XCTAssertEqual(try contents(second.directory), secondFiles)
    }

    func testDeleteRemovesTheDatabaseFromBothPlaces() throws {
        let staging = storage.directory.appendingPathExtension("moving")
        let copied = storage.sharedDirectory.appendingPathExtension("moved")
        for directory in [storage.directory, storage.sharedDirectory, staging, copied] {
            try writeFiles(in: directory)
        }
        SparkStorage.sharedDirectoriesInUse = [storage.sharedDirectory.path]

        try storage.delete()

        for directory in [storage.directory, storage.sharedDirectory, staging, copied] {
            XCTAssertFalse(exists(directory))
        }
        XCTAssertEqual(try storage.prepare(), storage.directory, "the next wallet starts in the app container")
    }

    /// Any files, any number of launches that fail after copying any part of them: every launch opens the whole database,
    /// and the first launch that can move it does.
    func testNoInterruptedMoveLosesAnything() throws {
        var random = SystemRandomNumberGenerator()
        for round in 0 ..< 100 {
            var wallet = storage(walletIndex: round)
            let names = (0 ..< Int.random(in: 1 ... 5, using: &random)).map { "file-\($0)" }
            try FileManager.default.createDirectory(at: wallet.sharedDirectory, withIntermediateDirectories: true)
            for name in names {
                let data = Data((0 ..< Int.random(in: 0 ... 256, using: &random)).map { _ in UInt8.random(in: 0 ... 255, using: &random) })
                try data.write(to: wallet.sharedDirectory.appendingPathComponent(name))
            }
            let files = try contents(wallet.sharedDirectory)

            wallet.rename = { _, _ in throw POSIXError(.EXDEV) }
            for _ in 0 ..< Int.random(in: 0 ... 3, using: &random) {
                let copied = Int.random(in: 0 ... names.count, using: &random)
                wallet.copy = { source, destination in
                    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                    for name in names.prefix(copied) {
                        try FileManager.default.copyItem(
                            at: source.appendingPathComponent(name), to: destination.appendingPathComponent(name)
                        )
                    }
                    throw Interrupted()
                }
                XCTAssertEqual(try contents(wallet.prepare()), files)
                relaunch()
            }
            wallet.copy = { try FileManager.default.copyItem(at: $0, to: $1) }

            XCTAssertEqual(try wallet.prepare(), wallet.directory)
            XCTAssertEqual(try contents(wallet.directory), files)
            XCTAssertFalse(exists(wallet.sharedDirectory))
        }
    }

    func testTheAppOpensSparkOutsideTheAppGroup() {
        let live = SparkStorage(walletIndex: 1)
        let group = Env.appStorageUrl.path

        XCTAssertFalse(live.directory.path.hasPrefix(group))
        XCTAssertTrue(live.directory.path.hasSuffix("regtest/wallet1/spark"))
        XCTAssertEqual(live.sharedDirectory.path, "\(group)/regtest/wallet1/spark")
    }

    private func storage(walletIndex: Int) -> SparkStorage {
        SparkStorage(
            directory: root.appendingPathComponent("app/wallet\(walletIndex)/spark"),
            sharedDirectory: root.appendingPathComponent("group/wallet\(walletIndex)/spark")
        )
    }

    private func relaunch() {
        SparkStorage.sharedDirectoriesInUse = []
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func contents(_ directory: URL) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: directory.path).map {
            try ($0, Data(contentsOf: directory.appendingPathComponent($0)))
        })
    }

    @discardableResult
    private func writeFiles(in directory: URL, tag: String = "wallet") throws -> [String: Data] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["storage.sql", "storage.sql-wal", "storage.sql-shm"] {
            try Data("\(tag) \(name)".utf8).write(to: directory.appendingPathComponent(name))
        }
        return try contents(directory)
    }

    /// The files of a WAL database as a killed app leaves them: "leaf-2" is only in the -wal file.
    private func writeDatabaseWithOpenWal(in directory: URL) throws {
        let source = root.appendingPathComponent("open-database")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.appendingPathComponent("storage.sql").path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        for statement in [
            "PRAGMA journal_mode=WAL", "PRAGMA wal_autocheckpoint=0", "CREATE TABLE leaves (id TEXT)",
            "INSERT INTO leaves VALUES ('leaf-1')", "PRAGMA wal_checkpoint(TRUNCATE)", "INSERT INTO leaves VALUES ('leaf-2')",
        ] {
            XCTAssertEqual(sqlite3_exec(database, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        try FileManager.default.copyItem(at: source, to: directory)
    }

    private func readRows(in directory: URL) throws -> [String] {
        var database: OpaquePointer?
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("storage.sql").path, &database), SQLITE_OK)
        defer {
            sqlite3_finalize(statement)
            sqlite3_close(database)
        }
        XCTAssertEqual(sqlite3_prepare_v2(database, "SELECT id FROM leaves ORDER BY id", -1, &statement, nil), SQLITE_OK)
        var rows: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(String(cString: sqlite3_column_text(statement, 0)))
        }
        return rows
    }
}
