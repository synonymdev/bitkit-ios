import BitkitCore
import CryptoKit
import Foundation

enum PubkyServiceError: LocalizedError {
    case invalidAuthUrl
    case sessionNotActive
    case authFailed(String)
    case profileNotFound
    /// A write was for an identity that is no longer the signed-in one, so it wrote nothing.
    case identityChanged

    var errorDescription: String? {
        switch self {
        case .invalidAuthUrl:
            return "Failed to generate auth URL"
        case .sessionNotActive:
            return "No active Pubky session"
        case let .authFailed(reason):
            return "Authentication failed: \(reason)"
        case .profileNotFound:
            return "Profile not found"
        case .identityChanged:
            return "The Pubky identity changed"
        }
    }
}

/// A sign-up that is not active yet, tied to the teardown epoch it was made in: a sign-out, forget or wipe since voids it.
/// It carries the key it signed up with: until it activates, nothing has stored that key.
struct PubkyRegisteredIdentity {
    let session: PubkyGrantSession
    let secretKeyHex: String
    let teardownEpoch: Int
}

/// Pubky identity, sessions, auth approval and profiles, all on bitkit-core.
enum PubkyService {
    /// Sets up bitkit-core's Pubky client, once; every Pubky call waits for it, so none runs on a default client that a
    /// later setup would replace.
    static func configureClient() async throws {
        try await PubkySessionService.shared.configureClient()
    }

    /// Rebroadcasts the identity record when one exists. Returns false only when the network reports none.
    static func hasIdentityRecord(publicKey: String) async throws -> Bool {
        try await configureClient()
        return try await BitkitCore.pubkyRepublishIdentity(publicKey: BitkitCore.rawPubkyPublicKey(value: publicKey))
    }

    // MARK: - Ahead of a Sign-Up

    /// Looks up, ahead of its sign-up, whether `publicKey` has a homeserver record. True when it has none, so it has no
    /// profile to read, and a sign-up within the next minute looks less. Nothing is published. The client has to be
    /// configured, so that nothing is waited for between the caller's last check and the look.
    static func prepareSignUp(publicKey: String) async throws -> Bool {
        try await pubkyPrepareGrantSignUp(publicKey: BitkitCore.rawPubkyPublicKey(value: publicKey))
    }

    /// Forgets what `prepareSignUp` found, when its page is left without a sign-up.
    static func discardPreparedSignUp() {
        try? pubkyDiscardPreparedGrantSignUp()
    }

    // MARK: - Session Management

    static func currentPublicKey() async -> String? {
        await PubkySessionService.shared.publicKey
    }

    // MARK: - Auth Approval (Bitkit as authenticator)

    static func parseAuthUrl(_ authUrl: String) throws -> PubkyAuthDetails {
        try BitkitCore.parsePubkyAuthUrl(authUrl: authUrl)
    }

