import SwiftUI

struct ContactsListView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var contactsManager: ContactsManager

    @State private var searchText = ""
    @State private var showAddContactSheet = false
    /// Set once the add sheet is on screen and kept until it has finished closing, so a presentation UIKit dropped never
    /// holds it.
    @State private var isAddContactSheetUp = false
    /// Set as the alert closes, since the answer clears the question only once it has run; a new question resets it.
    @State private var signerTakeoverAlert = SignerTakeoverAlert()
    @State private var loadGeneration = 0
    @State private var signerTakeover = PaykitSignerTakeover.shared

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("contacts__nav_title"))
                .padding(.horizontal, 16)

            // A Ring identity has no contacts here, so there is nothing to search or add.
            if !pubkyProfile.isRingAdoptedIdentity {
                searchAndAddBar
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                    .padding(.bottom, 8)
            }

            Group {
                if pubkyProfile.isRingAdoptedIdentity {
                    ringUnavailableContent
                } else if contactsManager.isAwaitingFirstLoad {
                    loadingContent
                } else if contactsManager.contacts.isEmpty, let errorMessage = contactsManager.loadErrorMessage {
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
        // Contacts can arrive from any load, such as the one an opened wallet starts, not only this screen's.
        .onChange(of: contactsManager.contacts.isEmpty) { _, isEmpty in
            if !isEmpty {
                app.hasSeenContactsIntro = true
            }
        }
        .onChange(of: signerTakeover.isPending) { _, isPending in
            if isPending {
                signerTakeoverAlert.ask()
            }
        }
        .alert(t("contacts__signer_takeover_title"), isPresented: isSignerTakeoverPending) {
            // The answer runs on its own, so leaving the screen doesn't cancel it; the list reloads when the wallet opens.
            Button(t("contacts__signer_takeover_confirm")) {
                signerTakeoverAlert.answer()
                Task.detached { await PaykitWalletService.shared.confirmSignerTakeover() }
            }
            Button(t("common__cancel"), role: .cancel) {
                signerTakeoverAlert.answer()
                Task.detached { await PaykitWalletService.shared.declineSignerTakeover() }
            }
        } message: {
            Text(t("contacts__signer_takeover_text"))
        }
        .sheet(isPresented: $showAddContactSheet, onDismiss: { isAddContactSheetUp = false }) {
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
            .onAppear { isAddContactSheetUp = true }
        }
        .onChange(of: contactsManager.shouldOpenAddContactSheet, initial: true) { _, shouldOpen in
            guard shouldOpen else { return }
            contactsManager.shouldOpenAddContactSheet = false
            showAddContactSheet = !pubkyProfile.isRingAdoptedIdentity && !signerTakeover.isPending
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

    private func errorContent(message: String) -> some View {
        VStack(spacing: 16) {
            Spacer()

            BodyMText(t("contacts__error_loading"))

            if message != t("contacts__error_loading") {
                BodySText(message, textColor: .white64)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
            }

            CustomButton(title: t("profile__retry_load"), variant: .secondary) {
                retry()
            }
            .accessibilityIdentifier("ContactsRetry")

            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var ringUnavailableContent: some View {
        VStack {
            Spacer()
            BodyMText(t("contacts__unavailable_ring"), textColor: .white64)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("ContactsUnavailableRing")
            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A declined, cancelled or failed takeover or start leaves the wallet closed, so a retry starts it again.
    private func retry() {
        Task.detached { await PaykitWalletService.shared.start() }
        loadGeneration += 1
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
            }
            .padding(.horizontal, 16)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var isSignerTakeoverPending: Binding<Bool> {
        // UIKit drops an alert raised over the add sheet, so it waits for the sheet to close.
        SignerTakeoverAlert.isPresented(
            $signerTakeoverAlert,
            isPending: { signerTakeover.isPending },
            isBlocked: { showAddContactSheet || isAddContactSheetUp }
        )
    }

    private func loadContacts() async {
        guard let pk = pubkyProfile.publicKey, !pubkyProfile.isRingAdoptedIdentity else { return }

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
            Logger.error("Failed to load contacts in view: \(error)", context: "ContactsListView")

            if !contactsManager.contacts.isEmpty {
                app.hasSeenContactsIntro = true
                app.toast(
                    type: .error,
                    title: t("contacts__error_loading"),
                    description: error.localizedDescription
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

/// The signer takeover question on the contacts screen. Only a button answers it, closing it at once while the answer runs on
/// its own; a dismissal without an answer leaves it to show again once nothing covers it.
struct SignerTakeoverAlert: Equatable {
    private(set) var isAnswered = false

    mutating func answer() {
        isAnswered = true
    }

    /// A new question shows again.
    mutating func ask() {
        isAnswered = false
    }

    static func isPresented(
        _ alert: Binding<SignerTakeoverAlert>,
        isPending: @escaping () -> Bool,
        isBlocked: @escaping () -> Bool
    ) -> Binding<Bool> {
        // Setting it false is a dismissal, which answers nothing.
        Binding(get: { isPending() && !alert.wrappedValue.isAnswered && !isBlocked() }, set: { _ in })
    }
}
