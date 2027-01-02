@testable import Bitkit
import BitkitCore
import XCTest

/// A profile created before Bitkit wrote pubky.app lives only in Bitkit's own copy; loading it moves it to pubky.app. The
/// copy stays and keeps the tags, which pubky.app has no field for.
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
        snapshotAppDefaults(PubkyAppProfileStore.pubkyAppProfileOwnersKey, PubkyAppProfileStore.pubkyAppAvatarPendingKey, "pubky_profile_deletion")
        UserDefaults.standard.removeObject(forKey: "pubky_profile_deletion")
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
        XCTAssertEqual(migrated.tags, ["friend"])
        XCTAssertEqual(reloaded.tags, ["friend"], "The copy keeps the tags after the move")
        let published = await io.published
        XCTAssertEqual(published.count, 1, "A moved profile is read from pubky.app afterwards")
        XCTAssertNil(published.first?.revision, "The move creates the pubky.app profile")
        XCTAssertEqual(published.first?.update.name, "Alice")
        let copyWrites = await io.copyWrites
        XCTAssertTrue(copyWrites.isEmpty)
        let storedCopy = try await io.currentCopy()
        XCTAssertEqual(storedCopy, copy, "The move leaves Bitkit's copy in place")
    }

    func testPubkyAppProfileShowsTagsFromBitkitCopy() async throws {
        let io = ProfileIOStub(copy: .success(copy), pubkyProfile: snapshot(revision: "r0"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: nil))

        let profile = try await store.load(publicKey: publicKey)

        XCTAssertEqual(profile.name, "Alice")
        XCTAssertEqual(profile.revision, "r0")
        XCTAssertEqual(profile.tags, ["friend"])
        XCTAssertFalse(profile.tagsUnread)
    }

    func testUnreadableCopyStillLoadsPubkyAppProfileWithTagsUnread() async throws {
        let io = ProfileIOStub(copy: .failure(URLError(.notConnectedToInternet)), pubkyProfile: snapshot(revision: "r0"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))

        let profile = try await store.load(publicKey: publicKey)

        XCTAssertEqual(profile.revision, "r0")
        XCTAssertEqual(profile.tags, [])
        XCTAssertTrue(profile.tagsUnread)
    }

    func testTagChangeWritesOnlyBitkitCopy() async throws {
        let io = ProfileIOStub(copy: .success(copy), pubkyProfile: snapshot(revision: "r0"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
        let loaded = try await store.load(publicKey: publicKey)

        var form = PubkyProfileData.from(profile: loaded)
        form.baseRevision = loaded.revision
        form.tags.append("work")
        let saveId = UUID()
        form.saveId = saveId
        try await store.save(form, expectedIdentity: publicKey)

        let published = await io.published
        XCTAssertTrue(published.isEmpty, "A tag change sends no pubky.app update")
        let copyWrites = await io.copyWrites
        XCTAssertEqual(copyWrites.map(\.tags), [["friend", "work"]])
        XCTAssertEqual(copyWrites.first?.name, "Alice")
        let saved = await store.savedProfile(saveId: saveId)
        XCTAssertEqual(saved?.tags, ["friend", "work"])
        XCTAssertEqual(saved?.revision, "r0")
        let reloaded = try await store.load(publicKey: publicKey)
        XCTAssertEqual(reloaded.tags, ["friend", "work"])
    }

    func testATagChangeNeverWritesBackAProfileChangedElsewhere() async throws {
        for (current, message) in [(nil, "Deleted elsewhere"), (snapshot(revision: "r1", name: "Alicia"), "Renamed elsewhere")] {
            let io = ProfileIOStub(copy: .success(copy), pubkyProfile: snapshot(revision: "r0"))
            let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
            let loaded = try await store.load(publicKey: publicKey)
            var form = PubkyProfileData.from(profile: loaded)
            form.baseRevision = loaded.revision
            form.tags.append("work")

            await io.changeElsewhere(to: current)
            do {
                try await store.save(form, expectedIdentity: publicKey)
                XCTFail("\(message): expected changedElsewhere")
            } catch PubkyAppProfileError.changedElsewhere {}

            let copyWrites = await io.copyWrites
            XCTAssertFalse(copyWrites.contains { $0.name == "Alice" }, message)
            let published = await io.published
            XCTAssertTrue(published.isEmpty, message)
        }
    }

    func testDeletingTheProfileSignsInAgainOnceWhenTheSessionEnded() async throws {
        for (stored, keepsProfile, expected) in [
            (snapshot(revision: "r0"), false, ["profile", "copy"]), (nil, false, ["copy"]), (snapshot(revision: "r0"), true, ["copy"]),
        ] {
            let io = ProfileIOStub(copy: .success(copy), pubkyProfile: stored)
            let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
            await io.endSession(canSignIn: true)

            try await store.deleteProfile(expectedIdentity: publicKey, keepPubkyAppProfile: keepsProfile)

            let deleted = await io.deleted
            let signIns = await io.signIns
            XCTAssertEqual(deleted, expected)
            XCTAssertEqual(signIns, 1)
        }
    }

    func testDeletingTheProfileOfAnIdentityWhoseKeyBitkitDoesNotHoldFailsWithoutASecondTry() async {
        let io = ProfileIOStub(copy: .success(copy), pubkyProfile: snapshot(revision: "r0"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
        await io.endSession(canSignIn: false)

        do {
            try await store.deleteProfile(expectedIdentity: publicKey, keepPubkyAppProfile: false)
            XCTFail("Nothing could be deleted")
        } catch {}

        let deleted = await io.deleted
        XCTAssertEqual(deleted, [])
    }

    func testTagChangeTheCopyRefusesIsReportedAndKeepsStoredTags() async throws {
        let io = ProfileIOStub(
            copy: .success(copy),
            pubkyProfile: snapshot(revision: "r0"),
            copyWriteError: URLError(.notConnectedToInternet)
        )
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
        let loaded = try await store.load(publicKey: publicKey)

        var form = PubkyProfileData.from(profile: loaded)
        form.baseRevision = loaded.revision
        form.tags = []
        let saveId = UUID()
        form.saveId = saveId
        do {
            try await store.save(form, expectedIdentity: publicKey)
            XCTFail("Expected tagsNotSaved")
        } catch let PubkyAppProfileError.tagsNotSaved(revision) {
            XCTAssertEqual(revision, "r0")
        }

        let saved = await store.savedProfile(saveId: saveId)
        XCTAssertEqual(saved?.tags, ["friend"], "A tag change that was not stored is not shown as stored")
    }

    func testFieldChangeKeepsTagsInPubkyAppSaveAndCopy() async throws {
        let io = ProfileIOStub(copy: .success(copy), pubkyProfile: snapshot(revision: "r0"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
        let loaded = try await store.load(publicKey: publicKey)

        var form = PubkyProfileData.from(profile: loaded)
        form.baseRevision = loaded.revision
        form.name = "Alicia"
        let saveId = UUID()
        form.saveId = saveId
        try await store.save(form, expectedIdentity: publicKey)

        let published = await io.published
        XCTAssertEqual(published.map(\.update.name), ["Alicia"])
        let copyWrites = await io.copyWrites
        XCTAssertEqual(copyWrites.map(\.name), ["Alicia"])
        XCTAssertEqual(copyWrites.map(\.tags), [["friend"]])
        let saved = await store.savedProfile(saveId: saveId)
        XCTAssertEqual(saved?.tags, ["friend"])
    }

    func testPubkyAppNameChangeRefreshesCopyKeepingTags() async throws {
        let io = ProfileIOStub(copy: .success(copy), pubkyProfile: snapshot(revision: "r0", name: "Alicia"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))

        let profile = try await store.load(publicKey: publicKey)
        _ = try await store.load(publicKey: publicKey)

        XCTAssertEqual(profile.name, "Alicia")
        XCTAssertEqual(profile.tags, ["friend"])
        let copyWrites = await io.copyWrites
        XCTAssertEqual(copyWrites.map(\.name), ["Alicia"], "A copy that matches pubky.app again is not rewritten")
        XCTAssertEqual(copyWrites.map(\.tags), [["friend"]])
        XCTAssertEqual(copyWrites.first?.bio, "Bio")
        let published = await io.published
        XCTAssertTrue(published.isEmpty, "A refresh writes only Bitkit's copy")
    }

    func testAnAvatarStillToMoveStaysOnTheProfileThroughLoadsAndSaves() async throws {
        let avatar = "pubky://\(publicKey)/pub/paykit/files/avatar.jpg"
        var avatarCopy = copy
        avatarCopy.image = avatar
        UserDefaults.standard.set([publicKey], forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
        let io = ProfileIOStub(copy: .success(avatarCopy), pubkyProfile: snapshot(revision: "r0"))
        // Signed out, so no load tries the move.
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: nil))

        let loaded = try await store.load(publicKey: publicKey)
        XCTAssertEqual(loaded.imageUrl, avatar)

        var tagOnly = PubkyProfileData.from(profile: loaded)
        tagOnly.baseRevision = loaded.revision
        tagOnly.tags.append("work")
        tagOnly.saveId = UUID()
        try await store.save(tagOnly, expectedIdentity: publicKey)
        let afterTags = try await store.savedProfile(saveId: XCTUnwrap(tagOnly.saveId))
        XCTAssertEqual(afterTags?.imageUrl, avatar)

        var rename = try PubkyProfileData.from(profile: XCTUnwrap(afterTags))
        rename.baseRevision = afterTags?.revision
        rename.name = "Alicia"
        rename.saveId = UUID()
        try await store.save(rename, expectedIdentity: publicKey)
        let renamed = try await store.savedProfile(saveId: XCTUnwrap(rename.saveId))
        XCTAssertEqual(renamed?.imageUrl, avatar)
        let published = await io.published
        XCTAssertEqual(published.count, 1)
        XCTAssertNil(published.first?.update.image, "The avatar is moved by a load, never written to pubky.app as is")
        let stillPending = UserDefaults.standard.stringArray(forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
        XCTAssertEqual(stillPending, [publicKey])
        let copyWrites = await io.copyWrites
        XCTAssertEqual(copyWrites.map(\.image), [avatar, avatar])

        var removal = try PubkyProfileData.from(profile: XCTUnwrap(renamed))
        removal.baseRevision = renamed?.revision
        removal.image = nil
        removal.saveId = UUID()
        try await store.save(removal, expectedIdentity: publicKey)
        let removed = try await store.savedProfile(saveId: XCTUnwrap(removal.saveId))
        XCTAssertNil(removed?.imageUrl, "A form that drops the avatar still to move removes it")
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey), [])
        let reloaded = try await store.load(publicKey: publicKey)
        XCTAssertNil(reloaded.imageUrl)
    }

    func testSignedOutIdentityDoesNotRefreshCopy() async throws {
        let io = ProfileIOStub(copy: .success(copy), pubkyProfile: snapshot(revision: "r0", name: "Alicia"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: nil))

        _ = try await store.load(publicKey: publicKey)

        let copyWrites = await io.copyWrites
        XCTAssertTrue(copyWrites.isEmpty)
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
        let io = ProfileIOStub(copy: .success(copy), pubkyProfile: snapshot(revision: "r0"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
        // This device first saw the profile during deletion. A surviving copy must not recreate it.
        await io.failNextCopyRead(URLError(.networkConnectionLost))
        do {
            try await store.deleteProfile(expectedIdentity: publicKey, keepPubkyAppProfile: false)
            XCTFail("Expected Bitkit's copy to remain")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
        UserDefaults.standard.set(true, forKey: "pubky_profile_deletion")
        let restarted = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
        let profile = try await restarted.load(publicKey: publicKey)
        XCTAssertNil(profile.revision, "The owner can still open Edit to retry deletion")

        let signedOut = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: nil))
        do {
            _ = try await signedOut.load(publicKey: publicKey)
            XCTFail("The copy must stay hidden while signed out")
        } catch PubkyServiceError.profileNotFound {}

        UserDefaults.standard.set(false, forKey: "pubky_profile_deletion")
        do {
            _ = try await restarted.load(publicKey: publicKey)
            XCTFail("A profile deleted on pubky.app must not be restored from Bitkit's copy")
        } catch PubkyServiceError.profileNotFound {}

        let published = await io.published
        XCTAssertTrue(published.isEmpty)
    }

    func testInterruptedDeletionLeavesACopyOnlyProfileAvailableWithoutMovingIt() async throws {
        UserDefaults.standard.set(true, forKey: "pubky_profile_deletion")
        let io = ProfileIOStub(copy: .success(copy))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))

        let profile = try await store.load(publicKey: publicKey)
        XCTAssertNil(profile.revision)
        let published = await io.published
        XCTAssertTrue(published.isEmpty)

        try await store.deleteProfile(expectedIdentity: publicKey, keepPubkyAppProfile: false)
        let deleted = await io.deleted
        XCTAssertEqual(deleted, ["copy"])
    }

    func testProfileDeletedOnPubkyAppIsNotFoundEvenWithUnreadableCopy() async throws {
        let owner = PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
        UserDefaults.standard.set([owner], forKey: PubkyAppProfileStore.pubkyAppProfileOwnersKey)
        let io = ProfileIOStub(copy: .failure(URLError(.notConnectedToInternet)))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))

        do {
            _ = try await store.load(publicKey: publicKey)
            XCTFail("A profile deleted on pubky.app is not found, whether or not Bitkit's copy reads")
        } catch PubkyServiceError.profileNotFound {}
    }

    func testFailedLoadAfterEditBeganDoesNotUndoTagDeletion() async throws {
        let io = ProfileIOStub(copy: .success(taggedCopy), pubkyProfile: snapshot(revision: "r0"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
        let form = try await formRemovingWork(store)

        await io.failNextCopyRead(URLError(.notConnectedToInternet))
        let failed = try await store.load(publicKey: publicKey)
        XCTAssertTrue(failed.tagsUnread)
        try await store.save(form, expectedIdentity: publicKey)

        let copyWrites = await io.copyWrites
        XCTAssertEqual(copyWrites.map(\.tags), [["friend"]], "A form loaded with the stored tags replaces them")
    }

    func testCancelledLoadIsRethrownAndDoesNotUndoTagDeletion() async throws {
        let io = ProfileIOStub(copy: .success(taggedCopy), pubkyProfile: snapshot(revision: "r0"))
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: publicKey))
        let form = try await formRemovingWork(store)

        await io.failNextCopyRead(CancellationError())
        do {
            _ = try await store.load(publicKey: publicKey)
            XCTFail("Expected the load's cancellation")
        } catch is CancellationError {}
        try await store.save(form, expectedIdentity: publicKey)

        let copyWrites = await io.copyWrites
        XCTAssertEqual(copyWrites.map(\.tags), [["friend"]])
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

    func testBitkitProfileCopyIsWrittenAsItsPaykitDocument() throws {
        var data = copy
        data.baseRevision = "r0"
        data.image = "pubky://key/pub/pubky.app/files/0000000000000"
        let document = try PubkyAppProfileStore.bitkitProfileDocument(from: data)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: document) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertEqual(json["kind"] as? String, "paykit.profile")
        XCTAssertEqual(json["display_name"] as? String, "Alice")
        XCTAssertEqual(json["image_uri"] as? String, data.image)
        let extra = try XCTUnwrap(json["extra"] as? [String: Any])
        XCTAssertEqual(extra["tags"] as? [String], ["friend"])
        XCTAssertNil(extra["baseRevision"], "Edit state is never published")
        var expected = data
        expected.baseRevision = nil
        XCTAssertEqual(try PubkyAppProfileStore.bitkitProfile(from: document), expected)

        // Paykit refuses a blank display name, so it is left out and the name stays in `extra`.
        data.name = " "
        let blankName = try XCTUnwrap(
            JSONSerialization.jsonObject(with: PubkyAppProfileStore.bitkitProfileDocument(from: data)) as? [String: Any]
        )
        XCTAssertNil(blankName["display_name"])
    }

    private var taggedCopy: PubkyProfileData {
        var data = copy
        data.tags = ["friend", "work"]
        return data
    }

    /// Loads the profile with its stored tags and builds an edit form from it that removes the `work` tag.
    private func formRemovingWork(_ store: PubkyAppProfileStore) async throws -> PubkyProfileData {
        let loaded = try await store.load(publicKey: publicKey)
        XCTAssertFalse(loaded.tagsUnread)
        XCTAssertEqual(loaded.tags, ["friend", "work"])
        var form = PubkyProfileData.from(profile: loaded)
        form.baseRevision = loaded.revision
        form.baseTagsUnread = loaded.tagsUnread
        form.tags = ["friend"]
        return form
    }

    private func snapshot(revision: String, name: String? = nil) -> PubkyProfileSnapshot {
        PubkyProfileSnapshot(
            publicKey: publicKey,
            profile: BitkitCore.PubkyProfile(
                name: name ?? copy.name,
                bio: copy.bio,
                image: copy.image,
                links: copy.links.map { BitkitCore.PubkyProfileLink(title: $0.label, url: $0.url) },
                status: nil
            ),
            revision: revision,
            fetchedAt: ""
        )
    }
}

