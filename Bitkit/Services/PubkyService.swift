import BitkitCore
import Combine
import Foundation
import Paykit

enum PubkyServiceError: LocalizedError {
    case invalidAuthUrl
    case sessionNotActive
    case authFailed(String)
    case profileNotFound
    case activeSubscription(endsAt: Date?)
    case withdrawalFailed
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
        case .activeSubscription:
            return "Contact has an active subscription"
        case .withdrawalFailed:
            return "Failed to withdraw the private payment list from the contact"
        case .identityChanged:
            return "The Pubky identity changed"
        }
    }
}

struct PubkyRegisteredIdentity {
    let result: PubkySessionBootstrapResult
    let walletGeneration: Int
    let profileGeneration: ProfileOperationAdmission.Generation
}

/// Which public read slots a read may use. Background work that reads for many contacts at once is `bulk`, so it can
/// never take every read slot from reads for what the user is looking at, and a freed read slot goes to those reads
/// first. Reads the user is waiting on are `interactive` even when there are many of them, such as the follow lookups
/// that prepare a contact import.
enum PaykitPublicReadPriority {
    case interactive
    case bulk
}

/// Service layer for Pubky sessions, profiles, contacts, and Paykit SDK workflows.
enum PubkyService {
    static func initialize() async throws {
        try await PaykitSdkService.shared.initialize()
    }

    static func republishIdentityIfNeeded(publicKey: String? = nil) async {
        await PaykitSdkService.shared.republishIdentityIfNeeded(publicKey: publicKey)
    }

    static func hasIdentityRecord(publicKey: String) async throws -> Bool {
        try await PaykitSdkService.shared.hasIdentityRecord(publicKey: publicKey)
    }

    // MARK: - Session Management

    /// Import a session secret into paykit and return the public key.
    static func importSession(secret: String) async throws -> String {
        let result = try await PaykitSdkService.shared.importSession(secret: secret)
        return result.publicKey
    }

    static func currentPublicKey() async -> String? {
        try? await PaykitSdkService.shared.currentPublicKey()
    }

    static func currentPublicKey(priority: PaykitSdkOperationLock.Priority) async throws -> String? {
        do {
            return try await PaykitSdkService.shared.currentPublicKey(priority: priority)
        } catch PaykitPaymentRequestError.operationInProgress {
            throw PaykitPaymentRequestError.operationInProgress
        } catch {
            return nil
        }
    }

    // MARK: - Auth Approval (Bitkit as authenticator)

    /// Parse a pubkyauth:// URL to extract details for UI display.
    static func parseAuthUrl(_ authUrl: String) throws -> Paykit.PubkyAuthDetails {
        try Paykit.parsePubkyAuthUrl(authUrl: authUrl)
    }

