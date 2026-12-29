import PhotosUI
import SwiftUI

struct CreateSubscriptionView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var wallet: WalletViewModel

    @Binding var draft: PaykitSubscriptionDraft
    let onEditAmount: () -> Void
    let onChooseRecipient: () -> Void

    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var entryConversion = PaykitAmountEntryConversion()
    @FocusState private var isNameFocused: Bool
    @FocusState private var isDescriptionFocused: Bool

    private var isLoadingIcon: Bool {
        selectedPhotoItem != nil
    }

    private var iconImage: UIImage? {
        draft.iconData.flatMap { UIImage(data: $0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("subscriptions__create_subscription"), topPadding: 28, bottomPadding: 22, dragIndicatorTopPadding: 8)

            ScrollViewReader { proxy in
                GeometryReader { geometry in
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 24) {
                            amount
                            frequency
                            acceptedPayments
                            name
                            HStack(alignment: .top, spacing: 16) {
                                description
                                customIcon
                            }
                            .id("SubscriptionDescription")
                        }
                        .padding(.bottom, 24)
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        CustomButton(
                            title: t("subscriptions__choose_recipient"),
                            isDisabled: draft.amount.atomic == 0 ||
                                draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                isLoadingIcon || acceptedEndpoints.isEmpty,
                            titleKerning: 0, titleLineHeight: 20
                        ) {
                            onChooseRecipient()
                        }
                        .buttonBottomPadding(isFocused: isNameFocused || isDescriptionFocused)
                        .accessibilityIdentifier("SubscriptionChooseRecipient")
                    }
                    .onChange(of: isDescriptionFocused ? geometry.size.height : nil) { _, focusedHeight in
                        if focusedHeight != nil {
                            withAnimation {
                                proxy.scrollTo("SubscriptionDescription", anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .modifier(SheetBackgroundModifier(base: .gray7, applyGradient: false))
        .preference(key: SheetBackgroundPreferenceKey.self, value: .gray7)
        .navigationBarHidden(true)
        .onChange(of: draft.name) { _, value in
            if value.count > 256 {
                draft.name = String(value.prefix(256))
            }
        }
        .onChange(of: draft.description) { _, value in
            if value.count > 1024 {
                draft.description = String(value.prefix(1024))
            }
        }
        .task(id: selectedPhotoItem) {
            await loadIcon(selectedPhotoItem)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("CreateSubscription")
    }

    private var amount: some View {
        VStack(alignment: .leading, spacing: 16) {
            CaptionMText(t("wallet__payment_request_amount").localizedUppercase, textColor: .white64, lineHeight: 18)
            Button(action: onEditAmount) {
                HStack(spacing: 8) {
                    if draft.amount.asset == .btc {
                        MoneyText(
                            sats: Int(clamping: draft.amount.atomic),
                            unitType: .primary,
                            size: .display,
                            symbol: true,
                            color: .textPrimary,
                            symbolColor: .textSecondary,
                            fillsWidth: false
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    } else {
                        PaykitAmountText(amount: draft.amount.wire, size: .display)
                    }
                    Image("pencil")
                        .resizable()
                        .frame(width: 24, height: 24)
                        .foregroundColor(.textPrimary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("SubscriptionEditAmount")
        }
    }

    private var availableEndpoints: [String] {
        PaykitPaymentRequestService.acceptedPaymentEndpointIdentifiers(
            canReceiveLightning: wallet.canReceiveLightning, isUsdtEnabled: settings.isUsdtEnabled
        )
    }

    private var acceptedEndpoints: [String] {
        PaykitRequestPricing.subscriptionEndpoints(
            requested: draft.amount.asset, available: availableEndpoints, selected: draft.acceptedPaymentEndpointIdentifiers
        )
    }

    private var acceptedPayments: some View {
        PaykitAcceptedMethods(
            title: t("subscriptions__accepted_payments"), available: availableEndpoints,
            selected: acceptedEndpoints, identifierPrefix: "Subscription"
        ) { option in
            let endpoints = option.endpoints(in: availableEndpoints)
            do {
                if draft.amount.asset != option.asset {
                    draft.amount = try entryConversion.converted(draft.amount, to: option.asset, rate: currency.paykitRate, at: Date())
                    draft.acceptedPaymentEndpointIdentifiers = endpoints
                } else {
                    let selected = acceptedEndpoints
                    draft.acceptedPaymentEndpointIdentifiers = endpoints.contains(where: selected.contains)
                        ? selected.filter { !endpoints.contains($0) }
                        : selected + endpoints.filter { !selected.contains($0) }
                }
            } catch {
                app.toast(type: .error, title: t("common__error"), description: t("wallet__payment_request_rate_unavailable"))
            }
        }
    }

    private var frequency: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("subscriptions__frequency").localizedUppercase, textColor: .white64, lineHeight: 18)
            SegmentedControl(
                selectedTab: $draft.frequency,
                tabItems: SubscriptionFrequency.allCases.map {
                    TabItem($0, accessibilityIdentifier: "Tab-\($0.unit)")
                },
                inactiveColor: .white.opacity(0.5), labelKerning: 0, labelLineHeight: 18
            )
        }
    }

    private var name: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("subscriptions__name").localizedUppercase, textColor: .white64, kerning: 1, lineHeight: 18)
            TextField(
                t("subscriptions__name_placeholder"),
                text: $draft.name,
                testIdentifier: "SubscriptionName",
                minContentHeight: 20
            )
            .kerning(0.4)
            .environment(\._lineHeightMultiple, 20 / (UIFont(name: Fonts.semiBold, size: 15)?.lineHeight ?? 20))
            .focused($isNameFocused)
        }
    }

    private var description: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("subscriptions__description").localizedUppercase, textColor: .white64, kerning: 1, lineHeight: 18)
            NoteTextEditor(
                text: $draft.description,
                placeholder: t("subscriptions__description_placeholder"),
                testIdentifier: "SubscriptionDescription",
                isFocused: $isDescriptionFocused,
                minHeight: 80,
                maxHeight: 80,
                backgroundColor: .white10,
                textKerning: 0.4, textLineHeight: 20
            )
        }
    }

    private var customIcon: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("subscriptions__custom_icon").localizedUppercase, textColor: .white64, kerning: 1, lineHeight: 18)
            PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                Group {
                    if let iconImage {
                        Image(uiImage: iconImage)
                            .resizable()
                            .scaledToFill()
                    } else {
                        SubscriptionDefaultIcon(size: 40)
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .padding(16)
                .background(Color.white10)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .disabled(isLoadingIcon)
            .accessibilityLabel(t("subscriptions__custom_icon_description"))
            .accessibilityIdentifier("SubscriptionIconPicker")
        }
    }

    private func loadIcon(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        defer {
            if selectedPhotoItem == item {
                selectedPhotoItem = nil
            }
        }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw PaykitRequestsError.requestUnavailable
            }
            try Task.checkCancellation()
            let compressed = try PaykitSubscriptionDraft.compressedIcon(data)
            guard selectedPhotoItem == item else { return }
            draft.iconData = compressed
        } catch is CancellationError {
            return
        } catch {
            app.toast(type: .error, title: t("common__error"), description: t("subscriptions__icon_error"))
        }
    }
}

