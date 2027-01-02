import Foundation

/// A contact's profile as the user edited it, and when, so the later of two devices' edits stays.
struct PubkyContactEdit: Codable, Equatable {
    var profile: PubkyProfileData
    /// In epoch milliseconds; zero for an edit from a version that kept no time.
    var updatedAt: UInt64 = 0
}

extension PubkyContactEdit {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profile = try container.decode(PubkyProfileData.self, forKey: .profile)
        updatedAt = try container.decodeIfPresent(UInt64.self, forKey: .updatedAt) ?? 0
    }
}

/// Each identity's edits by contact, both by normalized pubky; `ContactEdits.unknownIdentity` holds those of none known.
typealias PubkyContactEdits = [String: [String: PubkyContactEdit]]

extension PubkyContactEdits {
    /// Adds the edits of `other`, another device's or a backup's: the later edit of a contact stays, this one's at equal
    /// times. One for a contact without an edit here is left out if its identity `deleted` the contact. One of no known
    /// identity is left out if any but `ownIdentity`, whose edits are known, deleted the contact, and once an identity has
    /// the same edit.
    func merged(with other: Self, deleted: [String: [String]] = [:], ownIdentity: String? = nil) -> Self {
        var merged = self
        for (identity, edits) in other {
            let own = self[identity] ?? [:]
            let gone = identity == ContactEdits.unknownIdentity
                ? deleted.filter { $0.key != ownIdentity }.values.flatMap { $0 } : deleted[identity] ?? []
            let taken = edits.filter { contact, edit in
                own[contact].map { edit.updatedAt > $0.updatedAt } ?? !gone.contains(contact)
            }
            merged[identity] = own.merging(taken) { $1 }
        }
        let known = merged.filter { $0.key != ContactEdits.unknownIdentity }
        merged[ContactEdits.unknownIdentity] = merged[ContactEdits.unknownIdentity]?.filter { contact, edit in
            !known.values.contains { $0[contact]?.profile == edit.profile }
        }
        return merged.filter { !$0.value.isEmpty }
    }
}

/// A Pubky Ring identity's contact as bitkit-android keeps it.
struct RingContact: Codable, Equatable {
    let publicKey: String
    let name: String
}