    /// Approve a pubkyauth:// request using the local secret key.
    static func approveAuth(
        authUrl: String,
        expectedCapabilities: String,
        approvedClientID: String,
        secretKeyHex: String,
        sdkService: PaykitSdkService = .shared
    ) async throws {
        try PubkyAuthRequest.requireExpectedSigner(authUrl: authUrl) { try pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex) }
        return try await sdkService.profileAdmission.withOperation {
            try await sdkService.republishIdentityBeforeApproval(publicKey: pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex))
            try Task.checkCancellation()
            try await sdkService.approveAuth(
                authUrl: authUrl,
                expectedCapabilities: expectedCapabilities,
                approvedClientID: approvedClientID,
                secretKeyHex: secretKeyHex
            )
        }
    }

    static func approveRingAuth(authUrl: String, secretKeyHex: String, sdkService: PaykitSdkService = .shared) async throws {
        return try await sdkService.profileAdmission.withOperation {
            try await sdkService.republishIdentityBeforeApproval(publicKey: pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex))
            try Task.checkCancellation()
            let scope = try sdkService.profileAdmission.capture()
            defer { sdkService.profileAdmission.release(scope) }
            try await ServiceQueue.background(.core) {
                try await sdkService.profileAdmission.withScope(scope) {
                    try await BitkitCore.approvePubkyAuth(authUrl: authUrl, secretKeyHex: secretKeyHex)
                }
            }
        }
    }

    static func approveAuthWithCompanionClaim(
        authUrl: String,
        approvedClientID: String,
        claim: PubkyAuthClaim,
        accountPayload: Data?,
        secretKeyHex: String,
        sdkService: PaykitSdkService = .shared
    ) async throws {
        try PubkyAuthRequest.requireExpectedSigner(authUrl: authUrl) { try pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex) }
        return try await sdkService.profileAdmission.withOperation {
            try await sdkService.republishIdentityBeforeApproval(publicKey: pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex))
            try Task.checkCancellation()
            let paykitKey = claim.includesPaykitAccess
                ? try await sdkService.paykitKeyForAuthorization(secretKeyHex: secretKeyHex)
                : nil
            let payload = try claim.encode(accountPayload: accountPayload, paykitKey: paykitKey)
            try await sdkService.approveAuthWithCompanionClaim(
                authUrl: authUrl,
                expectedCapabilities: PubkyAuthClaim.requiredCapabilities,
                approvedClientID: approvedClientID,
                secretKeyHex: secretKeyHex,
                claim: Paykit.PubkyAuthCompanionClaim(
                    queryParameter: PubkyAuthClaim.queryParameter,
                    claimType: claim.rawValue,
                    unsignedPayload: payload
                )
            )
        }
    }

    static func didDeliverCompanionClaim(error: Error) -> Bool {
        guard let approvalError = error as? Paykit.PubkyAuthCompanionClaimApprovalError else { return false }
        // Paykit documents AuthorizationFailure as the post-delivery case; unknown errors do not imply delivery.
        if case .AuthorizationFailure = approvalError {
            return true
        }
        return false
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
    typealias CompanionAuthApproval = (String, String, PubkyAuthClaim, Data?, String) async throws -> Void

    @MainActor
    static func approveAuthRequest(
        request: PubkyAuthRequest,
        authUrl: String,
        accountName: String,
        reusedAccountId: UUID? = nil,
        secretKeyHex: String,
        accountManager: WatchOnlyAccountManager? = nil,
        approvedUsdtAddress: String? = nil,
        usdtEndpoint: (() async throws -> PublicPaykitService.Endpoint)? = nil,
        isUsdtEnabled: () -> Bool = { Env.isUsdtEnabled && UsdtPreference.isEnabled() },
        signerPublicKey: (String) throws -> String = { try pubkyPublicKeyFromSecret(secretKeyHex: $0) },
        ordinaryApproval: @escaping OrdinaryAuthApproval = { authUrl, capabilities, clientID, secretKeyHex in
            try await approveAuth(
                authUrl: authUrl,
                expectedCapabilities: capabilities,
                approvedClientID: clientID,
                secretKeyHex: secretKeyHex
            )
        },
        companionApproval: @escaping CompanionAuthApproval = { authUrl, clientID, claim, accountPayload, secretKeyHex in
            try await approveAuthWithCompanionClaim(
                authUrl: authUrl,
                approvedClientID: clientID,
                claim: claim,
                accountPayload: accountPayload,
                secretKeyHex: secretKeyHex
            )
        }
    ) async throws {
        guard authUrl == request.rawUrl else { throw PubkyServiceError.invalidAuthUrl }
        try PubkyAuthRequest.requireExpectedSigner(authUrl: authUrl) { try signerPublicKey(secretKeyHex) }
        if request.bitkitClaim?.requiresUsdtAddress == true, !isUsdtEnabled() {
            throw PubkyAuthRequestError.invalidPaymentDetails
        }
        let endpoint: PublicPaykitService.Endpoint?
        if request.bitkitClaim?.sharesUsdt == true, isUsdtEnabled(), let approvedUsdtAddress {
            guard let usdtEndpoint else { throw PubkyAuthRequestError.invalidPaymentDetails }
            endpoint = try await usdtEndpoint()
            guard endpoint?.value == approvedUsdtAddress else { throw PubkyAuthRequestError.invalidPaymentDetails }
        } else {
            endpoint = nil
        }
        func approvedEndpoint() throws -> PublicPaykitService.Endpoint? {
            let currentEndpoint = isUsdtEnabled() ? endpoint : nil
            if request.bitkitClaim?.requiresUsdtAddress == true, currentEndpoint == nil {
                throw PubkyAuthRequestError.invalidPaymentDetails
            }
            return currentEndpoint
        }
        if let claim = request.bitkitClaim, claim.includesWatchOnlyAccount {
            let accountManager = accountManager ?? .shared
            // An unfinished setup for this request is resumed; otherwise a chosen active account only needs tracking on.
            if let reusedAccountId, !accountManager.hasIncompleteSetup(authUrl: authUrl) {
                let authorizationAttempt = try accountManager.acquireSetupAuthorizationAttempt(id: reusedAccountId)
                defer { accountManager.finishSetupAuthorizationAttempt(authorizationAttempt) }
                let account = try await accountManager.reusableAccount(id: reusedAccountId)
                let payload = try claim.unsignedPayload(account: account, usdtEndpoint: approvedEndpoint())
                // The server can hold the claim as soon as it is sent, so the account is tracked before delivery and
                // stays tracked whatever the outcome.
                try await accountManager.trackReusedAccount(id: account.id)
                try await companionApproval(authUrl, request.clientID, claim, payload, secretKeyHex)
                return
            }
            let preparedClaim = try await accountManager.prepareUnsignedClaim(
                authUrl: authUrl, name: accountName
            )
            let authorizationAttempt = try accountManager.acquireSetupAuthorizationAttempt(id: preparedClaim.0.id)
            defer { accountManager.finishSetupAuthorizationAttempt(authorizationAttempt) }

            do {
                try await accountManager.beginSetupAuthorization(attempt: authorizationAttempt)
            } catch {
                await cancelIncompleteAuthorization(
                    accountManager: accountManager,
                    authorizationAttempt: authorizationAttempt
                )
                throw error
            }

            do {
                let payload = try claim.unsignedPayload(account: preparedClaim.0, usdtEndpoint: approvedEndpoint())
                try await companionApproval(authUrl, request.clientID, claim, payload, secretKeyHex)
            } catch {
                if !didDeliverCompanionClaim(error: error) {
                    await cancelIncompleteAuthorization(
                        accountManager: accountManager,
                        authorizationAttempt: authorizationAttempt
                    )
                }
                throw error
            }

            try await accountManager.markSetupActive(attempt: authorizationAttempt)
        } else if let claim = request.bitkitClaim {
            let payload = try claim.unsignedPayload(account: nil, usdtEndpoint: approvedEndpoint())
            try await companionApproval(authUrl, request.clientID, claim, payload, secretKeyHex)
        } else {
            try await ordinaryApproval(authUrl, request.capabilities, request.clientID, secretKeyHex)
        }
    }

    @MainActor
    private static func cancelIncompleteAuthorization(
        accountManager: WatchOnlyAccountManager,
        authorizationAttempt: WatchOnlyAccountAuthorizationAttempt
    ) async {
        do {
            try await accountManager.cancelSetupAuthorization(attempt: authorizationAttempt)
        } catch {
            Logger.error("Failed to unload incomplete watch-only account: \(error)", context: "PubkyService")
        }
    }

    // MARK: - Key Derivation

    /// Derive an Ed25519 secret key from a BIP39 mnemonic. Returns hex-encoded 32-byte key.
    static func derivePubkySecretKey(mnemonic: String) throws -> String {
        let secretKey = try Paykit.pubkySecretKeyFromBip39Mnemonic(mnemonicPhrase: mnemonic)
        return PaykitSdkService.secretKeyHex(from: secretKey)
    }

    /// Derive the z32-encoded public key from a hex-encoded secret key.
    static func pubkyPublicKeyFromSecret(secretKeyHex: String) throws -> String {
        try Paykit.pubkyPublicKeyFromSecret(localSecretKey: PaykitSdkService.localSecretKey(fromHex: secretKeyHex))
    }

    // MARK: - Homeserver Auth

    /// Sign up on a homeserver. Returns session secret for persistence.
    static func signUp(secretKeyHex: String, homeserverZ32: String, signupCode: String? = nil) async throws -> String {
        let result = try await PaykitSdkService.shared.signUp(
            secretKeyHex: secretKeyHex,
            homeserverPublicKey: homeserverZ32,
            signupCode: signupCode
        )
        return result.sessionAccess.exportSessionSecret()
    }

    static func registerIdentity(
        secretKeyHex: String,
        homeserverZ32: String,
        signupCode: String? = nil
    ) async throws -> PubkyRegisteredIdentity {
        try await PaykitSdkService.shared.registerIdentity(
            secretKeyHex: secretKeyHex,
            homeserverPublicKey: homeserverZ32,
            signupCode: signupCode
        )
    }

    static func activateRegisteredIdentity(_ identity: PubkyRegisteredIdentity) async throws {
        try await PaykitSdkService.shared.activateRegisteredIdentity(identity)
    }

    /// Sign in with an existing secret key. Returns new session secret.
    static func signIn(secretKeyHex: String) async throws -> String {
        let result = try await PaykitSdkService.shared.signIn(secretKeyHex: secretKeyHex)
        return result.sessionAccess.exportSessionSecret()
    }

    /// Signs in again with the stored key, to gain a scope an older session lacks, only while `expectedIdentity` is signed in
    /// and the key is its own. See `PaykitSdkService.reauthenticate(expectedIdentity:)`.
    static func reauthenticate(expectedIdentity: String) async throws {
        _ = try await PaykitSdkService.shared.reauthenticate(expectedIdentity: expectedIdentity)
    }

    // MARK: - File Fetching

    /// Fetch raw bytes from a `pubky://` URI via PKDNS resolution.
    static func fetchFile(uri: String, maxBytes: UInt64) async throws -> Data {
        try await PaykitSdkService.shared.fetchFile(uri: uri, maxBytes: maxBytes)
    }

    static func listPublicDirectoryPage(uri: String, cursor: String?, limit: UInt16) async throws -> [String] {
        try await PaykitSdkService.shared.listPublicDirectoryPage(uri: uri, cursor: cursor, limit: limit)
    }

    static func fetchPublicFile(uri: String, maxBytes: UInt64) async throws -> Data {
        try await PaykitSdkService.shared.fetchPublicFile(uri: uri, maxBytes: maxBytes)
    }

    static func importShopContacts(
        publicKeys: [String],
        expectedIdentity: String,
        isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> Bool {
        try await PaykitSdkService.shared.importShopContacts(
            publicKeys: publicKeys, expectedIdentity: expectedIdentity, isStillCurrent: isStillCurrent
        )
    }

    // MARK: - Profile

    static func publishPaykitProfile(_ profile: Paykit.PaykitProfile, expectedIdentity: String? = nil) async throws {
        _ = try await PaykitSdkService.shared.publishPaykitProfile(profile, expectedIdentity: expectedIdentity)
    }

    static func uploadProfileAvatar(bytes: Data, contentType: String, expectedIdentity: String? = nil) async throws -> String {
        try await PaykitSdkService.shared.uploadAvatar(bytes: bytes, contentType: contentType, expectedIdentity: expectedIdentity)
    }

    static func requireNoActiveSubscriptions(expectedIdentity: String) async throws {
        try await PaykitSdkService.shared.requireNoActiveSubscriptions(expectedIdentity: expectedIdentity)
    }

    static func deletePaykitProfile(expectedIdentity: String? = nil) async throws {
        try await PaykitSdkService.shared.deletePaykitProfile(expectedIdentity: expectedIdentity)
    }

    static func fetchPubkyProfileWithRevision(publicKey: String) async throws -> Paykit.PubkyProfileSnapshot? {
        try await PaykitSdkService.shared.fetchPubkyProfileWithRevision(publicKey: publicKey)
    }

    static func fetchPaykitProfile(publicKey: String) async throws -> Paykit.PaykitProfileRecord? {
        try await PaykitSdkService.shared.fetchPaykitProfile(publicKey: publicKey)
    }

    static func publishPubkyProfile(
        _ update: Paykit.PubkyProfileUpdate,
        expectedRevision: String?,
        expectedIdentity: String
    ) async throws -> Paykit.PubkyProfileSnapshot {
        try await PaykitSdkService.shared.publishPubkyProfile(
            update,
            expectedRevision: expectedRevision,
            expectedIdentity: expectedIdentity
        )
    }

    static func deletePubkyProfile(expectedRevision: String, expectedIdentity: String) async throws {
        try await PaykitSdkService.shared.deletePubkyProfile(expectedRevision: expectedRevision, expectedIdentity: expectedIdentity)
    }

    static func uploadPubkyAppAvatar(bytes: Data, contentType: String, expectedIdentity: String) async throws -> String {
        try await PaykitSdkService.shared.uploadPubkyAppAvatar(
            bytes: bytes,
            contentType: contentType,
            expectedIdentity: expectedIdentity
        )
    }

    // MARK: - Contacts

    static func getContacts(publicKey: String) async throws -> [String] {
        try await PaykitSdkService.shared.fetchPubkyFollows(publicKey: publicKey)
    }

    static func contactRecords() async throws -> [Paykit.ContactRecord] {
        try await PaykitSdkService.shared.contactRecords()
    }

    static func observedContactRecords(expectedIdentity: String) async throws -> [Paykit.ContactRecord] {
        try await PaykitSdkService.shared.observeState(priority: .background, expectedIdentity: expectedIdentity).contacts
    }

    static func saveContact(publicKey: String, label: String?,
                            restorePrivateConnection: Bool = false, expectedIdentity: String? = nil) async throws -> Paykit.ContactRecord
    {
        try await PaykitSdkService.shared.saveContact(
            publicKey: publicKey,
            label: label,
            restorePrivateConnection: restorePrivateConnection,
            expectedIdentity: expectedIdentity
        )
    }

    static func saveContacts(updates: [Paykit.ContactUpdate], expectedIdentity: String? = nil) async throws -> [Paykit.ContactRecord] {
        try await PaykitSdkService.shared.saveContacts(updates: updates, expectedIdentity: expectedIdentity)
    }

    static func removeContact(publicKey: String) async throws -> Paykit.ContactRecord? {
        try await PrivatePaykitService.shared.withQueuedPrivatePaymentList(publicKey: publicKey) {
            try await PaykitSdkService.shared.removeContact(publicKey: publicKey, hasQueuedPrivateList: $0)
        }
    }

    static func removeContactsForProfile(publicKeys: [String]) async throws -> [Paykit.ContactRecord] {
        try await PaykitSdkService.shared.removeContactsForProfile(publicKeys: publicKeys)
    }

    static func removeContacts(publicKeys: [String]) async throws -> [Paykit.ContactRecord] {
        try await PaykitSdkService.shared.removeContacts(publicKeys: publicKeys)
    }

    static func resolveContactProfile(
        publicKey: String,
        allowPubkyProfileFallback: Bool,
        priority: PaykitPublicReadPriority = .interactive
    ) async throws -> Paykit.ProfileResolution? {
        try await PaykitSdkService.shared.resolveContactProfile(
            publicKey: publicKey,
            allowPubkyProfileFallback: allowPubkyProfileFallback,
            priority: priority
        )
    }

    // MARK: - Sign Out

    static func signOut() async throws {
        try await PaykitSdkService.shared.signOut()
    }

    static func forgetSessionAccess() async throws {
        try await PaykitSdkService.shared.forgetSessionAccess()
    }
}

// MARK: - Paykit SDK Runtime

actor PaykitSdkService {
    typealias BootstrapFactory = (String, Paykit.PubkyClientConfig) throws -> PubkySessionBootstrap

    private enum OperationDeferral: Error {
        case paymentActive
    }

    struct BackupStateSnapshot {
        let stateRevision: String
        let backupRevision: String
    }

    struct BackupExport {
        let state: String
        let version: UInt64
    }

    struct BackupIdentity: Equatable {
        let runtimeGeneration: UInt64
        let walletGeneration: Int
        let profileGeneration: ProfileOperationAdmission.Generation
    }

    static let shared = PaykitSdkService()
    /// Maximum plaintext size accepted by Paykit's pubky-noise transport.
    static let maximumMessageBytes = 1000
    /// The Paykit App ID this SDK sends from.
    static let appId = "bitkit"
    private static let walletBackupDataChangedSubject = PassthroughSubject<Void, Never>()

    nonisolated static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        walletBackupDataChangedSubject.eraseToAnyPublisher()
    }

    private let sessionProvider: PaykitSdkSessionProvider
    private let paymentAdapter = PaykitSdkPaymentAdapter()
    private let operationLock: PaykitSdkOperationLock
    nonisolated let profileAdmission: ProfileOperationAdmission
    private let publicReadSlots = PaykitPublicReadSlots()
    private let pubkyClientConfig = PaykitSdkService.makePubkyClientConfig(localTestnetHost: Env.pubkyLocalTestnetHost)
    private let sdkFactory: (() throws -> PaykitSdk)?
    private let bootstrapFactory: BootstrapFactory
    private var cachedBootstrap: PubkySessionBootstrap?
    private var isRepublishingIdentity = false
    /// The normalized identity the running publication is for, so an approval signing with it can wait for it.
    private var republishingIdentity: String?
    private var republishWaiters: [AsyncStream<Void>.Continuation] = []
    private var republishPublicKey: String?
    private var nextIdentityRepublishAt = Date.distantPast
    private var lastIdentityRepublishAt = Date.distantPast
    private var sdk: PaykitSdk?
    private var publicSdk: PaykitSdk?
    private var cachedPaykitKey: (publicKey: String, generation: UInt64)?
    private var cachedBackupState: BackupStateSnapshot?
    private(set) var backupStateVersion: UInt64 = 0
    private var runtimeGeneration: UInt64 = 0

    struct CredentialActivation: Sendable {
        let publicKey: String
        let previousPublicKey: String?
        let removesOwnSharedRecord: Bool
    }

    final class CredentialAttempt: @unchecked Sendable {
        fileprivate let id = UUID()
        fileprivate let scope: ProfileOperationAdmission.Scope
        fileprivate let walletGeneration: Int
        fileprivate let original: [Data?]
        fileprivate var expected: [[Data?]]
        fileprivate var consumed = false
        fileprivate var activation: CredentialActivation?

        fileprivate init(scope: ProfileOperationAdmission.Scope, walletGeneration: Int, original: [Data?]) {
            self.scope = scope
            self.walletGeneration = walletGeneration
            self.original = original
            expected = [original]
        }
    }

    private var credentialAttempt: CredentialAttempt?
    private static let credentialKeys: [KeychainEntryType] = [.paykitSession, .pubkySecretKey]

    func beginCredentialAttempt() async throws -> CredentialAttempt {
        let scope = try profileAdmission.retainLocalCompletion()
        var prepared: CredentialAttempt?
        do {
            return try await withLockedSdkOperation {
                guard credentialAttempt == nil else { throw ProfileRemovalStore.StoreError.changed }
                let attempt = try CredentialAttempt(scope: scope, walletGeneration: operationLock.walletGeneration(),
                                                    original: Self.credentialKeys.map { try Keychain.load(key: $0) })
                credentialAttempt = attempt
                prepared = attempt
                return attempt
            }
        } catch {
            if credentialAttempt === prepared {
                credentialAttempt = nil
            }
            profileAdmission.release(scope)
            throw error
        }
    }

    #if DEBUG
        private var beforeCredentialRollbackForTesting: (@Sendable () async -> Void)?
        func setBeforeCredentialRollbackForTesting(_ operation: @escaping @Sendable () async -> Void) {
            beforeCredentialRollbackForTesting = operation
        }
    #endif

    @discardableResult
    func commitCredentialAttempt(_ attempt: CredentialAttempt) throws -> CredentialActivation? {
        try Task.checkCancellation()
        guard credentialAttempt === attempt, !attempt.consumed, profileAdmission.owns(attempt.scope) else {
            throw ProfileRemovalStore.StoreError.changed
        }
        try profileAdmission.acknowledgeSessionTransition(attempt.scope)
        attempt.consumed = true
        credentialAttempt = nil
        profileAdmission.release(attempt.scope)
        return attempt.activation
    }

    /// Called by an uncancelled cleanup worker with the preissued receipt; never constructs an SDK or signs out remotely.
    func rollbackCredentialAttempt(_ attempt: CredentialAttempt) async throws {
        guard credentialAttempt === attempt, !attempt.consumed else { throw ProfileRemovalStore.StoreError.changed }
        attempt.consumed = true
        defer {
            credentialAttempt = nil
            profileAdmission.release(attempt.scope)
        }
        do {
            #if DEBUG
                await beforeCredentialRollbackForTesting?()
            #endif
            try await operationLock.withLocalCompletion(scope: attempt.scope, generation: attempt.walletGeneration) {
                defer {
                    sessionProvider.clearLiveSessionAccess()
                    resetRuntime()
                    markWalletBackupDataChanged()
                }
                let current = try Self.credentialKeys.map { try Keychain.load(key: $0) }
                guard attempt.expected.contains(current) else { throw ProfileRemovalStore.StoreError.changed }
                var firstError: Error?
                for (key, value) in zip(Self.credentialKeys, attempt.original) {
                    do {
                        if let value {
                            try Keychain.upsert(key: key, data: value)
                        } else {
                            try Keychain.delete(key: key)
                        }
                    } catch { firstError = firstError ?? error }
                }
                if let firstError {
                    throw firstError
                }
                guard try Self.credentialKeys.map({ try Keychain.load(key: $0) }) == attempt.original else {
                    throw ProfileRemovalStore.StoreError.changed
                }
            }
        } catch {
            // Reopening identity admission with uncertain credentials would lose the local cleanup obligation.
            do { try profileAdmission.recordLocalCompletionFailure(attempt.scope, id: attempt.id) }
            catch { Logger.error("Unable to persist local credential recovery: \(error)", context: "PaykitSdkService") }
            throw error
        }
    }

    private func withCredentialAttempt<T>(
        shouldCommit: (T) -> Bool = { _ in true }, _ operation: () async throws -> T
    ) async throws -> T {
        if let credentialAttempt {
            guard profileAdmission.owns(credentialAttempt.scope) else { throw ProfileRemovalStore.StoreError.changed }
            return try await operation()
        }
        let attempt: CredentialAttempt
        do { attempt = try await beginCredentialAttempt() }
        catch {
            if PubkyCredentialLocalError.isLocalFailure(error) {
                throw PubkyCredentialLocalError(underlyingError: error)
            }
            throw error
        }
        var finished = false
        do {
            let result = try await operation()
            try profileAdmission.checkCurrent()
            if shouldCommit(result) {
                let activation = try commitCredentialAttempt(attempt)
                finished = true
                try await MainActor.run {
                    try self.profileAdmission.validateAcknowledgedLocalCompletion()
                    PubkyProfileManager.applyCommittedActivation(activation)
                }
            } else {
                finished = true
                try await Task.detached { try await self.rollbackCredentialAttempt(attempt) }.value
            }
            return result
        } catch {
            if !finished {
                do { try await Task.detached { try await self.rollbackCredentialAttempt(attempt) }.value }
                catch let cleanupError { throw PubkyCredentialLocalError(underlyingError: error, cleanupError: cleanupError) }
            }
            if PubkyCredentialLocalError.isLocalFailure(error) {
                throw PubkyCredentialLocalError(underlyingError: error)
            }
            throw error
        }
    }

    private func recordCredentialWrite(key: KeychainEntryType, value: Data?, localCompletion: Bool = false) throws {
        guard let attempt = credentialAttempt else { return }
        guard !attempt.consumed, profileAdmission.owns(attempt.scope) else { throw ProfileRemovalStore.StoreError.changed }
        if localCompletion {
            try profileAdmission.validateLocalCompletion(attempt.scope)
        }
        var state = try Self.credentialKeys.map { try Keychain.load(key: $0) }
        guard attempt.expected.contains(state), let index = Self.credentialKeys.firstIndex(where: { $0.storageKey == key.storageKey }) else {
            throw ProfileRemovalStore.StoreError.changed
        }
        state[index] = value
        if !attempt.expected.contains(state) {
            attempt.expected.append(state)
        }
    }

    init(
        sessionProvider: PaykitSdkSessionProvider = PaykitSdkSessionProvider(),
        profileAdmission: ProfileOperationAdmission = .shared,
        operationLock: PaykitSdkOperationLock? = nil,
        sdkFactory: (() throws -> PaykitSdk)? = nil,
        bootstrapFactory: @escaping BootstrapFactory = PubkySessionBootstrap.withPubkyClientConfig(clientId:pubkyClient:)
    ) {
        self.sessionProvider = sessionProvider
        self.profileAdmission = profileAdmission
        self.operationLock = operationLock ?? PaykitSdkOperationLock(profileAdmission: profileAdmission)
        self.sdkFactory = sdkFactory
        self.bootstrapFactory = bootstrapFactory
    }

    func initialize() async throws {
        return try await profileAdmission.withSessionTransition {
            try await withLockedSdkOperation {
                try await initializeLocked()
            }
            startIdentityRepublish()
        }
    }

    private func initializeLocked() async throws {
        try await refreshPaykitKey(force: true)
        var sdk = try handle()
        let status: IdentityStatus
        do {
            try profileAdmission.checkCurrent()
            status = try await sdk.initialize()
        } catch {
            invalidatePaykitKeyIfNeeded(after: error)
            guard try sessionProvider.canDeferStaleSession(error: error) else { throw error }

            Logger.warn("Deferring stale Paykit session restoration until SDK setup completes", context: "PaykitSdkService")
            sessionProvider.suspendStoredSessionAccess()
            resetRuntime()
            do {
                sdk = try handle()
                try profileAdmission.checkCurrent()
                status = try await sdk.initialize()
            } catch {
                sessionProvider.resumeStoredSessionAccess()
                throw error
            }
            sessionProvider.resumeStoredSessionAccess()
        }
        await publishAppIfLiveSessionAvailable(using: sdk, status: status)
    }

    /// Keep credential reads and fallback activation atomic with sign-out and identity changes.
    func restorePersistedSession() async throws -> PubkyProfileManager.SessionInitializationResult {
        return try await profileAdmission.withSessionTransition {
            try await withCredentialAttempt(shouldCommit: {
                if case .restored = $0 {
                    return true
                }; return false
            }) {
                let result = try await withLockedSdkOperation {
                    let savedSessionSecret = try Keychain.loadString(key: .paykitSession)
                    let storedSecretKeyHex = PubkyProfileManager.activeSecretKeyHex()
                    if savedSessionSecret == nil, storedSecretKeyHex == nil {
                        try await initializeLocked()
                    }
                    var requiredLocalError: Error?
                    let resolved = await PubkyProfileManager.resolveSessionInitialization(
                        savedSessionSecret: savedSessionSecret,
                        storedSecretKeyHex: storedSecretKeyHex,
                        importSession: {
                            do { return try await self.importSessionLocked(secret: $0).publicKey }
                            catch {
                                if PubkyCredentialLocalError.isLocalFailure(error) || error is CancellationError || error is ProfileRemovalStore
                                    .StoreError
                                {
                                    requiredLocalError = error
                                }; throw error
                            }
                        },
                        signInWithSecretKey: {
                            if let requiredLocalError {
                                throw requiredLocalError
                            }
                            do { return try await self.signInLocked(secretKeyHex: $0).publicKey }
                            catch {
                                if PubkyCredentialLocalError.isLocalFailure(error) || error is CancellationError || error is ProfileRemovalStore
                                    .StoreError
                                {
                                    requiredLocalError = error
                                }; throw error
                            }
                        }
                    )
                    if let requiredLocalError {
                        throw requiredLocalError
                    }
                    return resolved
                }
                if case .restored = result {
                    startIdentityRepublish()
                }
                return result
            }
        }
    }

    /// Republishes without making the caller wait on the DHT. Only the public key string reaches the task, so it never
    /// keeps session access alive.
    func startIdentityRepublish(publicKey: String? = nil) {
        let admission = profileAdmission
        try? admission.scheduleAfterTransition { scope in
            let id = UUID()
            let task = Task {
                defer {
                    admission.removeCancellationHandler(from: scope, id: id)
                    admission.release(scope)
                }
                try? await admission.withScope(scope, revokeOnCancellation: false) {
                    await self.republishIdentityIfNeeded(publicKey: publicKey)
                }
            }
            admission.onRevocation(of: scope, id: id) { task.cancel() }
        }
    }

    func republishIdentityIfNeeded(publicKey: String? = nil, now: Date = Date(), timeout: Duration = .seconds(5)) async {
        guard !Task.isCancelled else { return }
        // Swift FFI may ignore cancellation; keep the in-flight guard until publication actually finishes.
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        guard let scope = try? profileAdmission.capture() else { return }
        let publication = Task {
            defer {
                profileAdmission.release(scope)
                continuation.finish()
            }
            try? await profileAdmission.withScope(scope, revokeOnCancellation: false) {
                await republishIdentity(publicKey: publicKey, now: now)
            }
        }
        defer { publication.cancel() }
        await waitForRepublish(stream, finishedBy: continuation, timeout: timeout)
    }

    /// For auth approvals. Background triggers skip a publication that is already running, but an approval must still
    /// follow its signing identity's publication, such as the one sign-in starts without waiting, so it waits for that
    /// one under the same cap instead.
    func republishIdentityBeforeApproval(publicKey: String, timeout: Duration = .seconds(5)) async {
        guard !Task.isCancelled else { return }
        guard let runningIdentity = republishingIdentity, runningIdentity == PubkyPublicKeyFormat.normalized(publicKey) else {
            await republishIdentityIfNeeded(publicKey: publicKey, timeout: timeout)
            return
        }
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        republishWaiters.append(continuation)
        await waitForRepublish(stream, finishedBy: continuation, timeout: timeout)
    }

    private func waitForRepublish(
        _ stream: AsyncStream<Void>,
        finishedBy continuation: AsyncStream<Void>.Continuation,
        timeout: Duration
    ) async {
        let deadline = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            Logger.warn("Stopped waiting for Pubky identity republishing", context: "PaykitSdkService")
            continuation.finish()
        }
        defer {
            deadline.cancel()
            continuation.finish()
        }
        for await _ in stream {}
    }

    /// Rebroadcasts the identity record when one exists. Returns false only when the network reports none.
    func hasIdentityRecord(publicKey: String) async throws -> Bool {
        try await profileAdmission.withOperation {
            try await bootstrap().republishIdentity(publicKey: publicKey)
        }
    }

    private func republishIdentity(publicKey: String?, now: Date) async {
        guard !Task.isCancelled, !isRepublishingIdentity else { return }
        isRepublishingIdentity = true
        defer {
            isRepublishingIdentity = false
            republishingIdentity = nil
            republishWaiters.forEach { $0.finish() }
            republishWaiters.removeAll()
        }

        do {
            try profileAdmission.checkCurrent()
            let identity = try publicKey ?? sessionProvider.loadLocalSecretKey().map {
                try Paykit.pubkyPublicKeyFromSecret(localSecretKey: $0)
            }
            guard let identity = identity.flatMap(PubkyPublicKeyFormat.normalized),
                  identity != republishPublicKey || now < lastIdentityRepublishAt || now >= nextIdentityRepublishAt
            else { return }

            republishPublicKey = identity
            lastIdentityRepublishAt = now
            nextIdentityRepublishAt = now.addingTimeInterval(60)
            republishingIdentity = identity
            if try await bootstrap().republishIdentity(publicKey: identity) {
                nextIdentityRepublishAt = now.addingTimeInterval(30 * 60)
                Logger.debug("Republished Pubky identity", context: "PaykitSdkService")
            } else {
                Logger.debug("Found no Pubky identity record to republish", context: "PaykitSdkService")
            }
        } catch is CancellationError {
        } catch {
            Logger.warn("Failed to republish Pubky identity: \(error)", context: "PaykitSdkService")
        }
    }

    func currentPublicKey(priority: PaykitSdkOperationLock.Priority = .ordered) async throws -> String? {
        try await withSdk(priority: priority, beforeOperation: { try await self.checkRefreshAdmission(priority) }) { sdk in
            if let status = try await sdk.identityStatus(), let publicKey = status.publicKey {
                return publicKey
            }

            try await checkRefreshAdmission(priority)
            guard let publicKey = try await sdk.initialize().publicKey else {
                return nil
            }

            return publicKey
        }
    }

    func identityStatus() async throws -> IdentityStatus? {
        try await identityStatus(priority: .ordered)
    }

    func identityStatus(priority: PaykitSdkOperationLock.Priority) async throws -> IdentityStatus? {
        try await withSdk(priority: priority, beforeOperation: { try await self.checkRefreshAdmission(priority) }) { sdk in
            try await readRetryingSharedStateBusy {
                try await self.checkRefreshAdmission(priority)
                return try await sdk.identityStatus()
            }
        }
    }

    func importSession(secret: String) async throws -> PubkySessionBootstrapResult {
        return try await profileAdmission.withSessionTransition {
            try await withCredentialAttempt {
                try await withLockedSdkOperation {
                    try await importSessionLocked(secret: secret)
                }
            }
        }
    }

    private func importSessionLocked(secret: String) async throws -> PubkySessionBootstrapResult {
        let previousPublicKey = try await cachedIdentityPublicKey()
        let localSecret = try sessionProvider.loadLocalSecretKey()
        try profileAdmission.checkCurrent()
        let result = try await bootstrap().importSession(
            sessionSecret: secret,
            localSecretKey: localSecret,
            requiredCapabilities: Self.requiredCapabilities()
        )
        try await activateBootstrapResult(result, previousPublicKey: previousPublicKey)
        markWalletBackupDataChanged()
        return result
    }

    func signUp(secretKeyHex: String, homeserverPublicKey: String, signupCode: String?) async throws -> PubkySessionBootstrapResult {
        return try await profileAdmission.withSessionTransition {
            try await withCredentialAttempt {
                try await withLockedSdkOperation {
                    let previousPublicKey = try await cachedIdentityPublicKey()
                    try profileAdmission.checkCurrent()
                    let result = try await bootstrap().signUp(
                        localSecretKey: Self.localSecretKey(fromHex: secretKeyHex),
                        homeserverPublicKey: homeserverPublicKey,
                        signupCode: signupCode,
                        requiredCapabilities: Self.sessionCapabilities()
                    )
                    try await activateBootstrapResult(result, previousPublicKey: previousPublicKey)
                    markWalletBackupDataChanged()
                    return result
                }
            }
        }
    }

    func registerIdentity(
        secretKeyHex: String,
        homeserverPublicKey: String,
        signupCode: String?
    ) async throws -> PubkyRegisteredIdentity {
        try await withLockedSdkOperation {
            let generation = try operationLock.walletGeneration()
            let result = try await bootstrap().signUp(
                localSecretKey: Self.localSecretKey(fromHex: secretKeyHex),
                homeserverPublicKey: homeserverPublicKey,
                signupCode: signupCode,
                requiredCapabilities: Self.sessionCapabilities()
            )
            return try PubkyRegisteredIdentity(
                result: result,
                walletGeneration: generation,
                profileGeneration: profileAdmission.operationGeneration()
            )
        }
    }

    #if DEBUG
        private var beforeRegistrationActivationForTesting: (@Sendable () async -> Void)?

        func setBeforeRegistrationActivationForTesting(_ operation: @escaping @Sendable () async -> Void) {
            beforeRegistrationActivationForTesting = operation
        }
    #endif

    func activateRegisteredIdentity(_ identity: PubkyRegisteredIdentity) async throws {
        guard try operationLock.walletGeneration() == identity.walletGeneration else {
            throw PaykitError.Storage(code: "wallet_wipe_in_progress", context: "The registration belongs to an ended wallet")
        }
        try profileAdmission.validateOperationGeneration(identity.profileGeneration)
        #if DEBUG
            await beforeRegistrationActivationForTesting?()
        #endif
        return try await profileAdmission.withSessionTransition(expected: identity.profileGeneration) {
            try await withCredentialAttempt {
                guard try operationLock.walletGeneration() == identity.walletGeneration else {
                    throw PaykitError.Storage(code: "wallet_wipe_in_progress", context: "The registration belongs to an ended wallet")
                }
                try profileAdmission.validateOperationGeneration(identity.profileGeneration)
                try await withLockedSdkOperation(generation: identity.walletGeneration) {
                    try profileAdmission.validateOperationGeneration(identity.profileGeneration)
                    let previousPublicKey = try await cachedIdentityPublicKey()
                    try await activateBootstrapResult(identity.result, previousPublicKey: previousPublicKey)
                    markWalletBackupDataChanged()
                }
            }
        }
    }

    func signIn(secretKeyHex: String) async throws -> PubkySessionBootstrapResult {
        return try await profileAdmission.withSessionTransition {
            try await withCredentialAttempt {
                try await withLockedSdkOperation {
                    try await signInLocked(secretKeyHex: secretKeyHex)
                }
            }
        }
    }

    /// Signs in again with the stored key only while `expectedIdentity` is signed in and the key is its own, both checked in
    /// the same locked operation as the sign-in, so a sign-out or another identity's sign-in that lands first is never
    /// undone and throws `identityChanged`.
    func reauthenticate(
        expectedIdentity: String,
        secretKeyHex: () -> String? = { PubkyProfileManager.activeSecretKeyHex() }
    ) async throws -> PubkySessionBootstrapResult {
        try await withLockedSdkOperation {
            try await Self.requireSignedInIdentity(expectedIdentity, in: handle())
            guard let secretKeyHex = secretKeyHex(),
                  PubkyPublicKeyFormat.matches(try? PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex), expectedIdentity)
            else { throw PubkyServiceError.identityChanged }
            return try await signInLocked(secretKeyHex: secretKeyHex)
        }
    }

    private func signInLocked(secretKeyHex: String) async throws -> PubkySessionBootstrapResult {
        let previousPublicKey = try await cachedIdentityPublicKey()
        try profileAdmission.checkCurrent()
        let result = try await bootstrap().signIn(
            localSecretKey: Self.localSecretKey(fromHex: secretKeyHex),
            requiredCapabilities: Self.sessionCapabilities()
        )
        try await activateBootstrapResult(result, previousPublicKey: previousPublicKey)
        markWalletBackupDataChanged()
        return result
    }

    func approveAuth(authUrl: String, expectedCapabilities: String, approvedClientID: String, secretKeyHex: String) async throws {
        try await withLockedSdkOperation {
            try await approvalBootstrap(authUrl: authUrl, approvedClientID: approvedClientID).approveAuth(
                authUrl: authUrl,
                expectedCapabilities: expectedCapabilities,
                localSecretKey: Self.localSecretKey(fromHex: secretKeyHex)
            )
        }
    }

    func approveAuthWithCompanionClaim(
        authUrl: String,
        expectedCapabilities: String,
        approvedClientID: String,
        secretKeyHex: String,
        claim: Paykit.PubkyAuthCompanionClaim
    ) async throws {
        try await withLockedSdkOperation {
            try await approvalBootstrap(authUrl: authUrl, approvedClientID: approvedClientID).approveAuthWithCompanionClaim(
                authUrl: authUrl,
                expectedCapabilities: expectedCapabilities,
                localSecretKey: Self.localSecretKey(fromHex: secretKeyHex),
                claim: claim
            )
        }
    }

    func fetchFile(uri: String, maxBytes: UInt64) async throws -> Data {
        guard let data = try await withPublicRead({ try await $0.fetchPubkyFileBounded(uri: uri, maxBytes: maxBytes) }) else {
            throw PubkyServiceError.profileNotFound
        }
        return data
    }

    func listPublicDirectoryPage(uri: String, cursor: String?, limit: UInt16) async throws -> [String] {
        try await withPublicRead(priority: .bulk) {
            try await $0.listPubkyDirectoryPage(uri: uri, cursor: cursor, limit: limit)
        }
    }

    func fetchPublicFile(uri: String, maxBytes: UInt64) async throws -> Data {
        guard let data = try await withPublicRead(priority: .bulk, { try await $0.fetchPubkyFileBounded(uri: uri, maxBytes: maxBytes) }) else {
            throw PubkyServiceError.profileNotFound
        }
        return data
    }

    /// With `expectedIdentity`, it publishes only while that identity is signed in, checked in the same locked operation as
    /// the publication, so one that a sign-out or another identity's sign-in overtakes writes nothing and throws
    /// `identityChanged`.
    func publishPaykitProfile(_ profile: Paykit.PaykitProfile, expectedIdentity: String? = nil) async throws -> Paykit.PaykitProfileRecord {
        try await withStateRevisionTracking { sdk in
            if let expectedIdentity {
                try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            }
            guard let publicKey = try await sdk.identityStatus()?.publicKey else { throw PubkyServiceError.sessionNotActive }
            let current = try await sdk.fetchPaykitProfile(publicKey: publicKey)
            return try await sdk.publishPaykitProfile(profile: profile, expectedRevision: current?.revision)
        }
    }

    /// The upload for payment requests, such as a subscription icon. With `expectedIdentity`, it throws
    /// `requestUnavailable` unless that identity is signed in with a live session.
    func uploadProfileAvatar(bytes: Data, contentType: String, expectedIdentity: String? = nil) async throws -> String {
        let record = try await withStateRevisionTracking { sdk in
            if let expectedIdentity {
                guard let identity = try await sdk.identityStatus(),
                      identity.capability == .publicOnly || identity.capability == .privateLinkCapable,
                      PubkyPublicKeyFormat.matches(identity.publicKey, expectedIdentity)
                else { throw PaykitPaymentRequestError.requestUnavailable }
            }
            return try await sdk.uploadProfileAvatar(bytes: bytes, contentType: contentType)
        }
        return record.uri
    }

    /// The upload for profile and contact avatars. With `expectedIdentity`, it uploads only while that identity is signed
    /// in, checked in the same locked operation as the upload, so one that a sign-out or another identity's sign-in
    /// overtakes writes nothing and throws `identityChanged`. Any other failure, such as having no live session, is the
    /// SDK's own error.
    func uploadAvatar(bytes: Data, contentType: String, expectedIdentity: String?) async throws -> String {
        let record = try await withStateRevisionTracking { sdk in
            if let expectedIdentity {
                try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            }
            return try await sdk.uploadProfileAvatar(bytes: bytes, contentType: contentType)
        }
        return record.uri
    }

    func profileRemovalRecord(publicKey: String) async throws -> Paykit.PaykitProfileRecord? {
        try await withPublicRead { try await $0.fetchPaykitProfile(publicKey: publicKey) }
    }

    func deleteConfirmedProfile(expectedIdentity: String, expectedRevision: String) async throws {
        try await withStateRevisionTracking { sdk in
            try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            try await Self.requireNoActiveSubscriptions(in: sdk)
            try await sdk.deletePaykitProfile(expectedRevision: expectedRevision)
        }
    }

    func requireNoActiveSubscriptions(expectedIdentity: String) async throws {
        try await withStateRevisionTracking { sdk in
            try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            try await Self.requireNoActiveSubscriptions(in: sdk)
        }
    }

    private static func requireNoActiveSubscriptions(in sdk: PaykitSdk) async throws {
        let requests = try await sdk.paymentRequests()
        try Task.checkCancellation()
        let now = Date()
        let activeSubscriptions = requests.filter {
            $0.state == .activeRecurring &&
                ($0.terms?.recurrence?.endsAt.flatMap(PaykitPaymentRequest.parseDate).map { $0 > now } ?? true)
        }
        guard !activeSubscriptions.isEmpty else { return }
        let endDates = activeSubscriptions.compactMap {
            $0.terms?.recurrence?.endsAt.flatMap(PaykitPaymentRequest.parseDate)
        }
        let latestEndDate = endDates.count == activeSubscriptions.count ? endDates.max() : nil
        throw PubkyServiceError.activeSubscription(endsAt: latestEndDate)
    }

    func deletePaykitProfile(expectedIdentity: String? = nil) async throws {
        try await withStateRevisionTracking { sdk in
            if let expectedIdentity {
                try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            }
            try await Self.requireNoActiveSubscriptions(in: sdk)
            guard let publicKey = try await sdk.identityStatus()?.publicKey else { throw PubkyServiceError.sessionNotActive }
            guard let current = try await sdk.fetchPaykitProfile(publicKey: publicKey) else { return }
            try await sdk.deletePaykitProfile(expectedRevision: current.revision)
        }
    }

    func fetchPubkyProfileWithRevision(publicKey: String) async throws -> Paykit.PubkyProfileSnapshot? {
        try await withPublicRead { try await $0.fetchPubkyProfileWithRevision(publicKey: publicKey) }
    }

    func fetchPaykitProfile(publicKey: String) async throws -> Paykit.PaykitProfileRecord? {
        try await withPublicRead { try await $0.fetchPaykitProfile(publicKey: publicKey) }
    }

    /// Writes only while `expectedIdentity` is signed in, checked in the same locked operation as the write.
    func publishPubkyProfile(
        _ update: Paykit.PubkyProfileUpdate,
        expectedRevision: String?,
        expectedIdentity: String
    ) async throws -> Paykit.PubkyProfileSnapshot {
        try await withStateRevisionTracking { sdk in
            try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            return try await sdk.publishPubkyProfile(update: update, expectedRevision: expectedRevision)
        }
    }

    /// Deletes the pubky.app profile only while `expectedIdentity` is signed in.
    func deletePubkyProfile(expectedRevision: String, expectedIdentity: String) async throws {
        try await withStateRevisionTracking { sdk in
            try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            try await sdk.deletePubkyProfile(expectedRevision: expectedRevision)
        }
    }

    /// Uploads a pubky.app avatar blob and file only while `expectedIdentity` is signed in, and returns the file URI.
    func uploadPubkyAppAvatar(bytes: Data, contentType: String, expectedIdentity: String) async throws -> String {
        try await withStateRevisionTracking { sdk in
            try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            return try await sdk.uploadPubkyAppAvatar(bytes: bytes, contentType: contentType)
        }
    }

    func fetchPubkyFollows(publicKey: String) async throws -> [String] {
        try await withPublicRead { try await $0.fetchPubkyFollows(publicKey: publicKey, maxEntries: 10000) }
    }

    func contactRecords() async throws -> [Paykit.ContactRecord] {
        try await withSdk { sdk in
            try await sdk.contactRecords()
        }
    }

    /// Refreshes display data under the native operation lock; views keep using their current projections.
    func observeState(priority: PaykitSdkOperationLock.Priority, expectedIdentity: String? = nil) async throws -> Paykit.PaykitStateObservation {
        try await withSdk(priority: priority, beforeOperation: { try await self.checkRefreshAdmission(priority) }) { sdk in
            let observation = try await sdk.observeState()
            try Task.checkCancellation()
            if let expectedIdentity {
                guard PubkyPublicKeyFormat.matches(observation.publicKey, expectedIdentity) else { throw PubkyServiceError.identityChanged }
            }
            if let cachedPaykitKey {
                guard PubkyPublicKeyFormat.matches(observation.publicKey, cachedPaykitKey.publicKey),
                      observation.keyGeneration == cachedPaykitKey.generation
                else { throw PubkyServiceError.identityChanged }
            }
            return observation
        }
    }

    func contactRecord(publicKey: String) async throws -> Paykit.ContactRecord? {
        try await withSdk { sdk in
            try await sdk.contactRecord(publicKey: publicKey)
        }
    }

    /// With `expectedIdentity`, it saves only while that identity is signed in, checked in the same locked operation as the
    /// save, so a save that a sign-out or another identity's sign-in overtakes writes nothing and throws `identityChanged`.
    func saveContact(
        publicKey: String,
        label: String?,
        restorePrivateConnection: Bool = false,
        expectedIdentity: String? = nil
    ) async throws -> Paykit.ContactRecord {
        try await withStateRevisionTracking { sdk in
            if let expectedIdentity {
                try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            }
            let update = Paykit.ContactUpdate(publicKey: publicKey, label: label)
            if restorePrivateConnection {
                let saved = try await sdk.saveContactsAndUnblockPeers(updates: [update])
                return saved[0]
            }
            guard try await sdk.contactRecord(publicKey: publicKey) != nil else { throw PubkyServiceError.profileNotFound }
            return try await sdk.saveContact(update: update)
        }
    }

    func saveContacts(updates: [Paykit.ContactUpdate], expectedIdentity: String? = nil) async throws -> [Paykit.ContactRecord] {
        guard !updates.isEmpty else { return [] }
        return try await withStateRevisionTracking { sdk in
            if let expectedIdentity {
                try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            }
            return try await sdk.saveContactsAndUnblockPeers(updates: updates)
        }
    }

    func importShopContacts(
        publicKeys: [String],
        expectedIdentity: String,
        isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> Bool {
        guard !publicKeys.isEmpty else { return false }
        return try await withStateRevisionTracking(priority: .background, deferDuringPayment: true) { sdk in
            try Task.checkCancellation()
            guard await isStillCurrent() else { throw PubkyServiceError.identityChanged }
            return try await !sdk.importContacts(expectedIdentity: expectedIdentity, publicKeys: publicKeys).isEmpty
        }
    }

    func removeContact(publicKey: String, hasQueuedPrivateList: Bool = false) async throws -> Paykit.ContactRecord? {
        try await withStateRevisionTracking { sdk in
            let peers = try await sdk.linkedPeers().filter { PubkyPublicKeyFormat.matches($0.counterparty, publicKey) }
            let now = Date()
            let activeSubscriptions = try await sdk.paymentRequests().filter {
                PubkyPublicKeyFormat.matches($0.counterparty, publicKey) &&
                    $0.state == .activeRecurring &&
                    ($0.terms?.recurrence?.endsAt.flatMap(PaykitPaymentRequest.parseDate).map { $0 > now } ?? true)
            }
            guard activeSubscriptions.isEmpty else {
                let endDates = activeSubscriptions.compactMap {
                    $0.terms?.recurrence?.endsAt.flatMap(PaykitPaymentRequest.parseDate)
                }
                let latestEndDate = endDates.count == activeSubscriptions.count ? endDates.max() : nil
                throw PubkyServiceError.activeSubscription(endsAt: latestEndDate)
            }
            // A blocked peer gets no later withdrawal, so a list it still holds, or one queued while it links, would refuse the
            // profile's cleanup.
            let isLinking = peers.contains { $0.state == .linking || $0.state == .recoveryRequired }
            if peers.contains(where: { $0.state == .linked }) || (hasQueuedPrivateList && isLinking) {
                if isLinking {
                    // Paykit acknowledges a withdrawal only from a Linked peer, so advance or recover the link first.
                    var state: LinkedPeerState?
                    do {
                        state = try await sdk.ensureLinkWithPeer(counterparty: publicKey, maxAdvanceSteps: 1).state
                    } catch {
                        try Task.checkCancellation()
                        Logger.warn(
                            "Failed to link before contact withdrawal: \(PaykitResolutionFailureDiagnostics.reason(for: error))",
                            context: "PaykitSdkService"
                        )
                    }
                    try checkMutationAdmission()
                    // An unlinked peer cannot acknowledge, so keep its list instead of queueing an empty one.
                    guard state == .linked else { throw PubkyServiceError.withdrawalFailed }
                }
                let report = try await sdk.clearPrivatePaymentListAndProcessOutbound(counterparty: publicKey)
                guard Self.hasAcknowledgedClear(report, publicKey: publicKey) else { throw PubkyServiceError.withdrawalFailed }
            }
            _ = try await sdk.blockPeer(counterparty: publicKey)
            return try await sdk.removeContact(publicKey: publicKey)
        }
    }

    private static func hasAcknowledgedClear(_ report: PrivatePaymentListDeliveryReport, publicKey: String) -> Bool {
        guard report.failedToQueue.isEmpty, report.failedToDeliver.isEmpty,
              let clear = report.cleared.first(where: { PubkyPublicKeyFormat.matches($0.counterparty, publicKey) }),
              clear.error == nil, let messageId = clear.outboundMessageId
        else { return false }
        return report.acknowledged.contains {
            PubkyPublicKeyFormat.matches($0.counterparty, publicKey) && $0.outboundMessageId == messageId
        }
    }

    func removeContactsForProfile(publicKeys: [String]) async throws -> [Paykit.ContactRecord] {
        try await withStateRevisionTracking { sdk in
            try await Self.requireNoActiveSubscriptions(in: sdk)
            guard !publicKeys.isEmpty else { return [] }
            return try await sdk.removeContactsAndBlockPeers(publicKeys: publicKeys)
        }
    }

    func removeContacts(publicKeys: [String]) async throws -> [Paykit.ContactRecord] {
        guard !publicKeys.isEmpty else { return [] }
        return try await withStateRevisionTracking { sdk in
            let now = Date()
            let subscribedKeys = try await Set(sdk.paymentRequests().filter {
                $0.state == .activeRecurring &&
                    ($0.terms?.recurrence?.endsAt.flatMap(PaykitPaymentRequest.parseDate).map { $0 > now } ?? true)
            }.compactMap { PubkyPublicKeyFormat.normalized($0.counterparty) })
            let removableKeys = publicKeys.filter {
                PubkyPublicKeyFormat.normalized($0).map { !subscribedKeys.contains($0) } == true
            }
            guard !removableKeys.isEmpty else { return [] }
            return try await sdk.removeContactsAndBlockPeers(publicKeys: removableKeys)
        }
    }

    func resolveContactProfile(
        publicKey: String,
        allowPubkyProfileFallback: Bool,
        priority: PaykitPublicReadPriority = .interactive
    ) async throws -> Paykit.ProfileResolution? {
        try await withPublicRead(priority: priority) {
            try await $0.resolveProfile(
                publicKey: publicKey,
                allowPubkyProfileFallback: allowPubkyProfileFallback
            )
        }
    }

    func canReceivePaymentRequests(publicKey: String, priority: PaykitPublicReadPriority = .interactive) async throws -> Bool {
        // The public registry read does not touch the session or shared state.
        try await withPublicRead(priority: priority) { sdk in
            try await sdk.paykitAppRegistry(publicKey: publicKey)?.apps.contains {
                $0.capabilities.paymentRequests && $0.capabilities.outgoingPayments
            } == true
        }
    }

    /// Fetches the identity's verified Paykit Noise key authorization. A missing one throws `PaykitError.NotFound`.
    func paykitNoiseKeyAuthorization(
        publicKey: String,
        priority: PaykitPublicReadPriority = .interactive
    ) async throws -> Paykit.PaykitNoiseKeyAuthorization {
        try await withPublicRead(priority: priority) { sdk in
            try await sdk.paykitNoiseKeyAuthorization(publicKey: publicKey)
        }
    }

    func syncPaykitApp(
        privatePaymentsEnabled: Bool?,
        priority: PaykitSdkOperationLock.Priority = .ordered,
        isSessionCurrent: (@MainActor () -> Bool)? = nil
    ) async throws {
        try await withStateRevisionTracking(priority: priority) { sdk in
            var capabilities = try await appCapabilities(for: sdk.identityStatus())
            let privateSharing = privatePaymentsEnabled ?? UserDefaults.standard.bool(forKey: PrivatePaykitService.publishingEnabledKey)
            capabilities.privatePayments = capabilities.privatePayments && privateSharing
            if let isSessionCurrent {
                guard await isSessionCurrent() else { throw PubkyServiceError.sessionNotActive }
            }
            try checkMutationAdmission()
            _ = try await sdk.publishPaykitApp(displayName: "Bitkit", capabilities: capabilities)
        }
    }

    func syncPublicEndpoints(
        _ endpoints: [PublicPaykitService.Endpoint], isSessionCurrent: (@MainActor () -> Bool)? = nil
    ) async throws -> EndpointSyncReport {
        try await withStateRevisionTracking(priority: endpoints.isEmpty ? .ordered : .background) { sdk in
            if let isSessionCurrent {
                guard await isSessionCurrent() else { throw PubkyServiceError.sessionNotActive }
            }
            try checkMutationAdmission()
            return try await sdk.syncPublicEndpointsWithReceivingDetails(receivingDetails: endpoints.map(\.paykitPublicReceivingDetail))
        }
    }

    func syncPrivatePaymentListsWithReservations(
        _ updates: [PrivatePaymentListReservationUpdateInput],
        clearUnlistedLinkedPeers: Bool,
        isBackgroundWork: Bool = false
    ) async throws -> PrivatePaymentListDeliveryReport {
        let withdraws = clearUnlistedLinkedPeers || updates.contains { $0.reservations.isEmpty }
        return try await withStateRevisionTracking(
            priority: withdraws ? .ordered : .background,
            beforeOperation: {
                if isBackgroundWork, !withdraws {
                    try await self.checkRefreshAdmission(.background)
                }
            }
        ) { sdk in
            return try await sdk.syncPrivatePaymentListsWithReservationsAndProcessOutbound(
                updates: updates,
                clearUnlistedLinkedPeers: clearUnlistedLinkedPeers
            )
        }
    }

    func ensureLinkWithPeer(
        _ counterparty: String,
        maxAdvanceSteps: UInt32 = 1,
        priority: PaykitSdkOperationLock.Priority = .ordered
    ) async throws -> LinkedPeerHandshakeReport {
        try await withStateRevisionTracking(priority: priority, beforeOperation: { try await self.checkRefreshAdmission(priority) }) { sdk in
            try await sdk.ensureLinkWithPeer(counterparty: counterparty, maxAdvanceSteps: maxAdvanceSteps)
        }
    }

    func clearPrivatePaymentLists(
        to counterparties: [String], isSessionCurrent: (@MainActor () -> Bool)? = nil
    ) async throws -> PrivatePaymentListDeliveryReport? {
        guard !counterparties.isEmpty else { return nil }
        return try await withStateRevisionTracking { sdk in
            let peers = try await sdk.linkedPeers()
            let blockedPeers = peers.filter { $0.state == .blocked }
            let updates = counterparties.filter { counterparty in
                !blockedPeers.contains { PubkyPublicKeyFormat.matches($0.counterparty, counterparty) }
            }.map { PrivatePaymentListReservationUpdateInput(counterparty: $0, reservations: []) }
            guard !updates.isEmpty else { return nil }
            // Paykit acknowledges a withdrawal only from a Linked peer, so advance or recover the link first.
            for update in updates where peers.contains(where: {
                ($0.state == .linking || $0.state == .recoveryRequired) && PubkyPublicKeyFormat.matches($0.counterparty, update.counterparty)
            }) {
                if let isSessionCurrent, await !isSessionCurrent() {
                    throw PubkyServiceError.sessionNotActive
                }
                try checkMutationAdmission()
                do {
                    _ = try await sdk.ensureLinkWithPeer(counterparty: update.counterparty, maxAdvanceSteps: 1)
                } catch {
                    try Task.checkCancellation()
                    if error is CancellationError {
                        throw error
                    }
                    Logger.warn(
                        "Failed to link private Paykit peer before withdrawal: \(PaykitResolutionFailureDiagnostics.reason(for: error))",
                        context: "PaykitSdkService"
                    )
                }
            }
            if let isSessionCurrent, await !isSessionCurrent() {
                throw PubkyServiceError.sessionNotActive
            }
            try checkMutationAdmission()
            return try await sdk.syncPrivatePaymentListsWithReservationsAndProcessOutbound(
                updates: updates,
                clearUnlistedLinkedPeers: false
            )
        }
    }

    @discardableResult
    func receivePrivateMessagesFromLinkedPeers() async throws -> [PrivateStreamCounterpartyIntakeReport] {
        try await receivePrivateMessagesFromLinkedPeers(priority: .ordered)
    }

    func receivePrivateMessagesFromLinkedPeers(priority: PaykitSdkOperationLock.Priority) async throws -> [PrivateStreamCounterpartyIntakeReport] {
        try await withStateRevisionTracking(priority: priority, beforeOperation: { try await self.checkRefreshAdmission(priority) }) { sdk in
            try await sdk.receivePrivateMessagesFromLinkedPeers()
        }
    }

    func receiveAndObserveState(
        expectedIdentity: String,
        onReceive: @Sendable ([PrivateStreamCounterpartyIntakeReport]) -> Date
    ) async throws -> (observation: Paykit.PaykitStateObservation, synchronizationDate: Date) {
        let generation = runtimeGeneration
        let walletGeneration = try operationLock.walletGeneration()
        let checkAdmission = {
            try Task.checkCancellation()
            guard self.runtimeGeneration == generation, try self.operationLock.walletGeneration() == walletGeneration else {
                throw PubkyServiceError.identityChanged
            }
            try await self.checkRefreshAdmission(.background)
            try Task.checkCancellation()
            guard self.runtimeGeneration == generation, try self.operationLock.walletGeneration() == walletGeneration else {
                throw PubkyServiceError.identityChanged
            }
        }
        return try await withSdk(priority: .background, beforeOperation: checkAdmission) { sdk in
            let key = self.cachedPaykitKey
            if let key {
                guard PubkyPublicKeyFormat.matches(key.publicKey, expectedIdentity) else { throw PubkyServiceError.identityChanged }
            }
            let reports = try await self.withStateRevisionTracking(sdk: sdk, beforeOperation: checkAdmission) {
                try await sdk.receivePrivateMessagesFromLinkedPeers()
            }
            let synchronizationDate = onReceive(reports)
            return try await self.operationLock.withoutLock {
                try await checkAdmission()
                guard self.sdk === sdk, self.cachedPaykitKey?.publicKey == key?.publicKey,
                      self.cachedPaykitKey?.generation == key?.generation
                else { throw PubkyServiceError.identityChanged }
                try Task.checkCancellation()
                let observation = try await sdk.observeState()
                try Task.checkCancellation()
                guard PubkyPublicKeyFormat.matches(observation.publicKey, expectedIdentity),
                      key == nil || observation.keyGeneration == key?.generation
                else { throw PubkyServiceError.identityChanged }
                return (observation, synchronizationDate)
            }
        }
    }

    @discardableResult
    func receivePrivateMessages(counterparty: String) async throws -> PrivateStreamIntakeReport {
        try await receivePrivateMessages(counterparty: counterparty, priority: .ordered)
    }

    func receivePrivateMessages(counterparty: String, priority: PaykitSdkOperationLock.Priority) async throws -> PrivateStreamIntakeReport {
        try await withStateRevisionTracking(priority: priority) { sdk in
            try await sdk.receivePrivateMessages(counterparty: counterparty)
        }
    }

    @discardableResult
    func processOutboundPrivateMessages(counterparty: String) async throws -> OutboundPrivateSendReport {
        try await processOutboundPrivateMessages(counterparty: counterparty, priority: .ordered)
    }

    func processOutboundPrivateMessages(
        counterparty: String,
        priority: PaykitSdkOperationLock.Priority
    ) async throws -> OutboundPrivateSendReport {
        try await processOutboundPrivateMessages(counterparty: counterparty, priority: priority, expectedIdentity: nil)
    }

    func processOutboundPrivateMessages(
        counterparty: String,
        priority: PaykitSdkOperationLock.Priority,
        expectedIdentity: String?
    ) async throws -> OutboundPrivateSendReport {
        try await withStateRevisionTracking(priority: priority, deferDuringPayment: priority == .background) { sdk in
            if let expectedIdentity {
                guard try await PubkyPublicKeyFormat.matches(sdk.identityStatus()?.publicKey, expectedIdentity) else {
                    throw PubkyServiceError.identityChanged
                }
            }
            if priority == .background {
                guard await !PaykitPaymentActivity.shared.isActive else { throw OperationDeferral.paymentActive }
                try Task.checkCancellation()
            }
            return try await sdk.processOutboundPrivateMessages(counterparty: counterparty)
        }
    }

    @discardableResult
    func processPendingPrivateMessages() async throws -> [OutboundPrivateCounterpartySendReport] {
        try await processPendingPrivateMessages(priority: .ordered)
    }

    func processPendingPrivateMessages(priority: PaykitSdkOperationLock.Priority) async throws -> [OutboundPrivateCounterpartySendReport] {
        try await withStateRevisionTracking(priority: priority, beforeOperation: { try await self.checkRefreshAdmission(priority) }) { sdk in
            try await sdk.processPendingPrivateMessages()
        }
    }

    /// Prepares, stores and queues a receipt; repeating it with the same Receipt ID resumes the same issuance. Fails when
    /// the SDK no longer holds `expectedIdentity`, the identity whose requests and payments produced the draft.
    func issueReceipt(
        counterparty: String,
        draft: Paykit.ReceiptDraft,
        expectedIdentity: String,
        priority: PaykitSdkOperationLock.Priority
    ) async throws -> Paykit.ReceiptIssuanceView {
        try await withStateRevisionTracking(priority: priority) { sdk in
            guard try await PubkyPublicKeyFormat.matches(sdk.identityStatus()?.publicKey, expectedIdentity) else {
                throw PubkyServiceError.identityChanged
            }
            return try await sdk.issueReceipt(counterparty: counterparty, draft: draft)
        }
    }

    func issuedReceipts(priority: PaykitSdkOperationLock.Priority) async throws -> [Paykit.ReceiptIssuanceView] {
        try await withSdk(priority: priority) { sdk in
            try await sdk.issuedReceipts()
        }
    }

    func paymentRequests() async throws -> [Paykit.PaymentRequestRecord] {
        try await sharedPaymentRequests().filter(Self.isBitkitPaymentRequest)
    }

    func readPaymentRequests(counterparty: String, expectedIdentity: String?) async throws -> Paykit.PaymentRequestRead {
        try await withSdk { sdk in
            let read = try await readRetryingSharedStateBusy {
                try await sdk.readPaymentRequests(counterparty: counterparty, expectedIdentity: expectedIdentity)
            }
            return Paykit.PaymentRequestRead(
                identityStatus: read.identityStatus,
                paymentRequests: read.paymentRequests.filter(Self.isBitkitPaymentRequest)
            )
        }
    }

    func sharedPaymentRequests() async throws -> [Paykit.PaymentRequestRecord] {
        try await sharedPaymentRequests(priority: .ordered)
    }

    func sharedPaymentRequests(priority: PaykitSdkOperationLock.Priority) async throws -> [Paykit.PaymentRequestRecord] {
        try await withSdk(priority: priority) { sdk in
            try await sdk.paymentRequests()
        }
    }

    func sharedPaymentRequests(expectedIdentity: String) async throws -> [Paykit.PaymentRequestRecord] {
        try await withSdk(priority: .interactive) { sdk in
            try await Self.requireSignedInIdentity(expectedIdentity, in: sdk)
            return try await sdk.paymentRequests()
        }
    }

    nonisolated static func isBitkitPaymentRequest(_ record: Paykit.PaymentRequestRecord) -> Bool {
        switch record.localRole {
        case .payee:
            return record.proposalAppId == "bitkit"
        case .payer:
            if let appId = record.executionClaimAppId {
                return appId == "bitkit"
            }
            // Acceptance history does not retain execution ownership after a claim is released.
            if record.state == .activeRecurring || (record.state == .accepted && record.paymentProofs.isEmpty) {
                return true
            }
            return record.payerAppId == nil || record.payerAppId == "bitkit"
        case .none, .unknown:
            return false
        }
    }

    func submitPaymentProof(
        counterparty: String,
        paymentRequestId: String,
        proof: Paykit.PaymentProofSubmission,
        priority: PaykitSdkOperationLock.Priority = .ordered
    ) async throws -> Paykit.PaymentRequestRecord {
        try await withStateRevisionTracking(priority: priority) { sdk in
            try await sdk.submitPaymentProof(
                counterparty: counterparty,
                paymentRequestId: paymentRequestId,
                proof: proof
            )
        }
    }

    func proposePaymentRequest(
        counterparty: String,
        terms: Paykit.PaymentRequestTerms,
        expectedIdentity: String
    ) async throws -> Paykit.PaymentRequestRecord {
        try await withStateRevisionTracking(priority: .interactive) { sdk in
            guard let identityStatus = try await sdk.identityStatus(),
                  identityStatus.capability == .privateLinkCapable,
                  PubkyPublicKeyFormat.matches(identityStatus.publicKey, expectedIdentity)
            else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
            return try await sdk.proposePaymentRequest(
                counterparty: counterparty,
                terms: terms
            )
        }
    }

    func acceptPaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        expectedProposalStreamItemId: UInt64
    ) async throws -> Paykit.PaymentRequestRecord {
        try await withStateRevisionTracking(priority: .interactive) { sdk in
            try await sdk.claimAndAcceptPaymentRequest(
                counterparty: counterparty,
                paymentRequestId: paymentRequestId,
                expectedProposalStreamItemId: expectedProposalStreamItemId
            )
        }
    }

    func claimPaymentRequestForExecution(counterparty: String, paymentRequestId: String) async throws -> Paykit.PaymentRequestRecord {
        try await withStateRevisionTracking(priority: .interactive) { sdk in
            try await sdk.claimPaymentRequestForExecution(counterparty: counterparty, paymentRequestId: paymentRequestId)
        }
    }

    func rejectPaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        reason: String? = nil
    ) async throws -> Paykit.PaymentRequestRecord {
        try await withStateRevisionTracking { sdk in
            try await sdk.rejectPaymentRequest(
                counterparty: counterparty,
                paymentRequestId: paymentRequestId,
                reason: reason
            )
        }
    }

    func cancelPaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        reason: String? = nil
    ) async throws -> Paykit.PaymentRequestRecord {
        try await withStateRevisionTracking { sdk in
            try await sdk.cancelPaymentRequest(
                counterparty: counterparty,
                paymentRequestId: paymentRequestId,
                reason: reason
            )
        }
    }

    func listAllowances(filter: Paykit.AllowanceFilter) async throws -> [Paykit.AllowanceRecord] {
        try await withLockedSdkOperation {
            try await handle().listAllowances(filter: filter)
        }
    }

    func proposeAllowance(
        counterparty: String,
        localRole: Paykit.AllowanceLocalRole,
        terms: Paykit.AllowanceTerms
    ) async throws -> Paykit.AllowanceRecord {
        try await withStateRevisionTracking { sdk in
            try await sdk.proposeAllowance(
                counterparty: counterparty,
                localRole: localRole,
                terms: terms
            )
        }
    }

    func acceptAllowance(
        counterparty: String,
        allowanceId: String,
        expectedProposalStreamItemId: UInt64,
        admit: @Sendable () async throws -> Void
    ) async throws -> Paykit.AllowanceRecord {
        // Checked under the SDK lock, right before the write: profile deletion sets the flag before its own SDK work.
        try await withStateRevisionTracking(priority: .interactive, admit: {
            guard await !PrivatePaykitService.shared.isDeletingProfile else { throw PubkyServiceError.sessionNotActive }
            try await admit()
        }) { sdk in
            try await sdk.acceptAllowance(
                counterparty: counterparty,
                allowanceId: allowanceId,
                expectedProposalStreamItemId: expectedProposalStreamItemId
            )
        }
    }

    func rejectAllowance(counterparty: String, allowanceId: String) async throws -> Paykit.AllowanceRecord {
        try await withStateRevisionTracking { sdk in
            try await sdk.rejectAllowance(counterparty: counterparty, allowanceId: allowanceId)
        }
    }

    func endAllowance(counterparty: String, allowanceId: String) async throws -> Paykit.AllowanceRecord {
        try await withStateRevisionTracking { sdk in
            try await sdk.endAllowance(counterparty: counterparty, allowanceId: allowanceId)
        }
    }

    func allowanceAccountingState() async throws -> Paykit.AllowanceAccountingState? {
        try await withLockedSdkOperation {
            try await handle().allowanceAccountingState()
        }
    }

    func reconcileAllowanceAccounting(
        _ reconciliation: Paykit.AllowanceAccountingReconciliation
    ) async throws -> Paykit.AllowanceAccountingState {
        try await withStateRevisionTracking { sdk in
            try await sdk.reconcileAllowanceAccounting(reconciliation: reconciliation)
        }
    }

    func evaluateAllowanceCandidates(scope: Paykit.PaymentRequestScope, trustedTime: String) async throws -> [Paykit.AllowanceCandidate] {
        try await withStateRevisionTracking { sdk in
            try await sdk.evaluateAllowanceCandidates(scope: scope, trustedTime: trustedTime)
        }
    }

    func acceptPaymentRequestAutomatically(
        scope: Paykit.PaymentRequestScope,
        selection: Paykit.AllowanceSelectionInput,
        checks: Paykit.PaymentExecutionChecks,
        admit: @Sendable () async throws -> Void
    ) async throws -> Paykit.AllowanceAssociationRecord {
        try await withStateRevisionTracking(admit: admit) { sdk in
            try await sdk.acceptPaymentRequestAutomatically(scope: scope, selection: selection, checks: checks)
        }
    }

    func reserveAutomaticPayment(
        occurrence: Paykit.PaymentOccurrence,
        expectedAssociationRevision: UInt64,
        checks: Paykit.PaymentExecutionChecks
    ) async throws -> Paykit.PaymentAttemptDecision {
        try await withStateRevisionTracking { sdk in
            try await sdk.reserveAutomaticPayment(
                occurrence: occurrence,
                expectedAssociationRevision: expectedAssociationRevision,
                checks: checks
            )
        }
    }

    func reserveManualPayment(
        occurrence: Paykit.PaymentOccurrence,
        checks: Paykit.PaymentExecutionChecks
    ) async throws -> Paykit.PaymentAttemptDecision {
        try await withStateRevisionTracking { sdk in
            try await sdk.reserveManualPayment(occurrence: occurrence, checks: checks)
        }
    }

    func beginPaymentExecution(attemptId: String, checks: Paykit.PaymentExecutionChecks) async throws -> Paykit.PaymentAttemptDecision {
        try await withStateRevisionTracking { sdk in
            try await sdk.beginPaymentExecution(attemptId: attemptId, checks: checks)
        }
    }

    @discardableResult
    func recordPaymentOutcome(_ report: Paykit.PaymentOutcomeReport) async throws -> Paykit.PaymentAttemptRecord {
        try await withStateRevisionTracking { sdk in
            try await sdk.recordPaymentOutcome(report: report)
        }
    }

    @discardableResult
    func markPaymentManualOnly(occurrence: Paykit.PaymentOccurrence) async throws -> Paykit.PaymentOccurrenceRecord {
        try await withStateRevisionTracking { sdk in
            try await sdk.markPaymentManualOnly(occurrence: occurrence)
        }
    }

    func linkedPeers() async throws -> [LinkedPeerRecord] {
        try await linkedPeers(priority: .ordered)
    }

    func linkedPeers(priority: PaykitSdkOperationLock.Priority) async throws -> [LinkedPeerRecord] {
        try await withSdk(priority: priority, beforeOperation: { try await self.checkRefreshAdmission(priority) }) { sdk in
            try await readRetryingSharedStateBusy {
                try await self.checkRefreshAdmission(priority)
                return try await sdk.linkedPeers()
            }
        }
    }

    func privateMessageSchedulingSnapshot(
        priority: PaykitSdkOperationLock.Priority = .ordered
    ) async throws -> Paykit.PrivateMessageSchedulingSnapshot {
        try await withSdk(priority: priority, beforeOperation: { try await self.checkRefreshAdmission(priority) }) { sdk in
            try await readRetryingSharedStateBusy {
                try await self.checkRefreshAdmission(priority)
                return try await sdk.privateMessageSchedulingSnapshot()
            }
        }
    }

    func pendingOutboundPrivateCounterparties(priority: PaykitSdkOperationLock.Priority = .ordered) async throws -> [String] {
        try await withSdk(priority: priority, beforeOperation: { try await self.checkRefreshAdmission(priority) }) { sdk in
            try await sdk.pendingOutboundPrivateCounterparties()
        }
    }

    func prepareAndResolvePrivateContactPayment(
        counterparty: String,
        amount: PaymentAmountContext? = nil,
        afterPrivatePaymentListVersion: UInt64?
    ) async throws -> PreparedPrivateContactPayment {
        try await withStateRevisionTracking(priority: .interactive) { sdk in
            try await sdk.prepareAndResolvePrivateContactPayment(
                counterparty: counterparty,
                amount: amount,
                afterPrivatePaymentListVersion: afterPrivatePaymentListVersion,
                maxAdvanceSteps: 1
            )
        }
    }

    func prepareAndResolvePrivatePaymentRequest(
        counterparty: String,
        paymentRequestId: String,
        afterPrivatePaymentListVersion: UInt64?
    ) async throws -> PreparedPrivateContactPayment {
        try await withStateRevisionTracking(priority: .interactive) { sdk in
            try await sdk.prepareAndResolvePrivatePaymentRequest(
                counterparty: counterparty,
                paymentRequestId: paymentRequestId,
                afterPrivatePaymentListVersion: afterPrivatePaymentListVersion,
                maxAdvanceSteps: 1
            )
        }
    }

    func resolvePublicContactPayment(counterparty: String) async throws -> PublicContactPaymentResolution {
        try await withPublicRead { sdk in
            let result = try await sdk.resolvePublicContactPayment(counterparty: counterparty, amount: nil)
            guard self.publicSdk === sdk else { throw PubkyServiceError.identityChanged }
            return result
        }
    }

    func exportBackupState(priority: PaykitSdkOperationLock.Priority = .background) async throws -> String {
        try await exportBackupSnapshot(priority: priority).state
    }

    func backupIdentity() throws -> BackupIdentity {
        try BackupIdentity(
            runtimeGeneration: runtimeGeneration,
            walletGeneration: operationLock.walletGeneration(),
            profileGeneration: profileAdmission.snapshot()
        )
    }

    func validateBackupSnapshot(version: UInt64, identity: BackupIdentity) async throws {
        try await withLockedSdkOperation(priority: .interactive) {
            guard try backupIdentity() == identity else { throw PubkyServiceError.identityChanged }
            guard backupStateVersion == version else { throw WalletBackupSnapshotError.changed }
        }
    }

    func exportBackupSnapshot(priority: PaykitSdkOperationLock.Priority = .background) async throws -> BackupExport {
        return try await profileAdmission.withOperation {
            let generation = try operationLock.walletGeneration()
            let instance = try handle()
            while true {
                if priority == .background {
                    try await profileAdmission.withDetached { try await PaykitPaymentActivity.shared.waitUntilIdle() }
                }
                let exported: BackupExport? = try await withSdk(priority: priority) { sdk in
                    guard sdk === instance, try operationLock.walletGeneration() == generation else {
                        throw PubkyServiceError.identityChanged
                    }
                    // Payment may have started while this export waited for the SDK lock.
                    if priority == .background, await PaykitPaymentActivity.shared.isActive {
                        return nil
                    }
                    let state = try await sdk.exportBackupString()
                    return BackupExport(state: state, version: backupStateVersion)
                }
                if let exported {
                    return exported
                }
            }
        }
    }

    func signOut() async throws {
        try await profileAdmission.withOperation {
            try await withStateRevisionTracking { sdk in
                _ = try await sdk.signOut()
            }
            resetRuntime()
        }
    }

    func captureProfileRevocation(expectedOwner: String) async throws -> ProfileSessionRevocation {
        try await withLockedSdkOperation {
            try await refreshPaykitKey()
            let originalRuntime = runtimeGeneration
            let originalSdk = try handle()
            let access = try sessionProvider.captureOriginalAccess(expectedOwner: expectedOwner)
            let logout = try await originalSdk.captureGrantLogout(expectedPublicKey: expectedOwner)
            do {
                try profileAdmission.checkCurrent()
                let binding = logout.binding()
                guard PubkyPublicKeyFormat.matches(binding.publicKey, expectedOwner), binding.clientId == Self.clientID,
                      !binding.grantId.isEmpty, !binding.homeserver.isEmpty else { throw ProfileRemovalStore.StoreError.changed }
                let registration = try sessionProvider.registerGrantLogout(logout, access: access)
                let validate: @Sendable () async throws -> Void = { [self] in
                    try await validateProfileRevocation(runtime: originalRuntime, sdk: originalSdk, access: access)
                }
                return ProfileSessionRevocation(validate: validate, execute: { [self] in
                    try await executeProfileRevocation(runtime: originalRuntime, sdk: originalSdk, access: access,
                                                       logout: logout, binding: binding)
                }, acknowledged: { logout.acknowledged() == binding }, clearCredentials: { [self] in
                    try await clearRevokedProfileAccess(runtime: originalRuntime, sdk: originalSdk, access: access,
                                                        logout: logout, binding: binding)
                }, revoke: { logout.revokeAdmission() }, release: { [sessionProvider] in
                    sessionProvider.unregisterGrantLogout(registration)
                })
            } catch {
                logout.revokeAdmission()
                throw error
            }
        }
    }

    private func validateProfileRevocation(runtime: UInt64, sdk originalSdk: PaykitSdk,
                                           access: PaykitSdkSessionProvider.OriginalAccess) throws
    {
        try profileAdmission.checkCurrent()
        guard runtimeGeneration == runtime, sdk === originalSdk else { throw ProfileRemovalStore.StoreError.changed }
        try sessionProvider.validateOriginalAccess(access)
    }

    private func executeProfileRevocation(runtime: UInt64, sdk originalSdk: PaykitSdk,
                                          access: PaykitSdkSessionProvider.OriginalAccess,
                                          logout: PubkyGrantLogout, binding: PubkyGrantLogoutReceipt) async throws
    {
        try await withLockedSdkOperation {
            try validateProfileRevocation(runtime: runtime, sdk: originalSdk, access: access)
            let attempt = try await logout.prepareAttempt()
            try validateProfileRevocation(runtime: runtime, sdk: originalSdk, access: access)
            let receipt = try await attempt.execute()
            guard receipt == binding else { throw ProfileRemovalStore.StoreError.changed }
        }
    }

    private func clearRevokedProfileAccess(runtime: UInt64, sdk originalSdk: PaykitSdk,
                                           access: PaykitSdkSessionProvider.OriginalAccess,
                                           logout: PubkyGrantLogout, binding: PubkyGrantLogoutReceipt) async throws
    {
        try await withLockedSdkOperation(access: .local) {
            guard runtimeGeneration == runtime, sdk === originalSdk,
                  logout.acknowledged() == binding else { throw ProfileRemovalStore.StoreError.changed }
            try sessionProvider.clearOriginalAccess(access)
            resetRuntime()
            markWalletBackupDataChanged()
        }
    }

    func forgetSessionAccess() async throws {
        try await withLockedSdkOperation(access: .local) {
            // Local recovery must remain available when SDK construction or authentication is unavailable.
            // A failed key deletion may still have removed the other credential, so invalidate snapshots either way.
            defer {
                resetRuntime()
                markWalletBackupDataChanged()
            }
            try sessionProvider.clearSessionAccess()
        }
    }

    func withWalletWipe<T>(acquireTimeout: Duration? = nil, _ operation: () async throws -> T) async throws -> T {
        if let current = ProfileOperationAdmission.current, profileAdmission.isWalletWipe(current) {
            return try await withSdkWipe(acquireTimeout: acquireTimeout, operation)
        }
        let scope = try profileAdmission.reserve(kind: .walletWipe, id: UUID())
        defer { profileAdmission.release(scope) }
        return try await profileAdmission.withScope(scope, access: .control) {
            try await profileAdmission.drain(before: scope, timeout: acquireTimeout)
            return try await withSdkWipe(acquireTimeout: acquireTimeout, operation)
        }
    }

    private func withSdkWipe<T>(acquireTimeout: Duration?, _ operation: () async throws -> T) async throws -> T {
        try await operationLock.withWalletWipe(acquireTimeout: acquireTimeout) {
            resetRuntime()
            defer {
                sessionProvider.clearLiveSessionAccess()
                resetRuntime()
            }
            return try await operation()
        }
    }

    func clearState() async {
        do {
            try await withLockedSdkOperation(access: .local) {
                resetRuntime()
                markWalletBackupDataChanged()
            }
        } catch {
            Logger.warn("Skipped Paykit state cleanup during wallet wipe", context: "PaykitSdkService")
        }
    }

    nonisolated static func localSecretKey(fromHex secretKeyHex: String) throws -> PubkyLocalSecretKey {
        let hex = secretKeyHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hex.count.isMultiple(of: 2) else {
            throw PaykitError.Identity(code: "invalid_secret_key", context: "Secret key hex has odd length")
        }
        let bytes = hex.hexaData
        guard bytes.count == hex.count / 2 else {
            throw PaykitError.Identity(code: "invalid_secret_key", context: "Secret key hex is invalid")
        }
        return PubkyLocalSecretKey(bytes: bytes)
    }

    nonisolated static func secretKeyHex(from secretKey: PubkyLocalSecretKey) -> String {
        secretKey.exportBytes().hex
    }

    /// Scope a restored session must hold. Sessions from builds before pubky.app profile writes have only this.
    nonisolated static func requiredCapabilities() throws -> String {
        Paykit.paykitAuthorizerSessionCapabilities()
    }

    /// Scope for sessions Bitkit creates: Paykit plus the shared pubky.app profile and its avatar.
    nonisolated static func sessionCapabilities() throws -> String {
        try "\(requiredCapabilities()),\(Paykit.pubkyAppProfileSessionCapabilities())"
    }

    private func handle() throws -> PaykitSdk {
        try profileAdmission.checkCurrent()
        if let sdk {
            return sdk
        }

        let created = try sdkFactory?() ?? PaykitSdk.withPaymentAdapterAndPubkySharedStateAndClientConfig(
            sessionProvider: sessionProvider,
            paymentAdapter: paymentAdapter,
            config: Self.config(),
            pubkyClient: pubkyClientConfig
        )
        sdk = created
        return created
    }

    /// Construction is synchronous on this actor and never joins the authenticated operation queue.
    private func publicHandle() throws -> PaykitSdk {
        let generation = try operationLock.publicReadGeneration()
        if let publicSdk {
            return publicSdk
        }
        let created = try sdkFactory?() ?? PaykitSdk.withPaymentAdapterAndPubkySharedStateAndClientConfig(
            sessionProvider: PaykitSdkSessionProvider(publicOnly: true),
            paymentAdapter: paymentAdapter,
            config: Self.config(),
            pubkyClient: pubkyClientConfig
        )
        guard try operationLock.publicReadGeneration() == generation else { throw PubkyServiceError.identityChanged }
        publicSdk = created
        return created
    }

    private func withPublicRead<T>(
        priority: PaykitPublicReadPriority = .interactive,
        _ read: (PaykitSdk) async throws -> T
    ) async throws -> T {
        try await operationLock.withoutLock {
            let instance = try publicHandle()
            return try await publicReadSlots.withSlot(priority) { try await read(instance) }
        }
    }

    private func withLockedSdkOperation<T>(
        priority: PaykitSdkOperationLock.Priority = .ordered,
        generation: Int? = nil,
        access: ProfileOperationAdmission.Access = .authenticated,
        _ operation: () async throws -> T
    ) async throws -> T {
        try await operationLock.withLock(priority: priority, generation: generation, access: access) {
            let scope = ProfileOperationAdmission.current
            sessionProvider.setAdmissionCheck {
                guard let scope else { throw ProfileRemovalStore.StoreError.changed }
                try self.profileAdmission.validate(scope, access: access)
            }
            defer { sessionProvider.setAdmissionCheck(nil) }
            return try await operation()
        }
    }

    private func withSdk<T>(
        priority: PaykitSdkOperationLock.Priority = .ordered,
        deferDuringPayment: Bool = false,
        operationName: StaticString = #function,
        beforeOperation: () async throws -> Void = {},
        _ operation: (PaykitSdk) async throws -> T
    ) async throws -> T {
        #if DEBUG
            let trace = UUID().uuidString
            let clock = ContinuousClock()
            let started = clock.now
        #endif
        return try await profileAdmission.withOperation {
            let generation = deferDuringPayment ? try operationLock.walletGeneration() : nil
            let instance = deferDuringPayment ? try handle() : nil
            while true {
                if deferDuringPayment {
                    try await profileAdmission.withDetached { try await PaykitPaymentActivity.shared.waitUntilIdle() }
                }
                let result: T? = try await withLockedSdkOperation(priority: priority) {
                    #if DEBUG
                        let admitted = clock.now
                        var outcome = "Failed"
                        defer {
                            Logger.debug(
                                "\(outcome) Paykit operation \(operationName) trace=\(trace) queue=\(started.duration(to: admitted)) work=\(admitted.duration(to: clock.now))",
                                context: "PaykitSdkService"
                            )
                        }
                    #endif
                    if let instance {
                        guard sdk === instance, try operationLock.walletGeneration() == generation else {
                            throw PubkyServiceError.identityChanged
                        }
                        // Release the SDK lock before waiting if payment started while this operation was queued.
                        guard await !PaykitPaymentActivity.shared.isActive else {
                            #if DEBUG
                                outcome = "Deferred"
                            #endif
                            return nil
                        }
                    }
                    try await beforeOperation()
                    do {
                        let value: T? = try await withSdkErrorHandling {
                            #if DEBUG
                                let keyStarted = clock.now
                            #endif
                            try await refreshPaykitKey()
                            #if DEBUG
                                Logger.debug(
                                    "Prepared Paykit key trace=\(trace) duration=\(keyStarted.duration(to: clock.now))",
                                    context: "PaykitSdkService"
                                )
                            #endif
                            try await beforeOperation()
                            try operationLock.checkWipeOwnership()
                            return try await .some(operation(handle()))
                        }
                        #if DEBUG
                            outcome = "Completed"
                        #endif
                        return value
                    } catch OperationDeferral.paymentActive {
                        #if DEBUG
                            outcome = "Deferred"
                        #endif
                        return nil
                    }
                }
                if let result {
                    return result
                }
            }
        }
    }

    private func readRetryingSharedStateBusy<T>(_ read: () async throws -> T) async throws -> T {
        try profileAdmission.checkCurrent()
        do {
            return try await read()
        } catch PaykitError.SharedStateBusy {
            // Acquisition failed before the read ran. Retry only this read, never a payment or uncertain write.
            try await Task.sleep(for: .milliseconds(250))
            try profileAdmission.checkCurrent()
            return try await read()
        }
    }

    private func withSdkErrorHandling<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            invalidatePaykitKeyIfNeeded(after: error)
            throw error
        }
    }

    private func invalidatePaykitKeyIfNeeded(after error: Error) {
        guard case PaykitError.Identity = error else { return }
        // Refresh on the next authenticated operation; never replay a possibly completed write or lower the generation floor.
        cachedPaykitKey = nil
        cachedBackupState = nil
    }

    private func checkMutationAdmission() throws {
        try profileAdmission.checkCurrent()
        try operationLock.checkWipeOwnership()
    }

    private func checkRefreshAdmission(_ priority: PaykitSdkOperationLock.Priority) async throws {
        if priority == .background, await PaykitPaymentActivity.shared.shouldDeferRefresh {
            throw PaykitPaymentRequestError.operationInProgress
        }
        try profileAdmission.checkCurrent()
    }

    private func withStateRevisionTracking<T>(
        priority: PaykitSdkOperationLock.Priority = .ordered,
        deferDuringPayment: Bool = false,
        operationName: StaticString = #function,
        beforeOperation: () async throws -> Void = {},
        admit: () async throws -> Void = {},
        _ operation: (PaykitSdk) async throws -> T
    ) async throws -> T {
        try await withSdk(
            priority: priority, deferDuringPayment: deferDuringPayment, operationName: operationName, beforeOperation: beforeOperation
        ) { sdk in
            try await self.withStateRevisionTracking(sdk: sdk, beforeOperation: {
                try await beforeOperation()
                if deferDuringPayment {
                    guard await !PaykitPaymentActivity.shared.isActive else { throw OperationDeferral.paymentActive }
                    try Task.checkCancellation()
                }
                try await admit()
            }) { try await operation(sdk) }
        }
    }

    private func withStateRevisionTracking<T>(
        sdk: PaykitSdk,
        beforeOperation: () async throws -> Void,
        _ operation: () async throws -> T
    ) async throws -> T {
        return try await Self.withBackupStateRevisionTracking(
            readRevision: {
                #if DEBUG
                    let clock = ContinuousClock()
                    let started = clock.now
                    defer {
                        Logger.debug("Read Paykit backup revision duration=\(started.duration(to: clock.now))", context: "PaykitSdkService")
                    }
                #endif
                return try await self.withSdkErrorHandling { try await sdk.backupStateRevision() }
            },
            readStateRevision: { try sdk.stateRevision() },
            readObservedSnapshot: {
                try sdk.observedBackupStateRevision().map {
                    BackupStateSnapshot(stateRevision: $0.stateRevision, backupRevision: $0.backupRevision)
                }
            },
            cachedSnapshot: cachedBackupState,
            onSnapshot: { self.cachedBackupState = $0 },
            onChange: { self.markWalletBackupDataChanged() },
            beforeOperation: {
                try await beforeOperation()
                try self.checkMutationAdmission()
            },
            operation: operation
        )
    }

    static func withBackupStateRevisionTracking<T>(
        readRevision: () async throws -> String,
        readStateRevision: () throws -> String? = { nil },
        readObservedSnapshot: () throws -> BackupStateSnapshot? = { nil },
        cachedSnapshot: BackupStateSnapshot? = nil,
        onSnapshot: (BackupStateSnapshot?) -> Void = { _ in },
        onChange: () async -> Void,
        beforeOperation: () async throws -> Void = {},
        operation: () async throws -> T
    ) async throws -> T {
        // An intervening SDK read must not replace the last backup comparison baseline.
        let previousRevision: String? = if let cachedSnapshot {
            cachedSnapshot.backupRevision
        } else {
            try? await readRevision()
        }
        // Admission can be deferred after the revision read without marking an unattempted write as uncertain.
        try await beforeOperation()
        let result: T
        do {
            result = try await operation()
        } catch OperationDeferral.paymentActive {
            throw OperationDeferral.paymentActive
        } catch {
            // A failed write can change remote state without advancing the local revision.
            onSnapshot(nil)
            await onChange()
            throw error
        }
        let nextRevision: String?
        let nextSnapshot: BackupStateSnapshot?
        if Task.isCancelled {
            nextRevision = nil
            nextSnapshot = nil
        } else if let observed = try? readObservedSnapshot(),
                  observed.stateRevision == (try? readStateRevision())
        {
            nextRevision = observed.backupRevision
            nextSnapshot = observed
        } else {
            nextRevision = try? await readRevision()
            if let stateRevision = try? readStateRevision(), let nextRevision {
                nextSnapshot = BackupStateSnapshot(stateRevision: stateRevision, backupRevision: nextRevision)
            } else {
                nextSnapshot = nil
            }
        }
        onSnapshot(Task.isCancelled ? nil : nextSnapshot)
        if Task.isCancelled || previousRevision == nil || nextRevision == nil || previousRevision != nextRevision {
            await onChange()
        }
        return result
    }

    private func markWalletBackupDataChanged() {
        backupStateVersion &+= 1
        Self.walletBackupDataChangedSubject.send()
    }

    private func resetRuntime() {
        runtimeGeneration &+= 1
        sdk = nil
        publicSdk = nil
        cachedPaykitKey = nil
        cachedBackupState = nil
    }

    private func refreshPaykitKey(force: Bool = false) async throws {
        if force {
            cachedPaykitKey = nil
            cachedBackupState = nil
        }
        guard let root = try sessionProvider.loadLocalSecretKey() else {
            if cachedPaykitKey != nil {
                cachedBackupState = nil
            }
            cachedPaykitKey = nil
            return
        }
        let publicKey = try Paykit.pubkyPublicKeyFromSecret(localSecretKey: root)
        let savedGeneration = try Keychain.load(key: .paykitKeyGeneration(publicKey: publicKey))
            .map { try JSONDecoder().decode(UInt64.self, from: $0) }
        if let cachedPaykitKey, cachedPaykitKey.publicKey == publicKey, cachedPaykitKey.generation == savedGeneration {
            return
        }
        cachedPaykitKey = nil
        cachedBackupState = nil
        let key = try await paykitKey(for: root)
        try profileAdmission.checkCurrent()
        sessionProvider.setPaykitIdentitySecretKey(key)
        cachedPaykitKey = (publicKey, key.keyGeneration())
    }

    func paykitKeyForAuthorization(secretKeyHex: String) async throws -> PaykitIdentitySecretKey {
        try await withLockedSdkOperation {
            try await withSdkErrorHandling {
                try await paykitKey(for: Self.localSecretKey(fromHex: secretKeyHex))
            }
        }
    }

    private func paykitKey(for root: PubkyLocalSecretKey) async throws -> PaykitIdentitySecretKey {
        let publicKey = try Paykit.pubkyPublicKeyFromSecret(localSecretKey: root)
        let registry = try await handle().paykitAppRegistry(publicKey: publicKey)
        try profileAdmission.checkCurrent()
        // The registry call ignores cancellation, so a wipe may have stopped waiting for it meanwhile.
        try Task.checkCancellation()
        try operationLock.checkWipeOwnership()
        let generation = registry?.keyGeneration ?? 1
        let saved = try Keychain.load(key: .paykitKeyGeneration(publicKey: publicKey))
            .map { try JSONDecoder().decode(UInt64.self, from: $0) }
        guard generation >= (saved ?? 1) else {
            throw PaykitError.Identity(code: "stale_paykit_key_generation", context: "The Paykit App Registry has an older key generation")
        }
        if saved != generation {
            try Keychain.upsert(key: .paykitKeyGeneration(publicKey: publicKey), data: JSONEncoder().encode(generation))
        }
        return try root.derivePaykitIdentitySecretKey(keyGeneration: generation)
    }

    private func persistSessionAccess(_ access: PubkySessionAccess) throws {
        try profileAdmission.checkCurrent()
        guard let sessionData = access.exportSessionSecret().data(using: .utf8) else {
            throw KeychainError.failedToSave
        }
        try recordCredentialWrite(key: .paykitSession, value: sessionData)
        try Keychain.upsert(key: .paykitSession, data: sessionData)

        guard AdoptedPubkyReference.current == nil, let localSecret = access.exportLocalSecretKey() else {
            try recordCredentialWrite(key: .pubkySecretKey, value: nil)
            try Keychain.delete(key: .pubkySecretKey)
            return
        }

        guard let secretData = Self.secretKeyHex(from: localSecret).data(using: .utf8) else {
            throw KeychainError.failedToSave
        }
        try recordCredentialWrite(key: .pubkySecretKey, value: secretData)
        try Keychain.upsert(key: .pubkySecretKey, data: secretData)
    }

    private func activateBootstrapResult(
        _ result: PubkySessionBootstrapResult,
        previousPublicKey: String?
    ) async throws {
        let keys: [KeychainEntryType] = [.paykitSession, .pubkySecretKey]
        let previousValues = try keys.map { try Keychain.load(key: $0) }
        let sdk: PaykitSdk
        let status: IdentityStatus
        do {
            try persistSessionAccess(result.sessionAccess)
            sessionProvider.setLiveSessionAccess(result.sessionAccess)
            resetRuntime()
            try await refreshPaykitKey()
            sdk = try handle()
            try profileAdmission.checkCurrent()
            status = try await sdk.initialize()
            if result.sessionAccess.exportLocalSecretKey() != nil {
                try profileAdmission.checkCurrent()
                _ = try await sdk.publishPaykitNoiseKeyAuthorization()
            }
        } catch {
            var rollbackError: Error?
            for (key, value) in zip(keys, previousValues) {
                do {
                    try recordCredentialWrite(key: key, value: value, localCompletion: true)
                    if let value {
                        try Keychain.upsert(key: key, data: value)
                    } else {
                        try Keychain.delete(key: key)
                    }
                } catch {
                    rollbackError = rollbackError ?? error
                }
            }
            sessionProvider.clearLiveSessionAccess()
            resetRuntime()
            if let rollbackError {
                Logger.error("Credential activation rollback failed: \(rollbackError)", context: "PaykitSdkService")
            }
            markWalletBackupDataChanged()
            if let rollbackError {
                throw PubkyCredentialLocalError(underlyingError: error, cleanupError: rollbackError)
            }
            throw error
        }
        try profileAdmission.checkCurrent()
        let activation = CredentialActivation(publicKey: result.publicKey, previousPublicKey: previousPublicKey,
                                              removesOwnSharedRecord: AdoptedPubkyReference.current != nil || result.sessionAccess
                                                  .exportLocalSecretKey() == nil)
        if let credentialAttempt {
            guard !credentialAttempt.consumed, profileAdmission.owns(credentialAttempt.scope) else { throw ProfileRemovalStore.StoreError.changed }
            credentialAttempt.activation = activation
        } else {
            await PubkyProfileManager.activateCachedIdentity(publicKey: result.publicKey, previousPublicKey: previousPublicKey)
            if activation.removesOwnSharedRecord {
                SharedPubkyKeychain.removeAllOwn()
            }
        }
        await publishAppIfLiveSessionAvailable(using: sdk, status: status)
        startIdentityRepublish(publicKey: result.publicKey)
    }

    private func publishAppIfLiveSessionAvailable(using sdk: PaykitSdk, status: IdentityStatus) async {
        do {
            var capabilities = appCapabilities(for: status)
            guard capabilities.privatePayments else { return }
            capabilities.privatePayments = UserDefaults.standard.bool(forKey: PrivatePaykitService.publishingEnabledKey)
            try profileAdmission.checkCurrent()
            _ = try await sdk.publishPaykitApp(displayName: "Bitkit", capabilities: capabilities)
        } catch {
            invalidatePaykitKeyIfNeeded(after: error)
            Logger.warn("Failed to publish Paykit app: \(error)", context: "PaykitSdkService")
        }
    }

    private func appCapabilities(for status: IdentityStatus?) -> Paykit.PaykitAppCapabilities {
        Paykit.PaykitAppCapabilities(
            privatePayments: status?.capability == .privateLinkCapable,
            paymentRequests: status?.capability == .privateLinkCapable,
            receipts: status?.capability == .privateLinkCapable,
            outgoingPayments: true
        )
    }

    private func cachedIdentityPublicKey() async throws -> String? {
        // Read cached identity metadata without restoring the grant we are about to replace.
        sessionProvider.suspendStoredSessionAccess()
        defer { sessionProvider.resumeStoredSessionAccess() }
        if sdk == nil {
            sdk = try sdkFactory?()
        }
        return try await sdk?.identityStatus()?.publicKey
    }

    /// Throws `identityChanged` unless `expectedIdentity` is the identity `sdk` is signed in as. Run it inside the locked
    /// operation it guards: sign-in and sign-out also take `operationLock`, so neither can land between this
    /// check and the guarded read or write.
    private nonisolated static func requireSignedInIdentity(_ expectedIdentity: String, in sdk: PaykitSdk) async throws {
        let signedInIdentity = try await sdk.identityStatus()?.publicKey
        if let scope = ProfileOperationAdmission.current {
            try scope.admission.validate(scope)
        }
        guard PubkyPublicKeyFormat.matches(signedInIdentity, expectedIdentity) else {
            throw PubkyServiceError.identityChanged
        }
    }

    nonisolated static func shouldDeferStaleSession(error: Error, hasStoredSession: Bool) -> Bool {
        guard hasStoredSession,
              case let PaykitError.Identity(_, context) = error
        else {
            return false
        }

        return context == "restore Pubky grant session from platform provider"
    }

    private func bootstrap() throws -> PubkySessionBootstrap {
        if let cachedBootstrap {
            return cachedBootstrap
        }
        let bootstrap = try bootstrapFactory(Self.clientID, pubkyClientConfig)
        cachedBootstrap = bootstrap
        return bootstrap
    }

    func approvalBootstrap(authUrl: String, approvedClientID: String) throws -> PubkySessionBootstrap {
        let requestClientID = try Paykit.parsePubkyAuthUrl(authUrl: authUrl).clientId
        guard !approvedClientID.isEmpty, approvedClientID == requestClientID else {
            throw AppError(
                message: "pubky_auth__invalid_request",
                debugMessage: "Approved Pubky client ID does not match auth request"
            )
        }
        return try bootstrapFactory(requestClientID, pubkyClientConfig)
    }

    nonisolated static func makePubkyClientConfig(localTestnetHost: String?) -> Paykit.PubkyClientConfig {
        var config = Paykit.defaultPubkyClientConfig()
        config.localTestnetHost = localTestnetHost
        return config
    }

    private nonisolated static func config() throws -> PaykitSdkConfig {
        var config = try Paykit.defaultConfig(appId: appId)
        config.publicContactSharing = .privateOnly
        return config
    }

    nonisolated static var clientID: String {
        switch Env.network {
        case .bitcoin: "bitkit.to"
        default: "staging.bitkit.to"
        }
    }
}

