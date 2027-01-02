import Combine
import Lottie
import Paykit
import SwiftUI

struct SubscriptionSheetItem: SheetItem {
    enum Route: Hashable {
        case create
        case createAmount
        case createRecipient
        case proposalSent(PaykitSubscription)
        case review(PaykitSubscription)
        case success(PaykitSubscription)
        case details(PaykitSubscription)
        case cancel(PaykitSubscription)
        case allowanceContact
        case allowanceSet(PubkyContact)
        case allowanceReview(PaykitAllowance)
        case allowanceDetail(PaykitAllowance)
    }

    let route: Route
    /// The records of the Allowances listed behind the sheet as it opens, for a new one.
    var seenAllowances: [Data] = []
    let id: SheetID = .subscription
    let size: SheetSize = .large
    var presentationID = UUID()
}

/// The identity's recurring requests, both ways, read through `PaykitWalletRequests`.
@Observable @MainActor
final class SubscriptionsModel {
    private(set) var subscriptions: [PaykitSubscription] = []
    /// Whether an empty list means that there is nothing. Until then, also while the wallet opens, the screens load.
    var hasLoaded: Bool {
        listRead != .unread && !walletStarts.isOpening
    }

    /// Whether something may be missing from the list: no wallet was open to read it from, or the open one can't list it yet.
    var isIncomplete: Bool {
        listRead != .read
    }

    /// Whether the list is empty because no wallet was open to read it from.
    var lacksWallet: Bool {
        listRead == .noWallet
    }

    private var listRead = PaykitListRead.unread

    let underWay: PaykitActionsUnderWay
    private let host: PaykitRequestsHost
    private let retryDelay: TimeInterval
    private let walletStarts: PaykitWalletStarts
    private let now: () -> Date
    /// The latest load; an older one that ends later keeps its result to itself.
    private var loads = 0
    @ObservationIgnored private var nextLoad: Task<Void, Never>?
    /// Whose subscriptions the list has.
    @ObservationIgnored private var listedIdentity: Data?

    init(
        host: PaykitRequestsHost = PaykitWalletRequests.shared, retryDelay: TimeInterval = 30, underWay: PaykitActionsUnderWay? = nil,
        walletStarts: PaykitWalletStarts? = nil, now: @escaping () -> Date = { Date() }
    ) {
        self.host = host
        self.retryDelay = retryDelay
        self.now = now
        self.underWay = underWay ?? .shared
        self.walletStarts = walletStarts ?? .shared
    }

    /// The list to show: what the app read `before`, until this model's own is there. Paykit answers one call after the other, so a
    /// load can take as long as a call that waits for its server.
    func shown(before: [PaykitSubscription]) -> [PaykitSubscription] {
        listRead == .unread && subscriptions.isEmpty ? before : subscriptions
    }

