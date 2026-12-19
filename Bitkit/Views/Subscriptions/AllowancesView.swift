import Paykit
import SwiftUI

/// The identity's Allowances, read through `PaykitWalletAllowances` and reloaded when they change.
@Observable @MainActor
final class PaykitAllowancesModel {
    private(set) var entries: [PaykitAllowance] = []
    private(set) var hasLoaded = false

    private let host: PaykitWalletAllowances
    /// The latest load; an older one that ends later keeps its result to itself.
    private var loads = 0

    init(host: PaykitWalletAllowances = .shared) {
        self.host = host
    }

    func load() async {
        loads += 1
        let load = loads
        do {
            let entries = try await host.allowances()
            guard load == loads else { return }
            self.entries = entries
        } catch PaykitRequestsError.walletUnavailable, WalletError.Closed {
            guard load == loads else { return }
            entries = []
        } catch {
            // A cancelled or superseded load reports nothing and leaves the screen to the load that replaced it.
            guard load == loads, !Task.isCancelled, !(error is CancellationError) else { return }
            Logger.warn("Allowances not loaded: \(PaykitWalletService.describe(error))", context: "PaykitAllowancesModel")
        }
        guard load == loads else { return }
        hasLoaded = true
    }

    func entry(id: Data) -> PaykitAllowance? {
        entries.first { $0.id == id }
    }

    func propose(to publicKey: String, perPaymentSats: UInt64, monthlySats: UInt64) async throws {
        try await working { try await self.host.propose(to: publicKey, perPaymentSats: perPaymentSats, monthlySats: monthlySats) }
    }

    func accept(_ allowance: PaykitAllowance) async throws {
        try await working { try await self.host.accept(allowance) }
    }

    func reject(_ allowance: PaykitAllowance) async throws {
        try await working { try await self.host.reject(allowance) }
    }

    func end(_ allowance: PaykitAllowance) async throws {
        try await working { try await self.host.end(allowance) }
    }

    func confirmExecutor(_ allowance: PaykitAllowance) async throws {
        try await working { try await self.host.confirmExecutor(allowance) }
    }

    private func working(_ operation: @escaping () async throws -> Void) async throws {
        try await operation()
        await load()
    }
}

// MARK: - Allowances tab

struct AllowancesTab: View {
    @Bindable var model: PaykitAllowancesModel
    @Binding var selected: PaykitAllowance?

    var body: some View {
        if model.hasLoaded, model.entries.isEmpty {
            emptyState
        } else {
            list
        }
    }

    private var list: some View {
        LazyVStack(spacing: 12) {
            if model.entries.contains(where: \.isAllower) {
                pausedNotice
            }
            ForEach(model.entries) { entry in
                // A Button would flatten the row into one element, hiding its status line from the journeys.
                AllowanceRow(entry: entry)
                    .onTapGesture { selected = entry }
                    .accessibilityAddTraits(.isButton)
            }
        }
        .padding(.top, 32)
        .padding(.bottom, ScreenLayout.floatingFooterClearance)
    }

    /// The payment method can't vouch for every payment made from this wallet's accounts, so nothing pays by itself.
    private var pausedNotice: some View {
        VStack(alignment: .leading, spacing: 0) {
            BodyMSBText(t("subscriptions__allowances_paused_title"))
            BodySText(t("subscriptions__allowances_paused_history_description"), textColor: .white64)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.gray6)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("AllowancesPaused")
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            Image("group")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 256, height: 256)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)

            Spacer().frame(height: 32)

            DisplayText(t("subscriptions__allowances_empty_headline"), accentColor: .purpleAccent)
            Spacer().frame(height: 8)
            BodyMText(t("subscriptions__allowances_empty_description"), textColor: .white64)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, ScreenLayout.floatingFooterClearance)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("AllowancesEmpty")
    }
}

struct AllowanceRow: View {
    @EnvironmentObject private var currency: CurrencyViewModel

    let entry: PaykitAllowance

