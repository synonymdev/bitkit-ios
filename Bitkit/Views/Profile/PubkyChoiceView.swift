import SwiftUI

struct PubkyChoiceView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager
    @EnvironmentObject var contactsManager: ContactsManager
    @EnvironmentObject var wallet: WalletViewModel
    @Environment(\.scenePhase) private var scenePhase

    @State private var screenOwner: PubkyProfileManager.RemovalPresentationOwner?
    @State private var screenGeneration: ProfileOperationAdmission.Generation?
    @State private var ringPubkys: [String] = []
    @State private var ringProfiles: [String: PubkyProfile] = [:]
    @State private var didLoad = false
    @State private var adoptingPubky: String?
    /// Bumped to look the rows up again. The `.task` keyed on it stops the previous lookup, and SwiftUI stops it when the
    /// screen goes away.
    @State private var ringLoadGeneration = 0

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

    /// Only the other rows' lookups stop, since they would compete with sign-in while the tapped row's can still land in
    /// time to be reused. A failed adopt reloads the rows so none is left on a bare key.
    @MainActor
    static func adoptRingIdentity(
        _ pubky: String,
        pubkyProfile: PubkyProfileManager,
        reloadRows: () -> Void
    ) async throws -> PubkyProfile? {
        let admission = ProfileOperationAdmission.shared
        return try await admission.withSessionTransition {
            pubkyProfile.cancelRingIdentityLookups(except: pubky)
            do {
                return try await pubkyProfile.adoptRingIdentity(pubky: pubky)
            } catch {
                if !Task.isCancelled, (try? admission.checkCurrent()) != nil {
                    reloadRows()
                }
                throw error
            }
        }
    }

    /// Contact discovery can outlast the refresh of a reused row profile. When that refresh finds the profile removed,
    /// Create Profile opens while discovery runs, so this returns no route then and the discovered one does not replace it.
    @MainActor
    static func destinationAfterAdoption(
        of adopted: PubkyProfile,
        pubkyProfile: PubkyProfileManager,
        contactsManager: ContactsManager
    ) async -> Route? {
        let owner = pubkyProfile.removalPresentationOwner
        guard PubkyPublicKeyFormat.matches(pubkyProfile.publicKey, adopted.publicKey),
              let scope = try? ProfileOperationAdmission.shared.capture() else { return nil }
        let admission = ProfileOperationAdmission.shared
        defer { admission.release(scope) }
        do { return try await admission.withScope(scope) {
            let destination = await contactsManager.destinationAfterAuthentication(
                profile: pubkyProfile.profile,
                publicKey: adopted.publicKey
            )
            try admission.checkCurrent()
            guard pubkyProfile.ownsRemovalPresentation(owner) else { return nil }
            guard !pubkyProfile.isProfileSetupPending else {
                contactsManager.clearPendingImport()
                return nil
            }
            return destination
        } } catch { return nil }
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
        .onChange(of: pubkyProfile.isAdoptingRingIdentity || pubkyProfile.isRestoringSession) { _, busy in
            if !busy, screenGeneration == nil {
                reloadIdentities()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProfileOperationAdmission.didReleaseOperation,
                                                        object: ProfileOperationAdmission.shared).receive(on: RunLoop.main))
        { _ in
            if screenGeneration == nil {
                reloadIdentities()
            }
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
            startAdopting(pubky)
        }
        .disabled(adoptingPubky != nil)
    }

    private func startAdopting(_ pubky: String) {
        guard adoptingPubky == nil, let screenOwner, let screenGeneration,
              pubkyProfile.ownsRemovalPresentation(screenOwner) else { return }
        adoptingPubky = pubky
        Task { await adopt(pubky, owner: screenOwner, generation: screenGeneration) }
    }

    private func adopt(_ pubky: String, owner: PubkyProfileManager.RemovalPresentationOwner,
                       generation: ProfileOperationAdmission.Generation) async
    {
        defer { adoptingPubky = nil }

        let admission = ProfileOperationAdmission.shared
        do { try await admission.withSessionTransition(expected: generation) {
            guard pubkyProfile.ownsRemovalPresentation(owner) else { throw PubkyServiceError.identityChanged }
            do {
                guard let adopted = try await Self.adoptRingIdentity(pubky, pubkyProfile: pubkyProfile, reloadRows: reloadIdentities) else {
                    try admission.checkCurrent()
                    navigation.navigate(.createProfile)
                    return
                }

                if let destination = await Self.destinationAfterAdoption(of: adopted, pubkyProfile: pubkyProfile, contactsManager: contactsManager) {
                    try admission.checkCurrent()
                    ContactPaymentsService.startEnablingForNewProfile(
                        pubkyProfile: pubkyProfile,
                        contactsManager: contactsManager,
                        wallet: wallet
                    )
                    navigation.path = [destination]
                }
            } catch {
                guard !Task.isCancelled, (try? admission.checkCurrent()) != nil else { throw error }
                try pubkyProfile.schedulePresentationContext { owner, generation in
                    screenOwner = owner
                    screenGeneration = generation
                    reloadIdentities()
                }
                app.toast(type: .error, title: t("profile__adopt_error_title"), description: error.profileErrorDescription)
            }
        } } catch {}
    }

    private func reloadIdentities() {
        ringLoadGeneration += 1
    }

    private func loadIdentities() async {
        if screenOwner == nil {
            screenOwner = pubkyProfile.removalPresentationOwner
        }
        guard let screenOwner, pubkyProfile.ownsRemovalPresentation(screenOwner) else { return }
        if screenGeneration == nil {
            guard let generation = try? ProfileOperationAdmission.shared.snapshot() else { return }
            screenGeneration = generation
        }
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
