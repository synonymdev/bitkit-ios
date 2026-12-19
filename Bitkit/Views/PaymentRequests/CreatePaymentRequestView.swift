import Paykit
import SwiftUI

enum PaymentRequestExpiration: String, CaseIterable, CustomStringConvertible, Identifiable {
    case hour
    case day
    case week
    case month

    var id: String {
        rawValue
    }

    var description: String {
        switch self {
        case .hour: t("wallet__payment_request_expiry_hour")
        case .day: t("wallet__payment_request_expiry_day")
        case .week: t("wallet__payment_request_expiry_week")
        case .month: t("wallet__payment_request_expiry_month")
        }
    }

    func date(from date: Date) -> Date {
        switch self {
        case .hour: date.addingTimeInterval(60 * 60)
        case .day: date.addingTimeInterval(24 * 60 * 60)
        case .week: date.addingTimeInterval(7 * 24 * 60 * 60)
        case .month: Calendar.current.date(byAdding: .month, value: 1, to: date) ?? date.addingTimeInterval(30 * 24 * 60 * 60)
        }
    }
}

/// Where a requested payment can land: savings take an on-chain address, spending a Lightning invoice.
enum PaymentRequestRail: String, CaseIterable {
    case savings, spending

    var title: String {
        switch self {
        case .savings: t("lightning__savings")
        case .spending: t("lightning__spending")
        }
    }

    var color: Color {
        switch self {
        case .savings: .brandAccent
        case .spending: .purpleAccent
        }
    }
}

/// The endpoints a request from this wallet offers, each made fresh for the request when it is sent.
enum PaymentRequestEndpoints {
    /// A BOLT11 description holds at most 639 bytes; a longer note travels only as the request's payment reference.
    static let maxInvoiceDescriptionBytes = 639

    /// The rails a request for `sats` can offer. On-chain needs at least the dust limit, which payers refuse to go below.
    static func available(sats: UInt64, canReceiveLightning: Bool) -> [PaymentRequestRail] {
        PaymentRequestRail.allCases.filter { rail in
            switch rail {
            case .savings: sats >= UInt64(Env.dustLimit)
            case .spending: canReceiveLightning
            }
        }
    }

    /// An invoice for exactly `sats` that lives as long as the request, and a fresh on-chain address, for the chosen rails.
    static func build(
        sats: UInt64,
        note: String,
        expiresAt: Date,
        rails: [PaymentRequestRail],
        now: Date = Date(),
        invoice: (_ sats: UInt64, _ description: String, _ expirySecs: UInt32) async throws -> String,
        address: () async throws -> String
    ) async throws -> [ListEndpoint] {
        var endpoints: [ListEndpoint] = []
        if rails.contains(.spending) {
            let lifetime = max(60, expiresAt.timeIntervalSince(now).rounded(.up))
            let description = note.utf8.count <= maxInvoiceDescriptionBytes ? note : ""
            let bolt11 = try await invoice(sats, description, UInt32(min(lifetime, Double(UInt32.max))))
            endpoints.append(ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: bolt11))
        }
        if rails.contains(.savings) {
            let onchain = try await address()
            if let identifier = PaykitBitcoin.onchainIdentifier(address: onchain) {
                endpoints.append(ListEndpoint(identifier: identifier, payload: onchain))
            } else {
                Logger.warn("New address has no Paykit endpoint identifier", context: "PaymentRequestEndpoints")
            }
        }
        return endpoints
    }
}

/// Requests a payment from a contact: the amount, then a note, expiry and where it may be paid, then the sent request. As a
/// subscription it asks the amount each period instead, paid to this wallet's public endpoints.
struct CreatePaymentRequestView: View {
    private enum Step: Equatable {
        case amount
        case details
        case sent(UUID)
    }

    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var wallet: WalletViewModel

    let publicKey: String
    var isSubscription = false
    var host: PaykitRequestsHost = PaykitWalletRequests.shared

    @State private var step = Step.amount
    @State private var amountViewModel = AmountInputViewModel()
    @State private var sats: UInt64 = 0
    @State private var note = ""
    @State private var expiration = PaymentRequestExpiration.week
    @State private var frequency = SubscriptionFrequency.monthly
    @State private var excludedRails: Set<PaymentRequestRail> = []
    @State private var isSending = false
    @State private var sent: PaykitSentRequest?
    @State private var isShown = false
    @FocusState private var isNoteFocused: Bool