final class PaykitSdkOperationLock: @unchecked Sendable {
    enum Priority {
        case ordered
        case interactive
        case background
    }

    private enum Waiter {
        case uncancellable(Priority, CheckedContinuation<Bool, Never>)
        case cancellable(UUID, Priority, CheckedContinuation<Void, Error>)

        var priority: Priority {
            switch self {
            case let .uncancellable(priority, _), let .cancellable(_, priority, _): priority
            }
        }
    }

    private let profileAdmission: ProfileOperationAdmission
    private let maxInteractiveBypasses = 3
    private let lock = NSLock()
    private var isLocked = false
    private var waiters: [Waiter] = []
    private var interactiveBypasses = 0
    private var generation = 0
    private var isWiping = false
    private var activeWipeID: UUID?
    @TaskLocal private static var walletWipeOwner: UUID?

    #if DEBUG
        private let beforeAcquireForTesting: (@Sendable () async -> Void)?

        init(profileAdmission: ProfileOperationAdmission = .shared, beforeAcquireForTesting: (@Sendable () async -> Void)? = nil) {
            self.profileAdmission = profileAdmission
            self.beforeAcquireForTesting = beforeAcquireForTesting
        }
    #else
        init(profileAdmission: ProfileOperationAdmission = .shared) {
            self.profileAdmission = profileAdmission
        }
    #endif

