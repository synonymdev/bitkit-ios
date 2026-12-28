import SwiftUI

struct PubkyChoiceView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var contactsManager: ContactsManager
    @Environment(\.scenePhase) private var scenePhase

    @State private var ringPubkys: [String] = []
    @State private var ringProfiles: [String: PubkyProfile] = [:]
    @State private var didLoad = false
    @State private var adoptingPubky: String?
    /// Bumped to look the rows up again. The `.task` keyed on it stops the previous lookup, and SwiftUI stops it when the
    /// screen goes away.
    @State private var ringLoadGeneration = 0
    /// One showing of the screen, during which Ring may open.
    @State private var visit = PaykitOpenAttempt()

    private var hasRingIdentities: Bool {
        !ringPubkys.isEmpty
    }

    static func descriptionKey(hasRingIdentities: Bool) -> String {
        hasRingIdentities ? "profile__choice_description_ring" : "profile__choice_description"
    }

    static func showsCreateCard(hasRingIdentities: Bool) -> Bool {
        !hasRingIdentities
    }

    /// Equals the manager's row profiles, so a row whose lookup now finds nothing drops its old name and avatar. While an
    /// adoption runs it only adds: adopting clears the manager's cache while this screen is still up, and rows must not
    /// flash back to bare keys before navigation.
    static func mirroredRingProfiles(
        _ shown: [String: PubkyProfile],
        found: [String: PubkyProfile],
        isAdopting: Bool
    ) -> [String: PubkyProfile] {
        guard isAdopting else { return found }
        return shown.merging(found) { _, latest in latest }
    }

    /// The row being adopted shows only its key-icon spinner.
    static func showsRingLookup(isLookingUp: Bool, hasProfile: Bool, isAdoptingRow: Bool) -> Bool {
        isLookingUp && !hasProfile && !isAdoptingRow
    }

    /// The row being adopted can be tapped too: that opens Ring again for a user who closed it without an answer.
    nonisolated static func isRowEnabled(_ pubky: String, adopting: String?, hasIdentity: Bool) -> Bool {
        !hasIdentity && (adopting == nil || adopting == pubky)
    }

    /// Only the other rows' lookups stop, since they would compete with sign-in while the tapped row's can still land in
    /// time to be reused. A failed adopt reloads the rows so none is left on a bare key.
    @MainActor
    static func adoptRingIdentity(
        _ pubky: String,
        visit: PaykitOpenAttempt = PaykitOpenAttempt(),
        isShown: @escaping @MainActor @Sendable () -> Bool = { true },
        pubkyProfile: PubkyProfileManager,
        shops: PaykitRingShopApproval? = nil,
        reloadRows: () -> Void
    ) async throws -> PubkyProfile? {
        // A shop that waits for an earlier sign-in doesn't come back with this one.
        (shops ?? .shared).signInEnded()
        pubkyProfile.cancelRingIdentityLookups(except: pubky)
        do {
            return try await pubkyProfile.signInWithRingIdentity(
                pubky: pubky, visit: visit, check: { guard isShown() else { throw CancellationError() } }
            )
        } catch {
            reloadRows()
            throw error
        }
    }

    /// Whether `route` is this screen's or one that follows a sign-in. Without an identity, Profile and Contacts show this screen.
    static func isShown(at route: Route?) -> Bool {
        switch route {
        case .pubkyChoice, .profile, .contacts, .createProfile, .contactImportOverview, .payContacts: true
        default: false
        }
    }

    /// When the refresh of a reused row profile finds the profile removed, Create Profile is already open.
    @MainActor
    static func destinationAfterAdoption(pubkyProfile: PubkyProfileManager) -> Route? {
        pubkyProfile.isProfileSetupPending ? nil : .profile
    }

    /// With contacts on, the adopted identity's follows are offered for import first. Discovery can outlast the refresh of a
    /// reused row profile; when that refresh finds the profile removed, Create Profile is open and the import is dropped.
    @MainActor
    static func destinationAfterAdoption(
        of adopted: PubkyProfile,
        pubkyProfile: PubkyProfileManager,
        contactsManager: ContactsManager,
        isContactsEnabled: Bool = PaykitFeatureFlags.isUIEnabled,
        isShown: () -> Bool = { true }
    ) async -> Route? {
        guard isContactsEnabled, !pubkyProfile.isProfileSetupPending else {
            return destinationAfterAdoption(pubkyProfile: pubkyProfile)
        }
        // The adoption's own session: a sign-out or re-adoption of the same key during discovery replaces it.
        guard let session = pubkyProfile.currentSession, !pubkyProfile.isDeletingProfile else { return nil }
        let preparation = await contactsManager.prepareImport(profile: pubkyProfile.profile, publicKey: adopted.publicKey)
        // A new session, a profile deletion, Ring removing the adopted key, a removed profile, a later import or the user going
        // on to another screen during discovery leaves nothing to import or open.
        guard isShown(), preparation != .overtaken, pubkyProfile.isCurrent(session), !pubkyProfile.isDeletingProfile,
              PubkyPublicKeyFormat.matches(pubkyProfile.publicKey, adopted.publicKey), !Task.isCancelled,
              !pubkyProfile.isProfileSetupPending
        else {
            // Only this call's own import goes: a later import, of this identity or another, keeps its own.
            if case let .ready(token) = preparation {
                contactsManager.clearPendingImport(token: token)
            }
            return nil
        }
        if case .ready = preparation {
            return .contactImportOverview
        }
        return .payContacts
    }

    /// Goes on from this screen as its own sign-in does, after one that finished while the screen didn't wait for it: a PIN
    /// lock takes the screen away. Without a profile, Create Profile opens by itself.
    @MainActor
    static func leaveAfterResumedSignIn(
        navigation: NavigationViewModel,
        pubkyProfile: PubkyProfileManager,
        contactsManager: ContactsManager,
        hasSeenProfileIntro: Bool,
        hasSeenContactsIntro: Bool,
        isContactsEnabled: Bool = PaykitFeatureFlags.isUIEnabled
    ) async {
        let wasShown = switch navigation.currentRoute {
        case .pubkyChoice: true
        // Without an identity, these show this screen themselves.
        case .profile: hasSeenProfileIntro
        case .contacts: hasSeenProfileIntro && hasSeenContactsIntro
        default: false
        }
        guard wasShown, let adopted = pubkyProfile.profile else { return }
        await goOn(
            after: adopted, shownAt: navigation.pathGeneration, navigation: navigation, pubkyProfile: pubkyProfile,
            contactsManager: contactsManager, isContactsEnabled: isContactsEnabled
        )
    }

    /// Opens what follows a sign-in, the profile's setup when `adopted` is nil. Nothing opens over where the user went since
    /// `visit`, the path's generation when the sign-in had the screen.
    @MainActor
    static func goOn(
        after adopted: PubkyProfile?,
        shownAt visit: Int,
        navigation: NavigationViewModel,
        pubkyProfile: PubkyProfileManager,
        contactsManager: ContactsManager,
        isContactsEnabled: Bool = PaykitFeatureFlags.isUIEnabled
    ) async {
        guard navigation.pathGeneration == visit else { return }
        guard let adopted else {
            navigation.navigate(.createProfile)
            return
        }
        guard let destination = await destinationAfterAdoption(
            of: adopted, pubkyProfile: pubkyProfile, contactsManager: contactsManager, isContactsEnabled: isContactsEnabled,
            isShown: { navigation.pathGeneration == visit }
        ) else { return }
        navigation.path = [destination]
    }

    var body: some View {
        ZStack {
            backgroundIllustrations

            VStack(spacing: 0) {
                NavigationBar(title: t("profile__nav_title"))
                    .padding(.horizontal, 16)

                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        titleSection
                            .padding(.top, 24)
                            .padding(.bottom, 24)

                        optionCards
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .clipped()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .bottomSafeAreaPadding()
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .task(id: ringLoadGeneration) { await loadIdentities() }
        .onAppear { visit = PaykitOpenAttempt() }
        .onDisappear {
            visit.end()
            // Back ends the wait for Ring. Its request stays open, for the next tap on the row or Ring's return.
            Task { [visit] in await PaykitWalletService.shared.ringSignIn.pause(visit) }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            pubkyProfile.forgetRingIdentityMisses()
            guard adoptingPubky == nil else { return }
            reloadIdentities()
        }
        .onReceive(pubkyProfile.$ringIdentityProfiles) { found in
            ringProfiles = Self.mirroredRingProfiles(ringProfiles, found: found, isAdopting: pubkyProfile.isAdoptingRingIdentity)
        }
    }

    // MARK: - Title Section

    private var titleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisplayText(
                t("profile__choice_title"),
                accentColor: .pubkyGreen
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)

            BodyMText(t(Self.descriptionKey(hasRingIdentities: hasRingIdentities)))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Option Cards

    private var optionCards: some View {
        VStack(spacing: 8) {
            if didLoad {
                if Self.showsCreateCard(hasRingIdentities: hasRingIdentities) {
                    PubkyChoiceRow(
                        icon: "user-plus",
                        caption: t("profile__choice_create_caption"),
                        title: t("profile__choice_create"),
                        accessibilityId: "PubkyChoiceCreate"
                    ) {
                        navigation.navigate(.createProfile)
                    }
                } else {
                    ForEach(ringPubkys, id: \.self) { pubky in
                        ringRow(pubky)
                    }
                }
            }
        }
    }

    private func ringRow(_ pubky: String) -> some View {
        let truncatedKey = PubkyPublicKeyFormat.displayTruncated(pubky)
        let key = PubkyPublicKeyFormat.normalized(pubky)
        let profile = key.flatMap { ringProfiles[$0] }
        let name = profile?.name ?? ""
        let title = name.isEmpty ? truncatedKey : name
        let isAdoptingRow = adoptingPubky == pubky

        return PubkyChoiceRow(
            systemIcon: "key.fill",
            caption: truncatedKey,
            title: title,
            avatarName: title,
            avatarImageUrl: profile?.imageUrl,
            isLoading: isAdoptingRow,
            isLookingUp: Self.showsRingLookup(
                isLookingUp: key.map { pubkyProfile.ringIdentityLookupsInFlight.contains($0) } ?? false,
                hasProfile: profile != nil,
                isAdoptingRow: isAdoptingRow
            ),
            lookupAccessibilityId: "PubkyChoiceRingLookup_\(pubky)",
            accessibilityId: "PubkyChoiceRing_\(pubky)"
        ) {
            if isAdoptingRow {
                reopenRing(for: pubky)
            } else {
                startAdopting(pubky)
            }
        }
        .disabled(!Self.isRowEnabled(pubky, adopting: adoptingPubky, hasIdentity: pubkyProfile.publicKey != nil))
    }

    private func startAdopting(_ pubky: String) {
        guard adoptingPubky == nil else { return }
        adoptingPubky = pubky
        Task { [visit, shownAt = navigation.pathGeneration] in await adopt(pubky, visit: visit, shownAt: shownAt) }
    }

    /// Does nothing unless Ring's answer is awaited.
    private func reopenRing(for pubky: String) {
        Task {
            do {
                try await PaykitWalletService.shared.ringSignIn.reopenRing(for: pubky)
            } catch {
                showFailure(error)
            }
        }
    }

    private func adopt(_ pubky: String, visit: PaykitOpenAttempt, shownAt: Int) async {
        defer { adoptingPubky = nil }

        do {
            let adopted = try await Self.adoptRingIdentity(
                pubky, visit: visit, isShown: { [navigation] in Self.isShown(at: navigation.currentRoute) },
                pubkyProfile: pubkyProfile, reloadRows: reloadIdentities
            )
            await Self.goOn(
                after: adopted, shownAt: shownAt, navigation: navigation, pubkyProfile: pubkyProfile, contactsManager: contactsManager
            )
        } catch is CancellationError {
            return
        } catch {
            showFailure(error)
        }
    }

    private func showFailure(_ error: Error) {
        app.toast(type: .error, title: t("profile__adopt_error_title"), description: AppViewModel.toastDescription(for: error))
    }

    private func reloadIdentities() {
        ringLoadGeneration += 1
    }

    private func loadIdentities() async {
        ringPubkys = SharedPubkyKeychain.listRingIdentities()
        didLoad = true
        await pubkyProfile.loadRingIdentityProfiles(ringPubkys)
    }

    // MARK: - Background Illustrations

    private var backgroundIllustrations: some View {
        GeometryReader { geo in
            Image("keyring")
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width * 0.83)
                .opacity(0.9)
                .position(
                    x: geo.size.width * 0.756,
                    y: geo.size.height * 0.753
                )

            Image("tag-pubky")
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width * 0.736)
                .position(
                    x: geo.size.width * 0.125,
                    y: geo.size.height * 0.839
                )
        }
        .ignoresSafeArea()
    }
}

#Preview {
    NavigationStack {
        PubkyChoiceView()
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(PubkyProfileManager())
            .environmentObject(ContactsManager())
            .environmentObject(WalletViewModel())
    }
    .preferredColorScheme(.dark)
}
