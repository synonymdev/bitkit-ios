import Paykit
import SwiftUI

// MARK: - Config & Sheet Item

enum PubkyApprovalLocalAuthMode: Equatable {
    case authCheck
    case biometrics
    case none
}

func resolvePubkyApprovalLocalAuthMode(
    isPinEnabled: Bool,
    isBiometricEnabled: Bool,
    isBiometrySupported: Bool
) -> PubkyApprovalLocalAuthMode {
    if isPinEnabled {
        return .authCheck
    }

    if isBiometricEnabled, isBiometrySupported {
        return .biometrics
    }

    return .none
}

func pubkyAuthDisplayPublicKey(_ publicKey: String?) -> String {
    guard let publicKey else { return "" }
    let rawKey = publicKey.hasPrefix("pubky") ? String(publicKey.dropFirst("pubky".count)) : publicKey
    guard rawKey.count > 8 else { return rawKey }
    return "\(rawKey.prefix(4))...\(rawKey.suffix(4))"
}

/// Request data is shown literally: control and bidi characters are dropped so it cannot add lines or reorder the
/// sentence, and accent tags inside it must not be read as markup by the text components.
func pubkyAuthLiteralText(_ value: String) -> String {
    let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
    var text = String(String.UnicodeScalarView(value.unicodeScalars.filter { !hidden.contains($0.properties.generalCategory) }))
    while true {
        let stripped = text.replacingOccurrences(of: "<accent>", with: "").replacingOccurrences(of: "</accent>", with: "")
        if stripped == text {
            return text
        }
        text = stripped
    }
}

/// A homeserver that refuses the signup code and a failed connection get their own messages, since retrying is safe for both.
func pubkyAuthApprovalFailureDescription(_ error: Error) -> String {
    switch error {
    case let PubkyAuthRequestError.signerMismatch(expectedSigner):
        pubkyAuthOtherPubkyDescription(expectedSigner)
    case let PaykitError.Identity(code, _) where code == "signup_code_rejected":
        t("profile__auth_error_signup_code_rejected")
    case PaykitError.Transport:
        t("pubky_auth__identity_unavailable_desc")
    default:
        error.localizedDescription
    }
}

/// Names the pubky a refused request is for. `expectedSigner` is always a bare 52-character key.
func pubkyAuthOtherPubkyDescription(_ expectedSigner: String) -> String {
    t("pubky_auth__other_pubky", variables: ["pubky": "\(expectedSigner.prefix(4))...\(expectedSigner.suffix(4))"])
}

/// Fills each `{placeholder}` from the template only, so request data that itself contains a placeholder stays as it is.
func pubkyAuthFilledText(_ template: String, variables: [String: String]) -> String {
    var result = ""
    var rest = Substring(template)
    while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
        let key = String(rest[rest.index(after: open) ..< close])
        result += rest[..<open]
        result += variables[key] ?? String(rest[open ... close])
        rest = rest[rest.index(after: close)...]
    }
    return result + rest
}

struct PubkyAuthApprovalConfig {
    let request: PubkyAuthRequest
}

struct PubkyAuthApprovalSheetItem: SheetItem {
    let id: SheetID = .pubkyAuthApproval
    let size: SheetSize = .large
    let request: PubkyAuthRequest
    let presentationID: UUID
}

// MARK: - Sheet View

struct PubkyAuthApprovalSheet: View {
    @Environment(UsdtWalletManager.self) private var usdt
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager
    @EnvironmentObject private var settings: SettingsViewModel

    let config: PubkyAuthApprovalSheetItem

    @State private var state: ApprovalState
    @State private var isShowingAuthCheck = false
    @State private var usdtAddress: String?
    @State private var usdtUnavailable = false
    @State private var shareUsdt = false
    @State private var existingAccounts: [WatchOnlyAccountRecord] = []
    @State private var selectedAccountId: UUID?
    @State private var deliveredAccountId: UUID?

    private var createsIdentity: Bool {
        Self.requiresIdentityCreation(for: config.request, profile: pubkyProfile)
    }

