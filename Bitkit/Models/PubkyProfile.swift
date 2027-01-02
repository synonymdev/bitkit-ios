import BitkitCore
import Foundation

// MARK: - PubkyProfileData

struct PubkyProfileData: Codable, Equatable {
    var name: String
    var bio: String
    var image: String?
    var links: [Link]
    var tags: [String]
    /// The pubky.app revision an edit started from; never part of the published copy.
    var baseRevision: String?
    /// Whether the profile the edit started from lacked the stored tags, as the copy could not be read; never published.
    var baseTagsUnread = false
    /// The tags that profile showed, for a save to tell whether the edit changed them; never published.
    var baseTags: [String]?
    /// The tags the edit's failed saves added or removed, which can be stored all the same; never published.
    var triedTags: Set<String> = []
    /// Identifies the save, so its caller can read back the profile it stored; never part of the published copy.
    var saveId: UUID?
    /// Whether a new profile gets its photo with a save that follows, which writes the copy; never published.
    var isPhotoToFollow = false
    /// Whether a save without a base revision refuses to recreate a profile whose deletion is still open; never published.
    var keepsDeletion = false

    private enum CodingKeys: String, CodingKey {
        case name, bio, image, links, tags
    }

    /// The tags a form holds more or fewer copies of than it opened with.
    static func changedTags(from openedTags: [String], to tags: [String]) -> Set<String> {
        Set(openedTags + tags).filter { tag in openedTags.count { $0 == tag } != tags.count { $0 == tag } }
    }

    struct Link: Codable, Equatable {
        let label: String
        let url: String

        init(label: String, url: String) {
            self.label = label
            self.url = url
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
            url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        }
    }

    init(name: String, bio: String, image: String?, links: [Link], tags: [String]) {
        self.name = name
        self.bio = bio
        self.image = image
        self.links = links
        self.tags = tags
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        bio = try container.decodeIfPresent(String.self, forKey: .bio) ?? ""
        image = try container.decodeIfPresent(String.self, forKey: .image)
        links = try container.decodeIfPresent([Link].self, forKey: .links) ?? []
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
    }

    func toProfile(publicKey: String, status: String? = nil) -> PubkyProfile {
        PubkyProfile(
            publicKey: publicKey,
            name: name,
            bio: bio,
            imageUrl: image,
            links: links.map { PubkyProfileLink(label: $0.label, url: $0.url) },
            tags: tags,
            status: status
        )
    }

    static func from(profile: PubkyProfile) -> PubkyProfileData {
        PubkyProfileData(
            name: profile.name,
            bio: profile.bio,
            image: profile.imageUrl,
            links: profile.links.map { Link(label: $0.label, url: $0.url) },
            tags: profile.tags
        )
    }

    func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    static func decode(from jsonString: String) throws -> PubkyProfileData {
        guard let data = jsonString.data(using: .utf8) else {
            throw NSError(domain: "PubkyProfileData", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid UTF-8"])
        }
        return try JSONDecoder().decode(PubkyProfileData.self, from: data)
    }
}

// MARK: - PubkyProfileLink

struct PubkyProfileLink: Identifiable {
    let id = UUID()
    let label: String
    let url: String
}

// MARK: - PubkyProfile

struct PubkyProfile {
    let publicKey: String
    let name: String
    let bio: String
    let imageUrl: String?
    let links: [PubkyProfileLink]
    let tags: [String]
    let status: String?
    /// The pubky.app revision this profile was read or saved at, for a save to check against.
    var revision: String?
    /// Set when Bitkit's copy could not be read, so `tags` are not the stored ones and a save keeps those.
    var tagsUnread = false

    func withImageUrl(_ imageUrl: String?) -> PubkyProfile {
        var profile = PubkyProfile(publicKey: publicKey, name: name, bio: bio, imageUrl: imageUrl, links: links, tags: tags, status: status)
        profile.revision = revision
        profile.tagsUnread = tagsUnread
        return profile
    }

    var truncatedPublicKey: String {
        Self.truncate(publicKey)
    }

