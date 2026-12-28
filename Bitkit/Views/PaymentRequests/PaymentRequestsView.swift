import Paykit
import SwiftUI

struct PaymentRequestsSheetItem: SheetItem {
    let id: SheetID = .paymentRequests
    let size: SheetSize = .large
}

extension ContactsManager {
    /// The contact's name, or the shortened key; while the first contacts load runs, a saved contact's key doesn't stand
    /// in for its name. Offline no load runs, so the key shows.
    func shownName(_ counterparty: String) -> String {
        if let contact = shownContact(counterparty) {
            return contact.displayName
        }
        return isAwaitingFirstLoad && !hasLoaded ? "" : PubkyPublicKeyFormat.displayTruncated(counterparty)
    }

    /// The name inside a sentence, which can't be left blank while the contacts load.
    func nameInText(_ counterparty: String) -> String {
        let name = shownName(counterparty)
        return name.isEmpty ? PubkyPublicKeyFormat.displayTruncated(counterparty) : name
    }
}

struct PaymentRequestCard: View {
    @EnvironmentObject private var contactsManager: ContactsManager

    let request: PaymentRequestEntry
    var titleOverride: String?
    var subtitleOverride: String?
    var status: String?
    var isHighlighted = true
    var paymentDirection: PaymentRequestEntry.Direction?
    var onlyWay: PaykitPaymentOption?
    var amountStatus: String?
    var isActionDisabled = false
    var onOpen: (() -> Void)?
    var onPay: (() -> Void)?
    var onReject: (() async -> Void)?

    @State private var isRejecting = false

    private var contact: PubkyContact? {
        contactsManager.shownContact(request.counterparty)
    }

    private var senderName: String {
        contact?.displayName ?? PubkyPublicKeyFormat.displayTruncated(request.counterparty)
    }

    private var subtitle: String {
        if let subtitleOverride {
            return subtitleOverride
        }

        if !request.note.isEmpty {
            return request.note
        }

        return request.createdAt.map(Self.dateFormatter.string) ?? t("wallet__payment_request")
    }

    private var title: String {
        titleOverride ?? senderName
    }

    var body: some View {
        VStack(spacing: 0) {
            if let onOpen {
                Button(action: onOpen) {
                    header
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("PaymentRequestRow-\(request.accessibilityId)")
            } else {
                header
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("PaymentRequestRow-\(request.accessibilityId)")
            }

            if let status {
                CustomDivider()
                HStack {
                    CaptionMText(status, textColor: .brandAccent)
                    Spacer()
                    if let expiresAt = request.expiresAt {
                        CaptionText(Self.expirationFormatter.localizedString(for: expiresAt, relativeTo: Date()), textColor: .white64)
                    }
                }
                .padding(16)
            } else if onPay != nil || onReject != nil {
                StackingButtons {
                    if let onReject {
                        CustomButton(
                            title: t("wallet__payment_request_dismiss"),
                            variant: .secondary,
                            size: .small,
                            icon: Image("x-mark").resizable().frame(width: 16, height: 16),
                            isDisabled: isActionDisabled,
                            isLoading: isRejecting,
                            shouldExpand: true
                        ) {
                            guard !isRejecting else { return }
                            isRejecting = true
                            await onReject()
                            isRejecting = false
                        }
                        .accessibilityIdentifier("PaymentRequestDismiss-\(request.accessibilityId)")
                    }

                    if let onPay {
                        CustomButton(
                            title: t("common__pay"),
                            size: .small,
                            icon: Image("coins").resizable().frame(width: 16, height: 16),
                            isDisabled: isActionDisabled || isRejecting,
                            shouldExpand: true
                        ) {
                            onPay()
                        }
                        .accessibilityIdentifier("PaymentRequestPay-\(request.accessibilityId)")
                    }
                }
                .padding(16)
                .background(Color.gray5)
            }
        }
        .background(Color.gray6)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(isHighlighted ? Color.brand50 : Color.clear, lineWidth: 1)
        }
        .shadow(color: isHighlighted ? .brandAccent.opacity(0.16) : .clear, radius: 64)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                contactSummary.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                amountSummary.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .trailing, spacing: 8) {
                contactSummary.frame(maxWidth: .infinity, alignment: .leading)
                amountSummary.fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .contentShape(Rectangle())
    }