    func withLock<T>(
        priority: Priority = .ordered,
        generation expectedGeneration: Int? = nil,
        access: ProfileOperationAdmission.Access = .authenticated,
        _ operation: () async throws -> T
    ) async throws -> T {
        return try await profileAdmission.withOperation(access: access) {
            if try isWipeOwned() {
                return try await operation()
            }
            let admittedGeneration = try admit()
            #if DEBUG
                await beforeAcquireForTesting?()
            #endif
            guard await acquire(priority: priority, generation: admittedGeneration) else { throw wipeError() }
            defer { release() }
            try validate(expectedGeneration ?? admittedGeneration)
            try profileAdmission.checkCurrent(access: access)
            try Task.checkCancellation()
            return try await operation()
        }
    }

    func withLocalCompletion<T>(scope: ProfileOperationAdmission.Scope, generation expected: Int, _ operation: () throws -> T) async throws -> T {
        try profileAdmission.validateLocalCompletion(scope)
        guard await acquire(priority: .ordered, generation: expected, isLocalCompletion: true) else { throw wipeError() }
        defer { release() }
        try profileAdmission.validateLocalCompletion(scope)
        try lock.withLock {
            guard !isWiping, generation == expected else { throw wipeError() }
        }
        return try operation()
    }

    func walletGeneration() throws -> Int {
        try admit()
    }

