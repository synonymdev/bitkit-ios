import CryptoKit
import Foundation

/// Says that a wallet was created on this installation and never handed out an address: such a wallet owes no scan
/// and no import at its first open. The create flow writes the mark before it saves the seed, and every open deletes
/// it before the wallet can hand out an address (`OnchainWalletService.open`).
///
/// It is a file and not a keychain item because a keychain item comes back with a backup put back on the same phone,
/// and could then stand beside a seed that was used since. It is kept out of backups for the same reason.
///
/// It holds a random salt and a hash of the salt and the seed. The hash of a 128-bit seed cannot be searched, so the
/// file gives nothing away. Neither is logged.
final class OnchainCreatedMark: Sendable {
    private static let context = "OnchainCreatedMark"
    private static let saltLength = 32

    private let fileUrl: @Sendable (Int) -> URL

    init(fileUrl: @escaping @Sendable (Int) -> URL = { OnchainWalletStorage.createdMarkUrl(walletIndex: $0) }) {
        self.fileUrl = fileUrl
    }

    /// On disk when this returns. An empty passphrase counts as none. When it throws the wallet can still be created;
    /// it then owes a scan it did not need.
    func write(walletIndex: Int, mnemonic: String, passphrase: String?) throws {
        let salt = Data((0 ..< Self.saltLength).map { _ in UInt8.random(in: .min ... .max) })
        try OnchainDurableFile.write(salt + Self.digest(salt, mnemonic, passphrase), to: fileUrl(walletIndex), isBackedUp: false)
    }

    /// False for a mark that is missing, cannot be read, has another length or is of another seed.
    func matches(walletIndex: Int, mnemonic: String, passphrase: String?) -> Bool {
        let data: Data
        do {
            data = try Data(contentsOf: fileUrl(walletIndex))
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch {
            Logger.warn("Failed to read the created mark of wallet \(walletIndex): \(error)", context: Self.context)
            return false
        }
        guard data.count == Self.saltLength + SHA256.byteCount else { return false }
        let salt = Data(data.prefix(Self.saltLength))
        return Data(data.suffix(SHA256.byteCount)) == Self.digest(salt, mnemonic, passphrase)
    }

    /// Whether or not there is a mark, it is gone from the disk when this returns: a removal that an app that died did
    /// not flush could be undone by a power cut.
    func delete(walletIndex: Int) throws {
        let url = fileUrl(walletIndex)
        let directory = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try OnchainDurableFile.remove(url)
        try OnchainDurableFile.flushDirectory(directory)
    }

    private static func digest(_ salt: Data, _ mnemonic: String, _ passphrase: String?) -> Data {
        Data(SHA256.hash(data: salt + Data(mnemonic.utf8) + [0] + Data((passphrase ?? "").utf8)))
    }
}
