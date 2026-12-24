import Combine
import Foundation

/// The contacts' profiles as each identity edited them. They stay when an identity signs out and never show for another
/// one. The metadata backup carries them. Shared across actors: every read-modify-write holds `lock`.
struct ContactEdits {
    static let key = "pubkyContactEdits"
    /// Where versions before 3.3 kept the signed-in identity's edits, without the identity.
    static let olderKey = "pubkyContactProfileOverrides"
    /// Stands for the identity of an edit from a version that kept none, until one that has the contact signs in.
    static let unknownIdentity = ""
    private static let lock = NSLock()
    private nonisolated(unsafe) static let changed = PassthroughSubject<Void, Never>()
    var defaults: UserDefaults = .standard

    /// Fires when the user edits or removes a contact, and when an identity takes over edits that had none.
    static var changedPublisher: AnyPublisher<Void, Never> {
        changed.eraseToAnyPublisher()
    }

    var all: PubkyContactEdits {
        Self.lock.withLock { stored }
    }

    func edits(of owner: String) -> [String: PubkyContactEdit] {
        all[Self.normalized(owner)] ?? [:]
    }

    /// Dates the edit after the one it replaces, also with a clock set back, or that one would win on another device.
    func save(_ profile: PubkyProfileData, of contact: String, by owner: String, now: Date = Date()) {
        update(notify: true) { edits in
            let earlier = edits[Self.normalized(owner)]?[Self.normalized(contact)]?.updatedAt ?? 0
            let updatedAt = max(UInt64(max(now.timeIntervalSince1970, 0) * 1000), earlier == .max ? .max : earlier + 1)
            edits[Self.normalized(owner), default: [:]][Self.normalized(contact)] = PubkyContactEdit(profile: profile, updatedAt: updatedAt)
        }
    }

    func remove(_ contacts: Set<String>, of owner: String) {
        update(notify: true) { edits in
            edits[Self.normalized(owner)] = edits[Self.normalized(owner)]?.filter { !contacts.contains($0.key) }
        }
    }

    func removeAll(of owner: String) {
        update(notify: true) { $0[Self.normalized(owner)] = nil }
    }

    /// Gives `owner` the edits of no known identity for its `contacts`, where it has none of its own. Returns whether there
    /// were any.
    @discardableResult
    func claim(_ contacts: Set<String>, for owner: String) -> Bool {
        update(notify: true) { edits in
            let claimed = (edits[Self.unknownIdentity] ?? [:]).filter { contacts.contains($0.key) }
            guard !claimed.isEmpty else { return }
            edits[Self.normalized(owner), default: [:]].merge(claimed) { own, _ in own }
            edits[Self.unknownIdentity] = edits[Self.unknownIdentity]?.filter { claimed[$0.key] == nil }
        }
    }

    /// Adds a backup's or another device's edits, those of contacts their identity `deleted` left out; `ownIdentity` is the
    /// wallet's own. Returns whether anything changed.
    @discardableResult
    func merge(_ others: PubkyContactEdits, deleted: [String: [String]] = [:], ownIdentity: String? = nil) -> Bool {
        update(notify: false) { $0 = $0.merged(with: others, deleted: deleted, ownIdentity: ownIdentity) }
    }

    /// Moves the edits a version before 3.3 kept to the identity they were kept for. Called at launch, before that one can
    /// sign out.
    func moveOlderEdits() {
        update(notify: false) { edits in
            guard let older = decoded([String: PubkyProfileData].self, Self.olderKey) else { return }
            let owner = defaults.string(forKey: PubkyProfileManager.cachedIdentityKey).map(Self.normalized) ?? Self.unknownIdentity
            edits = edits.merged(with: [owner: older.mapValues { PubkyContactEdit(profile: $0) }])
        }
        defaults.removeObject(forKey: Self.olderKey)
    }

