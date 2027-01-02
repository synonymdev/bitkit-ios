import BitkitCore
import Combine
import Foundation
import os
import SwiftUI

enum PubkyAuthState: Equatable {
    case idle
    case authenticated
}

private enum PubkyProfileManagerError: LocalizedError {
    case avatarEncodingFailed

    var errorDescription: String? {
        switch self {
        case .avatarEncodingFailed:
            return "Failed to encode avatar image"
        }
    }
}

enum PubkySignupError: Error {
    case alreadySignedIn
    case inProgress
}

/// Counts the choice-screen loads still waiting on one Ring row lookup, starting with the load that started it. A load
/// leaves from its cancellation handler, which runs off the main actor, so the count is locked.
private final class RingIdentityLookupLoaders: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 1

    /// Fails once every load has left, since the lookup is then being cancelled.
    func join() -> Bool {
        lock.withLock {
            guard count > 0 else { return false }
            count += 1
            return true
        }
    }

    /// True for the last load to leave, which cancels the lookup.
    func leave() -> Bool {
        lock.withLock {
            count -= 1
            return count == 0
        }
    }
}

@MainActor
class PubkyProfileManager: ObservableObject {
    enum SessionInitializationResult: Equatable {
        case noSession
        case restored(publicKey: String)
        case restorationDeferred
        case restorationFailed
        /// The identity's shared Paykit state was saved by a newer Paykit, so only an app update can restore it.
        case restorationNeedsUpdate
        /// Pubky Ring removed Bitkit from the pubky, so only the user connects it again. The user isn't told yet while it `isNew`.
        case removedByRing(isNew: Bool)
        /// The session of a pubky made in Bitkit was refused and only Ring brings one again. The pubky stays signed in.
        case awaitingRing(publicKey: String)
    }

    typealias RemoteProfileResolver = @Sendable (String) async throws -> PubkyProfile
    typealias ProfilePublisher = @Sendable (_ profile: PubkyProfileData, _ expectedIdentity: String?) async throws -> Void
    typealias SavedProfile = @Sendable (_ saveId: UUID) async -> PubkyProfile?
    /// A profile stored ahead of its picture, with the tags its form goes on from and those still unsure.
    typealias StoredBeforePicture = (_ stored: PubkyProfile, _ baseTags: [String]?, _ triedTags: Set<String>) -> Void
    typealias AvatarUploader = @Sendable (_ jpegData: Data, _ expectedIdentity: String?) async throws -> String
    typealias HeldCopyWriter = @Sendable (_ publicKey: String) async -> Void
    typealias ProfileDeleter = @Sendable (_ expectedIdentity: String) async throws -> Void
    typealias DeletionCheck = @Sendable (_ endsSubscriptions: Bool) async throws -> Void
    typealias ListTakeBack = @Sendable () async throws -> Void
    typealias ListReturn = @Sendable () async -> Void

    private enum SessionInitializationMode {
        case userVisible
        case automaticRecovery
    }

    /// A remote read of the signed-in profile. It applies its result only while `profileWriteGeneration` still equals
    /// `generation`.
    private struct ProfileRead {
        enum Kind {
            case load
            case reusedRingProfileRefresh(adoptionRevision: UUID)
        }

        /// Counts the reads in the order they begin.
        let number: Int
        let kind: Kind
        let publicKey: String
        let generation: Int
    }

    @Published var authState: PubkyAuthState = .idle
    @Published var profile: PubkyProfile?
    @Published var publicKey: String?
    @Published private var readOnlyProfile: (publicKey: String, profile: PubkyProfile?, revision: UUID)?
    @Published var isLoadingProfile = false
    @Published private(set) var isRestoringSession = false
    @Published private(set) var isDeletingProfile = false
    @Published var isInitialized = false
    @Published var initializationErrorMessage: String?
    @Published var sessionRestorationFailed = false
    @Published var sessionRestorationNeedsUpdate = false
    /// Retrying cannot read state saved by a newer Paykit, so the retry loop stops once a restore finds it and Profile shows why.
    @Published private(set) var restorationNeedsUpdate = false
    /// Pubky Ring removed Bitkit from the saved pubky: no restore signs in until the user connects it again.
    @Published private(set) var isRemovedByRing = false
    /// Foreground polling restores the saved session every minute, so each saved identity asks for the update once.
    private var updatePromptRevision: UUID?
    @Published var adoptedSourceLost = false
    @Published private(set) var cachedName: String?
    @Published private(set) var cachedImageUri: String?
    /// The pubky the cached name and avatar were written for. Nil for a cache written before the owner was stored.
    @Published private var cachedProfileOwner: String?
    @Published private(set) var isProfileSetupPending: Bool
    /// Public profiles found for the Pubky Ring rows on the choice screen, keyed by normalized pubky. Display-only.
    @Published private(set) var ringIdentityProfiles: [String: PubkyProfile] = [:]
    /// Ring rows whose lookup is still running, keyed like `ringIdentityProfiles`. A stopped lookup leaves without waiting
    /// for its task to end.
    @Published private(set) var ringIdentityLookupsInFlight: Set<String> = []
    /// Covers a Ring adoption from before its reference is written, which already makes `hasExistingIdentity` true, until
    /// it succeeds, fails or is cancelled.
    @Published private(set) var isAdoptingRingIdentity = false

    private var isSignupInFlight = false
    private var initializationTask: Task<Void, Never>?
    private var initializationRevision: UUID?
    private var restoreInitialization: (id: UUID, revision: UUID, task: Task<Void, Never>)?
    private var completedRecoveryVersion = 0
    private var sessionRestorationDeferred = false
    private var hasUnrestoredSession = false

    /// A stored profile exists but is not signed in: restoration is still starting, was deferred, or failed.
    var isProfileSignInPending: Bool {
        publicKey == nil && (!isInitialized || hasUnrestoredSession)
    }

    /// The stored profile isn't signed in as something couldn't be reached. Its restoration is tried again.
    var isProfileSignInDeferred: Bool {
        publicKey == nil && hasUnrestoredSession && sessionRestorationDeferred
    }

    private var readOnlySignOutRevision: UUID?
    private var savedIdentityLookup: (revision: UUID, exists: Bool)?
    private static var isRingAdoptionInFlight = false
    /// Set while a sign-in through Pubky Ring, whose wallet is open already, doesn't know yet whether the pubky has a profile.
    private nonisolated static let isLookingForRingProfile = OSAllocatedUnfairLock(initialState: false)
    /// Changes as every sign-in, sign-out, restore and profile deletion starts.
    private(set) static var sessionRevision = UUID()
    private static var sessionMutationCount = 0
    /// Read by the Paykit wallet's open, which opens nothing for the identity being deleted.
    private(set) static var isProfileDeletionInFlight = false
    /// Nil while one of these is under way, as what this phone keeps of the profile may be from before or after it.
    static var settledSessionRevision: UUID? {
        sessionMutationCount == 0 && !isProfileDeletionInFlight ? sessionRevision : nil
    }

    /// A sign-out that failed inside a profile deletion owes the wallet it stopped a start, which waits for the deletion
    /// to end, since the open refuses while one runs.
    private static var isWalletStartOwedAfterDeletion = false
    /// Counts deletions that may have removed what an earlier save wrote.
    private var deletedProfiles = 0
    /// The last teardown (sign-out, reset or abandoned-session discard) to start: each waits for the one before it, so no
    /// two ever overlap.
    private static var lastTeardown: Task<Void, Never>?
    /// Counts the teardowns that cleared the identity, so a sign-out that waited behind one knows the identity it was
    /// asked for is already gone.
    private static var identityClears = 0
    /// What a sign-in begins with, for `holdsSession`.
    private typealias SessionState = (revision: UUID, clears: Int)
    private static var sessionState: SessionState {
        (sessionRevision, identityClears)
    }

    private let remoteProfileResolver: RemoteProfileResolver
    private let profilePublisher: ProfilePublisher
    /// The profile a publication stored, by the id its data carried.
    private let savedProfile: SavedProfile
    private let avatarUploader: AvatarUploader
    private let heldCopyWriter: HeldCopyWriter
    private let profileDeleter: ProfileDeleter
    /// Throws while a subscription still runs, or when it can't tell that for now. Ends those first where the user was told so.
    private let requireDeletable: DeletionCheck
    /// Throws while a contact's payment list can't be taken back.
    private let takeBackLists: ListTakeBack
    private let giveListsAgain: ListReturn
    /// Bumped whenever a profile save starts, `profile` is written or the identity changes, so a remote read that started
    /// earlier is dropped.
    private var profileWriteGeneration = 0
    /// The last profile read started, until it ends. Only a read whose result can still apply holds back another, so a
    /// read that a write dropped never stops the read that replaces it.
    private var profileReadInFlight: ProfileRead?
    private var profileReadsBegun = 0
    /// The number of the read whose result was taken last, so one that began before it no longer applies.
    private var lastProfileReadTaken = 0
    /// Profile saves started and not returned yet.
    private var profileSavesInFlight = 0
    /// A profile read a save dropped, with the session it was for, which runs again once the last save in flight fails.
    /// A published profile makes it moot.
    private var profileReadAwaitingSaves: (read: ProfileRead, session: SignedInSession)?
    /// Ring rows whose lookup found nothing. The SDK reports a missing record and an offline failure alike, so a miss
    /// only stops repeat lookups and must never drive sign-up or profile-setup decisions.
    private var ringIdentityMisses: Set<String> = []
    private typealias RingIdentityLookup = (id: UUID, task: Task<Void, Never>, loaders: RingIdentityLookupLoaders)
    private var ringIdentityLookups: [String: RingIdentityLookup] = [:]

    private static func beginSessionMutation(allowDuringProfileDeletion: Bool = false) throws {
        guard !isProfileDeletionInFlight || allowDuringProfileDeletion else { throw PubkyServiceError.identityChanged }
        // Unless a restore already named this device's v0.1 identity, the next session may hold another one.
        dropUnnamedV01Removal()
        sessionRevision = UUID()
        sessionMutationCount += 1
    }

    /// Waits for the teardown before this one to end and returns the call that ends this one, which the next waits for.
    private static func enterTeardown() async -> () -> Void {
        let previous = lastTeardown
        let (ended, end) = AsyncStream<Void>.makeStream()
        lastTeardown = Task {
            for await _ in ended {}
        }
        await previous?.value
        return { end.finish() }
    }

    /// Whether what began at `state` may still change the session and what the app keeps of it. A sign-out, a wipe or another
    /// sign-in since then owns both, and so does a wipe under way.
    private static func holdsSession(since state: SessionState) -> Bool {
        sessionState == state && allowsWalletWork()
    }

    /// Whether no wipe is under way; a test seam.
    static var allowsWalletWork: @MainActor () -> Bool = { WipeCoordinator.shared.allowsWalletWork }

    private static func endSessionMutation() {
        sessionMutationCount -= 1
        if sessionMutationCount == 0 {
            sessionSettledSubject.send()
        }
    }

    private static let sessionSettledSubject = PassthroughSubject<Void, Never>()

    /// Fires when the last session change in flight ends. `currentSession` reads nil until then, and nothing published
    /// changes at that moment, so work that needs the session (a sign-in completing during that change) waits for this.
    static var sessionSettledPublisher: AnyPublisher<Void, Never> {
        sessionSettledSubject.eraseToAnyPublisher()
    }

    /// Returns once no session change is in flight.
    private static func sessionSettled() async {
        guard sessionMutationCount != 0 else { return }
        var settled: AnyCancellable?
        await withCheckedContinuation { continuation in
            settled = sessionSettledPublisher.first().sink { _ in continuation.resume() }
        }
        settled?.cancel()
    }

    init(
        remoteProfileResolver: @escaping RemoteProfileResolver = { try await PubkyAppProfileStore.shared.load(publicKey: $0) },
        profilePublisher: @escaping ProfilePublisher = {
            try await PubkyAppProfileStore.shared.save($0, expectedIdentity: $1)
        },
        savedProfile: @escaping SavedProfile = { await PubkyAppProfileStore.shared.savedProfile(saveId: $0) },
        avatarUploader: @escaping AvatarUploader = {
            try await PubkyAppProfileStore.shared.uploadAvatar($0, expectedIdentity: $1)
        },
        heldCopyWriter: @escaping HeldCopyWriter = { await PubkyAppProfileStore.shared.writeHeldCopy(publicKey: $0) },
        profileDeleter: @escaping ProfileDeleter = {
            // A Ring identity's profile belongs to Ring, so unlinking it leaves its pubky.app profile in place.
            try await PubkyAppProfileStore.shared.deleteProfile(
                expectedIdentity: $0,
                keepPubkyAppProfile: PubkyProfileManager.isRingAdopted(publicKey: $0)
            )
        },
        requireDeletable: @escaping DeletionCheck = { try await PaykitWalletService.requireDeletableProfile(endsSubscriptions: $0) },
        takeBackLists: @escaping ListTakeBack = { try await PaykitWalletService.takeBackListsBeforeProfileDeletion() },
        giveListsAgain: @escaping ListReturn = { await PaykitWalletService.giveListsAgainAfterFailedDeletion() }
    ) {
        self.remoteProfileResolver = remoteProfileResolver
        self.profilePublisher = profilePublisher
        self.savedProfile = savedProfile
        self.avatarUploader = avatarUploader
        self.heldCopyWriter = heldCopyWriter
        self.profileDeleter = profileDeleter
        self.requireDeletable = requireDeletable
        self.takeBackLists = takeBackLists
        self.giveListsAgain = giveListsAgain
        cachedName = UserDefaults.standard.string(forKey: Self.cachedNameKey)
        cachedImageUri = UserDefaults.standard.string(forKey: Self.cachedImageUriKey)
        cachedProfileOwner = UserDefaults.standard.string(forKey: Self.cachedProfileOwnerKey)
        ContactEdits().moveOlderEdits()
        isProfileSetupPending = Self.isStoredProfileSetupPending
        // A list of the wallet asks `listsNeedRing`, which nothing else published changes with.
        sessionRefused = PaykitSessionRefusal.notedPublisher.sink { [weak self] in self?.objectWillChange.send() }
    }

    private var sessionRefused: AnyCancellable?

    var hasExistingIdentity: Bool {
        if isAuthenticated || cachedName != nil {
            return true
        }
        if Self.sessionMutationCount == 0, let savedIdentityLookup, savedIdentityLookup.revision == Self.sessionRevision {
            return savedIdentityLookup.exists
        }
        // Unreadable credentials must not be treated as a new identity.
        return (try? Self.hasStoredIdentity()) != false
    }

    func hasExistingIdentityForNavigation(
        hasStoredIdentity: @escaping @Sendable () throws -> Bool = { try PubkyProfileManager.hasStoredIdentity() }
    ) async -> Bool {
        if isAuthenticated || cachedName != nil {
            return true
        }
        let revision = Self.sessionRevision
        let canCacheLookup = Self.sessionMutationCount == 0
        let exists = await Task.detached {
            // Unreadable credentials must not offer identity creation.
            (try? hasStoredIdentity()) != false
        }.value
        if canCacheLookup, Self.sessionMutationCount == 0, revision == Self.sessionRevision {
            savedIdentityLookup = (revision, exists)
        }
        return isAuthenticated || cachedName != nil || exists
    }

    // MARK: - Initialization & Session Restoration

    /// Initializes Paykit and restores any persisted session.
    func initialize(
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult = {
            try await PubkyProfileManager.initializePersistedSession()
        }
    ) async {
        await initialize(mode: .userVisible, initializeSession: initializeSession)
    }

    func scheduleInitializationAfterRestore(
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult = {
            try await PubkyProfileManager.initializePersistedSession()
        }
    ) {
        let revision = Self.sessionRevision
        guard restoreInitialization?.revision != revision, Self.sessionMutationCount == 0, !Self.isProfileDeletionInFlight else { return }
        clearAuthenticatedState(clearCachedProfile: false)
        let previousRevision = initializationRevision
        let initialization = beginInitialization(mode: .userVisible, initializeSession: initializeSession)
        let id = UUID()
        let task = Task {
            defer {
                if restoreInitialization?.id == id {
                    restoreInitialization = nil
                }
            }
            guard revision == Self.sessionRevision else { return }
            await initialization?.value
            guard revision == Self.sessionRevision else { return }
            if let previousRevision, previousRevision != revision {
                await initialize(mode: .userVisible, initializeSession: initializeSession)
            }
        }
        restoreInitialization = (id, revision, task)
    }

