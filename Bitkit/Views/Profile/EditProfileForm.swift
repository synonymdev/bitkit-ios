import PhotosUI
import SwiftUI

/// What Edit Profile shows, and the profile it started from. After a failed deletion it keeps what the user changed, and takes
/// the rest from what is there by then.
@Observable
@MainActor
final class EditProfileForm {
    var username = ""
    var bio = ""
    var links: [ProfileLinkInput] = []
    var tags: [String] = []
    var selectedPhotoItem: PhotosPickerItem?
    var avatarImage: UIImage?
    var rejectedLink: PubkyProfileData.Link?
    var baseRevision: String?
    var baseTagsUnread = false
    var baseTags: [String]?
    var triedTags: Set<String> = []
    /// What the form showed of the profile it started from.
    private(set) var loaded = PubkyProfileData(name: "", bio: "", image: nil, links: [], tags: [])
    /// Whether it isn't known yet what a failed deletion left of the profile.
    private(set) var isReloadOwed = false
    private var hasFailedDeletion = false
    private var isLoaded = false
    /// Cleared once the user leaves the form, which a save that hasn't begun must not outlive.
    var isShown = true

    var linkData: [PubkyProfileData.Link] {
        links.map { PubkyProfileData.Link(label: $0.label, url: $0.url) }
    }

    private var isChanged: Bool {
        username != loaded.name || bio != loaded.bio || linkData != loaded.links || tags != loaded.tags
            || avatarImage != nil || selectedPhotoItem != nil
    }

    /// Once, as the screen appears again when the user comes back from another one.
    func open(from pubkyProfile: PubkyProfileManager) {
        guard !isLoaded else { return }
        load(from: pubkyProfile)
    }

    /// Whether the user still looks at the form, which the save then closes. Else the form loads what was saved when it opens again.
    func endSave() -> Bool {
        if !isShown {
            isLoaded = false
            avatarImage = nil
        }
        return isShown
    }

    private func load(from pubkyProfile: PubkyProfileManager) {
        guard let profile = pubkyProfile.profile else { return }
        isLoaded = true
        username = profile.name
        bio = profile.bio
        links = profile.links.map { ProfileLinkInput(label: $0.label, url: $0.url) }
        rejectedLink = nil
        tags = profile.tags
        baseTags = profile.tags
        triedTags = []
        start(from: profile)
        // A deletion can have failed before the form opened.
        hasFailedDeletion = pubkyProfile.isProfileDeletionOpen
        isReloadOwed = hasFailedDeletion
    }

    /// Looks at what a failed deletion left first, where that isn't known. False once the session ended or the user left the form.
    func maySave(to pubkyProfile: PubkyProfileManager) async throws -> Bool {
        guard isReloadOwed else { return true }
        let session = pubkyProfile.currentSession
        do {
            try await reloadAfterFailedDeletion(from: pubkyProfile)
        } catch {
            guard isShown, pubkyProfile.currentSession == session else { return false }
            throw error
        }
        return isShown && pubkyProfile.currentSession == session
    }

    /// The edit stays in the form after a failed deletion, so the text for a changed profile, to make it again, doesn't fit.
    func errorDescription(for error: Error) -> String {
        if hasFailedDeletion, case PubkyAppProfileError.changedElsewhere = error {
            return t("other__try_again")
        }
        return AppViewModel.toastDescription(for: error)
    }

    /// The deletion can have taken the profile on pubky.app, so a save must not start from the one the form opened with. Throws,
    /// with the form as it is, while it can't be told what is left. An edit of a profile that changed since is refused once,
    /// unless the user `knowsOfChange`.
    func reloadAfterFailedDeletion(from pubkyProfile: PubkyProfileManager, knowsOfChange: Bool = false) async throws {
        hasFailedDeletion = true
        isReloadOwed = true
        guard let left = try await pubkyProfile.reloadAfterFailedDeletion() else { throw PubkyAppProfileError.changedElsewhere }
        isReloadOwed = false
        switch left {
        case let .published(revision):
            guard revision == baseRevision || knowsOfChange || !isChanged else { return }
            keepEdits(on: pubkyProfile.profile)
        case .copy:
            keepEdits(on: pubkyProfile.profile)
        case .nothing:
            // A save creates the profile again from the form, with all of its tags.
            baseRevision = nil
            baseTags = []
        }
    }

    /// After a save was refused as the profile had changed. The public endpoints stay withdrawn after a failed deletion, as
    /// nothing was saved.
    func reloadAfterRefusedSave(from pubkyProfile: PubkyProfileManager) async {
        guard hasFailedDeletion else {
            await pubkyProfile.loadProfile()
            avatarImage = nil
            load(from: pubkyProfile)
            return
        }
        // Where it fails, the next save tries it again.
        try? await reloadAfterFailedDeletion(from: pubkyProfile, knowsOfChange: true)
    }

    private func keepEdits(on profile: PubkyProfile?) {
        guard let profile else { return }
        if username == loaded.name {
            username = profile.name
        }
        if bio == loaded.bio {
            bio = profile.bio
        }
        if linkData == loaded.links {
            links = profile.links.map { ProfileLinkInput(label: $0.label, url: $0.url) }
            rejectedLink = nil
        } else {
            // Those another device added stay, as far as there is room.
            let added = profile.links
                .map { PubkyProfileData.Link(label: $0.label, url: $0.url) }
                .filter { !loaded.links.contains($0) && !linkData.contains($0) }
            links += added.prefix(max(0, PubkyAppProfileLimits.maxLinks - links.count)).map { ProfileLinkInput(label: $0.label, url: $0.url) }
        }
        // Unread ones stay as the form has them, and a save adds its changes to the stored ones.
        if !profile.tagsUnread {
            var form = PubkyProfileData(name: username, bio: bio, image: nil, links: [], tags: tags)
            form.triedTags = triedTags
            tags = PubkyAppProfileStore.tags(profile.tags, changedBy: form, openedWith: baseTags ?? [])
            baseTags = profile.tags
            triedTags = []
        }
        start(from: profile)
    }

    /// Goes on from the fields a save stored, though its picture or tags were not. What changed since it was `sent` stays.
    func goOn(from stored: PubkyProfile, sent: PubkyProfileData) {
        if username == sent.name {
            username = stored.name
        }
        if bio == sent.bio {
            bio = stored.bio
        }
        let isSentLinks = linkData == sent.links
        loaded = formData(of: stored)
        if isSentLinks, linkData != loaded.links {
            links = stored.links.map { ProfileLinkInput(label: $0.label, url: $0.url) }
        }
    }

    private func start(from profile: PubkyProfile) {
        loaded = formData(of: profile)
        baseRevision = profile.revision
        baseTagsUnread = profile.tagsUnread
    }

    private func formData(of profile: PubkyProfile) -> PubkyProfileData {
        PubkyProfileData(
            name: profile.name,
            bio: profile.bio,
            image: nil,
            links: profile.links.map { PubkyProfileData.Link(label: $0.label, url: $0.url) },
            tags: baseTags ?? []
        )
    }
}