    var body: some View {
        HStack(spacing: 16) {
            AllowanceCounterpartyAvatar(counterparty: entry.counterparty, size: 40)

            VStack(alignment: .leading, spacing: 0) {
                AllowanceCounterpartyName(counterparty: entry.counterparty)
                CaptionBText(subtitle, textColor: .white64)
                    .lineLimit(1)
                    .accessibilityIdentifier("AllowanceRowStatus")
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 0) {
                AllowanceMoney(sats: entry.monthlyLimitSats)
                CaptionBText(t("subscriptions__allowance_monthly_limit"), textColor: .white64)
                    .lineLimit(1)
            }
        }
        .padding(16)
        .background(Color.gray6)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .opacity(isInactive ? 0.64 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("AllowanceRow-\(entry.record.hex)")
    }

    private var isInactive: Bool {
        switch entry.status {
        case .ended, .declined, .conflicted: true
        case .active, .awaitingAnswer, .awaitingMyAnswer: false
        }
    }

    private var subtitle: String {
        switch entry.status {
        case .active where entry.needsConfirmation:
            t("subscriptions__allowance_status_needs_answer")
        case .active:
            [t("subscriptions__allowance_status_active"), AllowanceAmountText.perPayment(entry, currency: currency)]
                .compactMap { $0 }.joined(separator: " · ")
        default:
            AllowanceAmountText.statusText(entry)
        }
    }
}

// MARK: - Shared pieces

struct AllowanceCounterpartyAvatar: View {
    @EnvironmentObject private var contactsManager: ContactsManager

    let counterparty: String
    let size: CGFloat

    var body: some View {
        if let contact = contactsManager.contacts.first(where: { PubkyPublicKeyFormat.matches($0.publicKey, counterparty) }) {
            PubkyContactAvatar(contact: contact, size: size)
        } else {
            ContactAvatarLetter(source: counterparty, size: size)
        }
    }
}

struct AllowanceCounterpartyName: View {
    @EnvironmentObject private var contactsManager: ContactsManager

    let counterparty: String

    var body: some View {
        BodyMSBText(name)
            .lineLimit(1)
    }

    private var name: String {
        contactsManager.shownName(counterparty)
    }
}

/// A limit shown in dollars at today's rate.
struct AllowanceMoney: View {
    @EnvironmentObject private var currency: CurrencyViewModel

    let sats: UInt64?

    var body: some View {
        if let value = sats.flatMap({ AllowanceAmountText.limitValue(sats: $0, currency: currency) }) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                BodyMSBText("$", textColor: .white64)
                BodyMSBText(value, textColor: .textPrimary)
            }
        } else {
            BodyMSBText("—", textColor: .textPrimary)
        }
    }
}

enum AllowanceAmountText {
    static func formatted(_ usd: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.locale = Locale(identifier: "en_US")
        return formatter.string(from: usd as NSDecimalNumber) ?? "\(usd)"
    }

    static func short(_ usd: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 2
        formatter.locale = Locale(identifier: "en_US")
        return "$" + (formatter.string(from: usd as NSDecimalNumber) ?? "\(usd)")
    }

    /// A limit set in whole dollars, shown back from its BTC terms at today's rate: rounded to the dollar so a small rate
    /// move does not turn $5 into $4.99. Nil without a rate.
    @MainActor
    static func limitValue(sats: UInt64, currency: CurrencyViewModel) -> String? {
        guard let converted = currency.convert(sats: sats, to: "USD") else { return nil }
        guard converted.value >= 1 else { return formatted(converted.value) }
        var rounded = Decimal()
        var value = converted.value
        NSDecimalRound(&rounded, &value, 0, .plain)
        return formatted(rounded)
    }

    @MainActor
    static func perPayment(_ entry: PaykitAllowance, currency: CurrencyViewModel) -> String? {
        guard let sats = entry.perPaymentMaxSats, let value = limitValue(sats: sats, currency: currency) else { return nil }
        return t("subscriptions__allowance_per_payment_short", variables: ["amount": "$" + value])
    }

    static func statusText(_ entry: PaykitAllowance) -> String {
        switch entry.status {
        case .active: t("subscriptions__allowance_status_active")
        case .awaitingAnswer: t("subscriptions__allowance_status_waiting")
        case .awaitingMyAnswer: t("subscriptions__allowance_status_needs_answer")
        case .declined: t("subscriptions__allowance_status_declined")
        case .ended: t("subscriptions__allowance_status_ended")
        case .conflicted: t("subscriptions__allowance_status_conflicted")
        }
    }
}

private struct AllowanceLimitsGrid: View {
    @EnvironmentObject private var currency: CurrencyViewModel