    enum ApprovalState: Equatable {
        case watchOnlyConsent
        case chooseAccount
        case authorize
        case authorizing
        case success

        var canDismiss: Bool {
            self != .authorizing
        }

        mutating func updateUsdtAvailability(isEnabled: Bool, claim: PubkyAuthClaim?, shareUsdt: inout Bool) {
            if !isEnabled {
                shareUsdt = false
                if self == .watchOnlyConsent, claim?.sharesBitcoin != true {
                    self = .authorize
                }
            } else if self == .authorize, claim?.requiresUsdtAddress == true {
                self = .watchOnlyConsent
            }
        }

        @MainActor
        mutating func approveWatchOnlyConsent(offersAccountChoice: Bool = false) -> Bool {
            guard self == .watchOnlyConsent else { return false }
            self = offersAccountChoice ? .chooseAccount : .authorize
            return true
        }

        @MainActor
        mutating func beginAuthorization() -> Bool {
            guard self == .authorize else { return false }
            self = .authorizing
            return true
        }
    }

    init(config: PubkyAuthApprovalSheetItem) {
        self.config = config
        let isUsdtEnabled = Env.isUsdtEnabled && UsdtPreference.isEnabled()
        _state = State(initialValue: Self.initialState(for: config.request, isUsdtEnabled: isUsdtEnabled))
        _shareUsdt = State(initialValue: config.request.bitkitClaim?.sharesUsdt == true && isUsdtEnabled)
    }

    static func initialState(
        for request: PubkyAuthRequest,
        isUsdtEnabled: Bool = Env.isUsdtEnabled && UsdtPreference.isEnabled()
    ) -> ApprovalState {
        let claim = request.bitkitClaim
        return claim?.sharesBitcoin == true || (claim?.sharesUsdt == true && isUsdtEnabled) ? .watchOnlyConsent : .authorize
    }

    /// A same-name account is preselected, tracked first, then newest; with none, a new account keeps servers apart.
    static func preselectedAccountId(in accounts: [WatchOnlyAccountRecord], name: String) -> UUID? {
        accounts
            .filter { $0.name == name.trimmingCharacters(in: .whitespacesAndNewlines) }
            .max { ($0.isTrackingEnabled ? 1 : 0, $0.createdAt) < ($1.isTrackingEnabled ? 1 : 0, $1.createdAt) }?
            .id
    }

    static func requiresIdentityCreation(for request: PubkyAuthRequest, profile: PubkyProfileManager) -> Bool {
        request.requiresIdentityCreation(hasIdentity: profile.hasExistingIdentity)
    }

    private var headerTitle: String {
        switch state {
        case .watchOnlyConsent:
            t("pubky_auth__watch_only_intro_nav_title")
        case .chooseAccount:
            t("pubky_auth__account_nav_title")
        case .authorize, .authorizing:
            t("pubky_auth__title")
        case .success:
            t("pubky_auth__success_title")
        }
    }

    private var hasReceivingDetails: Bool {
        Self.initialState(for: config.request, isUsdtEnabled: settings.isUsdtEnabled) == .watchOnlyConsent
    }

    private var usdtAuthorizationUnavailable: Bool {
        config.request.bitkitClaim?.requiresUsdtAddress == true && !settings.isUsdtEnabled
    }

    private var showsBackButton: Bool {
        state == .chooseAccount || state == .authorize || state == .success
    }

    private var offersAccountChoice: Bool {
        config.request.bitkitClaim?.sharesBitcoin == true && !existingAccounts.isEmpty
    }

