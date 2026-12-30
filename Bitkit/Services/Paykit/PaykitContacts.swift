import Foundation

/// A saved contact as the Dispatch allow list holds it: a peer the user keeps.
struct PaykitContactEntry: Equatable, Sendable {
    /// Prefixed Pubky public key (`pubky…`).
    let publicKey: String
    /// The peer also holds a reply grant, which sending it a message adds.
    let hasReplyGrant: Bool
}

/// The contact calls every contacts screen goes through. Membership lives on the Dispatch allow list (kept peers);
/// names and profile overrides stay in the app.
///
/// Saving a contact keeps it, which alone admits its messages, then unblocks it if the deny list holds it (`keepPeer`,
/// `unblock`). Removing one drops both admission reasons (`removeReply`, then `removeKeptPeer`), so it can send nothing new.
protocol PaykitContactsHost: Sendable {
    /// Kept peers, blocked ones left out, in the allow list's order.
    func contacts() async throws -> [PaykitContactEntry]
    /// Waits for a running block the user didn't pick, or that could block the contact right after. Throws once
    /// `isStillCurrent` no longer holds for the wallet it would save to.
    func saveContact(publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool) async throws
    /// Saves a contact the user didn't pick, such as a Shop seller. A blocked one stays blocked and one the user deleted stays
    /// away, and it returns false. Throws once `isStillCurrent` no longer holds for the wallet it would save to.
    func saveContactUnlessBlocked(
        publicKey: String, isDeleted: @escaping @Sendable () -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> Bool
    /// Waits for a running save the user didn't pick, or it could find nothing to remove yet. Throws once `isStillCurrent` no
    /// longer holds for the wallet it would remove from. `willRemove` runs right before the step that removes the contact, which
    /// it stops by throwing. Until then they surely stay one.
    func removeContact(
        publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool, willRemove: @escaping @Sendable () async throws -> Void
    ) async throws
    /// Called before many contacts are saved one after the other, to hold their payment lists back until `endSavingMany`.
    func beginSavingMany() async -> UUID
    /// Once the last save ended. `notContacts` were saved and aren't contacts any more, or that can't be told.
    func endSavingMany(_ hold: UUID, leaving notContacts: [String]) async
    /// Who is a contact or blocked, read once for a run that saves many. Nil where each save reads that for itself.
    func keptOrBlocked() async throws -> Set<String>?
    /// As `saveContact`, of one who wasn't in `keptOrBlocked` when the run read it, without another read of the list.
    func saveNewContact(publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool) async throws
    /// `saveContact` of many at once. Those in `new` weren't in `keptOrBlocked`. Answers with why each that wasn't saved failed;
    /// one holds up no other, and what refuses all is every one's failure.
    func saveContacts(publicKeys: [String], new: Set<String>, isStillCurrent: @escaping @Sendable () async -> Bool) async -> [String: Error]
    /// `removeContact` of many at once. Answers with why each that wasn't removed failed; one holds up no other.
    func removeContacts(
        publicKeys: [String], isStillCurrent: @escaping @Sendable () async -> Bool,
        willRemove: @escaping @Sendable (String) async throws -> Void
    ) async -> [String: Error]
}

extension PaykitContactsHost {
    func beginSavingMany() async -> UUID {
        UUID()
    }

    func endSavingMany(_: UUID, leaving _: [String]) async {}

    func keptOrBlocked() async throws -> Set<String>? {
        nil
    }

    func saveNewContact(publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool) async throws {
        try await saveContact(publicKey: publicKey, isStillCurrent: isStillCurrent)
    }

    func saveContacts(publicKeys: [String], new: Set<String>, isStillCurrent: @escaping @Sendable () async -> Bool) async -> [String: Error] {
        await saveEach(publicKeys, new: new, isStillCurrent: isStillCurrent)
    }

    /// One after the other, for a host without a call for many.
    func saveEach(_ publicKeys: [String], new: Set<String>, isStillCurrent: @escaping @Sendable () async -> Bool) async -> [String: Error] {
        var failures: [String: Error] = [:]
        for (index, publicKey) in publicKeys.enumerated() {
            do {
                try Task.checkCancellation()
                guard await isStillCurrent() else { throw PubkyServiceError.identityChanged }
                if new.contains(publicKey) {
                    try await saveNewContact(publicKey: publicKey, isStillCurrent: isStillCurrent)
                } else {
                    try await saveContact(publicKey: publicKey, isStillCurrent: isStillCurrent)
                }
            } catch {
                failures[publicKey] = error
                guard ContactsManager.endsImport(error) else { continue }
                for later in publicKeys.dropFirst(index + 1) {
                    failures[later] = error
                }
                break
            }
        }
        return failures
    }

    /// One after the other, for a host without a call for many.
    func removeContacts(
        publicKeys: [String], isStillCurrent: @escaping @Sendable () async -> Bool,
        willRemove: @escaping @Sendable (String) async throws -> Void
    ) async -> [String: Error] {
        var failures: [String: Error] = [:]
        for publicKey in publicKeys {
            do {
                try Task.checkCancellation()
                guard await isStillCurrent() else { throw CancellationError() }
                try await removeContact(publicKey: publicKey, isStillCurrent: isStillCurrent) { try await willRemove(publicKey) }
            } catch {
                failures[publicKey] = error
            }
        }
        return failures
    }
}

enum PaykitContactsError: LocalizedError, Equatable {
    /// The Paykit wallet isn't open (flag off, not enrolled yet, or signed out).
    case walletUnavailable
    /// The key isn't a valid Pubky public key.
    case invalidPublicKey
    /// A subscription still runs with this contact, paid by either side; `endsAt` is nil unless every one has an end.
    case activeSubscription(endsAt: Date?)
    /// Subscriptions still run that deleting the profile would end, which the user wasn't told.
    case subscriptionsToEnd
    /// A change of a contact has no answer yet, or Paykit still has to send it, so it may go through later.
    case unconfirmed

    /// Refuses while a subscription still runs, given the end of each one.
    static func requireNoActiveSubscription(_ ends: [Date?]) throws {
        guard !ends.isEmpty else { return }
        throw activeSubscription(endsAt: ends.contains(nil) ? nil : ends.compactMap(\.self).max())
    }

    var errorDescription: String? {
        switch self {
        case .walletUnavailable:
            t("contacts__error_unavailable")
        case .invalidPublicKey:
            t("contacts__add_error_invalid_key")
        case .activeSubscription:
            t("contacts__delete_active_subscription")
        case .subscriptionsToEnd:
            t("profile__delete_active_subscription")
        case .unconfirmed:
            t("subscriptions__unanswered_description")
        }
    }
}

/// A call for many got another number of answers than it had asks, so none of them counts, like a lost answer.
struct PaykitAnswersMiscounted: Error {}
