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

    static func closest(to expiration: Date, from date: Date) -> PaymentRequestExpiration {
        allCases.min {
            abs($0.date(from: date).timeIntervalSince(expiration)) < abs($1.date(from: date).timeIntervalSince(expiration))
        } ?? .week
    }
}

/// The endpoints a request from this wallet offers, each made fresh for the request when it is sent.
enum PaymentRequestEndpoints {
    /// A BOLT11 description holds at most 639 bytes; a longer note travels only as the request's payment reference.
    static let maxInvoiceDescriptionBytes = 639

    /// The rails a request for `sats` can offer. On-chain needs at least the dust limit, which payers refuse to go below.
    /// `sats` is nil while no exchange rate tells them, and a request in bitcoin needs that rate for USDT. A rail that can't
    /// be priced is left out, unless none can: then all stay, and sending says that the rate is missing.
    static func available(sats: UInt64?, canPriceUsdt: Bool, canReceiveLightning: Bool, isUsdtEnabled: Bool) -> [PaykitPaymentOption] {
        let rails = PaykitPaymentOption.allCases.filter { option in
            switch option {
            case .savings: sats.map { $0 >= UInt64(Env.dustLimit) } ?? true
            case .spending: canReceiveLightning
            case .usdt: isUsdtEnabled
            }
        }
        let priced = rails.filter { $0 == .usdt ? canPriceUsdt : sats != nil }
        return priced.isEmpty ? rails : priced
    }

    /// The rails a request for `amount` can offer at the `market` rate. `canReceiveLightning` gets the sats it comes to.
    static func available(
        for amount: PaykitAmount, market: PaykitExchangeRate?, at date: Date, isUsdtEnabled: Bool, canReceiveLightning: (UInt64?) -> Bool
    ) -> [PaykitPaymentOption] {
        let sats = try? PaykitRequestPricing.sats(for: amount, market: market, at: date)
        let usdtRates = try? PaykitRequestPricing.rates(requested: amount.asset, endpoints: [PaykitUsdt.identifier], market: market, at: date)
        return available(
            sats: sats, canPriceUsdt: usdtRates != nil, canReceiveLightning: canReceiveLightning(sats), isUsdtEnabled: isUsdtEnabled
        )
    }

    /// Those of the `available` rails that a request offers: all, or the ones with an endpoint in `accepted`, which the user chose.
    static func offered(_ available: [PaykitPaymentOption], accepted: [String]?) -> [PaykitPaymentOption] {
        guard let accepted else { return available }
        return available.filter { !$0.endpoints(in: accepted).isEmpty }
    }

    /// Whether a request that starts as `draft` offers on-chain, by its amount once it has one. Until then any may follow.
    static func startsWithOnchain(_ draft: PaykitPaymentRequestDraft, market: PaykitExchangeRate?, at date: Date, isUsdtEnabled: Bool) -> Bool {
        let rails: [PaykitPaymentOption] = draft.amount.atomic == 0 ? [.savings] : available(
            for: draft.amount, market: market, at: date, isUsdtEnabled: isUsdtEnabled, canReceiveLightning: { _ in false }
        )
        return offered(rails, accepted: draft.acceptedPaymentEndpointIdentifiers).contains(.savings)
    }

    /// An invoice for exactly `sats` that lives as long as the request, a fresh on-chain address and this wallet's USDT address,
    /// for the chosen rails. Once the send is cancelled no further one is made.
    static func build(
        sats: UInt64,
        note: String,
        expiresAt: Date,
        rails: [PaykitPaymentOption],
        now: Date = Date(),
        invoice: (_ sats: UInt64, _ description: String, _ expirySecs: UInt32) async throws -> String,
        address: () async throws -> String,
        usdtAddress: () async throws -> String
    ) async throws -> [ListEndpoint] {
        var endpoints: [ListEndpoint] = []
        if rails.contains(.spending) {
            let lifetime = max(60, expiresAt.timeIntervalSince(now).rounded(.up))
            let text = invoiceText(note)
            let description = text.utf8.count <= maxInvoiceDescriptionBytes ? text : ""
            let bolt11 = try await made { try await invoice(sats, description, UInt32(min(lifetime, Double(UInt32.max)))) }
            endpoints.append(ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: bolt11))
        }
        if rails.contains(.savings) {
            let onchain = try await made(address)
            if let identifier = PaykitBitcoin.onchainIdentifier(address: onchain) {
                endpoints.append(ListEndpoint(identifier: identifier, payload: onchain))
            } else {
                Logger.warn("New address has no Paykit endpoint identifier", context: "PaymentRequestEndpoints")
            }
        }
        if rails.contains(.usdt) {
            try await endpoints.append(ListEndpoint(identifier: PaykitUsdt.identifier, payload: made(usdtAddress)))
        }
        return endpoints
    }

    /// `note` as the request's invoice describes it: some invoice services refuse a text with characters that don't print. Each
    /// control character, line break and space of any kind becomes an ordinary space; invisible ones are left out, so an emoji
    /// joined from several shows as those.
    static func invoiceText(_ note: String) -> String {
        var text = String.UnicodeScalarView()
        for scalar in note.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .spaceSeparator, .lineSeparator, .paragraphSeparator: text.append(" ")
            case .format, .privateUse, .unassigned: continue
            default: text.append(scalar)
            }
        }
        return String(text)
    }

    /// Whether an invoice's `description` says something else than its request's `note`, as typed or as the invoice carries it.
    static func saysSomethingElse(_ description: String, than note: String?) -> Bool {
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let note else { return true }
        return text != note && text != invoiceText(note).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func made(_ payload: () async throws -> String) async throws -> String {
        do {
            let made = try await payload()
            try Task.checkCancellation()
            return made
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PaymentRequestEndpointError(cause: error)
        }
    }
}

