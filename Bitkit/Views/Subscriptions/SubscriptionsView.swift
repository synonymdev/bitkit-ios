import Paykit
import SwiftUI

/// The identity's recurring requests, both ways, read through `PaykitWalletRequests`.
@Observable @MainActor
final class SubscriptionsModel {
    private(set) var incoming: [PaykitIncomingRequest] = []
    private(set) var sent: [PaykitSentRequest] = []
    /// Requests whose payment may already have been paid and needs checking.
    private(set) var checked: Set<Data> = []
    private(set) var hasLoaded = false

    private let host: PaykitRequestsHost
    private let checks: PaykitPaymentChecks
    /// The latest load; an older one that ends later keeps its result to itself.
    private var loads = 0

    init(host: PaykitRequestsHost = PaykitWalletRequests.shared, checks: PaykitPaymentChecks = .live) {
        self.host = host
        self.checks = checks
    }

    func needsCheck(_ request: PaykitIncomingRequest) -> Bool {
        checked.contains(request.id.requestHash)
    }

    var proposals: [PaykitIncomingRequest] {
        incoming.filter { !$0.isSubscribed && $0.isPayable }
    }

    var active: [PaykitIncomingRequest] {
        incoming.filter { $0.isSubscribed && $0.status != .cancelled && $0.status != .expired }
    }

    var ended: [PaykitIncomingRequest] {
        incoming.filter { !proposals.contains($0) && !active.contains($0) }
    }

    func load() async {
        loads += 1
        let load = loads
        do {
            let incoming = try await host.incomingRequests().filter { $0.recurrence != nil }
            let sent = try await host.sentRequests().filter { $0.frequency != nil }
            guard load == loads else { return }
            self.incoming = incoming
            self.sent = sent
            checked = Set(checks.all().compactMap(\.requestHash))
        } catch PaykitRequestsError.walletUnavailable, WalletError.Closed {
            guard load == loads else { return }
            incoming = []
            sent = []
            checked = []
        } catch {
            // A cancelled or superseded load reports nothing and leaves the screen to the load that replaced it.
            guard load == loads, !Task.isCancelled, !(error is CancellationError) else { return }
            Logger.warn("Subscriptions not loaded: \(PaykitWalletService.describe(error))", context: "SubscriptionsModel")
        }
        guard load == loads else { return }
        hasLoaded = true
    }

    /// Declining a proposal and cancelling a subscription the user pays are both the payer's cancellation of the
    /// recurring request (`cancelRequest`); the payee is told and no later period is due.
    func decline(_ request: PaykitIncomingRequest) async throws {
        try await host.decline(request.id)
        await load()
    }
}

struct SubscriptionsView: View {
    private enum Tab: String, CustomStringConvertible {
        case overview
        case allowances
        /// The payment requests list, as in 3.2.0, so sent requests can be reached without the bell.
        case payments

        var description: String {
            switch self {
            case .overview: t("subscriptions__overview")
            case .allowances: t("subscriptions__allowances")
            case .payments: t("subscriptions__payments")
            }
        }
    }

    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var sheets: SheetViewModel

    @State private var selectedTab = Tab.overview
    @State private var model = SubscriptionsModel()
    @State private var allowances = PaykitAllowancesModel()
    @State private var selectedAllowance: PaykitAllowance?
    @State private var isAddingAllowance = false
    @State private var isChoosingRecipient = false
    @State private var showsV01Notice = false
    @State private var payableRequests = 0
    @State private var payableRequestCounts = 0
    @State private var isShown = false