    func publicReadGeneration() throws -> Int {
        if try isWipeOwned() {
            return lock.withLock { generation }
        }
        return try admit()
    }

    /// Runs `operation` without the lock but under the wallet wipe admission of `withLock`: it is rejected while a wipe
    /// is in progress. A wipe cannot drain work that does not hold the lock, so a result that a wipe overtakes is
    /// discarded and the caller gets the wipe error instead.
    func withoutLock<T>(_ operation: () async throws -> T) async throws -> T {
        if try isWipeOwned() {
            return try await operation()
        }
        let admittedGeneration = try admit()
        try Task.checkCancellation()
        let result = try await operation()
        try validate(admittedGeneration)
        try Task.checkCancellation()
        return result
    }

    /// With `acquireTimeout`, throws `WipeWaitTimeoutError` without running `operation` when Paykit work already holding the
    /// lock has not drained by then.
    func withWalletWipe<T>(acquireTimeout: Duration? = nil, _ operation: () async throws -> T) async throws -> T {
        let wipeID = try beginWipe()
        defer { endWipe() }
        if let acquireTimeout {
            try await acquire(within: acquireTimeout)
        } else {
            _ = await acquire(priority: .ordered)
        }
        defer { release() }
        try Task.checkCancellation()
        return try await Self.$walletWipeOwner.withValue(wipeID) {
            try await operation()
        }
    }