    private var contactSummary: some View {
        HStack(spacing: 16) {
            avatar
            VStack(alignment: .leading, spacing: 4) {
                BodyMSBText(title)
                    .lineLimit(1)
                CaptionText(subtitle, textColor: .white64)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var amountSummary: some View {
        if let amountStatus {
            VStack(alignment: .trailing, spacing: 2) {
                PaykitAmountText(amount: request.amount, prefix: paymentDirection.amountPrefix)
                CaptionText(amountStatus, textColor: .white64)
                    .accessibilityIdentifier("PaymentRequestStatus")
            }
        } else {
            PaykitAmountText(amount: request.amount, prefix: paymentDirection.amountPrefix)
        }
    }

    @ViewBuilder
    private var avatar: some View {
        if let paymentDirection {
            CircularIcon(
                icon: paymentDirection.icon,
                iconColor: request.paymentColors(onlyWay: onlyWay).icon,
                backgroundColor: request.paymentColors(onlyWay: onlyWay).background,
                size: 40
            )
        } else if let contact {
            PubkyContactAvatar(contact: contact, size: 40)
        } else {
            ContactAvatarLetter(source: request.counterparty, size: 40)
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("MMMMdHm")
        return formatter
    }()

    private static let expirationFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()
}

private extension PaymentRequestEntry.Direction {
    var icon: String {
        self == .incoming ? "arrow-up" : "arrow-down"
    }
}

private extension PaymentRequestEntry.Direction? {
    var amountPrefix: String {
        switch self {
        case .incoming: "-"
        case .outgoing: "+"
        case nil: ""
        }
    }
}

struct PaymentRequestsSheet: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @Environment(PaymentRequestsModel.self) private var paymentRequests

    let config: PaymentRequestsSheetItem

    @State private var isShown = false

    var body: some View {
        Sheet(id: .paymentRequests, data: config) {
            VStack(spacing: 0) {
                SheetHeader(title: t("wallet__payment_requests"))

                BodyMText(t("wallet__payment_requests_review"), textColor: .white64)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 24)

                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 16) {
                        ForEach(paymentRequests.pending.prefix(3)) { request in
                            requestCard(request)
                        }
                    }
                }

                Spacer(minLength: 16)

                HStack(spacing: 16) {
                    CustomButton(title: t("wallet__payment_requests_not_now"), variant: .secondary) {
                        sheets.hideSheet(reason: "Payment requests deferred")
                    }

                    CustomButton(title: t("wallet__payment_requests_see_all")) {
                        sheets.hideSheet(reason: "Opening all payment requests")
                        navigation.navigate(.subscriptions(showPayments: true))
                    }
                    .accessibilityIdentifier("PaymentRequestsSeeAll")
                }
            }
            .padding(.horizontal, 16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PaymentRequestsSheet")
        .onChange(of: paymentRequests.pending.isEmpty) { _, isEmpty in
            if isEmpty {
                sheets.hideSheetIfActive(.paymentRequests, reason: "No pending payment requests")
            }
        }
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
    }

    private func requestCard(_ request: PaymentRequestEntry) -> some View {
        PaymentRequestCard(
            request: request,
            onOpen: {
                sheets.hideSheet(reason: "Opening payment request details")
                navigation.navigate(.paymentRequestDetail(request.id))
            },
            onPay: request.canPay ? { pay(request) } : nil,
            onReject: { await paymentRequests.dismiss(request, app: app, isShown: { isShown }) }
        )
    }

    private func pay(_ entry: PaymentRequestEntry) {
        guard let request = entry.actionable else { return }
        paymentRequests.pay(request, app: app, sheets: sheets)
    }
}

struct PaymentRequestsFooterButton: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var sheets: SheetViewModel

    var body: some View {
        CustomButton(title: t("wallet__payment_request_request_payment")) {
            if Self.asksForContact(pubkyProfile, contactsManager) {
                await ContactsIntroView.openContacts(
                    app: app,
                    navigation: navigation,
                    pubkyProfile: pubkyProfile,
                    contactsManager: contactsManager
                )
            } else {
                sheets.showSheet(
                    .receive,
                    data: ReceiveConfig(view: .paymentRequestRecipient(ReceiveSheet.defaultPaymentRequestDraft))
                )
            }
        }
        .accessibilityIdentifier("PaymentRequestRequestPayment")
    }

    /// Whether there is nobody to ask, so the user gets to Contacts first. Nothing says so of a profile that waits for its sign-in.
    static func asksForContact(_ pubkyProfile: PubkyProfileManager, _ contactsManager: ContactsManager) -> Bool {
        guard pubkyProfile.isAuthenticated else { return !pubkyProfile.isProfileSignInDeferred }
        return contactsManager.hasLoaded && contactsManager.contacts.isEmpty
    }
}

/// The payment requests on a screen of their own.
struct PaymentRequestsScreen: View {
    @Environment(PaymentRequestsModel.self) private var paymentRequests

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("wallet__payment_requests"))

