import Lottie
import SwiftUI

struct SubscriptionSheetItem: SheetItem {
    enum Route: Hashable {
        case create
        case createAmount
        case createRecipient
        case proposalSent(PaykitSubscription)
        case review(PaykitSubscription)
        case success
        case details(PaykitSubscription)
        case cancel(PaykitSubscription)
        case payment(SendRoute)
        case allowanceContact
        case allowanceSet(PubkyContact)
        case allowanceReview(PaykitAllowanceEntry)
        case allowanceDetail(PaykitAllowanceEntry)
    }

    let route: Route
    let id: SheetID = .subscription
    let size: SheetSize = .large
}

struct SubscriptionsView: View {
    private enum Tab: String, CustomStringConvertible {
        case overview
        case allowances
        case payments

        var description: String {
            switch self {
            case .overview: t("subscriptions__overview")
            case .allowances: t("subscriptions__allowances")
            case .payments: t("subscriptions__payments")
            }
        }
    }

    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @Environment(PaykitPaymentRequestManager.self) private var paymentRequests
    @Environment(PaykitAllowanceManager.self) private var allowances
    @AppStorage("showDevSettings") private var showDevSettings = Env.isDebug
    @AppStorage(PaykitFeatureFlags.allowancesEnabledKey) private var allowancesOverride: Bool?

    @State private var selectedTab = Tab.overview
    @State private var now = SubscriptionClock.subscriptionNow()
    private let showPayments: Bool

    init(showPayments: Bool = false) {
        self.showPayments = showPayments
        _selectedTab = State(initialValue: showPayments ? .payments : .overview)
    }

    private var proposals: [PaykitSubscription] {
        paymentRequests.subscriptions.filter { $0.isPayer && $0.isProposalVisible(at: now) }
    }

    private var active: [PaykitSubscription] {
        subscriptionSections(subscriptions: paymentRequests.subscriptions, now: now).active
    }

    private var expired: [PaykitSubscription] {
        subscriptionSections(subscriptions: paymentRequests.subscriptions, now: now).expired
    }

    private var created: [PaykitSubscription] {
        subscriptionSections(subscriptions: paymentRequests.subscriptions, now: now).created
    }

