import Foundation

func canRoutePubkyContactLink(
    isPaykitUIActive: Bool,
    isPubkyInitialized: Bool,
    hasLoadedContacts: Bool,
    hasSignedInIdentity: Bool,
    isRingIdentity: Bool = false
) -> Bool {
    // A Ring identity's contacts never load, so its links route without them.
    !isPaykitUIActive || (isPubkyInitialized && (!hasSignedInIdentity || isRingIdentity || hasLoadedContacts))
}

@MainActor
func preparePubkyContactLink(
    profile: PubkyProfileManager,
    contacts: ContactsManager,
    linkPublicKey: String? = nil,
    hasStoredIdentity: () throws -> Bool = { try PubkyProfileManager.hasStoredIdentity() }
) async throws -> Bool {
    guard profile.isInitialized, profile.initializationErrorMessage == nil,
          !profile.isRestoringSession, !profile.isDeletingProfile, !Task.isCancelled
    else { return false }
    guard profile.isAuthenticated else { return (try? hasStoredIdentity()) == false }
    // Contacts of a Ring identity never load. As for a scan, its own profile and known contacts still open; a link that
    // would open Add Contact fails at once instead of waiting for the wallet.
    if profile.isRingAdoptedIdentity {
        guard let linkPublicKey,
              PubkyPublicKeyFormat.matches(linkPublicKey, profile.publicKey)
              || contacts.contacts.contains(where: { PubkyPublicKeyFormat.matches($0.publicKey, linkPublicKey) })
        else { throw ContactsManagerError.ringIdentity }
        return !Task.isCancelled
    }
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

/// The one owner of the pending contact link's preparation: loading the contacts, and waiting for the Paykit wallet
/// while it opens, run in a single task. A contact link routes only while the main view is mounted (not behind the app
/// lock or a wipe) in an active scene, and the link and session it started with are still current; a newer link or session starts
/// over, and a profile deletion ends it.
@MainActor
final class ContactLinkRouter {
    private struct Preparation {
        let id = UUID()
        let url: URL
        let session: PubkyProfileManager.SignedInSession?
        var task: Task<Void, Never>?
    }

    typealias Prepare = @MainActor (URL, AppViewModel, PubkyProfileManager, ContactsManager, @escaping @MainActor () -> Bool) async -> Bool

    private let isPaykitUIEnabled: () -> Bool
    private let prepare: Prepare
    private var isMounted = false
    private var isSceneActive = false
    private var preparation: Preparation?

    init(isPaykitUIEnabled: @escaping () -> Bool = { PaykitFeatureFlags.isUIEnabled }, prepare: Prepare? = nil) {
        self.isPaykitUIEnabled = isPaykitUIEnabled
        self.prepare = prepare ?? { url, app, profile, contacts, isCurrent in
            await Self.prepare(url, app: app, profile: profile, contacts: contacts, isCurrent: isCurrent)
        }
    }

    func mounted(isSceneActive: Bool = true) {
        isMounted = true
        self.isSceneActive = isSceneActive
    }

    func unmounted() {
        isMounted = false
        isSceneActive = false
        cancelPreparation()
    }

    /// An inactive or background scene ends a contact link's preparation; other links keep the view's own gating.
    func sceneChanged(isActive: Bool) {
        isSceneActive = isActive
        if !isActive {
            cancelPreparation()
        }
    }

    /// Routes `app`'s pending link with `route`, once a contact link's contacts are ready.
    func handle(
        app: AppViewModel,
        profile: PubkyProfileManager,
        contacts: ContactsManager,
        route: @escaping @MainActor () async -> Void
    ) async {
        guard isPaykitUIEnabled(), profile.isInitialized,
              let url = app.pendingDeepLinkURL, PubkyContactLink.publicKey(from: url) != nil
        else {
            cancelPreparation()
            guard isMounted, !Task.isCancelled else { return }
            await route()
            return
        }
        guard isMounted, isSceneActive, !Task.isCancelled else { return }
        let session = profile.currentSession
        if let preparation, preparation.url == url, preparation.session == session, !profile.isDeletingProfile {
            return
        }
        cancelPreparation()
        guard !profile.isDeletingProfile else { return }

        let isCurrent: @MainActor () -> Bool = { [weak self, weak app, weak profile] in
            guard let self, let app, let profile else { return false }
            return isMounted && isSceneActive && app.pendingDeepLinkURL == url && profile.currentSession == session && !profile.isDeletingProfile
                && !Task.isCancelled
        }
        var started = Preparation(url: url, session: session)
        let id = started.id
        let prepare = prepare
        started.task = Task { [weak self] in
            let isReady = await prepare(url, app, profile, contacts, isCurrent)
            guard let self, preparation?.id == id else { return }
            preparation = nil
            if isReady, isCurrent() {
                await route()
            } else if isMounted, isSceneActive, app.pendingDeepLinkURL != url || profile.currentSession != session {
                // A sign-out or newer link ended this preparation; the link now pending routes for the state now.
                await handle(app: app, profile: profile, contacts: contacts, route: route)
            }
        }
        preparation = started
    }

    private func cancelPreparation() {
        preparation?.task?.cancel()
        preparation = nil
    }

    private static func prepare(
        _ url: URL,
        app: AppViewModel,
        profile: PubkyProfileManager,
        contacts: ContactsManager,
        isCurrent: @escaping @MainActor () -> Bool
    ) async -> Bool {
        do {
            return try await preparePubkyContactLink(
                profile: profile, contacts: contacts, linkPublicKey: PubkyContactLink.publicKey(from: url)
            ) && isCurrent()
        } catch is CancellationError {
            return false
        } catch PaykitContactsError.walletUnavailable {
            // The Paykit wallet may still be opening: the link waits for it within its limit, then routes or fails.
            return await prepareAfterWallet(url, app: app, profile: profile, contacts: contacts, isCurrent: isCurrent)
        } catch {
            guard isCurrent() else { return false }
            Logger.warn("Failed to load contacts before routing contact link: \(error)", context: "ContactLinkRouter")
            // A failed link is dropped, so a later foreground or session change doesn't route it again.
            app.dropPendingDeepLink(url)
            if case ContactsManagerError.ringIdentity = error {
                app.toast(type: .error, title: t("contacts__nav_title"), description: error.localizedDescription)
            } else {
                app.toast(type: .error, title: t("other__qr_error_header"), description: t("other__qr_error_text"))
            }
            return false
        }
    }

    private static func prepareAfterWallet(
        _ url: URL,
        app: AppViewModel,
        profile: PubkyProfileManager,
        contacts: ContactsManager,
        isCurrent: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let wait: ContactLinkWalletWait
        do {
            wait = try await awaitContactLinkWallet(isWanted: isCurrent)
        } catch {
            return false
        }
        guard isCurrent() else { return false }
        switch wait {
        case .open:
            do {
                return try await preparePubkyContactLink(
                    profile: profile, contacts: contacts, linkPublicKey: PubkyContactLink.publicKey(from: url)
                ) && isCurrent()
            } catch is CancellationError {
                return false
            } catch {
                Logger.warn("Failed to load contacts once the wallet opened: \(error)", context: "ContactLinkRouter")
            }
        case .takeoverPending:
            app.dropPendingDeepLink(url)
            app.toast(type: .error, title: t("contacts__signer_takeover_title"), description: t("contacts__signer_takeover_text"))
            return false
        case .timedOut:
            break
        }
        guard isCurrent() else { return false }
        app.dropPendingDeepLink(url)
        app.toast(type: .error, title: t("contacts__nav_title"), description: t("contacts__error_unavailable"))
        return false
    }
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
