import Foundation

/// The folder of the Spark SDK's database. It is in the app's own container: iOS kills a suspended app that holds a lock on
/// a file in the App Group (0xdead10cc), and the SDK syncs on its own tasks, which the app can't wait for before it is
/// suspended. Versions up to 3.2.1 kept it in the App Group, from where `prepare` moves it.
struct SparkStorage {
    let directory: URL
    let sharedDirectory: URL
    var rename: (URL, URL) throws -> Void = Self.renameAtomically
    var copy: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }

    /// Shared folders the SDK opened in this process. They stay in use until the next launch, as a disconnected SDK may
    /// still be closing its files.
    @MainActor static var sharedDirectoriesInUse: Set<String> = []

    /// A copy that is not complete yet; never opened.
    private var stagingDirectory: URL {
        directory.appendingPathExtension("moving")
    }

    /// The App Group's folder once it is copied: renamed first, so `sharedDirectory` never exists half deleted.
    private var copiedDirectory: URL {
        sharedDirectory.appendingPathExtension("moved")
    }

    /// The folder to open the SDK with, after moving the database out of the App Group. When the move fails the database
    /// is still whole in the App Group and is used from there, and the next launch tries again.
    @MainActor
    func prepare() throws -> URL {
        if Self.sharedDirectoriesInUse.contains(sharedDirectory.path) {
            return sharedDirectory
        }
        do {
            try moveFromAppGroup()
        } catch {
            Logger.error("Failed to move Spark storage out of the App Group: \(error)", context: "SparkStorage")
            if exists(sharedDirectory) {
                Self.sharedDirectoriesInUse.insert(sharedDirectory.path)
                return sharedDirectory
            }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @MainActor
    func delete() throws {
        // The App Group's first, so a delete cut short can't leave it to be moved in again.
        try SparkManager.removeIfPresent(sharedDirectory)
        Self.sharedDirectoriesInUse.remove(sharedDirectory.path)
        try SparkManager.removeIfPresent(copiedDirectory)
        try SparkManager.removeIfPresent(stagingDirectory)
        try SparkManager.removeIfPresent(directory)
    }

    private func moveFromAppGroup() throws {
        try? SparkManager.removeIfPresent(copiedDirectory)
        guard exists(sharedDirectory) else { return }
        try SparkManager.removeIfPresent(stagingDirectory)
        // While `sharedDirectory` exists it is whole and the newest: a move takes it away in one step, so with both here
        // either the last move was cut short or an older version ran since, maybe with another wallet.
        try SparkManager.removeIfPresent(directory)
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            // One step for the database with its -wal and -shm files, so it is never split between the two folders.
            try rename(sharedDirectory, directory)
        } catch {
            Logger.warn("Copying Spark storage, as it could not be renamed: \(error)", context: "SparkStorage")
            defer { try? SparkManager.removeIfPresent(stagingDirectory) }
            try copy(sharedDirectory, stagingDirectory)
            try Self.renameAtomically(from: stagingDirectory, to: directory)
            try Self.renameAtomically(from: sharedDirectory, to: copiedDirectory)
            try? SparkManager.removeIfPresent(copiedDirectory)
        }
        Logger.info("Moved Spark storage out of the App Group", context: "SparkStorage")
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// `FileManager.moveItem` copies file by file between volumes; this fails there instead.
    private static func renameAtomically(from source: URL, to destination: URL) throws {
        guard Darwin.rename(source.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

extension SparkStorage {
    init(walletIndex: Int) {
        self.init(
            directory: Env.sparkStorage(walletIndex: walletIndex),
            sharedDirectory: Env.sparkAppGroupStorage(walletIndex: walletIndex)
        )
    }
}
