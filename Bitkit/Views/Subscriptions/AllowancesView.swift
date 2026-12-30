import Paykit
import SwiftUI

/// The identity's Allowances, read through `PaykitWalletAllowances` and reloaded when they change.
@Observable @MainActor
final class PaykitAllowancesModel {
    private(set) var entries: [PaykitAllowance]
    /// The automatic payments that are paused, or nil while they run.
    private(set) var paused: PaykitPausedPayments?
    /// Automatic payments are being resumed, which can't be asked for again meanwhile.
    private(set) var isResuming = false
    /// Paykit takes long to answer that, so its button no longer shows it.
    private(set) var isResumingLong = false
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
    /// Whether `entries` are the wallet's, as last read. Without it nothing says that an Allowance is gone.
    private var hasEntries = false

    let underWay: PaykitActionsUnderWay
    private let host: PaykitWalletAllowances
    private let walletStarts: PaykitWalletStarts
    private let answerLimit: Duration
    /// The latest load; an older one that ends later keeps its result to itself.
    private var loads = 0
    @ObservationIgnored private var latestLoad: Task<Void, Never>?
    /// Hears when a load that was replaced goes on to wait for the newer one.
    @ObservationIgnored var onWaitForNewerLoad: () -> Void = {}

    init(
        host: PaykitWalletAllowances = .shared, underWay: PaykitActionsUnderWay? = nil, walletStarts: PaykitWalletStarts? = nil,
        answerLimit: Duration = PaykitRequestSend.answerLimit
    ) {
        self.host = host
        self.answerLimit = answerLimit
        // Paykit answers one call after the other, so the first load can take as long as a call that waits for its server.
        entries = host.lastRead
        self.underWay = underWay ?? .shared
        self.walletStarts = walletStarts ?? .shared
    }

    /// Loads the list. A load that a newer one replaces ends with that one, so whoever waits for the list has it then.
    func load() async {
        loads += 1
        let load = loads
        listRead.loadStarts()
        var latest = Task { await read(load) }
        latestLoad = latest
        await latest.value
        while let newer = latestLoad, newer != latest {
            latest = newer
            onWaitForNewerLoad()
            await newer.value
        }
    }

    private func read(_ load: Int) async {
        var listRead = PaykitListRead.read
        do {
            let (list, paused) = try await host.shownAllowancesAndPause()
            guard load == loads else { return }
            (entries, hasEntries) = (list.entries, list.refusal == nil)
            if let refusal = list.refusal {
                // A pause is said only of a list read to the end, not of rows that came after it.
                self.paused = nil
                throw refusal
            }
            var shown = try paused.get()
            // The user's yes resumes only what the list shows.
            shown?.offers.removeAll { offer in entry(id: offer.record) == nil }
            self.paused = shown
        } catch PaykitRequestsError.walletUnavailable where host.isWalletAway, WalletError.Closed where host.isWalletAway {
            // The app was in the background: what was read last stays until the wallet is open again, which loads anew.
            return
        } catch PaykitRequestsError.walletUnavailable, WalletError.Closed {
            guard load == loads else { return }
            entries = []
            paused = nil
            hasEntries = false
            listRead = .noWallet
        } catch {
            // A cancelled or superseded load reports nothing and leaves the screen to the load that replaced it.
            guard load == loads, !(error is CancellationError) else { return }
            Logger.warn("Allowances not loaded: \(PaykitWalletService.describe(error))", context: "PaykitAllowancesModel")
            listRead = PaykitListRead(failure: error)
        }
        guard load == loads else { return }
        self.listRead = listRead
    }

    func entry(id: Data) -> PaykitAllowance? {
        entries.first { $0.id == id }
    }

    /// Whether `proposal` was withdrawn or answered elsewhere, which leaves nothing to answer.
    func isGone(_ proposal: PaykitAllowance) -> Bool {
        hasEntries && entry(id: proposal.id)?.isAnswerable != true
    }

    /// `seen` are the records the user saw listed before they set it. Where the contact has another one already, its sheet shows that.
    func propose(to publicKey: String, terms: AllowanceTerms, limits: PaykitAllowanceLimits, besides seen: [Data] = []) async throws {
        do {
            try await change(.propose, on: .contact(publicKey)) {
                try await host.propose(to: publicKey, terms: terms, limits: limits, besides: seen)
            } record: {
                $0
            } isListed: { record in
                entry(id: record) != nil
            }
        } catch let PaykitAllowanceError.alreadySet(allowance) {
            underWay.foundEarlier.send((publicKey, allowance))
        }
    }