            GeometryReader { geometry in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        WalletPausedNotice()
                        PaymentRequestsView()
                    }
                    .frame(minHeight: geometry.size.height)
                }
            }
            .overlay(alignment: .bottom) {
                PaymentRequestsFooterButton()
            }
        }
        .padding(.horizontal, 16)
        .bottomSafeAreaPadding()
        .background(Color.customBlack)
        .navigationBarHidden(true)
        .task { await paymentRequests.loadIfFailed() }
    }
}

/// Shown until the first load ends, which waits for whatever the Paykit wallet is doing, such as a payment.
struct PaymentRequestsLoadingView: View {
    var identifier = "PaymentRequestsLoading"

    var body: some View {
        ActivityIndicator(size: 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier(identifier)
    }
}

struct PaymentRequestsView: View {
    struct HistorySection: Identifiable {
        let title: String
        var requests: [PaymentRequestEntry]

        var id: String {
            title
        }
    }

    /// The rows the list builds for `limit`: the open ones first, then the newest of the history under their headings.
    struct Rows {
        let active: [PaymentRequestEntry]
        let history: [HistorySection]
        let hasMore: Bool

        init(active: [PaymentRequestEntry], history: [PaymentRequestEntry], limit: Int) {
            self.active = Array(active.prefix(limit))
            self.history = history.prefix(max(0, limit - active.count)).reduce(into: []) { sections, request in
                let title = request.createdAt.map { DateFormatterHelpers.getActivityGroupHeader(for: $0) } ?? t("other__earlier")
                if sections.last?.title == title {
                    sections[sections.count - 1].requests.append(request)
                } else {
                    sections.append(HistorySection(title: title, requests: [request]))
                }
            }
            hasMore = active.count + history.count > limit
        }
    }

    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @Environment(PaymentRequestsModel.self) private var paymentRequests

    @State private var isShown = false
    /// How many rows are built. It grows as the user nears the last of them.
    @State private var rowLimit = Self.rowsPerPage

    private static let rowsPerPage = 50

    var body: some View {
        let active = paymentRequests.active
        let history = paymentRequests.history

        Group {
            if active.isEmpty, history.isEmpty {
                PaykitEmptyList(
                    hasLoaded: paymentRequests.hasLoaded && !paymentRequests.isHistoryLoading, isIncomplete: paymentRequests.isIncomplete,
                    lacksWallet: paymentRequests.lacksWallet, legacyImport: paymentRequests.legacyImport
                ) {
                    emptyState
                }
            } else {
                let rows = Rows(active: active, history: history, limit: rowLimit)

                // Not lazy: with VoiceOver on, a lazy stack can lay itself out without end when a sheet opens over it. So only
                // the newest rows are built, as building them all at once freezes the screen for a long history.
                VStack(alignment: .leading, spacing: 16) {
                    if !rows.active.isEmpty {
                        CaptionMText(t("wallet__payment_requests").localizedUppercase, textColor: .white64)
                        ForEach(rows.active) { request in
                            activeRequestCard(request)
                        }
                    }

                    ForEach(rows.history) { section in
                        CaptionMText(section.title.localizedUppercase, textColor: .white64)
                            .padding(.top, 8)
                        ForEach(section.requests) { request in
                            PaymentRequestCard(
                                request: request,
                                subtitleOverride: historyDate(for: request),
                                isHighlighted: false,
                                paymentDirection: request.paymentDirection,
                                amountStatus: request.amountStatus,
                                onOpen: { navigation.navigate(.paymentRequestDetail(request.id)) }
                            )
                        }
                    }

                    if rows.hasMore {
                        nextRowsMarker
                    }
                }
                .padding(.top, 24)
                .padding(.bottom, ScreenLayout.floatingFooterClearance)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PaymentRequestsScreen")
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            Image("restore")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 256, height: 256)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)

            Spacer()

            DisplayText(t("wallet__payment_requests_empty_headline"), accentColor: .purpleAccent)
            Spacer().frame(height: 12)
            BodyMText(t("wallet__payment_requests_empty_description"), textColor: .white64)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, ScreenLayout.floatingFooterClearance)
    }

    /// Ends the built rows, and asks for more once it is less than a screen below the visible part.
    private var nextRowsMarker: some View {
        Color.clear
            .frame(height: 1)
            .accessibilityHidden(true)
            .onGeometryChange(for: Bool.self) { proxy in
                guard let visible = proxy.bounds(of: .scrollView) else { return false }
                return visible.maxY > -visible.height
            } action: { isNear in
                if isNear {
                    rowLimit += Self.rowsPerPage
                }
            }
            // A new one after each page, so it asks again when it is still near.
            .id(rowLimit)
    }