struct SubscriptionAmountView: View {
    @EnvironmentObject private var settings: SettingsViewModel

    let initialAmount: PaykitAmount
    let onBack: () -> Void
    let onContinue: (PaykitAmount) -> Void

    var body: some View {
        PaymentRequestAmountView(
            initialDraft: PaykitPaymentRequestDraft(amount: initialAmount, note: "", expiresAt: .distantFuture),
            target: nil,
            onContinue: { onContinue($0.amount) },
            onBack: onBack,
            // Android tags this step PaymentRequest* on the subscription flow too; the journeys
            // share the vocabulary, so keep the odd-reading prefix rather than diverging.
            testIdentifierPrefix: "PaymentRequest",
            allowedAssets: settings.isUsdtEnabled ? [.btc, .usd] : [.btc]
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SubscriptionAmount")
    }
}

struct SubscriptionRecipientView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var network: NetworkMonitor
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var wallet: WalletViewModel

    @Binding var draft: PaykitSubscriptionDraft
    @Binding var selectedTarget: PaykitPaymentRequestTarget?
    /// The sheet's, so going back while the proposal goes out can't send it twice.
    @Binding var proposalSend: PaykitRequestSend?
    let onBack: () -> Void
    let onSent: (PaykitSubscription) -> Void

    var body: some View {
        PaykitRecipientPicker(
            selectedTarget: selectedTarget,
            onSelect: { selectedTarget = $0 },
            accessibilityIdentifier: "SubscriptionRecipient",
            testIdentifierPrefix: "Subscription",
            isLocked: proposalSend != nil
        ) {
            SheetHeader(
                title: t("subscriptions__choose_recipient"),
                showBackButton: true,
                action: AnyView(expirationMenu.disabled(proposalSend != nil)),
                onBack: {
                    if $proposalSend.leave() {
                        onBack()
                    }
                }
            )
        } footer: {
            CustomButton(
                title: t("subscriptions__propose_subscription"),
                isDisabled: selectedTarget == nil,
                isLoading: proposalSend != nil
            ) {
                await propose()
            }
            .padding(.bottom, 16)
            .accessibilityIdentifier("SubscriptionPropose")
        }
        .onDisappear { $proposalSend.leave() }
    }