    /// Throws once the wipe that started this work has ended or given up on it, so work a wipe abandoned at a deadline
    /// cannot write state or reach the next wallet's runtime when it resumes.
    func checkWipeOwnership() throws {
        _ = try isWipeOwned()
    }

    private func isWipeOwned() throws -> Bool {
        guard let owner = Self.walletWipeOwner else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard isWiping, activeWipeID == owner else { throw wipeError() }
        return true
    }

    private func admit() throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !isWiping, !profileAdmission.isWalletWiping else { throw wipeError() }
        return generation
    }

    private func validate(_ admittedGeneration: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isWiping, !profileAdmission.isWalletWiping, generation == admittedGeneration else { throw wipeError() }
    }

    private func beginWipe() throws -> UUID {
        lock.lock()
        defer { lock.unlock() }
        guard !isWiping else { throw wipeError() }
        isWiping = true
        generation += 1
        let wipeID = UUID()
        activeWipeID = wipeID
        return wipeID
    }

    private func endWipe() {
        lock.lock()
        isWiping = false
        activeWipeID = nil
        lock.unlock()
    }

    private func wipeError() -> PaykitError {
        .Storage(code: "wallet_wipe_in_progress", context: "Paykit operation interrupted by wallet wipe")
    }

    /// Leaves the queue as soon as the caller is cancelled and never runs `operation` for a cancelled caller,
    /// so an abandoned read cannot take the lock ahead of work queued after it.
    func withCancellableLock<T>(_ operation: () async throws -> T) async throws -> T {
        if try isWipeOwned() {
            return try await operation()
        }
        let admittedGeneration = try admit()
        #if DEBUG
            await beforeAcquireForTesting?()
        #endif
        try await acquireCancellable(generation: admittedGeneration)
        defer { release() }
        try validate(admittedGeneration)
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire(priority: Priority, generation expectedGeneration: Int? = nil, isLocalCompletion: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            // Recheck while inserting: an old outer owner must not queue behind a wipe draining it.
            if let expectedGeneration, isWiping || (!isLocalCompletion && profileAdmission.isWalletWiping) || generation != expectedGeneration {
                lock.unlock()
                continuation.resume(returning: false)
            } else if isLocked {
                waiters.append(.uncancellable(priority, continuation))
                lock.unlock()
            } else {
                isLocked = true
                lock.unlock()
                continuation.resume(returning: true)
            }
        }
    }

    private func acquire(within timeout: Duration) async throws {
        let id = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if isLocked {
                waiters.append(.cancellable(id, .ordered, continuation))
                lock.unlock()
                Task { [self] in
                    try? await Task.sleep(for: timeout)
                    removeWaiter(id: id)?.resume(throwing: WipeWaitTimeoutError(wait: "Paykit"))
                }
            } else {
                isLocked = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    private func acquireCancellable(generation admittedGeneration: Int) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if isWiping || profileAdmission.isWalletWiping || generation != admittedGeneration {
                    lock.unlock()
                    continuation.resume(throwing: wipeError())
                } else if isLocked {
                    waiters.append(.cancellable(id, .ordered, continuation))
                    lock.unlock()
                } else {
                    isLocked = true
                    lock.unlock()
                    continuation.resume()
                }
            }
        } onCancel: {
            removeWaiter(id: id)?.resume(throwing: CancellationError())
        }
    }

    private func removeWaiter(id: UUID) -> CheckedContinuation<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = waiters.firstIndex(where: {
                  if case let .cancellable(waiterID, _, _) = $0 {
                      return waiterID == id
                  }
                  return false
              }),
              case let .cancellable(_, _, continuation) = waiters.remove(at: index)
        else { return nil }
        return continuation
    }

    private func release() {
        let nextWaiter: Waiter?
        lock.lock()
        if waiters.isEmpty {
            isLocked = false
            interactiveBypasses = 0
            nextWaiter = nil
        } else {
            // Ordered work is a barrier: priority must not cross identity changes, cleanup, or other mutations.
            let interactiveIndex = waiters.prefix { $0.priority != .ordered }.firstIndex { $0.priority == .interactive }
            let index = interactiveBypasses < maxInteractiveBypasses ? (interactiveIndex ?? waiters.startIndex) : waiters.startIndex
            interactiveBypasses = index == waiters.startIndex ? 0 : interactiveBypasses + 1
            nextWaiter = waiters.remove(at: index)
        }
        lock.unlock()
        switch nextWaiter {
        case let .uncancellable(_, continuation):
            continuation.resume(returning: true)
        case let .cancellable(_, _, continuation):
            continuation.resume()
        case nil:
            break
        }
    }

    #if DEBUG
        var waiterCountForTesting: Int {
            lock.lock()
            defer { lock.unlock() }
            return waiters.count
        }
    #endif
}