    private var hasVisibleSubscriptions: Bool {
        !proposals.isEmpty || !active.isEmpty || !expired.isEmpty || !created.isEmpty
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            InsetHeaderScrollView(
                header: { header },
                content: {
                    Group {
                        if selectedTab == .payments {
                            PaymentRequestsView()
                        } else if selectedTab == .allowances {
                            AllowancesTab()
                        } else if !hasVisibleSubscriptions {
                            emptyState
                        } else {
                            overview
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.horizontal, 16)
                }
            )

            footer
        }
        .background(Color.black)
        .navigationBarHidden(true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SubscriptionsScreen")
        .task {
            await paymentRequests.refresh()
        }
        .onChange(of: showPayments) { _, showPayments in
            selectedTab = showPayments ? .payments : .overview
        }
        .onChange(of: areAllowancesEnabled) { _, enabled in
            if !enabled, selectedTab == .allowances {
                selectedTab = .overview
            }
        }
        .task(id: nextTransitionDate) {
            guard let nextTransitionDate else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, nextTransitionDate.timeIntervalSince(now))))
            } catch {
                return
            }
            now = SubscriptionClock.subscriptionNow()
        }
    }

    private var areAllowancesEnabled: Bool {
        PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: showDevSettings, override: allowancesOverride)
    }

    private var nextTransitionDate: Date? {
        subscriptionNextTransitionDate(subscriptions: paymentRequests.subscriptions, now: now)
    }

    private var header: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("subscriptions__title"))
            SegmentedControl(
                selectedTab: $selectedTab,
                tabItems: [
                    TabItem(Tab.overview),
                    TabItem(Tab.allowances),
                    TabItem(Tab.payments, badge: allowances.payable(paymentRequests.pendingRequests).count),
                ].filter { areAllowancesEnabled || $0.tab != .allowances },
                inactiveColor: .white.opacity(0.5)
            )
        }
        .padding(.horizontal, 16)
        .background(BlurView().ignoresSafeArea(edges: .top))
        .compositingGroup()
        .shadow(color: .black.opacity(0.5), radius: 8, x: 0, y: 20)
    }

    private var overview: some View {
        // Not lazy: while something like VoiceOver reads the elements, a lazy stack can lay itself out without end.
        VStack(alignment: .leading, spacing: 32) {
            metrics
            section(t("subscriptions__proposals"), subscriptions: proposals)
            section(t("subscriptions__active"), subscriptions: active)
            section(t("subscriptions__expired"), subscriptions: expired)
            section(t("subscriptions__created"), subscriptions: created)
        }
        .padding(.top, 32)
        .padding(.bottom, ScreenLayout.floatingFooterClearance)
    }

    private var footer: some View {
        Group {
            if selectedTab == .overview {
                CustomButton(title: t("subscriptions__create"), variant: .secondary) {
                    sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .create))
                }
                .accessibilityIdentifier("SubscriptionCreate")
            } else if selectedTab == .allowances {
                CustomButton(title: t("subscriptions__allowance_add")) {
                    sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .allowanceContact))
                }
                .accessibilityIdentifier("AllowanceAdd")
            } else {
                PaymentRequestsFooterButton()
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            Image("subscription-intro-clock")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 256, height: 256)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)

            Spacer().frame(height: 32)

            DisplayText(t("subscriptions__empty_headline"), accentColor: .purpleAccent)
            Spacer().frame(height: 8)
            BodyMText(t("subscriptions__empty_description"), textColor: .white64)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, ScreenLayout.floatingFooterClearance)
    }

    private var metrics: some View {
        HStack(spacing: 16) {
            SubscriptionMetric(title: t("subscriptions__monthly_cost"), icon: "calendar") {
                let costs = subscriptionMonthlyCosts(subscriptions: paymentRequests.subscriptions, now: now)
                if let sats = subscriptionMonthlyCostSats(amounts: costs, rate: currency.paykitRate) {
                    MoneyText(sats: sats, size: .bodyMSB, symbol: true, fillsWidth: false)
                        .lineLimit(1).minimumScaleFactor(0.5)
                } else {
                    BodyMSBText("—")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Rectangle()
                .fill(Color.white16)
                .frame(width: 1, height: 50)
            SubscriptionMetric(title: t("subscriptions__active"), icon: "arrows-clockwise") {
                BodyMSBText("\(active.count)")
            }
            .fixedSize(horizontal: true, vertical: false)
            Rectangle()
                .fill(Color.white16)
                .frame(width: 1, height: 50)
            SubscriptionMetric(title: t("subscriptions__created"), icon: "asterisk") {
                BodyMSBText("\(created.count)")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private func section(_ title: String, subscriptions: [PaykitSubscription]) -> some View {
        if !subscriptions.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                CaptionMText(title.localizedUppercase, textColor: .white64)
                ForEach(subscriptions) { subscription in
                    Button {
                        if subscription.isPayer && subscription.isProposalVisible(at: now) {
                            paymentRequests.requestSubscriptionPresentation(subscription)
                            sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .review(subscription)))
                        } else {
                            navigation.navigate(.subscriptionDetail(subscription.id))
                        }
                    } label: {
                        SubscriptionRow(subscription: subscription, now: now)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

func subscriptionPayments(subscription: PaykitSubscription, history: [PaykitPaymentRequest]) -> [PaykitPaymentRequest] {
    subscription.isCreatedByUser
        ? subscription.receivedPaymentRequests()
        : history.filter { $0.belongs(to: subscription) && $0.lifecycleState == .proofSubmitted }
}

func subscriptionMonthlyCostSats(amounts: [PaykitAmount], rate: PaykitExchangeRate?, now: Date = Date()) -> Int? {
    var total = 0
    for amount in amounts {
        let sats: Int? = switch amount.asset {
        case _ where amount.atomic == 0: 0
        case .btc: Int(exactly: amount.atomic)
        case .usd, .usdt: usdtDisplaySats(amount: amount.value, rate: rate, now: now)
        }
        guard let sats else { return nil }
        let addition = total.addingReportingOverflow(sats)
        guard !addition.overflow else { return nil }
        total = addition.partialValue
    }
    return total
}

func subscriptionMonthlyCosts(subscriptions: [PaykitSubscription], now: Date) -> [PaykitAmount] {
    let annualPeriods: (PaykitSubscriptionRecurrence.Unit) -> Decimal = { unit in
        switch unit {
        case .minute: 525_600
        case .hour: 8760
        case .day: 365
        case .week: 52
        case .month: 12
        case .year: 1
        }
    }
    let active = subscriptions.filter { $0.isPayer && $0.runsUntilPaidThrough(at: now) }
    let assets = Set(active.map(\.amount.asset))
    return (assets.isEmpty ? [.btc] : PaykitAsset.allCases.filter { assets.contains($0) }).map { asset in
        var total: UInt64 = 0
        for subscription in active where subscription.amount.asset == asset {
            var monthlyCost = Decimal(subscription.amount.atomic) * annualPeriods(subscription.recurrence.unit)
                / Decimal(subscription.recurrence.every) / 12
            var rounded = Decimal()
            NSDecimalRound(&rounded, &monthlyCost, 0, .plain)
            let amount = rounded > Decimal(UInt64.max) ? UInt64.max : NSDecimalNumber(decimal: rounded).uint64Value
            let addition = total.addingReportingOverflow(amount)
            total = addition.overflow ? .max : addition.partialValue
        }
        return PaykitAmount(asset: asset, atomic: total)
    }
}

/// When a subscription stopped running. A canceled one ends with its last paid period; an open-ended
/// one has no end date of its own, so the last period it was paid for is when it lapsed.
func subscriptionEndDate(subscription: PaykitSubscription) -> Date? {
    subscription.canceledPaidThrough ?? subscription.recurrence.endsAt ?? subscription.paidPeriods.map(\.endsAt).max()
}

/// The ACTIVE, EXPIRED and CREATED sections: a canceled subscription stays under ACTIVE, or under CREATED
/// when the user created it, until it is paid through.
func subscriptionSections(
    subscriptions: [PaykitSubscription],
    now: Date
) -> (active: [PaykitSubscription], expired: [PaykitSubscription], created: [PaykitSubscription]) {
    (
        active: subscriptions.filter { $0.isPayer && $0.runsUntilPaidThrough(at: now) },
        expired: subscriptions.filter { $0.isExpiredVisible(at: now) && $0.isLapsed(at: now) },
        created: subscriptions.filter { $0.isCreatedVisible(at: now) }
    )
}

func subscriptionNextTransitionDate(
    subscriptions: [PaykitSubscription],
    now: Date
) -> Date? {
    let activeSubscriptions = subscriptions.filter { $0.isActive(at: now) }
    var dates = subscriptions.flatMap {
        [$0.recurrence.startsAt, $0.proposalExpiresAt, $0.recurrence.endsAt].compactMap { $0 }
    }
    dates += activeSubscriptions.compactMap { $0.recurrence.nextPeriod(after: now)?.startsAt }
    dates += subscriptions.compactMap { $0.canceledPaidThroughDate(at: now) }
    return dates.filter { $0 > now }.min()
}

private struct SubscriptionMetric<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(title.localizedUppercase, textColor: .white64)
            HStack(spacing: 8) {
                Image(icon)
                    .resizable()
                    .foregroundColor(.purpleAccent)
                    .frame(width: 24, height: 24)
                content()
            }
        }
    }
}

struct SubscriptionRow: View {
    let subscription: PaykitSubscription
    let now: Date
    var subtitle: String?

    var body: some View {
        HStack(spacing: 16) {
            SubscriptionAvatar(subscription: subscription, size: 40)

            VStack(alignment: .leading, spacing: 0) {
                BodyMSBText(subscription.note ?? t("subscriptions__subscription"))
                    .lineLimit(1)
                CaptionBText(subtitle ?? subscription.rowSubtitle(at: now), textColor: .white64)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            PaykitAmountText(amount: subscription.amount)
        }
        .padding(16)
        .background(Color.gray6)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .opacity(subscription.isLapsed(at: now) ? 0.5 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("SubscriptionRow-\(subscription.paymentRequestId)")
    }
}

struct SubscriptionAvatar: View {
    @EnvironmentObject private var contactsManager: ContactsManager

    let subscription: PaykitSubscription
    let size: CGFloat

    private var contact: PubkyContact? {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, subscription.counterparty) }
    }

    var body: some View {
        if let iconURI = subscription.metadata.iconURI {
            PubkyImage(uri: iconURI, size: size, cornerRadius: size / 5)
        } else if subscription.isCreatedByUser {
            SubscriptionDefaultIcon(size: size)
        } else if let contact {
            PubkyContactAvatar(contact: contact, size: size, cornerRadius: size / 5)
        } else {
            ContactAvatarLetter(source: subscription.counterparty, size: size, cornerRadius: size / 5)
        }
    }
}

struct SubscriptionDefaultIcon: View {
    let size: CGFloat

    var body: some View {
        Image("subscription-default-icon")
            .resizable()
            .scaledToFit()
            .padding(size / 8)
            .frame(width: size, height: size)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: size / 5))
    }
}

struct SubscriptionDetailView: View {
    @EnvironmentObject private var sheets: SheetViewModel
    @Environment(PaykitPaymentRequestManager.self) private var paymentRequests

    let id: PaykitSubscription.ID
    @State private var now = SubscriptionClock.subscriptionNow()

    private var subscription: PaykitSubscription? {
        paymentRequests.subscriptions.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: subscription?.note ?? t("subscriptions__subscription"))

            if let subscription {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 32) {
                        VStack(alignment: .leading, spacing: 16) {
                            CaptionMText(subscription.recurrence.cadenceLabel.localizedUppercase, textColor: .white64)
                            HStack(spacing: 16) {
                                PaykitAmountText(amount: subscription.amount, size: .display)
                                Spacer()
                                SubscriptionAvatar(subscription: subscription, size: 48)
                            }
                        }

                        details(subscription)
                        payments(subscription)
                    }
                    .padding(.top, 24)
                    .padding(.bottom, 120)
                    .opacity(subscription.isLapsed(at: now) ? 0.5 : 1)
                }

                footer(subscription)
            } else {
                Spacer()
                BodyMText(t("subscriptions__unavailable"), textColor: .white64)
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .background(Color.black)
        .navigationBarHidden(true)
        .task(id: nextTransitionDate) {
            guard let nextTransitionDate else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, nextTransitionDate.timeIntervalSince(now))))
            } catch {
                return
            }
            now = SubscriptionClock.subscriptionNow()
        }
    }

    private func details(_ subscription: PaykitSubscription) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
            LabeledDetailCell(
                title: t("subscriptions__subscription"),
                value: subscription.note ?? t("subscriptions__subscription"),
                icon: "cube"
            )
            LabeledDetailCell(title: t("subscriptions__frequency"), value: subscription.recurrence.frequencyValue, icon: "arrows-clockwise")
            LabeledDetailCell(
                title: t("subscriptions__status"),
                value: subscription.statusLabel(at: now),
                icon: "check-mark"
            )
            if subscription.showsTiming(at: now) {
                LabeledDetailCell(
                    title: subscription.timingTitle(at: now),
                    value: renewalText(subscription),
                    icon: "calendar"
                )
            }
            if subscription.isCreatedByUser {
                LabeledDetailCell(
                    title: t("subscriptions__subscribers"),
                    value: subscription.wasAccepted ? "1" : "0",
                    icon: "users"
                )
                LabeledDetailCell(
                    title: t("subscriptions__payments"),
                    value: "\(subscription.paidPeriods.count)",
                    icon: "coins"
                )
            }
        }
    }

    @ViewBuilder
    private func footer(_ subscription: PaykitSubscription) -> some View {
        let hasMoreInfo = subscription.metadata.description != nil || !subscription.metadata.benefits.isEmpty
        let canCancel = subscription.canCancel(at: now) && subscription.recurrence.endsAt == nil
        if hasMoreInfo || canCancel {
            HStack(spacing: 16) {
                if hasMoreInfo && !subscription.isCreatedByUser {
                    CustomButton(title: t("subscriptions__more_info"), variant: .secondary) {
                        sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .details(subscription)))
                    }
                }
                if canCancel {
                    CustomButton(
                        title: subscription.isCreatedByUser ? t("common__delete") : t("subscriptions__cancel"),
                        icon: Image(subscription.isCreatedByUser ? "trash" : "x-mark").resizable().frame(width: 16, height: 16)
                    ) {
                        sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .cancel(subscription)))
                    }
                }
            }
            .padding(.bottom, 16)
        }
    }

    @ViewBuilder
    private func payments(_ subscription: PaykitSubscription) -> some View {
        let payments = subscriptionPayments(subscription: subscription, history: paymentRequests.historyRequests)
        if !payments.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                CaptionMText(t("subscriptions__payments").localizedUppercase, textColor: .white64)
                ForEach(payments) { payment in
                    PaymentRequestCard(
                        request: payment,
                        titleOverride: subscription.note ?? t("subscriptions__subscription"),
                        subtitleOverride: payment.createdAt.map(Self.dateFormatter.string),
                        isHighlighted: false,
                        paymentDirection: payment.direction
                    )
                }
            }
        }
    }

    private func renewalText(_ subscription: PaykitSubscription) -> String {
        guard subscription.isActive(at: now) else {
            return subscriptionEndDate(subscription: subscription).map(Self.dateFormatter.string) ?? t("subscriptions__expired")
        }
        let date = subscription.recurrence.endsAt ?? subscription.recurrence.nextPeriod(after: now)?.startsAt
        return date.map(Self.dateFormatter.string) ?? t("subscriptions__ongoing")
    }

    private var nextTransitionDate: Date? {
        guard let subscription else { return nil }
        return [
            subscription.recurrence.startsAt,
            subscription.recurrence.endsAt,
            subscription.isActive(at: now) ? subscription.recurrence.nextPeriod(after: now)?.startsAt : nil,
            subscription.canceledPaidThroughDate(at: now),
        ]
        .compactMap { $0 }
        .filter { $0 > now }
        .min()
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("MMMMd")
        return formatter
    }()
}