    /// Approve a grant `pubkyauth://` request after bitkit-core checks its capabilities and client ID.
    static func approveAuth(
        authUrl: String,
        expectedCapabilities: String,
        approvedClientID: String,
        secretKeyHex: String,
        republisher: PubkyIdentityRepublisher = .shared
    ) async throws {
        try PubkyAuthRequest.requireExpectedSigner(authUrl: authUrl) { try pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex) }
        try await configureClient()
        try await republisher.republishBeforeApproval(publicKey: pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex))
        try Task.checkCancellation()
        try await BitkitCore.pubkyApproveGrantAuth(
            authUrl: authUrl,
            expectedCapabilities: expectedCapabilities,
            clientId: approvedClientID,
            secretKeyHex: secretKeyHex
        )
    }

    static func approveRingAuth(authUrl: String, secretKeyHex: String, republisher: PubkyIdentityRepublisher = .shared) async throws {
        try await configureClient()
        try await republisher.republishBeforeApproval(publicKey: pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex))
        try Task.checkCancellation()
        try await ServiceQueue.background(.core) {
            try await BitkitCore.approvePubkyAuth(authUrl: authUrl, secretKeyHex: secretKeyHex)
        }
    }

    static func approveSignupAuthorization(
        request: PubkyAuthRequest,
        secretKeyHex: String,
        ordinaryApproval: OrdinaryAuthApproval = { authUrl, capabilities, clientID, secretKeyHex in
            try await approveAuth(
                authUrl: authUrl,
                expectedCapabilities: capabilities,
                approvedClientID: clientID,
                secretKeyHex: secretKeyHex
            )
        },
        ringApproval: (String, String) async throws -> Void = { authUrl, secretKeyHex in
            try await approveRingAuth(authUrl: authUrl, secretKeyHex: secretKeyHex)
        }
    ) async throws {
        guard let authorizationUrl = request.authorizationUrl else { return }
        if request.isGrantSignup {
            try await ordinaryApproval(authorizationUrl, request.capabilities, request.clientID, secretKeyHex)
        } else {
            try await ringApproval(authorizationUrl, secretKeyHex)
        }
    }

    typealias OrdinaryAuthApproval = (String, String, String, String) async throws -> Void

    @MainActor
    static func approveAuthRequest(
        request: PubkyAuthRequest,
        authUrl: String,
        secretKeyHex: String,
        signerPublicKey: (String) throws -> String = { try pubkyPublicKeyFromSecret(secretKeyHex: $0) },
        ordinaryApproval: @escaping OrdinaryAuthApproval = { authUrl, capabilities, clientID, secretKeyHex in
            try await approveAuth(
                authUrl: authUrl,
                expectedCapabilities: capabilities,
                approvedClientID: clientID,
                secretKeyHex: secretKeyHex
            )
        },
        isOwnKeyHeldBack: () -> Bool = { PaykitSessionRefusal.isNotedForOwnPubky() }
    ) async throws {
        guard authUrl == request.rawUrl else { throw PubkyServiceError.invalidAuthUrl }
        try PubkyAuthRequest.requireExpectedSigner(authUrl: authUrl) { try signerPublicKey(secretKeyHex) }
        // A sheet that is open already can outlive the session: while only Ring's approval brings one, the own key signs nothing.
        guard !isOwnKeyHeldBack() else { throw PaykitSessionRefusal.Refused() }
        try await ordinaryApproval(authUrl, request.capabilities, request.clientID, secretKeyHex)
    }

    // MARK: - Key Derivation

    /// The wallet's Pubky identity secret key (hex): the first 32 bytes of the BIP39 seed with an empty passphrase, as
    /// Pubky Ring and Paykit v0.1 derive it. Never `derivePubkySecretKey`, which gives another key.
    static func derivePubkySecretKey(mnemonic: String) throws -> String {
        try BitkitCore.pubkySecretKeyFromMnemonic(mnemonicPhrase: mnemonic)
    }

    /// The `pubky`-prefixed public key of a hex-encoded secret key.
    static func pubkyPublicKeyFromSecret(secretKeyHex: String) throws -> String {
        try BitkitCore.normalizePubkyPublicKey(value: BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex))
    }

    // MARK: - Homeserver Auth

    /// The epoch for a sign-in or sign-up, taken before its key is read, so a sign-out, forget or wipe from then on ends it. Throws
    /// during one.
    static func admitSignIn() async throws -> Int {
        try await PubkySessionService.shared.admit()
    }

    /// Throws once a sign-out, forget or wipe ran since `epoch`, and during one.
    static func checkSignIn(_ epoch: Int) async throws {
        _ = try await PubkySessionService.shared.admit(epoch)
    }

    /// Sign up on a homeserver and make it the active session. Returns the session secret.
    static func signUp(secretKeyHex: String, homeserverZ32: String, signupCode: String? = nil, epoch: Int) async throws -> String {
        let session = try await PubkySessionService.shared.signUp(
            secretKeyHex: secretKeyHex,
            homeserverPublicKey: homeserverZ32,
            signupCode: signupCode,
            epoch: epoch
        )
        return session.sessionSecret
    }

    static func registerIdentity(
        secretKeyHex: String,
        homeserverZ32: String,
        signupCode: String? = nil,
        epoch: Int
    ) async throws -> PubkyRegisteredIdentity {
        try await PubkySessionService.shared.registerIdentity(
            secretKeyHex: secretKeyHex,
            homeserverPublicKey: homeserverZ32,
            signupCode: signupCode,
            epoch: epoch
        )
    }

    static func activateRegisteredIdentity(_ identity: PubkyRegisteredIdentity) async throws {
        try await PubkySessionService.shared.activateRegisteredIdentity(identity)
    }

    /// Sign in with an existing secret key and make it the active session. Returns the session secret.
    static func signIn(secretKeyHex: String, startsPaykitWallet: Bool = true, epoch: Int? = nil) async throws -> String {
        try await PubkySessionService.shared.signIn(
            secretKeyHex: secretKeyHex, startsPaykitWallet: startsPaykitWallet, epoch: epoch
        ).sessionSecret
    }

    /// Signs in again with the stored key, to gain a scope an older session lacks, only while `expectedIdentity` is signed in
    /// and the key is its own.
    static func reauthenticate(expectedIdentity: String) async throws {
        _ = try await PubkySessionService.shared.reauthenticate(expectedIdentity: expectedIdentity)
    }

    // MARK: - File Fetching

    /// Fetch at most `maxBytes` of a public `pubky://` file.
    static func fetchFile(uri: String, maxBytes: UInt64) async throws -> Data {
        try await configureClient()
        guard let data = try await BitkitCore.fetchPubkyFileBounded(uri: uri, maxBytes: maxBytes) else {
            throw PubkyServiceError.profileNotFound
        }
        return data
    }

    static func listPublicDirectoryPage(uri: String, cursor: String?, limit: UInt16) async throws -> [String] {
        try await configureClient()
        return try await BitkitCore.listPubkyDirectoryPage(uri: uri, cursor: cursor, limit: limit)
    }

    /// Whether `publicKey` uses an app connected to Pubky Dispatch, as its public files tell.
    static func hasDispatchApp(publicKey: String) async throws -> Bool {
        try await configureClient()
        let rawKey = try BitkitCore.rawPubkyPublicKey(value: publicKey)
        let document = try await BitkitCore.fetchPubkyFileBounded(
            uri: "pubky://\(rawKey)\(DispatchIdentityDocument.path)", maxBytes: DispatchIdentityDocument.maxBytes
        )
        return try document.map(DispatchIdentityDocument.listsAnApp) ?? false
    }

    // MARK: - Profile

    static func fetchPubkyProfileWithRevision(publicKey: String) async throws -> PubkyProfileSnapshot? {
        try await configureClient()
        let rawKey = try BitkitCore.rawPubkyPublicKey(value: publicKey)
        let sessionSecret = await PubkySessionService.shared.sessionSecret(for: rawKey)
        return try await BitkitCore.fetchPubkyProfileWithRevision(publicKey: rawKey, sessionSecret: sessionSecret)
    }

    /// Bitkit's own profile copy, which Paykit v0.1 wrote and a profile created there before pubky.app may be held in only.
    static let bitkitProfileCopyPath = "/pub/paykit/profile.json"
    private static let bitkitProfileCopyMaxBytes: UInt64 = 256 * 1024

    /// The raw Bitkit profile copy of `publicKey`, or nil when it has none.
    static func fetchBitkitProfileCopy(publicKey: String) async throws -> Data? {
        try await configureClient()
        let rawKey = try BitkitCore.rawPubkyPublicKey(value: publicKey)
        if let sessionSecret = await PubkySessionService.shared.sessionSecret(for: rawKey) {
            return try await BitkitCore.pubkySessionGet(
                sessionSecret: sessionSecret, path: bitkitProfileCopyPath, maxBytes: bitkitProfileCopyMaxBytes
            )
        }
        return try await BitkitCore.fetchPubkyFileBounded(
            uri: "pubky://\(rawKey)\(bitkitProfileCopyPath)", maxBytes: bitkitProfileCopyMaxBytes
        )
    }

    /// Deletes the Bitkit profile copy, if any, only while `expectedIdentity` is signed in.
    static func deleteBitkitProfileCopy(expectedIdentity: String) async throws {
        let sessionSecret = try await PubkySessionService.shared.requireSessionSecret(expectedIdentity: expectedIdentity)
        guard try await BitkitCore.pubkySessionGet(sessionSecret: sessionSecret, path: bitkitProfileCopyPath, maxBytes: bitkitProfileCopyMaxBytes)
            != nil
        else { return }
        try await BitkitCore.pubkySessionDelete(sessionSecret: sessionSecret, path: bitkitProfileCopyPath)
    }

    /// Writes the Bitkit profile copy, only while `expectedIdentity` is signed in, and with `epoch` only for that sign-in.
    static func publishBitkitProfileCopy(_ content: Data, expectedIdentity: String, epoch: Int? = nil) async throws {
        let sessionSecret = try await PubkySessionService.shared.requireSessionSecret(expectedIdentity: expectedIdentity, epoch: epoch)
        try await BitkitCore.pubkySessionPut(sessionSecret: sessionSecret, path: bitkitProfileCopyPath, content: content)
    }

    static func publishPubkyProfile(
        _ update: PubkyProfileUpdate,
        expectedRevision: String?,
        expectedIdentity: String
    ) async throws -> PubkyProfileSnapshot {
        let sessionSecret = try await PubkySessionService.shared.requireSessionSecret(expectedIdentity: expectedIdentity)
        return try await BitkitCore.publishPubkyProfile(sessionSecret: sessionSecret, update: update, expectedRevision: expectedRevision)
    }

    static func deletePubkyProfile(expectedRevision: String, expectedIdentity: String) async throws {
        let sessionSecret = try await PubkySessionService.shared.requireSessionSecret(expectedIdentity: expectedIdentity)
        try await BitkitCore.deletePubkyProfile(sessionSecret: sessionSecret, expectedRevision: expectedRevision)
    }

    static func uploadPubkyAppAvatar(bytes: Data, contentType: String, expectedIdentity: String) async throws -> String {
        let sessionSecret = try await PubkySessionService.shared.requireSessionSecret(expectedIdentity: expectedIdentity)
        return try await BitkitCore.uploadPubkyAppAvatar(sessionSecret: sessionSecret, bytes: bytes, contentType: contentType)
    }

    /// The public keys `publicKey` follows.
    static func getContacts(publicKey: String) async throws -> [String] {
        try await configureClient()
        let rawKey = try BitkitCore.rawPubkyPublicKey(value: publicKey)
        let sessionSecret = await PubkySessionService.shared.sessionSecret(for: rawKey)
        return try await BitkitCore.fetchPubkyFollows(publicKey: rawKey, maxEntries: 10000, sessionSecret: sessionSecret)
    }

    // MARK: - Sign Out

    /// Revokes the grant and forgets the session.
    static func signOut(by deadline: ContinuousClock.Instant = PubkySessionService.signOutDeadline()) async throws {
        try await PubkySessionService.shared.signOut(by: deadline)
    }

    /// Forgets the session on this device without revoking it.
    static func forgetSessionAccess(by deadline: ContinuousClock.Instant = PubkySessionService.signOutDeadline()) async throws {
        try await PubkySessionService.shared.forgetSessionAccess(by: deadline)
    }
}