/// An invoice or address the request offers couldn't be made, as without a connection. Its own text is a raw detail.
struct PaymentRequestEndpointError: LocalizedError {
    let cause: Error

    var errorDescription: String? {
        t("other__try_again")
    }
}

extension Binding where Value == PaykitRequestSend? {
    /// The user leaves the screen that sends. Returns whether they can go back to what they entered: not once the order is saved, as
    /// the sheet then goes on to the screen that says so.
    @discardableResult
    func leave() -> Bool {
        guard wrappedValue?.leave() != false else { return false }
        wrappedValue = nil
        return true
    }

    /// `send` is over. The user can have left it and sent again since, which goes on.
    func end(_ send: PaykitRequestSend) {
        guard wrappedValue === send else { return }
        wrappedValue = nil
    }
}

struct RequestOrPayView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let publicKey: String
    let presentationID: UUID
    let isCurrentRoute: () -> Bool
    let onRequest: (PaykitPaymentRequestTarget) -> Void

    private static let minIllustrationHeight: CGFloat = 72

    @State private var dismissalProbe = SheetDismissalProbe()
    @State private var payTask: Task<Void, Never>?

    private var isPayLoading: Bool {
        payTask != nil
    }

    private var target: PaykitPaymentRequestTarget? {
        contactsManager.paymentRequestTarget(publicKey: publicKey)
    }

    private var contactName: String {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }?.displayName
            ?? PubkyPublicKeyFormat.displayTruncated(publicKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__payment_request_or_pay"))

            // The illustration shrinks on small screens and hides when too little room is left; when the copy
            // still does not fit, it scrolls so the actions below stay on screen.
            ViewThatFits(in: .vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    illustration
                        .frame(minHeight: 0, idealHeight: 0, maxHeight: 256)
                        .frame(maxHeight: .infinity)
                        .layoutPriority(-1)

                    introduction
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                }

                ScrollView {
                    introduction
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)

            let buttonLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 16))
                : AnyLayout(HStackLayout(spacing: 16))
            buttonLayout {
                CustomButton(
                    title: t("common__pay"),
                    variant: .secondary,
                    icon: Image("arrow-up").resizable().frame(width: 16, height: 16),
                    isDisabled: !PaykitFeatureFlags.canPayWithoutRequest,
                    isLoading: isPayLoading
                ) {
                    guard payTask == nil else { return }
                    let task = Task { await payContact() }
                    payTask = task
                    await task.value
                    payTask = nil
                }
                .accessibilityIdentifier("RequestOrPayPay")
                CustomButton(
                    title: t("wallet__payment_request_request"),
                    icon: Image("arrow-down").resizable().frame(width: 16, height: 16),
                    isDisabled: target == nil || isPayLoading
                ) {
                    if !isPayLoading, let target {
                        onRequest(target)
                    }
                }
                .accessibilityIdentifier("RequestOrPayRequest")
            }
        }
        .padding(.horizontal, 16)
        .sheetBackground()
        .navigationBarHidden(true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("RequestOrPaySheet")
        .background {
            SheetPresentationObserver(controller: dismissalProbe)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .modifier(PayAgainAlert(presentationID: presentationID))
        .task { contactsManager.refreshPaymentRequestReach() }
        .onDisappear {
            payTask?.cancel()
        }
    }

    private var illustration: some View {
        GeometryReader { geometry in
            if geometry.size.height >= Self.minIllustrationHeight {
                Image("coin-stack-4")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        .accessibilityHidden(true)
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 0) {
            DisplayText(t("wallet__payment_request_or_pay_headline"), accentColor: .purpleAccent)
                .padding(.bottom, 8)
            BodyMText(
                t("wallet__payment_request_or_pay_description", variables: ["contact": contactName]),
                textColor: .white64
            )
        }
        .padding(.top, 24)
        .padding(.bottom, 24)
    }

    private func payContact() async {
        let isBeforeLock = app.lockCheck()
        let presentationID = presentationID
        let isCurrentRoute = isCurrentRoute
        await PaymentNavigationHelper.openPrivateContactPayment(
            publicKey: publicKey,
            app: app,
            currency: currency,
            settings: settings,
            alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats,
            isCurrent: { [weak sheets, weak dismissalProbe] in
                guard let sheets, let dismissalProbe else { return false }
                return isBeforeLock() && isCurrentRoute() && dismissalProbe.canOpenPayment(in: sheets, presentationID: presentationID)
            },
            resolvePayment: { try await PaykitContactPayment.resolve(publicKey, includesUsdt: settings.isUsdtEnabled, agreed: $0) }
        ) { route, context in
            let discard = { app.discardContactPaymentPreparation(id: context.id) }
            sheets.hideSheetBeforePerforming(reason: "Opening contact payment", onDiscard: discard) {
                guard isBeforeLock(), app.ownsContactPaymentContext(context) else {
                    discard()
                    return
                }
                sheets.showSheet(.send, data: SendConfig(view: route))
            }
        }
    }
}

struct SheetPresentationObserver: UIViewControllerRepresentable {
    let controller: SheetDismissalProbe

    func makeUIViewController(context _: Context) -> SheetDismissalProbe {
        controller
    }

    func updateUIViewController(_: SheetDismissalProbe, context _: Context) {}
}

final class SheetDismissalProbe: UIViewController {
    /// Whether another sheet or an alert is shown over the one this is in, also while it opens or closes.
    var isCovered: Bool {
        presentedViewController != nil
    }

    /// The host can already be dismissing while SwiftUI still has the sheet item and hasn't called onDisappear.
    func canOpenPayment(in sheets: SheetViewModel, presentationID: UUID) -> Bool {
        guard sheets.activeSheetConfiguration?.presentationID == presentationID, viewIfLoaded?.window != nil else { return false }
        return !sequence(first: self as UIViewController, next: { $0.parent }).contains { $0.isBeingDismissed }
    }
}

struct PaymentRequestRecipientView: View {
    let onSelect: (PaykitPaymentRequestTarget) -> Void

    var body: some View {
        PaykitRecipientPicker(
            selectedTarget: nil,
            onSelect: onSelect,
            accessibilityIdentifier: "PaymentRequestRecipient",
            testIdentifierPrefix: "PaymentRequest"
        ) {
            SheetHeader(title: t("wallet__payment_request_choose_recipient"), showBackButton: true)
        } footer: {
            EmptyView()
        }
    }
}

/// What the recipient picker shows instead of recipients; nil when it has some to list.
/// A failed check with a search that filtered out known recipients is a plain no-match.
enum PaykitRecipientEmptyState: Equatable {
    case loading
    case failed
    case unavailable
    case noMatch

    init?(hasRecipients: Bool, hasEligibleTargets: Bool, query: String, status: PaykitPaymentRequestTargetsStatus) {
        if hasRecipients {
            return nil
        }
        let isSearching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch status {
        case .loading: self = .loading
        case .failed: self = isSearching && hasEligibleTargets ? .noMatch : .failed
        case .loaded: self = isSearching ? .noMatch : .unavailable
        }
    }
}

struct PaykitRecipientPicker<Header: View, Footer: View>: View {
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager

    let selectedTarget: PaykitPaymentRequestTarget?
    let onSelect: (PaykitPaymentRequestTarget) -> Void
    let accessibilityIdentifier: String
    let testIdentifierPrefix: String
    var isLocked = false
    @ViewBuilder let header: () -> Header
    @ViewBuilder let footer: () -> Footer

    @State private var recipientQuery = ""

    private var recipientTargets: [PaykitPaymentRequestTarget] {
        contactsManager.paymentRequestTargets
            .filter { target in
                let query = recipientQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                return query.isEmpty
                    || target.publicKey.localizedCaseInsensitiveContains(query)
                    || displayName(for: target).localizedCaseInsensitiveContains(query)
            }
            .sorted {
                displayName(for: $0).localizedCaseInsensitiveCompare(displayName(for: $1)) == .orderedAscending
            }
    }

    var body: some View {
        VStack(spacing: 0) {
            header()

            recipientInput
                .padding(.bottom, 32)
                .disabled(isLocked)

            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    CaptionMText(t("contacts__nav_title").localizedUppercase, textColor: .white64, lineHeight: 18)
                        .padding(.bottom, 16)
                    CustomDivider()
                    switch PaykitRecipientEmptyState(
                        hasRecipients: !recipientTargets.isEmpty,
                        hasEligibleTargets: !contactsManager.paymentRequestTargets.isEmpty,
                        query: recipientQuery,
                        status: contactsManager.paymentRequestTargetsStatus(isSignInDeferred: pubkyProfile.isProfileSignInDeferred)
                    ) {
                    case nil:
                        EmptyView()
                    case .loading:
                        ActivityIndicator(size: 32)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                            .accessibilityIdentifier("\(testIdentifierPrefix)RecipientLoading")
                    case .failed:
                        emptyMessage("wallet__payment_request_recipient_failed")
                            .accessibilityIdentifier("\(testIdentifierPrefix)RecipientFailed")
                    case .unavailable:
                        emptyMessage("wallet__payment_request_recipient_unavailable")
                            .accessibilityIdentifier("\(testIdentifierPrefix)RecipientUnavailable")
                    case .noMatch:
                        emptyMessage("wallet__payment_request_recipient_no_match")
                            .accessibilityIdentifier("\(testIdentifierPrefix)RecipientUnavailable")
                    }
                    ForEach(recipientTargets) { target in
                        recipientRow(target)
                    }
                }
            }
            .disabled(isLocked)

            footer()
        }
        .padding(.horizontal, 16)
        .sheetBackground()
        .navigationBarHidden(true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifier)
        .task(id: contactsManager.contacts.map(\.publicKey)) { contactsManager.refreshPaymentRequestReach() }
    }

    private func emptyMessage(_ key: String) -> some View {
        BodyMText(t(key), textColor: .white64)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, 24)
    }

    private var recipientInput: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__payment_request_recipient").localizedUppercase, textColor: .white64, lineHeight: 18)

            HStack(spacing: 8) {
                TextField(
                    t("wallet__payment_request_enter_pubky"),
                    text: $recipientQuery,
                    backgroundColor: .clear,
                    testIdentifier: "\(testIdentifierPrefix)RecipientFilter",
                    contentPadding: 0
                )
                .frame(minHeight: 20)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)

                Button {
                    if let clipboard = UIPasteboard.general.string {
                        recipientQuery = PubkyPublicKeyFormat.bounded(clipboard)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image("clipboard")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                            .accessibilityHidden(true)
                        CaptionBText(t("common__paste"), textColor: .textPrimary)
                    }
                    .padding(.horizontal, 8)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(testIdentifierPrefix)RecipientPaste")
            }
            .padding(16)
            .background(Color.white10)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func contact(for target: PaykitPaymentRequestTarget) -> PubkyContact? {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, target.publicKey) }
    }

    private func displayName(for target: PaykitPaymentRequestTarget) -> String {
        contact(for: target)?.displayName ?? target.publicKey
    }

    @ViewBuilder
    private func recipientRow(_ target: PaykitPaymentRequestTarget) -> some View {
        if let contact = contact(for: target) {
            PubkyContactRow(contact: contact, verticalPadding: 24, isSelected: selectedTarget == target) {
                onSelect(target)
            }
            .accessibilityIdentifier("\(testIdentifierPrefix)Contact\(contact.publicKey)")
        } else {
            Button {
                onSelect(target)
            } label: {
                HStack(spacing: 16) {
                    ContactAvatarLetter(source: target.publicKey, size: 48)
                    BodyMSBText(PubkyPublicKeyFormat.displayTruncated(target.publicKey))
                    Spacer()
                    if selectedTarget == target {
                        Image("check-mark")
                            .resizable()
                            .frame(width: 24, height: 24)
                            .foregroundColor(.brandAccent)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.vertical, 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("\(testIdentifierPrefix)Target-\(target.id)")
            CustomDivider()
        }
    }
}

struct PaymentRequestAmountView: View {
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var currency: CurrencyViewModel

    let initialDraft: PaykitPaymentRequestDraft
    let target: PaykitPaymentRequestTarget?
    let onContinue: (PaykitPaymentRequestDraft) -> Void
    var onBack: (() -> Void)?
    var testIdentifierPrefix = "PaymentRequest"
    var allowedAssets: [PaykitAsset] = [.btc, .usd]

    @State private var amountViewModel = AmountInputViewModel()
    @State private var asset: PaykitAsset = .btc
    @State private var dollarAmount = ""
    @State private var conversionError = false
    @State private var didLoadAmount = false
    @State private var entryConversion = PaykitAmountEntryConversion()

    private var amount: PaykitAmount? {
        asset == .btc ? PaykitAmount(asset: .btc, atomic: amountViewModel.amountSats) : try? parsePaykitAmountInput(asset: .usd, value: dollarAmount)
    }

    private var nextAsset: PaykitAsset? {
        allowedAssets.first { $0 != asset }
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        SheetHeader(
                            title: t("wallet__payment_request_amount"),
                            showBackButton: true,
                            action: target == nil ? nil : AnyView(targetAvatar),
                            onBack: onBack
                        )

                        ZStack(alignment: .bottomLeading) {
                            NumberPadTextField(viewModel: amountViewModel, showEditButton: false, isFocused: true,
                                               testIdentifier: "\(testIdentifierPrefix)AmountField")
                                .opacity(asset == .btc ? 1 : 0)
                                .accessibilityHidden(asset != .btc)
                            if asset == .usd {
                                NumberPadAmountText(value: dollarAmount.isEmpty ? "0" : dollarAmount, symbol: "$")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityIdentifier("\(testIdentifierPrefix)AmountField")
                            }
                        }

                        Spacer(minLength: 12)

                        amountControls(showUnit: allowedAssets.contains(.btc))
                            .hidden()
                            .overlay(alignment: .topTrailing) {
                                amountControls(showUnit: asset == .btc)
                            }
                            .padding(.bottom, 12)

                        if conversionError {
                            BodySText(t("wallet__payment_request_rate_unavailable"), textColor: .white64)
                        }
                        CustomDivider()
                            .accessibilityIdentifier("\(testIdentifierPrefix)AmountDivider")
                        NumberPad(
                            type: asset == .usd ? .decimal : amountViewModel.getNumberPadType(currency: currency),
                            errorKey: amountViewModel.errorKey
                        ) { key in
                            entryConversion.reset()
                            if asset == .usd {
                                dollarAmount = NumberPadInputHandler.handleInput(
                                    key: key,
                                    current: dollarAmount,
                                    maxLength: 16,
                                    maxDecimals: 2
                                )
                            } else {
                                amountViewModel.handleNumberPadInput(key, currency: currency)
                            }
                        }
                    }
                    .frame(minHeight: geometry.size.height, alignment: .top)
                }
            }

            // Outside the scrolled part, so large text never moves it below the screen.
            CustomButton(title: t("common__continue"), isDisabled: !allowedAssets.contains(asset) || (amount?.atomic ?? 0) == 0) {
                guard allowedAssets.contains(asset), let amount else { return }
                onContinue(
                    PaykitPaymentRequestDraft(
                        amount: amount, acceptedPaymentEndpointIdentifiers: initialDraft.acceptedPaymentEndpointIdentifiers,
                        note: initialDraft.note,
                        expiresAt: initialDraft.expiresAt
                    )
                )
            }
            .accessibilityIdentifier("\(testIdentifierPrefix)AmountContinue")
        }
        .padding(.horizontal, 16)
        .sheetBackground()
        .navigationBarHidden(true)
        .onAppear {
            guard let target, PaymentRequestEndpoints.startsWithOnchain(
                initialDraft, market: currency.paykitRate, at: Date(), isUsdtEnabled: Env.isUsdtEnabled && UsdtPreference.isEnabled()
            ) else { return }
            ReceiveAddressReservationStore.prepareRequestAddressForWallet(for: target.publicKey)
        }
        .task {
            guard !didLoadAmount else { return }
            didLoadAmount = true
            asset = initialDraft.amount.asset == .btc ? .btc : .usd
            guard allowedAssets.contains(asset) else {
                asset = allowedAssets.first ?? .btc
                return
            }
            if asset == .btc {
                amountViewModel.updateFromSats(initialDraft.amount.atomic, currency: currency)
            } else {
                dollarAmount = initialDraft.amount.atomic == 0 ? "" : initialDraft.amount.inputValue
            }
        }
    }

    private func amountControls(showUnit: Bool) -> some View {
        HStack {
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { amountActions(showUnit: showUnit) }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .trailing, spacing: 8) { amountActions(showUnit: showUnit) }
            }
        }
    }

    @ViewBuilder
    private func amountActions(showUnit: Bool) -> some View {
        NumberPadActionButton(
            text: asset.rawValue.uppercased(),
            imageName: nextAsset == nil ? nil : "arrow-up-down",
            titleKerning: 1, titleLineHeight: 18, color: .brandAccent,
            disabled: nextAsset == nil
        ) {
            guard let nextAsset else { return }
            do {
                let converted = try entryConversion.converted(amount, to: nextAsset, rate: currency.paykitRate, at: Date())
                if nextAsset == .usd {
                    dollarAmount = converted.atomic == 0 ? "" : converted.inputValue
                } else {
                    amountViewModel.updateFromSats(converted.atomic, currency: currency)
                }
                asset = nextAsset
                conversionError = false
            } catch { conversionError = true }
        }
        .accessibilityIdentifier("\(testIdentifierPrefix)DenominationToggle")
        if showUnit {
            NumberPadActionButton(
                text: currency.primaryDisplay == .bitcoin ? "Bitcoin" : currency.selectedCurrency,
                imageName: "arrow-up-down", color: .brandAccent
            ) {
                withAnimation { amountViewModel.togglePrimaryDisplay(currency: currency) }
            }
            .accessibilityIdentifier("\(testIdentifierPrefix)AmountUnit")
        }
    }

    @ViewBuilder
    private var targetAvatar: some View {
        if let target {
            if let contact = contactsManager.contacts.first(where: { PubkyPublicKeyFormat.matches($0.publicKey, target.publicKey) }) {
                PubkyContactAvatar(contact: contact, size: 24)
            } else {
                ContactAvatarLetter(source: target.publicKey, size: 24)
            }
        }
    }
}