    init(publicKey: String, pubkyProfile: BitkitCore.PubkyProfile) {
        self.publicKey = publicKey
        name = pubkyProfile.name
        bio = pubkyProfile.bio ?? ""
        imageUrl = pubkyProfile.image
        links = (pubkyProfile.links ?? []).map { PubkyProfileLink(label: $0.title, url: $0.url) }
        tags = []
        status = pubkyProfile.status
    }

    init(publicKey: String, name: String, bio: String, imageUrl: String?, links: [PubkyProfileLink], tags: [String] = [], status: String?) {
        self.publicKey = publicKey
        self.name = name
        self.bio = bio
        self.imageUrl = imageUrl
        self.links = links
        self.tags = tags
        self.status = status
    }

    static func placeholder(publicKey: String) -> PubkyProfile {
        PubkyProfile(
            publicKey: publicKey,
            name: PubkyProfile.truncate(publicKey),
            bio: "",
            imageUrl: nil,
            links: [],
            status: nil
        )
    }

    /// Holds nothing beyond what `placeholder(publicKey:)` makes from the key, as for a contact whose lookup failed.
    var isPlaceholder: Bool {
        name == Self.truncate(publicKey) && bio.isEmpty && imageUrl == nil && links.isEmpty && tags.isEmpty && status == nil
    }

    static func forDisplay(publicKey: String, name: String?, imageUrl: String?) -> PubkyProfile {
        PubkyProfile(
            publicKey: publicKey,
            name: name ?? PubkyProfile.truncate(publicKey),
            bio: "",
            imageUrl: imageUrl,
            links: [],
            status: nil
        )
    }

    func withTags(_ tags: [String]) -> PubkyProfile {
        var profile = PubkyProfile(publicKey: publicKey, name: name, bio: bio, imageUrl: imageUrl, links: links, tags: tags, status: status)
        profile.revision = revision
        profile.tagsUnread = tagsUnread
        return profile
    }

    func withNameFallback(_ fallbackName: String?) -> PubkyProfile {
        guard name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let fallbackName,
              !fallbackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return self }
        return PubkyProfile(
            publicKey: publicKey,
            name: fallbackName,
            bio: bio,
            imageUrl: imageUrl,
            links: links,
            tags: tags,
            status: status
        )
    }

    private static func truncate(_ key: String) -> String {
        PubkyPublicKeyFormat.displayTruncated(key)
    }
}

// MARK: - pubky.app profile limits

/// Limits pubky-app-specs sets on the pubky.app profile.
enum PubkyAppProfileLimits {
    static let nameLength = 3 ... 50
    static let bioMaxLength = 160
    static let maxLinks = 5
    static let linkTitleMaxLength = 100
    static let linkUrlMaxLength = 300

    /// pubky.app counts Unicode scalars, not characters.
    static func isValidName(_ name: String) -> Bool {
        nameLength.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count)
    }

    /// `text` cut to `maxLength` Unicode scalars, or nil when it already fits.
    static func capped(_ text: String, to maxLength: Int) -> String? {
        guard text.unicodeScalars.count > maxLength else { return nil }
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(maxLength)))
    }
}

/// Why pubky.app would refuse a profile link, checked on the label and URL a profile save sends.
enum PubkyAppLinkError: Equatable {
    case labelEmpty
    case labelTooLong
    case urlTooLong
    case urlInvalid

    var message: String {
        switch self {
        case .labelEmpty:
            t("profile__link_error_label_stored")
        case .labelTooLong:
            t("profile__link_error_label_length")
        case .urlTooLong:
            t("profile__link_error_url_length")
        case .urlInvalid:
            t("profile__link_error_url_invalid")
        }
    }

    var isLabelError: Bool {
        self == .labelEmpty || self == .labelTooLong
    }

    /// The message under a profile form row, which edits only the URL: a label pubky.app refuses means adding the link
    /// again.
    var rowMessage: String {
        isLabelError ? t("profile__link_error_label_stored") : message
    }
}
