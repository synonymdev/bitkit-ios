import SwiftUI

struct ProfileDestinationView: View {
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager

    let hasSeenIntro: Bool
    var automaticallyDismissCopyPopup = true

    /// Adopting a Pubky Ring key counts as an existing identity before sign-in finishes, so the choice screen stays up
    /// until adoption settles instead of swapping to an empty profile mid-sign-in.
    static func destination(for pubkyProfile: PubkyProfileManager, hasSeenIntro: Bool) -> Route {
        if pubkyProfile.isAdoptingRingIdentity {
            return .pubkyChoice
        }
        if pubkyProfile.hasExistingIdentity {
            return .profile
        }
        return hasSeenIntro ? .pubkyChoice : .profileIntro
    }

    var body: some View {
        if pubkyProfile.removalRecovery != .ready {
            ProfileRemovalRecoveryView()
        } else {
            switch Self.destination(for: pubkyProfile, hasSeenIntro: hasSeenIntro) {
            case .profile:
                ProfileView(automaticallyDismissCopyPopup: automaticallyDismissCopyPopup)
            case .pubkyChoice:
                PubkyChoiceView()
            default:
                ProfileIntroView()
            }
        }
    }
}

private struct CopiedPopupDurationKey: EnvironmentKey {
    static let defaultValue: Duration = .seconds(3)
}

extension EnvironmentValues {
    /// How long the copied pubky popup stays up. UI tests raise it, since one query on CI can outlast the default.
    var copiedPopupDuration: Duration {
        get { self[CopiedPopupDurationKey.self] }
        set { self[CopiedPopupDurationKey.self] = newValue }
    }
}

struct ProfileView: View {
    var automaticallyDismissCopyPopup = true

    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @Environment(\.copiedPopupDuration) private var copiedPopupDuration

    @State private var screenOwner: PubkyProfileManager.RemovalPresentationOwner?
    @State private var isRefreshing = true
    @State private var showSignOutConfirmation = false
    @State private var signOutConfirmation: PubkyProfileManager.RemovalConfirmation?
    @State private var signOutOwner: PubkyProfileManager.RemovalPresentationOwner?
    @State private var signOutPreparation: Task<Void, Never>?
    @State private var showAddTagSheet = false
    @State private var isUpdatingTags = false
    @State private var isSigningOut = false
    @State private var copiedPublicKey: String?
    @State private var hideCopiedPopupTask: Task<Void, Never>?

    private var canEditProfile: Bool {
        pubkyProfile.currentSession != nil && pubkyProfile.profile != nil
    }

