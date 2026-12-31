import SwiftUI

struct ContactDetailView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var settings: SettingsViewModel
    @EnvironmentObject var sheets: SheetViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager

    let publicKey: String
    var showsDeleteAction = false

    @State private var profile: PubkyProfile?
    @State private var isLoading = true
    @State private var showAddTagSheet = false
    @State private var hasResolvedContactFromContacts = false
    @State private var showDeleteConfirmation = false
    /// Whether the session the delete confirmation opened in is still the signed-in one.
    @State private var isDeleteSessionCurrent: (@MainActor () -> Bool)?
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
        .task { contactsManager.refreshPaymentRequestReach(of: publicKey) }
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
                Task { await deleteContact() }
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
            if PaykitFeatureFlags.isUIEnabled {
                GradientCircleButton(icon: "coins", accessibilityLabel: t("wallet__send"), isLoading: isPayLoading) {
                    onPayTapped()
                }
                .accessibilityIdentifier("ContactPay")
            }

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
                guard let check = app.sessionForContactChange(pubkyProfile) else { return }
                if showsDeleteAction {
                    isDeleteSessionCurrent = check.isCurrent
                    showDeleteConfirmation = true
                } else {
                    navigation.navigate(.editContact(publicKey: publicKey))
                }
            }
            .accessibilityIdentifier(showsDeleteAction ? "ContactDelete" : "ContactEdit")
        }
    }

    private func onPayTapped() {
        guard !isPayLoading, !isDeleting else { return }
        isPayLoading = true
        payTask = Task {
            defer { isPayLoading = false }
            let canRequest = PaykitFeatureFlags.canPayWithoutRequest ? await contactsManager.canRequestPayment(from: publicKey) : true
            guard !Task.isCancelled else { return }
            if canRequest {
                sheets.showSheet(.receive, data: ReceiveConfig(view: .requestOrPay(publicKey: publicKey)))
            } else {
                await payContact()
            }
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
        guard profile?.tags.contains(newTag) == false else { return }
        updateTags { $0.contains(newTag) ? $0 : $0 + [newTag] }
    }

    private func removeTag(_ tag: String) {
        updateTags { $0.filter { $0 != tag } }
    }

    /// Shows the change at once, then saves it, one tag change at a time, over the contact's latest profile, after the
    /// lookup of a profile the row is still waiting for. The save is dropped quietly once this Pubky session ends.
    private func updateTags(_ transform: @escaping ([String]) -> [String]) {
        guard let current = profile, let check = app.sessionForContactChange(pubkyProfile) else { return }
        profile = current.withTags(transform(current.tags))
        let change = contactsManager.updateContactTags(
            publicKey: publicKey,
            shownProfile: current,
            expectedIdentity: check.session.publicKey,
            isSessionCurrent: check.isCurrent,
            transform: transform
        )
        Task {
            do {
                try await change.value
            } catch {
                Logger.error("Failed to persist contact tags: \(error)", context: "ContactDetailView")
                app.toast(type: .error, title: t("contacts__error_saving"))
            }
        }
    }

    private func deleteContact() async {
        guard !isDeleting, isDeleteSessionCurrent?() == true else { return }
        payTask?.cancel()
        isDeleting = true
        defer { isDeleting = false }
        do {
            try await contactsManager.removeContact(publicKey: publicKey)
            app.toast(
                type: .success,
                title: t("contacts__delete_success"),
                accessibilityIdentifier: "ContactDeletedToast"
            )
        } catch is CancellationError {
            // A sign-out or reset overtook the delete, so this screen's contact belongs to a session that ended.
            return
        } catch let PaykitContactsError.activeSubscription(endsAt) {
            let description = endsAt.map {
                t("subscriptions__expires_date", variables: ["date": $0.formatted(date: .long, time: .omitted)])
            }
            app.toast(type: .error, title: t("contacts__delete_active_subscription"), description: description)
        } catch {
            Logger.error("Failed to delete contact: \(error)", context: "ContactDetailView")
            if !app.showWalletPaused(error), !app.showContactUnconfirmed(error) {
                app.toast(type: .error, title: t("contacts__delete_error"), description: AppViewModel.toastDescription(for: error))
            }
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
                    hasResolvedContactFromContacts = true
                } else if let check = pubkyProfile.sessionCheck(),
                          let fetched = await contactsManager.fetchContactProfile(publicKey: publicKey, retryTransient: true),
                          !Task.isCancelled, check.isCurrent(), !hasResolvedContactFromContacts
                {
                    // A sign-out or identity change during the lookup ends this screen's contact; and the contacts list
                    // may have listed the contact, with its own edits, while the lookup ran: it wins.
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
            isCurrent: PaymentNavigationHelper.contactPickCheck(app: app, sheets: sheets, visit: { navigation.pathGeneration }),
            resolvePayment: { try await PaykitContactPayment.resolve(publicKey, includesUsdt: settings.isUsdtEnabled, agreed: $0) }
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
            .environment(HwWalletManager())
    }
    .preferredColorScheme(.dark)
}