    /// The user is shown the Allowance `record` for the contact, a new one or one there was already.
    func shows(_ record: Data, for publicKey: String) {
        host.shows(record, for: publicKey)
    }

    func accept(_ allowance: PaykitAllowance) async throws {
        try await change(.accept, on: .allowance(allowance.record)) { try await host.accept(allowance) } isListed: { isGone(allowance) }
    }

    func reject(_ allowance: PaykitAllowance) async throws {
        try await change(.decline, on: .allowance(allowance.record)) { try await host.reject(allowance) } isListed: { isGone(allowance) }
    }

    /// `onKept` hears when nothing confirms the end yet, before the list shows it.
    func end(_ allowance: PaykitAllowance, onKept: () -> Void = {}) async throws {
        // Paykit can have kept the end. Another app pays under it until that is sent, so the user can end it once more.
        try await change(.end, on: .allowance(allowance.record), busyUntilRead: !allowance.isPaidElsewhere) {
            if try await host.end(allowance) {
                onKept()
            }
        } isListed: {
            hasEntries && entry(id: allowance.id)?.canEnd != true
        }
    }

    /// The user's yes to what they saw as `paused`. After a sign-out nobody hears why it failed.
    func resumeAutomaticPayments(_ paused: PaykitPausedPayments) async throws {
        let identity = PaykitWalletService.openWalletIdentity
        isResuming = true
        let limit = Task {
            try? await Task.sleep(for: answerLimit)
            guard !Task.isCancelled else { return }
            isResumingLong = true
        }
        defer {
            limit.cancel()
            isResuming = false
            isResumingLong = false
        }
        do {
            try await host.resumeAutomaticPayments(paused)
        } catch {
            // Part of it may have gone through, such as one Allowance of several resumed. The error doesn't wait for that read.
            Task { await load() }
            throw PaykitWalletService.openWalletIdentity == identity ? error : CancellationError()
        }
        await load()
    }

    func markProposalPresented(_ allowance: PaykitAllowance) {
        host.markProposalPresented(allowance)
    }

    /// Makes `call` and loads the list again, which says whether it shows that already.
    private func change<T>(
        _ action: PaykitActionsUnderWay.Action, on subject: PaykitActionsUnderWay.Subject, busyUntilRead: Bool = true,
        _ call: () async throws -> T, record: (T) -> Data? = { _ in nil }, isListed: (T) -> Bool
    ) async throws {
        do {
            _ = try await underWay.run(action, on: subject, busyUntilRead: busyUntilRead, call, record: record) { answer in
                await load()
                return isListed(answer)
            }
        } catch {
            // What the user saw may have changed. They read the error first, as the list can wait for another call.
            Task { await load() }
            throw error
        }
    }
}

// MARK: - Allowances tab

struct AllowancesTab: View {
    let model: PaykitAllowancesModel
    let onSelect: (PaykitAllowance) -> Void

    var body: some View {
        if !model.entries.isEmpty {
            list
        } else {
            PaykitEmptyList(
                hasLoaded: model.hasLoaded, isIncomplete: model.isIncomplete, lacksWallet: model.lacksWallet,
                loadingIdentifier: "AllowancesLoading"
            ) {
                emptyState
            }
        }
    }