actor ProfileIOStub {
    private var copy: Result<PubkyProfileData?, Error>
    private var pubkyProfile: PubkyProfileSnapshot?
    private let copyWriteError: Error?
    private var nextCopyReadError: Error?
    private var nextCopyReadWatch: XCTestExpectation?
    private(set) var published: [(update: PubkyProfileUpdate, revision: String?)] = []
    private(set) var copyWrites: [PubkyProfileData] = []
    private(set) var deleted: [String] = []
    private(set) var signIns = 0
    private var isSessionEnded = false
    private var canSignIn = false
    private var heldCopyWrite: AsyncGate?
    private var heldProfileRead: (reached: XCTestExpectation, answer: AsyncGate)?
    private var heldCopyRead: (reached: XCTestExpectation, answer: AsyncGate)?
    private var signInEpoch = 0
    private var isSigningOut = false
    private var nextPublishError: Error?
    private var nextCopyWriteError: Error?
    private var nextCopyAnswerError: Error?
    private var nextDeleteError: Error?
    private var lostDeleteAnswer: (document: String, error: Error)?
    private(set) var profileReads = 0

    init(copy: Result<PubkyProfileData?, Error>, pubkyProfile: PubkyProfileSnapshot? = nil, copyWriteError: Error? = nil) {
        self.copy = copy
        self.pubkyProfile = pubkyProfile
        self.copyWriteError = copyWriteError
    }

    nonisolated func profileIO(signedIn: String?) -> PubkyAppProfileStore.ProfileIO {
        PubkyAppProfileStore.ProfileIO(
            currentPublicKey: { signedIn },
            fetchPubkyProfile: { _ in await self.answerProfileRead() },
            publishPubkyProfile: { update, revision, identity in
                return try await self.publish(update, revision: revision, identity: identity)
            },
            fetchBitkitProfile: { _ in try await self.answerCopyRead() },
            publishBitkitProfile: { data, _, signIn in try await self.writeCopy(data, signIn: signIn) },
            deletePubkyProfile: { _, _ in try await self.delete("profile") },
            deleteBitkitProfile: { _ in try await self.delete("copy") },
            reauthenticate: { _ in try await self.reauthenticate() },
            admitSignIn: { try await self.admitSignIn() }
        )
    }

    /// Holds the next write of the copy until the gate is opened.
    func holdNextCopyWrite() -> AsyncGate {
        let gate = AsyncGate()
        heldCopyWrite = gate
        return gate
    }

    /// The next read of the profile fulfills `reached`, and answers only once `answer` opens.
    func holdNextProfileRead() -> (reached: XCTestExpectation, answer: AsyncGate) {
        let gates = (reached: XCTestExpectation(description: "The profile is read"), answer: AsyncGate())
        heldProfileRead = gates
        return gates
    }

    /// As `holdNextProfileRead`, for the copy.
    func holdNextCopyRead() -> (reached: XCTestExpectation, answer: AsyncGate) {
        let gates = (reached: XCTestExpectation(description: "The copy is read"), answer: AsyncGate())
        heldCopyRead = gates
        return gates
    }

    /// What is held goes on by itself after a while, so a test that can't open its gate fails rather than hangs.
    private func wait(for gate: AsyncGate) async {
        let deadline = Task {
            try await Task.sleep(for: .seconds(10))
            gate.open()
        }
        await gate.wait()
        deadline.cancel()
    }

    private func answerCopyRead() async throws -> PubkyProfileData? {
        if let gates = heldCopyRead {
            heldCopyRead = nil
            gates.reached.fulfill()
            await wait(for: gates.answer)
        }
        return try readCopy()
    }

    private func answerProfileRead() async -> PubkyProfileSnapshot? {
        if let gates = heldProfileRead {
            heldProfileRead = nil
            gates.reached.fulfill()
            await wait(for: gates.answer)
        }
        return readProfile()
    }

    private func admitSignIn() throws -> Int {
        guard !isSigningOut else { throw PubkyServiceError.identityChanged }
        return signInEpoch
    }

    /// A sign-out, forget or wipe under way, which admits nothing.
    func beginSignOut() {
        isSigningOut = true
    }

    /// Makes the store's next publish to pubky.app fail with `error`.
    func failNextPublish(_ error: Error) {
        nextPublishError = error
    }

    /// A sign-out, forget or wipe, which ends what was admitted before it.
    func signOut() {
        signInEpoch += 1
    }

    private func readProfile() -> PubkyProfileSnapshot? {
        profileReads += 1
        return pubkyProfile
    }

    func currentCopy() throws -> PubkyProfileData? {
        try copy.get()
    }

    func changeElsewhere(to profile: PubkyProfileSnapshot?) {
        pubkyProfile = profile
    }

    /// Ends the session, so the homeserver refuses a delete until a sign-in, which `canSignIn` allows.
    func endSession(canSignIn: Bool) {
        isSessionEnded = true
        self.canSignIn = canSignIn
    }

    private func delete(_ document: String) throws {
        guard !isSessionEnded else { throw PubkyError.Identity(reason: "Pubky session rejected") }
        if let error = nextDeleteError {
            nextDeleteError = nil
            throw error
        }
        if document == "copy" {
            guard try readCopy() != nil else { return }
            copy = .success(nil)
        }
        deleted.append(document)
        if document == "profile" {
            pubkyProfile = nil
        }
        if let lost = lostDeleteAnswer, lost.document == document {
            lostDeleteAnswer = nil
            throw lost.error
        }
    }

    /// Makes the store's next delete fail with `error`, with nothing deleted.
    func failNextDelete(_ error: Error) {
        nextDeleteError = error
    }

    /// The server deletes the "profile" or the "copy", and its answer is lost.
    func loseNextDeleteAnswer(of document: String, _ error: Error) {
        lostDeleteAnswer = (document, error)
    }

    private func reauthenticate() throws {
        signIns += 1
        guard canSignIn else { throw PubkyServiceError.identityChanged }
        isSessionEnded = false
    }

    func changeCopyElsewhere(to data: PubkyProfileData?) {
        copy = .success(data)
    }

    /// Makes the store's next write of the copy fail with `error`.
    func failNextCopyWrite(_ error: Error) {
        nextCopyWriteError = error
    }

    /// The server takes the next write of the copy, and its answer is lost.
    func loseNextCopyAnswer(_ error: Error) {
        nextCopyAnswerError = error
    }

    /// Makes the store's next read of the copy fail with `error`.
    func failNextCopyRead(_ error: Error) {
        nextCopyReadError = error
    }

    /// Fulfilled by the next read of the copy.
    func watchNextCopyRead() -> XCTestExpectation {
        let read = XCTestExpectation(description: "The copy is read")
        nextCopyReadWatch = read
        return read
    }

    private func readCopy() throws -> PubkyProfileData? {
        nextCopyReadWatch?.fulfill()
        nextCopyReadWatch = nil
        if let error = nextCopyReadError {
            nextCopyReadError = nil
            throw error
        }
        return try copy.get()
    }

    private func writeCopy(_ data: PubkyProfileData, signIn: Int?) async throws {
        if let gate = heldCopyWrite {
            heldCopyWrite = nil
            await wait(for: gate)
        }
        if let signIn, signIn != signInEpoch {
            throw PubkyServiceError.identityChanged
        }
        if let copyWriteError {
            throw copyWriteError
        }
        if let error = nextCopyWriteError {
            nextCopyWriteError = nil
            throw error
        }
        copyWrites.append(data)
        copy = .success(data)
        if let error = nextCopyAnswerError {
            nextCopyAnswerError = nil
            throw error
        }
    }

    private func publish(_ update: PubkyProfileUpdate, revision: String?, identity: String) throws -> PubkyProfileSnapshot {
        if let error = nextPublishError {
            nextPublishError = nil
            throw error
        }
        // As Core does, a profile is created only where there is none.
        if revision == nil, pubkyProfile != nil {
            throw PubkyError.ConcurrentUpdate(reason: "Pubky profile changed since it was read")
        }
        published.append((update, revision))
        let current = pubkyProfile?.profile
        let snapshot = PubkyProfileSnapshot(
            publicKey: identity,
            profile: BitkitCore.PubkyProfile(
                name: update.name ?? current?.name ?? "",
                bio: update.bio ?? current?.bio,
                // An empty image removes it.
                image: update.image == "" ? nil : update.image ?? current?.image,
                links: update.links ?? current?.links,
                status: nil
            ),
            revision: "r\(published.count)",
            fetchedAt: ""
        )
        pubkyProfile = snapshot
        return snapshot
    }
}