struct SubscriptionSheet: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager
    @EnvironmentObject private var sheets: SheetViewModel
    @Environment(PaykitPaymentRequestManager.self) private var paymentRequests
    @Environment(HwWalletManager.self) private var hwWalletManager

    let config: SubscriptionSheetItem

    @State private var route: SubscriptionSheetItem.Route
    @State private var previousRoute: SubscriptionSheetItem.Route?
    @State private var now = SubscriptionClock.subscriptionNow()
    @State private var isAccepting = false
    @State private var isSendConfirmLocked = false
    @State private var creationDraft = PaykitSubscriptionDraft.empty
    @State private var selectedCreationTarget: PaykitPaymentRequestTarget?

    init(config: SubscriptionSheetItem) {
        self.config = config
        _route = State(initialValue: config.route)
        _previousRoute = State(initialValue: nil)
    }

    var body: some View {
        Sheet(id: .subscription, data: config) {
            switch route {
            case .create:
                CreateSubscriptionView(
                    draft: $creationDraft,
                    onEditAmount: { route = .createAmount },
                    onChooseRecipient: { route = .createRecipient }
                )
            case .createAmount:
                SubscriptionAmountView(
                    initialAmount: creationDraft.amount,
                    onBack: { route = .create },
                    onContinue: {
                        if creationDraft.amount.asset != $0.asset {
                            creationDraft.acceptedPaymentEndpointIdentifiers = nil
                        }
                        creationDraft.amount = $0
                        route = .create
                    }
                )
            case .createRecipient:
                SubscriptionRecipientView(
                    draft: $creationDraft,
                    selectedTarget: $selectedCreationTarget,
                    onBack: { route = .create },
                    onSent: { route = .proposalSent($0) }
                )
            case let .proposalSent(subscription):
                SubscriptionProposalSentView(subscription: subscription)
            case let .review(subscription):
                review(subscription)
            case .success:
                success()
            case let .details(subscription):
                moreInfo(subscription)
            case let .cancel(subscription):
                cancel(subscription)
            case let .payment(sendRoute):
                SendSheet(
                    config: SendSheetItem(presentationID: sheets.activeSheetConfiguration?.presentationID, initialRoute: sendRoute),
                    isEmbedded: true,
                    onConfirmLockChange: { isSendConfirmLocked = $0 }
                )
            case .allowanceContact:
                AllowanceContactView { route = .allowanceSet($0) }
            case let .allowanceSet(contact):
                SetAllowanceView(
                    contact: contact,
                    onBack: { route = .allowanceContact },
                    onSaved: { sheets.hideSheet(reason: "Allowance proposed") }
                )
            case let .allowanceReview(entry):
                AllowanceReviewView(entry: entry)
            case let .allowanceDetail(entry):
                AllowanceDetailView(entry: entry)
            }
        }
        .task {
            if case let .review(subscription) = route {
                now = SubscriptionClock.subscriptionNow()
                paymentRequests.markSubscriptionProposalPresented(subscription)
            }
            switch route {
            case .create, .createRecipient:
                await paymentRequests.refreshEligibleTargets(contactsManager: contactsManager,
                                                             profilePublicKey: pubkyProfile.publicKey,
                                                             isProfileSignInPending: pubkyProfile.isProfileSignInPending)
            default:
                break
            }
        }
        .onChange(of: route) { _, route in
            guard case let .review(subscription) = route else { return }
            now = SubscriptionClock.subscriptionNow()
            paymentRequests.markSubscriptionProposalPresented(subscription)
        }
        .onChange(of: paymentRequests.subscriptions) {
            guard !isAccepting,
                  !paymentRequests.isProcessingSubscription,
                  case let .review(subscription) = route,
                  !paymentRequests.subscriptions.contains(where: {
                      $0.id == subscription.id && $0.isProposalVisible(at: SubscriptionClock.subscriptionNow())
                  })
            else { return }
            sheets.hideSheetIfActive(.subscription, reason: "Subscription proposal is no longer available")
        }
        .task(id: reviewTransitionDate) {
            guard let reviewTransitionDate else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, reviewTransitionDate.timeIntervalSince(SubscriptionClock.subscriptionNow()))))
            } catch {
                return
            }
            now = SubscriptionClock.subscriptionNow()
        }
        .interactiveDismissDisabled(isAccepting || paymentRequests.isCreatingRequest || isSendConfirmLocked)
    }

    private func review(_ subscription: PaykitSubscription) -> some View {
        SubscriptionReviewContent(
            subscription: subscription,
            now: now,
            isLoading: isAccepting || paymentRequests.isProcessingSubscription,
            onDetails: {
                guard !isAccepting else { return }
                previousRoute = route
                route = .details(subscription)
            },
            onSubscribe: {
                do {
                    try await accept(subscription)
                } catch {
                    app.toast(error)
                    throw error
                }
            }
        )
    }

    private func success() -> some View {
        SubscriptionSuccessView {
            sheets.hideSheet(reason: "Subscription success closed")
        }
    }

    @MainActor
    private func accept(_ subscription: PaykitSubscription) async throws {
        guard !isAccepting else { throw PaykitPaymentRequestError.operationInProgress }
        isAccepting = true
        defer { isAccepting = false }

        let dueRequest = try await paymentRequests.accept(subscription)
        PushNotificationManager.shared.requestPermissionIfUndecided()
        guard let dueRequest else {
            guard paymentRequests.subscriptions.contains(where: {
                $0.id == subscription.id && $0.lifecycleState == .activeRecurring
            }) else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
            route = .success
            return
        }

        guard sheets.activeSheetConfiguration?.id == .subscription else { return }

        let resolution: PublicPaykitPaymentLaunchResult
        do {
            resolution = try await PrivatePaykitService.shared.beginPaymentRequestWaitingForUpdatedList(dueRequest)
        } catch {
            try showInitialPaymentFailure(dueRequest, error: error)
            return
        }
        guard case let .opened(paymentTarget, privatePaymentContext, endpoints) = resolution else {
            try showInitialPaymentFailure(dueRequest, error: PaykitPaymentRequestError.requestUnavailable)
            return
        }
        guard sheets.activeSheetConfiguration?.id == .subscription else { return }

        let context = ContactPaymentContext(
            publicKey: dueRequest.counterparty,
            privatePaymentContext: privatePaymentContext,
            incomingPaymentRequest: dueRequest,
            isInitialSubscriptionPayment: true, endpoints: endpoints
        )
        guard app.claimContactPaymentContext(context) else {
            throw PaykitPaymentRequestError.operationInProgress
        }

        do {
            try await app.handleScannedData(
                paymentTarget,
                claimedContactPaymentContext: context,
                alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats
            )
        } catch {
            guard sheets.activeSheetConfiguration?.id == .subscription,
                  app.ownsContactPaymentContext(context)
            else {
                if app.ownsContactPaymentContext(context) {
                    app.resetSendState()
                }
                return
            }
            try showInitialPaymentFailure(dueRequest, error: error, context: context)
            return
        }
        guard sheets.activeSheetConfiguration?.id == .subscription,
              app.ownsContactPaymentContext(context)
        else {
            if app.ownsContactPaymentContext(context) {
                app.resetSendState()
            }
            return
        }
        guard app.hasSendPaymentTarget else {
            try showInitialPaymentFailure(
                dueRequest,
                error: PaykitPaymentRequestError.requestUnavailable,
                context: context
            )
            return
        }

        if app.paykitUsesUsdt, let terms = context.initialUsdtSubscriptionPayment(),
           let recipient = context.endpoints.first?.value
        {
            app.paykitPaymentTerms = terms
            app.paykitReviewedAmount = terms.amount
            route = .payment(.usdt(recipient: recipient, amount: terms.amount.value))
        } else {
            let sendRoute: SendRoute = context.requiresAssetSelection ? .amount : app.lnurlPayData == nil ? .confirm : .lnurlPayConfirm
            route = .payment(sendRoute)
        }
    }

    @MainActor
    private func showInitialPaymentFailure(
        _ request: PaykitPaymentRequest,
        error: Error,
        context existingContext: ContactPaymentContext? = nil
    ) throws {
        guard sheets.activeSheetConfiguration?.id == .subscription else { return }
        let context = existingContext ?? ContactPaymentContext(
            publicKey: request.counterparty,
            incomingPaymentRequest: request,
            isInitialSubscriptionPayment: true
        )
        guard app.ownsContactPaymentContext(context) || app.claimContactPaymentContext(context) else {
            throw PaykitPaymentRequestError.operationInProgress
        }
        let failure = SendFailureContext(
            error: error,
            retryRoute: .confirm,
            contactPaymentContext: context
        )
        route = .payment(.failure(failure))
    }

    private var reviewTransitionDate: Date? {
        guard case let .review(subscription) = route else { return nil }
        return [
            subscription.recurrence.startsAt,
            subscription.proposalExpiresAt,
            subscription.recurrence.endsAt,
            subscription.paymentDueOnAcceptance(at: now, acceptedAt: Date())?.billingPeriod?.endsAt,
        ]
        .compactMap { $0 }
        .filter { $0 > now }
        .min()
    }

    private func moreInfo(_ subscription: PaykitSubscription) -> some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("subscriptions__details"), showBackButton: true) {
                closeDetails()
            }
            SubscriptionProviderCard(subscription: subscription)
                .padding(.bottom, 24)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    if let description = subscription.metadata.description {
                        BodySSBText(description)
                    }
                    ForEach(subscription.metadata.benefits.indices, id: \.self) { index in
                        HStack(alignment: .top, spacing: 12) {
                            BodySSBText("•")
                            BodySSBText(subscription.metadata.benefits[index])
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            CustomButton(title: t("common__ok")) {
                closeDetails()
            }
        }
        .padding(.horizontal, 16)
    }

    private func closeDetails() {
        if let previousRoute {
            route = previousRoute
            self.previousRoute = nil
        } else {
            sheets.hideSheet(reason: "Subscription details closed")
        }
    }

    private func cancel(_ subscription: PaykitSubscription) -> some View {
        VStack(spacing: 0) {
            SheetHeader(
                title: subscription.isCreatedByUser
                    ? t("subscriptions__delete_subscription")
                    : t("subscriptions__cancel_subscription")
            )
            SubscriptionAmountHeader(subscription: subscription)
            SubscriptionProviderCard(subscription: subscription, subtitle: subscription.rowSubtitle(at: now)) {
                previousRoute = route
                route = .details(subscription)
            }

            Spacer()
            Image(subscription.isCreatedByUser ? "subscription-trash" : "cross")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 256, height: 256)
                .accessibilityHidden(true)
            Spacer()

            SwipeButton(
                title: subscription.isCreatedByUser
                    ? t("subscriptions__swipe_to_delete")
                    : t("subscriptions__swipe_to_cancel"),
                accentColor: .brandAccent,
                isLoading: paymentRequests.isProcessingSubscription
            ) {
                do {
                    try await paymentRequests.cancel(subscription)
                    sheets.hideSheet(reason: "Subscription canceled")
                } catch {
                    app.toast(error)
                    throw error
                }
            }
        }
        .padding(.horizontal, 16)
    }
}

