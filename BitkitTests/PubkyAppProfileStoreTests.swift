@testable import Bitkit
import BitkitCore
import os
import XCTest

final class PubkyAppProfileStoreTests: XCTestCase {
    /// Also cleared: an owner an earlier test recorded would keep a Bitkit-only profile from moving.
    override func setUp() {
        super.setUp()
        snapshotAppDefaults(PubkyAppProfileStore.pubkyAppProfileOwnersKey, PubkyAppProfileStore.pubkyAppAvatarPendingKey, "pubky_profile_deletion")
        UserDefaults.standard.removeObject(forKey: PubkyAppProfileStore.pubkyAppProfileOwnersKey)
        UserDefaults.standard.removeObject(forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
        UserDefaults.standard.removeObject(forKey: "pubky_profile_deletion")
    }

    func testSavingOriginalRestoreFormAfterRefreshPublishesExistingAndNewTags() async throws {
        let publicKey = String(repeating: "b", count: 52)
        let existingTags = ["friend", "work"]
        let bitkitCopy = PubkyProfileData(name: "Alice", bio: "", image: nil, links: [], tags: existingTags)
        let profile = BitkitCore.PubkyProfile(name: "Alice", bio: nil, image: nil, links: [], status: nil)
        let snapshot = PubkyProfileSnapshot(publicKey: publicKey, profile: profile, revision: "original", fetchedAt: "")
        let copyStore = RestoreProfileCopyStub(copy: bitkitCopy)
        let store = PubkyAppProfileStore(profileIO: .init(
            currentPublicKey: { publicKey },
            fetchPubkyProfile: { _ in snapshot },
            publishPubkyProfile: { _, _, _ in snapshot },
            fetchBitkitProfile: { _ in try await copyStore.fetch() },
            publishBitkitProfile: { data, _, _ in await copyStore.publish(data) },
            deletePubkyProfile: { _, _ in XCTFail("A save deletes nothing") },
            deleteBitkitProfile: { _ in XCTFail("A save deletes nothing") },
            reauthenticate: { _ in XCTFail("The session has not ended") },
            admitSignIn: { 0 }
        ))

        let original = try await store.load(publicKey: publicKey)
        XCTAssertTrue(original.tagsUnread)
        XCTAssertEqual(original.tags, [])
        let revision = try XCTUnwrap(original.revision)

        let refreshed = try await store.load(publicKey: publicKey)
        XCTAssertFalse(refreshed.tagsUnread)
        XCTAssertEqual(refreshed.tags, existingTags)
        let writesBeforeSave = await copyStore.publishedTags.count

        var form = PubkyProfileData.from(profile: original)
        form.baseRevision = revision
        form.baseTagsUnread = original.tagsUnread
        form.tags.append("vip")
        try await store.save(form, expectedIdentity: publicKey)

        let writesFromSave = await copyStore.publishedTags.dropFirst(writesBeforeSave)
        XCTAssertEqual(Array(writesFromSave), [existingTags + ["vip"]])
    }

    private let newKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"

    private func newProfile() -> PubkyProfileData {
        var data = PubkyProfileData(name: "Alice", bio: "", image: nil, links: [], tags: [])
        data.saveId = UUID()
        return data
    }

    private func newProfileStore(_ io: ProfileIOStub) -> PubkyAppProfileStore {
        return PubkyAppProfileStore(profileIO: io.profileIO(signedIn: newKey))
    }

    func testANewProfileWithoutTagsIsSavedBeforeItsCopyIsWritten() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        let copyWrite = await io.holdNextCopyWrite()
        let store = newProfileStore(io)
        let data = newProfile()

        let saved = expectation(description: "The save returns while the copy is being written")
        let saving = Task {
            try await store.save(data, expectedIdentity: newKey)
            saved.fulfill()
        }
        await fulfillment(of: [saved], timeout: 2)
        let profileReads = await io.profileReads
        XCTAssertEqual(profileReads, 0, "Creating asks no one whether a profile is there")
        let writesAtReturn = await io.copyWrites
        XCTAssertTrue(writesAtReturn.isEmpty)

        copyWrite.open()
        try await saving.value
        await store.waitForCopyWrites(publicKey: newKey)
        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.name), ["Alice"])
    }

    func testTheCopyOfANewProfileIsNotWrittenAfterASignOut() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        let copyWrite = await io.holdNextCopyWrite()
        let store = newProfileStore(io)

        try await store.save(newProfile(), expectedIdentity: newKey)
        await io.signOut()
        copyWrite.open()
        await store.waitForCopyWrites(publicKey: newKey)

        let writes = await io.copyWrites
        XCTAssertTrue(writes.isEmpty)
    }

    func testTheTagsOfAnEarlierCopyDontComeBackWhileTheNewCopyIsWritten() async throws {
        var earlier = newProfile()
        earlier.tags = ["friend"]
        let io = ProfileIOStub(copy: .success(earlier))
        let copyWrite = await io.holdNextCopyWrite()
        let store = newProfileStore(io)
        try await store.save(newProfile(), expectedIdentity: newKey)

        let loaded = try await store.load(publicKey: newKey)

        XCTAssertEqual(loaded.tags, [])
        var edit = PubkyProfileData.from(profile: loaded)
        edit.baseRevision = loaded.revision
        edit.baseTagsUnread = loaded.tagsUnread
        edit.name = "Alicia"
        let form = edit
        // The edit reads the copy only once the write of it has landed
        let waiting = expectation(description: "The edit waits for the copy write")
        await store.observeCopyWriteWait { waiting.fulfill() }
        let saving = Task { try await store.save(form, expectedIdentity: newKey) }
        await fulfillment(of: [waiting], timeout: 2)
        copyWrite.open()
        try await saving.value
        await store.waitForCopyWrites(publicKey: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.tags), [[], []])
    }

    func testALeftoverCopyKeepsItsTagsOnceTheNewCopyFailedToBeWritten() async throws {
        var leftover = newProfile()
        leftover.tags = ["friend"]
        let io = ProfileIOStub(copy: .success(leftover))
        await io.failNextCopyWrite(URLError(.notConnectedToInternet))
        let store = newProfileStore(io)
        try await store.save(newProfile(), expectedIdentity: newKey)
        await store.waitForCopyWrites(publicKey: newKey)

        let loaded = try await store.load(publicKey: newKey)

        XCTAssertEqual(loaded.tags, ["friend"])
        // The load may write the copy, to follow pubky.app
        let writes = await io.copyWrites
        XCTAssertTrue(writes.allSatisfy { $0.tags == ["friend"] })
    }

    func testALoadWritesTheCopyOfANewProfileThatFailedToBeWritten() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        await io.failNextCopyWrite(URLError(.notConnectedToInternet))
        let store = newProfileStore(io)
        try await store.save(newProfile(), expectedIdentity: newKey)
        await store.waitForCopyWrites(publicKey: newKey)

        _ = try await store.load(publicKey: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.name), [newProfile().name])
    }

    func testTagsAddedElsewhereStayAfterTheNewCopyFailedToBeWritten() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        await io.failNextCopyWrite(URLError(.notConnectedToInternet))
        let store = newProfileStore(io)
        let data = newProfile()
        try await store.save(data, expectedIdentity: newKey)
        await store.waitForCopyWrites(publicKey: newKey)
        let saved = try await store.savedProfile(saveId: XCTUnwrap(data.saveId))
        var newer = try PubkyProfileData.from(profile: XCTUnwrap(saved))
        newer.tags = ["friend"]
        await io.changeCopyElsewhere(to: newer)

        let loaded = try await store.load(publicKey: newKey)

        XCTAssertEqual(loaded.tags, ["friend"])
        let writes = await io.copyWrites
        XCTAssertTrue(writes.isEmpty)
    }

    func testAProfileRestoredFromTheCopyKeepsItsTagsWhenItsOwnWriteFails() async throws {
        var stored = newProfile()
        stored.tags = ["friend"]
        let io = ProfileIOStub(copy: .success(stored))
        // Stays Bitkit's alone, as the move to pubky.app fails.
        await io.failNextPublish(URLError(.notConnectedToInternet))
        let store = newProfileStore(io)
        let shown = try await store.load(publicKey: newKey)

        var form = PubkyProfileData.from(profile: shown)
        form.tags.append("vip")
        await io.failNextCopyWrite(URLError(.notConnectedToInternet))
        do {
            try await store.save(form, expectedIdentity: newKey)
            XCTFail("Expected tagsNotSaved")
        } catch PubkyAppProfileError.tagsNotSaved {}

        let loaded = try await store.load(publicKey: newKey)
        XCTAssertEqual(loaded.tags, ["friend"])
    }

    func testAPhotosCopyWhoseAnswerIsLostIsNotWrittenOverWithoutThePhoto() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        let store = newProfileStore(io)
        var data = newProfile()
        data.isPhotoToFollow = true
        try await store.save(data, expectedIdentity: newKey)
        let saved = try await store.savedProfile(saveId: XCTUnwrap(data.saveId))

        let photo = "pubky://\(newKey.dropFirst(5))/pub/pubky.app/files/photo"
        var form = try PubkyProfileData.from(profile: XCTUnwrap(saved))
        form.baseRevision = saved?.revision
        form.image = photo
        await io.loseNextCopyAnswer(URLError(.networkConnectionLost))
        try await store.save(form, expectedIdentity: newKey)
        await store.writeHeldCopy(publicKey: newKey)
        await store.waitForCopyWrites(publicKey: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.image), [photo])
    }

    /// A photo can fail after long enough for another device to have saved tags.
    func testTheCopyHeldForAPhotoIsNotWrittenOverTagsAddedElsewhere() async throws {
        for isReadable in [true, false] {
            let io = ProfileIOStub(copy: .success(nil))
            let store = newProfileStore(io)
            var data = newProfile()
            data.isPhotoToFollow = true
            try await store.save(data, expectedIdentity: newKey)
            let saved = try await store.savedProfile(saveId: XCTUnwrap(data.saveId))
            var newer = try PubkyProfileData.from(profile: XCTUnwrap(saved))
            newer.tags = ["friend"]
            await io.changeCopyElsewhere(to: newer)
            if !isReadable {
                await io.failNextCopyRead(URLError(.notConnectedToInternet))
            }

            await store.writeHeldCopy(publicKey: newKey)
            await store.waitForCopyWrites(publicKey: newKey)

            let writes = await io.copyWrites
            XCTAssertTrue(writes.isEmpty, "readable: \(isReadable)")
            let loaded = try await store.load(publicKey: newKey)
            XCTAssertEqual(loaded.tags, ["friend"], "readable: \(isReadable)")
        }
    }

    /// The write of the held copy can find another device's and give up while a load is under way.
    func testALoadUnderWayAsTheHeldCopyIsGivenUpLeavesTagsAddedElsewhere() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        let store = newProfileStore(io)
        var data = newProfile()
        data.isPhotoToFollow = true
        try await store.save(data, expectedIdentity: newKey)
        let saved = try await store.savedProfile(saveId: XCTUnwrap(data.saveId))
        var newer = try PubkyProfileData.from(profile: XCTUnwrap(saved))
        newer.tags = ["friend"]
        await io.changeCopyElsewhere(to: newer)
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        await store.writeHeldCopy(publicKey: newKey)
        await store.waitForCopyWrites(publicKey: newKey)
        profileRead.answer.open()
        let loadedMeanwhile = try await loading.value

        XCTAssertEqual(loadedMeanwhile.tags, ["friend"])
        let writes = await io.copyWrites
        XCTAssertTrue(writes.isEmpty)
        let loaded = try await store.load(publicKey: newKey)
        XCTAssertEqual(loaded.tags, ["friend"])
    }

    /// Restored from Bitkit's copy, which the failed photo writes over only while it is the one shown.
    func testTagsAddedElsewhereStayWhenTheRestoredProfilesPhotoFails() async throws {
        for isChanged in [true, false] {
            // The profile the pass before published
            UserDefaults.standard.removeObject(forKey: PubkyAppProfileStore.pubkyAppProfileOwnersKey)
            let io = ProfileIOStub(copy: .success(newProfile()))
            // Stays Bitkit's alone, as the move to pubky.app fails.
            await io.failNextPublish(URLError(.notConnectedToInternet))
            let store = newProfileStore(io)
            let shown = try await store.load(publicKey: newKey)
            var form = PubkyProfileData.from(profile: shown)
            form.isPhotoToFollow = true
            try await store.save(form, expectedIdentity: newKey)
            if isChanged {
                var newer = newProfile()
                newer.tags = ["friend"]
                await io.changeCopyElsewhere(to: newer)
            }

            await store.writeHeldCopy(publicKey: newKey)
            await store.waitForCopyWrites(publicKey: newKey)

            let writes = await io.copyWrites
            XCTAssertEqual(writes.map(\.tags), isChanged ? [] : [[]], "changed: \(isChanged)")
        }
    }

    func testALoadWritesTheMissingCopyAfterTheReadForAFailedPhotoFailed() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        let store = newProfileStore(io)
        var data = newProfile()
        data.isPhotoToFollow = true
        try await store.save(data, expectedIdentity: newKey)
        await io.failNextCopyRead(URLError(.notConnectedToInternet))
        await store.writeHeldCopy(publicKey: newKey)
        await store.waitForCopyWrites(publicKey: newKey)
        let writesBeforeLoad = await io.copyWrites
        XCTAssertTrue(writesBeforeLoad.isEmpty)

        _ = try await store.load(publicKey: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.name), [data.name])
    }

    func testALoadThatFoundNoCopyWritesNoneOverOneWrittenMeanwhile() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        await io.failNextCopyWrite(URLError(.notConnectedToInternet))
        let store = newProfileStore(io)
        let data = newProfile()
        try await store.save(data, expectedIdentity: newKey)
        await store.waitForCopyWrites(publicKey: newKey)
        let saved = try await store.savedProfile(saveId: XCTUnwrap(data.saveId))
        var newer = try PubkyProfileData.from(profile: XCTUnwrap(saved))
        newer.tags = ["friend"]
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        await io.changeCopyElsewhere(to: newer)
        profileRead.answer.open()
        let loadedMeanwhile = try await loading.value

        XCTAssertEqual(loadedMeanwhile.tags, ["friend"])
        let writes = await io.copyWrites
        XCTAssertTrue(writes.isEmpty)
        let loaded = try await store.load(publicKey: newKey)
        XCTAssertEqual(loaded.tags, ["friend"])
    }

    func testAnEditFromALoadBeforeTheHeldCopyIsGivenUpKeepsTagsAddedElsewhere() async throws {
        for readFails in [false, true] {
            let io = ProfileIOStub(copy: .success(nil))
            let store = newProfileStore(io)
            var data = newProfile()
            data.isPhotoToFollow = true
            try await store.save(data, expectedIdentity: newKey)
            let saved = try await store.savedProfile(saveId: XCTUnwrap(data.saveId))
            var newer = try PubkyProfileData.from(profile: XCTUnwrap(saved))
            newer.tags = ["friend"]
            await io.changeCopyElsewhere(to: newer)

            if readFails {
                await io.failNextCopyRead(URLError(.notConnectedToInternet))
            }

            let loaded = try await store.load(publicKey: newKey)
            XCTAssertTrue(loaded.tagsUnread, "read fails: \(readFails)")
            await store.writeHeldCopy(publicKey: newKey)
            await store.waitForCopyWrites(publicKey: newKey)
            var edit = PubkyProfileData.from(profile: loaded)
            edit.baseRevision = loaded.revision
            edit.baseTagsUnread = loaded.tagsUnread
            edit.name = "Alicia"
            try await store.save(edit, expectedIdentity: newKey)

            let writes = await io.copyWrites
            XCTAssertEqual(writes.map(\.tags), [["friend"]], "read fails: \(readFails)")
        }
    }

    func testAnEditFromALoadThatFoundNoCopyKeepsTagsAddedWhileItRan() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        let store = newProfileStore(io)
        var data = newProfile()
        data.isPhotoToFollow = true
        try await store.save(data, expectedIdentity: newKey)
        let saved = try await store.savedProfile(saveId: XCTUnwrap(data.saveId))
        var newer = try PubkyProfileData.from(profile: XCTUnwrap(saved))
        newer.tags = ["friend"]
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        await io.changeCopyElsewhere(to: newer)
        profileRead.answer.open()
        let loaded = try await loading.value

        XCTAssertEqual(loaded.tags, [])
        XCTAssertTrue(loaded.tagsUnread)
        var edit = PubkyProfileData.from(profile: loaded)
        edit.baseRevision = loaded.revision
        edit.baseTagsUnread = loaded.tagsUnread
        edit.name = "Alicia"
        try await store.save(edit, expectedIdentity: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.tags), [["friend"]])
    }

    func testAnEditBeforeANewProfilesPhotoLeavesItsCopyAsTheOnlyOne() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        let store = newProfileStore(io)
        var data = newProfile()
        data.isPhotoToFollow = true
        try await store.save(data, expectedIdentity: newKey)
        await store.waitForCopyWrites(publicKey: newKey)
        let writesBeforeEdit = await io.copyWrites
        XCTAssertTrue(writesBeforeEdit.isEmpty, "Held back for the photo")

        let saved = try await store.savedProfile(saveId: XCTUnwrap(data.saveId))
        var edit = try PubkyProfileData.from(profile: XCTUnwrap(saved))
        edit.baseRevision = saved?.revision
        edit.name = "Alicia"
        try await store.save(edit, expectedIdentity: newKey)
        await store.writeHeldCopy(publicKey: newKey)
        await store.waitForCopyWrites(publicKey: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.name), ["Alicia"])
    }

    func testASaveDuringASignOutPublishesNothing() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        await io.beginSignOut()
        let store = newProfileStore(io)

        do {
            try await store.save(newProfile(), expectedIdentity: newKey)
            XCTFail("Expected identityChanged")
        } catch PubkyServiceError.identityChanged {}

        let published = await io.published
        XCTAssertTrue(published.isEmpty)
        let writes = await io.copyWrites
        XCTAssertTrue(writes.isEmpty)
    }

    func testTheLastTagRemovedFromAProfileHeldOnlyByBitkitIsWrittenBeforeTheSaveReturns() async throws {
        var stored = newProfile()
        stored.tags = ["friend"]
        let io = ProfileIOStub(copy: .success(stored))
        await io.failNextPublish(URLError(.notConnectedToInternet))
        let store = newProfileStore(io)
        let loaded = try await store.load(publicKey: newKey)
        XCTAssertNil(loaded.revision, "The move to pubky.app failed")
        XCTAssertEqual(loaded.tags, ["friend"])

        try await assertSaveWaitsForItsCopy(store, io, newProfile())

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.tags), [[]])
    }

    func testTheCopyOfADeletedProfileWithTagsIsReplacedBeforeTheSaveReturns() async throws {
        var earlier = newProfile()
        earlier.tags = ["friend"]
        let existing = PubkyProfileSnapshot(
            publicKey: newKey,
            profile: BitkitCore.PubkyProfile(name: "Alice", bio: nil, image: nil, links: [], status: nil),
            revision: "r0",
            fetchedAt: ""
        )
        let io = ProfileIOStub(copy: .success(earlier), pubkyProfile: existing)
        let store = newProfileStore(io)
        _ = try await store.load(publicKey: newKey)
        await io.changeElsewhere(to: nil)
        do {
            _ = try await store.load(publicKey: newKey)
            XCTFail("Expected profileNotFound")
        } catch PubkyServiceError.profileNotFound {}
        // The first load wrote the copy once itself.
        let writesBeforeSave = await io.copyWrites.count

        try await assertSaveWaitsForItsCopy(store, io, newProfile())

        let writes = await io.copyWrites
        XCTAssertEqual(writes.dropFirst(writesBeforeSave).map(\.tags), [[]])
    }

    func testAProfileCreatedAfterItsTaggedCopyWasDeletedIsSavedBeforeItsCopyIsWritten() async throws {
        var earlier = newProfile()
        earlier.tags = ["friend"]
        let existing = PubkyProfileSnapshot(
            publicKey: newKey,
            profile: BitkitCore.PubkyProfile(name: "Alice", bio: nil, image: nil, links: [], status: nil),
            revision: "r0",
            fetchedAt: ""
        )
        let io = ProfileIOStub(copy: .success(earlier), pubkyProfile: existing)
        let store = newProfileStore(io)
        _ = try await store.load(publicKey: newKey)
        try await store.deleteProfile(expectedIdentity: newKey, keepPubkyAppProfile: false)
        let writesBeforeSave = await io.copyWrites.count
        let copyWrite = await io.holdNextCopyWrite()

        let data = newProfile()

        let saved = expectation(description: "The save returns while the copy is being written")
        let saving = Task {
            try await store.save(data, expectedIdentity: newKey)
            saved.fulfill()
        }
        await fulfillment(of: [saved], timeout: 2)

        copyWrite.open()
        try await saving.value
        await store.waitForCopyWrites(publicKey: newKey)
        let writes = await io.copyWrites
        XCTAssertEqual(writes.dropFirst(writesBeforeSave).map(\.tags), [[]])
    }

    private actor Returned {
        private(set) var isSet = false
        func set() {
            isSet = true
        }
    }

    private func assertSaveWaitsForItsCopy(_ store: PubkyAppProfileStore, _ io: ProfileIOStub, _ data: PubkyProfileData) async throws {
        let copyWrite = await io.holdNextCopyWrite()
        let returned = Returned()
        let saving = Task {
            try await store.save(data, expectedIdentity: newKey)
            await returned.set()
        }
        for _ in 0 ..< 200 {
            if await !io.published.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Time for a save that didn't wait to return.
        try await Task.sleep(for: .milliseconds(200))
        let returnedWhileHeld = await returned.isSet
        XCTAssertFalse(returnedWhileHeld, "The save waits for the copy")
        copyWrite.open()
        try await saving.value
    }

    func testAnEditRightAfterCreationIsNotOverwrittenByTheOlderCopy() async throws {
        let io = ProfileIOStub(copy: .success(nil))
        let firstWrite = await io.holdNextCopyWrite()
        let store = newProfileStore(io)
        let data = newProfile()
        try await store.save(data, expectedIdentity: newKey)
        let saved = try await store.savedProfile(saveId: XCTUnwrap(data.saveId))
        let created = try XCTUnwrap(saved)

        var edit = PubkyProfileData.from(profile: created)
        edit.baseRevision = created.revision
        edit.name = "Alicia"
        let form = edit
        let editing = Task { try await store.save(form, expectedIdentity: newKey) }
        for _ in 0 ..< 200 {
            if await io.published.count == 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Time for an edit that didn't wait to write its copy.
        try await Task.sleep(for: .milliseconds(200))
        let writesWhileHeld = await io.copyWrites
        XCTAssertTrue(writesWhileHeld.isEmpty, "The edit's copy waits for the older one")

        firstWrite.open()
        try await editing.value
        await store.waitForCopyWrites(publicKey: newKey)
        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.name), ["Alice", "Alicia"])
    }

    func testCreatingOverAnExistingProfileIsRefusedAndItsReloadedFormSaves() async throws {
        let existing = PubkyProfileSnapshot(
            publicKey: newKey,
            profile: BitkitCore.PubkyProfile(name: "Bob", bio: nil, image: nil, links: [], status: nil),
            revision: "r0",
            fetchedAt: ""
        )
        let io = ProfileIOStub(copy: .success(nil), pubkyProfile: existing)
        let store = newProfileStore(io)

        do {
            try await store.save(newProfile(), expectedIdentity: newKey)
            XCTFail("Expected changedElsewhere")
        } catch PubkyAppProfileError.changedElsewhere {}
        let profileReads = await io.profileReads
        XCTAssertEqual(profileReads, 1, "Only the reload after the refusal")
        let refusedWrites = await io.copyWrites
        XCTAssertTrue(refusedWrites.isEmpty)

        let loaded = try await store.load(publicKey: newKey)
        XCTAssertEqual(loaded.name, "Bob")
        var form = PubkyProfileData.from(profile: loaded)
        form.baseRevision = loaded.revision
        form.name = "Alice"
        try await store.save(form, expectedIdentity: newKey)
        let published = await io.published
        XCTAssertEqual(published.map(\.revision), ["r0"])
    }

    private func renamedElsewhere() -> PubkyProfileSnapshot {
        PubkyProfileSnapshot(
            publicKey: newKey,
            profile: BitkitCore.PubkyProfile(name: "Alicia", bio: nil, image: nil, links: [], status: nil),
            revision: "r0",
            fetchedAt: ""
        )
    }

    private func copy(name: String = "Alice", tags: [String]) -> PubkyProfileData {
        PubkyProfileData(name: name, bio: "", image: nil, links: [], tags: tags)
    }

    func testALoadKeepsTheTagsAnotherDeviceSavesBetweenItsReads() async throws {
        let io = ProfileIOStub(copy: .success(copy(tags: ["old"])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: ["new"]))
        profileRead.answer.open()
        let loaded = try await loading.value

        XCTAssertEqual(loaded.name, "Alicia")
        XCTAssertEqual(loaded.tags, ["new"])
        XCTAssertFalse(loaded.tagsUnread)
        let writes = await io.copyWrites
        XCTAssertTrue(writes.isEmpty)
    }

    /// The copy already has the name pubky.app shows, so no load writes to it.
    func testARenameKeepsTheTagsAnotherDeviceSavedSinceTheCopyWasRead() async throws {
        for moment in ["during the load", "during a later load", "during a later load, as the first copy", "after the load"] {
            let first = moment.hasSuffix("first copy") ? nil : copy(name: "Alicia", tags: ["old"])
            let io = ProfileIOStub(copy: .success(first), pubkyProfile: renamedElsewhere())
            let store = newProfileStore(io)
            var loaded: Bitkit.PubkyProfile
            if moment == "during the load" {
                loaded = try await loadWhileTheCopyChanges(store, io)
            } else {
                loaded = try await store.load(publicKey: newKey)
                if moment.hasPrefix("during a later load") {
                    loaded = try await loadWhileTheCopyChanges(store, io)
                } else {
                    await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: ["new"]))
                }
            }

            var form = openedForm(loaded)
            form.name = "Alice B"
            try await store.save(form, expectedIdentity: newKey)

            let writes = await io.copyWrites
            XCTAssertEqual(writes.map(\.tags), [["new"]], moment)
            XCTAssertEqual(writes.map(\.name), ["Alice B"], moment)
        }
    }

    /// The other device doesn't know of the move, so its copy lacks the picture.
    func testAPictureStillToMoveStaysWhenAnotherDeviceWritesTheCopyWithoutIt() async throws {
        let picture = "pubky://\(newKey)/pub/paykit/files/avatar.jpg"
        for (isSignedIn, isUnread) in [(false, false), (true, false), (false, true)] {
            let message = "Signed in: \(isSignedIn), its last load can't read the copy: \(isUnread)"
            UserDefaults.standard.set([newKey], forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
            var old = copy(tags: ["old"])
            old.image = picture
            let io = ProfileIOStub(copy: .success(old), pubkyProfile: renamedElsewhere())
            let moves = OSAllocatedUnfairLock<[String]>(initialState: [])
            var profileIO = io.profileIO(signedIn: isSignedIn ? newKey : nil)
            profileIO.fetchAvatar = { uri in
                moves.withLock { $0.append(uri) }
                throw URLError(.notConnectedToInternet)
            }
            let store = PubkyAppProfileStore(profileIO: profileIO)
            var loaded = try await store.load(publicKey: newKey)
            XCTAssertEqual(loaded.imageUrl, picture, message)

            await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: ["new"]))
            if isUnread {
                await io.failNextCopyRead(URLError(.notConnectedToInternet))
                loaded = try await store.load(publicKey: newKey)
                XCTAssertTrue(loaded.tagsUnread, message)
            } else {
                for _ in 0 ..< 2 {
                    loaded = try await store.load(publicKey: newKey)
                    XCTAssertEqual(loaded.imageUrl, picture, message)
                }
            }
            XCTAssertEqual(moves.withLock { $0 }, isSignedIn ? [picture, picture, picture] : [], message)
            XCTAssertEqual(UserDefaults.standard.stringArray(forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey), [newKey], message)

            var form = openedForm(loaded)
            form.name = "Alice B"
            try await store.save(form, expectedIdentity: newKey)
            let writes = await io.copyWrites
            XCTAssertEqual(writes.map(\.image), [picture], message)
            XCTAssertEqual(writes.map(\.tags), [["new"]], message)
        }
    }

    func testAPictureStillToMoveIsNotKeptForTheProfileAfterADeletedOne() async throws {
        for isDeletedHere in [true, false] {
            let message = "Deleted here: \(isDeletedHere)"
            UserDefaults.standard.set([newKey], forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
            var old = copy(tags: [])
            old.image = "pubky://\(newKey)/pub/paykit/files/avatar.jpg"
            let io = ProfileIOStub(copy: .success(old), pubkyProfile: renamedElsewhere())
            // Signed out, so no load tries the move.
            let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: nil))
            let loaded = try await store.load(publicKey: newKey)
            XCTAssertEqual(loaded.imageUrl, old.image, message)

            if isDeletedHere {
                try await store.deleteProfile(expectedIdentity: newKey, keepPubkyAppProfile: false)
            } else {
                await io.changeElsewhere(to: nil)
                do {
                    _ = try await store.load(publicKey: newKey)
                    XCTFail("The profile was deleted elsewhere")
                } catch PubkyServiceError.profileNotFound {}
            }

            // Another device creates a new one without a picture.
            await io.changeElsewhere(to: renamedElsewhere())
            await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: []))
            let created = try await store.load(publicKey: newKey)
            XCTAssertNil(created.imageUrl, message)
        }
    }

    func testALoadFromBeforeADeletionRemembersNoPictureToMove() async throws {
        UserDefaults.standard.set([newKey], forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
        var old = copy(tags: [])
        old.image = "pubky://\(newKey)/pub/paykit/files/avatar.jpg"
        let io = ProfileIOStub(copy: .success(old), pubkyProfile: renamedElsewhere())
        // Signed out, so no load tries the move.
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: nil))
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        try await store.deleteProfile(expectedIdentity: newKey, keepPubkyAppProfile: false)
        // Another device creates a new one without a picture.
        await io.changeElsewhere(to: renamedElsewhere())
        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: []))
        profileRead.answer.open()
        _ = try await loading.value

        let created = try await store.load(publicKey: newKey)
        XCTAssertNil(created.imageUrl)
    }

    func testASaveFromBeforeADeletionRemembersNoPictureToMove() async throws {
        UserDefaults.standard.set([newKey], forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
        var old = copy(tags: [])
        old.image = "pubky://\(newKey)/pub/paykit/files/avatar.jpg"
        let io = ProfileIOStub(copy: .success(old), pubkyProfile: renamedElsewhere())
        var profileIO = io.profileIO(signedIn: newKey)
        profileIO.fetchAvatar = { _ in throw URLError(.notConnectedToInternet) }
        let store = PubkyAppProfileStore(profileIO: profileIO)
        var form = try await openedForm(store.load(publicKey: newKey))
        XCTAssertEqual(form.image, old.image)
        form.name = "Alice B"
        let edit = form
        let copyRead = await io.holdNextCopyRead()
        let saving = Task { try await store.save(edit, expectedIdentity: newKey) }
        await fulfillment(of: [copyRead.reached], timeout: 2)

        try await store.deleteProfile(expectedIdentity: newKey, keepPubkyAppProfile: false)
        copyRead.answer.open()
        try await saving.value

        // Another device creates a new one without a picture.
        await io.changeElsewhere(to: renamedElsewhere())
        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: []))
        let created = try await store.load(publicKey: newKey)
        XCTAssertNil(created.imageUrl)
    }

    func testAPictureStillToMoveIsForgottenWhenTheAnswerToItsDeletionIsLost() async throws {
        let picture = "pubky://\(newKey)/pub/paykit/files/avatar.jpg"
        for document in ["profile", "copy"] {
            UserDefaults.standard.set([newKey], forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
            var old = copy(tags: [])
            old.image = picture
            let io = ProfileIOStub(copy: .success(old), pubkyProfile: renamedElsewhere())
            let moves = OSAllocatedUnfairLock<[String]>(initialState: [])
            var profileIO = io.profileIO(signedIn: newKey)
            profileIO.fetchAvatar = { uri in
                moves.withLock { $0.append(uri) }
                throw URLError(.notConnectedToInternet)
            }
            let store = PubkyAppProfileStore(profileIO: profileIO)
            _ = try await store.load(publicKey: newKey)
            XCTAssertEqual(moves.withLock { $0 }, [picture], document)

            await io.loseNextDeleteAnswer(of: document, URLError(.networkConnectionLost))
            do {
                try await store.deleteProfile(expectedIdentity: newKey, keepPubkyAppProfile: false)
                XCTFail("The answer is lost, \(document)")
            } catch is URLError {}

            // Another device creates a new one without a picture.
            await io.changeElsewhere(to: renamedElsewhere())
            await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: []))
            let created = try await store.load(publicKey: newKey)
            XCTAssertNil(created.imageUrl, document)
            XCTAssertEqual(moves.withLock { $0 }, [picture], document)
        }
    }

    func testAPictureStillToMoveStaysWhenItsDeletionIsRefused() async throws {
        UserDefaults.standard.set([newKey], forKey: PubkyAppProfileStore.pubkyAppAvatarPendingKey)
        var old = copy(tags: [])
        old.image = "pubky://\(newKey)/pub/paykit/files/avatar.jpg"
        let io = ProfileIOStub(copy: .success(old), pubkyProfile: renamedElsewhere())
        // Signed out, so no load tries the move.
        let store = PubkyAppProfileStore(profileIO: io.profileIO(signedIn: nil))
        _ = try await store.load(publicKey: newKey)

        await io.failNextDelete(PubkyError.ConcurrentUpdate(reason: "Pubky profile changed since it was read"))
        do {
            try await store.deleteProfile(expectedIdentity: newKey, keepPubkyAppProfile: false)
            XCTFail("The deletion is refused")
        } catch PubkyError.ConcurrentUpdate {}

        // Another device writes the copy without the picture.
        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: []))
        let loaded = try await store.load(publicKey: newKey)
        XCTAssertEqual(loaded.imageUrl, old.image)
    }

    /// Another device adds a tag while the profile, of which nothing was left, is created again.
    func testASaveOfADeletedProfileKeepsATagAddedToItsCopyMeanwhile() async throws {
        let io = ProfileIOStub(copy: .success(copy(tags: ["theirs"])))
        let store = newProfileStore(io)
        var form = newProfile()
        form.tags = ["old"]
        form.baseTags = []

        try await store.save(form, expectedIdentity: newKey)

        let saved = try await io.currentCopy()
        XCTAssertEqual(saved?.tags, ["theirs", "old"])
    }

    func testASaveOfTheCopyAFailedDeletionLeftKeepsTagsAddedSinceItWasRead() async throws {
        UserDefaults.standard.set(newKey, forKey: "pubky_profile_deletion")
        let io = ProfileIOStub(copy: .success(copy(tags: ["old"])))
        let store = newProfileStore(io)
        var form = try await openedForm(store.load(publicKey: newKey))
        XCTAssertNil(form.baseRevision)

        await io.changeCopyElsewhere(to: copy(tags: ["old", "theirs"]))
        form.tags = ["old", "mine"]
        try await store.save(form, expectedIdentity: newKey)

        let saved = try await io.currentCopy()
        XCTAssertEqual(saved?.tags, ["old", "theirs", "mine"])
    }

    func testASaveChangesOnlyTheTagsItsFormChanged() async throws {
        let io = ProfileIOStub(copy: .success(copy(name: "Alicia", tags: ["a", "b", "c"])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        var form = try await openedForm(store.load(publicKey: newKey))
        // Another device removes "b" and adds "d", this one removes "c" and adds "e".
        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: ["a", "c", "d"]))
        form.tags = ["a", "b", "e"]

        try await store.save(form, expectedIdentity: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.tags), [["a", "d", "e"]])
    }

    func testASaveStoresItsTagsAsTheyAreWhereNoOtherDeviceChangedThem() async throws {
        let io = ProfileIOStub(copy: .success(copy(name: "Alicia", tags: ["a", "b", "b"])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        var form = try await openedForm(store.load(publicKey: newKey))
        form.tags = ["b", "a"]

        try await store.save(form, expectedIdentity: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.tags), [["b", "a"]])
    }

    func testASaveThatCantReadTheStoredTagsWritesNoneAndReportsOnlyAChange() async throws {
        let cases: [(tags: [String], triedTags: Set<String>, isReported: Bool)] = [
            (["old"], [], false), ([], [], true), (["old"], ["new"], true),
        ]
        for (tags, triedTags, isReported) in cases {
            let io = ProfileIOStub(copy: .success(copy(name: "Alicia", tags: ["old"])), pubkyProfile: renamedElsewhere())
            let store = newProfileStore(io)
            var form = try await openedForm(store.load(publicKey: newKey))
            form.name = "Alice B"
            form.tags = tags
            form.triedTags = triedTags

            await io.failNextCopyRead(URLError(.notConnectedToInternet))
            let isChangeReported = try await isReportedAsUnsaved(form, by: store)

            XCTAssertEqual(isChangeReported, isReported)
            let writes = await io.copyWrites
            XCTAssertTrue(writes.isEmpty)
            let published = await io.published
            XCTAssertEqual(published.map(\.update.name), ["Alice B"])
        }
    }

    /// The first try fails, though its tags can be stored, and another device adds "theirs" before the next one.
    func testARetryKeepsTheTagsAnotherDeviceAdded() async throws {
        let cases: [(tried: [String], isStored: Bool, retried: [String], expected: [String])] = [
            (["old", "new"], false, ["old", "new"], ["old", "theirs", "new"]),
            (["old", "new"], true, ["old", "new"], ["old", "new", "theirs"]),
            (["old", "new"], true, ["old"], ["old", "theirs"]),
            ([], true, ["old"], ["theirs", "old"]),
        ]
        for (tried, isStored, retried, expected) in cases {
            let io = ProfileIOStub(copy: .success(copy(name: "Alicia", tags: ["old"])), pubkyProfile: renamedElsewhere())
            let store = newProfileStore(io)
            var form = try await openedForm(store.load(publicKey: newKey))
            form.tags = tried
            if isStored {
                await io.loseNextCopyAnswer(URLError(.networkConnectionLost))
            } else {
                await io.failNextCopyWrite(URLError(.notConnectedToInternet))
            }
            let isReported = try await isReportedAsUnsaved(form, by: store)
            XCTAssertTrue(isReported)
            let stored = try await io.currentCopy()
            XCTAssertEqual(stored?.tags, isStored ? tried : ["old"])
            await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: (stored?.tags ?? []) + ["theirs"]))

            form.triedTags = PubkyProfileData.changedTags(from: ["old"], to: tried)
            form.tags = retried
            try await store.save(form, expectedIdentity: newKey)

            let saved = try await io.currentCopy()
            XCTAssertEqual(saved?.tags, expected)
        }
    }

    /// The first save's tags are stored, the second's aren't, and both fail. Another device then adds "theirs" and takes out
    /// "gone", before the form is saved as it is.
    func testASaveAfterTwoFailedOnesStoresWhatTheFormShows() async throws {
        let cases: [(isUnread: Bool, copy: [String], first: [String], second: [String], expected: [String])] = [
            (false, ["old", "kept", "gone"], ["kept", "gone"], ["kept", "gone", "old"], ["kept", "theirs", "old"]),
            (false, ["kept", "gone"], ["kept", "gone", "new"], ["kept", "gone"], ["kept", "theirs"]),
            (true, ["kept", "gone"], ["new"], [], ["kept", "theirs"]),
        ]
        for (isUnread, copied, first, second, expected) in cases {
            let io = ProfileIOStub(copy: .success(copy(name: "Alicia", tags: copied)), pubkyProfile: renamedElsewhere())
            let store = newProfileStore(io)
            if isUnread {
                await io.failNextCopyRead(URLError(.notConnectedToInternet))
            }
            let shown = try await store.load(publicKey: newKey)
            await store.waitForCopyWrites(publicKey: newKey)
            XCTAssertEqual(shown.tagsUnread, isUnread)
            var form = openedForm(shown)
            form.baseTagsUnread = isUnread

            form.tags = first
            await io.loseNextCopyAnswer(URLError(.networkConnectionLost))
            try await saveAgain(&form, by: store)
            form.tags = second
            await io.failNextCopyWrite(URLError(.notConnectedToInternet))
            try await saveAgain(&form, by: store)
            let stored = try await io.currentCopy()?.tags ?? []
            XCTAssertEqual(stored, isUnread ? copied + first : first)
            await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: stored.filter { $0 != "gone" } + ["theirs"]))

            try await store.save(form, expectedIdentity: newKey)

            let saved = try await io.currentCopy()
            XCTAssertEqual(saved?.tags, expected)
            let read = try await store.load(publicKey: newKey)
            XCTAssertEqual(read.tags, expected)
        }
    }

    /// The form showed the tags, a load since then couldn't read them, and another device changed them too.
    func testASaveAfterAFailedReadStillGoesByTheTagsItsFormShowed() async throws {
        let cases: [(tags: [String], elsewhere: [String]?, expected: [String])] = [
            (["kept"], ["work", "kept", "theirs"], ["kept", "theirs"]),
            (["work", "kept"], ["kept"], ["kept"]),
            (["work", "kept"], nil, ["work", "kept"]),
        ]
        for isOnPubkyApp in [true, false] {
            for (tags, elsewhere, expected) in cases {
                UserDefaults.standard.removeObject(forKey: PubkyAppProfileStore.pubkyAppProfileOwnersKey)
                let io = ProfileIOStub(
                    copy: .success(copy(name: "Alicia", tags: ["work", "kept"])), pubkyProfile: isOnPubkyApp ? renamedElsewhere() : nil
                )
                if !isOnPubkyApp {
                    await io.failNextPublish(URLError(.notConnectedToInternet))
                }
                let store = newProfileStore(io)
                let shown = try await store.load(publicKey: newKey)
                await store.waitForCopyWrites(publicKey: newKey)
                XCTAssertEqual(shown.revision == nil, !isOnPubkyApp)
                var form = openedForm(shown)
                XCTAssertEqual(form.tags, ["work", "kept"])

                await io.failNextCopyRead(URLError(.notConnectedToInternet))
                _ = try? await store.load(publicKey: newKey)
                // As a save that failed meanwhile leaves it.
                form.baseTagsUnread = isOnPubkyApp
                await io.changeCopyElsewhere(to: elsewhere.map { copy(name: "Alicia", tags: $0) })
                form.tags = tags
                try await store.save(form, expectedIdentity: newKey)

                let saved = try await io.currentCopy()
                XCTAssertEqual(saved?.tags, expected)
            }
        }
    }

    /// Saves `form`, whose tags are reported as not saved, and goes on from there as the profile's form does.
    private func saveAgain(_ form: inout PubkyProfileData, by store: PubkyAppProfileStore) async throws {
        do {
            try await store.save(form, expectedIdentity: newKey)
            XCTFail("Expected tagsNotSaved")
        } catch let PubkyAppProfileError.tagsNotSaved(revision) {
            form.baseRevision = revision
            form.triedTags.formUnion(PubkyProfileData.changedTags(from: form.baseTags ?? [], to: form.tags))
        }
    }

    /// A profile that is only in Bitkit's copy is stored, and its copy can't be written then or with the next save.
    func testOnlyAChangedTagOfAProfileStoredWithoutItsCopyIsReported() async throws {
        for tags in [[], ["friend"]] {
            UserDefaults.standard.removeObject(forKey: PubkyAppProfileStore.pubkyAppProfileOwnersKey)
            let io = ProfileIOStub(copy: .success(copy(tags: ["friend"])))
            await io.failNextPublish(URLError(.notConnectedToInternet))
            let store = newProfileStore(io)
            let shown = try await store.load(publicKey: newKey)
            XCTAssertNil(shown.revision, "The move to pubky.app failed")
            var form = PubkyProfileData.from(profile: shown)
            form.baseTags = shown.tags
            form.tags = tags
            form.saveId = UUID()

            await io.failNextCopyWrite(URLError(.notConnectedToInternet))
            let isReported = try await isReportedAsUnsaved(form, by: store)
            XCTAssertEqual(isReported, tags.isEmpty)
            let stored = try await store.savedProfile(saveId: XCTUnwrap(form.saveId))

            form.baseRevision = try XCTUnwrap(stored?.revision)
            if isReported {
                form.triedTags = ["friend"]
            } else {
                form.baseTags = tags
            }
            await io.failNextCopyWrite(URLError(.notConnectedToInternet))
            let isReportedAgain = try await isReportedAsUnsaved(form, by: store)
            XCTAssertEqual(isReportedAgain, tags.isEmpty)
        }
    }

    private func isReportedAsUnsaved(_ form: PubkyProfileData, by store: PubkyAppProfileStore) async throws -> Bool {
        do {
            try await store.save(form, expectedIdentity: newKey)
            return false
        } catch PubkyAppProfileError.tagsNotSaved {
            return true
        }
    }

    /// Another device replaces the tag "old" with "new" after the load read the copy.
    private func loadWhileTheCopyChanges(_ store: PubkyAppProfileStore, _ io: ProfileIOStub) async throws -> Bitkit.PubkyProfile {
        let key = newKey
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: key) }
        await fulfillment(of: [profileRead.reached], timeout: 2)
        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: ["new"]))
        profileRead.answer.open()
        return try await loading.value
    }

    private func openedForm(_ loaded: Bitkit.PubkyProfile) -> PubkyProfileData {
        var form = PubkyProfileData.from(profile: loaded)
        form.baseRevision = loaded.revision
        form.baseTagsUnread = loaded.tagsUnread
        form.baseTags = loaded.tags
        return form
    }

    func testALoadWhoseCopyKeepsChangingWritesNoneAndHasItsTagsUnread() async throws {
        let profile = renamedElsewhere()
        let copyStore = ChangingProfileCopyStub()
        let key = newKey
        let store = PubkyAppProfileStore(profileIO: .init(
            currentPublicKey: { key },
            fetchPubkyProfile: { _ in profile },
            publishPubkyProfile: { _, _, _ in profile },
            fetchBitkitProfile: { _ in await copyStore.fetch() },
            publishBitkitProfile: { _, _, _ in XCTFail("A changed copy is not written over") },
            deletePubkyProfile: { _, _ in XCTFail("A load deletes nothing") },
            deleteBitkitProfile: { _ in XCTFail("A load deletes nothing") },
            reauthenticate: { _ in XCTFail("The session has not ended") },
            admitSignIn: { 0 }
        ))

        let loaded = try await store.load(publicKey: key)

        XCTAssertEqual(loaded.tags, [])
        XCTAssertTrue(loaded.tagsUnread)
    }

    func testALoadUpdatesACopyThatIsUnchanged() async throws {
        let io = ProfileIOStub(copy: .success(copy(tags: ["old"])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)

        let loaded = try await store.load(publicKey: newKey)

        XCTAssertEqual(loaded.tags, ["old"])
        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.name), ["Alicia"])
        XCTAssertEqual(writes.map(\.tags), [["old"]])
    }

    func testALoadWritesNoCopyWhenItCannotReadItAgain() async throws {
        let io = ProfileIOStub(copy: .success(copy(tags: ["old"])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        await io.failNextCopyRead(URLError(.notConnectedToInternet))
        profileRead.answer.open()
        let loaded = try await loading.value

        XCTAssertEqual(loaded.tags, [])
        XCTAssertTrue(loaded.tagsUnread)
        let writes = await io.copyWrites
        XCTAssertTrue(writes.isEmpty)
    }

    func testARenameAfterACopyThatCouldNotBeReadAgainKeepsTagsAddedElsewhere() async throws {
        let io = ProfileIOStub(copy: .success(copy(tags: ["old"])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        // Another device saves a new tag in place of the old one with its name, and the second read fails
        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: ["new"]))
        await io.failNextCopyRead(URLError(.notConnectedToInternet))
        profileRead.answer.open()
        let loaded = try await loading.value

        var edit = PubkyProfileData.from(profile: loaded)
        edit.baseRevision = loaded.revision
        edit.baseTagsUnread = loaded.tagsUnread
        edit.name = "Alice B"
        try await store.save(edit, expectedIdentity: newKey)
        await store.waitForCopyWrites(publicKey: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.name), ["Alice B"])
        XCTAssertEqual(writes.map(\.tags), [["new"]])
    }

    func testARemovedTagThatWasNotSavedIsReportedThoughALaterLoadCouldNotReadTheTags() async throws {
        let io = ProfileIOStub(copy: .success(copy(tags: ["old"])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let shown = try await store.load(publicKey: newKey)
        var edit = PubkyProfileData.from(profile: shown)
        edit.baseRevision = shown.revision
        edit.baseTagsUnread = shown.tagsUnread
        edit.baseTags = shown.tags
        XCTAssertEqual(edit.tags, ["old"])

        // The form is open while another load can't read the copy again.
        await io.changeCopyElsewhere(to: copy(tags: ["old"]))
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)
        await io.failNextCopyRead(URLError(.notConnectedToInternet))
        profileRead.answer.open()
        let unread = try await loading.value
        XCTAssertTrue(unread.tagsUnread)

        edit.tags = []
        await io.failNextCopyWrite(URLError(.notConnectedToInternet))
        do {
            try await store.save(edit, expectedIdentity: newKey)
            XCTFail("Expected tagsNotSaved")
        } catch PubkyAppProfileError.tagsNotSaved {}

        // The next save takes it out.
        try await store.save(edit, expectedIdentity: newKey)
        let writes = await io.copyWrites
        XCTAssertEqual(writes.last?.tags, [])
    }

    func testATagPutBackAfterItsRemovalWasTakenIsReportedWhenNotSaved() async throws {
        let io = ProfileIOStub(copy: .success(copy(tags: ["old"])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let shown = try await store.load(publicKey: newKey)
        await store.waitForCopyWrites(publicKey: newKey)
        var edit = PubkyProfileData.from(profile: shown)
        edit.baseRevision = shown.revision
        edit.baseTagsUnread = shown.tagsUnread
        edit.baseTags = shown.tags

        edit.tags = []
        await io.loseNextCopyAnswer(URLError(.networkConnectionLost))
        do {
            try await store.save(edit, expectedIdentity: newKey)
            XCTFail("Expected tagsNotSaved")
        } catch let PubkyAppProfileError.tagsNotSaved(revision) {
            edit.baseRevision = revision
            edit.triedTags = ["old"]
        }
        let read = try await store.load(publicKey: newKey)
        XCTAssertEqual(read.tags, [])

        // The form puts the tag back, and that save fails for good.
        edit.tags = ["old"]
        await io.failNextCopyWrite(URLError(.notConnectedToInternet))
        do {
            try await store.save(edit, expectedIdentity: newKey)
            XCTFail("Expected tagsNotSaved")
        } catch PubkyAppProfileError.tagsNotSaved {}
    }

    func testARenameDoesNotReportTagsThatALaterLoadRead() async throws {
        let io = ProfileIOStub(copy: .success(copy(tags: ["old"])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)
        await io.failNextCopyRead(URLError(.notConnectedToInternet))
        profileRead.answer.open()
        let shown = try await loading.value
        XCTAssertTrue(shown.tagsUnread)
        var edit = PubkyProfileData.from(profile: shown)
        edit.baseRevision = shown.revision
        edit.baseTagsUnread = shown.tagsUnread
        edit.baseTags = shown.tags

        // The form is open while another load reads them.
        let read = try await store.load(publicKey: newKey)
        await store.waitForCopyWrites(publicKey: newKey)
        XCTAssertEqual(read.tags, ["old"])
        XCTAssertFalse(read.tagsUnread)

        edit.name = "Alice B"
        await io.failNextCopyWrite(URLError(.notConnectedToInternet))
        try await store.save(edit, expectedIdentity: newKey)

        // The next load still has them.
        let later = try await store.load(publicKey: newKey)
        XCTAssertEqual(later.tags, ["old"])
    }

    func testARenameOfAProfileWithoutTagsDoesNotReportTagsThoughALaterLoadCouldNotReadThem() async throws {
        let io = ProfileIOStub(copy: .success(copy(tags: [])), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let shown = try await store.load(publicKey: newKey)
        var edit = PubkyProfileData.from(profile: shown)
        edit.baseRevision = shown.revision
        edit.baseTagsUnread = shown.tagsUnread
        edit.baseTags = shown.tags

        // The form is open while another load can't read the copy.
        await io.failNextCopyRead(URLError(.notConnectedToInternet))
        let unread = try await store.load(publicKey: newKey)
        XCTAssertTrue(unread.tagsUnread)

        edit.name = "Alice B"
        await io.failNextCopyWrite(URLError(.notConnectedToInternet))
        try await store.save(edit, expectedIdentity: newKey)
    }

    func testALoadShowsTheTagsOfACopySavedAfterItFoundNone() async throws {
        let io = ProfileIOStub(copy: .success(nil), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: ["work"]))
        profileRead.answer.open()
        let loaded = try await loading.value

        XCTAssertEqual(loaded.tags, ["work"])
        XCTAssertFalse(loaded.tagsUnread)
    }

    func testARenameKeepsTheTagsOfACopySavedAfterALoadThatFoundNone() async throws {
        let io = ProfileIOStub(copy: .success(nil), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let loaded = try await store.load(publicKey: newKey)
        XCTAssertTrue(loaded.tagsUnread)

        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: ["work"]))
        var edit = PubkyProfileData.from(profile: loaded)
        edit.baseRevision = loaded.revision
        edit.baseTagsUnread = loaded.tagsUnread
        edit.name = "Alice B"
        try await store.save(edit, expectedIdentity: newKey)
        await store.waitForCopyWrites(publicKey: newKey)

        let writes = await io.copyWrites
        XCTAssertEqual(writes.map(\.tags), [["work"]])
    }

    func testALoadDoesNotWriteOverACopyThatOnlyItsSecondLookFound() async throws {
        let io = ProfileIOStub(copy: .success(nil), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        await io.changeCopyElsewhere(to: copy(name: "Newer", tags: ["work"]))
        profileRead.answer.open()
        let loaded = try await loading.value

        XCTAssertEqual(loaded.tags, ["work"])
        let writes = await io.copyWrites
        XCTAssertTrue(writes.isEmpty)
    }

    func testALoadLooksAgainThoughAnOverlappingLoadRememberedTheRevision() async throws {
        let io = ProfileIOStub(copy: .success(nil), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let profileRead = await io.holdNextProfileRead()
        let loading = Task { try await store.load(publicKey: newKey) }
        await fulfillment(of: [profileRead.reached], timeout: 2)

        _ = try await store.load(publicKey: newKey)
        await io.changeCopyElsewhere(to: copy(name: "Alicia", tags: ["work"]))
        profileRead.answer.open()
        let loaded = try await loading.value

        XCTAssertEqual(loaded.tags, ["work"])
    }

    func testAProfileWithoutACopyHasItsTagsReadOnceLoadedAgain() async throws {
        let io = ProfileIOStub(copy: .success(nil), pubkyProfile: renamedElsewhere())
        let store = newProfileStore(io)
        let first = try await store.load(publicKey: newKey)
        XCTAssertTrue(first.tagsUnread)

        let second = try await store.load(publicKey: newKey)
        XCTAssertFalse(second.tagsUnread)
    }

    private let base = Bitkit.PubkyProfile(
        publicKey: "pubkytest",
        name: "Alice",
        bio: "Bio",
        imageUrl: "pubky://test/pub/pubky.app/files/0000000000000",
        links: [Bitkit.PubkyProfileLink(label: "X", url: "https://x.com/alice")],
        status: "away"
    )

    private func data(name: String = "Alice", bio: String = "Bio", image: String? = nil, links: [PubkyProfileData.Link]? = nil)
        -> PubkyProfileData
    {
        PubkyProfileData(
            name: name,
            bio: bio,
            image: image ?? base.imageUrl,
            links: links ?? [.init(label: "X", url: "https://x.com/alice")],
            tags: []
        )
    }

    func testUnchangedFieldsAreLeftOut() {
        let update = PubkyAppProfileStore.update(from: data(name: "Alicia"), base: base)

        XCTAssertEqual(update.name, "Alicia")
        XCTAssertNil(update.bio)
        XCTAssertNil(update.image)
        XCTAssertNil(update.links)
    }

    func testRemovedImageAndLinksAreCleared() {
        var edited = data(links: [])
        edited.image = nil

        let update = PubkyAppProfileStore.update(from: edited, base: base)

        XCTAssertEqual(update.image, "")
        XCTAssertEqual(update.links?.isEmpty, true)
        XCTAssertNil(update.name)
    }

    func testWithoutBaseEveryFieldIsWritten() {
        let update = PubkyAppProfileStore.update(from: data(), base: nil)

        XCTAssertEqual(update.name, "Alice")
        XCTAssertEqual(update.bio, "Bio")
        XCTAssertEqual(update.image, base.imageUrl)
        XCTAssertEqual(update.links?.first?.title, "X")
    }

    func testLinksWithoutSchemeBecomeFullUrls() {
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("example.com"), "https://example.com")
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("alice@example.com"), "mailto:alice@example.com")
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("+49 123 456"), "tel:+49123456")
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("https://x.com/alice"), "https://x.com/alice")
        XCTAssertNil(PubkyAppProfileStore.linkUrl("  "))
    }

    func testFreeTextIsNotMadeALink() {
        XCTAssertNil(PubkyAppProfileStore.linkUrl("my site"))
        XCTAssertNil(PubkyAppProfileStore.linkUrl("12345"))
        XCTAssertNil(PubkyAppProfileStore.linkUrl("a@b"))
        XCTAssertNil(PubkyAppProfileStore.linkUrl("2024-01-01"))
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("555.123.4567"), "tel:5551234567")
        XCTAssertNil(PubkyAppProfileStore.linkUrl("v1.2.3"))
        XCTAssertNil(PubkyAppProfileStore.linkUrl("foo.123"))
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("tel://5551234567"), "tel://5551234567")
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("https://127.1"), "https://127.1")
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("192.168.1.10"), "https://192.168.1.10")
        XCTAssertNil(PubkyAppProfileStore.linkUrl("New York"))
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("medium.com/@alice"), "https://medium.com/@alice")
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("example.com/a@b"), "https://example.com/a@b")
        XCTAssertEqual(PubkyAppProfileStore.linkUrl("0123 456 789"), "tel:0123456789")
    }

    func testOnlyControlCharactersAreFlattened() {
        XCTAssertEqual(PubkyAppProfileStore.singleLine("Builder\nMaker"), "Builder Maker")
        XCTAssertEqual(PubkyAppProfileStore.singleLine("👩\u{200D}💻 می\u{200C}خواهم"), "👩\u{200D}💻 می\u{200C}خواهم")
    }

    func testCapsCountUnicodeScalars() {
        XCTAssertNil(PubkyAppProfileLimits.capped("abc", to: 3))
        XCTAssertEqual(PubkyAppProfileLimits.capped("👩\u{200D}💻x", to: 3), "👩\u{200D}💻")
        XCTAssertFalse(PubkyAppProfileLimits.isValidName("é\u{301}"))
        XCTAssertTrue(PubkyAppProfileLimits.isValidName("e\u{301}e"))
    }

    func testProfileWithoutBaseIsFittedToPubkyAppLimits() {
        let links = (1 ... 6).map { PubkyProfileData.Link(label: "Site \($0)", url: "site\($0).com") }
            + [.init(label: "City", url: "New York")]
        let fitted = PubkyAppProfileStore.fitted(
            PubkyProfileData(
                name: "Alice",
                bio: String(repeating: "b", count: 200),
                image: nil,
                links: [.init(label: "City", url: "New York")] + links,
                tags: []
            )
        )

        XCTAssertEqual(fitted.bio.unicodeScalars.count, 160)
        XCTAssertEqual(fitted.links.count, 5)
        XCTAssertEqual(fitted.links.first?.url, "https://site1.com")
        XCTAssertFalse(fitted.links.contains { $0.label == "City" })
    }

    func testFittedProfileKeepsOnlyLinksSocialV1Accepts() {
        let links: [PubkyProfileData.Link] = [
            .init(label: "Mail", url: "alice@example.com"),
            .init(label: "Phone", url: "+49 123 456"),
            .init(label: "Site", url: "example.com"),
            .init(label: "Upper", url: "Https://example.com"),
            .init(label: "Shout", url: "HTTP://example.com/path"),
        ]
        let fitted = PubkyAppProfileStore.fitted(PubkyProfileData(name: "Alice", bio: "", image: nil, links: links, tags: []))

        XCTAssertEqual(fitted.links.map(\.url), ["https://example.com", "https://example.com", "http://example.com/path"])
        XCTAssertTrue(links.filter(\.url.isWebLink).allSatisfy { link in fitted.links.contains { $0.label == link.label } })
    }

    func testATagSaveWithoutRevisionDoesNotRecreateProfileWhileDeletionIsOpen() async throws {
        // An earlier version's mark doesn't name its pubky. Another pubky's holds nothing back.
        let otherKey = "pubky" + String(repeating: "b", count: 52)
        let marks: [(mark: Any, isOpen: Bool)] = [(true, true), (newKey, true), (otherKey, false)]
        for (mark, isOpen) in marks {
            let message = "Mark: \(mark)"
            UserDefaults.standard.set(mark, forKey: "pubky_profile_deletion")
            let io = ProfileIOStub(copy: .success(newProfile()))
            let store = newProfileStore(io)

            var tagEdit = newProfile()
            tagEdit.tags = ["friend"]
            tagEdit.keepsDeletion = true

            do {
                try await store.save(tagEdit, expectedIdentity: newKey)
                XCTAssertFalse(isOpen, message)
            } catch PubkyServiceError.identityChanged {
                XCTAssertTrue(isOpen, message)
            }

            let publishedAfterTag = await io.published
            XCTAssertEqual(publishedAfterTag.count, isOpen ? 0 : 1, message)
            let copyWritesAfterTag = await io.copyWrites
            XCTAssertEqual(copyWritesAfterTag.count, isOpen ? 0 : 1, message)
            guard isOpen else { continue }

            // Explicit Edit Profile Save (keepsDeletion == false) still recreates the profile.
            var explicitSave = newProfile()
            explicitSave.tags = ["friend"]
            try await store.save(explicitSave, expectedIdentity: newKey)

            let publishedAfterExplicitSave = await io.published
            XCTAssertEqual(publishedAfterExplicitSave.count, 1, message)
        }
    }
}