    var body: some View {
        Sheet(id: .pubkyAuthApproval, data: config, backgroundColor: .gray7, applyGradient: false) {
            if usdtAuthorizationUnavailable {
                VStack(alignment: .leading, spacing: 24) {
                    SheetHeader(title: t("pubky_auth__title"), topPadding: 28, bottomPadding: 22, dragIndicatorTopPadding: 8)
                    BodyMText(t("usdt__disabled"))
                    Spacer()
                    CustomButton(title: t("common__cancel")) { sheets.hideSheet() }
                        .accessibilityIdentifier("PubkyAuthCancel")
                }
                .padding(.horizontal, 16)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("PubkyAuthUsdtUnavailable")
            } else if state == .watchOnlyConsent {
                watchOnlyConsentContent
            } else {
                authorizationFlowContent
            }
        }
        .task(id: settings.isUsdtEnabled) {
            state.updateUsdtAvailability(isEnabled: settings.isUsdtEnabled, claim: config.request.bitkitClaim, shareUsdt: &shareUsdt)
            if !settings.isUsdtEnabled {
                usdtAddress = nil
            }
            await loadUsdtAddress()
        }
        .task {
            guard config.request.bitkitClaim?.sharesBitcoin == true,
                  !WatchOnlyAccountManager.shared.hasIncompleteSetup(authUrl: config.request.rawUrl)
            else { return }
            existingAccounts = WatchOnlyAccountManager.shared.accounts(for: LightningService.shared.currentWalletIndex)
                .filter { $0.setupState == .active }
            selectedAccountId = Self.preselectedAccountId(in: existingAccounts, name: watchOnlyAccountName)
        }
        .interactiveDismissDisabled(!state.canDismiss)
        .fullScreenCover(isPresented: $isShowingAuthCheck) {
            AuthCheck(
                onCancel: {
                    isShowingAuthCheck = false
                    state = .authorize
                },
                onPinVerified: {
                    isShowingAuthCheck = false
                    Task {
                        await performAuthorization()
                    }
                }
            )
        }
    }

    // MARK: - Watch-Only Consent

