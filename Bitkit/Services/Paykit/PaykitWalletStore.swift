import Foundation
import os
import Paykit
import SQLite3

/// Paykit v0.2's protected store: one SQLite file in Application Support, excluded from backup,
/// with data protection until first unlock so background wakes can open it.
///
/// Contract (bindings `WalletStore`): every write needs its live owner, a batch commits atomically
/// and durably, scans return keys in ascending byte order, and acquisition excludes other
/// processes until release or process death. Process exclusion is an `flock` per namespace, which
/// the kernel releases when the process ends.
///
/// iOS ends an app that it suspends while it holds such a lock, or SQLite's own, on a file of the app group. So the store
/// has background time from before it opens, is revoked once that runs out, and doesn't open when iOS gives it none.
final class PaykitWalletStore: WalletStore, @unchecked Sendable {
    private let lock = NSLock()
    /// Nil once the store was revoked.
    private var db: OpaquePointer?
    private var revoked = false
    private var isDamageLogged = false
    private let lockDirectory: URL
    private var owners: [String: (owner: Data, fd: Int32)] = [:]
    private var backgroundTime: BackgroundTime?

    init(directory: URL) throws {
        let fm = FileManager.default
        // Files made in these folders, the WAL and SHM sidecars and each namespace's lock, take their protection class.
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.setAttributes(protection, ofItemAtPath: directory.path)
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        lockDirectory = directory.appendingPathComponent("locks", isDirectory: true)
        try fm.createDirectory(at: lockDirectory, withIntermediateDirectories: true)
        try fm.setAttributes(protection, ofItemAtPath: lockDirectory.path)
        let backgroundTime = BackgroundTime(name: "paykit store", onExpiration: { [weak self] in self?.revoke() })
        guard !backgroundTime.isRefused else { throw StorageError.Unavailable }
        // The time can end while the store opens: `revoke` then waits, and one that came first leaves it closed.
        try lock.withLock {
            guard !revoked else { throw StorageError.Unavailable }
            self.backgroundTime = backgroundTime
            try openDatabase(at: Self.databaseUrl(in: directory).path, protection: protection)
        }
    }