    var body: some View {
        ZStack(alignment: .bottom) {
            InsetHeaderScrollView(
                header: { header },
                content: {
                    VStack(spacing: 0) {
                        if showsV01Notice {
                            v01Notice
                        }
                        tabContent
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.horizontal, 16)
                }
            )

            footer
        }
        // A subscription's paid periods are credited too, and only this screen shows them.
        .modifier(PaykitCreditAlert())
        .background(Color.black)
        .navigationBarHidden(true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SubscriptionsScreen")
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
        .task {
            showsV01Notice = PaykitV01SubscriptionsNotice.shouldShow()
            await model.load()
            await allowances.load()
            await countPayableRequests()
        }
        .onReceive(NotificationCenter.default.publisher(for: PaykitWalletRequests.changedNotification).receive(on: DispatchQueue.main)) { _ in
            Task {
                await model.load()
                await countPayableRequests()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: PaykitWalletAllowances.changedNotification).receive(on: DispatchQueue.main)) { _ in
            Task { await allowances.load() }
        }
        // Opened before the wallet, as from a reminder after a cold launch, the screen loads again once it opens.
        .onReceive(PaykitWalletService.walletOpenedPublisher) {
            Task {
                await model.load()
                await allowances.load()
                await countPayableRequests()
            }
        }
        .sheet(item: $selectedAllowance) { entry in
            AllowanceDetailSheet(model: allowances, entry: entry) { selectedAllowance = nil }
        }
        .sheet(isPresented: $isAddingAllowance) {
            AddAllowanceSheet(model: allowances) { isAddingAllowance = false }
        }
        .sheet(isPresented: $isChoosingRecipient) {
            AllowanceContactView(emptyText: t("subscriptions__no_contacts")) { contact in
                isChoosingRecipient = false
                navigation.navigate(.createSubscription(publicKey: contact.publicKey))
            }
            .sheetBackground()
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        if selectedTab == .payments {
            PaymentRequestsView()
                .padding(.bottom, ScreenLayout.floatingFooterClearance)
        } else if selectedTab == .allowances {
            AllowancesTab(model: allowances, selected: $selectedAllowance)
        } else if model.hasLoaded, model.incoming.isEmpty, model.sent.isEmpty {
            emptyState
        } else {
            overview
        }
    }

    private var v01Notice: some View {
        VStack(alignment: .leading, spacing: 0) {
            BodyMSBText(t("subscriptions__v01_notice_title"))
            BodySText(t("subscriptions__v01_notice_description"), textColor: .white64)
                .padding(.top, 4)
            CustomButton(title: t("common__ok"), variant: .secondary, size: .small) {
                PaykitV01SubscriptionsNotice.dismiss()
                showsV01Notice = false
            }
            .accessibilityIdentifier("SubscriptionsV01NoticeDismiss")
            .padding(.top, 16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.gray6)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .padding(.top, 32)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SubscriptionsV01Notice")
    }

    private var header: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("subscriptions__title"))
            SegmentedControl(
                selectedTab: $selectedTab,
                tabItems: [
                    TabItem(Tab.overview),
                    TabItem(Tab.allowances),
                    TabItem(Tab.payments, badge: payableRequests > 0 ? payableRequests : nil),
                ],
                inactiveColor: .white.opacity(0.5)
            )
        }
        .padding(.horizontal, 16)
        .background(BlurView().ignoresSafeArea(edges: .top))
        .compositingGroup()
        .shadow(color: .black.opacity(0.5), radius: 8, x: 0, y: 20)
    }

    private var overview: some View {
        LazyVStack(alignment: .leading, spacing: 16) {
            section(t("subscriptions__proposals"), model.proposals)
            if !model.active.isEmpty {
                CaptionMText(t("subscriptions__active").localizedUppercase, textColor: .white64)
                ForEach(model.active) { incomingCard($0, opensDetail: true) }
            }
            if !model.sent.isEmpty {
                CaptionMText(t("subscriptions__created").localizedUppercase, textColor: .white64)
                ForEach(model.sent) { sentCard($0) }
            }
            section(t("subscriptions__expired"), model.ended)
        }
        .padding(.top, 32)
        .padding(.bottom, ScreenLayout.floatingFooterClearance)
    }

    @ViewBuilder
    private func section(_ title: String, _ requests: [PaykitIncomingRequest]) -> some View {
        if !requests.isEmpty {
            CaptionMText(title.localizedUppercase, textColor: .white64)
            ForEach(requests) { incomingCard($0, opensDetail: $0.isSubscribed || !$0.isPayable) }
        }
    }

    /// A proposal is paid or declined from its card; a subscription opens its detail, where it is paid and cancelled.
    private func incomingCard(_ request: PaykitIncomingRequest, opensDetail: Bool) -> some View {
        let needsCheck = model.needsCheck(request)
        let isPayable = request.isPayable && !needsCheck
        // A build without USDT can only decline a USDT request.
        let canPay = isPayable && (!request.isUsdt || Env.isUsdtEnabled)
        return PaymentRequestCard(
            counterparty: request.payee,
            amount: request.amount,
            note: request.recurrence.map(SubscriptionFrequency.describe) ?? request.note,
            status: t(SubscriptionDetailView.statusKey(request, needsCheck: needsCheck)),
            isHighlighted: isPayable,
            accessibilityId: request.id.requestHash.hex,
            onOpen: opensDetail ? { navigation.navigate(.subscriptionDetail(requestHash: request.id.requestHash)) } : nil,
            onPay: canPay && !opensDetail ? { sheets.showSheet(.paymentRequest, data: request) } : nil,
            onDecline: isPayable && !opensDetail ? { await decline(request) } : nil
        )
    }

