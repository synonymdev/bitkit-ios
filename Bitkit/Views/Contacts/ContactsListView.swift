import SwiftUI

struct ContactsListView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var sheets: SheetViewModel

    @State private var searchText = ""
    @State private var showAddContactSheet = false
    /// Set once the add sheet is on screen and kept until it has finished closing, so a presentation UIKit dropped never
    /// holds it.
    @State private var isAddContactSheetUp = false
    /// Whether the signer takeover question shows: cleared as the alert closes, raised again while it is still open.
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

            // A stack, not a Group: a Group would give each branch its own alert and state.
            VStack(spacing: 0) {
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
            // Apart from the takeover's alert: one view presents one alert reliably.
            // UIKit drops an alert raised over the add sheet, so the restore's questions wait for it to close too.
            .modifier(PaykitRestoreAlert(isHeld: showAddContactSheet || isAddContactSheetUp))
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
        // Raised by a new question, on appearing, and once whatever covered the screen goes while it is still open, after a
        // sheet's slide-out; a change before then cancels the wait.
        .task(id: SignerTakeoverState(isPending: signerTakeover.isPending, isCovered: isSignerTakeoverCovered)) {
            await SignerTakeoverAlert.follow(
                isPending: signerTakeover.isPending,
                isCovered: isSignerTakeoverCovered,
                wait: { try await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds)) },
                update: updateSignerTakeover
            )
        }
        .alert(t("contacts__signer_takeover_title"), isPresented: isSignerTakeoverPending) {
            // The answer runs on its own, so leaving the screen doesn't cancel it; the list reloads when the wallet opens.
            Button(t("contacts__signer_takeover_confirm")) {
                Task.detached { await PaykitWalletService.shared.confirmSignerTakeover() }
            }
            Button(t("common__cancel"), role: .cancel) {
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
                && PaykitWalletRestore.shared.question == nil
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
        Binding(get: { signerTakeoverAlert.isShowing }, set: { signerTakeoverAlert.isShowing = $0 })
    }

    /// UIKit drops an alert raised over a sheet, so it waits for the add sheet or any app sheet to close. The list stays
    /// mounted under the screens pushed over it, so it also waits to be on top again.
    private var isSignerTakeoverCovered: Bool {
        navigation.currentRoute != .contacts || showAddContactSheet || isAddContactSheetUp
            || sheets.activeSheetConfiguration != nil || sheets.isReplacingSheet
    }

    private func updateSignerTakeover() {
        signerTakeoverAlert.update(isPending: signerTakeover.isPending, isCovered: isSignerTakeoverCovered)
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
            .environmentObject(SheetViewModel())
    }
    .preferredColorScheme(.dark)
}

private struct SignerTakeoverState: Equatable {
    let isPending: Bool
    let isCovered: Bool
}

/// The signer takeover question on the contacts screen. Closing the alert, by a button or otherwise, clears it while the
/// answer runs on its own; it shows again on a new question, on appearing, or once what covered the screen has finished
/// closing while the question is still open, and closes once the question ends.
struct SignerTakeoverAlert: Equatable {
    var isShowing = false

    /// One step of the screen's task for a change of the question or of what covers the screen: an open, uncovered
    /// question updates only after `wait`, a sheet's slide-out, which the next change cancels; any other change updates at
    /// once.
    @MainActor static func follow(isPending: Bool, isCovered: Bool, wait: () async throws -> Void, update: () -> Void) async {
        if isPending, !isCovered {
            do {
                try await wait()
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        }
        update()
    }

    /// Follows the question: it closes once the question ends, and shows while it is open and nothing covers the screen.
    mutating func update(isPending: Bool, isCovered: Bool) {
        if !isPending {
            isShowing = false
        } else if !isCovered {
            isShowing = true
        }
    }
}
