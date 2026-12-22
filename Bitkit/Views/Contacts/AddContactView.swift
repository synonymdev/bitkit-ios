import SwiftUI

struct AddContactView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager

    let publicKey: String
    var loadPayableEndpoint: (String) async throws -> Bool = { publicKey in
        try await !PaykitContactPayment.publicDestinations(of: publicKey, includesUsdt: SettingsViewModel.shared.isUsdtEnabled).isEmpty
    }

    @State private var fetchedProfile: PubkyProfile?
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var isPaying = false
    @State private var errorMessage: String?
    @State private var canRetryError = true
    @State private var hasPayableEndpoint = false

    private var truncatedPublicKey: String {
        PubkyPublicKeyFormat.displayTruncated(normalizedPublicKey ?? publicKey)
    }

    private var normalizedPublicKey: String? {
        if case let .valid(normalizedKey) = resolveAddContactValidation(
            input: publicKey,
            ownPublicKey: pubkyProfile.publicKey,
            existingContacts: contactsManager.contacts
        ) {
            return normalizedKey
        }

        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("contacts__add_title"))
                .padding(.horizontal, 16)

            if isLoading {
                loadingContent
            } else if let profile = fetchedProfile {
                resultContent(profile)
            } else {
                errorContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .task {
            await loadProfile()
        }
        .task(id: fetchedProfile?.publicKey) { [profileKey = fetchedProfile?.publicKey] in
            guard PaykitFeatureFlags.isUIEnabled, PaykitFeatureFlags.canPayWithoutRequest, let profileKey else { return }
            let hasEndpoint = await (try? loadPayableEndpoint(profileKey)) == true
            guard !Task.isCancelled, fetchedProfile?.publicKey == profileKey else { return }
            hasPayableEndpoint = hasEndpoint
        }
    }

    // MARK: - Loading State

    @State private var dashedCircleRotation: Double = 0

    private var loadingContent: some View {
        VStack(spacing: 0) {
            CaptionMText(truncatedPublicKey, textColor: .white64)
                .padding(.top, 24)
                .padding(.bottom, 16)

            ContactAvatarLetter(source: publicKey, size: 96)
                .padding(.bottom, 24)

            DisplayText(t("contacts__add_retrieving"), accentColor: .pubkyGreen)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("AddContactRetrievingTitle")

            Spacer()

            retrievingAnimation

            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(.linear(duration: 8).repeatForever(autoreverses: false)) {
                dashedCircleRotation = 360
            }
        }
    }

    private var retrievingAnimation: some View {
        ZStack {
            Image("ellipse-outer-green")
                .resizable()
                .scaledToFit()
                .frame(width: 311, height: 311)
                .rotationEffect(.degrees(dashedCircleRotation))

            Image("ellipse-inner-green")
                .resizable()
                .scaledToFit()
                .frame(width: 207, height: 207)
                .rotationEffect(.degrees(-dashedCircleRotation))

            Image("contact-card")
                .resizable()
                .scaledToFit()
                .frame(width: 256, height: 256)
        }
    }

    // MARK: - Result State

    private func resultContent(_ profile: PubkyProfile) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    CenteredProfileHeader(
                        truncatedKey: profile.truncatedPublicKey,
                        name: profile.name,
                        bio: profile.bio,
                        imageUrl: profile.imageUrl,
                        showDivider: false
                    )
                    .padding(.top, 24)
                }
                .padding(.horizontal, 16)
            }

            Spacer()

            BottomActionBar {
                VStack(alignment: .leading, spacing: 16) {
                    BodySText(
                        t("contacts__add_disclaimer", variables: ["name": profile.name]),
                        textColor: .white50
                    )
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 16) {
                        if hasPayableEndpoint, let normalizedPublicKey {
                            CustomButton(title: t("common__pay"), variant: .secondary, isLoading: isPaying) {
                                await Self.payOnce(isPaying: $isPaying) {
                                    await payContact(normalizedPublicKey)
                                }
                            }
                            .accessibilityIdentifier("AddContactPay")
                        }

                        CustomButton(title: t("common__save"), isLoading: isSaving) {
                            await saveContact()
                        }
                        .disabled(isSaving)
                        .accessibilityIdentifier("AddContactSave")
                    }
                }
            }
        }
    }

    // MARK: - Error State

    private var errorContent: some View {
        VStack(spacing: 16) {
            Spacer()

            BodyMText(errorMessage ?? t("contacts__add_error"))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)

            CustomButton(title: canRetryError ? t("common__retry") : t("common__discard"), variant: .secondary) {
                if canRetryError {
                    await loadProfile()
                } else {
                    navigation.navigateBack()
                }
            }
            .accessibilityIdentifier(canRetryError ? "AddContactRetry" : "AddContactDiscard")

            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Data Loading

    private func loadProfile() async {
        isLoading = true
        fetchedProfile = nil
        errorMessage = nil
        canRetryError = true
        hasPayableEndpoint = false

        switch resolveAddContactValidation(
            input: publicKey,
            ownPublicKey: pubkyProfile.publicKey,
            existingContacts: contactsManager.contacts
        ) {
        case .empty, .invalidKey:
            errorMessage = t("contacts__add_error_invalid_key")
            canRetryError = false
            isLoading = false
            return
        case .ownKey:
            errorMessage = t("contacts__add_error_self")
            canRetryError = false
            isLoading = false
            return
        case .existingContact:
            errorMessage = t("contacts__add_error_existing")
            canRetryError = false
            isLoading = false
            return
        case let .valid(normalizedKey):
            let profile = await contactsManager.fetchContactProfile(publicKey: normalizedKey, includePlaceholder: true, retryTransient: true)
            guard !Task.isCancelled else { return }
            if let profile {
                fetchedProfile = profile
            } else {
                errorMessage = t("contacts__add_error")
            }
        }

        isLoading = false
    }

    // MARK: - Save Contact

    private func saveContact() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        let visit = navigation.pathGeneration

        do {
            // Any valid key: a contact that appeared or a key that became the user's own meanwhile is named by addContact.
            guard let normalizedPublicKey = PubkyPublicKeyFormat.normalized(publicKey) else {
                app.toast(type: .error, title: t("contacts__add_error_invalid_key"))
                return
            }
            // A scanned, pasted or typed key reaches this screen for a Ring identity too, whose contacts never load.
            guard !pubkyProfile.isRingAdoptedIdentity else {
                app.toast(type: .error, title: t("contacts__nav_title"), description: t("contacts__unavailable_ring"))
                return
            }

            try await contactsManager.addContact(
                publicKey: normalizedPublicKey,
                existingProfile: fetchedProfile,
                ownPublicKey: pubkyProfile.publicKey
            )
            // The user may have left while it saved; only this screen moves on.
            guard navigation.pathGeneration == visit else { return }
            navigation.path = [.contacts, .contactSaved(publicKey: normalizedPublicKey)]
        } catch is CancellationError {
            Logger.info("Contact save stopped by a session change", context: "AddContactView")
        } catch {
            Logger.error("Failed to save contact: \(error)", context: "AddContactView")
            // Signed out there is no wallet to save into; the localized title says enough.
            if pubkyProfile.publicKey == nil {
                app.toast(type: .error, title: t("contacts__edit_error"))
            } else {
                app.toast(type: .error, title: t("contacts__add_error"), description: AppViewModel.toastDescription(for: error))
            }
        }
    }
}