    func load() async {
        loads += 1
        let load = loads
        let started = now()
        listRead.loadStarts()
        if let identity = host.identity {
            if let listedIdentity, listedIdentity != identity {
                // None of what was read for one shows for the next.
                (subscriptions, listRead) = ([], .unread)
            }
            listedIdentity = identity
        }
        var listRead = PaykitListRead.read
        var isRepeated = false
        do {
            let list = try await host.shownSubscriptions()
            guard load == loads else { return }
            subscriptions = list.entries
            if let refusal = list.refusal {
                throw refusal
            }
        } catch PaykitRequestsError.walletUnavailable where host.isWalletAway, WalletError.Closed where host.isWalletAway {
            // The app was in the background: what was read last stays until the wallet is open again, which loads anew.
            return
        } catch PaykitRequestsError.walletUnavailable, WalletError.Closed {
            guard load == loads else { return }
            subscriptions = []
            listRead = .noWallet
        } catch {
            // A cancelled or superseded load reports nothing and leaves the screen to the load that replaced it.
            guard load == loads, !Task.isCancelled, !(error is CancellationError) else { return }
            Logger.warn("Subscriptions not loaded: \(PaykitWalletService.describe(error))", context: "SubscriptionsModel")
            listRead = self.listRead.after(error)
            isRepeated = PaykitListRead.isRepeated(after: error)
        }
        guard load == loads else { return }
        self.listRead = listRead
        nextLoad?.cancel()
        // A proposal expires only by a read since its deadline.
        let date = now()
        let readAt = started.readTime(endedAt: date)
        let deadline = subscriptions.filter(\.isProposal).compactMap(\.proposalExpiresAt).filter { $0 > readAt }.min()
        let delays = [isRepeated ? retryDelay : nil, deadline.map { max(0, $0.timeIntervalSince(date)) }]
        nextLoad = delays.compactMap(\.self).min().map { delay in
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                await self?.load()
            }
        }
    }

    /// `opened`, or as listed once the list calls its proposal expired, which Paykit doesn't accept any more.
    func reviewed(_ opened: PaykitSubscription) -> PaykitSubscription {
        subscriptions.first { $0.id == opened.id && $0.lifecycleState == .proposalExpired } ?? opened
    }

    /// Accepts a proposal, which pays nothing, and gives the payment due at once, if any. Throws unless the subscription
    /// runs then or Paykit kept the acceptance, which `onKept` hears before anything else. It approves a payment of the amount its
    /// review showed, and no other.
    func accept(
        _ proposal: PaykitSubscription, onKept: () -> Void = {}
    ) async throws -> PaykitSubscriptionAcceptance<PaykitFirstPayment> {
        guard case let .incoming(request) = proposal.id else { throw PaykitRequestsError.unknownRequest }
        return try await underWay.run(.accept, on: .subscription(proposal.id)) {
            let acceptance = try await acceptNow(proposal, request: request)
            if case .kept = acceptance {
                onKept()
            }
            return acceptance
        } isListed: { acceptance in
            guard case .sent = acceptance else { return false }
            return true
        }
    }

    private func acceptNow(
        _ proposal: PaykitSubscription, request: RequestId
    ) async throws -> PaykitSubscriptionAcceptance<PaykitFirstPayment> {
        guard case let .sent(approved) = try await host.acceptSubscription(request, isHoldShown: proposal.isHeld) else { return .kept }
        // The lists can wait for the wallet, which may be busy for long.
        underWay.wasConfirmed(.subscription(proposal.id))
        let accepted = try await host.incomingSubscriptions()
        underWay.finishedStep(on: .subscription(proposal.id))
        guard accepted.contains(where: { $0.id == proposal.id && $0.lifecycleState == .activeRecurring && !$0.isUnavailable }) else {
            throw PaykitRequestsError.requestUnavailable
        }
        guard let due = try? await host.incomingRequests().first(where: { $0.requestId == request && $0.isPayable }) else { return .sent(nil) }
        // USDT goes out with the swipe that subscribes only when the subscription's terms settle it in USDT alone.
        let isApproved = approved.map { approved in
            approved.period == due.period && !approved.destinations.isEmpty
                && approved.destinations.allSatisfy { $0.costs(proposal.price) && ($0.kind != .usdt || proposal.isSettledInUsdt) }
        }
        return .sent(PaykitFirstPayment(subscription: proposal, request: due, destinations: isApproved == true ? approved?.destinations : nil))
    }

    /// Whether the subscription the user pays has ended: past its own end date, or shown by the list, as read now, as canceled,
    /// listed as ended or past its end date. A list that lacks it or can't be read says nothing about it.
    func hasEnded(_ subscription: PaykitSubscription) async -> Bool {
        let isPast = { (end: Date?) in end.map { $0 <= self.now() } ?? false }
        if isPast(subscription.recurrence.endDate) {
            return true
        }
        let listed = try? await host.shownIncomingSubscriptions().entries.first(where: { $0.id == subscription.id })
        let isListedAsEnded = listed.map { $0.lifecycleState == .canceled || $0.isListedEnded || isPast($0.recurrence.endDate) }
        // The end date can have passed while the list was read.
        return isListedAsEnded == true || isPast(subscription.recurrence.endDate)
    }

    /// Whether the sheet goes on to call `subscription` subscribed. `isOpen` is asked after the list was read, as the user can have
    /// closed the sheet meanwhile.
    func showsSubscribed(_ subscription: PaykitSubscription, isOpen: () -> Bool) async -> Bool {
        let hasEnded = await hasEnded(subscription)
        return !hasEnded && isOpen()
    }

    /// Ends a subscription the user pays, or deletes one the user created. The other side is told and no later period is due.
    /// The list shows it as ended from then on, also while Paykit keeps that, which `onKept` hears as for `accept`.
    func cancel(_ subscription: PaykitSubscription, onKept: () -> Void = {}) async throws {
        try await underWay.run(.end, on: .subscription(subscription.id)) {
            let isKept = switch subscription.id {
            case let .incoming(request): try await host.endSubscription(request)
            case let .sent(order): try await host.cancelSentRequest(order)
            }
            if isKept {
                onKept()
            }
        }
    }
}

struct SubscriptionsView: View {
    enum Tab: String, CustomStringConvertible {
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
    @Environment(PaymentRequestsModel.self) private var paymentRequests
    @AppStorage("showDevSettings") private var showDevSettings = Env.isDebug
    @AppStorage(PaykitFeatureFlags.allowancesEnabledKey) private var allowancesOverride: Bool?

    @State private var selectedTab = Tab.overview
    @State private var now = Date()
    @State private var model = SubscriptionsModel()
    @State private var allowances: PaykitAllowancesModel
    private let showPayments: Bool

    /// `tab` and `allowances` are for tests.
    init(showPayments: Bool = false, tab: Tab? = nil, allowances: PaykitAllowancesModel? = nil) {
        self.showPayments = showPayments
        _selectedTab = State(initialValue: tab ?? (showPayments ? .payments : .overview))
        _allowances = State(initialValue: allowances ?? PaykitAllowancesModel())
    }

