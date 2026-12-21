import Foundation

/// A saved contact as the Dispatch allow list holds it: a peer the user keeps.
struct PaykitContactEntry: Equatable, Sendable {
    /// Prefixed Pubky public key (`pubky…`).
    let publicKey: String
    /// The peer also holds a reply grant (it started a conversation the user allowed).
    let hasReplyGrant: Bool
}

/// The contact calls every contacts screen goes through. Membership lives on the Dispatch allow list (kept peers);
/// names and profile overrides stay in the app.
///
/// Mapping from v0.1: saving a contact unblocks it if the deny list holds it, then keeps it, which alone admits its
/// messages (`unblock`, `keepPeer`); removing one drops both admission reasons and blocks it, as v0.1 blocked a removed
/// contact (`removeReply`, `block`, then `removeKeptPeer` last).
protocol PaykitContactsHost: Sendable {
    /// Kept peers, blocked ones left out, in the allow list's order.
    func contacts() async throws -> [PaykitContactEntry]
    /// Every kept peer, blocked ones included: a delete cut short after its block still keeps the peer, so deleting all
    /// contacts finishes it.
    func keptPeers() async throws -> [String]
    /// Prefixed public keys on the deny list.
    func blocked() async throws -> [String]
    func saveContact(publicKey: String) async throws
    /// Saves a contact the user didn't pick, such as a Shop seller. A blocked one stays blocked, and it returns false.
    func saveContactUnlessBlocked(publicKey: String) async throws -> Bool
    func removeContact(publicKey: String) async throws
    func block(publicKey: String) async throws
    func unblock(publicKey: String) async throws
}

extension PaykitContactsHost {
    func keptPeers() async throws -> [String] {
        try await contacts().map(\.publicKey)
    }
}

enum PaykitContactsError: LocalizedError, Equatable {
    /// The Paykit wallet isn't open (flag off, not enrolled yet, or signed out).
    case walletUnavailable
    /// The key isn't a valid Pubky public key.
    case invalidPublicKey

    var errorDescription: String? {
        switch self {
        case .walletUnavailable:
            t("contacts__error_unavailable")
        case .invalidPublicKey:
            t("contacts__add_error_invalid_key")
        }
    }
}
