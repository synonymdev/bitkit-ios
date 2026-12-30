import PhotosUI
import SwiftUI

struct CreateProfileView: View {
    /// The pubky the form started over for, as it signed in without a profile under a form for another one.
    @State private var replacedFor: String?

    private let newPubkyLook: @MainActor () -> NewPubkyLook

    /// Tests give a `newPubkyLook` that doesn't ask the network.
    init(newPubkyLook: @escaping @MainActor () -> NewPubkyLook = { NewPubkyLook() }) {
        self.newPubkyLook = newPubkyLook
    }

    var body: some View {
        CreateProfileForm(replace: { replacedFor = $0 }, newPubkyLook: newPubkyLook())
            .id(replacedFor)
    }
}

private struct CreateProfileForm: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager

    /// Called once another pubky without a profile is signed in, which this form is not for.
    let replace: (String) -> Void

    /// The pubky that was signed in when the page opened, if any.
    @State private var openedFor: String?
    /// The pubky the page is for: the signed-in one as it opened, else the wallet's own. It creates a profile for no other.
    @State private var derivedPublicKey: String = ""
    @State private var username: String = ""
    @State private var isLoading = false
    @State private var isSaving = false
    @State private var isRestoring = false
    @State private var remoteLookupFailed = false
    @State private var existingProfile: PubkyProfile?
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var avatarImage: UIImage?
    @State var newPubkyLook: NewPubkyLook

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(
                title: t(isRestoring ? "profile__restore_nav_title" : "profile__create_nav_title")
            )
            .padding(.horizontal, 16)

            if isLoading {
                loadingView
            } else {
                formContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bottomSafeAreaPadding()
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .task {
            guard !Task.isCancelled else { return }
            newPubkyLook.enter()
            await loadInitialData()
        }
        .onDisappear { newPubkyLook.leave() }
        .onChange(of: otherPubkyWithoutProfile) { _, publicKey in
            if let publicKey {
                replace(publicKey)
            }
        }
        .onChange(of: username) { _, value in
            if let capped = PubkyAppProfileLimits.capped(value, to: PubkyAppProfileLimits.nameLength.upperBound) {
                username = capped
            }
            if !isSaving {
                newPubkyLook.renew(publicKey: derivedPublicKey)
            }
        }
    }

    private var otherPubkyWithoutProfile: String? {
        guard pubkyProfile.isProfileSetupPending, !derivedPublicKey.isEmpty, let publicKey = pubkyProfile.publicKey,
              !PubkyPublicKeyFormat.matches(publicKey, derivedPublicKey)
        else { return nil }
        return publicKey
    }

    // MARK: - Form Content

    @ViewBuilder
    private var formContent: some View {
        ScrollView {
            VStack(spacing: 32) {
                avatarSection
                nameInput
                CustomDivider()
                pubkyKeySection
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .onTapGesture {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }

        CustomButton(
            title: t("common__continue"),
            isLoading: isSaving
        ) {
            await saveProfile()
        }
        // A held form only reads the profile again, which needs no name.
        .disabled(!remoteLookupFailed && !PubkyAppProfileLimits.isValidName(username))
        .accessibilityIdentifier("CreateProfileSave")
        .padding(.top, 16)
        .padding(.horizontal, 16)
    }

    // MARK: - Avatar Section

    private var avatarSection: some View {
        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
            avatarContent
        }
        .accessibilityIdentifier("CreateProfileAvatar")
        .accessibilityLabel(t("profile__create_avatar_label"))
        // A newer pick cancels the load of the one before, so a slower earlier load never replaces it.
        .task(id: selectedPhotoItem) {
            await loadSelectedImage(selectedPhotoItem)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var avatarContent: some View {
        if let avatarImage {
            Image(uiImage: avatarImage)
                .resizable()
                .scaledToFill()
                .frame(width: 96, height: 96)
                .clipShape(Circle())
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

    // MARK: - Name Input

    private var nameInput: some View {
        ProfileNameField(name: $username, accessibilityId: "CreateProfileUsername", focusesWhenEmpty: true)
    }

    // MARK: - Pubky Key Section

    private var pubkyKeySection: some View {
        VStack(spacing: 8) {
            CaptionMText(t("profile__create_pubky_display_label"), textColor: .white64)

            BodyMSBText(
                derivedPublicKey.isEmpty ? "..." : derivedPublicKey,
                textColor: .white
            )
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    // MARK: - Loading

    private var loadingView: some View {
        VStack(spacing: 12) {
            ActivityIndicator(size: 32)
            BodyMText(t("profile__deriving_keys"), textColor: .white64)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Image Selection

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
            Logger.error("Failed to load selected image: \(error)", context: "CreateProfileView")
        }
        selectedPhotoItem = nil
    }

    // MARK: - Data Loading

    private func loadInitialData() async {
        // A visit that was left applies and shows nothing, also one that Save started, which leaving doesn't cancel.
        let visit = newPubkyLook.visit
        guard newPubkyLook.isOn(visit) else { return }

        isLoading = true
        defer {
            if newPubkyLook.isOn(visit) {
                isLoading = false
            }
        }

        do {
            // Only the first look sets whom the page is for, so a pubky that signs in meanwhile doesn't become it.
            if derivedPublicKey.isEmpty {
                openedFor = pubkyProfile.publicKey
                derivedPublicKey = if let openedFor {
                    openedFor
                } else {
                    try await pubkyProfile.activePublicKey()
                }
            }
            guard newPubkyLook.isOn(visit) else { return }
            let publicKey = derivedPublicKey

            // Restore existing profile if one is found on the network
            let remote = await remoteProfile(publicKey: publicKey)
            guard newPubkyLook.isOn(visit) else { return }
            if let remote {
                username = remote.name
                existingProfile = remote
                isRestoring = true
            } else {
                existingProfile = nil
                isRestoring = false
            }
        } catch is CancellationError {
            return
        } catch {
            guard newPubkyLook.isOn(visit) else { return }
            Logger.error("Failed to derive pubky keys: \(error)", context: "CreateProfileView")
            app.toast(type: .error, title: t("profile__create_error_title"), description: AppViewModel.toastDescription(for: error))
            navigation.navigateBack()
        }
    }

    /// With a session, a stored key or a homeserver record the pubky has signed up before, so a failed lookup is not
    /// treated as "no profile": saving then could replace an existing profile with an empty one.
    private func remoteProfile(publicKey: String) async -> PubkyProfile? {
        // After a read that failed, a look could miss the record found before, so only a read ends the hold.
        guard openedFor != nil || remoteLookupFailed || PubkyProfileManager.hasLocalSecretKey(for: publicKey) else {
            return await newPubkyLook.profile(publicKey: publicKey) { hasRecord in
                if hasRecord {
                    return await profileToRestore(publicKey: publicKey)
                }
                return await pubkyProfile.fetchRemoteProfile(publicKey: publicKey)
            }
        }

        return await profileToRestore(publicKey: publicKey)
    }

    /// The profile of a pubky that has signed up. A failed lookup holds the form until another one.
    private func profileToRestore(publicKey: String) async -> PubkyProfile? {
        let visit = newPubkyLook.visit
        do {
            let profile = try await pubkyProfile.loadProfileToRestore(publicKey: publicKey)
            guard newPubkyLook.isOn(visit) else { return nil }
            remoteLookupFailed = false
            return profile
        } catch PubkyServiceError.profileNotFound {
            if newPubkyLook.isOn(visit) {
                remoteLookupFailed = false
            }
            return nil
        } catch is CancellationError {
            if newPubkyLook.isOn(visit) {
                remoteLookupFailed = true
            }
            return nil
        } catch {
            guard newPubkyLook.isOn(visit) else { return nil }
            Logger.warn("Failed to look up the existing profile: \(error)", context: "CreateProfileView")
            remoteLookupFailed = true
            app.toast(type: .error, title: t("profile__create_error_title"), description: AppViewModel.toastDescription(for: error))
            return nil
        }
    }

    // MARK: - Save Profile

    private func saveProfile() async {
        guard !remoteLookupFailed else {
            await loadInitialData()
            return
        }

        let trimmedName = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PubkyAppProfileLimits.isValidName(trimmedName) else { return }

        isSaving = true
        defer { isSaving = false }

        do {
            try await pubkyProfile.createIdentity(
                name: trimmedName,
                bio: existingProfile?.bio ?? "",
                links: existingProfile?.links ?? [],
                tags: existingProfile?.tags ?? [],
                existingImageUrl: existingProfile?.imageUrl,
                baseRevision: existingProfile?.revision,
                baseTagsUnread: existingProfile?.tagsUnread ?? false,
                avatarImage: avatarImage,
                onlyFor: derivedPublicKey,
                maySignIn: openedFor == nil
            )
            newPubkyLook.leave()
            if PaykitFeatureFlags.isUIEnabled {
                navigation.path = [.payContacts]
            } else {
                navigation.path = [.profile]
            }
        } catch is CancellationError {
            return
        } catch PubkyAppProfileError.changedElsewhere {
            app.toast(type: .error, title: t("profile__create_error_title"), description: PubkyAppProfileError.changedElsewhere.localizedDescription)
            // The pubky has a profile now, so only a read of it ends the hold.
            remoteLookupFailed = true
            await loadInitialData()
        } catch {
            Logger.error("Failed to save profile: \(error)", context: "CreateProfileView")
            app.toast(type: .error, title: t("profile__create_error_title"), description: AppViewModel.toastDescription(for: error))
        }
    }
}

// MARK: - Look at a New Pubky

/// What the page learns of a new pubky's homeserver record before its sign-up: without a record there is no profile to
/// read, and a sign-up soon after looks less.
@MainActor
final class NewPubkyLook {
    /// Renews the answer a little before the sign-up stops taking it, after a minute.
    static let renewAfter: Duration = .seconds(50)

    private let setUp: () async throws -> Void
    private let look: (String) async throws -> Bool
    private let discard: () -> Void
    private let now: () -> ContinuousClock.Instant
    /// When the look that found no record answered, until the answer is renewed once or the page is left.
    private var foundNoneAt: ContinuousClock.Instant?
    /// Numbers the looks of every form. Core keeps only the latest one's answer, so only its form may discard it.
    private static var latestLook = 0

    /// Counts the visits to the page.
    private var visits = 0
    /// The visit the page is on, nil once it is left: no look starts then and no answer is kept.
    private(set) var visit: Int? = 0

    init(
        setUp: @escaping () async throws -> Void = { try await PubkyService.configureClient() },
        look: @escaping (String) async throws -> Bool = { try await PubkyService.prepareSignUp(publicKey: $0) },
        discard: @escaping () -> Void = { PubkyService.discardPreparedSignUp() },
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.setUp = setUp
        self.look = look
        self.discard = discard
        self.now = now
    }

    func enter() {
        visits += 1
        visit = visits
    }

    /// Whether the page is still on the visit `asked`.
    func isOn(_ asked: Int?) -> Bool {
        asked != nil && asked == visit
    }

    /// The profile `read` finds, without reading when the pubky has no record. `read` is told whether the look found
    /// one. A look that fails reads too. Nothing is read for a visit that was left meanwhile.
    func profile(publicKey: String, read: (_ hasRecord: Bool) async -> PubkyProfile?) async -> PubkyProfile? {
        let asked = visit
        foundNoneAt = nil
        var hasRecord = false
        do {
            if try await answer(publicKey, for: asked) {
                // The minute the sign-up takes the answer for begins with the answer.
                if isOn(asked) {
                    foundNoneAt = now()
                }
                return nil
            }
            hasRecord = true
        } catch is CancellationError {
        } catch {
            Logger.warn("Failed to look up the new pubky's record: \(error)", context: "CreateProfileView")
        }
        guard isOn(asked) else { return nil }
        return await read(hasRecord)
    }

    /// Looks once more when the answer got old while the user is still on the page.
    @discardableResult
    func renew(publicKey: String) -> Task<Void, Never>? {
        guard let foundNoneAt, now() - foundNoneAt >= Self.renewAfter else { return nil }
        self.foundNoneAt = nil
        let asked = visit
        return Task {
            _ = try? await answer(publicKey, for: asked)
        }
    }

    func leave() {
        visit = nil
        foundNoneAt = nil
        discard()
    }

    /// Looks, unless the visit was left while the client was set up. An answer that comes while the page is left is
    /// discarded, as a sign-up link could still use it.
    private func answer(_ publicKey: String, for asked: Int?) async throws -> Bool {
        try await setUp()
        guard isOn(asked) else { throw CancellationError() }
        Self.latestLook += 1
        let number = Self.latestLook
        defer {
            if visit == nil, number == Self.latestLook {
                discard()
            }
        }
        return try await look(publicKey)
    }
}

// MARK: - Profile Link Input Model

struct ProfileLinkInput: Identifiable {
    let id = UUID()
    var label: String
    var url: String
}

#Preview {
    NavigationStack {
        CreateProfileView()
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(PubkyProfileManager())
            .environmentObject(WalletViewModel())
    }
    .preferredColorScheme(.dark)
}