/// The one Pubky grant session the app holds. It is restored once per launch; later readers use the restored copy.
actor PubkySessionService {
    static let shared = PubkySessionService()

    /// Every Paykit v0.1 session holds this scope, a Ring-approved one included, so a restore asks for it alone; the session
    /// still reports all it holds.
    nonisolated static let restoreCapabilities = "/pub/paykit/:rw"
    /// The identity-signed Noise key authorization, which Bitkit as the identity's own authorizer may publish.
    nonisolated static let authorityCapabilities = "/pub/paykit-authority/v0/current-key.json:rw"
    /// What Paykit v0.2 needs of the identity's own session: the Dispatch paths (Dispatch spec 3.4) and the folders of
    /// Bitkit's roles in Paykit (Paykit spec 3.4), which Pubky Ring grants with the app.
    nonisolated static let dispatchCapabilities = "/pub/pubky-dispatch/v1/:rw,/priv/pubky-dispatch/v1/signer-backup.json:rw,"
        + "/priv/paykit/v1/payer/:rw,/priv/paykit/v1/payee/:rw,/priv/paykit/v1/settlements/:rw"

    /// What the session Pubky Ring granted with its approval of the app `appId` holds in any case: the app's own record (Dispatch
    /// spec 3.4). The user can decline every other folder.
    nonisolated static func recordCapabilities(of appId: Data) -> String {
        "/pub/pubky-dispatch/v1/apps/\(PubkyPublicKeyFormat.zBase32(appId)).json:rw"
    }

    /// Scope for sessions Bitkit creates: the restore scope, the key authorization, the shared pubky.app profile and the
    /// Dispatch paths.
    nonisolated static var sessionCapabilities: String {
        "\(restoreCapabilities),\(authorityCapabilities),\(BitkitCore.pubkyAppProfileSessionCapabilities()),\(dispatchCapabilities)"
    }

    nonisolated static var clientID: String {
        switch Env.network {
        case .bitcoin: "bitkit.to"
        default: "staging.bitkit.to"
        }
    }

    /// The bitkit-core calls the service makes, replaceable in tests.
    struct Backend: Sendable {
        var configureClient: @Sendable () async throws -> Void
        var importSession: @Sendable (_ sessionSecret: String, _ secretKeyHex: String?) async throws -> PubkyGrantSession
        var signIn: @Sendable (_ secretKeyHex: String) async throws -> PubkyGrantSession
        var signUp: @Sendable (_ secretKeyHex: String, _ homeserverPublicKey: String, _ signupCode: String?) async throws -> PubkyGrantSession
        var revoke: @Sendable (_ sessionSecret: String) async throws -> Void
        var startRepublish: @Sendable (_ publicKey: String?) -> Void
        var activateCachedIdentity: @Sendable (_ publicKey: String, _ previousPublicKey: String?) async -> Void
        var startPaykitWallet: @Sendable () async -> Void
        /// Opens the Paykit wallet this phone enrolled before, while the session is still being restored.
        var startEnrolledPaykitWallet: @Sendable () async -> Void = {}
        /// Asks the homeserver for the session Pubky Ring granted with its approval of the app `appId`.
        var askForRingSession: @Sendable (_ session: String, _ appId: Data) async throws -> Void = { session, appId in
            _ = try await BitkitCore.pubkyImportGrantSession(
                sessionSecret: session,
                clientId: PubkySessionService.clientID,
                capabilities: PubkySessionService.recordCapabilities(of: appId),
                secretKeyHex: nil
            )
        }

        /// Keeps that the homeserver ended the session of the app `marker` names, whose pubky Pubky Ring manages, and closes its wallet.
        var keepEndedSession: @Sendable (_ marker: PaykitEnrollmentState) async throws -> Void = {
            try await PaykitWalletService.keepEndedSession(of: $0)
        }

        /// The pubkys Pubky Ring shares, throwing where its records can't be read; a test seam.
        var ringPubkys: @Sendable () throws -> [String] = { try SharedPubkyKeychain.readRingIdentities() }
        /// The key of the identity, nil where there is none. Throws where the own one can't be read; a test seam.
        var readSecretKey: @Sendable () throws -> String? = {
            let own = try Keychain.loadString(key: .pubkySecretKey)
            return PubkyProfileManager.activeSecretKeyHex(loadKeychainString: { _ in own })
        }

        /// Stores the identity's secret key; a test seam.
        var saveSecretKey: @Sendable (Data) throws -> Void = { try Keychain.upsert(key: .pubkySecretKey, data: $0) }
        /// The enrollment marker, as read before a first call with the own key; a test seam.
        var enrollmentStore: @Sendable () -> PaykitEnrollmentStateStore = { KeychainPaykitEnrollmentStateStore() }
        /// Called when a caller joins a client setup already under way rather than starting one; a test seam.
        var joinedClientSetup: @Sendable () -> Void = {}
        /// Called when a sign-in change waits for an earlier one to end; a test seam.
        var queuedSignInChange: @Sendable () -> Void = {}

        static let live = Backend(
            configureClient: {
                var config = BitkitCore.defaultPubkyClientConfig()
                config.localTestnetHost = Env.pubkyLocalTestnetHost
                try await BitkitCore.pubkyConfigureClient(config: config)
            },
            importSession: { sessionSecret, secretKeyHex in
                try await BitkitCore.pubkyImportGrantSession(
                    sessionSecret: sessionSecret,
                    clientId: PubkySessionService.clientID,
                    capabilities: PubkySessionService.restoreCapabilities,
                    secretKeyHex: secretKeyHex
                )
            },
            signIn: { secretKeyHex in
                try await BitkitCore.pubkyGrantSignIn(
                    secretKeyHex: secretKeyHex,
                    clientId: PubkySessionService.clientID,
                    capabilities: PubkySessionService.sessionCapabilities
                )
            },
            signUp: { secretKeyHex, homeserverPublicKey, signupCode in
                try await BitkitCore.pubkyGrantSignUp(
                    secretKeyHex: secretKeyHex,
                    homeserverPublicKey: homeserverPublicKey,
                    signupCode: signupCode,
                    clientId: PubkySessionService.clientID,
                    capabilities: PubkySessionService.sessionCapabilities
                )
            },
            revoke: { try await BitkitCore.pubkyRevokeGrantSession(sessionSecret: $0, clientId: PubkySessionService.clientID) },
            startRepublish: { PubkyIdentityRepublisher.shared.startRepublish(publicKey: $0) },
            activateCachedIdentity: { await PubkyProfileManager.activateCachedIdentity(publicKey: $0, previousPublicKey: $1) },
            startPaykitWallet: { await PubkyProfileManager.startPaykitWallet() },
            startEnrolledPaykitWallet: { await PubkyProfileManager.startEnrolledPaykitWallet() }
        )
    }

    private let backend: Backend
    private(set) var session: PubkyGrantSession?
    /// A digest of the secret of the last session `activate` made current, whatever a teardown did to `session` after. Only a digest,
    /// as the secret has the grant's private key, which a sign-out or wipe leaves no copy of.
    private var lastActivated: SHA256.Digest?
    private var configuring: Task<Void, Error>?
    /// Moves on with every sign-out, forget, wipe and profile teardown. A sign-in change is refused when called during a
    /// teardown, and keeps the value from its call: at its turn and after every await it stops once the value moved on or
    /// a teardown runs, calling no backend and persisting nothing. Activations never void each other: they run one at a
    /// time and the last one wins.
    private var teardownEpoch = 0
    /// The last sign-in change. Restores, sign-ins, sign-ups, activations, sign-outs and forgets run one at a time in call
    /// order, each reading the session the one before left.
    private var signInChanges: Task<Void, Never>?
    /// The restore at launch, which the Paykit wallet doesn't wait for. A later one follows a restore that failed, so the wallet
    /// waits for its answer.
    private var firstRestore: (hasBegun: Bool, isRunning: Bool) = (false, false)
    /// The last restore got no answer, as without a connection, so the next one asks again.
    private var isRestoreDeferred = false
    /// The app, by its reference, whose session `checkRing` asked the homeserver to end after a refusal, in this start of the app or since
    /// that session was accepted, a sign-in or a tap of the user.
    private var askedForEnd: Data?
    private var isWalletWipeRunning = false
    /// Sign-outs, discards and local resets in progress. While one runs nothing signs in, persists a session or opens the
    /// Paykit wallet, so a start that races the teardown cannot bring the identity back.
    private var profileTeardowns = 0

    /// Whether a profile teardown or a wallet wipe runs now; the Paykit wallet opens nothing meanwhile.
    var isTeardownRunning: Bool {
        isProfileTeardownRunning || isWalletWipeRunning
    }

    /// Whether a profile teardown runs now.
    var isProfileTeardownRunning: Bool {
        profileTeardowns > 0
    }

    init(backend: Backend = .live) {
        self.backend = backend
    }

    var publicKey: String? {
        session.flatMap { PubkyPublicKeyFormat.normalized($0.publicKey) }
    }

    /// Sets up the client once. Callers that come while it is being set up wait for that one setup, so a second one
    /// never replaces the client and the sessions restored on it; a failed setup is tried again by the next caller.
    func configureClient() async throws {
        let configuring: Task<Void, Error>
        if let running = self.configuring {
            configuring = running
            backend.joinedClientSetup()
        } else {
            configuring = Task { [backend] in try await backend.configureClient() }
            self.configuring = configuring
        }
        do {
            try await configuring.value
        } catch {
            // Whichever caller sees the failure first clears it, so the next caller sets up again.
            if self.configuring == configuring {
                self.configuring = nil
            }
            throw error
        }
    }

    /// The session secret when `rawPublicKey` is the signed-in identity, for reads of its own files.
    func sessionSecret(for rawPublicKey: String) -> String? {
        guard let session, session.publicKey == rawPublicKey else { return nil }
        return session.sessionSecret
    }

    /// As `sessionSecret(for:)`, for what only a session can do: without one it waits for the sign-in change under way, such as
    /// the restore at launch, while the wallet that asks is open. A close waits for the wallet's calls, and a sign-out or wipe
    /// closes it, so none of them may wait here for a restore without an answer or for themselves.
    func restoredSessionSecret(for rawPublicKey: String, while isWalletOpen: @escaping @Sendable () -> Bool) async -> String? {
        if session == nil, let change = signInChanges {
            _ = await withDeadline(until: {
                while isWalletOpen(), !self.isTeardownRunning {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }) { await change.value }
        }
        return sessionSecret(for: rawPublicKey)
    }

    var isFirstRestoreRunning: Bool {
        firstRestore.isRunning
    }

    /// Whether a session is stored that this launch hasn't opened.
    func isSessionUnopened() -> Bool {
        session == nil && (try? Keychain.loadString(key: .paykitSession))?.isEmpty == false
    }

    /// The current session or, before a restore, the stored one, which stays inactive: for the last calls of an identity
    /// that leaves this phone.
    func currentOrStoredSession() async throws -> PubkyGrantSession? {
        if let session {
            return session
        }
        guard let secret = try Keychain.loadString(key: .paykitSession), !secret.isEmpty else { return nil }
        try await configureClient()
        return try await backend.importSession(secret, PubkyProfileManager.activeSecretKeyHex())
    }

    /// With `epoch`, also throws once a sign-out, forget or wipe ran since it, or while one runs: the session stays until
    /// the wallet stopped, so a write made later than its sign-in asks here, in one step.
    func requireSessionSecret(expectedIdentity: String, epoch: Int? = nil) throws -> String {
        if let epoch {
            try check(epoch)
        }
        guard let session else { throw PubkyServiceError.sessionNotActive }
        guard PubkyPublicKeyFormat.matches(session.publicKey, expectedIdentity) else { throw PubkyServiceError.identityChanged }
        return session.sessionSecret
    }

    /// Restores the stored session, or signs in again with the stored key. Called once per launch, and to try again. `isAsked` on
    /// the user's tap, which asks the homeserver once more whether it ended the session.
    func restorePersistedSession(isAsked: Bool = false) async throws -> PubkyProfileManager.SessionInitializationResult {
        let epoch = try admit()
        return try await oneAtATime {
            try self.check(epoch)
            if isAsked {
                self.askedForEnd = nil
            }
            try await self.configureClient()
            try self.check(epoch)
            self.backend.startRepublish(nil)
            if try PaykitRingRemoval.stands(for: AdoptedPubkyReference.current?.pubky) {
                try self.dropSessionFromBeforeRemoval()
                return .removedByRing(isNew: false)
            }
            // Read inside the change: a session another change activated first is the one stored now, and restores as is.
            let savedSessionSecret = try Keychain.loadString(key: .paykitSession)
            // A saved session restores without the key. Where it doesn't, a key that can't be read isn't taken for none.
            let storedKey = Result { try self.backend.readSecretKey() }
            if case let .failure(error) = storedKey {
                Logger.warn("The Pubky key can't be read: \(error)", context: "PubkySessionService")
            }
            let storedSecretKeyHex = try? storedKey.get()
            self.firstRestore = (true, !self.firstRestore.hasBegun && savedSessionSecret?.isEmpty == false)
            defer { self.firstRestore.isRunning = false }
            if self.firstRestore.isRunning {
                await self.backend.startEnrolledPaykitWallet()
            }
            var refused: (secret: String, error: PubkyError)?
            let result = await PubkyProfileManager.resolveSessionInitialization(
                savedSessionSecret: savedSessionSecret,
                storedSecretKeyHex: storedSecretKeyHex,
                importSession: { secret in
                    do {
                        return try await self.importSession(secret: secret, secretKeyHex: storedSecretKeyHex, epoch: epoch)
                    } catch let error as PubkyError where Self.isUnauthorized(error) {
                        refused = (secret, error)
                        throw error
                    }
                },
                checkRing: {
                    _ = try storedKey.get()
                    try await self.checkRing(epoch: epoch, refused: refused, ownKey: storedSecretKeyHex)
                },
                signInWithSecretKey: { try await self.signInNow(secretKeyHex: $0, epoch: epoch).sessionSecret }
            )
            self.isRestoreDeferred = result == .restorationDeferred
            if isAsked, case .removedByRing = result {
                // The tap goes on in Ring, so there is nothing to tell.
                return .removedByRing(isNew: false)
            }
            return result
        }
    }

    /// Returns the `pubky`-prefixed public key of the imported session.
    private func importSession(secret: String, secretKeyHex: String?, epoch: Int) async throws -> String {
        try check(epoch)
        if let session, session.sessionSecret == secret {
            return try Self.normalizedPublicKey(session.publicKey)
        }
        let restored = try await backend.importSession(secret, secretKeyHex)
        let publicKey = try Self.normalizedPublicKey(restored.publicKey)
        try await activate(restored, epoch: epoch)
        return publicKey
    }

    /// `epoch` is that of `admit()` from before the key was read, so a sign-out, forget or wipe since then ends it too.
    func signUp(secretKeyHex: String, homeserverPublicKey: String, signupCode: String?, epoch: Int? = nil) async throws -> PubkyGrantSession {
        let epoch = try admit(epoch)
        return try await oneAtATime {
            try self.check(epoch)
            try await self.configureClient()
            // A grant issued now could never activate, and nothing would revoke it; a signup code would be spent on it.
            try self.check(epoch)
            try self.takeOverWhatIsKept(for: secretKeyHex)
            let session = try await self.backend.signUp(secretKeyHex, homeserverPublicKey, signupCode)
            try await self.activate(session, epoch: epoch, secretKeyHex: secretKeyHex)
            return session
        }
    }

    /// `epoch` as for `signUp`.
    func registerIdentity(
        secretKeyHex: String,
        homeserverPublicKey: String,
        signupCode: String?,
        epoch: Int? = nil
    ) async throws -> PubkyRegisteredIdentity {
        let epoch = try admit(epoch)
        try await configureClient()
        try check(epoch)
        try takeOverWhatIsKept(for: secretKeyHex)
        let session = try await backend.signUp(secretKeyHex, homeserverPublicKey, signupCode)
        // A teardown during the sign-up voids it before anyone approves anything on it.
        try check(epoch)
        return PubkyRegisteredIdentity(session: session, secretKeyHex: secretKeyHex, teardownEpoch: epoch)
    }

    func activateRegisteredIdentity(_ identity: PubkyRegisteredIdentity) async throws {
        // An identity a teardown voided since it registered is refused here, not after the queue.
        try check(identity.teardownEpoch)
        try await oneAtATime {
            try await self.activate(identity.session, epoch: identity.teardownEpoch, secretKeyHex: identity.secretKeyHex)
        }
    }

    /// `epoch` as for `signUp`.
    func signIn(secretKeyHex: String, startsPaykitWallet: Bool = true, epoch: Int? = nil) async throws -> PubkyGrantSession {
        let epoch = try admit(epoch)
        return try await oneAtATime {
            try self.check(epoch)
            // The user asked for it, so it may ask again whether the session ended.
            self.askedForEnd = nil
            // The first one after Ring's approval can come long after that, as when the one before it failed.
            try await self.checkRing(epoch: epoch)
            return try await self.signInNow(secretKeyHex: secretKeyHex, epoch: epoch, startsPaykitWallet: startsPaykitWallet)
        }
    }

    /// The user's tap to have Bitkit manage its own pubky: the one sign-in with the own key that a refused session of a pubky Ring
    /// manages doesn't keep away. Its new session ends the note of the refusal. A session that serves is kept, and one Ring ended
    /// meanwhile is replaced. One that is only stored, as after a start without a connection, is asked about too, and without an
    /// answer nothing replaces it.
    func signInToManage(secretKeyHex: String) async throws {
        let epoch = try admit()
        try await oneAtATime {
            try self.check(epoch)
            guard AdoptedPubkyReference.current == nil else { throw PubkyServiceError.identityChanged }
            let identity = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
            var ended: String?
            if let session = self.session {
                guard PubkyPublicKeyFormat.matches(session.publicKey, identity) else { throw PubkyServiceError.identityChanged }
                if try !PaykitSessionRefusal.knownRefusal(of: identity), Self.holdsEach(of: Self.dispatchCapabilities, in: session.capabilities) {
                    // Ring may have ended it while Bitkit runs. The tap is the user's own, so the homeserver's answer needs no proof.
                    do {
                        try await self.configureClient()
                        _ = try await self.backend.importSession(session.sessionSecret, nil)
                        try self.check(epoch)
                        return
                    } catch let refusal as PubkyError where Self.isUnauthorized(refusal) {
                        // It is gone, so the own key signs in below.
                    } catch {
                        try self.check(epoch)
                        Logger.warn("Pubky session not checked: \(error)", context: "PubkySessionService")
                        return
                    }
                }
            } else {
                guard PaykitWalletService.heldSecretKeyHex() == secretKeyHex else { throw PubkyServiceError.identityChanged }
                if try !PaykitSessionRefusal.knownRefusal(of: identity), let stored = try Keychain.loadString(key: .paykitSession), !stored.isEmpty {
                    do {
                        try await self.configureClient()
                        let restored = try await self.backend.importSession(stored, secretKeyHex)
                        guard PubkyPublicKeyFormat.matches(restored.publicKey, identity) else { throw PubkyServiceError.identityChanged }
                        try await self.activate(restored, epoch: epoch, startsPaykitWallet: false)
                        if Self.holdsEach(of: Self.dispatchCapabilities, in: restored.capabilities) {
                            return
                        }
                    } catch let refusal as PubkyError where Self.isUnauthorized(refusal) {
                        ended = stored
                    }
                }
            }
            self.askedForEnd = nil
            _ = try await self.signInNow(secretKeyHex: secretKeyHex, epoch: epoch, startsPaykitWallet: false, despiteRefusal: true)
            if let ended {
                await self.revokeReplaced(ended)
                // As in `signInNow`: after a teardown during the revoke, the tap never reports done.
                try self.check(epoch)
            }
        }
    }

    func reauthenticate(
        expectedIdentity: String,
        secretKeyHex: () -> String? = { PubkyProfileManager.activeSecretKeyHex() }
    ) async throws -> PubkyGrantSession {
        guard let secretKeyHex = secretKeyHex(),
              PubkyPublicKeyFormat.matches(try? PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex), expectedIdentity)
        else { throw PubkyServiceError.identityChanged }
        let epoch = try admit()
        return try await oneAtATime {
            try self.check(epoch)
            // Only for the identity current now: another identity's activation while this one waited voids it. A refused session
            // leaves none behind.
            if let session = self.session {
                guard PubkyPublicKeyFormat.matches(session.publicKey, expectedIdentity) else { throw PubkyServiceError.identityChanged }
            } else {
                guard PaykitSessionRefusal.isNoted(for: expectedIdentity) else { throw PubkyServiceError.identityChanged }
            }
            try await self.checkRing(epoch: epoch)
            return try await self.signInNow(secretKeyHex: secretKeyHex, epoch: epoch)
        }
    }

    /// The removal was kept while nobody was signed in, as at a start without a connection, so no sign-out ended the session.
    private func dropSessionFromBeforeRemoval() throws {
        guard let secret = try Keychain.loadString(key: .paykitSession), !secret.isEmpty else { return }
        session = nil
        try Keychain.delete(key: .paykitSession)
        let revoke = backend.revoke
        Task { try? await revoke(secret) }
    }

    /// Whether the session Pubky Ring granted with its approval of the app `appId` still stands. Throws when that isn't known: a refusal
    /// alone proves nothing, as in `checkRing`.
    func isRingSessionStanding(_ session: String, appId: Data) async throws -> Bool {
        try await configureClient()
        do {
            try await backend.askForRingSession(session, appId)
            return true
        } catch let refusal as PubkyError where Self.isUnauthorized(refusal) {
            try await backend.revoke(session)
            return false
        }
    }

    private static func isUnauthorized(_ refusal: PubkyError) -> Bool {
        guard case let .Identity(reason) = refusal else { return false }
        return reason.contains("(HTTP 401)")
    }

    /// Called before Bitkit signs in with a key. With the one Pubky Ring shares that could undo what the user did in Ring. So once Ring
    /// manages the pubky, Bitkit may do it only while the session of the app the marker names still stands, as to gain a scope that one
    /// lacks. Throws `RemovedByRing` once Ring took back Bitkit's access.
    ///
    /// That session is the stored one, as a removal and a new approval take the one before them out of the keychain. While none is
    /// stored, as when Bitkit was closed before it signed in with a new approval, it is the one Ring granted with that.
    /// `refused` is the session the homeserver just refused and its answer, so it isn't asked again.
    private func checkRing(epoch: Int, refused: (secret: String, error: PubkyError)? = nil, ownKey: String? = nil) async throws {
        try check(epoch)
        guard let adopted = AdoptedPubkyReference.current else {
            return try await checkOwnSession(epoch: epoch, refused: refused, ownKey: ownKey)
        }
        guard adopted.sourceApp == SharedPubkyKeychain.ringSourceApp else { return }
        let pubky = adopted.pubky
        guard try !PaykitRingRemoval.stands(for: pubky) else { throw PaykitRingRemoval.RemovedByRing() }
        guard let marker = try KeychainPaykitEnrollmentStateStore().load(), marker.isManagedByRing,
              PubkyPublicKeyFormat.matches(marker.identity, pubky)
        else { return }
        let stored = try Keychain.loadString(key: .paykitSession).flatMap { $0.isEmpty ? nil : $0 }
        if let secret = stored ?? marker.ringSession {
            try await configureClient()
            try check(epoch)
            do {
                if let refused, refused.secret == secret {
                    throw refused.error
                }
                if stored == nil, let appId = marker.appId {
                    try await backend.askForRingSession(secret, appId)
                } else {
                    _ = try await backend.importSession(secret, nil)
                }
                askedForEnd = nil
                try check(epoch)
                // Without its reference, Ring's key would be kept as Bitkit's own.
                guard AdoptedPubkyReference.current?.pubky == pubky else { throw PubkyServiceError.identityChanged }
                return
            } catch let refusal as PubkyError {
                // A phone whose clock is wrong is refused as well, and Core doesn't tell why. Revoking answers it: of a grant that was
                // just refused, it succeeds only when the homeserver says that the grant was revoked or has expired. It isn't a
                // question, though: it would end a good grant that is accepted again by that moment, and the user would have to
                // approve once more in Ring. So it comes only right after the homeserver itself refused this session, and once until that is
                // accepted again, the user taps or the app starts anew. When it fails, nothing is proven: the session stays, and nothing
                // signs in.
                guard Self.isUnauthorized(refusal), askedForEnd != marker.reference else { throw refusal }
                try check(epoch)
                askedForEnd = marker.reference
                try await backend.revoke(secret)
            }
        } else if marker.hasApp {
            // No session proves nothing: Bitkit was closed in the middle of a sign-in or a sign-out. The app goes on as after a sign-out.
            return
        }
        try check(epoch)
        try await backend.keepEndedSession(marker)
        guard try PaykitRingRemoval.stands(for: pubky) else { throw PubkyServiceError.identityChanged }
        try check(epoch)
        session = nil
        try Keychain.delete(key: .paykitSession)
        throw PaykitRingRemoval.RemovedByRing()
    }

    /// The same for a pubky made in Bitkit that Ring manages, which Bitkit signs in by itself for everything else: only a session
    /// the homeserver refused waits for Ring. Throws `Refused` then.
    private func checkOwnSession(epoch: Int, refused: (secret: String, error: PubkyError)?, ownKey: String?) async throws {
        let store = KeychainPaykitEnrollmentStateStore()
        // The key the caller read stands for the whole check: a later read that fails must not end it, as if nothing were refused.
        let storedKeyHex: String?
        do {
            storedKeyHex = try ownKey ?? Keychain.loadString(key: .pubkySecretKey)
        } catch {
            Logger.warn("The own Pubky key can't be read: \(error)", context: "PubkySessionService")
            throw PaykitSessionRefusal.Unread()
        }
        guard let secretKeyHex = storedKeyHex, !secretKeyHex.isEmpty,
              let pubky = try? PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex),
              let known = try await PaykitSessionRefusal.knowledge(of: pubky, store: store, ringPubkys: backend.ringPubkys),
              // Without either Ring manages nothing here, and its records, which may not be readable, aren't asked for.
              known.isSignedElsewhere || known.isSessionRefused
        else { return }
        // One read of Ring's records, the marker and the note decides the whole check: a later one that fails would count as Ring gone.
        let records = Result { try backend.ringPubkys() }
        if await PaykitSessionRefusal.stands(for: pubky, known: known, ringPubkys: { try records.get() }) {
            throw PaykitSessionRefusal.Refused()
        }
        // A read that failed stops the check, as in `stands`: it doesn't say that Ring is gone.
        guard try await PaykitSessionRefusal.isManagedByRing(pubky, known: known, listed: records.get()) else { return }
        try check(epoch)
        guard let secret = try Keychain.loadString(key: .paykitSession), !secret.isEmpty else {
            // Ring approved after a refusal and Bitkit hasn't signed in since. It may have removed that approval again.
            guard let marker = known.marker, marker.isSessionRefused == true, let ringSession = marker.ringSession, let appId = marker.appId,
                  try await !isRingSessionStanding(ringSession, appId: appId)
            else { return }
            try check(epoch)
            try PaykitSessionRefusal.note(of: pubky, store: store)
            throw PaykitSessionRefusal.Refused()
        }
        try await configureClient()
        try check(epoch)
        do {
            if let refused, refused.secret == secret {
                throw refused.error
            }
            _ = try await backend.importSession(secret, nil)
            askedForEnd = nil
            return
        } catch let refusal as PubkyError {
            if case .Transport = refusal {
                throw refusal
            }
            // Any other answer doesn't say that the session ended, so the sign-in goes on.
            guard Self.isUnauthorized(refusal) else { return }
            // As above, only the revoke proves it.
            let asked = known.marker?.reference ?? Data(pubky.utf8)
            guard askedForEnd != asked else { throw refusal }
            try check(epoch)
            askedForEnd = asked
            try await backend.revoke(secret)
        }
        try check(epoch)
        try PaykitSessionRefusal.note(of: pubky, store: store)
        session = nil
        try Keychain.delete(key: .paykitSession)
        throw PaykitSessionRefusal.Refused()
    }

    /// Asks the homeserver about the stored session on the user's tap, and answers whether only Ring's approval brings one now.
    func isSessionRefused() async -> Bool {
        do {
            let epoch = try admit()
            try await oneAtATime {
                try self.check(epoch)
                self.askedForEnd = nil
                try await self.checkRing(epoch: epoch)
            }
            return false
        } catch is PaykitSessionRefusal.Refused {
            return true
        } catch {
            Logger.warn("Pubky session not checked: \(error)", context: "PubkySessionService")
            return false
        }
    }

    /// Voids session work in flight without dropping the session. A sign-out calls it before it stops the Paykit wallet, so a
    /// sign-in already running cannot activate while the wallet shuts down.
    func invalidatePendingWork() {
        voidPendingWork()
    }

    /// Self-enrollment writes the Dispatch paths through the identity's own session. A session restored with the older
    /// scope lacks them, so it is replaced by a fresh sign-in, never kept beside a second one. The Paykit open that calls
    /// this is what starts the wallet, so the sign-in does not start it again.
    func ensureDispatchSession(secretKeyHex: String) async throws {
        let epoch = try admit()
        try await oneAtATime {
            // Checked inside the change, so a restore that ran first is replaced, never left to replace this sign-in.
            try self.check(epoch)
            let identity = try? PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
            if let session = self.session {
                // Only for the identity current now: another identity's activation while this one waited voids it.
                guard PubkyPublicKeyFormat.matches(session.publicKey, identity) else { throw PubkyServiceError.identityChanged }
                if Self.holdsEach(of: Self.dispatchCapabilities, in: session.capabilities) {
                    return
                }
            } else {
                // With no session, only the identity whose key Bitkit reads now, never one with a removed key.
                guard PaykitWalletService.heldSecretKeyHex() == secretKeyHex else { throw PubkyServiceError.identityChanged }
            }
            try await self.checkRing(epoch: epoch)
            _ = try await self.signInNow(secretKeyHex: secretKeyHex, epoch: epoch, startsPaykitWallet: false)
        }
    }

    /// `ensureDispatchSession` for a wallet that opened before its session: throws `CancellationError` while the stored session
    /// couldn't be asked, and when a sign-out or wipe runs, which closes the wallet itself.
    func ensureSessionOfOpenWallet(secretKeyHex: String) async throws {
        let epoch = teardownEpoch
        await signInChanges?.value
        // Signing in now would leave the stored session behind on the homeserver.
        if session == nil, isRestoreDeferred, try Keychain.loadString(key: .paykitSession)?.isEmpty == false {
            throw CancellationError()
        }
        do {
            try await ensureDispatchSession(secretKeyHex: secretKeyHex)
            guard let session, Self.holdsEach(of: Self.dispatchCapabilities, in: session.capabilities) else {
                throw PubkyError.InvalidCapabilities(reason: "The session lacks the Dispatch paths")
            }
        } catch {
            guard epoch == teardownEpoch, !isTeardownRunning else { throw CancellationError() }
            throw error
        }
    }

    private static func holdsEach(of required: String, in capabilities: String) -> Bool {
        let held = Set(capabilities.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        return required.split(separator: ",").allSatisfy { held.contains($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// Starts a profile teardown: work already running is voided, and until `endProfileTeardown` nothing new signs in or
    /// persists a session.
    func beginProfileTeardown() {
        voidPendingWork()
        profileTeardowns += 1
    }

    /// Ends a teardown once its keys, session and local identity state are gone.
    func endProfileTeardown() {
        profileTeardowns = max(profileTeardowns - 1, 0)
    }

    /// The time the server gets in all when an identity leaves this phone, from now.
    nonisolated static func signOutDeadline() -> ContinuousClock.Instant {
        .now.advanced(by: .seconds(5))
    }

    /// Voids the change running now at once, then waits its turn; a change asked before it finds the teardown running and
    /// does nothing. The session ends on this phone whether or not the server ends it by `deadline`.
    func signOut(by deadline: ContinuousClock.Instant = PubkySessionService.signOutDeadline()) async throws {
        try await tearDown(by: deadline) {
            if let session = self.session {
                await self.endOnServer(session, by: deadline)
            }
            try self.forgetSessionAccessNow()
        }
    }

    func forgetSessionAccess(by deadline: ContinuousClock.Instant = PubkySessionService.signOutDeadline()) async throws {
        try await tearDown(by: deadline) { try self.forgetSessionAccessNow() }
    }

    private func endOnServer(_ session: PubkyGrantSession, by deadline: ContinuousClock.Instant) async {
        let revoke = backend.revoke
        let ended: Void? = await withDeadline(deadline) {
            do {
                try await revoke(session.sessionSecret)
            } catch {
                Logger.warn("Pubky session not ended on the server: \(error)", context: "PubkySessionService")
            }
        }
        if ended == nil {
            Logger.warn("Ending the Pubky session on the server timed out", context: "PubkySessionService")
        }
    }

    /// The change running before it is void already, so one the server never answers is not waited for past `deadline`.
    private func tearDown(by deadline: ContinuousClock.Instant, _ body: @escaping () async throws -> Void) async throws {
        voidPendingWork()
        profileTeardowns += 1
        defer { profileTeardowns = max(profileTeardowns - 1, 0) }
        try await oneAtATime(waitingUntil: deadline) {
            self.voidPendingWork()
            try await body()
        }
    }

    private func forgetSessionAccessNow() throws {
        voidPendingWork()
        session = nil
        askedForEnd = nil
        try PubkySessionAccessTeardown.clear { try Keychain.delete(key: $0) }
    }

    /// A wipe begins: nothing signs in or persists a session from now, and the current session stays until the wallet stopped.
    func holdForWalletWipe() {
        voidPendingWork()
        isWalletWipeRunning = true
    }

    /// Drops the session in memory and voids session work that started before; while a wipe runs nothing is persisted.
    func resetForWalletWipe(isWiping: Bool = false) {
        voidPendingWork()
        isWalletWipeRunning = isWiping
        session = nil
        askedForEnd = nil
    }

    /// Runs `change` after every sign-in change asked before it has ended, or at `deadline`.
    private func oneAtATime<T: Sendable>(
        waitingUntil deadline: ContinuousClock.Instant? = nil, _ change: @escaping () async throws -> T
    ) async throws -> T {
        let previous = signInChanges
        if previous != nil {
            backend.queuedSignInChange()
        }
        let step = Task {
            if let deadline {
                _ = await withDeadline(deadline) { await previous?.value }
            } else {
                await previous?.value
            }
            return try await change()
        }
        signInChanges = Task { _ = await step.result }
        return try await step.value
    }

    /// Before every call with a pubky's own key. While Bitkit holds none, so is signed out, it first takes over what this phone
    /// still keeps of that pubky. Throws where that or the key can't be read or saved, so nothing is signed in and it can be tried
    /// again.
    private func takeOverWhatIsKept(for secretKeyHex: String) throws {
        // Not for the key of a linked pubky. A key that can't be read isn't taken for none.
        guard AdoptedPubkyReference.current == nil, try backend.readSecretKey() == nil,
              let pubky = try? PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        else { return }
        let store = backend.enrollmentStore()
        // A sign-out that was cut off after it deleted the key left its refusal, which a completed one forgets.
        try PaykitSessionRefusal.forgetLeftover(of: pubky, store: store)
        try store.noteRingApproved(of: pubky)
    }

    private func signInNow(
        secretKeyHex: String, epoch: Int, startsPaykitWallet: Bool = true, despiteRefusal: Bool = false
    ) async throws -> PubkyGrantSession {
        // A grant issued now could never activate, and nothing would revoke it.
        try check(epoch)
        // Before the first wait, in which a failed Ring sign-in can take its reference back.
        let adopted = AdoptedPubkyReference.current?.pubky
        guard try !PaykitRingRemoval.stands(for: adopted) else { throw PaykitRingRemoval.RemovedByRing() }
        try takeOverWhatIsKept(for: secretKeyHex)
        if adopted == nil, !despiteRefusal,
           try await PaykitSessionRefusal.stands(
               for: try? PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex),
               // By the key at hand, as a second read could fail too.
               storedKey: { secretKeyHex },
               ringPubkys: backend.ringPubkys
           )
        {
            throw PaykitSessionRefusal.Refused()
        }
        try await configureClient()
        try check(epoch)
        let replaced = session
        let session = try await backend.signIn(secretKeyHex)
        do {
            // Without its reference, Ring's key would be kept as Bitkit's own.
            guard AdoptedPubkyReference.current?.pubky == adopted else {
                try? await backend.revoke(session.sessionSecret)
                throw PubkyServiceError.identityChanged
            }
            try await activate(session, epoch: epoch, secretKeyHex: secretKeyHex, startsPaykitWallet: startsPaykitWallet)
        } catch {
            await revoke(replaced, ifReplacedBy: session)
            throw error
        }
        await revoke(replaced, ifReplacedBy: session)
        // A teardown during the revoke owns the state from here; the sign-in never reports done.
        try check(epoch)
        return session
    }

    /// A fresh sign-in of the same identity, a Dispatch scope extension included, leaves no grant it replaced live.
    /// Revokes the grant `newSession` took over once it took its place, also when a teardown cleared the session after. A
    /// sign-in that failed before then leaves the old grant as it was.
    private func revoke(_ replaced: PubkyGrantSession?, ifReplacedBy newSession: PubkyGrantSession) async {
        guard let replaced, lastActivated == Self.digest(of: newSession), replaced.sessionSecret != newSession.sessionSecret,
              PubkyPublicKeyFormat.matches(replaced.publicKey, newSession.publicKey)
        else { return }
        await revokeReplaced(replaced.sessionSecret)
    }

    private func revokeReplaced(_ sessionSecret: String) async {
        do {
            try await backend.revoke(sessionSecret)
        } catch {
            Logger.warn("Failed to revoke the replaced Pubky grant: \(error)", context: "PubkySessionService")
        }
    }

    private static func digest(of session: PubkyGrantSession) -> SHA256.Digest {
        SHA256.hash(data: Data(session.sessionSecret.utf8))
    }

    private func voidPendingWork() {
        teardownEpoch += 1
    }

    /// The epoch a change keeps from its call, or `begun`, the one taken for it before. One called during a teardown is refused at
    /// once, and so is one a teardown ran since.
    func admit(_ begun: Int? = nil) throws -> Int {
        let epoch = begun ?? teardownEpoch
        try check(epoch)
        return epoch
    }

    /// Throws once a teardown ran since `epoch`, or one runs now: a change voided since it was called stops here.
    private func check(_ epoch: Int) throws {
        guard epoch == teardownEpoch, !isTeardownRunning else { throw PubkyServiceError.identityChanged }
    }

    private static func normalizedPublicKey(_ publicKey: String) throws -> String {
        guard let normalized = PubkyPublicKeyFormat.normalized(publicKey) else {
            throw PubkyServiceError.authFailed("Invalid Pubky public key")
        }
        return normalized
    }

    /// Throws `identityChanged` when a sign-out, forget or wipe ran since `epoch`: without persisting anything, or, when it
    /// ran during the hop to the main actor, leaving what was persisted to it.
    private func activate(
        _ newSession: PubkyGrantSession, epoch: Int, secretKeyHex: String? = nil, startsPaykitWallet: Bool = true
    ) async throws {
        try check(epoch)
        let previousPublicKey = publicKey
        let previousSession = try Keychain.load(key: .paykitSession)
        try Keychain.upsert(key: .paykitSession, data: Data(newSession.sessionSecret.utf8))
        if AdoptedPubkyReference.current == nil, let secretKeyHex {
            do {
                try backend.saveSecretKey(Data(secretKeyHex.utf8))
            } catch {
                // A stored session counts as signed in, so one whose key isn't stored must not stay.
                if let previousSession {
                    try Keychain.upsert(key: .paykitSession, data: previousSession)
                } else {
                    try Keychain.delete(key: .paykitSession)
                }
                throw error
            }
        }
        session = newSession
        askedForEnd = nil
        if AdoptedPubkyReference.current == nil {
            PaykitSessionRefusal.forget()
        }
        lastActivated = Self.digest(of: newSession)
        if let publicKey {
            await backend.activateCachedIdentity(publicKey, previousPublicKey)
            // The hop to the main actor lets a sign-out or wipe run; one that did owns the state from here.
            try check(epoch)
        }
        if AdoptedPubkyReference.current != nil {
            SharedPubkyKeychain.removeAllOwn()
        }
        backend.startRepublish(publicKey ?? newSession.publicKey)
        if startsPaykitWallet {
            await backend.startPaykitWallet()
            // A teardown during the start owns the state from here; the sign-in never reports done.
            try check(epoch)
        }
    }
}

enum PubkySessionAccessTeardown {
    static func clear(deleteKeychainValue: (KeychainEntryType) throws -> Void) throws {
        var firstError: Error?
        for key in [KeychainEntryType.paykitSession, .pubkySecretKey] {
            do {
                try deleteKeychainValue(key)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError {
            throw firstError
        }
    }
}