    let entry: PaykitAllowance

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            cell(title: t("subscriptions__allowance_per_payment"), sats: entry.perPaymentMaxSats, identifier: "AllowancePerPaymentValue")
            cell(title: t("subscriptions__allowance_each_month"), sats: entry.monthlyLimitSats, identifier: "AllowanceMonthlyValue")
        }
    }

    private func cell(title: String, sats: UInt64?, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(title.localizedUppercase, textColor: .white64)
            Group {
                if let value = sats.flatMap({ AllowanceAmountText.limitValue(sats: $0, currency: currency) }) {
                    BodySSBText(t("subscriptions__allowance_up_to", variables: ["amount": "$" + value]))
                } else {
                    BodySSBText("—")
                }
            }
            .accessibilityIdentifier(identifier)
            if let sats {
                CaptionText("₿ " + sats.formattedWithSpaces, textColor: .white64)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AllowanceCounterpartyCard: View {
    let counterparty: String

    var body: some View {
        HStack(spacing: 16) {
            AllowanceCounterpartyAvatar(counterparty: counterparty, size: 48)
            VStack(alignment: .leading, spacing: 0) {
                CaptionMText(PubkyPublicKeyFormat.displayTruncated(counterparty).localizedUppercase, textColor: .white64)
                AllowanceCounterpartyName(counterparty: counterparty)
            }
            Spacer()
        }
        .padding(16)
        .background(Color.gray6)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("AllowanceCounterparty")
    }
}

extension UInt64 {
    var formattedWithSpaces: String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = " "
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: self)) ?? "\(self)"
    }
}

// MARK: - Add an Allowance

/// Picks a contact, then the limits; saving proposes an Allowance this wallet pays under.
struct AddAllowanceSheet: View {
    let model: PaykitAllowancesModel
    let onDone: () -> Void

    @State private var contact: PubkyContact?

    var body: some View {
        NavigationStack {
            Group {
                if let contact {
                    SetAllowanceView(model: model, contact: contact, onBack: { self.contact = nil }, onSaved: onDone)
                } else {
                    AllowanceContactView { contact = $0 }
                }
            }
            .navigationBarHidden(true)
            .sheetBackground()
        }
    }
}

struct AllowanceContactView: View {
    @EnvironmentObject private var contactsManager: ContactsManager