    private var list: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            // Not lazy: while something like VoiceOver reads the elements, a lazy stack can lay itself out without end.
            VStack(spacing: 12) {
                pausedNotice
                ForEach(model.entries) { entry in
                    // A Button would flatten the row into one element, hiding its status line from the journeys.
                    AllowanceRow(entry: entry, now: context.date)
                        .onTapGesture { onSelect(entry) }
                        .accessibilityAddTraits(.isButton)
                }
            }
            .padding(.top, 32)
            .padding(.bottom, ScreenLayout.floatingFooterClearance)
        }
    }

    @ViewBuilder
    private var pausedNotice: some View {
        if let paused = model.paused {
            AllowancesPausedNotice(model: model, paused: paused)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 0) {
            pausedNotice
                .padding(.top, 32)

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

private struct AllowancesPausedNotice: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @State private var authorization = PaymentAuthorization(pinMessage: t("security__pin_allowance"))

    let model: PaykitAllowancesModel
    let paused: PaykitPausedPayments

    @State private var isShown = false

    var body: some View {
        PaymentsPausedCard(title: t("subscriptions__allowances_paused_title"), descriptions: descriptions) {
            if paused.pause.canResume {
                CustomButton(
                    title: t("subscriptions__allowances_paused_resume"),
                    variant: .secondary,
                    size: .small,
                    isDisabled: model.isResumingLong,
                    isLoading: model.isResuming && !model.isResumingLong
                ) {
                    await resume()
                }
                .accessibilityIdentifier("AllowancesResume")
            }
        }
        .accessibilityIdentifier("AllowancesPaused")
        .paymentAuthorization(authorization)
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
    }

    private var descriptions: [String] {
        switch paused.pause {
        case let .walletRestored(mayHaveEnded):
            [t("subscriptions__allowances_paused_restore_description")]
                + (mayHaveEnded ? [t("subscriptions__allowances_paused_ended_description")] : [])
        case .needsConfirmation: [t("subscriptions__allowances_paused_description")]
        case .unavailable: [t("subscriptions__allowance_error_unavailable")]
        }
    }

    /// Resuming turns automatic payments back on, so it asks like the payer's other allowance actions.
    private func resume() async {
        let identity = PaykitWalletService.openWalletIdentity
        guard await authorization.authorize(settings: settings) else { return }
        // A list left, or a wallet that changed, during Face ID or the PIN resumes nothing.
        guard isShown, PaykitWalletService.openWalletIdentity == identity else { return }
        do {
            try await model.resumeAutomaticPayments(paused)
        } catch {
            app.toastAllowanceFailure(error)
        }
    }
}

struct AllowanceRow: View {
    @EnvironmentObject private var currency: CurrencyViewModel

    let entry: PaykitAllowance
    let now: Date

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
                AllowanceMoney(usd: entry.limits?.monthlyUsd, sats: entry.monthlyLimitSats)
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
        switch entry.status(at: now) {
        case .ended, .declined, .expired, .conflicted: true
        case .active, .notYetActive, .awaitingAnswer, .awaitingMyAnswer: false
        }
    }

    private var subtitle: String {
        switch entry.status(at: now) {
        case .active:
            [t("subscriptions__allowance_status_active"), AllowanceAmountText.perPayment(entry, currency: currency)]
                .compactMap { $0 }.joined(separator: " · ")
        case .ended where (entry.autoPaidSats ?? 0) > 0:
            t("subscriptions__allowance_status_ended") + " · " + t(
                "subscriptions__allowance_paid_automatically",
                variables: ["amount": AllowanceAmountText.fiat(sats: entry.autoPaidSats, currency: currency)]
            )
        default:
            AllowanceAmountText.statusText(entry, at: now)
        }
    }
}

// MARK: - Shared pieces

struct AllowanceCounterpartyAvatar: View {
    @EnvironmentObject private var contactsManager: ContactsManager

    let counterparty: String
    let size: CGFloat

