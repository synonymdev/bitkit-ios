@testable import Bitkit
import BitkitCore
import XCTest

/// A profile created before Bitkit wrote pubky.app lives only in Bitkit's own copy; loading it moves it to pubky.app.
final class PubkyBitkitProfileMigrationTests: XCTestCase {
    private let publicKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
    private let copy = PubkyProfileData(
        name: "Alice",
        bio: "Bio",
        image: nil,
        links: [.init(label: "Site", url: "https://example.com")],
        tags: ["friend"]
    )

    override func setUp() {
        super.setUp()
        snapshotAppDefaults(PubkyAppProfileStore.pubkyAppProfileOwnersKey, PubkyAppProfileStore.pubkyAppAvatarPendingKey)
        UserDefaults.standard.removeObject(forKey: PubkyAppProfileStore.pubkyAppProfileOwnersKey)
        UserDefaults.standard.removeObject(forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
    }

    func testSignedInIdentityMovesBitkitProfileToPubkyAppOnce() async throws {
        let io = ProfileIOStub(copy: .success(copy))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))

        let migrated = try await store.load(publicKey: publicKey)
        let reloaded = try await store.load(publicKey: publicKey)

        XCTAssertEqual(migrated.name, "Alice")
        XCTAssertEqual(migrated.bio, "Bio")
        XCTAssertEqual(migrated.links.map(\.url), ["https://example.com"])
        XCTAssertEqual(migrated.revision, "r1")
        XCTAssertEqual(reloaded.revision, "r1")
        let published = await io.published
        XCTAssertEqual(published.count, 1, "A moved profile is read from pubky.app afterwards")
        XCTAssertNil(published.first?.revision, "The move creates the pubky.app profile")
        XCTAssertEqual(published.first?.update.name, "Alice")
    }

    func testSignedOutIdentityShowsBitkitProfileWithoutWriting() async throws {
        let io = ProfileIOStub(copy: .success(copy))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: nil))

        let profile = try await store.load(publicKey: publicKey)

        XCTAssertEqual(profile.name, "Alice")
        XCTAssertEqual(profile.tags, ["friend"])
        XCTAssertNil(profile.revision)
        let published = await io.published
        XCTAssertTrue(published.isEmpty)
    }

    func testProfileDeletedOnPubkyAppIsNotMovedBack() async throws {
        UserDefaults.standard.set([publicKey], forKey: PubkyAppProfileStore.pubkyAppProfileOwnersKey)
        let io = ProfileIOStub(copy: .success(copy))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))

        do {
            _ = try await store.load(publicKey: publicKey)
            XCTFail("A profile deleted on pubky.app must not be restored from Bitkit's copy")
        } catch PubkyServiceError.profileNotFound {}

        let published = await io.published
        XCTAssertTrue(published.isEmpty)
    }

    func testMissingProfileEverywhereIsNotFound() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))

        do {
            _ = try await store.load(publicKey: publicKey)
            XCTFail("Expected profileNotFound")
        } catch PubkyServiceError.profileNotFound {}
    }

    func testUnreadableBitkitCopyIsReportedRatherThanNotFound() async throws {
        let io = ProfileIOStub(copy: .failure(URLError(.notConnectedToInternet)))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))

        do {
            _ = try await store.load(publicKey: publicKey)
            XCTFail("Expected the copy's read error")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }
        let published = await io.published
        XCTAssertTrue(published.isEmpty)
    }

    func testBitkitProfileCopyIsReadFromItsPaykitDocument() throws {
        let json = """
        {"version":1,"kind":"paykit.profile","display_name":"Alice","image_uri":"pubky://key/pub/paykit/files/avatar.jpg",
        "extra":{"name":"Old","bio":"Bio","links":[{"label":"Site","url":"https://example.com"}],"tags":["friend"]}}
        """
        let profile = try PubkyAppProfileStore.bitkitProfile(from: Data(json.utf8))

        XCTAssertEqual(profile.name, "Alice")
        XCTAssertEqual(profile.bio, "Bio")
        XCTAssertEqual(profile.image, "pubky://key/pub/paykit/files/avatar.jpg")
        XCTAssertEqual(profile.links, [.init(label: "Site", url: "https://example.com")])
        XCTAssertEqual(profile.tags, ["friend"])

        let otherKind = #"{"version":1,"kind":"other","display_name":"Alice"}"#
        XCTAssertThrowsError(try PubkyAppProfileStore.bitkitProfile(from: Data(otherKind.utf8)))
    }
}

private actor ProfileIOStub {
    private let copy: Result<PubkyProfileData?, Error>
    private var pubkyProfile: PubkyProfileSnapshot?
    private(set) var published: [(update: PubkyProfileUpdate, revision: String?)] = []

    init(copy: Result<PubkyProfileData?, Error>) {
        self.copy = copy
    }

    nonisolated func profileIO(signedIn: String?) -> PubkyAppProfileStore.ProfileIO {
        PubkyAppProfileStore.ProfileIO(
            currentPublicKey: { signedIn },
            fetchPubkyProfile: { _ in await self.pubkyProfile },
            publishPubkyProfile: { update, revision, identity in await self.publish(update, revision: revision, identity: identity) },
            fetchBitkitProfile: { _ in try await self.readCopy() }
        )
    }

    private func readCopy() throws -> PubkyProfileData? {
        try copy.get()
    }

    private func publish(_ update: PubkyProfileUpdate, revision: String?, identity: String) -> PubkyProfileSnapshot {
        published.append((update, revision))
        let snapshot = PubkyProfileSnapshot(
            publicKey: identity,
            profile: BitkitCore.PubkyProfile(name: update.name ?? "", bio: update.bio, image: update.image, links: update.links, status: nil),
            revision: "r\(published.count)",
            fetchedAt: ""
        )
        pubkyProfile = snapshot
        return snapshot
    }
}