extension AddContactView {
    /// A payment's details can take seconds to resolve, so a second tap while one runs does nothing.
    @MainActor
    static func payOnce(isPaying: Binding<Bool>, _ pay: () async -> Void) async {
        guard !isPaying.wrappedValue else { return }
        isPaying.wrappedValue = true
        defer { isPaying.wrappedValue = false }
        await pay()
    }

    private func payContact(_ publicKey: String) async {
        await PaymentNavigationHelper.openPrivateContactPayment(
            publicKey: publicKey,
            app: app,
            currency: currency,
            settings: settings,
            alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats,
            isCurrent: PaymentNavigationHelper.contactPickCheck(app: app, sheets: sheets, visit: { navigation.pathGeneration }),
            resolvePayment: { try await PaykitContactPayment.resolve(publicKey, includesUsdt: settings.isUsdtEnabled) }
        ) { route, _ in
            navigation.navigateBack()
            sheets.showSheet(.send, data: SendConfig(view: route))
        }
    }
}

#Preview {
    NavigationStack {
        AddContactView(publicKey: "pubkyz6MkhaXgBZDvotDkL5257faiztiGiC2QtKLGpbnnEGta2doK")
            .environmentObject(AppViewModel())
            .environmentObject(CurrencyViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(ContactsManager())
            .environmentObject(PubkyProfileManager())
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(SheetViewModel())
            .environment(HwWalletManager())
    }
    .preferredColorScheme(.dark)
}
