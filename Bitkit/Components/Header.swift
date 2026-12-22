import SwiftUI

struct Header: View {
    @Environment(CalculatorInputManager.self) private var calculatorInput

    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var pubkyProfile: PubkyProfileManager

    @State private var requests: [PaykitIncomingRequest] = []
    @State private var payableRequestCounts = 0

    /// When true, shows the widget edit button (only on the widgets tab).
    var showWidgetEditButton: Bool = false
    /// Binding to widgets edit state; used when showWidgetEditButton is true.
    @Binding var isEditingWidgets: Bool

    init(showWidgetEditButton: Bool = false, isEditingWidgets: Binding<Bool> = .constant(false)) {
        self.showWidgetEditButton = showWidgetEditButton
        _isEditingWidgets = isEditingWidgets
    }

    private var payableRequests: Int {
        requests.filter(\.isPayable).count
    }

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            profileButton

            Spacer()

            HStack(alignment: .center, spacing: 8) {
                AppStatus(
                    testID: "HeaderAppStatus",
                    minHeight: ScreenLayout.headerHeight,
                    onPress: {
                        if dismissCalculatorIfNeeded() {
                            return
                        }
                        navigation.navigate(.appStatus)
                    }
                )

                // The list holds sent requests and history too, so it stays reachable with nothing to pay; the count is
                // only read out.
                if PaykitFeatureFlags.isUIEnabled {
                    Button {
                        if dismissCalculatorIfNeeded() {
                            return
                        }
                        navigation.navigate(.paymentRequests)
                    } label: {
                        Image("bell")
                            .resizable()
                            .scaledToFit()
                            .foregroundColor(.brandAccent)
                            .frame(width: 24, height: 24)
                            .frame(width: 32, height: ScreenLayout.headerHeight)
                            .contentShape(Rectangle())
                            .shadow(color: .brandAccent.opacity(0.5), radius: 8)
                    }
                    .accessibilityLabel(t("wallet__payment_requests"))
                    .accessibilityValue(
                        payableRequests > 0
                            ? t("wallet__payment_requests_pending_count", variables: ["count": "\(payableRequests)"])
                            : ""
                    )
                    .accessibilityIdentifier("PaymentRequestsBell")
                }

                if showWidgetEditButton {
                    Button(action: {
                        if dismissCalculatorIfNeeded() {
                            return
                        }
                        isEditingWidgets.toggle()
                    }) {
                        Image(isEditingWidgets ? "check-mark" : "pencil")
                            .resizable()
                            .foregroundColor(.textPrimary)
                            .frame(width: 24, height: 24)
                            .frame(width: 32, height: ScreenLayout.headerHeight)
                            .padding(.leading, 16)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("WidgetsEdit")
                }

                Button {
                    if dismissCalculatorIfNeeded() {
                        return
                    }

                    withAnimation {
                        app.showDrawer = true
                    }
                } label: {
                    Image("burger")
                        .resizable()
                        .foregroundColor(.textPrimary)
                        .frame(width: 24, height: 24)
                        .frame(width: 32, height: ScreenLayout.headerHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("HeaderMenu")
            }
        }
        .frame(height: ScreenLayout.headerHeight)
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            _ = dismissCalculatorIfNeeded()
        }
        .task { await countPayableRequests() }
        .onReceive(NotificationCenter.default.publisher(for: PaykitWalletRequests.changedNotification).receive(on: RunLoop.main)) { _ in
            // A request being paid counts no more at once: the read waits for its payment to end.
            let beingPaid = PaykitWalletRequests.shared.requestsBeingPaid
            requests = requests.map { $0.shown(beingPaid: beingPaid) }
            Task { await countPayableRequests() }
        }
    }

    private func countPayableRequests() async {
        guard PaykitFeatureFlags.isUIEnabled else { return }
        payableRequestCounts += 1
        let count = payableRequestCounts
        let requests = await (try? PaykitWalletRequests.shared.incomingRequests()) ?? []
        // An older count that ends later leaves the newer one.
        guard count == payableRequestCounts else { return }
        self.requests = requests
    }

    private var profileButton: some View {
        Button {
            if dismissCalculatorIfNeeded() {
                return
            }

            if let destination = Self.profileDestination(for: pubkyProfile, hasSeenIntro: app.hasSeenProfileIntro) {
                navigation.navigate(destination)
            }
        } label: {
            HStack(alignment: .center, spacing: 16) {
                profileAvatar

                if let name = pubkyProfile.displayName {
                    TitleText(name.capitalizingFirstLetterOfEachWord)
                } else {
                    TitleText(t("slashtags__your_name_capital"))
                }
            }
            .frame(height: ScreenLayout.headerHeight)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(pubkyProfile.displayName ?? t("profile__nav_title"))
        .accessibilityIdentifier("ProfileButton")
    }

    static func profileDestination(for profile: PubkyProfileManager, hasSeenIntro: Bool) -> Route? {
        if profile.isAuthenticated || profile.cachedName != nil || profile.initializationErrorMessage != nil {
            return .profile
        }
        guard profile.isInitialized else { return nil }
        guard !profile.hasExistingIdentity else { return .profile }
        return hasSeenIntro ? .pubkyChoice : .profileIntro
    }

    private func dismissCalculatorIfNeeded() -> Bool {
        guard calculatorInput.isPresented else { return false }
        calculatorInput.dismiss()
        return true
    }

    private var profileAvatar: some View {
        PubkyContactAvatar(
            name: pubkyProfile.displayName ?? t("slashtags__your_name_capital"),
            imageUrl: pubkyProfile.displayImageUri,
            size: 32
        )
    }
}