    private var expirationMenu: some View {
        Menu {
            ForEach(PaymentRequestExpiration.allCases) { expiration in
                Button(expiration.description) {
                    let now = Date()
                    draft.expiresIn = expiration.date(from: now).timeIntervalSince(now)
                }
            }
        } label: {
            Image("timer-outline")
                .resizable()
                .frame(width: 18, height: 21)
                .frame(width: 24, height: 24, alignment: .top)
                .foregroundColor(.textPrimary)
        }
        .accessibilityLabel(t("wallet__payment_request_expires"))
        .accessibilityIdentifier("SubscriptionExpiration")
    }

    private func propose() async {
        guard let selectedTarget, proposalSend == nil else { return }
        let send = PaykitRequestSend()
        proposalSend = send
        defer { $proposalSend.end(send) }
        let tell: @MainActor (Error) -> Void = { [app] error in
            // A wipe or sign-out ended the send, or the user left before it was saved: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: send.isTold) else { return }
            Logger.error("Subscription not proposed: \(PaykitWalletService.describe(error))", context: "SubscriptionRecipientView")
            app.toast(error)
        }
        var draft = draft
        draft.acceptedPaymentEndpointIdentifiers = PaykitRequestPricing.subscriptionEndpoints(
            requested: draft.amount.asset,
            available: PaykitPaymentRequestService.acceptedPaymentEndpointIdentifiers(
                canReceiveLightning: wallet.canReceiveLightning, isUsdtEnabled: settings.isUsdtEnabled
            ),
            selected: draft.acceptedPaymentEndpointIdentifiers
        )
        do {
            let order = try await send.run(offline: network.offline, lateError: tell) { [draft] in
                try await PaykitWalletRequests.shared.sendSubscription(draft, to: selectedTarget.publicKey, as: send)
            }
            guard let order, let subscription = PaykitSubscription(order) else { return }
            onSent(subscription)
        } catch {
            tell(error)
        }
    }
}

struct SubscriptionProposalSentView: View {
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var sheets: SheetViewModel

    @State var subscription: PaykitSubscription

    private var contact: PubkyContact? {
        contactsManager.shownContact(subscription.counterparty)
    }

    var body: some View {
        let content = Self.content(for: subscription.deliveryStatus)
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t(content.title))
            GeometryReader { geometry in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        Image(content.image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 256, height: 256)
                            .frame(maxWidth: .infinity)
                            .accessibilityHidden(true)
                        DisplayText(t(content.headline), accentColor: .purpleAccent)
                            .padding(.bottom, content.description == nil ? 16 : 8)
                        if let description = content.description {
                            BodyMText(t(description), textColor: .white64)
                                .padding(.bottom, 16)
                        }
                        if let contact {
                            PubkyContactRow(contact: contact, verticalPadding: 16, showsDivider: false) {}
                                .padding(.horizontal, 16)
                                .background(Color.gray6)
                                .clipShape(RoundedRectangle(cornerRadius: 16))
                                .allowsHitTesting(false)
                        }
                        SubscriptionRow(
                            subscription: subscription,
                            now: Date(),
                            subtitle: SubscriptionFrequency.title(subscription.recurrence)
                        )
                        .padding(.top, 16)
                        Spacer().frame(height: 24)
                    }
                    .frame(minHeight: geometry.size.height, alignment: .bottom)
                }
            }
            CustomButton(title: t("common__ok")) {
                sheets.hideSheet(reason: "Subscription proposal created")
            }
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheetBackground()
        .navigationBarHidden(true)
        .allowSwipeBack(false)
        .accessibilityIdentifier("SubscriptionProposalSent")
        .task {
            // It shows as queued once Paykit has it, and as sent once the payer's inbox does.
            let changes = NotificationCenter.default.notifications(named: PaykitWalletRequests.changedNotification)
            await reload()
            for await _ in changes {
                await reload()
            }
        }
    }

    private func reload() async {
        let orders = try? await PaykitWalletRequests.shared.sentRequests()
        if let current = orders?.compactMap({ PaykitSubscription($0) }).first(where: { $0.id == subscription.id }) {
            subscription = current
        }
    }

    /// What the screen says and shows of a proposal. One that couldn't be delivered never reads as sent.
    static func content(for status: PaykitSubscription.DeliveryStatus?) -> PaymentRequestSentView.Content {
        switch status {
        case .sent:
            .init(
                title: "wallet__payment_request_sent_title", image: "check", headline: "subscriptions__proposal_sent_headline",
                description: "subscriptions__proposal_sent_description"
            )
        case .neverSent, .failed:
            .init(
                title: "subscriptions__subscription", image: "cross", headline: "settings__support__title_unsuccess",
                description: "wallet__payment_request_status_unavailable"
            )
        case .queued:
            .init(
                title: "subscriptions__proposal_queued_title", image: "hourglass", headline: "subscriptions__proposal_queued_headline",
                description: "subscriptions__proposal_queued_description"
            )
        case .sending, nil:
            .init(
                title: "subscriptions__subscription", image: "hourglass", headline: "subscriptions__proposal_sending_headline", description: nil
            )
        }
    }
}