    var body: some View {
        if let contact = contactsManager.shownContact(counterparty) {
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

/// A limit shown in dollars: the one the user picked when there is one, otherwise the BTC terms at today's rate.
struct AllowanceMoney: View {
    @EnvironmentObject private var currency: CurrencyViewModel

    let usd: Decimal?
    let sats: UInt64?

    var body: some View {
        if let value = AllowanceAmountText.limitValue(usd: usd, sats: sats, currency: currency) {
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

    @MainActor
    static func fiat(sats: UInt64?, currency: CurrencyViewModel) -> String {
        sats.flatMap { currency.convert(sats: $0, to: "USD") }.map { "$" + formatted($0.value) } ?? "—"
    }

    /// A limit in dollars, as picked when `usd` is known. One set in whole dollars on the other wallet is shown back from its
    /// BTC terms at today's rate: rounded to the dollar so a small rate move does not turn $5 into $4.99. Nil without a rate.
    @MainActor
    static func limitValue(usd: Decimal?, sats: UInt64?, currency: CurrencyViewModel) -> String? {
        if let usd {
            return formatted(usd)
        }
        guard let converted = sats.flatMap({ currency.convert(sats: $0, to: "USD") }) else { return nil }
        guard converted.value >= 1 else { return formatted(converted.value) }
        var rounded = Decimal()
        var value = converted.value
        NSDecimalRound(&rounded, &value, 0, .plain)
        return formatted(rounded)
    }

    @MainActor
    static func perPayment(_ entry: PaykitAllowance, currency: CurrencyViewModel) -> String? {
        let amount = entry.limits.map { short($0.perPaymentUsd) }
            ?? limitValue(usd: nil, sats: entry.perPaymentMaxSats, currency: currency).map { "$" + $0 }
        return amount.map { t("subscriptions__allowance_per_payment_short", variables: ["amount": $0]) }
    }

    static func statusText(_ entry: PaykitAllowance, at now: Date) -> String {
        switch entry.status(at: now) {
        case .active: t("subscriptions__allowance_status_active")
        case .notYetActive: t("subscriptions__allowance_status_scheduled")
        case .expired: t("subscriptions__allowance_status_expired")
        case .awaitingAnswer: t("subscriptions__allowance_status_waiting")
        case .awaitingMyAnswer:
            entry.isOfferFromAllower ? t("subscriptions__allowance_status_setting_up") : t("subscriptions__allowance_status_needs_answer")
        case .declined: t("subscriptions__allowance_status_declined")
        case .ended: t("subscriptions__allowance_status_ended")
        case .conflicted: t("subscriptions__allowance_status_conflicted")
        }
    }

    /// What its details say about how it stands.
    static func explanation(_ entry: PaykitAllowance, at now: Date) -> String {
        switch entry.status(at: now) {
        case .active:
            entry.isAllower ? t("subscriptions__allowance_detail_active_allower") : t("subscriptions__allowance_detail_active_allowee")
        case .ended:
            t("subscriptions__allowance_detail_ended")
        case .conflicted where entry.needsNewOne && entry.canEnd:
            t("subscriptions__allowance_needs_new_one")
        default:
            statusText(entry, at: now)
        }
    }
}

private struct AllowanceLimitsGrid: View {
    @EnvironmentObject private var currency: CurrencyViewModel

    let entry: PaykitAllowance

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            cell(
                title: t("subscriptions__allowance_per_payment"),
                usd: entry.limits?.perPaymentUsd,
                sats: entry.perPaymentMaxSats,
                identifier: "AllowancePerPaymentValue"
            )
            cell(
                title: t("subscriptions__allowance_each_month"),
                usd: entry.limits?.monthlyUsd,
                sats: entry.monthlyLimitSats,
                identifier: "AllowanceMonthlyValue"
            )
        }
    }

    private func cell(title: String, usd: Decimal?, sats: UInt64?, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptionMText(title.localizedUppercase, textColor: .white64)
            Group {
                if let value = AllowanceAmountText.limitValue(usd: usd, sats: sats, currency: currency) {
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

private struct AllowanceCounterpartyCard: View {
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

// MARK: - Choose a contact

struct AllowanceContactView: View {
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var pubkyProfile: PubkyProfileManager

    let onSelect: (PubkyContact) -> Void

    private var status: PaykitPaymentRequestTargetsStatus {
        contactsManager.paymentRequestTargetsStatus(isSignInDeferred: pubkyProfile.isProfileSignInDeferred)
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("subscriptions__allowance_choose_contact"))

            if contactsManager.isAwaitingFirstLoad || (contactsManager.contacts.isEmpty && status == .loading && pubkyProfile.isAuthenticated) {
                Spacer()
                ActivityIndicator(size: 32)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else if contactsManager.contacts.isEmpty {
                BodyMText(
                    t(status == .failed ? "wallet__payment_request_recipient_failed" : "subscriptions__allowance_no_contacts"),
                    textColor: .white64
                )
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

// MARK: - Set Allowance

struct SetAllowanceView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @State private var authorization = PaymentAuthorization(pinMessage: t("security__pin_allowance"))

    let model: PaykitAllowancesModel
    let contact: PubkyContact
    /// The records of the Allowances that were listed when the sheet opened.
    let seen: [Data]
    let onBack: () -> Void

    @State private var perPaymentIndex = 1
    @State private var monthlyIndex = 2
    /// From the tap on, so that another one doesn't ask for Face ID again.
    @State private var isConfirming = false
    @State private var isShown = false

    /// Also one that a sheet closed since then saved.
    private var isSaving: Bool {
        model.underWay.action(on: .contact(contact.publicKey)) != nil
    }

    private var perPaymentUsd: Decimal {
        PaykitAllowanceLimits.perPaymentStopsUsd[perPaymentIndex]
    }

    private var monthlyUsd: Decimal {
        PaykitAllowanceLimits.monthlyStopsUsd[monthlyIndex]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("subscriptions__allowance_set_title"), showBackButton: true, onBack: onBack)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    AllowanceCounterpartyCard(counterparty: contact.publicKey)

                    BodyMText(t("subscriptions__allowance_set_explanation", variables: ["name": contact.displayName]), textColor: .white64)

                    VStack(alignment: .leading, spacing: 0) {
                        CaptionMText(t("subscriptions__allowance_payment_limit").localizedUppercase, textColor: .white64)
                            .padding(.vertical, 16)
                        AllowanceStepSlider(
                            stops: PaykitAllowanceLimits.perPaymentStopsUsd,
                            selectedIndex: $perPaymentIndex,
                            identifier: "AllowancePerPayment"
                        )
                        .disabled(isSaving)
                    }

                    CustomDivider()

                    VStack(alignment: .leading, spacing: 0) {
                        CaptionMText(t("subscriptions__allowance_monthly_allowance").localizedUppercase, textColor: .white64)
                            .padding(.vertical, 16)
                        AllowanceStepSlider(
                            stops: PaykitAllowanceLimits.monthlyStopsUsd,
                            selectedIndex: $monthlyIndex,
                            identifier: "AllowanceMonthly"
                        )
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

            CustomButton(title: t("subscriptions__allowance_save"), isLoading: isConfirming || isSaving) {
                await save()
            }
            .accessibilityIdentifier("AllowanceSave")
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SetAllowance")
        .paymentAuthorization(authorization)
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
    }

    private func save() async {
        guard !isConfirming else { return }
        isConfirming = true
        defer { isConfirming = false }
        guard let perPaymentSats = currency.convert(fiatAmount: NSDecimalNumber(decimal: perPaymentUsd).doubleValue, from: "USD"),
              let monthlySats = currency.convert(fiatAmount: NSDecimalNumber(decimal: monthlyUsd).doubleValue, from: "USD")
        else {
            app.toast(PaykitAllowanceError.unavailable)
            return
        }
        let terms = PaykitWalletAllowances.terms(perPaymentSats: perPaymentSats, monthlySats: monthlySats)
        let limits = PaykitAllowanceLimits(perPaymentUsd: perPaymentUsd, monthlyUsd: monthlyUsd)
        let identity = PaykitWalletService.openWalletIdentity
        guard await authorization.authorize(settings: settings) else { return }
        // The button's task outlives the sheet: one closed, or a wallet that changed, during Face ID or the PIN saves nothing.
        guard isShown, PaykitWalletService.openWalletIdentity == identity else { return }
        do {
            try await model.propose(to: contact.publicKey, terms: terms, limits: limits, besides: seen)
        } catch {
            app.toastAllowanceFailure(error)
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

// MARK: - Review (the side that answers a proposal)

struct AllowanceReviewView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var settings: SettingsViewModel
    @State private var authorization = PaymentAuthorization(pinMessage: t("security__pin_allowance"))

    let model: PaykitAllowancesModel
    let entry: PaykitAllowance
    /// Whether the user's answer went through, while the sheet closes.
    var isAnswered = false
    let onClose: () -> Void

    /// From the tap on "Accept" on, so that another one doesn't ask for Face ID again.
    @State private var isConfirming = false
    @State private var isShown = false

    /// Also from a sheet closed since then.
    private var answering: PaykitActionsUnderWay.Action? {
        model.underWay.action(on: .allowance(entry.record))
    }

    private var counterpartyName: String {
        contactsManager.nameInText(entry.counterparty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("subscriptions__allowance_title"))

            // The user's own answer is no reason to say that the proposal is gone.
            if answering == nil, !isAnswered, model.isGone(entry) {
                unavailable
            } else {
                proposal
            }
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("AllowanceReview")
        .paymentAuthorization(authorization)
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
        .task { await model.load() }
        .task {
            // Another sheet's dismissal can close this one right after it opens; only a sheet the user saw counts.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            model.markProposalPresented(entry)
        }
    }

    private var unavailable: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()
            BodyMText(t("subscriptions__allowance_error_unavailable"), textColor: .white64)
            Spacer()
            CustomButton(title: t("common__close"), action: onClose)
                .padding(.vertical, 16)
        }
    }

    private var proposal: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Scrolls on small screens and large text, with the buttons kept at the bottom.
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    DisplayText(
                        entry.isAllower
                            ? t("subscriptions__allowance_request_headline", variables: ["name": counterpartyName])
                            : t("subscriptions__allowance_offer_headline", variables: ["name": counterpartyName]),
                        accentColor: .purpleAccent
                    )
                    .padding(.top, 16)
                    .padding(.bottom, 16)

                    AllowanceCounterpartyCard(counterparty: entry.counterparty)
                        .padding(16)
                        .background(Color.gray6)
                        .clipShape(RoundedRectangle(cornerRadius: 16))

                    AllowanceLimitsGrid(entry: entry)
                        .padding(.top, 24)

                    BodyMText(explanation, textColor: .white64)
                        .padding(.top, 24)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 16) {
                CustomButton(
                    title: t("subscriptions__allowance_decline"),
                    variant: .secondary,
                    isDisabled: isConfirming || answering != nil || isAnswered,
                    isLoading: answering == .decline
                ) {
                    await respond(accepts: false)
                }
                .accessibilityIdentifier("AllowanceDecline")
                CustomButton(
                    title: t("subscriptions__allowance_accept"),
                    isDisabled: isConfirming || answering != nil || isAnswered,
                    isLoading: isConfirming || answering == .accept
                ) {
                    await respond(accepts: true)
                }
                .accessibilityIdentifier("AllowanceAccept")
            }
            .padding(.vertical, 16)
        }
    }

    private var explanation: String {
        entry.isAllower
            ? t("subscriptions__allowance_request_explanation", variables: ["name": counterpartyName])
            : t("subscriptions__allowance_offer_explanation", variables: ["name": counterpartyName])
    }

    private func respond(accepts: Bool) async {
        // Accepting as the payer grants spending power, like a payment.
        if accepts, entry.isAllower {
            guard !isConfirming else { return }
            isConfirming = true
            defer { isConfirming = false }
            let identity = PaykitWalletService.openWalletIdentity
            guard await authorization.authorize(settings: settings) else { return }
            // A sheet closed, or a wallet that changed, during Face ID or the PIN grants nothing.
            guard isShown, PaykitWalletService.openWalletIdentity == identity else { return }
        }
        do {
            if accepts {
                try await model.accept(entry)
            } else {
                try await model.reject(entry)
            }
        } catch {
            app.toastAllowanceFailure(error)
        }
    }
}

// MARK: - Detail

struct AllowanceDetailView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @State private var authorization = PaymentAuthorization(pinMessage: t("security__pin_allowance"))

    let model: PaykitAllowancesModel
    let entry: PaykitAllowance
    /// Hears when nothing confirms yet that the Allowance ended.
    let onKept: () -> Void

    @State private var isShown = false

    private var current: PaykitAllowance {
        model.entry(id: entry.id) ?? entry
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("subscriptions__allowance_title"))

            // Scrolls on small screens and large text, with the swipe control kept at the bottom.
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    AllowanceCounterpartyCard(counterparty: current.counterparty)
                        .padding(16)
                        .background(Color.gray6)
                        .clipShape(RoundedRectangle(cornerRadius: 16))

                    AllowanceLimitsGrid(entry: current)
                        .padding(.top, 24)

                    VStack(alignment: .leading, spacing: 8) {
                        CaptionMText(t("subscriptions__allowance_paid_so_far").localizedUppercase, textColor: .white64)
                        BodySSBText(AllowanceAmountText.fiat(sats: current.autoPaidSats, currency: currency))
                            .accessibilityIdentifier("AllowancePaidSoFar")
                    }
                    .padding(.top, 24)

                    BodyMText(AllowanceAmountText.explanation(current, at: Date()), textColor: .white64)
                        .padding(.top, 24)
                        .accessibilityIdentifier("AllowanceDetailStatus")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if current.canEnd {
                SwipeButton(
                    title: current.isAwaitingAnswer ? t("subscriptions__allowance_swipe_withdraw") : t("subscriptions__allowance_swipe_end"),
                    accentColor: .purpleAccent,
                    isLoading: model.underWay.action(on: .allowance(entry.record)) != nil
                ) {
                    try await end()
                }
                .padding(.vertical, 16)
            }
        }
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("AllowanceDetail")
        .paymentAuthorization(authorization)
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
    }

    private func end() async throws {
        // What the user reviewed, not a reload that landed during the PIN check.
        let reviewed = current
        if reviewed.isAllower {
            let identity = PaykitWalletService.openWalletIdentity
            guard await authorization.authorize(settings: settings) else { throw CancellationError() }
            // A sheet closed, or a wallet that changed, during Face ID or the PIN ends nothing.
            guard isShown, PaykitWalletService.openWalletIdentity == identity else { throw CancellationError() }
        }
        do {
            try await model.end(reviewed, onKept: onKept)
        } catch {
            app.toastAllowanceFailure(error)
            throw error
        }
    }
}