    var body: some View {
        // A restore swaps the content under an open Disconnect alert, so the alert hangs on a container that stays.
        ZStack {
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if let copiedPublicKey {
                ClipboardCopyPopup(title: t("profile__pubky_copied"), value: copiedPublicKey)
                    .accessibilityIdentifier("ProfilePubkyCopiedToast")
                    .onTapGesture { hideCopiedPopup() }
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: copiedPublicKey)
        .bottomSafeAreaPadding()
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .onChange(of: pubkyProfile.isRestoringSession ? nil : pubkyProfile.currentSession) {
            restoreScreenOwner()
        }
        .onDisappear {
            signOutPreparation?.cancel()
            // A confirmed sign-out finishes even if the screen is left.
            if !isSigningOut {
                pubkyProfile.cancelRemovalConfirmation(signOutConfirmation)
            }
        }
        .alert(
            t("profile__sign_out_title"),
            isPresented: $showSignOutConfirmation
        ) {
            Button(t("profile__sign_out"), role: .destructive) {
                guard !isSigningOut else { return }
                isSigningOut = true
                Task { await performSignOut() }
            }
            Button(t("common__dialog_cancel"), role: .cancel) { pubkyProfile.cancelRemovalConfirmation(signOutConfirmation) }
        } message: {
            Text(t("profile__sign_out_description"))
        }
    }

    private var content: some View {
        Group {
            if pubkyProfile.removalRecovery != .ready, !isSigningOut {
                ProfileRemovalRecoveryView()
            } else if let profile = pubkyProfile.profileForDisplay {
                profileContent(profile)
            } else if pubkyProfile.isLoadingProfile || !pubkyProfile.isAuthenticated, let cachedProfile = pubkyProfile.cachedProfilePreview {
                cachedProfileContent(cachedProfile)
            } else {
                VStack(spacing: 0) {
                    navigationBar

                    if isRefreshing || pubkyProfile.isRestoringSession || pubkyProfile.isLoadingProfile {
                        loadingContent
                    } else {
                        emptyContent
                    }
                }
            }
        }
        .task {
            if screenOwner == nil {
                screenOwner = pubkyProfile.removalPresentationOwner
            }
            await refreshProfile()
            restoreScreenOwner()
        }
    }

    // MARK: - Profile Content

    private var navigationBar: some View {
        NavigationBar(title: t("profile__nav_title"))
            .padding(.horizontal, 16)
    }

    private func profileContent(_ profile: PubkyProfile) -> some View {
        InsetHeaderScrollView(header: { navigationBar }) {
            VStack(spacing: 0) {
                CenteredProfileHeader(
                    truncatedKey: profile.truncatedPublicKey,
                    name: profile.name,
                    bio: profile.bio,
                    imageUrl: profile.imageUrl,
                    showDivider: false,
                    nameAccessibilityIdentifier: "ProfileViewName",
                    notesAccessibilityIdentifier: "ProfileViewNotes"
                )
                .padding(.top, 16)
                .padding(.bottom, 16)

                profileQRCode(profile)
                    .padding(.horizontal, 32)
                    .padding(.bottom, 16)

                profileActions
                    .padding(.bottom, 16)

                CustomDivider()

                VStack(alignment: .leading, spacing: 0) {
                    if !profile.links.isEmpty {
                        profileLinks(profile)
                    }

                    profileTags(profile)
                        .padding(.top, 16)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 16)

                if !canEditProfile {
                    retryButton
                        .padding(.bottom, 16)
                    signOutButton
                        .accessibilityIdentifier("ProfileSignOut")
                }
            }
            .padding(.horizontal, 16)
        }
        .sheet(isPresented: $showAddTagSheet) {
            AddProfileTagSheet { tag in
                addTag(tag, to: profile)
            }
        }
    }

    // MARK: - Actions (edit, copy, share)

    private var profileActions: some View {
        HStack(spacing: 16) {
            GradientCircleButton(icon: "pencil-regular", accessibilityLabel: t("profile__edit")) {
                navigation.navigate(.editProfile)
            }
            .accessibilityIdentifier("ProfileEdit")
            .disabled(!canEditProfile || isSigningOut)

            GradientCircleButton(icon: "copy-simple", accessibilityLabel: t("common__copy")) {
                if let pk = pubkyProfile.publicKeyForDisplay {
                    copyPublicKey(pk)
                }
            }
            .accessibilityIdentifier("ProfileCopy")

            GradientCircleButton(icon: "share-regular", accessibilityLabel: t("common__share")) {
                shareProfile()
            }
            .accessibilityIdentifier("ProfileShare")
        }
    }

    // MARK: - QR Code

    private func copyPublicKey(_ publicKey: String) {
        UIPasteboard.general.string = publicKey
        Haptics.notify(.success)
        copiedPublicKey = publicKey

        hideCopiedPopupTask?.cancel()
        guard automaticallyDismissCopyPopup else { return }
        hideCopiedPopupTask = Task {
            try? await Task.sleep(for: copiedPopupDuration)
            guard !Task.isCancelled else { return }
            copiedPublicKey = nil
        }
    }

    private func hideCopiedPopup() {
        hideCopiedPopupTask?.cancel()
        copiedPublicKey = nil
    }

    private func profileQRCode(_ profile: PubkyProfile) -> some View {
        Button {
            copyPublicKey(profile.publicKey)
        } label: {
            VStack(spacing: 12) {
                ZStack {
                    // QR attaches its own tap gesture, which swallows the button tap unless it gets the action too
                    QR(content: profile.publicKey) {
                        copyPublicKey(profile.publicKey)
                    }

                    if let imageUrl = profile.imageUrl {
                        ZStack {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 68, height: 68)

                            PubkyImage(uri: imageUrl, size: 50)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .buttonStyle(.plain)
        .accessibilityLabel(t("common__copy"))
        .accessibilityIdentifier("ProfileQRCode")
    }

    // MARK: - Links

    private func profileLinks(_ profile: PubkyProfile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(profile.links.enumerated()), id: \.element.id) { index, link in
                ProfileLinkRow(label: link.label, value: link.url, linkIndex: index)
            }
        }
    }

    // MARK: - Tags

    private func profileTags(_ profile: PubkyProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("profile__create_tags_label"), textColor: .white64)
                .accessibilityIdentifier("ProfileViewTagsHeader")

            if !profile.tags.isEmpty {
                WrappingHStack(spacing: 8) {
                    ForEach(profile.tags, id: \.self) { tag in
                        Tag(tag, icon: .close, onDelete: !canEditProfile ? nil : {
                            updateTags(profile.tags.filter { $0 != tag }, profile: profile)
                        })
                    }
                }
            }

            IconActionButton(
                icon: "tag",
                title: t("profile__create_add_tag"),
                accessibilityId: "ProfileAddTag"
            ) {
                showAddTagSheet = true
            }
        }
        .disabled(isUpdatingTags || !canEditProfile || isSigningOut)
    }

    private func addTag(_ tag: String, to profile: PubkyProfile) {
        guard !profile.tags.contains(tag) else { return }
        updateTags(profile.tags + [tag], profile: profile)
    }

    private func updateTags(_ tags: [String], profile: PubkyProfile) {
        guard canEditProfile, !isUpdatingTags, let screenOwner,
              pubkyProfile.ownsRemovalPresentation(screenOwner) else { return }
        let admission = ProfileOperationAdmission.shared
        guard let scope = try? admission.capture() else { return }
        isUpdatingTags = true

        Task {
            defer { isUpdatingTags = false; admission.release(scope) }

            do {
                try await admission.withScope(scope) {
                    guard pubkyProfile.ownsRemovalPresentation(screenOwner) else { throw PubkyServiceError.identityChanged }
                    try await pubkyProfile.saveProfile(
                        name: profile.name,
                        bio: profile.bio,
                        links: profile.links,
                        tags: tags,
                        baseRevision: profile.revision,
                        baseTagsUnread: profile.tagsUnread
                    )
                }
            } catch {
                guard !Task.isCancelled, (try? admission.validate(scope)) != nil,
                      pubkyProfile.ownsRemovalPresentation(screenOwner) else { return }
                Logger.error("Failed to update profile tags: \(error)", context: "ProfileView")
                app.toast(type: .error, title: t("profile__edit_error_title"), description: error.localizedDescription)
                if case PubkyAppProfileError.changedElsewhere = error {
                    await pubkyProfile.loadProfile()
                }
            }
        }
    }

    private func restoreScreenOwner() {
        if let owner = screenOwner, let restored = pubkyProfile.restoredRemovalPresentationOwner(from: owner) {
            screenOwner = restored
        }
    }

    private func refreshProfile() async {
        isRefreshing = true
        defer { isRefreshing = false }
        guard pubkyProfile.profile == nil else {
            await pubkyProfile.loadProfile()
            return
        }
        async let restoration: Void = pubkyProfile.restoreSessionIfNeeded()
        await pubkyProfile.loadProfile()
        await restoration
        if pubkyProfile.profileForDisplay == nil {
            await pubkyProfile.loadProfile()
        }
    }

    // MARK: - Loading / Empty States

    /// Read-only, and laid out like `profileContent` so the name and avatar stay put when the profile arrives.
    private func cachedProfileContent(_ cachedProfile: PubkyProfile) -> some View {
        InsetHeaderScrollView(header: { navigationBar }) {
            VStack(spacing: 0) {
                CenteredProfileHeader(
                    truncatedKey: cachedProfile.truncatedPublicKey,
                    name: cachedProfile.name,
                    bio: "",
                    imageUrl: cachedProfile.imageUrl,
                    showDivider: false,
                    nameAccessibilityIdentifier: "ProfileCachedName"
                )
                .padding(.top, 16)
                .padding(.bottom, 16)

                if pubkyProfile.isLoadingProfile || pubkyProfile.isRestoringSession {
                    ActivityIndicator(size: 24)
                } else {
                    retryButton
                }

                if !canEditProfile {
                    signOutButton
                        .padding(.top, 16)
                        .accessibilityIdentifier("ProfileSignOut")
                }
            }
            .padding(.horizontal, 16)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("ProfileCachedHeader")
        }
    }

    private var loadingContent: some View {
        VStack {
            Spacer()
            ActivityIndicator(size: 32)
                .accessibilityIdentifier("ProfileLoading")
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyContent: some View {
        VStack(spacing: 16) {
            Spacer()
            BodyMText(t("profile__empty_state"))
            retryButton
            signOutButton
                .accessibilityIdentifier("ProfileEmptySignOut")
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var retryButton: some View {
        VStack(spacing: 16) {
            if pubkyProfile.restorationNeedsUpdate {
                BodyMText(t("profile__update_required"))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("ProfileUpdateRequired")
            }
            retryLoadButton
        }
    }

    private var retryLoadButton: some View {
        CustomButton(
            title: t("profile__retry_load"),
            variant: .secondary,
            isDisabled: isSigningOut,
            isLoading: isRefreshing || pubkyProfile.isRestoringSession || pubkyProfile.isLoadingProfile
        ) {
            await refreshProfile()
        }
        .accessibilityIdentifier("ProfileRetry")
    }

    // MARK: - Sign Out & Share

    private var signOutButton: some View {
        Button(t("profile__sign_out")) {
            guard signOutPreparation == nil, let owner = screenOwner, pubkyProfile.ownsRemovalPresentation(owner) else { return }
            signOutPreparation = Task {
                defer { signOutPreparation = nil }
                do {
                    signOutConfirmation = try await pubkyProfile.prepareRemoval(action: .disconnect, expectedOwner: owner)
                    signOutOwner = owner
                    showSignOutConfirmation = true
                } catch {
                    guard !Task.isCancelled, pubkyProfile.ownsRemovalPresentation(owner) ||
                        pubkyProfile.restoredRemovalPresentationOwner(from: owner) != nil else { return }
                    app.toast(type: .error, title: t("profile__sign_out_title"), description: error.localizedDescription)
                }
            }
        }
        .font(Fonts.regular(size: 17))
        .foregroundColor(.white64)
        .accessibilityLabel(t("profile__sign_out"))
        .disabled(isSigningOut || signOutPreparation != nil)
    }

    private func performSignOut() async {
        defer { isSigningOut = false }
        guard let owner = signOutOwner, let confirmation = signOutConfirmation else { return }
        do {
            _ = try await pubkyProfile.confirmRemoval(confirmation)
        } catch {
            pubkyProfile.refreshRemovalRecovery()
            guard !Task.isCancelled, pubkyProfile.ownsRemovalFailure(confirmation, owner: owner) else { return }
            app.toast(type: .error, title: t("profile__sign_out_title"), description: error.profileErrorDescription)
        }
    }

    private func shareProfile() {
        guard let pk = pubkyProfile.publicKeyForDisplay else { return }
        let activityVC = UIActivityViewController(
            activityItems: [pk],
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
}

// MARK: - Profile Link Row

struct ProfileLinkRow: View {
    @Environment(\.openURL) private var openURL

    let label: String
    let value: String
    let linkIndex: Int

    /// Link values are free text, so only values that look like a web address, email or phone number open.
    /// A bare number counts as a phone number only in international format or under a phone label,
    /// so dates, IP addresses and other numeric text stay plain.
    static func destination(for value: String, label: String = "") -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("+") || isPhoneLabel(label), let phoneURL = phoneDestination(for: trimmed) {
            return phoneURL
        }

        if trimmed.lowercased().hasPrefix("tel:") {
            return phoneDestination(for: String(trimmed.dropFirst(4)))
        }

        guard !trimmed.contains(" ") else { return nil }

        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
           ["http", "https", "mailto", "tel"].contains(scheme)
        {
            return url
        }

        if trimmed.contains("@"), trimmed.contains(".") {
            return URL(string: "mailto:\(trimmed)")
        }

        if let url = URL(string: "https://\(trimmed)"), let host = url.host, host.contains("."),
           let topLevelDomain = host.split(separator: ".").last, topLevelDomain.contains(where: \.isLetter)
        {
            return url
        }

        return nil
    }

    private static let phoneLabels: Set<String> = ["phone", "tel", "telephone", "mobile", "cell"]

    private static func isPhoneLabel(_ label: String) -> Bool {
        phoneLabels.contains(label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static let phoneCharacters = CharacterSet(charactersIn: "+0123456789 -().")

    private static func phoneDestination(for value: String) -> URL? {
        guard value.unicodeScalars.allSatisfy(phoneCharacters.contains) else { return nil }
        let digits = value.filter(\.isNumber)
        guard digits.count >= 7 else { return nil }
        let number = value.hasPrefix("+") ? "+\(digits)" : digits
        return URL(string: "tel:\(number)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let destination = Self.destination(for: value, label: label) {
                Button {
                    openURL(destination)
                } label: {
                    rowContent
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isLink)
            } else {
                rowContent
            }

            CustomDivider()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(label, textColor: .white64)
                .accessibilityIdentifier("ProfileLinkLabel_\(linkIndex)")

            BodySSBText(value, textColor: .white)
                .accessibilityIdentifier("ProfileLinkValue_\(linkIndex)")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 16)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
    }
}

#Preview {
    let manager = PubkyProfileManager()
    NavigationStack {
        ProfileView()
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(manager)
    }
    .preferredColorScheme(.dark)
}