    private var subscriptions: [PaykitSubscription] {
        model.shown(before: paymentRequests.subscriptionsOfIdentity)
    }

    private var proposals: [PaykitSubscription] {
        subscriptions.filter { $0.isPayer && $0.isProposalVisible(at: now) }
    }

    private var active: [PaykitSubscription] {
        subscriptionSections(subscriptions: subscriptions, now: now).active
    }

    private var expired: [PaykitSubscription] {
        subscriptionSections(subscriptions: subscriptions, now: now).expired
    }

    private var created: [PaykitSubscription] {
        subscriptionSections(subscriptions: subscriptions, now: now).created
    }

    private var hasVisibleSubscriptions: Bool {
        !proposals.isEmpty || !active.isEmpty || !expired.isEmpty || !created.isEmpty
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            InsetHeaderScrollView(
                header: { header },
                content: {
                    VStack(spacing: 0) {
                        WalletPausedNotice()
                        tabContent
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
                try await Task.sleep(for: .seconds(max(0, nextTransitionDate.timeIntervalSinceNow)))
            } catch {
                return
            }
            now = Date()
        }
        .task {
            await model.load()
            await allowances.load()
        }
        .task(id: selectedTab) { await paymentRequests.loadIfFailed() }
        .onReceive(PaykitWalletRequests.changedPublisher) {
            Task { await model.load() }
        }
        .onReceive(PaykitWalletAllowances.changedPublisher) {
            Task { await allowances.load() }
        }
        // Opened before the wallet, the screen loads again once it opens.
        .onReceive(PaykitWalletService.walletOpenedPublisher) {
            Task {
                await model.load()
                await allowances.load()
            }
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        if selectedTab == .payments {
            PaymentRequestsView()
                .padding(.bottom, ScreenLayout.floatingFooterClearance)
        } else if selectedTab == .allowances {
            AllowancesTab(model: allowances) { entry in
                // An allower's offer is accepted in the background, so only an ask opens the review sheet.
                let needsDecision = entry.isAnswerable && !entry.isOfferFromAllower
                let route: SubscriptionSheetItem.Route = needsDecision ? .allowanceReview(entry) : .allowanceDetail(entry)
                sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: route))
            }
        } else if hasVisibleSubscriptions {
            overview
        } else {
            PaykitEmptyList(
                hasLoaded: model.hasLoaded || paymentRequests.hasLoaded, isIncomplete: model.isIncomplete || paymentRequests.isIncomplete,
                lacksWallet: model.lacksWallet || paymentRequests.lacksWallet, loadingIdentifier: "SubscriptionsLoading"
            ) {
                emptyState
            }
        }
    }

    private var nextTransitionDate: Date? {
        subscriptionNextTransitionDate(subscriptions: subscriptions, now: now)
    }

    private var areAllowancesEnabled: Bool {
        PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: showDevSettings, override: allowancesOverride)
    }