struct PaymentRequestDetailsView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var network: NetworkMonitor
    @EnvironmentObject private var wallet: WalletViewModel
    @Environment(\.dismiss) private var dismiss

    let initialDraft: PaykitPaymentRequestDraft
    let target: PaykitPaymentRequestTarget
    /// The sheet's, as the user can go back while the request goes out.
    @Binding var requestSend: PaykitRequestSend?
    let onEditAmount: (PaykitPaymentRequestDraft) -> Void
    let onSent: (PaykitSentRequest) -> Void
    var host: PaykitRequestsHost = PaykitWalletRequests.shared

    @State private var note = ""
    @State private var restrictedEndpoints: [String]?
    @State private var expiration = PaymentRequestExpiration.week
    @FocusState private var isNoteFocused: Bool

    private var contact: PubkyContact? {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, target.publicKey) }
    }

    var body: some View {
        // The ways to be paid as this screen shows them: Send may leave one out, never add one.
        let shown = selectedEnabledEndpoints
        return VStack(spacing: 0) {
            SheetHeader(title: t("wallet__payment_request"), showBackButton: true, topPadding: 28, bottomPadding: 22, dragIndicatorTopPadding: 8) {
                if $requestSend.leave() {
                    dismiss()
                }
            }

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 32) {
                    amount
                    noteInput
                    recipient
                    expirationPicker
                    acceptedMethods
                }
                .padding(.bottom, 24)
            }
            .disabled(requestSend != nil)

            CustomButton(
                title: t("wallet__payment_request_send_request"),
                icon: Image("paper-plane-tilt").resizable().frame(width: 16, height: 16),
                isDisabled: shown.isEmpty,
                isLoading: requestSend != nil,
                titleKerning: 0, titleLineHeight: 20
            ) {
                await sendRequest(shown: shown)
            }
            .buttonBottomPadding(isFocused: isNoteFocused)
            .accessibilityIdentifier("PaymentRequestSend")
        }
        .padding(.horizontal, 16)
        .modifier(SheetBackgroundModifier(base: .gray7, applyGradient: false))
        .preference(key: SheetBackgroundPreferenceKey.self, value: .gray7)
        .navigationBarHidden(true)
        .onDisappear { $requestSend.leave() }
        .task {
            restrictedEndpoints = initialDraft.acceptedPaymentEndpointIdentifiers
            note = initialDraft.note
            if initialDraft.expiresAt > Date() {
                expiration = .closest(to: initialDraft.expiresAt, from: Date())
            }
            prepareAddress()
        }
        .onChange(of: offeredOptions.contains(.savings)) { prepareAddress() }
        .onChange(of: note) { _, value in
            // A return at the end closes the keyboard, which drops it.
            guard value.last != "\n" || !isNoteFocused else { return }
            let kept = PaykitPaymentReference.entered(value)
            if !kept.unicodeScalars.elementsEqual(value.unicodeScalars) {
                note = kept
            }
        }
    }

    private var amount: some View {
        VStack(alignment: .leading, spacing: 16) {
            CaptionMText(t("wallet__payment_request_amount"), textColor: .white64, lineHeight: 18)
            Button { onEditAmount(currentDraft) } label: {
                HStack(spacing: 16) {
                    if initialDraft.amount.asset == .btc {
                        MoneyText(sats: Int(clamping: initialDraft.amount.atomic), unitType: .primary, size: .display,
                                  symbol: true, color: .textPrimary, symbolColor: .textSecondary, fillsWidth: false)
                    } else {
                        PaykitAmountText(amount: initialDraft.amount.wire, size: .display)
                    }
                    Image("pencil").resizable().frame(width: 24, height: 24).foregroundColor(.textPrimary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("PaymentRequestEditAmount")
        }
    }

    private var enabledOptions: [PaykitPaymentOption] {
        PaymentRequestEndpoints.available(
            for: initialDraft.amount, market: currency.paykitRate, at: Date(), isUsdtEnabled: Env.isUsdtEnabled && UsdtPreference.isEnabled()
        ) { sats in
            // As Receive decides: Spark makes the invoice when it can now, else the channels must take `sats` in.
            wallet.canReceiveWithSpark || ReceiveLiquidityDecision.canCreateLightningInvoice(
                hasReadyChannels: wallet.hasReadyChannels,
                inboundCapacitySats: wallet.totalReadyInboundLightningSats,
                invoiceAmountSats: sats.flatMap { $0 > 0 ? $0 : nil }
            )
        }
    }

    private var enabledEndpoints: [String] {
        let all = PaykitPaymentRequestService.acceptedPaymentEndpointIdentifiers(canReceiveLightning: true, isUsdtEnabled: true)
        return enabledOptions.flatMap { $0.endpoints(in: all) }
    }

    private var selectedEnabledEndpoints: [String] {
        enabledEndpoints.filter { restrictedEndpoints?.contains($0) ?? true }
    }

    /// The rails the request offers when it is sent.
    private var offeredOptions: [PaykitPaymentOption] {
        PaymentRequestEndpoints.offered(enabledOptions, accepted: restrictedEndpoints)
    }

    /// One already made on the amount screen stays.
    private func prepareAddress() {
        guard offeredOptions.contains(.savings) else { return }
        ReceiveAddressReservationStore.prepareRequestAddressForWallet(for: target.publicKey)
    }

    private var acceptedMethods: some View {
        PaykitAcceptedMethods(
            title: t("wallet__payment_request_accepted_methods"), available: enabledEndpoints,
            selected: selectedEnabledEndpoints, identifierPrefix: "PaymentRequest"
        ) { option in
            let endpoints = option.endpoints(in: enabledEndpoints)
            let selected = selectedEnabledEndpoints
            restrictedEndpoints = endpoints.contains(where: selected.contains)
                ? selected.filter { !endpoints.contains($0) }
                : selected + endpoints.filter { !selected.contains($0) }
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
                textKerning: 0.4, textLineHeight: 20
            )
        }
    }

    private var recipient: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__payment_request_recipient").localizedUppercase, textColor: .white64, lineHeight: 18)
            HStack(spacing: 16) {
                if let contact {
                    PubkyContactAvatar(contact: contact, size: 40)
                } else {
                    ContactAvatarLetter(source: target.publicKey, size: 40)
                }
                VStack(alignment: .leading, spacing: 0) {
                    BodyMSBText(contact?.displayName ?? PubkyPublicKeyFormat.displayTruncated(target.publicKey),
                                kerning: 0, lineHeight: 22)
                    if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        CaptionBText(note, textColor: .white64, kerning: 0, lineHeight: 18)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if initialDraft.amount.asset == .btc {
                    MoneyCell(sats: Int(clamping: initialDraft.amount.atomic), prefix: "")
                } else {
                    PaykitAmountText(amount: initialDraft.amount.wire)
                }
            }
            .padding(16)
            .background(Color.gray6)
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }

    private var expirationPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(t("wallet__payment_request_expires").localizedUppercase, textColor: .white64, lineHeight: 18)
            SegmentedControl(selectedTab: $expiration, tabs: PaymentRequestExpiration.allCases,
                             inactiveColor: .white.opacity(0.5), labelKerning: 0, labelLineHeight: 18)
        }
    }

    private var currentDraft: PaykitPaymentRequestDraft {
        PaykitPaymentRequestDraft(
            amount: initialDraft.amount, acceptedPaymentEndpointIdentifiers: restrictedEndpoints,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            expiresAt: expiration.date(from: Date())
        )
    }

    private func sendRequest(shown: [String]) async {
        guard requestSend == nil else { return }
        let send = PaykitRequestSend()
        requestSend = send
        defer { $requestSend.end(send) }
        let tell: @MainActor (Error) -> Void = { [app] error in
            // A wipe or sign-out ended the send, or the user left before it was saved: nothing to report. Any other end is told, also
            // once the sheet is closed.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: send.isTold) else { return }
            Logger.error("Failed to send payment request: \(error)", context: "PaymentRequestDetailsView")
            app.toast(error)
        }
        let draft = currentDraft
        let selected = selectedEnabledEndpoints.filter { shown.contains($0) }
        do {
            let rails = PaymentRequestEndpoints.offered(enabledOptions, accepted: selected)
            // One rate and one time for the invoice and the terms, so that both ask for the same sats.
            let market = currency.paykitRate
            let quotedAt = Date()
            let sats = rails.contains(where: { $0 != .usdt })
                ? try PaykitRequestPricing.sats(for: draft.amount, market: market, at: quotedAt)
                : 0
            let rates = try PaykitRequestPricing.rates(for: draft.amount, sats: sats, endpoints: selected, market: market, at: quotedAt)
            let request = try await send.run(offline: network.offline, lateError: tell) {
                let endpoints = try await PaymentRequestEndpoints.build(
                    sats: sats,
                    note: draft.note,
                    expiresAt: draft.expiresAt,
                    rails: rails,
                    invoice: { sats, description, expirySecs in
                        try await wallet.createInvoice(amountSats: sats, note: description, expirySecs: expirySecs)
                    },
                    address: { try await ReceiveAddressReservationStore.shared.newRequestAddress(for: target.publicKey) },
                    usdtAddress: { try await PaykitUsdtLiveRail.shared.ownAddress() }
                )
                guard !endpoints.isEmpty else { return nil }
                return try await host.sendRequest(
                    to: target.publicKey,
                    offer: PaykitRequestOffer(price: draft.amount, sats: sats, endpoints: endpoints, rates: rates),
                    note: draft.note,
                    expiresAt: draft.expiresAt,
                    as: send
                )
            }
            guard let request else {
                guard send.isTold else { return }
                app.toast(type: .error, title: t("common__error"))
                return
            }
            await SwipeBackState.swipeEnded()
            onSent(request)
        } catch {
            tell(error)
        }
    }
}

