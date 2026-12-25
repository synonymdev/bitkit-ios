import Foundation
import Paykit
import Security

/// What self-enrollment keeps across a kill: the reference and the three auth values every retry must repeat, and, once
/// installed, the App ID. It lives in the keychain as this-device-only, so it is the marker naming this installation's
/// App ID: a store copied to another device, or restored from a backup, finds no marker there and enrolls anew.
/// `identity` names the Pubky public key it enrolled and `scopes` the scopes it asked for (`WalletScopes.recordKey`); a
/// marker for another identity or other scopes, or one saved before either was recorded, starts a fresh enrollment.
struct PaykitEnrollmentState: Codable, Equatable {
    var reference: Data
    var clientKey: Data
    var authSecret: Data
    var appId: Data?
    var identity: String?
    var scopes: String?
    /// The homeserver session Pubky Ring granted with its approval, for an identity Ring manages, until that signs out.
    var ringSession: String?
    /// Set from a restore out of the wallet backup until the restored app read its feed to the end and signs again.
    var isRestoring: Bool?
    /// The signer ID the wallet's backup had when that restore began, if there is a signer to bring back. The backup's one can
    /// become the ID of a phone that was set up since.
    var restoredSignerId: Data?
    /// The App ID whose approval Pubky Ring took back (`PaykitRingRemoval`), or for a pubky made in Bitkit the one that was removed
    /// before this enrollment (`enrollAnew`).
    var removedAppId: Data?
    /// Set by an enrollment until the new app first read its feed to the end: only then does it know whom the user blocked.
    var awaitsFirstRead: Bool?
    /// Set by an enrollment until Paykit compared the new app once with what the identity's other apps did.
    var awaitsReconciliation: Bool?
    /// The app whose store can't be read any more, until another store has a wallet of the identity (`PaykitUnreadableStore`).
    var replaced: ReplacedApp?
    /// Set once a sign-out, or the app's removal, ended `ringSession`. The app stays the one Ring approved, and writes through the
    /// identity's own session.
    var ringSessionEnded: Bool?
    /// Set once Paykit answered that another installation signs for the identity, until this one does. For a pubky linked from Pubky
    /// Ring that is Ring, or another app it approved.
    var isSignedElsewhere: Bool?
    /// Set instead of `removedAppId` where Pubky Ring took back Bitkit's access to a pubky it had approved no app of Bitkit for.
    var wasRefusedWithoutApp: Bool?

    struct ReplacedApp: Codable, Equatable {
        let reference: Data
        let appId: Data
    }

    /// Whether Pubky Ring approved the app, so Ring signs for its identity.
    var isRingApproved: Bool {
        ringSession != nil || ringSessionEnded == true
    }

    /// Whether Pubky Ring manages the identity, as far as this phone knows, so only its approval lets Bitkit in.
    var isManagedByRing: Bool {
        isRingApproved || isSignedElsewhere == true
    }

    /// Whether there is an app to go on with. One whose store can't be read may come back from the backup.
    var hasApp: Bool {
        appId != nil || replaced != nil
    }

    var isRemoved: Bool {
        appId == nil ? wasRefusedWithoutApp == true : removedAppId == appId
    }

    static func fresh(
        identity: String,
        scopes: String,
        random: (Int) throws -> Data = PaykitEnrollmentState.secureRandom
    ) throws -> Self {
        try Self(
            reference: random(16), clientKey: random(32), authSecret: random(32), appId: nil,
            // One from an app that Ring approved earlier can be without the prefix.
            identity: PubkyPublicKeyFormat.normalized(identity) ?? identity, scopes: scopes
        )
    }

    /// Whether another app came in the place of `old`, or can come only with Pubky Ring's approval.
    func hasReplaced(_ old: ReplacedApp) -> Bool {
        replaced == nil && (appId != old.appId || isRemoved)
    }

    func matches(identity: String, scopes: String) -> Bool {
        PubkyPublicKeyFormat.matches(self.identity, identity) && self.scopes == scopes
    }

    mutating func forgetRingSession() {
        guard ringSession != nil else { return }
        ringSession = nil
        ringSessionEnded = true
    }

    static func secureRandom(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw WalletError.RandomUnavailable }
        return bytes
    }
}