    private var header: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("subscriptions__title"))
            SegmentedControl(
                selectedTab: $selectedTab,
                tabItems: [
                    TabItem(Tab.overview),
                    TabItem(Tab.allowances),
                    TabItem(Tab.payments, badge: paymentRequests.pending.isEmpty ? nil : paymentRequests.pending.count),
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
                // Taken with the list as it is drawn, as it can load again before the tap is handled.
                let seen = allowances.entries.map(\.record)
                CustomButton(title: t("subscriptions__allowance_add")) {
                    sheets.showSheet(.subscription, data: SubscriptionSheetItem(route: .allowanceContact, seenAllowances: seen))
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
                let costs = subscriptionMonthlyCosts(subscriptions: subscriptions, now: now)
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
                        if subscription.isPayer, subscription.isProposalVisible(at: now) {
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
    let annualPeriods: (RecurrenceUnit) -> Decimal = { unit in
        switch unit {
        case .minute: 525_600
        case .hour: 8760
        case .day: 365
        case .week: 52
        case .month: 12
        case .year: 1
        }
    }
    let active = subscriptions.filter { $0.isPayer && !$0.isListedEnded && $0.runsUntilPaidThrough(at: now) }
    let assets = Set(active.map(\.price.asset))
    return (assets.isEmpty ? [.btc] : PaykitAsset.allCases.filter { assets.contains($0) }).map { asset in
        var total: UInt64 = 0
        for subscription in active where subscription.price.asset == asset {
            var monthlyCost = Decimal(subscription.price.atomic) * annualPeriods(subscription.recurrence.unit)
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
    subscription.canceledPaidThrough ?? subscription.recurrence.endDate ?? subscription.paidPeriods.map(\.endDate).max()
}

/// The ACTIVE, EXPIRED and CREATED sections: a canceled subscription stays under ACTIVE, or under CREATED
/// when the user created it, until it is paid through. One that is unavailable doesn't run, so it is not under ACTIVE.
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
        [$0.recurrence.startDate, $0.proposalExpiresAt, $0.recurrence.endDate].compactMap { $0 }
    }
    dates += activeSubscriptions.compactMap { $0.recurrence.nextPeriod(after: now)?.startDate }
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
        contactsManager.shownContact(subscription.counterparty)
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
    @Environment(PaymentRequestsModel.self) private var paymentRequests

    let id: PaykitSubscription.ID
    @State private var model = SubscriptionsModel()
    @State private var now = Date()

    private var subscription: PaykitSubscription? {
        model.shown(before: paymentRequests.subscriptionsOfIdentity).first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: subscription?.note ?? t("subscriptions__subscription"))

            if let subscription {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 32) {
                        VStack(alignment: .leading, spacing: 16) {
                            CaptionMText(SubscriptionFrequency.cadence(subscription.recurrence).localizedUppercase, textColor: .white64)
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
                if model.hasLoaded {
                    BodyMText(t("subscriptions__unavailable"), textColor: .white64)
                } else {
                    PaymentRequestsLoadingView(identifier: "SubscriptionLoading")
                }
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .background(Color.black)
        .navigationBarHidden(true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SubscriptionDetail")
        .task { await model.load() }
        .onReceive(PaykitWalletService.walletOpenedPublisher) {
            Task { await model.load() }
        }
        .onReceive(PaykitWalletRequests.changedPublisher) {
            Task { await model.load() }
        }
        .task(id: nextTransitionDate) {
            guard let nextTransitionDate else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, nextTransitionDate.timeIntervalSinceNow)))
            } catch {
                return
            }
            now = Date()
        }
    }

    private func details(_ subscription: PaykitSubscription) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
            LabeledDetailCell(
                title: t("subscriptions__subscription"),
                value: subscription.note ?? t("subscriptions__subscription"),
                icon: "cube"
            )
            LabeledDetailCell(
                title: t("subscriptions__frequency"),
                value: SubscriptionFrequency.describe(subscription.recurrence),
                icon: "arrows-clockwise"
            )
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
                    .accessibilityIdentifier("SubscriptionCancel")
                }
            }
            .padding(.bottom, 16)
        }
    }

    @ViewBuilder
    private func payments(_ subscription: PaykitSubscription) -> some View {
        let payments = paymentRequests.payments(of: subscription)
        if !payments.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                CaptionMText(t("subscriptions__payments").localizedUppercase, textColor: .white64)
                ForEach(payments, id: \.period.startsAt) { payment in
                    PaymentRequestCard(
                        request: payment.entry,
                        titleOverride: subscription.note ?? t("subscriptions__subscription"),
                        subtitleOverride: Self.dateFormatter.string(from: payment.period.startDate),
                        isHighlighted: false,
                        paymentDirection: payment.isPending ? nil : subscription.isCreatedByUser ? .outgoing : .incoming,
                        onlyWay: subscription.onlyWay,
                        amountStatus: payment.isPending ? t("wallet__payment_request_status_pending").localizedLowercase : nil
                    )
                }
            }
        }
    }

    private func renewalText(_ subscription: PaykitSubscription) -> String {
        guard subscription.isActive(at: now) else {
            return subscriptionEndDate(subscription: subscription).map(Self.dateFormatter.string) ?? t("subscriptions__expired")
        }
        let date = subscription.recurrence.endDate ?? subscription.recurrence.nextPeriod(after: now)?.startDate
        return date.map(Self.dateFormatter.string) ?? t("subscriptions__ongoing")
    }

    private var nextTransitionDate: Date? {
        subscription.flatMap { subscriptionNextTransitionDate(subscriptions: [$0], now: now) }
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
    @EnvironmentObject private var sheets: SheetViewModel
    @Environment(PaymentRequestsModel.self) private var paymentRequests

    let config: SubscriptionSheetItem
    /// How long it shows that Paykit still has to answer, instead of `answerLimit(for:)`.
    private let answerLimit: Duration?
    private let askAboutNotifications: () -> Void
    private let isInBackground: () -> Bool
    private let decidePermission: () async -> Void
    private let swipes: AnyPublisher<Void, Never>
    private let acceptanceEnded: () -> Void

    @State private var route: SubscriptionSheetItem.Route
    @State private var previousRoute: SubscriptionSheetItem.Route?
    @State private var model: SubscriptionsModel
    @State private var allowances: PaykitAllowancesModel
    @State private var now = Date()
    /// This sheet's own acceptance, until it shows how that went.
    @State private var isAccepting = false
    /// When Paykit took that acceptance, whose sheet still reads what came of it.
    @State private var acceptedAt: ContinuousClock.Instant?
    /// The system's question about notifications is up, which waits for the user.
    @State private var isAskingPermission = false
    /// What it asks for went through, so it closes.
    @State private var isAnswered = false
    @State private var creationDraft = PaykitSubscriptionDraft.empty
    @State private var selectedCreationTarget: PaykitPaymentRequestTarget?
    @State private var proposalSend: PaykitRequestSend?
    @State private var dismissalProbe = SheetDismissalProbe()

    init(
        config: SubscriptionSheetItem,
        allowances: PaykitAllowancesModel? = nil,
        model: SubscriptionsModel? = nil,
        answerLimit: Duration? = nil,
        askAboutNotifications: @escaping () -> Void = { PushNotificationManager.shared.requestPermissionIfUndecided() },
        isInBackground: @escaping () -> Bool = { UIApplication.shared.applicationState == .background },
        decidePermission: @escaping () async -> Void = { await PushNotificationManager.shared.decidePermission() },
        swipes: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher(),
        acceptanceEnded: @escaping () -> Void = {}
    ) {
        self.config = config
        self.answerLimit = answerLimit
        self.askAboutNotifications = askAboutNotifications
        self.isInBackground = isInBackground
        self.decidePermission = decidePermission
        self.swipes = swipes
        self.acceptanceEnded = acceptanceEnded
        _route = State(initialValue: config.route)
        _previousRoute = State(initialValue: nil)
        let allowances = allowances ?? PaykitAllowancesModel()
        _allowances = State(initialValue: allowances)
        _model = State(initialValue: model ?? SubscriptionsModel(underWay: allowances.underWay))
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
                    proposalSend: $proposalSend,
                    onBack: { route = .create },
                    onSent: { subscription in
                        // It is sent all the same once the user left.
                        guard isPresented else { return }
                        if isOpen {
                            askAboutNotifications()
                        }
                        route = .proposalSent(subscription)
                    }
                )
            case let .proposalSent(subscription):
                SubscriptionProposalSentView(subscription: subscription)
            case let .review(subscription):
                review(subscription)
            case .success:
                SubscriptionSuccessView {
                    close(reason: "SubscriptionSheet.successClose")
                }
            case let .details(subscription):
                moreInfo(subscription)
            case let .cancel(subscription):
                cancel(subscription)
            case .allowanceContact:
                AllowanceContactView { route = .allowanceSet($0) }
            case let .allowanceSet(contact):
                SetAllowanceView(
                    model: allowances,
                    contact: contact,
                    seen: config.seenAllowances,
                    onBack: { route = .allowanceContact }
                )
            case let .allowanceReview(entry):
                AllowanceReviewView(model: allowances, entry: entry, isAnswered: isAnswered) { close(reason: "Allowance review closed") }
            case let .allowanceDetail(entry):
                AllowanceDetailView(model: allowances, entry: entry) { tellUnconfirmed(.allowance(entry.record)) }
            }
        }
        .background {
            SheetPresentationObserver(controller: dismissalProbe)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .task(id: route) {
            guard case let .review(subscription) = route else { return }
            now = Date()
            PaykitWalletRequests.shared.markProposalPresented(subscription)
            await closeEndedReview()
        }
        .task(id: reviewTransitionDate) {
            guard let reviewTransitionDate else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, reviewTransitionDate.timeIntervalSinceNow)))
            } catch {
                return
            }
            now = Date()
            // Not in this task, which the new time cancels.
            if case .success = route {
                Task { await closeEndedReview() }
            }
        }
        .onReceive(PaykitWalletRequests.changedPublisher) {
            Task { await closeEndedReview() }
        }
        .onReceive(model.underWay.wentThrough) { done in
            // Its own acceptance goes on to say so.
            guard asks(route, for: (done.action, done.subject)), !isAccepting, !isAnswered else { return }
            isAnswered = true
            if isOpen, case (.accept, .allowance) = (done.action, done.subject) {
                askAboutNotifications()
            }
            if isSeen, case let .contact(contact) = done.subject, let record = done.record {
                allowances.shows(record, for: contact)
            }
            close(reason: "What it asks for went through")
        }
        .onReceive(allowances.underWay.foundEarlier) { contact, allowance in
            guard case let .allowanceSet(chosen) = route, chosen.publicKey == contact, isPresented else { return }
            route = .allowanceDetail(allowance)
            if isSeen {
                allowances.shows(allowance.record, for: contact)
            }
        }
        // For tests, which can't make the swipe.
        .onReceive(swipes) {
            guard case let .review(subscription) = route else { return }
            Task { try? await subscribe(subscription) }
        }
        .task(id: awaited) {
            guard var waited = awaited else { return }
            let limit = answerLimit ?? Self.answerLimit(for: waited.subject)
            // Its own swipe's wait counts from the last step, also when SwiftUI starts this late. A sheet opened again meanwhile
            // pays nothing, so it waits in full.
            var deadline = (isAccepting ? waited.steppedAt ?? .now : .now) + limit
            while true {
                try? await Task.sleep(until: deadline, clock: .continuous)
                // The answer, or a step towards it, can have come just now.
                guard !Task.isCancelled, let now = awaited else { return }
                if now == waited {
                    break
                }
                // SwiftUI doesn't always start this anew when several steps come within one frame.
                waited = now
                deadline = (now.steppedAt ?? .now) + limit
            }
            let subject = waited.subject
            // Paykit accepted and only the lists are still to come, so the sheet says so instead of closing.
            if case let .review(subscription) = route, acceptedAt != nil || model.underWay.isConfirmed(subject) {
                // Also during a drag that may be cancelled, or the sheet would load for good.
                guard isPresented else { return }
                route = .success(subscription)
                Task { await closeEndedReview() }
                return
            }
            tellUnconfirmed(subject)
            // As when the user closes it: Paykit's call goes on, and the list shows what it is about as it is.
            close(reason: "Paykit takes long to answer")
        }
        .onReceive(PaykitWalletAllowances.changedPublisher) {
            Task { await allowances.load() }
        }
    }

    private struct AwaitedAnswer: Equatable {
        let subject: PaykitActionsUnderWay.Subject
        /// Each finished step of an acceptance starts the wait for its answer anew, as does Paykit taking it.
        var steppedAt: ContinuousClock.Instant?
    }

    /// What its button shows as under way, also from a sheet closed since then. Not a new Allowance, which no list would show.
    private var awaited: AwaitedAnswer? {
        // Its own acceptance loads past the end of its call, until it shows how that went.
        if case let .review(subscription) = route, isAccepting {
            let subject = PaykitActionsUnderWay.Subject.subscription(subscription.id)
            let steppedAt = [model.underWay.steppedAt(on: subject), acceptedAt].compactMap { $0 }.max()
            return isAskingPermission ? nil : AwaitedAnswer(subject: subject, steppedAt: steppedAt)
        }
        let subject: PaykitActionsUnderWay.Subject? = switch route {
        case let .review(subscription), let .cancel(subscription): .subscription(subscription.id)
        case let .allowanceReview(entry), let .allowanceDetail(entry): .allowance(entry.record)
        case .create, .createAmount, .createRecipient, .proposalSent, .success, .details, .allowanceContact, .allowanceSet: nil
        }
        guard let subject, model.underWay.action(on: subject) != nil else { return nil }
        guard case .review = route else { return AwaitedAnswer(subject: subject) }
        return AwaitedAnswer(subject: subject, steppedAt: model.underWay.steppedAt(on: subject))
    }

    /// Paykit is stopped from waiting for its server before an Allowance's sheet closes, so its own answer normally still shows there.
    static func answerLimit(for subject: PaykitActionsUnderWay.Subject) -> Duration {
        switch subject {
        case .subscription: PaykitRequestSend.answerLimit
        case .allowance, .contact: .seconds(8)
        }
    }

    /// Says once that what the user asked for here isn't confirmed yet, unless they left.
    private func tellUnconfirmed(_ subject: PaykitActionsUnderWay.Subject) {
        guard isOpen, model.underWay.tellsUnconfirmed(subject) else { return }
        app.toast(
            type: .info, title: t("subscriptions__pending"), description: t("subscriptions__unanswered_description"),
            accessibilityIdentifier: "PaymentRequestUnconfirmedToast"
        )
    }

    /// Whether this sheet is still up. One that the user drags down can come back, so it has to show what was done meanwhile.
    private var isPresented: Bool {
        sheets.activeSheetConfiguration?.presentationID == config.presentationID
    }

    /// Whether the user is still in this sheet, which can be sliding out.
    private var isOpen: Bool {
        dismissalProbe.canOpenPayment(in: sheets, presentationID: config.presentationID)
    }

    /// Whether the user gets to see what it shows, else the next try to set an Allowance shows that one: not in a sheet that slides out,
    /// under the PIN screen or in the background.
    private var isSeen: Bool {
        isOpen && !app.isLocked && !isInBackground()
    }

    /// Whether `done` is what `route` asks the user for, also while they read its details.
    private func asks(
        _ route: SubscriptionSheetItem.Route, for done: (action: PaykitActionsUnderWay.Action, subject: PaykitActionsUnderWay.Subject)
    ) -> Bool {
        switch route {
        case let .review(subscription): done == (.accept, .subscription(subscription.id))
        case let .cancel(subscription): done == (.end, .subscription(subscription.id))
        case let .allowanceSet(contact): done == (.propose, .contact(contact.publicKey))
        case let .allowanceReview(entry): done == (.accept, .allowance(entry.record)) || done == (.decline, .allowance(entry.record))
        case let .allowanceDetail(entry): done == (.end, .allowance(entry.record))
        case .details: previousRoute.map { asks($0, for: done) } ?? false
        case .create, .createAmount, .createRecipient, .proposalSent, .success, .allowanceContact: false
        }
    }

    /// Closes this sheet only, not one that replaced it meanwhile.
    private func close(reason: String) {
        sheets.hideSheetIfActive(presentationID: config.presentationID, reason: reason)
    }

    /// Says why a subscription wasn't accepted or canceled, and closes its sheet when it had ended, which leaves nothing to answer.
    static func report(_ error: Error, app: AppViewModel, close: (_ reason: String) -> Void) {
        // A wipe or sign-out that ended it has nothing to report.
        if !PaykitRequestsError.isQuietEnd(error, isShown: true) {
            app.toast(error)
        }
        if leavesNothingToAnswer(error) {
            close("Subscription is no longer available")
        }
    }

    private static func leavesNothingToAnswer(_ error: Error) -> Bool {
        guard let ended = error as? PaykitRequestsError else { return false }
        return [.requestUnavailable, .requestExpired].contains(ended)
    }

    private func review(_ subscription: PaykitSubscription) -> some View {
        SubscriptionReviewContent(
            subscription: model.reviewed(subscription),
            now: now,
            isLoading: isAccepting || model.underWay.action(on: .subscription(subscription.id)) != nil,
            onDetails: {
                guard !isAccepting else { return }
                previousRoute = route
                route = .details(subscription)
            },
            onSubscribe: { try await subscribe(subscription) }
        )
    }

    private func subscribe(_ subscription: PaykitSubscription) async throws {
        do {
            try await accept(subscription)
        } catch {
            // It says "Subscribed" already, as Paykit took it: a list that couldn't be read since has nothing to add to that.
            if case .success = route, !Self.leavesNothingToAnswer(error) {
                return
            }
            Self.report(error, app: app, close: close)
            throw error
        }
    }

    private func accept(_ subscription: PaykitSubscription) async throws {
        guard !isAccepting else { throw CancellationError() }
        isAccepting = true
        defer {
            isAccepting = false
            acceptedAt = nil
            acceptanceEnded()
        }
        let acceptance = try await model.accept(subscription) { tellUnconfirmed(.subscription(subscription.id)) }
        guard case let .sent(due) = acceptance, isOpen else {
            // The user left, or nothing says yet that the subscription runs, so its proposal stays in the list.
            close(reason: "Subscription acceptance kept")
            return
        }
        acceptedAt = .now
        // The payment opens only while the app is in front.
        isAskingPermission = true
        await decidePermission()
        isAskingPermission = false
        // The question waits for the user, so the wait for the payment's list starts after it.
        acceptedAt = .now
        // It says "Subscribed" already, as the lists took too long: nothing is paid from it any more, so the payment stays due.
        if case .success = route {
            return
        }
        // Asked after the list was read too: nothing is paid once the sheet says "Subscribed".
        if let due, await paymentRequests.openFirstPayment(due, in: sheets, isOpen: { isOpen && route == .review(subscription) }) {
            if case .success = route {
                return
            }
            // The payment took its place, or the user let go of a sheet they were swiping down.
            close(reason: "Subscription accepted")
            return
        }
        // The system's question can have been open for minutes, and the payee can have canceled meanwhile.
        guard await model.showsSubscribed(subscription, isOpen: { isOpen }) else {
            close(reason: "Subscription ended or its sheet closed")
            return
        }
        route = .success(subscription)
    }

    /// A proposal that is gone, as one the contact canceled, leaves nothing to review, and a subscription that ended nothing to
    /// call subscribed.
    private func closeEndedReview() async {
        if case let .success(subscription) = route {
            guard await model.hasEnded(subscription), route == .success(subscription) else { return }
            close(reason: "Subscription ended")
            return
        }
        guard !isAccepting, case let .review(subscription) = route else { return }
        await model.load()
        guard !isAccepting, model.hasLoaded, route == .review(subscription),
              !model.subscriptions.contains(where: { $0.id == subscription.id && $0.isProposalVisible(at: Date()) })
        else { return }
        sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Subscription proposal is no longer available")
    }

    private var reviewTransitionDate: Date? {
        let dates: [Date?] = switch route {
        case let .review(subscription):
            [subscription.recurrence.startDate, subscription.proposalExpiresAt, subscription.recurrence.endDate]
        case let .success(subscription): [subscription.recurrence.endDate]
        default: []
        }
        return dates.compactMap { $0 }.filter { $0 > now }.min()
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
                isLoading: model.underWay.action(on: .subscription(subscription.id)) != nil
            ) {
                do {
                    try await model.cancel(subscription) { tellUnconfirmed(.subscription(subscription.id)) }
                } catch {
                    Self.report(error, app: app, close: close)
                    throw error
                }
            }
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("CancelSubscriptionSheet")
    }
}

