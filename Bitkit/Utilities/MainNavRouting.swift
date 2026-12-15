import Foundation

func canRoutePubkyContactLink(
    isPaykitUIActive: Bool,
    isPubkyInitialized: Bool,
    hasLoadedContacts: Bool,
    hasSignedInIdentity: Bool
) -> Bool {
    !isPaykitUIActive || (isPubkyInitialized && (!hasSignedInIdentity || hasLoadedContacts))
}

@MainActor
func preparePubkyContactLink(
    profile: PubkyProfileManager,
    contacts: ContactsManager,
    hasStoredIdentity: () throws -> Bool = { try PubkyProfileManager.hasStoredIdentity() }
) async throws -> Bool {
    guard profile.isInitialized, profile.initializationErrorMessage == nil,
          !profile.isRestoringSession, !profile.isDeletingProfile, !Task.isCancelled
    else { return false }
    guard profile.isAuthenticated else { return (try? hasStoredIdentity()) == false }
    // Contacts of a Ring identity never load, so a contact link fails at once instead of waiting for the wallet.
    guard !profile.isRingAdoptedIdentity else { throw ContactsManagerError.ringIdentity }
    guard let session = profile.currentSession else { return false }
    do {
        try await contacts.refreshContacts(for: session.publicKey)
    } catch {
        guard !profile.isDeletingProfile, profile.currentSession == session, !Task.isCancelled else { return false }
        throw error
    }
    return !profile.isDeletingProfile && profile.currentSession == session && !Task.isCancelled
}

/// How a contact link's wait for the Paykit wallet ended.
enum ContactLinkWalletWait: Equatable {
    case open
    /// The wallet is held until the user answers the signer takeover question.
    case takeoverPending
    case timedOut
}

/// Waits up to `limit` for the Paykit wallet a contact link needs, as Android does, and stops at once when a signer
/// takeover holds it. Throws `CancellationError` when the caller is cancelled or the link is no longer wanted, such as
/// after a newer link, a sign-out or a profile deletion.
func awaitContactLinkWallet(
    limit: Duration = .seconds(30),
    poll: Duration = .milliseconds(250),
    isWanted: @MainActor () -> Bool = { true },
    isOpen: () async -> Bool = { await PaykitWalletService.shared.nativeWallet != nil },
    isTakeoverPending: @MainActor () -> Bool = { PaykitSignerTakeover.shared.isPending }
) async throws -> ContactLinkWalletWait {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: limit)
    while true {
        guard await isWanted() else { throw CancellationError() }
        let isOpen = await isOpen()
        // The check can outlast a sign-out or deletion, whose link then gets no answer.
        guard await isWanted() else { throw CancellationError() }
        if isOpen {
            return .open
        }
        if await isTakeoverPending() {
            return .takeoverPending
        }
        guard clock.now < deadline else { return .timedOut }
        try await Task.sleep(for: poll)
    }
}

func pubkyContactPublicKeyForRouting(from url: URL, isPaykitUIActive: Bool) throws -> String? {
    guard isPaykitUIActive else { return nil }
    guard let publicKey = PubkyContactLink.publicKey(from: url) else {
        throw ContactsManagerError.invalidPublicKey
    }
    return publicKey
}

@MainActor
func routePublicContactIfSignedOut(
    publicKey: String,
    profile: PubkyProfileManager,
    navigation: NavigationViewModel,
    hasStoredIdentity: () throws -> Bool = { try PubkyProfileManager.hasStoredIdentity() }
) -> Bool {
    guard !profile.isAuthenticated, !profile.isRestoringSession, !profile.isDeletingProfile, !Task.isCancelled,
          (try? hasStoredIdentity()) == false
    else { return false }
    navigation.navigate(.addContact(publicKey: publicKey))
    return true
}

@MainActor
func prepareAndRoutePendingDeepLink(
    preparation: () async -> Void,
    routing: () async -> Void
) async {
    await preparation()
    guard !Task.isCancelled else { return }
    await routing()
}

enum PendingProfileSetupResumeState {
    case inactive
    case waiting
    case ready

    func shouldResume(didResume: inout Bool) -> Bool {
        if self == .inactive {
            didResume = false
        }
        guard self == .ready, !didResume else { return false }
        didResume = true
        return true
    }
}

func resolvePendingProfileSetupResumeState(
    isProfileSetupPending: Bool,
    isAuthenticated: Bool,
    hasActiveSheet: Bool,
    isReplacingSheet: Bool,
    currentRoute: Route?
) -> PendingProfileSetupResumeState {
    guard isProfileSetupPending else { return .inactive }
    guard isAuthenticated, !hasActiveSheet, !isReplacingSheet, currentRoute != .createProfile else {
        return .waiting
    }
    return .ready
}
