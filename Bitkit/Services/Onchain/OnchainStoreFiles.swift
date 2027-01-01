import Foundation

/// Moves a bitkit-core store of another wallet out of the way, in its own directory. It touches bitkit-core's own
/// files and nothing else. The wallet must not be open.
///
/// SQLite keeps the undo record of an unfinished write in a journal beside the store. It takes a journal with the
/// store's name for the store's own, so no moment may leave one behind for the next store: the journal goes first. A
/// moved journal without a moved store is one of a move that died in between.
enum OnchainStoreFiles {
    static let movedFileName = "onchain_wallet.other.sqlite"

    /// The files SQLite may keep beside a store. bitkit-core uses the first.
    private static let sideFiles = ["-journal", "-wal", "-shm"]

    /// Replaces an older moved store. Does nothing without a store. A call after one that died finishes its move.
    static func moveStoreAside(_ storagePath: String) throws {
        let directory = URL(fileURLWithPath: storagePath)
        let store = directory.appendingPathComponent(OnchainWalletCore.storeFileName)
        let moved = directory.appendingPathComponent(movedFileName)
        guard exists(store) else { return }
        if exists(moved) {
            try deleteMovedStore(storagePath)
        }
        for suffix in sideFiles where exists(store, suffix) {
            try remove(moved, suffix)
            try FileManager.default.moveItem(at: file(store, suffix), to: file(moved, suffix))
        }
        try OnchainDurableFile.flushDirectory(directory)
        try FileManager.default.moveItem(at: store, to: moved)
        try OnchainDurableFile.flushDirectory(directory)
    }

    /// The moved store holds another wallet's public keys and history, so a wipe deletes it too.
    static func deleteMovedStore(_ storagePath: String) throws {
        let directory = URL(fileURLWithPath: storagePath)
        guard exists(directory) else { return }
        let moved = directory.appendingPathComponent(movedFileName)
        for suffix in sideFiles + [""] {
            try remove(moved, suffix)
        }
        try OnchainDurableFile.flushDirectory(directory)
    }

    /// For a store that is replaced and not moved: what a move of it that died left would end beside another store.
    static func deleteStrayMovedJournal(_ storagePath: String) throws {
        guard !exists(URL(fileURLWithPath: storagePath).appendingPathComponent(movedFileName)) else { return }
        try deleteMovedStore(storagePath)
    }

    private static func file(_ url: URL, _ suffix: String) -> URL {
        URL(fileURLWithPath: url.path + suffix)
    }

    private static func exists(_ url: URL, _ suffix: String = "") -> Bool {
        FileManager.default.fileExists(atPath: file(url, suffix).path)
    }

    private static func remove(_ url: URL, _ suffix: String) throws {
        guard exists(url, suffix) else { return }
        try FileManager.default.removeItem(at: file(url, suffix))
    }
}
