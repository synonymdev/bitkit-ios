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

    var linkData: [PubkyProfileData.Link] {
        links.map { PubkyProfileData.Link(label: $0.label, url: $0.url) }
    }

    private var isChanged: Bool {
        username != loaded.name || bio != loaded.bio || linkData != loaded.links || tags != loaded.tags
            || avatarImage != nil || selectedPhotoItem != nil
    }

    func load(from pubkyProfile: PubkyProfileManager) {
        guard let profile = pubkyProfile.profile else { return }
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
            guard revision != baseRevision, knowsOfChange || !isChanged else { return }
            keepEdits(on: pubkyProfile.profile)
        case .copy:
            keepEdits(on: pubkyProfile.profile)
        case .nothing:
            // A save creates the profile again from the form.
            baseRevision = nil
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

    private func start(from profile: PubkyProfile) {
        loaded = PubkyProfileData(
            name: profile.name,
            bio: profile.bio,
            image: nil,
            links: profile.links.map { PubkyProfileData.Link(label: $0.label, url: $0.url) },
            tags: baseTags ?? []
        )
        baseRevision = profile.revision
        baseTagsUnread = profile.tagsUnread
    }
}