    private var contact: PubkyContact? {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }
    }

    private var contactName: String {
        contactsManager.shownName(publicKey)
    }

    private var availableRails: [PaymentRequestRail] {
        // As Receive decides: Spark makes the invoice when it can now, else the channels must take `sats` in.
        let canReceiveLightning = wallet.canReceiveWithSpark || ReceiveLiquidityDecision.canCreateLightningInvoice(
            hasReadyChannels: wallet.hasReadyChannels,
            inboundCapacitySats: wallet.totalReadyInboundLightningSats,
            invoiceAmountSats: sats > 0 ? sats : nil
        )
        return PaymentRequestEndpoints.available(sats: sats, canReceiveLightning: canReceiveLightning)
    }

    private var selectedRails: [PaymentRequestRail] {
        availableRails.filter { !excludedRails.contains($0) }
    }

    var body: some View {
        Group {
            switch step {
            case .amount:
                amountStep
            case .details:
                detailsStep
            case .sent:
                sentStep
            }
        }
        .navigationBarHidden(true)
        .interactiveDismissDisabled(isSending)
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
    }

    // MARK: Amount

    private var amountStep: some View {
        GeometryReader { geometry in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    SheetHeader(title: t("wallet__payment_request_amount"), showBackButton: true, action: AnyView(avatar(size: 24)))

                    NumberPadTextField(
                        viewModel: amountViewModel,
                        showEditButton: false,
                        isFocused: true,
                        testIdentifier: "PaymentRequestAmountField"
                    )

                    Spacer(minLength: 12)

                    HStack {
                        Spacer(minLength: 0)
                        NumberPadActionButton(
                            text: currency.primaryDisplay == .bitcoin ? "Bitcoin" : currency.selectedCurrency,
                            imageName: "arrow-up-down", color: .brandAccent
                        ) {
                            withAnimation { amountViewModel.togglePrimaryDisplay(currency: currency) }
                        }
                        .accessibilityIdentifier("PaymentRequestAmountUnit")
                    }
                    .padding(.bottom, 12)

                    CustomDivider()
                    NumberPad(type: amountViewModel.getNumberPadType(currency: currency), errorKey: amountViewModel.errorKey) { key in
                        amountViewModel.handleNumberPadInput(key, currency: currency)
                    }

                    CustomButton(title: t("common__continue"), isDisabled: amountViewModel.amountSats == 0) {
                        sats = amountViewModel.amountSats
                        step = .details
                    }
                    .accessibilityIdentifier("PaymentRequestAmountContinue")
                }
                .frame(minHeight: geometry.size.height, alignment: .top)
            }
        }
        // Inside the background, so the sheet's background runs edge to edge.
        .padding(.horizontal, 16)
        .sheetBackground()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("PaymentRequestAmount")
        .task {
            if sats > 0 {
                amountViewModel.updateFromSats(sats, currency: currency)
            }
        }
    }

    // MARK: Details

    private var detailsStep: some View {
        VStack(spacing: 0) {
            SheetHeader(
                title: isSubscription ? t("subscriptions__create_subscription") : t("wallet__payment_request"),
                showBackButton: !isSending,
                topPadding: 28,
                bottomPadding: 22,
                dragIndicatorTopPadding: 8,
                onBack: { step = .amount }
            )

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 32) {
                    amountSummary
                    noteInput
                    recipient
                    if isSubscription {
                        frequencyPicker
                    } else {
                        expirationPicker
                        acceptedRails
                    }
                }
                .padding(.bottom, 24)
            }

            CustomButton(
                title: isSubscription ? t("subscriptions__propose_subscription") : t("wallet__payment_request_send_request"),
                icon: Image("paper-plane-tilt").resizable().frame(width: 16, height: 16),
                isDisabled: !isSubscription && selectedRails.isEmpty,
                isLoading: isSending,
                titleKerning: 0,
                titleLineHeight: 20
            ) {
                await sendRequest()
            }
            .buttonBottomPadding(isFocused: isNoteFocused)
            .accessibilityIdentifier("PaymentRequestSend")
        }
        .padding(.horizontal, 16)
        .modifier(SheetBackgroundModifier(base: .gray7, applyGradient: false))
        .preference(key: SheetBackgroundPreferenceKey.self, value: .gray7)
        .disabled(isSending)
        // A swipe back mid-send would leave the screen while the request still goes out.
        .allowSwipeBack(!isSending)
        .onChange(of: note) { _, value in
            if value.count > 256 {
                note = String(value.prefix(256))
            }
        }
    }

    private var amountSummary: some View {
        VStack(alignment: .leading, spacing: 16) {
            CaptionMText(t("wallet__payment_request_amount"), textColor: .white64, lineHeight: 18)
            Button { step = .amount } label: {
                HStack(spacing: 16) {
                    MoneyText(
                        sats: Int(clamping: sats), unitType: .primary, size: .display,
                        symbol: true, color: .textPrimary, symbolColor: .textSecondary, fillsWidth: false
                    )
                    Image("pencil").resizable().frame(width: 24, height: 24).foregroundColor(.textPrimary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("PaymentRequestEditAmount")
        }
    }

    private var noteInput: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__note").localizedUppercase, textColor: .white64, kerning: 1, lineHeight: 18)
            NoteTextEditor(
                text: $note,
                placeholder: t("wallet__receive_note_placeholder"),
                testIdentifier: "PaymentRequestNote",
                isFocused: $isNoteFocused,
                minHeight: 20,
                maxHeight: 20,
                backgroundColor: .white10,
                textKerning: 0.4,
                textLineHeight: 20
            )
        }
    }

    private var recipient: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__payment_request_recipient").localizedUppercase, textColor: .white64, lineHeight: 18)
            recipientCard(note: note, status: nil)
        }
    }

    private var expirationPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__payment_request_expires").localizedUppercase, textColor: .white64, lineHeight: 18)
            SegmentedControl(
                selectedTab: $expiration,
                tabs: PaymentRequestExpiration.allCases,
                inactiveColor: .white.opacity(0.5),
                labelKerning: 0,
                labelLineHeight: 18
            )
        }
    }

    private var frequencyPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("subscriptions__frequency").localizedUppercase, textColor: .white64, lineHeight: 18)
            SegmentedControl(
                selectedTab: $frequency,
                tabs: SubscriptionFrequency.allCases,
                inactiveColor: .white.opacity(0.5),
                labelKerning: 0,
                labelLineHeight: 18
            )
        }
    }

    private var acceptedRails: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__payment_request_accepted_methods"), textColor: .white64, lineHeight: 18)
            WrappingHStack(spacing: 8) {
                ForEach(availableRails, id: \.self) { rail in
                    let isSelected = !excludedRails.contains(rail)
                    NumberPadActionButton(
                        text: rail.title,
                        trailingImageName: isSelected ? "x-mark" : "plus",
                        titleKerning: 1,
                        titleLineHeight: 18,
                        color: rail.color,
                        variant: .secondary
                    ) {
                        if isSelected {
                            excludedRails.insert(rail)
                        } else {
                            excludedRails.remove(rail)
                        }
                    }
                    .opacity(isSelected ? 1 : 0.5)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("PaymentRequestAccept-\(rail.rawValue)")
                }
            }
        }
    }

    private func sendRequest() async {
        guard !isSending else { return }
        isSending = true
        defer { isSending = false }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let expiresAt = expiration.date(from: Date())
        do {
            if isSubscription {
                let order = try await host.sendSubscription(to: publicKey, sats: sats, note: trimmedNote, frequency: frequency)
                // A screen closed meanwhile, as by a wipe or a sign-out, moves on no more.
                guard isShown else { return }
                sent = order
                step = .sent(order.id)
                return
            }
            let endpoints = try await PaymentRequestEndpoints.build(
                sats: sats,
                note: trimmedNote,
                expiresAt: expiresAt,
                rails: selectedRails,
                invoice: { sats, description, expirySecs in
                    try await wallet.createInvoice(amountSats: sats, note: description, expirySecs: expirySecs)
                },
                address: { try await ReceiveAddressReservationStore.shared.nextSavingsAddress() }
            )
            guard !endpoints.isEmpty else {
                app.toast(type: .error, title: t("common__error"))
                return
            }
            // The user left while the invoice or address was made: nothing is sent.
            guard isShown, !Task.isCancelled else { return }
            let order = try await host.sendRequest(to: publicKey, sats: sats, note: trimmedNote, expiresAt: expiresAt, endpoints: endpoints)
            // A screen closed meanwhile, as by a wipe or a sign-out, moves on no more.
            guard isShown else { return }
            sent = order
            step = .sent(order.id)
        } catch {
            // A wipe or sign-out ended the send, or the screen is gone: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: isShown) else { return }
            Logger.error("Failed to send payment request: \(error)", context: "CreatePaymentRequestView")
            app.toast(error)
        }
    }

    // MARK: Sent

    private var sentStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__payment_request_sent_title"))

            Spacer(minLength: 8)

            Image("check")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: UIScreen.main.bounds.width * 0.8, maxHeight: UIScreen.main.bounds.width * 0.8)
                .frame(maxWidth: .infinity)

            Spacer(minLength: 8)

            DisplayText(
                isSubscription ? t("subscriptions__proposal_sent_headline") : t("wallet__payment_request_sent_headline"),
                accentColor: .purpleAccent
            )
            .padding(.bottom, 8)

            BodyMText(
                isSubscription ? t("subscriptions__proposal_sent_description") : t("wallet__payment_request_sent_description"),
                textColor: .white64
            )
            .padding(.bottom, 32)

            CaptionMText(t("wallet__payment_request_recipient").localizedUppercase, textColor: .white64, lineHeight: 18)
                .padding(.bottom, 8)

            recipientCard(note: sent?.note ?? note, status: sent?.shownStatus())
                .accessibilityIdentifier("PaymentRequestSentCard")
                .padding(.bottom, 16)

            // This screen is pushed onto the contact's stack, so OK goes back to the contact.
            CustomButton(title: t("common__ok")) {
                navigation.navigateBack()
            }
            .accessibilityIdentifier("PaymentRequestSentOk")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 16)
        .sheetBackground()
        .allowSwipeBack(false)
        .accessibilityIdentifier("PaymentRequestSent")
        .task(id: sent?.id) {
            guard let id = sent?.id else { return }
            let changes = NotificationCenter.default.notifications(named: PaykitWalletRequests.changedNotification)
            // Read once after subscribing too: a change posted before this task started has no notification left.
            if let order = try? await host.sentRequests().first(where: { $0.id == id }) {
                sent = order
            }
            for await _ in changes {
                if let order = try? await host.sentRequests().first(where: { $0.id == id }) {
                    sent = order
                }
            }
        }
    }

    // MARK: Shared

    @ViewBuilder
    private func avatar(size: CGFloat) -> some View {
        if let contact {
            PubkyContactAvatar(contact: contact, size: size)
        } else {
            ContactAvatarLetter(source: publicKey, size: size)
        }
    }

    private func recipientCard(note: String, status: PaykitSentRequest.Status?) -> some View {
        HStack(spacing: 16) {
            avatar(size: 40)
            VStack(alignment: .leading, spacing: 0) {
                BodyMSBText(contactName, kerning: 0, lineHeight: 22)
                if let status {
                    CaptionBText(Self.statusText(status), textColor: .white64, kerning: 0, lineHeight: 18)
                        .accessibilityIdentifier("PaymentRequestStatus")
                } else if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    CaptionBText(note, textColor: .white64, kerning: 0, lineHeight: 18)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            MoneyCell(sats: Int(clamping: sats), prefix: "")
        }
        .padding(16)
        .background(Color.gray6)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    static func statusText(_ status: PaykitSentRequest.Status) -> String {
        switch status {
        case .sending: t("wallet__payment_request_sending")
        case .requested: t("wallet__payment_request_status_pending")
        case .accepted: t("wallet__payment_request_status_accepted")
        case .declined: t("wallet__payment_request_status_rejected")
        case .cancelled: t("wallet__payment_request_status_canceled")
        case .proofReceived: t("wallet__payment_request_status_proof_submitted")
        case .paid: t("wallet__payment_request_status_paid")
        case .failed: t("wallet__payment_request_status_unavailable")
        case .expired: t("wallet__payment_request_status_expired")
        }
    }
}

#Preview {
    CreatePaymentRequestView(publicKey: "pubkyz6MkhaXgBZDvotDkL5257faiztiGiC2QtKLGpbnnEGta2doK")
        .environmentObject(AppViewModel())
        .environmentObject(ContactsManager())
        .environmentObject(CurrencyViewModel())
        .environmentObject(NavigationViewModel())
        .environmentObject(WalletViewModel())
        .preferredColorScheme(.dark)
}
