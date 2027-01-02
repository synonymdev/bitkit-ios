import PhotosUI
import SwiftUI

struct EditProfileView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var sheets: SheetViewModel

    @State private var form = EditProfileForm()
    @State private var isSaving = false
    @State private var isDeleting = false
    @State private var showDeleteConfirmation = false
    @State private var showDeleteFailureOptions = false
    @State private var isAskingBeforeDelete = false
    /// Whether the user is told that the deletion ends the active subscriptions, which it does only then.
    @State private var endsSubscriptions = false
    @State private var showActiveSubscriptions = false
    /// When the last one that keeps the profile ends, where each has an end date.
    @State private var subscriptionsEndAt: Date?

    var body: some View {
        let copy = pubkyProfile.isRingAdoptedIdentity ? RemovalCopy.unlink : RemovalCopy.delete

        ZStack {
            ProfileEditFormView(
                navigationTitle: t("profile__edit_nav_title"),
                name: $form.username,
                bio: $form.bio,
                links: $form.links,
                tags: $form.tags,
                publicKey: pubkyProfile.publicKey ?? "...",
                publicKeyLabel: t("profile__create_pubky_display_label"),
                bioPlaceholder: t("profile__create_bio_placeholder"),
                isSaving: isSaving,
                maxLinks: PubkyAppProfileLimits.maxLinks,
                webLinksOnly: true,
                linkErrors: linkErrors,
                isNameValid: PubkyAppProfileLimits.isValidName,
                footerNote: t("profile__edit_public_note"),
                deleteLabel: copy.label,
                deleteSectionCaption: copy.sectionCaption,
                deleteActionStyle: .buttonWithIcon(icon: copy.icon, isSystemIcon: copy.isSystemIcon),
                onSave: { await saveProfile() },
                onCancel: {
                    form.isShown = false
                    navigation.navigateBack()
                },
                onDelete: { askBeforeDelete() }
            ) {
                avatarPicker
            }

            if isDeleting {
                BlockingProgressOverlay()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bottomSafeAreaPadding()
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .disabled(isDeleting)
        .task {
            form.open(from: pubkyProfile)
        }
        .task(id: isDeletionOpen) {
            if !isDeletionOpen {
                // The alert slides out first, and what its button starts has begun by then.
                try? await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds))
                guard !Task.isCancelled else { return }
            }
            sheets.isProfileDeletionOpen = isDeletionOpen
        }
        .onAppear { form.isShown = true }
        .onDisappear {
            form.isShown = false
            sheets.isProfileDeletionOpen = false
        }
        .onChange(of: form.username) { _, value in
            if let capped = PubkyAppProfileLimits.capped(value, to: PubkyAppProfileLimits.nameLength.upperBound) {
                form.username = capped
            }
        }
        .onChange(of: form.bio) { _, value in
            // A longer bio stored before the limit is shown in full; only an edit is cut.
            guard value != form.loaded.bio, let capped = PubkyAppProfileLimits.capped(value, to: PubkyAppProfileLimits.bioMaxLength) else { return }
            form.bio = capped
        }
        .alert(copy.title, isPresented: $showDeleteConfirmation) {
            Button(endsSubscriptions ? t("profile__delete_subscriptions_confirm") : copy.confirm, role: .destructive) {
                Task { await deleteProfile() }
            }
            Button(t(endsSubscriptions ? "common__cancel" : "common__dialog_cancel"), role: .cancel) {}
        } message: {
            Text(endsSubscriptions ? t("profile__delete_subscriptions_description") : copy.description)
        }
        .alert(copy.errorTitle, isPresented: $showDeleteFailureOptions) {
            Button(t("common__retry")) {
                Task { await deleteProfile() }
            }
            Button(t("profile__sign_out"), role: .destructive) {
                Task { await disconnectAfterFailedDelete() }
            }
            Button(t("common__dialog_cancel"), role: .cancel) {}
        } message: {
            Text(copy.errorDescription)
        }
        .alert(copy.errorTitle, isPresented: $showActiveSubscriptions) {
            Button(t("profile__manage_subscriptions")) {
                navigation.navigate(.subscriptions(showPayments: false))
            }
            Button(t("common__cancel"), role: .cancel) {}
        } message: {
            Text(activeSubscriptionsDescription)
        }
    }

    private var linkErrors: [Int: PubkyAppLinkError] {
        PubkyAppProfileStore.linkErrors(links: form.linkData, storedLinks: form.loaded.links, rejectedLink: form.rejectedLink)
    }

    // MARK: - Avatar Picker

    private var avatarPicker: some View {
        PhotosPicker(selection: $form.selectedPhotoItem, matching: .images) {
            avatarContent
        }
        .accessibilityIdentifier("EditProfileAvatar")
        .accessibilityLabel(t("profile__create_avatar_label"))
        // A newer pick cancels the load of the one before, so a slower earlier load never replaces it.
        .task(id: form.selectedPhotoItem) {
            await loadSelectedImage(form.selectedPhotoItem)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var avatarContent: some View {
        if let avatarImage = form.avatarImage {
            Image(uiImage: avatarImage)
                .resizable()
                .scaledToFill()
                .frame(width: 96, height: 96)
                .clipShape(Circle())
        } else if let imageUrl = pubkyProfile.profile?.imageUrl {
            PubkyImage(uri: imageUrl, size: 96)
        } else {
            Circle()
                .fill(Color.gray6)
                .frame(width: 96, height: 96)
                .overlay {
                    Image("picture")
                        .resizable()
                        .scaledToFit()
                        .foregroundColor(.white32)
                        .frame(width: 32, height: 32)
                }
        }
    }

    // MARK: - Image Selection

    private func loadSelectedImage(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        do {
            let data = try await item.loadTransferable(type: Data.self)
            guard !Task.isCancelled else { return }
            if let data, let uiImage = UIImage(data: data) {
                form.avatarImage = uiImage
            }
        } catch {
            guard !Task.isCancelled else { return }
            Logger.error("Failed to load selected image: \(error)", context: "EditProfileView")
        }
        form.selectedPhotoItem = nil
    }

    // MARK: - Delete Profile

    /// From the tap on Delete until the deletion ended and its last question is answered.
    private var isDeletionOpen: Bool {
        isAskingBeforeDelete || isDeleting || showDeleteConfirmation || showActiveSubscriptions || showDeleteFailureOptions
    }

    private var activeSubscriptionsDescription: String {
        let expires = subscriptionsEndAt.map {
            t("subscriptions__expires_date", variables: ["date": $0.formatted(date: .long, time: .omitted)])
        }
        return [t("profile__delete_active_subscription"), expires].compactMap(\.self).joined(separator: "\n")
    }

    private func askBeforeDelete() {
        guard !isAskingBeforeDelete, !app.showWalletPaused() else { return }
        isAskingBeforeDelete = true
        // In the tap itself, so no sheet opens before the view is updated.
        sheets.isProfileDeletionOpen = true
        Task {
            endsSubscriptions = await PaykitWalletService.hasSubscriptionsToEnd()
            showDeleteConfirmation = !isSaving && !isDeleting
            isAskingBeforeDelete = false
            if !isDeletionOpen {
                // Without a question the view may see no change at all.
                sheets.isProfileDeletionOpen = false
            }
        }
    }

    private func deleteProfile() async {
        guard !isDeleting else { return }
        guard let session = pubkyProfile.currentSession else {
            showDeleteFailureOptions = true
            return
        }

        isDeleting = true
        defer { isDeleting = false }
        do {
            try await pubkyProfile.performProfileDeletion {
                do {
                    try await performDeleteProfile(session: session)
                } catch PaykitContactsError.subscriptionsToEnd {
                    guard !Task.isCancelled, pubkyProfile.isCurrent(session) else { return }
                    endsSubscriptions = true
                    showDeleteConfirmation = true
                } catch let PaykitContactsError.activeSubscription(endsAt) {
                    guard !Task.isCancelled, pubkyProfile.isCurrent(session) else { return }
                    subscriptionsEndAt = endsAt
                    showActiveSubscriptions = true
                } catch {
                    guard !Task.isCancelled, pubkyProfile.publicKey == session.publicKey else { return }
                    showDeleteFailure(error)
                }
            }
        } catch {
            guard !Task.isCancelled, pubkyProfile.isCurrent(session) else { return }
            showDeleteFailure(error)
        }
    }

    private func showDeleteFailure(_ error: Error) {
        Logger.error("Failed to delete profile: \(error)", context: "EditProfileView")
        // A retry can't help until the user goes on with this phone.
        showDeleteFailureOptions = !app.showWalletPaused(error)
        // Where it fails, the next save tries it again.
        Task { try? await form.reloadAfterFailedDeletion(from: pubkyProfile) }
    }

    /// The contacts go once the profile is, while the session is current and the Paykit wallet open, so the same identity
    /// created again starts with none, and a failed profile delete keeps them. A failed contact delete doesn't stop the sign-out.
    private func performDeleteProfile(session: PubkyProfileManager.SignedInSession) async throws {
        // Sign-out removes the enrollment. Keep only the ID needed to check this deletion.
        let appId = pubkyProfile.isRingAdoptedIdentity ? nil : PaykitWalletService.enrollment(of: session.publicKey)?.appId
        try await pubkyProfile.deleteProfile(expectedSession: session, endsSubscriptions: endsSubscriptions) {
            await contactsManager.deleteAllContactsBestEffort()
        }
        navigation.path = [app.hasSeenProfileIntro ? .pubkyChoice : .profileIntro]
        guard let appId else { return }
        let confirmed = await PaykitPublicEndpoints.shared.isTakenDown(identity: session.publicKey, appId: appId)
        if !confirmed, pubkyProfile.publicKey == nil {
            app.toast(type: .warning, title: t("profile__delete_addresses_unconfirmed"))
        }
    }

    private func disconnectAfterFailedDelete() async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            try await pubkyProfile.signOut()
            navigation.path = [app.hasSeenProfileIntro ? .pubkyChoice : .profileIntro]
        } catch {
            app.toast(type: .error, title: t("profile__sign_out_title"), description: AppViewModel.toastDescription(for: error))
        }
    }

    // MARK: - Save Profile

    /// The save belongs to the Pubky session Save was tapped in. Once that session ends, even while the avatar still uploads
    /// or the profile publishes, it stops quietly, with no toast and no navigation.
    private func saveProfile() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }

        do {
            guard try await form.maySave(to: pubkyProfile) else { return }
        } catch {
            app.toast(type: .error, title: t("profile__edit_error_title"), description: form.errorDescription(for: error))
            return
        }
        let trimmedName = form.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PubkyAppProfileLimits.isValidName(trimmedName), linkErrors.isEmpty else { return }
        let savedLinks = form.linkData
        let savedTags = form.tags
        let sent = PubkyProfileData(name: form.username, bio: form.bio, image: nil, links: savedLinks, tags: savedTags)

        do {
            let isSaved = try await pubkyProfile.saveProfile(
                name: trimmedName,
                bio: form.bio.trimmingCharacters(in: .whitespacesAndNewlines),
                links: savedLinks.map { PubkyProfileLink(label: $0.label, url: $0.url) },
                tags: savedTags,
                avatarImage: form.avatarImage,
                baseRevision: form.baseRevision,
                baseTagsUnread: form.baseTagsUnread,
                baseTags: form.baseTags,
                triedTags: form.triedTags
            ) { stored, storedTags, unsureTags in
                // A profile that was only in Bitkit's own copy is stored by now, so a save after a failed picture starts from there.
                form.baseRevision = stored.revision
                form.baseTagsUnread = stored.tagsUnread
                form.baseTags = storedTags
                form.goOn(from: stored, sent: sent)
                form.triedTags = unsureTags
            }
            guard isSaved else { return }
            app.toast(type: .success, title: t("profile__edit_saved"), accessibilityIdentifier: "ProfileUpdatedToast")
            // The user can have left meanwhile.
            guard form.isShown else { return }
            navigation.navigateBack()
        } catch {
            Logger.error("Failed to save profile: \(error)", context: "EditProfileView")
            let rejected = PubkyAppProfileStore.rejectedLink(for: error, links: savedLinks)
            let description = rejected.map { t("profile__edit_link_error", variables: ["label": $0.label]) }
            app.toast(type: .error, title: t("profile__edit_error_title"), description: description ?? form.errorDescription(for: error))
            if form.linkData == savedLinks {
                form.rejectedLink = rejected
            }
            if case PubkyAppProfileError.changedElsewhere = error {
                await form.reloadAfterRefusedSave(from: pubkyProfile)
            } else if case let PubkyAppProfileError.tagsNotSaved(revision) = error {
                form.avatarImage = nil
                if let stored = pubkyProfile.profile, stored.revision == revision {
                    form.goOn(from: stored, sent: sent)
                }
                form.baseRevision = revision
                form.triedTags.formUnion(PubkyProfileData.changedTags(from: form.baseTags ?? [], to: savedTags))
            } else if case PubkyAppProfileError.tagsNotSavedBeforeDeletion = error {
                form.triedTags.formUnion(PubkyProfileData.changedTags(from: form.baseTags ?? [], to: savedTags))
            }
        }
    }
}