    private func initialize(
        mode: SessionInitializationMode,
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult
    ) async {
        await beginInitialization(mode: mode, initializeSession: initializeSession)?.value
    }

    private func beginInitialization(
        mode: SessionInitializationMode,
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult
    ) -> Task<Void, Never>? {
        if let initializationTask {
            return initializationTask
        }
        guard Self.sessionMutationCount == 0, !Self.isProfileDeletionInFlight else { return nil }
        isRestoringSession = true
        let revision = Self.sessionRevision
        let task = Task {
            defer {
                initializationTask = nil
                initializationRevision = nil
                isRestoringSession = false
            }
            guard revision == Self.sessionRevision, Self.sessionMutationCount == 0, !Self.isProfileDeletionInFlight else { return }
            await initializeSessionState(mode: mode, initializeSession: initializeSession)
            if case .automaticRecovery = mode, revision == Self.sessionRevision {
                completedRecoveryVersion += 1
            }
        }
        initializationTask = task
        initializationRevision = revision
        return task
    }

    /// Retry saved credentials after startup or connectivity failures without replacing active identity work.
    func restoreSessionIfNeeded(
        hasStoredIdentity: () throws -> Bool = { try PubkyProfileManager.hasStoredIdentity() },
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult = {
            try await PubkyProfileManager.initializePersistedSession()
        }
    ) async {
        let recoveryVersion = completedRecoveryVersion
        let revision = Self.sessionRevision
        if let initializationTask {
            await initializationTask.value
        }
        if completedRecoveryVersion != recoveryVersion, revision == Self.sessionRevision {
            return
        }
        guard !Task.isCancelled, Self.sessionMutationCount == 0 else { return }
        guard publicKey == nil else {
            // Signed in already: a Paykit open that failed earlier, such as offline, is tried again on the return or reconnect.
            Self.startPaykitWallet()
            if let session = automaticPaykitSession, isInitialized, profile == nil, !isProfileSetupPending {
                Task {
                    guard automaticPaykitSession == session, isInitialized, profile == nil, !isProfileSetupPending else { return }
                    await loadProfile()
                }
            }
            return
        }
        guard authState == .idle else { return }
        do {
            guard try hasStoredIdentity() else { return }
            await initialize(mode: .automaticRecovery, initializeSession: initializeSession)
        } catch {
            Logger.warn("Unable to read saved Pubky identity for recovery: \(error)", context: "PubkyProfileManager")
        }
    }

    /// Restores the session on the user's tap, which asks more than a restore Bitkit makes by itself. So one that runs already ends first,
    /// and doesn't answer for the tap.
    func restoreSessionOnTap(
        hasStoredIdentity: () throws -> Bool = { try PubkyProfileManager.hasStoredIdentity() },
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult = {
            try await PubkyProfileManager.restoreAskedSession()
        }
    ) async {
        while let initializationTask {
            await initializationTask.value
        }
        await restoreSessionIfNeeded(hasStoredIdentity: hasStoredIdentity, initializeSession: initializeSession)
    }

    func retrySessionRestoration(
        retryDelay: Duration = .seconds(10),
        jitter: () -> Double = { Double.random(in: 0.8 ... 1.2) },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        hasStoredIdentity: () throws -> Bool = { try PubkyProfileManager.hasStoredIdentity() },
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult = {
            try await PubkyProfileManager.initializePersistedSession()
        }
    ) async {
        // A usable connection can return without a new network-path event.
        let maximumDelay = Duration.seconds(180)
        let revision = Self.sessionRevision
        var delay = retryDelay
        var deferredRetries = 0
        while !Task.isCancelled, revision == Self.sessionRevision {
            await restoreSessionIfNeeded(hasStoredIdentity: hasStoredIdentity, initializeSession: initializeSession)
            guard !Task.isCancelled, revision == Self.sessionRevision,
                  !isAuthenticated, !restorationNeedsUpdate, !isRemovedByRing, (try? hasStoredIdentity()) != false
            else { return }
            let nextDelay: Duration
            if sessionRestorationDeferred, deferredRetries < 8 {
                // What defers a restore is often gone within a second, so the first retry comes soon.
                nextDelay = min(retryDelay, .seconds(deferredRetries == 0 ? 1 : 5))
                deferredRetries += 1
            } else {
                nextDelay = delay
                delay = min(delay * 2, maximumDelay)
            }
            do {
                try await sleep(min(nextDelay * jitter(), maximumDelay))
            } catch {
                return
            }
        }
    }

    private func initializeSessionState(
        mode: SessionInitializationMode,
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult
    ) async {
        let revision = Self.sessionRevision
        if case .userVisible = mode {
            isInitialized = false
            initializationErrorMessage = nil
            sessionRestorationFailed = false
            sessionRestorationNeedsUpdate = false
        }

        let result: SessionInitializationResult
        do {
            result = try await Task.detached {
                try await initializeSession()
            }.value
        } catch {
            guard revision == Self.sessionRevision else {
                isInitialized = true
                return
            }
            if Self.isTemporarySessionRestorationError(error) {
                result = .restorationDeferred
            } else {
                Logger.error("Failed to initialize paykit: \(error)", context: "PubkyProfileManager")
                authState = .idle
                sessionRestorationDeferred = false
                hasUnrestoredSession = true
                readOnlyProfile = nil
                if case .userVisible = mode {
                    initializationErrorMessage = AppViewModel.toastDescription(for: error)
                }
                return
            }
        }

        guard revision == Self.sessionRevision else {
            isInitialized = true
            return
        }
        initializationErrorMessage = nil
        Self.publishOwnSharedRecord()

        switch result {
        case .noSession:
            sessionRestorationDeferred = false
            hasUnrestoredSession = false
            clearAuthenticatedState()
            sessionRestorationFailed = false
            Logger.debug("No saved paykit session found", context: "PubkyProfileManager")
        case let .restored(pk):
            sessionRestorationDeferred = false
            hasUnrestoredSession = false
            invalidateProfileLoads()
            if !hasReadOnlyProfileIdentity || !PubkyPublicKeyFormat.matches(readOnlyProfile?.publicKey, pk) {
                readOnlyProfile = nil
            }
            reloadCachedProfileMetadata()
            publicKey = pk
            authState = .authenticated
            sessionRestorationFailed = false
            restorationNeedsUpdate = false
            isRemovedByRing = false
            updatePromptRevision = nil
            Logger.info("Paykit session restored for \(pk)", context: "PubkyProfileManager")
            Task { await loadProfile() }
            // With this session's secret, so a sign-out stops it. After the update from v0.1 the first restore names the
            // identity; a session change before that restore drops that removal (`beginSessionMutation`).
            Self.removeV01EndpointsOnce(pk)
        case let .awaitingRing(pk):
            sessionRestorationDeferred = false
            hasUnrestoredSession = false
            reloadCachedProfileMetadata()
            publicKey = pk
            authState = .authenticated
            sessionRestorationFailed = false
            restorationNeedsUpdate = false
            Task { await loadProfile() }
        case let .removedByRing(isNew):
            showRemovedByRing()
            if isNew {
                sessionRestorationFailed = true
            }
        case .restorationFailed, .restorationNeedsUpdate:
            sessionRestorationDeferred = false
            hasUnrestoredSession = true
            clearAuthenticatedState(clearCachedProfile: false)
            restorationNeedsUpdate = result == .restorationNeedsUpdate
            if restorationNeedsUpdate {
                if updatePromptRevision != Self.sessionRevision {
                    updatePromptRevision = Self.sessionRevision
                    sessionRestorationNeedsUpdate = true
                }
            } else if case .userVisible = mode {
                sessionRestorationFailed = true
            }
        case .restorationDeferred:
            hasUnrestoredSession = true
            clearAuthenticatedState(clearCachedProfile: false, clearReadOnlyProfile: false)
            sessionRestorationFailed = false
            sessionRestorationDeferred = true
        }

        await checkAdoptedSource()
        isInitialized = true
    }

    /// The state after a failed restore: the saved identity stays, signed out.
    private func showRemovedByRing() {
        sessionRestorationDeferred = false
        hasUnrestoredSession = true
        clearAuthenticatedState(clearCachedProfile: false)
        PaykitActionsUnderWay.shared.reset()
        isRemovedByRing = true
    }

    /// Disconnects the signed-in pubky once Pubky Ring removed Bitkit from it, and tells the user. One that isn't signed in, as
    /// after a restart, was told already.
    func disconnectRemovedIdentity(
        isRemoved: (String) -> Bool = { (try? PaykitRingRemoval.stands(for: $0)) == true },
        endSession: @escaping @Sendable () async throws -> Void = { try await PubkyService.signOut() }
    ) async {
        // A restore or a session change under way may still sign the pubky in, or out.
        while initializationTask != nil || Self.sessionMutationCount != 0 {
            await initializationTask?.value
            await Self.sessionSettled()
        }
        guard isRingAdoptedIdentity, let publicKey, isRemoved(publicKey), (try? Self.beginSessionMutation()) != nil else { return }
        defer { Self.endSessionMutation() }
        showRemovedByRing()
        sessionRestorationFailed = true
        // Bitkit's own homeserver session goes too, so nothing acts for the pubky and Ring no longer lists it.
        do {
            try await Task.detached { try await endSession() }.value
        } catch {
            Logger.warn("Failed to end the session of a removed pubky: \(error)", context: "PubkyProfileManager")
        }
    }

    /// Asks Pubky Ring for a new approval of the pubky it removed Bitkit from, on the user's tap.
    func reconnectRemovedIdentity(
        visit: PaykitOpenAttempt,
        signIn: ((String) async throws -> Void)? = nil
    ) async throws {
        guard isRemovedByRing, let pubky = AdoptedPubkyReference.current?.pubky else { return }
        if let signIn {
            try await signIn(pubky)
        } else {
            _ = try await signInWithRingIdentity(pubky: pubky, visit: visit)
        }
    }

    /// Drops the adopted identity when its owner app has provably removed the shared record.
    func checkAdoptedSource() async {
        guard !Self.isProfileDeletionInFlight, let adopted = AdoptedPubkyReference.current,
              SharedPubkyKeychain.isDefinitelyMissing(sourceApp: adopted.sourceApp, pubky: adopted.pubky)
        else { return }

        hasUnrestoredSession = false
        sessionRestorationDeferred = false
        clearAuthenticatedState()
        await Self.clearLocalState()
        adoptedSourceLost = true
    }

    // MARK: - Key Derivation & Identity Creation

    /// Derive the Pubky keypair from the wallet's BIP39 seed.
    /// Returns (publicKeyZ32, secretKeyHex).
    func deriveKeys() async throws -> (String, String) {
        return try await Task.detached {
            let secretKeyHex = try Self.deriveLocalSecretKeyFromWalletSeed()
            let rawKey = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
            let publicKeyZ32 = rawKey.hasPrefix("pubky") ? rawKey : "pubky\(rawKey)"
            return (publicKeyZ32, secretKeyHex)
        }.value
    }

    /// The public key of the identity in use: the adopted pubky when one exists, otherwise the wallet-derived one.
    func activePublicKey() async throws -> String {
        if let adopted = AdoptedPubkyReference.current,
           let publicKey = PubkyPublicKeyFormat.normalized(adopted.pubky)
        {
            return publicKey
        }

        return try await deriveKeys().0
    }

    /// Fetch a signup code and homeserver public key from Homegate's IP verification endpoint.
    struct HomegateResponse: Decodable {
        let signupCode: String
        let homeserverPubky: String
    }

    nonisolated static func fetchHomegateSignupCode() async throws -> HomegateResponse {
        let url = URL(string: "\(Env.homegateUrl)/ip_verification")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw PubkyServiceError.authFailed("Homegate returned status \(statusCode)")
        }

