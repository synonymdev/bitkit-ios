import Foundation
import Paykit

enum PubkyAppProfileError: LocalizedError {
    /// The pubky.app profile changed since Bitkit loaded it, so the save was not applied.
    case changedElsewhere
    /// The other fields were saved at `revision`, but the tag change was not.
    case tagsNotSaved(revision: String)

    var errorDescription: String? {
        switch self {
        case .changedElsewhere: t("profile__edit_changed_error")
        case .tagsNotSaved: t("profile__edit_tags_error")
        }
    }
}

/// Orders profile writes with profile deletion per identity. A deletion refuses every write until it ends and every
/// later write of a load or save that started before it, and waits for the writes already under way. A load refreshes
/// the Paykit copy only when no save started since it read the copy, so it never writes back tags a save replaced.
struct ProfileWriteGate {
    private var generations: [String: Int] = [:]
    private var copyEpochs: [String: Int] = [:]
    private var savesRunning: [String: Int] = [:]
    private var deleting: Set<String> = []
    private var writesInFlight: [String: Int] = [:]
    private var writesSettled: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// The generation a load or save starts at, which its writes pass to `admit`.
    func generation(_ key: String) -> Int {
        generations[key, default: 0]
    }

    /// Admits a write; pair each admitted write with `end`.
    mutating func admit(_ key: String, generation: Int) throws {
        guard !deleting.contains(key), generations[key, default: 0] == generation else {
            throw PubkyServiceError.identityChanged
        }
        writesInFlight[key, default: 0] += 1
    }

    mutating func end(_ key: String) {
        let remaining = writesInFlight[key, default: 1] - 1
        guard remaining == 0 else {
            writesInFlight[key] = remaining
            return
        }
        writesInFlight[key] = nil
        writesSettled.removeValue(forKey: key)?.forEach { $0.resume() }
    }

    /// Starts a deletion, which then waits until `hasWritesInFlight` is false (`onWritesSettled`) and ends with
    /// `endDeletion`.
    mutating func beginDeletion(_ key: String) {
        generations[key, default: 0] += 1
        deleting.insert(key)
    }

    /// Ends a deletion, moving the generation on again so a load or save that started during it writes nothing either.
    mutating func endDeletion(_ key: String) {
        generations[key, default: 0] += 1
        deleting.remove(key)
    }

    /// The copy epoch a load reads the Paykit copy at; it moves on when a save starts and when it ends.
    func copyEpoch(_ key: String) -> Int {
        copyEpochs[key, default: 0]
    }

    mutating func beginSave(_ key: String) {
        copyEpochs[key, default: 0] += 1
        savesRunning[key, default: 0] += 1
    }

    mutating func endSave(_ key: String) {
        copyEpochs[key, default: 0] += 1
        let remaining = savesRunning[key, default: 1] - 1
        savesRunning[key] = remaining > 0 ? remaining : nil
    }

    /// Whether a load that read the Paykit copy at `epoch` may write it back: no save ran since or was running then.
    func mayRefreshCopy(_ key: String, epoch: Int) -> Bool {
        savesRunning[key, default: 0] == 0 && copyEpochs[key, default: 0] == epoch
    }

    func hasWritesInFlight(_ key: String) -> Bool {
        writesInFlight[key, default: 0] > 0
    }

    mutating func onWritesSettled(_ key: String, _ continuation: CheckedContinuation<Void, Never>) {
        writesSettled[key, default: []].append(continuation)
    }
}

