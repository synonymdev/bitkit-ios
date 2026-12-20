import SwiftUI

struct AddContactView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager

    let publicKey: String
    var loadPaymentEndpoint: (String) async throws -> Bool = PublicPaykitService.hasPayablePublicEndpoint
    var onPaymentEndpointLookupCompleted: (() -> Void)?

    @State private var screenSession: ContactScreenSession?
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
        .contactScreenSession($screenSession, profile: pubkyProfile)
        .task {
            await loadProfile()
        }
        .task(id: fetchedProfile?.publicKey) { [profileKey = fetchedProfile?.publicKey] in
            guard let profileKey, !Task.isCancelled, fetchedProfile?.publicKey == profileKey else { return }
            let hasEndpoint = await (try? loadPaymentEndpoint(profileKey)) == true
            guard !Task.isCancelled, fetchedProfile?.publicKey == profileKey else { return }
            hasPayableEndpoint = hasEndpoint
            onPaymentEndpointLookupCompleted?()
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
                        if hasPayableEndpoint {
                            CustomButton(title: t("common__pay"), variant: .secondary, isLoading: isPaying) {
                                await Self.payOnce(isPaying: $isPaying) {
                                    await payContact()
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
            if let normalizedKey = PubkyPublicKeyFormat.normalized(publicKey) {
                try? await ProfileOperationAdmission.shared.withOperation {
                    guard let session = screenSession?.current(in: pubkyProfile) else { return }
                    try pubkyProfile.requireCurrentSession(session)
                    await contactsManager.refreshContactLink(publicKey: normalizedKey, wallet: wallet)
                }
            }
            return
        case let .valid(normalizedKey):
            if let profile = await contactsManager.fetchContactProfile(publicKey: normalizedKey, includePlaceholder: true, retryTransient: true) {
                guard !Task.isCancelled else { return }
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
        let admission = ProfileOperationAdmission.shared
        guard let scope = try? admission.capture() else {
            app.showContactChangeRefused(pubkyProfile)
            return
        }
        defer { admission.release(scope) }
        guard let session = screenSession?.current(in: pubkyProfile, app: app) else { return }
        isSaving = true
        defer { isSaving = false }

        do {
            guard let normalizedPublicKey else {
                app.toast(type: .error, title: t("contacts__add_error_invalid_key"))
                return
            }

            let identity = session.publicKey
            try await admission.withScope(scope) {
                try await contactsManager.addContact(
                    publicKey: normalizedPublicKey,
                    existingProfile: fetchedProfile,
                    ownPublicKey: identity
                )
                guard screenSession?.owns(session, in: pubkyProfile) == true else { return }
                await PrivatePaykitService.shared.startExplicitContactLink(publicKey: normalizedPublicKey, expectedIdentity: identity, wallet: wallet)
                try admission.checkCurrent()
                guard screenSession?.owns(session, in: pubkyProfile) == true else { return }
                navigation.path = [.contacts, .contactSaved(publicKey: normalizedPublicKey)]
            }
        } catch {
            guard screenSession?.owns(session, in: pubkyProfile) == true, (try? admission.validate(scope)) != nil, !Task.isCancelled else { return }
            Logger.error("Failed to save contact: \(error)", context: "AddContactView")
            app.toast(type: .error, title: t("contacts__add_error"), description: error.localizedDescription)
        }
    }

    private func payContact() async {
        guard let normalizedPublicKey else {
            app.toast(type: .warning, title: t("slashtags__error_pay_title"), description: t("slashtags__error_pay_empty_msg"))
            return
        }

        do {
            switch try await Self.preparePayment(to: normalizedPublicKey, wallet: wallet) {
            case let .open(paymentRequest, contactPaymentContext):
                _ = await openContactPayment(paymentRequest: paymentRequest, contactPaymentContext: contactPaymentContext)
            case let .failure(messageKey):
                if let messageKey {
                    app.toast(
                        type: .warning,
                        title: t("slashtags__error_pay_title"),
                        description: t(messageKey)
                    )
                }
            }
        } catch {
            Logger.error("Failed to pay pubky \(PubkyPublicKeyFormat.redacted(publicKey)): \(error)", context: "AddContactView")
            if let description = PaymentNavigationHelper.contactPaymentErrorDescription(error) {
                app.toast(type: .error, title: t("slashtags__error_pay_title"), description: description)
            }
        }
    }

    enum Payment: Equatable {
        case open(paymentRequest: String, context: ContactPaymentContext)
        case failure(messageKey: String?)
    }

    /// The contacts list can still be loading when a scanned or pasted pubky opens this screen, so a key that is already a
    /// saved contact keeps its private path. A key that is not saved is paid through its public payment details.
    static func preparePayment(to publicKey: String, wallet: WalletViewModel, service: PrivatePaykitService = .shared) async throws -> Payment {
        let result = try await service.beginSavedContactPayment(to: publicKey, wallet: wallet)
        switch result {
        case let .opened(paymentRequest, privatePaymentContext, endpoints):
            return .open(
                paymentRequest: paymentRequest,
                context: ContactPaymentContext(publicKey: publicKey, privatePaymentContext: privatePaymentContext, endpoints: endpoints)
            )
        case .noEndpoint, .notOpened, .privateLinkPending, .waitingForUpdatedPaymentList:
            return .failure(messageKey: result.contactPaymentFailureMessageKey)
        }
    }

    /// A private payment can take seconds to resolve, so a second tap while one runs does nothing.
    @MainActor
    static func payOnce(isPaying: Binding<Bool>, _ pay: () async -> Void) async {
        guard !isPaying.wrappedValue else { return }
        isPaying.wrappedValue = true
        defer { isPaying.wrappedValue = false }
        await pay()
    }

    @MainActor
    private func openContactPayment(paymentRequest: String, contactPaymentContext: ContactPaymentContext) async -> Bool {
        guard app.claimContactPaymentContext(contactPaymentContext) else { return false }

        do {
            try await app.handleScannedData(
                paymentRequest,
                claimedContactPaymentContext: contactPaymentContext,
                alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats
            )
        } catch is CancellationError {
            if app.ownsContactPaymentContext(contactPaymentContext) {
                app.resetSendState()
            }
            return false
        } catch {
            guard app.ownsContactPaymentContext(contactPaymentContext) else { return false }
            app.resetSendState()
            Logger.warn("Failed to decode contact payment request: \(error)", context: "AddContactView")
            app.toast(
                type: .warning,
                title: t("slashtags__error_pay_title"),
                description: t("slashtags__error_pay_not_opened_msg")
            )
            return false
        }

        guard app.ownsContactPaymentContext(contactPaymentContext) else { return false }
        guard let route = PaymentNavigationHelper.contactPaymentRoute(app: app, currency: currency, settings: settings) else {
            app.resetSendState()
            return false
        }

        navigation.navigateBack()
        sheets.showSheet(.send, data: SendConfig(view: route))
        return true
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
            .environmentObject(WalletViewModel())
            .environment(HwWalletManager())
    }
    .preferredColorScheme(.dark)
}
