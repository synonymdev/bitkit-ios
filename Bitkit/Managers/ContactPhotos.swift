import CryptoKit
import UIKit

/// The photos picked for contacts. Nobody else sees them: each is a file here and an entry of its own in the encrypted backup,
/// so however many there are, the backup with the contacts' edits stays small. An edit keeps only its photo's reference, which
/// is the entry's key too. Shared across actors: `lock` keeps a clean-up away from a photo whose edit is being saved.
struct ContactPhotos {
    static let shared = ContactPhotos()
    /// Well above the photos the app makes.
    static let maxBytes = 256 * 1024
    private static let side: CGFloat = 256
    private static let prefix = "contact-photo:"
    private static let backedUpKey = "contactPhotosInBackup"
    /// Equals no edits' photos, so the next backup looks at the stored ones.
    private static let unknown = [""]
    private static let lock = NSLock()

    var directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("contact-photos", isDirectory: true)
    var defaults: UserDefaults = .standard
    var put: (String, Data) async throws -> Void = { _ = try await VssBackupClient.shared.putObject(key: $0, data: $1) }
    var keys: () async throws -> [String] = { try await VssBackupClient.shared.listKeys() }
    var get: (String) async throws -> Data? = { try await VssBackupClient.shared.getObject(key: $0)?.value }
    var delete: (String) async throws -> Void = { _ = try await VssBackupClient.shared.deleteKey($0) }

    static func reference(to photo: Data) -> String {
        prefix + Data(SHA256.hash(data: photo)).hex
    }

    static func isReference(_ uri: String) -> Bool {
        uri.wholeMatch(of: #/contact-photo:[0-9a-f]{64}/#) != nil
    }

    /// The square middle of `image`, small enough to back up. Drawing it again leaves out where and when it was taken.
    static func encoded(_ image: UIImage) throws -> Data {
        let scale = max(side / image.size.width, side / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let photo = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(in: CGRect(origin: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2), size: size))
        }
        guard let data = photo.jpegData(compressionQuality: 0.75) else { throw ContactPhotoError.encodingFailed }
        return data
    }

    /// Keeps `photo` here, then has `saveEdit` save the edit with its reference. The next metadata backup uploads it.
    func save(_ photo: Data, _ saveEdit: (_ reference: String) -> Void) throws {
        let reference = Self.reference(to: photo)
        try Self.lock.withLock {
            try write(photo, reference)
            saveEdit(reference)
        }
    }

    /// The photo from this phone, else from the backup, such as after a restore.
    func photo(_ reference: String) async throws -> Data {
        if let photo = file(reference) {
            return photo
        }
        guard let photo = try await get(reference), Self.isIntact(photo, reference) else { throw ContactPhotoError.notFound }
        try? Self.lock.withLock {
            // Its contact may have been deleted, or the wallet wiped, while it loaded.
            if usedReferences.contains(reference) {
                try write(photo, reference)
            }
        }
        return photo
    }

    /// Uploads the photos the backup lacks and deletes those no edit uses any more, here and there. The backup of the edits
    /// calls it once they are stored, on every phone. So a listed photo has its edit there already, and one that neither the
    /// edits here nor those stored use is unused. `check` throws once a wipe or restore overtook the backup.
    func backUp(_ check: () throws -> Void) async throws {
        let used = Self.lock.withLock { () -> Set<String> in
            let used = usedReferences
            for file in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where !used.contains(file) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
            }
            return used
        }
        guard used != Set(backedUp) else { return }

        // A backup that fails after this may have stored a photo already.
        try check()
        defaults.set(Self.unknown, forKey: Self.backedUpKey)
        let stored = try await Set(keys().filter { $0.hasPrefix(Self.prefix) })
        for reference in used.subtracting(stored) {
            guard let photo = file(reference) else { continue }
            try check()
            try await put(reference, photo)
        }
        let unused = stored.subtracting(used)
        if !unused.isEmpty, let edits = try await get(BackupCategory.metadata.rawValue) {
            for reference in unused.subtracting(Self.references(in: edits)) {
                try check()
                try await delete(reference)
            }
        }
        try check()
        defaults.set(Array(used), forKey: Self.backedUpKey)
    }

    /// Has the next backup look at the stored photos again, once the edits of the `stored` copy were restored or merged: a photo
    /// of theirs may be unused here by then, and before it saw a later edit here, the other phone may have deleted the photo the
    /// edit uses. Without a photo there and here, there is nothing to look for.
    func checkAgain(after stored: Data) {
        if !backedUp.isEmpty || !Self.references(in: stored).isEmpty {
            defaults.set(Self.unknown, forKey: Self.backedUpKey)
        }
    }

    /// For the wallet wipe, once the edits are gone. The backup keeps its photos with the rest of it, for a restore.
    func clear() {
        Self.lock.withLock { try? FileManager.default.removeItem(at: directory) }
    }

    /// The photos the edits used at the last complete `backUp`.
    private var backedUp: [String] {
        defaults.stringArray(forKey: Self.backedUpKey) ?? []
    }

    private var usedReferences: Set<String> {
        Self.references(in: defaults.data(forKey: ContactEdits.key) ?? Data())
    }

    private static func references(in edits: Data) -> Set<String> {
        Set(String(decoding: edits, as: UTF8.self).matches(of: #/contact-photo:[0-9a-f]{64}/#).map { String($0.output) })
    }

    private static func isIntact(_ photo: Data, _ reference: String) -> Bool {
        photo.count <= maxBytes && Self.reference(to: photo) == reference
    }

    private func file(_ reference: String) -> Data? {
        guard Self.isReference(reference), let photo = try? Data(contentsOf: directory.appendingPathComponent(reference)) else { return nil }
        return Self.isIntact(photo, reference) ? photo : nil
    }

    private func write(_ photo: Data, _ reference: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Else the phone's own backup, such as in iCloud, takes the photos along outside the encrypted one.
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try photo.write(
            to: directory.appendingPathComponent(reference), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }
}

enum ContactPhotoError: Error {
    case encodingFailed
    case notFound
}