struct PaymentRequestSentView: View {
    @EnvironmentObject private var sheets: SheetViewModel

    @Environment(PaymentRequestsModel.self) private var paymentRequests

    let sentRequest: PaykitSentRequest
    let presentationID: UUID

    /// The request as it stands now: its status goes on while this screen is open.
    private var request: PaykitSentRequest {
        paymentRequests.sent.first { $0.id == sentRequest.id } ?? sentRequest
    }

    var body: some View {
        let content = Self.content(for: request)
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t(content.title))

            Spacer(minLength: 8)

            Image(content.image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: UIScreen.main.bounds.width * 0.8, maxHeight: UIScreen.main.bounds.width * 0.8)
                .frame(maxWidth: .infinity)

            Spacer(minLength: 8)

            DisplayText(t(content.headline), accentColor: .purpleAccent)
                .padding(.bottom, content.description == nil ? 32 : 8)

            if let description = content.description {
                BodyMText(t(description), textColor: .white64)
                    .padding(.bottom, 32)
            }

            CaptionMText(t("wallet__payment_request_recipient").localizedUppercase, textColor: .white64, lineHeight: 18)
                .padding(.bottom, 8)

            PaymentRequestCard(
                request: .sent(request),
                isHighlighted: false,
                amountStatus: PaymentRequestEntry.sent(request).amountStatus
            )
            .accessibilityIdentifier("PaymentRequestSentCard")
            .padding(.bottom, 16)