private struct RemovalCopy {
    let label: String
    let sectionCaption: String
    let icon: String
    let isSystemIcon: Bool
    let title: String
    let confirm: String
    let description: String
    let errorTitle: String
    let errorDescription: String

    static var delete: RemovalCopy {
        RemovalCopy(
            label: t("profile__delete_label"),
            sectionCaption: t("profile__edit_delete_section"),
            icon: "trash",
            isSystemIcon: false,
            title: t("profile__delete_title"),
            confirm: t("profile__delete_confirm"),
            description: t("profile__delete_description"),
            errorTitle: t("profile__delete_error_title"),
            errorDescription: t("profile__delete_error_description")
        )
    }

    static var unlink: RemovalCopy {
        RemovalCopy(
            label: t("profile__unlink_label"),
            sectionCaption: t("profile__edit_unlink_section"),
            icon: "link",
            isSystemIcon: true,
            title: t("profile__unlink_title"),
            confirm: t("profile__unlink_confirm"),
            description: t("profile__unlink_description"),
            errorTitle: t("profile__unlink_error_title"),
            errorDescription: t("profile__unlink_error_description")
        )
    }
}

#Preview {
    NavigationStack {
        EditProfileView()
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(PubkyProfileManager())
            .environmentObject(ContactsManager())
            .environmentObject(SheetViewModel())
            .environment(KeyboardManager())
    }
    .preferredColorScheme(.dark)
}
