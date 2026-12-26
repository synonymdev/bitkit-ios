import SwiftUI

/// What a list of the Paykit wallet shows while nothing is on it: a spinner until it was read, `empty` once that found nothing, and in
/// the place of both that something couldn't be reached, as long as that keeps something from the list.
struct PaykitEmptyList<Empty: View>: View {
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager

    let hasLoaded: Bool
    /// Whether something may be missing from it, see the models.
    let isIncomplete: Bool
    /// Whether that is as no wallet was open to read it from.
    let lacksWallet: Bool
    var loadingIdentifier = "PaymentRequestsLoading"
    @ViewBuilder let empty: Empty

    /// While the profile can't be signed in, nothing opens a wallet that isn't set up on this phone yet. One that is opens without it.
    private var isUnreached: Bool {
        let starts = PaykitWalletStarts.shared
        return (isIncomplete && starts.isUnreached) || (lacksWallet && pubkyProfile.isProfileSignInDeferred && !starts.isOpening)
    }

    var body: some View {
        if isUnreached {
            WalletUnreachedView()
        } else if hasLoaded {
            empty
        } else {
            PaymentRequestsLoadingView(identifier: loadingIdentifier)
        }
    }
}

/// The wallet opens by itself once it can. The button has it try at once.
private struct WalletUnreachedView: View {
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager

    private let starts = PaykitWalletStarts.shared

    var body: some View {
        VStack(spacing: 16) {
            BodyMText(t("pubky_auth__identity_unavailable_desc"), textColor: .white64)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            CustomButton(title: t("common__try_again"), variant: .secondary, isLoading: starts.isAsked) {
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
