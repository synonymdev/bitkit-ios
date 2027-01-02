import BitkitCore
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

extension PubkyAuthRequest {
    /// Who asks, empty when the request doesn't say. A shop without a name goes by its App ID, as in the list of apps.
    var requesterName: String {
        PaykitAuthorizedApp.displayName(clientID) ?? shop.map { PaykitAuthorizedApp.unnamedTitle(appId: $0.appId) } ?? ""
    }
}

/// Paykit approves no shop under the label of another connected app.
private let labelTakenCode = "label_taken"

/// A homeserver that refuses the signup code and a failed connection get their own messages, since retrying is safe for both.
func pubkyAuthApprovalFailureDescription(_ error: Error) -> String {
    switch error {
    case let PubkyAuthRequestError.signerMismatch(expectedSigner):
        pubkyAuthOtherPubkyDescription(expectedSigner)
    case PubkyError.SignupCodeRejected:
        t("profile__auth_error_signup_code_rejected")
    case PubkyError.Transport, PubkyCompanionClaimError.RelayDeliveryFailure:
        t("pubky_auth__identity_unavailable_desc")
    case PaykitAppApprovalError.dropped, WalletError.ApprovalRefused,
         PaykitRingShopApproval.Ending.refused, PaykitRingShopApproval.Ending.timedOut, PaykitRingShopApproval.Ending.unusable:
        t("pubky_auth__service_sign_in_again")
    case PaykitRingShopApproval.Ending.failed:
        t("other__try_again")
    case _ where PaykitShopConnection.isBeforeSending(error):
        t("pubky_auth__service_sign_in_again")
    case PaykitAppApprovalError.unconfirmed:
        t("pubky_auth__service_unconfirmed")
    case PaykitRingShopApproval.Ending.labelTaken:
        t("pubky_auth__service_label_taken")
    case let WalletError.Permanent(failure) where failure.code() == labelTakenCode:
        t("pubky_auth__service_label_taken")
    case WalletError.NotSigner:
        t("pubky_auth__service_other_signer")
    case WalletError.UpdateRequired:
        t("profile__update_required")
    case let WalletError.NeedsUser(failure) where failure.code() == "device_clock_off":
        t("usdt__error_clock")
    case is WalletError, is PaykitAppApprovalError:
        t("pubky_auth__identity_unavailable_desc")
    default:
        AppViewModel.toastDescription(for: error)
    }
}

/// Whether a shop's link is used up, so there is nothing left to authorize with it.
func pubkyAuthEndsShopLink(_ error: Error) -> Bool {
    switch error {
    case PaykitAppApprovalError.dropped, PaykitAppApprovalError.unconfirmed,
         WalletError.ApprovalRefused, PaykitRingShopApproval.Ending.refused, PaykitRingShopApproval.Ending.timedOut,
         PaykitRingShopApproval.Ending.labelTaken, PaykitRingShopApproval.Ending.unusable: true
    case let WalletError.Permanent(failure) where failure.code() == labelTakenCode: true
    default: pubkyAuthIsUnusableShopLink(error) || PaykitShopConnection.isBeforeSending(error)
    }
}

/// Whether a shop's link can't be approved, such as one whose relay isn't a public HTTPS address.
func pubkyAuthIsUnusableShopLink(_ error: Error) -> Bool {
    if case PubkyAuthRequestError.unsupportedAppRequest = error {
        return true
    }
    guard case let .InvalidInput(field) = error as? WalletError else { return false }
    return field.hasPrefix("sign-in link")
}

extension AppViewModel {
    /// Says why a shop's approval ended without connecting it, also when the user has left the sheet.
    func toastShopApprovalFailure(_ error: Error) {
        onceUnlocked { app in
            if case PaykitAppApprovalError.unconfirmed = error {
                app.toast(type: .warning, title: t("pubky_auth__service_unconfirmed_title"), description: pubkyAuthApprovalFailureDescription(error))
            } else if pubkyAuthIsUnusableShopLink(error) {
                app.toast(type: .error, title: t("pubky_auth__invalid_request"), accessibilityIdentifier: "PubkyAuthInvalidRequestToast")
            } else {
                app.toast(type: .error, title: t("pubky_auth__approval_failed"), description: pubkyAuthApprovalFailureDescription(error))
            }
        }
    }

