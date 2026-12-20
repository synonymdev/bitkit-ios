import SwiftUI

/// A contact opened during startup can use the restored session of its original wallet.
@MainActor
struct ContactScreenSession {
    private var owner: PubkyProfileManager.RemovalPresentationOwner
    private let admission: ProfileOperationAdmission
    private let wipe: WipeCoordinator
    private let wallet: UUID?
    private var displayedKey: String?

    init(profile: PubkyProfileManager, admission: ProfileOperationAdmission = .shared, wipe: WipeCoordinator? = nil) {
        let wipe = wipe ?? .shared
        self.admission = admission
        self.wipe = wipe
        owner = profile.removalPresentationOwner
        wallet = wipe.isGateUp ? nil : admission.walletForPresentation()
        displayedKey = profile.publicKeyForDisplay
    }

    mutating func restore(in profile: PubkyProfileManager) {
        if displayedKey == nil, profile.ownsRemovalPresentation(owner) {
            displayedKey = profile.publicKeyForDisplay
        }
        if let restored = profile.restoredRemovalPresentationOwner(from: owner),
           displayedKey == nil || PubkyPublicKeyFormat.matches(displayedKey, profile.publicKey)
        {
            owner = restored
        }
    }

    private var ownsWallet: Bool {
        guard let wallet, !wipe.isGateUp else { return false }
        return admission.walletForPresentation() == wallet
    }

    private func isAdmitted(in profile: PubkyProfileManager) -> Bool {
        ownsWallet && !profile.isRestoringSession && profile.ownsRemovalPresentation(owner)
    }

    func owns(_ session: PubkyProfileManager.SignedInSession, in profile: PubkyProfileManager) -> Bool {
        ownsWallet && profile.currentSession == session
    }

    /// Shows why a contact change cannot run, so a tap on Save, Edit or Delete is never silently ignored.
    mutating func current(in profile: PubkyProfileManager, app: AppViewModel) -> PubkyProfileManager.SignedInSession? {
        restore(in: profile)
        guard isAdmitted(in: profile) else {
            app.showContactChangeRefused(profile)
            return nil
        }
        return current(in: profile, onSignedOut: app.showContactSignInRequired)
    }

    mutating func current(in profile: PubkyProfileManager, onSignedOut: () -> Void = {}) -> PubkyProfileManager.SignedInSession? {
        restore(in: profile)
        guard isAdmitted(in: profile) else { return nil }
        guard let session = profile.currentSession else {
            onSignedOut()
            return nil
        }
        return session
    }
}

extension View {
    func contactScreenSession(_ session: Binding<ContactScreenSession?>, profile: PubkyProfileManager) -> some View {
        onChange(of: profile.isRestoringSession ? nil : profile.currentSession, initial: true) {
            if session.wrappedValue == nil {
                session.wrappedValue = ContactScreenSession(profile: profile)
            }
            session.wrappedValue?.restore(in: profile)
        }
        .onChange(of: profile.publicKeyForDisplay) {
            session.wrappedValue?.restore(in: profile)
        }
    }
}

extension AppViewModel {
    func showContactSignInRequired() {
        toast(type: .warning, title: t("pubky_auth__no_identity"))
    }

    /// Says why a contact change is refused while profile cleanup is unfinished or the profile is still loading.
    func showContactChangeRefused(_ profile: PubkyProfileManager) {
        profile.refreshRemovalRecovery()
        guard let refusal = profile.contactChangeRefusal else { return }
        toast(type: .warning, title: refusal.title, description: refusal.description)
    }
}

extension PubkyProfileManager {
    /// The message the profile recovery screen shows for the cleanup that blocks contact changes, or that the profile is
    /// still loading; nil when neither holds.
    var contactChangeRefusal: (title: String, description: String?)? {
        switch removalRecovery {
        case let .pending(record):
            (t("profile__recovery_title"), t(record.scope == .profile ? "profile__recovery_pending" : "profile__recovery_wipe"))
        case .unavailable:
            (t("profile__recovery_title"), t("profile__recovery_unavailable"))
        case .ready:
            isRestoringSession ? (t("profile__choice_loading_profile"), nil) : nil
        }
    }
}