        let decoder = JSONDecoder()
        return try decoder.decode(HomegateResponse.self, from: data)
    }

    private func compressAvatar(_ image: UIImage, maxSize: CGFloat = 400) throws -> Data {
        // Resize to max dimensions
        let scale = min(maxSize / image.size.width, maxSize / image.size.height, 1.0)
        let newSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }

        guard let jpegData = resized.jpegData(compressionQuality: 0.8) else {
            throw PubkyProfileManagerError.avatarEncodingFailed
        }
        return jpegData
    }

    nonisolated static func resolvedImageUrl(newImageUrl: String?, existingImageUrl: String?) -> String? {
        newImageUrl ?? existingImageUrl
    }

    /// With `onlyFor`, a profile is made for that pubky alone: under another one, nothing is written. It has to be signed in,
    /// unless `maySignIn` lets the creation do that, as for a page opened with nobody signed in. No key of another one is
    /// signed in or up with.
    func createIdentity(
        name: String,
        bio: String,
        links: [PubkyProfileLink],
        tags: [String] = [],
        existingImageUrl: String? = nil,
        baseRevision: String? = nil,
        baseTagsUnread: Bool = false,
        avatarImage: UIImage? = nil,
        onlyFor: String? = nil,
        maySignIn: Bool = false,
        loadStoredSecretKey: () async throws -> String? = {
            await Task.detached { PubkyProfileManager.activeSecretKeyHex() }.value
        },
        publicKeyOfSecretKey: (String) throws -> String = { try PubkyProfileManager.publicKeyFromSecretKey($0) },
        signIn: (String, Int) async throws -> String = { secretKeyHex, epoch in
            try await Task.detached {
                _ = try await PubkyService.signIn(secretKeyHex: secretKeyHex, epoch: epoch)
                return try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
            }.value
        },
        signUp: @escaping @Sendable (String, Int) async throws -> Void = {
            try await PubkySignUp.shared.signUpOrSignIn(secretKeyHex: $0, epoch: $1)
        }
    ) async throws {
        if let onlyFor, !(publicKey.map { PubkyPublicKeyFormat.matches($0, onlyFor) } ?? maySignIn) {
            throw PubkyServiceError.identityChanged
        }
        try Self.beginSessionMutation()
        let began = Self.sessionState
        defer { Self.endSessionMutation() }
        // Signed in already, also when a load ended the setup while its form was open.
        if let publicKey {
            try await createProfile(
                publicKey: publicKey,
                name: name,
                bio: bio,
                links: links,
                tags: tags,
                existingImageUrl: existingImageUrl,
                baseRevision: baseRevision,
                baseTagsUnread: baseTagsUnread,
                avatarImage: avatarImage,
                since: began
            )
            return
        }

        func requireOnlyFor(_ publicKey: String) throws {
            if let onlyFor, !PubkyPublicKeyFormat.matches(publicKey, onlyFor) {
                throw PubkyServiceError.identityChanged
            }
        }

        var isSignedIn = false
        do {
            // Before either key is read, so a sign-out or wipe from then on ends the sign-in or sign-up.
            let epoch = try await PubkyService.admitSignIn()
            guard Self.holdsSession(since: began) else { throw CancellationError() }
            // The wallet opens as soon as the sign-up is done, and its endpoints wait until the profile is stored.
            setProfileSetupPending(true)
            try await Self.completeIdentityCreation(
                loadStoredSecretKey: loadStoredSecretKey,
                // The key stored on this phone can be another pubky's than the one the page is for.
                signIn: { secretKeyHex in
                    if onlyFor != nil {
                        try requireOnlyFor(publicKeyOfSecretKey(secretKeyHex))
                    }
                    return try await signIn(secretKeyHex, epoch)
                },
                signUp: {
                    let (publicKey, secretKeyHex) = try await self.deriveKeys()
                    try requireOnlyFor(publicKey)
                    try await Task.detached { try await signUp(secretKeyHex, epoch) }.value
                    return publicKey
                },
                createProfile: { publicKey in
                    isSignedIn = true
                    try requireOnlyFor(publicKey)
                    try await self.createProfile(
                        publicKey: publicKey,
                        name: name,
                        bio: bio,
                        links: links,
                        tags: tags,
                        existingImageUrl: existingImageUrl,
                        baseRevision: baseRevision,
                        baseTagsUnread: baseTagsUnread,
                        avatarImage: avatarImage,
                        since: began
                    )
                },
                discardSessionAccess: {
                    if await self.discardAbandonedSession(since: began) {
                        self.setProfileSetupPending(false)
                    }
                }
            )
        } catch {
            // The wallet of an identity that stays signed in is open, and its endpoints go on waiting for the profile.
            if Self.holdsSession(since: began) {
                setProfileSetupPending(isSignedIn)
            }
            throw error
        }

        Self.publishOwnSharedRecord()
    }

    /// Publishes Bitkit's own pubky into the shared keychain group so Pubky Ring can offer it. Best effort.
    nonisolated static func publishOwnSharedRecord() {
        Task.detached {
            do {
                try SharedPubkyKeychain.publishOwn { try Keychain.loadString(key: .pubkySecretKey) }
            } catch {
                Logger.warn("Failed to publish the shared pubky record: \(error)", context: "PubkyProfileManager")
            }
        }
    }

    private nonisolated static func isUnpublishedIdentity(publicKey: String) async -> Bool {
        do {
            return try await !PubkyService.hasIdentityRecord(publicKey: publicKey)
        } catch {
            Logger.warn("Failed to check the Pubky Ring key's identity record: \(error)", context: "PubkyProfileManager")
            return false
        }
    }

    /// Signs in with a pubky the user picked from Pubky Ring: with the key Ring shares, unless Ring manages the pubky. Then
    /// Bitkit asks Ring to approve it first, or goes on with a request that is still open. An app that Ring approved before goes on
    /// as it is. `visit` ends when the user leaves the screen that asked: from then on Ring isn't opened any more, and a sign-in
    /// that needs it ends without a word. `check` says whether Ring may still be asked otherwise.
    func signInWithRingIdentity(
        pubky: String,
        visit: PaykitOpenAttempt = PaykitOpenAttempt(),
        check: @escaping @MainActor @Sendable () throws -> Void = {},
        isRequestOpen: ((String) async -> Bool)? = nil,
        needsApproval: (String) throws -> Bool = { try PaykitRingRemoval.needsApproval(for: $0) },
        askRing: ((String) async -> PaykitRingSignIn.Ending)? = nil,
        adopt: ((String) async throws -> PubkyProfile?)? = nil,
        ownSecretKey: (String) throws -> String? = { try PubkyProfileManager.ownSecretKey($0) },
        askAsOwn: ((_ mayAsk: @escaping @MainActor @Sendable () -> Bool) async throws -> Void)? = nil
    ) async throws -> PubkyProfile? {
        let isRequestOpen = isRequestOpen ?? { await PaykitWalletService.shared.ringSignIn.isOpen(for: $0) }
        let askRing = askRing ?? { await PaykitWalletService.shared.ringSignIn.signIn(pubky: $0, visit: visit) }
        let adopt = adopt ?? { try await self.adoptRingIdentity(pubky: $0) }
        // The wallet's own pubky signs in with its own key at once. Where Ring signs for it, it is asked after, as for any own pubky.
        if AdoptedPubkyReference.current == nil, try ownSecretKey(pubky) != nil {
            let profile = try await adopt(pubky)
            let askAsOwn = askAsOwn ?? { try await self.retryPaykitWallet(mayAsk: $0) }
            let (signedIn, taps) = (Self.sessionState, retryTaps)
            // Only for this sign-in, and the user's own tap goes first.
            let mayAsk: @MainActor @Sendable () -> Bool = {
                Self.holdsSession(since: signedIn) && self.retryTaps == taps && (try? check()) != nil
            }
            // The screen goes on meanwhile, and the user stays signed in whatever Ring answers. A user who left it isn't taken to Ring.
            if visit.isCurrent, mayAsk() {
                ownRingAsk = Task { try? await askAsOwn(mayAsk) }
            } else {
                // The sign-in started no wallet.
                Self.startPaykitWallet()
            }
            return profile
        }
        // Where only a new approval signs in, the shared key isn't tried first: Paykit's answer could come too late to undo it.
        let needsApproval = try needsApproval(pubky)
        if !needsApproval, await !isRequestOpen(pubky) {
            do {
                return try await adopt(pubky)
            } catch is RingManagesIdentity {
            } catch is PaykitRingRemoval.RemovedByRing {}
        }
        try visit.check()
        try check()
        switch await askRing(pubky) {
        case .signedIn:
            do {
                return try await adopt(pubky)
            } catch where error is RingManagesIdentity || error is PaykitRingRemoval.RemovedByRing {
                throw PaykitRingSignIn.Failed()
            }
        case .cancelled: throw CancellationError()
        case .failed: throw PaykitRingSignIn.Failed()
        }
    }

    /// Starts the Paykit wallet again on the user's tap. When it stays closed because another installation signs for a pubky
    /// that Pubky Ring on this phone manages, asks Ring to approve Bitkit, as choosing the pubky does. `mayAsk` is set where
    /// nobody tapped, and says right before Ring opens whether it still may.
    func retryPaykitWallet(
        visit: PaykitOpenAttempt = PaykitOpenAttempt(),
        mayAsk: (@MainActor @Sendable () -> Bool)? = nil,
        start: @escaping () async -> Error? = { await PaykitWalletService.shared.start() },
        isRequestOpen: ((String) async -> Bool)? = nil,
        askRing: ((String) async -> PaykitRingSignIn.Ending)? = nil,
        isManagedByRing: @MainActor (String) -> Bool = { PubkyProfileManager.isManagedByRing(publicKey: $0) },
        isSessionRefused: () async -> Bool = { Env.isUnitTest ? false : await PubkySessionService.shared.isSessionRefused() }
    ) async throws {
        if let mayAsk {
            guard mayAsk() else { throw CancellationError() }
        } else {
            retryTaps += 1
        }
        let session = currentSession
        let isOwn = !isRingAdoptedIdentity
        let askRing = askRing ?? {
            await PaykitWalletService.shared.ringSignIn.signIn(pubky: $0, visit: visit, isOfOwnPubky: isOwn, mayAsk: mayAsk)
        }
        // A sign-out or another sign-in ends the retry, and so does leaving the screen: there is nothing to say then.
        let check: @MainActor @Sendable () throws -> Void = {
            guard self.isCurrent(session) else { throw CancellationError() }
        }
        guard isRingAdoptedIdentity, let pubky = AdoptedPubkyReference.current?.pubky else {
            // Asked before the start, so the screens that follow it know already. An open wallet starts fine with a refused session.
            var isRefused = false
            if let publicKey, isManagedByRing(publicKey) {
                isRefused = await isSessionRefused()
            }
            let failure = await start()
            // Made in Bitkit, and the pubky stays that: only its app comes with Ring's approval.
            guard isRefused || PaykitWalletService.isManagedElsewhere(failure), let publicKey, isManagedByRing(publicKey) else { return }
            try visit.check()
            try check()
            guard mayAsk?() ?? true else { throw CancellationError() }
            let ending = await askRing(publicKey)
            try visit.check()
            try check()
            switch ending {
            case .signedIn:
                // Bitkit signs in again with its key, which ends the session from before the approval.
                Self.renewSession(publicKey)
                _ = await start()
            case .cancelled: throw CancellationError()
            case .failed: throw PaykitRingSignIn.Failed()
            }
            return
        }
        do {
            _ = try await signInWithRingIdentity(
                pubky: pubky, visit: visit, check: check, isRequestOpen: isRequestOpen,
                // The pubky is signed in, and its wallet says whether Ring is still needed.
                needsApproval: { try PaykitRingRemoval.stands(for: $0) },
                askRing: {
                    let ending = await askRing($0)
                    if ending == .signedIn {
                        Self.renewSession($0)
                    }
                    return ending
                }
            ) { _ in
                try check()
                guard await !PaykitWalletService.isManagedElsewhere(start()) else { throw RingManagesIdentity() }
                return nil
            }
        } catch {
            try visit.check()
            try check()
            throw error
        }
    }

    /// Ring, or another app it approved, signs for the pubky.
    struct RingManagesIdentity: Error {}

    /// The question to Ring about the own pubky just chosen from its row.
    private(set) var ownRingAsk: Task<Void, Never>?
    /// Counts the user's taps on "Try Again", each of which ends that question if Ring isn't open for it yet.
    private var retryTaps = 0

    /// The secret key of `pubky` where the wallet's seed gives it, else nil. The unit suite has no wallet, unless a test gives it one.
    nonisolated static func ownSecretKey(_ pubky: String) throws -> String? {
        guard !Env.isUnitTest else { return nil }
        return try walletSeedSecretKey(of: pubky)
    }

    /// As `ownSecretKey`. Throws where the seed can't be read, which doesn't say that the pubky is another's.
    nonisolated static func walletSeedSecretKey(
        of pubky: String,
        loadKeychainString: (KeychainEntryType) throws -> String? = {
            try Keychain.loadString(key: $0)
        }
    ) throws -> String? {
        let secretKeyHex = try deriveLocalSecretKeyFromWalletSeed(loadKeychainString: loadKeychainString)
        return try PubkyPublicKeyFormat.matches(publicKeyFromSecretKey(secretKeyHex), pubky) ? secretKeyHex : nil
    }

    /// Whether another installation signs for the pubky just adopted, by Paykit's answer to Bitkit setting its wallet up. No
    /// answer in time, or a wallet that doesn't open now, counts as no: the sign-in goes on, and the wallet opens later. The unit
    /// suite never opens the live one.
    static var isAdoptedIdentityManagedElsewhere: @MainActor () async -> Bool = {
        guard !Env.isUnitTest else { return false }
        let failure = await withDeadline(.seconds(20)) { await PaykitWalletService.shared.start() }
        return PaykitWalletService.isManagedElsewhere(failure ?? nil)
    }

    /// Signs in with a pubky owned by Pubky Ring, unless another one is signed in. The secret is read just-in-time and
    /// never persisted here. Throws
    /// `RingManagesIdentity`, signed out again, when Bitkit may not set the pubky up by itself. The wallet's own pubky signs in with
    /// its own key instead, which is kept as after creating it.
    func adoptRingIdentity(
        pubky: String,
        loadSecret: (String, String) -> String? = SharedPubkyKeychain.loadSecret,
        signIn: (@Sendable (String) async throws -> Void)? = nil,
        signOut: @escaping @Sendable () async throws -> Void = { try await PubkyService.signOut() },
        forgetSessionAccess: @escaping @Sendable () async throws -> Void = { try await PubkyService.forgetSessionAccess() },
        fetchProfile: (@Sendable (String) async -> PubkyProfile?)? = nil,
        ownSecretKey: (String) throws -> String? = { try PubkyProfileManager.ownSecretKey($0) }
    ) async throws -> PubkyProfile? {
        guard !Self.isRingAdoptionInFlight else {
            throw PubkyServiceError.authFailed("Pubky Ring sign-in already in progress")
        }
        // The Paykit wallet of the pubky signed in now would stay open under the new one. Before the session changes, so a
        // refused call leaves that pubky's work alone.
        guard publicKey == nil || PubkyPublicKeyFormat.matches(publicKey, pubky) else {
            throw PubkyServiceError.identityChanged
        }
        try Self.beginSessionMutation()
        let began = Self.sessionState
        Self.isRingAdoptionInFlight = true
        // The endpoints of one that is signed in are out already.
        Self.setLookingForRingProfile(publicKey == nil)
        defer {
            Self.isRingAdoptionInFlight = false
            Self.setLookingForRingProfile(false)
            isAdoptingRingIdentity = false
            Self.endSessionMutation()
        }
        // Before the key is read, so a sign-out or wipe from then on ends the sign-in.
        let epoch = try await PubkyService.admitSignIn()
        guard Self.holdsSession(since: began) else { throw CancellationError() }
        let signIn = signIn ?? { try await Self.signInWithRingKey($0, epoch: epoch) }
        let sourceApp = SharedPubkyKeychain.ringSourceApp
        let previousAdoptedIdentity = AdoptedPubkyReference.current
        // The pubky the wallet's seed gives stays Bitkit's own, also when chosen from Ring's row: its own key signs in, and it isn't
        // linked from Ring. Not while one is linked: that one's restore could take the missing reference for its key being Bitkit's.
        let ownKey = try previousAdoptedIdentity == nil ? ownSecretKey(pubky) : nil
        guard let secretKeyHex = ownKey ?? loadSecret(sourceApp, pubky) else {
            throw PubkyServiceError.authFailed("Pubky Ring key unavailable")
        }
        let isOwn = ownKey != nil

        // Connecting the saved pubky again keeps its profile on screen, not the choice.
        isAdoptingRingIdentity = !PubkyPublicKeyFormat.matches(previousAdoptedIdentity?.pubky, pubky)
        if !isOwn {
            AdoptedPubkyReference.current = (sourceApp, pubky)
        }
        let adoptedPublicKey: String
        do {
            adoptedPublicKey = try await Task.detached {
                let publicKey = try Self.publicKeyFromSecretKey(secretKeyHex)
                try await signIn(secretKeyHex)
                return publicKey
            }.value
            // The own pubky keeps its session when another installation signs for it: Ring is asked after.
            var isManagedElsewhere = false
            if !isOwn {
                isManagedElsewhere = await Self.isAdoptedIdentityManagedElsewhere()
            }
            // A wipe, a sign-out or another sign-in during these waits owns the session now.
            guard Self.holdsSession(since: began) else { throw CancellationError() }
            if isManagedElsewhere {
                // First, so nothing starts the wallet for the pubky again.
                AdoptedPubkyReference.current = previousAdoptedIdentity
                await discardAbandonedSession(
                    since: began,
                    revokeSessionAccess: { try await Task.detached { try await signOut() }.value },
                    forgetSessionAccess: { try await Task.detached { try await forgetSessionAccess() }.value }
                )
                throw RingManagesIdentity()
            }
        } catch {
            if let currentAdoptedIdentity = AdoptedPubkyReference.current,
               currentAdoptedIdentity.sourceApp == sourceApp,
               currentAdoptedIdentity.pubky == pubky
            {
                AdoptedPubkyReference.current = previousAdoptedIdentity
            }
            throw error
        }

        let adoptedProfile = try await completeRingAdoption(publicKey: adoptedPublicKey, fetchProfile: fetchProfile)
        if isOwn {
            Self.publishOwnSharedRecord()
        }
        if adoptedProfile != nil {
            // The endpoints of the open wallet waited for this.
            Self.setLookingForRingProfile(false)
            Self.publishPublicEndpoints()
        }
        return adoptedProfile
    }

    /// What Ring's approval did for a sign-in nobody waited for any more.
    enum ResumedRingSignIn {
        case signedIn
        /// The pubky was signed in already, so only its wallet starts.
        case walletOpened
    }

    /// Goes on with a sign-in through Pubky Ring that is still open, at launch and at Ring's return, and signs in with its
    /// pubky once Ring approved Bitkit. Throws when it failed; one the user closed ends without a word.
    /// - Returns: What Ring's approval did; nil when it did nothing.
    func resumeRingSignIn(
        resume: () async -> (pubky: String, ending: PaykitRingSignIn.Ending)? = { await PaykitWalletService.shared.ringSignIn.resume() },
        adopt: ((String) async throws -> Void)? = nil,
        shops: PaykitRingShopApproval? = nil,
        isOwnPubky: (String) -> Bool = { PubkyProfileManager.isOwnPubky($0) }
    ) async throws -> ResumedRingSignIn? {
        guard isInitialized else { return nil }
        let revision = Self.sessionRevision
        guard let (pubky, ending) = await resume() else { return nil }
        if ending != .signedIn {
            (shops ?? .shared).signInEnded()
        }
        switch ending {
        case .signedIn:
            // Bitkit's own pubky is never adopted from Ring, also while it isn't signed in yet.
            guard !PubkyPublicKeyFormat.matches(publicKey, pubky), !isOwnPubky(pubky) else {
                // Asked by a retry: the pubky is signed in already, and its wallet opens with Ring's approval now.
                Self.startPaykitWallet()
                Self.renewSession(pubky)
                return .walletOpened
            }
            // A sign-out, a wipe or another identity the user set up meanwhile stands.
            guard publicKey == nil, revision == Self.sessionRevision, Self.sessionMutationCount == 0,
                  WipeCoordinator.shared.allowsWalletWork
            else { return nil }
            if let adopt {
                try await adopt(pubky)
            } else {
                _ = try await adoptRingIdentity(pubky: pubky)
            }
            return .signedIn
        case .cancelled: return nil
        case .failed:
            // The user has gone on with another identity.
            guard publicKey == nil || PubkyPublicKeyFormat.matches(publicKey, pubky) else { return nil }
            throw PaykitRingSignIn.Failed()
        }
    }

    private func completeRingAdoption(
        publicKey adoptedPublicKey: String,
        fetchProfile: (@Sendable (String) async -> PubkyProfile?)? = nil
    ) async throws -> PubkyProfile? {
        invalidateProfileLoads()
        reloadCachedProfileMetadata()
        isRemovedByRing = false
        publicKey = adoptedPublicKey
        authState = .authenticated
        Self.notifyAppStateBackupChanged()

        let adoptionRevision = Self.sessionRevision
        // Read only after sign-in: when lookups are contended, the tapped row's result lands after the tap. Only a found
        // row profile for this key is reused; anything else takes the fetch that decides profile setup.
        let rowKey = PubkyPublicKeyFormat.normalized(adoptedPublicKey)
        var adoptedProfile = rowKey.flatMap { ringIdentityProfiles[$0] }
        if adoptedProfile == nil, let rowKey, let lookup = ringIdentityLookups[rowKey], !lookup.task.isCancelled {
            // The row's lookup is already ahead of a fresh fetch for the same key.
            await lookup.task.value
            adoptedProfile = ringIdentityProfiles[rowKey]
        }
        let reusesRowProfile = PubkyPublicKeyFormat.matches(adoptedProfile?.publicKey, adoptedPublicKey)
        if !reusesRowProfile {
            adoptedProfile = if let fetchProfile {
                await fetchProfile(adoptedPublicKey)
            } else {
                await fetchRemoteProfile(publicKey: adoptedPublicKey)
            }
        }
        guard adoptionRevision == Self.sessionRevision, publicKey == adoptedPublicKey else {
            throw CancellationError()
        }
        clearRingIdentityProfiles()
        Self.removeV01EndpointsOnce(adoptedPublicKey)

        setProfileSetupPending(adoptedProfile == nil)
        if let adoptedProfile {
            commitProfile(adoptedProfile)
        }
        if reusesRowProfile {
            // A row profile can be from earlier in the session, so it is refreshed behind navigation.
            let generation = profileWriteGeneration
            Task {
                await refreshReusedRingProfile(publicKey: adoptedPublicKey, generation: generation, adoptionRevision: adoptionRevision)
            }
        }
        return adoptedProfile
    }

    /// Only a definitive not-found undoes the reused profile, leaving the key as adopting one without a profile does so
    /// routing prompts profile setup. Any other failure may just mean offline and keeps it. Dropped if the identity
    /// changed or a newer profile write landed.
    private func refreshReusedRingProfile(publicKey adoptedPublicKey: String, generation: Int, adoptionRevision: UUID) async {
        guard let read = beginProfileRead(
            .reusedRingProfileRefresh(adoptionRevision: adoptionRevision),
            publicKey: adoptedPublicKey,
            generation: generation
        ) else { return }
        defer { endProfileRead(read) }
        let resolve = remoteProfileResolver
        func takesResult() -> Bool {
            adoptionRevision == Self.sessionRevision && self.takesResult(of: read)
        }

        do {
            let refreshedProfile = try await Task.detached {
                try await resolve(adoptedPublicKey)
            }.value
            guard takesResult() else { return }
            profile = refreshedProfile
            cacheProfileMetadata(refreshedProfile)
        } catch PubkyServiceError.profileNotFound {
            guard takesResult() else { return }
            Logger.info("Adopted Pubky Ring profile no longer exists, starting profile setup", context: "PubkyProfileManager")
            invalidateProfileLoads()
            profile = nil
            if PubkyPublicKeyFormat.matches(cachedProfileOwner, adoptedPublicKey) {
                clearCachedProfileMetadata()
            }
            setProfileSetupPending(true)
        } catch {
            Logger.warn("Failed to refresh the adopted Pubky Ring profile: \(error)", context: "PubkyProfileManager")
        }
    }

    private nonisolated static func signInWithRingKey(_ secretKeyHex: String, epoch: Int) async throws {
        let publicKey = try publicKeyFromSecretKey(secretKeyHex)
        do {
            // `isAdoptedIdentityManagedElsewhere` starts the wallet, whose answer is needed. A second start beside it would set
            // the wallet up twice and could use up the time the first one's answer has.
            _ = try await PubkyService.signIn(secretKeyHex: secretKeyHex, startsPaykitWallet: false, epoch: epoch)
        } catch let removed as PaykitRingRemoval.RemovedByRing {
            throw removed
        } catch PubkyServiceError.identityChanged {
            throw PubkyServiceError.identityChanged
        } catch {
            Logger.warn("Sign-in with the Pubky Ring key failed: \(error)", context: "PubkyProfileManager")
            // Signup rewrites the homeserver record, so only a Ring key that was never published signs up.
            guard await Self.isUnpublishedIdentity(publicKey: publicKey) else { throw error }
            try await PubkySignUp.shared.signUp(secretKeyHex: secretKeyHex, epoch: epoch)
        }
    }

    static func completeIdentityCreation(
        loadStoredSecretKey: () async throws -> String?,
        signIn: (String) async throws -> String,
        signUp: () async throws -> String,
        createProfile: (String) async throws -> Void,
        discardSessionAccess: () async -> Void
    ) async throws {
        if let secretKeyHex = try await loadStoredSecretKey(), !secretKeyHex.isEmpty {
            let publicKey = try await signIn(secretKeyHex)
            try await createProfile(publicKey)
            return
        }

        let publicKey = try await signUp()
        do {
            try await createProfile(publicKey)
        } catch {
            await discardSessionAccess()
            throw error
        }
    }

    private func createProfile(
        publicKey: String,
        name: String,
        bio: String,
        links: [PubkyProfileLink],
        tags: [String],
        existingImageUrl: String?,
        baseRevision: String?,
        baseTagsUnread: Bool,
        avatarImage: UIImage?,
        since began: SessionState
    ) async throws {
        // pubky.app takes a picture only for a profile that is there, so one it doesn't have yet gets its picture afterwards.
        let isOnPubkyApp = baseRevision != nil
        var avatarUri: String?
        if let avatarImage, isOnPubkyApp {
            avatarUri = try await avatarUploader(compressAvatar(avatarImage), publicKey)
        }
        let imageUrl = Self.resolvedImageUrl(newImageUrl: avatarUri, existingImageUrl: existingImageUrl)

        // With a photo to follow, a copy without tags is written with it, and without it only where the photo doesn't get there.
        let isPhotoToFollow = avatarImage != nil && !isOnPubkyApp
        defer {
            if isPhotoToFollow {
                Task { [heldCopyWriter] in await heldCopyWriter(publicKey) }
            }
        }

        // A profile whose only miss is its tags is created all the same; its tags can be added from Profile.
        let (savedProfile, tagsNotSavedAt) = try await writeProfile(
            name: name,
            bio: bio,
            imageUrl: imageUrl,
            links: links,
            tags: tags,
            baseRevision: baseRevision,
            baseTagsUnread: baseTagsUnread,
            expectedIdentity: publicKey,
            isPhotoToFollow: isPhotoToFollow
        )
        if tagsNotSavedAt != nil {
            Logger.warn("Created the profile without its tags", context: "PubkyProfileManager")
        }
        guard Self.holdsSession(since: began) else { throw CancellationError() }
        Self.notifyAppStateBackupChanged()

        let createdProfile = savedProfile ?? PubkyProfile(
            publicKey: publicKey,
            name: name,
            bio: bio,
            imageUrl: imageUrl,
            links: links,
            tags: tags,
            status: nil
        )
        self.publicKey = publicKey
        authState = .authenticated
        commitProfile(createdProfile)
        endProfileSetup()
        Self.removeV01EndpointsOnce(publicKey)
        if let avatarImage, isPhotoToFollow {
            // With the tags the save kept from the copy, which the form didn't show; one it didn't store is tried again.
            let kept = createdProfile.tags
            await addAvatar(avatarImage, to: createdProfile, tags: kept + tags.filter { !kept.contains($0) }, since: began)
        }
    }

    /// Gives a profile just created its picture. One whose only miss is the picture is created all the same, as with its tags;
    /// the picture can be set again from Edit Profile.
    private func addAvatar(_ avatarImage: UIImage, to createdProfile: PubkyProfile, tags: [String], since began: SessionState) async {
        do {
            let imageUrl = try await avatarUploader(compressAvatar(avatarImage), createdProfile.publicKey)
            let (savedProfile, _) = try await writeProfile(
                name: createdProfile.name,
                bio: createdProfile.bio,
                imageUrl: imageUrl,
                links: createdProfile.links,
                tags: tags,
                baseRevision: createdProfile.revision,
                baseTagsUnread: createdProfile.tagsUnread,
                expectedIdentity: createdProfile.publicKey
            )
            guard Self.holdsSession(since: began) else { return }
            commitProfile(savedProfile ?? createdProfile.withImageUrl(imageUrl))
            Self.notifyAppStateBackupChanged()
        } catch {
            Logger.warn("Created the profile without its picture: \(error)", context: "PubkyProfileManager")
        }
    }

    func approveSignupAuth(
        request: PubkyAuthRequest,
        discardPreparedSignUp: () -> Void = { PubkyService.discardPreparedSignUp() },
        registerIdentity: (String, String, String?, Int) async throws -> PubkyRegisteredIdentity = {
            try await PubkyService.registerIdentity(secretKeyHex: $0, homeserverZ32: $1, signupCode: $2, epoch: $3)
        },
        approve: @escaping (PubkyAuthRequest, String) async throws -> Void = {
            try await PubkyService.approveSignupAuthorization(request: $0, secretKeyHex: $1)
        }
    ) async throws {
        guard request.isSignup, request.bitkitClaim == nil, let homeserver = request.homeserverPublicKey else {
            throw PubkyServiceError.invalidAuthUrl
        }
        guard publicKey == nil, try !Self.hasStoredIdentity() else {
            throw PubkySignupError.alreadySignedIn
        }

        let revision = Self.sessionRevision
        // Before the key is read, so a sign-out or wipe from then on ends the sign-up.
        let epoch = try await PubkyService.admitSignIn()
        let (publicKey, secretKeyHex) = try await deriveKeys()
        guard revision == Self.sessionRevision else { throw CancellationError() }
        guard self.publicKey == nil, try !Self.hasStoredIdentity() else {
            throw PubkySignupError.alreadySignedIn
        }

        try await completeSignupAuthentication(
            publicKey: publicKey,
            registerIdentity: {
                // An open Create Profile page's look ahead was made for its own sign-up, not for this one.
                discardPreparedSignUp()
                return try await registerIdentity(secretKeyHex, homeserver, request.signupToken, epoch)
            },
            approveAuth: {
                // As before the registration, so nothing is approved for a sign-up that a sign-out or wipe ended.
                try await PubkyService.checkSignIn(epoch)
                try await approve(request, secretKeyHex)
            },
            activateIdentity: { try await PubkyService.activateRegisteredIdentity($0) }
        )
        Self.publishOwnSharedRecord()
    }

    private func completeSignupAuthentication(
        publicKey: String,
        registerIdentity: () async throws -> PubkyRegisteredIdentity,
        approveAuth: @escaping () async throws -> Void,
        activateIdentity: (PubkyRegisteredIdentity) async throws -> Void,
        authorizationTimeout: Duration = .seconds(30)
    ) async throws {
        guard !isSignupInFlight else { throw PubkySignupError.inProgress }
        try Self.beginSessionMutation()
        isSignupInFlight = true
        let revision = Self.sessionRevision
        defer {
            isSignupInFlight = false
            Self.endSessionMutation()
        }

        setProfileSetupPending(false)
        let registeredSession = try await registerIdentity()
        guard revision == Self.sessionRevision else { throw CancellationError() }
        try await approveSignupWithTimeout(authorizationTimeout, operation: approveAuth)
        guard revision == Self.sessionRevision else { throw CancellationError() }
        // The wallet opens with the session, and its endpoints wait until the profile is stored.
        setProfileSetupPending(true)
        do {
            try await activateIdentity(registeredSession)
            guard revision == Self.sessionRevision else { throw CancellationError() }
        } catch {
            if revision == Self.sessionRevision {
                setProfileSetupPending(false)
            }
            throw error
        }

        reloadCachedProfileMetadata()
        self.publicKey = publicKey
        authState = .authenticated
        Self.notifyAppStateBackupChanged()
        Self.removeV01EndpointsOnce(publicKey)
    }

    private func approveSignupWithTimeout(_ timeout: Duration, operation: @escaping () async throws -> Void) async throws {
        // The FFI request may ignore cancellation. Only race approval, so a late response cannot activate an abandoned signup.
        let (stream, continuation) = AsyncStream<Result<Void, Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let operationTask = Task {
            do {
                try Task.checkCancellation()
                try await operation()
                continuation.yield(.success(()))
            } catch {
                if !(error is CancellationError) {
                    Logger.warn("Pubky signup relay approval failed", context: "PubkyProfileManager")
                }
                continuation.yield(.failure(error))
            }
        }
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
                continuation.yield(.failure(URLError(.timedOut)))
            } catch {}
        }

        try await withTaskCancellationHandler {
            defer {
                operationTask.cancel()
                timeoutTask.cancel()
                continuation.finish()
            }
            for await result in stream {
                try Task.checkCancellation()
                return try result.get()
            }
            throw CancellationError()
        } onCancel: {
            operationTask.cancel()
            timeoutTask.cancel()
            continuation.finish()
        }
    }

    /// Saves an edit to the signed-in profile, uploading `avatarImage` first when there is one, unless pubky.app has no
    /// profile to take it yet, and returns whether it was saved. The edit belongs to the session it was started in, bound
    /// before it uploads anything. Once that session ends or changes, or nothing is signed in, it stops quietly and returns
    /// false: it reports no error, the upload and the publication each write nothing once another identity is signed in, and
    /// the profile and setup state stay as they are.
    @discardableResult
    func saveProfile(
        name: String,
        bio: String,
        links: [PubkyProfileLink],
        tags: [String] = [],
        avatarImage: UIImage? = nil,
        baseRevision: String? = nil,
        baseTagsUnread: Bool = false,
        baseTags: [String]? = nil,
        triedTags: Set<String> = [],
        keepsDeletion: Bool = false,
        onStoredBeforePicture: StoredBeforePicture = { _, _, _ in }
    ) async throws -> Bool {
        guard let session = currentSession else { return false }
        _ = try activeSessionSecret()
        return try await saveProfileEdit(
            name: name,
            bio: bio,
            links: links,
            tags: tags,
            avatarImage: avatarImage,
            baseRevision: baseRevision,
            baseTagsUnread: baseTagsUnread,
            baseTags: baseTags,
            triedTags: triedTags,
            keepsDeletion: keepsDeletion,
            session: session,
            onStoredBeforePicture: onStoredBeforePicture
        )
    }

    /// Starting the edit drops every profile read that started before it, ahead of the avatar upload, so a refresh that finds
    /// the profile missing while the edit uploads or publishes can no longer clear the profile or start profile setup. The
    /// dropped read waits for every save in flight, as edits from Profile and Edit Profile can overlap: a published profile
    /// makes it moot, and once the last save in flight fails with an error while its session is still signed in, nothing
    /// was saved, so the read runs again rather than leaving the profile unchecked. It never runs while another save is in
    /// flight, which would publish over a profile that read cleared. A save dropped because its session ended or another
    /// identity is signed in runs nothing again, as that read belonged to a session the user has left.
    private func saveProfileEdit(
        name: String,
        bio: String,
        links: [PubkyProfileLink],
        tags: [String],
        avatarImage: UIImage?,
        baseRevision: String?,
        baseTagsUnread: Bool,
        baseTags: [String]? = nil,
        triedTags: Set<String> = [],
        keepsDeletion: Bool,
        session: SignedInSession,
        onStoredBeforePicture: StoredBeforePicture = { _, _, _ in }
    ) async throws -> Bool {
        if keepsDeletion, baseRevision == nil, isProfileDeletionOpen {
            return false
        }
        if profileReadAwaitingSaves?.session != session {
            profileReadAwaitingSaves = applicableProfileRead.map { (read: $0, session: session) }
        }
        invalidateProfileLoads()
        profileSavesInFlight += 1
        do {
            let isSaved = try await uploadAndPublishProfileEdit(
                name: name,
                bio: bio,
                links: links,
                tags: tags,
                avatarImage: avatarImage,
                baseRevision: baseRevision,
                baseTagsUnread: baseTagsUnread,
                baseTags: baseTags,
                triedTags: triedTags,
                keepsDeletion: keepsDeletion,
                session: session,
                onStoredBeforePicture: onStoredBeforePicture
            )
            profileSavesInFlight -= 1
            return isSaved
        } catch {
            profileSavesInFlight -= 1
            rerunProfileReadAwaitingSaves(afterFailedSaveIn: session)
            throw error
        }
    }

    private func uploadAndPublishProfileEdit(
        name: String,
        bio: String,
        links: [PubkyProfileLink],
        tags: [String],
        avatarImage: UIImage?,
        baseRevision: String?,
        baseTagsUnread: Bool,
        baseTags: [String]?,
        triedTags: Set<String>,
        keepsDeletion: Bool,
        session: SignedInSession,
        onStoredBeforePicture: StoredBeforePicture
    ) async throws -> Bool {
        var (name, bio, links) = (name, bio, links)
        var (baseRevision, baseTagsUnread, baseTags, triedTags) = (baseRevision, baseTagsUnread, baseTags, triedTags)
        // pubky.app takes a picture only for a profile that is there, so one that is only in Bitkit's own copy is stored first.
        if avatarImage != nil, baseRevision == nil {
            do {
                guard try await publishProfileEdit(
                    name: name,
                    bio: bio,
                    links: links,
                    tags: tags,
                    newImageUrl: nil,
                    baseRevision: nil,
                    baseTagsUnread: baseTagsUnread,
                    baseTags: baseTags,
                    triedTags: triedTags,
                    keepsDeletion: keepsDeletion,
                    session: session
                ) else { return false }
                (baseTags, triedTags) = (tags, [])
            } catch PubkyAppProfileError.tagsNotSaved {
                // They go out again with the picture.
                triedTags.formUnion(PubkyProfileData.changedTags(from: baseTags ?? [], to: tags))
            }
            if let stored = profile {
                (name, bio, links) = (stored.name, stored.bio, stored.links)
                (baseRevision, baseTagsUnread) = (stored.revision, stored.tagsUnread)
                onStoredBeforePicture(stored, baseTags, triedTags)
            }
        }
        var newImageUrl: String?
        if let avatarImage {
            do {
                newImageUrl = try await avatarUploader(compressAvatar(avatarImage), session.publicKey)
            } catch PubkyServiceError.identityChanged {
                Logger.info("Dropped a profile save whose avatar upload was for another identity", context: "PubkyProfileManager")
                return false
            } catch {
                guard currentSession == session else { return false }
                throw error
            }
            guard currentSession == session else {
                Logger.info("Dropped a profile save that a session change overtook during its avatar upload", context: "PubkyProfileManager")
                return false
            }
        }
        return try await publishProfileEdit(
            name: name,
            bio: bio,
            links: links,
            tags: tags,
            newImageUrl: newImageUrl,
            baseRevision: baseRevision,
            baseTagsUnread: baseTagsUnread,
            baseTags: baseTags,
            triedTags: triedTags,
            keepsDeletion: keepsDeletion,
            session: session
        )
    }

    /// A published profile ends any pending setup. The SDK publishes only while the session's identity is still signed in,
    /// and a save that a sign-out or another identity overtakes changes nothing here, as it belongs to a session the user
    /// has left. Nor does one that a profile deletion overtakes, which still reports tags it didn't save. Returns whether the
    /// edit was saved.
    private func publishProfileEdit(
        name: String,
        bio: String,
        links: [PubkyProfileLink],
        tags: [String],
        newImageUrl: String?,
        baseRevision: String?,
        baseTagsUnread: Bool,
        baseTags: [String]? = nil,
        triedTags: Set<String> = [],
        keepsDeletion: Bool,
        session: SignedInSession
    ) async throws -> Bool {
        if keepsDeletion, baseRevision == nil, isProfileDeletionOpen {
            return false
        }
        let resolvedImageUrl = Self.resolvedImageUrl(newImageUrl: newImageUrl, existingImageUrl: profile?.imageUrl)

        let savedProfile: PubkyProfile?
        let tagsNotSavedAt: String?
        let deletedBefore = deletedProfiles
        do {
            (savedProfile, tagsNotSavedAt) = try await writeProfile(
                name: name,
                bio: bio,
                imageUrl: resolvedImageUrl,
                links: links,
                tags: tags,
                baseRevision: baseRevision,
                baseTagsUnread: baseTagsUnread,
                baseTags: baseTags,
                triedTags: triedTags,
                expectedIdentity: session.publicKey,
                keepsDeletion: keepsDeletion
            )
        } catch PubkyServiceError.identityChanged {
            Logger.info("Dropped a profile save for an identity that is no longer signed in", context: "PubkyProfileManager")
            return false
        } catch {
            guard currentSession == session else { return false }
            throw error
        }
        guard currentSession == session else {
            Logger.info("Dropped a profile save that a session change overtook", context: "PubkyProfileManager")
            return false
        }
        // The deletion may have removed what this save wrote, and a read since then tells what is there.
        guard deletedProfiles == deletedBefore else {
            Logger.info("Dropped a profile save that a profile deletion overtook", context: "PubkyProfileManager")
            guard tagsNotSavedAt == nil else { throw PubkyAppProfileError.tagsNotSavedBeforeDeletion }
            return false
        }

        let updatedProfile = savedProfile ?? PubkyProfile(
            publicKey: session.publicKey,
            name: name,
            bio: bio,
            imageUrl: resolvedImageUrl,
            links: links,
            tags: tags,
            status: profile?.status
        )
        commitProfile(updatedProfile)
        endProfileSetup()
        // The other fields are on pubky.app, so the screen shows them and a retry starts from their revision.
        if let tagsNotSavedAt {
            throw PubkyAppProfileError.tagsNotSaved(revision: tagsNotSavedAt)
        }
        return true
    }

    func performProfileDeletion(_ operation: () async throws -> Void) async throws {
        try Self.requireNotTakenOver()
        // Only an open wallet tells which subscriptions still run, and none opens once the deletion is under way.
        try await Self.openPaykitWallet()
        try Task.checkCancellation()
        guard !Self.isProfileDeletionInFlight, Self.sessionMutationCount == 0, initializationTask == nil else {
            throw PubkyServiceError.identityChanged
        }
        Self.isProfileDeletionInFlight = true
        isDeletingProfile = true
        defer {
            isDeletingProfile = false
            Self.isProfileDeletionInFlight = false
            if Self.isWalletStartOwedAfterDeletion {
                Self.isWalletStartOwedAfterDeletion = false
                Self.startPaykitWallet()
            }
        }
        try await operation()
    }

    /// While another phone goes on with the Paykit wallet, the profile is that one's until the user goes on with this phone.
    private static func requireNotTakenOver() throws {
        guard !PaykitWalletPause.shared.stands else { throw PaykitRequestsError.walletPaused }
    }

    /// Refused before anything goes while a subscription still runs, which neither side could end afterwards, or another phone
    /// took over. With `endsSubscriptions`, as the user was told, those end first.
    /// `afterProfileDeleted` runs once the profile is gone, while the session and the Paykit wallet still are, before the
    /// sign-out; a failed profile delete never reaches it. The contacts' payment lists are taken back before anything is
    /// deleted, as the sign-out drops the wallet's store; while that fails, so does the deletion, and nothing is gone.
    func deleteProfile(
        expectedSession: SignedInSession? = nil,
        endsSubscriptions: Bool = false,
        afterProfileDeleted: @MainActor () async -> Void = {}
    ) async throws {
        guard let session = expectedSession ?? currentSession else { throw PubkyServiceError.sessionNotActive }
        try requireCurrentSession(session)
        if expectedSession != nil {
            // The UI supplies its captured session from inside performProfileDeletion.
            guard isDeletingProfile else { throw PubkyServiceError.identityChanged }
            try await deleteProfile(for: session, endsSubscriptions: endsSubscriptions, afterProfileDeleted: afterProfileDeleted)
        } else {
            try await performProfileDeletion {
                try await deleteProfile(for: session, endsSubscriptions: endsSubscriptions, afterProfileDeleted: afterProfileDeleted)
            }
        }
    }

    private func deleteProfile(
        for session: SignedInSession, endsSubscriptions: Bool, afterProfileDeleted: @MainActor () async -> Void
    ) async throws {
        try requireCurrentSession(session)
        try await requireDeletable(endsSubscriptions)
        // From here the lists wait for this deletion, so every way out of it gives them again.
        do {
            try Self.requireNotTakenOver()
            try requireCurrentSession(session)
            try await takeBackLists()
            // The send can take long enough for another phone to take over meanwhile.
            try Self.requireNotTakenOver()
            try requireCurrentSession(session)
            if !isRingAdoptedIdentity {
                let wasNoted = Self.isDeletionNoted(for: session.publicKey)
                // Noted first, as the app can be closed before the sign-out. They go meanwhile, so the deletion waits for nothing.
                Self.noteDeletion(of: session.publicKey)
                if !wasNoted {
                    Self.publishPublicEndpoints()
                }
            }
            // A lost reply or a failure deleting Bitkit's copy can leave the pubky.app profile gone.
            // Only a fresh profile read or save can bring its public endpoints back.
            defer {
                if isCurrent(session), !isRingAdoptedIdentity {
                    invalidateProfileLoads()
                    // A save that fails from now on must not run it again, as it could open the setup or end the noted deletion.
                    profileReadAwaitingSaves = nil
                    deletedProfiles += 1
                }
            }
            let delete = profileDeleter
            try await Task.detached {
                try await delete(session.publicKey)
            }.value
        } catch {
            await giveListsAgain()
            // The app may have closed the wallet meanwhile, which nothing opens during a deletion.
            // Also when the deletion was cancelled.
            if isCurrent(session) {
                Self.isWalletStartOwedAfterDeletion = true
            }
            throw error
        }

        try requireCurrentSession(session)
        await afterProfileDeleted()
        try requireCurrentSession(session)
        invalidateProfileLoads()
        try await signOut(allowDuringProfileDeletion: true)
    }

    private func writeProfile(
        name: String,
        bio: String,
        imageUrl: String?,
        links: [PubkyProfileLink],
        tags: [String] = [],
        baseRevision: String? = nil,
        baseTagsUnread: Bool = false,
        baseTags: [String]? = nil,
        triedTags: Set<String> = [],
        expectedIdentity: String? = nil,
        isPhotoToFollow: Bool = false,
        keepsDeletion: Bool = false
    ) async throws -> (profile: PubkyProfile?, tagsNotSavedAt: String?) {
        var profileData = PubkyProfileData(
            name: name,
            bio: bio,
            image: imageUrl,
            links: links.map { PubkyProfileData.Link(label: $0.label, url: $0.url) },
            tags: tags
        )
        profileData.baseRevision = baseRevision
        profileData.baseTagsUnread = baseTagsUnread
        profileData.baseTags = baseTags
        profileData.triedTags = triedTags
        profileData.isPhotoToFollow = isPhotoToFollow
        profileData.keepsDeletion = keepsDeletion
        let saveId = UUID()
        profileData.saveId = saveId

        let publish = profilePublisher
        do {
            try await Task.detached {
                try await publish(profileData, expectedIdentity)
            }.value
        } catch let PubkyAppProfileError.tagsNotSaved(revision) {
            // The other fields are on pubky.app; the caller decides what that means for its flow.
            return await (savedProfile(saveId), revision)
        }
        return await (savedProfile(saveId), nil)
    }

    private func discardAbandonedSession(since began: SessionState) async -> Bool {
        await discardAbandonedSession(
            since: began,
            revokeSessionAccess: {
                try await Task.detached {
                    try await PubkyService.signOut()
                }.value
            },
            forgetSessionAccess: {
                try await Task.detached {
                    try await PubkyService.forgetSessionAccess()
                }.value
            }
        )
    }

    /// Ends the session of a sign-in that began at `began`, unless that no longer holds it. Returns whether the identity is gone with it.
    @discardableResult
    private func discardAbandonedSession(
        since began: SessionState,
        revokeSessionAccess: @escaping () async throws -> Void,
        forgetSessionAccess: @escaping () async throws -> Void
    ) async -> Bool {
        let leaveTeardown = await Self.enterTeardown()
        defer { leaveTeardown() }
        guard Self.holdsSession(since: began) else { return false }
        // A teardown like the others: work started on the session before it is over.
        Self.sessionRevision = UUID()
        // Sign-up may have started the Paykit wallet on this session, so it stops before the session goes, as at sign-out.
        await Self.beginProfileTeardown()
        await Self.stopPaykitWallet(false)
        var isCleared = false
        do {
            try await revokeSessionAccess()
            isCleared = true
        } catch {
            Logger.warn("Failed to revoke abandoned Pubky session: \(error)", context: "PubkyProfileManager")
            do {
                try await forgetSessionAccess()
                isCleared = true
            } catch {
                Logger.warn("Failed to forget abandoned Pubky session access: \(error)", context: "PubkyProfileManager")
            }
        }
        await Self.endProfileTeardown()
        // Counted with no suspension left before the next teardown starts, as the other teardowns do.
        if isCleared {
            Self.identityClears += 1
        }
        return isCleared
    }

    #if DEBUG
        func completeSignupAuthenticationForTesting(
            publicKey: String,
            registerIdentity: () async throws -> PubkyRegisteredIdentity,
            approveAuth: @escaping () async throws -> Void,
            activateIdentity: (PubkyRegisteredIdentity) async throws -> Void,
            authorizationTimeout: Duration = .seconds(30)
        ) async throws {
            try await completeSignupAuthentication(
                publicKey: publicKey,
                registerIdentity: registerIdentity,
                approveAuth: approveAuth,
                activateIdentity: activateIdentity,
                authorizationTimeout: authorizationTimeout
            )
        }

        func discardAbandonedSessionForTesting(
            revokeSessionAccess: @escaping () async throws -> Void,
            forgetSessionAccess: @escaping () async throws -> Void
        ) async {
            await discardAbandonedSession(
                since: Self.sessionState,
                revokeSessionAccess: revokeSessionAccess,
                forgetSessionAccess: forgetSessionAccess
            )
        }

        func completeRingAdoptionForTesting(publicKey: String) async throws -> PubkyProfile? {
            try await completeRingAdoption(publicKey: publicKey)
        }

        /// `saveProfile` without its check for a stored session secret.
        @discardableResult
        func saveProfileForTesting(
            name: String,
            bio: String,
            links: [PubkyProfileLink],
            tags: [String],
            avatarImage: UIImage? = nil,
            keepsDeletion: Bool = false
        ) async throws -> Bool {
            guard let session = currentSession else { return false }
            return try await saveProfileEdit(
                name: name,
                bio: bio,
                links: links,
                tags: tags,
                avatarImage: avatarImage,
                baseRevision: profile?.revision,
                baseTagsUnread: profile?.tagsUnread ?? false,
                keepsDeletion: keepsDeletion,
                session: session
            )
        }

        func clearAuthenticatedStateForTesting() {
            clearAuthenticatedState()
        }
    #endif

    // MARK: - Profile

    func loadProfile() async {
        if !isInitialized, let initializationTask {
            await initializationTask.value
            guard !Task.isCancelled else { return }
        }
        guard publicKey != nil else {
            await loadReadOnlyProfile()
            return
        }
        guard let pk = publicKey, let read = beginProfileRead(.load, publicKey: pk, generation: profileWriteGeneration) else { return }
        defer { endProfileRead(read) }
        let resolve = remoteProfileResolver

        do {
            #if DEBUG
                try ConnectionRecoveryTestFault.check("profile:load")
            #endif
            let loadedProfile = try await Task.detached {
                try await resolve(pk)
            }.value
            showLoadedProfile(loadedProfile, of: read)
        } catch PubkyServiceError.profileNotFound {
            showMissingProfile(of: read)
        } catch {
            Logger.error("Failed to load profile: \(error)", context: "PubkyProfileManager")
        }
    }

    /// The profile Create Profile starts from. The signed-in pubky's shows from then on, as after `loadProfile`.
    func loadProfileToRestore(publicKey pk: String) async throws -> PubkyProfile {
        // Runs beside a load in flight, so it isn't the one `profileReadInFlight` holds.
        let read = newProfileRead(.load, publicKey: pk)
        do {
            let loadedProfile = try await remoteProfileResolver(pk)
            showLoadedProfile(loadedProfile, of: read)
            return loadedProfile
        } catch PubkyServiceError.profileNotFound {
            showMissingProfile(of: read)
            throw PubkyServiceError.profileNotFound
        }
    }

    /// What a failed deletion left of the profile.
    enum ProfileLeft: Equatable {
        case published(revision: String)
        /// Only Bitkit's own copy.
        case copy
        case nothing
    }

    /// Shows what a failed deletion left of the profile, and returns it where this read still applies. It decides nothing else:
    /// the public endpoints stay withdrawn and no setup opens over the question whether to try again. With nothing left, the
    /// profile stays shown without its revision and its picture, so a save creates it again without bringing that back.
    func reloadAfterFailedDeletion() async throws -> ProfileLeft? {
        guard let publicKey else { return nil }
        // Runs beside a load in flight, as one from before the deletion no longer applies.
        let read = newProfileRead(.load, publicKey: publicKey)
        do {
            let loadedProfile = try await remoteProfileResolver(publicKey)
            guard takesResult(of: read) else { return nil }
            profile = loadedProfile
            cacheProfileMetadata(loadedProfile)
            return loadedProfile.revision.map { ProfileLeft.published(revision: $0) } ?? .copy
        } catch PubkyServiceError.profileNotFound {
            guard takesResult(of: read) else { return nil }
            if var deletedProfile = profile?.withImageUrl(nil) {
                deletedProfile.revision = nil
                profile = deletedProfile
                cacheProfileMetadata(deletedProfile)
            }
            return .nothing
        } catch {
            Logger.warn("Failed to load the profile after its deletion failed: \(error)", context: "PubkyProfileManager")
            throw error
        }
    }

    /// Whether the read's result still tells about the signed-in profile: since it began, neither the session nor the profile
    /// changed, and no read that began later ended.
    private func takesResult(of read: ProfileRead) -> Bool {
        guard publicKey == read.publicKey, profileWriteGeneration == read.generation, read.number > lastProfileReadTaken else { return false }
        lastProfileReadTaken = read.number
        // A load that began before it no longer applies, so it holds back no new one.
        if let overtaken = profileReadInFlight, overtaken.number < read.number {
            endProfileRead(overtaken)
        }
        return true
    }

    /// A profile deleted on pubky.app is set up again rather than left unreachable.
    private func showMissingProfile(of read: ProfileRead) {
        guard takesResult(of: read) else { return }
        Logger.info("Profile no longer exists, starting profile setup", context: "PubkyProfileManager")
        profile = nil
        if PubkyPublicKeyFormat.matches(cachedProfileOwner, read.publicKey) {
            clearCachedProfileMetadata()
        }
        setProfileSetupPending(true)
    }

    private func showLoadedProfile(_ loadedProfile: PubkyProfile, of read: ProfileRead) {
        guard takesResult(of: read) else { return }
        profile = loadedProfile
        readOnlyProfile = nil
        cacheProfileMetadata(loadedProfile)
        // Created on pubky.app meanwhile. Bitkit's own copy has no revision, and is still to be published there.
        if loadedProfile.revision != nil {
            endProfileSetup()
        }
    }

    private func loadReadOnlyProfile() async {
        guard sessionRestorationDeferred, Self.sessionMutationCount == 0 else { return }
        let revision = Self.sessionRevision
        let pk = await Task.detached {
            Self.activeSecretKeyHex().flatMap { try? Self.publicKeyFromSecretKey($0) }
        }.value
        guard revision == Self.sessionRevision, Self.sessionMutationCount == 0,
              sessionRestorationDeferred, publicKey == nil
        else { return }
        guard let pk else {
            readOnlyProfile = nil
            return
        }
        if readOnlyProfile?.publicKey != pk || readOnlyProfile?.revision != revision {
            readOnlyProfile = (pk, nil, revision)
        }
        guard readOnlyProfile?.profile == nil,
              let read = beginProfileRead(.load, publicKey: pk, generation: profileWriteGeneration)
        else { return }
        defer { endProfileRead(read) }
        let resolve = remoteProfileResolver
        do {
            let loaded = try await Task.detached { try await resolve(pk) }.value
            guard revision == Self.sessionRevision, Self.sessionMutationCount == 0,
                  sessionRestorationDeferred, publicKey == nil, profileWriteGeneration == read.generation
            else { return }
            readOnlyProfile = (pk, loaded, revision)
        } catch {
            Logger.warn("Failed to load read-only Pubky profile: \(error)", context: "PubkyProfileManager")
        }
    }

    /// Fetch a remote profile by public key. Returns nil if no profile exists.
    func fetchRemoteProfile(publicKey: String) async -> PubkyProfile? {
        do {
            return try await remoteProfileResolver(publicKey)
        } catch {
            Logger.debug("No remote profile found for \(PubkyPublicKeyFormat.redacted(publicKey)): \(error)", context: "PubkyProfileManager")
            return nil
        }
    }

    nonisolated static func resolveRemoteProfile(publicKey: String) async throws -> PubkyProfile {
        let normalizedKey = PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
        if let snapshot = try await PubkyService.fetchPubkyProfileWithRevision(publicKey: normalizedKey) {
            return PubkyProfile(publicKey: normalizedKey, pubkyProfile: snapshot.profile)
        }

        throw PubkyServiceError.profileNotFound
    }

    /// Sets a profile this device just wrote or chose, dropping any remote read that started before it, including one
    /// that waits for saves in flight.
    private func commitProfile(_ newProfile: PubkyProfile) {
        invalidateProfileLoads()
        profileReadAwaitingSaves = nil
        profile = newProfile
        cacheProfileMetadata(newProfile)
    }

    private func invalidateProfileLoads() {
        profileWriteGeneration += 1
    }

    /// The running read whose result can still apply, which the next write drops.
    private var applicableProfileRead: ProfileRead? {
        profileReadInFlight.flatMap { $0.generation == profileWriteGeneration ? $0 : nil }
    }

    /// Nil, starting nothing, while a read whose result can still apply runs, or once a write since `generation` has
    /// already dropped this one.
    private func beginProfileRead(_ kind: ProfileRead.Kind, publicKey: String, generation: Int) -> ProfileRead? {
        guard generation == profileWriteGeneration, applicableProfileRead == nil else { return nil }
        let read = newProfileRead(kind, publicKey: publicKey)
        profileReadInFlight = read
        isLoadingProfile = true
        return read
    }

    private func newProfileRead(_ kind: ProfileRead.Kind, publicKey: String) -> ProfileRead {
        profileReadsBegun += 1
        return ProfileRead(number: profileReadsBegun, kind: kind, publicKey: publicKey, generation: profileWriteGeneration)
    }

    private func endProfileRead(_ read: ProfileRead) {
        guard profileReadInFlight?.number == read.number else { return }
        profileReadInFlight = nil
        isLoadingProfile = false
    }

    /// Runs the read that saves dropped again once no save is in flight, as long as the failed save's session is still signed
    /// in. A save that starts before it runs takes the read over instead.
    private func rerunProfileReadAwaitingSaves(afterFailedSaveIn session: SignedInSession) {
        Task {
            guard profileSavesInFlight == 0,
                  currentSession == session,
                  let awaiting = profileReadAwaitingSaves,
                  awaiting.session == session
            else { return }
            profileReadAwaitingSaves = nil
            switch awaiting.read.kind {
            case .load:
                await loadProfile()
            case let .reusedRingProfileRefresh(adoptionRevision):
                await refreshReusedRingProfile(
                    publicKey: awaiting.read.publicKey,
                    generation: profileWriteGeneration,
                    adoptionRevision: adoptionRevision
                )
            }
        }
    }

    // MARK: - Pubky Ring Choice Rows

    /// Looks up the rows that have no cached result, joining the live lookup of a row that has one. Cancelling the caller
    /// cancels each of its lookups that no other caller still waits on, so a screen the user has left stops queueing for
    /// read slots without stopping rows another choice screen still shows.
    func loadRingIdentityProfiles(_ pubkys: [String]) async {
        let lookups = Set(pubkys.compactMap(PubkyPublicKeyFormat.normalized)).compactMap { joinRingIdentityLookup($0) }

        await withTaskCancellationHandler {
            for lookup in lookups {
                await lookup.task.value
            }
        } onCancel: {
            for lookup in lookups where lookup.loaders.leave() {
                lookup.task.cancel()
            }
            // This handler runs off the main actor, so the stopped rows leave the published set on it.
            Task { @MainActor [weak self] in self?.publishRingIdentityLookupsInFlight() }
        }
    }

    /// Forgets the misses on returning to the app, since the user may have just published that pubky in Pubky Ring.
    func forgetRingIdentityMisses() {
        ringIdentityMisses.removeAll()
    }

    /// Stops every row lookup but `pubky`'s, whose result adoption can still reuse if it lands before sign-in finishes.
    /// A stopped lookup records no miss, so the next load looks that row up again.
    func cancelRingIdentityLookups(except pubky: String) {
        let keptKey = PubkyPublicKeyFormat.normalized(pubky)
        for (key, lookup) in ringIdentityLookups where key != keptKey {
            lookup.task.cancel()
        }
        publishRingIdentityLookupsInFlight()
    }

    private func joinRingIdentityLookup(_ key: String) -> RingIdentityLookup? {
        guard ringIdentityProfiles[key] == nil, !ringIdentityMisses.contains(key) else { return nil }
        // A cancelled lookup records no miss when it fails, so it cannot stand in for a live one, and one every caller
        // has left is being cancelled.
        if let lookup = ringIdentityLookups[key], !lookup.task.isCancelled, lookup.loaders.join() {
            return lookup
        }
        return startRingIdentityLookup(key)
    }

    private func startRingIdentityLookup(_ key: String) -> RingIdentityLookup {
        let id = UUID()
        let resolve = remoteProfileResolver
        let task = Task {
            var foundProfile: PubkyProfile?
            do {
                foundProfile = try await resolve(key)
            } catch {
                Logger.debug("No profile found for Pubky Ring key \(PubkyPublicKeyFormat.redacted(key)): \(error)", context: "PubkyProfileManager")
            }
            finishRingIdentityLookup(key, id: id, foundProfile: foundProfile)
        }
        let lookup = (id: id, task: task, loaders: RingIdentityLookupLoaders())
        ringIdentityLookups[key] = lookup
        publishRingIdentityLookupsInFlight()
        return lookup
    }

    /// Runs on the lookup's own task, so `Task.isCancelled` is that lookup's cancellation.
    private func finishRingIdentityLookup(_ key: String, id: UUID, foundProfile: PubkyProfile?) {
        // A newer lookup or a cache clear has replaced this one, so its result may be stale.
        guard ringIdentityLookups[key]?.id == id else { return }
        ringIdentityLookups[key] = nil

        if let foundProfile {
            ringIdentityProfiles[key] = foundProfile
        } else if !Task.isCancelled {
            ringIdentityMisses.insert(key)
        }
        publishRingIdentityLookupsInFlight()
    }

    private func clearRingIdentityProfiles() {
        ringIdentityLookups.values.forEach { $0.task.cancel() }
        ringIdentityLookups.removeAll()
        ringIdentityMisses.removeAll()
        ringIdentityProfiles.removeAll()
        publishRingIdentityLookupsInFlight()
    }

    private func publishRingIdentityLookupsInFlight() {
        ringIdentityLookupsInFlight = Set(ringIdentityLookups.filter { !$0.value.task.isCancelled }.keys)
    }

    // MARK: - Sign Out

    static func clearLocalState(
        forgetSessionAccess: () async throws -> Void = { try await PubkyService.forgetSessionAccess() },
        clearAppState: () async -> Void = { await clearLocalAppState() }
    ) async {
        let leaveTeardown = await enterTeardown()
        defer { leaveTeardown() }
        // A wipe that gave up waiting for the teardown before this one runs none of its own later.
        guard !Task.isCancelled else { return }
        // A wallet reset may revoke deletion's owner, but no replacement identity can start until deletion drains.
        try? beginSessionMutation(allowDuringProfileDeletion: true)
        defer { endSessionMutation() }
        // The identity goes, so a start an earlier failed sign-out owed it goes with it.
        isWalletStartOwedAfterDeletion = false
        // The Paykit wallet runs on this identity's key and session, so it stops before they go, as at sign-out.
        await beginProfileTeardown()
        await stopPaykitWallet(false)
        do {
            try await forgetSessionAccess()
        } catch {
            Logger.warn("Failed to forget local Pubky session access: \(error)", context: "PubkyProfileManager")
            try? PubkySessionAccessTeardown.clear { try Keychain.delete(key: $0) }
        }
        await clearAppState()
        await endProfileTeardown()
        identityClears += 1
    }

    static func clearLocalAppState() async {
        SharedPubkyKeychain.removeAllOwn()
        SharedRingEntry.removeAll()
        AdoptedPubkyReference.current = nil
        PaykitSessionRefusal.forget()
        PaykitRingNote.remove()
        await PubkyImageCache.shared.clear()
        clearCachedIdentityMetadata()
        UserDefaults.standard.removeObject(forKey: profileSetupPendingKey)
        forgetDeletion()
        // The public invoice is this identity's; a wallet never opened to withdraw it must not publish it for the next.
        await PaykitPublicEndpoints.shared.forgetInvoice()
        notifyAppStateBackupChanged()
    }

    func signOut() async throws {
        try await signOut(allowDuringProfileDeletion: false)
    }

    /// A profile deletion signs out here too, so both remove the v0.1 endpoints while the session still allows it.
    private func signOut(allowDuringProfileDeletion: Bool) async throws {
        let deadline = PubkySessionService.signOutDeadline() + (allowDuringProfileDeletion ? PaykitWalletService.leaveLimit : .zero)
        let (forget, end) = (Self.forgetUnrestoredSession, Self.endSignedInSession)
        try await signOutOrForget(
            allowDuringProfileDeletion: allowDuringProfileDeletion,
            deadline: deadline,
            forgetSessionAccess: { try await forget(deadline) },
            signOutRestored: { try await end(deadline) }
        )
    }

    /// Forgets on this device a session that never restored, which can't be ended at its homeserver; a test seam.
    static var forgetUnrestoredSession: @Sendable (ContinuousClock.Instant) async throws -> Void = {
        try await PubkyService.forgetSessionAccess(by: $0)
    }

    /// Ends a restored session at its homeserver for a sign-out or profile deletion; a test seam.
    static var endSignedInSession: @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
        try await endRestoredSession(
            removeV01Endpoints: { await PaykitV01Endpoints.removeBeforeSessionEnds(by: deadline) },
            revoke: { try await PubkyService.signOut(by: deadline) }
        )
    }

    /// Clears this app's Pubky state once a sign-out ended the session; a test seam.
    static var clearAppStateAfterSignOut: @Sendable () async -> Void = { await PubkyProfileManager.clearLocalAppState() }

    /// The v0.1 endpoints go before the revoke, which ends the session their removal signs with.
    nonisolated static func endRestoredSession(
        removeV01Endpoints: @Sendable () async -> Void,
        revoke: @Sendable () async throws -> Void
    ) async throws {
        await removeV01Endpoints()
        try await revoke()
    }

    /// Waits for a restore already running, so an identity it restores is signed out rather than only forgotten. The
    /// identity leaves this phone at `deadline` whatever the server does.
    func signOutOrForget(
        allowDuringProfileDeletion: Bool,
        deadline: ContinuousClock.Instant = PubkySessionService.signOutDeadline(),
        forgetSessionAccess: @escaping @Sendable () async throws -> Void = { try await PubkyService.forgetSessionAccess() },
        signOutRestored: @escaping @Sendable () async throws -> Void
    ) async throws {
        let clearsWhenAsked = Self.identityClears
        _ = await withDeadline(deadline) { @MainActor [self] in
            while let initializationTask {
                await initializationTask.value
            }
        }
        let isRestored = publicKey != nil
        try await signOut(
            allowDuringProfileDeletion: allowDuringProfileDeletion, clearsWhenAsked: clearsWhenAsked, deadline: deadline,
            performSessionCleanup: {
                try await Self.signOutCleanup(
                    isRestored: isRestored,
                    forgetSessionAccess: forgetSessionAccess,
                    signOutRestored: signOutRestored
                )
            }
        )
    }

    /// An identity that never restored cannot end its session, so Disconnect only forgets it on this device.
    nonisolated static func signOutCleanup(
        isRestored: Bool,
        forgetSessionAccess: @Sendable () async throws -> Void = { try await PubkyService.forgetSessionAccess() },
        signOutRestored: @Sendable () async throws -> Void
    ) async throws {
        guard isRestored else {
            try await forgetSessionAccess()
            return
        }
        try await signOutRestored()
    }

    func signOut(performSessionCleanup: @escaping @Sendable () async throws -> Void) async throws {
        try await signOut(
            allowDuringProfileDeletion: false, clearsWhenAsked: Self.identityClears, performSessionCleanup: performSessionCleanup
        )
    }

    /// `clearsWhenAsked` are the `identityClears` as this was asked for, which can be before a wait for a restore.
    private func signOut(
        allowDuringProfileDeletion: Bool,
        clearsWhenAsked: Int,
        deadline: ContinuousClock.Instant = PubkySessionService.signOutDeadline(),
        performSessionCleanup: @escaping @Sendable () async throws -> Void
    ) async throws {
        // Refused at once, as a session change would be, rather than queued behind the deletion's own sign-out.
        guard !Self.isProfileDeletionInFlight || allowDuringProfileDeletion else { throw PubkyServiceError.identityChanged }
        let leaveTeardown = await Self.enterTeardown()
        defer { leaveTeardown() }
        let retainedProfile = hasReadOnlyProfileIdentity ? readOnlyProfile : nil
        try Self.beginSessionMutation(allowDuringProfileDeletion: allowDuringProfileDeletion)
        if let retainedProfile {
            readOnlySignOutRevision = Self.sessionRevision
            readOnlyProfile = (retainedProfile.publicKey, retainedProfile.profile, Self.sessionRevision)
        }
        defer {
            readOnlySignOutRevision = nil
            Self.endSessionMutation()
        }
        let revision = Self.sessionRevision
        // Noted first, before anything of the profile goes. Before a restore only the saved credential names the identity.
        if let identity = publicKey ?? retainedProfile?.publicKey ?? PaykitWalletService.heldIdentity() {
            Self.askForV01Removal(identity)
        }
        // The Paykit wallet runs on this identity's key and session, so it stops before they go, and nothing signs in or
        // opens it again until they are gone.
        await Self.beginProfileTeardown()
        // Its records are saved as they are written, so one that stops later loses nothing.
        _ = await withDeadline(deadline) { await Self.stopPaykitWallet(allowDuringProfileDeletion) }
        let clearAppState = Self.clearAppStateAfterSignOut
        do {
            try await Task.detached {
                try await performSessionCleanup()
                await clearAppState()
            }.value
        } catch {
            await Self.endProfileTeardown()
            // A sign-in that ran meanwhile owns the identity now, and a reset or sign-out this one waited behind already
            // cleared the identity it was asked for, so either way this owes its wallet nothing.
            guard Self.sessionRevision == revision, Self.identityClears == clearsWhenAsked else { throw error }
            // The identity stays, so the wallet stopped for it opens again, once any profile deletion around this ends, and
            // its feed publishes the endpoints the teardown withdrew.
            if Self.isProfileDeletionInFlight {
                Self.isWalletStartOwedAfterDeletion = true
            } else {
                Self.startPaykitWallet()
            }
            throw error
        }
        // Here too, as one that never restored leaves without a change of `authState`.
        ToastWindowManager.shared.removePaymentToasts()
        // Before the app shows as signed out, and anyone else signs in. The wallet, which takes them away too, may still be closing. Where
        // iOS answers later than this, they go then.
        let notices = PaykitAllowanceNotifier.removeAll()
        _ = await withDeadline(PaykitAllowanceNotifier.removalDeadline) { await notices.value }
        await Self.endProfileTeardown()
        // The identity is gone, so a start an earlier failed attempt owed its wallet is dropped.
        Self.isWalletStartOwedAfterDeletion = false
        Self.identityClears += 1

        setProfileSetupPending(false)
        hasUnrestoredSession = false
        clearAuthenticatedState()
    }

    // MARK: - Cached Profile Metadata

    private static let cachedNameKey = "pubky_profile_name"
    nonisolated static let cachedIdentityKey = "pubky_profile_identity"
    private static let cachedImageUriKey = "pubky_profile_image_uri"
    private static let cachedProfileOwnerKey = "pubky_profile_owner"
    private nonisolated static let profileSetupPendingKey = "pubky_profile_setup_pending"
    private nonisolated static let profileDeletionKey = "pubky_profile_deletion"

    /// `isProfileSetupPending` for callers off the main actor.
    nonisolated static var isStoredProfileSetupPending: Bool {
        UserDefaults.standard.bool(forKey: profileSetupPendingKey)
    }

    private enum DeletionMark {
        case of(_ publicKey: String)
        /// Saved by an earlier version, which didn't store whose it was. It is the signed-in pubky's, as leaving removes it.
        case unnamed
    }

    /// Set from right before deletion until the pubky is known to have a profile again or leaves. Apart from the
    /// setup, which opens Create Profile, as the app can be closed while the profile is still there.
    private nonisolated static var deletionMark: DeletionMark? {
        let stored = UserDefaults.standard.object(forKey: profileDeletionKey)
        if let publicKey = stored as? String {
            return .of(publicKey)
        }
        return stored as? Bool == true ? .unnamed : nil
    }

    private static func noteDeletion(of publicKey: String) {
        UserDefaults.standard.set(PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey, forKey: profileDeletionKey)
    }

    private static func forgetDeletion() {
        UserDefaults.standard.removeObject(forKey: profileDeletionKey)
    }

    /// Whether a deletion of `publicKey`'s profile began and it isn't known to have one since.
    nonisolated static func isDeletionNoted(for publicKey: String) -> Bool {
        switch deletionMark {
        case let .of(deleted): deleted == PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
        case .unnamed: true
        case nil: false
        }
    }

    /// Whether the public endpoints wait for a profile: the pubky has none yet or deleted it, or its sign-in is still looking for one.
    /// They wait for any noted deletion, as they must never come back for a deleted profile.
    nonisolated static var isAwaitingProfile: Bool {
        isStoredProfileSetupPending || deletionMark != nil || isLookingForRingProfile.withLock { $0 }
    }

    /// Whether a deletion of the signed-in profile began and no live profile was read or saved since.
    var isProfileDeletionOpen: Bool {
        guard let publicKey, !isRingAdoptedIdentity else { return false }
        return Self.isDeletionNoted(for: publicKey)
    }

    private static func setLookingForRingProfile(_ isLooking: Bool) {
        isLookingForRingProfile.withLock { $0 = isLooking }
    }

    var displayName: String? {
        profile?.name ?? cachedName
    }

    var displayImageUri: String? {
        profile?.imageUrl ?? cachedImageUri
    }

    /// A saved credential proves display ownership only, never authentication or permission to write.
    var profileForDisplay: PubkyProfile? {
        profile ?? (hasReadOnlyProfileIdentity ? readOnlyProfile?.profile : nil)
    }

    var publicKeyForDisplay: String? {
        publicKey ?? (hasReadOnlyProfileIdentity ? readOnlyProfile?.publicKey : nil)
    }

    private var hasReadOnlyProfileIdentity: Bool {
        guard readOnlyProfile?.revision == Self.sessionRevision else { return false }
        // Only this Disconnect may retain display ownership; any other identity mutation invalidates it.
        return Self.sessionMutationCount == 0 ||
            (Self.sessionMutationCount == 1 && readOnlySignOutRevision == Self.sessionRevision)
    }

    /// The cached name and avatar for the authenticated or credential-verified display identity. It has no bio, links
    /// or tags, so it must never stand in for `profile`. Nil before initialization and when the cache has no matching owner.
    var cachedProfilePreview: PubkyProfile? {
        guard isInitialized,
              let publicKey = publicKeyForDisplay,
              let cachedName,
              PubkyPublicKeyFormat.matches(cachedProfileOwner, publicKey)
        else { return nil }

        return .forDisplay(publicKey: publicKey, name: cachedName, imageUrl: cachedImageUri)
    }

    private func cacheProfileMetadata(_ profile: PubkyProfile) {
        cachedName = profile.name
        cachedImageUri = profile.imageUrl
        cachedProfileOwner = profile.publicKey
        UserDefaults.standard.set(profile.name, forKey: Self.cachedNameKey)
        UserDefaults.standard.set(profile.imageUrl, forKey: Self.cachedImageUriKey)
        UserDefaults.standard.set(profile.publicKey, forKey: Self.cachedIdentityKey)
        UserDefaults.standard.set(profile.publicKey, forKey: Self.cachedProfileOwnerKey)
    }

    /// Removes the v0.1 endpoints while that is owed for a restored or signed-in identity, in the background; a test seam.
    static var removeV01EndpointsOnce: @MainActor (String) -> Void = { identity in
        guard let owed = PaykitV01Endpoints.claimOwedRemoval(identity: identity) else { return }
        Task.detached { await PaykitV01Endpoints.removeClaimed(identity: owed) }
    }

    /// Notes the v0.1 removal a sign-out or profile deletion owes the identity that leaves; a test seam.
    static var askForV01Removal: @MainActor (String) -> Void = { PaykitV01Endpoints.askForRemoval(identity: $0) }

    /// Drops the owed v0.1 removal before a session change, unless a restore named its identity; a test seam.
    static var dropUnnamedV01Removal: @MainActor () -> Void = { PaykitV01Endpoints.dropUnnamedOwedRemoval() }

    /// Opens the Paykit wallet of the signed-in identity, whether or not the node runs; a test seam. The unit suite never
    /// opens the live one.
    static var startPaykitWallet: @MainActor () -> Void = {
        guard !Env.isUnitTest else { return }
        Task.detached { await PaykitWalletService.shared.start() }
    }

    /// Signs the pubky in anew once Pubky Ring approved Bitkit while it was signed in, as the session from before isn't kept with that
    /// approval and would stay on the homeserver after the next launch; a test seam.
    static var renewSession: @MainActor (_ pubky: String) -> Void = { pubky in
        guard !Env.isUnitTest else { return }
        Task.detached {
            do {
                try await PubkyService.reauthenticate(expectedIdentity: pubky)
            } catch {
                Logger.warn("Pubky session not renewed after Pubky Ring's approval: \(error)", context: "PubkyProfileManager")
            }
        }
    }

    /// Opens the Paykit wallet before the profile is deleted, see `PaykitWalletService.openBeforeProfileDeletion`; a test seam.
    static var openPaykitWallet: @MainActor () async throws -> Void = {
        guard !Env.isUnitTest else { return }
        try await PaykitWalletService.openBeforeProfileDeletion()
    }

    /// Opens the Paykit wallet at launch before the session is restored, if this phone enrolled it; a test seam.
    static var startEnrolledPaykitWallet: @MainActor () -> Void = {
        guard !Env.isUnitTest else { return }
        Task.detached { await PaykitWalletService.shared.startEnrolled() }
    }

    /// Publishes where anyone can pay, which waits for the profile of a new pubky; a test seam.
    static var publishPublicEndpoints: @MainActor () -> Void = {
        guard !Env.isUnitTest else { return }
        Task.detached { await PaykitWalletService.shared.syncPublicEndpoints() }
    }

    /// Starts a profile teardown, from which nothing signs in or opens the Paykit wallet until it ends; a test seam.
    static var beginProfileTeardown: @MainActor () async -> Void = { await PubkySessionService.shared.beginProfileTeardown() }
    /// Ends it once the identity's keys, session and local state are gone; a test seam.
    static var endProfileTeardown: @MainActor () async -> Void = { await PubkySessionService.shared.endProfileTeardown() }
    /// Voids session work in flight, then stops the Paykit wallet, for good when its profile is deleted; a test seam.
    static var stopPaykitWallet: @MainActor (_ isProfileDeleted: Bool) async -> Void = { isProfileDeleted in
        await Task.detached {
            await PubkySessionService.shared.invalidatePendingWork()
            if isProfileDeleted {
                await PaykitWalletService.shared.deleteApp()
            } else {
                await PaykitWalletService.shared.shutdown(identityLeaves: true)
            }
            await PubkySwapsRouteService.stopBackgroundWork()
        }.value
    }

    static func activateCachedIdentity(publicKey: String, previousPublicKey: String?) {
        let owner = UserDefaults.standard.string(forKey: cachedIdentityKey) ?? previousPublicKey
        if let owner, !PubkyPublicKeyFormat.matches(owner, publicKey) {
            clearCachedIdentityMetadata()
        }
        UserDefaults.standard.set(publicKey, forKey: cachedIdentityKey)
    }

    static func clearCachedIdentityMetadata() {
        UserDefaults.standard.removeObject(forKey: cachedIdentityKey)
        UserDefaults.standard.removeObject(forKey: cachedNameKey)
        UserDefaults.standard.removeObject(forKey: cachedImageUriKey)
        UserDefaults.standard.removeObject(forKey: cachedProfileOwnerKey)
        UserDefaults.standard.removeObject(forKey: RememberedContacts.key)
    }

    private func reloadCachedProfileMetadata() {
        profile = nil
        cachedName = UserDefaults.standard.string(forKey: Self.cachedNameKey)
        cachedImageUri = UserDefaults.standard.string(forKey: Self.cachedImageUriKey)
        cachedProfileOwner = UserDefaults.standard.string(forKey: Self.cachedProfileOwnerKey)
    }

    private func clearCachedProfileMetadata() {
        cachedName = nil
        cachedImageUri = nil
        cachedProfileOwner = nil
        UserDefaults.standard.removeObject(forKey: Self.cachedNameKey)
        UserDefaults.standard.removeObject(forKey: Self.cachedImageUriKey)
        UserDefaults.standard.removeObject(forKey: Self.cachedIdentityKey)
        UserDefaults.standard.removeObject(forKey: Self.cachedProfileOwnerKey)
    }

    private func setProfileSetupPending(_ pending: Bool) {
        isProfileSetupPending = pending
        UserDefaults.standard.set(pending, forKey: Self.profileSetupPendingKey)
        if !pending {
            Self.forgetDeletion()
        }
    }

    /// The pubky has a profile now, so the endpoints that waited for one are published. Not while that is being deleted.
    private func endProfileSetup() {
        guard !isDeletingProfile, isProfileSetupPending || Self.deletionMark != nil else { return }
        setProfileSetupPending(false)
        Self.publishPublicEndpoints()
    }

    private func clearAuthenticatedState(clearCachedProfile: Bool = true, clearReadOnlyProfile: Bool = true) {
        // Automatic recovery also lands here while nothing is signed in, which must not discard the choice rows.
        let wasAuthenticated = isAuthenticated
        if clearReadOnlyProfile || wasAuthenticated {
            invalidateProfileLoads()
        }
        publicKey = nil
        profile = nil
        authState = .idle
        if clearReadOnlyProfile {
            readOnlyProfile = nil
        }
        if clearCachedProfile {
            clearCachedProfileMetadata()
            UserDefaults.standard.removeObject(forKey: RememberedContacts.key)
            restorationNeedsUpdate = false
            sessionRestorationNeedsUpdate = false
            isRemovedByRing = false
            // Not once the wallet closed, which can be after the next sign-in.
            PaykitActionsUnderWay.shared.reset()
        }
        if wasAuthenticated {
            clearRingIdentityProfiles()
        }
    }

    private func activeSessionSecret() throws -> String {
        guard let sessionSecret = try? Keychain.loadString(key: .paykitSession),
              !sessionSecret.isEmpty
        else {
            throw PubkyServiceError.sessionNotActive
        }
        return sessionSecret
    }

    // MARK: - Session & Backup Helpers

    var isAuthenticated: Bool {
        publicKey != nil
    }

    /// The signed-in session as work that started for it saw it. Work that waits compares it with `currentSession`
    /// afterwards to tell whether that session ended or changed meanwhile.
    struct SignedInSession: Hashable {
        let publicKey: String
        fileprivate let revision: UUID
    }

    /// Nil while signed out, and from the moment a sign-in, sign-out or other session change starts until it ends, so
    /// before that change clears any state. The session after a change compares different from the one before.
    var currentSession: SignedInSession? {
        guard let publicKey, Self.sessionMutationCount == 0 else { return nil }
        return SignedInSession(publicKey: publicKey, revision: Self.sessionRevision)
    }

    func requireCurrentSession(_ session: SignedInSession) throws {
        try Task.checkCancellation()
        guard isCurrent(session) else { throw PubkyServiceError.identityChanged }
    }

    /// The one identity-change check for work that outlives the moment it started: false once `session` is no longer the
    /// signed-in one, after a sign-out, an identity switch or a session replaced in place. A nil session is never current.
    func isCurrent(_ session: SignedInSession?) -> Bool {
        guard let session else { return false }
        return currentSession == session
    }

    /// Whether the session state work started in still holds: the same session, or still none for work started signed
    /// out, such as a contact link that routes to a public profile.
    func isUnchanged(since session: SignedInSession?) -> Bool {
        session.map(isCurrent) ?? (currentSession == nil)
    }

    /// The signed-in session, with the check that it is still current, for work a screen hands off; nil when signed out.
    func sessionCheck() -> (session: SignedInSession, isCurrent: @MainActor () -> Bool)? {
        guard let session = currentSession else { return nil }
        return (session, { [weak self] in self?.isCurrent(session) == true })
    }

    /// Why a contact can't be changed now: the profile is still loading or no one is signed in. Nil while signed in.
    var contactChangeRefusal: String? {
        guard currentSession == nil else { return nil }
        return isRestoringSession ? t("profile__choice_loading_profile") : t("pubky_auth__no_identity")
    }

    var automaticPaykitSession: SignedInSession? {
        guard authState == .authenticated, !isDeletingProfile else { return nil }
        return currentSession
    }

    func storedIdentityGuard() -> (@MainActor () -> Bool)? {
        guard !isAuthenticated, Self.sessionMutationCount == 0, (try? Self.hasStoredIdentity()) == true else { return nil }
        let revision = Self.sessionRevision
        // Restoration keeps this revision; identity replacement and sign-out invalidate it.
        return { [weak self] in
            self != nil && Self.sessionMutationCount == 0 && Self.sessionRevision == revision
        }
    }

    var hasLocalSecretKeyForCurrentProfile: Bool {
        Self.hasLocalSecretKey(for: publicKey)
    }

    /// The signed-in pubky is Pubky Ring's, adopted through the shared keychain, so removing it here only unlinks it.
    var isRingAdoptedIdentity: Bool {
        Self.isRingAdopted(publicKey: publicKey)
    }

    nonisolated static func isRingAdopted(publicKey: String?) -> Bool {
        guard let adopted = AdoptedPubkyReference.current, adopted.sourceApp == SharedPubkyKeychain.ringSourceApp else {
            return false
        }
        return PubkyPublicKeyFormat.matches(adopted.pubky, publicKey)
    }

    /// Whether `publicKey` is the pubky made in Bitkit, whose key is here.
    nonisolated static func isOwnPubky(
        _ publicKey: String?,
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        storedKey: () -> String? = { try? Keychain.loadString(key: .pubkySecretKey) }
    ) -> Bool {
        guard adopted == nil, let publicKey, let key = storedKey(), !key.isEmpty, let own = try? publicKeyFromSecretKey(key) else {
            return false
        }
        return PubkyPublicKeyFormat.matches(own, publicKey)
    }

    /// Whether the Pubky Ring on this phone manages `publicKey`, so Bitkit goes to Ring for what needs its signer: `isSharedByRing`, and
    /// for a pubky made in Bitkit, which Bitkit can go on without, also that Ring is still installed.
    static func isManagedByRing(
        publicKey: String?,
        storedKey: () -> String? = { try? Keychain.loadString(key: .pubkySecretKey) },
        ringPubkys: () -> [String] = SharedPubkyKeychain.listRingIdentities
    ) -> Bool {
        isSharedByRing(publicKey: publicKey, storedKey: storedKey, ringPubkys: ringPubkys)
            && (AdoptedPubkyReference.current != nil || PaykitRingLink.isInstalled())
    }

    /// Whether the wallet's lists wait for Ring, so that none of them is empty: it removed Bitkit from a pubky of its own, which is
    /// signed out then, or as `needsRingApproval`.
    var listsNeedRing: Bool {
        isRemovedByRing || Self.needsRingApproval(publicKey: publicKey)
    }

    /// Whether only Ring's approval opens the wallet of `publicKey`, a pubky made in Bitkit that Ring manages: no app of Bitkit's is
    /// enrolled for it, as after Ring removed Bitkit.
    static func needsRingApproval(
        publicKey: String?, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) -> Bool {
        guard AdoptedPubkyReference.current == nil, isManagedByRing(publicKey: publicKey) else { return false }
        do {
            let known = try PaykitRingKnowledge.of(publicKey, store: store)
            guard let marker = known.marker else { return true }
            return marker.appId == nil || marker.isRemoved || known.waitsForRing
        } catch {
            return false
        }
    }

    /// Whether `publicKey` is linked from Ring, or it was made in Bitkit, Paykit answered last that another installation signs for it, and
    /// Ring shares the same pubky. The marker keeps that answer, or `PaykitRingNote` does. Ring shares none that it only refers to, so a pubky
    /// another phone signs for stays Bitkit's to say.
    nonisolated static func isSharedByRing(
        publicKey: String?,
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore(),
        storedKey: () -> String? = { try? Keychain.loadString(key: .pubkySecretKey) },
        ringPubkys: () -> [String] = SharedPubkyKeychain.listRingIdentities
    ) -> Bool {
        if let adopted {
            return adopted.sourceApp == SharedPubkyKeychain.ringSourceApp && PubkyPublicKeyFormat.matches(adopted.pubky, publicKey)
        }
        guard isOwnPubky(publicKey, adopted: nil, storedKey: storedKey),
              (try? PaykitRingKnowledge.of(publicKey, store: store))?.isSignedElsewhere == true
        else { return false }
        return ringPubkys().contains { PubkyPublicKeyFormat.matches($0, publicKey) }
    }

    nonisolated static func hasStoredIdentity(
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current
    ) throws -> Bool {
        // The next launch signs in again with an adopted Ring key, so its reference counts as an identity.
        if adopted != nil {
            return true
        }

        for key in [KeychainEntryType.paykitSession, .pubkySecretKey] {
            if let value = try Keychain.loadString(key: key), !value.isEmpty {
                return true
            }
        }
        return false
    }

    /// The secret key to sign with: Bitkit's own if it has one, otherwise the adopted app's, read just-in-time.
    nonisolated static func activeSecretKeyHex(
        loadKeychainString: (KeychainEntryType) throws -> String? = {
            try Keychain.loadString(key: $0)
        },
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        loadSharedSecret: (String, String) -> String? = SharedPubkyKeychain.loadSecret
    ) -> String? {
        if let secretKeyHex = try? loadKeychainString(.pubkySecretKey), !secretKeyHex.isEmpty {
            return secretKeyHex
        }

        guard let adopted else {
            return nil
        }

        return loadSharedSecret(adopted.sourceApp, adopted.pubky)
    }

    nonisolated static func hasLocalSecretKey(for publicKey: String?) -> Bool {
        guard let publicKey,
              let secretKeyHex = activeSecretKeyHex(),
              let rawPublicKey = try? PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
        else {
            return false
        }

        let prefixedPublicKey = rawPublicKey.hasPrefix("pubky") ? rawPublicKey : "pubky\(rawPublicKey)"
        return PubkyPublicKeyFormat.matches(prefixedPublicKey, publicKey)
    }

    nonisolated static func hasPrivatePaymentAccess(
        for publicKey: String?,
        loadKeychainString: (KeychainEntryType) throws -> String? = {
            guard let data = try Keychain.load(key: $0) else { return nil }
            guard let value = String(data: data, encoding: .utf8) else { throw KeychainError.failedToLoad }
            return value
        },
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        loadSharedSecret: (String, String) throws -> String? = {
            try SharedPubkyKeychain.readSecret(sourceApp: $0, pubky: $1)
        }
    ) throws -> Bool {
        guard let publicKey else { return false }
        let secretKeyHex: String? = if let localSecret = try loadKeychainString(.pubkySecretKey), !localSecret.isEmpty {
            localSecret
        } else if let adopted {
            try loadSharedSecret(adopted.sourceApp, adopted.pubky)
        } else {
            nil
        }
        guard let secretKeyHex else { return false }
        let rawPublicKey = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
        let prefixedPublicKey = rawPublicKey.hasPrefix("pubky") ? rawPublicKey : "pubky\(rawPublicKey)"
        return PubkyPublicKeyFormat.matches(prefixedPublicKey, publicKey)
    }

    nonisolated static func snapshotSessionBackupState(
        loadKeychainString: (KeychainEntryType) throws -> String? = {
            try Keychain.loadString(key: $0)
        },
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current
    ) throws -> PubkySessionBackupV1? {
        // A foreign key stays with its owner, so an adopted identity has nothing to back up.
        guard adopted == nil, let secretKeyHex = try loadKeychainString(.pubkySecretKey), !secretKeyHex.isEmpty else {
            return nil
        }

        return PubkySessionBackupV1(kind: .localSeed)
    }

    /// Throws `KeychainError` while this device still holds credentials the backup replaces or removes.
    nonisolated static func restoreSessionBackupState(
        _ backup: PubkySessionBackupV1?,
        loadKeychainString: (KeychainEntryType) throws -> String? = {
            try Keychain.loadString(key: $0)
        },
        persistKeychainString: (KeychainEntryType, String) throws -> Void = { key, value in
            guard let data = value.data(using: .utf8) else {
                throw KeychainError.failedToSave
            }
            try Keychain.upsert(key: key, data: data)
        },
        deleteKeychainValue: (KeychainEntryType) throws -> Void = {
            try Keychain.delete(key: $0)
        },
        removeOwnSharedRecords: () throws -> Void = {
            try SharedPubkyKeychain.removeAllOwnOrThrow()
        },
        forgetSessionAccess: @escaping () async throws -> Void = {
            try await PubkyService.forgetSessionAccess()
        },
        signInWithSecretKey: @escaping (String) async throws -> String = {
            try await PubkyService.signIn(secretKeyHex: $0)
        },
        activateRestoredIdentity: @escaping (String) async -> Void = {
            PubkyProfileManager.activateCachedIdentity(publicKey: $0, previousPublicKey: nil)
        }
    ) async throws {
        try await beginSessionMutation()
        do {
            do {
                try await forgetSessionAccess()
            } catch {
                Logger.warn("Failed to forget existing Pubky session before restore: \(error)", context: "PubkyProfileManager")
            }

            // The key goes before the records, as nothing publishes it again once it is gone.
            try deleteKeychainValue(.pubkySecretKey)
            try removeOwnSharedRecords()
            try deleteKeychainValue(.paykitSession)
            switch backup?.kind {
            case .none:
                // No kind, or one this version no longer restores: the backup carries no usable pubky credentials.
                break
            case .localSeed:
                let secretKeyHex = try deriveLocalSecretKeyFromWalletSeed(loadKeychainString: loadKeychainString)
                try persistKeychainString(.pubkySecretKey, secretKeyHex)
                // The restored identity owns the cached metadata from here, also when the sign-in below fails and is deferred.
                let publicKey = try publicKeyFromSecretKey(secretKeyHex)
                await activateRestoredIdentity(publicKey)
                _ = try await signInWithSecretKey(secretKeyHex)
            }
        } catch {
            await endSessionMutation()
            throw error
        }
        await endSessionMutation()
    }

    private nonisolated static func initializePersistedSession() async throws -> SessionInitializationResult {
        try await PubkySessionService.shared.restorePersistedSession()
    }

    /// As a restore Bitkit makes by itself, on the user's tap.
    nonisolated static func restoreAskedSession() async throws -> SessionInitializationResult {
        try await PubkySessionService.shared.restorePersistedSession(isAsked: true)
    }

    private nonisolated static func notifyAppStateBackupChanged() {
        Task { @MainActor in
            SettingsViewModel.shared.notifyAppStateChanged()
        }
    }

    private nonisolated static func deriveLocalSecretKeyFromWalletSeed(
        loadKeychainString: (KeychainEntryType) throws -> String? = {
            try Keychain.loadString(key: $0)
        }
    ) throws -> String {
        guard let mnemonic = try loadKeychainString(.bip39Mnemonic(index: 0)),
              !mnemonic.isEmpty
        else {
            throw PubkyServiceError.authFailed("Mnemonic not found")
        }

        return try PubkyService.derivePubkySecretKey(mnemonic: mnemonic)
    }

    /// The identity this wallet's seed gives, whether or not it is signed in.
    nonisolated static func walletSeedPublicKey() throws -> String {
        try publicKeyFromSecretKey(deriveLocalSecretKeyFromWalletSeed())
    }

    nonisolated static func publicKeyFromSecretKey(_ secretKeyHex: String) throws -> String {
        let publicKey = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
        guard let normalized = PubkyPublicKeyFormat.normalized(publicKey) else {
            throw PubkyServiceError.authFailed("Invalid Pubky public key")
        }
        return normalized
    }

    nonisolated static func resolveSessionInitialization(
        savedSessionSecret: String?,
        storedSecretKeyHex: String?,
        importSession: (String) async throws -> String,
        checkRing: () async throws -> Void = {},
        signInWithSecretKey: (String) async throws -> String,
        publicKeyFromSecretKey: (String) throws -> String = {
            try PubkyProfileManager.publicKeyFromSecretKey($0)
        }
    ) async -> SessionInitializationResult {
        if let savedSessionSecret,
           !savedSessionSecret.isEmpty
        {
            do {
                let publicKey = try await importSession(savedSessionSecret)
                return .restored(publicKey: publicKey)
            } catch {
                if isTemporarySessionRestorationError(error) {
                    Logger.warn("Deferred session restoration, keeping saved session", context: "PubkyProfileManager")
                    return .restorationDeferred
                }
                Logger.warn("Failed to import saved session, attempting re-sign-in: \(error)", context: "PubkyProfileManager")
            }
        }

        do {
            try await checkRing()
        } catch is PaykitSessionRefusal.Refused {
            guard let publicKey = storedSecretKeyHex.flatMap({ try? publicKeyFromSecretKey($0) }) else { return .restorationFailed }
            return .awaitingRing(publicKey: publicKey)
        } catch is PaykitRingRemoval.RemovedByRing {
            return .removedByRing(isNew: true)
        } catch {
            Logger.warn("Pubky Ring manages the pubky, keeping saved session for retry: \(error)", context: "PubkyProfileManager")
            return isTemporarySessionRestorationError(error) ? .restorationDeferred : .restorationFailed
        }

        guard let storedSecretKeyHex,
              !storedSecretKeyHex.isEmpty
        else {
            if let savedSessionSecret,
               !savedSessionSecret.isEmpty
            {
                // A session without a reachable secret key cannot be re-established, so keep it for a later retry.
                Logger.warn("No secret key to recover session", context: "PubkyProfileManager")
                return .restorationFailed
            }

            return .noSession
        }

        do {
            _ = try await signInWithSecretKey(storedSecretKeyHex)
            let publicKey = try publicKeyFromSecretKey(storedSecretKeyHex)
            Logger.info("Re-signed in and restored session for \(publicKey)", context: "PubkyProfileManager")
            return .restored(publicKey: publicKey)
        } catch {
            Logger.warn("Re-sign-in failed, keeping saved session for retry: \(error)", context: "PubkyProfileManager")
            return isTemporarySessionRestorationError(error) ? .restorationDeferred : .restorationFailed
        }
    }

    private nonisolated static func isTemporarySessionRestorationError(_ error: Error) -> Bool {
        switch error {
        case is CancellationError, is PaykitSessionRefusal.Unread, KeychainError.failedToLoad, PubkyError.ConcurrentUpdate, PubkyError.Transport:
            return true
        default:
            return false
        }
    }
}