    var emptyText = t("subscriptions__allowance_no_contacts")
    let onSelect: (PubkyContact) -> Void

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("subscriptions__allowance_choose_contact"))

            if contactsManager.isAwaitingFirstLoad {
                Spacer()
                ActivityIndicator(size: 32)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else if contactsManager.contacts.isEmpty {
                BodyMText(emptyText, textColor: .white64)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 16)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(contactsManager.contacts) { contact in
                            Button {
                                onSelect(contact)
                            } label: {
                                HStack(spacing: 16) {
                                    PubkyContactAvatar(contact: contact, size: 48)
                                    VStack(alignment: .leading, spacing: 0) {
                                        CaptionMText(contact.profile.truncatedPublicKey.localizedUppercase, textColor: .white64)
                                        BodyMSBText(contact.displayName)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("AllowanceContact-\(contact.displayName)")
                            CustomDivider()
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
    }
}

struct SetAllowanceView: View {
    static let perPaymentStopsUsd: [Decimal] = [1, 5, 10, 20, 50]
    static let monthlyStopsUsd: [Decimal] = [10, 50, 100, 200, 500]

    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @State private var authorization = PaymentAuthorization(pinMessage: t("security__pin_allowance"))

    let model: PaykitAllowancesModel
    let contact: PubkyContact
    let onBack: () -> Void
    let onSaved: () -> Void

    @State private var perPaymentIndex = 1
    @State private var monthlyIndex = 2
    @State private var isSaving = false
    @State private var isShown = false

    private var perPaymentUsd: Decimal {
        Self.perPaymentStopsUsd[perPaymentIndex]
    }

    private var monthlyUsd: Decimal {
        Self.monthlyStopsUsd[monthlyIndex]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("subscriptions__allowance_set_title"), showBackButton: !isSaving, onBack: onBack)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    AllowanceCounterpartyCard(counterparty: contact.publicKey)

                    BodyMText(t("subscriptions__allowance_set_explanation", variables: ["name": contact.displayName]), textColor: .white64)

                    VStack(alignment: .leading, spacing: 0) {
                        CaptionMText(t("subscriptions__allowance_payment_limit").localizedUppercase, textColor: .white64)
                            .padding(.vertical, 16)
                        AllowanceStepSlider(stops: Self.perPaymentStopsUsd, selectedIndex: $perPaymentIndex, identifier: "AllowancePerPayment")
                            .disabled(isSaving)
                    }

                    CustomDivider()

                    VStack(alignment: .leading, spacing: 0) {
                        CaptionMText(t("subscriptions__allowance_monthly_allowance").localizedUppercase, textColor: .white64)
                            .padding(.vertical, 16)
                        AllowanceStepSlider(stops: Self.monthlyStopsUsd, selectedIndex: $monthlyIndex, identifier: "AllowanceMonthly")
                            .disabled(isSaving)
                    }

                    CustomDivider()

                    BodySText(
                        t(
                            "subscriptions__allowance_set_summary",
                            variables: ["perPayment": AllowanceAmountText.short(perPaymentUsd), "monthly": AllowanceAmountText.short(monthlyUsd)]
                        ),
                        textColor: .white64
                    )
                    .accessibilityIdentifier("AllowanceSummary")
                }
                .padding(.bottom, 16)
            }

            CustomButton(title: t("subscriptions__allowance_save"), isLoading: isSaving) {
                await save()
            }
            .accessibilityIdentifier("AllowanceSave")
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 16)
        .interactiveDismissDisabled(isSaving)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SetAllowance")
        .paymentAuthorization(authorization)
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
        .onChange(of: monthlyIndex) { _, index in
            perPaymentIndex = Self.perPaymentIndex(perPaymentIndex, withinMonthly: index)
        }
        .onChange(of: perPaymentIndex) { _, index in
            monthlyIndex = Self.monthlyIndex(monthlyIndex, covering: index)
        }
    }

    /// A single payment never exceeds the month: lowering the monthly limit lowers the per-payment one with it.
    static func perPaymentIndex(_ index: Int, withinMonthly monthlyIndex: Int) -> Int {
        let monthly = monthlyStopsUsd[monthlyIndex]
        return min(index, perPaymentStopsUsd.lastIndex { $0 <= monthly } ?? 0)
    }

    /// Raising the per-payment limit past the month raises the monthly one with it.
    static func monthlyIndex(_ index: Int, covering perPaymentIndex: Int) -> Int {
        let perPayment = perPaymentStopsUsd[perPaymentIndex]
        return max(index, monthlyStopsUsd.firstIndex { $0 >= perPayment } ?? monthlyStopsUsd.count - 1)
    }

    private func save() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        guard let perPaymentSats = currency.convert(fiatAmount: NSDecimalNumber(decimal: perPaymentUsd).doubleValue, from: "USD"),
              let monthlySats = currency.convert(fiatAmount: NSDecimalNumber(decimal: monthlyUsd).doubleValue, from: "USD")
        else {
            app.toast(PaykitAllowanceError.unavailable)
            return
        }
        let identity = PaykitWalletService.openWalletIdentity
        guard await authorization.authorize(settings: settings) else { return }
        // The button's task outlives the sheet: one closed, or a wallet that changed, during Face ID or the PIN saves nothing.
        guard isShown, PaykitWalletService.openWalletIdentity == identity else { return }
        do {
            try await model.propose(to: contact.publicKey, perPaymentSats: perPaymentSats, monthlySats: monthlySats)
            onSaved()
        } catch {
            // A wipe or sign-out ended it: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: true) else { return }
            app.toast(error)
        }
    }
}

/// A slider that snaps to fixed stops, drawn like the Figma allowance limits: a track, a tick per stop, and a knob.
struct AllowanceStepSlider: View {
    let stops: [Decimal]
    @Binding var selectedIndex: Int
    let identifier: String