    @ViewBuilder
    private func activeRequestCard(_ entry: PaymentRequestEntry) -> some View {
        if let request = paymentRequests.actionable(entry) {
            PaymentRequestCard(
                request: entry,
                isActionDisabled: paymentRequests.isOpening(request.id),
                onOpen: { navigation.navigate(.paymentRequestDetail(entry.id)) },
                onPay: entry.canPay ? { paymentRequests.pay(request, app: app, sheets: sheets) } : nil,
                onReject: { await paymentRequests.dismiss(entry, app: app, isShown: { isShown }) }
            )
        } else if case .sent = entry {
            PaymentRequestCard(
                request: entry,
                isHighlighted: false,
                amountStatus: entry.amountStatus,
                onOpen: { navigation.navigate(.paymentRequestDetail(entry.id)) }
            )
        } else {
            PaymentRequestCard(
                request: entry,
                status: entry.statusText,
                onOpen: { navigation.navigate(.paymentRequestDetail(entry.id)) }
            )
        }
    }

    private func historyDate(for request: PaymentRequestEntry) -> String {
        guard let createdAt = request.createdAt else { return request.statusText }
        let date = Self.dateFormatter.string(from: createdAt)
        return request.isAutoPaid ? date + " · " + t("subscriptions__allowance_auto_paid") : date
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("MMMMd")
        return formatter
    }()
}

extension PaymentRequestsModel {
    /// Opens the request to pay it, or says why it can't be. The sheet that lists it closes only for the first, as closing it
    /// for both would leave nothing on screen behind the toast.
    func pay(_ request: PaykitIncomingRequest, app: AppViewModel, sheets: SheetViewModel) {
        if let obstacle = obstacle(toPaying: request.id) {
            obstacle.toast(in: app)
        } else {
            open(request, inPlaceOfSheetIn: sheets, reason: "Paying payment request")
        }
    }

    /// Declines the request, but not one that is opening to be paid; false when that failed, which a toast says unless the
    /// wallet or the screen went away.
    @discardableResult
    func dismiss(_ entry: PaymentRequestEntry, app: AppViewModel, isShown: () -> Bool) async -> Bool {
        guard let request = entry.actionable, !isOpening(request.id) else { return false }
        do {
            try await decline(request)
            return true
        } catch {
            if !PaykitRequestsError.isQuietEnd(error, isShown: isShown()) {
                app.toast(error)
            }
            return false
        }
    }
}