/// Caps concurrent operations. A freed slot goes to the oldest interactive waiter, or to the oldest bulk waiter when no
/// interactive one is queued, so bulk work already waiting never delays an interactive read that arrives after it.
/// Waiters leave the queue as soon as their task is cancelled, without taking a slot, so an abandoned read never runs
/// ahead of work queued after it.
final class PaykitSdkReadLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let maxConcurrent: Int
    private var inFlight = 0
    private var waiters: [(id: UUID, priority: PaykitPublicReadPriority, continuation: CheckedContinuation<Void, Error>)] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = maxConcurrent
    }

    func withSlot<T>(priority: PaykitPublicReadPriority = .interactive, _ operation: () async throws -> T) async throws -> T {
        try await acquire(priority: priority)
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire(priority: PaykitPublicReadPriority) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if inFlight < maxConcurrent {
                    inFlight += 1
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append((id, priority, continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            removeWaiter(id: id)?.resume(throwing: CancellationError())
        }
    }

    private func removeWaiter(id: UUID) -> CheckedContinuation<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
        return waiters.remove(at: index).continuation
    }

    /// Hands the slot straight to the next waiter instead of freeing it, so a newcomer cannot take it first.
    private func release() {
        lock.lock()
        guard !waiters.isEmpty else {
            inFlight -= 1
            lock.unlock()
            return
        }
        let index = waiters.firstIndex { $0.priority == .interactive } ?? waiters.startIndex
        let next = waiters.remove(at: index)
        lock.unlock()
        next.continuation.resume()
    }

    #if DEBUG
        var waiterCountForTesting: Int {
            lock.lock()
            defer { lock.unlock() }
            return waiters.count
        }
    #endif
}

/// Slots for the public read lane. Every read holds one of `readCap` read slots while it runs. A bulk read first takes
/// one of `bulkCap` bulk slots, so bulk work holds at most `bulkCap` read slots and the rest stay free for interactive
/// reads. A freed read slot goes to a queued interactive read before any bulk read queued for one, so bulk reads wait
/// while interactive reads keep every read slot busy. A bulk read takes its bulk slot before its read slot and never
/// waits for a bulk slot while holding a read slot, so the two limiters cannot deadlock. Each limiter keeps arrival
/// order within a priority and leaves the queue on cancellation.
final class PaykitPublicReadSlots: Sendable {
    private let readSlots: PaykitSdkReadLimiter
    private let bulkSlots: PaykitSdkReadLimiter