    private let knobSize: CGFloat = 32
    private let trackHeight: CGFloat = 8

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.purpleAccent.opacity(0.32))
                        .frame(height: trackHeight)
                    Capsule()
                        .fill(Color.purpleAccent)
                        .frame(width: position(for: selectedIndex, width: width), height: trackHeight)
                    ForEach(stops.indices, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white)
                            .frame(width: 4, height: 16)
                            .offset(x: min(max(position(for: index, width: width) - 2, 0), width - 4))
                    }
                    Circle()
                        .fill(Color.purpleAccent)
                        .frame(width: knobSize, height: knobSize)
                        .overlay(Circle().fill(Color.white).frame(width: 16, height: 16))
                        .offset(x: min(max(position(for: selectedIndex, width: width) - knobSize / 2, 0), max(width - knobSize, 0)))
                }
                .frame(height: knobSize)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            select(nearestIndex(to: value.location.x, width: width))
                        }
                )
            }
            .frame(height: knobSize)

            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    ForEach(stops.indices, id: \.self) { index in
                        Button {
                            select(index)
                        } label: {
                            CaptionMText(AllowanceAmountText.short(stops[index]), textColor: .textPrimary)
                                .frame(width: labelWidth, alignment: alignment(for: index))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: labelOffset(for: index, width: geometry.size.width))
                        .accessibilityIdentifier("\(identifier)Stop-\(index)")
                    }
                }
            }
            .frame(height: 18)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
        .accessibilityValue(AllowanceAmountText.short(stops[selectedIndex]))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: select(selectedIndex + 1)
            case .decrement: select(selectedIndex - 1)
            @unknown default: break
            }
        }
    }

    private func select(_ index: Int) {
        let clamped = min(max(index, 0), stops.count - 1)
        guard clamped != selectedIndex else { return }
        selectedIndex = clamped
        Haptics.play(.light)
    }

    private func position(for index: Int, width: CGFloat) -> CGFloat {
        guard stops.count > 1 else { return width / 2 }
        return width * CGFloat(index) / CGFloat(stops.count - 1)
    }

    private func nearestIndex(to x: CGFloat, width: CGFloat) -> Int {
        guard stops.count > 1, width > 0 else { return 0 }
        return Int((x / width * CGFloat(stops.count - 1)).rounded())
    }

    private let labelWidth: CGFloat = 56

    private func labelOffset(for index: Int, width: CGFloat) -> CGFloat {
        if index == 0 {
            return 0
        }
        if index == stops.count - 1 {
            return width - labelWidth
        }
        return position(for: index, width: width) - labelWidth / 2
    }

    private func alignment(for index: Int) -> Alignment {
        if index == 0 {
            return .leading
        }
        if index == stops.count - 1 {
            return .trailing
        }
        return .center
    }
}

// MARK: - Detail and answer

