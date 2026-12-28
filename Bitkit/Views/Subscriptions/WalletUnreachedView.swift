import SwiftUI

enum PaykitEmptyListContent: Equatable {
    case unreached, empty, loading

    /// A wallet that only Ring's approval opens is never an empty list.
    static func of(isUnreached: Bool, needsRingApproval: Bool, isLoaded: Bool) -> Self {
        if isUnreached || needsRingApproval {
            .unreached
        } else if isLoaded {
            .empty
        } else {
            .loading
        }
    }
}

/// What a list of the Paykit wallet shows while nothing is on it: a spinner until it was read, `empty` once that found nothing, and in
/// the place of both that something couldn't be reached, as long as that keeps something from the list.
struct PaykitEmptyList<Empty: View>: View {
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager

    let hasLoaded: Bool
    /// Whether something may be missing from it, see the models.
    let isIncomplete: Bool
    /// Whether that is as no wallet was open to read it from.
    let lacksWallet: Bool
    /// How far the import from Bitkit 3.2 is, for the list it brings payments to.
    var legacyImport: LegacyPaykitImport.Progress?
    var loadingIdentifier = "PaymentRequestsLoading"
    @ViewBuilder let empty: Empty

    /// Of the screen's time in front; leaving it ends the wait for Ring that "Try Again" started.
    @State private var visit = PaykitOpenAttempt()
    @State private var isAskingRing = false

    @EnvironmentObject private var app: AppViewModel

    /// Only Ring's approval opens the wallet, as after it removed Bitkit from a pubky made here, or brings the open one a session again,
    /// as after it ended Bitkit's: that one reads only what it holds.
    private var needsRingApproval: Bool {
        // An open wallet says so only once it was read, so that doesn't show before its entries.
        (lacksWallet || hasLoaded) && PubkyProfileManager.needsRingApproval(publicKey: pubkyProfile.publicKey)
    }

    /// While the profile can't be signed in, nothing is imported, and nothing opens a wallet that isn't set up on this phone yet. One
    /// that is opens without it.
    private var isUnreached: Bool {
        let starts = PaykitWalletStarts.shared
        return (awaitsImport && legacyImport == .unreached) || (isIncomplete && starts.isUnreached)
            || ((lacksWallet || awaitsImport) && pubkyProfile.isProfileSignInDeferred && !starts.isOpening)
    }

    /// The import needs the wallet and the sign-in, so after a sign-in that failed for good nothing waits for it.
    private var awaitsImport: Bool {
        guard let legacyImport, lacksWallet || legacyImport != .over else { return false }
        // At the start of the app, before it knows whether a profile is signed in, whose wallet is still to open.
        let isSigningIn = !pubkyProfile.isInitialized && pubkyProfile.initializationErrorMessage == nil
        return isSigningIn || (!lacksWallet && (pubkyProfile.publicKey != nil || pubkyProfile.isProfileSignInDeferred))
    }

    var body: some View {
        // One view through all three, so only leaving the list ends the wait for Ring.
        ZStack {
            switch PaykitEmptyListContent.of(
                isUnreached: isUnreached, needsRingApproval: needsRingApproval, isLoaded: hasLoaded && !awaitsImport
            ) {
            case .unreached: WalletUnreachedView(askRing: askRing)
            case .empty: empty
            case .loading: PaymentRequestsLoadingView(identifier: loadingIdentifier)
            }
        }
        .onAppear {
            visit = PaykitOpenAttempt()
            isAskingRing = false
        }
        .onDisappear {
            visit.end()
            Task { [visit] in await PaykitWalletService.shared.ringSignIn.pause(visit) }
        }
    }

    /// As on Contacts: a tap while Ring's answer is waited for opens Ring again, with the same request.
    private func askRing() {
        switch ContactsListView.retryTap(isRetrying: isAskingRing, needsRingApproval: true) {
        case .start: break
        case .reopenRing: return reopenRing()
        case .ignore: return
        }
        isAskingRing = true
        // A shop that waits for an earlier sign-in doesn't come back with this one.
        PaykitRingShopApproval.shared.signInEnded()
        Task { [visit] in
            defer {
                if visit === self.visit {
                    isAskingRing = false
                }
            }
            do {
                try await pubkyProfile.retryPaykitWallet(visit: visit)
            } catch is CancellationError {
                return
            } catch {
                toast(error)
            }
        }
    }

    private func reopenRing() {
        guard let pubky = pubkyProfile.publicKey else { return }
        Task {
            do {
                try await PaykitWalletService.shared.ringSignIn.reopenRing(for: pubky)
            } catch {
                toast(error)
            }
        }
    }

    private func toast(_ error: Error) {
        app.toast(type: .error, title: t("profile__adopt_error_title"), description: AppViewModel.toastDescription(for: error))
    }
}

private struct StartContactImportKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    /// Starts the import from Bitkit 3.2 as the app does by itself.
    var startContactImport: () -> Void {
        get { self[StartContactImportKey.self] }
        set { self[StartContactImportKey.self] = newValue }
    }
}

/// The wallet opens by itself once it can. The button has it try at once.
private struct WalletUnreachedView: View {
    /// The tap where only Ring's approval opens the wallet.
    let askRing: () -> Void

    @Environment(\.startContactImport) private var startContactImport
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager

    private let starts = PaykitWalletStarts.shared

    var body: some View {
        VStack(spacing: 16) {
            BodyMText(t("pubky_auth__identity_unavailable_desc"), textColor: .white64)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            CustomButton(title: t("common__try_again"), variant: .secondary, isLoading: starts.isAsked) {
                contactsManager.legacyPaykitImport.retryNow(startContactImport)
                // No spinner for Ring, so someone who comes back without approving can open it again.
                guard !PubkyProfileManager.needsRingApproval(publicKey: pubkyProfile.publicKey) else { return askRing() }
                await starts.tryAgain { await pubkyProfile.openUnreachedWallet() }
            }
            .accessibilityIdentifier("WalletUnreachedTryAgain")
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("WalletUnreached")
    }
}

extension PubkyProfileManager {
    /// Opens the wallet as soon as that is allowed. One that waits for the sign-in opens with it. One that is open already reads again,
    /// and the sign-in, which can take long, goes on by itself.
    func openUnreachedWallet(
        isOpen: Bool = PaykitWalletService.openWalletIdentity != nil,
        start: () async -> Void = { await PaykitWalletService.shared.startOnTap() }
    ) async {
        guard isProfileSignInDeferred else { return await start() }
        guard isOpen else { return await restoreSessionIfNeeded() }
        // It joins one that is under way.
        Task { await restoreSessionIfNeeded() }
        await start()
    }
}
