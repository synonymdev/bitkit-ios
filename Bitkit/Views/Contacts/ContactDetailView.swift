import SwiftUI

struct ContactDetailView: View {
    @AppStorage(PaykitFeatureFlags.uiEnabledKey) private var isPaykitUIEnabled = PaykitFeatureFlags.uiEnabledByDefault

    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(PaykitPaymentRequestManager.self) private var paymentRequests

    let publicKey: String
    var showsDeleteAction = false

    @State private var screenSession: ContactScreenSession?
    @State private var profile: PubkyProfile?
    @State private var isLoading = true
    @State private var showAddTagSheet = false
    @State private var hasResolvedContactFromContacts = false
    @State private var showDeleteConfirmation = false
    @State private var deleteSession: PubkyProfileManager.SignedInSession?
    @State private var deleteGeneration: ProfileOperationAdmission.Generation?
    @State private var isDeleting = false
    @State private var isPayLoading = false
    @State private var payTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t(showsDeleteAction ? "contacts__saved_title" : "contacts__detail_title"))
                .padding(.horizontal, 16)

            if isLoading {
                loadingContent
            } else if let profile {
                contactBody(profile)
            } else {
                emptyContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .contactScreenSession($screenSession, profile: pubkyProfile)
        .disabled(isDeleting)
        .allowSwipeBack(!isDeleting)
        .task {
            if let cached = contactsManager.contacts.first(where: { $0.publicKey == publicKey }) {
                profile = cached.profile
                hasResolvedContactFromContacts = true
                isLoading = false
            }
            isLoading = false
            await contactsManager.resolvePendingContactProfile(publicKey: publicKey)
        }
        .task {
            if isPaymentRequestAvailable {
                paymentRequests.startEligibleTargetRefresh(publicKey: publicKey)
            }
        }
        .onDisappear {
            payTask?.cancel()
        }
        .onReceive(contactsManager.$contacts) { updatedContacts in
            if let cached = updatedContacts.first(where: { $0.publicKey == publicKey }) {
                profile = cached.profile
                hasResolvedContactFromContacts = true
            } else if hasResolvedContactFromContacts,
                      !contactsManager.isRemoving(publicKey: publicKey)
            {
                hasResolvedContactFromContacts = false
                profile = nil
                navigation.returnToContactsAfterRemoving(publicKey: publicKey)
            }
        }
        .alert(
            t("contacts__delete_title", variables: ["name": profile?.name ?? ""]),
            isPresented: $showDeleteConfirmation
        ) {
            Button(t("contacts__delete_confirm"), role: .destructive) {
                guard let session = deleteSession, let generation = deleteGeneration else { return }
                Task { await deleteContact(session: session, generation: generation) }
            }
            Button(t("common__dialog_cancel"), role: .cancel) {}
        } message: {
            Text(t("contacts__delete_description", variables: ["name": profile?.name ?? ""]))
        }
    }

    // MARK: - Contact Body

    private func contactBody(_ profile: PubkyProfile) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                CenteredProfileHeader(
                    truncatedKey: profile.truncatedPublicKey,
                    name: profile.name,
                    bio: profile.bio,
                    imageUrl: profile.imageUrl,
                    showDivider: false,
                    nameAccessibilityIdentifier: "ContactViewName",
                    notesAccessibilityIdentifier: "ContactViewNotes"
                )
                .padding(.top, 24)
                .padding(.bottom, 24)

                contactActions
                    .padding(.bottom, 24)

                CustomDivider()

                VStack(alignment: .leading, spacing: 0) {
                    if !profile.links.isEmpty {
                        linksSection(profile)
                    }

                    tagsSection(profile)
                        .padding(.top, 16)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
        }
        .sheet(isPresented: $showAddTagSheet) {
            AddProfileTagSheet { newTag in
                addTag(newTag)
            }
        }
    }

    // MARK: - Action Buttons

    private var contactActions: some View {
        HStack(spacing: 16) {
            GradientCircleButton(icon: "coins", accessibilityLabel: t("wallet__send"), isLoading: isPayLoading) {
                payTask = Task {
                    await onPayTapped()
                }
            }
            .accessibilityIdentifier("ContactPay")

            GradientCircleButton(icon: "activity-regular", accessibilityLabel: t("wallet__activity")) {
                navigation.navigate(.contactActivity(publicKey: publicKey))
            }
            .accessibilityIdentifier("ContactActivity")

            GradientCircleButton(icon: "copy-simple", accessibilityLabel: t("common__copy")) {
                UIPasteboard.general.string = publicKey
                app.toast(type: .success, title: t("common__copied"))
            }
            .accessibilityIdentifier("ContactCopy")

            GradientCircleButton(icon: "share-regular", accessibilityLabel: t("common__share")) {
                shareContact()
            }
            .accessibilityIdentifier("ContactShare")

            GradientCircleButton(
                icon: showsDeleteAction ? "trash-regular" : "pencil-regular",
                accessibilityLabel: t(showsDeleteAction ? "common__delete" : "common__edit"),
                isLoading: isDeleting
            ) {
                if showsDeleteAction {
                    prepareDelete()
                } else {
                    guard screenSession?.current(in: pubkyProfile, app: app) != nil else { return }
                    navigation.navigate(.editContact(publicKey: publicKey))
                }
            }
            .accessibilityIdentifier(showsDeleteAction ? "ContactDelete" : "ContactEdit")
        }
    }

    private var isPaymentRequestAvailable: Bool {
        PaykitFeatureFlags.isUIAvailable && isPaykitUIEnabled
    }

    private func onPayTapped() async {
        guard !isPayLoading, !isDeleting else { return }
        isPayLoading = true
        defer { isPayLoading = false }

        let target = isPaymentRequestAvailable
            ? await paymentRequests.eligibleTarget(publicKey: publicKey, waitingAtMost: .seconds(2))
            : nil
        guard !Task.isCancelled else { return }

        if target != nil {
            sheets.showSheet(.receive, data: ReceiveConfig(view: .requestOrPay(publicKey: publicKey)))
        } else {
            await payContact()
        }
    }

    // MARK: - Links / Metadata

    private func linksSection(_ profile: PubkyProfile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(profile.links.enumerated()), id: \.element.id) { index, link in
                ProfileLinkRow(label: link.label, value: link.url, linkIndex: index)
            }
        }
    }

    // MARK: - Tags

    private func tagsSection(_ profile: PubkyProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("profile__create_tags_label"), textColor: .white64)
                .accessibilityIdentifier("ContactViewTagsHeader")

            if !profile.tags.isEmpty {
                WrappingHStack(spacing: 8) {
                    ForEach(profile.tags, id: \.self) { tag in
                        Tag(tag, icon: .close, onDelete: {
                            removeTag(tag)
                        })
                    }
                }
            }

            addTagButton
        }
    }

    private var addTagButton: some View {
        IconActionButton(
            icon: "tag",
            title: t("profile__create_add_tag"),
            accessibilityId: "ContactAddTag"
        ) {
            showAddTagSheet = true
        }
    }

    // MARK: - Tag Persistence

    private func addTag(_ newTag: String) {
        updateTags { $0 + [newTag] }
    }

    private func removeTag(_ tag: String) {
        updateTags { $0.filter { $0 != tag } }
    }

    /// Shows the change at once, then saves it, one tag change at a time, over the contact's latest profile, after the
    /// lookup of a profile the row is still waiting for. The save is dropped quietly once this Pubky session ends.
    private func updateTags(_ transform: @escaping ([String]) -> [String]) {
        let pubkyProfile = pubkyProfile
        guard let current = profile, let session = screenSession?.current(in: pubkyProfile, app: app) else { return }
        guard let generation = try? ProfileOperationAdmission.shared.snapshot() else {
            app.showContactChangeRefused(pubkyProfile)
            return
        }
        profile = current.withTags(transform(current.tags))
        let change = contactsManager.updateContactTags(
            publicKey: publicKey,
            shownProfile: current,
            expectedIdentity: session.publicKey,
            isSessionCurrent: {
                screenSession?.owns(session, in: pubkyProfile) == true && (try? ProfileOperationAdmission.shared.validate(generation)) != nil
            },
            transform: transform
        )
        Task {
            do {
                try await change.value
            } catch {
                guard screenSession?.owns(session, in: pubkyProfile) == true, !Task.isCancelled else { return }
                Logger.error("Failed to persist contact tags: \(error)", context: "ContactDetailView")
                app.toast(type: .error, title: t("contacts__error_saving"))
            }
        }
    }

    private func prepareDelete() {
        guard !isDeleting,
              let session = screenSession?.current(in: pubkyProfile, app: app) else { return }
        guard let generation = try? ProfileOperationAdmission.shared.snapshot() else {
            app.showContactChangeRefused(pubkyProfile)
            return
        }
        deleteSession = session
        deleteGeneration = generation
        showDeleteConfirmation = true
    }

    private func deleteContact(session: PubkyProfileManager.SignedInSession, generation: ProfileOperationAdmission.Generation) async {
        let admission = ProfileOperationAdmission.shared
        guard let scope = try? admission.capture() else {
            app.showContactChangeRefused(pubkyProfile)
            return
        }
        defer { admission.release(scope) }
        guard screenSession?.owns(session, in: pubkyProfile) == true, (try? admission.validate(generation)) != nil, !isDeleting else { return }
        payTask?.cancel()
        isDeleting = true
        defer { isDeleting = false }
        do {
            try await admission.withScope(scope) {
                try await contactsManager.removeContact(publicKey: publicKey) { key in
                    await PrivatePaykitService.shared.refreshSavedContactEndpoints(for: [key], savedPublicKeys: [key], wallet: wallet)
                }
            }
            guard screenSession?.owns(session, in: pubkyProfile) == true, (try? admission.validate(scope)) != nil, !Task.isCancelled else { return }
            app.toast(
                type: .success,
                title: t("contacts__delete_success"),
                accessibilityIdentifier: "ContactDeletedToast"
            )
        } catch let PubkyServiceError.activeSubscription(endsAt) {
            guard screenSession?.owns(session, in: pubkyProfile) == true, (try? admission.validate(scope)) != nil, !Task.isCancelled else { return }
            let description = endsAt.map {
                t("subscriptions__expires_date", variables: ["date": $0.formatted(date: .long, time: .omitted)])
            }
            app.toast(type: .error, title: t("contacts__delete_active_subscription"), description: description)
        } catch {
            guard screenSession?.owns(session, in: pubkyProfile) == true, (try? admission.validate(scope)) != nil, !Task.isCancelled else { return }
            Logger.error("Failed to delete contact: \(error)", context: "ContactDetailView")
            app.toast(type: .error, title: t("contacts__delete_error"))
        }
        // A refresh during a failed delete can also have dropped the contact; its screens wait for the delete, so leave here.
        if !contactsManager.contacts.contains(where: { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }) {
            navigation.returnToContactsAfterRemoving(publicKey: publicKey)
        }
    }

    // MARK: - Loading & Empty States

    private var loadingContent: some View {
        VStack {
            Spacer()
            ActivityIndicator(size: 32)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyContent: some View {
        VStack(spacing: 16) {
            Spacer()
            BodyMText(t("contacts__detail_empty_state"))
            CustomButton(title: t("profile__retry_load"), variant: .secondary) {
                isLoading = true
                defer { isLoading = false }

                if let contact = contactsManager.contacts.first(where: { $0.publicKey == publicKey }) {
                    profile = contact.profile
                } else if let fetched = await contactsManager.fetchContactProfile(publicKey: publicKey, retryTransient: true) {
                    profile = fetched
                }
            }
            .accessibilityIdentifier("ContactRetry")
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Share

    private func shareContact() {
        let activityVC = UIActivityViewController(
            activityItems: [publicKey],
            applicationActivities: nil
        )

        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let rootViewController = windowScene.windows.first?.rootViewController
        {
            var presentingVC = rootViewController
            while let presented = presentingVC.presentedViewController {
                presentingVC = presented
            }
            activityVC.popoverPresentationController?.sourceView = presentingVC.view
            presentingVC.present(activityVC, animated: true)
        }
    }

    private func payContact() async {
        await PaymentNavigationHelper.openPrivateContactPayment(
            publicKey: publicKey,
            app: app,
            currency: currency,
            settings: settings,
            alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats,
            resolvePayment: { try await PrivatePaykitService.shared.beginSavedContactPayment(to: publicKey, wallet: wallet) }
        ) { route, _ in
            sheets.showSheet(.send, data: SendConfig(view: route))
        }
    }
}

#Preview {
    NavigationStack {
        ContactDetailView(publicKey: "z6MkhaXgBZDvotDkL5257faiztiGiC2QtKLGpbnnEGta2doK")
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
