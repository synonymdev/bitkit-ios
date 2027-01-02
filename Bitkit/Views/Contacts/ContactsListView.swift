import SwiftUI

struct ContactsListView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var contactsManager: ContactsManager

    @State private var searchText = ""
    @State private var showAddContactSheet = false
    @State private var loadGeneration = 0
    /// One showing of the screen, during which a retry may open Pubky Ring.
    @State private var visit = PaykitOpenAttempt()
    @State private var isRetrying = false
    /// Only Ring's approval opens the wallet, so "Try again" also shows below the contacts and opens Ring again while it waits.
    @State private var needsRingApproval = false

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("contacts__nav_title"))
                .padding(.horizontal, 16)

            searchAndAddBar
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 8)

            Group {
                if contactsManager.isAwaitingFirstLoad || (isRetrying && !needsRingApproval && contactsManager.contacts.isEmpty) {
                    loadingContent
                } else if !isRetrying || needsRingApproval, !(needsRingApproval && !contactsManager.contacts.isEmpty),
                          let errorMessage = contactsManager.listLoadError
                {
                    errorContent(message: errorMessage)
                } else if contactsManager.contacts.isEmpty && !contactsManager.isLoading && !isSearching {
                    emptyContent
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if !isSearching, pubkyProfile.isAuthenticated, let profile = pubkyProfile.profile {
                                myProfileSection(profile)
                            }

                            contactsList

                            if needsRingApproval, !isSearching {
                                retryButton
                                    .padding(.vertical, 16)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .task(id: loadGeneration) {
            await loadContacts()
        }
        .onAppear {
            visit = PaykitOpenAttempt()
            isRetrying = false
            needsRingApproval = PubkyProfileManager.needsRingApproval(publicKey: pubkyProfile.publicKey)
        }
        // A start is what finds out that Ring removed Bitkit, and what ends that.
        .onChange(of: PaykitWalletStarts.shared.isOpening) {
            needsRingApproval = PubkyProfileManager.needsRingApproval(publicKey: pubkyProfile.publicKey)
        }
        .onChange(of: pubkyProfile.publicKey) {
            needsRingApproval = PubkyProfileManager.needsRingApproval(publicKey: pubkyProfile.publicKey)
        }
        .onReceive(PaykitSessionRefusal.notedPublisher) {
            needsRingApproval = PubkyProfileManager.needsRingApproval(publicKey: pubkyProfile.publicKey)
        }
        .onDisappear {
            visit.end()
            // As on the choice screen, leaving ends the wait for Ring that a retry started.
            Task { [visit] in await PaykitWalletService.shared.ringSignIn.pause(visit) }
        }
        // Contacts can arrive from any load, such as the one an opened wallet starts, not only this screen's.
        .onChange(of: contactsManager.contacts.isEmpty) { _, isEmpty in
            if !isEmpty {
                app.hasSeenContactsIntro = true
            }
        }
        .sheet(isPresented: $showAddContactSheet) {
            AddContactSheet(
                currentPublicKey: pubkyProfile.publicKey,
                contacts: contactsManager.contacts,
                onAdd: { pubky in
                    navigation.navigate(.addContact(publicKey: pubky))
                },
                onScanQR: {
                    navigation.navigate(.scanner)
                }
            )
        }
        .onChange(of: contactsManager.shouldOpenAddContactSheet, initial: true) { _, shouldOpen in
            guard shouldOpen else { return }
            contactsManager.shouldOpenAddContactSheet = false
            showAddContactSheet = true
        }
    }

    // MARK: - Search Bar + Add Button

    private var searchAndAddBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                Image("magnifying-glass")
                    .resizable()
                    .scaledToFit()
                    .foregroundColor(.white50)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)

                TextField(t("common__search"), text: $searchText, backgroundColor: .clear, font: Fonts.regular(size: 17))
                    .foregroundColor(.textPrimary)
                    .accessibilityLabel(t("common__search"))
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            .background(Color.gray6)
            .clipShape(Capsule())

            Button {
                showAddContactSheet = true
            } label: {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [.gray5, .gray6],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay(
                            Circle()
                                .stroke(Color.white10, lineWidth: 1)
                                .padding(0.5)
                        )

                    Image("plus")
                        .resizable()
                        .scaledToFit()
                        .foregroundColor(.textPrimary)
                        .frame(width: 20, height: 20)
                }
                .frame(width: 48, height: 48)
            }
            .accessibilityLabel(t("contacts__add_button"))
            .accessibilityIdentifier("ContactsAddButton")
        }
    }

    // MARK: - My Profile Section

    private func myProfileSection(_ profile: PubkyProfile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            CustomDivider()
            sectionHeader(t("contacts__my_profile"))

            contactRow(
                name: profile.name,
                truncatedKey: profile.truncatedPublicKey,
                imageUrl: profile.imageUrl
            ) {
                navigation.navigate(.profile)
            }
            .accessibilityIdentifier("ContactsMyProfile")

            CustomDivider()
        }
    }

    // MARK: - Contacts List

    @ViewBuilder
    private var contactsList: some View {
        if !filteredContacts.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                sectionHeader(t("contacts__nav_title").localizedUppercase)
                CustomDivider()

                ForEach(filteredContacts) { contact in
                    contactRow(
                        name: contact.displayName,
                        truncatedKey: contact.profile.truncatedPublicKey,
                        imageUrl: contact.profile.imageUrl
                    ) {
                        navigation.navigate(.contactDetail(publicKey: contact.publicKey))
                    }
                    .accessibilityIdentifier("Contact_\(contact.publicKey)")

                    CustomDivider()
                }
            }
        }
    }

    // MARK: - Section Header

    private func sectionHeader(_ title: String) -> some View {
        CaptionMText(title, textColor: .white64)
            .padding(.vertical, 16)
    }

    // MARK: - Contact Row

    private func contactRow(name: String, truncatedKey: String, imageUrl: String?, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 16) {
                PubkyContactAvatar(name: name, imageUrl: imageUrl, size: 48)

                VStack(alignment: .leading, spacing: 4) {
                    CaptionText(truncatedKey.localizedUppercase)

                    BodyMSBText(name)
                        .lineLimit(1)
                }

                Spacer()
            }
            .padding(.vertical, 24)
        }
        .accessibilityLabel(name)
    }

    // MARK: - Filtered Contacts

    private var filteredContacts: [PubkyContact] {
        let trimmed = searchText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return contactsManager.contacts }

        let query = trimmed.lowercased()
        return contactsManager.contacts.filter {
            $0.displayName.lowercased().contains(query) ||
                $0.publicKey.lowercased().contains(query)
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

    /// While Ring's approval is missing the own profile stays, as above a list.
    static func showsOwnProfileWithError(needsRingApproval: Bool, isSearching: Bool) -> Bool {
        needsRingApproval && !isSearching
    }

    private func errorContent(message: String) -> some View {
        VStack(spacing: 16) {
            if Self.showsOwnProfileWithError(needsRingApproval: needsRingApproval, isSearching: isSearching),
               pubkyProfile.isAuthenticated, let profile = pubkyProfile.profile
            {
                VStack(alignment: .leading, spacing: 0) {
                    myProfileSection(profile)
                }
                .padding(.horizontal, -16)
            }

            Spacer()

            BodyMText(t("contacts__error_loading"))

            if message != t("contacts__error_loading") {
                BodySText(message, textColor: .white64)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
            }

            retryButton

            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A failed start leaves the wallet closed, so a retry starts it again, or asks Pubky Ring when Ring manages the pubky.
    private func retry() {
        switch Self.retryTap(isRetrying: isRetrying, needsRingApproval: needsRingApproval) {
        case .start: break
        case .reopenRing:
            reopenRing()
            return
        case .ignore: return
        }
        isRetrying = true
        // A shop that waits for an earlier sign-in doesn't come back with this one.
        PaykitRingShopApproval.shared.signInEnded()
        Task { [visit] in
            defer {
                if visit === self.visit {
                    isRetrying = false
                }
            }
            do {
                try await pubkyProfile.retryPaykitWallet(visit: visit)
            } catch is CancellationError {
                return
            } catch {
                app.toast(type: .error, title: t("profile__adopt_error_title"), description: AppViewModel.toastDescription(for: error))
            }
        }
        loadGeneration += 1
    }

    private var retryButton: some View {
        CustomButton(title: t("profile__retry_load"), variant: .secondary) {
            retry()
        }
        .accessibilityIdentifier("ContactsRetry")
    }

    enum RetryTap: Equatable {
        case start, reopenRing, ignore
    }

    /// A second tap while Ring's answer is waited for opens Ring again, with the same request.
    static func retryTap(isRetrying: Bool, needsRingApproval: Bool) -> RetryTap {
        guard isRetrying else { return .start }
        return needsRingApproval ? .reopenRing : .ignore
    }

    private func reopenRing() {
        guard let pubky = pubkyProfile.publicKey else { return }
        Task {
            do {
                try await PaykitWalletService.shared.ringSignIn.reopenRing(for: pubky)
            } catch {
                app.toast(type: .error, title: t("profile__adopt_error_title"), description: AppViewModel.toastDescription(for: error))
            }
        }
    }

    private var emptyContent: some View {
        VStack(spacing: 0) {
            if pubkyProfile.isAuthenticated, let profile = pubkyProfile.profile {
                VStack(alignment: .leading, spacing: 0) {
                    myProfileSection(profile)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 0) {
                sectionHeader(t("contacts__nav_title").localizedUppercase)
                CustomDivider()

                BodyMText(t("contacts__empty_state"), textColor: .white64)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 24)
                    .padding(.bottom, 16)

                CustomButton(title: t("contacts__intro_add_contact")) {
                    showAddContactSheet = true
                }
                .accessibilityIdentifier("ContactsEmptyAddButton")

                if needsRingApproval {
                    retryButton
                        .padding(.top, 16)
                }
            }
            .padding(.horizontal, 16)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadContacts() async {
        guard let pk = pubkyProfile.publicKey else { return }

        let session = pubkyProfile.currentSession
        do {
            try await contactsManager.loadObservedContacts(for: pk) { pubkyProfile.isCurrent(session) }
            guard !Task.isCancelled, pubkyProfile.isCurrent(session) else { return }
            if !contactsManager.contacts.isEmpty {
                app.hasSeenContactsIntro = true
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            if !contactsManager.contacts.isEmpty {
                app.hasSeenContactsIntro = true
            }
            // Before the first load the list's place shows the error.
            if !contactsManager.contacts.isEmpty, contactsManager.hasLoaded {
                app.toast(
                    type: .error,
                    title: t("contacts__error_loading"),
                    description: AppViewModel.toastDescription(for: error)
                )
            }
        }
    }
}

#Preview {
    NavigationStack {
        ContactsListView()
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(PubkyProfileManager())
            .environmentObject(ContactsManager())
    }
    .preferredColorScheme(.dark)
}