/// The identity's own pubky.app profile, which Bitkit reads and edits directly. A save writes only the fields that differ
/// from the loaded profile, at the revision it was loaded at, so an edit made in pubky.app is never overwritten. Profile
/// tags have no pubky.app field: they live in Bitkit's public Paykit profile copy, which follows each save for other
/// Paykit apps.
actor PubkyAppProfileStore {
    static let shared = PubkyAppProfileStore()

    struct ProfileIO: Sendable {
        let currentPublicKey: @Sendable () async -> String?
        let fetchPaykitProfile: @Sendable (String) async throws -> Paykit.PaykitProfileRecord?
        let fetchPubkyProfile: @Sendable (String) async throws -> Paykit.PubkyProfileSnapshot?
        let publishPubkyProfile: @Sendable (Paykit.PubkyProfileUpdate, String?, String) async throws -> Paykit.PubkyProfileSnapshot
        let publishPaykitProfile: @Sendable (Paykit.PaykitProfile, String) async throws -> Void

        static let live = Self(
            currentPublicKey: { await PubkyService.currentPublicKey() },
            fetchPaykitProfile: { try await PubkyService.fetchPaykitProfile(publicKey: $0) },
            fetchPubkyProfile: { try await PubkyService.fetchPubkyProfileWithRevision(publicKey: $0) },
            publishPubkyProfile: { update, revision, identity in
                try await PubkyService.publishPubkyProfile(update, expectedRevision: revision, expectedIdentity: identity)
            },
            publishPaykitProfile: { try await PubkyService.publishPaykitProfile($0, expectedIdentity: $1) }
        )
    }

    private let profileIO: ProfileIO

    init(profileIO: ProfileIO = .live) {
        self.profileIO = profileIO
    }

    // pubky.app profile limits (pubky-app-specs), applied when moving a Bitkit profile there.
    private static let nameMaxLength = 50
    private static let bioMaxLength = 160
    private static let linksMaxCount = 5
    private static let linkTitleMaxLength = PubkyAppProfileLimits.linkTitleMaxLength
    private static let linkUrlMaxLength = PubkyAppProfileLimits.linkUrlMaxLength
    private static let avatarMaxBytes = PubkyImagePolicy.maxDownloadBytes

    private static let pubkyAppProfileOwnersKey = "pubky_app_profile_owners"

    private static var pubkyAppProfileOwners: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: pubkyAppProfileOwnersKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: pubkyAppProfileOwnersKey) }
    }

    private static let pubkyAppAvatarPendingKey = "pubky_app_avatar_pending"

    /// Identities whose Bitkit avatar is still to be moved to pubky.app, retried on each load.
    private static var pubkyAppAvatarPending: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: pubkyAppAvatarPendingKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: pubkyAppAvatarPendingKey) }
    }

    /// The profile each recently seen revision held, so a save diffs against what its form was built from.
    private var profilesByRevision: [String: [String: PubkyProfile]] = [:]
    private var revisionOrder: [String: [String]] = [:]
    private var savedProfiles: [UUID: PubkyProfile] = [:]
    private var pendingAvatarUris: [String: String] = [:]
    private var tagsUnavailable: Set<String> = []
    /// Moved on each time a load records whether it read the copy, so a save clears `tagsUnavailable` only if no load
    /// set it since the save began.
    private var tagsReadEpochs: [String: Int] = [:]
    private var writeGate = ProfileWriteGate()
    private var copyRefreshes: [String: [UUID: Task<Void, Never>]] = [:]
    private static let rememberedRevisions = 8

    /// Loads the profile. An identity that is signed in and has only a Bitkit profile moves it to pubky.app first; until
    /// that move happens (signed out, or it cannot finish) the Bitkit profile is shown and the next save creates the
    /// pubky.app profile.
    func load(publicKey: String) async throws -> PubkyProfile {
        let key = Self.normalized(publicKey)
        let generation = writeGate.generation(key)
        let copyEpoch = writeGate.copyEpoch(key)
        let paykitData: PubkyProfileData?
        var paykitReadError: Error?
        do {
            paykitData = try await profileIO.fetchPaykitProfile(key).map {
                PubkyProfileData.from(paykitProfile: $0.profile)
            }
            tagsUnavailable.remove(key)
            tagsReadEpochs[key, default: 0] += 1
        } catch {
            Logger.warn("Failed to read Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
            paykitData = nil
            paykitReadError = error
            tagsUnavailable.insert(key)
            tagsReadEpochs[key, default: 0] += 1
        }
        let fetched = try await profileIO.fetchPubkyProfile(key)
        var snapshot = fetched
        let isSignedIn = await isSignedIn(key)
        // Once a pubky.app profile was seen, one missing there was deleted there, so it is not moved back from Bitkit.
        let hadPubkyAppProfile = Self.pubkyAppProfileOwners.contains(key)
        if fetched == nil, isSignedIn, !hadPubkyAppProfile, let paykitData {
            snapshot = await migrate(paykitData, publicKey: key, generation: generation)
        } else if let current = fetched, isSignedIn, Self.pubkyAppAvatarPending.contains(key), let uri = paykitData?.image {
            if current.profile.image == nil, Self.isPaykitStorage(uri) {
                snapshot = await moveAvatar(uri, onto: current, publicKey: key, generation: generation) ?? current
            } else {
                // An avatar set on pubky.app meanwhile wins over the one still to move, and only a Bitkit avatar on Paykit
                // storage is moved.
                Self.pubkyAppAvatarPending.remove(key)
            }
        }
        guard let snapshot else {
            if !hadPubkyAppProfile, let paykitData {
                return paykitData.toProfile(publicKey: key)
            }
            if let paykitReadError {
                throw paykitReadError
            }
            throw PubkyServiceError.profileNotFound
        }
        if !hadPubkyAppProfile {
            Self.pubkyAppProfileOwners.insert(key)
        }
        let avatarPending = Self.pubkyAppAvatarPending.contains(key)
        pendingAvatarUris[key] = avatarPending ? paykitData?.image : nil
        var profile = Self.profile(publicKey: key, snapshot: snapshot, tags: paykitData?.tags ?? [])
        profile.tagsUnread = paykitReadError != nil
        if avatarPending, let uri = paykitData?.image {
            profile = profile.withImageUrl(uri)
        }
        remember(profile, for: key)
        if isSignedIn, !avatarPending, let paykitData, paykitData != PubkyProfileData.from(profile: profile),
           writeGate.mayRefreshCopy(key, epoch: copyEpoch)
        {
            let id = UUID()
            let refresh = Task { _ = try? await publishCopy(profile, expectedIdentity: key, generation: generation) }
            copyRefreshes[key, default: [:]][id] = refresh
            await refresh.value
            copyRefreshes[key]?[id] = nil
        }
        return profile
    }

    /// Saves `data` for `expectedIdentity`, or the signed-in identity. A save carrying the revision its form was built
    /// from writes only the fields that differ from that revision; one without a revision creates the profile, and is
    /// refused when a pubky.app profile exists by then. Throws `changedElsewhere` after reloading when pubky.app changed
    /// the profile since that revision.
    func save(_ data: PubkyProfileData, expectedIdentity: String?) async throws {
        let data = Self.normalized(data)
        let key = try await identity(expectedIdentity)
        let generation = writeGate.generation(key)
        writeGate.beginSave(key)
        defer { writeGate.endSave(key) }
        // Unread when the edit began or now: either way the form's tags are not the stored ones.
        let copyUnread = data.baseTagsUnread || tagsUnavailable.contains(key)
        let readEpoch = tagsReadEpochs[key, default: 0]
        var base: PubkyProfile?
        if let baseRevision = data.baseRevision {
            guard let known = profilesByRevision[key]?[baseRevision] else {
                _ = try? await load(publicKey: key)
                throw PubkyAppProfileError.changedElsewhere
            }
            base = known
        } else if try await profileIO.fetchPubkyProfile(key) != nil {
            _ = try? await load(publicKey: key)
            throw PubkyAppProfileError.changedElsewhere
        }
        var update = Self.update(from: base == nil ? Self.fitted(data) : data, base: base)
        // A Bitkit avatar still on Paykit storage is moved by a later load rather than written to pubky.app as is.
        let paykitAvatar = data.image.flatMap { Self.isPaykitStorage($0) ? $0 : nil }
        if let image = update.image, Self.isPaykitStorage(image) {
            update.image = nil
        }
        let snapshot: Paykit.PubkyProfileSnapshot
        do {
            snapshot = try await admitted(key, generation: generation) {
                try await withPubkyAppScope(key) {
                    try await profileIO.publishPubkyProfile(update, data.baseRevision, key)
                }
            }
        } catch PaykitError.ConcurrentUpdate {
            _ = try? await load(publicKey: key)
            throw PubkyAppProfileError.changedElsewhere
        }
        Self.pubkyAppProfileOwners.insert(key)
        let previousTags = base?.tags ?? []
        let stored = await storedCopy(for: key, copyUnread: copyUnread)
        if let paykitAvatar, snapshot.profile.image == nil {
            Self.pubkyAppAvatarPending.insert(key)
            pendingAvatarUris[key] = paykitAvatar
        } else if snapshot.profile.image != nil || !(copyUnread && Self.pubkyAppAvatarPending.contains(key)) {
            Self.pubkyAppAvatarPending.remove(key)
            pendingAvatarUris[key] = nil
        } else if let uri = stored?.image, Self.isPaykitStorage(uri) {
            // The form could not show the avatar still to move, as the copy was unread; it stays pending.
            pendingAvatarUris[key] = uri
        }
        let tags = stored.map { Self.tags(data.tags, keeping: $0.tags) }
        var profile = Self.profile(publicKey: key, snapshot: snapshot, tags: tags ?? previousTags)
        if Self.pubkyAppAvatarPending.contains(key), let uri = pendingAvatarUris[key] {
            profile = profile.withImageUrl(uri)
        }
        // Tags live only in the Paykit copy, so a tag change it does not take is reported, and the remembered base keeps
        // the tags it last stored so a retry is reported again.
        var copyError: Error?
        if let tags {
            // A copy refresh begun before this save started would otherwise land after it with the old tags.
            for refresh in copyRefreshes[key, default: [:]].values {
                await refresh.value
            }
            if tags == previousTags {
                // No tag change to report, so the save does not wait for the copy: it follows as a tracked refresh,
                // which the next save waits for and a deletion refuses or waits for. Its outcome leaves the unread flag
                // alone, which a load may have set since.
                let id = UUID()
                // It outlives the caller's admission scope, so it keeps that scope until it ends, and writes nothing once
                // the profile was removed. Inside a session transition, such as creating the identity, it runs before the
                // transition ends instead, which it must not keep open.
                let admission = ProfileOperationAdmission.shared
                let runsInTransition = admission.isInSessionTransition
                let scope = runsInTransition ? nil : try? admission.capture()
                let refresh = Task {
                    if runsInTransition {
                        do {
                            try await publishCopy(profile, expectedIdentity: key, generation: generation)
                        } catch {
                            Logger.warn("Failed to update Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
                        }
                        copyRefreshes[key]?[id] = nil
                        return
                    }
                    defer {
                        if let scope {
                            admission.release(scope)
                        }
                    }
                    do {
                        guard let scope else { throw ProfileRemovalStore.StoreError.changed }
                        try await admission.withScope(scope, revokeOnCancellation: false) {
                            try await publishCopy(profile, expectedIdentity: key, generation: generation)
                        }
                    } catch {
                        Logger.warn("Failed to update Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
                    }
                    copyRefreshes[key]?[id] = nil
                }
                copyRefreshes[key, default: [:]][id] = refresh
                if runsInTransition {
                    await refresh.value
                }
                // This save read the copy itself and keeps its tags in the profile it stores, so they are readable
                // again, unless a load found otherwise meanwhile. A save that writes the copy at once clears the flag
                // only once that write succeeds, since a failed one stores the profile without the copy's tags.
                if copyUnread, stored?.tags != nil, tagsReadEpochs[key, default: 0] == readEpoch {
                    tagsUnavailable.remove(key)
                }
            } else {
                do {
                    try await publishCopy(profile, expectedIdentity: key, generation: generation)
                    tagsUnavailable.remove(key)
                } catch {
                    copyError = error
                }
            }
        }
        var storedProfile = tags != nil && copyError == nil ? profile : profile.withTags(previousTags)
        storedProfile.tagsUnread = copyUnread && (tags == nil || copyError != nil)
        remember(storedProfile, for: key)
        if let saveId = data.saveId {
            savedProfiles[saveId] = storedProfile
        }
        if tags == nil || copyError != nil, data.tags != previousTags {
            if let copyError {
                Logger.warn("Saved the profile without its tag change: \(copyError)", context: "PubkyAppProfileStore")
            }
            throw PubkyAppProfileError.tagsNotSaved(revision: snapshot.revision)
        }
    }

    /// The profile a save stored, by the id its data carried; read once.
    func savedProfile(saveId: UUID) -> PubkyProfile? {
        savedProfiles.removeValue(forKey: saveId)
    }

    private func remember(_ profile: PubkyProfile, for key: String) {
        guard let revision = profile.revision else { return }
        profilesByRevision[key, default: [:]][revision] = profile
        var order = revisionOrder[key, default: []].filter { $0 != revision } + [revision]
        while order.count > Self.rememberedRevisions {
            profilesByRevision[key]?[order.removeFirst()] = nil
        }
        revisionOrder[key] = order
    }

    /// What a save keeps from the Paykit copy when its form was built without it, as the form then lacked its tags and
    /// the avatar still to move: empty when the copy is read, nil while it still cannot be read.
    private func storedCopy(for key: String, copyUnread: Bool) async -> (tags: [String]?, image: String?)? {
        guard copyUnread else { return (nil, nil) }
        do {
            let data = try await profileIO.fetchPaykitProfile(key).map { PubkyProfileData.from(paykitProfile: $0.profile) }
            return (data?.tags ?? [], data?.image)
        } catch {
            return nil
        }
    }

    /// The form's tags, plus the stored ones it could not show after a failed copy read.
    private static func tags(_ tags: [String], keeping storedTags: [String]?) -> [String] {
        guard let storedTags else { return tags }
        return storedTags + tags.filter { !storedTags.contains($0) }
    }

    /// Uploads a JPEG avatar as a pubky.app blob and file and returns the file URI for the profile image.
    func uploadAvatar(_ jpegData: Data, expectedIdentity: String?) async throws -> String {
        let key = try await identity(expectedIdentity)
        return try await withPubkyAppScope(key) {
            try await PubkyService.uploadPubkyAppAvatar(bytes: jpegData, contentType: "image/jpeg", expectedIdentity: key)
        }
    }

    /// A Bitkit profile fitted to pubky.app's limits, for a profile written there without a base: text on one line and
    /// cut to length, and only links pubky.app can hold, at most five.
    static func fitted(_ data: PubkyProfileData) -> PubkyProfileData {
        var data = data
        data.name = prefix(singleLine(data.name), nameMaxLength)
        data.bio = prefix(singleLine(data.bio), bioMaxLength)
        data.links = Array(
            data.links
                .compactMap { link -> PubkyProfileData.Link? in
                    let title = singleLine(link.label)
                    guard !title.isEmpty, let url = linkUrl(link.url), isSocialV1WebUrl(url) else { return nil }
                    return PubkyProfileData.Link(label: prefix(title, linkTitleMaxLength), url: url)
                }
                .prefix(linksMaxCount)
        )
        return data
    }

    private func migrate(_ data: PubkyProfileData, publicKey: String, generation: Int) async -> Paykit.PubkyProfileSnapshot? {
        let fitted = Self.fitted(data)
        // An avatar already on pubky.app is kept as is; one on Paykit storage is moved below.
        let keptImage = data.image.flatMap { Self.isPubkyAppFile($0) ? $0 : nil }
        let update = Paykit.PubkyProfileUpdate(
            name: fitted.name,
            bio: fitted.bio,
            image: keptImage,
            links: fitted.links.map { Paykit.PubkyProfileLink(title: $0.label, url: $0.url) }
        )
        // Recorded before the profile is created without it, so an app stopped before the move still retries it. A failed
        // create keeps it too: the create may have landed, and the next load or save handles either case.
        if let uri = data.image, Self.isPaykitStorage(uri) {
            Self.pubkyAppAvatarPending.insert(publicKey)
        }
        let snapshot: Paykit.PubkyProfileSnapshot
        do {
            snapshot = try await admitted(publicKey, generation: generation) {
                try await withPubkyAppScope(publicKey) {
                    try await PubkyService.publishPubkyProfile(update, expectedRevision: nil, expectedIdentity: publicKey)
                }
            }
            Logger.info("Moved Bitkit profile to pubky.app", context: "PubkyAppProfileStore")
        } catch {
            Logger.warn("Failed to move Bitkit profile to pubky.app: \(error)", context: "PubkyAppProfileStore")
            return nil
        }
        guard let uri = data.image, Self.isPaykitStorage(uri) else { return snapshot }
        return await moveAvatar(uri, onto: snapshot, publicKey: publicKey, generation: generation) ?? snapshot
    }

    private func moveAvatar(
        _ uri: String,
        onto snapshot: Paykit.PubkyProfileSnapshot,
        publicKey: String,
        generation: Int
    ) async -> Paykit.PubkyProfileSnapshot? {
        do {
            let moved = try await admitted(publicKey, generation: generation) { try await withPubkyAppScope(publicKey) {
                let bytes = try await PubkyService.fetchFile(uri: uri, maxBytes: Self.avatarMaxBytes)
                let image = try await PubkyService.uploadPubkyAppAvatar(
                    bytes: bytes,
                    contentType: Self.contentType(for: uri),
                    expectedIdentity: publicKey
                )
                return try await PubkyService.publishPubkyProfile(
                    Paykit.PubkyProfileUpdate(name: nil, bio: nil, image: image, links: nil),
                    expectedRevision: snapshot.revision,
                    expectedIdentity: publicKey
                )
            } }
            Self.pubkyAppAvatarPending.remove(publicKey)
            return moved
        } catch {
            Logger.warn("Failed to move avatar to pubky.app: \(error)", context: "PubkyAppProfileStore")
            Self.pubkyAppAvatarPending.insert(publicKey)
            return nil
        }
    }

    /// Deletes the identity's Bitkit profile copy and, unless `keepPubkyAppProfile`, its pubky.app profile. Writes already
    /// under way finish first, and no load or save writes while it runs or, when it started before, after it, so
    /// neither profile is written back once deleted.
    /// A profile removal passes `reauthenticates: false`, since signing in again would leave a session its logout misses; a
    /// session from before pubky.app writes then keeps its pubky.app profile.
    func deleteProfile(
        expectedIdentity: String,
        keepPubkyAppProfile: Bool,
        reauthenticates: Bool = true,
        deleteBitkitCopy: (() async throws -> Void)? = nil
    ) async throws {
        let key = Self.normalized(expectedIdentity)
        writeGate.beginDeletion(key)
        defer { writeGate.endDeletion(key) }
        if writeGate.hasWritesInFlight(key) {
            await withCheckedContinuation { writeGate.onWritesSettled(key, $0) }
        }
        if !keepPubkyAppProfile, let revision = try await PubkyService.fetchPubkyProfileWithRevision(publicKey: key)?.revision {
            do {
                try await withPubkyAppScope(key, reauthenticates: reauthenticates) {
                    try await PubkyService.deletePubkyProfile(expectedRevision: revision, expectedIdentity: key)
                }
                profilesByRevision[key] = nil
                revisionOrder[key] = nil
            } catch let error as PaykitError where !reauthenticates {
                guard case .Identity = error else { throw error }
                Logger.warn("Kept the pubky.app profile of a session without its scope", context: "PubkyAppProfileStore")
            }
        }
        if let deleteBitkitCopy {
            try await deleteBitkitCopy()
        } else {
            try await PubkyService.deletePaykitProfile(expectedIdentity: key)
        }
    }

    /// Runs a write of a load or save that started at `generation`, refused during a deletion or after one that began
    /// since.
    private func admitted<T>(_ key: String, generation: Int, _ write: () async throws -> T) async throws -> T {
        try writeGate.admit(key, generation: generation)
        defer { writeGate.end(key) }
        return try await write()
    }

    private func publishCopy(_ profile: PubkyProfile, expectedIdentity: String, generation: Int) async throws {
        do {
            try await admitted(expectedIdentity, generation: generation) {
                try await profileIO.publishPaykitProfile(PubkyProfileData.from(profile: profile).toPaykitProfile(), expectedIdentity)
            }
        } catch {
            Logger.warn("Failed to update Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
            throw error
        }
    }

    /// Sessions from builds before pubky.app profile writes lack its scope; sign in again once to gain it, only while
    /// `identity` is still signed in, so a sign-out that lands meanwhile is never undone.
    private func withPubkyAppScope<T>(
        _ identity: String, reauthenticates: Bool = true, _ operation: () async throws -> T
    ) async throws -> T {
        do {
            return try await operation()
        } catch let error as PaykitError {
            guard reauthenticates, case .Identity = error else { throw error }
            try await PubkyService.reauthenticate(expectedIdentity: identity)
            return try await operation()
        }
    }

    static func update(from data: PubkyProfileData, base: PubkyProfile?) -> Paykit.PubkyProfileUpdate {
        let links = data.links.map { Paykit.PubkyProfileLink(title: $0.label, url: $0.url) }
        guard let base else {
            return Paykit.PubkyProfileUpdate(name: data.name, bio: data.bio, image: data.image, links: links)
        }
        let baseLinks = base.links.map { PubkyProfileData.Link(label: $0.label, url: $0.url) }
        return Paykit.PubkyProfileUpdate(
            name: data.name == base.name ? nil : data.name,
            bio: data.bio == base.bio ? nil : data.bio,
            // An empty image removes it.
            image: data.image == base.imageUrl ? nil : data.image ?? "",
            links: data.links == baseLinks ? nil : links
        )
    }

    private static func profile(publicKey: String, snapshot: Paykit.PubkyProfileSnapshot, tags: [String]) -> PubkyProfile {
        let profile = PubkyProfile(publicKey: publicKey, pubkyProfile: snapshot.profile)
        var result = PubkyProfile(
            publicKey: publicKey,
            name: profile.name,
            bio: profile.bio,
            imageUrl: profile.imageUrl,
            links: profile.links,
            tags: tags,
            status: profile.status
        )
        result.revision = snapshot.revision
        return result
    }

    /// pubky.app keeps profile text on one line and links as full URLs.
    private static func normalized(_ data: PubkyProfileData) -> PubkyProfileData {
        var data = data
        data.name = singleLine(data.name)
        data.bio = singleLine(data.bio)
        data.links = data.links.map { PubkyProfileData.Link(label: singleLine($0.label), url: linkUrl($0.url) ?? $0.url) }
        return data
    }

    /// Paykit's social v1 link rule (`is_social_v1_web_uri`): a lowercase `http://` or `https://` prefix, no control or
    /// whitespace character, and a non-empty host, read up to the first `/`, `?` or `#`, after the last `@`, and up to `:`
    /// unless it starts with `[`. Social v1 drops other links on migration too.
    static func isSocialV1WebUrl(_ url: String) -> Bool {
        let rest: Substring
        if url.hasPrefix("http://") {
            rest = url.dropFirst("http://".count)
        } else if url.hasPrefix("https://") {
            rest = url.dropFirst("https://".count)
        } else {
            return false
        }
        guard !url.unicodeScalars.contains(where: { ($0.isASCII && $0.properties.generalCategory == .control) || $0.properties.isWhitespace })
        else { return false }
        let authority = rest.prefix { !"/?#".contains($0) }
        let hostAndPort = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? ""
        let host = hostAndPort.hasPrefix("[") ? hostAndPort : hostAndPort.prefix { $0 != ":" }
        return !host.isEmpty
    }

    static func singleLine(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Truncates by Unicode scalars, as pubky.app counts them.
    private static func prefix(_ text: String, _ maxScalars: Int) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(maxScalars)))
    }

    /// The first rule pubky.app's publisher would refuse `label` and `url` for, after the normalization a profile save
    /// applies, or nil when it accepts them. A blank URL is left to the caller; a label that is empty once on one line is
    /// reported last, so a URL error shows while the label is still blank. `webOnly` also requires an http(s) link, as a
    /// social v1 profile does.
    static func linkError(label: String, url: String, webOnly: Bool) -> PubkyAppLinkError? {
        if singleLine(label).unicodeScalars.count > linkTitleMaxLength {
            return .labelTooLong
        }
        if !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let normalized = normalizedLinkUrl(url), linkUrlHost(normalized) != nil else { return .urlInvalid }
            if webOnly, !url.isWebLink {
                return .urlInvalid
            }
            if normalized.unicodeScalars.count > linkUrlMaxLength {
                return .urlTooLong
            }
        }
        if singleLine(label).isEmpty {
            return .labelEmpty
        }
        return nil
    }

    /// The links pubky.app would refuse, by index. A save sends the links only once they differ from the stored ones after
    /// its normalization, and then pubky.app checks every one, so a stored link is held to its rules too. Links added or
    /// edited here must also be web links, which social v1 requires; stored ones keep their scheme. `rejectedLink` is a
    /// link pubky.app already refused; it stays marked until it is edited or removed.
    static func linkErrors(
        links: [PubkyProfileData.Link],
        storedLinks: [PubkyProfileData.Link],
        rejectedLink: PubkyProfileData.Link? = nil
    ) -> [Int: PubkyAppLinkError] {
        let sentLinks = links.map { PubkyProfileData.Link(label: singleLine($0.label), url: linkUrl($0.url) ?? $0.url) }
        guard sentLinks != storedLinks else { return [:] }
        let storedUrls = Set(storedLinks.map(\.url))
        var errors: [Int: PubkyAppLinkError] = [:]
        for (index, link) in links.enumerated() {
            if link == rejectedLink || link.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors[index] = .urlInvalid
            } else if let error = linkError(label: link.label, url: link.url, webOnly: !storedUrls.contains(link.url)) {
                errors[index] = error
            }
        }
        return errors
    }

    /// Protocol error context Paykit 0.1.1-rc9 raises when a social v1 profile holds a link that is not an http(s) URL
    /// (`paykit-sdk/src/domain/contacts/pubky_app.rs`). Check it again when Paykit is updated.
    static let paykitNonWebLinkContext = "Pubky profile link URL must be a canonical http or https URL"

    /// The link pubky.app refused a social v1 profile for because it is not a web link: the first such link, as the others
    /// passed. Any other refusal names no link.
    static func rejectedLink(for error: Error, links: [PubkyProfileData.Link]) -> PubkyProfileData.Link? {
        guard case let .Protocol(_, context)? = error as? PaykitError, context == paykitNonWebLinkContext else { return nil }
        return links.first { link in
            let url = linkUrl(link.url) ?? link.url
            return !isSocialV1WebUrl(url)
        }
    }

    /// Bitkit accepted links without a scheme (a site, an email address, a phone number); pubky.app needs full URLs.
    /// Free text that is none of these is not a link pubky.app can hold.
    static func linkUrl(_ value: String) -> String? {
        guard let url = normalizedLinkUrl(value), url.unicodeScalars.count <= linkUrlMaxLength, linkUrlHost(url) != nil
        else { return nil }
        return url
    }

    private static let specialSchemes: Set<String> = ["http", "https", "ws", "wss", "ftp", "file"]
    /// Characters `url::Url::parse` refuses in the host of a special URL, as WHATWG's forbidden domain code points.
    private static let forbiddenHostCharacters = Set(" #%/:<>?@[\\]^|")
    private static let maxPort = 65535

    private static func urlScheme(_ value: String) -> String? {
        guard let range = value.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) else { return nil }
        return String(value[range].dropLast())
    }

    /// The host `url::Url::parse`, which Paykit validates links with, reads from `url`, or nil when it would refuse it;
    /// empty for a scheme without a host, such as `mailto`. A WHATWG-style check of what that parser rejects: a control
    /// character, a special URL (http, https, ws, wss, ftp) with an empty host, a forbidden host character or a port over
    /// 65535, and a host ending in an all-digit label that is not an IPv4 address (one to four numbers, as in `127.1`).
    /// Paths, queries and other schemes are accepted, as the parser accepts them.
    static func linkUrlHost(_ url: String) -> String? {
        guard !url.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              let scheme = urlScheme(url)?.lowercased()
        else { return nil }
        guard specialSchemes.contains(scheme) else { return "" }
        let afterScheme = url.dropFirst(scheme.count + 1).drop { $0 == "/" || $0 == "\\" }
        let authority = afterScheme.prefix { !"/?#\\".contains($0) }
        let hostAndPort = authority.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        guard let host = hostPart(hostAndPort), isValidPort(String(hostAndPort.dropFirst(host.count))) else { return nil }
        if scheme == "file" {
            return host
        }
        guard !host.isEmpty, host.hasPrefix("[") || !host.contains(where: forbiddenHostCharacters.contains),
              isValidIpv4Ending(host)
        else { return nil }
        return host.lowercased()
    }

    private static func hostPart(_ hostAndPort: String) -> String? {
        guard hostAndPort.hasPrefix("[") else { return String(hostAndPort.prefix { $0 != ":" }) }
        guard let end = hostAndPort.firstIndex(of: "]"), hostAndPort.distance(from: hostAndPort.startIndex, to: end) > 1
        else { return nil }
        let address = hostAndPort[hostAndPort.index(after: hostAndPort.startIndex) ..< end]
        guard address.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else { return nil }
        return String(hostAndPort[...end])
    }

    private static func isValidPort(_ rest: String) -> Bool {
        if rest.isEmpty {
            return true
        }
        guard rest.hasPrefix(":") else { return false }
        let port = rest.dropFirst()
        guard port.allSatisfy({ ("0" ... "9").contains($0) }) else { return false }
        let digits = port.drop { $0 == "0" }
        return digits.count <= String(maxPort).count && (Int(digits) ?? 0) <= maxPort
    }

    private static func isValidIpv4Ending(_ host: String) -> Bool {
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard !name.hasPrefix("["), let last = name.split(separator: ".", omittingEmptySubsequences: false).last,
              last.allSatisfy(\.isNumber)
        else { return true }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).map { UInt64($0) }
        guard (1 ... 4).contains(parts.count), parts.allSatisfy({ $0 != nil }) else { return false }
        let numbers = parts.compactMap { $0 }
        let lastLimit = (UInt64(1) << (8 * UInt64(5 - numbers.count))) - 1
        return numbers.dropLast().allSatisfy { $0 <= 255 } && numbers[numbers.count - 1] <= lastLimit
    }

    private static func normalizedLinkUrl(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: \.isWhitespace) || isPhoneNumber(value) else { return nil }
        let url: String
        if let scheme = urlScheme(value), !isPhoneNumber(value) {
            url = scheme.lowercased() + value.dropFirst(scheme.count)
        } else if isEmailAddress(value) {
            url = "mailto:\(value)"
        } else if isPhoneNumber(value) {
            url = "tel:\(value.filter { !" -().".contains($0) })"
        } else if value.contains("."), !value.hasPrefix(".") {
            url = "https://\(value)"
        } else {
            return nil
        }
        return url
    }

    private static func isEmailAddress(_ value: String) -> Bool {
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") && !value.contains("/")
    }

    private static func isPhoneNumber(_ value: String) -> Bool {
        let digits = value.filter(\.isNumber).count
        return value.hasPrefix("+") || digits >= 7
            ? value.allSatisfy { "+0123456789 -().".contains($0) } && digits >= 5 && !value.dropFirst().contains("+")
            && value.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) == nil
            && value.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression) == nil
            : false
    }

    private static func isPaykitStorage(_ uri: String) -> Bool {
        uri.contains("/pub/paykit/")
    }

    private static func isPubkyAppFile(_ uri: String) -> Bool {
        (uri.contains("/pub/pubky.app/files/") || uri.contains("/pub/social/v1/files/"))
            && uri.unicodeScalars.count <= linkUrlMaxLength
    }

    private func identity(_ expectedIdentity: String?) async throws -> String {
        if let expectedIdentity {
            return Self.normalized(expectedIdentity)
        }
        guard let current = await profileIO.currentPublicKey() else { throw PubkyServiceError.sessionNotActive }
        return Self.normalized(current)
    }

    private func isSignedIn(_ publicKey: String) async -> Bool {
        guard let current = await profileIO.currentPublicKey() else { return false }
        return PubkyPublicKeyFormat.matches(current, publicKey)
    }

    private static func normalized(_ publicKey: String) -> String {
        PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
    }

    private static func contentType(for uri: String) -> String {
        switch uri.split(separator: ".").last?.lowercased() {
        case "png": "image/png"
        case "webp": "image/webp"
        case "gif": "image/gif"
        default: "image/jpeg"
        }
    }
}