struct PaymentRequestDetailView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var tagManager: TagManager
    @Environment(PaymentRequestsModel.self) private var paymentRequests

    let id: PaymentRequestEntry.ID
    @State private var showAddTagSheet = false
    @State private var isShown = false
    @State private var isDismissing = false

    private var request: PaymentRequestEntry? {
        paymentRequests.entry(id)
    }

    private var isOpening: Bool {
        request?.actionable.map { paymentRequests.isOpening($0.id) } ?? false
    }

    private var contact: PubkyContact? {
        guard let request else { return nil }
        return contactsManager.shownContact(request.counterparty)
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: t("wallet__payment_request"))

            if let request {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 32) {
                        amount(request)
                        if let createdAt = request.createdAt {
                            details(request, createdAt: createdAt)
                        }
                        counterparty(request)
                        if request.canPay, paymentRequests.actionable(request) != nil {
                            tags
                                .disabled(isOpening)
                        }
                        if let reason = request.stopReason {
                            VStack(alignment: .leading, spacing: 8) {
                                CaptionMText(request.statusText.localizedUppercase, textColor: .white64)
                                Text(verbatim: "“\(reason)”")
                                    .font(Fonts.regular(size: 17))
                                    .foregroundColor(.textPrimary)
                                    .lineLimit(6)
                                    .accessibilityIdentifier("PaymentRequestStopReason")
                            }
                        }

                        if !request.note.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                CaptionMText(t("wallet__payment_request_note").localizedUppercase, textColor: .white64)
                                VStack(alignment: .leading, spacing: 0) {
                                    ZigzagDivider()
                                    TitleText(request.note)
                                        .padding(24)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Color.white10)
                                }
                            }
                        }
                    }
                    .padding(.top, 24)
                    .padding(.bottom, 120)
                }

                if let actionable = paymentRequests.actionable(request) {
                    actions(request, actionable: actionable)
                }
            } else if paymentRequests.hasLoaded {
                Spacer()
                BodyMText(t("wallet__payment_request_status_unavailable"), textColor: .white64)
                Spacer()
            } else {
                PaymentRequestsLoadingView()
            }
        }
        .padding(.horizontal, 16)
        .background(Color.black)
        .navigationBarHidden(true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PaymentRequestDetailScreen")
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
        .task {
            tagManager.clearSelectedTags()
        }
        .sheet(isPresented: $showAddTagSheet) {
            AddProfileTagSheet { tag in
                tagManager.addTagToSelection(tag)
            }
        }
    }

    private func amount(_ request: PaymentRequestEntry) -> some View {
        let paymentDirection = request.paymentDirection

        return VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__payment_request_requested_amount"), textColor: .white64)
            if let sats = PaykitBitcoin.sats(request.amount) ?? PaykitBitcoin.satsRoundedUp(request.amount) {
                MoneyText(sats: Int(clamping: sats), unitType: .secondary, size: .caption,
                          symbol: true, color: .white64)
            }
            HStack(spacing: 16) {
                PaykitAmountText(amount: request.amount, size: .display, prefix: paymentDirection.amountPrefix)
                    .accessibilityIdentifier("PaymentRequestDetailsAmount")
                Spacer()
                if let paymentDirection {
                    CircularIcon(
                        icon: paymentDirection.icon,
                        iconColor: request.paymentColors.icon,
                        backgroundColor: request.paymentColors.background,
                        size: 48
                    )
                } else if let contact {
                    PubkyContactAvatar(contact: contact, size: 48)
                } else {
                    ContactAvatarLetter(source: request.counterparty, size: 48)
                }
            }
            BodyMText(request.statusText, textColor: .white64)
                .accessibilityIdentifier("PaymentRequestDetailsStatus")
        }
    }

    private func details(_ request: PaymentRequestEntry, createdAt: Date) -> some View {
        // As the arrow of a paid one. One nothing was paid for yet is purple.
        let iconColor = request.paymentDirection == nil ? Color.purpleAccent : request.paymentColors.icon

        return LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
            LabeledDetailCell(
                title: t("wallet__payment_request_date"),
                value: Self.dateFormatter.string(from: createdAt),
                icon: "calendar",
                iconColor: iconColor
            )
            LabeledDetailCell(
                title: t("wallet__payment_request_time"),
                value: Self.timeFormatter.string(from: createdAt),
                icon: "clock",
                iconColor: iconColor
            )
        }
    }

    private func counterparty(_ request: PaymentRequestEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__payment_request_contact").localizedUppercase, textColor: .white64)
            HStack(spacing: 12) {
                if let contact {
                    PubkyContactAvatar(contact: contact, size: 40)
                } else {
                    ContactAvatarLetter(source: request.counterparty, size: 40)
                }
                BodyMSBText(contact?.displayName ?? PubkyPublicKeyFormat.displayTruncated(request.counterparty))
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color.gray6)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .frame(maxWidth: .infinity, alignment: .leading)
            CustomDivider()
                .padding(.top, 8)
        }
    }

    private var tags: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__tags").localizedUppercase, textColor: .white64)
            TagsListView(
                tags: tagManager.selectedTagsArray,
                icon: .close,
                onAddTag: { showAddTagSheet = true },
                onTagDelete: tagManager.removeTagFromSelection,
                addButtonTestId: "PaymentRequestAddTag"
            )
            .padding(.bottom, 16)
            CustomDivider()
        }
    }

    private func actions(_ request: PaymentRequestEntry, actionable: PaykitIncomingRequest) -> some View {
        StackingButtons {
            CustomButton(
                title: t("wallet__payment_request_dismiss"),
                variant: .secondary,
                icon: Image("x-mark").resizable().frame(width: 16, height: 16),
                isDisabled: isOpening,
                isLoading: isDismissing
            ) {
                guard !isDismissing else { return }
                isDismissing = true
                defer { isDismissing = false }
                if await paymentRequests.dismiss(request, app: app, isShown: { isShown }), isShown {
                    navigation.navigateBack()
                }
            }
            .accessibilityIdentifier("PaymentRequestDetailsDismiss")

            if request.canPay {
                CustomButton(
                    title: t("common__pay"),
                    icon: Image("coins").resizable().frame(width: 16, height: 16),
                    isDisabled: isDismissing,
                    isLoading: isOpening
                ) {
                    tagManager.preserveSelectedTags(for: actionable.id)
                    paymentRequests.pay(actionable, app: app, sheets: sheets)
                }
                .accessibilityIdentifier("PaymentRequestDetailsPay")
            }
        }
        .padding(.bottom, 16)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("MMMMd")
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("Hm")
        return formatter
    }()
}
