import BitkitCore
import Foundation

enum PubkyAppProfileError: LocalizedError {
    /// The pubky.app profile changed since Bitkit loaded it, so the save was not applied.
    case changedElsewhere
    /// The other fields were saved at `revision`, but the tag change was not.
    case tagsNotSaved(revision: String)
    /// The tag change was not saved, and a deletion since then may have removed what was, so there is no revision to go on from.
    case tagsNotSavedBeforeDeletion

    var errorDescription: String? {
        switch self {
        case .changedElsewhere: t("profile__edit_changed_error")
        case .tagsNotSaved, .tagsNotSavedBeforeDeletion: t("profile__edit_tags_error")
        }
    }
}

/// Orders profile writes with profile deletion per identity. A deletion refuses every write until it ends and every
/// later write of a load or save that started before it, and waits for the writes already under way. A load refreshes
/// Bitkit's copy only when no save started since it read the copy, so it never writes back tags a save replaced.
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

    /// The copy epoch a load reads Bitkit's copy at; it moves on when a save starts and when it ends.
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

    /// Whether a load that read Bitkit's copy at `epoch` may write it back: no save ran since or was running then.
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
/// from the loaded profile, at the revision it was loaded at, so an edit made in pubky.app is never overwritten. A profile
/// held only in Bitkit's own copy, from before Bitkit wrote pubky.app, is moved there. Profile tags have no pubky.app
/// field: they live in Bitkit's copy, which each save rewrites and a load refreshes when pubky.app changed the profile.
actor PubkyAppProfileStore {
    static let shared = PubkyAppProfileStore()

    struct ProfileIO: Sendable {
        let currentPublicKey: @Sendable () async -> String?
        let fetchPubkyProfile: @Sendable (String) async throws -> PubkyProfileSnapshot?
        let publishPubkyProfile: @Sendable (PubkyProfileUpdate, String?, String) async throws -> PubkyProfileSnapshot
        let fetchBitkitProfile: @Sendable (String) async throws -> PubkyProfileData?
        let publishBitkitProfile: @Sendable (PubkyProfileData, String, _ signIn: Int?) async throws -> Void
        let deletePubkyProfile: @Sendable (_ revision: String, _ identity: String) async throws -> Void
        let deleteBitkitProfile: @Sendable (String) async throws -> Void
        let reauthenticate: @Sendable (String) async throws -> Void
        let admitSignIn: @Sendable () async throws -> Int
        var fetchAvatar: @Sendable (_ uri: String) async throws -> Data = {
            try await PubkyService.fetchFile(uri: $0, maxBytes: PubkyAppProfileStore.avatarMaxBytes)
        }

        static let live = Self(
            currentPublicKey: { await PubkyService.currentPublicKey() },
            fetchPubkyProfile: { try await PubkyService.fetchPubkyProfileWithRevision(publicKey: $0) },
            publishPubkyProfile: { update, revision, identity in
                try await PubkyService.publishPubkyProfile(update, expectedRevision: revision, expectedIdentity: identity)
            },
            fetchBitkitProfile: { publicKey in
                try await PubkyService.fetchBitkitProfileCopy(publicKey: publicKey).map(PubkyAppProfileStore.bitkitProfile(from:))
            },
            publishBitkitProfile: { data, identity, signIn in
                try await PubkyService.publishBitkitProfileCopy(
                    PubkyAppProfileStore.bitkitProfileDocument(from: data),
                    expectedIdentity: identity,
                    epoch: signIn
                )
            },
            deletePubkyProfile: { try await PubkyService.deletePubkyProfile(expectedRevision: $0, expectedIdentity: $1) },
            deleteBitkitProfile: { try await PubkyService.deleteBitkitProfileCopy(expectedIdentity: $0) },
            reauthenticate: { try await PubkyService.reauthenticate(expectedIdentity: $0) },
            admitSignIn: { try await PubkyService.admitSignIn() }
        )
    }

    private let profileIO: ProfileIO

    init(profileIO: ProfileIO = .live) {
        self.profileIO = profileIO
    }

    // pubky.app profile limits (pubky-app-specs), applied to a profile written there without a base.
    private static let nameMaxLength = 50
    private static let bioMaxLength = 160
    private static let linksMaxCount = 5
    private static let linkTitleMaxLength = PubkyAppProfileLimits.linkTitleMaxLength
    private static let linkUrlMaxLength = PubkyAppProfileLimits.linkUrlMaxLength
    private static let avatarMaxBytes = PubkyImagePolicy.maxDownloadBytes

    static let pubkyAppProfileOwnersKey = "pubky_app_profile_owners"

    /// Identities a pubky.app profile was seen or written for. One missing there later was deleted there, so it is not
    /// moved back from Bitkit's copy.
    private static var pubkyAppProfileOwners: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: pubkyAppProfileOwnersKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: pubkyAppProfileOwnersKey) }
    }

    static let pubkyAppAvatarPendingKey = "pubky_app_avatar_pending"

    /// Identities whose Bitkit avatar is still to be moved to pubky.app, retried on each load.
    private static var pubkyAppAvatarPending: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: pubkyAppAvatarPendingKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: pubkyAppAvatarPendingKey) }
    }

    /// The profile each recently seen revision held, so a save diffs against what its form was built from.
    private var profilesByRevision: [String: [String: PubkyProfile]] = [:]
    private var revisionOrder: [String: [String]] = [:]
    private var savedProfiles: [UUID: PubkyProfile] = [:]
    /// The avatar still to move to pubky.app, as a load last read it from Bitkit's copy, which a save keeps there. It stays
    /// when another device writes the copy without it, as that one may not know of the move.
    private var pendingAvatarUris: [String: String] = [:]
    /// Identities whose copy the last load could not read, so a form built without a loaded profile lacks the stored tags.
    private var tagsUnavailable: Set<String> = []
    /// Moved on each time a load records whether it read the copy, so a save clears `tagsUnavailable` only if no load
    /// set it since the save began.
    private var tagsReadEpochs: [String: Int] = [:]
    private var writeGate = ProfileWriteGate()
    /// Copy refreshes under way, which a save waits for before it writes the copy.
    private var copyRefreshes: [String: [UUID: Task<Void, Never>]] = [:]
    private var onCopyWriteWait: (@Sendable () -> Void)?
    /// Pubkys whose new profile's copy wasn't written yet, so a load takes no tags from the stored copy, which an earlier
    /// profile may have left. True once a write of it failed: any copy there is then counts as the profile's own.
    private var writingNewCopy: [String: Bool] = [:]
    /// The copy of a new profile without tags or its photo, held back for the save of the photo, which writes it with that.
    private var heldCopies: [String: HeldCopy] = [:]
    /// The tags each copy held when it was last read or written, for those that held any. A new profile of one is saved only
    /// with its copy written, so those tags don't come back when the app ends first.
    private var copyTags: [String: [String]] = [:]
    /// The copy a profile was last shown from, with none on pubky.app. One saved from that restores it, so the copy's tags are
    /// its own.
    private var shownFromCopy: [String: PubkyProfileData] = [:]

    private struct HeldCopy {
        let profile: PubkyProfile
        let generation: Int
        let readAt: Int?
        let signIn: Int
        /// The copy the profile was restored from, as this device showed it.
        let shown: PubkyProfileData?
    }

    private static let rememberedRevisions = 8

    /// Loads the profile, with its tags from Bitkit's copy. An identity that is signed in and has only Bitkit's copy moves
    /// it to pubky.app first; until that move happens (signed out, or it cannot finish) the copy is shown and the next
    /// save creates the pubky.app profile. The copy stays, as it holds the tags, and follows pubky.app: a signed-in load
    /// rewrites it, with its tags, when the pubky.app profile differs from it.
    func load(publicKey: String) async throws -> PubkyProfile {
        try await load(publicKey: publicKey, restarts: 2)
    }

    /// A load starts over when the new profile's note changed while it ran, a copy it found none of is there after all, or
    /// the copy it is about to refresh changed. Out of restarts, it returns the tags as not read.
    private func load(publicKey: String, restarts: Int, seenRevisions: Set<String>? = nil) async throws -> PubkyProfile {
        let key = Self.normalized(publicKey)
        // Taken before the first read, as an overlapping load can remember a revision meanwhile.
        let seen = seenRevisions ?? Set(profilesByRevision[key, default: [:]].keys)
        let generation = writeGate.generation(key)
        let copyEpoch = writeGate.copyEpoch(key)
        let note = writingNewCopy[key]
        var copy: PubkyProfileData?
        var copyReadError: Error?
        var isReadAgain = false
        do {
            copy = try await profileIO.fetchBitkitProfile(key)
            tagsUnavailable.remove(key)
            noteTags(copy?.tags ?? [], in: key)
        } catch let error as CancellationError {
            throw error
        } catch {
            Logger.warn("Failed to read Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
            copy = nil
            copyReadError = error
            tagsUnavailable.insert(key)
        }
        tagsReadEpochs[key, default: 0] += 1
        let snapshot: PubkyProfileSnapshot
        var pendingAvatar = copy?.image
        if let current = try await profileIO.fetchPubkyProfile(key) {
            Self.pubkyAppProfileOwners.insert(key)
            // Another device can have saved a newer profile, and its copy, after the read that found none. A revision this
            // one already loaded or wrote needs no second look.
            if copy == nil, copyReadError == nil, note == nil, !seen.contains(current.revision) {
                isReadAgain = true
                do {
                    copy = try await profileIO.fetchBitkitProfile(key)
                    noteTags(copy?.tags ?? [], in: key)
                } catch let error as CancellationError {
                    throw error
                } catch {
                    Logger.warn("Failed to read Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
                    copyReadError = error
                    tagsUnavailable.insert(key)
                    tagsReadEpochs[key, default: 0] += 1
                }
            }
            var moved: PubkyProfileSnapshot?
            if Self.pubkyAppAvatarPending.contains(key), copyReadError == nil {
                let remembered = current.profile.image == nil ? pendingAvatarUris[key] : nil
                pendingAvatar = copy.flatMap { $0.image ?? remembered }
                if await isSignedIn(key) {
                    moved = await movePendingAvatar(pendingAvatar, onto: current, publicKey: key, generation: generation)
                }
            }
            snapshot = moved ?? current
        } else {
            // The avatar of a profile that is gone never goes to the next one.
            pendingAvatarUris[key] = nil
            // Once a pubky.app profile was seen, one missing there was deleted there, so it is not moved back.
            let signedIn = await isSignedIn(key)
            let canRetryDeletion = signedIn && PubkyProfileManager.isDeletionNoted(for: key)
            guard canRetryDeletion || !Self.pubkyAppProfileOwners.contains(key) else { throw PubkyServiceError.profileNotFound }
            guard let copy else { throw copyReadError ?? PubkyServiceError.profileNotFound }
            // An interrupted deletion can leave just the copy. Keep it available for retry without publishing it.
            guard signedIn, !canRetryDeletion, let migrated = await migrate(copy, publicKey: key, generation: generation) else {
                shownFromCopy[key] = copy
                return copy.toProfile(publicKey: key)
            }
            Self.pubkyAppProfileOwners.insert(key)
            snapshot = migrated
        }
        // A deletion since this load began may have removed the avatar it read.
        if copyReadError == nil, writeGate.generation(key) == generation {
            pendingAvatarUris[key] = Self.pubkyAppAvatarPending.contains(key) ? pendingAvatar : nil
        }
        // Looked for once more, as another device can have written one since this load's read.
        let isLookedForAgain = note == true && copy == nil && copyReadError == nil
        var isMissingNewCopy = false
        if isLookedForAgain {
            isMissingNewCopy = await mayWrite(over: nil, for: key)
        }
        let isStale = writingNewCopy[key] != note || isLookedForAgain && !isMissingNewCopy
        if isStale, restarts > 0 {
            return try await load(publicKey: publicKey, restarts: restarts - 1, seenRevisions: seen)
        }
        var isNewProfile = note != nil
        if note == true, copy != nil || copyReadError != nil {
            isNewProfile = false
            if copy != nil, !isStale {
                writingNewCopy[key] = nil
            }
        }
        var profile = Self.profile(publicKey: key, snapshot: snapshot).withTags(isNewProfile ? [] : copy?.tags ?? [])
        // An avatar still to move shows until it moves, unless one was set on pubky.app meanwhile.
        if profile.imageUrl == nil, let pending = pendingAvatarUris[key], copyReadError == nil {
            profile = profile.withImageUrl(pending)
        }
        // While the new copy is being written, another device's may be there, or appear after this load's read, with tags an edit
        // must keep.
        profile.tagsUnread = note == false || copyReadError != nil || isReadAgain && copy == nil
        if isStale {
            profile = Self.withUnreadTags(profile)
        }
        remember(profile, for: key)
        guard !isStale else { return profile }
        // The copy keeps an avatar still to move, so it is left as is until the move, and one held back for a photo goes first.
        // A new profile's copy is written only where this load found none after a failed write: one there may be another device's.
        // The gate is checked last, after the await, so no save starts between the check and the refresh being tracked.
        // A copy only the second look found can be newer than the profile, so this load leaves it as it is.
        let isOutdatedCopy = !isReadAgain && !isNewProfile && copy != nil && copy != PubkyProfileData.from(profile: profile)
        if isMissingNewCopy || isOutdatedCopy, !Self.pubkyAppAvatarPending.contains(key), heldCopies[key] == nil,
           await isSignedIn(key)
        {
            // Another device can have written the copy since this load read it.
            if isOutdatedCopy {
                let stored: PubkyProfileData?
                do {
                    stored = try await profileIO.fetchBitkitProfile(key)
                } catch let error as CancellationError {
                    throw error
                } catch {
                    Logger.warn("Failed to read Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
                    let unread = Self.withUnreadTags(profile)
                    remember(unread, for: key)
                    return unread
                }
                if stored != copy {
                    if restarts > 0 {
                        return try await load(publicKey: publicKey, restarts: restarts - 1, seenRevisions: seen)
                    }
                    let unread = Self.withUnreadTags(profile)
                    remember(unread, for: key)
                    return unread
                }
            }
            guard writeGate.mayRefreshCopy(key, epoch: copyEpoch) else { return profile }
            let id = UUID()
            let refreshed = profile
            let refresh = Task { _ = try? await publishCopy(refreshed, expectedIdentity: key, generation: generation) }
            copyRefreshes[key, default: [:]][id] = refresh
            await refresh.value
            copyRefreshes[key]?[id] = nil
        }
        return profile
    }

    /// Saves `data` for `expectedIdentity`, or the signed-in identity. A save carrying the revision its form was built
    /// from writes only the fields that differ from that revision; one without a revision creates the profile, and is
    /// refused when a pubky.app profile exists by then. Throws `changedElsewhere` after reloading when pubky.app changed
    /// the profile since that revision. A new profile whose copy would hold nothing more than pubky.app does, with no
    /// earlier copy known to hold tags, is returned before the copy is written. A save without a base revision throws during
    /// a sign-out or wipe.
    func save(_ data: PubkyProfileData, expectedIdentity: String?) async throws {
        let data = Self.normalized(data)
        let key = try await identity(expectedIdentity)
        let generation = writeGate.generation(key)
        writeGate.beginSave(key)
        defer { writeGate.endSave(key) }
        // The sign-in a save without a base belongs to, which its copy is written for. Taken before anything is published.
        var signIn: Int?
        if data.baseRevision == nil {
            signIn = try await profileIO.admitSignIn()
        }
        // The form's own base decides: one loaded with the stored tags replaces them, so a later failed load cannot bring
        // back tags it removed. A form without a base may have been built after a load that failed, without the tags.
        let copyUnread = data.baseTagsUnread || (data.baseRevision == nil && tagsUnavailable.contains(key))
        let readEpoch = tagsReadEpochs[key, default: 0]
        var base: PubkyProfile?
        if let baseRevision = data.baseRevision {
            guard let known = profilesByRevision[key]?[baseRevision] else {
                _ = try? await load(publicKey: key)
                throw PubkyAppProfileError.changedElsewhere
            }
            base = known
        }
        var update = Self.update(from: base == nil ? Self.fitted(data) : data, base: base)
        // An avatar still in Bitkit's copy is moved by a later load rather than written to pubky.app as is. A form that
        // showed it and dropped it removes it.
        let hasBitkitAvatar = data.image.map(Self.isBitkitStorage) ?? false
        if let image = update.image, Self.isBitkitStorage(image) {
            update.image = nil
        }
        let published: PubkyProfile
        let revision: String
        if let base, let baseRevision = data.baseRevision, Self.isEmpty(update) {
            // Nothing pubky.app holds changed, as for a tag change, so only Bitkit's copy is written. It holds the whole
            // profile, so it is written only while pubky.app still has the revision the form was built from.
            guard try await profileIO.fetchPubkyProfile(key)?.revision == baseRevision else {
                _ = try? await load(publicKey: key)
                throw PubkyAppProfileError.changedElsewhere
            }
            published = base
            revision = baseRevision
        } else {
            let snapshot: PubkyProfileSnapshot
            do {
                snapshot = try await admitted(key, generation: generation) {
                    // Checked under the write gate, which a deletion holds until it ends.
                    if data.keepsDeletion, data.baseRevision == nil, PubkyProfileManager.isDeletionNoted(for: key) {
                        throw PubkyServiceError.identityChanged
                    }
                    return try await withPubkyAppScope(key) {
                        try await profileIO.publishPubkyProfile(update, data.baseRevision, key)
                    }
                }
            } catch PubkyError.ConcurrentUpdate {
                _ = try? await load(publicKey: key)
                throw PubkyAppProfileError.changedElsewhere
            }
            Self.pubkyAppProfileOwners.insert(key)
            published = Self.profile(publicKey: key, snapshot: snapshot)
            revision = snapshot.revision
        }
        // A tag-only save keeps its base, which shows the avatar still to move.
        let pubkyAppImage = published.imageUrl.flatMap { Self.isBitkitStorage($0) ? nil : $0 }
        if pubkyAppImage != nil || (!hasBitkitAvatar && !copyUnread) {
            Self.pubkyAppAvatarPending.remove(key)
        } else if hasBitkitAvatar {
            Self.pubkyAppAvatarPending.insert(key)
        }
        // For a profile that was only in Bitkit's copy, those the form opened with.
        let previousTags = base?.tags ?? data.baseTags ?? []
        // A load after the form opened couldn't read the tags, so the remembered ones don't tell what the form changed.
        // Those of a new profile whose copy is held back are known.
        let areBaseTagsUnread = base?.tagsUnread == true && !data.baseTagsUnread && heldCopies[key] == nil
        // The tags the form opened with tell what it changed: a load since then can have read others or none. A save without
        // them goes by the remembered ones, unless those are unread.
        let openedTags = data.baseTags ?? (areBaseTagsUnread ? nil : previousTags)
        // A copy write under way lands before the tags to keep are read, as an earlier profile's copy can be there until it does.
        if copyUnread || base != nil {
            for refresh in copyRefreshes[key, default: [:]].values {
                onCopyWriteWait?()
                await refresh.value
            }
        }
        // Nil while the copy still cannot be read: writing it then would drop the tags it holds.
        let stored = await storedCopy(for: key, copyUnread: copyUnread)
        var tags = stored.map { copy in
            copy.tags.map { Self.tags($0, changedBy: data, openedWith: data.baseTags ?? []) } ?? data.tags
        }
        // A profile created again after a deletion also keeps the tags another device added to the copy meanwhile.
        if !copyUnread, base != nil || data.baseTags != nil, let openedTags {
            tags = await storedTags(for: key, openedWith: openedTags, changedBy: data)
        }
        // The copy keeps an avatar still to move, so a later load can move it.
        let pendingAvatar = pubkyAppImage == nil && Self.pubkyAppAvatarPending.contains(key)
            ? (hasBitkitAvatar ? data.image : stored?.image.flatMap { Self.isBitkitStorage($0) ? $0 : nil })
            : nil
        // A deletion since this save began may have removed it.
        if writeGate.generation(key) == generation {
            pendingAvatarUris[key] = pendingAvatar
        }
        let profile = published.withImageUrl(pendingAvatar ?? pubkyAppImage).withTags(tags ?? previousTags)
        var copyError: Error?
        // A new profile whose copy isn't written now keeps nothing noted for an earlier one.
        if base == nil, tags == nil {
            writingNewCopy[key] = nil
        }
        if tags != nil {
            // A copy refresh begun before this save started would otherwise land after it with the old tags.
            for refresh in copyRefreshes[key, default: [:]].values {
                await refresh.value
            }
            let readAt = copyUnread ? readEpoch : nil
            // This save brings a later copy than one held back.
            let held = heldCopies.removeValue(forKey: key)
            // Not for a profile restored from the copy, whose tags are the right ones until it is written.
            if base == nil {
                writingNewCopy[key] = shownFromCopy[key] != nil ? nil : false
            }
            let mayReturnFirst = base == nil && pendingAvatar == nil && copyTags[key] == nil
            if mayReturnFirst, tags == [], let signIn {
                if data.isPhotoToFollow {
                    heldCopies[key] = HeldCopy(
                        profile: profile, generation: generation, readAt: readAt, signIn: signIn, shown: shownFromCopy[key]
                    )
                } else {
                    writeCopyLater(profile, for: key, generation: generation, readAt: readAt, signIn: signIn)
                }
            } else {
                do {
                    try await writeSavedCopy(profile, for: key, generation: generation, readAt: readAt, signIn: signIn)
                } catch {
                    copyError = error
                    // The server may have taken this one, so what stays held is as new, with the tags of the held one.
                    heldCopies[key] = held.map {
                        HeldCopy(
                            profile: profile.withTags($0.profile.tags), generation: generation, readAt: readAt, signIn: $0.signIn,
                            shown: $0.shown
                        )
                    }
                }
            }
        }
        // A tag change the copy did not take is reported, and the remembered base keeps the tags it last stored so a
        // retry is reported again.
        var storedProfile = tags != nil && copyError == nil ? profile : profile.withTags(previousTags)
        // While a copy is held back, another device's may be there by the save that follows, with tags that one must keep.
        storedProfile.tagsUnread = (copyUnread || areBaseTagsUnread) && (tags == nil || copyError != nil) || heldCopies[key] != nil
        remember(storedProfile, for: key)
        if let saveId = data.saveId {
            savedProfiles[saveId] = storedProfile
        }
        if tags == nil || copyError != nil, data.tags != openedTags || !data.triedTags.isEmpty {
            throw PubkyAppProfileError.tagsNotSaved(revision: revision)
        }
    }

    /// Writes the copy a save stores. A copy that could not be read before counts as read once this one is written, unless a
    /// load found otherwise since `readAt`.
    private func writeSavedCopy(
        _ profile: PubkyProfile, for key: String, generation: Int, readAt: Int?, signIn: Int? = nil
    ) async throws {
        try await publishCopy(profile, expectedIdentity: key, generation: generation, signIn: signIn)
        if let readAt, tagsReadEpochs[key, default: 0] == readAt {
            tagsUnavailable.remove(key)
        }
    }

    /// As `writeSavedCopy`, for a new profile whose save returns first. It counts as a save until it ends, so no load rewrites
    /// the copy meanwhile, a later save waits for it and writes its own copy after it, and a deletion refuses it or waits for
    /// it. Nothing is written once a sign-out, forget or wipe ran since `signIn`, and the write itself is refused while any
    /// other pubky is signed in.
    private func writeCopyLater(
        _ profile: PubkyProfile, for key: String, generation: Int, readAt: Int?, signIn: Int, held: HeldCopy? = nil
    ) {
        let id = UUID()
        writeGate.beginSave(key)
        copyRefreshes[key, default: [:]][id] = Task {
            defer {
                writeGate.endSave(key)
                copyRefreshes[key]?[id] = nil
            }
            if let held, await !mayWrite(over: held.shown, for: key) {
                return
            }
            do {
                try await writeSavedCopy(profile, for: key, generation: generation, readAt: readAt, signIn: signIn)
            } catch {
                Logger.warn("Created the profile without Bitkit's copy: \(error)", context: "PubkyAppProfileStore")
            }
        }
    }

    /// Writes the copy held back for a new profile's photo, without it, as `writeCopyLater` does. Does nothing once a save wrote
    /// a later one, or where a copy is stored by then other than the one the profile was restored from.
    func writeHeldCopy(publicKey: String) async {
        let key = Self.normalized(publicKey)
        guard let held = heldCopies.removeValue(forKey: key) else { return }
        writeCopyLater(held.profile, for: key, generation: held.generation, readAt: held.readAt, signIn: held.signIn, held: held)
    }

    /// Whether a copy may be written after time has passed, in which another device can have written one: only where none is
    /// stored, or the one there is `shown`, which the profile was restored from. Where it may not, a new profile's note is kept
    /// as failed, so a later load takes the copy that is there as the profile's own, or writes a missing one.
    private func mayWrite(over shown: PubkyProfileData?, for key: String) async -> Bool {
        do {
            guard let stored = try await profileIO.fetchBitkitProfile(key), stored != shown else { return true }
            noteTags(stored.tags, in: key)
        } catch {
            Logger.warn("Failed to read Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
        }
        markNewCopyFailed(key)
        return false
    }

    private func markNewCopyFailed(_ key: String) {
        if writingNewCopy[key] != nil {
            writingNewCopy[key] = true
        }
    }

    /// Calls `observer` as a save starts to wait for a copy write before it reads the copy; a test seam.
    func observeCopyWriteWait(_ observer: @escaping @Sendable () -> Void) {
        onCopyWriteWait = observer
    }

    /// Returns once the copy writes under way for `publicKey` have ended; a test seam.
    func waitForCopyWrites(publicKey: String) async {
        for write in copyRefreshes[Self.normalized(publicKey), default: [:]].values {
            await write.value
        }
    }

    /// The profile a save stored, by the id its data carried; read once.
    func savedProfile(saveId: UUID) async -> PubkyProfile? {
        savedProfiles.removeValue(forKey: saveId)
    }

    /// What a save keeps from Bitkit's copy when its form was built without it, as the form then lacked its tags and the
    /// avatar still to move: no tags when the form showed the stored ones or none are stored, and nil while the copy still
    /// cannot be read.
    private func storedCopy(for key: String, copyUnread: Bool) async -> (tags: [String]?, image: String?)? {
        guard copyUnread else { return (nil, pendingAvatarUris[key]) }
        do {
            let data = try await profileIO.fetchBitkitProfile(key)
            return (data?.tags, data.flatMap { $0.image ?? pendingAvatarUris[key] })
        } catch {
            return nil
        }
    }

    /// The copy's tags with what the form changed of `openedTags`, so those another device changed since then stay as they
    /// are. Where none did, the form's are stored as they are. Nil while the copy can't be read.
    private func storedTags(for key: String, openedWith openedTags: [String], changedBy form: PubkyProfileData) async -> [String]? {
        do {
            let stored = try await profileIO.fetchBitkitProfile(key)?.tags
            guard let stored, stored != openedTags else { return form.tags }
            return Self.tags(stored, changedBy: form, openedWith: openedTags)
        } catch {
            Logger.warn("Failed to read Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
            return nil
        }
    }

    /// The stored tags, where those the form changed since it opened, also with a save that failed, are as it has them now.
    static func tags(_ storedTags: [String], changedBy form: PubkyProfileData, openedWith openedTags: [String]) -> [String] {
        let changed = form.triedTags.union(PubkyProfileData.changedTags(from: openedTags, to: form.tags))
        return storedTags.filter { form.tags.contains($0) || !changed.contains($0) }
            + form.tags.filter { changed.contains($0) && !storedTags.contains($0) }
    }

    private static func withUnreadTags(_ profile: PubkyProfile) -> PubkyProfile {
        var profile = profile.withTags([])
        profile.tagsUnread = true
        return profile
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

    /// Uploads a JPEG avatar as a pubky.app blob and file and returns the file URI for the profile image.
    func uploadAvatar(_ jpegData: Data, expectedIdentity: String?) async throws -> String {
        let key = try await identity(expectedIdentity)
        return try await withPubkyAppScope(key) {
            try await PubkyService.uploadPubkyAppAvatar(bytes: jpegData, contentType: "image/jpeg", expectedIdentity: key)
        }
    }

    /// A profile fitted to pubky.app's limits, for a profile written there without a base: text on one line and cut to
    /// length, and only links pubky.app can hold, at most five.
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

    /// Deletes Bitkit's copy of the profile and, unless `keepPubkyAppProfile`, its pubky.app profile. Writes already under
    /// way finish first, and no load or save writes while it runs or, when it started before, after it, so neither profile
    /// is written back once deleted.
    func deleteProfile(expectedIdentity: String, keepPubkyAppProfile: Bool) async throws {
        let key = Self.normalized(expectedIdentity)
        writeGate.beginDeletion(key)
        defer { writeGate.endDeletion(key) }
        // Also where the reply is lost: the avatar of a profile that is gone never goes to the next one.
        var mayBeDeleted = false
        defer {
            if mayBeDeleted {
                pendingAvatarUris[key] = nil
            }
        }
        if writeGate.hasWritesInFlight(key) {
            await withCheckedContinuation { writeGate.onWritesSettled(key, $0) }
        }
        try await withPubkyAppScope(key) {
            if !keepPubkyAppProfile, let revision = try await profileIO.fetchPubkyProfile(key)?.revision {
                Self.pubkyAppProfileOwners.insert(key)
                mayBeDeleted = true
                do {
                    try await profileIO.deletePubkyProfile(revision, key)
                } catch let error as PubkyError {
                    // Refused, so nothing was deleted.
                    if case .ConcurrentUpdate = error {
                        mayBeDeleted = false
                    }
                    throw error
                }
                profilesByRevision[key] = nil
                revisionOrder[key] = nil
            }
            mayBeDeleted = true
            try await profileIO.deleteBitkitProfile(key)
            copyTags[key] = nil
            writingNewCopy[key] = nil
            shownFromCopy[key] = nil
            heldCopies[key] = nil
        }
    }

    private func migrate(_ data: PubkyProfileData, publicKey: String, generation: Int) async -> PubkyProfileSnapshot? {
        let fitted = Self.fitted(data)
        // An avatar already on pubky.app is kept as is; one in Bitkit's storage is moved below.
        let keptImage = data.image.flatMap { Self.isPubkyAppFile($0) ? $0 : nil }
        let update = PubkyProfileUpdate(
            name: fitted.name,
            bio: fitted.bio,
            image: keptImage,
            links: fitted.links.map { BitkitCore.PubkyProfileLink(title: $0.label, url: $0.url) }
        )
        // Recorded before the profile is created without it, so an app stopped before the move still retries it.
        if let uri = data.image, Self.isBitkitStorage(uri) {
            Self.pubkyAppAvatarPending.insert(publicKey)
        }
        let snapshot: PubkyProfileSnapshot
        do {
            snapshot = try await admitted(publicKey, generation: generation) {
                try await withPubkyAppScope(publicKey) {
                    try await profileIO.publishPubkyProfile(update, nil, publicKey)
                }
            }
            Logger.info("Moved Bitkit profile to pubky.app", context: "PubkyAppProfileStore")
        } catch {
            Logger.warn("Failed to move Bitkit profile to pubky.app: \(error)", context: "PubkyAppProfileStore")
            return nil
        }
        guard let uri = data.image, Self.isBitkitStorage(uri) else { return snapshot }
        return await moveAvatar(uri, onto: snapshot, publicKey: publicKey, generation: generation) ?? snapshot
    }

    private func movePendingAvatar(
        _ copyImage: String?,
        onto snapshot: PubkyProfileSnapshot,
        publicKey: String,
        generation: Int
    ) async -> PubkyProfileSnapshot? {
        // An avatar set on pubky.app meanwhile wins over the one still to move.
        guard snapshot.profile.image == nil, let uri = copyImage, Self.isBitkitStorage(uri) else {
            Self.pubkyAppAvatarPending.remove(publicKey)
            return nil
        }
        return await moveAvatar(uri, onto: snapshot, publicKey: publicKey, generation: generation)
    }

    private func moveAvatar(
        _ uri: String,
        onto snapshot: PubkyProfileSnapshot,
        publicKey: String,
        generation: Int
    ) async -> PubkyProfileSnapshot? {
        do {
            let moved = try await admitted(publicKey, generation: generation) { try await withPubkyAppScope(publicKey) {
                let bytes = try await profileIO.fetchAvatar(uri)
                let image = try await PubkyService.uploadPubkyAppAvatar(
                    bytes: bytes,
                    contentType: Self.contentType(for: uri),
                    expectedIdentity: publicKey
                )
                return try await profileIO.publishPubkyProfile(
                    PubkyProfileUpdate(name: nil, bio: nil, image: image, links: nil),
                    snapshot.revision,
                    publicKey
                )
            } }
            Self.pubkyAppAvatarPending.remove(publicKey)
            return moved
        } catch {
            Logger.warn("Failed to move avatar to pubky.app: \(error)", context: "PubkyAppProfileStore")
            return nil
        }
    }

    /// Reads Bitkit's profile copy: a `paykit.profile` document whose `extra` holds Bitkit's own profile fields.
    static func bitkitProfile(from data: Data) throws -> PubkyProfileData {
        let document = try JSONDecoder().decode(BitkitProfileDocument.self, from: data)
        guard document.version == 1, document.kind == "paykit.profile" else {
            throw Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Unsupported Bitkit profile copy"))
        }
        let extra = document.extra
        return PubkyProfileData(
            name: document.displayName ?? extra?.name ?? "",
            bio: extra?.bio ?? "",
            image: document.imageUri ?? extra?.image,
            links: extra?.links ?? [],
            tags: extra?.tags ?? []
        )
    }

    /// Bitkit's profile copy as Paykit v0.1 writes it, so its clients read it too: the profile in `extra`, with the name
    /// and avatar Paykit's profile rules accept also in `display_name` and `image_uri`.
    static func bitkitProfileDocument(from data: PubkyProfileData) throws -> Data {
        try JSONEncoder().encode(BitkitProfileCopy(
            displayName: paykitProfileText(data.name, maxLength: paykitDisplayNameMaxLength),
            imageUri: data.image.flatMap { paykitProfileText($0, maxLength: paykitImageUriMaxLength) },
            extra: data
        ))
    }

    // Paykit's profile limits (`PaykitProfile::validate`), which v0.1 clients check when they read the copy.
    private static let paykitDisplayNameMaxLength = 128
    private static let paykitImageUriMaxLength = 2048

    private static func paykitProfileText(_ text: String, maxLength: Int) -> String? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.unicodeScalars.count <= maxLength,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        return text
    }

    private struct BitkitProfileCopy: Encodable {
        let version = 1
        let kind = "paykit.profile"
        let displayName: String?
        let imageUri: String?
        let extra: PubkyProfileData

        private enum CodingKeys: String, CodingKey {
            case version, kind, extra
            case displayName = "display_name"
            case imageUri = "image_uri"
        }
    }

    private struct BitkitProfileDocument: Decodable {
        let version: Int
        let kind: String
        let displayName: String?
        let imageUri: String?
        let extra: PubkyProfileData?

        private enum CodingKeys: String, CodingKey {
            case version, kind, extra
            case displayName = "display_name"
            case imageUri = "image_uri"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            kind = try container.decode(String.self, forKey: .kind)
            displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
            imageUri = try container.decodeIfPresent(String.self, forKey: .imageUri)
            extra = try? container.decodeIfPresent(PubkyProfileData.self, forKey: .extra)
        }
    }

    /// Runs a write of a load or save that started at `generation`, refused during a deletion or after one that began
    /// since.
    private func admitted<T>(_ key: String, generation: Int, _ write: () async throws -> T) async throws -> T {
        try writeGate.admit(key, generation: generation)
        defer { writeGate.end(key) }
        return try await write()
    }

    private func publishCopy(_ profile: PubkyProfile, expectedIdentity: String, generation: Int, signIn: Int? = nil) async throws {
        do {
            try await admitted(expectedIdentity, generation: generation) {
                try await profileIO.publishBitkitProfile(PubkyProfileData.from(profile: profile), expectedIdentity, signIn)
            }
            noteTags(profile.tags, in: expectedIdentity)
            writingNewCopy[expectedIdentity] = nil
            shownFromCopy[expectedIdentity] = nil
        } catch {
            markNewCopyFailed(expectedIdentity)
            Logger.warn("Failed to update Bitkit profile copy: \(error)", context: "PubkyAppProfileStore")
            throw error
        }
    }

    private func noteTags(_ tags: [String], in key: String) {
        copyTags[key] = tags.isEmpty ? nil : tags
    }

    /// The homeserver refuses an ended session, and one from a build before pubky.app profile writes lacks its scope: signs in
    /// again once and repeats `operation`, only while `identity` is still signed in, so a sign-out that lands meanwhile is
    /// never undone.
    private func withPubkyAppScope<T>(_ identity: String, _ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch PubkyError.Identity {
            try await profileIO.reauthenticate(identity)
            return try await operation()
        }
    }

    static func update(from data: PubkyProfileData, base: PubkyProfile?) -> PubkyProfileUpdate {
        let links = data.links.map { BitkitCore.PubkyProfileLink(title: $0.label, url: $0.url) }
        guard let base else {
            return PubkyProfileUpdate(name: data.name, bio: data.bio, image: data.image, links: links)
        }
        let baseLinks = base.links.map { PubkyProfileData.Link(label: $0.label, url: $0.url) }
        return PubkyProfileUpdate(
            name: data.name == base.name ? nil : data.name,
            bio: data.bio == base.bio ? nil : data.bio,
            // An empty image removes it.
            image: data.image == base.imageUrl ? nil : data.image ?? "",
            links: data.links == baseLinks ? nil : links
        )
    }

    private static func isEmpty(_ update: PubkyProfileUpdate) -> Bool {
        update.name == nil && update.bio == nil && update.image == nil && update.links == nil
    }

    private static func profile(publicKey: String, snapshot: PubkyProfileSnapshot) -> PubkyProfile {
        var profile = PubkyProfile(publicKey: publicKey, pubkyProfile: snapshot.profile)
        profile.revision = snapshot.revision
        return profile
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

    /// The reason bitkit-core gives when a social v1 profile holds a link that is not an http(s) URL
    /// (`src/modules/pubky/profile_json.rs`). Check it again when bitkit-core is updated.
    static let nonWebLinkReason = "Pubky profile link URL must be a canonical http or https URL"

    /// The link pubky.app refused a social v1 profile for because it is not a web link: the first such link, as the others
    /// passed. Any other refusal names no link.
    static func rejectedLink(for error: Error, links: [PubkyProfileData.Link]) -> PubkyProfileData.Link? {
        guard case let .InvalidInput(reason)? = error as? PubkyError, reason == nonWebLinkReason else { return nil }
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

    private static func isBitkitStorage(_ uri: String) -> Bool {
        uri.contains("/pub/paykit/")
    }

    private static func isPubkyAppFile(_ uri: String) -> Bool {
        (uri.contains("/pub/pubky.app/files/") || uri.contains("/pub/social/v1/files/"))
            && uri.unicodeScalars.count <= linkUrlMaxLength
    }

    private static func contentType(for uri: String) -> String {
        switch uri.split(separator: ".").last?.lowercased() {
        case "png": "image/png"
        case "webp": "image/webp"
        case "gif": "image/gif"
        default: "image/jpeg"
        }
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
}