private actor RestoreProfileCopyStub {
    let copy: PubkyProfileData
    private var isFirstRead = true
    private(set) var publishedTags: [[String]] = []

    init(copy: PubkyProfileData) {
        self.copy = copy
    }

    func fetch() throws -> PubkyProfileData? {
        if isFirstRead {
            isFirstRead = false
            throw URLError(.notConnectedToInternet)
        }
        return copy
    }

    func publish(_ data: PubkyProfileData) {
        publishedTags.append(data.tags)
    }
}

private actor ChangingProfileCopyStub {
    private var reads = 0

    func fetch() -> PubkyProfileData? {
        reads += 1
        return PubkyProfileData(name: "Alice", bio: "", image: nil, links: [], tags: ["tag\(reads)"])
    }
}

final class ProfileWriteGateTests: XCTestCase {
    func testWriteFromBeforeADeletionIsRefused() {
        var gate = ProfileWriteGate()
        let generation = gate.generation("a")

        gate.beginDeletion("a")
        gate.endDeletion("a")

        XCTAssertThrowsError(try gate.admit("a", generation: generation))
        XCTAssertNoThrow(try gate.admit("a", generation: gate.generation("a")))
    }

    func testNoWriteIsAdmittedDuringADeletion() {
        var gate = ProfileWriteGate()

        gate.beginDeletion("a")
        let startedDuring = gate.generation("a")

        XCTAssertThrowsError(try gate.admit("a", generation: startedDuring))
        gate.endDeletion("a")
        XCTAssertThrowsError(try gate.admit("a", generation: startedDuring))
        XCTAssertNoThrow(try gate.admit("b", generation: gate.generation("b")))
    }

