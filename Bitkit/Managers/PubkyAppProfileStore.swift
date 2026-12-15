import BitkitCore
import Foundation

enum PubkyAppProfileError: LocalizedError {
    /// The pubky.app profile changed since Bitkit loaded it, so the save was not applied.
    case changedElsewhere

    var errorDescription: String? {
        switch self {
        case .changedElsewhere: t("profile__edit_changed_error")
        }
    }
}

/// Orders profile writes with profile deletion per identity. A deletion refuses every write until it ends and every
/// later write of a load or save that started before it, and waits for the writes already under way.
struct ProfileWriteGate {
    private var generations: [String: Int] = [:]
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

    func hasWritesInFlight(_ key: String) -> Bool {
        writesInFlight[key, default: 0] > 0
    }

    mutating func onWritesSettled(_ key: String, _ continuation: CheckedContinuation<Void, Never>) {
        writesSettled[key, default: []].append(continuation)
    }
}

/// The identity's own pubky.app profile, which Bitkit reads and edits directly. A save writes only the fields that differ
/// from the loaded profile, at the revision it was loaded at, so an edit made in pubky.app is never overwritten. A profile
/// held only in Bitkit's own copy, from before Bitkit wrote pubky.app, is moved there.
actor PubkyAppProfileStore {
    static let shared = PubkyAppProfileStore()

    struct ProfileIO: Sendable {
        let currentPublicKey: @Sendable () async -> String?
        let fetchPubkyProfile: @Sendable (String) async throws -> PubkyProfileSnapshot?
        let publishPubkyProfile: @Sendable (PubkyProfileUpdate, String?, String) async throws -> PubkyProfileSnapshot
        let fetchBitkitProfile: @Sendable (String) async throws -> PubkyProfileData?

        static let live = Self(
            currentPublicKey: { await PubkyService.currentPublicKey() },
            fetchPubkyProfile: { try await PubkyService.fetchPubkyProfileWithRevision(publicKey: $0) },
            publishPubkyProfile: { update, revision, identity in
                try await PubkyService.publishPubkyProfile(update, expectedRevision: revision, expectedIdentity: identity)
            },
            fetchBitkitProfile: { publicKey in
                try await PubkyService.fetchBitkitProfileCopy(publicKey: publicKey).map(PubkyAppProfileStore.bitkitProfile(from:))
            }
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
    private var writeGate = ProfileWriteGate()
    private static let rememberedRevisions = 8

    /// Loads the profile. An identity that is signed in and has only Bitkit's copy moves it to pubky.app first; until that
    /// move happens (signed out, or it cannot finish) the copy is shown and the next save creates the pubky.app profile.
    func load(publicKey: String) async throws -> PubkyProfile {
        let key = Self.normalized(publicKey)
        let generation = writeGate.generation(key)
        let snapshot: PubkyProfileSnapshot
        if let current = try await profileIO.fetchPubkyProfile(key) {
            Self.pubkyAppProfileOwners.insert(key)
            if Self.pubkyAppAvatarPending.contains(key), await isSignedIn(key) {
                snapshot = await movePendingAvatar(onto: current, publicKey: key, generation: generation) ?? current
            } else {
                snapshot = current
            }
        } else {
            guard !Self.pubkyAppProfileOwners.contains(key), let copy = try await profileIO.fetchBitkitProfile(key) else {
                throw PubkyServiceError.profileNotFound
            }
            guard await isSignedIn(key), let migrated = await migrate(copy, publicKey: key, generation: generation) else {
                return copy.toProfile(publicKey: key)
            }
            Self.pubkyAppProfileOwners.insert(key)
            snapshot = migrated
        }
        let profile = Self.profile(publicKey: key, snapshot: snapshot)
        remember(profile, for: key)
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
        // An avatar still in Bitkit's copy is moved by a later load rather than written to pubky.app as is.
        let hasBitkitAvatar = data.image.map(Self.isBitkitStorage) ?? false
        if let image = update.image, Self.isBitkitStorage(image) {
            update.image = nil
        }
        let snapshot: PubkyProfileSnapshot
        do {
            snapshot = try await admitted(key, generation: generation) {
                try await withPubkyAppScope(key) {
                    try await profileIO.publishPubkyProfile(update, data.baseRevision, key)
                }
            }
        } catch PubkyError.ConcurrentUpdate {
            _ = try? await load(publicKey: key)
            throw PubkyAppProfileError.changedElsewhere
        }
        Self.pubkyAppProfileOwners.insert(key)
        if snapshot.profile.image != nil {
            Self.pubkyAppAvatarPending.remove(key)
        } else if hasBitkitAvatar {
            Self.pubkyAppAvatarPending.insert(key)
        }
        let profile = Self.profile(publicKey: key, snapshot: snapshot)
        remember(profile, for: key)
        if let saveId = data.saveId {
            savedProfiles[saveId] = profile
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
        if writeGate.hasWritesInFlight(key) {
            await withCheckedContinuation { writeGate.onWritesSettled(key, $0) }
        }
        if !keepPubkyAppProfile, let revision = try await PubkyService.fetchPubkyProfileWithRevision(publicKey: key)?.revision {
            try await withPubkyAppScope(key) {
                try await PubkyService.deletePubkyProfile(expectedRevision: revision, expectedIdentity: key)
            }
            profilesByRevision[key] = nil
            revisionOrder[key] = nil
        }
        try await PubkyService.deleteBitkitProfileCopy(expectedIdentity: key)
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

    private func movePendingAvatar(onto snapshot: PubkyProfileSnapshot, publicKey: String, generation: Int) async -> PubkyProfileSnapshot? {
        let copy: PubkyProfileData?
        do {
            copy = try await profileIO.fetchBitkitProfile(publicKey)
        } catch {
            return nil
        }
        // An avatar set on pubky.app meanwhile wins over the one still to move.
        guard snapshot.profile.image == nil, let uri = copy?.image, Self.isBitkitStorage(uri) else {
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
                let bytes = try await PubkyService.fetchFile(uri: uri, maxBytes: Self.avatarMaxBytes)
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

    /// Sessions from builds before pubky.app profile writes lack its scope; sign in again once to gain it, only while
    /// `identity` is still signed in, so a sign-out that lands meanwhile is never undone.
    private func withPubkyAppScope<T>(_ identity: String, _ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch PubkyError.Identity {
            try await PubkyService.reauthenticate(expectedIdentity: identity)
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