struct SubscriptionSuccessView: View {
    private let paymentProofKind: PaykitPaymentProofKind?
    let onClose: () -> Void

    init(paymentProofKind: PaykitPaymentProofKind? = nil, onClose: @escaping () -> Void) {
        self.paymentProofKind = paymentProofKind
        self.onClose = onClose
    }

    private var confettiAnimation: LottieAnimation? {
        let animationName = paymentProofKind == .onchain ? "confetti-orange" : "confetti-purple"
        guard let url = Bundle.main.url(forResource: animationName, withExtension: "json") else { return nil }
        return LottieAnimation.filepath(url.path)
    }

    var body: some View {
        ZStack {
            if paymentProofKind == .usdt {
                PaymentCelebration(isOnchain: true, isReceived: false, confettiColor: .usdtAccent, isUsdt: true)
            } else if let animation = confettiAnimation {
                LottieView(animation: animation)
                    .playing(loopMode: .loop)
                    .scaleEffect(1.9)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            }

            VStack(spacing: 0) {
                SheetHeader(title: t("subscriptions__subscribed"))
                Spacer()
                Image("check")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 256, height: 256)
                    .accessibilityHidden(true)
                Spacer()
                CustomButton(title: t("common__close"), action: onClose)
            }
            .padding(.horizontal, 16)
        }
    }
}