/// One Allowance: its counterparty and limits, and what the user can do with it: answer a proposal, confirm this wallet's
/// executor again, or end it.
struct AllowanceDetailSheet: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var settings: SettingsViewModel
    @State private var authorization = PaymentAuthorization(pinMessage: t("security__pin_allowance"))

    let model: PaykitAllowancesModel
    let entry: PaykitAllowance
    let onDone: () -> Void

    private enum Action {
        case accept, decline, confirm, end
    }

    @State private var acting: Action?
    @State private var isShown = false

    private var current: PaykitAllowance {
        model.entry(id: entry.id) ?? entry
    }

    private var counterpartyName: String {
        contactsManager.nameInText(current.counterparty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("subscriptions__allowance_title"))

            // Scrolls on small screens and large text, with the actions kept at the bottom.
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if current.status == .awaitingMyAnswer {
                        DisplayText(
                            current.isAllower
                                ? t("subscriptions__allowance_request_headline", variables: ["name": counterpartyName])
                                : t("subscriptions__allowance_offer_headline", variables: ["name": counterpartyName]),
                            accentColor: .purpleAccent
                        )
                        .padding(.vertical, 16)
                    }

                    AllowanceCounterpartyCard(counterparty: current.counterparty)

                    AllowanceLimitsGrid(entry: current)
                        .padding(.top, 24)

                    if current.isAllower, current.status == .active {
                        VStack(alignment: .leading, spacing: 8) {
                            CaptionMText(t("subscriptions__allowance_paid_so_far").localizedUppercase, textColor: .white64)
                            BodySSBText(t("subscriptions__allowance_usage_unknown"))
                                .accessibilityIdentifier("AllowancePaidSoFar")
                        }
                        .padding(.top, 24)
                    }

                    BodyMText(explanation, textColor: .white64)
                        .padding(.top, 24)
                        .accessibilityIdentifier("AllowanceDetailStatus")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            actions
                .padding(.top, 16)
                .padding(.bottom, 16)
        }
        .padding(.horizontal, 16)
        .sheetBackground()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("AllowanceDetail")
        .paymentAuthorization(authorization)
        .interactiveDismissDisabled(acting != nil)
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
    }

    @ViewBuilder
    private var actions: some View {
        if current.status == .awaitingMyAnswer {
            HStack(spacing: 16) {
                CustomButton(
                    title: t("subscriptions__allowance_decline"),
                    variant: .secondary,
                    isDisabled: acting != nil,
                    isLoading: acting == .decline
                ) {
                    await act(.decline, model.reject)
                }
                .accessibilityIdentifier("AllowanceDecline")
                // Only Bitkit's own terms are shown truly, so only those can be accepted here.
                if current.hasBitkitTerms {
                    CustomButton(title: t("subscriptions__allowance_accept"), isDisabled: acting != nil, isLoading: acting == .accept) {
                        await act(.accept, model.accept, asksAuthorization: current.isAllower)
                    }
                    .accessibilityIdentifier("AllowanceAccept")
                }
            }
        } else if current.needsConfirmation, current.isAllower, current.status == .active {
            VStack(spacing: 16) {
                // As with accepting, only Bitkit's own terms are shown truly, so only those can be confirmed here.
                if current.hasBitkitTerms {
                    CustomButton(title: t("subscriptions__allowance_accept"), isDisabled: acting != nil, isLoading: acting == .confirm) {
                        await act(.confirm, model.confirmExecutor, asksAuthorization: true)
                    }
                    .accessibilityIdentifier("AllowanceConfirm")
                }
                endSwipe
            }
        } else if current.canEnd {
            endSwipe
        }
    }

    private var endSwipe: some View {
        SwipeButton(
            title: current.status == .awaitingAnswer ? t("subscriptions__allowance_swipe_withdraw") : t("subscriptions__allowance_swipe_end"),
            accentColor: .purpleAccent,
            isDisabled: acting != nil && acting != .end,
            isLoading: acting == .end
        ) {
            guard acting == nil else { throw CancellationError() }
            acting = .end
            defer { acting = nil }
            // What the user reviewed, not a reload that landed during the PIN check.
            let reviewed = current
            if reviewed.isAllower {
                let identity = PaykitWalletService.openWalletIdentity
                guard await authorization.authorize(settings: settings) else { throw CancellationError() }
                // A sheet closed, or a wallet that changed, during Face ID or the PIN ends nothing.
                guard isShown, PaykitWalletService.openWalletIdentity == identity else { throw CancellationError() }
            }
            do {
                try await model.end(reviewed)
                onDone()
            } catch {
                if !PaykitRequestsError.isQuietEnd(error, isShown: true) {
                    app.toast(error)
                }
                throw error
            }
        }
    }

    private var explanation: String {
        switch current.status {
        case .active where current.needsConfirmation && !current.hasBitkitTerms:
            t("subscriptions__allowance_unsupported_terms")
        case .active where current.needsConfirmation:
            t("subscriptions__allowance_status_needs_answer")
        case .active:
            current.isAllower ? t("subscriptions__allowances_paused_history_description") : t("subscriptions__allowance_detail_active_allowee")
        case .awaitingMyAnswer where !current.hasBitkitTerms:
            t("subscriptions__allowance_unsupported_terms")
        case .awaitingMyAnswer:
            current.isAllower
                ? t("subscriptions__allowance_request_explanation", variables: ["name": counterpartyName])
                : t("subscriptions__allowance_offer_explanation", variables: ["name": counterpartyName])
        case .ended:
            t("subscriptions__allowance_detail_ended")
        default:
            AllowanceAmountText.statusText(current)
        }
    }

    /// Accepting or confirming as the payer grants spending power, so it asks like a payment.
    private func act(_ kind: Action, _ action: (PaykitAllowance) async throws -> Void, asksAuthorization: Bool = false) async {
        guard acting == nil else { return }
        acting = kind
        defer { acting = nil }
        // What the user reviewed, not a reload that landed during the PIN check.
        let reviewed = current
        if asksAuthorization {
            let identity = PaykitWalletService.openWalletIdentity
            guard await authorization.authorize(settings: settings) else { return }
            // A sheet closed, or a wallet that changed, during Face ID or the PIN grants nothing.
            guard isShown, PaykitWalletService.openWalletIdentity == identity else { return }
        }
        do {
            try await action(reviewed)
            onDone()
        } catch {
            // A wipe or sign-out ended it: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: true) else { return }
            app.toast(error)
        }
    }
}
