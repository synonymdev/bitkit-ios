import Foundation

/// Writes and removes small files so that the result is on disk when the call returns, also after a power cut.
enum OnchainDurableFile {
    /// The new content is on disk under another name before it takes the place of the old one, so a crash or a power
    /// cut leaves one of the two whole.
    static func write(_ data: Data, to url: URL, isBackedUp: Bool) throws {
        try OnchainWalletStorage.prepareDirectory(url.deletingLastPathComponent(), isBackedUp: isBackedUp)

        let temporaryUrl = temporaryUrl(of: url)
        let descriptor = Darwin.open(temporaryUrl.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        do {
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(descriptor, buffer.baseAddress?.advanced(by: offset), buffer.count - offset)
                    if written < 0, errno == EINTR {
                        continue
                    }
                    guard written > 0 else { throw posixError() }
                    offset += written
                }
            }
            // fsync leaves the data in the drive's cache on Apple systems. F_FULLFSYNC writes it out.
            guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else { throw posixError() }
        } catch {
            close(descriptor)
            unlink(temporaryUrl.path)
            throw error
        }
        guard close(descriptor) == 0, rename(temporaryUrl.path, url.path) == 0 else {
            let error = posixError()
            unlink(temporaryUrl.path)
            throw error
        }
        try flushDirectory(url.deletingLastPathComponent())
    }

    /// Removes the file and the temporary copy that a write that died left behind. Without either it does nothing.
    static func remove(_ url: URL) throws {
        var removed = false
        for file in [url, temporaryUrl(of: url)] {
            do {
                try FileManager.default.removeItem(at: file)
                removed = true
            } catch CocoaError.fileNoSuchFile {
                continue
            }
        }
        if removed {
            try flushDirectory(url.deletingLastPathComponent())
        }
    }

    /// A new name, or a removed one, is only on disk once its directory is. Without this a power cut could bring the
    /// old file back.
    static func flushDirectory(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw posixError() }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else { throw posixError() }
    }

    private static func temporaryUrl(of url: URL) -> URL {
        url.appendingPathExtension("tmp")
    }

    private static func posixError() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
