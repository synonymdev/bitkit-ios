import SwiftUI

struct SendContactHeaderAvatar: View {
    @EnvironmentObject private var contactsManager: ContactsManager

    let publicKey: String

    var body: some View {
        if let contact {
            PubkyContactAvatar(contact: contact, size: 32)
        } else {
            ContactAvatarLetter(source: publicKey, size: 32)
        }
    }

    private var contact: PubkyContact? {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }
    }
}