    func testCopyRefreshFromBeforeASaveIsRefused() {
        var gate = ProfileWriteGate()
        let readBeforeSave = gate.copyEpoch("a")

        gate.beginSave("a")
        gate.endSave("a")

        XCTAssertFalse(gate.mayRefreshCopy("a", epoch: readBeforeSave))
        XCTAssertTrue(gate.mayRefreshCopy("a", epoch: gate.copyEpoch("a")))
    }

    func testNoCopyRefreshDuringASave() {
        var gate = ProfileWriteGate()

        gate.beginSave("a")
        let readDuringSave = gate.copyEpoch("a")

        XCTAssertFalse(gate.mayRefreshCopy("a", epoch: readDuringSave))
        gate.endSave("a")
        XCTAssertFalse(gate.mayRefreshCopy("a", epoch: readDuringSave))
        XCTAssertTrue(gate.mayRefreshCopy("b", epoch: gate.copyEpoch("b")))
    }

    func testNoCopyRefreshDuringOverlappingSaves() {
        var gate = ProfileWriteGate()

        gate.beginSave("a")
        gate.beginSave("a")
        let readDuringSaves = gate.copyEpoch("a")

        XCTAssertFalse(gate.mayRefreshCopy("a", epoch: readDuringSaves))
        gate.endSave("a")
        XCTAssertFalse(gate.mayRefreshCopy("a", epoch: readDuringSaves))
        gate.endSave("a")
        XCTAssertFalse(gate.mayRefreshCopy("a", epoch: readDuringSaves))
        XCTAssertTrue(gate.mayRefreshCopy("a", epoch: gate.copyEpoch("a")))
    }

    func testDeletionWaitsForWritesUnderWay() async throws {
        actor Box {
            var gate = ProfileWriteGate()
            var settled = false
            func admit() throws {
                try gate.admit("a", generation: gate.generation("a"))
            }

            func end() {
                gate.end("a")
            }

            func delete() async {
                gate.beginDeletion("a")
                if gate.hasWritesInFlight("a") {
                    await withCheckedContinuation { gate.onWritesSettled("a", $0) }
                }
                settled = true
            }
        }
        let box = Box()
        try await box.admit()
        try await box.admit()
        let deletion = Task { await box.delete() }

        await box.end()
        try await Task.sleep(nanoseconds: 50_000_000)
        let settledEarly = await box.settled
        XCTAssertFalse(settledEarly)

        await box.end()
        await deletion.value
        let settled = await box.settled
        XCTAssertTrue(settled)
    }
}