    private func sentCard(_ request: PaykitSentRequest) -> some View {
        PaymentRequestCard(
            counterparty: request.payer,
            amount: PaykitBitcoin.amount(sats: request.sats),
            note: request.frequency?.description ?? request.note,
            status: t(request.status == .accepted ? "subscriptions__subscribed" : PaymentRequestDisplay.statusKey(request.shownStatus())),
            isHighlighted: false,
            accessibilityId: request.id.uuidString
        )
    }

    private var footer: some View {
        Group {
            if selectedTab == .overview {
                CustomButton(title: t("subscriptions__create"), variant: .secondary) {
                    isChoosingRecipient = true
                }
                .accessibilityIdentifier("SubscriptionCreate")
            } else if selectedTab == .allowances {
                CustomButton(title: t("subscriptions__allowance_add")) {
                    isAddingAllowance = true
                }
                .accessibilityIdentifier("AllowanceAdd")
            } else {
                // A request goes to a contact, so the user picks one and requests from its screen.
                CustomButton(title: t("wallet__payment_request_request_payment")) {
                    navigation.navigate(.contacts)
                }
                .accessibilityIdentifier("PaymentRequestRequestPayment")
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    /// The Payments tab's badge, as the Home bell counts them.
    private func countPayableRequests() async {
        payableRequestCounts += 1
        let count = payableRequestCounts
        let requests = await (try? PaykitWalletRequests.shared.incomingRequests()) ?? []
        // An older count that ends later leaves the newer one.
        guard count == payableRequestCounts else { return }
        payableRequests = requests.filter(\.isPayable).count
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SubscriptionsEmpty")
    }

    private func decline(_ request: PaykitIncomingRequest) async {
        do {
            try await model.decline(request)
        } catch {
            // A wipe or sign-out ended the decline, or the screen is gone: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: isShown) else { return }
            app.toast(error)
        }
    }
}

/// A subscription the user pays, as 3.2.0 showed it: its amount, frequency, status, next period and the periods paid,
/// with Pay for a due period and Cancel while it runs.
struct SubscriptionDetailView: View {
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var sheets: SheetViewModel

    let requestHash: Data

    @State private var model = SubscriptionsModel()
    @State private var cancelling: PaykitIncomingRequest?

    private var request: PaykitIncomingRequest? {
        model.incoming.first { $0.id.requestHash == requestHash }
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: request.map(\.title) ?? t("subscriptions__subscription"))

            if let request {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 32) {
                        VStack(alignment: .leading, spacing: 16) {
                            CaptionMText((request.recurrence.map(SubscriptionFrequency.cadence) ?? "").localizedUppercase, textColor: .white64)
                            HStack(spacing: 16) {
                                PaykitAmountText(amount: request.amount, size: .display)
                                Spacer()
                                AllowanceCounterpartyAvatar(counterparty: request.payee, size: 48)
                            }
                        }

                        details(request)
                        payments(request)
                    }
                    .padding(.top, 24)
                    .padding(.bottom, 120)
                    .opacity(isRunning(request) ? 1 : 0.5)
                }

                footer(request)
            } else {
                Spacer()
                if model.hasLoaded {
                    BodyMText(t("subscriptions__unavailable"), textColor: .white64)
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
        .onReceive(NotificationCenter.default.publisher(for: PaykitWalletRequests.changedNotification).receive(on: DispatchQueue.main)) { _ in
            Task { await model.load() }
        }
        .sheet(item: $cancelling) { request in
            CancelSubscriptionSheet(request: request) {
                try await model.decline(request)
                cancelling = nil
            }
            .sheetBackground()
        }
    }

    /// The card's status: a due period of a running subscription reads Pending, as in 3.2.0, unless paying needs the
    /// user first.
    static func statusKey(_ request: PaykitIncomingRequest, needsCheck: Bool) -> String {
        if needsCheck {
            return "wallet__payment_request_needs_check"
        }
        return request.isSubscribed && request.status == .payable ? "subscriptions__pending" : PaymentRequestDisplay.statusKey(request.status)
    }

    /// Active while it runs, unless paying needs the user first, which the Status cell says as the card does.
    private func statusText(_ request: PaykitIncomingRequest) -> String {
        let needsCheck = model.needsCheck(request)
        if needsCheck || [.mayBePaid, .held, .blocked].contains(request.status) {
            return t(Self.statusKey(request, needsCheck: needsCheck))
        }
        return isRunning(request) ? t("subscriptions__active") : t(PaymentRequestDisplay.statusKey(request.status))
    }

    private func isRunning(_ request: PaykitIncomingRequest) -> Bool {
        request.isSubscribed && ![.cancelled, .expired, .declined].contains(request.status)
    }

    private func details(_ request: PaykitIncomingRequest) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
            LabeledDetailCell(title: t("subscriptions__subscription"), value: request.title, icon: "cube")
            LabeledDetailCell(
                title: t("subscriptions__frequency"),
                value: request.recurrence.map(SubscriptionFrequency.describe) ?? "",
                icon: "arrows-clockwise"
            )
            LabeledDetailCell(
                title: t("subscriptions__status"),
                value: statusText(request),
                icon: "check-mark"
            )
            if isRunning(request), let next = PaykitSubscriptionReminders.nextUnpaidPeriod(request, now: Date()) {
                LabeledDetailCell(
                    title: t("subscriptions__renews"),
                    value: Self.dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(next.startsAt) / 1000)),
                    icon: "calendar"
                )
            }
        }
    }

    @ViewBuilder
    private func payments(_ request: PaykitIncomingRequest) -> some View {
        let paid = request.paidPeriods.sorted { $0.startsAt > $1.startsAt }
        if !paid.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                CaptionMText(t("subscriptions__payments").localizedUppercase, textColor: .white64)
                ForEach(paid, id: \.startsAt) { period in
                    PaymentRequestCard(
                        counterparty: request.payee,
                        amount: request.amount,
                        note: Self.dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(period.startsAt) / 1000)),
                        status: nil,
                        isHighlighted: false,
                        accessibilityId: "\(request.id.requestHash.hex)-\(period.startsAt)"
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func footer(_ request: PaykitIncomingRequest) -> some View {
        // A build without USDT can only cancel a USDT subscription.
        let canPay = request.isPayable && !model.needsCheck(request) && (!request.isUsdt || Env.isUsdtEnabled)
        let canCancel = isRunning(request)
        if canPay || canCancel {
            HStack(spacing: 16) {
                if canCancel {
                    CustomButton(
                        title: t("subscriptions__cancel"),
                        variant: canPay ? .secondary : .primary,
                        icon: Image("x-mark").resizable().frame(width: 16, height: 16)
                    ) {
                        cancelling = request
                    }
                    .accessibilityIdentifier("SubscriptionCancel")
                }
                if canPay {
                    CustomButton(title: t("common__pay"), icon: Image("coins").resizable().frame(width: 16, height: 16)) {
                        sheets.showSheet(.paymentRequest, data: request)
                    }
                    .accessibilityIdentifier("SubscriptionPay")
                }
            }
            .padding(.bottom, 16)
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("MMMMd")
        return formatter
    }()
}

extension PaykitIncomingRequest {
    /// The subscription's name: the payee's label or note.
    var title: String {
        note.isEmpty ? t("subscriptions__subscription") : note
    }
}

/// Cancels a subscription the user pays, as 3.2.0's "Cancel Subscription" sheet did.
struct CancelSubscriptionSheet: View {
    @EnvironmentObject private var app: AppViewModel

    let request: PaykitIncomingRequest
    let onCancel: () async throws -> Void

    @State private var isCancelling = false

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("subscriptions__cancel_subscription"))
            PaykitAmountText(amount: request.amount, size: .display)
                .padding(.bottom, 20)
            AllowanceCounterpartyCard(counterparty: request.payee)

            Spacer()
            Image("cross")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 256, height: 256)
                .accessibilityHidden(true)
            Spacer()

            SwipeButton(title: t("subscriptions__swipe_to_cancel"), accentColor: .brandAccent, isLoading: isCancelling) {
                guard !isCancelling else { throw CancellationError() }
                isCancelling = true
                defer { isCancelling = false }
                do {
                    try await onCancel()
                } catch {
                    // A wipe or sign-out that ended it has nothing to report.
                    if !PaykitRequestsError.isQuietEnd(error, isShown: true) {
                        app.toast(error)
                    }
                    throw error
                }
            }
        }
        .padding(.horizontal, 16)
        .interactiveDismissDisabled(isCancelling)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("CancelSubscriptionSheet")
    }
}