    @discardableResult
    private func update(notify: Bool, _ change: (inout PubkyContactEdits) -> Void) -> Bool {
        let isChanged = Self.lock.withLock {
            let before = stored
            var edits = before
            change(&edits)
            edits = edits.filter { !$0.value.isEmpty }
            guard edits != before, let data = try? JSONEncoder().encode(edits) else { return false }
            defaults.set(data, forKey: Self.key)
            return true
        }
        if isChanged, notify {
            Self.changed.send()
        }
        return isChanged
    }

    private var stored: PubkyContactEdits {
        decoded(PubkyContactEdits.self, Self.key) ?? [:]
    }

    private func decoded<Value: Decodable>(_: Value.Type, _ key: String) -> Value? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    private static func normalized(_ publicKey: String) -> String {
        PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
    }
}

/// The signed-in identity's contacts as last listed, each with the last name and picture seen, or none while its profile was
/// never read, and which of them had an app when last checked. Signing out forgets them.
struct RememberedContacts {
    static let key = "pubkyRememberedContacts"

    private struct Stored: Codable {
        let owner: String
        let names: [String: String?]
        var images: [String: String]?
        let withApp: Set<String>
    }

    func contacts(of owner: String) -> [String: (name: String?, imageUrl: String?, hasApp: Bool)] {
        guard let stored = UserDefaults.standard.data(forKey: Self.key).flatMap({ try? JSONDecoder().decode(Stored.self, from: $0) }),
              PubkyPublicKeyFormat.matches(stored.owner, owner)
        else { return [:] }
        return stored.names.reduce(into: [:]) {
            $0[$1.key] = ($1.value, stored.images?[$1.key], stored.withApp.contains($1.key))
        }
    }

    func save(_ contacts: [PubkyContact], withApp: Set<String>, of owner: String) {
        let names = contacts.map { ($0.publicKey, $0.displayName == $0.profile.truncatedPublicKey ? nil : $0.displayName) }
        let images = contacts.compactMap { contact in contact.profile.imageUrl.map { (contact.publicKey, $0) } }
        let stored = Stored(
            owner: owner, names: Dictionary(names) { first, _ in first }, images: Dictionary(images) { first, _ in first },
            withApp: withApp.intersection(contacts.map(\.publicKey))
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}

/// The contacts bitkit-android keeps for each Pubky Ring identity. This app shows none of them; it keeps them only so its
/// backups don't drop them.
struct RingContacts {
    static let key = "pubkyRingContacts"
    private static let lock = NSLock()
    var defaults: UserDefaults = .standard

    var all: [String: [RingContact]] {
        Self.lock.withLock { stored }
    }

    private var stored: [String: [RingContact]] {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: [RingContact]].self, from: $0) } ?? [:]
    }

    /// Takes over the lists of `others`, a backup's or another device's, and keeps the contacts only this one has, both
    /// without those their identity `deleted`. One that `others` list although they have the deletion themselves,
    /// `deletedThere`, was added back or kept there, and this device only carries the list, so it stays. Returns whether
    /// anything changed.
    @discardableResult
    func merge(
        _ others: [String: [RingContact]], deleted: [String: [String]] = [:], deletedThere: [String: [String]] = [:]
    ) -> Bool {
        Self.lock.withLock {
            let before = stored
            var merged = others
            for (identity, contacts) in others {
                let unseen = Set(deleted[identity] ?? []).subtracting(deletedThere[identity] ?? [])
                merged[identity] = contacts.filter { !unseen.contains($0.publicKey) }
            }
            for (identity, contacts) in before {
                let theirs = Set((others[identity] ?? []).map(\.publicKey)).union(deleted[identity] ?? [])
                merged[identity, default: []] += contacts.filter { !theirs.contains($0.publicKey) }
            }
            merged = merged.filter { !$0.value.isEmpty }
            guard merged != before, let data = try? JSONEncoder().encode(merged) else { return false }
            defaults.set(data, forKey: Self.key)
            return true
        }
    }
}