struct SubscriptionReviewContent: View {
    /// Figma draws the review clock at 288pt inside its 256pt slot, rotated 15 degrees and shifted 7pt left.
    private static let clockScale: CGFloat = 288.0 / 256.0
    private static let clockRotation = Angle.degrees(15)
    private static let clockOffsetX: CGFloat = -7

    let subscription: PaykitSubscription
    var now = SubscriptionClock.subscriptionNow()
    var isLoading = false
    /// Shows the swipe as already completed, for the first payment that follows acceptance.
    var isPaying = false
    var onDetails: () -> Void = {}
    var onSubscribe: () async throws -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("subscriptions__review_and_subscribe"))
            SubscriptionAmountHeader(subscription: subscription)
            SubscriptionPaymentMethods(title: t("subscriptions__payment_methods"), endpoints: subscription.acceptedPaymentEndpointIdentifiers)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 24)
            SubscriptionProviderCard(subscription: subscription, action: onDetails)
                .allowsHitTesting(!isLoading && !isPaying)

            if !subscription.recurrence.unit.isSupported {
                BodyMText(t("subscriptions__unsupported_description"), textColor: .white64)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 16)
            } else if subscription.acceptedPaymentEndpointIdentifiers.isEmpty {
                BodyMText(t("subscriptions__unsupported_payment_description"), textColor: .white64)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 16)
            }

            Spacer()
            Image("subscription-clock")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 256, height: 256)
                .scaleEffect(Self.clockScale)
                .rotationEffect(Self.clockRotation)
                .offset(x: Self.clockOffsetX)
                .accessibilityHidden(true)
            Spacer()

            if isLoading || isPaying || subscription.isProposalActionable(at: now) {
                SwipeButton(
                    title: t("subscriptions__swipe_to_subscribe"),
                    accentColor: subscription.acceptedPaymentEndpointIdentifiers == [PublicPaykitService.MethodId.usdtArbitrum.rawValue]
                        ? .usdtAccent : .brandAccent,
                    isLoading: isLoading || isPaying,
                    isSubmitted: isPaying,
                    onComplete: onSubscribe
                )
            }
        }
        .padding(.horizontal, 16)
    }
}