struct SubscriptionSuccessView: View {
    /// What the first payment went to, when it was made with the subscription.
    var paidTo: PaykitDestinationKind?
    let onClose: () -> Void

    var body: some View {
        ZStack {
            if paidTo == .usdt {
                PaymentCelebration(isOnchain: true, isReceived: false, confettiColor: .usdtAccent, isUsdt: true)
            } else {
                LottieView(animation: .named(paidTo == .onchain ? "confetti-orange" : "confetti-purple"))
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SubscriptionSuccess")
    }
}

struct SubscriptionReviewContent: View {
    /// Figma draws the review clock at 288pt inside its 256pt slot, rotated 15 degrees and shifted 7pt left.
    private static let clockScale: CGFloat = 288.0 / 256.0
    private static let clockRotation = Angle.degrees(15)
    private static let clockOffsetX: CGFloat = -7

    let subscription: PaykitSubscription
    let now: Date
    let isLoading: Bool
    /// Shows the swipe as made, while the first payment that follows it goes out.
    var isSubmitted = false
    let onDetails: () -> Void
    let onSubscribe: () async throws -> Void

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("subscriptions__review_and_subscribe"))
            SubscriptionAmountHeader(subscription: subscription)
            SubscriptionPaymentMethods(endpoints: subscription.acceptedPaymentEndpointIdentifiers)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 24)
            SubscriptionProviderCard(subscription: subscription, action: onDetails)
                .allowsHitTesting(!isLoading)