    private func openDatabase(at path: String, protection: [FileAttributeKey: Any]) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            throw failure()
        }
        // Every namespace and process shares this file, so a writer waits for another's commit or checkpoint
        // instead of failing at once with SQLITE_BUSY.
        sqlite3_busy_timeout(db, Self.busyTimeoutMs)
        try FileManager.default.setAttributes(protection, ofItemAtPath: path)
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=FULL")
        try exec("CREATE TABLE IF NOT EXISTS entries (ns TEXT NOT NULL, k BLOB NOT NULL, v BLOB NOT NULL, PRIMARY KEY (ns, k)) WITHOUT ROWID")
    }

    private static let busyTimeoutMs: Int32 = 5000

    static func databaseUrl(in directory: URL) -> URL {
        directory.appendingPathComponent("paykit.sqlite")
    }

    /// Which state of the store the wallet backup holds, see `PaykitStoreBackups`. Beside the store, so it goes with it, and a
    /// wake in the notification extension can remove it.
    static func backedUpUrl(in directory: URL) -> URL {
        directory.appendingPathComponent("backed-up.json")
    }

    /// Which copies of the store in the wallet backup are this phone's, see `PaykitStoreBackups`.
    static func lastBackupUrl(in directory: URL) -> URL {
        directory.appendingPathComponent("last-backup.json")
    }

    deinit {
        releaseAll()
        sqlite3_close_v2(db)
    }

    /// Takes the store from every call that still has it: from here on it reads and writes nothing, while another handle can
    /// acquire the store.
    func revoke() {
        let backgroundTime = lock.withLock {
            revoked = true
            releaseAll()
            sqlite3_close_v2(db)
            db = nil
            defer { self.backgroundTime = nil }
            return self.backgroundTime
        }
        backgroundTime?.end()
    }

    var isRevoked: Bool {
        lock.withLock { revoked }
    }

    private func releaseAll() {
        for held in owners.values {
            flock(held.fd, LOCK_UN)
            close(held.fd)
        }
        owners = [:]
    }

    func get(namespace: String, key: Data) throws -> Data? {
        try lock.withLock {
            let stmt = try prepare("SELECT v FROM entries WHERE ns = ?1 AND k = ?2")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, namespace)
            try bind(stmt, 2, key)
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: return column(stmt, 0)
            case SQLITE_DONE: return nil
            default: throw failure()
            }
        }
    }

    func scan(namespace: String, prefix: Data, after: Data?, limit: UInt32) throws -> [StoreEntry] {
        try lock.withLock {
            let range = KeyRange(prefix: prefix, after: after)
            let stmt = try prepare(Self.scanSql(range))
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, namespace, range)
            try check(sqlite3_bind_int64(stmt, 4, Int64(limit)))
            var entries: [StoreEntry] = []
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW: entries.append(StoreEntry(key: column(stmt, 0), value: column(stmt, 1)))
                case SQLITE_DONE: return entries
                default: throw failure()
                }
            }
        }
    }

    func acquire(namespace: String, owner: Data) throws -> Bool {
        try lock.withLock {
            guard db != nil else { throw StorageError.Unavailable }
            if let held = owners[namespace] {
                return held.owner == owner
            }
            let path = lockDirectory.appendingPathComponent(Self.fileName(namespace)).path
            let fd = open(path, O_RDWR | O_CREAT, 0o600)
            guard fd >= 0 else { throw StorageError.Unavailable }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                return false
            }
            owners[namespace] = (owner, fd)
            return true
        }
    }

    func release(namespace: String, owner: Data) throws {
        lock.withLock {
            guard let held = owners[namespace], held.owner == owner else { return }
            flock(held.fd, LOCK_UN)
            close(held.fd)
            owners[namespace] = nil
        }
    }

    private static let lastWriteLock = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

    /// When Paykit last wrote since the app started, as it does with each message it read.
    static var lastWrite: ContinuousClock.Instant? {
        lastWriteLock.withLock { $0 }
    }

    func commitIf(namespace: String, owner: Data, writes: [StoreWrite]) throws -> Bool {
        try lock.withLock {
            guard owners[namespace]?.owner == owner else { return false }
            try exec("BEGIN IMMEDIATE")
            do {
                for write in writes {
                    try apply(write, namespace: namespace)
                }
                try exec("COMMIT")
                Self.lastWriteLock.withLock { $0 = .now }
                return true
            } catch {
                // A failed COMMIT may still have applied; only a rollback that succeeds proves nothing did.
                if sqlite3_exec(db, "ROLLBACK", nil, nil, nil) == SQLITE_OK {
                    throw error
                }
                throw StorageError.Unknown
            }
        }
    }

    // MARK: - SQLite

    /// What the last call to SQLite failed with. Only a damaged file stays unreadable. One that is locked, in use or can't be read
    /// right now, a full disk and a store that was revoked all pass.
    private func failure() -> StorageError {
        let code = sqlite3_extended_errcode(db)
        guard [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) else { return .Unavailable }
        if !isDamageLogged {
            isDamageLogged = true
            Logger.error("The database of Paykit's store is damaged, code \(code)", context: "PaykitWalletStore")
        }
        return .Corrupt
    }

    /// The keys that start with a prefix, only those after a key when one is given. SQLite finds these bounds in the primary key,
    /// while a condition on a function of the key makes it read every key of the namespace.
    struct KeyRange {
        /// The only lower bound: beside a second one SQLite would start at the prefix again for every page.
        let lower: Data
        let includesLower: Bool
        /// The first key behind them, nil when every later key starts with the prefix.
        let upper: Data?

        init(prefix: Data, after: Data? = nil) {
            if let after, !after.lexicographicallyPrecedes(prefix) {
                (lower, includesLower) = (after, false)
            } else {
                (lower, includesLower) = (prefix, true)
            }
            var next = prefix
            while next.last == 0xFF {
                next.removeLast()
            }
            if let last = next.popLast() {
                next.append(last + 1)
            }
            upper = next.isEmpty ? nil : next
        }

        /// `bind` gives it its values.
        fileprivate var condition: String {
            "ns = ?1 AND k \(includesLower ? ">=" : ">") ?2" + (upper == nil ? "" : " AND k < ?3")
        }
    }

    static func scanSql(_ range: KeyRange) -> String {
        // BLOB comparison in SQLite is memcmp, so `ORDER BY k` is ascending byte order.
        "SELECT k, v FROM entries WHERE \(range.condition) ORDER BY k LIMIT ?4"
    }

    static func deletePrefixSql(_ range: KeyRange) -> String {
        "DELETE FROM entries WHERE \(range.condition)"
    }

    private func apply(_ write: StoreWrite, namespace: String) throws {
        switch write {
        case let .put(key, value):
            try run("INSERT OR REPLACE INTO entries (ns, k, v) VALUES (?1, ?2, ?3)") { stmt in
                try bind(stmt, 1, namespace)
                try bind(stmt, 2, key)
                try bind(stmt, 3, value)
            }
        case let .delete(key):
            try run("DELETE FROM entries WHERE ns = ?1 AND k = ?2") { stmt in
                try bind(stmt, 1, namespace)
                try bind(stmt, 2, key)
            }
        case let .deletePrefix(prefix):
            let range = KeyRange(prefix: prefix)
            try run(Self.deletePrefixSql(range)) { try bind($0, namespace, range) }
        }
    }

    private func run(_ sql: String, bindValues: (OpaquePointer?) throws -> Void) throws {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindValues(stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
    }

    private func exec(_ sql: String) throws {
        guard db != nil, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard db != nil, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw failure() }
        return stmt
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// A value SQLite didn't take stays NULL, which matches no key: the statement would find or delete nothing without an error.
    private func check(_ bindResult: Int32) throws {
        guard bindResult == SQLITE_OK else { throw StorageError.Unavailable }
    }

    private func bind(_ stmt: OpaquePointer?, _ index: Int32, _ text: String) throws {
        try check(sqlite3_bind_text(stmt, index, text, -1, Self.transient))
    }

    private func bind(_ stmt: OpaquePointer?, _ index: Int32, _ data: Data) throws {
        try check(data.withUnsafeBytes { raw in
            // A zero-length blob still binds as a blob, never NULL.
            sqlite3_bind_blob(stmt, index, raw.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32(data.count), Self.transient)
        })
    }

    private func bind(_ stmt: OpaquePointer?, _ namespace: String, _ range: KeyRange) throws {
        try bind(stmt, 1, namespace)
        try bind(stmt, 2, range.lower)
        if let upper = range.upper {
            try bind(stmt, 3, upper)
        }
    }

    private func column(_ stmt: OpaquePointer?, _ index: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let bytes = sqlite3_column_blob(stmt, index) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    private static func fileName(_ namespace: String) -> String {
        Data(namespace.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-") + ".lock"
    }
}