private struct SubscriptionAmountHeader: View {
    let subscription: PaykitSubscription

    var body: some View {
        PaykitAmountText(amount: subscription.amount, size: .display)
            .padding(.bottom, 20)
    }
}

private struct SubscriptionProviderCard: View {
    let subscription: PaykitSubscription
    var subtitle: String?
    var action: (() -> Void)?

    var body: some View {
        if let action {
            Button(action: action) {
                content(showsChevron: true)
            }
            .buttonStyle(.plain)
        } else {
            content(showsChevron: false)
        }
    }

    private func content(showsChevron: Bool) -> some View {
        HStack(spacing: 16) {
            SubscriptionAvatar(subscription: subscription, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                BodyMSBText(subscription.note ?? t("subscriptions__subscription"))
                    .lineLimit(1)
                CaptionText(subtitle ?? subscription.recurrence.subscriptionFrequencyLabel, textColor: .white64)
                    .lineLimit(1)
            }
            Spacer()
            if showsChevron {
                Image("chevron")
                    .resizable()
                    .foregroundColor(.white64)
                    .frame(width: 24, height: 24)
            }
        }
        .padding(showsChevron ? 16 : 0)
        .background(showsChevron ? Color.gray6 : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: showsChevron ? 16 : 0))
    }
}

extension PaykitSubscriptionRecurrence {
    var cadenceLabel: String {
        let singular = every == 1
        switch unit {
        case .day:
            return singular ? t("subscriptions__per_day") : t("subscriptions__every_days", variables: ["count": "\(every)"])
        case .week:
            return singular ? t("subscriptions__per_week") : t("subscriptions__every_weeks", variables: ["count": "\(every)"])
        case .month:
            return singular ? t("subscriptions__per_month") : t("subscriptions__every_months", variables: ["count": "\(every)"])
        case .year:
            return singular ? t("subscriptions__per_year") : t("subscriptions__every_years", variables: ["count": "\(every)"])
        case .minute, .hour:
            return t("subscriptions__unsupported_frequency")
        }
    }