            CustomButton(title: t("common__ok")) {
                sheets.hideSheet(reason: "Payment request created")
            }
            .accessibilityIdentifier("PaymentRequestSentOk")
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheetBackground()
        .navigationBarHidden(true)
        .allowSwipeBack(false)
        .accessibilityIdentifier("PaymentRequestSent")
        .onChange(of: content.isSent, initial: true) { _, isSent in
            sheets.showingSentRequest(isSent, in: presentationID)
        }
        .onDisappear { sheets.showingSentRequest(false, in: presentationID) }
    }

    struct Content: Equatable {
        let title: String
        let image: String
        let headline: String
        let description: String?
        var isSent = false
    }

    /// What the screen says and shows of `request`. Only one that Paykit has reads as queued, and one that couldn't be delivered
    /// never reads as sent.
    static func content(for request: PaykitSentRequest) -> Content {
        switch request.status {
        case .sending where !request.isWithPaykit:
            Content(title: "wallet__payment_request", image: "hourglass", headline: "wallet__payment_request_sending_headline", description: nil)
        case .sending:
            Content(
                title: "subscriptions__proposal_queued_title", image: "hourglass", headline: "wallet__payment_request_sent_headline",
                description: "wallet__payment_request_queued_description"
            )
        case .failed:
            Content(
                title: "wallet__payment_request", image: "cross", headline: "settings__support__title_unsuccess",
                description: "wallet__payment_request_status_unavailable"
            )
        case .requested, .accepted, .declined, .cancelled, .proofReceived, .paid, .expired:
            Content(
                title: "wallet__payment_request_sent_title", image: "check", headline: "wallet__payment_request_sent_headline",
                description: "wallet__payment_request_sent_description", isSent: true
            )
        }
    }
}
