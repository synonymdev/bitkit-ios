@testable import Bitkit
import BitkitCore
import Combine
import CryptoKit
import os
import Paykit
import SQLite3
import SwiftUI
import VssRustClientFfi
import XCTest

/// Two pubkys as Bitkit writes them, and the first as Pubky Ring does.
private let pubkyA = "pubky" + ringPubkyA
private let pubkyB = "pubky" + String(repeating: "b", count: 52)
private let ringPubkyA = String(repeating: "a", count: 52)

final class PaykitWalletStoreTests: XCTestCase {
    private final class Failures: @unchecked Sendable {
        private let lock = NSLock()
        private var failures: [String] = []

        var all: [String] {
            lock.withLock { failures }
        }

        func add(_ failure: String) {
            lock.withLock { failures.append(failure) }
        }
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-store-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testOnlyWhatPaykitWroteCounts() throws {
        let store = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: Data([1])))
        let start = ContinuousClock.now

        XCTAssertFalse(try store.commitIf(namespace: "ns", owner: Data([2]), writes: [.put(key: Data([1]), value: Data([8]))]))
        XCTAssertLessThan(PaykitWalletStore.lastWrite ?? start - .seconds(1), start)

        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: Data([1]), writes: [.put(key: Data([1]), value: Data([9]))]))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(PaykitWalletStore.lastWrite), start)
    }

    func testCommitNeedsTheExactLiveOwner() throws {
        let store = try PaykitWalletStore(directory: directory)
        let owner = Data([1])
        XCTAssertFalse(try store.commitIf(namespace: "ns", owner: owner, writes: [.put(key: Data([1]), value: Data([9]))]))

        XCTAssertTrue(try store.acquire(namespace: "ns", owner: owner))
        XCTAssertFalse(try store.commitIf(namespace: "ns", owner: Data([2]), writes: [.put(key: Data([1]), value: Data([8]))]))
        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: [.put(key: Data([1]), value: Data([9]))]))
        XCTAssertEqual(try store.get(namespace: "ns", key: Data([1])), Data([9]))
        XCTAssertNil(try store.get(namespace: "other", key: Data([1])))
    }

    /// The app's background time, whose end the test decides.
    private final class FakeBackground: @unchecked Sendable {
        private let lock = NSLock()
        private var expirations: [Int: () -> Void] = [:]
        private var count = 0
        /// Runs while the store asks for its time, with what iOS calls when that ends.
        var onBegin: (@escaping () -> Void) -> Void = { _ in }
        /// Whether iOS gives no time, as in the background once it ran out.
        var isRefusing = false

        var running: Int {
            lock.withLock { expirations.count }
        }

        func install() -> () -> Void {
            let (begin, end) = (Bitkit.BackgroundTime.beginTask, Bitkit.BackgroundTime.endTask)
            Bitkit.BackgroundTime.beginTask = { name, expiration in
                // Other work of the app takes its own.
                guard name == "paykit store", !self.isRefusing else { return .invalid }
                let id = self.lock.withLock {
                    self.count += 1
                    self.expirations[self.count] = expiration
                    return self.count
                }
                self.onBegin(expiration)
                return UIBackgroundTaskIdentifier(rawValue: id)
            }
            Bitkit.BackgroundTime.endTask = { id in self.lock.withLock { self.expirations[id.rawValue] = nil } }
            return { (Bitkit.BackgroundTime.beginTask, Bitkit.BackgroundTime.endTask) = (begin, end) }
        }

        func expire() {
            lock.withLock { Array(expirations.values) }.forEach { $0() }
        }
    }

    /// iOS ends an app that it suspends with a lock on a file it shares with its extensions.
    func testAStoreIsFreeBeforeIOSSuspendsTheApp() throws {
        let background = FakeBackground()
        let restore = background.install()
        defer { restore() }
        let store = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: Data([1])))
        XCTAssertEqual(background.running, 1, "Whatever holds the store has time to end")
        XCTAssertFalse(store.isRevoked)

        background.expire()

        XCTAssertTrue(store.isRevoked)
        XCTAssertEqual(background.running, 0)
        XCTAssertThrowsError(try store.get(namespace: "ns", key: Data([1])))
        XCTAssertTrue(try PaykitWalletStore(directory: directory).acquire(namespace: "ns", owner: Data([2])), "Its lock is free")
    }

    func testAStoreWhoseTimeEndsBeforeItOpensStaysClosed() throws {
        let endings: [(@escaping () -> Void) -> Void] = [
            { expiration in expiration() },
            { expiration in
                let ended = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    expiration()
                    ended.signal()
                }
                ended.wait()
            },
        ]
        for ending in endings {
            let background = FakeBackground()
            let restore = background.install()
            defer { restore() }
            background.onBegin = ending

            XCTAssertThrowsError(try PaykitWalletStore(directory: directory), "Nobody would take it back anymore")

            XCTAssertEqual(background.running, 0)
        }
        XCTAssertTrue(try PaykitWalletStore(directory: directory).acquire(namespace: "ns", owner: Data([1])))
    }

    func testAStoreWhoseTimeEndsWhileItOpensIsFreeRightAfter() throws {
        let background = FakeBackground()
        let restore = background.install()
        defer { restore() }
        // Another process holds the database, so the opening waits.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(PaykitWalletStore.databaseUrl(in: directory).path, &other), SQLITE_OK)
        defer { sqlite3_close(other) }
        XCTAssertEqual(sqlite3_exec(other, "CREATE TABLE other (k); BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        let (asked, opened, expired) = (expectation(description: "asked"), expectation(description: "opened"), expectation(description: "expired"))
        background.onBegin = { _ in asked.fulfill() }
        let opening = OSAllocatedUnfairLock<Result<PaykitWalletStore, Error>?>(initialState: nil)
        DispatchQueue.global().async { [directory] in
            let result = Result { try PaykitWalletStore(directory: directory!) }
            opening.withLock { $0 = result }
            opened.fulfill()
        }
        wait(for: [asked], timeout: 5)
        Thread.sleep(forTimeInterval: 0.2)

        DispatchQueue.global().async {
            background.expire()
            expired.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(sqlite3_exec(other, "COMMIT", nil, nil, nil), SQLITE_OK)
        wait(for: [opened, expired], timeout: 10)

        let store = try XCTUnwrap(opening.withLock { $0 }).get()
        XCTAssertTrue(store.isRevoked)
        XCTAssertThrowsError(try store.acquire(namespace: "ns", owner: Data([1])))
        XCTAssertEqual(background.running, 0)
    }

    func testAStoreStaysClosedWhenIOSGivesItNoTime() throws {
        let background = FakeBackground()
        let restore = background.install()
        defer { restore() }
        background.isRefusing = true

        XCTAssertThrowsError(try PaykitWalletStore(directory: directory))

        // The notification extension has no time to ask for: iOS lets it run until it has ended.
        Bitkit.BackgroundTime.beginTask = nil
        XCTAssertTrue(try PaykitWalletStore(directory: directory).acquire(namespace: "ns", owner: Data([1])))
    }

    func testAStoreNobodyUsesTakesNoBackgroundTime() throws {
        let background = FakeBackground()
        let restore = background.install()
        defer { restore() }

        let revoked = try PaykitWalletStore(directory: directory)
        var released: PaykitWalletStore? = try PaykitWalletStore(directory: directory)
        XCTAssertNotNil(released)
        XCTAssertEqual(background.running, 2)
        revoked.revoke()
        released = nil

        XCTAssertEqual(background.running, 0)

        try Data(repeating: 1, count: 4096).write(to: PaykitWalletStore.databaseUrl(in: directory))
        XCTAssertThrowsError(try PaykitWalletStore(directory: directory))
        XCTAssertEqual(background.running, 0, "Nor one that can't be opened")
    }

    func testStaleReleaseLeavesTheNewerOwner() throws {
        let store = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: Data([1])))
        try store.release(namespace: "ns", owner: Data([1]))
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: Data([2])))

        try store.release(namespace: "ns", owner: Data([1]))

        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: Data([2]), writes: [.put(key: Data([1]), value: Data([1]))]))
    }

    func testAnotherHandleOnTheSameStoreCannotAcquireUntilRelease() throws {
        let first = try PaykitWalletStore(directory: directory)
        let second = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try first.acquire(namespace: "ns", owner: Data([1])))

        XCTAssertFalse(try second.acquire(namespace: "ns", owner: Data([2])))
        XCTAssertTrue(try second.acquire(namespace: "other", owner: Data([2])))

        try first.release(namespace: "ns", owner: Data([1]))
        XCTAssertTrue(try second.acquire(namespace: "ns", owner: Data([2])))
    }

    /// A call of a closed wallet can outlast it, while the next wallet opens the same store.
    func testRevokedHandleWritesNothingAndLeavesTheStoreToAnother() throws {
        let first = try PaykitWalletStore(directory: directory)
        let second = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try first.acquire(namespace: "ns", owner: Data([1])))

        first.revoke()

        XCTAssertFalse(try first.commitIf(namespace: "ns", owner: Data([1]), writes: [.put(key: Data([1]), value: Data([1]))]))
        XCTAssertThrowsError(try first.acquire(namespace: "ns", owner: Data([1])))
        XCTAssertTrue(try second.acquire(namespace: "ns", owner: Data([2])))
        try first.release(namespace: "ns", owner: Data([1]))
        XCTAssertTrue(try second.commitIf(namespace: "ns", owner: Data([2]), writes: [.put(key: Data([1]), value: Data([2]))]))
        XCTAssertEqual(try second.get(namespace: "ns", key: Data([1])), Data([2]))
    }

    /// A call that outlasts a sign-out or a wipe holds the store until it ends.
    func testRevokedHandleReadsNothingAndClosesTheDatabase() throws {
        let store = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: Data([1])))
        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: Data([1]), writes: [.put(key: Data([1]), value: Data([1]))]))
        let log = PaykitWalletStore.databaseUrl(in: directory).path + "-wal"
        XCTAssertTrue(FileManager.default.fileExists(atPath: log))

        store.revoke()

        XCTAssertThrowsError(try store.get(namespace: "ns", key: Data([1])))
        XCTAssertThrowsError(try store.scan(namespace: "ns", prefix: Data(), after: nil, limit: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: log), "SQLite removes its log with the last connection")
        XCTAssertEqual(try PaykitWalletStore(directory: directory).get(namespace: "ns", key: Data([1])), Data([1]))
    }

    func testScanIsAscendingByteOrderWithAfterLimitAndPrefixDelete() throws {
        let store = try PaykitWalletStore(directory: directory)
        let owner = Data([1])
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: owner))
        let keys = [Data([0x01, 0xFF]), Data([0x01]), Data([0x01, 0x00]), Data([0x02]), Data([0x00, 0x01])]
        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: keys.map { .put(key: $0, value: $0) }))

        let all = try store.scan(namespace: "ns", prefix: Data([0x01]), after: nil, limit: 10).map(\.key)
        XCTAssertEqual(all, [Data([0x01]), Data([0x01, 0x00]), Data([0x01, 0xFF])])
        let page = try store.scan(namespace: "ns", prefix: Data(), after: Data([0x01]), limit: 2).map(\.key)
        XCTAssertEqual(page, [Data([0x01, 0x00]), Data([0x01, 0xFF])])

        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: [.deletePrefix(prefix: Data([0x01]))]))
        let left = try store.scan(namespace: "ns", prefix: Data(), after: nil, limit: 10).map(\.key)
        XCTAssertEqual(left, [Data([0x00, 0x01]), Data([0x02])])
    }

    func testScansAndPrefixDeletesFindTheKeysAFilterOverAllKeysFinds() throws {
        // Every key of up to three of these bytes, the empty one too.
        let bytes: [UInt8] = [0x00, 0x7F, 0x80, 0xFE, 0xFF]
        let short = (0 ..< 2).reduce([[Data()]]) { lists, _ in lists + [lists.last!.flatMap { key in bytes.map { key + [$0] } }] }.flatMap(\.self)
        let keys = (short + short.filter { $0.count == 2 }.flatMap { key in bytes.map { key + [$0] } })
            .sorted { $0.lexicographicallyPrecedes($1) }
        let store = try PaykitWalletStore(directory: directory)
        let owner = Data([1])
        for namespace in ["ns", "ns2"] {
            XCTAssertTrue(try store.acquire(namespace: namespace, owner: owner))
        }
        func value(_ namespace: String, _ key: Data) -> Data {
            Data(namespace.utf8) + key
        }
        func putAll(_ namespace: String) throws {
            XCTAssertTrue(try store.commitIf(
                namespace: namespace, owner: owner, writes: keys.shuffled().map { .put(key: $0, value: value(namespace, $0)) }
            ))
        }
        try putAll("ns")
        try putAll("ns2")

        for prefix in short + [Data([0xFF, 0xFF, 0xFF]), Data([0x01])] {
            for after in [nil] + short.map(Optional.some) + [Data([0x7F, 0xFF, 0xFF]), Data([0x01])] {
                let expected = keys.filter { key in key.starts(with: prefix) && after.map { $0.lexicographicallyPrecedes(key) } ?? true }
                let found = try store.scan(namespace: "ns", prefix: prefix, after: after, limit: 1000)
                XCTAssertEqual(found.map(\.key), expected, "\([UInt8](prefix)) after \(after.map { [UInt8]($0) } ?? [])")
                XCTAssertEqual(found.map(\.value), expected.map { value("ns", $0) })
            }

            var paged: [Data] = []
            while case let page = try store.scan(namespace: "ns", prefix: prefix, after: paged.last, limit: 2).map(\.key), !page.isEmpty {
                paged += page
            }
            XCTAssertEqual(paged, keys.filter { $0.starts(with: prefix) }, "\([UInt8](prefix)) in pages")

            XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: [.deletePrefix(prefix: prefix)]))
            let left = try store.scan(namespace: "ns", prefix: Data(), after: nil, limit: 1000).map(\.key)
            XCTAssertEqual(left, keys.filter { !$0.starts(with: prefix) }, "\([UInt8](prefix)) deleted")
            try putAll("ns")
        }
        XCTAssertEqual(try store.scan(namespace: "ns2", prefix: Data(), after: nil, limit: 1000).map(\.value), keys.map { value("ns2", $0) })
    }

    /// A search that reads every key gets slower with each payment.
    func testScansAndPrefixDeletesLookTheirKeysUpInThePrimaryKey() throws {
        _ = try PaykitWalletStore(directory: directory)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(PaykitWalletStore.databaseUrl(in: directory).path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        // What each step of the search looks up, without how this SQLite words the rest.
        func lookups(_ sql: String) -> [String] {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN \(sql)", -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            var steps: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                steps.append(String(String(cString: sqlite3_column_text(stmt, 3)).drop { $0 != "(" }))
            }
            return steps
        }
        let prefix = Data([0x01, 0x02])
        let range = ["(ns=? AND k>? AND k<?)"]

        for after in [nil, Data([0x01]), Data([0x01, 0x02, 0x03])] {
            XCTAssertEqual(lookups(PaykitWalletStore.scanSql(.init(prefix: prefix, after: after))), range)
        }
        XCTAssertEqual(lookups(PaykitWalletStore.deletePrefixSql(.init(prefix: prefix))), range)

        // No key ends these: every key starts with the first, and nothing comes after the keys of the second.
        for open in [Data(), Data([0xFF, 0xFF])] {
            for after in [nil, open + [0x01]] {
                XCTAssertEqual(lookups(PaykitWalletStore.scanSql(.init(prefix: open, after: after))), ["(ns=? AND k>?)"])
            }
            XCTAssertEqual(lookups(PaykitWalletStore.deletePrefixSql(.init(prefix: open))), ["(ns=? AND k>?)"])
        }
    }

    /// SQLite looks up only one of two lower bounds, so each page could start at the prefix again.
    func testASearchHasOneLowerBound() {
        for prefix in [Data(), Data([0x01, 0x02]), Data([0xFF, 0xFF])] {
            for after in [nil, Data([0x01]), prefix, prefix + [0x01]] {
                let sql = PaykitWalletStore.scanSql(.init(prefix: prefix, after: after))
                XCTAssertEqual(sql.components(separatedBy: "k >").count, 2, sql)
            }
        }
    }

    func testAScanOfNoEntriesFindsNone() throws {
        let store = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: Data([1])))
        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: Data([1]), writes: [.put(key: Data([1]), value: Data([1]))]))

        XCTAssertEqual(try store.scan(namespace: "ns", prefix: Data(), after: nil, limit: 0).map(\.key), [])
        XCTAssertEqual(try store.scan(namespace: "ns", prefix: Data(), after: nil, limit: 1).map(\.key), [Data([1])])
    }

    func testAKeySQLiteRefusesFailsTheCall() throws {
        let store = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: Data([1])))
        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: Data([1]), writes: [.put(key: Data([1]), value: Data([1]))]))
        // One byte more than SQLite takes. Nobody writes to the memory, so it takes none.
        let refused = Data(count: 2_147_483_646)

        XCTAssertThrowsError(try store.get(namespace: "ns", key: refused))
        XCTAssertThrowsError(try store.scan(namespace: "ns", prefix: Data(), after: refused, limit: 1))
        XCTAssertThrowsError(try store.commitIf(namespace: "ns", owner: Data([1]), writes: [.delete(key: Data([1])), .delete(key: refused)]))
        XCTAssertEqual(try store.get(namespace: "ns", key: Data([1])), Data([1]), "A batch commits as a whole or not at all")
    }

    func testCommittedDataSurvivesReopening() throws {
        let owner = Data([1])
        do {
            let store = try PaykitWalletStore(directory: directory)
            XCTAssertTrue(try store.acquire(namespace: "ns", owner: owner))
            XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: [.put(key: Data([1]), value: Data())]))
        }

        let reopened = try PaykitWalletStore(directory: directory)
        XCTAssertEqual(try reopened.get(namespace: "ns", key: Data([1])), Data())
        XCTAssertTrue(try reopened.acquire(namespace: "ns", owner: Data([2])))
    }

    func testTwoHandlesCommitToTheirOwnNamespacesConcurrently() throws {
        let stores = try [PaykitWalletStore(directory: directory), PaykitWalletStore(directory: directory)]
        XCTAssertTrue(try stores[0].acquire(namespace: "a", owner: Data([1])))
        XCTAssertTrue(try stores[1].acquire(namespace: "b", owner: Data([2])))
        let namespaces = ["a", "b"]
        let owners = [Data([1]), Data([2])]
        let failures = Failures()

        DispatchQueue.concurrentPerform(iterations: 200) { index in
            let handle = index % 2
            let key = Data([UInt8(index / 2)])
            do {
                let committed = try stores[handle].commitIf(
                    namespace: namespaces[handle], owner: owners[handle], writes: [.put(key: key, value: key)]
                )
                if !committed {
                    failures.add("refused \(index)")
                }
            } catch {
                failures.add("\(index): \(error)")
            }
        }

        XCTAssertEqual(failures.all, [])
        XCTAssertEqual(try stores[0].scan(namespace: "a", prefix: Data(), after: nil, limit: 200).count, 100)
        XCTAssertEqual(try stores[1].scan(namespace: "b", prefix: Data(), after: nil, limit: 200).count, 100)
    }

    func testOnlyADamagedDatabaseIsToldAsOneThatStaysUnreadable() throws {
        let url = PaykitWalletStore.databaseUrl(in: directory)
        let (key, owner) = (Data(repeating: 1, count: 16), Data([1]))
        func fill() throws {
            try? FileManager.default.removeItem(at: directory)
            let store = try PaykitWalletStore(directory: directory)
            XCTAssertTrue(try store.acquire(namespace: "ns", owner: owner))
            for page in UInt8(0) ..< 40 {
                let write = StoreWrite.put(key: key + [page], value: Data(repeating: page, count: 4000))
                XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: [write]))
            }
            store.revoke()
        }
        func read() throws {
            let store = try PaykitWalletStore(directory: directory)
            defer { store.revoke() }
            _ = try store.scan(namespace: "ns", prefix: Data(), after: nil, limit: 100)
        }
        func assertFails(_ name: String, isDamaged: Bool) {
            for _ in 1 ... 2 {
                XCTAssertThrowsError(try read(), name) {
                    switch $0 {
                    case StorageError.Corrupt: XCTAssertTrue(isDamaged, name)
                    case StorageError.Unavailable: XCTAssertFalse(isDamaged, name)
                    default: XCTFail("\(name): \($0)")
                    }
                }
            }
        }

        try fill()
        try read()
        try Data(repeating: 7, count: 8192).write(to: url)
        assertFails("no database", isDamaged: true)

        try fill()
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        let file = try FileHandle(forWritingTo: url)
        try file.seek(toOffset: 4096)
        try file.write(contentsOf: Data(repeating: 0xEE, count: size - 4096))
        try file.close()
        assertFails("damaged pages", isDamaged: true)

        try fill()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        assertFails("a file that can't be opened now", isDamaged: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertNoThrow(try read(), "It was there all the time")
    }

    func testTheStoreIsExcludedFromBackup() throws {
        _ = try PaykitWalletStore(directory: directory)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testEnrollmentBeginsAgainWithTheSameAppIdForTheSameReference() async throws {
        let enrollment = try WalletEnrollment(store: PaykitWalletStore(directory: directory))
        let reference = Data(repeating: 7, count: 16)

        let first = try await enrollment.beginEnrollment(reference: reference, scopes: PaykitSdkEnrollmentSteps.scopes)
        let again = try await enrollment.beginEnrollment(reference: reference, scopes: PaykitSdkEnrollmentSteps.scopes)

        XCTAssertEqual(first.appId, again.appId)
        XCTAssertEqual(first.capabilities, again.capabilities)
        // What a session of Ring's is asked for, which every approval grants.
        XCTAssertEqual(first.capabilities.split(separator: ",").first.map(String.init), PubkySessionService.recordCapabilities(of: first.appId))
        let held = PubkySessionService.dispatchCapabilities.split(separator: ",").map { $0.dropLast(":rw".count) }
        for path in first.capabilities.split(separator: ",").map({ $0.dropLast(":rw".count) }) {
            XCTAssertTrue(
                held.contains { $0.hasSuffix("/") ? path.hasPrefix($0) : path == $0 }, "The identity's own session doesn't reach \(path)"
            )
        }
        let request = try await enrollment.prepareEnrollment(
            reference: reference, clientId: "bitkit.to", clientKey: Data(repeating: 1, count: 32),
            capabilities: first.capabilities, authSecret: Data(repeating: 2, count: 32), scopes: PaykitSdkEnrollmentSteps.scopes
        )
        XCTAssertEqual(request.appId, first.appId)
        XCTAssertFalse(request.signedRequest.isEmpty)
    }
}

final class PaykitEnrollmentFlowTests: XCTestCase {
    private enum Step: Equatable {
        case begin, prepare, approve, restoreSigner, survey, startAgain, runSigner, accept, complete, load, restore, read
    }

    /// The identity's account, which one installation at a time signs for, and its signer's ID.
    private final class Account {
        var signer: UUID?
        var signerId = Data([1])
    }

    private struct Killed: Error {}

    private final class FakeSteps: PaykitEnrollmentSteps {
        private static let capabilities = "/pub/pubky-dispatch/v1/apps/a1.json:rw,/priv/paykit/v1/payer/:rw"

        var calls: [Step] = []
        var references: Set<Data> = []
        var authValues: Set<[Data]> = []
        var killAt: Step?
        var killWith: Error = Killed()
        var closed: [String] = []
        var restored: [Data] = []
        /// The one opened last.
        private var openWallet = ""
        /// What the restored app's reads of the feed tell, in order.
        var feed: [PaykitRestoredFeed] = []
        var onRead: () -> Void = {}
        var onRestore: () -> Void = {}
        var onRestoreSigner: () -> Void = {}
        var onApprove: () -> Void = {}
        var onComplete: () async -> Void = {}
        /// Paykit gives each enrollment another one.
        var appId = Data([0xA1])
        /// The enrollments whose app joined the identity, which Paykit prepares no more.
        var joined: Set<Data> = []
        let account: Account
        /// Not the object's address, which a later one may get.
        private let installation = UUID()

        init(account: Account = Account()) {
            self.account = account
        }

        var isSigner: Bool {
            account.signer == installation
        }

        private func run(_ step: Step) throws {
            calls.append(step)
            if killAt == step {
                killAt = nil
                throw killWith
            }
        }

        func begin(reference: Data) async throws -> EnrollmentInfo {
            references.insert(reference)
            try run(.begin)
            return EnrollmentInfo(appId: appId, capabilities: Self.capabilities)
        }

        func prepare(reference: Data, clientId _: String, clientKey: Data, capabilities: String, authSecret: Data) async throws
            -> EnrollmentRequest
        {
            XCTAssertEqual(capabilities, Self.capabilities, "Paykit refuses a request without one of them")
            references.insert(reference)
            authValues.insert([clientKey, authSecret])
            try run(.prepare)
            guard !joined.contains(reference) else { throw WalletError.EnrollmentUnavailable }
            return EnrollmentRequest(appId: appId, requestHash: Data([1]), signedRequest: Data([2]))
        }

        func approveOwn(
            identitySecret _: Data,
            dispatchOrigin _: String,
            signedRequest: Data,
            clientId _: String,
            clientKey: Data,
            capabilities _: String,
            authSecret: Data
        ) async throws -> SelfEnrollmentApproval {
            XCTAssertEqual(signedRequest, Data([2]))
            authValues.insert([clientKey, authSecret])
            try run(.approve)
            try refuseBeforeTheStartIsFinished()
            onApprove()
            account.signer = account.signer ?? installation
            guard isSigner else { throw WalletError.SignerRestoreRequired }
            return SelfEnrollmentApproval(identity: Data([3]), claim: Data([4]), caps: "", signerId: account.signerId)
        }

        func restoreOwnSigner(identitySecret _: Data, signerId: Data) async throws -> LocalSigner {
            try run(.restoreSigner)
            try refuseBeforeTheStartIsFinished()
            guard signerId == account.signerId else { throw WalletError.NotSigner }
            account.signer = installation
            account.signerId = Data([signerId[0] + 1])
            onRestoreSigner()
            return LocalSigner(signerId: account.signerId, cutOff: [], recordsReplaced: false)
        }

        /// What a survey finds while the signer can't go on, which only a start by that loss ends.
        var stoppedBy: AccountLoss?
        var onSurvey: () -> Void = {}

        func surveyAccountStart(identitySecret: Data, signerId: Data, dispatchOrigin: String) async throws -> AccountStart {
            XCTAssertEqual(identitySecret, Data([9]))
            XCTAssertEqual(signerId, account.signerId)
            XCTAssertEqual(dispatchOrigin, "https://dispatch.example")
            try run(.survey)
            onSurvey()
            return try AccountStart(loss: XCTUnwrap(stoppedBy), cutOff: [])
        }

        /// Whether a start of the account that this installation began was cut short.
        var isStartUnfinished = false

        private func refuseBeforeTheStartIsFinished() throws {
            if isStartUnfinished {
                throw WalletError.Recovery(failure: PaykitFakeFailure(code: "account_start_unfinished"))
            }
        }

        private(set) var startedLosses: [AccountLoss?] = []
        private(set) var startedSignerIds: [Data?] = []

        func startAccountAgain(identitySecret: Data, signerId: Data?, dispatchOrigin: String, loss: AccountLoss?) async throws -> LocalSigner {
            XCTAssertEqual(identitySecret, Data([9]))
            XCTAssertEqual(dispatchOrigin, "https://dispatch.example")
            startedLosses.append(loss)
            startedSignerIds.append(signerId)
            try run(.startAgain)
            guard stoppedBy == nil || loss == stoppedBy else {
                throw WalletError.Recovery(failure: PaykitFakeFailure(code: "stopped"))
            }
            // Without an ID it takes signing over from whoever has it.
            guard signerId == nil || signerId == account.signerId || isStartUnfinished else { throw WalletError.NotSigner }
            isStartUnfinished = false
            account.signer = installation
            account.signerId = Data([account.signerId[0] + 1])
            return LocalSigner(signerId: account.signerId, cutOff: [], recordsReplaced: false)
        }

        func accept(reference: Data, identity _: Data, claim _: Data) async throws {
            references.insert(reference)
            try run(.accept)
        }

        func complete(reference: Data) async throws -> String {
            references.insert(reference)
            try run(.complete)
            joined.insert(reference)
            await onComplete()
            openWallet = "wallet"
            return openWallet
        }

        func load(appId _: Data) async throws -> String {
            try run(.load)
            openWallet = "wallet"
            return openWallet
        }

        func restore(appId: Data, bytes: Data) async throws -> String {
            XCTAssertEqual(appId, Data([0xC1]))
            restored.append(bytes)
            onRestore()
            try run(.restore)
            openWallet = "restored"
            return openWallet
        }

        func readFeed(_ wallet: String) async throws -> PaykitRestoredFeed {
            XCTAssertEqual(wallet, openWallet)
            try run(.read)
            onRead()
            return feed.isEmpty ? .current : feed.removeFirst()
        }

        /// The ID a restore whose answer was lost left the signer with.
        var ranWithSignerId: Data?
        /// Runs while the signer works, and tells what stopped it.
        var duringSignerWork: (() -> WalletError)?

        func runSigner(identitySecret: Data) async throws -> ResumedAppApprovals {
            XCTAssertEqual(identitySecret, Data([9]))
            XCTAssertTrue(isSigner)
            try run(.runSigner)
            let signerId = ranWithSignerId ?? account.signerId
            return ResumedAppApprovals(signerId: signerId, approvals: [], periodicWorkError: duringSignerWork?())
        }

        func close(_ wallet: String) async {
            closed.append(wallet)
        }
    }

    private final class MemoryStateStore: PaykitEnrollmentStateStore {
        var state: PaykitEnrollmentState?
        var refusesInstalledState = false
        /// How many reads succeed before the next ones fail.
        var readsLeft = Int.max

        func load() throws -> PaykitEnrollmentState? {
            guard readsLeft > 0 else { throw Killed() }
            readsLeft -= 1
            return state
        }

        func save(_ state: PaykitEnrollmentState) throws {
            if refusesInstalledState, state.appId != nil {
                throw Killed()
            }
            self.state = state
        }
    }

    /// The identity's wallet backup: phones restored from it share the signer ID it keeps.
    private final class Backup {
        var signerId: Data?
        private(set) var saved: [Data] = []

        var signerIds: PaykitSignerIdStore {
            PaykitSignerIdStore(load: { self.signerId }, save: {
                self.signerId = $0
                self.saved.append($0)
            })
        }
    }

    /// Paykit's answer where the account is there and this store was never its signer, as after an update from a version before Paykit.
    func testAnAccountAnotherInstallationSignsIsNotedAlsoWithoutASignerId() async throws {
        let account = Account()
        _ = try await open(flow(FakeSteps(account: account), MemoryStateStore()))
        PaykitRingNote.remove()
        defer {
            PaykitRingNote.remove()
            PaykitWalletPause.shared.set(false)
        }
        func answered(signerId: Data?) async -> String? {
            PaykitRingNote.remove()
            let backup = Backup()
            backup.signerId = signerId
            let enrolling = opening(FakeSteps(account: account), MemoryStateStore(), backup) { nil }
            do {
                _ = try await PaykitWalletService.sharingSignerId(
                    backup.signerIds, attempt: PaykitOpenAttempt(), adopted: nil, identity: pubkyA
                ) { try await self.open(enrolling) }
                XCTFail("Another installation signs")
            } catch {
                guard case WalletError.SignerRestoreRequired = error else {
                    XCTFail("Unexpected error \(error)")
                    return nil
                }
            }
            return PaykitRingNote.load().flatMap { $0.isSignedElsewhere ? $0.pubky : nil }
        }
        // With a signer ID kept, the same answer says that the repair didn't happen.
        func answeredWithAnId() async -> String? {
            PaykitRingNote.remove()
            let backup = Backup()
            backup.signerId = Data([9])
            do {
                try await PaykitWalletService.sharingSignerId(
                    backup.signerIds, attempt: PaykitOpenAttempt(), adopted: nil, identity: pubkyA
                ) { throw WalletError.SignerRestoreRequired }
                XCTFail("The answer is thrown on")
            } catch {
                guard case WalletError.SignerRestoreRequired = error else {
                    XCTFail("Unexpected error \(error)")
                    return nil
                }
            }
            return PaykitRingNote.load().flatMap { $0.isSignedElsewhere ? $0.pubky : nil }
        }

        let kept = await answeredWithAnId()
        XCTAssertNil(kept)
        let without = await answered(signerId: nil)
        XCTAssertEqual(without, pubkyA)
        PaykitWalletPause.shared.set(true)
        let paused = await answered(signerId: nil)
        XCTAssertNil(paused)
    }

    /// The marker of a pubky made in Bitkit that Ring manages, after it removed Bitkit.
    private func removedByRing() throws -> PaykitEnrollmentState {
        var state = try PaykitEnrollmentState.fresh(identity: pubkyA, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        state.removedAppId = Data([0xA0])
        state.isSignedElsewhere = true
        state.ringSessionEnded = true
        return state
    }

    private func takeOver(mayStart: Bool = true) -> PaykitSigningTakeOver {
        PaykitSigningTakeOver(identity: pubkyA) { mayStart }
    }

    private func signedByAnother() -> Account {
        let account = Account()
        account.signer = UUID()
        return account
    }

    func testAnEnrollmentUnderTheUsersTapTakesSigningOverRightBeforeItsOwnApproval() async throws {
        let steps = FakeSteps(account: signedByAnother())
        let stateStore = MemoryStateStore()
        stateStore.state = try removedByRing()
        let backup = Backup()
        var enrolling = flow(steps, stateStore, backup)
        enrolling.takeOver = takeOver()
        PaykitRingNote.update(pubkyA) { $0.isSignedElsewhere = true }
        defer { PaykitRingNote.remove() }

        _ = try await open(enrolling)

        XCTAssertEqual(steps.calls, [.begin, .prepare, .startAgain, .approve, .accept, .complete])
        XCTAssertEqual(steps.startedSignerIds, [nil])
        XCTAssertEqual(backup.signerId, steps.account.signerId)
        XCTAssertEqual(stateStore.state?.appId, Data([0xA1]))
        XCTAssertNil(stateStore.state?.isSignedElsewhere)
        XCTAssertEqual(stateStore.state?.isRingApproved, false, "The app is Bitkit's own")
        XCTAssertNil(PaykitRingNote.load().flatMap { $0.isSignedElsewhere ? $0.pubky : nil })
    }

    func testATakeoverThatFailsApprovesNothingAndIsNotMadeAgainForTheSameTap() async throws {
        let steps = FakeSteps(account: signedByAnother())
        steps.killAt = .startAgain
        let stateStore = MemoryStateStore()
        stateStore.state = try removedByRing()
        let backup = Backup()
        var enrolling = flow(steps, stateStore, backup)
        enrolling.takeOver = takeOver()

        for _ in 0 ..< 2 {
            do {
                _ = try await open(enrolling)
                XCTFail("expected the failure")
            } catch is Killed {}
        }

        XCTAssertEqual(steps.calls.filter { $0 == .startAgain }.count, 1)
        XCTAssertFalse(steps.calls.contains(.approve))
        XCTAssertNil(backup.signerId)
        XCTAssertEqual(stateStore.state?.isSignedElsewhere, true)
        XCTAssertEqual(stateStore.state?.ringSessionEnded, true)
    }

    func testATakeoverWaitsForABusySigner() async throws {
        let steps = FakeSteps(account: signedByAnother())
        steps.killAt = .startAgain
        steps.killWith = WalletError.Storage(failure: .InUse)
        var enrolling = flow(steps, MemoryStateStore())
        enrolling.takeOver = takeOver()

        _ = try await open(enrolling)

        XCTAssertEqual(steps.startedSignerIds, [nil, nil])
        XCTAssertEqual(enrolling.takeOver?.isDone, true)
    }

    func testNothingIsTakenOverOnceItIsNoLongerWanted() async throws {
        let steps = FakeSteps(account: signedByAnother())
        var enrolling = flow(steps, MemoryStateStore())
        enrolling.takeOver = takeOver(mayStart: false)

        do {
            _ = try await open(enrolling)
            XCTFail("expected a refusal")
        } catch is CancellationError {}

        XCTAssertEqual(steps.calls, [.begin, .prepare])
    }

    func testNothingIsTakenOverWhileAnotherPhoneUsesTheWallet() async throws {
        let steps = FakeSteps(account: signedByAnother())
        PaykitWalletPause.shared.set(true)
        defer { PaykitWalletPause.shared.set(false) }

        do {
            try await flow(steps, MemoryStateStore()).takeOverSigning(identitySecret: Data([9]))
            XCTFail("expected a refusal")
        } catch WalletError.NotSigner {}

        XCTAssertEqual(steps.calls, [])
    }

    func testASignerBroughtBackHereEndsTheAnswerThatAnotherInstallationSigns() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        var state = try PaykitEnrollmentState.fresh(identity: pubkyA, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        state.restoredSignerId = steps.account.signerId
        stateStore.state = state
        PaykitRingNote.update(pubkyA) { $0.isSignedElsewhere = true }
        defer { PaykitRingNote.remove() }

        let signsHere = try await flow(steps, stateStore)
            .signsHere(identitySecret: Data([9]), restoringSigner: PaykitOpenAttempt().restoringSigner)

        XCTAssertTrue(signsHere)
        XCTAssertNil(PaykitRingNote.load().flatMap { $0.isSignedElsewhere ? $0.pubky : nil })
    }

    /// A restore's detached end can ask with the old signer ID after "Manage this pubky in Bitkit" got another.
    func testARefusalOfAnOldSignerIdSaysNothingOnceBitkitHasTakenOver() async throws {
        try isolateKeychain(.paykitRingNote)
        let saved = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
        defer { AdoptedPubkyReference.current = saved }
        let (steps, stateStore) = (FakeSteps(), MemoryStateStore())
        var state = try PaykitEnrollmentState.fresh(identity: pubkyA, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        state.restoredSignerId = steps.account.signerId
        stateStore.state = state

        var signsHere = try await flow(steps, stateStore).signsHere(identitySecret: Data([9])) { _ in
            stateStore.state?.restoredSignerId = Data([7])
            throw WalletError.NotSigner
        }

        XCTAssertFalse(signsHere)
        XCTAssertNil(stateStore.state?.isSignedElsewhere)
        XCTAssertNil(PaykitRingNote.load())

        signsHere = try await flow(steps, stateStore).signsHere(identitySecret: Data([9])) { _ in throw WalletError.NotSigner }

        XCTAssertFalse(signsHere)
        XCTAssertEqual(stateStore.state?.isSignedElsewhere, true)
        XCTAssertEqual(PaykitRingNote.load()?.isSignedElsewhere, true)
    }

    private func flow(
        _ steps: FakeSteps, _ stateStore: PaykitEnrollmentStateStore, _ backup: Backup = Backup(), identity: String = pubkyA
    ) -> PaykitEnrollmentFlow<FakeSteps> {
        var counter: UInt8 = 0
        let signerIds = backup.signerIds
        return PaykitEnrollmentFlow(
            steps: steps, stateStore: stateStore, signerIds: signerIds, clientId: "bitkit.to", identity: identity,
            dispatchOrigin: "https://dispatch.example"
        ) { count in
            counter += 1
            return Data(repeating: counter, count: count)
        }
    }

    private func open(_ flow: PaykitEnrollmentFlow<FakeSteps>, attempt: PaykitOpenAttempt = PaykitOpenAttempt()) async throws -> String {
        try await flow.open(identitySecret: Data([9]), restoringSigner: attempt.restoringSigner)
    }

    func testAKillAtAnyStepResumesWithTheSameReferenceAndAuthValues() async throws {
        for killAt in [Step.begin, .prepare, .approve, .accept, .complete] {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            steps.killAt = killAt
            do {
                _ = try await open(flow(steps, stateStore))
                XCTFail("expected the kill at \(killAt)")
            } catch is Killed {}
            XCTAssertNil(stateStore.state?.appId)

            let wallet = try await open(flow(steps, stateStore))

            XCTAssertEqual(wallet, "wallet")
            XCTAssertEqual(steps.references, [stateStore.state?.reference], "kill at \(killAt)")
            XCTAssertEqual(steps.authValues.count, 1, "kill at \(killAt)")
            XCTAssertEqual(stateStore.state?.appId, Data([0xA1]))
        }
    }

    // MARK: Restore

    private let stored = PaykitStoreBackup.Store(appId: Data([0xC1]), cursor: .init(generation: 1, sequence: 7), data: Data([5]))

    /// One opening on a phone without the identity's wallet, over whatever store and marker the openings before left.
    private func opening(
        _ steps: FakeSteps, _ stateStore: MemoryStateStore, _ backup: Backup = Backup(), attempt: PaykitOpenAttempt? = nil,
        signsItself: Bool = true, keepsRemoval: @escaping (Data) async throws -> Bool = { _ in false },
        storeRemoved: @escaping (Data?) -> Void = { _ in },
        stored: @escaping () async throws -> PaykitStoreBackup.Store?
    ) -> PaykitWalletOpening<FakeSteps> {
        PaykitWalletOpening(
            adopted: signsItself ? nil : (SharedPubkyKeychain.ringSourceApp, pubkyA),
            flow: { self.flow(steps, attempt.map { PaykitAttemptStateStore(base: stateStore, attempt: $0) } ?? stateStore, backup) },
            backup: { stateStore.state == nil ? try await stored() : nil },
            keepsRemoval: { appId, _ in try await keepsRemoval(appId) },
            endRefused: {
                XCTAssertEqual($0, stateStore.state)
                stateStore.state = nil
            },
            removeStore: {
                stateStore.state = nil
                steps.joined = []
                storeRemoved($0)
            }
        )
    }

    private func open(
        _ opening: PaykitWalletOpening<FakeSteps>, attempt: PaykitOpenAttempt = PaykitOpenAttempt()
    ) async throws -> PaykitWalletOpening<FakeSteps>.Opened {
        try await opening.open(identitySecret: Data([9]), restoringSigner: attempt.restoringSigner)
    }

    private func finish(
        _ opened: PaykitWalletOpening<FakeSteps>.Opened, identitySecret: Data? = Data([9]), attempt: PaykitOpenAttempt = PaykitOpenAttempt()
    ) async throws {
        try await XCTUnwrap(opened.unfinished).finishRestore(identitySecret: identitySecret, restoringSigner: attempt.restoringSigner)
    }

    func testAWalletWithABackupIsRestoredInsteadOfEnrolled() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = steps.account.signerId

        let opened = try await open(opening(steps, stateStore, backup) { self.stored })

        XCTAssertEqual(opened.wallet, "restored")
        XCTAssertEqual(steps.calls, [.restore, .read])
        XCTAssertEqual(steps.restored, [Data([5])])
        XCTAssertEqual(stateStore.state?.appId, Data([0xC1]))
        XCTAssertEqual(stateStore.state?.identity, pubkyA)
        XCTAssertEqual(stateStore.state?.isRestoring, true)

        try await finish(opened)

        XCTAssertEqual(steps.calls, [.restore, .read, .restoreSigner])
        XCTAssertEqual(backup.saved, [steps.account.signerId], "The ID the signer goes on with")
        XCTAssertNil(stateStore.state?.isRestoring)

        let again = try await open(opening(steps, stateStore, backup) { self.stored })
        XCTAssertNil(again.unfinished)
        XCTAssertEqual(steps.calls.suffix(1), [.load], "The same app opens as any other from now on")
    }

    /// Paykit itself still lists the app of a deleted profile while nothing told it that the app left.
    func testAPubkyMadeAgainHereGetsANewAppButGoesOnWithAnotherPhonesAndAfterAWipe() async throws {
        try isolateKeychain(.paykitDeletedProfileBackups)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let backups = PaykitStoreBackups(directory: directory)
        backups.restored(stored)
        backups.profileDeleted(appId: Data([0xC1]))
        let another = PaykitStoreBackup.Store(appId: Data([0xC1]), cursor: stored.cursor, data: Data([6]))

        func opensWith(_ copy: PaykitStoreBackup.Store) async throws -> String {
            try await open(opening(FakeSteps(), MemoryStateStore()) {
                try await PaykitWalletService.restorableBackup(of: Data([0xAB]), backups: backups) { _ in copy }
            }).wallet
        }
        let ofItsOwn = try await opensWith(stored)
        XCTAssertEqual(ofItsOwn, "wallet")
        let ofAnother = try await opensWith(another)
        XCTAssertEqual(ofAnother, "restored")

        try Keychain.delete(key: .paykitDeletedProfileBackups)
        let afterAWipe = try await opensWith(stored)
        XCTAssertEqual(afterAWipe, "restored")
    }

    func testOnlyABackupThisPhoneGoesOnWithIsToldAsRestored() async throws {
        let steps = FakeSteps()
        var flow = flow(steps, MemoryStateStore())
        var restored: [Data] = []
        flow.onRestored = { restored.append($0.data) }

        (steps.killAt, steps.killWith) = (.restore, WalletError.InvalidInput(field: "backup"))
        _ = try await flow.restore(stored)
        XCTAssertEqual(restored, [])

        _ = try await flow.restore(stored)
        XCTAssertEqual(restored, [stored.data])

        (steps.killAt, steps.killWith) = (.restore, Killed())
        try? await flow.takeBack(stored)
        XCTAssertEqual(restored, [stored.data])

        try await flow.takeBack(stored)
        XCTAssertEqual(restored, [stored.data, stored.data])
    }

    /// Opens the wallet while Paykit answers its enrollment with `error`.
    private func openRefused(
        with error: Error, _ steps: FakeSteps, _ stateStore: MemoryStateStore, signsItself: Bool = true, line: UInt = #line
    ) async throws {
        (steps.killAt, steps.killWith) = (.approve, error)
        do {
            _ = try await open(opening(steps, stateStore, signsItself: signsItself) { nil })
            XCTFail("Expected \(error)", line: line)
        } catch let thrown {
            XCTAssertEqual(PaykitWalletService.isManagedElsewhere(thrown), PaykitWalletService.isManagedElsewhere(error), line: line)
        }
    }

    /// The enrollment goes, so who signs is noted before that: Bitkit can be closed before anything else hears the answer.
    func testAFirstRefusalIsNotedBeforeItsEnrollmentIsDropped() async throws {
        try isolateKeychain(.paykitEnrollment, .paykitRingNote, .paykitWalletBackup)
        try isolatePaykitStorage()
        let saved = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
        defer { AdoptedPubkyReference.current = saved }
        let (steps, store) = (FakeSteps(), KeychainPaykitEnrollmentStateStore())
        (steps.killAt, steps.killWith) = (.approve, WalletError.NotSigner)
        let opening = PaykitWalletOpening<FakeSteps>(
            adopted: nil, flow: { self.flow(steps, store) }, backup: { nil }, keepsRemoval: { _, _ in false },
            endRefused: { try PaykitWalletService.endRefusedEnrollment($0, attempt: PaykitOpenAttempt()) }, removeStore: { _ in }
        )

        try await PaykitRingNote.$write.withValue({ data in
            XCTAssertNotNil(try KeychainPaykitEnrollmentStateStore().load(), "Noted while the enrollment is still there")
            try Keychain.upsert(key: .paykitRingNote, data: XCTUnwrap(data))
        }) {
            do {
                _ = try await open(opening)
                XCTFail("Another installation signs")
            } catch WalletError.NotSigner {}
        }

        XCTAssertNil(try store.load())
        XCTAssertEqual(PaykitRingNote.load()?.isSignedElsewhere, true)
    }

    func testARefusedEnrollmentStaysWhileWhoSignsCannotBeSaved() throws {
        struct Full: Error {}
        try isolateKeychain(.paykitEnrollment, .paykitRingNote, .paykitWalletBackup)
        try isolatePaykitStorage()
        let saved = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
        defer { AdoptedPubkyReference.current = saved }
        let store = KeychainPaykitEnrollmentStateStore()
        let marker = try PaykitEnrollmentState.fresh(identity: pubkyA, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        try store.save(marker)

        try PaykitRingNote.$write.withValue({ _ in throw Full() }) {
            XCTAssertThrowsError(try PaykitWalletService.endRefusedEnrollment(marker, attempt: PaykitOpenAttempt()))
        }

        var kept = marker
        kept.isSignedElsewhere = true
        XCTAssertEqual(try store.load(), kept)
    }

    /// Without a marker the note is all that says who signs, so a restore doesn't go on as if there were none.
    func testARestoreFailsWhileTheNoteCannotBeRead() async throws {
        struct Locked: Error {}
        try isolateKeychain(.paykitRingNote)
        PaykitRingNote.update(pubkyA) { $0.isSignedElsewhere = true }
        let (steps, stateStore) = (FakeSteps(), MemoryStateStore())

        await PaykitRingNote.$stored.withValue({ throw Locked() }) {
            do {
                _ = try await flow(steps, stateStore).restore(stored)
                XCTFail("Expected the keychain's error")
            } catch {
                XCTAssertTrue(error is Locked)
            }
        }

        XCTAssertNil(stateStore.state)
        XCTAssertEqual(steps.calls, [])
        XCTAssertEqual(PaykitRingNote.load()?.isSignedElsewhere, true)
    }

    /// Opening a restored wallet doesn't show that Bitkit signs, so the marker it comes with says what the note did.
    func testARestoreWithoutAMarkerTakesWhoSignsFromTheNote() async throws {
        try isolateKeychain(.paykitRingNote)
        PaykitRingNote.update(pubkyA) { $0.isSignedElsewhere = true }
        let stateStore = MemoryStateStore()

        _ = try await flow(FakeSteps(), stateStore).restore(stored)

        XCTAssertEqual(stateStore.state?.isSignedElsewhere, true)
        let fresh = MemoryStateStore()
        _ = try await open(flow(FakeSteps(), fresh))
        XCTAssertNil(fresh.state?.isSignedElsewhere, "A fresh enrollment asks Paykit")
    }

    /// That copy is stored a while after the other phone signs. The one of a profile deleted on this phone counts as none.
    func testAPubkyAnotherPhoneSignsForGoesOnWithThatPhonesAppOnceItsCopyIsThere() async throws {
        let (steps, stateStore) = (FakeSteps(), MemoryStateStore())
        for _ in 0 ..< 2 {
            try await openRefused(with: WalletError.NotSigner, steps, stateStore)
            XCTAssertNil(stateStore.state)
        }

        let opened = try await open(opening(steps, stateStore) { self.stored })

        XCTAssertEqual(opened.wallet, "restored")
        XCTAssertEqual(stateStore.state?.appId, Data([0xC1]))
    }

    /// Also one that an earlier opening began, or whose end was cut short.
    func testAnEnrollmentWithoutAnAnswerGoesOnUntilItIsRefused() async throws {
        let (steps, stateStore) = (FakeSteps(), MemoryStateStore())
        try await openRefused(with: Killed(), steps, stateStore)
        let begun = try XCTUnwrap(stateStore.state)
        for error in [
            .RetryLater(failure: PaykitFakeFailure(code: "transport")),
            .OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), .SignerRestoreRequired, .EnrollmentConflict,
        ] as [WalletError] {
            try await openRefused(with: error, steps, stateStore)
            XCTAssertEqual(stateStore.state, begun, "\(error)")
        }

        try await openRefused(with: WalletError.NotSigner, steps, stateStore)
        XCTAssertNil(stateStore.state)

        let opened = try await open(opening(steps, stateStore) { self.stored })
        XCTAssertEqual(opened.wallet, "restored")
    }

    func testARefusedEnrollmentStaysWhereAnAppCameBeforeItOrPubkyRingHasTheKey() async throws {
        let fresh = try PaykitEnrollmentState.fresh(identity: pubkyA, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        for change in [
            { $0.removedAppId = Data([4]) }, { $0.replaced = .init(reference: Data([9]), appId: Data([4])) },
        ] as [(inout PaykitEnrollmentState) -> Void] {
            let stateStore = MemoryStateStore()
            var marker = fresh
            change(&marker)
            stateStore.state = marker
            try await openRefused(with: WalletError.NotSigner, FakeSteps(), stateStore)
            var noted = marker
            noted.isSignedElsewhere = true
            XCTAssertEqual(stateStore.state, noted)
        }

        let stateStore = MemoryStateStore()
        try await openRefused(with: WalletError.NotSigner, FakeSteps(), stateStore, signsItself: false)
        XCTAssertEqual(stateStore.state?.isSignedElsewhere, true)
    }

    func testAWalletWithoutAUsableBackupIsEnrolled() async throws {
        let refusals: [WalletError?] = [
            nil, .InvalidInput(field: "backup"), .NeedsUser(failure: PaykitFakeFailure(code: "backup_unusable")),
            .Recovery(failure: PaykitFakeFailure(code: "certificate_refused")), .NotSent(failure: PaykitFakeFailure(code: "client_usage")),
        ]
        for refusal in refusals {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            if let refusal {
                steps.killAt = .restore
                steps.killWith = refusal
            }

            let opened = try await open(opening(steps, stateStore) { refusal == nil ? nil : self.stored })

            XCTAssertEqual(opened.wallet, "wallet")
            XCTAssertNil(opened.unfinished)
            XCTAssertEqual(steps.calls, (refusal == nil ? [] : [.restore]) + [.begin, .prepare, .approve, .accept, .complete])
            XCTAssertEqual(stateStore.state?.appId, Data([0xA1]))
        }
    }

    func testAnyOtherFailureOfARestoreEnrollsNoNewWallet() async throws {
        let failures: [WalletError] = [
            .NeedsUser(failure: PaykitFakeFailure(code: "backup_outdated")), .OutcomeUnknown(failure: PaykitFakeFailure(code: "invalid_data")),
        ]
        for failure in failures {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            steps.killAt = .restore
            steps.killWith = failure
            do {
                _ = try await open(opening(steps, stateStore) { self.stored })
                XCTFail("expected the wallet to stay closed")
            } catch is WalletError {}
            XCTAssertEqual(steps.calls, [.restore], "\(failure)")
            XCTAssertNil(stateStore.state)
        }
    }

    func testABackupThatCannotBeReachedOpensNothing() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()

        do {
            _ = try await open(opening(steps, stateStore) { throw Killed() })
            XCTFail("expected the wallet to stay closed")
        } catch is Killed {}
        XCTAssertEqual(steps.calls, [])
        XCTAssertNil(stateStore.state)

        let opened = try await open(opening(steps, stateStore) { self.stored })
        XCTAssertEqual(opened.wallet, "restored")
    }

    func testARestoreCutShortIsRepeatedWithTheSameBackup() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        steps.killAt = .restore
        steps.killWith = WalletError.Storage(failure: .Unavailable)
        do {
            _ = try await open(opening(steps, stateStore) { self.stored })
            XCTFail("expected the failure")
        } catch WalletError.Storage {}
        XCTAssertNil(stateStore.state)

        stateStore.refusesInstalledState = true
        do {
            _ = try await open(opening(steps, stateStore) { self.stored })
            XCTFail("expected the save to fail")
        } catch is Killed {}
        XCTAssertEqual(steps.closed, ["restored"])
        XCTAssertNil(stateStore.state)

        stateStore.refusesInstalledState = false
        let opened = try await open(opening(steps, stateStore) { self.stored })
        XCTAssertEqual(opened.wallet, "restored")
        XCTAssertEqual(steps.restored, [Data([5]), Data([5]), Data([5])])
        XCTAssertFalse(steps.calls.contains(.begin))
    }

    /// The first read can register a new receive key, which the same backup restored again would not know.
    /// As in a wallet another phone took over, which this one takes back.
    private func inUse(ringSession: Bool = false) -> MemoryStateStore {
        let stateStore = MemoryStateStore()
        var state = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([0xC1]), identity: pubkyA,
            scopes: PaykitSdkEnrollmentSteps.scopes.recordKey
        )
        state.ringSession = ringSession ? "session" : nil
        stateStore.state = state
        return stateStore
    }

    func testAWalletTakenBackIsFinishedLikeARestoredOne() async throws {
        let steps = FakeSteps()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        let stateStore = inUse()

        try await flow(steps, stateStore, backup).takeBack(stored)

        XCTAssertEqual(steps.calls, [.restore])
        XCTAssertEqual(steps.restored, [stored.data])
        XCTAssertEqual(steps.closed, ["restored"], "The next opening loads it")
        XCTAssertEqual(stateStore.state?.isRestoring, true)

        let opened = try await open(opening(steps, stateStore, backup) { nil })
        try await finish(opened)

        XCTAssertTrue(steps.isSigner, "It signs for the identity again")
        XCTAssertEqual(stateStore.state?.isRestoring, nil)
        XCTAssertEqual(stateStore.state?.appId, Data([0xC1]))
    }

    func testARestoreAndATakeBackKeepARefusalNotedMeanwhile() async throws {
        let steps = FakeSteps()
        let stateStore = inUse(ringSession: false)
        steps.onRestore = {
            stateStore.state?.isSessionRefused = true
            stateStore.state?.isSignedElsewhere = true
        }

        _ = try await flow(steps, stateStore).restore(stored)

        XCTAssertEqual(stateStore.state?.isSessionRefused, true)
        stateStore.state = inUse(ringSession: false).state
        steps.killAt = .restore
        do {
            try await flow(steps, stateStore).takeBack(stored)
            XCTFail("expected the failure")
        } catch is Killed {}
        XCTAssertEqual(stateStore.state?.isSessionRefused, true)
        XCTAssertNil(stateStore.state?.isRestoring)
    }

    func testATakeBackThatFailsLeavesTheWalletAsItWas() async throws {
        let steps = FakeSteps()
        let stateStore = inUse()
        let before = stateStore.state
        steps.killAt = .restore

        do {
            try await flow(steps, stateStore).takeBack(stored)
            XCTFail("expected the failure")
        } catch is Killed {}

        XCTAssertEqual(stateStore.state, before)
        XCTAssertEqual(steps.closed, [])
    }

    func testATakeBackLeavesSigningToPubkyRingAndTakesNoOtherAppsBackup() async throws {
        let steps = FakeSteps()
        let stateStore = inUse(ringSession: true)
        let before = stateStore.state
        try await flow(steps, stateStore).takeBack(stored)
        XCTAssertEqual(stateStore.state, before)
        XCTAssertEqual(steps.calls, [.restore])

        // Also once a sign-out ended the session Ring granted.
        XCTAssertNil(try stateStore.endRingSession(of: pubkyB), "One of an identity signed in since stays")
        XCTAssertEqual(stateStore.state, before)
        XCTAssertEqual(try stateStore.endRingSession(of: pubkyA), before?.ringSession)
        let signedOut = stateStore.state
        try await flow(steps, stateStore).takeBack(stored)
        XCTAssertEqual(stateStore.state, signedOut)
        XCTAssertEqual(steps.calls, [.restore, .restore])

        let other = PaykitStoreBackup.Store(appId: Data([0xC2]), cursor: stored.cursor, data: stored.data)
        do {
            try await flow(steps, stateStore).takeBack(other)
            XCTFail("expected no restore of another app")
        } catch is PaykitTakeBack.NoBackup {}
        XCTAssertEqual(steps.calls, [.restore, .restore])
    }

    func testARestoredWalletThatWasNotReadYetIsKeptAndReadAgain() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        steps.killAt = .read
        let unread = try await open(opening(steps, stateStore, backup) { self.stored })
        XCTAssertEqual(unread.wallet, "restored", "Its feed reads again")
        XCTAssertNil(unread.unfinished)

        steps.calls = []
        steps.feed = [.unread]
        let partlyRead = try await open(opening(steps, stateStore, backup) { self.stored })
        XCTAssertNil(partlyRead.unfinished)
        XCTAssertEqual(steps.calls, [.load, .read])
        XCTAssertEqual(stateStore.state?.isRestoring, true)

        let read = try await open(opening(steps, stateStore, backup) { self.stored })
        try await finish(read)
        XCTAssertNil(stateStore.state?.isRestoring)
    }

    func testARestoredAppThatWasRemovedIsReplacedByANewOne() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        steps.feed = [.removed]
        var callsAtRemoval: [Step] = []
        var endedApps: [Data?] = []
        let storeRemoved: (Data?) -> Void = {
            callsAtRemoval = steps.calls
            endedApps.append($0)
        }

        let opened = try await open(opening(steps, stateStore, storeRemoved: storeRemoved) { self.stored })

        XCTAssertEqual(opened.wallet, "wallet")
        XCTAssertNil(opened.unfinished)
        XCTAssertEqual(steps.closed, ["restored"])
        XCTAssertEqual(callsAtRemoval, [.restore, .read])
        XCTAssertEqual(endedApps, [Data([0xC1])], "Its open requests end with it")
        XCTAssertEqual(steps.calls, [.restore, .read, .begin, .prepare, .approve, .accept, .complete])
        XCTAssertEqual(stateStore.state?.appId, Data([0xA1]))
        XCTAssertNil(stateStore.state?.isRestoring)
    }

    /// Ring signs for the pubky by then, so only its approval brings the next app, whether the app was restored before that or after it.
    func testARestoredAppThatRingRemovedStaysRemoved() async throws {
        for (name, signerId, isRestoredFirst) in [
            ("Bitkit never signed", nil, false), ("Bitkit never signed, restored first", nil, true),
            ("Bitkit signed before", Data([1]), false), ("Bitkit signed before, restored first", Data([1]), true),
        ] as [(String, Data?, Bool)] {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            let backup = Backup()
            backup.signerId = signerId
            var kept: [Data] = []
            let opening = opening(steps, stateStore, backup, signsItself: false, keepsRemoval: {
                kept.append($0)
                return try PaykitRingRemoval.keep(appId: $0, adopted: (SharedPubkyKeychain.ringSourceApp, pubkyA), store: stateStore)
            }, storeRemoved: { _ in XCTFail("\(name): the store stays until Ring approves the next app") }) { self.stored }
            if isRestoredFirst {
                steps.feed = [.unread]
                let opened = try await open(opening)
                XCTAssertEqual(opened.wallet, "restored", name)
            }
            let ring = UUID()
            (steps.account.signer, steps.account.signerId) = (ring, Data([9]))
            steps.feed = [.removed]

            do {
                _ = try await open(opening)
                XCTFail("\(name): Bitkit came back")
            } catch is PaykitRingRemoval.RemovedByRing {}

            XCTAssertEqual(kept, [Data([0xC1])], name)
            XCTAssertEqual(steps.closed, [isRestoredFirst ? "wallet" : "restored"], name)
            XCTAssertFalse(steps.calls.contains(.begin), "\(name): not even for a moment")
            XCTAssertEqual(steps.account.signer, ring, name)
            XCTAssertEqual(stateStore.state?.appId, Data([0xC1]), name)
            XCTAssertEqual(stateStore.state?.isRemoved, true, name)
        }
    }

    /// Ring only shares the key of such a pubky, so its approval may never come. Another Bitkit can have cut the app off.
    func testARestoredAppOfAPubkyFromRingThatBitkitSignsForIsReplacedByANewOne() async throws {
        for isKnownElsewhere in [false, true] {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            let backup = Backup()
            backup.signerId = steps.account.signerId
            steps.feed = [.unread]
            let opening = opening(steps, stateStore, backup, signsItself: false, keepsRemoval: { _ in
                XCTFail("Ring didn't remove it")
                return true
            }, storeRemoved: { endedApp in
                XCTAssertEqual(endedApp, Data([0xC1]))
                // The signer's records go with the store.
                steps.account.signer = UUID()
            }) { self.stored }
            _ = try await open(opening)
            // What Paykit answered earlier may no longer be so.
            stateStore.state?.isSignedElsewhere = isKnownElsewhere ? true : nil
            steps.feed = [.removed]

            let opened = try await open(opening)

            XCTAssertEqual(opened.wallet, "wallet")
            XCTAssertNil(opened.unfinished)
            XCTAssertEqual(steps.closed, ["wallet"], "The one of the restored app")
            XCTAssertTrue(steps.isSigner)
            XCTAssertEqual(backup.signerId, steps.account.signerId)
            XCTAssertEqual(stateStore.state?.appId, Data([0xA1]))
            XCTAssertEqual(stateStore.state?.isManagedByRing, false)
        }
    }

    func testARemovedAppStaysAsItIsWhileNothingTellsWhoSigns() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        var removed = 0
        let opening = opening(steps, stateStore, backup, signsItself: false, keepsRemoval: { _ in
            XCTFail("Ring didn't remove it")
            return true
        }, storeRemoved: { _ in removed += 1 }) { self.stored }
        steps.feed = [.removed]
        steps.killAt = .restoreSigner
        steps.killWith = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))

        do {
            _ = try await open(opening)
            XCTFail("expected the failure")
        } catch WalletError.RetryLater {}

        XCTAssertEqual(steps.closed, ["restored"])
        XCTAssertEqual(removed, 0)
        XCTAssertEqual(stateStore.state?.appId, Data([0xC1]))
        XCTAssertEqual(stateStore.state?.isRemoved, false)

        steps.feed = [.removed]
        let opened = try await open(opening)
        XCTAssertEqual(opened.wallet, "wallet", "The next opening asks again")
        XCTAssertEqual(removed, 1)
    }

    /// Every start of a launch goes on with the attempt of the one before, so with what that has left.
    func testANewAppInPlaceOfAnEndedOneComesAtTheNextStartAfterAFailure() async {
        let noAnswer = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))
        let offline = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        let cases: [(name: String, isFromRing: Bool, step: Step, error: WalletError, isStoreRemoved: Bool, feed: [PaykitRestoredFeed])] = [
            ("removed, its signer", true, .restoreSigner, noAnswer, false, [.removed, .removed]),
            ("removed, the approval", true, .approve, offline, false, [.removed, .removed]),
            ("removed, the next app's signer", true, .restoreSigner, noAnswer, true, [.removed, .removed]),
            ("left, its signer", false, .restoreSigner, noAnswer, false, [.stopped, .stopped, .left]),
            ("left, the approval", false, .approve, offline, false, [.stopped, .left, .stopped, .left]),
            ("left, the next app's signer", false, .restoreSigner, noAnswer, true, [.stopped, .left, .stopped, .left]),
            ("left before, the next app's signer", false, .restoreSigner, noAnswer, true, [.left]),
            ("removed from a pubky made in Bitkit, the next app's signer", false, .restoreSigner, noAnswer, true, [.removed]),
        ]
        for (name, isFromRing, step, error, isStoreRemoved, feed) in cases {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            let backup = Backup()
            backup.signerId = steps.account.signerId
            let attempt = PaykitOpenAttempt()
            var isStillToFail = true
            func fail() {
                guard isStillToFail else { return }
                isStillToFail = false
                (steps.killAt, steps.killWith) = (step, error)
            }
            let opening = opening(steps, stateStore, backup, attempt: attempt, signsItself: !isFromRing, keepsRemoval: { _ in
                XCTFail("\(name): Ring didn't remove it")
                return true
            }, storeRemoved: { _ in
                // The signer's records go with the store.
                steps.account.signer = UUID()
                fail()
            }) { self.stored }
            steps.feed = feed
            if !isStoreRemoved {
                fail()
            }
            _ = try? await open(opening, attempt: attempt)
            XCTAssertFalse(isStillToFail, name)
            XCTAssertNil(steps.killAt, "\(name): it failed there")
            XCTAssertNotEqual(stateStore.state?.appId, Data([0xA1]), name)

            let opened = try? await open(opening, attempt: attempt)

            XCTAssertEqual(opened?.wallet, "wallet", name)
            XCTAssertTrue(steps.isSigner, name)
            XCTAssertEqual(backup.signerId, steps.account.signerId, name)
            XCTAssertEqual(stateStore.state?.appId, Data([0xA1]), name)
        }
    }

    /// The opening that finds the removal has yet to say so, which is what makes Bitkit ask Ring.
    func testTheRemovalOfARestoredAppDoesntEndTheOpeningThatFindsIt() async throws {
        try isolateKeychain(.paykitEnrollment)
        try isolatePaykitStorage()
        let marker = KeychainPaykitEnrollmentStateStore()
        PaykitWalletPause.shared.set(true)
        defer { PaykitWalletPause.shared.set(false) }
        // Told right before a close, which ends the opening.
        let closes = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: PaykitRingRemoval.removedNotification, object: nil, queue: nil) { _ in
            closes.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let steps = FakeSteps()
        steps.feed = [.removed]
        let opening = PaykitWalletOpening(
            adopted: (SharedPubkyKeychain.ringSourceApp, pubkyA), flow: { self.flow(steps, marker) }, backup: { self.stored },
            removeStore: { _ in XCTFail("The store stays until Ring approves the next app") }
        )

        do {
            _ = try await open(opening)
            XCTFail("Bitkit came back")
        } catch is PaykitRingRemoval.RemovedByRing {}

        XCTAssertEqual(closes.withLock { $0 }, 0)
        XCTAssertEqual(try marker.load()?.appId, Data([0xC1]))
        XCTAssertEqual(try marker.load()?.isRemoved, true)
        XCTAssertFalse(PaykitWalletPause.shared.stands, "What Bitkit kept in memory of its wallet goes with it")
    }

    func testAnApprovalThatIsSavedWhileTheSignerComesBackStands() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        steps.feed = [.removed]
        var newer: PaykitEnrollmentState?
        steps.onRestoreSigner = {
            newer = try? .fresh(identity: pubkyA, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
            newer?.appId = Data([5])
            stateStore.state = newer
        }

        do {
            _ = try await open(opening(steps, stateStore, backup, signsItself: false) { self.stored })
            XCTFail("expected the end")
        } catch is CancellationError {}

        XCTAssertNotNil(newer)
        XCTAssertEqual(stateStore.state, newer)
    }

    /// Nothing would keep the ID the signer gets then.
    func testAnOpeningThatEndedBringsNoSignerBackForARemovedApp() async throws {
        let steps = FakeSteps()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        let attempt = PaykitOpenAttempt()
        steps.feed = [.removed]
        steps.onRead = { attempt.end() }

        do {
            _ = try await open(opening(steps, MemoryStateStore(), backup, attempt: attempt, signsItself: false) { self.stored }, attempt: attempt)
            XCTFail("expected the end")
        } catch is CancellationError {}

        XCTAssertEqual(steps.calls, [.restore, .read])
        XCTAssertEqual(steps.closed, ["restored"])
    }

    func testARestoredAppOfAPubkyFromRingThatLeftIsNotRemoved() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        steps.feed = [.left]

        let opened = try await open(opening(steps, stateStore, signsItself: false, keepsRemoval: { _ in
            XCTFail("It left by itself")
            return true
        }) { self.stored })

        XCTAssertEqual(opened.wallet, "wallet")
        XCTAssertEqual(steps.closed, ["restored"])
        XCTAssertEqual(stateStore.state?.appId, Data([0xA1]))
    }

    /// Paykit tells a removal again at every read, so one that the opening after the restore missed counts at the next.
    func testARestoredAppWhoseRemovalTheFirstOpeningMissedIsReplacedAtTheNext() async throws {
        struct RemovedWallet: PaykitWakeWallet {
            func receive() async throws -> PaykitWakeRead {
                throw WalletError.NeedsUser(failure: PaykitFakeFailure(code: "app_removed"))
            }

            func requests() async throws -> [OneTimeRequest] {
                []
            }

            func removeEndedReminders() async {}

            func offers() async throws -> (subscriptions: [RecurringRequest], allowances: [AllowanceView]) {
                ([], [])
            }

            func lookUpContacts() async {}

            func shutdown() async {}
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        FileManager.default.createFile(atPath: PaykitWalletStore.databaseUrl(in: directory).path, contents: Data())

        for (name, failsFirst, feed, wakes) in [
            ("behind more pages than an opening reads", false, [.unread, .removed], false),
            ("the first read failed", true, [.removed], false),
            ("a push wake read it first", true, [.removed], true),
        ] as [(String, Bool, [PaykitRestoredFeed], Bool)] {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            steps.feed = feed
            steps.killAt = failsFirst ? .read : nil
            let first = try await open(opening(steps, stateStore) { self.stored })
            XCTAssertEqual(first.wallet, "restored", name)
            if wakes {
                var isLoaded = false
                let wake = PaykitWalletWake(isEnabled: { true }, identity: { pubkyA }, directory: directory, enrollment: stateStore) { _, _ in
                    isLoaded = true
                    return RemovedWallet()
                }
                let requests = await wake.openForWake()
                XCTAssertNil(requests, name)
                XCTAssertTrue(isLoaded, name)
            }
            steps.calls = []

            let opened = try await open(opening(steps, stateStore) { self.stored })

            XCTAssertEqual(steps.calls, [.load, .read, .begin, .prepare, .approve, .accept, .complete], name)
            XCTAssertNil(opened.unfinished, name)
            XCTAssertEqual(stateStore.state?.appId, Data([0xA1]), name)
            XCTAssertNil(stateStore.state?.isRestoring, name)
        }
    }

    /// As after a profile deletion while the backup server couldn't be reached.
    func testARestoredAppThatLeftIsReplacedByANewOneOnceItsSignerRan() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        steps.feed = [.stopped, .left]

        // The signer's records go with the store.
        let opened = try await open(opening(steps, stateStore, backup, storeRemoved: { endedApp in
            XCTAssertEqual(endedApp, Data([0xC1]))
            steps.account.signer = UUID()
        }) { self.stored })

        XCTAssertEqual(opened.wallet, "wallet")
        XCTAssertNil(opened.unfinished)
        XCTAssertEqual(steps.closed, ["restored"])
        XCTAssertEqual(steps.calls, [
            .restore, .read, .restoreSigner, .runSigner, .read, .begin, .prepare, .approve, .restoreSigner, .approve, .accept, .complete,
        ])
        XCTAssertEqual(backup.signerId, steps.account.signerId)
        XCTAssertEqual(stateStore.state?.appId, Data([0xA1]))
        XCTAssertNil(stateStore.state?.isRestoring)
    }

    func testARestoredAppWhoseFeedStoppedStaysUnlessItLeft() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        steps.feed = [.stopped]
        steps.killAt = .runSigner
        let unknown = try await open(opening(steps, stateStore, backup) { self.stored })
        XCTAssertEqual(unknown.wallet, "restored")
        XCTAssertNil(unknown.unfinished)
        XCTAssertEqual(stateStore.state?.isRestoring, true, "The next opening asks again")

        steps.calls = []
        steps.feed = [.stopped, .stopped]
        steps.ranWithSignerId = Data([8])
        let stopped = try await open(opening(steps, stateStore, backup) { self.stored })
        XCTAssertEqual(steps.calls, [.load, .read, .restoreSigner, .runSigner, .read])
        XCTAssertEqual(backup.signerId, Data([8]), "The ID its last call names")
        XCTAssertNil(stopped.unfinished)
        XCTAssertEqual(stateStore.state?.appId, Data([0xC1]))
        XCTAssertNil(stateStore.state?.isRestoring)
        XCTAssertEqual(steps.closed, [])
    }

    func testASignerWhoseWorkStoppedKeepsTheIdOfThePhoneThatSignsNow() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        steps.feed = [.stopped]
        steps.duringSignerWork = {
            // The other phone's backup arrives.
            backup.signerId = Data([5])
            return .NotSigner
        }

        let opened = try await open(opening(steps, stateStore, backup) { self.stored })

        XCTAssertEqual(opened.wallet, "restored")
        XCTAssertEqual(steps.calls, [.restore, .read, .restoreSigner, .runSigner])
        XCTAssertEqual(backup.signerId, Data([5]))
        XCTAssertEqual(stateStore.state?.isRestoring, true, "The next opening asks again")
    }

    // MARK: An app of an identity made in Bitkit that was removed

    func testAnAppThatWasRemovedIsFollowedByANewOneInItsStore() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        _ = try await open(flow(steps, stateStore))
        let removed = try XCTUnwrap(stateStore.state)
        XCTAssertFalse(try stateStore.enrollAnew(insteadOf: Data([0xEE])), "Another app of the identity")
        XCTAssertEqual(stateStore.state, removed)

        XCTAssertTrue(try stateStore.enrollAnew(insteadOf: Data([0xA1])))

        let state = stateStore.state
        XCTAssertNil(state?.appId)
        XCTAssertEqual(state?.removedAppId, Data([0xA1]), "This phone had an app before")
        XCTAssertEqual(
            PaykitWalletService.storeReset(state: state, identity: pubkyA, storeExists: true, databaseExists: true, isSetAside: false), .init(),
            "The store stays, with the signer and what Bitkit keeps beside it"
        )
        XCTAssertFalse(PaykitWalletService.restoresBackup(state: state, identity: pubkyA, databaseExists: true, isSetAside: false))
        steps.calls = []
        steps.appId = Data([0xA2])
        _ = try await open(flow(steps, stateStore))
        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve, .accept, .complete], "Its signer is still here")
        XCTAssertEqual(steps.references.count, 2, "The first reference would open the removed app again")
        XCTAssertEqual(stateStore.state?.appId, Data([0xA2]))
        XCTAssertEqual(stateStore.state?.isRemoved, false)
        XCTAssertEqual(stateStore.state?.awaitsFirstRead, true)
    }

    // MARK: A store that can't be read

    /// What this start of the app did.
    private let hasReplaced = OSAllocatedUnfairLock(initialState: false)

    /// The wallet as Bitkit opens it, whose first app's store can't be read any more.
    private func openReplacing(
        _ steps: FakeSteps, _ stateStore: MemoryStateStore, _ backup: Backup = Backup(), signsItself: Bool = true,
        stored: @escaping () async throws -> PaykitStoreBackup.Store?
    ) async throws -> PaykitWalletOpening<FakeSteps>.Opened? {
        try await PaykitUnreadableStore.replacing(marker: stateStore, hasReplaced: hasReplaced) {
            if stateStore.state?.appId == Data([0xA1]), !hasReplaced.withLock({ $0 }) {
                steps.killAt = .load
                steps.killWith = WalletError.Storage(failure: .Corrupt)
            }
            let replaced = stateStore.state?.replaced
            return try await self.open(PaykitWalletOpening(
                adopted: signsItself ? nil : (SharedPubkyKeychain.ringSourceApp, pubkyA), flow: { self.flow(steps, stateStore, backup) },
                backup: { replaced == nil ? nil : try await stored() }, keepsRemoval: { _, _ in false },
                removeStore: { _ in XCTFail("Nothing more is removed") }
            ))
        }
    }

    private func enrolled(_ steps: FakeSteps) async throws -> MemoryStateStore {
        let stateStore = MemoryStateStore()
        _ = try await open(flow(steps, stateStore))
        steps.calls = []
        hasReplaced.withLock { $0 = false }
        return stateStore
    }

    func testAWalletWhoseStoreCantBeReadComesBackFromTheBackupElseAsANewApp() async throws {
        let enrollment: [Step] = [.begin, .prepare, .approve, .accept, .complete]
        // Another version of Paykit made the refused one.
        for (copy, isRefused, calls) in [
            (stored, false, [.load, .load, .restore]), (stored, true, [.load, .load, .restore] + enrollment),
            (nil, false, [.load, .load] + enrollment),
        ] as [(PaykitStoreBackup.Store?, Bool, [Step])] {
            let steps = FakeSteps()
            let stateStore = try await enrolled(steps)

            let opened = try await openReplacing(steps, stateStore) {
                if isRefused {
                    steps.killAt = .restore
                    steps.killWith = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "backup_unusable"))
                }
                return copy
            }

            let isRestored = copy != nil && !isRefused
            XCTAssertEqual(opened?.wallet, isRestored ? "restored" : "wallet")
            XCTAssertEqual(steps.calls.filter { $0 != .read }, calls)
            XCTAssertEqual(stateStore.state?.appId, Data([isRestored ? 0xC1 : 0xA1]))
            XCTAssertNil(stateStore.state?.replaced)
            XCTAssertEqual(steps.references.count, isRestored ? 1 : 2, "The app never enrolls by the old reference")

            let next = try await openReplacing(steps, stateStore) { throw URLError(.notConnectedToInternet) }
            XCTAssertEqual(next?.wallet, "wallet")
        }
    }

    func testAWalletWhoseStoreAndBackupCantBeReadComesBackAsANewApp() async throws {
        func opened(from stored: String) async throws -> String? {
            let service = BackupService(fetchBackup: { _ in Data(stored.utf8) })
            let steps = FakeSteps()
            return try await openReplacing(steps, enrolled(steps)) { try await service.readablePaykitStore(of: Data([0xAB])) }?.wallet
        }
        for broken in ["no json", #"{"createdAt":1,"stores":{}}"#, #"{"version":0,"createdAt":1,"stores":{}}"#, #"{"version":2}"#] {
            let wallet = try await opened(from: broken)
            XCTAssertEqual(wallet, "wallet", broken)
        }
        do {
            _ = try await opened(from: #"{"version":3}"#)
            XCTFail("A later version of the app can read it")
        } catch PaykitStoreBackup.Refusal.newerVersion {}
    }

    func testWhileTheBackupCantBeReachedNoNewAppIsEnrolledAndALaterOpeningGoesOn() async throws {
        let steps = FakeSteps()
        let stateStore = try await enrolled(steps)

        for _ in 1 ... 3 {
            do {
                _ = try await openReplacing(steps, stateStore) { throw URLError(.notConnectedToInternet) }
                XCTFail("Nothing opens")
            } catch is URLError {}
        }
        XCTAssertEqual(steps.calls, [.load, .load], "The old store isn't asked again")
        XCTAssertNotNil(stateStore.state?.replaced)

        let opened = try await openReplacing(steps, stateStore) { self.stored }
        XCTAssertEqual(opened?.wallet, "restored")
    }

    func testANewAppCutShortGoesOnInTheNextOpening() async throws {
        let steps = FakeSteps()
        let stateStore = try await enrolled(steps)
        steps.references = []

        for step in [Step.approve, .complete] {
            do {
                _ = try await openReplacing(steps, stateStore) {
                    steps.killAt = step
                    steps.killWith = Killed()
                    return nil
                }
                XCTFail("The app was closed at \(step)")
            } catch is Killed {}
        }
        let opened = try await openReplacing(steps, stateStore) { nil }

        XCTAssertEqual(opened?.wallet, "wallet")
        XCTAssertEqual(steps.references.count, 1, "One new app")
    }

    func testWhatAnEnrollmentCantReadReplacesNoStore() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        for _ in 1 ... 2 {
            steps.killAt = .approve
            steps.killWith = WalletError.Storage(failure: .Corrupt)
            do {
                _ = try await openReplacing(steps, stateStore) { nil }
                XCTFail("The signer's records can't be read")
            } catch WalletError.Storage(failure: .Corrupt) {}
            XCTAssertNil(stateStore.state?.replaced)
        }
        XCTAssertEqual(steps.references.count, 1)
    }

    func testAPubkyFromRingWithoutABackupWaitsForRingsApproval() async throws {
        for refusal in [WalletError.NotSigner, .SignerRestoreRequired] {
            let steps = FakeSteps()
            let stateStore = try await enrolled(steps)
            var old: PaykitEnrollmentState.ReplacedApp?

            do {
                _ = try await openReplacing(steps, stateStore, signsItself: false) {
                    old = stateStore.state?.replaced
                    XCTAssertEqual(try stateStore.state?.hasReplaced(XCTUnwrap(old)), false, "Its backup may bring it back")
                    steps.killAt = .approve
                    steps.killWith = refusal
                    return nil
                }
                XCTFail("Ring signs for it")
            } catch is PaykitRingRemoval.RemovedByRing {}

            XCTAssertEqual(stateStore.state?.isRemoved, true)
            XCTAssertEqual(stateStore.state?.appId, Data([0xA1]), "As when Ring removed Bitkit")
            XCTAssertNil(stateStore.state?.replaced)
            XCTAssertEqual(try stateStore.state?.hasReplaced(XCTUnwrap(old)), true)
        }
        // A sign-in with a pubky that Ring manages ends as before.
        let steps = FakeSteps()
        steps.killAt = .approve
        steps.killWith = WalletError.NotSigner
        do {
            _ = try await openReplacing(steps, MemoryStateStore(), signsItself: false) { nil }
            XCTFail("Ring signs for it")
        } catch WalletError.NotSigner {}
    }

    /// Whether Bitkit had an app of its own before or not, and only for a pubky linked from Ring.
    func testThatAnotherInstallationSignsIsKeptUntilThisOneDoes() async throws {
        for refusal in [WalletError.NotSigner, .SignerRestoreRequired] {
            let stateStore = MemoryStateStore()
            for _ in 0 ..< 2 {
                let steps = FakeSteps()
                steps.killAt = .approve
                steps.killWith = refusal
                do {
                    _ = try await openReplacing(steps, stateStore, signsItself: false) { nil }
                    XCTFail("Ring signs for it")
                } catch where PaykitWalletService.isManagedElsewhere(error) {}
                XCTAssertEqual(stateStore.state?.isManagedByRing, true, "\(refusal)")
                XCTAssertEqual(stateStore.state?.isRemoved, false, "It may still have a session")
            }

            _ = try await openReplacing(FakeSteps(), stateStore, signsItself: false) { nil }
            XCTAssertEqual(stateStore.state?.isManagedByRing, false)
        }

        let steps = FakeSteps()
        steps.killAt = .approve
        steps.killWith = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        let stateStore = MemoryStateStore()
        do {
            _ = try await openReplacing(steps, stateStore, signsItself: false) { nil }
            XCTFail("There is no connection")
        } catch WalletError.RetryLater {}
        XCTAssertEqual(stateStore.state?.isManagedByRing, false)
    }

    /// The app, or the restored one, left, and the one to come in its place gets Paykit's answer.
    func testThatAnotherInstallationSignsIsKeptAlsoForAnAppInThePlaceOfOneThatEnded() async throws {
        for isRestored in [false, true] {
            let steps = FakeSteps()
            let stateStore = isRestored ? MemoryStateStore() : try await enrolled(steps)
            if !isRestored {
                steps.killAt = .load
                steps.killWith = WalletError.Recovery(failure: PaykitFakeFailure(code: "left"))
            } else {
                steps.feed = [.left]
            }
            let refuses: (Data?) -> Void = { _ in
                steps.killAt = .approve
                steps.killWith = WalletError.NotSigner
            }

            do {
                _ = try await open(opening(steps, stateStore, signsItself: false, storeRemoved: refuses) { self.stored })
                XCTFail("Ring signs for it")
            } catch WalletError.NotSigner {}

            XCTAssertNil(stateStore.state?.appId)
            XCTAssertEqual(stateStore.state?.isManagedByRing, true, "restored: \(isRestored)")
        }
    }

    func testWhereAnotherPhoneSignsByNowTheWalletStaysClosed() async throws {
        let steps = FakeSteps()
        let stateStore = try await enrolled(steps)
        do {
            _ = try await openReplacing(steps, stateStore) {
                steps.killAt = .approve
                steps.killWith = WalletError.NotSigner
                return nil
            }
            XCTFail("The other phone signs")
        } catch WalletError.NotSigner {}
        XCTAssertNil(stateStore.state?.appId)
    }

    // MARK: Damaged signer records

    func testDamagedSignerRecordsAreRepairedOnceAStart() async throws {
        let steps = FakeSteps()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        let flow = flow(steps, inUse(), backup)
        let attempt = PaykitOpenAttempt()

        try await flow.repairSigner(identitySecret: Data([9]), restoringSigner: attempt.restoringSigner)

        XCTAssertEqual(steps.calls, [.restoreSigner])
        XCTAssertEqual(backup.signerId, steps.account.signerId)
        do {
            try await flow.repairSigner(identitySecret: Data([9]), restoringSigner: attempt.restoringSigner)
            XCTFail("expected no second repair")
        } catch is PaykitSignerRestoreUsed {}
        XCTAssertEqual(steps.calls, [.restoreSigner])
    }

    func testARepairBringsBackNoSignerOfAPhoneSetUpSince() async throws {
        let steps = FakeSteps()
        let backup = Backup()
        let stateStore = inUse()
        stateStore.state?.isRestoring = true
        stateStore.state?.restoredSignerId = Data([1])
        // Another phone took over after this one was restored, and the wallet backup names it.
        steps.account.signerId = Data([7])
        backup.signerId = Data([7])

        do {
            try await flow(steps, stateStore, backup)
                .repairSigner(identitySecret: Data([9]), restoringSigner: PaykitOpenAttempt().restoringSigner)
            XCTFail("expected the other phone to keep signing")
        } catch WalletError.NotSigner {}

        XCTAssertFalse(steps.isSigner)
        XCTAssertEqual(backup.signerId, Data([7]))
    }

    func testNoSignerIsRepairedWithoutTheIdItSignedBy() async throws {
        let steps = FakeSteps()
        do {
            try await flow(steps, inUse()).repairSigner(identitySecret: Data([9]), restoringSigner: PaykitOpenAttempt().restoringSigner)
            XCTFail("expected no repair")
        } catch WalletError.SignerRestoreRequired {}
        XCTAssertEqual(steps.calls, [])
    }

    func testARestoredAppWhoseFeedStoppedLeavesSigningToPubkyRing() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        steps.feed = [.stopped, .left]

        let stopped = try await open(opening(steps, stateStore, backup, signsItself: false) { self.stored })

        XCTAssertEqual(steps.calls, [.restore, .read])
        XCTAssertEqual(stopped.wallet, "restored")
        XCTAssertNil(stopped.unfinished)
        XCTAssertEqual(stateStore.state?.isRestoring, true)

        steps.calls = []
        let opened = try await open(opening(steps, stateStore, backup, signsItself: false) { self.stored })
        XCTAssertEqual(opened.wallet, "wallet")
        XCTAssertEqual(steps.calls, [.load, .read, .begin, .prepare, .approve, .accept, .complete], "Once Ring took the app off")
    }

    func testAProfileDeletionCutShortBeforeItsStoreWentEnrollsANewApp() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        _ = try await open(flow(steps, stateStore))
        steps.calls = []
        steps.killAt = .load
        steps.killWith = WalletError.Recovery(failure: PaykitFakeFailure(code: "left"))
        var endedApps: [Data?] = []

        let opened = try await open(opening(steps, stateStore, storeRemoved: { endedApps.append($0) }) { self.stored })

        XCTAssertEqual(opened.wallet, "wallet")
        XCTAssertEqual(endedApps, [Data([0xA1])])
        XCTAssertEqual(steps.calls, [.load, .begin, .prepare, .approve, .accept, .complete])
    }

    func testASignerThatDoesNotComeBackIsTriedAgainAtALaterOpening() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = steps.account.signerId
        let first = try await open(opening(steps, stateStore, backup) { self.stored })
        steps.killAt = .restoreSigner
        do {
            try await finish(first)
            XCTFail("expected the failure")
        } catch is Killed {}
        XCTAssertEqual(backup.signerId, Data([1]))
        XCTAssertEqual(stateStore.state?.isRestoring, true)

        steps.calls = []
        let second = try await open(opening(steps, stateStore, backup) { self.stored })
        try await finish(second)
        XCTAssertEqual(steps.calls, [.load, .read, .restoreSigner])
        XCTAssertNil(stateStore.state?.isRestoring)
    }

    /// The wallet backup's signer ID can become the one of a phone that was set up after the restore began.
    func testARestoreCutShortNeverTakesSigningFromAPhoneSetUpSince() async throws {
        let account = Account()
        let steps = FakeSteps(account: account)
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = account.signerId
        let first = try await open(opening(steps, stateStore, backup) { self.stored })
        steps.killAt = .restoreSigner
        do {
            try await finish(first)
            XCTFail("expected the failure")
        } catch is Killed {}
        let other = UUID()
        account.signer = other
        account.signerId = Data([7])
        backup.signerId = Data([7])

        steps.calls = []
        let second = try await open(opening(steps, stateStore, backup) { self.stored })
        try await finish(second)

        XCTAssertEqual(account.signer, other)
        XCTAssertEqual(account.signerId, Data([7]))
        XCTAssertEqual(backup.signerId, Data([7]))
        XCTAssertNil(stateStore.state?.isRestoring)
    }

    func testARestoreEndsWhenAnotherInstallationSigns() async throws {
        let account = Account()
        let steps = FakeSteps(account: account)
        let stateStore = MemoryStateStore()
        let backup = Backup()
        backup.signerId = Data([5])
        let opened = try await open(opening(steps, stateStore, backup) { self.stored })

        try await finish(opened)

        XCTAssertEqual(steps.calls, [.restore, .read, .restoreSigner])
        XCTAssertNil(stateStore.state?.isRestoring)
        XCTAssertEqual(backup.saved, [])
        steps.calls = []
        _ = try await open(opening(steps, stateStore, backup) { self.stored })
        XCTAssertEqual(steps.calls, [.load], "It opens as any other from now on")
    }

    func testAWalletWhoseMarkerCannotBeReadAfterItOpenedIsShutDown() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        _ = try await open(flow(steps, stateStore))
        stateStore.readsLeft = 1

        do {
            _ = try await open(PaykitWalletOpening(
                adopted: nil, flow: { self.flow(steps, stateStore) }, backup: { nil }, keepsRemoval: { _, _ in false }, removeStore: { _ in }
            ))
            XCTFail("expected the read to fail")
        } catch is Killed {}

        XCTAssertEqual(steps.calls.last, .load)
        XCTAssertEqual(steps.closed, ["wallet"])
    }

    func testARestoreWithoutASignerOfItsOwnBringsNoneBack() async throws {
        for (secret, signerId) in [(nil, Data([1])), (Data([9]), nil)] as [(Data?, Data?)] {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            let backup = Backup()
            backup.signerId = signerId
            let opened = try await open(opening(steps, stateStore, backup) { self.stored })

            try await finish(opened, identitySecret: secret)

            XCTAssertEqual(steps.calls, [.restore, .read])
            XCTAssertNil(stateStore.state?.isRestoring)
            XCTAssertEqual(backup.saved, [])
        }
    }

    func testOnlyAnAppThatLeftOrWasRemovedHasEnded() {
        func failure(_ code: String) -> PaykitFakeFailure {
            PaykitFakeFailure(code: code)
        }
        XCTAssertTrue(PaykitSdkEnrollmentSteps.hasEnded(WalletError.NeedsUser(failure: failure("app_removed"))))
        XCTAssertTrue(PaykitSdkEnrollmentSteps.hasEnded(WalletError.Recovery(failure: failure("left"))))
        for code in ["gone", "stopped", "dispatch_not_current", "paused"] {
            XCTAssertFalse(PaykitSdkEnrollmentSteps.hasEnded(WalletError.Recovery(failure: failure(code))), code)
        }
        XCTAssertFalse(PaykitSdkEnrollmentSteps.hasEnded(WalletError.NeedsUser(failure: failure("backup_unusable"))))
    }

    func testAFailedSaveAfterCompletionShutsTheWalletDown() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        stateStore.refusesInstalledState = true

        do {
            _ = try await open(flow(steps, stateStore))
            XCTFail("expected the save to fail")
        } catch is Killed {}

        XCTAssertEqual(steps.closed, ["wallet"])
        XCTAssertNil(stateStore.state?.appId)
    }

    /// Bitkit can be closed right after its marker forgot the app, and nothing else tells the next start.
    func testWhatAReplacedAppSentIsNotedBeforeItsMarkerForgetsIt() {
        let replaced = PaykitEnrollmentState.ReplacedApp(reference: Data([1]), appId: Data([4]))
        let cases: [(name: String, appId: Data, removedAppId: Data?, replaced: PaykitEnrollmentState.ReplacedApp?, isNoted: Bool)] = [
            ("the new app hasn't joined", Data([5]), nil, replaced, false), ("another app joined", Data([5]), nil, nil, true),
            ("Pubky Ring has to approve one", Data([4]), Data([4]), nil, true), ("its backup brought it back", Data([4]), nil, nil, false),
        ]
        for (name, appId, removedAppId, stillReplaced, isNoted) in cases {
            for hasEnded in [false, true] {
                let base = MemoryStateStore()
                var marker = PaykitEnrollmentState(reference: Data([2]), clientKey: Data([2]), authSecret: Data([3]), replaced: replaced)
                base.state = marker
                let attempt = PaykitOpenAttempt()
                if hasEnded {
                    attempt.end()
                }
                var noted: [PaykitEnrollmentState.ReplacedApp?] = []
                let store = PaykitAttemptStateStore(base: base, attempt: attempt, onReplaced: {
                    XCTAssertEqual($0, replaced)
                    noted.append(base.state?.replaced)
                })
                (marker.appId, marker.removedAppId, marker.replaced) = (appId, removedAppId, stillReplaced)

                try? store.save(marker)

                XCTAssertEqual(noted, isNoted && !hasEnded ? [replaced] : [], "\(name), ended: \(hasEnded)")
                XCTAssertEqual(base.state?.appId, hasEnded ? nil : appId, name)
            }
        }
    }

    /// As when Bitkit is closed right then.
    func testAnAppThatJoinedBeforeItsMarkerSaidSoOpensAtTheNextStart() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        stateStore.refusesInstalledState = true
        _ = try? await open(flow(steps, stateStore))
        XCTAssertNil(stateStore.state?.appId)
        stateStore.refusesInstalledState = false
        steps.calls = []

        let wallet = try await open(flow(steps, stateStore))

        XCTAssertEqual(wallet, "wallet")
        XCTAssertEqual(steps.calls, [.begin, .prepare, .complete])
        XCTAssertEqual(steps.references, [stateStore.state?.reference])
        XCTAssertEqual(stateStore.state?.appId, Data([0xA1]))
        XCTAssertEqual(stateStore.state?.awaitsFirstRead, true)

        _ = try await open(flow(steps, stateStore))
        XCTAssertEqual(steps.calls.suffix(1), [.load], "As any other from now on")
    }

    /// The app is on the identity's list by then, so it goes as one whose wallet was open.
    func testAWalletWhoseOpeningEndsAsItsAppJoinsMakesItsLastCalls() async {
        let endings: [(name: String, end: @Sendable (PaykitWalletLifecycle<String>) async -> Void, lastCalls: [String])] = [
            ("sign-out", { await $0.shutdown(identityLeaves: true) }, ["identity leaves wallet", "close wallet"]),
            (
                "profile deletion", { try? await $0.shutdown(identityLeaves: true, appLeaves: true) {} },
                ["identity leaves wallet", "leave wallet"]
            ),
            ("background", { await $0.pause() }, ["close wallet"]),
        ]
        for (name, end, lastCalls) in endings {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            let events = OSAllocatedUnfairLock(initialState: [String]())
            let opening = OSAllocatedUnfairLock<PaykitOpenAttempt?>(initialState: nil)
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { attempt in
                    opening.withLock { $0 = attempt }
                    return try await self.open(
                        self.flow(steps, PaykitAttemptStateStore(base: stateStore, attempt: attempt)), attempt: attempt
                    )
                },
                close: { wallet in events.withLock { $0.append("close \(wallet)") } },
                leave: { wallet in events.withLock { $0.append("leave \(wallet)") } },
                identityLeaves: { wallet in events.withLock { $0.append("identity leaves \(wallet)") } },
                feed: { _, _ in },
                removeStore: {}
            ))
            let ended = expectation(description: name)
            steps.onComplete = {
                Task {
                    await end(lifecycle)
                    ended.fulfill()
                }
                while opening.withLock({ $0?.isCurrent }) == true {
                    await Task.yield()
                }
            }

            // One that the background interrupted answers only after the return.
            let start = Task { await lifecycle.start() }
            await fulfillment(of: [ended], timeout: 10)

            XCTAssertEqual(events.withLock { $0 }, lastCalls, name)
            XCTAssertEqual(steps.closed, [], name)
            XCTAssertNil(stateStore.state?.appId, name)

            steps.onComplete = {}
            await lifecycle.resume()
            _ = await start.value
            await lifecycle.start()
            let wallet = await lifecycle.wallet
            XCTAssertEqual(wallet, "wallet", name)
            XCTAssertEqual(steps.references, [stateStore.state?.reference], name)
            XCTAssertEqual(stateStore.state?.appId, Data([0xA1]), name)
            await lifecycle.shutdown()
        }
    }

    /// As after a reinstall, on a restored wallet and on a second phone.
    func testAnIdentityWhoseSignerIsNotHereRestoresItOnceAndEnrolls() async throws {
        let (account, backup) = (Account(), Backup())
        _ = try await open(flow(FakeSteps(account: account), MemoryStateStore(), backup))
        let steps = FakeSteps(account: account)

        let wallet = try await open(flow(steps, MemoryStateStore(), backup))

        XCTAssertEqual(wallet, "wallet")
        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve, .restoreSigner, .approve, .accept, .complete])
        XCTAssertEqual(steps.references.count, 1)
        XCTAssertEqual(backup.saved, [Data([1]), Data([2]), Data([2])], "Each ID Paykit gives is kept as soon as it gives it")
    }

    func testAWalletWithoutASavedSignerIdTakesNoSignerOver() async throws {
        let account = Account()
        let other = FakeSteps(account: account)
        _ = try await open(flow(other, MemoryStateStore()))
        let steps = FakeSteps(account: account)

        do {
            _ = try await open(flow(steps, MemoryStateStore()))
            XCTFail("expected the open to fail")
        } catch WalletError.SignerRestoreRequired {}

        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve])
        XCTAssertTrue(other.isSigner)
    }

    func testAnIdentityAnotherInstallationSignsForStaysWithIt() async throws {
        let (account, old) = (Account(), Backup())
        _ = try await open(flow(FakeSteps(account: account), MemoryStateStore(), old))
        account.signerId = Data([9])
        let steps = FakeSteps(account: account)

        do {
            _ = try await open(flow(steps, MemoryStateStore(), old))
            XCTFail("expected the open to fail")
        } catch WalletError.NotSigner {}

        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve, .restoreSigner])
        XCTAssertEqual(old.signerId, Data([1]))
    }

    private func startAgain(_ flow: PaykitEnrollmentFlow<FakeSteps>, _ loss: AccountLoss? = nil) async throws {
        try await flow.startAccountAgain(identitySecret: Data([9]), loss: loss)
    }

    /// The user confirmed that start already, and this phone began it, so it doesn't need them.
    func testAnEnrollmentGoesOnOnceAnAccountStartThatWasCutShortIsFinished() async throws {
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        backup.signerId = Data([1])
        steps.isStartUnfinished = true

        let wallet = try await open(flow(steps, stateStore, backup))

        XCTAssertEqual(wallet, "wallet")
        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve, .startAgain, .approve, .accept, .complete])
        XCTAssertEqual(steps.authValues.count, 1, "It is the same request")
        XCTAssertEqual(steps.startedLosses, [nil])
        XCTAssertEqual(steps.startedSignerIds, [Data([1])])
        XCTAssertEqual(backup.saved, [Data([2]), Data([2])], "The ID the start gives is kept at once")
    }

    /// Without the ID Paykit would take signing over from whichever installation signs now.
    func testAnUnfinishedAccountStartIsNotFinishedWithoutTheSignersID() async throws {
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        steps.isStartUnfinished = true

        do {
            _ = try await open(flow(steps, stateStore, backup))
            XCTFail("Only the user may ask to take signing over")
        } catch let error as WalletError {
            XCTAssertTrue(PaykitWalletService.isStartUnfinished(error))
        }
        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve])
    }

    /// As after a sign-out, maybe with another identity signed in by now.
    func testNoUnfinishedAccountStartIsFinishedForAWalletThatEnded() async throws {
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        backup.signerId = Data([1])
        steps.isStartUnfinished = true
        var ended = flow(steps, stateStore, backup)
        ended.checkStillWanted = { throw CancellationError() }

        do {
            _ = try await open(ended)
            XCTFail("Its wallet ended")
        } catch is CancellationError {}
        do {
            try await ended.startAccountAgain(identitySecret: Data([9]), loss: nil)
            XCTFail("The user's tap starts nothing for it either")
        } catch is CancellationError {}
        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve])
    }

    func testAnEnrollmentWhoseAccountStartCannotBeFinishedGoesOnWithItTheNextTime() async throws {
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        backup.signerId = Data([1])
        steps.isStartUnfinished = true
        (steps.killAt, steps.killWith) = (.startAgain, WalletError.RetryLater(failure: PaykitFakeFailure(code: "unreachable")))

        do {
            _ = try await open(flow(steps, stateStore, backup))
            XCTFail("expected the start's failure")
        } catch WalletError.RetryLater {}
        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve, .startAgain])
        XCTAssertEqual(backup.saved, [])

        _ = try await open(flow(steps, stateStore, backup))
        XCTAssertEqual(steps.calls.suffix(6), [.prepare, .approve, .startAgain, .approve, .accept, .complete])
        XCTAssertEqual(steps.references.count, 1)
    }

    func testARestoreOfTheSignerEndsWithTheAccountStartThatWasCutShort() async throws {
        for isDamaged in [true, false] {
            let (steps, stateStore, backup) = (FakeSteps(), inUse(), Backup())
            backup.signerId = Data([1])
            steps.isStartUnfinished = true
            let flow = flow(steps, stateStore, backup)
            let restoringSigner = PaykitOpenAttempt().restoringSigner

            if isDamaged {
                try await flow.repairSigner(identitySecret: Data([9]), restoringSigner: restoringSigner)
            } else {
                stateStore.state?.isRestoring = true
                stateStore.state?.restoredSignerId = Data([1])
                try await flow.finishRestore(identitySecret: Data([9]), restoringSigner: restoringSigner)
                XCTAssertFalse(try flow.isRestoring())
            }

            XCTAssertEqual(steps.calls, [.restoreSigner, .startAgain], "Its signer is back with it, damaged: \(isDamaged)")
            XCTAssertEqual(steps.startedLosses, [nil])
            XCTAssertEqual(steps.startedSignerIds, [Data([1])])
            XCTAssertEqual(backup.signerId, Data([2]))
        }
    }

    /// Only the user's tap begins another one.
    func testAnUnfinishedAccountStartThatCannotGoOnBeginsNoOtherOne() async throws {
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        _ = try await open(flow(steps, stateStore, backup))
        steps.calls = []
        steps.stoppedBy = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 3, reason: .dataContradicts)

        do {
            try await flow(steps, stateStore, backup).startAccountAgain(identitySecret: Data([9]), loss: nil, isFinishing: true)
            XCTFail("Nothing of the account can start")
        } catch WalletError.Recovery {}
        XCTAssertEqual(steps.calls, [.startAgain])

        try await startAgain(flow(steps, stateStore, backup))
        XCTAssertEqual(steps.calls, [.startAgain, .startAgain, .survey, .startAgain])
    }

    func testAnAccountStartsAgainAsTheSignerTheBackupNames() async throws {
        let loss = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 3, reason: .dataLost)
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        _ = try await open(flow(steps, stateStore, backup))
        steps.calls = []

        try await startAgain(flow(steps, stateStore, backup), loss)

        XCTAssertEqual(steps.calls, [.startAgain])
        XCTAssertEqual(steps.startedLosses, [loss])
        XCTAssertEqual(backup.saved, [Data([1]), Data([2])], "The ID the start gives is kept at once")
        XCTAssertNil(stateStore.state?.restoredSignerId)
    }

    /// The wallet itself lost nothing then, so it knows of no loss.
    func testAnAccountWhoseSignerStoppedStartsByTheLossPaykitFindsThen() async throws {
        let losses = [3, 4].map { AccountLoss(dispatchOrigin: "https://dispatch.example", generation: $0, reason: .dataContradicts) }
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        _ = try await open(flow(steps, stateStore, backup))
        let flow = flow(steps, stateStore, backup)
        func startFails() async throws {
            do {
                try await startAgain(flow)
                XCTFail("The user has to hear of it")
            } catch WalletError.RetryLater {}
        }
        steps.calls = []
        steps.stoppedBy = losses[0]
        steps.killWith = WalletError.RetryLater(failure: PaykitFakeFailure(code: "unreachable"))

        steps.killAt = .survey
        try await startFails()
        steps.onSurvey = { steps.killAt = .startAgain }
        try await startFails()
        XCTAssertEqual(steps.calls, [.startAgain, .survey, .startAgain, .survey, .startAgain], "Each is made again only by the user")
        XCTAssertEqual(backup.saved, [Data([1])])

        // The account went back once more meanwhile.
        steps.onSurvey = {}
        steps.stoppedBy = losses[1]
        try await startAgain(flow)

        XCTAssertEqual(steps.startedLosses, [nil, nil, losses[0], nil, losses[1]])
        XCTAssertEqual(backup.saved, [Data([1]), Data([2])])
    }

    /// The survey takes its time, and a call that waited for a busy signer is made anew.
    func testNoAccountStartsAgainOnceAnotherPhoneTookOver() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let loss = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 3, reason: .dataContradicts)
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        _ = try await open(flow(steps, stateStore, backup))
        let flow = flow(steps, stateStore, backup)
        func startIsRefused() async throws {
            do {
                try await startAgain(flow)
                XCTFail("The other phone signs")
            } catch WalletError.NotSigner {}
        }
        steps.calls = []
        steps.stoppedBy = loss

        steps.onSurvey = { PaykitWalletPause.shared.set(true) }
        try await startIsRefused()
        try await startIsRefused()
        XCTAssertEqual(steps.calls, [.startAgain, .survey])
        XCTAssertEqual(backup.saved, [Data([1])])

        steps.onSurvey = {}
        PaykitWalletPause.shared.set(false)
        try await startAgain(flow)
        XCTAssertEqual(steps.startedLosses, [nil, nil, loss])
    }

    func testOnlyASignerThatStoppedIsSurveyed() async throws {
        let loss = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 3, reason: .dataLost)
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        _ = try await open(flow(steps, stateStore, backup))
        steps.calls = []

        let refusals: [WalletError] = [
            .RetryLater(failure: PaykitFakeFailure(code: "unreachable")), .OutcomeUnknown(failure: PaykitFakeFailure(code: "maybe_sent")),
            .Recovery(failure: PaykitFakeFailure(code: "dispatch_recovery_required")), .NotSigner, .UpdateRequired,
        ]
        for refusal in refusals {
            for loss in [loss, nil] {
                (steps.killAt, steps.killWith) = (.startAgain, refusal)
                try? await startAgain(flow(steps, stateStore, backup), loss)
            }
        }
        try await startAgain(flow(steps, stateStore, backup))

        XCTAssertEqual(steps.calls, Array(repeating: .startAgain, count: refusals.count * 2 + 1))
    }

    /// The signer of a wallet restored after the loss can't come back before, and the restore ends by the new ID.
    func testAStartKeepsTheNewSignerIdForARestoreThatIsNotFinished() async throws {
        let (account, backup) = (Account(), Backup())
        _ = try await open(flow(FakeSteps(account: account), MemoryStateStore(), backup))
        let (steps, stateStore) = (FakeSteps(account: account), MemoryStateStore())
        let restoring = flow(steps, stateStore, backup)
        _ = try await restoring.restore(.init(appId: Data([0xC1]), cursor: .init(generation: 3, sequence: 9), data: Data([5])))
        // Whatever the backup got since, the restore goes by the ID it began with.
        backup.signerId = Data([7])

        try await startAgain(restoring)

        XCTAssertEqual(backup.signerId, Data([2]))
        XCTAssertEqual(stateStore.state?.restoredSignerId, Data([2]))
        XCTAssertTrue(try restoring.isRestoring())
        try await restoring.finishRestore(identitySecret: Data([9]), restoringSigner: PaykitOpenAttempt().restoringSigner)
        XCTAssertEqual(backup.signerId, Data([3]))
        XCTAssertFalse(try restoring.isRestoring())
    }

    func testAStartThatFailedKeepsTheSignerIdSoTheNextOneIsTheSame() async throws {
        let (steps, stateStore, backup) = (FakeSteps(), MemoryStateStore(), Backup())
        _ = try await open(flow(steps, stateStore, backup))
        steps.killAt = .startAgain

        do {
            try await startAgain(flow(steps, stateStore, backup))
            XCTFail("expected the start to fail")
        } catch is Killed {}
        XCTAssertEqual(backup.signerId, Data([1]))
        try await startAgain(flow(steps, stateStore, backup))

        XCTAssertEqual(backup.signerId, Data([2]))
    }

    /// Paykit would take signing over from whichever installation signs.
    func testWithoutASavedSignerIdNoAccountStartsAgain() async throws {
        let (steps, stateStore) = (FakeSteps(), MemoryStateStore())
        _ = try await open(flow(steps, stateStore))
        steps.calls = []

        do {
            try await startAgain(flow(steps, stateStore, Backup()))
            XCTFail("expected a refusal")
        } catch WalletError.SignerRestoreRequired {}

        XCTAssertEqual(steps.calls, [])
    }

    /// After a reinstall the signer ID in the backup tells whether Bitkit is still the signer or Ring took over.
    func testAPubkyLinkedFromRingRestoresItsSignerOnlyWhileThatIsStillBitkit() async throws {
        let pubky = String(repeating: "y", count: 52)
        let (account, backup) = (Account(), Backup())
        SharedRingEntry.removeAll()
        defer { SharedRingEntry.removeAll() }
        func openAfterReinstall(_ steps: FakeSteps) async throws -> String {
            let attempt = PaykitOpenAttempt()
            return try await PaykitWalletService.sharingSignerId(
                backup.signerIds, attempt: attempt, adopted: (SharedPubkyKeychain.ringSourceApp, pubky), identity: pubky
            ) {
                try await open(flow(steps, MemoryStateStore(), backup), attempt: attempt)
            }
        }
        _ = try await openAfterReinstall(FakeSteps(account: account))

        let ours = FakeSteps(account: account)
        let wallet = try await openAfterReinstall(ours)
        XCTAssertEqual(wallet, "wallet")
        XCTAssertTrue(ours.isSigner)
        XCTAssertEqual(SharedRingEntry.signerId.shared(for: pubky), "02", "Ring compares it with the public record")

        let ring = UUID()
        (account.signer, account.signerId) = (ring, Data([9]))
        do {
            _ = try await openAfterReinstall(FakeSteps(account: account))
            XCTFail("expected the open to fail")
        } catch {
            XCTAssertTrue(PaykitWalletService.isManagedElsewhere(error), "Bitkit asks Ring")
        }
        XCTAssertEqual(account.signer, ring)
        XCTAssertNil(SharedRingEntry.signerId.shared(for: pubky))
    }

    func testAPubkyLinkedFromRingSharesItsSignerIdWhileBitkitSigns() async {
        let pubky = String(repeating: "y", count: 52)
        let ring = (sourceApp: SharedPubkyKeychain.ringSourceApp, pubky: pubky)
        let other = (sourceApp: "other.app", pubky: pubky)
        let backup = Backup()
        SharedRingEntry.removeAll()
        defer { SharedRingEntry.removeAll() }
        func open(
            _ adopted: (sourceApp: String, pubky: String)?, failure: Error? = nil, attempt: PaykitOpenAttempt = PaykitOpenAttempt()
        ) async -> String? {
            _ = try? await PaykitWalletService.sharingSignerId(backup.signerIds, attempt: attempt, adopted: adopted, identity: pubky) {
                if let failure {
                    throw failure
                }
                return "wallet"
            }
            return SharedRingEntry.signerId.shared(for: pubky)
        }

        let withoutId = await open(ring)
        XCTAssertNil(withoutId, "Nothing to share")
        backup.signerId = Data(repeating: 0xAB, count: 16)
        let notRings = await open(other)
        XCTAssertNil(notRings)
        let ended = PaykitOpenAttempt()
        ended.end()
        let afterSignOut = await open(ring, attempt: ended)
        XCTAssertNil(afterSignOut, "A sign-out came first")
        let first = await open(ring)
        XCTAssertEqual(first, String(repeating: "ab", count: 16))
        backup.signerId = Data(repeating: 0xCD, count: 16)
        let changed = await open(ring)
        XCTAssertEqual(changed, String(repeating: "cd", count: 16))
        for failure in [WalletError.RuntimeUnavailable, .SignerRestoreRequired] {
            let kept = await open(ring, failure: failure)
            XCTAssertEqual(kept, changed, "\(failure) doesn't say that another installation signs")
        }
        let endedBefore = await open(ring, failure: WalletError.NotSigner, attempt: ended)
        XCTAssertEqual(endedBefore, changed, "Signed in again since: the entry is the later sign-in's")
        let passedOn = await open(ring, failure: WalletError.NotSigner)
        XCTAssertNil(passedOn)
    }

    /// Also of a wallet Ring approved, and after Ring took over: the App ID stays the same.
    func testAPubkyLinkedFromRingSharesItsApp() {
        let pubky = String(repeating: "y", count: 52)
        let ring = (sourceApp: SharedPubkyKeychain.ringSourceApp, pubky: pubky)
        SharedRingEntry.removeAll()
        defer { SharedRingEntry.removeAll() }
        func share(
            _ appId: Data, _ adopted: (sourceApp: String, pubky: String)?, attempt: PaykitOpenAttempt = PaykitOpenAttempt()
        ) -> String? {
            PaykitWalletService.shareApp(appId, attempt: attempt, adopted: adopted, identity: pubky)
            return SharedRingEntry.app.shared(for: pubky)
        }
        let (first, next) = (Data(repeating: 0xAB, count: 16), Data(repeating: 0xCD, count: 16))
        let ended = PaykitOpenAttempt()
        ended.end()

        XCTAssertNil(share(first, ("other.app", pubky)))
        XCTAssertNil(share(first, ring, attempt: ended), "A sign-out came first")
        XCTAssertEqual(share(first, ring), "\(first.hex):\(PubkySessionService.clientID)")
        XCTAssertEqual(share(next, ring), "\(next.hex):\(PubkySessionService.clientID)", "Approved anew")
    }

    func testAnEndedAttemptKeepsNoSignerId() throws {
        let saved = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let store = PaykitWalletBackupStore(load: { saved.withLock { $0 } }, save: { data in saved.withLock { $0 = data } })
        let attempt = PaykitOpenAttempt()
        let identity = Data(repeating: 0xAB, count: 32)
        let signerIds = PaykitSignerIdStore.backedUp(attempt, identity: identity, in: store)

        try signerIds.save(Data([0x0A, 0xFF]))
        attempt.end()

        XCTAssertThrowsError(try signerIds.save(Data([2])))
        XCTAssertEqual(try signerIds.load(), Data([0x0A, 0xFF]))
        XCTAssertEqual(try store.current().signerId(of: identity), Data([0x0A, 0xFF]))
    }

    /// Opening another identity removes the store of the one before, so coming back enrolls anew.
    func testAnIdentityOpenedAgainAfterAnotherOneRestoresItsOwnSigner() async throws {
        let saved = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let store = PaykitWalletBackupStore(load: { saved.withLock { $0 } }, save: { data in saved.withLock { $0 = data } })
        let (first, second) = (Account(), Account())
        second.signerId = Data([9])
        func open(_ account: Account, _ identity: UInt8) async throws -> FakeSteps {
            let steps = FakeSteps(account: account)
            let flow = PaykitEnrollmentFlow(
                steps: steps, stateStore: MemoryStateStore(),
                signerIds: .backedUp(PaykitOpenAttempt(), identity: Data(repeating: identity, count: 32), in: store), clientId: "bitkit.to",
                identity: "pubky\(identity)", dispatchOrigin: "https://dispatch.example"
            )
            _ = try await self.open(flow)
            return steps
        }
        _ = try await open(first, 1)
        _ = try await open(second, 2)

        let again = try await open(first, 1)

        XCTAssertTrue(again.isSigner)
        XCTAssertEqual(again.calls, [.begin, .prepare, .approve, .restoreSigner, .approve, .accept, .complete])
        XCTAssertEqual(try store.current().signerId(of: Data(repeating: 1, count: 32)), Data([2]))
        XCTAssertEqual(try store.current().signerId(of: Data(repeating: 2, count: 32)), Data([9]))
        let third = Account()
        _ = try await self.open(flow(FakeSteps(account: third), MemoryStateStore()))
        do {
            _ = try await open(third, 3)
            XCTFail("expected the open to fail")
        } catch WalletError.SignerRestoreRequired {}
    }

    func testOfTwoPhonesTheOneSetUpLastKeepsSigningHoweverOftenEitherOpens() async throws {
        let (account, backup) = (Account(), Backup())
        let (first, second) = (FakeSteps(account: account), FakeSteps(account: account))
        let (firstStore, secondStore) = (MemoryStateStore(), MemoryStateStore())
        _ = try await open(flow(first, firstStore, backup))
        _ = try await open(flow(second, secondStore, backup))
        (first.calls, second.calls) = ([], [])

        // A relaunch, a resume and a retry all open through this call.
        for _ in 0 ..< 3 {
            _ = try await open(flow(first, firstStore, backup))
            _ = try await open(flow(second, secondStore, backup))
        }

        XCTAssertEqual(first.calls, [.load, .load, .load], "The first phone goes on as an app and takes nothing back")
        XCTAssertEqual(second.calls, [.load, .load, .load])
        XCTAssertTrue(second.isSigner)
    }

    func testPhonesThatCannotFinishEnrollingRestoreOnceEachUntilTheNextSignIn() async throws {
        let (account, backup) = (Account(), Backup())
        let phones = [FakeSteps(account: account), FakeSteps(account: account)]
        let stores = [MemoryStateStore(), MemoryStateStore()]
        var attempts = [PaykitOpenAttempt(), PaykitOpenAttempt()]
        func openBoth() async {
            for index in 0 ..< 2 {
                phones[index].killAt = .accept
                _ = try? await open(flow(phones[index], stores[index], backup), attempt: attempts[index])
            }
        }
        func restores() -> [Int] {
            phones.map { phone in phone.calls.count { $0 == .restoreSigner } }
        }

        // Starts that try again, as on a reconnect or a tap on Retry.
        for _ in 0 ..< 4 {
            await openBoth()
        }
        XCTAssertEqual(restores(), [1, 1])

        attempts[0] = PaykitOpenAttempt()
        phones[0].killAt = nil
        let wallet = try await open(flow(phones[0], stores[0], backup), attempt: attempts[0])

        XCTAssertEqual(wallet, "wallet")
        XCTAssertLessThanOrEqual(restores()[0], 2)
        XCTAssertTrue(phones[0].isSigner)
    }

    func testAnEnrollmentCutShortAfterItsRestoreFinishesWithoutAnotherOne() async throws {
        let (account, backup) = (Account(), Backup())
        _ = try await open(flow(FakeSteps(account: account), MemoryStateStore(), backup))
        let steps = FakeSteps(account: account)
        let stateStore = MemoryStateStore()
        steps.killAt = .accept
        do {
            _ = try await open(flow(steps, stateStore, backup))
            XCTFail("expected the kill")
        } catch is Killed {}

        _ = try await open(flow(steps, stateStore, backup))

        XCTAssertEqual(steps.calls.count { $0 == .restoreSigner }, 1)
    }

    /// The starts of a new installation of the wallet whose signer `backup` names, as after a reinstall.
    private func reinstalled(_ account: Account, _ backup: Backup) async throws -> (FakeSteps, PaykitWalletLifecycle<String>) {
        _ = try await open(flow(FakeSteps(account: account), MemoryStateStore(), backup))
        let (steps, stateStore) = (FakeSteps(account: account), MemoryStateStore())
        nonisolated(unsafe) let openWallet: (PaykitOpenAttempt) async throws -> String = { attempt in
            try await self.open(self.flow(steps, stateStore, backup), attempt: attempt)
        }
        return (steps, PaykitWalletLifecycle(operations: .init(
            open: { try await openWallet($0) }, close: { _ in }, feed: { _, _ in }, removeStore: {}
        )))
    }

    /// As in the check of a pubky picked from Ring, whose sign-in started the wallet just before.
    func testAStartAfterAFailedRestoreDoesntSayThatAnotherInstallationSigns() async throws {
        let (account, backup) = (Account(), Backup())
        let (steps, lifecycle) = try await reinstalled(account, backup)
        steps.killAt = .restoreSigner

        let first = await lifecycle.start()
        let retries = await [lifecycle.start(), lifecycle.start()]

        XCTAssertTrue(first is Killed)
        XCTAssertEqual(account.signerId, backup.signerId, "Bitkit is still the signer the record names")
        XCTAssertEqual(retries.map { $0 is PaykitSignerRestoreUsed }, [true, true])
        XCTAssertEqual(retries.map { PaykitWalletService.isManagedElsewhere($0) }, [false, false])
        backup.signerId = nil
        let withoutSavedId = await lifecycle.start()
        XCTAssertTrue(PaykitWalletService.isManagedElsewhere(withoutSavedId), "With no saved signer ID Bitkit still asks Ring")
        backup.signerId = account.signerId
        await lifecycle.shutdown()
        let nextSignIn = await lifecycle.start()
        XCTAssertNil(nextSignIn, "The next sign-in restores the signer")
        XCTAssertTrue(steps.isSigner)
        await lifecycle.shutdown()
    }

    func testARestoreThatCanBeTriedAgainRunsAtTheNextStart() async throws {
        let failure = PaykitFakeFailure(code: "transport")
        for error in [WalletError.RetryLater(failure: failure), .NotSent(failure: failure)] {
            let (steps, lifecycle) = try await reinstalled(Account(), Backup())
            (steps.killAt, steps.killWith) = (.restoreSigner, error)

            let first = await lifecycle.start()
            let second = await lifecycle.start()

            XCTAssertNotNil(first)
            XCTAssertFalse(PaykitWalletService.isManagedElsewhere(first))
            XCTAssertNil(second, "\(error)")
            XCTAssertTrue(steps.isSigner)
            XCTAssertEqual(steps.calls.count { $0 == .restoreSigner }, 2)
            await lifecycle.shutdown()
        }
    }

    func testEveryStartSaysThatAnotherInstallationSignsWhileOneDoes() async throws {
        let account = Account()
        let (steps, lifecycle) = try await reinstalled(account, Backup())
        // Ring took signing over since the wallet backup.
        let ring = UUID()
        (account.signer, account.signerId) = (ring, Data([9]))

        let starts = await [lifecycle.start(), lifecycle.start(), lifecycle.start()]

        XCTAssertEqual(starts.map { PaykitWalletService.isManagedElsewhere($0) }, [true, true, true])
        XCTAssertEqual(account.signer, ring)
        XCTAssertFalse(steps.isSigner)
    }

    func testAfterAnyOtherFailureTheNextStartRestoresNothing() async throws {
        let failure = PaykitFakeFailure(code: "transport_no_answer")
        let failures: [Error] = [
            WalletError.OutcomeUnknown(failure: failure), WalletError.Recovery(failure: failure), WalletError.Storage(failure: .Unknown),
            CancellationError(),
        ]
        for error in failures {
            let (steps, lifecycle) = try await reinstalled(Account(), Backup())
            (steps.killAt, steps.killWith) = (.restoreSigner, error)

            let starts = await [lifecycle.start(), lifecycle.start()]

            XCTAssertTrue(starts[1] is PaykitSignerRestoreUsed, "\(error)")
            XCTAssertEqual(starts.map { PaykitWalletService.isManagedElsewhere($0) }, [false, false], "\(error)")
            XCTAssertEqual(steps.calls.count { $0 == .restoreSigner }, 1, "\(error)")
        }
    }

    func testARestoreThatWorkedStaysUsedWhenTheApprovalAfterItFails() async throws {
        let account = Account()
        let (steps, lifecycle) = try await reinstalled(account, Backup())
        steps.killWith = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        // The approval before the restore passes this by; the one after it fails.
        steps.onApprove = { steps.killAt = .approve }

        let first = await lifecycle.start()
        XCTAssertNotNil(first)
        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve, .restoreSigner, .approve])
        let other = UUID()
        account.signer = other
        let second = await lifecycle.start()

        XCTAssertTrue(second is PaykitSignerRestoreUsed)
        XCTAssertEqual(account.signer, other, "The device that took signing over since keeps it")
        XCTAssertEqual(steps.calls.count { $0 == .restoreSigner }, 1)
    }

    func testAnApprovalThatNeedsASecondRestoreDoesntSayThatAnotherInstallationSigns() async throws {
        let account = Account()
        let (steps, lifecycle) = try await reinstalled(account, Backup())
        steps.onApprove = {
            if steps.calls.contains(.restoreSigner) {
                account.signer = UUID()
            }
        }

        let failure = await lifecycle.start()

        XCTAssertTrue(failure is PaykitSignerRestoreUsed)
        XCTAssertFalse(PaykitWalletService.isManagedElsewhere(failure))
        XCTAssertEqual(steps.calls.count { $0 == .restoreSigner }, 1)
    }

    func testAFailedRestoreFailsTheOpenAndTheNextSignInRestoresAgain() async throws {
        let (account, backup) = (Account(), Backup())
        _ = try await open(flow(FakeSteps(account: account), MemoryStateStore(), backup))
        let steps = FakeSteps(account: account)
        let stateStore = MemoryStateStore()
        steps.killAt = .restoreSigner

        do {
            _ = try await open(flow(steps, stateStore, backup), attempt: PaykitOpenAttempt())
            XCTFail("expected the restore to fail")
        } catch is Killed {}
        let wallet = try await open(flow(steps, stateStore, backup), attempt: PaykitOpenAttempt())

        XCTAssertEqual(wallet, "wallet")
        XCTAssertEqual(steps.references.count, 1)
    }

    func testASignOutDuringTheApprovalRestoresNoSigner() async throws {
        let (account, backup) = (Account(), Backup())
        let other = FakeSteps(account: account)
        _ = try await open(flow(other, MemoryStateStore(), backup))
        let steps = FakeSteps(account: account)
        let attempt = PaykitOpenAttempt()
        // A sign-out, a wipe and a change of identity all end the attempt first.
        steps.onApprove = { attempt.end() }

        do {
            _ = try await open(flow(steps, MemoryStateStore(), backup), attempt: attempt)
            XCTFail("expected the ended attempt to stop the enrollment")
        } catch is CancellationError {}

        XCTAssertFalse(steps.calls.contains(.restoreSigner))
        XCTAssertTrue(other.isSigner)
    }

    func testOnlyANewAppAwaitsItsFirstRead() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        _ = try await open(flow(steps, stateStore))
        XCTAssertEqual(stateStore.state?.awaitsFirstRead, true)

        _ = try await open(flow(steps, stateStore))
        XCTAssertEqual(stateStore.state?.awaitsFirstRead, true, "A restart before that read changes nothing")

        try stateStore.feedWasRead()
        _ = try await open(flow(steps, stateStore))
        XCTAssertNil(stateStore.state?.awaitsFirstRead)

        let restored = MemoryStateStore()
        _ = try await open(opening(FakeSteps(), restored) { self.stored })
        XCTAssertNotNil(restored.state?.appId)
        XCTAssertNil(restored.state?.awaitsFirstRead, "A backup brings the list of the blocked with it")
    }

    func testNoMarkerStartsAFreshEnrollment() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        _ = try await open(flow(steps, stateStore))
        let firstReference = try XCTUnwrap(stateStore.state?.reference)

        stateStore.state = nil
        var counter: UInt8 = 100
        let fresh = PaykitEnrollmentFlow(
            steps: steps, stateStore: stateStore, signerIds: Backup().signerIds, clientId: "bitkit.to", identity: pubkyA,
            dispatchOrigin: "https://dispatch.example"
        ) { count in
            counter += 1
            return Data(repeating: counter, count: count)
        }
        _ = try await open(fresh)

        XCTAssertNotEqual(stateStore.state?.reference, firstReference)
        XCTAssertEqual(steps.references.count, 2)
    }

    func testAMarkerForAnotherIdentityStartsAFreshEnrollmentForTheActiveOne() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        _ = try await open(flow(steps, stateStore, identity: pubkyA))
        let firstReference = try XCTUnwrap(stateStore.state?.reference)
        stateStore.state?.appId = nil

        var counter: UInt8 = 100
        let other = PaykitEnrollmentFlow(
            steps: steps, stateStore: stateStore, signerIds: Backup().signerIds, clientId: "bitkit.to", identity: pubkyB,
            dispatchOrigin: "https://dispatch.example"
        ) { count in
            counter += 1
            return Data(repeating: counter, count: count)
        }
        _ = try await open(other)

        XCTAssertNotEqual(stateStore.state?.reference, firstReference)
        XCTAssertEqual(stateStore.state?.identity, pubkyB)
        XCTAssertEqual(steps.references.count, 2)
    }

    func testAnAppRingApprovedOpensThoughTheMarkerNamesItsPubkyAsRingDoes() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        _ = try await open(flow(steps, stateStore))
        stateStore.state?.identity = ringPubkyA
        steps.calls = []

        _ = try await open(flow(steps, stateStore))

        XCTAssertEqual(steps.calls, [.load])
    }

    func testAMarkerSavedWithoutAnIdentityStillDecodesAndEnrollsAfresh() async throws {
        let legacy = Data(#"{"reference":"AQ==","clientKey":"Ag==","authSecret":"Aw=="}"#.utf8)
        let decoded = try JSONDecoder().decode(PaykitEnrollmentState.self, from: legacy)
        XCTAssertNil(decoded.identity)
        XCTAssertEqual(decoded.reference, Data([1]))

        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        stateStore.state = decoded
        _ = try await open(flow(steps, stateStore))

        XCTAssertNotEqual(stateStore.state?.reference, decoded.reference)
        XCTAssertEqual(stateStore.state?.identity, pubkyA)
    }

    func testAPendingMarkerForOtherScopesStartsAFreshEnrollmentWithTheCurrentScopes() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        var payOnly = flow(steps, stateStore)
        payOnly.scopes = WalletScopes(pay: true).recordKey
        _ = try await open(payOnly)
        let firstReference = try XCTUnwrap(stateStore.state?.reference)
        XCTAssertEqual(stateStore.state?.scopes, "pay")
        stateStore.state?.appId = nil

        var counter: UInt8 = 100
        let current = PaykitEnrollmentFlow(
            steps: steps, stateStore: stateStore, signerIds: Backup().signerIds, clientId: "bitkit.to", identity: pubkyA,
            dispatchOrigin: "https://dispatch.example"
        ) { count in
            counter += 1
            return Data(repeating: counter, count: count)
        }
        _ = try await open(current)

        XCTAssertNotEqual(stateStore.state?.reference, firstReference)
        XCTAssertEqual(stateStore.state?.scopes, PaykitSdkEnrollmentSteps.scopes.recordKey)
        XCTAssertEqual(
            PaykitSdkEnrollmentSteps.scopes.recordKey,
            "pay,request,allowance,allowanceExecute,contacts,manageContacts,recovery"
        )
    }

    func testAMarkerSavedWithoutScopesStillDecodesAndEnrollsAfresh() async throws {
        let legacy = Data(#"{"reference":"AQ==","clientKey":"Ag==","authSecret":"Aw==","identity":"\#(pubkyA)"}"#.utf8)
        let decoded = try JSONDecoder().decode(PaykitEnrollmentState.self, from: legacy)
        XCTAssertNil(decoded.scopes)

        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        stateStore.state = decoded
        _ = try await open(flow(steps, stateStore))

        XCTAssertNotEqual(stateStore.state?.reference, decoded.reference)
        XCTAssertEqual(stateStore.state?.scopes, PaykitSdkEnrollmentSteps.scopes.recordKey)
    }
}

private extension PaykitWalletLifecycle {
    /// A start that is in line on the actor once this returns, before any step the caller takes next.
    func queueStart() -> Task<Void, Never> {
        Task { await start() }
    }
}

final class PaykitWalletLifecycleTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        private var _attempt: PaykitOpenAttempt?
        private var _released = false
        private var _opened = 0
        private var _identity = "a"
        private var _openIdentity: String?

        var events: [String] {
            lock.withLock { _events }
        }

        /// The one signed in now.
        var identity: String {
            get { lock.withLock { _identity } }
            set { lock.withLock { _identity = newValue } }
        }

        /// The one the open wallet opened for.
        var openIdentity: String? {
            get { lock.withLock { _openIdentity } }
            set { lock.withLock { _openIdentity = newValue } }
        }

        var attempt: PaykitOpenAttempt? {
            lock.withLock { _attempt }
        }

        var released: Bool {
            lock.withLock { _released }
        }

        func record(_ event: String) {
            lock.withLock { _events.append(event) }
        }

        func opening(_ attempt: PaykitOpenAttempt) -> String {
            lock.withLock {
                _attempt = attempt
                _opened += 1
                return "wallet\(_opened)"
            }
        }

        func release() {
            lock.withLock { _released = true }
        }
    }

    private func makeLifecycle(
        _ recorder: Recorder, holdOpen: Bool = false, failRemoval: Bool = false, holdLeaving: Bool = false, tellsLeaving: Bool = false
    ) -> PaykitWalletLifecycle<String> {
        PaykitWalletLifecycle(operations: .init(
            open: { attempt in
                let name = recorder.opening(attempt)
                let identity = recorder.identity
                while holdOpen, !recorder.released {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
                recorder.openIdentity = identity
                if (try? attempt.write { recorder.record("marker \(name)") }) == nil {
                    recorder.record("marker refused")
                }
                return name
            },
            close: { recorder.record("close \($0)") },
            leave: { recorder.record("leave \($0)") },
            identityLeaves: {
                recorder.record("identity leaves \($0)")
                while holdLeaving, !recorder.released {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            },
            leaving: {
                if tellsLeaving {
                    recorder.record("leaving")
                }
            },
            isOfAnother: { recorder.openIdentity != recorder.identity },
            otherLeaves: { recorder.record("back up \($0)") },
            otherClosed: { recorder.record("other closed") },
            feed: { wallet, _ in
                recorder.record("feed \(wallet)")
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                recorder.record("feed ended \(wallet)")
            },
            removeStore: {
                recorder.record("remove store")
                if failRemoval {
                    throw CocoaError(.fileWriteNoPermission)
                }
            },
            opened: { recorder.record("opened") }
        ))
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0 ..< 2000 {
            if await condition() {
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func testAWipeDuringOpenShutsDownWhatTheStartOpenedAndWritesNothing() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, holdOpen: true)
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }

        let wipe = Task { try await lifecycle.wipe() }
        await waitUntil { recorder.attempt?.isCurrent == false }
        recorder.release()
        _ = await start.value
        try await wipe.value

        XCTAssertEqual(recorder.events, ["marker refused", "identity leaves wallet1", "close wallet1", "remove store"])
        XCTAssertFalse(recorder.events.contains("opened"))
        let wallet = await lifecycle.wallet
        XCTAssertNil(wallet)
    }

    func testTheWalletOfARemovedAppIsClosedAndForgottenBeforeTheNextAppsOpens() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        async let closed: Void = lifecycle.shutdown(while: { true }, then: { recorder.record("forget") })
        await waitUntil { recorder.attempt?.isCurrent == false }
        await lifecycle.start()
        await closed

        let steps = recorder.events.filter { ["close wallet1", "forget", "marker wallet2"].contains($0) }
        XCTAssertEqual(steps, ["close wallet1", "forget", "marker wallet2"])
        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet2")
        await lifecycle.shutdown()
    }

    func testTheWalletOfANewerAppStaysOpenWhenTheOneBeforeWasRemoved() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()

        await lifecycle.endStarts(while: { false })
        await lifecycle.shutdown(while: { false }, then: { recorder.record("forget") })

        XCTAssertEqual(recorder.attempt?.isCurrent, true)
        XCTAssertFalse(recorder.events.contains("forget"))
        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet1")
        await lifecycle.shutdown()
    }

    func testAnOpeningSavesNothingOnceItsAppWasRemoved() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, holdOpen: true)
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }

        // Without waiting for the opening, which may be what found the removal.
        await lifecycle.endStarts(while: { true })
        recorder.release()
        _ = await start.value

        XCTAssertEqual(recorder.events, ["marker refused", "close wallet1"])
        let wallet = await lifecycle.wallet
        XCTAssertNil(wallet)
    }

    /// The wallet that opened without its session stays open only while nothing tells that there is none.
    func testAnOpenWalletClosesOnceTheSessionAnswersThatItHasNone() async {
        let answers: [(error: Error?, closes: Bool)] = [
            (nil, false),
            (PubkyError.Transport(reason: "offline"), false),
            // How a 500 or 429 comes.
            (PubkyError.Transport(reason: "sign in (HTTP 500)"), false),
            (PubkyError.ConcurrentUpdate(reason: ""), false),
            (PubkyError.FetchFailed(reason: ""), false),
            (PubkyError.WriteFailed(reason: ""), false),
            (PubkyError.ResolutionFailed(reason: ""), false),
            (KeychainError.failedToLoad, false),
            (URLError(.timedOut), false),
            (CancellationError(), false),
            // Of a pubky made in Bitkit that waits for Ring: what the wallet holds stays readable.
            (PaykitSessionRefusal.Refused(), false),
            (PubkyServiceError.identityChanged, true),
            (PubkyError.Identity(reason: "signed out"), true),
            (PubkyError.AuthFailed(reason: "signed out"), true),
            (PubkyError.Refused(reason: "another app's session"), true),
            (PubkyError.InvalidCapabilities(reason: "no Dispatch"), true),
        ]
        for (error, closes) in answers {
            let recorder = Recorder()
            let lifecycle = makeLifecycle(recorder)
            await lifecycle.start()

            let failure = await lifecycle.check {
                let hasSession = try await PaykitWalletService.hasSession {
                    if let error {
                        throw error
                    }
                }
                XCTAssertEqual(hasSession, error == nil)
            }

            let wallet = await lifecycle.wallet
            XCTAssertEqual(wallet == nil, closes, "\(String(describing: error))")
            XCTAssertEqual(failure != nil, closes, "\(String(describing: error))")
            await lifecycle.shutdown()
            XCTAssertEqual(recorder.events.filter { $0 == "close wallet1" }.count, 1)
            XCTAssertFalse(recorder.events.contains("identity leaves wallet1"), "The user may only have to sign in again")
        }
    }

    func testASignOutOrWipeDuringTheSessionCheckWinsAndTheNextWalletStaysOpen() async {
        for wipes in [false, true] {
            let recorder = Recorder()
            let lifecycle = makeLifecycle(recorder)
            await lifecycle.start()

            let failure = await lifecycle.check {
                if wipes {
                    try await lifecycle.wipe()
                } else {
                    await lifecycle.shutdown(identityLeaves: true)
                }
                // Another identity signs in.
                await lifecycle.start()
                throw PubkyServiceError.identityChanged
            }

            XCTAssertNil(failure)
            let wallet = await lifecycle.wallet
            XCTAssertEqual(wallet, "wallet2")
            XCTAssertEqual(recorder.events.filter { $0.hasPrefix("close") }, ["close wallet1"])
            await lifecycle.shutdown()
        }
    }

    /// The user signs in with another pubky while the wallet of the one before, which needs no session, still opens or is open
    /// already. Several starts can follow a sign-in.
    func testTheWalletOfAnotherIdentityClosesForTheOneSignedInMeanwhile() async throws {
        for isStillOpening in [true, false] {
            let recorder = Recorder()
            let lifecycle = makeLifecycle(recorder, holdOpen: isStillOpening, tellsLeaving: true)
            let first = Task { await lifecycle.start() }
            await waitUntil { isStillOpening ? recorder.attempt != nil : recorder.events.contains("opened") }

            recorder.identity = "b"
            let starts = (1 ... 2).map { _ in Task { await lifecycle.start() } }
            try await Task.sleep(for: .milliseconds(20))
            recorder.release()
            _ = await first.value
            for start in starts {
                _ = await start.value
            }

            let wallet = await lifecycle.wallet
            XCTAssertEqual(wallet, "wallet2")
            XCTAssertEqual(recorder.openIdentity, "b")
            let events = recorder.events.filter { !$0.contains("feed") }
            XCTAssertEqual(
                events.filter { $0 != "back up wallet1" },
                ["marker wallet1", "opened", "leaving", "identity leaves wallet1", "close wallet1", "other closed", "marker wallet2", "opened"]
            )
            // Beside what the leaving identity takes back.
            let steps = ["leaving", "back up wallet1", "close wallet1"]
            XCTAssertEqual(events.filter { steps.contains($0) }, steps, "The next one deletes its store")
            await lifecycle.start()
            XCTAssertEqual(recorder.events.filter { $0 == "other closed" }.count, 1)
            await lifecycle.shutdown()
        }
    }

    func testOnlyAnotherIdentitySignedInMakesTheOpenWalletAnothers() throws {
        let own = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let other = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "02", count: 32))
        let raw = String(own.dropFirst("pubky".count))
        let cases: [(open: String?, held: String?, isOfAnother: Bool)] = [
            (own, own, false), (own, raw, false), (own, nil, false), (nil, other, false), (own, other, true),
        ]
        for (open, held, isOfAnother) in cases {
            XCTAssertEqual(PaykitWalletService.isOfAnother(open: open, held: held), isOfAnother, "\(String(describing: held))")
        }
    }

    /// What it takes back can wait for a server that doesn't answer, while the user looks at the lists.
    func testTheListsLearnOfASignOutBeforeItTakesAnythingBack() async {
        for isAway in [false, true] {
            let recorder = Recorder()
            let lifecycle = makeLifecycle(recorder, holdLeaving: true, tellsLeaving: true)
            await lifecycle.start()
            if isAway {
                await lifecycle.pause()
            }

            let shutdown = Task {
                await lifecycle.shutdown(identityLeaves: true, teardown: { _ in }, installed: { isAway ? "installed" : nil })
            }
            await waitUntil { recorder.events.contains { $0.hasPrefix("identity leaves") } }
            let wallet = await lifecycle.openedWallet()

            XCTAssertNil(wallet)
            XCTAssertEqual(
                recorder.events.filter { !$0.contains("feed") }.suffix(2),
                ["leaving", isAway ? "identity leaves installed" : "identity leaves wallet1"]
            )
            recorder.release()
            await shutdown.value
        }
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, tellsLeaving: true)
        await lifecycle.start()
        await lifecycle.shutdown()
        XCTAssertFalse(recorder.events.contains("leaving"), "The user stays signed in")
    }

    /// Whoever asks while a check runs gets its answer, but not that of an earlier wallet's.
    func testTheSessionOfTheOpenWalletIsCheckedOnceAtATime() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        let check: @Sendable () async throws -> Void = {
            recorder.record("check")
            while !recorder.released {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        var checks = (1 ... 3).map { _ in Task { await lifecycle.check(check) } }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(recorder.events.filter { $0 == "check" }.count, 1)

        await lifecycle.shutdown()
        await lifecycle.start()
        checks.append(Task { await lifecycle.check(check) })
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(recorder.events.filter { $0 == "check" }.count, 2)

        recorder.release()
        for check in checks {
            _ = await check.value
        }
        _ = await lifecycle.check(check)
        XCTAssertEqual(recorder.events.filter { $0 == "check" }.count, 3, "The next one asks again")
        await lifecycle.shutdown()
    }

    func testTheLastBackupBeforeASignOutHasAShortLimitAndIsTheOtherPhonesOnceThatTookOver() async {
        defer { PaykitWalletPause.shared.set(false) }
        let backups = OSAllocatedUnfairLock(initialState: 0)
        for (isPaused, expected) in [(false, 1), (true, 1), (false, 2)] {
            PaykitWalletPause.shared.set(isPaused)
            await PaykitWalletService.backUpLastChanges(in: RemoteCleanup()) { backups.withLock { $0 += 1 } }
            XCTAssertEqual(backups.withLock { $0 }, expected, "paused: \(isPaused)")
        }

        let cleanup = await RemoteCleanup(limit: .milliseconds(3100))
        let started = ContinuousClock.now
        await PaykitWalletService.backUpLastChanges(in: cleanup) { try? await Task.sleep(for: .seconds(20)) }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3), "What follows has three seconds left")
    }

    func testOnlyAWalletThisPhoneEnrolledForTheIdentityOpensBeforeItsSession() {
        let scopes = PaykitSdkEnrollmentSteps.scopes.recordKey
        var enrolled = PaykitEnrollmentState(reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]))
        enrolled.identity = pubkyA
        enrolled.scopes = scopes
        var namedByRing = enrolled
        namedByRing.identity = ringPubkyA
        var unfinished = enrolled
        unfinished.appId = nil
        var restoring = enrolled
        restoring.isRestoring = true
        var olderScopes = enrolled
        olderScopes.scopes = "older"
        let states: [(PaykitEnrollmentState?, identity: String, databaseExists: Bool, isEnrolled: Bool)] = [
            (enrolled, pubkyA, true, true),
            (namedByRing, pubkyA, true, true),
            (enrolled, pubkyB, true, false),
            (enrolled, pubkyA, false, false),
            (unfinished, pubkyA, true, false),
            (restoring, pubkyA, true, false),
            (olderScopes, pubkyA, true, false),
            (nil, pubkyA, true, false),
        ]
        for (index, state) in states.enumerated() {
            XCTAssertEqual(
                PaykitWalletService.isEnrolled(state.0, identity: state.identity, databaseExists: state.databaseExists), state.isEnrolled,
                "\(index)"
            )
        }
    }

    func testAStartAndAWipeWaitForAWakeAndTheWipeEndsIt() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        let wake = Task {
            await lifecycle.whileClosed { attempt -> Bool? in
                recorder.record("wake")
                while attempt.isCurrent, !recorder.released {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                recorder.record(attempt.isCurrent ? "wake done" : "wake stopped")
                return true
            }
        }
        await waitUntil { recorder.events.contains("wake") }

        let start = Task { await lifecycle.start() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(recorder.events, ["wake"], "The start waits for the wake, so it never finds the store in use")
        recorder.release()
        _ = await wake.value
        _ = await start.value
        let wakeWhileOpen = await lifecycle.whileClosed { _ -> Bool? in true }
        XCTAssertNil(wakeWhileOpen, "No wake opens a second handle while the app holds the wallet")
        await lifecycle.shutdown()

        let recorder2 = Recorder()
        let wiped = makeLifecycle(recorder2)
        let wake2 = Task {
            await wiped.whileClosed { attempt -> Bool? in
                recorder2.record("wake")
                while attempt.isCurrent {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                recorder2.record("wake stopped")
                return nil
            }
        }
        await waitUntil { recorder2.events.contains("wake") }
        try await wiped.wipe()
        _ = await wake2.value

        XCTAssertEqual(recorder2.events, ["wake", "wake stopped", "remove store"], "The wipe ends the wake and deletes the store after it")
    }

    func testAStartWaitsForWhatRunsOnceTheWalletIsClosed() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        let first = recorder.attempt

        let swap = Task { try await lifecycle.shutdown { recorder.record("swap") } }
        await waitUntil { first?.isCurrent == false }
        await lifecycle.start()
        try await swap.value

        let order = recorder.events.filter { ["close wallet1", "swap", "marker wallet2"].contains($0) }
        XCTAssertEqual(order, ["close wallet1", "swap", "marker wallet2"], "Never a store that is being replaced")
        await lifecycle.shutdown()
    }

    func testACloseReturnsWhileTheFeedWaits() async {
        let waker = PaykitFeedWaker<Int>()
        let waiting = expectation(description: "the feed waits")
        let recorder = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in "wallet" },
            close: { _ in },
            feed: { _, _ in
                while !Task.isCancelled {
                    // A wallet call that ignores cancellation and never answers.
                    _ = try? await waker.wait {
                        waiting.fulfill()
                        try? await Task.sleep(for: .seconds(3600))
                        return 0
                    }
                }
            },
            removeStore: {},
            endFeedWait: { waker.reset() },
            feedEnded: { recorder.record("feed ended") }
        ))
        await lifecycle.start()
        await fulfillment(of: [waiting], timeout: 5)

        await lifecycle.shutdown()

        XCTAssertEqual(recorder.events, ["feed ended"], "The close ended the wait and saw the feed end")
    }

    func testAShutdownWithNoFeedStillEndsTheFeedsWaitAndReads() async {
        let recorder = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in nil },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {},
            endFeedWait: { recorder.record("end wait") },
            feedEnded: { recorder.record("feed ended") }
        ))

        await lifecycle.shutdown()

        XCTAssertEqual(recorder.events, ["end wait", "feed ended"], "A wake or reads from before the shutdown go with it")
    }

    func testAWipeWaitsForAPaymentOutcomeStillBeingHandledBeforeItRemovesTheStore() async throws {
        let recorder = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in "wallet" },
            close: { _ in recorder.record("close") },
            feed: { _, _ in },
            removeStore: { recorder.record("remove store") },
            drain: {
                try? await Task.sleep(for: .milliseconds(50))
                recorder.record("outcome handled")
            }
        ))
        await lifecycle.start()

        try await lifecycle.wipe()

        XCTAssertEqual(recorder.events, ["close", "outcome handled", "remove store"])
    }

    func testATeardownDuringOpenNeverSeesTheLateWalletAndStartsNoFeed() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, holdOpen: true)
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }

        let shutdown = Task { await lifecycle.shutdown { recorder.record("teardown \($0)") } }
        await waitUntil { recorder.attempt?.isCurrent == false }
        recorder.release()
        _ = await start.value
        await shutdown.value

        XCTAssertEqual(recorder.events, ["marker refused", "close wallet1"], "The late open closes what it opened and starts no feed")
    }

    func testATeardownWithNoWalletOpenRunsOnTheInstalledOneAndClosesItBeforeAStart() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)

        let shutdown = Task {
            await lifecycle.shutdown(teardown: {
                recorder.record("teardown \($0)")
                while !recorder.released {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }, installed: { "installed" })
        }
        await waitUntil { recorder.events.contains("teardown installed") }
        let open = await lifecycle.wallet
        XCTAssertNil(open, "It never counts as the running wallet")
        let start = Task { await lifecycle.start() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(recorder.attempt, "A start waits for it, so the store never has two")
        recorder.release()
        await shutdown.value
        _ = await start.value

        await waitUntil { recorder.events.contains("feed wallet1") }
        XCTAssertEqual(Array(recorder.events.prefix(3)), ["teardown installed", "close installed", "marker wallet1"])

        // The open wallet makes its own last calls, and a stop without a teardown opens none.
        await lifecycle.shutdown(teardown: { recorder.record("teardown \($0)") }, installed: { "installed" })
        try await lifecycle.wipe()
        XCTAssertEqual(recorder.events.filter { $0.hasPrefix("teardown") }, ["teardown installed", "teardown wallet1"])
        XCTAssertEqual(recorder.events.filter { $0 == "close installed" }.count, 1)
    }

    func testATeardownThatOvertakesAStartRunsOnTheInstalledWallet() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, holdOpen: true)
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }

        let shutdown = Task {
            await lifecycle.shutdown(teardown: { recorder.record("teardown \($0)") }, installed: { "installed" })
        }
        await waitUntil { recorder.attempt?.isCurrent == false }
        recorder.release()
        _ = await start.value
        await shutdown.value

        XCTAssertEqual(recorder.events, ["marker refused", "close wallet1", "teardown installed", "close installed"])
    }

    func testTheFeedStopsBeforeTheTeardownMakesItsLastCalls() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        await lifecycle.shutdown { wallet in
            for _ in 0 ..< 2000 where !recorder.events.contains("feed ended \(wallet)") {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            recorder.record("teardown \(wallet)")
        }

        let events = recorder.events
        XCTAssertLessThan(
            events.firstIndex(of: "feed ended wallet1") ?? .max, events.firstIndex(of: "teardown wallet1") ?? -1,
            "No receive runs while the teardown withdraws"
        )
    }

    func testNothingElseGetsTheWalletWhileATeardownRuns() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        await lifecycle.shutdown { wallet in
            XCTAssertEqual(wallet, "wallet1")
            // A start asked for meanwhile makes the next start's attempt, which the closing wallet must not come with.
            _ = await lifecycle.currentAttempt()
            let open = await lifecycle.openWallet()
            XCTAssertNil(open)
        }

        let closed = await lifecycle.openWallet()
        XCTAssertNil(closed)
    }

    func testOverlappingShutdownsTearTheWalletDownOnceBeforeItCloses() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        async let first: Void = lifecycle.shutdown { recorder.record("teardown \($0)") }
        async let second: Void = lifecycle.shutdown { recorder.record("teardown \($0)") }
        _ = await (first, second)

        let events = recorder.events
        XCTAssertEqual(events.filter { $0.hasPrefix("teardown") }, ["teardown wallet1"])
        XCTAssertLessThan(
            events.firstIndex(of: "teardown wallet1") ?? .max, events.firstIndex(of: "close wallet1") ?? -1,
            "The wallet closes only after its teardown"
        )
    }

    func testWipeRemovesTheStoreOnlyAfterTheFeedEnded() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        try await lifecycle.wipe()

        // The feed may end before or after the wallet's close returns, but always before the store goes.
        XCTAssertEqual(recorder.events.last, "remove store")
        XCTAssertEqual(
            Set(recorder.events.dropLast()),
            ["marker wallet1", "feed wallet1", "opened", "identity leaves wallet1", "close wallet1", "feed ended wallet1"]
        )
    }

    func testAWipeThatCannotDeleteTheStoreFails() async throws {
        let lifecycle = makeLifecycle(Recorder(), failRemoval: true)

        do {
            try await lifecycle.wipe()
            XCTFail("A store left on disk fails the wipe")
        } catch is CocoaError {}
    }

    func testAStartAfterShutdownOpensAgainAndAStartWhileOpenDoesNothing() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await lifecycle.start()
        await lifecycle.shutdown()
        await lifecycle.start()

        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet2")
        XCTAssertEqual(recorder.events.filter { $0.hasPrefix("marker") || $0.hasPrefix("close") }, [
            "marker wallet1", "close wallet1", "marker wallet2",
        ])
        await lifecycle.shutdown()
    }

    func testOpeningSignalsOnceAndAStartWithNothingToOpenDoesNot() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await lifecycle.start()
        XCTAssertEqual(recorder.events.filter { $0 == "opened" }.count, 1)
        await lifecycle.shutdown()

        let empty = Recorder()
        let nothing = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in nil },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {},
            opened: { empty.record("opened") },
            nothingToOpen: { empty.record("nothing to open") }
        ))
        await nothing.start()
        XCTAssertEqual(empty.events, ["nothing to open"])
    }

    /// As where the user switched Paykit off before: no wallet was open to close.
    @MainActor
    func testAStartWithPaykitOffForgetsTheSubscriptionReminders() async {
        snapshotAppDefaults(PaykitUISwitch.key)
        PaykitFeatureFlags.uiSwitch.isOn = false
        let tap = PaykitSubscriptionReminders.Tap.shared
        tap.due = .init(requestHash: Data(repeating: 1, count: 32), periodStart: 1000)
        defer { tap.due = nil }

        await PaykitWalletService.shared.start()

        XCTAssertNil(tap.due, "It would wait for a wallet that never opens")
    }

    func testAStartQueuedBeforeAShutdownOpensNothingAfterIt() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, holdOpen: true)
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }
        let queued = await lifecycle.queueStart()

        let shutdown = Task { await lifecycle.shutdown() }
        await waitUntil { recorder.attempt?.isCurrent == false }
        recorder.release()
        _ = await start.value
        _ = await queued.value
        await shutdown.value

        XCTAssertEqual(recorder.events, ["marker refused", "close wallet1"])
        let wallet = await lifecycle.wallet
        XCTAssertNil(wallet)
    }

    func testAStartAnswersWithWhatKeptTheWalletClosed() async {
        for (failure, wallet) in [(WalletError.SignerRestoreRequired, nil), (nil, nil), (nil, "wallet")] as [(WalletError?, String?)] {
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { _ in
                    if let failure {
                        throw failure
                    }
                    return wallet
                },
                close: { _ in },
                feed: { _, _ in },
                removeStore: {}
            ))

            let answer = await lifecycle.start()

            XCTAssertEqual(PaykitWalletService.isManagedElsewhere(answer), failure != nil)
            XCTAssertEqual(answer == nil, failure == nil)
            await lifecycle.shutdown()
        }
    }

    private struct FixedMarker: PaykitEnrollmentStateStore {
        let state: Result<PaykitEnrollmentState?, Error>

        func load() throws -> PaykitEnrollmentState? {
            try state.get()
        }

        func save(_: PaykitEnrollmentState) throws {}
    }

    private struct Unreadable: Error {}

    private static let deletedPubky = "pubky" + String(repeating: "y", count: 52)

    private func marker(appId: Data? = nil, removed: Data? = nil, of identity: String = deletedPubky) -> PaykitEnrollmentState {
        PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: appId, identity: identity, scopes: "s",
            removedAppId: removed
        )
    }

    func testAProfileStaysWhileItsWalletCantBeOpened() async {
        let mayPass: [Error] = [
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")),
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")),
            PubkyError.Transport(reason: "offline"), PubkyError.AuthFailed(reason: "expired"), URLError(.notConnectedToInternet),
            WalletError.Storage(failure: .InUse), WalletError.Storage(failure: .Corrupt), WalletError.UpdateRequired,
            WalletError.Recovery(failure: PaykitFakeFailure(code: "certificate_refused")),
            // The signer's ID can still come with the wallet backup, and the next launch may bring it back once more.
            WalletError.SignerRestoreRequired, PaykitSignerRestoreUsed(),
            PubkyServiceError.identityChanged, CancellationError(),
        ]
        // Whether a deletion is refused whose start answers so, before it or by its check.
        func isRefused(
            _ marker: PaykitEnrollmentState?, backup: Result<Bool, Error> = .success(false), _ start: @escaping () async -> Error?
        ) async -> Bool {
            let hasWallet = {
                try await PaykitWalletService.mayHaveWallet(
                    isAvailable: true, isSwitchOn: true, ringPubky: nil, signedIn: { (Self.deletedPubky, true) },
                    hasBackup: { _ in try backup.get() }, store: FixedMarker(state: .success(marker))
                )
            }
            do {
                try await PaykitWalletService.openBeforeProfileDeletion(hasWallet: hasWallet, within: .milliseconds(200), start: start)
                let found = try await PaykitWalletService.subscriptionsBeforeProfileDeletion(isOpen: { false }, hasWallet: hasWallet)
                XCTAssertNil(found)
                return false
            } catch {
                return true
            }
        }
        let installed = marker(appId: Data([4]))
        let notSigner = { () async -> Error? in WalletError.NotSigner }

        let isFreeToGo = await !isRefused(nil, notSigner)
        XCTAssertTrue(isFreeToGo, "No opening ever gets a wallet here")
        let isInstalledRefused = await isRefused(installed, notSigner)
        XCTAssertTrue(isInstalledRefused, "The other signer can be the phone that uses the profile")
        let backups: [Result<Bool, Error>] = [.success(true), .failure(Unreadable())]
        for backup in backups {
            let isRefused = await isRefused(nil, backup: backup, notSigner)
            XCTAssertTrue(isRefused, "Another phone of this wallet may have an app: \(backup)")
        }
        // Each goes by its own start, whatever the one before was told.
        for failure in mayPass {
            let isRefused = await (isRefused(installed) { failure }, isRefused(nil) { failure })
            XCTAssertTrue(isRefused.0, "Its subscriptions are told once it opens: \(failure)")
            XCTAssertTrue(isRefused.1, "Another phone may use the profile: \(failure)")
        }
        let isRefusedWithoutWallet = await isRefused(nil) { nil }
        XCTAssertTrue(isRefusedWithoutWallet, "Nothing opened, as while a wallet restore isn't over")
        let isRefusedWithoutAnswer = await isRefused(nil) {
            try? await Task.sleep(for: .seconds(5))
            return nil
        }
        XCTAssertTrue(isRefusedWithoutAnswer)
    }

    func testADeletionGoesOnWithoutAWalletOnlyWhereThisPhoneCanHaveNone() async throws {
        func hasWallet(
            _ state: PaykitEnrollmentState?, isAvailable: Bool = true, isSwitchOn: Bool = true, ringPubky: String? = nil,
            isKeyHere: Bool = true, foundOtherSigner: Bool = false, isApprovedByRing: Bool = false
        ) async throws -> Bool {
            try await PaykitWalletService.mayHaveWallet(
                isAvailable: isAvailable, isSwitchOn: isSwitchOn, ringPubky: ringPubky, signedIn: { (Self.deletedPubky, isKeyHere) },
                foundOtherSigner: foundOtherSigner, isApprovedByRing: { $0 == Self.deletedPubky && isApprovedByRing },
                hasBackup: { _ in false }, store: FixedMarker(state: .success(state))
            )
        }
        let (app, next) = (Data([4]), Data([5]))

        // For a pubky made in Bitkit, Bitkit enrolls an app by itself, also after one that was removed.
        let cases: [(name: String, state: PaykitEnrollmentState?, hadApp: Bool, ofRing: Bool)] = [
            ("never set up", nil, false, false),
            ("asked for, never installed", marker(), false, false),
            ("installed for another pubky", marker(appId: app, of: "pubky" + String(repeating: "o", count: 52)), false, false),
            ("installed", marker(appId: app), true, true),
            ("removed", marker(appId: app, removed: app), true, false),
            ("removed, the next one asked for", marker(removed: app), true, false),
            ("removed, the next one installed", marker(appId: next, removed: app), true, true),
        ]
        for (name, state, hadApp, ofRing) in cases {
            let ofBitkit = try await hasWallet(state)
            XCTAssertTrue(ofBitkit, "Made in Bitkit: \(name)")
            let withOtherSigner = try await hasWallet(state, foundOtherSigner: true)
            XCTAssertEqual(withOtherSigner, hadApp, "Another installation signs: \(name)")
            let withoutKey = try await hasWallet(state, isKeyHere: false)
            XCTAssertEqual(withoutKey, hadApp, "Only its session is here: \(name)")
            let ofRingHere = try await hasWallet(state, ringPubky: Self.deletedPubky)
            XCTAssertEqual(ofRingHere, ofRing, "Managed by Pubky Ring: \(name)")
            let approved = try await hasWallet(state, ringPubky: Self.deletedPubky, isApprovedByRing: true)
            XCTAssertTrue(approved, "Approved by Pubky Ring, not installed yet: \(name)")
            for ringPubky in [nil, Self.deletedPubky] {
                let switchedOff = try await hasWallet(state, isSwitchOn: false, ringPubky: ringPubky, isApprovedByRing: true)
                XCTAssertEqual(switchedOff, hadApp, "Switched off, so nobody can ask it: \(name), \(ringPubky ?? "made in Bitkit")")
            }
            let withoutPayments = try await hasWallet(state, isAvailable: false)
            XCTAssertFalse(withoutPayments, "A build without payments: \(name)")
        }
    }

    /// Neither says that nobody is signed in or that no wallet is here.
    func testADeletionWaitsForAKeyStoreThatCantBeRead() async throws {
        let stores: [(key: Result<String?, Error>, marker: Result<PaykitEnrollmentState?, Error>)] = [
            (.failure(Unreadable()), .success(marker(appId: Data([4])))), (.success(nil), .failure(Unreadable())),
        ]
        for (key, marker) in stores {
            do {
                _ = try await PaykitWalletService.mayHaveWallet(
                    isAvailable: true, isSwitchOn: true, ringPubky: nil,
                    signedIn: { try await PaykitWalletService.signedInPubky(storedKey: { try key.get() }, session: { Self.deletedPubky }) },
                    foundOtherSigner: false, store: FixedMarker(state: marker)
                )
                XCTFail("Expected no answer")
            } catch is Unreadable {}
        }
        let secret = String(repeating: "01", count: 32)
        let withKey = try await PaykitWalletService.signedInPubky(storedKey: { secret }, session: { throw Unreadable() })
        XCTAssertEqual(withKey.pubky, try PubkyProfileManager.publicKeyFromSecretKey(secret))
        XCTAssertTrue(withKey.isKeyHere)
        let withSession = try await PaykitWalletService.signedInPubky(storedKey: { nil }, session: { Self.deletedPubky })
        XCTAssertEqual(withSession.pubky, Self.deletedPubky)
        XCTAssertFalse(withSession.isKeyHere)
    }

    func testADeletionJudgesSubscriptionsOnlyByItsOwnRead() async throws {
        let paused = PaykitRequestsError.walletPaused
        var events: [String] = []
        let running = PaykitRunningSubscription(id: .sent(UUID()))
        func found(
            isOpen: Bool = true, hasWallet: Bool = true, isOfRing: Bool = false, held: [PaykitRunningSubscription] = [],
            _ readNow: @escaping () async throws -> [PaykitRunningSubscription]
        ) async -> Result<PaykitBeforeProfileDeletion?, Error> {
            do {
                return try await .success(PaykitWalletService.subscriptionsBeforeProfileDeletion(
                    isOpen: { isOpen }, hasWallet: { hasWallet }, isOfRing: { isOfRing }, within: .milliseconds(200),
                    readNow: { canEnd, _ in
                        try await PaykitBeforeProfileDeletion(running: .init(subscriptions: readNow(), isWhole: true), canEnd: canEnd)
                    },
                    held: {
                        events.append("held")
                        return PaykitRunningSubscriptions(subscriptions: held, isWhole: true)
                    }, wakeFeed: { events.append("wake") }
                ))
            } catch {
                return .failure(error)
            }
        }
        func refusal(_ result: Result<PaykitBeforeProfileDeletion?, Error>) -> PaykitRequestsError? {
            guard case let .failure(error) = result else { return nil }
            return error as? PaykitRequestsError
        }

        let accepted = await found { [running] }
        XCTAssertEqual(try accepted.get()?.running.subscriptions, [running], "The other phone accepted it")
        XCTAssertEqual(try accepted.get()?.canEnd, true)
        let ofRing = await found(isOfRing: true) { [running] }
        XCTAssertEqual(try ofRing.get()?.canEnd, false)
        let none = await found(held: [running]) { [] }
        XCTAssertEqual(try none.get()?.running.subscriptions, [])
        let isPaused = await found { throw paused }
        XCTAssertEqual(refusal(isPaused), .walletPaused)
        let isEndless = await found {
            try? await Task.sleep(for: .seconds(5))
            return []
        }
        XCTAssertEqual(refusal(isEndless), .walletUnavailable)

        // Closed since, as for the background.
        let isClosed = await found(isOpen: false) { [] }
        XCTAssertEqual(refusal(isClosed), .walletUnavailable)
        let isWithoutWallet = await found(isOpen: false, hasWallet: false) { throw paused }
        XCTAssertNil(try isWithoutWallet.get(), "A pubky without a Paykit wallet")
        XCTAssertEqual(events, [])

        // No read gets further once Pubky Ring removed the app. A pubky made in Bitkit gets a new one.
        let removed = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "app_removed"))
        let isRemovedByRing = await found(isOfRing: true, held: [running]) { throw removed }
        XCTAssertEqual(try isRemovedByRing.get()?.running.subscriptions, [running], "What the wallet holds")
        XCTAssertEqual(try isRemovedByRing.get()?.canEnd, false)
        XCTAssertEqual(events, ["held"], "The feed's next read closes the wallet")
        let isRemoved = await found { throw removed }
        XCTAssertThrowsError(try isRemoved.get()) { XCTAssertTrue(PaykitWalletService.isRemoved($0), "\($0)") }
        XCTAssertEqual(events, ["held", "wake"], "The feed's next read enrolls the new app")
    }

    func testOnlyANewSignInAllowsAnotherSignerRestore() async {
        let restores = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { attempt in
                _ = try await attempt.restoringSigner {
                    restores.record("restore")
                    return Data()
                }
                return nil
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {}
        ))

        await lifecycle.start()
        await lifecycle.start()
        XCTAssertEqual(restores.events.count, 1, "A start that tries again takes nothing back from the device that signs now")
        await lifecycle.shutdown()
        await lifecycle.start()
        XCTAssertEqual(restores.events.count, 2)
    }

    /// Lifecycles whose first opening fails, one for each of `failures`, with the openings each of them records.
    private func startsThatFail(_ failures: [Error]) async -> [(failure: Error, openings: Recorder, lifecycle: PaykitWalletLifecycle<String>)] {
        var starts: [(failure: Error, openings: Recorder, lifecycle: PaykitWalletLifecycle<String>)] = []
        for failure in failures {
            let openings = Recorder()
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { attempt in
                    let name = openings.opening(attempt)
                    openings.record(name)
                    guard name != "wallet1" else { throw failure }
                    return name
                },
                close: { _ in },
                feed: { _, _ in },
                removeStore: {}
            ))
            let answer = await lifecycle.start()
            XCTAssertNotNil(answer, "Whoever starts it learns at once that the wallet stays closed")
            starts.append((failure, openings, lifecycle))
        }
        return starts
    }

    func testAStartThatCouldntReachSomethingIsMadeAgainByItself() async {
        let starts = await startsThatFail([
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")),
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")),
            PubkyError.Transport(reason: "offline"),
            VssError.ConnectionError(errorDetails: "offline"),
        ])

        for (failure, _, lifecycle) in starts {
            await waitUntil { await lifecycle.wallet != nil }
            let wallet = await lifecycle.wallet
            XCTAssertEqual(wallet, "wallet2", "\(failure)")
            XCTAssertFalse(lifecycle.isAway)
            await lifecycle.shutdown()
        }
    }

    /// As while the notification extension reads a push.
    func testAStartThatFindsTheStoreInUseIsMadeAgainByItself() async {
        let starts = await startsThatFail([WalletError.Storage(failure: .InUse)])

        await waitUntil { await starts[0].lifecycle.wallet != nil }

        let wallet = await starts[0].lifecycle.wallet
        XCTAssertEqual(wallet, "wallet2")
        await starts[0].lifecycle.shutdown()
    }

    /// As when Dispatch limits the rate.
    func testAStartIsNotMadeAgainByItselfBeforeTheServerAllowsIt() async {
        for (asked, pause) in [(UInt64(1500), Duration.milliseconds(1500)), (10, .seconds(1))] {
            let began = ContinuousClock.now
            let failure = PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: asked)
            let starts = await startsThatFail([WalletError.RetryLater(failure: failure)])

            await waitUntil { await starts[0].lifecycle.wallet != nil }

            XCTAssertGreaterThanOrEqual(began.duration(to: .now), pause)
            XCTAssertEqual(starts[0].openings.events, ["wallet1", "wallet2"])
            await starts[0].lifecycle.shutdown()
        }
    }

    private enum Tap {
        @TaskLocal static var opens = false
    }

    /// The next tries by itself don't open it here, so only the tap's own does.
    func testATapOpensTheWalletWithoutThePauseBeforeTheNextTry() async {
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in
                guard Tap.opens else { throw PubkyError.Transport(reason: "offline") }
                return "wallet"
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {}
        ))
        let failure = await lifecycle.start()
        XCTAssertNotNil(failure)

        let answered: Void? = await withDeadline(.seconds(60)) { await Tap.$opens.withValue(true) { await lifecycle.startOnTap() } }

        XCTAssertNotNil(answered, "The tap ends before the limit")
        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet")
        await lifecycle.shutdown()
    }

    /// Neither by itself, also where that was due already, nor on a tap or whatever else starts it.
    func testNoTryReachesAServerBeforeItAllowsIt() async throws {
        enum Next { case start, tap }
        let cases: [(name: String, asked: [UInt64?], next: Next)] = [
            ("a tap", [1500, 1500], .tap), ("another start", [1500], .start), ("a longer wait than for the next try", [nil, 1700], .start),
        ]
        for (name, asked, next) in cases {
            let (openings, times) = (Recorder(), OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]()))
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { attempt in
                    let wallet = openings.opening(attempt)
                    openings.record(wallet)
                    let tries = times.withLock {
                        $0.append(.now)
                        return $0.count
                    }
                    guard tries > asked.count else {
                        guard let asked = asked[tries - 1] else { throw PubkyError.Transport(reason: "offline") }
                        throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: asked))
                    }
                    return wallet
                },
                close: { _ in },
                feed: { _, _ in },
                removeStore: {}
            ))
            await lifecycle.start()
            switch next {
            case .tap:
                await lifecycle.startOnTap()
            case .start:
                let answer = await lifecycle.start()
                XCTAssertNotNil(answer, "\(name): whoever starts it learns at once that the wallet stays closed")
            }
            for _ in 0 ..< 500 {
                guard await lifecycle.wallet == nil else { break }
                try await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertEqual(openings.events, (1 ... asked.count + 1).map { "wallet\($0)" }, name)
            let gaps = times.withLock { times in zip(times, times.dropFirst()).map { $0.duration(to: $1) } }
            for (gap, asked) in zip(gaps, asked) {
                XCTAssertGreaterThanOrEqual(gap, .milliseconds(Int64(asked ?? 0)), name)
            }
            await lifecycle.shutdown()
        }
    }

    func testTheWaitAServerAsksForIsKeptForTheIdentityItAsked() async throws {
        let (recorder, tapped, unreached) = (Recorder(), Recorder(), Recorder())
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in
                let identity = recorder.identity
                recorder.record(identity)
                guard identity != "a" else {
                    throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 60000))
                }
                return identity
            },
            close: { _ in },
            identity: { recorder.identity },
            feed: { _, _ in },
            removeStore: {},
            unreached: { unreached.record("\($0)") }
        ))
        await lifecycle.start()
        Task {
            await lifecycle.startOnTap()
            tapped.record("over")
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(tapped.events, [])

        await lifecycle.shutdown(identityLeaves: true)
        await waitUntil { tapped.events == ["over"] }
        XCTAssertEqual(tapped.events, ["over"], "A tap doesn't wait past the sign-out")
        let answer = await lifecycle.start()
        XCTAssertNotNil(answer)
        XCTAssertEqual(recorder.events, ["a"], "Signed in again")
        XCTAssertEqual(unreached.events, ["true", "false", "true"], "The screens are told again")

        await lifecycle.shutdown(identityLeaves: true)
        recorder.identity = "b"
        await lifecycle.start()
        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "b", "The next one waits for nothing")
        await lifecycle.shutdown()
    }

    func testAServersWaitForAnIdentityIsKeptWhileAnotherOneHasItsOwn() async {
        let recorder = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in
                recorder.record(recorder.identity)
                throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 60000))
            },
            close: { _ in },
            identity: { recorder.identity },
            feed: { _, _ in },
            removeStore: {}
        ))
        for identity in ["a", "b", "a", "b"] {
            recorder.identity = identity
            await lifecycle.start()
            await lifecycle.shutdown(identityLeaves: true)
        }
        XCTAssertEqual(recorder.events, ["a", "b"])
    }

    func testNoWaitAServerAskedForIsKeptAfterAWipe() async throws {
        for isRefusedDuringTheWipe in [false, true] {
            let openings = Recorder()
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { attempt in
                    let wallet = openings.opening(attempt)
                    openings.record(wallet)
                    guard wallet == "wallet1" else { return wallet }
                    while isRefusedDuringTheWipe, attempt.isCurrent {
                        try? await Task.sleep(for: .milliseconds(1))
                    }
                    throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 60000))
                },
                close: { _ in },
                identity: { "a" },
                feed: { _, _ in },
                removeStore: {}
            ))
            let refused = Task { await lifecycle.start() }
            await waitUntil { openings.events == ["wallet1"] }
            if !isRefusedDuringTheWipe {
                _ = await refused.value
            }

            try await lifecycle.wipe()

            _ = await refused.value
            await lifecycle.start()
            let wallet = await lifecycle.wallet
            XCTAssertEqual(wallet, "wallet2", "The same identity restored: \(isRefusedDuringTheWipe)")
            await lifecycle.shutdown()
        }
    }

    func testTheWaitAServerAsksForIsKeptWhenTheAppLeftTheScreenMeanwhile() async {
        let (openings, unreached) = (Recorder(), Recorder())
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { attempt in
                let wallet = openings.opening(attempt)
                openings.record(wallet)
                guard wallet == "wallet1" else { return wallet }
                while attempt.isCurrent {
                    try? await Task.sleep(for: .milliseconds(1))
                }
                throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 60000))
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {},
            unreached: { unreached.record("\($0)") }
        ))
        let start = Task { await lifecycle.start() }
        await waitUntil { openings.events == ["wallet1"] }

        await lifecycle.pause()
        await lifecycle.resume()

        let answer = await start.value
        XCTAssertNotNil(answer)
        XCTAssertEqual(openings.events, ["wallet1"])
        XCTAssertEqual(unreached.events, ["true"], "The screens are told")
        await lifecycle.shutdown()
    }

    func testATapStopsWaitingForAServerWhenTheAppLeavesTheScreen() async {
        let (openings, waits, unreached) = (Recorder(), Recorder(), Recorder())
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { attempt in
                openings.record(openings.opening(attempt))
                throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 60000))
            },
            close: { _ in },
            identity: {
                waits.record("asked")
                return "a"
            },
            feed: { _, _ in },
            removeStore: {},
            unreached: { unreached.record("\($0)") }
        ))
        await lifecycle.start()
        // Ends its own tries, so only the tap looks for the wait of the identity.
        await lifecycle.pause()
        await lifecycle.resume()
        let before = waits.events.count
        Task {
            await lifecycle.startOnTap()
            waits.record("over")
        }
        await waitUntil { waits.events.count > before }
        XCTAssertFalse(waits.events.contains("over"))

        await lifecycle.pause()
        await waitUntil { waits.events.contains("over") }
        XCTAssertTrue(waits.events.contains("over"), "The button is free again")

        await lifecycle.resume()
        await lifecycle.start()
        XCTAssertEqual(openings.events, ["wallet1"], "The server still has it wait")
        XCTAssertEqual(unreached.events, ["true"])
        await lifecycle.shutdown()
    }

    func testAStartThatIsRefusedForGoodIsNotMadeAgainByItself() async throws {
        let starts = await startsThatFail([
            WalletError.UpdateRequired,
            WalletError.NotSigner,
            WalletError.Recovery(failure: PaykitFakeFailure(code: "certificate_refused")),
            WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")),
            PaykitRequestsError.walletPaused,
            WalletError.Storage(failure: .Corrupt),
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "invalid_response")),
        ])
        try await Task.sleep(for: .milliseconds(1500))

        for (failure, openings, lifecycle) in starts {
            XCTAssertEqual(openings.events, ["wallet1"], "\(failure)")
            await lifecycle.start()
            let wallet = await lifecycle.wallet
            XCTAssertEqual(wallet, "wallet2", "The next start still opens it")
            await lifecycle.shutdown()
        }
    }

    /// As when Paykit was turned off meanwhile.
    func testAFailedStartIsNotMadeAgainByItselfOnceALaterStartFoundNothingToOpen() async throws {
        let openings = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { attempt in
                let name = openings.opening(attempt)
                openings.record(name)
                guard name != "wallet1" else { throw PubkyError.Transport(reason: "offline") }
                return name == "wallet2" ? nil : name
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {}
        ))
        await lifecycle.start()
        await lifecycle.start()
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(openings.events, ["wallet1", "wallet2"])

        await lifecycle.start()
        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet3", "The next start still opens it")
        await lifecycle.shutdown()
    }

    func testAFailedStartIsNotMadeAgainByItselfOnceALaterStartIsRefusedForGood() async throws {
        let openings = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { attempt in
                let name = openings.opening(attempt)
                openings.record(name)
                switch name {
                case "wallet1": throw PubkyError.Transport(reason: "offline")
                case "wallet2": throw WalletError.UpdateRequired
                default: return name
                }
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {}
        ))
        await lifecycle.start()
        await lifecycle.start()
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(openings.events, ["wallet1", "wallet2"])

        await lifecycle.start()
        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet3", "The next start still opens it")
        await lifecycle.shutdown()
    }

    func testAFailedStartIsNotMadeAgainByItselfOffScreenOrAfterASignOut() async throws {
        let offline = PubkyError.Transport(reason: "offline")
        let starts = await startsThatFail([offline, offline])
        await starts[0].lifecycle.pause()
        await starts[1].lifecycle.shutdown(identityLeaves: true)
        try await Task.sleep(for: .milliseconds(1500))

        XCTAssertEqual(starts.map(\.openings.events), [["wallet1"], ["wallet1"]])
    }

    func testTheScreensAreToldThatTheWalletCouldntOpenUntilItIsOpenOrWontOpenByItself() async {
        let offline = PubkyError.Transport(reason: "offline")
        enum Next { case opens, isRefused, hasNothingToOpen, signsOut }
        let cases: [(name: String, failure: Error, next: Next, isAsked: Bool, told: [String])] = [
            ("opens by itself", offline, .opens, false, ["unreached true", "opened", "unreached false"]),
            ("opens on a tap", offline, .opens, true, ["unreached true", "opened", "unreached false"]),
            ("refused by itself", offline, .isRefused, false, ["unreached true", "unreached false"]),
            ("refused on a tap", offline, .isRefused, true, ["unreached true", "unreached false"]),
            ("nothing to open", offline, .hasNothingToOpen, true, ["unreached true", "unreached false"]),
            ("signed out", offline, .signsOut, false, ["unreached true", "unreached false"]),
            ("refused at once", WalletError.UpdateRequired, .opens, true, ["opened"]),
            ("in use", WalletError.Storage(failure: .InUse), .opens, false, ["opened"]),
        ]
        for (name, failure, next, isAsked, told) in cases {
            let (recorder, openings) = (Recorder(), Recorder())
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { attempt in
                    let wallet = openings.opening(attempt)
                    openings.record(wallet)
                    guard wallet != "wallet1" else { throw failure }
                    switch next {
                    case .opens: return wallet
                    case .isRefused: throw WalletError.UpdateRequired
                    case .hasNothingToOpen, .signsOut: return nil
                    }
                },
                close: { _ in },
                feed: { _, _ in },
                removeStore: {},
                opened: { recorder.record("opened") },
                unreached: { recorder.record("unreached \($0)") }
            ))
            let answer = await lifecycle.start()
            XCTAssertNotNil(answer, name)
            XCTAssertEqual(recorder.events, told.filter { $0 == "unreached true" }, "\(name): known as soon as the start is over")

            if next == .signsOut {
                await lifecycle.shutdown(identityLeaves: true)
            } else if isAsked {
                await lifecycle.start()
            }
            await waitUntil { recorder.events.count == told.count }
            await lifecycle.shutdown()
            XCTAssertEqual(recorder.events, told, name)
        }
    }

    // MARK: In the background

    private func makePausable(
        _ recorder: Recorder, open: @escaping @Sendable (PaykitOpenAttempt) async throws -> String? = { _ in "wallet" }
    ) -> PaykitWalletLifecycle<String> {
        PaykitWalletLifecycle(operations: .init(
            open: open,
            close: { recorder.record("close \($0)") },
            identityLeaves: { recorder.record("identity leaves \($0)") },
            feed: { _, _ in },
            removeStore: { recorder.record("remove store") },
            opened: { recorder.record("opened") },
            nothingToOpen: { recorder.record("nothing to open") },
            feedEnded: { recorder.record("forgotten") },
            away: { recorder.record("away") }
        ))
    }

    func testAWalletClosesForTheBackgroundAndOpensAgainOnReturn() async {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder)
        await lifecycle.start()
        XCTAssertFalse(lifecycle.isAway)

        await lifecycle.pause()

        let closed = await lifecycle.wallet
        XCTAssertNil(closed)
        XCTAssertTrue(lifecycle.isAway, "It isn't gone, so the screens keep what they show")
        XCTAssertEqual(recorder.events, ["opened", "close wallet", "away"], "Neither its identity nor what was read is forgotten")

        await lifecycle.resume()
        await waitUntil { await lifecycle.wallet != nil }

        XCTAssertFalse(lifecycle.isAway)
        XCTAssertEqual(recorder.events, ["opened", "close wallet", "away", "opened"])
    }

    func testAReturnOpensNoWalletThatWasClosedBefore() async {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder)
        await lifecycle.start()
        await lifecycle.shutdown()

        await lifecycle.pause()
        XCTAssertFalse(lifecycle.isAway)
        await lifecycle.resume()
        await lifecycle.stepsEnded()

        let wallet = await lifecycle.wallet
        XCTAssertNil(wallet)
        XCTAssertEqual(recorder.events.filter { $0 == "opened" }.count, 1)
    }

    func testASignOutInTheBackgroundOpensNothingOnReturn() async {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder)
        await lifecycle.start()
        await lifecycle.pause()

        await lifecycle.shutdown(identityLeaves: true)
        XCTAssertFalse(lifecycle.isAway)
        await lifecycle.resume()
        await lifecycle.stepsEnded()

        let wallet = await lifecycle.wallet
        XCTAssertNil(wallet)
        XCTAssertEqual(recorder.events, ["opened", "close wallet", "away", "forgotten"])
    }

    func testAStartInTheBackgroundOpensOnReturn() async {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder)
        await lifecycle.pause()

        let start = await lifecycle.queueStart()
        try? await Task.sleep(for: .milliseconds(30))
        let closed = await lifecycle.wallet
        XCTAssertNil(closed, "iOS could suspend the app with the store open")

        await lifecycle.resume()
        await start.value
        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet")
    }

    func testAStartTheBackgroundInterruptsGoesOnOnReturn() async {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder, open: { attempt in
            let name = recorder.opening(attempt)
            while !recorder.released {
                try await Task.sleep(for: .milliseconds(1))
            }
            return name
        })
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }
        let interrupted = recorder.attempt

        let pause = Task { await lifecycle.pause() }
        await waitUntil { interrupted?.isCurrent == false }
        recorder.release()
        await pause.value
        let closed = await lifecycle.wallet
        XCTAssertNil(closed)
        await lifecycle.resume()
        let failure = await start.value

        XCTAssertNil(failure)
        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet2", "Whoever asked for the wallet has it once the start answers")
    }

    func testTheBackgroundAllowsNoOtherSignerRestore() async {
        let restores = Recorder()
        let lifecycle = makePausable(Recorder(), open: { attempt in
            _ = try? await attempt.restoringSigner {
                restores.record("restore")
                return Data()
            }
            return "wallet"
        })
        await lifecycle.start()

        await lifecycle.pause()
        await lifecycle.resume()
        await waitUntil { await lifecycle.wallet != nil }

        XCTAssertEqual(restores.events.count, 1, "The device that signs by now keeps it")
        let wallet = await lifecycle.wallet
        XCTAssertNotNil(wallet)
    }

    func testAReturnThatCantOpenTheWalletTriesAgain() async {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder, open: { attempt in
            let name = recorder.opening(attempt)
            if name == "wallet2" {
                throw WalletError.Storage(failure: .InUse)
            }
            return name
        })
        await lifecycle.start()
        await lifecycle.pause()

        await lifecycle.resume()
        await waitUntil { await lifecycle.wallet != nil }

        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet3")
        XCTAssertFalse(recorder.events.contains("forgotten"))
    }

    func testAReturnIsNotTriedAgainWhereOnlyANewerBitkitOrTheUserOpensTheWallet() async throws {
        for failure in [WalletError.UpdateRequired, PaykitRequestsError.walletPaused] as [Error] {
            let recorder = Recorder()
            let lifecycle = makePausable(recorder, open: { attempt in
                let name = recorder.opening(attempt)
                recorder.record(name)
                if name == "wallet2" {
                    throw failure
                }
                return name
            })
            await lifecycle.start()
            await lifecycle.pause()

            await lifecycle.resume()
            await waitUntil { recorder.events.contains("wallet2") }
            try await Task.sleep(for: .milliseconds(1500))

            XCTAssertFalse(recorder.events.contains("wallet3"), "\(failure)")
            XCTAssertFalse(lifecycle.isAway, "The wallet counts as any other closed one")
        }
    }

    func testAWalletAStartIsRefusedForGoodAfterAReturnIsGoneAtOnce() async throws {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder, open: { attempt in
            let name = recorder.opening(attempt)
            recorder.record(name)
            switch name {
            case "wallet2": throw PubkyError.Transport(reason: "offline")
            case "wallet3": throw WalletError.UpdateRequired
            default: return name
            }
        })
        await lifecycle.start()
        await lifecycle.pause()
        await lifecycle.resume()
        await waitUntil { recorder.events.contains("wallet2") }
        await lifecycle.stepsEnded()

        await lifecycle.start()

        XCTAssertFalse(lifecycle.isAway, "The wallet counts as any other closed one")
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertFalse(recorder.events.contains("wallet4"))
        XCTAssertEqual(recorder.events.filter { $0 == "forgotten" }.count, 1)
    }

    func testASignOutAfterAReturnThatFailedToReopenTakesListsAndEndpointsBackThroughTheInstalledWallet() async {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder, open: { attempt in
            let name = recorder.opening(attempt)
            guard name == "wallet1" else { throw WalletError.Storage(failure: .InUse) }
            return name
        })
        await lifecycle.start()
        await lifecycle.pause()
        let first = recorder.attempt
        await lifecycle.resume()
        await waitUntil { recorder.attempt !== first }
        await lifecycle.stepsEnded()
        let wallet = await lifecycle.wallet
        XCTAssertNil(wallet)

        await lifecycle.shutdown(
            identityLeaves: true, teardown: { recorder.record("teardown \($0)") }, installed: { "installed" }
        )

        XCTAssertFalse(lifecycle.isAway, "Nothing tries to open it again")
        let events = recorder.events.filter { !$0.hasPrefix("marker") }
        XCTAssertEqual(events.first, "opened")
        XCTAssertEqual(Array(events.dropFirst().prefix(2)), ["close wallet1", "away"])
        XCTAssertEqual(Set(events.dropFirst(3).prefix(2)), ["identity leaves installed", "teardown installed"])
        XCTAssertEqual(Array(events.dropFirst(5)), ["close installed", "forgotten"])
    }

    func testAWalletThatDoesntComeBackIsGone() async {
        for failure in [WalletError.NotSigner, nil] {
            let recorder = Recorder()
            let lifecycle = makePausable(recorder, open: { attempt in
                guard recorder.opening(attempt) != "wallet1" else { return "wallet1" }
                if let failure {
                    throw failure
                }
                return nil
            })
            await lifecycle.start()
            await lifecycle.pause()

            await lifecycle.resume()
            await waitUntil { recorder.events.contains("forgotten") && recorder.events.contains("nothing to open") }

            XCTAssertFalse(lifecycle.isAway)
            XCTAssertTrue(recorder.events.contains("nothing to open"), "No reminder is left whose tap opens nothing")
            XCTAssertEqual(recorder.events.filter { $0 == "forgotten" }.count, 1, "The screens empty as for any closed wallet")
        }
    }

    func testWhoeverAsksForAWalletThatOpensAgainWaitsForIt() async {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder, open: { attempt in
            let name = recorder.opening(attempt)
            while name == "wallet2", !recorder.released {
                try await Task.sleep(for: .milliseconds(1))
            }
            return name
        })
        await lifecycle.start()
        await lifecycle.pause()
        let whileAway = await lifecycle.openedWallet()
        XCTAssertNil(whileAway, "Nothing opens it in the background")
        let first = recorder.attempt
        await lifecycle.resume()
        await waitUntil { recorder.attempt !== first }

        let asked = Task { await lifecycle.openedWallet() }
        try? await Task.sleep(for: .milliseconds(30))
        recorder.release()

        let wallet = await asked.value
        XCTAssertEqual(wallet, "wallet2", "A tap right after the return works")
    }

    func testTheBackgroundWaitsForAnOpeningUnderWay() async {
        let recorder = Recorder()
        let lifecycle = makePausable(recorder, open: { attempt in
            let name = recorder.opening(attempt)
            while !recorder.released {
                try await Task.sleep(for: .milliseconds(1))
            }
            recorder.record("open ended")
            return name
        })
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }

        let ended = Task {
            await lifecycle.stepsEnded()
            recorder.record("steps ended")
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(recorder.events.contains("steps ended"))
        recorder.release()
        await ended.value
        _ = await start.value

        XCTAssertEqual(recorder.events.filter { $0.hasSuffix("ended") }, ["open ended", "steps ended"])
    }

    func testOnlyASignOutOrAWipeTellsThatTheIdentityLeaves() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        func closing(_ close: () async throws -> Void) async throws -> [String] {
            await lifecycle.start()
            let opened = recorder.events.count
            try await close()
            return recorder.events.dropFirst(opened).filter { $0.contains("leaves") || $0.hasPrefix("close") }
        }

        let paused = try await closing { await lifecycle.shutdown() }
        let signedOut = try await closing { await lifecycle.shutdown(identityLeaves: true) }
        let wiped = try await closing { try await lifecycle.wipe() }

        XCTAssertEqual(paused, ["close wallet1"], "The contacts keep their payment lists")
        XCTAssertEqual(signedOut, ["identity leaves wallet2", "close wallet2"])
        XCTAssertEqual(wiped, ["identity leaves wallet3", "close wallet3"])
    }

    func testOnlyAProfileDeletionLeavesTheIdentityAsOne() async throws {
        let recorder = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in "wallet" },
            close: { _ in },
            identityLeaves: { _ in recorder.record("sign-out") },
            deletedProfileLeaves: { _ in recorder.record("deletion") },
            feed: { _, _ in },
            removeStore: {}
        ))

        await lifecycle.start()
        await lifecycle.shutdown(identityLeaves: true)
        await lifecycle.start()
        try await lifecycle.shutdown(identityLeaves: true, appLeaves: true) {}

        XCTAssertEqual(recorder.events, ["sign-out", "deletion"])
    }

    func testAnAppThatLeavesItsIdentityForGoodIsNotClosedAsWell() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        try await lifecycle.shutdown(identityLeaves: true, appLeaves: true) { recorder.record("teardown \($0)") } then: {
            recorder.record("store and marker go")
        }

        let events = recorder.events
        XCTAssertFalse(events.contains("close wallet1"))
        XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "teardown wallet1")), try XCTUnwrap(events.firstIndex(of: "leave wallet1")))
        XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "identity leaves wallet1")), try XCTUnwrap(events.firstIndex(of: "leave wallet1")))
        XCTAssertEqual(events.last, "store and marker go")
    }

    func testAnAppWhoseWalletWasStillOpeningLeavesTheIdentityToo() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, holdOpen: true)
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }

        let deletion = Task { try await lifecycle.shutdown(identityLeaves: true, appLeaves: true) { recorder.record("store and marker go") } }
        await waitUntil { recorder.attempt?.isCurrent == false }
        recorder.release()
        _ = await start.value
        try await deletion.value

        XCTAssertEqual(recorder.events, ["marker refused", "identity leaves wallet1", "leave wallet1", "store and marker go"])
    }

    func testAnIdentityThatLeavesWithNoWalletOpenTakesItsListsAndEndpointsBackThroughTheInstalledOneAtOnce() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, holdLeaving: true)

        let shutdown = Task {
            await lifecycle.shutdown(
                identityLeaves: true, teardown: { recorder.record("teardown \($0)") }, installed: { "installed" }
            )
        }
        await waitUntil { recorder.events.count == 2 }
        XCTAssertEqual(Set(recorder.events), ["identity leaves installed", "teardown installed"])
        recorder.release()
        await shutdown.value

        XCTAssertEqual(Array(recorder.events.dropFirst(2)), ["close installed"])
    }

    func testAShutdownKeepsTheStoreAndOnlyAWipeRemovesIt() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()

        await lifecycle.shutdown()
        XCTAssertFalse(recorder.events.contains("remove store"), "The same identity opens its wallet again after a sign-out")

        try await lifecycle.wipe()
        XCTAssertEqual(recorder.events.last, "remove store")
    }
}

final class PaykitWalletServiceTests: XCTestCase {
    /// The feed brings back what the wallet backup has for the identity enrolled here, and notes in its enrollment that it was read.
    override func setUpWithError() throws {
        try super.setUpWithError()
        try isolateKeychain(.paykitEnrollment, .paykitWalletBackup)
        forgetWaits()
        // Else the app's own wallet would open beside a test's, and a test's feed would publish the app's own invoice and address.
        snapshotAppDefaults(PaykitUISwitch.key)
        PaykitFeatureFlags.uiSwitch.isOn = false
    }

    /// The server of an earlier test, or of an earlier case, can have asked for a wait.
    private func forgetWaits() {
        PaykitWalletService.feedReads.opened(identity: "identity")
        PaykitWalletService.feedReads.closed()
    }

    /// A start is busy: the scene redraws many times between the wallet's news and the main thread's next turn.
    @MainActor
    func testAViewThatRedrawsMeanwhileStillLearnsWhatTheWalletTells() async {
        final class Model: ObservableObject {
            @Published var redraws = 0
            var received: [String] = []
        }
        struct Probe: View {
            @ObservedObject var model: Model

            var body: some View {
                Text("\(model.redraws)")
                    .onReceive(PaykitWalletService.walletOpenedPublisher) { model.received.append("opened") }
                    .onReceive(PaykitWalletService.feedReadPublisher) { model.received.append("read") }
                    .onReceive(PaykitLocksReaders.savedPublisher) { model.received.append("saved") }
                    .onReceive(PaykitRingRemoval.removedPublisher) { model.received.append("removed") }
            }
        }
        let model = Model()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.rootViewController = UIHostingController(rootView: Probe(model: model))
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        let names = [
            PaykitWalletService.walletOpenedNotification, PaykitWalletService.feedReadNotification, PaykitLocksReaders.savedNotification,
            PaykitRingRemoval.removedNotification,
        ]
        for name in names {
            NotificationCenter.default.post(name: name, object: nil)
        }
        model.redraws += 1
        window.rootViewController?.view.setNeedsLayout()
        window.layoutIfNeeded()
        CATransaction.flush()
        for _ in 0 ..< 100 where model.received.count < names.count {
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(model.received.sorted(), ["opened", "read", "removed", "saved"])
    }

    func testAFeedReadShowsItsRequestsWhileThePublicEndpointsStillWaitForTheHomeserver() async {
        let wallet = FeedWallet()
        let attempt = PaykitOpenAttempt()
        let read = expectation(forNotification: PaykitWalletService.feedReadNotification, object: nil)

        let feed = Task { await PaykitWalletService.runFeed(wallet, attempt: attempt) }
        await fulfillment(of: [read, wallet.noticesRead], timeout: 5)

        attempt.end()
        feed.cancel()
        wallet.release()
        await feed.value
    }

    func testAReadThatTellsOfTheEndOfThePushRegistrationHasThePhoneRegisterAgain() async throws {
        let removed = WalletEvent(id: nil, owners: [], data: .delivery(event: .pushRemoved))
        let registered = WalletEvent(id: nil, owners: [], data: .delivery(event: .pushRegistered(handles: 1)))
        let other = WalletEvent(id: nil, owners: [], data: .delivery(event: .keptBatchesWaiting(kept: 1, code: nil)))
        let cases = [([], 0), ([registered], 0), ([removed, other], 1), ([registered, removed], 1), ([removed, registered], 0)]
        for (events, expected) in cases {
            let wallet = FeedWallet()
            wallet.feed = events
            let ends = OSAllocatedUnfairLock(initialState: 0)
            _ = try await wallet.readFeed(pushEnded: { ends.withLock { $0 += 1 } })
            XCTAssertEqual(ends.withLock { $0 }, expected, "\(events)")
            wallet.release()
        }
    }

    func testAPauseFoundLateCountsOnlyWhileNoOtherWalletOpened() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        for (isTakenBack, stands) in [(false, true), (true, false)] {
            PaykitWalletPause.shared.set(false)
            let wallet = FeedWallet()
            wallet.pause = WalletPause(n: 2, seenAtMs: 1)
            wallet.holdsPause = true

            // Before a payment, which doesn't wait for the pause.
            _ = try await wallet.catchUp()
            if isTakenBack {
                PaykitWalletPause.shared.set(false)
            }
            wallet.release()
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertEqual(PaykitWalletPause.shared.stands, stands)
        }
    }

    /// The feed is all that pays, sends, publishes and backs up by itself.
    func testAWalletThatStandsStillPaysSendsAndBacksUpNothing() async {
        defer { PaykitWalletPause.shared.set(false) }
        let refused = WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
        // It opens paused, a read that still answers finds it out, or Paykit refuses the read.
        let cases: [(name: String, opensPaused: Bool, pause: WalletPause?, error: Error?, receives: Int)] = [
            ("opens paused", true, WalletPause(n: 2, seenAtMs: 1), refused, 0),
            ("found by a read", false, WalletPause(n: 2, seenAtMs: 1), nil, 1),
            ("refused", false, nil, refused, 1),
        ]
        for paused in cases {
            PaykitWalletPause.shared.set(paused.opensPaused)
            let wallet = FeedWallet()
            wallet.pause = paused.pause
            wallet.receiveError = paused.error
            wallet.events = [WalletEvent(id: Data([1]), owners: [], data: .account(event: .registeredElsewhere(n: 2, atMs: 1)))]
            let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)

            // Ends by itself, so nothing asks Paykit again and again either.
            let ended: Bool? = await withDeadline(.seconds(5)) {
                await PaykitWalletService.runFeed(wallet, attempt: PaykitOpenAttempt())
                return true
            }
            await fulfillment(of: [told], timeout: 5)

            XCTAssertEqual(ended, true, paused.name)
            XCTAssertTrue(PaykitWalletPause.shared.stands, paused.name)
            XCTAssertEqual(wallet.receives, paused.receives, paused.name)
            XCTAssertEqual(wallet.paymentResumes, 0, paused.name)
            XCTAssertEqual(wallet.allowanceReads, paused.receives, "Before the read, but no automatic payment is looked for: \(paused.name)")
            XCTAssertEqual(wallet.flushCount, 0, paused.name)
            XCTAssertFalse(PaykitStoreBackups.shared.isReady, paused.name)
            XCTAssertNil(PaykitWalletService.lastFeedReadIdentity, paused.name)
            XCTAssertEqual(wallet.acknowledged, [Data([1])], paused.name)
            wallet.release()
        }
    }

    /// A Paykit call goes on when its task is cancelled, and what comes after it would remind and pay again.
    func testAWalletStandsStillOnlyOnceWhatFollowsItsLastReadHasEnded() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let wallet = FeedWallet(allowance: AllowanceView(
            record: Data([1]), counterparty: Data(repeating: 1, count: 32), role: .allower,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: .accepted, consented: false
        ))
        wallet.events = [WalletEvent(id: Data([1]), owners: [], data: .account(event: .renewalSeen))]
        let passes = PaykitSendPasses(screenReads: PaykitScreenReads())
        let feed = Task { await PaykitWalletService.runFeed(wallet, attempt: PaykitOpenAttempt(), passes: passes) }
        await fulfillment(of: [wallet.allowanceResumes, wallet.noticesRead], timeout: 5)
        let (acknowledged, allowanceReads) = (wallet.acknowledged.count, wallet.allowanceReads)

        wallet.receiveError = WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
        wallet.endWait()
        try await waitUntil { PaykitWalletPause.shared.stands }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(wallet.acknowledged.count, acknowledged, "The Allowance still resumes")

        wallet.release()
        await feed.value
        XCTAssertEqual(wallet.acknowledged.count, acknowledged + 1)
        XCTAssertEqual(wallet.allowanceReads, allowanceReads + 1, "Before the read, but no automatic payment is looked for")
    }

    /// Paykit holds the wallet for seconds while it resumes.
    func testAnOpenedWalletResumesItsPaymentsOnceAndNotAtEachRead() async throws {
        for entries in [[], [payment(.paying)]] {
            let wallet = FeedWallet()
            wallet.paymentEntries = entries
            let resumes = PaykitPaymentResumes()
            try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { true }) {
                for read in 1 ... 10 {
                    try await waitUntil { wallet.receives == read && wallet.paymentResumes == 1 }
                    wallet.endWait()
                }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(wallet.paymentResumes, 1, "\(entries.count) open")

                resumes.returned()
                try await waitUntil { wallet.paymentResumes == 1 + entries.count }
            }
        }
    }

    /// The lists wait for the payment, which counts what the earlier ones took from its Allowance.
    func testEarlierPaymentsResumeBeforeTheListsReadWhileAPaymentUnderAnAllowanceIsAwaited() async throws {
        for isAwaited in [false, true] {
            let wallet = FeedWallet()
            let screenReads = PaykitScreenReads(limit: .seconds(30))
            screenReads.start()
            screenReads.readEnded(screenReads.change)
            let (news, newsEnds) = AsyncStream<Void>.makeStream()
            wallet.receiveEnds = news
            try await whileTheFeedRuns(
                wallet, passes: PaykitSendPasses(screenReads: screenReads), isNodeRunning: { true }, isPaymentAwaited: { isAwaited }
            ) {
                try await waitUntil { wallet.receives == 1 }
                NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
                newsEnds.finish()

                if isAwaited {
                    try await waitUntil { wallet.paymentResumes == 1 }
                } else {
                    try await Task.sleep(for: .milliseconds(200))
                    XCTAssertEqual(wallet.paymentResumes, 0, "The lists show first")
                }
                screenReads.stop()
                try await waitUntil { wallet.paymentResumes == 1 }
            }
        }
    }

    /// What waits behind the event the feed stopped at could cancel its request.
    func testAPaymentUnderWayBeforeARestartIsSettledOnceAReadGetsToTheEndOfTheFeed() async throws {
        try isolateLoss()
        let wallet = FeedWallet(isStopped: true)
        // So that a return to the app has the feed read again.
        wallet.loss = Self.loss
        wallet.paymentEntries = [payment(.paying)]
        wallet.afterResume = ([payment(.finished)], [])
        let resumes = PaykitPaymentResumes()
        func comeBack() {
            resumes.returned()
            PaykitWalletService.returned()
        }
        try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { true }) {
            try await waitUntil { PaykitAccountLoss.shared.state == .lost(Self.loss) }
            comeBack()
            try await waitUntil { wallet.receives == 2 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(wallet.paymentResumes, 0, "Both reads stopped")

            wallet.isStopped = false
            wallet.loss = nil
            comeBack()
            try await waitUntil { wallet.paymentResumes == 1 }
            XCTAssertEqual(wallet.receives, 3)

            // A return begins nothing anew: the wallet read its feed since it opened, and nothing is open any more.
            comeBack()
            wallet.endWait()
            try await waitUntil { wallet.receives == 4 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(wallet.paymentResumes, 1, "It is settled")
        }
    }

    /// The connection drops in the middle of the first read, the app closes its wallet in the background and opens it anew. An
    /// automatic payment waits for the read of the wallet that makes it, as the rest of the feed can cancel its request.
    func testAStartWhoseReadIsCutOffSettlesAndPaysOnlyOnceTheOpenWalletReadItsFeedToTheEnd() async throws {
        try isolateLoss()
        let (automaticPayments, requests) = (PaykitAutomaticPayments.shared, PaykitWalletRequests.shared)
        for wasReadBefore in [false, true] {
            PaykitAccountLoss.shared.reset()
            let resumes = PaykitPaymentResumes()
            func open(hasMore: Bool, _ check: (FeedWallet) async throws -> Void) async throws {
                let wallet = FeedWallet(hasMore: hasMore)
                wallet.readsUntilCutOff = 1
                // So that a return to the app has the feed read again.
                wallet.loss = Self.loss
                wallet.paymentEntries = [payment(.paying)]
                try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { true }) { try await check(wallet) }
            }
            func comeInFront(_ wallet: FeedWallet) async throws {
                try await waitUntil { PaykitAccountLoss.shared.state == .lost(Self.loss) }
                let reads = wallet.receives
                resumes.returned()
                PaykitWalletService.returned()
                try await waitUntil { wallet.receives == reads + 1 }
            }
            func assertWaits(_ wallet: FeedWallet) async throws {
                try await waitUntil { wallet.receives >= 2 }
                try await comeInFront(wallet)
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(wallet.paymentResumes, 0)
                XCTAssertFalse(automaticPayments.isReconciled(wallet), "Nothing is paid automatically")
                XCTAssertFalse(requests.wasReadWhole(wallet))
            }

            try await open(hasMore: !wasReadBefore) { first in
                if wasReadBefore {
                    try await waitUntil { first.paymentResumes == 1 && automaticPayments.isReconciled(first) }
                    XCTAssertTrue(requests.wasReadWhole(first))
                } else {
                    try await assertWaits(first)
                }
            }
            try await open(hasMore: true) { second in
                try await assertWaits(second)

                (second.readsUntilCutOff, second.hasMore) = (nil, false)
                second.afterResume = ([payment(.finished)], [])
                try await comeInFront(second)
                second.loss = nil
                try await waitUntil { second.paymentResumes == 1 && automaticPayments.isReconciled(second) }
                XCTAssertTrue(requests.wasReadWhole(second))

                resumes.returned()
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(second.paymentResumes, 1, "It is settled")
            }
        }
    }

    func testAPaymentPaykitCantTellOfIsAskedAboutAgainAfterTheNextReadToTheEndOfTheFeed() async throws {
        try isolateLoss()
        let wallet = FeedWallet()
        wallet.paymentEntries = [payment(.paying)]
        wallet.afterResume = ([payment(.paying)], [.uncertain(attemptId: "a1")])
        let (resumes, pauses) = resumesWithPauses()
        try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { true }) {
            try await waitUntil("What it learned is handled") { pauses.withLock { $0 } == 1 }
            wallet.afterResume = ([payment(.finished)], [])
            wallet.endWait()
            try await waitUntil { wallet.paymentResumes == 2 }
            XCTAssertEqual(wallet.receives, 2)
        }
    }

    func testAPaymentPaykitCantTellOfIsAskedAboutAgainAfterTheNextReadAlsoWhenThePaymentsDidNotLoad() async throws {
        try isolateLoss()
        let wallet = FeedWallet()
        wallet.paymentEntries = [payment(.paying)]
        wallet.afterResume = ([payment(.paying)], [.uncertain(attemptId: "a1")])
        wallet.paymentsErrorAfterResume = URLError(.timedOut)
        let (resumes, pauses) = resumesWithPauses()
        try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { true }) {
            try await waitUntil("What it learned is handled") { pauses.withLock { $0 } == 1 }
            wallet.paymentsErrorAfterResume = nil
            wallet.afterResume = ([payment(.finished)], [])
            wallet.endWait()
            try await waitUntil("Not only after the pause") { wallet.paymentResumes == 2 }
        }
    }

    func testAnUncertainPaymentIsStillAskedAboutAfterTheNextReadWhenEarlierAnswersCouldNotBeRead() async throws {
        try isolateLoss()
        let wallet = FeedWallet()
        wallet.paymentEntries = [payment(.paying)]
        wallet.afterResume = ([payment(.paying)], [.uncertain(attemptId: "a1")])
        let (resumes, pauses) = resumesWithPauses()
        try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { true }) {
            try await waitUntil("What it learned is handled") { pauses.withLock { $0 } == 1 }
            try Data("{".utf8).write(to: PaykitOutcomeLedgerFile.live.url)
            // Paykit names it only until that is acknowledged.
            wallet.afterResume = nil
            resumes.returned()
            try await waitUntil("It was asked on the return") { pauses.withLock { $0 } == 2 }
            wallet.endWait()
            try await waitUntil("Not only after the pause") { wallet.paymentResumes == 3 }
        }
    }

    /// The next read brings the same again, but a message can wait then, for weeks.
    func testAnUncertainPaymentIsAskedAboutAgainAlsoAfterAReadWhoseNewsCouldNotBeHandled() async throws {
        try isolateLoss()
        let wallet = FeedWallet()
        wallet.paymentEntries = [payment(.paying)]
        wallet.afterResume = ([payment(.paying)], [.uncertain(attemptId: "a1")])
        let (resumes, pauses) = resumesWithPauses()
        try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { true }) {
            try await waitUntil("What it learned is handled") { pauses.withLock { $0 } == 1 && wallet.feedWaits == 1 }
            wallet.eventsError = URLError(.notConnectedToInternet)
            wallet.afterResume = ([payment(.finished)], [])
            wallet.endWait()
            try await waitUntil("Not only after a read that is handled") { wallet.paymentResumes == 2 }
            XCTAssertEqual(wallet.receives, 2)
            try await waitUntil("No payment waits for it any more") { !resumes.isOwed }
        }
    }

    /// One without all keys is, as those can take weeks.
    func testAReadThatLeftAMessageWaitingIsNotTheOneAnUncertainPaymentWaitsFor() async throws {
        try isolateLoss()
        let wallet = FeedWallet()
        wallet.scopeKeysAwaited = true
        wallet.deferringReads = [2]
        wallet.paymentEntries = [payment(.paying)]
        wallet.afterResume = ([payment(.paying)], [.uncertain(attemptId: "a1")])
        let (resumes, pauses) = resumesWithPauses()
        try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { true }) {
            for read in 1 ... 2 {
                try await waitUntil("The first ask is over, and the read is handled") {
                    pauses.withLock { $0 } >= 1 && wallet.feedWaits == read
                }
                wallet.endWait()
            }
            try await waitUntil("Not only after the pause") { wallet.paymentResumes == 2 }
            XCTAssertEqual(wallet.readsBeforeResumes, [1, 3])
        }
    }

    func testAReadStillHandledWhenPaykitAnswersIsNotTheOneAnUncertainPaymentWaitsFor() async throws {
        try isolateLoss()
        let wallet = FeedWallet()
        wallet.paymentEntries = [payment(.paying)]
        wallet.afterResume = ([payment(.paying)], [.uncertain(attemptId: "a1")])
        wallet.holdsResumes = true
        wallet.heldRead = 2
        let (resumes, pauses) = resumesWithPauses()
        try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { true }) {
            try await waitUntil("Paykit is asked") { wallet.paymentResumes == 1 }
            wallet.endWait()
            try await waitUntil("The second read is answered") { wallet.isReadHeld }
            wallet.endResume()
            try await waitUntil("What Paykit learned is handled") { pauses.withLock { $0 } == 1 }
            wallet.holdsResumes = false
            wallet.endHeldRead()
            try await waitUntil("The second read is handled") { wallet.feedWaits == 2 }
            wallet.endWait()
            try await waitUntil("Not only after the pause") { wallet.paymentResumes == 2 }
            XCTAssertEqual(wallet.readsBeforeResumes, [1, 3])
        }
    }

    /// The pauses begun, each of which comes once what Paykit learned is handled.
    private func resumesWithPauses() -> (PaykitPaymentResumes, OSAllocatedUnfairLock<Int>) {
        let pauses = OSAllocatedUnfairLock(initialState: 0)
        let resumes = PaykitPaymentResumes { pause in
            pauses.withLock { $0 += 1 }
            try await Task.sleep(for: pause)
        }
        return (resumes, pauses)
    }

    private func payment(_ stage: PaymentStage) -> PaymentEntry {
        PaymentEntry(
            attemptId: "a1", attempt: PaykitFakeDoubtfulAttempt("a1"), obligation: Data([1]), payee: Data([2]), requestHash: nil, period: nil,
            allowance: nil, amount: PaykitBitcoin.amount(sats: 1500), endpoint: PaykitBitcoin.lightningBolt11, stage: stage,
            commitPending: false, restored: false, paidByMethod: stage == .finished, proofJson: nil, recordHeld: false, paid: nil, rate: nil,
            receipt: nil
        )
    }

    func testNoPaymentResumesBeforeTheWalletReadItsFeed() async throws {
        let wallet = FeedWallet()
        wallet.receiveError = URLError(.notConnectedToInternet)
        try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
            try await waitUntil { wallet.receives > 0 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(wallet.paymentResumes, 0)
        }
    }

    func testOnlyAWalletThatClosesForTheBackgroundKeepsWhetherAPaymentCanBeOpen() async {
        /// Whether an opening of the wallet has Paykit ask how its payments ended.
        func asks() async -> Bool {
            let asked = OSAllocatedUnfairLock(initialState: false)
            let resuming = Task {
                await PaykitPaymentResumes.shared.run(isNodeRunning: { true }, payments: { [] }, resume: {
                    asked.withLock { $0 = true }
                    return PaykitResumedPayments(entries: [], uncertain: [], wholeReads: 0)
                })
            }
            try? await Task.sleep(for: .milliseconds(200))
            resuming.cancel()
            await resuming.value
            return asked.withLock { $0 }
        }
        defer { PaykitPaymentResumes.shared.forget() }
        PaykitPaymentResumes.shared.forget()
        let first = await asks()
        PaykitWalletService.operations.away()
        let afterBackground = await asks()
        PaykitWalletService.operations.feedEnded()
        let afterAClose = await asks()
        PaykitWalletService.storeRemoved()
        let afterARemoval = await asks()

        XCTAssertEqual([first, afterBackground, afterAClose, afterARemoval], [true, false, true, true])
    }

    /// Where Pubky Ring takes back Bitkit's access, the store stays, and the identity until the close is over.
    func testAPaymentSentAgainEndsAsSoonAsItsWalletCloses() async {
        defer {
            PaykitWalletService.feedReads.closed()
            PaykitPaymentWaits.setClosing(false)
        }
        PaykitWalletService.feedReads.opened(identity: "pubkya")
        let reviewed = PaykitWalletRequests.shared.review(PaykitIncomingRequest(request(.open), payee: "pubkycontact"))
        XCTAssertNil(reviewed.refusal)

        let wallet = PaykitWalletPauseTests.LeavingWallet(pause: .success(nil))
        var refusalAtShutdown = reviewed.refusal
        wallet.onShutdown = { refusalAtShutdown = reviewed.refusal }

        await PaykitWalletService.operations.close(wallet)

        XCTAssertEqual(refusalAtShutdown, .requestClosed)
        XCTAssertEqual(PaykitWalletService.openWalletIdentity, "pubkya")
    }

    private func request(_ status: OneTimeRequestStatus) -> OneTimeRequest {
        OneTimeRequest(
            id: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: status,
            held: nil, manualOnly: true, divergent: false, receipt: nil
        )
    }

    /// Reading the feed anew at the node's start would hold the wallet right when the user can pay.
    func testTheLastReadOfAFeedIsFollowedAgain() async {
        let reads = PaykitLastReads<Int>()
        var feed = reads.start().makeAsyncIterator()

        reads.followAgain()
        reads.ended(1)
        let first = await feed.next()
        reads.followAgain()
        let again = await feed.next()
        var nextFeed = reads.start().makeAsyncIterator()
        reads.followAgain()
        reads.ended(2)
        let next = await nextFeed.next()

        XCTAssertEqual([first, again, next], [1, 1, 2])
    }

    /// A call that Paykit kept has the feed read at once, which sends it. That read can begin before the action is marked.
    @MainActor
    func testAnActionThatPaykitKeptIsOverWithTheNextReadThoughOneBeganBeforeIt() async throws {
        let (wallet, underWay, subject) = (FeedWallet(), PaykitActionsUnderWay.shared, PaykitActionsUnderWay.Subject.allowance(Data([1])))
        defer { underWay.reset() }
        let kept = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport", keptBatch: Data([1])))
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives == 1 }
            try await underWay.run(.accept, on: subject) {
                PaykitWalletService.callEnded(kept)
                try await self.waitUntil { wallet.receives == 2 }
            } isListed: { false }

            try await waitUntil { underWay.action(on: subject) == nil }
            XCTAssertEqual(wallet.receives, 3)
        }
    }

    func testAReadAskedForWhileNoFeedRanIsTheFirstOfTheNextFeed() async throws {
        PaykitWalletService.readFeedNow()
        let wallet = FeedWallet()

        try await whileTheFeedRuns(wallet) {
            try await waitUntil("The feed was read and waits for something new") { wallet.feedWaits == 1 }

            XCTAssertEqual(wallet.receives, 1)
        }
    }

    /// The keys can take days. A contact whose removal Paykit kept stayed left out until then, and no other got a new list.
    func testARemovalPaykitKeptIsSettledByAReadThatSentItWhileKeysAreAwaited() async throws {
        let lists = PaykitContactLists.shared
        let kept = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport", keptBatch: Data([1])))
        let waiting = WalletEvent(id: nil, owners: [], data: .delivery(event: .keptBatchesWaiting(kept: 1, code: nil)))
        for (events, isSettled) in [([waiting], false), ([], true)] {
            await lists.removalFailed("alice", with: kept)
            let before = await lists.contactChanges
            let wallet = FeedWallet()
            wallet.feed = events
            wallet.scopeKeysAwaited = true
            wallet.endWait()

            // What follows a read is done before the next one begins.
            try await whileTheFeedRuns(wallet) {
                try await waitUntil { wallet.receives == 2 }
            }

            let changes = await lists.contactChanges
            XCTAssertEqual(changes > before, isSettled, "settled: \(isSettled)")
            await lists.walletClosed()
        }
    }

    /// A stopped node can't say whether the public invoice was paid, so that is asked for once it runs.
    func testAStartedNodeBringsThePublicEndpointsUpToDateWithoutAReadOfTheFeed() async throws {
        let wallet = FeedWallet()
        try await whileTheFeedRuns(wallet) {
            // Each time the endpoints ask for them, and then the log.
            try await waitUntil { wallet.count(of: "notices") == 2 }

            await PaykitWalletService.shared.nodeStarted(checkSession: {})

            try await waitUntil { wallet.count(of: "notices") == 4 }
            XCTAssertEqual(wallet.receives, 1)
        }
    }

    /// The homeserver can take a while to say whether the session still holds.
    func testAStartedNodeDoesntWaitForTheSessionToFollowTheLastRead() async throws {
        let wallet = FeedWallet()
        let answers = AsyncStream<Void>.makeStream()
        var starts: Task<Void, Never>?
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.allowanceReads > 0 }
            try await Task.sleep(for: .milliseconds(200))
            let reads = wallet.allowanceReads

            starts = Task { await PaykitWalletService.shared.nodeStarted(checkSession: { for await _ in answers.stream {} }) }

            try await waitUntil { wallet.allowanceReads > reads }
            XCTAssertEqual(wallet.receives, 1)
        }
        answers.continuation.finish()
        await starts?.value
    }

    func testTheListsEmptyOnceTheIdentityLeaves() async {
        addTeardownBlock { PaykitNoticeDelivery.walletClosed() }
        PaykitWalletService.feedReads.opened(identity: "pubkya")
        let told = [PaykitWalletRequests.changedNotification, PaykitWalletAllowances.changedNotification].map {
            expectation(forNotification: $0, object: nil)
        }

        PaykitWalletService.operations.leaving()

        await fulfillment(of: told, timeout: 5)
        XCTAssertNil(PaykitWalletService.openWalletIdentity, "The contacts as last seen show for this one")
    }

    /// The rest of a sign-out can take long, and a payment under way ends only with it.
    func testTheListsEmptyAtOnceAsTheIdentityLeavesAlsoWhileTheyWaitForAPayment() async throws {
        try isolatePaykitStorage()
        let payee = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let automatic = PaykitAutomaticPayments.shared
        automatic.walletOpened()
        addTeardownBlock {
            automatic.reset()
            PaykitNoticeDelivery.walletClosed()
        }
        let wallet = FeedWallet(allowance: AllowanceView(
            record: Data([1]), counterparty: payee, role: .allower,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), acceptanceCreatedAtMs: 1, status: .accepted,
            consented: true
        ))
        wallet.release()
        wallet.arrives(coffee(from: payee))
        let isOpen = OSAllocatedUnfairLock(initialState: true)
        let model = await PaymentRequestsModel(
            host: requests(of: { isOpen.withLock { $0 } ? wallet : nil }), screenReads: PaykitScreenReads()
        )
        let following = Task { await model.follow() }
        defer { following.cancel() }
        await model.load()
        var listed = await model.incoming.count
        XCTAssertEqual(listed, 1)
        await automatic.afterReceive(wallet, isReconciled: true).value
        automatic.requestsCame(from: [payee])
        XCTAssertTrue(automatic.isAnyAwaited)

        isOpen.withLock { $0 = false }
        let start = ContinuousClock.now
        PaykitWalletService.operations.leaving()

        XCTAssertFalse(automatic.isAnyAwaited)
        automatic.requestsCame(from: [payee])
        XCTAssertFalse(automatic.isAnyAwaited, "Its feed can still tell of one")
        await eventually("the lists are empty") { await model.incoming.isEmpty }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        listed = await model.incoming.count
        XCTAssertEqual(listed, 0)

        automatic.walletOpened()
        XCTAssertFalse(automatic.isAnyAwaited)
        automatic.requestsCame(from: [payee])
        XCTAssertTrue(automatic.isAnyAwaited, "The next wallet's lists wait again")
    }

    func testNothingOfAnIdentityStaysForTheOneSignedInMeanwhile() async {
        defer { PaykitWalletPause.shared.set(false) }
        PaykitWalletPause.shared.set(true)
        await PaykitWalletService.operations.otherClosed()
        XCTAssertFalse(PaykitWalletPause.shared.stands, "It is the other identity's wallet that stood still")
    }

    func testANewAppsFirstReadOfTheFeedIsKept() async throws {
        let store = KeychainPaykitEnrollmentStateStore()
        var marker = PaykitEnrollmentState(reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]))
        marker.awaitsFirstRead = true
        try store.save(marker)
        let wallet = FeedWallet()
        let attempt = PaykitOpenAttempt()

        let feed = Task { await PaykitWalletService.runFeed(wallet, attempt: attempt) }
        await fulfillment(of: [wallet.noticesRead], timeout: 5)

        marker.awaitsFirstRead = nil
        try await waitUntil { (try? store.load()) == marker }
        attempt.end()
        feed.cancel()
        wallet.release()
        await feed.value
    }

    /// Whether everyone's old rows stay hidden, see `PaykitWalletRequests`.
    private func awaitsFirstRead() -> Bool {
        (try? KeychainPaykitEnrollmentStateStore().load())?.awaitsFirstRead == true
    }

    func testWhatWasDoneBeforeShowsInANewAppAlsoWhileKeysAreAwaited() async throws {
        try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsReconciliation())
        let contact = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "02", count: 32))
        let wallet = FeedWallet()
        // Which can take weeks.
        wallet.scopeKeysAwaited = true
        try wallet.arrives(OneTimeRequest(
            id: RequestId(payee: PaykitWalletContacts.peer(contact), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .paid,
            held: nil, manualOnly: true, divergent: false, receipt: nil
        ))
        let sent = PaykitSentRequest(
            id: UUID(), payer: contact, sats: 1000, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil, status: .requested
        )
        let backup = memoryBackup()
        let old = LegacyPaykitPayment(id: "old", contact: contact, amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)
        try backup.update { try $0.addLegacyPayments([old], of: PaykitWalletContacts.peer(identity)) }
        let requests = requests(of: wallet, orders: PaykitMemorySentRequests([sent]), walletBackup: backup, identity: identity) {
            try KeychainPaykitEnrollmentStateStore().load()?.awaitsFirstRead == true
        }
        func shown() async throws -> [Int] {
            try await [requests.incomingRequests().count, requests.sentRequests().count, requests.legacyPayments()?.count ?? 0]
        }
        var counts = try await shown()
        XCTAssertEqual(counts, [0, 0, 0])

        try await whileTheFeedRuns(wallet) {
            try await waitUntil { !awaitsFirstRead() }
        }

        counts = try await shown()
        XCTAssertEqual(counts, [1, 1, 1])
    }

    /// A read gets to its end without the list, which the wallet then has as empty.
    func testANewAppsFirstReadCountsOnlyOnceItKnowsWhomTheUserBlocked() async throws {
        try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsReconciliation())
        let wallet = FeedWallet()
        wallet.allowListError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))

        try await whileTheFeedRuns(wallet) {
            try await waitUntil("The first read asks") { wallet.count(of: "allow list") == 1 }
            // It asks beside the feed, which can take longer to handle that read. So can the lookup of the payments, for which only
            // the last of several reads counts.
            func isHandled(_ read: Int) -> Bool {
                wallet.feedWaits == read && wallet.count(of: "payment outcomes") == read
            }
            try await waitUntil("The first read is handled") { isHandled(1) }
            wallet.endWait()
            try await waitUntil("The next read tries again") { wallet.count(of: "allow list") == 2 }
            try await waitUntil("The next read is handled") { isHandled(2) }
            XCTAssertTrue(awaitsFirstRead())

            wallet.allowListError = nil
            wallet.endWait()
            try await waitUntil("The read after it is noted") { !awaitsFirstRead() }
            try await waitUntil("The noted read is handled") { isHandled(3) }
            wallet.endWait()
            try await waitUntil("What the last read brings is followed") { wallet.count(of: "payment outcomes") == 4 }
        }

        XCTAssertEqual(wallet.count(of: "allow list"), 3, "No read asks once it is noted")
    }

    @MainActor
    func testTheScreensLearnThatANewAppsFirstReadLacksAConnection() async throws {
        let starts = PaykitWalletStarts.shared
        let offline = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        for isFeedReached in [false, true] {
            try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsReconciliation())
            let wallet = FeedWallet()
            if isFeedReached {
                wallet.allowListError = offline
            } else {
                wallet.receiveError = offline
            }
            try await whileTheFeedRuns(wallet) {
                try await waitUntil("They ask for one: \(isFeedReached)") { starts.isUnreached }
                (wallet.allowListError, wallet.receiveError) = (nil, nil)
                await PaykitWalletService.readAgain()
                try await waitUntil("Try Again reads at once: \(isFeedReached)") { !awaitsFirstRead() && !starts.isUnreached }
            }
        }

        let wallet = FeedWallet()
        wallet.receiveError = offline
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives > 0 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(starts.isUnreached, "Nothing is hidden for lack of one any more")
        }

        try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsReconciliation())
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { starts.isUnreached }
        }
        try await waitUntil("What kept a closed wallet from its first read says nothing about the next one") { !starts.isUnreached }
    }

    /// The feed reads again by itself.
    @MainActor
    func testTryAgainAsksNoServerEarlierThanItAskedFor() async throws {
        let starts = PaykitWalletStarts.shared
        for isFeedReached in [false, true] {
            forgetWaits()
            try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsReconciliation())
            let wallet = FeedWallet()
            let busy = WalletError.RetryLater(failure: PaykitFakeFailure(code: "rate_limited", retryAfterMs: 600_000))
            (wallet.allowListError, wallet.receiveError) = isFeedReached ? (busy, nil) : (nil, busy)
            var (again, isOver): (Task<Void, Never>?, Bool) = (nil, false)
            try await whileTheFeedRuns(wallet) {
                try await waitUntil { starts.isUnreached }
                let receives = wallet.receives
                again = Task {
                    await PaykitWalletService.readAgain()
                    isOver = true
                }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(wallet.receives, receives, "feed reached: \(isFeedReached)")
                XCTAssertFalse(isOver, "The button is busy until the next read: \(isFeedReached)")
            }
            // The button waits for no read that never comes.
            await again?.value
        }
    }

    /// As where the app leaves the screen just after the tap.
    @MainActor
    func testTryAgainWaitsForNoReadWhereTheFeedEndedBeforeIt() async throws {
        let wallet = FeedWallet()
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives > 0 }
        }

        var isOver = false
        Task {
            await PaykitWalletService.readAgain()
            isOver = true
        }
        try await waitUntil("The button would stay busy for good") { isOver }

        wallet.receiveError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        let receives = wallet.receives
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives > receives }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(wallet.receives, receives + 1, "The tap doesn't cut the next feed's pause short")
        }
    }

    @MainActor
    func testNoReadBeginsBeforeTheTimeAServerAskedFor() async throws {
        let starts = PaykitWalletStarts.shared
        let asks: [(name: String, ask: () async -> Void)] = [
            ("Try Again", { await PaykitWalletService.readAgain() }),
            ("the end of the pause", { PaykitWalletService.readFeedNow(alsoAfterFailure: true) }),
        ]
        for (name, ask) in asks {
            forgetWaits()
            try await waitUntil { !starts.isUnreached }
            try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsFirstRead())
            let wallet = FeedWallet()
            wallet.receiveError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 1000))
            let start = ContinuousClock.now
            try await whileTheFeedRuns(wallet) {
                try await waitUntil(name) { starts.isUnreached }
                wallet.receiveError = nil
                await ask()
                try await waitUntil("\(name): it is read then") { wallet.receives == 2 }
                XCTAssertGreaterThanOrEqual(.now - start, .seconds(1), name)

                try await waitUntil(name) { wallet.feedWaits == 1 }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(wallet.receives, 2, "\(name): one read is for all who asked before it")
            }
        }
    }

    @MainActor
    func testTryAgainEndsWithTheReadUnderWayAndHasNoOtherFollowItAtOnce() async throws {
        for wait in [nil, 600_000] as [UInt64?] {
            forgetWaits()
            let wallet = FeedWallet()
            let read = AsyncStream<Void>.makeStream()
            wallet.receiveEnds = read.stream
            wallet.receiveError = WalletError.RetryLater(
                failure: PaykitFakeFailure(code: wait == nil ? "transport" : "dispatch_rate_limited", retryAfterMs: wait)
            )
            var isOver = false
            try await whileTheFeedRuns(wallet) {
                try await waitUntil { wallet.receives == 1 }
                Task {
                    await PaykitWalletService.readAgain()
                    isOver = true
                }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertFalse(isOver)

                read.continuation.finish()
                try await waitUntil("The button waits for no other") { isOver }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(wallet.receives, 1, "What is wrong now is so at once too: \(String(describing: wait))")
            }
        }
    }

    /// As once the account started again, which the read under way can have missed, or once the app can tell of a payment that it
    /// couldn't tell of before.
    @MainActor
    func testAReadAskedForDuringOneThatFailsFollowsItAtOnce() async throws {
        let asks: [(name: String, ask: @MainActor () async -> Void)] = [
            ("the account's start", { PaykitWalletService.readFeedNow(alsoAfterFailure: true) }),
            ("an untold payment", {
                let message = PaykitAllowanceMessage()
                let isTold = await withCheckedContinuation { (waiting: CheckedContinuation<Bool, Never>) in
                    message.tell(if: false, delivery: PaykitNoticeDelivery(waiting)) {}
                }
                XCTAssertFalse(isTold)
                await self.hideToasts()
                message.show(if: true)
            }),
        ]
        for (name, ask) in asks {
            forgetWaits()
            let wallet = FeedWallet()
            let read = AsyncStream<Void>.makeStream()
            wallet.receiveEnds = read.stream
            wallet.receiveError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
            try await whileTheFeedRuns(wallet) {
                try await waitUntil(name) { wallet.receives == 1 }
                await ask()
                read.continuation.finish()
                try await waitUntil(name) { wallet.receives == 2 }
            }
        }
    }

    @MainActor
    func testWhomTheUserBlockedIsAskedOnlyOnceTheTimeAServerAskedForIsOver() async throws {
        try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsFirstRead())
        let wallet = FeedWallet()
        wallet.holdsAllowList = true
        wallet.allowListError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 600_000))
        defer { wallet.releaseAllowList() }

        try await whileTheFeedRuns(wallet) {
            defer { wallet.releaseAllowList() }
            try await waitUntil { wallet.count(of: "allow list") == 1 }
            wallet.endWait()
            try await waitUntil("The next read asks for it too") { wallet.feedWaits == 2 }

            wallet.releaseAllowList()
            try await waitUntil { PaykitWalletStarts.shared.isUnreached }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(wallet.count(of: "allow list"), 1)
        }
    }

    @MainActor
    func testTryAgainIsBusyUntilTheWalletKnowsWhomTheUserBlocked() async throws {
        let starts = PaykitWalletStarts.shared
        try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsFirstRead())
        let wallet = FeedWallet()
        wallet.holdsAllowList = true
        wallet.receiveError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        defer { wallet.releaseAllowList() }

        var isOver = false
        try await whileTheFeedRuns(wallet) {
            defer { wallet.releaseAllowList() }
            try await waitUntil { starts.isUnreached }
            wallet.receiveError = nil
            Task {
                await PaykitWalletService.readAgain()
                isOver = true
            }
            try await waitUntil { wallet.count(of: "allow list") == 1 && wallet.feedWaits == 1 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(isOver, "The lists still hide what was done before")

            wallet.releaseAllowList()
            try await waitUntil { isOver && !starts.isUnreached }
        }
    }

    @MainActor
    func testTryAgainEndsWithTheSecondReadAfterItWhereWhomTheUserBlockedStaysUnknown() async throws {
        let starts = PaykitWalletStarts.shared
        for isWhole in [true, false] {
            // The feed of the pass before says that nothing is unreached only a turn of the run loop after it ended.
            try await waitUntil { !starts.isUnreached }
            forgetWaits()
            try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsFirstRead())
            let wallet = FeedWallet()
            wallet.holdsAllowList = true
            // With a wait the server asks for, both of Try Again's wakes of the feed come before the next read. Without one the second
            // can come after it, and then has another read follow by itself.
            wallet.receiveError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 1000))
            defer { wallet.releaseAllowList() }

            var isOver = false
            try await whileTheFeedRuns(wallet) {
                defer { wallet.releaseAllowList() }
                try await waitUntil { starts.isUnreached }
                wallet.receiveError = nil
                Task {
                    await PaykitWalletService.readAgain()
                    isOver = true
                }
                try await waitUntil { wallet.count(of: "allow list") == 1 && wallet.feedWaits == 1 }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertFalse(isOver, "whole: \(isWhole)")

                wallet.recordsUnlisted = isWhole ? nil : "records_unlisted"
                wallet.endWait()
                try await waitUntil("The button would stay busy, whole: \(isWhole)") { isOver }
                XCTAssertTrue(starts.isUnreached, "Whom the user blocked is still asked")
            }
        }
    }

    @MainActor
    func testTryAgainEndsThoughTheRecordsStayUnlisted() async throws {
        let wallet = FeedWallet()
        let read = AsyncStream<Void>.makeStream()
        wallet.receiveEnds = read.stream
        wallet.recordsUnlisted = "records_unlisted"
        var isOver = false
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives == 1 }
            Task {
                await PaykitWalletService.readAgain()
                isOver = true
            }
            try await Task.sleep(for: .milliseconds(200))
            read.continuation.finish()
            try await waitUntil("The button would stay busy") { isOver }
            XCTAssertEqual(wallet.receives, 2, "They are often listed a moment later")
        }
    }

    @MainActor
    func testTryAgainEndsWithAReadThatFollowsTheLookAtWhomTheUserBlockedWhichThenFails() async throws {
        let starts = PaykitWalletStarts.shared
        try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsFirstRead())
        let wallet = FeedWallet()
        let offline = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        wallet.holdsAllowList = true
        (wallet.receiveError, wallet.allowListError) = (offline, offline)
        defer { wallet.releaseAllowList() }

        var isOver = false
        try await whileTheFeedRuns(wallet) {
            defer { wallet.releaseAllowList() }
            try await waitUntil { starts.isUnreached }
            wallet.receiveError = nil
            Task {
                await PaykitWalletService.readAgain()
                isOver = true
            }
            try await waitUntil { wallet.count(of: "allow list") == 1 && wallet.feedWaits == 1 }
            wallet.hasMore = true
            wallet.endWait()
            try await waitUntil { wallet.receives > 2 }

            wallet.releaseAllowList()
            try await waitUntil("The button would stay busy") { isOver }
            XCTAssertTrue(starts.isUnreached)
        }
    }

    func testTheLaterOfTheTimesThatServersAskForCounts() async throws {
        for pauses in [[60, 10], [10, 60]] as [[Int64]] {
            let reads = PaykitFeedReads()
            reads.opened(identity: "identity")
            await withTaskGroup(of: Void.self) { failures in
                for pause in pauses {
                    failures.addTask { reads.askedToWait(for: .seconds(pause)) }
                }
            }
            XCTAssertGreaterThan(try XCTUnwrap(reads.askedWait), .seconds(50), "\(pauses)")
        }
    }

    func testEveryFailureCanAskForAWait() {
        let failure = PaykitFakeFailure(code: "body_unread", retryAfterMs: 5000)
        let errors: [WalletError] = [
            .OutcomeUnknown(failure: failure), .NeedsUser(failure: failure), .RetryLater(failure: failure), .NotSent(failure: failure),
            .Permanent(failure: failure), .Recovery(failure: failure),
        ]
        for error in errors {
            XCTAssertEqual(PaykitWalletService.pauseAsked(by: error), .seconds(5), "\(error)")
        }
        XCTAssertEqual(PaykitWalletService.pauseAsked(by: WalletError.Closed), .zero)
    }

    /// The wallet can come back before that time.
    func testTheTimeAServerAskedForCountsAlsoWhereTheFeedEndedMeanwhile() async throws {
        let wallet = FeedWallet()
        wallet.receiveEnds = AsyncStream { _ in }
        wallet.receiveError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_rate_limited", retryAfterMs: 600_000))
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives == 1 }
            XCTAssertNil(PaykitWalletService.feedReads.askedWait)
        }
        XCTAssertNotNil(PaykitWalletService.feedReads.askedWait)
    }

    func testAFailureThatAsksForNoWaitLeavesTheOneAServerAskedFor() {
        let reads = PaykitFeedReads()
        reads.opened(identity: "identity")
        reads.askedToWait(for: .seconds(600))
        reads.askedToWait(for: .zero)
        XCTAssertNotNil(reads.askedWait)

        reads.away()
        reads.opened(identity: "identity")
        XCTAssertNotNil(reads.askedWait, "The app was only in the background")

        reads.opened(identity: "other")
        XCTAssertNil(reads.askedWait, "Another wallet's server asked for it")
    }

    func testNothingElseWaitsWhileANewAppAsksWhomTheUserBlocked() async throws {
        try KeychainPaykitEnrollmentStateStore().save(markerThatAwaitsReconciliation())
        let wallet = FeedWallet()
        wallet.holdsAllowList = true
        defer { wallet.releaseAllowList() }

        try await whileTheFeedRuns(wallet) {
            defer { wallet.releaseAllowList() }
            try await waitUntil { wallet.count(of: "allow list") == 1 }
            wallet.endWait()
            try await waitUntil("What the next read brings is followed") { wallet.count(of: "payment outcomes") == 2 }
            XCTAssertTrue(awaitsFirstRead())

            wallet.releaseAllowList()
            try await waitUntil { !awaitsFirstRead() }
        }
    }

    func testUseThisPhoneTakesTheNewestBackupInTheOpeningItStarts() async throws {
        XCTAssertFalse(PaykitWalletService.takesNewestBackup)
        var steps: [String] = []

        try await PaykitWalletService.openWithNewestBackup(addRecords: { steps.append("records") }, start: {
            steps.append("start \(PaykitWalletService.takesNewestBackup)")
            return nil
        })
        XCTAssertEqual(steps, ["records", "start true"])
        XCTAssertFalse(PaykitWalletService.takesNewestBackup, "No later opening takes another phone's wallet by itself")

        do {
            try await PaykitWalletService.openWithNewestBackup(addRecords: {}, start: { URLError(.notConnectedToInternet) })
            XCTFail("The user is told")
        } catch is URLError {}
        XCTAssertFalse(PaykitWalletService.takesNewestBackup)
    }

    private func markerThatAwaitsFirstRead() -> PaykitEnrollmentState {
        var marker = PaykitEnrollmentState(reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]))
        marker.awaitsFirstRead = true
        return marker
    }

    private func markerThatAwaitsReconciliation() -> PaykitEnrollmentState {
        var marker = markerThatAwaitsFirstRead()
        marker.awaitsReconciliation = true
        return marker
    }

    /// The public endpoints read the notices before it, the feed after it.
    private func untilAReconciliationHadItsTurn(_ wallet: FeedWallet) async throws {
        try await waitUntil { wallet.count(of: "notices") == 2 }
    }

    func testANewAppReconcilesOnceInTheBackgroundAfterItsFirstWholeRead() async throws {
        try isolateLoss()
        let store = KeychainPaykitEnrollmentStateStore()
        try store.save(markerThatAwaitsReconciliation())
        let (enrolled, openedLater) = (FeedWallet(), FeedWallet())

        for wallet in [enrolled, openedLater] {
            try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
                try await untilAReconciliationHadItsTurn(wallet)
                try await waitUntil { !awaitsFirstRead() }
            }
            let marker = try XCTUnwrap(store.load())
            XCTAssertNil(marker.awaitsReconciliation)
        }

        XCTAssertEqual([enrolled, openedLater].map { $0.count(of: "reconcile") }, [1, 0])
        let calls = enrolled.calls.withLock { $0 }
        let (read, reconciled) = try (XCTUnwrap(calls.firstIndex(of: "receive")), XCTUnwrap(calls.firstIndex(of: "reconcile")))
        XCTAssertLessThan(read, reconciled)
    }

    func testANewAppInAnAccountThatStartedAgainReconcilesOnceForBoth() async throws {
        try isolateLoss()
        let store = KeychainPaykitEnrollmentStateStore()
        try store.save(markerThatAwaitsReconciliation())
        let (failing, reconciling, openedLater) = (FeedWallet(), FeedWallet(), FeedWallet())
        failing.reconcileError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))

        for wallet in [failing, reconciling, openedLater] {
            wallet.generation = 2
            let isOwed = wallet === failing
            try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
                try await untilAReconciliationHadItsTurn(wallet)
                guard isOwed else { return }
                XCTAssertEqual(wallet.count(of: "reconcile"), 1)
                wallet.endWait()
                try await waitUntil("Again after the next read, as the account started again") { wallet.count(of: "reconcile") == 2 }
            }
            XCTAssertEqual(PaykitAccountLoss.shared.isReconciled(since: 2), !isOwed)
            XCTAssertEqual(try store.load()?.awaitsReconciliation, isOwed ? true : nil)
        }

        XCTAssertEqual([reconciling, openedLater].map { $0.count(of: "reconcile") }, [1, 0])
    }

    /// Paykit goes on with the listing of the records when it is asked again.
    func testANewAppReconcilesAtTheNextReadAfterAFailureThatCanPass() async throws {
        try isolateLoss()
        let store = KeychainPaykitEnrollmentStateStore()
        for code in ["records_unlisted", "transport_no_connection"] {
            try store.save(markerThatAwaitsReconciliation())
            let wallet = FeedWallet()
            wallet.reconcileError = WalletError.RetryLater(failure: PaykitFakeFailure(code: code))

            try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
                try await untilAReconciliationHadItsTurn(wallet)
                XCTAssertEqual(try store.load()?.awaitsReconciliation, true, code)
                wallet.reconcileError = nil
                wallet.endWait()
                try await waitUntil(code) { (try? store.load())?.awaitsReconciliation == nil }
                wallet.endWait()
                try await waitUntil(code) { wallet.count(of: "notices") >= 6 }
            }

            XCTAssertEqual(wallet.count(of: "reconcile"), 2, code)
        }
    }

    func testAReconciliationThatCantRunNowWaitsForALaterOpening() async throws {
        try isolateLoss()
        defer { PaykitStoreBackups.shared.isPayScreenOpen = false }
        let store = KeychainPaykitEnrollmentStateStore()
        let cases: [(name: String, stopped: Bool, paying: Bool, nodeRuns: Bool, error: Error?)] = [
            ("the feed isn't read to its end", true, false, true, nil), ("the user pays", false, true, true, nil),
            ("the node doesn't run", false, false, false, nil),
            ("it failed for good", false, false, true, WalletError.Permanent(failure: PaykitFakeFailure(code: "unknown"))),
        ]
        for (name, isStopped, isPaying, nodeRuns, error) in cases {
            try store.save(markerThatAwaitsReconciliation())
            let wallet = FeedWallet(isStopped: isStopped)
            wallet.reconcileError = error
            PaykitStoreBackups.shared.isPayScreenOpen = isPaying

            try await whileTheFeedRuns(wallet, isNodeRunning: { nodeRuns }) {
                try await untilAReconciliationHadItsTurn(wallet)
                guard error != nil else { return }
                wallet.endWait()
                try await waitUntil("The next read") { wallet.count(of: "notices") >= 4 }
            }

            XCTAssertEqual(wallet.count(of: "reconcile"), error == nil ? 0 : 1, name)
            XCTAssertEqual(try store.load()?.awaitsReconciliation, true, name)
        }
    }

    func testAContactsListIsKeptAndToldWhileAnotherCallHoldsTheWallet() async throws {
        let records = try PaykitContactListFile.live.load()
        addTeardownBlock { try PaykitContactListFile.live.update { $0 = records } }
        let contact = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "02", count: 32))
        var marker = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        marker.appId = Data([4])
        try KeychainPaykitEnrollmentStateStore().save(marker)
        let wallet = FeedWallet()
        wallet.isHeld = true
        wallet.feed = try [WalletEvent(id: Data([1]), owners: [], data: .inbox(event: .messageReceived(
            receipt: EntryReceipt(entryId: Data([1]), inviteCodeHash: nil, serviceKey: Data([2]), readAtMs: 1), seq: 1,
            kind: "paykit.private_payment_list", msgId: "m1", sender: PaykitWalletContacts.peer(contact)
        )))]
        let arrivals = PaykitWalletRequests.shared.listArrivals(from: contact, within: .seconds(3))

        let read = Task { try await wallet.readFeed(waitsForPause: false) }
        var isKept: [Bool] = []
        for await _ in arrivals {
            isKept.append(PaykitContactLists.shared.hasSentList(contact))
        }

        XCTAssertEqual(isKept, [true])
        wallet.release()
        _ = try await read.value
    }

    func testAReadTellsThatItBroughtANewerDocumentOfTheIdentity() async throws {
        try isolatePaykitStorage()
        let updates = PaykitIdentityUpdates()
        let wallet = FeedWallet()
        _ = try await wallet.readFeed(identityUpdates: updates)
        XCTAssertFalse(updates.take())

        wallet.feed = [WalletEvent(id: Data([1]), owners: [], data: .account(event: .identityUpdated(version: 2)))]
        // Also one that a payment waits for.
        _ = try await wallet.readFeed(waitsForPause: false, identityUpdates: updates)

        XCTAssertTrue(updates.take())
        XCTAssertFalse(updates.take())
    }

    func testAReadFirstNotesAnAllowanceWhoseContactsMessageItMayJudge() async throws {
        try isolatePaykitStorage()
        let payee = Data(repeating: 7, count: 32)
        addTeardownBlock { PaykitAutomaticPayments.shared.reset() }
        let wallet = FeedWallet(allowance: AllowanceView(
            record: Data([1]), counterparty: payee, role: .allower,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), acceptanceCreatedAtMs: 1, status: .accepted,
            consented: true
        ))
        wallet.hasUnjudgedMessage = true

        _ = try await wallet.readFeed()

        XCTAssertFalse(wallet.hasUnjudgedMessage)
        let state = try PaykitStateFile<PaykitAutomaticPaymentState>.live.load()
        XCTAssertEqual(state.stoppedAllowances, [Data([1]).hex])
    }

    /// Paykit can read the feed by itself for it, also that of a wallet that is open for this alone.
    func testAWithdrawalOfThePublicEndpointsCountsAsALookThatMissedSomething() async throws {
        try isolatePaykitStorage()
        let file = PaykitStateFile<PaykitAutomaticPaymentState>.live
        let wallet = FeedWallet()
        var noted: [Bool?] = []
        wallet.onEndpointsSet = { noted.append((try? file.load())?.hasMissedLook) }

        try await PaykitPublicEndpoints(defaults: makeIsolatedDefaults()).withdraw(wallet)

        XCTAssertEqual(noted, [true])
        _ = try await wallet.readFeed()
        XCTAssertNil(try file.load().hasMissedLook, "The look before the next read counts")
    }

    /// Else what Paykit learns of a payment meanwhile would count as learned before this read.
    func testAnAnswerIsTakenBeforeTheListsReadEarlierAreDropped() async throws {
        try isolatePaykitStorage()
        let lists = PaykitWalletReads.shared
        var changes: Int?
        _ = try await FeedWallet().readFeed { _ in changes = lists.changes }

        XCTAssertGreaterThan(lists.changes, try XCTUnwrap(changes), "The lists are dropped only after that")
    }

    /// Looking up contacts who can't be reached takes seconds, and longer without a network.
    func testAFlushThatHangsHoldsUpNoReadAndNoPayment() async throws {
        let wallet = FeedWallet()
        wallet.holdsFlushes = true
        let id = RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data(repeating: 2, count: 32))
        let requests = requests(of: wallet)
        let shown = OSAllocatedUnfairLock(initialState: 0)
        let reads = NotificationCenter.default.addObserver(forName: PaykitWalletService.feedReadNotification, object: nil, queue: nil) { _ in
            shown.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(reads) }

        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.flushCount == 1 && shown.withLock { $0 } == 1 }

            wallet.arrives(OneTimeRequest(
                id: id, record: Data([3]), amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil,
                proposalExpiresAtMs: nil, status: .open, held: nil, manualOnly: true, divergent: false, receipt: nil
            ))
            try await waitUntil { shown.withLock { $0 } == 2 }
            let plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, destination: PaykitDestination(
                appId: Data([4]), endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", payloadHash: Data([6]),
                amount: PaykitBitcoin.amount(sats: 1500)
            ))
            let payment = await withDeadline(.seconds(2)) { try? await requests.pay(id, plan: plan) } ?? nil

            XCTAssertEqual(try XCTUnwrap(payment).result, .outcome(.paid(attemptId: "a1", proofMessageId: nil)))
            XCTAssertEqual(wallet.flushCount, 1, "One at a time")
            wallet.releaseFlushes()
            try await waitUntil { wallet.flushCount == 2 }
        }
    }

    /// The lists, the bell and the request sheet all hear of news, and a flush holds the wallet until it has looked contacts up.
    func testNewsIsReadOnceForAllScreensAndIsInTheListBeforeAFlushStarts() async throws {
        let wallet = FeedWallet()
        let requests = requests(of: wallet)
        let screenReads = PaykitScreenReads()
        let model = await PaymentRequestsModel(host: requests, screenReads: screenReads)
        let following = Task { await model.follow() }
        defer { following.cancel() }

        try await whileTheFeedRuns(wallet, passes: PaykitSendPasses(screenReads: screenReads)) {
            try await waitUntil { wallet.flushCount == 1 }
            try await Task.sleep(for: .milliseconds(100))
            wallet.holdsFlushes = true
            let (news, newsEnds) = AsyncStream<Void>.makeStream()
            wallet.receiveEnds = news
            wallet.calls.withLock { $0 = [] }

            let payee = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            wallet.arrives(OneTimeRequest(
                id: RequestId(payee: payee, requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open,
                held: nil, manualOnly: true, divergent: false, receipt: nil
            ))
            // The look before the read can need the list too, so only what follows the read counts.
            try await waitUntil { wallet.count(of: "receive") == 1 }
            wallet.calls.withLock { $0 = [] }
            wallet.holdsReads = true
            newsEnds.finish()
            // Once for the screens and the automatic payments.
            try await waitUntil { wallet.count(of: "requests") == 1 }
            let bell = Task { try? await requests.incomingRequests() }
            let subscriptions = Task { try? await requests.subscriptions() }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(wallet.count(of: "requests"), 1)
            XCTAssertEqual(wallet.count(of: "recurring requests"), 1)
            XCTAssertEqual(wallet.count(of: "flush"), 0, "It waits for the list")

            wallet.releaseReads()
            try await waitUntil { wallet.count(of: "flush") == 1 }
            let listed = await model.incoming.map(\.status)
            XCTAssertEqual(listed, [.payable])
            _ = await (bell.value, subscriptions.value)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(wallet.count(of: "requests"), 1, "Nothing else changed")
            XCTAssertEqual(wallet.count(of: "recurring requests"), 1)
            wallet.releaseFlushes()
        }
    }

    func testWhatWasReadDuringAFlushIsReadAnewAfterItAlsoWhenItFails() async throws {
        for error in [nil, URLError(.timedOut)] {
            let wallet = FeedWallet(flushError: error)
            wallet.holdsFlushes = true
            let requests = requests(of: wallet)
            try await whileTheFeedRuns(wallet) {
                try await waitUntil { wallet.flushCount == 1 }
                _ = try await requests.incomingRequests()
                let reads = wallet.count(of: "requests")

                wallet.releaseFlushes()
                try await Task.sleep(for: .milliseconds(100))
                _ = try await requests.incomingRequests()
                XCTAssertEqual(wallet.count(of: "requests"), reads + 1, "Fails: \(error != nil)")
            }
        }
    }

    /// Looking up a contact who can't be reached takes seconds each time.
    func testOnlyAReadThatBroughtNewsSendsWhatWaitsAlsoAfterAPassThatFailed() async throws {
        let wallet = FeedWallet(flushError: URLError(.notConnectedToInternet))
        try await whileTheFeedRuns(wallet) {
            for pass in 1 ... 3 {
                try await waitUntil { wallet.flushCount == pass }
                let reads = wallet.receives
                wallet.endWait()
                try await waitUntil { wallet.receives == reads + 1 }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(wallet.flushCount, pass, "Nothing came")
                wallet.newsArrives()
            }
            await fulfillment(of: [wallet.noticesRead], timeout: 5)
        }
    }

    /// Nothing the delivery leaves is in the feed, so no read has to follow it.
    func testARequestAPassDeliversNoLongerShowsAsBeingSent() async throws {
        try isolatePaykitStorage()
        let orders = PaykitSentRequestFile.live
        try orders.save([PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            requestHash: Data([1]), msgId: "m1"
        )])
        let told = OSAllocatedUnfairLock(initialState: 0)
        let changes = NotificationCenter.default.addObserver(forName: PaykitWalletRequests.changedNotification, object: nil, queue: nil) { _ in
            told.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(changes) }
        let wallet = FeedWallet()
        wallet.delivery.withLock { $0 = .queued(tries: 1, lastError: nil) }
        let passes = PaykitSendPasses(screenReads: PaykitScreenReads())

        try await whileTheFeedRuns(wallet, passes: passes) {
            try await waitUntil { wallet.flushCount == 1 }
            try await Task.sleep(for: .milliseconds(100))
            told.withLock { $0 = 0 }
            passes.ask()
            try await waitUntil { wallet.flushCount == 2 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(try orders.load().map(\.status), [.sending])
            XCTAssertEqual(told.withLock { $0 }, 0, "The pass didn't deliver it")

            wallet.delivery.withLock { $0 = .accepted(acceptedAtMs: 1) }
            passes.ask()
            try await waitUntil { told.withLock { $0 } == 1 }
            XCTAssertEqual(try orders.load().map(\.status), [.requested])
            XCTAssertEqual(wallet.flushCount, 3)
            XCTAssertEqual(wallet.receives, 1)
        }
    }

    /// The last backup, made after it, has the request as sent.
    func testASignOutKeepsThatItDeliveredARequest() async throws {
        try isolatePaykitStorage()
        let orders = PaykitSentRequestFile.live
        try orders.save([PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            requestHash: Data([1]), msgId: "m1"
        )])
        let wallet = FeedWallet()
        wallet.delivery.withLock { $0 = .accepted(acceptedAtMs: 1) }

        await PaykitWalletService.operations.identityLeaves(wallet)

        XCTAssertEqual(wallet.flushCount, 1)
        XCTAssertEqual(try orders.load().map(\.status), [.requested])
    }

    /// The limit for what a sign-out sends can end the rest.
    func testASignOutKeepsWhatItDeliveredBeforeTheRestIsSent() async throws {
        try isolatePaykitStorage()
        let orders = PaykitSentRequestFile.live
        try orders.save([PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            requestHash: Data([1]), msgId: "m1"
        )])
        let wallet = FeedWallet()
        wallet.delivery.withLock { $0 = .accepted(acceptedAtMs: 1) }
        wallet.holdsFlushes = true

        let leaving = Task { await PaykitWalletService.operations.identityLeaves(wallet) }
        try await waitUntil { (try? orders.load().map(\.status)) == [.requested] }
        wallet.releaseFlushes()
        await leaving.value

        XCTAssertEqual(wallet.flushCount, 1)
    }

    func testASignOutTakesBackTheListsAndThenTheNotifications() async throws {
        try isolatePaykitStorage()
        let lost = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        for (wallet, calls) in [
            (ResetWallet(), ["withdraw", "withdraw", "flush", "push"]),
            (ResetWallet(flushError: lost), ["withdraw", "withdraw", "flush"]),
            (ResetWallet(holdsWithdrawals: true), ["withdraw"]),
            // What waits still goes out, such as what the withdrawals before left, and nothing more is asked after it.
            (ResetWallet(withdrawalError: lost), ["withdraw", "flush"]),
            (ResetWallet(withdrawalError: lost, failsFromWithdrawal: 2), ["withdraw", "withdraw", "flush"]),
        ] {
            // Nine take two calls.
            try keepListsToWithdraw(9)
            await PaykitWalletService.takeBackAtSignOut(from: wallet) { try? await $0.unregisterPush() }
            XCTAssertEqual(wallet.calls, calls)
            wallet.release()
        }
    }

    func testTheSignOutThatEndsADeletionWaitsOnlyForWhatItLeftOfTheTimeToSend() async throws {
        try isolatePaykitStorage()
        // How long the deletion's send takes to answer, if it does, what comes after it, then the sign-out: its own, or the next one where
        // the deletion was cancelled before that.
        enum Next { case signOut, lost, failed, withoutWallet }
        let cases: [(answersAfter: Duration?, isItsOwn: Bool, next: Next, least: Duration, most: Duration)] = [
            (nil, true, .signOut, .zero, .seconds(1)),
            (.seconds(1), true, .signOut, .milliseconds(1500), .milliseconds(2800)),
            (nil, false, .signOut, .seconds(3), .seconds(5)),
            // A second deletion takes nothing back, the account being lost.
            (nil, true, .lost, .seconds(3), .seconds(5)),
            // The deletion fails after its send, with the wallet closed by then.
            (nil, true, .failed, .seconds(3), .seconds(5)),
            // A second deletion finds no wallet to take anything back from.
            (nil, true, .withoutWallet, .seconds(3), .seconds(5)),
        ]
        for (answersAfter, isItsOwn, next, least, most) in cases {
            let wallet = ResetWallet(flushTime: answersAfter ?? .zero, holdsFlushesFrom: answersAfter == nil ? 1 : 2)
            let lists = PaykitContactLists()
            try keepListsToWithdraw(2)
            let isDone = await lists.takeBackForDeletion(wallet, within: .seconds(30), sendingFor: PaykitWalletService.deletionListSendLimit)
            XCTAssertTrue(isDone)
            switch next {
            case .signOut:
                break
            case .lost:
                try await PaykitWalletService.takeBackListsBeforeProfileDeletion(lists: lists, isAccountLost: { true })
            case .failed:
                await PaykitWalletService.giveListsAgainAfterFailedDeletion(lists: lists, wallet: { nil })
            case .withoutWallet:
                try await PaykitWalletService.takeBackListsBeforeProfileDeletion(
                    lists: lists, wallet: { nil }, hasWallet: { false }, isAccountLost: { false }
                )
            }
            let start = ContinuousClock.now

            await PaykitWalletService.takeBackAtSignOut(from: wallet, lists: lists, endsDeletion: isItsOwn) { try? await $0.unregisterPush() }

            let waited = start.duration(to: .now)
            XCTAssertGreaterThanOrEqual(waited, least, "Answers after \(String(describing: answersAfter)), its own: \(isItsOwn), \(next)")
            XCTAssertLessThan(waited, most, "Answers after \(String(describing: answersAfter)), its own: \(isItsOwn), \(next)")
            try await waitUntil { wallet.calls.count(where: { $0 == "flush" }) == 2 }
            wallet.release()
        }
    }

    /// The pubky's next sign-in here ends what a sign-out without a connection left, and doesn't wait for it.
    @MainActor
    func testAfterASignOutNoCallForTheNotificationsWaitsForAnEarlierPause() async throws {
        try isolatePaykitStorage()
        try FileManager.default.createDirectory(at: Env.paykitStorage, withIntermediateDirectories: true)
        let context = PaykitPushContext(
            identity: "pubky" + String(repeating: "y", count: 52), appId: Data([1]), includesUsdt: false, names: [:], title: "", body: ""
        )
        try PaykitPushContext.Store.live.save(context)
        let registration = PaykitPushRegistration.shared
        await registration.withdraw(context.installation) { throw URLError(.timedOut) }

        await PaykitWalletService.operations.otherClosed()

        let isEnded = await registration.finishWithdrawal(context.installation) {}
        XCTAssertTrue(isEnded)
    }

    func testAWipeTakesBackTheEndpointsTheListsAndThenTheNotificationsOnceItsServerAnswers() async throws {
        try isolatePaykitStorage()
        let refused = WalletError.NotSent(failure: PaykitFakeFailure(code: "list_delivery_unknown"))
        for failure in [nil, refused] {
            let calls = try await callsOfAWipe(ResetWallet(withdrawalError: failure))

            XCTAssertEqual(calls, ["paused", "wait", "endpoints", "withdraw", "withdraw", "flush", "push"])
        }
    }

    /// The wipe's last call may find that there is no connection any more.
    func testAWipeAsksForNothingAfterTheListsCouldNotBeSent() async throws {
        try isolatePaykitStorage()
        let lost = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        let calls = try await callsOfAWipe(ResetWallet(flushError: lost))
        XCTAssertEqual(calls, ["paused", "wait", "endpoints", "withdraw", "withdraw", "flush"])
    }

    /// Such a call holds up the close for 40 seconds, and each more by as much again.
    func testAWipeAsksNothingOfAServerThatDoesntAnswer() async throws {
        try isolatePaykitStorage()
        let calls = try await callsOfAWipe(ResetWallet(isSilent: true))
        XCTAssertEqual(calls, ["paused", "wait"])
        // The public endpoints get their time after the answer, and the lists theirs after the endpoints.
        let lastCall = PaykitWalletService.answerLimit + PaykitWalletService.endpointWithdrawalLimit + PaykitWalletService.listWithdrawalLimit
        XCTAssertGreaterThan(AppReset.walletTimeout, lastCall + .seconds(40), "The wipe waits for one such call")
    }

    /// The wait for the feed doesn't tell that there is no connection: it says to read now.
    func testAnOfflineWipeEndsWithItsFirstCall() async throws {
        try isolatePaykitStorage()
        let (offline, owed) = (PaykitFakeFailure(code: "transport"), PaykitFakeFailure(code: "record_read_owed"))
        let cases: [(name: String, wallet: ResetWallet, calls: [String])] = [
            ("the withdrawal", ResetWallet(endpointsError: .RetryLater(failure: offline)), ["paused", "wait", "endpoints"]),
            (
                "the read before it", ResetWallet(endpointsError: .RetryLater(failure: owed), readError: .RetryLater(failure: offline)),
                ["paused", "wait", "endpoints", "read"]
            ),
        ]
        for (name, wallet, expected) in cases {
            let endpoints = try PaykitPublicEndpoints(defaults: makeIsolatedDefaults())
            let calls = try await callsOfAWipe(wallet) { await endpoints.withdraw(wallet, endsOffline: true) }
            XCTAssertEqual(calls, expected, name)
        }
    }

    func testAWipeTakesNothingBackForAnAppItsSignerRemoved() async throws {
        try isolatePaykitStorage()
        let calls = try await callsOfAWipe(ResetWallet(waitError: WalletError.NeedsUser(failure: PaykitFakeFailure(code: "app_removed"))))
        XCTAssertEqual(calls, ["paused", "wait"])
    }

    func testAWipeAsksNoMoreOfAServerThatStopsAnswering() async throws {
        try isolatePaykitStorage()
        for code in ["transport", "transport_no_answer"] {
            let calls = try await callsOfAWipe(ResetWallet(withdrawalError: WalletError.RetryLater(failure: PaykitFakeFailure(code: code))))
            XCTAssertEqual(calls, ["paused", "wait", "endpoints", "withdraw"], code)
        }
        var calls = try await callsOfAWipe(ResetWallet(holdsWithdrawals: true))
        XCTAssertEqual(calls, ["paused", "wait", "endpoints", "withdraw"])
        calls = try await callsOfAWipe(ResetWallet(holdsEndpoints: true))
        XCTAssertEqual(calls, ["paused", "wait", "endpoints"])
    }

    /// The update waits for something else than Paykit, and the lists' time ends with it.
    func testAWipeDuringAnUpdateOfTheListsStillTakesBackTheEndpoints() async throws {
        try isolatePaykitStorage()
        let (held, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var sources = PaykitContactLists.Sources.live
        sources.isReady = {
            for await _ in held {}
            return false
        }
        let lists = PaykitContactLists(sources: sources)
        let wallet = ResetWallet()
        await lists.afterReceive(wallet)

        let calls = try await callsOfAWipe(wallet, lists: lists)

        XCTAssertEqual(calls, ["paused", "wait", "endpoints"])
    }

    func testAWipeTakesNothingBackOnceAnotherPhoneTookOver() async throws {
        try isolatePaykitStorage()
        defer { PaykitWalletPause.shared.set(false) }
        var calls = try await callsOfAWipe(ResetWallet(pause: WalletPause(n: 2, seenAtMs: 1)))
        XCTAssertEqual(calls, ["paused"], "What is shared is the other phone's")

        calls = try await callsOfAWipe(ResetWallet(withdrawalError: WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))))
        XCTAssertEqual(calls, ["paused", "wait", "endpoints", "withdraw"], "The first withdrawal tells of it")
    }

    /// The lists of these contacts can't all be taken back in the time there is for them.
    func testAWipeOfAWalletWithManyContactsSendsWhatItTookBackInTime() async throws {
        try isolatePaykitStorage()
        let calls = try await callsOfAWipe(ResetWallet(callTime: .milliseconds(1100)), contacts: 17)
        XCTAssertEqual(calls, ["paused", "wait", "endpoints", "withdraw", "withdraw", "flush"])
    }

    /// What a wipe calls in `wallet`, which so many contacts have a payment list of. Nine take two calls to take back.
    private func callsOfAWipe(
        _ wallet: ResetWallet, lists: PaykitContactLists = .shared, contacts count: Int = 9, endpoints: (@Sendable () async -> Bool)? = nil
    ) async throws -> [String] {
        try keepListsToWithdraw(count)
        await PaykitWalletService.takeBackOnce(
            from: wallet, lists: lists, answersWithin: .milliseconds(200), push: { try? await $0.unregisterPush() },
            endpoints: endpoints ?? { await wallet.withdrawEndpoints() }
        )
        let calls = wallet.calls
        wallet.release()
        return calls
    }

    private func keepListsToWithdraw(_ count: Int) throws {
        let records = try PaykitContactListFile.live.load()
        addTeardownBlock { try PaykitContactListFile.live.update { $0 = records } }
        let contacts = try (1 ... count).map {
            let secret = String(repeating: String(format: "%02x", $0), count: 32)
            return try BitkitCore.normalizePubkyPublicKey(value: BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: secret))
        }
        try PaykitContactListFile.live.update { $0.withdrawing = Set(contacts) }
    }

    func testAReceiptAPassDeliversNoLongerShowsAsBeingSent() async throws {
        try isolatePaykitStorage()
        let orders = PaykitSentRequestFile.live
        var once = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            requestHash: Data([1]), msgId: "m1"
        )
        once.status = .paid
        once.receipt = PaykitSentReceipt(msgId: "m2", payments: ["once"])
        var subscription = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            requestHash: Data([2]), msgId: "m3"
        )
        subscription.status = .accepted
        subscription.periodReceipts = [PaykitSentReceipt(msgId: "m4", payments: ["period"])]
        try orders.save([once, subscription])
        let told = OSAllocatedUnfairLock(initialState: 0)
        let changes = NotificationCenter.default.addObserver(forName: PaykitWalletRequests.changedNotification, object: nil, queue: nil) { _ in
            told.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(changes) }
        let wallet = FeedWallet()
        wallet.delivery.withLock { $0 = .queued(tries: 1, lastError: nil) }
        let passes = PaykitSendPasses(screenReads: PaykitScreenReads())

        try await whileTheFeedRuns(wallet, passes: passes) {
            try await waitUntil { wallet.flushCount == 1 }
            try await Task.sleep(for: .milliseconds(100))
            told.withLock { $0 = 0 }
            passes.ask()
            try await waitUntil { wallet.flushCount == 2 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(try PaykitReceipts.states(of: orders.load()), ["once": .sending, "period": .sending])
            XCTAssertEqual(told.withLock { $0 }, 0, "The pass delivered none")

            wallet.delivery.withLock { $0 = .accepted(acceptedAtMs: 1) }
            passes.ask()
            try await waitUntil { told.withLock { $0 } == 1 }
            XCTAssertEqual(try PaykitReceipts.states(of: orders.load()), ["once": .sent, "period": .sent])
            XCTAssertEqual(wallet.flushCount, 3)
            XCTAssertEqual(wallet.receives, 1)
        }
    }

    func testWhatWaitsGoesOutOnTheReturnToAWalletThatStayedOpen() async throws {
        let wallet = FeedWallet()
        try await whileTheFeedRuns(wallet, passes: PaykitWalletService.sendPasses) {
            try await waitUntil { wallet.flushCount == 1 }
            await PaykitWalletService.shared.openAfterBackground()
            try await waitUntil { wallet.flushCount == 2 }
            XCTAssertEqual(wallet.receives, 1)
        }
    }

    /// Paykit can keep the message of a call that failed. Its next read of the feed finishes that, and only then can it go out.
    func testAfterACallThatLeftItsMessageTheFeedIsReadBeforeThePass() async throws {
        func failure(_ code: String, isKept: Bool = false) -> PaykitFakeFailure {
            PaykitFakeFailure(code: code, keptBatch: isKept ? Data([1]) : nil)
        }
        let cases: [(name: String, error: Error?, calls: [String])] = [
            ("success", nil, ["flush"]),
            ("no answer", WalletError.OutcomeUnknown(failure: failure("transport_no_answer")), ["receive", "flush"]),
            ("kept", WalletError.OutcomeUnknown(failure: failure("outcome_unknown", isKept: true)), ["receive", "flush"]),
            ("warning", WalletError.NeedsUser(failure: failure("settlement_warning_unsaved", isKept: true)), ["receive", "flush"]),
            ("stopped, kept", WalletError.Recovery(failure: failure("recovery_required", isKept: true)), ["receive", "flush"]),
            ("stopped", WalletError.Recovery(failure: failure("recovery_required")), []),
            ("not sent", WalletError.NotSent(failure: failure("conflict")), []),
            ("later", WalletError.RetryLater(failure: failure("transport_no_connection")), []),
            ("user", WalletError.NeedsUser(failure: failure("blocked")), []),
            ("for good", WalletError.Permanent(failure: failure("unknown")), []),
            ("closed", WalletError.Closed, []),
            ("none of Paykit's", URLError(.timedOut), []),
        ]
        let wallet = FeedWallet()
        try await whileTheFeedRuns(wallet, passes: PaykitWalletService.sendPasses) {
            try await waitUntil { wallet.flushCount == 1 }
            for (name, error, calls) in cases {
                wallet.calls.withLock { $0 = [] }
                PaykitWalletService.callEnded(error)
                try await waitUntil { wallet.feedCalls.count >= calls.count }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(wallet.feedCalls, calls, name)
            }
        }
    }

    /// Read at once, a call that keeps failing would have the feed read without a pause.
    func testWhatACallTheFeedRepeatsLeftWaitsForTheNextReadThatComesByItself() async throws {
        let wallet = FeedWallet()
        try await whileTheFeedRuns(wallet, passes: PaykitWalletService.sendPasses) {
            try await waitUntil { wallet.flushCount == 1 }
            wallet.calls.withLock { $0 = [] }
            PaykitWalletService.callEnded(WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown")), isRepeated: true)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(wallet.feedCalls, [])

            wallet.endWait()
            try await waitUntil { wallet.feedCalls == ["receive", "flush"] }
            wallet.endWait()
            try await waitUntil { wallet.feedCalls == ["receive", "flush", "receive"] }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(wallet.feedCalls, ["receive", "flush", "receive"])
        }
    }

    /// A resume only queues what it has for contacts, and says nothing of it.
    func testWhatAResumeQueuedGoesOutAlsoWithoutAnOutcomeOrWhenItFails() async throws {
        for error in [nil, URLError(.timedOut)] {
            let wallet = FeedWallet()
            wallet.resumeError = error
            let hasNode = OSAllocatedUnfairLock(initialState: false)
            let resumes = PaykitPaymentResumes()
            try await whileTheFeedRuns(wallet, resumes: resumes, isNodeRunning: { hasNode.withLock { $0 } }) {
                try await waitUntil { wallet.flushCount == 1 }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(wallet.paymentResumes, 0)
                hasNode.withLock { $0 = true }
                resumes.nodeStarted()
                try await waitUntil { wallet.flushCount == 2 }
                XCTAssertEqual(wallet.paymentResumes, 1)
                XCTAssertEqual(wallet.receives, 1)
            }
        }
    }

    /// As a resume does, a reconciliation only queues what it has for contacts, also when it isn't over yet.
    func testWhatAReconciliationQueuedGoesOut() async throws {
        let wallet = FeedWallet()
        wallet.reconciliations = [.later, .done(report: nil)]
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.flushCount == 1 }
            wallet.endWait()
            try await waitUntil { wallet.flushCount == 2 }
            wallet.endWait()
            try await waitUntil { wallet.receives == 3 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(wallet.flushCount, 2, "It is over")
        }
    }

    /// A payment record whose key comes after the reconciliation was over is reconciled only then, and its payee has to hear of it.
    func testPaykitIsAskedToReconcileAfterEachReadOfTheFeed() async throws {
        let wallet = FeedWallet()
        wallet.reconciliations = [
            .done(report: nil), .done(report: nil), .done(report: WalletReconciliation(resolved: [], doubtful: [], payerSkipped: false)),
        ]
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.flushCount == 1 }
            wallet.endWait()
            try await waitUntil { wallet.count(of: "finish reconciliation") == 2 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(wallet.flushCount, 1, "Nothing was due")
            XCTAssertEqual(wallet.receives, 2)

            wallet.endWait()
            try await waitUntil { wallet.flushCount == 2 && wallet.receives == 4 }
            XCTAssertEqual(wallet.count(of: "finish reconciliation"), 4)
        }
    }

    /// A restored wallet pays nothing until its reconciliation is over, which needs only more reads. The one after it asks the
    /// contacts to send again what the wallet lacks.
    func testARestoredWalletReadsOnWithoutNewsUntilItIsReconciled() async throws {
        let wallet = FeedWallet()
        wallet.reconciliations = [.later, .later, .done(report: WalletReconciliation(resolved: [], doubtful: [], payerSkipped: false))]
        let start = ContinuousClock.now
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives == 2 }
            XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(900))
            try await waitUntil { wallet.receives > 2 }
            XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(2900))
            try await waitUntil { wallet.receives == 4 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(wallet.receives, 4)
        }
    }

    func testAReconciliationThatFailedWaitsForTheNextReadThatComesByItself() async throws {
        let wallet = FeedWallet()
        wallet.reconciliationError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "try_later"))
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives == 1 }
            try await Task.sleep(for: .milliseconds(1200))
            XCTAssertEqual(wallet.receives, 1)
        }
    }

    // MARK: History

    func testTheHistoryIsUpdatedToItsEndAfterEachWholeReadOfTheFeed() async throws {
        let wallet = FeedWallet(hasMore: true)
        // The first one is asked for as the wallet opens.
        wallet.historyAnswers = [
            .success(false), .success(true), .success(true), .success(false), .success(true), .failure(URLError(.timedOut)),
        ]
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives > 2 }
            XCTAssertEqual(wallet.count(of: "history"), 1, "No read got to the end, as without the Dispatch")

            wallet.hasMore = false
            try await waitUntil { wallet.count(of: "history") == 4 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(wallet.count(of: "history"), 4)

            wallet.endWait()
            try await waitUntil { wallet.count(of: "history") == 6 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(wallet.count(of: "history"), 6, "The next read asks again")

            wallet.endWait()
            try await waitUntil { wallet.count(of: "history") == 7 }
        }
    }

    func testPaymentsJustLoadedFromTheHomeserverShowAtOnce() async throws {
        let wallet = FeedWallet()
        wallet.notLoaded.withLock { $0 = 1 }
        wallet.historyAnswers = [nil]
        defer { wallet.releaseHistory() }
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.count(of: "history") == 1 && wallet.count(of: "payment outcomes") > 0 }
            // What follows the read of the feed is over.
            try await Task.sleep(for: .milliseconds(300))
            let before = wallet.count(of: "activity")

            wallet.releaseHistory()

            try await waitUntil { wallet.count(of: "activity") > before }
        }
    }

    func testAnUpdateThatLoadsNothingEndsTheWaitOfTheLists() async throws {
        let wallet = FeedWallet()
        wallet.notLoaded.withLock { $0 = 1 }
        wallet.historyAnswers = [nil]
        defer { wallet.releaseHistory() }
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.count(of: "history") == 1 }
            var isLoading = try await PaykitWalletRequests.shared.isHistoryLoading(of: wallet)
            XCTAssertTrue(isLoading)

            wallet.releaseHistory()

            let deadline = Date().addingTimeInterval(5)
            while isLoading, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
                isLoading = try await PaykitWalletRequests.shared.isHistoryLoading(of: wallet)
            }
            XCTAssertFalse(isLoading)
        }
    }

    /// Older payments may have left the store with it, so a copy that was too large can fit.
    func testAStoreThatWasTooLargeIsBackedUpAgainOnceTheHistoryMoved() async throws {
        let suite = "PaykitWalletServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = BackupService(defaults: defaults, putMerged: { _, _, _, build in
            _ = try await build()
            return Bitkit.MergedCopy(version: 1, digest: nil)
        }, fetchBackup: { _ in nil })
        for (isTooLarge, answers, backups) in [(true, [true, true, false], 1), (true, [false], 0), (false, [true, false], 0)] {
            let name = "too large: \(isTooLarge), \(answers)"
            let wallet = FeedWallet()
            wallet.store = Data(repeating: 0x61, count: PaykitStoreBackup.maxSize)
            try await whileTheFeedRuns(wallet) {
                // Once as it opens, and once after its first read.
                try await waitUntil(name) { wallet.feedWaits == 1 && wallet.count(of: "history") == 2 }
                if isTooLarge {
                    let outcome = await service.triggerBackup(category: .paykitStore)
                    XCTAssertEqual(outcome, .failed, name)
                }
                let asked = OSAllocatedUnfairLock(initialState: 0)
                let listener = PaykitStoreBackups.shared.changedPublisher.sink { asked.withLock { $0 += 1 } }
                defer { listener.cancel() }
                // After the next read, and once more after the one that follows, which finds nothing refused since.
                for isFirst in [true, false] {
                    let calls = wallet.count(of: "history")
                    wallet.historyAnswers = answers.map { .success($0) }
                    wallet.endWait()
                    try await waitUntil(name) { wallet.count(of: "history") == calls + answers.count }
                    try await Task.sleep(for: .milliseconds(100))
                    XCTAssertEqual(asked.withLock { $0 }, backups, "\(name), first: \(isFirst)")
                }
            }
        }
    }

    func testANoticeThatStandsAfterALaterReadIsBackedUpOnce() async throws {
        let wallet = FeedWallet()
        let asked = OSAllocatedUnfairLock(initialState: 0)
        var listener: AnyCancellable?
        defer { listener?.cancel() }
        try await whileTheFeedRuns(wallet) {
            // The first read's notices are asked for twice as well, and there are none.
            try await waitUntil { wallet.feedWaits == 1 && wallet.count(of: "history") == 2 && wallet.noticesAnswered.withLock { $0 } >= 2 }
            listener = PaykitStoreBackups.shared.changedPublisher.sink { asked.withLock { $0 += 1 } }

            wallet.standingNotices.withLock { $0 = [.fake("elsewhere", .settlementCreditedElsewhere)] }
            wallet.endWait()
            try await waitUntil("The new notice") { asked.withLock { $0 } == 1 }

            // After the next read the public endpoints ask for the notices first, then what looks at them for a backup.
            let noticesRead = wallet.count(of: "notices")
            wallet.endWait()
            try await waitUntil("The next read") { wallet.count(of: "notices") >= noticesRead + 2 }
        }
        // The feed ended, so the last answer was looked at too.
        XCTAssertEqual(asked.withLock { $0 }, 1)
    }

    func testTheHistoryWaitsWhileAPaymentScreenIsOpen() async throws {
        PaykitStoreBackups.shared.isPayScreenOpen = true
        defer { PaykitStoreBackups.shared.isPayScreenOpen = false }
        let wallet = FeedWallet()
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.flushCount == 1 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(wallet.count(of: "history"), 0)

            PaykitStoreBackups.shared.isPayScreenOpen = false
            wallet.endWait()
            try await waitUntil { wallet.count(of: "history") == 1 }
        }
    }

    /// A homeserver that doesn't answer holds up neither the feed nor the close of the wallet.
    func testNothingWaitsForTheHistory() async throws {
        let wallet = FeedWallet()
        wallet.historyAnswers = [nil]
        defer { wallet.releaseHistory() }
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.count(of: "history") == 1 }
            wallet.endWait()
            try await waitUntil { wallet.receives == 2 && wallet.count(of: "payment outcomes") > 1 }
            XCTAssertEqual(wallet.count(of: "history"), 1)
        }
    }

    // MARK: Lost account

    private static let loss = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 1, reason: .dataLost)

    func testAReadThatStoppedAsTheServerLostTheAccountTellsSo() async throws {
        try isolateLoss()
        for reason in [AccountLossReason.dataLost, .dataContradicts] {
            PaykitAccountLoss.shared.reset()
            let loss = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 1, reason: reason)
            let wallet = FeedWallet(isStopped: true)
            wallet.loss = loss

            try await whileTheFeedRuns(wallet) {
                try await waitUntil { PaykitAccountLoss.shared.state == .lost(loss) }
            }
        }
    }

    func testAServerThatDoesntKnowTheAccountAnyMoreTellsOfALossToo() async throws {
        try isolateLoss()
        let wallet = FeedWallet()
        wallet.receiveError = WalletError.Permanent(failure: PaykitFakeFailure(code: "dispatch_not_found"))

        try await whileTheFeedRuns(wallet) {
            try await waitUntil { PaykitAccountLoss.shared.state == .lost(nil) }
        }
    }

    func testNeitherAHealthyAccountNorAnOutageNorAPauseTellsOfALoss() async throws {
        try isolateLoss()
        defer { PaykitWalletPause.shared.set(false) }
        let offline = WalletError.RetryLater(failure: PaykitFakeFailure(code: "unreachable"))
        let paused = WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
        // A read that stops at a pause ends the feed before it would ask, as one another phone took over has nothing to start.
        let cases: [(name: String, isStopped: Bool, pause: WalletPause?, error: Error?, asks: Int)] = [
            ("healthy", false, nil, nil, 0), ("stopped at an event", true, nil, nil, 1), ("outage", false, nil, offline, 1),
            ("paused", true, WalletPause(n: 2, seenAtMs: 1), nil, 0), ("refused as paused", false, nil, paused, 0),
        ]
        for (name, isStopped, pause, error, asks) in cases {
            PaykitAccountLoss.shared.reset()
            PaykitWalletPause.shared.set(false)
            let wallet = FeedWallet(isStopped: isStopped)
            wallet.pause = pause
            wallet.receiveError = error

            try await whileTheFeedRuns(wallet) {
                try await waitUntil(name) { wallet.receives == 1 }
                try await Task.sleep(for: .milliseconds(200))
            }

            XCTAssertEqual(PaykitAccountLoss.shared.state, .none, name)
            XCTAssertEqual(wallet.count(of: "account loss"), asks, name)
        }
    }

    func testTheOfferToStartAgainGoesOnceAnotherPhoneTookOver() async throws {
        try isolateLoss()
        defer { PaykitWalletPause.shared.set(false) }
        PaykitAccountLoss.shared.signerFound(isStopped: true, at: PaykitAccountLoss.shared.version)
        XCTAssertEqual(PaykitAccountLoss.shared.offered, .lost(nil))
        let wallet = FeedWallet()
        wallet.pause = WalletPause(n: 2, seenAtMs: 1)

        try await whileTheFeedRuns(wallet) {
            try await waitUntil { PaykitAccountLoss.shared.offered == .none }
        }
    }

    func testALossFromBeforeIsToldAsTheWalletOpensAndOnlyAReadEndsOne() async throws {
        try isolateLoss()
        let wallet = FeedWallet()

        await PaykitWalletService.noteLoss(of: wallet)
        XCTAssertEqual(PaykitAccountLoss.shared.state, .none)

        wallet.loss = Self.loss
        await PaykitWalletService.noteLoss(of: wallet)
        XCTAssertEqual(PaykitAccountLoss.shared.state, .lost(Self.loss))

        // As of a server that doesn't know the account, which the wallet doesn't keep.
        wallet.loss = nil
        PaykitAccountLoss.shared.found(.lost(nil), at: PaykitAccountLoss.shared.version)
        await PaykitWalletService.noteLoss(of: wallet)
        XCTAssertEqual(PaykitAccountLoss.shared.state, .lost(nil))
        XCTAssertEqual(wallet.receives, 0)
    }

    func testALossShowsUntilAReadWorksAgain() async throws {
        try isolateLoss()
        PaykitAccountLoss.shared.found(.lost(Self.loss), at: PaykitAccountLoss.shared.version)
        let offline = FeedWallet()
        offline.receiveError = URLError(.notConnectedToInternet)
        try await whileTheFeedRuns(offline) {
            try await waitUntil { offline.count(of: "account loss") == 1 }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(PaykitAccountLoss.shared.state, .lost(Self.loss))

        // As after Pubky Ring started it again.
        try await whileTheFeedRuns(FeedWallet()) {
            try await waitUntil { PaykitAccountLoss.shared.state == .none }
        }
    }

    func testAnAccountThatRingStartedAgainIsReadOnTheReturnToBitkit() async throws {
        try isolateLoss()
        let wallet = FeedWallet(isStopped: true)
        wallet.loss = Self.loss
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { PaykitAccountLoss.shared.state == .lost(Self.loss) }
            wallet.isStopped = false
            wallet.loss = nil
            wallet.generation = 2

            PaykitWalletService.returned()

            try await waitUntil { PaykitAccountLoss.shared.state == .none }
        }
    }

    /// Until then no payment is made by itself, and what was on its way when the loss came is settled, never sent again.
    func testAnAccountThatStartedAgainIsReadAtOnceAndReconcilesAnew() async throws {
        try isolateLoss()
        let wallet = FeedWallet()
        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.count(of: "finish reconciliation") == 1 }
            wallet.isStopped = true
            wallet.loss = Self.loss
            wallet.endWait()
            try await waitUntil { PaykitAccountLoss.shared.state == .lost(Self.loss) }
            try await waitUntil { wallet.count(of: "finish reconciliation") == 2 }

            // From here on they come to this test.
            let reads = PaykitWalletService.lastReads.start()
            let isReconciled = Task {
                var seen: [Bool] = []
                for await read in reads {
                    seen.append(read.isReconciled)
                    if read.isReconciled {
                        break
                    }
                }
                return seen
            }
            let receives = wallet.receives
            try await PaykitWalletService.startAccountAgain { loss in
                XCTAssertEqual(loss, Self.loss)
                wallet.isStopped = false
                wallet.loss = nil
                wallet.generation = 2
                wallet.reconciliations = [.later, .done(report: nil)]
            }

            try await waitUntil { wallet.receives > receives }
            try await waitUntil { wallet.reconciliations.isEmpty }
            let seen = await isReconciled.value
            XCTAssertEqual(seen, [false, true])
            XCTAssertEqual(PaykitAccountLoss.shared.state, .none)
        }
    }

    /// Paykit would refuse it, and a request that is paid by itself a moment later would be the user's.
    func testNothingIsTriedByItselfFromALossUntilTheAccountIsReconciledAnew() async throws {
        try isolateLoss()
        let (wallet, automatic) = (FeedWallet(), PaykitAutomaticPayments.shared)
        try await whileTheFeedRuns(wallet) {
            try await waitUntil("opened") { automatic.isReconciled(wallet) }

            wallet.isStopped = true
            wallet.loss = Self.loss
            wallet.endWait()
            try await waitUntil("lost") { !automatic.isReconciled(wallet) }

            try await PaykitWalletService.startAccountAgain { _ in
                wallet.isStopped = false
                wallet.loss = nil
                wallet.generation = 2
            }
            try await waitUntil("started again") { automatic.isReconciled(wallet) }

            // As after Pubky Ring started it again, with no read in between.
            wallet.generation = 3
            wallet.recordsUnlisted = "records_unlisted"
            wallet.endWait()
            try await waitUntil("records unlisted") { !automatic.isReconciled(wallet) }
            wallet.recordsUnlisted = nil
            try await waitUntil("records listed") { automatic.isReconciled(wallet) }

            wallet.receiveError = WalletError.Permanent(failure: PaykitFakeFailure(code: "dispatch_not_found"))
            wallet.endWait()
            try await waitUntil("unknown to the server") { !automatic.isReconciled(wallet) }
        }
    }

    /// What follows a read can take until after the account was lost, or go by it once more.
    func testAReadFromBeforeALossTellsNoMoreThatTheAccountIsReconciled() async throws {
        try isolateLoss()
        let (wallet, automatic) = (FeedWallet(), PaykitAutomaticPayments.shared)
        wallet.holdsOutcomes = true
        try await whileTheFeedRuns(wallet) {
            // The feed ends only then, also after a check that failed.
            defer { wallet.releaseOutcomes() }
            func followed(_ name: String, by follow: () -> Void) async throws {
                let reads = wallet.allowanceReads
                follow()
                try await waitUntil(name) { wallet.allowanceReads > reads }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertFalse(automatic.isReconciled(wallet), name)
            }
            try await waitUntil("read") { wallet.count(of: "payment outcomes") == 1 }
            wallet.receiveError = WalletError.Permanent(failure: PaykitFakeFailure(code: "dispatch_not_found"))
            wallet.endWait()
            try await waitUntil("lost") { PaykitAccountLoss.shared.state != .none }
            try await followed("The read from before ends") { wallet.releaseOutcomes() }

            wallet.receiveError = nil
            PaykitWalletService.returned()
            try await waitUntil("known again") { automatic.isReconciled(wallet) }

            // As after another app started it again.
            wallet.generation = 2
            wallet.recordsUnlisted = "records_unlisted"
            wallet.endWait()
            try await waitUntil("records unlisted") { !automatic.isReconciled(wallet) }
            try await followed("As once the node started") { PaykitWalletService.lastReads.followAgain() }
            wallet.recordsUnlisted = nil
            try await waitUntil("records listed") { automatic.isReconciled(wallet) }
        }
    }

    /// As after a server that was wrong for a moment. Nothing started again, so the reconciliation from before still counts.
    func testAutomaticPaymentsGoOnWithTheNextReadThatFindsTheAccountAsBefore() async throws {
        try isolateLoss()
        let (wallet, automatic) = (FeedWallet(), PaykitAutomaticPayments.shared)
        try await whileTheFeedRuns(wallet) {
            try await waitUntil("opened") { automatic.isReconciled(wallet) }
            wallet.reconciliationError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "try_later"))

            wallet.receiveError = WalletError.Permanent(failure: PaykitFakeFailure(code: "dispatch_not_found"))
            wallet.endWait()
            try await waitUntil("unknown to the server") { !automatic.isReconciled(wallet) }
            wallet.receiveError = nil
            PaykitWalletService.returned()
            try await waitUntil("known again") { automatic.isReconciled(wallet) }

            wallet.isStopped = true
            wallet.loss = Self.loss
            wallet.endWait()
            try await waitUntil("lost") { !automatic.isReconciled(wallet) }
            wallet.isStopped = false
            wallet.loss = nil
            PaykitWalletService.returned()
            try await waitUntil("not lost") { automatic.isReconciled(wallet) }
        }
    }

    private func requestFromBeforeTheLoss() -> OneTimeRequest {
        OneTimeRequest(
            id: RequestId(payee: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation, requestHash: Data(repeating: 2, count: 32)),
            record: Data([3]), amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil,
            status: .mayBePaid, held: nil, manualOnly: true, divergent: false, receipt: nil
        )
    }

    /// A wallet whose account started again at `generation`, with a request from before that.
    private func walletSinceLoss(generation: UInt64 = 2, allowance: AllowanceView? = nil) -> FeedWallet {
        let wallet = FeedWallet(allowance: allowance)
        wallet.generation = generation
        wallet.holdsReconcile = true
        wallet.doubt = PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss(generation: generation)))
        wallet.arrives(requestFromBeforeTheLoss())
        return wallet
    }

    /// Whether the request from before the loss can be paid, from the list and by hand.
    private func offers(_ host: PaykitWalletRequests) async throws -> [Bool] {
        PaykitWalletReads.shared.expire()
        let listed = try await host.incomingRequests()
        let request = try XCTUnwrap(listed.first)
        let byHand = try? await host.destinations(of: request)
        return [request.isPayable, byHand != nil]
    }

    /// First what each reset below removes, so it is put back last.
    private func isolateLoss() throws {
        snapshotAppDefaults("paykitAccountLossAsked")
        try isolatePaykitStorage()
        // No reconciliation runs while a pay screen is open, and a test before can leave one open.
        PaykitStoreBackups.shared.isPayScreenOpen = false
        try isolateKeychain(.paykitEnrollment)
        try installApp(Data([4]))
        PaykitAccountLoss.shared.reset()
        addTeardownBlock { PaykitAccountLoss.shared.reset() }
    }

    /// The app this installation has from now on.
    private func installApp(_ appId: Data) throws {
        var state = try PaykitEnrollmentState.fresh(identity: "identity", scopes: "scopes")
        state.appId = appId
        try KeychainPaykitEnrollmentStateStore().save(state)
    }

    /// Paykit has nothing to finish there. Another app of the user's may have paid the request, which only the reconciliation finds.
    func testAWalletThatJoinedAfterTheLossOffersNoRequestFromBeforeItUntilItReconciled() async throws {
        try isolateLoss()
        let wallet = walletSinceLoss()
        let host = requests(of: wallet)
        let read = expectation(forNotification: PaykitWalletService.feedReadNotification, object: nil)
        read.assertForOverFulfill = false
        try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
            await fulfillment(of: [read], timeout: 5)
            var offered = try await offers(host)
            XCTAssertEqual(offered, [false, false], "All records are listed, but not reconciled")
            try await waitUntil { wallet.count(of: "reconcile") == 1 }

            let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
            told.assertForOverFulfill = false
            wallet.endReconcile()
            await fulfillment(of: [told], timeout: 5)
            try await waitUntil { PaykitAccountLoss.shared.isReconciled(since: 2) }
            offered = try await offers(host)
            XCTAssertEqual(offered, [true, true])

            let receives = wallet.receives
            wallet.endWait()
            try await waitUntil { wallet.receives > receives }
            XCTAssertEqual(wallet.count(of: "reconcile"), 1, "Once for each start of the account")
        }
    }

    /// Paykit can answer for good only once it knows what was paid under it.
    func testAnAllowanceFromBeforeTheLossIsAskedAboutOnlyOnceTheAccountIsReconciled() async throws {
        try isolateLoss()
        addTeardownBlock { PaykitWalletAllowances.shared.reset() }
        let wallet = walletSinceLoss(allowance: AllowanceView(
            record: Data([1]), counterparty: Data(repeating: 1, count: 32), role: .allower,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: .accepted, consented: true
        ))
        try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
            try await waitUntil { wallet.count(of: "reconcile") == 1 }
            let reads = wallet.allowanceReads
            wallet.endWait()
            try await waitUntil { wallet.allowanceReads > reads }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(wallet.count(of: "resume allowance"), 0)

            // The feed pauses after a read that failed.
            let receives = wallet.receives
            wallet.receiveError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
            wallet.endWait()
            try await waitUntil { wallet.receives > receives }

            wallet.endReconcile()
            try await waitUntil("at once") { wallet.count(of: "resume allowance") == 1 }
            XCTAssertTrue(PaykitAccountLoss.shared.isReconciled(since: 2))
        }
    }

    func testTheReconciliationSinceTheLossWaitsNoLongerThanAPaymentScreenIsOpen() async throws {
        try isolateLoss()
        PaykitStoreBackups.shared.isPayScreenOpen = true
        defer { PaykitStoreBackups.shared.isPayScreenOpen = false }
        let wallet = walletSinceLoss()
        wallet.holdsReconcile = false
        try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
            // The first wait ends at once, for the request.
            try await waitUntil { wallet.receives == 2 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(wallet.count(of: "reconcile"), 0)

            PaykitStoreBackups.shared.isPayScreenOpen = false
            try await waitUntil("at once") { PaykitAccountLoss.shared.isReconciled(since: 2) }
            XCTAssertEqual(wallet.receives, 2)
        }
    }

    func testNoRequestFromBeforeTheLossIsOfferedWhileRecordsAreStillUnlisted() async throws {
        try isolateLoss()
        let wallet = walletSinceLoss()
        wallet.recordsUnlisted = "records_unlisted"
        let host = requests(of: wallet)
        try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
            try await waitUntil { wallet.receives > 1 }
            let offered = try await offers(host)
            XCTAssertEqual(offered, [false, false])
            XCTAssertEqual(wallet.count(of: "reconcile"), 0, "It could miss a record")

            wallet.recordsUnlisted = nil
            try await waitUntil { wallet.count(of: "reconcile") == 1 }
            wallet.endReconcile()
            try await waitUntil { PaykitAccountLoss.shared.isReconciled(since: 2) }
        }
    }

    func testAWalletThatIsOpenedLaterReconcilesOnlyWhereItHasNotYet() async throws {
        try isolateLoss()
        let failing = walletSinceLoss()
        failing.reconcileError = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        try await whileTheFeedRuns(failing, isNodeRunning: { true }) {
            for reconciles in 1 ... 2 {
                try await waitUntil { failing.count(of: "reconcile") >= reconciles }
                let offered = try await offers(requests(of: failing))
                XCTAssertEqual(offered, [false, false], "It failed")
                failing.endWait()
            }
        }

        let next = walletSinceLoss()
        try await whileTheFeedRuns(next, isNodeRunning: { true }) {
            try await waitUntil { next.count(of: "reconcile") == 1 }
            let offered = try await offers(requests(of: next))
            XCTAssertEqual(offered, [false, false], "The app was opened again meanwhile")
            next.endReconcile()
            try await waitUntil { PaykitAccountLoss.shared.isReconciled(since: 2) }
        }

        let last = walletSinceLoss()
        try await whileTheFeedRuns(last, isNodeRunning: { true }) {
            await fulfillment(of: [last.noticesRead], timeout: 5)
            let offered = try await offers(requests(of: last))
            XCTAssertEqual(offered, [true, true])
            XCTAssertEqual(last.count(of: "reconcile"), 0, "Not at each start of the app")
        }
    }

    /// It is set up in the same store. What the removed one reconciled says nothing of what this one knows.
    func testAnAppThatReplacesARemovedOneReconcilesTheAccountItself() async throws {
        try isolateLoss()
        for (appId, reconciles) in [(Data([4]), 1), (Data([4]), 0), (Data([5]), 1)] {
            try installApp(appId)
            let wallet = walletSinceLoss()
            wallet.holdsReconcile = false
            try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
                try await waitUntil(appId.hex) { PaykitAccountLoss.shared.isReconciled(since: 2) }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(wallet.count(of: "reconcile"), reconciles, appId.hex)
            }
        }
    }

    /// A read that fails tells the lists nothing itself.
    func testARequestOnTheScreenIsOfferedNoMoreOnceTheAccountIsLostAgain() async throws {
        try isolateLoss()
        let wallet = walletSinceLoss()
        let model = await PaymentRequestsModel(host: requests(of: wallet), screenReads: PaykitScreenReads())
        let following = Task { await model.follow() }
        defer { following.cancel() }
        func waitUntilOffered(_ isOffered: Bool, line: UInt = #line) async throws {
            for _ in 0 ..< 300 {
                guard await model.incoming.map(\.isPayable) != [isOffered] else { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("offered: \(!isOffered)", line: line)
        }
        try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
            try await waitUntil { wallet.count(of: "reconcile") == 1 }
            wallet.endReconcile()
            try await waitUntilOffered(true)
            // Until the read that follows the reconciliation, and what comes after it, is over.
            try await Task.sleep(for: .milliseconds(500))

            wallet.receiveError = WalletError.Permanent(failure: PaykitFakeFailure(code: "dispatch_not_found"))
            wallet.endWait()
            try await waitUntil { PaykitAccountLoss.shared.state == .lost(nil) }

            try await waitUntilOffered(false)
        }
    }

    func testAReconciliationSaysNothingOfAnAccountThatStartedAgainMeanwhile() async throws {
        try isolateLoss()
        let wallet = walletSinceLoss()
        let host = requests(of: wallet)
        try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
            try await waitUntil { wallet.count(of: "reconcile") == 1 }
            wallet.generation = 3
            wallet.doubt = PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss(generation: 3)))
            let receives = wallet.receives
            wallet.endWait()
            try await waitUntil { wallet.receives > receives }

            wallet.endReconcile()
            try await waitUntil { wallet.count(of: "reconcile") == 2 }
            var offered = try await offers(host)
            XCTAssertEqual(offered, [false, false], "The first one was made before that")

            wallet.endReconcile()
            try await waitUntil { PaykitAccountLoss.shared.isReconciled(since: 3) }
            offered = try await offers(host)
            XCTAssertEqual(offered, [true, true])
        }
    }

    func testNothingIsReconciledAgainWherePaykitDidItOrTheAccountWasNeverLost() async throws {
        let report = WalletReconciliation(resolved: [], doubtful: [], payerSkipped: false)
        try isolateLoss()
        for (generation, finish, isOffered) in [(UInt64(1), nil, false), (2, report, true)] {
            let wallet = walletSinceLoss(generation: generation)
            wallet.reconciliations = [.done(report: finish)]
            try await whileTheFeedRuns(wallet, isNodeRunning: { true }) {
                await fulfillment(of: [wallet.noticesRead], timeout: 5)
                try await Task.sleep(for: .milliseconds(200))

                let offered = try await offers(requests(of: wallet))
                XCTAssertEqual(offered, [isOffered, isOffered], "\(generation)")
                XCTAssertEqual(wallet.count(of: "reconcile"), 0, "\(generation)")
            }
        }
    }

    /// The first read of the feed holds the wallet for seconds, and what the wallet has needs none.
    func testTheListsShowWhatTheWalletHasBeforeTheFirstReadOfTheFeed() async throws {
        let wallet = FeedWallet()
        wallet.release()
        wallet.holdsReads = true
        let payee = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        wallet.arrives(OneTimeRequest(
            id: RequestId(payee: payee, requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open,
            held: nil, manualOnly: true, divergent: false, receipt: nil
        ))
        let requests = PaykitWalletRequests(
            wallet: { wallet }, orders: PaykitMemorySentRequests(), journal: PaykitMethodJournal(store: PaykitMemoryJournalStore()),
            ledger: PaykitMemoryLedger(), plans: PaykitPaymentPlans(), effects: { nil }, walletBackup: memoryBackup(),
            openIdentity: { Self.owner }, awaitsFirstRead: { false }
        )
        let screenReads = PaykitScreenReads(limit: .seconds(30))
        let model = await PaymentRequestsModel(host: requests, screenReads: screenReads)
        let following = Task { await model.follow() }
        defer { following.cancel() }
        try await waitUntil { wallet.count(of: "requests") == 1 }
        let lifecycle = PaykitWalletLifecycle<NativeWallet>(operations: .init(
            open: { _ in wallet },
            close: { _ in },
            feed: { await PaykitWalletService.runFeed($0, attempt: $1, passes: PaykitSendPasses(screenReads: screenReads)) },
            removeStore: {},
            opened: { NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil) }
        ))

        await lifecycle.start()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(wallet.receives, 0, "The list still reads")
        wallet.releaseReads()
        try await waitUntil { wallet.receives > 0 }

        let listed = await model.incoming.map(\.status)
        XCTAssertEqual(listed, [.payable])
        await lifecycle.shutdown()
        PaykitStoreBackups.shared.closed()
    }

    func testBackInTheAppTheFeedIsReadBeforeTheListsButNotInAWalletOpenedAnew() async throws {
        let payee = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        for isBack in [true, false] {
            let wallet = FeedWallet()
            wallet.release()
            wallet.arrives(coffee(from: payee))
            let isOpen = OSAllocatedUnfairLock(initialState: true)
            let screenReads = PaykitScreenReads(limit: .seconds(30))
            let model = await PaymentRequestsModel(host: requests(of: { isOpen.withLock { $0 } ? wallet : nil }), screenReads: screenReads)
            let following = Task { await model.follow() }
            defer { following.cancel() }
            await model.load()
            let lifecycle = PaykitWalletLifecycle<NativeWallet>(operations: .init(
                open: { _ in wallet },
                close: { _ in },
                feed: { await PaykitWalletService.runFeed($0, attempt: $1, passes: PaykitSendPasses(screenReads: screenReads)) },
                removeStore: {},
                opened: { NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil) }
            ))
            await lifecycle.start()
            try await waitUntil { wallet.receives > 0 }

            if isBack {
                await lifecycle.pause()
            } else {
                await lifecycle.shutdown()
                isOpen.withLock { $0 = false }
                await eventually("the lists are empty") {
                    await model.load()
                    return await model.incoming.isEmpty
                }
                isOpen.withLock { $0 = true }
            }
            let reads = wallet.receives
            // Only the lists ask for these, and as for a wallet that was just opened no earlier answer is kept.
            (wallet.holdsReads, wallet.heldCall) = (true, "recurring requests")
            PaykitWalletReads.shared.expire()
            if isBack {
                await lifecycle.resume()
                try await waitUntil("the lists show what they had") { wallet.receives > reads }
            } else {
                await lifecycle.start()
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(wallet.receives, reads, "The lists show nothing yet")
            }

            wallet.releaseReads()
            try await waitUntil { wallet.receives > reads }
            await lifecycle.shutdown()
            PaykitStoreBackups.shared.closed()
        }
    }

    /// A wallet call goes on when the task that waits for it is cancelled.
    func testAWalletClosesAsFastWhileAFlushHangs() async throws {
        for hangs in [false, true] {
            let wallet = FeedWallet()
            wallet.holdsFlushes = hangs
            wallet.release()
            let lifecycle = PaykitWalletLifecycle<NativeWallet>(operations: .init(
                open: { _ in wallet },
                close: { _ in },
                feed: { await PaykitWalletService.runFeed($0, attempt: $1, passes: PaykitSendPasses(screenReads: PaykitScreenReads())) },
                removeStore: {}
            ))
            await lifecycle.start()
            try await waitUntil { wallet.flushCount == 1 }

            let start = ContinuousClock.now
            await lifecycle.shutdown()

            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), "hangs: \(hangs)")
            wallet.releaseFlushes()
            PaykitStoreBackups.shared.closed()
        }
    }

    /// The Homeserver may not answer them, nor a contact.
    func testNeitherAnAllowanceNorThePublicEndpointsHoldUpTheNextRead() async {
        let wallet = FeedWallet(allowance: AllowanceView(
            record: Data([1]), counterparty: Data(repeating: 1, count: 32), role: .allower,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: .accepted, consented: false
        ))
        let attempt = PaykitOpenAttempt()
        let feed = Task { await PaykitWalletService.runFeed(wallet, attempt: attempt) }
        await fulfillment(of: [wallet.allowanceResumes, wallet.noticesRead], timeout: 5)
        let read = expectation(forNotification: PaykitWalletService.feedReadNotification, object: nil)

        wallet.endWait()

        await fulfillment(of: [read], timeout: 5)
        attempt.end()
        feed.cancel()
        wallet.release()
        await feed.value
    }

    /// Whose wallet is open. An open one always has an identity.
    private static let owner = try? PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "09", count: 32))

    /// What the screens go by, with nothing of the app's own.
    private func requests(
        of wallet: FeedWallet, orders: PaykitMemorySentRequests = PaykitMemorySentRequests(), walletBackup: PaykitWalletBackupStore? = nil,
        identity: String? = PaykitWalletServiceTests.owner, awaitsFirstRead: @escaping @Sendable () throws -> Bool = { false },
        received: PaykitReceivedPayments = .live
    ) -> PaykitWalletRequests {
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore())
        let automaticPayments = PaykitAutomaticPayments(wallet: { nil }, file: automaticPaymentsFile(), journal: journal)
        return PaykitWalletRequests(
            wallet: { wallet }, orders: orders, journal: journal,
            ledger: PaykitMemoryLedger(), plans: PaykitPaymentPlans(), effects: { nil }, automaticPayments: { automaticPayments },
            reminders: { _ in }, destinationWallet: { wallet }, received: received, walletBackup: walletBackup ?? memoryBackup(),
            openIdentity: { identity }, shown: PaykitShownRequests(load: { _ in [] }, save: { _, _ in }), awaitsFirstRead: awaitsFirstRead,
            storeChanged: {}
        )
    }

    /// Those of whichever wallet is open.
    private func requests(of wallet: @escaping @Sendable () -> FeedWallet?) -> PaykitWalletRequests {
        PaykitWalletRequests(
            wallet: wallet, orders: PaykitMemorySentRequests(), journal: PaykitMethodJournal(store: PaykitMemoryJournalStore()),
            ledger: PaykitMemoryLedger(), plans: PaykitPaymentPlans(), effects: { nil }, walletBackup: memoryBackup(),
            openIdentity: { Self.owner }, awaitsFirstRead: { false }
        )
    }

    private func coffee(from payee: Data) -> OneTimeRequest {
        OneTimeRequest(
            id: RequestId(payee: payee, requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open,
            held: nil, manualOnly: true, divergent: false, receipt: nil
        )
    }

    private func memoryBackup() -> PaykitWalletBackupStore {
        let backup = OSAllocatedUnfairLock<Data?>(initialState: nil)
        return PaykitWalletBackupStore(load: { backup.withLock { $0 } }, save: { data in backup.withLock { $0 = data } })
    }

    // MARK: Received money

    /// The node tells what arrived only once it is built, seconds after a start.
    func testARequestAboveTheLimitIsTheUsersWhileReceivedMoneyIsStillLookedFor() async throws {
        let payee = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let wallet = FeedWallet(allowance: AllowanceView(
            record: Data([1]), counterparty: payee, role: .allower,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: .accepted, consented: true
        ))
        let told = OSAllocatedUnfairLock(initialState: [PaykitAllowanceEvent]())
        let automaticPayments = automaticPayments(of: wallet) { event in told.withLock { $0.append(event) } }
        // The Allowance pays, or asks the user, only from the second read that has it on.
        for _ in 0 ..< 2 {
            await automaticPayments.afterReceive(wallet, isReconciled: true, awaitingRead: automaticPayments.awaitingRead).value
        }
        wallet.arrives(OneTimeRequest(
            id: RequestId(payee: payee, requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: PaykitBitcoin.amount(sats: 6000), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil,
            createdAtMs: Date().addingTimeInterval(1).paykitMs, status: .open, held: nil, manualOnly: false, divergent: false, receipt: nil
        ))
        PaykitWalletReads.shared.expire()
        let look = HeldLook()
        let requests = requests(of: wallet, orders: PaykitMemorySentRequests([sentRequest()]), received: look.payments(nil))

        try await whileFollowing(wallet, requests, automaticPayments, look) { read in
            read()
            try await waitUntil { look.count == 1 }
            try await waitUntil("The user is asked") { told.withLock { !$0.isEmpty } }
        }

        XCTAssertEqual(told.withLock { $0 }, try [.limitReached(counterparty: PaykitWalletContacts.publicKey(payee), sats: 6000)])
        XCTAssertEqual(look.count, 1)
    }

    /// How a payment ended says whether its request is still to be paid.
    func testCoveredRequestsAreLookedAtAfterThePaymentsOutcomesAndTheOwnRequests() async throws {
        let wallet = FeedWallet()
        wallet.holdsOutcomes = true
        let look = HeldLook()
        look.end()
        let requests = requests(of: wallet, orders: PaykitMemorySentRequests([sentRequest()]), received: look.payments(nil))

        try await whileFollowing(wallet, requests, automaticPayments(of: wallet), look) { read in
            read()
            try await waitUntil { wallet.count(of: "payment outcomes") == 1 }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual([wallet.count(of: "activity"), wallet.allowanceReads, wallet.count(of: "requests"), look.count], [0, 0, 0, 0])

            wallet.releaseOutcomes()
            try await waitUntil { wallet.count(of: "requests") > 0 && look.count == 1 }
        }

        let calls = wallet.calls.withLock { $0 }
        let order = ["payment outcomes", "activity", "requests"].compactMap { calls.firstIndex(of: $0) }
        XCTAssertEqual(order.count, 3)
        XCTAssertEqual(order, order.sorted())
    }

    func testReadsWhileReceivedMoneyIsLookedForShareTheLookAndEachCancelsWhatWasPaidWithoutPaykit() async throws {
        let wallet = FeedWallet()
        wallet.cancelErrors = [WalletError.RetryLater(failure: PaykitFakeFailure(code: "not_now"))]
        let orders = PaykitMemorySentRequests([sentRequest()])
        let look = HeldLook()
        let requests = requests(of: wallet, orders: orders, received: look.payments(PaykitReceivedPayment(rail: .onchain, paidAtMs: 1)))

        try await whileFollowing(wallet, requests, automaticPayments(of: wallet), look) { read in
            read()
            try await waitUntil { look.count == 1 }
            read()
            try await waitUntil("The next read is followed meanwhile") { wallet.count(of: "payment outcomes") == 2 }
            XCTAssertEqual(wallet.count(of: "cancel request"), 0, "It isn't known yet what arrived")

            look.end()
            try await waitUntil { orders.saved.map(\.status) == [.cancelled] }
        }

        XCTAssertEqual(orders.saved.map { $0.shownStatus() }, [.paid])
        XCTAssertEqual(look.count, 1)
        XCTAssertEqual(wallet.count(of: "cancel request"), 2, "Once after each read, until Paykit takes it")
    }

    /// The node's calls go on when their task is cancelled, and the orders are the next wallet's once this one closed.
    func testAWalletThatClosesWaitsForTheLookForReceivedMoneyWhichThenChangesNothing() async throws {
        let wallet = FeedWallet()
        let sent = [sentRequest(), sentRequest()]
        let orders = PaykitMemorySentRequests(sent)
        let look = HeldLook()
        let requests = requests(of: wallet, orders: orders, received: look.payments(PaykitReceivedPayment(rail: .onchain, paidAtMs: 1)))
        let (isClosed, isWalletClosed) = (OSAllocatedUnfairLock(initialState: false), OSAllocatedUnfairLock(initialState: false))
        var closing: Task<Void, Never>?

        try await whileFollowing(wallet, requests, automaticPayments(of: wallet), look, onEnd: { isClosed.withLock { $0 = true } }) { read in
            read()
            try await waitUntil { look.count == 1 }
        } whileClosing: {
            closing = Task {
                await requests.walletClosed()
                isWalletClosed.withLock { $0 = true }
            }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(isClosed.withLock { $0 })
            XCTAssertFalse(isWalletClosed.withLock { $0 })
            XCTAssertEqual(look.count, 1)
        }
        await closing?.value

        XCTAssertEqual(orders.saved, sent, "The close was told to the look")
        var next = sentRequest()
        next.paidAtMs = 1
        try orders.save([next])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(orders.saved, [next])
        XCTAssertEqual(wallet.count(of: "cancel request"), 0)
    }

    /// Follows the reads that `check` makes until it is done, then closes. `look` ends only after `whileClosing`.
    private func whileFollowing(
        _ wallet: FeedWallet, _ requests: PaykitWalletRequests, _ automaticPayments: PaykitAutomaticPayments, _ look: HeldLook,
        onEnd: @escaping @Sendable () -> Void = {}, _ check: (_ read: () -> Void) async throws -> Void,
        whileClosing: () async throws -> Void = {}
    ) async throws {
        wallet.release()
        let (reads, continuation) = AsyncStream<PaykitWalletService.FeedRead>.makeStream()
        let following = Task {
            await PaykitWalletService.followReads(reads, of: wallet, requests: requests, automaticPayments: automaticPayments)
            onEnd()
        }
        func close() async throws {
            following.cancel()
            defer { look.end() }
            try await whileClosing()
        }
        let result: Result<Void, Error>
        do {
            try await check {
                continuation.yield(PaykitWalletService.FeedRead(
                    end: .complete, generation: 1, isReconciled: true, reconciliationVersion: automaticPayments.reconciliationVersion,
                    isWhole: true, wholeRead: nil, showsWhatWasDone: true, keepsBatches: false, gone: automaticPayments.goneAtMs,
                    awaitingRead: automaticPayments.awaitingRead
                ))
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        try await close()
        await following.value
        automaticPayments.stop()
        await automaticPayments.ended()
        try result.get()
    }

    private func sentRequest() -> PaykitSentRequest {
        var request = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: "bcrt1qrequest",
            requestHash: Data([1]), status: .requested, msgId: "m1"
        )
        request.record = Data([4])
        return request
    }

    private func automaticPayments(
        of wallet: FeedWallet, tell: @escaping @Sendable (PaykitAllowanceEvent) -> Void = { _ in }
    ) -> PaykitAutomaticPayments {
        PaykitAutomaticPayments(
            wallet: { wallet }, file: automaticPaymentsFile(), journal: PaykitMethodJournal(store: PaykitMemoryJournalStore()),
            isEnabled: { true }, isAppActive: { true }, isSignedIn: { true }, canPay: { _ in false }, isStoreLost: { false },
            isOwnKeyHeldBack: { false }, isListedDeleted: { _ in false }, wasReadToEnd: { _ in true }, pay: { _, _, _, _ in nil },
            tell: tell, sendQueued: {}, readFeed: {}, sleep: { _ in }
        )
    }

    private func automaticPaymentsFile() -> PaykitStateFile<PaykitAutomaticPaymentState> {
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString).json")
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: file.url) }
        return file
    }

    private func whileTheFeedRuns(
        _ wallet: FeedWallet, passes: PaykitSendPasses = PaykitSendPasses(screenReads: PaykitScreenReads()),
        resumes: PaykitPaymentResumes = PaykitPaymentResumes(), isNodeRunning: @escaping @Sendable () -> Bool = { false },
        isPaymentAwaited: @escaping @Sendable () -> Bool = { false }, _ check: () async throws -> Void
    ) async throws {
        wallet.release()
        let attempt = PaykitOpenAttempt()
        let feed = Task {
            await PaykitWalletService.runFeed(
                wallet, attempt: attempt, passes: passes, resumes: resumes, isNodeRunning: isNodeRunning, isPaymentAwaited: isPaymentAwaited
            )
        }
        let result: Result<Void, Error>
        do { result = try await .success(check()) } catch { result = .failure(error) }
        attempt.end()
        feed.cancel()
        await feed.value
        PaykitStoreBackups.shared.closed()
        try result.get()
    }

    private func waitUntil(_ name: String = "", _ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0 ..< 300 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), name, line: line)
    }

    /// What waits behind the event could cancel a request.
    func testAFeedReadShowsItsRequestsWhileAnAllowanceStillResumes() async {
        let wallet = FeedWallet(allowance: AllowanceView(
            record: Data([1]), counterparty: Data(repeating: 1, count: 32), role: .allower,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: .accepted, consented: false
        ))
        let attempt = PaykitOpenAttempt()
        let read = expectation(forNotification: PaykitWalletService.feedReadNotification, object: nil)

        let feed = Task { await PaykitWalletService.runFeed(wallet, attempt: attempt) }
        await fulfillment(of: [read, wallet.allowanceResumes], timeout: 5)

        attempt.end()
        feed.cancel()
        wallet.release()
        await feed.value
    }

    func testAutomaticPaymentsStartOnlyAfterAReadThatReachedTheEndOfTheFeed() async throws {
        // The feed reads the Allowances before a read and after it, and each pass once more.
        for (isStopped, reads) in [(false, 3), (true, 2)] {
            let wallet = FeedWallet(isStopped: isStopped, hasMore: isStopped)
            let attempt = PaykitOpenAttempt()
            // Also when it stopped, so what it brought is listed.
            let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)

            let feed = Task { await PaykitWalletService.runFeed(wallet, attempt: attempt) }
            await fulfillment(of: [told, wallet.noticesRead], timeout: 5)
            // The reads after the feed's and a pass run beside it.
            try await waitUntil("stopped: \(isStopped)") { wallet.allowanceReads >= reads }
            // Time for a pass that shouldn't start.
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertEqual(wallet.allowanceReads, reads, "stopped: \(isStopped)")
            attempt.end()
            feed.cancel()
            wallet.release()
            await feed.value
        }
    }

    func testTheFeedNotesWhetherAReadLeftMore() async {
        for (isStopped, hasMore, isGone, isBehind) in [
            (false, false, false, false), (true, false, false, true), (false, true, false, true), (true, false, true, true),
            (false, false, true, true),
        ] {
            let wallet = FeedWallet(isStopped: isStopped, hasMore: hasMore)
            wallet.isAccountGone = isGone
            let attempt = PaykitOpenAttempt()

            let feed = Task { await PaykitWalletService.runFeed(wallet, attempt: attempt) }
            await fulfillment(of: [wallet.noticesRead], timeout: 5)

            let noted = PaykitWalletRequests.shared.isBehind(wallet)
            XCTAssertEqual(noted, isBehind, "stopped: \(isStopped), more: \(hasMore), gone: \(isGone)")
            attempt.end()
            feed.cancel()
            wallet.release()
            await feed.value
        }
    }

    /// A payment being prepared looks at its review last.
    func testEveryReadOfTheFeedEndsTheReviewsOfItsCanceledRequests() async throws {
        let request = request(.cancelled)
        func review() -> PaykitReviewedRequest {
            PaykitWalletRequests.shared.review(PaykitIncomingRequest(request, payee: "pubkycontact"))
        }
        let (longFeed, unlisted, unhandled, alone) = (FeedWallet(hasMore: true), FeedWallet(), FeedWallet(), FeedWallet(hasMore: true))
        unlisted.recordsUnlisted = "busy"
        unhandled.eventsError = URLError(.notConnectedToInternet)
        let feeds: [(name: String, wallet: FeedWallet)] = [
            ("more to read", longFeed), ("a listing that failed", unlisted), ("what follows the read failed", unhandled),
        ]
        for feed in feeds {
            feed.wallet.arrives(request)
            let reviewed = review()
            try await whileTheFeedRuns(feed.wallet) {
                try await waitUntil(feed.name) { reviewed.refusal == .requestClosed }
            }
        }

        alone.arrives(request)
        let reviewed = review()
        _ = try await alone.catchUp()
        XCTAssertEqual(reviewed.refusal, .requestClosed, "a read outside the feed")
    }

    func testAReadOfTheFeedAsksForNoListWhileNothingIsBeingPaid() async throws {
        let wallet = FeedWallet(hasMore: true)

        try await whileTheFeedRuns(wallet) {
            try await waitUntil { wallet.receives > 2 }
        }

        for list in ["recurring requests", "blocked"] {
            XCTAssertEqual(wallet.count(of: list), 0, list)
        }
        // Only the look at what is stored before each read.
        XCTAssertLessThanOrEqual(wallet.count(of: "requests"), wallet.receives)
    }

    /// It can bring the cancellation of a request that is still open here.
    func testAWalletIsBehindWhileItsFeedIsBeingRead() async throws {
        for isFeed in [true, false] {
            let wallet = FeedWallet()
            wallet.holdsReceives = true
            let wholeReads = PaykitPaymentResumes.shared.wholeReads
            let read = Task {
                if isFeed {
                    await PaykitWalletService.runFeed(wallet, attempt: PaykitOpenAttempt())
                } else {
                    _ = try? await wallet.catchUp()
                }
            }
            try await waitUntil { wallet.receives == 1 }
            XCTAssertTrue(PaykitWalletRequests.shared.isBehind(wallet), "feed: \(isFeed)")

            wallet.release()
            try await waitUntil { !PaykitWalletRequests.shared.isBehind(wallet) }
            read.cancel()
            await read.value

            wallet.receiveError = URLError(.timedOut)
            _ = try? await wallet.catchUp()
            XCTAssertFalse(PaykitWalletRequests.shared.isBehind(wallet), "A read that failed is over too: \(isFeed)")
            XCTAssertEqual(PaykitPaymentResumes.shared.wholeReads - wholeReads, 1, "Paykit can tell more after each whole one: \(isFeed)")
        }
    }

    func testAcknowledgesOnlyThroughTheLeadingHandledEvents() {
        let handled = WalletEvent(id: Data([1]), owners: [], data: .account(event: .renewalSeen))
        let alsoHandled = WalletEvent(id: Data([2]), owners: [], data: .other)
        let unhandled = WalletEvent(id: Data([3]), owners: [], data: .account(event: .ownRecordConflict(updatedAtMs: 1)))
        let later = WalletEvent(id: Data([4]), owners: [], data: .other)

        XCTAssertEqual(PaykitWalletService.lastHandledId([handled, alsoHandled, unhandled, later]), Data([2]))
        XCTAssertNil(PaykitWalletService.lastHandledId([unhandled, handled]))
    }

    func testAnAlarmHoldsLaterEventsBackUntilItEnded() {
        func event(_ id: UInt8, _ event: AccountEvent) -> WalletEvent {
            WalletEvent(id: Data([id]), owners: [], data: .account(event: event))
        }
        let alarm = DispatchAlarm.rollback(reason: "chain")
        let raised = [event(1, .renewalSeen), event(2, .alarm(value: alarm)), event(3, .registeredElsewhere(n: 2, atMs: 1))]
        XCTAssertEqual(PaykitWalletService.lastHandledId(raised), Data([1]))

        let other = event(4, .alarmEnded(alarm: .equivocation(version: 3), generation: 2))
        XCTAssertEqual(PaykitWalletService.lastHandledId(raised + [other]), Data([1]), "The end of another one")

        XCTAssertEqual(PaykitWalletService.lastHandledId(raised + [event(4, .alarmEnded(alarm: alarm, generation: 2))]), Data([4]))
    }

    func testEventsForTheLogOnlyHoldNoLaterOnesBack() {
        let events: [AccountEvent] = [
            .listsUnverified(kept: 2, replies: 1, contributed: false, leftOut: .nothing),
            .listsDiffer(added: 3, unverifiedKeptPeers: 2, withdrawnCodes: 1),
            .registeredElsewhere(n: 2, atMs: nil),
            .recordBaseUnread(cause: .other),
        ]
        for event in events {
            let logged = WalletEvent(id: Data([1]), owners: [], data: .account(event: event))
            let later = WalletEvent(id: Data([2]), owners: [], data: .other)
            XCTAssertEqual(PaykitWalletService.lastHandledId([logged, later]), Data([2]), PaykitWalletService.eventName(logged.data))
        }
    }

    func testAStoppedFeedBacksOffEvenWithMoreEventsWaiting() {
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: true, more: true, recordsUnlisted: false), .backOff)
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: true, more: false, recordsUnlisted: false), .backOff)
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: false, more: true, recordsUnlisted: false), .readAgain)
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: false, more: false, recordsUnlisted: false), .waitForMore)
    }

    func testRecordsStillBeingListedAreReadAgainBeforeWaiting() {
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: false, more: false, recordsUnlisted: true), .readAgain)
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: true, more: false, recordsUnlisted: true), .backOff)
    }

    /// Also when the newer read came to its own late end by then.
    @MainActor
    func testTheLateEndOfAReadLeavesWhoAskedSinceToTheNewerOne() async {
        for isNewerOver in [false, true] {
            let reads = PaykitFeedReads()
            let ended = OSAllocatedUnfairLock(initialState: [String]())
            func wait(_ name: String) {
                let (end, _) = reads.nextEnd()
                Task {
                    for await _ in end {}
                    ended.withLock { $0.append(name) }
                }
            }
            reads.feedStarted()
            reads.begins()
            wait("asked during the first read")
            let first = reads.endsLater()
            reads.begins()
            wait("asked during the second read")
            var second = isNewerOver ? reads.endsLater() : nil

            reads.ended(late: first)

            XCTAssertTrue(reads.nextEnd().isUnderWay, "The second read goes on")
            await eventually("the first wait ends") { ended.withLock { $0 } == ["asked during the first read"] }

            second = second ?? reads.endsLater()
            reads.ended(late: second)

            XCTAssertFalse(reads.nextEnd().isUnderWay)
            await eventually("the second wait ends") { ended.withLock { $0.count } == 2 }
        }
    }

    func testAClosedFeedForgetsItsReadsAndAResetEndsItsWait() async throws {
        let reads = PaykitFeedReads()
        reads.opened(identity: "identity")
        reads.read()
        XCTAssertEqual(reads.lastReadIdentity, "identity")
        reads.closed()
        XCTAssertNil(reads.lastReadIdentity)
        reads.read()
        XCTAssertNil(reads.lastReadIdentity, "A closed wallet's feed reads under no identity")

        let waker = PaykitFeedWaker<Int>()
        let started = expectation(description: "wait started")
        let pending = Task {
            try await waker.wait {
                started.fulfill()
                try await Task.sleep(for: .seconds(3600))
                return 1
            }
        }
        await fulfillment(of: [started], timeout: 5)
        waker.reset()
        let ended = try await pending.value
        XCTAssertNil(ended, "A reset ends the wait in progress")
        let fresh = try await waker.wait { 2 }
        XCTAssertEqual(fresh, 2, "The next wait starts its own rather than joining the closed wallet's")

        waker.wake()
        waker.reset()
        let afterPendingWake = try await waker.wait { 3 }
        XCTAssertEqual(afterPendingWake, 3, "A reset clears a pending wake")
    }

    func testACancelledFeedEndsItsWait() async throws {
        let waker = PaykitFeedWaker<Int>()
        let started = expectation(description: "wait started")
        let pending = Task {
            try await waker.wait {
                started.fulfill()
                try? await Task.sleep(for: .seconds(3600))
                return 1
            }
        }
        await fulfillment(of: [started], timeout: 5)
        pending.cancel()
        let ended = try await pending.value
        XCTAssertNil(ended, "A cancel ends the wait though the wallet call ignores it")

        let fresh = PaykitFeedWaker<Int>()
        fresh.wake()
        let called = expectation(description: "the wallet call runs")
        called.isInverted = true
        let cancelledFirst = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fresh.wait {
                called.fulfill()
                return 2
            }
        }
        let early = try await cancelledFirst.value
        XCTAssertNil(early, "A task cancelled before it waits doesn't wait")
        await fulfillment(of: [called], timeout: 0.2)
        let woken = try await fresh.wait { 3 }
        XCTAssertNil(woken, "The cancelled wait left the pending wake for the next one")
    }

    func testAWakeEndsTheFeedsWaitOrItsNextOne() async throws {
        let waker = PaykitFeedWaker<Int>()
        let quiet = try await waker.wait { 1 }
        XCTAssertEqual(quiet, 1, "With no wake the wait's own result comes back")

        let started = expectation(description: "wait started")
        let (answer, answers) = AsyncStream.makeStream(of: Int.self)
        let pending = Task {
            try await waker.wait {
                started.fulfill()
                for await value in answer {
                    return value
                }
                return 0
            }
        }
        await fulfillment(of: [started], timeout: 5)
        waker.wake()
        let woken = try await pending.value
        XCTAssertNil(woken, "A wake ends a running wait")

        let joined = Task { try await waker.wait { 3 } }
        // Lets the next wait start while the ended one still runs.
        try await Task.sleep(for: .milliseconds(200))
        answers.yield(2)
        let joinedValue = try await joined.value
        XCTAssertEqual(joinedValue, 2, "The next wait joins the one still running rather than starting another")

        waker.wake()
        let early = try await waker.wait { 4 }
        XCTAssertNil(early, "A wake with no wait running ends the next one")
        let next = try await waker.wait { 5 }
        XCTAssertEqual(next, 5, "Only once")
    }

    func testAListingThatKeepsFailingIsReadLessOften() {
        var pauses = PaykitWalletService.ReadPauses()

        XCTAssertEqual(
            (0 ..< 7).map { _ in pauses.next() },
            [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30)]
        )

        pauses.reset()

        XCTAssertEqual(pauses.next(), .seconds(1))
    }

    func testOpeningClearsAStoreThatIsNotThisIdentitysLiveWallet() {
        typealias Reset = PaykitWalletService.StoreReset
        for identity in [pubkyA, ringPubkyA] {
            let marker = PaykitEnrollmentState(
                reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: identity,
                scopes: PaykitSdkEnrollmentSteps.scopes.recordKey
            )
            func reset(
                _ state: PaykitEnrollmentState?, _ identity: String = pubkyA, store: Bool = true, database: Bool = true, isSetAside: Bool = false
            ) -> Reset {
                PaykitWalletService.storeReset(
                    state: state, identity: identity, storeExists: store, databaseExists: database, isSetAside: isSetAside
                )
            }

            XCTAssertEqual(reset(marker), Reset())
            XCTAssertEqual(reset(nil), Reset(removeStore: true))
            XCTAssertEqual(reset(nil, store: false, database: false), Reset())
            XCTAssertEqual(reset(marker, pubkyB), Reset(removeStore: true, dropMarker: true))
            var legacy = marker
            legacy.identity = nil
            XCTAssertEqual(reset(legacy), Reset(removeStore: true, dropMarker: true))
            var payOnly = marker
            payOnly.scopes = WalletScopes(pay: true).recordKey
            XCTAssertEqual(reset(payOnly), Reset(removeStore: true, dropMarker: true, enrollsAnew: true))
            XCTAssertEqual(reset(payOnly, pubkyB), Reset(removeStore: true, dropMarker: true))
            var withoutScopes = marker
            withoutScopes.scopes = nil
            XCTAssertEqual(reset(withoutScopes), Reset(removeStore: true, dropMarker: true, enrollsAnew: true))
            var replacing = marker
            (replacing.appId, replacing.replaced) = (nil, .init(reference: Data([9]), appId: Data([4])))
            XCTAssertEqual(reset(replacing, database: false), Reset(), "The app that comes in the place of one whose store can't be read")
            XCTAssertEqual(reset(marker, database: false), Reset(removeStore: true, dropMarker: true))
            XCTAssertEqual(reset(marker, store: false, database: false), Reset(dropMarker: true))
            XCTAssertEqual(
                reset(marker, store: false, database: false, isSetAside: true), Reset(dropMarker: true, enrollsAnew: true),
                "Closed after its store was set aside for the next app"
            )
            XCTAssertEqual(reset(marker, pubkyB, store: false, database: false, isSetAside: true), Reset(dropMarker: true))
        }
    }

    /// The next app of the pubky goes on with what Bitkit keeps, and Ring still manages the pubky.
    func testAnEnrollmentWithOtherScopesKeepsWhatBitkitKeepsBesideTheStore() throws {
        try isolateKeychain(.paykitEnrollment, .paykitWalletBackup)
        try isolatePaykitStorage()
        let store = KeychainPaykitEnrollmentStateStore()
        for identity in [pubkyA, ringPubkyA] {
            for (isManagedByRing, change) in [
                (true, { $0.isSignedElsewhere = true }), (true, { $0.ringSession = "ring" }), (false, { _ in }),
            ] as [(Bool, (inout PaykitEnrollmentState) -> Void)] {
                var old = try PaykitEnrollmentState.fresh(identity: identity, scopes: WalletScopes(pay: true).recordKey)
                old.identity = identity
                old.appId = try PaykitEnrollmentState.secureRandom(16)
                change(&old)
                try store.save(old)
                let unfinished = try saveUnfinishedPayment()

                try clearNow()

                XCTAssertFalse(FileManager.default.fileExists(atPath: PaykitWalletStore.databaseUrl(in: Env.paykitStorage).path))
                // Closed before it enrolled, the next start clears nothing more.
                try clearNow()
                try assertNextApp(of: old, goesOnWith: unfinished, isManagedByRing: isManagedByRing, "\(identity)")
                try? FileManager.default.removeItem(at: Env.paykitStorage)
            }
        }
    }

    /// Bitkit was closed after the store of the app before moved, before the marker of the next one was saved.
    func testAStartFinishesWhatWasCutShortAfterTheStoreMoved() throws {
        try isolateKeychain(.paykitEnrollment, .paykitWalletBackup)
        try isolatePaykitStorage()
        let store = KeychainPaykitEnrollmentStateStore()
        let (scopes, payOnly) = (PaykitSdkEnrollmentSteps.scopes.recordKey, WalletScopes(pay: true).recordKey)
        for (name, scopes, next, isMovedBack) in [
            ("other scopes", payOnly, Env.paykitStorage, false),
            ("other scopes, with what goes on in place", payOnly, Env.paykitStorage, true),
            ("an app that ended", scopes, Env.paykitStorage, false),
            ("Ring's next approval", scopes, PaykitRingWallet.pendingStorage, false),
        ] {
            var old = try PaykitEnrollmentState.fresh(identity: ringPubkyA, scopes: scopes)
            old.identity = ringPubkyA
            old.appId = try PaykitEnrollmentState.secureRandom(16)
            old.ringSession = "ring"
            try store.save(old)
            let unfinished = try saveUnfinishedPayment()
            try PaykitRingRemoval.setStoreAside(of: old, for: (pubkyA, next))
            if !isMovedBack {
                try? FileManager.default.removeItem(at: Env.paykitStorage)
            }

            let isSetAside = PaykitRingRemoval.isSetAside(old)
            let restoresBackup = PaykitWalletService.restoresBackup(state: old, identity: pubkyA, databaseExists: false, isSetAside: isSetAside)
            XCTAssertFalse(restoresBackup, "\(name): the backup is of the app that ended")
            try clearNow()

            try assertNextApp(of: old, goesOnWith: unfinished, isManagedByRing: true, name)
            for directory in [Env.paykitStorage, PaykitRingWallet.pendingStorage] {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    func testRemovalsThatCouldntBeWrittenDownGoWithTheirStoreAndStayWithItsIdentity() throws {
        try isolateKeychain(.paykitEnrollment, .paykitWalletBackup)
        try isolatePaykitStorage()
        let automatic = PaykitAutomaticPayments.shared
        addTeardownBlock { automatic.forgetRemovals() }
        let contact = Data(repeating: 7, count: 32)
        for (identity, scopes, stays) in [
            (pubkyA, WalletScopes(pay: true).recordKey, true), (pubkyB, PaykitSdkEnrollmentSteps.scopes.recordKey, false),
        ] {
            var old = try PaykitEnrollmentState.fresh(identity: identity, scopes: scopes)
            old.appId = try PaykitEnrollmentState.secureRandom(16)
            try KeychainPaykitEnrollmentStateStore().save(old)
            _ = try saveUnfinishedPayment()
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: Env.paykitStorage.path)
            XCTAssertThrowsError(try automatic.noteGone(contact))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Env.paykitStorage.path)

            try clearNow()

            // Any change of the file notes what is still to be noted.
            automatic.noteEnd(of: Data([1]))
            let gone = try PaykitStateFile<PaykitAutomaticPaymentState>.live.load().goneAtMs?[contact.hex]
            XCTAssertEqual(gone != nil, stays, identity)
            try? FileManager.default.removeItem(at: Env.paykitStorage)
        }
    }

    func testARefusedEnrollmentEndsUnlessItGoesOnWithWhatAnAppBeforeItLeft() throws {
        try isolateKeychain(.paykitEnrollment, .paykitWalletBackup)
        try isolatePaykitStorage()
        let store = KeychainPaykitEnrollmentStateStore()
        let marker = try PaykitEnrollmentState.fresh(identity: pubkyA, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        try store.save(marker)
        let unfinished = try saveUnfinishedPayment()

        try PaykitWalletService.endRefusedEnrollment(marker, attempt: PaykitOpenAttempt())
        // It stays, and says itself that another installation signs.
        var kept = marker
        kept.isSignedElsewhere = true
        XCTAssertEqual(try store.load(), kept)
        XCTAssertEqual(try PaykitMethodJournalFile.live.load(), [unfinished])

        try FileManager.default.removeItem(at: PaykitMethodJournalFile.live.url)
        try PaykitWalletService.endRefusedEnrollment(kept, attempt: PaykitOpenAttempt())
        XCTAssertNil(try store.load())
        // The next opening looks for a backup, over an empty store.
        try clearNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: Env.paykitStorage.path))
    }

    /// Ring's next approval, or the end of this one, was kept since the opening read the marker.
    func testNothingIsClearedOnceTheMarkerIsAnotherOne() throws {
        try isolateKeychain(.paykitEnrollment, .paykitWalletBackup)
        try isolatePaykitStorage()
        let store = KeychainPaykitEnrollmentStateStore()
        var old = try PaykitEnrollmentState.fresh(identity: pubkyA, scopes: WalletScopes(pay: true).recordKey)
        old.appId = Data([4])
        var newer = old
        newer.removedAppId = old.appId
        try store.save(newer)
        _ = try saveUnfinishedPayment()

        XCTAssertThrowsError(try PaykitWalletService.clear(
            .init(removeStore: true, dropMarker: true, enrollsAnew: true), of: old, attempt: PaykitOpenAttempt()
        )) { XCTAssertTrue($0 is CancellationError) }

        XCTAssertEqual(try store.load(), newer)
        XCTAssertTrue(FileManager.default.fileExists(atPath: PaykitWalletStore.databaseUrl(in: Env.paykitStorage).path))
    }

    /// As the next opening for `pubkyA`.
    private func clearNow() throws {
        let state = try KeychainPaykitEnrollmentStateStore().load()
        let reset = PaykitWalletService.storeReset(
            state: state, identity: pubkyA, storeExists: FileManager.default.fileExists(atPath: Env.paykitStorage.path),
            databaseExists: FileManager.default.fileExists(atPath: PaykitWalletStore.databaseUrl(in: Env.paykitStorage).path),
            isSetAside: PaykitRingRemoval.isSetAside(state)
        )
        try PaykitWalletService.clear(reset, of: state, attempt: PaykitOpenAttempt())
    }

    /// A payment that wasn't finished, beside the wallet's database.
    private func saveUnfinishedPayment() throws -> PaykitMethodAttempt {
        var unfinished = PaykitMethodAttempt(
            attemptId: "unfinished", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1,
            state: .submitting
        )
        unfinished.paysFor = PaykitIncomingRequest.ID(request: RequestId(payee: Data([1]), requestHash: Data([0xAB]))).journalKey
        try PaykitMethodJournalFile.live.save([unfinished])
        try Data("old".utf8).write(to: PaykitWalletStore.databaseUrl(in: Env.paykitStorage))
        return unfinished
    }

    private func assertNextApp(
        of old: PaykitEnrollmentState, goesOnWith unfinished: PaykitMethodAttempt, isManagedByRing: Bool, _ name: String, line: UInt = #line
    ) throws {
        XCTAssertEqual(try PaykitMethodJournalFile.live.load(), [unfinished], name, line: line)
        XCTAssertEqual(PaykitPaymentChecks.live.all().map(\.requestHash), [Data([0xAB])], name, line: line)
        let next = try KeychainPaykitEnrollmentStateStore().load()
        XCTAssertNotNil(next, name, line: line)
        XCTAssertNotEqual(next?.reference, old.reference, name, line: line)
        XCTAssertNil(next?.appId, name, line: line)
        XCTAssertEqual(next?.identity, pubkyA, name, line: line)
        XCTAssertEqual(next?.scopes, PaykitSdkEnrollmentSteps.scopes.recordKey, name, line: line)
        XCTAssertEqual(next?.isManagedByRing, isManagedByRing, name, line: line)
    }

    func testTheBackupIsRestoredOnlyWhereTheIdentityHasNoWallet() {
        for identity in [pubkyA, ringPubkyA] {
            let marker = PaykitEnrollmentState(
                reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: identity,
                scopes: PaykitSdkEnrollmentSteps.scopes.recordKey
            )
            func restores(_ state: PaykitEnrollmentState?, _ identity: String = pubkyA, database: Bool = true, isSetAside: Bool = false) -> Bool {
                PaykitWalletService.restoresBackup(state: state, identity: identity, databaseExists: database, isSetAside: isSetAside)
            }

            XCTAssertTrue(restores(nil), "A new phone, or a restore cut short")
            XCTAssertTrue(restores(marker, pubkyB), "Another identity's wallet")
            XCTAssertTrue(restores(marker, database: false), "The store went missing")
            XCTAssertFalse(restores(marker, database: false, isSetAside: true), "Another app comes in its place")
            XCTAssertFalse(restores(marker))
            var underWay = marker
            underWay.appId = nil
            XCTAssertFalse(restores(underWay), "An enrollment under way goes on")
            var payOnly = marker
            payOnly.scopes = WalletScopes(pay: true).recordKey
            XCTAssertFalse(restores(payOnly, database: false), "The restored app would lack the scopes too")
        }
    }

    func testTheWalletOpensWithTheKeyBitkitHoldsOrTheOneRingShares() {
        let ring = (sourceApp: SharedPubkyKeychain.ringSourceApp, pubky: pubkyA)
        func key(adopted: (sourceApp: String, pubky: String)? = nil, stored: String? = nil, shared: String? = nil) -> String? {
            PaykitWalletService.heldSecretKeyHex(adopted: adopted, storedKey: { stored }, sharedKey: { sourceApp, pubky in
                XCTAssertEqual([sourceApp, pubky], [ring.sourceApp, ring.pubky])
                return shared
            })
        }

        XCTAssertEqual(key(stored: "key", shared: "shared"), "key")
        XCTAssertNil(key(), "No stored key")
        XCTAssertNil(key(stored: ""), "An empty stored key")
        XCTAssertEqual(key(adopted: ring, stored: "key", shared: "shared"), "shared", "Never the key of an identity held before the link")
        XCTAssertNil(key(adopted: ring, stored: "key"), "Ring no longer shares it")
    }

    func testAKeyThatCannotBeReadNowLeavesTheSignerToALaterOpening() throws {
        struct Locked: Error {}
        let ring = (sourceApp: SharedPubkyKeychain.ringSourceApp, pubky: pubkyA)

        XCTAssertEqual(try PaykitWalletService.signerKeyHex(adopted: nil, storedKey: { "key" }), "key")
        XCTAssertNil(try PaykitWalletService.signerKeyHex(adopted: ring, storedKey: { throw Locked() }), "Ring signs for it")
        XCTAssertThrowsError(try PaykitWalletService.signerKeyHex(adopted: nil, storedKey: { throw Locked() }))
        XCTAssertThrowsError(try PaykitWalletService.signerKeyHex(adopted: nil, storedKey: { nil }), "A sign-out removed it")
    }

    func testAKeyThatCannotBeReadNowIsNotOneThatIsMissing() throws {
        struct Locked: Error {}
        let ring = (sourceApp: SharedPubkyKeychain.ringSourceApp, pubky: pubkyA)

        XCTAssertNil(try PaykitWalletService.readSecretKeyHex(adopted: nil, storedKey: { nil }))
        XCTAssertNil(try PaykitWalletService.readSecretKeyHex(adopted: ring, sharedKey: { _, _ in nil }))
        XCTAssertThrowsError(try PaykitWalletService.readSecretKeyHex(adopted: nil, storedKey: { throw Locked() }))
        XCTAssertThrowsError(try PaykitWalletService.readSecretKeyHex(adopted: ring, sharedKey: { _, _ in throw Locked() }))
    }

    func testAWalletAwayInTheBackgroundKeepsItsIdentityButNoRead() {
        let reads = PaykitFeedReads()
        reads.opened(identity: "identity")
        reads.read()

        reads.away()

        XCTAssertEqual(reads.openIdentity, "identity", "What the user is about to confirm is still theirs")
        XCTAssertNil(reads.lastReadIdentity, "No request opens before the next read")
        reads.closed()
        XCTAssertNil(reads.openIdentity)
    }

    /// Its store has to be free, so nothing of the wallet may hold it.
    func testAWalletAwayInTheBackgroundKeepsNothingOfItsRestore() {
        final class Store: Sendable {}
        var store: Store? = Store()
        weak let held = store
        PaykitWalletService.unfinishedRestore.withLock { [store] finish in finish = { _ = store } }
        store = nil

        PaykitWalletService.operations.away()

        XCTAssertNil(held)
    }

    /// What is left of a restore holds the store, which a wipe deletes once the wallet closed.
    /// Also when it opens again at once, as after "Use This Phone": what it listed before may be over since.
    func testTheListsLoadAgainOnceAWalletClosed() async {
        let told = [PaykitWalletRequests.changedNotification, PaykitWalletAllowances.changedNotification].map {
            expectation(forNotification: $0, object: nil)
        }

        PaykitWalletService.operations.feedEnded()

        await fulfillment(of: told, timeout: 5)
    }

    func testAClosedWalletKeepsNothingOfItsRestore() {
        final class Store: Sendable {}
        var store: Store? = Store()
        weak let held = store
        PaykitWalletService.unfinishedRestore.withLock { [store] finish in finish = { _ = store } }
        store = nil
        XCTAssertNotNil(held)

        PaykitWalletService.operations.feedEnded()

        XCTAssertNil(held)
    }

    func testAfterAnUpgradeFrom32TheWalletOpensForAnIdentityLinkedFromRing() {
        snapshotAppDefaults("adoptedPubkySourceApp", "adoptedPubkyPubky")
        // As 3.2 stores the link.
        let pubky = "pubky" + String(repeating: "y", count: 52)
        UserDefaults.standard.set("app.pubkyring", forKey: "adoptedPubkySourceApp")
        UserDefaults.standard.set(pubky, forKey: "adoptedPubkyPubky")

        let key = PaykitWalletService.heldSecretKeyHex(sharedKey: { $0 == "app.pubkyring" && $1 == pubky ? "shared" : nil })

        XCTAssertEqual(key, "shared")
    }

    func testOnlyAnotherInstallationSigningMeansTheIdentityIsManagedElsewhere() {
        for failure in [WalletError.NotSigner, WalletError.SignerRestoreRequired] {
            XCTAssertTrue(PaykitWalletService.isManagedElsewhere(failure))
        }
        let others: [Error?] = [
            nil, WalletError.EnrollmentConflict, WalletError.ApprovalRefused, WalletError.RuntimeUnavailable,
            WalletError.Storage(failure: .InUse), PaykitSignerRestoreUsed(), PubkyServiceError.identityChanged, CancellationError(),
        ]
        for failure in others {
            XCTAssertFalse(PaykitWalletService.isManagedElsewhere(failure), "\(String(describing: failure)) says nothing about the signer")
        }
    }

    func testAHomeserverDeleteSucceedsOnlyOnceTheFileIsGone() async {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        func delete(failing failure: Error, remaining: @escaping () throws -> Data?) async -> HomeserverError? {
            let homeserver = PaykitHomeserver(
                sessionSecret: { _ in "secret" },
                deleteOwnFile: { _, _ in throw failure },
                getOwnFile: { _, _, _ in try remaining() }
            )
            do {
                try await homeserver.delete(identity: identity, path: "/pub/paykit/file")
                return nil
            } catch {
                return error as? HomeserverError ?? .Unavailable
            }
        }
        let notFound = PubkyError.FetchFailed(reason: "404")

        let gone = await delete(failing: notFound) { nil }
        XCTAssertNil(gone, "A file that isn't there was deleted")
        let stillThere = await delete(failing: notFound) { Data("x".utf8) }
        XCTAssertEqual(stillThere, .Timeout, "A file still there failed to delete")
        let unreadable = await delete(failing: notFound) { throw PubkyError.Transport(reason: "") }
        XCTAssertEqual(unreadable, .Timeout, "A file that can't be read may still be there")
        for (refusal, expected) in Self.refusals {
            let refused = await delete(failing: refusal) { nil }
            XCTAssertEqual(refused, expected, "A refusal is the answer even with the file gone: \(refusal)")
        }
        let cancelled = await delete(failing: CancellationError()) { nil }
        XCTAssertEqual(cancelled, .Timeout, "A cancelled delete is not a success")
    }

    func testAHomeserverReadOfTheSignedInIdentityGoesThroughItsSession() async throws {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        func read(_ result: @escaping () throws -> Data?) -> PaykitHomeserver {
            PaykitHomeserver(sessionSecret: { _ in "secret" }, getOwnFile: { secret, path, timeoutMs in
                XCTAssertEqual(secret, "secret")
                XCTAssertEqual(path, "/pub/paykit/file")
                XCTAssertEqual(timeoutMs.map { (1 ... 10000).contains($0) }, true)
                return try result()
            })
        }

        let found = try await read { Data("x".utf8) }.get(identity: identity, path: "/pub/paykit/file", limitMs: 10000)
        XCTAssertEqual(found, Data("x".utf8))
        let missing = try await read { nil }.get(identity: identity, path: "/pub/paykit/file", limitMs: 10000)
        XCTAssertNil(missing)
        do {
            _ = try await read { throw PubkyError.Transport(reason: "") }.get(identity: identity, path: "/pub/paykit/file", limitMs: 10000)
            XCTFail("A read that could not reach the homeserver returned")
        } catch {
            XCTAssertEqual(error as? HomeserverError, .Unavailable)
        }
    }

    /// As bitkit-core tells that the user's approval doesn't cover a path, and that the session has to be opened again.
    private static let refusals: [(PubkyError, HomeserverError)] = [
        (.Identity(reason: "Pubky session rejected (HTTP 403)"), .Refused),
        (.Identity(reason: "Pubky session rejected (HTTP 401)"), .Unavailable),
        (.Identity(reason: "renew Pubky grant session (HTTP 403)"), .Unavailable),
        (.AuthFailed(reason: "restore Pubky session (HTTP 401)"), .Unavailable),
    ]

    func testAPublicFileOfTheSignedInIdentityIsReadPubliclyOnceItsSessionIsRefused() async throws {
        for (refusal, _) in Self.refusals {
            let read = await readOwnFile("/pub/pubky-dispatch/v1/identity.json", failing: refusal)

            XCTAssertEqual(try read.result.get(), Data("public".utf8), "\(refusal)")
            XCTAssertEqual(read.publicReads, ["pubky://\(read.publicKey)/pub/pubky-dispatch/v1/identity.json"], "\(refusal)")
        }
    }

    /// Paykit asks again after all but a path that the user's approval doesn't cover.
    func testAPrivateFileIsNeverReadPublicly() async {
        for (refusal, expected) in Self.refusals {
            let read = await readOwnFile("/priv/paykit/file", failing: refusal)

            XCTAssertEqual(read.failure, expected, "\(refusal)")
            XCTAssertEqual(read.publicReads, [], "\(refusal)")
        }
    }

    func testOnlyARefusedSessionMakesAPublicFileOfTheSignedInIdentityReadPublicly() async {
        let failures: [(Error, HomeserverError)] = [
            (PubkyError.Transport(reason: ""), .Unavailable),
            (PubkyError.Transport(reason: "Pubky read exceeded its time limit of 10000 ms"), .Timeout),
            (PubkyError.FetchFailed(reason: "HTTP 500"), .Unavailable),
            (PubkyError.InvalidInput(reason: "bad path"), .Unavailable),
            (CancellationError(), .Unavailable),
        ]
        for (failure, expected) in failures {
            let read = await readOwnFile("/pub/paykit/file", failing: failure)

            XCTAssertEqual(read.failure, expected, "\(failure)")
            XCTAssertEqual(read.publicReads, [], "\(failure)")
        }
    }

    /// Paykit gives up a read after the limit it gave, whatever that read was asked for with.
    func testAllReadsForOneFileShareTheLimitOfTheCall() async throws {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        for (tookMs, publicLimitMs) in [(3000, 5000), (8000, 1), (9000, 1)] as [(Int64, UInt64)] {
            let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
            let limits = OSAllocatedUnfairLock(initialState: [UInt64?]())
            let homeserver = PaykitHomeserver(
                sessionSecret: { _ in "secret" },
                getOwnFile: { _, _, timeoutMs in
                    limits.withLock { $0.append(timeoutMs) }
                    clock.withLock { $0 += .milliseconds(tookMs) }
                    throw PubkyError.AuthFailed(reason: "restore Pubky session (HTTP 401)")
                },
                getPublicFile: { _, timeoutMs in
                    limits.withLock { $0.append(timeoutMs) }
                    return nil
                },
                now: { clock.withLock { $0 } }
            )

            _ = try await homeserver.get(identity: identity, path: "/pub/paykit/file", limitMs: 8000)

            XCTAssertEqual(limits.withLock { $0 }, [8000, publicLimitMs], "\(tookMs)")
        }
    }

    func testAReadWaitsNoLongerThanItsLimitForASessionThatIsBeingRestored() async {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let homeserver = PaykitHomeserver(
            sessionSecret: { _ in nil },
            restoredSessionSecret: { _ in
                try? await Task.sleep(for: .seconds(5))
                return "secret"
            },
            getOwnFile: { _, _, _ in Data() }
        )
        let started = ContinuousClock.now

        do {
            _ = try await homeserver.get(identity: identity, path: "/priv/paykit/file", limitMs: 200)
            XCTFail("The session came after the limit")
        } catch {
            XCTAssertEqual(error as? HomeserverError, .Timeout)
        }

        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
    }

    /// The wait for a session that is being restored counts, as in a read of a file.
    func testAListAndTheSessionCheckHaveWhatTheWaitForTheSessionLeft() async throws {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let limits = OSAllocatedUnfairLock(initialState: [UInt64]())
        let homeserver = PaykitHomeserver(
            sessionSecret: { _ in nil },
            restoredSessionSecret: { _ in
                clock.withLock { $0 += .milliseconds(3000) }
                return "secret"
            },
            listOwnFiles: { _, _, timeoutMs in
                limits.withLock { $0.append(timeoutMs) }
                return []
            },
            isSessionCurrent: { _, timeoutMs in
                limits.withLock { $0.append(timeoutMs) }
                return true
            },
            now: { clock.withLock { $0 } }
        )

        _ = try await homeserver.list(identity: identity, folder: "/priv/paykit/")
        _ = try await homeserver.sessionIsCurrent(identity: identity)

        XCTAssertEqual(limits.withLock { $0 }, [5000, 5000])
    }

    private struct OwnFileRead {
        let publicKey: String
        let result: Result<Data?, Error>
        let publicReads: [String]

        var failure: HomeserverError? {
            guard case let .failure(error) = result else { return nil }
            return error as? HomeserverError
        }
    }

    /// Reads a file of the signed-in identity whose session answers `failure`, with a public copy there.
    private func readOwnFile(_ path: String, failing failure: Error) async -> OwnFileRead {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let publicReads = OSAllocatedUnfairLock(initialState: [String]())
        let homeserver = PaykitHomeserver(
            sessionSecret: { _ in "secret" },
            getOwnFile: { _, _, _ in throw failure },
            getPublicFile: { uri, _ in
                publicReads.withLock { $0.append(uri) }
                return Data("public".utf8)
            }
        )
        let result: Result<Data?, Error>
        do {
            result = try await .success(homeserver.get(identity: identity, path: path, limitMs: 10000))
        } catch {
            result = .failure(error)
        }
        return OwnFileRead(
            publicKey: (try? pubkyPublicKeyFromBytes(bytes: identity)) ?? "", result: result, publicReads: publicReads.withLock { $0 }
        )
    }

    func testAFolderIsListedThroughTheSession() async throws {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        for names in [["a.json", "b.json"], []] {
            let homeserver = PaykitHomeserver(sessionSecret: { _ in "secret" }, listOwnFiles: { secret, folder, _ in
                XCTAssertEqual(secret, "secret")
                XCTAssertEqual(folder, "/priv/paykit/")
                return names
            })

            let listed = try await homeserver.list(identity: identity, folder: "/priv/paykit/")

            XCTAssertEqual(listed, names)
        }
    }

    /// From a shorter list Paykit would take it that a payment was never moved there. bitkit-core gives up a page that is too large, too
    /// many names and too many pages.
    func testAFolderThatCantBeListedToItsEndIsNoList() async {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let failures: [(Error, HomeserverError)] = Self.refusals.map { ($0, $1) } + [
            (PubkyError.InvalidInput(reason: "list Pubky directory: response exceeds 4096000 bytes"), .Unavailable),
            (PubkyError.InvalidInput(reason: "list Pubky directory: names exceeded 67108864 bytes"), .Unavailable),
            (PubkyError.InvalidInput(reason: "list Pubky directory: listing exceeded 1000 pages"), .Unavailable),
            (PubkyError.Transport(reason: "Pubky read exceeded its time limit of 8000 ms"), .Unavailable),
            (PubkyError.FetchFailed(reason: "list Pubky directory (HTTP 500)"), .Unavailable),
            (CancellationError(), .Unavailable),
        ]
        for (failure, expected) in failures {
            let homeserver = PaykitHomeserver(sessionSecret: { _ in "secret" }, listOwnFiles: { _, _, _ in throw failure })
            do {
                let listed = try await homeserver.list(identity: identity, folder: "/priv/paykit/")
                XCTFail("\(failure) listed \(listed)")
            } catch {
                XCTAssertEqual(error as? HomeserverError, expected, "\(failure)")
            }
        }
    }

    func testWhetherTheSessionIsAtTheIdentitysHomeserverIsNeverGuessed() async throws {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        for answer in [true, false] {
            let homeserver = PaykitHomeserver(sessionSecret: { _ in "secret" }, isSessionCurrent: { secret, _ in
                XCTAssertEqual(secret, "secret")
                return answer
            })

            let isCurrent = try await homeserver.sessionIsCurrent(identity: identity)

            XCTAssertEqual(isCurrent, answer)
        }
        let failures: [Error] = Self.refusals.map(\.0) + [
            PubkyError.Identity(reason: "a cookie session names no homeserver"), PubkyError.Transport(reason: ""), CancellationError(),
        ]
        for failure in failures {
            let homeserver = PaykitHomeserver(sessionSecret: { _ in "secret" }, isSessionCurrent: { _, _ in throw failure })
            do {
                let isCurrent = try await homeserver.sessionIsCurrent(identity: identity)
                XCTFail("\(failure) answered \(isCurrent)")
            } catch {
                XCTAssertEqual(error as? HomeserverError, .Unavailable, "\(failure)")
            }
        }
    }

    /// A session still being restored holds up what only it can do, never what anyone can read.
    func testOnlyWhatNeedsTheSessionWaitsForARestoredOne() async throws {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let deleted = OSAllocatedUnfairLock(initialState: [String]())
        func homeserver(restored secret: String?) -> PaykitHomeserver {
            PaykitHomeserver(
                sessionSecret: { _ in nil },
                restoredSessionSecret: { _ in
                    asked.withLock { $0 += 1 }
                    return secret
                },
                deleteOwnFile: { secret, path in deleted.withLock { $0.append("\(secret) \(path)") } },
                getOwnFile: { secret, _, _ in Data(secret.utf8) },
                getPublicFile: { _, _ in Data("public".utf8) }
            )
        }

        let open = try await homeserver(restored: "secret").get(identity: identity, path: "/pub/file", limitMs: 10000)
        XCTAssertEqual(open, Data("public".utf8))
        XCTAssertEqual(asked.withLock { $0 }, 0)
        let own = try await homeserver(restored: "secret").get(identity: identity, path: "/priv/file", limitMs: 10000)
        XCTAssertEqual(own, Data("secret".utf8))
        try await homeserver(restored: "secret").delete(identity: identity, path: "/pub/file")
        XCTAssertEqual(deleted.withLock { $0 }, ["secret /pub/file"])

        for call in [
            { _ = try await homeserver(restored: nil).get(identity: identity, path: "/priv/file", limitMs: 10000) },
            { try await homeserver(restored: nil).put(identity: identity, path: "/pub/file", bytes: Data()) },
            { try await homeserver(restored: nil).delete(identity: identity, path: "/pub/file") },
            { _ = try await homeserver(restored: nil).list(identity: identity, folder: "/pub/folder/") },
            { _ = try await homeserver(restored: nil).sessionIsCurrent(identity: identity) },
        ] {
            do {
                try await call()
                XCTFail("It has no session")
            } catch let error as HomeserverError {
                XCTAssertEqual(error, .Unavailable)
            }
        }
    }

    func testHomeserverWritesThatMayHaveAppliedAreTimeouts() {
        guard case .Timeout = PaykitHomeserver.writeError(PubkyError.Transport(reason: "")) else { return XCTFail("Transport write") }
        guard case .Timeout = PaykitHomeserver.writeError(CancellationError()) else { return XCTFail("unexpected write error") }
        for (refusal, expected) in Self.refusals {
            XCTAssertEqual(PaykitHomeserver.writeError(refusal), expected, "\(refusal)")
        }
        guard case .Unavailable = PaykitHomeserver.readError(PubkyError.Transport(reason: "")) else { return XCTFail("Transport read") }
        let overLimit = PubkyError.InvalidInput(reason: "fetch Pubky file: response exceeds 5242880 bytes")
        guard case .TooLarge = PaykitHomeserver.readError(overLimit) else { return XCTFail("over-limit read") }
    }
}

/// A wallet with no Rust object behind it, for what a wipe asks of it before it closes.
private final class ResetWallet: NativeWallet, @unchecked Sendable {
    private let made = OSAllocatedUnfairLock(initialState: [String]())
    private let released = AsyncStream<Void>.makeStream()
    private let pause: WalletPause?
    private let isSilent: Bool
    private let waitError: Error?
    private let holdsWithdrawals: Bool
    private let holdsEndpoints: Bool
    private let withdrawalError: Error?
    /// The withdrawal, from 1, that is the first to end with it.
    private let failsFromWithdrawal: Int
    private let flushError: WalletError?
    private let flushTime: Duration
    private let holdsFlushesFrom: Int?
    private let endpointsError: WalletError?
    private let readError: WalletError?
    /// How long a withdrawal and the sending of all take.
    private let callTime: Duration

    var calls: [String] {
        made.withLock { $0 }
    }

    init(
        pause: WalletPause? = nil, isSilent: Bool = false, waitError: Error? = nil, holdsWithdrawals: Bool = false,
        holdsEndpoints: Bool = false, withdrawalError: Error? = nil, failsFromWithdrawal: Int = 1, flushError: WalletError? = nil,
        endpointsError: WalletError? = nil, readError: WalletError? = nil, callTime: Duration = .zero, flushTime: Duration = .zero,
        holdsFlushesFrom: Int? = nil
    ) {
        self.pause = pause
        self.isSilent = isSilent
        self.waitError = waitError
        self.holdsWithdrawals = holdsWithdrawals
        self.holdsEndpoints = holdsEndpoints
        self.withdrawalError = withdrawalError
        self.failsFromWithdrawal = failsFromWithdrawal
        self.flushError = flushError
        self.endpointsError = endpointsError
        self.readError = readError
        self.callTime = callTime
        self.flushTime = flushTime
        self.holdsFlushesFrom = holdsFlushesFrom
        super.init(noPointer: NoPointer())
    }

    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("fakes have no pointer")
    }

    private func note(_ call: String) {
        made.withLock { $0.append(call) }
    }

    func withdrawEndpoints() async -> Bool {
        note("endpoints")
        if holdsEndpoints {
            try? await waitForRelease()
        }
        return true
    }

    override func setPublicEndpoints(endpoints _: [PublicEndpoint], expiresAtMs _: UInt64?) async throws -> PublicationState {
        note("endpoints")
        if let endpointsError {
            throw endpointsError
        }
        return .published
    }

    override func receive() async throws -> WalletReceiveReport {
        note("read")
        throw readError ?? .Closed
    }

    override func requests() async throws -> OneTimeRequestList {
        throw WalletError.Closed
    }

    override func appId() async throws -> Data {
        throw WalletError.Closed
    }

    override func allowList() async throws -> AllowList {
        AllowList(peers: [], deny: [], flagged: [], inviteCodes: [])
    }

    /// The calls without an answer fail.
    func release() {
        released.continuation.finish()
    }

    /// Paykit's calls go on for a caller that was cancelled.
    private func waitForRelease() async throws {
        await Task { [released] in for await _ in released.stream {} }.value
        throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport_no_answer"))
    }

    override func paused() async throws -> WalletPause? {
        note("paused")
        return pause
    }

    override func feedWait(seconds _: UInt32) async throws -> FeedWake {
        note("wait")
        if isSilent {
            try await waitForRelease()
        }
        if let waitError {
            throw waitError
        }
        // Also without a connection, and of a wallet just opened.
        return .readNow
    }

    override func withdrawListFrom(recipient _: Data) async throws {
        note("withdraw")
        try await Task.sleep(for: callTime)
        if holdsWithdrawals {
            try await waitForRelease()
        }
        if let withdrawalError, calls.count(where: { $0 == "withdraw" }) >= failsFromWithdrawal {
            throw withdrawalError
        }
    }

    /// The withdrawals come in one call for several, which goes as a single one does.
    override func queueLists(calls: [ListCall]) async throws -> [ListAnswer] {
        try await withdrawListFrom(recipient: Data())
        return calls.map { _ in ListAnswer(recipient: Data(), msgId: nil, error: nil) }
    }

    override func flush() async throws {
        note("flush")
        try await Task.sleep(for: callTime)
        if let holdsFlushesFrom, calls.count(where: { $0 == "flush" }) >= holdsFlushesFrom {
            try await waitForRelease()
        }
        try await Task.sleep(for: flushTime)
        if let flushError {
            throw flushError
        }
    }

    override func unregisterPush() async throws {
        note("push")
    }
}

/// A look for received money that lasts until `end`, as while the node is built. Like the node, it hears of a cancel only then.
private final class HeldLook: Sendable {
    private let asked = OSAllocatedUnfairLock(initialState: 0)
    private let ends = AsyncStream<Void>.makeStream()

    /// How many requests it was asked about.
    var count: Int {
        asked.withLock { $0 }
    }

    func end() {
        ends.continuation.finish()
    }

    func payments(_ payment: PaykitReceivedPayment?) -> PaykitReceivedPayments {
        PaykitReceivedPayments { [asked, ends] _ in
            asked.withLock { $0 += 1 }
            await Task { for await _ in ends.stream {} }.value
            try Task.checkCancellation()
            return payment
        }
    }
}

/// A wallet with no Rust object behind it, whose feed holds nothing new. The notices, which the public endpoints read
/// first, come only once released.
private final class FeedWallet: NativeWallet, @unchecked Sendable {
    /// Whether another phone took over, and what the read of the feed that finds it out ends with.
    var pause: WalletPause?
    /// Whether that is told only once released.
    var holdsPause = false
    /// Whether a read of the feed ends only once released.
    var holdsReceives = false
    /// What a read of the feed waits for the end of, if anything.
    var receiveEnds: AsyncStream<Void>?
    var receiveError: Error?
    /// Why a read of the feed couldn't list its records.
    var recordsUnlisted: String?
    /// Whether records of others still wait for a key.
    var scopeKeysAwaited = false
    var isAccountGone = false
    /// What the read of the events that follows ends with.
    var eventsError: Error?
    /// What each read of the feed brings.
    var feed: [WalletEvent] = []
    /// Whether another call holds the wallet from its first read of the feed on until released.
    var isHeld = false
    /// The reads of the feed, from 1, that leave a message in it waiting.
    var deferringReads: Set<Int> = []
    /// The read of the feed, from 1, that is handled only from `endHeldRead` on.
    var heldRead: Int?
    private(set) var isReadHeld = false
    private let heldReadEnds = AsyncStream<Void>.makeStream()
    /// Whether a message waits, which the next read of the feed judges.
    var hasUnjudgedMessage = false
    var events: [WalletEvent] = []
    private(set) var acknowledged: [Data] = []
    private(set) var receives = 0

    let noticesRead: XCTestExpectation = {
        let expectation = XCTestExpectation(description: "The endpoints are being brought up to date")
        expectation.assertForOverFulfill = false
        return expectation
    }()

    let allowanceResumes = XCTestExpectation(description: "The Allowance resumes, which ends only with the release")

    /// Whether each flush lasts until `releaseFlushes`.
    var holdsFlushes = false
    /// Whether what the screens read waits for `releaseReads`.
    var holdsReads = false
    /// The only one of them that waits, if anything.
    var heldCall: String?
    let calls = OSAllocatedUnfairLock(initialState: [String]())

    /// The reads of the feed and the passes, in the order they came.
    var feedCalls: [String] {
        calls.withLock { $0.filter { ["receive", "flush"].contains($0) } }
    }

    private let news = OSAllocatedUnfairLock<UInt64>(initialState: 1)
    private let listed = OSAllocatedUnfairLock(initialState: [OneTimeRequest]())
    /// How many older payments it has still to load.
    let notLoaded = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let flushEnds = AsyncStream<Void>.makeStream()
    private let readEnds = AsyncStream<Void>.makeStream()
    private let released = AsyncStream<Void>.makeStream()
    private let flushes = OSAllocatedUnfairLock(initialState: 0)
    private let listings = OSAllocatedUnfairLock(initialState: 0)
    var isStopped: Bool
    var generation: UInt64 = 1
    /// What the wallet knows of an account its server lost.
    var loss: AccountLoss?
    var hasMore: Bool
    /// After how many reads of the feed the connection is gone.
    var readsUntilCutOff: Int?
    private let flushError: Error?
    private let allowance: AllowanceView?

    var flushCount: Int {
        flushes.withLock { $0 }
    }

    /// How often the Allowances were read.
    var allowanceReads: Int {
        listings.withLock { $0 }
    }

    init(isStopped: Bool = false, hasMore: Bool = false, flushError: Error? = nil, allowance: AllowanceView? = nil) {
        self.isStopped = isStopped
        self.hasMore = hasMore
        self.flushError = flushError
        self.allowance = allowance
        super.init(noPointer: NoPointer())
    }

    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("fakes have no pointer")
    }

    func release() {
        released.continuation.finish()
    }

    override func paused() async throws -> WalletPause? {
        if holdsPause {
            await waitForRelease()
        }
        if heldRead == receives {
            heldRead = nil
            isReadHeld = true
            for await _ in heldReadEnds.stream {
                break
            }
        }
        return pause
    }

    override func acknowledgeEvents(through: Data) async throws {
        acknowledged.append(through)
    }

    private static let deferred = WalletEvent(
        id: nil, owners: [], data: .inbox(event: .protocolDeferred(seq: 1, storedId: nil, protocol: "paykit", reason: "allowance"))
    )

    override func receive() async throws -> WalletReceiveReport {
        receives += 1
        hasUnjudgedMessage = false
        calls.withLock { $0.append("receive") }
        if holdsReceives {
            await waitForRelease()
        }
        if let receiveEnds {
            for await _ in receiveEnds {}
        }
        if let receiveError {
            throw receiveError
        }
        if let readsUntilCutOff, receives > readsUntilCutOff {
            throw URLError(.networkConnectionLost)
        }
        return WalletReceiveReport(
            generation: generation, sequence: news.withLock { $0 }, stopped: isStopped, more: hasMore, heldCursor: nil, sendersAwaited: 0,
            events: feed + (deferringReads.contains(receives) ? [Self.deferred] : []), applied: [],
            heldMessages: WalletHeldMessages(released: 0, withdrawn: 0, stillHeld: nil), resends: 0, resendRefused: nil,
            recordsUnlisted: recordsUnlisted, scopeKeysAwaited: scopeKeysAwaited, keyEpochsAwaited: [],
            accountGone: isAccountGone, divergent: [], appRecordOwed: nil
        )
    }

    override func notices() async throws -> [WalletNotice] {
        noticesRead.fulfill()
        calls.withLock { $0.append("notices") }
        await waitForRelease()
        defer { noticesAnswered.withLock { $0 += 1 } }
        return standingNotices.withLock { $0 }
    }

    /// The `notices` calls that have their answer.
    let noticesAnswered = OSAllocatedUnfairLock(initialState: 0)
    let standingNotices = OSAllocatedUnfairLock(initialState: [WalletNotice]())

    /// Like a Paykit call, this ignores cancellation.
    private func waitForRelease() async {
        await Task { [released] in for await _ in released.stream {} }.value
    }

    override func unacknowledgedEvents() async throws -> [WalletEvent] {
        if let eventsError {
            throw eventsError
        }
        return events
    }

    func endHeldRead() {
        heldReadEnds.continuation.yield()
    }

    var paymentEntries: [PaymentEntry] = []
    /// Whether each resume of the payments lasts until `endResume`.
    var holdsResumes = false
    private let resumeEnds = AsyncStream<Void>.makeStream()
    private(set) var paymentResumes = 0
    /// How many reads of the feed began before each.
    private(set) var readsBeforeResumes: [Int] = []

    var resumeError: Error?
    /// What reads of the payments end with once Paykit was asked how they ended.
    var paymentsErrorAfterResume: Error?
    /// What a resume leaves and learns.
    var afterResume: (entries: [PaymentEntry], outcomes: [PaymentOutcome])?

    override func resumePayments() async throws -> [PaymentOutcome] {
        paymentResumes += 1
        readsBeforeResumes.append(receives)
        if holdsResumes {
            for await _ in resumeEnds.stream {
                break
            }
        }
        if let resumeError {
            throw resumeError
        }
        guard let afterResume else { return [] }
        paymentEntries = afterResume.entries
        return afterResume.outcomes
    }

    func endResume() {
        resumeEnds.continuation.yield()
    }

    /// Whether each reconciliation lasts until `endReconcile`.
    var holdsReconcile = false
    var reconcileError: Error?
    private let reconcileEnds = AsyncStream<Void>.makeStream()

    /// The one under way, or the next one, ends.
    func endReconcile() {
        reconcileEnds.continuation.yield()
    }

    override func reconcile() async throws -> WalletReconciliation {
        calls.withLock { $0.append("reconcile") }
        if let reconcileError {
            throw reconcileError
        }
        if holdsReconcile {
            for await _ in reconcileEnds.stream {
                break
            }
        }
        return WalletReconciliation(resolved: [], doubtful: [], payerSkipped: false)
    }

    /// What holds each payment until exactly that is confirmed.
    var doubt: PaykitFakeRefusal?

    override func requestDestinationPreview(id _: RequestId, options: PaymentOptions) async throws -> [ShownDestination] {
        if let doubt, !options.confirmedRefusals.contains(where: { $0 === doubt }) {
            throw WalletError.NeedsUser(failure: PaykitFakeFailure(code: "may_be_paid", refusal: doubt))
        }
        return [ShownDestination(
            appId: Data([4]), identifier: "btc-regtest-p2wpkh", payload: "payload", payloadHash: Data([5]),
            amount: PaykitBitcoin.amount(sats: 1500), confirmations: []
        )]
    }

    override func payments() async throws -> [PaymentEntry] {
        if paymentResumes > 0, let paymentsErrorAfterResume {
            throw paymentsErrorAfterResume
        }
        return paymentEntries
    }

    /// Whether what follows a read waits for `releaseOutcomes`.
    var holdsOutcomes = false
    private let outcomeEnds = AsyncStream<Void>.makeStream()

    func releaseOutcomes() {
        holdsOutcomes = false
        outcomeEnds.continuation.finish()
    }

    override func paymentOutcomes() async throws -> [PaymentOutcome] {
        calls.withLock { $0.append("payment outcomes") }
        if holdsOutcomes {
            await Task { [outcomeEnds] in for await _ in outcomeEnds.stream {} }.value
        }
        return []
    }

    func count(of call: String) -> Int {
        calls.withLock { $0.filter { $0 == call }.count }
    }

    func releaseReads() {
        readEnds.continuation.finish()
    }

    private func read(_ call: String) async {
        calls.withLock { $0.append(call) }
        if holdsReads, heldCall == nil || heldCall == call {
            await Task { [readEnds] in for await _ in readEnds.stream {} }.value
        }
    }

    override func requests() async throws -> OneTimeRequestList {
        await read("requests")
        return listedRequests
    }

    override func request(id: RequestId) async throws -> OneTimeRequest {
        await read("request")
        return try listedRequests.request(id)
    }

    private var listedRequests: OneTimeRequestList {
        OneTimeRequestList(entries: listed.withLock { $0 }, leftOut: 0, notLoaded: notLoaded.withLock { $0 }, complete: true)
    }

    override func payeeActivity() async throws -> PayeeActivityList {
        calls.withLock { $0.append("activity") }
        return PayeeActivityList(entries: [], leftOut: 0, notLoaded: 0, complete: true)
    }

    override func blockedCounterparties() async throws -> [Data] {
        calls.withLock { $0.append("blocked") }
        return []
    }

    /// What the next cancels of a request sent end with; Paykit takes it once there are none left.
    var cancelErrors: [Error] = []

    override func cancelSentRequest(record _: Data, reason _: String?) async throws -> String {
        calls.withLock { $0.append("cancel request") }
        guard cancelErrors.isEmpty else { throw cancelErrors.removeFirst() }
        return "m2"
    }

    /// Why the server doesn't tell whom the user keeps and blocked.
    var allowListError: Error?
    /// Whether that waits for `releaseAllowList`.
    var holdsAllowList = false
    private let allowListEnds = AsyncStream<Void>.makeStream()

    func releaseAllowList() {
        allowListEnds.continuation.finish()
    }

    override func allowList() async throws -> AllowList {
        calls.withLock { $0.append("allow list") }
        if holdsAllowList {
            await Task { [allowListEnds] in for await _ in allowListEnds.stream {} }.value
        }
        if let allowListError {
            throw allowListError
        }
        return AllowList(peers: [], deny: [], flagged: [], inviteCodes: [])
    }

    override func recurringRequests() async throws -> RecurringRequestList {
        await read("recurring requests")
        return RecurringRequestList(entries: [], leftOut: 0, notLoaded: 0, complete: true)
    }

    /// What the next ones end with; done once there are none left.
    var reconciliations: [ReconciliationFinish] = []
    var reconciliationError: Error?

    override func accountLoss() async throws -> AccountLoss? {
        calls.withLock { $0.append("account loss") }
        return loss
    }

    override func finishReconciliation() async throws -> ReconciliationFinish {
        calls.withLock { $0.append("finish reconciliation") }
        if let reconciliationError {
            throw reconciliationError
        }
        return reconciliations.isEmpty ? .done(report: nil) : reconciliations.removeFirst()
    }

    /// What a backup of its store is.
    var store = Data()

    override func backup() async throws -> Data {
        store
    }

    /// What the next updates of the history answer, nil for one that lasts until `releaseHistory`; false once there are none left.
    var historyAnswers: [Result<Bool, Error>?] = []
    private let historyEnds = AsyncStream<Void>.makeStream()

    func releaseHistory() {
        historyEnds.continuation.finish()
    }

    override func updateHistory() async throws -> Bool {
        calls.withLock { $0.append("history") }
        guard !historyAnswers.isEmpty else { return false }
        if let answer = historyAnswers.removeFirst() {
            return try answer.get()
        }
        await Task { [historyEnds] in for await _ in historyEnds.stream {} }.value
        return false
    }

    override func appId() async throws -> Data {
        if isHeld, receives > 0 {
            await waitForRelease()
        }
        return Data(repeating: 1, count: 16)
    }

    override func keptPeer(peer _: Data) async throws -> KeptPeer {
        .kept
    }

    override func hasUnjudgedMessageFrom(counterparty _: Data) async throws -> Bool {
        hasUnjudgedMessage
    }

    override func allowances() async throws -> AllowanceList {
        listings.withLock { $0 += 1 }
        return AllowanceList(entries: allowance.map { [$0] } ?? [], leftOut: 0, neverOpen: 0, complete: true)
    }

    override func resumeAllowanceExecutor(record _: Data) async throws {
        calls.withLock { $0.append("resume allowance") }
        allowanceResumes.fulfill()
        await waitForRelease()
    }

    override func ledgerAlarm() async throws -> DispatchAlarm? {
        nil
    }

    override func flush() async throws {
        flushes.withLock { $0 += 1 }
        calls.withLock { $0.append("flush") }
        if holdsFlushes {
            await Task { [flushEnds] in for await _ in flushEnds.stream {} }.value
        }
        if let flushError {
            throw flushError
        }
    }

    /// The flushes held up end, and none is any more.
    func releaseFlushes() {
        flushEnds.continuation.finish()
    }

    /// What became of any message.
    let delivery = OSAllocatedUnfairLock<MessageDelivery?>(initialState: nil)

    override func messageDelivery(msgId _: String) async throws -> MessageDelivery? {
        delivery.withLock { $0 }
    }

    override func identity() async throws -> Data {
        if isHeld {
            await waitForRelease()
        }
        return Data(repeating: 1, count: 32)
    }

    override func ownPublicEndpoints() async throws -> [PublicEndpoint] {
        []
    }

    /// Runs as the public endpoints are set.
    var onEndpointsSet: () -> Void = {}

    override func setPublicEndpoints(endpoints _: [PublicEndpoint], expiresAtMs _: UInt64?) async throws -> PublicationState {
        onEndpointsSet()
        return .published
    }

    private let waitEnds = AsyncStream<Void>.makeStream()
    private let waits = OSAllocatedUnfairLock(initialState: 0)
    /// How many waits for news began, each once a read of the feed is handled.
    var feedWaits: Int {
        waits.withLock { $0 }
    }

    override func feedWait(seconds _: UInt32) async throws -> FeedWake {
        waits.withLock { $0 += 1 }
        for await _ in waitEnds.stream {
            break
        }
        return .quiet
    }

    /// The wait for news under way, or the next one, ends.
    func endWait() {
        waitEnds.continuation.yield()
    }

    func arrives(_ request: OneTimeRequest) {
        listed.withLock { $0.append(request) }
        newsArrives()
    }

    func newsArrives() {
        news.withLock { $0 += 1 }
        endWait()
    }

    override func payRequest(id _: RequestId, options _: PaymentOptions) async throws -> PaymentResult {
        PaymentResult(decision: .outcome(outcome: .paid(attemptId: "a1", proofMessageId: nil)), publicFailures: [])
    }

    override func acknowledgePaymentOutcome(outcome _: PaymentOutcome) async throws {}
}
