import SwiftUI

/// Picks the contact to pay; the payment itself goes on in the contact payment sheet.
struct SendContactSelectView: View {
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var sheets: SheetViewModel

    private var contacts: [PubkyContact] {
        contactsManager.contacts.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("wallet__recipient_contact"), showBackButton: true)

            if contactsManager.isAwaitingFirstLoad {
                Spacer()
                ActivityIndicator(size: 32)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else if contacts.isEmpty {
                Spacer()
                BodyMText(t("slashtags__contacts_no_found"), textColor: .white64)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        CaptionMText(t("contacts__nav_title").localizedUppercase, textColor: .white64)
                            .padding(.bottom, 16)

                        CustomDivider()

                        ForEach(contacts) { contact in
                            PubkyContactRow(contact: contact, verticalPadding: 24) {
                                pay(contact)
                            }
                            .accessibilityIdentifier("SendContact-\(contact.publicKey)")
                        }
                    }
                }
            }
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .sheetBackground()
    }

    private func pay(_ contact: PubkyContact) {
        sheets.hideSheetBeforePerforming(reason: "Paying a contact") {
            sheets.showSheet(.contactPayment, data: ContactPaymentSheetItem(publicKey: contact.publicKey))
        }
    }
}