    init(readCap: Int = 6, bulkCap: Int = 4) {
        readSlots = PaykitSdkReadLimiter(maxConcurrent: readCap)
        bulkSlots = PaykitSdkReadLimiter(maxConcurrent: bulkCap)
    }

    func withSlot<T>(_ priority: PaykitPublicReadPriority, _ operation: () async throws -> T) async throws -> T {
        switch priority {
        case .interactive:
            return try await readSlots.withSlot(operation)
        case .bulk:
            return try await bulkSlots.withSlot {
                try await readSlots.withSlot(priority: .bulk, operation)
            }
        }
    }

    #if DEBUG
        var readWaiterCountForTesting: Int {
            readSlots.waiterCountForTesting
        }
    #endif
}

extension PublicPaykitService.Endpoint {
    var paykitPublicReceivingDetail: PublicReceivingDetail {
        PublicReceivingDetail(
            identifier: methodId.rawValue,
            payload: PaymentPayload(text: rawPayload)
        )
    }
}

final class PaykitSdkSessionProvider: SdkPubkySessionProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let loadSessionSecret: () throws -> String?
    private let loadLocalCredential: () throws -> Data?
    private let loadAdoptedReference: () throws -> AdoptedReference?
    private let loadAdoptedCredential: (AdoptedReference?) throws -> AdoptedCredential?
    private let deleteKeychainValue: (KeychainEntryType) throws -> Void
    private var liveSessionAccess: PubkySessionAccess?
    private var paykitIdentitySecretKey: PaykitIdentitySecretKey?
    private var accessRevision = UUID()
    private var grantRevision = UUID()
    private var grantAdmissions: [UUID: PubkyGrantLogout] = [:]
    private var isStoredSessionAccessSuspended = false
    private let publicOnly: Bool
    private var admissionCheck: (() throws -> Void)?

    init(
        publicOnly: Bool = false,
        loadSessionSecret: @escaping () throws -> String? = { try Keychain.loadString(key: .paykitSession) },
        loadLocalCredential: @escaping () throws -> Data? = { try Keychain.load(key: .pubkySecretKey) },
        loadAdoptedReference: @escaping () throws -> AdoptedReference? = { try AdoptedReference.load() },
        loadAdoptedCredential: @escaping (AdoptedReference?) throws -> AdoptedCredential? = { try AdoptedCredential.load(reference: $0) },
        deleteKeychainValue: @escaping (KeychainEntryType) throws -> Void = { try Keychain.delete(key: $0) }
    ) {
        self.publicOnly = publicOnly
        self.loadSessionSecret = loadSessionSecret
        self.loadLocalCredential = loadLocalCredential
        self.loadAdoptedReference = loadAdoptedReference
        self.loadAdoptedCredential = loadAdoptedCredential
        self.deleteKeychainValue = deleteKeychainValue
    }

    func setAdmissionCheck(_ check: (() throws -> Void)?) {
        lock.withLock { admissionCheck = check }
    }

    private func checkAdmission() throws {
        let check = lock.withLock { admissionCheck }
        try check?()
    }

    private func validateAdmission() throws {
        do { try checkAdmission() }
        catch {
            // UniFFI callback errors must belong to its declared error type.
            throw PaykitError.Storage(code: "profile_operation_unavailable", context: "The original profile operation is no longer admitted")
        }
    }

    func setLiveSessionAccess(_ access: PubkySessionAccess) {
        lock.lock()
        invalidateGrantAdmissions()
        liveSessionAccess = access
        paykitIdentitySecretKey = access.exportPaykitIdentitySecretKey()
        lock.unlock()
    }

    func clearLiveSessionAccess() {
        lock.lock()
        invalidateGrantAdmissions()
        liveSessionAccess = nil
        paykitIdentitySecretKey = nil
        lock.unlock()
    }

    func loadSessionAccess() throws -> PubkySessionAccess? {
        guard !publicOnly else { return nil }
        try validateAdmission()
        return try paykitStorageCallback(code: "session_load_failed") {
            lock.lock()
            defer { lock.unlock() }

            guard !isStoredSessionAccessSuspended, let sessionSecret = try loadSessionSecret(), !sessionSecret.isEmpty else {
                return nil
            }

            let liveAccess = liveSessionAccess

            if liveAccess?.exportSessionSecret() == sessionSecret {
                return liveAccess
            }

            let access = try PubkySessionAccess(
                clientId: PaykitSdkService.clientID,
                sessionSecret: sessionSecret,
                localSecretKey: readLocalSecretKey(),
                paykitIdentitySecretKey: paykitIdentitySecretKey
            )
            invalidateGrantAdmissions()
            liveSessionAccess = access
            return access
        }
    }

    func publicStorageAvailable() throws -> Bool {
        true
    }

    func canDeferStaleSession(error: Error) throws -> Bool {
        let hasStoredSession = try loadSessionSecret()?.isEmpty == false
        return PaykitSdkService.shouldDeferStaleSession(error: error, hasStoredSession: hasStoredSession)
    }

    func suspendStoredSessionAccess() {
        lock.lock()
        invalidateGrantAdmissions()
        liveSessionAccess = nil
        isStoredSessionAccessSuspended = true
        lock.unlock()
    }

    func resumeStoredSessionAccess() {
        lock.lock()
        isStoredSessionAccessSuspended = false
        lock.unlock()
    }

    func clearSessionAccess() throws {
        guard !publicOnly else {
            throw PaykitError.Storage(code: "profile_operation_unavailable", context: "Public reads cannot clear credentials")
        }
        try validateAdmission()
        try paykitStorageCallback(code: "session_clear_failed") {
            clearLiveSessionAccess()
            try PubkySessionAccessTeardown.clear(deleteKeychainValue: deleteKeychainValue)
        }
    }

    func loadLocalSecretKey() throws -> PubkyLocalSecretKey? {
        guard !publicOnly else { return nil }
        try validateAdmission()
        return try readLocalSecretKey()
    }

    private func readLocalSecretKey() throws -> PubkyLocalSecretKey? {
        guard let secretKeyHex = PubkyProfileManager.activeSecretKeyHex() else {
            return nil
        }

        return try PaykitSdkService.localSecretKey(fromHex: secretKeyHex)
    }

    func setPaykitIdentitySecretKey(_ key: PaykitIdentitySecretKey) {
        lock.lock()
        defer { lock.unlock() }
        invalidateGrantAdmissions()
        liveSessionAccess = liveSessionAccess?.withPaykitIdentitySecretKey(key: key)
        paykitIdentitySecretKey = key
    }

    private func invalidateGrantAdmissions() {
        accessRevision = UUID()
        revokeRemoteCaptures()
    }

    private func revokeRemoteCaptures() {
        grantRevision = UUID()
        let admissions = Array(grantAdmissions.values)
        grantAdmissions.removeAll()
        // Native revocation only changes its cancellation flag; it does not call this provider.
        admissions.forEach { $0.revokeAdmission() }
    }

    struct AdoptedReference: Equatable, Sendable {
        let sourceApp: String
        let publicKey: String

        static func load(defaults: UserDefaults = .standard) throws -> AdoptedReference? {
            let source = defaults.object(forKey: AdoptedPubkyReference.sourceAppKey)
            let key = defaults.object(forKey: AdoptedPubkyReference.pubkyKey)
            guard source != nil || key != nil else { return nil }
            guard let source = source as? String, !source.isEmpty, let key = key as? String, !key.isEmpty
            else { throw ProfileRemovalStore.StoreError.changed }
            return AdoptedReference(sourceApp: source, publicKey: key)
        }
    }

    struct AdoptedCredential: Equatable, Sendable {
        let sourceApp: String
        let publicKey: String
        let secret: String
        var reference: AdoptedReference {
            AdoptedReference(sourceApp: sourceApp, publicKey: publicKey)
        }

        static func load(defaults: UserDefaults = .standard,
                         readSecret: (String, String) throws -> String? = { try SharedPubkyKeychain.readSecret(sourceApp: $0, pubky: $1) }) throws
            -> AdoptedCredential?
        {
            try load(reference: AdoptedReference.load(defaults: defaults), readSecret: readSecret)
        }

        static func load(reference: AdoptedReference?,
                         readSecret: (String, String) throws -> String? = { try SharedPubkyKeychain.readSecret(sourceApp: $0, pubky: $1) }) throws
            -> AdoptedCredential?
        {
            guard let reference else { return nil }
            guard let secret = try readSecret(reference.sourceApp, reference.publicKey) else { throw ProfileRemovalStore.StoreError.changed }
            return AdoptedCredential(sourceApp: reference.sourceApp, publicKey: reference.publicKey, secret: secret)
        }
    }

    final class OriginalAccess: @unchecked Sendable {
        fileprivate var revision: UUID
        fileprivate let grantRevision: UUID
        fileprivate var session: String?
        fileprivate var localCredential: Data?
        fileprivate let adoptedCredential: AdoptedCredential?

        fileprivate init(revision: UUID, grantRevision: UUID, session: String, localCredential: Data?, adoptedCredential: AdoptedCredential?) {
            self.revision = revision
            self.grantRevision = grantRevision
            self.session = session
            self.localCredential = localCredential
            self.adoptedCredential = adoptedCredential
        }
    }

    func captureOriginalAccess(expectedOwner: String) throws -> OriginalAccess {
        try validateAdmission()
        return try lock.withLock {
            guard !publicOnly, !isStoredSessionAccessSuspended, let secret = try loadSessionSecret(), !secret.isEmpty,
                  liveSessionAccess?.exportSessionSecret() == secret else { throw ProfileRemovalStore.StoreError.changed }
            let local = try loadLocalCredential()
            let reference = try loadAdoptedReference()
            let adopted = try loadAdoptedCredential(reference)
            guard reference == adopted?.reference else { throw ProfileRemovalStore.StoreError.changed }
            let selectedSecret: String?
            if let local, !local.isEmpty {
                guard let value = String(data: local, encoding: .utf8), !value.isEmpty else { throw ProfileRemovalStore.StoreError.changed }
                selectedSecret = value
            } else {
                selectedSecret = adopted?.secret
            }
            if let selectedSecret {
                let owner = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: selectedSecret)
                guard PubkyPublicKeyFormat.matches(owner, expectedOwner) else { throw ProfileRemovalStore.StoreError.changed }
            }
            return OriginalAccess(revision: accessRevision, grantRevision: grantRevision, session: secret,
                                  localCredential: local, adoptedCredential: adopted)
        }
    }

    func validateOriginalAccess(_ access: OriginalAccess) throws {
        try validateOriginalAdmission(access)
        try lock.withLock { try requireOriginalAccess(access) }
    }

    private func validateOriginalAdmission(_ access: OriginalAccess) throws {
        do { try checkAdmission() }
        catch {
            if !(error is CancellationError) {
                lock.withLock { invalidateOriginalGrant(access) }
            }
            throw error
        }
    }

    /// Called with the provider lock held. An old failure cannot retire captures from a newer epoch.
    private func invalidateOriginalAccess(_ access: OriginalAccess) {
        if accessRevision == access.revision {
            invalidateGrantAdmissions()
        }
    }

    private func invalidateOriginalGrant(_ access: OriginalAccess) {
        if accessRevision == access.revision, grantRevision == access.grantRevision {
            revokeRemoteCaptures()
        }
    }

    private func requireOriginalAccess(_ access: OriginalAccess) throws {
        try requireOwnedOriginalAccess(access)
        do {
            guard grantRevision == access.grantRevision else { throw ProfileRemovalStore.StoreError.changed }
            let adopted = try loadAdoptedCredential(access.adoptedCredential?.reference)
            guard adopted?.reference == access.adoptedCredential?.reference else {
                invalidateOriginalAccess(access)
                throw ProfileRemovalStore.StoreError.changed
            }
            guard adopted == access.adoptedCredential else { throw ProfileRemovalStore.StoreError.changed }
        } catch {
            if !(error is CancellationError) {
                invalidateOriginalGrant(access)
            }
            throw error
        }
    }

    private func requireOwnedOriginalAccess(_ access: OriginalAccess) throws {
        do {
            guard !publicOnly, !isStoredSessionAccessSuspended, accessRevision == access.revision,
                  try loadSessionSecret() == access.session, try loadLocalCredential() == access.localCredential,
                  try loadAdoptedReference() == access.adoptedCredential?.reference else { throw ProfileRemovalStore.StoreError.changed }
        } catch {
            if !(error is CancellationError) {
                invalidateOriginalAccess(access)
            }
            throw error
        }
    }

    func registerGrantLogout(_ logout: PubkyGrantLogout, access: OriginalAccess) throws -> UUID {
        try lock.withLock {
            try requireOriginalAccess(access)
            let id = UUID()
            grantAdmissions[id] = logout
            return id
        }
    }

    func unregisterGrantLogout(_ id: UUID) {
        _ = lock.withLock { grantAdmissions.removeValue(forKey: id) }
    }

    func clearOriginalAccess(_ access: OriginalAccess) throws {
        try validateOriginalAdmission(access)
        try lock.withLock {
            try requireOwnedOriginalAccess(access)
            invalidateGrantAdmissions()
            access.revision = accessRevision
            liveSessionAccess = nil
            paykitIdentitySecretKey = nil
            do { try deleteKeychainValue(.paykitSession) }
            catch {
                access.session = failedEraseValue(access, expected: access.session, load: loadSessionSecret)
                throw error
            }
            access.session = nil
            try requireOwnedOriginalAccess(access)
            do { try deleteKeychainValue(.pubkySecretKey) }
            catch {
                access.localCredential = failedEraseValue(access, expected: access.localCredential, load: loadLocalCredential)
                throw error
            }
            access.localCredential = nil
            try requireOwnedOriginalAccess(access)
        }
    }

    private func failedEraseValue<T: Equatable>(_ access: OriginalAccess, expected: T?, load: () throws -> T?) -> T? {
        do {
            let observed = try load()
            guard observed == nil || observed == expected else {
                invalidateOriginalAccess(access)
                return expected
            }
            return observed
        } catch {
            if !(error is CancellationError) {
                invalidateOriginalAccess(access)
            }
            return expected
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

private final class PaykitSdkPaymentAdapter: SdkPaymentAdapter, @unchecked Sendable {
    func currentPublicReceivingDetails() throws -> [PublicReceivingDetail] {
        []
    }

    func currentPrivateReceivingDetails(counterparty _: String) throws -> [PrivateReceivingDetail] {
        []
    }

    func reservePrivateReceivingDetails(
        counterparty _: String
    ) throws -> PrivateReceivingDetailReservationResponse {
        PrivateReceivingDetailReservationResponse(kind: .useCurrentReceivingDetails, reservations: [])
    }

    func cancelPrivateReceivingDetailReservation(cancellation _: PrivatePaymentEndpointReservationCancellation) throws {
        // Keeping unused reserved addresses/invoices out of reusable receive pools is safer than reusing leaked details.
    }

    func selectPublicPaymentEndpointIds(request: PublicPaymentEndpointSelectionRequest) throws -> [String] {
        let parsed = request.candidates.compactMap { candidate -> (id: String, endpoint: PublicPaykitService.Endpoint)? in
            guard let endpoint = PublicPaykitService.parseEndpoint(candidate: candidate) else {
                return nil
            }
            return (candidate.candidateId, endpoint)
        }

        return PublicPaykitService.MethodId.payablePreferenceOrder.flatMap { methodId in
            parsed.compactMap { $0.endpoint.methodId == methodId ? $0.id : nil }
        }
    }

    func buildPublicPaymentTarget(endpoint: PublicPaymentEndpointCandidate) throws -> PaymentTarget {
        PaymentTarget(payload: endpoint.payload)
    }

    func selectPrivatePaymentEndpointIds(request: PrivatePaymentEndpointSelectionRequest) throws -> [String] {
        let parsed = request.candidates.compactMap { candidate -> (id: String, endpoint: PublicPaykitService.Endpoint)? in
            guard let endpoint = PublicPaykitService.parseEndpoint(candidate: candidate) else {
                return nil
            }
            return (candidate.candidateId, endpoint)
        }

        return PublicPaykitService.MethodId.payablePreferenceOrder.flatMap { methodId in
            parsed.compactMap { $0.endpoint.methodId == methodId ? $0.id : nil }
        }
    }

    func buildPrivatePaymentTarget(endpoint: PrivatePaymentEndpointCandidate) throws -> PaymentTarget {
        PaymentTarget(payload: endpoint.payload)
    }
}

func paykitStorageCallback<T>(code: String, operation: () throws -> T) throws -> T {
    do {
        return try operation()
    } catch let error as PaykitError {
        throw error
    } catch {
        throw PaykitError.Storage(code: code, context: "Platform Paykit storage operation failed")
    }
}

struct PubkyCredentialLocalError: Error {
    let underlyingError: Error
    var cleanupError: Error?

    static func isLocalFailure(_ error: Error) -> Bool {
        if error is PubkyCredentialLocalError || error is KeychainError {
            return true
        }
        if case let PaykitError.Storage(code, _) = error {
            return ["session_load_failed", "session_clear_failed", "profile_operation_unavailable"].contains(code)
        }
        return false
    }
}
