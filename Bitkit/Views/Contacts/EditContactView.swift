import PhotosUI
import SwiftUI

struct EditContactView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var pubkyProfile: PubkyProfileManager

    let publicKey: String

    @State private var form = ContactEditForm()
    @State private var isSaving = false
    @State private var isDeleting = false
    @State private var showDeleteConfirmation = false
    /// Whether the session the delete confirmation opened in is still the signed-in one.
    @State private var isDeleteSessionCurrent: (@MainActor () -> Bool)?
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var avatarImage: UIImage?

    var body: some View {
        ZStack {
            ProfileEditFormView(
                navigationTitle: t("contacts__edit_title"),
                name: $form.name,
                bio: $form.bio,
                links: $form.links,
                tags: $form.tags,
                publicKey: publicKey,
                publicKeyLabel: t("profile__create_pubky_label"),
                bioLabel: t("contacts__edit_notes_label"),
                bioPlaceholder: t("contacts__edit_bio_placeholder"),
                isSaving: isSaving,
                footerNote: nil,
                deleteLabel: t("contacts__delete_label"),
                deleteActionStyle: .buttonWithIcon(),
                onSave: { await saveContact() },
                onCancel: { navigation.navigateBack() },
                onDelete: { confirmDelete() }
            ) {
                avatarSection
            }

            if isDeleting {
                BlockingProgressOverlay()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bottomSafeAreaPadding()
        .background(Color.customBlack)
        .navigationBarHidden(true)
        // The form is locked while it saves, so the save writes what it showed when Save was tapped.
        .disabled(isDeleting || isSaving)
        .allowSwipeBack(!isDeleting)
        .task {
            await loadContactData()
        }
        .alert(t("contacts__delete_title", variables: ["name": form.name]), isPresented: $showDeleteConfirmation) {
            Button(t("contacts__delete_confirm"), role: .destructive) {
                Task { await deleteContact() }
            }
            Button(t("common__dialog_cancel"), role: .cancel) {}
        } message: {
            Text(t("contacts__delete_description", variables: ["name": form.name]))
        }
    }

    // MARK: - Avatar

    private var avatarSection: some View {
        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
            Group {
                if let avatarImage {
                    Image(uiImage: avatarImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 96, height: 96)
                        .clipShape(Circle())
                } else if let imageUrl = form.imageUrl {
                    PubkyImage(uri: imageUrl, size: 96)
                } else {
                    Circle()
                        .fill(Color.gray5)
                        .frame(width: 96, height: 96)
                        .overlay {
                            Image("user-square")
                                .resizable()
                                .scaledToFit()
                                .foregroundColor(.white32)
                                .frame(width: 48, height: 48)
                        }
                }
            }
        }
        .accessibilityIdentifier("EditContactAvatar")
        .accessibilityLabel(t("profile__create_avatar_label"))
        // A newer pick cancels the load of the one before, so a slower earlier load never replaces it.
        .task(id: selectedPhotoItem) {
            await loadSelectedImage(selectedPhotoItem)
        }
        .frame(maxWidth: .infinity)
    }

    private func loadSelectedImage(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        do {
            let data = try await item.loadTransferable(type: Data.self)
            guard !Task.isCancelled else { return }
            if let data, let uiImage = UIImage(data: data) {
                avatarImage = uiImage
            }
        } catch {
            guard !Task.isCancelled else { return }
            Logger.error("Failed to load selected image: \(error)", context: "EditContactView")
        }
        selectedPhotoItem = nil
    }

    // MARK: - Data Loading

    /// Fills the form from the contact's row at once, then again once a profile the row was still waiting for arrives.
    private func loadContactData() async {
        fillFormFromContact()
        await contactsManager.resolvePendingContactProfile(publicKey: publicKey)
        fillFormFromContact()
    }

    private func fillFormFromContact() {
        guard let contact = contactsManager.contacts.first(where: { $0.publicKey == publicKey }) else { return }
        form.fill(from: contact.profile)
    }

    // MARK: - Delete

    private func confirmDelete() {
        guard !isDeleting, !isSaving, let check = app.sessionForContactChange(pubkyProfile) else { return }
        isDeleteSessionCurrent = check.isCurrent
        showDeleteConfirmation = true
    }

    private func deleteContact() async {
        guard !isDeleting, !isSaving, isDeleteSessionCurrent?() == true else { return }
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
            Logger.error("Failed to delete contact: \(error)", context: "EditContactView")
            if !app.showWalletPaused(error), !app.showContactUnconfirmed(error) {
                app.toast(type: .error, title: t("contacts__delete_error"), description: AppViewModel.toastDescription(for: error))
            }
        }
        // A refresh during a failed delete can also have dropped the contact; its screens wait for the delete, so leave here.
        if !contactsManager.contacts.contains(where: { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }) {
            navigation.returnToContactsAfterRemoving(publicKey: publicKey)
        }
    }

    // MARK: - Save

    /// The save belongs to the Pubky session Save was tapped in. Once that session ends, even while the save still waits
    /// for the contact's profile, it stops quietly, with no toast and no navigation, and writes nothing once another identity
    /// is signed in.
    private func saveContact() async {
        let pubkyProfile = pubkyProfile
        guard !isSaving, !isDeleting, !form.trimmedName.isEmpty,
              let check = app.sessionForContactChange(pubkyProfile) else { return }
        let session = check.session
        let avatarImage = avatarImage

        isSaving = true
        defer { isSaving = false }
        let visit = navigation.pathGeneration

        do {
            let savedProfile = try await contactsManager.saveContactEdit(
                publicKey: publicKey,
                expectedIdentity: session.publicKey,
                isSessionCurrent: check.isCurrent
            ) {
                fillFormFromContact()
                return try form.edit(photo: avatarImage.map(ContactPhotos.encoded))
            }
            guard let savedProfile else { return }
            form.imageUrl = savedProfile.imageUrl
            app.toast(
                type: .success,
                title: t("contacts__edit_saved"),
                accessibilityIdentifier: "ContactUpdatedToast"
            )
            // The user may have left while it saved; only this screen goes back.
            guard navigation.pathGeneration == visit else { return }
            navigation.navigateBack()
        } catch is CancellationError {
            return
        } catch {
            Logger.error("Failed to save contact: \(error)", context: "EditContactView")
            app.toast(type: .error, title: t("contacts__edit_error"))
        }
    }
}