            if !subscription.recurrence.unit.isSupported {
                note("subscriptions__unsupported_description")
            } else if subscription.acceptedPaymentEndpointIdentifiers.isEmpty {
                note("subscriptions__unsupported_payment_description")
            } else if subscription.isHeld {
                note("wallet__payment_request_held_after_restore")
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

            if isLoading || subscription.isProposalActionable(at: now) {
                SwipeButton(
                    title: t("subscriptions__swipe_to_subscribe"),
                    accentColor: subscription.acceptedPaymentEndpointIdentifiers == [PaykitUsdt.identifier] ? .usdtAccent : .brandAccent,
                    isLoading: isLoading,
                    isSubmitted: isSubmitted,
                    onComplete: onSubscribe
                )
            }
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SubscriptionReview")
    }

    private func note(_ key: String) -> some View {
        BodyMText(t(key), textColor: .white64)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 16)
    }
}

private struct SubscriptionPaymentMethods: View {
    let endpoints: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("subscriptions__payment_methods"), textColor: .white64)
            HStack(spacing: 16) {
                ForEach([PaykitPaymentOption.usdt, .savings, .spending], id: \.self) { option in
                    if !option.endpoints(in: endpoints).isEmpty {
                        BodyMSBText(option.title, textColor: option.color)
                    }
                }
                if endpoints.isEmpty {
                    BodySText(t("wallet__payment_request_status_unavailable"), textColor: .white64)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SubscriptionAcceptedMethods")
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
                CaptionText(subtitle ?? SubscriptionFrequency.title(subscription.recurrence), textColor: .white64)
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

extension PaykitSubscription {
    /// What a proposal the user created says once its sending failed.
    private var failureText: String? {
        switch deliveryStatus {
        case .neverSent: t("settings__support__title_unsuccess")
        case .failed: t("wallet__payment_request_status_unavailable")
        case .sent, .queued, .sending, nil: nil
        }
    }

    func statusLabel(at now: Date) -> String {
        if isProposalVisible(at: now) || deliveryStatus == .neverSent || isCancelUnrecorded {
            return failureText ?? t("subscriptions__pending")
        }
        if isUnavailable, !isExpired(at: now) {
            return t("wallet__payment_request_status_unavailable")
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
            if isProposalVisible(at: now) || deliveryStatus == .neverSent {
                let key = switch deliveryStatus {
                case .sent: "subscriptions__proposal_sent_status"
                case .queued: "subscriptions__proposal_queued_status"
                default: PaymentRequestDisplay.statusKey(PaykitSentRequest.Status.sending)
                }
                return failureText ?? t(key)
            }
            if isActive(at: now) {
                let key = paidPeriods.count == 1
                    ? "subscriptions__created_summary_single_payment"
                    : "subscriptions__created_summary"
                return t(key, variables: ["count": "\(paidPeriods.count)"])
            }
        }
        if isProposalVisible(at: now) {
            return SubscriptionFrequency.title(recurrence)
        }
        if isCancelUnrecorded {
            return t("subscriptions__pending")
        }
        if !recurrence.unit.isSupported {
            return SubscriptionFrequency.title(recurrence)
        }
        if let paidThrough = canceledPaidThroughDate(at: now) {
            let date = paidThrough.formatted(.dateTime.month(.wide).day())
            return t("subscriptions__expires_date", variables: ["date": date])
        }
        if isExpired(at: now) {
            guard let endsAt = recurrence.endDate else { return t("subscriptions__expired") }
            let end = canceledPaidThrough ?? endsAt
            return t("subscriptions__expires_date", variables: ["date": end.formatted(.dateTime.month(.wide).day())])
        }
        if isUnavailable {
            return t("wallet__payment_request_status_unavailable")
        }
        if let endsAt = recurrence.endDate {
            return t("subscriptions__expires_date", variables: ["date": endsAt.formatted(.dateTime.month(.wide).day())])
        }
        guard let renewal = recurrence.nextPeriod(after: now)?.startDate else {
            return SubscriptionFrequency.title(recurrence)
        }
        return t("subscriptions__renews_date", variables: ["date": renewal.formatted(.dateTime.month(.wide).day())])
    }
}