    /// Says how an approval ended that Bitkit finished by itself.
    func toastResumedShopApproval(_ outcome: AppApprovalOutcome) {
        switch outcome {
        case .completed: onceUnlocked { $0.toast(type: .success, title: t("pubky_auth__success_title")) }
        case .pending: break
        case .unconfirmed: toastShopApprovalFailure(PaykitAppApprovalError.unconfirmed)
        case .dropped: toastShopApprovalFailure(PaykitAppApprovalError.dropped)
        }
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

// MARK: - Shop Authorization

/// One shop's approval as the sheet shows it. When it takes longer than `patience`, the user is told that it goes on by itself
/// and can leave.
@MainActor
struct PubkyAuthShopAuthorization {
    var patience: Duration = .seconds(5)
    /// Nil once Pubky Ring has the shop's link: its return starts the approval again.
    let approve: @MainActor () async throws -> AppApprovalOutcome?
    /// Has Pubky Ring approve Bitkit itself; nil for a pubky Ring doesn't manage.
    var signIn: (@MainActor () async throws -> Void)?
    /// Whether Pubky Ring approved the shop before `approve` returned.
    var isApprovedByRing: @MainActor () -> Bool = { false }
    /// Whether the user left the sheet.
    var hasLeft: @MainActor () -> Bool = { false }
    /// Ends the shop's turn, so that a later sign-in through Ring doesn't bring it back. `signIn` sees to that itself: a lock can
    /// interrupt it, and then the shop keeps its turn.
    var endTurn: @MainActor () -> Void = {}
    let show: (PubkyAuthApprovalSheet.ApprovalState) -> Void

    func run() async throws {
        do {
            return try await authorize()
        } catch WalletError.NotSigner where signIn != nil {
            show(.signingIn)
        } catch {
            endTurn()
            throw error
        }
        try await signIn?()
        show(.authorizing)
        try await authorize()
    }

    private func authorize() async throws {
        let slow = Task {
            try await Task.sleep(for: patience)
            try Task.checkCancellation()
            show(.finishing)
        }
        defer { slow.cancel() }
        let outcome: AppApprovalOutcome?
        do {
            outcome = try await BackgroundTime.during("paykit app approval") { try await approve() }
        } catch {
            slow.cancel()
            // Whoever was told that it goes on by itself has to hear that it doesn't.
            guard endsUnsaid(error), case .success = await slow.result else { throw error }
            throw PaykitRingShopApproval.Ending.failed
        }
        slow.cancel()
        switch outcome {
        case .completed: show(.success)
        case .pending: show(.finishing)
        case nil:
            guard isApprovedByRing() else { return show(.authorize) }
            try await authorize()
        case .unconfirmed: throw PaykitAppApprovalError.unconfirmed
        case .dropped: throw PaykitAppApprovalError.dropped
        }
    }

    /// Whether the user wouldn't hear of `error`. Ring isn't asked for its approval once they left.
    private func endsUnsaid(_ error: Error) -> Bool {
        if case WalletError.NotSigner = error {
            return signIn != nil && hasLeft()
        }
        return error is CancellationError
    }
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
    /// The tap whose PIN is asked for.
    @State private var tapToCheck: AuthorizeTap?
    /// What was already made for this link. A retry sends it again, so the user's choices are no longer offered.
    @State private var answer: PaykitShopAnswer?
    @State private var usdtAddress: String?
    @State private var usdtUnavailable = false
    @State private var shareUsdt: Bool
    @State private var existingAccounts: [WatchOnlyAccountRecord] = []
    @State private var selectedAccountId: UUID?
    /// Whether this sheet asked what to share. One that opened with an answer already made, or with Ring's approval, didn't.
    @State private var hasChosen = false
    /// The user's stay for the approval that runs. Pubky Ring isn't opened once it ended.
    @State private var visit = PaykitOpenAttempt()
    /// Whether this approval's own call still runs. One that ends meanwhile is an earlier approval.
    @State private var isApproving = false

    private let ring = PaykitRingShopApproval.shared

    private var isApprovedByRing: Bool {
        ring.approvedLink == config.request.rawUrl
    }

    private var createsIdentity: Bool {
        Self.requiresIdentityCreation(for: config.request, profile: pubkyProfile)
    }

    /// What the sheet showed when the user tapped Authorize. The PIN or Face ID comes after, and the profile can change behind it.
    struct AuthorizeTap: Identifiable {
        let id = UUID()
        let publicKey: String?
        /// Nil when the user has still to be asked what to share.
        let choice: PaykitShopConnection.Choice?
        let isStillUnlocked: () -> Bool
    }

    enum ApprovalState: Equatable {
        case watchOnlyConsent
        case chooseAccount
        case authorize
        case authorizing
        /// Pubky Ring is asked to approve Bitkit itself first.
        case signingIn
        case success
        /// A shop's approval that goes on by itself, whether or not the user stays.
        case finishing

        var canDismiss: Bool {
            self != .authorizing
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
        let answer = PaykitShopConnection().answer(for: config.request)
        _answer = State(initialValue: answer)
        let isApprovedByRing = PaykitRingShopApproval.shared.approvedLink == config.request.rawUrl
        let state = Self.initialState(for: config.request, answer: answer, isApprovedByRing: isApprovedByRing)
        _state = State(initialValue: state)
        _shareUsdt = State(
            initialValue: state == .watchOnlyConsent && config.request.bitkitClaim?.sharesUsdt == true && Env.isUsdtEnabled
                && UsdtPreference.isEnabled()
        )
    }

    static func initialState(for request: PubkyAuthRequest, answer: PaykitShopAnswer? = nil, isApprovedByRing: Bool = false) -> ApprovalState {
        request.bitkitClaim != nil && answer == nil && !isApprovedByRing ? .watchOnlyConsent : .authorize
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
        case .authorize, .authorizing, .signingIn:
            t("pubky_auth__title")
        case .success:
            t("pubky_auth__success_title")
        case .finishing:
            t("pubky_auth__authorizing")
        }
    }

    private var showsOutcome: Bool {
        state == .success || state == .finishing
    }

    private var hasReceivingDetails: Bool {
        Self.initialState(for: config.request, answer: answer, isApprovedByRing: isApprovedByRing) == .watchOnlyConsent
    }

    private var showsBackButton: Bool {
        state == .chooseAccount || state == .authorize || state == .signingIn || showsOutcome
    }

    private var offersAccountChoice: Bool {
        hasReceivingDetails && !existingAccounts.isEmpty
    }

    var body: some View {
        Sheet(id: .pubkyAuthApproval, data: config, backgroundColor: .gray7, applyGradient: false) {
            if state == .watchOnlyConsent {
                watchOnlyConsentContent
            } else {
                authorizationFlowContent
            }
        }
        .task(id: settings.isUsdtEnabled) {
            if !settings.isUsdtEnabled {
                shareUsdt = false
                usdtAddress = nil
            }
            await loadUsdtAddress()
        }
        .task {
            loadAccounts()
        }
        .onReceive(PaykitAppApproval.ended) { approval in
            guard approval.appId == config.request.shop?.appId else { return }
            let isOwn = state == .finishing && !isApproving
            if approval.outcome == .completed {
                guard isOwn else { return app.toastResumedShopApproval(.completed) }
                state = .success
            } else if isOwn {
                sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Shop approval ended")
            }
        }
        .onChange(of: isApprovedByRing, initial: true) { _, isApproved in
            guard isApproved else {
                // A sheet that opened with Ring's approval asked nothing, so it does once that approval is gone.
                if state == .authorize {
                    loadAnswer()
                    state = startOver
                }
                return
            }
            // Whatever the sheet shows by now: the user has authorized the shop here and in Ring.
            guard state.canDismiss, !showsOutcome else { return }
            state = .authorizing
            let tap = authorizeTap(ring.approvedPubky(for: config.request.rawUrl))
            Task { await authorizeShop(tap) }
        }
        .onDisappear {
            leaveRing()
            // A lock closes the sheet too, and it would open again at its start.
            if state == .finishing {
                sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Shop approval goes on")
            }
        }
        .interactiveDismissDisabled(!state.canDismiss)
        .fullScreenCover(item: $tapToCheck) { tap in
            AuthCheck(
                onCancel: {
                    tapToCheck = nil
                    state = .authorize
                },
                onPinVerified: {
                    tapToCheck = nil
                    Task {
                        await performAuthorization(tap)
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

            if config.request.bitkitClaim?.sharesUsdt == true, settings.isUsdtEnabled {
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
                    if state.approveWatchOnlyConsent(offersAccountChoice: offersAccountChoice) {
                        hasChosen = true
                    }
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
            DisplayText(t("pubky_auth__watch_only_intro_title"), accentColor: .blueAccent)
            BodyMText(t("pubky_auth__watch_only_intro_description"), kerning: 0, lineHeight: 22)
                .accessibilityIdentifier("PubkyAuthWatchOnlyConsentDescription")
        }
    }

    private var receivingDetailsUnavailable: Bool {
        answer == nil && shareUsdt && usdtAddress == nil
    }

    private var usdtSharingConsent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $shareUsdt) {
                BodyMText(t("pubky_auth__share_usdt_optional"), kerning: 0, lineHeight: 22)
            }
            .tint(.blueAccent)
            .accessibilityIdentifier("PubkyAuthShareUsdt")
            if shareUsdt {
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
                topPadding: 28, bottomPadding: showsOutcome ? 30 : 22, dragIndicatorTopPadding: 8,
                onBack: onBack
            )

            switch state {
            case .watchOnlyConsent:
                EmptyView()
            case .chooseAccount:
                chooseAccountContent
            case .authorize:
                authorizeContent
            case .authorizing, .signingIn:
                authorizingContent
            case .success:
                outcomeContent(successDescriptionText, illustration: "check")
            case .finishing:
                outcomeContent(outcomeText(t("pubky_auth__service_finishing")), illustration: "hourglass")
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
                .disabled(receivingDetailsUnavailable)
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

    // MARK: - Outcome

    private func outcomeContent(_ description: some View, illustration: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        description
                            .padding(.horizontal, 16)
                            .accessibilityIdentifier("PubkyAuthSharedDetails")

                        Spacer(minLength: 32)

                        Image(illustration)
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

                    if !config.request.permissions.isEmpty {
                        permissionsSection
                        if relayUrl != nil {
                            sectionDivider
                        }
                    }

                    if let relayUrl {
                        relaySection(relayUrl)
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
        config.request.requesterName
    }

    private var descriptionText: some View {
        let shopDescription = config.request.shop.map { _ in
            pubkyAuthFilledText(t("pubky_auth__service_description"), variables: ["clientId": requesterText])
        }
        return BodyMText(
            shopDescription ?? (requesterText.isEmpty
                ? t("pubky_auth__description_prefix") + "<accent>" + serviceText + "</accent>" + t("pubky_auth__description_suffix")
                : pubkyAuthFilledText(t("pubky_auth__description_named"), variables: ["clientId": requesterText, "service": serviceText])),
            accentColor: .textPrimary,
            accentFont: Fonts.bold,
            kerning: 0, lineHeight: 22
        )
    }

    private func loadUsdtAddress() async {
        guard config.request.bitkitClaim?.sharesUsdt == true, settings.isUsdtEnabled else { return }
        usdtAddress = nil
        usdtUnavailable = false
        do {
            let address = try await usdt.receiveAddress()
            guard settings.isUsdtEnabled else { return }
            usdtAddress = address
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
        if config.request.shop != nil {
            let sharedDetails = answer.map { "\n\n" + t($0.sharesUsdt ? "pubky_auth__shared_both" : "pubky_auth__shared_bitcoin") }
            return outcomeText(pubkyAuthFilledText(
                t("pubky_auth__service_success"),
                variables: ["pubky": truncatedPublicKey, "clientId": requesterText]
            ) + (sharedDetails ?? ""))
        }
        let authorization = requesterText.isEmpty
            ? t("pubky_auth__success_prefix") + "<accent>" + truncatedPublicKey + "</accent>"
            + t("pubky_auth__success_middle") + "<accent>" + serviceText + "</accent>"
            + t("pubky_auth__success_suffix")
            : pubkyAuthFilledText(
                t("pubky_auth__success_named"),
                variables: ["pubky": truncatedPublicKey, "clientId": requesterText, "service": serviceText]
            )
        return outcomeText(authorization)
    }

    private func outcomeText(_ text: String) -> BodyMText {
        BodyMText(text, accentColor: .textPrimary, accentFont: Fonts.bold, kerning: 0, lineHeight: 22)
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("pubky_auth__requested_permissions"), textColor: .white64).frame(minHeight: 18)

            if config.request.shop != nil {
                PubkyServicePermissions()
            } else {
                ForEach(Array(config.request.permissions.enumerated()), id: \.offset) { _, permission in
                    PubkyPermissionRow(title: permission.displayPath, access: permission.displayAccess)
                }
            }
        }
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
        guard state.beginAuthorization() else { return }
        let tap = authorizeTap(shownPublicKey)

        switch resolvePubkyApprovalLocalAuthMode(
            isPinEnabled: settings.pinEnabled,
            isBiometricEnabled: settings.useBiometrics,
            isBiometrySupported: BiometricAuth.isAvailable
        ) {
        case .authCheck:
            tapToCheck = tap
        case .biometrics:
            await authorizeWithBiometrics(tap)
        case .none:
            await performAuthorization(tap)
        }
    }

    @MainActor
    private func authorizeWithBiometrics(_ tap: AuthorizeTap) async {
        let biometricResult = await BiometricAuth.authenticate()

        switch biometricResult {
        case .success:
            await performAuthorization(tap)
        case .cancelled:
            state = .authorize
        case let .failed(message):
            app.toast(type: .error, title: t("pubky_auth__biometric_failed"), description: message)
            state = .authorize
        }
    }

    @MainActor
    private func performAuthorization(_ tap: AuthorizeTap) async {
        guard state == .authorizing else { return }
        guard config.request.shop == nil else {
            await authorizeShop(tap)
            return
        }
        do {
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
                secretKeyHex: secretKey
            )

            state = .success
        } catch {
            // As without a key.
            if error is PaykitSessionRefusal.Refused {
                app.toast(type: .error, title: t("pubky_auth__no_identity"))
                state = .authorize
                return
            }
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
            state = .authorize
        }
    }

    /// Approves the shop, whether or not the user stays to see how it ends.
    @MainActor
    private func authorizeShop(_ tap: AuthorizeTap) async {
        let visit = PaykitOpenAttempt()
        self.visit = visit
        isApproving = true
        defer { isApproving = false }
        do {
            try await PubkyAuthShopAuthorization(
                approve: { [request = config.request, shownPublicKey = tap.publicKey, choice = tap.choice, usdt, settings] in
                    try await PaykitShopConnection(visit: visit).connect(
                        request, shownPublicKey: shownPublicKey, choice: choice,
                        usdtAddress: { try await usdt.receiveAddress() }, isUsdtEnabled: { settings.isUsdtEnabled }
                    )
                },
                signIn: ringSignIn(tap, visit: visit),
                isApprovedByRing: { isApprovedByRing },
                hasLeft: { !visit.isCurrent },
                endTurn: { ring.signInEnded(of: config.request.rawUrl) },
                show: {
                    loadAnswer()
                    state = $0 == .authorize ? startOver : $0
                    if $0 == .success {
                        app.tellShopApproved(presentationID: config.presentationID, isLockedSince: !tap.isStillUnlocked())
                    } else if $0 == .finishing {
                        app.shopApprovalGoesOn(presentationID: config.presentationID, isLockedSince: !tap.isStillUnlocked())
                    }
                }
            ).run()
        } catch {
            loadAnswer()
            guard !(error is CancellationError) else {
                state = startOver
                return
            }
            Logger.error("Failed to approve a shop: \(PaykitWalletService.describe(error))", context: "PubkyAuthApprovalSheet")
            app.toastShopApprovalFailure(error)
            if pubkyAuthEndsShopLink(error) {
                sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Shop link is used up")
            } else {
                state = startOver
            }
        }
    }

    /// Where the user can try again. A sheet that hasn't asked what to share does so first when no answer is left and what they
    /// chose before Ring had the link doesn't count anymore.
    private var startOver: ApprovalState {
        hasChosen ? .authorize : Self.initialState(for: config.request, answer: answer, isApprovedByRing: isApprovedByRing)
    }

    /// Has Ring approve Bitkit itself, as the contacts do; nil for a pubky Ring doesn't manage.
    private func ringSignIn(_ tap: AuthorizeTap, visit: PaykitOpenAttempt) -> (@MainActor () async throws -> Void)? {
        guard let pubky = tap.publicKey, ring.isLinked(pubky) else { return nil }
        return { [ring, pubkyProfile, link = config.request.rawUrl] in
            guard let choice = tap.choice else { throw CancellationError() }
            // Nothing is kept for a shop whose sheet has closed by now.
            try visit.check()
            try await ring.signIn(link: link, pubky: pubky, choice: choice, isLockedSince: { !tap.isStillUnlocked() }) {
                try await pubkyProfile.retryPaykitWallet(visit: visit)
            }
        }
    }

    /// Ends a wait for Ring to approve Bitkit itself; `authorizeShop` then goes back to the start.
    private func leaveRing() {
        visit.end()
        if state == .signingIn {
            Task { [visit] in await PaykitWalletService.shared.ringSignIn.pause(visit) }
        }
    }

    private func loadAnswer() {
        answer = PaykitShopConnection().answer(for: config.request)
        loadAccounts()
    }

    /// The accounts to choose from; none once an account's setup for this shop has started, since that one goes on.
    private func loadAccounts() {
        guard hasReceivingDetails, let owner = shopOwner,
              WatchOnlyAccountManager.shared.unfinishedAccount(authUrl: config.request.rawUrl, shop: owner) == nil
        else {
            existingAccounts = []
            return
        }
        existingAccounts = WatchOnlyAccountManager.shared.reusableAccounts
        // Only the account this shop already has is preselected: every server's request has the same default name, so sharing
        // another shop's account needs a pick.
        if !hasChosen {
            selectedAccountId = WatchOnlyAccountManager.shared.reusableAccount(of: owner)?.id
        }
    }

    private var shopOwner: WatchOnlyAccountShop? {
        guard let shop = config.request.shop, let secretKeyHex = PaykitWalletService.heldSecretKeyHex() else { return nil }
        return try? PaykitShopConnection.Seller(secretKeyHex: secretKeyHex).shop(appId: shop.appId)
    }

    private func authorizeTap(_ publicKey: String?) -> AuthorizeTap {
        AuthorizeTap(publicKey: publicKey, choice: choice, isStillUnlocked: app.lockCheck())
    }

    /// What the user chose to share: before Ring had the link, whatever the sheet shows by now, or else here.
    private var choice: PaykitShopConnection.Choice? {
        if let approvedChoice = ring.approvedChoice(for: config.request.rawUrl) {
            return approvedChoice
        }
        guard hasChosen || config.request.bitkitClaim == nil else { return nil }
        return PaykitShopConnection.Choice(
            accountName: watchOnlyAccountName,
            accountId: selectedAccountId,
            usdtAddress: shareUsdt && settings.isUsdtEnabled ? usdtAddress : nil
        )
    }

    private var watchOnlyAccountName: String {
        return config.request.serviceNames.first.map {
            t("pubky_auth__watch_only_account_default_name", variables: ["service": $0])
        } ?? t("pubky_auth__watch_only_account_fallback_name")
    }

    private var shownPublicKey: String? {
        pubkyProfile.publicKey ?? pubkyProfile.profile?.publicKey
    }

    private var truncatedPublicKey: String {
        pubkyAuthDisplayPublicKey(shownPublicKey)
    }

    private func onBack() {
        guard state.canDismiss else { return }
        if state == .signingIn {
            leaveRing()
        } else if state == .chooseAccount {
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
