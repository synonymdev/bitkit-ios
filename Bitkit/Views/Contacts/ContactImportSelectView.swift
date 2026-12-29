import SwiftUI

struct ContactImportSelectView: View {
    let contacts: [PubkyContact]
    /// Redraws the rows as names and pictures come, which `contacts`' equality doesn't see.
    private let looks: [PubkyContact.Look]

    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var pubkyProfile: PubkyProfileManager

    @State private var selectedKeys: Set<String> = []
    /// The order the screen opened with. Names that come later move no row, so nobody taps the wrong one.
    @State private var rowOrder: [String]

    init(contacts: [PubkyContact]) {
        self.contacts = contacts
        looks = contacts.map(\.look)
        _rowOrder = State(initialValue: contacts.map(\.publicKey))
    }

    private var rows: [PubkyContact] {
        let byKey = Dictionary(contacts.map { ($0.publicKey, $0) }) { first, _ in first }
        return rowOrder.compactMap { byKey[$0] }
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("contacts__import_nav_title"))
                .padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 8) {
                DisplayText(
                    t("contacts__import_select_title"),
                    accentColor: .pubkyGreen
                )

                BodyMText(t("contacts__import_select_description"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 24)
            .padding(.bottom, 16)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    CustomDivider()

                    ForEach(rows) { contact in
                        contactSelectRow(contact)
                        CustomDivider()
                    }
                }
                .padding(.horizontal, 16)
            }

            footerBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bottomSafeAreaPadding()
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .task {
            selectedKeys = Set(contacts.map(\.publicKey))
        }
    }

    // MARK: - Contact Select Row

    @ViewBuilder
    private func contactSelectRow(_ contact: PubkyContact) -> some View {
        let isSelected = selectedKeys.contains(contact.publicKey)

        Button {
            if isSelected {
                selectedKeys.remove(contact.publicKey)
            } else {
                selectedKeys.insert(contact.publicKey)
            }
        } label: {
            HStack(spacing: 16) {
                PubkyContactAvatar(contact: contact, size: 48)

                VStack(alignment: .leading, spacing: 4) {
                    CaptionText(contact.profile.truncatedPublicKey.localizedUppercase)

                    BodyMSBText(contact.displayName)
                        .lineLimit(1)
                }

                Spacer()

                checkmark(isSelected: isSelected)
            }
            .padding(.vertical, 24)
        }
        .disabled(contactsManager.isImportingContacts)
        .accessibilityLabel(contact.displayName)
        .accessibilityIdentifier("ContactImportSelect_\(contact.publicKey)")
    }

    // MARK: - Checkmark

    private func checkmark(isSelected: Bool) -> some View {
        Image(systemName: "checkmark")
            .font(.system(size: 18, weight: .bold))
            .foregroundColor(isSelected ? .pubkyGreen : .clear)
            .frame(width: 24, height: 24)
            .accessibilityHidden(true)
    }

    // MARK: - Footer Bar

    private var footerBar: some View {
        BottomActionBar(horizontalPadding: 0) {
            VStack(spacing: 0) {
                CustomDivider()

                HStack(spacing: 12) {
                    BodySText(t("contacts__import_selected_count", variables: ["count": "\(selectedKeys.count)"]))

                    Spacer()

                    pillButton(title: t("contacts__import_select_all"), isActive: selectedKeys.count == contacts.count) {
                        selectedKeys = Set(contacts.map(\.publicKey))
                    }
                    .disabled(contactsManager.isImportingContacts)
                    .accessibilityIdentifier("ContactImportSelectAll")

                    pillButton(title: t("contacts__import_select_none"), isActive: selectedKeys.isEmpty) {
                        selectedKeys = []
                    }
                    .disabled(contactsManager.isImportingContacts)
                    .accessibilityIdentifier("ContactImportSelectNone")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                CustomButton(
                    title: t("common__continue"),
                    isLoading: contactsManager.isImportingContacts
                ) {
                    await importSelectedContacts()
                }
                .padding(.horizontal, 16)
                .accessibilityIdentifier("ContactImportSelectContinue")
            }
        }
    }

    // MARK: - Pill Button

    private func pillButton(title: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CaptionText(title, textColor: isActive ? .white64 : .textPrimary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    Capsule()
                        .fill(isActive ? Color.white.opacity(0.05) : Color.white.opacity(0.1))
                )
                .overlay(
                    Capsule()
                        .stroke(Color.white10, lineWidth: 1)
                )
        }
        .disabled(isActive)
        .accessibilityLabel(title)
    }

    // MARK: - Actions

    private func importSelectedContacts() async {
        guard !contactsManager.isImportingContacts else { return }
        let selected = contacts.filter { selectedKeys.contains($0.publicKey) }

        guard !selected.isEmpty else {
            contactsManager.clearPendingImport()
            navigation.path = [.payContacts]
            return
        }
        guard app.sessionForContactChange(pubkyProfile) != nil else { return }

        let token = contactsManager.importGeneration

        do {
            try await contactsManager.importContacts(contacts: selected)
            if contactsManager.completePendingImport(token: token) {
                navigation.path = [.payContacts]
            }
        } catch is CancellationError {
            // A sign-out or reset stopped the import; it failed nothing the user can retry.
            return
        } catch {
            if !app.showWalletPaused(error) {
                app.toast(type: .error, title: t("contacts__import_error"))
            }
        }
    }
}

#Preview {
    let contacts = [
        PubkyContact(publicKey: "pubky1aaa111", profile: PubkyProfile(
            publicKey: "pubky1aaa111", name: "Alice", bio: "", imageUrl: nil, links: [], status: nil
        )),
        PubkyContact(publicKey: "pubky1bbb222", profile: PubkyProfile(
            publicKey: "pubky1bbb222", name: "Bob", bio: "", imageUrl: nil, links: [], status: nil
        )),
        PubkyContact(publicKey: "pubky1ccc333", profile: PubkyProfile(
            publicKey: "pubky1ccc333", name: "Carol", bio: "", imageUrl: nil, links: [], status: nil
        )),
        PubkyContact(publicKey: "pubky1ddd444", profile: PubkyProfile(
            publicKey: "pubky1ddd444", name: "Dave", bio: "", imageUrl: nil, links: [], status: nil
        )),
        PubkyContact(publicKey: "pubky1eee555", profile: PubkyProfile(
            publicKey: "pubky1eee555", name: "Eve", bio: "", imageUrl: nil, links: [], status: nil
        )),
    ]

    NavigationStack {
        ContactImportSelectView(contacts: contacts)
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(ContactsManager())
            .environmentObject(PubkyProfileManager())
    }
    .preferredColorScheme(.dark)
}