protocol PaykitEnrollmentStateStore {
    func load() throws -> PaykitEnrollmentState?
    func save(_ state: PaykitEnrollmentState) throws
    /// Runs `change`, which loads the marker, checks it and saves it, while nothing else saves one. Else a newer approval that is saved
    /// in between would be lost.
    func changing<T>(_ change: () throws -> T) throws -> T
}

extension PaykitEnrollmentStateStore {
    func changing<T>(_ change: () throws -> T) throws -> T {
        try change()
    }

    /// The app `appId` was removed from its identity, so the next opening enrolls a new one beside it in the store. False when
    /// the marker names another app by now.
    func enrollAnew(insteadOf appId: Data) throws -> Bool {
        try changing {
            guard let state = try load(), state.appId == appId, let identity = state.identity, let scopes = state.scopes else { return false }
            // Its reference would open the removed app again.
            var next = try PaykitEnrollmentState.fresh(identity: identity, scopes: scopes)
            next.removedAppId = appId
            try save(next)
            return true
        }
    }

    /// The app `appId` of `identity`, which is linked from Pubky Ring, was removed. Ring may only share the key, and then another Bitkit
    /// removed it. So the next opening asks Paykit who signs, as after a restore, by `signerId`, the one this wallet signed by last.
    /// False for an app that Ring approved, without a signer ID, and when the marker names another app by now.
    func asksWhoSigns(insteadOf appId: Data, of identity: String, signerId: @autoclosure () throws -> Data?) throws -> Bool {
        try changing {
            guard var state = try load(), state.appId == appId, PubkyPublicKeyFormat.matches(state.identity, identity),
                  !state.isRemoved, !state.isRingApproved, let signerId = try state.restoredSignerId ?? signerId()
            else { return false }
            state.isRestoring = true
            state.restoredSignerId = signerId
            try save(state)
            return true
        }
    }

    /// Pubky Ring signs for the identity, so without a backup nothing but its approval brings the app that is to come in the place of
    /// one whose store can't be read. Until then the marker is that of an app Ring removed. False when no app is to be replaced.
    func waitForRing() throws -> Bool {
        try changing {
            guard var state = try load(), let replaced = state.replaced else { return false }
            state.appId = replaced.appId
            state.removedAppId = replaced.appId
            state.replaced = nil
            try save(state)
            return true
        }
    }

    /// Keeps who signs for the identity, as Paykit answered last.
    func noteSigner(isElsewhere: Bool) throws {
        try changing {
            guard var state = try load(), (state.isSignedElsewhere == true) != isElsewhere else { return }
            state.isSignedElsewhere = isElsewhere ? true : nil
            try save(state)
        }
    }

    /// Forgets the session Pubky Ring granted the app of `identity`, and answers with it.
    func endRingSession(of identity: String?) throws -> String? {
        try changing {
            guard var state = try load(), PubkyPublicKeyFormat.matches(state.identity, identity), let session = state.ringSession
            else { return nil }
            state.forgetRingSession()
            try save(state)
            return session
        }
    }

    /// Paykit compared the new app with what the identity's other apps did.
    func wasReconciled() throws {
        try changing {
            guard var state = try load(), state.awaitsReconciliation == true else { return }
            state.awaitsReconciliation = nil
            try save(state)
        }
    }

    /// The app read its feed to the end.
    func feedWasRead() throws {
        try changing {
            guard var state = try load(), state.awaitsFirstRead == true else { return }
            state.awaitsFirstRead = nil
            try save(state)
        }
    }
}

struct KeychainPaykitEnrollmentStateStore: PaykitEnrollmentStateStore {
    /// One for all, as there is one marker. Recursive, as one change can be part of another.
    private static let lock = NSRecursiveLock()

    func load() throws -> PaykitEnrollmentState? {
        try Keychain.load(key: .paykitEnrollment).map { try JSONDecoder().decode(PaykitEnrollmentState.self, from: $0) }
    }

    func save(_ state: PaykitEnrollmentState) throws {
        try Self.lock.withLock { try Keychain.upsert(key: .paykitEnrollment, data: JSONEncoder().encode(state)) }
    }

    func changing<T>(_ change: () throws -> T) throws -> T {
        try Self.lock.withLock(change)
    }
}