    var frequencyValue: String {
        guard every == 1 else { return cadenceLabel }
        switch unit {
        case .day:
            return t("subscriptions__daily")
        case .week:
            return t("subscriptions__weekly")
        case .month:
            return t("subscriptions__monthly")
        case .year:
            return t("subscriptions__yearly")
        case .minute, .hour:
            return t("subscriptions__unsupported_frequency")
        }
    }

    var subscriptionFrequencyLabel: String {
        guard every == 1 else { return cadenceLabel }
        switch unit {
        case .day:
            return t("subscriptions__daily_subscription")
        case .week:
            return t("subscriptions__weekly_subscription")
        case .month:
            return t("subscriptions__monthly_subscription")
        case .year:
            return t("subscriptions__yearly_subscription")
        case .minute, .hour:
            return t("subscriptions__unsupported_frequency")
        }
    }
}

extension PaykitSubscription {
    func statusLabel(at now: Date) -> String {
        if isProposalVisible(at: now) {
            return t("subscriptions__pending")
        }
        return runsUntilPaidThrough(at: now) ? t("subscriptions__active") : t("subscriptions__expired")
    }

    /// A canceled subscription that still runs "Expires" on its paid-through date, like one with an end date.
    func timingTitle(at now: Date) -> String {
        if isActive(at: now) && recurrence.endsAt == nil {
            return t("subscriptions__renews")
        }
        return runsUntilPaidThrough(at: now) ? t("subscriptions__expires") : t("subscriptions__expired")
    }

