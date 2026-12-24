@testable import Bitkit
import SwiftUI
import Vision
import VssRustClientFfi
import XCTest

final class ContactPhotosTests: XCTestCase {
    private let alice = "pubky" + String(repeating: "a", count: 52)
    private let bob = "pubky" + String(repeating: "b", count: 52)
    private let me = "pubky" + String(repeating: "y", count: 52)
    private let ring = "pubky" + String(repeating: "r", count: 52)
    private let server = PhotoServer()

    func testAPickedPhotoStaysOnThePhoneSmallAndTheEditKeepsOnlyItsReference() async throws {
        let phone = try makePhone()
        let photo = try ContactPhotos.encoded(picture(.red, size: CGSize(width: 4000, height: 3000)))

        try save(photo, of: alice, on: phone)

        let decoded = try XCTUnwrap(UIImage(data: photo))
        XCTAssertEqual(decoded.size, CGSize(width: 256, height: 256))
        XCTAssertLessThan(photo.count, 60000)
        let reference = try XCTUnwrap(edits(on: phone).edits(of: me)[alice]?.profile.image)
        XCTAssertNotNil(reference.wholeMatch(of: #/contact-photo:[0-9a-f]{64}/#))
        let kept = try await phone.photo(reference)
        XCTAssertEqual(kept, photo)
        XCTAssertEqual(server.requests, [], "Saving waits for no server")
    }

    func testAPhotoIsRestoredFromItsOwnEntryAndThenStaysOnThePhone() async throws {
        let phone = try makePhone()
        let photo = Data("photo".utf8)
        let reference = try save(photo, of: alice, on: phone)
        try await phone.backUp {}
        XCTAssertEqual(server.entries, [reference: photo])

        let restored = try makePhone()
        edits(on: restored).merge(edits(on: phone).all)
        let shown = try await restored.photo(reference)
        XCTAssertEqual(shown, photo)
        server.isDown = true
        let shownAgain = try await restored.photo(reference)
        XCTAssertEqual(shownAgain, photo)
    }

    func testAFailedUploadIsTriedAgainAndOnlyAChangeAsksTheServer() async throws {
        let phone = try makePhone()
        phone.checkAgain(after: Data("{}".utf8))
        try await phone.backUp {}
        XCTAssertEqual(server.requests, [], "Without a photo there is nothing to ask for")
        let photo = Data("photo".utf8)
        let reference = try save(photo, of: alice, on: phone)

        server.isDown = true
        do {
            try await phone.backUp {}
            XCTFail("expected the failure")
        } catch {}
        let kept = try await phone.photo(reference)
        XCTAssertEqual(kept, photo)

        server.isDown = false
        try await phone.backUp {}
        XCTAssertEqual(server.entries, [reference: photo])
        server.requests = []
        try await phone.backUp {}
        XCTAssertEqual(server.requests, [])
    }

    func testAPhotoGoesFromThePhoneAndTheBackupOnceNoIdentitysEditUsesIt() async throws {
        let phone = try makePhone()
        let first = try save(Data("first".utf8), of: alice, on: phone)
        edits(on: phone).save(profile(image: first), of: bob, by: ring)
        try await phone.backUp {}

        let second = try save(Data("second".utf8), of: alice, on: phone)
        try await phone.backUp {}
        XCTAssertEqual(Set(server.entries.keys), [first, second], "The other identity's edit still needs the first photo")

        edits(on: phone).remove([bob], of: ring)
        try await phone.backUp {}
        XCTAssertEqual(Set(server.entries.keys), [second])
        XCTAssertEqual(try files(of: phone), [second])

        edits(on: phone).remove([alice], of: me)
        try await phone.backUp {}
        XCTAssertEqual(server.entries, [:])
        XCTAssertEqual(try files(of: phone), [])
    }

    func testAPhotoOnlyTheStoredEditsUseStays() async throws {
        let phone = try makePhone()
        let theirs = ContactPhotos.reference(to: Data("theirs".utf8))
        let unused = ContactPhotos.reference(to: Data("unused".utf8))
        server.entries = [theirs: Data("theirs".utf8), unused: Data("unused".utf8), "USDT_RECOVERY_1": Data([1])]
        let mine = try save(Data("mine".utf8), of: alice, on: phone)

        server.metadata = { nil }
        try await phone.backUp {}
        XCTAssertEqual(server.entries.count, 4, "Without the stored edits nothing says that a photo is unused")

        try save(Data("mine".utf8), of: bob, on: phone)
        phone.checkAgain(after: Data("{}".utf8))
        server.metadata = { Data(#"{"pubkyContactEdits":{"me":{"bob":{"profile":{"image":"\#(theirs)"}}}}}"#.utf8) }
        try await phone.backUp {}

        XCTAssertEqual(Set(server.entries.keys), [theirs, mine, "USDT_RECOVERY_1"])
    }

    /// The other phone changed the photo and deleted this one before it learned that the later edit here keeps it.
    func testAPhotoTheOtherPhoneDeletedIsUploadedAgainWhenTheLaterEditUsesIt() async throws {
        let phone = try makePhone()
        let reference = try save(Data("photo".utf8), of: alice, on: phone)
        try await phone.backUp {}
        server.entries = [:]

        phone.checkAgain(after: Data("{}".utf8))
        try await phone.backUp {}

        XCTAssertEqual(server.entries, [reference: Data("photo".utf8)])
    }

    func testAPhotoGoesFromTheBackupAlsoWhenNoBackupEndedBeforeItsContactWasDeleted() async throws {
        let phone = try makePhone()
        let reference = try save(Data("photo".utf8), of: alice, on: phone)
        do {
            try await phone.backUp {
                if !server.entries.isEmpty {
                    throw CancellationError()
                }
            }
            XCTFail("expected the interruption")
        } catch is CancellationError {}
        XCTAssertEqual(Array(server.entries.keys), [reference], "It was interrupted once the photo was stored")

        edits(on: phone).remove([alice], of: me)
        try await phone.backUp {}
        XCTAssertEqual(server.entries, [:])

        server.requests = []
        try await phone.backUp {}
        XCTAssertEqual(server.requests, [], "It looks only once")
    }

    func testABrokenOversizedOrMissingPhotoIsRefused() async throws {
        let phone = try makePhone()
        let large = Data(count: ContactPhotos.maxBytes + 1)
        let broken = ContactPhotos.reference(to: Data("photo".utf8))
        server.entries = [ContactPhotos.reference(to: large): large, broken: Data("other".utf8)]

        for reference in [ContactPhotos.reference(to: large), broken, ContactPhotos.reference(to: Data("missing".utf8))] {
            edits(on: phone).save(profile(image: reference), of: alice, by: me)
            do {
                _ = try await phone.photo(reference)
                XCTFail("expected the failure")
            } catch {}
        }
        XCTAssertEqual(try files(of: phone), [])
        for uri in ["pubky://alice/pub/pubky.app/files/1", "contact-photo:../../secret", "contact-photo:", broken + "0", broken.uppercased()] {
            XCTAssertFalse(ContactPhotos.isReference(uri), uri)
        }
    }

    func testAWipeRemovesThePhotosAndALoadThatEndsAfterItBringsNoneBack() async throws {
        let phone = try makePhone()
        let reference = try save(Data("photo".utf8), of: alice, on: phone)
        try await phone.backUp {}

        edits(on: phone).removeAll(of: me)
        phone.clear()
        XCTAssertEqual(try files(of: phone), [])
        _ = try await phone.photo(reference)

        XCTAssertEqual(try files(of: phone), [])
        XCTAssertEqual(Array(server.entries.keys), [reference], "The backup stays for a restore, as the rest of it does")
    }

    func testThePhotosStayOutOfThePhonesOwnBackupAlsoAfterAWipe() throws {
        let phone = try makePhone()
        for photo in ["first", "second"] {
            try save(Data(photo.utf8), of: alice, on: phone)

            // A new URL, since one keeps the values it has read.
            let directory = URL(fileURLWithPath: phone.directory.path, isDirectory: true)
            XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, photo)

            phone.clear()
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    func testAContactsPhotoShowsWithoutADownloadAndStaysOutOfTheImageCachesFiles() async throws {
        let directory = try temporaryDirectory()
        let cache = PubkyImageCache(diskDirectory: directory)
        let photo = try ContactPhotos.encoded(picture(.red, size: CGSize(width: 300, height: 200)))
        let reference = ContactPhotos.reference(to: photo)

        let shown = try await PubkyImage.loadImageOffMain(
            uri: reference, cache: cache, contactPhoto: { _ in photo },
            fetchFile: { _, _ in
                XCTFail("A contact's photo is never asked for at a homeserver")
                return Data()
            }
        )
        XCTAssertEqual(shown.size, CGSize(width: 256, height: 256))
        XCTAssertNotNil(cache.memoryImage(for: reference))
        await cache.clear()
        let cached = await cache.image(for: reference, generation: cache.generation)
        XCTAssertNil(cached)

        let publicPhoto = try await PubkyImage.loadImageOffMain(
            uri: "pubky://me/pub/pubky.app/files/1", cache: cache, contactPhoto: { _ in Data() }, fetchFile: { _, _ in photo }
        )
        XCTAssertEqual(publicPhoto.size, CGSize(width: 256, height: 256), "A photo uploaded by an earlier version still loads")
        do {
            _ = try await PubkyImage.loadImageOffMain(
                uri: reference, cache: cache, contactPhoto: { _ in Data("no picture".utf8) }, fetchFile: { _, _ in Data() }
            )
            XCTFail("expected the failure")
        } catch {}
        XCTAssertTrue(cache.hasRecentFailure(for: reference), "The placeholder shows, and the photo is asked for again later")
    }

    @MainActor
    func testEditContactShowsNoNoteAboutPublicData() async throws {
        snapshotAppDefaultsDomain()
        let view = EditContactView(publicKey: alice)
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(ContactsManager())
            .environmentObject(PubkyProfileManager())
            .environment(KeyboardManager())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1400)
        window.rootViewController = UIHostingController(rootView: view.preferredColorScheme(.dark))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))

        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        let texts = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string.lowercased() }

        XCTAssertTrue(texts.contains { $0.contains(t("contacts__delete_label").lowercased()) }, "\(texts)")
        XCTAssertFalse(texts.contains { $0.contains("public") }, "\(texts)")
    }

    // MARK: - Helpers

    private func makePhone() throws -> ContactPhotos {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return try server.photos(directory: temporaryDirectory(), defaults: defaults)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func edits(on phone: ContactPhotos) -> ContactEdits {
        ContactEdits(defaults: phone.defaults)
    }

    @discardableResult
    private func save(_ photo: Data, of contact: String, on phone: ContactPhotos) throws -> String {
        try phone.save(photo) { edits(on: phone).save(profile(image: $0), of: contact, by: me) }
        return ContactPhotos.reference(to: photo)
    }

    private func files(of phone: ContactPhotos) throws -> [String] {
        guard FileManager.default.fileExists(atPath: phone.directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: phone.directory.path)
    }

    private func profile(image: String) -> PubkyProfileData {
        PubkyProfileData(name: "Alice", bio: "", image: image, links: [], tags: [])
    }

    private func picture(_ color: UIColor, size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image {
            color.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
        }
    }
}

/// The backup server as `ContactPhotos` uses it.
final class PhotoServer: @unchecked Sendable {
    var entries: [String: Data] = [:]
    /// The stored copy of the contacts' edits.
    var metadata: () async -> Data? = { Data("{}".utf8) }
    var isDown = false
    var requests: [String] = []

    func photos(directory: URL, defaults: UserDefaults) -> ContactPhotos {
        ContactPhotos(
            directory: directory, defaults: defaults,
            put: { [self] in
                try request("put \($0)")
                entries[$0] = $1
            },
            keys: { [self] in
                try request("list")
                return Array(entries.keys)
            },
            get: { [self] in
                try request("get \($0)")
                return $0 == BackupCategory.metadata.rawValue ? await metadata() : entries[$0]
            },
            delete: { [self] in
                try request("delete \($0)")
                entries[$0] = nil
            }
        )
    }

    private func request(_ name: String) throws {
        requests.append(name)
        if isDown {
            throw VssError.NetworkError(errorDetails: "offline")
        }
    }
}
