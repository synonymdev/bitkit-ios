import SwiftUI

struct ContactsDestinationView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager
    @EnvironmentObject private var contactsManager: ContactsManager

    @State private var hasExistingIdentity: Bool?

    var body: some View {
        Group {
            if let hasExistingIdentity {
                if !pubkyProfile.isAuthenticated, hasExistingIdentity {
                    ProfileDestinationView(hasSeenIntro: app.hasSeenProfileIntro)
                } else if Self.showsIntro(
                    hasSeenIntro: app.hasSeenContactsIntro,
                    hasNoContacts: contactsManager.contacts.isEmpty,
                    isAuthenticated: pubkyProfile.isAuthenticated,
                    isRingAdopted: pubkyProfile.isRingAdoptedIdentity,
                    hasLoaded: contactsManager.hasLoaded
                ) {
                    ContactsIntroView()
                } else if pubkyProfile.isAuthenticated {
                    ContactsListView()
                } else if app.hasSeenProfileIntro {
                    PubkyChoiceView()
                } else {
                    ProfileIntroView()
                }
            } else {
                VStack {
                    NavigationBar(title: t("contacts__nav_title"))
                        .padding(.horizontal, 16)
                    Spacer()
                    ActivityIndicator(size: 32)
                        .accessibilityIdentifier("ContactsIdentityLoading")
                    Spacer()
                }
                .background(Color.customBlack)
                .navigationBarHidden(true)
            }
        }
        .task {
            let exists = await pubkyProfile.hasExistingIdentityForNavigation()
            guard !Task.isCancelled else { return }
            hasExistingIdentity = exists
        }
    }

    /// The intro shows only once this identity's contacts are known to be empty: a signed-in identity's saved contacts can
    /// take a while to load after a cold start, and the list shows its loading state until they do. A Ring identity's
    /// contacts are never loaded here, and a signed-out user has none.
    static func showsIntro(hasSeenIntro: Bool, hasNoContacts: Bool, isAuthenticated: Bool, isRingAdopted: Bool, hasLoaded: Bool) -> Bool {
        guard !hasSeenIntro, hasNoContacts else { return false }
        return !isAuthenticated || isRingAdopted || hasLoaded
    }
}