    func rowSubtitle(at now: Date) -> String {
        if isCreatedByUser {
            if isProposalVisible(at: now) {
                return deliveryStatus == .sent
                    ? t("subscriptions__proposal_sent_status")
                    : t("subscriptions__proposal_queued_status")
            }
            if isActive(at: now) {
                let key = paidPeriods.count == 1
                    ? "subscriptions__created_summary_single_payment"
                    : "subscriptions__created_summary"
                return t(key, variables: ["count": "\(paidPeriods.count)"])
            }
        }
        if isProposalVisible(at: now) || !recurrence.unit.isSupported {
            return recurrence.subscriptionFrequencyLabel
        }
        if let paidThrough = canceledPaidThroughDate(at: now) {
            let date = paidThrough.formatted(.dateTime.month(.wide).day())
            return t("subscriptions__expires_date", variables: ["date": date])
        }
        if isExpired(at: now) {
            guard let endsAt = recurrence.endsAt else { return t("subscriptions__expired") }
            let end = canceledPaidThrough ?? endsAt
            return t("subscriptions__expires_date", variables: ["date": end.formatted(.dateTime.month(.wide).day())])
        }
        if let endsAt = recurrence.endsAt {
            return t("subscriptions__expires_date", variables: ["date": endsAt.formatted(.dateTime.month(.wide).day())])
        }
        guard let renewal = recurrence.nextPeriod(after: now)?.startsAt else {
            return recurrence.subscriptionFrequencyLabel
        }
        return t("subscriptions__renews_date", variables: ["date": renewal.formatted(.dateTime.month(.wide).day())])
    }
}