/// The contact edit form's fields. Filling it again, such as when the contact's profile arrives after the form opened,
/// keeps every field the user has changed since the last fill.
struct ContactEditForm {
    var name = ""
    var bio = ""
    var imageUrl: String?
    var links: [ProfileLinkInput] = []
    var tags: [String] = []
    private var filledProfile: PubkyProfile?

    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func edit(photo: Data?) -> ContactEdit {
        ContactEdit(
            name: trimmedName,
            bio: bio.trimmingCharacters(in: .whitespacesAndNewlines),
            imageUrl: imageUrl,
            links: links.map { PubkyProfileLink(label: $0.label, url: $0.url) },
            tags: tags,
            photo: photo
        )
    }

    mutating func fill(from profile: PubkyProfile) {
        let filled = filledProfile
        if filled.map({ name == $0.name }) ?? true {
            name = profile.name
        }
        if filled.map({ bio == $0.bio }) ?? true {
            bio = profile.bio
        }
        if filled.map({ links.map(\.label) == $0.links.map(\.label) && links.map(\.url) == $0.links.map(\.url) }) ?? true {
            links = profile.links.map { ProfileLinkInput(label: $0.label, url: $0.url) }
        }
        if filled.map({ tags == $0.tags }) ?? true {
            tags = profile.tags
        }
        imageUrl = profile.imageUrl
        filledProfile = profile
    }
}

#Preview {
    NavigationStack {
        EditContactView(publicKey: "z6MkhaXgBZDvotDkL5257faiztiGiC2QtKLGpbnnEGta2doK")
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(ContactsManager())
            .environment(KeyboardManager())
            .environmentObject(PubkyProfileManager())
    }
    .preferredColorScheme(.dark)
}