    private var watchOnlyConsentContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("pubky_auth__watch_only_intro_nav_title"),
                        topPadding: 28, bottomPadding: 0, dragIndicatorTopPadding: 8, titleKerning: 0)

            ViewThatFits(in: .vertical) {
                VStack(alignment: .leading, spacing: 32) {
                    watchOnlyConsentArtwork
                        .frame(minHeight: 0, idealHeight: 0, maxHeight: 256)
                        .layoutPriority(-1)

                    watchOnlyConsentIntroduction
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 32) {
                        watchOnlyConsentArtwork
                            .frame(height: 256)

                        watchOnlyConsentIntroduction
                    }
                }
                .scrollIndicators(.hidden)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)

            if config.request.bitkitClaim?.sharesUsdt == true, settings.isUsdtEnabled,
               config.request.bitkitClaim?.requiresUsdtAddress != true || usdtAddress == nil
            {
                usdtSharingConsent
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 32)
            }

            HStack(spacing: 16) {
                CustomButton(title: t("common__cancel"), variant: .secondary, titleKerning: 0, titleLineHeight: 20) { sheets.hideSheet() }
                    .accessibilityIdentifier("PubkyAuthWatchOnlyCancel")
                CustomButton(title: t("pubky_auth__watch_only_intro_approve"), isDisabled: receivingDetailsUnavailable,
                             titleKerning: 0, titleLineHeight: 20)
                {
                    _ = state.approveWatchOnlyConsent(offersAccountChoice: offersAccountChoice)
                }
                .accessibilityIdentifier("PubkyAuthWatchOnlyApprove")
            }
            .padding(.top, 32)
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PubkyAuthWatchOnlyConsent")
    }

    private var watchOnlyConsentArtwork: some View {
        Image("coin-stack-4")
            .resizable()
            .scaledToFit()
            .scaleEffect(328.0 / 256.0)
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }

    private var watchOnlyConsentIntroduction: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisplayText(t("pubky_auth__watch_only_intro_title"),
                        accentColor: config.request.bitkitClaim?.sharesBitcoin == true ? .blueAccent : .usdtAccent)
            BodyMText(t(introDescriptionKey), kerning: 0, lineHeight: 22)
                .accessibilityIdentifier("PubkyAuthWatchOnlyConsentDescription")
        }
    }

    private var receivingDetailsUnavailable: Bool {
        (config.request.bitkitClaim?.requiresUsdtAddress == true || shareUsdt) && usdtAddress == nil
    }

    private var usdtSharingConsent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if config.request.bitkitClaim?.requiresUsdtAddress != true {
                Toggle(isOn: $shareUsdt) {
                    BodyMText(t(config.request.bitkitClaim?.sharesBitcoin == true
                            ? "pubky_auth__share_usdt_optional" : "pubky_auth__share_usdt"), kerning: 0, lineHeight: 22)
                }
                .tint(.blueAccent)
                .accessibilityIdentifier("PubkyAuthShareUsdt")
            }
            if shareUsdt || config.request.bitkitClaim?.requiresUsdtAddress == true {
                if usdtUnavailable {
                    BodySText(t("pubky_auth__usdt_unavailable"), textColor: .white64)
                    Button(t("common__retry")) { Task { await loadUsdtAddress() } }
                        .tint(.blueAccent)
                } else if usdtAddress == nil {
                    ProgressView()
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PubkyAuthUsdtDetails")
    }

    // MARK: - Authorization

    private var authorizationFlowContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: headerTitle,
                showBackButton: showsBackButton,
                topPadding: 28, bottomPadding: state == .success ? 30 : 22, dragIndicatorTopPadding: 8,
                onBack: onBack
            )

            switch state {
            case .watchOnlyConsent:
                EmptyView()
            case .chooseAccount:
                chooseAccountContent
            case .authorize:
                authorizeContent
            case .authorizing:
                authorizingContent
            case .success:
                successContent
            }
        }
        .padding(.horizontal, 16)
    }

    private var authorizeContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            approvalDetails

            HStack(spacing: 16) {
                CustomButton(title: t("common__cancel"), variant: .secondary, titleKerning: 0, titleLineHeight: 20) {
                    sheets.hideSheet()
                }
                .accessibilityIdentifier("PubkyAuthCancel")

                CustomButton(title: t("pubky_auth__title"), titleKerning: 0, titleLineHeight: 20) {
                    await onAuthorize()
                }
                .disabled(receivingDetailsUnavailable || (config.request.bitkitClaim?.requiresUsdtAddress == true && !shareUsdt))
                .accessibilityIdentifier("PubkyAuthAuthorize")
            }
        }
    }

    // MARK: - Account Choice

    private var chooseAccountContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    BodyMText(t("pubky_auth__account_description"), kerning: 0, lineHeight: 22)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 16)

                    ForEach(existingAccounts) { account in
                        accountChoiceRow(
                            title: account.name,
                            subtitle: account.derivationPath,
                            id: account.id,
                            testIdentifier: "PubkyAuthAccount_\(account.accountIndex)"
                        )
                    }
                    accountChoiceRow(title: t("pubky_auth__account_new"), subtitle: nil, id: nil, testIdentifier: "PubkyAuthAccountNew")
                }
            }
            .scrollIndicators(.hidden)

            Spacer(minLength: 32)

            HStack(spacing: 16) {
                CustomButton(title: t("common__cancel"), variant: .secondary, titleKerning: 0, titleLineHeight: 20) {
                    sheets.hideSheet()
                }
                .accessibilityIdentifier("PubkyAuthAccountCancel")
                CustomButton(title: t("common__continue"), titleKerning: 0, titleLineHeight: 20) {
                    state = .authorize
                }
                .accessibilityIdentifier("PubkyAuthAccountContinue")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PubkyAuthChooseAccount")
    }

    private func accountChoiceRow(title: String, subtitle: String?, id: UUID?, testIdentifier: String) -> some View {
        Button {
            selectedAccountId = id
        } label: {
            SettingsRow(title: title, subtitle: subtitle, rightIcon: selectedAccountId == id ? .checkmark : nil)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(testIdentifier)
        .accessibilityAddTraits(selectedAccountId == id ? .isSelected : [])
    }

    // MARK: - Authorization Progress

    private var authorizingContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            approvalDetails

            BodySSBText(t("pubky_auth__authorizing"), textColor: .white32)
                .frame(maxWidth: .infinity)
                .frame(height: 56)
        }
    }

    // MARK: - Success

    private var successContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        successDescriptionText
                            .padding(.horizontal, 16)
                            .accessibilityIdentifier("PubkyAuthSharedDetails")

                        Spacer(minLength: 32)

                        Image("check")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 256, height: 256)
                            .scaleEffect(Self.checkIllustrationScale)
                            .frame(maxWidth: .infinity)

                        Spacer(minLength: 16)
                    }
                    .frame(minHeight: geometry.size.height, alignment: .top)
                }
                .scrollIndicators(.hidden)
            }

            CustomButton(title: t("common__ok"), titleKerning: 0, titleLineHeight: 20) {
                sheets.hideSheet()
            }
            .accessibilityIdentifier("PubkyAuthOK")
        }
    }

    // MARK: - Shared Components

    private var approvalDetails: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if createsIdentity {
                        BodyMText(t("pubky_auth__signup_description"))
                            .padding(.bottom, 16)
                    }

                    if !config.request.permissions.isEmpty {
                        descriptionText
                            .padding(.bottom, 32)
                    }

                    let relayUrl = config.request.relayDisplayUrl
                    let showsPaykitAccess = config.request.bitkitClaim?.includesPaykitAccess == true

                    if !config.request.permissions.isEmpty {
                        permissionsSection
                        if relayUrl != nil || showsPaykitAccess {
                            sectionDivider
                        }
                    }

                    if let relayUrl {
                        relaySection(relayUrl)
                        if showsPaykitAccess {
                            sectionDivider
                        }
                    }

                    if showsPaykitAccess {
                        VStack(alignment: .leading, spacing: 8) {
                            CaptionMText(t("pubky_auth__details"), textColor: .white64).frame(minHeight: 18)
                            BodySText(t("pubky_auth__paykit_access_description"), textColor: .textPrimary, kerning: 0, lineHeight: 20)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("PubkyAuthPaykitAccess")
                    }

                    Spacer(minLength: 32)

                    trustWarning
                        .padding(.bottom, 16)

                    if createsIdentity, let homeserver = config.request.homeserverPublicKey {
                        VStack(alignment: .leading, spacing: 8) {
                            CaptionMText(t("pubky_auth__homeserver"), textColor: .white64)
                            BodyMSBText(homeserver)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(24)
                        .background(Color.gray6)
                        .cornerRadius(16)
                        .padding(.bottom, 16)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("PubkySignupHomeserver")
                    } else {
                        profileCard
                            .padding(.bottom, 24)
                    }
                }
                .frame(minHeight: geometry.size.height, alignment: .top)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var serviceText: String {
        pubkyAuthLiteralText(config.request.serviceNames.joined(separator: t("profile__auth_approval_services_separator")))
    }

    private var requesterText: String {
        pubkyAuthLiteralText(config.request.clientID)
    }

    private var descriptionText: some View {
        BodyMText(
            requesterText.isEmpty
                ? t("pubky_auth__description_prefix") + "<accent>" + serviceText + "</accent>" + t("pubky_auth__description_suffix")
                : pubkyAuthFilledText(t("pubky_auth__description_named"), variables: ["clientId": requesterText, "service": serviceText]),
            accentColor: .textPrimary,
            accentFont: Fonts.bold,
            kerning: 0, lineHeight: 22
        )
    }

    private var introDescriptionKey: String {
        if config.request.bitkitClaim?.sharesBitcoin == true {
            return "pubky_auth__watch_only_intro_description"
        }
        return config.request.bitkitClaim?.requiresUsdtAddress == true
            ? "pubky_auth__usdt_intro_description" : "pubky_auth__usdt_intro_optional"
    }

    private var sharingSuccessKey: String {
        if shareUsdt, usdtAddress != nil, config.request.bitkitClaim?.sharesUsdt == true {
            return config.request.bitkitClaim?.sharesBitcoin == true ? "pubky_auth__shared_both" : "pubky_auth__shared_usdt"
        }
        return "pubky_auth__shared_bitcoin"
    }

    private func loadUsdtAddress() async {
        guard config.request.bitkitClaim?.sharesUsdt == true, settings.isUsdtEnabled else { return }
        usdtAddress = nil
        usdtUnavailable = false
        do {
            let address = try await usdt.paymentEndpoint().value
            guard settings.isUsdtEnabled else { return }
            usdtAddress = address
            if config.request.bitkitClaim?.requiresUsdtAddress == true {
                shareUsdt = true
            }
        } catch {
            usdtAddress = nil
            usdtUnavailable = true
            shareUsdt = false
        }
    }

    private func relaySection(_ relayUrl: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("pubky_auth__authorization_relay"), textColor: .white64).frame(minHeight: 18)
            HStack(alignment: .top, spacing: 4) {
                Image("globe")
                    .resizable()
                    .scaledToFit()
                    .foregroundColor(.white)
                    .frame(width: 16, height: 16)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                BodySSBText(pubkyAuthLiteralText(relayUrl))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("PubkyAuthRelayOrigin")

                Spacer(minLength: 0)
            }
        }
    }

    private var sectionDivider: some View {
        CustomDivider(color: .white10)
            .padding(.vertical, 12)
    }

    private var successDescriptionText: some View {
        let authorization = requesterText.isEmpty
            ? t("pubky_auth__success_prefix") + "<accent>" + truncatedPublicKey + "</accent>"
            + t("pubky_auth__success_middle") + "<accent>" + serviceText + "</accent>"
            + t("pubky_auth__success_suffix")
            : pubkyAuthFilledText(
                t("pubky_auth__success_named"),
                variables: ["pubky": truncatedPublicKey, "clientId": requesterText, "service": serviceText]
            )
        let sharedDetails = config.request.bitkitClaim?.sharesBitcoin == true || (shareUsdt && usdtAddress != nil)
            ? "\n\n" + t(sharingSuccessKey) : ""
        return BodyMText(
            authorization + sharedDetails,
            accentColor: .textPrimary,
            accentFont: Fonts.bold,
            kerning: 0, lineHeight: 22
        )
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("pubky_auth__requested_permissions"), textColor: .white64).frame(minHeight: 18)

            ForEach(Array(config.request.permissions.enumerated()), id: \.offset) { _, permission in
                permissionRow(permission)
            }
        }
    }

    private func permissionRow(_ permission: PubkyAuthPermission) -> some View {
        HStack(spacing: 4) {
            Image("permission-folder")
                .resizable()
                .scaledToFit()
                .frame(width: 13, height: 11)
                .frame(width: 16, height: 16)
                .foregroundColor(.white)

            BodySSBText(permission.displayPath)
                .lineLimit(1)

            Spacer()

            CaptionMText(permission.displayAccess, textColor: .gray1)
        }.frame(minHeight: 20)
    }

    private var trustWarning: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("pubky_auth__before_you_continue"), textColor: .white64).frame(minHeight: 18)
            BodySText(t("pubky_auth__trust_warning"), kerning: 0, lineHeight: 20)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var profileCard: some View {
        HStack(spacing: 16) {
            if let imageUri = pubkyProfile.displayImageUri {
                PubkyImage(uri: imageUri, size: 48)
            } else {
                Circle()
                    .fill(Color.gray5)
                    .frame(width: 48, height: 48)
                    .overlay {
                        Image("user-square")
                            .resizable()
                            .scaledToFit()
                            .foregroundColor(.white32)
                            .frame(width: 24, height: 24)
                    }
            }

            VStack(alignment: .leading, spacing: 0) {
                CaptionMText(
                    truncatedPublicKey.localizedUppercase,
                    textColor: .white64, kerning: 1, lineHeight: 18
                )
                .lineLimit(1)

                BodyMSBText(pubkyProfile.displayName ?? "", kerning: 0)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
        .background(Color.gray6)
        .cornerRadius(16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PubkyAuthProfile")
    }

    /// Figma draws the check illustration at 274pt inside its 256pt slot.
    private static let checkIllustrationScale: CGFloat = 274.0 / 256.0

    // MARK: - Actions

    @MainActor
    private func onAuthorize() async {
        guard !usdtAuthorizationUnavailable, state.beginAuthorization() else { return }

        switch resolvePubkyApprovalLocalAuthMode(
            isPinEnabled: settings.pinEnabled,
            isBiometricEnabled: settings.useBiometrics,
            isBiometrySupported: BiometricAuth.isAvailable
        ) {
        case .authCheck:
            isShowingAuthCheck = true
        case .biometrics:
            await authorizeWithBiometrics()
        case .none:
            await performAuthorization()
        }
    }

    @MainActor
    private func authorizeWithBiometrics() async {
        let biometricResult = await BiometricAuth.authenticate()

        switch biometricResult {
        case .success:
            await performAuthorization()
        case .cancelled:
            state = .authorize
        case let .failed(message):
            app.toast(type: .error, title: t("pubky_auth__biometric_failed"), description: message)
            state = .authorize
        }
    }

    @MainActor
    private func performAuthorization() async {
        guard state == .authorizing else { return }
        do {
            guard !usdtAuthorizationUnavailable else { throw PubkyAuthRequestError.invalidPaymentDetails }
            if createsIdentity {
                try await pubkyProfile.approveSignupAuth(request: config.request)
                guard sheets.pubkyAuthApprovalSheetItem?.request.rawUrl == config.request.rawUrl else {
                    return
                }
                sheets.hideSheet()
                return
            }

            guard let secretKey = PubkyProfileManager.activeSecretKeyHex() else {
                app.toast(type: .error, title: t("pubky_auth__no_identity"))
                state = .authorize
                return
            }

            try await PubkyService.approveAuthRequest(
                request: config.request,
                authUrl: config.request.rawUrl,
                accountName: watchOnlyAccountName,
                reusedAccountId: reusedAccountId,
                secretKeyHex: secretKey,
                approvedUsdtAddress: shareUsdt && settings.isUsdtEnabled ? usdtAddress : nil,
                usdtEndpoint: { try await usdt.paymentEndpoint() },
                isUsdtEnabled: { settings.isUsdtEnabled }
            )

            state = .success
        } catch {
            if case PubkySignupError.inProgress = error {
                app.toast(type: .info, title: t("pubky_auth__authorizing"))
                state = .authorize
                return
            }
            if case PubkySignupError.alreadySignedIn = error {
                app.toast(type: .info, title: t("pubky_auth__already_signed_in"))
                sheets.hideSheet()
                return
            }
            if config.request.isSignup {
                Logger.error("Failed to approve pubky signup", context: "PubkyAuthApprovalSheet")
            } else {
                Logger.error("Failed to approve pubky auth: \(error)", context: "PubkyAuthApprovalSheet")
            }
            app.toast(type: .error, title: t("pubky_auth__approval_failed"), description: pubkyAuthApprovalFailureDescription(error))
            // A retry resumes an unfinished new account, or shares again the account the server already holds,
            // so the choice is no longer offered.
            if WatchOnlyAccountManager.shared.hasIncompleteSetup(authUrl: config.request.rawUrl) {
                existingAccounts = []
                selectedAccountId = nil
            } else if let reusedAccountId, PubkyService.didDeliverCompanionClaim(error: error) {
                deliveredAccountId = reusedAccountId
                existingAccounts = []
            }
            state = .authorize
        }
    }

    private var reusedAccountId: UUID? {
        deliveredAccountId ?? (offersAccountChoice ? selectedAccountId : nil)
    }

    private var watchOnlyAccountName: String {
        return config.request.serviceNames.first.map {
            t("pubky_auth__watch_only_account_default_name", variables: ["service": $0])
        } ?? t("pubky_auth__watch_only_account_fallback_name")
    }

    private var truncatedPublicKey: String {
        pubkyAuthDisplayPublicKey(pubkyProfile.publicKey ?? pubkyProfile.profile?.publicKey)
    }

    private func onBack() {
        guard state.canDismiss else { return }
        if state == .chooseAccount {
            state = .watchOnlyConsent
        } else if state == .authorize, offersAccountChoice {
            state = .chooseAccount
        } else if state == .authorize, hasReceivingDetails {
            state = .watchOnlyConsent
        } else {
            sheets.hideSheet()
        }
    }
}
